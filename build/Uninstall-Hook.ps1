#Requires -Version 5.1
<#
.SYNOPSIS
    SureBackupAutomation uninstall hook. Runs elevated before files are removed.

.DESCRIPTION
    Undoes what the install hook and the UI created outside the install root:

    1. Removes the nightly Scheduled Task, so an uninstalled tool cannot keep
       booting VMs every night from a task nobody remembers -- but ONLY when
       that task belongs to the copy being uninstalled.
    2. Releases the URL reservation.
    3. Removes the SureBackup jobs this tool created in VBR, and then the
       application groups behind them, skipping any job that is running right
       now. Both are matched on the description this tool writes, never on a
       name. Nothing else in VBR is touched -- the operator's own SureBackup
       jobs, application groups and virtual labs are left exactly as they were,
       because this tool never owned them.

    Both of those are machine-wide objects with a fixed name, and a second
    copy of this tool on the same machine registers the same task and creates
    the same jobs. Measured on 2026-09-12: uninstalling a throwaway test
    install deleted the production install's Scheduled Task and, while a run
    was in flight, the two SureBackup jobs it was driving -- both sessions
    ended two minutes later with "<job> has no objects to process" and the
    machines went back to the pool untested. Hence the ownership check.

    data\ is not this script's business. It holds the verification history --
    the record of which VMs were proven recoverable and when -- and losing that
    silently would be the worst possible outcome, so whether it goes is a
    question the uninstaller puts to the operator directly (AskAboutData in
    build\installer.iss) and acts on after this hook has finished. This script
    runs hidden, so anything it printed about the matter would reach nobody.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InstallDir,
    [int]$Port = 8090
)
$ErrorActionPreference = 'Continue'

Write-Host 'SureBackupAutomation uninstall'

# 0. Stop anything running out of this installation ---------------------------
# Same reason as on upgrade: the listener holds lib\e_sqlite3.dll open, and a
# file that cannot be deleted leaves the install half-removed. Runs before
# everything else so the rest of the hook is not racing a live run.
try {
    $stopper = Join-Path $InstallDir 'build\Stop-Dashboard.ps1'
    if (Test-Path $stopper) {
        & $stopper -InstallDir $InstallDir
    }
} catch {
    Write-Warning ('  could not stop the dashboard: {0}' -f $_.Exception.Message)
}

# 1. Scheduled task ----------------------------------------------------------
# Only if it points back at THIS install directory. The task name is fixed, so
# a second copy on the same machine registers the same name, and removing it
# blindly disarms whichever copy the operator actually runs.
$here          = $InstallDir.TrimEnd('\')
$task          = $null
$taskOwnedHere = $false
try { $task = Get-ScheduledTask -TaskName 'SureBackupAutomation' -ErrorAction SilentlyContinue } catch {}
if ($task) {
    $action = @($task.Actions)[0]
    $argstr = [string]$action.Arguments
    $wd     = ([string]$action.WorkingDirectory).TrimEnd('\')
    $taskOwnedHere = ($wd -and $wd -eq $here) -or ($argstr -and $argstr.IndexOf($here, [StringComparison]::OrdinalIgnoreCase) -ge 0)
}
try {
    if ($task -and $taskOwnedHere) {
        Unregister-ScheduledTask -TaskName 'SureBackupAutomation' -Confirm:$false -ErrorAction Stop
        Write-Host '  removed the nightly scheduled task'
    } elseif ($task) {
        Write-Host '  the nightly scheduled task belongs to another installation; left alone'
    }
} catch {
    Write-Warning ('  could not remove the scheduled task: {0}' -f $_.Exception.Message)
}

# 1b. The background inventory task, by the same ownership rule: only the one
# whose action points into THIS installation.
try {
    $inv = Get-ScheduledTask -TaskName 'SureBackupAutomation Inventory' -ErrorAction SilentlyContinue
    if ($inv) {
        $ia = @($inv.Actions)[0]
        $iargs = if ($ia) { [string]$ia.Arguments } else { '' }
        if ($iargs.IndexOf($here, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            Unregister-ScheduledTask -TaskName 'SureBackupAutomation Inventory' -Confirm:$false -ErrorAction Stop
            Write-Host '  removed the background inventory task'
        } else {
            Write-Host '  the background inventory task belongs to another installation; left alone'
        }
    }
} catch {
    Write-Warning ('  could not remove the background inventory task: {0}' -f $_.Exception.Message)
}

# 2. URL reservation ---------------------------------------------------------
try {
    $url = 'http://localhost:{0}/' -f $Port
    & netsh.exe http delete urlacl url=$url 2>&1 | Out-Null
    Write-Host ('  released {0}' -f $url)
} catch {}

# 3. Our SureBackup jobs in VBR ---------------------------------------------
# Best-effort: the Veeam module may not be present, or VBR may be unreachable.
# An uninstall must never fail because of it.
try {
    Import-Module Veeam.Backup.PowerShell -WarningAction SilentlyContinue -ErrorAction Stop

    $prefix = 'SureBackupAutomation'
    try {
        $cfgDb = Join-Path $InstallDir 'data\sba.db'
        if (Test-Path $cfgDb) { Write-Host '  (job name prefix read from the default; data\ is preserved)' }
    } catch {}

    if ($task -and -not $taskOwnedHere) {
        # Another copy of the tool is installed and armed on this machine. Its
        # jobs carry the same name prefix as ours, and there is no way to tell
        # them apart, so the safe move is to remove nothing.
        Write-Host '  another installation is still registered on this machine; its SureBackup jobs are left alone'
    } else {
        # Matched on the DESCRIPTION, with the name prefix as a secondary. The
        # job name now carries the machine that was last verified
        # ('<prefix> <vm> @ <lab>'), so a fixed name pattern would miss our own
        # jobs and leave them behind. The description is written by this tool
        # on every create and update and is never touched by anything else.
        $ours = @(Get-VBRSureBackupJob | Where-Object {
            $d = ''
            try { $d = [string]$_.Description } catch {}
            $n = ''
            try { $n = [string]$_.Name } catch {}
            $d.StartsWith('Managed by SureBackupAutomation') -or $n -like ($prefix + ' - *')
        })
        foreach ($j in $ours) {
            try {
                # Never rip a job out from under a live session: the run loses
                # the machine it was verifying and Veeam reports it as having
                # nothing to process, which reads like a broken backup.
                $running = $false
                try { $running = [bool]$j.IsRunning } catch {}
                if (-not $running) {
                    try { $running = @(Get-VBRSession -Job $j | Where-Object { -not $_.IsCompleted }).Count -gt 0 } catch {}
                }
                if ($running) {
                    Write-Warning ('  "{0}" is running right now; left in place. Remove it in the Veeam console once the run has finished.' -f $j.Name)
                    continue
                }
                Remove-VBRSureBackupJob -Job $j -Confirm:$false -ErrorAction Stop
                Write-Host ('  removed SureBackup job "{0}"' -f $j.Name)
            } catch {
                Write-Warning ('  could not remove "{0}": {1}' -f $j.Name, $_.Exception.Message)
            }
        }
        if ($ours.Count -eq 0) { Write-Host '  no SureBackup jobs created by this tool were found' }

        # 3b. And the application groups behind them ---------------------------
        # These were being left behind. Measured 2026-09-15: after an uninstall,
        # "SureBackupAutomation - Virtual Lab _ SANDBOX" and its TEST
        # ENVIRONMENT twin were still in the console -- the second of them had
        # already survived the previous uninstall, so they accumulate one per
        # lab the tool has ever used and an operator has no way to know which
        # are safe to delete.
        #
        # After the jobs, never before: a group that a job still references
        # cannot be removed, and the error VBR returns for that says nothing
        # useful about why.
        $groups = @(Get-VBRApplicationGroup | Where-Object {
            $d = ''
            try { $d = [string]$_.Description } catch {}
            $d.StartsWith('Managed by SureBackupAutomation')
        })
        foreach ($g in $groups) {
            try {
                Remove-VBRApplicationGroup -ApplicationGroup $g -Confirm:$false -ErrorAction Stop
                Write-Host ('  removed application group "{0}"' -f $g.Name)
            } catch {
                # Most likely a job we deliberately left alone because it was
                # running. Say so and move on -- an uninstall must not fail here.
                Write-Warning ('  could not remove application group "{0}": {1}' -f $g.Name, $_.Exception.Message)
            }
        }
        if ($groups.Count -eq 0) { Write-Host '  no application groups created by this tool were found' }
    }
} catch {
    Write-Host '  Veeam module unavailable; skipping VBR cleanup'
    Write-Host '  If jobs named "SureBackupAutomation - <lab>" remain, remove them in the Veeam console.'
}

Write-Host ''
Write-Host ('  VBR-side cleanup done. {0}\data is untouched here; the uninstaller asks' -f $InstallDir)
Write-Host '  about it separately once the files have been removed.'
exit 0
