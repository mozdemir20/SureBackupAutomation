#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Report ------------------------------------------------------------
#
# The aggregate behind the Reports page, and behind any report an operator
# sends upward. Everything here is derived from run and run_vm -- nothing is
# recomputed from Veeam and nothing is written -- so a report can be pulled
# for any period at any time, including while a run is in flight.
#
# Aggregation happens in PowerShell rather than in SQL on purpose. The whole
# estate produces a handful of run_vm rows per run, so even a year of history
# is a few hundred rows; doing it here keeps the query to one plain SELECT per
# table and avoids depending on SQLite features (window functions, FILTER)
# whose availability depends on the vendored engine's build.
#
# The result is shaped for a chart library and a table: every series is an
# array in a fixed order with no gaps, because a chart that silently drops the
# days on which nothing ran would overstate how continuous the coverage is.
#
# endregion

# Veeam's own vocabulary for the outcome of one machine in one run. Anything
# else -- a machine the run never reached -- counts as not attempted.
$script:SbaResultPassed  = 'Success'
$script:SbaResultWarned  = 'Warning'
$script:SbaResultFailed  = 'Failed'
$script:SbaResultSkipped = 'Skipped'

function Get-SbaRestorePointAge {
    <#
    .SYNOPSIS
        How current the restore points we actually proved were.
    .DESCRIPTION
        The one number from the old Reports page worth keeping. "The backup
        passed" is half an answer; the other half is how far back a recovery
        from the point we booted would take you. A verification that passed
        against last night's point and one that passed against a point from
        May are the same word on screen and completely different statements
        about recoverability.

        Measured as the gap between the restore point and the moment the
        machine finished being verified.

        Only passes and warnings are counted. A failed verification proves
        nothing, so the age of the point it failed against is not evidence.

        Windowed rather than all-time on purpose: one ancient point would
        otherwise own the "oldest" figure for ever, long after the backup job
        behind it had been fixed.
    #>
    [CmdletBinding()]
    param([int]$Days = 30)

    $cut = (Get-Date).Date.AddDays(-1 * [math]::Max(1, $Days)).ToString('yyyy-MM-dd')
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT v.name AS name, rv.restore_point_utc AS rp, rv.ended_utc AS ended
FROM   run_vm rv
JOIN   run r ON r.id = rv.run_id
JOIN   vm  v ON v.id = rv.vm_id
WHERE  r.run_date >= @cut
  AND  rv.result IN ('Success','Warning')
  AND  rv.restore_point_utc IS NOT NULL
  AND  rv.ended_utc IS NOT NULL;
'@ -Params @{ cut = $cut })

    $pairs = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        $a = [datetime]::MinValue; $b = [datetime]::MinValue
        if (-not [datetime]::TryParse([string]$row['rp'], [ref]$a)) { continue }
        if (-not [datetime]::TryParse([string]$row['ended'], [ref]$b)) { continue }
        $h = ($b.ToUniversalTime() - $a.ToUniversalTime()).TotalHours
        # A negative gap means the clocks disagree or the point was taken
        # while the run was in flight. Either way it is not a measurement.
        if ($h -lt 0) { continue }
        [void]$pairs.Add([pscustomobject]@{ Name = [string]$row['name']; Hours = $h })
    }
    if ($pairs.Count -eq 0) { return $null }

    $ordered = @($pairs | Sort-Object Hours)
    $mid     = [int][math]::Floor($ordered.Count / 2)
    $median  = if ($ordered.Count % 2 -eq 1) { $ordered[$mid].Hours }
               else { ($ordered[$mid - 1].Hours + $ordered[$mid].Hours) / 2 }
    $worst   = $ordered[$ordered.Count - 1]
    $best    = $ordered[0]

    return [pscustomobject]@{
        Days        = $Days
        Measured    = $ordered.Count
        MedianHours = [math]::Round($median, 1)
        BestHours   = [math]::Round($best.Hours, 1)
        WorstHours  = [math]::Round($worst.Hours, 1)
        WorstVm     = $worst.Name
        BestVm      = $best.Name
    }
}

function Get-SbaDashboardEstate {
    <#
    .SYNOPSIS
        Every eligible machine with where it stands in this cycle, and the
        cycle's progress day by day, for the dashboard (31/10/2026).
    .DESCRIPTION
        Machines come as compact rows [id, name, job, state, day, last pass], ordered by
        backup job then name, because the dashboard draws one square each and
        a 2,000-machine estate should stay a small answer. State is the
        machine's place in the current cycle and round:

          ok / warn / fail   verified this round: passed, passed with a
                             warning, failed (the round's latest verdict)
          blocked            tried this round, but infrastructure kept it
                             from a verdict; it stays in the pool
          due                not yet verified this round, passed before
          never              never passed a verification

        Day is the verdict's run date for the first three, else the last
        time the machine passed, else empty.

        Pace is the number of machines verified so far this round at the end
        of each day of the cycle, up to today: the same "verified" as the
        rotation pool (Success, Warning or Failed), over today's eligible
        machines.
    #>
    [CmdletBinding()]
    param()
    $cycle = Get-SbaCurrentCycle
    $p = @{ c = $cycle.Id; rd = $cycle.Round }
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT v.id AS id, v.name AS name, COALESCE(v.backup_job_name, '') AS job,
       (SELECT rv.result || '|' || r.run_date FROM run_vm rv JOIN run r ON r.id = rv.run_id
         WHERE rv.vm_id = v.id AND r.cycle_id = @c AND r.round = @rd AND rv.result IN ('Success','Warning','Failed')
         ORDER BY r.run_date DESC, rv.id DESC LIMIT 1) AS cyc,
       (SELECT COUNT(*) FROM run_vm rv JOIN run r ON r.id = rv.run_id
         WHERE rv.vm_id = v.id AND r.cycle_id = @c AND r.round = @rd AND rv.result = 'NotVerified') AS nv,
       (SELECT MAX(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id
         WHERE rv.vm_id = v.id AND rv.result IN ('Success','Warning')) AS last_pass
FROM   vm v
WHERE  v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0
ORDER  BY job COLLATE NOCASE, v.name COLLATE NOCASE;
'@ -Params $p)
    $ids = New-Object 'System.Collections.Generic.HashSet[int]'
    $machines = New-Object System.Collections.Generic.List[object]
    foreach ($r in $rows) {
        [void]$ids.Add([int]$r['id'])
        $state = 'never'; $day = [string](Get-SbaOrElse $r['last_pass'] '')
        $cyc = [string](Get-SbaOrElse $r['cyc'] '')
        if ($cyc) {
            $res, $day = $cyc -split '\|', 2
            $state = switch ($res) { 'Success' { 'ok' } 'Warning' { 'warn' } default { 'fail' } }
        } elseif ([int](Get-SbaOrElse $r['nv'] 0) -gt 0) { $state = 'blocked' }
        elseif ($day) { $state = 'due' }
        [void]$machines.Add(@([int]$r['id'], [string]$r['name'], [string]$r['job'], $state, $day, [string](Get-SbaOrElse $r['last_pass'] '')))
    }

    # The first verdict of each machine this round, counted by day.
    $first = @{}
    foreach ($f in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.vm_id AS vm_id, MIN(r.run_date) AS d FROM run_vm rv JOIN run r ON r.id = rv.run_id
WHERE  r.cycle_id = @c AND r.round = @rd AND rv.result IN ('Success','Warning','Failed')
GROUP  BY rv.vm_id;
'@ -Params $p)) {
        if (-not $ids.Contains([int]$f['vm_id'])) { continue }
        $k = [string]$f['d']; $first[$k] = 1 + [int](Get-SbaOrElse $first[$k] 0)
    }
    $today = (Get-Date).Date
    $n = 0
    $pace = @(for ($x = $cycle.Start; $x -le $today -and $x -le $cycle.End; $x = $x.AddDays(1)) {
        $k = $x.ToString('yyyy-MM-dd'); $n += [int](Get-SbaOrElse $first[$k] 0)
        [pscustomobject]@{ Date = $k; Verified = $n }
    })
    $out = [pscustomobject]@{
        Start    = $cycle.Start.ToString('yyyy-MM-dd')
        End      = $cycle.End.ToString('yyyy-MM-dd')
        Label    = $cycle.Label
        Round    = $cycle.Round
        Machines = $machines.ToArray()
        Pace     = $pace
        # [id, depth, why] of each machine with a passed verification.
        Depths   = @()
    }
    try { $dps = Get-SbaVmDepths; $out.Depths = @(foreach ($k in @($dps.Keys | Sort-Object)) { , @([int]$k, $dps[$k].Depth, $dps[$k].Why) }) }
    catch { Write-SbaLogWarn -Component 'Report' -Message 'How far the verifications went could not be read' -Context @{ error = $_.Exception.Message } }

    # Test frequencies in use (22/11/2026): the cycle is counted in tests,
    # and each machine's state is read against ITS period. Nothing changes
    # while every eligible machine is 'normal', so an untouched install gets
    # the very answer above.
    $mixed = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql @"
SELECT COUNT(*) FROM vm v WHERE v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0
  AND $(Get-SbaFrequencySql -Part Freq) = 'often';
"@) 0)
    if ($mixed -gt 0) { Add-SbaDashboardTestView -Estate $out -Cycle $cycle -Ids $ids }
    return $out
}

function Add-SbaDashboardTestView {
    # The dashboard's cycle when test frequencies are in use (22/11/2026),
    # counted exactly as Get-SbaCycleTestCounts counts it. A 'normal'
    # (Standard) machine is one test, an 'often' one a test in each part of
    # the cycle (23/11/2026: rotation.oftenTimes parts). Each machine's state
    # is read against its own period, and gets a 7th element: o / n.
    # Tests.Failed and TestFails are the counted tests whose verdict was
    # Failed, TestPace the tests done by each day.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Estate, [Parameter(Mandatory)]$Cycle, $Ids)
    $ctx = Get-SbaFrequencyContext -Cycle $Cycle
    $prm = Get-SbaFrequencyParams -Context $ctx
    $parts = [Math]::Max(1, [int]$ctx.Parts)
    $F = Get-SbaFrequencySql -Part Freq
    $real = "rv.result IN ('Success','Warning','Failed')"
    $inCyc = "rv.vm_id = v.id AND r.cycle_id = @c AND r.round = @rd AND $real"
    $cols = New-Object System.Collections.Generic.List[string]
    for ($i = 1; $i -le $parts; $i++) {
        $ps = $(if ($parts -ge 2) { $ctx.PartStarts[$i - 1] } else { $ctx.Start })
        $pe = $(if ($i -lt $parts) { $ctx.PartStarts[$i].AddDays(-1) } else { $ctx.End })
        # Open at both ends, as the halves were: a run of this cycle dated
        # outside it (a Start over moves the day's runs in) still counts.
        $prm["p${i}s"] = $(if ($i -eq 1) { '0001-01-01' } else { $ps.ToString('yyyy-MM-dd') })
        $prm["p${i}e"] = $(if ($i -eq $parts) { '9999-12-31' } else { $pe.ToString('yyyy-MM-dd') })
        [void]$cols.Add("       (SELECT MIN(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE $inCyc AND r.run_date BETWEEN @p${i}s AND @p${i}e) AS f_p$i")
        [void]$cols.Add("       (SELECT rv.result || '|' || r.run_date FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE $inCyc AND r.run_date BETWEEN @p${i}s AND @p${i}e ORDER BY r.run_date DESC, rv.id DESC LIMIT 1) AS l_p$i")
    }
    $rows = @(Invoke-SbaDbQuery -Sql @"
SELECT v.id AS id, $F AS freq,
       (SELECT MIN(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE $inCyc) AS f_any,
       (SELECT rv.result || '|' || r.run_date FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE $inCyc
         ORDER BY r.run_date DESC, rv.id DESC LIMIT 1) AS l_any,
$($cols -join ",`n")
FROM vm v WHERE v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0;
"@ -Params $prm)
    $by = @{}; foreach ($r in $rows) { $by[[int]$r['id']] = $r }
    $byDay = @{}; $fails = New-Object System.Collections.Generic.List[string]
    $state = { param($v) switch (($v -split '\|', 2)[0]) { 'Success' { 'ok' } 'Warning' { 'warn' } default { 'fail' } } }
    $cur = $(if ($parts -ge 2) { [int]$ctx.Half } else { 1 })
    $list = $Estate.Machines
    for ($i = 0; $i -lt $list.Count; $i++) {
        $m = $list[$i]
        $r = $by[[int]$m[0]]; if (-not $r) { continue }
        # The tests this machine makes this cycle, each as [first day, latest verdict].
        if ([string]$r['freq'] -eq 'often') {
            $pieces = @(for ($j = 1; $j -le $parts; $j++) { , @($r["f_p$j"], $r["l_p$j"]) })
            $current = $pieces[$cur - 1]; $t = 'o'
        } else {
            $pieces = @(, @($r['f_any'], $r['l_any'])); $current = $pieces[0]; $t = 'n'
        }
        foreach ($pc in $pieces) {
            if ($pc[0]) { $k = [string]$pc[0]; $byDay[$k] = 1 + [int](Get-SbaOrElse $byDay[$k] 0) }
            if ($pc[1] -and ([string]$pc[1]).StartsWith('Failed|')) { [void]$fails.Add((([string]$pc[1]) -split '\|', 2)[1]) }
        }
        if ($current[1]) {
            $m[3] = & $state ([string]$current[1]); $m[4] = (([string]$current[1]) -split '\|', 2)[1]
        } elseif ($m[3] -in @('ok', 'warn', 'fail')) {
            # Verified this cycle, but not in its current part: an 'often'
            # machine whose test of this part is still to come.
            $m[3] = $(if ($m[5]) { 'due' } else { 'never' }); $m[4] = [string]$m[5]
        }
        $list[$i] = @($m + $t)
    }
    $today = (Get-Date).Date; $n = 0
    $tp = @(for ($x = $Cycle.Start; $x -le $today -and $x -le $Cycle.End; $x = $x.AddDays(1)) {
        $k = $x.ToString('yyyy-MM-dd'); $n += [int](Get-SbaOrElse $byDay[$k] 0)
        [pscustomobject]@{ Date = $k; Done = $n }
    })
    $tc = Get-SbaCycleTestCounts -Context $ctx
    $Estate | Add-Member -NotePropertyName Unit -NotePropertyValue 'test'
    $Estate | Add-Member -NotePropertyName Tests -NotePropertyValue ([pscustomobject]@{
        Due = $tc.Due; Done = $tc.Done; Failed = $fails.Count; Left = $tc.Left; Missed = $tc.Missed; SetAside = $tc.SetAside
        OftenAhead = $tc.OftenAhead; Often = $tc.Often
        Parts = $parts; Part = $cur; OftenTimes = $ctx.Times
        PartStarts = @($(if ($parts -ge 2) { $ctx.PartStarts | ForEach-Object { $_.ToString('yyyy-MM-dd') } }))
        # The first day of the next part, while one is still to come.
        Split = $(if ($parts -ge 2 -and $cur -lt $parts) { $ctx.Split.ToString('yyyy-MM-dd') } else { $null })
    })
    $Estate | Add-Member -NotePropertyName TestPace -NotePropertyValue $tp
    $Estate | Add-Member -NotePropertyName TestFails -NotePropertyValue @($fails | Sort-Object)
}

function Get-SbaFailureHint {
    <#
    .SYNOPSIS
        Plain-language meaning for a Veeam failure message the operator can
        actually act on.
    .DESCRIPTION
        Some verification failures say nothing about the backup and
        everything about how VBR is set up. Left as the raw Veeam string they
        read like a corrupt backup, which is the most expensive possible
        misreading for this product: the whole point is to tell an operator
        whether a restore would work.

        Measured on 2026-09-10: enabling the malware scan against a Linux
        guest failed the verification outright with "This operation requires
        a default Linux mount server to be set". The backup was fine. The
        same failure happens whatever mechanism the tool uses to select
        machines, and every Linux machine in the estate would hit it.

        Returns $null when nothing is known about the message, so the caller
        simply shows the original text.
    #>
    [CmdletBinding()]
    param([string]$Message)

    if (-not $Message) { return $null }

    $hints = @(
        @{
            Match  = 'default Linux mount server'
            Kind   = 'infrastructure'
            Cause  = 'This is a VBR configuration gap, not a problem with the backup.'
            Action = 'Scanning a Linux machine''s backup for malware or with YARA needs a default Linux mount server. Set one in the Veeam console under General Options, or turn those two scans off on the Test profile page.'
        }
        @{
            Match  = 'antivirus|no supported antivirus'
            Kind   = 'infrastructure'
            Cause  = 'This is a VBR configuration gap, not a problem with the backup.'
            Action = 'The malware scan runs the antivirus installed on the mount server. Install a supported one there, or turn the malware scan off on the Test profile page.'
        }
        @{
            # Measured on run 28 (2026-09-12): linux-10 spent 31 minutes in
            # "Publishing" and failed with "Selected gateway server ddve is
            # unavailable". The backup file was never opened, so the verdict
            # says nothing about the backup -- but "Failed" next to a machine
            # name reads as if it did.
            Match  = 'gateway server .+ is unavailable|Unable to connect to Data Domain|repository is unavailable'
            Kind   = 'infrastructure'
            Cause  = 'The repository holding this backup could not be reached, so the machine was never booted.'
            Action = 'Nothing here says the backup is unreadable. Check that the repository and its gateway server are online in the Veeam console; the machine is tried again on the next run.'
        }
        @{
            # This tool's mount server check (Get-SbaVeeamMountServerProblem),
            # and what Veeam says without it: on VBR-01, 16/10/2026, vPower
            # NFS 13.0.2.29 under a 13.1 backup server answered "File
            # web-36.vmx doesn't exist" for a restore point that held it.
            Match  = 'mount server of repository .+ out of date|^Publishing: .*(NFS status code|\.vmx doesn''t exist|Failed to find RFS item)'
            Kind   = 'infrastructure'
            Cause  = 'Veeam could not publish the backup to boot it -- most often because the repository''s mount server still runs older Veeam components than the backup server -- so the machine was never booted.'
            Action = 'Nothing here says the backup is unreadable. In the Veeam console, open Backup Infrastructure > Managed Servers and upgrade the mount server of the backup''s repository (Veeam marks it as needing an update); the machine is tried again on the next run.'
        }
        @{
            # The lab, not the machine (07/11/2026): its routing engine or
            # proxy appliance did not come up, its isolated networks could not
            # be created, or the backup's datastore did not reach its host.
            # Two in a row and the run stops using that lab.
            Match  = '^The lab failed, not the machine|^(Starting virtual lab|Network Mapping)|proxy appliance|routing engine|DVPort|port persistence|backup datastore to the ESXi host'
            Kind   = 'infrastructure'
            Cause  = 'The virtual lab did not start properly, so the machine was never booted. Nothing here says the backup is bad.'
            Action = 'Open the lab in the Veeam console and check its proxy appliance (its network, its IP address or DHCP, and whether the wizard asks to update it) and that the lab''s host can mount the backup over vPower NFS. When a lab fails twice in one run, its other machines go to other labs or wait for the next run.'
        }
        @{
            Match  = 'has no objects to process'
            Kind   = 'infrastructure'
            Cause  = 'The lab started but Veeam found nothing in the job to verify, so this machine was never tested.'
            Action = 'The machine stays in the pool and will be drawn again. If it repeats, open the SureBackup job in the Veeam console and check that its application group still holds a machine - something outside this tool may be rewriting the job.'
        }
        @{
            # This tool's own headroom check (Test-SbaHostMemoryHeadroom): the
            # machine was never started, so the result says nothing about it.
            Match  = '^Host capacity:'
            Kind   = 'infrastructure'
            Cause  = 'The lab''s host did not have the memory to start this machine without crowding its other workloads, so it was not started.'
            Action = 'Nothing is wrong with the backup, and the machine is tried first on the next run. If it keeps happening, give it less memory in its own Test settings (Virtual Machines, open the machine, Allocated memory), move the run to a quieter hour, or raise the host memory ceiling in Settings > Virtual labs if the host''s other workloads can spare it.'
        }
        @{
            # The machine booted and answered the heartbeat (VMware Tools
            # runs), but not ping: nearly always the guest's own firewall.
            # Photon OS drops ICMP by default; so does Windows Firewall
            # unless the lab turns it off. Measured here: every ping failure
            # in 103 verifications was a Photon machine.
            Match  = '^Running ping test'
            Kind   = 'machine'
            Cause  = 'The machine booted and its guest answered the heartbeat, but did not answer ping. That is usually the guest''s own firewall, not the backup.'
            Action = 'Allow ICMP echo in the guest and take a new backup: Photon OS blocks ping by default (add -A INPUT -p icmp -j ACCEPT to /etc/systemd/scripts/ip4save); on Windows, turn on "Disable Windows firewall in the lab" in the Test profile. If the machine is not meant to answer ping, turn the ping test off in its own Test settings on the Virtual Machines page.'
        }
        @{
            # A machine started beside it (vm_dependency) could not be booted
            # or did not come up, so this one was never judged (1.7.0).
            Match  = 'started with (it|this machine),|a machine it is started with|its dependencies form a loop|machines started with it, more than'
            Kind   = 'infrastructure'
            Cause  = 'A machine this one is started with -- a domain controller or other server it needs -- could not be booted or did not come up in the lab, so this machine was not judged. Nothing here says its own backup is bad.'
            Action = 'Open the named machine on the Virtual Machines page: check that it has a recent restore point and look at its own record. Or change "Boot order in the lab" in this machine''s Tests window. The machine stays in the pool and is tried again on the next run.'
        }
        @{
            # An SQL Server test that ran as Veeam's service account (1.7.0).
            Match  = 'Application test account: it ran as Veeam'
            Kind   = 'machine'
            Cause  = 'The SQL Server test ran as Veeam''s own service account, which the lab copy usually refuses ("OpenSCManager FAILED 5: Access is denied"), so the failure is likely about the account, not the backup.'
            Action = 'Choose an account from Veeam''s Credentials Manager under "Runs as" in the machine''s Tests window, or for every machine on the Test Profile page: one with administrator rights on the machine and the right to connect to SQL Server. For a domain account, boot the domain controller first (Boot order in the lab).'
        }
        @{
            # An application test that ran with nothing beside the machine.
            Match  = 'Application test: this machine was verified on its own'
            Kind   = 'machine'
            Cause  = 'The application test may have failed because no domain controller or DNS server was running next to the machine, not because of its backup.'
            Action = 'Open the machine''s Tests window on the Virtual Machines page and add its domain controller or DNS server under "Boot order in the lab": it is then booted first in the same lab and the application test has something to talk to. Or remove the role: the machine is then still verified by boot, heartbeat and ping.'
        }
        @{
            # This tool's resource pool check: never started, so nothing learnt.
            Match  = '^Resource pool (limit|reservation):'
            Kind   = 'infrastructure'
            Cause  = 'The lab''s resource pool in vSphere could not take this machine, so it was not started.'
            Action = 'Nothing is wrong with the backup, and the machine is tried first on the next run. Veeam creates the lab''s pool with no limit and an expandable reservation; if someone has set a limit or a fixed reservation on it (in vCenter, the pool named after the lab), raise or remove it, or give the machine less memory in its own Test settings.'
        }
        @{
            # vSphere refusing to power the machine on for lack of resources.
            # Deliberately narrow: "failed to power on" alone can be a broken
            # VM configuration in the backup, which IS a finding about it.
            Match  = 'insufficient (memory |cpu )?resources|InsufficientResources|not enough (physical )?(memory|cpu)|admission control|failover (level|capacity)|exceed(s|ed)? (the )?(memory |cpu )?(limit|reservation) of (the )?resource pool'
            Kind   = 'infrastructure'
            Cause  = 'vSphere refused to start the machine for lack of resources on the lab''s host -- memory, CPU, a resource pool limit or HA admission control -- so its backup was never tested.'
            Action = 'Check the lab host''s free memory, any resource pool limits the lab''s machines fall under, and HA admission control on its cluster. The machine is tried first on the next run.'
        }
        @{
            # The most common failure on this estate, and the one most often
            # misread. The backup WAS published -- Veeam mounted it and the
            # machine was registered -- so the file is readable; what did not
            # happen is the guest reporting a heartbeat inside the allowed
            # time. That is still a failure worth having, but it points at the
            # guest, not at the backup.
            Match  = 'did not boot in the allotted time|OS did not boot'
            Cause  = 'The backup was published and the machine started, but the guest never reported that it was up within the time allowed.'
            Action = 'Check that VMware Tools is installed and running in that machine - the heartbeat test needs it. If the guest is simply slow (a database or a mail server replaying logs), give this machine more boot time in its own Test settings (Virtual Machines, open the machine) rather than raising it for every machine on the Test profile page.'
        }
        @{
            Match  = 'not enough (free )?(disk )?space|insufficient (disk )?space'
            Kind   = 'infrastructure'
            Cause  = 'The lab ran out of room, so the machine never got a fair test.'
            Action = 'Free space on the lab''s cache datastore, or lower the quota so fewer machines boot together.'
        }
        @{
            # Anything else that went wrong while Veeam was still publishing
            # the backup into the lab: the machine was never started, so the
            # result says nothing about it. Last, so the specific repository
            # message above wins when both match.
            Match  = '^Publishing:'
            Kind   = 'infrastructure'
            Cause  = 'The lab could not mount the backup, so the machine was never started.'
            Action = 'Check the repository, its gateway server and the vPower NFS service in the Veeam console. The machine is tried again on the next run.'
        }
    )

    foreach ($h in $hints) {
        if ($Message -imatch $h.Match) {
            return [pscustomobject]@{ Cause = $h.Cause; Action = $h.Action; Kind = $(if ($h.ContainsKey('Kind')) { $h['Kind'] } else { 'machine' }) }
        }
    }
    return $null
}

function Get-SbaFailureKind {
    <#
    .SYNOPSIS
        'infrastructure' when a failure says nothing about the machine, else 'machine'.
    .DESCRIPTION
        A repository that could not be reached, a lab that ran out of room, a
        VBR setting that is missing: the machine was never given a fair test,
        and "Failed" next to its name reads as if its backup were bad. Those
        runs are recorded as NotVerified instead (see Update-SbaInfrastructureVerdicts):
        not a verdict, not counted in any pass rate, and the machine goes back
        into the pool to be tried again.

        A guest that does not boot in time is NOT infrastructure: the backup
        was published and started, and what happened next is about the machine.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Message)
    if (-not $Message) { return 'machine' }
    $h = Get-SbaFailureHint -Message $Message
    if ($h -and $h.Kind -eq 'infrastructure') { return 'infrastructure' }
    return 'machine'
}

function Update-SbaInfrastructureVerdicts {
    <#
    .SYNOPSIS
        Turns Failed rows whose reason is infrastructure into NotVerified, and
        recounts the runs they belong to.
    .DESCRIPTION
        Called when a run completes (for that run) and once at start-up (for
        everything recorded before NotVerified existed). Idempotent: it only
        ever looks at rows that are still Failed.
    #>
    [CmdletBinding()]
    param([int]$RunId)
    $sql = "SELECT id, run_id, error_message FROM run_vm WHERE result = 'Failed' AND error_message IS NOT NULL AND error_message <> ''"
    $p = @{}
    # With -RunId it is that run's own runner, closing it (Complete-SbaRun).
    # Without, it must never touch a run that is still going: its runner
    # sweeps rows it considers unfinished at the end, and a result changed
    # under it from another process was swept to Skipped (run 66, 2026-09-29).
    if ($RunId) { $sql += ' AND run_id = @r'; $p['r'] = $RunId }
    else { $sql += " AND run_id IN (SELECT id FROM run WHERE status <> 'running')" }
    $runs = New-Object System.Collections.Generic.HashSet[int]
    foreach ($r in @(Invoke-SbaDbQuery -Sql ($sql + ';') -Params $p)) {
        if ((Get-SbaFailureKind -Message ([string]$r['error_message'])) -ne 'infrastructure') { continue }
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE run_vm SET result = 'NotVerified' WHERE id = @id;" -Params @{ id = [int]$r['id'] })
        [void]$runs.Add([int]$r['run_id'])
    }
    foreach ($id in $runs) {
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run SET
    failed       = (SELECT COUNT(*) FROM run_vm WHERE run_id = @r AND result = 'Failed'),
    skipped      = (SELECT COUNT(*) FROM run_vm WHERE run_id = @r AND (result IS NULL OR result IN ('Skipped','NotRunning','NotVerified'))),
    not_verified = (SELECT COUNT(*) FROM run_vm WHERE run_id = @r AND result = 'NotVerified')
WHERE id = @r AND status <> 'running';
'@ -Params @{ r = $id })
    }
    # A run that finished under an older build (or while this was being
    # applied) can hold NotVerified rows its counters never saw.
    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE run SET
    failed       = (SELECT COUNT(*) FROM run_vm WHERE run_id = run.id AND result = 'Failed'),
    skipped      = (SELECT COUNT(*) FROM run_vm WHERE run_id = run.id AND (result IS NULL OR result IN ('Skipped','NotRunning','NotVerified'))),
    not_verified = (SELECT COUNT(*) FROM run_vm WHERE run_id = run.id AND result = 'NotVerified')
WHERE status <> 'running'
  AND COALESCE(not_verified, 0) <> (SELECT COUNT(*) FROM run_vm WHERE run_id = run.id AND result = 'NotVerified');
'@)
    return $runs.Count
}
