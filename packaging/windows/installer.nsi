Unicode True

!ifndef STAGING_DIR
  !error "STAGING_DIR must be defined"
!endif
!ifndef OUTFILE
  !error "OUTFILE must be defined"
!endif
!ifndef ICON_FILE
  !error "ICON_FILE must be defined"
!endif
!ifndef LICENSE_FILE
  !error "LICENSE_FILE must be defined"
!endif
!ifndef APP_VERSION
  !define APP_VERSION "1.1.0"
!endif
!ifndef APP_VERSION_QUAD
  !define APP_VERSION_QUAD "1.1.0.0"
!endif
!ifndef TARGET_ARCH
  !define TARGET_ARCH "x64"
!endif

!define APP_NAME "BitMagnetBar"
!define APP_PUBLISHER "drealph90"
!define APP_URL "https://github.com/drealph90/BitMagnetBar"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\BitMagnetBar"
!define APP_REG_KEY "Software\BitMagnetBar"
!define RUN_REG_KEY "Software\Microsoft\Windows\CurrentVersion\Run"

SetCompressor /SOLID lzma
ManifestDPIAware true
RequestExecutionLevel user

Name "${APP_NAME} (${TARGET_ARCH})"
OutFile "${OUTFILE}"
InstallDir "$LOCALAPPDATA\Programs\BitMagnetBar"
InstallDirRegKey HKCU "${APP_REG_KEY}" "InstallDir"
BrandingText "BitMagnetBar v${APP_VERSION} (${TARGET_ARCH})"

VIProductVersion "${APP_VERSION_QUAD}"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey "FileDescription" "${APP_NAME} Installer (${TARGET_ARCH})"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
VIAddVersionKey "LegalCopyright" "MIT License"
VIAddVersionKey "OriginalFilename" "BitMagnetBar-Setup-${TARGET_ARCH}.exe"

!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"
!include "x64.nsh"

!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_ABORTWARNING

!define MUI_WELCOMEPAGE_TITLE "Welcome to BitMagnetBar Setup"
!define MUI_WELCOMEPAGE_TEXT "This wizard will install BitMagnetBar v${APP_VERSION} (${TARGET_ARCH}) on your computer.$\r$\n$\r$\nBitMagnetBar bundles PostgreSQL 16 and BitMagnet into a lightweight system tray app with zero external dependencies."

!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_LICENSE "${LICENSE_FILE}"
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES

!define MUI_FINISHPAGE_RUN "$INSTDIR\BitMagnetBar.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Launch BitMagnetBar now"
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

!macro DefineStopRunningApp UN
Function ${UN}StopRunningBitMagnetBar
  DetailPrint "Checking for running BitMagnetBar instances..."
  nsExec::ExecToStack 'taskkill.exe /IM BitMagnetBar.exe'
  Pop $0
  Pop $1

  ${If} $0 == 0
    DetailPrint "Waiting for BitMagnetBar to shut down gracefully..."
    StrCpy $2 0
    ${DoWhile} $2 < 10
      nsExec::ExecToStack 'cmd.exe /C tasklist /FI "IMAGENAME eq BitMagnetBar.exe" /NH | findstr /I "BitMagnetBar.exe"'
      Pop $3
      Pop $4
      ${If} $3 != 0
        ${Break}
      ${EndIf}
      Sleep 1000
      IntOp $2 $2 + 1
    ${Loop}
  ${EndIf}

  nsExec::ExecToStack 'taskkill.exe /F /IM BitMagnetBar.exe'
  Pop $0
  Pop $1
  nsExec::ExecToStack 'taskkill.exe /F /IM bitmagnet.exe'
  Pop $0
  Pop $1
FunctionEnd
!macroend

!insertmacro DefineStopRunningApp ""
!insertmacro DefineStopRunningApp "un."

Function .onInit
  ${If} ${RunningX64}
    SetRegView 64
  ${EndIf}
FunctionEnd

Function un.onInit
  ${If} ${RunningX64}
    SetRegView 64
  ${EndIf}
FunctionEnd

Section "BitMagnetBar (Required)" SecCore
  SectionIn RO
  Call StopRunningBitMagnetBar

  SetOutPath "$INSTDIR"
  File /r "${STAGING_DIR}/*"

  WriteUninstaller "$INSTDIR\Uninstall.exe"

  WriteRegStr HKCU "${APP_REG_KEY}" "InstallDir" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${APP_NAME} (${TARGET_ARCH})"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "URLInfoAbout" "${APP_URL}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\BitMagnetBar.exe,0"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "${UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1

  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "EstimatedSize" "$0"
SectionEnd

Section "Start Menu Shortcuts" SecStartMenu
  CreateDirectory "$SMPROGRAMS\${APP_NAME}"
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\BitMagnetBar.lnk" "$INSTDIR\BitMagnetBar.exe" "" "$INSTDIR\BitMagnetBar.exe" 0
  CreateShortcut "$SMPROGRAMS\${APP_NAME}\Uninstall BitMagnetBar.lnk" "$INSTDIR\Uninstall.exe" "" "$INSTDIR\Uninstall.exe" 0
SectionEnd

Section "Desktop Shortcut" SecDesktop
  CreateShortcut "$DESKTOP\BitMagnetBar.lnk" "$INSTDIR\BitMagnetBar.exe" "" "$INSTDIR\BitMagnetBar.exe" 0
SectionEnd

Section /o "Launch at Windows Startup" SecStartup
  WriteRegStr HKCU "${RUN_REG_KEY}" "BitMagnetBar" '"$INSTDIR\BitMagnetBar.exe"'
SectionEnd

LangString DESC_SecCore ${LANG_ENGLISH} "Core BitMagnetBar tray application, BitMagnet crawler binary, and embedded PostgreSQL 16 runtime."
LangString DESC_SecStartMenu ${LANG_ENGLISH} "Create shortcuts in the Start Menu."
LangString DESC_SecDesktop ${LANG_ENGLISH} "Create a shortcut on your Desktop."
LangString DESC_SecStartup ${LANG_ENGLISH} "Automatically start BitMagnetBar when you sign in to Windows."

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecCore} $(DESC_SecCore)
  !insertmacro MUI_DESCRIPTION_TEXT ${SecStartMenu} $(DESC_SecStartMenu)
  !insertmacro MUI_DESCRIPTION_TEXT ${SecDesktop} $(DESC_SecDesktop)
  !insertmacro MUI_DESCRIPTION_TEXT ${SecStartup} $(DESC_SecStartup)
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  Call un.StopRunningBitMagnetBar

  Delete "$DESKTOP\BitMagnetBar.lnk"
  RMDir /r "$SMPROGRAMS\${APP_NAME}"

  DeleteRegValue HKCU "${RUN_REG_KEY}" "BitMagnetBar"
  DeleteRegKey HKCU "${UNINSTALL_KEY}"
  DeleteRegKey HKCU "${APP_REG_KEY}"

  Delete "$INSTDIR\Uninstall.exe"
  Delete "$INSTDIR\BitMagnetBar.exe"
  Delete "$INSTDIR\LICENSE"
  Delete "$INSTDIR\THIRD_PARTY_NOTICES.md"
  Delete "$INSTDIR\README.md"
  RMDir /r "$INSTDIR\bin"
  RMDir /r "$INSTDIR\postgres"
  RMDir "$INSTDIR"
SectionEnd
