package bundle

import (
	"bufio"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"

	"github.com/ORNL/oscar/oscar-ctl/internal/crypto"
)

// Exact parity with dist/release/verify-bundle.sh:31 and dist/release/verify-bundle.ps1:31.
var (
	reservedRuntimePathExactRe = regexp.MustCompile(
		`^(?:SHA256SUMS|\.bundle-verified|\.bundle-verified\.tmp\.[A-Za-z0-9._-]+|\.env|\.oscar-init-state|\.oscar-init-state\.tmp\.[A-Za-z0-9._-]+|secrets/(?:(?:oscar-admin-password|oscar-db-password|postgres-bootstrap-password|backup-key)\.txt|release-signing-pubkey\.pem)|tls/(?:server|local-ca)\.(?:crt|key)|ups/(?:status\.json|\.status\.json\.tmp\.[A-Za-z0-9._-]+)|host-health/(?:status\.json|\.status\.json\.tmp\.[A-Za-z0-9._-]+)|host-ipc/(?:usb-backup-control|sandbox-control|host-admin-control|update-control)/(?:[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*)|pre-restore-(?:usb-)?[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}(?:-[0-9]{8}T[0-9]{6}Z)?/(?:\.env|secrets/(?:(?:oscar-admin-password|oscar-db-password|postgres-bootstrap-password|backup-key)\.txt|release-signing-pubkey\.pem)|tls/(?:server|local-ca)\.(?:crt|key)))$`,
	)
	reservedManifestPrefixCIRe = regexp.MustCompile(`(?i)^(?:secrets|tls|ups|host-health|host-ipc|pre-restore-[^/]+)/`)
	reservedRuntimePathCIRe    = regexp.MustCompile(`(?i)` + reservedRuntimePathExactRe.String())
)

// VerifyResult reports the outcome of verifying an unpacked OSCAR bundle directory.
type VerifyResult struct {
	RootDir       string `json:"rootDir"`
	ManifestHash  string `json:"manifestHash"`
	VerifiedFiles int    `json:"verifiedFiles"`
	ReceiptPath   string `json:"receiptPath,omitempty"`
}

// VerifyOptions controls offline bundle integrity verification.
type VerifyOptions struct {
	WriteReceipt bool
	Workers      int
}

// IsReservedRuntimePath reports whether a forward-slash relative path is an allowed
// post-init / post-DR runtime file on disk (case-sensitive, matching verify-bundle.{sh,ps1}).
func IsReservedRuntimePath(relSlash string) bool {
	return reservedRuntimePathExactRe.MatchString(relSlash)
}

// IsReservedManifestPath reports whether a relative path is forbidden inside SHA256SUMS
// (case-insensitive, matching verify-bundle.{sh,ps1}).
func IsReservedManifestPath(relSlash string) bool {
	if reservedManifestPrefixCIRe.MatchString(relSlash) {
		return true
	}
	return reservedRuntimePathCIRe.MatchString(relSlash)
}

// IsSafeManifestRelativePath rejects absolute paths, backslashes, double slashes,
// dot/dot-dot traversal segments, and reserved runtime/manifest paths.
func IsSafeManifestRelativePath(rel string) bool {
	if rel == "" || strings.HasPrefix(rel, "/") || strings.Contains(rel, `\`) || strings.Contains(rel, "//") {
		return false
	}
	wrapped := "/" + rel + "/"
	if strings.Contains(wrapped, "/../") || strings.Contains(wrapped, "/./") {
		return false
	}
	if IsReservedManifestPath(rel) {
		return false
	}
	return true
}

type manifestEntry struct {
	rel      string
	fullPath string
	expected string
}

// VerifyBundleDirectory verifies SHA256SUMS as an exact, symlink-free, case-collision-free
// inventory of rootDir and optionally atomically publishes `.bundle-verified`.
func VerifyBundleDirectory(rootDir string, opts VerifyOptions) (*VerifyResult, error) {
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return nil, err
	}
	if err := AssertNoSymlinkDir(absRoot); err != nil {
		return nil, err
	}

	sumsPath := filepath.Join(absRoot, "SHA256SUMS")
	sumsFI, err := os.Lstat(sumsPath)
	if err != nil {
		return nil, fmt.Errorf("SHA256SUMS is missing: %w", err)
	}
	if sumsFI.Mode()&os.ModeSymlink != 0 || !sumsFI.Mode().IsRegular() {
		return nil, errors.New("SHA256SUMS must be a regular, non-symlink file")
	}

	manifestHash, err := crypto.SHA256File(sumsPath)
	if err != nil {
		return nil, err
	}

	declaredLower := make(map[string]string) // lower(rel) -> exact rel
	var entries []manifestEntry

	f, err := os.Open(sumsPath)
	if err != nil {
		return nil, err
	}
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
	lineNo := 0
	for scanner.Scan() {
		lineNo++
		line := strings.TrimSuffix(scanner.Text(), "\r")
		if strings.TrimSpace(line) == "" {
			continue
		}
		digest, rel, ok := crypto.ParseStrictBinarySHA256SUMSLine(line)
		if !ok {
			_ = f.Close()
			return nil, fmt.Errorf("invalid SHA256SUMS entry at line %d", lineNo)
		}
		if !IsSafeManifestRelativePath(rel) {
			_ = f.Close()
			return nil, fmt.Errorf("unsafe or reserved SHA256SUMS path: %s", rel)
		}
		lower := strings.ToLower(rel)
		if prev, dup := declaredLower[lower]; dup {
			_ = f.Close()
			return nil, fmt.Errorf("SHA256SUMS contains duplicate or case-colliding paths: %s and %s", prev, rel)
		}
		declaredLower[lower] = rel
		fullPath := filepath.Join(absRoot, filepath.FromSlash(rel))
		if !isWithinRoot(absRoot, fullPath) {
			_ = f.Close()
			return nil, fmt.Errorf("SHA256SUMS path escapes bundle root: %s", rel)
		}
		entries = append(entries, manifestEntry{
			rel:      rel,
			fullPath: fullPath,
			expected: digest,
		})
	}
	if err := scanner.Err(); err != nil {
		_ = f.Close()
		return nil, err
	}
	_ = f.Close()

	if len(entries) == 0 {
		return nil, errors.New("SHA256SUMS is empty")
	}

	// Walk actual directory tree strictly rejecting symlinks, non-regular entries, and case collisions.
	actualLower := make(map[string]string)
	walkErr := filepath.WalkDir(absRoot, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if p == absRoot {
			return nil
		}
		relOS, err := filepath.Rel(absRoot, p)
		if err != nil {
			return err
		}
		relSlash := filepath.ToSlash(relOS)

		// Lstat explicitly to catch symlinks and reparse points consistently across OSes.
		fi, err := os.Lstat(p)
		if err != nil {
			return err
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("offline bundle contains a symbolic link: %s", relSlash)
		}
		if fi.IsDir() {
			return nil
		}
		if !fi.Mode().IsRegular() {
			return fmt.Errorf("offline bundle contains a non-regular entry: %s", relSlash)
		}
		if IsReservedRuntimePath(relSlash) {
			return nil
		}
		lower := strings.ToLower(relSlash)
		if prev, dup := actualLower[lower]; dup {
			return fmt.Errorf("offline bundle contains case-colliding paths: %s and %s", prev, relSlash)
		}
		actualLower[lower] = relSlash
		return nil
	})
	if walkErr != nil {
		return nil, walkErr
	}

	// Exact 1:1 coverage check (case-insensitive set equality + exact path match).
	if len(actualLower) != len(declaredLower) {
		return nil, describeInventoryDiff(declaredLower, actualLower)
	}
	for lower, decRel := range declaredLower {
		actRel, ok := actualLower[lower]
		if !ok || actRel != decRel {
			return nil, describeInventoryDiff(declaredLower, actualLower)
		}
	}

	// Verify file SHA-256 digests with bounded concurrency.
	workers := opts.Workers
	if workers <= 0 {
		workers = min(runtime.NumCPU(), 8)
		if workers < 1 {
			workers = 1
		}
	}
	if workers > len(entries) {
		workers = len(entries)
	}

	errCh := make(chan error, len(entries))
	jobs := make(chan manifestEntry, len(entries))
	for _, e := range entries {
		jobs <- e
	}
	close(jobs)

	var wg sync.WaitGroup
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for e := range jobs {
				got, err := crypto.SHA256File(e.fullPath)
				if err != nil {
					errCh <- fmt.Errorf("checksum read failed for %s: %w", e.rel, err)
					return
				}
				if got != e.expected {
					errCh <- fmt.Errorf("checksum mismatch for %s: expected %s, got %s", e.rel, e.expected, got)
					return
				}
			}
		}()
	}
	wg.Wait()
	close(errCh)

	var hashErrs []string
	for err := range errCh {
		hashErrs = append(hashErrs, err.Error())
	}
	if len(hashErrs) > 0 {
		sort.Strings(hashErrs)
		return nil, errors.New(hashErrs[0])
	}

	res := &VerifyResult{
		RootDir:       absRoot,
		ManifestHash:  manifestHash,
		VerifiedFiles: len(entries),
	}

	if opts.WriteReceipt {
		receiptPath := filepath.Join(absRoot, ".bundle-verified")
		if err := publishReceiptAtomic(absRoot, receiptPath, manifestHash); err != nil {
			return nil, err
		}
		res.ReceiptPath = receiptPath
	}

	return res, nil
}

func describeInventoryDiff(declared, actual map[string]string) error {
	var missing, extra []string
	for lower, rel := range declared {
		if act, ok := actual[lower]; !ok || act != rel {
			missing = append(missing, rel)
		}
	}
	for lower, rel := range actual {
		if dec, ok := declared[lower]; !ok || dec != rel {
			extra = append(extra, rel)
		}
	}
	sort.Strings(missing)
	sort.Strings(extra)
	return fmt.Errorf("SHA256SUMS does not exactly cover the offline bundle payload (missing=%v extra=%v)", missing, extra)
}

func publishReceiptAtomic(rootDir, receiptPath, manifestHash string) error {
	if fi, err := os.Lstat(receiptPath); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			return fmt.Errorf("offline verification receipt is not a regular non-symlink file: %s", receiptPath)
		}
	}
	tmp, err := os.CreateTemp(rootDir, ".bundle-verified.tmp.*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.WriteString(manifestHash + "\n"); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o644); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, receiptPath); err != nil {
		return err
	}
	success = true
	return nil
}

func isWithinRoot(root, candidate string) bool {
	rel, err := filepath.Rel(root, candidate)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator)) && !filepath.IsAbs(rel)
}
