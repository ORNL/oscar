package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/cli"
	"github.com/ORNL/oscar/oscar-ctl/pkg/hostadmin"
	"github.com/ORNL/oscar/oscar-ctl/pkg/hosthealth"
	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/ops"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	"github.com/ORNL/oscar/oscar-ctl/pkg/storage"
	"github.com/ORNL/oscar/oscar-ctl/pkg/update"
	"github.com/ORNL/oscar/oscar-ctl/pkg/ups"
	"github.com/ORNL/oscar/oscar-ctl/pkg/usbbackup"
)

func resolveReleaseDir(flagVal string) string {
	if strings.TrimSpace(flagVal) != "" {
		return flagVal
	}
	if env := strings.TrimSpace(os.Getenv("OSCAR_RELEASE_DIR")); env != "" {
		return env
	}
	return "."
}

func cmdInitOrUpgrade(isUpgrade bool, args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("init", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	hostname := fs.String("hostname", "", "OSCAR hostname")
	port := fs.Int("port", 0, "HTTPS port")
	tlsMode := fs.String("tls-mode", "", "TLS mode (self-signed|import)")
	certPath := fs.String("certificate", "", "imported certificate PEM path")
	keyPath := fs.String("private-key", "", "imported private key PEM path")
	noAutoSANs := fs.Bool("no-auto-network-sans", false, "disable automatic LAN/Tailscale SAN discovery")
	addHosts := fs.Bool("add-hosts-entry", false, "add /etc/hosts mapping")
	skipHosts := fs.Bool("skip-hosts-entry", false, "skip /etc/hosts mapping")
	rotateKey := fs.Bool("rotate-key", false, "rotate TLS leaf private key")
	tz := fs.String("timezone", "", "timezone")
	backupMode := fs.String("backup-mode", "", "backup mode (disabled|single|continual)")
	backupDir := fs.String("backup-dir", "", "absolute backup directory")
	archiveDir := fs.String("archive-dir", "", "archive directory")
	adminPW := fs.String("admin-password", "", "OSCAR web admin password")
	adminPWHash := fs.String("admin-password-hash", "", "pre-hashed PBKDF2 admin password")
	fedURL := fs.String("federation-hub-url", "", "optional Federation Hub URL")
	rtMode := fs.String("runtime", "auto", "container runtime (auto|docker|wsl-native|docker-desktop|lima)")
	skipVerify := fs.Bool("skip-verify", false, "skip SHA256SUMS pre-check")
	var sans multiStringFlag
	fs.Var(&sans, "tls-san", "additional TLS SAN (repeatable)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	tlsModeExplicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "tls-mode" {
			tlsModeExplicit = true
		}
	})
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	if err := mgr.InitOrUpgrade(context.Background(), lifecycle.InitOptions{
		Hostname:          *hostname,
		Port:              *port,
		TLSMode:           *tlsMode,
		TLSModeExplicit:   tlsModeExplicit,
		CertificatePath:   *certPath,
		PrivateKeyPath:    *keyPath,
		TLSSANs:           sans,
		NoAutoNetworkSANs: *noAutoSANs,
		AddHostsEntry:     *addHosts,
		SkipHostsEntry:    *skipHosts,
		RotateKey:         *rotateKey,
		Timezone:          *tz,
		BackupMode:        *backupMode,
		BackupDir:         *backupDir,
		ArchiveDir:        *archiveDir,
		AdminPassword:     *adminPW,
		AdminPasswordHash: *adminPWHash,
		FederationHubURL:  *fedURL,
		IsUpgrade:         isUpgrade,
		SkipVerify:        *skipVerify,
	}); err != nil {
		return err
	}
	verb := "initialized"
	if isUpgrade {
		verb = "upgraded"
	}
	fmt.Fprintf(stdout, "OSCAR deployment %s cleanly in %s.\n", verb, mgr.Runner.ReleaseDir)
	return nil
}

func cmdRefreshTLS(args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("refresh-tls", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	hostname := fs.String("hostname", "", "OSCAR hostname or IP address")
	tlsMode := fs.String("tls-mode", "", "TLS mode (self-signed|import)")
	certPath := fs.String("certificate", "", "imported certificate PEM path")
	keyPath := fs.String("private-key", "", "imported private key PEM path")
	noAutoSANs := fs.Bool("no-auto-network-sans", false, "disable automatic LAN/Tailscale SAN discovery")
	addHosts := fs.Bool("add-hosts-entry", false, "add /etc/hosts mapping")
	skipHosts := fs.Bool("skip-hosts-entry", false, "skip /etc/hosts mapping")
	rotateKey := fs.Bool("rotate-key", false, "rotate TLS leaf private key")
	asJSON := fs.Bool("json", false, "output JSON")
	var sans multiStringFlag
	fs.Var(&sans, "tls-san", "additional TLS SAN (repeatable or comma-separated)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	tlsModeExplicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "tls-mode" {
			tlsModeExplicit = true
		}
	})
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	res, err := mgr.RefreshTLS(context.Background(), lifecycle.RefreshTLSOptions{
		Hostname:          *hostname,
		TLSMode:           *tlsMode,
		TLSModeExplicit:   tlsModeExplicit,
		CertificatePath:   *certPath,
		PrivateKeyPath:    *keyPath,
		ExtraSANs:         sans,
		NoAutoNetworkSANs: *noAutoSANs,
		AddHostsEntry:     *addHosts,
		SkipHostsEntry:    *skipHosts,
		RotateKey:         *rotateKey,
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintln(stdout, res.Message)
	for _, w := range res.Warnings {
		fmt.Fprintf(stderr, "WARNING: %s\n", w)
	}
	if res.PreservedCA {
		fmt.Fprintf(stdout, "To replace it with a renewed CA certificate, run:\n  oscar-ctl refresh-tls --hostname %s --tls-mode import --certificate /path/to/fullchain.pem --private-key /path/to/privkey.pem\n", res.Hostname)
		fmt.Fprintln(stdout, "To intentionally revert to a self-signed certificate, pass --tls-mode self-signed explicitly.")
		return nil
	}
	if res.Inspection != nil {
		fmt.Fprintf(stdout, "TLS refreshed: spkiSha256=%s notAfter=%s\n", res.Inspection.SPKISHA256Base64, res.Inspection.NotAfter.Format(time.RFC3339))
	}
	return nil
}

func cmdLifecycleSimple(action string, args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet(action, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	asJSON := fs.Bool("json", false, "output JSON")
	service := fs.String("service", "", "container service name")
	tail := fs.Int("tail", 200, "log line count")
	follow := fs.Bool("follow", false, "follow logs")
	newPW := fs.String("password", "", "new OSCAR admin password")
	outPath := fs.String("output", "", "output file path")
	format := fs.String("format", "html", "site-reference format (html|json)")
	lang := fs.String("lang", "en", "site-reference language")
	if err := fs.Parse(args); err != nil {
		return err
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	ctx := context.Background()
	switch action {
	case "check", "host-check":
		rep := mgr.Check(ctx)
		if *asJSON {
			return writeJSON(stdout, rep)
		}
		fmt.Fprintf(stdout, "OSCAR Host Check (%s, backend=%s, version=%s): OK=%v\n", rep.ReleaseDir, rep.Backend, rep.Version, rep.OK)
		for _, w := range rep.Warnings {
			fmt.Fprintf(stdout, "  WARN: %s\n", w)
		}
		for _, e := range rep.Errors {
			fmt.Fprintf(stdout, "  ERROR: %s\n", e)
		}
		if !rep.OK {
			return errors.New("host check reported errors")
		}
		return nil
	case "verify":
		res, err := mgr.Verify()
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, res)
		}
		fmt.Fprintf(stdout, "Verified %d files (manifest %s).\n", res.VerifiedFiles, res.ManifestHash)
		return nil
	case "start":
		return mgr.Start(ctx)
	case "stop":
		return mgr.Stop(ctx)
	case "restart":
		return mgr.Restart(ctx)
	case "status":
		out, err := mgr.Status(ctx, *asJSON)
		if err != nil {
			return err
		}
		fmt.Fprint(stdout, out)
		return nil
	case "logs":
		return mgr.Logs(ctx, *service, *tail, *follow, stdout, stderr)
	case "reset-admin-password":
		if *newPW == "" {
			return errors.New("--password is required (at least 14 characters)")
		}
		if err := mgr.ResetAdminPassword(ctx, *newPW); err != nil {
			return err
		}
		fmt.Fprintln(stdout, "OSCAR web admin password updated cleanly.")
		return nil
	case "support-bundle":
		p, err := mgr.CollectSupportBundle(ctx, *outPath)
		if err != nil {
			return err
		}
		fmt.Fprintf(stdout, "Redacted support bundle written: %s\n", p)
		return nil
	case "site-reference":
		res, err := mgr.GenerateSiteReference(*format, *lang, *outPath)
		if err != nil {
			return err
		}
		fmt.Fprintln(stdout, res)
		return nil
	default:
		return fmt.Errorf("unknown lifecycle command %q", action)
	}
}

func cmdUPS(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: oscar-ctl ups <configure|status|poll|simulate|shutdown|disable>")
	}
	sub := strings.ToLower(args[0])
	fs := flag.NewFlagSet("ups "+sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	driver := fs.String("driver", "auto", "UPS driver (auto|nut|apcupsd|sysfs|pmset|win32)")
	target := fs.String("target", "", "UPS target name")
	minPct := fs.Int("min-battery-pct", 20, "minimum battery percent threshold")
	minRt := fs.Int("min-runtime-seconds", 300, "minimum runtime seconds threshold")
	autoSD := fs.Bool("auto-shutdown", true, "enable controlled shutdown")
	powerOff := fs.Bool("power-off-host", false, "power off host after container shutdown")
	state := fs.String("state", "ONLINE", "simulated UPS state")
	dryRun := fs.Bool("dry-run", false, "dry-run controlled shutdown")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	relDir := resolveReleaseDir(*dir)
	r, _ := oscarRt.NewRunner(relDir, "auto")
	mgr := ups.NewManager(relDir, r)
	ctx := context.Background()

	switch sub {
	case "configure":
		snap, err := mgr.Configure(ctx, ups.Config{
			Driver:              *driver,
			Target:              *target,
			MinBatteryPct:       *minPct,
			MinRuntimeSeconds:   *minRt,
			AutoShutdownEnabled: *autoSD,
			PowerOffHost:        *powerOff,
		})
		if err != nil {
			return err
		}
		return writeJSON(stdout, snap)
	case "status":
		return writeJSON(stdout, mgr.ReadStatus())
	case "poll":
		snap, err := mgr.Poll(ctx)
		if err != nil {
			return err
		}
		return writeJSON(stdout, snap)
	case "simulate":
		snap, err := mgr.Simulate(*state)
		if err != nil {
			return err
		}
		return writeJSON(stdout, snap)
	case "shutdown":
		plan, err := mgr.ControlledShutdown(ctx, *dryRun)
		for _, step := range plan {
			fmt.Fprintln(stdout, step)
		}
		return err
	case "disable":
		snap, err := mgr.Disable()
		if err != nil {
			return err
		}
		return writeJSON(stdout, snap)
	default:
		return fmt.Errorf("unknown ups subcommand %q", sub)
	}
}

func cmdHostHealth(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: oscar-ctl host-health <snapshot|status>")
	}
	sub := strings.ToLower(args[0])
	fs := flag.NewFlagSet("host-health "+sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	col := hosthealth.NewCollector(resolveReleaseDir(*dir))
	switch sub {
	case "snapshot":
		snap, err := col.CollectAndPublish(context.Background())
		if err != nil {
			return err
		}
		return writeJSON(stdout, snap)
	case "status":
		if snap, ok := col.ReadStatus(); ok {
			return writeJSON(stdout, snap)
		}
		return writeJSON(stdout, map[string]any{"schemaVersion": 1, "available": false})
	default:
		return fmt.Errorf("unknown host-health subcommand %q", sub)
	}
}

func buildHostAdminExecutor(relDir string, lifecycleMgr *lifecycle.Manager) hostadmin.ActionExecutor {
	return func(ctx context.Context, action string, params map[string]any) (string, int, map[string]any, error) {
		switch action {
		case "host-health-refresh":
			snap, err := hosthealth.NewCollector(relDir).CollectAndPublish(ctx)
			if err != nil {
				return "", 1, nil, err
			}
			return "host-health refreshed", 0, map[string]any{"updatedAt": snap.UpdatedAt}, nil
		case "ups-status":
			snap := ups.NewManager(relDir, nil).ReadStatus()
			return snap.Status, 0, map[string]any{"status": snap.Status}, nil
		case "ups-dry-run":
			plan, err := ups.NewManager(relDir, nil).ControlledShutdown(ctx, true)
			return strings.Join(plan, "\n"), 0, nil, err
		case "tls-refresh":
			sans, rotateKey, err := hostadmin.ParseTLSRefreshParams(params)
			if err != nil {
				return "", 2, nil, err
			}
			mgr := lifecycleMgr
			if mgr == nil {
				mgr, err = lifecycle.NewManager(relDir, "auto")
				if err != nil {
					return "", 1, nil, err
				}
			}
			res, err := mgr.RefreshTLS(ctx, lifecycle.RefreshTLSOptions{
				ExtraSANs: sans,
				RotateKey: rotateKey,
			})
			if err != nil {
				return "", 1, nil, err
			}
			sanOut := sans
			if sanOut == nil {
				sanOut = []string{}
			}
			data := map[string]any{
				"sanList":          sanOut,
				"hostname":         res.Hostname,
				"preservedCa":      res.PreservedCA,
				"gatewayRecreated": res.GatewayRecreated,
			}
			if res.Inspection != nil {
				data["spkiSha256"] = res.Inspection.SPKISHA256Base64
				data["notAfter"] = res.Inspection.NotAfter.Format(time.RFC3339)
				data["origin"] = res.Inspection.Origin
			}
			if len(res.Warnings) > 0 {
				data["warnings"] = res.Warnings
			}
			return res.Message, 0, data, nil
		case "archive-status":
			sm, err := storage.NewManager(relDir, nil)
			if err != nil {
				return "", 1, nil, err
			}
			st, err := sm.ArchiveStatus()
			if err != nil {
				return "", 1, nil, err
			}
			return fmt.Sprintf("generations=%d files=%d", st.GenerationCount, st.TotalFiles), 0, map[string]any{"generationCount": st.GenerationCount}, nil
		default:
			return fmt.Sprintf("dispatched %s", action), 0, nil, nil
		}
	}
}

func cmdHostAdmin(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: oscar-ctl host-admin <status|process-once>")
	}
	sub := strings.ToLower(args[0])
	fs := flag.NewFlagSet("host-admin "+sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	relDir := resolveReleaseDir(*dir)
	ef, _ := oscarRt.LoadEnvFile(filepath.Join(relDir, ".env"))
	ver := "unknown"
	if ef != nil {
		ver = ef.Get("OSCAR_VERSION", "unknown")
	}
	broker := hostadmin.NewBroker(relDir, ver, buildHostAdminExecutor(relDir, nil))
	switch sub {
	case "status":
		return writeJSON(stdout, broker.ReadStatus())
	case "process-once", "agent-tick":
		n, err := broker.ProcessOnce(context.Background())
		if err != nil {
			return err
		}
		return writeJSON(stdout, map[string]any{"processed": n})
	default:
		return fmt.Errorf("unknown host-admin subcommand %q", sub)
	}
}

func cmdStorage(cmd string, args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	backupID := fs.String("backup", "", "backup ID")
	workers := fs.Int("workers", 0, "parallel verify workers")
	dryRun := fs.Bool("dry-run", false, "dry-run")
	buckets := fs.String("buckets", "", "comma-separated legacy buckets")

	sub := cmd
	parseArgs := args
	if cmd == "archive" {
		if len(args) == 0 {
			return errors.New("usage: oscar-ctl archive <status|verify|shard-legacy-buckets>")
		}
		sub = "archive-" + strings.ToLower(args[0])
		parseArgs = args[1:]
	}
	if err := fs.Parse(parseArgs); err != nil {
		return err
	}
	if *backupID == "" && fs.NArg() > 0 {
		*backupID = fs.Arg(0)
	}
	relDir := resolveReleaseDir(*dir)
	r, _ := oscarRt.NewRunner(relDir, "auto")
	mgr, err := storage.NewManager(relDir, r)
	if err != nil {
		return err
	}
	ctx := context.Background()
	switch sub {
	case "backup":
		man, err := mgr.CreateBackup(ctx)
		if err != nil {
			return err
		}
		return writeJSON(stdout, man)
	case "backup-verify":
		man, err := mgr.VerifyBackup(*backupID)
		if err != nil {
			return err
		}
		return writeJSON(stdout, man)
	case "archive-status":
		st, err := mgr.ArchiveStatus()
		if err != nil {
			return err
		}
		return writeJSON(stdout, st)
	case "archive-verify":
		rep, err := mgr.ArchiveVerify(ctx, *workers)
		if err != nil {
			return err
		}
		return writeJSON(stdout, rep)
	case "archive-shard-legacy-buckets":
		var bList []string
		if *buckets != "" {
			bList = strings.Split(*buckets, ",")
		}
		moved, err := mgr.ShardLegacyBuckets(bList, *dryRun)
		if err != nil {
			return err
		}
		return writeJSON(stdout, map[string]any{"moved": moved, "dryRun": *dryRun})
	default:
		return fmt.Errorf("unknown storage command %q", sub)
	}
}

func cmdUSBBackup(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: oscar-ctl usb-backup <list-drives|mode|sync|status|verify|restore>")
	}
	sub := strings.ToLower(args[0])
	fs := flag.NewFlagSet("usb-backup "+sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	sourceDir := fs.String("source", "", "source archive directory")
	mountDir := fs.String("from", "", "USB backup mount directory")
	keyFile := fs.String("backup-key", "", "backup HMAC key file")
	targetDir := fs.String("archive-dir", "", "restore destination directory")
	confirm := fs.String("confirm", "", "confirmation token")
	deep := fs.Bool("deep", false, "deep SHA-256 verification")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	relDir := resolveReleaseDir(*dir)
	if sub == "list-drives" {
		drives, err := imager.ListSafeUSBDrives(context.Background())
		if err != nil {
			return err
		}
		return writeJSON(stdout, drives)
	}
	kf := *keyFile
	if kf == "" {
		kf = filepath.Join(relDir, "secrets", "backup-key.txt")
	}
	src := *sourceDir
	if src == "" {
		src = filepath.Join(relDir, "..", "oscar-storage", "archive")
	}
	eng := usbbackup.NewEngine(relDir, src, *mountDir, kf)
	switch sub {
	case "mode":
		if fs.NArg() == 0 {
			return errors.New("usage: oscar-ctl usb-backup mode <continual|occasional|disabled>")
		}
		st, err := eng.SetMode(fs.Arg(0))
		if err != nil {
			return err
		}
		return writeJSON(stdout, st)
	case "status":
		return writeJSON(stdout, eng.LoadState())
	case "sync":
		man, err := eng.SyncDelta()
		if err != nil {
			return err
		}
		return writeJSON(stdout, man)
	case "verify":
		n, err := eng.VerifyCarrier(*deep)
		if err != nil {
			return err
		}
		return writeJSON(stdout, map[string]any{"verifiedSnapshots": n, "deep": *deep})
	case "restore":
		n, err := eng.Restore(*targetDir, *confirm)
		if err != nil {
			return err
		}
		return writeJSON(stdout, map[string]any{"restoredFiles": n})
	default:
		return fmt.Errorf("unknown usb-backup subcommand %q", sub)
	}
}

func cmdUpdate(args []string, stdout io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: oscar-ctl update <check|apply>")
	}
	sub := strings.ToLower(args[0])
	fs := flag.NewFlagSet("update "+sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	channel := fs.String("channel", "stable", "release channel (stable|dev)")
	ver := fs.String("version", "", "target version")
	fromArchive := fs.String("from-archive", "", "local OSCAR .zip archive")
	pubKey := fs.String("pubkey", "", "Ed25519 public key PEM")
	dryRun := fs.Bool("dry-run", false, "dry-run without modifying host")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	relDir := resolveReleaseDir(*dir)
	r, _ := oscarRt.NewRunner(relDir, "auto")
	mgr := update.NewManager(relDir, r)
	switch sub {
	case "check":
		res, err := mgr.Check(context.Background(), *channel)
		if err != nil {
			return err
		}
		return writeJSON(stdout, res)
	case "apply":
		msg, err := mgr.Apply(context.Background(), update.ApplyOptions{
			Version:     *ver,
			FromArchive: *fromArchive,
			PubKeyPath:  *pubKey,
			Channel:     *channel,
			DryRun:      *dryRun,
		})
		if err != nil {
			return err
		}
		fmt.Fprintln(stdout, msg)
		return nil
	default:
		return fmt.Errorf("unknown update subcommand %q", sub)
	}
}

func cmdOpsExtension(cmd string, args []string, stdout io.Writer) error {
	if len(args) == 0 && cmd != "identify-nics" {
		return fmt.Errorf("usage: oscar-ctl %s <subcommand>", cmd)
	}
	if cmd == "identify-nics" {
		nics, err := ops.IdentifyNICs()
		if err != nil {
			return err
		}
		return writeJSON(stdout, nics)
	}
	sub := strings.ToLower(args[0])
	fs := flag.NewFlagSet(cmd+" "+sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	mode := fs.String("mode", "", "mode")
	maxSess := fs.Int("max-sessions", 4, "academy max sessions")
	fromCSV := fs.String("from-csv", "", "lanes CSV for rpm-proxy")
	refreshApt := fs.Bool("refresh-apt", false, "refresh apt index")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	relDir := resolveReleaseDir(*dir)
	r, _ := oscarRt.NewRunner(relDir, "auto")
	ctrl := ops.NewController(relDir, r)
	ctx := context.Background()

	switch cmd {
	case "sandbox", "training-sandbox":
		out, err := ctrl.Sandbox(ctx, sub)
		fmt.Fprint(stdout, out)
		return err
	case "academy":
		out, err := ctrl.Academy(ctx, sub, *mode, *maxSess)
		fmt.Fprintln(stdout, out)
		return err
	case "rpm-proxy":
		if sub == "configure" {
			routes, err := ctrl.RPMProxyConfigure(*fromCSV, *mode)
			if err != nil {
				return err
			}
			return writeJSON(stdout, routes)
		}
		out, err := ctrl.RPMProxy(ctx, sub)
		fmt.Fprint(stdout, out)
		return err
	case "remote-access":
		out, err := ctrl.RemoteAccess(ctx, sub)
		fmt.Fprint(stdout, out)
		return err
	case "os-patch":
		st, err := ctrl.OSPatchStatus(ctx, *refreshApt)
		if err != nil {
			return err
		}
		return writeJSON(stdout, st)
	case "macos":
		if sub == "render-lima-config" {
			fmt.Fprint(stdout, ops.RenderLimaVMConfig(4, 12, 120))
			return nil
		}
		return fmt.Errorf("macos %s requires macOS host with limactl", sub)
	default:
		return fmt.Errorf("unsupported ops command %q", cmd)
	}
}

func runInteractiveMenu(stdin io.Reader, stdout, stderr io.Writer) int {
	fmt.Fprintln(stdout, "OSCAR Administration (Unified oscar-ctl)")
	fmt.Fprintln(stdout, "========================================")
	fmt.Fprintln(stdout, "Enter a command (e.g. check, status, ups status, host-health snapshot, archive status, help, exit).")
	sc := bufio.NewScanner(stdin)
	for {
		fmt.Fprint(stdout, "\noscar> ")
		if !sc.Scan() {
			return 0
		}
		parsed, err := cli.ParseMenuLine(sc.Text())
		if err != nil {
			fmt.Fprintf(stderr, "ERROR: %v\n", err)
			continue
		}
		if len(parsed) == 0 {
			continue
		}
		if strings.EqualFold(parsed[0], "exit") || strings.EqualFold(parsed[0], "quit") {
			return 0
		}
		_ = run(parsed, stdout, stderr)
	}
}
