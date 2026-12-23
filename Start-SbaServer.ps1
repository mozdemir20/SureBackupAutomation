<#
.SYNOPSIS
    SureBackupAutomation web UI and REST API.

.DESCRIPTION
    A single long-lived HttpListener process serving the static UI from webui\
    and a JSON API under /api/. No build step, no npm, no external runtime:
    the same air-gapped-friendly shape as the sibling stallwatch project.

    Deliberately long-lived rather than per-request: the first Veeam PowerShell
    cmdlet call in a process costs about 9.5 seconds while the connection to
    the backup service is established, and only 86 ms afterwards. A design that
    spawned pwsh per request would make every page load unusable.

    That first-call cost is worse than it looks. Measured on this server, the
    first inventory refresh a process runs takes 61 s and every one after it
    takes 3 s: 9.5 s of connect, plus about 47 s inside a single
    Get-VBRViVirtualLabConfiguration call for one of the two labs -- the other
    lab answers the same call in 250 ms. Both costs are Veeam-side and paid
    once per process, which is the strongest argument for this process staying
    up rather than being restarted per refresh.

    Verification runs do NOT happen here. They are a detached child process
    (Invoke-SbaRun.ps1), normally started by the Windows Scheduled Task, so a
    run survives this process being closed and never blocks the listener. The
    UI observes runs through the database.

.PARAMETER Port
    TCP port. Defaults to config.json server.port (8090).

.PARAMETER Bind
    Host to bind. Defaults to config.json server.host (localhost).
    Binding anything other than localhost exposes VBR and vCenter credentials
    management to the network and is refused unless -AllowRemote is passed.

.EXAMPLE
    pwsh -File Start-SbaServer.ps1
#>
[CmdletBinding()]
param(
    [int]$Port,
    [string]$Bind,
    [switch]$AllowRemote,
    [switch]$NoBrowser,
    # Internal: set on the copy this script restarts as administrator, so a
    # restart that comes back still unelevated stops instead of looping.
    [switch]$Relaunched,
    # Internal: the data directory of the copy that restarted itself as
    # administrator. Start-Process -Verb RunAs does not hand the environment
    # over, so $env:SBA_DATA_DIR was lost on the way and a test console on a
    # scratch database came back up on the real one (19/11/2026).
    [string]$DataDir
)

if ($DataDir) { $env:SBA_DATA_DIR = $DataDir }

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Every timestamp this process writes is a machine-readable string, so the
# machine's regional settings must not reach it. Measured 2026-09-24 on this
# runtime, with the exact formats used throughout:
#
#   fi-FI   ToString('yyyy-MM-ddTHH:mm:ss.fffZ')  ->  2026-09-24T23.30.45.123Z
#   ar-SA   ToString('yyyy-MM-dd')                ->  1448-04-13   (Hijri)
#   th-TH   ToString('yyyy-MM-dd')                ->  2569-09-24   (Buddhist)
#
# ':' in a format string means "this culture's time separator", and the year,
# month and day come from the culture's CALENDAR. So on a Finnish server every
# started_utc, ended_utc and heartbeat_utc would be written with dots, and on
# a Saudi or Thai one run.run_date -- which the rotation compares against the
# cycle period and against today -- would be written in a different calendar
# altogether. Nothing would throw; the dates would simply be wrong, and the
# sweep would quietly stop finding the day it had just recorded.
#
# Set here rather than fixed at all forty-odd call sites: this is a property of
# the process, one line cannot be forgotten by the next person to format a
# date, and it covers DefaultThreadCurrentCulture so anything the runtime
# starts later inherits it. CurrentUICulture is deliberately left alone --
# exception messages stay in the operator's language.
[System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
[System.Threading.Thread]::CurrentThread.CurrentCulture         = [System.Globalization.CultureInfo]::InvariantCulture

$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

# BEFORE the import, not after. The manifest declares PowerShellVersion 7.0, so
# under Windows PowerShell 5.1 Import-Module throws its own error first and the
# operator never sees the sentence that tells them what to do about it.
if ($PSVersionTable.PSVersion.Major -lt 6) {
    # Parentheses around the whole concatenation: -f binds tighter than +, so
    # without them only the last fragment is formatted and {0} reaches the
    # operator as literal text.
    Write-Error (('SureBackupAutomation requires PowerShell 7. This host is PowerShell {0}. ' +
                  'Start it with pwsh.exe, or use the Start Menu shortcut, which finds it for you.') `
                  -f $PSVersionTable.PSVersion)
    exit 2
}

Import-Module (Join-Path $scriptRoot 'src\Sba.psd1') -Force -ErrorAction Stop

[void](Initialize-SbaDb)
Set-SbaLogConfigFromConfig

# Pre-1.1 installs kept one vCenter password under a fixed name; 1.1 keys it by
# host. Without this an upgrade looks like a credential loss.
Update-SbaVCenterSecrets -Config (Import-SbaConfig)

# Re-assert the credential store's ACL. The install hook grants BUILTIN\Users
# modify on the whole data tree with icacls /T, which on an UPGRADE lands an
# explicit ACE on an existing data\.secrets and undoes the lockdown that
# Set-SbaSecret applied -- and the DPAPI scope is LocalMachine by necessity, so
# read access is decrypt access. Until now nothing restored it until the next
# time somebody happened to save a password.
#
# Only when elevated. An unelevated start is about to restart itself as
# administrator (see "Elevated?" below), and both this and the inventory task
# need those rights -- tried unelevated they only left two WARN lines in every
# customer bundle ("SeSecurityPrivilege", "Access is denied").
$isElevated = ([System.Security.Principal.WindowsPrincipal][System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
                  [System.Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isElevated) { [void](Protect-SbaSecretStore) }

$cfg = Import-SbaConfig
if (-not $Port) { $Port = [int](Get-SbaOrElse $cfg.server.port 8090) }
if (-not $Bind) { $Bind = [string](Get-SbaOrElse $cfg.server.host 'localhost') }

if ($Bind -notin @('localhost', '127.0.0.1') -and -not $AllowRemote) {
    # There IS a login now (see Sba.Auth.psm1), but there is still no TLS: the
    # listener speaks plain HTTP, so binding the network would put the console
    # password itself on the wire in clear. The gate stays.
    Write-Error (("Refusing to bind '{0}'. The console signs users in over plain HTTP and manages VBR and " +
                  "vCenter credentials, so it must stay on localhost. Pass -AllowRemote only behind a " +
                  "reverse proxy that terminates TLS.") -f $Bind)
    exit 2
}

$serverStart = Get-Date

# The last runner this server spawned. Held in memory only: it exists to cover
# the first minute of a run, before the run row is written, and a server
# restart in that window simply falls back to what the database says.
$script:SbaLastSpawn = $null
# Veeam's Credentials Manager list, for /api/veeam/credentials.
$script:SbaCredCache = $null
$webRoot     = Join-Path $scriptRoot 'webui'

# A run left 'running' by a killed process would otherwise block the next run
# and show a phantom run in progress.
[void](Repair-SbaStaleRuns)

# The background inventory task, which keeps the inventory current while this
# console is closed. Registered here if it is missing, so an upgrade gains it
# the first time the console starts with the rights to create it.
if ($isElevated) { [void](Confirm-SbaInventoryTask) }

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------

$mime = @{
    '.html' = 'text/html; charset=utf-8'
    '.js'   = 'application/javascript; charset=utf-8'
    '.css'  = 'text/css; charset=utf-8'
    '.json' = 'application/json; charset=utf-8'
    '.svg'  = 'image/svg+xml'
    '.png'  = 'image/png'
    '.ico'  = 'image/x-icon'
    '.woff2'= 'font/woff2'
    '.map'  = 'application/json'
}

function Send-Json {
    param($Response, $Data, [int]$Status = 200)
    # -InputObject rather than a pipe, and -Depth 12.
    #
    # Piping an EMPTY array to ConvertTo-Json emits nothing at all, so $json
    # becomes $null and GetBytes($null) throws -- every endpoint that returned
    # an empty list (no runs yet, no matching VMs) answered HTTP 500 instead of
    # []. -InputObject serializes the array as a value, so @() becomes '[]'.
    #
    # Depth 12 because run and plan payloads nest several objects deep and the
    # default of 2 silently replaces the rest with type names.
    $json = if ($null -eq $Data) { 'null' } else { ConvertTo-Json -InputObject $Data -Depth 12 -Compress }
    if ($null -eq $json) { $json = 'null' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Response.StatusCode  = $Status
    $Response.ContentType = 'application/json; charset=utf-8'
    $Response.Headers.Add('Cache-Control', 'no-store')
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-Text {
    param($Response, [string]$Text, [string]$ContentType = 'text/plain; charset=utf-8', [int]$Status = 200)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $Response.StatusCode  = $Status
    $Response.ContentType = $ContentType
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Send-Error {
    param($Response, [string]$Message, [int]$Status = 500)
    Send-Json -Response $Response -Data ([pscustomobject]@{ error = $Message }) -Status $Status
}

function Send-ErrorAndLog {
    <#
        One correlated log line per failed request, with the full inner
        exception chain flattened: a bare .Message on a Veeam or SQLite failure
        is usually the least informative part of it.
    #>
    param($Response, $ErrorRecord, [string]$Component = 'Server', [string]$Cid, [int]$Status = 500)
    # The browser went away mid-answer -- F5 during a load, a closed tab.
    # Nothing failed on this side and there is nobody left to answer, so it is
    # a debug line, not an ERROR for a support bundle to count against us.
    for ($x = $ErrorRecord.Exception; $x; $x = $x.InnerException) {
        if ($x -is [System.Net.HttpListenerException] -and $x.ErrorCode -in @(64, 995, 1229)) {
            Write-SbaLogDebug -Component $Component -CorrelationId $Cid -Message 'Client disconnected before the answer was sent' -Context @{ code = $x.ErrorCode }
            return
        }
    }
    # A request whose own input could not be used -- "abc" where a number
    # goes, a scope that does not exist -- is the caller's mistake: a 400 with
    # the reason, and a warning rather than an error in the log. Everything
    # else is ours, and stays a logged 500.
    if ($Status -eq 500) {
        for ($x = $ErrorRecord.Exception; $x; $x = $x.InnerException) {
            if ($x -is [System.Management.Automation.ParameterBindingException] -or
                $x -is [System.Management.Automation.ValidationMetadataException] -or
                $x -is [System.Management.Automation.PSInvalidCastException] -or
                $x -is [System.FormatException]) {
                Write-SbaLogWarn -Component $Component -CorrelationId $Cid -Message 'Request refused: unusable input' -Context @{ error = $ErrorRecord.Exception.Message }
                Send-Error -Response $Response -Message ('The request could not be used: ' + $ErrorRecord.Exception.Message) -Status 400
                return
            }
        }
    }
    $chain = New-Object System.Collections.Generic.List[string]
    $ex = $ErrorRecord.Exception
    while ($ex) { [void]$chain.Add(('{0}: {1}' -f $ex.GetType().Name, $ex.Message)); $ex = $ex.InnerException }
    Write-SbaLogError -Component $Component -CorrelationId $Cid `
        -Message ($chain -join '  ||  ') -ErrorRecord $ErrorRecord
    Send-Error -Response $Response -Message $ErrorRecord.Exception.Message -Status $Status
}

# The Virtual Labs page: each lab with what it has been doing. Activity is a
# page concern, so it is joined here rather than in Get-SbaLabs, which
# placement calls on every run.
function Get-SbaLabsForPage {
    $act = @{}
    try { $act = Get-SbaLabActivity } catch { Write-SbaLogWarn -Component 'Server' -Message 'Lab activity could not be read' -Context @{ error = $_.Exception.Message } }
    # Only labs VBR still has. A lab deleted in VBR keeps its row -- run
    # history points at it -- but used to stay on the page for good, as an
    # ordinary-looking bench: three test labs created and removed on
    # 01/10/2026 showed as five labs against VBR's two.
    foreach ($l in @(Get-SbaLabs | Where-Object { $_.IsPresent })) {
        $a = $act[[int]$l.Id]
        $l | Add-Member -NotePropertyName Activity -NotePropertyValue $(if ($a) { $a } else { [pscustomobject]@{ Tests = 0; Passed = 0; Warned = 0; Failed = 0; AvgMinutes = $null; LastUsedUtc = $null; Now = $null; Queued = 0; RunTotal = 0; RunDone = 0; Recent = @() } }) -Force
        $l
    }
}

function Send-StreamFile {
    param($Response, [string]$Path, [string]$ContentType, [string]$Filename)
    $fi = Get-Item -LiteralPath $Path
    $Response.StatusCode      = 200
    $Response.ContentType     = $ContentType
    $Response.ContentLength64 = $fi.Length
    if ($Filename) { $Response.Headers.Add('Content-Disposition', ('attachment; filename="{0}"' -f $Filename)) }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] 65536
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) { $Response.OutputStream.Write($buf, 0, $n) }
    } finally { $fs.Dispose() }
}

# ---------------------------------------------------------------------------
# Inventory refresh worker
# ---------------------------------------------------------------------------
#
# A refresh used to run on the listener thread, streaming its progress down
# the response. That was the only shape that worked while this process could
# serve one request at a time -- and it meant that for the whole refresh,
# minutes on a large estate, the console answered nothing else. F5 during a
# refresh was a blank page until it finished; not even the stylesheet came
# back.
#
# The refresh now runs in a runspace of its own, created on the first refresh
# and kept for the life of the process. Kept, not recreated, because the Veeam
# connection and the first Get-VBRViVirtualLabConfiguration are paid once per
# session (61 s for the first refresh here, 3 s for every one after it) -- the
# reason this server is long-lived in the first place. The listener starts it,
# returns at once, and answers polls for its progress from a synchronized
# event list, while serving everything else as normal.
$script:SbaRefresh = [hashtable]::Synchronized(@{
    State     = 'idle'      # idle | running | done | error
    Cid       = $null
    StartedAt = $null
    EndedAt   = $null
    Events    = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
    Settled   = $true       # the listener has acted on the last outcome
    Trigger   = $null       # manual | auto
})
$script:SbaRefreshWorker = $null   # @{ Runspace; PowerShell; Handle }

# The plan is sent before any work starts, so the UI can show every
# step and which of them are still outstanding -- not just the one
# running now.
$script:SbaRefreshPlan = @(
    @{ key = 'veeam';   label = 'Veeam PowerShell';      hint = 'Lab configuration; the first call also opens the connection' }
    @{ key = 'labs';    label = 'Virtual labs';          hint = 'Datastore free space and host state' }
    @{ key = 'vbr';     label = 'Protected machines';    hint = 'Backups, restore points and disk sizes' }
    @{ key = 'vcenter'; label = 'vCenter machines';      hint = 'vCPU, memory, power state, folders and tags' }
    @{ key = 'rp';      label = 'Restorability';         hint = 'Restore points matched to machines' }
    @{ key = 'persist'; label = 'Write inventory';       hint = 'One transaction; manual choices kept' }
    @{ key = 'jobs';    label = 'Backup job names';      hint = 'Resolved in bulk' }
    @{ key = 'stale';   label = 'Leftover backup data';  hint = 'Machines left in a backup after leaving its job' }
)

function Get-SbaRefreshRunspace {
    if ($script:SbaRefreshWorker -and $script:SbaRefreshWorker.Runspace.RunspaceStateInfo.State -eq 'Opened') {
        return $script:SbaRefreshWorker.Runspace
    }
    $rs = [runspacefactory]::CreateRunspace()
    # One thread for the runspace's whole life: the Veeam session it opens is
    # the thing being kept warm.
    $rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param([string]$Root)
        $ErrorActionPreference = 'Stop'
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
        Import-Module (Join-Path $Root 'src\Sba.psd1') -Force -ErrorAction Stop
        [void](Initialize-SbaDb)
        Set-SbaLogConfigFromConfig
    }).AddArgument($scriptRoot)
    [void]$ps.Invoke()
    $ps.Dispose()
    $script:SbaRefreshWorker = @{ Runspace = $rs; PowerShell = $null; Handle = $null }
    return $rs
}

function Start-SbaRefreshWorker {
    param([string]$Cid, [ValidateSet('manual','auto')][string]$Trigger = 'manual')
    $st = $script:SbaRefresh
    $st.Events.Clear()
    [void]$st.Events.Add(@{ type = 'plan'; steps = $script:SbaRefreshPlan; correlationId = $Cid })
    $st.Cid       = $Cid
    $st.Trigger   = $Trigger
    $st.StartedAt = Get-Date
    $st.EndedAt   = $null
    $st.Settled   = $false
    $st.State     = 'running'
    try {
        $rs = Get-SbaRefreshRunspace
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript({
            param($St, [string]$Cid)
            $emit = { param($e) [void]$St.Events.Add($e) }.GetNewClosure()
            $sw = [Diagnostics.Stopwatch]::StartNew()
            try {
                # Queues behind a refresh already running elsewhere -- the
                # background task, a verification run's -- rather than
                # writing the same rows at the same time. Fifteen minutes is
                # far longer than any refresh measured here.
                $r = Invoke-SbaInventoryRefresh -CorrelationId $Cid -Progress $emit -WaitSeconds 900
                if (-not $r) { throw 'Another inventory refresh has been running for more than 15 minutes; try again when it has finished.' }
                $sw.Stop()
                [void]$St.Events.Add(@{ type = 'done'; elapsedMs = $sw.ElapsedMilliseconds; labs = $r.Labs; vms = $r.Vms })
                $St.State = 'done'
            } catch {
                Write-SbaLogError -Component 'Inventory' -CorrelationId $Cid `
                    -Message 'Inventory refresh failed' -ErrorRecord $_
                [void]$St.Events.Add(@{ type = 'error'; message = $_.Exception.Message })
                $St.State = 'error'
            } finally {
                $St.EndedAt = Get-Date
            }
        }).AddArgument($st).AddArgument($Cid)
        $script:SbaRefreshWorker.PowerShell = $ps
        $script:SbaRefreshWorker.Handle     = $ps.BeginInvoke()
    } catch {
        # The worker itself could not start (the module failed to load in
        # it, say). Reported the same way a failed refresh is.
        Write-SbaLogError -Component 'Inventory' -CorrelationId $Cid `
            -Message 'Inventory refresh worker could not start' -ErrorRecord $_
        [void]$st.Events.Add(@{ type = 'error'; message = ('The refresh could not start: ' + $_.Exception.Message) })
        $st.State   = 'error'
        $st.EndedAt = Get-Date
    }
}

function Get-SbaLastRefreshUtc {
    # Stored as JSON, and ConvertFrom-Json turns an ISO string back into a
    # [datetime] -- so both shapes are accepted.
    $v = $null
    try { $v = Get-SbaSetting -Key 'inventory.lastRefreshUtc' } catch {}
    if (-not $v) { return $null }
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse([string]$v, [Globalization.CultureInfo]::InvariantCulture,
                             [Globalization.DateTimeStyles]::RoundtripKind, [ref]$d)) { return $d.ToUniversalTime() }
    return $null
}

function Get-SbaAutoRefreshMinutes {
    $m = 60
    try { $m = [int](Get-SbaSetting -Key 'inventory.autoRefreshMinutes') } catch {}
    return [Math]::Max(0, $m)
}

# ---- Veeam probes for the alerts, in the background ------------------------
# Two alerts ask Veeam PowerShell (mount servers, third-party SureBackup
# jobs). The first Veeam call in a process loads the module -- measured 13 s
# -- and this listener answers one request at a time, so doing it inline froze
# the console for that long after every start. They run here instead, in a
# runspace of their own that stays warm (0.7 s a pass), and the answers are
# stored into the alert cache; the request thread only ever reads them.
$script:SbaVeeamProbe = @{ Runspace = $null; PowerShell = $null; Handle = $null; LastStart = [datetime]::MinValue; Wanted = $false }

# ---- is a runner of THIS installation running? ------------------------------
# The run's database row appears only after the runner's own inventory
# refresh, a minute or more after it starts; until then only the process says
# a run is under way. Any runner counts -- spawned here, by the Scheduled
# Task, or from another browser -- as long as it is this installation's
# script. Cached for five seconds: the lookup is ~80 ms.
$script:SbaRunnerCache = @{ At = [datetime]::MinValue; Value = $null }
function Reset-SbaRunnerCache { $script:SbaRunnerCache = @{ At = [datetime]::MinValue; Value = $null } }
function Get-SbaRunnerProcess {
    $c = $script:SbaRunnerCache
    if (((Get-Date) - $c.At).TotalSeconds -lt 5) { return $c.Value }
    $mine = Join-Path $scriptRoot 'Invoke-SbaRun.ps1'
    $found = $null
    try {
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' AND CommandLine LIKE '%Invoke-SbaRun.ps1%'" -ErrorAction Stop)) {
            if ([string]$p.CommandLine -and ([string]$p.CommandLine).IndexOf($mine, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $found = [pscustomobject]@{ Pid = [int]$p.ProcessId; StartedUtc = ([datetime]$p.CreationDate).ToUniversalTime().ToString('o') }
                break
            }
        }
    } catch {}
    $script:SbaRunnerCache = @{ At = Get-Date; Value = $found }
    return $found
}

function Start-SbaVeeamProbe {
    $p = $script:SbaVeeamProbe
    if ($p.Handle) { $p.Wanted = $true; return }            # one at a time; run again when this one lands
    $p.Wanted = $false
    try {
        if (-not $p.Runspace -or $p.Runspace.RunspaceStateInfo.State -ne 'Opened') {
            $rs = [runspacefactory]::CreateRunspace()
            $rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
            $rs.Open()
            $p.Runspace = $rs
        }
        $ps = [powershell]::Create()
        $ps.Runspace = $p.Runspace
        [void]$ps.AddScript({
            param([string]$Root)
            $ErrorActionPreference = 'Stop'
            if (-not (Get-Module Sba)) {
                Import-Module (Join-Path $Root 'src\Sba.psd1') -Force -ErrorAction Stop
                [void](Initialize-SbaDb)
                Set-SbaLogConfigFromConfig
            }
            if (-not [string](Import-SbaConfig).vbr.username) { return $null }
            $out = @{ mount = $null; conflicts = $null }
            try { $out.mount = Get-SbaVeeamMountServers } catch {}
            try { $out.conflicts = @(Get-SbaVeeamJobConflicts) } catch {}
            return $out
        }).AddArgument($scriptRoot)
        $p.PowerShell = $ps
        $p.Handle = $ps.BeginInvoke()
        $p.LastStart = Get-Date
    } catch {
        Write-SbaLogWarn -Component 'Server' -Message 'Background Veeam probe could not start' -Context @{ error = $_.Exception.Message }
        $p.Handle = $null
    }
}

function Receive-SbaVeeamProbe {
    $p = $script:SbaVeeamProbe
    if ($p.Handle -and $p.Handle.IsCompleted) {
        try {
            $r = @($p.PowerShell.EndInvoke($p.Handle)) | Select-Object -Last 1
            if ($r -is [hashtable]) {
                if ($null -ne $r.mount)     { Set-SbaCachedProbe -Key 'veeam.mountServers' -Value $r.mount }
                if ($null -ne $r.conflicts) { Set-SbaCachedProbe -Key 'veeam.jobConflicts' -Value (, @($r.conflicts)) }
            }
        } catch {
            Write-SbaLogWarn -Component 'Server' -Message 'Background Veeam probe failed' -Context @{ error = $_.Exception.Message }
        } finally {
            try { $p.PowerShell.Dispose() } catch {}
            $p.PowerShell = $null; $p.Handle = $null
        }
        if ($p.Wanted) { Start-SbaVeeamProbe }
    }
    # Kept fresher than the cache's ten minutes, so the page never sees it expire.
    if (-not $p.Handle -and ((Get-Date) - $p.LastStart).TotalMinutes -ge 8) { Start-SbaVeeamProbe }
}

$script:SbaAutoRefresh = @{
    # The first check is two minutes after start: long enough for the page an
    # operator is opening to be served first, soon enough to warm Veeam.
    FirstCheck  = (Get-Date).AddMinutes(2).ToUniversalTime()
    NextCheck   = (Get-Date).AddMinutes(2)
    LastAttempt = $null
    # The background Scheduled Task, looked up at most every ten minutes
    # (it is a CIM round trip). While it exists and is enabled it owns the
    # timer, and the console's own timer stands down: one owner, one set of
    # log lines. The console's timer is the fallback for an installation
    # whose task could not be registered.
    Task        = $null
    TaskAt      = [datetime]::MinValue
}

function Get-SbaInventoryTaskCached {
    $a = $script:SbaAutoRefresh
    if (((Get-Date) - $a.TaskAt).TotalMinutes -ge 10) {
        $a.Task   = Get-SbaInventoryTask
        $a.TaskAt = Get-Date
    }
    return $a.Task
}

function Test-SbaInventoryTaskOwnsTimer {
    $t = Get-SbaInventoryTaskCached
    return [bool]($t -and $t.Enabled)
}

function Get-SbaNextAutoRefreshUtc {
    $mins = Get-SbaAutoRefreshMinutes
    if ($mins -le 0) { return $null }
    $from = Get-SbaLastRefreshUtc
    $att  = $script:SbaAutoRefresh.LastAttempt
    if ($att -and (-not $from -or $att -gt $from)) { $from = $att }
    # The task fires every five minutes and refreshes once the interval has
    # passed, so "due" is simply last + interval (or now, if never).
    if (Test-SbaInventoryTaskOwnsTimer) {
        if (-not $from) { return [DateTime]::UtcNow }
        return $from.AddMinutes($mins)
    }
    $first = $script:SbaAutoRefresh.FirstCheck
    if (-not $from) { return $first }
    $next = $from.AddMinutes($mins)
    if ($next -lt $first) { return $first }
    return $next
}

# ---- the hourly refresh ----------------------------------------------------
#
# The console keeps the inventory current by itself, so every page reads what
# the last refresh stored and nobody has to remember to press a button. It is
# only possible because the refresh no longer runs on the listener thread: on
# the old design an hourly refresh would have frozen the console for minutes
# every hour. It also keeps the worker's Veeam session warm, so the first
# refresh an operator asks for is not the one that pays the 61 s connect.
#
# Counted from the last refresh of ANY kind -- a manual one, a verification
# run's own -- so it never repeats work somebody has just done. Skipped while
# a verification run is live: the run refreshed at its start and is now
# driving Veeam. A failed attempt waits a full interval before the next one,
# so an unreachable VBR is not asked again every minute.
function Invoke-SbaAutoRefreshTick {
    if ((Get-Date) -lt $script:SbaAutoRefresh.NextCheck) { return }
    $script:SbaAutoRefresh.NextCheck = (Get-Date).AddSeconds(60)
    try {
        # A refresh nobody was watching still gets its caches settled.
        if ($script:SbaRefresh.State -ne 'running' -and -not $script:SbaRefresh.Settled) { [void](Get-SbaRefreshStatus -Brief) }
        if ($script:SbaRefresh.State -eq 'running') { return }
        if (Test-SbaInventoryTaskOwnsTimer) { return }
        $due = Get-SbaNextAutoRefreshUtc
        if (-not $due -or [DateTime]::UtcNow -lt $due) { return }
        # Nothing to refresh from until VBR has been set up.
        if (-not [string](Import-SbaConfig).vbr.username) { return }
        $live = @(Invoke-SbaDbQuery -Sql "SELECT id FROM run WHERE status = 'running' LIMIT 1;")
        if ($live.Count) { return }

        $script:SbaAutoRefresh.LastAttempt = [DateTime]::UtcNow
        $cid = New-SbaCorrelationId
        Write-SbaLogInfo -Component 'Inventory' -CorrelationId $cid -Message 'Automatic inventory refresh started' `
            -Context @{ intervalMinutes = (Get-SbaAutoRefreshMinutes) }
        Start-SbaRefreshWorker -Cid $cid -Trigger 'auto'
    } catch {
        Write-SbaLogWarn -Component 'Inventory' -Message 'Automatic inventory refresh could not be started' `
            -Context @{ error = $_.Exception.Message }
    }
}

function Get-SbaRefreshStatus {
    param([int]$Since = 0, [switch]$Brief)
    $st = $script:SbaRefresh

    # The first poll to see the refresh finished tidies up after it: the
    # worker's pipeline is disposed (the runspace is kept), and every cached
    # probe in THIS runspace is dropped, since the refresh has just changed
    # what the alerts would say.
    if ($st.State -ne 'running' -and -not $st.Settled) {
        $st.Settled = $true
        Clear-SbaProbeCache
        Start-SbaVeeamProbe
        $w = $script:SbaRefreshWorker
        if ($w -and $w.PowerShell) {
            try { [void]$w.PowerShell.EndInvoke($w.Handle) } catch {}
            try { $w.PowerShell.Dispose() } catch {}
            $w.PowerShell = $null; $w.Handle = $null
        }
    }

    $all = $st.Events.ToArray()
    if ($Since -lt 0 -or $Since -gt $all.Count) { $Since = 0 }
    $new = if ($Brief) { @() } elseif ($Since -lt $all.Count) { $all[$Since..($all.Count - 1)] } else { @() }
    $last = Get-SbaLastRefreshUtc
    $next = Get-SbaNextAutoRefreshUtc
    return [pscustomobject]@{
        state           = $st.State
        trigger         = $st.Trigger
        correlationId   = $st.Cid
        lastRefreshUtc  = $(if ($last) { $last.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
        nextAutoUtc     = $(if ($next) { $next.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null })
        intervalMinutes = Get-SbaAutoRefreshMinutes
        # Who keeps the inventory current: 'task' (the Scheduled Task, whether
        # or not this console is open) or 'console' (only while it runs).
        autoOwner       = $(if (Test-SbaInventoryTaskOwnsTimer) { 'task' } else { 'console' })
        elapsedMs     = $(if ($st.StartedAt) {
                            [int](((Get-SbaOrElse $st.EndedAt (Get-Date)) - $st.StartedAt).TotalMilliseconds)
                         } else { 0 })
        events        = @($new)
        next          = $all.Count
    }
}

# A body larger than this is refused (413) before it is read in full
# (23/11/2026): the listener is one process, and an unbounded body could fill
# its memory. The largest real one is a PDF export's document, given more.
$script:SbaMaxBodyBytes = 8MB
$script:SbaMaxExportBodyBytes = 64MB

function Read-RequestJson {
    param($Request, [long]$MaxBytes = $script:SbaMaxBodyBytes)
    if (-not $Request.HasEntityBody) { return $null }
    if ($Request.ContentLength64 -gt $MaxBytes) { throw [System.IO.InvalidDataException]::new('too large') }
    # Read no further than the limit, also when the length was not given
    # (a chunked body).
    $ms = New-Object System.IO.MemoryStream
    try {
        $buf = New-Object byte[] 65536
        while (($n = $Request.InputStream.Read($buf, 0, $buf.Length)) -gt 0) {
            if ($ms.Length + $n -gt $MaxBytes) { throw [System.IO.InvalidDataException]::new('too large') }
            $ms.Write($buf, 0, $n)
        }
        $enc = $(if ($Request.ContentEncoding) { $Request.ContentEncoding } else { [Text.Encoding]::UTF8 })
        $raw = $enc.GetString($ms.ToArray())
        if (-not $raw) { return $null }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    } finally { $ms.Dispose() }
}

# Where a change may come from (23/11/2026). The session cookie is
# SameSite=Strict, but "site" ignores the port: a page served by any other
# program on this server (http://localhost:8080) is the same site, so the
# browser sent it the cookie, and its form or script could change this
# console. A change is now refused when the browser says it comes from
# another origin: Sec-Fetch-Site (every current browser) is 'same-site' or
# 'cross-site', or, without it, an Origin whose host and port are not this
# console's (the Host the browser asked for, or the one a proxy passes on in
# X-Forwarded-Host). A request with neither header is not from a browser
# page (a script on the server) and is judged by its session as before.
function Test-SbaForeignOrigin {
    param($Request)
    $sfs = [string]$Request.Headers['Sec-Fetch-Site']
    if ($sfs) { return ($sfs -in @('same-site', 'cross-site')) }
    $origin = [string]$Request.Headers['Origin']
    if (-not $origin -or $origin -eq 'null') { return [bool]($origin -eq 'null') }
    $u = $null
    if (-not [Uri]::TryCreate($origin, [UriKind]::Absolute, [ref]$u)) { return $true }
    $auth = $u.Authority.ToLowerInvariant()
    $ok = @([string]$Request.Headers['Host'], [string]$Request.Headers['X-Forwarded-Host']) |
        Where-Object { $_ } | ForEach-Object { ($_ -split ',')[0].Trim().ToLowerInvariant() }
    return -not ($ok -contains $auth -or $ok -contains $u.Host.ToLowerInvariant())
}

# Failed sign-ins per address (23/11/2026). Each account already locks after
# repeated failures; this also stops one address from trying many accounts,
# and spares the listener the cost of hashing endless guesses. Kept in memory:
# a restart clears it.
$script:SbaLoginFails = @{}
$script:SbaLoginFailLimit = 20
$script:SbaLoginFailWindowMin = 10
function Get-SbaLoginBlockMinutes {
    param([string]$Remote)
    $now = [datetime]::UtcNow
    $l = @($script:SbaLoginFails[$Remote] | Where-Object { $_ -gt $now.AddMinutes(-$script:SbaLoginFailWindowMin) })
    $script:SbaLoginFails[$Remote] = $l
    if ($l.Count -lt $script:SbaLoginFailLimit) { return 0 }
    return [Math]::Max(1, [int][Math]::Ceiling(($l[0].AddMinutes($script:SbaLoginFailWindowMin) - $now).TotalMinutes))
}
function Add-SbaLoginFailure {
    param([string]$Remote)
    $script:SbaLoginFails[$Remote] = @(@($script:SbaLoginFails[$Remote]) | Where-Object { $_ }) + @([datetime]::UtcNow)
    if ($script:SbaLoginFails.Count -gt 1000) { $script:SbaLoginFails = @{} }
}

function Get-QueryValue {
    param($Request, [string]$Name, $Default = $null)
    $v = $Request.QueryString[$Name]
    if ($null -eq $v -or $v -eq '') { return $Default }
    return $v
}

# A whole number from the query string, or the default when it is missing or
# is not one: ?months=abc is a caller's typo, not a reason for an error page.
function Get-QueryInt {
    param($Request, [string]$Name, [int]$Default = 0)
    $n = 0
    if ([int]::TryParse([string](Get-QueryValue -Request $Request -Name $Name -Default ''), [ref]$n)) { return $n }
    return $Default
}

# The tool's own records kept among the settings: written by the tool, read
# by it, never chosen by a person (23/11/2026).
$script:SbaToolOwnedSettings = @('backup.lastScheduledDate', 'inventory.lastRefreshUtc', 'inventory.orphanMembers',
    'maintenance.noticeSentFor', 'schedule.resumedUtc', 'schedule.missedNoticeFor', 'schedule.missedNoticeTryUtc', 'report.lastAttemptUtc', 'report.lastSentMonth', 'rotation.startOverUndo', 'setup.vcLeftOut', 'inventory.vcTagNames')

# A connection setting of the right kind, or why not (/api/config).
function Test-SbaConfigValue {
    param([string]$Section, [string]$Name, $Value)
    $int = { param($lo, $hi, $what) $n = 0; if ($Value -is [bool] -or -not [int]::TryParse([string]$Value, [ref]$n) -or $n -lt $lo -or $n -gt $hi) { '{0} must be a whole number from {1} to {2}' -f $what, $lo, $hi } }
    $bool = { param($what) if ($Value -isnot [bool]) { '{0} must be true or false' -f $what } }
    switch ("$Section.$Name") {
        'server.host'               { if ([string]$Value -notmatch '^[A-Za-z0-9.\-]{1,253}$') { return 'The console host must be a host name or an address' } }
        'server.port'               { return (& $int 1 65535 'The console port') }
        'server.autoOpen'           { return (& $bool 'Open the browser at start') }
        'vbr.baseUrl'               { $u = $null; if (-not [Uri]::TryCreate([string]$Value, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin @('https', 'http')) { return 'The backup server address must be a URL such as https://vbr:9419' } }
        'vbr.apiVersion'            { if ([string]$Value -notmatch '^[0-9A-Za-z.\-]{1,32}$') { return 'The API version must look like 1.3-rev1' } }
        'vbr.username'              { if ([string]$Value -match '[\x00-\x1f]' -or ([string]$Value).Length -gt 256) { return 'The backup server user name is not valid' } }
        'vbr.skipCertCheck'         { return (& $bool 'Skip the certificate check') }
        'run.time'                  { if ([string]$Value -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { return 'The run time must be a time of day such as 22:00' } }
        'run.maxDurationMinutes'    { return (& $int 10 1440 'The longest run') }
        'logging.maxFileSizeMB'     { return (& $int 1 1024 'The log file size') }
        'logging.maxArchiveCount'   { return (& $int 1 100 'The log files kept') }
        'logging.minLevel'          { if ([string]$Value -notin @('DEBUG', 'INFO', 'WARN', 'ERROR')) { return 'The log level must be DEBUG, INFO, WARN or ERROR' } }
    }
    return $null
}

function Get-BodyProp {
    param($Body, [string]$Name, $Default = $null)
    if ($null -eq $Body) { return $Default }
    if (-not $Body.PSObject.Properties[$Name]) { return $Default }
    $v = $Body.$Name
    if ($null -eq $v) { return $Default }
    return $v
}

# ---------------------------------------------------------------------------
# Authentication and authorisation
# ---------------------------------------------------------------------------

$script:SbaCookieName = 'sba_session'

# Reachable with no session at all. Everything not listed here needs one.
$script:SbaAnonymousRoutes = @(
    '^/api/auth/state$'
    '^/api/auth/login$'
    '^/api/auth/bootstrap$'
)

# Non-GET endpoints a readonly user may still call: ending their own session,
# changing their own password, and forwarding a browser error to the log.
# Everything else that mutates is an administrator's job.
$script:SbaSelfServiceRoutes = @(
    '^/api/auth/logout$'
    '^/api/auth/password$'
    '^/api/auth/theme$'
    '^/api/maintenance/log$'
    # A PDF of what the person can already see is not a change. Mailing it
    # (/api/export/mail) is, and stays an administrator's.
    '^/api/export/document$'
)

function Test-SbaRouteIn {
    param([string]$Path, [string[]]$Patterns)
    foreach ($p in $Patterns) { if ($Path -match $p) { return $true } }
    return $false
}

function Get-SbaRequestToken {
    param($Request)
    try {
        $c = $Request.Cookies[$script:SbaCookieName]
        if ($c) { return [string]$c.Value }
    } catch {}
    return ''
}

function Set-SbaSessionCookie {
    <#
    .SYNOPSIS
        Issues or clears the session cookie.
    .DESCRIPTION
        HttpOnly so a script injected into the page cannot read the token, and
        SameSite=Strict so another site cannot ride the cookie into a POST --
        which is the whole CSRF defence here, there is no separate token.

        No Secure attribute: the listener speaks plain HTTP. Marking the cookie
        Secure would simply stop it being sent at all. That is the honest
        trade-off of an HTTP-only console, and the reason -AllowRemote still
        expects a TLS-terminating proxy in front.

        No Max-Age either: a session cookie, gone when the browser closes. With
        Max-Age=43200 the browser kept it on disk, so closing and reopening the
        browser signed the operator straight back in without a password --
        reported by the customer 01/10/2026. The 12-hour sliding expiry still
        applies on the server side (Sba.Auth.psm1) to a browser left open.
    #>
    param($Response, [string]$Token, [switch]$Clear)
    $v = if ($Clear) {
        '{0}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0' -f $script:SbaCookieName
    } else {
        '{0}={1}; Path=/; HttpOnly; SameSite=Strict' -f $script:SbaCookieName, $Token
    }
    $Response.AppendHeader('Set-Cookie', $v)
}

# ---------------------------------------------------------------------------
# API
# ---------------------------------------------------------------------------

function Invoke-SbaApi {
    param($Request, $Response, [string]$Path, [string]$Cid)

    $method = $Request.HttpMethod
    # A change from another origin is refused before anything else, and not
    # written to the audit log: nobody here asked for it (Test-SbaForeignOrigin).
    if ($method -notin @('GET', 'HEAD', 'OPTIONS') -and (Test-SbaForeignOrigin -Request $Request)) {
        Write-SbaLogWarn -Component 'Server' -CorrelationId $Cid -Message 'Change from another origin refused' `
            -Context @{ method = $method; path = $Path; origin = [string]$Request.Headers['Origin']; fetchSite = [string]$Request.Headers['Sec-Fetch-Site'] }
        Send-Json -Response $Response -Status 403 -Data ([pscustomobject]@{ error = 'This change did not come from the console''s own page.' })
        return
    }
    # A body that is not JSON is the caller's mistake: answered 400 once the
    # gate below has decided the caller may ask at all.
    $bodyError = $null
    $bodyStatus = 400
    $body = $null
    if ($method -in @('POST','PUT','PATCH','DELETE')) {
        $max = $(if ($Path -eq '/api/export/document') { $script:SbaMaxExportBodyBytes } else { $script:SbaMaxBodyBytes })
        try { $body = Read-RequestJson -Request $Request -MaxBytes $max }
        catch [System.IO.InvalidDataException] { $bodyError = ('The request is too large (over {0} MB).' -f [int]($max / 1MB)); $bodyStatus = 413 }
        catch { $bodyError = 'The request body is not valid JSON.' }
    }

    # ---- gate ----------------------------------------------------------
    # Resolved once per request and passed down, so an endpoint never has to
    # re-read the cookie and can never forget to.
    $token = Get-SbaRequestToken -Request $Request
    $user  = $null
    if ($token) { try { $user = Get-SbaSessionUser -Token $token } catch {} }

    # Every change made through the console goes to the audit log -- by verb,
    # like the gate below, so a route added later is recorded without anyone
    # remembering to. Described here, before the change, because afterwards a
    # deleted user or lab no longer has a name to look up; written by the
    # request loop once the status is known, so refused attempts (a readonly
    # user trying to change something, a failed sign-in) are recorded too.
    $script:SbaAuditPending = $null
    # Without a session only a sign-in or the first administrator is worth a
    # row (23/11/2026): anything else is refused with 401 below, and writing a
    # row for each let anyone who could reach the port fill the audit log.
    $isAnon = Test-SbaRouteIn -Path $Path -Patterns $script:SbaAnonymousRoutes
    if ($method -ne 'GET' -and ($user -or $isAnon) -and -not $bodyError) {
        try {
            $desc = Get-SbaAuditDescription -Method $method -Path $Path -Body $body -Status 200
            if ($desc) {
                $who = if ($user) { [string]$user.Username } elseif ($body -and $body.PSObject.Properties['username']) { [string]$body.username } else { '' }
                $script:SbaAuditPending = @{ Method = $method; Path = $Path; Body = $body; User = $who; Desc = $desc
                                             Remote = [string]$Request.RemoteEndPoint }
            }
        } catch {}
    }

    if (-not (Test-SbaRouteIn -Path $Path -Patterns $script:SbaAnonymousRoutes)) {
        if (-not $user) {
            Send-Json -Response $Response -Status 401 -Data ([pscustomobject]@{
                error = 'Sign in to continue.'; authRequired = $true
            })
            return
        }
        # A password set by an administrator (a reset, or a new account
        # created with "ask for a new password") is a temporary one. The flag
        # was stored and shown -- "must change password" -- and enforced
        # nowhere: the account could go on using the password somebody else
        # chose, indefinitely. Until it is changed, the session can do exactly
        # three things: find out who it is, change the password, or leave.
        if ($user.MustChange -and -not (Test-SbaRouteIn -Path $Path -Patterns @(
                '^/api/auth/(state|me|password|logout)$', '^/api/maintenance/log$'))) {
            Send-Json -Response $Response -Status 403 -Data ([pscustomobject]@{
                error = 'Choose a new password to continue.'; mustChange = $true
            })
            return
        }
        # Authorisation by verb, not by endpoint. A per-endpoint allow-list
        # rots the first time somebody adds a route and forgets to update it;
        # "a readonly user may not issue a non-GET" protects an endpoint
        # written next year without anyone remembering this line exists.
        if ($method -ne 'GET' -and $user.Role -ne 'admin' -and
            -not (Test-SbaRouteIn -Path $Path -Patterns $script:SbaSelfServiceRoutes)) {
            Write-SbaLogWarn -Component 'Server' -CorrelationId $Cid `
                -Message 'Readonly user attempted a change' -Context @{ user = $user.Username; method = $method; path = $Path }
            Send-Json -Response $Response -Status 403 -Data ([pscustomobject]@{
                error = 'Your account has read-only access. Ask an administrator to make this change.'
            })
            return
        }
    }

    # Any change made through the console -- a saved connection, a password,
    # a schedule, a refresh -- may change what the cached probes would say,
    # so they are dropped before it is applied. By verb, for the same reason
    # the gate above is: a route added next year is covered without anyone
    # remembering this line. Four routes are left out because they change
    # nothing a probe reads, and one of them (marking an alert read) would
    # otherwise re-run the very Veeam walk the cache exists to avoid.
    if ($method -ne 'GET' -and $Path -notmatch '^/api/(alerts|maintenance/log|auth/(login|logout))$') {
        Clear-SbaProbeCache
        Start-SbaVeeamProbe
    }

    if ($bodyError) { Send-Error -Response $Response -Message $bodyError -Status $bodyStatus; return }
    # Every id in a route is cast with [int]; one past Int32 used to be a 500.
    # No row here has an id that long, so it is simply not found.
    if ($Path -match '/\d{10,}(/|$)') { Send-Error -Response $Response -Message 'Not found' -Status 404; return }

    switch -Regex ($Path) {

        # ---- authentication ------------------------------------------------
        '^/api/auth/state$' {
            # The one endpoint a signed-out browser may read. It says whether
            # anyone has been created yet, so the UI can show "create the first
            # administrator" instead of a login form nobody can satisfy.
            Send-Json -Response $Response -Data ([pscustomobject]@{
                bootstrap     = (Test-SbaAuthBootstrap)
                authenticated = [bool]$user
                user          = $user
                policy        = (Get-SbaPasswordPolicy)
                version       = (Get-SbaVersion)
            })
            return
        }

        '^/api/auth/bootstrap$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            # Anonymous, but only while the user table is empty. Once one
            # account exists this is a 409 forever.
            if (-not (Test-SbaAuthBootstrap)) {
                Send-Error -Response $Response -Message 'Setup has already been completed.' -Status 409
                return
            }
            try {
                $u = New-SbaUser -Username ([string](Get-BodyProp -Body $body -Name 'username' -Default '')) `
                                 -Password ([string](Get-BodyProp -Body $body -Name 'password' -Default '')) `
                                 -DisplayName ([string](Get-BodyProp -Body $body -Name 'displayName' -Default '')) `
                                 -Role 'admin'
                Write-SbaLogInfo -Component 'Auth' -CorrelationId $Cid `
                    -Message 'First administrator created' -Context @{ user = $u.Username }
                $s = Invoke-SbaLogin -Username $u.Username `
                        -Password ([string](Get-BodyProp -Body $body -Name 'password' -Default '')) `
                        -Remote ([string]$Request.RemoteEndPoint) `
                        -UserAgent ([string]$Request.UserAgent) -CorrelationId $Cid
                Set-SbaSessionCookie -Response $Response -Token $s.Token
                Send-Json -Response $Response -Data ([pscustomobject]@{ user = $s.User })
            } catch {
                Send-Error -Response $Response -Message $_.Exception.Message -Status 400
            }
            return
        }

        '^/api/auth/login$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $from = $(try { [string]$Request.RemoteEndPoint.Address } catch { '' })
            $wait = Get-SbaLoginBlockMinutes -Remote $from
            if ($wait) {
                Write-SbaLogWarn -Component 'Auth' -CorrelationId $Cid -Message 'Login refused: too many failures from this address' -Context @{ remote = $from; minutes = $wait }
                $script:SbaAuditPending = $null
                Send-Json -Response $Response -Status 429 -Data ([pscustomobject]@{ error = ('Too many failed sign-ins from this computer. Try again in {0} minute(s).' -f $wait) })
                return
            }
            try {
                $s = Invoke-SbaLogin -Username ([string](Get-BodyProp -Body $body -Name 'username' -Default '')) `
                        -Password ([string](Get-BodyProp -Body $body -Name 'password' -Default '')) `
                        -Remote ([string]$Request.RemoteEndPoint) `
                        -UserAgent ([string]$Request.UserAgent) -CorrelationId $Cid
                Set-SbaSessionCookie -Response $Response -Token $s.Token
                Send-Json -Response $Response -Data ([pscustomobject]@{ user = $s.User })
            } catch {
                # 401 for every credential failure, with the module's own
                # message: it is already uniform across unknown user, wrong
                # password and disabled account.
                Add-SbaLoginFailure -Remote $from
                Send-Json -Response $Response -Status 401 -Data ([pscustomobject]@{ error = $_.Exception.Message })
            }
            return
        }

        '^/api/auth/logout$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            [void](Remove-SbaSession -Token $token)
            Set-SbaSessionCookie -Response $Response -Clear
            Write-SbaLogInfo -Component 'Auth' -CorrelationId $Cid -Message 'Logout' -Context @{ user = $user.Username }
            Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true })
            return
        }

        '^/api/auth/me$' {
            Send-Json -Response $Response -Data $user
            return
        }

        # A person's own colour theme. Self-service: a readonly user chooses
        # their theme like anyone else.
        '^/api/auth/theme$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $theme = [string](Get-BodyProp -Body $body -Name 'theme' -Default '')
            if (-not $theme) { Send-Error -Response $Response -Message 'Choose a theme.' -Status 400; return }
            try {
                $u = Set-SbaUserTheme -UserId ([int]$user.Id) -Theme $theme
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; user = $u })
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }

        '^/api/auth/password$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $current = [string](Get-BodyProp -Body $body -Name 'currentPassword' -Default '')
            $next    = [string](Get-BodyProp -Body $body -Name 'newPassword' -Default '')
            try {
                # Proving the current password matters even though the session
                # already proves identity: it is what stops an unattended, still
                # signed-in browser from being turned into a permanent account.
                $row = Get-SbaUser -Id $user.Id
                $ok  = Test-SbaPasswordHash -Password $current -Hash ([string]$row['pw_hash']) `
                            -Salt ([string]$row['pw_salt']) -Iterations ([int]$row['pw_iter'])
                if (-not $ok) {
                    Send-Error -Response $Response -Message 'The current password is incorrect.' -Status 400
                    return
                }
                [void](Set-SbaUserPassword -UserId $user.Id -Password $next)
                # Set-SbaUserPassword revoked every session including this one,
                # so sign the caller straight back in rather than bouncing them
                # to the login form for changing their own password.
                $s = Invoke-SbaLogin -Username $user.Username -Password $next `
                        -Remote ([string]$Request.RemoteEndPoint) `
                        -UserAgent ([string]$Request.UserAgent) -CorrelationId $Cid
                Set-SbaSessionCookie -Response $Response -Token $s.Token
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; user = $s.User })
            } catch {
                Send-Error -Response $Response -Message $_.Exception.Message -Status 400
            }
            return
        }

        # ---- users (admin only, enforced by the verb gate above) -----------
        '^/api/users$' {
            if ($method -eq 'GET') {
                if ($user.Role -ne 'admin') {
                    # The only GET in the API that is not readonly-safe: the
                    # roster tells a viewer exactly which account to attack.
                    Send-Error -Response $Response -Message 'Administrator access is required.' -Status 403
                    return
                }
                Send-Json -Response $Response -Data @(Get-SbaUsers)
                return
            }
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $u = New-SbaUser -Username ([string](Get-BodyProp -Body $body -Name 'username' -Default '')) `
                                 -Password ([string](Get-BodyProp -Body $body -Name 'password' -Default '')) `
                                 -Role ([string](Get-BodyProp -Body $body -Name 'role' -Default 'readonly')) `
                                 -DisplayName ([string](Get-BodyProp -Body $body -Name 'displayName' -Default '')) `
                                 -MustChange:([bool](Get-BodyProp -Body $body -Name 'mustChange' -Default $false))
                Send-Json -Response $Response -Data $u
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }

        '^/api/users/(?<id>\d+)$' {
            $id = [int]$Matches['id']
            try {
                if ($method -eq 'DELETE') {
                    if ($id -eq $user.Id) {
                        Send-Error -Response $Response -Message 'You cannot delete the account you are signed in with.' -Status 400
                        return
                    }
                    [void](Remove-SbaUser -UserId $id)
                    Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true })
                    return
                }
                if ($method -ne 'PATCH' -and $method -ne 'POST') {
                    Send-Error -Response $Response -Message 'PATCH required' -Status 405; return
                }
                $out = $null
                $role = Get-BodyProp -Body $body -Name 'role'
                if ($role) {
                    if ($id -eq $user.Id -and $role -ne 'admin') {
                        Send-Error -Response $Response -Message 'You cannot remove your own administrator access.' -Status 400
                        return
                    }
                    $out = Set-SbaUserRole -UserId $id -Role ([string]$role)
                }
                $en = Get-BodyProp -Body $body -Name 'isEnabled'
                if ($null -ne $en) {
                    if ($id -eq $user.Id -and -not [bool]$en) {
                        Send-Error -Response $Response -Message 'You cannot disable the account you are signed in with.' -Status 400
                        return
                    }
                    $out = Set-SbaUserEnabled -UserId $id -Enabled ([bool]$en)
                }
                $dn = Get-BodyProp -Body $body -Name 'displayName'
                if ($null -ne $dn) { $out = Set-SbaUserProfile -UserId $id -DisplayName ([string]$dn) }
                if (-not $out) { $out = ConvertTo-SbaUserDto -Row (Get-SbaUser -Id $id) }
                Send-Json -Response $Response -Data $out
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }

        '^/api/users/(?<id>\d+)/password$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                # An administrator resetting someone else's password does not
                # need the old one -- that is the point of a reset -- but the
                # target is forced to choose a new one at next sign-in.
                [void](Set-SbaUserPassword -UserId ([int]$Matches['id']) `
                            -Password ([string](Get-BodyProp -Body $body -Name 'password' -Default '')) -MustChange)
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true })
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }


        # ---- dashboard ----------------------------------------------------
        '^/api/summary$' {
            $advice   = Get-SbaQuotaRecommendation
            $summary  = Get-SbaInventorySummary
            $labs     = @(Get-SbaLabs)
            $runs     = @(Invoke-SbaDbQuery -Sql 'SELECT r.*, c.label AS cycle_label FROM run r JOIN cycle c ON c.id = r.cycle_id ORDER BY r.run_date DESC, r.id DESC LIMIT 14;')
            $active   = @(Invoke-SbaDbQuery -Sql "SELECT id FROM run WHERE status = 'running' ORDER BY id DESC LIMIT 1;")
            # Runs per day over the last 400 days, for the dashboard's day squares:
            # the 14 runs above do not reach back over a whole cycle.
            # n runs; tested = machines that reached a verdict; passed = of those,
            # the ones that passed (a warning counts as passed).
            $runDays  = @(Invoke-SbaDbQuery -Sql @'
SELECT r.run_date AS d, COUNT(DISTINCT r.id) AS n, MIN(r.id) AS first_id,
       COUNT(DISTINCT CASE WHEN rv.result IN ('Success','Warning','Failed') THEN rv.vm_id END) AS tested,
       COUNT(DISTINCT CASE WHEN rv.result IN ('Success','Warning') THEN rv.vm_id END) AS passed
FROM   run r LEFT JOIN run_vm rv ON rv.run_id = r.id
WHERE  r.status <> 'planned' AND r.run_date >= date('now', '-400 days')
GROUP  BY r.run_date;
'@)
            $task     = $null
            try { $task = Get-SbaScheduledTask } catch {}
            # rv.id travels with the row because the card keys on it. Name
            # plus date is NOT unique: two runs on one day -- a manual retry,
            # or -Force -- can fail the same machine twice, and a duplicate
            # key makes Alpine's x-for render none of the list at all. Seen
            # on 2026-09-11 with three runs in one morning: the card showed
            # its header and nothing under it.
            $recentFailures = @(Invoke-SbaDbQuery -Sql @'
SELECT rv.id AS run_vm_id, v.name, v.moref, r.run_date, rv.result, rv.error_message, l.name AS lab_name
FROM   run_vm rv JOIN run r ON r.id = rv.run_id JOIN vm v ON v.id = rv.vm_id
LEFT JOIN lab l ON l.id = rv.lab_id
WHERE  rv.result = 'Failed'
ORDER  BY r.run_date DESC, rv.id DESC LIMIT 10;
'@)
            Send-Json -Response $Response -Data ([pscustomobject]@{
                version        = Get-SbaVersion
                advice         = $advice
                inventory      = $summary
                labs           = $labs
                runs           = $runs
                runDays        = $runDays
                activeRunId    = $(if ($active.Count) { [int]$active[0]['id'] } else { $null })
                # A runner is up but has not written its run yet (it refreshes
                # the inventory first): the console shows "Starting".
                runStarting    = [bool]$(if ($active.Count) { $false } else { [bool](Get-SbaRunnerProcess) })
                task           = $task
                taskResultText = $(if ($task) { Get-SbaTaskResultText -Code $task.LastTaskResult } else { $null })
                recentFailures = $recentFailures
                # How current the points we proved were. On the summary rather
                # than an endpoint of its own because the dashboard is the only
                # caller and already makes this request -- one round trip on a
                # listener that serves one at a time.
                rpAge          = $(try { Get-SbaRestorePointAge -Days 30 } catch { $null })
                # Every eligible machine's place in the cycle and the cycle's
                # pace, for the dashboard's map and chart (31/10/2026).
                estate         = $(try { Get-SbaDashboardEstate } catch { $null })
                # The maintenance window covering today, if any, and the next
                # one: the dashboard says "tonight's run is skipped" rather
                # than counting down to a run that will not happen.
                maintenance    = $(try { [pscustomobject]@{ Today = (Get-SbaMaintenanceWindowFor); Upcoming = @(Get-SbaMaintenanceWindows) } } catch { $null })
                serverStart    = $serverStart
            })
            return
        }

        # The first-run checklist. Its own endpoint rather than a field on
        # /api/summary because it is also the answer to "why is this dashboard
        # empty", and it has to stay answerable when the inventory the summary
        # is built from does not exist yet.
        '^/api/setup$' {
            Send-Json -Response $Response -Data (Get-SbaSetupState)
            return
        }

        # The licence as far as the scans care (Get-SbaScanLicense): for the
        # Test Profile's malware and YARA switches. Cached; licences change
        # rarely and the read reaches Veeam.
        '^/api/license$' {
            # A licence that cannot be read just now (the Veeam cmdlets are still
            # connecting in a freshly started console) is said so, not a 500,
            # and is not cached: the next visit asks again.
            try { Send-Json -Response $Response -Data (Get-SbaCachedProbe -Key 'veeam.scanLicense' -Seconds 600 -Read { Get-SbaScanLicense -CorrelationId $Cid }) }
            catch {
                Write-SbaLogWarn -Component 'Veeam' -CorrelationId $Cid -Message 'Licence could not be read for the scan note' -Context @{ error = $_.Exception.Message }
                Send-Json -Response $Response -Data ([pscustomobject]@{ Allowed = $null; Package = ''; Edition = ''; Type = ''; Name = ''
                    Text = 'The licence could not be read just now. Malware and YARA scans in SureBackup need a Veeam Data Platform Advanced or Premium licence.' })
            }
            return
        }
        # What is new in the version running here: its section of the
        # CHANGELOG shipped beside it, for the popup on System & Diagnostics.
        '^/api/whatsnew$' {
            try { Send-Json -Response $Response -Data (Get-SbaWhatsNew) }
            catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Server' -Cid $Cid }
            return
        }
        # Cached for five minutes (see Get-SbaCachedProbe): every page load
        # asks for this to paint one sidebar badge, and it is a round of live
        # VBR, vCenter and SMTP probes. Re-check on the System page sends
        # fresh=1; the answer carries TakenUtc so the page can say how old it is.
        '^/api/health$' {
            $fresh = [string](Get-QueryValue -Request $Request -Name 'fresh' -Default '') -eq '1'
            Send-Json -Response $Response -Data (Get-SbaCachedProbe -Key 'health' -Seconds 300 -Fresh:$fresh `
                                                    -Read { Get-SbaHealthCheck -CorrelationId $Cid })
            return
        }

        # ---- alerts --------------------------------------------------------
        # One endpoint, because the console shows one list. Configuration
        # findings and third-party job conflicts used to be two calls rendered
        # as two cards; they are the same question -- "what wants my
        # attention" -- and splitting them meant the answer was never in one
        # place. Machines whose latest verdict was a failure join them here
        # for the same reason.
        '^/api/alerts$' {
            if ($method -eq 'POST') {
                $key = [string](Get-BodyProp -Body $body -Name 'key' -Default '')
                $st  = [string](Get-BodyProp -Body $body -Name 'status' -Default '')
                if (-not $key) { Send-Error -Response $Response -Message 'An alert key is required.' -Status 400; return }
                if ($st -notin @('read','suppressed','new')) {
                    Send-Error -Response $Response -Message 'status must be read, suppressed or new.' -Status 400; return
                }
                $days = 0
                [void][int]::TryParse([string](Get-BodyProp -Body $body -Name 'days' -Default '0'), [ref]$days)
                if ($days -lt 0 -or $days -gt 3650) { Send-Error -Response $Response -Message 'days must be from 0 (until undone) to 3650.' -Status 400; return }
                [void](Set-SbaAlertState -Key $key -Status $st `
                            -Fingerprint ([string](Get-BodyProp -Body $body -Name 'fingerprint' -Default '')) `
                            -By ([string]$user.Username) -Days $days)
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Alert state changed' `
                    -Context @{ key = $key; status = $st; user = $user.Username }
            }
            $withSuppressed = [string](Get-QueryValue -Request $Request -Name 'suppressed' -Default '') -eq '1'
            try {
                Send-Json -Response $Response -Data @(Get-SbaAlerts -IncludeSuppressed:$withSuppressed)
            } catch {
                Send-Json -Response $Response -Data @()
            }
            return
        }

        # ---- plan ----------------------------------------------------------
        '^/api/plan$' {
            $q = (Get-QueryInt -Request $Request -Name 'quota' -Default 0)
            Send-Json -Response $Response -Data (Get-SbaTonightPlan -Quota $q -CorrelationId $Cid)
            return
        }

        # ---- rotation ------------------------------------------------------
        '^/api/rotation$' {
            $q = (Get-QueryInt -Request $Request -Name 'quota' -Default 0)
            Send-Json -Response $Response -Data (Get-SbaQuotaRecommendation -ProposedQuota $q)
            return
        }
        '^/api/rotation/quota$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $q = 0
            if (-not [int]::TryParse([string](Get-BodyProp -Body $body -Name 'quota' -Default ''), [ref]$q) -or $q -lt 1 -or $q -gt 9999) {
                Send-Error -Response $Response -Message 'Machines per run must be a whole number from 1 to 9999.' -Status 400; return
            }
            Send-Json -Response $Response -Data (Set-SbaCycleQuota -Quota $q)
            return
        }
        '^/api/rotation/round$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            # Not while a run is drawing from the round it would leave.
            if (Get-SbaActiveRun) { Send-Error -Response $Response -Message 'A run is in progress. Start over when it has finished.' -Status 409; return }
            Send-Json -Response $Response -Data ([pscustomobject]@{ round = (Start-SbaCycleOver) })
            return
        }
        '^/api/rotation/round/undo$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try { Send-Json -Response $Response -Data ([pscustomobject]@{ round = (Undo-SbaCycleOver) }) }
            catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 409 }
            return
        }

        # ---- VMs -----------------------------------------------------------
        '^/api/vms$' {
            $scope = [string](Get-QueryValue -Request $Request -Name 'scope' -Default 'all')
            $q     = [string](Get-QueryValue -Request $Request -Name 'q' -Default '')
            $lim   = (Get-QueryInt -Request $Request -Name 'limit' -Default 1000)
            if ($lim -lt 1 -or $lim -gt 20000) { $lim = 1000 }
            Send-Json -Response $Response -Data @(Get-SbaVms -Scope $scope -Search $q -Limit $lim)
            return
        }
        # Listed BEFORE the single-machine route below only for readability --
        # the two patterns cannot collide, since that one requires digits where
        # this one has a literal.
        '^/api/vms/exclude$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                # Parsed one at a time rather than cast as a block: the ids come
                # from an HTTP body, and one unusable entry must not take the
                # whole request down with a binding error.
                $ids = @()
                foreach ($x in @(Get-BodyProp -Body $body -Name 'vmIds')) {
                    $n = 0
                    if ([int]::TryParse([string]$x, [ref]$n) -and $n -gt 0) { $ids += $n }
                }
                if ($ids.Count -eq 0) {
                    Send-Error -Response $Response -Message 'No machines were named.' -Status 400
                    return
                }
                $ex  = [bool](Get-BodyProp -Body $body -Name 'excluded' -Default $false)
                $rsn = [string](Get-BodyProp -Body $body -Name 'reason' -Default '')
                $n   = Set-SbaVmExclusionBulk -VmId $ids -Excluded $ex -Reason $rsn
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid `
                    -Message 'VM exclusion changed in bulk' `
                    -Context @{ asked = $ids.Count; changed = $n; excluded = $ex; reason = $rsn }
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; changed = $n; excluded = $ex })
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Server' -Cid $Cid }
            return
        }
        # How often machines are verified (22/11/2026): one or many, one of
        # often (More often) | normal (Standard) | paused (Not verified, the
        # Pause verification) | inherit. 'seldom' was dropped on 23/11/2026.
        '^/api/vms/frequency$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $ids = @()
                foreach ($x in @(Get-BodyProp -Body $body -Name 'vmIds')) {
                    $n = 0
                    if ([int]::TryParse([string]$x, [ref]$n) -and $n -gt 0) { $ids += $n }
                }
                if ($ids.Count -eq 0) { Send-Error -Response $Response -Message 'No machines were named.' -Status 400; return }
                $f = ([string](Get-BodyProp -Body $body -Name 'frequency' -Default '')).Trim().ToLowerInvariant()
                if ($f -notin @('often', 'normal', 'paused', 'inherit')) {
                    Send-Error -Response $Response -Message 'Frequency must be often, normal, paused or inherit.' -Status 400; return
                }
                $rsn = [string](Get-BodyProp -Body $body -Name 'reason' -Default '')
                $n = Set-SbaVmFrequency -VmId $ids -Frequency $f -Reason $rsn
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Test frequency changed' `
                    -Context @{ asked = $ids.Count; changed = $n; frequency = $f }
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; changed = $n; frequency = $f
                                                                        due = @(Get-SbaVmDue -VmId $ids) })
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Server' -Cid $Cid }
            return
        }
        '^/api/vms/(?<id>\d+)/exclude$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $id  = [int]$Matches['id']
            $ex  = [bool](Get-BodyProp -Body $body -Name 'excluded' -Default $false)
            $rsn = [string](Get-BodyProp -Body $body -Name 'reason' -Default '')
            [void](Set-SbaVmExclusion -VmId $id -Excluded $ex -Reason $rsn)
            Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'VM exclusion changed' -Context @{ vmId = $id; excluded = $ex }
            Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true })
            return
        }
        '^/api/vms/(?<id>\d+)/role$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $id = [int]$Matches['id']
            # One role, a comma-separated list, or an array: a machine can
            # carry several. The stored, normalised value is sent back so the
            # row shows exactly what was kept.
            $r  = Get-BodyProp -Body $body -Name 'role' -Default ''
            try {
                if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE id = @i;' -Params @{ i = $id })) {
                    Send-Error -Response $Response -Message 'That machine does not exist.' -Status 404; return
                }
                [void](Set-SbaVmRole -VmId $id -Role $r)
                $saved = [string](Invoke-SbaDbScalar -Sql 'SELECT role FROM vm WHERE id = @id;' -Params @{ id = $id })
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; role = $(if ($saved) { $saved } else { $null }) })
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }
        # Which vCenter's labs one machine is verified in, its own choice:
        # { vcenter: null } follows Settings > Virtual labs, 'own' = its own
        # vCenter's labs, else a configured vCenter.
        '^/api/vms/(?<id>\d+)/testvcenter$' {
            if ($method -ne 'PUT' -and $method -ne 'POST') { Send-Error -Response $Response -Message 'PUT required' -Status 405; return }
            $id = [int]$Matches['id']
            $row = @(Invoke-SbaDbQuery -Sql 'SELECT name, vcenter, test_vcenter FROM vm WHERE id = @i;' -Params @{ i = $id })
            if (-not $row.Count) { Send-Error -Response $Response -Message 'That machine does not exist.' -Status 404; return }
            $want = Get-BodyProp -Body $body -Name 'vcenter' -Default $null
            $val = $(if ($null -eq $want -or [string]$want -eq '') { $null } else { ([string]$want).Trim().ToLowerInvariant() })
            if ($val -and $val -ne 'own') {
                $known = @(Get-SbaConfiguredVCenters | ForEach-Object { Get-SbaVcKey -VcHost $_.Host })
                $bad = Test-SbaTestTarget -Target $val -KnownVCenters $known
                if ($bad) { Send-Error -Response $Response -Message ($bad + '.') -Status 400; return }
            }
            [void](Invoke-SbaDbNonQuery -Sql 'UPDATE vm SET test_vcenter = @v WHERE id = @i;' -Params @{ v = $val; i = $id })
            Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; test_vcenter = $val })
            return
        }
        # Every machine that has its own test settings, for the Test Profile
        # page: which ones differ from it, and how.
        '^/api/tests/overrides$' {
            $list = foreach ($row in @(Invoke-SbaDbQuery -Sql "SELECT id, name, vcenter, is_present, is_excluded, test_overrides FROM vm WHERE test_overrides IS NOT NULL AND test_overrides <> '' ORDER BY name COLLATE NOCASE;")) {
                $o = Get-SbaVmTestOverrides -VmId ([int]$row['id']) -Json ([string]$row['test_overrides'])
                if (-not $o.Count) { continue }
                [pscustomobject]@{ id = [int]$row['id']; name = [string]$row['name']; vcenter = [string]$row['vcenter']
                                   present = ([int]$row['is_present'] -eq 1); excluded = ([int]$row['is_excluded'] -eq 1); overrides = $o }
            }
            Send-Json -Response $Response -Data @($list)
            return
        }
        # A machine's own test settings: GET the profile, its overrides and
        # what a run will use; PUT { overrides: { key: value | null } } to
        # replace them. All-or-nothing, checked by the Test Profile's rules.
        '^/api/vms/(?<id>\d+)/tests$' {
            $vid = [int]$Matches['id']
            try {
                if ($method -eq 'PUT' -or $method -eq 'POST') {
                    $r = Set-SbaVmTestOverrides -VmId $vid -Overrides (Get-BodyProp -Body $body -Name 'overrides' -Default $null)
                    Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Machine test settings changed' `
                        -Context @{ vmId = $vid; overrides = (($r.Overrides.Keys | ForEach-Object { '{0}={1}' -f $_, $r.Overrides[$_] }) -join ', ') }
                } elseif ($method -eq 'GET') {
                    if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE id = @id;' -Params @{ id = $vid })) { Send-Error -Response $Response -Message 'That machine is not in the inventory.' -Status 404; return }
                    $r = Get-SbaVmTestSettings -VmId $vid
                } else { Send-Error -Response $Response -Message 'GET or PUT required' -Status 405; return }
                $keys = foreach ($k in (Get-SbaTestSettingKeys).Keys) { $rule = (Get-SbaTestSettingKeys)[$k]; [pscustomobject]@{ Key = $k; Label = $rule.Label; Type = $rule.Type; Min = $rule.Min; Max = $rule.Max; Unit = $rule.Unit } }
                Send-Json -Response $Response -Data ([pscustomobject]@{ vmId = $vid; profile = $r.Profile; overrides = $r.Overrides; group = $r.Group; groupFrom = $r.GroupFrom; effective = $r.Effective; keys = @($keys) })
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }
        # The accounts in Veeam's Credentials Manager, for "the application
        # test runs as". Names only. Kept five minutes: the first Veeam call
        # in a server process takes a minute, and the list rarely changes.
        '^/api/veeam/credentials$' {
            if ($method -ne 'GET') { Send-Error -Response $Response -Message 'GET required' -Status 405; return }
            try {
                $fresh = (Get-QueryValue -Request $Request -Name 'fresh' -Default '') -eq '1'
                if ($fresh -or -not $script:SbaCredCache -or ((Get-Date) - $script:SbaCredCache.At).TotalMinutes -gt 5) {
                    $list = @(Get-SbaVeeamCredentialList -CorrelationId $Cid)
                    $script:SbaCredCache = [pscustomobject]@{ At = (Get-Date); List = $list }
                }
                Send-Json -Response $Response -Data @(@($script:SbaCredCache.List) | ForEach-Object {
                    [pscustomobject]@{ id = $_.Id; name = $_.Name; description = $_.Description; domain = $_.Domain; changed = $_.Changed; windows = [bool]$_.Windows } })
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Veeam' -Cid $Cid }
            return
        }
        # The machines started in the lab with this one (a DC beside an
        # Exchange server): GET the list, the machines depending on it and
        # the boot order; PUT { dependsOn: [ids] } replaces the list, [] clears
        # it. All-or-nothing: a loop or an oversized group refuses it.
        '^/api/vms/(?<id>\d+)/dependencies$' {
            $vid = [int]$Matches['id']
            try {
                if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE id = @id;' -Params @{ id = $vid })) { Send-Error -Response $Response -Message 'That machine is not in the inventory.' -Status 404; return }
                if ($method -eq 'PUT' -or $method -eq 'POST') {
                    $raw = Get-BodyProp -Body $body -Name 'dependsOn' -Default @()
                    $ids = [System.Collections.Generic.List[int]]::new()
                    foreach ($x in @($raw)) {
                        if ($null -eq $x -or [string]$x -eq '') { continue }
                        $n = 0
                        if (-not [int]::TryParse([string]$x, [ref]$n) -or $n -le 0) { Send-Error -Response $Response -Message ('Not a machine id: {0}.' -f $x) -Status 400; return }
                        [void]$ids.Add($n)
                    }
                    $r = Set-SbaVmDependencies -VmId $vid -DependsOn @($ids)
                    Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Machine dependencies changed' `
                        -Context @{ vmId = $vid; dependsOn = ((@($r.dependsOn) | ForEach-Object { $_.name }) -join ', '); chain = (@($r.chain) -join ' -> ') }
                } elseif ($method -eq 'GET') {
                    $r = Get-SbaVmDependencies -VmId $vid
                } else { Send-Error -Response $Response -Message 'GET or PUT required' -Status 405; return }
                Send-Json -Response $Response -Data ([pscustomobject]$r)
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }
        '^/api/vms/(?<id>\d+)/history$' {
            $id = [int]$Matches['id']
            Send-Json -Response $Response -Data @(Invoke-SbaDbQuery -Sql @'
SELECT r.run_date, r.round, rv.result, rv.state, rv.heartbeat, rv.ping, rv.test_script,
       rv.validation, rv.virus_scan, rv.yara_scan, rv.duration_sec, rv.error_message,
       rv.restore_point_utc, l.name AS lab_name, rv.id AS run_vm_id, r.id AS run_id,
       COALESCE(rv.started_utc, r.started_utc) AS started_utc,
       rv.test_frequency, rv.freq_part, rv.freq_parts, rv.freq_extra,
       rv.screen_file, rv.screen_utc, rv.screen_kind
FROM   run_vm rv JOIN run r ON r.id = rv.run_id
LEFT JOIN lab l ON l.id = rv.lab_id
WHERE  rv.vm_id = @v
ORDER  BY r.run_date DESC, rv.id DESC LIMIT 200;
'@ -Params @{ v = $id })
            return
        }

        # ---- labs ----------------------------------------------------------
        '^/api/labs$' {
            Send-Json -Response $Response -Data @(Get-SbaLabsForPage)
            return
        }
        # One lab's history for the Virtual Labs page: host load, cache and
        # the machines it verified, over ?days= (1 to 400, default 30).
        '^/api/labs/(?<id>\d+)/history$' {
            $days = 30
            $q = [string]$Request.QueryString['days']
            if ($q -and (-not [int]::TryParse($q, [ref]$days) -or $days -lt 1 -or $days -gt 400)) {
                Send-Error -Response $Response -Message 'days must be a whole number from 1 to 400.' -Status 400; return
            }
            $h = Get-SbaLabHistory -LabId ([int]$Matches['id']) -Days $days
            if (-not $h) { Send-Error -Response $Response -Message 'No such lab.' -Status 404; return }
            Send-Json -Response $Response -Data $h
            return
        }
        '^/api/labs/(?<id>\d+)$' {
            if ($method -ne 'PUT') { Send-Error -Response $Response -Message 'PUT required' -Status 405; return }
            $id = [int]$Matches['id']
            # This tool's own limits, so they are checked here: a negative
            # machine count or a 500 % reserve used to be stored as typed and
            # left placement to make of it what it could.
            $lim = @(
                @('maxVmsPerRun',    'Most machines per run',     1,    100),
                @('capVcpu',         'Largest machine vCPU',      1,    768),
                @('capMemoryMib',    'Largest machine memory',    512,  25165824),
                @('cacheReservePct', 'Cache held back',           0,    90)
            )
            $why = foreach ($x in $lim) {
                $v = Get-BodyProp -Body $body -Name $x[0] -Default $null
                if ($null -eq $v -or [string]$v -eq '') { continue }
                $n = 0
                if (-not [int]::TryParse([string]$v, [ref]$n) -or $n -lt $x[2] -or $n -gt $x[3]) { '{0} must be a whole number from {1} to {2}' -f $x[1], $x[2], $x[3] }
            }
            # Back in service by itself on a date (schema 15): a local date
            # after today, or blank for "until put back".
            $offUntil = [string](Get-BodyProp -Body $body -Name 'offUntil' -Default '')
            if ($offUntil) {
                $d = [datetime]::MinValue
                if (-not [datetime]::TryParseExact($offUntil, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) {
                    $why = @(@($why) | Where-Object { $_ }) + @('Back in service on must be a date (YYYY-MM-DD)')
                } elseif ($d.Date -le (Get-Date).Date) {
                    $why = @(@($why) | Where-Object { $_ }) + @('Back in service on must be a day after today')
                }
            }
            if ($why) { Send-Error -Response $Response -Message ((@($why) -join '; ') + '.') -Status 400; return }
            if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM lab WHERE id = @i;' -Params @{ i = $id })) {
                Send-Error -Response $Response -Message 'That lab does not exist.' -Status 404; return
            }
            $wasEnabled = ([int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql 'SELECT is_enabled FROM lab WHERE id = @i;' -Params @{ i = $id }) 1) -eq 1)
            $nowEnabled = [bool](Get-BodyProp -Body $body -Name 'isEnabled' -Default $true)
            $offReason  = Get-BodyProp -Body $body -Name 'disabledReason' -Default $null
            [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE lab SET is_enabled = @en, cap_vms_per_run = @mc,
               cap_vcpu = @cv, cap_memory_mib = @cm, cache_reserve_pct = @cr,
               off_until   = CASE WHEN @en = 1 THEN NULL WHEN @uk = 1 THEN @ou ELSE off_until END,
               sandbox_off = CASE WHEN @en = 1 THEN 0 WHEN @sk = 1 THEN @so ELSE sandbox_off END
WHERE id = @id;
'@ -Params @{
                # Only when the page sent them, so an older page leaves them
                # alone. Both are cleared when the lab is back in service.
                uk = [int]($null -ne $body -and $null -ne $body.PSObject.Properties['offUntil'])
                ou = $(if ($offUntil) { $offUntil } else { $null })
                sk = [int]($null -ne $body -and $null -ne $body.PSObject.Properties['sandboxOff'])
                so = [int][bool](Get-BodyProp -Body $body -Name 'sandboxOff' -Default $false)
                en = [int][bool](Get-BodyProp -Body $body -Name 'isEnabled' -Default $true)
                # Blank means no limit: the run's quota and window decide.
                mc = $(if ([string](Get-BodyProp -Body $body -Name 'maxVmsPerRun' -Default '') -eq '') { $null } else { [int](Get-BodyProp -Body $body -Name 'maxVmsPerRun') })
                # Blank means automatic: sized from the lab's host.
                cv = $(if ([string](Get-BodyProp -Body $body -Name 'capVcpu' -Default '') -eq '') { $null } else { [int](Get-BodyProp -Body $body -Name 'capVcpu') })
                cm = $(if ([string](Get-BodyProp -Body $body -Name 'capMemoryMib' -Default '') -eq '') { $null } else { [int](Get-BodyProp -Body $body -Name 'capMemoryMib') })
                cr = [int](Get-BodyProp -Body $body -Name 'cacheReservePct' -Default 20)
                id = $id
            })
            # Why it is out of service: written when it is taken out (or the
            # reason is changed), cleared when it comes back.
            if (-not $nowEnabled -and ($wasEnabled -or $null -ne $offReason)) {
                $r = ([string]$offReason).Trim(); if ($r.Length -gt 200) { $r = $r.Substring(0, 200) }
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET disabled_reason = @r, disabled_by = @b, disabled_utc = @t WHERE id = @id;' -Params @{
                    r = $(if ($r) { $r } else { $null }); b = [string]$(if ($user) { $user.Username } else { '' }); t = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); id = $id })
            } elseif ($nowEnabled -and -not $wasEnabled) {
                [void](Invoke-SbaDbNonQuery -Sql 'UPDATE lab SET disabled_reason = NULL, disabled_by = NULL, disabled_utc = NULL WHERE id = @id;' -Params @{ id = $id })
            }
            Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Lab settings changed' -Context @{ labId = $id }
            Send-Json -Response $Response -Data @(Get-SbaLabsForPage)
            return
        }

        # ---- runs ----------------------------------------------------------
        # ?page= switches to the paged form the History table uses; without it
        # the old answer (the newest 200) stands for anything else that asks.
        '^/api/runs$' {
            if (Get-QueryValue -Request $Request -Name 'page') {
                $o = [string](Get-QueryValue -Request $Request -Name 'outcome' -Default '')
                if ($o -notin @('', 'failed', 'warned', 'clean', 'unfinished')) { $o = '' }
                $dir = [string](Get-QueryValue -Request $Request -Name 'dir' -Default 'desc')
                if ($dir -notin @('asc', 'desc')) { $dir = 'desc' }
                Send-Json -Response $Response -Data (Get-SbaRunPage `
                    -Page ((Get-QueryInt -Request $Request -Name 'page' -Default 1)) `
                    -Size ((Get-QueryInt -Request $Request -Name 'size' -Default 50)) `
                    -Search ([string](Get-QueryValue -Request $Request -Name 'q' -Default '')) `
                    -Outcome $o `
                    -Trigger ([string](Get-QueryValue -Request $Request -Name 'trigger' -Default '')) `
                    -Status ([string](Get-QueryValue -Request $Request -Name 'status' -Default '')) `
                    -From ([string](Get-QueryValue -Request $Request -Name 'from' -Default '')) `
                    -To ([string](Get-QueryValue -Request $Request -Name 'to' -Default '')) `
                    -Sort ([string](Get-QueryValue -Request $Request -Name 'sort' -Default '_started')) `
                    -Dir $dir)
                return
            }
            Send-Json -Response $Response -Data @(Get-SbaRun)
            return
        }
        '^/api/runs/(?<id>\d+)$' {
            $id = [int]$Matches['id']
            $run = Get-SbaRun -RunId $id
            if (-not $run) { Send-Error -Response $Response -Message 'Run not found' -Status 404; return }
            # A failure whose cause is a VBR setting rather than the backup is
            # annotated here, so the console can say what it means instead of
            # showing a raw Veeam string that reads like an unrecoverable
            # machine. Added to the row rather than returned separately so the
            # UI keeps one object per machine.
            $runVms = @(Get-SbaRunVms -RunId $id)
            foreach ($rv in $runVms) {
                $hint = Get-SbaFailureHint -Message ([string](Get-SbaOrElse $rv['error_message'] ''))
                if ($hint) {
                    $rv['failure_cause']  = $hint.Cause
                    $rv['failure_action'] = $hint.Action
                }
            }
            Send-Json -Response $Response -Data ([pscustomobject]@{
                run = $run
                vms = $runVms
            })
            return
        }
        # Every machine's steps, for the run's CSV and PDF (24/11/2026).
        '^/api/runs/(?<id>\d+)/steps$' {
            Send-Json -Response $Response -Data @(Get-SbaRunSteps -RunId ([int]$Matches['id']))
            return
        }
        # The picture of a verified machine's lab copy (24/11/2026), by its
        # run_vm id: the file name comes from the database, never the page.
        '^/api/runvm/(?<id>\d+)/screen$' {
            $f = [string](Get-SbaOrElse (Invoke-SbaDbScalar -Sql 'SELECT screen_file FROM run_vm WHERE id = @id;' -Params @{ id = [int]$Matches['id'] }) '')
            $p = $(if (Test-SbaScreenFileName -Name $f) { Join-Path (Get-SbaScreenDir) $f } else { '' })
            if (-not $p -or -not (Test-Path -LiteralPath $p)) { Send-Error -Response $Response -Message 'No picture of this verification.' -Status 404; return }
            # ?l=1: with the band that says what it is of, unless that is
            # switched off; ?dl=1: as a file, named after the machine.
            $rvId = [int]$Matches['id']
            $bytes = $null
            if ((Get-QueryValue -Request $Request -Name 'l') -eq '1' -and [bool](Get-SbaSetting -Key 'screens.label')) {
                try { $bytes = Get-SbaScreenLabelled -RunVmId $rvId }
                catch { Write-SbaLogWarn -Component 'Orchestrator' -CorrelationId $Cid -Message 'The picture''s label could not be drawn; shown without it' -Context @{ runVmId = $rvId; error = $_.Exception.Message } }
            }
            $fn = ''
            if ((Get-QueryValue -Request $Request -Name 'dl') -eq '1') {
                $facts = Get-SbaScreenFacts -RunVmId $rvId
                $fn = ('{0}-{1}.jpg' -f ($facts.Machine -replace '[^\w.-]', '_'), ($facts.Taken -replace '(\d\d)/(\d\d)/(\d{4}) (\d\d):(\d\d)', '$3-$2-$1-$4$5'))
            }
            $Response.Headers.Add('Cache-Control', 'private, max-age=86400')
            if ($bytes) {
                $Response.StatusCode = 200; $Response.ContentType = 'image/jpeg'; $Response.ContentLength64 = $bytes.Length
                if ($fn) { $Response.Headers.Add('Content-Disposition', ('attachment; filename="{0}"' -f $fn)) }
                $Response.OutputStream.Write($bytes, 0, $bytes.Length)
            } else { Send-StreamFile -Response $Response -Path $p -ContentType 'image/jpeg' -Filename $fn }
            return
        }
        '^/api/screens/usage$' {
            Send-Json -Response $Response -Data (Get-SbaScreenUsage)
            return
        }
        '^/api/runvm/(?<id>\d+)/log$' {
            # The machine's timeline, worded for people (Get-SbaRunVmTimeline);
            # Veeam's own title stays on each step as Raw.
            Send-Json -Response $Response -Data @(Get-SbaRunVmTimeline -RunVmId ([int]$Matches['id']))
            return
        }
        # What the SureBackup job's own log says about the machine, step by
        # step (20/11/2026): under "Show Veeam log" in What happened.
        '^/api/runvm/(?<id>\d+)/veeamlog$' {
            try { Send-Json -Response $Response -Data (Get-SbaSureBackupJobLog -RunVmId ([int]$Matches['id'])) }
            catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Veeam' -Cid $Cid }
            return
        }
        # The Veeam log folder of the SureBackup job that verified a machine
        # (21/11/2026; until then, wrongly, of its backup job), for a machine
        # that failed: where it is on this server, the files in it, and
        # (administrators) those files as a zip. A failed verification is
        # explained by the job that ran it, not the one that made the backup.
        # Asked for by run_vm id, never by a name or path from the page.
        '^/api/runvm/(?<id>\d+)/joblogs(?<zip>\.zip|/open)?$' {
            $rvId = [int]$Matches['id']; $asZip = ($Matches['zip'] -eq '.zip'); $asOpen = ($Matches['zip'] -eq '/open')
            if ($asOpen -and $method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            if (-not $asOpen -and $method -ne 'GET') { Send-Error -Response $Response -Message 'GET required' -Status 405; return }
            $sbj = Resolve-SbaSureBackupJobLog -RunVmId $rvId
            if (-not $sbj) { Send-Error -Response $Response -Message 'That machine is not in any run.' -Status 404; return }
            if (-not $sbj.JobName) { Send-Error -Response $Response -Message ([string]$sbj.Why) -Status 404; return }
            $job = [string]$sbj.JobName; $vmn = [string]$sbj.Vm; $sbDir = [string]$sbj.Dir
            # File Explorer can be opened only on this server's own desktop
            # (20/11/2026): offered when the console is opened on the server
            # itself and this process runs in a signed-in session -- it does,
            # started by Launch-Dashboard.cmd -- never from another computer.
            $canOpen = $false
            try { $canOpen = [bool]$Request.IsLocal -and ([Diagnostics.Process]::GetCurrentProcess().SessionId -ne 0) } catch {}
            if ($asOpen) {
                if (-not $user -or $user.Role -ne 'admin') { Send-Error -Response $Response -Message 'Only an administrator can open Veeam''s log folders.' -Status 403; return }
                if (-not $canOpen) { Send-Error -Response $Response -Message ('File Explorer opens on {0} only, from a console opened there.' -f $env:COMPUTERNAME) -Status 409; return }
                $dir = $sbDir
                if (-not $dir) { Send-Error -Response $Response -Message ('The log folder of "{0}" is not on this server.' -f $job) -Status 404; return }
                # A file of that folder to select, by name only: never a path from the page.
                $want = [string](Get-BodyProp -Body $body -Name 'file' -Default '')
                $sel = $null
                if ($want) {
                    $f = @(Get-ChildItem -LiteralPath $dir -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.FullName.Substring($dir.Length + 1) -ieq $want }) | Select-Object -First 1
                    if ($f) { $sel = $f.FullName }
                }
                try {
                    if ($sel) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"{0}"' -f $sel) }
                    else      { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $dir) }
                    Write-SbaAudit -Username ([string]$user.Username) -Action 'Opened a Veeam log folder' -Target ('{0} ({1})' -f $job, $vmn) -Method 'POST' -Path $Path -Status 200
                    Send-Json -Response $Response -Data ([pscustomobject]@{ Opened = $true; Path = $(if ($sel) { $sel } else { $dir }); Server = $env:COMPUTERNAME })
                } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Veeam' -Cid $Cid }
                return
            }
            if (-not $asZip) {
                try {
                    # One folder per machine (and lab): every file in it is about
                    # the machine. The pre-1.6 folder was the lab's: filter by name.
                    $info = Get-SbaVeeamJobLogInfo -JobName $job -VmName $(if ($sbj.Legacy) { $vmn } else { '' }) -Dir $sbDir -RunEnd $sbj.To
                    $info | Add-Member -NotePropertyName VmName -NotePropertyValue $vmn -Force
                    $info | Add-Member -NotePropertyName CanOpen -NotePropertyValue $canOpen -Force
                    Send-Json -Response $Response -Data $info
                }
                catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Veeam' -Cid $Cid }
                return
            }
            # Veeam's logs carry host names, paths and accounts: administrators only.
            if (-not $user -or $user.Role -ne 'admin') { Send-Error -Response $Response -Message 'Only an administrator can download Veeam logs.' -Status 403; return }
            $zp = $null
            try {
                $zp = New-SbaVeeamJobLogZip -JobName $job -VmName $(if ($sbj.Legacy) { $vmn } else { '' }) -Dir $sbDir
                if (-not $zp) { Send-Error -Response $Response -Message ('The log folder of "{0}" is not on this server.' -f $job) -Status 404; return }
                $fn = ('SureBackup-joblogs-{0}-{1}.zip' -f ($vmn -replace '[^\w.-]', '_'), (Get-Date).ToString('yyyy-MM-dd'))
                Write-SbaAudit -Username ([string]$user.Username) -Action 'Downloaded Veeam job logs' -Target ('{0} ({1})' -f $job, $vmn) -Method 'GET' -Path $Path -Status 200
                Send-StreamFile -Response $Response -Path $zp -ContentType 'application/zip' -Filename $fn
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Veeam' -Cid $Cid }
            finally { if ($zp) { Remove-Item -LiteralPath $zp -Force -ErrorAction SilentlyContinue } }
            return
        }
        '^/api/runs/(?<id>\d+)/csv$' {
            $id = [int]$Matches['id']
            if (-not (Invoke-SbaDbScalar -Sql 'SELECT 1 FROM run WHERE id = @id;' -Params @{ id = $id })) {
                Send-Error -Response $Response -Message 'Run not found' -Status 404; return
            }
            $p = Export-SbaRunCsv -RunId $id
            try { Send-StreamFile -Response $Response -Path $p -ContentType 'text/csv; charset=utf-8' -Filename ([IO.Path]::GetFileName($p)) }
            finally { try { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } catch {} }
            return
        }

        # ---- calendar ------------------------------------------------------
        '^/api/calendar$' {
            $m = [string](Get-QueryValue -Request $Request -Name 'month' -Default ((Get-Date).ToString('yyyy-MM')))
            if ($m -notmatch '^\d{4}-(0[1-9]|1[0-2])$') {
                Send-Error -Response $Response -Message 'month must be yyyy-MM, with a month from 01 to 12' -Status 400; return
            }
            # "current" says whether the run counts toward the cycle and round in
            # progress: a day can hold runs from before a Start over or the
            # cycle's start, and the calendar tells the two apart.
            $cur = Get-SbaCurrentCycle
            $calRuns = @(Invoke-SbaDbQuery -Sql @'
SELECT r.id, r.run_date, r.round, r.status, r.trigger, r.started_utc, r.ended_utc,
       r.selected, r.passed, r.warned, r.failed, r.skipped,
       CASE WHEN r.cycle_id = @c AND r.round = @rd THEN 1 ELSE 0 END AS current
FROM   run r
WHERE  r.run_date LIKE @m
ORDER  BY r.run_date, r.started_utc;
'@ -Params @{ m = ($m + '%'); c = [int]$cur.Id; rd = [int]$cur.Round })
            # Each run's machines, for the squares of a day and its list
            # (24/11/2026): name and result, a machine with no test on as
            # BootOnly (Test-SbaBootOnlyRow's rule).
            $byRun = @{}
            foreach ($x in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.run_id, v.name,
       CASE WHEN rv.result IN ('Success', 'Warning') AND rv.heartbeat = 'Disabled' AND rv.ping = 'Disabled'
                 AND COALESCE(rv.test_script, '') IN ('', 'Disabled') AND COALESCE(rv.validation, '') IN ('', 'Disabled')
                 AND COALESCE(rv.virus_scan, '') IN ('', 'Disabled') AND COALESCE(rv.yara_scan, '') IN ('', 'Disabled')
            THEN 'BootOnly' ELSE rv.result END AS result
FROM   run_vm rv JOIN run r ON r.id = rv.run_id JOIN vm v ON v.id = rv.vm_id
WHERE  r.run_date LIKE @m
ORDER  BY rv.run_id, v.name COLLATE NOCASE;
'@ -Params @{ m = ($m + '%') })) {
                $k = [int]$x['run_id']
                if (-not $byRun.ContainsKey($k)) { $byRun[$k] = New-Object System.Collections.Generic.List[object] }
                $byRun[$k].Add([pscustomobject]@{ n = [string]$x['name']; r = $(if ($x['result'] -is [DBNull]) { '' } else { [string]$x['result'] }) })
            }
            foreach ($cr in $calRuns) { $cr['vms'] = $(if ($byRun.ContainsKey([int]$cr['id'])) { $byRun[[int]$cr['id']].ToArray() } else { , @() }) }
            Send-Json -Response $Response -Data $calRuns
            return
        }

        # ---- settings ------------------------------------------------------
        '^/api/settings$' {
            if ($method -eq 'PUT') {
                if ($null -eq $body) { Send-Error -Response $Response -Message 'Send the settings to change.' -Status 400; return }
                $h = @{}
                foreach ($p in $body.PSObject.Properties) { $h[$p.Name] = $p.Value }
                # The Test Profile by the same rules as a machine's override:
                # the page's min/max only bound the arrows, and a typed 5 %
                # memory used to be stored and fail every boot that night.
                $bad = foreach ($k in @($h.Keys)) {
                    if (-not (Get-SbaTestSettingKeys).Contains($k)) { continue }
                    try { $h[$k] = ConvertTo-SbaTestSettingValue -Key $k -Value $h[$k] } catch { $_.Exception.Message.TrimEnd('.') }
                }
                # Capacity assumptions from the Virtual Labs page, bounded here
                # rather than trusted from the page's arrows.
                $ranges = @{ 'placement.hostMemoryCeilingPct' = @(50, 100, 'Host memory ceiling'); 'placement.changeRatePct' = @(1, 100, 'Cache needed per machine')
                             'placement.dynamicEditMinutes' = @(0, 30, 'Network edit time'); 'backup.keep' = @(1, 90, 'Database copies to keep')
                             'sandbox.warnHours' = @(0, 168, 'Remind about a sandbox after'); 'sandbox.autoStopHours' = @(0, 720, 'Stop a sandbox by itself after')
                             'screens.keepFailedDays' = @(1, 3650, 'Keep pictures of failures for'); 'screens.maxMB' = @(50, 100000, 'Disk limit for pictures')
                             'screens.holdSec' = @(0, 600, 'Time for the sign-in screen') }
                if ($h.ContainsKey('screens.keepPassed')) {
                    $kp = ConvertTo-SbaScreenKeep -Value ([string]$h['screens.keepPassed'])
                    if ($kp) { $h['screens.keepPassed'] = $kp.Value }
                    else { $bad = @(@($bad) | Where-Object { $_ }) + @('Pictures of passed verifications: keep the last 1 to 100 of each machine, or all for 1 to 3650 days') }
                }
                # Idle sign-out: 10 to 120 minutes. Under ten the session's
                # five-minute slide could end it under someone who is working;
                # over 120 is the ceiling, there is no "never".
                if ($h.ContainsKey('security.idleLogoutMinutes')) {
                    $n = 0
                    if (-not [int]::TryParse([string]$h['security.idleLogoutMinutes'], [ref]$n) -or $n -lt 10 -or $n -gt 120) {
                        $bad = @(@($bad) | Where-Object { $_ }) + @('Sign-out after inactivity must be 10 to 120 minutes')
                    } else { $h['security.idleLogoutMinutes'] = $n }
                }
                # Lab selection's old settings (until 07/11/2026) are no longer
                # read; an older page that still sends them is not refused.
                foreach ($k in @('placement.scope','placement.fallback','placement.choice','placement.networkCheck')) { [void]$h.Remove($k) }
                # Only settings the console has (23/11/2026). Any key used to be
                # stored, the tool's own records among them (when the inventory
                # was read, which month's report was sent, the Start over undo),
                # so a request could make the tool skip a report or a refresh.
                # Those and unknown keys are left out and logged, not refused,
                # so an older page open somewhere still saves what it may.
                $known = @((Get-SbaSettingKeys) | Where-Object { $_ -notin $script:SbaToolOwnedSettings })
                $dropped = @(@($h.Keys) | Where-Object { $known -notcontains $_ })
                foreach ($k in $dropped) { [void]$h.Remove($k) }
                if ($dropped.Count) {
                    Write-SbaLogWarn -Component 'Server' -CorrelationId $Cid -Message 'Settings not taken: not settable from the console' -Context @{ keys = ($dropped -join ',') }
                }
                if (-not $h.Count -and $dropped.Count) { Send-Error -Response $Response -Message ('These settings cannot be changed here: ' + ($dropped -join ', ') + '.') -Status 400; return }
                if ($h.ContainsKey('rotation.newMachineFrequency') -and ([string]$h['rotation.newMachineFrequency']) -notin @('often', 'normal', 'paused')) {
                    $bad = @(@($bad) | Where-Object { $_ }) + @('New machines must start as More often, Standard or Not verified')
                }
                # How many times a cycle a More often machine is verified (23/11/2026).
                if ($h.ContainsKey('rotation.oftenTimes')) {
                    $n = 0
                    if (-not [int]::TryParse([string]$h['rotation.oftenTimes'], [ref]$n) -or $n -lt 2 -or $n -gt 4) {
                        $bad = @(@($bad) | Where-Object { $_ }) + @('More often must be 2, 3 or 4 times a cycle')
                    } else { $h['rotation.oftenTimes'] = $n }
                }
                # Where each vCenter's machines are verified: both sides must be
                # configured vCenters; "own" (or the same vCenter) is left out.
                if ($h.ContainsKey('placement.testVCenter')) {
                    $known = @(Get-SbaConfiguredVCenters | ForEach-Object { Get-SbaVcKey -VcHost $_.Host })
                    $m = Get-SbaTestVCenterMap -Value $h['placement.testVCenter']
                    $why = @(@(@($m.Keys) | Where-Object { $known -notcontains $_ } | ForEach-Object { 'Not a configured vCenter: ' + $_ }) +
                             @(@($m.Values) | ForEach-Object { Test-SbaTestTarget -Target $_ -KnownVCenters $known }) | Where-Object { $_ } | Select-Object -Unique)
                    if ($why.Count) { $bad = @(@($bad) | Where-Object { $_ }) + $why }
                    else { $h['placement.testVCenter'] = $m }
                }
                # Where each folder's machines are verified: a configured
                # vCenter's folder on the left, 'own' or a configured vCenter
                # on the right.
                if ($h.ContainsKey('placement.testFolder')) {
                    $known = @(Get-SbaConfiguredVCenters | ForEach-Object { Get-SbaVcKey -VcHost $_.Host })
                    $m = Get-SbaTestFolderMap -Value $h['placement.testFolder']
                    $why = @(@(@($m.Keys) | ForEach-Object { ($_ -split '\|', 2)[0] } | Where-Object { $known -notcontains $_ } | ForEach-Object { 'Not a configured vCenter: ' + $_ }) +
                             @(@($m.Values) | ForEach-Object { Test-SbaTestTarget -Target $_ -KnownVCenters $known }) | Where-Object { $_ } | Select-Object -Unique)
                    if ($why.Count) { $bad = @(@($bad) | Where-Object { $_ }) + $why }
                    else { $h['placement.testFolder'] = $m }
                }
                # Where each tag's machines are verified (07/11/2026).
                if ($h.ContainsKey('placement.testTag')) {
                    $known = @(Get-SbaConfiguredVCenters | ForEach-Object { Get-SbaVcKey -VcHost $_.Host })
                    $m = Get-SbaTestTagMap -Value $h['placement.testTag']
                    $why = @(@(@($m.Values) | ForEach-Object { Test-SbaTestTarget -Target $_ -KnownVCenters $known }) | Where-Object { $_ } | Select-Object -Unique)
                    if ($why.Count) { $bad = @(@($bad) | Where-Object { $_ }) + $why }
                    else { $h['placement.testTag'] = $m }
                }
                # Test settings for the machines of a folder or a tag.
                if ($h.ContainsKey('tests.groupRules')) {
                    try { $h['tests.groupRules'] = ConvertTo-SbaTestGroupRules -Value $h['tests.groupRules'] }
                    catch { $bad = @(@($bad) | Where-Object { $_ }) + @($_.Exception.Message.TrimEnd('.')) }
                }
                if ($h.ContainsKey('backup.time') -and [string]$h['backup.time'] -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') {
                    $bad = @(@($bad) | Where-Object { $_ }) + @('Backup time must be a time of day such as 02:00')
                }
                if ($h.ContainsKey('lab.dynamicMasqueradeBase')) {
                    $ip = $null
                    if (-not [System.Net.IPAddress]::TryParse([string]$h['lab.dynamicMasqueradeBase'], [ref]$ip) -or $ip.AddressFamily -ne 'InterNetwork' -or
                        -not (Get-SbaPrivateRange -Ip ([string]$h['lab.dynamicMasqueradeBase']))) {
                        $bad = @(@($bad) | Where-Object { $_ }) + @('Masquerade base must be a private IPv4 address (10.x, 172.16-31.x or 192.168.x), such as 172.24.0.0')
                    }
                }
                $bad = @(@($bad) | Where-Object { $_ }) + @(foreach ($k in @($h.Keys)) {
                    if (-not $ranges.ContainsKey($k)) { continue }
                    $n = 0; $r = $ranges[$k]
                    if (-not [int]::TryParse([string]$h[$k], [ref]$n) -or $n -lt $r[0] -or $n -gt $r[1]) { '{0} must be a whole number from {1} to {2}' -f $r[2], $r[0], $r[1] } else { $h[$k] = $n }
                })
                if ($bad.Count) { Send-Error -Response $Response -Message ((@($bad) -join '; ') + '.') -Status 400; return }
                [void](Set-SbaSettings -Settings $h)
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Settings saved' -Context @{ keys = ($h.Keys -join ',') }
                # A folder or tag rule may say how often its machines are
                # verified: the machines without their own choice follow it now.
                if ($h.ContainsKey('tests.groupRules')) {
                    try {
                        $nf = Update-SbaVmInheritedFrequency
                        if ($nf) { Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Frequency rules applied' -Context @{ changed = $nf } }
                    } catch { Write-SbaLogWarn -Component 'Server' -CorrelationId $Cid -Message 'Could not apply the frequency rules' -Context @{ error = $_.Exception.Message } }
                }
            }
            Send-Json -Response $Response -Data (Get-SbaSettings)
            return
        }

        # ---- connections ---------------------------------------------------
        '^/api/config$' {
            if ($method -eq 'PUT') {
                $c = Import-SbaConfig
                # Each value checked before it is written (23/11/2026): config.json
                # is read when the console starts, and a port of "abc" or a host
                # of "*" kept the console from starting at all.
                $bad = @()
                foreach ($section in @('server','vbr','run','logging')) {
                    $sec = Get-BodyProp -Body $body -Name $section
                    if ($null -eq $sec) { continue }
                    foreach ($p in $sec.PSObject.Properties) {
                        if (-not $c.$section.PSObject.Properties[$p.Name]) { continue }
                        $why = Test-SbaConfigValue -Section $section -Name $p.Name -Value $p.Value
                        if ($why) { $bad += $why } else { $c.$section.$($p.Name) = $p.Value }
                    }
                }
                if ($bad.Count) { Send-Error -Response $Response -Message ((@($bad) -join '; ') + '.') -Status 400; return }
                # vcenters is a list, so it is replaced wholesale rather than
                # merged key by key -- that is how a removal reaches the file
                # at all. Normalised on the way in so a host typed with odd
                # case or trailing space cannot become a second vCenter.
                # Read off the body itself: Get-BodyProp hands an empty list
                # back as $null, and removing the last vCenter was lost.
                if ($body -and $body.PSObject.Properties['vcenters'] -and $null -ne $body.vcenters) {
                    $c.vcenters = @(ConvertTo-SbaVCenterList -Entries @($body.vcenters))
                }
                [void](Save-SbaConfig -Config $c)
                Set-SbaLogConfigFromConfig
                # The vCenters the first-run wizard left out; one configured
                # again is taken off that list for good.
                if ($body -and $body.PSObject.Properties['vcentersLeftOut'] -and $null -ne $body.vcentersLeftOut) {
                    Set-SbaLeftOutVCenters -VcHost @($body.vcentersLeftOut | ForEach-Object { [string]$_ })
                }
                if ([string](Get-SbaSetting -Key 'setup.vcLeftOut')) { Set-SbaLeftOutVCenters -VcHost @(Get-SbaLeftOutVCenters) }
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Connection settings saved'
            }
            $c = Import-SbaConfig
            Send-Json -Response $Response -Data ([pscustomobject]@{
                server   = $c.server
                vbr      = $c.vbr
                vcenters = @($c.vcenters)
                vcentersLeftOut = @(Get-SbaLeftOutVCenters)
                run      = $c.run
                logging  = $c.logging
                # Presence only. A secret is never returned, not even masked,
                # so the UI cannot accidentally round-trip one back.
                # Presence per vCenter, keyed by host, because there is no
                # longer one vCenter credential to report on.
                secrets = [pscustomobject]@{
                    vbr      = (Test-SbaSecret -Name 'vbr.password')
                    smtp     = (Test-SbaSecret -Name 'smtp.password')
                    vcenters = @(foreach ($v in @($c.vcenters)) {
                        [pscustomobject]@{
                            host     = [string]$v.host
                            password = (Test-SbaSecret -Name (Get-SbaVCenterSecretName -VcHost $v.host))
                        }
                    })
                }
            })
            return
        }
        '^/api/config/secret$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $name  = [string](Get-BodyProp -Body $body -Name 'name' -Default '')
            $value = [string](Get-BodyProp -Body $body -Name 'value' -Default '')
            # Per-vCenter names are accepted only for a vCenter that is
            # actually configured, so the store cannot be filled with keys for
            # hosts nothing will ever read.
            $allowed = [System.Collections.Generic.List[string]]::new()
            $allowed.AddRange([string[]]@('vbr.password','smtp.password'))
            foreach ($v in @((Import-SbaConfig).vcenters)) {
                [void]$allowed.Add((Get-SbaVCenterSecretName -VcHost $v.host))
            }
            if ($name -notin $allowed) {
                Send-Error -Response $Response -Message 'Unknown secret name' -Status 400; return
            }
            Set-SbaSecret -Name $name -Value $value
            Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'Secret stored' -Context @{ name = $name; cleared = [string]::IsNullOrEmpty($value) }
            Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true })
            return
        }
        '^/api/config/discover-vcenter$' {
            # The REST route for this is license-gated, and it is needed at
            # exactly the moment nothing is configured yet -- so an empty
            # answer here used to read as "VBR has no vCenter registered" when
            # the truth was "this edition will not tell us". The Veeam module
            # answers the same question on every edition, so it is the
            # fallback and the result is what decides, not the route.
            try {
                $found = @()
                try { $found = @(Get-SbaVbrVCenterHint -CorrelationId $Cid) } catch {}
                # A vCenter, not merely a row: REST can answer with standalone
                # ESXi hosts and no vCenter, and the page filters on IsVCenter,
                # so counting rows would let an empty list through as an answer.
                if (@($found | Where-Object { $_.IsVCenter }).Count -eq 0) {
                    $found = @(Get-SbaVeeamVCenterHint -CorrelationId $Cid)
                }
                Send-Json -Response $Response -Data $found
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Cid $Cid }
            return
        }
        '^/api/connections/test$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $which = [string](Get-BodyProp -Body $body -Name 'target' -Default 'vbr')
            try {
                if ($which -eq 'vcenter') {
                    # An explicit host tests that one; without it, every
                    # configured vCenter is tested and reported separately.
                    $vh = [string](Get-BodyProp -Body $body -Name 'host' -Default '')
                    Disconnect-SbaVcRest -VcHost $vh -CorrelationId $Cid
                    if ($vh) {
                        Send-Json -Response $Response -Data (Test-SbaVcRest -VcHost $vh -CorrelationId $Cid)
                    } else {
                        Send-Json -Response $Response -Data @(Test-SbaVcRestAll -CorrelationId $Cid)
                    }
                } else {
                    Disconnect-SbaVbrRest
                    Send-Json -Response $Response -Data (Test-SbaVbrRest -CorrelationId $Cid)
                }
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Cid $Cid }
            return
        }

        # ---- inventory -----------------------------------------------------
        '^/api/inventory/refresh$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }


            # 409, not a second refresh: two would race each other's writes
            # to the vm table. The answer names the refresh already running
            # so the console simply attaches to it.
            if ($script:SbaRefresh.State -eq 'running') {
                Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{
                    error = 'An inventory refresh is already running.'; correlationId = $script:SbaRefresh.Cid
                })
                return
            }
            Start-SbaRefreshWorker -Cid $Cid -Trigger 'manual'
            Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; correlationId = $Cid })
            return
        }

        # Progress of the refresh, polled. ?since=N returns the events after
        # the first N, so each poll carries only what is new. Also how a
        # reloaded page finds out a refresh is under way and re-attaches.
        '^/api/inventory/refresh/status$' {
            $since = (Get-QueryInt -Request $Request -Name 'since' -Default 0)
            $brief = [string](Get-QueryValue -Request $Request -Name 'brief' -Default '') -eq '1'
            Send-Json -Response $Response -Data (Get-SbaRefreshStatus -Since $since -Brief:$brief)
            return
        }

        # ---- schedule / run ------------------------------------------------
        '^/api/schedule$' {
            switch ($method) {
                'POST' {
                    try {
                        $time  = [string](Get-BodyProp -Body $body -Name 'timeOfDay' -Default '')
                        $user  = [string](Get-BodyProp -Body $body -Name 'runAsUser' -Default 'SYSTEM')
                        $pw    = [string](Get-BodyProp -Body $body -Name 'password' -Default '')
                        if ($time) {
                            $c = Import-SbaConfig; $c.run.time = $time; [void](Save-SbaConfig -Config $c)
                        }
                        $sp = @{ CorrelationId = $Cid }
                        if ($time) { $sp['TimeOfDay'] = $time }
                        if ($user) { $sp['RunAsUser'] = $user }
                        if ($pw)   { $sp['Password']  = $pw }
                        Send-Json -Response $Response -Data (Register-SbaScheduledTask @sp)
                    } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Schedule' -Cid $Cid }
                    return
                }
                'DELETE' {
                    try { Send-Json -Response $Response -Data ([pscustomobject]@{ removed = (Unregister-SbaScheduledTask -CorrelationId $Cid) }) }
                    catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Schedule' -Cid $Cid }
                    return
                }
                # Pause and resume, as distinct from remove. Removing throws
                # away the run time and the account with it; pausing keeps both
                # and simply stops the task firing, which is what an operator
                # wants during maintenance, a migration, or a week when the
                # labs are needed for something else.
                'PATCH' {
                    try {
                        $on = [bool](Get-BodyProp -Body $body -Name 'enabled' -Default $true)
                        $t  = Set-SbaScheduledTaskEnabled -Enabled $on -CorrelationId $Cid
                        Send-Json -Response $Response -Data ([pscustomobject]@{
                            task       = $t
                            resultText = $(if ($t) { Get-SbaTaskResultText -Code $t.LastTaskResult } else { $null })
                            runTime    = (Import-SbaConfig).run.time
                        })
                    } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Schedule' -Cid $Cid -Status 400 }
                    return
                }
                default {
                    $t = $null
                    try { $t = Get-SbaScheduledTask } catch {}
                    Send-Json -Response $Response -Data ([pscustomobject]@{
                        task       = $t
                        resultText = $(if ($t) { Get-SbaTaskResultText -Code $t.LastTaskResult } else { $null })
                        runTime    = (Import-SbaConfig).run.time
                        windows    = @(Get-SbaMaintenanceWindows)
                        today      = (Get-SbaMaintenanceWindowFor)
                    })
                    return
                }
            }
        }
        '^/api/run$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $q  = [int](Get-BodyProp -Body $body -Name 'quota' -Default 0)
                $fo = [bool](Get-BodyProp -Body $body -Name 'force' -Default $false)

                # Both answers are given HERE rather than left for the runner to
                # discover: the runner only reaches its own guards after a full
                # inventory refresh, so the operator waited a minute to be told
                # nothing happened -- and the UI, holding only a PID, reported a
                # run that had in fact already given up.
                #
                # Get-SbaRunPreflight is the verdict New-SbaRun enforces, read
                # only, so the console and the runner cannot drift apart. It
                # also judges by HEARTBEAT: a row left saying "running" by a
                # process that is gone is NOT in progress, and must not wall
                # the console off from starting a run -- the runner's
                # reconciler closes that row on its way in.
                $verdict = Get-SbaRunPreflight
                $today   = $(if ($verdict) { Get-SbaTodayRun } else { $null })

                # A live run must not be duplicated, and -Force does not buy
                # past it: two runners would drive the same labs and overwrite
                # each other's rows. New-SbaRun refuses this independently --
                # even under -Force -- so asking BEFORE the force test only
                # saves a spawn that could have done nothing but exit, and an
                # "Run started." the console had no business reporting.
                if ($verdict -and $verdict.Status -eq 'skipped-in-progress') {
                    Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{
                        error      = 'A run is already in progress.'
                        inProgress = $true
                        run        = $today
                    })
                    return
                }

                # A day that has FINISHED is the operator's call:
                # verifying more machines today is a coverage decision they
                # are entitled to make, so -Force passes here.
                if (-not $fo -and $verdict -and $verdict.Status -eq 'skipped-already-ran') {
                    Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{
                        error      = 'A run for today has already finished.'
                        alreadyRan = $true
                        run        = $today
                    })
                    return
                }

                # Always a detached child process: a run can take hours and
                # must never occupy the HTTP listener.
                $p = Start-SbaRunProcess -Quota $q -Force:$fo -CorrelationId $Cid

                # Remembered so /api/run/active can report the first minute of
                # a run, before the run row exists to be read.
                Reset-SbaRunnerCache
                $script:SbaLastSpawn = [pscustomobject]@{
                    Pid        = $p.Pid
                    StartedUtc = (Get-Date).ToUniversalTime().ToString('o')
                    Quota      = $q
                    Force      = $fo
                    RunLog     = (Split-Path -Leaf $p.RunLog)
                }
                Send-Json -Response $Response -Data $p
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Schedule' -Cid $Cid }
            return
        }

        '^/api/runs/(?<id>\d+)/stop$' {
            # Stopping is a change, so the readonly rule above has already
            # refused it for a read-only session.
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $id  = [int]$Matches['id']
                $who = [string]$(if ($user) { $user.Username } else { '' })
                $r   = Request-SbaRunStop -RunId $id -By $who -CorrelationId $Cid
                Send-Json -Response $Response -Data $r
            } catch {
                # "already finished" is the operator racing the run, not a
                # server fault: answer it as a conflict with the reason.
                Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{ error = $_.Exception.Message })
            }
            return
        }

        # ---- governance: audit, maintenance windows, trends, report ----------
        '^/api/audit$' {
            if ($user.Role -ne 'admin') { Send-Error -Response $Response -Message 'Administrator access is required.' -Status 403; return }
            Send-Json -Response $Response -Data (Get-SbaAuditPage `
                -Page ((Get-QueryInt -Request $Request -Name 'page' -Default 1)) `
                -Size ((Get-QueryInt -Request $Request -Name 'size' -Default 50)) `
                -User ([string](Get-QueryValue -Request $Request -Name 'user' -Default '')) `
                -Search ([string](Get-QueryValue -Request $Request -Name 'q' -Default '')) `
                -From ([string](Get-QueryValue -Request $Request -Name 'from' -Default '')) `
                -To ([string](Get-QueryValue -Request $Request -Name 'to' -Default '')))
            return
        }
        '^/api/windows$' {
            if ($method -eq 'POST') {
                try {
                    $w = Add-SbaMaintenanceWindow -Start ([string](Get-BodyProp -Body $body -Name 'start' -Default '')) `
                            -End ([string](Get-BodyProp -Body $body -Name 'end' -Default '')) `
                            -Reason ([string](Get-BodyProp -Body $body -Name 'reason' -Default '')) -By ([string]$user.Username)
                    Send-Json -Response $Response -Data @($w)
                } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
                return
            }
            $past = [string](Get-QueryValue -Request $Request -Name 'past' -Default '') -eq '1'
            Send-Json -Response $Response -Data @(Get-SbaMaintenanceWindows -IncludePast:$past)
            return
        }
        '^/api/windows/(?<id>\d+)$' {
            if ($method -ne 'DELETE') { Send-Error -Response $Response -Message 'DELETE required' -Status 405; return }
            $wid = [int]$Matches['id']
            # An id that is not there is a 404, not a success -- the audit log
            # said "Removed a maintenance window" for windows that never existed.
            if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM maintenance_window WHERE id = @i;' -Params @{ i = $wid })) {
                Send-Error -Response $Response -Message 'That maintenance window does not exist (it may already have been removed).' -Status 404; return
            }
            Send-Json -Response $Response -Data @(Remove-SbaMaintenanceWindow -Id $wid)
            return
        }
        '^/api/trends$' {
            $mo = (Get-QueryInt -Request $Request -Name 'months' -Default 12)
            if ($mo -lt 1 -or $mo -gt 60) { $mo = 12 }
            Send-Json -Response $Response -Data (Get-SbaTrends -Months $mo)
            return
        }
        # The report as a document: shown in a window, printed to PDF, or
        # saved (download=1).
        '^/api/report/compliance$' {
            $mo = [string](Get-QueryValue -Request $Request -Name 'month' -Default ((Get-Date).ToString('yyyy-MM')))
            if ($mo -notmatch '^\d{4}-(0[1-9]|1[0-2])$') { Send-Error -Response $Response -Message 'month must be yyyy-MM, with a month from 01 to 12' -Status 400; return }
            if ([string](Get-QueryValue -Request $Request -Name 'format' -Default '') -eq 'pptx') {
                $ppt = $null
                try {
                    $ppt = Export-SbaCompliancePptx -Month $mo
                    Send-StreamFile -Response $Response -Path $ppt -ContentType 'application/vnd.openxmlformats-officedocument.presentationml.presentation' -Filename ('SureBackup-verification-report-{0}.pptx' -f $mo)
                } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Report' -Cid $Cid }
                finally { if ($ppt) { Remove-Item -LiteralPath $ppt -Force -ErrorAction SilentlyContinue } }
                return
            }
            # The message itself, for the preview in the monthly e-mail's window.
            if ([string](Get-QueryValue -Request $Request -Name 'format' -Default '') -eq 'mail') {
                Send-Text -Response $Response -Text (Get-SbaComplianceMailHtml -Month $mo) -ContentType 'text/html; charset=utf-8'
                return
            }
            if ([string](Get-QueryValue -Request $Request -Name 'format' -Default '') -eq 'pdf') {
                $pdf = $null
                try {
                    $pdf = Export-SbaCompliancePdf -Month $mo
                    Send-StreamFile -Response $Response -Path $pdf -ContentType 'application/pdf' -Filename ('SureBackup-verification-report-{0}.pdf' -f $mo)
                } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Report' -Cid $Cid }
                finally { if ($pdf) { Remove-Item -LiteralPath $pdf -Force -ErrorAction SilentlyContinue } }
                return
            }
            if ([string](Get-QueryValue -Request $Request -Name 'download' -Default '') -eq '1') {
                $Response.Headers.Add('Content-Disposition', ('attachment; filename="SureBackup-verification-report-{0}.html"' -f $mo))
            }
            Send-Text -Response $Response -Text (Get-SbaComplianceHtml -Month $mo -Embed:([string](Get-QueryValue -Request $Request -Name 'embed' -Default '') -eq '1')) -ContentType 'text/html; charset=utf-8'
            return
        }
        # ---- exports: any table or record as a PDF, or by e-mail ------------
        '^/api/export/document$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $pdf = $null
            if ($null -eq (Get-BodyProp -Body $body -Name 'doc')) { Send-Error -Response $Response -Message 'There is no document to export.' -Status 400; return }
            # What the page sent is checked first (400: the caller can fix it);
            # printing it is the server's job, and a failure there is logged.
            $doc = $null
            try { $doc = ConvertTo-SbaExportDoc -Doc (Get-BodyProp -Body $body -Name 'doc') }
            catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400; return }
            try {
                $pdf = ConvertTo-SbaPdf -Html (Get-SbaExportHtml -Doc $doc -By ([string]$user.Username)) -Name $doc.filename
                Send-StreamFile -Response $Response -Path $pdf -ContentType 'application/pdf' -Filename ($doc.filename + '.pdf')
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Export' -Cid $Cid }
            finally { if ($pdf) { Remove-Item -LiteralPath $pdf -Force -ErrorAction SilentlyContinue } }
            return
        }
        '^/api/export/mail$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $to = @([string](Get-BodyProp -Body $body -Name 'to' -Default '') -split '[,;\s]+' | Where-Object { $_ } | Select-Object -Unique)
                $bad = @($to | Where-Object { $_ -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$' })
                if (-not $to.Count) { throw 'Name at least one recipient.' }
                if ($bad.Count) { throw ('Not an e-mail address: {0}' -f ($bad -join ', ')) }
                if ($to.Count -gt 20) { throw 'An export can go to at most 20 recipients.' }
                if ($null -eq (Get-BodyProp -Body $body -Name 'doc')) { throw 'There is no document to export.' }
                $doc = ConvertTo-SbaExportDoc -Doc (Get-BodyProp -Body $body -Name 'doc')
                $sent = Send-SbaExport -Doc $doc -To $to -CorrelationId $Cid -By ([string]$user.Username) `
                    -Subject ([string](Get-BodyProp -Body $body -Name 'subject' -Default '')) `
                    -Note ([string](Get-BodyProp -Body $body -Name 'note' -Default '')) `
                    -Pdf ([bool](Get-BodyProp -Body $body -Name 'pdf' -Default $true)) `
                    -Csv ([bool](Get-BodyProp -Body $body -Name 'csv' -Default $false))
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; to = $to; attached = @($sent) })
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }

        # The monthly e-mail: on/off and who receives it, saved together so
        # it can never be switched on without anyone to send it to.
        '^/api/report/auto$' {
            if ($method -eq 'POST') {
                $on  = [bool](Get-BodyProp -Body $body -Name 'enabled' -Default $false)
                $raw = @([string](Get-BodyProp -Body $body -Name 'recipients' -Default '') -split '[,;\s]+' | Where-Object { $_ })
                $bad = @($raw | Where-Object { $_ -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$' })
                if ($bad.Count) { Send-Error -Response $Response -Message ('Not an e-mail address: {0}' -f ($bad -join ', ')) -Status 400; return }
                if ($on -and -not $raw.Count) { Send-Error -Response $Response -Message 'Name at least one recipient.' -Status 400; return }
                $set = @{ 'report.monthlyEmail' = $on; 'report.recipients' = (($raw | Select-Object -Unique) -join ', ') }
                # The day and time travel only when the dialog sent them, like
                # the subject below.
                $rd = Get-BodyProp -Body $body -Name 'sendDay' -Default $null
                if ($null -ne $rd) {
                    $dn = 0
                    if (-not [int]::TryParse([string]$rd, [ref]$dn) -or $dn -lt 1 -or $dn -gt 28) { Send-Error -Response $Response -Message 'The day must be a number from 1 to 28.' -Status 400; return }
                    $set['report.sendDay'] = $dn
                }
                $rt = Get-BodyProp -Body $body -Name 'sendTime' -Default $null
                if ($null -ne $rt) {
                    if (([string]$rt).Trim() -notmatch '^([01]?\d|2[0-3]):([0-5]\d)$') { Send-Error -Response $Response -Message 'The time must be HH:MM, 24-hour.' -Status 400; return }
                    $set['report.sendTime'] = ('{0:00}:{1}' -f [int]$Matches[1], $Matches[2])
                }
                # The subject travels only when the dialog sent one, so switching
                # the e-mail off does not forget it.
                $subj = Get-BodyProp -Body $body -Name 'subject' -Default $null
                if ($null -ne $subj) {
                    $subj = ([string]$subj).Trim()
                    if ($subj.Length -gt 200) { Send-Error -Response $Response -Message 'The subject can be at most 200 characters.' -Status 400; return }
                    $set['report.subject'] = $subj
                }
                [void](Set-SbaSettings -Settings $set)
            }
            Send-Json -Response $Response -Data ([pscustomobject]@{
                enabled    = [bool](Get-SbaSetting -Key 'report.monthlyEmail')
                recipients = @(Get-SbaReportRecipients)
                own        = [bool]([string](Get-SbaSetting -Key 'report.recipients'))
                # The last finished month that went out, for the Reports page.
                lastSent   = [string](Get-SbaSetting -Key 'report.lastSentMonth')
                smtp       = [bool]((Get-SbaSmtpSettings).Host)
                from       = [string](Get-SbaSmtpSettings).From
                # The automatic e-mail also goes to the Cc of Notifications.
                cc         = @((Get-SbaSmtpSettings).Cc | Where-Object { $_ })
                digestTo   = @((Get-SbaSmtpSettings).To | Where-Object { $_ })
                subject    = [string](Get-SbaSetting -Key 'report.subject')
                sendDay    = [int](Get-SbaOrElse (Get-SbaSetting -Key 'report.sendDay') 1)
                sendTime   = [string](Get-SbaOrElse (Get-SbaSetting -Key 'report.sendTime') '08:00')
                defaultSubject = Get-SbaReportSubjectDefault
            })
            return
        }
        '^/api/report/compliance/send$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $mo = [string](Get-BodyProp -Body $body -Name 'month' -Default '')
            if ($mo -notmatch '^\d{4}-(0[1-9]|1[0-2])$') { Send-Error -Response $Response -Message 'month must be yyyy-MM, with a month from 01 to 12' -Status 400; return }
            try {
                # From the send dialog (31/10/2026): who it goes to and its
                # subject, as the operator left them; else the usual ones.
                $to = @([string](Get-BodyProp -Body $body -Name 'to' -Default '') -split '[,;\s]+' | Where-Object { $_ } | Select-Object -Unique)
                if (-not $to.Count) { $to = @(Get-SbaReportRecipients) }
                $bad = @($to | Where-Object { $_ -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$' })
                if (-not $to.Count) { throw 'Name at least one recipient.' }
                if ($bad.Count) { throw ('Not an e-mail address: {0}' -f ($bad -join ', ')) }
                if ($to.Count -gt 20) { throw 'The report can go to at most 20 recipients.' }
                $subj = [string](Get-BodyProp -Body $body -Name 'subject' -Default '')
                if ($subj.Length -gt 200) { throw 'The subject can be at most 200 characters.' }
                Send-SbaComplianceReport -Month $mo -To $to -Subject $subj -NoCc -CorrelationId $Cid
                Write-SbaLogInfo -Component 'Report' -CorrelationId $Cid -Message 'Monthly report e-mailed by hand' -Context @{ month = $mo; to = ($to -join ', '); user = $user.Username }
                Send-Json -Response $Response -Data ([pscustomobject]@{ ok = $true; to = $to })
            } catch { Send-Error -Response $Response -Message $_.Exception.Message -Status 400 }
            return
        }

        # The confirmation dialog behind "Verify now": the placement the run
        # would use, computed the way the run computes it. A GET, because it
        # changes nothing.
        '^/api/verify/preview$' {
            $ids = @()
            foreach ($x in ([string](Get-QueryValue -Request $Request -Name 'ids' -Default '') -split ',')) {
                $n = 0; if ([int]::TryParse($x.Trim(), [ref]$n) -and $n -gt 0) { $ids += $n }
            }
            if ($ids.Count -eq 0) { Send-Error -Response $Response -Message 'Name at least one machine.' -Status 400; return }
            try { Send-Json -Response $Response -Data (Get-SbaVerifyPreview -VmId $ids -CorrelationId $Cid) }
            catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Placement' -Cid $Cid }
            return
        }

        '^/api/verify$' {
            # "Verify these machines now", from the inventory page. Same engine,
            # same history, same coverage -- the only difference is who chose
            # the machines.
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $ids = @()
                $raw = Get-BodyProp -Body $body -Name 'vmIds' -Default @()
                foreach ($x in @($raw)) { $n = 0; if ([int]::TryParse([string]$x, [ref]$n) -and $n -gt 0) { $ids += $n } }
                if ($ids.Count -eq 0) {
                    Send-Error -Response $Response -Message 'Name at least one machine to verify.' -Status 400
                    return
                }

                # One run at a time: two runners would drive the same labs.
                $today = Get-SbaTodayRun
                if ($today -and [string]$today['status'] -in @('running','planned')) {
                    Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{
                        error      = 'A run is already in progress. Wait for it to finish, or stop it first.'
                        inProgress = $true
                        run        = $today
                    })
                    return
                }

                # The lab the window showed for each, kept by the run.
                $vmLab = @{}
                foreach ($x in @(Get-BodyProp -Body $body -Name 'labs' -Default @())) {
                    if (-not $x) { continue }
                    $lv = 0; $ll = 0
                    if ([int]::TryParse([string](Get-BodyProp -Body $x -Name 'vmId' -Default ''), [ref]$lv) -and [int]::TryParse([string](Get-BodyProp -Body $x -Name 'labId' -Default ''), [ref]$ll) -and $lv -gt 0 -and $ll -gt 0) { $vmLab[$lv] = $ll }
                }
                $p = Start-SbaRunProcess -VmId $ids -VmLab $vmLab -CorrelationId $Cid
                Reset-SbaRunnerCache
                $script:SbaLastSpawn = [pscustomobject]@{
                    Pid        = $p.Pid
                    StartedUtc = (Get-Date).ToUniversalTime().ToString('o')
                    Quota      = $ids.Count
                    Force      = $true
                    RunLog     = (Split-Path -Leaf $p.RunLog)
                }
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid `
                    -Message 'On-demand verification requested' `
                    -Context @{ machines = $ids.Count; by = [string]$(if ($user) { $user.Username } else { '' }) }
                Send-Json -Response $Response -Data $p
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Schedule' -Cid $Cid }
            return
        }

        # ---- sandboxes: machines booted from backup and left running -------
        '^/api/sandboxes/options$' {
            $ids = @()
            foreach ($x in ([string](Get-QueryValue -Request $Request -Name 'ids' -Default '') -split ',')) {
                $n = 0; if ([int]::TryParse($x.Trim(), [ref]$n) -and $n -gt 0) { $ids += $n }
            }
            if ($ids.Count -eq 0) { Send-Error -Response $Response -Message 'Name at least one machine.' -Status 400; return }
            try { Send-Json -Response $Response -Data (Get-SbaSandboxOptions -VmId $ids) }
            catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Sandbox' -Cid $Cid }
            return
        }
        '^/api/sandboxes$' {
            if ($method -eq 'POST') {
                $ids = @()
                foreach ($x in @(Get-BodyProp -Body $body -Name 'vmIds' -Default @())) { $n = 0; if ([int]::TryParse([string]$x, [ref]$n) -and $n -gt 0) { $ids += $n } }
                $lab = 0; [void][int]::TryParse([string](Get-BodyProp -Body $body -Name 'labId' -Default ''), [ref]$lab)
                if ($ids.Count -eq 0) { Send-Error -Response $Response -Message 'Pick at least one machine.' -Status 400; return }
                if ($lab -le 0) { Send-Error -Response $Response -Message 'Pick a virtual lab.' -Status 400; return }
                # Optional per machine: { "<vmId>": "<access address>" }.
                $acc = @{}
                $raw = Get-BodyProp -Body $body -Name 'accessIps' -Default $null
                if ($raw -and $raw.PSObject) { foreach ($pp in $raw.PSObject.Properties) { $n = 0; if ([int]::TryParse([string]$pp.Name, [ref]$n) -and $n -gt 0 -and [string]$pp.Value) { $acc[$n] = [string]$pp.Value } } }
                try {
                    $sb = New-SbaSandbox -VmId $ids -LabId $lab -AccessIps $acc -By ([string]$(if ($user) { $user.Username } else { '' })) -CorrelationId $Cid
                    Send-Json -Response $Response -Data $sb
                } catch {
                    # Every refusal here is about the request (a lab that is
                    # busy, a machine without a restore point), worded for the
                    # operator: a conflict, not a server fault.
                    Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{ error = $_.Exception.Message })
                }
                return
            }
            # A sandbox whose process is gone (the server restarted) gets a
            # new one here, so it is watched and can be stopped.
            try { Confirm-SbaSandboxProcesses -CorrelationId $Cid } catch {}
            Send-Json -Response $Response -Data (Get-SbaSandboxes)
            return
        }
        # Every sandbox on record, one line each (20/11/2026): History's
        # Sandboxes tab filters and sorts it, the calendar marks its days.
        '^/api/sandboxes/history$' {
            if ($method -ne 'GET') { Send-Error -Response $Response -Message 'GET required' -Status 405; return }
            try { Send-Json -Response $Response -Data @(Get-SbaSandboxHistory) }
            catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Sandbox' -Cid $Cid }
            return
        }
        '^/api/sandboxes/(?<id>\d+)$' {
            $sb = Get-SbaSandbox -SandboxId ([int]$Matches['id'])
            if (-not $sb) { Send-Error -Response $Response -Message 'That sandbox does not exist.' -Status 404; return }
            Send-Json -Response $Response -Data $sb
            return
        }
        '^/api/sandboxes/(?<id>\d+)/stop$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $sid = [int]$Matches['id']
            if (-not [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM sandbox WHERE id = @i;' -Params @{ i = $sid })) {
                Send-Error -Response $Response -Message 'That sandbox does not exist.' -Status 404; return
            }
            try { Send-Json -Response $Response -Data (Request-SbaSandboxStop -SandboxId $sid -By ([string]$(if ($user) { $user.Username } else { '' })) -CorrelationId $Cid) }
            catch { Send-Json -Response $Response -Status 409 -Data ([pscustomobject]@{ error = $_.Exception.Message }) }
            return
        }

        '^/api/run/active$' {
            # What the live run dock polls. Cheap on purpose: two indexed
            # queries and, at most, one Get-Process.
            # A run whose process died stays 'running' until somebody reconciles
            # it, and that used to happen only when the console started: the dock
            # showed it (or "stopping") for as long as the console stayed up. The
            # judgement is the runner's heartbeat, so it is safe against a live
            # run; once a minute is plenty.
            if (-not $script:SbaLastRepair -or ([datetime]::UtcNow - $script:SbaLastRepair).TotalSeconds -ge 60) {
                $script:SbaLastRepair = [datetime]::UtcNow
                try { [void](Repair-SbaStaleRuns -CorrelationId $Cid) } catch {}
            }
            $spawn = $script:SbaLastSpawn
            $alive = $false
            if ($spawn) {
                # The PID alone is not proof: Windows hands a finished
                # process's id to the next one. A runner that ended at 18:40
                # had its id reused by a conhost.exe at 18:45, "is it alive"
                # answered yes, and the dock said Starting until the console
                # was restarted. The process must still BE our runner.
                try {
                    $p = Get-CimInstance Win32_Process -Filter ('ProcessId={0}' -f [int]$spawn.Pid) -ErrorAction Stop
                    $alive = [bool]($p -and $p.Name -eq 'pwsh.exe' -and
                        ([string]$p.CommandLine).IndexOf('Invoke-SbaRun.ps1', [StringComparison]::OrdinalIgnoreCase) -ge 0)
                } catch { $alive = $false }
            }
            if (-not $alive) { $alive = [bool](Get-SbaRunnerProcess) }
            $active = $null
            try { $active = Get-SbaActiveRun -SpawnedUtc $(if ($spawn) { $spawn.StartedUtc } else { $null }) } catch {}

            # The runner writes its console output here. It is the only view of
            # the pre-run phase, where no database row exists yet.
            $tail = ''
            if ($spawn -and $spawn.RunLog) {
                try {
                    $lp = Join-Path (Get-SbaRunlogDir) $spawn.RunLog
                    if (Test-Path -LiteralPath $lp) {
                        $tail = (Get-Content -LiteralPath $lp -Tail 40 -ErrorAction SilentlyContinue) -join "`n"
                    }
                } catch {}
            }

            # What the runner has finished so far, for the dock's step list
            # before the run has a row (18/11/2026). The runner's console says
            # only "Refreshing the inventory first", so the steps are read from
            # the application log: one line per inventory step, then the draw and
            # the placement. Only lines since this run was spawned count.
            # 22/11/2026: every line the runner writes on its way to the run row,
            # in the order the code does it (Invoke-SbaOrchestratorRun), with
            # its context as logged, so the dock can say what really happened:
            # the checks, which way the inventory was brought up to date (and
            # each step of a full refresh, labs first), the draw with its
            # machines, the placement with its labs, or why it did not start.
            $startSteps = @()
            if (-not ($active -and $active.Run)) {
                try {
                    $since = if ($spawn -and $spawn.StartedUtc) { ([datetime]$spawn.StartedUtc).ToUniversalTime() } else { [datetime]::UtcNow.AddMinutes(-15) }
                    $lp2 = Get-SbaLogPath
                    $want = @{ 'Runner started' = 'runner'; 'Run checks passed' = 'checks'; 'Inventory path chosen' = 'path'
                               'Refresh step finished' = 'step'; 'VM inventory refresh finished' = 'inv'
                               'Inventory recent: only the newest restore points were re-read' = 'quick'
                               'On-demand run: only the requested machines were re-read' = 'odrp'
                               'Inventory refresh failed; continuing with the previous inventory' = 'invfail'
                               'Selection drawn' = 'draw'; 'Placement computed' = 'place'
                               'Scheduled run skipped: maintenance window' = 'skip-mw'
                               'A run for today already finished; use -Force to run again' = 'skip-ran'
                               'A run is already in progress; this process will not join it' = 'skip-live' }
                    if (Test-Path -LiteralPath $lp2) {
                        # A full refresh writes a few hundred lines (Veeam's
                        # cmdlet warnings among them): 400 lost its start.
                        $runCid = ''
                        foreach ($ln in @(Get-Content -LiteralPath $lp2 -Tail 2500 -ErrorAction SilentlyContinue)) {
                            if ($ln -notmatch '^(?<ts>\d{4}-\d\d-\d\dT[\d:.]+Z)\s+\[[^\]]*\]\s+\[[^\]]*\]\s+\[(?<cid>[^\]]*)\]\s+(?<msg>[^|]+?)\s*(?:\|\s*(?<ctx>\{.*\}))?\s*$') { continue }
                            $kind = $want[$Matches['msg']]
                            $lcid = [string]$Matches['cid']
                            if (-not $kind) { continue }
                            $at = ([datetime]::Parse($Matches['ts'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal))
                            if ($at -lt $since) { continue }
                            $cx = $null; if ($Matches['ctx']) { try { $cx = $Matches['ctx'] | ConvertFrom-Json } catch {} }
                            # Only this runner's own lines: from its "Runner
                            # started" on, with its correlation id. A runner
                            # started before it, or a background refresh at the
                            # same time, is not this run.
                            if ($kind -eq 'runner') { $startSteps = @(); $runCid = $lcid }
                            elseif (-not $runCid -or $lcid -ne $runCid) { continue }
                            $startSteps += [pscustomobject]@{
                                Kind = $kind; At = $at.ToString('o')
                                Step = $(if ($cx -and $cx.PSObject.Properties['step']) { [string]$cx.step } else { '' })
                                State = $(if ($cx -and $cx.PSObject.Properties['state']) { [string]$cx.state } else { 'done' })
                                Detail = $(if ($cx -and $cx.PSObject.Properties['detail']) { [string]$cx.detail } else { '' })
                                Selected = $(if ($cx -and $cx.PSObject.Properties['selected']) { [int]$cx.selected } else { $null })
                                Pool = $(if ($cx -and $cx.PSObject.Properties['poolBefore']) { [int]$cx.poolBefore } else { $null })
                                Ctx = $cx
                            }
                        }
                    }
                } catch {}
            }

            # Assigned to a variable first, NOT inline as $(if (...) { @(...) }).
            # A subexpression unrolls a one-element array back to the bare item,
            # so a run verifying a single VM serialised `vms` as an object and
            # the dock's x-for silently rendered nothing.
            $vmList = @()
            $runRow = $null
            if ($active) { $vmList = @($active.Vms); $runRow = $active.Run }

            # How long each machine's turn usually takes, for "about N min to
            # go": read once for the run, not on every poll.
            if ($runRow -and $vmList.Count -and [string]$runRow['status'] -eq 'running') {
                try {
                    if (-not $script:SbaRunEst -or $script:SbaRunEst.Run -ne [int]$runRow['id'] -or $script:SbaRunEst.N -ne $vmList.Count) {
                        $script:SbaRunEst = @{ Run = [int]$runRow['id']; N = $vmList.Count; T = (Get-SbaVmTurnTimes -VmId @($vmList | ForEach-Object { [int]$_['vm_id'] })) }
                    }
                    foreach ($v in $vmList) {
                        $own = $script:SbaRunEst.T.ByVm[[int]$v['vm_id']]
                        $v['est_sec'] = $(if ($own) { [int]$own.Seconds } elseif ($null -ne $script:SbaRunEst.T.AverageSec) { [int]$script:SbaRunEst.T.AverageSec } else { $null })
                    }
                } catch {}
            }

            # The timeline of every machine in the lab now, and of the one that
            # finished last, so the dock can stream them. Others are fetched
            # when somebody opens them (/api/runvm/{id}/log).
            $steps = @{}
            try {
                $doneIds = New-Object System.Collections.Generic.List[int]
                foreach ($v in $vmList) {
                    $st = [string]$v['state']; $res = [string]$v['result']
                    $live = ($st -and $st -notin @('Planned','Skipped','Stopped') -and (-not $res -or $res -eq 'NotRunning'))
                    if ($live) { $steps[[string]$v['id']] = @(Get-SbaRunVmTimeline -RunVmId ([int]$v['id'])) }
                    elseif ($res -or $st -eq 'Skipped') { [void]$doneIds.Add([int]$v['id']) }
                }
                if ($doneIds.Count) {
                    $lastDone = ($doneIds | Measure-Object -Maximum).Maximum
                    $steps[[string]$lastDone] = @(Get-SbaRunVmTimeline -RunVmId ([int]$lastDone))
                }
            } catch {}


            Send-Json -Response $Response -Data ([pscustomobject]@{
                spawn        = $spawn
                processAlive = $alive
                run          = $runRow
                vms          = $vmList
                steps        = $steps
                logTail      = $tail
                startSteps   = @($startSteps)
                spawnedUtc   = $(if ($spawn) { $spawn.StartedUtc } else { $null })
            })
            return
        }
        '^/api/runlog$' {
            $name = [string](Get-QueryValue -Request $Request -Name 'name' -Default '')
            # Leaf-only: never let a query parameter walk out of the runlog dir.
            if (-not $name.Trim()) { Send-Error -Response $Response -Message 'Name a run log: ?name=' -Status 400; return }
            $leaf = [IO.Path]::GetFileName($name)
            $p = Join-Path (Get-SbaRunlogDir) $leaf
            if (-not $leaf -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { Send-Error -Response $Response -Message 'Not found' -Status 404; return }
            Send-Text -Response $Response -Text (Get-Content -LiteralPath $p -Raw -ErrorAction SilentlyContinue)
            return
        }
        '^/api/runlogs$' {
            Send-Json -Response $Response -Data @(Get-ChildItem -LiteralPath (Get-SbaRunlogDir) -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 40 |
                ForEach-Object { [pscustomobject]@{ name = $_.Name; bytes = $_.Length; modified = $_.LastWriteTimeUtc } })
            return
        }

        # ---- notifications --------------------------------------------------
        '^/api/smtp$' {
            if ($method -eq 'PUT') {
                $c = Import-SbaConfig
                foreach ($p in @('host','port','useSsl','authRequired','username','from')) {
                    $v = Get-BodyProp -Body $body -Name $p
                    if ($null -ne $v) { $c.smtp.$p = $v }
                }
                foreach ($p in @('to','cc')) {
                    $v = Get-BodyProp -Body $body -Name $p
                    if ($null -ne $v) {
                        $c.smtp.$p = @(($v -split '[;,]') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                    }
                }
                [void](Save-SbaConfig -Config $c)
                Write-SbaLogInfo -Component 'Server' -CorrelationId $Cid -Message 'SMTP settings saved'
            }
            Send-Json -Response $Response -Data (Get-SbaSmtpSettings)
            return
        }
        '^/api/smtp/import-vbr$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try { Send-Json -Response $Response -Data (Import-SbaSmtpFromVbr -CorrelationId $Cid) }
            catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Mail' -Cid $Cid }
            return
        }
        '^/api/smtp/test$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $to = Get-BodyProp -Body $body -Name 'to'
                $toArr = $null
                if ($to) { $toArr = @(($to -split '[;,]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
                [void](Send-SbaTestMail -To $toArr -CorrelationId $Cid)
                Send-Json -Response $Response -Data ([pscustomobject]@{ sent = $true })
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Mail' -Cid $Cid }
            return
        }
        '^/api/digest/(?<id>\d+)$' {
            if (-not (Invoke-SbaDbScalar -Sql 'SELECT 1 FROM run WHERE id = @id;' -Params @{ id = [int]$Matches['id'] })) {
                Send-Error -Response $Response -Message 'Run not found' -Status 404; return
            }
            try {
                Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue
                Send-Text -Response $Response -Text (Get-SbaDigestHtml -RunId ([int]$Matches['id'])) -ContentType 'text/html; charset=utf-8'
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Mail' -Cid $Cid }
            return
        }
        '^/api/digest/(?<id>\d+)/send$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $sent = Send-SbaDigest -RunId ([int]$Matches['id']) -CorrelationId $Cid -IgnoreRules
                Send-Json -Response $Response -Data ([pscustomobject]@{ sent = $sent })
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Mail' -Cid $Cid }
            return
        }

        # ---- maintenance ----------------------------------------------------
        '^/api/maintenance/info$' {
            Send-Json -Response $Response -Data (Get-SbaMaintenanceInfo -ServerStartedAt $serverStart)
            return
        }
        # /api/maintenance/log/tail and /api/maintenance/errors used to sit
        # here. Both existed only to feed the console: the log tail backed the
        # log viewer, which was removed because a log stream is not something
        # an operator of this tool can act on, and the error digest already had
        # no caller at all. Get-SbaLogTail and Get-SbaErrorDigest stay -- the
        # diagnostic bundle is built from both, and that is where log reading
        # belongs.
        '^/api/maintenance/export$' {
            # The bundle carries the user list, every log and the whole
            # database: administrators only, and only on purpose (the console
            # posts). A plain GET from a readonly session used to download it.
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            if ($user.Role -ne 'admin') { Send-Error -Response $Response -Message 'Administrator access is required.' -Status 403; return }
            try {
                $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
                $tmp   = Join-Path $env:TEMP ('sba-diag-{0}-{1}.zip' -f $stamp, $Cid)
                $null = New-SbaDiagnosticBundle -OutputPath $tmp -CorrelationId $Cid `
                        -IncludeDatabase ([bool](Get-BodyProp -Body $body -Name 'includeDatabase' -Default $true)) `
                        -IncludeRunLogs  ([bool](Get-BodyProp -Body $body -Name 'includeRunLogs'  -Default $true)) `
                        -RunHealthChecks ([bool](Get-BodyProp -Body $body -Name 'runHealthChecks' -Default $true))
                $Response.Headers.Add('X-Sba-Bundle-Version', '1')
                Send-StreamFile -Response $Response -Path $tmp -ContentType 'application/zip' -Filename ('sba-diag-{0}.zip' -f $stamp)
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Maint' -Cid $Cid }
            # The bundle holds the database: it goes whether or not the download
            # finished (a browser closed half-way used to leave it in %TEMP%).
            finally { if ($tmp) { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch {} } }
            return
        }
        '^/api/maintenance/backup$' {
            # A copy of the database now, beside the daily ones.
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            try {
                $b = Backup-SbaDatabase -By ([string]$(if ($user) { $user.Username } else { '' })) -CorrelationId $Cid
                Send-Json -Response $Response -Data $b
            } catch { Send-ErrorAndLog -Response $Response -ErrorRecord $_ -Component 'Maint' -Cid $Cid }
            return
        }
        '^/api/maintenance/cleanup$' {
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $dry = [bool](Get-BodyProp -Body $body -Name 'dryRun' -Default $true)
            Send-Json -Response $Response -Data (Invoke-SbaCleanup -DryRun:$dry -CorrelationId $Cid)
            return
        }
        '^/api/maintenance/log$' {
            # Browser-side error forwarding. Internet-disconnected customers
            # cannot share a console, so this is the only way a UI crash ever
            # reaches the diagnostic bundle.
            if ($method -ne 'POST') { Send-Error -Response $Response -Message 'POST required' -Status 405; return }
            $lvl = [string](Get-BodyProp -Body $body -Name 'level' -Default 'ERROR')
            if ($lvl -notin @('INFO','WARN','ERROR')) { $lvl = 'ERROR' }
            $msg = [string](Get-BodyProp -Body $body -Name 'message' -Default '')
            if ($msg.Length -gt 4096) { $msg = $msg.Substring(0, 4096) + '...[truncated]' }
            $ctx = @{}
            $bc = Get-BodyProp -Body $body -Name 'context'
            if ($bc) {
                foreach ($p in $bc.PSObject.Properties) {
                    $v = [string]$p.Value
                    if ($v.Length -gt 2048) { $v = $v.Substring(0, 2048) + '...[truncated]' }
                    $ctx[$p.Name] = $v
                }
            }
            Write-SbaLog -Level $lvl -Component 'WebUI' -CorrelationId $Cid -Message $msg -Context $ctx
            $Response.StatusCode = 204
            return
        }

        default {
            Send-Error -Response $Response -Message ('No such endpoint: ' + $Path) -Status 404
            return
        }
    }
}

# ---------------------------------------------------------------------------
# Static files
# ---------------------------------------------------------------------------

function Invoke-SbaStatic {
    param($Request, $Response, [string]$Path)
    $rel = if ($Path -eq '/' -or -not $Path) { 'index.html' } else { $Path.TrimStart('/') }

    # Resolve then confirm containment: the only defence against ..%2f style
    # traversal out of webui\.
    #
    # The prefix carries a trailing separator, and that is the whole point of
    # building it here rather than comparing against $webRoot directly.
    # GetFullPath('...\webui') has no trailing slash, so a plain StartsWith
    # also accepts '...\webui-backup\secrets.txt' -- a sibling directory whose
    # NAME merely begins with the served one. Nothing like that exists beside
    # webui today; the check must not depend on that staying true.
    $rootPrefix = [System.IO.Path]::GetFullPath($webRoot).TrimEnd(
                      [System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $full = [System.IO.Path]::GetFullPath((Join-Path $webRoot $rel))
    if (-not $full.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        Send-Error -Response $Response -Message 'Forbidden' -Status 403
        return
    }
    if (-not (Test-Path $full -PathType Leaf)) {
        Send-Error -Response $Response -Message 'Not found' -Status 404
        return
    }

    # Conditional GET. Without a validator the browser is entitled to guess a
    # freshness lifetime, and after an upgrade it can serve the OLD app.js from
    # cache against the new API -- a console that looks broken for a reason
    # nothing in the logs explains. no-cache does not mean "do not store": it
    # means "store it, but ask me every time", which is exactly right for three
    # files totalling a quarter of a megabyte on a listener that answers one
    # request at a time. An unchanged file then costs a 304 instead of a
    # re-download.
    $fi = Get-Item -LiteralPath $full
    # HTTP dates have one-second resolution, so the stored timestamp is
    # truncated to match. Comparing an untruncated file time against a
    # second-precision header makes every file look newer than itself and no
    # 304 is ever returned.
    $lastWrite = $fi.LastWriteTimeUtc.AddTicks(-($fi.LastWriteTimeUtc.Ticks % [timespan]::TicksPerSecond))
    $ims = $null
    try { $ims = [string]$Request.Headers['If-Modified-Since'] } catch {}
    if ($ims) {
        $since = [datetime]::MinValue
        if ([datetime]::TryParseExact($ims, 'R', [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$since) -and
            $lastWrite -le $since) {
            $Response.StatusCode = 304
            $Response.Headers.Add('Cache-Control', 'no-cache')
            $Response.Headers.Add('Last-Modified', $lastWrite.ToString('R', [System.Globalization.CultureInfo]::InvariantCulture))
            $Response.ContentLength64 = 0
            return
        }
    }

    $ext = [System.IO.Path]::GetExtension($full).ToLowerInvariant()
    $ct  = if ($mime.ContainsKey($ext)) { $mime[$ext] } else { 'application/octet-stream' }
    $Response.Headers.Add('Cache-Control', 'no-cache')
    $Response.Headers.Add('Last-Modified', $lastWrite.ToString('R', [System.Globalization.CultureInfo]::InvariantCulture))
    Send-StreamFile -Response $Response -Path $full -ContentType $ct
}

# ---------------------------------------------------------------------------
# Listener
# ---------------------------------------------------------------------------

$prefix   = 'http://{0}:{1}/' -f $Bind, $Port

function Get-SbaRunningDashboardVersion {
    <#
    .SYNOPSIS
        The version of a SureBackupAutomation dashboard already answering on
        this prefix, or '' if there is none.
    .DESCRIPTION
        Deliberately narrow. Something that is NOT us may hold the port, and in
        that case we must neither open a browser window at it nor pretend the
        conflict is benign -- so the probe only counts as a hit when the reply
        is shaped like ours.
    #>
    param([string]$Url)
    try {
        $r = Invoke-RestMethod -Uri ('{0}api/auth/state' -f $Url) -TimeoutSec 4 -ErrorAction Stop
        if ($null -ne $r -and $r.PSObject.Properties['version'] -and $r.version) {
            return [string]$r.version
        }
    } catch { }
    return ''
}

function Test-SbaConsoleVisible {
    # A launcher start is hidden by design (-WindowStyle Hidden in
    # Launch-Dashboard.cmd), so anything written to the console there is
    # written to nobody.
    try {
        if (-not ('SbaConsole' -as [type])) {
            Add-Type -Namespace '' -Name 'SbaConsole' -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow();
[DllImport("user32.dll")]   public static extern bool IsWindowVisible(System.IntPtr h);
'@ -ErrorAction Stop
        }
        $h = [SbaConsole]::GetConsoleWindow()
        if ($h -eq [IntPtr]::Zero) { return $false }
        return [SbaConsole]::IsWindowVisible($h)
    } catch {
        # If we cannot tell, assume it is visible: a redundant message box is a
        # far smaller failure than a silent one.
        return $true
    }
}

function Show-SbaStartupFailure {
    # Last resort for a hidden start. Timed out rather than modal forever, so a
    # scripted launch cannot be left waiting on a dialog nobody will answer.
    param([string]$Text)
    if (Test-SbaConsoleVisible) { return }
    try {
        $sh = New-Object -ComObject WScript.Shell
        [void]$sh.Popup($Text, 120, 'SureBackupAutomation', 0x10)   # 0x10 = error icon
    } catch { }
}

# ---------------------------------------------------------------------------
# Already running?
# ---------------------------------------------------------------------------
# Every click on the desktop shortcut starts another copy of this script, and
# the second one cannot have the port -- HttpListener fails with "conflicts
# with an existing registration on the machine". The handler below explains
# that properly, to a console the launcher started with -WindowStyle Hidden,
# so no operator has ever read one. Measured 2026-09-15 on VBR-01: three
# clicks, three errors in the log, a black window that flashed and closed, and
# a dashboard that had been running correctly the whole time.
#
# So ask before binding. If our own dashboard is already there, the click meant
# "show me the dashboard", and that is now what it does. -NoBrowser still wins,
# because that is the switch automation uses; server.autoOpen is not consulted,
# since starting the launcher IS the request to open it.
$running = Get-SbaRunningDashboardVersion -Url $prefix
if ($running) {
    Write-SbaLogInfo -Component 'Server' -Message 'Dashboard already running; opened it instead of starting a second copy' `
        -Context @{ prefix = $prefix; version = $running }
    Write-Host ''
    Write-Host ('  SureBackupAutomation {0} is already running.' -f $running) -ForegroundColor Green
    Write-Host ('  {0}' -f $prefix)
    Write-Host ''
    if (-not $NoBrowser) { try { Start-Process $prefix | Out-Null } catch {} }
    exit 0
}

# ---------------------------------------------------------------------------
# Elevated?
# ---------------------------------------------------------------------------
# data\.secrets is locked to Administrators and SYSTEM (Protect-SbaSecretStore),
# and under UAC an administrator's normal token holds Administrators as
# deny-only. So a console started from the Start Menu or desktop shortcut
# could neither read nor write the credential store: the first password saved
# on a fresh install created the file, the lockdown followed, and the second
# one failed with "Access to the path ...\data\.secrets is denied". Seen at a
# customer 01/10/2026; never on VBR-01, whose built-in Administrator is not
# filtered by UAC.
#
# Checked AFTER the already-running test on purpose: a click while the
# dashboard is up only opens the browser and needs no prompt.
$elevationText = ('SureBackupAutomation has to run as administrator: the VBR and vCenter passwords ' +
                  'are stored in a file only administrators can open. Start it again and approve ' +
                  'the Windows prompt, or right-click the shortcut and choose Run as administrator.')
if (-not $isElevated -and $Relaunched) {
    # Windows started the copy but did not elevate it -- a restricted token
    # such as runas /trustlevel does exactly this. Restarting again would
    # loop forever (seen 01/10/2026: three copies in fifteen seconds).
    Write-SbaLogWarn -Component 'Server' -Message 'Restarted as administrator but still not elevated; stopping'
    Write-Host ''
    Write-Host $elevationText -ForegroundColor Red
    Show-SbaStartupFailure -Text $elevationText
    exit 1
}
if (-not $isElevated) {
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $MyInvocation.MyCommand.Path), '-Relaunched')
    if ($PSBoundParameters.ContainsKey('Port')) { $relaunch += @('-Port', [string]$Port) }
    if ($PSBoundParameters.ContainsKey('Bind')) { $relaunch += @('-Bind', ('"{0}"' -f $Bind)) }
    if ($AllowRemote) { $relaunch += '-AllowRemote' }
    if ($NoBrowser)   { $relaunch += '-NoBrowser' }
    if ($env:SBA_DATA_DIR) { $relaunch += @('-DataDir', ('"{0}"' -f $env:SBA_DATA_DIR)) }
    $style = $(if (Test-SbaConsoleVisible) { 'Normal' } else { 'Hidden' })
    Write-SbaLogInfo -Component 'Server' -Message 'Not elevated; restarting as administrator'
    try {
        Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $relaunch -Verb RunAs `
            -WindowStyle $style -ErrorAction Stop | Out-Null
        exit 0
    } catch {
        Write-SbaLogWarn -Component 'Server' -Message 'Elevation was declined or failed' `
            -Context @{ error = $_.Exception.Message }
        Write-Host ''
        Write-Host $elevationText -ForegroundColor Red
        Show-SbaStartupFailure -Text $elevationText
        exit 1
    }
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)

try {
    $listener.Start()
} catch {
    Write-SbaLogError -Component 'Server' -Message 'Listener could not start' -ErrorRecord $_
    # Reaching here now means the port is held by something that is NOT this
    # tool, or the URL is not reserved -- both need a human, and both used to
    # be invisible.
    $lines = @(
        ('Could not bind {0}' -f $prefix)
        ''
        $_.Exception.Message
        ''
        'Another program may be using the port. Change it in data\config.json (server.port),'
        'or if this is an access error, reserve the URL once as an administrator:'
        ('  netsh http add urlacl url={0} user="BUILTIN\Users"' -f $prefix)
    )
    Write-Host ''
    Write-Host $lines[0] -ForegroundColor Red
    Write-Host ('  {0}' -f $_.Exception.Message)
    Write-Host ''
    Write-Host 'If this is an access error, reserve the URL once as an administrator:' -ForegroundColor Yellow
    Write-Host ('  netsh http add urlacl url={0} user="BUILTIN\Users"' -f $prefix)
    Show-SbaStartupFailure -Text ($lines -join [Environment]::NewLine)
    exit 1
}

Set-SbaProbeDeferred -Key 'veeam.mountServers', 'veeam.jobConflicts'
Start-SbaVeeamProbe

Write-SbaLogInfo -Component 'Server' -Message 'Listener started' -Context @{
    prefix = $prefix; pid = $PID; version = (Get-SbaVersion)
}

Write-Host ''
Write-Host ('  SureBackupAutomation {0}' -f (Get-SbaVersion)) -ForegroundColor Green
Write-Host ('  {0}' -f $prefix)
Write-Host ('  data {0}' -f (Get-SbaDataDir))
Write-Host ''
Write-Host '  Ctrl+C to stop.'
Write-Host ''

if (-not $NoBrowser -and [bool](Get-SbaOrElse $cfg.server.autoOpen $true)) {
    try { Start-Process $prefix | Out-Null } catch {}
}

try {
    while ($listener.IsListening) {
        # Not a bare GetContext(): that blocks until a request arrives, and
        # the hourly refresh has to fire on a console nobody is looking at.
        $ar = $listener.BeginGetContext($null, $null)
        while (-not $ar.AsyncWaitHandle.WaitOne(15000)) { Receive-SbaVeeamProbe; Invoke-SbaAutoRefreshTick }
        $ctx = $listener.EndGetContext($ar)
        Receive-SbaVeeamProbe
        $cid = New-SbaCorrelationId
        $sw  = [Diagnostics.Stopwatch]::StartNew()
        $req = $ctx.Request
        $res = $ctx.Response
        $path = $req.Url.AbsolutePath

        try {
            if ($path.StartsWith('/api/', [StringComparison]::OrdinalIgnoreCase)) {
                Invoke-SbaApi -Request $req -Response $res -Path $path -Cid $cid
            } else {
                Invoke-SbaStatic -Request $req -Response $res -Path $path
            }
        } catch {
            try { Send-ErrorAndLog -Response $res -ErrorRecord $_ -Cid $cid } catch {}
        } finally {
            $sw.Stop()
            try { $res.OutputStream.Close() } catch {}
            try { $res.Close() } catch {}
            if ($script:SbaAuditPending) {
                $ap = $script:SbaAuditPending; $script:SbaAuditPending = $null
                $st = [int]$res.StatusCode
                $act = [string]$ap.Desc.Action
                if ($st -ge 400 -and $act -notmatch 'failed|refused') { $act += ' (refused)' }
                Write-SbaAudit -Username $ap.User -Action $act -Target ([string]$ap.Desc.Target) -Method $ap.Method `
                    -Path $ap.Path -Status $st -Detail $ap.Body -Remote $ap.Remote
            }
            Invoke-SbaAutoRefreshTick
            if ($path.StartsWith('/api/', [StringComparison]::OrdinalIgnoreCase)) {
                Write-SbaLogDebug -Component 'Server' -CorrelationId $cid `
                    -Message ('{0} {1}' -f $req.HttpMethod, $path) `
                    -Context @{ status = $res.StatusCode; durationMs = $sw.ElapsedMilliseconds }
            }
        }
    }
} finally {
    try { $listener.Stop(); $listener.Close() } catch {}
    Write-SbaLogInfo -Component 'Server' -Message 'Listener stopped' -Context @{ pid = $PID }
}
