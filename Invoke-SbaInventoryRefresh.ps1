<#
.SYNOPSIS
    SureBackupAutomation background inventory refresh (headless).
.DESCRIPTION
    What the "SureBackupAutomation Inventory" Scheduled Task runs, every five
    minutes, whether or not the console is open. Almost every invocation
    decides there is nothing to do and exits within a few seconds; a refresh
    happens only when all of these hold:

      - the interval on the Connections page is not 0
        (setting inventory.autoRefreshMinutes)
      - the last refresh of any kind -- the console's, a run's, this task's --
        is at least that old
      - VBR has been configured
      - no verification run is in progress (it refreshed at its own start and
        is now driving Veeam)
      - nobody else is refreshing right now (Invoke-SbaInventoryRefresh's
        machine-wide lock; this script does not wait for it)

    Exit code 0 in every one of those cases, including a skip: the Task
    Scheduler history should read as healthy when the task is doing its job.
    A refresh that fails exits 1, with the reason in the application log.
.PARAMETER Force
    Refresh now even if the interval has not elapsed or is 0.
.EXAMPLE
    pwsh -File Invoke-SbaInventoryRefresh.ps1 -Force
#>
[CmdletBinding()]
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# The same invariant-culture pin as the server and the runner: this process
# writes the timestamps the rest of the tool compares against.
[System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
[System.Threading.Thread]::CurrentThread.CurrentCulture         = [System.Globalization.CultureInfo]::InvariantCulture

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

if ($PSVersionTable.PSVersion.Major -lt 6) {
    Write-Error (('SureBackupAutomation requires PowerShell 7. This host is PowerShell {0}. ' +
                  'Run via "{1}\PowerShell\7\pwsh.exe".') -f $PSVersionTable.PSVersion, $env:ProgramW6432)
    exit 2
}

Import-Module (Join-Path $scriptRoot 'src\Sba.psd1') -Force -ErrorAction Stop
[void](Initialize-SbaDb)
Set-SbaLogConfigFromConfig

$cid = New-SbaCorrelationId

# The monthly compliance report rides on this task because it is the one
# thing that runs every few minutes whether or not the console is open. Cheap
# when nothing is due (two settings reads), and never allowed to stop the
# refresh below.
try { [void](Invoke-SbaMonthlyReportIfDue -CorrelationId $cid) }
catch { Write-SbaLogWarn -Component 'Report' -CorrelationId $cid -Message 'Monthly report could not be sent' -Context @{ error = $_.Exception.Message } }

# A scheduled run that was due and not made leaves no digest, so it is told by
# an e-mail of its own, once (25/11/2026).
try { [void](Send-SbaMissedRunNotice -CorrelationId $cid) }
catch { Write-SbaLogWarn -Component 'Mail' -CorrelationId $cid -Message 'Missed run notice could not be sent' -Context @{ error = $_.Exception.Message } }

# The daily database copy, on the same footing: at the time set on the
# System page, whether or not the console is open or a run happens that day.
try { [void](Invoke-SbaDatabaseBackupIfDue -CorrelationId $cid) }
catch { Write-SbaLogWarn -Component 'Maint' -CorrelationId $cid -Message 'Database backup failed' -Context @{ error = $_.Exception.Message } }

# A sandbox whose process is gone (a reboot, a crash) gets a new one, which
# picks up where the old one was: watched, reminded, stopped when asked. The
# console does the same when its Virtual Labs page is open; this covers the
# hours nobody looks (20/11/2026).
try { Confirm-SbaSandboxProcesses -CorrelationId $cid -Detached }
catch { Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $cid -Message 'Sandbox processes could not be checked' -Context @{ error = $_.Exception.Message } }

# ---- is a refresh due? -----------------------------------------------------
$mins = 60
try { $mins = [int](Get-SbaSetting -Key 'inventory.autoRefreshMinutes') } catch {}
if (-not $Force) {
    if ($mins -le 0) { exit 0 }

    $last = $null
    try {
        $v = Get-SbaSetting -Key 'inventory.lastRefreshUtc'
        if ($v -is [datetime]) { $last = $v.ToUniversalTime() }
        elseif ($v) {
            $d = [datetime]::MinValue
            if ([datetime]::TryParse([string]$v, [Globalization.CultureInfo]::InvariantCulture,
                                     [Globalization.DateTimeStyles]::RoundtripKind, [ref]$d)) { $last = $d.ToUniversalTime() }
        }
    } catch {}
    # Two minutes of slack, so a task that fires every five minutes does not
    # push an hourly refresh out to 65 minutes by arriving just too early.
    if ($last -and ([DateTime]::UtcNow - $last).TotalMinutes -lt ($mins - 2)) { exit 0 }
}

if (-not [string](Import-SbaConfig).vbr.username) { exit 0 }

$live = @(Invoke-SbaDbQuery -Sql "SELECT id FROM run WHERE status = 'running' LIMIT 1;")
if ($live.Count) {
    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $cid `
        -Message 'Background inventory refresh skipped: a verification run is in progress'
    exit 0
}

# ---- refresh -----------------------------------------------------------------
Write-SbaLogInfo -Component 'Inventory' -CorrelationId $cid -Message 'Background inventory refresh started' `
    -Context @{ intervalMinutes = $mins; forced = [bool]$Force; user = [Environment]::UserName }
try {
    $r = Invoke-SbaInventoryRefresh -CorrelationId $cid -WaitSeconds 0
    if (-not $r) { exit 0 }   # somebody else is refreshing: their result will do
    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $cid -Message 'Background inventory refresh finished' `
        -Context @{ eligible = $r.Vms.Summary.Eligible; labs = $r.Labs.Labs }
    exit 0
} catch {
    Write-SbaLogError -Component 'Inventory' -CorrelationId $cid `
        -Message 'Background inventory refresh failed' -ErrorRecord $_
    exit 1
}
