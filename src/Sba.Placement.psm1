#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Placement ---------------------------------------------------------
#
# Decides which Virtual Lab each of the run's VMs boots in, and explains why.
#
# Lab capacity is not readable from anywhere: the labs' vCenter resource pools
# report unlimited, expandable CPU and memory allocation, so there is no
# ceiling to query. That is why budgets are tool-owned settings with sane
# seeds, and why every decision carries a human-readable reason instead of
# being a black box the operator has to trust.
#
# What a lab has to sustain has changed twice, and the current answer is the
# simplest of the three:
#
#   linked jobs        Veeam booted machines in waves of MaxConcurrentVMs, so
#   (until 09-10)      a lab had to sustain the largest wave: a top-N sum.
#
#   one application    every member powers on together and MaxConcurrentVMs is
#   group per lab      ignored -- measured 2026-09-10, three machines with the
#   (09-11, briefly)   job set to 1, all three started in the same second --
#                      so a lab had to sustain the SUM of everything it held.
#
#   one machine per    a machine is verified alone, in its own session, and
#   session (current)  the next one starts only when it finishes. A lab
#                      therefore sustains exactly ONE machine at a time: the
#                      LARGEST it is given.
#
# The third shape exists because an application group is a dependency chain:
# when one member fails to start, Veeam abandons the rest of the group.
# Measured 2026-09-11 -- a group of two where the first machine failed its
# ping test; the second never booted, never appeared in the session log, and
# came back NotRunning. A shared group therefore let one bad machine cost a
# whole run's worth of verification. Isolation is worth its price, but the
# price is paid here: the binding constraint stops being memory and becomes
# time.
#
# So there are two kinds of limit now, and they answer different questions.
#
#   does it FIT      vCPU, memory and cache are measured against the single
#                    LARGEST machine a lab would hold, not the sum. A lab with
#                    a 16 GiB budget can verify twenty 8 GiB machines in one
#                    run; it could never have verified two of them at once.
#                    Memory is additionally capped per ESXi host, because two
#                    labs on one box genuinely do run at the same time as each
#                    other.
#
#   does it FINISH   a lab works through its queue in series, so queue length
#                    is bounded by the run window: minutesPerMachine x queue
#                    must fit inside run.maxDurationMinutes. A lab's
#                    cap_vms_per_run, when set, is the operator's own
#                    ceiling on top of that.
#
# Objective: the shortest queue. Labs run in parallel with each other and each
# spends roughly the same time per machine however large it is, so an even
# split is what finishes earliest. Resource load only breaks ties, which still
# lets a lab that is tight on cache lose a coin flip.
#
# Scoring on resource load alone cannot work here, and the reason is worth
# recording because the same trap caught the previous two models: with peaks
# taken as a maximum rather than a sum, a lab's load stops moving as soon as
# it holds one big machine, so it stops telling labs apart and the first lab
# in key order absorbs the whole queue.
#
# VMs are placed largest-memory-first (LPT) so a big VM is never left with
# nowhere to go. Greedy is not optimal bin packing, but at quotas in the tens
# it is indistinguishable from optimal and its decisions are explainable,
# which matters more here than the last few percent of balance.

function Get-SbaLabPeak {
    <#
    .SYNOPSIS
        What a lab has to sustain in one dimension: its largest single
        machine, optionally including one candidate.
    .DESCRIPTION
        A lab verifies one machine at a time, so the peak in every dimension
        is a maximum, not a sum. This replaced a total on 2026-09-11, which
        had itself replaced a top-N "wave peak" the day before; the header
        records why each model stopped being true.

        Both predecessors shared a defect worth remembering: they were also
        used as the placement OBJECTIVE, and neither kept growing once a lab
        was reasonably full, so peak load stopped distinguishing labs and one
        lab absorbed the queue (an 18/1 split at quota 19 on this estate). A
        maximum is worse still in that respect, which is why the objective is
        now queue length and this figure only breaks ties.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param(
        [AllowEmptyCollection()]$Values,
        $Extra
    )
    $peak = [double]0
    if ($Values) { foreach ($v in $Values) { if ([double]$v -gt $peak) { $peak = [double]$v } } }
    if ($null -ne $Extra -and [double]$Extra -gt $peak) { $peak = [double]$Extra }
    return $peak
}

function Get-SbaTestVCenterMap {
    <#
    .SYNOPSIS
        placement.testVCenter as a hashtable: source vCenter key -> the
        vCenter key whose labs its machines are verified in.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param($Value)
    if (-not $PSBoundParameters.ContainsKey('Value')) { $Value = Get-SbaSetting -Key 'placement.testVCenter' }
    $m = @{}
    if ($null -eq $Value) { return $m }
    $src = @{}
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in @($Value.Keys)) { $src[[string]$k] = $Value[$k] } }
    else { foreach ($p in @($Value.PSObject.Properties)) { $src[[string]$p.Name] = $p.Value } }
    foreach ($k0 in @($src.Keys)) {
        $k = ([string]$k0).Trim().ToLowerInvariant(); $v = ([string]$src[$k0]).Trim().ToLowerInvariant()
        if ($k -and $v -and $v -ne $k) { $m[$k] = $v }
    }
    return $m
}

# Where machines are verified, as a target string (07/11/2026). Before, only
# a vCenter could be named; one vCenter often runs both sites, as two
# datacenters, two clusters, or one stretched cluster whose hosts are the
# sites. So a target is one of:
#   <vc>             every lab of that vCenter
#   <vc>|dc|<name>   the labs whose host is in that datacenter
#   <vc>|cl|<name>   the labs whose host is in that cluster
#   lab|<id>         one lab (database id)
#   lab|<id>,lab|<id>,...  any of these labs (07/11/2026; labs only, so a
#                    datacenter or cluster name with a comma cannot split)
# 'own' (or the machine's own bare vCenter) means no choice.

function Test-SbaLabInTarget {
    <#
    .SYNOPSIS
        True when the lab is one of the target's labs.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Lab, [string]$Target)
    $t = ([string]$Target).Trim().ToLowerInvariant()
    if (-not $t) { return $false }
    if ($t -match '^lab\|\d+(,lab\|\d+)+$') { return (@($t -split ',' | ForEach-Object { [int]($_ -replace '^lab\|', '') }) -contains [int]$Lab.Id) }
    if ($t -match '^lab\|(\d+)$') { return ([int]$Lab.Id -eq [int]$Matches[1]) }
    $p = $t -split '\|', 3
    if (([string]$Lab.VCenter).ToLowerInvariant() -ne $p[0]) { return $false }
    if ($p.Count -lt 3) { return $true }
    switch ($p[1]) {
        'dc' { return (([string]$Lab.HostDatacenter).ToLowerInvariant() -eq $p[2]) }
        'cl' { return (([string]$Lab.HostCluster).ToLowerInvariant() -eq $p[2]) }
    }
    return $false
}

function Format-SbaTestTarget {
    <#
    .SYNOPSIS
        A target in words: "lab X", "datacenter D of vc", "cluster C of vc",
        "vCenter vc".
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Target, [object[]]$Labs)
    $t = ([string]$Target).Trim()
    if ($t -match '^lab\|\d+(,lab\|\d+)+$') {
        $names = foreach ($x in ($t -split ',')) { $id = [int]($x -replace '^lab\|', ''); $l = @($Labs | Where-Object { [int]$_.Id -eq $id }) | Select-Object -First 1; $(if ($l) { [string]$l.Name } else { 'a lab that no longer exists' }) }
        return ('labs ' + (@($names) -join ', '))
    }
    if ($t -match '^lab\|(\d+)$') {
        $id = [int]$Matches[1]
        $l = @($Labs | Where-Object { [int]$_.Id -eq $id }) | Select-Object -First 1
        return $(if ($l) { 'lab ' + $l.Name } else { 'a lab that no longer exists' })
    }
    $p = $t -split '\|', 3
    if ($p.Count -ge 3) { return ('{0} {1} of {2}' -f $(if ($p[1] -eq 'dc') { 'datacenter' } else { 'cluster' }), $p[2], $p[0]) }
    return ('vCenter ' + $t)
}

function Test-SbaTestTarget {
    <#
    .SYNOPSIS
        '' when the target can be stored, else why not.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Target, [string[]]$KnownVCenters)
    $t = ([string]$Target).Trim().ToLowerInvariant()
    if (-not $t -or $t -eq 'own') { return '' }
    if ($t -match '^lab\|\d+(,lab\|\d+)+$') {
        foreach ($x in ($t -split ',')) {
            $id = [int]($x -replace '^lab\|', '')
            if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM lab WHERE id = @i;' -Params @{ i = $id })) { return ('No such lab: {0}' -f $id) }
        }
        return ''
    }
    if ($t.Contains(',')) { return 'Only labs can be chosen together' }
    if ($t -match '^lab\|(\d+)$') {
        if ([int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM lab WHERE id = @i;' -Params @{ i = [int]$Matches[1] })) { return '' }
        return ('No such lab: {0}' -f $Matches[1])
    }
    $p = $t -split '\|', 3
    if ($KnownVCenters -notcontains $p[0]) { return ('Not a configured vCenter: {0}' -f $p[0]) }
    if ($p.Count -eq 1) { return '' }
    if ($p.Count -eq 3 -and @('dc', 'cl') -contains $p[1] -and $p[2]) { return '' }
    return ('Not a place to verify in: {0}' -f $Target)
}

function Get-SbaFolderKey {
    <#
    .SYNOPSIS
        The key of a vCenter VM folder in placement.testFolder:
        "<vCenter key>|<datacenter>/<folder>/...", lower case.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$VCenter, [object[]]$Path)
    $p = @($Path | Where-Object { $null -ne $_ -and [string]$_ -ne '' } | ForEach-Object { ([string]$_).Trim() })
    if (-not $VCenter -or $p.Count -eq 0) { return '' }
    return ('{0}|{1}' -f ([string]$VCenter).Trim(), ($p -join '/')).ToLowerInvariant()
}

function Get-SbaTestFolderMap {
    <#
    .SYNOPSIS
        placement.testFolder as a hashtable: folder key (Get-SbaFolderKey) ->
        'own' or the vCenter key whose labs the folder's machines use.
    .DESCRIPTION
        Added 07/11/2026 with the Folders view: "the machines in this folder
        are verified in DR" is how an operator thinks about it, and a vCenter
        is too coarse when one holds both kinds of machine. A rule covers the
        folder's subfolders too; the deepest folder with a rule wins.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param($Value)
    if (-not $PSBoundParameters.ContainsKey('Value')) { $Value = Get-SbaSetting -Key 'placement.testFolder' }
    $m = @{}
    if ($null -eq $Value) { return $m }
    $src = @{}
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in @($Value.Keys)) { $src[[string]$k] = $Value[$k] } }
    else { foreach ($p in @($Value.PSObject.Properties)) { $src[[string]$p.Name] = $p.Value } }
    foreach ($k0 in @($src.Keys)) {
        $k = ([string]$k0).Trim().ToLowerInvariant(); $v = ([string]$src[$k0]).Trim().ToLowerInvariant()
        if ($k -match '^[^|]+\|.+' -and $v) { $m[$k] = $v }
    }
    return $m
}

function Get-SbaTagKey {
    <#
    .SYNOPSIS
        The key of a vSphere tag in placement.testTag and tests.groupRules:
        "<category>:<tag>", lower case.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Category, [string]$Tag)
    if (-not $Tag) { return '' }
    return ('{0}:{1}' -f ([string]$Category).Trim(), ([string]$Tag).Trim()).ToLowerInvariant()
}

function Get-SbaVmTagKeys {
    <#
    .SYNOPSIS
        A machine's tags (vm.vc_tags, JSON [{c,t}]) as sorted tag keys.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param($Tags)
    $list = @()
    if ($Tags -is [string]) { try { $list = @(ConvertFrom-Json -InputObject $Tags) } catch { $list = @() } }
    elseif ($null -ne $Tags -and $Tags -isnot [DBNull]) { $list = @($Tags) }
    $keys = foreach ($x in $list) { if ($x -and $x.t) { Get-SbaTagKey -Category $x.c -Tag $x.t } }
    return @(@($keys) | Where-Object { $_ } | Sort-Object -Unique)
}

function Get-SbaTestTagMap {
    <#
    .SYNOPSIS
        placement.testTag as a hashtable: tag key (Get-SbaTagKey) -> 'own' or
        a target, for the machines that carry the tag (07/11/2026).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param($Value)
    if (-not $PSBoundParameters.ContainsKey('Value')) { $Value = Get-SbaSetting -Key 'placement.testTag' }
    $m = @{}
    if ($null -eq $Value) { return $m }
    $src = @{}
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in @($Value.Keys)) { $src[[string]$k] = $Value[$k] } }
    else { foreach ($p in @($Value.PSObject.Properties)) { $src[[string]$p.Name] = $p.Value } }
    foreach ($k0 in @($src.Keys)) {
        $k = ([string]$k0).Trim().ToLowerInvariant(); $v = ([string]$src[$k0]).Trim().ToLowerInvariant()
        if ($k -match '^[^:]*:.+' -and $v) { $m[$k] = $v }
    }
    return $m
}

function Resolve-SbaTestVCenter {
    <#
    .SYNOPSIS
        Where one machine is verified: @{ VCenter; From; Folder }. VCenter ''
        = its own vCenter's labs. From is 'machine' (its own choice),
        'folder' (placement.testFolder; Folder names it), 'setting'
        (placement.testVCenter) or ''. The nearest choice wins: the machine,
        then its deepest folder with a rule, then its vCenter.
    #>
    [CmdletBinding()]
    param([string]$VmVCenter, $Override, [hashtable]$Map, $FolderPath, [hashtable]$FolderMap, $Tags, [hashtable]$TagMap)
    $own = ([string]$VmVCenter).Trim().ToLowerInvariant()
    $o = $(if ($null -eq $Override -or $Override -is [DBNull]) { '' } else { ([string]$Override).Trim().ToLowerInvariant() })
    if ($o -eq 'own') { return @{ VCenter = ''; From = 'machine'; Folder = '' } }
    if ($o) { return @{ VCenter = $(if ($o -eq $own) { '' } else { $o }); From = 'machine'; Folder = '' } }
    # Then its tags (07/11/2026), ahead of its folder: a tag is set on the
    # machine itself. With several tagged rules, the first tag by name wins.
    if ($TagMap -and $TagMap.Count) {
        foreach ($tk in (Get-SbaVmTagKeys -Tags $Tags)) {
            if ($TagMap.ContainsKey($tk)) {
                $t = [string]$TagMap[$tk]
                return @{ VCenter = $(if ($t -eq 'own' -or $t -eq $own) { '' } else { $t }); From = 'tag'; Folder = ''; Tag = $tk }
            }
        }
    }
    if ($own -and $FolderMap -and $FolderMap.Count) {
        $path = @()
        if ($FolderPath -is [string]) { try { $path = @(ConvertFrom-Json -InputObject $FolderPath) } catch { $path = @() } }
        elseif ($null -ne $FolderPath -and $FolderPath -isnot [DBNull]) { $path = @($FolderPath) }
        for ($n = $path.Count; $n -ge 1; $n--) {
            $fk = Get-SbaFolderKey -VCenter $own -Path @($path[0..($n - 1)])
            if ($fk -and $FolderMap.ContainsKey($fk)) {
                $t = [string]$FolderMap[$fk]
                return @{ VCenter = $(if ($t -eq 'own' -or $t -eq $own) { '' } else { $t }); From = 'folder'; Folder = (@($path[0..($n - 1)]) -join '/') }
            }
        }
    }
    if ($own -and $Map -and $Map.ContainsKey($own)) { return @{ VCenter = $Map[$own]; From = 'setting'; Folder = '' } }
    return @{ VCenter = ''; From = ''; Folder = '' }
}

function Get-SbaVmTurnTimes {
    <#
    .SYNOPSIS
        How long each machine's turn in a lab takes, from its own past.
    .DESCRIPTION
        The mean of its last five verifications that reached a verdict, each
        from its first step to its last: preparing the lab, the job, the boot,
        the tests and the clean-up, with whatever booted first. A row without
        steps counts its time in the lab plus what the others took around
        theirs. Measured 24/11/2026 over 130 past runs: the run's length off
        by 2.2 minutes (median) against 16 for a flat figure per machine.
    .OUTPUTS
        ByVm: id -> Seconds, Runs. AverageSec: the last fifty turns of every
        machine, $null when none was verified yet.
    #>
    [CmdletBinding()]
    param([int[]]$VmId, [int]$Last = 5)
    $sql = @'
SELECT vm_id, dur, span FROM (
  SELECT rv.id AS id, rv.vm_id AS vm_id, rv.duration_sec AS dur,
         (julianday(MAX(COALESCE(l.end_utc, l.start_utc))) - julianday(MIN(l.start_utc))) * 86400.0 AS span
  FROM   run_vm rv LEFT JOIN run_vm_log l ON l.run_vm_id = rv.id
  WHERE  rv.duration_sec > 0 AND rv.result IN ('Success', 'Warning', 'Failed') {0}
  GROUP  BY rv.id)
ORDER BY id DESC {1};
'@
    $num = { param($x) if ($null -eq $x -or $x -is [DBNull]) { 0.0 } else { [double]$x } }
    $all = @(Invoke-SbaDbQuery -Sql ($sql.Replace('{0}', '').Replace('{1}', 'LIMIT 50')))
    $around = @($all | Where-Object { (& $num $_['span']) -ge (& $num $_['dur']) } | ForEach-Object { (& $num $_['span']) - (& $num $_['dur']) })
    $extra = $(if ($around.Count) { [double]($around | Measure-Object -Average).Average } else { 0.0 })
    $sec = { param($r) $sp = & $num $r['span']; $du = & $num $r['dur']; if ($sp -ge $du -and $sp -lt 43200) { $sp } else { $du + $extra } }
    $avg = $(if ($all.Count) { [double]((@($all | ForEach-Object { & $sec $_ }) | Measure-Object -Average).Average) } else { $null })
    $by = @{}
    $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($ids.Count) {
        $sum = @{}; $cnt = @{}
        foreach ($r in @(Invoke-SbaDbQuery -Sql ($sql.Replace('{0}', ('AND rv.vm_id IN ({0})' -f ($ids -join ','))).Replace('{1}', '')))) {
            $id = [int]$r['vm_id']
            if (-not $cnt.ContainsKey($id)) { $cnt[$id] = 0; $sum[$id] = 0.0 }
            if ($cnt[$id] -ge $Last) { continue }
            $cnt[$id]++; $sum[$id] += (& $sec $r)
        }
        foreach ($id in @($cnt.Keys)) { $by[$id] = [pscustomobject]@{ Seconds = $sum[$id] / $cnt[$id]; Runs = $cnt[$id] } }
    }
    return [pscustomobject]@{ ByVm = $by; AverageSec = $avg }
}

function ConvertFrom-SbaVmLabList {
    <#
    .SYNOPSIS
        "14:3,45:7" (machine:lab, database ids) as a hashtable; anything
        else in it is ignored.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$Text)
    $m = @{}
    foreach ($part in ([string]$Text -split '[,;\s]+')) {
        if ($part -match '^(\d{1,9}):(\d{1,9})$' -and [int]$Matches[1] -gt 0 -and [int]$Matches[2] -gt 0) { $m[[int]$Matches[1]] = [int]$Matches[2] }
    }
    return $m
}

function Get-SbaPlacementPlan {
    <#
    .SYNOPSIS
        Assigns selected VMs to eligible labs, with a reason for every outcome.
    .DESCRIPTION
        $Vms: objects from Select-SbaRotationVms (VmId, Name, CpuCount,
        MemoryMib, ProvisionedBytes, BackupJobId, ...).

        A VM that fits nowhere is returned as Unplaced with an explanation and
        is NOT counted as verified, so it stays in the pool for the next night
        rather than being silently dropped from the sweep.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Vms,
        # Place only in these labs (database ids). -LabIds on a run used to
        # drop the other labs' machines AFTER placement, so a machine placed
        # elsewhere was skipped instead of being sent to the lab asked for.
        [int[]]$OnlyLabIds,
        # Machine id -> the lab shown when it was started ("Verify now"). Taken
        # whenever it can take the machine, whatever is less busy by now: what
        # somebody confirmed is what runs.
        [hashtable]$PreferLab = @{},
        [string]$CorrelationId
    )
    $changeRatePct = [int](Get-SbaSetting -Key 'placement.changeRatePct')
    $hostBudgetMib = [int](Get-SbaSetting -Key 'placement.hostMemoryBudgetMib')
    if ($changeRatePct -le 0) { $changeRatePct = 10 }

    # Lab selection has no knobs since 07/11/2026. The four settings it had
    # (scope cluster/vCenter/any, widen or skip, a port-group check, and
    # queue/load/priority) asked the operator to translate "test these in
    # DR" or "this host is down" into abstractions. What decides now is what
    # can actually work: a lab that is in service, whose host is up and has
    # the machine's port groups, in the machine's own vCenter unless the
    # operator chose another for it (the machine, its folder or its vCenter).
    # Among those, the shortest queue, then the least loaded host.
    # Where each vCenter's and each folder's machines are verified, when not
    # in their own.
    $testVcMap  = Get-SbaTestVCenterMap
    $testFolder = Get-SbaTestFolderMap
    $testTag    = Get-SbaTestTagMap
    $netDown    = @{}

    # How long one machine occupies its lab, and how long the run may take.
    # A lab verifies in series, so these two numbers decide how deep a queue
    # it can actually get through -- without them a quota of fifty would be
    # accepted, half of it would time out, and the same machines would be
    # re-drawn and time out again on the next run.
    #
    # The estimate is deliberately a setting rather than something inferred:
    # it covers lab start, boot, every enabled test and teardown, and varies
    # more with the customer's storage than with anything this tool can see.
    # Every machine's real duration is recorded on its run_vm row and shown
    # in History, so the default can be tuned against evidence.
    #
    # The 20-minute default is measured, not guessed. On this estate 26
    # recorded verifications averaged 14.1 minutes of task time (2.5 min to
    # 44.7), and an isolated single-machine session adds about 2.5 minutes of
    # lab start and teardown on top -- one measured at 7m32s for a machine
    # that never booted, another at 6m30s wall for 4m30s of tests. Twenty
    # leaves a margin without being so cautious that labs go under-filled.
    $minutesPerVm  = [int](Get-SbaSetting -Key 'placement.minutesPerMachine')
    if ($minutesPerVm -lt 1) { $minutesPerVm = 20 }
    # Each machine started beside it (a DC booting first) lengthens its turn.
    $minutesPerDep = [int](Get-SbaOrElse (Get-SbaSetting -Key 'placement.minutesPerDependency') 10)
    if ($minutesPerDep -lt 0) { $minutesPerDep = 0 }
    $windowMinutes = 0
    try { $windowMinutes = [int](Import-SbaConfig).run.maxDurationMinutes } catch {}
    if ($windowMinutes -le 0) { $windowMinutes = 240 }

    $labs    = @(Get-SbaLabs -EligibleOnly)
    if ($OnlyLabIds) { $labs = @($labs | Where-Object { $OnlyLabIds -contains [int]$_.Id }) }
    $allLabs = @(Get-SbaLabs)

    $warnings    = New-Object System.Collections.Generic.List[string]
    $assignments = New-Object System.Collections.Generic.List[object]
    $unplaced    = New-Object System.Collections.Generic.List[object]
    $labSummary  = New-Object System.Collections.Generic.List[object]

    if ($labs.Count -eq 0) {
        # Labs that are gone from VBR are history, not a reason: listed, a
        # test box's four removed labs drowned the one line that mattered.
        $present = @($allLabs | Where-Object { $_.IsPresent })
        foreach ($l in $(if ($present.Count) { $present } else { $allLabs })) {
            [void]$warnings.Add(('{0}: {1}' -f $l.Name, (($l.IneligibleReasons) -join '; ')))
        }
        $reason = if ($allLabs.Count -eq 0) {
            'No virtual labs were discovered in VBR. Create one in the Veeam console first.'
        } else {
            'No eligible virtual lab. ' + ($warnings -join ' | ')
        }
        foreach ($v in $Vms) { [void]$unplaced.Add([pscustomobject]@{ Vm = $v; Reason = $reason }) }
        Write-SbaLogWarn -Component 'Placement' -CorrelationId $CorrelationId `
            -Message 'Nothing can be placed: no eligible virtual lab' -Context @{ reason = $reason }
        return [pscustomobject]@{
            Assignments = @(); Unplaced = $unplaced.ToArray(); Labs = @(); Warnings = $warnings.ToArray()
        }
    }

    # Running state per lab. Every assigned machine's figures are kept, not
    # just the peak so far, so the rollup at the end can report the queue
    # honestly and a future model change has the raw numbers to work from.
    $state = [ordered]@{}
    # How many any lab could get through in the window, whatever the
    # operator's own per-lab ceiling says. Both are hard caps; the tighter
    # one wins.
    $fitsWindow = [int][Math]::Floor($windowMinutes / [double]$minutesPerVm)
    if ($fitsWindow -lt 1) { $fitsWindow = 1 }
    $editMinutes = [double](Get-SbaOrElse (Get-SbaSetting -Key 'placement.dynamicEditMinutes') 0)
    foreach ($l in $labs) {
        # A dynamic lab rewrites its network mapping before each machine, so
        # each one takes that much longer and fewer fit in the window.
        $labFits = $fitsWindow
        if ($l.DynamicNetworks -and $editMinutes -gt 0) {
            $labFits = [int][Math]::Max(1, [Math]::Floor($windowMinutes / ([double]$minutesPerVm + $editMinutes)))
        }
        $state[[string]$l.Id] = [ordered]@{
            Lab          = $l
            Vcpus        = (New-Object System.Collections.Generic.List[double])
            Memories     = (New-Object System.Collections.Generic.List[double])
            Caches       = (New-Object System.Collections.Generic.List[double])
            Count        = 0
            # Minutes of the window this lab's queue takes. Equal to Count x
            # the per-machine estimate unless a machine brings dependencies.
            Minutes      = 0.0
            # How long it will probably take, from the machines' own past: what
            # is shown. What fits in the window stays with the careful figure.
            EstMinutes   = 0.0
            PerVmMinutes = ([double]$minutesPerVm + $(if ($l.DynamicNetworks -and $editMinutes -gt 0) { $editMinutes } else { 0 }))
            BudgetVcpu   = [Math]::Max(1, $l.BudgetVcpu)
            BudgetMemory = [Math]::Max(512, $l.BudgetMemoryMib)
            CacheUsable  = [double]$l.CacheUsableBytes
            MaxPerRun    = $(if ($null -ne $l.MaxVmsPerRun) { [Math]::Max(1, [int]$l.MaxVmsPerRun) } else { [int]::MaxValue })
            FitsWindow   = $labFits
        }
        foreach ($w in $l.Warnings) { [void]$warnings.Add(('{0}: {1}' -f $l.Name, $w)) }
    }

    # Each machine's own choice of vCenter and its VM folder, for where it is
    # verified.
    $vmPlace = @{}
    $allLabsForText = @(Get-SbaLabs)
    $vmIds = @($Vms | ForEach-Object { [int]$_.VmId } | Where-Object { $_ -gt 0 })
    if ($vmIds.Count) {
        foreach ($r in @(Invoke-SbaDbQuery -Sql ('SELECT id, test_vcenter, vc_folder, vc_tags FROM vm WHERE id IN ({0});' -f ($vmIds -join ',')))) {
            $vmPlace[[int]$r['id']] = @{ TestVCenter = $r['test_vcenter']
                                         Folder = $(if ($r['vc_folder'] -is [DBNull]) { $null } else { [string]$r['vc_folder'] })
                                         Tags   = $(if ($r['vc_tags'] -is [DBNull]) { $null } else { [string]$r['vc_tags'] }) }
        }
    }

    $turns = [pscustomobject]@{ ByVm = @{}; AverageSec = $null }
    try { $turns = Get-SbaVmTurnTimes -VmId $vmIds } catch {
        Write-SbaLogWarn -Component 'Placement' -CorrelationId $CorrelationId -Message 'Past durations unreadable; the planning figure is shown' -Context @{ error = $_.Exception.Message }
    }

    # The machines each one is started with (Sba.Inventory, vm_dependency):
    # a domain controller beside the Exchange server that authenticates
    # against it. They share its application group and its turn in the lab,
    # so from here on a machine is placed as its whole group -- memory, vCPU
    # and cache summed, port groups united, time lengthened. They count
    # toward nothing else: not the quota, not the lab's per-run limit.
    $depEdges = @{}
    try { $depEdges = Get-SbaDependencyEdges } catch {
        Write-SbaLogWarn -Component 'Placement' -CorrelationId $CorrelationId -Message 'Dependency list unreadable; machines placed alone' -Context @{ error = $_.Exception.Message }
    }
    $depOf = @{}
    foreach ($v in $Vms) {
        if ($v.VmId -and $depEdges.ContainsKey([int]$v.VmId)) {
            $depOf[[int]$v.VmId] = Resolve-SbaVmDependencyChain -VmId ([int]$v.VmId) -Edges $depEdges
        }
    }
    $depMem = { param($vm) $s = [double]0; if ($vm.VmId -and $depOf.ContainsKey([int]$vm.VmId)) { foreach ($r in @($depOf[[int]$vm.VmId].Order)) { $s += [double](Get-SbaOrElse $r['memory_mib'] 0) } }; $s }

    # Largest memory first: placing big VMs while the labs are still empty
    # avoids a late big VM finding nowhere to go. A machine's group counts.
    $ordered = @($Vms | Sort-Object -Property @{ Expression = { [double]$_.MemoryMib + (& $depMem $_) }; Descending = $true },
                                              @{ Expression = { $_.SeedRank };  Descending = $false })

    # Whether lab attribution is available AT ALL. When no lab in the estate
    # resolves to a vCenter -- the vCenter API was unreachable when labs were
    # last refreshed, or the lab hosts are standalone -- then "this machine has
    # no lab in its own vCenter" is true of every machine and says nothing.
    # Warning per machine would put a line per row in every digest, for ever.
    # Said once instead, and the per-assignment note is left off.
    $anyLabAttributed = @($state.Keys | Where-Object { [string]$state[$_].Lab.VCenter }).Count -gt 0
    if (-not $anyLabAttributed) {
        [void]$warnings.Add('No virtual lab could be attributed to a vCenter, so machines were placed without ' +
                            'vCenter affinity. Check that every vCenter is configured and reachable on the ' +
                            'Connections page.')
    }

    foreach ($vm in $ordered) {
        # What the machine will actually hold in the lab: its memory at the
        # run's allocated-memory percentage, not its full configured size.
        $needMem = [double]$vm.MemoryMib
        try { if ($vm.VmId) { $needMem = [double](Get-SbaVmMemoryNeedMib -MemoryMib ([int64]$vm.MemoryMib) -VmId ([int]$vm.VmId)) } } catch {}
        $needCache = [double][Math]::Ceiling($vm.ProvisionedBytes * ($changeRatePct / 100.0))
        $needCpu = [double](Get-SbaOrElse $vm.CpuCount 0)

        # Its dependencies, booted first in the same group. One that cannot
        # be booted (gone, no restore point) or a loop means the machine
        # cannot be verified as asked tonight: NotVerified, back to the pool,
        # with the dependency named -- never booted alone instead, which is
        # exactly the misleading result the operator set this up to avoid.
        $deps = @()
        if ($vm.VmId -and $depOf.ContainsKey([int]$vm.VmId)) {
            $chain = $depOf[[int]$vm.VmId]
            $block = $null
            if (@($chain.Cycle).Count) { $block = ('its dependencies form a loop ({0})' -f (@($chain.Cycle) -join ' -> ')) }
            elseif ($chain.TooMany)    { $block = ('it needs {0} machines started with it, more than can share a lab' -f @($chain.Order).Count) }
            elseif (@($chain.Problems).Count) { $block = ('a machine it is started with cannot be booted: ' + ((@($chain.Problems) | ForEach-Object { $_.Text.TrimEnd('.') }) -join '; ')) }
            if ($block) {
                [void]$unplaced.Add([pscustomobject]@{
                    Vm     = $vm
                    Reason = ('{0} was not verified: {1}.' -f $vm.Name, $block)
                    Result = 'NotVerified'
                })
                continue
            }
            $deps = @(foreach ($r in @($chain.Order)) {
                [pscustomobject]@{
                    VmId             = [int]$r['id']
                    MoRef            = [string]$r['moref']
                    VCenter          = [string]$r['vcenter']
                    Name             = [string]$r['name']
                    CpuCount         = [int](Get-SbaOrElse $r['cpu_count'] 0)
                    MemoryMib        = [int64](Get-SbaOrElse $r['memory_mib'] 0)
                    ProvisionedBytes = [int64](Get-SbaOrElse $r['provisioned_bytes'] 0)
                    BackupJobId      = [string]$r['backup_job_id']
                    BackupJobName    = [string]$r['backup_job_name']
                    RepositoryName   = [string]$r['repository_name']
                    Role             = [string]$r['role']
                    IsDependency     = $true
                }
            })
            foreach ($d in $deps) {
                $dm = [double]$d.MemoryMib
                try { $dm = [double](Get-SbaVmMemoryNeedMib -MemoryMib ([int64]$d.MemoryMib) -VmId ([int]$d.VmId)) } catch {}
                $needMem   += $dm
                $needCpu   += [double]$d.CpuCount
                $needCache += [double][Math]::Ceiling($d.ProvisionedBytes * ($changeRatePct / 100.0))
            }
        }
        $depNames = @($deps | ForEach-Object { $_.Name })
        $best = $null
        $bestKey = $null
        $bestPeakLoad = 0.0
        $rejections = New-Object System.Collections.Generic.List[string]

        # --- vCenter affinity -------------------------------------------
        #
        # A lab is created on a HOST, and SureBackup boots from the backup
        # file rather than from the source VM, so a machine CAN be verified in
        # a lab belonging to another vCenter. What does not travel is the
        # network: the lab maps ITS OWN production port groups to isolated
        # ones, and a machine from elsewhere lands on a port group the mapping
        # does not cover. Heartbeat still passes, ping does not.
        #
        # So: if the machine's own vCenter has any lab at all, it must use one
        # of them. Falling back only when there is none is deliberate, and the
        # distinction that matters is "no lab exists" versus "no lab is free".
        # Crossing vCenters because tonight's lab is merely FULL would trade a
        # clean Skipped -- which returns the machine to the pool for tomorrow
        # -- for a probable ping failure, and a failed machine still counts as
        # verified for pool purposes, so it would not come round again this
        # cycle. Capacity must never trigger the fallback; absence may.
        $vmVc = ''
        try { if ($vm.PSObject.Properties['VCenter']) { $vmVc = [string]$vm.VCenter } } catch {}

        # The levels this machine may be placed at, nearest first: its own
        # vCenter, then anywhere. The first level that has a lab able to test
        # it is the one used -- a level whose labs are merely full does not
        # hand over to the next (see the comment above), so the machine is
        # Skipped and drawn again instead.
        $vp = $(if ($vm.VmId -and $vmPlace.ContainsKey([int]$vm.VmId)) { $vmPlace[[int]$vm.VmId] } else { $null })
        $tiers = New-Object System.Collections.Generic.List[object]
        # Verified in another vCenter's labs (chosen for the machine, its
        # folder or its vCenter): those labs only. A choice, not a fallback,
        # so it neither widens when they are absent nor falls back home.
        $tv = Resolve-SbaTestVCenter -VmVCenter $vmVc -Override $(if ($vp) { $vp.TestVCenter } else { $null }) -Map $testVcMap `
                -FolderPath $(if ($vp) { $vp.Folder } else { $null }) -FolderMap $testFolder `
                -Tags $(if ($vp) { $vp.Tags } else { $null }) -TagMap $testTag
        $chosenVc = [string]$tv.VCenter
        $chosenBy = $(switch ($tv.From) {
            'machine' { 'this machine is set to be verified' }
            'folder'  { 'the machines of its folder ' + $tv.Folder + ' are set to be verified' }
            'tag'     { 'the machines tagged ' + $tv.Tag + ' are set to be verified' }
            default   { 'the machines of ' + $vmVc + ' are set to be verified (Settings > Virtual labs)' } })
        $chosenText = $(if ($chosenVc) { Format-SbaTestTarget -Target $chosenVc -Labs $allLabsForText } else { '' })
        # The machine's datacenter: the first name of its VM folder path.
        $vmDc = ''
        if ($vp -and $vp.Folder) { try { $vmDc = [string](@(ConvertFrom-Json -InputObject $vp.Folder))[0] } catch {} }
        if ($chosenVc) {
            [void]$tiers.Add(@{ Name = 'chosen'; Ids = @($state.Keys | Where-Object { Test-SbaLabInTarget -Lab $state[$_].Lab -Target $chosenVc })
                                What = ('in {0}, where {1}' -f $chosenText, $chosenBy) })
        } else {
            # With no choice made, its own datacenter first (07/11/2026): one
            # vCenter often runs a production and a DR site as two
            # datacenters, and a machine must not drift to the other site
            # because a lab there was less busy.
            if ($vmVc -and $vmDc -and @($state.Keys | Where-Object { [string]$state[$_].Lab.VCenter -eq $vmVc -and [string]$state[$_].Lab.HostDatacenter }).Count) {
                [void]$tiers.Add(@{ Name = 'datacenter'; Ids = @($state.Keys | Where-Object { [string]$state[$_].Lab.VCenter -eq $vmVc -and ([string]$state[$_].Lab.HostDatacenter).ToLowerInvariant() -eq $vmDc.ToLowerInvariant() })
                                    What = 'in its datacenter ' + $vmDc })
            }
            if ($vmVc -and $anyLabAttributed) {
                [void]$tiers.Add(@{ Name = 'vcenter'; Ids = @($state.Keys | Where-Object { [string]$state[$_].Lab.VCenter -and [string]$state[$_].Lab.VCenter -eq $vmVc })
                                    What = 'in its vCenter ' + $vmVc })
            }
            [void]$tiers.Add(@{ Name = 'any'; Ids = @($state.Keys); What = 'in any vCenter' })
        }
        # Whether its own vCenter has any lab at all: crossing because none of
        # them has its port groups is said differently from crossing because
        # there is none.
        $homeHasLabs = @($tiers | Where-Object { $_.Name -eq 'vcenter' -and @($_.Ids).Count }).Count -gt 0
        $dcTier = @($tiers | Where-Object { $_.Name -eq 'datacenter' }).Count -gt 0

        # The machine's port groups, always (a setting until 07/11/2026). A
        # lab maps networks by port group name, so a host without one of them
        # cannot test the machine properly. Unknown (vCenter could not say, or
        # the lab's host was never read) never rules a lab out: the run's own
        # check still stands behind this.
        # A vCenter that did not answer once is not asked again in this plan:
        # each machine would otherwise wait out its own timeout.
        $vmNets = $null
        if ($vmVc -and $vm.MoRef -and -not $netDown.ContainsKey($vmVc)) {
            try { $vmNets = Get-SbaVcVmNetworkNames -VcHost $vmVc -MoRef ([string]$vm.MoRef) -CorrelationId $CorrelationId } catch {}
            if ($null -eq $vmNets) { $netDown[$vmVc] = $true }
        }
        # The lab has to map its dependencies' networks too: a DC on a port
        # group the lab does not cover boots, and the machine cannot reach it.
        if ($null -ne $vmNets -and $deps.Count) {
            $union = [System.Collections.Generic.List[string]]::new()
            foreach ($n in @($vmNets)) { if (-not $union.Contains([string]$n)) { [void]$union.Add([string]$n) } }
            foreach ($d in $deps) {
                if (-not $d.VCenter -or -not $d.MoRef -or $netDown.ContainsKey($d.VCenter)) { continue }
                $dn = $null
                try { $dn = Get-SbaVcVmNetworkNames -VcHost $d.VCenter -MoRef $d.MoRef -CorrelationId $CorrelationId } catch {}
                if ($null -eq $dn) { $netDown[$d.VCenter] = $true; continue }
                foreach ($n in @($dn)) { if (-not $union.Contains([string]$n)) { [void]$union.Add([string]$n) } }
            }
            $vmNets = $union.ToArray()
        }
        $candidates = @(); $tierUsed = $null; $leftOut = @()
        $absent = New-Object System.Collections.Generic.List[string]
        foreach ($t in $tiers) {
            $ids = New-Object System.Collections.Generic.List[string]
            $miss = New-Object System.Collections.Generic.List[string]
            foreach ($id in @($t.Ids)) {
                $l = $state[$id].Lab
                if ($vmNets -and @($vmNets).Count -and $null -ne $l.HostNetworks) {
                    $have = @($l.HostNetworks | ForEach-Object { ([string]$_).ToLowerInvariant() })
                    $lack = @($vmNets | Where-Object { $have -notcontains ([string]$_).ToLowerInvariant() })
                    if ($lack.Count) { [void]$miss.Add(('{0} lacks {1}' -f $l.Name, ($lack -join ', '))); continue }
                }
                [void]$ids.Add([string]$id)
            }
            if ($ids.Count) { $candidates = $ids.ToArray(); $tierUsed = [string]$t.Name; $leftOut = $miss.ToArray(); break }
            [void]$absent.Add(('No lab {0}{1}' -f $t.What, $(if ($miss.Count) { ' has its port groups (' + ($miss -join '; ') + ')' } else { '' })))
        }
        if (-not $candidates.Count) {
            [void]$unplaced.Add([pscustomobject]@{
                Vm     = $vm
                Reason = ('{0} can be placed nowhere: {1}.' -f $vm.Name, ($absent -join '. '))
            })
            continue
        }
        # Landed outside the level Lab selection asked for, in another vCenter
        # or an unattributed lab. Whether it is a KNOWN cross-vCenter
        # placement is decided once the lab is chosen, below -- a lab no
        # configured vCenter claims might have matching networks or might
        # not, and softening a genuine ping failure on a guess would blunt
        # the one signal this tool exists to report.
        $fallback = ($tierUsed -eq 'any' -and [bool]$vmVc)
        $shownLab = $(if ($PreferLab -and $vm.VmId -and $PreferLab.ContainsKey([int]$vm.VmId)) { [int]$PreferLab[[int]$vm.VmId] } else { 0 })

        foreach ($id in $candidates) {
            $st  = $state[$id]
            $lab = $st.Lab
            $queued = $st.Count + 1

            # Peaks, not totals: only one of these machines is powered on at
            # any moment, so what the lab must sustain is its largest. A
            # machine with dependencies counts as its whole group, which IS
            # powered on together.
            $newVcpu  = Get-SbaLabPeak -Values $st.Vcpus    -Extra $needCpu
            $newMem   = Get-SbaLabPeak -Values $st.Memories -Extra $needMem
            $newCache = Get-SbaLabPeak -Values $st.Caches   -Extra $needCache
            $thisMinutes = $st.PerVmMinutes + ($deps.Count * $minutesPerDep)
            $newMinutes  = $st.Minutes + $thisMinutes

            if ($queued -gt $st.MaxPerRun) {
                [void]$rejections.Add(('{0}: already holds {1}, its limit for one run' -f `
                    $lab.Name, (Format-SbaCount -N $st.Count -One 'machine')))
                continue
            }
            # Same rule as queued > floor(window / per-machine) when nothing
            # has dependencies; a lab always takes its first machine.
            if ($queued -gt 1 -and $newMinutes -gt $windowMinutes) {
                [void]$rejections.Add(('{0}: verifies one machine at a time, so {1} would need about {2} minutes of the {3}-minute run window' -f `
                    $lab.Name, (Format-SbaCount -N $queued -One 'machine'), [int]$newMinutes, $windowMinutes))
                continue
            }
            if ($newVcpu -gt $st.BudgetVcpu) {
                [void]$rejections.Add(('{0}: its largest machine would need {1} vCPU of {2} allowed' -f `
                    $lab.Name, [int]$newVcpu, $st.BudgetVcpu))
                continue
            }
            if ($newMem -gt $st.BudgetMemory) {
                [void]$rejections.Add(('{0}: its largest machine would need {1} MiB of {2} allowed' -f `
                    $lab.Name, [int]$newMem, $st.BudgetMemory))
                continue
            }
            if ($st.CacheUsable -gt 0 -and $newCache -gt $st.CacheUsable) {
                [void]$rejections.Add(('{0}: cache datastore {1} has {2} GB usable, its largest machine needs {3} GB' -f `
                    $lab.Name, $lab.CacheDatastore, [Math]::Round($st.CacheUsable / 1GB, 1), [Math]::Round($newCache / 1GB, 1)))
                continue
            }
            if ($hostBudgetMib -gt 0 -and $lab.EsxiHost) {
                # Labs are serial within themselves but parallel with each
                # other, so two labs on one physical host draw one machine's
                # worth of memory EACH at the same time.
                $hostTotal = [double]0
                foreach ($otherId in @($state.Keys)) {
                    $other = $state[$otherId]
                    if ($other.Lab.EsxiHost -ne $lab.EsxiHost) { continue }
                    $extra = $null
                    if ($otherId -eq $id) { $extra = $needMem }
                    $hostTotal += (Get-SbaLabPeak -Values $other.Memories -Extra $extra)
                }
                if ($hostTotal -gt $hostBudgetMib) {
                    [void]$rejections.Add(('{0}: host {1} would need {2} MiB at once of {3} allowed' -f `
                        $lab.Name, $lab.EsxiHost, [int]$hostTotal, $hostBudgetMib))
                    continue
                }
            }

            # Shortest queue wins. Labs run in parallel and each spends about
            # the same time per machine, so an even split is what finishes
            # earliest -- and unlike resource load, queue length always grows,
            # so it keeps telling labs apart all the way up.
            $loadVcpu  = $newVcpu / [double]$st.BudgetVcpu
            $loadMem   = $newMem  / [double]$st.BudgetMemory
            $loadCache = 0.0
            if ($st.CacheUsable -gt 0) { $loadCache = $newCache / $st.CacheUsable }
            $peakLoad = [Math]::Max($loadVcpu, [Math]::Max($loadMem, $loadCache))

            # Shortest queue first; between equal queues the least loaded
            # host at the last refresh (unknown load last), then the lab the
            # machine would fill least.
            $hl = @(@($lab.HostMemPct, $lab.HostCpuPct) | Where-Object { $null -ne $_ })
            $hostLoad = $(if ($hl.Count) { [double](($hl | Measure-Object -Maximum).Maximum) } else { 1000.0 })
            $key = @($(if ($shownLab -and [int]$lab.Id -eq $shownLab) { 0.0 } else { 1.0 }), [double]$queued, $hostLoad, [double]$peakLoad)
            $better = ($null -eq $bestKey)
            if (-not $better) {
                for ($k = 0; $k -lt $key.Count; $k++) {
                    if ($key[$k] -lt $bestKey[$k]) { $better = $true; break }
                    if ($key[$k] -gt $bestKey[$k]) { break }
                }
            }
            if ($better) {
                $bestKey = $key
                $best = $id
                $bestPeakLoad = $peakLoad
            }
        }

        if ($null -eq $best) {
            [void]$unplaced.Add([pscustomobject]@{
                Vm     = $vm
                Reason = ('No lab can take {0}{5} ({1} vCPU, {2} MiB, {3} GB cache needed). {4}' -f `
                            $vm.Name, [int]$needCpu, [int64]$needMem, [Math]::Round($needCache / 1GB, 1), ($rejections -join '; '),
                            $(if ($deps.Count) { ' with ' + ($depNames -join ', ') } else { '' }))
            })
            continue
        }

        $st  = $state[$best]
        $lab = $st.Lab
        [void]$st.Vcpus.Add([double]$needCpu)
        [void]$st.Memories.Add([double]$needMem)
        [void]$st.Caches.Add([double]$needCache)
        $st.Count += 1
        $st.Minutes += ($st.PerVmMinutes + ($deps.Count * $minutesPerDep))
        $estFrom = 'setting'; $estMin = $st.PerVmMinutes + ($deps.Count * $minutesPerDep)
        if ($vm.VmId -and $turns.ByVm.ContainsKey([int]$vm.VmId)) { $estFrom = 'history'; $estMin = $turns.ByVm[[int]$vm.VmId].Seconds / 60.0 }
        elseif ($null -ne $turns.AverageSec) { $estFrom = 'average'; $estMin = $turns.AverageSec / 60.0 + ($deps.Count * $minutesPerDep) }
        $st.EstMinutes += $estMin

        $pV = Get-SbaLabPeak -Values $st.Vcpus
        $pM = Get-SbaLabPeak -Values $st.Memories
        $pC = Get-SbaLabPeak -Values $st.Caches

        $why = $(if ($candidates.Count -le 1) { 'the only lab that can test it' }
                 elseif ($null -ne $lab.HostMemPct) { 'shortest queue of the {0} labs that can test it, host at {1}% memory and {2}% CPU at the last refresh' -f $candidates.Count, [int]$lab.HostMemPct, [int](Get-SbaOrElse $lab.HostCpuPct 0) }
                 else { 'shortest queue of the {0} labs that can test it' -f $candidates.Count })
        if ($shownLab) {
            if ([int]$lab.Id -eq $shownLab) { $why = 'the lab shown when it was started' }
            else {
                $sl = @($allLabsForText | Where-Object { [int]$_.Id -eq $shownLab }) | Select-Object -First 1
                $why += ('; {0}, shown when it was started, cannot take it now' -f $(if ($sl) { $sl.Name } else { 'the lab' }))
            }
        }
        # Labs passed over for want of a port group, so "the only lab" says why.
        if ($leftOut.Count) { $why += ' (' + ($leftOut -join '; ') + ')' }
        # Its own datacenter had no lab able to test it, so the rest of its vCenter.
        if ($tierUsed -eq 'vcenter' -and $dcTier) { $why += '; no lab in its own datacenter ' + $vmDc + ' can test it' }
        $reason = ('{0} - ' + $why.Replace('{', '{{').Replace('}', '}}') + '. {1} queued here, verified one at a time, about {2} min. Largest needs {3}/{4} vCPU, {5}/{6} MiB, {7}/{8} GB cache') -f `
                    $lab.Name, (Format-SbaCount -N $st.Count -One 'machine'), [int][Math]::Max(1, [Math]::Ceiling($st.EstMinutes)),
                    [int]$pV, $st.BudgetVcpu, [int]$pM, $st.BudgetMemory,
                    [Math]::Round($pC / 1GB, 1), [Math]::Round($st.CacheUsable / 1GB, 1)

        # Known to be another vCenter, as opposed to merely unattributed. Only
        # this grades a lone ping failure down to Warning later.
        $labVc        = [string]$lab.VCenter
        $crossVCenter = [bool]($vmVc -and $labVc -and $labVc -ne $vmVc)

        if ($deps.Count) {
            $reason += ('. Started with {0}, booted first in this order; the group needs {1} vCPU and {2} MiB together' -f `
                            ($depNames -join ', '), [int]$needCpu, [int64]$needMem)
            # A dependency from another vCenter lands on a port group the
            # lab's mapping may not cover: it boots, and nothing reaches it.
            $farDeps = @($deps | Where-Object { $_.VCenter -and $labVc -and $_.VCenter -ne $labVc } | ForEach-Object { $_.Name })
            if ($farDeps.Count) {
                $reason += ('. {0} {1} in another vCenter than the lab; if its port group has no same-named one in {2}, the machine cannot reach it' -f `
                                ($farDeps -join ', '), $(if ($farDeps.Count -eq 1) { 'is' } else { 'are' }), $labVc)
                [void]$warnings.Add(('{0}: started with {1} from another vCenter than lab {2}' -f $vm.Name, ($farDeps -join ', '), $lab.Name))
            }
        }

        # Said BEFORE the run rather than explained after it. An operator who
        # reads this on the plan page is not surprised by the ping result.
        if ($crossVCenter -and $tierUsed -eq 'chosen') {
            $reason = ('{0}. Verified in vCenter {1} by choice ({2}), while the machine is in {3}. The lab maps its networks by port group name; ' +
                       'if {1} has no port group of the same name, the ping test fails while the heartbeat passes.') -f `
                       $reason, $labVc, $(switch ($tv.From) { 'machine' { 'this machine''s own setting' } 'folder' { 'the setting of its folder ' + $tv.Folder } 'tag' { 'the setting of its tag ' + $tv.Tag } default { 'Settings > Virtual labs' } }), $vmVc
        } elseif ($tierUsed -eq 'chosen') {
            $reason = ('{0}. Verified in {1} by choice ({2}).' -f $reason, $chosenText,
                       $(switch ($tv.From) { 'machine' { 'this machine''s own setting' } 'folder' { 'the setting of its folder ' + $tv.Folder } 'tag' { 'the setting of its tag ' + $tv.Tag } default { 'Settings > Virtual labs' } }))
        } elseif ($crossVCenter -and $fallback -and -not $homeHasLabs) {
            $reason = ('{0}. No virtual lab is configured on any host in this machine''s own vCenter {1}, ' +
                       'so a lab in {2} was used. The isolated network mapping there may not cover this ' +
                       'machine''s original port group, in which case the ping test fails while the ' +
                       'heartbeat still passes -- that is a networking artifact, not a bad backup.') -f `
                       $reason, $vmVc, $labVc
            [void]$warnings.Add(('{0}: verified in {1} because vCenter {2} has no virtual lab' -f `
                $vm.Name, $lab.Name, $vmVc))
        } elseif ($crossVCenter) {
            # Its own vCenter has labs, but none whose host has the machine's
            # port groups; this one has them.
            $reason = ('{0}. No lab in this machine''s own vCenter {2} has its port groups, and this one in {1} has. ' +
                       'The lab maps its networks by port group name, so the ping test fails if the same-named port group ' +
                       'leads somewhere else there.') -f $reason, $labVc, $vmVc
            [void]$warnings.Add(('{0}: verified in {1}, in vCenter {2}, the only one with its port groups' -f $vm.Name, $lab.Name, $labVc))
        } elseif ($fallback -and $anyLabAttributed) {
            # Some labs ARE attributed and this one is not, so the machine
            # genuinely landed somewhere unidentified rather than the tool
            # simply having no attribution to work with. Say so, and leave the
            # verdict alone -- unknown is not the same as known-different.
            $reason = ('{0}. This machine''s own vCenter {1} has no virtual lab, and no configured vCenter ' +
                       'claims {2}''s host {3}, so whether the isolated network covers this machine cannot ' +
                       'be determined in advance.') -f $reason, $vmVc, $lab.Name, (Get-SbaOrElse $lab.EsxiHost 'unknown')
            [void]$warnings.Add(('{0}: verified in {1}, whose host belongs to no configured vCenter' -f `
                $vm.Name, $lab.Name))
        }

        [void]$assignments.Add([pscustomobject]@{
            VmId             = $vm.VmId
            MoRef            = $vm.MoRef
            VCenter          = $vmVc
            LabVCenter       = [string]$lab.VCenter
            CrossVCenter     = [bool]$crossVCenter
            ChosenVCenter    = [bool]($tierUsed -eq 'chosen')
            Name             = $vm.Name
            CpuCount         = $vm.CpuCount
            MemoryMib        = $vm.MemoryMib
            ProvisionedBytes = $vm.ProvisionedBytes
            CacheNeedBytes   = [int64]$needCache
            BackupJobId      = $vm.BackupJobId
            BackupJobName    = $vm.BackupJobName
            RepositoryName   = $(if ($vm.PSObject.Properties['RepositoryName']) { $vm.RepositoryName } else { $null })
            Role             = $vm.Role
            SeedRank         = $vm.SeedRank
            LabId            = $lab.Id
            LabName          = $lab.Name
            VbrLabId         = $lab.VbrLabId
            PlacementReason  = $reason
            NormalisedLoad   = [Math]::Round($bestPeakLoad, 3)
            # Started before it in the same group, deepest first. Never
            # verified: no run_vm row, no quota, no pool.
            Deps             = @($deps)
            GroupMemoryMib   = [int64]$needMem
            # Its turn in the lab, and where the figure is from: its own past
            # ('history'), every machine's ('average') or the planning value.
            EstimatedMinutes = [Math]::Round($estMin, 1)
            EstimatedFrom    = $estFrom
        })
    }

    # Per-lab rollup for the UI load bars.
    foreach ($id in @($state.Keys)) {
        $st = $state[$id]
        $pV = Get-SbaLabPeak -Values $st.Vcpus
        $pM = Get-SbaLabPeak -Values $st.Memories
        $pC = Get-SbaLabPeak -Values $st.Caches
        [void]$labSummary.Add([pscustomobject]@{
            LabId            = $st.Lab.Id
            LabName          = $st.Lab.Name
            VbrLabId         = $st.Lab.VbrLabId
            CacheDatastore   = $st.Lab.CacheDatastore
            EsxiHost         = $st.Lab.EsxiHost
            VmCount          = $st.Count
            MaxVmsPerRun     = $(if ($st.MaxPerRun -lt [int]::MaxValue) { $st.MaxPerRun } else { $null })
            EstimatedMinutes = [int][Math]::Ceiling($st.EstMinutes)
            # Peak = the largest single machine, because only one is powered
            # on at a time. The bars in the UI answer "will this lab's biggest
            # machine fit", not "will they all fit together".
            PeakVcpu         = [int]$pV
            BudgetVcpu       = $st.BudgetVcpu
            PeakMemoryMib    = [int]$pM
            BudgetMemoryMib  = $st.BudgetMemory
            PeakCacheBytes   = [int64]$pC
            CacheUsableBytes = [int64]$st.CacheUsable
            VcpuPct          = [Math]::Round(($pV / [double]$st.BudgetVcpu)   * 100, 1)
            MemoryPct        = [Math]::Round(($pM / [double]$st.BudgetMemory) * 100, 1)
            CachePct         = $(if ($st.CacheUsable -gt 0) { [Math]::Round(($pC / $st.CacheUsable) * 100, 1) } else { 0 })
        })
    }

    Write-SbaLogInfo -Component 'Placement' -CorrelationId $CorrelationId -Message 'Placement computed' `
        -Context @{
            placed        = $assignments.Count
            unplaced      = $unplaced.Count
            labs          = (($labSummary.ToArray() | ForEach-Object { '{0}={1}' -f $_.LabName, $_.VmCount }) -join ',')
            changeRatePct = $changeRatePct
        }

    return [pscustomobject]@{
        Assignments = $assignments.ToArray()
        Unplaced    = $unplaced.ToArray()
        Labs        = $labSummary.ToArray()
        Warnings    = $warnings.ToArray()
    }
}

function Get-SbaVerifyPreview {
    <#
    .SYNOPSIS
        What "Verify now" would do with these machines, before it does it.
    .DESCRIPTION
        The same two steps the runner takes for an on-demand run --
        Select-SbaVmsByRequest, then Get-SbaPlacementPlan -- so the dialog
        shows the placement the run will actually use, not an estimate made
        in the browser. Nothing is written and no Veeam object is touched.

        Machines that cannot be verified come back in Unplaced with the reason,
        whether selection refused them (no restore point, not found) or
        placement did (no lab large enough).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int[]]$VmId,
        [string]$CorrelationId
    )
    $sel = Select-SbaVmsByRequest -VmId $VmId -CorrelationId $CorrelationId
    $pl  = Get-SbaPlacementPlan -Vms $sel.Selected -CorrelationId $CorrelationId

    # The restore point each machine will boot from, which is the one fact
    # an operator most wants confirmed before pressing the button.
    $rp = @{}
    foreach ($r in @(Invoke-SbaDbQuery -Sql ('SELECT id, latest_rp_utc, restore_points FROM vm WHERE id IN ({0});' -f
                                              ((@($VmId) | ForEach-Object { [int]$_ }) -join ',')))) {
        $rp[[int]$r['id']] = $r
    }
    $assign = @(foreach ($a in @($pl.Assignments)) {
        $row = $rp[[int]$a.VmId]
        [pscustomobject]@{
            VmId          = $a.VmId
            Name          = $a.Name
            VCenter       = $a.VCenter
            LabId         = $a.LabId
            LabName       = $a.LabName
            CrossVCenter  = $a.CrossVCenter
            Reason        = $a.PlacementReason
            Role          = $a.Role
            BackupJobName = $a.BackupJobName
            CpuCount      = $a.CpuCount
            MemoryMib     = $a.MemoryMib
            RestorePointUtc = $(if ($row) { $row['latest_rp_utc'] } else { $null })
            RestorePoints   = $(if ($row) { $row['restore_points'] } else { $null })
            # Booted first in the same group, in this order (1.7.0).
            Dependencies    = @(@($a.Deps) | Where-Object { $_ } | ForEach-Object { [string]$_.Name })
            GroupMemoryMib  = $a.GroupMemoryMib
            EstimatedMinutes = $a.EstimatedMinutes
            EstimatedFrom    = $a.EstimatedFrom
        }
    })
    $unplaced = @(
        @($pl.Unplaced) | ForEach-Object { [pscustomobject]@{ VmId = $_.Vm.VmId; Name = [string]$_.Vm.Name; Reason = [string]$_.Reason } }
        @($sel.Rejected) | ForEach-Object { [pscustomobject]@{ VmId = $_.VmId; Name = [string]$_.Name; Reason = [string]$_.Reason } }
    )
    return [pscustomobject]@{
        Assignments = $assign
        Unplaced    = $unplaced
        Labs        = @(@($pl.Labs) | Where-Object { $_.VmCount -gt 0 })
        Warnings    = @($pl.Warnings)
    }
}

function Get-SbaTonightPlan {
    <#
    .SYNOPSIS
        A dry preview of the next run: selection + placement, no side effects.
    .DESCRIPTION
        Backs the dashboard's next-run panel only. The runner's -WhatIf path
        does NOT come through here: it calls Select-SbaRotationVms and
        Get-SbaPlacementPlan itself, after a full inventory refresh, so its
        plan reflects the estate as it is rather than as it was last cached.

        Nothing here is written and no Veeam object is touched, which is what
        makes it safe to call from the UI on every page load.

        The seed is fixed by default rather than random: a preview that
        reshuffled on every page refresh would look broken. The real run draws
        its own random seed and stores it on the run record.
    #>
    [CmdletBinding()]
    param(
        [int]$Quota,
        [int]$Seed = 12345,
        [string]$CorrelationId
    )
    $selection = Select-SbaRotationVms -Quota $Quota -Seed $Seed -CorrelationId $CorrelationId
    $placement = Get-SbaPlacementPlan -Vms $selection.Selected -CorrelationId $CorrelationId
    $advice    = Get-SbaQuotaRecommendation -ProposedQuota $selection.Quota

    return [pscustomobject]@{
        Cycle       = $selection.CycleLabel
        Round       = $selection.Round
        Quota       = $selection.Quota
        Seed        = $selection.Seed
        PoolBefore  = $selection.PoolBefore
        PoolAfter   = $selection.PoolAfter
        Assignments = $placement.Assignments
        Unplaced    = $placement.Unplaced
        Labs        = $placement.Labs
        Warnings    = $placement.Warnings
        Advice      = $advice
    }
}

# region Dynamic labs ------------------------------------------------------------
#
# A lab holds at most 9 isolated networks (a VM has 10 vNICs and the proxy
# appliance keeps one for production; Veeam KB4353). A customer with 50 VLANs
# would need six labs. A DYNAMIC lab instead has its mapping rewritten before
# each machine, to exactly that machine's networks. Measured on VBR-01
# 01/10/2026: an edit takes 98-129 s, is applied to vSphere, and a machine on
# the re-mapped production network verifies with its NIC on the new isolated
# network. A machine whose network is NOT mapped boots with its NIC
# disconnected and a heartbeat-only test still passes -- so the mapping has to
# be right, and it is checked rather than assumed.

function ConvertTo-SbaIPv4Int {
    param([string]$Ip)
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    return ([uint32]$b[0] -shl 24) -bor ([uint32]$b[1] -shl 16) -bor ([uint32]$b[2] -shl 8) -bor [uint32]$b[3]
}

function ConvertFrom-SbaIPv4Int {
    param([uint32]$N)
    return ('{0}.{1}.{2}.{3}' -f (($N -shr 24) -band 255), (($N -shr 16) -band 255), (($N -shr 8) -band 255), ($N -band 255))
}

function ConvertTo-SbaMaskInt {
    # [uint64]0xFFFFFFFF would be -1 here: PowerShell reads the hex literal as
    # an Int32. The decimal form is what it says it is.
    param([int]$Prefix)
    return [uint32](([uint64]4294967295 -shl (32 - $Prefix)) -band [uint64]4294967295)
}

function Get-SbaPrivateRange {
    # The RFC 1918 range an address is in, as Start/End integers, or $null.
    param([string]$Ip)
    $n = [uint64](ConvertTo-SbaIPv4Int -Ip $Ip)
    foreach ($r in @(@('10.0.0.0', 8), @('172.16.0.0', 12), @('192.168.0.0', 16))) {
        $s0 = [uint64](ConvertTo-SbaIPv4Int -Ip $r[0]); $e0 = $s0 + [uint64][Math]::Pow(2, 32 - $r[1]) - 1
        if ($n -ge $s0 -and $n -le $e0) { return [pscustomobject]@{ Start = $s0; End = $e0 } }
    }
    return $null
}

$script:SbaResolvedHosts = @{}   # host name -> IPv4 addresses, once a process

function Get-SbaMasqueradeAvoid {
    <#
    .SYNOPSIS
        Address ranges a dynamic lab's masquerade networks must not land on:
        what this server and the estate are known to use.
    .DESCRIPTION
        While a lab runs, Veeam routes its masquerade networks from the
        backup server to the lab's proxy appliance. A masquerade block that a
        real network also uses cuts this server off from that network for as
        long as the lab is up -- a vCenter, a host or a repository there
        becomes unreachable mid-run. So the blocks keep clear of:
          - this server's own subnets and every route in its table but the
            default route. A lab's mapping is edited while the lab is
            stopped, so no route of Veeam's for it is there to mistake; one
            left by a crash costs one rewrite onto a free block;
          - the configured vCenters and the labs' ESXi hosts, resolved;
          - the other labs' masquerade networks, so two labs never claim the
            same one at the same time.
        Networks reached only through the default gateway are not visible
        here; lab.dynamicMasqueradeBase is for those. Never fatal: a source
        that cannot be read is left out. Returns Start, End (exclusive), What.
    #>
    [CmdletBinding()]
    param([int]$ExceptLabId = 0)
    $out = New-Object System.Collections.Generic.List[object]
    $add = {
        param([string]$Ip, [int]$Prefix, [string]$What)
        try {
            if ($Prefix -lt 1 -or $Prefix -gt 32) { return }
            $mk = [uint64](ConvertTo-SbaMaskInt -Prefix $Prefix)
            $st = [uint64](ConvertTo-SbaIPv4Int -Ip $Ip) -band $mk
            [void]$out.Add([pscustomobject]@{ Start = $st; End = $st + [uint64][Math]::Pow(2, 32 - $Prefix); What = $What })
        } catch {}
    }
    $skip = { param([string]$Ip) $Ip -match '^(0\.|127\.|169\.254\.|22[4-9]\.|2[3-5]\d\.)' }

    # The other labs' masquerade networks (labs still in VBR): taken.
    try {
        foreach ($r in @(Invoke-SbaDbQuery -Sql "SELECT id, name, networks_json FROM lab WHERE is_present = 1 AND networks_json IS NOT NULL AND networks_json <> '';")) {
            $nets = @(); try { $nets = @(ConvertFrom-Json -InputObject ([string]$r['networks_json'])) } catch {}
            foreach ($n in $nets) {
                if (-not $n -or -not [string]$n.Masquerade -or -not [string]$n.Mask) { continue }
                $pl = ConvertTo-SbaPrefixLength -Mask ([string]$n.Mask)
                if ([int]$r['id'] -ne $ExceptLabId) { & $add ([string]$n.Masquerade) $pl ('the masquerade network of lab {0}' -f $r['name']) }
            }
        }
    } catch {}

    # This server: its subnets and its routes.
    try {
        foreach ($a in @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop)) {
            if (& $skip ([string]$a.IPAddress)) { continue }
            & $add ([string]$a.IPAddress) ([int]$a.PrefixLength) ('a network of this server ({0}/{1})' -f $a.IPAddress, $a.PrefixLength)
        }
    } catch {}
    try {
        foreach ($rt in @(Get-NetRoute -AddressFamily IPv4 -ErrorAction Stop)) {
            $d = [string]$rt.DestinationPrefix
            if ($d -notmatch '^(\d+\.\d+\.\d+\.\d+)/(\d+)$') { continue }
            $ip = $Matches[1]; $pl = [int]$Matches[2]
            if ($pl -eq 0 -or (& $skip $ip) -or $ip -eq '255.255.255.255') { continue }
            & $add $ip $pl ('a route on this server ({0})' -f $d)
        }
    } catch {}

    # The vCenters and the labs' hosts, by address. Resolved once a process.
    $names = New-Object System.Collections.Generic.List[string]
    try { foreach ($v in @(Get-SbaConfiguredVCenters)) { if ($v.Host) { [void]$names.Add([string]$v.Host) } } } catch {}
    try { foreach ($r in @(Invoke-SbaDbQuery -Sql "SELECT DISTINCT esxi_host FROM lab WHERE esxi_host IS NOT NULL AND esxi_host <> '' AND is_present = 1;")) { [void]$names.Add([string]$r['esxi_host']) } } catch {}
    foreach ($nm in @($names | Select-Object -Unique)) {
        $ips = $null
        if ($script:SbaResolvedHosts.ContainsKey($nm)) { $ips = $script:SbaResolvedHosts[$nm] }
        else {
            $ips = @()
            $lit = $null
            if ([System.Net.IPAddress]::TryParse($nm, [ref]$lit)) { $ips = @([string]$lit) }
            else {
                try {
                    $t = [System.Net.Dns]::GetHostAddressesAsync($nm)
                    if ($t.Wait(3000)) { $ips = @($t.Result | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { [string]$_ }) }
                } catch {}
            }
            $script:SbaResolvedHosts[$nm] = $ips
        }
        foreach ($ip in @($ips)) { & $add $ip 32 ('{0} ({1})' -f $nm, $ip) }
    }
    return $out.ToArray()
}

function ConvertTo-SbaPrefixLength {
    param([string]$Mask)
    $n = ConvertTo-SbaIPv4Int -Ip $Mask; $c = 0
    for ($i = 31; $i -ge 0; $i--) { if (($n -shr $i) -band 1) { $c++ } else { break } }
    return $c
}

function Get-SbaDynamicLabMapping {
    <#
    .SYNOPSIS
        The network mapping a dynamic lab needs for one machine, or the reason
        it cannot be built.
    .DESCRIPTION
        Pure: no Veeam, no vCenter. $VmNetworks is Get-SbaVcVmNetworks'
        output; $CurrentNetworks the lab's mapping as last read.

        Per network, the gateway comes from VMware Tools: the card's address
        and prefix, with the guest's default gateway when that lies in the
        subnet. A card that does not carry the default route takes the lab's
        current gateway for that port group when it fits, else the subnet's
        first free address -- the proxy's own address there, which the machine
        routes nothing through. When Tools reports no address for a network,
        only the lab's current mapping of that port group (left by an earlier
        machine on it) is used. Otherwise the machine is not verified: a
        gateway is never guessed (decided 01/10/2026). In production that is a
        machine that is powered off or whose Tools is not running.

        Masquerade networks are carved from lab.dynamicMasqueradeBase upward,
        one block per network, each the size of that network and aligned to
        it, never overlapping the machine's own subnets, and never leaving
        the private (RFC 1918) range the base is in. Both rules are Veeam's:
        a masquerade that does not match its mask is refused, and so is one
        outside 10/8, 172.16/12 and 192.168/16 -- 100.64.0.0 was refused on
        VBR-01 01/10/2026 with "The specified masquerade network address is
        private IP address", the message inverted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$VmNetworks,
        [Parameter(Mandatory)][string]$LabName,
        [object[]]$CurrentNetworks = @(),
        [string]$MasqueradeBase,
        # Ranges in use elsewhere (Get-SbaMasqueradeAvoid): Start, End
        # (exclusive), What. A block that overlaps one moves past it.
        [object[]]$Avoid = @()
    )
    if (-not $MasqueradeBase) { $MasqueradeBase = [string](Get-SbaOrElse (Get-SbaSetting -Key 'lab.dynamicMasqueradeBase') '172.24.0.0') }
    $nets = @($VmNetworks.Networks)
    # Code 'NoAddress': Tools reported no address for a network the lab does
    # not map either -- the one reason a machine that is off can boot anyway.
    $fail = { param($why, $code) [pscustomobject]@{ Networks = @(); Reason = $why; Code = [string]$code } }
    if ($nets.Count -gt 9) {
        return (& $fail ('it is attached to {0} networks and a virtual lab can map at most 9' -f $nets.Count))
    }

    $range = Get-SbaPrivateRange -Ip $MasqueradeBase
    if (-not $range) { return (& $fail ('the masquerade base {0} is not a private (RFC 1918) address, and Veeam accepts only those' -f $MasqueradeBase)) }
    $baseInt = [uint64](ConvertTo-SbaIPv4Int -Ip $MasqueradeBase)
    $limit   = [uint64]$range.End + 1
    $planned = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $nets.Count; $i++) {
        $n = $nets[$i]
        $gw = ''; $prefix = 0; $source = ''
        if ($n.Ip -and $n.Prefix -ge 8 -and $n.Prefix -le 30) {
            $prefix = [int]$n.Prefix
            $maskInt = (ConvertTo-SbaMaskInt -Prefix $prefix)
            $ipInt   = ConvertTo-SbaIPv4Int -Ip $n.Ip
            $netInt  = $ipInt -band $maskInt
            # A sandbox merges several machines' networks, each with its own
            # guest's default gateway; a single machine has one for all.
            $dg = $(if ($n.PSObject.Properties['DefaultGateway'] -and $n.DefaultGateway) { [string]$n.DefaultGateway } else { [string]$VmNetworks.Gateway })
            $inNet = { param($a) $a -and (((ConvertTo-SbaIPv4Int -Ip $a) -band $maskInt) -eq $netInt) }
            $cur = @($CurrentNetworks | Where-Object { [string]$_.Production -and ([string]$_.Production).ToLowerInvariant() -eq ([string]$n.Network).ToLowerInvariant() }) | Select-Object -First 1
            if (& $inNet $dg) { $gw = $dg; $source = 'guest' }
            elseif ($cur -and (& $inNet ([string]$cur.Gateway))) { $gw = [string]$cur.Gateway; $source = 'lab' }
            else {
                # A NIC that does not carry the default route. The isolated
                # network's gateway is then only the proxy's own address on
                # it, so any address in the subnet the machine is not using
                # serves -- the machine routes nothing through it.
                $first = $netInt + 1
                if ($first -eq $ipInt) { $first = $netInt + 2 }
                $gw = ConvertFrom-SbaIPv4Int -N $first; $source = 'subnet'
            }
        } else {
            $cur = @($CurrentNetworks | Where-Object { [string]$_.Production -and ([string]$_.Production).ToLowerInvariant() -eq ([string]$n.Network).ToLowerInvariant() -and [string]$_.Gateway -and [string]$_.Mask }) | Select-Object -First 1
            if ($cur) { $gw = [string]$cur.Gateway; $prefix = ConvertTo-SbaPrefixLength -Mask ([string]$cur.Mask); $source = 'lab' }
            else {
                return (& $fail ("its IP address on network '{0}' could not be read from VMware Tools, so the lab cannot be set up for that network. The production machine may be powered off, or VMware Tools may not be running in it" -f $n.Network) 'NoAddress')
            }
            if ($prefix -lt 8 -or $prefix -gt 30) { return (& $fail ("the gateway known for network '{0}' has an unusable prefix /{1}" -f $n.Network, $prefix)) }
        }

        $pm = ConvertTo-SbaMaskInt -Prefix $prefix
        [void]$planned.Add([pscustomobject]@{
            Network = [string]$n.Network; Gateway = $gw; Prefix = $prefix; Source = $source
            ProdVlan = $(if ($n.PSObject.Properties['Vlan']) { $n.Vlan } else { $null })
            NetStart = [uint64]((ConvertTo-SbaIPv4Int -Ip $gw) -band $pm); Size = [uint64][Math]::Pow(2, 32 - $prefix)
        })
    }

    # Masquerade blocks, once every production subnet is known, so none of
    # them is reused. Production subnets and blocks already taken are "used".
    $used = New-Object System.Collections.Generic.List[object]
    foreach ($p in $planned) { [void]$used.Add(@($p.NetStart, ($p.NetStart + $p.Size))) }
    foreach ($a in @($Avoid | Where-Object { $_ })) { [void]$used.Add(@([uint64]$a.Start, [uint64]$a.End)) }
    $overlaps = { param($a, $b) foreach ($u in $used) { if ($a -lt $u[1] -and $b -gt $u[0]) { return $true } }; return $false }
    $out = New-Object System.Collections.Generic.List[object]
    # The isolated network's VLAN. It lives on the lab's own vSwitch, which
    # has no uplink, so the number never meets the real network; it only has
    # to be unique within the lab. The production VLAN is used where it can
    # be (decided 05/10/2026): an isolated network shown as "VLAN 0" in the
    # Veeam console beside a production VLAN 104 read as a mistake to the
    # customer. A network without a VLAN, or two networks on the same one,
    # take the lowest free number instead.
    $vlanUsed = New-Object System.Collections.Generic.HashSet[int]
    $vlanFor  = @{}
    for ($i = 0; $i -lt $planned.Count; $i++) {
        $pv = $planned[$i].ProdVlan
        if ($null -ne $pv -and [int]$pv -ge 1 -and [int]$pv -le 4094 -and $vlanUsed.Add([int]$pv)) { $vlanFor[$i] = [int]$pv }
    }
    $nextFree = 0
    for ($i = 0; $i -lt $planned.Count; $i++) {
        if ($vlanFor.ContainsKey($i)) { continue }
        while ($vlanUsed.Contains($nextFree)) { $nextFree++ }
        $vlanFor[$i] = $nextFree; [void]$vlanUsed.Add($nextFree)
    }
    for ($i = 0; $i -lt $planned.Count; $i++) {
        $p = $planned[$i]
        $start = [uint64]([Math]::Ceiling($baseInt / [double]$p.Size)) * $p.Size
        while ($start + $p.Size -le $limit -and (& $overlaps $start ($start + $p.Size))) { $start += $p.Size }
        if ($start + $p.Size -gt $limit) {
            return (& $fail ('there is no room for its masquerade networks between {0} and {1} that no network in use overlaps; choose another masquerade range in Settings > Virtual labs' -f $MasqueradeBase, (ConvertFrom-SbaIPv4Int -N ([uint32]$range.End))))
        }
        [void]$used.Add(@($start, ($start + $p.Size)))
        # The production VLAN in the name as well, for the Veeam console.
        $tag = $(if ($null -eq $p.ProdVlan) { '' } elseif ([int]$p.ProdVlan -eq 0) { ' (no VLAN)' } else { ' (VLAN {0})' -f $p.ProdVlan })
        $iso = ('{0} - {1}' -f $LabName, $p.Network)
        # Veeam refuses an isolated network name holding any of
        # ~`!@#$%^&*+=;'><|?*:" and changes nothing ("Network name cannot
        # contains the following symbols"). vSphere hands a '/' in a port
        # group's name over escaped, as %2f, so a production network named
        # Servers-VLAN-100-10.0.0.16/29 came through as ...16%2f29 and every
        # machine on it stopped before it booted (customer, 11/11/2026, more than
        # twenty such port groups). The escapes become '-', like the other
        # names there (10.0.1.8-29), and any other refused character too.
        # Only this name changes: the production network keeps its real name.
        $iso = [regex]::Replace($iso, '%[0-9A-Fa-f]{2}', '-')
        $iso = [regex]::Replace($iso, '[~`!@#$%^&*+=;''><|?:"]', '-')
        if (($iso + $tag).Length -gt 80) { $iso = $iso.Substring(0, [Math]::Max(1, 80 - $tag.Length)) }
        $iso += $tag
        [void]$out.Add([pscustomobject]@{
            Production = $p.Network
            Isolated   = $iso
            Vlan       = [int]$vlanFor[$i]
            Gateway    = $p.Gateway
            Mask       = (ConvertFrom-SbaIPv4Int -N (ConvertTo-SbaMaskInt -Prefix $p.Prefix))
            Masquerade = (ConvertFrom-SbaIPv4Int -N ([uint32]$start))
            Dhcp       = $true
            Source     = $p.Source
        })
    }
    return [pscustomobject]@{ Networks = $out.ToArray(); Reason = $null }
}

function Test-SbaLabMasqueradeClear {
    <#
    .SYNOPSIS
        True when none of the masquerade networks a lab maps overlaps a range
        in use (-Avoid, Get-SbaMasqueradeAvoid). Every one of them is routed
        from this server while the lab runs, whatever the machine in it needs.
    #>
    [OutputType([bool])]
    param([object[]]$Current = @(), [object[]]$Avoid = @())
    foreach ($c in @($Current | Where-Object { $_ })) {
        if (-not [string]$c.Masquerade -or -not [string]$c.Mask) { continue }
        try {
            $mk = [uint64](ConvertTo-SbaMaskInt -Prefix (ConvertTo-SbaPrefixLength -Mask ([string]$c.Mask)))
            $s0 = [uint64](ConvertTo-SbaIPv4Int -Ip ([string]$c.Masquerade)) -band $mk
            $e0 = $s0 + ((-bnot $mk) -band [uint64]4294967295) + 1
            foreach ($a in @($Avoid | Where-Object { $_ })) { if ($s0 -lt [uint64]$a.End -and $e0 -gt [uint64]$a.Start) { return $false } }
        } catch {}
    }
    return $true
}

function Test-SbaVmNeedsNetwork {
    <#
    .SYNOPSIS
        True when a test of this machine goes over the lab's network: the ping
        test is on, it has a role (each has an application test), or machines
        are started with it. Otherwise a dynamic lab is not rewritten for it
        (Sync-SbaDynamicLabForVm, 24/11/2026). Anything that cannot be read
        counts as needed.
    #>
    [OutputType([bool])]
    param([Parameter(Mandatory)][int]$VmId, $Role, [int]$Dependencies = 0)
    if ($Dependencies -gt 0) { return $true }
    try {
        [string[]]$roles = ConvertTo-SbaVmRoleList -Role $Role
        if (@($roles | Where-Object { $_ }).Count) { return $true }
        return [bool](Get-SbaVmTestSettings -VmId $VmId).Effective['test.ping']
    } catch { return $true }
}

function Test-SbaLabMappingMatches {
    <#
    .SYNOPSIS
        True when the lab's mapping already serves these networks: every one
        of them, with the same gateway and mask (more may be mapped besides).
        Then the edit is skipped -- consecutive machines on one VLAN share it.
        Not when a masquerade network the lab maps overlaps a range in use
        (-Avoid, Get-SbaMasqueradeAvoid): every one of them is routed while
        the lab runs, so the lab is rewritten onto free ones.
    #>
    param([object[]]$Current = @(), [object[]]$Desired = @(), [object[]]$Avoid = @())
    $cur = @($Current | Where-Object { $_ })
    $des = @($Desired | Where-Object { $_ })
    if (-not (Test-SbaLabMasqueradeClear -Current $cur -Avoid $Avoid)) { return $false }
    # The lab may map MORE than the machine needs -- left by a machine with
    # several cards -- and still serve it: every card of this machine lands on
    # its isolated copy, and the others are simply unused. Rewriting it to
    # drop them cost 474 s at a customer (05/10/2026) for no gain.
    if ($des.Count -eq 0 -or $cur.Count -lt $des.Count) { return $false }
    foreach ($d in $des) {
        $m = @($cur | Where-Object {
                ([string]$_.Production).ToLowerInvariant() -eq ([string]$d.Production).ToLowerInvariant() -and
                [string]$_.Gateway -eq [string]$d.Gateway -and [string]$_.Mask -eq [string]$d.Mask })
        if ($m.Count -eq 0) { return $false }
    }
    return $true
}

# endregion

# endregion
