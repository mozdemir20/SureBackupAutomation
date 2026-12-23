; SureBackupAutomation - Inno Setup script
;
; Build with:
;   .\build\Build-Installer.ps1
; or directly:
;   ISCC.exe /DAppVersion=1.8.4 build\installer.iss
;
; Unattended rollout:
;   SureBackupAutomationSetup-1.8.4.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /PORT=8090
;   (stops at "a verification run is in progress" unless /STOPRUN=yes is added)
;
; Unattended removal, discarding the verification history as well:
;   unins000.exe /VERYSILENT /SUPPRESSMSGBOXES /PURGEDATA=yes

#define AppName       "SureBackupAutomation"
; Shown as the Publisher in Add/Remove Programs and on the Setup window.
#define AppPublisher  "Mehmet Ozdemir"
#define AppURL        "https://github.com/mozdemir20/SureBackupAutomation"

; Only a fallback for a hand-run ISCC. Build-Installer.ps1 always passes
; /DAppVersion read from src\Sba.psd1, which is the single source of truth.
#ifndef AppVersion
  #define AppVersion "1.8.4"
#endif

[Setup]
; AppId matches the GUID in src\Sba.psd1 so the installer recognises prior
; versions on upgrade.
AppId={{7D1F4A52-9C3E-4B16-8F0A-6C2E5D84B311}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
; VBR servers are always 64-bit, and the vendored e_sqlite3.dll is 64-bit
; native, so a 32-bit install could not open the database at all.
ArchitecturesInstallIn64BitMode=x64compatible
ArchitecturesAllowed=x64compatible
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
AllowNoIcons=yes
; Shown before the install directory page. It states plainly what the tool
; creates in VBR and that booting copies in a lab is not free -- the two things
; a customer's change-approval process will ask about.
LicenseFile=LICENSE.txt
OutputDir=dist
OutputBaseFilename=SureBackupAutomationSetup-{#AppVersion}
Compression=lzma2/ultra
SolidCompression=yes
PrivilegesRequired=admin
WizardStyle=modern
; The product mark rather than the generic Inno icon, in all three places an
; operator meets it: the Setup executable sitting in a download folder among a
; dozen other installers, the Add/Remove Programs list, and the shortcuts.
; Regenerate sba.ico with build\New-SbaIcon.ps1 if the mark ever changes.
SetupIconFile=sba.ico
UninstallDisplayIcon={app}\build\sba.ico
Uninstallable=yes
DisableProgramGroupPage=yes
ShowLanguageDialog=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"

[Files]
; Every file is listed explicitly rather than globbed. A glob in the sibling
; stallwatch project once shipped a partial module set to customers, and the
; resulting failures looked like data problems rather than a missing file.

; --- entry points ---
Source: "..\Start-SbaServer.ps1";    DestDir: "{app}"
Source: "..\Invoke-SbaRun.ps1";      DestDir: "{app}"
Source: "..\Invoke-SbaInventoryRefresh.ps1"; DestDir: "{app}"
Source: "..\Invoke-SbaSandbox.ps1";  DestDir: "{app}"
Source: "..\README.md";              DestDir: "{app}"
Source: "..\CHANGELOG.md";           DestDir: "{app}"
Source: "..\config.json.template";   DestDir: "{app}"
Source: "INSTALL.md";                DestDir: "{app}"
Source: "LICENSE.txt";               DestDir: "{app}"
Source: "..\THIRD-PARTY-NOTICES.txt"; DestDir: "{app}"

; --- PowerShell module, one line per file ---
Source: "..\src\Sba.psd1";                DestDir: "{app}\src"
Source: "..\src\Sba.psm1";                DestDir: "{app}\src"
Source: "..\src\Sba.Logging.psm1";        DestDir: "{app}\src"
Source: "..\src\Sba.DB.psm1";             DestDir: "{app}\src"
Source: "..\src\Sba.Auth.psm1";           DestDir: "{app}\src"
Source: "..\src\Sba.VbrRest.psm1";        DestDir: "{app}\src"
Source: "..\src\Sba.VcRest.psm1";         DestDir: "{app}\src"
Source: "..\src\Sba.Veeam.psm1";          DestDir: "{app}\src"
Source: "..\src\Sba.Inventory.psm1";      DestDir: "{app}\src"
Source: "..\src\Sba.Rotation.psm1";       DestDir: "{app}\src"
Source: "..\src\Sba.Placement.psm1";      DestDir: "{app}\src"
Source: "..\src\Sba.Orchestrator.psm1";   DestDir: "{app}\src"
Source: "..\src\Sba.Mail.psm1";           DestDir: "{app}\src"
Source: "..\src\Sba.Schedule.psm1";       DestDir: "{app}\src"
Source: "..\src\Sba.Report.psm1";         DestDir: "{app}\src"
Source: "..\src\Sba.Maintenance.psm1";    DestDir: "{app}\src"
Source: "..\src\Sba.Steps.psm1";          DestDir: "{app}\src"
Source: "..\src\Sba.Sandbox.psm1";        DestDir: "{app}\src"
Source: "..\src\Sba.Governance.psm1";    DestDir: "{app}\src"

; --- web UI ---
Source: "..\webui\index.html";            DestDir: "{app}\webui"
Source: "..\webui\app.js";                DestDir: "{app}\webui"
Source: "..\webui\tokens.css";            DestDir: "{app}\webui"
Source: "..\webui\styles.css";            DestDir: "{app}\webui"
Source: "..\webui\favicon.svg";           DestDir: "{app}\webui"
Source: "..\webui\logo.svg";              DestDir: "{app}\webui"
Source: "..\webui\vendor\alpine.min.js";  DestDir: "{app}\webui\vendor"
Source: "..\webui\vendor\fonts\space-grotesk-latin-wght-normal.woff2";     DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\space-grotesk-latin-ext-wght-normal.woff2"; DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\SpaceGrotesk-LICENSE.txt";                  DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\ibm-plex-mono-latin-400-normal.woff2";      DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\ibm-plex-mono-latin-500-normal.woff2";      DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\ibm-plex-mono-latin-600-normal.woff2";      DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\ibm-plex-mono-latin-ext-400-normal.woff2";  DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\ibm-plex-mono-latin-ext-500-normal.woff2";  DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\ibm-plex-mono-latin-ext-600-normal.woff2";  DestDir: "{app}\webui\vendor\fonts"
Source: "..\webui\vendor\fonts\IBMPlexMono-LICENSE.txt";                   DestDir: "{app}\webui\vendor\fonts"

; --- vendored SQLite. Order does not matter here, but every one is required:
;     the netstandard2.0 assemblies reference the System.* polyfills by strong
;     name, and e_sqlite3.dll is the native engine. ---
Source: "..\lib\Microsoft.Data.Sqlite.dll";                   DestDir: "{app}\lib"
Source: "..\lib\SQLitePCLRaw.batteries_v2.dll";               DestDir: "{app}\lib"
Source: "..\lib\SQLitePCLRaw.core.dll";                       DestDir: "{app}\lib"
Source: "..\lib\SQLitePCLRaw.provider.e_sqlite3.dll";         DestDir: "{app}\lib"
Source: "..\lib\System.Buffers.dll";                          DestDir: "{app}\lib"
Source: "..\lib\System.Memory.dll";                           DestDir: "{app}\lib"
Source: "..\lib\System.Numerics.Vectors.dll";                 DestDir: "{app}\lib"
Source: "..\lib\System.Runtime.CompilerServices.Unsafe.dll";  DestDir: "{app}\lib"
Source: "..\lib\System.Threading.Tasks.Extensions.dll";       DestDir: "{app}\lib"
Source: "..\lib\e_sqlite3.dll";                               DestDir: "{app}\lib"

; --- build helpers shipped so the hooks can run ---
Source: "Launch-Dashboard.cmd"; DestDir: "{app}\build"
Source: "Install-Hook.ps1";     DestDir: "{app}\build"
Source: "Uninstall-Hook.ps1";   DestDir: "{app}\build"
Source: "Stop-Dashboard.ps1";   DestDir: "{app}\build"
; Installed as well as compiled in: UninstallDisplayIcon points at this copy,
; and Add/Remove Programs reads it from disk long after Setup is gone.
Source: "sba.ico";              DestDir: "{app}\build"

; The same script again, extracted to {tmp} BEFORE any file is copied so
; PrepareToInstall can run it. The [Files] copy above is what the uninstaller
; uses; this one exists only because an upgrade has to stop the dashboard
; before it starts replacing the files the dashboard is holding open.
Source: "Stop-Dashboard.ps1"; Flags: dontcopy

[Icons]
Name: "{group}\{#AppName}";           Filename: "{app}\build\Launch-Dashboard.cmd"; WorkingDir: "{app}"; IconFilename: "{app}\build\sba.ico"
Name: "{group}\Install guide";        Filename: "{app}\INSTALL.md"
Name: "{group}\README";               Filename: "{app}\README.md"
Name: "{group}\Uninstall {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}";     Filename: "{app}\build\Launch-Dashboard.cmd"; WorkingDir: "{app}"; IconFilename: "{app}\build\sba.ico"; Tasks: desktopicon

[Registry]
; The chosen port, so the uninstaller can release the URL reservation it
; actually made. GetPort reads this back when the wizard page is gone.
Root: HKLM; Subkey: "Software\{#AppName}"; Flags: uninsdeletekeyifempty
Root: HKLM; Subkey: "Software\{#AppName}"; ValueType: string; ValueName: "Port";       ValueData: "{code:GetPort}"; Flags: uninsdeletevalue
Root: HKLM; Subkey: "Software\{#AppName}"; ValueType: string; ValueName: "InstallDir";  ValueData: "{app}";           Flags: uninsdeletevalue
Root: HKLM; Subkey: "Software\{#AppName}"; ValueType: string; ValueName: "Version";     ValueData: "{#AppVersion}";   Flags: uninsdeletevalue

[Run]
; Post-install: create the writable data directory, seed config.json, reserve
; the URL. Deliberately does NOT register the nightly Scheduled Task -- the
; operator has to configure credentials and pick a run time first, and a task
; created at install time would start booting VMs before anything is set up.
Filename: "{code:GetPwsh}"; \
  Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\build\Install-Hook.ps1"" -InstallDir ""{app}"" -Port {code:GetPort} -DoUrlacl yes"; \
  StatusMsg: "Preparing the data directory..."; Flags: runhidden waituntilterminated

Filename: "{app}\build\Launch-Dashboard.cmd"; \
  Description: "Open the {#AppName} dashboard"; \
  Flags: postinstall nowait skipifsilent shellexec

[UninstallRun]
Filename: "{code:GetPwsh}"; \
  Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\build\Uninstall-Hook.ps1"" -InstallDir ""{app}"" -Port {code:GetPort}"; \
  RunOnceId: "SbaUninstallHook"; Flags: runhidden waituntilterminated

[Code]
var
  PortPage:  TInputQueryWizardPage;
  { Answered at usUninstall, acted on at usPostUninstall -- see AskAboutData. }
  PurgeData: Boolean;

function GetPwsh(Param: String): String;
begin
  // PowerShell 7 is required, not optional. The plain Program Files constant
  // is redirected for a 32-bit installer process, so the 64-bit path is built
  // explicitly via commonpf64.
  // Line comments on purpose: neither Inno comment form nests, so writing a
  // brace-wrapped constant or a star-paren pair inside a block comment closes
  // it early and breaks the compile.
  Result := ExpandConstant('{commonpf64}') + '\PowerShell\7\pwsh.exe';
  if not FileExists(Result) then
    Result := 'C:\Program Files\PowerShell\7\pwsh.exe';
end;

function IsValidPort(S: String): Boolean;
var
  N: Integer;
begin
  N := StrToIntDef(S, -1);
  Result := (N >= 1) and (N <= 65535);
end;

function GetPort(Param: String): String;
var
  Stored, FromCmd: String;
begin
  // Three callers, three very different worlds.
  //
  // UNATTENDED install: /PORT=nnnn on the command line, so a rollout across
  // many backup servers does not need anyone to click through the wizard.
  //
  // INTERACTIVE install: the wizard page holds the operator's answer.
  //
  // UNINSTALL: neither exists. InitializeWizard never runs, so PortPage is nil
  // and reading .Values[0] faults -- which meant the uninstall hook released
  // whatever happened to be on the stack rather than the port actually
  // reserved. The port is therefore written to the registry at install time
  // and read back here, so an install on 9000 is uninstalled on 9000.
  Result := '';

  FromCmd := Trim(ExpandConstant('{param:PORT|}'));
  if IsValidPort(FromCmd) then
    Result := FromCmd;

  if (Result = '') and Assigned(PortPage) then
  begin
    Stored := Trim(PortPage.Values[0]);
    if IsValidPort(Stored) then Result := Stored;
  end;

  if Result = '' then
  begin
    if RegQueryStringValue(HKEY_LOCAL_MACHINE, 'Software\SureBackupAutomation', 'Port', Stored) then
    begin
      Stored := Trim(Stored);
      if IsValidPort(Stored) then Result := Stored;
    end;
  end;

  if Result = '' then Result := '8090';
end;

procedure InitializeWizard;
begin
  PortPage := CreateInputQueryPage(wpSelectDir,
    'Dashboard port',
    'Which TCP port should the dashboard listen on?',
    'The dashboard binds to localhost only. Setup reserves the URL so it can start without ' +
    'administrator rights afterwards.');
  PortPage.Add('Port:', False);
  { Prefilled from /PORT= when given, so an interactive run started with the
    switch shows the operator the same value the unattended path would use. }
  PortPage.Values[0] := GetPort('');
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  P: Integer;
begin
  Result := True;
  if CurPageID = PortPage.ID then begin
    P := StrToIntDef(PortPage.Values[0], -1);
    if (P < 1) or (P > 65535) then begin
      MsgBox('Enter a port between 1 and 65535.', mbError, MB_OK);
      Result := False;
    end;
  end;
end;

function VeeamConsolePath(): String;
var
  Core: String;
begin
  // Veeam.Backup.PowerShell is a LOCAL module that ships with the VBR console.
  // Same three probes the tool itself uses at runtime, minus the PSModulePath
  // scan, which Inno cannot read reliably before the environment is set up.
  Result := ExpandConstant('{commonpf64}') +
            '\Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1';
  if FileExists(Result) then Exit;

  Result := 'C:\Program Files\Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1';
  if FileExists(Result) then Exit;

  // A non-default installation location. CorePath points at ...\Backup\, and
  // the console sits beside it under the same product root.
  if RegQueryStringValue(HKEY_LOCAL_MACHINE, 'SOFTWARE\Veeam\Veeam Backup and Replication', 'CorePath', Core) then
  begin
    Core := RemoveBackslash(Trim(Core));
    Core := ExtractFileDir(Core);
    if Core <> '' then
    begin
      Result := Core + '\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1';
      if FileExists(Result) then Exit;
    end;
  end;

  Result := '';
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
  Target: String;
begin
  { Runs after the wizard and before the first file is copied -- the only hook
    that can free a file setup is about to replace.

    An upgrade over a running dashboard used to fail outright: the listener
    keeps lib\e_sqlite3.dll loaded, DeleteFile returns access denied, and in
    silent mode Inno auto-answers the retry prompt with Abort and rolls the
    whole installation back. Measured 2026-09-14 on a jump host: exit code 5,
    nothing installed, nothing on screen. A scripted rollout would simply not
    upgrade and nobody would know. }
  Result := '';
  Target := ExpandConstant('{app}');
  if not DirExists(Target) then Exit;   { fresh install, nothing to stop }

  ExtractTemporaryFile('Stop-Dashboard.ps1');

  { A verification run in progress is asked about first, not stopped: a run
    stopped while a machine is booted leaves its Veeam session behind, and
    the day's run is lost either way (customer, 23/10/2026, upgraded at 12:01
    during the 12:00 run). Silent setup does not stop it unless told to with
    /STOPRUN=yes; it exits instead, so a scripted rollout can try again. }
  if Exec(GetPwsh(''),
          '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}') +
          '\Stop-Dashboard.ps1" -InstallDir "' + Target + '" -CheckRunner',
          '', SW_HIDE, ewWaitUntilTerminated, Code) and (Code = 3) then
  begin
    Log('A verification run is in progress.');
    if WizardSilent() then
    begin
      if Lowercase(Trim(ExpandConstant('{param:STOPRUN|no}'))) <> 'yes' then
      begin
        Result := 'A verification run is in progress. Run setup again when it has finished, '
                + 'or add /STOPRUN=yes to stop it.';
        Exit;
      end;
      Log('/STOPRUN=yes: stopping the run.');
    end
    else if MsgBox('A verification run is in progress.' + Chr(13) + Chr(10) + Chr(13) + Chr(10)
                 + 'Setup has to stop it to replace the files. Today''s run is then lost, and a machine '
                 + 'that is booted in the lab may leave its SureBackup session running in Veeam.'
                 + Chr(13) + Chr(10) + Chr(13) + Chr(10)
                 + 'Stop the run and continue? Choose No to wait for it to finish (its progress is '
                 + 'on the console''s dashboard) and run setup again then.',
                 mbConfirmation, MB_YESNO or MB_DEFBUTTON2) <> IDYES then
    begin
      Result := 'Setup was cancelled because a verification run is in progress. Run setup again when it has finished.';
      Exit;
    end;
  end;

  if not Exec(GetPwsh(''),
              '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}') +
              '\Stop-Dashboard.ps1" -InstallDir "' + Target + '"',
              '', SW_HIDE, ewWaitUntilTerminated, Code) then
  begin
    Log('Stop-Dashboard could not be launched; continuing and letting the file copy decide.');
    Exit;
  end;
  Log('Stop-Dashboard exit code: ' + IntToStr(Code));
  if Code <> 0 then
    Result := 'The SureBackupAutomation dashboard is still running and setup cannot replace files it '
            + 'is using. Close it (or end the pwsh.exe process started from the installation folder) '
            + 'and run setup again.';
end;

function InitializeSetup(): Boolean;
var
  NL, Msg, Core: String;
  VerMS, VerLS: Cardinal;
begin
  Result := True;
  { Chr(13)+Chr(10) rather than #13#10: the ISPP preprocessor treats any line
    whose first non-blank character is '#' as a directive, so a wrapped
    '#13#10' in the middle of a concatenation aborts the compile with
    "Unknown preprocessor directive". }
  NL := Chr(13) + Chr(10);

  { First, because on a VBR 12 server it is the whole answer -- asking about
    PowerShell 7 there would only send the operator to install something that
    still cannot help.
    VBR 12 is refused: its PowerShell module loads only in Windows
    PowerShell 5.1 and its REST API stops at 1.2, so an install on it can
    never work. The console's Veeam.Backup.PowerShell.dll carries the build:
    13.0.2.29 on VBR-01, 12.3.2.4854 on VBR12-01. }
  Core := VeeamConsolePath();
  if Core <> '' then
  begin
    Core := ExtractFileDir(ExtractFileDir(Core)) + '\Veeam.Backup.PowerShell.dll';
    if GetVersionNumbers(Core, VerMS, VerLS) and ((VerMS shr 16) < 13) then
    begin
      Msg := 'Veeam Backup & Replication ' + IntToStr(VerMS shr 16) + '.' + IntToStr(VerMS and $FFFF) +
             ' is installed on this machine.' + NL + NL +
             'SureBackupAutomation supports Veeam Backup & Replication 13 and later only; ' +
             'version 12 is not supported.' + NL + NL +
             'Setup will now exit.';
      if WizardSilent() then
        Log('Prerequisite failed: Veeam Backup & Replication older than 13.')
      else
        MsgBox(Msg, mbCriticalError, MB_OK);
      Result := False;
    end;
  end;

  if not Result then Exit;

  { Fail fast with an explanation rather than installing something that cannot
    run: the Veeam SureBackup cmdlets refuse to load under Windows PowerShell
    5.1, and the VBR REST API cannot be reached from it either. }
  if not FileExists(ExpandConstant('{commonpf64}') + '\PowerShell\7\pwsh.exe')
     and not FileExists('C:\Program Files\PowerShell\7\pwsh.exe') then
  begin
    Msg := 'PowerShell 7 was not found.' + NL + NL +
           'SureBackupAutomation requires it: the Veeam SureBackup cmdlets will not load under ' +
           'Windows PowerShell 5.1, and the VBR REST API on port 9419 cannot be reached from it.' + NL + NL +
           'Install PowerShell 7 from https://aka.ms/powershell first.' + NL + NL +
           'Continue anyway?';
    { Suppressible, defaulting to No: a plain MsgBox is shown even under
      /VERYSILENT /SUPPRESSMSGBOXES, so a scripted install on a server without
      PowerShell 7 waited for a click nobody could give (seen 01/10/2026 on
      VBR12-01 over WinRM). }
    if SuppressibleMsgBox(Msg, mbConfirmation, MB_YESNO, IDNO) = IDNO then
      Result := False;
  end;

  if not Result then Exit;

  { Hard prerequisite, not a warning.
    Veeam.Backup.PowerShell ships with the VBR console and is local: the VBR
    REST API has zero representation of a virtual lab, an application group or
    a classic SureBackup job, so without the module the tool discovers no labs,
    finds no eligible machines and can never run. Installing anyway produces a
    console that looks healthy -- both REST checks pass against a remote VBR --
    while being incapable of verifying anything. That is a worse outcome than
    refusing here, so this one blocks.
    /FORCE exists for a console in a layout these probes do not recognise. }
  if VeeamConsolePath() = '' then
  begin
    if ExpandConstant('{param:FORCE|no}') <> 'no' then
    begin
      Log('Veeam console not detected; continuing because /FORCE was passed.');
    end
    else
    begin
      Msg := 'The Veeam Backup & Replication console was not found on this machine.' + NL + NL +
             'SureBackupAutomation drives virtual labs, application groups and SureBackup jobs, and none of ' +
             'those exist in the VBR REST API -- they are reachable only through Veeam.Backup.PowerShell, ' +
             'which is installed together with the console and cannot be used over the network.' + NL + NL +
             'Install this tool on the backup server itself, or install the VBR console here first, matching ' +
             'the backup server build.' + NL + NL +
             'If the console IS installed somewhere Setup cannot detect, re-run Setup with /FORCE.' + NL + NL +
             'Setup will now exit.';
      if WizardSilent() then
        Log('Prerequisite failed: VBR console / Veeam.Backup.PowerShell not found. Pass /FORCE to override.')
      else
        MsgBox(Msg, mbCriticalError, MB_OK);
      Result := False;
    end;
  end;

end;

{ ---------------------------------------------------------------------------
  Uninstall: offer to take the installation folder with it.

  Inno removes only what it installed, so data\ survives -- and that is the
  right default, because it holds the verification history (which machines
  were proven recoverable, and when), config.json and the stored credentials.
  Discarding that silently is the worst thing an uninstall of this tool could
  do, so the question defaults to No.

  But leaving it unasked is its own failure: the operator is told nothing, and
  a folder under Program Files stays behind holding VBR and vCenter passwords.
  The uninstall hook used to print the path, except it runs hidden, so that
  sentence has never once reached a human. Asking is the only form of this
  that works.
  --------------------------------------------------------------------------- }
function AskAboutData(): Boolean;
var
  NL, Dir, Msg, Flag: String;
begin
  Result := False;
  Dir := ExpandConstant('{app}') + '\data';
  if not DirExists(Dir) then Exit;

  { An unattended removal cannot ask and must not guess. Keeping the history is
    the safe answer; /PURGEDATA=yes is how a scripted rollback says otherwise. }
  if UninstallSilent() then
  begin
    Flag := Lowercase(Trim(ExpandConstant('{param:PURGEDATA|no}')));
    Result := (Flag = 'yes') or (Flag = 'true') or (Flag = '1');
    if Result then Log('PURGEDATA: removing the data directory.');
    Exit;
  end;

  NL := Chr(13) + Chr(10);
  Msg := 'Delete the SureBackupAutomation folder and everything left in it?' + NL + NL +
         ExpandConstant('{app}') + NL + NL +
         'It holds the verification history -- which machines were proven recoverable and when -- ' +
         'along with config.json, the stored VBR and vCenter credentials, and the logs.' + NL + NL +
         'Choose No to keep the folder. Nothing runs from it once the tool is removed, and ' +
         'reinstalling to the same location picks the history back up.' + NL + NL +
         'Choose Yes only if you are done with this installation. It cannot be undone.';
  Result := MsgBox(Msg, mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Dir: String;
begin
  { Asked before anything is removed and acted on after. Asking first means the
    operator answers while the installation is still there to go and look at;
    deleting last means Inno has already taken out everything it owns, so what
    this removes is data\ and the empty shell around it, nothing more. }
  if CurUninstallStep = usUninstall then
    PurgeData := AskAboutData();

  if CurUninstallStep = usPostUninstall then
  begin
    if not PurgeData then Exit;

    Dir := RemoveBackslash(Trim(ExpandConstant('{app}')));
    // Three characters or fewer means the app directory resolved to a drive
    // root, which can only be a bug. Refuse it rather than recurse over the
    // whole disk.
    // Line comments deliberately: a brace comment cannot mention a constant
    // like the one above in braces, because its closing brace ends the comment
    // and the rest of the sentence compiles as code. Same trap as in GetPwsh.
    if (Dir = '') or (Length(Dir) <= 3) then
    begin
      Log('Refusing to purge: {app} did not resolve to a real directory.');
      Exit;
    end;

    DelTree(Dir + '\data', True, True, True);
    { The folder itself can go too: Inno runs the uninstaller from a copy in
      the temporary directory, so unins000.exe in here is not holding itself
      open. }
    DelTree(Dir, True, True, True);
    Log('Purged ' + Dir);
  end;
end;

