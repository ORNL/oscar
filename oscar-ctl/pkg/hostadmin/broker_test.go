package hostadmin

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHostAdminBrokerValidationAndProcessing(t *testing.T) {
	dir := t.TempDir()
	called := []string{}
	broker := NewBroker(dir, "4.6.0", func(_ context.Context, action string, _ map[string]any) (string, int, map[string]any, error) {
		called = append(called, action)
		return "ok: password=secretvalue1234", 0, map[string]any{"ok": true}, nil
	})

	reqDir := filepath.Join(dir, "host-ipc", "host-admin-control", "requests")
	if err := os.MkdirAll(reqDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// 1. Valid allowlisted action
	validID := "11111111-2222-4333-8444-555555555555"
	validReq, _ := json.Marshal(Request{RequestID: validID, Action: "host-check", RequestedBy: "admin"})
	_ = os.WriteFile(filepath.Join(reqDir, validID+".json"), validReq, 0o644)

	// 2. Rejected remote UPS SSRF attempt
	badID := "22222222-3333-4444-8555-666666666666"
	badReq, _ := json.Marshal(Request{
		RequestID: badID,
		Action:    "ups-configure",
		Params:    map[string]any{"upsName": "ups@evil.example.com"},
	})
	_ = os.WriteFile(filepath.Join(reqDir, badID+".json"), badReq, 0o644)

	// 3. Rejected arbitrary unallowlisted action
	evilID := "33333333-4444-4555-8666-777777777777"
	evilReq, _ := json.Marshal(Request{RequestID: evilID, Action: "rm-rf-host"})
	_ = os.WriteFile(filepath.Join(reqDir, evilID+".json"), evilReq, 0o644)

	n, err := broker.ProcessOnce(context.Background())
	if err != nil || n != 3 {
		t.Fatalf("ProcessOnce returned n=%d err=%v", n, err)
	}
	if len(called) != 1 || called[0] != "host-check" {
		t.Fatalf("expected only host-check to execute, got %v", called)
	}

	// Verify secret redaction in result file
	raw, err := os.ReadFile(filepath.Join(dir, "host-ipc", "host-admin-control", "results", validID+".json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "secretvalue1234") {
		t.Fatalf("result output was not redacted: %s", string(raw))
	}

	// Verify status.json published cleanly
	st := broker.ReadStatus()
	if !st.AgentActive || st.SchemaVersion != 1 || len(st.SupportedActions) < 22 {
		t.Fatalf("unexpected status doc: %+v", st)
	}
}
