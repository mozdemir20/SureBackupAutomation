#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Rotation ----------------------------------------------------------
#
# The sweep. This is what the tool exists for.
#
# Veeam's own answer to "verify a subset" is ProcessRandomMachines +
# RandomMachinesMaxCount, which re-rolls the dice on every run. Over a month
# that verifies some VMs repeatedly and others never -- it offers no coverage
# guarantee at all. (SureBackup Job - Production Environment on this very
# server is configured exactly that way: random, max 7.)
#
# Here the randomness is drawn from a POOL that shrinks: each night's picks come
# only from VMs not yet verified in the current cycle and round. The pool, not
# the randomness, is what guarantees that every VM is covered exactly once per
# round. Uniform random selection from a shrinking pool is equivalent to
# walking a random permutation, but pool-based is robust to the estate changing
# mid-cycle -- VMs added, deleted, excluded or newly protected all just change
# the pool.
#
# Every night's draw is seeded and the seed is stored on the run, so any past
# selection can be reproduced exactly when investigating.

function Get-SbaCyclePeriod {
    <#
    .SYNOPSIS
        Start/end dates and label for the cycle containing a given date.
    #>
    [CmdletBinding()]
    param(
        [datetime]$Date = (Get-Date).Date,
        [string]$Mode,
        [int]$RollingDays
    )
    if (-not $Mode)        { $Mode        = [string](Get-SbaSetting -Key 'rotation.cycleMode') }
    if (-not $RollingDays) { $RollingDays = [int](Get-SbaSetting -Key 'rotation.rollingDays') }
    if ($RollingDays -lt 1) { $RollingDays = 30 }

    if ($Mode -eq 'rollingDays') {
        # Anchored on the active cycle, so a restart does not shift the
        # window under the operator's feet -- but only when that cycle is a
        # rolling window of the SAME length. Anchoring on anything else is
        # the 2026-09-30 bug: switching from calendar month to "every 5
        # days" stepped five days at a time from 1 September, landed on a
        # window that had already run four of its five days, and opened it
        # empty -- "0 verified, 1 day left, raise the quota to 22". A new
        # rhythm starts today, with its whole length ahead of it.
        $existing = @(Invoke-SbaDbQuery -Sql "SELECT label, period_start, period_end FROM cycle WHERE status = 'active' ORDER BY id DESC LIMIT 1;")
        $start = $Date
        if ($existing.Count -and ([string]$existing[0]['label']).StartsWith('rolling-')) {
            $s0 = ([datetime]$existing[0]['period_start']).Date
            $len = [int](([datetime]$existing[0]['period_end']).Date - $s0).TotalDays + 1
            # One day ahead is allowed: a Start over taken after tonight's run
            # opens its window tomorrow, and until then today belongs to it
            # (Start-SbaCycleOver). Without this, today's first page load
            # opened yet another window starting today.
            if ($len -eq $RollingDays -and $s0 -le $Date.AddDays(1)) { $start = $s0 }
        }
        while ($Date -ge $start.AddDays($RollingDays)) { $start = $start.AddDays($RollingDays) }
        $end = $start.AddDays($RollingDays - 1)
        $label = 'rolling-{0}' -f $start.ToString('yyyy-MM-dd')
    } else {
        $start = Get-Date -Year $Date.Year -Month $Date.Month -Day 1 -Hour 0 -Minute 0 -Second 0
        $end   = $start.AddMonths(1).AddDays(-1)
        $label = $start.ToString('yyyy-MM')
    }
    return [pscustomobject]@{
        Label        = $label
        Start        = $start.Date
        End          = $end.Date
        DaysInPeriod = [int](($end.Date - $start.Date).TotalDays) + 1
    }
}

function Get-SbaEligibleVmCount {
    [CmdletBinding()]
    [OutputType([int])]
    param()
    return [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql `
        'SELECT COUNT(*) FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0;') 0)
}

function Move-SbaRunsIntoCycle {
    <#
    .SYNOPSIS
        Hands the runs of the cycle being closed that fall inside the new
        cycle's dates over to the new cycle.
    .DESCRIPTION
        A cycle closes for one of two reasons. Its period ended, and then its
        runs lie before the next one starts and nothing here matches. Or the
        operator changed rotation.cycleMode or the window length, and then the
        old and the new cycle cover the same days. Coverage and the pool count
        only the active cycle's runs, so in the second case a machine verified
        this morning dropped out of both: a customer verified 1 of 5 machines
        under "2026-10", switched to a 30-day window ten minutes later, and the
        dashboard showed 0% coverage with all 5 still in the pool
        (sba-diag-20261001-113231, 01/10/2026).

        Only the cycle that is active right now gives runs away -- never an
        older, closed one -- and the moved runs take the receiving cycle's
        current round, so they count toward the round being worked on.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$CycleId,
        [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End
    )
    $n = Invoke-SbaDbNonQuery -Sql @'
UPDATE run
SET    cycle_id = @to,
       round    = (SELECT round FROM cycle WHERE id = @to)
WHERE  cycle_id <> @to
  AND  cycle_id IN (SELECT id FROM cycle WHERE status = 'active')
  AND  run_date BETWEEN @s AND @e;
'@ -Params @{ to = $CycleId; s = $Start.ToString('yyyy-MM-dd'); e = $End.ToString('yyyy-MM-dd') }
    if ([int](Get-SbaOrElse $n 0) -gt 0) {
        Write-SbaLogInfo -Component 'Rotation' -Message 'Runs carried into the new cycle' `
            -Context @{ cycleId = $CycleId; runs = [int]$n }
    }
}

function Get-SbaCurrentCycle {
    <#
    .SYNOPSIS
        The active cycle for today, created on first use.
    #>
    [CmdletBinding()]
    param([datetime]$Date = (Get-Date).Date)

    $period = Get-SbaCyclePeriod -Date $Date
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM cycle WHERE label = @l;' -Params @{ l = $period.Label })
    if ($rows.Count) {
        $c = $rows[0]

        # Reassert the invariant on the way out, not only when a cycle is
        # created. Switching rotation.cycleMode back to a period that already
        # has a row returned that row as "current" while it still said
        # 'completed' -- and left the cycle from the other mode marked
        # 'active'. Nothing crashed, but the active flag then pointed at a
        # cycle nobody was running, and Get-SbaCyclePeriod anchors the rolling
        # window on exactly that flag.
        if ([string]$c['status'] -ne 'active') {
            Move-SbaRunsIntoCycle -CycleId ([int]$c['id']) -Start ([datetime]$c['period_start']) -End $period.End
            [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'active' WHERE id = @i;" -Params @{ i = [int]$c['id'] })
            $c['status'] = 'active'
        }
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'completed' WHERE status = 'active' AND id <> @i;" `
                    -Params @{ i = [int]$c['id'] })

        # A rolling window that starts today can have its length changed
        # today (5 days, then 7): same start, same label, new end. Keep the
        # row -- this morning's verifications still count -- and move its end.
        # Its More often times (23/11/2026), fixed the first time it is used
        # after the column arrived: the setting as it is now.
        if ($c['often_times'] -is [DBNull] -or $null -eq $c['often_times']) {
            $ot = Get-SbaOftenTimes
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET often_times = @n WHERE id = @i;' -Params @{ n = $ot; i = [int]$c['id'] })
            $c['often_times'] = $ot
        }

        if ($period.Label.StartsWith('rolling-') -and ([datetime]$c['period_end']).Date -ne $period.End) {
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET period_end = @e WHERE id = @i;' `
                        -Params @{ e = $period.End.ToString('yyyy-MM-dd'); i = [int]$c['id'] })
            $c['period_end'] = $period.End.ToString('yyyy-MM-dd')
        }

        return [pscustomobject]@{
            Id           = [int]$c['id']
            Label        = [string]$c['label']
            Start        = ([datetime]$c['period_start']).Date
            End          = ([datetime]$c['period_end']).Date
            DaysInPeriod = $period.DaysInPeriod
            QuotaPerDay  = [int]$c['quota_per_day']
            Round        = [int]$c['round']
            VmTotal      = [int](Get-SbaOrElse $c['vm_total'] 0)
            Status       = [string]$c['status']
            OftenTimes   = [int]$c['often_times']
        }
    }

    $universe = Get-SbaEligibleVmCount
    $quota    = [int](Get-SbaSetting -Key 'rotation.quotaPerDay')
    if ($quota -le 0) {
        $quota = [int][Math]::Ceiling($universe / [double][Math]::Max(1, $period.DaysInPeriod))
        if ($quota -lt 1) { $quota = 1 }
    }

    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO cycle (label, period_start, period_end, quota_per_day, round, vm_total, status, often_times)
VALUES (@l, @s, @e, @q, 1, @t, 'active', @ot);
'@ -Params @{
        l = $period.Label
        s = $period.Start.ToString('yyyy-MM-dd')
        e = $period.End.ToString('yyyy-MM-dd')
        q = $quota
        t = $universe
        ot = (Get-SbaOftenTimes)
    })

    # Inserted active first so the cycle it replaces can hand over the runs
    # that fall in this period; only then is that one closed, so exactly one
    # stays active.
    $newId = [int](Invoke-SbaDbScalar -Sql 'SELECT id FROM cycle WHERE label = @l;' -Params @{ l = $period.Label })
    Move-SbaRunsIntoCycle -CycleId $newId -Start $period.Start -End $period.End
    [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'completed' WHERE status = 'active' AND label <> @l;" `
                -Params @{ l = $period.Label })

    Write-SbaLogInfo -Component 'Rotation' -Message 'New cycle opened' `
        -Context @{ label = $period.Label; quota = $quota; universe = $universe; days = $period.DaysInPeriod }

    return (Get-SbaCurrentCycle -Date $Date)
}

# What "still in the pool" means, written once.
#
# Get-SbaRotationPool and Get-SbaRotationPoolCount have to agree EXACTLY --
# the first decides what tonight draws from, the second is what the console
# and the quota advice report as remaining -- and two copies of a predicate
# this shaped would eventually drift, at which point the dashboard would
# quietly disagree with the sweep about how much is left. Only v.* is
# referenced, so either query can put its own FROM and JOINs in front.
#
# A machine powered off in production has no address in VMware Tools, so a
# dynamic lab cannot be mapped for it (Get-SbaDynamicLabMapping). Once that
# has stopped it this round, and while it stays off, it waits for the next
# round: drawn again every night it took the whole quota, three nights a
# machine, and held the round open (customer bundle 23/10/2026). The text
# matched is Get-SbaDynamicLabMapping's own message.
#
# The same for a machine its dependency keeps from being judged (17/11/2026):
# a domain controller that lost its restore point leaves the Exchange server
# that needs it NotVerified every night, and drawn again every night, so the
# pool never emptied. After three such nights in a round it waits for the next
# round; the result stays visible as Not verified, and it is not counted as
# verified (see Unreached in Get-SbaQuotaRecommendation).
#
# The same for a machine with every test off that nothing showed starting
# (Complete-SbaBootOnly, 24/11/2026): tried once a round.
#
# Test frequency (22/11/2026, two frequencies since 23/11/2026): "verified"
# means verified in the machine's OWN period, not in the cycle. A 'normal'
# (Standard) machine's period is the cycle, as it always was; an 'often' one's
# is the part of the cycle today is in -- the cycle is cut into
# rotation.oftenTimes equal parts (Get-SbaFrequencyContext). Every machine
# left 'normal' -- every machine after the upgrade -- reads exactly as
# before. Anything else stored (the 'seldom' of 22/11) reads as 'normal'.
$script:SbaFreqSql  = "(CASE WHEN v.test_frequency = 'often' THEN 'often' ELSE 'normal' END)"
$script:SbaProvenInPeriodSql = @"
(   ($($script:SbaFreqSql) <> 'often' AND v.id IN (
        SELECT rv.vm_id FROM run_vm rv JOIN run r ON r.id = rv.run_id
        WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result IN ('Success','Warning','Failed')))
 OR ($($script:SbaFreqSql) = 'often' AND v.id IN (
        SELECT rv.vm_id FROM run_vm rv JOIN run r ON r.id = rv.run_id
        WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result IN ('Success','Warning','Failed')
          AND  r.run_date BETWEEN @hs AND @he)))
"@
# The day by which the machine has to be verified in its period.
$script:SbaDueDateSql = @"
CASE WHEN $($script:SbaFreqSql) = 'often' THEN @he ELSE @ce END
"@
$script:SbaRotationPoolPredicate = @"
WHERE  v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0
  AND  NOT $($script:SbaProvenInPeriodSql)
"@ + @'

  AND  NOT (COALESCE(v.power_state, '') <> 'POWERED_ON' AND v.id IN (
        SELECT rv.vm_id FROM run_vm rv
        JOIN   run r ON r.id = rv.run_id
        WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result = 'NotVerified'
          AND  rv.error_message LIKE '%could not be read from VMware Tools%'))
  AND  v.id NOT IN (
        SELECT rv.vm_id FROM run_vm rv
        JOIN   run r ON r.id = rv.run_id
        WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result = 'NotVerified'
          AND  (rv.error_message LIKE 'Cannot be verified: every test of this machine is off%' OR rv.error_message LIKE 'Cannot be proven: every test of this machine is off%'))
  AND  v.id NOT IN (
        SELECT rv.vm_id FROM run_vm rv
        JOIN   run r ON r.id = rv.run_id
        WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result = 'NotVerified'
          AND  rv.error_message LIKE '%started with it%'
        GROUP  BY rv.vm_id HAVING COUNT(*) >= 3)
'@

# How many parts a cycle of $Days days is cut into for the 'often' machines
# (23/11/2026): rotation.oftenTimes (2, 3 or 4), fewer when a part would be
# shorter than 3 days. Two parts keep the rule of 22/11: any cycle of two days
# or more has halves. One part means 'often' is the same as 'normal'.
$script:SbaMinPartDays = 3
function Get-SbaOftenTimes {
    [CmdletBinding()]
    [OutputType([int])]
    param()
    $n = 2
    try { $n = [int](Get-SbaOrElse (Get-SbaSetting -Key 'rotation.oftenTimes') 2) } catch {}
    return [Math]::Max(2, [Math]::Min(4, $n))
}
function Get-SbaCycleParts {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][int]$Days, [int]$Times = (Get-SbaOftenTimes))
    $n = [Math]::Max(2, [Math]::Min(4, $Times))
    while ($n -gt 2 -and [Math]::Floor($Days / $n) -lt $script:SbaMinPartDays) { $n-- }
    if ($n -eq 2 -and $Days -lt 2) { $n = 1 }
    return $n
}
# The first day of each part, as offsets from the cycle's first day: part i
# begins on day floor(i * D / N). With two parts that is floor(D/2), the
# split of 22/11.
function Get-SbaPartOffsets {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Days, [Parameter(Mandatory)][int]$Parts)
    return @(for ($i = 0; $i -lt $Parts; $i++) { [int][Math]::Floor($i * $Days / [double]$Parts) })
}

function Get-SbaFrequencyContext {
    <#
    .SYNOPSIS
        Where a day stands for every test frequency: the cycle, and the part
        of it an 'often' machine is in.
    .DESCRIPTION
        One answer for the pool, its count, the quota advice, the machines'
        due dates and the plan, so none of them can disagree about a period.
        The parts are by date (Get-SbaCycleParts, Get-SbaPartOffsets). A
        cycle too short for parts has one, and 'often' is then the same as
        'normal'.

        The names of 22/11 are kept for the current part: HalfStart and
        HalfEnd are its first and last day, Half its number (1..Parts, 0 when
        there are no parts), Split the first day of the part after it (the day
        after the cycle when it is the last).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Cycle,
        [datetime]$Date = (Get-Date).Date,
        [int]$Round
    )
    if (-not $PSBoundParameters.ContainsKey('Round')) { $Round = [int]$Cycle.Round }
    $cs = ([datetime]$Cycle.Start).Date; $ce = ([datetime]$Cycle.End).Date
    $days = [int]($ce - $cs).TotalDays + 1
    # The cycle's own N (23/11/2026): fixed when it began, so a change of the
    # setting moves no part of a cycle already running. The setting is the
    # next cycle's (NextTimes).
    $setting = Get-SbaOftenTimes
    $times = $(if ($Cycle.PSObject.Properties['OftenTimes'] -and [int]$Cycle.OftenTimes -ge 2) { [Math]::Min(4, [int]$Cycle.OftenTimes) } else { $setting })
    $parts = Get-SbaCycleParts -Days $days -Times $times
    $halves = ($parts -ge 2)
    $starts = @(Get-SbaPartOffsets -Days $days -Parts $parts | ForEach-Object { $cs.AddDays($_) })
    $half = 1
    for ($i = 0; $i -lt $starts.Count; $i++) { if ($Date.Date -ge $starts[$i]) { $half = $i + 1 } }
    $hs = $starts[$half - 1]
    $he = $(if ($half -lt $parts) { $starts[$half].AddDays(-1) } else { $ce })
    $split = $(if ($half -lt $parts) { $starts[$half] } else { $ce.AddDays(1) })
    if (-not $halves) { $half = 0 }

    $cycles = @(Invoke-SbaDbQuery -Sql 'SELECT id, period_start, period_end, often_times FROM cycle ORDER BY period_start, id;')
    $ord = -1
    for ($i = 0; $i -lt $cycles.Count; $i++) { if ([int]$cycles[$i]['id'] -eq [int]$Cycle.Id) { $ord = $i; break } }
    if ($ord -lt 0) { $ord = $cycles.Count }
    $prev = $(if ($ord -gt 0 -and $ord -le $cycles.Count) { $cycles[$ord - 1] } else { $null })
    $next = $null
    try { $next = Get-SbaCyclePeriod -Date $ce.AddDays(1) } catch {}
    $nextEnd = $(if ($next) { $next.End } else { $ce.AddDays($days) })

    return [pscustomobject]@{
        CycleId     = [int]$Cycle.Id
        Round       = $Round
        Start       = $cs
        End         = $ce
        Days        = $days
        HasHalves   = $halves
        Parts       = $parts
        Times       = $times
        NextTimes   = $setting
        PrevTimes   = $(if ($prev -and -not ($prev['often_times'] -is [DBNull]) -and $null -ne $prev['often_times']) { [int]$prev['often_times'] } else { $times })
        PartStarts  = $starts
        Split       = $split
        Half        = $half
        HalfStart   = $hs
        HalfEnd     = $he
        PrevCycleId = $(if ($prev) { [int]$prev['id'] } else { 0 })
        PrevStart   = $(if ($prev) { ([datetime]$prev['period_start']).Date } else { $null })
        PrevEnd     = $(if ($prev) { ([datetime]$prev['period_end']).Date } else { $null })
        # Whether the cycle before ran its whole length. A Start over or a
        # change of cycle length opens the new cycle while the old one's
        # dates still run on, so the old one overlaps it and was cut short:
        # nobody can have missed a period that never got to finish.
        PrevFull    = $(if ($prev) { ([datetime]$prev['period_end']).Date -lt $cs } else { $false })
        Ordinal     = $ord
        NextEnd     = $nextEnd.Date
        Cycles      = $cycles
    }
}

function Get-SbaFrequencySql {
    # The shared SQL fragments, for the modules that read a machine's period
    # (the dashboard): the same text the pool runs, never a copy of it.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('Freq', 'Proven', 'DueDate')][string]$Part)
    switch ($Part) {
        'Freq'    { $script:SbaFreqSql }
        'Proven'  { $script:SbaProvenInPeriodSql }
        'DueDate' { $script:SbaDueDateSql }
    }
}

function Resolve-SbaFrequencyContext {
    # The context a pool call was given, or the one for its cycle and round.
    # A round other than the cycle's own is the look ahead of
    # Select-SbaRotationVms (the round the run would roll over into).
    [CmdletBinding()]
    param([int]$CycleId, [int]$Round, [datetime]$Date = (Get-Date).Date, $Context)
    if ($Context) {
        if ($Round -and [int]$Context.Round -ne $Round) {
            $c = $Context.PSObject.Copy(); $c.Round = $Round; return $c
        }
        return $Context
    }
    $cycle = Get-SbaCurrentCycle -Date $Date
    if (-not $CycleId) { $CycleId = $cycle.Id; $Round = $cycle.Round }
    if (-not $Round) { $Round = $cycle.Round }
    $row = $cycle
    if ($CycleId -ne $cycle.Id) {
        $r = @(Invoke-SbaDbQuery -Sql 'SELECT id, period_start, period_end, round, often_times FROM cycle WHERE id = @i;' -Params @{ i = $CycleId })
        if ($r.Count) { $row = [pscustomobject]@{ Id = $CycleId; Start = ([datetime]$r[0]['period_start']).Date; End = ([datetime]$r[0]['period_end']).Date; Round = $Round
                                                  OftenTimes = $(if ($r[0]['often_times'] -is [DBNull]) { 0 } else { [int]$r[0]['often_times'] }) } }
    }
    return (Get-SbaFrequencyContext -Cycle ([pscustomobject]@{ Id = $CycleId; Start = $row.Start; End = $row.End; Round = $Round; OftenTimes = [int]$row.OftenTimes }) -Date $Date -Round $Round)
}

function Get-SbaFrequencyParams {
    # The SQL parameters $script:SbaProvenInPeriodSql and $script:SbaDueDateSql read.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context)
    $f = 'yyyy-MM-dd'
    return @{
        c   = [int]$Context.CycleId
        rd  = [int]$Context.Round
        hs  = $Context.HalfStart.ToString($f)
        he  = $Context.HalfEnd.ToString($f)
        ce  = $Context.End.ToString($f)
    }
}

function Get-SbaRotationPoolCount {
    <#
    .SYNOPSIS
        How many VMs are still in the pool, without materialising them.
    .DESCRIPTION
        Get-SbaQuotaRecommendation only ever wanted the number, and it was
        getting it from Get-SbaRotationPool -- fifteen columns per eligible
        machine, each row marshalled into an ordered hashtable, on every
        dashboard load, to be used for nothing but .Count. Unnoticeable
        against this estate's seventeen machines and distinctly not so
        against the 695-VM customer estate in the 1.2.0 notes.

        -Through counts only the machines due by that day (their period ends
        on it or before): the quota advice wants those of the current part.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [int]$CycleId,
        [int]$Round,
        [datetime]$Date = (Get-Date).Date,
        [Nullable[datetime]]$Through,
        $Context
    )
    $ctx = Resolve-SbaFrequencyContext -CycleId $CycleId -Round $Round -Date $Date -Context $Context
    $prm = Get-SbaFrequencyParams -Context $ctx
    $sql = @('SELECT COUNT(*) FROM vm v', $script:SbaRotationPoolPredicate) -join [Environment]::NewLine
    if ($null -ne $Through) {
        $sql += [Environment]::NewLine + ('  AND ({0}) <= @thr' -f $script:SbaDueDateSql)
        $prm['thr'] = ([datetime]$Through).ToString('yyyy-MM-dd')
    }
    return [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql ($sql + ';') -Params $prm) 0)
}

function Get-SbaRotationPool {
    <#
    .SYNOPSIS
        VMs not yet verified in the current cycle and round.
    .DESCRIPTION
        A VM counts as verified for pool purposes when it produced a real
        outcome -- Success, Warning or Failed. A Failed VM is deliberately
        included in that set: it HAS been tested, the answer was just bad news,
        and re-testing it every night in place of untested machines would
        destroy the coverage guarantee. Failures are surfaced in the digest and
        the dashboard instead, for the operator to act on.

        Rows that never ran (Skipped, NotRunning) are not treated as verified,
        so a VM that could not be placed returns to the pool automatically.
    #>
    [CmdletBinding()]
    param(
        [int]$CycleId,
        [int]$Round,
        [datetime]$Date = (Get-Date).Date,
        $Context
    )
    $ctx = Resolve-SbaFrequencyContext -CycleId $CycleId -Round $Round -Date $Date -Context $Context
    # Joined with newlines, never concatenated bare: a here-string does not
    # keep its closing newline, so '... v.id' + 'WHERE ...' produces
    # 'v.idWHERE' and SQLite rejects it.
    $sql = @(
        'SELECT v.id, v.vcenter, v.moref, v.name, v.cpu_count, v.memory_mib, v.provisioned_bytes,'
        '       v.backup_job_id, v.backup_job_name, v.repository_name, v.role, v.guest_os, v.guest_family,'
        '       v.latest_rp_utc, ver.verify_count, ver.last_verified_date,'
        ('       {0} AS test_frequency, ({1}) AS due_date,' -f $script:SbaFreqSql, $script:SbaDueDateSql)
        # Tries this round that infrastructure kept from being a verdict.
        '       (SELECT COUNT(*) FROM run_vm nv JOIN run nr ON nr.id = nv.run_id'
        '         WHERE nv.vm_id = v.id AND nv.result = ''NotVerified'' AND nr.cycle_id = @c AND nr.round = @rd) AS nv_tries,'
        # Every draw this round that ended without one, no lab for it included.
        '       (SELECT COUNT(*) FROM run_vm lv JOIN run lr ON lr.id = lv.run_id'
        '         WHERE lv.vm_id = v.id AND lv.result IN (''NotVerified'',''Skipped'',''NotRunning'') AND lr.cycle_id = @c AND lr.round = @rd) AS lost_draws'
        'FROM   vm v'
        'LEFT JOIN v_vm_verification ver ON ver.vm_id = v.id'
        $script:SbaRotationPoolPredicate
        'ORDER BY v.name COLLATE NOCASE;'
    ) -join [Environment]::NewLine
    return (Invoke-SbaDbQuery -Sql $sql -Params (Get-SbaFrequencyParams -Context $ctx))
}

function Get-SbaVmDue {
    <#
    .SYNOPSIS
        Every present machine with its test frequency, the period it is in,
        the day it is due by, whether that period has proven it, and whether
        it is Overdue.
    .DESCRIPTION
        Due and proven are read with the very SQL the pool uses, so a machine
        listed as not proven here is the one tonight's draw can pick.

        Overdue: the period BEFORE this one ended without a verification and
        this one has not had one yet either. Only when that earlier period was
        one this tool ran (a cycle row exists for it) and the machine was
        already known when it began, so neither a new install nor a new
        machine starts out overdue. WasDueBy is the day that earlier period
        ended. Paused machines are listed with Frequency 'paused' and are
        never due.

        Also overdue (25/11/2026): the day it was promised for has passed and
        it has gone untested for longer than a cycle. The promise is the
        planned end of the first cycle that began after its last test (of the
        first one that knew it, when it was never tested). A Start over or a
        new cycle length opens a cycle of its own but does not move that day:
        counted by whole cycles alone, five cycles cut short one after the
        other left a machine untested for 54 days in a 20-day cycle, and it
        was never overdue. Longer than a cycle, as it is now, so that making
        the cycle longer turns nothing overdue.
    #>
    [CmdletBinding()]
    param([datetime]$Date = (Get-Date).Date, [int[]]$VmId)
    $cycle = Get-SbaCurrentCycle -Date $Date
    $ctx   = Get-SbaFrequencyContext -Cycle $cycle -Date $Date
    $prm   = Get-SbaFrequencyParams -Context $ctx
    $where = 'v.is_present = 1'
    if ($VmId) {
        $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
        if (-not $ids.Count) { return @() }
        $names = for ($i = 0; $i -lt $ids.Count; $i++) { $prm[('v{0}' -f $i)] = [int]$ids[$i]; '@v{0}' -f $i }
        $where += ' AND v.id IN (' + ($names -join ',') + ')'
    }
    $rows = @(Invoke-SbaDbQuery -Sql @"
SELECT v.id, v.is_excluded, v.restorable, v.first_seen_utc,
       $($script:SbaFreqSql) AS freq,
       ($($script:SbaDueDateSql)) AS due_date,
       CASE WHEN $($script:SbaProvenInPeriodSql) THEN 1 ELSE 0 END AS proven,
       (SELECT MAX(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id
         WHERE rv.vm_id = v.id AND rv.result IN ('Success','Warning','Failed')) AS last_verified
FROM vm v
WHERE $where;
"@ -Params $prm)

    # The period before this one, per frequency. Only a cycle that ran its
    # whole length (PrevFull) can have been missed; an earlier part of this
    # cycle always has.
    $prevCycleStart = $(if ($ctx.PrevFull) { $ctx.PrevStart } else { $null })
    $prevPartStart = $null; $prevPartEnd = $null
    if ($ctx.HasHalves -and $ctx.Half -ge 2) {
        $prevPartStart = $ctx.PartStarts[$ctx.Half - 2]; $prevPartEnd = $ctx.HalfStart.AddDays(-1)
    } elseif ($ctx.HasHalves -and $prevCycleStart) {
        # The last part of the cycle before, cut as that cycle's length cuts.
        $pd = [int]($ctx.PrevEnd - $ctx.PrevStart).TotalDays + 1
        $pn = Get-SbaCycleParts -Days $pd -Times $ctx.PrevTimes
        $prevPartStart = $ctx.PrevStart.AddDays(@(Get-SbaPartOffsets -Days $pd -Parts $pn)[-1])
        $prevPartEnd = $ctx.PrevEnd
    } elseif (-not $ctx.HasHalves -and $prevCycleStart) { $prevPartStart = $ctx.PrevStart; $prevPartEnd = $ctx.PrevEnd }

    # Where the NEXT period ends, for a machine this one has proven already:
    # the next part of this cycle, or the next cycle (its first part).
    $nStart = $ctx.End.AddDays(1); $nEnd = $ctx.NextEnd
    $nDays = [int]($nEnd - $nStart).TotalDays + 1
    $nParts = Get-SbaCycleParts -Days $nDays -Times $ctx.NextTimes
    $nFirstPartEnd = $(if ($nParts -ge 2) { $nStart.AddDays(@(Get-SbaPartOffsets -Days $nDays -Parts $nParts)[1] - 1) } else { $nEnd })
    $nextPartEnd = $(if ($ctx.HasHalves -and $ctx.Half -lt $ctx.Parts) {
        $(if ($ctx.Half + 1 -lt $ctx.Parts) { $ctx.PartStarts[$ctx.Half + 1].AddDays(-1) } else { $ctx.End }) } else { $nFirstPartEnd })

    $out = foreach ($r in $rows) {
        $paused = ([int](Get-SbaOrElse $r['is_excluded'] 0) -eq 1)
        $freq = [string]$r['freq']; if ($freq -ne 'often') { $freq = 'normal' }
        if ($freq -eq 'often') {
            $pStart = $ctx.HalfStart
            $prevStart = $prevPartStart; $prevEnd = $prevPartEnd
        } else {
            $pStart = $ctx.Start
            $prevStart = $prevCycleStart; $prevEnd = $ctx.PrevEnd
        }
        $last = [string](Get-SbaOrElse $r['last_verified'] '')
        $proven = ([int](Get-SbaOrElse $r['proven'] 0) -eq 1)
        $seen = $null
        try { if ($r['first_seen_utc']) { $seen = ([datetime]$r['first_seen_utc']).ToLocalTime().Date } } catch {}
        $overdue = $false
        if (-not $paused -and [int](Get-SbaOrElse $r['restorable'] 0) -eq 1 -and -not $proven -and $prevStart) {
            $known = ($null -eq $seen -or $seen -le $prevStart)
            $missed = (-not $last -or $last -lt $prevStart.ToString('yyyy-MM-dd'))
            $overdue = ($known -and $missed)
        }
        $wasDue = $(if ($overdue -and $prevEnd) { $prevEnd } else { $null })
        if (-not $overdue -and -not $paused -and [int](Get-SbaOrElse $r['restorable'] 0) -eq 1 -and -not $proven) {
            $since = $(if ($last) { ([datetime]$last).Date } else { $seen })
            if ($since -and ($Date.Date - $since).Days -gt $ctx.Days) {
                $key = $since.ToString('yyyy-MM-dd')
                foreach ($cy in $ctx.Cycles) {
                    $cs = ([string]$cy['period_start']).Substring(0, 10)
                    if ($(if ($last) { $cs -gt $key } else { $cs -ge $key })) {
                        $promised = ([datetime]$cy['period_end']).Date
                        if ($promised -lt $Date.Date) { $overdue = $true; $wasDue = $promised }
                        break
                    }
                }
            }
        }
        $nextDue = $null
        if ($proven -and -not $paused) {
            $nextDue = $(if ($freq -eq 'often' -and $ctx.HasHalves) { $nextPartEnd } else { $nEnd })
        }
        [pscustomobject]@{
            VmId         = [int]$r['id']
            Frequency    = $(if ($paused) { 'paused' } else { $freq })
            SetFrequency = $freq
            PeriodStart  = $pStart.ToString('yyyy-MM-dd')
            DueBy        = $(if ($paused) { $null } else { [string]$r['due_date'] })
            Verified     = $proven
            NextDueBy    = $(if ($nextDue) { ([datetime]$nextDue).ToString('yyyy-MM-dd') } else { $null })
            LastVerified = $(if ($last) { $last } else { $null })
            Overdue      = $overdue
            WasDueBy     = $(if ($wasDue) { $wasDue.ToString('yyyy-MM-dd') } else { $null })
        }
    }
    return @($out)
}

function Get-SbaCycleTestCounts {
    <#
    .SYNOPSIS
        The cycle in tests: how many it needs, how many are done, how many
        are still ahead and how many can no longer be made.
    .DESCRIPTION
        A 'normal' (Standard) machine is one test a cycle and an 'often' one
        a test in each part of it (Parts, Get-SbaFrequencyContext).

        Left is what the pool holds that is due by the cycle's end, plus the
        tests of every 'often' machine in the parts that have not begun.
        Missed is the tests of parts that ended without one. SetAside is what
        remains: machines that wait out the round (powered off and
        unmappable, or kept from a verdict by a dependency), as before.

        With every machine 'normal' this is exactly the old count: Due is
        the eligible estate, Done the machines verified this round, Left the
        pool.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Context)
    $prm = Get-SbaFrequencyParams -Context $Context
    $parts = [Math]::Max(1, [int]$Context.Parts)
    $F = $script:SbaFreqSql
    $real = "rv.result IN ('Success','Warning','Failed')"
    $inC  = "v.id IN (SELECT rv.vm_id FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE r.cycle_id = @c AND r.round = @rd AND $real)"
    $cols = New-Object System.Collections.Generic.List[string]
    for ($i = 1; $i -le $parts; $i++) {
        $ps = $(if ($parts -ge 2) { $Context.PartStarts[$i - 1] } else { $Context.Start })
        $pe = $(if ($i -lt $parts) { $Context.PartStarts[$i].AddDays(-1) } else { $Context.End })
        $prm["p${i}s"] = $ps.ToString('yyyy-MM-dd'); $prm["p${i}e"] = $pe.ToString('yyyy-MM-dd')
        [void]$cols.Add("  SUM(CASE WHEN $F = 'often' AND v.id IN (SELECT rv.vm_id FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE r.cycle_id = @c AND r.round = @rd AND $real AND r.run_date BETWEEN @p${i}s AND @p${i}e) THEN 1 ELSE 0 END) AS d_p$i")
    }
    $row = @(Invoke-SbaDbQuery -Sql @"
SELECT
  COUNT(*) AS machines,
  SUM(CASE WHEN $F <> 'often' THEN 1 ELSE 0 END) AS n_norm,
  SUM(CASE WHEN $F = 'often' THEN 1 ELSE 0 END) AS n_often,
  SUM(CASE WHEN $F <> 'often' AND $inC THEN 1 ELSE 0 END) AS d_norm,
$($cols -join ",`n")
FROM vm v
WHERE v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0;
"@ -Params $prm)
    $g = { param($k) if ($row.Count) { [int](Get-SbaOrElse $row[0][$k] 0) } else { 0 } }
    $nNorm = & $g 'n_norm'; $nOften = & $g 'n_often'
    $cur = $(if ($parts -ge 2) { [int]$Context.Half } else { 1 })
    $doneParts = @(for ($i = 1; $i -le $parts; $i++) { & $g "d_p$i" })
    $doneOften = 0; foreach ($x in $doneParts) { $doneOften += $x }
    $due   = $nNorm + $nOften * $parts
    $done  = (& $g 'd_norm') + $doneOften
    $pool  = Get-SbaRotationPoolCount -Context $Context -Through $Context.End
    $ahead = $nOften * ($parts - $cur)
    $missed = 0; for ($i = 1; $i -lt $cur; $i++) { $missed += [Math]::Max(0, $nOften - $doneParts[$i - 1]) }
    $left  = $pool + $ahead
    return [pscustomobject]@{
        Machines      = & $g 'machines'
        Normal        = $nNorm
        Often         = $nOften
        Parts         = $parts
        Part          = $cur
        DoneByPart    = $doneParts
        Due           = $due
        Done          = $done
        PoolDue       = $pool
        OftenAhead    = $ahead
        Left          = $left
        Missed        = $missed
        SetAside      = [Math]::Max(0, $due - $done - $left - $missed)
    }
}

function Select-SbaVmsByRequest {
    <#
    .SYNOPSIS
        The machines an operator asked for by name, in the shape the rotation
        would have produced.
    .DESCRIPTION
        "Verify these machines now" is not a draw: there is no pool, no seed
        and no quota, and the answer must be exactly what was asked for. What
        it DOES share with a draw is everything downstream -- placement, the
        per-machine application group, the session poll -- so this returns the
        same object shape and the rest of the run never learns the difference.

        A machine that cannot be verified is not silently dropped. It comes
        back in Rejected with a reason, and the run records it as Skipped, so
        an operator who asked for six machines and got five can see which one
        and why.

        Machines the ROTATION would not touch are allowed here on purpose:
        an excluded machine is excluded from the sweep, not from an explicit
        request, and a machine that has left vCenter is precisely the one
        somebody wants to prove still boots. The only hard requirement is a
        restore point to boot.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int[]]$VmId,
        [string]$CorrelationId
    )
    $cycle = Get-SbaCurrentCycle

    $wanted = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($wanted.Count -eq 0) { throw 'No machines were named for verification.' }

    # Parameterised one id at a time rather than an IN list built by string
    # concatenation: the ids come from an HTTP body.
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($id in $wanted) {
        $r = @(Invoke-SbaDbQuery -Sql @'
SELECT v.id, v.vcenter, v.moref, v.name, v.cpu_count, v.memory_mib, v.provisioned_bytes,
       v.backup_job_id, v.backup_job_name, v.repository_name, v.role, v.guest_os, v.guest_family,
       v.latest_rp_utc, v.restore_points, v.is_present, v.is_excluded, v.restorable,
       ver.verify_count
FROM   vm v
LEFT JOIN v_vm_verification ver ON ver.vm_id = v.id
WHERE  v.id = @i;
'@ -Params @{ i = [int]$id })
        if ($r.Count -eq 0) {
            [void]$rows.Add([pscustomobject]@{ Missing = $true; Id = [int]$id })
        } else {
            [void]$rows.Add($r[0])
        }
    }

    $rank = 0
    $out      = New-Object System.Collections.Generic.List[object]
    $rejected = New-Object System.Collections.Generic.List[object]
    foreach ($v in $rows) {
        if ($v -is [pscustomobject] -and $v.PSObject.Properties.Name -contains 'Missing') {
            # Exists = false: there is no vm row to point a run_vm row at, and
            # run_vm.vm_id is a foreign key. Reported, never recorded.
            [void]$rejected.Add([pscustomobject]@{
                VmId = [int]$v.Id; Name = ('machine {0}' -f $v.Id); Exists = $false
                Reason = 'This machine is no longer in the inventory.' })
            continue
        }
        $name = [string]$v['name']
        $points = [int](Get-SbaOrElse $v['restore_points'] 0)
        if ($points -lt 1 -and -not [string](Get-SbaOrElse $v['latest_rp_utc'] '')) {
            [void]$rejected.Add([pscustomobject]@{
                VmId = [int]$v['id']; Name = $name; Exists = $true
                Reason = 'No restore point exists for this machine, so there is nothing to boot.' })
            continue
        }
        $rank++
        [void]$out.Add([pscustomobject]@{
            VmId             = [int]$v['id']
            MoRef            = [string]$v['moref']
            VCenter          = [string](Get-SbaOrElse $v['vcenter'] '')
            Name             = $name
            CpuCount         = [int](Get-SbaOrElse $v['cpu_count'] 1)
            MemoryMib        = [int](Get-SbaOrElse $v['memory_mib'] 1024)
            ProvisionedBytes = [int64](Get-SbaOrElse $v['provisioned_bytes'] 0)
            BackupJobId      = [string]$v['backup_job_id']
            BackupJobName    = [string]$v['backup_job_name']
            RepositoryName   = [string](Get-SbaOrElse $v['repository_name'] '')
            Role             = [string]$v['role']
            NeverVerified    = ($null -eq $v['verify_count'])
            SeedRank         = $rank
        })
    }

    Write-SbaLogInfo -Component 'Rotation' -CorrelationId $CorrelationId `
        -Message 'Machines requested for verification' `
        -Context @{ asked = $wanted.Count; accepted = $out.Count; rejected = $rejected.Count
                    vms = (($out | ForEach-Object { $_.Name }) -join ',') }

    return [pscustomobject]@{
        Selected         = $out.ToArray()
        Rejected         = $rejected.ToArray()
        CycleId          = $cycle.Id
        CycleLabel       = $cycle.Label
        Round            = $cycle.Round
        Quota            = $out.Count
        Seed             = 0
        PoolBefore       = $out.Count
        RolledToNewRound = $false
        OnDemand         = $true
    }
}

function Test-SbaTodayRunSpent {
    <#
    .SYNOPSIS
        Whether today's nightly slot is used up, so the next scheduled run is
        tomorrow's.
    .DESCRIPTION
        True when a scheduled run has started today, or when the task's time
        has passed today without one (the machine was off, the task paused,
        the run refused). Manual runs do not use the slot. Only ever true for
        today; without a task the slot is left counted.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([datetime]$Date = (Get-Date).Date)
    if ($Date.Date -ne (Get-Date).Date) { return $false }
    try {
        $n = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql @'
SELECT COUNT(*) FROM run
WHERE  trigger = 'schedule' AND run_date = @d AND status IN ('running','completed','aborted','failed');
'@ -Params @{ d = $Date.ToString('yyyy-MM-dd') }) 0)
        if ($n -gt 0) { return $true }
    } catch {}
    try {
        $task = Get-SbaScheduledTask
        if ($task -and $task.TimeOfDay -and $task.NextRunTime -and ([datetime]$task.NextRunTime).Date -gt $Date.Date) { return $true }
    } catch {}
    return $false
}

function Get-SbaStartOverPlan {
    <#
    .SYNOPSIS
        What "Start over" would do today, for its confirmation and for
        Start-SbaCycleOver itself.
    .DESCRIPTION
        With a rolling window (19/11/2026) Start over opens a new window of the
        full length, starting on the day of the next scheduled run: today while
        tonight's run is still ahead, otherwise tomorrow. Until then the
        machines were due again in whatever was left of the old window -- two
        days before its end that was 55 machines in 2 runs. Kind 'window'.

        A calendar month cannot move, so there it stays a new round of the
        same month and the plan only says what that leaves. Kind 'round'; also
        for a window that already starts on that day.
    #>
    [CmdletBinding()]
    param([datetime]$Date = (Get-Date).Date)
    $cycle = Get-SbaCurrentCycle -Date $Date
    $spent = Test-SbaTodayRunSpent -Date $Date
    $first = $(if ($spent) { $Date.Date.AddDays(1) } else { $Date.Date })
    $kind = 'round'; $start = $cycle.Start; $end = $cycle.End
    if ($cycle.Label.StartsWith('rolling-')) {
        $len = [int](Get-SbaSetting -Key 'rotation.rollingDays'); if ($len -lt 1) { $len = 30 }
        if ($cycle.Start -ne $first -or $cycle.DaysInPeriod -ne $len) {
            $kind = 'window'; $start = $first; $end = $first.AddDays($len - 1)
        }
    }
    $from = $(if ($first -gt $start) { $first } else { $start })
    $days = [Math]::Max(0, [int]($end - $from).TotalDays + 1)
    $blocked = 0
    if ($days -gt 0) { try { $blocked = [int](Get-SbaMaintenanceDayCount -From $from -To $end) } catch {} }
    $runs = [Math]::Max(0, $days - $blocked)
    # In tests, as the quota advice counts them: the cycle's due tests do not
    # depend on the round, so they are what a new round makes due again.
    $universe = (Get-SbaCycleTestCounts -Context (Get-SbaFrequencyContext -Cycle $cycle -Date $Date)).Due
    return [pscustomobject]@{
        Kind         = $kind
        Start        = $start.ToString('yyyy-MM-dd')
        End          = $end.ToString('yyyy-MM-dd')
        Runs         = $runs
        Universe     = $universe
        NeededPerRun = $(if ($runs -gt 0) { [int][Math]::Ceiling($universe / [double]$runs) } else { 0 })
    }
}

function Get-SbaQuotaRecommendation {
    <#
    .SYNOPSIS
        Quota advice plus the projections that make the trade-off legible.
    .DESCRIPTION
        The recommendation divides what is LEFT by the nights that are LEFT,
        not the whole universe by the whole month. That way a cycle that
        started late, or lost nights to an outage, automatically catches up
        instead of quietly ending the month under-covered.

        Everything else here exists so the operator does not have to do
        arithmetic to understand a choice: pick a number, see immediately how
        many nights the sweep will take and what percentage of the estate will
        have been verified when the cycle ends.
    #>
    [CmdletBinding()]
    param(
        [int]$ProposedQuota,
        [datetime]$Date = (Get-Date).Date
    )
    $cycle    = Get-SbaCurrentCycle -Date $Date
    # Counted in TESTS since the test frequencies (22/11/2026): an 'often'
    # machine is one in each part of the cycle.
    # With every machine 'normal' each figure is what it always was --
    # machines, machines verified, the pool -- and so is the advice.
    $ctx      = Get-SbaFrequencyContext -Cycle $cycle -Date $Date
    $tc       = Get-SbaCycleTestCounts -Context $ctx
    $universe = $tc.Due
    # The count, not the rows: nothing below this line needs the machines
    # themselves, and this function backs every dashboard load.
    $poolLeft = $tc.Left
    # Verified is counted from the results, not as what the pool lacks: a
    # machine that waits out the round (powered off and unmappable, or kept
    # from being judged by its dependency) is in neither, and is reported as
    # Unreached instead of being passed off as verified. So is a first-half
    # part's test of an 'often' machine that no run made in time (Missed).
    $verified = $tc.Done
    $unreached = $tc.SetAside + $tc.Missed

    $daysRemaining = [int](($cycle.End - $Date).TotalDays) + 1
    if ($daysRemaining -lt 1) { $daysRemaining = 1 }

    # Nights inside a maintenance window are nights nothing runs, so the
    # sweep cannot count on them. The recommendation and every projection
    # below divide by the nights that are really left.
    $blocked = 0
    try { $blocked = [int](Get-SbaMaintenanceDayCount -From $Date -To $cycle.End) } catch {}
    $calendarDays = $daysRemaining

    # Today counts only while tonight's scheduled run is still ahead. On the
    # cycle's last evening, after the run, "1 day left, raise the quota to 5"
    # was advice nothing could act on: no run was left in the cycle. Manual
    # and on-demand runs do not use the nightly slot, so only a scheduled run
    # that has started today takes today off the count.
    $todayDone = Test-SbaTodayRunSpent -Date $Date
    $runsLeft = [Math]::Max(0, $calendarDays - $blocked - $(if ($todayDone) { 1 } else { 0 }))
    $daysRemaining = $runsLeft

    # The days still ahead in the cycle, one by one, for the console's night
    # strip: which of them have a run, and which a maintenance window takes.
    $nights = New-Object System.Collections.Generic.List[object]
    try {
        $first = $(if ($todayDone) { $Date.AddDays(1) } else { $Date })
        $off = New-Object 'System.Collections.Generic.HashSet[string]'
        if ($blocked -gt 0) {
            foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT start_date, end_date FROM maintenance_window WHERE end_date >= @f AND start_date <= @t;' `
                    -Params @{ f = $first.ToString('yyyy-MM-dd'); t = $cycle.End.ToString('yyyy-MM-dd') })) {
                $s = [datetime]::ParseExact([string]$r['start_date'], 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                $e = [datetime]::ParseExact([string]$r['end_date'], 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
                for ($x = $s; $x -le $e; $x = $x.AddDays(1)) { [void]$off.Add($x.ToString('yyyy-MM-dd')) }
            }
        }
        for ($x = $first.Date; $x -le $cycle.End.Date -and $nights.Count -lt 400; $x = $x.AddDays(1)) {
            $k = $x.ToString('yyyy-MM-dd')
            [void]$nights.Add([pscustomobject]@{ Date = $k; Blocked = $off.Contains($k) })
        }
        # Counted from the days themselves, so a day that is both today's
        # spent slot and inside a window is not taken off twice.
        $runsLeft = @($nights | Where-Object { -not $_.Blocked }).Count
        $daysRemaining = $runsLeft
    } catch {}

    $quota = if ($ProposedQuota -gt 0) { $ProposedQuota } else { $cycle.QuotaPerDay }

    # With runs still ahead, the advice is about finishing THIS cycle: what is
    # left, over the runs that are left. With none left, it is about the NEXT
    # cycle, which starts with the whole estate in its pool.
    $next = $null
    # The tightest deadline decides (22/11/2026). Every machine due by the
    # cycle's end over the runs left in it is what it always was; with
    # 'often' machines and a part still to come, each part is a window of
    # its own: the current part's tests over the runs left in it, and each
    # later part's tests over that part's runs, which cannot be done
    # earlier. Whichever needs most a run is the advice, and Binding names it
    # for the console's sentence (Kind thisPart / laterPart, with Part).
    $binding = [pscustomobject]@{ Kind = 'cycle'; Tests = $poolLeft; Runs = $runsLeft; By = $cycle.End.ToString('yyyy-MM-dd') }
    $nextTests = $universe
    if ($runsLeft -gt 0) {
        $recommended = [int][Math]::Ceiling($poolLeft / [double]$runsLeft)
        if ($ctx.HasHalves -and $ctx.Half -lt $ctx.Parts -and $tc.Often -gt 0) {
            $f = 'yyyy-MM-dd'
            $wins = New-Object System.Collections.Generic.List[object]
            $curEnd = $ctx.HalfEnd.ToString($f)
            [void]$wins.Add([pscustomobject]@{ Kind = 'thisPart'; Part = $ctx.Half; Parts = $ctx.Parts
                Tests = (Get-SbaRotationPoolCount -Context $ctx -Through $ctx.HalfEnd)
                Runs = @($nights | Where-Object { -not $_.Blocked -and $_.Date -le $curEnd }).Count
                From = $ctx.HalfStart.ToString($f); By = $curEnd })
            for ($j = $ctx.Half + 1; $j -le $ctx.Parts; $j++) {
                $ps = $ctx.PartStarts[$j - 1].ToString($f)
                $pe = $(if ($j -lt $ctx.Parts) { $ctx.PartStarts[$j].AddDays(-1) } else { $cycle.End }).ToString($f)
                [void]$wins.Add([pscustomobject]@{ Kind = 'laterPart'; Part = $j; Parts = $ctx.Parts; Tests = $tc.Often
                    Runs = @($nights | Where-Object { -not $_.Blocked -and $_.Date -ge $ps -and $_.Date -le $pe }).Count
                    From = $ps; By = $pe })
            }
            foreach ($w in $wins) {
                if ($w.Tests -le 0) { continue }
                $need = $(if ($w.Runs -gt 0) { [int][Math]::Ceiling($w.Tests / [double]$w.Runs) } else { [int]$w.Tests })
                if ($need -gt $recommended) { $recommended = $need; $binding = $w }
            }
        }
    } else {
        $next = Get-SbaCyclePeriod -Date $cycle.End.AddDays(1)
        # The next cycle's tests: every 'normal' machine, and one for each
        # 'often' one in each part of it.
        $nextTests = $tc.Normal + $tc.Often * (Get-SbaCycleParts -Days $next.DaysInPeriod -Times $ctx.NextTimes)
        $recommended = [int][Math]::Ceiling($nextTests / [double][Math]::Max(1, $next.DaysInPeriod))
        $binding = [pscustomobject]@{ Kind = 'nextCycle'; Tests = $nextTests; Runs = $next.DaysInPeriod; By = $next.End.ToString('yyyy-MM-dd') }
    }
    if ($recommended -lt 1) { $recommended = 1 }
    if ($quota -lt 1) { $quota = $recommended }

    # What one run can really take, which is not the quota (17/10/2026): a
    # quota of 500 here read "about 5000 minutes" while the two labs take 30
    # a run between them and 240 minutes hold about 24. The quota has no
    # ceiling of its own -- the estate grows, and so can the labs and the
    # window -- so the projections below use what a run can verify today.
    # Machines go to the lab with the shortest queue, up to each lab's own
    # per-run limit; each lab verifies one at a time, so the window holds
    # floor(window / minutes per machine) of them per lab.
    $perVm = [int](Get-SbaSetting -Key 'placement.minutesPerMachine')
    if ($perVm -lt 1) { $perVm = 20 }
    $window = 240
    try { $window = [int](Import-SbaConfig).run.maxDurationMinutes } catch {}
    if ($window -le 0) { $window = 240 }
    $labs = @()
    try { $labs = @(Get-SbaLabs -EligibleOnly) } catch {}
    $labCount = $labs.Count
    $slots = [int][Math]::Floor($window / [double]$perVm)
    $caps = @($labs | ForEach-Object { if ($null -ne $_.MaxVmsPerRun) { [Math]::Max(1, [int]$_.MaxVmsPerRun) } else { [int]::MaxValue } })
    $placeable = $null
    if ($labCount -and -not ($caps -contains [int]::MaxValue)) { $placeable = [int](($caps | Measure-Object -Sum).Sum) }
    $windowRoom = [int](($caps | ForEach-Object { [Math]::Min($_, $slots) } | Measure-Object -Sum).Sum)
    $assigned = New-Object 'int[]' $labCount
    $left = $quota
    while ($left -gt 0 -and $labCount -gt 0) {
        $best = -1
        for ($i = 0; $i -lt $labCount; $i++) {
            if ($assigned[$i] -ge $caps[$i]) { continue }
            if ($best -lt 0 -or $assigned[$i] -lt $assigned[$best]) { $best = $i }
        }
        if ($best -lt 0) { break }
        $assigned[$best]++; $left--
    }
    $placed  = [int](($assigned | Measure-Object -Sum).Sum)
    $busiest = [int](($assigned | Measure-Object -Maximum).Maximum)
    $perRun  = [int](($assigned | ForEach-Object { [Math]::Min($_, $slots) } | Measure-Object -Sum).Sum)

    $daysToFull = if ($poolLeft -eq 0) { 0 } elseif ($perRun -lt 1) { -1 } else { [int][Math]::Ceiling($poolLeft / [double]$perRun) }
    $projectedVerified = [Math]::Min($universe - $unreached, $verified + ($perRun * $runsLeft))
    $projectedCoverage = if ($universe -gt 0) { [Math]::Round(($projectedVerified / [double]$universe) * 100.0, 1) } else { 0 }
    $currentCoverage   = if ($universe -gt 0) { [Math]::Round(($verified / [double]$universe) * 100.0, 1) } else { 0 }

    # Short of coverage: the quota cannot reach every machine in the cycle it
    # applies to. Drives the Alerts finding as well as the sentence, so both
    # clear the moment the quota or the cycle length is put right.
    $short = $false
    if ($universe -gt 0) {
        $short = if ($perRun -lt 1) { $true } elseif ($runsLeft -gt 0) { $daysToFull -gt $runsLeft } else { ($perRun * $next.DaysInPeriod) -lt $nextTests }
    }
    # A part of the cycle can be the tighter deadline: the 'often' machines'
    # tests of this part, or of a later one, which no run before it can make.
    $halfShort = ($runsLeft -gt 0 -and $perRun -ge 1 -and $binding.Kind -in @('thisPart', 'laterPart') -and $perRun -lt $recommended)
    if ($halfShort) { $short = $true }

    # One plain sentence describing the consequence of this quota.
    $verdict = if ($universe -eq 0) {
        'No eligible VMs yet. Check the VM inventory - a VM needs a restore point that allows instant recovery.'
    } elseif ($perRun -lt 1) {
        'No eligible virtual lab, so no run can verify anything whatever the quota.'
    } elseif ($runsLeft -eq 0) {
        $startNext = $next.Start.ToString('dd/MM/yyyy', [Globalization.CultureInfo]::InvariantCulture)
        $done = if ($poolLeft -eq 0) { 'This cycle''s last run is done and every machine was tested.' }
                else { 'This cycle''s last run is done; {0} not tested in it.' -f (Format-SbaCount -N $poolLeft -One 'machine was' -Many 'machines were') }
        $ahead = if ($short) {
            ' The next cycle starts {0} with {1}: at {2} per run it would leave about {3} unverified. Raise the quota to {4}.' -f `
                $startNext, (Format-SbaCount -N $next.DaysInPeriod -One 'day'), $perRun, `
                ($nextTests - $perRun * $next.DaysInPeriod), $recommended
        } else {
            ' The next cycle starts {0}, and {1} per run covers every machine in it.' -f $startNext, $perRun
        }
        $done + $ahead
    } elseif ($halfShort) {
        $byDay = ([datetime]$binding.By).ToString('dd/MM/yyyy', [Globalization.CultureInfo]::InvariantCulture)
        $fromDay = ([datetime]$binding.From).ToString('dd/MM/yyyy', [Globalization.CultureInfo]::InvariantCulture)
        $what = $(if ($binding.Kind -eq 'thisPart') { 'still due by {0}, the end of part {1} of {2},' -f $byDay, $binding.Part, $binding.Parts }
                  else { 'due in part {0} of {1}, from {2},' -f $binding.Part, $binding.Parts, $fromDay })
        'Too slow for the machines verified more often: {0} {1} with {2} left for them. Raise the quota to {3}.' -f `
            (Format-SbaCount -N $binding.Tests -One 'test'), $what, (Format-SbaCount -N $binding.Runs -One 'run'), $recommended
    } elseif ($daysToFull -le $daysRemaining) {
        # Runs, not nights: the task fires once a day but at whatever hour the
        # operator chose, so counting "nights" describes somebody else's
        # schedule. The two units are then kept apart on purpose -- how many
        # RUNS are still needed, and how many DAYS of the cycle window are
        # left -- because they are not the same quantity even though one run
        # a day makes them numerically equal.
        'Full coverage in {0} more {1}, finishing {2} before the cycle ends.' -f `
            $daysToFull, $(if ($daysToFull -eq 1) { 'run' } else { 'runs' }), `
            $(if (($daysRemaining - $daysToFull) -eq 0) { 'exactly' }
              else { (Format-SbaCount -One 'day' -N ($daysRemaining - $daysToFull)) })
    } elseif ($recommended -gt $windowRoom) {
        # Raising the quota cannot help: a run already takes all it can.
        'Too slow for full coverage: {0} needed but only {1} left in the cycle, so about {2}% of VMs would go unverified. Finishing needs {3} a run, and the labs verify at most {4} in {5} minutes: allow the run more time, raise the labs'' per-run limits or add a virtual lab.' -f `
            (Format-SbaCount -One 'run' -N $daysToFull),
            (Format-SbaCount -One 'day' -N $daysRemaining),
            [Math]::Round(100 - $projectedCoverage, 1), $recommended, $windowRoom, $window
    } else {
        'Too slow for full coverage: {0} needed but only {1} left in the cycle, so about {2}% of VMs would go unverified. Raise the quota to {3} to finish in time.' -f `
            (Format-SbaCount -One 'run' -N $daysToFull),
            (Format-SbaCount -One 'day' -N $daysRemaining),
            [Math]::Round(100 - $projectedCoverage, 1), $recommended
    }

    # Whether that quota FITS is a second question, and since 2026-09-11 it is
    # not the same one. A lab verifies its machines one at a time, so a quota
    # can be perfectly sized for the cycle and still not fit the run window --
    # the surplus is marked Skipped and re-drawn, every run, and the coverage
    # figure quietly stops climbing. Said here, where the number is chosen.
    # The busiest lab is counted from the placement above, so the labs'
    # per-run limits are in it.
    $fitsRun     = $true
    $runMinutes  = 0
    $timeVerdict = ''
    if ($labCount -gt 0 -and $quota -gt 0) {
        $runMinutes = $busiest * $perVm
        $fitsRun    = ($runMinutes -le $window)
        $timeVerdict = if ($fitsRun) {
            'About {0} minutes of the {1} allowed. Each lab verifies one machine at a time, and the busiest has {2} to get through.' -f `
                $runMinutes, $window, (Format-SbaCount -N $busiest -One 'machine')
        } else {
            'Longer than the run window: the busiest lab would need about {0} minutes of the {1} allowed, so only about {2} machines would be verified and the rest left for the next run. Lower the quota to {2}, allow the run more time, or add a virtual lab.' -f `
                $runMinutes, $window, $perRun
        }
        if ($placed -lt $quota) {
            $timeVerdict += (' The labs take at most {0} a run between them (their own per-run limits, on the Virtual Labs page); the other {1} are not placed.' -f $placed, ($quota - $placed))
        }
    } elseif ($labCount -eq 0) {
        $timeVerdict = 'No eligible virtual lab, so nothing can be verified however the quota is set.'
        $fitsRun = $false
    }

    return [pscustomobject]@{
        CycleLabel        = $cycle.Label
        Round             = $cycle.Round
        # Tests since 22/11/2026 (Get-SbaCycleTestCounts); the same numbers
        # as machines while every machine is 'normal'. Machines is the
        # eligible machines themselves, and Tests says how they split.
        Universe          = $universe
        Machines          = $tc.Machines
        Tests             = $tc
        Binding           = $binding
        HalfSplit         = $(if ($ctx.HasHalves -and $ctx.Half -lt $ctx.Parts) { $ctx.Split.ToString('yyyy-MM-dd') } else { $null })
        Half              = $ctx.Half
        # The parts of the cycle for the 'often' machines (23/11/2026): how
        # many, the setting they come from, and the first day of each.
        Parts             = $ctx.Parts
        OftenTimes        = $ctx.Times
        # The setting: what the next cycle (or a Start over) will use.
        NextOftenTimes    = $ctx.NextTimes
        PartStarts        = @($(if ($ctx.HasHalves) { $ctx.PartStarts | ForEach-Object { $_.ToString('yyyy-MM-dd') } }))
        Verified          = $verified
        Unreached         = $unreached
        PoolRemaining     = $poolLeft
        DaysInPeriod      = $cycle.DaysInPeriod
        DaysRemaining     = $daysRemaining
        CalendarDaysLeft  = $calendarDays
        BlockedDays       = $blocked
        CurrentQuota      = $cycle.QuotaPerDay
        RecommendedQuota  = $recommended
        EvaluatedQuota    = $quota
        DaysToFullSweep   = $daysToFull
        CurrentCoveragePct   = $currentCoverage
        ProjectedCoveragePct = $projectedCoverage
        Verdict           = $verdict
        # DaysRemaining above is RUNS left, today's included only while
        # tonight's scheduled run is still ahead. When it reaches 0 the
        # recommendation and the verdict are about the next cycle.
        TodayRunDone      = $todayDone
        # The manual Start over that can still be taken back, or $null.
        StartOverUndo     = $(try { Get-SbaStartOverUndo } catch { $null })
        # What Start over would do now: the dates it gives and the runs in them.
        StartOverPlan     = $(if ($Date -eq (Get-Date).Date) { try { Get-SbaStartOverPlan -Date $Date } catch { $null } } else { $null })
        CycleStart        = $cycle.Start.ToString('yyyy-MM-dd')
        CycleEnd          = $cycle.End.ToString('yyyy-MM-dd')
        Nights            = $nights.ToArray()
        NextCycleStart    = $(if ($next) { $next.Start.ToString('yyyy-MM-dd') } else { $null })
        ShortOfCoverage   = $short
        # Coverage says whether the quota finishes the CYCLE; these say
        # whether one run of it finishes the WINDOW. Both can be wrong
        # independently, so they are reported separately.
        RunMinutes        = $runMinutes
        FitsRunWindow     = $fitsRun
        TimeVerdict       = $timeVerdict
        # What one run can really verify with this quota (lab limits, then
        # the window), and the ceilings themselves: the labs' per-run limits
        # summed ($null when a lab has none) and what the window holds.
        EffectivePerRun   = $perRun
        PlaceablePerRun   = $placeable
        WindowPerRun      = $windowRoom
        RunWindowMinutes  = $window
    }
}

function Set-SbaCycleQuota {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Quota)
    if ($Quota -lt 1) { throw 'Quota must be at least 1.' }
    # No ceiling from the estate (it grows); this one only catches a slip
    # of the keyboard.
    if ($Quota -gt 9999) { throw 'Quota must be at most 9999.' }
    $cycle = Get-SbaCurrentCycle
    Set-SbaSetting -Key 'rotation.quotaPerDay' -Value $Quota
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET quota_per_day = @q WHERE id = @id;' `
                -Params @{ q = $Quota; id = $cycle.Id })
    Write-SbaLogInfo -Component 'Rotation' -Message 'Quota changed' -Context @{ cycle = $cycle.Label; quota = $Quota }
    return (Get-SbaQuotaRecommendation -ProposedQuota $Quota)
}

function Start-SbaNextRound {
    <#
    .SYNOPSIS
        Reshuffles for another sweep after the pool empties.
    .DESCRIPTION
        The operator chose "start a new round": when every eligible VM has been
        verified before the cycle period ends, the remaining nights are used
        for a second pass rather than sitting idle. Nightly resource cost stays
        flat, and critical VMs end up verified more than once a month.
    #>
    [CmdletBinding()]
    param([int]$CycleId)
    if (-not $CycleId) { $CycleId = (Get-SbaCurrentCycle).Id }
    $round = [int](Invoke-SbaDbScalar -Sql 'SELECT round FROM cycle WHERE id = @id;' -Params @{ id = $CycleId })
    $next  = $round + 1
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET round = @r WHERE id = @id;' -Params @{ r = $next; id = $CycleId })
    Write-SbaLogInfo -Component 'Rotation' -Message 'Pool exhausted, starting a new round' `
        -Context @{ cycleId = $CycleId; round = $next }
    return $next
}

function Start-SbaCycleOver {
    <#
    .SYNOPSIS
        The operator's "Start over": every machine is due again in this cycle.
    .DESCRIPTION
        Past results always stay. What changes depends on the cycle mode
        (Get-SbaStartOverPlan):

        - Rolling window: a new window of the full length opens on the day of
          the next scheduled run, as its own cycle, and the old one closes as
          it was. Runs already made are NOT carried into it (unlike a change
          of mode, Move-SbaRunsIntoCycle): what was verified before the start
          over is exactly what is due again.
        - Calendar month: a new round of the same month (Start-SbaNextRound);
          the month's dates cannot move.

        Either way the way back is remembered, and Undo-SbaCycleOver returns to
        the cycle and round it left until a run has drawn from the new one.
        The round that begins by itself when the pool empties is not undoable.
    #>
    [CmdletBinding()]
    param()
    $cycle = Get-SbaCurrentCycle
    $plan  = Get-SbaStartOverPlan
    # Pressed twice (a double click, a second tab) before any run drew from
    # what the first one made: the way back is still to where the first one
    # started, not to what it created.
    $open = $null
    try { $open = Get-SbaStartOverUndo } catch {}
    $now = (Get-Date).ToUniversalTime().ToString('o')

    # A Start over begins with the More often times of the setting
    # (23/11/2026); the undo puts the cycle's own back.
    $ot = Get-SbaOftenTimes
    if ($plan.Kind -ne 'window') {
        $from = $(if ($open -and $open.Kind -eq 'round') { [int]$open.FromRound } else { [int]$cycle.Round })
        $fromOt = $(if ($open -and $open.Kind -eq 'round' -and $open.FromOftenTimes) { [int]$open.FromOftenTimes } else { [int]$cycle.OftenTimes })
        $to   = Start-SbaNextRound -CycleId $cycle.Id
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET often_times = @n WHERE id = @i;' -Params @{ n = $ot; i = [int]$cycle.Id })
        $u = @{ kind = 'round'; cycleId = [int]$cycle.Id; from = $from; to = [int]$to; fromOften = $fromOt; utc = $now }
        if ($open -and $open.Kind -eq 'window') {
            # The second press landed on the window the first one opened.
            $u = @{ kind = 'window'; cycleId = [int]$cycle.Id; to = [int]$to; oldCycleId = [int]$open.OldCycleId
                    created = [bool]$open.Created; prevRound = [int]$open.PrevRound; prevStatus = [string]$open.PrevStatus
                    prevStart = [string]$open.PrevStart; prevEnd = [string]$open.PrevEnd; utc = $now }
        }
        Set-SbaSetting -Key 'rotation.startOverUndo' -Value $u
        Write-SbaLogInfo -Component 'Rotation' -Message 'Cycle started over' -Context @{ cycle = $cycle.Label; round = $to; kind = 'round' }
        return $to
    }

    $label = 'rolling-' + $plan.Start
    $rows  = @(Invoke-SbaDbQuery -Sql 'SELECT id, round, status, period_start, period_end FROM cycle WHERE label = @l;' -Params @{ l = $label })
    if ($rows.Count) {
        # A row of that name already exists (an earlier window that began on
        # the same day): reuse it in a round of its own, so none of its runs count.
        $id = [int]$rows[0]['id']; $round = [int]$rows[0]['round'] + 1
        $prev = @{ created = $false; prevRound = [int]$rows[0]['round']; prevStatus = [string]$rows[0]['status']
                   prevStart = [string]$rows[0]['period_start']; prevEnd = [string]$rows[0]['period_end'] }
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET period_start = @s, period_end = @e, round = @r, quota_per_day = @q, status = 'active', often_times = @ot WHERE id = @i;" `
                    -Params @{ s = $plan.Start; e = $plan.End; r = $round; q = [int]$cycle.QuotaPerDay; i = $id; ot = $ot })
    } else {
        [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO cycle (label, period_start, period_end, quota_per_day, round, vm_total, status, often_times)
VALUES (@l, @s, @e, @q, 1, @t, 'active', @ot);
'@ -Params @{ l = $label; s = $plan.Start; e = $plan.End; q = [int]$cycle.QuotaPerDay; t = [int]$plan.Universe; ot = $ot })
        $id = [int](Invoke-SbaDbScalar -Sql 'SELECT id FROM cycle WHERE label = @l;' -Params @{ l = $label })
        $round = 1
        $prev = @{ created = $true; prevRound = 0; prevStatus = ''; prevStart = ''; prevEnd = '' }
    }
    [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'completed' WHERE status = 'active' AND id <> @i;" -Params @{ i = $id })

    # The way back leads to the cycle the FIRST press left.
    $old = $(if ($open -and $open.Kind -eq 'window') { [int]$open.OldCycleId } else { [int]$cycle.Id })
    if ($open -and $open.Kind -eq 'round') {
        # A round was added to $cycle a moment ago: take it back now, so the
        # old window comes back exactly as it was.
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET round = @r WHERE id = @i;' -Params @{ r = [int]$open.FromRound; i = [int]$cycle.Id })
    }
    Set-SbaSetting -Key 'rotation.startOverUndo' -Value (@{ kind = 'window'; cycleId = $id; to = $round; oldCycleId = $old; utc = $now } + $prev)
    Write-SbaLogInfo -Component 'Rotation' -Message 'Cycle started over in a new window' `
        -Context @{ from = $cycle.Label; to = $label; start = $plan.Start; end = $plan.End; runs = $plan.Runs }
    return $round
}

function Get-SbaStartOverUndo {
    <#
    .SYNOPSIS
        The Start over that can still be undone, or $null.
    .DESCRIPTION
        Undoable while it is the cycle's current round and no run has drawn
        from the round it made: after that, going back would drop that run's
        results from the count.
    #>
    [CmdletBinding()]
    param()
    $u = $null
    try { $u = Get-SbaSetting -Key 'rotation.startOverUndo' } catch {}
    if (-not $u -or -not $u.cycleId) { return $null }
    $cycle = Get-SbaCurrentCycle
    if ([int]$cycle.Id -ne [int]$u.cycleId -or [int]$cycle.Round -ne [int]$u.to) { return $null }
    $ran = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM run WHERE cycle_id = @c AND round = @r;' `
                -Params @{ c = [int]$cycle.Id; r = [int]$u.to }) 0)
    if ($ran -gt 0) { return $null }
    # Settings come back through ConvertFrom-Json, which turns the stored ISO
    # text into a DateTime: say it as ISO again, or the console reads a locale string.
    $at = $u.utc; if ($at -is [datetime]) { $at = $at.ToUniversalTime().ToString('o') }
    $kind = $(if ($u.PSObject.Properties['kind'] -and $u.kind) { [string]$u.kind } else { 'round' })
    $p = { param($n) if ($u.PSObject.Properties[$n]) { $u.$n } else { $null } }
    # Dates come back from ConvertFrom-Json as DateTime too: keep them as text.
    $d = { param($v) if ($v -is [datetime]) { $v.ToString('yyyy-MM-dd') } else { [string]$v } }
    return [pscustomobject]@{
        At         = [string]$at
        Kind       = $kind
        FromRound  = [int](Get-SbaOrElse (& $p 'from') 0)
        FromOftenTimes = [int](Get-SbaOrElse (& $p 'fromOften') 0)
        ToRound    = [int]$u.to
        OldCycleId = [int](Get-SbaOrElse (& $p 'oldCycleId') 0)
        Created    = [bool](& $p 'created')
        PrevRound  = [int](Get-SbaOrElse (& $p 'prevRound') 0)
        PrevStatus = [string](& $p 'prevStatus')
        PrevStart  = (& $d (& $p 'prevStart'))
        PrevEnd    = (& $d (& $p 'prevEnd'))
    }
}

function Undo-SbaCycleOver {
    <#
    .SYNOPSIS
        Takes the last Start over back: the cycle returns to the round it left.
    #>
    [CmdletBinding()]
    param()
    $u = Get-SbaStartOverUndo
    if (-not $u) { throw 'There is nothing to undo: a run has started since, or the cycle has moved on.' }
    $cycle = Get-SbaCurrentCycle
    if ($u.Kind -eq 'window') {
        # The window it opened goes; the one it closed comes back as it was.
        $runs = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM run WHERE cycle_id = @c;' -Params @{ c = [int]$cycle.Id }) 0)
        if ($u.Created -and $runs -eq 0) {
            [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM cycle WHERE id = @i;' -Params @{ i = [int]$cycle.Id })
        } elseif ($u.Created) {
            [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'completed' WHERE id = @i;" -Params @{ i = [int]$cycle.Id })
        } else {
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET round = @r, status = @st, period_start = @s, period_end = @e WHERE id = @i;' `
                        -Params @{ r = $u.PrevRound; st = $(if ($u.PrevStatus) { $u.PrevStatus } else { 'completed' }); s = $u.PrevStart; e = $u.PrevEnd; i = [int]$cycle.Id })
        }
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'active' WHERE id = @i;" -Params @{ i = $u.OldCycleId })
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE cycle SET status = 'completed' WHERE status = 'active' AND id <> @i;" -Params @{ i = $u.OldCycleId })
        Set-SbaSetting -Key 'rotation.startOverUndo' -Value $null
        $back = Get-SbaCurrentCycle
        Write-SbaLogInfo -Component 'Rotation' -Message 'Start over undone' -Context @{ cycleId = [int]$back.Id; label = $back.Label; round = [int]$back.Round }
        return [int]$back.Round
    }
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET round = @r WHERE id = @id;' -Params @{ r = $u.FromRound; id = [int]$cycle.Id })
    if ($u.FromOftenTimes -ge 2) { [void](Invoke-SbaDbNonQuery -Sql 'UPDATE cycle SET often_times = @n WHERE id = @id;' -Params @{ n = $u.FromOftenTimes; id = [int]$cycle.Id }) }
    Set-SbaSetting -Key 'rotation.startOverUndo' -Value $null
    Write-SbaLogInfo -Component 'Rotation' -Message 'Start over undone' -Context @{ cycleId = [int]$cycle.Id; round = $u.FromRound }
    return $u.FromRound
}

function Select-SbaRotationVms {
    <#
    .SYNOPSIS
        Draws tonight's VMs from the pool.
    .DESCRIPTION
        Uniform random from the remaining pool, from an explicit seed so the
        draw is reproducible when investigating a past night.

        prioritizeNeverVerified draws from never-before-verified VMs first.
        It only matters on the very first cycle, where it front-loads the
        machines nobody has any evidence about at all -- which is where the
        operator's risk actually is. Within each tier the draw is still uniform
        random, so the coverage property is unaffected.

        Returns a plan object rather than a bare list, because the caller needs
        to know whether the pool ran dry and a new round is due.

        Test frequencies (22/11/2026): the machine whose period ends first is
        drawn first -- an 'often' machine's part of the cycle, then the
        cycle -- and the order
        above decides within one due date. With every machine 'normal' there
        is one due date, so the draw and its seed are exactly as before. With
        "Rest until the next cycle" nothing due after the cycle is drawn.

        Overdue machines (25/11/2026) stand in that order by the day they were
        promised for (Get-SbaVmDue), which has passed, so they come before the
        rest and the longest overdue first. Only until two draws of this round
        ended without a result: a machine no lab can take would otherwise hold
        a place every night. After that it waits for its own period's day, as
        every other machine does.
    #>
    [CmdletBinding()]
    param(
        [int]$Quota,
        [int]$Seed,
        [switch]$AllowRoundRollover,
        [string]$CorrelationId
    )
    $cycle = Get-SbaCurrentCycle
    if (-not $Quota) { $Quota = $cycle.QuotaPerDay }
    if ($Quota -lt 1) { $Quota = 1 }
    if (-not $PSBoundParameters.ContainsKey('Seed')) { $Seed = Get-Random -Minimum 1 -Maximum 2147483646 }

    $round = $cycle.Round
    $ctx   = Get-SbaFrequencyContext -Cycle $cycle
    $behaviour = [string](Get-SbaSetting -Key 'rotation.onPoolExhausted')
    $endKey = $cycle.End.ToString('yyyy-MM-dd')
    $draw = {
        param($r)
        $p = @(Get-SbaRotationPool -Context $ctx -Round $r)
        if ($behaviour -ne 'newRound') { $p = @($p | Where-Object { [string]$_['due_date'] -le $endKey }) }
        return $p
    }
    $pool  = @(& $draw $round)
    $rolled = $false

    if ($pool.Count -eq 0) {
        if ($AllowRoundRollover -and $behaviour -eq 'newRound') {
            $round  = Start-SbaNextRound -CycleId $cycle.Id
            $pool   = @(& $draw $round)
            $rolled = $true
        } elseif ($behaviour -eq 'newRound') {
            # A look ahead (the Next run card, the preview) draws what the run
            # will draw, without moving the round: the run rolls over, so the
            # preview must not show an empty night.
            $round  = [int]$round + 1
            $pool   = @(& $draw $round)
            $rolled = $true
        } else {
            Write-SbaLogInfo -Component 'Rotation' -CorrelationId $CorrelationId `
                -Message 'Pool is empty; nothing to verify' -Context @{ cycle = $cycle.Label; round = $round; behaviour = $behaviour }
        }
    }

    $selected = @()
    $late = @{}
    if ($pool.Count -gt 0) {
        $rng = New-Object System.Random($Seed)

        # Fisher-Yates on a copy, driven by the seeded RNG. Sort-Object with a
        # random key would be neither uniform nor reproducible.
        $shuffle = {
            param($items)
            $arr = @($items)
            for ($i = $arr.Count - 1; $i -gt 0; $i--) {
                $j = $rng.Next(0, $i + 1)
                $tmp = $arr[$i]; $arr[$i] = $arr[$j]; $arr[$j] = $tmp
            }
            return $arr
        }

        # Machines that infrastructure kept from being verified go first: they
        # were drawn already and lost their night to something that was not
        # their fault. Only for their first two retries, so a repository that
        # stays down cannot take every night's quota.
        $neverFirst = [bool](Get-SbaSetting -Key 'rotation.prioritizeNeverVerified')
        $ordered = @()
        foreach ($d in @(Get-SbaVmDue | Where-Object { $_.Overdue -and $_.WasDueBy })) { $late[[int]$d.VmId] = [string]$d.WasDueBy }
        $dueKey = {
            param($v)
            if ($late.ContainsKey([int]$v['id']) -and [int](Get-SbaOrElse $v['lost_draws'] 0) -lt 2) { return $late[[int]$v['id']] }
            return [string]$v['due_date']
        }
        foreach ($grp in @($pool | Group-Object -Property { & $dueKey $_ } | Sort-Object -Property Name)) {
            $items = @($grp.Group)
            $retry = @($items | Where-Object { $n = [int](Get-SbaOrElse $_['nv_tries'] 0); $n -ge 1 -and $n -le 2 })
            $rest  = @($items | Where-Object { $n = [int](Get-SbaOrElse $_['nv_tries'] 0); -not ($n -ge 1 -and $n -le 2) })
            if ($neverFirst) {
                $never = @($rest | Where-Object { $null -eq $_['verify_count'] })
                $seen  = @($rest | Where-Object { $null -ne $_['verify_count'] })
                $ordered += @(& $shuffle $retry) + @(& $shuffle $never) + @(& $shuffle $seen)
            } else {
                $ordered += @(& $shuffle $retry) + @(& $shuffle $rest)
            }
        }
        $selected = @($ordered | Select-Object -First $Quota)

        # The last night of a sweep (17/11/2026): fewer machines are left than
        # the quota, and with "verify them again" chosen the rest of the run
        # is not left empty. It is filled with machines that were already
        # verified this round, the longest ago first. The round itself does not
        # move: what is left of it is still drawn first, and the next run
        # starts the next round as before, so no machine can lose its turn
        # because of this.
        if ($selected.Count -lt $Quota -and $behaviour -eq 'newRound') {
            $have = New-Object 'System.Collections.Generic.HashSet[int]'
            foreach ($v in $selected) { [void]$have.Add([int]$v['id']) }
            # Only machines that really were verified this round: a powered-off
            # machine that could not be mapped, or one whose dependency failed,
            # was not, and would only burn the slot again.
            $done = New-Object 'System.Collections.Generic.HashSet[int]'
            foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT DISTINCT rv.vm_id FROM run_vm rv JOIN run r ON r.id = rv.run_id
WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result IN ('Success','Warning','Failed');
'@ -Params @{ c = [int]$cycle.Id; rd = [int]$round })) { [void]$done.Add([int]$r['vm_id']) }
            # The pool of the round after this one holds the whole estate.
            $others = @(Get-SbaRotationPool -Context $ctx -Round ($round + 1) |
                        Where-Object { $done.Contains([int]$_['id']) -and -not $have.Contains([int]$_['id']) })
            # The ones verified longest ago first: a second look is worth most
            # where the last one is oldest. The shuffle first only decides
            # between machines last verified on the same day.
            $fill = @(@(& $shuffle $others) | Sort-Object -Property @{ Expression = { $d = $_['last_verified_date']; if ($d) { [string]$d } else { '' } } } |
                      Select-Object -First ($Quota - $selected.Count))
            foreach ($v in $fill) { $v['again_fill'] = $true }
            $selected = @($selected) + $fill
        }
    }

    $rank = 0
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($v in $selected) {
        $rank++
        [void]$out.Add([pscustomobject]@{
            VmId             = [int]$v['id']
            MoRef            = [string]$v['moref']
            VCenter          = [string](Get-SbaOrElse $v['vcenter'] '')
            Name             = [string]$v['name']
            CpuCount         = [int](Get-SbaOrElse $v['cpu_count'] 1)
            MemoryMib        = [int](Get-SbaOrElse $v['memory_mib'] 1024)
            ProvisionedBytes = [int64](Get-SbaOrElse $v['provisioned_bytes'] 0)
            BackupJobId      = [string]$v['backup_job_id']
            BackupJobName    = [string]$v['backup_job_name']
            RepositoryName   = [string](Get-SbaOrElse $v['repository_name'] '')
            Role             = [string]$v['role']
            NeverVerified    = ($null -eq $v['verify_count'])
            Again            = [bool]$v['again_fill']
            Overdue          = $late.ContainsKey([int]$v['id'])
            Frequency        = [string](Get-SbaOrElse $v['test_frequency'] 'normal')
            DueDate          = [string]$v['due_date']
            SeedRank         = $rank
        })
    }

    Write-SbaLogInfo -Component 'Rotation' -CorrelationId $CorrelationId -Message 'Selection drawn' `
        -Context @{
            cycle = $cycle.Label; round = $round; quota = $Quota; seed = $Seed
            poolBefore = $pool.Count; selected = $out.Count; rolledToNewRound = $rolled
            verifiedAgain = @($out.ToArray() | Where-Object { $_.Again }).Count
            overdue = @($out.ToArray() | Where-Object { $_.Overdue }).Count
            vms = ($out.ToArray() | ForEach-Object { $_.Name }) -join ','
        }

    return [pscustomobject]@{
        CycleId       = $cycle.Id
        CycleLabel    = $cycle.Label
        Round         = $round
        Quota         = $Quota
        Seed          = $Seed
        PoolBefore    = $pool.Count
        PoolAfter     = [Math]::Max(0, $pool.Count - @($out.ToArray() | Where-Object { -not $_.Again }).Count)
        RolledToNewRound = $rolled
        Selected      = $out.ToArray()
    }
}

# endregion
