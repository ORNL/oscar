// Package runtime provides unified cross-platform execution of OSCAR container
// and host operations across native Linux Docker CE, Windows 11 WSL 2 native
// (`OSCAR-Linux` distro with non-sparse VHDX guarantee) or Docker Desktop, and
// macOS Apple Silicon/Intel Lima `oscar-linux` VMs.
//
// Architectural invariants enforced here:
//   - Zero docker.sock mounts inside any container.
//   - Every non-stdin `docker compose exec -T` explicitly binds stdin to /dev/null.
//   - Release directory resolution rejects symlinks/reparse points.
//   - Secrets are stored 0600 inside 0700 directories and read via native Go I/O
//     (never GNU cat over Windows WSL 9p or cmd.exe /c piping).
package runtime

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// EnvFile represents a key-ordered OSCAR `.env` file preserving comments.
type EnvFile struct {
	Path  string
	lines []envLine
	index map[string]int
}

type envLine struct {
	raw   string
	key   string
	value string
	isKV  bool
}

// LoadEnvFile parses a `.env` file; returns an empty EnvFile if missing.
func LoadEnvFile(path string) (*EnvFile, error) {
	ef := &EnvFile{
		Path:  path,
		index: map[string]int{},
	}
	f, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return ef, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()

	sc := bufio.NewScanner(f)
	for sc.Scan() {
		raw := strings.TrimSuffix(sc.Text(), "\r")
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || !strings.Contains(raw, "=") {
			ef.lines = append(ef.lines, envLine{raw: raw})
			continue
		}
		k, v, _ := strings.Cut(raw, "=")
		k = strings.TrimSpace(k)
		ef.index[k] = len(ef.lines)
		ef.lines = append(ef.lines, envLine{raw: raw, key: k, value: v, isKV: true})
	}
	return ef, sc.Err()
}

// Get returns the value for key, or def if absent/empty.
func (e *EnvFile) Get(key, def string) string {
	if idx, ok := e.index[key]; ok {
		if v := strings.TrimSpace(e.lines[idx].value); v != "" {
			return v
		}
	}
	return def
}

// Has reports whether key exists in the file (even if empty).
func (e *EnvFile) Has(key string) bool {
	_, ok := e.index[key]
	return ok
}

// Set updates an existing key in place or appends a new key, rejecting newlines.
func (e *EnvFile) Set(key, val string) error {
	if key == "" || strings.ContainsAny(key, "=\r\n \t") {
		return fmt.Errorf("invalid .env key %q", key)
	}
	if strings.ContainsAny(val, "\r\n") {
		return fmt.Errorf("invalid newline in .env value for %s", key)
	}
	if idx, ok := e.index[key]; ok {
		e.lines[idx].value = val
		e.lines[idx].raw = key + "=" + val
		return nil
	}
	e.index[key] = len(e.lines)
	e.lines = append(e.lines, envLine{raw: key + "=" + val, key: key, value: val, isKV: true})
	return nil
}

// Delete removes key from the EnvFile if present.
func (e *EnvFile) Delete(key string) {
	idx, ok := e.index[key]
	if !ok {
		return
	}
	e.lines = append(e.lines[:idx], e.lines[idx+1:]...)
	e.index = map[string]int{}
	for i, l := range e.lines {
		if l.isKV {
			e.index[l.key] = i
		}
	}
}

// SaveAtomic writes the `.env` file atomically with strict 0600 permissions.
func (e *EnvFile) SaveAtomic() error {
	var b strings.Builder
	for _, l := range e.lines {
		b.WriteString(l.raw)
		b.WriteByte('\n')
	}
	return AtomicWriteFile(e.Path, []byte(b.String()), 0o600)
}

// AtomicWriteFile writes data to a sibling temp file, fsyncs, sets mode, checks that
// neither dir ancestors nor dst are symlinks/reparse points, and atomically renames into place.
func AtomicWriteFile(dst string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(dst)
	if err := CheckPathIsSafeDir(dir); err != nil {
		return fmt.Errorf("refusing unsafe destination directory %s: %w", dir, err)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	if err := CheckPathIsSafeFile(dst); err != nil {
		return fmt.Errorf("refusing unsafe destination %s: %w", dst, err)
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(dst)+".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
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
	if err := CheckPathIsSafeFile(dst); err != nil {
		return fmt.Errorf("destination became unsafe before atomic publish %s: %w", dst, err)
	}
	if err := os.Rename(tmpName, dst); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// WriteSecretFile writes a secret with 0700 parent dir and 0600 mode, trimming trailing CR/LF.
func WriteSecretFile(path, secret string) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	_ = os.Chmod(dir, 0o700)
	clean := strings.TrimRight(secret, "\r\n")
	return AtomicWriteFile(path, []byte(clean), 0o600)
}

// ReadSecretFile reads a regular non-symlink secret file safely using pure Go I/O
// (never spawning GNU cat over WSL 9p).
func ReadSecretFile(path string) (string, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !fi.Mode().IsRegular() {
		return "", fmt.Errorf("secret path is not a regular file: %s", path)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return strings.TrimRight(string(raw), "\r\n"), nil
}
