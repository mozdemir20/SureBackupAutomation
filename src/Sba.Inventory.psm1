#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Inventory ---------------------------------------------------------
#
# Builds the tool's picture of the estate by joining three sources that each
# hold a piece nobody else has:
#
#   VBR REST     which VMs have restorable backups, restore points,
#                provisioned size, and which backup job protects each one
#   vCenter REST vCPU, memory, power state, host/datastore topology
#   Veeam PS     virtual labs (invisible to REST entirely)
#
# The join key everywhere is the vSphere MoRef ('vm-124330'). Never the name:
# in this environment 10 names map to two MoRefs each, because old incarnations
# of those VMs still have backups. Keying on name would merge a live VM with a
# dead one and report the wrong verification history for both.
#
# One row per VM in the vm table covers four distinct populations, separated by
# flags rather than by separate tables so every view is one query:
#
#   eligible      is_present=1, restorable=1, is_excluded=0   -> the rotation
#   unprotected   is_present=1, backup_object_id IS NULL      -> protection gap
#   infrastructure is_infrastructure=1                        -> not a gap
#   stale         is_present=0                                -> backup of a
#                 VM that no longer exists in vCenter; kept, never selected,
#                 so its verification history survives

function Get-SbaVCenterFromPath {
    <#
    .SYNOPSIS
        The vCenter a VBR backup object came from, taken from its path.
    .DESCRIPTION
        VBR records every VMware backup object with a path whose first segment
        is the vCenter it was collected through:

            vcenter.example.com\Datacenter-01\centos-test-1
            vcenter.example.com\Datacenter-01\prd-cluster\linux-test-1
            vcenter2.example.com\Home\esx02.example.com\win-test-1

        Depth varies -- a cluster or host may or may not appear -- but the
        first segment does not, which is what makes this usable as a key.

        It is also the ONLY vCenter identifier the VBR REST API offers:
        measured 2026-09-14, platformId is 00000000-0000-0000-0000-000000000000
        on every backup object regardless of source.

        Returns '' when the path is missing or has no separator, and the
        caller treats that as "unattributable" rather than guessing.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Path)
    if (-not $Path) { return '' }
    $i = $Path.IndexOf([char]92)
    if ($i -lt 1) { return '' }
    return $Path.Substring(0, $i).Trim().ToLowerInvariant()
}

function Write-SbaInventoryProgress {
    <#
    .SYNOPSIS
        Emits one progress event, if anybody is listening.
    .DESCRIPTION
        A refresh reads three remote systems and takes about a minute and a
        half against this estate, most of it inside one per-VM loop. Without a
        channel out of that loop the UI can only show a spinner, so an operator
        cannot tell a slow vCenter from a hung one.

        The channel is an optional scriptblock rather than a stream or a shared
        object: the headless runner passes nothing and pays nothing, and the
        server passes a block that writes one NDJSON line to the open response.

        Never allowed to throw. The caller of an inventory refresh is a
        reporting concern; a browser that closed its tab mid-refresh must not
        abort the refresh, let alone leave the vm table half written.
    #>
    param([scriptblock]$Progress, [hashtable]$Event)

    # Every step is timed here, in one place, whoever is listening. The UI
    # shows the figure on the step, and one log line per step means the next
    # "refresh takes minutes" report arrives with the answer to "which part"
    # already in the bundle -- until now nothing recorded it at all.
    try {
        if ($Event.type -eq 'step') {
            $k = [string]$Event.key
            if ($Event.state -eq 'running') {
                $script:SbaStepStart[$k] = [Diagnostics.Stopwatch]::StartNew()
            } elseif ($script:SbaStepStart.ContainsKey($k)) {
                $ms = [int]$script:SbaStepStart[$k].ElapsedMilliseconds
                $script:SbaStepStart.Remove($k)
                $Event['elapsedMs'] = $ms
                # With the refresh's correlation id (22/11/2026): the console
                # reads a run's own steps by it, not a background refresh's.
                Write-SbaLogInfo -Component 'Inventory' -CorrelationId $script:SbaInvCid -Message 'Refresh step finished' `
                    -Context @{ step = $k; state = [string]$Event.state; durationMs = $ms; detail = [string]$Event.detail }
            }
        }
    } catch { }

    if (-not $Progress) { return }
    try { & $Progress $Event } catch { }
}

$script:SbaStepStart = @{}
$script:SbaInvCid = ''

function Get-SbaInventorySummary {
    <#
    .SYNOPSIS
        Counts for the dashboard, straight from the database.
    #>
    [CmdletBinding()]
    param()
    $row = @(Invoke-SbaDbQuery -Sql @'
SELECT
  COUNT(*)                                                                        AS total,
  SUM(CASE WHEN is_present = 1 THEN 1 ELSE 0 END)                                  AS present,
  SUM(CASE WHEN is_present = 1 AND restorable = 1 AND is_excluded = 0 THEN 1 ELSE 0 END) AS eligible,
  SUM(CASE WHEN is_present = 1 AND restorable = 1 AND is_excluded = 1 THEN 1 ELSE 0 END) AS excluded,
  SUM(CASE WHEN is_excluded = 1 THEN 1 ELSE 0 END)                                AS excluded_any,
  SUM(CASE WHEN is_present = 1 AND backup_object_id IS NULL AND is_infrastructure = 0 THEN 1 ELSE 0 END) AS unprotected,
  SUM(CASE WHEN is_present = 1 AND is_infrastructure = 1 THEN 1 ELSE 0 END)        AS infrastructure,
  SUM(CASE WHEN is_present = 0 AND is_infrastructure = 0 THEN 1 ELSE 0 END)        AS stale,
  SUM(CASE WHEN is_present = 1 AND restorable = 1 AND is_excluded = 0
                AND cpu_count IS NOT NULL THEN cpu_count ELSE 0 END)               AS eligible_vcpu,
  SUM(CASE WHEN is_present = 1 AND restorable = 1 AND is_excluded = 0
                AND memory_mib IS NOT NULL THEN memory_mib ELSE 0 END)             AS eligible_memory_mib
FROM vm;
'@)
    $s = if ($row.Count) { $row[0] } else { @{} }

    $neverVerified = Invoke-SbaDbScalar -Sql @'
SELECT COUNT(*) FROM vm
WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0
  AND id NOT IN (SELECT vm_id FROM v_vm_verification);
'@
    return [pscustomobject]@{
        Total             = [int](Get-SbaOrElse $s['total'] 0)
        Present           = [int](Get-SbaOrElse $s['present'] 0)
        Eligible          = [int](Get-SbaOrElse $s['eligible'] 0)
        Excluded          = [int](Get-SbaOrElse $s['excluded'] 0)
        ExcludedAny       = [int](Get-SbaOrElse $s['excluded_any'] 0)
        Unprotected       = [int](Get-SbaOrElse $s['unprotected'] 0)
        Infrastructure    = [int](Get-SbaOrElse $s['infrastructure'] 0)
        Stale             = [int](Get-SbaOrElse $s['stale'] 0)
        EligibleVcpu      = [int](Get-SbaOrElse $s['eligible_vcpu'] 0)
        EligibleMemoryMib = [int](Get-SbaOrElse $s['eligible_memory_mib'] 0)
        NeverVerified     = [int](Get-SbaOrElse $neverVerified 0)
    }
}

# --- vCenter naming -----------------------------------------------------------
#
# Both VBR sources record the vCenter a backup came from as VBR itself knows
# it, and that is not necessarily what the operator typed on the Connections
# page: VBR commonly holds '10.0.0.10' or 'vcenter' where the config
# says 'vcenter.example.com'. The inventory join is on that string, so a
# mismatch does not degrade -- it makes EVERY protected machine look absent
# from vCenter, which reads as "nothing is eligible" with no clue why.
#
# So the string is resolved, conservatively, and the one guess that could be
# wrong is fenced off: attributing an unmatched name to the only configured
# vCenter is safe precisely because there is nowhere else it could belong.
# With two or more configured, guessing would break the vCenter-affinity rule
# in placement -- a machine placed in another site's lab boots onto a port
# group its mapping does not cover -- so it is not attempted.

$script:SbaVCenterAliasWarned = $false

function Get-SbaLeftOutVCenters {
    <#
    .SYNOPSIS
        The vCenters left out on purpose in the first-run wizard (24/11/2026),
        lower case. One that is configured now is not left out.
    #>
    [CmdletBinding()]
    param()
    $cfg = @()
    try { $cfg = @(Get-SbaConfiguredVCenters | ForEach-Object { ([string]$_.Host).Trim().ToLowerInvariant() }) } catch {}
    $raw = ''
    try { $raw = [string](Get-SbaOrElse (Get-SbaSetting -Key 'setup.vcLeftOut') '') } catch {}
    return @($raw -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -and $cfg -notcontains $_ } | Select-Object -Unique)
}

function Set-SbaLeftOutVCenters {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]]$VcHost = @())
    $h = @($VcHost | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_ -and $_ -notmatch ',' } | Select-Object -Unique)
    Set-SbaSetting -Key 'setup.vcLeftOut' -Value ($h -join ',')
}

function Get-SbaVCenterAliasMap {
    [CmdletBinding()]
    param([string[]]$Configured)
    $exact = @{}
    $short = @{}
    $dupShort = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $list = @($Configured | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Select-Object -Unique)

    foreach ($h in $list) {
        $norm = $h.ToLowerInvariant()
        $exact[$norm] = $norm
        $s = ($norm -split '\.')[0]
        # An IP's first octet is not a short name, and treating it as one
        # would match any host whose name begins with that number.
        if ($norm -match '^\d+\.\d+\.\d+\.\d+$') { continue }
        if (-not $s) { continue }
        if ($short.ContainsKey($s) -and $short[$s] -ne $norm) { [void]$dupShort.Add($s); continue }
        $short[$s] = $norm
    }
    foreach ($d in $dupShort) { $short.Remove($d) }

    return [pscustomobject]@{
        Exact  = $exact
        Short  = $short
        Single = $(if ($list.Count -eq 1) { $list[0].ToLowerInvariant() } else { $null })
        Count  = $list.Count
    }
}

function Resolve-SbaVCenterAlias {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$VCenter,
        $Aliases,
        [string]$CorrelationId
    )
    $v = ([string]$VCenter).Trim().ToLowerInvariant()
    if (-not $v -or -not $Aliases) { return $v }
    if ($Aliases.Exact.ContainsKey($v)) { return $Aliases.Exact[$v] }

    $s = ($v -split '\.')[0]
    if ($s -and $Aliases.Short.ContainsKey($s)) { return $Aliases.Short[$s] }

    if ($Aliases.Single) {
        # Once per name, not once per process (24/11/2026): every hourly
        # refresh is a new worker, and the same warning was written 355 times.
        # Remembered in the settings; a different name warns again.
        $pair = '{0}|{1}' -f $v, $Aliases.Single
        $noted = ''
        try { $noted = [string](Get-SbaOrElse (Get-SbaSetting -Key 'inventory.vcenterAliasNoted') '') } catch {}
        if (-not $script:SbaVCenterAliasWarned -and $noted -ne $pair) {
            $script:SbaVCenterAliasWarned = $true
            try { Set-SbaSetting -Key 'inventory.vcenterAliasNoted' -Value $pair } catch {}
            Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
                -Message ('VBR names its vCenter differently from Settings > Connections; matched to the only ' +
                          'configured vCenter') `
                -Context @{ vbrName = $v; configured = $Aliases.Single }
        }
        return $Aliases.Single
    }
    return $v
}

function Get-SbaProtectedMachines {
    <#
    .SYNOPSIS
        Every machine VBR holds a backup of, from whichever source can answer.
    .DESCRIPTION
        Two sources produce the same normalised record:

          rest        /api/v1/backupObjects and friends. Precise about
                      bootability -- the restore point states outright whether
                      StartViVMInstantRecovery is allowed -- and the source
                      this tool was built on.

          powershell  The local Veeam module. Works on every VBR edition and
                      carries vCPU, memory and disk capacity that REST does
                      not expose at all, at the cost of inferring bootability
                      from the restore point's own state.

        REST is tried first so that a licenced server keeps the exact
        bootability gate. It is abandoned for the PowerShell source when the
        licence closes it -- VBR answers HTTP 400 "License restrictions
        apply." to every data endpoint on any edition below Enterprise Plus
        while still accepting the login -- and also when it simply fails,
        because an inventory refresh that returns nothing is worse than one
        that returns the same machines by another route.

        Which source ran is logged every time. It changes what the numbers
        mean, so it must not be something a reader has to infer.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        [switch]$SkipDiskDetail,
        [scriptblock]$Progress
    )

    $cap = Get-SbaVbrRestCapability -CorrelationId $CorrelationId
    if ($cap.DataAccess) {
        try {
            $r = Get-SbaVbrProtectedVmsNormalised -CorrelationId $CorrelationId `
                    -SkipDiskDetail:$SkipDiskDetail -Progress $Progress
            Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
                -Message 'Protected machines read from the VBR REST API' `
                -Context @{ machines = @($r.Machines).Count; source = 'rest' }
            if (@($r.Machines).Count -gt 0) { return $r }
            # Nothing at all is not taken on REST's word alone (09/11/2026):
            # at a customer /api/v1/backupObjects answered 200 with no items on
            # every refresh while /api/v1/backups and VBR itself still had
            # 937 machines, and every machine dropped out of Eligible.
            # Measured here on VBR 13.1: right after
            # Get-VBRViVirtualLabConfiguration (the labs step, just before
            # this one) the list is empty in 4 of 6 tries and comes back by
            # itself within 15 to 75 s. So: ask again every 15 s for up to
            # 2 minutes, then the PowerShell module; when it finds machines,
            # they are used.
            $waited = 0; $back = 0
            while ($waited -lt 120) {
                Start-Sleep -Seconds 15; $waited += 15
                try {
                    $p = Invoke-SbaVbrApi -Path '/api/v1/backupObjects' -Query @{ limit = 1; platformNameFilter = 'VMware' } -CorrelationId $CorrelationId
                    if ($p -and $p.PSObject.Properties['pagination']) { $back = [int]$p.pagination.total }
                } catch {}
                if ($back -gt 0) { break }
            }
            if ($back -gt 0) {
                $r = Get-SbaVbrProtectedVmsNormalised -CorrelationId $CorrelationId `
                        -SkipDiskDetail:$SkipDiskDetail -Progress $Progress
                Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
                    -Message 'The VBR REST API listed no protected machines at first and came back after a wait' `
                    -Context @{ waitedSec = $waited; machines = @($r.Machines).Count; source = 'rest' }
                if (@($r.Machines).Count -gt 0) { return $r }
            }
            $vms = @()
            try { $vms = @(Get-SbaVeeamProtectedVms -CorrelationId $CorrelationId -Progress $Progress) } catch {}
            if ($vms.Count -eq 0) { return $r }
            Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
                -Message 'The VBR REST API listed no protected machines but the Veeam PowerShell module found some; using the module' `
                -Context @{ restMachines = 0; powershellMachines = $vms.Count; source = 'powershell' }
            return [pscustomobject]@{
                Source           = 'powershell'
                Restricted       = $false
                Machines         = $vms
                DiskLookupFailed = 0
            }
        } catch {
            Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
                -Message 'The VBR REST API could not list protected machines; falling back to the Veeam PowerShell module' `
                -Context @{ error = $_.Exception.Message }
        }
    } else {
        $why = if ($cap.Restricted) { 'license restrictions' } else { 'it did not answer' }
        Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message ('The VBR REST API cannot return data ({0}); using the Veeam PowerShell module' -f $why) `
            -Context @{ restricted = [bool]$cap.Restricted; detail = [string]$cap.Detail }
    }

    $vms = @(Get-SbaVeeamProtectedVms -CorrelationId $CorrelationId -Progress $Progress)
    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
        -Message 'Protected machines read from the Veeam PowerShell module' `
        -Context @{ machines = $vms.Count; source = 'powershell'; restRestricted = [bool]$cap.Restricted }
    return [pscustomobject]@{
        Source           = 'powershell'
        Restricted       = [bool]$cap.Restricted
        Machines         = $vms
        DiskLookupFailed = 0
    }
}

function Get-SbaVbrProtectedVmsNormalised {
    <#
    .SYNOPSIS
        The REST source, in the shared record shape.
    .DESCRIPTION
        Restorability has two gates, both required:
          1. restorePointsCount > 0        (a machine assigned to a job and
                                            never backed up fails this)
          2. the latest restore point's allowedOperations contains
             StartViVMInstantRecovery      (it is what a lab boot actually uses)

        Provisioned size comes from SUM(restorePoints/{id}/disks.capacity).
        Neither of the cheaper-looking fields works: originalSize is *used*
        bytes, and inventory.size is a human-readable used string ('5.7 GB'
        for a 20 GiB disk).

        The backup job is resolved from disks[].uid, whose first segment is
        the job id -- the only field carrying it down to restore-point level.
        The backupId -> /backups/{id}.jobId route is the fallback.

        Costs two calls per machine, which is why the PowerShell source is
        preferred wherever its coarser bootability test is acceptable.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        [switch]$SkipDiskDetail,
        [scriptblock]$Progress
    )
    $backupObjects = @(Get-SbaVbrBackupObjects -CorrelationId $CorrelationId)
    $out = New-Object System.Collections.Generic.List[object]
    $diskFailed = 0

    # This is where a refresh actually spends its time: one restore-point
    # call per machine, a disk-capacity call each, and sometimes a backup
    # lookup. They used to be made one after another -- about a thousand
    # round trips on a 500-machine estate, each waiting for the last, which
    # was most of the several minutes a customer refresh took (2026-09-28).
    # They are now three phases, each run concurrently by
    # Invoke-SbaVbrApiMany, and the machine records are assembled afterwards
    # exactly as before.
    $vmObjs = New-Object System.Collections.Generic.List[object]
    $rpCountOf = @{}
    foreach ($bo in $backupObjects) {
        if ([string]$bo.viType -ne 'VirtualMachine') { continue }
        if (-not [string]$bo.objectId) { continue }
        [void]$vmObjs.Add($bo)
        $c = 0
        try { $c = [int]$bo.restorePointsCount } catch {}
        $rpCountOf[[string]$bo.id] = $c
    }

    # Progress per phase, capped at roughly a hundred events each: one line
    # per machine is right for 34 and noise for 3000.
    $tick = {
        param([string]$What, [int]$Done, [int]$Total)
        if (-not $Progress -or $Total -le 0) { return }
        $every = [Math]::Max(1, [int][Math]::Ceiling($Total / 100.0))
        if ($Done % $every -eq 0 -or $Done -eq $Total) {
            & $Progress @{ type = 'tick'; key = 'vbr'; done = $Done; total = $Total; detail = $What }
        }
    }

    # --- 1. newest restore point of every machine that has one --------------
    # The newest only: about 600 bytes a point, so listing them all would cost
    # a large estate megabytes per refresh. Where all of a machine's points
    # are comes from the backups instead (see rp_spread below).
    $needRp = @($vmObjs | Where-Object { $rpCountOf[[string]$_.id] -gt 0 })
    $rpReqs = @(foreach ($bo in $needRp) {
        @{ Path  = ('/api/v1/backupObjects/{0}/restorePoints' -f $bo.id)
           Query = @{ limit = 1; orderColumn = 'CreationTime'; orderAsc = 'false' } }
    })
    $rpRes = Invoke-SbaVbrApiMany -Requests $rpReqs -CorrelationId $CorrelationId `
                -OnDone { param($d, $t) & $tick 'restore points' $d $t }
    $rpBy = @{}
    for ($i = 0; $i -lt $needRp.Count; $i++) {
        $r = $rpRes[$i]
        if ($r -and $r.PSObject.Properties['data'] -and @($r.data).Count -gt 0) {
            $rpBy[[string]$needRp[$i].id] = @($r.data)[0]
        }
    }

    # --- 1b. where all of a machine's points are, only where they changed ----
    # A machine can be in several jobs on several repositories. Listing every
    # point costs about 600 bytes each, so it is asked only for a machine whose
    # newest point or point count differs from the last refresh; the rest keep
    # what is stored. (Asking per backup instead, /backups/{id}/objects, was
    # measured at 2 to 20 seconds a backup on VBR 13 -- far slower.)
    $spreadBy = @{}
    try {
        $known = @{}
        foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT backup_object_id, latest_rp_id, restore_points FROM vm WHERE backup_object_id IS NOT NULL AND rp_spread IS NOT NULL;')) {
            $known[[string]$r['backup_object_id']] = $r
        }
        $again = @(foreach ($bo in $needRp) {
            $id = [string]$bo.id; $k = $known[$id]
            if (-not $rpBy.ContainsKey($id)) { continue }
            if ($k -and [string]$k['latest_rp_id'] -eq [string]$rpBy[$id].id -and [int](Get-SbaOrElse $k['restore_points'] -1) -eq [int]$rpCountOf[$id]) { continue }
            $bo
        })
        $allReqs = @(foreach ($bo in $again) {
            @{ Path  = ('/api/v1/backupObjects/{0}/restorePoints' -f $bo.id)
               Query = @{ limit = [Math]::Min(1000, [Math]::Max(1, [int]$rpCountOf[[string]$bo.id])) } }
        })
        $allRes = Invoke-SbaVbrApiMany -Requests $allReqs -CorrelationId $CorrelationId -OnDone { param($d, $t) & $tick 'where the points are' $d $t }
        for ($i = 0; $i -lt $again.Count; $i++) {
            $r = $allRes[$i]
            if (-not $r -or -not $r.PSObject.Properties['data']) { continue }
            $per = @{}
            foreach ($p in @($r.data)) {
                $b = $(if ($p -and $p.PSObject.Properties['backupId']) { [string]$p.backupId } else { '' })
                if ($b) { $per[$b] = 1 + [int](Get-SbaOrElse $per[$b] 0) }
            }
            if ($per.Count) { $spreadBy[[string]$again[$i].id] = $per }
        }
        Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Restore point spread read' -Context @{ asked = $again.Count; kept = ($needRp.Count - $again.Count) }
    } catch {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Could not read where restore points are' -Context @{ error = $_.Exception.Message }
    }

    # --- 2. disks, only where the newest point is not the one already known --
    # Provisioned size and the job id both come from the disks of the newest
    # restore point. When that point is the one the last refresh read, so are
    # its disks -- a restore point does not change -- and the stored answer is
    # reused. A steady-state refresh skips nearly all of these calls.
    $prev = @{}
    try {
        $prevSql = 'SELECT backup_object_id, latest_rp_id, provisioned_bytes, backup_job_id FROM vm ' +
                   'WHERE backup_object_id IS NOT NULL AND latest_rp_id IS NOT NULL ' +
                   'AND provisioned_bytes IS NOT NULL AND backup_job_id IS NOT NULL;'
        foreach ($r in @(Invoke-SbaDbQuery -Sql $prevSql)) { $prev[[string]$r['backup_object_id']] = $r }
    } catch {}

    $diskBy  = @{}
    $reused  = @{}
    $diskFor = New-Object System.Collections.Generic.List[string]
    if (-not $SkipDiskDetail) {
        foreach ($boId in @($rpBy.Keys)) {
            $p = $prev[$boId]
            if ($p -and [string]$p['latest_rp_id'] -eq [string]$rpBy[$boId].id) { $reused[$boId] = $p }
            else { [void]$diskFor.Add($boId) }
        }
        $diskReqs = @(foreach ($boId in $diskFor) {
            @{ Path = ('/api/v1/restorePoints/{0}/disks' -f $rpBy[$boId].id); Query = @{ limit = 200 } }
        })
        $diskRes = Invoke-SbaVbrApiMany -Requests $diskReqs -CorrelationId $CorrelationId `
                      -OnDone { param($d, $t) & $tick 'disk sizes' $d $t }
        for ($i = 0; $i -lt $diskFor.Count; $i++) {
            $r = $diskRes[$i]
            if ($r -and $r.PSObject.Properties['data']) { $diskBy[$diskFor[$i]] = @($r.data) }
            else { $diskFailed++ }
        }
    }

    # --- 3. job id through the backup, where the disks could not give it ----
    # Once per BACKUP rather than once per machine: the machines of one job
    # share a backup, and the old per-machine fallback asked VBR the same
    # question once for each of them.
    $jobOf = @{}
    foreach ($boId in @($rpBy.Keys)) {
        $j = $null
        if ($reused.ContainsKey($boId)) { $j = [string]$reused[$boId]['backup_job_id'] }
        elseif ($diskBy.ContainsKey($boId) -and @($diskBy[$boId]).Count) {
            $j = Get-SbaVbrJobIdFromDiskUid -Uid ([string]@($diskBy[$boId])[0].uid)
        }
        if ($j) { $jobOf[$boId] = $j }
    }
    $backupIds = @(@($rpBy.Keys) | Where-Object { -not $jobOf.ContainsKey($_) -and [string]$rpBy[$_].backupId } |
                   ForEach-Object { [string]$rpBy[$_].backupId } | Select-Object -Unique)
    $bkReqs = @(foreach ($b in $backupIds) { @{ Path = ('/api/v1/backups/{0}' -f $b) } })
    $bkRes  = Invoke-SbaVbrApiMany -Requests $bkReqs -CorrelationId $CorrelationId
    $jobOfBackup = @{}
    for ($i = 0; $i -lt $backupIds.Count; $i++) {
        $r = $bkRes[$i]
        if ($r -and $r.PSObject.Properties['jobId'] -and [string]$r.jobId) { $jobOfBackup[$backupIds[$i]] = [string]$r.jobId }
    }

    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
        -Message 'Restore points read from the VBR REST API' `
        -Context @{ machines = $vmObjs.Count; restorePointCalls = $rpReqs.Count; diskCalls = $diskFor.Count
                    disksReused = $reused.Count; backupCalls = $backupIds.Count }

    # --- assemble, in the shape the rest of the refresh expects ------------
    foreach ($bo in $vmObjs) {
        $boId    = [string]$bo.id
        $moref   = [string]$bo.objectId
        $rpCount = $rpCountOf[$boId]
        $restorable  = $false
        $reason      = $null
        $rpId        = $null
        $rpUtc       = $null
        $malware     = $null
        $usedBytes   = $null
        $provisioned = $null
        $jobId       = $null
        $backupId    = $null

        if ($rpCount -le 0) {
            $reason = 'No restore points - assigned to a backup job but never successfully backed up'
        } else {
            $rp = $rpBy[$boId]
            if (-not $rp) {
                $reason = 'Latest restore point could not be read'
            } else {
                $rpId     = [string]$rp.id
                $backupId = [string]$rp.backupId
                try { $rpUtc = ([datetime]$rp.creationTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } catch {}
                try { $malware = [string]$rp.malwareStatus } catch {}
                try { $usedBytes = [int64]$rp.originalSize } catch {}

                $ops = @()
                try { $ops = @($rp.allowedOperations) } catch {}
                if ($ops -contains 'StartViVMInstantRecovery') {
                    $restorable = $true
                } else {
                    $reason = 'Latest restore point does not allow instant recovery, so it cannot be booted in a lab'
                }

                if ($reused.ContainsKey($boId)) {
                    $provisioned = [int64]$reused[$boId]['provisioned_bytes']
                } elseif ($diskBy.ContainsKey($boId) -and @($diskBy[$boId]).Count) {
                    $provisioned = (@($diskBy[$boId]) | Measure-Object -Property capacity -Sum).Sum
                }
                $jobId = $jobOf[$boId]
                # Fallback when the uid was unusable or disks were skipped.
                if (-not $jobId -and $backupId) { $jobId = $jobOfBackup[$backupId] }
            }
        }

        [void]$out.Add([pscustomobject]@{
            MoRef             = $moref
            Name              = [string]$bo.name
            # VBR records every VMware backup object with a path whose first
            # segment is the vCenter it was collected through, and that is the
            # ONLY vCenter identifier REST offers: platformId is an all-zero
            # GUID on every object.
            VCenter           = Get-SbaVCenterFromPath -Path ([string]$bo.path)
            Path              = [string]$bo.path
            BackupObjectId    = [string]$bo.id
            BackupId          = $backupId
            BackupJobId       = $jobId
            BackupJobName     = $null
            RestorePointCount = $rpCount
            # Points per backup (backupId -> count) when read this pass; $null
            # keeps the stored spread.
            RpBackups         = $spreadBy[$boId]
            LatestRpId        = $rpId
            LatestRpUtc       = $rpUtc
            MalwareStatus     = $malware
            UsedBytes         = $usedBytes
            ProvisionedBytes  = $provisioned
            # No property in the entire 332-path REST spec carries either, so
            # sizing for a REST-sourced machine comes from vCenter alone.
            CpuCount          = $null
            MemoryMib         = $null
            DnsName           = ''
            GuestOs           = ''
            GuestFamily       = ''
            Restorable        = $restorable
            RestorableReason  = $reason
        })
    }

    return [pscustomobject]@{
        Source           = 'rest'
        Restricted       = $false
        Machines         = $out.ToArray()
        DiskLookupFailed = $diskFailed
    }
}

function Update-SbaVmInventory {
    <#
    .SYNOPSIS
        Refreshes the vm table from VBR plus vCenter.
    .DESCRIPTION
        Two questions, answered by two different systems, joined on vCenter +
        MoRef:

          what VBR has a backup of    Get-SbaProtectedMachines, which picks
                                      between the REST API and the Veeam
                                      PowerShell module and reports which it
                                      used. Restorability is decided there,
                                      because the two sources can prove it in
                                      different ways.

          what vCenter currently has  presence, power state and sizing.

        A machine in the first set and not the second is kept and marked
        absent rather than deleted, so its verification history survives a
        rebuild, a rename or an unreachable vCenter. A machine in the second
        set and not the first is a protection gap, written to the same table
        so the Unprotected view is a filter rather than a second code path.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        [switch]$SkipDiskDetail,  # faster refresh for UI-triggered rescans
        [scriptblock]$Progress
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId -Message 'VM inventory refresh started'

    # --- Sources ---------------------------------------------------------
    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'vbr'; state = 'running' }
    $src        = Get-SbaProtectedMachines -CorrelationId $CorrelationId -SkipDiskDetail:$SkipDiskDetail -Progress $Progress
    $machines   = @($src.Machines)
    $srcDetail  = ('{0} protected machine(s)' -f $machines.Count)
    if ($src.Source -eq 'powershell') {
        $srcDetail = ('{0} protected machine(s), read through the Veeam PowerShell module' -f $machines.Count)
    }
    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'vbr'; state = 'done'; detail = $srcDetail
    }

    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'vcenter'; state = 'running' }
    $vcAll    = Get-SbaVcVmsAll -CorrelationId $CorrelationId
    $vcVms    = $vcAll.Vms
    # Which vCenters actually answered. A vCenter that did not must not have
    # its machines written off as deleted: is_present would go to 0, the
    # rotation would drop an entire site, and the run would still report
    # itself as fully covered. Presence is only ever downgraded for a vCenter
    # that replied and did not list the machine.
    $vcReachable = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($o in @($vcAll.Outcomes)) { if ($o.Ok) { [void]$vcReachable.Add([string]$o.VCenter) } }
    # Configured and asked, but no answer this pass. Their machines keep what
    # the last good pass said about presence and sizing; see $keep below.
    $vcDown = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($o in @($vcAll.Outcomes)) { if (-not $o.Ok) { [void]$vcDown.Add([string]$o.VCenter) } }
    foreach ($o in @($vcAll.Outcomes)) {
        if ($o.Ok) { continue }
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'A configured vCenter could not be read; its machines keep their previous state' `
            -Context @{ vcenter = $o.VCenter; error = $o.Error }
    }
    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'vcenter'; state = 'done'
        detail = ('{0} machine(s) across {1} vCenter(s)' -f $vcVms.Count, $vcReachable.Count)
    }

    # How VBR names each vCenter, mapped onto how the operator named it here.
    # Both sources record the vCenter as VBR knows it -- an IP or a short name
    # as often as the FQDN typed on the Connections page -- and the join is on
    # that string, so a mismatch makes every protected machine look absent
    # from vCenter. See Resolve-SbaVCenterAlias for what is and is not
    # allowed to bridge.
    # The vCenters left out on purpose are names of their own here. Without
    # them, with one vCenter configured, the machines of every other one were
    # taken for that one's: a MoRef both use would have put one machine's
    # backup on another machine's row.
    $leftOut = @(Get-SbaLeftOutVCenters)
    $vcAliases = Get-SbaVCenterAliasMap -Configured @(@($vcAll.Outcomes | ForEach-Object { $_.VCenter }) + $leftOut)

    # VBR's discovered inventory used to be read here for guest OS and DNS
    # name. It is not any more: VBR reports both blank for these machines, and
    # reading it paged through every vCenter VBR knows (10617 objects at one
    # customer, 5.5 to 8.5 minutes a refresh) to fill nothing. The PowerShell
    # source still carries both on the restore point.
    $vbrMeta = @{}

    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'rp'; state = 'running' }

    # Lab proxy appliances count as infrastructure, so read their names --
    # from the lab table, which the lab refresh wrote moments ago. Asking
    # Veeam again re-ran Get-VBRViVirtualLabConfiguration for every lab, the
    # slowest cmdlet in the product, purely to read one string per lab.
    # Veeam is still asked when the table has none (a first refresh from the
    # headless runner, which does not refresh labs first).
    $applianceNames = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($r in @(Invoke-SbaDbQuery -Sql "SELECT DISTINCT proxy_appliance FROM lab WHERE proxy_appliance IS NOT NULL AND proxy_appliance <> '';")) {
            [void]$applianceNames.Add([string]$r['proxy_appliance'])
        }
        if ($applianceNames.Count -eq 0) {
            foreach ($l in (Get-SbaVeeamLabs -CorrelationId $CorrelationId)) {
                if ($l.ProxyAppliance) { [void]$applianceNames.Add($l.ProxyAppliance) }
            }
        }
    } catch {}

    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $rows = New-Object System.Collections.Generic.List[hashtable]
    $seenMorefs = New-Object System.Collections.Generic.HashSet[string]

    # --- Backed-up machines ----------------------------------------------
    $stats = @{
        Restorable       = 0
        NoRestorePoints  = 0
        NotBootable      = 0
        Stale            = 0
        DiskLookupFailed = [int](Get-SbaOrElse $src.DiskLookupFailed 0)
    }

    foreach ($m in $machines) {
        $moref = [string]$m.MoRef
        if (-not $moref) { continue }

        # The vCenter as VBR recorded it, resolved to the one the operator
        # configured. Unresolvable stays as VBR said it, so the row still
        # carries a truthful attribution and the reason below can name it.
        $boVc = Resolve-SbaVCenterAlias -VCenter ([string]$m.VCenter) -Aliases $vcAliases -CorrelationId $CorrelationId
        $key  = Get-SbaVmKey -VCenter $boVc -MoRef $moref
        [void]$seenMorefs.Add($key)

        $rpCount    = [int](Get-SbaOrElse $m.RestorePointCount 0)
        $restorable = [bool]$m.Restorable
        $reason     = [string]$m.RestorableReason

        if ($rpCount -le 0) {
            $restorable = $false
            if (-not $reason) {
                $reason = 'No restore points - assigned to a backup job but never successfully backed up'
            }
            $stats.NoRestorePoints++
        } elseif ($restorable) {
            $stats.Restorable++
        } else {
            $stats.NotBootable++
        }

        $present = $vcVms.ContainsKey($key)
        # The owning vCenter is configured but did not answer: say nothing new
        # about presence. Writing 0 here dropped the whole site from tonight's
        # draw and from the coverage total, under a log line promising the
        # opposite.
        $keep = (-not $present) -and $boVc -and $vcDown.Contains($boVc)
        if ($keep) {
            # Restorability from the backup side still counts; presence and
            # sizing stay as stored (the upsert below reads @keep).
        } elseif (-not $present) {
            # Three different situations wear the same "not found" face, and
            # telling the operator the wrong one is worse than saying nothing.
            if (-not $boVc) {
                $reason  = 'VBR did not record which vCenter this machine came from, so it cannot be matched'
                $stats.Stale++
                $restorable = $false
            } elseif ($leftOut -contains $boVc) {
                $reason = ('This machine lives in vCenter {0}, which was left out on purpose. ' +
                           'Add it in Settings > Connections to verify its machines.') -f $boVc
                $stats.Stale++
                $restorable = $false
            } elseif (-not $vcReachable.Contains($boVc)) {
                # Either the vCenter is not configured at all, or it is and it
                # did not answer. Never call this deleted: the machine is very
                # likely alive in a vCenter nobody asked.
                $reason = ('This machine lives in vCenter {0}, which is not configured or could not be read. ' +
                           'Add it in Settings > Connections so the machine can be verified.') -f $boVc
                $stats.Stale++
                $restorable = $false
            } else {
                $stats.Stale++
                if ($restorable) {
                    # The owning vCenter answered and does not have it. Now
                    # "no longer present" is a statement of fact.
                    $restorable = $false
                    $reason = 'Backup exists but the VM is no longer present in vCenter'
                }
            }
        }

        $vc   = if ($present) { $vcVms[$key] } else { $null }
        $meta = if ($vbrMeta.ContainsKey($moref)) { $vbrMeta[$moref] } else { @{} }

        # vCenter is the authority on sizing while the machine is there. When
        # it is not -- a stale machine, or a vCenter that did not answer --
        # the figures the backup itself recorded are better than nothing, and
        # only the PowerShell source has them.
        $cpu = if ($vc) { $vc.CpuCount }  else { $null }
        $mem = if ($vc) { $vc.MemoryMiB } else { $null }
        if ($null -eq $cpu) { $cpu = $m.CpuCount }
        if ($null -eq $mem) { $mem = $m.MemoryMib }

        $dns    = Get-SbaOrElse $meta['dnsName']     $null
        $os     = Get-SbaOrElse $meta['guestOsName'] $null
        $family = Get-SbaOrElse $meta['guestOsType'] $null
        if (-not $dns)    { $dns    = $(if ($m.DnsName)     { [string]$m.DnsName }     else { $null }) }
        if (-not $os)     { $os     = $(if ($m.GuestOs)     { [string]$m.GuestOs }     else { $null }) }
        if (-not $family) { $family = $(if ($m.GuestFamily) { [string]$m.GuestFamily } else { $null }) }

        [void]$rows.Add(@{
            vcenter           = $boVc
            moref             = $moref
            name              = [string]$m.Name
            dns_name          = $dns
            guest_os          = $os
            guest_family      = $family
            cpu_count         = $cpu
            memory_mib        = $mem
            power_state       = if ($vc) { $vc.PowerState } else { $null }
            vc_host           = $(if ($vc -and $vc.HostName) { [string]$vc.HostName } else { $null })
            vc_cluster        = $(if ($vc -and $null -ne $vc.ClusterName) { [string]$vc.ClusterName } else { $null })
            vc_folder         = $(if ($vc -and $vc.FolderPath) { ConvertTo-Json -InputObject @($vc.FolderPath) -Compress } else { $null })
            # [] = read, none; NULL = not read this pass (the stored tags stand).
            vc_tags           = $(if ($vc -and $null -ne $vc.Tags) { ConvertTo-Json -InputObject @($vc.Tags) -Compress -Depth 3 } else { $null })
            provisioned_bytes = $m.ProvisionedBytes
            used_bytes        = $m.UsedBytes
            backup_object_id  = $(if ($m.BackupObjectId) { [string]$m.BackupObjectId } else { $null })
            backup_id         = $(if ($m.BackupId)       { [string]$m.BackupId }       else { $null })
            backup_job_id     = $(if ($m.BackupJobId)    { [string]$m.BackupJobId }    else { $null })
            job_object_path   = [string]$m.Path
            restore_points    = $rpCount
            latest_rp_id      = $(if ($m.LatestRpId)  { [string]$m.LatestRpId }  else { $null })
            latest_rp_utc     = $(if ($m.LatestRpUtc) { [string]$m.LatestRpUtc } else { $null })
            malware_status    = $(if ($m.MalwareStatus) { [string]$m.MalwareStatus } else { $null })
            restorable        = [int][bool]$restorable
            restorable_reason = $reason
            is_infrastructure = [int](Test-SbaVcVmIsInfrastructure -Name ([string]$m.Name) -LabApplianceNames $applianceNames.ToArray())
            is_present        = [int][bool]$present
            keep              = [int][bool]$keep
            now               = $now
        })
    }

    # --- vCenter machines with no backup at all --------------------------
    # These are the protection gaps, and they belong in the same table so the
    # Unprotected view is a filter rather than a second code path.
    $unprotected = 0
    foreach ($key in $vcVms.Keys) {
        if ($seenMorefs.Contains($key)) { continue }
        $vc = $vcVms[$key]
        $moref = [string]$vc.MoRef
        $meta = if ($vbrMeta.ContainsKey($moref)) { $vbrMeta[$moref] } else { @{} }
        $isInfra = [bool](Test-SbaVcVmIsInfrastructure -Name $vc.Name -LabApplianceNames $applianceNames.ToArray())
        if (-not $isInfra) { $unprotected++ }
        [void]$rows.Add(@{
            vcenter           = [string]$vc.VCenter
            moref             = $moref
            name              = $vc.Name
            dns_name          = (Get-SbaOrElse $meta['dnsName'] $null)
            guest_os          = (Get-SbaOrElse $meta['guestOsName'] $null)
            guest_family      = (Get-SbaOrElse $meta['guestOsType'] $null)
            cpu_count         = $vc.CpuCount
            memory_mib        = $vc.MemoryMiB
            power_state       = $vc.PowerState
            vc_host           = $(if ($vc -and $vc.HostName) { [string]$vc.HostName } else { $null })
            vc_cluster        = $(if ($vc -and $null -ne $vc.ClusterName) { [string]$vc.ClusterName } else { $null })
            vc_folder         = $(if ($vc -and $vc.FolderPath) { ConvertTo-Json -InputObject @($vc.FolderPath) -Compress } else { $null })
            # [] = read, none; NULL = not read this pass (the stored tags stand).
            vc_tags           = $(if ($vc -and $null -ne $vc.Tags) { ConvertTo-Json -InputObject @($vc.Tags) -Compress -Depth 3 } else { $null })
            provisioned_bytes = $null
            used_bytes        = $null
            backup_object_id  = $null
            backup_id         = $null
            backup_job_id     = $null
            job_object_path   = $null
            restore_points    = 0
            latest_rp_id      = $null
            latest_rp_utc     = $null
            malware_status    = $null
            restorable        = 0
            restorable_reason = 'No backup exists for this VM'
            is_infrastructure = [int]$isInfra
            is_present        = 1
            keep              = 0
            now               = $now
        })
    }

    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'rp'; state = 'done'
        detail = ('{0} restorable, {1} without a restore point, {2} not bootable' -f `
                    $stats.Restorable, $stats.NoRestorePoints, $stats.NotBootable)
    }
    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'persist'; state = 'running'
    }

    # --- Persist -----------------------------------------------------------
    # One transaction: a half-written inventory would corrupt the night's pool.
    # Operator-owned columns (role, is_excluded, exclude_reason) are deliberately
    # NOT in the UPDATE set, so a refresh never discards manual choices.
    # --- Adopt rows the migration could not attribute ------------------------
    # The schema rebuild filled vcenter from job_object_path, which only exists
    # for machines VBR has a backup of. Everything discovered from vCenter
    # alone -- the unprotected ones -- came through with vcenter ''. Left
    # alone they would never match the composite key again, so the next
    # refresh would INSERT a second row for the same machine and the original,
    # holding its history, would linger as a duplicate.
    #
    # Claim them here instead, guarded so that a machine which somehow already
    # has a properly attributed row is left untouched rather than colliding.
    $adopt = New-Object System.Collections.Generic.List[hashtable]
    foreach ($r in $rows) {
        if (-not $r['vcenter']) { continue }
        [void]$adopt.Add(@{ vcenter = $r['vcenter']; moref = $r['moref'] })
    }
    if ($adopt.Count) {
        [void](Invoke-SbaDbBatch -Sql @'
UPDATE vm SET vcenter = @vcenter
WHERE moref = @moref AND vcenter = ''
  AND NOT EXISTS (SELECT 1 FROM vm v2 WHERE v2.moref = @moref AND v2.vcenter = @vcenter);
'@ -ParamSets $adopt.ToArray())
    }

    [void](Invoke-SbaDbBatch -Sql @'
INSERT INTO vm (vcenter, moref, name, dns_name, guest_os, guest_family, cpu_count, memory_mib, power_state, vc_host, vc_cluster, vc_folder, vc_tags,
                provisioned_bytes, used_bytes, backup_object_id, backup_id, backup_job_id,
                job_object_path, restore_points, latest_rp_id, latest_rp_utc, malware_status,
                restorable, restorable_reason, is_infrastructure, is_present,
                first_seen_utc, last_seen_utc)
VALUES (@vcenter, @moref, @name, @dns_name, @guest_os, @guest_family, @cpu_count, @memory_mib, @power_state, @vc_host, @vc_cluster, @vc_folder, @vc_tags,
        @provisioned_bytes, @used_bytes, @backup_object_id, @backup_id, @backup_job_id,
        @job_object_path, @restore_points, @latest_rp_id, @latest_rp_utc, @malware_status,
        @restorable, @restorable_reason, @is_infrastructure, @is_present, @now, @now)
ON CONFLICT(vcenter, moref) DO UPDATE SET
    name = @name, dns_name = @dns_name, guest_os = @guest_os, guest_family = @guest_family,
    -- @keep = 1: the machine's vCenter did not answer this pass, so what the
    -- last good pass read from it stands.
    cpu_count   = CASE WHEN @keep = 1 THEN COALESCE(vm.cpu_count, @cpu_count)   ELSE @cpu_count END,
    memory_mib  = CASE WHEN @keep = 1 THEN COALESCE(vm.memory_mib, @memory_mib) ELSE @memory_mib END,
    power_state = CASE WHEN @keep = 1 THEN vm.power_state ELSE @power_state END,
    -- Where it sits now; unknown (NULL) keeps the last known placement.
    vc_host     = COALESCE(@vc_host, vm.vc_host),
    vc_cluster  = COALESCE(@vc_cluster, vm.vc_cluster),
    vc_folder   = COALESCE(@vc_folder, vm.vc_folder),
    vc_tags     = COALESCE(@vc_tags, vm.vc_tags),
    provisioned_bytes = COALESCE(@provisioned_bytes, vm.provisioned_bytes),
    used_bytes = @used_bytes, backup_object_id = @backup_object_id, backup_id = @backup_id,
    backup_job_id = COALESCE(@backup_job_id, vm.backup_job_id),
    job_object_path = @job_object_path, restore_points = @restore_points,
    latest_rp_id = @latest_rp_id, latest_rp_utc = @latest_rp_utc, malware_status = @malware_status,
    restorable = @restorable, restorable_reason = @restorable_reason,
    is_infrastructure = @is_infrastructure,
    is_present = CASE WHEN @keep = 1 THEN vm.is_present ELSE @is_present END,
    -- Only while the machine is actually there. Stamping this on every pass
    -- made it mean "when did the inventory last run", which is the same
    -- instant for every row and answers nothing: a machine that left vCenter
    -- in June still read "last seen today". It is the one fact that explains
    -- a stale machine, so it has to be true.
    last_seen_utc = CASE WHEN @is_present = 1 THEN @now ELSE vm.last_seen_utc END;
'@ -ParamSets $rows.ToArray())

    # A VM neither VBR nor vCenter mentioned this pass has gone away. Flag it
    # rather than delete it: run_vm references vm.id, and its history is the
    # answer to "when was this last verified".
    # Not for a vCenter that did not answer: its machines were not seen
    # because nobody could look, which is not the same as gone.
    # Machines seen for the first time this pass (first_seen_utc is written
    # only by the INSERT) start at the frequency Settings > Schedule names
    # for new machines -- unless a folder or tag rule says how often its
    # machines are verified: then they follow the rule. Paused is the
    # existing Pause verification, with a reason, so the machine says why
    # nobody verifies it; it holds a new machine back whatever the rules.
    $nf = 'normal'
    try { $nf = [string](Get-SbaSetting -Key 'rotation.newMachineFrequency') } catch {}
    if ($nf -eq 'often') {
        $rules = Get-SbaTestGroupRules
        $own = @(foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT id, vcenter, vc_folder, vc_tags FROM vm WHERE first_seen_utc = @now AND COALESCE(is_infrastructure, 0) = 0;' -Params @{ now = $now })) {
            $fo = $(if ($r['vc_folder'] -is [DBNull]) { $null } else { [string]$r['vc_folder'] })
            $tg = $(if ($r['vc_tags'] -is [DBNull]) { $null } else { [string]$r['vc_tags'] })
            if (-not (Get-SbaVmGroupTests -VCenter ([string]$r['vcenter']) -Folder $fo -Tags $tg -Rules $rules).Values.Contains('rotation.frequency')) { [int]$r['id'] }
        })
        if ($own.Count) { [void](Set-SbaVmFrequency -VmId $own -Frequency $nf) }
    } elseif ($nf -eq 'paused') {
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE vm SET is_excluded = 1, exclude_reason = 'New machine: not verified until you choose how often to verify it' WHERE first_seen_utc = @now AND COALESCE(is_infrastructure, 0) = 0;" `
                    -Params @{ now = $now })
    }

    # A machine may have moved folder or changed tags: the frequency its
    # rules give it is worked out again (nothing to do without such a rule).
    try { [void](Update-SbaVmInheritedFrequency) } catch {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Could not apply the frequency rules' -Context @{ error = $_.Exception.Message }
    }

    $vanishSql = 'UPDATE vm SET is_present = 0 WHERE last_seen_utc < @now AND is_present = 1'
    $vanishPrm = @{ now = $now }
    $i = 0
    foreach ($d in $vcDown) { $vanishSql += (' AND vcenter <> @d{0} COLLATE NOCASE' -f $i); $vanishPrm[('d{0}' -f $i)] = $d; $i++ }
    $vanished = Invoke-SbaDbNonQuery -Sql ($vanishSql + ';') -Params $vanishPrm

    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'persist'; state = 'done'
        detail = ('{0} row(s) written, {1} no longer present' -f $rows.Count, $vanished)
    }
    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'jobs'; state = 'running' }

    # Backup jobs names are cheap to resolve in bulk and make the UI readable.
    try {
        $jobNames = @{}
        foreach ($j in (Get-SbaVbrJobStates -CorrelationId $CorrelationId)) { $jobNames[[string]$j.id] = [string]$j.name }
        $sets = New-Object System.Collections.Generic.List[hashtable]
        foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT id, backup_job_id FROM vm WHERE backup_job_id IS NOT NULL;')) {
            $jid = [string]$r['backup_job_id']
            if ($jobNames.ContainsKey($jid)) { [void]$sets.Add(@{ id = $r['id']; nm = $jobNames[$jid] }) }
        }
        if ($sets.Count) { [void](Invoke-SbaDbBatch -Sql 'UPDATE vm SET backup_job_name = @nm WHERE id = @id;' -ParamSets $sets.ToArray()) }
        Write-SbaInventoryProgress -Progress $Progress -Event @{
            type = 'step'; key = 'jobs'; state = 'done'
            detail = ('{0} machine(s) mapped to {1} job(s)' -f $sets.Count, $jobNames.Count)
        }
    } catch {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'Could not resolve backup job names' -Context @{ error = $_.Exception.Message }
        Write-SbaInventoryProgress -Progress $Progress -Event @{
            type = 'step'; key = 'jobs'; state = 'warn'; detail = 'Job names could not be resolved'
        }
    }

    # Repository names, from one walk of the backups: each machine's newest
    # point is in the backup vm.backup_id names. For the Virtual Machines
    # list and each verification's record; nothing decides anything on it.
    try {
        $repoOf = @{}
        $backupsAll = @(Get-SbaVbrBackups -CorrelationId $CorrelationId)
        foreach ($b in $backupsAll) {
            if ($b -and [string]$b.id -and $b.PSObject.Properties['repositoryName'] -and [string]$b.repositoryName) { $repoOf[[string]$b.id] = [string]$b.repositoryName }
        }
        $rsets = New-Object System.Collections.Generic.List[hashtable]
        foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT id, backup_id, repository_name FROM vm WHERE backup_id IS NOT NULL;')) {
            $bid = [string]$r['backup_id']
            if ($repoOf.ContainsKey($bid) -and $repoOf[$bid] -ne [string]$r['repository_name']) { [void]$rsets.Add(@{ id = $r['id']; nm = $repoOf[$bid] }) }
        }
        if ($rsets.Count) { [void](Invoke-SbaDbBatch -Sql 'UPDATE vm SET repository_name = @nm WHERE id = @id;' -ParamSets $rsets.ToArray()) }

        # Where all of each machine's points are, named: job and repository of
        # each backup its points are in (read in step 1b, for machines whose
        # points changed; the others keep what is stored).
        $nameOf = @{}
        foreach ($b in $backupsAll) { if ($b -and [string]$b.id -and $b.PSObject.Properties['name']) { $nameOf[[string]$b.id] = [string]$b.name } }
        $ssets = New-Object System.Collections.Generic.List[hashtable]
        foreach ($m in $machines) {
            if (-not $m.PSObject.Properties['RpBackups'] -or -not $m.RpBackups -or -not [string]$m.BackupObjectId) { continue }
            $parts = @(foreach ($k in @($m.RpBackups.Keys)) {
                [ordered]@{ job = [string](Get-SbaOrElse $nameOf[$k] ''); repo = [string](Get-SbaOrElse $repoOf[$k] ''); points = [int]$m.RpBackups[$k] }
            })
            $parts = @($parts | Sort-Object { -$_.points }, { $_.job })
            [void]$ssets.Add(@{ bo = [string]$m.BackupObjectId; js = (ConvertTo-Json -InputObject $parts -Compress -Depth 3) })
        }
        if ($ssets.Count) { [void](Invoke-SbaDbBatch -Sql 'UPDATE vm SET rp_spread = @js WHERE backup_object_id = @bo;' -ParamSets $ssets.ToArray()) }
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE vm SET rp_spread = NULL WHERE rp_spread IS NOT NULL AND COALESCE(restore_points, 0) = 0;')
    } catch {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'Could not resolve repository names' -Context @{ error = $_.Exception.Message }
    }

    # ---- orphaned backup members ----------------------------------------
    #
    # Scanned here rather than on the dashboard because it costs a Veeam call
    # per backup job (~600 ms each) and the listener answers one request at a
    # time. The finding is only as fresh as the inventory, which is the right
    # granularity: a backup gains or loses members when jobs are edited, not
    # minute to minute.
    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'stale'; state = 'running' }
    try {
        $orphanRows = New-Object System.Collections.Generic.List[object]
        $scanned = 0
        # Every job and every backup listed once, up front. Each job used to
        # list all of both again to find its own -- about 600 ms a job here,
        # and quadratic in the number of jobs on a larger estate.
        $jobIndex = Get-SbaVeeamJobIndex -CorrelationId $CorrelationId
        # Every job the inventory has ever seen, not just the ones with a live
        # VM in them. A job whose machines are all gone still holds their
        # restore points, and that is exactly the case worth telling the
        # operator about -- it is repository space nobody is watching.
        foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT DISTINCT backup_job_id AS id FROM vm WHERE backup_job_id IS NOT NULL;
'@)) {
            $info = Get-SbaVeeamBackupJobObjects -BackupJobId ([string]$r['id']) -CorrelationId $CorrelationId -Index $jobIndex
            if (-not $info) { continue }
            $scanned++
            foreach ($o in @($info.Orphans)) {
                [void]$orphanRows.Add([pscustomobject]@{
                    job        = $info.JobName
                    name       = $o.Name
                    lastBackup = $(if ($o.CreationTime) { ([datetime]$o.CreationTime).ToString('yyyy-MM-dd') } else { '' })
                })
            }
        }
        Set-SbaSetting -Key 'inventory.orphanMembers' -Value @($orphanRows.ToArray())
        Write-SbaInventoryProgress -Progress $Progress -Event @{
            type = 'step'; key = 'stale'; state = $(if ($orphanRows.Count) { 'warn' } else { 'done' })
            # Name the jobs that HOLD leftovers, not the number scanned. The
            # old sentence read "13 leftover machine(s) found in 11 job(s)"
            # when the 13 were in two jobs and 11 was merely how many had been
            # looked at -- so it described a problem five times wider than the
            # one on the repository, and pointed at nine innocent jobs.
            detail = $(if ($orphanRows.Count) {
                        '{0} leftover machine(s) in {1} of {2} job(s) scanned' -f `
                            $orphanRows.Count,
                            (@($orphanRows.ToArray() | Group-Object job).Count),
                            $scanned
                      } else { ('none in {0} job(s)' -f $scanned) })
        }
    } catch {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'Could not scan backups for leftover members' -Context @{ error = $_.Exception.Message }
        Write-SbaInventoryProgress -Progress $Progress -Event @{
            type = 'step'; key = 'stale'; state = 'warn'; detail = 'Backups could not be scanned'
        }
    }

    $sw.Stop()
    $summary = Get-SbaInventorySummary
    # When the stored inventory was last made current, whoever did it: the
    # console, its hourly timer, or a verification run. The console shows it
    # beside every list read from the table, and the timer counts from it.
    try {
        Set-SbaSetting -Key 'inventory.lastRefreshUtc' -Value ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ'))
    } catch {}
    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
        -Message 'VM inventory refresh finished' -Context @{
            durationMs      = $sw.ElapsedMilliseconds
            source          = $src.Source
            backupObjects   = $machines.Count
            vcenterVms      = $vcVms.Count
            eligible        = $summary.Eligible
            unprotected     = $summary.Unprotected
            stale           = $summary.Stale
            noRestorePoints = $stats.NoRestorePoints
            notBootable     = $stats.NotBootable
            vanished        = $vanished
        }

    return [pscustomobject]@{
        DurationMs      = $sw.ElapsedMilliseconds
        Source          = $src.Source
        BackupObjects   = $machines.Count
        VCenterVms      = $vcVms.Count
        Rows            = $rows.Count
        Vanished        = $vanished
        NoRestorePoints = $stats.NoRestorePoints
        NotBootable     = $stats.NotBootable
        StaleObjects    = $stats.Stale
        Summary         = $summary
    }
}

function Get-SbaInventoryAgeMinutes {
    <#
    .SYNOPSIS
        Minutes since the inventory was last refreshed, or $null if never.
    #>
    [CmdletBinding()]
    param()
    $v = $null
    try { $v = Get-SbaSetting -Key 'inventory.lastRefreshUtc' } catch {}
    if (-not $v) { return $null }
    $at = $null
    if ($v -is [datetime]) { $at = $v.ToUniversalTime() }
    else {
        $d = [datetime]::MinValue
        if ([datetime]::TryParse([string]$v, [Globalization.CultureInfo]::InvariantCulture,
                                 [Globalization.DateTimeStyles]::RoundtripKind, [ref]$d)) { $at = $d.ToUniversalTime() }
    }
    if (-not $at) { return $null }
    return [Math]::Max(0, ([DateTime]::UtcNow - $at).TotalMinutes)
}

function Update-SbaVmLatestRestorePoints {
    <#
    .SYNOPSIS
        Re-reads the newest restore point of just these machines.
    .DESCRIPTION
        What "Verify now" needs from an inventory refresh, without the rest of
        it. The run boots the point recorded in vm.latest_rp_id, so the one
        thing that must be current is that id -- a backup that finished ten
        minutes ago should be the one proven. One REST call per machine,
        concurrently, instead of a full refresh that cost this server a minute
        or more in the runner's cold process.

        Returns how many rows were updated. Returns 0, changing nothing, when
        the REST API cannot return data (licence) -- the recorded point is then
        used, as it always was.

        A machine in several jobs: the newest point may sit in another backup
        than vm.backup_id. That row is left alone. The run reads the point
        through vm.backup_id (Get-SbaVeeamRestorePoint), so it would not find
        it there and would boot that backup's newest point instead -- while
        run_vm kept the other point's time (22/12/2026, app-01: 21/12 18:01
        verified, 22/12 15:01 recorded). The full refresh, which sets the job
        and the backup with the point, moves the machine over.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int[]]$VmId,
        [string]$CorrelationId
    )
    $cap = Get-SbaVbrRestCapability -CorrelationId $CorrelationId
    if (-not $cap.DataAccess) { return 0 }
    $ids = (@($VmId) | ForEach-Object { [int]$_ }) -join ','
    if (-not $ids) { return 0 }
    $rows = @(Invoke-SbaDbQuery -Sql ("SELECT id, backup_object_id, backup_id, latest_rp_id FROM vm WHERE id IN ({0}) AND backup_object_id IS NOT NULL;" -f $ids))
    if ($rows.Count -eq 0) { return 0 }
    $reqs = @(foreach ($r in $rows) {
        @{ Path  = ('/api/v1/backupObjects/{0}/restorePoints' -f [string]$r['backup_object_id'])
           Query = @{ limit = 1; orderColumn = 'CreationTime'; orderAsc = 'false' } }
    })
    $res = Invoke-SbaVbrApiMany -Requests $reqs -CorrelationId $CorrelationId
    $sets = New-Object System.Collections.Generic.List[hashtable]
    $elsewhere = 0
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $r = $res[$i]
        if (-not ($r -and $r.PSObject.Properties['data'] -and @($r.data).Count)) { continue }
        $rp = @($r.data)[0]
        if ([string]$rp.id -eq [string]$rows[$i]['latest_rp_id']) { continue }
        # In another backup than the one the run reads it through: see above.
        $inBackup = $(if ($rp.PSObject.Properties['backupId']) { [string]$rp.backupId } else { '' })
        $known = [string](Get-SbaOrElse $rows[$i]['backup_id'] '')
        if ($inBackup -and $known -and $inBackup -ne $known) { $elsewhere++; continue }
        $utc = $null
        try { $utc = ([datetime]$rp.creationTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } catch {}
        [void]$sets.Add(@{ id = [int]$rows[$i]['id']; rp = [string]$rp.id; utc = $utc })
    }
    $n = 0
    if ($sets.Count) {
        $n = Invoke-SbaDbBatch -Sql 'UPDATE vm SET latest_rp_id = @rp, latest_rp_utc = COALESCE(@utc, latest_rp_utc) WHERE id = @id;' `
                -ParamSets $sets.ToArray()
    }
    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
        -Message 'Newest restore points re-read for the machines asked for' `
        -Context @{ machines = $rows.Count; newer = $sets.Count; inAnotherBackup = $elsewhere }
    return $n
}

function New-SbaInventoryMutex {
    <#
    .SYNOPSIS
        Opens (or creates) the machine-wide refresh lock so that SYSTEM, the
        console's Administrator and any other account can all take it.
    .DESCRIPTION
        A mutex gets the creator's default access list. The background task
        runs as SYSTEM and creates it first, and an elevated Administrator
        then gets "Access to the path 'Global\...' is denied" -- so the
        Discover button died while the task was refreshing. The lock is made
        with an explicit list instead. Returns $null when an existing mutex
        still cannot be opened.
    #>
    $name = 'Global\SureBackupAutomation-InventoryRefresh'
    try {
        $sec = [System.Security.AccessControl.MutexSecurity]::new()
        $rights = [System.Security.AccessControl.MutexRights]::Synchronize -bor [System.Security.AccessControl.MutexRights]::Modify
        foreach ($sid in 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-11') {
            $sec.AddAccessRule([System.Security.AccessControl.MutexAccessRule]::new(
                [System.Security.Principal.SecurityIdentifier]::new($sid), $rights,
                [System.Security.AccessControl.AccessControlType]::Allow))
        }
        $createdNew = $false
        return [System.Threading.MutexAcl]::Create($false, $name, [ref]$createdNew, $sec)
    } catch [System.UnauthorizedAccessException] {
        return $null
    } catch {
        # The access-list API itself failed; a plain mutex still serialises
        # refreshes between accounts that can open it.
        try { return [System.Threading.Mutex]::new($false, $name) } catch { return $null }
    }
}

function Invoke-SbaInventoryRefresh {
    <#
    .SYNOPSIS
        A full refresh -- labs, then machines -- under a machine-wide lock.
    .DESCRIPTION
        Three things can refresh the inventory: the console (an operator, or
        its own timer), the background task that runs whether or not the
        console is open, and a verification run at its start. They are
        separate processes, and two refreshes at once would write the same
        rows from two different moments. So every one of them takes this
        named mutex first.

        WaitSeconds is how long to queue behind another refresh: 0 to give up
        at once (the background task -- someone else is already doing its
        job), longer for a caller that needs the result. Returns $null when
        the lock could not be had in time.

        A mutex left by a process that was killed mid-refresh comes back as
        abandoned: that still means the lock is ours, and the refresh goes
        ahead.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        [scriptblock]$Progress,
        [int]$WaitSeconds = 0
    )
    $m = New-SbaInventoryMutex
    if (-not $m) {
        # A mutex made by another account (the SYSTEM task, or a build before
        # 1.5.15 that gave it no access list) cannot be opened here; someone
        # else holds the lock, which is all a caller needs to know.
        Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'Another inventory refresh is running; not starting a second one' -Context @{ waitedSeconds = 0; reason = 'lock owned by another account' }
        return $null
    }
    $held = $false
    try {
        try { $held = $m.WaitOne([TimeSpan]::FromSeconds([Math]::Max(0, $WaitSeconds))) }
        catch [System.Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) {
            Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
                -Message 'Another inventory refresh is running; not starting a second one' -Context @{ waitedSeconds = $WaitSeconds }
            return $null
        }
        $script:SbaInvCid = [string]$CorrelationId
        $l = Update-SbaLabInventory -CorrelationId $CorrelationId -Progress $Progress
        $v = Update-SbaVmInventory  -CorrelationId $CorrelationId -Progress $Progress
        return [pscustomobject]@{ Labs = $l; Vms = $v }
    } finally {
        $script:SbaInvCid = ''
        if ($held) { try { $m.ReleaseMutex() } catch {} }
        $m.Dispose()
    }
}

function Update-SbaLabInventory {
    <#
    .SYNOPSIS
        Refreshes the lab table from Veeam PowerShell + vCenter.
    .DESCRIPTION
        Labs come from PowerShell (REST has no representation of them at all).
        Two things are then layered on from vCenter:

          - the cache datastore's free space, which is the real ceiling on how
            much redo-log churn a lab can absorb. The two labs here differ by
            almost 3x (254 GB vs 699 GB), so this decides placement.
          - the ESXi host's connection state, because a lab on a
            NOT_RESPONDING host must not receive placements. Two of the three
            hosts in this environment are in that state right now.

        Budgets are tool-owned and seeded once on first discovery: the labs'
        vCenter resource pools report unlimited, expandable CPU and memory
        allocation, so there is no capacity figure to read from vSphere.
        Thereafter the operator's values are preserved.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        [scriptblock]$Progress
    )

    # Reported as a step of its own because it dominates the first refresh a
    # server process ever runs. Measured here: 61 s the first time, 3 s every
    # time after, in the same process. Two separate one-off costs:
    #
    #   Get-VBRVirtualLab                 ~9.5 s   opening the connection to
    #                                              the backup service
    #   Get-VBRViVirtualLabConfiguration  ~47 s    for ONE of the two labs;
    #                                              the other answers in 250 ms
    #
    # Both are Veeam-side and both are paid once per process, so the honest
    # thing is to name the wait rather than call it "connecting" and imply the
    # network is slow.
    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'veeam'; state = 'running' }
    $vsw = [Diagnostics.Stopwatch]::StartNew()
    $labs = @(Get-SbaVeeamLabs -CorrelationId $CorrelationId)
    $vsw.Stop()
    # Leftovers VBR keeps after their ESXi host was removed: Get-VBRVirtualLab
    # still lists them, the Veeam console does not (customer, 09/11/2026: two
    # "Zabbix" labs). Skipped like the console does, so they go to
    # is_present = 0 below with the labs VBR no longer has; their history stays.
    $leftover = @($labs | Where-Object { -not $_.EsxiHost -and [string]$_.ConfigError -match "Host with id '[^']*' was not found" })
    if ($leftover.Count) {
        $labs = @($labs | Where-Object { $leftover -notcontains $_ })
        Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'Labs left in VBR without their ESXi host skipped, as the Veeam console hides them' `
            -Context @{ labs = (@($leftover | ForEach-Object { $_.Name }) -join ', ') }
    }
    $vsec = $vsw.ElapsedMilliseconds / 1000
    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'veeam'; state = 'done'
        detail = if ($vsec -gt 5) {
                     ('{0:N1} s - first call in this server process; later refreshes take about a second' -f $vsec)
                 } else {
                     ('{0:N1} s' -f $vsec)
                 }
    }

    Write-SbaInventoryProgress -Progress $Progress -Event @{ type = 'step'; key = 'labs'; state = 'running' }
    # Datastores and hosts from EVERY configured vCenter, because a lab may
    # live in any of them. Hosts additionally carry which vCenter reported
    # them, which is how a lab gets attributed to a vCenter at all -- Veeam
    # only ever tells us the host.
    $ds    = @{}
    $hosts = @{}
    foreach ($v in @(Get-SbaConfiguredVCenters)) {
        if (-not $v.HasPassword) { continue }
        try {
            foreach ($kv in (Get-SbaVcDatastores -VcHost $v.Host -CorrelationId $CorrelationId).GetEnumerator()) {
                if (-not $ds.ContainsKey($kv.Key)) { $ds[$kv.Key] = $kv.Value }
            }
        } catch {}
    }
    # Host names are matched against what Veeam recorded for the lab, and two
    # vCenters can report a host under the SAME name -- short names like
    # 'esx01' are not unique across sites. The first version of this simply
    # wrote each host into a name-keyed map, so whichever vCenter happened to
    # be enumerated last silently claimed the lab. Measured 2026-09-14 with two
    # vCenters both reporting esx01.example.com: both labs were attributed to the
    # second one.
    #
    # An arbitrary winner is worse than no answer here. A lab attributed to the
    # wrong vCenter makes every machine from the right one look cross-vCenter,
    # which breaks placement affinity and softens genuine ping failures into
    # warnings. So an ambiguous name resolves to NO attribution, which the
    # placement rules already treat as "usable by anyone, prove nothing".
    $ambiguous = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($h in (Get-SbaVcHostsAll -CorrelationId $CorrelationId)) {
            $n = [string]$h.Name
            if ($hosts.ContainsKey($n)) {
                if ([string]$hosts[$n].VCenter -ne [string]$h.VCenter) { [void]$ambiguous.Add($n) }
                continue
            }
            $hosts[$n] = $h
        }
    } catch {}
    foreach ($n in $ambiguous) {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'More than one vCenter reports a host with this name; labs on it are left unattributed' `
            -Context @{ esxiHost = $n }
    }

    $now  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $sets = New-Object System.Collections.Generic.List[hashtable]

    # Which labs are re-mapped for each machine (dynamic networks): every
    # advanced lab. Not an operator setting -- "In service" is how a lab is
    # kept out of this tool's hands (decided 01/10/2026). The SureBackup jobs
    # of others on a lab only feed a warning on its bench; $null = they could
    # not be read, and the stored list is kept.
    $shared = Get-SbaVeeamLabSharedJobs -CorrelationId $CorrelationId

    foreach ($l in $labs) {
        $free = $null; $cap = $null
        if ($l.CacheDatastore -and $ds.ContainsKey($l.CacheDatastore)) {
            $free = $ds[$l.CacheDatastore].FreeBytes
            $cap  = $ds[$l.CacheDatastore].TotalBytes
        }
        $hostState = $null
        # Three states, and the upsert below distinguishes them:
        #   $null -> not resolved this pass (vCenter unreachable): keep what is
        #            already stored, so a transient outage does not turn every
        #            placement into a cross-vCenter one.
        #   ''    -> resolved as AMBIGUOUS: actively clear any stored value,
        #            because a previously recorded guess is now known to be
        #            unreliable and COALESCE would otherwise preserve it.
        #   name  -> resolved.
        $labVc = $null
        if ($l.EsxiHost -and $hosts.ContainsKey($l.EsxiHost)) {
            # Connection state is still trustworthy when the name is ambiguous
            # -- the host is up either way -- but the vCenter is not.
            $hostState = $hosts[$l.EsxiHost].ConnectionState
            $labVc = if ($ambiguous.Contains([string]$l.EsxiHost)) { '' }
                     else { [string]$hosts[$l.EsxiHost].VCenter }
        }

        $dyn = $(if ($l.LabType) { [int]([string]$l.LabType -in @('Advanced', 'AdvancedMultiHost')) } else { $null })
        $sharedJobs = $null
        if ($null -ne $shared) {
            $others = $shared[([string]$l.Name).ToLowerInvariant()]
            $sharedJobs = $(if ($others) { (@($others) -join ', ') } else { '' })
        }
        [void]$sets.Add(@{
            vbr_lab_id           = $l.Id
            name                 = $l.Name
            lab_type             = $l.LabType
            platform             = $l.Platform
            esxi_host            = $l.EsxiHost
            vcenter              = $labVc
            esxi_state           = $hostState
            cache_datastore      = $l.CacheDatastore
            cache_free_bytes     = $free
            cache_capacity_bytes = $cap
            proxy_appliance      = $l.ProxyAppliance
            masquerade_net       = $l.MasqueradeNet
            networks_json        = $(if (@($l.Networks).Count) { ConvertTo-Json -InputObject @($l.Networks) -Compress -Depth 3 } else { $null })
            config_error         = $l.ConfigError
            # The resource pool Veeam created for the lab (DesignatedResourcePoolName).
            resource_pool        = $(if ($l.PSObject.Properties['ResourcePool'] -and $l.ResourcePool) { [string]$l.ResourcePool } else { $null })
            dynamic_networks     = $dyn
            shared_jobs          = $sharedJobs
            now                  = $now
        })
    }

    if ($sets.Count) {
        [void](Invoke-SbaDbBatch -Sql @'
INSERT INTO lab (vbr_lab_id, name, lab_type, platform, esxi_host, vcenter, esxi_state,
                 cache_datastore, cache_free_bytes, cache_capacity_bytes,
                 proxy_appliance, masquerade_net, networks_json, config_error, is_enabled, max_vms_per_run,
                 budget_vcpu, budget_memory_mib, cache_reserve_pct, is_present, last_seen_utc, rp_name, dynamic_networks, shared_jobs)
VALUES (@vbr_lab_id, @name, @lab_type, @platform, @esxi_host, @vcenter, @esxi_state,
        @cache_datastore, @cache_free_bytes, @cache_capacity_bytes,
        @proxy_appliance, @masquerade_net, @networks_json, @config_error, 1, 10, 8, 16384, 20, 1, @now, @resource_pool,
        COALESCE(@dynamic_networks, 0), @shared_jobs)
ON CONFLICT(vbr_lab_id) DO UPDATE SET
    name = @name, lab_type = @lab_type, platform = @platform,
    esxi_host = @esxi_host, esxi_state = @esxi_state,
    -- Only overwrite the attribution when we actually resolved one. A vCenter
    -- that was unreachable this pass must not blank a lab's home vCenter and
    -- silently turn every placement into a cross-vCenter one.
    vcenter = COALESCE(@vcenter, lab.vcenter),
    cache_datastore = @cache_datastore, cache_free_bytes = @cache_free_bytes,
    cache_capacity_bytes = @cache_capacity_bytes, proxy_appliance = @proxy_appliance,
    masquerade_net = @masquerade_net, config_error = @config_error,
    -- Kept when this pass could not read them, like the vCenter above.
    networks_json = COALESCE(@networks_json, lab.networks_json),
    -- A renamed pool gets resolved again; one that could not be read is kept.
    rp_moref = CASE WHEN @resource_pool IS NOT NULL AND @resource_pool IS NOT lab.rp_name THEN NULL ELSE lab.rp_moref END,
    rp_name = COALESCE(@resource_pool, lab.rp_name),
    dynamic_networks = COALESCE(@dynamic_networks, lab.dynamic_networks),
    shared_jobs = COALESCE(@shared_jobs, lab.shared_jobs),
    is_present = 1, last_seen_utc = @now;
'@ -ParamSets $sets.ToArray())
    }

    $vanished = Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET is_present = 0 WHERE last_seen_utc < @now AND is_present = 1;' `
                    -Params @{ now = $now }

    # History for the Virtual Labs page -- never a reason to fail the refresh.
    try { Update-SbaLabTelemetry -Hosts $hosts -Ambiguous $ambiguous -CorrelationId $CorrelationId }
    catch {
        Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId `
            -Message 'Lab history could not be recorded' -Context @{ error = $_.Exception.Message }
    }

    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId `
        -Message 'Lab inventory refresh finished' -Context @{ labs = $sets.Count; vanished = $vanished }

    Write-SbaInventoryProgress -Progress $Progress -Event @{
        type = 'step'; key = 'labs'; state = 'done'
        detail = ('{0} lab(s), {1} datastore(s), {2} host(s)' -f $sets.Count, $ds.Count, $hosts.Count)
    }

    return [pscustomobject]@{ Labs = $sets.Count; Vanished = $vanished }
}

function Update-SbaLabTelemetry {
    <#
    .SYNOPSIS
        Records each lab's cache free space and its host's load, for the
        history on the Virtual Labs page.
    .DESCRIPTION
        Runs at the end of every lab refresh and never fails it: this is a
        page's history, and placement reads none of it.

          - Cache: one row per lab per refresh, at most every 10 minutes.
          - Host: the load now (stored on the lab row for the bench), and
            vCenter's own performance history since the last stored point
            (host_sample). The refresh runs hourly, inside vCenter's 24 hours
            of 5-minute data, so the history comes out continuous at five
            minutes -- including the nights a run kept the refresh from
            running -- and the first refresh backfills the year vCenter kept.

        A vCenter older than 8.0 Update 1 has no JSON API: its labs keep the
        cache history and simply have no host load.
    #>
    [CmdletBinding()]
    param(
        [hashtable]$Hosts = @{},
        $Ambiguous = $null,
        [string]$CorrelationId
    )
    $now  = [DateTime]::UtcNow
    $nowS = $now.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $parse = { param($s) [DateTime]::Parse([string]$s, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) }
    $labs = @(Invoke-SbaDbQuery -Sql 'SELECT id, esxi_host, cache_free_bytes, cache_capacity_bytes, rp_name, rp_moref FROM lab WHERE is_present = 1;')

    # ---- cache ----------------------------------------------------------------
    $cache = New-Object System.Collections.Generic.List[hashtable]
    foreach ($l in $labs) {
        $cap = Get-SbaOrElse $l['cache_capacity_bytes'] $null
        if ($null -eq $cap -or [int64]$cap -le 0) { continue }
        $last = Invoke-SbaDbScalar -Sql 'SELECT MAX(at_utc) FROM lab_cache_sample WHERE lab_id = @id;' -Params @{ id = [int]$l['id'] }
        if ($last -and $last -isnot [DBNull] -and ($now - (& $parse $last)).TotalMinutes -lt 10) { continue }
        [void]$cache.Add(@{ id = [int]$l['id']; at = $nowS; f = [int64](Get-SbaOrElse $l['cache_free_bytes'] 0); c = [int64]$cap })
    }
    if ($cache.Count) {
        [void](Invoke-SbaDbBatch -Sql 'INSERT OR IGNORE INTO lab_cache_sample (lab_id, at_utc, free_bytes, capacity_bytes) VALUES (@id, @at, @f, @c);' -ParamSets $cache.ToArray())
    }

    # ---- host load --------------------------------------------------------------
    $seen = @{}
    try {
        foreach ($l in $labs) {
            $hn = [string]$l['esxi_host']
            if (-not $hn -or -not $Hosts.ContainsKey($hn)) { continue }
            if ($Ambiguous -and $Ambiguous.Contains($hn)) { continue }
            $h  = $Hosts[$hn]
            $vc = [string]$h.VCenter; $mo = [string]$h.MoRef
            if (-not $vc -or -not $mo) { continue }
            $key = "$vc|$mo"
            if (-not $seen.ContainsKey($key)) {
                $st = $null
                try {
                    $st = Get-SbaVcHostStats -VcHost $vc -HostMoRef $mo -CorrelationId $CorrelationId
                    $last = Invoke-SbaDbScalar -Sql 'SELECT MAX(at_utc) FROM host_sample WHERE vcenter = @v AND host_moref = @m;' -Params @{ v = $vc; m = $mo }
                    $since = if ($last -and $last -isnot [DBNull]) { & $parse $last } else { $now.AddDays(-365) }
                    $rows = @(Get-SbaVcHostPerf -VcHost $vc -HostMoRef $mo -SinceUtc $since -CorrelationId $CorrelationId)
                    if ($rows.Count) {
                        $sets = foreach ($r in $rows) {
                            @{ v = $vc; m = $mo; at = $r.AtUtc.ToString('yyyy-MM-ddTHH:mm:ssZ'); c = $r.CpuPct; mm = $r.MemPct; i = $r.IntervalSec }
                        }
                        [void](Invoke-SbaDbBatch -Sql 'INSERT OR IGNORE INTO host_sample (vcenter, host_moref, at_utc, cpu_pct, mem_pct, interval_sec) VALUES (@v, @m, @at, @c, @mm, @i);' -ParamSets @($sets))
                    }
                    Write-SbaLogInfo -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Lab host load recorded' `
                        -Context @{ vcenter = $vc; host = $hn; cpuPct = $st.CpuPct; memPct = $st.MemPct; historyRows = $rows.Count }
                } catch {
                    Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Could not read the lab host load' `
                        -Context @{ vcenter = $vc; host = $hn; error = $_.Exception.Message }
                }
                $seen[$key] = $st
            }
            $st = $seen[$key]
            if ($st) {
                [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE lab SET host_moref = @mo, host_cpu_model = @model, host_cpu_cores = @cores, host_cpu_threads = @thr, host_cpu_mhz = @mhz,
               host_mem_mib = @mem, host_cpu_pct = @cpu, host_mem_pct = @memp, host_stats_utc = @at, host_maintenance = @mnt
WHERE id = @id;
'@ -Params @{ mnt = $(if ($null -eq $st.Maintenance) { $null } else { [int]$st.Maintenance }); mo = $mo; model = $st.CpuModel; cores = $st.Cores; thr = $st.Threads; mhz = $st.CpuMhz; mem = $st.MemMib; cpu = $st.CpuPct; memp = $st.MemPct; at = $nowS; id = [int]$l['id'] })
            } else {
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET host_moref = @mo WHERE id = @id;' -Params @{ mo = $mo; id = [int]$l['id'] })
            }

            # Where the lab sits: its host's cluster and port groups, which
            # the Lab selection settings place by. A vCenter that cannot say
            # leaves what the last refresh read.
            try {
                $hp = Get-SbaVcHostPlacement -VcHost $vc -HostMoRef $mo -CorrelationId $CorrelationId
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET host_cluster = @c, host_networks_json = @n, host_datacenter = COALESCE(NULLIF(@d, ''''), host_datacenter) WHERE id = @id;' -Params @{
                    c = [string]$hp.Cluster; d = [string]$hp.Datacenter; n = (ConvertTo-Json -InputObject @($hp.Networks) -Compress); id = [int]$l['id'] })
            } catch {
                Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Could not read the lab host''s cluster and port groups' `
                    -Context @{ lab = [int]$l['id']; host = $hn; error = $_.Exception.Message }
            }

            # The lab's resource pool. Its limits bound every machine in the lab
            # together, whatever the host has free, so they matter to sizing and
            # to the check made before each machine starts.
            $rpn = [string](Get-SbaOrElse $l['rp_name'] '')
            if ($rpn) {
                $pmo = [string](Get-SbaOrElse $l['rp_moref'] '')
                try {
                    if (-not $pmo) { $pmo = [string](Find-SbaVcResourcePool -VcHost $vc -Name $rpn -HostMoRef $mo -CorrelationId $CorrelationId) }
                    if ($pmo) {
                        $ps = Get-SbaVcPoolState -VcHost $vc -PoolMoRef $pmo -CorrelationId $CorrelationId
                        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE lab SET rp_moref = @p, rp_stats_utc = @at,
               rp_mem_limit_mib = @ml, rp_mem_reservation_mib = @mr, rp_mem_expandable = @me, rp_mem_shares = @ms,
               rp_cpu_limit_mhz = @cl, rp_cpu_reservation_mhz = @cr, rp_cpu_expandable = @ce, rp_cpu_shares = @cs,
               rp_mem_max_mib = @mx
WHERE id = @id;
'@ -Params @{ p = $pmo; at = $nowS; ml = $ps.MemLimitMib; mr = $ps.MemReservationMib; me = [int]$ps.MemExpandable; ms = $ps.MemShares
              cl = $ps.CpuLimitMhz; cr = $ps.CpuReservationMhz; ce = [int]$ps.CpuExpandable; cs = $ps.CpuShares; mx = $ps.MemMaxUsageMib; id = [int]$l['id'] })
                    }
                } catch {
                    # A pool that was deleted or renamed is resolved again next time.
                    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET rp_moref = NULL WHERE id = @id;' -Params @{ id = [int]$l['id'] })
                    Write-SbaLogWarn -Component 'Inventory' -CorrelationId $CorrelationId -Message 'Could not read the lab resource pool' -Context @{ lab = [int]$l['id']; pool = $rpn; error = $_.Exception.Message }
                }
            }
        }
    } finally {
        try { Disconnect-SbaVcVim } catch {}
    }

    # ---- retention ---------------------------------------------------------------
    # A little over a year, matching what vCenter itself keeps.
    $cut = $now.AddDays(-400)
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM host_sample WHERE at_utc < @c;' -Params @{ c = $cut.ToString('yyyy-MM-ddTHH:mm:ssZ') })
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM lab_cache_sample WHERE at_utc < @c;' -Params @{ c = $cut.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') })
}

function Get-SbaLabs {
    <#
    .SYNOPSIS
        Labs as stored, with eligibility resolved and headroom computed.
    #>
    [CmdletBinding()]
    param([switch]$EligibleOnly)
    # A lab taken out of service until a date comes back on that date by
    # itself (schema 15). Done here, where every reader of labs passes, so
    # nothing has to be scheduled for it.
    try {
        $today = (Get-Date).ToString('yyyy-MM-dd')
        $back = @(Invoke-SbaDbQuery -Sql "SELECT id, name FROM lab WHERE is_enabled = 0 AND off_until IS NOT NULL AND off_until <> '' AND off_until <= @d;" -Params @{ d = $today })
        foreach ($b in $back) {
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET is_enabled = 1, sandbox_off = 0, off_until = NULL, disabled_reason = NULL, disabled_by = NULL, disabled_utc = NULL WHERE id = @i;' -Params @{ i = [int]$b['id'] })
            Write-SbaLogInfo -Component 'Inventory' -Message 'A lab came back into service on the date it was set to' -Context @{ lab = [string]$b['name']; date = $today }
        }
    } catch {}
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM lab ORDER BY name;')
    $out  = New-Object System.Collections.Generic.List[object]
    $ceilPct = [int](Get-SbaSetting -Key 'placement.hostMemoryCeilingPct')
    if ($ceilPct -lt 10 -or $ceilPct -gt 100) { $ceilPct = 90 }
    # Labs a sandbox holds (Sba.Sandbox): no machine is placed there until
    # the sandbox is stopped.
    $sbMap = @{}
    try { $sbMap = Get-SbaSandboxLabMap } catch {}
    # Where each lab's proxy appliance is, as the last inventory refresh saw
    # it. Veeam knows a lab by its appliance on the lab's own host: moved to
    # another host (a host emptied for maintenance takes it along), every
    # rewrite fails with "Unable to set virtual lab. No configuration
    # provided" (customer, 19-25/11/2026: one machine a run, for six days).
    $applianceAt = @{}
    try {
        foreach ($a in @(Invoke-SbaDbQuery -Sql @'
SELECT l.id AS id, l.proxy_appliance AS name, l.esxi_host AS home, v.vc_host AS host, COALESCE(v.power_state, '') AS power
FROM   lab l JOIN vm v ON v.name = l.proxy_appliance COLLATE NOCASE AND v.vcenter = l.vcenter AND v.is_present = 1
WHERE  l.is_present = 1 AND l.dynamic_networks = 1 AND l.lab_type = 'Advanced' AND COALESCE(l.proxy_appliance, '') <> ''
  AND  COALESCE(l.esxi_host, '') <> '' AND COALESCE(v.vc_host, '') <> '';
'@)) {
            $aid = [int]$a['id']
            if (-not $applianceAt.ContainsKey($aid)) { $applianceAt[$aid] = New-Object System.Collections.Generic.List[object] }
            [void]$applianceAt[$aid].Add($a)
        }
    } catch {}
    foreach ($r in $rows) {
        $reasons  = New-Object System.Collections.Generic.List[string]
        $unfit    = New-Object System.Collections.Generic.List[string]
        $reasons2 = New-Object System.Collections.Generic.List[string]
        $sandbox  = $sbMap[[int]$r['id']]
        if ($sandbox) { [void]$reasons.Add(('running a sandbox ({0}) until it is stopped' -f (($sandbox.Machines | Select-Object -First 3) -join ', '))) }
        if ([int](Get-SbaOrElse $r['is_present'] 0) -ne 1) { [void]$reasons.Add('lab no longer exists in VBR') }
        $offWhy = $(try { [string](Get-SbaOrElse $r['disabled_reason'] '') } catch { '' })
        if ([int](Get-SbaOrElse $r['is_enabled'] 0) -ne 1) { [void]$reasons.Add($(if ($offWhy) { 'disabled by operator: ' + $offWhy } else { 'disabled by operator' })) }
        $state = [string]$r['esxi_state']
        if ($state -and $state -ne 'CONNECTED') { [void]$reasons.Add(("ESXi host {0} is {1}" -f $r['esxi_host'], $state)) }
        # Both as of the last refresh: the host in maintenance mode starts no
        # machine, and the lab cannot be rewritten without its appliance.
        if ([int](Get-SbaOrElse $r['host_maintenance'] 0) -eq 1) {
            [void]$unfit.Add(('its ESXi host {0} is in maintenance mode, so no machine can be started on it' -f $r['esxi_host']))
        }
        if ($applianceAt.ContainsKey([int]$r['id'])) {
            $seenAt = @($applianceAt[[int]$r['id']].ToArray())
            # Judged only when every machine of that name is off and away: one
            # at home, or one running for a verification, says nothing.
            if (-not @($seenAt | Where-Object { [string]$_['host'] -eq [string]$r['esxi_host'] -or [string]$_['power'] -ne 'POWERED_OFF' }).Count) {
                [void]$unfit.Add(('its proxy appliance {0} is on host {1}, not on the lab''s own host {2}, so Veeam cannot change the lab''s networks. Move the appliance back to {2} in vCenter, then refresh the inventory' -f `
                    $r['proxy_appliance'], [string]$seenAt[0]['host'], $r['esxi_host']))
            }
        }
        foreach ($u in $unfit) { [void]$reasons.Add($u) }

        # Advanced labs only (decided 02/10/2026). Every machine's lab is set
        # up for its own networks and checked before it boots; a basic lab
        # maps one network, and a machine on any other boots with its card
        # disconnected and still passes a heartbeat-only test. Multi-host
        # labs since 31/10/2026, on the VLANs reserved for them: their
        # isolated networks are port groups on a distributed switch with
        # uplinks, so one with no VLAN but 0 would put the copies on the
        # physical network (Resolve-SbaMultiHostVlans checks the switch
        # before every machine). An empty type is a lab that could not be
        # read, covered below.
        $lt = [string]$r['lab_type']
        if ($lt -eq 'Simple') {
            [void]$reasons.Add('basic lab: only an advanced lab can be set up for each machine. Change it to advanced in the Veeam console, or create one')
        } elseif ($lt -eq 'AdvancedMultiHost') {
            $mhVlans = New-Object System.Collections.Generic.List[int]
            try { $nj = [string](Get-SbaOrElse $r['networks_json'] ''); if ($nj) { foreach ($n in @(ConvertFrom-Json -InputObject $nj)) { [void]$mhVlans.Add([int]$n.Vlan) } } } catch {}
            try { $vj = [string](Get-SbaOrElse $r['isolated_vlans'] ''); if ($vj) { foreach ($v in @(ConvertFrom-Json -InputObject $vj)) { [void]$mhVlans.Add([int]$v) } } } catch {}
            if (@($mhVlans | Where-Object { $_ -ge 1 -and $_ -le 4094 }).Count -eq 0) {
                [void]$reasons.Add('multi-host lab with no VLAN ID on its isolated networks: they are port groups on a distributed switch that reaches the physical network, so only a VLAN keeps the copies away from production. Give each isolated network a VLAN ID reserved for the lab in the Veeam console')
            }
        } elseif ($lt -and $lt -ne 'Advanced') {
            [void]$reasons.Add(('{0} lab: only advanced labs are supported' -f $lt))
        }

        # --- a lab we could not read is not a lab we can use ---------------
        #
        # Get-VBRViVirtualLabConfiguration can fail while Get-VBRVirtualLab
        # still lists the lab: a lab left in the VBR configuration after its
        # ESXi host was removed answers "Host with id '...' was not found".
        # Such a lab reads back with no host, no cache datastore and no type.
        #
        # That used to come out ELIGIBLE. The ESXi-state test above is guarded
        # on $state being non-empty -- right for a lab whose host simply was
        # not resolved this pass, wrong for one that has no host at all -- and
        # the empty cache datastore only ever raised a warning. So a customer
        # bundle reported "4 discovered, 4 eligible" while one of the four was
        # a leftover pointing at a host that no longer existed. Nothing could
        # ever run there; placement rejected it later on cache headroom, which
        # is an accident rather than a decision, and the health page said
        # everything was fine.
        #
        # Three separate reasons, because they are three different repairs:
        # delete the leftover, finish the setup, or fix the vCenter link.
        $cfgErr = [string](Get-SbaOrElse $r['config_error'] '')
        if ($cfgErr) {
            [void]$reasons.Add(("VBR cannot describe this lab: {0}" -f $cfgErr))
        }
        if (-not [string]$r['esxi_host']) {
            [void]$reasons.Add('no ESXi host - the lab is incomplete or left over in the VBR configuration')
        }
        if (-not [string]$r['cache_datastore']) {
            [void]$reasons.Add('no cache datastore, so a booted machine has nowhere to write its redo logs')
        }

        $reservePct = [int](Get-SbaOrElse $r['cache_reserve_pct'] 20)
        $free       = [int64](Get-SbaOrElse $r['cache_free_bytes'] 0)
        $cap        = [int64](Get-SbaOrElse $r['cache_capacity_bytes'] 0)

        # Usable cache = a fraction of what is FREE, not of total capacity.
        #
        # Capacity-relative was the first formulation and it is wrong in a way
        # that fails silently. ssd_twinmos_2TB here has 254 GB free of 1907 GB,
        # so a 20%-of-capacity reserve (381 GB) exceeds free space and yields
        # zero usable bytes -- the TEST ENVIRONMENT lab would be permanently
        # unplaceable with no visible reason, even though 254 GB is ample for
        # the redo logs of a 50 GB VM.
        #
        # Free-relative also matches what an operator means by the setting:
        # "never consume more than 80% of the remaining space". Filling a lab's
        # cache datastore stalls the redo logs of every VM already booted in
        # it, so the headroom still matters -- it is just measured against what
        # is actually available.
        $usable = [Math]::Max([int64]0, [int64]($free * (1.0 - ($reservePct / 100.0))))

        # The absolute health of the datastore is a separate signal and must not
        # be lost just because placement now proceeds: surface it so a
        # genuinely nearly-full cache is visible on the Labs page.
        $freePct = if ($cap -gt 0) { [Math]::Round(($free / [double]$cap) * 100.0, 1) } else { $null }
        if ($null -ne $freePct -and $freePct -lt 15) {
            [void]$reasons2.Add(("cache datastore {0} is {1}% free" -f $r['cache_datastore'], $freePct))
        }

        # A dynamic lab that someone's own SureBackup jobs also use: their
        # networks change with every machine this tool verifies there.
        $dynLab = ([int](Get-SbaOrElse $r['dynamic_networks'] 0) -eq 1)
        $sj = [string](Get-SbaOrElse $r['shared_jobs'] '')
        if ($dynLab -and $sj) {
            [void]$reasons2.Add(("also used by SureBackup {0} {1}. This tool rewrites the lab's networks for each machine it verifies; take the lab out of service here to keep it for those jobs" -f $(if ($sj.Contains(',')) { 'jobs' } else { 'job' }), $sj))
        }

        [object[]]$nets = @()
        try { $nj = [string](Get-SbaOrElse $r['networks_json'] ''); if ($nj) { $nets = @(ConvertFrom-Json -InputObject $nj) } } catch { $nets = @() }

        $nz = { param($v) if ($null -eq $v -or $v -is [DBNull]) { $null } else { [int64]$v } }
        $thr = & $nz $r['host_cpu_threads']; if (-not $thr) { $thr = & $nz $r['host_cpu_cores'] }
        $hm  = & $nz $r['host_mem_mib']
        $capV = & $nz $r['cap_vcpu']; $capM = & $nz $r['cap_memory_mib']
        $autoV = $(if ($thr -gt 0) { [int]$thr } else { $null })
        $autoM = $(if ($hm -gt 0) { [int64][Math]::Floor($hm * $ceilPct / 100.0) } else { $null })
        # The lab's resource pool can bound it further: vSphere's own ceiling
        # on the pool (its limit, or what its parent allows) holds for every
        # machine in it together, whatever the host has free.
        $poolMax = & $nz $r['rp_mem_max_mib']
        $poolNarrows = [bool]($poolMax -gt 0 -and ($null -eq $autoM -or $poolMax -lt $autoM))
        if ($poolNarrows) { $autoM = [int64]$poolMax }
        $pool = [pscustomobject]@{
            Name              = [string](Get-SbaOrElse $r['rp_name'] '')
            Known             = [bool]($r['rp_stats_utc'] -and $r['rp_stats_utc'] -isnot [DBNull])
            MemLimitMib       = (& $nz $r['rp_mem_limit_mib'])
            MemReservationMib = (& $nz $r['rp_mem_reservation_mib'])
            MemExpandable     = [bool]((& $nz $r['rp_mem_expandable']) -ne 0)
            MemShares         = [string](Get-SbaOrElse $r['rp_mem_shares'] '')
            CpuLimitMhz       = (& $nz $r['rp_cpu_limit_mhz'])
            CpuReservationMhz = (& $nz $r['rp_cpu_reservation_mhz'])
            CpuExpandable     = [bool]((& $nz $r['rp_cpu_expandable']) -ne 0)
            CpuShares         = [string](Get-SbaOrElse $r['rp_cpu_shares'] '')
            MemMaxMib         = $poolMax
            Narrows           = $poolNarrows
            StatsUtc          = [string](Get-SbaOrElse $r['rp_stats_utc'] '')
        }
        $pick = { param($a, $b, $fallback) $c = @(@($a, $b) | Where-Object { $null -ne $_ }); if ($c.Count) { ($c | Measure-Object -Minimum).Minimum } else { $fallback } }
        $sz = [pscustomobject]@{
            Vcpu = [int](& $pick $capV $autoV 8); MemMib = [int64](& $pick $capM $autoM 16384)
            CapVcpu = $capV; CapMemMib = $capM; AutoVcpu = $autoV; AutoMemMib = $autoM; Threads = $thr
            Source = $(if ($autoV -or $autoM) { 'host' } elseif ($capV -or $capM) { 'cap' } else { 'fallback' })
        }
        $obj = [pscustomobject]@{
            Id                 = [int]$r['id']
            VbrLabId           = [string]$r['vbr_lab_id']
            Name               = [string]$r['name']
            LabType            = [string]$r['lab_type']
            EsxiHost           = [string]$r['esxi_host']
            VCenter            = [string](Get-SbaOrElse $r['vcenter'] '')
            EsxiState          = $state
            CacheDatastore     = [string]$r['cache_datastore']
            CacheFreeBytes     = $free
            CacheCapacityBytes = $cap
            CacheUsableBytes   = $usable
            CacheReservePct    = $reservePct
            CacheFreePct       = $freePct
            ProxyAppliance     = [string]$r['proxy_appliance']
            MasqueradeNet      = [string]$r['masquerade_net']
            # Always a list: a $( ) around a one-item array hands back the item
            # itself, and the page then got an object where it expects a list.
            Networks           = $nets
            SbJobId            = [string]$r['sb_job_id']
            SbJobName          = [string]$r['sb_job_name']
            ConfigError        = $cfgErr
            IsEnabled          = ([int](Get-SbaOrElse $r['is_enabled'] 0) -eq 1)
            # Why, by whom and when it was taken out of service (optional).
            DisabledReason     = $offWhy
            DisabledBy         = $(try { [string](Get-SbaOrElse $r['disabled_by'] '') } catch { '' })
            DisabledUtc        = $(try { [string](Get-SbaOrElse $r['disabled_utc'] '') } catch { '' })
            # Back in service by itself on this local date (YYYY-MM-DD), '' = not set.
            OffUntil           = $(try { [string](Get-SbaOrElse $r['off_until'] '') } catch { '' })
            # Out of service for sandboxes too, not only for runs.
            SandboxOff         = $(try { [int](Get-SbaOrElse $r['sandbox_off'] 0) -eq 1 -and [int](Get-SbaOrElse $r['is_enabled'] 1) -ne 1 } catch { $false })
            IsPresent          = ([int](Get-SbaOrElse $r['is_present'] 0) -eq 1)
            # The network mapping is rewritten for each machine (schema 9).
            DynamicNetworks    = $dynLab
            SharedJobs         = $sj
            # The operator's optional ceiling on machines per run; $null = none.
            MaxVmsPerRun       = $(if ($r['cap_vms_per_run'] -and $r['cap_vms_per_run'] -isnot [DBNull]) { [int]$r['cap_vms_per_run'] } else { $null })
            # The largest single machine this lab may take (it verifies one at
            # a time). Sized from its host -- a machine can have at most as many
            # vCPU as the host has logical CPUs, and at most the memory under
            # the host ceiling -- then narrowed by the operator's own cap, if
            # one is set. Without host data and without a cap, the old fixed
            # 8 vCPU / 16 GiB stand in, and SizingSource says so.
            BudgetVcpu         = $sz.Vcpu
            BudgetMemoryMib    = $sz.MemMib
            CapVcpu            = $sz.CapVcpu
            CapMemoryMib       = $sz.CapMemMib
            AutoVcpu           = $sz.AutoVcpu
            AutoMemoryMib      = $sz.AutoMemMib
            SizingSource       = $sz.Source
            HostMemCeilingPct  = $ceilPct
            HostThreads        = $sz.Threads
            # The lab's vSphere resource pool, as read at the last refresh.
            Pool               = $pool
            # The host's load at the last refresh (Update-SbaLabTelemetry), for
            # the bench. $null where vCenter could not say.
            HostCpuPct         = $(if ($r['host_cpu_pct'] -is [DBNull]) { $null } else { [double]$r['host_cpu_pct'] })
            HostMemPct         = $(if ($r['host_mem_pct'] -is [DBNull]) { $null } else { [double]$r['host_mem_pct'] })
            HostCores          = [int](Get-SbaOrElse $r['host_cpu_cores'] 0)
            HostMemMib         = [int64](Get-SbaOrElse $r['host_mem_mib'] 0)
            HostCpuModel       = [string](Get-SbaOrElse $r['host_cpu_model'] '')
            HostStatsUtc       = [string](Get-SbaOrElse $r['host_stats_utc'] '')
            # The host's cluster ('' standalone, $null not read yet) and its
            # port groups ($null not read yet), for the Lab selection settings.
            HostCluster        = $(try { if ($null -eq $r['host_cluster'] -or $r['host_cluster'] -is [DBNull]) { $null } else { [string]$r['host_cluster'] } } catch { $null })
            # The datacenter of the lab's host ('' not read yet).
            HostDatacenter     = $(try { [string](Get-SbaOrElse $r['host_datacenter'] '') } catch { '' })
            HostNetworks       = $(try { $hj = $r['host_networks_json']; if ($hj -is [DBNull] -or -not $hj) { $null } else { ,@(ConvertFrom-Json -InputObject ([string]$hj)) } } catch { $null })
            # The sandbox holding the lab now, or $null.
            Sandbox            = $sandbox
            IsEligible         = ($reasons.Count -eq 0)
            IneligibleReasons  = $reasons.ToArray()
            # Of those, what is wrong with the lab itself and is not seen in
            # Veeam: an alert of its own (lab.unfit).
            UnfitReasons       = $unfit.ToArray()
            Warnings           = $reasons2.ToArray()
        }
        if ($EligibleOnly -and -not $obj.IsEligible) { continue }
        [void]$out.Add($obj)
    }
    return $out.ToArray()
}

function Get-SbaLabActivity {
    <#
    .SYNOPSIS
        What each lab has been doing: now, lately, and its last machines.
    .DESCRIPTION
        For the Virtual Labs page only -- placement never reads it. Keyed by
        lab id. "Now" is the machine a live run has booted there and the ones
        still queued behind it; "Recent" the last machines it verified, newest
        first; the figures cover the last 30 days.
    #>
    [CmdletBinding()]
    param([int]$Days = 30, [int]$Recent = 10)
    $since = (Get-Date).ToUniversalTime().AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $act = @{}
    $get = { param($id) if (-not $act.ContainsKey($id)) { $act[$id] = [pscustomobject]@{ Tests = 0; Passed = 0; Warned = 0; Failed = 0; AvgMinutes = $null; LastUsedUtc = $null; Now = $null; Queued = 0; RunTotal = 0; RunDone = 0; Recent = [System.Collections.Generic.List[object]]::new() } }; $act[$id] }
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT lab_id, COUNT(*) AS n, SUM(result = 'Success') AS ok, SUM(result = 'Warning') AS warn, SUM(result = 'Failed') AS bad,
       AVG(duration_sec) AS avgsec, MAX(COALESCE(ended_utc, started_utc)) AS lastused
FROM run_vm WHERE lab_id IS NOT NULL AND started_utc >= @s AND result IN ('Success', 'Warning', 'Failed')
GROUP BY lab_id;
'@ -Params @{ s = $since })) {
        $a = & $get ([int]$r['lab_id'])
        $a.Tests = [int]$r['n']; $a.Passed = [int]$r['ok']; $a.Warned = [int]$r['warn']; $a.Failed = [int]$r['bad']
        $a.AvgMinutes = $(if ($null -ne $r['avgsec'] -and $r['avgsec'] -isnot [DBNull]) { [Math]::Round([double]$r['avgsec'] / 60.0, 1) } else { $null })
        $a.LastUsedUtc = [string]$r['lastused']
    }
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.lab_id, v.name, rv.result, COALESCE(rv.ended_utc, rv.started_utc) AS at, rv.duration_sec, rv.error_message
FROM run_vm rv JOIN vm v ON v.id = rv.vm_id
WHERE rv.lab_id IS NOT NULL AND rv.result IN ('Success', 'Warning', 'Failed')
ORDER BY rv.id DESC LIMIT 400;
'@)) {
        $a = & $get ([int]$r['lab_id'])
        if ($a.Recent.Count -ge $Recent) { continue }
        [void]$a.Recent.Add([pscustomobject]@{ Name = [string]$r['name']; Result = [string]$r['result']; AtUtc = [string]$r['at']; DurationSec = $(if ($r['duration_sec'] -is [DBNull]) { $null } else { [int]$r['duration_sec'] }); Error = [string]$r['error_message'] })
    }
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.id, rv.lab_id, v.name, rv.state, rv.result, rv.started_utc
FROM run_vm rv JOIN run r ON r.id = rv.run_id JOIN vm v ON v.id = rv.vm_id
WHERE r.status = 'running' AND rv.lab_id IS NOT NULL
ORDER BY rv.id;
'@)) {
        $a = & $get ([int]$r['lab_id'])
        # The live run's share of this lab: how far through it is.
        $a.RunTotal++
        $res = [string]$r['result']
        if ($res -and $res -ne 'NotRunning') { $a.RunDone++; continue }
        # Handed to Veeam and booting or under test: Pending, Starting,
        # Started, whatever Veeam's session reports -- anything past Planned.
        if ([string]$r['state'] -ne 'Planned' -and -not $a.Now) {
            # What is happening to it this minute -- the lab being set up for
            # it, or one of Veeam's steps -- from its timeline.
            $stepNow = $null
            try { $tl = @(Get-SbaRunVmTimeline -RunVmId ([int]$r['id'])); if ($tl.Count) { $stepNow = $tl[$tl.Count - 1] } } catch {}
            $a.Now = [pscustomobject]@{ Name = [string]$r['name']; StartedUtc = [string]$r['started_utc']; State = [string]$r['state']
                                        Step = $(if ($stepNow) { [string]$stepNow.Label } else { $null })
                                        StepSinceUtc = $(if ($stepNow) { [string]$stepNow.StartUtc } else { $null }) }
        }
        elseif ([string]$r['state'] -eq 'Planned') { $a.Queued++ }
    }
    return $act
}

function Get-SbaLabHistory {
    <#
    .SYNOPSIS
        One lab's history for the Virtual Labs page: its host's load, its
        cache, and every machine it verified in the period.
    .DESCRIPTION
        Raw sessions rather than finished figures: the page draws several
        views from the same rows (per day, per hour of the week, per machine,
        by cause of failure) and in the viewer's own time zone, which only the
        browser knows. The host series is averaged into buckets sized to the
        period -- 5 minutes for a day, up to one day for a year -- so a
        year's chart is a few hundred points, not a hundred thousand.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$LabId, [ValidateRange(1, 400)][int]$Days = 30)
    $l = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM lab WHERE id = @id;' -Params @{ id = $LabId })
    if (-not $l.Count) { return $null }
    $l = $l[0]
    $now  = [DateTime]::UtcNow
    $from = $now.AddDays(-$Days)
    $iso  = { param($d) $d.ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $num  = { param($v) if ($null -eq $v -or $v -is [DBNull]) { $null } else { [Math]::Round([double]$v, 1) } }

    $bucket = if ($Days -le 1) { 300 } elseif ($Days -le 7) { 1800 } elseif ($Days -le 31) { 7200 } else { 86400 }
    $vc = [string](Get-SbaOrElse $l['vcenter'] ''); $mo = [string](Get-SbaOrElse $l['host_moref'] '')
    $hostSeries = @()
    if ($vc -and $mo) {
        $hostSeries = @(foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT CAST(strftime('%s', at_utc) AS INTEGER) / @b AS k,
       AVG(cpu_pct) AS c, MAX(cpu_pct) AS cx, AVG(mem_pct) AS m, MAX(mem_pct) AS mx
FROM   host_sample
WHERE  vcenter = @v AND host_moref = @m AND at_utc >= @f
GROUP  BY k ORDER BY k;
'@ -Params @{ b = $bucket; v = $vc; m = $mo; f = (& $iso $from) })) {
            [pscustomobject]@{
                T = (& $iso ([DateTimeOffset]::FromUnixTimeSeconds([int64]$r['k'] * $bucket).UtcDateTime))
                Cpu = (& $num $r['c']); CpuMax = (& $num $r['cx']); Mem = (& $num $r['m']); MemMax = (& $num $r['mx'])
            }
        })
    }

    # Cache: every sample for a month or less, one per day beyond that.
    $cacheSql = if ($Days -le 31) {
        'SELECT at_utc AS t, free_bytes AS f, capacity_bytes AS c FROM lab_cache_sample WHERE lab_id = @id AND at_utc >= @f ORDER BY at_utc;'
    } else {
        "SELECT MAX(at_utc) AS t, free_bytes AS f, capacity_bytes AS c FROM lab_cache_sample WHERE lab_id = @id AND at_utc >= @f GROUP BY substr(at_utc, 1, 10) ORDER BY t;"
    }
    $cache = @(foreach ($r in @(Invoke-SbaDbQuery -Sql $cacheSql -Params @{ id = $LabId; f = $from.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') })) {
        [pscustomobject]@{ T = [string]$r['t']; Free = [int64](Get-SbaOrElse $r['f'] 0); Cap = [int64](Get-SbaOrElse $r['c'] 0) }
    })

    $sessions = @(foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.started_utc, rv.ended_utc, rv.duration_sec, rv.result, rv.heartbeat, rv.ping, rv.test_script,
       rv.validation, rv.error_message, rv.run_id, v.id AS vm_id, v.name, v.cpu_count, v.memory_mib
FROM   run_vm rv JOIN vm v ON v.id = rv.vm_id
WHERE  rv.lab_id = @id AND rv.started_utc >= @f AND rv.result IN ('Success', 'Warning', 'Failed', 'NotVerified')
ORDER  BY rv.started_utc;
'@ -Params @{ id = $LabId; f = $from.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') })) {
        [pscustomobject]@{
            Start = [string]$r['started_utc']; End = [string](Get-SbaOrElse $r['ended_utc'] '')
            Dur = $(if ($r['duration_sec'] -is [DBNull]) { $null } else { [int]$r['duration_sec'] })
            Result = [string]$r['result']; Hb = [string]$r['heartbeat']; Ping = [string]$r['ping']
            App = [string]$r['test_script']; Disk = [string]$r['validation']; Err = [string]$r['error_message']
            RunId = [int]$r['run_id']; VmId = [int]$r['vm_id']; Vm = [string]$r['name']
            Vcpu = $(if ($r['cpu_count'] -is [DBNull]) { $null } else { [int]$r['cpu_count'] })
            MemMib = $(if ($r['memory_mib'] -is [DBNull]) { $null } else { [int]$r['memory_mib'] })
        }
    })

    $hostKnown = [bool]($vc -and $mo)
    return [pscustomobject]@{
        LabId = $LabId; Days = $Days; FromUtc = (& $iso $from); BucketSec = $bucket
        Host = [pscustomobject]@{
            Known = $hostKnown; Name = [string]$l['esxi_host']; Model = [string](Get-SbaOrElse $l['host_cpu_model'] '')
            Cores = [int](Get-SbaOrElse $l['host_cpu_cores'] 0); MemMib = [int64](Get-SbaOrElse $l['host_mem_mib'] 0)
            CpuPct = (& $num $l['host_cpu_pct']); MemPct = (& $num $l['host_mem_pct']); AtUtc = [string](Get-SbaOrElse $l['host_stats_utc'] '')
        }
        HostSeries = $hostSeries
        Cache      = $cache
        Sessions   = $sessions
    }
}

function Get-SbaVms {
    <#
    .SYNOPSIS
        VM rows with verification history joined in, filtered by population.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('all','eligible','unprotected','infrastructure','stale','excluded','neverVerified','failed')]
        [string]$Scope = 'all',
        [string]$Search,
        # The caller decides how many rows it can hold, because the caller is
        # the one that has to say "showing the first N" when it hits the wall.
        # Silently returning 1000 of an estate's 3000 machines, with a count
        # underneath reading "1000 rows", was a lie the console could not see.
        [int]$Limit = 1000
    )
    $where = New-Object System.Collections.Generic.List[string]
    switch ($Scope) {
        'eligible'       { [void]$where.Add('v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0') }
        'unprotected'    { [void]$where.Add('v.is_present = 1 AND v.backup_object_id IS NULL AND v.is_infrastructure = 0') }
        'infrastructure' { [void]$where.Add('v.is_present = 1 AND v.is_infrastructure = 1') }
        # Infrastructure excluded here as well: a machine this tool published
        # into a lab is absent from vCenter the moment the session ends, and
        # listing it as a stale machine of the operator's is how the Stale tab
        # filled up with our own leftovers.
        'stale'          { [void]$where.Add('v.is_present = 0 AND v.is_infrastructure = 0') }
        'excluded'       { [void]$where.Add('v.is_excluded = 1') }
        'neverVerified'  { [void]$where.Add('v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0 AND ver.verify_count IS NULL') }
        'failed'         { [void]$where.Add("last.result = 'Failed'") }
    }
    $params = @{}
    if ($Search) {
        # vCenter included: on a multi-site estate "show me everything from the
        # DR vCenter" is the first question an operator asks, and the name and
        # MoRef alone cannot answer it.
        [void]$where.Add('(v.name LIKE @q OR v.moref LIKE @q OR v.backup_job_name LIKE @q OR v.repository_name LIKE @q OR v.vcenter LIKE @q OR v.vc_host LIKE @q OR v.vc_cluster LIKE @q OR v.vc_folder LIKE @q OR v.vc_tags LIKE @q)')
        $params['q'] = '%' + $Search + '%'
    }
    # The columns the console reads, named, rather than v.*. The list is the
    # payload of the busiest page on the console and every row of it becomes
    # an object in the browser; backup and job ids, the job object path and
    # the per-machine test script JSON were carried on every row and read by
    # nothing. Anything that needs one of those asks for that machine.
    $sql = @'
SELECT v.id, v.vcenter, v.moref, v.name, v.dns_name, v.guest_os, v.vc_host, v.vc_cluster, v.vc_folder, v.vc_tags, v.test_vcenter,
       v.cpu_count, v.memory_mib, v.power_state, v.provisioned_bytes,
       v.backup_job_name, v.repository_name, v.rp_spread, v.restore_points, v.latest_rp_utc,
       v.restorable, v.restorable_reason, v.is_infrastructure,
       v.role, v.is_excluded, v.exclude_reason, v.test_overrides,
       COALESCE(v.test_frequency, 'normal') AS test_frequency, COALESCE(v.freq_own, 0) AS freq_own,
       v.is_present, v.first_seen_utc, v.last_seen_utc,
       ver.verify_count, ver.last_verified_date, ver.success_count, ver.warning_count, ver.failed_count, ver.avg_duration_sec,
       last.result AS last_result, COALESCE(last.boot_only, 0) AS last_boot_only, last.run_date AS last_run_date, last.duration_sec AS last_duration_sec,
       last.restore_point_utc AS last_rp_utc, last.backup_job_name AS last_backup_job,
       (SELECT rvr.repository_name FROM run_vm rvr WHERE rvr.run_id = last.run_id AND rvr.vm_id = v.id LIMIT 1) AS last_repository,
       l.name AS last_lab_name,
       -- The machines started with this one, by name in boot-list order,
       -- for the row's chip and the Tests window ("DC01,APP01").
       (SELECT group_concat(name, ',') FROM (
            SELECT dv.name FROM vm_dependency d JOIN vm dv ON dv.id = d.depends_on_vm_id
            WHERE d.vm_id = v.id ORDER BY d.position)) AS depends_on,
       -- The last five outcomes, newest first ("Success,Failed,..."), for
       -- the list's result strip: one red among greens and a machine that
       -- keeps failing are different stories the single last result hides.
       (SELECT group_concat(result, ',') FROM (
            SELECT result FROM run_vm
            WHERE vm_id = v.id AND result IN ('Success', 'Warning', 'Failed')
            ORDER BY id DESC LIMIT 5)) AS recent_results,
       (SELECT CASE WHEN a.result = 'NotVerified' THEN a.error_message END FROM run_vm a
         WHERE a.vm_id = v.id AND a.result IN ('Success','Warning','Failed','NotVerified')
         ORDER BY a.id DESC LIMIT 1) AS blocked_reason
FROM   vm v
LEFT JOIN v_vm_verification ver ON ver.vm_id = v.id
LEFT JOIN v_vm_last_result  last ON last.vm_id = v.id
LEFT JOIN lab l ON l.id = last.lab_id
'@
    if ($where.Count) { $sql += "`nWHERE " + ($where -join ' AND ') }
    $sql += "`nORDER BY v.name COLLATE NOCASE`nLIMIT $Limit;"
    $rows = @(Invoke-SbaDbQuery -Sql $sql -Params $params)

    # Where each machine stands against its test frequency (22/11/2026), from
    # the same rule the pool draws by: due_by while its period has not proven
    # it, next_due_by once it has, and overdue with the day it was due by.
    $due = @{}
    try { foreach ($d in @(Get-SbaVmDue)) { $due[[int]$d.VmId] = $d } }
    catch { Write-SbaLogWarn -Component 'Inventory' -Message 'Due dates could not be read' -Context @{ error = $_.Exception.Message } }
    $depths = @{}
    try { $depths = Get-SbaVmDepths }
    catch { Write-SbaLogWarn -Component 'Inventory' -Message 'How far the verifications went could not be read' -Context @{ error = $_.Exception.Message } }
    foreach ($r in $rows) {
        $dp = $depths[[int]$r['id']]
        $r['depth']       = $(if ($dp) { $dp.Depth } else { '' })
        $r['depth_why']   = $(if ($dp) { $dp.Why } else { '' })
        $r['depth_tests'] = $(if ($dp) { $dp.Tests } else { '' })
        $r['depth_extra'] = $(if ($dp) { $dp.Extra } else { '' })
        $d = $due[[int]$r['id']]
        $r['due_by']      = $(if ($d -and -not $d.Verified) { $d.DueBy } else { $null })
        $r['next_due_by'] = $(if ($d) { $d.NextDueBy } else { $null })
        $r['overdue']     = $(if ($d) { [bool]$d.Overdue } else { $false })
        $r['was_due_by']  = $(if ($d) { $d.WasDueBy } else { $null })
    }
    return $rows
}

function Set-SbaVmExclusionBulk {
    <#
    .SYNOPSIS
        Excludes or re-includes any number of machines in one transaction.
    .DESCRIPTION
        Exclusion is a decision about a POPULATION -- every test box, every
        machine belonging to one retired application, everything in a backup
        job that is being decommissioned -- and it was only ever expressible
        one machine at a time, one round trip each, on a console that answers
        one request at a time. Forty machines meant forty confirmations.

        One statement over many parameter sets, so the whole change is one
        transaction: either the operator's intent lands or none of it does,
        and a half-applied exclusion can never leave the rotation sweeping a
        population the operator believed was out.

        Re-including CLEARS the reason rather than leaving it behind. A
        machine that reads 'excluded_reason: decommissioned' while being swept
        every cycle is a contradiction the console would show forever.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][int[]]$VmId,
        [Parameter(Mandatory)][bool]$Excluded,
        [string]$Reason
    )
    $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($ids.Count -eq 0) { return 0 }

    # NULL on the way back in, never ''. The column is read as "is there a
    # reason", and an empty string answers yes.
    $r = $(if ($Excluded -and $Reason) { $Reason } else { $null })
    $sets = @($ids | ForEach-Object { @{ e = [int]$Excluded; r = $r; id = [int]$_ } })
    return (Invoke-SbaDbBatch -Sql 'UPDATE vm SET is_excluded = @e, exclude_reason = @r WHERE id = @id;' `
                -ParamSets $sets)
}

function Set-SbaVmFrequency {
    <#
    .SYNOPSIS
        How often any number of machines are verified: often (More often) |
        normal (Standard) | paused (Not verified), in one transaction.
    .DESCRIPTION
        Paused is Pause verification (is_excluded), with its reason; any other
        choice resumes the machine and clears the reason, as Resume does.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][int[]]$VmId,
        [Parameter(Mandatory)][ValidateSet('often', 'normal', 'paused', 'inherit')][string]$Frequency,
        [string]$Reason
    )
    $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($ids.Count -eq 0) { return 0 }
    if ($Frequency -eq 'paused') {
        return (Set-SbaVmExclusionBulk -VmId $ids -Excluded $true -Reason $Reason)
    }
    # 'inherit' (22/11/2026): the machine follows its folder and tag rules
    # again ("As above"), and is resumed like any other choice.
    if ($Frequency -eq 'inherit') {
        $n = Invoke-SbaDbBatch -Sql 'UPDATE vm SET freq_own = 0, is_excluded = 0, exclude_reason = NULL WHERE id = @id;' `
                -ParamSets @($ids | ForEach-Object { @{ id = [int]$_ } })
        [void](Update-SbaVmInheritedFrequency -VmId $ids)
        return $n
    }
    $sets = @($ids | ForEach-Object { @{ id = [int]$_; f = $Frequency } })
    return (Invoke-SbaDbBatch -Sql 'UPDATE vm SET test_frequency = @f, freq_own = 1, is_excluded = 0, exclude_reason = NULL WHERE id = @id;' `
                -ParamSets $sets)
}

function Update-SbaVmInheritedFrequency {
    <#
    .SYNOPSIS
        Writes, for every machine without a frequency of its own, the one its
        folder and tag rules give it (else Normal). Returns how many changed.
    .DESCRIPTION
        The order is that of the test settings (Get-SbaVmGroupTests): its
        tags first by name, then its folders deepest first. Written into
        vm.test_frequency so the pool, the quota and the report read one
        column, as for a machine's own choice. Run when the rules are saved,
        after every inventory refresh (a machine may have moved folder or
        changed tags) and when a machine is set back to "As above". A paused
        machine is left paused; it takes the rule's frequency for when it is
        resumed.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([int[]]$VmId)
    $rules = Get-SbaTestGroupRules
    $hasRule = $false
    foreach ($k in @($rules.Keys)) { if ($rules[$k].Contains('rotation.frequency')) { $hasRule = $true; break } }
    $where = 'is_present = 1 AND COALESCE(freq_own, 0) = 0'
    $prm = @{}
    if ($VmId) {
        $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
        if (-not $ids.Count) { return 0 }
        $names = for ($i = 0; $i -lt $ids.Count; $i++) { $prm[('v{0}' -f $i)] = [int]$ids[$i]; '@v{0}' -f $i }
        $where += ' AND id IN (' + ($names -join ',') + ')'
    }
    # No rule says how often: everything without its own choice is Normal.
    # The common case, and the whole of an install that never set a rule.
    if (-not $hasRule) {
        return [int](Invoke-SbaDbNonQuery -Sql ("UPDATE vm SET test_frequency = 'normal' WHERE $where AND COALESCE(test_frequency, 'normal') <> 'normal';") -Params $prm)
    }
    $by = @{ often = @(); normal = @() }
    foreach ($r in @(Invoke-SbaDbQuery -Sql ("SELECT id, vcenter, vc_folder, vc_tags, COALESCE(test_frequency, 'normal') AS f FROM vm WHERE $where;") -Params $prm)) {
        $fo = $(if ($r['vc_folder'] -is [DBNull]) { $null } else { [string]$r['vc_folder'] })
        $tg = $(if ($r['vc_tags'] -is [DBNull]) { $null } else { [string]$r['vc_tags'] })
        $g = Get-SbaVmGroupTests -VCenter ([string]$r['vcenter']) -Folder $fo -Tags $tg -Rules $rules
        $want = $(if ($g.Values.Contains('rotation.frequency') -and [string]$g.Values['rotation.frequency'] -eq 'often') { 'often' } else { 'normal' })
        if ($want -ne [string]$r['f']) { $by[$want] += [int]$r['id'] }
    }
    $n = 0
    foreach ($f in @('often', 'normal')) {
        if (-not $by[$f].Count) { continue }
        $sets = @($by[$f] | ForEach-Object { @{ id = [int]$_; f = $f } })
        $n += [int](Invoke-SbaDbBatch -Sql 'UPDATE vm SET test_frequency = @f WHERE id = @id;' -ParamSets $sets)
    }
    return $n
}

function Set-SbaVmExclusion {
    <#
    .SYNOPSIS
        One machine, in the shape the single-row action uses.
    .DESCRIPTION
        Delegates to Set-SbaVmExclusionBulk so the row action and the bulk
        action cannot drift about what excluding a machine means -- which
        column is written, and whether the reason survives re-inclusion.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$VmId,
        [Parameter(Mandatory)][bool]$Excluded,
        [string]$Reason
    )
    return (Set-SbaVmExclusionBulk -VmId @($VmId) -Excluded $Excluded -Reason $Reason)
}

# Veeam's VBRSureBackupRole values, in the order the console lists them.
$script:SbaVmRoles = @(
    'DNSServer', 'GlobalCatalog', 'MailServer', 'SQLServer', 'WebServer',
    'DomainControllerAuthoritative', 'DomainControllerNonAuthoritative', 'VBO'
)

function ConvertTo-SbaVmRoleList {
    <#
    .SYNOPSIS
        A machine's roles as a clean array, from whatever shape they came in.
    .DESCRIPTION
        A machine can carry several roles -- a domain controller is usually
        also the DNS server and a global catalog -- and New-VBRSureBackupVM
        takes -Role as an array (VBRSureBackupRole[], checked on VBR 13).
        They are stored comma-separated in vm.role, so a value written before
        this, a single role, reads back unchanged.

        Unknown names are dropped, duplicates removed, and the result is in
        the console's canonical order so the same set is always the same
        string. Authoritative and non-authoritative restore of a domain
        controller are opposite instructions for one machine; asking for both
        is refused rather than guessed at.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()]$Role)
    $want = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($r in @($Role)) {
        foreach ($p in ([string]$r -split '[,;]')) { $t = $p.Trim(); if ($t) { [void]$want.Add($t) } }
    }
    $out = @($script:SbaVmRoles | Where-Object { $want.Contains($_) })
    if ($out -contains 'DomainControllerAuthoritative' -and $out -contains 'DomainControllerNonAuthoritative') {
        throw 'A domain controller is restored either authoritatively or non-authoritatively, not both. Choose one.'
    }
    return , $out
}

# region Per-machine test settings --------------------------------------------

<#
    The Test Profile is the estate's default. A machine can override any of
    these, one by one: a guest that boots slowly gets more time without every
    other machine waiting longer, a Linux box without VMware Tools skips the
    heartbeat, a critical server gets a malware scan the rest do not.

    Stored as JSON in vm.test_overrides, only the keys that differ; NULL means
    "the profile, entirely". The same rules check the profile itself, so an
    override can never hold a value the profile page would refuse.
#>
$script:SbaTestKeys = [ordered]@{
    'test.heartbeat'               = @{ Type = 'bool'; Label = 'Heartbeat test' }
    'test.ping'                    = @{ Type = 'bool'; Label = 'Ping test' }
    'test.disableWindowsFirewall'  = @{ Type = 'bool'; Label = 'Turn off Windows Firewall in the lab' }
    'test.allocatedMemoryPct'      = @{ Type = 'int';  Label = 'Memory';                         Min = 10; Max = 100;  Unit = '%' }
    'test.maxBootTimeSec'          = @{ Type = 'int';  Label = 'Maximum boot time';              Min = 60; Max = 7200; Unit = 's' }
    'test.appInitTimeoutSec'       = @{ Type = 'int';  Label = 'Application initialization time'; Min = 10; Max = 3600; Unit = 's' }
    'verify.diskContentValidation' = @{ Type = 'bool'; Label = 'Disk integrity' }
    'verify.malwareScan'           = @{ Type = 'bool'; Label = 'Malware scan' }
    'verify.yaraScan'              = @{ Type = 'bool'; Label = 'YARA scan' }
    'verify.yaraRule'              = @{ Type = 'text'; Label = 'YARA rule file'; Pattern = '^[\w.\- ]{1,120}\.(yara|yar)$' }
    # 1.7.0: the account Veeam runs the application test as, by its id in
    # Veeam's Credentials Manager ('' = Veeam's own service account). Without
    # one, the SQL Server checker reaches the lab copy and is refused
    # ("OpenSCManager FAILED 5: Access is denied"). The password stays in VBR.
    'test.appCredential'           = @{ Type = 'credential'; Label = 'Application test account' }
}

function Test-SbaNamedLikeDc {
    <#
    .SYNOPSIS
        True for a name a domain controller usually has: dc1, DC_DR01,
        PDC01-x, ABCDEFDC01-x. Nothing is asked of vCenter or Veeam.
    .DESCRIPTION
        "dc" opens the name, alone or with digits, or ends one of its parts
        with digits. Not "dc" as a part of its own further in (010-dc-prod-01)
        nor inside a word (DCARCHIVE, APPDCAPI01): there it is mostly a
        datacenter. The console has the same pattern (looksDc in app.js).
    #>
    [OutputType([bool])]
    param([AllowEmptyString()][AllowNull()][string]$Name)
    return [bool]([string]$Name -match '(?i)^(p|b|ro|ad)?dc\d{0,3}([-_. (]|$)|dc\d{1,3}([-_. (]|$)')
}

function Get-SbaTestSettingKeys {
    <#
    .SYNOPSIS
        The settings a machine may override, with their rules.
    #>
    [CmdletBinding()]
    param()
    return $script:SbaTestKeys
}

function ConvertTo-SbaTestSettingValue {
    <#
    .SYNOPSIS
        Checks one test setting and returns it in its stored type. Throws a
        sentence an operator can act on when it cannot be used.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, [AllowNull()]$Value)
    $rule = $script:SbaTestKeys[$Key]
    if (-not $rule) { throw ('{0} is not a test setting.' -f $Key) }
    switch ($rule.Type) {
        'bool' {
            if ($Value -is [bool]) { return $Value }
            $s = ([string]$Value).Trim().ToLowerInvariant()
            if ($s -in @('true', '1', 'on', 'yes'))  { return $true }
            if ($s -in @('false', '0', 'off', 'no')) { return $false }
            throw ('{0} must be on or off.' -f $rule.Label)
        }
        'int' {
            $n = 0
            $txt = [string]$Value
            if ($Value -is [double] -or $Value -is [decimal]) { if ([math]::Floor([double]$Value) -ne [double]$Value) { $txt = 'x' } else { $txt = [string][int64]$Value } }
            if (-not [int]::TryParse($txt, [ref]$n) -or $n -lt $rule.Min -or $n -gt $rule.Max) {
                throw ('{0} must be a whole number from {1} to {2}{3}.' -f $rule.Label, $rule.Min, $rule.Max, $(if ($rule.Unit -eq 's') { ' seconds' } elseif ($rule.Unit) { ' ' + $rule.Unit } else { '' }))
            }
            return $n
        }
        'text' {
            $s = ([string]$Value).Trim()
            if ($s -eq '') { return '' }
            if ($s -notmatch $rule.Pattern) { throw ('{0} must be a file name ending in .yara or .yar, as it appears in the Veeam YARA rules folder.' -f $rule.Label) }
            return $s
        }
        'credential' {
            # An id from Veeam's Credentials Manager, or '' for Veeam's own
            # service account. Whether it still exists is checked when the
            # machine is prepared, since an account can be removed in VBR.
            $s = ([string]$Value).Trim()
            if ($s -eq '') { return '' }
            $g = [guid]::Empty
            if (-not [guid]::TryParse($s, [ref]$g)) { throw ('{0} must be one of the accounts in Veeam''s Credentials Manager.' -f $rule.Label) }
            return $g.ToString()
        }
    }
}

function Get-SbaVmTestOverrides {
    <#
    .SYNOPSIS
        A machine's own test settings, as a hashtable; empty for none.
    .DESCRIPTION
        Unknown keys and values that no longer pass the rules are dropped,
        not trusted: a hand-edited row, or one written by a version with
        other limits, must not reach Veeam.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId, [string]$Json)
    if (-not $PSBoundParameters.ContainsKey('Json')) {
        $Json = [string](Invoke-SbaDbScalar -Sql 'SELECT test_overrides FROM vm WHERE id = @id;' -Params @{ id = $VmId })
    }
    $out = [ordered]@{}
    if (-not $Json -or $Json -eq 'null') { return $out }
    $o = $null
    try { $o = $Json | ConvertFrom-Json -AsHashtable } catch { return $out }
    if ($o -isnot [System.Collections.IDictionary]) { return $out }
    foreach ($k in $script:SbaTestKeys.Keys) {
        if (-not $o.Contains($k) -or $null -eq $o[$k]) { continue }
        try { $out[$k] = ConvertTo-SbaTestSettingValue -Key $k -Value $o[$k] } catch {}
    }
    return $out
}

# ---- rules for folders and tags (07/11/2026) ---------------------------------
# tests.groupRules: rule key -> the test settings it sets, as a machine's own
# would. "folder:<folder key>" covers the folder and its subfolders (the
# deepest folder that sets a value wins); "tag:<category>:<tag>" covers the
# machines that carry the tag (the first tag by name wins). Per setting, a
# machine's own value beats its tags, its tags beat its folders, and its
# folders beat the Test Profile.

function ConvertTo-SbaTestGroupRules {
    <#
    .SYNOPSIS
        tests.groupRules checked and in stored types; throws every reason.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param($Value)
    $out = @{}
    if ($null -eq $Value) { return $out }
    $src = @{}
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in @($Value.Keys)) { $src[[string]$k] = $Value[$k] } }
    else { foreach ($p in @($Value.PSObject.Properties)) { $src[[string]$p.Name] = $p.Value } }
    $why = [System.Collections.Generic.List[string]]::new()
    foreach ($k0 in @($src.Keys)) {
        $k = ([string]$k0).Trim().ToLowerInvariant()
        if ($k -notmatch '^(folder:[^|]+\|.+|tag:[^:]*:.+)$') { [void]$why.Add(('Not a folder or a tag: {0}' -f $k0)); continue }
        $in = @{}
        $v = $src[$k0]
        if ($v -is [System.Collections.IDictionary]) { foreach ($x in @($v.Keys)) { $in[[string]$x] = $v[$x] } }
        elseif ($null -ne $v) { foreach ($p in @($v.PSObject.Properties)) { $in[$p.Name] = $p.Value } }
        $keep = [ordered]@{}
        foreach ($tk in $script:SbaTestKeys.Keys) {
            if (-not $in.ContainsKey($tk) -or $null -eq $in[$tk]) { continue }
            try { $keep[$tk] = ConvertTo-SbaTestSettingValue -Key $tk -Value $in[$tk] } catch { [void]$why.Add($_.Exception.Message.TrimEnd('.')) }
        }
        # How often its machines are verified (22/11/2026): a rule, not a
        # test setting. Paused is not a rule: it holds one machine back,
        # with a reason.
        if ($in.ContainsKey('rotation.frequency') -and $null -ne $in['rotation.frequency']) {
            $fv = ([string]$in['rotation.frequency']).Trim().ToLowerInvariant()
            if ($fv -in @('often', 'normal')) { $keep['rotation.frequency'] = $fv }
            # Less often was dropped on 23/11/2026: a rule saved with it, read
            # back, is Standard, as its machines are.
            elseif ($fv -eq 'seldom') { $keep['rotation.frequency'] = 'normal' }
            else { [void]$why.Add(('How often must be often or normal, not {0}' -f $in['rotation.frequency'])) }
        }
        foreach ($x in @($in.Keys)) { if ($x -ne 'rotation.frequency' -and -not $script:SbaTestKeys.Contains($x)) { [void]$why.Add(('{0} is not a test setting' -f $x)) } }
        if ($keep.Count) { $out[$k] = $keep }
    }
    if ($why.Count) { throw ((@($why | Select-Object -Unique) -join '; ') + '.') }
    return $out
}

function Get-SbaTestGroupRules {
    <#
    .SYNOPSIS
        tests.groupRules as stored; a value that no longer passes is dropped.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param($Value)
    if (-not $PSBoundParameters.ContainsKey('Value')) { $Value = Get-SbaSetting -Key 'tests.groupRules' }
    $out = @{}
    if ($null -eq $Value) { return $out }
    $src = @{}
    if ($Value -is [System.Collections.IDictionary]) { foreach ($k in @($Value.Keys)) { $src[[string]$k] = $Value[$k] } }
    else { foreach ($p in @($Value.PSObject.Properties)) { $src[[string]$p.Name] = $p.Value } }
    foreach ($k0 in @($src.Keys)) {
        $one = @{}; $one[[string]$k0] = $src[$k0]
        try { $r = ConvertTo-SbaTestGroupRules -Value $one; foreach ($k in $r.Keys) { $out[$k] = $r[$k] } } catch {}
    }
    return $out
}

function Get-SbaVmGroupTests {
    <#
    .SYNOPSIS
        The test settings a machine takes from its tags and folders:
        @{ Values = key -> value; From = key -> 'tag x' | 'folder a / b' }.
    #>
    [CmdletBinding()]
    param([int]$VmId, [string]$VCenter, $Folder, $Tags, [hashtable]$Rules)
    $vals = [ordered]@{}; $from = [ordered]@{}
    if (-not $PSBoundParameters.ContainsKey('Rules')) { $Rules = Get-SbaTestGroupRules }
    if (-not $Rules -or -not $Rules.Count) { return @{ Values = $vals; From = $from } }
    if (-not $PSBoundParameters.ContainsKey('VCenter') -and $VmId) {
        $row = @(Invoke-SbaDbQuery -Sql 'SELECT vcenter, vc_folder, vc_tags FROM vm WHERE id = @id;' -Params @{ id = $VmId })
        if (-not $row.Count) { return @{ Values = $vals; From = $from } }
        $VCenter = [string]$row[0]['vcenter']
        $Folder = $(if ($row[0]['vc_folder'] -is [DBNull]) { $null } else { [string]$row[0]['vc_folder'] })
        $Tags = $(if ($row[0]['vc_tags'] -is [DBNull]) { $null } else { [string]$row[0]['vc_tags'] })
    }
    $order = New-Object System.Collections.Generic.List[object]
    foreach ($tk in (Get-SbaVmTagKeys -Tags $Tags)) { [void]$order.Add(@{ Key = 'tag:' + $tk; Text = 'tag ' + ($tk -replace '^:', '') }) }
    $path = @()
    if ($Folder -is [string]) { try { $path = @(ConvertFrom-Json -InputObject $Folder) } catch { $path = @() } }
    elseif ($null -ne $Folder) { $path = @($Folder) }
    for ($n = $path.Count; $n -ge 1; $n--) {
        $fk = Get-SbaFolderKey -VCenter ([string]$VCenter).Trim().ToLowerInvariant() -Path @($path[0..($n - 1)])
        if ($fk) { [void]$order.Add(@{ Key = 'folder:' + $fk; Text = 'folder ' + (@($path[0..($n - 1)]) -join ' / ') }) }
    }
    foreach ($o in $order) {
        if (-not $Rules.ContainsKey($o.Key)) { continue }
        $r = $Rules[$o.Key]
        foreach ($k in @($r.Keys)) { if (-not $vals.Contains($k)) { $vals[$k] = $r[$k]; $from[$k] = $o.Text } }
    }
    return @{ Values = $vals; From = $from }
}

function Get-SbaVmTestSettings {
    <#
    .SYNOPSIS
        The profile, the machine's overrides, and what a run will actually use.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId)
    $profile = [ordered]@{}
    foreach ($k in $script:SbaTestKeys.Keys) {
        $v = Get-SbaSetting -Key $k
        try { $profile[$k] = ConvertTo-SbaTestSettingValue -Key $k -Value $v } catch { $profile[$k] = $v }
    }
    $over = Get-SbaVmTestOverrides -VmId $VmId
    $grp = Get-SbaVmGroupTests -VmId $VmId
    $eff = [ordered]@{}
    foreach ($k in $script:SbaTestKeys.Keys) { $eff[$k] = $(if ($over.Contains($k)) { $over[$k] } elseif ($grp.Values.Contains($k)) { $grp.Values[$k] } else { $profile[$k] }) }
    return [pscustomobject]@{ VmId = $VmId; Profile = $profile; Overrides = $over; Group = $grp.Values; GroupFrom = $grp.From; Effective = $eff }
}

# How far a verification went (25/11/2026). "Verified" alone hides that one
# machine's backup was only seen to start and another's application answered.
# Depth is the furthest test that PASSED: a warning is not a pass, as in the
# steps of a run.

function Get-SbaTestDepth {
    <#
    .SYNOPSIS
        How far a passed verification (a run_vm row) went: 'app' (its
        application test passed), 'net' (it answered a ping), 'hb' (VMware
        Tools answered) or 'boot' (only its start was seen). '' when the row
        did not pass.
    #>
    [OutputType([string])]
    param($Row)
    $v = { param($k) try { $x = $Row[$k]; if ($x -is [DBNull]) { '' } else { [string]$x } } catch { '' } }
    if ((& $v 'result') -notin @('Success', 'Warning')) { return '' }
    if ((& $v 'test_script') -eq 'Success') { return 'app' }
    if ((& $v 'ping') -eq 'Success') { return 'net' }
    if ((& $v 'heartbeat') -eq 'Success') { return 'hb' }
    return 'boot'
}

function Get-SbaVmDepths {
    <#
    .SYNOPSIS
        For every machine in rotation with a passed verification: how far its
        last one went and what stopped it there. VM id -> Depth, Why, Tests
        ('heartbeat,ping,application' results) and Extra.
    .DESCRIPTION
        Why is '' at the application test, else:
          norole      no role, so there is no application test
          appnot      it has a role, and its application test did not pass
          pingnot     the ping ran and did not pass (a warning)
          poweredoff  off in production, booted without network (as recorded)
          alloff      heartbeat and ping are off and it has no role
          pingoff     the ping test is off: its own, its tag's or folder's, or
                      the profile's
          next        the ping test is on now; it was not run then
    #>
    [CmdletBinding()]
    param()
    $out = @{}
    $rules = $null; try { $rules = Get-SbaTestGroupRules } catch {}
    $hasRules = [bool]($rules -and $rules.Count)
    $pPing = [bool](Get-SbaSetting -Key 'test.ping'); $pHb = [bool](Get-SbaSetting -Key 'test.heartbeat')
    # The rules of a place and a set of tags are the same for every machine
    # there, and machines with the same own settings share them: each worked
    # out once. The dashboard asks for this on every load, and an estate can
    # be thousands of machines.
    $ruleOf = @{}; $overOf = @{}
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT v.id, COALESCE(v.vcenter, '') AS vcenter, TRIM(COALESCE(v.role, '')) AS role, COALESCE(v.test_overrides, '') AS ovr,
       COALESCE(v.vc_folder, '') AS folder, COALESCE(v.vc_tags, '') AS tags,
       COALESCE(p.heartbeat, '') AS hb, COALESCE(p.ping, '') AS pi, COALESCE(p.test_script, '') AS ap,
       COALESCE(p.validation, '') AS va, COALESCE(p.virus_scan, '') AS vs, COALESCE(p.yara_scan, '') AS ya,
       CASE WHEN p.network_note LIKE 'No network%' THEN 1 ELSE 0 END AS nonet
FROM   vm v
JOIN   run_vm p ON p.id = (
        SELECT x.id FROM run_vm x JOIN run xr ON xr.id = x.run_id
        WHERE  x.vm_id = v.id AND x.result IN ('Success','Warning')
        ORDER  BY xr.run_date DESC, x.id DESC LIMIT 1)
WHERE  v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0;
'@)) {
        $id = [int]$r['id']; $hb = [string]$r['hb']; $pi = [string]$r['pi']; $ap = [string]$r['ap']; $role = [string]$r['role']
        # The same order as Get-SbaTestDepth, on a row known to have passed.
        $depth = $(if ($ap -eq 'Success') { 'app' } elseif ($pi -eq 'Success') { 'net' } elseif ($hb -eq 'Success') { 'hb' } else { 'boot' })
        $why = ''
        if ($depth -eq 'net') { $why = $(if ($role) { 'appnot' } else { 'norole' }) }
        elseif ($depth -ne 'app') {
            if ($pi -eq 'Warning' -or $pi -eq 'Failed') { $why = 'pingnot' }
            elseif ([int]$r['nonet'] -eq 1) { $why = 'poweredoff' }
            else {
                # What a run would test now: its own setting, then its tags and
                # folders, then the profile.
                $ping = $pPing; $beat = $pHb
                if ($hasRules) {
                    $key = [string]$r['vcenter'] + "`n" + [string]$r['folder'] + "`n" + [string]$r['tags']
                    if (-not $ruleOf.ContainsKey($key)) {
                        $ruleOf[$key] = (Get-SbaVmGroupTests -VCenter ([string]$r['vcenter']) -Folder ([string]$r['folder']) -Tags ([string]$r['tags']) -Rules $rules).Values
                    }
                    $g = $ruleOf[$key]
                    if ($g.Contains('test.ping')) { $ping = [bool]$g['test.ping'] }
                    if ($g.Contains('test.heartbeat')) { $beat = [bool]$g['test.heartbeat'] }
                }
                $oj = [string]$r['ovr']
                if ($oj) {
                    if (-not $overOf.ContainsKey($oj)) { $overOf[$oj] = Get-SbaVmTestOverrides -VmId $id -Json $oj }
                    $o = $overOf[$oj]
                    if ($o.Contains('test.ping')) { $ping = [bool]$o['test.ping'] }
                    if ($o.Contains('test.heartbeat')) { $beat = [bool]$o['test.heartbeat'] }
                }
                $why = $(if ($ping) { 'next' } elseif (-not $role -and -not $beat) { 'alloff' } else { 'pingoff' })
            }
        }
        $ex = $(if ([string]$r['va'] -eq 'Success') { 'disk' } else { '' })
        if ([string]$r['vs'] -eq 'Success') { $ex += $(if ($ex) { ',' }) + 'malware' }
        if ([string]$r['ya'] -eq 'Success') { $ex += $(if ($ex) { ',' }) + 'yara' }
        $out[$id] = [pscustomobject]@{ Depth = $depth; Why = $why; Tests = $hb + ',' + $pi + ',' + $ap; Extra = $ex }
    }
    return $out
}

function Get-SbaVmMemoryNeedMib {
    <#
    .SYNOPSIS
        The memory a machine actually takes in a lab: its configured memory
        times the "allocated memory" the run gives it -- its own setting if it
        has one, else the Test Profile's.
    .DESCRIPTION
        Placement used to compare the FULL configured memory with a lab's
        limit, so a 32 GiB machine that the profile starts at 50 % -- 16 GiB --
        was refused by a 16 GiB lab it fits. -OverridesJson lets a caller that
        already has the vm row (the alerts, which look at every machine) skip
        one query per machine.
    #>
    [CmdletBinding()]
    [OutputType([int64])]
    param(
        [Parameter(Mandatory)][int64]$MemoryMib,
        [Parameter(Mandatory)][int]$VmId,
        [string]$OverridesJson,
        [int]$ProfilePct
    )
    if (-not $ProfilePct) { $ProfilePct = [int](Get-SbaSetting -Key 'test.allocatedMemoryPct') }
    $over = if ($PSBoundParameters.ContainsKey('OverridesJson')) { Get-SbaVmTestOverrides -VmId $VmId -Json $OverridesJson } else { Get-SbaVmTestOverrides -VmId $VmId }
    $pct = if ($over.Contains('test.allocatedMemoryPct')) { [int]$over['test.allocatedMemoryPct'] } else { $ProfilePct }
    if (-not $over.Contains('test.allocatedMemoryPct')) {
        $g = (Get-SbaVmGroupTests -VmId $VmId).Values
        if ($g.Contains('test.allocatedMemoryPct')) { $pct = [int]$g['test.allocatedMemoryPct'] }
    }
    if ($pct -lt 1 -or $pct -gt 100) { $pct = 100 }
    return [int64][Math]::Ceiling($MemoryMib * $pct / 100.0)
}

function Set-SbaVmTestOverrides {
    <#
    .SYNOPSIS
        Replaces a machine's own test settings. A key set to $null is not
        stored: the machine follows the profile for it, including when the
        profile changes later. A key given a value is pinned to it, even one
        that equals today's profile -- "keep the heartbeat on for this one"
        must survive the profile being turned off.
    .DESCRIPTION
        All-or-nothing: one value that fails its rule refuses the whole
        request, with every reason, and nothing is written.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId, $Overrides)
    if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE id = @id;' -Params @{ id = $VmId })) { throw 'That machine is not in the inventory.' }
    $in = @{}
    if ($Overrides -is [System.Collections.IDictionary]) { foreach ($k in $Overrides.Keys) { $in[[string]$k] = $Overrides[$k] } }
    elseif ($null -ne $Overrides) { foreach ($p in $Overrides.PSObject.Properties) { $in[$p.Name] = $p.Value } }
    $keep = [ordered]@{}
    $why = [System.Collections.Generic.List[string]]::new()
    foreach ($k in $in.Keys) {
        if (-not $script:SbaTestKeys.Contains($k)) { [void]$why.Add(('{0} is not a test setting' -f $k)); continue }
        if ($null -eq $in[$k]) { continue }
        try {
            $keep[$k] = ConvertTo-SbaTestSettingValue -Key $k -Value $in[$k]
        } catch { [void]$why.Add($_.Exception.Message.TrimEnd('.')) }
    }
    if ($why.Count) { throw (($why -join '; ') + '.') }
    $ordered = [ordered]@{}
    foreach ($k in $script:SbaTestKeys.Keys) { if ($keep.Contains($k)) { $ordered[$k] = $keep[$k] } }
    $keep = $ordered
    $json = $(if ($keep.Count) { ConvertTo-Json -InputObject $keep -Compress } else { $null })
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE vm SET test_overrides = @j WHERE id = @id;' -Params @{ j = $json; id = $VmId })
    return (Get-SbaVmTestSettings -VmId $VmId)
}

# endregion

function Set-SbaVmRole {
    <#
    .SYNOPSIS
        Sets a machine's roles. Accepts one name, a comma-separated list, or
        an array; an empty value clears them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$VmId,
        [AllowNull()]$Role
    )
    # Reading is lenient (a stored name from an older version is dropped),
    # setting is not: an unknown name used to be dropped silently and the
    # machine's existing roles cleared with it.
    $asked = @(foreach ($r in @($Role)) { foreach ($p in ([string]$r -split '[,;]')) { $t = $p.Trim(); if ($t) { $t } } })
    $unknown = @($asked | Where-Object { $script:SbaVmRoles -notcontains $_ })
    if ($unknown.Count) { throw ('Unknown role: {0}. Known roles: {1}.' -f ($unknown -join ', '), ($script:SbaVmRoles -join ', ')) }
    $list = ConvertTo-SbaVmRoleList -Role $Role
    $v = $(if ($list.Count) { $list -join ',' } else { $null })
    return (Invoke-SbaDbNonQuery -Sql 'UPDATE vm SET role = @r WHERE id = @id;' `
                -Params @{ r = $v; id = $VmId })
}

# endregion

# region Dependency machines ----------------------------------------------------
#
# A machine can name other machines that must be running beside it in the lab:
# the domain controller an Exchange or SQL server authenticates against. They
# go into the same application group, BEFORE it -- Veeam powers a group's
# members on in order and abandons the rest when one fails, so a DC that does
# not come up stops the machine that needs it instead of letting it fail its
# application test for a reason that has nothing to do with its backup.
#
# A dependency is a helper, never a verification: it gets no run_vm row, counts
# toward nothing, and its result is written into the step log of the machine
# it was started for. Chains are followed (Exchange -> App -> DC), loops are
# refused, and a group is capped so one machine cannot drag half the estate
# into a lab.

# The machine under test plus everything started with it.
$script:SbaMaxDependencyGroup = 5

function Get-SbaDependencyOrder {
    <#
    .SYNOPSIS
        Pure: the boot order of the machines Root depends on, deepest first,
        each once; or the loop that makes one impossible.
    .DESCRIPTION
        $Edges maps a vm id to the ids it depends on, in the order the
        operator listed them. Root itself is not in Order. A machine reached
        twice (two servers both needing the same DC) is booted once, at the
        first point it is needed. Cycle is the loop as a path of ids, first
        id repeated at the end, or $null.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Edges,
        [Parameter(Mandatory)][int]$Root
    )
    $order = [System.Collections.Generic.List[int]]::new()
    $done  = [System.Collections.Generic.HashSet[int]]::new()
    $path  = [System.Collections.Generic.List[int]]::new()
    $script:SbaDepCycle = $null

    $visit = $null
    $visit = {
        param([int]$id)
        if ($script:SbaDepCycle) { return }
        if ($done.Contains($id)) { return }
        $at = $path.IndexOf($id)
        if ($at -ge 0) {
            $script:SbaDepCycle = @(@($path)[$at..($path.Count - 1)]) + @($id)
            return
        }
        [void]$path.Add($id)
        foreach ($d in @($Edges[$id])) {
            if ($null -eq $d) { continue }
            & $visit ([int]$d)
            if ($script:SbaDepCycle) { return }
        }
        $path.RemoveAt($path.Count - 1)
        [void]$done.Add($id)
        if ($id -ne $Root) { [void]$order.Add($id) }
    }
    & $visit $Root
    $cycle = $script:SbaDepCycle
    $script:SbaDepCycle = $null
    return [pscustomobject]@{
        Order = $(if ($cycle) { @() } else { @($order) })
        Cycle = $cycle
    }
}

function Get-SbaDependencyEdges {
    # Every edge, as Get-SbaDependencyOrder takes them. The table holds a
    # handful of rows per estate, so reading it whole is cheaper than walking
    # it one query per level.
    [CmdletBinding()]
    param()
    $edges = @{}
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT vm_id, depends_on_vm_id FROM vm_dependency ORDER BY vm_id, position, depends_on_vm_id;')
    foreach ($r in $rows) {
        $k = [int]$r['vm_id']
        if (-not $edges.ContainsKey($k)) { $edges[$k] = [System.Collections.Generic.List[int]]::new() }
        [void]$edges[$k].Add([int]$r['depends_on_vm_id'])
    }
    $out = @{}
    foreach ($k in $edges.Keys) { $out[$k] = @($edges[$k]) }
    return $out
}

function Get-SbaDependencyVmRows {
    # The inventory facts a dependency needs, for a set of ids, keyed by id.
    [CmdletBinding()]
    param([int[]]$VmId)
    $map = @{}
    $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if (-not $ids.Count) { return $map }
    $rows = @(Invoke-SbaDbQuery -Sql (@'
SELECT id, vcenter, moref, name, cpu_count, memory_mib, provisioned_bytes, role,
       is_present, restorable, restorable_reason, latest_rp_id, is_excluded,
       backup_job_id, backup_job_name, repository_name
FROM vm WHERE id IN ({0});
'@ -f (($ids | ForEach-Object { [int]$_ }) -join ',')))
    foreach ($r in $rows) { $map[[int]$r['id']] = $r }
    return $map
}

function Get-SbaDependencyProblem {
    # Pure: why a dependency cannot be booted, as a sentence, or $null.
    # Exclusion is deliberately not one: booting a machine as a helper is not
    # verifying it, and the DC an operator keeps out of the rotation is often
    # exactly the one the others need.
    param($Row, [int]$VmId)
    if (-not $Row) { return ('Machine {0} is no longer in the inventory.' -f $VmId) }
    $n = [string]$Row['name']
    if (-not [int]$Row['is_present']) { return ('{0} is no longer in vCenter.' -f $n) }
    if (-not [int]$Row['restorable'] -or -not [string]$Row['latest_rp_id']) {
        $why = [string]$Row['restorable_reason']
        return ('{0} has no restore point to boot from{1}.' -f $n, $(if ($why) { ' (' + $why.TrimEnd('.') + ')' } else { '' }))
    }
    return $null
}

function Resolve-SbaVmDependencyChain {
    <#
    .SYNOPSIS
        The machines to start before VmId, in boot order, with what stands in
        the way of any of them.
    .DESCRIPTION
        -Proposed replaces VmId's own list for the calculation, so a list can
        be checked before it is saved. Returns Order (inventory rows, deepest
        first), Problems (one sentence per machine that cannot be booted),
        Cycle (names forming a loop, or empty) and TooMany.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$VmId,
        [int[]]$Proposed,
        [hashtable]$Edges
    )
    if (-not $Edges) { $Edges = Get-SbaDependencyEdges }
    if ($PSBoundParameters.ContainsKey('Proposed')) { $Edges = $Edges.Clone(); $Edges[$VmId] = @($Proposed) }
    $res = Get-SbaDependencyOrder -Edges $Edges -Root $VmId
    $rows = Get-SbaDependencyVmRows -VmId (@($res.Order) + @($res.Cycle | Where-Object { $_ }) + @($VmId))
    $nameOf = { param($i) if ($rows.ContainsKey([int]$i)) { [string]$rows[[int]$i]['name'] } else { "#$i" } }

    $order = @(foreach ($i in $res.Order) { if ($rows.ContainsKey([int]$i)) { $rows[[int]$i] } })
    $problems = @(foreach ($i in $res.Order) {
        $p = Get-SbaDependencyProblem -Row $rows[[int]$i] -VmId $i
        if ($p) { [pscustomobject]@{ VmId = [int]$i; Name = (& $nameOf $i); Text = $p } }
    })
    return [pscustomobject]@{
        Order    = $order
        Problems = $problems
        Cycle    = @(foreach ($i in @($res.Cycle | Where-Object { $null -ne $_ })) { & $nameOf $i })
        TooMany  = ((@($res.Order).Count + 1) -gt $script:SbaMaxDependencyGroup)
    }
}

function Get-SbaDependencyBootRank {
    # Pure: where a machine goes in a boot list, by what it serves. Domain
    # controllers and global catalogs first, then DNS, then everything else;
    # the operator never orders the list by hand.
    param([string]$Role)
    $r = [string]$Role
    if ($r -match 'DomainController|GlobalCatalog') { return 0 }
    if ($r -match 'DNSServer') { return 1 }
    if ($r -match 'SQLServer') { return 2 }
    return 3
}

function Get-SbaDependencySuggestions {
    <#
    .SYNOPSIS
        The machines most likely to be needed beside VmId, best first, so the
        operator picks with one click instead of searching.
    .DESCRIPTION
        A candidate serves the directory: it carries a domain controller,
        global catalog or DNS role, is named like one (dc01, ad-02, dns1),
        or is already started with other machines. Same vCenter and same
        datacenter rank higher. Machines this one is already started with,
        machines that depend on it (a loop), infrastructure and machines gone
        from vCenter are left out.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId, [int]$Limit = 6)
    $self = @(Invoke-SbaDbQuery -Sql 'SELECT id, vcenter, vc_folder FROM vm WHERE id = @id;' -Params @{ id = $VmId })
    if (-not $self.Count) { return @() }
    $dcOf = { param($f) try { if ($f) { [string](@(ConvertFrom-Json -InputObject ([string]$f)))[0] } else { '' } } catch { '' } }
    $myVc = [string]$self[0]['vcenter']; $myDc = (& $dcOf $self[0]['vc_folder'])

    # Not offered: what it already has, and anything whose chain reaches it.
    $edges = Get-SbaDependencyEdges
    $skip = [System.Collections.Generic.HashSet[int]]::new()
    [void]$skip.Add($VmId)
    foreach ($d in @($edges[$VmId])) { if ($null -ne $d) { [void]$skip.Add([int]$d) } }
    foreach ($k in @($edges.Keys)) {
        if (@((Get-SbaDependencyOrder -Edges $edges -Root ([int]$k)).Order) -contains $VmId) { [void]$skip.Add([int]$k) }
    }
    $popular = @{}
    foreach ($k in @($edges.Keys)) { foreach ($d in @($edges[$k])) { if ($null -ne $d) { $popular[[int]$d] = 1 + [int]$popular[[int]$d] } } }

    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT id, name, vcenter, vc_folder, role, memory_mib, is_present, restorable, is_excluded
FROM vm WHERE is_present = 1 AND COALESCE(is_infrastructure, 0) = 0;
'@)
    $namePat = '(^|[-_.])(dc|pdc|ad|ads|dns|gc)\d*([-_.]|$)|^dc\d|^ad\d'
    $out = foreach ($r in $rows) {
        $id = [int]$r['id']
        if ($skip.Contains($id)) { continue }
        $role = [string]$r['role']
        $score = 0; $why = ''
        if ($role -match 'DomainController') { $score += 6; $why = 'Domain controller' }
        elseif ($role -match 'GlobalCatalog') { $score += 6; $why = 'Global catalog' }
        elseif ($role -match 'DNSServer') { $score += 5; $why = 'DNS server' }
        elseif ([string]$r['name'] -match $namePat) { $score += 3; $why = 'Named like a directory server' }
        if ($popular.ContainsKey($id)) { $score += 3; if (-not $why) { $why = ('Started with {0} other machine{1}' -f $popular[$id], $(if ($popular[$id] -eq 1) { '' } else { 's' })) } }
        if ($score -eq 0) { continue }
        if ($myVc -and [string]$r['vcenter'] -eq $myVc) { $score += 2 }
        if ($myDc -and (& $dcOf $r['vc_folder']) -eq $myDc) { $score += 1 }
        [pscustomobject]@{ Score = $score; Name = [string]$r['name']; Row = $r; Why = $why }
    }
    return @(@($out) | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'Name' } |
             Select-Object -First $Limit)
}

function Get-SbaVmDependencies {
    <#
    .SYNOPSIS
        A machine's own dependency list, the machines that depend on it, and
        the boot order the lab will use.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId)
    $self = @(Invoke-SbaDbQuery -Sql 'SELECT id, name FROM vm WHERE id = @id;' -Params @{ id = $VmId })
    if (-not $self.Count) { throw 'That machine is not in the inventory.' }
    $shape = {
        param($r)
        [ordered]@{
            id         = [int]$r['id']
            name       = [string]$r['name']
            vcenter    = [string]$r['vcenter']
            role       = [string]$r['role']
            memoryMib  = [int64](Get-SbaOrElse $r['memory_mib'] 0)
            isPresent  = [bool][int](Get-SbaOrElse $r['is_present'] 0)
            restorable = [bool][int](Get-SbaOrElse $r['restorable'] 0)
            isExcluded = [bool][int](Get-SbaOrElse $r['is_excluded'] 0)
        }
    }
    $direct = @(Invoke-SbaDbQuery -Sql @'
SELECT v.id, v.name, v.vcenter, v.role, v.memory_mib, v.is_present, v.restorable, v.is_excluded
FROM vm_dependency d JOIN vm v ON v.id = d.depends_on_vm_id
WHERE d.vm_id = @id ORDER BY d.position, v.name COLLATE NOCASE;
'@ -Params @{ id = $VmId })
    $usedBy = @(Invoke-SbaDbQuery -Sql @'
SELECT v.id, v.name, v.vcenter, v.role, v.memory_mib, v.is_present, v.restorable, v.is_excluded
FROM vm_dependency d JOIN vm v ON v.id = d.vm_id
WHERE d.depends_on_vm_id = @id ORDER BY v.name COLLATE NOCASE;
'@ -Params @{ id = $VmId })
    $chain = Resolve-SbaVmDependencyChain -VmId $VmId
    # What each listed machine brings along itself (an App server's own DC),
    # so the window can say "needs dc1, booted first" on its card.
    $edges = Get-SbaDependencyEdges
    $needsOf = { param($id) $o = Get-SbaDependencyOrder -Edges $edges -Root ([int]$id); $rows = Get-SbaDependencyVmRows -VmId @($o.Order); @(foreach ($i in @($o.Order)) { if ($rows.ContainsKey([int]$i)) { [string]$rows[[int]$i]['name'] } }) }
    $suggested = @(foreach ($s in @(Get-SbaDependencySuggestions -VmId $VmId)) { $o = & $shape $s.Row; $o['why'] = $s.Why; $o['needs'] = @(& $needsOf $o.id); $o })
    return [ordered]@{
        vmId      = $VmId
        dependsOn = @(foreach ($r in $direct) { $o = & $shape $r; $o['needs'] = @(& $needsOf $o.id); $o })
        usedBy    = @(foreach ($r in $usedBy) { & $shape $r })
        suggested = $suggested
        chain     = @(@(foreach ($r in $chain.Order) { [string]$r['name'] }) + @([string]$self[0]['name']))
        problems  = @(foreach ($p in $chain.Problems) { $p.Text })
        maxGroup  = $script:SbaMaxDependencyGroup
    }
}

function Set-SbaVmDependencies {
    <#
    .SYNOPSIS
        Replaces the list of machines started with VmId. An empty list clears
        it.
    .DESCRIPTION
        All-or-nothing, like Set-SbaVmTestOverrides: a machine that does not
        exist, the machine itself, a loop, or a group larger than the cap
        refuses the whole request and nothing is written. The cap is checked
        for every machine whose chain passes through this one, since adding a
        dependency here lengthens theirs as well.

        A dependency that cannot be booted today (no restore point, gone from
        vCenter) is accepted: that can change by tonight, and the run says so
        when it cannot. Get-SbaVmDependencies reports it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$VmId,
        [AllowEmptyCollection()][int[]]$DependsOn = @()
    )
    if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE id = @id;' -Params @{ id = $VmId })) { throw 'That machine is not in the inventory.' }

    $list = [System.Collections.Generic.List[int]]::new()
    foreach ($d in @($DependsOn)) { if (-not $list.Contains([int]$d)) { [void]$list.Add([int]$d) } }
    if ($list.Contains($VmId)) { throw 'A machine cannot depend on itself.' }
    if ($list.Count) {
        $known = Get-SbaDependencyVmRows -VmId @($list)
        $missing = @($list | Where-Object { -not $known.ContainsKey($_) })
        if ($missing.Count) { throw ('Not in the inventory: machine {0}.' -f ($missing -join ', ')) }
        # The boot order is the tool's, not the operator's: directory
        # servers first, then DNS, then the rest, each group in the order
        # picked (Sort-Object -Stable).
        $sorted = @($list | Sort-Object -Stable -Property @{ Expression = { Get-SbaDependencyBootRank -Role ([string]$known[[int]$_]['role']) } })
        $list = [System.Collections.Generic.List[int]]::new()
        foreach ($i in $sorted) { [void]$list.Add([int]$i) }
    }

    $edges = Get-SbaDependencyEdges
    $edges[$VmId] = @($list)
    $res = Resolve-SbaVmDependencyChain -VmId $VmId -Edges $edges
    if (@($res.Cycle).Count) {
        throw ('That would make a loop: {0}. A machine cannot be started before itself.' -f (@($res.Cycle) -join ' -> '))
    }
    # Every chain that now passes through this machine, its own included.
    foreach ($root in @($edges.Keys)) {
        $r = Get-SbaDependencyOrder -Edges $edges -Root ([int]$root)
        # Only the chains this edit touches: an older chain that is already too
        # long must not stop an unrelated machine from being edited.
        if ([int]$root -ne $VmId -and -not (@($r.Order | ForEach-Object { [int]$_ }) -contains $VmId)) { continue }
        if ($r.Cycle) { throw 'That would make a loop between machines that depend on each other.' }
        if ((@($r.Order).Count + 1) -gt $script:SbaMaxDependencyGroup) {
            $n = [string](Invoke-SbaDbScalar -Sql 'SELECT name FROM vm WHERE id = @id;' -Params @{ id = [int]$root })
            throw ('{0} would need {1} machines in the lab at once; at most {2} can be started together.' -f $n, (@($r.Order).Count + 1), $script:SbaMaxDependencyGroup)
        }
    }

    # One statement list, one transaction: the old list is never half
    # replaced. The ids are integers checked above, so they are bound as
    # parameters only for symmetry with the rest of the module.
    $p = @{ v = $VmId; t = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('BEGIN IMMEDIATE;')
    [void]$sb.AppendLine('DELETE FROM vm_dependency WHERE vm_id = @v;')
    for ($i = 0; $i -lt $list.Count; $i++) {
        $p["d$i"] = $list[$i]
        [void]$sb.AppendLine(('INSERT INTO vm_dependency (vm_id, depends_on_vm_id, position, created_utc) VALUES (@v, @d{0}, {0}, @t);' -f $i))
    }
    [void]$sb.AppendLine('COMMIT;')
    [void](Invoke-SbaDbNonQuery -Sql $sb.ToString() -Params $p)
    return (Get-SbaVmDependencies -VmId $VmId)
}

# endregion
