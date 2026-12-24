; AlreadyOn Windows server installer.
; Platform: Windows. Built on Linux by `scripts/package-windows.py installer`
; with NSIS 3 (makensis); see docs/WINDOWS.md.
;
; Required defines: VERSION (release version), VIVERSION (numeric a.b.c.d),
; PAYLOAD (staged dist/windows/AlreadyOn directory) and OUTFILE.
;
; Layout: programs in the chosen directory (default Program Files\AlreadyOn),
; library data in %ProgramData%\AlreadyOn. The server runs as the AlreadyOn
; service under the least-privilege virtual account NT SERVICE\AlreadyOn.
; Supports silent use: AlreadyOn-<version>-windows-x64.exe /S [/D=dir].

Unicode true
ManifestDPIAware true
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!include MUI2.nsh
!include x64.nsh
!include LogicLib.nsh
!include FileFunc.nsh
!include WinVer.nsh

!ifndef VERSION
  !error "VERSION must be defined"
!endif
!ifndef VIVERSION
  !error "VIVERSION must be defined"
!endif
!ifndef PAYLOAD
  !error "PAYLOAD must be defined"
!endif
!ifndef OUTFILE
  !error "OUTFILE must be defined"
!endif

!define SERVICE "AlreadyOn"
!define ACCOUNT "NT SERVICE\AlreadyOn"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\AlreadyOn"
!define WEB_URL "https://localhost:19900"

Name "AlreadyOn"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES64\AlreadyOn"
InstallDirRegKey HKLM "${UNINSTALL_KEY}" "InstallLocation"

VIProductVersion "${VIVERSION}"
VIAddVersionKey "ProductName" "AlreadyOn"
VIAddVersionKey "ProductVersion" "${VERSION}"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "FileDescription" "AlreadyOn server installer"
VIAddVersionKey "CompanyName" "AlreadyOn"
VIAddVersionKey "LegalCopyright" "AlreadyOn contributors"

!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_LINK "Open AlreadyOn in your browser"
!define MUI_FINISHPAGE_LINK_LOCATION "${WEB_URL}"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_LICENSE "${PAYLOAD}\licenses\AlreadyOn-LICENSE.txt"
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Var DataDir
Var InPlaceUpgrade

!macro RequireSuccess message
  ${If} $0 != 0
    SetErrorLevel 1
    Abort "${message} (exit code $0)."
  ${EndIf}
!macroend

; Stop the service and wait for the server and its FFmpeg children to exit so
; files can be replaced or removed.
!macro StopServer
  ; Enumerate before filtering: missing names are normal on first install, but
  ; Get-Process -Name would leave PowerShell's command exit status unsuccessful.
  nsExec::ExecToLog 'powershell.exe -NoProfile -NonInteractive -Command "$$ErrorActionPreference = $\'Stop$\'; $$service = Get-Service | Where-Object Name -eq ${SERVICE}; if ($$service) { $$service | Stop-Service -Force; $$service.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(30)) }; Get-Process | Where-Object ProcessName -eq alreadyon-server | Wait-Process -Timeout 30; exit 0"'
  Pop $0
  !insertmacro RequireSuccess "Could not stop the AlreadyOn server safely"
!macroend

!macro Init
  ${IfNot} ${RunningX64}
  ${OrIfNot} ${AtLeastBuild} 18362
    MessageBox MB_ICONSTOP "AlreadyOn requires 64-bit Windows 10 version 1903 or later." /SD IDOK
    Abort
  ${EndIf}
  SetRegView 64
  SetShellVarContext all
  ReadEnvStr $DataDir ProgramData
  StrCpy $DataDir "$DataDir\AlreadyOn"
!macroend

Function .onInit
  !insertmacro Init
FunctionEnd

Function un.onInit
  !insertmacro Init
FunctionEnd

Section "AlreadyOn server"
  ; On an in-place upgrade keep the registered service, firewall rule and
  ; data ACLs. First installs and explicit moves still configure a service.
  StrCpy $InPlaceUpgrade 0
  ReadRegStr $0 HKLM "${UNINSTALL_KEY}" "InstallLocation"
  ${If} $0 == $INSTDIR
  ${AndIf} ${FileExists} "$INSTDIR\alreadyon-server.exe"
    nsExec::ExecToLog 'sc.exe query ${SERVICE}'
    Pop $0
    ${If} $0 == 0
      StrCpy $InPlaceUpgrade 1
    ${EndIf}
  ${EndIf}
  !insertmacro StopServer
  ; Replace bundled web and benchmark files so removed assets do not linger.
  RMDir /r "$INSTDIR\web"
  RMDir /r "$INSTDIR\benchmark-inputs"
  SetOutPath "$INSTDIR"
  File /r "${PAYLOAD}\*"
  WriteUninstaller "$INSTDIR\uninstall.exe"

  ${If} $InPlaceUpgrade == 0
  ; Create or update the service. sc.exe needs the space after each "name=".
  StrCpy $1 'binPath= "\"$INSTDIR\alreadyon-server.exe\"" start= delayed-auto obj= "${ACCOUNT}" DisplayName= "AlreadyOn"'
  nsExec::ExecToLog 'sc.exe create ${SERVICE} $1'
  Pop $0
  ${If} $0 != 0
    nsExec::ExecToLog 'sc.exe config ${SERVICE} $1'
    Pop $0
    ${If} $0 != 0
      Abort "Could not register the AlreadyOn service (sc.exe exit code $0)."
    ${EndIf}
  ${EndIf}
  nsExec::ExecToLog 'sc.exe description ${SERVICE} "AlreadyOn media channel server (${WEB_URL})"'
  Pop $0
  !insertmacro RequireSuccess "Could not configure the service description"
  ; An in-app restart exits with a service-specific error; recovery for
  ; non-crash failures starts the server again.
  nsExec::ExecToLog 'sc.exe failure ${SERVICE} reset= 86400 actions= restart/5000/restart/5000/restart/60000'
  Pop $0
  !insertmacro RequireSuccess "Could not configure service recovery"
  nsExec::ExecToLog 'sc.exe failureflag ${SERVICE} 1'
  Pop $0
  !insertmacro RequireSuccess "Could not enable restart recovery"

  ; Library data holds credentials and keys: only the service, SYSTEM and
  ; Administrators may access it.
  CreateDirectory "$DataDir"
  nsExec::ExecToLog 'icacls.exe "$DataDir" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F "${ACCOUNT}:(OI)(CI)M"'
  Pop $0
  ${If} $0 != 0
    Abort "Could not set permissions on $DataDir (icacls exit code $0)."
  ${EndIf}
  ${EndIf}

  ; Default content folders (library.defaultMediaRoot); kept on uninstall.
  ReadEnvStr $2 PUBLIC
  CreateDirectory "$2\Videos\AlreadyOn\tv_shows"
  CreateDirectory "$2\Videos\AlreadyOn\movies"
  CreateDirectory "$2\Videos\AlreadyOn\commercials"

  ${If} $InPlaceUpgrade == 0
  ; HTTPS UI/API/media on 19900 and ACME HTTP-01 validation on 19902.
  nsExec::ExecToLog 'netsh.exe advfirewall firewall delete rule name="AlreadyOn"'
  Pop $0
  nsExec::ExecToLog 'netsh.exe advfirewall firewall add rule name="AlreadyOn" dir=in action=allow protocol=TCP localport=19900,19902 program="$INSTDIR\alreadyon-server.exe" profile=any'
  Pop $0
  !insertmacro RequireSuccess "Could not configure Windows Firewall"
  ${EndIf}

  WriteINIStr "$SMPROGRAMS\AlreadyOn.url" "InternetShortcut" "URL" "${WEB_URL}"

  WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayName" "AlreadyOn"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "Publisher" "AlreadyOn"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "URLInfoAbout" "https://github.com/AlreadyOnTV/AlreadyOn"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\alreadyon-server.exe"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKLM "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKLM "${UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
  WriteRegDWORD HKLM "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINSTALL_KEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  WriteRegDWORD HKLM "${UNINSTALL_KEY}" "EstimatedSize" $0

  nsExec::ExecToLog 'sc.exe start ${SERVICE}'
  Pop $0
  !insertmacro RequireSuccess "The service did not start; see $DataDir\logs\alreadyon.log"
SectionEnd

Section "Uninstall"
  ; Remove the opted-in SCM activation before deleting its server payload.
  ${If} ${FileExists} "$INSTDIR\alreadyon-server.exe"
    nsExec::ExecToLog '"$INSTDIR\alreadyon-server.exe" disable-native-updates'
    Pop $0
    !insertmacro RequireSuccess "Could not disable the native updater"
  ${EndIf}
  !insertmacro StopServer
  nsExec::ExecToLog 'sc.exe delete ${SERVICE}'
  Pop $0
  nsExec::ExecToLog 'netsh.exe advfirewall firewall delete rule name="AlreadyOn"'
  Pop $0
  Delete "$SMPROGRAMS\AlreadyOn.url"

  ; Remove only installed files, never the whole chosen directory.
  Delete "$INSTDIR\alreadyon-server.exe"
  Delete "$INSTDIR\ffmpeg.exe"
  Delete "$INSTDIR\ffprobe.exe"
  Delete "$INSTDIR\openapi.yaml"
  Delete "$INSTDIR\build.json"
  RMDir /r "$INSTDIR\web"
  RMDir /r "$INSTDIR\benchmark-inputs"
  RMDir /r "$INSTDIR\licenses"
  Delete "$INSTDIR\uninstall.exe"
  RMDir "$INSTDIR"
  DeleteRegKey HKLM "${UNINSTALL_KEY}"

  ; Windows removal retains library data by default, including silent removal.
  MessageBox MB_YESNO|MB_DEFBUTTON2|MB_ICONQUESTION "Also delete the AlreadyOn library data, accounts and settings in $DataDir?" /SD IDNO IDNO keep
  RMDir /r "$DataDir"
  keep:
SectionEnd
