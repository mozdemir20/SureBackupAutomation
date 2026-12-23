<#
.SYNOPSIS
    SureBackupAutomation nightly runner (headless).

.DESCRIPTION
    Performs one rotation run: refresh inventory, draw this cycle's next VMs
    from the pool, place them across the eligible Virtual Labs, verify them in
    the per-lab SureBackup job, record every result, and send the digest.

    This is the entry point the Windows Scheduled Task calls, and it is also
    what the web UI spawns for "Run now". It never needs the UI to be running.

    Must run under PowerShell 7: Veeam.Backup.PowerShell 13 requires it, and
    Windows PowerShell 5.1 cannot complete a TLS handshake with the VBR REST
    service on port 9419.

.PARAMETER Quota
    VMs to verify tonight. Defaults to the current cycle's quota.

.PARAMETER VmId
    Verify exactly these machines, by database id, instead of drawing from the
    rotation pool. The run is otherwise identical and its results count towards
    coverage like any other.

.PARAMETER VmLab
    With -VmId: the lab each machine is verified in when it can be, as
    machine:lab database ids ("14:3,45:7"). What "Verify now" showed.

.PARAMETER WhatIf
    Compute and print the plan without writing a run, touching any Veeam
    object, or booting anything. Always worth running once before the first
    real night.

.PARAMETER Force
    Run again even though a run already finished today.

.PARAMETER NoEmail
    Skip the digest e-mail for this run.

.PARAMETER LabId
    Restrict this run to specific labs (database lab ids). Useful for a first
    cautious run against one lab.

.EXAMPLE
    pwsh -File Invoke-SbaRun.ps1 -WhatIf

.EXAMPLE
    pwsh -File Invoke-SbaRun.ps1 -Quota 1 -Trigger manual
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [int]$Quota,
    # Verify these machines (database ids, comma separated) instead of drawing
    # from the pool. Used by the console's "Verify now" on the inventory page.
    #
    # A STRING, not [int[]]: pwsh -File passes "-VmId 14,45" as one argument,
    # and converting that to a number is culture-aware -- "14,45" became 1445
    # on this machine, and the run went looking for a machine id nobody has.
    # Splitting it here, where the format is ours, removes the guess.
    [string]$VmId,
    [string]$VmLab,
    [ValidateSet('schedule','manual','ondemand')][string]$Trigger = 'schedule',
    [int[]]$LabId,
    [switch]$Force,
    [switch]$NoEmail,
    [switch]$SkipInventory
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# The same invariant-culture pin the server sets, and it matters more here:
# this process is the one that writes run_date, started_utc, ended_utc and the
# heartbeat. On a Finnish host the ISO stamps would carry dots instead of
# colons; on a Saudi or Thai one run_date would be written in the Hijri or
# Buddhist calendar and the rotation would stop recognising its own days.
# See the fuller note in Start-SbaServer.ps1.
[System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
[System.Threading.Thread]::CurrentThread.CurrentCulture         = [System.Globalization.CultureInfo]::InvariantCulture

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

# BEFORE the import, not after. The manifest declares PowerShellVersion 7.0, so
# under Windows PowerShell 5.1 Import-Module throws its own error first and the
# Scheduled Task history records a module-load failure instead of the one
# sentence that explains it.
if ($PSVersionTable.PSVersion.Major -lt 6) {
    # Parentheses around the whole concatenation: -f binds tighter than +.
    Write-Error (('SureBackupAutomation requires PowerShell 7. This host is PowerShell {0}. ' +
                  'Run via "{1}\PowerShell\7\pwsh.exe".') -f $PSVersionTable.PSVersion, $env:ProgramW6432)
    exit 2
}

Import-Module (Join-Path $scriptRoot 'src\Sba.psd1') -Force -ErrorAction Stop

[void](Initialize-SbaDb)
Set-SbaLogConfigFromConfig

# Pre-1.1 installs kept one vCenter password under a fixed name; 1.1 keys it by
# host. Without this an upgrade looks like a credential loss.
Update-SbaVCenterSecrets -Config (Import-SbaConfig)

# The same re-assertion the server does, because the runner is frequently the
# first thing to start after an upgrade -- the Scheduled Task fires whether or
# not anybody has opened the console. See Protect-SbaSecretStore.
[void](Protect-SbaSecretStore)

$cid = New-SbaCorrelationId
$sw  = [Diagnostics.Stopwatch]::StartNew()

# A run-scoped correlation id ties every log line, every REST call and every
# Veeam cmdlet invocation of this night together across all three log streams.
Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Runner started' -Context @{
    version   = (Get-SbaVersion)
    psVersion = $PSVersionTable.PSVersion.ToString()
    trigger   = $Trigger
    quota     = $Quota
    whatIf    = [bool]$WhatIfPreference
    pid       = $PID
}

# What the person watching reads (the run dock shows this output until the
# run's own record exists, and a run log is read the same way). Who started
# it and when, in words; the correlation id, PowerShell version and trigger
# are in the 'Runner started' log line above, where support looks for them.
$startedText = $(if ($WhatIfPreference) { 'Dry run started' }
                 elseif ($VmId) { 'Verification of the machines you picked started' }
                 elseif ($Trigger -eq 'schedule') { 'Scheduled verification run started' }
                 else { 'Verification run started' })
Write-Host ('{0} at {1}.' -f $startedText, (Get-Date).ToString('dd/MM/yyyy HH:mm'))
if ($Trigger -eq 'schedule' -and -not $VmId -and -not $WhatIfPreference -and (Get-SbaRunDay -Trigger $Trigger) -lt (Get-Date).Date) {
    Write-Host ('This is the run that was due on {0}, starting late (usually because the server was off at that time). The next scheduled run is not affected.' -f (Get-SbaRunDay -Trigger $Trigger).ToString('dd/MM/yyyy'))
}
$drawText = $(if ($VmId) { 'placing the machines you picked in a lab' } else { 'drawing the machines from the pool' })
Write-Host $(if ($SkipInventory) { ($drawText.Substring(0, 1).ToUpper() + $drawText.Substring(1) + '.') } else { 'Bringing the inventory up to date first (only the newest restore points when it is recent), then ' + $drawText + '.' })

# A terminating error must reach the log before the process dies, or a customer
# failure leaves nothing in the diagnostic bundle to explain it. Re-throw $_
# rather than a bare throw, which would replace the message with "ScriptHalted".
trap {
    Write-SbaLogError -Component 'Runner' -CorrelationId $cid `
        -Message 'Runner terminated with an unhandled error' -ErrorRecord $_
    Write-Host ''
    Write-Host ('The run stopped: {0}' -f $_.Exception.Message) -ForegroundColor Red
    throw $_
}

try {
    # A scheduled run the server missed while it was off starts as soon as
    # Windows is up, and the Veeam services are not ready that early. Measured
    # here: started 3 and 6 minutes after boot, VBR answered 502 or could not
    # describe its labs, and the run verified nothing (runs 119 and 120,
    # 19-20/10/2026); started at 10 minutes, the same six machines passed
    # (run 118). So a scheduled run lets the server be up 15 minutes first.
    $bootWait = 15 - [Math]::Floor([Environment]::TickCount64 / 60000)
    if ($Trigger -eq 'schedule' -and -not $WhatIfPreference -and $bootWait -gt 0) {
        Write-Host ('The server started a few minutes ago; waiting {0} for the Veeam services before the run begins.' -f (Format-SbaCount -N ([int]$bootWait) -One 'minute'))
        Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Waiting after server start before a scheduled run' `
            -Context @{ waitMinutes = [int]$bootWait; uptimeSec = [int]([Environment]::TickCount64 / 1000) }
        Start-Sleep -Seconds ([int]$bootWait * 60)
    }

    # A Verify now still running when the scheduled run is due used to cost the
    # day: the run stopped at "already in progress" and nothing started it
    # again. It waits for it, two hours at most (25/11/2026).
    if ($Trigger -eq 'schedule' -and -not $WhatIfPreference) {
        $until = (Get-Date).AddHours(2); $told = $false
        while ((Get-Date) -lt $until) {
            $busy = @(Invoke-SbaDbQuery -Sql "SELECT * FROM run WHERE status IN ('running', 'planned') AND trigger = 'ondemand' ORDER BY id DESC LIMIT 1;")
            if (-not $busy.Count -or -not (Test-SbaRunHeartbeatFresh -Run $busy[0])) { break }
            if (-not $told) {
                $told = $true
                Write-Host 'A verification started by hand is running; the scheduled run waits for it.'
                Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Scheduled run waits for a verification in progress' -Context @{ runId = [int]$busy[0]['id'] }
            }
            Start-Sleep -Seconds 30
        }
    }

    $params = @{
        Trigger       = $Trigger
        CorrelationId = $cid
        Force         = [bool]$Force
        SkipInventory = [bool]$SkipInventory
    }
    if ($Quota) { $params['Quota']  = $Quota }
    if ($VmId) {
        $ids = @()
        foreach ($part in ($VmId -split '[,;\s]+')) {
            $n = 0
            if ([int]::TryParse($part.Trim(), [ref]$n) -and $n -gt 0) { $ids += $n }
        }
        if ($ids.Count -eq 0) { Write-Error ('No usable machine ids in "{0}".' -f $VmId); exit 2 }
        $params['VmId'] = $ids
        if ($VmLab) { $params['PreferLab'] = ConvertFrom-SbaVmLabList -Text $VmLab }
    }
    if ($LabId) { $params['LabIds'] = $LabId }
    if ($WhatIfPreference) { $params['WhatIf'] = $true }

    $result = Invoke-SbaRunCycle @params

    # Cycle, round, quota and seed are in the structured log; here only what
    # the run is doing, in words.
    # Not for a skipped run: it carries the id of the run that already exists,
    # and "0 machines were picked" above "nothing was verified" said it twice.
    if ($result.Status -ne 'whatif' -and $result.Status -notlike 'skipped-*' -and ($result.Status -eq 'completed' -or $result.RunId)) {
        Write-Host ''
        Write-Host ('{0} {1} for this run{2}.' -f (Format-SbaCount -N ([int]$result.Planned) -One 'machine'),
            $(if ([int]$result.Planned -eq 1) { 'was picked' } else { 'were picked' }),
            $(if ([int]$result.Unplaced -gt 0) { '; {0} could not be placed in a lab' -f (Format-SbaCount -N ([int]$result.Unplaced) -One 'machine') } else { '' }))
    }

    # A -WhatIf run stops one step short of booting anything. It still did
    # the useful half -- reached Veeam and vCenter, refreshed the inventory,
    # drew and placed the machines -- so it prints what it would have done
    # and how it went. The console's own structured version of this was
    # removed with the Reports page.
    if ($result.Status -eq 'whatif') {
        Write-Host ''
        Write-Host ('The next run would verify {0} in {1}:' -f `
            (Format-SbaCount -N ([int]$result.Planned) -One 'machine'),
            (Format-SbaCount -N (@($result.Labs | Where-Object { $_.VmCount -gt 0 })).Count -One 'lab'))
        foreach ($a in @($result.Assignments)) {
            Write-Host ('  {0} in {1}' -f $a.Name, $a.LabName)
        }
        foreach ($b in @($result.Blocked)) {
            Write-Host ('  {0} cannot be verified: {1}' -f $b.Vm.Name, $b.Reason) -ForegroundColor Yellow
        }
        foreach ($w in @($result.Warnings)) { Write-Host ('  Note: {0}' -f $w) -ForegroundColor Yellow }
        Write-Host ''
        Write-Host ('This was a dry run: nothing was booted and no run was recorded.{0}' -f $(if ($SkipInventory) { ' The inventory was left as it was.' }))
    }

    # A skipped run carries the id of the run that ALREADY exists for today, so
    # that the caller can point at it. It must not be reported as this run's
    # outcome: printing its per-VM table made a run that did nothing look like
    # it had verified five machines, and sending its digest mailed the morning's
    # results a second and third time, hours later, as if they were new.
    if ($result.Status -eq 'skipped-in-progress') {
        Write-Host ''
        Write-Host 'Nothing was verified: another run is already in progress.' -ForegroundColor Yellow
        Write-Host '  Follow it in the run dock; this one did not start so the two do not drive the same labs.'
        Write-Host ''
        Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Runner finished' `
            -Context @{ status = $result.Status; runId = $result.RunId; durationSec = [int]$sw.Elapsed.TotalSeconds }
        exit 5
    }

    if ($result.Status -eq 'skipped-maintenance') {
        $mw = $result.MaintenanceWindow
        Write-Host ''
        Write-Host ('Nothing was verified: today is inside a maintenance window ({0} to {1}{2}).' -f `
            (Format-SbaDisplayDay $mw.Start), (Format-SbaDisplayDay $mw.End), $(if ($mw.Reason) { ', ' + $mw.Reason } else { '' })) -ForegroundColor Yellow
        Write-Host ''
        # The people who read the digest hear about it once, at the time the
        # run was due -- the first scheduled night the window holds back.
        if ($Trigger -eq 'schedule' -and -not $NoEmail) {
            try {
                $row = Get-SbaMaintenanceWindowFor -Date (Get-SbaRunDay -Trigger $Trigger)
                if ($row -and (Send-SbaMaintenanceNotice -Window $row -CorrelationId $cid)) { Write-Host '  The report recipients were told by e-mail.' }
            } catch {
                Write-SbaLogError -Component 'Runner' -CorrelationId $cid -Message 'Maintenance window notice could not be sent' -ErrorRecord $_
                Write-Host ('  The e-mail about it could not be sent: {0}' -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
        Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Runner finished' `
            -Context @{ status = $result.Status; durationSec = [int]$sw.Elapsed.TotalSeconds }
        exit 6
    }

    if ($result.Status -eq 'skipped-already-ran') {
        $prev = Get-SbaRun -RunId $result.RunId
        $runDay = Get-SbaRunDay -Trigger $Trigger
        Write-Host ''
        if ($runDay -lt (Get-Date).Date) {
            Write-Host ('Nothing was verified: the run due on {0} had already finished.' -f $runDay.ToString('dd/MM/yyyy')) -ForegroundColor Yellow
        } else {
            Write-Host 'Nothing was verified: today''s run has already finished.' -ForegroundColor Yellow
        }
        if ($prev) {
            $prevAt = ''
            try { $prevAt = ' at ' + ([datetime]$prev['started_utc']).ToLocalTime().ToString('HH:mm') } catch {}
            Write-Host ('  It ran{0}: {1} passed, {2} failed, {3} skipped.' -f $prevAt, $prev['passed'], $prev['failed'], $prev['skipped'])
        }
        Write-Host '  To verify more machines today, pick them on the Virtual Machines page and choose Verify now.'
        Write-Host ''
        Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Runner finished' `
            -Context @{ status = $result.Status; runId = $result.RunId; durationSec = [int]$sw.Elapsed.TotalSeconds }
        exit 4
    }

    if ($result.RunId) {
        $words = @{ Success = 'Passed'; Warning = 'Passed with warnings'; Failed = 'Failed'; Skipped = 'Skipped'; NotVerified = 'Not verified'; NotRunning = 'Did not start' }
        Write-Host ''
        Write-Host 'Results:'
        foreach ($rv in (Get-SbaRunVms -RunId $result.RunId)) {
            $res = [string]$rv['result']
            $txt = $(if ($res -and $words.ContainsKey($res)) { $words[$res] } elseif ($res) { $res } else { 'Not finished' })
            $why = [string](Get-SbaOrElse $rv['error_message'] '')
            Write-Host ('  {0}: {1}{2}' -f $rv['vm_name'], $txt, $(if ($why) { ' - ' + $why } else { '' }))
        }

        $run = Get-SbaRun -RunId $result.RunId
        $parts = @(('{0} passed' -f $run['passed']))
        if ([int]$run['warned'] -gt 0)  { $parts += ('{0} with warnings' -f $run['warned']) }
        $parts += ('{0} failed' -f $run['failed'])
        # The run's skipped count includes the not-verified machines; said
        # apart, each machine is counted once.
        $nv = [int](Get-SbaOrElse $run['not_verified'] 0)
        $sk = [Math]::Max(0, [int]$run['skipped'] - $nv)
        if ($sk -gt 0) { $parts += ('{0} skipped' -f $sk) }
        if ($nv -gt 0) { $parts += ('{0} not verified' -f $nv) }
        Write-Host ''
        Write-Host (($parts -join ', ') + '.')

        if (-not $NoEmail -and -not $WhatIfPreference) {
            try {
                if (Get-Command Send-SbaDigest -ErrorAction SilentlyContinue) {
                    [void](Send-SbaDigest -RunId $result.RunId -CorrelationId $cid)
                }
            } catch {
                # A failed e-mail must never fail the run: the verification
                # results are already safely recorded.
                Write-SbaLogError -Component 'Runner' -CorrelationId $cid `
                    -Message 'Digest e-mail could not be sent' -ErrorRecord $_
                Write-Host ('The results e-mail could not be sent: {0}' -f $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    } elseif ($result.Status -ne 'whatif') {
        # A dry run already printed its own, fuller summary above; repeating
        # the per-lab counts under it just made the output look like two
        # different answers to the same question.
        foreach ($a in @($result.Labs)) {
            Write-Host ('  {0}: {1}, one at a time, about {2} min' -f $a.LabName, (Format-SbaCount -N ([int]$a.VmCount) -One 'machine'), $a.EstimatedMinutes)
        }
    }

    $sw.Stop()

    # Retention, once a day, here. Invoke-SbaCleanup had exactly one caller --
    # the Maintenance page's button, whose dryRun default is $true -- so on an
    # unattended install NOTHING was ever deleted: not the 30-day log
    # archives, not the 14-day run logs, not run history beyond 500 rows. The
    # limits read like policy and were only ever a preview. Measured on the
    # development server on 2026-09-24: sixty run logs still present from
    # 2026-09-09, eleven days past their own retention.
    #
    # After the run rather than before it, because this is the one moment the
    # night's work is safely recorded and nothing is waiting on the process.
    # Never on -WhatIf: a dry run must not delete anything. Failure is logged
    # and swallowed -- housekeeping must never turn a successful night into a
    # failed exit code.
    if (-not $WhatIfPreference) {
        try {
            $swept = Invoke-SbaCleanup -CorrelationId $cid
            if ($swept.Deleted.Count -gt 0 -or $swept.RunsTrimmed -gt 0) {
                Write-Host ''
                Write-Host ('Clean-up: removed {0} ({1} MB){2}.' -f `
                    (Format-SbaCount -N $swept.Deleted.Count -One 'old log file'),
                    [Math]::Round($swept.FreedBytes / 1MB, 1),
                    $(if ($swept.RunsTrimmed -gt 0) { ' and ' + (Format-SbaCount -N ([int]$swept.RunsTrimmed) -One 'run') + ' older than two years' } else { '' }))
            }
        } catch {
            Write-SbaLogWarn -Component 'Runner' -CorrelationId $cid `
                -Message 'Retention sweep failed; the run itself is unaffected' -ErrorRecord $_
        }
    }

    Write-SbaLogInfo -Component 'Runner' -CorrelationId $cid -Message 'Runner finished' `
        -Context @{ status = $result.Status; runId = $result.RunId; durationSec = [int]$sw.Elapsed.TotalSeconds }

    Write-Host ''
    Write-Host ('Finished at {0}, after {1}.' -f (Get-Date).ToString('HH:mm'), (Format-SbaDuration -Seconds $sw.Elapsed.TotalSeconds))

    # Exit code carries the outcome so the Scheduled Task history is meaningful
    # without opening the UI: 0 clean, 1 something failed, 3 aborted, 4 nothing
    # to do because the day already had a finished run, 5 another run was
    # already in progress (both handled above), 7 a scheduled run that drew
    # machines and verified none of them.
    switch ($result.Status) {
        'aborted'   { exit 3 }
        default {
            if ($result.RunId) {
                $run = Get-SbaRun -RunId $result.RunId
                if ([int](Get-SbaOrElse $run['failed'] 0) -gt 0) { exit 1 }
                if ($Trigger -eq 'schedule' -and [int](Get-SbaOrElse $run['selected'] 0) -gt 0 -and ([int](Get-SbaOrElse $run['passed'] 0) + [int](Get-SbaOrElse $run['warned'] 0)) -eq 0) { exit 7 }
            }
            exit 0
        }
    }
} finally {
    try { Disconnect-SbaVcRest -CorrelationId $cid } catch {}
    try { Disconnect-SbaVbrRest } catch {}
}
