// Package ops consolidates OSCAR's operational extension workflows:
// Training Sandbox, Multi-Tenant Academy, RPM Edge Proxy, Remote Access Tunnel,
// Ubuntu OS Patch Manager, Linux Host Network/Device Helpers, and macOS Lima VM control.
package ops

import (
	"context"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// Controller drives Compose-based extensions and host utilities cleanly via Runner.
type Controller struct {
	ReleaseDir string
	Runner     *oscarRt.Runner
}

// NewController constructs an ops Controller bound to releaseDir.
func NewController(releaseDir string, r *oscarRt.Runner) *Controller {
	return &Controller{ReleaseDir: releaseDir, Runner: r}
}

// --- Training Sandbox (ephemeral :8444, zero production residue) ---

func (c *Controller) Sandbox(ctx context.Context, action string) (string, error) {
	if c.Runner == nil {
		return "", errors.New("sandbox runner is not configured")
	}
	// CRITICAL SAFETY INVARIANT: NEVER run sandbox Compose commands (especially `down -v`)
	// against the default "oscar" production Compose project!
	sbRunner := *c.Runner
	sbRunner.ProjectName = "oscar-sandbox"
	files := []string{"compose.sandbox.yaml"}
	switch strings.ToLower(action) {
	case "start":
		out, _, err := sbRunner.Compose(ctx, files, nil, "up", "-d")
		return out, err
	case "stop", "reset":
		out, _, err := sbRunner.Compose(ctx, files, nil, "down", "-v", "--remove-orphans")
		return out, err
	case "status":
		out, _, err := sbRunner.Compose(ctx, files, nil, "ps")
		return out, err
	default:
		return "", fmt.Errorf("unknown sandbox action %q (expected start, stop, status, reset)", action)
	}
}

// --- Multi-Tenant OSCAR Academy ---

func (c *Controller) Academy(ctx context.Context, action string, mode string, maxSessions int) (string, error) {
	files := []string{"compose.academy.yaml"}
	if mode == "tunnel" {
		files = append(files, "compose.academy-tunnel.yaml")
	}
	switch strings.ToLower(action) {
	case "init":
		if maxSessions <= 0 {
			maxSessions = 4
		}
		cfg := map[string]any{
			"mode":        fallback(mode, "standalone"),
			"maxSessions": maxSessions,
			"updatedUtc":  time.Now().UTC().Format(time.RFC3339),
		}
		raw, _ := json.MarshalIndent(cfg, "", "  ")
		p := filepath.Join(c.ReleaseDir, ".academy-config.json")
		if err := oscarRt.AtomicWriteFile(p, append(raw, '\n'), 0o600); err != nil {
			return "", err
		}
		return fmt.Sprintf("Academy initialized (mode=%s, maxSessions=%d)", cfg["mode"], maxSessions), nil
	case "start":
		out, _, err := c.Runner.Compose(ctx, files, nil, "up", "-d")
		return out, err
	case "stop":
		out, _, err := c.Runner.Compose(ctx, files, nil, "down", "--remove-orphans")
		return out, err
	case "status", "sessions":
		out, _, err := c.Runner.Compose(ctx, files, nil, "ps")
		return out, err
	default:
		return "", fmt.Errorf("unknown academy action %q (expected init, start, stop, status, sessions)", action)
	}
}

// --- RPM Edge Proxy ---

type RPMRoute struct {
	LaneName   string `json:"laneName"`
	TargetHost string `json:"targetHost"`
	TargetPort int    `json:"targetPort"`
	ListenPort int    `json:"listenPort"`
}

func (c *Controller) RPMProxyConfigure(fromCSV, mode string) ([]RPMRoute, error) {
	if fromCSV == "" {
		return nil, errors.New("--from-csv is required for rpm-proxy configure")
	}
	f, err := os.Open(fromCSV)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	rows, err := csv.NewReader(f).ReadAll()
	if err != nil {
		return nil, err
	}
	var routes []RPMRoute
	listenPort := 16001
	for i, row := range rows {
		if i == 0 || len(row) < 2 {
			continue
		}
		lane := strings.TrimSpace(row[0])
		host := strings.TrimSpace(row[1])
		if lane == "" || host == "" {
			continue
		}
		tPort := 1601
		if len(row) >= 3 {
			if p, err := strconv.Atoi(strings.TrimSpace(row[2])); err == nil && p > 0 {
				tPort = p
			}
		}
		routes = append(routes, RPMRoute{
			LaneName:   lane,
			TargetHost: host,
			TargetPort: tPort,
			ListenPort: listenPort,
		})
		listenPort++
	}
	cfg := map[string]any{
		"schemaVersion": 1,
		"mode":          fallback(mode, "port-map"),
		"routes":        routes,
		"generatedUtc":  time.Now().UTC().Format(time.RFC3339),
	}
	raw, _ := json.MarshalIndent(cfg, "", "  ")
	if err := oscarRt.AtomicWriteFile(filepath.Join(c.ReleaseDir, "rpm-proxy-routes.json"), append(raw, '\n'), 0o600); err != nil {
		return nil, err
	}
	return routes, nil
}

func (c *Controller) RPMProxy(ctx context.Context, action string) (string, error) {
	files := []string{"compose.rpm-proxy.yaml"}
	switch strings.ToLower(action) {
	case "start":
		out, _, err := c.Runner.Compose(ctx, files, nil, "up", "-d")
		return out, err
	case "restart":
		out, _, err := c.Runner.Compose(ctx, files, nil, "restart")
		return out, err
	case "stop":
		out, _, err := c.Runner.Compose(ctx, files, nil, "down")
		return out, err
	case "status":
		out, _, err := c.Runner.Compose(ctx, files, nil, "ps")
		return out, err
	default:
		return "", fmt.Errorf("unknown rpm-proxy action %q (expected configure, start, restart, stop, status)", action)
	}
}

// --- Remote Access Tunnel ---

func (c *Controller) RemoteAccess(ctx context.Context, action string) (string, error) {
	files := []string{"compose.tunnel.yaml"}
	switch strings.ToLower(action) {
	case "start":
		out, _, err := c.Runner.Compose(ctx, files, nil, "up", "-d")
		return out, err
	case "stop", "disable":
		out, _, err := c.Runner.Compose(ctx, files, nil, "down")
		return out, err
	case "status":
		out, _, err := c.Runner.Compose(ctx, files, nil, "ps")
		return out, err
	default:
		return "", fmt.Errorf("unknown remote-access action %q (expected enroll, start, stop, disable, status)", action)
	}
}

// --- OS Patch Status / Manifest (Ubuntu/Debian Linux) ---

type OSPatchStatus struct {
	OS                   string `json:"os"`
	RebootRequired       bool   `json:"rebootRequired"`
	PendingTotalUpdates  int    `json:"pendingTotalUpdates"`
	PendingSecurityCount int    `json:"pendingSecurityUpdates"`
	CheckedAtUTC         string `json:"checkedAtUtc"`
}

func (c *Controller) OSPatchStatus(ctx context.Context, refreshApt bool) (OSPatchStatus, error) {
	st := OSPatchStatus{
		OS:           runtime.GOOS,
		CheckedAtUTC: time.Now().UTC().Format(time.RFC3339),
	}
	if runtime.GOOS != "linux" {
		return st, nil
	}
	if _, err := os.Stat("/var/run/reboot-required"); err == nil {
		st.RebootRequired = true
	}
	if refreshApt {
		cctx, cancel := context.WithTimeout(ctx, 120*time.Second)
		defer cancel()
		_ = exec.CommandContext(cctx, "apt-get", "update", "-qq").Run()
	}
	if _, err := exec.LookPath("apt"); err == nil {
		cctx, cancel := context.WithTimeout(ctx, 20*time.Second)
		defer cancel()
		if out, err := exec.CommandContext(cctx, "apt", "list", "--upgradable").Output(); err == nil {
			for _, ln := range strings.Split(string(out), "\n") {
				if strings.Contains(ln, "[upgradable") {
					st.PendingTotalUpdates++
					if strings.Contains(strings.ToLower(ln), "security") {
						st.PendingSecurityCount++
					}
				}
			}
		}
	}
	return st, nil
}

// --- Network Interface Inspection (`identify-nics`) ---

type NICInfo struct {
	Name   string   `json:"name"`
	MAC    string   `json:"mac"`
	Flags  string   `json:"flags"`
	Addrs  []string `json:"addrs"`
	IsUp   bool     `json:"isUp"`
}

func IdentifyNICs() ([]NICInfo, error) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	var out []NICInfo
	for _, iface := range ifaces {
		if iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		var addrs []string
		if rawAddrs, err := iface.Addrs(); err == nil {
			for _, a := range rawAddrs {
				addrs = append(addrs, a.String())
			}
		}
		out = append(out, NICInfo{
			Name:  iface.Name,
			MAC:   iface.HardwareAddr.String(),
			Flags: iface.Flags.String(),
			Addrs: addrs,
			IsUp:  iface.Flags&net.FlagUp != 0,
		})
	}
	return out, nil
}

// --- macOS Lima VM (`oscar-linux`) Control ---

// RenderLimaVMConfig produces OSCAR's canonical isolated ext4 Lima VM spec
// (`mounts: []` to avoid virtiofs PostgreSQL corruption & stale inode hazards).
func RenderLimaVMConfig(cpus int, memGiB int, diskGiB int) string {
	if cpus <= 0 {
		cpus = 4
	}
	if memGiB <= 0 {
		memGiB = 12
	}
	if diskGiB <= 0 {
		diskGiB = 120
	}
	return fmt.Sprintf(`vmType: "vz"
cpus: %d
memory: "%dGiB"
disk: "%dGiB"
mounts: []
containerd:
  system: false
  user: false
images:
  - location: "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-arm64.img"
    arch: "aarch64"
  - location: "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img"
    arch: "x86_64"
`, cpus, memGiB, diskGiB)
}

func fallback(s, def string) string {
	if strings.TrimSpace(s) == "" {
		return def
	}
	return strings.TrimSpace(s)
}
