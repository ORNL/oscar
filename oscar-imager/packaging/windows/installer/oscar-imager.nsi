!include "MUI2.nsh"

!ifndef OSCAR_VERSION
  !define OSCAR_VERSION "4.6.0"
!endif
!ifndef STAGE_DIR
  !define STAGE_DIR "."
!endif
!ifndef OUT_FILE
  !define OUT_FILE "OSCAR-Imager-${OSCAR_VERSION}-windows-x86_64-setup.exe"
!endif

Name "OSCAR Installer && Imager ${OSCAR_VERSION}"
OutFile "${OUT_FILE}"
InstallDir "$LOCALAPPDATA\Programs\OSCAR Imager"
InstallDirRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "InstallLocation"
RequestExecutionLevel user
Unicode true

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\oscar-imager.exe"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Section "OSCAR Imager & Helper"
  SetOutPath "$INSTDIR"
  File "${STAGE_DIR}\oscar-imager.exe"
  File "${STAGE_DIR}\oscar-imager.exe.manifest"
  File "${STAGE_DIR}\oscar-ctl.exe"
  File "${STAGE_DIR}\release-signing-pubkey.pem"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "DisplayName" "OSCAR Installer & Imager"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "DisplayVersion" "${OSCAR_VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "Publisher" "Oak Ridge National Laboratory (ORNL)"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "UninstallString" "$\"$INSTDIR\Uninstall.exe$\""
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "DisplayIcon" "$INSTDIR\oscar-imager.exe,0"
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager" "NoRepair" 1
  CreateDirectory "$SMPROGRAMS\OSCAR Imager"
  CreateShortcut "$SMPROGRAMS\OSCAR Imager\OSCAR Installer & Imager.lnk" "$INSTDIR\oscar-imager.exe"
  CreateShortcut "$DESKTOP\OSCAR Installer & Imager.lnk" "$INSTDIR\oscar-imager.exe"
SectionEnd

Section "Uninstall"
  Delete "$INSTDIR\oscar-imager.exe"
  Delete "$INSTDIR\oscar-imager.exe.manifest"
  Delete "$INSTDIR\oscar-ctl.exe"
  Delete "$INSTDIR\release-signing-pubkey.pem"
  Delete "$INSTDIR\Uninstall.exe"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\OSCAR Imager"
  Delete "$SMPROGRAMS\OSCAR Imager\OSCAR Installer & Imager.lnk"
  RMDir "$SMPROGRAMS\OSCAR Imager"
  Delete "$DESKTOP\OSCAR Installer & Imager.lnk"
  RMDir "$INSTDIR"
SectionEnd
