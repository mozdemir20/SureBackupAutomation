#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Maintenance -------------------------------------------------------
#
# Health, retention, and the diagnostic support bundle.
#
# The bundle is the thing that makes a customer-site failure solvable without a
# remote session: one zip that can be handed to a person or to an AI and read
# cold. It is ported from the sibling stallwatch project and then extended,
# because stallwatch's bundle has no analysis layer at all -- no README inside
# the zip, no summary, no error extract, no database, no size control. Those
# were exactly the gaps that made its bundles need a follow-up conversation.
#
# What is added here:
#   README.md      what the tool is, what each file is, the log-line grammar
#   ANALYSIS.md    generated triage: environment, config anomalies, recent
#                  runs, and ERROR/WARN grouped and de-duplicated by shape
#   health.json    live connectivity probes taken at bundle time
#   logs/*.jsonl   the logs re-emitted as JSON Lines for machine parsing
#   db/*.json      the rotation state, because in this tool the database IS
#                  the state and a bundle without it cannot explain a run
#   size control   per-file caps with head+tail elision, ERRORs always kept
#
# Never included: data\.secrets, any credential, any bearer token.

$script:SbaSensitiveKeyRegex = '(?i)(password|secret|token|apikey|api_key|auth|credential)'

function Get-SbaMaintenanceInfo {
    <#
    .SYNOPSIS
        Version, uptime, disk and log statistics for the System settings page.
    #>
    [CmdletBinding()]
    param([datetime]$ServerStartedAt)

    $dataDir = Get-SbaDataDir
    $logDir  = Get-SbaLogDir

    $logFiles = @()
    try { $logFiles = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue) } catch {}

    $disk = $null
    try {
        $root = [System.IO.Path]::GetPathRoot((Resolve-Path $dataDir).Path)
        $di = New-Object System.IO.DriveInfo($root)
        $disk = [pscustomobject]@{
            Drive      = $di.Name
            FreeBytes  = $di.AvailableFreeSpace
            TotalBytes = $di.TotalSize
            FreePct    = [Math]::Round(($di.AvailableFreeSpace / [double]$di.TotalSize) * 100, 1)
        }
    } catch {}

    $dbBytes = 0
    try { $dbBytes = (Get-Item -LiteralPath (Get-SbaDbPath) -ErrorAction Stop).Length } catch {}

    # The newest nightly copy of the database (Backup-SbaDatabase).
    $backup = $null
    try {
        $bdir = Get-SbaBackupDir
        $bf = @(Get-SbaBackupFiles -Dir $bdir)
        $bat = [string](Get-SbaSetting -Key 'backup.time'); if ($bat -notmatch '^([01]?\d|2[0-3]):([0-5]\d)$') { $bat = '02:00' }
        $bkeep = 7; try { $bkeep = [Math]::Max(1, [int](Get-SbaSetting -Key 'backup.keep')) } catch {}
        $backup = [pscustomobject]@{ Dir = $bdir; Count = $bf.Count; Keep = $bkeep; Time = $bat
            LastUtc = $(if ($bf.Count) { $bf[0].LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $null })
            LastBytes = $(if ($bf.Count) { $bf[0].Length } else { 0 }) }
    } catch {}

    return [pscustomobject]@{
        Version       = Get-SbaVersion
        InstallDir    = Get-SbaInstallDir
        DataDir       = $dataDir
        Pid           = $PID
        StartedAt     = $ServerStartedAt
        UptimeSec     = $(if ($ServerStartedAt) { [int]((Get-Date) - $ServerStartedAt).TotalSeconds } else { $null })
        PsVersion     = $PSVersionTable.PSVersion.ToString()
        PsEdition     = $PSVersionTable.PSEdition
        Hostname      = $env:COMPUTERNAME
        Timezone      = (Get-TimeZone).Id
        LogDir        = $logDir
        LogFileCount  = $logFiles.Count
        LogTotalBytes = $(if ($logFiles.Count) { ($logFiles | Measure-Object -Property Length -Sum).Sum } else { 0 })
        DbPath        = Get-SbaDbPath
        DbBytes       = $dbBytes
        SchemaVersion = Get-SbaDbSchemaVersion
        Disk          = $disk
        Backup        = $backup
    }
}

# Reads that reach out to VBR, vCenter or an SMTP server, kept for a few
# minutes. The console loads the health check and the alert list on every
# sign-in and every F5, only to paint two sidebar badges, and the listener
# answers one request at a time -- so a live Get-VBRSureBackupJob walk and a
# round of network probes sat in front of whatever the operator had actually
# asked for. Customer report 2026-09-28: a 500-machine estate where the
# machine list took minutes to appear.
#
# Failures are never cached (the exception propagates past the store), and
# the server clears everything on any change made through the console, so an
# operator never looks at a stale answer to their own action. What is left is
# drift from changes made in the Veeam console itself, for at most the TTL.
$script:SbaProbeCache = @{}

function Get-SbaCachedProbe {
    <#
    .SYNOPSIS
        Returns a cached value for Key, or runs Read and caches its result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][int]$Seconds,
        [Parameter(Mandatory)][scriptblock]$Read,
        [switch]$Fresh
    )
    $hit = $script:SbaProbeCache[$Key]
    if (-not $Fresh -and $hit -and ((Get-Date) - $hit.At).TotalSeconds -lt $Seconds) {
        return $hit.Value
    }
    # A key the console fills from a background runspace is never read
    # inline: the first read loads the Veeam module, about 13 s during which a
    # one-request-at-a-time listener answers nothing. Until the background
    # answer lands the caller gets $null and says nothing about it.
    if ($script:SbaProbeDeferred.Contains($Key)) {
        if ($hit) { return $hit.Value }      # stale but real beats blocking
        return $null
    }
    $value = & $Read
    $script:SbaProbeCache[$Key] = @{ At = Get-Date; Value = $value }
    return $value
}

$script:SbaProbeDeferred = [System.Collections.Generic.HashSet[string]]::new()

function Set-SbaProbeDeferred {
    <#
    .SYNOPSIS
        Marks cache keys as filled from elsewhere (see Get-SbaCachedProbe).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Key)
    foreach ($k in $Key) { [void]$script:SbaProbeDeferred.Add($k) }
}

function Set-SbaCachedProbe {
    <#
    .SYNOPSIS
        Stores a value computed elsewhere, as if Read had just returned it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Key, $Value)
    $script:SbaProbeCache[$Key] = @{ At = Get-Date; Value = $Value }
}

function Clear-SbaProbeCache {
    <#
    .SYNOPSIS
        Forgets every cached probe. Called by the server on any change.
    .DESCRIPTION
        Deferred keys keep their last answer: the server asks for a new one
        in the background at the same moment, and the old one is better than
        none meanwhile.
    #>
    [CmdletBinding()]
    param()
    $keep = @{}
    foreach ($k in $script:SbaProbeDeferred) { if ($script:SbaProbeCache.ContainsKey($k)) { $keep[$k] = $script:SbaProbeCache[$k] } }
    $script:SbaProbeCache = $keep
}

function Get-SbaHealthCheck {
    <#
    .SYNOPSIS
        Live probes of everything the tool depends on. Never throws.
    .DESCRIPTION
        Taken at bundle time and shown on the dashboard. This is the single
        most useful thing in a support bundle: it answers "was the tool even
        able to reach VBR / vCenter / SMTP at that moment", which otherwise
        takes a round trip to establish.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)

    $checks = New-Object System.Collections.Generic.List[object]
    # Three outcomes, not two. A licence that closes the REST API is the case
    # that forced this: it is neither "fine" -- the operator should know why
    # Discover and Import from VBR do nothing -- nor a failure, because the
    # tool works perfectly through the PowerShell module. Reported as a pass
    # it hid the cause of a customer's whole afternoon; reported as a failure
    # it would sit red for ever on a server that is doing its job.
    #
    # Ok stays a boolean and stays false only for real failures, because the
    # sidebar badge, the bundle's Healthy flag and the setup checklist all
    # read it.
    $add = {
        param($name, $ok, $detail, $hint, $severity)
        $sev = if ($severity) { $severity } elseif ($ok) { 'ok' } else { 'fail' }
        [void]$checks.Add([pscustomobject]@{
            Name = $name; Ok = [bool]$ok; Detail = $detail; Hint = $hint; Severity = $sev
        })
    }

    # PowerShell edition
    $ps7 = ($PSVersionTable.PSVersion.Major -ge 6)
    & $add 'PowerShell 7' $ps7 ('{0} ({1})' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition) `
        $(if ($ps7) { $null } else { 'Both the Veeam module and the VBR REST TLS handshake require PowerShell 7.' })

    # Veeam module
    #
    # The hint used to be $init.Error, which is the raw loader sentence ("no
    # valid module file was found in any module directory"). That says what
    # happened and nothing about what to do, and this is the single most common
    # way a deployment goes wrong: the tool installed on a jump host rather than
    # on the backup server or a machine carrying the VBR console. Measured on a
    # customer bundle 2026-09-14 -- a jump host, PowerShell 7 fine, both REST
    # checks green against a remote VBR, and this one failing with no guidance.
    #
    # The REST checks passing is exactly what makes it confusing, so the hint
    # names that contradiction before anything else.
    $veeamHint = 'Veeam.Backup.PowerShell ships with the VBR console and is a LOCAL module: it cannot be reached ' +
                 'over the network, which is why the REST checks here can pass while this one fails. Install the ' +
                 'VBR console on this machine, matching the backup server build, or run SureBackupAutomation on ' +
                 'the backup server itself. Nothing can be verified without it -- the VBR REST API has no ' +
                 'representation of a virtual lab, an application group or a SureBackup job.'
    try {
        $init = Initialize-SbaVeeamModule
        $h = $null
        $old = $null
        try { $old = [version]$init.ModuleVersion } catch {}
        if (-not $init.Available -and $old -and $old.Major -lt 13) {
            # Installed and found, just too old: the console advice would be wrong.
            $h = $init.Error
        } elseif (-not $init.Available) {
            $h = $veeamHint
            if ($init.Error) { $h = '{0} Loader said: {1}' -f $h, $init.Error }
        }
        & $add 'Veeam PowerShell module' $init.Available ('version {0}' -f (Get-SbaOrElse $init.ModuleVersion 'unknown')) $h
    } catch { & $add 'Veeam PowerShell module' $false $_.Exception.Message $veeamHint; $init = $null }

    # Veeam cmdlets answering. A module that loads says nothing about the
    # connection: customer bundle 04/12/2026 had this row green for a week
    # while every cmdlet in the console's process failed in 1-2 ms. One real
    # call, through Invoke-SbaVeeamCall, which also makes a broken connection
    # again; the row says when that had to happen.
    if ($init -and $init.Available) {
        $answered = $false; $why = $null
        try {
            $labs = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRVirtualLab' -CorrelationId $CorrelationId -Action { @(Get-VBRVirtualLab) }
            $answered = $true
        } catch { $why = $_.Exception.Message }
        $rc = Get-SbaVeeamReconnectState
        if ($answered -and $rc -and $rc.Ok -and ((Get-Date).ToUniversalTime() - $rc.AtUtc).TotalHours -lt 24) {
            & $add 'Veeam cmdlets' $true ('answering; the connection broke and was made again at {0}' -f $rc.AtUtc.ToLocalTime().ToString('dd/MM/yyyy HH:mm')) `
                'Nothing to do. If this keeps happening, look at the Veeam Backup Service around that time.' 'warn'
        } elseif ($answered) {
            & $add 'Veeam cmdlets' $true ('answering, {0} virtual lab(s)' -f @($labs).Count)
        } else {
            & $add 'Veeam cmdlets' $false $why `
                ('The Veeam cmdlets do not answer in this process, and connecting again did not help. Stop ' +
                 'SureBackupAutomation and start it again; if that does not help either, check that the Veeam Backup Service is running.')
        }
    }

    # VBR REST
    #
    # Two rows, because /api/v1/serverInfo answering proves less than it looks
    # like it does. serverInfo is open on every VBR edition, so a server whose
    # licence closes the REST API answers it happily and then returns HTTP 400
    # "License restrictions apply." to every request that carries data.
    #
    # Measured on a customer bundle 2026-09-16: this check was green, the
    # credentials were right, the port was right, and the inventory was empty.
    # One row saying "ok" is what sent that diagnosis after the port, the
    # certificate and the password in turn. So reachability and data access are
    # now asked separately, and the second one names the licence.
    $restReachable = $false
    try {
        $t = Test-SbaVbrRest -CorrelationId $CorrelationId
        $restReachable = [bool]$t.Reachable
        & $add 'VBR REST API' $t.Reachable $(if ($t.Reachable) { ('{0} build {1}' -f $t.Name, $t.BuildVersion) } else { $t.Error }) `
            $(if ($t.Reachable) { $null } else {
                # No host to check any more -- it is always localhost -- so the
                # three things left are the port, the credentials, and whether
                # the REST service is running at all.
                'Check that VeeamBackupRESTSvc is running on this machine, that the REST port on the ' +
                'Connections page matches the one it listens on, and that the stored VBR credentials ' +
                'are still valid.' })
    } catch { & $add 'VBR REST API' $false $_.Exception.Message $null }

    if ($restReachable) {
        try {
            $cap = Get-SbaVbrRestCapability -Refresh -CorrelationId $CorrelationId
            if ($cap.DataAccess) {
                & $add 'VBR REST data access' $true 'available' $null 'ok'
            } elseif ($cap.Restricted) {
                # Ok = $true on purpose: nothing is broken and nothing needs
                # doing. The warning severity is what carries the news.
                & $add 'VBR REST data access' $true 'closed by license - using the Veeam PowerShell module instead' `
                    (Get-SbaVbrLicenseHint) 'warn'
            } else {
                & $add 'VBR REST data access' $false ([string]$cap.Detail) `
                    ('REST answered serverInfo but not a data request. The Veeam PowerShell module is used ' +
                     'instead, so verification still runs; the reason is worth reading in the api log.') 'warn'
            }
        } catch { & $add 'VBR REST data access' $false $_.Exception.Message $null 'warn' }
    }

    # vCenter REST -- one row per configured vCenter, never a single verdict.
    # A collapsed "vCenter: ok" hides the case this release exists to expose:
    # one site answering while another is unconfigured or unreachable, and its
    # machines quietly absent from every run.
    try {
        $vs = @(Test-SbaVcRestAll -CorrelationId $CorrelationId)
        if ($vs.Count -eq 0) {
            & $add 'vCenter REST API' $false 'no vCenter is configured' `
                'vCenter is mandatory: it is the only source of vCPU and memory for placement. Add one in Settings > Connections.'
        }
        foreach ($v in $vs) {
            $label = if ($vs.Count -eq 1) { 'vCenter REST API' } else { ('vCenter {0}' -f $v.Host) }
            & $add $label $v.Reachable `
                $(if ($v.Reachable) { ('{0}, {1} VMs' -f $v.Host, $v.VmCount) } else { $v.Error }) `
                $(if ($v.Reachable) { $null } else {
                    'Machines backed up from this vCenter cannot be verified while it is unreachable, and they are NOT reported as deleted.'
                })
        }
    } catch { & $add 'vCenter REST API' $false $_.Exception.Message $null }

    # Virtual labs
    try {
        # Only labs VBR still has, like the Virtual Labs page.
        $labs = @(Get-SbaLabs | Where-Object { $_.IsPresent })
        $elig = @($labs | Where-Object { $_.IsEligible })
        & $add 'Virtual labs' ($elig.Count -gt 0) ('{0} discovered, {1} eligible' -f $labs.Count, $elig.Count) `
            $(if ($elig.Count -gt 0) { $null } else { (($labs | ForEach-Object { '{0}: {1}' -f $_.Name, ($_.IneligibleReasons -join '; ') }) -join ' | ') })
    } catch { & $add 'Virtual labs' $false $_.Exception.Message $null }

    # SMTP
    try {
        $s = Get-SbaSmtpSettings
        if (-not $s.Host) {
            & $add 'SMTP' $false 'not configured' 'Use Import from VBR in Settings > Notifications.'
        } else {
            $tcp = New-Object System.Net.Sockets.TcpClient
            $ok = $false
            try {
                $iar = $tcp.BeginConnect($s.Host, $s.Port, $null, $null)
                $ok = $iar.AsyncWaitHandle.WaitOne(4000)
                if ($ok) { $tcp.EndConnect($iar) }
            } catch { $ok = $false } finally { try { $tcp.Close() } catch {} }
            & $add 'SMTP' $ok ('{0}:{1}' -f $s.Host, $s.Port) $(if ($ok) { $null } else { 'The port did not accept a TCP connection.' })
        }
    } catch { & $add 'SMTP' $false $_.Exception.Message $null }

    # Credential store permissions
    #
    # The one row that answers "who on this box can read the VBR password".
    # DPAPI here is LocalMachine scope out of necessity -- the nightly task
    # runs as SYSTEM and could never decrypt a CurrentUser blob -- so the file
    # ACL is the entire boundary, and until now its hardening was best-effort,
    # silent, and undone by every upgrade (icacls /T over data\ re-grants
    # BUILTIN\Users on the file). A warning, not a failure: the tool works
    # perfectly with a loose ACL, which is exactly why nobody would notice.
    try {
        $sp = Test-SbaSecretStoreProtection
        if ($sp.Applicable) {
            & $add 'Credential store permissions' $sp.Ok ([string]$sp.Detail) `
                $(if ($sp.Ok) { $null } else {
                    'data\.secrets holds the VBR and vCenter passwords, encrypted to this MACHINE rather ' +
                    'than to one account, so anyone who can read the file can decrypt them. Saving any ' +
                    'credential on Settings > Connections re-applies the correct permissions, or run ' +
                    'Protect-SbaSecretStore. If it keeps coming back, something is re-granting rights on ' +
                    'the data directory.' }) `
                $(if ($sp.Ok) { 'ok' } else { 'warn' })
        }
    } catch { & $add 'Credential store permissions' $false $_.Exception.Message $null 'warn' }

    # Scheduled task
    #
    # A PAUSED task is its own outcome. It is registered, so the old check
    # passed it as ok and printed 'Disabled, next run ' -- a row that reads as
    # healthy while nothing whatsoever is being verified on a schedule, which
    # is the failure mode that only shows up as a month of missing coverage.
    # A warning rather than a failure, because somebody chose it deliberately
    # and the tool is behaving exactly as asked.
    try {
        $task = Get-SbaScheduledTask
        if (-not $task) {
            & $add 'Scheduled task' $false 'not registered' `
                'Without the task the scheduled run never fires. Create it in Settings > Schedule & rotation.'
        } elseif (-not $task.Enabled) {
            # Parentheses around the WHOLE concatenation: -f binds tighter than
            # +, so without them only the last fragment is formatted and every
            # placeholder in the earlier ones reaches the operator as literal
            # {0}. The same trap is called out in Sba.Veeam.psm1 and in
            # Start-SbaServer.ps1, and it caught this line too.
            & $add 'Scheduled task' $true 'paused - no run will fire until it is resumed' `
                (('The task is registered as {0} for {1} and is switched off, so the sweep is not running. ' +
                  'Resume it in Settings > Schedule & rotation when the machines are needed again.') -f `
                 $task.Name, (Get-SbaOrElse $task.TimeOfDay 'its usual time')) 'warn'
        } else {
            # DD/MM/YYYY HH:mm like every other date on screen; the bare
            # DateTime printed the server's US format, 09/28/2026 23:00:00.
            $nr = $(if ($task.NextRunTime) { ([datetime]$task.NextRunTime).ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) } else { 'not scheduled' })
            & $add 'Scheduled task' $true ('{0}, next run {1}' -f $task.State, $nr) $null
        }
    } catch { & $add 'Scheduled task' $false $_.Exception.Message $null }

    # Eligible VMs
    try {
        $sum = Get-SbaInventorySummary
        # "0 eligible of 0 present" and "0 eligible of 700 present" are
        # different problems and used to share one hint about
        # allowedOperations -- which, on the bundle that prompted this, sent
        # the reader looking at restore points when the inventory had never
        # been built at all because every REST call was refused.
        $eligHint = $null
        if ($sum.Eligible -le 0) {
            $eligHint = if ($sum.Total -le 0) {
                'The inventory is empty, so nothing has been discovered yet. Run Discover from the dashboard, ' +
                'then read the app log if it does not finish: a refresh that cannot reach VBR or vCenter ' +
                'leaves the table empty rather than half filled.'
            } else {
                'Machines are known but none can be verified. Open Inventory and read the reason on a row: ' +
                'the usual ones are no restore point yet, a machine that has left vCenter, and a vCenter ' +
                'that is not configured here.'
            }
        }
        & $add 'Machines in rotation' ($sum.Eligible -gt 0) ('{0} in rotation of {1} present' -f $sum.Eligible, $sum.Present) $eligHint
    } catch { & $add 'Machines in rotation' $false $_.Exception.Message $null }

    $arr = $checks.ToArray()
    return [pscustomobject]@{
        TakenUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        # Severity, not Ok: a row can be a warning while Ok stays true (a
        # licence-closed REST API needs no action), and a warning must not
        # turn the sidebar badge red or make a bundle say the tool is unhealthy.
        Healthy  = (@($arr | Where-Object { $_.Severity -eq 'fail' }).Count -eq 0)
        Failed   = @($arr | Where-Object { $_.Severity -eq 'fail' }).Count
        Warned   = @($arr | Where-Object { $_.Severity -eq 'warn' }).Count
        Checks   = $arr
    }
}

function Get-SbaWhatsNew {
    <#
    .SYNOPSIS
        The CHANGELOG sections of the running version's series, parsed: each
        release's heading, date, and each "### group" with its bullet items.
        Plus any "Unreleased" section above them (a development tree).
    .DESCRIPTION
        Read from the CHANGELOG.md shipped beside the module, so the popup
        always describes the build that is actually installed.

        Every release of the same major.minor up to the running one, newest
        first (19/11/2026): on 1.7.1 the window has 1.7.1 and 1.7.0, each on
        its own, so a customer who skipped 1.7.0 still reads what it brought.
        Until then only the running version's own section was shown.
    #>
    [CmdletBinding()]
    param([string]$Path)
    if (-not $Path) { $Path = Join-Path (Get-SbaInstallDir) 'CHANGELOG.md' }
    $ver = Get-SbaVersion
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ Version = $ver; Releases = @() } }
    $lines = [IO.File]::ReadAllLines($Path)
    # The running version's series: same major.minor, not newer than it.
    $sv = $null; try { $sv = [version]$ver } catch {}
    $inSeries = {
        param($v)
        if (-not $sv) { return $v -eq $ver }
        $x = $null; try { $x = [version]$v } catch { return $false }
        return ($x.Major -eq $sv.Major -and $x.Minor -eq $sv.Minor -and $x -le $sv)
    }
    $releases = New-Object System.Collections.Generic.List[object]
    $cur = $null; $grp = $null; $item = $null
    $flush = { if ($item -ne $null -and $grp) { [void]$grp.Items.Add(($item -replace '\s+', ' ').Trim()) }; Set-Variable -Name item -Value $null -Scope 1 }
    foreach ($ln in $lines) {
        if ($ln -match '^##\s+(.+?)\s*$' -and $ln -notmatch '^###') {
            & $flush
            $h = $Matches[1]
            $v = ''; $d = ''
            if ($h -match '^(\d+\.\d+\.\d+)\s*(?:[-—]\s*(.+))?$') { $v = $Matches[1]; $d = [string]$Matches[2] }
            elseif ($h -match '^(?i)unreleased') { $v = 'unreleased' }
            else { $cur = $null; continue }
            if ($v -ne 'unreleased' -and -not (& $inSeries $v)) {
                # Older than the series: everything after it is older still.
                if ($sv -and [version]$v -lt $sv) { break }
                $cur = $null; continue
            }
            $cur = [pscustomobject]@{ Version = $v; Date = $d.Trim(); Title = $h; Groups = [System.Collections.Generic.List[object]]::new() }
            [void]$releases.Add($cur); $grp = $null
            continue
        }
        if (-not $cur) { continue }
        if ($ln -match '^###\s+(.+?)\s*$') {
            & $flush
            $grp = [pscustomobject]@{ Title = $Matches[1]; Items = [System.Collections.Generic.List[string]]::new() }
            [void]$cur.Groups.Add($grp); continue
        }
        if ($ln -match '^\s*-\s+(.*)$') {
            & $flush
            if (-not $grp) { $grp = [pscustomobject]@{ Title = 'Changes'; Items = [System.Collections.Generic.List[string]]::new() }; [void]$cur.Groups.Add($grp) }
            $item = $Matches[1]; continue
        }
        if ($item -ne $null -and $ln.Trim()) { $item += ' ' + $ln.Trim() }
        elseif (-not $ln.Trim()) { & $flush }
    }
    & $flush
    $out = @($releases | Where-Object { $_.Version -eq 'unreleased' -or (& $inSeries $_.Version) } | ForEach-Object {
        [pscustomobject]@{ Version = $_.Version; Date = $_.Date; Title = $_.Title
            Groups = @($_.Groups | ForEach-Object { [pscustomobject]@{ Title = $_.Title; Items = @($_.Items.ToArray()) } }) }
    })
    return [pscustomobject]@{ Version = $ver; Releases = $out }
}

function Get-SbaSetupState {
    <#
    .SYNOPSIS
        The first-run checklist: what still has to be done before this tool can
        verify anything, in the order it has to be done in.
    .DESCRIPTION
        A fresh install opens on an empty dashboard. Every number is zero, every
        card is blank, and nothing on screen says the reason is simply that no
        credentials have been entered yet. Until now the order lived only in
        INSTALL.md, so an operator who did not read it first met a console that
        looked broken rather than unconfigured.

        The order is not a preference, it is a dependency chain. The vCenter
        list is discovered FROM VBR. The inventory needs both. The schedule is
        meaningless without a pool to draw from. So a step whose inputs are not
        ready reports 'blocked' rather than 'todo': pointing someone at a
        button that cannot work yet is worse than saying nothing.

        Deliberately cheap -- config, the secret store, two counts and the task
        query, and no network calls at all. The dashboard asks for this on
        every load, and probing VBR or vCenter here would put a multi-second
        timeout in front of a page that has to open instantly. Whether stored
        credentials actually WORK is what Save and connect on the Connections
        page is for; this only knows whether they were ever entered.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $steps = New-Object System.Collections.Generic.List[object]
    $add = {
        param($Key, $Label, $State, $Detail, $Hint, $Page, $Action)
        [void]$steps.Add([pscustomobject]@{
            key = $Key; label = $Label; state = $State
            detail = $Detail; hint = $Hint; page = $Page; action = $Action
        })
    }

    $cfg = $null
    try { $cfg = Import-SbaConfig } catch {}

    # 1 -- VBR credentials. Everything else is downstream of this one.
    $vbrUser = ''
    try { $vbrUser = [string]$cfg.vbr.username } catch {}
    $vbrPw   = $false
    try { $vbrPw = Test-SbaSecret -Name 'vbr.password' } catch {}
    $vbrDone = [bool]($vbrUser -and $vbrPw)
    $vbrDetail = if ($vbrDone)      { 'Account {0}' -f $vbrUser }
                 elseif ($vbrUser)  { 'Username is set, but no password is stored' }
                 else               { 'No account entered yet' }
    & $add 'vbr' 'Connect to Veeam Backup & Replication' `
        $(if ($vbrDone) { 'done' } else { 'todo' }) $vbrDetail `
        'The backup server is local; only the account is needed.' 'connections' $null

    # 2 -- vCenter. Discovered FROM VBR, so it cannot be done before step 1.
    $vcs = @()
    try { $vcs = @($cfg.vcenters) } catch {}
    $vcNoPw = @()
    foreach ($v in $vcs) {
        $has = $false
        try { $has = Test-SbaSecret -Name (Get-SbaVCenterSecretName -VcHost $v.host) } catch {}
        if (-not $has) { $vcNoPw += [string]$v.host }
    }
    $vcDone = [bool]($vcs.Count -gt 0 -and $vcNoPw.Count -eq 0)
    $vcState = if ($vcDone) { 'done' } elseif (-not $vbrDone) { 'blocked' } else { 'todo' }
    $vcDetail =
        if ($vcs.Count -eq 0)      { 'None added. Discover from VBR adds every one it knows about.' }
        elseif ($vcNoPw.Count)     { 'No password stored for {0}' -f ($vcNoPw -join ', ') }
        else                       { '{0} configured: {1}' -f $vcs.Count, (($vcs | ForEach-Object { $_.host }) -join ', ') }
    # The warning is worth repeating here rather than only on the Connections
    # page: a vCenter left out does not fail loudly, it silently removes a
    # whole site from the sweep while the cycle still reports full coverage.
    & $add 'vcenter' 'Add the vCenters to verify' $vcState $vcDetail `
        'A machine whose vCenter is left out never joins the rotation; the Alerts page names it.' `
        'connections' 'discoverVc'

    # 3 -- the estate itself.
    $inv = $null
    try { $inv = Get-SbaInventorySummary } catch {}
    $total    = 0; $eligible = 0
    try { $total = [int]$inv.Total; $eligible = [int]$inv.Eligible } catch {}
    $invDone  = [bool]($total -gt 0)
    $invState = if ($invDone) { 'done' } elseif (-not ($vbrDone -and $vcDone)) { 'blocked' } else { 'todo' }
    $invDetail =
        if (-not $invDone)      { 'Never run. This is the step that builds the picture of the estate.' }
        elseif ($eligible -eq 0){ '{0} machines known, but none are in rotation yet' -f $total }
        else                    { '{0} machines, {1} in rotation' -f $total, $eligible }
    & $add 'inventory' 'Discover the environment' $invState $invDetail `
        'Labs, protected machines, vCenter inventory and restore points, step by step.' `
        'dashboard' 'refreshInventory'

    # 4 -- the point of the tool: it runs on its own.
    $task = $null
    try { $task = Get-SbaScheduledTask } catch {}
    $taskDone  = [bool]$task
    $taskState = if ($taskDone) { 'done' } elseif (-not $invDone) { 'blocked' } else { 'todo' }
    $taskDetail =
        if ($taskDone) { 'Registered, next run {0}' -f $(if ($task.NextRunTime) { ([datetime]$task.NextRunTime).ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) } else { 'unscheduled' }) }
        else           { 'Not registered. Nothing will be verified until it is.' }
    & $add 'schedule' 'Set the quota and register the nightly task' $taskState $taskDetail `
        'The projection shows how many nights a full sweep will take.' 'schedule' $null

    # 5 -- always answerable, never blocking. There are working defaults, so
    # this can only ever be a review; counting it as outstanding would leave a
    # checklist that never completes.
    $st = $null
    try { $st = Get-SbaSettings } catch {}
    $on = New-Object System.Collections.Generic.List[string]
    try {
        if ($st.'test.heartbeat')               { [void]$on.Add('heartbeat') }
        if ($st.'test.ping')                    { [void]$on.Add('ping') }
        if ($st.'verify.diskContentValidation') { [void]$on.Add('disk integrity') }
        if ($st.'verify.malwareScan')           { [void]$on.Add('malware scan') }
        if ($st.'verify.yaraScan')              { [void]$on.Add('YARA') }
    } catch {}
    & $add 'tests' 'Review the test profile' 'optional' `
        $(if ($on.Count) { 'Currently {0}' -f ($on -join ', ') } else { 'No tests are enabled' }) `
        'Defaults work. Worth a look before the first unattended night.' 'tests' $null

    $required = @($steps | Where-Object { $_.state -ne 'optional' })
    return [pscustomobject]@{
        complete  = @($required | Where-Object { $_.state -ne 'done' }).Count -eq 0
        doneCount = @($required | Where-Object { $_.state -eq 'done' }).Count
        total     = $required.Count
        steps     = $steps.ToArray()
    }
}

function Get-SbaSanitizedConfig {
    <#
    .SYNOPSIS
        config.json with any sensitive-looking value masked, plus the list of
        paths that were masked so the operator can prove what was removed.
    .DESCRIPTION
        config.json holds no secrets by design -- they live in data\.secrets,
        which is never bundled. This pass is belt-and-braces for a
        hand-edited file, and it is key-name driven so an unknown future key
        is still caught.
    #>
    [CmdletBinding()]
    param([string]$Path = (Get-SbaConfigPath))

    $redactions = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path $Path)) {
        return [pscustomobject]@{ Json = '{"_error":"config.json not present"}'; Redactions = @() }
    }
    try {
        $obj = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    } catch {
        # Fail closed: never echo an unparseable file's raw bytes.
        return [pscustomobject]@{ Json = '{"_error":"config.json could not be parsed for sanitization"}'; Redactions = @() }
    }

    $walk = {
        param($node, $path)
        if ($null -eq $node) { return }
        if ($node -is [System.Collections.IEnumerable] -and -not ($node -is [string])) {
            $i = 0
            foreach ($item in $node) { & $walk $item ('{0}[{1}]' -f $path, $i); $i++ }
            return
        }
        if ($node -isnot [psobject]) { return }
        foreach ($p in @($node.PSObject.Properties)) {
            $child = if ($path) { '{0}.{1}' -f $path, $p.Name } else { $p.Name }
            if ($p.Name -match $script:SbaSensitiveKeyRegex) {
                if ($null -ne $p.Value -and "$($p.Value)" -ne '') {
                    $p.Value = '***REDACTED***'
                    [void]$redactions.Add($child)
                }
                continue
            }
            & $walk $p.Value $child
        }
    }
    & $walk $obj ''

    return [pscustomobject]@{
        Json       = ($obj | ConvertTo-Json -Depth 10)
        Redactions = $redactions.ToArray()
    }
}

function Get-SbaSystemInfoDump {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $sb = New-Object System.Text.StringBuilder
    $w = { param($t) [void]$sb.AppendLine($t) }
    & $w 'SureBackupAutomation system info'
    & $w ('Generated:   {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
    & $w ''
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        & $w ('Hostname:    {0}' -f $env:COMPUTERNAME)
        & $w ('OS:          {0}' -f $os.Caption)
        & $w ('Version:     {0}  Build {1}' -f $os.Version, $os.BuildNumber)
        & $w ('Last boot:   {0}' -f $os.LastBootUpTime)
        & $w ('CPU cores:   {0}' -f $cs.NumberOfLogicalProcessors)
        & $w ('RAM GB:      {0}' -f [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1))
        & $w ('Domain:      {0}' -f $cs.Domain)
    } catch { & $w ('(CIM query failed: {0})' -f $_.Exception.Message) }
    & $w ''
    & $w ('PowerShell:  {0} ({1})' -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition)
    & $w ('64-bit proc: {0}' -f [Environment]::Is64BitProcess)
    & $w ('Culture:     {0}' -f (Get-Culture).Name)
    & $w ('Timezone:    {0}' -f (Get-TimeZone).Id)
    & $w ('PID:         {0}' -f $PID)
    & $w ('Install dir: {0}' -f (Get-SbaInstallDir))
    & $w ('Data dir:    {0}' -f (Get-SbaDataDir))
    & $w ''
    & $w 'Drives:'
    try {
        foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
            if (-not $d.IsReady) { continue }
            & $w ('  {0} {1}/{2} GB free' -f $d.Name, [Math]::Round($d.AvailableFreeSpace / 1GB, 1), [Math]::Round($d.TotalSize / 1GB, 1))
        }
    } catch {}
    return $sb.ToString()
}

function Get-SbaModuleSummary {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('Relevant modules')
    [void]$sb.AppendLine('')
    foreach ($name in @('Veeam.Backup.PowerShell', 'VMware.PowerCLI', 'VMware.VimAutomation.Core')) {
        try {
            $m = Get-Module -ListAvailable -Name $name -ErrorAction SilentlyContinue |
                    Sort-Object Version -Descending | Select-Object -First 1
            if ($m) { [void]$sb.AppendLine(('  {0,-30} {1}  (requires PS {2})' -f $m.Name, $m.Version, (Get-SbaOrElse $m.PowerShellVersion 'any'))) }
            else    { [void]$sb.AppendLine(('  {0,-30} not installed' -f $name)) }
        } catch { [void]$sb.AppendLine(('  {0,-30} lookup failed' -f $name)) }
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('Veeam module required PS version: {0}' -f (Get-SbaOrElse (Get-VbrModuleRequiredPSVersion) 'unknown')))
    try {
        $h = Resolve-SbaPowerShellHost
        [void]$sb.AppendLine(('Resolved host for Veeam work:      {0} ({1})' -f $h.Path, $h.Edition))
        foreach ($wn in @($h.Warnings)) { [void]$sb.AppendLine(('  WARNING: {0}' -f $wn)) }
    } catch {}

    # The VBR edition, because it decides whether the REST half of this tool
    # can return anything at all. A customer bundle 2026-09-16 showed every
    # REST data call refused with "License restrictions apply." and carried
    # nothing that said which edition was installed, so the first reply had to
    # be a question. Never a key or a serial -- only what edition is in force
    # and until when.
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('VBR license (decides whether the REST API is usable at all)')
    [void]$sb.AppendLine('')
    try {
        $lic = Get-SbaVeeamLicense
        if ($lic) {
            foreach ($f in 'Status', 'Edition', 'Type', 'LicensedTo', 'ExpirationDate', 'SupportExpirationDate') {
                [void]$sb.AppendLine(('  {0,-22} {1}' -f $f, (Get-SbaOrElse $lic.$f 'unknown')))
            }
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('  The REST API is an Enterprise Plus / VUL feature. On a lesser edition VBR')
            [void]$sb.AppendLine('  accepts the login and refuses every data request with HTTP 400')
            [void]$sb.AppendLine('  "License restrictions apply."; the tool then reads everything through the')
            [void]$sb.AppendLine('  Veeam PowerShell module instead, which no edition restricts.')
        } else {
            [void]$sb.AppendLine('  could not be read (the Veeam module did not answer)')
        }
    } catch { [void]$sb.AppendLine(('  lookup failed: {0}' -f $_.Exception.Message)) }
    return $sb.ToString()
}

function Get-SbaErrorDigest {
    <#
    .SYNOPSIS
        ERROR and WARN lines from the last N days, grouped by message shape.
    .DESCRIPTION
        The single most valuable thing to put in front of a reader. A raw
        25 MB log is unreadable; the same failure repeated 400 times is one
        finding. Messages are normalised (numbers, GUIDs, paths and quoted
        strings replaced with placeholders) so repeats collapse into one group
        with a count and a first/last timestamp.
    #>
    [CmdletBinding()]
    param(
        [int]$Days = 7,
        [int]$MaxGroups = 40,
        [ValidateSet('app','api','veeam')][string[]]$Streams = @('app','api','veeam')
    )
    $cutoff = (Get-Date).ToUniversalTime().AddDays(-$Days)
    $groups = @{}

    foreach ($stream in $Streams) {
        $tail = Get-SbaLogTail -Stream $stream -Lines 100000 -MinLevel WARN
        foreach ($ln in @($tail.lines)) {
            $ts = $null
            try { $ts = [datetime]::Parse($ln.timestamp).ToUniversalTime() } catch {}
            if ($ts -and $ts -lt $cutoff) { continue }

            # Normalise so the same failure with different ids collapses.
            $shape = [string]$ln.message
            $shape = $shape -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<guid>'
            $shape = $shape -replace '\bvm-\d+\b', '<moref>'
            $shape = $shape -replace '\b\d+\.\d+\.\d+\.\d+\b', '<ip>'
            $shape = $shape -replace '[A-Za-z]:\\[^\s"]+', '<path>'
            $shape = $shape -replace '\b\d+\b', '<n>'
            $shape = $shape.Trim()
            if (-not $shape) { continue }

            $key = '{0}|{1}|{2}' -f $ln.level, $ln.component, $shape
            if (-not $groups.ContainsKey($key)) {
                $groups[$key] = [ordered]@{
                    Level = $ln.level; Component = $ln.component; Stream = $stream
                    Shape = $shape; Count = 0
                    FirstSeen = $ln.timestamp; LastSeen = $ln.timestamp
                    Example = $ln.raw
                }
            }
            $g = $groups[$key]
            $g.Count++
            $g.LastSeen = $ln.timestamp
            $g.Example  = $ln.raw
        }
    }

    $arr = @($groups.Values | ForEach-Object { [pscustomobject]$_ } |
                Sort-Object -Property @{ Expression = { if ($_.Level -eq 'ERROR') { 0 } else { 1 } } },
                                      @{ Expression = { $_.Count }; Descending = $true })
    return @($arr | Select-Object -First $MaxGroups)
}

function Set-SbaAlertState {
    <#
    .SYNOPSIS
        Records what the operator has decided about one alert.
    .DESCRIPTION
        'read'       -- seen and understood. Still listed, no longer counted.
        'suppressed' -- stop showing it. Listed only on request.
        'new'        -- undo, by forgetting the decision entirely.

        $Fingerprint is what the alert said at the moment of the decision, and
        it is stored for 'read' only: acknowledging "4 machines are orphaned"
        is not acknowledging "40 machines are orphaned", so the alert comes
        back unread when the text moves. Suppression deliberately ignores the
        fingerprint -- "I know, stop telling me" is about the kind of finding,
        not one wording of it.

        -Days (31/10/2026) makes a suppression run out: after that many days
        the alert is listed again, unread, if it is still true. 0 = until
        undone. A suppression nobody revisits would otherwise hide a real
        problem for ever.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][ValidateSet('read','suppressed','new')][string]$Status,
        [string]$Fingerprint,
        [string]$By,
        [ValidateRange(0, 3650)][int]$Days = 0
    )
    if ($Status -eq 'new') {
        [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM alert_state WHERE key = @k;' -Params @{ k = $Key })
        return $true
    }
    $now = (Get-Date).ToUniversalTime()
    $until = if ($Status -eq 'suppressed' -and $Days -gt 0) { $now.AddDays($Days).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null }
    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO alert_state (key, status, fingerprint, updated_utc, updated_by, suppress_until)
VALUES (@k, @s, @f, @now, @by, @u)
ON CONFLICT(key) DO UPDATE SET status = @s, fingerprint = @f, updated_utc = @now, updated_by = @by, suppress_until = @u;
'@ -Params @{
        k = $Key; s = $Status; f = $Fingerprint; by = $By; u = $until
        now = $now.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    })
    return $true
}

function Get-SbaAlerts {
    <#
    .SYNOPSIS
        Everything currently asking for the operator's attention, with their
        own decisions applied.
    .DESCRIPTION
        Two sources, deliberately kept apart in the output:

          config        configuration and estate findings, from
                        Get-SbaConfigAnomalies. These are things the operator
                        can fix or decide to live with.
          verification  machines whose MOST RECENT verdict was a failure.
                        Not "the last ten failures" -- a machine that failed
                        on Monday and passed on Tuesday is not a problem, and
                        listing it as one trains people to ignore the list.

        Nothing is stored except the decisions: the alerts themselves are
        recomputed every time, so one that has been fixed simply stops
        appearing rather than needing to be cleared.

        Status is 'new', 'read' or 'suppressed'. A 'read' alert whose text has
        changed since it was read comes back as 'new' -- see
        Set-SbaAlertState for why.
    #>
    [CmdletBinding()]
    param([switch]$IncludeSuppressed)

    $state = @{}
    try {
        foreach ($r in (Invoke-SbaDbQuery -Sql 'SELECT key, status, fingerprint, updated_utc, suppress_until FROM alert_state;')) {
            $state[[string]$r['key']] = $r
        }
    } catch {}

    $raw = New-Object System.Collections.Generic.List[object]
    # Whether every source answered: only then is an alert that is missing
    # really gone, and its stored decision safe to forget (below).
    $complete = $true

    foreach ($a in @(Get-SbaConfigAnomalies)) {
        [void]$raw.Add([pscustomobject]@{
            Key         = [string]$a.Key
            Kind        = 'config'
            Severity    = [string]$a.Severity
            Title       = [string]$a.Finding
            Detail      = [string]$a.Consequence
            Fingerprint = [string]$a.Finding
            VmName      = $null
            RunId       = $null
            WhenText    = $null
        })
    }

    # Machines whose latest verdict is a failure. The same "newest row per
    # machine" rule as v_vm_last_result, plus the error text that view does
    # not carry.
    try {
        $failing = @(Invoke-SbaDbQuery -Sql @'
SELECT v.name AS name, v.moref AS moref, r.id AS run_id, r.run_date AS run_date,
       rv.error_message AS error_message, l.name AS lab_name
FROM   run_vm rv
JOIN   run r ON r.id = rv.run_id
JOIN   vm v  ON v.id = rv.vm_id
LEFT JOIN lab l ON l.id = rv.lab_id
WHERE  rv.result = 'Failed'
  AND  v.is_present = 1
  AND  rv.id = (
        SELECT rv2.id FROM run_vm rv2
        JOIN   run r2 ON r2.id = rv2.run_id
        WHERE  rv2.vm_id = rv.vm_id
          AND  rv2.result IN ('Success','Warning','Failed')
        ORDER  BY r2.run_date DESC, rv2.id DESC
        LIMIT  1)
ORDER  BY r.run_date DESC, v.name COLLATE NOCASE;
'@)
        foreach ($f in $failing) {
            $why = [string](Get-SbaOrElse $f['error_message'] '')
            if (-not $why) { $why = 'Veeam recorded no reason. Open the run and read the machine''s step log.' }
            [void]$raw.Add([pscustomobject]@{
                Key         = 'verification.failed:' + [string]$f['moref']
                Kind        = 'verification'
                Severity    = 'error'
                Title       = ('{0} failed its last verification' -f [string]$f['name'])
                Detail      = $why
                # The run is the fingerprint: failing again in a NEWER run is
                # new information and has to come back unread, however many
                # times the same machine has failed before.
                Fingerprint = ('run:' + [string]$f['run_id'])
                VmName      = [string]$f['name']
                RunId       = [int]$f['run_id']
                WhenText    = ('{0} in {1}' -f [string]$f['run_date'], [string](Get-SbaOrElse $f['lab_name'] 'no lab'))
            })
        }
    } catch { $complete = $false }

    # Machines whose latest try infrastructure kept from being a verdict,
    # grouped by what went wrong: one repository down is one alert, not one
    # per machine behind it.
    try {
        $blocked = @(Invoke-SbaDbQuery -Sql @'
SELECT v.name AS name, r.id AS run_id, r.run_date AS run_date, rv.error_message AS error_message
FROM   run_vm rv
JOIN   run r ON r.id = rv.run_id
JOIN   vm v  ON v.id = rv.vm_id
WHERE  rv.result = 'NotVerified' AND v.is_present = 1 AND v.is_excluded = 0
  AND  rv.id = (SELECT rv2.id FROM run_vm rv2 JOIN run r2 ON r2.id = rv2.run_id
                WHERE rv2.vm_id = rv.vm_id AND rv2.result IN ('Success','Warning','Failed','NotVerified')
                ORDER BY r2.run_date DESC, rv2.id DESC LIMIT 1)
ORDER  BY v.name COLLATE NOCASE;
'@)
        $groups = [ordered]@{}
        foreach ($b in $blocked) {
            $h = $null; try { $h = Get-SbaFailureHint -Message ([string]$b['error_message']) } catch {}
            $k = if ($h) { [string]$h.Cause } else { 'The lab could not give these machines a fair test.' }
            if (-not $groups.Contains($k)) { $groups[$k] = @{ Hint = $h; Names = New-Object System.Collections.Generic.List[string]; Run = 0; Date = '' } }
            [void]$groups[$k].Names.Add([string]$b['name'])
            if ([int]$b['run_id'] -gt $groups[$k].Run) { $groups[$k].Run = [int]$b['run_id']; $groups[$k].Date = [string]$b['run_date'] }
        }
        foreach ($k in $groups.Keys) {
            $g = $groups[$k]; $nm = $g.Names
            $list = (@($nm | Select-Object -First 8) -join ', ') + $(if ($nm.Count -gt 8) { (' and {0} more' -f ($nm.Count - 8)) } else { '' })
            $slug = ([regex]::Replace($k.ToLowerInvariant(), '[^a-z]+', '-')).Trim('-')
            if ($slug.Length -gt 60) { $slug = $slug.Substring(0, 60) }
            [void]$raw.Add([pscustomobject]@{
                Key         = 'verification.infrastructure:' + $slug
                Kind        = 'verification'
                Severity    = 'warning'
                Title       = ('{0} could not be verified: {1}' -f $(if ($nm.Count -eq 1) { $nm[0] } else { '{0} machines' -f $nm.Count }), $k.TrimEnd('.').Substring(0, 1).ToLowerInvariant() + $k.TrimEnd('.').Substring(1))
                Detail      = $(if ($g.Hint) { $g.Hint.Action } else { 'Open the run and read the machines'' step logs.' }) + $(if ($nm.Count -gt 1) { ' Machines: ' + $list + '.' } else { '' })
                Fingerprint = ('run:{0}:{1}' -f $g.Run, $nm.Count)
                VmName      = $(if ($nm.Count -eq 1) { $nm[0] } else { $null })
                RunId       = $g.Run
                WhenText    = [string]$g.Date
            })
        }
    } catch { $complete = $false }

    # A scheduled run that was due and not made, and a run that verified none
    # of the machines it drew (25/11/2026). Both used to pass in silence: the
    # console only showed the last run there was.
    try {
        $miss = Get-SbaMissedRun
        if ($miss) {
            $when = $miss.Slot.ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture)
            [void]$raw.Add([pscustomobject]@{
                Key         = 'schedule.missed'
                Kind        = 'verification'
                Severity    = 'error'
                Title       = $(if ($miss.Days -gt 1) { 'The last {0} scheduled runs were not made' -f $miss.Days } else { 'The scheduled run of {0} was not made' -f $when })
                Detail      = $miss.Why + ' Nothing was verified for it. Start a run by hand on the Dashboard, and check the task on Settings > Schedule.'
                Fingerprint = ('missed:' + $miss.Slot.ToString('yyyy-MM-ddTHH:mm'))
                VmName      = $null
                RunId       = $null
                WhenText    = ('due ' + $when)
            })
        }
    } catch { $complete = $false }
    try {
        $recent = @(Invoke-SbaDbQuery -Sql "SELECT id, run_date, selected, passed, warned, failed FROM run WHERE status = 'completed' AND trigger <> 'ondemand' ORDER BY id DESC LIMIT 30;")
        $empty = @(foreach ($r in $recent) {
            if ([int](Get-SbaOrElse $r['selected'] 0) -lt 1 -or ([int](Get-SbaOrElse $r['passed'] 0) + [int](Get-SbaOrElse $r['warned'] 0) + [int](Get-SbaOrElse $r['failed'] 0)) -gt 0) { break }
            $r
        })
        if ($empty.Count) {
            $id = [int]$empty[0]['id']
            $top = @(Invoke-SbaDbQuery -Sql @'
SELECT COALESCE(NULLIF(error_message, ''), NULLIF(placement_reason, '')) AS why, COUNT(*) AS n
FROM   run_vm WHERE run_id = @r GROUP BY why ORDER BY n DESC LIMIT 1;
'@ -Params @{ r = $id })
            $why = ''
            if ($top.Count) { $why = [string](Get-SbaOrElse $top[0]['why'] '') }
            if ($why.Length -gt 400) { $why = $why.Substring(0, 399) + [char]0x2026 }
            $n = [int]$empty[0]['selected']
            [void]$raw.Add([pscustomobject]@{
                Key         = 'run.nothingVerified'
                Kind        = 'verification'
                Severity    = 'error'
                Title       = $(if ($empty.Count -gt 1) { 'The last {0} runs verified nothing' -f $empty.Count } else { 'The run of {0} verified none of its {1}' -f (Format-SbaDisplayDay ([string]$empty[0]['run_date'])), (Format-SbaCount -N $n -One 'machine') })
                Detail      = $(if ($why) { $why } else { 'Open the run and read the machines'' reasons.' })
                Fingerprint = ('run:' + $id)
                VmName      = $null
                RunId       = $id
                WhenText    = [string]$empty[0]['run_date']
            })
        }
    } catch { $complete = $false }

    # Machines past the day they were due by against their test frequency
    # (22/11/2026, Get-SbaVmDue): one alert for all of them. The names are
    # the fingerprint, so a machine that becomes overdue brings it back.
    try {
        $late = @(Get-SbaVmDue | Where-Object { $_.Overdue })
        if ($late.Count) {
            $names = @{}
            foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT id, name FROM vm WHERE is_present = 1;')) { $names[[int]$r['id']] = [string]$r['name'] }
            $nm = @($late | ForEach-Object { $names[[int]$_.VmId] } | Where-Object { $_ } | Sort-Object)
            $list = (@($nm | Select-Object -First 8) -join ', ') + $(if ($nm.Count -gt 8) { (' and {0} more' -f ($nm.Count - 8)) } else { '' })
            [void]$raw.Add([pscustomobject]@{
                Key         = 'verification.overdue'
                Kind        = 'verification'
                Severity    = 'warning'
                Title       = $(if ($nm.Count -eq 1) { '{0} is overdue: not verified in time' -f $nm[0] } else { '{0} machines are overdue: not verified in time' -f $nm.Count })
                Detail      = ('Not tested by the day {1} due, and not since. Runs draw {0} first, unless two draws this cycle could not verify {0}. To do it now, select {0} on Virtual Machines and Verify now, or raise the quota on Settings > Schedule.' -f $(if ($nm.Count -eq 1) { 'it' } else { 'them' }), $(if ($nm.Count -eq 1) { 'it was' } else { 'they were' })) +
                              $(if ($nm.Count -gt 1) { ' Machines: ' + $list + '.' } else { '' })
                Fingerprint = ('overdue:' + ($nm -join ','))
                VmName      = $(if ($nm.Count -eq 1) { $nm[0] } else { $null })
                RunId       = $null
                WhenText    = $null
            })
        }
    } catch { $complete = $false }

    # New machines held back by "New machines start as: Paused": nobody has
    # chosen how often to verify them yet (Sba.Inventory writes this reason).
    try {
        $held = @(Invoke-SbaDbQuery -Sql "SELECT name FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 1 AND exclude_reason = 'New machine: paused until you choose how often to verify it' ORDER BY name COLLATE NOCASE;" |
                  ForEach-Object { [string]$_['name'] })
        if ($held.Count) {
            $list = (@($held | Select-Object -First 8) -join ', ') + $(if ($held.Count -gt 8) { (' and {0} more' -f ($held.Count - 8)) } else { '' })
            [void]$raw.Add([pscustomobject]@{
                Key         = 'config.newMachinesPaused'
                Kind        = 'config'
                Severity    = 'warning'
                Title       = $(if ($held.Count -eq 1) { 'A new machine is not verified: {0}' -f $held[0] } else { '{0} new machines are not verified' -f $held.Count })
                Detail      = ('{0} paused when the inventory found {1}, by "New machines start as: Don''t verify" on Settings > Schedule. Choose how often to verify {1} on Virtual Machines > Paused.' -f $(if ($held.Count -eq 1) { 'It was' } else { 'They were' }), $(if ($held.Count -eq 1) { 'it' } else { 'them' })) +
                              $(if ($held.Count -gt 1) { ' Machines: ' + $list + '.' } else { '' })
                Fingerprint = ('held:' + ($held -join ','))
                VmName      = $(if ($held.Count -eq 1) { $held[0] } else { $null })
                RunId       = $null
                WhenText    = $null
            })
        }
    } catch { $complete = $false }

    # Backup jobs that stopped producing restore points. Verification can only
    # prove the newest point there is; a machine can pass every night against
    # a backup weeks old and nothing else would say so. One alert per job.
    try {
        $maxAge = [int](Get-SbaOrElse (Get-SbaSetting -Key 'alert.backupMaxAgeDays') 7)
        if ($maxAge -gt 0) {
            $cut = (Get-Date).ToUniversalTime().AddDays(-$maxAge).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            $old = @(Invoke-SbaDbQuery -Sql @'
SELECT name, backup_job_name AS job, latest_rp_utc AS rp
FROM   vm
WHERE  is_present = 1 AND is_excluded = 0 AND restorable = 1
  AND  latest_rp_utc IS NOT NULL AND latest_rp_utc < @c
ORDER  BY latest_rp_utc;
'@ -Params @{ c = $cut })
            $byJob = [ordered]@{}
            foreach ($o in $old) {
                $j = [string](Get-SbaOrElse $o['job'] 'No backup job')
                if (-not $byJob.Contains($j)) { $byJob[$j] = New-Object System.Collections.Generic.List[object] }
                [void]$byJob[$j].Add($o)
            }
            foreach ($j in $byJob.Keys) {
                $rows = $byJob[$j]
                $newest = ($rows | ForEach-Object { [string]$_['rp'] } | Sort-Object -Descending | Select-Object -First 1)
                $days = [int][Math]::Floor(((Get-Date).ToUniversalTime() - ([datetime]$newest).ToUniversalTime()).TotalDays)
                $names = @($rows | ForEach-Object { [string]$_['name'] })
                $list = (@($names | Select-Object -First 8) -join ', ') + $(if ($names.Count -gt 8) { (' and {0} more' -f ($names.Count - 8)) } else { '' })
                [void]$raw.Add([pscustomobject]@{
                    Key         = 'backup.stale:' + $j
                    Kind        = 'verification'
                    Severity    = 'warning'
                    Title       = ('No new backup for {0} days: {1}' -f $days, $j)
                    Detail      = ('The newest restore point of {0} is from {1}, so only a backup that old can be verified. Check that the job still runs and still includes {2}.' -f `
                                    $(if ($names.Count -eq 1) { $names[0] } else { 'these machines (' + $list + ')' }),
                                    (Format-SbaDisplayDay $newest), $(if ($names.Count -eq 1) { 'it' } else { 'them' }))
                    Fingerprint = ('rp:' + $newest)
                    VmName      = $(if ($names.Count -eq 1) { $names[0] } else { $null })
                    RunId       = $null
                    WhenText    = ('newest ' + (Format-SbaDisplayDay $newest))
                })
            }
        }
    } catch { $complete = $false }

    # Decisions about alerts that have not existed for 30 days are forgotten
    # (31/10/2026): the problem was fixed, and the row would only sit there.
    # Only when every source answered -- a source that failed this once must
    # not cost the operator decisions about the alerts it would have listed.
    $nowUtc = (Get-Date).ToUniversalTime()
    if ($complete -and $state.Count) {
        $live = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($a in $raw) { [void]$live.Add([string]$a.Key) }
        $cut = $nowUtc.AddDays(-30).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        foreach ($k in @($state.Keys)) {
            if ($live.Contains($k)) { continue }
            $u = [string](Get-SbaOrElse $state[$k]['updated_utc'] '')
            if ($u -and $u -lt $cut) {
                try { [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM alert_state WHERE key = @k;' -Params @{ k = $k }) } catch {}
            }
        }
    }

    $rank = @{ error = 0; warning = 1; info = 2 }
    $out  = New-Object System.Collections.Generic.List[object]
    foreach ($a in $raw) {
        $status = 'new'
        $decided = $null
        $until = $null
        if ($state.ContainsKey($a.Key)) {
            $row = $state[$a.Key]
            $st  = [string]$row['status']
            $decided = [string](Get-SbaOrElse $row['updated_utc'] '')
            $until = [string](Get-SbaOrElse $row['suppress_until'] '')
            if ($st -eq 'suppressed' -and $until -and $until -lt $nowUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')) {
                # The suppression ran out and the alert is still true: it
                # comes back unread, and the decision is forgotten.
                try { [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM alert_state WHERE key = @k;' -Params @{ k = $a.Key }) } catch {}
                $until = $null
            } elseif ($st -eq 'suppressed') {
                $status = 'suppressed'
            } elseif ($st -eq 'read') {
                $status = $(if ([string](Get-SbaOrElse $row['fingerprint'] '') -eq $a.Fingerprint) { 'read' } else { 'new' })
            }
        }
        if ($status -eq 'suppressed' -and -not $IncludeSuppressed) { continue }
        [void]$out.Add([pscustomobject]@{
            Key         = $a.Key
            Kind        = $a.Kind
            Severity    = $a.Severity
            Title       = $a.Title
            Detail      = $a.Detail
            Fingerprint = $a.Fingerprint
            Status      = $status
            DecidedUtc  = $decided
            SuppressedUntil = $(if ($status -eq 'suppressed' -and $until) { $until } else { $null })
            VmName      = $a.VmName
            RunId       = $a.RunId
            WhenText    = $a.WhenText
            Rank        = [int](Get-SbaOrElse $rank[$a.Severity] 3)
        })
    }

    return ($out.ToArray() | Sort-Object Rank, Kind, Title)
}

function Get-SbaConfigAnomalies {
    <#
    .SYNOPSIS
        Configuration states that would stop the tool from doing its job.
    .DESCRIPTION
        Each of these has a plain consequence, so the bundle reader does not
        have to infer intent from settings values.
    #>
    [CmdletBinding()]
    param()
    $out = New-Object System.Collections.Generic.List[object]

    # Every finding carries a Key, and the key is chosen by hand rather than
    # derived from the message. It is what the operator's "I have read this"
    # and "stop telling me" decisions are stored against, so it has to stay
    # the same while the WORDING changes: "4 machines" becomes "40 machines",
    # a datastore goes from 13.3% to 9.1% free. Deriving a key from the text
    # would silently forget every decision the moment a number moved.
    #
    # Where the subject matters -- which lab, which backup, which job -- it
    # goes in the key, so suppressing one lab's warning does not suppress the
    # other lab's.
    $add = { param($key, $sev, $what, $why)
        [void]$out.Add([pscustomobject]@{ Key = $key; Severity = $sev; Finding = $what; Consequence = $why })
    }

    try {
        $cfg = Import-SbaConfig
        if (-not $cfg.vbr.username)  { & $add 'config.vbr.username' 'error' 'VBR username is not set'  'The tool cannot authenticate to VBR, so nothing can run.' }
        if (-not (Test-SbaSecret -Name 'vbr.password')) { & $add 'config.vbr.password' 'error' 'No VBR password is stored' 'The scheduled run cannot authenticate.' }
        $vcs = @($cfg.vcenters)
        if ($vcs.Count -eq 0) {
            & $add 'config.vcenter.host' 'error' 'No vCenter is configured' 'vCPU and memory are unknown, so placement cannot size VMs.'
        }
        foreach ($v in $vcs) {
            if (-not (Test-SbaSecret -Name (Get-SbaVCenterSecretName -VcHost $v.host))) {
                # Keyed per host: two unconfigured vCenters are two findings,
                # and a fixed key would collapse them into one that never
                # clears.
                & $add ('config.vcenter.password.{0}' -f $v.host) 'error' `
                    ('No password is stored for vCenter {0}' -f $v.host) `
                    'Machines from this vCenter cannot be inventoried, so they never enter the rotation.'
            }
        }

        # vCenters VBR protects machines from that nobody has configured here.
        # This is the silent failure the multi-vCenter work exists to remove:
        # without it, an entire site's machines sit in the inventory looking
        # deleted while the cycle reports full coverage of what is left.
        try {
            $unconfigured = @{}
            foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT vcenter, COUNT(*) AS n FROM vm
WHERE vcenter IS NOT NULL AND vcenter <> '' GROUP BY vcenter;
'@)) {
                $vcName = [string]$r['vcenter']
                if ($vcs | Where-Object { [string]$_.host -eq $vcName }) { continue }
                $unconfigured[$vcName] = [int]$r['n']
            }
            $leftOut = @(Get-SbaLeftOutVCenters)
            foreach ($k in ($unconfigured.Keys | Sort-Object)) {
                # Left out on purpose in the first-run wizard: said, not an error.
                if ($leftOut -contains $k) {
                    & $add ('config.vcenter.leftOut.{0}' -f $k) 'info' `
                        ('vCenter {0} was left out on purpose: {1} VBR protects from it {2} not verified' -f `
                            $k, (Format-SbaCount -N $unconfigured[$k] -One 'machine'), $(if ($unconfigured[$k] -eq 1) { 'is' } else { 'are' })) `
                        'To verify them, add this vCenter in Settings > Connections.'
                    continue
                }
                & $add ('config.vcenter.missing.{0}' -f $k) 'error' `
                    ('VBR protects {0} from vCenter {1}, which is not configured here' -f `
                        (Format-SbaCount -N $unconfigured[$k] -One 'machine'), $k) `
                    'Those machines cannot be matched, so they never join the rotation. Add this vCenter in Settings > Connections.'
            }
        } catch {}

        # Machines with every test off: a run then only shows that they start.
        # Only those that can be: the profile has none on, or the machine, its
        # folder or a tag says otherwise about the heartbeat.
        try {
            $keys = @('test.heartbeat', 'test.ping', 'verify.diskContentValidation', 'verify.malwareScan', 'verify.yaraScan')
            $profOn = @($keys | Where-Object { [bool](Get-SbaSetting -Key $_) }).Count
            $ruled = $false
            try { $ruled = [string](ConvertTo-Json -InputObject (Get-SbaSetting -Key 'tests.groupRules') -Depth 8 -Compress) -match 'test\.heartbeat|test\.ping|verify\.' } catch {}
            if (-not $profOn) {
                & $add 'tests.noneInProfile' 'info' 'The Test Profile has no test on' 'A run then only shows that a machine starts ("Booted only"), unless the machine, its folder or a tag turns a test on, or it has an application test.'
            } else {
                $none = @(Invoke-SbaDbQuery -Sql ("SELECT id, name FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0 AND COALESCE(role, '') = ''" +
                            $(if ($ruled) { '' } else { " AND test_overrides LIKE '%false%'" }) + ' ORDER BY name COLLATE NOCASE;') | Where-Object {
                        $e = (Get-SbaVmTestSettings -VmId ([int]$_['id'])).Effective
                        @($keys | Where-Object { [bool]$e[$_] }).Count -eq 0 })
                if ($none.Count) {
                    & $add 'tests.noneOnMachine' 'info' ('{0} with every test off: {1}{2}' -f (Format-SbaCount -N $none.Count -One 'machine'), ((@($none | Select-Object -First 5) | ForEach-Object { $_['name'] }) -join ', '), $(if ($none.Count -gt 5) { ' and {0} more' -f ($none.Count - 5) } else { '' })) `
                        'A run only shows that they start ("Booted only"); without VMware Tools in the backup it shows nothing, and they are Not verified. Turn a test on in their Tests window.'
                }
            }
        } catch {}

        # Machines in rotation named like a domain controller that do not have
        # the role: by name and role alone, from the database.
        try {
            $dcs = @(Invoke-SbaDbQuery -Sql "SELECT name FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0 AND COALESCE(role, '') NOT LIKE '%DomainController%' AND name LIKE '%dc%' ORDER BY name COLLATE NOCASE;" |
                Where-Object { Test-SbaNamedLikeDc -Name ([string]$_['name']) })
            if ($dcs.Count) {
                & $add 'tests.dcWithoutRole' 'info' ('{0} without the domain controller role: {1}{2}' -f `
                        $(if ($dcs.Count -eq 1) { '1 machine is named like a domain controller,' } else { '{0} machines are named like domain controllers,' -f $dcs.Count }),
                        ((@($dcs | Select-Object -First 5) | ForEach-Object { $_['name'] }) -join ', '), $(if ($dcs.Count -gt 5) { ' and {0} more' -f ($dcs.Count - 5) } else { '' })) `
                    'A domain controller''s copy can restart by itself after its first start, and without the role a run may end before that. With it, Veeam starts it as a domain controller and tests it. Add the role in the machine''s Tests window; ignore this for a machine that is none.'
            }
        } catch {}

        $sum = Get-SbaInventorySummary
        if ($sum.Eligible -eq 0) { & $add 'inventory.noEligible' 'error' 'No machine in rotation' 'Nothing can be verified. A machine needs a restore point allowing instant recovery, and must not be set to Don''t verify.' }
        if ($sum.Unprotected -gt 0) { & $add 'inventory.unprotected' 'info' ('{0} VMs in vCenter have no backup at all' -f $sum.Unprotected) 'These are protection gaps, not a tool problem.' }

        $labs = @(Get-SbaLabs)
        $elig = @($labs | Where-Object { $_.IsEligible })
        if ($labs.Count -eq 0)  { & $add 'lab.none' 'error' 'No virtual labs discovered' 'SureBackup cannot run without a lab.' }
        elseif ($elig.Count -eq 0) { & $add 'lab.noneEligible' 'error' 'No lab is eligible' (($labs | ForEach-Object { '{0}: {1}' -f $_.Name, ($_.IneligibleReasons -join '; ') }) -join ' | ') }
        # A lab in service that cannot work: the others take its machines, so
        # nothing else would say it. Out of service by the operator is not news.
        foreach ($l in $labs) {
            if (-not $l.IsPresent -or -not $l.IsEnabled) { continue }
            foreach ($u in @($l.UnfitReasons)) {
                & $add ('lab.unfit:{0}:{1}' -f $l.Name, $(if ($u -match 'maintenance mode') { 'maintenance' } else { 'appliance' })) 'warning' ('{0} is not used: {1}' -f $l.Name, $u) `
                    'Its machines are verified in the other labs. It is used again by itself once an inventory refresh finds it in order.'
            }
        }
        # Lab warnings arrive as free text from Get-SbaLabs, and the one that
        # actually occurs carries a live percentage. Digits are stripped out of
        # the key so "13.3% free" and "9.1% free" are the same finding about
        # the same lab, which is what the operator meant when they read it.
        foreach ($l in $labs) {
            foreach ($w in @($l.Warnings)) {
                $wkey = 'lab.warning:{0}:{1}' -f $l.Name, ([string]$w -replace '[0-9]+', '#')
                & $add $wkey 'warning' ('{0}: {1}' -f $l.Name, $w) 'Placement still proceeds but headroom is limited.'
            }
        }

        # Leftover machines inside a backup. Written by the inventory refresh
        # (Veeam calls are too slow to make on every dashboard load), so this
        # only reads what the last refresh found.
        #
        # Worth telling the operator even though the tool now handles it: a
        # backup holding machines its job no longer protects is a real estate
        # condition. Those points still consume repository space, still age,
        # and anyone reading the backup in the Veeam console will wonder why
        # a machine that was decommissioned in March is still listed.
        $orphans = @(Get-SbaOrElse (Get-SbaSetting -Key 'inventory.orphanMembers' -Default @()) @())
        if ($orphans.Count -gt 0) {
            foreach ($g in ($orphans | Group-Object -Property job)) {
                # Three names and a count, not twelve names and twelve
                # identical dates: this is a dashboard callout, and the full
                # list is in the diagnostic bundle for whoever needs it.
                $all   = @($g.Group | ForEach-Object { [string]$_.name } | Sort-Object)
                $shown = @($all | Select-Object -First 3) -join ', '
                if ($all.Count -gt 3) { $shown += (' and {0} more' -f ($all.Count - 3)) }
                # Sorted as stored (ISO), shown as DD/MM/YYYY.
                $newest = Format-SbaDisplayDay (@($g.Group | ForEach-Object { [string]$_.lastBackup } | Sort-Object -Descending)[0])

                $verb = if ($g.Count -eq 1) { 'is' } else { 'are' }
                # Housekeeping, not a fault. Until 2026-09-11 leftover members
                # were a correctness problem -- they got booted alongside the
                # selection -- and this warning said so. Membership is now an
                # explicit list, so they cannot be verified by accident and
                # nothing is blocked. What is left is disk being used by data
                # for machines the job no longer protects, which is worth
                # knowing and is the operator's call.
                & $add ('inventory.orphans:' + $g.Name) 'info' `
                    ('{0} in backup "{1}" {2} no longer part of that job' -f `
                        (Format-SbaCount -N $g.Count -One 'machine'), $g.Name, $verb) `
                    (('Restore points for {0} are still in the backup; the newest is from {1}. ' +
                      'Verification is unaffected -- the rotation names the machines it wants, so these are never booted. ' +
                      'They are simply occupying space in the repository. Remove them in the Veeam console under Backup Properties if they are no longer needed.') -f $shown, $newest)
            }
        }

        $q = [int](Get-SbaSetting -Key 'rotation.quotaPerDay')
        if ($q -lt 0) { & $add 'rotation.quotaNegative' 'error' 'Quota is negative' 'No VM would ever be selected.' }

        # Does the quota actually fit the run window? Machines are verified
        # one at a time per lab, so a run is as long as its busiest lab -- and
        # a quota set above that ceiling does not fail loudly. It marks the
        # machines it never reached as Skipped, every run, and the coverage
        # figure stops climbing for a reason nothing on screen explains.
        # Worth saying before it happens rather than after.
        try {
            $perVm = [int](Get-SbaSetting -Key 'placement.minutesPerMachine')
            if ($perVm -lt 1) { $perVm = 20 }
            $window = [int](Import-SbaConfig).run.maxDurationMinutes
            if ($window -le 0) { $window = 240 }
            $labCount = @(Get-SbaLabs -EligibleOnly).Count
            if ($q -gt 0 -and $labCount -gt 0) {
                $perLab  = [Math]::Ceiling($q / [double]$labCount)
                $needMin = [int]($perLab * $perVm)
                if ($needMin -gt $window) {
                    $fits = [int]([Math]::Floor($window / [double]$perVm) * $labCount)
                    & $add 'rotation.quotaTooBigForWindow' 'warning' `
                        ('A quota of {0} does not fit the {1}-minute run window' -f $q, $window) `
                        (('Each lab verifies one machine at a time, so {0} across {1} means about {2} minutes for the busiest lab. ' +
                          'About {3} would be verified and the rest marked Skipped, every run. ' +
                          'Lower the quota to {3}, raise the maximum run duration, or add a virtual lab.') -f `
                          (Format-SbaCount -N $q -One 'machine'), (Format-SbaCount -N $labCount -One 'eligible lab'), $needMin, $fits)
                }
            }
        } catch {}

        # Does the quota REACH every machine this cycle? The same arithmetic as
        # the sentence under the quota on the Schedule page, which a person
        # only sees if they open that page. Recomputed every time alerts are
        # read, so it disappears as soon as the quota or the cycle length is
        # put right. Keyed by cycle, so a new cycle's shortfall is a new alert
        # rather than one marked read last week.
        try {
            $adv = Get-SbaQuotaRecommendation
            if ($adv.ShortOfCoverage) {
                $title = if ($adv.DaysRemaining -gt 0) {
                    'A quota of {0} per run cannot verify every machine this cycle' -f $adv.EvaluatedQuota
                } else {
                    'A quota of {0} per run cannot verify every machine next cycle' -f $adv.EvaluatedQuota
                }
                & $add ('rotation.quotaTooLow:' + $adv.CycleLabel) 'warning' $title $adv.Verdict
            }
        } catch {}

        # Machines no lab can ever take. Placement leaves them unplaced every
        # night with a reason in the plan, which is easy to miss -- they never
        # fail, they are simply never verified. Sized as a run sizes them: the
        # memory they take at their allocated-memory percentage, against each
        # in-service lab's limit (from its host, or the operator's cap).
        try {
            $labsOk = @(Get-SbaLabs -EligibleOnly)
            if ($labsOk.Count) {
                $pp = [int](Get-SbaSetting -Key 'test.allocatedMemoryPct')
                $never = New-Object System.Collections.Generic.List[string]
                foreach ($v in @(Invoke-SbaDbQuery -Sql 'SELECT id, name, cpu_count, memory_mib, test_overrides FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0 ORDER BY name;')) {
                    $cpu = [int](Get-SbaOrElse $v['cpu_count'] 0)
                    $mem = [int64](Get-SbaOrElse $v['memory_mib'] 0)
                    $need = Get-SbaVmMemoryNeedMib -MemoryMib $mem -VmId ([int]$v['id']) -OverridesJson ([string](Get-SbaOrElse $v['test_overrides'] '')) -ProfilePct $pp
                    $fits = @($labsOk | Where-Object { $cpu -le $_.BudgetVcpu -and $need -le $_.BudgetMemoryMib }).Count -gt 0
                    if (-not $fits) { [void]$never.Add(('{0} ({1} vCPU, {2:N0} GB)' -f [string]$v['name'], $cpu, ($need / 1024.0))) }
                }
                if ($never.Count) {
                    $big = $labsOk | Sort-Object BudgetMemoryMib -Descending | Select-Object -First 1
                    $shown = (@($never) | Select-Object -First 8) -join ', '
                    $more = if ($never.Count -gt 8) { ' and {0} more' -f ($never.Count - 8) } else { '' }
                    $title = '{0} cannot be verified in any virtual lab' -f (Format-SbaCount -N $never.Count -One 'machine')
                    $why = ('Too large for every in-service lab: {0}{1}. The largest a lab here can take is {2} vCPU and {3:N0} GB ({4}), so these are never started and never verified. ' +
                            'Give a machine less memory in its own Test settings (Allocated memory), raise a lab''s limit on the Virtual Labs page or the host memory ceiling in Settings > Virtual labs, or verify these in a lab on a larger host.') -f $shown, $more, $big.BudgetVcpu, ($big.BudgetMemoryMib / 1024.0), $big.Name
                    & $add 'placement.neverFits' 'warning' $title $why
                }
            }
        } catch {}

        # The labs' resource pools. Veeam creates each with no limit and an
        # expandable reservation; anything else was set by someone, and each
        # setting fails a verification in its own way.
        try {
            foreach ($lp in @(Get-SbaLabs -EligibleOnly | Where-Object { $_.Pool.Known })) {
                $pl = $lp.Pool
                $pn = $(if ($pl.Name) { $pl.Name } else { $lp.Name })
                if ($null -ne $pl.MemLimitMib) {
                    & $add ('lab.pool.memLimit:' + $lp.Name) 'warning' ('{0} has a memory limit of {1:N0} GB on its resource pool' -f $lp.Name, ($pl.MemLimitMib / 1024.0)) ('Its resource pool {0} caps the memory of all its machines together. A machine that needs more is not started and is recorded as Not verified; one that only just fits may be swapped and time out, which reads as a failed backup. Veeam creates this pool with no limit: remove the limit in vCenter unless it was set on purpose to protect other workloads.' -f $pn)
                }
                if ($null -ne $pl.CpuLimitMhz) {
                    & $add ('lab.pool.cpuLimit:' + $lp.Name) 'warning' ('{0} has a CPU limit of {1:N1} GHz on its resource pool' -f $lp.Name, ($pl.CpuLimitMhz / 1000.0)) ('Its resource pool {0} caps the CPU of all its machines together, so they boot more slowly and may pass the boot time allowed, which is recorded as a failure. Remove the limit in vCenter, or give slow machines more boot time in their own Test settings.' -f $pn)
                }
                if ((-not $pl.MemExpandable -and [int64](Get-SbaOrElse $pl.MemReservationMib 0) -gt 0) -or (-not $pl.CpuExpandable -and [int64](Get-SbaOrElse $pl.CpuReservationMhz 0) -gt 0)) {
                    & $add ('lab.pool.fixedReservation:' + $lp.Name) 'warning' ('{0} has a fixed reservation on its resource pool' -f $lp.Name) ('Resource pool {0} cannot borrow from its parent, so vSphere refuses to start a machine once the pool''s own reservation is used up, even when the host is free. Set its Reservation Type to Expandable in vCenter, as Veeam creates it.' -f $pn)
                }
                if ($pl.MemShares -eq 'low' -or $pl.CpuShares -eq 'low') {
                    & $add ('lab.pool.lowShares:' + $lp.Name) 'info' ('{0} has Low shares on its resource pool' -f $lp.Name) ('Shares only matter when the host is short of resources. Then the machines in resource pool {0} give way first, may boot too slowly and be recorded as failed. Leave it if the host is rarely busy at the run hour; set Normal if boot time-outs coincide with a busy host.' -f $pn)
                }
            }
        } catch {}

        # Malware and YARA scanning of a LINUX guest mounts the backup on
        # VBR's default Linux mount server. With none set, the verification
        # fails outright -- "This operation requires a default Linux mount
        # server to be set" -- and the machine is reported Failed for a reason
        # that has nothing to do with its backup. Get-SbaFailureHint already
        # explains that message afterwards; this says it BEFORE the run, which
        # is the only point at which it is cheap to fix.
        #
        # The guest OS is not consulted: the inventory does not reliably carry
        # it, and the rotation draws a different set every run, so "no Linux
        # machine will be drawn" is never a safe assumption.
        try {
            $malware = [bool](Get-SbaSetting -Key 'verify.malwareScan')
            $yara    = [bool](Get-SbaSetting -Key 'verify.yaraScan')
            # ...or any machine that turns a scan on for itself.
            foreach ($row in @(Invoke-SbaDbQuery -Sql "SELECT id, test_overrides FROM vm WHERE test_overrides IS NOT NULL AND is_present = 1 AND is_excluded = 0;")) {
                $o = Get-SbaVmTestOverrides -VmId ([int]$row['id']) -Json ([string]$row['test_overrides'])
                if ($o.Contains('verify.malwareScan') -and $o['verify.malwareScan']) { $malware = $true }
                if ($o.Contains('verify.yaraScan') -and $o['verify.yaraScan']) { $yara = $true }
            }
            if ($malware -or $yara) {
                $ms = Get-SbaCachedProbe -Key 'veeam.mountServers' -Seconds 600 -Read { Get-SbaVeeamMountServers }
                if ($ms -and $ms.Queried -and -not $ms.Linux) {
                    $which = if ($malware -and $yara) { 'Malware and YARA scanning are' }
                             elseif ($malware)        { 'Malware scanning is' }
                             else                     { 'YARA scanning is' }
                    & $add 'verify.noLinuxMountServer' 'warning' `
                        ('{0} enabled, but VBR has no default Linux mount server' -f $which) `
                        ('Scanning a Linux guest''s backup needs one. Without it every Linux machine the rotation draws fails verification for that reason alone, not because its backup is bad. Set one in the Veeam console under General Options, or turn the scan off on the Test profile page.')
                }
            }
        } catch {}

        if (-not [bool](Get-SbaSetting -Key 'notify.enabled')) { & $add 'notify.disabled' 'info' 'Digest e-mail is disabled' 'Runs still happen; nobody is notified.' }
        elseif (-not (Get-SbaSmtpSettings).Host) { & $add 'notify.noSmtp' 'warning' 'Notifications enabled but no SMTP server set' 'Every digest send will fail.' }

        try {
            if (-not (Get-SbaScheduledTask)) { & $add 'schedule.taskMissing' 'warning' 'Scheduled task is not registered' 'The scheduled run will never fire on its own.' }
        } catch {}

        try {
            # One Veeam call, both answers. A third-party job that overlaps
            # our window is a warning; one that does not is still worth
            # naming, because the operator needs to know somebody else uses
            # these labs before they widen the run window or add a lab.
            # Cached: this walks every SureBackup job and its linked jobs'
            # machines, and it ran on every page load. The comma keeps an
            # array an array through the cache's return.
            foreach ($c in @(Get-SbaCachedProbe -Key 'veeam.jobConflicts' -Seconds 600 -Read { , @(Get-SbaVeeamJobConflicts) } | Where-Object { $_ })) {
                if ($c.OverlapsWindow) {
                    & $add ('conflict.job:' + [string]$c.JobId) 'warning' `
                        ('Third-party SureBackup job "{0}" is scheduled inside our window' -f $c.JobName) `
                        ('It uses lab {0}; two jobs booting into the same lab at once contend for the same host and cache datastore.' -f $c.VirtualLabName)
                } else {
                    & $add ('conflict.job:' + [string]$c.JobId) 'info' `
                        ('Another SureBackup job uses these labs: "{0}"' -f $c.JobName) `
                        ('It runs on lab {0} outside our window, so it does not contend today. Worth remembering before the run window is widened.' -f $c.VirtualLabName)
                }
            }
        } catch {}

        # Only runs whose HEARTBEAT has gone quiet. Counting every row with
        # status='running' flagged the run that was legitimately in progress
        # at that moment as a fault -- the dashboard warned about the very
        # thing it was showing in the live dock. The 15-minute cutoff is the
        # same one Repair-SbaStaleRuns uses, so the warning appears exactly
        # when that repair would act.
        $staleCut = [datetime]::UtcNow.AddMinutes(-15).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        $stuck = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql @"
SELECT COUNT(*) FROM run
WHERE status = 'running' AND (heartbeat_utc IS NULL OR heartbeat_utc < @c);
"@ -Params @{ c = $staleCut }) 0)
        if ($stuck -gt 0) {
            & $add 'run.stale' 'warning' ('{0} stopped reporting while still marked running' -f (Format-SbaCount -N $stuck -One 'run')) `
                'The run process was killed or the machine rebooted. It is reconciled automatically the next time the server or a run starts.'
        }

        # A sandbox up longer than sandbox.warnHours (20/11/2026): its lab
        # takes no verification run meanwhile. One alert per sandbox; it goes
        # away by itself when the sandbox is stopped.
        $lim = $null; try { $lim = Get-SbaSandboxAgeLimits } catch {}
        if ($lim -and $lim.WarnHours -gt 0) { try {
            foreach ($s in @(Invoke-SbaDbQuery -Sql @'
SELECT s.id, s.ready_utc, s.created_by, l.name AS lab_name,
       (SELECT group_concat(v.name, ', ') FROM sandbox_vm sv JOIN vm v ON v.id = sv.vm_id WHERE sv.sandbox_id = s.id) AS machines
FROM sandbox s LEFT JOIN lab l ON l.id = s.lab_id
WHERE s.status = 'ready' AND s.ready_utc IS NOT NULL AND s.stop_requested_utc IS NULL;
'@)) {
                $h = ([DateTime]::UtcNow - [datetime]::Parse([string]$s['ready_utc'], $null, 'RoundtripKind').ToUniversalTime()).TotalHours
                if ($h -lt $lim.WarnHours) { continue }
                & $add ('sandbox.long.{0}' -f $s['id']) 'warning' ('The sandbox in {0} ({1}) has been running for {2}{3}' -f $s['lab_name'], $s['machines'], (Format-SbaDuration -Seconds ($h * 3600)),
                        $(if ([string]$s['created_by']) { ', started by ' + $s['created_by'] } else { '' })) `
                    ('No verification run can use {0} until it is stopped, so the machines waiting for that lab are not verified. Stop it on the Virtual Labs page if it is no longer needed{1}.' -f $s['lab_name'],
                        $(if ($lim.AutoStopHours -gt 0) { '; it is stopped by itself after ' + (Format-SbaDuration -Seconds ($lim.AutoStopHours * 3600)) } else { '' }))
            }
        } catch {} }
    } catch {
        & $add 'scan.failed' 'error' ('Anomaly scan itself failed: {0}' -f $_.Exception.Message) 'Treat the rest of this bundle with caution.'
    }
    return $out.ToArray()
}

function ConvertTo-SbaLogJsonl {
    <#
    .SYNOPSIS
        Re-emits a log stream as JSON Lines for machine parsing.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [ValidateSet('app','api','veeam')][string]$Stream = 'app',
        [int]$MaxLines = 20000
    )
    $tail = Get-SbaLogTail -Stream $Stream -Lines $MaxLines
    $sb = New-Object System.Text.StringBuilder
    foreach ($ln in @($tail.lines)) {
        [void]$sb.AppendLine(($ln | Select-Object timestamp, level, component, correlationId, message, context |
                                ConvertTo-Json -Depth 8 -Compress))
    }
    return $sb.ToString()
}

function Get-SbaDbExport {
    <#
    .SYNOPSIS
        The operational tables as JSON, for the bundle's db\ folder.
    .DESCRIPTION
        Stallwatch deliberately omits its database. Here the database IS the
        rotation state -- which VM was verified in which run, with what
        result -- so a bundle without it cannot answer any question about a
        run. VM names and lab names are not secrets; the settings table is
        filtered through the same key-name redaction as config.json.

        Every query names its columns rather than using SELECT *, and the list
        below is an allow-list: a table that is not named here cannot reach a
        bundle. app_user is included because "who can sign in" is a real
        support question, but only ever by explicit column -- pw_hash, pw_salt
        and pw_iter are not in that list and must never be added. app_session
        is omitted entirely: its rows are live credentials.
    #>
    [CmdletBinding()]
    param([int]$RunLimit = 60)
    $out = [ordered]@{}
    $queries = [ordered]@{
        settings   = 'SELECT key, value, updated_at FROM settings ORDER BY key;'
        lab        = 'SELECT * FROM lab ORDER BY name;'
        cycle      = 'SELECT * FROM cycle ORDER BY id DESC;'
        run        = ('SELECT * FROM run ORDER BY id DESC LIMIT {0};' -f $RunLimit)
        run_vm     = ('SELECT * FROM run_vm WHERE run_id IN (SELECT id FROM run ORDER BY id DESC LIMIT {0});' -f $RunLimit)
        run_vm_log = ('SELECT * FROM run_vm_log WHERE run_vm_id IN (SELECT id FROM run_vm WHERE run_id IN (SELECT id FROM run ORDER BY id DESC LIMIT {0}));' -f $RunLimit)
        email_log  = 'SELECT id, run_id, sent_utc, recipients, subject, status, error FROM email_log ORDER BY id DESC LIMIT 100;'
        vm         = 'SELECT * FROM vm ORDER BY name;'
        # Sandboxes: what was built, the addresses and proxy shown to the
        # operator, and every step -- without them a "cannot reach the
        # sandbox" report (08/10/2026) could not be checked from a bundle.
        sandbox     = 'SELECT * FROM sandbox ORDER BY id DESC LIMIT 30;'
        sandbox_vm  = 'SELECT * FROM sandbox_vm WHERE sandbox_id IN (SELECT id FROM sandbox ORDER BY id DESC LIMIT 30);'
        sandbox_log = 'SELECT * FROM sandbox_log WHERE sandbox_id IN (SELECT id FROM sandbox ORDER BY id DESC LIMIT 30) ORDER BY sandbox_id, start_utc, seq;'
        app_user   = ('SELECT id, username, display_name, role, is_enabled, must_change, ' +
                      'created_utc, last_login_utc, failed_count, locked_until_utc ' +
                      'FROM app_user ORDER BY username;')
    }
    foreach ($k in $queries.Keys) {
        try {
            $rows = @(Invoke-SbaDbQuery -Sql $queries[$k])
            if ($k -eq 'settings') {
                foreach ($r in $rows) {
                    if ([string]$r['key'] -match $script:SbaSensitiveKeyRegex) { $r['value'] = '***REDACTED***' }
                }
            }
            $out[$k] = $rows
        } catch {
            $out[$k] = @(@{ _error = $_.Exception.Message })
        }
    }
    return $out
}

function Get-SbaBundleReadme {
    [CmdletBinding()]
    [OutputType([string])]
    param($Manifest)
    return @"
# SureBackupAutomation diagnostic bundle

Generated $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')) UTC on ``$env:COMPUTERNAME``
by SureBackupAutomation $(Get-SbaVersion).

## What this tool does

It verifies that VMware backups are actually recoverable, by booting VMs in a
Veeam Virtual Lab and running heartbeat / ping / application tests. Rather than
testing everything on every run (too expensive) or using Veeam's own random subset
option (which re-rolls every run and therefore guarantees no coverage), it
sweeps the estate: each run it draws ``quota`` VMs from the pool of machines
**not yet verified this cycle**, so every VM is covered exactly once per round.

Data sources, because no single API has everything:

| Source | Provides |
|---|---|
| VBR REST API | protected VMs, restore points, restorability, provisioned size, VM to backup-job mapping |
| vCenter REST API | vCPU, memory, power state, host and datastore topology |
| Veeam PowerShell | virtual labs, SureBackup jobs, sessions, per-VM results, step logs |

The Veeam PowerShell dependency is not a preference: the VBR REST API has no
representation of a Virtual Lab, an Application Group or a classic SureBackup
job, and does not even expose SureBackup **sessions**.

## Read this in order

1. ``ANALYSIS.md`` - generated triage. Start here. It lists configuration
   anomalies, the recent runs, and every ERROR/WARN grouped by shape.
2. ``health.json`` - live connectivity probes taken while the bundle was built.
3. ``db/run.json`` + ``db/run_vm.json`` - what actually happened, per run and
   per VM. ``run_vm`` is the append-only verification history.
4. ``logs/sba.log`` - the application narrative.
5. ``logs/api-trace.log`` / ``logs/veeam-trace.log`` - every REST call and every
   Veeam cmdlet invocation, with timings.

## Log line grammar

Every line on every stream, single line, regex friendly:

``````
2026-09-08T14:23:45.123Z [INFO ] [Orchestrator] [c1f2a4b8] message text | {"context":"json"}
``````

- timestamp is **UTC** with milliseconds
- level is one of ``DEBUG INFO WARN ERROR``, padded to 5
- component is padded to 12
- the 8-character field is a **correlation id**: one per run and one per
  HTTP request. Filtering all three streams by it reconstructs a single run
  end to end, including every API call it made.
- the trailing pipe and JSON object are optional

Parser:

``````regex
^(?<ts>\S+)\s+\[(?<lvl>\S+?)\s*\]\s+\[(?<comp>\S+?)\s*\]\s+\[(?<cid>\S+?)\s*\]\s+(?<msg>.*?)(?:\s+\|\s+(?<ctx>\{.*\}))?$
``````

``logs/*.jsonl`` contains the same events already parsed, one JSON object per
line, if that is easier to work with.

## Result vocabulary

Per-VM test statuses come straight from Veeam's ``VBRSureBackupTestStatus``:
``Pending, InProgress, Success, Failed, Warning, NotRunning, Disabled``.

``Skipped`` is this tool's own value, meaning the VM was never tested (it could
not be placed, its lab failed to prepare, or the run hit its time limit). A
skipped VM stays in the pool and is retried, and is deliberately **not**
recorded as a failure.

A Veeam session in state ``Stopped`` is *finished*, not *successful*; the
outcome is in its ``Result``.

## Privacy

No credentials, bearer tokens, or vCenter session ids are included.
``data\.secrets`` is excluded by name, ``config.sanitized.json`` is key-name
redacted, and every log line passes through a redaction pass before being
written. ``manifest.json`` lists every value that was masked.

VM names, lab names, backup job names, host names and IP addresses **are**
included, since they are what makes the diagnosis possible.

## Files

$(($Manifest.files | ForEach-Object { '- `{0}` - {1}' -f $_.path, (Format-SbaBytes $_.bytes) }) -join "`n")
"@
}

function Get-SbaBundleAnalysis {
    <#
    .SYNOPSIS
        Generated triage document: the layer stallwatch's bundle lacks.
    #>
    [CmdletBinding()]
    param(
        $Health,
        [int]$ErrorDays = 7
    )
    $info      = Get-SbaMaintenanceInfo
    $anomalies = Get-SbaConfigAnomalies
    $errors    = @(Get-SbaErrorDigest -Days $ErrorDays)

    $sum = $null; $advice = $null; $labs = @(); $runs = @()
    try { $sum    = Get-SbaInventorySummary } catch {}
    try { $advice = Get-SbaQuotaRecommendation } catch {}
    try { $labs   = @(Get-SbaLabs) } catch {}
    try { $runs   = @(Invoke-SbaDbQuery -Sql 'SELECT r.*, c.label AS cycle_label FROM run r JOIN cycle c ON c.id = r.cycle_id ORDER BY r.id DESC LIMIT 15;') } catch {}

    $sb = New-Object System.Text.StringBuilder
    $w  = { param($t = '') [void]$sb.AppendLine($t) }

    & $w '# Generated analysis'
    & $w ''
    & $w ('Bundle built {0} UTC. SureBackupAutomation {1} on `{2}`.' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss'), $info.Version, $info.Hostname)
    & $w ''

    # --- verdict up front ---
    $errCount  = @($anomalies | Where-Object { $_.Severity -eq 'error' }).Count
    $warnCount = @($anomalies | Where-Object { $_.Severity -eq 'warning' }).Count
    $hFailed   = if ($Health) { $Health.Failed } else { 0 }
    $hWarned   = if ($Health -and $Health.PSObject.Properties['Warned']) { $Health.Warned } else { 0 }
    # A run that selected machines and booted none of them is the problem the
    # operator is calling about, whatever the configuration says. A customer
    # bundle on 02/10/2026 read "0 blocking issues" over four runs in which
    # every machine was Not verified for the same reason.
    $idle = $null
    $inFlight = $null
    # Judged on the last run that is OVER. A run still being driven has not
    # booted anything yet in its first minutes -- a customer bundle taken two
    # minutes into a run (05/10/2026) called that a blocking issue.
    $done = @($runs | Where-Object { [string]$_['status'] -ne 'running' -or -not (Test-SbaRunHeartbeatFresh -Run $_) })
    if ($runs.Count -and [string]$runs[0]['status'] -eq 'running' -and (Test-SbaRunHeartbeatFresh -Run $runs[0])) { $inFlight = $runs[0] }
    if ($done.Count) {
        $last = $done[0]
        $booted = [int](Get-SbaOrElse $last['passed'] 0) + [int](Get-SbaOrElse $last['warned'] 0) + [int](Get-SbaOrElse $last['failed'] 0)
        if ([int](Get-SbaOrElse $last['selected'] 0) -gt 0 -and $booted -eq 0) {
            $reasons = @()
            try {
                # A machine no lab could take never gets an error_message:
                # its reason is the placement's, and reading only the first
                # told a customer "No reason was recorded" for a run whose
                # two machines both said which port group no lab had (customer,
                # 19/11/2026). The placement's sentence starts with the
                # machine's name, which is cut so the same reason for several
                # machines is counted once.
                $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT COALESCE(NULLIF(rv.error_message, ''), NULLIF(rv.placement_reason, '')) AS reason, COALESCE(v.name, '') AS name
FROM   run_vm rv LEFT JOIN vm v ON v.id = rv.vm_id
WHERE  rv.run_id = @id AND rv.result IN ('NotVerified', 'Skipped')
  AND  COALESCE(NULLIF(rv.error_message, ''), NULLIF(rv.placement_reason, '')) IS NOT NULL;
'@ -Params @{ id = [int]$last['id'] })
                $reasons = @($rows | ForEach-Object {
                        $t = [string]$_['reason']; $nm = [string]$_['name']
                        if ($nm -and $t.StartsWith($nm + ' can be placed nowhere: ')) { $t = 'No lab can take it: ' + $t.Substring($nm.Length + 24) }
                        $t
                    } | Group-Object | Sort-Object Count -Descending | Select-Object -First 3 |
                    ForEach-Object { @{ reason = $_.Name; n = $_.Count } })
            } catch {}
            $idle = [pscustomobject]@{ Run = $last; Reasons = $reasons }
            $errCount++
        }
    }
    & $w '## Verdict'
    & $w ''
    if ($errCount -eq 0 -and $hFailed -eq 0) {
        & $w 'No blocking problem found. Configuration is complete and every dependency responded.'
    } else {
        $line = '**{0} blocking issue(s)**, {1} warning(s), {2} failed health check(s)' -f $errCount, $warnCount, $hFailed
        if ($hWarned -gt 0) { $line = '{0}, {1} health warning(s)' -f $line, $hWarned }
        & $w ('{0}. See the sections below.' -f $line)
    }
    if ($idle) {
        & $w ''
        & $w ('- **The last run (`{0}`, {1}) started none of its {2} machine(s).**' -f (Get-SbaOrElse $idle.Run['correlation_id'] '-'), $idle.Run['run_date'], $idle.Run['selected'])
        foreach ($r in $idle.Reasons) { & $w ('  - {0} machine(s): {1}' -f $r['n'], $r['reason']) }
        if (-not $idle.Reasons.Count) { & $w '  - No reason was recorded; see that run''s log.' }
    }
    if ($inFlight) {
        & $w ''
        & $w ('- A run was in progress when this bundle was made (`{0}`, started {1}, {2} machine(s)); it is not judged here.' -f (Get-SbaOrElse $inFlight['correlation_id'] '-'), (Get-SbaOrElse $inFlight['started_utc'] '?'), (Get-SbaOrElse $inFlight['selected'] 0))
    }
    & $w ''

    # --- health ---
    & $w '## Health checks'
    & $w ''
    if ($Health) {
        & $w '| Check | Result | Detail |'
        & $w '|---|---|---|'
        foreach ($c in @($Health.Checks)) {
            $verdict = switch ([string]$c.Severity) {
                'fail'  { '**FAIL**' }
                'warn'  { '**warn**' }
                default { 'ok' }
            }
            & $w ('| {0} | {1} | {2} |' -f $c.Name, $verdict, (Get-SbaOrElse $c.Detail ''))
        }
        & $w ''
        foreach ($c in @($Health.Checks | Where-Object { $_.Severity -ne 'ok' -and $_.Hint })) {
            & $w ('- **{0}**: {1}' -f $c.Name, $c.Hint)
        }
    } else { & $w '(health probes were not collected)' }
    & $w ''

    # --- anomalies ---
    & $w '## Configuration findings'
    & $w ''
    if ($anomalies.Count -eq 0) {
        & $w 'None.'
    } else {
        foreach ($sev in @('error','warning','info')) {
            $items = @($anomalies | Where-Object { $_.Severity -eq $sev })
            if ($items.Count -eq 0) { continue }
            & $w ('### {0}' -f $sev.ToUpperInvariant())
            & $w ''
            foreach ($a in $items) { & $w ('- **{0}** - {1}' -f $a.Finding, $a.Consequence) }
            & $w ''
        }
    }

    # --- rotation state ---
    & $w '## Rotation state'
    & $w ''
    if ($advice) {
        & $w ('- cycle **{0}**, round **{1}**, day {2} of {3} ({4} runs left)' -f $advice.CycleLabel, $advice.Round, ($advice.DaysInPeriod - $advice.CalendarDaysLeft + 1), $advice.DaysInPeriod, $advice.DaysRemaining)
        & $w ('- universe **{0}** machines in rotation, **{1}** verified this round, **{2}** still in the pool' -f $advice.Universe, $advice.Verified, $advice.PoolRemaining)
        & $w ('- quota **{0}**/run (recommended {1}), coverage **{2}%** now, projected **{3}%**' -f $advice.CurrentQuota, $advice.RecommendedQuota, $advice.CurrentCoveragePct, $advice.ProjectedCoveragePct)
        & $w ('- {0}' -f $advice.Verdict)
    } else { & $w '(unavailable)' }
    & $w ''
    if ($sum) {
        & $w ('Inventory: {0} rows total, {1} present in vCenter, {2} eligible, {3} never verified, {4} unprotected, {5} infrastructure, {6} stale.' -f `
                $sum.Total, $sum.Present, $sum.Eligible, $sum.NeverVerified, $sum.Unprotected, $sum.Infrastructure, $sum.Stale)
        & $w ''
    }

    # --- labs ---
    & $w '## Virtual labs'
    & $w ''
    if ($labs.Count -eq 0) { & $w 'None discovered.' }
    else {
        & $w '| Lab | Type | ESXi host | State | Cache datastore | Free | Usable | Eligible |'
        & $w '|---|---|---|---|---|---|---|---|'
        foreach ($l in $labs) {
            & $w ('| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} |' -f `
                $l.Name, $l.LabType, $l.EsxiHost, (Get-SbaOrElse $l.EsxiState '?'), $l.CacheDatastore,
                (Format-SbaBytes $l.CacheFreeBytes), (Format-SbaBytes $l.CacheUsableBytes),
                $(if ($l.IsEligible) { 'yes' } else { 'NO - ' + ($l.IneligibleReasons -join '; ') }))
        }
    }
    & $w ''

    # --- runs ---
    & $w '## Recent runs'
    & $w ''
    if ($runs.Count -eq 0) {
        & $w 'No run has ever been recorded. If the operator expects scheduled verification, this is the finding: check the scheduled task and the runner exit code.'
    } else {
        & $w '| Date | Cycle | Round | Status | Sel | Pass | Warn | Fail | Skip | Email | Correlation |'
        & $w '|---|---|---|---|---|---|---|---|---|---|---|'
        foreach ($r in $runs) {
            & $w ('| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} | {8} | {9} | `{10}` |' -f `
                $r['run_date'], $r['cycle_label'], $r['round'], $r['status'],
                (Get-SbaOrElse $r['selected'] 0), (Get-SbaOrElse $r['passed'] 0), (Get-SbaOrElse $r['warned'] 0),
                (Get-SbaOrElse $r['failed'] 0), (Get-SbaOrElse $r['skipped'] 0),
                (Get-SbaOrElse $r['email_status'] '-'), (Get-SbaOrElse $r['correlation_id'] '-'))
        }
        & $w ''
        & $w 'Use a run''s correlation id to filter all three log streams and reconstruct that run end to end.'
    }
    & $w ''

    # --- failures ---
    # Not verified belongs here too: the machine never booted, and the reason
    # is the one line that explains it.
    & $w '## VMs that failed or were not verified most recently'
    & $w ''
    try {
        $fails = @(Invoke-SbaDbQuery -Sql @'
SELECT v.name, v.moref, r.run_date, rv.result, rv.heartbeat, rv.ping, rv.test_script, rv.error_message
FROM   run_vm rv JOIN run r ON r.id = rv.run_id JOIN vm v ON v.id = rv.vm_id
WHERE  rv.result IN ('Failed', 'NotVerified')
ORDER  BY r.run_date DESC, rv.id DESC LIMIT 25;
'@)
        if ($fails.Count -eq 0) { & $w 'None.' }
        else {
            $cell = { param($t) ([string]$t) -replace '\|', '\|' -replace '\r?\n', ' ' }
            & $w '| VM | Date | Result | Heartbeat | Ping | Script | Error |'
            & $w '|---|---|---|---|---|---|---|'
            foreach ($f in $fails) {
                & $w ('| {0} | {1} | {2} | {3} | {4} | {5} | {6} |' -f $f['name'], $f['run_date'],
                    $(if ($f['result'] -eq 'NotVerified') { 'Not verified' } else { $f['result'] }),
                    (Get-SbaOrElse $f['heartbeat'] '-'), (Get-SbaOrElse $f['ping'] '-'),
                    (Get-SbaOrElse $f['test_script'] '-'), (& $cell (Get-SbaOrElse $f['error_message'] '')))
            }
        }
    } catch { & $w '(query failed)' }
    & $w ''

    # --- errors ---
    & $w ('## Errors and warnings, last {0} days' -f $ErrorDays)
    & $w ''
    if ($errors.Count -eq 0) {
        & $w 'None logged.'
    } else {
        & $w 'Grouped by normalized message shape; ids, numbers, paths and IPs are replaced with placeholders so repeats collapse.'
        & $w ''
        foreach ($g in $errors) {
            & $w ('### [{0}] {1} x{2}' -f $g.Level, $g.Component, $g.Count)
            & $w ''
            & $w ('- shape: `{0}`' -f $g.Shape)
            & $w ('- stream: {0}, first {1}, last {2}' -f $g.Stream, $g.FirstSeen, $g.LastSeen)
            & $w '- example:'
            & $w ''
            & $w '```'
            & $w $g.Example
            & $w '```'
            & $w ''
        }
    }

    & $w '## Questions this bundle cannot answer'
    & $w ''
    & $w '- Whether a Failed result reflects a genuinely bad backup or an environmental cause'
    & $w '  (no application group is configured by default, so an AD/DNS-dependent application'
    & $w '  test can fail for reasons unrelated to backup integrity).'
    & $w '- What happened inside the guest OS: only Veeam''s own step log is captured.'
    & $w '- Anything from before the log retention window, or beyond the exported run limit.'
    & $w ''
    return $sb.ToString()
}

function Add-SbaZipString {
    param(
        [Parameter(Mandatory)]$Zip,
        [Parameter(Mandatory)][string]$EntryName,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content
    )
    $entry  = $Zip.CreateEntry($EntryName, [System.IO.Compression.CompressionLevel]::Optimal)
    $stream = $entry.Open()
    try {
        $writer = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding($false)))
        try { $writer.Write($Content) } finally { $writer.Dispose() }
    } finally { try { $stream.Dispose() } catch {} }
    return [System.Text.Encoding]::UTF8.GetByteCount($Content)
}

function Get-SbaTruncatedLog {
    <#
    .SYNOPSIS
        A log file capped in size, keeping the head, the tail, and every ERROR.
    .DESCRIPTION
        Stallwatch puts a whole 25 MB log into the zip verbatim, which is both
        unwieldy and useless to read. Here a large file is reduced to its
        beginning (startup context), its end (what happened last), and every
        ERROR/WARN line in between -- the parts anyone actually reads -- with an
        explicit marker saying what was removed, so nothing is silently lost.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MaxBytes = 2MB,
        [int]$HeadLines = 300,
        [int]$TailLines = 2000
    )
    $size = 0
    try { $size = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length } catch { return '' }

    $read = {
        $lines = New-Object System.Collections.Generic.List[string]
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
            try { while (-not $sr.EndOfStream) { [void]$lines.Add($sr.ReadLine()) } } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        return $lines
    }
    $all = & $read
    if ($size -le $MaxBytes) { return ($all -join "`r`n") }

    $head = @($all | Select-Object -First $HeadLines)
    $tail = @($all | Select-Object -Last $TailLines)
    $middleProblems = New-Object System.Collections.Generic.List[string]
    for ($i = $HeadLines; $i -lt ($all.Count - $TailLines); $i++) {
        $ln = $all[$i]
        if ($ln -match '\[(ERROR|WARN )\]') { [void]$middleProblems.Add($ln) }
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine(('### SureBackupAutomation: this log was {0} and has been reduced for the bundle.' -f (Format-SbaBytes $size)))
    [void]$sb.AppendLine(('### Kept: first {0} lines, last {1} lines, and all {2} ERROR/WARN lines in between.' -f $head.Count, $tail.Count, $middleProblems.Count))
    [void]$sb.AppendLine('### Ask for the full file if you need the omitted INFO/DEBUG detail.')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(($head -join "`r`n"))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('### ---- {0} middle lines omitted; the {1} ERROR/WARN lines among them follow ----' -f `
        ($all.Count - $head.Count - $tail.Count), $middleProblems.Count))
    [void]$sb.AppendLine('')
    if ($middleProblems.Count) { [void]$sb.AppendLine(($middleProblems.ToArray() -join "`r`n")) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('### ---- end of omitted range; tail follows ----')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(($tail -join "`r`n"))
    return $sb.ToString()
}

function New-SbaDiagnosticBundle {
    <#
    .SYNOPSIS
        Builds the support zip.
    .DESCRIPTION
        Produced with System.IO.Compression.ZipFile rather than
        Compress-Archive: the .NET API normalises separators to '/', is faster
        on large logs, and allows streamed entries so the generated documents
        need no temp files.
    #>
    [CmdletBinding()]
    param(
        [string]$OutputPath,
        [bool]$IncludeDatabase = $true,
        [bool]$IncludeRunLogs  = $true,
        [bool]$RunHealthChecks = $true,
        [int]$MaxLogBytes = 2MB,
        [int]$ErrorDays = 7,
        [string]$CorrelationId
    )
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    if (-not $OutputPath) { $OutputPath = Join-Path $env:TEMP ('sba-diag-{0}.zip' -f $stamp) }

    $files      = New-Object System.Collections.Generic.List[object]
    $redactions = New-Object System.Collections.Generic.List[string]
    $excluded   = @('data\.secrets (credential store)', 'DPAPI blobs', 'bearer tokens')

    $health = $null
    if ($RunHealthChecks) {
        try { $health = Get-SbaHealthCheck -CorrelationId $CorrelationId } catch {}
    }

    if (Test-Path $OutputPath) { Remove-Item -LiteralPath $OutputPath -Force -ErrorAction SilentlyContinue }
    $zip = [System.IO.Compression.ZipFile]::Open($OutputPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        # --- logs -------------------------------------------------------
        $logDir = Get-SbaLogDir
        foreach ($f in @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
                            Sort-Object LastWriteTimeUtc -Descending)) {
            $content = Get-SbaTruncatedLog -Path $f.FullName -MaxBytes $MaxLogBytes
            $n = Add-SbaZipString -Zip $zip -EntryName ('logs/' + $f.Name) -Content $content
            [void]$files.Add([pscustomobject]@{ path = 'logs/' + $f.Name; bytes = $n })
        }

        # --- jsonl ------------------------------------------------------
        foreach ($stream in @('app','api','veeam')) {
            try {
                $jsonl = ConvertTo-SbaLogJsonl -Stream $stream
                if ($jsonl) {
                    $name = 'logs/{0}.jsonl' -f $stream
                    $n = Add-SbaZipString -Zip $zip -EntryName $name -Content $jsonl
                    [void]$files.Add([pscustomobject]@{ path = $name; bytes = $n })
                }
            } catch {}
        }

        # --- run logs ---------------------------------------------------
        if ($IncludeRunLogs) {
            $rl = Get-SbaRunlogDir
            foreach ($f in @(Get-ChildItem -LiteralPath $rl -File -ErrorAction SilentlyContinue |
                                Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 20)) {
                try {
                    $content = Get-SbaTruncatedLog -Path $f.FullName -MaxBytes 512KB
                    $n = Add-SbaZipString -Zip $zip -EntryName ('runlogs/' + $f.Name) -Content $content
                    [void]$files.Add([pscustomobject]@{ path = 'runlogs/' + $f.Name; bytes = $n })
                } catch {}
            }
        }

        # --- database ---------------------------------------------------
        if ($IncludeDatabase) {
            $export = Get-SbaDbExport
            foreach ($k in $export.Keys) {
                $name = 'db/{0}.json' -f $k
                $json = $export[$k] | ConvertTo-Json -Depth 8
                if ($null -eq $json) { $json = '[]' }
                $n = Add-SbaZipString -Zip $zip -EntryName $name -Content $json
                [void]$files.Add([pscustomobject]@{ path = $name; bytes = $n })
            }
            [void]$redactions.Add('db/settings.json (values whose key matched the sensitive-key pattern)')
            [void]$redactions.Add('db/app_user.json (password hash, salt and iteration count omitted)')
            [void]$redactions.Add('app_session (live session tokens; the table is never exported)')
        }

        # --- config -----------------------------------------------------
        $cfg = Get-SbaSanitizedConfig
        $n = Add-SbaZipString -Zip $zip -EntryName 'config.sanitized.json' -Content $cfg.Json
        [void]$files.Add([pscustomobject]@{ path = 'config.sanitized.json'; bytes = $n })
        foreach ($r in @($cfg.Redactions)) { [void]$redactions.Add('config.sanitized.json: ' + $r) }

        # --- environment ------------------------------------------------
        $n = Add-SbaZipString -Zip $zip -EntryName 'system-info.txt' -Content (Get-SbaSystemInfoDump)
        [void]$files.Add([pscustomobject]@{ path = 'system-info.txt'; bytes = $n })
        $n = Add-SbaZipString -Zip $zip -EntryName 'env/modules.txt' -Content (Get-SbaModuleSummary)
        [void]$files.Add([pscustomobject]@{ path = 'env/modules.txt'; bytes = $n })
        $n = Add-SbaZipString -Zip $zip -EntryName 'version.txt' -Content ((Get-SbaVersion) + "`r`n")
        [void]$files.Add([pscustomobject]@{ path = 'version.txt'; bytes = $n })

        if ($health) {
            $n = Add-SbaZipString -Zip $zip -EntryName 'health.json' -Content ($health | ConvertTo-Json -Depth 6)
            [void]$files.Add([pscustomobject]@{ path = 'health.json'; bytes = $n })
        }

        # --- generated documents ---------------------------------------
        $analysis = Get-SbaBundleAnalysis -Health $health -ErrorDays $ErrorDays
        $n = Add-SbaZipString -Zip $zip -EntryName 'ANALYSIS.md' -Content $analysis
        [void]$files.Add([pscustomobject]@{ path = 'ANALYSIS.md'; bytes = $n })

        # Manifest and README last, so they can describe everything above.
        # Both arrays keep their array identity even when empty: assigning from
        # an if-expression unwraps an empty array to $null and ConvertTo-Json
        # then emits null instead of [].
        $filesArray      = New-Object object[] 0
        $redactionsArray = New-Object object[] 0
        if ($files.Count)      { $filesArray      = $files.ToArray() }
        if ($redactions.Count) { $redactionsArray = $redactions.ToArray() }

        $manifest = [pscustomobject]@{
            bundleVersion = 1
            tool          = 'SureBackupAutomation'
            version       = Get-SbaVersion
            createdAt     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
            machine       = [pscustomobject]@{
                computerName = "$env:COMPUTERNAME"
                psVersion    = $PSVersionTable.PSVersion.ToString()
                psEdition    = "$($PSVersionTable.PSEdition)"
            }
            healthy    = $(if ($health) { $health.Healthy } else { $null })
            files      = $filesArray
            redactions = $redactionsArray
            excluded   = $excluded
            notes      = 'No credentials, bearer tokens or vCenter session ids are included. VM, lab, job and host names ARE included, because they are what makes diagnosis possible. Transfer through your normal support channel.'
        }
        $n = Add-SbaZipString -Zip $zip -EntryName 'manifest.json' -Content ($manifest | ConvertTo-Json -Depth 8)
        [void]$files.Add([pscustomobject]@{ path = 'manifest.json'; bytes = $n })

        $readme = Get-SbaBundleReadme -Manifest $manifest
        [void](Add-SbaZipString -Zip $zip -EntryName 'README.md' -Content $readme)
    } finally {
        $zip.Dispose()
    }

    $bytes = (Get-Item -LiteralPath $OutputPath).Length
    Write-SbaLogInfo -Component 'Maint' -CorrelationId $CorrelationId -Message 'Diagnostic bundle created' `
        -Context @{ path = $OutputPath; bytes = $bytes; files = $files.Count; redactions = $redactions.Count }

    return [pscustomobject]@{
        Path       = $OutputPath
        Bytes      = $bytes
        FileCount  = $files.Count
        Redactions = $redactions.ToArray()
        Healthy    = $(if ($health) { $health.Healthy } else { $null })
    }
}

function Invoke-SbaCleanup {
    <#
    .SYNOPSIS
        Retention sweep for logs, run logs and old run history.
    #>
    [CmdletBinding()]
    param(
        [int]$LogRetentionDays    = 30,
        [int]$RunlogRetentionDays = 14,
        [switch]$DryRun,
        [string]$CorrelationId
    )
    $deleted = New-Object System.Collections.Generic.List[object]
    $freed   = [int64]0

    # An archive is '<stream>-YYYYMMDD-HHMMSS.log' and the timestamp is what
    # identifies it. The filter used to be '*-*.log', which also matches the
    # ACTIVE api-trace.log and veeam-trace.log -- their stream names simply
    # contain a hyphen. Harmless while this only ran when an operator pressed
    # a button; not harmless now that the runner sweeps nightly, because a
    # tool that has been silent for thirty days would have its live trace logs
    # deleted at exactly the moment somebody is working out why nothing ran.
    $archive = '-\d{8}-\d{6}\.log$'
    $cut = (Get-Date).AddDays(-$LogRetentionDays)
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-SbaLogDir) -Filter '*-*.log' -File -ErrorAction SilentlyContinue)) {
        if ($f.Name -notmatch $archive) { continue }
        if ($f.LastWriteTime -ge $cut) { continue }
        [void]$deleted.Add([pscustomobject]@{ Category = 'log'; Path = $f.FullName; Bytes = $f.Length })
        $freed += $f.Length
        if (-not $DryRun) { try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch {} }
    }

    $cut = (Get-Date).AddDays(-$RunlogRetentionDays)
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-SbaRunlogDir) -File -ErrorAction SilentlyContinue)) {
        if ($f.LastWriteTime -ge $cut) { continue }
        [void]$deleted.Add([pscustomobject]@{ Category = 'runlog'; Path = $f.FullName; Bytes = $f.Length })
        $freed += $f.Length
        if (-not $DryRun) { try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue } catch {} }
    }

    # The audit log, by age: two years by default (audit.retentionDays).
    try {
        $keepAudit = [int](Get-SbaSetting -Key 'audit.retentionDays')
        if ($keepAudit -gt 0 -and -not $DryRun) {
            [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM audit_log WHERE at_utc < @c;' `
                -Params @{ c = [DateTime]::UtcNow.AddDays(-$keepAudit).ToString('yyyy-MM-dd') })
        }
    } catch {}

    # Run history is the tool's product, so it is trimmed by age only, far
    # beyond any reporting window (history.retentionDays, two years). It was
    # trimmed by count (500 runs) until 16/10/2026: every Verify now is a run
    # of its own, and the development server made 106 runs in one month, so a
    # busy site would have lost its history after four or five months -- well
    # inside the twelve months a compliance report looks back over.
    $trimmed = 0
    $keepRuns = 0
    try { $keepRuns = [int](Get-SbaSetting -Key 'history.retentionDays') } catch {}
    if ($keepRuns -gt 0) {
        $runCut = [DateTime]::UtcNow.AddDays(-$keepRuns).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        if (-not $DryRun) {
            $trimmed = Invoke-SbaDbNonQuery -Sql 'DELETE FROM run WHERE started_utc < @c;' -Params @{ c = $runCut }
            [void](Invoke-SbaDbNonQuery -Sql "DELETE FROM sandbox WHERE status IN ('stopped','failed') AND created_utc < @c;" -Params @{ c = $runCut })
        } else {
            $trimmed = [int](Get-SbaOrElse (Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM run WHERE started_utc < @c;' -Params @{ c = $runCut }) 0)
        }
    }

    # The pictures of the lab copies (24/11/2026): what the settings keep,
    # and no file that no verification names any more.
    if (-not $DryRun) { try { [void](Invoke-SbaScreenRetention -CorrelationId $CorrelationId) } catch {} }

    Write-SbaLogInfo -Component 'Maint' -CorrelationId $CorrelationId -Message 'Cleanup finished' `
        -Context @{ dryRun = [bool]$DryRun; files = $deleted.Count; freedBytes = $freed; runsTrimmed = $trimmed }

    return [pscustomobject]@{
        DryRun      = [bool]$DryRun
        Deleted     = $deleted.ToArray()
        FreedBytes  = $freed
        RunsTrimmed = $trimmed
    }
}

# Where the copies go, and the files that are copies: sba-YYYYMMDD-HHmmss.db
# (sba-YYYYMMDD.db before 16/10/2026), newest first by when it was written --
# by name the two forms would not sort together.
function Get-SbaBackupDir {
    $dir = [string](Get-SbaSetting -Key 'backup.directory')
    if (-not $dir) { $dir = Join-Path (Get-SbaDataDir) 'backups' }
    return $dir
}
function Get-SbaBackupFiles {
    param([string]$Dir = (Get-SbaBackupDir))
    return @(Get-ChildItem -LiteralPath $Dir -Filter 'sba-*.db' -File -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '^sba-\d{8}(-\d{6})?\.db$' } | Sort-Object LastWriteTimeUtc -Descending)
}

function Backup-SbaDatabase {
    <#
    .SYNOPSIS
        Writes a copy of the database to backup.directory (default
        data\backups) and keeps the newest backup.keep copies.
    .DESCRIPTION
        VACUUM INTO writes a consistent, compacted copy while the console and
        a run keep using the live file: a plain file copy of a WAL database
        can miss the writes still in sba.db-wal. Everything the tool knows --
        the verification history the compliance reports are built from, the
        users, the settings -- is in that one file.
    #>
    [CmdletBinding()]
    param([string]$By, [string]$CorrelationId)
    $dir = Get-SbaBackupDir
    $keep = 7
    try { $keep = [Math]::Max(1, [int](Get-SbaSetting -Key 'backup.keep')) } catch {}
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $target = Join-Path $dir ('sba-{0}.db' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $tmp = $target + '.partial'
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    try {
        [void](Invoke-SbaDbNonQuery -Sql ('VACUUM INTO ''{0}'';' -f $tmp.Replace("'", "''")))
        Move-Item -LiteralPath $tmp -Destination $target -Force
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw
    }
    $removed = 0
    foreach ($old in @(Get-SbaBackupFiles -Dir $dir | Select-Object -Skip $keep)) {
        try { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction Stop; $removed++ } catch {}
    }
    $bytes = (Get-Item -LiteralPath $target).Length
    Write-SbaLogInfo -Component 'Maint' -CorrelationId $CorrelationId -Message 'Database backed up' `
        -Context @{ path = $target; bytes = $bytes; removed = $removed; by = $(if ($By) { $By } else { 'schedule' }) }
    return [pscustomobject]@{ Path = $target; Bytes = $bytes; Removed = $removed }
}

function Invoke-SbaDatabaseBackupIfDue {
    <#
    .SYNOPSIS
        The daily copy, at backup.time (local, HH:mm), once a day.
    .DESCRIPTION
        Called from the background inventory task, which runs every five
        minutes as SYSTEM whether or not the console is open or a run is
        due -- so a day with no run still gets its copy. Taken at most once a
        day (backup.lastScheduledDate); a copy taken by hand does not count,
        and a failure is retried on the next call.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $at = [string](Get-SbaSetting -Key 'backup.time')
    if ($at -notmatch '^([01]?\d|2[0-3]):([0-5]\d)$') { $at = '02:00' }
    $now = Get-Date
    $h, $m = $at.Split(':')
    if ($now -lt $now.Date.AddHours([int]$h).AddMinutes([int]$m)) { return $false }
    $today = $now.ToString('yyyy-MM-dd')
    if ([string](Get-SbaSetting -Key 'backup.lastScheduledDate') -eq $today) { return $false }
    [void](Backup-SbaDatabase -CorrelationId $CorrelationId)
    Set-SbaSetting -Key 'backup.lastScheduledDate' -Value $today
    return $true
}

# endregion
