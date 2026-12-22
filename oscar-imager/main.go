package main

import (
	"embed"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"runtime"
	"slices"

	"github.com/ORNL/oscar/oscar-ctl/pkg/elevation"
	"github.com/ORNL/oscar/oscar-ctl/pkg/version"
	"github.com/ORNL/oscar/oscar-imager/backend"
	"github.com/wailsapp/wails/v3/pkg/application"
)

//go:embed all:frontend
var frontendAssets embed.FS

func main() {
	// Headless --cli pass-through: delegates straight to adjacent oscar-ctl without initializing WebView/GTK!
	if len(os.Args) > 1 && os.Args[1] == "--cli" {
		os.Exit(runHeadlessCLI(os.Args[2:]))
	}

	// Strict privilege-separation guardrail (Raspberry Pi Imager model):
	// Never run the WebView GUI as root/UID 0 on Linux or macOS unless explicitly allowed for CI.
	if runtime.GOOS != "windows" && os.Geteuid() == 0 && !slices.Contains(os.Args[1:], "--allow-root-gui") {
		fmt.Fprintln(os.Stderr, "ERROR: Refusing to run the OSCAR Imager GUI as root (UID 0).")
		fmt.Fprintln(os.Stderr, "Launch OSCAR Imager as your normal user account; it will elevate only the signed oscar-ctl helper when needed.")
		fmt.Fprintln(os.Stderr, "For headless/root CLI operation, run: oscar-imager --cli ... (or oscar-ctl ...)")
		os.Exit(2)
	}

	subFS, err := fs.Sub(frontendAssets, "frontend")
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR: embedded frontend assets missing: %v\n", err)
		os.Exit(1)
	}

	svc := backend.NewImagerService()

	app := application.New(application.Options{
		Name:        "OSCAR Installer & Imager",
		Description: "Native cross-platform OSCAR Host Installer & Bare-Metal Autoinstall USB Imager",
		Services: []application.Service{
			application.NewService(svc),
		},
		Assets: application.AssetOptions{
			Handler:        application.AssetFileServerFS(subFS),
			DisableLogging: true,
		},
		Mac: application.MacOptions{
			ApplicationShouldTerminateAfterLastWindowClosed: true,
		},
	})
	svc.AttachApp(app)

	app.Window.NewWithOptions(application.WebviewWindowOptions{
		Title:     fmt.Sprintf("OSCAR Installer & Imager (%s)", version.Version),
		Width:     1080,
		Height:    780,
		MinWidth:  860,
		MinHeight: 620,
		URL:       "/",
	})

	if err := app.Run(); err != nil {
		fmt.Fprintf(os.Stderr, "ERROR: OSCAR Imager failed: %v\n", err)
		os.Exit(1)
	}
}

func runHeadlessCLI(args []string) int {
	helper, err := elevation.ResolveAdjacentHelper()
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR: %v\n", err)
		return 1
	}
	cmd := exec.Command(helper, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			return ee.ExitCode()
		}
		fmt.Fprintf(os.Stderr, "ERROR: %v\n", err)
		return 1
	}
	return 0
}
