#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Steps ---------------------------------------------------------------
#
# What happened to one machine, step by step, in words an operator reads
# without knowing Veeam: the run dock streams it while a machine is in the lab,
# the run page and the digest show it afterwards, and a sandbox shows its own.
#
# Two sources feed one timeline:
#   - this tool's own steps (host capacity, the machine's networks, the lab
#     rewrite, the SureBackup job), written as they START and again as they
#     END, so a ten-minute lab rewrite is visible while it runs; and
#   - Veeam's session log, read on every poll while the session runs.
#
# Veeam's titles are stored verbatim and worded at READ time
# (ConvertTo-SbaStepView), so old runs read the same way as new ones and a
# better wording never needs a migration.
#
# endregion

function Get-SbaUtcNow { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }

# --- live step log ---------------------------------------------------------------

function New-SbaStepLog {
    <#
    .SYNOPSIS
        A step log for one machine of a run (-RunId/-VmId) or for a sandbox
        (-SandboxId). Steps are written through to the database on every
        change, so the console sees them while they happen.
    #>
    [CmdletBinding()]
    param([int]$RunId, [int]$VmId, [int]$SandboxId)
    return [pscustomobject]@{
        RunId     = $RunId
        VmId      = $VmId
        SandboxId = $SandboxId
        Steps     = [System.Collections.Generic.List[object]]::new()
        Note      = $null
    }
}

function Save-SbaStepLog {
    # Internal: writes the log's own steps. Never fatal -- a step log that
    # cannot be written must not cost a verification.
    param([Parameter(Mandatory)]$Log)
    try {
        if ($Log.SandboxId) {
            [void](Invoke-SbaDbNonQuery -Sql "DELETE FROM sandbox_log WHERE sandbox_id = @s AND source = 'sba';" -Params @{ s = $Log.SandboxId })
            $sets = New-Object System.Collections.Generic.List[hashtable]
            for ($i = 0; $i -lt $Log.Steps.Count; $i++) {
                $st = $Log.Steps[$i]
                [void]$sets.Add(@{ sb = $Log.SandboxId; seq = $i; ph = [string]$st.Phase; t = [string]$st.Title; d = [string]$st.Detail
                                   st = [string]$st.Status; s = [string]$st.Start; e = [string]$st.End })
            }
            if ($sets.Count) {
                [void](Invoke-SbaDbBatch -Sql "INSERT INTO sandbox_log (sandbox_id, seq, source, phase, title, detail, status, start_utc, end_utc) VALUES (@sb, @seq, 'sba', @ph, @t, @d, @st, @s, @e);" -ParamSets $sets.ToArray())
            }
            return
        }
        if ($Log.RunId -and $Log.VmId) {
            Write-SbaRunVmSteps -RunId $Log.RunId -VmId $Log.VmId -Steps $Log.Steps.ToArray() -Note $Log.Note
        }
    } catch {}
}

function Start-SbaStep {
    <#
    .SYNOPSIS
        Records a step as begun (status InProgress) and returns it, so the
        caller can complete it with Complete-SbaStep.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Log, [string]$Phase = 'prepare', [Parameter(Mandatory)][string]$Title, [string]$Detail)
    $s = [pscustomobject]@{ Phase = $Phase; Title = $Title; Detail = $Detail; Status = 'InProgress'; Start = (Get-SbaUtcNow); End = $null }
    [void]$Log.Steps.Add($s)
    Save-SbaStepLog -Log $Log
    return $s
}

function Complete-SbaStep {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Log, [Parameter(Mandatory)]$Step, [string]$Status = 'Succeeded', [string]$Title, [string]$Detail)
    $Step.Status = $Status
    $Step.End    = Get-SbaUtcNow
    if ($PSBoundParameters.ContainsKey('Title') -and $Title) { $Step.Title = $Title }
    if ($PSBoundParameters.ContainsKey('Detail')) { $Step.Detail = $Detail }
    Save-SbaStepLog -Log $Log
}

function Add-SbaStep {
    <#
    .SYNOPSIS
        Records a step that is already over (a check, a decision).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Log, [string]$Phase = 'prepare', [Parameter(Mandatory)][string]$Title, [string]$Detail,
          [string]$Status = 'Succeeded', [string]$Start)
    $now = Get-SbaUtcNow
    [void]$Log.Steps.Add([pscustomobject]@{ Phase = $Phase; Title = $Title; Detail = $Detail; Status = $Status
                                            Start = $(if ($Start) { $Start } else { $now }); End = $now })
    Save-SbaStepLog -Log $Log
}

function Close-SbaOpenSteps {
    <#
    .SYNOPSIS
        Ends every step still marked as running (after a failure), so a
        timeline never shows a step that will not finish as in progress.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Log, [string]$Status = 'Failed')
    $any = $false
    foreach ($st in $Log.Steps) { if ($st.Status -eq 'InProgress') { $st.Status = $Status; $st.End = Get-SbaUtcNow; $any = $true } }
    if ($any) { Save-SbaStepLog -Log $Log }
}

function Get-SbaCleanVeeamError {
    <#
    .SYNOPSIS
        Veeam's error text without its .NET wrapping: "One or more errors
        occurred. (Failed to connect backup datastore ...)" becomes "Failed to
        connect backup datastore ...".
        A reason over several lines becomes one sentence, without the lines
        that only say how it failed ("NFS status code: 2", "Failed to invoke
        rpc command"): "No such file or directory. File web-36.vmx
        doesn't exist".
    #>
    param([string]$Text)
    $t = ([string]$Text).Trim()
    $t = $t -replace '^\s*Error\s*:\s*', '' -replace '^\s*Results\s*:\s*', ''
    $lines = @($t -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($lines.Count -gt 1) {
        $keep = @($lines | Where-Object { $_ -notmatch '^(?i)(Failed to invoke rpc command|NFS status code\s*:\s*\d+)\.?$' })
        if (-not $keep.Count) { $keep = $lines }
        $t = (@($keep | ForEach-Object { $_.TrimEnd('.') }) -join '. ')
    }
    while ($t -match '(?s)^One or more errors occurred\.\s*\((.+)\)\.?$') { $t = $Matches[1].Trim() }
    return $t
}

function Format-SbaDuration {
    # "45 s", "9 min 22 s", "1 h 05 min" -- for step details and the digest.
    param([double]$Seconds)
    $s = [int][Math]::Round([Math]::Max(0, $Seconds))
    if ($s -lt 60) { return ('{0} s' -f $s) }
    if ($s -lt 3600) { return ('{0} min {1:D2} s' -f [int][Math]::Floor($s / 60), ($s % 60)) }
    return ('{0} h {1:D2} min' -f [int][Math]::Floor($s / 3600), [int][Math]::Floor(($s % 3600) / 60))
}

# --- reading: Veeam's words, worded for people -------------------------------------

# Veeam's step titles (after the "<machine> - " prefix), in the order a
# session runs them. Phase groups the timeline; the label is what the step
# did, in the past tense once it is over; the detail is the one line that
# says why it matters.
$script:SbaVeeamSteps = @(
    @{ m = '^Getting virtual lab configuration';      ph = 'lab';     l = 'Read the virtual lab'; r = 'Reading the virtual lab'
       d = 'Veeam checked the lab''s host, proxy appliance and isolated networks.' }
    @{ m = '^Starting virtual lab routing engine';    ph = 'lab';     l = 'Started the lab''s proxy appliance'; r = 'Starting the lab''s proxy appliance'
       d = 'It routes the isolated networks and answers as their gateway, so nothing reaches production.' }
    @{ m = '^Publishing';                             ph = 'boot';    l = 'Published the backup to the ESXi host'; r = 'Publishing the backup to the ESXi host'
       d = 'vPower NFS presents the restore point as a datastore. Nothing is copied or restored.' }
    @{ m = '^Reconfiguring';                          ph = 'boot';    l = 'Prepared the machine for the lab'; r = 'Preparing the machine for the lab'
       d = 'Veeam adjusted the copy''s configuration before registering it.' }
    @{ m = '^Registering';                            ph = 'boot';    l = 'Registered the copy in vSphere'; r = 'Registering the copy in vSphere'
       d = 'The copy appears in vCenter under the lab, not beside the production machine.' }
    @{ m = '^Disabling firewall';                     ph = 'boot';    l = 'Turned off the copy''s Windows Firewall'; r = 'Turning off the copy''s Windows Firewall'
       d = 'So the ping and application tests can reach it. The production machine is not touched.' }
    @{ m = '^Updating VM settings';                   ph = 'boot';    l = 'Applied the lab''s machine settings'; r = 'Applying the lab''s machine settings'
       d = 'Memory allocation and startup options from the test profile.' }
    @{ m = '^Network Mapping';                        ph = 'boot';    l = 'Connected its network cards to the isolated networks'; r = 'Connecting its network cards to the isolated networks'
       d = 'Each card goes to the isolated copy of its production network.'
       wl = 'Left one or more of its network cards unconnected'
       w = 'The lab does not map the network of those cards, so Veeam did not connect them.' }
    @{ m = '^Powering on';                            ph = 'boot';    l = 'Powered on and waited for the operating system'; r = 'Powering on and waiting for the operating system'
       d = 'Waits until VMware Tools reports the guest, up to the boot timeout.'
       wn = 'A network card is not connected, so Veeam may not be able to detect an IP address and marks the step as a warning. The heartbeat test says whether the operating system runs.'
       f = 'The guest did not report in within the boot timeout.' }
    @{ m = '^Heartbeat test';                         ph = 'test';    l = 'Heartbeat test'; r = 'Waiting for the VMware Tools heartbeat'
       d = 'VMware Tools in the guest answered: the operating system is running.'
       f = 'VMware Tools in the guest did not answer: the operating system did not come up, or Tools is not running in it.' }
    @{ m = '^Running ping test';                      ph = 'test';    l = 'Ping test'; r = 'Pinging the copy on its isolated network'
       d = 'The copy answered on its isolated network.'
       f = 'The copy did not answer ping on its isolated network.' }
    @{ m = '^Application initialization';             ph = 'test';    l = 'Gave its applications time to start'; r = 'Giving its applications time to start'
       d = 'Services start before the application tests run.' }
    @{ m = '(?i)script';                              ph = 'test';    l = 'Application test'; r = 'Running the application test'
       d = 'The test script for the machine''s role.'
       f = 'The test script for the machine''s role did not pass.' }
    @{ m = '(?i)(validation|CRC|integrity)';          ph = 'test';    l = 'Disk integrity check'; r = 'Checking the backup files'
       d = 'Veeam read the backup files and checked them against their checksums.'
       f = 'Some of the backup files did not match their checksums.' }
    @{ m = '(?i)YARA';                                ph = 'test';    l = 'YARA scan'; r = 'Scanning with the YARA rules'
       d = 'The disks were scanned with the YARA rules.' }
    @{ m = '(?i)(malware|antivirus|virus)';           ph = 'test';    l = 'Malware scan'; r = 'Scanning for malware'
       d = 'The disks were scanned for malware.' }
    @{ m = '^Powering off';                           ph = 'cleanup'; l = 'Powered the copy off'; r = 'Powering the copy off'
       d = '' }
    @{ m = '^Unregistering';                          ph = 'cleanup'; l = 'Removed the copy from vSphere'; r = 'Removing the copy from vSphere'
       d = '' }
    @{ m = '^Cleaning up redo logs';                  ph = 'cleanup'; l = 'Discarded the changes made during the test'; r = 'Discarding the changes made during the test'
       d = 'The redo logs on the lab''s cache datastore were deleted. The backup itself is never written to.' }
    @{ m = '^Unpublishing';                           ph = 'cleanup'; l = 'Unmounted the backup'; r = 'Unmounting the backup'
       d = '' }
    @{ m = '^Stopping virtual lab routing engine';    ph = 'cleanup'; l = 'Stopped the lab''s proxy appliance'; r = 'Stopping the lab''s proxy appliance'
       d = '' }
    @{ m = '^Job finished';                           ph = 'cleanup'; l = 'Veeam closed the session'
       d = '' }
    @{ m = '(?i)keeping|keep.*running|application group is running'; ph = 'test'; l = 'Left running for you'
       d = 'The machines stay up in the lab until the sandbox is stopped.' }
)

# Records worth nothing in a timeline.
$script:SbaVeeamStepDrop = '^(Sending email report|Sending e-mail report)'

function Get-SbaStepState {
    # Veeam's and this tool's statuses, as one of: ok | fail | warn | running | skip.
    param([string]$Status)
    switch -Regex ([string]$Status) {
        '^(Succeeded|Success|Ok)$'                   { return 'ok' }
        '^(Failed|Failure|Error)$'                   { return 'fail' }
        '^(Warning)$'                                { return 'warn' }
        '^(Skipped|Disabled|Cancelled|Canceled)$'    { return 'skip' }
        default                                      { return 'running' }
    }
}

function ConvertTo-SbaStepView {
    <#
    .SYNOPSIS
        Step-log rows as a timeline: phase, label, detail, state, times.
    .DESCRIPTION
        $Rows are run_vm_log or sandbox_log rows (title, status, start_utc,
        end_utc and, from schema 10, phase and detail). -VmNames are the
        machine names Veeam prefixes its titles with; the prefix is cut off
        and returned as Vm.

        A step Veeam leaves without an end time (it is running, or Veeam
        never closed it) takes the start of the next step as its end once a
        later step exists -- that is when it was over.
    #>
    [CmdletBinding()]
    param([object[]]$Rows = @(), [string[]]$VmNames = @())
    $names = @($VmNames | Where-Object { $_ } | Sort-Object -Property Length -Descending)
    $out = New-Object System.Collections.Generic.List[object]
    $lastPhase = 'prepare'
    # The machines booted with a card left unconnected: Veeam warns at the
    # mapping and again at the power-on (known before the loop, since Veeam
    # does not always list its records in time order).
    $unmapped = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($r in @($Rows)) {
        if (-not $r) { continue }
        try {
            if ((Get-SbaStepState -Status ([string]$r['status'])) -ne 'warn') { continue }
            if ([string]$r['title'] -match '^(?:(.*) - )?Network Mapping') { [void]$unmapped.Add([string]$Matches[1]) }
        } catch {}
    }
    foreach ($r in @($Rows)) {
        if (-not $r) { continue }
        $get = { param($k) try { $v = $r[$k]; if ($v -is [DBNull]) { $null } else { $v } } catch { $null } }
        $title  = [string](& $get 'title')
        if (-not $title) { continue }
        $status = [string](& $get 'status')
        $seq    = & $get 'seq'
        $source = [string](& $get 'source')
        $phase  = [string](& $get 'phase')
        $detail = [string](& $get 'detail')
        if (-not $source) { $source = $(if ($null -ne $seq -and [int]$seq -le 0) { 'sba' } else { 'veeam' }) }

        $vm = ''
        $label = $title
        if ($source -eq 'veeam') {
            foreach ($n in $names) {
                if ($title.StartsWith($n + ' - ', [StringComparison]::OrdinalIgnoreCase)) { $vm = $n; $title = $title.Substring($n.Length + 3); break }
            }
            if ($title -match $script:SbaVeeamStepDrop) { continue }
            $label = $title
            if ($title -match '^(?:Scan|Ping) detail: (.+?)(?: \| (.+))?$') {
                # A malware or YARA scan's own steps, and what the job log says
                # about a failed ping (Get-SbaVeeamScanDetail,
                # Get-SbaVeeamPingDetail), already in words.
                $label = $Matches[1]; if ($Matches.Count -gt 2 -and $Matches[2]) { $detail = $Matches[2] }; $phase = 'test'
            } elseif ($title -match '(?s)^\s*Error\s*:\s*(?:Results\s*:\s*)?(.+)$') {
                $label = 'Veeam reported a problem'; $detail = Get-SbaCleanVeeamError -Text $Matches[1]; $phase = $lastPhase
                # A stop somebody asked for is not a problem.
                if ($detail -match '(?i)cancel+ed by user') { $label = 'Veeam cancelled the session, as asked'; $status = 'Skipped' }
            } else {
                $hit = $null
                foreach ($m in $script:SbaVeeamSteps) { if ($title -match $m.m) { $hit = $m; break } }
                if ($hit) {
                    # While it runs, said as it is happening.
                    $st = Get-SbaStepState -Status $status
                    $label = $(if ($st -eq 'running' -and $hit.ContainsKey('r')) { $hit.r } elseif ($st -eq 'warn' -and $hit.ContainsKey('wl')) { $hit.wl } else { $hit.l })
                    # A failed step is not described by what passing means
                    # (20/11/2026: a failed ping said "The copy answered"),
                    # nor one that ended in a warning (24/11/2026).
                    $phase = $hit.ph
                    if (-not $detail) {
                        $detail = $(if ($st -eq 'fail') { [string]$hit['f'] }
                                    elseif ($st -ne 'warn') { $hit.d }
                                    elseif ($hit.ContainsKey('w')) { $hit.w }
                                    elseif ($hit.ContainsKey('wn') -and $unmapped.Contains($vm)) { $hit.wn }
                                    else { 'Veeam finished this step with a warning.' })
                    }
                }
                else { $phase = $lastPhase }
            }
        } elseif (-not $phase) {
            $phase = 'prepare'
        }
        $lastPhase = $phase

        $s = [string](& $get 'start_utc'); $e = [string](& $get 'end_utc')
        [void]$out.Add([pscustomobject]@{
            Seq = $seq; Source = $source; Vm = $vm; Phase = $phase
            Label = $label; Detail = $detail; Raw = [string](& $get 'title')
            Status = $status; State = (Get-SbaStepState -Status $status)
            StartUtc = $s; EndUtc = $e; DurationSec = $null
        })
    }

    # Veeam lists a session's records in its own order (Reconfiguring after
    # Powering on, for one); the timeline is in time order. Steps without a
    # start keep their place behind the one before them.
    $items = $out.ToArray()
    $sorted = @($items | Sort-Object -Stable -Property @{ Expression = { if ($_.Source -eq 'sba' -and $null -ne $_.Seq -and [int]$_.Seq -le 0 -and -not $_.StartUtc) { '' } else { [string]$_.StartUtc } } })
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $it = $sorted[$i]
        if (-not $it.EndUtc -and $it.State -ne 'running' -and $i + 1 -lt $sorted.Count -and $sorted[$i + 1].StartUtc) { $it.EndUtc = $sorted[$i + 1].StartUtc }
        if ($it.StartUtc -and $it.EndUtc) {
            try {
                $d = ([datetime]::Parse($it.EndUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) -
                      [datetime]::Parse($it.StartUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).TotalSeconds
                if ($d -ge 0) { $it.DurationSec = [int][Math]::Round($d) }
            } catch {}
        }
    }
    return $sorted
}

function Get-SbaRunVmTimeline {
    <#
    .SYNOPSIS
        One machine's timeline in a run, worded (ConvertTo-SbaStepView).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunVmId)
    $name = [string](Invoke-SbaDbScalar -Sql 'SELECT v.name FROM run_vm rv JOIN vm v ON v.id = rv.vm_id WHERE rv.id = @id;' -Params @{ id = $RunVmId })
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM run_vm_log WHERE run_vm_id = @rv ORDER BY seq;' -Params @{ rv = $RunVmId })
    return @(ConvertTo-SbaStepView -Rows $rows -VmNames @($name))
}

function Get-SbaRunSteps {
    <#
    .SYNOPSIS
        Every machine's timeline in a run, for its export: one entry per
        run_vm that has steps (24/11/2026). One read of the database.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT l.*, v.name AS machine_name FROM run_vm_log l
JOIN run_vm rv ON rv.id = l.run_vm_id JOIN vm v ON v.id = rv.vm_id
WHERE rv.run_id = @run ORDER BY l.run_vm_id, l.seq;
'@ -Params @{ run = $RunId })
    return @(foreach ($g in @($rows | Group-Object { [string]$_['run_vm_id'] })) {
        [pscustomobject]@{
            RunVmId = [int]$g.Name
            Steps   = @(ConvertTo-SbaStepView -Rows @($g.Group) -VmNames @([string]$g.Group[0]['machine_name']))
        }
    })
}

function Get-SbaLastLabRewriteSeconds {
    <#
    .SYNOPSIS
        How long the last network rewrite of this lab took, in seconds, or
        $null -- for the line under a rewrite in progress ("last time 9 min").
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$LabId)
    try {
        $r = @(Invoke-SbaDbQuery -Sql @'
SELECT l.start_utc, l.end_utc FROM run_vm_log l JOIN run_vm rv ON rv.id = l.run_vm_id
WHERE rv.lab_id = @lab AND l.phase = 'prepare' AND l.title LIKE 'Rewrote the lab''s networks%' AND l.status = 'Succeeded'
  AND l.start_utc IS NOT NULL AND l.end_utc IS NOT NULL
ORDER BY l.id DESC LIMIT 1;
'@ -Params @{ lab = $LabId })
        if ($r.Count) {
            $d = ([datetime]$r[0]['end_utc'] - [datetime]$r[0]['start_utc']).TotalSeconds
            if ($d -gt 0) { return [int]$d }
        }
        # Before schema 10 the rewrite was recorded in run_vm.network_note.
        $n = [string](Invoke-SbaDbScalar -Sql "SELECT network_note FROM run_vm WHERE lab_id = @lab AND network_note LIKE '%Rewritten in % s.%' ORDER BY id DESC LIMIT 1;" -Params @{ lab = $LabId })
        if ($n -match 'Rewritten in (\d+) s') { return [int]$Matches[1] }
    } catch {}
    return $null
}

function Get-SbaLabNoteView {
    <#
    .SYNOPSIS
        A machine's lab note (run_vm.network_note) as a heading and one line
        per network, for the mail and the run report.
    .DESCRIPTION
        The orchestrator writes "Lab networks changed: a; b. Rewritten in 98 s.",
        "Lab networks: a. Already set; nothing changed." and a few one-liners.
        Notes written before 08/11/2026 keep their own words.
    #>
    [CmdletBinding()]
    param([string]$Note)
    $t = ([string]$Note).Trim()
    $head = 'Virtual lab'; $lines = @()
    if ($t -match '^Lab networks changed:\s*(.+?)\.\s*Rewritten in (\d+) s\.?$') {
        $head = 'Lab networks changed (in {0})' -f (Format-SbaDuration -Seconds ([int]$Matches[2]))
        $lines = @($Matches[1] -split ';\s*')
    } elseif ($t -match '^Lab networks:\s*(.+?)\.\s*Rewritten in (\d+) s\.?$') {
        $head = 'Lab networks set (in {0})' -f (Format-SbaDuration -Seconds ([int]$Matches[2]))
        $lines = @($Matches[1] -split ';\s*')
    } elseif ($t -match '^Lab networks:\s*(.+?)\.\s*Already set;\s*(?:nothing changed|not rewritten)\.?$') {
        $head = 'Lab networks already set; nothing changed'
        $lines = @($Matches[1] -split ';\s*')
    } elseif ($t -match '^Lab networks:\s*(.+)$') {
        $head = 'Lab networks'; $lines = @($Matches[1])
    } else {
        $lines = @($t)
    }
    return [pscustomobject]@{ Heading = $head; Lines = @($lines | Where-Object { $_ }) }
}
