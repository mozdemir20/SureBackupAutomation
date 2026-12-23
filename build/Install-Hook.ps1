#Requires -Version 5.1
<#
.SYNOPSIS
    SureBackupAutomation post-install hook. Runs once, elevated, at the end of
    the Inno Setup wizard.

.DESCRIPTION
    1. Creates <InstallDir>\data\ and grants BUILTIN\Users modify rights on it,
       so the dashboard can write logs and the database while the rest of the
       install root stays read-only per Windows convention.
    2. Seeds data\config.json from the shipped template, only when missing, so
       an upgrade never overwrites the operator's connection settings.
    3. Reserves http://localhost:<port>/ so the listener can bind without
       elevation.
    4. Verifies PowerShell 7 is present and warns clearly if it is not --
       nothing in this tool works without it.

    Nothing is written under %PROGRAMDATA%: everything writable stays inside
    the install root, which is the convention the sibling stallwatch project
    adopted after customer feedback.

    Note this hook does NOT register the nightly Scheduled Task. That is done
    from the Schedule page in the UI, because the operator has to choose the
    run time and the account first, and a task created blindly at install time
    would start booting VMs before anything is configured.

.PARAMETER InstallDir
    Where Inno Setup placed the program files.

.PARAMETER Port
    Dashboard port to reserve.

.PARAMETER DoUrlacl
    'yes' to reserve the URL, anything else to skip.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InstallDir,
    [int]$Port = 8090,
    [string]$DoUrlacl = 'yes'
)
$ErrorActionPreference = 'Continue'

if ($Port -lt 1 -or $Port -gt 65535) { $Port = 8090 }
$dataDir = Join-Path $InstallDir 'data'

Write-Host 'SureBackupAutomation post-install'

# 1. Writable data directory -------------------------------------------------
foreach ($d in @($dataDir, (Join-Path $dataDir 'logs'), (Join-Path $dataDir 'runlogs'))) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}
# SIDs, not names: 'BUILTIN\Users' is localised on a non-English Windows, so
# the literal fails to resolve there and the grant silently does not happen --
# after which a non-admin dashboard cannot write its own log or database.
#   S-1-5-32-545 = BUILTIN\Users
& icacls.exe $dataDir /grant '*S-1-5-32-545:(OI)(CI)(M)' /T 2>&1 | Out-Null
Write-Host ('  data directory ready: {0}' -f $dataDir)

# ...but NOT the credential store. /T walks the existing tree and lands an
# explicit ACE on every file it finds, so on an UPGRADE the line above hands
# BUILTIN\Users modify rights on data\.secrets -- which it did not have a
# moment earlier, because Set-SbaSecret breaks inheritance on that one file
# and restricts it to Administrators and SYSTEM. The DPAPI scope has to be
# LocalMachine for the SYSTEM-owned Scheduled Task to decrypt anything, so
# read access to that file IS access to the VBR and vCenter passwords.
#
# Nothing restored the ACL until somebody happened to re-save a password. Put
# it back here, immediately, and the server and the runner re-assert it at
# startup as well.
#   S-1-5-32-544 = Administrators, S-1-5-18 = SYSTEM,
#   S-1-5-11 = Authenticated Users, S-1-1-0 = Everyone
$secretStore = Join-Path $dataDir '.secrets'
if (Test-Path -LiteralPath $secretStore) {
    & icacls.exe $secretStore /inheritance:r /remove:g '*S-1-5-32-545' '*S-1-5-11' '*S-1-1-0' 2>&1 | Out-Null
    & icacls.exe $secretStore /grant:r '*S-1-5-32-544:(F)' '*S-1-5-18:(F)' 2>&1 | Out-Null
    Write-Host '  credential store re-locked to Administrators and SYSTEM'
}

# 2. Seed config -------------------------------------------------------------
$target   = Join-Path $dataDir 'config.json'
$template = Join-Path $InstallDir 'config.json.template'
if (-not (Test-Path $target) -and (Test-Path $template)) {
    try {
        $json = Get-Content -LiteralPath $template -Raw -Encoding UTF8
        # Only the port is substituted; everything else the operator sets in the UI.
        $json = $json -replace '"port"\s*:\s*8090', ('"port": {0}' -f $Port)
        Set-Content -LiteralPath $target -Value $json -Encoding UTF8
        Write-Host ('  seeded config.json (port {0})' -f $Port)
    } catch {
        Write-Warning ('  could not seed config.json: {0}' -f $_.Exception.Message)
    }
} elseif (Test-Path $target) {
    # An upgrade. Every operator setting is left exactly as it was -- with one
    # exception: the port. Setup reserved the URL for the port chosen in the
    # wizard, so leaving a different port in config.json would have the
    # dashboard bind one port while the reservation covers another, and the
    # listener then needs elevation it is not supposed to need. Applying the
    # operator's own choice is not overwriting their settings behind their
    # back; silently ignoring it would be the surprise.
    try {
        $cfg = Get-Content -LiteralPath $target -Raw -Encoding UTF8 | ConvertFrom-Json
        $current = 0
        try { $current = [int]$cfg.server.port } catch {}
        if ($current -ne $Port) {
            $cfg.server.port = $Port
            ($cfg | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $target -Encoding UTF8
            Write-Host ('  config.json kept; server.port updated {0} -> {1} to match the reserved URL' -f $current, $Port)
        } else {
            Write-Host '  config.json already exists, left untouched'
        }
    } catch {
        Write-Warning ('  config.json exists but could not be read, left untouched: {0}' -f $_.Exception.Message)
    }
}

# 3. URL reservation ---------------------------------------------------------
if ($DoUrlacl -eq 'yes') {
    $url = 'http://localhost:{0}/' -f $Port
    & netsh.exe http add urlacl url=$url user='BUILTIN\Users' 2>&1 | Out-Null
    Write-Host ('  reserved {0}' -f $url)
}

# 4. PowerShell 7 check ------------------------------------------------------
$pwsh = @(
    (Join-Path $env:ProgramW6432 'PowerShell\7\pwsh.exe'),
    'C:\Program Files\PowerShell\7\pwsh.exe'
) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1

if ($pwsh) {
    Write-Host ('  PowerShell 7 found: {0}' -f $pwsh)
} else {
    Write-Warning '  PowerShell 7 was NOT found.'
    Write-Warning '  SureBackupAutomation cannot run without it: the Veeam SureBackup cmdlets'
    Write-Warning '  refuse to load under Windows PowerShell 5.1, and the VBR REST API on port'
    Write-Warning '  9419 cannot be reached from it. Install it from https://aka.ms/powershell.'
}

# 5. Veeam module check ------------------------------------------------------
$veeam = 'C:\Program Files\Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1'
if (Test-Path $veeam) {
    Write-Host '  Veeam.Backup.PowerShell found'
} else {
    Write-Warning '  Veeam.Backup.PowerShell was not found in the default location.'
    Write-Warning '  Install the VBR console on this machine, or run the tool on the backup server.'
}

# 6. Background inventory task -----------------------------------------------
# Unlike the nightly run, this task boots nothing: it only keeps the inventory
# current while the console is closed, and exits in a second when nothing is
# due. Registered here because this hook always runs elevated; the console
# would otherwise do it only the first time an administrator opens it, and a
# silent install, or one whose "open the dashboard" box was cleared, left it
# missing until then.
if ($pwsh -and $PSVersionTable.PSVersion.Major -ge 7) {
    try {
        Import-Module (Join-Path $InstallDir 'src\Sba.psd1') -Force -ErrorAction Stop
        [void](Initialize-SbaDb)
        $t = Confirm-SbaInventoryTask
        if ($t) { Write-Host '  background inventory task registered' }
        else    { Write-Warning '  background inventory task could not be registered; the console will register it when an administrator opens it' }
    } catch {
        Write-Warning ('  background inventory task not registered now: {0}' -f $_.Exception.Message)
    }
}

Write-Host 'Done.'
exit 0
