//go:build windows

package hosthealth

import (
	"context"
	"encoding/json"
	"os/exec"
	"time"
)

func populatePlatformHealth(ctx context.Context, _ string, snap *Snapshot) {
	snap.ContainerRuntime = "windows-wsl-native"
	fam := "Windows 11"
	snap.OSFamily = &fam
	snap.HostOSPrettyName = &fam

	cctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	// Check non-sparse WSL VHDX size and sparse attribute without modifying anything
	ps := `
$out = @{ memBytes = 0; vhdxBytes = $null; vhdxSparse = $null }
try {
  $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
  if ($cs) { $out.memBytes = [uint64]$cs.TotalPhysicalMemory }
  $reg = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue |
    Get-ItemProperty | Where-Object { $_.DistributionName -eq 'OSCAR-Linux' } | Select-Object -First 1
  if ($reg -and $reg.BasePath) {
    $vhdx = Join-Path ($reg.BasePath -replace '^\\\\\?\\','') 'ext4.vhdx'
    if (Test-Path $vhdx) {
      $fi = Get-Item $vhdx
      $out.vhdxBytes = [uint64]$fi.Length
      $out.vhdxSparse = [bool]($fi.Attributes -band [IO.FileAttributes]::SparseFile)
    }
  }
} catch {}
$out | ConvertTo-Json -Compress`
	out, err := exec.CommandContext(cctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps).Output()
	if err == nil && len(out) > 0 {
		var parsed struct {
			MemBytes   uint64  `json:"memBytes"`
			VhdxBytes  *uint64 `json:"vhdxBytes"`
			VhdxSparse *bool   `json:"vhdxSparse"`
		}
		if json.Unmarshal(out, &parsed) == nil {
			if parsed.MemBytes > 0 {
				snap.HostMemoryTotalBytes = &parsed.MemBytes
			}
			snap.WSLVhdxBytes = parsed.VhdxBytes
			snap.WSLVhdxSparse = parsed.VhdxSparse
		}
	}
}
