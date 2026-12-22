//go:build windows

package runtime

import (
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

func TestAcquireStorageLockRetriesOnFileShareNone(t *testing.T) {
	lockDir := t.TempDir()
	depID := "11111111-2222-3333-4444-555555555555"
	lockPath := filepath.Join(lockDir, depID+".lock")

	ptr, err := syscall.UTF16PtrFromString(lockPath)
	if err != nil {
		t.Fatal(err)
	}
	const winOpenAlways = 4
	h, _, callErr := procCreateFileW.Call(
		uintptr(unsafe.Pointer(ptr)),
		uintptr(winGenericRead|winGenericWrite),
		0, // dwShareMode = 0 (FileShare.None, matching PowerShell)
		0,
		uintptr(winOpenAlways),
		uintptr(winFileAttrNormal),
		0,
	)
	if syscall.Handle(h) == syscall.InvalidHandle {
		t.Fatalf("CreateFileW exclusive lock failed: %v", callErr)
	}
	if !IsStorageLockHeld(lockDir, depID) {
		_ = syscall.CloseHandle(syscall.Handle(h))
		t.Fatal("expected IsStorageLockHeld=true while FileShare.None handle is open")
	}

	// Short timeout must fail cleanly while held
	if _, err := AcquireStorageLock(lockDir, depID, 150*time.Millisecond); err == nil || !strings.Contains(err.Error(), "already holding") {
		_ = syscall.CloseHandle(syscall.Handle(h))
		t.Fatalf("expected contention timeout error, got: %v", err)
	}

	// Release exclusive handle asynchronously and verify AcquireStorageLock retries past ERROR_SHARING_VIOLATION
	go func() {
		time.Sleep(250 * time.Millisecond)
		_ = syscall.CloseHandle(syscall.Handle(h))
	}()

	lock, err := AcquireStorageLock(lockDir, depID, 3*time.Second)
	if err != nil {
		t.Fatalf("expected AcquireStorageLock to retry past FileShare.None and succeed, got: %v", err)
	}
	defer lock.Release()
}
