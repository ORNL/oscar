package bundle

import (
	"archive/zip"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

const (
	// MaxZipEntries matches oscar-installer-server.py safety cap.
	MaxZipEntries = 100000
	// DefaultMaxExtractBytes caps total uncompressed bytes against zip-bombs (16 GiB).
	DefaultMaxExtractBytes int64 = 16 * 1024 * 1024 * 1024
)

var winDrivePrefixRe = regexp.MustCompile(`^[A-Za-z]:`)

// ExtractOptions configures Zip-Slip and symlink-safe archive extraction.
type ExtractOptions struct {
	MaxEntries               int
	MaxTotalBytes            int64
	RequireSingleTopLevelDir bool
	ProgressHandler          func(extractedFiles, totalFiles int)
}

// ExtractZipSafe validates every archive entry BEFORE writing a single byte to disk
// (rejecting Zip-Slip, symlinks, special device nodes, Windows drive prefixes, backslashes,
// NUL bytes, and zip-bombs), then extracts atomically and returns the detected release root
// (directory containing oscar.sh / compose.yaml) or dstDir if flat.
func ExtractZipSafe(zipPath, dstDir string, opts ExtractOptions) (string, error) {
	maxEntries := opts.MaxEntries
	if maxEntries <= 0 {
		maxEntries = MaxZipEntries
	}
	maxBytes := opts.MaxTotalBytes
	if maxBytes <= 0 {
		maxBytes = DefaultMaxExtractBytes
	}

	absDst, err := filepath.Abs(dstDir)
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(absDst, 0o755); err != nil {
		return "", err
	}
	if err := AssertNoSymlinkDir(absDst); err != nil {
		return "", err
	}

	zr, err := zip.OpenReader(zipPath)
	if err != nil {
		return "", fmt.Errorf("open zip %s: %w", zipPath, err)
	}
	defer zr.Close()

	if len(zr.File) == 0 || len(zr.File) > maxEntries {
		return "", fmt.Errorf("invalid OSCAR archive entry count: %d (allowed 1..%d)", len(zr.File), maxEntries)
	}

	// Pass 1: Strict pre-flight validation of every entry before mutating disk.
	var declaredTotal uint64
	seenLower := make(map[string]string, len(zr.File))
	topRoots := make(map[string]bool)
	for _, zf := range zr.File {
		raw := zf.Name
		if raw == "" || strings.ContainsRune(raw, 0) || strings.Contains(raw, `\`) ||
			strings.HasPrefix(raw, "/") || winDrivePrefixRe.MatchString(raw) {
			return "", fmt.Errorf("rejected unsafe archive path: %q", raw)
		}
		trimmed := strings.TrimSuffix(raw, "/")
		if trimmed == "" {
			return "", fmt.Errorf("rejected empty archive path: %q", raw)
		}
		parts := strings.Split(trimmed, "/")
		topRoots[parts[0]] = true
		if opts.RequireSingleTopLevelDir && len(parts) == 1 && !zf.FileInfo().IsDir() && !strings.HasSuffix(raw, "/") {
			return "", fmt.Errorf("rejected top-level file outside single release root directory: %q", raw)
		}
		for _, p := range parts {
			if p == "" || p == "." || p == ".." {
				return "", fmt.Errorf("rejected Zip-Slip or empty path segment: %q", raw)
			}
		}
		mode := zf.Mode()
		// Reject symlinks, FIFOs, sockets, devices (only regular files and directories allowed).
		if mode&os.ModeSymlink != 0 {
			return "", fmt.Errorf("rejected symbolic link entry in archive: %q", raw)
		}
		if mode&(os.ModeDevice|os.ModeCharDevice|os.ModeNamedPipe|os.ModeSocket|os.ModeIrregular) != 0 {
			return "", fmt.Errorf("rejected special file entry in archive: %q", raw)
		}
		target := filepath.Join(append([]string{absDst}, parts...)...)
		if !isWithinRoot(absDst, target) {
			return "", fmt.Errorf("rejected traversal path escaping destination: %q", raw)
		}
		if !zf.FileInfo().IsDir() {
			lower := strings.ToLower(trimmed)
			if prev, dup := seenLower[lower]; dup {
				return "", fmt.Errorf("rejected duplicate or case-colliding archive entries: %q and %q", prev, raw)
			}
			seenLower[lower] = raw
			declaredTotal += zf.UncompressedSize64
			if declaredTotal > uint64(maxBytes) {
				return "", fmt.Errorf("archive uncompressed size exceeds safety limit (%d bytes)", maxBytes)
			}
		}
	}
	if opts.RequireSingleTopLevelDir && len(topRoots) != 1 {
		return "", fmt.Errorf("release archive must contain exactly one top-level directory (found %d)", len(topRoots))
	}

	// Pass 2: Safe bounded extraction.
	var writtenTotal int64
	copyBuf := make([]byte, 1024*1024)
	var oscarRoot string

	for idx, zf := range zr.File {
		trimmed := strings.TrimSuffix(zf.Name, "/")
		parts := strings.Split(trimmed, "/")
		target := filepath.Join(append([]string{absDst}, parts...)...)

		if zf.FileInfo().IsDir() || strings.HasSuffix(zf.Name, "/") {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return "", err
			}
			continue
		}

		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return "", err
		}
		if fi, err := os.Lstat(target); err == nil && fi.Mode()&os.ModeSymlink != 0 {
			return "", fmt.Errorf("refusing to overwrite symlink target: %s", target)
		}

		rc, err := zf.Open()
		if err != nil {
			return "", err
		}
		outMode := normalizeExtractedMode(zf.Mode(), target)
		out, err := os.OpenFile(target, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, outMode)
		if err != nil {
			_ = rc.Close()
			return "", err
		}

		remaining := maxBytes - writtenTotal
		n, copyErr := io.CopyBuffer(out, io.LimitReader(rc, remaining+1), copyBuf)
		closeErr := out.Close()
		_ = rc.Close()
		if copyErr != nil {
			return "", copyErr
		}
		if closeErr != nil {
			return "", closeErr
		}
		if n > remaining {
			_ = os.Remove(target)
			return "", errors.New("archive actual uncompressed size exceeded safety limit")
		}
		writtenTotal += n
		_ = os.Chmod(target, outMode)

		base := filepath.Base(target)
		if oscarRoot == "" && (base == "oscar.sh" || base == "compose.yaml") {
			oscarRoot = filepath.Dir(target)
		}
		if opts.ProgressHandler != nil {
			opts.ProgressHandler(idx+1, len(zr.File))
		}
	}

	if oscarRoot != "" {
		return oscarRoot, nil
	}
	return absDst, nil
}

func normalizeExtractedMode(zipMode fs.FileMode, target string) os.FileMode {
	perm := zipMode.Perm()
	if perm != 0 {
		// Ensure owner can always read/write extracted files; strip setuid/setgid/sticky.
		perm |= 0o600
		return perm & 0o777
	}
	ext := strings.ToLower(filepath.Ext(target))
	switch ext {
	case ".sh", ".py", ".command":
		return 0o755
	}
	if strings.Contains(filepath.ToSlash(target), "/bin/oscar-ctl") {
		return 0o755
	}
	return 0o644
}
