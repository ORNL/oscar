package main

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"testing"
)

func TestCLIEndToEndM0Commands(t *testing.T) {
	// 1. version --json
	var out, errBuf bytes.Buffer
	if code := run([]string{"version", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("version failed (%d): %s", code, errBuf.String())
	}
	var ver map[string]string
	if err := json.Unmarshal(out.Bytes(), &ver); err != nil {
		t.Fatalf("invalid version json: %v", err)
	}
	if ver["goVersion"] == "" {
		t.Fatal("expected goVersion in version output")
	}

	// 2. locales --json
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"locales", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("locales failed (%d): %s", code, errBuf.String())
	}
	var langs []map[string]string
	if err := json.Unmarshal(out.Bytes(), &langs); err != nil {
		t.Fatalf("invalid locales json: %v", err)
	}
	if len(langs) != 11 {
		t.Fatalf("expected 11 locales, got %d", len(langs))
	}

	// 3. tls-ensure -> tls-inspect round-trip
	tlsDir := filepath.Join(t.TempDir(), "tls")
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"tls-ensure", "--dir", tlsDir, "--hostname", "oscar.local", "--san", "127.0.0.1", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("tls-ensure failed (%d): %s", code, errBuf.String())
	}
	var created map[string]any
	if err := json.Unmarshal(out.Bytes(), &created); err != nil {
		t.Fatalf("invalid tls-ensure json: %v", err)
	}

	out.Reset()
	errBuf.Reset()
	if code := run([]string{"tls-inspect", "--dir", tlsDir, "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("tls-inspect failed (%d): %s", code, errBuf.String())
	}
	var inspected map[string]any
	if err := json.Unmarshal(out.Bytes(), &inspected); err != nil {
		t.Fatalf("invalid tls-inspect json: %v", err)
	}
	if inspected["spkiSha256Base64"] != created["spkiSha256Base64"] {
		t.Fatalf("SPKI mismatch between tls-ensure and tls-inspect")
	}
}
