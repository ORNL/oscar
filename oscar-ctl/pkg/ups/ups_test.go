package ups

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestUPSParsersAndSysfsProbe(t *testing.T) {
	// 1. NUT parser
	nutRaw := "ups.status: OL\nbattery.charge: 100\nbattery.runtime: 2700\nups.load: 19\ninput.voltage: 121.2\nups.mfr: Eaton\nups.model: 5P 1500\n"
	nr, err := ParseNUTOutput("ups@localhost", nutRaw)
	if err != nil {
		t.Fatal(err)
	}
	if nr.Status != "ONLINE" || nr.Model != "Eaton 5P 1500" || *nr.BatteryPct != 100 || *nr.RuntimeSeconds != 2700 || *nr.LoadPct != 19 || *nr.InputVoltage != 121.2 {
		t.Fatalf("unexpected NUT reading: %+v", nr)
	}
	nrFSD, err := ParseNUTOutput("ups@localhost", "ups.status: OB LB FSD\nbattery.charge: 8\n")
	if err != nil || !nrFSD.FSD || nrFSD.Status != "SHUTTING_DOWN" {
		t.Fatalf("unexpected NUT FSD reading: %+v err=%v", nrFSD, err)
	}

	// 2. apcupsd parser (minutes -> seconds rounding)
	apcRaw := "UPSNAME  : portal-ups\nMODEL    : Smart-UPS C 1500\nSTATUS   : ONBATT\nBCHARGE  : 58.0 Percent\nTIMELEFT : 12.5 Minutes\nLOADPCT  : 31.0 Percent\nLINEV    : 0.0 Volts\n"
	ar, err := ParseApcupsdOutput("127.0.0.1:3551", apcRaw)
	if err != nil {
		t.Fatal(err)
	}
	if ar.Status != "ON_BATTERY" || !ar.OnBattery || ar.UPSName != "portal-ups" || *ar.BatteryPct != 58 || *ar.RuntimeSeconds != 750 || *ar.LoadPct != 31 {
		t.Fatalf("unexpected apcupsd reading: %+v", ar)
	}

	// 3. macOS pmset parser (discharging UPS + charged AC internal battery parity)
	pmRaw := "Now drawing from 'UPS Power'\n -UPS Backup (id=1234)\t48%; discharging; 0:15 remaining present: true\n"
	pr, err := ParsePmsetOutput(pmRaw)
	if err != nil || !pr.OnBattery || pr.Status != "ON_BATTERY" || pr.UPSName != "UPS Backup" || pr.Model != "macOS USB HID UPS" || pr.RawStatus != "battery:discharging" || *pr.BatteryPct != 48 || *pr.RuntimeSeconds != 900 {
		t.Fatalf("unexpected pmset discharging reading: %+v err=%v", pr, err)
	}
	pmCharged := "Now drawing from 'AC Power'\n -InternalBattery-0 (id=35651683)\t100%; charged; 0:00 remaining present: true\n"
	prc, err := ParsePmsetOutput(pmCharged)
	if err != nil || prc.OnBattery || prc.Status != "ONLINE" || prc.UPSName != "InternalBattery-0" || prc.Model != "Apple Built-In Battery UPS" || prc.RawStatus != "ac:charged" || prc.BatteryPct == nil || *prc.BatteryPct != 100 || prc.RuntimeSeconds != nil {
		t.Fatalf("unexpected pmset AC charged reading (0:00 remaining must map to nil runtime): %+v err=%v", prc, err)
	}

	// 4. Linux sysfs probe (cross-OS temp fixture)
	sysfs := t.TempDir()
	devDir := filepath.Join(sysfs, "hid-ups0")
	_ = os.MkdirAll(devDir, 0o755)
	_ = os.WriteFile(filepath.Join(devDir, "type"), []byte("UPS\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "status"), []byte("Charging\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "capacity"), []byte("96\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "time_to_empty_now"), []byte("3600\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "manufacturer"), []byte("APC\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "model_name"), []byte("Smart-UPS 1500\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "input_voltage_now"), []byte("120500000\n"), 0o644)

	sr, err := ProbeSysfsDir(sysfs, "")
	if err != nil {
		t.Fatal(err)
	}
	if sr.Status != "ONLINE" || sr.Model != "APC Smart-UPS 1500" || *sr.BatteryPct != 96 || *sr.RuntimeSeconds != 3600 || *sr.InputVoltage != 120.5 {
		t.Fatalf("unexpected sysfs reading: %+v", sr)
	}
	// Path traversal escape rejected
	if _, err := ProbeSysfsDir(sysfs, "../outside"); err == nil {
		t.Fatal("expected sysfs traversal target to be rejected")
	}
}

func TestUPSConfigOutsideBindMountAndValidation(t *testing.T) {
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "rel")
	_ = os.MkdirAll(relDir, 0o755)

	// Invalid configs fail closed
	badCfgs := []Config{
		{Driver: "invalid", MinBatteryPct: 20, MinRuntimeSeconds: 300},
		{Driver: "auto", MinBatteryPct: 99, MinRuntimeSeconds: 300},
		{Driver: "auto", MinBatteryPct: 20, MinRuntimeSeconds: 10},
		{Driver: "auto", Target: "ups@host;id", MinBatteryPct: 20, MinRuntimeSeconds: 300},
		{Driver: "auto", Target: "../escape", MinBatteryPct: 20, MinRuntimeSeconds: 300},
	}
	for _, bc := range badCfgs {
		if err := ValidateConfig(bc, "linux"); err == nil {
			t.Fatalf("expected invalid config to fail: %+v", bc)
		}
	}

	// Round-trip both Linux ups.env and Windows ups.json OUTSIDE ./ups/
	envCfgPath := filepath.Join(tmp, "etc", "ups.env")
	jsonCfgPath := filepath.Join(tmp, "programdata", "ups.json")
	want := Config{
		Enabled:           true,
		Driver:            "nut",
		Target:            "ups@localhost",
		AutoShutdown:      true,
		MinBatteryPct:     25,
		MinRuntimeSeconds: 420,
		PowerOffHost:      false,
	}
	for _, p := range []string{envCfgPath, jsonCfgPath} {
		if err := SaveConfigFile(p, want); err != nil {
			t.Fatalf("SaveConfigFile(%s): %v", p, err)
		}
		if runtime.GOOS != "windows" {
			fi, _ := os.Stat(p)
			if fi.Mode().Perm() != 0o600 {
				t.Fatalf("expected 0600 on %s, got %o", p, fi.Mode().Perm())
			}
		}
		got, exists, err := LoadConfigFile(p)
		if err != nil || !exists || got != want {
			t.Fatalf("LoadConfigFile(%s) mismatch: got=%+v exists=%v err=%v", p, got, exists, err)
		}
	}

	// Configure via Manager MUST NOT write config.json inside ./ups/ (which is mounted :ro into oscar!)
	mgr := NewManager(relDir, nil)
	mgr.ConfigPath = envCfgPath
	mgr.ProbeOverride = func(context.Context, Config) (ProbeReading, error) {
		pct := 100.0
		return ProbeReading{Driver: "nut", UPSName: "ups@localhost", Status: "ONLINE", BatteryPct: &pct, Message: "UPS is online (AC utility power)."}, nil
	}
	if _, err := mgr.Configure(context.Background(), want); err != nil {
		t.Fatalf("Configure failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(relDir, "ups", "config.json")); !os.IsNotExist(err) {
		t.Fatal("SECURITY VIOLATION: config file must NEVER be written inside ./ups/ bind mount!")
	}
}

func TestUPSFirstCrossingPollAndOrdered6StepShutdown(t *testing.T) {
	// First verify non-root fail-closed guard BEFORE status.json mutation when OSCAR_UPS_ALLOW_NONROOT is unset.
	if runtime.GOOS != "windows" && os.Geteuid() != 0 {
		t.Setenv("OSCAR_UPS_ALLOW_NONROOT", "")
		unprivDir := t.TempDir()
		unprivMgr := NewManager(unprivDir, nil)
		unprivMgr.ConfigPath = filepath.Join(unprivDir, "ups.env")
		if _, err := unprivMgr.ControlledShutdown(context.Background(), ShutdownOptions{DryRun: false}); err == nil {
			t.Fatal("expected non-root non-dry-run ControlledShutdown to fail closed")
		}
		if _, err := os.Stat(unprivMgr.StatusPath()); !os.IsNotExist(err) {
			t.Fatal("non-root fail-closed shutdown must NOT create or mutate ./ups/status.json")
		}
	}
	t.Setenv("OSCAR_UPS_ALLOW_NONROOT", "1")

	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "rel")
	_ = os.MkdirAll(relDir, 0o755)
	_ = os.WriteFile(filepath.Join(relDir, "compose.yaml"), []byte("services: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(relDir, "compose.tunnel.yaml"), []byte("services: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte("OSCAR_VERSION=4.6.0\n"), 0o600)

	r, err := oscarRt.NewRunner(relDir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	var calls []string
	r.ExecOverride = func(_ context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
		if stdin != nil {
			t.Fatalf("expected nil stdin on UPS docker call: %s %v", name, args)
		}
		joined := name + " " + strings.Join(args, " ")
		if strings.Contains(joined, "ps --status running --services") {
			return "gateway\noscar\npostgres\n", "", 0, nil
		}
		if strings.Contains(joined, "label=com.docker.compose.project=oscar-sandbox") {
			return "sandbox123\n", "", 0, nil
		}
		if strings.Contains(joined, "label=com.docker.compose.service=tunnel") {
			return "tunnel123\n", "", 0, nil
		}
		calls = append(calls, joined)
		return "", "", 0, nil
	}

	mgr := NewManager(relDir, r)
	mgr.ConfigPath = filepath.Join(tmp, "ups.env")
	mgr.LockDir = filepath.Join(tmp, "ups-shutdown.lock")
	mgr.SkipGatewayDrain = true
	powerOffCalled := false
	mgr.PowerOffFunc = func(context.Context) error {
		powerOffCalled = true
		return nil
	}

	// First-crossing-poll threshold check (preserving exact oscar-ups.{sh,ps1} behavior)
	cfg := Config{
		Enabled:           true,
		Driver:            "nut",
		Target:            "ups@localhost",
		AutoShutdown:      true,
		MinBatteryPct:     25,
		MinRuntimeSeconds: 300,
		PowerOffHost:      false,
	}
	_ = SaveConfigFile(mgr.ConfigPath, cfg)

	mgr.ProbeOverride = func(context.Context, Config) (ProbeReading, error) {
		pct := 18.0
		rt := 1800
		return ProbeReading{
			Driver:         "nut",
			UPSName:        "ups@localhost",
			Model:          "Eaton 5P",
			Status:         "ON_BATTERY",
			RawStatus:      "OB DISCHRG",
			OnBattery:      true,
			BatteryPct:     &pct,
			RuntimeSeconds: &rt,
		}, nil
	}

	// Dry-run poll breaches threshold on FIRST poll without invoking docker
	dryRes, err := mgr.Poll(context.Background(), true)
	if err != nil {
		t.Fatal(err)
	}
	if !dryRes.ShouldShutdown || dryRes.ShutdownRan || dryRes.Snapshot.Status != "LOW_BATTERY" || !dryRes.Snapshot.LowBattery {
		t.Fatalf("expected first-poll LOW_BATTERY breach under dry-run, got: %+v", dryRes)
	}
	if len(calls) != 0 {
		t.Fatalf("dry-run poll must not stop containers: %v", calls)
	}

	// Live ControlledShutdown executes exact 6-step order
	plan, err := mgr.ControlledShutdown(context.Background(), ShutdownOptions{NoHostPowerOff: true, Reason: "ordered-test"})
	if err != nil || len(plan) != 6 {
		t.Fatalf("ControlledShutdown failed: plan=%d err=%v", len(plan), err)
	}
	if powerOffCalled {
		t.Fatal("PowerOffFunc must NOT run when NoHostPowerOff=true / PowerOffHost=false")
	}

	after := mgr.ReadStatus()
	if after.Status != "SHUTTING_DOWN" || !after.ShutdownInProgress || !strings.Contains(after.Message, "ordered-test") {
		t.Fatalf("unexpected post-shutdown status: %+v", after)
	}
	// Previous model & battery carried forward into SHUTTING_DOWN snapshot
	if after.Model == nil || *after.Model != "Eaton 5P" || after.BatteryChargePct == nil || *after.BatteryChargePct != 18 {
		t.Fatalf("expected prior telemetry carried forward into SHUTTING_DOWN: %+v", after)
	}

	// Verify exact call order: sandbox(direct docker stop -t 10 <ids>) -> tunnel -> gateway -> oscar -> PG CHECKPOINT -> postgres
	if len(calls) != 6 {
		t.Fatalf("expected 6 ordered container shutdown steps, got %d:\n%s", len(calls), strings.Join(calls, "\n"))
	}
	checks := []struct {
		idx      int
		contains []string
		forbids  []string
	}{
		{0, []string{"docker stop -t 10 sandbox123"}, []string{"compose.sandbox.yaml", "--project-name oscar "}},
		{1, []string{"docker stop tunnel123"}, nil},
		{2, []string{"stop gateway"}, nil},
		{3, []string{"stop oscar"}, nil},
		{4, []string{"exec -T postgres", "IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password", "--username oscar_bootstrap --dbname gis", "CHECKPOINT;"}, []string{"-U oscar"}},
		{5, []string{"stop postgres"}, nil},
	}
	for _, c := range checks {
		for _, want := range c.contains {
			if !strings.Contains(calls[c.idx], want) {
				t.Errorf("step %d missing %q in %q", c.idx, want, calls[c.idx])
			}
		}
		for _, bad := range c.forbids {
			if strings.Contains(calls[c.idx], bad) {
				t.Errorf("step %d contains forbidden %q in %q", c.idx, bad, calls[c.idx])
			}
		}
	}

	// Symlink refusal on ups/status.json and ups/ directory
	if runtime.GOOS != "windows" {
		sentinel := filepath.Join(tmp, "sentinel.txt")
		_ = os.WriteFile(sentinel, []byte("UNTOUCHED\n"), 0o600)
		_ = os.Remove(filepath.Join(relDir, "ups", "status.json"))
		_ = os.Symlink(sentinel, filepath.Join(relDir, "ups", "status.json"))
		if _, err := mgr.Simulate(SimulateOptions{State: "ONLINE"}); err == nil {
			t.Fatal("expected Simulate to reject symlinked ups/status.json")
		}
		if got, _ := os.ReadFile(sentinel); string(got) != "UNTOUCHED\n" {
			t.Fatalf("sentinel modified via symlinked status.json!")
		}
	}
}

// TestUPSContractAndShimDelegation verifies Go ups.Manager directly across all 6 simulate states
// and sysfs ONLINE/ON_BATTERY/LOW_BATTERY poll cycles (exact 19-field JSON schema + 0600/0644
// permissions), and confirms slim dist/release/oscar-ups.sh delegates runtime verbs to oscar-ctl.
func TestUPSContractAndShimDelegation(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("Linux UPS contract and shim delegation test runs on Linux")
	}
	repoRoot, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	upsScript := filepath.Join(repoRoot, "dist", "release", "oscar-ups.sh")
	commonScript := filepath.Join(repoRoot, "dist", "release", "oscar-common.sh")
	if _, err := os.Stat(upsScript); err != nil {
		t.Skipf("oscar-ups.sh not found at %s", upsScript)
	}

	work := t.TempDir()
	relShim := filepath.Join(work, "rel-shim")
	relGo := filepath.Join(work, "rel-go")
	sysfsDir := filepath.Join(work, "sysfs")
	devDir := filepath.Join(sysfsDir, "hid-ups0")
	_ = os.MkdirAll(relShim, 0o755)
	_ = os.MkdirAll(relGo, 0o755)
	_ = os.MkdirAll(devDir, 0o755)

	for _, pair := range [][2]string{{upsScript, "oscar-ups.sh"}, {commonScript, "oscar-common.sh"}} {
		raw, rerr := os.ReadFile(pair[0])
		if rerr != nil {
			t.Fatal(rerr)
		}
		_ = os.WriteFile(filepath.Join(relShim, pair[1]), raw, 0o755)
	}

	// 1. Verify slim oscar-ups.sh shim delegates runtime verbs to OSCAR_CTL_BIN
	ctlLog := filepath.Join(work, "ups-shim.log")
	stubCtl := filepath.Join(work, "stub-oscar-ctl")
	_ = os.WriteFile(stubCtl, []byte("#!/usr/bin/env bash\nprintf 'dir=%s args=%s\\n' \"${OSCAR_RELEASE_DIR:-}\" \"$*\" >> \""+ctlLog+"\"\n"), 0o755)
	for _, args := range [][]string{
		{"status", "--json"},
		{"poll", "--dry-run"},
		{"simulate", "--state", "ONLINE"},
		{"shutdown", "--dry-run"},
		{"agent-watch"},
	} {
		cmd := exec.Command("bash", append([]string{filepath.Join(relShim, "oscar-ups.sh")}, args...)...)
		cmd.Env = append(os.Environ(), "OSCAR_CTL_BIN="+stubCtl)
		if out, cerr := cmd.CombinedOutput(); cerr != nil {
			t.Fatalf("slim oscar-ups.sh %v failed: %v\n%s", args, cerr, string(out))
		}
	}
	logRaw, err := os.ReadFile(ctlLog)
	if err != nil {
		t.Fatal(err)
	}
	logStr := string(logRaw)
	for _, want := range []string{
		"dir=" + relShim + " args=ups status --dir " + relShim + " --json",
		"dir=" + relShim + " args=ups poll --dir " + relShim + " --dry-run",
		"dir=" + relShim + " args=ups simulate --dir " + relShim + " --state ONLINE",
		"dir=" + relShim + " args=ups shutdown --dir " + relShim + " --dry-run",
		"dir=" + relShim + " args=ups agent-watch --dir " + relShim,
	} {
		if !strings.Contains(logStr, want) {
			t.Errorf("slim oscar-ups.sh missing expected delegation %q in:\n%s", want, logStr)
		}
	}

	goCfg := filepath.Join(work, "go-ups.env")
	t.Setenv("OSCAR_UPS_SYSFS_ROOT", sysfsDir)
	t.Setenv("OSCAR_UPS_ALLOW_NONROOT", "1")

	mgr := NewManager(relGo, nil)
	mgr.ConfigPath = goCfg
	mgr.LockDir = filepath.Join(work, "go.lock")

	requiredKeys := []string{
		"schemaVersion", "configured", "driver", "upsName", "model", "status", "rawStatus",
		"onBattery", "lowBattery", "replaceBattery", "overload", "shutdownInProgress",
		"batteryChargePct", "batteryRuntimeSeconds", "loadPct", "inputVoltage",
		"shutdownPolicy", "updatedAt", "message",
	}

	// 2. Verify all 6 simulate states emit exact 19-field JSON schema & 0644 permissions
	statusPath := filepath.Join(relGo, "ups", "status.json")
	for _, st := range []string{"ONLINE", "ON_BATTERY", "LOW_BATTERY", "SHUTTING_DOWN", "COMMS_LOST", "UNCONFIGURED"} {
		if _, err := mgr.Simulate(SimulateOptions{State: st}); err != nil {
			t.Fatalf("Go Simulate(%s): %v", st, err)
		}
		fi, err := os.Stat(statusPath)
		if err != nil || fi.Mode().Perm() != 0o644 {
			t.Fatalf("simulate %s expected 0644 on status.json, got %v err=%v", st, fi.Mode().Perm(), err)
		}
		raw, err := os.ReadFile(statusPath)
		if err != nil {
			t.Fatal(err)
		}
		var doc map[string]any
		if err := json.Unmarshal(raw, &doc); err != nil {
			t.Fatalf("simulate %s unmarshal: %v", st, err)
		}
		for _, k := range requiredKeys {
			if _, ok := doc[k]; !ok {
				t.Errorf("simulate %s missing key %q", st, k)
			}
		}
		if doc["status"] != st {
			t.Errorf("simulate %s status mismatch: got %v", st, doc["status"])
		}
		if doc["configured"] != (st != "UNCONFIGURED") {
			t.Errorf("simulate %s configured mismatch: got %v", st, doc["configured"])
		}
	}

	// 3. Verify sysfs configure (0600 ups.env) + poll ONLINE -> ON_BATTERY -> LOW_BATTERY
	_ = os.WriteFile(filepath.Join(devDir, "type"), []byte("UPS\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "status"), []byte("Charging\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "capacity"), []byte("96\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "time_to_empty_now"), []byte("3600\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "manufacturer"), []byte("APC\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "model_name"), []byte("Smart-UPS 1500\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "input_voltage_now"), []byte("120500000\n"), 0o644)

	snapOnline, err := mgr.Configure(context.Background(), Config{
		Enabled:           true,
		Driver:            "sysfs",
		Target:            "hid-ups0",
		AutoShutdown:      true,
		MinBatteryPct:     25,
		MinRuntimeSeconds: 420,
		PowerOffHost:      false,
	})
	if err != nil {
		t.Fatal(err)
	}
	cfgFi, err := os.Stat(goCfg)
	if err != nil || cfgFi.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 on ups.env, got %v err=%v", cfgFi.Mode().Perm(), err)
	}
	if snapOnline.Status != "ONLINE" || snapOnline.Model == nil || *snapOnline.Model != "APC Smart-UPS 1500" || snapOnline.BatteryChargePct == nil || *snapOnline.BatteryChargePct != 96 {
		t.Fatalf("unexpected ONLINE snapshot: %+v", snapOnline)
	}

	// ON_BATTERY
	_ = os.WriteFile(filepath.Join(devDir, "status"), []byte("Discharging\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "capacity"), []byte("65\n"), 0o644)
	_ = os.WriteFile(filepath.Join(devDir, "time_to_empty_now"), []byte("1800\n"), 0o644)
	resBatt, err := mgr.Poll(context.Background(), true)
	if err != nil || resBatt.Snapshot.Status != "ON_BATTERY" || !resBatt.Snapshot.OnBattery || resBatt.ShouldShutdown {
		t.Fatalf("unexpected ON_BATTERY poll: res=%+v err=%v", resBatt, err)
	}

	// LOW_BATTERY threshold breach
	_ = os.WriteFile(filepath.Join(devDir, "capacity"), []byte("18\n"), 0o644)
	resLow, err := mgr.Poll(context.Background(), true)
	if err != nil || resLow.Snapshot.Status != "LOW_BATTERY" || !resLow.Snapshot.LowBattery || !resLow.ShouldShutdown {
		t.Fatalf("expected Go Poll breach, got res=%+v err=%v", resLow, err)
	}
}

func TestUPSAgentWatchDisabledAndCancelled(t *testing.T) {
	t.Setenv("OSCAR_UPS_ALLOW_NONROOT", "1")
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "rel")
	_ = os.MkdirAll(relDir, 0o755)
	cfgPath := filepath.Join(tmp, "ups.env")

	mgr := NewManager(relDir, nil)
	mgr.ConfigPath = cfgPath

	// 1. Disabled config exits cleanly without polling
	polled := 0
	mgr.ProbeOverride = func(context.Context, Config) (ProbeReading, error) {
		polled++
		return ProbeReading{Status: "ONLINE"}, nil
	}
	if err := mgr.AgentWatch(context.Background(), 10*time.Millisecond); err != nil {
		t.Fatalf("AgentWatch with disabled config failed: %v", err)
	}
	if polled != 0 {
		t.Fatalf("expected 0 polls when disabled, got %d", polled)
	}

	// 2. Enabled config polls at least once and exits cleanly when context is cancelled
	_ = SaveConfigFile(cfgPath, Config{
		Enabled:           true,
		Driver:            "auto",
		AutoShutdown:      false,
		MinBatteryPct:     20,
		MinRuntimeSeconds: 300,
	})
	ctx, cancel := context.WithCancel(context.Background())
	mgr.ProbeOverride = func(context.Context, Config) (ProbeReading, error) {
		polled++
		cancel()
		pct := 100.0
		return ProbeReading{Driver: "nut", UPSName: "ups@localhost", Status: "ONLINE", BatteryPct: &pct, Message: "Online."}, nil
	}
	if err := mgr.AgentWatch(ctx, 10*time.Millisecond); err != nil {
		t.Fatalf("AgentWatch with enabled config failed: %v", err)
	}
	if polled != 1 {
		t.Fatalf("expected 1 poll before context cancel, got %d", polled)
	}
	if got := mgr.ReadStatus(); got.Status != "ONLINE" {
		t.Fatalf("expected ONLINE status written by AgentWatch, got %+v", got)
	}
}

func TestStopSandboxIfRunningDirectContainerStop(t *testing.T) {
	tmp := t.TempDir()
	runner := &oscarRt.Runner{ReleaseDir: tmp, Backend: oscarRt.BackendNativeDocker, ProjectName: "oscar"}

	// Case 1: multiple sandbox containers (CRLF + blank lines) -> single `docker stop -t 10 id1 id2` without compose.sandbox.yaml
	var calls []string
	runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		if strings.Contains(joined, "label=com.docker.compose.project=oscar-sandbox") {
			return "sb_oscar_1\r\n  \nsb_gw_2\n", "", 0, nil
		}
		calls = append(calls, joined)
		return "", "", 0, nil
	}
	mgr := NewManager(tmp, runner)
	mgr.stopSandboxIfRunning(context.Background())
	if len(calls) != 1 {
		t.Fatalf("expected 1 docker stop call for sandbox IDs, got %d: %v", len(calls), calls)
	}
	if calls[0] != "docker stop -t 10 sb_oscar_1 sb_gw_2" {
		t.Fatalf("unexpected sandbox stop command: %q", calls[0])
	}

	// Case 2: no running sandbox containers -> zero docker stop calls
	calls = nil
	runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		if strings.Contains(joined, "label=com.docker.compose.project=oscar-sandbox") {
			return "   \n", "", 0, nil
		}
		calls = append(calls, joined)
		return "", "", 0, nil
	}
	mgr.stopSandboxIfRunning(context.Background())
	if len(calls) != 0 {
		t.Fatalf("expected 0 stop calls when no sandbox containers running, got %v", calls)
	}
}

func TestParseWin32SystemPowerStatusLowVsCriticalBatteryFlag(t *testing.T) {
	cfg := Config{
		Enabled:           true,
		Driver:            "win32",
		AutoShutdown:      true,
		MinBatteryPct:     20,
		MinRuntimeSeconds: 300,
	}

	// 1. On battery at 28% with Win32 BATTERY_FLAG_LOW (0x02, <33%) and 600s runtime:
	// MUST NOT trigger premature shutdown ahead of MinBatteryPct=20.
	rLow, err := ParseWin32SystemPowerStatus("", 0, 0x02, 28, 600)
	if err != nil {
		t.Fatalf("ParseWin32SystemPowerStatus(low 28%%): %v", err)
	}
	if !rLow.OnBattery || rLow.LowBattery || rLow.Status != "ON_BATTERY" {
		t.Fatalf("expected ON_BATTERY with LowBattery=false for BATTERY_FLAG_LOW (0x02) at 28%%, got %+v", rLow)
	}
	snap, reason, shouldStop := EvaluatePolicy(rLow, cfg, "2026-12-22T12:00:00Z")
	if shouldStop || reason != "" || snap.Status != "ON_BATTERY" {
		t.Fatalf("BATTERY_FLAG_LOW at 28%% must not trigger shutdown with MinBatteryPct=20: status=%s reason=%q stop=%v",
			snap.Status, reason, shouldStop)
	}

	// 2. On battery at 20% with BATTERY_FLAG_LOW (0x02): EvaluatePolicy honors MinBatteryPct=20.
	rThresh, err := ParseWin32SystemPowerStatus("USB-UPS", 0, 0x02, 20, 600)
	if err != nil {
		t.Fatalf("ParseWin32SystemPowerStatus(20%%): %v", err)
	}
	snap2, reason2, shouldStop2 := EvaluatePolicy(rThresh, cfg, "2026-12-22T12:00:00Z")
	if !shouldStop2 || snap2.Status != "LOW_BATTERY" || !strings.Contains(reason2, "20% <= threshold 20%") {
		t.Fatalf("expected threshold shutdown at 20%%, got status=%s reason=%q stop=%v", snap2.Status, reason2, shouldStop2)
	}

	// 3. On battery with Win32 BATTERY_FLAG_CRITICAL (0x04, <5%): triggers immediate hardware LowBattery shutdown.
	rCrit, err := ParseWin32SystemPowerStatus("", 0, 0x04, 4, 90)
	if err != nil {
		t.Fatalf("ParseWin32SystemPowerStatus(critical): %v", err)
	}
	if !rCrit.LowBattery || rCrit.Status != "LOW_BATTERY" {
		t.Fatalf("expected LowBattery=true + LOW_BATTERY for BATTERY_FLAG_CRITICAL (0x04), got %+v", rCrit)
	}
	snap3, _, shouldStop3 := EvaluatePolicy(rCrit, cfg, "2026-12-22T12:00:00Z")
	if !shouldStop3 || snap3.Status != "LOW_BATTERY" {
		t.Fatalf("expected shutdown on BATTERY_FLAG_CRITICAL, got status=%s stop=%v", snap3.Status, shouldStop3)
	}

	// 4. On AC power even with critical flag (e.g. recovering from <5%): ONLINE, no shutdown.
	rAcCrit, err := ParseWin32SystemPowerStatus("", 1, 0x04|0x08, 4, 0xFFFFFFFF)
	if err != nil {
		t.Fatalf("ParseWin32SystemPowerStatus(AC critical): %v", err)
	}
	if rAcCrit.OnBattery || rAcCrit.Status != "ONLINE" || rAcCrit.RuntimeSeconds != nil {
		t.Fatalf("expected ONLINE on AC power, got %+v", rAcCrit)
	}
	_, _, shouldStopAc := EvaluatePolicy(rAcCrit, cfg, "2026-12-22T12:00:00Z")
	if shouldStopAc {
		t.Fatal("must not shut down while on AC power")
	}

	// 5. No battery (128) or unknown (255) returns error.
	if _, err := ParseWin32SystemPowerStatus("", 1, 128, 255, 0xFFFFFFFF); err == nil {
		t.Fatal("expected error for BatteryFlag=128 (no battery)")
	}
	if _, err := ParseWin32SystemPowerStatus("", 1, 255, 255, 0xFFFFFFFF); err == nil {
		t.Fatal("expected error for BatteryFlag=255 (unknown)")
	}
}
