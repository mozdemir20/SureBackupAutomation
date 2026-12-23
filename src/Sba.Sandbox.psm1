#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Sandbox -------------------------------------------------------------
#
# A sandbox is one or more machines booted from their newest backups inside a
# virtual lab and LEFT RUNNING, for somebody to work in: try a patch, look for
# a file, rehearse an upgrade. Asked for by a customer on 05/10/2026.
#
# It is the rotation's machinery with three differences:
#   - every machine of the sandbox goes into ONE application group and one
#     SureBackup job (the one-machine-per-session rule exists so a failure
#     costs one machine; here the machines are meant to see each other);
#   - the job keeps the application group running when it is done
#     (Add-VBRSureBackupJob -KeepApplicationGroupRunning), until it is stopped;
#   - the lab's networks are set up for all of the machines at once.
#
# A sandbox holds its lab until it is stopped: Get-SbaLabs marks the lab and
# the rotation never places a machine there meanwhile. Like a run, a sandbox is
# driven by a detached process (Invoke-SbaSandbox.ps1) that owns the Veeam
# session; the console only writes requests to the database.
#
# endregion

# The ownership marker on this tool's sandbox jobs and groups. Deliberately
# NOT 'Managed by SureBackupAutomation...': the end-of-run cleanup removes
# those, and a sandbox must outlive any run.
$script:SbaSandboxMarker = 'Sandbox managed by SureBackupAutomation'
$script:SbaSandboxActive = @('starting', 'ready', 'stopping')

# --- reading -----------------------------------------------------------------------

function Get-SbaActiveSandboxes {
    <#
    .SYNOPSIS
        Sandbox rows that hold a lab now (starting, ready or stopping).
    #>
    [CmdletBinding()]
    param()
    return @(Invoke-SbaDbQuery -Sql @'
SELECT s.*, l.name AS lab_name FROM sandbox s JOIN lab l ON l.id = s.lab_id
WHERE s.status IN ('starting','ready','stopping') ORDER BY s.id;
'@)
}

function Get-SbaSandboxLabMap {
    <#
    .SYNOPSIS
        Lab id -> a short description of the sandbox holding it, for
        Get-SbaLabs and placement. Never throws: a database without the
        table (an older schema mid-upgrade) simply has no sandboxes.
    #>
    [CmdletBinding()]
    param()
    $map = @{}
    try {
        foreach ($s in @(Get-SbaActiveSandboxes)) {
            $names = @(Invoke-SbaDbQuery -Sql 'SELECT v.name FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id WHERE sv.sandbox_id = @s ORDER BY sv.seq;' -Params @{ s = [int]$s['id'] } | ForEach-Object { [string]$_['name'] })
            $map[[int]$s['lab_id']] = [pscustomobject]@{
                Id         = [int]$s['id']
                Status     = [string]$s['status']
                CreatedBy  = [string]$s['created_by']
                CreatedUtc = [string]$s['created_utc']
                ReadyUtc   = [string]$s['ready_utc']
                Machines   = $names
            }
        }
    } catch {}
    return $map
}

function Get-SbaSandbox {
    <#
    .SYNOPSIS
        One sandbox with its machines and its timeline.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId)
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT s.*, l.name AS lab_name, l.esxi_host AS lab_host, l.proxy_appliance AS lab_proxy FROM sandbox s JOIN lab l ON l.id = s.lab_id WHERE s.id = @id;' -Params @{ id = $SandboxId })
    if (-not $row.Count) { return $null }
    $s = $row[0]
    $vms = @(Invoke-SbaDbQuery -Sql @'
SELECT sv.*, v.name AS vm_name, v.guest_os, v.cpu_count, v.memory_mib, v.role, v.backup_job_name
FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id WHERE sv.sandbox_id = @s ORDER BY sv.seq;
'@ -Params @{ s = $SandboxId })
    $machines = foreach ($v in $vms) {
        [object[]]$addr = @()
        try { $aj = [string](Get-SbaOrElse $v['addresses_json'] ''); if ($aj) { $addr = @(ConvertFrom-Json -InputObject $aj) } } catch {}
        [pscustomobject]@{
            Id = [int]$v['id']; VmId = [int]$v['vm_id']; Name = [string]$v['vm_name']; GuestOs = [string]$v['guest_os']
            CpuCount = $v['cpu_count']; MemoryMib = $v['memory_mib']; BackupJob = [string]$v['backup_job_name']
            RestorePointUtc = [string]$v['restore_point_utc']
            State = [string]$v['state']; Result = [string]$v['result']; Heartbeat = [string]$v['heartbeat']; Ping = [string]$v['ping']
            Addresses = $addr; Error = [string]$v['error_message']
            AccessIp = $(try { [string](Get-SbaOrElse $v['access_ip'] '') } catch { '' })
        }
    }
    [object[]]$nets = @()
    try { $nj = [string](Get-SbaOrElse $s['networks_json'] ''); if ($nj) { $nets = @(ConvertFrom-Json -InputObject $nj) } } catch {}
    $logRows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM sandbox_log WHERE sandbox_id = @s ORDER BY start_utc, source, seq;' -Params @{ s = $SandboxId })
    $steps = @(ConvertTo-SbaStepView -Rows $logRows -VmNames @($machines | ForEach-Object { $_.Name }))
    return [pscustomobject]@{
        Id = [int]$s['id']; LabId = [int]$s['lab_id']; LabName = [string]$s['lab_name']; LabHost = [string]$s['lab_host']
        ProxyAppliance = [string]$s['lab_proxy']
        Status = [string]$s['status']; CreatedBy = [string]$s['created_by']; CreatedUtc = [string]$s['created_utc']
        ReadyUtc = [string]$s['ready_utc']; StopRequestedUtc = [string]$s['stop_requested_utc']; StopRequestedBy = [string]$s['stop_requested_by']
        StoppedUtc = [string]$s['stopped_utc']; JobName = [string]$s['vbr_job_name']
        ProxyIp = [string]$s['proxy_ip']; Networks = $nets; Error = [string]$s['error_message']
        StaticMapped = $(try { [int](Get-SbaOrElse $s['static_mapped'] 0) -eq 1 } catch { $false })
        Machines = @($machines); Steps = $steps
        Active = ($script:SbaSandboxActive -contains [string]$s['status'])
    }
}

function Get-SbaSandboxes {
    <#
    .SYNOPSIS
        Active sandboxes in full, and the last few that ended, in brief.
    #>
    [CmdletBinding()]
    param([int]$Recent = 8)
    $active = @(foreach ($r in @(Get-SbaActiveSandboxes)) { Get-SbaSandbox -SandboxId ([int]$r['id']) })
    $past = @(Invoke-SbaDbQuery -Sql @'
SELECT s.id, s.status, s.created_by, s.created_utc, s.ready_utc, s.stopped_utc, s.error_message, l.name AS lab_name,
       (SELECT group_concat(v.name, ', ') FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id WHERE sv.sandbox_id = s.id) AS machines
FROM sandbox s JOIN lab l ON l.id = s.lab_id
WHERE s.status NOT IN ('starting','ready','stopping') ORDER BY s.id DESC LIMIT @n;
'@ -Params @{ n = $Recent })
    return [pscustomobject]@{ Active = $active; Recent = $past }
}

function Get-SbaSandboxHistory {
    <#
    .SYNOPSIS
        Every sandbox on record, newest first, one line each: for the
        Sandboxes tab of History, its calendar marks and its exports.
    .DESCRIPTION
        Added 20/11/2026. Sandboxes are few (a handful a week at most, kept for
        history.retentionDays), so the whole list is sent and the page filters
        and sorts it; the detail of one comes from Get-SbaSandbox.

        Outcome is the sandbox in one word, from its status and whether it was
        ever ready:
          active  -- starting, ready or stopping now
          ready   -- was ready for use, then stopped
          early   -- stopped before it was ready (by someone, or the console)
          failed  -- could not be started; Error says why
    #>
    [CmdletBinding()]
    param([string]$FromUtc = '', [string]$ToUtc = '')
    $where = @(); $p = @{}
    if ($FromUtc) { $where += 's.created_utc >= @f'; $p.f = $FromUtc }
    if ($ToUtc)   { $where += 's.created_utc < @t';  $p.t = $ToUtc }
    $sql = @'
SELECT s.id, s.status, s.created_by, s.created_utc, s.ready_utc, s.stop_requested_utc, s.stop_requested_by,
       s.stopped_utc, s.error_message, COALESCE(l.name, '(removed lab)') AS lab_name, l.esxi_host AS lab_host,
       (SELECT group_concat(name, char(10)) FROM (SELECT v.name FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id
         WHERE sv.sandbox_id = s.id ORDER BY sv.seq)) AS machines,
       (SELECT COUNT(*) FROM sandbox_vm sv WHERE sv.sandbox_id = s.id) AS n,
       (SELECT COUNT(*) FROM sandbox_vm sv WHERE sv.sandbox_id = s.id AND sv.heartbeat = 'Success') AS hb_ok,
       (SELECT COUNT(*) FROM sandbox_vm sv WHERE sv.sandbox_id = s.id AND sv.ping = 'Success') AS ping_ok,
       (SELECT COUNT(*) FROM sandbox_vm sv WHERE sv.sandbox_id = s.id AND sv.ping = 'Failed') AS ping_failed,
       (SELECT COUNT(*) FROM sandbox_vm sv WHERE sv.sandbox_id = s.id AND COALESCE(sv.access_ip, '') <> '') AS access_n
FROM sandbox s LEFT JOIN lab l ON l.id = s.lab_id
'@ + $(if ($where.Count) { ' WHERE ' + ($where -join ' AND ') } else { '' }) + ' ORDER BY s.created_utc DESC, s.id DESC;'
    $now = [DateTime]::UtcNow
    $secs = { param($a, $b) try { if ($a -and $b) { [int][Math]::Max(0, ([datetime]::Parse([string]$b, $null, 'RoundtripKind').ToUniversalTime() - [datetime]::Parse([string]$a, $null, 'RoundtripKind').ToUniversalTime()).TotalSeconds) } else { $null } } catch { $null } }
    $nowIso = $now.ToString('o')
    return @(foreach ($r in @(Invoke-SbaDbQuery -Sql $sql -Params $p)) {
        $st = [string]$r['status']; $ready = [string](Get-SbaOrElse $r['ready_utc'] ''); $stopped = [string](Get-SbaOrElse $r['stopped_utc'] '')
        $active = $script:SbaSandboxActive -contains $st
        $outcome = if ($active) { 'active' } elseif ($st -eq 'failed') { 'failed' } elseif ($ready) { 'ready' } else { 'early' }
        $names = @(([string](Get-SbaOrElse $r['machines'] '')) -split "`n" | Where-Object { $_ })
        $end = if ($stopped) { $stopped } elseif ($active) { $nowIso } else { '' }
        [pscustomobject]@{
            Id = [int]$r['id']; Status = $st; Outcome = $outcome
            LabName = [string]$r['lab_name']; LabHost = [string](Get-SbaOrElse $r['lab_host'] '')
            CreatedBy = [string](Get-SbaOrElse $r['created_by'] ''); CreatedUtc = [string]$r['created_utc']
            ReadyUtc = $ready; StoppedUtc = $stopped
            StopRequestedBy = [string](Get-SbaOrElse $r['stop_requested_by'] '')
            Error = [string](Get-SbaOrElse $r['error_message'] '')
            Machines = $names; MachineCount = [int]$r['n']
            HeartbeatOk = [int]$r['hb_ok']; PingOk = [int]$r['ping_ok']; PingFailed = [int]$r['ping_failed']; AccessCount = [int]$r['access_n']
            # How long it took to be ready, how long it was up for use, and
            # how long it held the lab in all (to its end, or until now).
            ReadySec = (& $secs $r['created_utc'] $ready)
            UpSec    = $(if ($ready) { & $secs $ready $end } else { $null })
            HeldSec  = (& $secs $r['created_utc'] $end)
        }
    })
}

function Get-SbaSandboxUsage {
    <#
    .SYNOPSIS
        The sandboxes started between two local dates, summed up, for the
        monthly report (20/11/2026). Not a verification: none of it counts
        toward coverage or a pass rate.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To)
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $f = [datetime]::ParseExact($From, 'yyyy-MM-dd', $inv)
    $t = [datetime]::ParseExact($To, 'yyyy-MM-dd', $inv).AddDays(1)
    # The dates are local; created_utc is UTC. Widen by a day each side, then
    # keep exactly the ones whose local start falls in the period.
    $rows = @(Get-SbaSandboxHistory -FromUtc ($f.AddDays(-1).ToString('yyyy-MM-dd')) -ToUtc ($t.AddDays(1).ToString('yyyy-MM-dd')) | Where-Object {
        try { $l = [datetime]::Parse($_.CreatedUtc, $null, 'RoundtripKind').ToLocalTime(); $l -ge $f -and $l -lt $t } catch { $false }
    })
    $up = 0; foreach ($r in $rows) { if ($null -ne $r.UpSec) { $up += [int]$r.UpSec } }
    $held = 0; foreach ($r in $rows) { if ($null -ne $r.HeldSec) { $held += [int]$r.HeldSec } }
    # Summed by hand: Measure-Object gives nothing to read on an empty month.
    $mach = 0; foreach ($r in $rows) { $mach += [int]$r.MachineCount }
    $group = { param($key) @($rows | Group-Object { [string](& $key $_) } | ForEach-Object {
        $u = 0; foreach ($x in $_.Group) { if ($null -ne $x.UpSec) { $u += [int]$x.UpSec } }
        [pscustomobject]@{ Name = $(if ($_.Name) { $_.Name } else { '(unknown)' }); Count = $_.Count; UpSec = $u
                           NotStarted = @($_.Group | Where-Object { $_.Outcome -eq 'failed' }).Count }
    } | Sort-Object @{ e = 'Count'; Descending = $true }, Name) }
    return [pscustomobject]@{
        Rows       = $rows
        Count      = $rows.Count
        Ready      = @($rows | Where-Object { $_.Outcome -in @('ready', 'active') -and $_.ReadyUtc }).Count
        NotStarted = @($rows | Where-Object { $_.Outcome -eq 'failed' }).Count
        Machines   = $mach
        UpSec      = $up
        HeldSec    = $held
        ByLab      = & $group { param($x) $x.LabName }
        ByUser     = & $group { param($x) $x.CreatedBy }
        Days       = @($rows | ForEach-Object { try { [datetime]::Parse($_.CreatedUtc, $null, 'RoundtripKind').ToLocalTime().ToString('yyyy-MM-dd') } catch {} } | Select-Object -Unique)
    }
}

# --- the dialog ---------------------------------------------------------------------

function Get-SbaSandboxOptions {
    <#
    .SYNOPSIS
        What the "Create a sandbox" dialog shows for these machines: each
        machine and its newest restore point, and every lab with whether it
        can take them and why not.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int[]]$VmId)
    $machines = New-Object System.Collections.Generic.List[object]
    $memTotal = [int64]0
    foreach ($id in @($VmId | Select-Object -Unique)) {
        $r = @(Invoke-SbaDbQuery -Sql 'SELECT id, name, vcenter, moref, latest_rp_utc, latest_rp_id, backup_job_name, restore_points, cpu_count, memory_mib, guest_os, power_state, role, is_present FROM vm WHERE id = @id;' -Params @{ id = $id })
        if (-not $r.Count) { continue }
        $v = $r[0]
        $why = $null
        if (-not [string]$v['latest_rp_id'] -or [int](Get-SbaOrElse $v['restore_points'] 0) -le 0) { $why = 'No restore point, so there is nothing to boot.' }
        $mem = [int64](Get-SbaOrElse $v['memory_mib'] 0); $memTotal += $mem
        [void]$machines.Add([pscustomobject]@{
            VmId = [int]$v['id']; Name = [string]$v['name']; VCenter = [string]$v['vcenter']
            RestorePointUtc = [string]$v['latest_rp_utc']; BackupJob = [string]$v['backup_job_name']
            CpuCount = $v['cpu_count']; MemoryMib = $mem; GuestOs = [string]$v['guest_os']; PowerState = [string]$v['power_state']
            Role = [string]$v['role']; Problem = $why
        })
    }

    $sbMap = Get-SbaSandboxLabMap
    $busyLabs = @{}
    try {
        foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT DISTINCT rv.lab_id FROM run_vm rv JOIN run r ON r.id = rv.run_id
WHERE r.status = 'running' AND rv.lab_id IS NOT NULL
  AND (rv.result IS NULL OR rv.result = 'NotRunning') AND COALESCE(rv.state, '') <> 'Skipped';
'@)) { $busyLabs[[int]$r['lab_id']] = $true }
    } catch {}

    $labs = New-Object System.Collections.Generic.List[object]
    foreach ($l in @(Get-SbaLabs)) {
        if (-not $l.IsPresent) { continue }
        $state = 'free'; $why = $null
        $notes = New-Object System.Collections.Generic.List[string]
        if ($sbMap.ContainsKey([int]$l.Id)) {
            $state = 'sandbox'; $sb = $sbMap[[int]$l.Id]
            $why = ('Already running a sandbox ({0}) started by {1}.' -f (($sb.Machines | Select-Object -First 3) -join ', '), $(if ($sb.CreatedBy) { $sb.CreatedBy } else { 'someone' }))
        } elseif ($busyLabs.ContainsKey([int]$l.Id)) {
            $state = 'run'; $why = 'A verification run is using this lab right now.'
        } elseif ($l.LabType -eq 'Simple') {
            $state = 'unsupported'; $why = 'A basic lab maps a single network; the machines'' networks cannot be set up in it. Use an advanced lab.'
        } elseif ($l.LabType -and $l.LabType -notin @('Advanced', 'AdvancedMultiHost')) {
            $state = 'unsupported'; $why = ('{0} labs are not supported. Use an advanced lab.' -f $l.LabType)
        } elseif ($l.ConfigError -or -not $l.EsxiHost -or -not $l.CacheDatastore) {
            $state = 'unsupported'; $why = $(if ($l.ConfigError) { 'VBR cannot describe this lab: ' + $l.ConfigError } else { 'The lab has no ESXi host or cache datastore.' })
        } elseif ($l.EsxiState -and $l.EsxiState -ne 'CONNECTED') {
            $state = 'unsupported'; $why = ('Its ESXi host is {0}.' -f $l.EsxiState)
        } elseif ($l.SandboxOff) {
            $state = 'off'; $why = ('Out of service{0}{1}.' -f $(if ($l.DisabledReason) { ': ' + $l.DisabledReason } else { '' }),
                                    $(if ($l.OffUntil) { ', until ' + ([datetime]::ParseExact($l.OffUntil, 'yyyy-MM-dd', $null)).ToString('dd/MM/yyyy') } else { '' }))
        }
        if (-not $l.IsEnabled -and -not $l.SandboxOff) { [void]$notes.Add('Out of service for verification runs; a sandbox may still use it.') }
        if ($l.SharedJobs) { [void]$notes.Add(('Also used by SureBackup {0}. Its networks will be set up for these machines.' -f $l.SharedJobs)) }
        $memFree = $null
        if ($l.HostMemMib -gt 0 -and $null -ne $l.HostMemPct) {
            $memFree = [int64]([double]$l.HostMemMib * ([Math]::Max(0, $l.HostMemCeilingPct - [double]$l.HostMemPct) / 100.0))
            if ($memTotal -gt 0 -and $memTotal -gt $memFree) {
                [void]$notes.Add(('The machines need {0:N1} GB of memory; the host had {1:N1} GB free under its {2}% ceiling at the last refresh.' -f ($memTotal / 1024.0), ($memFree / 1024.0), $l.HostMemCeilingPct))
            }
        }
        [void]$labs.Add([pscustomobject]@{
            Id = [int]$l.Id; Name = $l.Name; LabType = $l.LabType; EsxiHost = $l.EsxiHost; VCenter = $l.VCenter
            CacheDatastore = $l.CacheDatastore; CacheFreeBytes = $l.CacheFreeBytes; HostMemPct = $l.HostMemPct; HostCpuPct = $l.HostCpuPct
            HostMemFreeMib = $memFree; Networks = $l.Networks
            State = $state; Selectable = ($state -eq 'free'); Reason = $why; Notes = $notes.ToArray()
            InService = $l.IsEnabled
        })
    }
    # Usable labs first, then the rest; by name within each.
    $sorted = @($labs | Sort-Object -Property @{ Expression = { if ($_.Selectable) { 0 } else { 1 } } }, Name)
    return [pscustomobject]@{ Machines = $machines.ToArray(); Labs = $sorted; MemoryMib = $memTotal }
}

# --- starting and stopping -------------------------------------------------------------

function Test-SbaSandboxProcessAlive {
    <#
    .SYNOPSIS
        True when the process driving this sandbox is still running. A PID is
        not proof on its own -- Windows reuses them -- so the command line
        must still be ours.
    #>
    param([int]$SandboxId, $ProcessId)
    if (-not $ProcessId -or $ProcessId -is [DBNull]) { return $false }
    try {
        $p = Get-CimInstance Win32_Process -Filter ('ProcessId={0}' -f [int]$ProcessId) -ErrorAction Stop
        if (-not $p) { return $false }
        $cl = [string]$p.CommandLine
        return ($cl.IndexOf('Invoke-SbaSandbox.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0 -and $cl -match ('-SandboxId\s+{0}\b' -f $SandboxId))
    } catch { return $false }
}

function Start-SbaSandboxProcess {
    <#
    .SYNOPSIS
        Spawns the detached process that drives one sandbox.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, [string]$CorrelationId,
          # From the background task (20/11/2026): created through WMI, so the
          # process is not a child of the task and outlives it whatever the
          # task's settings. Its output goes to the log only.
          [switch]$Detached)
    $hostInfo = Resolve-SbaPowerShellHost
    if (-not $hostInfo.Path) { throw ('No suitable PowerShell host found. {0}' -f ($hostInfo.Warnings -join ' ')) }
    $script = Join-Path (Get-SbaInstallDir) 'Invoke-SbaSandbox.ps1'
    if ($Detached) {
        # WMI does not pass this process's environment on, so a data folder
        # set with SBA_DATA_DIR goes on the command line, or the new process
        # would open the default database instead.
        $dd = [string]$env:SBA_DATA_DIR
        $cl = if ($dd) {
            '"{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$env:SBA_DATA_DIR=''{3}''; & ''{1}'' -SandboxId {2}"' -f $hostInfo.Path, $script, $SandboxId, $dd.Replace("'", "''")
        } else {
            '"{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{1}" -SandboxId {2}' -f $hostInfo.Path, $script, $SandboxId
        }
        $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl; CurrentDirectory = (Get-SbaInstallDir) } -ErrorAction Stop
        if ([int]$res.ReturnValue -ne 0 -or -not $res.ProcessId) { throw ('Windows did not start the sandbox process (Win32_Process.Create returned {0}).' -f $res.ReturnValue) }
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET pid = @p, heartbeat_utc = @t WHERE id = @id;' -Params @{ p = [int]$res.ProcessId; t = (Get-SbaUtcNow); id = $SandboxId })
        Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox process spawned (detached)' -Context @{ sandboxId = $SandboxId; pid = [int]$res.ProcessId }
        return [int]$res.ProcessId
    }
    $stamp  = '{0}-sb{1}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'), $SandboxId
    $outLog = Join-Path (Get-SbaRunlogDir) ('.runlog-{0}.log' -f $stamp)
    $errLog = Join-Path (Get-SbaRunlogDir) ('.runlog-{0}.err' -f $stamp)
    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $script), '-SandboxId', $SandboxId)
    $p = Start-Process -FilePath $hostInfo.Path -ArgumentList $argList -WorkingDirectory (Get-SbaInstallDir) `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog -WindowStyle Hidden -PassThru
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET pid = @p, heartbeat_utc = @t WHERE id = @id;' -Params @{ p = $p.Id; t = (Get-SbaUtcNow); id = $SandboxId })
    Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox process spawned' -Context @{ sandboxId = $SandboxId; pid = $p.Id }
    return $p.Id
}

function New-SbaSandbox {
    <#
    .SYNOPSIS
        Records a sandbox for these machines in this lab and starts the
        process that builds it. Throws, worded for the operator, when it
        cannot be done.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int[]]$VmId,
        [Parameter(Mandatory)][int]$LabId,
        # vmId -> access address (Veeam static IP mapping), optional per machine.
        [hashtable]$AccessIps = @{},
        [string]$By,
        [string]$CorrelationId
    )
    $ids = @($VmId | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    $acc = @{}
    foreach ($k in @($AccessIps.Keys)) {
        $ip = ([string]$AccessIps[$k]).Trim()
        if (-not $ip) { continue }
        $parsed = $null
        $ok = ($ip -match '^\d{1,3}(\.\d{1,3}){3}$' -and [System.Net.IPAddress]::TryParse($ip, [ref]$parsed))
        if (-not $ok -or $ip -match '^(0\.|127\.|255\.|169\.254\.)') { throw ('"{0}" is not an address a machine can be reached at.' -f $ip) }
        if ($acc.Values -contains $ip) { throw ('{0} is given to two machines; each needs its own access address.' -f $ip) }
        $acc[[int]$k] = $ip
    }
    if ($ids.Count -eq 0) { throw 'Pick at least one machine.' }
    if ($ids.Count -gt 9) { throw 'A sandbox holds at most 9 machines.' }
    $opt = Get-SbaSandboxOptions -VmId $ids
    if (@($opt.Machines).Count -ne $ids.Count) { throw 'One of the machines is no longer in the inventory. Refresh the page and try again.' }
    $bad = @($opt.Machines | Where-Object { $_.Problem })
    if ($bad.Count) { throw ('{0}: {1}' -f $bad[0].Name, $bad[0].Problem) }
    $lab = @($opt.Labs | Where-Object { $_.Id -eq $LabId }) | Select-Object -First 1
    if (-not $lab) { throw 'That virtual lab is not available.' }
    if (-not $lab.Selectable) { throw ('{0}: {1}' -f $lab.Name, $lab.Reason) }
    # An access address is claimed on production by the lab's proxy appliance,
    # so one that is already in use takes a real machine off the network
    # (20/11/2026). Refused when another sandbox holds it, when a lab still
    # carries it from a sandbox whose mapping was not removed,
    # or when something answers on it.
    if ($acc.Count) { Assert-SbaSandboxAccessIpsFree -Ips @($acc.Values) -CorrelationId $CorrelationId }

    # Domain controllers first: the others authenticate against them, and an
    # application group boots its members in order.
    $ordered = @($opt.Machines | Sort-Object -Stable -Property @{ Expression = { if ([string]$_.Role -match 'DomainController|DNSServer|GlobalCatalog') { 0 } else { 1 } } })

    $now = Get-SbaUtcNow
    $sid = [int](Invoke-SbaDbScalar -Sql @'
INSERT INTO sandbox (lab_id, status, created_by, created_utc, correlation_id, heartbeat_utc) VALUES (@l, 'starting', @by, @t, @c, @t);
SELECT last_insert_rowid();
'@ -Params @{ l = $LabId; by = $By; t = $now; c = $CorrelationId })
    $sets = New-Object System.Collections.Generic.List[hashtable]
    for ($i = 0; $i -lt $ordered.Count; $i++) {
        [void]$sets.Add(@{ s = $sid; v = [int]$ordered[$i].VmId; q = $i; rp = [string]$ordered[$i].RestorePointUtc
                           a = $(if ($acc.ContainsKey([int]$ordered[$i].VmId)) { $acc[[int]$ordered[$i].VmId] } else { $null }) })
    }
    [void](Invoke-SbaDbBatch -Sql "INSERT INTO sandbox_vm (sandbox_id, vm_id, seq, restore_point_utc, state, access_ip) VALUES (@s, @v, @q, @rp, 'Planned', @a);" -ParamSets $sets.ToArray())
    Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox requested' `
        -Context @{ sandboxId = $sid; lab = $lab.Name; machines = (($ordered | ForEach-Object { $_.Name }) -join ', '); by = $By }
    # Nothing has been done in Veeam yet: a process that cannot be started
    # ends the sandbox here, or the row would hold the lab with nothing to
    # drive it and no way to stop it (20/11/2026).
    try { [void](Start-SbaSandboxProcess -SandboxId $sid -CorrelationId $CorrelationId) }
    catch {
        $why = 'The sandbox process could not be started: ' + $_.Exception.Message
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'failed', error_message = @m, stopped_utc = @t WHERE id = @id;" -Params @{ m = $why; t = (Get-SbaUtcNow); id = $sid })
        Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox process could not be started' -Context @{ sandboxId = $sid; error = $_.Exception.Message }
        throw $why
    }
    return (Get-SbaSandbox -SandboxId $sid)
}

function Assert-SbaSandboxAccessIpsFree {
    <#
    .SYNOPSIS
        Throws, worded for the operator, when an access address is not free.
    .DESCRIPTION
        Free means: no active sandbox has it, no lab still carries it from a
        sandbox whose static mapping could not be removed, and nothing answers
        a ping on it. A host that drops ping can still be missed; the dialog
        says to pick an unused address for that reason.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Ips, [string]$CorrelationId)
    foreach ($ip in $Ips) {
        $held = @(Invoke-SbaDbQuery -Sql @'
SELECT s.id, s.status, l.name AS lab_name, v.name AS vm_name FROM sandbox_vm sv
JOIN sandbox s ON s.id = sv.sandbox_id JOIN vm v ON v.id = sv.vm_id LEFT JOIN lab l ON l.id = s.lab_id
WHERE sv.access_ip = @ip AND (s.status IN ('starting','ready','stopping') OR COALESCE(s.static_mapped, 0) = 1)
ORDER BY s.id DESC LIMIT 1;
'@ -Params @{ ip = $ip })
        if ($held.Count) {
            $h = $held[0]
            if ([string]$h['status'] -in @('starting', 'ready', 'stopping')) {
                throw ('{0} is already the access address of {1} in the sandbox in {2}. Give this machine another one.' -f $ip, $h['vm_name'], $h['lab_name'])
            }
            throw ('{0} is still mapped in lab {1} from an earlier sandbox whose access addresses could not be removed. Remove it under the lab''s static IP mapping in the Veeam console, or give this machine another one.' -f $ip, $h['lab_name'])
        }
        # The inventory keeps no addresses (vm has no IP column), so a
        # machine's address is caught by the ping below.
        $answers = $false
        try { $answers = [bool](Test-Connection -TargetName $ip -Count 1 -TimeoutSeconds 1 -Quiet -ErrorAction Stop) } catch {}
        if ($answers) {
            Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Access address refused: something answers on it' -Context @{ ip = $ip }
            throw ('Something already answers on {0}. An access address must be one nothing uses, or the lab''s proxy appliance takes it from that machine.' -f $ip)
        }
    }
}

function Request-SbaSandboxStop {
    <#
    .SYNOPSIS
        Asks a sandbox to stop. Its process powers the machines off, discards
        their changes and removes the job; when that process is gone (the
        server restarted), a new one is started to do it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, [string]$By, [string]$CorrelationId)
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })
    if (-not $row.Count) { throw 'That sandbox does not exist.' }
    $st = [string]$row[0]['status']
    if ($script:SbaSandboxActive -notcontains $st) { throw 'That sandbox has already stopped.' }
    if (-not [string]$row[0]['stop_requested_utc']) {
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET stop_requested_utc = @t, stop_requested_by = @b WHERE id = @id;' -Params @{ t = (Get-SbaUtcNow); b = $By; id = $SandboxId })
        Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox stop requested' -Context @{ sandboxId = $SandboxId; by = $By }
    }
    if (-not (Test-SbaSandboxProcessAlive -SandboxId $SandboxId -ProcessId $row[0]['pid'])) {
        try { [void](Start-SbaSandboxProcess -SandboxId $SandboxId -CorrelationId $CorrelationId) }
        catch {
            # Nothing was ever created in Veeam: there is nothing to stop, so
            # the sandbox ends here instead of holding its lab for good.
            if (-not [string](Get-SbaOrElse $row[0]['vbr_job_id'] '')) {
                [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopped', stopped_utc = @t, error_message = COALESCE(error_message, @m) WHERE id = @id;" -Params @{
                    t = (Get-SbaUtcNow); m = 'Stopped before anything was started in Veeam.'; id = $SandboxId })
                Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox ended without a process: nothing was started in Veeam' -Context @{ sandboxId = $SandboxId; error = $_.Exception.Message }
                return (Get-SbaSandbox -SandboxId $SandboxId)
            }
            throw ('The process that stops the sandbox could not be started: {0} Stop the job "{1}" in the Veeam console.' -f $_.Exception.Message, [string]$row[0]['vbr_job_name'])
        }
    }
    return (Get-SbaSandbox -SandboxId $SandboxId)
}

$script:SbaSandboxRespawn = @{}

function Confirm-SbaSandboxProcesses {
    <#
    .SYNOPSIS
        Every active sandbox has a process watching it. One whose process is
        gone (the server was restarted) gets a new one, which picks up where
        the old one was -- at most once every two minutes per sandbox.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId,
          # The background task runs every few minutes whether or not anybody
          # has the console open (20/11/2026), so a sandbox left without its
          # process after a restart is picked up even when nobody looks.
          [switch]$Detached)
    foreach ($s in @(Get-SbaActiveSandboxes)) {
        $id = [int]$s['id']
        if (Test-SbaSandboxProcessAlive -SandboxId $id -ProcessId $s['pid']) { continue }
        $last = $script:SbaSandboxRespawn[$id]
        if ($last -and ((Get-Date) - $last).TotalSeconds -lt 120) { continue }
        $script:SbaSandboxRespawn[$id] = Get-Date
        Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox has no process; starting one' -Context @{ sandboxId = $id; status = [string]$s['status']; detached = [bool]$Detached }
        try { [void](Start-SbaSandboxProcess -SandboxId $id -CorrelationId $CorrelationId -Detached:$Detached) } catch {
            Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Could not restart a sandbox''s process' -Context @{ sandboxId = $id; error = $_.Exception.Message }
        }
    }
}

# --- the process's own work -------------------------------------------------------------

function Get-SbaMasqueradeAddress {
    # The address that reaches a machine's copy through the proxy appliance:
    # the masquerade network with the machine's own host part.
    param([string]$Ip, [int]$Prefix, [string]$Masquerade)
    try {
        $mask = ConvertTo-SbaMaskInt -Prefix $Prefix
        $hostPart = [uint32]((ConvertTo-SbaIPv4Int -Ip $Ip) -band ([uint32]4294967295 - $mask))
        $net      = [uint32]((ConvertTo-SbaIPv4Int -Ip $Masquerade) -band $mask)
        return (ConvertFrom-SbaIPv4Int -N ([uint32]($net -bor $hostPart)))
    } catch { return $null }
}

function Get-SbaLabProxyIp {
    <#
    .SYNOPSIS
        The production address of a lab's proxy appliance -- the next hop for
        the "route add" a workstation needs -- or $null.
    .DESCRIPTION
        The appliance has a card on production and one per isolated network,
        and each isolated card holds that network's gateway, which is the
        production gateway's address. VMware Tools' primary address
        (guest.ipAddress) can be any of them: at a customer on 08/10/2026 it
        was the isolated 172.24.1.1, so the route sent the traffic to the
        real gateway and the sandbox could not be reached.

        So, in order: the static address set in the lab (Veeam), else the
        address of the card on the lab's production network (vCenter), else
        the primary address only when it is none of the isolated gateways.
    #>
    param([string]$VbrLabId, [string]$Name, [string]$VcHost, [string[]]$IsolatedGateways = @(), [string]$CorrelationId,
          # The evidence itself instead of the address, unlogged: a run that
          # waits on an appliance that never answers logs it with more beside.
          [switch]$ReturnEvidence)
    # Everything the choice rests on goes to the log, so a sandbox that
    # cannot be reached can be explained from a diagnostic bundle.
    $ev = [ordered]@{ appliance = $Name; isolatedGateways = ($IsolatedGateways -join ', '); productionNetwork = ''; veeamIp = ''; dhcp = $null
                      primary = ''; cards = ''; source = 'none'; result = '' }
    $pick = $null
    if ($VbrLabId) {
        try {
            $cfg = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRViVirtualLabConfiguration' -Parameters @{ Id = $VbrLabId } -AllowFailure `
                        -CorrelationId $CorrelationId -Action { Get-VBRViVirtualLabConfiguration -Id $VbrLabId }
            $pa = $(if ($cfg) { $cfg.ProxyAppliance } else { $null })
            if ($pa) {
                $ev.productionNetwork = [string]$pa.Network
                $ev.veeamIp = [string]$pa.IPAddress
                $ev.dhcp = [bool]$pa.ObtainIpAutomatically
                if (-not $ev.dhcp -and $ev.veeamIp -match '^\d+\.\d+\.\d+\.\d+$') { $pick = $ev.veeamIp; $ev.source = 'static address in the lab' }
            }
        } catch { $ev.veeamError = $_.Exception.Message }
    }
    if (-not $pick -and $Name) {
        try {
            $vm = @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -Query @{ names = [string[]]@($Name) } -CorrelationId $CorrelationId) | Select-Object -First 1
            $g = $(if ($vm) { Invoke-SbaVcVim -VcHost $VcHost -Path ('/VirtualMachine/{0}/guest' -f [string]$vm.vm) -CorrelationId $CorrelationId } else { $null })
            if (-not $vm) { $ev.vcenter = 'appliance VM not found' }
            if ($g) {
                $v4 = { param($list) @($list | Where-Object { [string]$_ -match '^\d+\.\d+\.\d+\.\d+$' -and $IsolatedGateways -notcontains [string]$_ }) | Select-Object -First 1 }
                $cards = @($(if ($g.PSObject.Properties['net']) { @($g.net) } else { @() }) | Where-Object { $_ })
                $ev.primary = $(if ($g.PSObject.Properties['ipAddress']) { [string]$g.ipAddress } else { '' })
                $ev.cards = (@($cards | ForEach-Object {
                    $nn = $(if ($_.PSObject.Properties['network']) { [string]$_.network } else { '?' })
                    $ips = $(if ($_.PSObject.Properties['ipAddress']) { @($_.ipAddress) -join ',' } else { '' })
                    '{0}=[{1}]' -f $nn, $ips }) -join '; ')
                if ($ev.productionNetwork) {
                    foreach ($n in $cards) {
                        if (-not $n.PSObject.Properties['network']) { continue }
                        if (([string]$n.network).ToLowerInvariant() -ne $ev.productionNetwork.ToLowerInvariant()) { continue }
                        $ip = & $v4 @($(if ($n.PSObject.Properties['ipAddress']) { $n.ipAddress } else { @() }))
                        if ($ip) { $pick = [string]$ip; $ev.source = 'card on the production network'; break }
                    }
                }
                if (-not $pick -and $ev.primary) {
                    $ip = & $v4 @($ev.primary)
                    if ($ip) { $pick = [string]$ip; $ev.source = 'primary address (not an isolated gateway)' }
                    else { $ev.source = 'none: the primary address is an isolated gateway' }
                }
            }
        } catch { $ev.vcenterError = $_.Exception.Message }
    }
    $ev.result = [string]$pick
    if ($ReturnEvidence) { return $ev }
    Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Proxy appliance address chosen' -Context $ev
    $script:SbaLastProxyEvidence = $ev
    return $pick
}

$script:SbaLastProxyEvidence = $null

function Invoke-SbaSandboxCycle {
    <#
    .SYNOPSIS
        Builds a sandbox, waits until its machines are up, then watches it
        until somebody stops it. Runs inside Invoke-SbaSandbox.ps1.
    .DESCRIPTION
        Picks up where the sandbox is: a sandbox still 'starting' with no
        session is built from the beginning; one that already has a session
        (the process was restarted) is watched; one asked to stop is stopped.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, [string]$CorrelationId)
    $sb = Get-SbaSandbox -SandboxId $SandboxId
    if (-not $sb) { throw ('Sandbox {0} does not exist.' -f $SandboxId) }
    if (-not $sb.Active) { return $sb.Status }
    # One watcher per sandbox: the console and the background task can both
    # bring one back (20/11/2026). The spawner writes the child's pid first,
    # so a process that finds another live pid there leaves it alone.
    $owner = Invoke-SbaDbScalar -Sql 'SELECT pid FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId }
    if ($owner -and -not ($owner -is [DBNull]) -and [int]$owner -ne $PID -and (Test-SbaSandboxProcessAlive -SandboxId $SandboxId -ProcessId $owner)) {
        Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox already has a process; this one leaves' -Context @{ sandboxId = $SandboxId; pid = [int]$owner }
        return 'watched'
    }
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET pid = @p, heartbeat_utc = @t WHERE id = @id;' -Params @{ p = $PID; t = (Get-SbaUtcNow); id = $SandboxId })

    $log = New-SbaStepLog -SandboxId $SandboxId
    # Steps an earlier process recorded are kept in front of this one's.
    foreach ($r in @(Invoke-SbaDbQuery -Sql "SELECT * FROM sandbox_log WHERE sandbox_id = @s AND source = 'sba' ORDER BY seq;" -Params @{ s = $SandboxId })) {
        [void]$log.Steps.Add([pscustomobject]@{ Phase = [string]$r['phase']; Title = [string]$r['title']; Detail = [string]$r['detail']
            Status = $(if ([string]$r['status'] -eq 'InProgress') { 'Warning' } else { [string]$r['status'] }); Start = [string]$r['start_utc']; End = $(if ($r['end_utc'] -is [DBNull]) { $null } else { [string]$r['end_utc'] }) })
    }
    $labRow = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM lab WHERE id = @id;' -Params @{ id = $sb.LabId })[0]
    $labName = [string]$labRow['name']; $vbrLabId = [string]$labRow['vbr_lab_id']
    $fail = {
        param($why)
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'failed', error_message = @m, stopped_utc = @t WHERE id = @id;" -Params @{ m = $why; t = (Get-SbaUtcNow); id = $SandboxId })
        Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox failed' -Context @{ sandboxId = $SandboxId; error = $why }
        [void](Send-SbaSandboxNotice -SandboxId $SandboxId -Event 'failed' -CorrelationId $CorrelationId)
    }
    $stopWanted = { [bool]([string](Invoke-SbaDbScalar -Sql 'SELECT stop_requested_utc FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })) }

    $row = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })[0]
    $jobId = [string](Get-SbaOrElse $row['vbr_job_id'] '')

    if (-not $jobId) {
        if (& $stopWanted) {
            [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopped', stopped_utc = @t WHERE id = @id;" -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
            Add-SbaStep -Log $log -Phase 'cleanup' -Title 'Cancelled before anything was started' -Detail 'Nothing was booted.'
            return 'stopped'
        }
        try {
            $built = Build-SbaSandbox -Sandbox $sb -Log $log -LabRow $labRow -CorrelationId $CorrelationId
            if ($built -eq '::cancelled') {
                Close-SbaOpenSteps -Log $log
                Add-SbaStep -Log $log -Phase 'cleanup' -Title 'Stopped before the machines were booted' -Detail 'The stop was asked for while the lab was being set up, so no job was started.'
                Clear-SbaSandboxStaticMappings -SandboxId $SandboxId -Log $log -CorrelationId $CorrelationId
                [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopped', stopped_utc = @t WHERE id = @id;" -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
                Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox stopped before it was booted' -Context @{ sandboxId = $SandboxId }
                return 'stopped'
            }
            if ($built) {
                Close-SbaOpenSteps -Log $log
                try { Remove-SbaSandboxVeeamObjects -VbrLabId $vbrLabId -LabName $labName -CorrelationId $CorrelationId | Out-Null } catch {}
                Clear-SbaSandboxStaticMappings -SandboxId $SandboxId -Log $log -CorrelationId $CorrelationId
                & $fail $built
                return 'failed'
            }
        } catch {
            Close-SbaOpenSteps -Log $log
            Add-SbaStep -Log $log -Phase 'prepare' -Title 'The sandbox could not be built' -Detail $_.Exception.Message -Status 'Failed'
            $err = $_.Exception.Message
            try { Remove-SbaSandboxVeeamObjects -VbrLabId $vbrLabId -LabName $labName -CorrelationId $CorrelationId | Out-Null } catch {}
            Clear-SbaSandboxStaticMappings -SandboxId $SandboxId -Log $log -CorrelationId $CorrelationId
            & $fail $err
            return 'failed'
        }
        $row = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })[0]
        $jobId = [string](Get-SbaOrElse $row['vbr_job_id'] '')
    }

    return (Watch-SbaSandbox -SandboxId $SandboxId -Log $log -JobId $jobId -VbrLabId $vbrLabId -LabName $labName -CorrelationId $CorrelationId)
}

function Build-SbaSandbox {
    # Internal: the lab's networks, the group, the job, the start. Returns
    # $null when the job is started, else why it is not.
    param($Sandbox, $Log, $LabRow, [string]$CorrelationId)
    $SandboxId = [int]$Sandbox.Id
    $labName = [string]$LabRow['name']
    $vbrLabId = [string]$LabRow['vbr_lab_id']
    $labVc = [string](Get-SbaOrElse $LabRow['vcenter'] '')
    $hostMo = [string](Get-SbaOrElse $LabRow['host_moref'] '')
    $machines = @($Sandbox.Machines)

    # 1. Every machine's networks, merged: one entry per production network,
    #    each with the default gateway of a machine that sits on it.
    $read = Start-SbaStep -Log $Log -Phase 'prepare' -Title ('Reading the networks of {0}' -f (Format-SbaCount -N $machines.Count -One 'machine'))
    $merged = [ordered]@{}
    $perVm = @{}
    foreach ($m in $machines) {
        $v = @(Invoke-SbaDbQuery -Sql 'SELECT vcenter, moref FROM vm WHERE id = @id;' -Params @{ id = $m.VmId })[0]
        $nets = $null
        try { $nets = Get-SbaVcVmNetworks -MoRef ([string]$v['moref']) -VcHost ([string]$v['vcenter']) -CorrelationId $CorrelationId }
        catch {
            Complete-SbaStep -Log $Log -Step $read -Status 'Failed' -Title ('Could not read the networks of {0}' -f $m.Name) -Detail $_.Exception.Message
            return ('The networks of {0} could not be read from vCenter ({1}).' -f $m.Name, $_.Exception.Message.TrimEnd('.'))
        }
        # The copy boots from the backup: its recorded networks are mapped.
        $moved = Use-SbaBackupNetworks -VmId ([int]$m.VmId) -VmNetworks $nets -Name $m.Name -CorrelationId $CorrelationId
        if ($moved) { Add-SbaStep -Log $Log -Phase 'prepare' -Title ('The backup has {0} on other networks' -f $m.Name) -Detail $moved }
        try {
            $vl = Get-SbaVcNetworkVlans -VcHost $(if ($labVc) { $labVc } else { [string]$v['vcenter'] }) -SourceVcHost ([string]$v['vcenter']) -HostMoRef $hostMo -Networks @($nets.Networks) -CorrelationId $CorrelationId
            foreach ($n in @($nets.Networks)) { $n.Vlan = $vl[([string]$n.Network).ToLowerInvariant()] }
        } catch {}
        $perVm[$m.VmId] = $nets
        foreach ($n in @($nets.Networks)) {
            $k = ([string]$n.Network).ToLowerInvariant()
            $cand = [pscustomobject]@{ Network = $n.Network; NetworkId = $n.NetworkId; Ip = $n.Ip; Prefix = $n.Prefix; Vlan = $n.Vlan; DefaultGateway = [string]$nets.Gateway }
            if (-not $merged.Contains($k)) { $merged[$k] = $cand; continue }
            # Prefer an entry that knows its address, then one whose machine
            # routes through this network.
            $have = $merged[$k]
            $fits = { param($c) if (-not $c.Ip -or -not $c.DefaultGateway) { return $false }; try { $mk = ConvertTo-SbaMaskInt -Prefix ([int]$c.Prefix); return (((ConvertTo-SbaIPv4Int -Ip $c.Ip) -band $mk) -eq ((ConvertTo-SbaIPv4Int -Ip $c.DefaultGateway) -band $mk)) } catch { return $false } }
            if ((-not $have.Ip -and $cand.Ip) -or ((& $fits $cand) -and -not (& $fits $have))) { $merged[$k] = $cand }
        }
    }
    $seen = (@($merged.Values | ForEach-Object {
        $vt = $(if ($null -eq $_.Vlan) { '' } elseif ([int]$_.Vlan -eq 0) { ', no VLAN' } else { ', VLAN {0}' -f $_.Vlan })
        '{0}{1}' -f $_.Network, $vt }) -join '; ')
    Complete-SbaStep -Log $Log -Step $read -Title ('Read the networks: {0}' -f (Format-SbaCount -N $merged.Count -One 'network')) -Detail $(if ($seen) { $seen } else { 'No network card on a port group.' })

    # 2. The mapping, and the rewrite when the lab does not already hold it.
    $cur = @()
    try { $nj = [string](Get-SbaOrElse $LabRow['networks_json'] ''); if ($nj) { $cur = @(ConvertFrom-Json -InputObject $nj) } } catch {}
    $plan = Get-SbaDynamicLabMapping -VmNetworks ([pscustomobject]@{ Networks = @($merged.Values); Gateway = '' }) -LabName $labName -CurrentNetworks $cur `
        -Avoid ($avoid = @(Get-SbaMasqueradeAvoid -ExceptLabId ([int]$LabRow['id'])))
    if ($plan.Reason) {
        Add-SbaStep -Log $Log -Phase 'prepare' -Title 'Could not set the lab up for these machines' -Detail ([string]$plan.Reason) -Status 'Failed'
        return ('The lab cannot be set up for these machines: {0}.' -f ([string]$plan.Reason).TrimEnd('.'))
    }
    $want = @($plan.Networks)
    # A multi-host lab: only the VLANs reserved for it, checked against its
    # distributed switch (Resolve-SbaMultiHostVlans).
    $mh = $null
    try { $mh = Resolve-SbaMultiHostVlans -LabId ([int]$LabRow['id']) -VbrLabId $vbrLabId -LabName $labName -VcHost $labVc -Networks $want -CorrelationId $CorrelationId }
    catch {
        Add-SbaStep -Log $Log -Phase 'prepare' -Title 'Could not check the lab''s isolated VLANs' -Detail $_.Exception.Message -Status 'Failed'
        return ('It could not be checked whether the lab''s isolated VLANs are free ({0}).' -f $_.Exception.Message.TrimEnd('.'))
    }
    if ($mh -and $mh.Reason) {
        Add-SbaStep -Log $Log -Phase 'prepare' -Title 'The lab''s isolated VLANs are not safe to use' -Detail ([string]$mh.Reason) -Status 'Failed'
        return ('The lab cannot be used for these machines: {0}.' -f ([string]$mh.Reason).TrimEnd('.'))
    }
    if ($mh) { Add-SbaStep -Log $Log -Phase 'prepare' -Title 'Checked the lab''s isolated VLANs' -Detail ([string]$mh.Text) }
    $mhClean = (-not $mh) -or [bool]$mh.Clean
    if (-not $mhClean -and $want.Count -eq 0) {
        Add-SbaStep -Log $Log -Phase 'prepare' -Title 'The lab''s isolated VLANs are not safe to use' -Status 'Failed' -Detail 'The lab holds an isolated network that is not safe to use (on a VLAN not reserved for it, or a port group with static binding), and these machines have no network to rewrite it for.'
        return 'The lab holds an isolated network that is not safe to use (on a VLAN not reserved for it, or a port group with static binding), and these machines have no network to rewrite it for.'
    }
    $after = $cur
    # Access addresses (Veeam static IP mapping): each needs the machine's own
    # address on one of its networks, which the copy keeps inside the lab.
    $static = New-Object System.Collections.Generic.List[object]
    foreach ($m in $machines) {
        if (-not $m.AccessIp) { continue }
        $own = @($perVm[$m.VmId].Networks | Where-Object { $_.Ip }) | Select-Object -First 1
        if (-not $own) {
            Add-SbaStep -Log $Log -Phase 'prepare' -Title ('No address for {0} to map' -f $m.Name) -Status 'Failed' `
                -Detail ('VMware Tools reports no IP address for it, so access address {0} has nothing to forward to. Start the production machine and refresh the inventory, or leave its access address empty.' -f $m.AccessIp)
            return ('{0} has no IP address reported by VMware Tools, so access address {1} cannot be mapped to it.' -f $m.Name, $m.AccessIp)
        }
        # Said, not refused: the appliance's production network can differ
        # from the machine's, and Veeam is the judge of what it accepts.
        try {
            $mk = ConvertTo-SbaMaskInt -Prefix ([int]$own.Prefix)
            if (((ConvertTo-SbaIPv4Int -Ip $m.AccessIp) -band $mk) -ne ((ConvertTo-SbaIPv4Int -Ip ([string]$own.Ip)) -band $mk)) {
                Add-SbaStep -Log $Log -Phase 'prepare' -Status 'Warning' -Title ('Access address {0} is outside the network of {1}' -f $m.AccessIp, $m.Name) `
                    -Detail ('{0} is on {1}/{2}. The access address is answered by the lab''s proxy appliance on production, so it has to be reachable there.' -f $m.Name, $own.Ip, $own.Prefix)
            }
        } catch {}
        [void]$static.Add([pscustomobject]@{ Production = [string]$own.Network; IsolatedIp = [string]$own.Ip; AccessIp = [string]$m.AccessIp; Note = $m.Name })
    }
    if ($want.Count -gt 0 -or $static.Count) {
        if ($mhClean -and (Test-SbaLabMappingMatches -Current $cur -Desired $want -Avoid $avoid) -and $static.Count -eq 0) {
            Add-SbaStep -Log $Log -Phase 'prepare' -Title 'The lab already maps these networks' -Detail 'Not rewritten.'
        } else {
            $last = $null; try { $last = Get-SbaLastLabRewriteSeconds -LabId $Sandbox.LabId } catch {}
            $hint = $(if ($last) { ' Last time on this lab it took {0}.' -f (Format-SbaDuration -Seconds $last) } else { ' This usually takes a few minutes.' })
            $mapText = (@($want | ForEach-Object { '{0} -> isolated copy{1}, gateway {2}/{3}' -f $_.Production, $(if ([int]$_.Vlan -gt 0) { ', VLAN ' + $_.Vlan } else { '' }), $_.Gateway, (ConvertTo-SbaPrefixLength -Mask ([string]$_.Mask)) }) -join '; ')
            if ($static.Count) { $mapText += ('; access addresses ' + (@($static | ForEach-Object { '{0} -> {1} ({2})' -f $_.AccessIp, $_.IsolatedIp, $_.Note }) -join ', ')) }
            $rw = Start-SbaStep -Log $Log -Phase 'prepare' -Title 'Rewriting the lab''s networks for these machines' -Detail ($mapText + '.' + $hint)
            $sw = [Diagnostics.Stopwatch]::StartNew()
            if ($mh -and $want.Count) {
                try { Initialize-SbaMultiHostPortgroups -Resolved $mh -LabName $labName -Networks $want -CorrelationId $CorrelationId }
                catch {
                    Complete-SbaStep -Log $Log -Step $rw -Status 'Failed' -Title 'Could not prepare the lab''s isolated networks' -Detail $_.Exception.Message
                    return ('The lab''s isolated networks could not be prepared ({0}).' -f $_.Exception.Message.TrimEnd('.'))
                }
            }
            try { $after = @(Set-SbaVeeamLabNetworks -VbrLabId $vbrLabId -Networks $(if ($want.Count) { $want } else { $cur }) -StaticMappings $static.ToArray() -CorrelationId $CorrelationId) }
            catch {
                Complete-SbaStep -Log $Log -Step $rw -Status 'Failed' -Title 'Could not rewrite the lab''s networks' -Detail $_.Exception.Message
                return ('The lab''s networks could not be changed ({0}).' -f $_.Exception.Message.TrimEnd('.'))
            }
            if ($mh) {
                $off = @($after | Where-Object { $_ -and @($mh.Vlans) -notcontains [int]$_.Vlan })
                if ($off.Count) {
                    Complete-SbaStep -Log $Log -Step $rw -Status 'Failed' -Title 'The lab took a VLAN not reserved for it' -Detail ('Isolated network {0} is on VLAN {1}.' -f $off[0].Isolated, $off[0].Vlan)
                    return ('After the rewrite the lab''s isolated network {0} is on VLAN {1}, which is not reserved for it.' -f $off[0].Isolated, $off[0].Vlan)
                }
                [void](Remove-SbaVcIsolatedPortgroups -VcHost $mh.VcHost -SwitchName $mh.Switch -LabName $labName -Keep @($after | ForEach-Object { [string]$_.Isolated }) -CorrelationId $CorrelationId)
            }
            try {
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET networks_json = @j, masquerade_net = @m WHERE id = @id;' -Params @{
                    j = (ConvertTo-Json -InputObject @($after) -Depth 4 -Compress); m = $(if ($after.Count) { [string]$after[0].Masquerade } else { $null }); id = $Sandbox.LabId })
            } catch {}
            if ($static.Count) {
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET static_mapped = 1 WHERE id = @id;' -Params @{ id = $SandboxId })
                $held = @(Get-SbaLastLabStaticMappings | ForEach-Object { [string]$_.AccessIp })
                $missing = @($static | Where-Object { $held -notcontains $_.AccessIp })
                if ($missing.Count) {
                    Complete-SbaStep -Log $Log -Step $rw -Status 'Failed' -Title 'The lab did not take the access addresses' -Detail ('Missing after the change: {0}.' -f (($missing | ForEach-Object { $_.AccessIp }) -join ', '))
                    return 'Veeam accepted the access addresses but the lab does not hold them afterwards.'
                }
            }
            if ($want.Count -and -not (Test-SbaLabMappingMatches -Current $after -Desired $want)) {
                Complete-SbaStep -Log $Log -Step $rw -Status 'Failed' -Title 'The lab did not take the new networks' -Detail 'Veeam accepted the change but the lab reads back differently.'
                return 'Veeam accepted the new network mapping but the lab does not hold it afterwards.'
            }
            Complete-SbaStep -Log $Log -Step $rw -Title 'Rewrote the lab''s networks for these machines' -Detail ('{0}. Took {1}.' -f $mapText, (Format-SbaDuration -Seconds $sw.Elapsed.TotalSeconds))
        }
    }

    # How the machines are reached from production, worked out now while the
    # mapping is at hand: each card's masquerade address.
    $netsOut = @($after | ForEach-Object { [pscustomobject]@{ Production = [string]$_.Production; Isolated = [string]$_.Isolated; Vlan = $_.Vlan
                                                               Gateway = [string]$_.Gateway; Mask = [string]$_.Mask; Masquerade = [string]$_.Masquerade
                                                               Prefix = (ConvertTo-SbaPrefixLength -Mask ([string]$_.Mask)) } })
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET networks_json = @j WHERE id = @id;' -Params @{ j = (ConvertTo-Json -InputObject @($netsOut) -Depth 4 -Compress); id = $SandboxId })
    foreach ($m in $machines) {
        $addr = New-Object System.Collections.Generic.List[object]
        foreach ($n in @($perVm[$m.VmId].Networks)) {
            if (-not $n.Ip) { continue }
            $map = @($netsOut | Where-Object { $_.Production.ToLowerInvariant() -eq ([string]$n.Network).ToLowerInvariant() }) | Select-Object -First 1
            [void]$addr.Add([pscustomobject]@{ Network = [string]$n.Network; Ip = [string]$n.Ip; Prefix = [int]$n.Prefix
                Masquerade = $(if ($map) { Get-SbaMasqueradeAddress -Ip $n.Ip -Prefix ([int]$n.Prefix) -Masquerade $map.Masquerade } else { $null })
                MasqueradeNet = $(if ($map) { '{0}/{1}' -f $map.Masquerade, $map.Prefix } else { $null }) })
        }
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox_vm SET addresses_json = @j WHERE id = @id;' -Params @{ j = (ConvertTo-Json -InputObject $addr.ToArray() -Depth 4 -Compress); id = $m.Id })
    }

    # Stopped while the lab was being set up: nothing is booted (20/11/2026).
    if ([string](Invoke-SbaDbScalar -Sql 'SELECT stop_requested_utc FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })) { return '::cancelled' }

    # 3. The application group and the job: every machine in one group,
    #    no application tests (a test that fails would stop the group), and
    #    the group kept running.
    $jobStep = Start-SbaStep -Log $Log -Phase 'prepare' -Title 'Preparing the SureBackup job' `
        -Detail ('One application group with {0}, each from its newest restore point, kept running when Veeam is done.' -f (Format-SbaCount -N $machines.Count -One 'machine'))
    $assign = @(foreach ($m in $machines) {
        $v = @(Invoke-SbaDbQuery -Sql 'SELECT moref FROM vm WHERE id = @id;' -Params @{ id = $m.VmId })[0]
        [pscustomobject]@{ VmId = $m.VmId; MoRef = [string]$v['moref']; Name = $m.Name }
    })
    $built = New-SbaVeeamAppGroupVms -Assignments $assign -CorrelationId $CorrelationId
    if (@($built.Unresolved).Count) {
        $u = @($built.Unresolved)[0]
        Complete-SbaStep -Log $Log -Step $jobStep -Status 'Failed' -Title ('Could not prepare {0}' -f $u.Name) -Detail ([string]$u.Reason)
        return ('{0}: {1}' -f $u.Name, $u.Reason)
    }
    $names = New-SbaSandboxVeeamJob -VbrLabId $vbrLabId -LabName $labName -Vms @($built.Vms) -CorrelationId $CorrelationId
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET vbr_job_id = @j, vbr_job_name = @n, vbr_group_name = @g WHERE id = @id;' -Params @{ j = $names.JobId; n = $names.JobName; g = $names.GroupName; id = $SandboxId })
    foreach ($m in $machines) {
        try {
            $rp = [string](Invoke-SbaDbScalar -Sql 'SELECT latest_rp_utc FROM vm WHERE id = @id;' -Params @{ id = $m.VmId })
            [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox_vm SET restore_point_utc = @rp, state = 'Starting' WHERE id = @id;" -Params @{ rp = $rp; id = $m.Id })
        } catch {}
    }

    [void](Start-SbaVeeamRotationJob -Job $names.Job -CorrelationId $CorrelationId)
    Complete-SbaStep -Log $Log -Step $jobStep -Title 'Started the SureBackup job' -Detail ('Job "{0}" in lab {1}. Veeam boots the machines in order.' -f $names.JobName, $labName)
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET heartbeat_utc = @t WHERE id = @id;' -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
    return $null
}

function New-SbaSandboxVeeamJob {
    # Internal: the sandbox's application group and SureBackup job on this
    # lab, written fresh (a leftover from an earlier sandbox is removed).
    param([string]$VbrLabId, [string]$LabName, [object[]]$Vms, [string]$CorrelationId)
    [void](Remove-SbaSandboxVeeamObjects -VbrLabId $VbrLabId -LabName $LabName -CorrelationId $CorrelationId)
    $prefix = [string](Get-SbaSetting -Key 'job.namePrefix')
    if (-not $prefix) { $prefix = 'SureBackupAutomation' }
    $agName  = '{0} Sandbox - {1}' -f $prefix, $LabName
    $jobName = '{0} Sandbox @ {1}' -f $prefix, $LabName
    $desc    = $script:SbaSandboxMarker + '. Kept running until it is stopped in the SureBackupAutomation console - do not edit by hand.'
    $lab = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRVirtualLab' -Parameters @{ Id = $VbrLabId } -CorrelationId $CorrelationId -Action {
        Get-VBRVirtualLab | Where-Object { [string]$_.Id -eq $VbrLabId }
    }
    if (-not $lab) { throw ('Virtual lab {0} was not found in VBR.' -f $LabName) }
    $lab = @($lab)[0]
    [void](Invoke-SbaVeeamCall -Cmdlet 'Add-VBRApplicationGroup' -Parameters @{ Name = $agName; Members = $Vms.Count } -CorrelationId $CorrelationId -Action {
        Add-VBRApplicationGroup -Name $agName -VM $Vms -Description $desc
    })
    $ag = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRApplicationGroup' -Parameters @{ Name = $agName } -CorrelationId $CorrelationId -Action {
        Get-VBRApplicationGroup | Where-Object { $_.Name -eq $agName }
    }
    if (-not $ag) { throw 'The application group could not be read back after writing it.' }
    $ag = @($ag)[0]
    $verify = New-SbaVeeamVerificationOptions -CorrelationId $CorrelationId
    [void](Invoke-SbaVeeamCall -Cmdlet 'Add-VBRSureBackupJob' -Parameters @{ Name = $jobName; VirtualLab = $LabName; ApplicationGroup = $agName; KeepApplicationGroupRunning = $true } `
                -CorrelationId $CorrelationId -Action {
        Add-VBRSureBackupJob -Name $jobName -VirtualLab $lab -ApplicationGroup $ag -KeepApplicationGroupRunning `
            -Description $desc -VerificationOptions $verify -Force
    })
    $job = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -Parameters @{ Name = $jobName } -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupJob | Where-Object { $_.Name -eq $jobName }
    }
    if (-not $job) { throw 'The SureBackup job could not be read back after writing it.' }
    $job = @($job)[0]
    return [pscustomobject]@{ Job = $job; JobId = [string]$job.Id; JobName = $jobName; GroupName = $agName }
}

function Remove-SbaSandboxVeeamObjects {
    <#
    .SYNOPSIS
        Removes this tool's sandbox job and group from a lab. Only ours, by
        the sandbox marker in the description. Returns what was removed.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VbrLabId, [Parameter(Mandatory)][string]$LabName, [string]$CorrelationId)
    $removed = New-Object System.Collections.Generic.List[string]
    $marker = $script:SbaSandboxMarker
    $jobs = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure -Parameters @{ VirtualLab = $VbrLabId } -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupJob | Where-Object {
            $mine = $false; try { $mine = ([string]$_.VirtualLab.Id -eq $VbrLabId) } catch {}
            $d = ''; try { $d = [string]$_.Description } catch {}
            $mine -and $d.StartsWith($marker)
        }
    })
    $groups = New-Object System.Collections.Generic.List[object]
    foreach ($j in $jobs) {
        if (-not $j) { continue }
        try { foreach ($g in @($j.ApplicationGroup)) { if ($g) { [void]$groups.Add($g) } } } catch {}
        $ok = Invoke-SbaVeeamCall -Cmdlet 'Remove-VBRSureBackupJob' -AllowFailure -Parameters @{ Job = [string]$j.Name } -CorrelationId $CorrelationId -Action {
            Remove-VBRSureBackupJob -Job $j -Confirm:$false -ErrorAction Stop; $true }
        if ($ok) { [void]$removed.Add([string]$j.Name) }
    }
    $prefix = [string](Get-SbaSetting -Key 'job.namePrefix'); if (-not $prefix) { $prefix = 'SureBackupAutomation' }
    $agName = '{0} Sandbox - {1}' -f $prefix, $LabName
    $named = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRApplicationGroup' -AllowFailure -Parameters @{ Name = $agName } -CorrelationId $CorrelationId -Action {
        Get-VBRApplicationGroup | Where-Object { $d = ''; try { $d = [string]$_.Description } catch {}; $_.Name -eq $agName -and $d.StartsWith($marker) }
    })
    foreach ($g in @($named)) {
        if (-not $g) { continue }
        $ok = Invoke-SbaVeeamCall -Cmdlet 'Remove-VBRApplicationGroup' -AllowFailure -Parameters @{ ApplicationGroup = [string]$g.Name } -CorrelationId $CorrelationId -Action {
            Remove-VBRApplicationGroup -ApplicationGroup $g -Confirm:$false -ErrorAction Stop; $true }
        if ($ok) { [void]$removed.Add([string]$g.Name) }
    }
    return $removed.ToArray()
}

function Get-SbaSandboxMailHtml {
    <#
    .SYNOPSIS
        Subject and body of a sandbox notice: ready, stopped or failed.
        Same document look as the digest (Get-SbaDocPalette), table based.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, [Parameter(Mandatory)][ValidateSet('ready', 'stopped', 'failed', 'reminder')][string]$Event)
    $sb = Get-SbaSandbox -SandboxId $SandboxId
    if (-not $sb) { throw ('Sandbox {0} does not exist.' -f $SandboxId) }
    $P = Get-SbaDocPalette
    $enc = { param($x) [System.Web.HttpUtility]::HtmlEncode([string]$x) }
    $names = @($sb.Machines | ForEach-Object { $_.Name })
    $when = { param($iso) if (-not $iso) { return '' }; try { ([datetime]$iso).ToLocalTime().ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) } catch { [string]$iso } }
    $span = ''
    try {
        $from = $(if ($sb.ReadyUtc) { [datetime]$sb.ReadyUtc } else { [datetime]$sb.CreatedUtc })
        $to = $(if ($sb.StoppedUtc) { [datetime]$sb.StoppedUtc } else { Get-Date })
        $span = Format-SbaDuration -Seconds ($to.ToUniversalTime() - $from.ToUniversalTime()).TotalSeconds
    } catch {}
    $port = 8090; try { $port = [int](Import-SbaConfig).server.port } catch {}
    $console = 'http://{0}:{1}/#labs' -f $env:COMPUTERNAME, $port
    $mark = @{ ready = $P.green; stopped = $P.idle; failed = $P.crit; reminder = $P.warn }[$Event]
    $kicker = @{ ready = 'Sandbox ready'; stopped = 'Sandbox stopped'; failed = 'Sandbox not started'; reminder = 'Sandbox still running' }[$Event]
    $lim = Get-SbaSandboxAgeLimits
    $headline = switch ($Event) {
        'ready'   { '{0} running in {1}' -f (Format-SbaCount -N $names.Count -One 'machine'), $sb.LabName }
        'stopped' { 'The sandbox in {0} was stopped' -f $sb.LabName }
        'failed'  { 'The sandbox in {0} could not be started' -f $sb.LabName }
        'reminder' { '{0} still running in {1} after {2}' -f (Format-SbaCount -N $names.Count -One 'machine'), $sb.LabName, $span }
    }
    $sub = switch ($Event) {
        'ready'   { 'Booted from the newest backups in an isolated virtual lab and left running. Production machines and their backups are not touched. Stop it on the Virtual Labs page when you are done; everything changed in the copies is discarded then.' }
        'stopped' { 'The machines were powered off and every change made in them was discarded. The backups were never written to, and the lab is free for verification runs again.' }
        'failed'  { ('Nothing is left running. {0}' -f $sb.Error).Trim() }
        'reminder' { 'While it is up the lab takes no verification run, so the machines waiting for it are not verified. Stop it on the Virtual Labs page if it is no longer needed.' + $(if ($lim.AutoStopHours -gt 0) { ' It is stopped by itself after {0}.' -f (Format-SbaDuration -Seconds ($lim.AutoStopHours * 3600)) } else { '' }) }
    }
    $who = switch ($Event) {
        'ready'   { 'Started by {0} at {1}; up since {2}.' -f $(if ($sb.CreatedBy) { $sb.CreatedBy } else { 'someone' }), (& $when $sb.CreatedUtc), (& $when $sb.ReadyUtc) }
        'stopped' { 'Started by {0} at {1}; stopped {2} at {3}{4}.' -f $(if ($sb.CreatedBy) { $sb.CreatedBy } else { 'someone' }), (& $when $sb.CreatedUtc),
                        $(if ($sb.StopRequestedBy) { 'by ' + $sb.StopRequestedBy } else { 'outside this console' }), (& $when $sb.StoppedUtc), $(if ($span) { ' after ' + $span } else { '' }) }
        'failed'  { 'Asked for by {0} at {1}.' -f $(if ($sb.CreatedBy) { $sb.CreatedBy } else { 'someone' }), (& $when $sb.CreatedUtc) }
        'reminder' { 'Started by {0} at {1}; up since {2}.' -f $(if ($sb.CreatedBy) { $sb.CreatedBy } else { 'someone' }), (& $when $sb.CreatedUtc), (& $when $sb.ReadyUtc) }
    }

    $rows = New-Object System.Text.StringBuilder
    foreach ($m in $sb.Machines) {
        $addr = @($m.Addresses | ForEach-Object {
            '{0} <span style="color:{1}">{2}</span>' -f (& $enc $_.Ip), $P.faint, (& $enc $_.Network) }) -join '<br>'
        if ($Event -eq 'ready' -and $m.AccessIp) { $addr += $(if ($addr) { '<br>' } else { '' }) + ('access address <b style="color:{0}">{1}</b>' -f $P.greenInk, (& $enc $m.AccessIp)) }
        [void]$rows.Append(('<tr><td style="padding:8px 10px 8px 0;border-top:1px solid {0};font-size:13px;font-weight:700;color:{1}" valign="top">{2}</td><td style="padding:8px 0;border-top:1px solid {0};font-size:12px;color:{3};font-family:{4}" valign="top">{5}</td></tr>' -f `
            $P.soft, $P.ink, (& $enc $m.Name), $P.muted, $P.mono, $(if ($addr) { $addr } else { '&ndash;' })))
    }
    $reach = ''
    if ($Event -eq 'ready') {
        $lines = New-Object System.Collections.Generic.List[string]
        if (@($sb.Machines | Where-Object { $_.AccessIp }).Count) { [void]$lines.Add('A machine with an access address answers on it directly from production.') }
        [void]$lines.Add(('Or open their consoles in vCenter, on host {0}.' -f (& $enc $sb.LabHost)))
        $reach = ('<tr><td style="padding:20px 32px 0"><div style="font-size:15px;font-weight:700;color:{0};padding-bottom:6px;border-bottom:2px solid {0};margin-bottom:10px">Reach the machines</div>{1}</td></tr>' -f `
            $P.ink, (($lines | ForEach-Object { '<div style="font-size:12.5px;line-height:1.6;color:{0};margin-bottom:6px">{1}</div>' -f $P.muted, $_ }) -join ''))
    }
    $subject = switch ($Event) {
        'ready'   { '[Sandbox ready] {0} - {1}' -f $sb.LabName, ($names -join ', ') }
        'stopped' { '[Sandbox stopped] {0} - {1}' -f $sb.LabName, ($names -join ', ') }
        'failed'  { '[Sandbox failed] {0} - {1}' -f $sb.LabName, ($names -join ', ') }
        'reminder' { '[Sandbox still running] {0} - {1}' -f $sb.LabName, ($names -join ', ') }
    }
    $html = @"
<!doctype html><html><head><meta charset="utf-8"><title>$(& $enc $headline)</title></head>
<body style="margin:0;padding:0;background:$($P.paper)">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:$($P.paper)"><tr><td align="center" style="padding:28px 12px">
<table role="presentation" width="640" cellpadding="0" cellspacing="0" style="width:100%;max-width:640px;background:#ffffff;border:1px solid $($P.line);font-family:$($P.font);color:$($P.ink)">
  <tr><td bgcolor="$($P.green)" style="background:$($P.green);height:6px;font-size:0;line-height:0">&nbsp;</td></tr>
  <tr><td style="padding:22px 32px 18px;border-bottom:2px solid $($P.ink)">
    <div style="font-size:10.5px;font-weight:700;letter-spacing:.14em;text-transform:uppercase;color:$($P.greenInk)">SureBackup Automation &nbsp;&middot;&nbsp; $(& $enc $kicker)</div>
    <div style="font-size:24px;line-height:1.2;font-weight:700;letter-spacing:-.5px;margin:10px 0 10px;color:$($P.ink)"><span style="display:inline-block;width:12px;height:12px;background:$mark;margin-right:10px;vertical-align:2px"></span>$(& $enc $headline)</div>
    <div style="font-size:13px;line-height:1.55;color:$($P.muted)">$(& $enc $sub)</div>
    <div style="font-size:12px;line-height:1.55;color:$($P.faint);margin-top:8px">$(& $enc $who)</div>
  </td></tr>
  <tr><td style="padding:20px 32px 0">
    <div style="font-size:15px;font-weight:700;color:$($P.ink);padding-bottom:6px;border-bottom:2px solid $($P.ink);margin-bottom:2px">Machines</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0">$($rows.ToString())</table>
  </td></tr>
  $reach
  <tr><td style="padding:22px 32px 24px;font-size:12px;line-height:1.6;color:$($P.muted)">
    Open the sandbox in the console: <a href="$console" style="color:$($P.greenInk)">$(& $enc $console)</a>
  </td></tr>
  <tr><td style="padding:14px 32px 20px;border-top:1px solid $($P.line);font-size:11px;color:$($P.faint)">
    SureBackup Automation $(Get-SbaVersion) on <b>$env:COMPUTERNAME</b> &nbsp;&middot;&nbsp; sandbox #$SandboxId &nbsp;&middot;&nbsp; lab $(& $enc $sb.LabName)
  </td></tr>
</table></td></tr></table></body></html>
"@
    return [pscustomobject]@{ Subject = $subject; Html = $html }
}

function Send-SbaSandboxNotice {
    <#
    .SYNOPSIS
        E-mails the digest recipients that a sandbox is ready, has stopped or
        could not be started. Follows notify.enabled like the digest. Never
        throws: a mail that cannot go must not touch the sandbox.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, [Parameter(Mandatory)][ValidateSet('ready', 'stopped', 'failed', 'reminder')][string]$Event, [string]$CorrelationId)
    try {
        if (-not [bool](Get-SbaSetting -Key 'notify.enabled')) {
            Write-SbaLogInfo -Component 'Mail' -CorrelationId $CorrelationId -Message 'Sandbox notice skipped: notifications are disabled' -Context @{ sandboxId = $SandboxId; event = $Event }
            return $false
        }
        $m = Get-SbaSandboxMailHtml -SandboxId $SandboxId -Event $Event
        $ok = $false; $err = $null
        try { $ok = [bool](Send-SbaMail -Subject $m.Subject -HtmlBody $m.Html -CorrelationId $CorrelationId) } catch { $err = $_.Exception.Message }
        try {
            [void](Invoke-SbaDbNonQuery -Sql 'INSERT INTO email_log (run_id, sent_utc, recipients, subject, status, error) VALUES (NULL, @t, @r, @s, @st, @e);' -Params @{
                t = (Get-SbaUtcNow); r = ((Get-SbaSmtpSettings).To -join ', '); s = $m.Subject; st = $(if ($ok) { 'sent' } else { 'failed' }); e = $err })
        } catch {}
        if ($err) { Write-SbaLogWarn -Component 'Mail' -CorrelationId $CorrelationId -Message 'Sandbox notice could not be sent' -Context @{ sandboxId = $SandboxId; event = $Event; error = $err } }
        return $ok
    } catch {
        Write-SbaLogWarn -Component 'Mail' -CorrelationId $CorrelationId -Message 'Sandbox notice could not be built' -Context @{ sandboxId = $SandboxId; event = $Event; error = $_.Exception.Message }
        return $false
    }
}

function Clear-SbaSandboxStaticMappings {
    <#
    .SYNOPSIS
        Takes a stopped sandbox's access addresses out of its lab, so the
        lab's proxy appliance stops claiming them -- verification runs start
        that appliance too. Costs one lab reconfiguration; never fatal.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, $Log, [string]$CorrelationId)
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT s.static_mapped, l.id AS lab_id, l.vbr_lab_id, l.networks_json FROM sandbox s JOIN lab l ON l.id = s.lab_id WHERE s.id = @id;' -Params @{ id = $SandboxId })
    if (-not $row.Count -or [int](Get-SbaOrElse $row[0]['static_mapped'] 0) -ne 1) { return }
    $nets = @(); try { $nj = [string](Get-SbaOrElse $row[0]['networks_json'] ''); if ($nj) { $nets = @(ConvertFrom-Json -InputObject $nj) } } catch {}
    $st = $null
    if ($Log) { $st = Start-SbaStep -Log $Log -Phase 'cleanup' -Title 'Removing the access addresses from the lab' -Detail 'So the lab''s proxy appliance stops answering on them. Veeam reconfigures the lab for this.' }
    try {
        if (-not $nets.Count) { throw 'The lab''s networks are not known; remove the static IP mapping in the Veeam console.' }
        [void](Set-SbaVeeamLabNetworks -VbrLabId ([string]$row[0]['vbr_lab_id']) -Networks $nets -ClearStaticMappings -CorrelationId $CorrelationId)
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET static_mapped = 0 WHERE id = @id;' -Params @{ id = $SandboxId })
        if ($st) { Complete-SbaStep -Log $Log -Step $st -Title 'Removed the access addresses from the lab' }
    } catch {
        Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Could not remove a sandbox''s access addresses from its lab' -Context @{ sandboxId = $SandboxId; error = $_.Exception.Message }
        if ($st) { Complete-SbaStep -Log $Log -Step $st -Status 'Warning' -Title 'Could not remove the access addresses' -Detail ($_.Exception.Message + ' Remove them under the lab''s static IP mapping in the Veeam console.') }
    }
}

function Update-SbaSandboxFromSession {
    # Internal: the session's tasks and log into the sandbox's rows. Returns
    # the tasks read.
    param([int]$SandboxId, $Session, [string[]]$Names, [string]$CorrelationId)
    $tasks = @(Get-SbaVeeamTaskSessions -Session $Session -CorrelationId $CorrelationId)
    foreach ($t in $tasks) {
        [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE sandbox_vm SET state = @st, result = @r, heartbeat = @hb, ping = @p
WHERE sandbox_id = @s AND vm_id IN (SELECT id FROM vm WHERE name = @n COLLATE NOCASE);
'@ -Params @{ st = $t.State; r = $t.Result; hb = $t.Heartbeat; p = $t.Ping; s = $SandboxId; n = $t.VmName })
    }
    try {
        $recs = @(Get-SbaVeeamSessionLog -SessionId $Session.Id -CorrelationId $CorrelationId)
        $recs = @($recs | Sort-Object -Stable -Property @{ Expression = { try { if ($_.StartTime -and ([datetime]$_.StartTime).Year -gt 1900) { [datetime]$_.StartTime } else { [datetime]::MaxValue } } catch { [datetime]::MaxValue } } })
        $sets = New-Object System.Collections.Generic.List[hashtable]
        $i = 0
        foreach ($r in $recs) {
            if (-not [string]$r.Title) { continue }
            $i++
            [void]$sets.Add(@{ s = $SandboxId; q = $i; t = [string]$r.Title; st = [string]$r.Outcome
                b = $(if ($r.StartTime -and ([datetime]$r.StartTime).Year -gt 1900) { ([datetime]$r.StartTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
                e = $(if ($r.EndTime -and ([datetime]$r.EndTime).Year -gt 1900) { ([datetime]$r.EndTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null }) })
        }
        if ($sets.Count) {
            [void](Invoke-SbaDbNonQuery -Sql "DELETE FROM sandbox_log WHERE sandbox_id = @s AND source = 'veeam';" -Params @{ s = $SandboxId })
            [void](Invoke-SbaDbBatch -Sql "INSERT INTO sandbox_log (sandbox_id, seq, source, title, status, start_utc, end_utc) VALUES (@s, @q, 'veeam', @t, @st, @b, @e);" -ParamSets $sets.ToArray())
        }
    } catch {}
    return $tasks
}

function Get-SbaSandboxAgeLimits {
    # sandbox.warnHours (default 8) and sandbox.autoStopHours (default 0 = never), as numbers.
    $w = 8; $a = 0
    try { $w = [double](Get-SbaOrElse (Get-SbaSetting -Key 'sandbox.warnHours') 8) } catch {}
    try { $a = [double](Get-SbaOrElse (Get-SbaSetting -Key 'sandbox.autoStopHours') 0) } catch {}
    return [pscustomobject]@{ WarnHours = [Math]::Max(0, $w); AutoStopHours = [Math]::Max(0, $a) }
}

function Invoke-SbaSandboxAgeRules {
    <#
    .SYNOPSIS
        For a ready sandbox: one reminder past sandbox.warnHours (a step and
        an e-mail), and a stop asked for past sandbox.autoStopHours.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$SandboxId, $Log, [string]$CorrelationId)
    $r = @(Invoke-SbaDbQuery -Sql 'SELECT status, ready_utc, reminded_utc, stop_requested_utc FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })
    if (-not $r.Count -or [string]$r[0]['status'] -ne 'ready' -or [string]$r[0]['stop_requested_utc']) { return }
    $ready = [string](Get-SbaOrElse $r[0]['ready_utc'] '')
    if (-not $ready) { return }
    $hours = ([DateTime]::UtcNow - [datetime]::Parse($ready, $null, 'RoundtripKind').ToUniversalTime()).TotalHours
    $lim = Get-SbaSandboxAgeLimits
    $fmt = { param($h) Format-SbaDuration -Seconds ($h * 3600) }
    if ($lim.AutoStopHours -gt 0 -and $hours -ge $lim.AutoStopHours) {
        $by = 'automatic stop after {0}' -f (& $fmt $lim.AutoStopHours)
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET stop_requested_utc = @t, stop_requested_by = @b WHERE id = @id AND stop_requested_utc IS NULL;' -Params @{ t = (Get-SbaUtcNow); b = $by; id = $SandboxId })
        if ($Log) { Add-SbaStep -Log $Log -Phase 'cleanup' -Title 'Stopping the sandbox by itself' -Detail ('It has been up for {0}, the most set in Settings > Virtual labs.' -f (& $fmt $hours)) }
        Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox stopped automatically' -Context @{ sandboxId = $SandboxId; hours = [Math]::Round($hours, 1) }
        return
    }
    if ($lim.WarnHours -gt 0 -and $hours -ge $lim.WarnHours -and -not [string]$r[0]['reminded_utc']) {
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET reminded_utc = @t WHERE id = @id;' -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
        if ($Log) { Add-SbaStep -Log $Log -Phase 'test' -Status 'Warning' -Title ('Still running after {0}' -f (& $fmt $hours)) -Detail 'No verification run can use the lab while it is up. The people who get the digest were reminded.' }
        [void](Send-SbaSandboxNotice -SandboxId $SandboxId -Event 'reminder' -CorrelationId $CorrelationId)
    }
}

function Watch-SbaSandbox {
    # Internal: waits for the machines to come up, then watches the sandbox
    # until a stop is asked for or the Veeam session ends by itself.
    param([int]$SandboxId, $Log, [string]$JobId, [string]$VbrLabId, [string]$LabName, [string]$CorrelationId)
    $names = @(Invoke-SbaDbQuery -Sql 'SELECT v.name FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id WHERE sv.sandbox_id = @s ORDER BY sv.seq;' -Params @{ s = $SandboxId } | ForEach-Object { [string]$_['name'] })
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })[0]
    $sessionId = [string](Get-SbaOrElse $row['vbr_session_id'] '')
    $t0 = Get-Date
    # Until Veeam's own steps arrive, the timeline says what it is waiting for.
    $waitStep = $null
    if ([string]$row['status'] -eq 'starting' -and -not $sessionId) {
        $waitStep = Start-SbaStep -Log $Log -Phase 'boot' -Title 'Waiting for Veeam to start the session' `
            -Detail ('Veeam then starts the lab''s proxy appliance and boots {0} in order.' -f (Format-SbaCount -N $names.Count -One 'machine'))
    }
    $veeamWhy = {
        param($sess)
        $why = $null
        try {
            foreach ($rec in @(Get-SbaVeeamSessionLog -SessionId $sess.Id -CorrelationId $CorrelationId)) {
                if ([string]$rec.Title -match '^\s*Error\s*:') { $why = Get-SbaCleanVeeamError -Text ([string]$rec.Title) }
            }
        } catch {}
        return $why
    }
    $lookupFails = 0
    while ($true) {
        $wantStop = [bool]([string](Invoke-SbaDbScalar -Sql 'SELECT stop_requested_utc FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId }))
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET heartbeat_utc = @t WHERE id = @id;' -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })

        $s = Get-SbaVeeamLatestSession -JobId $JobId -CorrelationId $CorrelationId
        if ($s -and -not $sessionId -and ((Get-Date) - $t0).TotalSeconds -lt 3600) {
            $sessionId = [string]$s.Id
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET vbr_session_id = @v WHERE id = @id;' -Params @{ v = $sessionId; id = $SandboxId })
            if ($waitStep) { Complete-SbaStep -Log $Log -Step $waitStep -Title 'Veeam started the session' -Detail 'Its own steps follow.' ; $waitStep = $null }
        }
        if ($wantStop) { break }
        if (-not $s) {
            $lookupFails++
            if ($lookupFails -gt 30 -and -not $sessionId) {
                # Cleaned up like every other failure (20/11/2026): the job and
                # group, then the access addresses -- left in the lab, its
                # appliance would claim them on production in every later run
                # -- and only then the lab is given back, with the notice.
                if ($waitStep) { Complete-SbaStep -Log $Log -Step $waitStep -Status 'Failed' -Title 'Veeam did not start a session' -Detail 'Nothing was booted.' }
                Close-SbaOpenSteps -Log $Log
                $why = 'Veeam did not start a session for the sandbox.'
                [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopping', error_message = @m WHERE id = @id;" -Params @{ m = $why; id = $SandboxId })
                [void](Remove-SbaSandboxVeeamObjects -VbrLabId $VbrLabId -LabName $LabName -CorrelationId $CorrelationId)
                Add-SbaStep -Log $Log -Phase 'cleanup' -Title 'Removed the sandbox''s job and application group' -Detail 'The lab is free again.'
                Clear-SbaSandboxStaticMappings -SandboxId $SandboxId -Log $Log -CorrelationId $CorrelationId
                [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'failed', stopped_utc = @t WHERE id = @id;" -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
                Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox failed' -Context @{ sandboxId = $SandboxId; error = $why }
                [void](Send-SbaSandboxNotice -SandboxId $SandboxId -Event 'failed' -CorrelationId $CorrelationId)
                return 'failed'
            }
            Start-Sleep -Seconds 10; continue
        }
        $lookupFails = 0
        $tasks = @(Update-SbaSandboxFromSession -SandboxId $SandboxId -Session $s -Names $names -CorrelationId $CorrelationId)
        $status = [string](Invoke-SbaDbScalar -Sql 'SELECT status FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })

        if ($s.IsFinished) {
            # Over by itself: a machine did not boot (the group stops at the
            # first failure), or somebody stopped the job in the Veeam console.
            $why = $null
            $badTask = @($tasks | Where-Object { [string]$_.Result -eq 'Failed' -or [string]$_.Heartbeat -eq 'Failed' }) | Select-Object -First 1
            if ($status -eq 'starting') {
                $vw = & $veeamWhy $s
                $why = $(if ($badTask) { '{0} did not come up{1}, so Veeam stopped the sandbox.' -f $badTask.VmName, $(if ($vw) { ': ' + $vw.TrimEnd('.') } else { '' }) }
                         else { 'Veeam ended the session before the machines were up{0}.' -f $(if ($vw) { ': ' + $vw.TrimEnd('.') } else { ' (' + $s.Result + ')' }) })
                Close-SbaOpenSteps -Log $Log
                Add-SbaStep -Log $Log -Phase 'boot' -Title 'The machines did not all come up' -Detail $why -Status 'Failed'
                $final = 'failed'
            } else {
                Add-SbaStep -Log $Log -Phase 'cleanup' -Title 'The Veeam session ended' -Detail 'Stopped outside this console (in the Veeam console, or VBR restarted). The machines are gone.' -Status 'Warning'
                $why = 'The Veeam session ended outside this console.'
                $final = 'stopped'
            }
            # The sandbox keeps its lab until its objects and access addresses
            # are gone: the lab is not offered to a run halfway through.
            [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopping' WHERE id = @id;" -Params @{ id = $SandboxId })
            [void](Remove-SbaSandboxVeeamObjects -VbrLabId $VbrLabId -LabName $LabName -CorrelationId $CorrelationId)
            Add-SbaStep -Log $Log -Phase 'cleanup' -Title 'Removed the sandbox''s job and application group' -Detail 'The lab is free again.'
            Clear-SbaSandboxStaticMappings -SandboxId $SandboxId -Log $Log -CorrelationId $CorrelationId
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET status = @st, error_message = @m, stopped_utc = @t WHERE id = @id;' -Params @{ st = $final; m = $why; t = (Get-SbaUtcNow); id = $SandboxId })
            [void](Send-SbaSandboxNotice -SandboxId $SandboxId -Event $final -CorrelationId $CorrelationId)
            return $(if ($status -eq 'starting') { 'failed' } else { 'stopped' })
        }

        if ($status -eq 'starting') {
            # Up when every machine has come through its startup checks: a
            # heartbeat (or ping) answer, or a task that is done with them.
            $done = @($tasks | Where-Object {
                $hb = [string]$_.Heartbeat; $pg = [string]$_.Ping
                ($hb -in @('Success','Disabled','Skipped','Warning') -or $pg -in @('Success','Warning')) -and ($pg -notin @('Pending','InProgress'))
            })
            if ($tasks.Count -ge $names.Count -and $done.Count -ge $names.Count) {
                $proxyIp = $null
                try {
                    $lr = @(Invoke-SbaDbQuery -Sql 'SELECT l.proxy_appliance, l.vcenter, l.vbr_lab_id, s.networks_json FROM lab l JOIN sandbox s ON s.lab_id = l.id WHERE s.id = @id;' -Params @{ id = $SandboxId })[0]
                    [string[]]$gws = @()
                    try { $nj = [string](Get-SbaOrElse $lr['networks_json'] ''); if ($nj) { $gws = @(ConvertFrom-Json -InputObject $nj | ForEach-Object { [string]$_.Gateway } | Where-Object { $_ }) } } catch {}
                    $proxyIp = Get-SbaLabProxyIp -VbrLabId ([string]$lr['vbr_lab_id']) -Name ([string]$lr['proxy_appliance']) -VcHost ([string]$lr['vcenter']) `
                                    -IsolatedGateways $gws -CorrelationId $CorrelationId
                } catch {}
                [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'ready', ready_utc = @t, proxy_ip = @p, vbr_session_id = @v WHERE id = @id;" -Params @{ t = (Get-SbaUtcNow); p = $proxyIp; v = [string]$s.Id; id = $SandboxId })
                Add-SbaStep -Log $Log -Phase 'test' -Title $(if ($names.Count -eq 1) { 'The machine is up' } else { 'All {0} machines are up' -f $names.Count }) -Detail 'Left running in the lab until the sandbox is stopped.'
                # The access addresses the machines answer on, and where the
                # proxy appliance's address came from, kept for troubleshooting.
                $readyText = 'No access address was given; open the machines from vCenter, under the lab''s folder.'
                try {
                    $accRows = @(Invoke-SbaDbQuery -Sql 'SELECT v.name, sv.access_ip FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id WHERE sv.sandbox_id = @id AND sv.access_ip IS NOT NULL AND sv.access_ip <> '''' ORDER BY sv.seq;' -Params @{ id = $SandboxId })
                    if ($accRows.Count) { $readyText = 'Reach each machine at its access address: {0}.' -f ((@($accRows | ForEach-Object { '{0} {1}' -f $_['name'], $_['access_ip'] })) -join ', ') }
                    $ev = $script:SbaLastProxyEvidence
                    if ($ev) { $readyText += (' Proxy appliance {0}, address from: {1}; appliance cards: {2}.' -f $proxyIp, $ev.source, $(if ($ev.cards) { $ev.cards } else { 'none reported' })) }
                } catch {}
                Add-SbaStep -Log $Log -Phase 'test' -Title 'Sandbox ready' -Detail $readyText
                Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox ready' -Context @{ sandboxId = $SandboxId; machines = ($names -join ', '); seconds = [int]((Get-Date) - $t0).TotalSeconds }
                [void](Send-SbaSandboxNotice -SandboxId $SandboxId -Event 'ready' -CorrelationId $CorrelationId)
            }
            Start-Sleep -Seconds 10
        } else {
            # A sandbox left running holds its lab from every run (20/11/2026):
            # past sandbox.warnHours its people are reminded once (and the
            # Alerts page says so); past sandbox.autoStopHours, when set, it
            # is stopped. 0 turns either off.
            try { Invoke-SbaSandboxAgeRules -SandboxId $SandboxId -Log $Log -CorrelationId $CorrelationId } catch {
                Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox age check failed' -Context @{ sandboxId = $SandboxId; error = $_.Exception.Message }
            }
            Start-Sleep -Seconds 30
        }
    }

    # A stop was asked for.
    [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopping' WHERE id = @id;" -Params @{ id = $SandboxId })
    Close-SbaOpenSteps -Log $Log -Status 'Skipped'
    $by = [string](Invoke-SbaDbScalar -Sql 'SELECT stop_requested_by FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })
    $stopStep = Start-SbaStep -Log $Log -Phase 'cleanup' -Title 'Stopping the sandbox' `
        -Detail ('Asked by {0}. Veeam powers the machines off, discards every change made in them and unmounts the backups.' -f $(if ($by) { $by } else { 'an operator' }))
    # The lab is given back only once Veeam's session is seen to have ended
    # (20/11/2026). Until then a job that cannot be read is looked for again,
    # the stop is sent again every five minutes, and a session that cannot be
    # read is not taken for one that ended. Unconfirmed after 30 minutes, the
    # sandbox stays "stopping" and holding its lab, and the next process (the
    # console or the background task brings one back) tries again.
    $getJob = {
        $j = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure -Parameters @{ Id = $JobId } -CorrelationId $CorrelationId -Action {
            Get-VBRSureBackupJob | Where-Object { [string]$_.Id -eq $JobId }
        }
        if ($j) { @($j)[0] } else { $null }
    }
    $job = & $getJob
    $sentAt = $null
    if ($job) { [void](Stop-SbaVeeamRotationJob -Job $job -CorrelationId $CorrelationId); $sentAt = Get-Date }
    $ended = $false; $noSession = 0; $w0 = Get-Date
    while (((Get-Date) - $w0).TotalMinutes -lt 30) {
        Start-Sleep -Seconds 10
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET heartbeat_utc = @t WHERE id = @id;' -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
        $s = Get-SbaVeeamLatestSession -JobId $JobId -CorrelationId $CorrelationId
        if ($s) {
            $noSession = 0
            [void](Update-SbaSandboxFromSession -SandboxId $SandboxId -Session $s -Names $names -CorrelationId $CorrelationId)
            if ($s.IsFinished) { $ended = $true; break }
        } else {
            # No session at all is an end only when there never was one; a
            # session this sandbox had cannot vanish, so that is a failed read.
            $noSession++
            if (-not $sessionId -and $noSession -ge 3) { $ended = $true; break }
        }
        if (-not $job) { $job = & $getJob }
        if ($job -and (-not $sentAt -or ((Get-Date) - $sentAt).TotalMinutes -ge 5)) {
            [void](Stop-SbaVeeamRotationJob -Job $job -CorrelationId $CorrelationId); $sentAt = Get-Date
        }
    }
    if (-not $ended) {
        $why = 'Veeam has not confirmed that the sandbox stopped; it is tried again. If this stays, stop the job "{0}" in the Veeam console.' -f [string](Invoke-SbaDbScalar -Sql 'SELECT vbr_job_name FROM sandbox WHERE id = @id;' -Params @{ id = $SandboxId })
        Complete-SbaStep -Log $Log -Step $stopStep -Status 'Warning' -Title 'Veeam has not confirmed the stop yet' -Detail $why
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET error_message = @m WHERE id = @id;' -Params @{ m = $why; id = $SandboxId })
        Write-SbaLogWarn -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox stop not confirmed; the lab stays held' -Context @{ sandboxId = $SandboxId; jobFound = [bool]$job }
        return 'stopping'
    }
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE sandbox SET error_message = NULL WHERE id = @id AND status = ''stopping'';' -Params @{ id = $SandboxId })
    Complete-SbaStep -Log $Log -Step $stopStep -Title 'Stopped the sandbox' -Detail 'The machines are powered off and their changes discarded. The backups were never written to.'
    $removed = @(Remove-SbaSandboxVeeamObjects -VbrLabId $VbrLabId -LabName $LabName -CorrelationId $CorrelationId)
    Add-SbaStep -Log $Log -Phase 'cleanup' -Title 'Removed the sandbox''s job and application group' -Detail $(if ($removed.Count) { ($removed -join ', ') + '. The lab is free again.' } else { 'Nothing was left to remove. The lab is free again.' })
    Clear-SbaSandboxStaticMappings -SandboxId $SandboxId -Log $Log -CorrelationId $CorrelationId
    [void](Invoke-SbaDbNonQuery -Sql "UPDATE sandbox SET status = 'stopped', stopped_utc = @t WHERE id = @id;" -Params @{ t = (Get-SbaUtcNow); id = $SandboxId })
    Write-SbaLogInfo -Component 'Sandbox' -CorrelationId $CorrelationId -Message 'Sandbox stopped' -Context @{ sandboxId = $SandboxId; by = $by }
    [void](Send-SbaSandboxNotice -SandboxId $SandboxId -Event 'stopped' -CorrelationId $CorrelationId)
    return 'stopped'
}
