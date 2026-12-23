#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Orchestrator -----------------------------------------------------
#
# The nightly run, as a state machine over the run / run_vm tables.
#
#   1  open a run row (status=running) with a correlation id and a stored seed
#   2  refresh inventory (VBR REST + vCenter REST) and labs (Veeam PS)
#   3  draw tonight's VMs from the pool, place them into labs
#   4  per lab: queue the machines, one application group and one session each
#   5  poll those sessions, streaming per-VM results into run_vm as they land
#   6  pull the step log, summarise, close the run
#
# Everything the UI shows during a run comes from the database, not from this
# process: the run happens in a child process (Invoke-SbaRun.ps1) and the web
# server only reads. That is why run_vm rows are written at planning time with
# state=Planned and then updated in place -- the dashboard can show what is
# queued before anything boots.
#
# Failure policy, at two levels. A lab that fails must not take the run down:
# each lab is independent and its errors are recorded against its own VMs. A
# MACHINE that fails must not take its lab down either, which is why each one
# is verified in a session of its own -- see section 4. VMs that never ran are
# marked Skipped so they return to the pool for the next run rather than being
# counted as verified.

# Veeam closes a failed SureBackup session with a generic record as well as
# the specific one, and for a single-machine application group that generic
# record is always "Application group failed to start". It is true of every
# failure whatever caused it, so it explains nothing -- and it names an
# internal construct this console deliberately never shows the operator. It
# is dropped from both the step log and the failure message; matched here
# once so the two cannot drift apart.
$script:SbaGenericFailureRecord = '^\s*(?:Error\s*:\s*)?Application group failed to start\.?\s*$'

# A failure of the LAB rather than of the machine in it (07/11/2026): the
# routing engine or proxy appliance not coming up, the isolated networks not
# being created, the backup's vPower NFS datastore not reaching the lab's
# host. Seen on VBR-01 and in customer bundles. The machine never booted, so
# it is Not verified; two in a row and the lab is not used for the rest of
# the run (see Move-SbaQueueAfterLabFault).
$script:SbaLabFaultPattern = '^(Starting virtual lab|Network Mapping|Configuring (the )?(virtual lab|isolated network))|proxy appliance|routing engine|DVPort|port persistence|backup datastore to the ESXi host|Virtual lab is in use'

# What a rewrite's failure says about the lab. Fatal: Veeam does not find the
# lab on its host, or the host takes no orders; nothing else will work there
# this run. The machine's own: a name Veeam refuses.
$script:SbaLabLostPattern     = 'No configuration provided|current state of the host|maintenance mode|Failed to find virtual lab'
$script:SbaLabNotLabPattern   = 'Network name cannot'
$script:SbaLabHostOnlyPattern = 'is not on the lab''s host'
# Set by whatever just refused a machine: '' (the machine's own matter),
# 'move' (another lab may do), 'lab' (the lab failed) or 'fatal'.
$script:SbaLastLabFault = ''

$script:SbaBeatRun = 0
$script:SbaBeatAt  = [datetime]::MinValue

function Set-SbaRunBeat {
    <#
    .SYNOPSIS
        The run this process drives (0 = none), for Update-SbaRunHeartbeat.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)
    $script:SbaBeatRun = $RunId
    $script:SbaBeatAt  = [datetime]::MinValue
}

function Update-SbaRunHeartbeat {
    <#
    .SYNOPSIS
        Writes a sign of life for a run still marked running. Without -RunId,
        for the run this process drives, at most every 20 seconds.
    .DESCRIPTION
        Until 25/11/2026 only the poll loop wrote one. Rewriting four labs one
        after another took sixteen minutes at a customer before the first
        poll, and the console, with its limit at fifteen, closed the live run
        as dead: results came in, under the words of a run that had stopped.
        Now every step of a machine and every Veeam call is one.
    #>
    [CmdletBinding()]
    param([int]$RunId)
    if (-not $RunId) {
        if (-not $script:SbaBeatRun) { return }
        if (([datetime]::UtcNow - $script:SbaBeatAt).TotalSeconds -lt 20) { return }
        $RunId = $script:SbaBeatRun
        $script:SbaBeatAt = [datetime]::UtcNow
    }
    [void](Invoke-SbaDbNonQuery -Sql "UPDATE run SET heartbeat_utc = @h WHERE id = @r AND status = 'running';" `
                -Params @{ h = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); r = $RunId })
}

function Test-SbaRunHeartbeatFresh {
    <#
    .SYNOPSIS
        Is a process still driving this run row?
    .DESCRIPTION
        A beat younger than fifteen minutes means the orchestrator behind the
        row is alive. Shared by New-SbaRun and Get-SbaRunPreflight so the two
        can never disagree about what "live" means.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param($Run)

    $beat = [string](Get-SbaOrElse $Run['heartbeat_utc'] (Get-SbaOrElse $Run['started_utc'] ''))
    if (-not $beat) { return $false }
    $t = [datetime]::MinValue
    if (-not [datetime]::TryParse($beat, [ref]$t)) { return $false }
    return ($t.ToUniversalTime() -gt [datetime]::UtcNow.AddMinutes(-15))
}

function Get-SbaRunDay {
    <#
    .SYNOPSIS
        The day a run counts for: today, or yesterday for a late scheduled run.
    .DESCRIPTION
        The scheduled task has StartWhenAvailable, so a server that is off at
        22:00 runs the missed start when it comes back up the next morning.
        That run is the previous evening's, and dating it by the calendar gave
        it the evening still ahead: on 20/10/2026 the 08:51 catch-up took the
        day and the 22:00 run that evening stopped at "a run for today already
        finished" (task result 4). The same thing was seen on 13/09/2026.

        A scheduled run that starts well before the task's time of day is
        therefore dated the day before. Five minutes of slack so a start a
        moment early is not pushed back a day. Manual and on-demand runs are
        always today's.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([string]$Trigger = 'manual', [datetime]$Now = (Get-Date))

    if ($Trigger -ne 'schedule') { return $Now.Date }
    $at = $null
    try { $at = [string](Get-SbaScheduledTask).TimeOfDay } catch {}
    if (-not $at) { try { $at = [string](Import-SbaConfig).run.time } catch {} }
    $slot = [timespan]::Zero
    if (-not $at -or -not [timespan]::TryParse($at, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$slot)) { return $Now.Date }
    if ($Now.TimeOfDay -lt $slot.Subtract([timespan]::FromMinutes(5))) { return $Now.Date.AddDays(-1) }
    return $Now.Date
}

function Get-SbaDayRun {
    <#
    .SYNOPSIS
        The run row that stands for a day, or $null.
    .DESCRIPTION
        A run in progress, whatever started it: two must not drive the labs at
        once. Else the day's newest run that drew from the rotation, scheduled
        or started by hand. A finished "Verify now" does not count: it answers
        a question about the machines it was asked for and draws no quota.
        Until 25/11/2026 it did, so one machine verified by hand in the
        morning cost that night's whole scheduled run, which stopped at "a run
        for that day had already finished".
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Date)
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT r.*, c.label AS cycle_label
FROM   run r JOIN cycle c ON c.id = r.cycle_id
WHERE  r.run_date = @d
ORDER  BY r.id DESC;
'@ -Params @{ d = $Date })
    foreach ($r in $rows) { if ([string]$r['status'] -in @('running', 'planned') -and (Test-SbaRunHeartbeatFresh -Run $r)) { return $r } }
    foreach ($r in $rows) { if ([string]$r['trigger'] -ne 'ondemand') { return $r } }
    return $null
}

function New-SbaRun {
    <#
    .SYNOPSIS
        Creates the run row for today, or returns the existing one.
    #>
    [CmdletBinding()]
    param(
        [string]$Trigger = 'manual',
        [string]$CorrelationId,
        [int]$Seed,
        [switch]$Force
    )
    $cycle   = Get-SbaCurrentCycle
    $runDate = (Get-SbaRunDay -Trigger $Trigger).ToString('yyyy-MM-dd')

    $existing = @(Get-SbaDayRun -Date $runDate | Where-Object { $_ })

    # Checked BEFORE -Force is consulted, deliberately. Forcing past a run that
    # has FINISHED is a coverage decision the operator is entitled to make;
    # forcing past one that is still going just puts two orchestrators on the
    # same run row and the same labs, which no operator ever wants.
    #
    # Reusing a live run is what this used to do unconditionally: the Scheduled
    # Task firing at 23:00 while a manual run was still in flight was enough for
    # both processes to draw selections, build lab jobs and write results into
    # the same rows.
    #
    # A stale heartbeat means the process is gone. Repair-SbaStaleRuns runs
    # before this and will have closed it, so anything still here with a stale
    # beat is safe to take over.
    if ($existing.Count) {
        $e  = $existing[0]
        $st = [string]$e['status']
        if ($st -in @('running','planned')) {
            if (Test-SbaRunHeartbeatFresh -Run $e) {
                return [pscustomobject]@{ Id = [int]$e['id']; Existing = $true; Status = $st; Reused = $false; Live = $true }
            }
            if (-not $Force) {
                return [pscustomobject]@{ Id = [int]$e['id']; Existing = $true; Status = $st; Reused = $true; Live = $false }
            }
        } elseif ($st -eq 'completed' -and -not $Force) {
            # A completed run for today already exists. Re-running the same
            # day would draw a second quota against the same day's coverage,
            # so it takes an explicit -Force.
            return [pscustomobject]@{ Id = [int]$e['id']; Existing = $true; Status = $st; Reused = $false; Live = $false }
        } elseif ($st -ne 'completed') {
            # Anything else -- 'aborted' from the deadline, or from
            # Repair-SbaStaleRuns after the process died -- is a day whose
            # work was cut short, not a day that is done. Blocking on it
            # meant one aborted run silently cost the whole day: the
            # scheduled task fired, found the abandoned row, reported "a run
            # for today already finished" and verified nothing (seen here on
            # 2026-09-11, task result 4). A later trigger is allowed to carry
            # the day on. It cannot double-count: the machines the aborted
            # run did verify are already out of the pool.
            Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Continuing a day whose earlier run did not finish' `
                -Context @{ previousRunId = [int]$e['id']; previousStatus = $st }
        }
    }

    if (-not $CorrelationId) { $CorrelationId = New-SbaCorrelationId }
    if (-not $Seed) { $Seed = Get-Random -Minimum 1 -Maximum 2147483646 }

    # heartbeat_utc is seeded at creation so the reconciler has something to
    # judge a run by even if it dies during the long lab-preparation phase,
    # before the poll loop writes its first beat.
    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO run (cycle_id, run_date, round, status, trigger, correlation_id, seed, started_utc, heartbeat_utc)
VALUES (@c, @d, @rd, 'running', @t, @cid, @seed, @now, @now);
'@ -Params @{
        c = $cycle.Id; d = $runDate; rd = $cycle.Round; t = $Trigger
        cid = $CorrelationId; seed = $Seed
        now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    })
    $id = [int](Invoke-SbaDbScalar -Sql 'SELECT last_insert_rowid();')
    return [pscustomobject]@{ Id = $id; Existing = $false; Status = 'running'; Reused = $false; Live = $false }
}

function Save-SbaRunPlan {
    <#
    .SYNOPSIS
        Writes the planned assignments as run_vm rows before anything boots.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assignments,
        [AllowEmptyCollection()][object[]]$Unplaced = @()
    )
    $sets = New-Object System.Collections.Generic.List[hashtable]
    foreach ($a in $Assignments) {
        # Record the restore point we expect to be used. The Veeam task session
        # reports a RestorePointId but no timestamp, so without this the
        # history could show which point was verified but never when it was
        # taken -- and "verified against a three-week-old restore point" is a
        # materially different answer from "verified against last night's".
        # SureBackup uses the newest point, which is what inventory recorded.
        $rpUtc = Invoke-SbaDbScalar -Sql 'SELECT latest_rp_utc FROM vm WHERE id = @v;' -Params @{ v = $a.VmId }
        [void]$sets.Add(@{
            run_id = $RunId; vm_id = $a.VmId; lab_id = $a.LabId
            reason = $a.PlacementReason; rank = $a.SeedRank
            state = 'Planned'; result = $null; rp_utc = $rpUtc
            # The job as it stands today. A machine can be moved between
            # backup jobs, and then the history has to say which job the
            # point it proved actually came from.
            job = [string](Get-SbaOrElse $a.BackupJobName '')
            repo = $(if ($a.PSObject.Properties['RepositoryName']) { [string](Get-SbaOrElse $a.RepositoryName '') } else { '' })
            # Recorded at planning time because that is when the decision was
            # made, and because the result grader needs it later: a ping
            # failure means something different when the lab is in another
            # vCenter than the machine.
            xvc = [int][bool](Get-SbaOrElse $a.CrossVCenter $false)
        })
    }
    foreach ($u in $Unplaced) {
        # run_vm.vm_id is a foreign key: an id with no vm row fails the whole
        # batch, so one machine that has left the inventory would cost the
        # entire run. Checked here because this is the last gate before the
        # write, whoever the caller is.
        $known = [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE id = @v;' -Params @{ v = [int]$u.Vm.VmId })
        if ($known -lt 1) {
            Write-SbaLogWarn -Component 'Orchestrator' -Message 'Skipping a machine that is no longer in the inventory' `
                -Context @{ vmId = [int]$u.Vm.VmId; reason = [string]$u.Reason }
            continue
        }
        [void]$sets.Add(@{
            run_id = $RunId; vm_id = $u.Vm.VmId; lab_id = $null
            reason = $u.Reason; rank = $u.Vm.SeedRank; rp_utc = $null
            job = [string](Get-SbaOrElse $u.Vm.BackupJobName '')
            repo = $(if ($u.Vm.PSObject.Properties['RepositoryName']) { [string](Get-SbaOrElse $u.Vm.RepositoryName '') } else { '' })
            # Skipped, never 'Failed': the VM was not tested, so it must stay
            # in the pool. Recording it as a failure would both lie about the
            # backup and remove it from the sweep. NotVerified when placement
            # says so -- a machine whose dependency cannot be booted -- which
            # keeps it in the pool just the same and shows the blocker.
            state = 'Skipped'
            result = $(if ($u.PSObject.Properties['Result'] -and $u.Result) { [string]$u.Result } else { 'Skipped' })
            xvc = 0
        })
    }
    if ($sets.Count -eq 0) { return 0 }
    $written = Invoke-SbaDbBatch -Sql @'
INSERT INTO run_vm (run_id, vm_id, lab_id, placement_reason, seed_rank, state, result, restore_point_utc, backup_job_name, repository_name, cross_vcenter)
VALUES (@run_id, @vm_id, @lab_id, @reason, @rank, @state, @result, @rp_utc, @job, NULLIF(@repo, ''), @xvc);
'@ -ParamSets $sets.ToArray()

    # run.selected is decided HERE, not at the end. It is not an outcome
    # counter like passed/failed -- it is how many machines the run drew --
    # and leaving it at zero until Complete-SbaRun made every live view lie:
    # the History row showed SEL 0, the run detail showed 0 of everything,
    # and the corner dock's minimised pill read "starting" for the whole run.
    # That was survivable when a run took four minutes. A lab now verifies
    # its machines one at a time, so a run legitimately lasts half an hour
    # and an operator watching it sees those zeros the entire time.
    # Complete-SbaRun recomputes the same number from the rows, so the two
    # cannot drift.
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE run SET selected = @n WHERE id = @r;' `
                -Params @{ n = $sets.Count; r = $RunId })
    Set-SbaRunVmFrequency -RunId $RunId
    return $written
}

function Set-SbaRunVmFrequency {
    <#
    .SYNOPSIS
        Stamps each planned machine of a run with how often it was verified
        when the run drew it (23/11/2026).
    .DESCRIPTION
        History and the reports tell a More often verification apart by what
        was true that night, not by the machine's frequency today: the
        frequency, the part of the cycle the run fell in, how many parts the
        cycle had, and whether that part already had a verification (the
        pool's own rule: a Success, Warning or Failed in the part). Only rows
        not stamped yet. Never fails a run: a miss leaves the rows unmarked.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)
    try {
        $r = @(Invoke-SbaDbQuery -Sql 'SELECT r.cycle_id, r.round, r.run_date, c.period_start, c.period_end, c.often_times FROM run r JOIN cycle c ON c.id = r.cycle_id WHERE r.id = @r;' -Params @{ r = $RunId })
        if (-not $r.Count) { return }
        $date = ([datetime]$r[0]['run_date']).Date
        # From the run's own cycle row: nothing here may open or move a cycle.
        $cy = [pscustomobject]@{ Id = [int]$r[0]['cycle_id']; Start = ([datetime]$r[0]['period_start']).Date; End = ([datetime]$r[0]['period_end']).Date
                                 Round = [int]$r[0]['round']; OftenTimes = $(if ($r[0]['often_times'] -is [DBNull]) { 0 } else { [int]$r[0]['often_times'] }) }
        $ctx = Get-SbaFrequencyContext -Cycle $cy -Date $date -Round ([int]$r[0]['round'])
        $hasParts = [bool]$ctx.HasHalves
        $f = 'yyyy-MM-dd'
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm
SET    test_frequency = (SELECT CASE WHEN v.test_frequency = 'often' THEN 'often' ELSE 'normal' END FROM vm v WHERE v.id = run_vm.vm_id),
       freq_part  = CASE WHEN @hp = 1 AND (SELECT v.test_frequency FROM vm v WHERE v.id = run_vm.vm_id) = 'often' THEN @part ELSE 0 END,
       freq_parts = CASE WHEN @hp = 1 AND (SELECT v.test_frequency FROM vm v WHERE v.id = run_vm.vm_id) = 'often' THEN @parts ELSE 0 END,
       freq_extra = CASE WHEN @hp = 1 AND (SELECT v.test_frequency FROM vm v WHERE v.id = run_vm.vm_id) = 'often' AND EXISTS (
                        SELECT 1 FROM run_vm o JOIN run x ON x.id = o.run_id
                        WHERE  o.vm_id = run_vm.vm_id AND x.id < @r AND x.cycle_id = @c AND x.round = @rd
                          AND  o.result IN ('Success','Warning','Failed') AND x.run_date BETWEEN @hs AND @he) THEN 1 ELSE 0 END
WHERE  run_id = @r AND test_frequency IS NULL;
'@ -Params @{ r = $RunId; hp = [int]$hasParts; part = [int]$ctx.Half; parts = [int]$ctx.Parts
              c = [int]$ctx.CycleId; rd = [int]$ctx.Round; hs = $ctx.HalfStart.ToString($f); he = $ctx.HalfEnd.ToString($f) })
    } catch {
        Write-SbaLogWarn -Component 'Orchestrator' -Message 'Could not record how often the run''s machines are verified' `
            -Context @{ runId = $RunId; error = $_.Exception.Message }
    }
}

function Get-SbaScreenDir {
    # Where the pictures of the lab copies are kept (24/11/2026).
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return (Join-Path (Get-SbaDataDir) 'screens')
}

function Get-SbaScreenFacts {
    <#
    .SYNOPSIS
        What a verification's picture is of: the machine, the restore point it
        was started from, its repository and job, the lab, and when it was
        taken (24/11/2026). As recorded for that verification.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunVmId)
    $r = @(Invoke-SbaDbQuery -Sql @'
SELECT rv.screen_file, rv.screen_utc, rv.restore_point_utc, rv.repository_name, rv.backup_job_name, v.name AS vm_name, l.name AS lab_name
FROM run_vm rv JOIN vm v ON v.id = rv.vm_id LEFT JOIN lab l ON l.id = rv.lab_id WHERE rv.id = @id;
'@ -Params @{ id = $RunVmId })
    if (-not $r.Count) { return $null }
    $t = { param($k) $x = $r[0][$k]; if ($null -eq $x -or $x -is [DBNull]) { '' } else { [string]$x } }
    $d = { param($k) $x = & $t $k; if (-not $x) { return '' }; try { ([datetime]::Parse($x, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToLocalTime().ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) } catch { '' } }
    return [pscustomobject]@{ File = (& $t 'screen_file'); Machine = (& $t 'vm_name'); Taken = (& $d 'screen_utc'); RestorePoint = (& $d 'restore_point_utc')
                              Repository = (& $t 'repository_name'); Job = (& $t 'backup_job_name'); Lab = (& $t 'lab_name') }
}

function Get-SbaScreenLabelled {
    <#
    .SYNOPSIS
        The picture with a band under it that says what it is of, as JPEG
        bytes; $null when there is no picture.
    .DESCRIPTION
        The kept file is never changed: the band is drawn under the picture
        each time, so it hides nothing of the screen, an older picture has it
        too, and the verdict (not known yet when it was taken) is not in it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunVmId)
    $f = Get-SbaScreenFacts -RunVmId $RunVmId
    if (-not $f -or -not (Test-SbaScreenFileName -Name $f.File)) { return $null }
    $path = Join-Path (Get-SbaScreenDir) $f.File
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    Add-Type -AssemblyName System.Drawing
    $junk = New-Object System.Collections.Generic.List[IDisposable]
    $keep = { param($o) $junk.Add($o); $o }
    try {
        $img = & $keep ([System.Drawing.Image]::FromFile($path))
        $W = [Math]::Max(800, $img.Width); $pad = 16
        $px = [System.Drawing.GraphicsUnit]::Pixel
        $fName = & $keep (New-Object System.Drawing.Font('Segoe UI', 17, [System.Drawing.FontStyle]::Bold, $px))
        $fKey = & $keep (New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold, $px))
        $fVal = & $keep (New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Regular, $px))
        $cells = @(@(@('RESTORE POINT', $f.RestorePoint), @('REPOSITORY', $f.Repository), @('BACKUP JOB', $f.Job), @('LAB', $f.Lab)) | Where-Object { $_[1] })
        # The date keeps its own width; the rest share what is left, two lines at most.
        $first = $(if ($f.RestorePoint) { 138 } else { 0 })
        $n = $cells.Count - $(if ($first) { 1 } else { 0 })
        $cw = $(if ($n) { [int](($W - 2 * $pad - $first) / $n) } else { 0 })
        $sf = & $keep (New-Object System.Drawing.StringFormat)
        $sf.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        $sf.FormatFlags = [System.Drawing.StringFormatFlags]::LineLimit
        $probe = & $keep (New-Object System.Drawing.Bitmap(1, 1)); $pg = & $keep ([System.Drawing.Graphics]::FromImage($probe))
        $lines = 1
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $cwi = $(if ($first -and $i -eq 0) { $first } else { $cw })
            if ($pg.MeasureString($cells[$i][1], $fVal).Width -gt ($cwi - 10)) { $lines = 2 }
        }
        $band = 62 + 18 * $lines + 10
        $bmp = & $keep (New-Object System.Drawing.Bitmap($W, ($img.Height + $band)))
        $g = & $keep ([System.Drawing.Graphics]::FromImage($bmp))
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $g.Clear([System.Drawing.Color]::Black)
        $g.DrawImage($img, [int](($W - $img.Width) / 2), 0, $img.Width, $img.Height)
        $y = $img.Height
        $brush = { param($hex) & $keep (New-Object System.Drawing.SolidBrush([System.Drawing.ColorTranslator]::FromHtml($hex))) }
        $g.FillRectangle((& $brush '#15171A'), 0, $y, $W, $band)
        $g.FillRectangle((& $brush '#067190'), 0, $y, $W, 3)
        $taken = $(if ($f.Taken) { 'Taken in the lab ' + $f.Taken } else { '' })
        $tw = $(if ($taken) { [int]$g.MeasureString($taken, $fVal).Width + 4 } else { 0 })
        $g.DrawString($f.Machine, $fName, (& $brush '#FFFFFF'), (New-Object System.Drawing.RectangleF(($pad - 3), ($y + 12), ($W - 2 * $pad - $tw - 12), 26)), $sf)
        if ($taken) { $g.DrawString($taken, $fVal, (& $brush '#B3B6BD'), [single]($W - $pad - $tw), [single]($y + 15)) }
        $x = $pad - 3
        for ($i = 0; $i -lt $cells.Count; $i++) {
            $cwi = $(if ($first -and $i -eq 0) { $first } else { $cw })
            $g.DrawString($cells[$i][0], $fKey, (& $brush '#8E929B'), [single]$x, [single]($y + 44))
            $g.DrawString($cells[$i][1], $fVal, (& $brush '#F2F3F5'), (New-Object System.Drawing.RectangleF($x, ($y + 58), ($cwi - 8), (18 * $lines + 3))), $sf)
            $x += $cwi
        }
        $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
        $ep = & $keep (New-Object System.Drawing.Imaging.EncoderParameters(1))
        $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]90)
        $ms = & $keep (New-Object System.IO.MemoryStream)
        $bmp.Save($ms, $codec, $ep)
        return , $ms.ToArray()
    } finally { for ($i = $junk.Count - 1; $i -ge 0; $i--) { try { $junk[$i].Dispose() } catch {} } }
}

function Test-SbaBootOnlyRow {
    <#
    .SYNOPSIS
        True for a passed verification (a run_vm row) with every test off: all
        it showed is that the machine starts.
    .DESCRIPTION
        It counts as verified, under its own name, "Booted only" (decided
        24/11/2026; dc1 read "Success" beside six times "Disabled").
    #>
    [OutputType([bool])]
    param($Row)
    $v = { param($k) try { $x = $Row[$k]; if ($x -is [DBNull]) { '' } else { [string]$x } } catch { '' } }
    if ((& $v 'result') -notin @('Success', 'Warning')) { return $false }
    if ((& $v 'heartbeat') -ne 'Disabled' -or (& $v 'ping') -ne 'Disabled') { return $false }
    foreach ($k in 'test_script', 'validation', 'virus_scan', 'yara_scan') { if ((& $v $k) -notin @('', 'Disabled')) { return $false } }
    return $true
}

function Invoke-SbaRunBootEvidence {
    <#
    .SYNOPSIS
        For a machine whose heartbeat and ping are off: whether VMware Tools
        answers in its copy, read from vCenter once (24/11/2026).
    .DESCRIPTION
        Veeam waits for VMware Tools to report a stable address whatever tests
        are on, but skips that wait for a restore point without Tools (KB2048)
        and then reports Success about a machine nobody saw start. One read
        when Veeam calls it started, and one more if Tools does not answer;
        nothing while it boots, and nothing for a machine with a test on.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Queue, $Task, [AllowEmptyCollection()][object[]]$Records = @(), [string]$CorrelationId)
    $Queue.BootFast = $false
    if (-not $Queue.Current -or $Queue.BootSeen -or -not $Task) { return }
    if ([string]$Task.Heartbeat -ne 'Disabled' -or [string]$Task.Ping -ne 'Disabled') { return }
    $name = $(if ($Queue.CurrentVeeamName) { [string]$Queue.CurrentVeeamName } else { [string]$Queue.Current.Name })
    $rec = { param($p) @($Records | Where-Object { $_ -and [string]$_.Title -match ('^' + [regex]::Escape($name) + ' - ' + $p) }) | Select-Object -Last 1 }
    $on = & $rec 'Powering on'
    if (-not $on -or (& $rec 'Powering off')) { return }
    # Polled more often (Veeam, not vCenter) while it starts: the window after
    # it can be ten seconds.
    $Queue.BootFast = $true
    if (@('Succeeded', 'Warning') -notcontains [string]$on.Outcome) { return }
    if ([int]$Queue.BootNo -ge 2) { $Queue.BootFast = $false; return }
    if ($Queue.BootReadAt -and ((Get-Date) - $Queue.BootReadAt).TotalSeconds -lt 8) { return }
    $vc = [string]$(if ($Queue.LabVCenter) { $Queue.LabVCenter } else { $Queue.Current.VCenter })
    if (-not $vc -or -not $Queue.HostMoRef -or [int]$Queue.BootTries -ge 3) { $Queue.BootFast = $false; return }
    $Queue.BootReadAt = Get-Date
    try {
        if (-not $Queue.ShotCopy) {
            $Queue.ShotCopy = [string](Find-SbaVcLabCopy -VcHost $vc -HostMoRef ([string]$Queue.HostMoRef) -Name $name -ExcludeMoRef ([string]$Queue.Current.MoRef) -PoolMoRef ([string]$Queue.PoolMoRef) -CorrelationId $CorrelationId)
            if (-not $Queue.ShotCopy) { $Queue.BootTries = [int]$Queue.BootTries + 1; return }
        }
        $st = Get-SbaVcGuestState -VcHost $vc -MoRef ([string]$Queue.ShotCopy) -CorrelationId $CorrelationId -Light
        if ($st.Tools -eq 'running') {
            $Queue.BootSeen = $true; $Queue.BootFast = $false
            if ($Queue.StepLog) {
                Add-SbaStep -Log $Queue.StepLog -Phase 'test' -Title 'It starts: VMware Tools answers in the copy' `
                    -Detail ('Every test is off, so this is all the run shows.{0}' -f $(if ($st.Ips.Count) { ' Address: ' + ($st.Ips -join ', ') + '.' } else { '' }))
            }
        } else {
            # Veeam calls it started, and Tools does not answer.
            $Queue.BootNo = [int]$Queue.BootNo + 1
        }
    } catch { $Queue.BootTries = [int]$Queue.BootTries + 1 }
}

function Complete-SbaBootOnly {
    <#
    .SYNOPSIS
        The verdict on a finished machine with every test off: left as passed
        when something showed that it started, otherwise Not verified.
    .DESCRIPTION
        Something is VMware Tools seen running (Invoke-SbaRunBootEvidence);
        or, when vCenter was never read after the start, a power-on step that
        ended well before the boot limit, since without Tools Veeam waits the
        whole limit. Returns $true when the machine was not verified.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][int]$RunId, [AllowEmptyCollection()][object[]]$Records = @(), [string]$CorrelationId)
    try {
        $row = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM run_vm WHERE run_id = @r AND vm_id = @v;' -Params @{ r = $RunId; v = [int]$Queue.Current.VmId })
        if (-not $row.Count -or -not (Test-SbaBootOnlyRow -Row $row[0])) { return $false }
        if ($Queue.BootSeen) { return $false }
        if (-not [int]$Queue.BootNo) {
            $name = $(if ($Queue.CurrentVeeamName) { [string]$Queue.CurrentVeeamName } else { [string]$Queue.Current.Name })
            $on = @($Records | Where-Object { $_ -and [string]$_.Title -match ('^' + [regex]::Escape($name) + ' - Powering on') }) | Select-Object -Last 1
            if ($on -and $on.StartTime -and $on.EndTime -and (([datetime]$on.EndTime) - ([datetime]$on.StartTime)).TotalSeconds -lt ([Math]::Max(60, [int]$Queue.BootLimit) - 30)) { return $false }
        }
        $why = 'Cannot be verified: every test of this machine is off and VMware Tools did not answer in its copy, so nothing shows that it started. Turn a test on (a ping needs no VMware Tools), or set the machine to Don''t verify. It is tried again in the next round.'
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m WHERE run_id = @r AND vm_id = @v;" -Params @{ m = $why; r = $RunId; v = [int]$Queue.Current.VmId })
        if ($Queue.StepLog) { Add-SbaStep -Log $Queue.StepLog -Phase 'test' -Title 'Nothing shows that it started' -Detail $why -Status 'Warning' }
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Every test is off and VMware Tools did not answer: not verified' -Context @{ lab = $Queue.LabName; vm = [string]$Queue.Current.Name }
        return $true
    } catch {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Could not check what a machine with every test off has shown' -Context @{ error = $_.Exception.Message }
        return $false
    }
}

function Test-SbaScreenFileName {
    <#
    .SYNOPSIS
        True for the name of a picture this tool takes: <run_vm id>-<kind>.jpg.
        The console and the report hand out nothing else. One list for both:
        'ready' was added to the pictures and not to the two copies there were,
        so the console had no picture to show (24/11/2026).
    #>
    [OutputType([bool])]
    param([AllowEmptyString()][AllowNull()][string]$Name)
    return [bool]([string]$Name -match '^\d+-(boot|ready|fail|stuck)\.jpg$')
}

function Get-SbaShotAnchor {
    <#
    .SYNOPSIS
        When a lab copy had answered its last quick test, for its picture.
    .DESCRIPTION
        From Veeam's own records (title, outcome, end), so a poll that comes
        late still knows the moment: the end of the ping test, or of the
        heartbeat test when the ping is off, or of the power-on when both are
        (dc1, 24/11/2026: no picture at all). Anchor is $null until then;
        Booting is true from the power-on to that moment; Ended once Veeam
        has begun to power the copy off.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Records = @(), [string]$VmName, $Task)
    $rec = { param($pattern) @($Records | Where-Object { $_ -and [string]$_.Title -match ('^' + [regex]::Escape($VmName) + ' - ' + $pattern) }) | Select-Object -Last 1 }
    $done = @('Succeeded', 'Warning')
    $hb = [string]$(if ($Task) { $Task.Heartbeat } else { '' })
    $pg = [string]$(if ($Task) { $Task.Ping } else { '' })
    $anchor = $null
    $r = & $rec 'Running ping test'
    $seen = $r -and $done -contains [string]$r.Outcome
    if (-not $seen -and $pg -eq 'Disabled') { $r = & $rec 'Heartbeat test'; $seen = $r -and $done -contains [string]$r.Outcome }
    if (-not $seen -and $pg -eq 'Disabled' -and $hb -eq 'Disabled') { $r = & $rec 'Powering on'; $seen = $r -and $done -contains [string]$r.Outcome }
    if ($seen) { $anchor = $(if ($r.EndTime) { ([datetime]$r.EndTime).ToUniversalTime() } else { [datetime]::UtcNow }) }
    elseif ($pg -in @('Success', 'Warning') -or ($pg -eq 'Disabled' -and $hb -in @('Success', 'Warning'))) { $anchor = [datetime]::UtcNow }
    $po = & $rec 'Powering on'
    return [pscustomobject]@{ Anchor = $anchor; PoweredOn = $(if ($po -and $po.StartTime) { ([datetime]$po.StartTime).ToUniversalTime() } else { $null }); Ended = [bool](& $rec 'Powering off'); Booting = [bool]((-not $anchor) -and (& $rec 'Powering on')) }
}

function Get-SbaGuestStateText {
    # Get-SbaVcGuestState in words: a title, the facts, and what they mean.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$State)
    $s = $State
    $title = $(if ($s.Crashed) { 'No heartbeat: the copy''s operating system has crashed' }
               elseif ($s.Question) { 'No heartbeat: the copy waits for an answer in vCenter' }
               elseif ($s.Tools -eq 'running') { 'No heartbeat yet, but VMware Tools is running in the copy' }
               elseif ($s.Tools -eq 'unknown') { 'No heartbeat yet: vCenter does not say whether VMware Tools runs in the copy' }
               else { 'No heartbeat yet: VMware Tools is {0} in the copy' -f $s.Tools })
    $facts = @(
        ('vCenter shows the copy {0}{1}.' -f $(switch ($s.Power) { 'poweredOn' { 'powered on' } 'poweredOff' { 'powered off' } default { $_ } }), $(if ($s.UptimeSec -gt 0) { ', up {0}' -f (Format-SbaDuration -Seconds ([int]$s.UptimeSec)) } else { '' })),
        ('VMware Tools: {0}. Heartbeat: {1}. Address: {2}. CPU: {3} MHz.' -f $s.Tools, $(if ($s.Heartbeat) { $s.Heartbeat } else { 'none' }), $(if ($s.Ips.Count) { $s.Ips -join ', ' } else { 'none' }), $s.CpuMhz))
    if ($s.Question) { $facts += ('It asks: {0}' -f $s.Question) }
    $means = $(if ($s.Crashed) { 'vCenter reports a guest kernel crash (a blue screen or a kernel panic).' }
               elseif ($s.Question) { 'It does not go on until the question is answered.' }
               elseif ($s.Tools -eq 'running' -and -not $s.Ips.Count) { 'The operating system is up. Veeam waits for VMware Tools to report a stable IP address and there is none: look at the copy''s network card and address.' }
               elseif ($s.Tools -eq 'running') { 'The operating system is up; what Veeam waits for is on the way between the copy, vCenter and Veeam.' }
               elseif ($s.Tools -eq 'not running') { 'If its screen shows the sign-in screen, the operating system is up and the VMware Tools service is what does not start: look at that service and at System log events 7000, 7009 and 7011 in the copy. Setting the service to Automatic (Delayed Start) in production and backing it up again may help.' }
               elseif ($s.Tools -eq 'not installed') { 'This restore point has no VMware Tools, so no heartbeat can come: install it in production and back it up again, or turn the heartbeat test off for it.' } else { '' })
    return [pscustomobject]@{ Title = $title; Detail = (@($facts) + @($means | Where-Object { $_ })) -join "`n" }
}

function Invoke-SbaRunGuestCheck {
    <#
    .SYNOPSIS
        Records what vCenter shows of a lab copy whose heartbeat does not
        come (24/11/2026). Never fails the run.
    .DESCRIPTION
        Two reads per such machine: six minutes after its power-on, and
        shortly before Veeam's boot limit. A machine whose heartbeat comes in
        time is never looked at. The copy is found as for its picture
        (Find-SbaVcLabCopy), whether or not pictures are on.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][int]$RunId, $Task, [AllowEmptyCollection()][object[]]$Records = @(), [int]$MaxBootSec = 600, [string]$CorrelationId)
    if (-not $Queue.Current -or [int]$Queue.GuestStep -ge 2 -or [int]$Queue.GuestTries -ge 3) { return }
    if ($Task -and [string]$Task.Heartbeat -in @('Success', 'Disabled')) { return }
    try {
        $name = $(if ($Queue.CurrentVeeamName) { [string]$Queue.CurrentVeeamName } else { [string]$Queue.Current.Name })
        $on = @($Records | Where-Object { $_ -and [string]$_.Title -match ('^' + [regex]::Escape($name) + ' - Powering on') }) | Select-Object -Last 1
        if (-not $on -or -not $on.StartTime -or @('Succeeded', 'Failed', 'Warning') -contains [string]$on.Outcome) { return }
        $ago = ((Get-Date).ToUniversalTime() - ([datetime]$on.StartTime).ToUniversalTime()).TotalSeconds
        # A limit shorter than seven minutes has only the second moment.
        $late = [Math]::Max(30, $MaxBootSec - 60)
        $step = [int]$Queue.GuestStep
        if ($step -eq 0 -and $late -le 420) { $step = 1 }
        if ($ago -lt $(if ($step -eq 0) { 360 } else { $late })) { return }
        $vc = [string]$(if ($Queue.LabVCenter) { $Queue.LabVCenter } else { $Queue.Current.VCenter })
        if (-not $vc -or -not $Queue.HostMoRef) { $Queue.GuestStep = 2; return }
        if (-not $Queue.ShotCopy) {
            $Queue.ShotCopy = [string](Find-SbaVcLabCopy -VcHost $vc -HostMoRef ([string]$Queue.HostMoRef) -Name $name -ExcludeMoRef ([string]$Queue.Current.MoRef) -PoolMoRef ([string]$Queue.PoolMoRef) -CorrelationId $CorrelationId)
            if (-not $Queue.ShotCopy) {
                $Queue.GuestTries = [int]$Queue.GuestTries + 1
                if ([int]$Queue.GuestTries -ge 3) { Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'No heartbeat, and the lab copy was not found in vCenter' -Context @{ lab = $Queue.LabName; vm = $name } }
                return
            }
        }
        $st = Get-SbaVcGuestState -VcHost $vc -MoRef ([string]$Queue.ShotCopy) -CorrelationId $CorrelationId
        $Queue.GuestStep = $step + 1
        $Queue.GuestLast = [pscustomobject]@{ AgoSec = [int]$ago; Tools = [string]$st.Tools; Ips = @($st.Ips); Power = [string]$st.Power; Crashed = [bool]$st.Crashed }
        $tx = Get-SbaGuestStateText -State $st
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'No heartbeat from a lab copy; its state in vCenter' `
            -Context @{ lab = $Queue.LabName; vm = $name; secondsSincePowerOn = [int]$ago; bootLimitSec = $MaxBootSec; power = $st.Power; tools = $st.Tools; toolsVersion = $st.ToolsVersion
                        heartbeat = $st.Heartbeat; addresses = ($st.Ips -join ', '); uptimeSec = $st.UptimeSec; cpuMhz = $st.CpuMhz; crashed = $st.Crashed; question = $st.Question }
        if ($Queue.StepLog) {
            Add-SbaStep -Log $Queue.StepLog -Phase 'boot' -Title $tx.Title -Status 'Warning' `
                -Detail ("{0} after the power-on (the boot limit is {1}).`n{2}" -f (Format-SbaDuration -Seconds ([int]$ago)), (Format-SbaDuration -Seconds $MaxBootSec), $tx.Detail)
        }
    } catch {
        $Queue.GuestTries = [int]$Queue.GuestTries + 1
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Could not read a lab copy''s state in vCenter' `
            -Context @{ lab = $Queue.LabName; error = $_.Exception.Message }
    }
}

function Get-SbaShotMoments {
    <#
    .SYNOPSIS
        When a lab copy's pictures are due, in seconds after its ping.
    .DESCRIPTION
        Veeam waits the application initialization time (-EndSec) after the
        ping and then powers the copy off, or runs its application tests. The
        picture worth keeping is the last one before that, when the sign-in
        screen has had the most time: five seconds before the end. The one at
        the heartbeat is kept when that is missed; without a heartbeat test
        (-Early) there is one at five seconds instead. One more a minute after
        the end only for a copy its application tests keep up (-AppTests).
        Each picture is five or six calls to vCenter, so there are no others.
    #>
    [OutputType([int[]])]
    param([int]$EndSec = 0, [bool]$Early, [bool]$AppTests)
    if ($EndSec -le 0) { return @(5, 30) }
    $last = [Math]::Max(3, $EndSec - 5)
    return @(@(@(if ($Early) { [Math]::Min(5, $last) }) + @($last) + @(if ($AppTests) { $EndSec + 60 })) | Sort-Object -Unique)
}

function Invoke-SbaRunScreenshot {
    <#
    .SYNOPSIS
        Takes the picture of the current machine's lab copy, when one is due
        (24/11/2026). Never fails the run.
    .DESCRIPTION
        Called on every poll while the machine's session is live, with the
        machine's own task. A picture is due:

          boot   the heartbeat answered (the operating system is up), once: a
                 machine whose tests are over in seconds has at least this;
          ready  after the ping answered (the heartbeat when the ping is
                 off, the power-on when both are), at Get-SbaShotMoments, the last one just before Veeam
                 powers the copy off: each replaces the one before. The
                 heartbeat alone came while Windows still said "Applying
                 computer settings" (sql-01, 24/11/2026);
          fail   a test failed while the copy still runs: replaces the other
                 picture, it shows what went wrong;
          stuck  no heartbeat -StuckMinutes after its power-on (not after it
                 was handed to Veeam: a dependency booted first used those
                 minutes up, and sql-02 was pictured six seconds in): what the screen shows instead (a blue screen, an
                 update, a prompt).

        The copy is found on the lab's host by name (Find-SbaVcLabCopy),
        never the production machine. A picture that cannot be taken is
        tried three times for the machine, then given up quietly: it is
        evidence, not a test, and no verification depends on it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][int]$RunId, $Task, [int]$StuckMinutes = 6, [string]$CorrelationId,
          [AllowEmptyCollection()][object[]]$Records = @())
    $Queue.ShotFast = $false
    if (-not $Queue.Current -or [int]$Queue.ShotTries -ge 3) { return }
    $hb = [string]$(if ($Task) { $Task.Heartbeat } else { '' })
    $failed = $Task -and (@([string]$Task.Heartbeat, [string]$Task.Ping, [string]$Task.TestScript) -contains 'Failed')
    $at = Get-SbaShotAnchor -Records $Records -VmName $(if ($Queue.CurrentVeeamName) { [string]$Queue.CurrentVeeamName } else { [string]$Queue.Current.Name }) -Task $Task
    if ($at.Ended) { return }
    # Seconds after the anchor; each is worth a short wait, the window before
    # Veeam powers a copy off can be ten seconds.
    $end = [int](Get-SbaOrElse $Queue.ShotEnd 0)
    $steps = @(Get-SbaShotMoments -EndSec $end -Early ($hb -notin @('Success', 'Warning')) -AppTests ([string]$(if ($Task) { $Task.TestScript } else { '' }) -notin @('', 'Disabled')))
    $step = [int]$Queue.ShotStep
    $dueIn = $null
    if ($at.Anchor -and $step -lt $steps.Count) { $dueIn = $steps[$step] - ([datetime]::UtcNow - $at.Anchor).TotalSeconds }
    # Polled more often from the power-on until the first picture, and again
    # as the last one before the power-off comes near.
    $near = $null -ne $dueIn -and ($end -le 0 -or $steps[$step] -le $end) -and $dueIn -le 25
    $Queue.ShotFast = [bool]($Queue.ShotKind -ne 'fail' -and ($at.Booting -or ($hb -eq 'Success' -and -not $Queue.ShotKind) -or $near))
    $kind = $null
    if ($failed -and $Queue.ShotKind -ne 'fail') { $kind = 'fail' }
    elseif ($Queue.ShotKind -ne 'fail' -and -not $failed -and $null -ne $dueIn -and $dueIn -le 5) { $kind = 'ready' }
    elseif ($hb -eq 'Success' -and -not $Queue.ShotKind) { $kind = 'boot' }
    elseif ($hb -ne 'Success' -and -not $Queue.ShotKind -and $at.PoweredOn -and ([datetime]::UtcNow - $at.PoweredOn).TotalMinutes -ge $StuckMinutes) { $kind = 'stuck' }
    if (-not $kind) { return }
    # Waiting for the moment, a picture first when there is none yet.
    $kinds = @($(if ($kind -eq 'ready' -and $dueIn -gt 0 -and -not $Queue.ShotKind -and $hb -eq 'Success') { 'boot' }), $kind) | Where-Object { $_ }
    foreach ($k in $kinds) {
        if ($k -eq 'ready') {
            $wait = $steps[$step] - ([datetime]::UtcNow - $at.Anchor).TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]([Math]::Min(5, $wait) * 1000)) }
            # Late: the later moments that have passed too are this picture.
            $gone = ([datetime]::UtcNow - $at.Anchor).TotalSeconds
            $next = $step + 1
            while ($next -lt $steps.Count -and $steps[$next] -le $gone) { $next++ }
            $Queue.ShotStep = $next
        }
        Save-SbaRunScreenshot -Queue $Queue -RunId $RunId -Kind $k -StuckMinutes $StuckMinutes -After $(if (-not $Task -or [string]$Task.Ping -ne 'Disabled') { 'after the ping answered' } elseif ([string]$Task.Heartbeat -ne 'Disabled') { 'after the heartbeat answered' } else { 'after it had started' }) -CorrelationId $CorrelationId
    }
}

function Save-SbaRunScreenshot {
    <#
    .SYNOPSIS
        Takes one picture of the current machine's lab copy and records it
        (Invoke-SbaRunScreenshot decides when). Never throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][int]$RunId, [Parameter(Mandatory)][string]$Kind, [int]$StuckMinutes = 6, [string]$After = 'after the ping answered', [string]$CorrelationId)
    $kind = $Kind
    $vmId = [int]$Queue.Current.VmId
    try {
        $rv = @(Invoke-SbaDbQuery -Sql 'SELECT rv.id, rv.screen_file, v.moref, v.vcenter, v.name FROM run_vm rv JOIN vm v ON v.id = rv.vm_id WHERE rv.run_id = @r AND rv.vm_id = @v;' -Params @{ r = $RunId; v = $vmId })
        if (-not $rv.Count) { return }
        $vc = $(if ($Queue.LabVCenter) { [string]$Queue.LabVCenter } else { [string]$rv[0]['vcenter'] })
        if (-not $vc -or -not $Queue.HostMoRef) { $Queue.ShotTries = 3; return }
        if (-not $Queue.ShotCopy) {
            $name = $(if ($Queue.CurrentVeeamName) { [string]$Queue.CurrentVeeamName } else { [string]$rv[0]['name'] })
            $Queue.ShotCopy = [string](Find-SbaVcLabCopy -VcHost $vc -HostMoRef ([string]$Queue.HostMoRef) -Name $name -ExcludeMoRef ([string]$rv[0]['moref']) -PoolMoRef ([string]$Queue.PoolMoRef) -CorrelationId $CorrelationId)
            if (-not $Queue.ShotCopy) { $Queue.ShotTries = [int]$Queue.ShotTries + 1; return }
        }
        $file = '{0}-{1}.jpg' -f [int]$rv[0]['id'], $kind
        if (-not (Test-SbaScreenFileName -Name $file)) { throw ('not a picture name the console shows: {0}' -f $file) }
        $path = Join-Path (Get-SbaScreenDir) $file
        [void](Save-SbaVcScreenshot -VcHost $vc -MoRef $Queue.ShotCopy -OutFile $path -CorrelationId $CorrelationId)
        $old = [string](Get-SbaOrElse $rv[0]['screen_file'] '')
        if ($old -and $old -ne $file) { Remove-Item -LiteralPath (Join-Path (Get-SbaScreenDir) $old) -Force -ErrorAction SilentlyContinue }
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE run_vm SET screen_file = @f, screen_utc = @u, screen_kind = @k WHERE id = @id;' `
                    -Params @{ f = $file; u = (Get-SbaUtcNow); k = $kind; id = [int]$rv[0]['id'] })
        $again = $kind -eq 'ready' -and $Queue.ShotKind -eq 'ready'
        $Queue.ShotKind = $kind
        if ($Queue.StepLog -and -not $again) {
            $what = @{ ready = $After; boot = 'when the heartbeat answered'; fail = 'after a test failed'; stuck = ('{0} minutes after its power-on, with no heartbeat yet' -f $StuckMinutes) }[$kind]
            try { Add-SbaStep -Log $Queue.StepLog -Phase 'test' -Title 'Took a picture of the screen' -Detail ('Of the copy in the lab, ' + $what + '.') } catch {}
        }
    } catch {
        # A newer picture that came too late (the copy just went) is no
        # failure: the one before it stands.
        if ($kind -eq 'ready' -and $Queue.ShotKind) {
            Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'No newer picture of the lab copy; the one before it is kept' `
                -Context @{ lab = $Queue.LabName; vmId = $vmId; error = $_.Exception.Message }
            return
        }
        $Queue.ShotTries = [int]$Queue.ShotTries + 1
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Could not take a picture of the lab copy' `
            -Context @{ lab = $Queue.LabName; vmId = $vmId; kind = $kind; error = $_.Exception.Message }
    }
}

function ConvertTo-SbaScreenKeep {
    <#
    .SYNOPSIS
        screens.keepPassed read: 'last:N' (each machine's N newest, 1-100) or
        'days:N' (every one for N days, 1-3650). $null when it is neither.
        'last', 'last3' and 'all90' are from before 24/11/2026.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][AllowNull()][string]$Value)
    $v = ([string]$Value).Trim()
    switch ($v) { 'last' { $v = 'last:1' } 'last3' { $v = 'last:3' } 'all90' { $v = 'days:90' } }
    if ($v -notmatch '^(?<m>last|days):(?<n>\d{1,4})$') { return $null }
    $m = $Matches['m']; $n = [int]$Matches['n']
    if ($n -lt 1 -or $n -gt $(if ($m -eq 'last') { 100 } else { 3650 })) { return $null }
    return [pscustomobject]@{ Mode = $m; N = $n; Value = ('{0}:{1}' -f $m, $n) }
}

function Invoke-SbaScreenRetention {
    <#
    .SYNOPSIS
        Removes the pictures the settings no longer keep (24/11/2026).
    .DESCRIPTION
        Passed verifications (Success, Warning): screens.keepPassed -- each
        machine's newest N, or every one for N days (ConvertTo-SbaScreenKeep).
        The others: screens.keepFailedDays. Then, over
        screens.maxMB, the oldest passed go first, then the oldest of the
        rest. A file the database no longer names is removed too. Returns
        what was removed.
    #>
    [CmdletBinding()]
    param([datetime]$Now = (Get-Date).ToUniversalTime(), [string]$CorrelationId)
    $dir = Get-SbaScreenDir
    $keep = ConvertTo-SbaScreenKeep -Value ([string](Get-SbaSetting -Key 'screens.keepPassed'))
    if (-not $keep) { $keep = ConvertTo-SbaScreenKeep -Value 'last' }
    $failDays = [int](Get-SbaOrElse (Get-SbaSetting -Key 'screens.keepFailedDays') 90)
    $maxBytes = [int64](Get-SbaOrElse (Get-SbaSetting -Key 'screens.maxMB') 500) * 1MB
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT rv.id, rv.vm_id, rv.result, rv.screen_file, rv.screen_utc FROM run_vm rv
WHERE  rv.screen_file IS NOT NULL ORDER BY rv.screen_utc DESC, rv.id DESC;
'@)
    $drop = New-Object System.Collections.Generic.List[object]
    $kept = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($r in $rows) {
        $passed = ([string]$r['result']) -in @('Success', 'Warning')
        $age = $(try { ($Now - ([datetime]$r['screen_utc']).ToUniversalTime()).TotalDays } catch { 0 })
        $vm = [int]$r['vm_id']
        $out = $false
        if ($passed) {
            $seen[$vm] = [int](Get-SbaOrElse $seen[$vm] 0) + 1
            $out = $(if ($keep.Mode -eq 'days') { $age -gt $keep.N } else { $seen[$vm] -gt $keep.N })
        } else { $out = $age -gt $failDays }
        $f = Join-Path $dir ([string]$r['screen_file'])
        $len = $(if (Test-Path -LiteralPath $f) { (Get-Item -LiteralPath $f).Length } else { 0 })
        $item = [pscustomobject]@{ Id = [int]$r['id']; File = $f; Bytes = [int64]$len; Passed = $passed; Utc = [string]$r['screen_utc'] }
        if ($out) { $drop.Add($item) } else { $kept.Add($item) }
    }
    # Over the limit: the oldest passed first, then the oldest of the rest.
    $total = [int64]0; foreach ($k in $kept) { $total += $k.Bytes }
    if ($total -gt $maxBytes) {
        foreach ($k in @(@($kept | Where-Object Passed | Sort-Object Utc) + @($kept | Where-Object { -not $_.Passed } | Sort-Object Utc))) {
            if ($total -le $maxBytes) { break }
            $drop.Add($k); $total -= $k.Bytes
        }
    }
    foreach ($d in $drop) {
        Remove-Item -LiteralPath $d.File -Force -ErrorAction SilentlyContinue
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE run_vm SET screen_file = NULL WHERE id = @id;' -Params @{ id = $d.Id })
    }
    # Files no row names any more (a run deleted by retention, a crash).
    $named = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT screen_file FROM run_vm WHERE screen_file IS NOT NULL;')) { [void]$named.Add([string]$r['screen_file']) }
    $orphans = 0
    if (Test-Path -LiteralPath $dir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter '*.jpg' -ErrorAction SilentlyContinue)) {
            if (-not $named.Contains($f.Name)) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue; $orphans++ }
        }
    }
    if ($drop.Count -or $orphans) {
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Removed pictures the settings no longer keep' `
            -Context @{ removed = $drop.Count; orphans = $orphans; keptMB = [Math]::Round($total / 1MB, 1) }
    }
    return [pscustomobject]@{ Removed = $drop.Count; Orphans = $orphans; KeptBytes = $total }
}

function Get-SbaScreenUsage {
    # What the pictures take on disk, for Settings (24/11/2026).
    [CmdletBinding()]
    param()
    $dir = Get-SbaScreenDir
    $n = 0; $b = [int64]0
    if (Test-Path -LiteralPath $dir) { foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter '*.jpg' -ErrorAction SilentlyContinue)) { $n++; $b += $f.Length } }
    return [pscustomobject]@{ Files = $n; Bytes = $b; Dir = $dir }
}

function Update-SbaRunVmFromTask {
    <#
    .SYNOPSIS
        Folds one Veeam task session into its run_vm row.
    .DESCRIPTION
        The row is addressed by -VmId: the caller handed exactly this machine
        to Veeam and knows which run_vm row it planned, so there is nothing to
        infer.

        It used to be addressed by VM NAME instead -- run + lab + `vm_id IN
        (SELECT id FROM vm WHERE name = @name)` -- because the task session
        identifies the machine only by .Name. That was justified on the
        grounds that the rotation never draws two machines with the same name
        in one night, and that stopped being true. Names ARE duplicated in a
        single estate (this one has two distinct 'linux-1', vm-124330 and
        vm-124193, in different backup jobs), multi-vCenter added a second
        source of duplicates, and nothing anywhere enforces the assumption.
        Two such machines drawn into the same lab made one UPDATE write one
        Veeam verdict onto BOTH rows -- so a machine that was never booted
        could be recorded as verified, which is the one claim this tool must
        never make wrongly. Every other run_vm write in the poll loop already
        keyed on run_id + vm_id; this was the last one that did not.

        -ExpectedVmName is what the name is still good for. A session covers
        exactly one machine since 2026-09-11, so a task reporting a DIFFERENT
        name is a dependency machine somebody added to the lab's application
        group by hand -- a domain controller booted so the machine under test
        can authenticate -- and its result must not be written to our row.
        The old name match filtered those out as a side effect; now it is
        done on purpose.

        Every task type is folded in. That is a change: AppGroup rows used to
        be discarded on the grounds that they described dependency machines
        rather than rotation picks. Since 2026-09-11 the rotation's machine
        IS the application group, so Veeam reports it under exactly that type
        and discarding it would throw away every result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [Parameter(Mandatory)][int]$LabId,
        # The machine this session was started for. The row to write is known,
        # never searched for.
        [Parameter(Mandatory)][int]$VmId,
        # The name Veeam will report for that machine, taken from the
        # application group that was actually written rather than from the
        # plan. Empty disables the guard.
        [AllowEmptyString()][string]$ExpectedVmName = '',
        [Parameter(Mandatory)]$Task,
        [string]$SessionId
    )

    # Somebody else's machine in our lab's group: a dependency the operator
    # added by hand. Its verdict says nothing about the machine this run is
    # verifying, and writing it to our row would be a straightforward lie.
    if ($ExpectedVmName -and -not [string]::Equals(
            [string]$Task.VmName, $ExpectedVmName, [StringComparison]::OrdinalIgnoreCase)) {
        return 0
    }

    # A ping failure on a machine placed in another vCenter's lab is a
    # networking artefact, not a verdict on the backup. The isolated network
    # mapping belongs to the lab's own vCenter, so a machine from elsewhere
    # lands on a port group it does not cover: the guest boots, VMware Tools
    # answers, and only the ping cannot get through.
    #
    # Downgraded to Warning rather than left as Failed, and only when ping is
    # the ONLY thing that failed -- if the heartbeat did not come back, or a
    # content/malware test failed, the run has something real to say and the
    # verdict stands. The reason is written alongside so the row explains
    # itself without needing the placement note.
    $ok = @('Success', 'Disabled', 'Skipped', '', $null)
    $pingOnlyFailure = (
        ([string]$Task.Result -eq 'Failed') -and
        ([string]$Task.Ping   -eq 'Failed') -and
        ([string]$Task.Heartbeat -eq 'Success') -and
        ($ok -contains [string]$Task.TestScript) -and
        ($ok -contains [string]$Task.Validation) -and
        ($ok -contains [string]$Task.VirusScan)  -and
        ($ok -contains [string]$Task.YaraScan)
    )
    $xvcNote = 'Ping failed, every other test passed, and this machine was verified in a lab belonging to ' +
               'another vCenter because its own has none. The lab''s isolated network mapping does not cover ' +
               'this machine''s original port group, so the ping had nowhere to go. The backup booted and the ' +
               'guest responded: this is a lab networking limit, not a bad backup.'
    # A dynamic lab is rewritten for the machine's own port group and read back
    # before it boots, so the sentence above is not true there (customer bundle
    # 19/11/2026: three machines, each lab mapped exactly their network). What
    # is left is the path the ping takes: from this backup server, by a route
    # Veeam adds, through the lab's proxy appliance to the masquerade address.
    $xvcDynNote = 'Ping failed while the heartbeat and every other test passed: the backup booted and the guest ' +
                  'runs, so this is not a bad backup. The lab was set up for this machine''s network before it booted, ' +
                  'so the ping most likely did not get from this backup server through the lab''s proxy appliance to ' +
                  'the machine''s masquerade address: check that this server has a route to the lab''s masquerade ' +
                  'network through the appliance. The machine was verified in a lab of another vCenter because its own ' +
                  'has none. The step log has what Veeam said about the ping.'

    return (Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm
SET vbr_session_id      = @sid,
    vbr_task_session_id = @tid,
    restore_point_id    = @rp,
    -- restore_point_utc is set at planning time from the inventory; the task
    -- session carries an id but no timestamp, so it must not be overwritten.

    state               = @state,
    result              = CASE WHEN @pingonly = 1 AND cross_vcenter = 1 THEN 'Warning' ELSE @result END,
    error_message       = CASE WHEN @pingonly = 1 AND cross_vcenter = 1
                               THEN CASE WHEN (SELECT COALESCE(dynamic_networks, 0) FROM lab WHERE id = @lab) = 1 THEN @xvcdyn ELSE @xvcnote END
                               ELSE error_message END,
    heartbeat           = @hb,
    ping                = @ping,
    test_script         = @script,
    validation          = @val,
    virus_scan          = @virus,
    yara_scan           = @yara,
    started_utc         = @start,
    ended_utc           = @end,
    duration_sec        = @dur
WHERE run_id = @run
  AND lab_id = @lab
  AND vm_id  = @vm;
'@ -Params @{
        sid = $SessionId; tid = $Task.Id; rp = $Task.RestorePointId
        state = $Task.State; result = $Task.Result
        hb = $Task.Heartbeat; ping = $Task.Ping; script = $Task.TestScript
        val = $Task.Validation; virus = $Task.VirusScan; yara = $Task.YaraScan
        start = $(if ($Task.CreationTime) { ([datetime]$Task.CreationTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
        end   = $(if ($Task.EndTime -and ([datetime]$Task.EndTime).Year -gt 1900) { ([datetime]$Task.EndTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
        dur = $Task.DurationSec
        run = $RunId; lab = $LabId; vm = $VmId
        pingonly = [int][bool]$pingOnlyFailure; xvcnote = $xvcNote; xvcdyn = $xvcDynNote
    })
}

function Save-SbaRunVmLog {
    <#
    .SYNOPSIS
        Attaches Veeam step-log records to the run's VMs.
    .DESCRIPTION
        The session log is a flat list for the whole job, with each record's
        title prefixed by the VM it concerns ("dc1 - Heartbeat test"). Records
        are routed to a VM by that prefix; anything unattributable (lab routing
        engine start/stop, "Job finished") is dropped rather than duplicated
        onto every VM.

        -DefaultVmId is the exception, and it exists because the record that
        explains a failure is exactly the one with no prefix. A machine that
        would not boot logged two failures: "app-01 - Powering on", which
        names the step, and "Error: Results: OS did not boot in the allotted
        time", which names the reason -- and the second was being dropped, so
        the step log showed a failed step with no explanation. When a session
        covers a single machine the caller can name it here, and unprefixed
        FAILING records are attributed to it. Only failures: lab start and
        teardown chatter stays out.

        Entirely best-effort: the source is an internal .NET API.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [Parameter(Mandatory)][int]$LabId,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Records,
        [int]$DefaultVmId,
        # Machines started in this session as -DefaultVmId's dependencies.
        # Their records belong to its story, under their own name prefix --
        # never to a row of the same name elsewhere in the run, whose own log
        # the replace below would otherwise wipe.
        [string[]]$DependencyNames = @()
    )
    if ($Records.Count -eq 0) { return 0 }

    $vms = @(Invoke-SbaDbQuery -Sql @'
SELECT rv.id AS run_vm_id, rv.vm_id AS vm_id, v.name AS name
FROM   run_vm rv JOIN vm v ON v.id = rv.vm_id
WHERE  rv.run_id = @run AND rv.lab_id = @lab;
'@ -Params @{ run = $RunId; lab = $LabId })
    if ($vms.Count -eq 0) { return 0 }

    $fallback = $null
    if ($DefaultVmId -gt 0) {
        foreach ($v in $vms) { if ([int]$v['vm_id'] -eq $DefaultVmId) { $fallback = $v; break } }
    }

    # Every name a record may start with, and the row it belongs to. A
    # dependency's name points at the machine it was started for.
    $routes = [System.Collections.Generic.List[object]]::new()
    foreach ($v in $vms) {
        $nm = [string]$v['name']
        if ($fallback -and @($DependencyNames | Where-Object { [string]::Equals([string]$_, $nm, [StringComparison]::OrdinalIgnoreCase) }).Count) { continue }
        [void]$routes.Add(@{ name = $nm; row = $v })
    }
    if ($fallback) { foreach ($dn in @($DependencyNames)) { if ($dn) { [void]$routes.Add(@{ name = [string]$dn; row = $fallback }) } } }

    # Longest name first, so 'linux-1' cannot claim a record belonging to
    # 'linux-12'.
    $ordered = @($routes | Sort-Object -Property @{ Expression = { ([string]$_['name']).Length }; Descending = $true })

    $sets = New-Object System.Collections.Generic.List[hashtable]
    $seq  = @{}
    # Veeam keeps its records in its own order (Reconfiguring after Powering
    # on); stored in time order, so seq reads as the timeline.
    $Records = @($Records | Sort-Object -Stable -Property @{ Expression = { try { if ($_.StartTime -and ([datetime]$_.StartTime).Year -gt 1900) { [datetime]$_.StartTime } else { [datetime]::MaxValue } } catch { [datetime]::MaxValue } } })
    foreach ($r in $Records) {
        $title = [string]$r.Title
        if (-not $title) { continue }
        $target = $null
        foreach ($v in $ordered) {
            $nm = [string]$v['name']
            if ($title.StartsWith($nm, [StringComparison]::OrdinalIgnoreCase)) { $target = $v['row']; break }
        }
        # A session covers one machine, so its lab-wide records (the lab's
        # proxy appliance starting and stopping) are part of that machine's
        # story too -- the dock shows them. The generic failure record says
        # nothing and stays out.
        if (-not $target -and $fallback -and $title -notmatch $script:SbaGenericFailureRecord -and
            $title -notmatch '^(Sending e-?mail report)') {
            $target = $fallback
        }
        if (-not $target) { continue }
        $rvId = [int]$target['run_vm_id']
        if (-not $seq.ContainsKey($rvId)) { $seq[$rvId] = 0 }
        $seq[$rvId] = $seq[$rvId] + 1
        [void]$sets.Add(@{
            rv = $rvId; seq = $seq[$rvId]; title = $title; status = $r.Outcome
            s = $(if ($r.StartTime -and ([datetime]$r.StartTime).Year -gt 1900) { ([datetime]$r.StartTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
            e = $(if ($r.EndTime   -and ([datetime]$r.EndTime).Year   -gt 1900) { ([datetime]$r.EndTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
        })
    }
    if ($sets.Count -eq 0) { return 0 }

    # Replace rather than append, so a re-poll cannot duplicate the log. Only
    # Veeam's records (seq > 0): this tool's own steps -- a dynamic lab being
    # set up for the machine -- are written before the session with seq <= 0
    # and stay, listed first.
    foreach ($rvId in $seq.Keys) {
        [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM run_vm_log WHERE run_vm_id = @rv AND seq > 0;' -Params @{ rv = $rvId })
    }
    return (Invoke-SbaDbBatch -Sql @'
INSERT INTO run_vm_log (run_vm_id, seq, title, status, start_utc, end_utc)
VALUES (@rv, @seq, @title, @status, @s, @e);
'@ -ParamSets $sets.ToArray())
}

function Complete-SbaRun {
    <#
    .SYNOPSIS
        Recomputes the run's counters and closes it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [string]$Status = 'completed',
        [string]$Notes
    )
    # Failures that say nothing about the machine (repository unreachable,
    # lab out of room) become NotVerified before anything is counted: not a
    # verdict, and back into the pool for the next run.
    try { [void](Update-SbaInfrastructureVerdicts -RunId $RunId) } catch {
        Write-SbaLogWarn -Component 'Orchestrator' -Message 'Infrastructure failures could not be reclassified' -Context @{ runId = $RunId; error = $_.Exception.Message }
    }
    $c = @(Invoke-SbaDbQuery -Sql @'
SELECT COUNT(*)                                                   AS selected,
       SUM(CASE WHEN result = 'Success' THEN 1 ELSE 0 END)         AS passed,
       SUM(CASE WHEN result = 'Warning' THEN 1 ELSE 0 END)         AS warned,
       SUM(CASE WHEN result = 'Failed'  THEN 1 ELSE 0 END)         AS failed,
       SUM(CASE WHEN result IS NULL OR result IN ('Skipped','NotRunning','NotVerified') THEN 1 ELSE 0 END) AS skipped,
       SUM(CASE WHEN result = 'NotVerified' THEN 1 ELSE 0 END)     AS not_verified
FROM   run_vm WHERE run_id = @r;
'@ -Params @{ r = $RunId })
    $s = if ($c.Count) { $c[0] } else { @{} }

    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run SET status = @st, ended_utc = @now, selected = @sel,
               passed = @p, warned = @w, failed = @f, skipped = @sk, not_verified = @nv,
               notes = COALESCE(@n, notes)
WHERE id = @r;
'@ -Params @{
        st = $Status; now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        sel = [int](Get-SbaOrElse $s['selected'] 0)
        p   = [int](Get-SbaOrElse $s['passed'] 0)
        w   = [int](Get-SbaOrElse $s['warned'] 0)
        f   = [int](Get-SbaOrElse $s['failed'] 0)
        sk  = [int](Get-SbaOrElse $s['skipped'] 0)
        nv  = [int](Get-SbaOrElse $s['not_verified'] 0)
        n   = $Notes; r = $RunId
    })
    return (Get-SbaRun -RunId $RunId)
}

function Get-SbaRunPage {
    <#
    .SYNOPSIS
        One page of run history, filtered and sorted in SQL, with the total.
    .DESCRIPTION
        The History table used to receive the newest 200 runs and filter them
        in the browser -- so anything older silently did not exist, and a
        search, a date range or an export covered those 200 and said nothing
        about the rest. At one run a day that edge is reached in seven months.
        Everything is now answered here, over the whole table.

        Sort keys are whitelisted; nothing from the request reaches the SQL
        text except through parameters.
    #>
    [CmdletBinding()]
    param(
        [int]$Page = 1,
        [int]$Size = 50,
        [string]$Search,
        [ValidateSet('', 'failed', 'warned', 'clean', 'unfinished')][string]$Outcome = '',
        [string]$Trigger,
        [string]$Status,
        [string]$From,
        [string]$To,
        [string]$Sort = '_started',
        [ValidateSet('asc', 'desc')][string]$Dir = 'desc'
    )
    if ($Page -lt 1) { $Page = 1 }
    if ($Size -lt 1) { $Size = 50 }
    if ($Size -gt 100000) { $Size = 100000 }

    $where = New-Object System.Collections.Generic.List[string]
    $p = @{}
    # A run machine that matches the search: by machine name, by the lab it
    # booted in, or by the error it ended with (08/11/2026). "Which nights
    # did web-03 run, and how did it do" was a question History could not
    # answer: the search only knew dates.
    $vmHit = "(v.name LIKE @q OR l.name LIKE @q OR rv.error_message LIKE @q)"
    # A name in quotes is that machine only: "web-1" must not also find
    # web-10 to web-19. The machine record's link searches this way.
    if ($Search -and $Search.Trim() -match '^"(.+)"$') {
        $vmHit = '(v.name = @qe COLLATE NOCASE)'
        [void]$where.Add("EXISTS (SELECT 1 FROM run_vm rv JOIN vm v ON v.id = rv.vm_id LEFT JOIN lab l ON l.id = rv.lab_id WHERE rv.run_id = r.id AND $vmHit)")
        $p['qe'] = $Matches[1]
    }
    elseif ($Search) {
        [void]$where.Add("(r.run_date LIKE @q OR (substr(r.run_date,9,2) || '/' || substr(r.run_date,6,2) || '/' || substr(r.run_date,1,4)) LIKE @q OR r.trigger LIKE @q OR r.status LIKE @q" +
            " OR EXISTS (SELECT 1 FROM run_vm rv JOIN vm v ON v.id = rv.vm_id LEFT JOIN lab l ON l.id = rv.lab_id WHERE rv.run_id = r.id AND $vmHit))")
        $p['q'] = '%' + $Search.Trim() + '%'
    }
    $outSql = @{
        'failed'     = 'r.failed > 0'
        'warned'     = 'r.warned > 0'
        'clean'      = "r.failed = 0 AND r.warned = 0 AND r.passed > 0 AND r.status = 'completed'"
        'unfinished' = "r.status IN ('failed', 'aborted')"
    }
    if ($Trigger) { [void]$where.Add('r.trigger = @tr'); $p['tr'] = $Trigger }
    if ($Status)  { [void]$where.Add('r.status = @st');  $p['st'] = $Status }
    if ($From -match '^\d{4}-\d{2}-\d{2}$') { [void]$where.Add('r.run_date >= @fr'); $p['fr'] = $From }
    if ($To   -match '^\d{4}-\d{2}-\d{2}$') { [void]$where.Add('r.run_date <= @to'); $p['to'] = $To }
    # Each outcome button carries its count under the other filters, so a
    # button that would empty the table says so before it is pressed.
    $wBase = if ($where.Count) { 'WHERE ' + ($where -join ' AND ') } else { '' }
    $cSql = "SELECT COUNT(*) AS n_all" + (($outSql.Keys | ForEach-Object { ", SUM(CASE WHEN $($outSql[$_]) THEN 1 ELSE 0 END) AS n_$_" }) -join '') +
            " FROM run r JOIN cycle c ON c.id = r.cycle_id $wBase;"
    $cRow = @(Invoke-SbaDbQuery -Sql $cSql -Params $p)[0]
    $counts = [ordered]@{ all = [int](Get-SbaOrElse $cRow['n_all'] 0) }
    foreach ($k in $outSql.Keys) { $counts[$k] = [int](Get-SbaOrElse $cRow["n_$k"] 0) }
    if ($Outcome) { [void]$where.Add($outSql[$Outcome]) }
    $w = if ($where.Count) { 'WHERE ' + ($where -join ' AND ') } else { '' }

    $keys = @{
        '_started'   = "COALESCE(r.started_utc, r.run_date)"
        '_duration'  = "(julianday(r.ended_utc) - julianday(r.started_utc))"
        '_pass_rate' = "(CASE WHEN (r.passed + r.warned + r.failed) > 0 THEN r.passed * 1.0 / (r.passed + r.warned + r.failed) END)"
    }
    foreach ($c in 'run_date','status','trigger','selected','passed','warned','failed','skipped','email_status','round') { $keys[$c] = "r.$c" }
    $keys['cycle_label'] = 'c.label'
    $expr = $keys[$Sort]; if (-not $expr) { $expr = $keys['_started'] }
    $d = $Dir.ToUpperInvariant()
    # Rows with nothing to compare sink in both directions, newest first among ties.
    $order = "($expr IS NULL), $expr $d, r.id DESC"

    $total = [int](Invoke-SbaDbScalar -Sql "SELECT COUNT(*) FROM run r JOIN cycle c ON c.id = r.cycle_id $w;" -Params $p)
    $p['lim'] = $Size; $p['off'] = ($Page - 1) * $Size
    # With a search, each run also carries the machines that matched and how
    # each of them did in that run: "name|result|error" joined by newlines.
    $match = if ($Search) {
        ", (SELECT group_concat(v.name || '|' || COALESCE(rv.result, '') || '|' || COALESCE(rv.id, ''), char(10)) FROM run_vm rv JOIN vm v ON v.id = rv.vm_id LEFT JOIN lab l ON l.id = rv.lab_id WHERE rv.run_id = r.id AND $vmHit) AS match_vms"
    } else { '' }
    $rows = @(Invoke-SbaDbQuery -Sql ("SELECT r.*, c.label AS cycle_label, (SELECT COUNT(*) FROM run_vm rv WHERE rv.run_id = r.id AND rv.test_frequency = 'often') AS often_n$match FROM run r JOIN cycle c ON c.id = r.cycle_id $w ORDER BY $order LIMIT @lim OFFSET @off;") -Params $p)
    return [pscustomobject]@{
        total  = $total
        page   = $Page
        size   = $Size
        rows   = $rows
        counts = [pscustomobject]$counts
        all    = [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM run;')
    }
}

function Get-SbaRun {
    [CmdletBinding()]
    param([int]$RunId)
    $sql = @'
SELECT r.*, c.label AS cycle_label
FROM   run r JOIN cycle c ON c.id = r.cycle_id
'@
    if ($RunId) {
        $rows = @(Invoke-SbaDbQuery -Sql ($sql + ' WHERE r.id = @id;') -Params @{ id = $RunId })
        if ($rows.Count) { return $rows[0] }
        return $null
    }
    return (Invoke-SbaDbQuery -Sql ($sql + ' ORDER BY r.run_date DESC, r.id DESC LIMIT 200;'))
}

function Get-SbaTodayRun {
    <#
    .SYNOPSIS
        The run row that stands for today (Get-SbaDayRun), or $null.
    .DESCRIPTION
        Lets a caller ask "has today already been done?" WITHOUT going through
        New-SbaRun, which answers the same question by creating a row. The web
        UI needs to warn before spawning the runner, and spawning a process
        just to be told no is both slow (a full inventory refresh first) and
        confusing (the operator sees a run start and nothing happen).

        The guard in New-SbaRun stays regardless: it is the authoritative one,
        and the headless runner never passes through here.
    #>
    [CmdletBinding()]
    param([string]$Trigger = 'manual')
    return (Get-SbaDayRun -Date (Get-SbaRunDay -Trigger $Trigger).ToString('yyyy-MM-dd'))
}

function Get-SbaRunPreflight {
    <#
    .SYNOPSIS
        What today's existing run means for a cycle that has not started yet.
    .DESCRIPTION
        The question New-SbaRun answers by creating a row, asked without
        writing anything -- so a caller can ask it BEFORE the expensive part of
        a run rather than after. Returns $null when nothing is in the way,
        otherwise the status the cycle should report and the run it met.

        Deliberately silent about -Force: forcing past a day that FINISHED is a
        coverage decision the operator is entitled to make, forcing past a live
        run is not, and that distinction belongs to the caller.
    #>
    [CmdletBinding()]
    param([string]$Trigger = 'manual')

    $run = Get-SbaTodayRun -Trigger $Trigger
    if (-not $run) { return $null }
    $status = [string]$run['status']

    if ($status -in @('running', 'planned') -and (Test-SbaRunHeartbeatFresh -Run $run)) {
        return [pscustomobject]@{
            Status     = 'skipped-in-progress'
            RunId      = [int]$run['id']
            RunStatus  = $status
            CycleLabel = [string](Get-SbaOrElse $run['cycle_label'] '')
        }
    }

    if ($status -eq 'completed') {
        return [pscustomobject]@{
            Status     = 'skipped-already-ran'
            RunId      = [int]$run['id']
            RunStatus  = $status
            CycleLabel = [string](Get-SbaOrElse $run['cycle_label'] '')
        }
    }

    # 'aborted', or a running row whose process is gone: a day that was cut
    # short, not a day that is done. New-SbaRun carries it on -- see the note
    # there -- so the cycle must be allowed to proceed.
    return $null
}

function Get-SbaActiveRun {
    <#
    .SYNOPSIS
        The run the UI should be watching right now, with its per-VM rows.
    .DESCRIPTION
        A run is a detached child process, so the database is the only channel
        between it and this UI -- there is no progress callback to subscribe
        to. Everything the live view shows is read back from run and run_vm.

        There is one blind spot the database cannot cover: the first minute of
        a run refreshes inventory, and the run row is not written until after
        the selection is drawn. During that window the caller passes the spawn
        it is holding (-SpawnedUtc), and a run row created after that instant
        is taken to be the one it spawned.
    #>
    [CmdletBinding()]
    param([string]$SpawnedUtc)

    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT r.*, c.label AS cycle_label
FROM   run r JOIN cycle c ON c.id = r.cycle_id
WHERE  r.status = 'running'
ORDER  BY r.id DESC LIMIT 1;
'@)

    # No running row. If a spawn is outstanding, its run may have finished
    # between two polls, so fall back to one created after the spawn.
    if ($rows.Count -eq 0 -and $SpawnedUtc) {
        $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT r.*, c.label AS cycle_label
FROM   run r JOIN cycle c ON c.id = r.cycle_id
WHERE  r.started_utc >= @s
ORDER  BY r.id DESC LIMIT 1;
'@ -Params @{ s = $SpawnedUtc })
    }
    if ($rows.Count -eq 0) { return $null }

    $run = $rows[0]
    return [pscustomobject]@{
        Run = $run
        Vms = @(Get-SbaRunVms -RunId ([int]$run['id']))
    }
}

function Get-SbaRunVms {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)
    return (Invoke-SbaDbQuery -Sql @'
SELECT rv.*, v.name AS vm_name, v.moref, v.cpu_count, v.memory_mib,
       v.provisioned_bytes, v.backup_job_name, v.guest_os,
       -- The job and repository as they were for THIS verification;
       -- backup_job_name above is the job that protects the machine now
       -- and takes rv.backup_job_name's place in the row.
       rv.backup_job_name AS run_job, rv.repository_name AS run_repository,
       -- A machine that no lab could take never started, and the reason is
       -- in placement_reason, which no screen showed: six nights of October
       -- read "Skipped" with nothing beside it (25/11/2026).
       COALESCE(NULLIF(rv.error_message, ''), CASE WHEN rv.lab_id IS NULL AND rv.result IN ('Skipped', 'NotVerified') THEN NULLIF(rv.placement_reason, '') END) AS error_message,
       l.name AS lab_name
FROM   run_vm rv
JOIN   vm v ON v.id = rv.vm_id
LEFT JOIN lab l ON l.id = rv.lab_id
WHERE  rv.run_id = @r
ORDER  BY rv.seed_rank, v.name COLLATE NOCASE;
'@ -Params @{ r = $RunId })
}

function Repair-SbaStaleRuns {
    <#
    .SYNOPSIS
        Reconciles runs left 'running' by a crashed or killed process.
    .DESCRIPTION
        A run row says 'running' until its process closes it, so a machine
        reboot or a killed scheduled task leaves it stuck forever -- the UI
        would show a run in progress that no process is driving, and tonight's
        run would refuse to start.

        Liveness is decided by the heartbeat the runner refreshes on every poll,
        NOT by the run's date. Reconciling anything dated before today looked
        equivalent and was not: a run starting at 23:00 and still booting
        machines at 00:05 is dated yesterday, so it was declared aborted and
        its unverified VMs marked Skipped while its process was still working
        and still writing results into it. On this estate a single VM has taken
        41 minutes, so a quota of five crosses midnight easily.

        Judging by heartbeat also reconciles a run that died EARLIER TODAY,
        which the date rule could never touch -- that run used to block every
        further run until the next day.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        # Generous next to the 20 s poll: a Veeam cmdlet can block for a while
        # (a lab configuration read has taken 47 s here), and declaring a live
        # run dead is far worse than leaving a dead one a few minutes longer.
        [int]$StaleMinutes = 15,
        # A run an operator has asked to stop is waited on for less: the console
        # shows "stopping" for as long as the row says running, and a runner
        # that is alive writes its heartbeat on every poll while it tears down.
        [int]$StopStaleMinutes = 5
    )
    $cutoff = [datetime]::UtcNow.AddMinutes(-$StaleMinutes).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $stopCutoff = [datetime]::UtcNow.AddMinutes(-$StopStaleMinutes).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')

    # COALESCE so a run that died before its first heartbeat is still judged,
    # by when it started.
    $stale = @(Invoke-SbaDbQuery -Sql @'
SELECT id, run_date FROM run
WHERE  status = 'running'
  AND  (COALESCE(heartbeat_utc, started_utc, '') < @cutoff
        OR (stop_requested_utc IS NOT NULL AND COALESCE(heartbeat_utc, started_utc, '') < @stopCutoff));
'@ -Params @{ cutoff = $cutoff; stopCutoff = $stopCutoff })
    foreach ($r in $stale) {
        $id = [int]$r['id']
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped',
                  error_message = COALESCE(error_message, 'Run did not finish - the process ended before this VM was verified')
WHERE run_id = @r AND (result IS NULL OR result NOT IN ('Success','Warning','Failed','Skipped','NotVerified'));
'@ -Params @{ r = $id })
        [void](Complete-SbaRun -RunId $id -Status 'aborted' -Notes 'Reconciled on startup: the run process ended without finishing.')
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'Reconciled a run left running by a stopped process' -Context @{ runId = $id; runDate = [string]$r['run_date'] }
    }
    return $stale.Count
}

function Request-SbaRunStop {
    <#
    .SYNOPSIS
        Asks the running run to stop. Called by the web server, never by the
        runner.
    .DESCRIPTION
        The runner is a separate process -- it has to be, because a run takes
        hours and the console must stay answerable -- so there is no way to
        signal it directly. The database is the channel it already polls, so
        the request is a column on the run row: the runner notices it on its
        next poll, stops the Veeam sessions it started, and closes the run
        itself.

        Deliberately NOT "stop the Veeam job from here". Two processes driving
        the same SureBackup job is exactly the condition every other guard in
        this file exists to prevent, and a half-torn-down lab is worse than a
        run that takes another twenty seconds to notice.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [string]$By,
        [string]$CorrelationId
    )
    $run = @(Invoke-SbaDbQuery -Sql 'SELECT id, status, stop_requested_utc FROM run WHERE id = @r;' -Params @{ r = $RunId })
    if ($run.Count -eq 0) { throw ('Run {0} does not exist.' -f $RunId) }
    $status = [string]$run[0]['status']
    if ($status -notin @('running', 'planned')) {
        throw ('Run {0} is already {1}; there is nothing to stop.' -f $RunId, $status)
    }
    $already = [string](Get-SbaOrElse $run[0]['stop_requested_utc'] '')
    if ($already) {
        return [pscustomobject]@{ RunId = $RunId; Requested = $false; RequestedUtc = $already
                                  Message = 'A stop was already requested for this run.' }
    }
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run SET stop_requested_utc = @now, stop_requested_by = @by WHERE id = @r;
'@ -Params @{ now = $now; by = [string]$By; r = $RunId })
    Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
        -Message 'An operator asked the run to stop' -Context @{ runId = $RunId; by = $By }
    return [pscustomobject]@{ RunId = $RunId; Requested = $true; RequestedUtc = $now
                              Message = 'The run will stop after the machines now in the lab finish tearing down.' }
}

function Get-SbaRunStopRequest {
    <#
    .SYNOPSIS
        Has a stop been asked for? Read once per poll by the runner.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)
    $r = @(Invoke-SbaDbQuery -Sql 'SELECT stop_requested_utc, stop_requested_by FROM run WHERE id = @r;' -Params @{ r = $RunId })
    if ($r.Count -eq 0) { return $null }
    $utc = [string](Get-SbaOrElse $r[0]['stop_requested_utc'] '')
    if (-not $utc) { return $null }
    return [pscustomobject]@{ Utc = $utc; By = [string](Get-SbaOrElse $r[0]['stop_requested_by'] '') }
}

# Machines handed to Veeam in the last minutes, per ESXi host. Their memory
# may not show in the host's usage yet -- publishing and booting take a few
# minutes -- so the headroom check counts them itself until it would.
$script:SbaHostReservations = @{}
# The licence verdict on the malware and YARA scans, read once per run process.
$script:SbaRunScanLicense = $null

function Get-SbaLoneAppTestNote {
    <#
    .SYNOPSIS
        The note for a machine whose application test failed while it was
        verified alone, or $null when there is nothing to say.
    .DESCRIPTION
        Each machine is verified on its own, so no domain controller or DNS
        server runs next to it. A domain controller or DNS server tests
        itself; SQL Server, Exchange, IIS and Veeam Backup for Microsoft 365
        usually need one of them to answer, and fail for a reason that says
        nothing about their backup. Only those roles get the note, and only
        when the application test is what failed.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId, [Parameter(Mandatory)][int]$VmId)
    $r = @(Invoke-SbaDbQuery -Sql 'SELECT rv.test_script, v.role FROM run_vm rv JOIN vm v ON v.id = rv.vm_id WHERE rv.run_id = @r AND rv.vm_id = @v;' -Params @{ r = $RunId; v = $VmId })
    if (-not $r.Count) { return $null }
    return (Get-SbaLoneAppTestText -TestScript ([string](Get-SbaOrElse $r[0]['test_script'] '')) -Role ([string](Get-SbaOrElse $r[0]['role'] '')))
}

function Get-SbaLoneAppTestText {
    # Pure: the decision and the sentence, for Get-SbaLoneAppTestNote.
    [CmdletBinding()]
    param([string]$TestScript, [string]$Role)
    if ($TestScript -ne 'Failed' -or -not $Role) { return $null }
    $needy = @{ SQLServer = 'Microsoft SQL Server'; MailServer = 'mail server'; WebServer = 'web server'; VBO = 'Veeam Backup for Microsoft 365' }
    $hit = @($Role -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $needy.ContainsKey($_) } | ForEach-Object { $needy[$_] })
    if (-not $hit.Count) { return $null }
    return ('Application test: this machine was verified on its own, with no domain controller or DNS server beside it. If its {0} test needs one of them to answer, that alone makes it fail; add that server to this machine''s dependencies in its Tests window to boot it alongside.' -f ($hit -join ' or '))
}

function Get-SbaAppTestAccountText {
    # Pure: the note for an SQL Server application test that failed while it
    # ran as Veeam's service account, or $null. The checker reaches the lab
    # copy and is refused ("OpenSCManager FAILED 5: Access is denied"), which
    # says nothing about the backup (seen 16/11/2026 on sql-02).
    [CmdletBinding()]
    param([string]$TestScript, [string]$Role, [string]$CredentialId)
    if ($TestScript -ne 'Failed' -or $CredentialId -or [string]$Role -notmatch 'SQLServer') { return $null }
    return 'Application test account: it ran as Veeam''s own service account, which the lab copy usually refuses ("Access is denied"). Choose an account under "Runs as" in the machine''s Tests window, or on the Test Profile page.'
}

function Get-SbaDependencyTaskText {
    <#
    .SYNOPSIS
        Pure: what one dependency's task says, as a step for the machine it
        was started for.
    .DESCRIPTION
        $Task is a Get-SbaVeeamTaskSessions row, or $null when Veeam reported
        nothing for the dependency. Failed is true when it did not come up as
        it should -- then the machine it was started for cannot be judged.
        What names the tests that did not pass, for the machine's own row.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, $Task)
    if (-not $Task) {
        return [pscustomobject]@{ Status = 'Failed'; Failed = $true; What = 'it was not booted'
                                  Title = ('{0}, started with it: not booted' -f $Name)
                                  Detail = 'Veeam reported nothing for this machine in the session.' }
    }
    $ok = @('Success', 'Disabled', 'Skipped', 'None', '', $null)
    $parts = [System.Collections.Generic.List[string]]::new()
    $bad = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in @(@('heartbeat', $Task.Heartbeat), @('ping', $Task.Ping), @('application test', $Task.TestScript))) {
        $v = [string]$pair[1]
        if (-not $v -or $v -eq 'Disabled' -or $v -eq 'None') { continue }
        [void]$parts.Add(('{0} {1}' -f $pair[0], $v.ToLowerInvariant()))
        if ($ok -notcontains $v) { [void]$bad.Add($pair[0]) }
    }
    $res = [string]$Task.Result
    $failed = ($res -eq 'Failed') -or ($bad.Count -gt 0 -and $res -ne 'Warning') -or (@('NotRunning', 'Cancelled', 'Stopped') -contains $res)
    $status = $(if ($failed) { 'Failed' } elseif ($res -eq 'Warning') { 'Warning' } elseif ($res -eq 'Success') { 'Succeeded' } else { 'Warning' })
    $what = $(if ($bad.Count) { ($bad -join ', ') + ' failed' } elseif ($res) { 'it ended ' + $res } else { 'it did not finish' })
    return [pscustomobject]@{
        Status = $status
        Failed = [bool]$failed
        What   = $what
        Title  = ('{0}, started with it: {1}' -f $Name, $(if ($failed) { $what } elseif ($res) { $res } else { 'running' }))
        Detail = $(if ($parts.Count) { (($parts -join ', ') + '.').Substring(0,1).ToUpperInvariant() + (($parts -join ', ') + '.').Substring(1) } else { 'No test results reported.' })
    }
}

function Get-SbaPoolRoomVerdict {
    <#
    .SYNOPSIS
        Would this machine fit its lab's resource pool? $null when it would,
        else the reason for the machine's record. Pure: the caller measures.
    .DESCRIPTION
        Two ways a pool stops a machine that the host has room for:

          limit        the pool may use at most MemMaxUsageMib (its own limit,
                       or its parent's), shared by every machine in it. Past
                       that, ESXi balloons and swaps -- the machine starts,
                       crawls, and times out as if its backup were at fault.
          reservation  without an expandable reservation, admission control
                       refuses a power-on the pool's unreserved memory cannot
                       cover, even with the host free.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int64]$NeedMib, [Parameter(Mandatory)]$State, [string]$PoolName, [string]$VmName)
    $gb = { param($x) '{0:N1} GB' -f ($x / 1024.0) }
    $who = $(if ($VmName) { $VmName } else { 'this machine' })
    $max = [int64](Get-SbaOrElse $State.MemMaxUsageMib 0); $used = [int64](Get-SbaOrElse $State.MemUsedMib 0)
    if ($max -gt 0 -and $NeedMib -gt ($max - $used)) {
        $bound = if ($null -ne $State.MemLimitMib) { 'its ' + (& $gb $State.MemLimitMib) + ' memory limit' } else { 'what its parent pool allows' }
        return ('Resource pool limit: {0} needs {1} of memory, but resource pool {2} has {3} left under {4} ({5} in use by its machines). Not started: inside the pool it would be swapped and time out rather than be tested.' -f $who, (& $gb $NeedMib), $PoolName, (& $gb ([Math]::Max(0, $max - $used))), $bound, (& $gb $used))
    }
    if (-not $State.MemExpandable -and $null -ne $State.MemUnreservedForVmMib -and [int64]$State.MemUnreservedForVmMib -lt 256) {
        return ('Resource pool reservation: resource pool {0} has a fixed memory reservation with only {1} MB unreserved, so vSphere would refuse to start {2}. Not started.' -f $PoolName, [int64]$State.MemUnreservedForVmMib, $who)
    }
    return $null
}

function Test-SbaHostMemoryHeadroom {
    <#
    .SYNOPSIS
        Would starting this machine take its lab's host past the memory
        ceiling? $null when it fits (or when the host cannot be measured),
        else the reason, worded for the machine's record.
    .DESCRIPTION
        Measured on the host, just before the machine is started, because
        that is the only moment the answer is true: the host's other
        workloads -- often production -- and any other lab on the same box
        are in the number. A machine that does not fit is not started and is
        recorded as NotVerified: nothing was learnt about its backup, and it
        goes back into the pool to be tried first next time.

        The ceiling is placement.hostMemoryCeilingPct of the host's memory
        (90 by default). Without the vSphere JSON API (vCenter before 8.0
        Update 1) or without the host's identity, the check stands aside and
        says so in the log; the lab's static limits still apply.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$LabId,
        [Parameter(Mandatory)][int64]$NeedMib,
        [string]$VmName,
        [string]$CorrelationId
    )
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT vcenter, host_moref, esxi_host, rp_moref, rp_name FROM lab WHERE id = @i;' -Params @{ i = $LabId })
    if (-not $row.Count) { return $null }
    $vc = [string](Get-SbaOrElse $row[0]['vcenter'] ''); $mo = [string](Get-SbaOrElse $row[0]['host_moref'] '')
    $hostName = [string](Get-SbaOrElse $row[0]['esxi_host'] $mo)
    if (-not $vc -or -not $mo) { return $null }

    # The lab's resource pool first: its limit binds before the host's does.
    $pmo = [string](Get-SbaOrElse $row[0]['rp_moref'] '')
    if ($pmo) {
        $pname = [string](Get-SbaOrElse $row[0]['rp_name'] $pmo)
        try {
            $pv = Get-SbaPoolRoomVerdict -NeedMib $NeedMib -State (Get-SbaVcPoolState -VcHost $vc -PoolMoRef $pmo -CorrelationId $CorrelationId) -PoolName $pname -VmName $VmName
            if ($pv) {
                Start-Sleep -Seconds 45          # the lab's previous machine may just have been torn down
                $pv = Get-SbaPoolRoomVerdict -NeedMib $NeedMib -State (Get-SbaVcPoolState -VcHost $vc -PoolMoRef $pmo -CorrelationId $CorrelationId) -PoolName $pname -VmName $VmName
            }
            if ($pv) {
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Machine not started: resource pool' -Context @{ vm = $VmName; pool = $pname; needMib = $NeedMib }
                return $pv
            }
        } catch {
            Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Resource pool could not be read; checking the host only' -Context @{ pool = $pname; error = $_.Exception.Message }
        }
    }
    $ceil = [int](Get-SbaSetting -Key 'placement.hostMemoryCeilingPct')
    if ($ceil -lt 10 -or $ceil -gt 100) { $ceil = 90 }
    $key = '{0}|{1}' -f $vc, $mo

    $measure = {
        $st = Get-SbaVcHostStats -VcHost $vc -HostMoRef $mo -CorrelationId $CorrelationId
        if (-not $st -or $st.MemMib -le 0) { return $null }
        $list = @()
        if ($script:SbaHostReservations.ContainsKey($key)) {
            # This lab's own earlier machine has finished (a lab verifies one
            # at a time), and after 15 minutes a machine shows in the usage.
            $list = @($script:SbaHostReservations[$key] | Where-Object { $_.LabId -ne $LabId -and ((Get-Date) - $_.At).TotalMinutes -lt 15 })
        }
        $script:SbaHostReservations[$key] = $list
        # Summed by hand: Measure-Object returns nothing for an empty list, and
        # .Sum on nothing throws under strict mode -- which turned the whole
        # check off, silently, whenever no other lab had just started a machine.
        $reserved = [int64]0; foreach ($x in $list) { $reserved += [int64]$x.Mib }
        $limit = [int64][Math]::Floor($st.MemMib * $ceil / 100.0)
        [pscustomobject]@{ Maintenance = [bool]$(if ($st.PSObject.Properties['Maintenance']) { $st.Maintenance }); Total = [int64]$st.MemMib; Used = [int64]$st.MemUsedMib; Reserved = $reserved; Limit = $limit
                           Free = $limit - [int64]$st.MemUsedMib - $reserved }
    }

    $m = $null
    try { $m = & $measure } catch {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Host memory could not be measured; starting without the headroom check' `
            -Context @{ host = $hostName; error = $_.Exception.Message }
        return $null
    }
    if (-not $m) { return $null }
    # Empty and idle, such a host was the first choice of all (customer,
    # 25/11/2026), and nothing can be started on it.
    if ($m.Maintenance) {
        $script:SbaLastLabFault = 'fatal'
        try { [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET host_maintenance = 1 WHERE id = @i;' -Params @{ i = $LabId }) } catch {}
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Lab host is in maintenance mode' -Context @{ vm = $VmName; host = $hostName }
        return ('ESXi host {0} is in maintenance mode, so no machine can be started on it.' -f $hostName)
    }
    if ($NeedMib -gt $m.Free) {
        # Once more after a short wait: the lab's previous machine may just
        # have been torn down, and the host takes a moment to show it.
        Start-Sleep -Seconds 45
        try { $m2 = & $measure; if ($m2) { $m = $m2 } } catch {}
    }
    if ($NeedMib -le $m.Free) {
        $script:SbaHostReservations[$key] = @($script:SbaHostReservations[$key]) + @([pscustomobject]@{ LabId = $LabId; Mib = $NeedMib; At = Get-Date })
        # Recorded when it passes too, so a support bundle can say how much
        # room the host had when each machine started.
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Capacity check passed' `
            -Context @{ vm = $VmName; host = $hostName; needMib = $NeedMib; freeMib = $m.Free; usedMib = $m.Used; ceilingPct = $ceil }
        # For the machine's step log: what the check found.
        $script:SbaLastCapacityPass = [pscustomobject]@{ Host = $hostName; NeedMib = $NeedMib; FreeMib = $m.Free; CeilingPct = $ceil }
        return $null
    }
    $gb = { param($x) '{0:N1} GB' -f ($x / 1024.0) }
    $msg = ('Host capacity: {0} needs {1} of memory, but host {2} has {3} left under its {4}% ceiling ({5} of {6} in use{7}). Not started, so the host''s other workloads keep their room.' -f `
        $(if ($VmName) { $VmName } else { 'this machine' }), (& $gb $NeedMib), $hostName, (& $gb ([Math]::Max(0, $m.Free))), $ceil,
        (& $gb $m.Used), (& $gb $m.Total), $(if ($m.Reserved -gt 0) { ', plus ' + (& $gb $m.Reserved) + ' for a machine another lab has just started' } else { '' }))
    Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Machine not started: host memory headroom' `
        -Context @{ vm = $VmName; host = $hostName; needMib = $NeedMib; freeMib = $m.Free; ceilingPct = $ceil }
    return $msg
}

function Get-SbaProxyApplianceNote {
    <#
    .SYNOPSIS
        What can be seen of a lab's proxy appliance while Veeam waits for it
        to answer, as one sentence for the step log and the machine's reason.
    .DESCRIPTION
        "Timed out waiting for proxy appliance to respond" names three
        possible causes and says nothing about which. Each one is visible
        from here, because the runner runs on the backup server: the network
        and address Veeam gives the appliance (static or DHCP), what VMware
        Tools reports on its cards, and whether this server can ping that
        address at all. A customer's runs failed this way at two labs on two
        hosts (27/10/2026) and the bundle could not say why.
    #>
    param([Parameter(Mandatory)]$Queue, [string]$CorrelationId)
    $gws = @($Queue.LabNetworks | ForEach-Object { [string]$_.Gateway } | Where-Object { $_ })
    $ev = Get-SbaLabProxyIp -VbrLabId ([string]$Queue.VbrLabId) -Name ([string]$Queue.ProxyName) -VcHost ([string]$Queue.LabVCenter) `
            -IsolatedGateways $gws -CorrelationId $CorrelationId -ReturnEvidence
    $ip = [string]$ev.result
    $ping = $null
    if ($ip) { try { $ping = [bool](Test-Connection -TargetName $ip -Count 2 -TimeoutSeconds 2 -Quiet) } catch { $ping = $false } }
    $local = ''
    try {
        $local = (@(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
                    ForEach-Object { '{0}/{1}' -f $_.IPAddress, $_.PrefixLength }) -join ', ')
    } catch {}

    $veeam = $(if ($ev.productionNetwork) {
        'Veeam puts it on {0} with {1}' -f $ev.productionNetwork, $(if ($ev.dhcp) { 'an address from DHCP' } elseif ($ev.veeamIp) { 'the static address ' + $ev.veeamIp } else { 'no address' })
    } elseif ($ev['veeamError']) { 'Veeam could not be asked for its settings: ' + $ev['veeamError'] } else { 'Its settings could not be read from Veeam' })
    $vc = $(if ($ev['vcenter']) { 'vCenter: ' + $ev['vcenter'] }
            elseif ($ev.cards) { 'VMware Tools reports ' + $ev.cards }
            elseif ($ev['vcenterError']) { 'vCenter could not be asked: ' + $ev['vcenterError'] }
            else { 'VMware Tools reports no address yet' })
    $pg = $(if (-not $ip) { 'no production address to ping' }
            elseif ($ping) { 'this backup server pings {0}' -f $ip }
            else { 'this backup server gets no answer from {0}' -f $ip })
    $note = 'Proxy appliance {0}: {1}. {2}; {3}. Backup server addresses: {4}.' -f $Queue.ProxyName, $veeam, $vc, $pg, $(if ($local) { $local } else { 'unknown' })

    # Where each side is plugged in: port group, standard or distributed
    # switch, VLAN. The backup server is found by its computer name, which is
    # usually its VM's name too; a physical one, or one named otherwise, is
    # simply not found.
    $pa = $null; $bs = $null
    try { $pa = Get-SbaVcVmNetworkSides -Names @([string]$Queue.ProxyName) -VcHost ([string]$Queue.LabVCenter) -CorrelationId $CorrelationId } catch {}
    try { $bs = Get-SbaVcVmNetworkSides -Names @($env:COMPUTERNAME, $env:COMPUTERNAME.ToLowerInvariant()) -CorrelationId $CorrelationId } catch {}
    $paText = $(if ($pa -and $pa.Found) { $pa.Text } else { 'not found in vCenter' })
    $bsText = $(if ($bs -and $bs.Found) { $bs.Text } else { 'no VM named ' + $env:COMPUTERNAME + ' in vCenter' })
    $note += ' Appliance cards: {0}. Backup server cards: {1}.' -f $paText, $bsText
    if ($pa -and $pa.Found -and $bs -and $bs.Found) {
        $paNets = @($pa.Nics | ForEach-Object { ([string]$_.Network).ToLowerInvariant() })
        $shared = @($bs.Nics | Where-Object { $paNets -contains ([string]$_.Network).ToLowerInvariant() })
        if (-not $shared.Count) {
            $note += ' They share no port group, so the appliance is reachable only if the network routes between them.'
        }
    }

    $ctx = @{ lab = $Queue.LabName; pingFromBackupServer = $ping; backupServerAddresses = $local
              applianceCards = $paText; backupServerCards = $bsText }
    foreach ($k in @($ev.Keys)) { $ctx[$k] = $ev[$k] }
    Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Proxy appliance not answering Veeam' -Context $ctx
    return $note
}

function Step-SbaSessionLookupFailure {
    <#
    .SYNOPSIS
        One poll on which a lab's running session could not be read: count
        it, and give the lab up once it has lasted -GiveUpMinutes.
    .DESCRIPTION
        Every Veeam call already tries to connect again when the connection
        has broken (Invoke-SbaVeeamCall), so a session still unreadable after
        half an hour will not become readable by waiting. Customer bundle
        04/12/2026: two runs sat 3.5 hours like this, to their deadline, and
        the machines queued behind the one running were lost with it.
        Given up, the current machine is "not verified" with what Veeam last
        said, the rest of the queue is not started (the session may still be
        running on the lab, and two on one lab is worse), and the job is
        asked to stop.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Queue, [Parameter(Mandatory)][int]$RunId, [int]$GiveUpMinutes = 30, [string]$CorrelationId)
    $q = $Queue
    $q.LookupFails = [int]$q.LookupFails + 1
    if (-not $q.LookupFailSince) { $q.LookupFailSince = Get-Date }
    if ($q.LookupFails -eq 1 -or $q.LookupFails % 10 -eq 0) {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'Could not read the running verification session; retrying' `
            -Context @{ lab = $q.LabName; sessionId = $q.SessionId; attempts = $q.LookupFails }
    }
    $blindMin = ((Get-Date) - [datetime]$q.LookupFailSince).TotalMinutes
    if ($GiveUpMinutes -le 0 -or $blindMin -lt $GiveUpMinutes) { return }

    $said = 'nothing'
    $rcs = Get-SbaVeeamReconnectState
    if ($rcs) { $said = [string](Get-SbaOrElse $rcs.Error $rcs.Reason) }
    $why = ('Not verified: Veeam stopped answering about this machine''s session for {0} minutes, so its result is not known (Veeam said: {1}). Look at the session in the Veeam console.' -f [int]$blindMin, $said)
    if ($q.Current) {
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = @m
WHERE run_id = @r AND vm_id = @v AND (result IS NULL OR result NOT IN ('Success','Warning','Failed','Skipped','NotVerified'));
'@ -Params @{ m = $why; r = $RunId; v = [int]$q.Current.VmId })
    }
    $pending = @($q.Pending.ToArray())
    foreach ($rest in $pending) {
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = ('Not attempted: Veeam stopped answering about ' + $q.LabName + ' earlier in the run'); r = $RunId; v = [int]$rest.VmId })
    }
    if ($q.Job) { try { [void](Stop-SbaVeeamRotationJob -Job $q.Job -CorrelationId $CorrelationId) } catch {} }
    Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
        -Message 'Veeam stopped answering about a running session; the lab queue is given up' `
        -Context @{ lab = $q.LabName; job = $q.JobName; sessionId = $q.SessionId; minutes = [int]$blindMin; attempts = $q.LookupFails; pending = $pending.Count }
    $q.Pending.Clear()
    $q.Current          = $null
    $q.CurrentVeeamName = ''
    $q.Done             = $true
}

function Get-SbaSlowBootNote {
    <#
    .SYNOPSIS
        A sentence for a machine that "did not boot in the allotted time",
        from what vCenter showed of its lab copy shortly before the limit
        (Invoke-SbaRunGuestCheck); $null when nothing was read.
    .DESCRIPTION
        Customer bundle 04/12/2026: fourteen machines failed this way at
        600 s, none had ever passed, and for three of them VMware Tools was
        running with an address 540-563 s after the power-on -- they were
        booting, just slower than the limit. "Failed" alone read as a bad
        backup. The verdict stays (the machine was not up in time); the note
        says what was seen and which setting to try.
        The suggestion: twice the limit, rounded up to five minutes, at least
        20 minutes, at most the setting's maximum (7200 s).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param($Guest, [int]$BootLimitSec)
    if (-not $Guest -or $BootLimitSec -le 0) { return $null }
    $sugg = [int]([Math]::Min(7200, [Math]::Max(1200, [Math]::Ceiling(($BootLimitSec * 2) / 300.0) * 300)))
    if ($sugg -le $BootLimitSec) { return $null }
    $at = Format-SbaDuration -Seconds ([int]$Guest.AgoSec)
    # Whole minutes, as the setting is chosen; the field itself is in seconds.
    $mins = { param($s) if ($s % 60) { Format-SbaDuration -Seconds $s } else { '{0} min' -f [int]($s / 60) } }
    $lim = & $mins $BootLimitSec
    $to = '{0} s ({1})' -f $sugg, (& $mins $sugg)
    if ($Guest.Crashed) { return $null }
    if ([string]$Guest.Power -and [string]$Guest.Power -ne 'poweredOn') { return $null }
    $ips = @($Guest.Ips | Where-Object { $_ })
    if ([string]$Guest.Tools -eq 'running') {
        return ('The machine was still starting, not broken: {0} after the power-on VMware Tools was running{1}, but the boot limit is {2}. ' +
                'The backup is probably not the cause. Raise Boot time in this machine''s Tests window to {3} and verify it again.') -f `
                $at, $(if ($ips.Count) { ' with address ' + ($ips -join ', ') } else { '' }), $lim, $to
    }
    return ('{0} after the power-on VMware Tools had not started yet, and the boot limit is {1}. A slow start and a guest that never comes up look the same ' +
            'until then: raise Boot time in this machine''s Tests window to {2} once, and the next verification tells which.') -f $at, $lim, $to
}

function Get-SbaHostBusyNote {
    <#
    .SYNOPSIS
        A sentence for a machine that did not boot in time while its lab's
        host was heavily loaded; $null when the host was not, or cannot say.
    .DESCRIPTION
        "Did not boot in the allotted time" is a finding about the guest --
        but not when the host it booted on was saturated. The verdict stays
        Failed (the machine did not come up); the note tells the reader to
        look at the host before the backup. Host CPU and memory use from
        vCenter's own history over the minutes the machine was booting.
        CPU Ready would be the sharper measure, but it is meaningful per VM,
        and a lab machine's identity in vCenter lasts only as long as the
        session; the host-wide figure is misleading, so it is not used.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$LabId, [Parameter(Mandatory)][datetime]$Since, [string]$CorrelationId)
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT vcenter, host_moref, esxi_host FROM lab WHERE id = @i;' -Params @{ i = $LabId })
    if (-not $row.Count) { return $null }
    $vc = [string](Get-SbaOrElse $row[0]['vcenter'] ''); $mo = [string](Get-SbaOrElse $row[0]['host_moref'] '')
    if (-not $vc -or -not $mo) { return $null }
    $from = $Since.ToUniversalTime().AddMinutes(-5)
    $pts = @(Get-SbaVcHostPerf -VcHost $vc -HostMoRef $mo -SinceUtc $from -CorrelationId $CorrelationId | Where-Object { $_.AtUtc -ge $from })
    $cpu = @($pts | Where-Object { $null -ne $_.CpuPct } | ForEach-Object { [double]$_.CpuPct })
    $mem = @($pts | Where-Object { $null -ne $_.MemPct } | ForEach-Object { [double]$_.MemPct })
    if (-not $cpu.Count -and -not $mem.Count) { return $null }
    $cpuAvg = if ($cpu.Count) { ($cpu | Measure-Object -Average).Average } else { 0 }
    $memMax = if ($mem.Count) { ($mem | Measure-Object -Maximum).Maximum } else { 0 }
    if ($cpuAvg -lt 85 -and $memMax -lt 95) { return $null }
    $parts = @()
    if ($cpuAvg -ge 85) { $parts += ('CPU averaged {0:N0}%' -f $cpuAvg) }
    if ($memMax -ge 95) { $parts += ('memory reached {0:N0}%' -f $memMax) }
    return ('Host {0} was busy while this machine was booting ({1}), so the host may be the cause rather than the backup.' -f `
        [string](Get-SbaOrElse $row[0]['esxi_host'] $mo), ($parts -join ', '))
}

function Write-SbaRunVmSteps {
    <#
    .SYNOPSIS
        This tool's own steps for one machine of a run, in its step log ahead
        of Veeam's (seq <= 0), plus the one-line note the run page, the digest
        and the CSV show. Statuses use Veeam's words (Succeeded, Failed), so
        the two kinds of step read alike in one list.
    #>
    param([int]$RunId, [int]$VmId, [object[]]$Steps = @(), [string]$Note)
    try {
        Update-SbaRunHeartbeat -RunId $RunId
        $rv = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql 'SELECT id FROM run_vm WHERE run_id = @r AND vm_id = @v;' -Params @{ r = $RunId; v = $VmId }) 0)
        if (-not $rv) { return }
        [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM run_vm_log WHERE run_vm_id = @rv AND seq <= 0;' -Params @{ rv = $rv })
        $sets = New-Object System.Collections.Generic.List[hashtable]
        for ($i = 0; $i -lt $Steps.Count; $i++) {
            $s = $Steps[$i]
            $ph = $(if ($s.PSObject.Properties['Phase'] -and $s.Phase) { [string]$s.Phase } else { 'prepare' })
            $dt = $(if ($s.PSObject.Properties['Detail']) { [string]$s.Detail } else { '' })
            [void]$sets.Add(@{ rv = $rv; seq = ($i - $Steps.Count + 1); title = [string]$s.Title; status = [string]$s.Status
                               s = [string]$s.Start; e = [string]$s.End; ph = $ph; dt = $dt })
        }
        if ($sets.Count) {
            [void](Invoke-SbaDbBatch -Sql 'INSERT INTO run_vm_log (run_vm_id, seq, title, status, start_utc, end_utc, phase, detail) VALUES (@rv, @seq, @title, @status, @s, @e, @ph, @dt);' -ParamSets $sets.ToArray())
        }
        if ($Note) { [void](Invoke-SbaDbNonQuery -Sql 'UPDATE run_vm SET network_note = @n WHERE id = @rv;' -Params @{ n = $Note; rv = $rv }) }
    } catch {}
}

function Resolve-SbaMultiHostVlans {
    <#
    .SYNOPSIS
        For a multi-host lab: gives each planned isolated network a VLAN the
        lab's administrator reserved for it, after checking that no other port
        group on the lab's distributed switch carries one of them. Returns
        $null for any other lab; otherwise Reason (why the lab must not be
        used, $null when it may), Vlans and Text for the step log.
    .DESCRIPTION
        A single-host lab's isolated networks sit on a vSwitch of their own
        with no uplink, so their VLAN never meets the real network. A
        multi-host lab's are port groups on a distributed switch that does
        have uplinks (measured 31/10/2026 on my_distributed_switch_1: Veeam
        created "SBA MH Test - VM Network" there with VLAN 3901), so the VLAN
        is the only thing between the machines' copies and production. The
        single-host rule -- the production VLAN, else the lowest free number
        from 0 -- would put a copy on its own production VLAN there.

        So the tool never picks a VLAN for a multi-host lab. It uses those the
        lab was given in the Veeam console, in the order its networks hold
        them, and keeps them in lab.isolated_vlans: a rewrite to fewer
        networks drops the others from Veeam, not from the list. Refused:
        a lab with no VLAN other than 0, a machine on more networks than the
        lab has VLANs, a VLAN another port group on the switch also carries
        (a trunk included), and a switch that cannot be read -- isolation
        that cannot be checked is not assumed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$LabId,
        [Parameter(Mandatory)][string]$VbrLabId,
        [Parameter(Mandatory)][string]$LabName,
        [string]$VcHost,
        # The planned networks (Get-SbaDynamicLabMapping); each one's Vlan is set.
        [object[]]$Networks = @(),
        [string]$CorrelationId
    )
    $lab = Get-SbaVeeamLabSwitch -VbrLabId $VbrLabId -CorrelationId $CorrelationId
    if ([string]$lab.Type -ne 'AdvancedMultiHost') { return $null }
    $refuse = { param($why) [pscustomobject]@{ Reason = $why; Vlans = @(); Switch = [string]$lab.Switch; Text = '' } }
    if (-not $lab.Switch) { return (& $refuse 'it is a multi-host lab and Veeam does not say which distributed switch it uses') }

    $pool = New-Object System.Collections.Generic.List[int]
    foreach ($n in @($lab.Networks)) { $v = [int]$n.Vlan; if ($v -ge 1 -and $v -le 4094 -and -not $pool.Contains($v)) { [void]$pool.Add($v) } }
    $stored = @()
    try {
        $j = [string](Invoke-SbaDbScalar -Sql 'SELECT isolated_vlans FROM lab WHERE id = @id;' -Params @{ id = $LabId })
        if ($j) { $stored = @(ConvertFrom-Json -InputObject $j) }
    } catch {}
    foreach ($s in $stored) { $v = [int]$s; if ($v -ge 1 -and $v -le 4094 -and -not $pool.Contains($v)) { [void]$pool.Add($v) } }
    if ($pool.Count -eq 0) {
        return (& $refuse ('it is a multi-host lab and none of its isolated networks has a VLAN ID. They are port groups on distributed switch {0}, which reaches the physical network, so only a VLAN keeps the copies away from production: give each isolated network a VLAN ID reserved for the lab in the Veeam console' -f $lab.Switch))
    }
    $poolJson = ConvertTo-Json -InputObject @($pool.ToArray()) -Compress
    if ($poolJson -ne (ConvertTo-Json -InputObject @($stored | ForEach-Object { [int]$_ }) -Compress)) {
        try { [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET isolated_vlans = @j WHERE id = @id;' -Params @{ j = $poolJson; id = $LabId }) } catch {}
    }
    $poolText = ($pool -join ', ')

    # The lab's own isolated port groups are named after it; any other port
    # group on the switch that carries one of its VLANs is a way out.
    $own = New-Object System.Collections.Generic.HashSet[string]
    foreach ($n in @($lab.Networks)) { if ($n.Isolated) { [void]$own.Add(([string]$n.Isolated).ToLowerInvariant()) } }
    $use = $null
    try { $use = @(Get-SbaVcDvsVlanUse -VcHost $VcHost -SwitchName ([string]$lab.Switch) -CorrelationId $CorrelationId) }
    catch { return (& $refuse ('the port groups of distributed switch {0} could not be read from vCenter ({1}), so it cannot be checked that the lab''s VLANs ({2}) are isolated' -f $lab.Switch, $_.Exception.Message.TrimEnd('.'), $poolText)) }
    $others = @($use | Where-Object { -not $own.Contains(([string]$_.Name).ToLowerInvariant()) -and -not ([string]$_.Name).StartsWith($LabName + ' - ', [StringComparison]::OrdinalIgnoreCase) })
    foreach ($v in $pool) {
        foreach ($pg in $others) {
            foreach ($r in @($pg.Ranges)) {
                if ($v -ge [int]$r[0] -and $v -le [int]$r[1]) {
                    return (& $refuse ('VLAN {0}, reserved for the lab''s isolated networks, is also carried by port group {1} on distributed switch {2}, so the copies would meet production machines there. Give the lab''s isolated networks VLAN IDs no port group uses, in the Veeam console' -f $v, $pg.Name, $lab.Switch))
                }
            }
        }
    }
    $want = @($Networks | Where-Object { $_ })
    if ($want.Count -gt $pool.Count) {
        return (& $refuse ('it is on {0} networks and the multi-host lab has {1} VLAN {2} reserved for isolated networks ({3}). Add isolated networks to the lab in the Veeam console, each with a VLAN ID reserved for it' -f $want.Count, $pool.Count, $(if ($pool.Count -eq 1) { 'ID' } else { 'IDs' }), $poolText))
    }
    for ($i = 0; $i -lt $want.Count; $i++) { $want[$i].Vlan = $pool[$i] }
    # Each isolated network the lab holds now must be an ephemeral port group
    # (Set-SbaVcIsolatedPortgroup says why); Veeam's own are static.
    $byName = @{}
    foreach ($pg in @($use)) { $byName[([string]$pg.Name).ToLowerInvariant()] = $pg }
    $static = @($lab.Networks | Where-Object { $_ -and $_.Isolated -and -not ($byName.ContainsKey(([string]$_.Isolated).ToLowerInvariant()) -and $byName[([string]$_.Isolated).ToLowerInvariant()].Binding -eq 'ephemeral') })
    return [pscustomobject]@{
        Reason = $null; Vlans = @($pool.ToArray()); Switch = [string]$lab.Switch; VcHost = $VcHost
        # Whether every isolated network the lab holds NOW (read from Veeam)
        # is on a reserved VLAN and ephemeral: a lab that is not is rewritten
        # (onto port groups the tool prepares) or not used.
        Clean  = (@($lab.Networks | Where-Object { $_ -and $pool -notcontains [int]$_.Vlan }).Count -eq 0) -and $static.Count -eq 0
        Text   = ('Multi-host lab on distributed switch {0}: isolated VLAN {1} reserved for it; none of the switch''s other {2} port group{3} carries {4}.' -f $lab.Switch, $poolText, $others.Count, $(if ($others.Count -eq 1) { '' } else { 's' }), $(if ($pool.Count -eq 1) { 'it' } else { 'them' }))
    }
}

function Initialize-SbaMultiHostPortgroups {
    <#
    .SYNOPSIS
        Before a multi-host lab is rewritten: each planned isolated network as
        an ephemeral port group on its reserved VLAN (Set-SbaVcIsolatedPortgroup),
        so Veeam maps onto it rather than creating a static one. Throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Resolved, [Parameter(Mandatory)][string]$LabName, [object[]]$Networks = @(), [string]$CorrelationId)
    foreach ($n in @($Networks | Where-Object { $_ })) {
        [void](Set-SbaVcIsolatedPortgroup -VcHost ([string]$Resolved.VcHost) -SwitchName ([string]$Resolved.Switch) -Name ([string]$n.Isolated) `
                    -Vlan ([int]$n.Vlan) -LabName $LabName -CorrelationId $CorrelationId)
    }
}

function Use-SbaBackupNetworks {
    <#
    .SYNOPSIS
        Replaces a machine's networks (Get-SbaVcVmNetworks output, changed in
        place) with the ones its restore point recorded, when they differ.
        Returns the sentence for the step log, or '' when nothing changed.
    .DESCRIPTION
        Veeam plugs a copy's cards in by the networks named in the backup
        (Get-SbaVeeamBackupNics), not the ones the machine is on today. The
        addressing still comes from VMware Tools, card by card, since a
        backup records no addresses. Never fatal: a point that cannot be read
        leaves the networks as vCenter gives them.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId, [Parameter(Mandatory)]$VmNetworks, [string]$Name, [string]$CorrelationId)
    $vmNets = $VmNetworks
    $movedText = ''
    try {
        $bk = Get-SbaVeeamBackupNics -VmId ($VmId) -CorrelationId $CorrelationId
        if ($bk -and @($bk.Networks | Where-Object { $_ }).Count) {
            $cur = @($vmNets.Networks | Sort-Object { [int]$_.NicKey })
            $byName = @{}
            foreach ($n in $cur) { $byName[([string]$n.Network).ToLowerInvariant()] = $n }
            $aligned = New-Object System.Collections.Generic.List[object]
            $seenB = @{}
            $moves = New-Object System.Collections.Generic.List[string]
            for ($i = 0; $i -lt @($bk.Networks).Count; $i++) {
                $b = [string]@($bk.Networks)[$i]
                if (-not $b -or $seenB.ContainsKey($b.ToLowerInvariant())) { continue }
                $seenB[$b.ToLowerInvariant()] = $true
                if ($byName.ContainsKey($b.ToLowerInvariant())) { [void]$aligned.Add($byName[$b.ToLowerInvariant()]); continue }
                $src = $(if ($i -lt $cur.Count) { $cur[$i] } elseif ($cur.Count) { $cur[0] } else { $null })
                [void]$aligned.Add([pscustomobject]@{
                    Network = $b; NetworkId = ''; Backing = ''; NicKey = $(if ($src) { $src.NicKey } else { '' })
                    Ip = $(if ($src) { $src.Ip } else { '' }); Prefix = $(if ($src) { $src.Prefix } else { 0 }); Vlan = $null })
                [void]$moves.Add(('card {0} on {1} in the backup, on {2} now' -f ($i + 1), $b, $(if ($src) { $src.Network } else { 'no network' })))
            }
            if ($moves.Count -or $aligned.Count -ne $cur.Count) {
                $vmNets.Networks = $aligned.ToArray()
                $movedText = ('The restore point of {0} was taken with other networks than the machine has now ({1}). The copy boots from the backup, so the lab maps the networks it recorded.' -f
                              $(try { ([datetime]$bk.Created).ToString('dd/MM/yyyy HH:mm') } catch { 'the backup' }), $(if ($moves.Count) { $moves -join '; ' } else { 'a different number of cards' }))
                Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Backup records other networks than the machine has now; mapping the backup''s' `
                    -Context @{ vm = $Name; backup = (@($bk.Networks) -join ', '); now = (@($cur | ForEach-Object { $_.Network }) -join ', ') }
            }
        }
    } catch {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Could not compare the backup''s networks with the machine''s' -Context @{ vm = $Name; error = $_.Exception.Message }
    }
    return $movedText
}

function Sync-SbaDynamicLabForVm {
    <#
    .SYNOPSIS
        Makes a dynamic lab map one machine's networks. Returns $null when the
        lab is ready for it, or the reason it is not -- recorded as Not
        verified, so the machine is tried first next run.
    .DESCRIPTION
        The edit costs minutes (98-129 s measured here, 474 s at a customer on
        05/10/2026), so it is skipped when the lab already maps the machine's
        networks with the same addressing -- also when it maps more besides,
        as after a machine with several cards. What Veeam holds afterwards is
        read back and compared; Veeam has been seen to accept an edit, run for
        100 s and change nothing.

        Skipped too when no test of the machine uses the network
        (Test-SbaVmNeedsNetwork, 24/11/2026): the lab stays as it is, a card
        on a network it does not map is not connected, and the heartbeat says
        the same either way. Only on a lab that is safe to start as it is:
        isolated VLANs (multi-host) and masquerade networks are still checked.

        Every step is written to the machine's step log as it starts and as it
        ends (-StepLog), so the run dock shows a long rewrite while it runs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Queue,
        [Parameter(Mandatory)]$Assignment,
        [int]$RunId,
        [string]$CorrelationId,
        $StepLog,
        # Machines started with it (its dependencies): their networks are
        # mapped too, each with its own guest's gateway, as a sandbox does.
        [AllowEmptyCollection()][object[]]$Dependencies = @()
    )
    $name = [string]$Assignment.Name
    $log = $(if ($StepLog) { $StepLog } else { New-SbaStepLog -RunId $RunId -VmId ([int]$Assignment.VmId) })
    $srcText = @{ guest = 'VMware Tools'; lab = 'the lab, from an earlier machine'; subnet = 'a free address in the subnet' }
    $netText = { param($list) (@($list | ForEach-Object { '{0} {1}/{2} (gateway from {3})' -f $_.Production, $_.Gateway, (ConvertTo-SbaPrefixLength -Mask ([string]$_.Mask)), $srcText[[string]$_.Source] }) -join '; ') }
    $mapText = { param($list) (@($list | ForEach-Object {
                    $v = $(if ($null -ne $_.Vlan -and [int]$_.Vlan -gt 0) { ', VLAN {0}' -f $_.Vlan } else { '' })
                    '{0} -> isolated copy{1}, gateway {2}/{3}, masquerade {4}' -f $_.Production, $v, $_.Gateway, (ConvertTo-SbaPrefixLength -Mask ([string]$_.Mask)), $_.Masquerade }) -join '; ') }
    $finish = { param($note) $log.Note = $note; Save-SbaStepLog -Log $log }
    # What the lab held before a rewrite and what the rewrite changed
    # (08/11/2026): the run, its mail and its report say where the lab was
    # and what this tool did to it, network by network, not only the result.
    $arrow = ' ' + [char]0x2192 + ' '
    $cidr = { param($n) $p = ''; try { if ($n.Mask) { $p = '/' + (ConvertTo-SbaPrefixLength -Mask ([string]$n.Mask)) } } catch {}; '{0}{1}' -f $(if ($n.Gateway) { $n.Gateway } else { 'none' }), $p }
    $vlanOf = { param($n) if ($null -ne $n.Vlan -and [string]$n.Vlan -ne '' -and [int]$n.Vlan -gt 0) { 'VLAN ' + $n.Vlan } else { 'no VLAN' } }
    $oneText = { param($n) '{0}, gateway {1}, masquerade {2}' -f (& $vlanOf $n), (& $cidr $n), $(if ($n.Masquerade) { $n.Masquerade } else { 'none' }) }
    $heldText = { param($list)
        $l = @($list | Where-Object { $_ -and $_.Production })
        if (-not $l.Count) { 'no networks mapped' } else { (@($l | ForEach-Object { '{0}{1}{2}' -f $_.Production, $arrow, (& $oneText $_) }) -join '; ') } }
    $diffLines = { param($before, $after)
        $key = { param($n) ([string]$n.Production).ToLowerInvariant() }
        $b = [ordered]@{}; foreach ($n in @($before)) { if ($n -and $n.Production) { $b[(& $key $n)] = $n } }
        $seen = @{}
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($n in @($after)) {
            if (-not $n -or -not $n.Production) { continue }
            $seen[(& $key $n)] = $true
            $o = $b[(& $key $n)]
            if (-not $o) { [void]$lines.Add(('{0}: added ({1})' -f $n.Production, (& $oneText $n))); continue }
            $ch = @()
            if ((& $vlanOf $o) -ne (& $vlanOf $n)) { $ch += ('{0}{1}{2}' -f (& $vlanOf $o), $arrow, (& $vlanOf $n)) }
            if ((& $cidr $o) -ne (& $cidr $n)) { $ch += ('gateway {0}{1}{2}' -f (& $cidr $o), $arrow, (& $cidr $n)) }
            if ([string]$o.Masquerade -ne [string]$n.Masquerade) { $ch += ('masquerade {0}{1}{2}' -f $o.Masquerade, $arrow, $n.Masquerade) }
            [void]$lines.Add($(if ($ch.Count) { '{0}: {1}' -f $n.Production, ($ch -join ', ') } else { '{0}: unchanged ({1})' -f $n.Production, (& $oneText $n) }))
        }
        foreach ($k in $b.Keys) { if (-not $seen.ContainsKey($k)) { [void]$lines.Add(('{0}: removed (was {1})' -f $b[$k].Production, (& $oneText $b[$k]))) } }
        return ,$lines.ToArray()
    }

    # Whether any test of this machine goes over the network at all.
    $role = $(if ($Assignment.PSObject.Properties['Role']) { $Assignment.Role } else { $null })
    $needNet = Test-SbaVmNeedsNetwork -VmId ([int]$Assignment.VmId) -Role $role -Dependencies @($Dependencies).Count
    $avoid = @(Get-SbaMasqueradeAvoid -ExceptLabId ([int]$Assignment.LabId))
    $masqClear = Test-SbaLabMasqueradeClear -Current @($Queue.LabNetworks) -Avoid $avoid
    $probeVlans = {
        try {
            Resolve-SbaMultiHostVlans -LabId ([int]$Queue.LabId) -VbrLabId ([string]$Queue.VbrLabId) -LabName ([string]$Queue.LabName) `
                -VcHost $(if ($Queue.LabVCenter) { [string]$Queue.LabVCenter } else { [string]$Assignment.VCenter }) -CorrelationId $CorrelationId
        } catch { [pscustomobject]@{ Reason = $_.Exception.Message.TrimEnd('.'); Clean = $false } }
    }
    # Whether the lab may start on what it holds now. One whose mapping is
    # not known (a rewrite that failed half-way empties it) may not.
    $mayLeave = {
        if ($needNet -or -not @($Queue.LabNetworks | Where-Object { $_ }).Count) { return $false }
        $vp = & $probeVlans
        return [bool]((-not $vp) -or ((-not $vp.Reason) -and $vp.Clean))
    }
    # $Nets: the machine's networks, $null when they could not be read.
    $leaveAsIs = { param($Nets)
        $held = @($Queue.LabNetworks | Where-Object { $_ } | ForEach-Object { ([string]$_.Production).ToLowerInvariant() })
        $notMapped = @(@($Nets) | Where-Object { $_ -and $held -notcontains ([string]$_.Network).ToLowerInvariant() } | ForEach-Object { [string]$_.Network })
        $cards = $(if ($null -eq $Nets) { 'A card on a network the lab does not map is not connected.' }
                   elseif ($notMapped.Count) { 'Not connected, because the lab does not map it: {0}.' -f ($notMapped -join ', ') }
                   else { 'The lab maps every network the machine is on, with other addressing.' })
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Dynamic lab left as it is: no test of this machine uses the network' `
            -Context @{ lab = $Queue.LabName; vm = $name; notConnected = ($notMapped -join ', ') }
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'Left the lab''s networks as they were: no test needs them' -Status 'Skipped' `
            -Detail ("The ping test is off and the machine has no application test, so no test goes over the network. {0}`nThe lab holds: {1}." -f $cards, (& $heldText @($Queue.LabNetworks)))
        & $finish 'Lab networks: left as they were; the ping test is off and there is no application test, so no test needs them.'
    }

    $read = Start-SbaStep -Log $log -Phase 'prepare' -Title 'Reading the machine''s networks from vCenter and VMware Tools'
    $vmNets = $null
    try {
        $vmNets = Get-SbaVcVmNetworks -MoRef ([string]$Assignment.MoRef) -VcHost ([string]$Assignment.VCenter) -CorrelationId $CorrelationId
    } catch {
        $readError = $_.Exception.Message
        $why = ('Dynamic lab {0}: the machine''s networks could not be read from vCenter ({1}).' -f $Queue.LabName, $readError.TrimEnd('.'))
        if ($masqClear -and (& $mayLeave)) {
            Complete-SbaStep -Log $log -Step $read -Status 'Warning' -Title 'Could not read the machine''s networks; no test needs them' -Detail $readError
            & $leaveAsIs $null
            return $null
        }
        Complete-SbaStep -Log $log -Step $read -Status 'Failed' -Title 'Could not read the machine''s networks' -Detail $_.Exception.Message
        & $finish $why
        return $why
    }
    # The copy boots from the backup: the lab maps the networks its restore
    # point recorded (Use-SbaBackupNetworks).
    $movedText = Use-SbaBackupNetworks -VmId ([int]$Assignment.VmId) -VmNetworks $vmNets -Name $name -CorrelationId $CorrelationId
    # Each network's production VLAN, for the isolated network and the step
    # log. Never fatal: without it the names simply carry no VLAN.
    try {
        $vc = $(if ($Queue.LabVCenter) { [string]$Queue.LabVCenter } else { [string]$Assignment.VCenter })
        $vl = Get-SbaVcNetworkVlans -VcHost $vc -SourceVcHost ([string]$Assignment.VCenter) -HostMoRef ([string]$Queue.HostMoRef) -Networks @($vmNets.Networks) -CorrelationId $CorrelationId
        foreach ($n in @($vmNets.Networks)) { $n.Vlan = $vl[([string]$n.Network).ToLowerInvariant()] }
    } catch {}
    # Its dependencies' networks, merged in: a network the machine is not on
    # is added with the dependency's own default gateway (the same merge
    # Build-SbaSandbox does). One whose networks cannot be read stops the
    # machine -- a DC on an unmapped network boots and is unreachable.
    if (@($Dependencies).Count) {
        $merged = [System.Collections.Generic.List[object]]::new()
        $keys = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($n in @($vmNets.Networks)) { [void]$merged.Add($n); [void]$keys.Add(([string]$n.Network).ToLowerInvariant()) }
        foreach ($d in @($Dependencies)) {
            $dn = $null
            try { $dn = Get-SbaVcVmNetworks -MoRef ([string]$d.MoRef) -VcHost ([string]$d.VCenter) -CorrelationId $CorrelationId }
            catch {
                $why = ('Dynamic lab {0}: the networks of {1}, started with this machine, could not be read from vCenter ({2}).' -f $Queue.LabName, $d.Name, $_.Exception.Message.TrimEnd('.'))
                Complete-SbaStep -Log $log -Step $read -Status 'Failed' -Title ('Could not read the networks of {0}' -f $d.Name) -Detail $_.Exception.Message
                & $finish $why
                return $why
            }
            $dMoved = Use-SbaBackupNetworks -VmId ([int]$d.VmId) -VmNetworks $dn -Name ([string]$d.Name) -CorrelationId $CorrelationId
            if ($dMoved) { Add-SbaStep -Log $log -Phase 'prepare' -Title ('The backup has {0} on other networks' -f $d.Name) -Detail $dMoved }
            try {
                $vc2 = $(if ($Queue.LabVCenter) { [string]$Queue.LabVCenter } else { [string]$d.VCenter })
                $vl2 = Get-SbaVcNetworkVlans -VcHost $vc2 -SourceVcHost ([string]$d.VCenter) -HostMoRef ([string]$Queue.HostMoRef) -Networks @($dn.Networks) -CorrelationId $CorrelationId
                foreach ($n in @($dn.Networks)) { $n.Vlan = $vl2[([string]$n.Network).ToLowerInvariant()] }
            } catch {}
            foreach ($n in @($dn.Networks)) {
                $k = ([string]$n.Network).ToLowerInvariant()
                if ($keys.Contains($k)) { continue }
                [void]$keys.Add($k)
                $n | Add-Member -NotePropertyName DefaultGateway -NotePropertyValue ([string]$dn.Gateway) -Force
                [void]$merged.Add($n)
            }
        }
        $vmNets | Add-Member -NotePropertyName Networks -NotePropertyValue $merged.ToArray() -Force
    }
    $vlanText = { param($v) if ($null -eq $v) { '' } elseif ([int]$v -eq 0) { ', no VLAN' } else { ', VLAN {0}' -f $v } }
    $seenText = (@($vmNets.Networks | ForEach-Object { if ($_.Ip) { '{0} {1}/{2}{3}' -f $_.Network, $_.Ip, $_.Prefix, (& $vlanText $_.Vlan) } else { '{0} (no address reported{1})' -f $_.Network, (& $vlanText $_.Vlan) } }) -join '; ')
    if ($vmNets.Gateway) { $seenText += ('; default gateway {0}' -f $vmNets.Gateway) }
    $plan = Get-SbaDynamicLabMapping -VmNetworks $vmNets -LabName ([string]$Queue.LabName) -CurrentNetworks @($Queue.LabNetworks) -Avoid $avoid
    $nCards = @($vmNets.Networks).Count
    # Off in production, so Tools has no address to give. The lab is left as
    # it is and the machine boots with the unmapped cards unconnected: only
    # the heartbeat is tested (New-SbaVeeamAppGroupVms), which no network can
    # fake. Never for a machine that is on -- there a missing address means
    # Tools is not running, and that is the machine's to fix.
    $off = ([string]$vmNets.PowerState) -and ([string]$vmNets.PowerState) -ne 'POWERED_ON'
    $noNet = $plan.Reason -and [string]$plan.Code -eq 'NoAddress' -and $off -and [bool](Get-SbaSetting -Key 'test.poweredOffWithoutNetwork')
    # No test needs the network and the lab does not already serve it: left
    # as it is. Not for a machine that is off while booting those without
    # network is switched off (test.poweredOffWithoutNetwork).
    $leave = $false
    $offRefused = $plan.Reason -and [string]$plan.Code -eq 'NoAddress' -and $off -and -not $noNet
    if (-not $needNet -and -not $noNet -and -not $offRefused -and
        ($plan.Reason -or (@($plan.Networks).Count -and -not (Test-SbaLabMappingMatches -Current @($Queue.LabNetworks) -Desired @($plan.Networks))))) {
        $leave = [bool](& $mayLeave)
    }
    Complete-SbaStep -Log $log -Step $read -Status $(if ($plan.Reason -and -not $noNet -and -not $leave) { 'Failed' } else { 'Succeeded' }) `
        -Title $(if ($nCards -eq 1) { 'Read the machine''s network' } else { 'Read the machine''s {0} networks' -f $nCards }) `
        -Detail $(if ($seenText) { $seenText } else { 'No network card on a port group.' })
    if ($movedText) { Add-SbaStep -Log $log -Phase 'prepare' -Title 'The backup has the machine on other networks' -Detail $movedText }
    if ($leave -and $masqClear) {
        & $leaveAsIs @($vmNets.Networks)
        return $null
    }
    # The note of a machine that has no use for the network, when the lab
    # still had to be moved off a masquerade range in use.
    $noteAfter = ''
    if ($noNet) {
        # The lab starts on what it holds; a multi-host lab only on VLANs
        # reserved for it (Resolve-SbaMultiHostVlans).
        $probe = & $probeVlans
        if ($probe -and ($probe.Reason -or -not $probe.Clean)) {
            $why = ('Dynamic lab {0}: {1}.' -f $Queue.LabName, $(if ($probe.Reason) { [string]$probe.Reason } else { 'it holds an isolated network that is not safe to use (on a VLAN not reserved for it, or a port group with static binding), and a machine that is off in production gives no network to rewrite it for' }))
            Add-SbaStep -Log $log -Phase 'prepare' -Title 'The lab''s isolated VLANs are not safe to use' -Detail $why -Status 'Failed'
            & $finish $why
            return $why
        }
        $Assignment | Add-Member -NotePropertyName NoNetwork -NotePropertyValue $true -Force
        $state = $(if ([string]$vmNets.PowerState -eq 'SUSPENDED') { 'suspended' } else { 'powered off' })
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'Machine is off in production; booting it without network, heartbeat only' -Context @{ lab = $Queue.LabName; vm = $name; power = [string]$vmNets.PowerState }
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'Booting without network: the machine is off in production' `
            -Detail ('The production machine is {0}, so VMware Tools reports no address and the lab cannot be set up for its networks. It boots with those cards not connected and only the heartbeat is tested: no ping, no application test. {1}' -f $state, $(if ($masqClear) { 'The lab''s networks are left as they were.' } else { 'The lab keeps its networks, on other masquerade ranges.' })) -Status 'Skipped'
        $noteAfter = ('No network: the production machine is {0}, so it was booted with its cards not connected and only the heartbeat was tested.' -f $state)
        if ($masqClear) {
            & $finish $noteAfter
            return $null
        }
    }
    $noCard = -not $plan.Reason -and @($plan.Networks).Count -eq 0
    if (-not $masqClear -and ($noNet -or $leave -or $noCard)) {
        # The lab would do as it is, but one of its masquerade networks
        # overlaps a range in use, and starting it would cut this server off
        # from that range. The lab's OWN networks are rewritten onto free
        # ranges; the machine's are not added, nothing here needs them.
        $plan = Get-SbaDynamicLabMapping -LabName ([string]$Queue.LabName) -CurrentNetworks @($Queue.LabNetworks) -Avoid $avoid `
                    -VmNetworks ([pscustomobject]@{ Gateway = ''; Networks = @($Queue.LabNetworks | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ Network = [string]$_.Production; Ip = ''; Prefix = 0; Vlan = $_.Vlan } }) })
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'The lab''s masquerade networks overlap a network in use' `
            -Detail 'While the lab runs this server would lose that network, so the lab''s own networks are moved to free masquerade ranges first. This machine''s networks are not added: no test needs them.'
        if (-not $noteAfter) {
            $noteAfter = $(if ($noCard) { 'The machine has no network card on a port group; the lab was only moved to free masquerade ranges.' }
                           else { 'No test of this machine needs the network: the ping test is off and there is no application test. The lab was only moved to free masquerade ranges.' })
        }
    }
    if ($plan.Reason) {
        $why = ('Dynamic lab {0}: {1}.' -f $Queue.LabName, ([string]$plan.Reason).TrimEnd('.'))
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'Could not set the lab up for this machine' -Detail ([string]$plan.Reason) -Status 'Failed'
        & $finish $why
        return $why
    }
    $want = @($plan.Networks)
    # A multi-host lab takes only the VLANs reserved for it, checked against
    # its distributed switch before every machine (Resolve-SbaMultiHostVlans).
    $mh = $null
    try {
        $mh = Resolve-SbaMultiHostVlans -LabId ([int]$Queue.LabId) -VbrLabId ([string]$Queue.VbrLabId) -LabName ([string]$Queue.LabName) `
                -VcHost $(if ($Queue.LabVCenter) { [string]$Queue.LabVCenter } else { [string]$Assignment.VCenter }) -Networks $want -CorrelationId $CorrelationId
    } catch {
        $why = ('Dynamic lab {0}: it could not be checked whether its isolated VLANs are free ({1}).' -f $Queue.LabName, $_.Exception.Message.TrimEnd('.'))
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'Could not check the lab''s isolated VLANs' -Detail $_.Exception.Message -Status 'Failed'
        & $finish $why
        return $why
    }
    if ($mh -and $mh.Reason) {
        $why = ('Dynamic lab {0}: {1}.' -f $Queue.LabName, ([string]$mh.Reason).TrimEnd('.'))
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Multi-host lab refused: its isolated VLANs are not safe to use' `
            -Context @{ lab = $Queue.LabName; vm = $name; reason = [string]$mh.Reason }
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'The lab''s isolated VLANs are not safe to use' -Detail ([string]$mh.Reason) -Status 'Failed'
        & $finish $why
        return $why
    }
    if ($mh) { Add-SbaStep -Log $log -Phase 'prepare' -Title 'Checked the lab''s isolated VLANs' -Detail ([string]$mh.Text) }
    # A mapping held on a VLAN the lab has not reserved (0 included) is
    # rewritten, never reused.
    $mhClean = (-not $mh) -or [bool]$mh.Clean
    if ($want.Count -eq 0) {
        # Not rewritten, so a multi-host lab starts on whatever it holds;
        # never on an isolated network whose VLAN was not reserved for it.
        if (-not $mhClean) {
            $why = ('Dynamic lab {0}: it holds an isolated network that is not safe to use (on a VLAN not reserved for it, or a port group with static binding), and the machine has no network to rewrite it for.' -f $Queue.LabName)
            Add-SbaStep -Log $log -Phase 'prepare' -Title 'The lab''s isolated VLANs are not safe to use' -Detail $why -Status 'Failed'
            & $finish $why
            return $why
        }
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'Dynamic lab left as it is: the machine has no network card on a port group' -Context @{ lab = $Queue.LabName; vm = $name }
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'Left the lab''s networks as they were' -Detail 'The machine has no network card on a port group.'
        & $finish 'Lab networks: left as they were; the machine has no network card on a port group.'
        return $null
    }
    $ctx =@{ lab = $Queue.LabName; vm = $name; networks = (@($want | ForEach-Object { '{0} {1}/{2} ({3})' -f $_.Production, $_.Gateway, $_.Mask, $_.Source }) -join '; ') }
    if ($mhClean -and (Test-SbaLabMappingMatches -Current @($Queue.LabNetworks) -Desired $want -Avoid $avoid)) {
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Dynamic lab already maps this machine''s networks' -Context $ctx
        Add-SbaStep -Log $log -Phase 'prepare' -Title 'The lab already maps these networks' `
            -Detail ("Needed: {0}.`nThe lab holds: {1}.`nNothing changed, which saves the lab's reconfiguration." -f (& $netText $want), (& $heldText @($Queue.LabNetworks)))
        & $finish ('Lab networks: {0}. Already set; nothing changed.' -f (& $netText $want))
        return $null
    }

    $last = $null
    try { $last = Get-SbaLastLabRewriteSeconds -LabId ([int]$Queue.LabId) } catch {}
    $hint = $(if ($last) { 'Veeam reconfigures the lab and its proxy appliance; last time on this lab it took {0}.' -f (Format-SbaDuration -Seconds $last) }
              else { 'Veeam reconfigures the lab and its proxy appliance; this usually takes a few minutes.' })
    $before = @($Queue.LabNetworks)
    $heldBefore = & $heldText $before
    $rw = Start-SbaStep -Log $log -Phase 'prepare' -Title 'Rewriting the lab''s networks for this machine' `
            -Detail ("The lab holds: {0}.`nSetting: {1}.`n{2}" -f $heldBefore, (& $mapText $want), $hint)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $after = $null
    if ($mh) {
        try { Initialize-SbaMultiHostPortgroups -Resolved $mh -LabName ([string]$Queue.LabName) -Networks $want -CorrelationId $CorrelationId }
        catch {
            $why = ('Dynamic lab {0}: {1}.' -f $Queue.LabName, $_.Exception.Message.TrimEnd('.'))
            Complete-SbaStep -Log $log -Step $rw -Status 'Failed' -Title 'Could not prepare the lab''s isolated networks' -Detail $_.Exception.Message
            & $finish $why
            return $why
        }
    }
    try {
        $after = @(Set-SbaVeeamLabNetworks -VbrLabId ([string]$Queue.VbrLabId) -Networks $want -CorrelationId $CorrelationId)
    } catch {
        # Veeam may have applied part of the edit before failing (a timeout
        # mid-way), so the cached mapping is no longer known to be true. Empty
        # it: the next machine then rewrites instead of "Already set".
        $Queue.LabNetworks = @()
        $said = [string]$_.Exception.Message
        $script:SbaLastLabFault = $(if ($said -match $script:SbaLabNotLabPattern) { '' } elseif ($said -match $script:SbaLabHostOnlyPattern) { 'move' }
                                    elseif ($said -match $script:SbaLabLostPattern) { 'fatal' } else { 'lab' })
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Dynamic lab could not be re-mapped' `
            -Context ($ctx + @{ error = $_.Exception.Message })
        $why = ('Dynamic lab {0}: the network mapping could not be changed for this machine ({1})' -f $Queue.LabName, $_.Exception.Message.TrimEnd('.'))
        Complete-SbaStep -Log $log -Step $rw -Status 'Failed' -Title 'Could not rewrite the lab''s networks' `
            -Detail ("{0}`nThe lab held before: {1}. Veeam may have applied part of the change." -f $_.Exception.Message, $heldBefore)
        & $finish $why
        return $why
    }
    $sw.Stop()
    $secs = [int]$sw.Elapsed.TotalSeconds
    # Whatever happened, the lab now holds $after; the next machine compares
    # against that, and the Virtual Labs page shows it.
    $Queue.LabNetworks = $after
    try {
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET networks_json = @j, masquerade_net = @m WHERE id = @id;' -Params @{
            j = (ConvertTo-Json -InputObject @($after) -Depth 4 -Compress)
            m = $(if ($after.Count) { [string]$after[0].Masquerade } else { $null })
            id = [int]$Queue.LabId })
    } catch {}
    $vlanOff = @($(if ($mh) { $after | Where-Object { $_ -and @($mh.Vlans) -notcontains [int]$_.Vlan } }))
    if ($vlanOff.Count) {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Multi-host lab reads back with a VLAN not reserved for it' `
            -Context ($ctx + @{ vlans = (@($after | ForEach-Object { '{0}={1}' -f $_.Isolated, $_.Vlan }) -join '; ') })
        $why = ('Dynamic lab {0}: after the rewrite its isolated network {1} is on VLAN {2}, which is not reserved for the lab, so this machine was not started.' -f $Queue.LabName, $vlanOff[0].Isolated, $vlanOff[0].Vlan)
        Complete-SbaStep -Log $log -Step $rw -Status 'Failed' -Title 'The lab took a VLAN not reserved for it' -Detail $why
        & $finish $why
        return $why
    }
    if (-not (Test-SbaLabMappingMatches -Current $after -Desired $want)) {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Dynamic lab did not take the new mapping' `
            -Context ($ctx + @{ seconds = $secs })
        $script:SbaLastLabFault = 'lab'
        $why = ('Dynamic lab {0}: Veeam accepted the new network mapping but the lab does not hold it afterwards, so this machine was not started.' -f $Queue.LabName)
        Complete-SbaStep -Log $log -Step $rw -Status 'Failed' -Title 'The lab did not take the new networks' `
            -Detail ('Veeam accepted the change ({0}) but the lab reads back differently, so the machine was not started.' -f (Format-SbaDuration -Seconds $secs))
        & $finish $why
        return $why
    }
    if ($mh) { [void](Remove-SbaVcIsolatedPortgroups -VcHost $mh.VcHost -SwitchName $mh.Switch -LabName ([string]$Queue.LabName) -Keep @($after | ForEach-Object { [string]$_.Isolated }) -CorrelationId $CorrelationId) }
    Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Dynamic lab re-mapped for the machine' `
        -Context ($ctx + @{ seconds = $secs })
    $changes = & $diffLines $before $after
    Complete-SbaStep -Log $log -Step $rw -Status 'Succeeded' -Title 'Rewrote the lab''s networks for this machine' `
        -Detail ("{0}`nTook {1}." -f ($changes -join "`n"), (Format-SbaDuration -Seconds $secs))
    Add-SbaStep -Log $log -Phase 'prepare' -Title 'Checked the lab: it maps exactly these networks' `
        -Detail $(if ($noteAfter) { 'Read back from Veeam.' } else { 'Read back from Veeam, so the machine cannot boot with a card on a network the lab does not cover.' })
    # "Rewritten in N s." closes the note: Get-SbaLastLabRewriteSeconds reads it.
    if ($noteAfter) { & $finish $noteAfter; return $null }
    & $finish ('Lab networks changed: {0}. Rewritten in {1} s.' -f ($changes -join '; '), $secs)
    return $null
}

function Start-SbaLabQueueNext {
    <#
    .SYNOPSIS
        Hands the next machine in a lab's queue to Veeam. Internal to a run.
    .DESCRIPTION
        One machine, one application group, one SureBackup session. Section 4
        of Invoke-SbaRunCycle records why it has to be that way.

        Returns $true when a machine was handed over and $false when the queue
        is exhausted. A machine that cannot be prepared is recorded as Skipped
        and the next one is tried in its place, so an unpreparable machine
        costs no more than a failing one.

        $Queue is mutated in place.

        PrevSessionId is read from Veeam immediately BEFORE the start rather
        than remembered from the previous machine. Get-VBRSureBackupSession
        cannot be asked for "the session I just started" -- only for the
        newest one belonging to a job -- and for the first seconds after a
        start that is still the previous machine's session, already finished.
        Without this guard the poll would read the last machine's verdict,
        record it against this machine, and move on before it had booted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Queue,
        [Parameter(Mandatory)][int]$RunId,
        [string]$CorrelationId
    )

    while ($Queue.Pending.Count -gt 0) {
        $a    = $Queue.Pending.Dequeue()
        $name = [string]$a.Name

        # The machine's own timeline starts here, before Veeam has anything to
        # say: the run dock shows these steps while they happen.
        $log = New-SbaStepLog -RunId $RunId -VmId ([int]$a.VmId)
        # Moved here from another lab: what happened there stays in its list.
        if ($a.PSObject.Properties['PriorSteps']) { foreach ($ps in @($a.PriorSteps)) { if ($ps) { [void]$log.Steps.Add($ps) } } }
        $Queue.StepLog = $log
        $script:SbaLastLabFault = ''
        # The lab refused the machine, not the other way round: it is kept for
        # another lab (Move-SbaRefusedMachines, by the run). $true = this lab
        # is done for the run.
        $refuse = {
            param([string]$m, [string]$fault)
            [void]$Queue.Refused.Add([pscustomobject]@{ Assignment = $a; Reason = $m; Steps = @($log.Steps.ToArray()) })
            if ($fault -eq 'move') { return $false }
            $Queue.LabFaults = [int]$Queue.LabFaults + 1
            if ($fault -eq 'fatal' -or $Queue.LabFaults -ge 2) { $Queue.Tripped = $true }
            return [bool]$Queue.Tripped
        }
        try { [void](Invoke-SbaDbNonQuery -Sql "UPDATE run_vm SET state = 'Preparing' WHERE run_id = @r AND vm_id = @v AND state = 'Planned';" -Params @{ r = $RunId; v = [int]$a.VmId }) } catch {}

        # The machines started with it, deepest first (Get-SbaPlacementPlan).
        # Helpers only: they share its group and its session, and nothing
        # about them is recorded as verified.
        $deps = @($(if ($a.PSObject.Properties['Deps']) { @($a.Deps | Where-Object { $_ }) } else { @() }))
        $depNames = @($deps | ForEach-Object { [string]$_.Name })
        $notVerified = {
            param([string]$m)
            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $m; r = $RunId; v = [int]$a.VmId })
        }
        if ($deps.Count) {
            Add-SbaStep -Log $log -Phase 'prepare' -Title ('Started with {0}' -f ($depNames -join ', ')) `
                -Detail ('Boot order in the lab: {0}. {1} booted first and must come up before {2} starts; {3}.' -f `
                            (@($depNames + @($name)) -join ' -> '), ($depNames -join ', '), $name, $(if ($deps.Count -eq 1) { 'it is only a helper and is not verified itself' } else { 'they are only helpers and are not verified themselves' }))
        }

        # Another SureBackup job holding the lab -- a customer's own, or ours
        # from another copy -- would have Veeam refuse the start with "Virtual
        # lab is in use by job ...", machine after machine, each one prepared
        # and re-mapped for nothing. Given up once instead: this machine and
        # the rest of the lab's queue are NotVerified and stay in the pool.
        $busyStep = Start-SbaStep -Log $log -Phase 'prepare' -Title 'Checking no other SureBackup job is using the lab'
        $busyJob = $null
        try { $busyJob = Get-SbaVeeamLabBusyJob -VbrLabId ([string]$Queue.VbrLabId) -CorrelationId $CorrelationId } catch {}
        if ($busyJob) {
            $busy = ('Lab busy: SureBackup job "{0}" is running in lab {1}, and Veeam lets only one job use a lab at a time. Not started; the machine stays in the pool for the next run.' -f $busyJob, $Queue.LabName)
            Complete-SbaStep -Log $log -Step $busyStep -Status 'Failed' -Title 'The lab is busy' -Detail $busy
            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $busy; r = $RunId; v = [int]$a.VmId })
            while ($Queue.Pending.Count -gt 0) {
                $p = $Queue.Pending.Dequeue()
                [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v AND state = 'Planned';
'@ -Params @{ m = $busy; r = $RunId; v = [int]$p.VmId })
                try { Add-SbaStep -Log (New-SbaStepLog -RunId $RunId -VmId ([int]$p.VmId)) -Phase 'prepare' -Title 'The lab is busy' -Detail $busy -Status 'Failed' } catch {}
            }
            Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Lab busy with another SureBackup job; its queue is left for the next run' `
                -Context @{ lab = $Queue.LabName; job = $busyJob; vm = $name }
            return $false
        }
        Complete-SbaStep -Log $log -Step $busyStep -Title 'No other SureBackup job is using the lab'

        # The backup is published to the lab by the vPower NFS service on its
        # repository's mount server; with that server's Veeam components out
        # of date the boot fails at Publishing, machine after machine (VBR-01,
        # 16/10/2026). Not the machine's fault: NotVerified, first next run.
        $repoName = $(if ($a.PSObject.Properties['RepositoryName']) { [string](Get-SbaOrElse $a.RepositoryName '') } else { '' })
        # Its dependencies' backups are published the same way, possibly from
        # other repositories.
        $repoNames = @(@($repoName) + @($deps | ForEach-Object { if ($_.PSObject.Properties['RepositoryName']) { [string]$_.RepositoryName } }) |
                        Where-Object { $_ } | Select-Object -Unique)
        if ($repoNames.Count) {
            $mntStep = Start-SbaStep -Log $log -Phase 'prepare' -Title 'Checking the backup''s mount server is up to date'
            $mnt = $null
            foreach ($rn in $repoNames) {
                try { $mnt = Get-SbaVeeamMountServerProblem -RepositoryName $rn -CorrelationId $CorrelationId } catch {}
                if ($mnt) { break }
            }
            if ($mnt) {
                Complete-SbaStep -Log $log -Step $mntStep -Status 'Failed' -Title 'The backup''s mount server needs an upgrade' -Detail $mnt
                [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $mnt; r = $RunId; v = [int]$a.VmId })
                continue
            }
            Complete-SbaStep -Log $log -Step $mntStep -Title 'The backup''s mount server is up to date'
        }

        # Room on the host, measured now. A machine that does not fit is not
        # started: NotVerified, back to the pool, and the next machine in the
        # queue -- perhaps a smaller one -- is tried in its place.
        $capacity = $null
        $capStep = Start-SbaStep -Log $log -Phase 'prepare' -Title 'Checking the lab''s host has room for the machine'
        $script:SbaLastCapacityPass = $null
        $needMib = 0
        try {
            $needMib = Get-SbaVmMemoryNeedMib -MemoryMib ([int64](Get-SbaOrElse $a.MemoryMib 0)) -VmId ([int]$a.VmId)
            # The whole group is powered on at once.
            foreach ($d in $deps) {
                try { $needMib += Get-SbaVmMemoryNeedMib -MemoryMib ([int64](Get-SbaOrElse $d.MemoryMib 0)) -VmId ([int]$d.VmId) } catch {}
            }
            if ($needMib -gt 0) { $capacity = Test-SbaHostMemoryHeadroom -LabId ([int]$Queue.LabId) -NeedMib $needMib -VmName $name -CorrelationId $CorrelationId }
        } catch {}
        $gbText = { param($x) '{0:N1} GB' -f ($x / 1024.0) }
        if ($capacity) {
            Complete-SbaStep -Log $log -Step $capStep -Status 'Failed' -Title $(if ($script:SbaLastLabFault) { 'The lab''s host takes no machine' } else { 'Not enough room on the lab''s host' }) -Detail $capacity
        } elseif ($script:SbaLastCapacityPass) {
            $cp = $script:SbaLastCapacityPass
            Complete-SbaStep -Log $log -Step $capStep -Title 'The lab''s host has room for the machine' `
                -Detail ('Needs {0} of memory; host {1} has {2} free under its {3}% ceiling.' -f (& $gbText $cp.NeedMib), $cp.Host, (& $gbText ([Math]::Max(0, $cp.FreeMib))), $cp.CeilingPct)
        } else {
            Complete-SbaStep -Log $log -Step $capStep -Title 'Host room not measured' `
                -Detail $(if ($needMib -gt 0) { 'vCenter could not report the host''s memory, so only the lab''s own limits apply.' } else { 'The machine''s memory size is not known, so only the lab''s own limits apply.' })
        }
        if ($capacity -and $script:SbaLastLabFault) {
            if (& $refuse $capacity $script:SbaLastLabFault) { return $false }
            continue
        }
        if ($capacity) {
            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $capacity; r = $RunId; v = [int]$a.VmId })
            continue
        }

        # A dynamic lab is re-mapped to this machine's networks first. When
        # that cannot be done -- networks unreadable, a gateway unknown, the
        # lab busy, Veeam not taking the edit -- the machine is not booted on
        # a lab that does not fit it: a wrong mapping still passes a
        # heartbeat-only test with the NIC disconnected.
        if ($Queue.Dynamic) {
            $why = Sync-SbaDynamicLabForVm -Queue $Queue -Assignment $a -RunId $RunId -CorrelationId $CorrelationId -StepLog $log -Dependencies $deps
            if ($why -and $script:SbaLastLabFault) {
                if (& $refuse $why $script:SbaLastLabFault) { return $false }
                continue
            }
            if ($why) {
                [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $why; r = $RunId; v = [int]$a.VmId })
                continue
            }
        }

        $jobStep = $null
        try {
            $jobStep = Start-SbaStep -Log $log -Phase 'prepare' -Title 'Preparing the SureBackup job' `
                -Detail $(if ($deps.Count) { ('An application group with {0} first and this machine last, each booted from its newest restore point, and a SureBackup job on the lab.' -f ($depNames -join ', ')) }
                          else { 'An application group with this machine alone, booted from its newest restore point, and a SureBackup job on the lab.' })
            # Dependencies first, deepest first, this machine last: Veeam
            # powers a group on in order and stops at the first member that
            # fails, so a DC that does not come up keeps the machine off.
            # With pictures on, the machine stays up long enough after its ping
            # to reach its sign-in screen; its own setting counts when longer.
            $hold = 0; $initSec = 0; $bootSec = 600
            try { $bootSec = [int](Get-SbaVmTestSettings -VmId ([int]$a.VmId)).Effective['test.maxBootTimeSec'] } catch {}
            try { if ([bool](Get-SbaSetting -Key 'screens.enabled')) { $hold = [Math]::Max(0, [Math]::Min(600, [int](Get-SbaSetting -Key 'screens.holdSec'))) } } catch {}
            try { $initSec = [Math]::Max($hold, [int](Get-SbaVmTestSettings -VmId ([int]$a.VmId)).Effective['test.appInitTimeoutSec']) } catch {}
            $Queue.ShotEnd = $initSec
            $built = New-SbaVeeamAppGroupVms -Assignments (@($deps) + @($a)) -HoldSec $hold -CorrelationId $CorrelationId
            # A dependency that cannot be prepared: the machine is not booted
            # alone in its place, which is the result the operator asked to
            # avoid. NotVerified, back to the pool, the dependency named.
            $depGone = @(@($built.Unresolved) | Where-Object { $u = $_; @($deps | Where-Object { [string]$_.MoRef -eq [string]$u.MoRef -and [string]$_.Name -eq [string]$u.Name }).Count })
            if ($depGone.Count) {
                $dw = ('{0} was not verified: {1}, started with it, could not be prepared ({2}).' -f $name, $depGone[0].Name, ([string]$depGone[0].Reason).TrimEnd('.'))
                Complete-SbaStep -Log $log -Step $jobStep -Status 'Failed' -Title ('Could not prepare {0}' -f $depGone[0].Name) -Detail ([string]$depGone[0].Reason)
                & $notVerified $dw
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Dependency could not be prepared; machine not started' `
                    -Context @{ lab = $Queue.LabName; vm = $name; dependency = [string]$depGone[0].Name; reason = [string]$depGone[0].Reason }
                continue
            }
            if (@($built.Vms).Count -le $deps.Count) {
                $why = 'This machine could not be prepared for verification.'
                foreach ($u in @($built.Unresolved)) { if ($u.Reason) { $why = [string]$u.Reason } }
                throw $why
            }

            # The lab's group and job are rewritten for every machine. Both
            # calls re-read what they wrote, so this is also how the run gets
            # a job object that is known to point at the group it just built
            # -- cheaper than trusting a job object cached from the machine
            # before it.
            $agInfo  = Set-SbaVeeamRotationAppGroup -LabName $Queue.LabName -Vms $built.Vms `
                            -CorrelationId $CorrelationId
            # The name Veeam wrote into the group, not the one from the plan:
            # it is what the job will be named after and what Veeam reports
            # back, so the two cannot disagree.
            # This machine is the LAST member: its dependencies come before it.
            $memberName = ''
            try { $memberName = [string](@($built.Vms)[-1].Name) } catch {}

            # Malware and YARA scans the licence does not cover are left out
            # of the job and said so, rather than failing the machine.
            $skipScans = $false
            try {
                $eff = (Get-SbaVmTestSettings -VmId ([int]$a.VmId)).Effective
                if ([bool]$eff['verify.malwareScan'] -or [bool]$eff['verify.yaraScan']) {
                    if ($null -eq $script:SbaRunScanLicense) { $script:SbaRunScanLicense = Get-SbaScanLicense -CorrelationId $CorrelationId }
                    if ($script:SbaRunScanLicense -and $script:SbaRunScanLicense.Allowed -eq $false) {
                        $skipScans = $true
                        Add-SbaStep -Log $log -Phase 'prepare' -Title 'Left out the malware and YARA scans' -Detail ([string]$script:SbaRunScanLicense.Text) -Status 'Skipped'
                    }
                }
            } catch {}
            $jobInfo = Set-SbaVeeamRotationJob -LabId $Queue.VbrLabId -ApplicationGroup $agInfo.Group `
                            -MachineName $memberName -VmId ([int]$a.VmId) -MaxConcurrentVMs 1 -SkipScans:$skipScans -CorrelationId $CorrelationId
            if (-not $jobInfo.Job) { throw 'The SureBackup job could not be read back after writing it.' }

            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET sb_job_id = @jid, sb_job_name = @jn WHERE id = @id;' `
                        -Params @{ jid = $jobInfo.JobId; jn = $jobInfo.JobName; id = $Queue.LabId })

            $prev = Get-SbaVeeamLatestSession -JobId $jobInfo.JobId -CorrelationId $CorrelationId
            $Queue.PrevSessionId = $(if ($prev) { [string]$prev.Id } else { '' })

            [void](Start-SbaVeeamRotationJob -Job $jobInfo.Job -CorrelationId $CorrelationId)
            $rpText = ''
            try {
                $rpu = [string](Invoke-SbaDbScalar -Sql 'SELECT restore_point_utc FROM run_vm WHERE run_id = @r AND vm_id = @v;' -Params @{ r = $RunId; v = [int]$a.VmId })
                if ($rpu) { $rpText = ' Restore point of ' + ([datetime]$rpu).ToLocalTime().ToString('dd/MM/yyyy HH:mm') + '.' }
            } catch {}
            Complete-SbaStep -Log $log -Step $jobStep -Title 'Started the SureBackup job' `
                -Detail ('Job "{0}" in lab {1}.{2} Veeam takes over from here.' -f $jobInfo.JobName, $Queue.LabName, $rpText)
            try { [void](Invoke-SbaDbNonQuery -Sql "UPDATE run_vm SET state = 'Starting' WHERE run_id = @r AND vm_id = @v AND state = 'Preparing';" -Params @{ r = $RunId; v = [int]$a.VmId }) } catch {}

            $Queue.Job       = $jobInfo.Job
            $Queue.JobId     = $jobInfo.JobId
            $Queue.JobName   = $jobInfo.JobName
            $Queue.Current   = $a
            $Queue.SessionId = ''
            $Queue.StartedAt = Get-Date
            $Queue.Stopping  = $false
            $Queue.LookupFails = 0
            $Queue.LookupFailSince = $null
            $Queue.EmptyTasks  = 0
            # The name Veeam will report, taken from the group that was
            # actually written rather than from the plan.
            $member = @($built.Vms)[-1]
            [void]$Queue.Scheduled.Add([string]$member.Name)
            # Its dependencies are expected in the session too: scheduled, so
            # the end-of-run reconciliation does not report them as machines
            # Veeam verified unasked, and named, so their tasks are told apart
            # from this machine's and their results go to its step log.
            $Queue.DepNames   = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $Queue.DepResults = @{}
            $members = @($built.Vms)
            for ($mi = 0; $mi -lt $members.Count - 1; $mi++) {
                [void]$Queue.Scheduled.Add([string]$members[$mi].Name)
                [void]$Queue.DepNames.Add([string]$members[$mi].Name)
            }
            # Kept separately from Scheduled, which accumulates the whole
            # queue: this is the ONE name the session now starting will
            # report, and it is what tells our machine's task apart from a
            # dependency machine somebody added to the lab's group by hand.
            # Falls back to the plan's name if the group did not name it.
            $Queue.CurrentVeeamName = $(if ([string]$member.Name) { [string]$member.Name } else { $name })
            $Queue.Companions = 0
            $Queue.ProxyNote = $null
            # The picture of this machine's lab copy (Invoke-SbaRunScreenshot).
            $Queue.ShotKind = ''; $Queue.ShotTries = 0; $Queue.ShotCopy = ''; $Queue.ShotStep = 0; $Queue.ShotFast = $false
            $Queue.GuestStep = 0; $Queue.GuestTries = 0; $Queue.BootLimit = $bootSec; $Queue.GuestLast = $null
            $Queue.BootSeen = $false; $Queue.BootNo = 0; $Queue.BootTries = 0; $Queue.BootReadAt = $null; $Queue.BootFast = $false

            Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Machine handed to Veeam' `
                -Context @{ lab = $Queue.LabName; vm = $name; job = $jobInfo.JobName; remaining = $Queue.Pending.Count }
            return $true
        } catch {
            $msg = $_.Exception.Message
            if ($jobStep -and $jobStep.Status -eq 'InProgress') {
                Complete-SbaStep -Log $log -Step $jobStep -Status 'Failed' -Title 'Could not start the SureBackup job' -Detail $msg
            }
            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $msg; r = $RunId; v = [int]$a.VmId })
            Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Machine could not be started; it returns to the pool' `
                -Context @{ lab = $Queue.LabName; vm = $name } -ErrorRecord $_
        }
    }
    return $false
}

function Move-SbaRefusedMachines {
    <#
    .SYNOPSIS
        Gives the machines a lab just refused (Queue.Refused) to other labs.
        Internal to a run. Returns a sentence for the run's notes, or $null.
    .DESCRIPTION
        Before 25/11/2026 a lab Veeam could not rewrite cost the machine its
        turn: Not verified, first next run, and then often on the same lab.
        Now it is placed again by the usual rules, without the labs that
        refused it and those given up, at most twice. One that no lab takes is
        Not verified with both reasons.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Queue,
        [Parameter(Mandatory)]$LabQueues,
        [Parameter(Mandatory)][scriptblock]$NewQueue,
        [Parameter(Mandatory)][int]$RunId,
        [string]$CorrelationId
    )
    $items = @($Queue.Refused.ToArray())
    $Queue.Refused.Clear()
    $said = New-Object System.Collections.Generic.List[string]
    $given = @($LabQueues | Where-Object { $_.Tripped } | ForEach-Object { [int]$_.LabId })
    foreach ($it in $items) {
        $a = $it.Assignment
        $tried = @(@($(if ($a.PSObject.Properties['TriedLabs']) { $a.TriedLabs })) + @([int]$Queue.LabId) | Where-Object { $_ } | Select-Object -Unique)
        $new = $null; $t = $null; $noRoom = 'it was already tried in three'
        if ($tried.Count -lt 3) {
            $noRoom = 'no other is in service'
            $ids = @(@(Get-SbaLabs -EligibleOnly) | ForEach-Object { [int]$_.Id } | Where-Object { $given -notcontains $_ -and $tried -notcontains $_ })
            if ($ids.Count) {
                try {
                    $plan = Get-SbaPlacementPlan -Vms @($a) -OnlyLabIds $ids -CorrelationId $CorrelationId
                    $new = @($plan.Assignments) | Select-Object -First 1
                    if (-not $new -and @($plan.Unplaced).Count) { $noRoom = ([string]@($plan.Unplaced)[0].Reason).TrimEnd('.') }
                } catch { $noRoom = $_.Exception.Message.TrimEnd('.') }
            }
            if ($new) {
                $t = @($LabQueues | Where-Object { [int]$_.LabId -eq [int]$new.LabId }) | Select-Object -First 1
                if (-not $t) {
                    $t = & $NewQueue ([int]$new.LabId)
                    if ($t) { [void]$LabQueues.Add($t) } else { $new = $null; $noRoom = 'its new lab could not be read' }
                }
            }
        }
        $why = ([string]$it.Reason).TrimEnd('.')
        if (-not $new) {
            $m = ('{0}. Not started: no other lab could take it ({1}).' -f $why, $noRoom)
            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $m; r = $RunId; v = [int]$a.VmId })
            Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'A refused machine could not go to another lab' -Context @{ lab = $Queue.LabName; vm = [string]$a.Name; reason = $noRoom }
            continue
        }
        $log = New-SbaStepLog -RunId $RunId -VmId ([int]$a.VmId)
        foreach ($ps in @($it.Steps)) { if ($ps) { [void]$log.Steps.Add($ps) } }
        Add-SbaStep -Log $log -Phase 'prepare' -Title ('Moved to lab ' + $new.LabName) -Detail ($why + '.') -Status 'Warning'
        $new | Add-Member -NotePropertyName TriedLabs -NotePropertyValue $tried -Force
        $new | Add-Member -NotePropertyName PriorSteps -NotePropertyValue @($log.Steps.ToArray()) -Force
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET lab_id = @l, placement_reason = @p, cross_vcenter = @x, state = 'Planned', result = NULL, error_message = NULL, network_note = NULL
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ l = [int]$new.LabId; p = ('Moved: ' + $why + '. ' + [string]$new.PlacementReason); x = [int][bool]$new.CrossVCenter; r = $RunId; v = [int]$a.VmId })
        $t.Pending.Enqueue($new)
        $t.Done = $false
        [void]$said.Add(('{0} moved to {1}: {2}.' -f $a.Name, $new.LabName, $why))
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'A lab refused a machine; it was moved to another' `
            -Context @{ from = $Queue.LabName; to = $new.LabName; vm = [string]$a.Name; reason = $why }
    }
    if ($said.Count) { return ($said -join ' ') }
    return $null
}

function Move-SbaQueueAfterLabFault {
    <#
    .SYNOPSIS
        Gives up a lab for the rest of a run after two machines in a row
        failed at a lab step, and hands its queue to other labs. Internal to
        a run. Returns the sentence for the run's notes.
    .DESCRIPTION
        Before 07/11/2026 a lab whose proxy appliance did not come up failed
        every machine queued on it, one after another, each counted as a
        failed backup. The queue is placed again by the usual rules on the
        labs that can still be used, the given-up lab left out; a machine
        no other lab can take is Not verified and first next run. Labs that
        had no queue get one. Their machines join the end of the queue, so
        the run window may cut them short; those are swept to Skipped as
        usual.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Queue,
        [Parameter(Mandatory)]$LabQueues,
        [Parameter(Mandatory)][scriptblock]$NewQueue,
        [Parameter(Mandatory)][int]$RunId,
        [string]$Fault,
        # Given up at the first failure (Veeam does not find the lab, or its
        # host is in maintenance mode), so not "twice in a row".
        [switch]$AtOnce,
        [string]$CorrelationId
    )
    $rest = @($Queue.Pending.ToArray())
    $Queue.Pending.Clear()
    if ($rest.Count -eq 0) { return $null }
    $given = @($LabQueues | Where-Object { $_.Tripped } | ForEach-Object { [int]$_.LabId })
    $ids = @(@(Get-SbaLabs -EligibleOnly) | ForEach-Object { [int]$_.Id } | Where-Object { $given -notcontains $_ })
    $assign = @(); $left = @($rest | ForEach-Object { [pscustomobject]@{ Vm = $_; Reason = 'no other virtual lab is in service' } })
    if ($ids.Count) {
        try {
            $plan = Get-SbaPlacementPlan -Vms $rest -OnlyLabIds $ids -CorrelationId $CorrelationId
            $assign = @($plan.Assignments); $left = @($plan.Unplaced)
        } catch {
            Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Could not place a given-up lab''s machines elsewhere' -Context @{ lab = $Queue.LabName; error = $_.Exception.Message }
        }
    }
    $why = ($(if ($AtOnce) { 'Lab {0} cannot be used now ({1}), so it was not used for the rest of the run.' } else { 'Lab {0} failed twice in a row ({1}), so it was not used for the rest of the run.' }) -f $Queue.LabName, ([string]$Fault).TrimEnd('.'))
    foreach ($a in $assign) {
        $t = @($LabQueues | Where-Object { [int]$_.LabId -eq [int]$a.LabId }) | Select-Object -First 1
        if (-not $t) {
            $t = & $NewQueue ([int]$a.LabId)
            if (-not $t) { $left += [pscustomobject]@{ Vm = $a; Reason = 'its new lab could not be read' }; continue }
            [void]$LabQueues.Add($t)
        }
        $t.Pending.Enqueue($a)
        $t.Done = $false
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET lab_id = @l, placement_reason = @p, cross_vcenter = @x
WHERE run_id = @r AND vm_id = @v AND state = 'Planned';
'@ -Params @{ l = [int]$a.LabId; p = ('Moved: ' + $why + ' ' + [string]$a.PlacementReason); x = [int][bool]$a.CrossVCenter; r = $RunId; v = [int]$a.VmId })
        # Kept for the list its new lab starts: it was lost there before.
        try {
            $mvLog = New-SbaStepLog -RunId $RunId -VmId ([int]$a.VmId)
            Add-SbaStep -Log $mvLog -Phase 'prepare' -Title ('Moved to lab ' + $a.LabName) -Detail $why -Status 'Warning'
            $a | Add-Member -NotePropertyName PriorSteps -NotePropertyValue @($mvLog.Steps.ToArray()) -Force
        } catch {}
    }
    foreach ($u in $left) {
        $m = ('{0} {1} could not go to another lab: {2}. Not started; the machine stays in the pool for the next run.' -f $why, [string]$u.Vm.Name, ([string]$u.Reason).TrimEnd('.'))
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v AND state = 'Planned';
'@ -Params @{ m = $m; r = $RunId; v = [int]$u.Vm.VmId })
        try { Add-SbaStep -Log (New-SbaStepLog -RunId $RunId -VmId ([int]$u.Vm.VmId)) -Phase 'prepare' -Title 'Not started: the lab failed' -Detail $m -Status 'Failed' } catch {}
    }
    Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'A lab was given up for this run' `
        -Context @{ lab = $Queue.LabName; fault = $Fault; moved = $assign.Count; left = $left.Count }
    return ('{0} {1} moved to other labs, {2} left for the next run.' -f $why,
            (Format-SbaCount -N $assign.Count -One 'machine'), (Format-SbaCount -N $left.Count -One 'machine'))
}

function Invoke-SbaRunCycle {
    <#
    .SYNOPSIS
        Executes one nightly run end to end.
    .DESCRIPTION
        -WhatIf performs selection and placement and reports the plan without
        writing a run, touching a Veeam object, or booting anything.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [int]$Quota,
        # Verify exactly these machines instead of drawing from the pool. The
        # rest of the run is identical, which is the point: an on-demand check
        # produces the same evidence, in the same history, as a scheduled one.
        [int[]]$VmId,
        # With -VmId: the lab shown for each when it was started.
        [hashtable]$PreferLab = @{},
        [string]$Trigger = 'manual',
        [string]$CorrelationId,
        [int[]]$LabIds,
        [switch]$Force,
        [switch]$SkipInventory
    )
    if (-not $CorrelationId) { $CorrelationId = New-SbaCorrelationId }
    $sw = [Diagnostics.Stopwatch]::StartNew()

    Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Run starting' `
        -Context @{ trigger = $Trigger; quota = $Quota; whatIf = [bool]$WhatIfPreference }

    [void](Repair-SbaStaleRuns -CorrelationId $CorrelationId)

    # --- 0. Has today already been done? ---------------------------------
    # The authoritative guard is inside New-SbaRun, three steps and about
    # eighty seconds further down. Asking there and only there meant a trigger
    # with nothing to do still paid for a full Veeam and vCenter inventory
    # refresh, drew a selection, and -- when the pool happened to be empty --
    # rolled the rotation into a new ROUND before finding out the day was
    # already covered. Seen on 2026-09-13: the 13:30 trigger did 82 seconds of
    # that work behind run 41, which the 09:08 catch-up had already completed,
    # and left cycle.round at 6 with no run in it.
    #
    # The answer depends on nothing the refresh learns, so it is cheap to ask
    # first. Two callers are exempt:
    #   - WhatIf, which never opens a run row: the projection an operator asked
    #     for is still worth computing on a day that is done;
    #   - on-demand, which is a question about a machine rather than about the
    #     day's rotation, and sets -Force below for that same reason.
    $onDemand = ($VmId -and @($VmId).Count -gt 0)

    # A maintenance window stops the scheduled run before it touches anything
    # -- no refresh, no run row, no lab. -Force does not override it: a window
    # is a decision somebody recorded, and a forced rerun is not the place to
    # unmake it. On-demand verification is not blocked.
    if (-not $WhatIfPreference -and -not $onDemand) {
        $mw = $null
        try { $mw = Get-SbaMaintenanceWindowFor -Date (Get-SbaRunDay -Trigger $Trigger) } catch {}
        if ($mw) {
            Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Scheduled run skipped: maintenance window' `
                -Context @{ from = [string]$mw['start_date']; to = [string]$mw['end_date']; reason = [string]$mw['reason'] }
            $sw.Stop()
            return [pscustomobject]([ordered]@{
                CorrelationId = $CorrelationId; RunId = $null; Cycle = ''; Round = 0; Quota = 0; Seed = 0
                Planned = 0; Unplaced = 0; Labs = @(); Sessions = @(); Status = 'skipped-maintenance'
                WhatIf = $false; DurationSec = [int]$sw.Elapsed.TotalSeconds
                InventoryOk = $true; InventorySkipped = $true; InventoryError = ''
                MaintenanceWindow = [pscustomobject]@{ Start = [string]$mw['start_date']; End = [string]$mw['end_date']; Reason = [string]$mw['reason'] }
            })
        }
    }

    if (-not $WhatIfPreference -and -not $onDemand) {
        $verdict = Get-SbaRunPreflight -Trigger $Trigger
        # -Force may skip past a day that finished; it may not join a run that
        # is still live. Exactly the split New-SbaRun makes.
        if ($verdict -and ($verdict.Status -eq 'skipped-in-progress' -or -not $Force)) {
            if ($verdict.Status -eq 'skipped-in-progress') {
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'A run is already in progress; this process will not join it' `
                    -Context @{ runId = $verdict.RunId; status = $verdict.RunStatus }
            } else {
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'A run for today already finished; use -Force to run again' `
                    -Context @{ runId = $verdict.RunId; status = $verdict.RunStatus }
            }
            $sw.Stop()
            return [pscustomobject]([ordered]@{
                CorrelationId    = $CorrelationId
                RunId            = $verdict.RunId
                Cycle            = $verdict.CycleLabel
                Round            = 0
                Quota            = 0
                Seed             = 0
                Planned          = 0
                Unplaced         = 0
                Labs             = @()
                Sessions         = @()
                Status           = $verdict.Status
                WhatIf           = $false
                DurationSec      = [int]$sw.Elapsed.TotalSeconds
                InventoryOk      = $true
                InventorySkipped = $true
                InventoryError   = ''
            })
        }
    }

    # Said for the console's start steps (22/11/2026): the run may go on.
    Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Run checks passed' `
        -Context @{ onDemand = [bool]$onDemand; whatIf = [bool]$WhatIfPreference }

    # --- 1. Refresh what we know -----------------------------------------
    # Tracked, not just logged: a dry run's most useful single answer is
    # whether this machine can still reach Veeam and vCenter at all, and that
    # is exactly what the refresh proves. Swallowing the failure silently made
    # a dry run against a dead vCenter look identical to a healthy one.
    $inventoryOk    = $true
    $inventoryError = ''
    $quickFailed    = $false

    # "Verify now" never needs the whole estate re-read. What an on-demand
    # run depends on is the newest restore point of the machines it was asked
    # about, so only those are re-read (well under a second), however old the
    # rest of the inventory is. The background refresh keeps the rest
    # current. A full refresh first cost a minute here and several on a
    # large estate before anything booted, and changed nothing about the
    # machines asked for. The full refresh stays for a scheduled run, which
    # draws from the whole pool, and for an inventory never read at all.
    if ($onDemand -and -not $SkipInventory) {
        $age = Get-SbaInventoryAgeMinutes
        $interval = [int](Get-SbaOrElse (Get-SbaSetting -Key 'inventory.autoRefreshMinutes') 60)
        if ($null -ne $age) {
            try {
                [void](Update-SbaVmLatestRestorePoints -VmId $VmId -CorrelationId $CorrelationId)
                $SkipInventory = $true
                Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'On-demand run: only the requested machines were re-read' `
                    -Context @{ inventoryAgeMinutes = [Math]::Round($age, 1); intervalMinutes = $interval }
            } catch {
                # Could not re-read them; fall back to the full refresh below.
                $quickFailed = $true
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Could not re-read the requested machines; refreshing the whole inventory instead' `
                    -Context @{ error = $_.Exception.Message }
            }
        }
    }

    # A rotation run, the same way, when the inventory is recent. The
    # background task re-reads labs and machines at the interval set on the
    # Connections page, so an inventory younger than that interval already
    # knows the pool and the labs. The one thing the run must not take from
    # it is the restore point to boot: last night's backup is what has to be
    # proven. So only the newest restore point of every machine in the pool is
    # re-read (one REST call each, eight at a time), and the labs are not.
    # The full refresh cost 65-90 s here on four labs before anything booted
    # -- most of it Get-VBRViVirtualLabConfiguration in a cold process, once
    # per lab -- and grows with every lab and machine a customer has.
    #
    # Still a full refresh: an interval of 0 (nothing refreshes in the
    # background), an inventory never read or older than the interval, a dry
    # run (whose point is to prove Veeam and vCenter answer), and any failure
    # of the short path.
    if (-not $onDemand -and -not $SkipInventory -and -not $WhatIfPreference) {
        $age = Get-SbaInventoryAgeMinutes
        $interval = [int](Get-SbaOrElse (Get-SbaSetting -Key 'inventory.autoRefreshMinutes') 60)
        if ($null -ne $age -and $interval -gt 0 -and $age -lt $interval) {
            try {
                $qsw = [Diagnostics.Stopwatch]::StartNew()
                $poolIds = @(Invoke-SbaDbQuery -Sql 'SELECT id FROM vm WHERE is_present = 1 AND COALESCE(is_excluded, 0) = 0 AND backup_object_id IS NOT NULL;' |
                                ForEach-Object { [int]$_['id'] })
                Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Inventory path chosen' `
                    -Context @{ path = 'quick'; machines = $poolIds.Count; inventoryAgeMinutes = [Math]::Round($age, 1); intervalMinutes = $interval }
                $newer = 0
                if ($poolIds.Count) { $newer = [int](Update-SbaVmLatestRestorePoints -VmId $poolIds -CorrelationId $CorrelationId) }
                $qsw.Stop()
                $SkipInventory = $true
                $ageText = $(if ($age -lt 1) { 'under a minute' } else { '{0} min' -f [int][Math]::Floor($age) })
                Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Inventory recent: only the newest restore points were re-read' `
                    -Context @{ inventoryAgeMinutes = [Math]::Round($age, 1); intervalMinutes = $interval
                                machines = $poolIds.Count; newer = $newer; durationMs = $qsw.ElapsedMilliseconds
                                detail = ('{0} machines, {1} with a newer restore point; labs as read {2} ago' -f $poolIds.Count, $newer, $ageText) }
            } catch {
                $quickFailed = $true
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Could not re-read the restore points; refreshing the whole inventory instead' `
                    -Context @{ error = $_.Exception.Message }
            }
        }
    }

    if (-not $SkipInventory) {
        $ivl = [int](Get-SbaOrElse (Get-SbaSetting -Key 'inventory.autoRefreshMinutes') 60)
        $whyFull = $(if ($WhatIfPreference) { 'dry run' } elseif ($quickFailed) { 'restore points could not be re-read alone' }
                     elseif ($null -eq (Get-SbaInventoryAgeMinutes)) { 'never read' } elseif ($ivl -le 0) { 'no background refresh' } else { 'older than the refresh interval' })
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Inventory path chosen' `
            -Context @{ path = 'full'; reason = $whyFull }
        try {
            # Under the machine-wide lock, waiting for a background refresh
            # that happens to be running rather than writing alongside it.
            # If it never finishes, the run goes on with the inventory as it
            # stands, which is at most one refresh old.
            $r = Invoke-SbaInventoryRefresh -CorrelationId $CorrelationId -WaitSeconds 900
            if (-not $r) { throw 'Another inventory refresh held the lock for more than 15 minutes.' }
        } catch {
            $inventoryOk    = $false
            $inventoryError = $_.Exception.Message
            Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Inventory refresh failed; continuing with the previous inventory' -ErrorRecord $_
        }
    }

    # --- 2. Select and place ---------------------------------------------
    if ($onDemand) {
        # An explicit request overrides the once-a-day guard: the operator is
        # not asking for the day's rotation, they are asking about a machine.
        $Force = $true
        $selection = Select-SbaVmsByRequest -VmId $VmId -CorrelationId $CorrelationId
    } else {
        # A dry run looks ahead without moving the round (Select-SbaRotationVms
        # shows what the rollover would draw); only a real run advances it.
        $selection = Select-SbaRotationVms -Quota $Quota -AllowRoundRollover:(-not $WhatIfPreference) -CorrelationId $CorrelationId
    }
    $placement = Get-SbaPlacementPlan -Vms $selection.Selected -OnlyLabIds $LabIds -PreferLab $(if ($onDemand) { $PreferLab } else { @{} }) -CorrelationId $CorrelationId

    # Machines that were asked for but cannot be verified travel with the
    # unplaceable ones: same treatment, same visibility, one reason each.
    if ($onDemand -and @($selection.Rejected).Count -gt 0) {
        $placement.Unplaced = @($placement.Unplaced) + @($selection.Rejected | Where-Object { $_.Exists } | ForEach-Object {
            [pscustomobject]@{
                Vm = [pscustomobject]@{ VmId = $_.VmId; Name = $_.Name; SeedRank = 0; BackupJobName = '' }
                Reason = $_.Reason
            }
        })
    }

    if ($LabIds) {
        $keep = @($placement.Assignments | Where-Object { $LabIds -contains $_.LabId })
        $drop = @($placement.Assignments | Where-Object { $LabIds -notcontains $_.LabId })
        $extra = New-Object System.Collections.Generic.List[object]
        foreach ($d in $drop) { [void]$extra.Add([pscustomobject]@{ Vm = $d; Reason = 'Lab excluded by -LabIds for this run' }) }
        $placement = [pscustomobject]@{
            Assignments = $keep
            Unplaced    = @($placement.Unplaced) + $extra.ToArray()
            Labs        = $placement.Labs
            Warnings    = $placement.Warnings
        }
    }

    $result = [ordered]@{
        CorrelationId = $CorrelationId
        RunId         = $null
        Cycle         = $selection.CycleLabel
        Round         = $selection.Round
        Quota         = $selection.Quota
        Seed          = $selection.Seed
        Planned       = $placement.Assignments.Count
        Unplaced      = $placement.Unplaced.Count
        Labs          = @()
        Sessions      = @()
        Status        = 'planned'
        WhatIf        = [bool]$WhatIfPreference
        DurationSec   = 0
        InventoryOk     = $inventoryOk
        InventorySkipped= [bool]$SkipInventory
        InventoryError  = $inventoryError
    }

    if (-not $PSCmdlet.ShouldProcess(
            ('{0} VM(s) across {1} lab(s)' -f $placement.Assignments.Count, (@($placement.Assignments | Select-Object -ExpandProperty LabId -Unique)).Count),
            'Boot and verify in a SureBackup job')) {
        $sw.Stop()
        $result.DurationSec = [int]$sw.Elapsed.TotalSeconds
        $result.Status = 'whatif'
        $result.Labs = $placement.Labs
        # The per-machine plan travels with the result, not just the per-lab
        # counts. A dry run whose whole output is "lab X: 1 VM in 1 wave"
        # cannot answer the question it is run to answer -- WHICH machine,
        # WHERE, and why that lab.
        # Named Blocked, not Unplaced: $result.Unplaced is already the COUNT
        # and the runner prints it.
        $result.Assignments = @($placement.Assignments)
        $result.Blocked     = @($placement.Unplaced)
        $result.Warnings    = @($placement.Warnings)
        Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'WhatIf: plan computed, nothing executed' `
            -Context @{ planned = $result.Planned; unplaced = $result.Unplaced }
        return [pscustomobject]$result
    }

    # --- 3. Open the run --------------------------------------------------
    $run = New-SbaRun -Trigger $Trigger -CorrelationId $CorrelationId -Seed $selection.Seed -Force:$Force

    # Another process is driving this run right now. -Force must NOT override
    # this one: forcing past a finished run is a coverage decision the operator
    # is entitled to make, but forcing past a live one just puts two
    # orchestrators on the same rows and the same labs.
    if ($run.Live) {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'A run is already in progress; this process will not join it' `
            -Context @{ runId = $run.Id; status = $run.Status }
        $result.RunId  = $run.Id
        $result.Status = 'skipped-in-progress'
        return [pscustomobject]$result
    }

    if ($run.Existing -and -not $run.Reused -and -not $Force) {
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'A run for today already finished; use -Force to run again' -Context @{ runId = $run.Id; status = $run.Status }
        $result.RunId  = $run.Id
        $result.Status = 'skipped-already-ran'
        return [pscustomobject]$result
    }
    $runId = $run.Id
    $result.RunId = $runId
    Set-SbaRunBeat -RunId $runId

    # An error nothing below catches (a SQLite busy on the heartbeat, a throw
    # in Save-SbaRunPlan) used to leave the run 'running' for fifteen minutes
    # with its Veeam sessions going and its job and group left in VBR. The
    # trap closes it properly and then lets the error go on to the caller.
    # A trap covers the whole function, so it reads its variables defensively.
    trap {
        $err = $_
        $rid = Get-Variable -Name runId -ValueOnly -ErrorAction SilentlyContinue
        if ($rid -and -not (Get-Variable -Name SbaRunTrapBusy -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) {
            $script:SbaRunTrapBusy = $true
            try {
                $qs  = @(Get-Variable -Name labQueues -ValueOnly -ErrorAction SilentlyContinue)
                $msg = [string]$err.Exception.Message
                Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'The run stopped on an unexpected error; closing it' -Context @{ runId = $rid; error = $msg }
                foreach ($tq in $qs) {
                    if (-not $tq) { continue }
                    if ($tq.Current -and $tq.Job) { try { [void](Stop-SbaVeeamRotationJob -Job $tq.Job -CorrelationId $CorrelationId) } catch {} }
                }
                if ($rid) {
                    try {
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = COALESCE(error_message, @m)
WHERE run_id = @r AND (result IS NULL OR result NOT IN ('Success','Warning','Failed','Skipped','NotVerified'));
'@ -Params @{ r = [int]$rid; m = ('Not finished: the run stopped on an unexpected error ({0})' -f $msg.TrimEnd('.')) })
                    } catch {}
                }
                foreach ($tq in $qs) {
                    if (-not $tq) { continue }
                    try { [void](Remove-SbaVeeamRotationObjects -VbrLabId ([string]$tq.VbrLabId) -LabName ([string]$tq.LabName) -CorrelationId $CorrelationId) } catch {}
                }
                if ($rid) {
                    try { [void](Complete-SbaRun -RunId ([int]$rid) -Status 'aborted' -Notes ('Stopped on an unexpected error: {0}' -f $msg)) } catch {}
                }
            } finally { $script:SbaRunTrapBusy = $false }
        }
        break
    }

    [void](Save-SbaRunPlan -RunId $runId -Assignments $placement.Assignments -Unplaced $placement.Unplaced)

    if ($placement.Assignments.Count -eq 0) {
        $why = @($placement.Unplaced | Group-Object { [string]$_.Reason } | Sort-Object Count -Descending | Select-Object -First 1)
        $note = $(if ($why.Count) { 'None of {0} could be placed in a lab: {1}' -f (Format-SbaCount -N @($placement.Unplaced).Count -One 'machine'), $why[0].Name }
                  else { 'Nothing to verify: no machine was due.' })
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'The run verified nothing' -Context @{ runId = $runId; reason = $note }
        [void](Complete-SbaRun -RunId $runId -Status 'completed' -Notes $note)
        $sw.Stop()
        $result.DurationSec = [int]$sw.Elapsed.TotalSeconds
        $result.Status = 'completed'
        return [pscustomobject]$result
    }

    # --- 4. Per lab: one machine at a time, labs in parallel -------------
    #
    # Why one machine per SureBackup session rather than one session per lab
    # holding everything that lab was given:
    #
    # An application group is a DEPENDENCY CHAIN. Veeam powers its members on
    # in order and, when one of them fails to come up, abandons the rest --
    # "Application group failed to start". Measured 2026-09-11 on a group of
    # two where the first machine failed its ping test: the second never
    # booted, never appeared in the session log at all, and came back
    # NotRunning. Under the linked jobs this replaced it would have been
    # verified normally. Measured again on VBR 13.0.2.29, 07/10/2026:
    # web-01 (ping on, which Photon does not answer) then web-02
    # (heartbeat only) -- web-01 Failed on ping, web-02 waited as
    # Pending and ended NotRunning without ever booting.
    #
    # That is not survivable in a real estate. This one already has machines
    # that fail every time (app-01 will not power on, linux-10 fails its
    # tests). Share a group with either of them and nothing else drawn that
    # run is verified -- and the rotation would keep re-drawing the machines
    # it never got to, so the same run would repeat indefinitely.
    #
    # So each machine gets the lab's application group to itself and its own
    # session. One machine's failure costs exactly one machine. The price is
    # throughput: a lab works through its queue in series. That is why
    # placement now sizes budgets against the LARGEST machine rather than the
    # sum, and why it caps the queue at what fits in the run window.
    #
    # Labs still advance in parallel with one another. A virtual lab can only
    # host one SureBackup session at a time, but two labs are two labs, and
    # the loop below steps every lab on every pass.
    $maxMinutes = [int](Import-SbaConfig).run.maxDurationMinutes
    if ($maxMinutes -le 0) { $maxMinutes = 240 }
    $deadline = (Get-Date).AddMinutes($maxMinutes)
    $pollSec  = [int](Get-SbaSetting -Key 'job.pollIntervalSec')
    if ($pollSec -lt 5) { $pollSec = 20 }
    # Somebody asked for these machines and is watching the run dock, which
    # streams Veeam's steps as they are read: read them twice as often. Each
    # pass costs three quick Veeam calls (about 150 ms).
    if ($Trigger -eq 'ondemand' -and $pollSec -gt 10) { $pollSec = 10 }

    # Watchdog for a single machine. Veeam has its own boot timeout, but a
    # session that hangs after boot -- disk validation against unreachable
    # storage, say -- would otherwise hold its lab's whole queue until the run
    # deadline and cost every machine behind it. 0 disables it and leaves only
    # the run deadline.
    $vmMaxMinutes = [int](Get-SbaSetting -Key 'job.maxMinutesPerVm')
    # Pictures of the lab copies (24/11/2026), when switched on.
    $screensOn = $false
    try { $screensOn = [bool](Get-SbaSetting -Key 'screens.enabled') } catch {}
    if ($vmMaxMinutes -lt 0) { $vmMaxMinutes = 0 }

    # How long to wait for Veeam to register the session we just asked for.
    # It normally appears at once; if it genuinely never appears, starting
    # another machine could stack two sessions on one lab, so the lab's queue
    # is abandoned instead.
    $registerGraceSec = 300

    # How long a running session may stay unreadable, every call trying to
    # connect again, before its lab is given up (customer bundle 04/12/2026).
    $lookupGiveUpMin = 30

    $labQueues  = New-Object System.Collections.Generic.List[object]
    $labResults = New-Object System.Collections.Generic.List[object]

    # One lab's queue. A scriptblock because a lab given up mid-run hands
    # its machines to other labs, which may not have had a queue yet.
    $newQueue = {
        param([int]$labId)
        $labRow = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM lab WHERE id = @id;' -Params @{ id = $labId })
        if ($labRow.Count -eq 0) { return $null }

        $q = [pscustomobject]@{
            LabId    = $labId
            LabName  = [string]$labRow[0]['name']
            VbrLabId = [string]$labRow[0]['vbr_lab_id']
            # A dynamic lab's mapping is rewritten before each machine
            # (Sync-SbaDynamicLabForVm); LabNetworks is what it maps now.
            Dynamic     = ([int](Get-SbaOrElse $labRow[0]['dynamic_networks'] 0) -eq 1)
            HostMoRef   = [string](Get-SbaOrElse $labRow[0]['host_moref'] '')
            LabVCenter  = [string](Get-SbaOrElse $labRow[0]['vcenter'] '')
            LabNetworks = @($(try { $nj = [string](Get-SbaOrElse $labRow[0]['networks_json'] ''); if ($nj) { ConvertFrom-Json -InputObject $nj } } catch { }))
            ProxyName   = [string](Get-SbaOrElse $labRow[0]['proxy_appliance'] '')
            # Get-SbaProxyApplianceNote's sentence once taken for the current
            # machine; $null until then.
            ProxyNote   = $null
            # The picture of the current machine's lab copy: which was taken
            # ('', boot, fail, stuck), failed attempts, and the copy's moref.
            ShotKind    = ''
            ShotTries   = 0
            ShotCopy    = ''
            PoolMoRef   = [string](Get-SbaOrElse $labRow[0]['rp_moref'] '')
            ShotStep    = 0
            ShotEnd     = 0
            GuestStep   = 0
            # The last Invoke-SbaRunGuestCheck read of the current machine.
            GuestLast   = $null
            GuestTries  = 0
            BootLimit   = 600
            BootSeen    = $false
            BootNo      = 0
            BootTries   = 0
            BootReadAt  = $null
            BootFast    = $false
            ShotFast    = $false
            Pending  = (New-Object 'System.Collections.Generic.Queue[object]')
            Current  = $null      # the machine Veeam is verifying right now
            CurrentVeeamName = '' # ...under the name Veeam will report for it
            Job      = $null
            JobId    = $null
            JobName  = $null
            PrevSessionId = ''    # ignore this session id while the next registers
            SessionId     = ''
            StartedAt     = $null
            Stopping      = $false
            Done          = $false
            # Consecutive polls on which Veeam could not be read for a session
            # that had already been seen, and finished-session polls that came
            # back with no tasks. Both are retried before anything is decided.
            LookupFails   = 0
            LookupFailSince = $null   # when those failures began
            EmptyTasks    = 0
            # What this run asked the lab to verify, and what Veeam actually
            # reports verifying. They are supposed to be the same set; see the
            # reconciliation after the poll loop. Scheduled is filled from the
            # group that was really written, so a machine dropped before it
            # ever booted is not counted as something Veeam failed to run.
            Scheduled = (New-Object System.Collections.Generic.List[string])
            Seen      = (New-Object System.Collections.Generic.List[string])
            # Other machines Veeam booted beside the current one (dependencies).
            Companions = 0
            # The current machine's own dependencies (vm_dependency), by the
            # name Veeam reports, and the last result seen for each. Their
            # tasks never touch run_vm: they go to the machine's step log.
            DepNames   = $null
            DepResults = @{}
            # The current machine's own steps (New-SbaStepLog).
            StepLog    = $null
            # Machines in a row that failed at a lab step, not their own
            # (SbaLabFaultPattern); at two the lab is given up for this run.
            LabFaults  = 0
            Tripped    = $false
            # Machines this lab refused, for another (Move-SbaRefusedMachines).
            Refused    = (New-Object System.Collections.Generic.List[object])
        }
        return $q
    }
    foreach ($grp in ($placement.Assignments | Group-Object -Property LabId)) {
        $q = & $newQueue ([int]$grp.Name)
        if (-not $q) { continue }
        foreach ($i in @($grp.Group)) { $q.Pending.Enqueue($i) }
        [void]$labQueues.Add($q)
    }
    $labTrips = New-Object System.Collections.Generic.List[string]
    # After a queue was asked for its next machine: what its lab refused goes
    # to other labs, and a lab given up hands over the rest of its queue.
    $afterNext = {
        param($fq)
        $first = $(if ($fq.Refused.Count) { [string]$fq.Refused[$fq.Refused.Count - 1].Reason } else { '' })
        if ($fq.Refused.Count) {
            $mv = Move-SbaRefusedMachines -Queue $fq -LabQueues $labQueues -NewQueue $newQueue -RunId $runId -CorrelationId $CorrelationId
            if ($mv) { [void]$labTrips.Add($mv) }
        }
        if ($fq.Tripped -and -not $fq.Current) {
            $tr = Move-SbaQueueAfterLabFault -Queue $fq -LabQueues $labQueues -NewQueue $newQueue -RunId $runId -Fault ($first -replace '^Dynamic lab .*? could not be changed for this machine \((.*)\)$', '$1') -AtOnce:([int]$fq.LabFaults -lt 2) -CorrelationId $CorrelationId
            if ($tr) { [void]$labTrips.Add($tr) }
            $fq.Done = $true
        }
    }

    # --- 5. Poll ----------------------------------------------------------
    # A stop asked for from the console. Read once per pass; acted on once.
    $stopReq  = $null
    $stopName = ''
    while (((@($labQueues | Where-Object { -not $_.Done })).Count -gt 0) -and ((Get-Date) -lt $deadline)) {

        if (-not $stopReq) {
            try { $stopReq = Get-SbaRunStopRequest -RunId $runId } catch { $stopReq = $null }
            if ($stopReq) {
                $stopName = [string]$stopReq.By
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Stopping the run at an operator request' `
                    -Context @{ runId = $runId; by = $stopName
                                inFlight = (@($labQueues | Where-Object { $_.Current } | ForEach-Object { [string]$_.Current.Name }) -join ', ')
                                queued = (@($labQueues | ForEach-Object { $_.Pending.Count }) | Measure-Object -Sum).Sum }

                foreach ($q in $labQueues) {
                    # Nothing that has not started will start now.
                    foreach ($rest in @($q.Pending.ToArray())) {
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = 'Not attempted: the run was stopped'; r = $runId; v = [int]$rest.VmId })
                    }
                    $q.Pending.Clear()

                    # What IS in the lab is asked to stop rather than
                    # abandoned: Veeam's own stop powers the machine off,
                    # cleans the redo logs and unpublishes it. Walking away
                    # would leave the lab holding a published disk.
                    if ($q.Current -and $q.Job -and -not $q.Stopping) {
                        $q.Stopping = $true
                        try { [void](Stop-SbaVeeamRotationJob -Job $q.Job -CorrelationId $CorrelationId) }
                        catch {
                            Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                                -Message 'Could not stop a lab session; it will be left to finish' `
                                -Context @{ lab = $q.LabName; error = $_.Exception.Message }
                        }
                    } elseif (-not $q.Current) {
                        $q.Done = $true
                    }
                }
            }
        }

        # A copy of the list: a lab that had no queue may join it on the way.
        foreach ($q in @($labQueues.ToArray())) {
            if ($q.Done) { continue }
            try {
                if (-not $q.Current) {
                    if (-not (Start-SbaLabQueueNext -Queue $q -RunId $runId -CorrelationId $CorrelationId)) {
                        $q.Done = $true
                    }
                    & $afterNext $q
                    continue
                }

                $s = Get-SbaVeeamLatestSession -JobId $q.JobId -CorrelationId $CorrelationId

                # Nothing came back for a session already seen: the lookup
                # failed (it is called with -AllowFailure), the session did not
                # vanish. The register grace below is measured from the start
                # of the machine, so after five minutes one VBR hiccup used to
                # abandon the whole lab queue while the session ran on.
                if (-not $s -and $q.SessionId) {
                    Step-SbaSessionLookupFailure -Queue $q -RunId $runId -GiveUpMinutes $lookupGiveUpMin -CorrelationId $CorrelationId
                    continue
                }
                $q.LookupFails = 0
                $q.LookupFailSince = $null

                # Still the previous machine's session, or none yet: Veeam has
                # not registered ours. Never fold this into the current
                # machine -- it is somebody else's verdict.
                if ((-not $s) -or ([string]$s.Id -eq $q.PrevSessionId)) {
                    $waited = ((Get-Date) - $q.StartedAt).TotalSeconds
                    if ($waited -gt $registerGraceSec) {
                        $why = 'Veeam did not start a verification session for this machine.'
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = $why; r = $runId; v = [int]$q.Current.VmId })
                        # The rest of this lab's queue is abandoned rather
                        # than started: if the session did exist and was
                        # merely invisible, starting another would put two
                        # sessions on one virtual lab.
                        foreach ($rest in @($q.Pending.ToArray())) {
                            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = @m
WHERE run_id = @r AND vm_id = @v;
'@ -Params @{ m = ('Not attempted: ' + $q.LabName + ' stopped responding earlier in the run'); r = $runId; v = [int]$rest.VmId })
                        }
                        $q.Pending.Clear()
                        $q.Current          = $null
                        $q.CurrentVeeamName = ''
                        $q.Done             = $true
                        Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
                            -Message 'No session appeared for a started machine; the lab queue is abandoned' `
                            -Context @{ lab = $q.LabName; job = $q.JobName; waitedSec = [int]$waited }
                    }
                    continue
                }

                $q.SessionId = [string]$s.Id
                $tasks = @(Get-SbaVeeamTaskSessions -Session $s -CorrelationId $CorrelationId)
                # A finished session with no tasks is almost always a failed
                # read (-AllowFailure gives an empty list). Deciding on it would
                # sweep a real Success or Failed to "no result"; ask again a few
                # times first.
                if ($s.IsFinished -and $tasks.Count -eq 0 -and [int]$q.EmptyTasks -lt 3) {
                    $q.EmptyTasks = [int]$q.EmptyTasks + 1
                    continue
                }
                foreach ($t in $tasks) {
                    [void](Update-SbaRunVmFromTask -RunId $runId -LabId $q.LabId `
                                -VmId ([int]$q.Current.VmId) -ExpectedVmName ([string]$q.CurrentVeeamName) `
                                -Task $t -SessionId $s.Id)
                    # Every machine Veeam actually booted, whatever type it
                    # files the task under. The rotation's own machine now
                    # arrives as an AppGroup row, and the point of this list
                    # is to catch anything booted that the run did NOT ask
                    # for -- so it must not filter on the very field that
                    # would hide such a machine.
                    $vn = [string]$t.VmName
                    if ($vn -and -not $q.Seen.Contains($vn)) { [void]$q.Seen.Add($vn) }
                    # One of the current machine's dependencies: kept for its
                    # step log, never written to a run_vm row.
                    if ($vn -and $q.DepNames -and $q.DepNames.Contains($vn)) { $q.DepResults[$vn] = $t }
                    # Anything else Veeam booted in this session: a dependency
                    # machine someone added to the lab's group by hand.
                    if ($vn -and $q.CurrentVeeamName -and $vn -ne [string]$q.CurrentVeeamName) { $q.Companions = [int]$q.Companions + 1 }
                }

                $q.ShotFast = $false; $q.BootFast = $false
                if (-not $s.IsFinished) {
                    $live = @()
                    # Veeam's steps so far, for the run dock. The same read as
                    # at the end, so the finished log replaces this one.
                    try {
                        $live = @(Get-SbaVeeamSessionLog -SessionId $s.Id -CorrelationId $CorrelationId)
                        if ($live.Count) { [void](Save-SbaRunVmLog -RunId $runId -LabId $q.LabId -Records $live -DefaultVmId ([int]$q.Current.VmId) -DependencyNames @($(if ($q.DepNames) { $q.DepNames })) ) }
                        # The appliance usually answers within two minutes.
                        # Four into the routing engine's start it is taken a
                        # look at, while it is still up -- an operator who
                        # stops the run, or Veeam's own ten-minute timeout,
                        # takes it down.
                        if ($null -eq $q.ProxyNote) {
                            $re = @($live | Where-Object { [string]$_.Title -match '^\s*Starting virtual lab routing engine' -and @('Succeeded','Failed','Warning') -notcontains [string]$_.Outcome }) | Select-Object -Last 1
                            if ($re -and $re.StartTime -and ((Get-Date).ToUniversalTime() - ([datetime]$re.StartTime).ToUniversalTime()).TotalMinutes -ge 4) {
                                $q.ProxyNote = Get-SbaProxyApplianceNote -Queue $q -CorrelationId $CorrelationId
                                if ($q.StepLog) { Add-SbaStep -Log $q.StepLog -Phase 'boot' -Title 'The proxy appliance has not answered Veeam for 4 minutes' -Detail $q.ProxyNote -Status 'Warning' }
                            }
                        }
                    } catch {}
                    $ct = @($tasks | Where-Object { [string]$_.VmName -eq [string]$q.CurrentVeeamName }) | Select-Object -First 1
                    Invoke-SbaRunGuestCheck -Queue $q -RunId $runId -Task $ct -Records $live -MaxBootSec ([int]$q.BootLimit) -CorrelationId $CorrelationId
                    Invoke-SbaRunBootEvidence -Queue $q -Task $ct -Records $live -CorrelationId $CorrelationId
                    if ($screensOn) {
                        Invoke-SbaRunScreenshot -Queue $q -RunId $runId -Task $ct -Records $live -CorrelationId $CorrelationId
                    }
                    if ($vmMaxMinutes -gt 0 -and -not $q.Stopping -and
                        ((Get-Date) - $q.StartedAt).TotalMinutes -gt $vmMaxMinutes) {
                        Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
                            -Message 'A machine exceeded its time limit; stopping its session so the lab can continue' `
                            -Context @{ lab = $q.LabName; vm = [string]$q.Current.Name; maxMinutes = $vmMaxMinutes }
                        $q.Stopping = $true
                        try { [void](Stop-SbaVeeamRotationJob -Job $q.Job -CorrelationId $CorrelationId) } catch {}
                    }
                    continue
                }

                # Finished. Attach the step log, give a failure something to
                # say, make sure the machine ended up with a real verdict, and
                # move the queue on immediately rather than losing a poll
                # interval to the sleep below.
                $recs = @()
                try {
                    $recs = @(Get-SbaVeeamSessionLog -SessionId $s.Id -CorrelationId $CorrelationId)
                    # This session covered one machine, so the log records
                    # that carry no machine-name prefix are still about it.
                    [void](Save-SbaRunVmLog -RunId $runId -LabId $q.LabId -Records $recs `
                                -DefaultVmId ([int]$q.Current.VmId) -DependencyNames @($(if ($q.DepNames) { $q.DepNames })))
                } catch {}

                # Every test off: passed only when something showed it started.
                if (-not $q.Stopping) { [void](Complete-SbaBootOnly -Queue $q -RunId $runId -Records $recs -CorrelationId $CorrelationId) }

                # The machines started with it, one step each on its own log:
                # what Veeam said about them. The first that did not come up
                # decides below whether this machine can be judged at all.
                $depFail = $null
                if ($q.DepNames -and $q.DepNames.Count) {
                    foreach ($dn in @($q.DepNames)) {
                        $dt = $(if ($q.DepResults.ContainsKey($dn)) { $q.DepResults[$dn] } else { $null })
                        $dx = Get-SbaDependencyTaskText -Name $dn -Task $dt
                        if ($q.StepLog) { try { Add-SbaStep -Log $q.StepLog -Phase 'boot' -Title $dx.Title -Detail $dx.Detail -Status $dx.Status } catch {} }
                        if ($dx.Failed -and -not $depFail) { $depFail = [pscustomobject]@{ Name = $dn; What = $dx.What } }
                    }
                }

                # A failed machine has to say WHY somewhere an operator will
                # look. The task session carries six statuses and no text, so
                # the reason exists only in the step log -- while the report,
                # the digest, the History drill-down and Get-SbaFailureHint
                # all read run_vm.error_message, which nothing was filling in.
                #
                # Veeam splits the answer across two records: the step that
                # failed ("app-01 - Powering on") and, separately and
                # without any prefix, the reason ("Error: Results: OS did not
                # boot in the allotted time"). Neither alone is a usable
                # sentence, so both are taken -- first failing step, last
                # stated reason -- and joined into "Powering on: OS did not
                # boot in the allotted time".
                #
                # Written to anything that did not pass, not only to Failed:
                # a machine Veeam reports as NotRunning is about to be swept
                # to Skipped below, and the reason it never ran is worth far
                # more than the generic sentence that sweep would leave.
                $failStep = $null
                $failWhy  = $null
                $vn = [string]$q.Current.Name
                foreach ($rec in $recs) {
                    if (@('Failed','Warning') -notcontains [string]$rec.Outcome) { continue }
                    $t = [string]$rec.Title
                    if (-not $t) { continue }
                    # (?s): Veeam's reason can span lines -- vPower NFS
                    # writes four ("No such file or directory." / "NFS status
                    # code: 2" / "File web-36.vmx doesn't exist" / "Failed
                    # to invoke rpc command"), and a single-line pattern
                    # matched none of it, leaving only "Publishing".
                    if ($t -match '(?s)^\s*Error\s*:\s*(?:Results\s*:\s*)?(.+)$') {
                        $why = Get-SbaCleanVeeamError -Text $Matches[1]
                        # Not every Error record explains anything; see
                        # $script:SbaGenericFailureRecord for the one that
                        # never does. Dropping it leaves the failing step to
                        # stand alone, which is the more useful sentence.
                        if ($t -notmatch $script:SbaGenericFailureRecord) { $failWhy = $why }
                        continue
                    }
                    if (-not $failStep) {
                        # The row already names the machine; the log prefixes
                        # every step title with it as well.
                        if ($vn -and $t.StartsWith($vn + ' - ', [StringComparison]::OrdinalIgnoreCase)) {
                            $t = $t.Substring($vn.Length + 3)
                        }
                        $failStep = $t.Trim()
                    }
                }
                $failText = $null
                if ($failStep -and $failWhy) { $failText = '{0}: {1}' -f $failStep, $failWhy }
                elseif ($failWhy)            { $failText = $failWhy }
                elseif ($failStep)           { $failText = $failStep }
                # A YARA scan that failed or warned said only "Scanning with
                # YARA rule X" (22/12/2026), which reads like the scan broke.
                # When the job log says the rule matched (Get-SbaVeeamScanDetail),
                # that is the reason; any other YARA failure keeps Veeam's words.
                if ($failStep -and $failStep -match '^Scanning with YARA rule (.+)$') {
                    $rule = $Matches[1].Trim()
                    $hit = $recs | Where-Object { [string]$_.Title -match '(?:^| - )Scan detail: The YARA rule matched' } | Select-Object -First 1
                    if ($hit) {
                        $failText = if ([string]$hit.Outcome -eq 'Warning') {
                            'YARA rule {0} matched content in this restore point. The rule carries the SuppressMalwareDetectionNotification tag, so Veeam warned and did not mark the restore point infected. The step log says where the matching files are listed.' -f $rule
                        } else {
                            'YARA rule {0} matched content in this restore point, and Veeam marked it Infected. The step log says where the matching files are listed.' -f $rule
                        }
                    }
                }
                # The same for the malware scan, which said only "Scanning for
                # viruses" (run 237, 22/12/2026: Threat Hunter found a threat).
                if ($failStep -and $failStep -match '^Scanning for viruses') {
                    $hit = $recs | Where-Object { [string]$_.Title -match '(?:^| - )Scan detail: The malware scan found a threat' } | Select-Object -First 1
                    if ($hit) {
                        # Never the word "antivirus" here: Get-SbaFailureHint
                        # reads it as a missing-antivirus setup problem.
                        $who = $(if ([string]$hit.Title -match 'Veeam Threat Hunter') { 'Veeam Threat Hunter' } else { 'The malware scan' })
                        $failText = '{0} found a threat in this restore point, and Veeam recorded a malware detection (Infected) for the machine. The step log says where the infected files and the threat names are listed.' -f $who
                    }
                }
                if ($failText) {
                    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET error_message = COALESCE(error_message, @m)
WHERE run_id = @r AND vm_id = @v
  AND (result IS NULL OR result NOT IN ('Success','Skipped'));
'@ -Params @{ m = $failText; r = $runId; v = [int]$q.Current.VmId })
                }

                # Veeam gave up on the proxy appliance: say what it looked
                # like, taken now if it was not already while Veeam waited.
                if (@($recs | Where-Object { [string]$_.Title -match 'proxy appliance to respond' }).Count -and $null -eq $q.ProxyNote) {
                    try {
                        $q.ProxyNote = Get-SbaProxyApplianceNote -Queue $q -CorrelationId $CorrelationId
                        if ($q.StepLog) { Add-SbaStep -Log $q.StepLog -Phase 'boot' -Title 'The proxy appliance did not answer Veeam' -Detail $q.ProxyNote -Status 'Failed' }
                    } catch {}
                }
                if ($q.ProxyNote) {
                    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET error_message = COALESCE(error_message || ' ', '') || @n
WHERE run_id = @r AND vm_id = @v AND (result IS NULL OR result <> 'Success') AND instr(COALESCE(error_message, ''), @n) = 0;
'@ -Params @{ n = $q.ProxyNote; r = $runId; v = [int]$q.Current.VmId })
                }

                # A machine that did not boot in time on a saturated host: the
                # verdict stands, the note says where to look first.
                if ($failText -and $failText -imatch 'did not boot') {
                    $slow = $null
                    try { $slow = Get-SbaSlowBootNote -Guest $q.GuestLast -BootLimitSec ([int]$q.BootLimit) } catch {}
                    if ($slow) {
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET error_message = error_message || ' ' || @n
WHERE run_id = @r AND vm_id = @v AND error_message IS NOT NULL AND instr(error_message, @n) = 0;
'@ -Params @{ n = $slow; r = $runId; v = [int]$q.Current.VmId })
                        if ($q.StepLog) { try { Add-SbaStep -Log $q.StepLog -Phase 'boot' -Title 'The boot limit may be too short' -Detail $slow -Status 'Warning' } catch {} }
                    }
                    $busy = $null
                    try { $busy = Get-SbaHostBusyNote -LabId ([int]$q.LabId) -Since $q.StartedAt -CorrelationId $CorrelationId } catch {}
                    if ($busy) {
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET error_message = error_message || ' ' || @n
WHERE run_id = @r AND vm_id = @v AND error_message IS NOT NULL AND instr(error_message, @n) = 0;
'@ -Params @{ n = $busy; r = $runId; v = [int]$q.Current.VmId })
                    }
                }

                # An application test that failed with nothing booted beside
                # the machine: SQL, mail, web and Microsoft 365 servers usually
                # need a domain controller or DNS to answer, and none was there.
                # The verdict stands; the note says what may be missing.
                # An SQL Server test that ran with no account given: the note
                # names the setting, since the refusal is about the account.
                if (-not $stopReq) {
                    $acct = $null
                    try {
                        $rr = @(Invoke-SbaDbQuery -Sql 'SELECT rv.test_script, v.role FROM run_vm rv JOIN vm v ON v.id = rv.vm_id WHERE rv.run_id = @r AND rv.vm_id = @v;' -Params @{ r = $runId; v = [int]$q.Current.VmId })
                        if ($rr.Count) {
                            $cid = [string](Get-SbaOrElse (Get-SbaVmTestSettings -VmId ([int]$q.Current.VmId)).Effective['test.appCredential'] '')
                            $acct = Get-SbaAppTestAccountText -TestScript ([string]$rr[0]['test_script']) -Role ([string]$rr[0]['role']) -CredentialId $cid
                        }
                    } catch { $acct = $null }
                    if ($acct) {
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET error_message = CASE WHEN error_message IS NULL OR error_message = '' THEN @n
                         WHEN substr(error_message, -1) IN ('.', '!', '?') THEN error_message || ' ' || @n
                         ELSE error_message || '. ' || @n END
WHERE run_id = @r AND vm_id = @v AND (error_message IS NULL OR instr(error_message, @n) = 0);
'@ -Params @{ n = $acct; r = $runId; v = [int]$q.Current.VmId })
                    }
                }

                if (-not $stopReq -and -not [int]$q.Companions) {
                    try { $dep = Get-SbaLoneAppTestNote -RunId $runId -VmId ([int]$q.Current.VmId) } catch { $dep = $null }
                    if ($dep) {
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET error_message = CASE WHEN error_message IS NULL OR error_message = '' THEN @n
                         WHEN substr(error_message, -1) IN ('.', '!', '?') THEN error_message || ' ' || @n
                         ELSE error_message || '. ' || @n END
WHERE run_id = @r AND vm_id = @v AND (error_message IS NULL OR instr(error_message, @n) = 0);
'@ -Params @{ n = $dep; r = $runId; v = [int]$q.Current.VmId })
                    }
                }

                # A machine the OPERATOR stopped was not tested, so it must
                # not be recorded as a failure: Veeam reports a cancelled task
                # as Failed, and that would both libel the backup and take the
                # machine out of this cycle's pool. A machine that genuinely
                # passed before the stop landed keeps its pass.
                if ($stopReq) {
                    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped',
                  error_message = @m
WHERE run_id = @r AND vm_id = @v AND (result IS NULL OR result <> 'Success');
'@ -Params @{ m = ('Stopped by {0} before this machine finished' -f $(if ($stopName) { $stopName } else { 'an operator' }))
              r = $runId; v = [int]$q.Current.VmId })
                }

                # The per-machine time limit stopped it, which Veeam also
                # reports as Failed. The limit exists for hangs (storage that
                # stopped answering), so it is not a verdict on the backup:
                # Not verified, tried first next run. A pass before the stop
                # landed keeps its pass.
                if (-not $stopReq -and $q.Stopping) {
                    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v AND (result IS NULL OR result NOT IN ('Success','Warning'));
'@ -Params @{ m = ('Stopped: this machine took longer than the per-machine time limit ({0} minutes).' -f $vmMaxMinutes)
              r = $runId; v = [int]$q.Current.VmId })
                }

                # The lab failed, not the machine: Not verified, back to the
                # pool and first next run. Two in a row and the lab is given
                # up for the rest of the run; its queue goes to other labs.
                $labFault = (-not $stopReq -and -not $q.Stopping -and $failText -and $failText -imatch $script:SbaLabFaultPattern)
                if ($labFault) {
                    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified',
                  error_message = @p || COALESCE(error_message, @m)
WHERE run_id = @r AND vm_id = @v AND (result IS NULL OR result NOT IN ('Success','Warning'));
'@ -Params @{ p = ('The lab failed, not the machine (lab {0}): ' -f $q.LabName); m = $failText; r = $runId; v = [int]$q.Current.VmId })
                    $q.LabFaults = [int]$q.LabFaults + 1
                    if ($q.LabFaults -ge 2 -and $q.Pending.Count -gt 0) { $q.Tripped = $true }
                } elseif ($s.Result -or $tasks.Count) {
                    $q.LabFaults = 0
                }

                # A dependency that did not come up: Veeam abandons the rest
                # of the group, so this machine either never booted or ran
                # without the server it needs. Either way its result says
                # nothing about its backup -- NotVerified, back to the pool,
                # the dependency named. A pass that happened anyway stands.
                # A lab fault or an operator stop already said what happened.
                if ($depFail -and -not $labFault -and -not $stopReq -and -not $q.Stopping) {
                    $dm = ('Not verified: {0}, started with it, did not come up in the lab ({1}), so {2} could not be judged. See {0}''s own record.' -f `
                              $depFail.Name, $depFail.What, [string]$q.Current.Name)
                    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = @m
WHERE run_id = @r AND vm_id = @v AND (result IS NULL OR result NOT IN ('Success','Warning'));
'@ -Params @{ m = $dm; r = $runId; v = [int]$q.Current.VmId })
                    Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'A dependency did not come up; machine not verified' `
                        -Context @{ lab = $q.LabName; vm = [string]$q.Current.Name; dependency = $depFail.Name; what = $depFail.What }
                }

                $noVerdict = $(if ($stopReq) {
                    'Stopped before this machine finished.'
                } elseif ($q.Stopping) {
                    'Stopped: this machine took longer than the per-machine time limit.'
                } else {
                    'Veeam finished the session without reporting a result for this machine.'
                })
                [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped', error_message = COALESCE(error_message, @m)
WHERE run_id = @r AND vm_id = @v
  AND (result IS NULL OR result NOT IN ('Success','Warning','Failed','Skipped','NotVerified'));
'@ -Params @{ m = $noVerdict; r = $runId; v = [int]$q.Current.VmId })

                [void]$labResults.Add([pscustomobject]@{
                    LabName = $q.LabName; JobName = $q.JobName
                    VmName  = [string]$q.Current.Name
                    Result  = $s.Result; SessionId = $s.Id
                })
                Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Machine finished' `
                    -Context @{ lab = $q.LabName; vm = [string]$q.Current.Name; result = $s.Result
                                sessionId = $s.Id; remaining = $q.Pending.Count }

                $q.Current          = $null
                $q.CurrentVeeamName = ''
                $q.Stopping         = $false
                if ($q.Tripped) {
                    $trip = Move-SbaQueueAfterLabFault -Queue $q -LabQueues $labQueues -NewQueue $newQueue -RunId $runId `
                                -Fault $failText -CorrelationId $CorrelationId
                    if ($trip) { [void]$labTrips.Add($trip) }
                    $q.Done = $true
                    continue
                }
                if (-not (Start-SbaLabQueueNext -Queue $q -RunId $runId -CorrelationId $CorrelationId)) {
                    $q.Done = $true
                }
                & $afterNext $q
            } catch {
                # A poll that fails is retried; it must never lose the lab.
                Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Poll failed for a lab; will retry' `
                    -Context @{ lab = $q.LabName; error = $_.Exception.Message }
            }
        }

        # Proof of life for Repair-SbaStaleRuns. Written every poll so a run
        # that legitimately crosses midnight is never mistaken for one whose
        # process died -- the two are indistinguishable by date alone.
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE run SET heartbeat_utc = @h WHERE id = @r;' `
                    -Params @{ h = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); r = $runId })

        if ((@($labQueues | Where-Object { -not $_.Done })).Count -eq 0) { break }
        # A copy on its way up is looked at more often: its picture is due
        # seconds after the ping (Invoke-SbaRunScreenshot).
        Start-Sleep -Seconds $(if (@($labQueues | Where-Object { -not $_.Done -and (($screensOn -and $_.ShotFast) -or $_.BootFast) }).Count) { [Math]::Min(4, $pollSec) } else { $pollSec })
    }

    # --- 6. Deadline handling --------------------------------------------
    $timedOut = @($labQueues | Where-Object { -not $_.Done })
    foreach ($a in $timedOut) {
        Write-SbaLogError -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'Run exceeded its maximum duration; stopping the lab job' `
            -Context @{ lab = $a.LabName; job = $a.JobName; maxMinutes = $maxMinutes
                        inFlight = [string]$(if ($a.Current) { $a.Current.Name } else { '-' })
                        queued = $a.Pending.Count }
        if ($a.Job) { try { [void](Stop-SbaVeeamRotationJob -Job $a.Job -CorrelationId $CorrelationId) } catch {} }
    }

    # Anything still without a real outcome was not verified.
    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run_vm SET state = 'Skipped', result = 'Skipped',
                  error_message = COALESCE(error_message, @why)
WHERE run_id = @r AND (result IS NULL OR result NOT IN ('Success','Warning','Failed','Skipped','NotVerified'));
'@ -Params @{ r = $runId
              why = $(if ($stopReq) { 'Not verified: the run was stopped' }
                      else { 'Not verified before the run reached its time limit' }) })

    # --- 6b. Reconcile what Veeam verified against what we asked for ------
    #
    # Each session's application group named exactly one machine, so this
    # should now never fire. It stays because it is cheap and because the
    # failure it guards against was invisible for as long as it existed:
    # Update-SbaRunVmFromTask only ever UPDATEs, so a machine Veeam booted
    # but the run never selected leaves no row at all, and the console
    # reports the quota it asked for while Veeam quietly does more.
    #
    # That is exactly how the linked-job defect was found on 2026-09-10 --
    # from the Veeam console, not from here. Run 16 asked for three machines
    # and verified four; the extra one's exclusion read IsExcluded = True at
    # the time and Veeam booted it anyway. A silent divergence between what
    # the tool asked for and what ran is the one thing this product cannot
    # afford, so it is checked on every run regardless of mechanism.
    $unexpected = New-Object System.Collections.Generic.List[string]
    foreach ($a in $labQueues) {
        foreach ($seen in $a.Seen) {
            if ($a.Scheduled -notcontains $seen) {
                [void]$unexpected.Add(('{0} (in {1})' -f $seen, $a.LabName))
            }
        }
    }

    $notes = $null
    if ($unexpected.Count -gt 0) {
        $notes = ('Veeam verified {0} this run did not select: {1}. The counts below cover only the selected machines. ' +
                  'Check the SureBackup job in the Veeam console for members this tool did not put there.') -f `
                  (Format-SbaCount -N $unexpected.Count -One 'machine'), ($unexpected -join ', ')
        Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
            -Message 'Veeam verified machines that were not selected for this run' `
            -Context @{ runId = $runId; unexpected = ($unexpected -join ', ') }
    }

    if ($labTrips.Count) {
        $tripNote = ($labTrips -join ' ')
        $notes = $(if ($notes) { $tripNote + ' ' + $notes } else { $tripNote })
    }

    # --- 6c. Leave nothing of ours in VBR ----------------------------------
    # The lab's SureBackup job and application group served this run's
    # machines one after another; they go now, and the next run builds them
    # again. Only the labs this run used: the other copy of this tool on the
    # same server may be using another lab right now.
    foreach ($a in $labQueues) {
        try {
            $gone = @(Remove-SbaVeeamRotationObjects -VbrLabId ([string]$a.VbrLabId) -LabName ([string]$a.LabName) -CorrelationId $CorrelationId)
            if ($gone.Count) {
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET sb_job_id = NULL, sb_job_name = NULL WHERE id = @id;' -Params @{ id = [int]$a.LabId })
                Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId `
                    -Message 'Removed this run''s SureBackup objects from VBR' -Context @{ lab = $a.LabName; removed = ($gone -join ', ') }
            }
        } catch {
            Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $CorrelationId `
                -Message 'Could not remove this run''s SureBackup objects; the next run reuses them' -Context @{ lab = $a.LabName; error = $_.Exception.Message }
        }
    }

    # A stopped run is 'aborted', not 'completed': the day's work was cut
    # short on purpose, and New-SbaRun lets a later trigger carry the day on
    # from an aborted run precisely so this does not cost the whole day.
    if ($stopReq) {
        $stopNote = 'Stopped by {0}. Machines that had not finished were returned to the pool.' -f `
                        $(if ($stopName) { $stopName } else { 'an operator' })
        $notes = $(if ($notes) { $stopNote + ' ' + $notes } else { $stopNote })
    }
    $status = if ($stopReq -or $timedOut.Count) { 'aborted' } else { 'completed' }
    $final  = Complete-SbaRun -RunId $runId -Status $status -Notes $notes
    Set-SbaRunBeat -RunId 0
    if ($screensOn) { try { [void](Invoke-SbaScreenRetention -CorrelationId $CorrelationId) } catch {} }

    $sw.Stop()
    $result.DurationSec = [int]$sw.Elapsed.TotalSeconds
    $result.Status = $status
    # Labs carries the same per-lab rollup here as on the dry-run path, so a
    # caller never has to ask which shape it got. The per-machine sessions
    # are a separate field rather than overloading it.
    $result.Labs     = $placement.Labs
    $result.Sessions = $labResults.ToArray()

    Write-SbaLogInfo -Component 'Orchestrator' -CorrelationId $CorrelationId -Message 'Run finished' `
        -Context @{
            runId = $runId; status = $status; durationSec = $result.DurationSec
            selected = [int](Get-SbaOrElse $final['selected'] 0)
            passed   = [int](Get-SbaOrElse $final['passed'] 0)
            warned   = [int](Get-SbaOrElse $final['warned'] 0)
            failed   = [int](Get-SbaOrElse $final['failed'] 0)
            skipped  = [int](Get-SbaOrElse $final['skipped'] 0)
        }

    return [pscustomobject]$result
}

# endregion
