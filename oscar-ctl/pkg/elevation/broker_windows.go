//go:build windows

package elevation

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	seeMaskNoCloseProcess = 0x00000040
	seeMaskNoConsole      = 0x00008000
	swHide                = 0
	waitObject0           = 0x00000000
	waitTimeout           = 0x00000102
)

type shellExecuteInfoW struct {
	cbSize         uint32
	fMask          uint32
	hwnd           uintptr
	lpVerb         *uint16
	lpFile         *uint16
	lpParameters   *uint16
	lpDirectory    *uint16
	nShow          int32
	hInstApp       uintptr
	lpIDList       uintptr
	lpClass        *uint16
	hkeyClass      uintptr
	dwHotKey       uint32
	hIconOrMonitor uintptr
	hProcess       syscall.Handle
}

var (
	modShell32          = syscall.NewLazyDLL("shell32.dll")
	procShellExecuteExW = modShell32.NewProc("ShellExecuteExW")
)

func quoteWinArg(s string) string {
	return syscall.EscapeArg(s)
}

// RunElevated triggers a single native Windows UAC prompt via Win32 ShellExecuteExW("runas")
// (zero PowerShell, zero cmd.exe, zero secrets on argv) to run the adjacent signed `oscar-ctl.exe`,
// tailing redacted progress events from events.ndjson until the elevated process exits.
func RunElevated(ctx context.Context, helperPath string, job *PreparedJob, onEvent func(EventRecord)) (*EventRecord, error) {
	verifiedHelper, err := verifyHelperBinary(helperPath)
	if err != nil {
		return nil, err
	}

	verbPtr, err := syscall.UTF16PtrFromString("runas")
	if err != nil {
		return nil, err
	}
	filePtr, err := syscall.UTF16PtrFromString(verifiedHelper)
	if err != nil {
		return nil, err
	}
	paramsStr := strings.Join([]string{
		"internal-exec",
		"--job-file", quoteWinArg(job.JobFile),
		"--events-file", quoteWinArg(job.EventsFile),
	}, " ")
	paramsPtr, err := syscall.UTF16PtrFromString(paramsStr)
	if err != nil {
		return nil, err
	}

	sei := shellExecuteInfoW{
		cbSize:       uint32(unsafe.Sizeof(shellExecuteInfoW{})),
		fMask:        seeMaskNoCloseProcess | seeMaskNoConsole,
		lpVerb:       verbPtr,
		lpFile:       filePtr,
		lpParameters: paramsPtr,
		nShow:        swHide,
	}

	r1, _, callErr := procShellExecuteExW.Call(uintptr(unsafe.Pointer(&sei)))
	if r1 == 0 {
		return nil, fmt.Errorf("Windows UAC elevation was cancelled or failed: %w", callErr)
	}
	if sei.hProcess == 0 {
		return nil, errors.New("Windows UAC elevation returned no process handle")
	}
	defer syscall.CloseHandle(sei.hProcess)

	var finalRec *EventRecord
	offset := 0
	drain := func() {
		evs, next := ReadNewEvents(job.EventsFile, offset)
		offset = next
		for i := range evs {
			rec := evs[i]
			if onEvent != nil {
				onEvent(rec)
			}
			if rec.Done {
				rCopy := rec
				finalRec = &rCopy
			}
		}
	}

	for {
		w, err := syscall.WaitForSingleObject(sei.hProcess, 150)
		drain()
		if err != nil {
			return finalRec, fmt.Errorf("wait for elevated helper: %w", err)
		}
		if w == waitObject0 {
			break
		}
		if w != waitTimeout {
			return finalRec, fmt.Errorf("unexpected WaitForSingleObject status %d", w)
		}
		select {
		case <-ctx.Done():
			_ = syscall.TerminateProcess(sei.hProcess, 1)
			return finalRec, ctx.Err()
		default:
		}
	}

	var exitCode uint32
	if err := syscall.GetExitCodeProcess(sei.hProcess, &exitCode); err != nil {
		return finalRec, fmt.Errorf("read elevated exit code: %w", err)
	}
	// Final drain after exit
	time.Sleep(50 * time.Millisecond)
	drain()

	if exitCode != 0 {
		if finalRec != nil && finalRec.Error != "" {
			return finalRec, errors.New(finalRec.Error)
		}
		return finalRec, fmt.Errorf("elevated oscar-ctl.exe exited with code %d", exitCode)
	}
	if finalRec != nil && finalRec.Error != "" {
		return finalRec, errors.New(finalRec.Error)
	}
	return finalRec, nil
}
