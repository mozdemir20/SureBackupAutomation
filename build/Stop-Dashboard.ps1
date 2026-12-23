#Requires -Version 5.1
<#
.SYNOPSIS
    Stops a SureBackupAutomation dashboard running out of a given install
    directory, so setup can replace files that it holds open.

.DESCRIPTION
    Run by the installer BEFORE any file is copied, and by the uninstall hook
    before files are removed.

    Without it an upgrade over a running dashboard fails and Inno Setup rolls
    the whole thing back: the listener keeps lib\e_sqlite3.dll loaded, the
    file cannot be replaced, and in silent mode the prompt is auto-answered
    with Abort. Measured 2026-09-14 on a jump host -- exit code 5, nothing
    installed, and nothing on screen to say why. Telling operators to close
    the dashboard first is not enough: a scripted rollout has nobody to tell.

    The hourly inventory refresh and a sandbox's process load the same DLL.
    An upgrade that met the inventory task on 08/10/2026 was rolled back the
    same way, so they are stopped too: the refresh runs again at its next
    trigger, and a sandbox is picked up again by the new console.

    Only processes started from THIS install directory are stopped. A second
    copy of the tool elsewhere on the machine, or an unrelated pwsh, is left
    alone -- the same ownership rule the uninstall hook applies to the
    scheduled task and to VBR jobs.

.PARAMETER InstallDir
    The installation being upgraded or removed.

.PARAMETER TimeoutSec
    How long to wait for the file handles to be released after asking the
    process to stop.

.PARAMETER CheckRunner
    Stops nothing: exits 3 when a verification run of this installation is
    in progress, 0 otherwise. Setup asks first, because stopping a run
    while a machine is booted leaves its Veeam session behind, and stopping
    it at all loses that day's run (customer, 23/10/2026: upgraded at 12:01
    during the 12:00 run).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InstallDir,
    [int]$TimeoutSec = 30,
    [switch]$CheckRunner
)
$ErrorActionPreference = 'Continue'

$dir = $InstallDir.TrimEnd('\')
if (-not $dir) { exit 0 }

# Command line is the only reliable discriminator: the listener is a plain
# pwsh.exe, indistinguishable from any other by name or window title.
$targets = @()
try {
    $targets = @(Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe' OR Name = 'powershell.exe'" -ErrorAction Stop |
        Where-Object {
            $cl = [string]$_.CommandLine
            $cl -and $cl.IndexOf($dir, [StringComparison]::OrdinalIgnoreCase) -ge 0 -and
            ($cl -match 'Start-SbaServer\.ps1' -or $cl -match 'Invoke-SbaRun\.ps1' -or
             $cl -match 'Invoke-SbaInventoryRefresh\.ps1' -or $cl -match 'Invoke-SbaSandbox\.ps1')
        })
} catch {
    Write-Host ('  could not enumerate processes: {0}' -f $_.Exception.Message)
}

if ($CheckRunner) {
    $runs = @($targets | Where-Object { [string]$_.CommandLine -match 'Invoke-SbaRun\.ps1' })
    if ($runs.Count) {
        Write-Host ('  a verification run is in progress (pid {0})' -f (($runs | ForEach-Object { $_.ProcessId }) -join ', '))
        exit 3
    }
    Write-Host '  no verification run is in progress'
    exit 0
}

if (-not $targets.Count) {
    Write-Host '  no dashboard or runner is using this installation'
    exit 0
}

foreach ($t in $targets) {
    $what = switch -Regex ([string]$t.CommandLine) {
        'Invoke-SbaRun'              { 'runner'; break }
        'Invoke-SbaInventoryRefresh' { 'inventory refresh'; break }
        'Invoke-SbaSandbox'          { 'sandbox process'; break }
        default                      { 'dashboard' }
    }
    Write-Host ('  stopping the {0} (pid {1})' -f $what, $t.ProcessId)
    try { Stop-Process -Id $t.ProcessId -Force -ErrorAction Stop } catch {
        Write-Host ('    could not stop pid {0}: {1}' -f $t.ProcessId, $_.Exception.Message)
    }
}

# Exiting is not the same as having released the native SQLite DLL, and it is
# the DLL that blocks the copy. Wait for the processes to actually be gone.
$deadline = (Get-Date).AddSeconds($TimeoutSec)
while ((Get-Date) -lt $deadline) {
    $alive = @($targets | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
    if (-not $alive.Count) { break }
    Start-Sleep -Milliseconds 400
}
$alive = @($targets | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })
if ($alive.Count) {
    Write-Host ('  {0} process(es) would not stop' -f $alive.Count)
    exit 1
}

# A short settle: Windows releases the image handle a moment after exit.
Start-Sleep -Milliseconds 800
Write-Host '  stopped'
exit 0
