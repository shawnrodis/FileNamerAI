; File Namer AI — Flutter installer (NSIS 3.x)
; Per-user install — no administrator rights required.
; Installs to %LOCALAPPDATA%\FileNamerAI, registers the right-click
; context menu (HKCU), and creates an Add/Remove Programs entry.
; Mirrors the egui app's installer, adapted for a Flutter build:
; the exe plus flutter_windows.dll, plugin DLLs, the Rust core DLL
; (filenamer_core.dll), and the data/ folder (app.so, icudtl.dat,
; flutter_assets) must all be installed together.

!define APP_NAME "File Namer AI"
!define APP_VERSION "1.4.13"
!define APP_PUBLISHER "Shawn Rodis"
!define APP_URL "https://github.com/shawnrodis/FileNamerAI"
; CI passes /DBUILD_STAMP=<commit>; local builds stamp "local".
!ifndef BUILD_STAMP
  !define BUILD_STAMP "local"
!endif

Name "${APP_NAME} ${APP_VERSION}"
OutFile "FileNamerAI-Setup-v${APP_VERSION}.exe"
InstallDir "$LOCALAPPDATA\FileNamerAI"
RequestExecutionLevel user
; VERSIONINFO for the installer itself: an unsigned,
; versionless silent installer is a Defender heuristic.
VIProductVersion "${APP_VERSION}.0"
VIAddVersionKey "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey "FileDescription" "File Namer AI setup"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "LegalCopyright" "Copyright (c) Shawn Rodis"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
SetCompressor /SOLID lzma
ShowInstDetails show

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "Sections.nsh"
!define MUI_ABORTWARNING
; Backgroundless Windows icon (2026-12-21 patch) on the
; installer/uninstaller.
!define MUI_ICON "..\assets\FileNamerAI3.ico"
!define MUI_UNICON "..\assets\FileNamerAI3.ico"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\filenamer_ai_flutter.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Launch File Namer AI"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Section "File Namer AI" SecApp
  SectionIn RO  ; required — cannot be unchecked
  SetOutPath "$INSTDIR"
  ; Update-in-place over the old egui version: remove its exe first,
  ; so an update does not leave two app exes behind (same pattern as
  ; Tuya, which deletes SmartLifeTuyaDesktop.exe on install).
  Delete "$INSTDIR\FileNamerAI.exe"
  ; All files from the Flutter Windows Release folder, including data/.
  File /r "staging\*.*"
  ; Version marker / build stamp: version, compile date/time,
  ; and the CI commit (BUILD_STAMP, passed by the workflow).
  ; The auto-update helper logs it as proof evidence but never
  ; rests proof on this timestamp alone — a same-version
  ; reinstall can carry an identical stamp and must still land.
  FileOpen $0 "$INSTDIR\version.txt" w
  FileWrite $0 "${APP_VERSION} ${__DATE__} ${__TIME__} ${BUILD_STAMP}"
  FileClose $0
  ; Drop the previous icon files; shortcuts and the right-click
  ; menu now point at the backgroundless FileNamerAI-v4.ico.
  Delete "$INSTDIR\FileNamerAI-v3.ico"
  Delete "$INSTDIR\FileNamerAI-v2.ico"
  WriteUninstaller "$INSTDIR\Uninstall.exe"

  ; Right-click context menu (per-user, no admin).
  ; Mirrors the egui installer: label, icon, Player multi-select model,
  ; and the "%1" command. The app itself also manages this verb from
  ; its Settings > Right-click menu section.
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAI" "" "Rename with File Namer AI"
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAI" "Icon" "$INSTDIR\FileNamerAI-v4.ico"
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAI" "MultiSelectModel" "Player"
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAI\command" "" '"$INSTDIR\filenamer_ai_flutter.exe" "%1"'
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAIQuick" "" "Quick rename with File Namer AI"
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAIQuick" "Icon" "$INSTDIR\FileNamerAI-v4.ico"
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAIQuick" "MultiSelectModel" "Player"
  WriteRegStr HKCU "Software\Classes\*\shell\FileNamerAIQuick\command" "" '"$INSTDIR\filenamer_ai_flutter.exe" --quick-rename "%1"'

  ; Add/Remove Programs entry (per-user).
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "URLInfoAbout" "${APP_URL}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "UninstallString" "$\"$INSTDIR\Uninstall.exe$\""
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "DisplayIcon" "$INSTDIR\FileNamerAI-v4.ico"
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI" "EstimatedSize" 21500

  ; Start Menu shortcuts (per-user).
  CreateDirectory "$SMPROGRAMS\File Namer AI"
  CreateShortcut "$SMPROGRAMS\File Namer AI\File Namer AI.lnk" "$INSTDIR\filenamer_ai_flutter.exe" "" "$INSTDIR\FileNamerAI-v4.ico" 0
  CreateShortcut "$SMPROGRAMS\File Namer AI\Uninstall.lnk" "$INSTDIR\Uninstall.exe"
SectionEnd

Section "Desktop Icon" SecDesktop
  CreateShortcut "$DESKTOP\File Namer AI.lnk" "$INSTDIR\filenamer_ai_flutter.exe" "" "$INSTDIR\FileNamerAI-v4.ico" 0
SectionEnd

; Silent installs are the in-app auto-update (v1.4.13: the app
; downloads this installer, runs it with /S into the current
; install folder, and relaunches). A silent update must not
; recreate a desktop icon the user chose not to have, so the
; Desktop Icon section is unselected in silent mode; the GUI
; default (checked) is unchanged for manual installs.
Function .onInit
  ${If} ${Silent}
    SectionSetFlags ${SecDesktop} 0
  ${EndIf}
FunctionEnd

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
  !insertmacro MUI_DESCRIPTION_TEXT ${SecApp} "Installs the application, registers the right-click context menu, and adds Start Menu shortcuts."
  !insertmacro MUI_DESCRIPTION_TEXT ${SecDesktop} "Adds a File Namer AI icon to your desktop."
!insertmacro MUI_FUNCTION_DESCRIPTION_END

Section "Uninstall"
  ; Also clean up the old egui exe, for users who installed the
  ; Flutter version before the install-section delete above existed.
  Delete "$INSTDIR\FileNamerAI.exe"
  Delete "$INSTDIR\filenamer_ai_flutter.exe"
  Delete "$INSTDIR\version.txt"
  Delete "$INSTDIR\FileNamerAI-v4.ico"
  Delete "$INSTDIR\FileNamerAI-v3.ico"
  Delete "$INSTDIR\FileNamerAI-v2.ico"
  Delete "$INSTDIR\filenamer_core.dll"
  Delete "$INSTDIR\fna_update_helper.exe"
  Delete "$INSTDIR\flutter_windows.dll"
  Delete "$INSTDIR\desktop_drop_plugin.dll"
  Delete "$INSTDIR\dartjni.dll"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir /r "$INSTDIR\data"
  RMDir "$INSTDIR"

  DeleteRegKey HKCU "Software\Classes\*\shell\FileNamerAI"
  DeleteRegKey HKCU "Software\Classes\*\shell\FileNamerAIQuick"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\FileNamerAI"

  Delete "$SMPROGRAMS\File Namer AI\File Namer AI.lnk"
  Delete "$SMPROGRAMS\File Namer AI\Uninstall.lnk"
  RMDir "$SMPROGRAMS\File Namer AI"

  Delete "$DESKTOP\File Namer AI.lnk"
SectionEnd
