#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Veeam -------------------------------------------------------------
#
# Veeam PowerShell wrapper: virtual labs, SureBackup jobs, sessions, per-VM
# results and step logs.
#
# Everything here exists because REST cannot do it. Verified on VBR 13.0.2.29:
# the spec has 0 occurrences of VirtualLab or ApplicationGroup, 'SureBackup' is
# not a valid EJobType (HTTP 400), and SureBackup sessions do not surface at all
# (?typeFilter=SureBackup returns total:0 while Get-VBRSureBackupSession
# returns 50 real sessions). So this is the only route.
#
# v13 cmdlet family: *VBRSureBackup* / *VBRVirtualLab* / *VBRApplicationGroup*.
# The legacy *VSB* cmdlets still resolve as names but throw at runtime ("This
# cmdlet is no longer supported. Use Get-VBRSureBackupJob instead"), and
# Add-VSBViJob never existed. Nothing here touches them.
#
# Requires pwsh 7 -- Veeam.Backup.PowerShell 13's manifest demands 7.0+.
#
# Property-vs-parameter traps in this API, all confirmed by inspection:
#   .ScriptOptions            <- set with -TestScript
#   .IsExcluded               <- set with -Exclude
#   .VMHeartBeatCheckEnabled  <- set with -EnableVMHeartbeatCheck  (capital B)
#   .VMPingCheckEnabled       <- set with -EnableVMPingCheck
#   .WindowsFirewallDisabled  <- set with -DisableWindowsFirewall
# Job objects expose nested objects, not ids, and every property is {get;} --
# mutation only through Set-VBRSureBackupJob.
#
# Two more cmdlets that resolve but throw on v13, both discovered the hard way:
#   Set-VBRViSureBackupJob  -> "use Set-VBRSureBackupJob instead"
#   the whole *VSB* family  -> "no longer supported"
# Neither is caught by Get-Command, so the only safe check is invoking it.

# Veeam's cmdlets warn about things that have nothing to do with
# verification -- an expired cloud-provider licence, unset SNMP settings --
# on almost every call, and a run now writes a group and a job per machine.
# Invoke-SbaVeeamCall captures them to the log instead; this is what stops
# them reaching the console, and it has to live at module scope because that
# is the only scope on the chain of every scriptblock defined in this file.
# Nothing here calls Write-Warning itself, so nothing of ours is hidden.
$script:WarningPreference = 'SilentlyContinue'

# Set once the cmdlets in this process are known to reach a backup server, so
# the probe below runs at most once per process rather than before every call.
$script:SbaVeeamConnected = $false

function Assert-SbaVeeamReady {
    <#
    .SYNOPSIS
        Ensures the Veeam module is importable AND actually talking to a
        backup server.
    .DESCRIPTION
        Importing the module is only half of it. On the backup server the
        cmdlets reach the local service with no connection step -- measured on
        VBR-01, Get-VBRServerSession returns nothing at all and
        Get-VBRVirtualLab still answers. On a machine that only has the
        CONSOLE, the same cmdlets fail with "Failed to connect to Identity
        service" until Connect-VBRServer has been called, and the tool never
        called it. Measured 2026-09-14 on a jump host: module imported, both
        REST APIs green, every Veeam cmdlet failing.

        So: probe first, connect only if the probe fails. The probe is
        Get-VBRVirtualLab because it is the first thing the tool asks for
        anyway and it is cheap (the slow call is the per-lab configuration
        read, not this). On the backup server the probe succeeds and nothing
        else happens, which is why this cannot disturb the topology that
        already works.

        The connection uses the VBR credentials already configured for REST --
        there is no second set to ask for, and a console machine that can
        reach 9419 is expected to reach 9392/9401 as well. When it cannot, the
        error says so rather than repeating Veeam's sentence about identity.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)

    if (-not (Get-Module -Name Veeam.Backup.PowerShell)) {
        $init = Initialize-SbaVeeamModule
        if (-not $init.Available) {
            throw ('Veeam.Backup.PowerShell is not available in this session: {0}' -f $init.Error)
        }
    }
    if ($script:SbaVeeamConnected) { return }

    try {
        [void](Get-VBRVirtualLab -ErrorAction Stop)
        $script:SbaVeeamConnected = $true
        return
    } catch {
        $probeError = $_.Exception.Message
    }

    # Always localhost -- see ConvertTo-SbaLocalVbrUrl. There is no "which
    # server" question left to get wrong here, and no case where this is empty.
    $server = Get-SbaVbrHostName

    $user = ''
    try { $user = [string](Import-SbaConfig).vbr.username } catch {}
    $pass = Get-SbaSecret -Name 'vbr.password'
    if (-not $user -or -not $pass) {
        # Note the parentheses around the whole concatenation: -f binds tighter
        # than +, so without them it formats only the last fragment and every
        # placeholder in the earlier ones ships to the operator as literal {0}.
        throw (('The Veeam cmdlets cannot reach the backup service on this machine ({0}). Connecting ' +
                'needs the VBR username and password from Settings > Connections, and they are not ' +
                'both stored.') -f $probeError)
    }

    Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
        -Message 'Veeam cmdlets have no backup server; connecting explicitly' `
        -Context @{ server = $server; probeError = $probeError }

    try {
        $cred = New-Object System.Management.Automation.PSCredential(
                    $user, (ConvertTo-SecureString $pass -AsPlainText -Force))
        Connect-VBRServer -Server $server -Credential $cred -ErrorAction Stop
        [void](Get-VBRVirtualLab -ErrorAction Stop)
        $script:SbaVeeamConnected = $true
        Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'Connected to the backup server' -Context @{ server = $server; user = $user }
    } catch {
        # Both branches say the same thing in the end -- this is not the backup
        # server -- but they get there differently and the operator needs to
        # know which.
        #
        # "Failed to connect to Identity service" means the console found a VBR
        # somewhere and could not authenticate to it. It is not a network
        # problem, and sending the operator to the firewall wastes their
        # evening: measured 2026-09-14 on a console-only machine with EVERY
        # port open and the gateway answering 200, VBR 13's identity client
        # keeps its own trusted-certificate list, finds it empty, and tries to
        # PROMPT for acceptance of the certificate. A headless process cannot
        # answer a prompt, and the acceptance is stored per Windows account, so
        # a scheduled task running as SYSTEM would never have it. Writing the
        # certificate into the Windows store does not help; Veeam does not read
        # it back from anywhere reachable that way.
        #
        # Anything else is the plainer case: nothing is listening locally.
        $hint = if ([string]$_.Exception.Message -match 'Identity service') {
            'This is a certificate-trust problem, not a network one, and it means this machine has ' +
            'the VBR console but is not the backup server. VBR 13 requires its certificate to have ' +
            'been accepted interactively by the Windows account running this tool, which a ' +
            'background process cannot do. Install SureBackupAutomation on the backup server itself.'
        } else {
            'SureBackupAutomation runs on the backup server, because virtual labs, application ' +
            'groups and SureBackup jobs exist only in the local Veeam cmdlets. Check that the Veeam ' +
            'Backup Service is running here -- and that this is the backup server.'
        }
        throw (('Cannot reach the Veeam backup service on this machine. {0} Veeam said: {1}') -f `
               $hint, $_.Exception.Message)
    }
}

function Test-SbaVeeamSessionBroken {
    <#
    .SYNOPSIS
        True when a Veeam error says this process's connection is gone, not
        that the request itself was refused.
    .DESCRIPTION
        Customer bundle 04/12/2026 (VBR 13.1.2): from one moment on, every
        cmdlet in a process failed with "The request failed due to an internal
        error." in 1-2 ms -- too fast to have reached the backup service -- and
        went on failing for hours, while a new process worked at once. Two runs
        waited out their 240 minutes that way and the console process stayed
        broken for a week. "Remote connection was terminated" is the same state
        after an explicit disconnect (measured here, VBR 13.1.0).
    #>
    param([string]$Message)
    if (-not $Message) { return $false }
    return ($Message -match 'request failed due to an internal error|Remote connection was terminated')
}

# When the connection was last re-made, and what that did (health check).
$script:SbaVeeamReconnectAt = [datetime]::MinValue
$script:SbaVeeamReconnect   = $null

function Reset-SbaVeeamConnection {
    <#
    .SYNOPSIS
        Drops this process's Veeam connection and makes a new one. $true when
        the cmdlets answer again.
    .DESCRIPTION
        Disconnect-VBRServer, then Connect-VBRServer to the local server as the
        account running this process -- measured on VBR 13.1.0: after that the
        next call answers in milliseconds. If that is refused, the stored VBR
        credentials, as Assert-SbaVeeamReady uses them. At most once a minute,
        so a broken connection under a busy loop is not hammered.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId, [string]$Reason)
    $now = Get-Date
    if (($now - $script:SbaVeeamReconnectAt).TotalSeconds -lt 60) { return $false }
    $script:SbaVeeamReconnectAt = $now
    # $script:SbaVeeamConnected is left as it is: it records that the first
    # connection was made (Assert-SbaVeeamReady). Cleared, every call with
    # -AllowFailure would throw from Assert instead of returning nothing.
    $server = Get-SbaVbrHostName
    $how = $null; $err = $null
    try { Disconnect-VBRServer -ErrorAction Stop } catch {}
    try {
        Connect-VBRServer -Server $server -ErrorAction Stop
        [void](Get-VBRVirtualLab -ErrorAction Stop)
        $how = 'current account'
    } catch {
        $err = $_.Exception.Message
        try {
            $user = ''
            try { $user = [string](Import-SbaConfig).vbr.username } catch {}
            $pass = Get-SbaSecret -Name 'vbr.password'
            if ($user -and $pass) {
                try { Disconnect-VBRServer -ErrorAction Stop } catch {}
                $cred = New-Object System.Management.Automation.PSCredential($user, (ConvertTo-SecureString $pass -AsPlainText -Force))
                Connect-VBRServer -Server $server -Credential $cred -ErrorAction Stop
                [void](Get-VBRVirtualLab -ErrorAction Stop)
                $how = 'stored credentials'
            }
        } catch { $err = $_.Exception.Message }
    }
    $ok = [bool]$how
    $script:SbaVeeamReconnect = [pscustomobject]@{ AtUtc = $now.ToUniversalTime(); Ok = $ok; Reason = $Reason; Error = $(if ($ok) { $null } else { $err }) }
    if ($ok) {
        Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'The Veeam connection of this process had broken; connected again' `
            -Context @{ server = $server; how = $how; reason = $Reason }
    } else {
        Write-SbaLogError -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'The Veeam connection of this process is broken and could not be made again' `
            -Context @{ server = $server; reason = $Reason; error = $err }
    }
    return $ok
}

function Get-SbaVeeamReconnectState {
    <# The last reconnect of this process, or $null when there was none. #>
    return $script:SbaVeeamReconnect
}

function Get-SbaVbrHostName {
    <#
    .SYNOPSIS
        The backup server's host name. Always localhost.
    .DESCRIPTION
        Read from the configured REST base URL rather than hard-coded, so there
        is still exactly one place the endpoint is decided -- but that URL is
        normalised to localhost on load and on save (ConvertTo-SbaLocalVbrUrl),
        so in practice this is a constant. It stays a function because callers
        put the value in messages, and because falling back to a literal here
        is what keeps a damaged config from producing an empty server name
        somewhere further down.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $u = ''
    try { $u = [string](Import-SbaConfig).vbr.baseUrl } catch {}
    if ($u) {
        try {
            $h = ([Uri]$u).Host
            if ($h) { return $h }
        } catch { }
    }
    return 'localhost'
}

# The Veeam notices already written today (Invoke-SbaVeeamCall).
$script:SbaVeeamWarnSeen = New-Object 'System.Collections.Generic.HashSet[string]'

function Invoke-SbaVeeamCall {
    <#
    .SYNOPSIS
        Runs a Veeam cmdlet scriptblock with timing, tracing and error capture.
    .DESCRIPTION
        Every SureBackup operation goes through here so the veeam trace stream
        gets a complete record of what was invoked, with which arguments, how
        long it took and what it returned. These are the calls that fail in
        customer environments and they are invisible to REST, so the trace is
        the only forensic evidence available after the fact.

        Veeam's own warnings are captured to that trace rather than left to
        reach the console. On this server every job or group write emits the
        same three -- an expired cloud-provider licence, then SNMP settings
        twice -- none of which concerns verification, and a run that writes a
        group per machine repeats all three for every machine. Nothing is
        lost, and the operator's run output stays about the run.

        Two details make the suppression actually work. A scriptblock runs in
        a child of the scope it was DEFINED in, so a preference set on this
        function's locals would never reach it; $script:WarningPreference at
        the top of this file does, because every caller lives here and the
        module scope is on that chain. And -WarningAction on Invoke-Command
        captures without silencing -- so the preference does the silencing
        and -WarningVariable does the capturing.

        Errors are untouched: only the warning stream is intercepted.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Cmdlet,
        [Parameter(Mandatory)][scriptblock]$Action,
        [hashtable]$Parameters,
        [string]$CorrelationId,
        [switch]$AllowFailure
    )
    Assert-SbaVeeamReady -CorrelationId $CorrelationId
    # A run preparing its labs can spend a quarter of an hour in here before
    # its first poll; each call is a sign of life (nothing outside a run).
    try { Update-SbaRunHeartbeat } catch {}
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $warned = $null
    try {
        $result = Invoke-Command -ScriptBlock $Action -WarningVariable warned
        $sw.Stop()
        try { Update-SbaRunHeartbeat } catch {}
        foreach ($w in @($warned)) {
            if (-not $w) { continue }
            # Once a day per cmdlet and wording (24/11/2026): the same notice
            # on every call -- Get-VBRJob's "no longer supported for Backup
            # Copy jobs", "Specify SNMP settings" -- was over a thousand lines
            # a month and buried everything else. It still says what it said.
            $wk = '{0}|{1}|{2}' -f (Get-Date).ToString('yyyy-MM-dd'), $Cmdlet, [string]$w
            if ($script:SbaVeeamWarnSeen.Contains($wk)) { continue }
            [void]$script:SbaVeeamWarnSeen.Add($wk)
            Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'Veeam cmdlet warning' -Context @{ cmdlet = $Cmdlet; warning = [string]$w }
        }
        $desc = if ($null -eq $result) { 'null' }
                elseif ($result -is [System.Array]) { ('{0}[{1}]' -f $result.GetType().Name, $result.Count) }
                else { $result.GetType().Name }
        Write-SbaVeeamTrace -Cmdlet $Cmdlet -Parameters $Parameters -Result $desc `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId
        return $result
    } catch {
        $sw.Stop()
        $failure = $_
        Write-SbaVeeamTrace -Cmdlet $Cmdlet -Parameters $Parameters `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
            -ErrorMessage $failure.Exception.Message
        # A broken connection (Test-SbaVeeamSessionBroken): make it again, and
        # ask once more -- but only a read. A write that failed this way may
        # or may not have reached Veeam; it is left to its caller, and the
        # next call finds the connection made again.
        if (Test-SbaVeeamSessionBroken -Message $failure.Exception.Message) {
            $again = Reset-SbaVeeamConnection -CorrelationId $CorrelationId -Reason ('{0}: {1}' -f $Cmdlet, $failure.Exception.Message)
            if ($again -and (Test-SbaVeeamReadCall -Cmdlet $Cmdlet)) {
                $sw.Restart()
                try {
                    $result = Invoke-Command -ScriptBlock $Action -WarningVariable warned
                    $sw.Stop()
                    Write-SbaVeeamTrace -Cmdlet $Cmdlet -Parameters $Parameters -Result 'answered after reconnecting' `
                        -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId
                    return $result
                } catch {
                    $sw.Stop()
                    $failure = $_
                    Write-SbaVeeamTrace -Cmdlet $Cmdlet -Parameters $Parameters `
                        -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
                        -ErrorMessage ('after reconnecting: ' + $failure.Exception.Message)
                }
            }
        }
        if ($AllowFailure) { return $null }
        throw $failure
    }
}

function Test-SbaVeeamReadCall {
    <#
    .SYNOPSIS
        True for a Veeam call that only reads, so asking twice changes nothing.
    .DESCRIPTION
        By the name given to Invoke-SbaVeeamCall: Get-* and Find-* cmdlets,
        and the internal readers (CBackupSession::Get, SDefaultMountServer-
        Helper::FindDefault*). Anything else -- Add-, Set-, Start-, Stop-,
        Remove- -- is a write.
    #>
    param([string]$Cmdlet)
    return ([string]$Cmdlet -match '^(Get|Find)-|::(Get|Find)')
}

# region Virtual labs ----------------------------------------------------------

function Get-SbaVeeamLabs {
    <#
    .SYNOPSIS
        Virtual labs with their full configuration.
    .DESCRIPTION
        Get-VBRVirtualLab returns only 6 properties (Id, IdOnHost, Name,
        Description, Platform, Server), so the datastore, proxy appliance and
        networking come from Get-VBRViVirtualLabConfiguration.

        That cmdlet has NO -VirtualLab parameter -- only -Id / -Name / no args.
        Passing -VirtualLab errors out.

        The cache datastore is the constraint that matters for placement: lab
        redo logs land there, and the two labs here differ sharply (254 GB vs
        699 GB free), so it is a real placement input rather than a formality.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)

    $labs = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRVirtualLab' -CorrelationId $CorrelationId -Action {
        Get-VBRVirtualLab
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($l in @($labs)) {
        # The message matters, not just the failure: a lab whose ESXi host has
        # been removed from VBR answers "Host with id '...' was not found", and
        # that sentence is the only thing that tells an operator the lab is a
        # leftover rather than a lab with a problem. -AllowFailure would
        # discard it, so the throw is caught here instead -- the trace entry is
        # written either way, inside Invoke-SbaVeeamCall.
        $cfg      = $null
        $cfgError = $null
        try {
            $cfg = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRViVirtualLabConfiguration' `
                        -Parameters @{ Id = $l.Id } -CorrelationId $CorrelationId -Action {
                Get-VBRViVirtualLabConfiguration -Id $l.Id
            }
        } catch {
            $cfgError = $_.Exception.Message
        }

        $cacheDs   = $null
        $labType   = $null
        $proxyName = $null
        $masq      = $null
        $nets      = New-Object System.Collections.Generic.List[object]
        $rpName    = $null
        $esxiHost  = $null
        try { $esxiHost = [string]$l.Server.Name } catch {}
        if ($cfg) {
            try { $cacheDs   = [string]$cfg.CacheDatastore.Name } catch {}
            try { $labType   = [string]$cfg.Type } catch {}
            try { $proxyName = [string]$cfg.ProxyAppliance.Name } catch {}
            try { $rpName    = [string]$cfg.DesignatedResourcePoolName } catch {}
            # Every isolated network, not the first: an advanced lab maps one
            # per production network, and keeping only [0] hid the rest.
            # Each option carries its mapping rule (production -> isolated,
            # VLAN) and its addressing (gateway, masquerade, DHCP).
            try {
                foreach ($o in @($cfg.NetworkOptions)) {
                    if (-not $o) { continue }
                    $rule = $null; try { $rule = $o.NetworkMappingRule } catch {}
                    [void]$nets.Add([pscustomobject]@{
                        Production = [string]$(if ($rule) { $rule.ProductionNetwork } else { '' })
                        Isolated   = [string]$(if ($rule) { $rule.IsolatedNetworkName } else { '' })
                        Vlan       = $(if ($rule -and $rule.VLANID) { [int]$rule.VLANID } else { 0 })
                        Gateway    = [string]$o.IPAddress
                        Mask       = [string]$o.SubnetMask
                        Masquerade = [string]$o.MasqueradeIPAddress
                        Dhcp       = [bool]$o.DHCPEnabled
                    })
                }
                if ($nets.Count -gt 0) { $masq = [string]$nets[0].Masquerade }
            } catch {}
        }

        [void]$out.Add([pscustomobject]@{
            Id             = [string]$l.Id
            Name           = [string]$l.Name
            Description    = [string]$l.Description
            Platform       = [string]$l.Platform
            EsxiHost       = $esxiHost
            LabType        = $labType
            CacheDatastore = $cacheDs
            ProxyAppliance = $proxyName
            MasqueradeNet  = $masq
            Networks       = $nets.ToArray()
            ResourcePool   = $rpName
            ConfigError    = $cfgError
        })
    }
    return $out.ToArray()
}

function ConvertTo-SbaVeeamLabNetworkList {
    # Internal: a lab configuration's mapping in the shape networks_json keeps.
    param($Config)
    $nets = New-Object System.Collections.Generic.List[object]
    foreach ($o in @($Config.NetworkOptions)) {
        if (-not $o) { continue }
        $rule = $null; try { $rule = $o.NetworkMappingRule } catch {}
        [void]$nets.Add([pscustomobject]@{
            Production = [string]$(if ($rule) { $rule.ProductionNetwork } else { '' })
            Isolated   = [string]$(if ($rule) { $rule.IsolatedNetworkName } else { '' })
            Vlan       = $(if ($rule -and $rule.VLANID) { [int]$rule.VLANID } else { 0 })
            Gateway    = [string]$o.IPAddress
            Mask       = [string]$o.SubnetMask
            Masquerade = [string]$o.MasqueradeIPAddress
            Dhcp       = [bool]$o.DHCPEnabled
        })
    }
    return $nets.ToArray()
}

function Get-SbaVeeamLabSharedJobs {
    <#
    .SYNOPSIS
        Per lab name (lower case), the SureBackup jobs using it that this tool
        did not create. $null when the jobs could not be read.
    .DESCRIPTION
        Every advanced lab in service is re-mapped for each machine; these are
        only for the warning on its bench, because somebody's own SureBackup
        job on the same lab finds its networks changed under it.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $jobs = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -CorrelationId $CorrelationId -AllowFailure -Action { Get-VBRSureBackupJob }
    if ($null -eq $jobs) { return $null }
    $out = @{}
    foreach ($j in @($jobs)) {
        if (-not $j) { continue }
        if (([string]$j.Description).StartsWith('Managed by SureBackupAutomation')) { continue }
        # This tool's own sandbox job is not somebody else's use of the lab.
        if (([string]$j.Description).StartsWith('Sandbox managed by SureBackupAutomation')) { continue }
        $lab = ''
        try { $lab = [string]$j.VirtualLab.Name } catch {}
        if (-not $lab) { continue }
        $k = $lab.ToLowerInvariant()
        if (-not $out.ContainsKey($k)) { $out[$k] = New-Object System.Collections.Generic.List[string] }
        [void]$out[$k].Add([string]$j.Name)
    }
    return $out
}

# Written into a dynamic lab's description in the Veeam console, with the
# first re-mapping (the same Set-VBRViVirtualLab call: a description edit of
# its own would reconfigure the lab and cost another two minutes).
$script:SbaDynamicLabNote = 'Used by SureBackupAutomation: the network mapping of this lab is rewritten before each machine is verified. Do not use this lab for other SureBackup jobs and do not change its networks by hand.'

function Set-SbaVeeamLabNetworks {
    <#
    .SYNOPSIS
        Rewrites a lab's network mapping and returns the mapping Veeam holds
        afterwards, read back -- the caller compares, nothing is assumed.
    .DESCRIPTION
        Each detail below was found the hard way on VBR-01 01/10/2026:
          - Set-VBRViVirtualLab wants the CONFIGURATION object
            (Get-VBRViVirtualLabConfiguration), not a VBRVirtualLab.
          - Without -Type it runs for about 100 s, raises nothing and changes
            nothing. The lab's own type is passed every time.
          - The existing rules and options are modified in place with
            Set-VBRViNetworkMappingRule / Set-VBRViVirtualLabNetworkOptions;
            only networks beyond the existing count are created new.
          - A masquerade network must match its mask, or Veeam refuses it.
          - While a SureBackup job uses the lab Veeam refuses at once with
            "Failed to Unlock. VLabId: ..." and changes nothing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Networks,
        [Parameter(Mandatory)][string]$VbrLabId,
        # Static IP mapping (a sandbox's access addresses): each item has
        # Production (the machine's production network), IsolatedIp (its own
        # address, kept inside the lab) and AccessIp (a free production
        # address the proxy appliance answers on and forwards to it).
        [object[]]$StaticMappings = @(),
        # Remove every static mapping (the sandbox that asked for them stopped).
        [switch]$ClearStaticMappings,
        [string]$CorrelationId
    )
    $cfg = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRViVirtualLabConfiguration' -Parameters @{ Id = $VbrLabId } `
                -CorrelationId $CorrelationId -Action { Get-VBRViVirtualLabConfiguration -Id $VbrLabId }
    if (-not $cfg) { throw 'The virtual lab could not be read from Veeam.' }
    $server = $cfg.Server
    $infos  = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRViServerNetworkInfo' -Parameters @{ Server = [string]$server.Name } `
                -CorrelationId $CorrelationId -Action { Get-VBRViServerNetworkInfo -Server $server })
    $maps = @($cfg.NetworkMapping)
    $opts = @($cfg.NetworkOptions)

    $rules = New-Object System.Collections.Generic.List[object]
    $options = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $Networks.Count; $i++) {
        $n = $Networks[$i]
        $prod = @($infos | Where-Object { ([string]$_.NetworkName).ToLowerInvariant() -eq ([string]$n.Production).ToLowerInvariant() }) | Select-Object -First 1
        if (-not $prod) { throw ("Network '{0}' is not on the lab's host {1}, so the lab cannot map it." -f $n.Production, [string]$server.Name) }
        $rule = $(if ($i -lt $maps.Count -and $maps[$i]) {
            Set-VBRViNetworkMappingRule -NetworkMapping $maps[$i] -ProductionNetwork $prod -IsolatedNetworkName ([string]$n.Isolated) -VLANID ([int]$n.Vlan)
        } else {
            New-VBRViNetworkMappingRule -Server $server -ProductionNetwork $prod -IsolatedNetworkName ([string]$n.Isolated) -VLANID ([int]$n.Vlan)
        })
        $opt = $(if ($i -lt $opts.Count -and $opts[$i]) {
            Set-VBRViVirtualLabNetworkOptions -Options $opts[$i] -NetworkMappingRule $rule -IPAddress ([string]$n.Gateway) `
                -SubnetMask ([string]$n.Mask) -MasqueradeIPAddress ([string]$n.Masquerade) -EnableDHCP:([bool]$n.Dhcp)
        } else {
            New-VBRViVirtualLabNetworkOptions -NetworkMappingRule $rule -IPAddress ([string]$n.Gateway) `
                -SubnetMask ([string]$n.Mask) -MasqueradeIPAddress ([string]$n.Masquerade) -EnableDHCP:([bool]$n.Dhcp)
        })
        [void]$rules.Add($rule); [void]$options.Add($opt)
    }

    $type = $cfg.Type
    # The warning in the lab's description, added once in front of whatever
    # the operator wrote there.
    $desc = [string]$cfg.Description
    if (-not $desc.Contains($script:SbaDynamicLabNote)) { $desc = ($script:SbaDynamicLabNote + $(if ($desc) { ' ' + $desc } else { '' })) }
    $ipRules = New-Object System.Collections.Generic.List[object]
    foreach ($m in @($StaticMappings)) {
        if (-not $m) { continue }
        $prod = @($infos | Where-Object { ([string]$_.NetworkName).ToLowerInvariant() -eq ([string]$m.Production).ToLowerInvariant() }) | Select-Object -First 1
        if (-not $prod) { throw ("Network '{0}' is not on the lab's host {1}, so no access address can be mapped on it." -f $m.Production, [string]$server.Name) }
        [void]$ipRules.Add((New-VBRViVirtualLabIPMappingRule -ProductionNetwork $prod -IsolatedIPAddress ([string]$m.IsolatedIp) -AccessIPAddress ([string]$m.AccessIp) -Note ('SureBackupAutomation sandbox: ' + [string]$m.Note)))
    }
    # The static IP rules are always passed, never left to Veeam to keep. A
    # stopped sandbox leaves its rule in the lab (switched off, not removed),
    # and Veeam throws "Object reference not set to an instance of an object"
    # (VBRViMappingRuleConverter.Convert) on any rewrite whose mapping no
    # longer holds that rule's production network (measured 31/10/2026: the
    # lab moved from VM Network to my_distributed_port_group after a sandbox
    # on VM Network). This tool's own rules are dropped unless asked for
    # again; anyone else's are kept while their network stays mapped.
    $mapped = New-Object System.Collections.Generic.HashSet[string]
    foreach ($n in @($Networks)) { [void]$mapped.Add(([string]$n.Production).ToLowerInvariant()) }
    $kept = 0
    foreach ($r in @($cfg.IpMappingRule)) {
        if (-not $r -or ([string]$r.Note).StartsWith('SureBackupAutomation sandbox:')) { continue }
        if (-not $mapped.Contains(([string]$r.ProductionNetwork).ToLowerInvariant())) { continue }
        $prod = @($infos | Where-Object { ([string]$_.NetworkName).ToLowerInvariant() -eq ([string]$r.ProductionNetwork).ToLowerInvariant() }) | Select-Object -First 1
        if (-not $prod) { continue }
        [void]$ipRules.Add((New-VBRViVirtualLabIPMappingRule -ProductionNetwork $prod -IsolatedIPAddress ([string]$r.IsolatedIPAddress) -AccessIPAddress ([string]$r.AccessIPAddress) -Note ([string]$r.Note)))
        $kept++
    }
    $splat = @{ VirtualLab = $cfg; Type = $type; Description = $desc; NetworkMappingRule = $rules.ToArray(); NetworkOptions = $options.ToArray(); Force = $true
                IpMappingRule = [Veeam.Backup.PowerShell.Infos.VBRViVirtualLabIPMappingRule[]]@($ipRules.ToArray()) }
    if (@($StaticMappings | Where-Object { $_ }).Count) { $splat['EnableStaticIPMapping'] = $true }
    elseif ($ClearStaticMappings -or $ipRules.Count -eq 0) { $splat['EnableStaticIPMapping'] = $false }
    elseif ($kept) { $splat['EnableStaticIPMapping'] = [bool]$cfg.StaticIPMappingEnabled }
    try {
        [void](Invoke-SbaVeeamCall -Cmdlet 'Set-VBRViVirtualLab' `
                    -Parameters @{ VirtualLab = [string]$cfg.Name; Type = [string]$type; Networks = (@($Networks | ForEach-Object { '{0} -> {1} {2}/{3}' -f $_.Production, $_.Isolated, $_.Gateway, $_.Mask }) -join '; ')
                                   StaticMappings = (@($StaticMappings | ForEach-Object { '{0} {1} <- {2}' -f $_.Production, $_.IsolatedIp, $_.AccessIp }) -join '; '); ClearStatic = [bool]$ClearStaticMappings } `
                    -CorrelationId $CorrelationId -Action {
            Set-VBRViVirtualLab @splat
        })
    } catch {
        if ($_.Exception.Message -match 'Failed to Unlock') {
            throw 'The lab is in use by another SureBackup job, so its network mapping cannot be changed now.'
        }
        throw
    }

    $after = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRViVirtualLabConfiguration' -Parameters @{ Id = $VbrLabId } `
                -CorrelationId $CorrelationId -Action { Get-VBRViVirtualLabConfiguration -Id $VbrLabId }
    # The static mappings the lab holds afterwards, read back like the
    # networks, for the caller to compare.
    $script:SbaLastLabStatic = @(ConvertTo-SbaVeeamLabStaticList -Config $after)
    return @(ConvertTo-SbaVeeamLabNetworkList -Config $after)
}

$script:SbaLastLabStatic = @()

function Get-SbaVeeamLabSwitch {
    <#
    .SYNOPSIS
        A lab's type, the distributed switch of a multi-host lab, and the
        isolated networks it holds now (with their VLANs), read from Veeam.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VbrLabId, [string]$CorrelationId)
    $cfg = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRViVirtualLabConfiguration' -Parameters @{ Id = $VbrLabId } `
                -CorrelationId $CorrelationId -Action { Get-VBRViVirtualLabConfiguration -Id $VbrLabId }
    if (-not $cfg) { throw 'The virtual lab could not be read from Veeam.' }
    $dvs = ''
    try { $dvs = [string]$cfg.DVS.Name } catch {}
    return [pscustomobject]@{ Type = [string]$cfg.Type; Switch = $dvs; Networks = @(ConvertTo-SbaVeeamLabNetworkList -Config $cfg) }
}

function ConvertTo-SbaVeeamLabStaticList {
    # Internal: a lab configuration's static IP mapping rules, flattened.
    param($Config)
    $out = New-Object System.Collections.Generic.List[object]
    $on = $false; try { $on = [bool]$Config.StaticIPMappingEnabled } catch {}
    foreach ($r in @($(try { $Config.IpMappingRule } catch { @() }))) {
        if (-not $r) { continue }
        $pn = ''; try { $pn = [string]$r.ProductionNetwork.NetworkName } catch {}; if (-not $pn) { try { $pn = [string]$r.ProductionNetwork } catch {} }
        [void]$out.Add([pscustomobject]@{ Production = $pn; IsolatedIp = $(try { [string]$r.IsolatedIPAddress } catch { '' }); AccessIp = $(try { [string]$r.AccessIPAddress } catch { '' }); Enabled = $on })
    }
    return $out.ToArray()
}

function Get-SbaLastLabStaticMappings { return @($script:SbaLastLabStatic) }

# endregion

# region SureBackup jobs -------------------------------------------------------

function Get-SbaVeeamSureBackupJobs {
    <#
    .SYNOPSIS
        All SureBackup jobs with their configuration flattened.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)

    $jobs = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupJob
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($j in @($jobs)) {
        $linked = New-Object System.Collections.Generic.List[object]
        try {
            foreach ($lj in @($j.LinkedJob)) {
                if (-not $lj) { continue }
                $ljName = $null; $ljId = $null
                $ljIncluded = @(); $ljExcluded = @()
                try { $ljName = [string]$lj.Job.Name } catch {}
                try { $ljId   = [string]$lj.Job.Id }   catch {}
                # .VM is a list of per-VM OVERRIDES, not a membership filter --
                # a linked job verifies its whole backup job apart from the
                # entries flagged .IsExcluded. So the machines that will
                # actually be verified are the non-excluded ones, plus any VM
                # in the backup job that has no entry here at all.
                try {
                    foreach ($v in @($lj.VM)) {
                        if ([bool]$v.IsExcluded) { $ljExcluded += [string]$v.Name }
                        else                     { $ljIncluded += [string]$v.Name }
                    }
                } catch {}
                [void]$linked.Add([pscustomobject]@{
                    JobName     = $ljName
                    JobId       = $ljId
                    IncludedVMs = $ljIncluded
                    ExcludedVMs = $ljExcluded
                })
            }
        } catch {}

        # Drill each nested object defensively: a job whose lab or application
        # group was deleted underneath it still enumerates, but the property
        # access throws.
        $vlId = $null; $vlName = $null; $agId = $null; $agName = $null
        try { $vlId   = [string]$j.VirtualLab.Id }       catch {}
        try { $vlName = [string]$j.VirtualLab.Name }     catch {}
        try { $agId   = [string]$j.ApplicationGroup.Id } catch {}
        try { $agName = [string]$j.ApplicationGroup.Name } catch {}

        [void]$out.Add([pscustomobject]@{
            Id                     = [string]$j.Id
            Name                   = [string]$j.Name
            Description            = [string]$j.Description
            IsEnabled              = [bool]$j.IsEnabled
            VirtualLabId           = $vlId
            VirtualLabName         = $vlName
            ApplicationGroupId     = $agId
            ApplicationGroupName   = $agName
            KeepAppGroupRunning    = [bool]$j.KeepApplicationGroupRunning
            LinkToJobs             = [bool]$j.LinkToJobs
            LinkedJobs             = $linked.ToArray()
            MaxConcurrentVMs       = [int]$j.MaxConcurrentVMs
            ProcessRandomMachines  = [bool]$j.ProcessRandomMachines
            RandomMachinesMaxCount = [int]$j.RandomMachinesMaxCount
            ScheduleEnabled        = [bool]$j.ScheduleEnabled
            LastRun                = $j.LastRun
            LastResult             = [string]$j.LastResult
            LastState              = [string]$j.LastState
            NextRun                = $j.NextRun
        })
    }
    return $out.ToArray()
}

function Get-SbaVeeamJobConflicts {
    <#
    .SYNOPSIS
        Third-party SureBackup jobs whose schedule collides with our window.
    .DESCRIPTION
        Our jobs are not the only ones using these labs. This environment has
        'SureBackup Job 3' with ScheduleEnabled and NextRun at 22:00 -- the same
        default hour an operator would pick for us, on the same two labs and the
        same single ESXi host. Two SureBackup jobs booting VMs into the same lab
        concurrently is a genuine resource and lab-conflict problem, so the
        dashboard warns instead of letting the night fail mysteriously.

        Only jobs NOT owned by this tool are considered; ownership is decided by
        the configured job name prefix.
    #>
    [CmdletBinding()]
    param(
        [string]$OurPrefix,
        [int]$WindowMinutes = 240,
        [string]$CorrelationId
    )
    if (-not $OurPrefix) { $OurPrefix = [string](Get-SbaSetting -Key 'job.namePrefix') }
    $runTime = [string](Import-SbaConfig).run.time
    $out = New-Object System.Collections.Generic.List[object]

    $ourStart = $null
    try {
        $parts = $runTime -split ':'
        $ourStart = (Get-Date).Date.AddHours([int]$parts[0]).AddMinutes([int]$parts[1])
    } catch {}

    foreach ($j in (Get-SbaVeeamSureBackupJobs -CorrelationId $CorrelationId)) {
        if ($OurPrefix -and $j.Name.StartsWith($OurPrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $j.ScheduleEnabled) { continue }

        $overlaps = $false
        $theirNext = $null
        try {
            if ($j.NextRun -and $j.NextRun -is [datetime] -and $j.NextRun.Year -gt 1900) {
                $theirNext = $j.NextRun
                if ($ourStart) {
                    # Compare time-of-day, since both recur daily.
                    $ourEnd = $ourStart.AddMinutes($WindowMinutes)
                    $theirToday = (Get-Date).Date.Add($theirNext.TimeOfDay)
                    $overlaps = ($theirToday -ge $ourStart -and $theirToday -lt $ourEnd)
                }
            }
        } catch {}

        [void]$out.Add([pscustomobject]@{
            JobName        = $j.Name
            JobId          = $j.Id
            VirtualLabName = $j.VirtualLabName
            VirtualLabId   = $j.VirtualLabId
            NextRun        = $theirNext
            OverlapsWindow = $overlaps
        })
    }
    return $out.ToArray()
}

function Get-SbaVeeamJobIndex {
    <#
    .SYNOPSIS
        Every backup job and every backup, listed once and keyed for lookup.
    .DESCRIPTION
        For Get-SbaVeeamBackupJobObjects -Index. Keys are strings, which is
        how both sides of every lookup here have always been compared. The
        FIRST backup per key wins, matching the @(...)[0] of the unindexed
        path.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $jobs = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRJob' -CorrelationId $CorrelationId -Action {
        Get-VBRJob -WarningAction SilentlyContinue
    })
    $backups = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRBackup' -CorrelationId $CorrelationId -Action {
        Get-VBRBackup
    })
    $ix = @{ Jobs = @{}; BackupsByJobId = @{}; BackupsByJobName = @{} }
    foreach ($j in $jobs) { if ($j) { $k = [string]$j.Id; if (-not $ix.Jobs.ContainsKey($k)) { $ix.Jobs[$k] = $j } } }
    foreach ($b in $backups) {
        if (-not $b) { continue }
        $k = [string]$b.JobId;   if ($k -and -not $ix.BackupsByJobId.ContainsKey($k))   { $ix.BackupsByJobId[$k] = $b }
        $n = [string]$b.JobName; if ($n -and -not $ix.BackupsByJobName.ContainsKey($n)) { $ix.BackupsByJobName[$n] = $b }
    }
    return $ix
}

function Get-SbaVeeamBackupJobObjects {
    <#
    .SYNOPSIS
        The machines in a backup job, keyed by vSphere MoRef.
    .DESCRIPTION
        Returns a MoRef -> CObjectInJob map, which is what
        New-VBRSureBackupVM -VM needs (it wants a CObjectInJob, not a
        CViVmItem).

        Matching is exact rather than heuristic: CObjectInJob.Object.ObjectId
        is the vSphere MoRef ('vm-124330') and CObjectInJob.ObjectId is the
        same backup-object GUID that REST returns as backupObjects.id. So a
        VM selected via REST can be resolved to its job object with no
        name or path guesswork -- which matters here, where 10 VM names each
        map to two different MoRefs.

        Excluded rows are filtered out: Get-VBRJobObject returns both Include
        and Exclude entries, and booting an explicitly excluded machine would
        be wrong.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BackupJobId,
        [string]$CorrelationId,
        # From Get-SbaVeeamJobIndex. A caller asking about many jobs passes
        # it so every job and every backup is listed ONCE; without it each
        # call lists all of both again to find one of each, which made the
        # inventory refresh's leftover-data step quadratic in the job count.
        [hashtable]$Index
    )
    if ($Index) {
        $job = $Index.Jobs[$BackupJobId]
    } else {
        $job = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRJob' -AllowFailure `
                    -Parameters @{ Id = $BackupJobId } -CorrelationId $CorrelationId -Action {
            Get-VBRJob -WarningAction SilentlyContinue | Where-Object { [string]$_.Id -eq $BackupJobId }
        }
    }
    if (-not $job) { return $null }
    $job = @($job)[0]

    $objs = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRJobObject' -AllowFailure `
                -Parameters @{ Job = $job.Name } -CorrelationId $CorrelationId -Action {
        Get-VBRJobObject -Job $job
    }

    $map = @{}
    foreach ($o in @($objs)) {
        if (-not $o) { continue }
        try { if ([string]$o.Type -ne 'Include') { continue } } catch { continue }
        $moref = $null
        try { $moref = [string]$o.Object.ObjectId } catch {}
        if (-not $moref) { continue }
        $map[$moref] = $o
    }
    # ---- orphaned backup members ----------------------------------------
    #
    # A SureBackup linked job verifies the BACKUP's contents, not the backup
    # job's current object list, and the two are not the same set. A machine
    # removed from the job -- or rebuilt, which gives it a new MoRef -- leaves
    # its restore points behind as a member of the backup that no longer
    # appears in Get-VBRJobObject. It is still verified, and since it is
    # absent from an exclusion list built from the job objects alone, it is
    # verified with DEFAULT options: booted, unselected, invisible.
    #
    # Measured here on 2026-09-10: 'Backup Job - iki gunde bir' has four job
    # objects but five backup members. The fifth is a linux-2 whose newest
    # restore point is from March; it booted on run 16 from a six-month-old
    # point while the console reported a quota of three. That is the bug this
    # block exists to close, and the reason the exclusion list is built from
    # the backup rather than from the job.
    #
    # This is a HYGIENE finding, not a correctness one. Membership no longer
    # comes from the backup's contents -- the rotation names its machines
    # directly in an application group -- so an orphan can no longer be
    # verified by accident. What is left is that the data sits in the
    # repository ageing, which the operator may want to know about.
    #
    # It is only reported when it can be trusted. See $trustworthy below.
    $orphans = New-Object System.Collections.Generic.List[object]
    $containerBased = $false
    if ($Index) {
        $backup = $Index.BackupsByJobId[$BackupJobId]
        if (-not $backup) { $backup = $Index.BackupsByJobName[[string]$job.Name] }
    } else {
        $backup = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRBackup' -AllowFailure `
                    -Parameters @{ JobId = $BackupJobId } -CorrelationId $CorrelationId -Action {
            Get-VBRBackup | Where-Object {
                ([string]$_.JobId -eq $BackupJobId) -or ([string]$_.JobName -eq [string]$job.Name)
            }
        }
    }
    if ($backup) {
        $backup = @($backup)[0]
        # Keyed by the backup ObjectId, which is the same GUID CObjectInJob
        # exposes as .ObjectId -- so a member can be matched to a job object
        # with no name guesswork. Names are useless for this: the orphan and
        # the live machine are both called 'linux-2'.
        $known = @{}
        foreach ($k in $map.Keys) {
            $oid = $null
            try { $oid = [string]$map[$k].ObjectId } catch {}
            if ($oid) { $known[$oid] = $true }
        }

        $points = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRRestorePoint' -AllowFailure `
                    -Parameters @{ Backup = [string]$backup.Name } -CorrelationId $CorrelationId -Action {
            Get-VBRRestorePoint -Backup $backup
        }
        # Every distinct machine the backup holds, newest point first.
        $newest = @{}
        foreach ($rp in @($points)) {
            if (-not $rp) { continue }
            $oid = [string]$rp.ObjectId
            if (-not $oid) { continue }
            if (-not $newest.ContainsKey($oid) -or $rp.CreationTime -gt $newest[$oid].CreationTime) {
                $newest[$oid] = $rp
            }
        }

        # Can this comparison be trusted at all?
        #
        # It can only be read as "orphans" when every job object corresponds
        # to a machine the backup actually holds. When a job selects by TAG,
        # folder, cluster or any other container, Get-VBRJobObject returns the
        # CONTAINER -- one object, matching no backup member -- and then every
        # machine in the backup looks orphaned. That is precisely the wrong
        # warning this guard exists to prevent: on 2026-09-10 a tag-based job
        # with three healthy machines was reported as three pieces of
        # leftover data.
        #
        # A job object can also fail to match because its machine was added
        # recently and has no restore point yet. Same treatment: stay quiet.
        # Suppressing a housekeeping note costs nothing; inventing one that
        # names healthy machines as junk costs the operator's trust.
        #
        # Note the discriminator is this match, NOT the object type: a tag
        # inclusion reports `objType = VM`, so the type field cannot tell a
        # container from a machine.
        $unmatchedJobObjects = 0
        foreach ($oid in $known.Keys) {
            if (-not $newest.ContainsKey($oid)) { $unmatchedJobObjects++ }
        }
        $trustworthy = ($known.Count -gt 0 -and $unmatchedJobObjects -eq 0)
        $containerBased = ($known.Count -gt 0 -and $unmatchedJobObjects -eq $known.Count)

        if ($trustworthy) {
            foreach ($oid in $newest.Keys) {
                if ($known.ContainsKey($oid)) { continue }
                [void]$orphans.Add([pscustomobject]@{
                    ObjectId     = $oid
                    Name         = [string]$newest[$oid].Name
                    CreationTime = $newest[$oid].CreationTime
                })
            }
            if ($orphans.Count -gt 0) {
                Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
                    -Message 'Backup holds machines that have left the job; reported as leftover data' `
                    -Context @{ job = [string]$job.Name; leftover = (($orphans | ForEach-Object { $_.Name }) -join ', ') }
            }
        } else {
            Write-SbaLogDebug -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'Leftover-data check skipped: the job does not select machines individually' `
                -Context @{
                    job = [string]$job.Name; jobObjects = $known.Count
                    unmatched = $unmatchedJobObjects; containerBased = $containerBased
                }
        }
    } else {
        Write-SbaLogDebug -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'Backup for this job could not be read; leftover-data check skipped' `
            -Context @{ job = [string]$job.Name }
    }

    return [pscustomobject]@{
        Job            = $job
        JobName        = [string]$job.Name
        Objects        = $map
        # Machines the backup still holds that are no longer in the job.
        # Empty whenever the comparison could not be trusted.
        Orphans        = $orphans.ToArray()
        # True when the job selects by container (tag, folder, cluster, ...)
        # rather than by individual machine.
        ContainerBased = $containerBased
    }
}

# endregion

# region Option builders -------------------------------------------------------

function New-SbaVeeamStartupOptions {
    <#
    .SYNOPSIS
        Builds VBRSureBackupStartupOptions from the stored test profile.
    .DESCRIPTION
        All five core parameters of New-VBRSureBackupStartupOptions are
        declared mandatory -- there is no zero-argument default form -- so
        every value must be supplied even when it comes from a default.

        -AllocatedMemory is a percentage of the VM's configured memory, not a
        MiB figure. Boot and init timeouts are seconds.
    #>
    [CmdletBinding()]
    param(
        [int]$AllocatedMemoryPct,
        [switch]$Heartbeat,
        [switch]$Ping,
        [int]$MaxBootTimeSec,
        [int]$AppInitTimeoutSec,
        [switch]$DisableWindowsFirewall,
        [string]$CorrelationId
    )
    if (-not $PSBoundParameters.ContainsKey('AllocatedMemoryPct')) { $AllocatedMemoryPct = [int](Get-SbaSetting -Key 'test.allocatedMemoryPct') }
    if (-not $PSBoundParameters.ContainsKey('MaxBootTimeSec'))     { $MaxBootTimeSec     = [int](Get-SbaSetting -Key 'test.maxBootTimeSec') }
    if (-not $PSBoundParameters.ContainsKey('AppInitTimeoutSec'))  { $AppInitTimeoutSec  = [int](Get-SbaSetting -Key 'test.appInitTimeoutSec') }
    if (-not $PSBoundParameters.ContainsKey('Heartbeat'))          { $Heartbeat          = [bool](Get-SbaSetting -Key 'test.heartbeat') }
    if (-not $PSBoundParameters.ContainsKey('Ping'))               { $Ping               = [bool](Get-SbaSetting -Key 'test.ping') }
    if (-not $PSBoundParameters.ContainsKey('DisableWindowsFirewall')) { $DisableWindowsFirewall = [bool](Get-SbaSetting -Key 'test.disableWindowsFirewall') }

    $p = @{
        AllocatedMemoryPct     = $AllocatedMemoryPct
        Heartbeat              = [bool]$Heartbeat
        Ping                   = [bool]$Ping
        MaxBootTimeSec         = $MaxBootTimeSec
        AppInitTimeoutSec      = $AppInitTimeoutSec
        DisableWindowsFirewall = [bool]$DisableWindowsFirewall
    }
    return (Invoke-SbaVeeamCall -Cmdlet 'New-VBRSureBackupStartupOptions' -Parameters $p `
                -CorrelationId $CorrelationId -Action {
        New-VBRSureBackupStartupOptions `
            -AllocatedMemory $AllocatedMemoryPct `
            -EnableVMHeartbeatCheck:([bool]$Heartbeat) `
            -EnableVMPingCheck:([bool]$Ping) `
            -MaximumBootTime $MaxBootTimeSec `
            -ApplicationInitializationTimeout $AppInitTimeoutSec `
            -DisableWindowsFirewall:([bool]$DisableWindowsFirewall)
    })
}

function New-SbaVeeamVerificationOptions {
    <#
    .SYNOPSIS
        Builds VBRSureBackupJobVerificationOptions from stored settings.
    .DESCRIPTION
        This is where malware / YARA / disk-content validation ride along with
        the boot test, which is why no separate SureBackupContentScan job is
        needed.

        -YARAScanRule takes a bare filename ('FindString.yara'), not a path.

        E-mail notification is deliberately left off: the tool sends its own
        digest with rotation context (coverage, remaining VMs, per-test
        results) that Veeam's per-job mail cannot express, and enabling both
        would double-notify the operator.
    #>
    [CmdletBinding()]
    param(
        [switch]$DiskContentValidation,
        [switch]$MalwareScan,
        [switch]$YaraScan,
        [string]$YaraRule,
        [string]$CorrelationId
    )
    if (-not $PSBoundParameters.ContainsKey('DiskContentValidation')) { $DiskContentValidation = [bool](Get-SbaSetting -Key 'verify.diskContentValidation') }
    if (-not $PSBoundParameters.ContainsKey('MalwareScan'))           { $MalwareScan           = [bool](Get-SbaSetting -Key 'verify.malwareScan') }
    if (-not $PSBoundParameters.ContainsKey('YaraScan'))              { $YaraScan              = [bool](Get-SbaSetting -Key 'verify.yaraScan') }
    if (-not $PSBoundParameters.ContainsKey('YaraRule'))              { $YaraRule              = [string](Get-SbaSetting -Key 'verify.yaraRule') }

    # A YARA scan with no rule file fails at runtime; drop the flag instead.
    if ($YaraScan -and -not $YaraRule) {
        Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'YARA scan requested with no rule file configured; disabling YARA for this run'
        $YaraScan = $false
    }

    $p = @{
        DiskContentValidation = [bool]$DiskContentValidation
        MalwareScan           = [bool]$MalwareScan
        YaraScan              = [bool]$YaraScan
        YaraRule              = $YaraRule
    }
    return (Invoke-SbaVeeamCall -Cmdlet 'New-VBRSureBackupJobVerificationOptions' -Parameters $p `
                -CorrelationId $CorrelationId -Action {
        $splat = @{
            EnableDiskContentValidation = [bool]$DiskContentValidation
            EnableMalwareScan           = [bool]$MalwareScan
            EnableYARAScan              = [bool]$YaraScan
            # EnableEntireImageScan is deliberately not set. It is Veeam's
            # "scan every block rather than the changed ones" switch: it
            # multiplies the time a malware or YARA scan takes, it is only
            # meaningful when one of those two is on, and this tool verifies a
            # machine a night rather than sweeping an estate for threats. It
            # was a checkbox nobody could reasonably tick. Veeam's own default
            # (incremental) applies.

            # Veeam defaults BOTH of these to $true, which silently switches
            # off disk-content validation and malware scanning for machines
            # that come from an application group. The rotation's machines now
            # ARE the application group, so leaving the defaults alone would
            # quietly drop two of the six tests while the console kept
            # claiming they were enabled.
            #
            # Measured 2026-09-10: untouched, a run reported
            # validation = Disabled; set to $false, the same run reported
            # validation = Success.
            DisableApplicationGroupValidation  = $false
            DisableApplicationGroupMalwareScan = $false
        }
        if ($YaraScan -and $YaraRule) { $splat['YARAScanRule'] = $YaraRule }
        New-VBRSureBackupJobVerificationOptions @splat
    })
}

function New-SbaVeeamTestScript {
    <#
    .SYNOPSIS
        A predefined application test for a role.
    .DESCRIPTION
        VBRSureBackupApplication values: DNSServer, DomainController,
        GlobalCatalog, MailServer, SQLServer, WebServer, VBO. Note the role
        enum differs -- it splits DomainController into Authoritative and
        NonAuthoritative -- so a role name is not always a valid application
        name and is mapped here.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Application,
        [string]$CorrelationId
    )
    $map = @{
        'DomainControllerAuthoritative'    = 'DomainController'
        'DomainControllerNonAuthoritative' = 'DomainController'
    }
    if ($map.ContainsKey($Application)) { $Application = $map[$Application] }
    return (Invoke-SbaVeeamCall -Cmdlet 'New-VBRSureBackupTestScript' -AllowFailure `
                -Parameters @{ PredefinedApplication = $Application } -CorrelationId $CorrelationId -Action {
        New-VBRSureBackupTestScript -PredefinedApplication $Application
    })
}

# endregion

# region Job assembly ----------------------------------------------------------

function Get-SbaVeeamRestorePoint {
    <#
    .SYNOPSIS
        The restore point a selected machine will be verified from.
    .DESCRIPTION
        The inventory already records, per machine, the id of its newest
        restore point and that point's timestamp. Resolving that exact id is
        both the cheapest lookup available -- one call, no enumeration -- and
        the only way the console's "Restore point" column can be guaranteed to
        name the point that actually booted.

        Under the old linked-job scheme Veeam chose the point itself and the
        recorded value was an assumption; the two could disagree if a backup
        ran between planning and execution. Naming the point removes that.

        $rp.ObjectId is the same GUID the REST API returns as backupObjects.id
        and the same one CObjectInJob exposes, so the fallback can match on it
        with no name guesswork -- which matters, because duplicate machine
        names are normal in an estate where machines get rebuilt.

        The point is read through its backup, not by id. Get-VBRRestorePoint
        -Id contacts every registered Cloud Provider before it answers --
        measured 2026-09-28 on VBR 13.0.1: eight connections to the provider
        on port 6180 per call, 1.9 s with the provider up, and 8 to 11 minutes
        per machine when it is registered but switched off, because each
        connection waits out its TCP timeout. Get-VBRBackup -Id followed by
        Get-VBRRestorePoint -Backup -ObjectId opened no connection to it and
        took 0.23 s. The id lookup is kept only for machines the inventory has
        no backup id for.
    .PARAMETER RestorePointId
        From vm.latest_rp_id: the point to verify from.
    .PARAMETER BackupObjectId
        From vm.backup_object_id: the machine inside its backup.
    .PARAMETER BackupId
        From vm.backup_id: the backup that holds it. Read first.
    .PARAMETER BackupJobId
        From vm.backup_job_id. Used by the last fallback to find the backup.
    #>
    [CmdletBinding()]
    param(
        [string]$RestorePointId,
        [string]$BackupObjectId,
        [string]$BackupId,
        [string]$BackupJobId,
        [string]$CorrelationId
    )

    # Through the backup: no Cloud Provider is contacted (see above).
    if ($BackupId -and $BackupObjectId) {
        $bk = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRBackup (by id)' -AllowFailure `
                    -Parameters @{ Id = $BackupId } -CorrelationId $CorrelationId -Action {
            Get-VBRBackup -Id $BackupId
        }
        if ($bk) {
            $bk = @($bk)[0]
            $pts = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRRestorePoint (by backup and object)' -AllowFailure `
                        -Parameters @{ Backup = [string]$bk.Name; ObjectId = $BackupObjectId } -CorrelationId $CorrelationId -Action {
                Get-VBRRestorePoint -Backup $bk -ObjectId $BackupObjectId
            } | Where-Object { $_ })
            if ($RestorePointId) {
                $exact = $pts | Where-Object { [string]$_.Id -eq $RestorePointId } | Select-Object -First 1
                if ($exact) { return $exact }
            }
            # The recorded point is gone -- retention ran between the
            # inventory refresh and now -- so the newest one the backup holds.
            $newest = $pts | Sort-Object CreationTime -Descending | Select-Object -First 1
            if ($newest) {
                if ($RestorePointId) {
                    Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
                        -Message 'Recorded restore point no longer exists; using the newest one in the backup' `
                        -Context @{ recorded = $RestorePointId; using = [string]$newest.Id; created = [string]$newest.CreationTime }
                }
                return $newest
            }
        }
    }

    # No backup id recorded (an inventory from before it was stored), or the
    # backup could not be read: the old lookups, which do reach every provider.
    if ($RestorePointId) {
        $rp = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRRestorePoint (by id)' -AllowFailure `
                    -Parameters @{ Id = $RestorePointId } -CorrelationId $CorrelationId -Action {
            Get-VBRRestorePoint -Id $RestorePointId
        }
        if ($rp) { return @($rp)[0] }
    }

    # The recorded point is gone -- retention ran between the inventory
    # refresh and now -- so fall back to whatever the backup holds today.
    # Enumerating one backup is far cheaper than enumerating every point in
    # the estate, which on this server takes about five seconds.
    if (-not $BackupObjectId -or -not $BackupJobId) { return $null }

    $backup = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRBackup' -AllowFailure `
                -Parameters @{ JobId = $BackupJobId } -CorrelationId $CorrelationId -Action {
        Get-VBRBackup | Where-Object { [string]$_.JobId -eq $BackupJobId }
    }
    if (-not $backup) { return $null }
    $backup = @($backup)[0]

    $points = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRRestorePoint (by backup)' -AllowFailure `
                -Parameters @{ Backup = [string]$backup.Name } -CorrelationId $CorrelationId -Action {
        Get-VBRRestorePoint -Backup $backup
    }
    $best = $null
    foreach ($rp in @($points)) {
        if (-not $rp -or [string]$rp.ObjectId -ne $BackupObjectId) { continue }
        if (-not $best -or $rp.CreationTime -gt $best.CreationTime) { $best = $rp }
    }
    if ($best) {
        Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'Recorded restore point no longer exists; using the newest one in the backup' `
            -Context @{ recorded = $RestorePointId; using = [string]$best.Id; created = [string]$best.CreationTime }
    }
    return $best
}

function Get-SbaVeeamBackupNics {
    <#
    .SYNOPSIS
        The network of each card as the machine's restore point recorded it,
        in card order; $null when the point or its cards cannot be read.
    .DESCRIPTION
        Veeam plugs a copy's cards in by the network named in the BACKUP, not
        the one the machine is on today. web-01 was backed up on VM
        Network and moved to my_distributed_port_group later (31/10/2026): a
        lab mapped to its current network left the copy's card on "Not
        connected", and with its ping test off it would still have passed on
        the heartbeat.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$VmId, [string]$CorrelationId)
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT latest_rp_id, backup_object_id, backup_id, backup_job_id FROM vm WHERE id = @id;' -Params @{ id = $VmId })
    if ($row.Count -eq 0) { return $null }
    $rp = Get-SbaVeeamRestorePoint -CorrelationId $CorrelationId `
            -RestorePointId ([string](Get-SbaOrElse $row[0]['latest_rp_id'] '')) `
            -BackupObjectId ([string](Get-SbaOrElse $row[0]['backup_object_id'] '')) `
            -BackupId       ([string](Get-SbaOrElse $row[0]['backup_id'] '')) `
            -BackupJobId    ([string](Get-SbaOrElse $row[0]['backup_job_id'] ''))
    if (-not $rp) { return $null }
    try {
        $nics = @($rp.AuxData.Nics | Where-Object { $_ } | Sort-Object { [int]$_.Nic })
        # A distributed port group is a CDvsPortGroupInfo whose text is
        # "my_distributed_port_group (my_distributed_switch_1)"; its
        # NetworkName is the port group's own name, the one vCenter and the
        # lab use. A standard one has no such property.
        $nameOf = { param($n) if ($n -and $n.PSObject.Properties['NetworkName'] -and [string]$n.NetworkName) { [string]$n.NetworkName } else { [string]$n } }
        return [pscustomobject]@{ Created = $rp.CreationTime; Networks = @($nics | ForEach-Object { & $nameOf $_.Network }) }
    } catch {
        Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId -Message 'Could not read the cards recorded in a restore point' -Context @{ vmId = $VmId; error = $_.Exception.Message }
        return $null
    }
}

function New-SbaVeeamAppGroupVms {
    <#
    .SYNOPSIS
        Builds the application-group membership for one lab's selection.
    .DESCRIPTION
        This replaced the linked-job scheme on 2026-09-11, and the reason is
        worth keeping: a linked job says "verify this backup job, minus the
        machines I exclude", and that sentence cannot express what a rotation
        needs.

          * It cannot name a subset of a job that selects by TAG, folder,
            cluster or any other container. Get-VBRJobObject returns the
            container, so there is no per-machine object to exclude and the
            machines are simply never verifiable. Measured against a real
            tag-based job: zero linked jobs built, every machine unresolved.

          * It cannot exclude a machine that left the job but stayed in the
            backup. The exclusion is accepted, stored, reads back as
            IsExcluded = True -- and Veeam boots the machine anyway, because
            an exclusion binds to a job object and an orphan has none.
            Measured: a quota of one booted two machines, the second from a
            six-month-old restore point.

          * It scales with the ESTATE rather than the selection. Verifying
            three machines out of a 500-machine backup job meant building 497
            exclusion objects, one Veeam call each, every run.

        An application group says "verify exactly these machines". No
        exclusions, so none of the above can happen, and the cost is one call
        per selected machine no matter how large the backup is.

        Every test still runs on an application-group member -- heartbeat,
        ping, the role-based application test, disk-content validation,
        malware and YARA -- provided the two DisableApplicationGroup*
        switches are turned off, which New-SbaVeeamVerificationOptions does.

        $Assignments: objects with VmId, MoRef, Name and optional Role, as
        produced by Get-SbaPlacementPlan.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assignments,
        [string]$CorrelationId,
        # Seconds the last machine (the one verified) runs at least after its
        # ping, for its picture (screens.holdSec); its dependencies do not wait.
        [int]$HoldSec = 0
    )
    $vms        = New-Object System.Collections.Generic.List[object]
    $unresolved = New-Object System.Collections.Generic.List[object]
    # Veeam's Credentials Manager, read once and only when an application
    # test names an account (test.appCredential).
    $credById = $null

    foreach ($a in $Assignments) {
        $name = [string]$a.Name

        # The ids the inventory recorded for this machine. Read here rather
        # than carried on the assignment so a stale plan cannot point at a
        # restore point that has since been superseded.
        $row = @(Invoke-SbaDbQuery -Sql @'
SELECT latest_rp_id, backup_object_id, backup_id, backup_job_id FROM vm WHERE id = @id;
'@ -Params @{ id = [int]$a.VmId })
        if ($row.Count -eq 0) {
            [void]$unresolved.Add([pscustomobject]@{
                MoRef = [string]$a.MoRef; Name = $name
                Reason = 'This machine is no longer in the inventory.'
            })
            continue
        }

        $rp = Get-SbaVeeamRestorePoint -CorrelationId $CorrelationId `
                -RestorePointId  ([string](Get-SbaOrElse $row[0]['latest_rp_id'] '')) `
                -BackupObjectId  ([string](Get-SbaOrElse $row[0]['backup_object_id'] '')) `
                -BackupId        ([string](Get-SbaOrElse $row[0]['backup_id'] '')) `
                -BackupJobId     ([string](Get-SbaOrElse $row[0]['backup_job_id'] ''))
        if (-not $rp) {
            [void]$unresolved.Add([pscustomobject]@{
                MoRef = [string]$a.MoRef; Name = $name
                Reason = 'No restore point could be found for this machine. Refresh the inventory and try again.'
            })
            continue
        }

        # Every role the machine carries, and one application test per
        # distinct application: both of Veeam's parameters are arrays. The
        # two domain-controller roles share one test script, so tests are
        # built per APPLICATION, not per role.
        # Assigned, not wrapped in @(): the function returns its array with
        # a leading comma so an empty list survives, and @() around that
        # makes an array OF the array -- which reached Veeam as one role
        # named "DNSServer GlobalCatalog ..." and was refused.
        [string[]]$roles = @()
        try { if ($a.PSObject.Properties['Role']) { [string[]]$roles = ConvertTo-SbaVmRoleList -Role $a.Role } } catch { [string[]]$roles = @() }

        # This machine's startup options: the Test Profile, with whatever the
        # machine overrides on top (Get-SbaVmTestSettings). Built per machine,
        # every value passed explicitly, so nothing falls back to the profile
        # behind the override's back.
        $vmTests = Get-SbaVmTestSettings -VmId ([int]$a.VmId)
        $vmEff = $vmTests.Effective
        if ($vmTests.Overrides.Count) {
            Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'Machine-specific test settings applied' `
                -Context @{ vm = $name; overrides = (($vmTests.Overrides.Keys | ForEach-Object { '{0}={1}' -f $_, $vmTests.Overrides[$_] }) -join ', ') }
        }
        # Booted without network (off in production, Sync-SbaDynamicLabForVm):
        # the heartbeat is the test, whatever the profile says; a ping or an
        # application test could only fail on the unconnected cards.
        $noNet = [bool]($a.PSObject.Properties['NoNetwork'] -and $a.NoNetwork)
        if ($noNet) { [string[]]$roles = @() }

        # The account the application test runs as. Without one Veeam uses
        # its own service account, which the lab copy refuses: the SQL Server
        # checker logs "OpenSCManager FAILED 5: Access is denied" and fails a
        # machine whose backup is fine. An account that is no longer in VBR
        # stops the machine rather than testing it as the wrong one.
        $cred = $null
        $credId = [string](Get-SbaOrElse $vmEff['test.appCredential'] '')
        if ($roles.Count -and $credId) {
            if ($null -eq $credById) {
                $credById = @{}
                foreach ($c in @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRCredentials' -AllowFailure -CorrelationId $CorrelationId -Action { Get-VBRCredentials })) {
                    if ($c) { try { $credById[([string]$c.Id).ToLowerInvariant()] = $c } catch {} }
                }
            }
            $cred = $credById[$credId.ToLowerInvariant()]
            if (-not $cred) {
                [void]$unresolved.Add([pscustomobject]@{
                    MoRef = [string]$a.MoRef; Name = $name
                    Reason = 'The account chosen for its application test is no longer in Veeam''s Credentials Manager. Choose another in its Tests window or on the Test Profile page.'
                })
                continue
            }
        }
        $startup = New-SbaVeeamStartupOptions -CorrelationId $CorrelationId `
                        -AllocatedMemoryPct ([int]$vmEff['test.allocatedMemoryPct']) `
                        -MaxBootTimeSec ([int]$vmEff['test.maxBootTimeSec']) `
                        -AppInitTimeoutSec ([Math]::Max([int]$vmEff['test.appInitTimeoutSec'], $(if ([object]::ReferenceEquals($a, @($Assignments)[-1])) { $HoldSec } else { 0 }))) `
                        -Heartbeat:($noNet -or [bool]$vmEff['test.heartbeat']) `
                        -Ping:(-not $noNet -and [bool]$vmEff['test.ping']) `
                        -DisableWindowsFirewall:([bool]$vmEff['test.disableWindowsFirewall'])

        $sbVm = Invoke-SbaVeeamCall -Cmdlet 'New-VBRSureBackupVM' -AllowFailure `
                    -Parameters @{ Name = $name; RestorePoint = [string]$rp.Id; Role = ($roles -join ','); RunsAs = $(if ($cred) { [string]$cred.Name } else { '' }) } `
                    -CorrelationId $CorrelationId -Action {
            $splat = @{ RestorePoint = $rp; StartupOptions = $startup }
            if ($cred) { $splat['Credentials'] = $cred }
            if ($roles.Count) {
                $splat['Role'] = [string[]]$roles
                $apps = @($roles | ForEach-Object { if ($_ -like 'DomainController*') { 'DomainController' } else { $_ } } |
                          Select-Object -Unique)
                $scripts = @(foreach ($app in $apps) {
                    $ts = New-SbaVeeamTestScript -Application $app -CorrelationId $CorrelationId
                    if ($ts) { $ts }
                })
                if ($scripts.Count) { $splat['TestScript'] = $scripts }
            }
            New-VBRSureBackupVM @splat
        }
        if ($sbVm) {
            [void]$vms.Add($sbVm)
        } else {
            [void]$unresolved.Add([pscustomobject]@{
                MoRef = [string]$a.MoRef; Name = $name
                Reason = 'Veeam refused to build a verification entry for this machine.'
            })
        }
    }

    Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
        -Message 'Application group membership composed' `
        -Context @{ members = $vms.Count; unresolved = $unresolved.Count }

    return [pscustomobject]@{
        Vms        = $vms.ToArray()
        Unresolved = $unresolved.ToArray()
    }
}

function Set-SbaVeeamRotationAppGroup {
    <#
    .SYNOPSIS
        Ensures the persistent per-lab application group holds exactly this
        run's machines.
    .DESCRIPTION
        One group per virtual lab, named '<prefix> - <LabName>', rewritten
        before every MACHINE. Same reasoning as the job it feeds: keeping the
        object means VBR's configuration database does not churn and the
        group stays inspectable in the Veeam console after a failure.

        In practice $Vms holds exactly one machine. An application group is a
        dependency chain -- when a member fails to start Veeam abandons the
        rest of the group -- so the orchestrator gives each machine the group
        to itself and its own session. The parameter still takes a set,
        because a dependency machine (a domain controller the machine under
        test has to authenticate against) belongs in the group beside it.

        Add-VBRApplicationGroup, NOT Add-VBRViApplicationGroup. The Vi variant
        resolves, runs, and then throws "This cmdlet is no longer supported"
        -- the same trap as Set-VBRViSureBackupJob and the dead *VSB* family.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LabName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Vms,
        [string]$NamePrefix,
        [string]$CorrelationId
    )
    if (-not $NamePrefix) { $NamePrefix = [string](Get-SbaSetting -Key 'job.namePrefix') }
    if ($Vms.Count -eq 0) { throw 'An application group cannot be built with no machines.' }

    $agName = '{0} - {1}' -f $NamePrefix, $LabName
    $desc   = 'Managed by SureBackupAutomation. Membership is rewritten before every run - do not edit by hand.'

    $existing = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRApplicationGroup' -AllowFailure `
                    -Parameters @{ Name = $agName } -CorrelationId $CorrelationId -Action {
        Get-VBRApplicationGroup | Where-Object { $_.Name -eq $agName }
    }

    if ($existing) {
        $ag = @($existing)[0]
        [void](Invoke-SbaVeeamCall -Cmdlet 'Set-VBRApplicationGroup' `
                    -Parameters @{ Name = $agName; Members = $Vms.Count } `
                    -CorrelationId $CorrelationId -Action {
            Set-VBRApplicationGroup -ApplicationGroup $ag -VM $Vms -Description $desc
        })
        $created = $false
    } else {
        [void](Invoke-SbaVeeamCall -Cmdlet 'Add-VBRApplicationGroup' `
                    -Parameters @{ Name = $agName; Members = $Vms.Count } `
                    -CorrelationId $CorrelationId -Action {
            Add-VBRApplicationGroup -Name $agName -VM $Vms -Description $desc
        })
        $created = $true
    }

    # Re-read so the caller works from committed state, not from intent.
    $fresh = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRApplicationGroup' -AllowFailure `
                -Parameters @{ Name = $agName } -CorrelationId $CorrelationId -Action {
        Get-VBRApplicationGroup | Where-Object { $_.Name -eq $agName }
    }
    if (-not $fresh) { throw ("Application group '{0}' could not be read back after writing it." -f $agName) }
    $fresh = @($fresh)[0]

    Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
        -Message 'Application group written' `
        -Context @{ group = $agName; members = @($fresh.VM).Count; created = $created }

    return [pscustomobject]@{
        Group   = $fresh
        Name    = $agName
        Created = $created
        Members = @($fresh.VM).Count
    }
}

function Test-SbaVeeamJobWiring {
    <#
    .SYNOPSIS
        Does this SureBackup job actually point at the application group we
        just wrote, and does that group hold the machine we are about to
        verify? Internal to Set-SbaVeeamRotationJob.
    .DESCRIPTION
        Found on 2026-09-12, on the first scheduled run. Both labs' first
        machine produced a session that ended in two minutes with

            "Error: <job name> has no objects to process"

        even though the application group had been written with one member and
        read back with one member, and the job had been pointed at it with
        Set-VBRSureBackupJob. Veeam started the job, brought the lab up, found
        nothing to do and stopped. The machines came back Skipped and returned
        to the pool -- correct, but the run wasted the slot and the operator
        was left with a Veeam sentence about objects.

        Writing an object and reading it back is not proof that a SECOND
        object now sees it. This asks the job itself, which is the only view
        that matters: the job's own ApplicationGroup reference, and the member
        list reachable through it.
    #>
    [CmdletBinding()]
    param(
        $Job,
        [string]$GroupId,
        [AllowEmptyCollection()][string[]]$ExpectedNames = @()
    )
    if (-not $Job) {
        return [pscustomobject]@{ Ok = $false; Reason = 'the job could not be read back after writing it' }
    }
    $ag = $null
    try { $ag = $Job.ApplicationGroup } catch {}
    if (-not $ag) {
        return [pscustomobject]@{ Ok = $false; Reason = 'the job has no application group attached' }
    }
    if ($GroupId -and ([string]$ag.Id -ne $GroupId)) {
        return [pscustomobject]@{ Ok = $false
                                  Reason = ('the job points at a different application group ({0})' -f $ag.Name) }
    }
    $names = @()
    try { $names = @($ag.VM | ForEach-Object { [string]$_.Name }) } catch {}
    if ($names.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'the job sees an empty application group' }
    }
    foreach ($n in $ExpectedNames) {
        if ($n -and ($names -notcontains $n)) {
            return [pscustomobject]@{ Ok = $false
                                      Reason = ('the job''s application group does not hold {0} (it holds {1})' -f $n, ($names -join ', ')) }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Set-SbaVeeamRotationJob {
    <#
    .SYNOPSIS
        Ensures the persistent per-lab SureBackup job exists and points at the
        application group holding the machine about to be verified.
    .DESCRIPTION
        One job per virtual lab, created once and rewritten before each
        machine, named '<prefix> - <LabName>'. Keeping the job means VBR's own
        config database does not churn, the job stays inspectable in the Veeam
        console after a failure, and Veeam's session history for the lab stays
        continuous -- one session per machine, in the order they were run.

        Add-VBRSureBackupJob is preferred over Add-VBRViSureBackupJob because
        only the platform-agnostic form exposes the random-machine parameters
        (which we never enable -- our whole point is deterministic coverage --
        but it is also the form Veeam keeps current).

        -VirtualLab and -ApplicationGroup take objects, not ids.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LabId,
        [Parameter(Mandatory)]$ApplicationGroup,
        # Vestigial, and left at 1 deliberately. An application group ignores
        # it (measured 2026-09-10: three members, job set to 1, all three
        # powered on in the same second), and a group now holds one machine
        # anyway. It is still written so the job reads sanely in the console.
        [int]$MaxConcurrentVMs = 1,
        # The machine about to be verified. It goes in the job name so the
        # Veeam console says which one is running rather than showing a name
        # that never changes; it also lands in Veeam's own session history, so
        # a past session can be read there without cross-referencing ours.
        [string]$MachineName,
        # The machine's inventory id: its own scan settings (disk content,
        # malware, YARA) go on the job, since the job verifies it alone.
        [int]$VmId,
        [string]$NamePrefix,
        # The licence does not cover the malware and YARA scans
        # (Get-SbaScanLicense): the job is written without them.
        [switch]$SkipScans,
        [string]$CorrelationId
    )
    if (-not $NamePrefix) { $NamePrefix = [string](Get-SbaSetting -Key 'job.namePrefix') }
    if (-not $MachineName) {
        # Fall back to the group's own member, so a caller that does not pass
        # the name still produces a correct one rather than a blank.
        try { $MachineName = [string](@($ApplicationGroup.VM)[0].Name) } catch {}
    }

    $lab = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRVirtualLab' -Parameters @{ Id = $LabId } `
                -CorrelationId $CorrelationId -Action {
        Get-VBRVirtualLab | Where-Object { [string]$_.Id -eq $LabId }
    }
    if (-not $lab) { throw ("Virtual lab {0} not found in VBR." -f $LabId) }
    $lab = @($lab)[0]

    # '<prefix> <machine> @ <lab>'. The machine in the name is the whole point:
    # one glance at the Veeam console says what is being verified right now,
    # and Veeam's session list keeps that name against the session afterwards.
    $jobName = if ($MachineName) { '{0} {1} @ {2}' -f $NamePrefix, $MachineName, $lab.Name }
               else              { '{0} - {1}'    -f $NamePrefix, $lab.Name }
    if ($VmId -gt 0) {
        $vmEff = (Get-SbaVmTestSettings -VmId $VmId).Effective
        $verify = New-SbaVeeamVerificationOptions -CorrelationId $CorrelationId `
                    -DiskContentValidation:([bool]$vmEff['verify.diskContentValidation']) `
                    -MalwareScan:([bool]$vmEff['verify.malwareScan'] -and -not $SkipScans) `
                    -YaraScan:([bool]$vmEff['verify.yaraScan'] -and -not $SkipScans) `
                    -YaraRule ([string]$vmEff['verify.yaraRule'])
    } else {
        $verify = New-SbaVeeamVerificationOptions -CorrelationId $CorrelationId
    }

    # Found by LAB and OWNERSHIP, never by name -- the name now changes for
    # every machine, so a name lookup would miss the job it just renamed and
    # create a second one per machine, which is exactly the config-database
    # churn the single persistent job exists to avoid. The description is the
    # ownership marker the rebuild guard already trusts.
    $existing = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure `
                    -Parameters @{ VirtualLab = $LabId } -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupJob | Where-Object {
            $mine = $false
            # Reading .VirtualLab on a job whose lab has gone throws, so every
            # access here is guarded rather than trusted.
            try { $mine = ([string]$_.VirtualLab.Id -eq $LabId) } catch {}
            if (-not $mine) { return $false }
            $desc = ''
            try { $desc = [string]$_.Description } catch {}
            return $desc.StartsWith('Managed by SureBackupAutomation')
        }
    }

    if ($existing) {
        $job = @($existing)[0]
        # Set-VBRSureBackupJob, NOT Set-VBRViSureBackupJob. The Vi variant
        # resolves as a name and then throws at runtime -- "This cmdlet is no
        # longer supported. Use Set-VBRSureBackupJob instead" -- exactly like
        # the dead *VSB* family. It only surfaces on the second run, because
        # the first run takes the Add- path, so it is easy to ship broken.
        [void](Invoke-SbaVeeamCall -Cmdlet 'Set-VBRSureBackupJob' `
                    -Parameters @{ Job = $jobName; ApplicationGroup = [string]$ApplicationGroup.Name; MaxConcurrentVMs = $MaxConcurrentVMs } `
                    -CorrelationId $CorrelationId -Action {
            # Clearing the linked jobs matters on upgrade, not on a fresh
            # install: a job this tool created before 2026-09-11 still has
            # one attached, carrying last run's inclusions. Measured on the
            # first upgraded run -- the stale entry still held
            # 'linux-7 excluded=False', so anything that re-enabled linked
            # job processing would have booted a machine nobody selected.
            #
            # -EnableLinkJob:$false alone is NOT enough: it stops the linked
            # job being processed but leaves it attached, which reads as a
            # second membership source to anyone opening the job in the
            # Veeam console. Passing an empty -LinkedJob array removes it,
            # and is harmless when there was none to begin with.
            # -Name renames the job in place, which is what lets the console
            # show the machine under test without creating a job per machine.
            Set-VBRSureBackupJob -Job $job `
                -Name                $jobName `
                -VirtualLab          $lab `
                -ApplicationGroup    $ApplicationGroup `
                -LinkedJob           @() `
                -EnableLinkJob:      $false `
                -MaxConcurrentVMs    $MaxConcurrentVMs `
                -VerificationOptions $verify `
                -Force
        })
        $created = $false
    } else {
        $job = Invoke-SbaVeeamCall -Cmdlet 'Add-VBRSureBackupJob' `
                    -Parameters @{ Name = $jobName; VirtualLab = $lab.Name; ApplicationGroup = [string]$ApplicationGroup.Name; MaxConcurrentVMs = $MaxConcurrentVMs } `
                    -CorrelationId $CorrelationId -Action {
            Add-VBRSureBackupJob -Name $jobName `
                -VirtualLab          $lab `
                -ApplicationGroup    $ApplicationGroup `
                -Description         'Managed by SureBackupAutomation. Membership is rewritten before every run - do not edit by hand.' `
                -MaxConcurrentVMs    $MaxConcurrentVMs `
                -VerificationOptions $verify `
                -Force
        }
        $created = $true
    }

    # Re-read so the caller sees committed state rather than our intent.
    $fresh = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure `
                -Parameters @{ Name = $jobName } -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupJob | Where-Object { $_.Name -eq $jobName }
    }
    if ($fresh) { $fresh = @($fresh)[0] }

    # Starting a job that cannot see its machines costs a lab slot and tells
    # the operator nothing, so the wiring is checked here rather than
    # discovered from the session log two minutes later. One retry: a config
    # write that has not landed yet settles well inside a second, and a write
    # that genuinely did not take is not going to take on the tenth attempt
    # either. See Test-SbaVeeamJobWiring for what was measured.
    $expectNames = @()
    try { $expectNames = @($ApplicationGroup.VM | ForEach-Object { [string]$_.Name }) } catch {}
    $check = Test-SbaVeeamJobWiring -Job $fresh -GroupId ([string]$ApplicationGroup.Id) -ExpectedNames $expectNames
    if (-not $check.Ok) {
        Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
            -Message 'The SureBackup job did not take the application group; writing it again' `
            -Context @{ job = $jobName; group = [string]$ApplicationGroup.Name; reason = $check.Reason }

        Start-Sleep -Seconds 2
        [void](Invoke-SbaVeeamCall -Cmdlet 'Set-VBRSureBackupJob (retry)' `
                    -Parameters @{ Job = $jobName; ApplicationGroup = [string]$ApplicationGroup.Name } `
                    -CorrelationId $CorrelationId -Action {
            # $fresh, not $job: the re-read is the most current handle we have
            # on the job, and the whole reason we are here is that the state
            # we wrote through the older one did not stick.
            Set-VBRSureBackupJob -Job $(if ($fresh) { $fresh } else { $job }) `
                -VirtualLab          $lab `
                -ApplicationGroup    $ApplicationGroup `
                -LinkedJob           @() `
                -EnableLinkJob:      $false `
                -MaxConcurrentVMs    $MaxConcurrentVMs `
                -VerificationOptions $verify `
                -Force
        })
        $fresh = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure `
                    -Parameters @{ Name = $jobName } -CorrelationId $CorrelationId -Action {
            Get-VBRSureBackupJob | Where-Object { $_.Name -eq $jobName }
        }
        if ($fresh) { $fresh = @($fresh)[0] }
        $check = Test-SbaVeeamJobWiring -Job $fresh -GroupId ([string]$ApplicationGroup.Id) -ExpectedNames $expectNames

        # Still not bound. Rebuild the job, which is the remedy that was
        # observed to work: on 2026-09-12 the two jobs that ran empty were
        # replaced by freshly created ones a couple of minutes later, and
        # those picked the group up immediately. Only ever a job this tool
        # owns, because removing somebody's hand-built SureBackup job would be
        # unforgivable. Ownership is the DESCRIPTION alone now: the name
        # carries the machine under test and therefore changes every time, so
        # requiring it to equal the name we just wrote would refuse to rebuild
        # a job that is genuinely ours the moment a rename half-applied.
        if (-not $check.Ok) {
            $ours = ($fresh -and ([string]$fresh.Description).StartsWith('Managed by SureBackupAutomation'))
            if ($fresh -and -not $ours) {
                throw (("A SureBackup job named '{0}' exists but was not created by this tool, and it is not " +
                        'pointed at the application group for this machine. Rename or remove it in the Veeam ' +
                        'console, or change the job name prefix on the Test profile page.') -f $jobName)
            }
            Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'The SureBackup job still will not hold the application group; rebuilding the job' `
                -Context @{ job = $jobName; group = [string]$ApplicationGroup.Name; reason = $check.Reason }

            if ($fresh) {
                [void](Invoke-SbaVeeamCall -Cmdlet 'Remove-VBRSureBackupJob' `
                            -Parameters @{ Job = $jobName } -CorrelationId $CorrelationId -Action {
                    Remove-VBRSureBackupJob -Job $fresh -Confirm:$false
                })
            }
            $job = Invoke-SbaVeeamCall -Cmdlet 'Add-VBRSureBackupJob (rebuild)' `
                        -Parameters @{ Name = $jobName; VirtualLab = $lab.Name; ApplicationGroup = [string]$ApplicationGroup.Name } `
                        -CorrelationId $CorrelationId -Action {
                Add-VBRSureBackupJob -Name $jobName `
                    -VirtualLab          $lab `
                    -ApplicationGroup    $ApplicationGroup `
                    -Description         'Managed by SureBackupAutomation. Membership is rewritten before every run - do not edit by hand.' `
                    -MaxConcurrentVMs    $MaxConcurrentVMs `
                    -VerificationOptions $verify `
                    -Force
            }
            $created = $true
            $fresh = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure `
                        -Parameters @{ Name = $jobName } -CorrelationId $CorrelationId -Action {
                Get-VBRSureBackupJob | Where-Object { $_.Name -eq $jobName }
            }
            if ($fresh) { $fresh = @($fresh)[0] }
            $check = Test-SbaVeeamJobWiring -Job $fresh -GroupId ([string]$ApplicationGroup.Id) -ExpectedNames $expectNames
            if (-not $check.Ok) {
                throw (("The SureBackup job for {0} will not hold this machine's application group: {1}. " +
                        'Nothing was started, so the machine stays in the pool for the next run.') -f $lab.Name, $check.Reason)
            }
            Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'The SureBackup job was rebuilt and now holds the application group' `
                -Context @{ job = $jobName; group = [string]$ApplicationGroup.Name }
        } else {
            Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'The SureBackup job took the application group on the second attempt' `
                -Context @{ job = $jobName; group = [string]$ApplicationGroup.Name }
        }
    }

    return [pscustomobject]@{
        Job     = $fresh
        JobId   = if ($fresh) { [string]$fresh.Id } else { $null }
        JobName = $jobName
        Created = $created
        LabName = [string]$lab.Name
    }
}

function Start-SbaVeeamRotationJob {
    <#
    .SYNOPSIS
        Starts a SureBackup job asynchronously and returns its session.
    .DESCRIPTION
        -RunAsync is required: the orchestrator has to poll several labs in
        parallel and stream per-VM progress into the database while the job
        runs.

        Get-VBRSureBackupSession has no -Job filter, so the session is found by
        matching .JobId client-side and taking the newest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Job,
        [string]$RestorePointType,
        [string]$CorrelationId
    )
    if (-not $RestorePointType) { $RestorePointType = [string](Get-SbaSetting -Key 'job.restorePointType') }

    [void](Invoke-SbaVeeamCall -Cmdlet 'Start-VBRSureBackupJob' `
                -Parameters @{ Job = $Job.Name; RestorePointType = $RestorePointType } `
                -CorrelationId $CorrelationId -Action {
        Start-VBRSureBackupJob -Job $Job -RestorePointType $RestorePointType -RunAsync
    })

    # The session may take a moment to register; the caller polls, so return
    # whatever is newest for this job right now (possibly $null).
    return (Get-SbaVeeamLatestSession -JobId ([string]$Job.Id) -CorrelationId $CorrelationId)
}

function Remove-SbaVeeamRotationObjects {
    <#
    .SYNOPSIS
        Removes this tool's SureBackup job and application group for one lab
        once a run is done with it. Returns what was removed.
    .DESCRIPTION
        They used to stay in VBR between runs, one of each per lab, to be
        rewritten by the next run. Asked to remove them at the end of a run
        (02/10/2026): a lab taken out of service to be used by hand would still
        have this tool's job pointing at it -- and a lab with a job on it cannot
        be deleted, which is exactly how the test lab's first removal failed on
        01/10/2026. The next run builds them again: once per lab per run.

        Only ours, found the same way the job write finds it (this lab and the
        ownership description) and the group by its '<prefix> - <lab>' name and
        description. A job with a session still going is left alone -- the
        deadline stop is asynchronous -- and so is its group; the next run
        reuses both.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VbrLabId,
        [Parameter(Mandatory)][string]$LabName,
        [string]$NamePrefix,
        [string]$CorrelationId
    )
    if (-not $NamePrefix) { $NamePrefix = [string](Get-SbaSetting -Key 'job.namePrefix') }
    $removed = New-Object System.Collections.Generic.List[string]
    $jobs = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure -Parameters @{ VirtualLab = $VbrLabId } `
                -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupJob | Where-Object {
            $mine = $false
            try { $mine = ([string]$_.VirtualLab.Id -eq $VbrLabId) } catch {}
            $desc = ''; try { $desc = [string]$_.Description } catch {}
            $mine -and $desc.StartsWith('Managed by SureBackupAutomation')
        }
    })
    $kept = $false
    foreach ($j in $jobs) {
        if (-not $j) { continue }
        $running = $false
        try { $running = [bool]$j.IsRunning } catch {}
        if (-not $running) {
            try { $running = @(Get-VBRSession -Job $j -ErrorAction Stop | Where-Object { -not $_.IsCompleted }).Count -gt 0 } catch {}
        }
        if ($running) {
            $kept = $true
            Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId `
                -Message 'SureBackup job still has a session running; left for the next run' -Context @{ job = [string]$j.Name; lab = $LabName }
            continue
        }
        $ok = Invoke-SbaVeeamCall -Cmdlet 'Remove-VBRSureBackupJob' -AllowFailure -Parameters @{ Job = [string]$j.Name } `
                -CorrelationId $CorrelationId -Action { Remove-VBRSureBackupJob -Job $j -Confirm:$false -ErrorAction Stop; $true }
        if ($ok) { [void]$removed.Add([string]$j.Name) } else { $kept = $true }
    }
    if (-not $kept) {
        $agName = '{0} - {1}' -f $NamePrefix, $LabName
        $groups = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRApplicationGroup' -AllowFailure -Parameters @{ Name = $agName } `
                    -CorrelationId $CorrelationId -Action {
            Get-VBRApplicationGroup | Where-Object {
                $d = ''; try { $d = [string]$_.Description } catch {}
                $_.Name -eq $agName -and $d.StartsWith('Managed by SureBackupAutomation')
            }
        })
        foreach ($g in $groups) {
            if (-not $g) { continue }
            $ok = Invoke-SbaVeeamCall -Cmdlet 'Remove-VBRApplicationGroup' -AllowFailure -Parameters @{ ApplicationGroup = [string]$g.Name } `
                    -CorrelationId $CorrelationId -Action { Remove-VBRApplicationGroup -ApplicationGroup $g -Confirm:$false -ErrorAction Stop; $true }
            if ($ok) { [void]$removed.Add([string]$g.Name) }
        }
    }
    return $removed.ToArray()
}

function Stop-SbaVeeamRotationJob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Job,
        [string]$CorrelationId
    )
    return (Invoke-SbaVeeamCall -Cmdlet 'Stop-VBRSureBackupJob' -AllowFailure `
                -Parameters @{ Job = $Job.Name } -CorrelationId $CorrelationId -Action {
        Stop-VBRSureBackupJob -Job $Job -RunAsync
    })
}

# endregion

# region Results ---------------------------------------------------------------

function Get-SbaVeeamLatestSession {
    <#
    .SYNOPSIS
        Newest SureBackup session for a job id.
    .DESCRIPTION
        Get-VBRSureBackupSession exposes no -Job filter and its .Name is the
        job name (not unique per session), so correlation is client-side on
        .JobId.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$JobId,
        [string]$CorrelationId
    )
    $sessions = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupSession' -AllowFailure `
                    -Parameters @{ JobId = $JobId } -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupSession
    }
    if (-not $sessions) { return $null }
    $match = @($sessions) | Where-Object { [string]$_.JobId -eq $JobId } |
                Sort-Object CreationTime -Descending | Select-Object -First 1
    if (-not $match) { return $null }
    return (ConvertTo-SbaVeeamSessionInfo -Session $match)
}

function ConvertTo-SbaVeeamSessionInfo {
    param([Parameter(Mandatory)]$Session)
    return [pscustomobject]@{
        Id           = [string]$Session.Id
        JobId        = [string]$Session.JobId
        Name         = [string]$Session.Name
        CreationTime = $Session.CreationTime
        EndTime      = $Session.EndTime
        State        = [string]$Session.State
        Result       = [string]$Session.Result
        # State 'Stopped' means finished, not successful -- the outcome is in
        # Result, which stays 'None' while the job is still working.
        IsFinished   = ([string]$Session.State -eq 'Stopped')
        Raw          = $Session
    }
}

function Get-SbaVeeamLabBusyJob {
    <#
    .SYNOPSIS
        The name of a SureBackup job running in a lab right now, or $null.
    .DESCRIPTION
        Veeam lets one SureBackup session hold a lab at a time; a start while
        another job holds it fails with "Virtual lab is in use by job ...".
        Asked before each machine, so a lab somebody else's job is using is
        given up once instead of failing every queued machine in turn.

        Sessions name only their job, so the lab comes from the job. Any job
        counts, ours included: the same job running from another copy of the
        tool holds the lab just as well. $null also when Veeam cannot be read
        -- the start then decides, as it did before this check.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VbrLabId,
        [string]$CorrelationId
    )
    $sessions = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupSession' -AllowFailure `
                    -CorrelationId $CorrelationId -Action { Get-VBRSureBackupSession }
    $running = @(@($sessions) | Where-Object { $_ -and [string]$_.State -ne 'Stopped' })
    # The common case, and the cheap one: nothing running, no job lookup.
    if ($running.Count -eq 0) { return $null }
    $jobs = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure `
                -CorrelationId $CorrelationId -Action { Get-VBRSureBackupJob }
    foreach ($s in $running) {
        foreach ($j in @($jobs)) {
            if (-not $j -or [string]$j.Id -ne [string]$s.JobId) { continue }
            $lab = ''
            try { $lab = [string]$j.VirtualLab.Id } catch {}
            if ($lab -and $lab -eq $VbrLabId) { return [string]$j.Name }
        }
    }
    return $null
}

$script:SbaMountServerCheck = @{}   # repository name -> reason or '' (once a process)

function Get-SbaVeeamMountServerProblem {
    <#
    .SYNOPSIS
        Why the backup's mount server cannot publish it, or $null.
    .DESCRIPTION
        A SureBackup boot is published by the vPower NFS service on the
        repository's mount server. After VBR was upgraded to 13.1 on VBR-01
        (12/10/2026) repo-01 kept vPower NFS 13.0.2.29, Veeam still called
        the pair "compatible", and every machine failed at Publishing with
        "File web-36.vmx doesn't exist" although the file was in the
        restore point and the chain was whole on disk (16/10/2026). Veeam's
        own flag says so: the mount server's Nfs component is not up to date.

        Asked before each machine, answered once per repository a process.
        $null when the repository or its mount server cannot be read (a
        scale-out repository, a Linux mount server without vPower NFS): the
        boot then decides, as before this check.
    #>
    [CmdletBinding()]
    param(
        [string]$RepositoryName,
        [string]$CorrelationId
    )
    if (-not $RepositoryName) { return $null }
    if ($script:SbaMountServerCheck.ContainsKey($RepositoryName)) {
        $c = $script:SbaMountServerCheck[$RepositoryName]
        return $(if ($c) { $c } else { $null })
    }
    $why = ''
    try {
        $repo = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRBackupRepository' -CorrelationId $CorrelationId -Action {
            Get-VBRBackupRepository -Name $RepositoryName -ErrorAction Stop }) | Select-Object -First 1
        $hostId = $(if ($repo) { [string]$repo.MountHostId } else { '' })
        if ($hostId -and $hostId -ne [string][guid]::Empty) {
            $srv = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRServer' -CorrelationId $CorrelationId -Action { Get-VBRServer -ErrorAction Stop } |
                     Where-Object { [string]$_.Id -eq $hostId }) | Select-Object -First 1
            $ph = $(if ($srv) { $srv.GetPhysicalHost() } else { $null })
            if ($ph) {
                $old = @($ph.GetComponents() | Where-Object { $_ -and -not $_.IsUpToDate -and [string]$_.Type -in @('Nfs', 'Transport', 'RestoreProxy') })
                if ($old.Count) {
                    $vbr = ''
                    try { $vbr = [string](Get-Item (Join-Path ([string](Get-ItemProperty 'HKLM:\SOFTWARE\Veeam\Veeam Backup and Replication' -ErrorAction Stop).CorePath) 'Veeam.Backup.Service.exe')).VersionInfo.ProductVersion } catch {}
                    $parts = @($old | ForEach-Object { '{0} {1}' -f $(if ([string]$_.Type -eq 'Nfs') { 'vPower NFS' } else { [string]$_.Type }), $_.Version })
                    $why = ('The Veeam components on {0}, the mount server of repository {1}, are out of date ({2}{3}), so Veeam cannot publish the backup to boot it. In the Veeam console, open Backup Infrastructure > Managed Servers and upgrade {0}.' -f `
                        $srv.Name, $RepositoryName, ($parts -join ', '), $(if ($vbr) { '; this backup server is ' + $vbr } else { '' }))
                    Write-SbaLogWarn -Component 'Veeam' -CorrelationId $CorrelationId -Message 'Mount server components out of date' `
                        -Context @{ repository = $RepositoryName; server = [string]$srv.Name; components = ($parts -join ', '); vbr = $vbr }
                }
            }
        }
    } catch {
        Write-SbaLogInfo -Component 'Veeam' -CorrelationId $CorrelationId -Message 'Mount server check skipped' `
            -Context @{ repository = $RepositoryName; error = $_.Exception.Message }
    }
    $script:SbaMountServerCheck[$RepositoryName] = $why
    return $(if ($why) { $why } else { $null })
}

function Get-SbaVeeamTaskSessions {
    <#
    .SYNOPSIS
        Per-VM verification results for a session.
    .DESCRIPTION
        The six *Status properties are flat on the task session, which maps
        one-to-one onto the run_vm columns. Values come from
        VBRSureBackupTestStatus: Pending, InProgress, Success, Failed, Warning,
        NotRunning, Disabled.

        Task .SessionId is typed string while session .Id is a guid, so any
        comparison between them must cast.

        Type is one of AppGroup, Restore, StagedRestore, Verification. AppGroup
        rows describe dependency VMs, not machines from our rotation, so the
        caller filters on the VM name it actually scheduled.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Session,
        [string]$CorrelationId
    )
    $raw = if ($Session.PSObject.Properties['Raw'] -and $Session.Raw) { $Session.Raw } else { $Session }
    $tasks = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupTaskSession' -AllowFailure `
                -Parameters @{ Session = [string]$Session.Id } -CorrelationId $CorrelationId -Action {
        Get-VBRSureBackupTaskSession -Session $raw
    }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($t in @($tasks)) {
        if (-not $t) { continue }
        $dur = $null
        try {
            if ($t.CreationTime -and $t.EndTime -and $t.EndTime -gt $t.CreationTime) {
                $dur = [int]($t.EndTime - $t.CreationTime).TotalSeconds
            }
        } catch {}
        [void]$out.Add([pscustomobject]@{
            Id             = [string]$t.Id
            SessionId      = [string]$t.SessionId
            VmName         = [string]$t.Name
            Type           = [string]$t.Type
            State          = [string]$t.State
            Result         = [string]$t.Result
            RestorePointId = [string]$t.RestorePointId
            CreationTime   = $t.CreationTime
            EndTime        = $t.EndTime
            DurationSec    = $dur
            Heartbeat      = [string]$t.HeartbeatStatus
            Ping           = [string]$t.PingStatus
            TestScript     = [string]$t.TestScriptStatus
            Validation     = [string]$t.ValidationTestStatus
            VirusScan      = [string]$t.VirusScanStatus
            YaraScan       = [string]$t.YaraScanStatus
        })
    }
    return $out.ToArray()
}

function Get-SbaVeeamMountServers {
    <#
    .SYNOPSIS
        VBR's default Windows and Linux mount servers. Best-effort.
    .DESCRIPTION
        Needed to warn BEFORE a run that malware and YARA scanning cannot
        work. Scanning a Linux guest's backup mounts it on the default LINUX
        mount server, and with none set the verification fails outright with
        "This operation requires a default Linux mount server to be set" --
        which reads like a corrupt backup and is nothing of the kind.

        There is no Get- cmdlet for this. Veeam ships Set-VBRDefaultLinux-
        MountServer and Set-VBRDefaultWindowsMountServer and no getter, so the
        only route is the internal .NET API:

            [Veeam.Backup.Core.SDefaultMountServerHelper]::FindDefaultLinuxMountHost()

        Because it is internal it may change or vanish in a future build, so
        every failure here returns $null for that server rather than throwing.
        A $null means "unknown", and the caller must not turn "unknown" into a
        warning -- see Get-SbaConfigAnomalies, which checks Queried first.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)

    $res = Invoke-SbaVeeamCall -Cmdlet 'SDefaultMountServerHelper::FindDefault*MountHost()' -AllowFailure `
                -CorrelationId $CorrelationId -Action {
        $t   = [Veeam.Backup.Core.SDefaultMountServerHelper]
        $lin = $t::FindDefaultLinuxMountHost()
        $win = $t::FindDefaultWindowsMountHost()
        [pscustomobject]@{
            Queried = $true
            Linux   = $(if ($lin) { [string]$lin.Name } else { $null })
            Windows = $(if ($win) { [string]$win.Name } else { $null })
        }
    }
    if (-not $res) { return [pscustomobject]@{ Queried = $false; Linux = $null; Windows = $null } }
    return $res
}

function Get-SbaVeeamSessionLog {
    <#
    .SYNOPSIS
        Step-by-step log records for a SureBackup session. Best-effort.
    .DESCRIPTION
        There is no supported cmdlet for this -- Get-VBRTaskSessionLog does not
        exist on this build, and Get-VBRScanTaskSessionLog covers scan tasks
        only. The only route is the internal .NET API:

            [Veeam.Backup.Core.CBackupSession]::Get($id).Logger.GetLog().UpdatedRecords

        which yields the records an operator sees in the console ("dc1 -
        Powering on", "dc1 - Heartbeat test", ...) with Status values prefixed
        'E' (ESucceeded / EFailed).

        Because it is internal it may change or vanish in a future build, so
        every failure here is swallowed and returns an empty set: a missing
        step log degrades the History drill-down but must never fail a run or
        lose a verification result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [string]$CorrelationId
    )
    $got = Invoke-SbaVeeamCall -Cmdlet 'CBackupSession::Get().Logger.GetLog()' -AllowFailure `
                    -Parameters @{ SessionId = $SessionId } -CorrelationId $CorrelationId -Action {
        $internal = [Veeam.Backup.Core.CBackupSession]::Get([guid]$SessionId)
        if (-not $internal) { return $null }
        $job = ''; $created = $null
        try { $job = [string]$internal.JobName } catch {}
        try { $created = $internal.CreationTime } catch {}
        return [pscustomobject]@{ Records = @($internal.Logger.GetLog().UpdatedRecords); JobName = $job; Created = $created }
    }
    if (-not $got -or -not $got.Records) { return @() }
    $records = $got.Records

    $out = New-Object System.Collections.Generic.List[object]
    $seq = 0
    foreach ($r in @($records)) {
        if (-not $r) { continue }
        $seq++

        # Every field is probed rather than read directly. These are internal
        # Veeam log records, not a documented contract: EndTime in particular
        # is absent on some records, and under Set-StrictMode a direct read of
        # a missing property is a terminating error -- which would take out the
        # whole step log for a session that otherwise parsed perfectly.
        $title = $null; $status = $null; $start = $null; $end = $null; $upd = $null
        try { $title  = [string]$r.Title }  catch {}
        try { $status = [string]$r.Status } catch {}
        try { $start  = $r.StartTime }      catch {}
        try { $end    = $r.EndTime }        catch {}
        try { $upd    = $r.UpdateTime }     catch {}

        # Normalise the internal 'ESucceeded' style to a plain word so the UI
        # and the digest never have to know about the E prefix.
        $outcome = $status
        if ($status -and $status -match '^E(.+)$') { $outcome = $Matches[1] }

        # These records have no EndTime at all (measured on VBR 13.0.2,
        # 05/10/2026: StartTime, UpdateTime, Status, Title, Cookie, Style...).
        # A record that is over was last updated when it ended, so UpdateTime
        # is its end; a record still running has none yet.
        if (-not $end -and $upd -and @('Succeeded','Failed','Warning') -contains [string]$outcome) { $end = $upd }

        [void]$out.Add([pscustomobject]@{
            Seq       = $seq
            Title     = $title
            Status    = $status
            Outcome   = $outcome
            StartTime = $start
            EndTime   = $end
        })
    }

    # A malware or YARA scan is one line here for as long as it takes -- an
    # hour on a big disk -- with nothing under it. What it is doing is in the
    # job's own log file: where the disks were mounted, each volume as it
    # starts and ends, and what was found. Read from there and set under the
    # scan as its own steps (31/10/2026). Never fatal.
    if ($got.JobName -and @($out | Where-Object { [string]$_.Title -match '(?i)(virus|malware|YARA)' }).Count) {
        try {
            foreach ($x in @(Get-SbaVeeamScanDetail -JobName $got.JobName -Since $got.Created)) {
                $seq++
                [void]$out.Add([pscustomobject]@{ Seq = $seq; Title = $x.Title; Status = 'E' + $x.Outcome; Outcome = $x.Outcome; StartTime = $x.StartTime; EndTime = $x.EndTime })
            }
        } catch {}
    }
    # A failed ping says nothing more in the session log; the job log has the
    # rest (Get-SbaVeeamPingDetail, 19/11/2026). Never fatal.
    if ($got.JobName) {
        foreach ($p in @($out | Where-Object { [string]$_.Outcome -eq 'Failed' -and [string]$_.Title -match '^(.+?) - Running ping test' })) {
            try {
                $vmName = ([string]$p.Title -replace '^(.+?) - Running ping test.*$', '$1')
                foreach ($x in @(Get-SbaVeeamPingDetail -JobName $got.JobName -VmName $vmName -Since $got.Created)) {
                    $seq++
                    [void]$out.Add([pscustomobject]@{ Seq = $seq; Title = $x.Title; Status = 'E' + $x.Outcome; Outcome = $x.Outcome; StartTime = $x.StartTime; EndTime = $x.EndTime })
                }
            } catch {}
        }
    }
    return $out.ToArray()
}

function Get-SbaSureBackupJobLog {
    <#
    .SYNOPSIS
        What the SureBackup job's own log says about one machine of one run,
        cut into Veeam's steps (20/11/2026).
    .DESCRIPTION
        The session log behind "What happened" says one line per step ("dc1 -
        Running test scripts  Succeeded"). The job's own log file writes every
        step of every machine between Begin '<step>' and End '<step>', with
        everything in between: the IP the machine got, the process a script
        ran and its exit code, Veeam's result tables. Measured on VBR 13:

          [14.09.2026 13:52:24.087] <21> [0006] Info (3) [SureBackup] [dc1] [ScriptTests] Begin 'Running test scripts'
          ...
          [14.09.2026 13:52:29.163] <21> [0006] Info (3) [SureBackup] [dc1] [ScriptTests] End 'Running test scripts'

        The job is '<prefix> <machine> @ <lab>' (one before 1.6: '<prefix> -
        <lab>'), its folder is named the way Resolve-SbaVeeamJobLogDir knows,
        and a cut name can be shared, so every folder that fits is read and
        only this machine's lines between its start and end are kept. The
        steps out of the run's time are another run's; the window runs to 20
        minutes after the verdict, for the clean-up Veeam does after it. Veeam's internal
        format, not a contract: anything unexpected gives fewer lines, never
        an error. Veeam archives old logs into zips, so an old run has none.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunVmId)
    $empty = { param($why) [pscustomobject]@{ Found = $false; Why = $why; File = ''; Blocks = @() } }
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT v.name AS vm, l.name AS lab, rv.started_utc AS s, rv.ended_utc AS e FROM run_vm rv JOIN vm v ON v.id = rv.vm_id LEFT JOIN lab l ON l.id = rv.lab_id WHERE rv.id = @i;' -Params @{ i = $RunVmId })
    if (-not $row.Count) { return & $empty 'That machine is not in any run.' }
    $vm = [string]$row[0]['vm']; $lab = [string]$row[0]['lab']
    $from = $null; $to = $null
    try { $from = ([datetime]::Parse([string]$row[0]['s'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)).ToLocalTime().AddMinutes(-2) } catch {}
    try { $to = ([datetime]::Parse([string]$row[0]['e'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)).ToLocalTime().AddMinutes(20) } catch {}
    if (-not $from -or -not $lab) { return & $empty 'This machine never reached a lab, so Veeam wrote nothing about it.' }
    if (-not $to) { $to = (Get-Date).AddMinutes(1) }

    $prefix = [string](Get-SbaSetting -Key 'job.namePrefix')
    if (-not $prefix) { $prefix = 'SureBackupAutomation' }
    $dirs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($jn in @(('{0} {1} @ {2}' -f $prefix, $vm, $lab), ('{0} - {1}' -f $prefix, $lab))) {
        $safe = ($jn -replace '[^\p{L}\p{Nd}._@+\-]', '_')
        foreach ($r in @(Get-SbaVeeamLogRoots | Where-Object Exists)) {
            if ($safe.Length -le 50) {
                $d = Join-Path $r.Path $safe
                if (Test-Path -LiteralPath $d -PathType Container) { [void]$dirs.Add($d) }
            } else {
                $cut = $safe.Substring(0, 45) + '_'
                foreach ($h in @(Get-ChildItem -LiteralPath $r.Path -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name.Length -eq 50 -and $_.Name.StartsWith($cut, [StringComparison]::OrdinalIgnoreCase) })) { [void]$dirs.Add($h.FullName) }
            }
        }
    }
    if (-not $dirs.Count) { return & $empty ('Veeam keeps no log folder for this machine''s job on {0}.' -f $env:COMPUTERNAME) }
    $files = @(foreach ($d in $dirs) { Get-ChildItem -LiteralPath $d -Filter 'Job.*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $from } })
    if (-not $files.Count) { return & $empty 'Veeam has archived or removed the job log of this run (it keeps the newest only).' }

    $inv = [Globalization.CultureInfo]::InvariantCulture
    $rx = New-Object regex ('^\[(\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}:\d{2})[^\]]*\].*?\b(Info|Warning|Error)\s*\(\d+\)\s+\[SureBackup\] \[' + [regex]::Escape($vm) + '\] \[(\w+)\] ?(.*)$')
    $noise = New-Object regex '^(=+|-+|Dump (engine|collector)|Engine (macros|registrator)|\|\s*#\s*\|\s*Extension.*|\|\s*\d+\s*\|\s*\w*\s*\|\s*(Programs|Scripts)\s*\|.*)$'
    $blocks = New-Object System.Collections.Generic.List[object]
    $cur = $null; $depth = 0; $total = 0; $used = ''
    foreach ($f in ($files | Sort-Object LastWriteTime)) {
        $sr = $null
        try {
            $fs = [IO.File]::Open($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
            while ($null -ne ($ln = $sr.ReadLine())) {
                if ($ln.IndexOf('[SureBackup] [', [StringComparison]::Ordinal) -lt 0) { continue }
                $m = $rx.Match($ln)
                if (-not $m.Success) { continue }
                $at = [datetime]::MinValue
                if (-not [datetime]::TryParseExact($m.Groups[1].Value, 'dd.MM.yyyy HH:mm:ss', $inv, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$at)) { continue }
                if ($at -lt $from -or $at -gt $to) { continue }
                $text = $m.Groups[4].Value.TrimEnd(); $phase = $m.Groups[3].Value; $lvl = $m.Groups[2].Value
                $used = $f.Name
                if ($text -match "^Begin '(.+)'$") {
                    if ($depth -eq 0 -or -not $cur) {
                        $cur = [pscustomobject]@{ Label = $Matches[1].Trim(); Phase = $phase; StartUtc = $at.ToUniversalTime().ToString('o'); EndUtc = $null; Lines = (New-Object System.Collections.Generic.List[object]); More = 0 }
                        $blocks.Add($cur); $depth = 1; continue
                    }
                    $depth++
                    $show = $depth - 1
                } elseif ($text -match "^End '(.+)'$") {
                    $depth = [Math]::Max(0, $depth - 1)
                    if ($depth -eq 0 -and $cur) { $cur.EndUtc = $at.ToUniversalTime().ToString('o'); $cur = $null; continue }
                    $show = $depth
                } else { $show = $depth - 1 }
                if (-not $cur) { continue }
                $t = ($text -replace '^\[Simulation\]\s*', '').Trim()
                if (-not $t -or $noise.IsMatch($t)) { continue }
                if ($cur.Lines.Count -ge 250 -or $total -ge 4000) { $cur.More++; continue }
                $cur.Lines.Add([pscustomobject]@{ T = $at.ToString('HH:mm:ss'); L = $lvl; P = $phase; X = $t; D = [Math]::Max(0, $show) }); $total++
            }
        } catch {} finally { if ($sr) { $sr.Dispose() } }
    }
    $out = @($blocks | Where-Object { $_.Lines.Count -or $_.More } | ForEach-Object { $_.Lines = $_.Lines.ToArray(); $_ })
    if (-not $out.Count) { return & $empty 'The job log has nothing about this machine in the time of this run.' }
    return [pscustomobject]@{ Found = $true; Why = ''; File = $used; Blocks = $out }
}

function Get-SbaVeeamLogRoots {
    <#
    .SYNOPSIS
        Where Veeam writes logs on this server, most likely first, each with
        where that came from.
    .DESCRIPTION
        Per KB1825 the folder is moved with the LogDirectory value (String, a
        local path, not present by default) under
        HKLM\SOFTWARE\Veeam\Veeam Backup and Replication; without it the
        default is C:\ProgramData\Veeam\Backup. KB1825 also says some
        components ignore LogDirectory and keep the default, so the default is
        always the second place looked in. The backup server is this machine
        (Get-SbaVbrHostName is always localhost), so its registry is ours.
        A value with %VARIABLES% is expanded; a folder that does not exist is
        still listed, marked, so the page can say so. Never throws.
    #>
    [CmdletBinding()]
    param()
    $out = @()
    $reg = ''
    try {
        $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Veeam\Veeam Backup and Replication')
        if ($k) { try { $reg = [string]$k.GetValue('LogDirectory', '') } finally { $k.Dispose() } }
    } catch {}
    if ($reg) {
        $p = [Environment]::ExpandEnvironmentVariables($reg.Trim().Trim('"')).TrimEnd('\')
        if ($p) { $out += [pscustomobject]@{ Path = $p; Source = 'registry'; Exists = (Test-Path -LiteralPath $p -PathType Container) } }
    }
    $def = (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Veeam\Backup').TrimEnd('\')
    if (-not @($out | Where-Object { $_.Path -ieq $def }).Count) {
        $out += [pscustomobject]@{ Path = $def; Source = 'default'; Exists = (Test-Path -LiteralPath $def -PathType Container) }
    }
    return $out
}

function Get-SbaVeeamLogRoot {
    # The first of Get-SbaVeeamLogRoots: where Veeam is told to write.
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return [string]@(Get-SbaVeeamLogRoots)[0].Path
}

function Resolve-SbaVeeamJobLogDir {
    <#
    .SYNOPSIS
        The folder Veeam writes a job's logs to, or '' when there is none.
    .DESCRIPTION
        Measured on VBR 13 (20/11/2026, 194 folders): every character but
        letters, digits and . _ @ + - becomes "_" ("Backup Job - DC & DNS" ->
        Backup_Job_-_DC___DNS), and a name over 50 characters is cut to 45 with
        "_" and four random characters after it
        (Backup_Job_-_linux_oracle_databases_Oracle_Re_hvvK). Several folders
        can share a cut name; the one written to last is the job's current one.
        Always a direct child of a log folder: the LogDirectory of KB1825
        first, then the default (Get-SbaVeeamLogRoots). Never throws.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$JobName)
    try {
        $safe = ($JobName -replace '[^\p{L}\p{Nd}._@+\-]', '_')
        if (-not $safe -or $safe -match '^\.+$') { return '' }
        foreach ($r in @(Get-SbaVeeamLogRoots | Where-Object Exists)) {
            if ($safe.Length -le 50) {
                $dir = Join-Path $r.Path $safe
                if (Test-Path -LiteralPath $dir -PathType Container) { return $dir }
            }
            if ($safe.Length -lt 45) { continue }
            $cut = $safe.Substring(0, 45) + '_'
            $hit = Get-ChildItem -LiteralPath $r.Path -Directory -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name.Length -eq 50 -and $_.Name.StartsWith($cut, [StringComparison]::OrdinalIgnoreCase) } |
                   Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
        return ''
    } catch { return '' }
}

function Resolve-SbaSureBackupJobLog {
    <#
    .SYNOPSIS
        The log folder of the SureBackup job that verified one machine of one
        run (21/11/2026), and what is known about the run's time.
    .DESCRIPTION
        History's "Logs" used to open the machine's BACKUP job folder. A
        failed verification is explained by the SureBackup job: Veeam names it
        '<prefix> <machine> @ <lab>' (before 1.6: '<prefix> - <lab>', shared by
        the lab's machines), and its folder is named the way
        Resolve-SbaVeeamJobLogDir knows -- a long name is cut to 45 characters
        plus "_" and four random ones, and one cut name can be several folders.
        Of those, the folder whose job log was written first after the run
        started is the run's; with none, the newest. Never throws; Dir is ''
        when there is no folder, and Why says what is known.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunVmId)
    $none = { param($why, $jn, $vm, $lab) [pscustomobject]@{ Found = $false; Why = $why; JobName = [string]$jn; Dir = ''; Legacy = $false; Vm = [string]$vm; Lab = [string]$lab; From = $null; To = $null } }
    try {
        $row = @(Invoke-SbaDbQuery -Sql 'SELECT v.name AS vm, l.name AS lab, rv.started_utc AS s, rv.ended_utc AS e FROM run_vm rv JOIN vm v ON v.id = rv.vm_id LEFT JOIN lab l ON l.id = rv.lab_id WHERE rv.id = @i;' -Params @{ i = $RunVmId })
        if (-not $row.Count) { return $null }
        $vm = [string]$row[0]['vm']; $lab = [string]$row[0]['lab']
        if (-not $lab) { return & $none 'This machine never reached a lab, so no SureBackup job ran for it.' '' $vm '' }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $ds = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
        $from = $null; $to = $null
        try { $from = ([datetime]::Parse([string]$row[0]['s'], $inv, $ds)).ToLocalTime().AddMinutes(-2) } catch {}
        try { $to = ([datetime]::Parse([string]$row[0]['e'], $inv, $ds)).ToLocalTime().AddMinutes(20) } catch {}
        $prefix = [string](Get-SbaSetting -Key 'job.namePrefix')
        if (-not $prefix) { $prefix = 'SureBackupAutomation' }
        $names = @(('{0} {1} @ {2}' -f $prefix, $vm, $lab), ('{0} - {1}' -f $prefix, $lab))
        $roots = @(Get-SbaVeeamLogRoots | Where-Object Exists)
        for ($n = 0; $n -lt $names.Count; $n++) {
            $safe = ($names[$n] -replace '[^\p{L}\p{Nd}._@+\-]', '_')
            $cands = @()
            foreach ($r in $roots) {
                if ($safe.Length -le 50) {
                    $d = Join-Path $r.Path $safe
                    if (Test-Path -LiteralPath $d -PathType Container) { $cands += $d }
                } else {
                    $cut = $safe.Substring(0, 45) + '_'
                    foreach ($h in @(Get-ChildItem -LiteralPath $r.Path -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name.Length -eq 50 -and $_.Name.StartsWith($cut, [StringComparison]::OrdinalIgnoreCase) })) { $cands += $h.FullName }
                }
            }
            if (-not $cands.Count) { continue }
            $scored = @(foreach ($c in $cands) {
                $first = $null
                # Select-Object, never @(...)[0]: an empty array indexed throws under strict mode.
                if ($from) { $first = Get-ChildItem -LiteralPath $c -Filter 'Job.*.log' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $from } | Sort-Object LastWriteTime | Select-Object -First 1 }
                [pscustomobject]@{ Dir = $c; First = $(if ($first) { $first.LastWriteTime } else { [datetime]::MaxValue }); Last = (Get-Item -LiteralPath $c).LastWriteTime }
            })
            $hit = $scored | Where-Object { $_.First -lt [datetime]::MaxValue } | Sort-Object First | Select-Object -First 1
            if (-not $hit) { $hit = $scored | Sort-Object Last -Descending | Select-Object -First 1 }
            return [pscustomobject]@{ Found = $true; Why = ''; JobName = $names[$n]; Dir = [string]$hit.Dir; Legacy = ($n -eq 1); Vm = $vm; Lab = $lab; From = $from; To = $to }
        }
        $r = & $none ('Veeam keeps no log folder for "{0}" on {1}.' -f $names[0], $env:COMPUTERNAME) $names[0] $vm $lab
        $r.From = $from; $r.To = $to
        return $r
    } catch { return & $none ('The log folder could not be looked up: ' + $_.Exception.Message) '' '' '' }
}

function Get-SbaVeeamJobLogFiles {
    # The job's own log and the logs about one machine (Task.<vm>.*, Agent.*.<vm>.*),
    # newest first; with no machine, every file in the folder.
    param([string]$Dir, [string]$VmName)
    $all = @(Get-ChildItem -LiteralPath $Dir -File -Recurse -ErrorAction SilentlyContinue)
    if ($VmName) {
        $v = '.' + ($VmName -replace '[^\p{L}\p{Nd}._@+\-]', '_') + '.'
        $all = @($all | Where-Object { $_.Name -like 'Job.*' -or $_.Name.IndexOf($v, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    return @($all | Sort-Object LastWriteTime -Descending)
}

function Get-SbaVeeamJobLogInfo {
    <#
    .SYNOPSIS
        Where a backup job's logs are on this server, and the newest of them
        about one machine (20/11/2026, for a failed machine in History).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$JobName, [string]$VmName,
          # A folder already found (the SureBackup job's, 21/11/2026); with none, the job name is looked up.
          [string]$Dir,
          # The end of the run's time: a job log created after it belongs to a later run of the job.
          [Nullable[datetime]]$RunEnd)
    $roots = @(Get-SbaVeeamLogRoots)
    $dir = if ($PSBoundParameters.ContainsKey('Dir')) { $Dir } else { Resolve-SbaVeeamJobLogDir -JobName $JobName }
    $files = @()
    if ($dir) {
        $files = @(Get-SbaVeeamJobLogFiles -Dir $dir -VmName $VmName | Select-Object -First 12 | ForEach-Object {
            $later = ($null -ne $RunEnd -and $_.Name -like 'Job.*' -and $_.CreationTime -gt $RunEnd)
            [pscustomobject]@{ Name = $_.FullName.Substring($dir.Length + 1); Bytes = [long]$_.Length; ModifiedUtc = $_.LastWriteTimeUtc.ToString('o'); Later = [bool]$later }
        })
    }
    $inRoot = if ($dir) { @($roots | Where-Object { $dir.StartsWith($_.Path + '\', [StringComparison]::OrdinalIgnoreCase) })[0] } else { $roots[0] }
    return [pscustomobject]@{
        JobName = $JobName; VmName = [string]$VmName; Server = $env:COMPUTERNAME
        # Which log folder it is in and why: LogDirectory (KB1825) or the default.
        Root = [string]$inRoot.Path; RootSource = [string]$inRoot.Source
        Roots = $roots
        Path = $(if ($dir) { $dir } else { Join-Path $roots[0].Path ($JobName -replace '[^\p{L}\p{Nd}._@+\-]', '_') })
        Found = [bool]$dir; Files = $files
    }
}

function New-SbaVeeamJobLogZip {
    <#
    .SYNOPSIS
        A zip of a backup job's log and the machine's own logs from the last
        30 days (at most 150 MB), in a temp file the caller deletes. $null when
        the folder is not there.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$JobName, [string]$VmName, [string]$Dir)
    $dir = if ($PSBoundParameters.ContainsKey('Dir')) { $Dir } else { Resolve-SbaVeeamJobLogDir -JobName $JobName }
    if (-not $dir) { return $null }
    $since = (Get-Date).AddDays(-30); $cap = 150MB; $sum = 0L
    $pick = foreach ($f in @(Get-SbaVeeamJobLogFiles -Dir $dir -VmName $VmName)) {
        if ($f.LastWriteTime -lt $since) { continue }
        if ($sum + $f.Length -gt $cap) { continue }
        $sum += $f.Length; $f
    }
    $zipPath = Join-Path ([IO.Path]::GetTempPath()) ('sba-joblogs-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.zip')
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($f in @($pick)) {
            $e = $zip.CreateEntry($f.FullName.Substring($dir.Length + 1).Replace('\', '/'), [IO.Compression.CompressionLevel]::Optimal)
            $out = $e.Open()
            try {
                # Veeam may be writing it: opened shared, as the log reader does.
                $in = [IO.File]::Open($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
                try { $in.CopyTo($out) } finally { $in.Dispose() }
            } catch {} finally { $out.Dispose() }
        }
    } finally { $zip.Dispose() }
    return $zipPath
}

function Read-SbaVeeamJobLogTail {
    <#
    .SYNOPSIS
        The last 4 MB of a job's own log file on this server ("<log folder>\
        <job name>\Job.<job>.log", spaces as underscores), or '' when there is
        none. Veeam is writing it, so it is opened shared. Never throws.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$JobName)
    try {
        # Found the way Veeam names it (20/11/2026): this tool's job names are
        # longer than 50 characters, so the plain name never matched and the
        # ping detail was silently missing for every one of them.
        $dir = Resolve-SbaVeeamJobLogDir -JobName $JobName
        if (-not $dir) { return '' }
        $file = Get-ChildItem -LiteralPath $dir -Filter 'Job.*.log' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $file) { return '' }
        $fs = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            $take = [Math]::Min($fs.Length, 4MB)
            [void]$fs.Seek(-$take, [IO.SeekOrigin]::End)
            $buf = New-Object byte[] $take
            $n = $fs.Read($buf, 0, $take)
            return [Text.Encoding]::UTF8.GetString($buf, 0, $n)
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Get-SbaVeeamPingDetail {
    <#
    .SYNOPSIS
        What a SureBackup job's own log says about a ping test that failed, as
        one step "<vm> - Ping detail: <what> | <lines>".
    .DESCRIPTION
        Veeam's session log says only "dc1 - Running ping test(s)  Failed",
        which cannot tell a guest that does not answer from a backup server
        with no route to the lab (customer bundle 19/11/2026: seven failures,
        every one in a lab of another vCenter, and nothing to say why). The
        job log has the rest, measured on VBR 13 (19/11/2026):

          [CAutoRouteCreator] Trying to create route 172.24.1.0 255.255.255.0 10.0.0.104
          [SureBackup] [Route] Command line: "route.exe add 172.24.1.0 mask ... 10.0.0.104" (exit code: 0)
          [SureBackup] [Route] [Console] [Line 1]  OK!
          [CAutoRouteCreator] Route 172.24.1.0 255.255.255.0 10.0.0.104 was created successfully
          [SureBackup] [dc1] [PingTest] Network adapter 1: name VM Network, usable
          [SureBackup] [dc1] [PingTest] [Simulation] Pinging 172.24.1.200 [172.24.1.200]:
          [SureBackup] [dc1] [PingTest] [Simulation] Reply from 172.24.1.200: ...
          [SureBackup] [dc1] [PingTest] [Simulation]     Packets: Sent = 4, Received = 4, Lost = 0 (0% loss),
          [SureBackup] [dc1] [PingTest] | 1 | 10.0.0.200 | 172.24.1.200 | Passed |  |

        Veeam does not fail the job when the route cannot be added
        (TreatAddRouteProblemAsFailure is False by default), so that line is
        the one to look for. Kept: the route lines, the machine's adapters,
        what each ping got back (each kind of answer once), the packet count
        and Veeam's result table. Its wording is Veeam's own, not a contract:
        anything unexpected yields fewer lines, never an error.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$JobName, [Parameter(Mandatory)][string]$VmName, $Since)
    $text = Read-SbaVeeamJobLogTail -JobName $JobName
    if (-not $text) { return @() }
    # Not "$since": PowerShell names ignore case, so that cleared -Since and
    # no line was ever skipped (22/12/2026).
    $from = $null
    if ($Since) { try { $from = ([datetime]$Since).AddMinutes(-1) } catch {} }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $vmTag = '[' + $VmName + '] [PingTest]'
    $route = New-Object System.Collections.Generic.List[string]
    $ping  = New-Object System.Collections.Generic.List[string]
    $seen  = New-Object 'System.Collections.Generic.HashSet[string]'
    $rows  = New-Object System.Collections.Generic.List[object]
    $first = $null; $lastAt = $null
    $afterAdd = $false; $inPing = $false
    foreach ($ln in ($text -split "`r?`n")) {
        if ($ln -notmatch '^\[(\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}:\d{2})') { continue }
        $at = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($Matches[1], 'dd.MM.yyyy HH:mm:ss', $inv, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$at)) { continue }
        if ($from -and $at -lt $from) { continue }
        $hm = $at.ToString('HH:mm:ss')
        # Each attempt to add the route starts a new group; only the last one
        # before the ping is kept.
        if ($ln -match '\[CAutoRouteCreator\] (Trying to create route \S+ \S+ \S+)$') {
            if (-not $inPing) { $route.Clear() }
            [void]$route.Add($hm + ' ' + $Matches[1].Trim()); $afterAdd = $false; continue
        }
        if ($ln -match '\[CAutoRouteCreator\] (Route .+|.*(?i:fail|error|cannot|could not).*)$') {
            if (-not $inPing) { [void]$route.Add($hm + ' ' + $Matches[1].Trim()) }; $afterAdd = $false; continue
        }
        if ($ln -match '\[Route\] Command line: "(route(?:\.exe)? add [^"]+)" \(exit code: (-?\d+)\)') {
            if (-not $inPing) { [void]$route.Add(('{0} {1} (exit code {2})' -f $hm, $Matches[1], $Matches[2])) }; $afterAdd = $true; continue
        }
        if ($afterAdd -and $ln -match '\[Route\] \[Console\] \[Line \d+\]\s*(\S.*)$') {
            if (-not $inPing) { [void]$route.Add($hm + '   ' + $Matches[1].Trim()) }; $afterAdd = $false; continue
        }
        $i = $ln.IndexOf($vmTag, [StringComparison]::OrdinalIgnoreCase)
        if ($i -lt 0) { continue }
        $rest = $ln.Substring($i + $vmTag.Length).Trim()
        # A new ping test of this machine (an earlier session in the same
        # file, or a retry): only the last one counts.
        if ($rest -match "^Begin 'Running ping test") {
            $ping.Clear(); $rows.Clear(); $seen.Clear(); $first = $null; $inPing = $true; continue
        }
        if ($rest -match "^End 'Running ping test") { $inPing = $false; continue }
        if ($rest -match '^\|\s*(\d+)\s*\|\s*([^|]*)\|\s*([^|]*)\|\s*([^|]*)\|\s*([^|]*)\|') {
            $rows.Add([pscustomobject]@{ N = $Matches[1]; Ip = $Matches[2].Trim(); Masq = $Matches[3].Trim(); State = $Matches[4].Trim(); Reason = $Matches[5].Trim() }); continue
        }
        $rest = ($rest -replace '^\[Simulation\]\s*', '').Trim()
        if (-not $rest -or $rest -match '^(=+|Dump |> |\| #|Begin |Approximate|Minimum|Ping statistics|Results:|Summary:)') { continue }
        if (-not $first) { $first = $at }
        $lastAt = $at
        # Each kind of answer once: "Reply from x: bytes=0 time<1ms" four times says nothing more.
        $key = ($rest -replace '[\d.]+', '#')
        if ($seen.Add($key)) { [void]$ping.Add($hm + ' ' + ($rest -replace '\s{2,}', ' ')) }
    }
    if (-not $ping.Count -and -not $rows.Count) { return @() }
    $bad = @($rows | Where-Object { $_.State -and $_.State -notmatch '(?i)^passed' })
    $head = if ($bad.Count) {
        (@($bad | ForEach-Object { '{0} (seen from here as {1}): {2}{3}' -f $_.Ip, $_.Masq, $_.State, $(if ($_.Reason) { ', ' + $_.Reason } else { '' }) }) -join '; ')
    } elseif ($rows.Count) { 'Veeam''s ping result: ' + (@($rows | ForEach-Object { '{0} {1}' -f $_.Ip, $_.State }) -join ', ') }
    else { 'What Veeam''s job log says about the ping' }
    $lines = New-Object System.Collections.Generic.List[string]
    if ($route.Count) { foreach ($r in $route) { [void]$lines.Add($r) } } else { [void]$lines.Add('No route to the lab''s masquerade network was added in this session.') }
    foreach ($x in @($ping | Select-Object -First 10)) { [void]$lines.Add($x) }
    $detail = (($lines | ForEach-Object { if ($_.Length -gt 240) { $_.Substring(0, 240) + '...' } else { $_ } }) -join ' / ') -replace '\|', '/'
    return @([pscustomobject]@{ Title = ('{0} - Ping detail: {1} | {2}' -f $VmName, ($head -replace '\|', '/'), $detail)
                                Outcome = $(if ($bad.Count -or -not $rows.Count) { 'Failed' } else { 'Succeeded' })
                                StartTime = $first; EndTime = $lastAt })
}

function Get-SbaVeeamScanDetail {
    <#
    .SYNOPSIS
        A SureBackup session's malware and YARA scans, volume by volume, from
        the job's log file on this server.
    .DESCRIPTION
        Veeam's session log says only "dc1 - Scanning for viruses" until the
        scan is over. Its job log ("<log folder>\<job name>\Job.<job>.log",
        the job name with spaces as underscores) has the rest, measured on
        VBR 13 (31/10/2026):

          Searching for available antiviruses on host repo-01
          [SureBackup] [dc1] [ScanForVirus] Begin '[C:] Scanning...'
          [SureBackup] [dc1] [ScanForVirus] End '[F:] Content scan has been completed'
          [SureBackup] [dc1] [ScanForVirus] [F:] No threats detected

        Returned as steps titled "<vm> - Scan detail: <what> | <detail>"
        (worded by ConvertTo-SbaStepView): the server the disks were mounted
        on, then one per volume -- running while it is scanned, then its
        result. Lines older than the session (-Since, Veeam's local time) are
        an earlier session's and are skipped. The log is Veeam's internal
        format: anything unexpected yields fewer steps, never an error.

        A YARA scan's lines are tagged [YARAScan], not [Scan...] -- until
        22/12/2026 none of them were read. Measured that day on VBR 13.2
        (app-01, runs 235 and 236):

          [SureBackup] [app-01] [YARAScan] Begin '[C:] Scanning...'
          [SureBackup] [app-01] [YARAScan] [SureBackup] [app-01] [YARAScan] [C:] YARA scan has encountered a match
          [SureBackup] [app-01] [YARAScan] Found a YARA rule match
          [SureBackup] [app-01] [YARAScan] Found a YARA rule match with the SuppressMalwareDetectionNotification tag

        The prefix can repeat, and the last two name no volume: they become a
        step of their own, Failed for a match (Veeam marks the restore point
        Infected) and Warning for a rule tagged to suppress the alert (Veeam
        warns and marks nothing). Which files matched is not in this log; it
        is in the mount server's (Antivirus\YARA-Volume*.log under
        FLRSessions\Windows, in the folder named after the machine).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$JobName, $Since)
    $text = Read-SbaVeeamJobLogTail -JobName $JobName
    if (-not $text) { return @() }
    # Not "$since": see Get-SbaVeeamPingDetail.
    $from = $null
    if ($Since) { try { $from = ([datetime]$Since).AddMinutes(-1) } catch {} }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $vols = [ordered]@{}; $hosts = [ordered]@{}; $yaraHit = [ordered]@{}; $virusHit = [ordered]@{}
    # The malware engine: Veeam Threat Hunter (VBR's DetectionEngine, 12.3+)
    # shows in the antivirus service options; anything else is the mount
    # server's own antivirus, as before.
    $engine = $null
    $volName = { param($v) if ($v -match '^[A-Za-z]:$') { $v } else { 'a volume without a letter' } }
    foreach ($ln in ($text -split "`r?`n")) {
        if ($ln -notmatch '^\[(\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}:\d{2})') { continue }
        $at = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($Matches[1], 'dd.MM.yyyy HH:mm:ss', $inv, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$at)) { continue }
        if ($from -and $at -lt $from) { continue }
        if ($ln -match 'Searching for available antiviruses on host (\S+)') { $hosts['virus'] = @{ Host = $Matches[1]; At = $at }; continue }
        if ($ln -match '\[CAntivirusServiceOptions\].*EngineFolder: \[[^\]]*Threat Hunter') { $engine = 'Veeam Threat Hunter'; continue }
        if ($ln -notmatch '\[SureBackup\] \[([^\]]+)\] \[(Scan\w*|\w*Scan)\] (.+)$') { continue }
        # All three groups first: the -match on the tag below replaces
        # $Matches when it succeeds, which left every YARA line without a rest.
        $vm = $Matches[1]; $tag = $Matches[2]; $rest = $Matches[3]
        $kind = $(if ($tag -match '(?i)yara') { 'YARA' } else { 'virus' })
        # Veeam sometimes writes the prefix twice.
        $rest = ($rest -replace '^(\[SureBackup\] \[[^\]]+\] \[\w+\] )+', '').Trim()
        if ($kind -eq 'YARA' -and $rest -match '^Found a YARA rule match(.*)$') {
            $yaraHit[$vm] = @{ Suppressed = ($Matches[1] -match 'SuppressMalwareDetectionNotification'); At = $at }
            continue
        }
        # Measured 22/12/2026 (run 237, Threat Hunter): "[C:] Threat has been
        # detected" for the volume, then "Threat was detected." for the machine.
        if ($kind -eq 'virus' -and $rest -match '^Threat was detected') { $virusHit[$vm] = @{ At = $at }; continue }
        if ($rest -match "^Begin '\[([^\]]+)\] Scanning") {
            $k = $vm + '|' + $kind + '|' + $Matches[1]
            $vols[$k] = @{ Vm = $vm; Kind = $kind; Vol = (& $volName $Matches[1]); Start = $at; End = $null; Result = $null }
        } elseif ($rest -match "^End '\[([^\]]+)\]") {
            $k = $vm + '|' + $kind + '|' + $Matches[1]
            if ($vols.Contains($k)) { $vols[$k].End = $at }
        } elseif ($rest -match '^\[([^\]]+)\] (.+)$') {
            # The result names the volume with braces where Begin used parentheses.
            $id = $Matches[1] -replace '^Volume\{(.+)\}$', 'Volume($1)'; $what = $Matches[2].Trim()
            $k = $vm + '|' + $kind + '|' + $id
            if ($vols.Contains($k)) { $vols[$k].Result = $what; if (-not $vols[$k].End) { $vols[$k].End = $at } }
        }
    }
    $out = New-Object System.Collections.Generic.List[object]
    $vmOf = @($vols.Values | ForEach-Object { $_.Vm } | Select-Object -Unique)
    if ($hosts.Contains('virus') -and $vmOf.Count) {
        $h = $hosts['virus']
        # Veeam writes "Searching for available antiviruses" for a YARA-only
        # scan as well, which uses no antivirus.
        $kinds = @($vols.Values | ForEach-Object { $_.Kind } | Select-Object -Unique)
        $av = $(if ($engine) { $engine } else { 'that server''s antivirus' })
        $t = if ($kinds -contains 'virus' -and $kinds -contains 'YARA') { '{0} - Scan detail: Mounted the disks on {1} for the malware and YARA scans | Veeam scans the backup''s disks there, with {2} and with the YARA rule, before the copy boots.' }
             elseif ($kinds -contains 'virus')                         { '{0} - Scan detail: Mounted the disks on {1} for the malware scan | Veeam scans the backup''s disks there with {2}, before the copy boots.' }
             else                                                      { '{0} - Scan detail: Mounted the disks on {1} for the YARA scan | Veeam scans the backup''s disks there with the YARA rule, before the copy boots.' }
        [void]$out.Add([pscustomobject]@{ Title = ($t -f $vmOf[0], $h.Host, $av)
                                          Outcome = 'Succeeded'; StartTime = $h.At; EndTime = $h.At })
    }
    foreach ($v in $vols.Values) {
        $what = $(if ($v.Kind -eq 'YARA') { 'YARA, ' } else { '' }) + $(if ($v.Vol -match '^[A-Za-z]:$') { $v.Vol } else { 'A volume without a letter:' })
        if (-not $v.End) {
            [void]$out.Add([pscustomobject]@{ Title = ('{0} - Scan detail: Scanning {1}{2} | Started at {3}.' -f $v.Vm, $(if ($v.Kind -eq 'YARA') { 'with the YARA rules: ' } else { '' }), $v.Vol, $v.Start.ToString('HH:mm'))
                                              Outcome = 'None'; StartTime = $v.Start; EndTime = $null })
            continue
        }
        $clean = (-not $v.Result) -or ($v.Result -match '(?i)^no (threats|matches)')
        $res = if (-not $v.Result) { 'finished' }
               elseif ($v.Kind -eq 'YARA' -and $v.Result -match '(?i)encountered a match') { 'the rule matched here' }
               elseif ($v.Kind -eq 'virus' -and $v.Result -match '(?i)threat has been detected') { 'a threat was found here' }
               elseif ($clean) { $v.Result.Substring(0, 1).ToLowerInvariant() + $v.Result.Substring(1).TrimEnd('.') } else { $v.Result.TrimEnd('.') }
        [void]$out.Add([pscustomobject]@{ Title = ('{0} - Scan detail: {1} {2}' -f $v.Vm, $what, $res)
                                          Outcome = $(if ($clean) { 'Succeeded' } else { 'Warning' }); StartTime = $v.Start; EndTime = $v.End })
    }
    foreach ($vm in @($yaraHit.Keys)) {
        $h = $yaraHit[$vm]
        $where = 'The files that matched are listed on the mount server that scanned the disks, in Veeam''s log folder under FLRSessions\Windows, in the folder named after the machine: Antivirus\YARA-Volume*.log.'
        $t = if ($h.Suppressed) {
            '{0} - Scan detail: The YARA rule matched; the rule asks Veeam not to raise an alert | Veeam reported a warning and did not mark the restore point infected, because the rule carries the SuppressMalwareDetectionNotification tag. {1}' -f $vm, $where
        } else {
            '{0} - Scan detail: The YARA rule matched | Veeam marked this restore point Infected. {1}' -f $vm, $where
        }
        [void]$out.Add([pscustomobject]@{ Title = $t; Outcome = $(if ($h.Suppressed) { 'Warning' } else { 'Failed' }); StartTime = $h.At; EndTime = $h.At })
    }
    foreach ($vm in @($virusHit.Keys)) {
        $h = $virusHit[$vm]
        $who = $(if ($engine) { $engine } else { 'The mount server''s antivirus' })
        $log = $(if ($engine) { 'Antivirus\Veeam_Threat_Hunter-Volume*.log' } else { 'the Antivirus folder' })
        $t = '{0} - Scan detail: The malware scan found a threat | {1} reported an infected file, and Veeam recorded a malware detection (Infected) for this machine. The files and the threat names are listed on the mount server that scanned the disks, in Veeam''s log folder under FLRSessions\Windows, in the folder named after the machine: {2}.' -f $vm, $who, $log
        [void]$out.Add([pscustomobject]@{ Title = $t; Outcome = 'Failed'; StartTime = $h.At; EndTime = $h.At })
    }
    return $out.ToArray()
}

# region Protected machines (licence-independent inventory source) -------------
#
# Everything here exists because the VBR REST API is an Enterprise Plus / VUL
# feature. On any lesser edition VBR accepts the login, answers
# /api/v1/serverInfo, and then returns HTTP 400 "License restrictions apply."
# for every endpoint that carries data -- so the tool can authenticate
# perfectly and still see zero protected machines. Measured on a customer
# bundle 2026-09-16 (VBR 13.0.2.29).
#
# The local Veeam PowerShell module has no such gate, and it carries MORE than
# REST did rather than less. Per restore point, COib.AuxData holds the MoRef,
# the owning vCenter, the disk capacity and the vCPU count -- three of which
# REST made us pay extra calls for, and one (vCPU) that the entire 332-path
# REST spec does not expose at all. So this is the primary source now, and
# REST is the fallback rather than the other way round.
#
# Measured cost on this server: 20 VMware backups, 620 restore points, 38
# machines in ~18 s. The REST path needed two calls PER MACHINE for the same
# result.

function Get-SbaVeeamProtectedVms {
    <#
    .SYNOPSIS
        Every VMware machine VBR holds a backup of, with its latest restore
        point, read through the Veeam PowerShell module.
    .DESCRIPTION
        Returns the same normalised record as the REST source, so
        Update-SbaVmInventory does not care which one it got.

        Four findings from measuring this against a live VBR 13.0.2.29, each
        of them load-bearing:

        1. Get-VBRRestorePoint with no -Backup returns an INCOMPLETE set: 351
           points against 620 from the per-backup loop, and 37 machines
           against 38. It looks like the fast path and silently loses a
           machine, so the loop stays.

        2. AuxData.MemSizeMb is a DataSize whose numeric value is BYTES, not
           MiB, despite the name: a 2 GiB machine reads 2147483648. Used as
           MiB it would report 2 PiB of RAM and wreck every placement budget.
           EffectiveMemoryMb (Int64, plain MiB) is the field that means what
           it says.

        3. Restore points belonging to agent backups reach this loop with an
           empty VmMoRef -- one chain here contributes 78 of them. A machine
           with no MoRef has no identity in this product, so the absence is
           the filter.

        4. Oracle/SQL log backup chains are typed EVmware but yield 0 restore
           points from Get-VBRRestorePoint, so they need no exclusion list.
           CBackup.JobId is 00000000-... on imported and orphaned chains,
           which is recorded as no job rather than as a zero GUID.
    #>
    [CmdletBinding()]
    param(
        [string]$CorrelationId,
        [scriptblock]$Progress
    )

    $backups = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRBackup' -CorrelationId $CorrelationId -Action {
        Get-VBRBackup
    })

    # Jobs are read once, up front: the per-restore-point job resolution below
    # needs the names, and the never-backed-up pass at the end needs the object
    # lists. Two uses, one call.
    $jobs = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRJob' -AllowFailure -CorrelationId $CorrelationId -Action {
        Get-VBRJob -WarningAction SilentlyContinue
    })
    $jobNames = @{}
    foreach ($j in $jobs) {
        if (-not $j) { continue }
        try { $jobNames[[string]$j.Id] = [string]$j.Name } catch {}
    }

    # Platform is read off the backup rather than the restore point so a whole
    # chain is skipped in one test instead of per point.
    $viBackups = New-Object System.Collections.Generic.List[object]
    foreach ($b in $backups) {
        $plat = ''
        try { $plat = [string]$b.BackupPlatform.Platform } catch {}
        if ($plat -ne 'EVmware') { continue }
        [void]$viBackups.Add($b)
    }

    # Machines already known to carry malware are marked, not hidden: the
    # operator decides. The cmdlet lists only DETECTED objects, so an empty
    # result means nothing is flagged, never that the check did not run.
    $infected = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRMalwareDetectionObject' -AllowFailure `
                        -CorrelationId $CorrelationId -Action { Get-VBRMalwareDetectionObject })) {
        if (-not $m) { continue }
        foreach ($f in 'ObjectName', 'Name', 'VmName') {
            try { if ($m.PSObject.Properties[$f] -and $m.$f) { [void]$infected.Add([string]$m.$f) } } catch {}
        }
    }

    # Keyed by vCenter + MoRef, because a MoRef is unique only within one
    # vCenter -- the same reasoning as Get-SbaVmKey, applied while grouping.
    $byVm     = @{}
    $zeroPoint = @{}
    $index     = 0
    $every = [Math]::Max(1, [int][Math]::Ceiling($viBackups.Count / 50.0))

    foreach ($b in $viBackups) {
        $index++
        if ($Progress -and ($index % $every -eq 0 -or $index -eq $viBackups.Count)) {
            & $Progress @{
                type = 'tick'; key = 'vbr'; done = $index
                total = $viBackups.Count; detail = [string]$b.Name
            }
        }

        $points = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRRestorePoint' -AllowFailure `
                        -Parameters @{ Backup = [string]$b.Name } -CorrelationId $CorrelationId -Action {
            Get-VBRRestorePoint -Backup $b
        })
        if ($points.Count -eq 0) { continue }

        # The CHAIN's job, which is not necessarily the job that made any given
        # restore point in it -- one chain here holds points written by several
        # jobs, and CBackup.JobId is 00000000-... on it entirely. Kept only as
        # the fallback; the real answer is per point, below.
        $chainJobId = $null
        try {
            $jid = [string]$b.JobId
            if ($jid -and $jid -ne '00000000-0000-0000-0000-000000000000') { $chainJobId = $jid }
        } catch {}
        $chainJobName = ''
        try { $chainJobName = [string]$b.JobName } catch {}
        $backupId = ''
        try { $backupId = [string]$b.Id } catch {}

        foreach ($rp in $points) {
            if (-not $rp) { continue }
            $aux = $null
            try { $aux = $rp.AuxData } catch {}
            if (-not $aux) { continue }

            $moref = ''
            try { $moref = [string]$aux.VmMoRef } catch {}
            if (-not $moref) { continue }                     # agent chains land here
            $plat = ''
            try { $plat = [string]$aux.Platform } catch {}
            if ($plat -ne 'EVmware') { continue }

            $vc = ''
            try { $vc = ([string]$aux.HostName).Trim() } catch {}
            $key = '{0}|{1}' -f $vc.ToLowerInvariant(), $moref

            if (-not $byVm.ContainsKey($key)) {
                $byVm[$key] = [ordered]@{
                    MoRef          = $moref
                    VCenter        = $vc
                    Count          = 0
                    Latest         = $null
                    LatestBackupId = $null
                    LatestJobId    = $null
                    LatestJobName  = $null
                }
            }
            $slot = $byVm[$key]
            $slot.Count++

            $isNewer = $false
            if (-not $slot.Latest) {
                $isNewer = $true
            } else {
                try { $isNewer = ([datetime]$rp.CreationTimeUtc -gt [datetime]$slot.Latest.CreationTimeUtc) } catch {}
            }
            if ($isNewer) {
                # Which job actually wrote THIS point. The disk id is a
                # composite whose first segment is the job id
                # ('d9e9ec03-...:341f46dd-...:2000:018fba66-...'), the same
                # field the REST source reads as disks[].uid and the only one
                # that carries the job down to restore-point level.
                #
                # It matters more than it looks: on this server 36 of 37
                # machines live in one chain whose own JobId is all zeros, so
                # trusting the chain left every machine with no job at all and
                # a job NAME belonging to the chain rather than to the backup
                # that made the point.
                $pointJobId = $null
                foreach ($coll in 'ViDiskInfos', 'Disks', 'DisksInfos') {
                    if ($pointJobId) { break }
                    try {
                        $d0 = @($aux.$coll)[0]
                        if ($d0) { $pointJobId = Get-SbaVbrJobIdFromDiskUid -Uid ([string]$d0.DiskId) }
                    } catch {}
                }
                if (-not $pointJobId) { $pointJobId = $chainJobId }

                $pointJobName = ''
                if ($pointJobId -and $jobNames.ContainsKey($pointJobId)) { $pointJobName = $jobNames[$pointJobId] }
                if (-not $pointJobName) { $pointJobName = $chainJobName }

                $slot.Latest         = $rp
                $slot.LatestBackupId = $backupId
                $slot.LatestJobId    = $pointJobId
                $slot.LatestJobName  = $pointJobName
            }
        }
    }

    # --- assigned to a job, never backed up ------------------------------
    #
    # A machine with no restore point has nothing to enumerate, so the loop
    # above cannot see it -- yet "in a backup job and never once backed up" is
    # precisely the protection gap an operator needs named rather than
    # silently dropped. REST found these as backupObjects with
    # restorePointsCount = 0; here they come from the job's own object list,
    # which is also more truthful: measured on this server, REST lists
    # linux-test-1 (vm-112847) with 0 restore points AND no job assignment
    # anywhere, so calling it "assigned to a job" was wrong. Asking the jobs
    # means the claim is only made when it holds.
    #
    # Only Type 'VM' entries carry a MoRef. A job that includes a folder, a
    # cluster or a tag lists the container rather than its members, so a
    # never-backed-up machine inside one stays invisible here; it is still
    # reported from the vCenter side as unprotected.
    foreach ($j in $jobs) {
        if (-not $j) { continue }
        try {
            if ([string]$j.JobType -ne 'Backup') { continue }
            if ([string]$j.BackupPlatform.Platform -ne 'EVmware') { continue }
        } catch { continue }

        $objs = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRJobObject' -AllowFailure `
                      -Parameters @{ Job = [string]$j.Name } -CorrelationId $CorrelationId -Action {
            Get-VBRJobObject -Job $j
        })
        foreach ($o in $objs) {
            if (-not $o) { continue }
            try {
                if ([string]$o.Type -ne 'Include') { continue }
            } catch { continue }

            $moref = ''
            try { $moref = [string]$o.Object.ObjectId } catch {}
            if (-not $moref) { continue }

            # Object.Type is NOT a reliable test for "one machine": measured on
            # this server, a tag-based include reports Type 'VM' while its
            # ObjectId is a tag URN
            # ('urn:vmomi:InventoryServiceTag:dfe0a481-...:GLOBAL'), and taking
            # it at its word invented an inventory row named after the tag.
            # The MoRef shape is the only honest discriminator, so it is an
            # allow-list: 'vm-124339' from a vCenter, or a bare number from a
            # standalone host. A container include is dropped here and its
            # never-backed-up members stay visible from the vCenter side.
            if ($moref -notmatch '^(vm-\d+|\d+)$') { continue }

            # CObjectInJob.Location has the same shape as the REST inventory
            # path ('vcenter.example.com\datacenter\host\vm'), so one parser serves
            # both sources.
            $vc = ''
            try { $vc = Get-SbaVCenterFromPath -Path ([string]$o.Location) } catch {}
            $key = '{0}|{1}' -f $vc.ToLowerInvariant(), $moref
            if ($byVm.ContainsKey($key)) { continue }
            if ($zeroPoint.ContainsKey($key)) { continue }

            $zeroPoint[$key] = [pscustomobject]@{
                MoRef   = $moref
                VCenter = $vc
                Name    = [string]$o.Name
                Path    = [string]$o.Location
                JobId   = $(try { [string]$j.Id } catch { $null })
                JobName = [string]$j.Name
            }
        }
    }

    $out = New-Object System.Collections.Generic.List[object]
    foreach ($key in $byVm.Keys) {
        $slot = $byVm[$key]
        $rp   = $slot.Latest
        if (-not $rp) { continue }
        $aux = $rp.AuxData

        $name = ''
        try { $name = [string]$rp.VmName } catch {}
        if (-not $name) { try { $name = [string]$rp.Name } catch {} }

        # --- bootability ------------------------------------------------
        #
        # REST gave this as allowedOperations containing
        # StartViVMInstantRecovery. PowerShell has no such field, so the
        # conditions that actually stop a lab boot are tested directly. This
        # is marginally more permissive than the REST gate and is the one
        # place the two sources can disagree, so it says exactly why when it
        # refuses.
        $restorable = $true
        $reason     = $null
        try {
            if ($rp.IsCorrupted -or $rp.IsMetaCorrupted) {
                $restorable = $false
                $reason = 'Latest restore point is marked corrupted, so it cannot be booted in a lab'
            } elseif (-not $rp.IsConsistent) {
                $restorable = $false
                $reason = 'Latest restore point is not consistent, so it cannot be booted in a lab'
            } elseif ($rp.IsShadowArchiveTier) {
                $restorable = $false
                $reason = ('Latest restore point is in the archive tier and has to be retrieved before it can ' +
                           'boot, which a lab cannot do on its own')
            }
        } catch {}

        $provisioned = $null
        try { if ([int64]$aux.DisksCapacity -gt 0) { $provisioned = [int64]$aux.DisksCapacity } } catch {}
        $used = $null
        try { if ([int64]$aux.RealVmSize -gt 0) { $used = [int64]$aux.RealVmSize } } catch {}
        if ($null -eq $used) { try { $used = [int64]$rp.ApproxSize } catch {} }

        $cpu = $null
        try { if ([int]$aux.NumCpus -gt 0) { $cpu = [int]$aux.NumCpus } } catch {}
        # EffectiveMemoryMb, never AuxData.MemSizeMb -- see the note above.
        $mem = $null
        try { if ([int64]$rp.EffectiveMemoryMb -gt 0) { $mem = [int64]$rp.EffectiveMemoryMb } } catch {}

        $dns = ''; $os = ''; $family = ''
        try {
            foreach ($prop in @($rp.GuestInfo.Properties)) {
                $pval = ''
                try { $pval = [string](@($prop.Values)[0]) } catch {}
                switch ([string]$prop.Name) {
                    'DnsName'     { $dns    = $pval }
                    'GuestOsName' { $os     = $pval }
                    'GuestOsType' { $family = $pval }
                }
            }
        } catch {}
        if (-not $dns) { try { $dns = [string]$rp.Fqdn } catch {} }

        $rpUtc = $null
        try { $rpUtc = ([datetime]$rp.CreationTimeUtc).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } catch {}

        $malware = 'Clean'
        if ($name -and $infected.Contains($name)) { $malware = 'Infected' }

        [void]$out.Add([pscustomobject]@{
            MoRef             = $slot.MoRef
            Name              = $name
            VCenter           = $slot.VCenter
            # REST recorded a full inventory path; PowerShell gives the vCenter
            # and nothing below it. Kept in the same shape so the column means
            # one thing whichever source filled it.
            Path              = $(if ($slot.VCenter) { '{0}\' -f $slot.VCenter } else { '' })
            BackupObjectId    = [string]$rp.ObjectId
            BackupId          = $slot.LatestBackupId
            BackupJobId       = $slot.LatestJobId
            BackupJobName     = $slot.LatestJobName
            RestorePointCount = [int]$slot.Count
            LatestRpId        = [string]$rp.Id
            LatestRpUtc       = $rpUtc
            MalwareStatus     = $malware
            UsedBytes         = $used
            ProvisionedBytes  = $provisioned
            CpuCount          = $cpu
            MemoryMib         = $mem
            DnsName           = $dns
            GuestOs           = $os
            GuestFamily       = $family
            Restorable        = $restorable
            RestorableReason  = $reason
        })
    }

    foreach ($key in $zeroPoint.Keys) {
        $z = $zeroPoint[$key]
        [void]$out.Add([pscustomobject]@{
            MoRef             = $z.MoRef
            Name              = $z.Name
            VCenter           = $z.VCenter
            Path              = $z.Path
            BackupObjectId    = $null
            BackupId          = $null
            BackupJobId       = $z.JobId
            BackupJobName     = $z.JobName
            RestorePointCount = 0
            LatestRpId        = $null
            LatestRpUtc       = $null
            MalwareStatus     = $null
            UsedBytes         = $null
            ProvisionedBytes  = $null
            CpuCount          = $null
            MemoryMib         = $null
            DnsName           = ''
            GuestOs           = ''
            GuestFamily       = ''
            Restorable        = $false
            RestorableReason  = ('No restore points - in backup job "{0}" but never successfully backed up' -f $z.JobName)
        })
    }
    return $out.ToArray()
}

function Get-SbaVeeamLicense {
    <#
    .SYNOPSIS
        The installed VBR licence, as far as it explains what this tool can do.
    .DESCRIPTION
        Only the edition and the dates: never a key, a serial or a support id,
        because this goes into a support bundle.

        Measured on this development server (Edition EnterprisePlus, Type NFR)
        REST answers every data endpoint; on a customer server 2026-09-16 the
        same calls came back 400 "License restrictions apply." So the edition
        is the fact that explains the difference, and it was the one fact the
        bundle did not carry.

        RestApiExpected is a hint for the reader, not a gate -- the tool
        decides what REST can do by asking REST, never by reading this.
        Enterprise Plus is the documented requirement and VUL reports as
        Enterprise Plus, but Veeam is free to change that and a wrong
        prediction here must never stop anything working.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $l = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRInstalledLicense' -AllowFailure `
            -CorrelationId $CorrelationId -Action { Get-VBRInstalledLicense }
    if (-not $l) { return $null }

    $fmt = {
        param($d)
        if (-not $d) { return '' }
        try { return ([datetime]$d).ToString('yyyy-MM-dd') } catch { return [string]$d }
    }
    $edition = ''
    try { $edition = [string]$l.Edition } catch {}

    return [pscustomobject]@{
        Status                = $(try { [string]$l.Status } catch { '' })
        Edition               = $edition
        Type                  = $(try { [string]$l.Type } catch { '' })
        LicensedTo            = $(try { [string]$l.LicensedTo } catch { '' })
        ExpirationDate        = (& $fmt $(try { $l.ExpirationDate } catch { $null }))
        SupportExpirationDate = (& $fmt $(try { $l.SupportExpirationDate } catch { $null }))
        RestApiExpected       = ($edition -imatch 'EnterprisePlus|Enterprise Plus')
        # The Veeam Data Platform edition (Foundation, Advanced, Premium).
        # PowerShell does not carry it (measured VBR 13.0.2: its edition enum
        # stops at EnterprisePlus); REST does, on the instance summary.
        Package               = (Get-SbaVbrLicensePackage -CorrelationId $CorrelationId)
    }
}

function Get-SbaVbrLicensePackage {
    # Internal: 'Foundation' | 'Advanced' | 'Premium' from GET /api/v1/license,
    # or '' when REST cannot say (not licensed for REST, a socket licence).
    param([string]$CorrelationId)
    try {
        $r = Invoke-SbaVbrApi -Path '/api/v1/license' -Method GET -CorrelationId $CorrelationId
        foreach ($k in 'instanceLicenseSummary', 'socketLicenseSummary', 'capacityLicenseSummary') {
            $sec = $null
            try { if ($r.PSObject.Properties[$k]) { $sec = $r.$k } } catch {}
            foreach ($x in @($sec)) {
                if ($x -and $x.PSObject.Properties['package'] -and [string]$x.package -and [string]$x.package -ne 'None') { return [string]$x.package }
            }
        }
    } catch {}
    return ''
}

function Get-SbaScanLicense {
    <#
    .SYNOPSIS
        Whether this server's licence covers the malware (antivirus) and YARA
        scans of a SureBackup job: Allowed $true, $false, or $null when the
        licence does not say.
    .DESCRIPTION
        YARA scans need Veeam Data Platform Advanced or Premium (Veeam's
        edition comparison, checked 05/10/2026); the antivirus scan is held to
        the same rule, as advised to the user. A Foundation licence, or a
        Standard / Community edition, does not cover them. An evaluation
        licence covers everything. An Enterprise or Enterprise Plus licence
        that names no package cannot be told apart, so it is $null and the
        console only says what is needed.

        A hint, never a gate on its own: the scans stay the operator's choice,
        and Veeam itself is the final word on what runs.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $lic = Get-SbaVeeamLicense -CorrelationId $CorrelationId
    $need = 'Malware and YARA scans in SureBackup need a Veeam Data Platform Advanced or Premium licence.'
    if (-not $lic) { return [pscustomobject]@{ Allowed = $null; Package = ''; Edition = ''; Type = ''; Text = ('The licence could not be read. ' + $need) } }
    $pkg = [string]$lic.Package; $ed = [string]$lic.Edition; $ty = [string]$lic.Type
    $name = $(if ($pkg) { 'Veeam Data Platform ' + $pkg } elseif ($ed) { $ed -creplace '([a-z])([A-Z])', '$1 $2' } else { 'unknown' })
    $allowed = $null
    if ($ty -eq 'Evaluation') { $allowed = $true }
    elseif ($pkg -in @('Advanced', 'Premium')) { $allowed = $true }
    elseif ($pkg -eq 'Foundation') { $allowed = $false }
    elseif ($ed -in @('Community', 'Standard')) { $allowed = $false }
    $text = switch ($allowed) {
        $true   { 'Covered by this server''s licence ({0}).' -f $name }
        $false  { 'This server''s licence is {0}. {1} Veeam may refuse or skip them.' -f $name, $need }
        default { 'This server''s licence ({0}) does not say its Veeam Data Platform edition. {1}' -f $name, $need }
    }
    return [pscustomobject]@{ Allowed = $allowed; Package = $pkg; Edition = $ed; Type = $ty; Name = $name; Text = $text }
}

function Get-SbaVeeamCredentialList {
    <#
    .SYNOPSIS
        The accounts in Veeam's Credentials Manager, for choosing the one an
        application test runs as. Names and descriptions only; the password
        never leaves VBR.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $out = foreach ($c in @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRCredentials' -AllowFailure `
                                -CorrelationId $CorrelationId -Action { Get-VBRCredentials })) {
        if (-not $c) { continue }
        $id = ''; $name = ''; $desc = ''; $domain = ''; $changed = ''
        try { $id = [string]$c.Id } catch {}
        try { $name = [string]$c.Name } catch {}
        try { $desc = [string]$c.Description } catch {}
        try { $domain = [string]$c.DomainName } catch {}
        try { if ($c.ChangeTimeUtc) { $changed = ([datetime]$c.ChangeTimeUtc).ToString('yyyy-MM-ddTHH:mm:ssZ') } } catch {}
        if (-not $id -or -not $name) { continue }
        # Veeam keeps every kind of account in one list with no type: a
        # Windows or domain account is the one written DOMAIN\user or
        # user@domain, which is what an application test on Windows needs.
        $windows = [bool]($domain -or $name -match '\\|@')
        [pscustomobject]@{ Id = $id; Name = $name; Description = $desc; Domain = $domain; Changed = $changed; Windows = $windows }
    }
    return @(@($out) | Sort-Object -Property Name)
}

function Get-SbaVeeamVCenterHint {
    <#
    .SYNOPSIS
        Registered vCenters, for the setup wizard, without REST.
    .DESCRIPTION
        The REST route for this (/backupInfrastructure/managedServers) is
        licence-gated, and it is needed at exactly the moment the operator has
        nothing configured yet -- so it must not depend on the edition.

        The username lives on a credentials record referenced by the host's
        SOAP creds, so it takes two lookups; Get-VBRServer alone gives the
        host but no account.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $out = New-Object System.Collections.Generic.List[object]

    $servers = @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRServer -Type VC' -AllowFailure `
                    -CorrelationId $CorrelationId -Action { Get-VBRServer -Type VC })
    if ($servers.Count -eq 0) { return $out.ToArray() }

    $creds = @{}
    foreach ($c in @(Invoke-SbaVeeamCall -Cmdlet 'Get-VBRCredentials' -AllowFailure `
                        -CorrelationId $CorrelationId -Action { Get-VBRCredentials })) {
        if (-not $c) { continue }
        try { $creds[[string]$c.Id] = [string]$c.Name } catch {}
    }

    foreach ($s in $servers) {
        if (-not $s) { continue }
        $user = ''
        $port = $null
        try {
            $sc  = $s.GetSoapCreds()
            $cid = [string]$sc.CredsId
            if ($cid -and $creds.ContainsKey($cid)) { $user = $creds[$cid] }
            $port = [int]$sc.Port
        } catch {}
        [void]$out.Add([pscustomobject]@{
            Name         = [string]$s.Name
            Id           = [string]$s.Id
            IsVCenter    = $true
            Status       = $(if ($s.IsUnavailable) { 'Unavailable' } else { 'Available' })
            Port         = $port
            Username     = $user
            CredentialId = $null
        })
    }
    return $out.ToArray()
}

function Get-SbaVeeamEmailSettings {
    <#
    .SYNOPSIS
        VBR's own SMTP configuration, without REST.
    .DESCRIPTION
        Same shape as the REST reader, so "Import from VBR" has one contract.
        VBR keeps a single recipient string here; it is split on the usual
        separators because the field accepts a list.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $c = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRMailNotificationConfiguration' -AllowFailure `
            -CorrelationId $CorrelationId -Action { Get-VBRMailNotificationConfiguration }
    if (-not $c) { return $null }

    $to = @()
    try {
        $raw = [string]$c.Recipient
        if ($raw) { $to = @($raw -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    } catch {}

    return [pscustomobject]@{
        Host         = [string]$c.SmtpServer
        Port         = $(try { [int]$c.Port } catch { 25 })
        UseSsl       = $(try { [bool]$c.SSLEnabled } catch { $false })
        AuthRequired = $(try { [bool]$c.AuthEnabled } catch { $false })
        From         = [string]$c.Sender
        To           = $to
        Enabled      = $(try { [bool]$c.Enabled } catch { $false })
    }
}

# endregion
