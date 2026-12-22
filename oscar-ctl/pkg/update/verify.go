package update

import (
	"archive/zip"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// ResolveReleaseSigningPubkey resolves the pinned Ed25519/minisign public key bundle
// across the 4 canonical locations with commit 13e4506 fail-closed symlink/ownership/mode
// checks: if ANY candidate exists (including a broken symlink) and fails safety checks,
// resolution aborts immediately instead of falling through.
func ResolveReleaseSigningPubkey(releaseDir string) (string, error) {
	candidates := []string{}
	if env := strings.TrimSpace(os.Getenv("OSCAR_RELEASE_SIGNING_PUBKEY")); env != "" {
		candidates = append(candidates, env)
	}
	candidates = append(candidates,
		filepath.Join(releaseDir, "secrets", "release-signing-pubkey.pem"),
		filepath.Join(releaseDir, "release-signing-pubkey.pem"),
		defaultSystemPubkeyPath(),
	)

	for _, cand := range candidates {
		if cand == "" {
			continue
		}
		fi, err := os.Lstat(cand)
		if err != nil {
			if os.IsNotExist(err) {
				// Even if file doesn't exist, ensure no symlinked ancestor when explicitly set via env
				if cand == strings.TrimSpace(os.Getenv("OSCAR_RELEASE_SIGNING_PUBKEY")) {
					return "", fmt.Errorf("OSCAR_RELEASE_SIGNING_PUBKEY does not exist: %s", cand)
				}
				continue
			}
			return "", fmt.Errorf("cannot inspect signing public key %s: %w", cand, err)
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return "", fmt.Errorf("security boundary violation: refusing symlinked release signing public key: %s", cand)
		}
		if !fi.Mode().IsRegular() {
			return "", fmt.Errorf("security boundary violation: release signing public key is not a regular file: %s", cand)
		}
		if err := oscarRt.CheckPathIsSafeFile(cand); err != nil {
			return "", fmt.Errorf("security boundary violation: unsafe signing public key path %s: %w", cand, err)
		}
		if err := assertPubkeyHostPermissions(cand); err != nil {
			return "", err
		}
		return cand, nil
	}
	return "", nil
}

// VerifyReleaseSignature verifies zipPath against sigPath using pure-Go RFC 8032 Ed25519
// (pkg/crypto.VerifyEd25519File, O(1)-RAM streaming, supporting 1..16 PEM SPKI keys and
// raw 64-byte or Base64 .sig files — eliminating C# RFC 8032 and containerized OpenSSL
// WSL 2 9p ENOMEM paths). Falls back to external `minisign -V` strictly when .minisig or
// a minisign "untrusted comment:" public key header is used.
func VerifyReleaseSignature(ctx context.Context, zipPath, sigPath, pubkeyPath string) error {
	if pubkeyPath == "" {
		return errors.New("no pinned release signing public key found")
	}
	if sigPath == "" {
		return errors.New("missing detached release signature file")
	}
	if err := oscarRt.CheckPathIsSafeFile(sigPath); err != nil {
		return fmt.Errorf("unsafe signature file %s: %w", sigPath, err)
	}
	pubRaw, err := readRegularNoFollowNonBlock(pubkeyPath, 65536)
	if err != nil {
		return fmt.Errorf("cannot read signing public key %s: %w", pubkeyPath, err)
	}
	isMinisign := strings.HasSuffix(strings.ToLower(sigPath), ".minisig") ||
		strings.HasPrefix(strings.TrimSpace(string(pubRaw)), "untrusted comment:")

	if isMinisign {
		minisignBin, lerr := exec.LookPath("minisign")
		if lerr != nil {
			return errors.New("minisign signature provided, but 'minisign' CLI is not installed on host")
		}
		tctx, cancel := context.WithTimeout(ctx, 60*time.Second)
		defer cancel()
		cmd := exec.CommandContext(tctx, minisignBin, "-V", "-m", zipPath, "-x", sigPath, "-p", pubkeyPath)
		cmd.Stdin = nil
		out, rerr := cmd.CombinedOutput()
		if rerr != nil {
			return fmt.Errorf("minisign signature verification failed: %w (%s)", rerr, strings.TrimSpace(string(out)))
		}
		return nil
	}

	ok, err := crypto.VerifyEd25519File(zipPath, sigPath, pubkeyPath)
	if err != nil {
		return fmt.Errorf("Ed25519 signature verification failed: %w", err)
	}
	if !ok {
		return errors.New("Ed25519 signature verification failed: cryptographic signature did not match any pinned release key")
	}
	return nil
}

// ExtractEmbeddedEnvVersion inspects <topDir>/.env.example inside a verified OSCAR release ZIP
// and returns the declared OSCAR_VERSION value.
func ExtractEmbeddedEnvVersion(zipPath string) (string, error) {
	zr, err := zip.OpenReader(zipPath)
	if err != nil {
		return "", fmt.Errorf("open release zip: %w", err)
	}
	defer zr.Close()

	for _, zf := range zr.File {
		name := strings.TrimPrefix(zf.Name, "./")
		parts := strings.Split(name, "/")
		if len(parts) == 2 && parts[1] == ".env.example" && !zf.FileInfo().IsDir() {
			rc, err := zf.Open()
			if err != nil {
				return "", err
			}
			raw, rerr := io.ReadAll(io.LimitReader(rc, 256*1024))
			_ = rc.Close()
			if rerr != nil {
				return "", rerr
			}
			for _, ln := range strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n") {
				k, v, ok := strings.Cut(strings.TrimSpace(ln), "=")
				if ok && strings.TrimSpace(k) == "OSCAR_VERSION" {
					ver := strings.TrimSpace(v)
					if ver != "" {
						return ver, nil
					}
				}
			}
		}
	}
	return "", errors.New("release archive is missing .env.example with OSCAR_VERSION")
}
