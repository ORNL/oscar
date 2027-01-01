//go:build windows

package hosthealth

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	seFileObject            = 1
	ownerSecurityInfo       = 0x00000001
	daclSecurityInfo        = 0x00000004
	aclSizeInformationClass = 2
	accessAllowedAceType         = 0
	accessAllowedCallbackAceType = 9
	// Mask of write/delete/ownership/ACL-modification rights checked on non-admin ACEs.
	untrustedWriteMask = uint32(0x10000000 | // GENERIC_ALL
		0x40000000 | // GENERIC_WRITE
		0x00010000 | // DELETE
		0x00040000 | // WRITE_DAC
		0x00080000 | // WRITE_OWNER
		0x00000002 | // FILE_WRITE_DATA / FILE_ADD_FILE
		0x00000004 | // FILE_APPEND_DATA / FILE_ADD_SUBDIRECTORY
		0x00000010 | // FILE_WRITE_EA
		0x00000040 | // FILE_DELETE_CHILD
		0x00000100)  // FILE_WRITE_ATTRIBUTES
)

type winACLSizeInfo struct {
	AceCount      uint32
	AclBytesInUse uint32
	AclBytesFree  uint32
}

type winACEHeader struct {
	AceType  byte
	AceFlags byte
	AceSize  uint16
}

var (
	modAdvapi32ACL            = syscall.NewLazyDLL("advapi32.dll")
	modKernel32ACL            = syscall.NewLazyDLL("kernel32.dll")
	procGetNamedSecurityInfoW = modAdvapi32ACL.NewProc("GetNamedSecurityInfoW")
	procGetAclInformation     = modAdvapi32ACL.NewProc("GetAclInformation")
	procGetAce                = modAdvapi32ACL.NewProc("GetAce")
	procConvertSidToStringSid = modAdvapi32ACL.NewProc("ConvertSidToStringSidW")
	procLocalFree             = modKernel32ACL.NewProc("LocalFree")
)

func isAdminOrSystemSID(sid string) bool {
	return sid == "S-1-5-18" || sid == "S-1-5-32-544"
}

func sidPtrToString(sid uintptr) (string, error) {
	if sid == 0 {
		return "", fmt.Errorf("nil SID")
	}
	var strPtr *uint16
	r1, _, err := procConvertSidToStringSid.Call(sid, uintptr(unsafe.Pointer(&strPtr)))
	if r1 == 0 || strPtr == nil {
		return "", fmt.Errorf("ConvertSidToStringSidW failed: %w", err)
	}
	defer procLocalFree.Call(uintptr(unsafe.Pointer(strPtr)))
	return syscall.UTF16ToString((*[256]uint16)(unsafe.Pointer(strPtr))[:]), nil
}

// verifyWindowsAdminDirACL inspects the directory's Owner SID and DACL via
// lightweight Win32 GetNamedSecurityInfoW (zero icacls.exe spawn) and verifies
// it is owned by SYSTEM or Administrators with no write ACE granted to
// non-SYSTEM/non-Administrator principals.
func verifyWindowsAdminDirACL(dir string) error {
	pathPtr, err := syscall.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	var ownerSID uintptr
	var pDacl uintptr
	var pSD uintptr
	rc, _, _ := procGetNamedSecurityInfoW.Call(
		uintptr(unsafe.Pointer(pathPtr)),
		seFileObject,
		ownerSecurityInfo|daclSecurityInfo,
		uintptr(unsafe.Pointer(&ownerSID)),
		0,
		uintptr(unsafe.Pointer(&pDacl)),
		0,
		uintptr(unsafe.Pointer(&pSD)),
	)
	if rc != 0 {
		return fmt.Errorf("GetNamedSecurityInfoW(%s) returned error %d", dir, rc)
	}
	if pSD != 0 {
		defer procLocalFree.Call(pSD)
	}

	ownerStr, err := sidPtrToString(ownerSID)
	if err != nil {
		return fmt.Errorf("cannot decode owner SID for %s: %w", dir, err)
	}
	if !isAdminOrSystemSID(ownerStr) {
		return fmt.Errorf("untrusted owner SID %s on %s", ownerStr, dir)
	}
	if pDacl == 0 {
		return fmt.Errorf("nil DACL (world-writable) on %s", dir)
	}

	var aclInfo winACLSizeInfo
	r1, _, callErr := procGetAclInformation.Call(
		pDacl,
		uintptr(unsafe.Pointer(&aclInfo)),
		uintptr(unsafe.Sizeof(aclInfo)),
		aclSizeInformationClass,
	)
	if r1 == 0 {
		return fmt.Errorf("GetAclInformation(%s) failed: %w", dir, callErr)
	}

	for i := uint32(0); i < aclInfo.AceCount; i++ {
		var acePtr uintptr
		rAce, _, aceErr := procGetAce.Call(pDacl, uintptr(i), uintptr(unsafe.Pointer(&acePtr)))
		if rAce == 0 || acePtr == 0 {
			return fmt.Errorf("GetAce(%s, %d) failed: %w", dir, i, aceErr)
		}
		hdr := (*winACEHeader)(unsafe.Pointer(acePtr))
		if (hdr.AceType != accessAllowedAceType && hdr.AceType != accessAllowedCallbackAceType) || hdr.AceSize < 12 {
			continue
		}
		mask := *(*uint32)(unsafe.Pointer(acePtr + 4))
		if (mask & untrustedWriteMask) == 0 {
			continue
		}
		aceSID, sidErr := sidPtrToString(acePtr + 8)
		if sidErr != nil {
			return fmt.Errorf("cannot decode ACE %d SID on %s: %w", i, dir, sidErr)
		}
		if !isAdminOrSystemSID(aceSID) {
			return fmt.Errorf("untrusted write ACE (SID=%s, mask=0x%x) on %s", aceSID, mask, dir)
		}
	}
	return nil
}

func ensureTrustedWSLStampDir(dir string, isDefault bool, forWrite bool) (bool, error) {
	if !isDefault {
		if forWrite {
			if err := os.MkdirAll(dir, 0o700); err != nil {
				return false, err
			}
		}
		return true, nil
	}

	fi, err := os.Lstat(dir)
	if err != nil {
		if !os.IsNotExist(err) {
			return false, err
		}
		if !forWrite {
			return false, nil
		}
		// Never create C:\ProgramData\OSCAR from a non-privileged process, which
		// would leave an unprivileged owner/ACL that trips Test-ProtectedSystemAdminAcl.
		if !oscarRt.IsPrivilegedHost() {
			return false, nil
		}
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return false, err
		}
		if err := oscarRt.ProtectSecretPath(dir, "None"); err != nil {
			return false, err
		}
		return true, nil
	}
	if !fi.IsDir() {
		return false, fmt.Errorf("wsl sample stamp directory %s is not a directory", dir)
	}
	if err := verifyWindowsAdminDirACL(dir); err != nil {
		return false, err
	}
	return true, nil
}
