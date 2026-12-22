//go:build windows

package lifecycle

import (
	"fmt"
	"syscall"
	"unsafe"
)

const (
	winEventLogInfoType = 0x0004
	winBreakGlassEvtID  = 4724
)

var (
	modAdvapi32Audit      = syscall.NewLazyDLL("advapi32.dll")
	procRegisterEvtSource = modAdvapi32Audit.NewProc("RegisterEventSourceW")
	procDeregisterEvtSrc  = modAdvapi32Audit.NewProc("DeregisterEventSource")
	procReportEventW      = modAdvapi32Audit.NewProc("ReportEventW")
)

func emitBreakGlassAuditEvent(user, actor string) {
	srcPtr, err := syscall.UTF16PtrFromString("OSCAR-Security")
	if err != nil {
		return
	}
	h, _, _ := procRegisterEvtSource.Call(0, uintptr(unsafe.Pointer(srcPtr)))
	if h == 0 {
		return
	}
	defer procDeregisterEvtSrc.Call(h)

	msg := fmt.Sprintf("BREAK_GLASS_PASSWORD_RESET user=%s actor=%s", user, actor)
	msgPtr, err := syscall.UTF16PtrFromString(msg)
	if err != nil {
		return
	}
	strs := []*uint16{msgPtr}
	_, _, _ = procReportEventW.Call(
		h,
		winEventLogInfoType,
		0,
		winBreakGlassEvtID,
		0,
		1,
		0,
		uintptr(unsafe.Pointer(&strs[0])),
		0,
	)
}
