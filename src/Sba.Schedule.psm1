#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Schedule ----------------------------------------------------------
#
# Windows Scheduled Task management for the nightly run.
#
# The task, not a resident service, is what fires the run. It survives reboots,
# needs no process sitting in memory all day, and its Last Run Result column
# gives the operator an outcome without opening anything -- which is why
# Invoke-SbaRun.ps1 sets a meaningful exit code (0 clean, 1 a VM failed,
# 3 aborted on timeout).
#
# Two details that decide whether the unattended run actually works:
#
#   1. It must run as an account with rights to the Veeam PowerShell module and
#      the REST API. SYSTEM on the backup server normally qualifies.
#   2. Credentials must be decryptable by that account. This is why the secret
#      store uses LocalMachine DPAPI scope rather than CurrentUser: with
#      CurrentUser, a task running as SYSTEM cannot read a password the
#      operator saved in the web UI, and every night fails with what looks
#      like a Veeam authentication problem.

$script:SbaTaskName = 'SureBackupAutomation'

# Get-ScheduledTask and Get-ScheduledTaskInfo are two CIM round trips to the
# Task Scheduler service, and together they cost 468 ms on this server --
# measured 2026-09-24, against 2 ms for the whole inventory summary and 39 ms
# for a thousand VM rows. That one call WAS the entire latency of both
# /api/summary (515 ms) and /api/setup (506 ms), and five call sites read it:
# those two, /api/schedule, the health check and the setup checklist. On a
# console that serves one request at a time it was the slowest thing in the
# product by an order of magnitude, for a value that changes only when an
# operator presses a button here.
#
# Five seconds, and every path that CHANGES the task clears it explicitly, so
# the console never shows a stale answer to its own action. The only staleness
# left is NextRunTime and LastRunTime drifting by up to five seconds, which
# nothing displays to that precision.
$script:SbaTaskCache        = $null
$script:SbaTaskCacheAt      = [datetime]::MinValue
$script:SbaTaskCacheSeconds = 5

function Clear-SbaScheduledTaskCache {
    <#
    .SYNOPSIS
        Forgets the cached task. Called by everything that changes it.
    #>
    [CmdletBinding()]
    param()
    $script:SbaTaskCache   = $null
    $script:SbaTaskCacheAt = [datetime]::MinValue
}

# ---- the background inventory task ------------------------------------------
#
# Keeps the inventory current whether or not the console is open. It fires
# every five minutes and is cheap when there is nothing to do: the script it
# runs reads the interval setting and the time of the last refresh and exits
# unless a refresh is actually due. So the operator's interval is honoured to
# within five minutes, changing it needs no re-registration, and 0 turns the
# whole thing off without touching Task Scheduler.
$script:SbaInventoryTaskName = 'SureBackupAutomation Inventory'

function Get-SbaInventoryTask {
    <#
    .SYNOPSIS
        The background inventory task, or $null. Never throws.
    #>
    [CmdletBinding()]
    param()
    try {
        $t = Get-ScheduledTask -TaskName $script:SbaInventoryTaskName -ErrorAction Stop
        $i = $null
        try { $i = Get-ScheduledTaskInfo -TaskName $script:SbaInventoryTaskName -ErrorAction Stop } catch {}
        $a = @($t.Actions)[0]
        return [pscustomobject]@{
            Name        = $t.TaskName
            State       = [string]$t.State
            Enabled     = ([string]$t.State -ne 'Disabled')
            Arguments   = $(if ($a) { [string]$a.Arguments } else { '' })
            LastRunTime = $(if ($i) { $i.LastRunTime } else { $null })
            LastResult  = $(if ($i) { $i.LastTaskResult } else { $null })
        }
    } catch { return $null }
}

function Register-SbaInventoryTask {
    <#
    .SYNOPSIS
        Creates or updates the background inventory task.
    .DESCRIPTION
        SYSTEM, always: it needs no stored password, the secret store is
        machine-scoped so SYSTEM can read the VBR and vCenter credentials,
        and the nightly task already proves those rights on this server.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $hostInfo = Resolve-SbaPowerShellHost
    if (-not $hostInfo.Path) {
        throw ('Cannot register the inventory task: no suitable PowerShell host was found. {0}' -f ($hostInfo.Warnings -join ' '))
    }
    $script = Join-Path (Get-SbaInstallDir) 'Invoke-SbaInventoryRefresh.ps1'
    if (-not (Test-Path $script)) { throw ("Inventory script not found at {0}" -f $script) }

    $argLine = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $script
    $action = New-ScheduledTaskAction -Execute $hostInfo.Path -Argument $argLine -WorkingDirectory (Get-SbaInstallDir)
    # Repeats with no end date. Started a few minutes out so registering
    # during an install does not fire a refresh into the middle of it.
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) `
                    -RepetitionInterval (New-TimeSpan -Minutes 5)
    $settings = New-ScheduledTaskSettingsSet `
                    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -StartWhenAvailable `
                    -MultipleInstances IgnoreNew `
                    -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $task = New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
                -Description 'SureBackupAutomation: keeps the VM and lab inventory current in the background, at the interval set on Settings > Connections.'
    Register-ScheduledTask -TaskName $script:SbaInventoryTaskName -InputObject $task -Force | Out-Null
    Write-SbaLogInfo -Component 'Schedule' -CorrelationId $CorrelationId -Message 'Background inventory task registered' `
        -Context @{ task = $script:SbaInventoryTaskName; script = $script }
    return (Get-SbaInventoryTask)
}

function Confirm-SbaInventoryTask {
    <#
    .SYNOPSIS
        Registers the inventory task if it is missing or points at another
        copy of the tool. Returns the task, or $null if it could not be done.
    .DESCRIPTION
        Called at console start, so an installation that never had the task
        -- an upgrade, or a registration that failed for lack of rights --
        gains it the next time the console runs with them. Never throws.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    try {
        $want = Join-Path (Get-SbaInstallDir) 'Invoke-SbaInventoryRefresh.ps1'
        $t = Get-SbaInventoryTask
        if ($t -and $t.Arguments -like ('*' + $want + '*')) { return $t }
        return (Register-SbaInventoryTask -CorrelationId $CorrelationId)
    } catch {
        Write-SbaLogWarn -Component 'Schedule' -CorrelationId $CorrelationId `
            -Message 'Background inventory task could not be registered; the console refreshes the inventory itself while it is running' `
            -Context @{ error = $_.Exception.Message }
        return $null
    }
}

function Get-SbaScheduledTask {
    <#
    .SYNOPSIS
        The registered task, or $null. Never throws.
    .DESCRIPTION
        Cached for a few seconds -- see the note above the cache variables for
        why. -Fresh bypasses it, and every writer calls
        Clear-SbaScheduledTaskCache rather than relying on the TTL.
    #>
    [CmdletBinding()]
    param(
        [string]$TaskName = $script:SbaTaskName,
        [switch]$Fresh
    )
    # Only the tool's own task is cached. A caller asking about some other task
    # name is rare enough that giving it the slow, always-correct path costs
    # nothing and removes the need to key the cache.
    $cacheable = ($TaskName -eq $script:SbaTaskName)
    if ($cacheable -and -not $Fresh -and
        ([datetime]::UtcNow - $script:SbaTaskCacheAt).TotalSeconds -lt $script:SbaTaskCacheSeconds) {
        return $script:SbaTaskCache
    }
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        $info = $null
        try { $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop } catch {}

        $trigger = @($t.Triggers)[0]
        $startAt = $null
        $startsOn = $null
        try { if ($trigger -and $trigger.StartBoundary) { $startsOn = [datetime]$trigger.StartBoundary } } catch {}
        # InvariantCulture: this value goes to the console, the operator saves
        # the Schedule page, and it comes back to Register-SbaScheduledTask --
        # which validates it against ^([01]?\d|2[0-3]):[0-5]\d$. Formatted in
        # the host's culture it reads '23.30' on a Finnish server, and saving
        # an unchanged schedule is then rejected as an invalid run time. Round
        # trips have to be written in the language they are read in.
        try { if ($trigger -and $trigger.StartBoundary) {
            $startAt = ([datetime]$trigger.StartBoundary).ToString('HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        } } catch {}

        $action = @($t.Actions)[0]
        $dto = [pscustomobject]@{
            Name            = $t.TaskName
            State           = [string]$t.State
            Enabled         = ([string]$t.State -ne 'Disabled')
            RunAsUser       = $t.Principal.UserId
            RunLevel        = [string]$t.Principal.RunLevel
            TimeOfDay       = $startAt
            StartsOn        = $startsOn
            Execute         = $(if ($action) { $action.Execute } else { $null })
            Arguments       = $(if ($action) { $action.Arguments } else { $null })
            LastRunTime     = $(if ($info) { $info.LastRunTime } else { $null })
            LastTaskResult  = $(if ($info) { $info.LastTaskResult } else { $null })
            NextRunTime     = $(if ($info) { $info.NextRunTime } else { $null })
        }
        if ($cacheable) { $script:SbaTaskCache = $dto; $script:SbaTaskCacheAt = [datetime]::UtcNow }
        return $dto
    } catch {
        # "Not registered" is an answer, and the expensive one to re-ask: the
        # setup checklist and the health page both look for a task that is not
        # there yet, on every load, for as long as the operator has not made
        # one. Cached like any other result.
        if ($cacheable) { $script:SbaTaskCache = $null; $script:SbaTaskCacheAt = [datetime]::UtcNow }
        return $null
    }
}

function Get-SbaScheduleSlots {
    <#
    .SYNOPSIS
        The last week's scheduled runs that were due, newest first, each with
        whether a run was made for it (25/11/2026).
    .DESCRIPTION
        The task starting the run can fail in ways that leave no run and so
        no e-mail: the server off, Windows not starting the task, the runner
        stopping before it opened the run. Nothing on any screen said so.

        Due is every day's time since the task was registered (its
        StartBoundary; changing its time registers it again) and since it was
        last resumed, except in a maintenance window. A slot is judged two
        hours after its time, and nothing is judged while the runner is at
        work or in the first 90 minutes after the server started: a missed
        run is caught up then (StartWhenAvailable). A run started by hand
        that day stands for it, as it does for the runner; Verify now does not.
    #>
    [CmdletBinding()]
    param([datetime]$Now = (Get-Date), $Task, [int]$UptimeMinutes = -1)
    if (-not $PSBoundParameters.ContainsKey('Task')) { $Task = Get-SbaScheduledTask }
    if (-not $Task -or -not $Task.Enabled -or -not $Task.TimeOfDay) { return @() }
    if ($UptimeMinutes -lt 0) { $UptimeMinutes = [int][Math]::Floor([Environment]::TickCount64 / 60000) }
    if ($UptimeMinutes -lt 90 -or [string]$Task.State -eq 'Running') { return @() }
    $tod = [timespan]::Zero
    if (-not [timespan]::TryParse([string]$Task.TimeOfDay, [Globalization.CultureInfo]::InvariantCulture, [ref]$tod)) { return @() }
    $resumed = $null
    try { $v = Get-SbaSetting -Key 'schedule.resumedUtc'; if ($v) { $resumed = ([datetime]$v).ToLocalTime() } } catch {}
    return @(foreach ($i in 0..7) {
        $slot = $Now.Date.AddDays(-$i).Add($tod)
        if ($slot.AddHours(2) -gt $Now) { continue }
        if ($Task.StartsOn -and $slot -lt $Task.StartsOn) { continue }
        if ($resumed -and $slot -lt $resumed) { continue }
        if (Get-SbaMaintenanceWindowFor -Date $slot.Date) { continue }
        $n = [int](Invoke-SbaDbScalar -Sql "SELECT COUNT(*) FROM run WHERE run_date = @d AND trigger <> 'ondemand';" -Params @{ d = $slot.ToString('yyyy-MM-dd') })
        [pscustomobject]@{ Slot = $slot; Missed = ($n -eq 0) }
    })
}

function Get-SbaMissedRun {
    <#
    .SYNOPSIS
        The newest scheduled run that was due, when it was not made; else $null.
    #>
    [CmdletBinding()]
    param([datetime]$Now = (Get-Date), $Task, [int]$UptimeMinutes = -1)
    if (-not $PSBoundParameters.ContainsKey('Task')) { $Task = Get-SbaScheduledTask }
    $slots = @(Get-SbaScheduleSlots -Now $Now -Task $Task -UptimeMinutes $UptimeMinutes)
    if (-not $slots.Count -or -not $slots[0].Missed) { return $null }
    $slot = $slots[0].Slot
    $days = 0; foreach ($s in $slots) { if ($s.Missed) { $days++ } else { break } }
    # Did Windows start the task for it, and how did that end?
    $started = ($Task.LastRunTime -and ([datetime]$Task.LastRunTime) -ge $slot.AddMinutes(-1))
    $why = $(if ($started) {
        'Windows started the task at {0}, but it ended without opening a run: {1}.' -f ([datetime]$Task.LastRunTime).ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture), (Get-SbaTaskResultText -Code $Task.LastTaskResult)
    } else { 'Windows did not start the task: the server was off or asleep at that time, or Task Scheduler held it back.' })
    return [pscustomobject]@{ Slot = $slot; Days = $days; Started = [bool]$started; Why = $why }
}

function Get-SbaTaskResultText {
    <#
    .SYNOPSIS
        Turns the task's Last Run Result into the runner's own meaning.
    #>
    [CmdletBinding()]
    param($Code)
    if ($null -eq $Code) { return 'never run' }
    # Task Scheduler hands the field over as UInt32, so an exit code of -1
    # arrives as 4294967295 and [int] throws -- which took /api/summary, and
    # the whole dashboard, down after setup stopped a running runner
    # (customer, 23/10/2026). Read as the signed value the process returned.
    $n = 0L
    if (-not [long]::TryParse([string]$Code, [ref]$n)) { return ('Exit code {0}' -f $Code) }
    if ($n -gt [int]::MaxValue -and $n -le [uint32]::MaxValue) { $n = $n - 4294967296L }
    if ($n -lt [int]::MinValue -or $n -gt [int]::MaxValue) { return ('Exit code {0}' -f $Code) }
    switch ([int]$n) {
        0       { 'Success - the run completed with no failed VM' }
        1       { 'Completed, but at least one VM FAILED verification' }
        2       { 'Wrong PowerShell host - the runner needs pwsh 7' }
        3       { 'Aborted - the run hit its maximum duration' }
        4       { 'Nothing to do - a run for that day had already finished' }
        5       { 'Nothing to do - another run was already in progress' }
        6       { 'Skipped - maintenance window' }
        7       { 'Completed, but no machine could be verified' }
        # Task Scheduler's own status codes (SCHED_S_*), which it reports in
        # the same field as the runner's exit code. 267014 in particular is
        # what a run stopped from the console or killed at shutdown leaves
        # behind, and "Exit code 267014" told nobody that.
        267008  { 'Ready - has not run since it was registered' }
        267009  { 'Currently running' }
        267010  { 'Disabled' }
        267011  { 'Has not run yet' }
        267012  { 'No more runs are scheduled' }
        267014  { 'Stopped before it finished (terminated by a user or at shutdown)' }
        # The runner was ended from outside: setup stopping it for an
        # upgrade, or the process killed.
        -1      { 'Stopped before it finished (the runner was ended, for example by an upgrade)' }
        default { if ($n -lt 0) { 'Exit code 0x{0:X8}' -f [uint32]($n + 4294967296L) } else { 'Exit code {0}' -f $n } }
    }
}

function Register-SbaScheduledTask {
    <#
    .SYNOPSIS
        Creates or updates the nightly task.
    .DESCRIPTION
        The action always invokes pwsh 7 by absolute path, resolved through
        Resolve-SbaPowerShellHost: the Veeam module requires it, the VBR REST
        TLS handshake requires it, and the vendored SQLite provider is 64-bit
        native so a 32-bit host cannot even open the database.

        Defaults to SYSTEM, which needs no stored password and normally has the
        rights required on a backup server. -RunAsUser with -Password is
        available for environments that require a named service account.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$TaskName = $script:SbaTaskName,
        [string]$TimeOfDay,
        [string]$RunAsUser = 'SYSTEM',
        [string]$Password,
        [int]$Quota,
        [string]$CorrelationId
    )
    if (-not $TimeOfDay) { $TimeOfDay = [string](Import-SbaConfig).run.time }
    if ($TimeOfDay -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') {
        throw ("Run time '{0}' is not valid; use HH:mm (24-hour)." -f $TimeOfDay)
    }

    $hostInfo = Resolve-SbaPowerShellHost
    if (-not $hostInfo.Path) {
        throw ('Cannot register the task: no suitable PowerShell host was found. {0}' -f ($hostInfo.Warnings -join ' '))
    }

    $runner = Join-Path (Get-SbaInstallDir) 'Invoke-SbaRun.ps1'
    if (-not (Test-Path $runner)) { throw ("Runner script not found at {0}" -f $runner) }

    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $runner), '-Trigger', 'schedule')
    if ($Quota -gt 0) { $argList += @('-Quota', $Quota) }

    if (-not $PSCmdlet.ShouldProcess($TaskName, 'Register scheduled task')) { return $null }

    $action  = New-ScheduledTaskAction -Execute $hostInfo.Path -Argument ($argList -join ' ') -WorkingDirectory (Get-SbaInstallDir)

    # -At with only HH:mm lands on TODAY at that time, so registering at 16:06
    # for a 13:30 run leaves a first occurrence that is already in the past.
    # StartWhenAvailable then treats it as a MISSED run, and Task Scheduler
    # fires the catch-up at the next service start: the 2026-09-12 16:06
    # registration produced a 'scheduled' run at 09:08 the next morning, nine
    # minutes after boot and four hours before the configured time.
    #
    # Start at the next occurrence instead. StartWhenAvailable stays on for the
    # case it exists for -- the server genuinely being off at 13:30.
    # InvariantCulture, not $null. A null provider means CurrentCulture, and
    # ':' in a format string means "this culture's time separator" rather than
    # a literal colon. Parsing turns out to be forgiving -- measured on this
    # runtime, ParseExact('23:30','HH:mm',$null) still succeeds under fi-FI --
    # but the FORMATTING direction is not, and the pair has to agree: see
    # Get-SbaScheduledTask, which produces the very string this parses. The
    # format is ours, so the culture must be too, and then neither end depends
    # on which way .NET happens to lean.
    $firstRun = [datetime]::ParseExact($TimeOfDay, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    if ($firstRun -le (Get-Date)) { $firstRun = $firstRun.AddDays(1) }

    $trigger = New-ScheduledTaskTrigger -Daily -At $firstRun

    # A run can legitimately take hours (boot, heartbeat, application tests,
    # teardown, all of them booted together), so the default 3-day limit is fine but the
    # 'stop if runs longer than' default of 72h is left explicit, and multiple
    # instances are forbidden: two rotations at once would fight over the labs.
    $settings = New-ScheduledTaskSettingsSet `
                    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -StartWhenAvailable `
                    -MultipleInstances IgnoreNew `
                    -ExecutionTimeLimit (New-TimeSpan -Hours 12)

    # A paused task stays paused. -Force re-creates it enabled, and since the
    # Schedule page saves each field as it is left (17/10/2026), changing the
    # time of a paused schedule would otherwise quietly resume it.
    $wasPaused = $false
    try { $wasPaused = ([string](Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop).State -eq 'Disabled') } catch {}

    if ($RunAsUser -eq 'SYSTEM' -or $RunAsUser -eq 'NT AUTHORITY\SYSTEM') {
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $task = New-ScheduledTask -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
                    -Description 'SureBackupAutomation scheduled rotation: verifies a slice of the VMware inventory in a Veeam Virtual Lab.'
        Register-ScheduledTask -TaskName $TaskName -InputObject $task -Force | Out-Null
    } else {
        if (-not $Password) { throw 'A password is required when registering the task under a named account.' }
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
            -User $RunAsUser -Password $Password -RunLevel Highest -Force `
            -Description 'SureBackupAutomation scheduled rotation: verifies a slice of the VMware inventory in a Veeam Virtual Lab.' | Out-Null
    }
    if ($wasPaused) { Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null }

    Clear-SbaScheduledTaskCache

    Write-SbaLogInfo -Component 'Schedule' -CorrelationId $CorrelationId -Message 'Scheduled task registered' `
        -Context @{ task = $TaskName; time = $TimeOfDay; user = $RunAsUser; host = $hostInfo.Path }

    return (Get-SbaScheduledTask -TaskName $TaskName)
}

function Unregister-SbaScheduledTask {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$TaskName = $script:SbaTaskName, [string]$CorrelationId)
    if (-not (Get-SbaScheduledTask -TaskName $TaskName -Fresh)) { return $false }
    if (-not $PSCmdlet.ShouldProcess($TaskName, 'Unregister scheduled task')) { return $false }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
    Clear-SbaScheduledTaskCache
    Write-SbaLogInfo -Component 'Schedule' -CorrelationId $CorrelationId -Message 'Scheduled task removed' -Context @{ task = $TaskName }
    return $true
}

function Set-SbaScheduledTaskEnabled {
    <#
    .SYNOPSIS
        Pauses or resumes the nightly task without deleting it.
    .DESCRIPTION
        The third thing an operator needs to do to a schedule, next to
        creating and changing it: stop it firing for a while. Removing the
        task did that already and threw away the run time and the account
        along with it, so coming back meant setting it up again from memory --
        and an operator who is wrong about either gets a run at the wrong hour
        or one that cannot authenticate.

        Disabled is a first-class Task Scheduler state, so this is exactly
        what the Windows console does. Get-SbaScheduledTask already reports it
        (Enabled is false and State reads 'Disabled'), and the health check
        and the setup checklist both read that, so a paused schedule now says
        so everywhere instead of looking registered and healthy while firing
        nothing.

        A run already in progress is NOT touched. Pausing the schedule is a
        statement about future runs; stopping tonight's is Request-SbaRunStop,
        and conflating the two would make a single click do two things an
        operator asked for separately.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][bool]$Enabled,
        [string]$TaskName = $script:SbaTaskName,
        [string]$CorrelationId
    )
    if (-not (Get-SbaScheduledTask -TaskName $TaskName -Fresh)) {
        throw 'The scheduled task is not registered yet, so there is nothing to pause. Create it first.'
    }
    $verb = $(if ($Enabled) { 'Resume scheduled task' } else { 'Pause scheduled task' })
    if (-not $PSCmdlet.ShouldProcess($TaskName, $verb)) { return $null }

    if ($Enabled) { [void](Enable-ScheduledTask  -TaskName $TaskName -ErrorAction Stop) }
    else          { [void](Disable-ScheduledTask -TaskName $TaskName -ErrorAction Stop) }
    Clear-SbaScheduledTaskCache
    # The days it was paused are not missed ones (Get-SbaScheduleSlots).
    if ($Enabled) { try { Set-SbaSetting -Key 'schedule.resumedUtc' -Value ([datetime]::UtcNow.ToString('o')) } catch {} }

    Write-SbaLogWarn -Component 'Schedule' -CorrelationId $CorrelationId `
        -Message $(if ($Enabled) { 'Scheduled task resumed' } else { 'Scheduled task paused; no run will fire until it is resumed' }) `
        -Context @{ task = $TaskName; enabled = $Enabled }

    return (Get-SbaScheduledTask -TaskName $TaskName -Fresh)
}

function Start-SbaRunProcess {
    <#
    .SYNOPSIS
        Spawns the runner as a detached child process.
    .DESCRIPTION
        The fallback for "Run now" when no task is registered, and the way the
        web UI keeps a run out of its own process: a nightly run can take
        hours, so it must never occupy the HTTP listener.

        Console output is captured to data\runlogs\, matching the pattern the
        diagnostic bundle collects.
    #>
    [CmdletBinding()]
    param(
        [int]$Quota,
        # Verify exactly these machines. The runner treats it as an explicit
        # request: no draw, and the once-a-day guard does not apply.
        [int[]]$VmId,
        # Machine id -> the lab shown for it (Get-SbaPlacementPlan -PreferLab).
        [hashtable]$VmLab = @{},
        [switch]$Force,
        [string]$CorrelationId
    )
    $hostInfo = Resolve-SbaPowerShellHost
    if (-not $hostInfo.Path) { throw ('No suitable PowerShell host found. {0}' -f ($hostInfo.Warnings -join ' ')) }

    $runner = Join-Path (Get-SbaInstallDir) 'Invoke-SbaRun.ps1'
    $runId  = '{0}-{1}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'), (New-SbaCorrelationId)
    $outLog = Join-Path (Get-SbaRunlogDir) ('.runlog-{0}.log' -f $runId)
    $errLog = Join-Path (Get-SbaRunlogDir) ('.runlog-{0}.err' -f $runId)

    $onDemand = ($VmId -and @($VmId).Count -gt 0)
    $trigger  = $(if ($onDemand) { 'ondemand' } else { 'manual' })
    $argList  = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $runner), '-Trigger', $trigger)
    if ($Quota -gt 0) { $argList += @('-Quota', $Quota) }
    if ($onDemand)    { $argList += @('-VmId', (@($VmId) -join ',')) }
    if ($onDemand -and $VmLab.Count) { $argList += @('-VmLab', (@($VmLab.Keys | Sort-Object | ForEach-Object { '{0}:{1}' -f [int]$_, [int]$VmLab[$_] }) -join ',')) }
    if ($Force)  { $argList += '-Force' }


    $p = Start-Process -FilePath $hostInfo.Path -ArgumentList $argList `
            -WorkingDirectory (Get-SbaInstallDir) `
            -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
            -WindowStyle Hidden -PassThru

    Write-SbaLogInfo -Component 'Schedule' -CorrelationId $CorrelationId -Message 'Run process spawned' `
        -Context @{ pid = $p.Id; quota = $Quota; runlog = (Split-Path -Leaf $outLog)
                    machines = $(if ($onDemand) { @($VmId).Count } else { 0 }) }

    return [pscustomobject]@{ Pid = $p.Id; RunLog = $outLog; ErrLog = $errLog }
}

# endregion
