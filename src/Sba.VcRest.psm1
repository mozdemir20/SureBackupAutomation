#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.VcRest ------------------------------------------------------------
#
# vSphere Automation REST client (verified against vCenter 8.0.2).
#
# Why this module has to exist: the VBR REST API exposes no vCPU count and no
# memory size for a VM -- not on any inventory, backup-object or restore-point
# model. Every property in the 332-path spec matching cpu|memor|ram|vcore
# belongs to Azure, EntraID or LoadCalculator models. Since the placement
# engine has to size VMs before booting them in a lab, vCenter is a hard
# requirement rather than an optional enrichment.
#
# What we take from vCenter:
#   cpu_count, memory_size_MiB, power_state   per VM   (GET /api/vcenter/vm)
#   host / cluster placement                  per VM   (GET /api/vcenter/vm/{id})
#   host connection_state                              -> lab eligibility
#   datastore free/capacity                            -> lab cache headroom
#
# Session handling: POST /api/session returns an opaque id used as the
# vmware-api-session-id header. It idles out server-side (default 30 min), so
# calls renew on demand rather than assuming a long-lived session.

# One session per vCenter, keyed by lower-cased host. A single VBR routinely
# protects VMs from several vCenters (production and DR, or one per site), and
# each is a separate API endpoint with its own credential and its own session
# lifetime -- there is nothing to share between them but the code.
$script:VcSessions = @{}

function Get-SbaVcKey {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$VcHost)
    return ([string]$VcHost).Trim().ToLowerInvariant()
}

function Get-SbaVcSessionState {
    <#
    .SYNOPSIS
        Connection state for one vCenter, or for all of them when -VcHost is
        omitted.
    #>
    [CmdletBinding()]
    param([string]$VcHost)

    $shape = {
        param($s)
        [pscustomobject]@{
            Host        = $s.Host
            Username    = $s.Username
            Connected   = [bool]$s.SessionId
            AcquiredUtc = $s.AcquiredUtc
        }
    }

    if ($VcHost) {
        $k = Get-SbaVcKey -VcHost $VcHost
        if (-not $script:VcSessions.ContainsKey($k)) { return $null }
        return (& $shape $script:VcSessions[$k])
    }
    return @($script:VcSessions.Keys | Sort-Object | ForEach-Object { & $shape $script:VcSessions[$_] })
}

function Get-SbaConfiguredVCenters {
    <#
    .SYNOPSIS
        The configured vCenter entries, each with its stored password attached.
    .DESCRIPTION
        The one place that knows how a vCenter entry becomes a usable
        connection. Entries with no password saved are still returned, with
        HasPassword false, so callers can report "configured but not usable"
        instead of silently skipping a vCenter the operator believes is set up
        -- silently skipping one is precisely how an entire site's machines
        would go unverified without anybody noticing.
    #>
    [CmdletBinding()]
    param()
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($v in @((Import-SbaConfig).vcenters)) {
        $h = [string]$v.host
        if (-not $h) { continue }
        $pw = $null
        try { $pw = Get-SbaSecret -Name (Get-SbaVCenterSecretName -VcHost $h) } catch {}
        [void]$out.Add([pscustomobject]@{
            Host          = (Get-SbaVcKey -VcHost $h)
            Username      = [string]$v.username
            SkipCertCheck = [bool]$v.skipCertCheck
            HasPassword   = [bool]$pw
            Password      = $pw
        })
    }
    return $out.ToArray()
}

function Connect-SbaVcRest {
    <#
    .SYNOPSIS
        Creates a vCenter API session. Defaults to config.json + secret store.
    #>
    [CmdletBinding()]
    param(
        [string]$VcHost,
        [string]$Username,
        [string]$Password,
        [switch]$SkipCertificateCheck,
        [string]$CorrelationId
    )
    Assert-SbaRestHost

    # With several vCenters configured there is no "the" vCenter, so anything
    # not supplied is filled from THIS host's entry rather than from a global
    # default. Omitting -VcHost is only meaningful when exactly one is
    # configured; otherwise the caller has to say which one it means.
    $entries = @(Get-SbaConfiguredVCenters)
    if (-not $VcHost) {
        if ($entries.Count -eq 1) { $VcHost = $entries[0].Host }
        elseif ($entries.Count -eq 0) { throw 'No vCenter is configured. Add one in Settings > Connections.' }
        else { throw ('{0} vCenters are configured, so the vCenter to connect to must be named.' -f $entries.Count) }
    }
    $VcHost = Get-SbaVcKey -VcHost $VcHost
    $entry  = $entries | Where-Object { $_.Host -eq $VcHost } | Select-Object -First 1

    if (-not $Username -and $entry) { $Username = $entry.Username }
    if (-not $Password -and $entry) { $Password = $entry.Password }
    if (-not $PSBoundParameters.ContainsKey('SkipCertificateCheck')) {
        $SkipCertificateCheck = if ($entry) { [bool]$entry.SkipCertCheck } else { $true }
    }

    if (-not $Username) { throw ('vCenter {0}: username is not configured.' -f $VcHost) }
    if (-not $Password) { throw ('vCenter {0}: password is not stored. Save it in Settings > Connections first.' -f $VcHost) }

    $uri  = ('https://{0}/api/session' -f $VcHost)
    $auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:${Password}"))

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $splat = @{
            Uri = $uri; Method = 'Post'
            Headers = @{ Authorization = $auth }
            ErrorAction = 'Stop'
        }
        if ($SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
        $sid = Invoke-RestMethod @splat
        $sw.Stop()

        $script:VcSessions[$VcHost] = @{
            Host                 = $VcHost
            Username             = $Username
            SessionId            = [string]$sid
            AcquiredUtc          = [DateTime]::UtcNow
            SkipCertificateCheck = [bool]$SkipCertificateCheck
            # Credentials are retained in memory only, so an idled-out session
            # can be re-established mid-run without prompting.
            Password             = $Password
        }
        Write-SbaApiTrace -Api VC -Method POST -Path '/api/session' -StatusCode 201 `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId -Context @{ host = $VcHost }
        return (Get-SbaVcSessionState -VcHost $VcHost)
    } catch {
        $sw.Stop()
        Write-SbaApiTrace -Api VC -Method POST -Path '/api/session' `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
            -ErrorMessage $_.Exception.Message
        [void]$script:VcSessions.Remove($VcHost)
        # Name the vCenter. With several configured, "vCenter login failed" on
        # its own sends the operator to the wrong Connections row.
        throw ('vCenter {0}: {1}' -f $VcHost, $_.Exception.Message)
    }
}

function Disconnect-SbaVcRest {
    <#
    .SYNOPSIS
        Closes one vCenter session, or every open one when -VcHost is omitted.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)

    $keys = if ($VcHost) { @(Get-SbaVcKey -VcHost $VcHost) } else { @($script:VcSessions.Keys) }
    foreach ($k in $keys) {
        if (-not $script:VcSessions.ContainsKey($k)) { continue }
        $s = $script:VcSessions[$k]
        try {
            $splat = @{
                Uri = ('https://{0}/api/session' -f $s.Host)
                Method = 'Delete'
                Headers = @{ 'vmware-api-session-id' = $s.SessionId }
                ErrorAction = 'Stop'
            }
            if ($s.SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
            [void](Invoke-RestMethod @splat)
        } catch {}
        [void]$script:VcSessions.Remove($k)
    }
}

function Invoke-SbaVcApi {
    <#
    .SYNOPSIS
        One vCenter REST call, retrying once on an expired session.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$VcHost,
        [ValidateSet('GET','POST','PUT','PATCH','DELETE')][string]$Method = 'GET',
        [hashtable]$Query,
        $Body,
        [string]$CorrelationId,
        [int]$TimeoutSec = 120,
        [switch]$NoRetry
    )
    Assert-SbaRestHost

    # Resolve which vCenter this call is for BEFORE anything else: every URL,
    # header and retry below belongs to exactly one of them.
    if (-not $VcHost) {
        $entries = @(Get-SbaConfiguredVCenters)
        if ($entries.Count -eq 1) { $VcHost = $entries[0].Host }
        elseif ($entries.Count -eq 0) { throw 'No vCenter is configured. Add one in Settings > Connections.' }
        else { throw ('{0} vCenters are configured, so a vCenter must be named for {1}.' -f $entries.Count, $Path) }
    }
    $VcHost = Get-SbaVcKey -VcHost $VcHost
    if (-not $script:VcSessions.ContainsKey($VcHost)) {
        [void](Connect-SbaVcRest -VcHost $VcHost -CorrelationId $CorrelationId)
    }
    $sess = $script:VcSessions[$VcHost]

    $url = ('https://{0}{1}' -f $sess.Host, $Path)
    if ($Query -and $Query.Count) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($kv in $Query.GetEnumerator()) {
            if ($null -eq $kv.Value) { continue }
            if ($kv.Value -is [System.Array]) {
                foreach ($v in $kv.Value) {
                    [void]$parts.Add(('{0}={1}' -f $kv.Key, [Uri]::EscapeDataString([string]$v)))
                }
            } else {
                [void]$parts.Add(('{0}={1}' -f $kv.Key, [Uri]::EscapeDataString([string]$kv.Value)))
            }
        }
        if ($parts.Count) { $url = '{0}?{1}' -f $url, ($parts -join '&') }
    }

    $splat = @{
        Uri = $url; Method = $Method
        Headers = @{ 'vmware-api-session-id' = $sess.SessionId }
        TimeoutSec = $TimeoutSec; ErrorAction = 'Stop'
    }
    if ($sess.SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
    if ($null -ne $Body) {
        $splat['Body']        = ($Body | ConvertTo-Json -Depth 12)
        $splat['ContentType'] = 'application/json'
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-RestMethod @splat
        $sw.Stop()
        Write-SbaApiTrace -Api VC -Method $Method -Path $Path -StatusCode 200 `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId -Context @{ vcenter = $VcHost }
        return $r
    } catch {
        $sw.Stop()
        $status = 0
        try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}

        # 401 means the session idled out server-side. Re-authenticate once and
        # replay -- an inventory refresh can easily outlive the session while
        # walking per-VM detail for a large estate.
        if ($status -eq 401 -and -not $NoRetry) {
            Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId `
                -Message 'vCenter session expired, re-authenticating' `
                -Context @{ path = $Path; vcenter = $VcHost }
            $pw = $sess.Password
            $un = $sess.Username
            $sc = $sess.SkipCertificateCheck
            [void]$script:VcSessions.Remove($VcHost)
            [void](Connect-SbaVcRest -VcHost $VcHost -Username $un -Password $pw `
                        -SkipCertificateCheck:$sc -CorrelationId $CorrelationId)
            return (Invoke-SbaVcApi -Path $Path -VcHost $VcHost -Method $Method -Query $Query -Body $Body `
                        -CorrelationId $CorrelationId -TimeoutSec $TimeoutSec -NoRetry)
        }

        $detail = $_.Exception.Message
        try { if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = '{0} | body: {1}' -f $detail, $_.ErrorDetails.Message } } catch {}
        Write-SbaApiTrace -Api VC -Method $Method -Path $Path -StatusCode $status `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId -ErrorMessage $detail `
            -Context @{ vcenter = $VcHost }
        throw ('vCenter {0}: {1} {2} failed ({3}): {4}' -f $VcHost, $Method, $Path, $status, $detail)
    }
}

# region Domain queries --------------------------------------------------------

function Test-SbaVcRest {
    <#
    .SYNOPSIS
        Reachability of one vCenter.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)
    $out = [ordered]@{ Reachable = $false; Host = $VcHost; VmCount = 0; Error = $null }
    try {
        # The number of machines as the last refresh left it; the estate is
        # listed only for a vCenter never read yet.
        $n = 0
        try { $n = [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM vm WHERE vcenter = @v AND is_present = 1;' -Params @{ v = (Get-SbaVcKey -VcHost $VcHost) }) } catch {}
        if ($n) { [void](Invoke-SbaVcApi -Path '/api/vcenter/datacenter' -VcHost $VcHost -CorrelationId $CorrelationId) }
        else { $n = @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -CorrelationId $CorrelationId).Count }
        $out.Reachable = $true
        $out.VmCount   = $n
        if (-not $out.Host) {
            $s = @(Get-SbaVcSessionState) | Select-Object -First 1
            if ($s) { $out.Host = $s.Host }
        }
    } catch { $out.Error = $_.Exception.Message }
    return [pscustomobject]$out
}

function Test-SbaVcRestAll {
    <#
    .SYNOPSIS
        Reachability of every configured vCenter, one row each.
    .DESCRIPTION
        Never throws and never stops at the first failure: one unreachable
        site must not hide the state of the others, which is the whole point
        of showing them as a list.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($v in @(Get-SbaConfiguredVCenters)) {
        if (-not $v.HasPassword) {
            [void]$out.Add([pscustomobject]@{
                Reachable = $false; Host = $v.Host; VmCount = 0
                Error = 'No password is stored for this vCenter. Save it in Settings > Connections.'
            })
            continue
        }
        [void]$out.Add((Test-SbaVcRest -VcHost $v.Host -CorrelationId $CorrelationId))
    }
    return $out.ToArray()
}

function Get-SbaVcVms {
    <#
    .SYNOPSIS
        All VMs with vCPU, memory and power state, in one call.
    .DESCRIPTION
        The list endpoint already includes cpu_count and memory_size_MiB, so
        the whole estate is sized without a per-VM round trip. Returns a
        MoRef-keyed hashtable because every join in this tool is on MoRef.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)
    $vms = @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -Query @{ } -CorrelationId $CorrelationId)
    $vc  = if ($VcHost) { Get-SbaVcKey -VcHost $VcHost } else {
        $s = @(Get-SbaVcSessionState) | Select-Object -First 1
        if ($s) { $s.Host } else { '' }
    }
    $map = @{}
    foreach ($v in $vms) {
        $map[[string]$v.vm] = [pscustomobject]@{
            MoRef       = [string]$v.vm
            Name        = [string]$v.name
            VCenter     = $vc
            PowerState  = [string]$v.power_state
            CpuCount    = if ($v.PSObject.Properties['cpu_count'])       { [int]$v.cpu_count }       else { $null }
            MemoryMiB   = if ($v.PSObject.Properties['memory_size_MiB']) { [int]$v.memory_size_MiB } else { $null }
            HostName    = $null
            ClusterName = $null
            FolderPath  = $null
            Tags        = $null
        }
    }

    # The vSphere tags, for the Machines page's tag view (07/11/2026). Read
    # here, given to the machines at the end, once folders, hosts and
    # clusters are known. Never fails the refresh: on any error the stored
    # tags stand.
    $tagInfo = $null
    try { $tagInfo = Get-SbaVcTagAttachments -VcHost $VcHost -CorrelationId $CorrelationId }
    catch {
        Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId `
            -Message 'vSphere tags could not be read; the last known tags stand' `
            -Context @{ vcenter = $vc; error = $_.Exception.Message }
    }

    # Which VM folder each machine is in, for the Machines page's folder
    # view. Never fails the refresh: on any error the stored path stands.
    $chains = @{}; $foldersOk = $false
    # Folders, hosts and clusters in one retrieval (Get-SbaVcVmFolderTree);
    # the per-folder, per-host and per-cluster REST calls below only when
    # this vCenter has no VI/JSON (before 8.0 U1) or does not answer it.
    $tree = $false; $treeHost = @{}; $treeCluster = @{}
    try {
        $paths = Get-SbaVcVmFolderTree -VcHost $VcHost -CorrelationId $CorrelationId -Chains $chains -HostOf $treeHost -ClusterOf $treeCluster
        if ($map.Count -and $paths.Count -and $treeHost.Count) {
            foreach ($k in @($paths.Keys)) { if ($map.ContainsKey($k)) { $map[$k].FolderPath = $paths[$k] } }
            $tree = $true; $foldersOk = $true
        }
    } catch {
        Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Machines'' places could not be read in one go; read folder by folder and host by host' -Context @{ vcenter = $vc; error = $_.Exception.Message }
    }
    if (-not $tree) { $chains.Clear() }
    if (-not $tree) { try {
        $paths = Get-SbaVcVmFolderPaths -VcHost $VcHost -CorrelationId $CorrelationId -Chains $chains
        foreach ($k in @($paths.Keys)) { if ($map.ContainsKey($k)) { $map[$k].FolderPath = $paths[$k] } }
        $foldersOk = $true
    } catch {
        Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId `
            -Message 'VM folders could not be read; the last known folders stand' `
            -Context @{ vcenter = $vc; error = $_.Exception.Message }
    } }

    # Which host and cluster each machine sits on. The list above does not
    # say, but it can be filtered by host and by cluster, so one call per
    # host (about fifty at a large site, a fraction of a second each) places
    # every machine. It is where the machine is now: a vMotion moves it, and
    # the next refresh follows. A call that fails leaves those machines
    # unplaced this pass, and the stored value stands; it never fails the
    # refresh.
    $placed = 0; $failed = 0
    $hostOk = $false; $clusterOk = $false
    $hostOf = @{}; $clusterOf = @{}
    if ($tree) {
        foreach ($k in @($map.Keys)) {
            $th = $treeHost[$k]
            if (-not $th) { continue }
            $map[$k].HostName = $th.Name; $placed++
            $hostOf[$k] = [pscustomobject]@{ Type = 'HostSystem'; Id = $th.Id; Label = 'host ' + $th.Name }
            $tc = $treeCluster[$k]
            $map[$k].ClusterName = $(if ($tc) { $tc.Name } else { '' })
            if ($tc) { $clusterOf[$k] = [pscustomobject]@{ Type = 'ClusterComputeResource'; Id = $tc.Id; Label = 'cluster ' + $tc.Name } }
        }
        $hostOk = $true; $clusterOk = $true
    }
    if (-not $tree) { try {
        $hostNames = @{}
        foreach ($h in @(Get-SbaVcHosts -VcHost $VcHost -CorrelationId $CorrelationId)) { $hostNames[[string]$h.MoRef] = [string]$h.Name }
        foreach ($hid in @($hostNames.Keys)) {
            try {
                foreach ($v in @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -Query @{ hosts = $hid } -CorrelationId $CorrelationId)) {
                    $k = [string]$v.vm
                    if ($map.ContainsKey($k)) { $map[$k].HostName = $hostNames[$hid]; $hostOf[$k] = [pscustomobject]@{ Type = 'HostSystem'; Id = $hid; Label = 'host ' + $hostNames[$hid] }; $placed++ }
                }
            } catch { $failed++ }
        }
        $hostOk = ($failed -eq 0)
    } catch { $failed++ } }
    if ($hostOk -and -not $tree) {
        try {
            foreach ($c in @(Get-SbaVcClusters -VcHost $VcHost -CorrelationId $CorrelationId)) {
                foreach ($v in @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -Query @{ clusters = $c.MoRef } -CorrelationId $CorrelationId)) {
                    $k = [string]$v.vm
                    if ($map.ContainsKey($k)) { $map[$k].ClusterName = $c.Name; $clusterOf[$k] = [pscustomobject]@{ Type = 'ClusterComputeResource'; Id = [string]$c.MoRef; Label = 'cluster ' + $c.Name } }
                }
            }
            $clusterOk = $true
            # Read all the way through: a machine on a host outside any
            # cluster has none, which is an answer, not a gap.
            foreach ($k in @($map.Keys)) { if ($map[$k].HostName -and $null -eq $map[$k].ClusterName) { $map[$k].ClusterName = '' } }
        } catch { $failed++ }
    }
    if ($failed) {
        Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId `
            -Message 'Some machines could not be placed on a host or cluster; their last known placement stands' `
            -Context @{ vcenter = $vc; calls_failed = $failed; placed = $placed }
    }

    # Each machine's tags: its own, then those set on its datacenter, its
    # folders, its cluster and its host (09/11/2026), since sites tag either
    # way and vSphere does not pass them down. An inherited one carries f,
    # where it was set. The same tag twice counts once, its own first. When
    # tags were set on a kind of object this pass could not place machines
    # in, the stored tags stand rather than lose those.
    if ($tagInfo) {
        $by = $tagInfo.ByObject
        $need = @{ Folder = $foldersOk; Datacenter = $foldersOk; ClusterComputeResource = $clusterOk; HostSystem = $hostOk }
        $short = @($need.Keys | Where-Object { -not $need[$_] -and $tagInfo.ByType.ContainsKey($_) })
        $direct = 0; $inherited = 0
        if ($short.Count -eq 0) {
            foreach ($k in @($map.Keys)) {
                $list = New-Object System.Collections.Generic.List[object]
                $seen = @{}
                $own = $by['VirtualMachine|' + $k]
                if ($own) { $direct++ }
                foreach ($x in @($own)) { if ($x) { $sk = ($x.c + ':' + $x.t).ToLowerInvariant(); if (-not $seen[$sk]) { $seen[$sk] = 1; [void]$list.Add([pscustomobject]@{ c = $x.c; t = $x.t }) } } }
                $ups = @(@($chains[$k]) + @($clusterOf[$k]) + @($hostOf[$k]) | Where-Object { $_ })
                $got = $false
                foreach ($u in $ups) {
                    foreach ($x in @($by[$u.Type + '|' + $u.Id])) {
                        if (-not $x) { continue }
                        $sk = ($x.c + ':' + $x.t).ToLowerInvariant()
                        if ($seen[$sk]) { continue }
                        $seen[$sk] = 1; $got = $true
                        [void]$list.Add([pscustomobject]@{ c = $x.c; t = $x.t; f = $u.Label })
                    }
                }
                if ($got) { $inherited++ }
                $map[$k].Tags = [object[]]@($list | Sort-Object c, t)
            }
        }
        $types = (@($tagInfo.ByType.Keys | Sort-Object | ForEach-Object { '{0} {1}' -f $_, $tagInfo.ByType[$_] }) -join ', ')
        Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId -Message 'vSphere tags read' -Context @{
            vcenter = $vc; tags = $tagInfo.Tags; categories = $tagInfo.Categories; attachedTo = $types
            machinesWithOwnTags = $direct; machinesWithInheritedTags = $inherited
            keptStoredBecause = $(if ($short.Count) { 'could not place machines in: ' + ($short -join ', ') } else { $null })
        }
    }
    return $map
}

function Get-SbaVcTagAttachments {
    <#
    .SYNOPSIS
        Every vSphere tag attachment: 'Type|id' -> list of @{ c = category;
        t = tag }, plus counts for the log.
    .DESCRIPTION
        CIS tagging REST (vCenter 7.0 U2 or later for /api): the categories
        and tags by id, one call each, then list-attached-objects-on-tags for
        every tag at once. All object types are kept (09/11/2026): a customer
        tags folders and clusters, not machines, and vSphere does not pass a
        folder's or a cluster's tag down to the machines in it, so
        Get-SbaVcVms does that itself. Type is vSphere's: VirtualMachine,
        Folder, ClusterComputeResource, HostSystem, Datacenter, ...
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)
    $out = @{}
    $res = [pscustomobject]@{ ByObject = $out; Tags = 0; Categories = 0; ByType = @{} }
    $tagIds = @(Invoke-SbaVcApi -Path '/api/cis/tagging/tag' -VcHost $VcHost -CorrelationId $CorrelationId)
    $res.Tags = $tagIds.Count
    if ($tagIds.Count -eq 0) { return $res }
    # Their names are one call each and hardly ever change, so they are kept
    # for twelve hours (setting inventory.vcTagNames); a tag not known yet is
    # read at once. What each tag is on is read every time.
    $vcKey = Get-SbaVcKey -VcHost $VcHost
    $known = @{}
    try {
        $store = Get-SbaSetting -Key 'inventory.vcTagNames'
        if ($store -and $store.PSObject.Properties[$vcKey] -and ([DateTime]::UtcNow - ([datetime]$store.$vcKey.at).ToUniversalTime()).TotalHours -lt 12) {
            foreach ($p in $store.$vcKey.tags.PSObject.Properties) { $known[$p.Name] = @{ c = [string]$p.Value.c; t = [string]$p.Value.t } }
        }
    } catch { $known = @{} }
    $new = @($tagIds | Where-Object { -not $known.ContainsKey([string]$_) })
    $cats = @{}
    if ($new.Count) { foreach ($cid in @(Invoke-SbaVcApi -Path '/api/cis/tagging/category' -VcHost $VcHost -CorrelationId $CorrelationId)) {
        try { $cats[[string]$cid] = [string](Invoke-SbaVcApi -Path ('/api/cis/tagging/category/{0}' -f $cid) -VcHost $VcHost -CorrelationId $CorrelationId).name } catch {}
    } }
    $tags = @{}
    foreach ($tid in $tagIds) {
        if ($known.ContainsKey([string]$tid)) { $tags[[string]$tid] = $known[[string]$tid]; continue }
        try {
            $t = Invoke-SbaVcApi -Path ('/api/cis/tagging/tag/{0}' -f $tid) -VcHost $VcHost -CorrelationId $CorrelationId
            $tags[[string]$tid] = @{ c = [string](Get-SbaOrElse $cats[[string]$t.category_id] ''); t = [string]$t.name }
        } catch {}
    }
    $res.Categories = @($tags.Values | ForEach-Object { $_.c } | Select-Object -Unique).Count
    if ($new.Count) {
        try {
            $all = @{}
            if ($store) { foreach ($p in $store.PSObject.Properties) { $all[$p.Name] = $p.Value } }
            # The age of the oldest name: one new tag does not renew the rest.
            $at = $(if ($known.Count) { [string]$store.$vcKey.at } else { [DateTime]::UtcNow.ToString('o') })
            $all[$vcKey] = @{ at = $at; tags = $tags }
            Set-SbaSetting -Key 'inventory.vcTagNames' -Value $all
        } catch {}
    }
    # In batches, so a site with thousands of tags does not send one huge body.
    $ids = @($tags.Keys)
    for ($i = 0; $i -lt $ids.Count; $i += 200) {
        $batch = @($ids[$i..([Math]::Min($i + 199, $ids.Count - 1))])
        $ans = @(Invoke-SbaVcApi -Path '/api/cis/tagging/tag-association' -Method POST -VcHost $VcHost -CorrelationId $CorrelationId `
                    -Query @{ action = 'list-attached-objects-on-tags' } -Body @{ tag_ids = $batch })
        foreach ($r in $ans) {
            $tg = $tags[[string]$r.tag_id]
            if (-not $tg) { continue }
            foreach ($o in @($r.object_ids)) {
                if (-not $o -or -not [string]$o.type -or -not [string]$o.id) { continue }
                $ty = [string]$o.type
                $k = $ty + '|' + [string]$o.id
                if (-not $out.ContainsKey($k)) { $out[$k] = New-Object System.Collections.Generic.List[object] }
                [void]$out[$k].Add([pscustomobject]@{ c = $tg.c; t = $tg.t })
                $res.ByType[$ty] = 1 + [int](Get-SbaOrElse $res.ByType[$ty] 0)
            }
        }
    }
    # Plain arrays: @() over a generic List from here threw "Argument types
    # do not match" in the caller (measured 09/11/2026, PowerShell 7.6).
    foreach ($k in @($out.Keys)) { $out[$k] = [object[]]$out[$k].ToArray() }
    return $res
}

function Get-SbaVcVmFolderTree {
    <#
    .SYNOPSIS
        Every machine's place -- folder path, host and cluster -- in one
        property collector retrieval: three calls, four with over 1000
        objects, and one more per further 1000.
    .DESCRIPTION
        REST has no parent on a folder and no host on a machine, so the same
        took two calls per folder and one per host and per cluster (56 of a
        refresh's 86 here, over 2000 at a customer, every hour; 24/11/2026).
        -HostOf and -ClusterOf, when given, are filled MoRef -> @{ Id; Name }.
        It also reads a vCenter whose folders REST refuses: it answers 500 "Too many folders. Add more filter criteria" there
        (customer 24/11/2026, 155 times in a week), and has no paging. One
        container view over the whole inventory gives every folder's and
        machine's name and parent in a few calls. The view lives in this
        session only and is destroyed at the end.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId, [hashtable]$Chains, [hashtable]$HostOf, [hashtable]$ClusterOf)
    $unesc = { param($s) ([string]$s) -replace '%2[fF]', '/' -replace '%5[cC]', '\' -replace '%25', '%' }
    $mo = { param($t, $v) @{ _typeName = 'ManagedObjectReference'; type = $t; value = $v } }
    $val = { param($x) if ($null -ne $x -and $x.PSObject.Properties['_value']) { $x._value } else { $x } }
    $objs = @{}
    $view = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path '/ViewManager/ViewManager/CreateContainerView' -CorrelationId $CorrelationId `
                -Body @{ container = (& $mo 'Folder' 'group-d1'); type = @(@(if ($null -ne $HostOf) { 'HostSystem', 'ComputeResource' }) + @('Datacenter', 'Folder', 'VirtualMachine')); recursive = $true }
    try {
        $prop = { param($t, $paths) @{ _typeName = 'PropertySpec'; type = $t; all = $false; pathSet = @($paths) } }
        $spec = @{ _typeName = 'PropertyFilterSpec'
            propSet = @(@((& $prop 'Datacenter' @('name', 'parent')), (& $prop 'Folder' @('name', 'parent')), (& $prop 'VirtualMachine' @(@('parent') + @(if ($null -ne $HostOf) { 'runtime.host' })))) +
                        @(if ($null -ne $HostOf) { (& $prop 'HostSystem' @('name', 'parent')); (& $prop 'ComputeResource' @('name')) }))
            objectSet = @(@{ _typeName = 'ObjectSpec'; obj = (& $mo 'ContainerView' ([string]$view.value)); skip = $true
                    selectSet = @(@{ _typeName = 'TraversalSpec'; name = 'v'; type = 'ContainerView'; path = 'view'; skip = $false }) }) }
        $r = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path '/PropertyCollector/propertyCollector/RetrievePropertiesEx' -CorrelationId $CorrelationId `
                -Body @{ specSet = @($spec); options = @{ _typeName = 'RetrieveOptions'; maxObjects = 1000 } }
        $guard = 0
        while ($r) {
            foreach ($o in @($r.objects)) {
                if (-not $o) { continue }
                $e = @{ Type = [string]$o.obj.type; Name = ''; Raw = ''; Parent = ''; Host = '' }
                $ref = { param($v) [string](& $val $v | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.value } }) }
                if ($o.PSObject.Properties['propSet']) {
                    foreach ($q in @($o.propSet)) {
                        if ([string]$q.name -eq 'name') { $e.Raw = [string](& $val $q.val); $e.Name = & $unesc $e.Raw }
                        elseif ([string]$q.name -eq 'parent' -and $q.val) { $e.Parent = & $ref $q.val }
                        elseif ([string]$q.name -eq 'runtime.host' -and $q.val) { $e.Host = & $ref $q.val }
                    }
                }
                $objs[[string]$o.obj.value] = $e
            }
            $token = $(if ($r.PSObject.Properties['token']) { [string]$r.token } else { '' })
            if (-not $token -or $guard++ -gt 500) { break }
            $r = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path '/PropertyCollector/propertyCollector/ContinueRetrievePropertiesEx' -CorrelationId $CorrelationId -Body @{ token = $token }
        }
    } finally {
        try { [void](Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path ('/ContainerView/{0}/DestroyView' -f [string]$view.value) -Body @{} -CorrelationId $CorrelationId) } catch {}
    }

    $paths = @{}
    foreach ($id in @($objs.Keys)) {
        if ($objs[$id].Type -ne 'VirtualMachine') { continue }
        $hid = [string]$objs[$id].Host
        if ($null -ne $HostOf -and $hid -and $objs.ContainsKey($hid)) {
            $HostOf[$id] = @{ Id = $hid; Name = [string]$objs[$hid].Raw }
            $cid = [string]$objs[$hid].Parent
            if ($null -ne $ClusterOf -and $cid -and $objs.ContainsKey($cid) -and $objs[$cid].Type -eq 'ClusterComputeResource') { $ClusterOf[$id] = @{ Id = $cid; Name = [string]$objs[$cid].Raw } }
        }
        # Up to the datacenter; the last folder before it is its hidden root.
        $ids = New-Object System.Collections.Generic.List[string]
        $cur = [string]$objs[$id].Parent; $guard = 0
        while ($cur -and $objs.ContainsKey($cur) -and $objs[$cur].Type -eq 'Folder' -and $guard++ -lt 64) { $ids.Insert(0, $cur); $cur = [string]$objs[$cur].Parent }
        if (-not $ids.Count -or -not $cur -or -not $objs.ContainsKey($cur) -or $objs[$cur].Type -ne 'Datacenter') { continue }
        $dcName = [string]$objs[$cur].Name
        $chain = @($ids | Select-Object -Skip 1 | ForEach-Object { [string]$objs[$_].Name })
        $paths[$id] = @($dcName) + $chain
        if ($null -ne $Chains) {
            $up = New-Object System.Collections.Generic.List[object]
            [void]$up.Add([pscustomobject]@{ Type = 'Datacenter'; Id = $cur; Label = 'datacenter ' + $dcName })
            for ($n = 0; $n -lt $ids.Count; $n++) {
                $lbl = $(if ($n -eq 0) { 'folder ' + $dcName } else { 'folder ' + ($chain[0..($n - 1)] -join ' / ') })
                [void]$up.Add([pscustomobject]@{ Type = 'Folder'; Id = $ids[$n]; Label = $lbl })
            }
            $Chains[$id] = $up.ToArray()
        }
    }
    return $paths
}

function Get-SbaVcVmFolderPaths {
    <#
    .SYNOPSIS
        MoRef -> the machine's place in the VMs and Templates tree, as an
        array of names: datacenter first, then each folder down to its own.
    .DESCRIPTION
        REST has no parent on a folder, but it filters folders by parent and
        machines by folder (direct members only, measured 06/11/2026: the
        hidden root 'vm' folder listed 4 of 104 machines). So per datacenter:
        its VM folders, each folder's children (-> parent map), and each
        folder's machines. Two calls per folder; 14 folders took 1.5 s.
        The datacenter's root folder ('vm', hidden in the vSphere Client)
        is left out of the path. vSphere escapes '/', '\' and '%' in names.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId,
          # Filled when given: MoRef -> the objects above the machine, top
          # down, as @{ Type; Id; Label } (datacenter, then every folder,
          # the hidden root included), for tags set on them (09/11/2026).
          [hashtable]$Chains)
    $unesc = { param($s) ([string]$s) -replace '%2[fF]', '/' -replace '%5[cC]', '\' -replace '%25', '%' }
    $paths = @{}
    foreach ($dc in @(Invoke-SbaVcApi -Path '/api/vcenter/datacenter' -VcHost $VcHost -Query @{ } -CorrelationId $CorrelationId)) {
        $folders = @()
        try {
            $folders = @(Invoke-SbaVcApi -Path '/api/vcenter/folder' -VcHost $VcHost -CorrelationId $CorrelationId `
                            -Query @{ type = 'VIRTUAL_MACHINE'; datacenters = [string]$dc.datacenter })
        } catch {
            # More folders than REST lists: the whole tree another way.
            if ($_.Exception.Message -notmatch 'too_many|Too many folders') { throw }
            Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Too many VM folders for the REST list; read with the property collector' -Context @{ vcenter = $VcHost }
            if ($null -ne $Chains) { $Chains.Clear() }
            return (Get-SbaVcVmFolderTree -VcHost $VcHost -CorrelationId $CorrelationId -Chains $Chains)
        }
        $name = @{}; $parent = @{}
        foreach ($f in $folders) { $name[[string]$f.folder] = (& $unesc $f.name) }
        foreach ($f in $folders) {
            foreach ($c in @(Invoke-SbaVcApi -Path '/api/vcenter/folder' -VcHost $VcHost -CorrelationId $CorrelationId `
                                -Query @{ type = 'VIRTUAL_MACHINE'; parent_folders = [string]$f.folder })) {
                $parent[[string]$c.folder] = [string]$f.folder
            }
        }
        $dcName = & $unesc $dc.name
        foreach ($f in $folders) {
            $fid = [string]$f.folder
            $chain = New-Object System.Collections.Generic.List[string]
            $ids = New-Object System.Collections.Generic.List[string]
            $cur = $fid; $guard = 0
            # The root is the folder with no parent; it is not shown.
            while ($parent.ContainsKey($cur) -and $guard++ -lt 64) { $chain.Insert(0, $name[$cur]); $ids.Insert(0, $cur); $cur = $parent[$cur] }
            $ids.Insert(0, $cur)
            $path = @($dcName) + @($chain)
            $up = $null
            if ($null -ne $Chains) {
                $up = New-Object System.Collections.Generic.List[object]
                [void]$up.Add([pscustomobject]@{ Type = 'Datacenter'; Id = [string]$dc.datacenter; Label = 'datacenter ' + $dcName })
                for ($n = 0; $n -lt $ids.Count; $n++) {
                    # $ids[0] is the hidden root; the others line up with $chain.
                    $lbl = $(if ($n -eq 0) { 'folder ' + $dcName } else { 'folder ' + ((@($chain)[0..($n - 1)]) -join ' / ') })
                    [void]$up.Add([pscustomobject]@{ Type = 'Folder'; Id = $ids[$n]; Label = $lbl })
                }
                $up = $up.ToArray()
            }
            foreach ($v in @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -CorrelationId $CorrelationId -Query @{ folders = $fid })) {
                $paths[[string]$v.vm] = $path
                if ($null -ne $up) { $Chains[[string]$v.vm] = $up }
            }
        }
    }
    return $paths
}

function Get-SbaVmKey {
    <#
    .SYNOPSIS
        The identity of a virtual machine across the whole product.
    .DESCRIPTION
        vCenter plus MoRef, never MoRef alone. A MoRef is unique only WITHIN
        one vCenter -- vSphere numbers them per instance from a low base, so
        two unrelated machines in two vCenters are routinely both 'vm-101'.
        Keying on MoRef alone collapses them onto one row, and since the
        verification history hangs off that row, it then answers "when was
        this machine last proven restorable" wrongly for both.

        Exactly the reasoning that made MoRef preferable to NAME in the first
        place, applied one level up.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$VCenter, [Parameter(Mandatory)][string]$MoRef)
    return ('{0}|{1}' -f ([string]$VCenter).Trim().ToLowerInvariant(), $MoRef)
}

function Get-SbaVcVmsAll {
    <#
    .SYNOPSIS
        Every VM across every configured vCenter, keyed by vCenter + MoRef.
    .DESCRIPTION
        Returns the map plus a per-vCenter outcome list. A vCenter that could
        not be reached is reported rather than swallowed: its machines would
        otherwise look like they had been deleted, and the rotation would drop
        an entire site while reporting full coverage. The caller decides what
        to do about that -- this function refuses to make silence an option.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $map      = @{}
    $outcomes = New-Object System.Collections.Generic.List[object]

    foreach ($v in @(Get-SbaConfiguredVCenters)) {
        if (-not $v.HasPassword) {
            [void]$outcomes.Add([pscustomobject]@{
                VCenter = $v.Host; Ok = $false; Count = 0
                Error = 'No password is stored for this vCenter.'
            })
            continue
        }
        try {
            $one = Get-SbaVcVms -VcHost $v.Host -CorrelationId $CorrelationId
            foreach ($k in $one.Keys) { $map[(Get-SbaVmKey -VCenter $v.Host -MoRef $k)] = $one[$k] }
            [void]$outcomes.Add([pscustomobject]@{ VCenter = $v.Host; Ok = $true; Count = $one.Count; Error = $null })
        } catch {
            [void]$outcomes.Add([pscustomobject]@{
                VCenter = $v.Host; Ok = $false; Count = 0; Error = $_.Exception.Message
            })
        }
    }
    return [pscustomobject]@{ Vms = $map; Outcomes = $outcomes.ToArray() }
}

function Get-SbaVcHosts {
    <#
    .SYNOPSIS
        ESXi hosts with connection state -- drives lab eligibility.
    .DESCRIPTION
        A lab whose host is NOT_RESPONDING must not receive placements. Two of
        the three hosts in this environment are in that state, so this is not
        a theoretical guard.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)
    $hosts = @(Invoke-SbaVcApi -Path '/api/vcenter/host' -VcHost $VcHost -CorrelationId $CorrelationId)
    $vc = if ($VcHost) { Get-SbaVcKey -VcHost $VcHost } else { '' }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($h in $hosts) {
        [void]$out.Add([pscustomobject]@{
            MoRef           = [string]$h.host
            Name            = [string]$h.name
            VCenter         = $vc
            ConnectionState = [string]$h.connection_state
            PowerState      = if ($h.PSObject.Properties['power_state']) { [string]$h.power_state } else { $null }
        })
    }
    return $out.ToArray()
}

function Get-SbaVcHostsAll {
    <#
    .SYNOPSIS
        Every ESXi host across every configured vCenter.
    .DESCRIPTION
        This is what tells a virtual lab which vCenter it belongs to. A lab is
        created on a HOST, not on a vCenter -- Veeam may even have that host
        registered standalone -- so the only reliable attribution is to find
        which vCenter reports the host. Measured 2026-09-14: lab host
        esx01.example.com is registered in VBR as a bare ESXi server yet appears
        in vCenter vcenter.example.com's host list as host-1001.

        Unreachable vCenters are skipped rather than fatal; their labs simply
        stay unattributed, which the placement rules treat as "usable by
        anyone" rather than as anybody's home lab.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($v in @(Get-SbaConfiguredVCenters)) {
        if (-not $v.HasPassword) { continue }
        try {
            foreach ($h in @(Get-SbaVcHosts -VcHost $v.Host -CorrelationId $CorrelationId)) { [void]$out.Add($h) }
        } catch {
            Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId `
                -Message 'Could not list hosts for a vCenter; its labs stay unattributed' `
                -Context @{ vcenter = $v.Host; error = $_.Exception.Message }
        }
    }
    return $out.ToArray()
}

function Get-SbaVcDatastores {
    <#
    .SYNOPSIS
        Datastores with free/capacity -- the lab cache-datastore constraint.
    #>
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)
    $ds = @(Invoke-SbaVcApi -Path '/api/vcenter/datastore' -VcHost $VcHost -CorrelationId $CorrelationId)
    $out = @{}
    foreach ($d in $ds) {
        $out[[string]$d.name] = [pscustomobject]@{
            MoRef      = [string]$d.datastore
            Name       = [string]$d.name
            Type       = [string]$d.type
            FreeBytes  = if ($d.PSObject.Properties['free_space']) { [int64]$d.free_space } else { $null }
            TotalBytes = if ($d.PSObject.Properties['capacity'])   { [int64]$d.capacity }   else { $null }
        }
    }
    return $out
}

function Get-SbaVcClusters {
    [CmdletBinding()]
    param([string]$VcHost, [string]$CorrelationId)
    $cl = @(Invoke-SbaVcApi -Path '/api/vcenter/cluster' -VcHost $VcHost -CorrelationId $CorrelationId)
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($c in $cl) {
        [void]$out.Add([pscustomobject]@{
            MoRef      = [string]$c.cluster
            Name       = [string]$c.name
            DrsEnabled = [bool]$c.drs_enabled
            HaEnabled  = [bool]$c.ha_enabled
        })
    }
    return $out.ToArray()
}

function Get-SbaVcVmNetworks {
    <#
    .SYNOPSIS
        The networks one machine is attached to, with the addressing its guest
        reports on each, for rewriting a dynamic lab's mapping.
    .DESCRIPTION
        Two sources, because neither has it all:
          - REST /api/vcenter/vm/{vm} names each NIC's port group (backing
            network_name) -- what the lab has to map as a production network.
          - VI/JSON /VirtualMachine/{vm}/guest is VMware Tools' view: each
            NIC's IPv4 address and prefix, and the guest's default gateway.
            vCenter has no idea of a port group's subnet otherwise; measured
            01/10/2026 on web-45 (Linux) and dc1 (Windows), both answer.
        Guest data is missing when Tools is not running; the caller decides
        what to do about that. Networks are returned in NIC order, one entry
        per distinct port group.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MoRef,
        [string]$VcHost,
        [string]$CorrelationId
    )
    $vm = Invoke-SbaVcApi -Path ('/api/vcenter/vm/{0}' -f $MoRef) -VcHost $VcHost -CorrelationId $CorrelationId
    $guest = $null
    try { $guest = Invoke-SbaVcVim -VcHost $(if ($VcHost) { $VcHost } else { (Get-SbaConfiguredVCenters)[0].Host }) `
                        -Path ('/VirtualMachine/{0}/guest' -f $MoRef) -CorrelationId $CorrelationId } catch {
        Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId `
            -Message 'Could not read guest networking from VMware Tools' -Context @{ moref = $MoRef; error = $_.Exception.Message }
    }

    # The guest's addresses, by NIC device key ("4000").
    $byKey = @{}
    $gateway = ''
    # Tools not running: guest answers without net / ipStack at all.
    if ($guest -and $guest.PSObject.Properties['net']) {
        foreach ($n in @($guest.net)) {
            if (-not $n) { continue }
            # A card with no address reported has no ipConfig at all (customer
            # 24/11/2026: a powered-off machine was refused for it instead of
            # booting without network).
            if (-not $n.PSObject.Properties['ipConfig'] -or -not $n.ipConfig -or -not $n.ipConfig.PSObject.Properties['ipAddress']) { continue }
            $v4 = @($n.ipConfig.ipAddress | Where-Object { [string]$_.ipAddress -match '^\d+\.\d+\.\d+\.\d+$' -and [string]$_.ipAddress -notlike '169.254.*' }) | Select-Object -First 1
            if ($v4) { $byKey[[string]$n.deviceConfigId] = [pscustomobject]@{ Ip = [string]$v4.ipAddress; Prefix = [int]$v4.prefixLength } }
        }
    }
    if ($guest -and $guest.PSObject.Properties['ipStack']) {
        foreach ($st in @($guest.ipStack)) {
            if (-not $st -or -not $st.PSObject.Properties['ipRouteConfig'] -or -not $st.ipRouteConfig -or -not $st.ipRouteConfig.PSObject.Properties['ipRoute']) { continue }
            foreach ($rt in @($st.ipRouteConfig.ipRoute)) {
                if (-not $rt -or -not $rt.PSObject.Properties['gateway'] -or -not $rt.gateway -or -not $rt.gateway.PSObject.Properties['ipAddress']) { continue }
                if ([string]$rt.network -eq '0.0.0.0' -and [int]$rt.prefixLength -eq 0 -and [string]$rt.gateway.ipAddress) {
                    if (-not $gateway) { $gateway = [string]$rt.gateway.ipAddress }
                }
            }
        }
    }

    # backing.network_name is only there for a standard port group; a
    # distributed (or NSX) one carries just its id (customer, vCenter
    # 9.0.2, 02/10/2026: every machine on a dvSwitch failed under strict
    # mode). Those names come from /api/vcenter/network, in one call.
    $nics = @()
    if ($vm.nics) { $nics = @($vm.nics.PSObject.Properties | Sort-Object { [int]$_.Name }) }
    $field = { param($o, $n) if ($o -and $o.PSObject.Properties[$n]) { [string]$o.$n } else { '' } }
    $netName = @{}
    $unnamed = @($nics | ForEach-Object {
        $b = $_.Value.backing
        if (-not (& $field $b 'network_name') -and (& $field $b 'network')) { & $field $b 'network' }
    } | Select-Object -Unique)
    if ($unnamed.Count) {
        foreach ($n in @(Invoke-SbaVcApi -Path '/api/vcenter/network' -VcHost $VcHost -Query @{ networks = [string[]]$unnamed } -CorrelationId $CorrelationId)) {
            if ($n) { $netName[[string]$n.network] = [string]$n.name }
        }
        $missing = @($unnamed | Where-Object { -not $netName[$_] })
        if ($missing.Count) { throw ('vCenter did not name network(s) {0}' -f ($missing -join ', ')) }
    }

    $nets = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    if ($nics.Count) {
        foreach ($p in $nics) {
            $b = $p.Value.backing
            $name = & $field $b 'network_name'
            if (-not $name) { $name = $netName[(& $field $b 'network')] }
            # A card on a network vCenter cannot identify ("network" is left
            # out then, per the API) would be left unmapped, and Veeam boots
            # it disconnected while the heartbeat still passes. A host-device
            # card has no port group and is skipped as before.
            if (-not $name -and (& $field $b 'type') -ne 'HOST_DEVICE') {
                throw ('vCenter does not say which network {0} is on' -f $(if (& $field $p.Value 'label') { & $field $p.Value 'label' } else { 'network adapter ' + $p.Name }))
            }
            if (-not $name -or $seen.ContainsKey($name.ToLowerInvariant())) { continue }
            $seen[$name.ToLowerInvariant()] = $true
            $addr = $byKey[[string]$p.Name]
            [void]$nets.Add([pscustomobject]@{
                Network   = $name
                # 'network-40008' (standard) or 'dvportgroup-...' (distributed):
                # where its VLAN is read from (Get-SbaVcNetworkVlans).
                NetworkId = (& $field $b 'network')
                Backing   = (& $field $b 'type')
                NicKey    = [string]$p.Name
                Ip        = $(if ($addr) { $addr.Ip } else { '' })
                Prefix    = $(if ($addr) { $addr.Prefix } else { 0 })
                Vlan      = $null
            })
        }
    }
    return [pscustomobject]@{
        MoRef     = $MoRef
        Networks  = $nets.ToArray()
        Gateway   = $gateway
        GuestRead = [bool]$guest
        # POWERED_ON, POWERED_OFF or SUSPENDED, read now rather than from the
        # inventory: a dynamic lab boots a machine that is off without network.
        PowerState = $(if ($vm.PSObject.Properties['power_state']) { [string]$vm.power_state } else { '' })
    }
}

function Get-SbaVcNetworkVlans {
    <#
    .SYNOPSIS
        The VLAN ID of each of these networks, by lower-case name; $null for
        one that could not be read.
    .DESCRIPTION
        For the isolated network's name only ("<lab> - <port group> (VLAN
        201)"), so the Veeam console says which production VLAN each one
        stands in for. Nothing is decided on it: the mapping follows the port
        group, and a port group IS its VLAN in vSphere.

        A standard port group's VLAN is on the host it lives on (the lab's
        host: HostNetworkSystem networkInfo). A distributed one's is on the
        port group (DistributedVirtualPortgroup config, default port config);
        a trunk there has ranges instead of one number and is left unnamed.

        A distributed port group's id belongs to the vCenter the MACHINE is
        in, which is not the lab's when the machine is verified in another
        vCenter's lab: -SourceVcHost names it (19/11/2026). Asked of the lab's
        vCenter, the id was not found there ("has already been deleted or has
        not been completely created", a warning on every such machine) -- or
        worse, named some other port group of that vCenter.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VcHost,
        [string]$SourceVcHost,
        [string]$HostMoRef,
        [object[]]$Networks = @(),
        [string]$CorrelationId
    )
    $out = @{}
    $std = $null
    foreach ($n in $Networks) {
        $key = ([string]$n.Network).ToLowerInvariant()
        $out[$key] = $null
        try {
            if ([string]$n.NetworkId -like 'dvportgroup-*') {
                $dvVc = $(if ($SourceVcHost) { $SourceVcHost } else { $VcHost })
                $cfg = Invoke-SbaVcVim -VcHost $dvVc -Path ('/DistributedVirtualPortgroup/{0}/config' -f $n.NetworkId) -CorrelationId $CorrelationId
                $v = $cfg.defaultPortConfig.vlan.vlanId
                if ($v -is [int] -or $v -is [long]) { $out[$key] = [int]$v }
            } elseif ($HostMoRef) {
                # Production port groups of a host: the same for every machine
                # of a run, so read once in ten minutes.
                $sk = '{0}|{1}' -f (Get-SbaVcKey -VcHost $VcHost), $HostMoRef
                if ($null -eq $std -and $script:SbaVcHostVlans[$sk] -and ((Get-Date) - $script:SbaVcHostVlans[$sk].At).TotalMinutes -lt 10) { $std = $script:SbaVcHostVlans[$sk].Map }
                if ($null -eq $std) {
                    $std = @{}
                    $cm = Invoke-SbaVcVim -VcHost $VcHost -Path ('/HostSystem/{0}/configManager' -f $HostMoRef) -CorrelationId $CorrelationId
                    $ni = Invoke-SbaVcVim -VcHost $VcHost -Path ('/HostNetworkSystem/{0}/networkInfo' -f $cm.networkSystem.value) -CorrelationId $CorrelationId
                    foreach ($pg in @($ni.portgroup)) { $std[([string]$pg.spec.name).ToLowerInvariant()] = [int]$pg.spec.vlanId }
                    $script:SbaVcHostVlans[$sk] = @{ At = Get-Date; Map = $std }
                }
                if ($std.ContainsKey($key)) { $out[$key] = $std[$key] }
            }
        } catch {
            Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId `
                -Message 'Could not read a port group''s VLAN' -Context @{ network = [string]$n.Network; error = $_.Exception.Message }
        }
    }
    return $out
}

function Get-SbaVcDvsVlanUse {
    <#
    .SYNOPSIS
        Every port group on one distributed switch with the VLAN IDs it
        carries, for checking a multi-host lab's isolated VLANs.
    .DESCRIPTION
        A multi-host lab's isolated networks are port groups on a distributed
        switch that reaches the physical network, so only their VLAN keeps the
        machines' copies away from production. Each port group comes back
        with Ranges: one (n, n) for an access VLAN (0 = untagged), several for
        a trunk, the private VLAN's own number for a PVLAN port group. The
        switch's uplink port group is left out: it carries every VLAN by
        design. Throws when the switch is not found, so the caller can refuse
        rather than assume.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VcHost,
        [Parameter(Mandatory)][string]$SwitchName,
        [string]$CorrelationId
    )
    $pgs = @(Invoke-SbaVcApi -Path '/api/vcenter/network' -VcHost $VcHost -Query @{ types = [string[]]@('DISTRIBUTED_PORTGROUP') } -CorrelationId $CorrelationId)
    $names = @{}
    $out = New-Object System.Collections.Generic.List[object]
    $found = $false
    foreach ($p in $pgs) {
        $cfg = Invoke-SbaVcVim -VcHost $VcHost -Path ('/DistributedVirtualPortgroup/{0}/config' -f $p.network) -CorrelationId $CorrelationId
        $sw = [string]$cfg.distributedVirtualSwitch.value
        if (-not $names.ContainsKey($sw)) { $names[$sw] = [string](Invoke-SbaVcVim -VcHost $VcHost -Path ('/VmwareDistributedVirtualSwitch/{0}/name' -f $sw) -CorrelationId $CorrelationId) }
        if ($names[$sw] -ne $SwitchName) { continue }
        $found = $true
        if ($cfg.PSObject.Properties['uplink'] -and $cfg.uplink -eq $true) { continue }
        $vlan = $cfg.defaultPortConfig.vlan
        $ranges = New-Object System.Collections.Generic.List[object]
        # Strict mode: each spec type has only its own property.
        if ($vlan.PSObject.Properties['pvlanId']) { [void]$ranges.Add(@([int]$vlan.pvlanId, [int]$vlan.pvlanId)) }
        if ($vlan.PSObject.Properties['vlanId']) {
            foreach ($v in @($vlan.vlanId)) {
                if ($null -eq $v) { continue }
                if ($v -is [int] -or $v -is [long]) { [void]$ranges.Add(@([int]$v, [int]$v)) }
                elseif ($v.PSObject.Properties['start']) { [void]$ranges.Add(@([int]$v.start, [int]$v.end)) }
            }
        }
        # A VLAN spec this does not know is treated as carrying every VLAN.
        if ($ranges.Count -eq 0) { [void]$ranges.Add(@(0, 4094)) }
        [void]$out.Add([pscustomobject]@{
            Name = [string]$p.name; Ranges = $ranges.ToArray(); MoRef = [string]$p.network; SwitchMoRef = $sw
            Binding = [string]$cfg.type; ConfigVersion = [string]$cfg.configVersion
            Description = $(if ($cfg.PSObject.Properties['description']) { [string]$cfg.description } else { '' })
        })
    }
    if (-not $found) { throw ("distributed switch '{0}' was not found in vCenter {1}" -f $SwitchName, $VcHost) }
    return $out.ToArray()
}

# Written into the description of every port group Set-SbaVcIsolatedPortgroup
# creates, followed by the lab's name: the only port groups the tool removes.
$script:SbaIsolatedPgNote = 'Isolated network created by SureBackupAutomation for virtual lab '

function Wait-SbaVcTask {
    # Internal: waits for a VI/JSON task and throws its fault when it fails.
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)]$Task, [string]$What, [int]$TimeoutSec = 120, [string]$CorrelationId)
    $end = (Get-Date).AddSeconds($TimeoutSec)
    # No task here is done at once; asked after a second, then every second.
    Start-Sleep -Milliseconds 1200
    do {
        $i = Invoke-SbaVcVim -VcHost $VcHost -Path ('/Task/{0}/info' -f $Task.value) -CorrelationId $CorrelationId
        if ($i.state -eq 'success') { return $i }
        if ($i.state -eq 'error') {
            $msg = [string]$i.error.faultstring
            try { foreach ($o in @($i.error.faultCause.objectFault)) { if ($o.fault.text) { $msg += ' (' + [string]$o.fault.text + ')' } } } catch {}
            throw ('{0} failed: {1}' -f $What, $msg)
        }
        Start-Sleep -Milliseconds 1000
    } while ((Get-Date) -lt $end)
    throw ('{0} did not finish within {1} s' -f $What, $TimeoutSec)
}

function Set-SbaVcIsolatedPortgroup {
    <#
    .SYNOPSIS
        Makes sure a multi-host lab's isolated network exists on its
        distributed switch as an EPHEMERAL port group on the given VLAN,
        before Veeam is told to map it.
    .DESCRIPTION
        Veeam creates a multi-host lab's isolated port groups with static
        binding, and a static port keeps its state in a .dvsData folder on
        the datastore of the machine plugged into it. A machine verified from
        a backup runs from the vPower NFS datastore, which refuses that
        write: "Cannot create DVPort 41 of VDS ... on the host" / "Failed to
        update port persistence location" at Network Mapping, every time
        (measured 31/10/2026, ESXi 8.0.2; the same disk-less VM plugged in on
        VMFS and failed on vPower NFS). An ephemeral port keeps nothing on a
        datastore, and on one the same copy booted and passed its ping.
        Veeam uses an existing port group of the isolated network's name
        instead of creating one (also measured), so the tool creates it
        first. A port group of that name that is not ephemeral is changed to
        ephemeral, which vSphere allows only while nothing is plugged into
        it; otherwise this throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VcHost,
        [Parameter(Mandatory)][string]$SwitchName,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateRange(1, 4094)][int]$Vlan,
        [Parameter(Mandatory)][string]$LabName,
        [string]$CorrelationId
    )
    $all = @(Get-SbaVcDvsVlanUse -VcHost $VcHost -SwitchName $SwitchName -CorrelationId $CorrelationId)
    $pg = @($all | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    $vlanSpec = @{ _typeName = 'VmwareDistributedVirtualSwitchVlanIdSpec'; inherited = $false; vlanId = $Vlan }
    if (-not $pg) {
        # The switch's moref, from any of its port groups (the uplink one is
        # left out of the list, but every switch with a lab has more).
        $swMo = $(if ($all.Count) { $all[0].SwitchMoRef } else { $null })
        if (-not $swMo) { throw ("no port group on distributed switch {0} tells its identity, so isolated network '{1}' cannot be created on it" -f $SwitchName, $Name) }
        $spec = @{ spec = @(@{ _typeName = 'DVPortgroupConfigSpec'; name = $Name; type = 'ephemeral'; description = ($script:SbaIsolatedPgNote + $LabName)
                               defaultPortConfig = @{ _typeName = 'VMwareDVSPortSetting'; vlan = $vlanSpec } }) }
        $t = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path ('/VmwareDistributedVirtualSwitch/{0}/AddDVPortgroup_Task' -f $swMo) -Body $spec -CorrelationId $CorrelationId
        [void](Wait-SbaVcTask -VcHost $VcHost -Task $t -What ("Creating isolated network '{0}'" -f $Name) -CorrelationId $CorrelationId)
        Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Isolated port group created' -Context @{ name = $Name; vlan = $Vlan; switch = $SwitchName; lab = $LabName }
        return 'created'
    }
    $vlanOk = (@($pg.Ranges).Count -eq 1 -and [int]$pg.Ranges[0][0] -eq $Vlan -and [int]$pg.Ranges[0][1] -eq $Vlan)
    if ($pg.Binding -eq 'ephemeral' -and $vlanOk) { return 'ready' }
    $spec = @{ _typeName = 'DVPortgroupConfigSpec'; configVersion = $pg.ConfigVersion }
    if ($pg.Binding -ne 'ephemeral') { $spec['type'] = 'ephemeral' }
    if (-not $vlanOk) { $spec['defaultPortConfig'] = @{ _typeName = 'VMwareDVSPortSetting'; vlan = $vlanSpec } }
    try {
        $t = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path ('/DistributedVirtualPortgroup/{0}/ReconfigureDVPortgroup_Task' -f $pg.MoRef) -Body @{ spec = $spec } -CorrelationId $CorrelationId
        [void](Wait-SbaVcTask -VcHost $VcHost -Task $t -What ("Changing isolated network '{0}'" -f $Name) -CorrelationId $CorrelationId)
    } catch {
        throw ("isolated network '{0}' is a port group with {1} binding and vSphere would not make it ephemeral ({2}). A machine verified from a backup cannot be plugged into it" -f $Name, $pg.Binding, $_.Exception.Message.TrimEnd('.'))
    }
    Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Isolated port group changed' -Context @{ name = $Name; vlan = $Vlan; binding = $pg.Binding; switch = $SwitchName }
    return 'changed'
}

function Remove-SbaVcIsolatedPortgroups {
    <#
    .SYNOPSIS
        Removes the isolated port groups this tool created for a lab that the
        lab no longer maps. Returns the names removed.
    .DESCRIPTION
        Veeam leaves a multi-host lab's port group behind on the switch when
        the lab stops mapping it. Only port groups carrying this tool's note
        for this lab are touched, never one still in -Keep, and never one
        with a machine on it. Failures are logged, not thrown.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VcHost,
        [Parameter(Mandatory)][string]$SwitchName,
        [Parameter(Mandatory)][string]$LabName,
        [string[]]$Keep = @(),
        [string]$CorrelationId
    )
    $removed = New-Object System.Collections.Generic.List[string]
    $keepSet = New-Object System.Collections.Generic.HashSet[string]
    foreach ($k in $Keep) { if ($k) { [void]$keepSet.Add($k.ToLowerInvariant()) } }
    try {
        foreach ($pg in @(Get-SbaVcDvsVlanUse -VcHost $VcHost -SwitchName $SwitchName -CorrelationId $CorrelationId)) {
            if ($pg.Description -ne ($script:SbaIsolatedPgNote + $LabName)) { continue }
            if ($keepSet.Contains($pg.Name.ToLowerInvariant())) { continue }
            $vms = @(Invoke-SbaVcVim -VcHost $VcHost -Path ('/DistributedVirtualPortgroup/{0}/vm' -f $pg.MoRef) -CorrelationId $CorrelationId)
            if (@($vms | Where-Object { $_ }).Count) { continue }
            try {
                $t = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path ('/DistributedVirtualPortgroup/{0}/Destroy_Task' -f $pg.MoRef) -CorrelationId $CorrelationId
                [void](Wait-SbaVcTask -VcHost $VcHost -Task $t -What ("Removing isolated network '{0}'" -f $pg.Name) -CorrelationId $CorrelationId)
                [void]$removed.Add($pg.Name)
            } catch {
                Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Could not remove an isolated port group' -Context @{ name = $pg.Name; error = $_.Exception.Message }
            }
        }
    } catch {
        Write-SbaLogWarn -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Could not list isolated port groups for clean-up' -Context @{ lab = $LabName; error = $_.Exception.Message }
    }
    if ($removed.Count) { Write-SbaLogInfo -Component 'VcRest' -CorrelationId $CorrelationId -Message 'Isolated port groups no longer mapped removed' -Context @{ lab = $LabName; removed = ($removed -join ', ') } }
    return $removed.ToArray()
}

function Get-SbaVcNetworkNameMap {
    # Internal: network id -> name for one vCenter, kept for 30 minutes.
    param([Parameter(Mandatory)][string]$VcHost, [string]$CorrelationId)
    $k = Get-SbaVcKey -VcHost $VcHost
    $c = $script:SbaVcNetNames[$k]
    if ($c -and ((Get-Date) - $c.At).TotalMinutes -lt 30) { return $c.Map }
    $map = @{}
    foreach ($n in @(Invoke-SbaVcApi -Path '/api/vcenter/network' -VcHost $VcHost -CorrelationId $CorrelationId)) {
        if ($n) { $map[[string]$n.network] = [string]$n.name }
    }
    $script:SbaVcNetNames[$k] = @{ At = Get-Date; Map = $map }
    return $map
}
$script:SbaVcNetNames = @{}

function Get-SbaVcHostPlacement {
    <#
    .SYNOPSIS
        A host's cluster ('' when standalone) and the port groups it has, for
        the Lab selection settings.
    .DESCRIPTION
        VI/JSON (vCenter 8.0 U1 or later): the host's parent is its cluster or
        a standalone compute resource, and its network list holds standard and
        distributed port groups alike. Throws when vCenter cannot say; the
        caller keeps what it had.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$HostMoRef, [string]$CorrelationId)
    # Several labs on one host ask within seconds of each other.
    $pk = '{0}|{1}' -f (Get-SbaVcKey -VcHost $VcHost), $HostMoRef
    $pc = $script:SbaVcHostPlace[$pk]
    if ($pc -and ((Get-Date) - $pc.At).TotalMinutes -lt 5) { return $pc.Value }
    $parent = Invoke-SbaVcVim -VcHost $VcHost -Path ('/HostSystem/{0}/parent' -f $HostMoRef) -CorrelationId $CorrelationId
    $cluster = ''
    if ([string]$parent.type -eq 'ClusterComputeResource') {
        $cluster = [string](Invoke-SbaVcVim -VcHost $VcHost -Path ('/ClusterComputeResource/{0}/name' -f [string]$parent.value) -CorrelationId $CorrelationId)
    }
    # Its datacenter (07/11/2026): up from the compute resource through the
    # host folders. '' when the walk does not reach one.
    $datacenter = ''
    try {
        $cur = $parent; $guard = 0
        while ($cur -and [string]$cur.type -ne 'Datacenter' -and $guard++ -lt 12) {
            $cur = Invoke-SbaVcVim -VcHost $VcHost -Path ('/{0}/{1}/parent' -f [string]$cur.type, [string]$cur.value) -CorrelationId $CorrelationId
        }
        if ($cur -and [string]$cur.type -eq 'Datacenter') {
            $datacenter = [string](Invoke-SbaVcVim -VcHost $VcHost -Path ('/Datacenter/{0}/name' -f [string]$cur.value) -CorrelationId $CorrelationId)
            $datacenter = $datacenter -replace '%2[fF]', '/' -replace '%5[cC]', '\' -replace '%25', '%'
        }
    } catch {}
    $names = Get-SbaVcNetworkNameMap -VcHost $VcHost -CorrelationId $CorrelationId
    $nets = New-Object System.Collections.Generic.List[string]
    foreach ($ref in @(Invoke-SbaVcVim -VcHost $VcHost -Path ('/HostSystem/{0}/network' -f $HostMoRef) -CorrelationId $CorrelationId)) {
        $n = [string]$names[[string]$ref.value]
        if (-not $n) {
            try { $n = [string](Invoke-SbaVcVim -VcHost $VcHost -Path ('/{0}/{1}/name' -f [string]$ref.type, [string]$ref.value) -CorrelationId $CorrelationId) } catch {}
        }
        if ($n -and -not $nets.Contains($n)) { [void]$nets.Add($n) }
    }
    $place = [pscustomobject]@{ Cluster = $cluster; Datacenter = $datacenter; Networks = $nets.ToArray() }
    $script:SbaVcHostPlace[$pk] = @{ At = Get-Date; Value = $place }
    return $place
}
$script:SbaVcHostPlace = @{}
$script:SbaVcHostVlans = @{}

function Get-SbaVcVmNetworkNames {
    <#
    .SYNOPSIS
        The port group names one machine's cards are on, or $null when
        vCenter cannot say. Kept for four hours: placement asks on every
        dashboard load, and a run asks for itself.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$MoRef, [string]$CorrelationId)
    $k = '{0}|{1}' -f (Get-SbaVcKey -VcHost $VcHost), $MoRef
    $c = $script:SbaVcVmNets[$k]
    if ($c -and ((Get-Date) - $c.At).TotalMinutes -lt $(if ($null -eq $c.Names) { 30 } else { 240 })) { return $c.Names }
    $out = $null
    try {
        $vm = Invoke-SbaVcApi -Path ('/api/vcenter/vm/{0}' -f $MoRef) -VcHost $VcHost -CorrelationId $CorrelationId
        $map = $null
        $list = New-Object System.Collections.Generic.List[string]
        if ($vm.nics) {
            foreach ($p in @($vm.nics.PSObject.Properties)) {
                $b = $p.Value.backing
                $n = $(if ($b -and $b.PSObject.Properties['network_name']) { [string]$b.network_name } else { '' })
                if (-not $n -and $b -and $b.PSObject.Properties['network']) {
                    if ($null -eq $map) { $map = Get-SbaVcNetworkNameMap -VcHost $VcHost -CorrelationId $CorrelationId }
                    $n = [string]$map[[string]$b.network]
                }
                if ($n -and -not $list.Contains($n)) { [void]$list.Add($n) }
            }
        }
        $out = $list.ToArray()
    } catch { $out = $null }
    $script:SbaVcVmNets[$k] = @{ At = Get-Date; Names = $out }
    return $out
}
$script:SbaVcVmNets = @{}

function Get-SbaVcVmNetworkSides {
    <#
    .SYNOPSIS
        The port groups a VM's cards are on, each with its switch type,
        switch name and VLAN -- or Found = $false.
    .DESCRIPTION
        Answers "are these two machines even on the same network": a backup
        server on a distributed port group and a proxy appliance on a
        standard one, or on another VLAN, cannot reach each other however
        both are configured (suspected at a customer, 27/10/2026). VI/JSON,
        so vCenter 8.0 U1 or later. The VM is looked up by name in every
        configured vCenter, or only in -VcHost when given.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Names, [string]$VcHost, [string]$CorrelationId)
    $hosts = $(if ($VcHost) { @($VcHost) } else { @(Get-SbaConfiguredVCenters | Where-Object { $_.HasPassword } | ForEach-Object { $_.Host }) })
    foreach ($vc in $hosts) {
        $vm = $null
        foreach ($n in @($Names | Where-Object { $_ } | Select-Object -Unique)) {
            try { $vm = @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $vc -Query @{ names = [string[]]@($n) } -CorrelationId $CorrelationId) | Select-Object -First 1 } catch {}
            if ($vm) { break }
        }
        if (-not $vm) { continue }
        $mo = [string]$vm.vm
        $nics = New-Object System.Collections.Generic.List[object]
        $hostMo = $null
        try { $hostMo = [string](Invoke-SbaVcVim -VcHost $vc -Path ('/VirtualMachine/{0}/runtime' -f $mo) -CorrelationId $CorrelationId).host.value } catch {}
        $std = $null
        foreach ($ref in @(Invoke-SbaVcVim -VcHost $vc -Path ('/VirtualMachine/{0}/network' -f $mo) -CorrelationId $CorrelationId)) {
            $type = [string]$ref.type; $id = [string]$ref.value
            $nic = [pscustomobject]@{ Network = $id; Kind = '?'; Switch = ''; Vlan = $null }
            try {
                if ($type -eq 'DistributedVirtualPortgroup') {
                    $cfg = Invoke-SbaVcVim -VcHost $vc -Path ('/DistributedVirtualPortgroup/{0}/config' -f $id) -CorrelationId $CorrelationId
                    $nic.Network = [string]$cfg.name; $nic.Kind = 'distributed'
                    $v = $cfg.defaultPortConfig.vlan.vlanId
                    if ($v -is [int] -or $v -is [long]) { $nic.Vlan = [int]$v } elseif ($null -ne $v) { $nic.Vlan = 'trunk' }
                    try { $nic.Switch = [string](Invoke-SbaVcVim -VcHost $vc -Path ('/VmwareDistributedVirtualSwitch/{0}/name' -f [string]$cfg.distributedVirtualSwitch.value) -CorrelationId $CorrelationId) } catch {}
                } elseif ($type -eq 'Network') {
                    $nic.Network = [string](Invoke-SbaVcVim -VcHost $vc -Path ('/Network/{0}/name' -f $id) -CorrelationId $CorrelationId)
                    $nic.Kind = 'standard'
                    if ($hostMo) {
                        if ($null -eq $std) {
                            $std = @{}
                            $cm = Invoke-SbaVcVim -VcHost $vc -Path ('/HostSystem/{0}/configManager' -f $hostMo) -CorrelationId $CorrelationId
                            $ni = Invoke-SbaVcVim -VcHost $vc -Path ('/HostNetworkSystem/{0}/networkInfo' -f $cm.networkSystem.value) -CorrelationId $CorrelationId
                            foreach ($pg in @($ni.portgroup)) { $std[([string]$pg.spec.name).ToLowerInvariant()] = $pg.spec }
                        }
                        $sp = $std[$nic.Network.ToLowerInvariant()]
                        if ($sp) { $nic.Vlan = [int]$sp.vlanId; $nic.Switch = [string]$sp.vswitchName }
                    }
                } else { $nic.Kind = $type }
            } catch {}
            [void]$nics.Add($nic)
        }
        $text = (@($nics | ForEach-Object {
            $bits = @($_.Kind) + @($(if ($_.Switch) { $_.Switch })) + @($(if ($null -ne $_.Vlan) { 'VLAN ' + $_.Vlan }))
            '{0} ({1})' -f $_.Network, ($bits -join ', ') }) -join '; ')
        return [pscustomobject]@{ Found = $true; VCenter = $vc; Name = [string]$vm.name; MoRef = $mo; Nics = $nics.ToArray(); Text = $text }
    }
    return [pscustomobject]@{ Found = $false; VCenter = ''; Name = ''; MoRef = ''; Nics = @(); Text = '' }
}

function Test-SbaVcVmIsInfrastructure {
    <#
    .SYNOPSIS
        True when a VM is not expected to be backed up.
    .DESCRIPTION
        The Unprotected view is only useful if it lists genuine protection
        gaps. Left raw it reports 42 VMs here, but that count includes
        vSphere's own vCLS cluster-agent VMs and the two Virtual Lab proxy
        appliances -- machines that are created and destroyed by vCenter and
        VBR and must never be backed up. Counting them as gaps would train the
        operator to ignore the whole view.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Name,
        [string[]]$LabApplianceNames = @()
    )
    if (-not $Name) { return $false }
    if ($Name -match '^vCLS-') { return $true }                 # vSphere Cluster Services agent
    if ($Name -match '^Virtual_Lab_') { return $true }           # SureBackup proxy appliance
    # A machine THIS TOOL published into a lab: Veeam registers the booted
    # copy as "<name>_<32 hex>" and unregisters it when the session ends. An
    # inventory refresh that overlaps a run used to record it as a machine of
    # the operator's, and from the next refresh it was a machine that exists
    # nowhere -- one permanent Stale row per verified machine, all of them
    # ours. Five of them had accumulated by 2026-09-12.
    if ($Name -match '_[0-9a-f]{32}$') { return $true }
    foreach ($a in $LabApplianceNames) {
        if ($a -and $Name -eq $a) { return $true }
    }
    return $false
}

# endregion

# region Host load (vSphere Web Services over JSON) ----------------------------
#
# The Automation REST API above has no performance data at all: /api/vcenter/host
# gives a host's name and connection state and nothing about how busy it is.
# The load of a lab's ESXi host lives in the older Web Services API, which
# vSphere 8.0 Update 1 and later also serve as JSON under /sdk/vim25/<release>
# -- same credentials, a session of its own. Measured 2026-09-29 against
# vCenter 8.0.2: HostSystem summary answers in ~100 ms, a 30-day QueryPerf in
# ~500 ms.
#
# Older vCenters simply have no JSON endpoint; Get-SbaVcVimRelease returns
# $null for them and the Virtual Labs page says host load is not available,
# rather than this tool pulling in a SOAP client for a page's charts.
$script:VimSessions = @{}

function Get-SbaVcVimRelease {
    <#
    .SYNOPSIS
        The newest VI/JSON release a vCenter serves, or $null before 8.0 U1.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [bool]$SkipCertificateCheck = $true)
    $splat = @{ Uri = ('https://{0}/sdk/vimServiceVersions.xml' -f $VcHost); TimeoutSec = 30; ErrorAction = 'Stop' }
    if ($SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
    $xml = [string](Invoke-WebRequest @splat).Content
    $best = $null
    foreach ($m in [regex]::Matches($xml, '<version>\s*([0-9.]+)\s*</version>')) {
        $v = $null
        if (-not [version]::TryParse($m.Groups[1].Value, [ref]$v)) { continue }
        if ($v -lt [version]'8.0.1.0') { continue }            # VI/JSON arrived in 8.0 Update 1
        if (-not $best -or $v -gt $best) { $best = $v }
    }
    if ($best) { return $best.ToString() }
    return $null
}

function Connect-SbaVcVim {
    <#
    .SYNOPSIS
        Opens a VI/JSON session with the vCenter's stored credentials.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [string]$CorrelationId)
    Assert-SbaRestHost
    $VcHost = Get-SbaVcKey -VcHost $VcHost
    $entry = @(Get-SbaConfiguredVCenters) | Where-Object { $_.Host -eq $VcHost } | Select-Object -First 1
    if (-not $entry) { throw ('vCenter {0} is not configured.' -f $VcHost) }
    if (-not $entry.HasPassword) { throw ('vCenter {0}: password is not stored.' -f $VcHost) }
    $skip = [bool]$entry.SkipCertCheck
    $release = Get-SbaVcVimRelease -VcHost $VcHost -SkipCertificateCheck $skip
    if (-not $release) { throw ('vCenter {0} does not serve the vSphere JSON API (needs vCenter 8.0 Update 1 or later).' -f $VcHost) }
    $base = 'https://{0}/sdk/vim25/{1}' -f $VcHost, $release
    $splat = @{
        Uri = "$base/SessionManager/SessionManager/Login"; Method = 'Post'; ContentType = 'application/json'
        Body = (@{ userName = $entry.Username; password = $entry.Password } | ConvertTo-Json -Compress)
        TimeoutSec = 60; ErrorAction = 'Stop'
    }
    if ($skip) { $splat['SkipCertificateCheck'] = $true }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = Invoke-WebRequest @splat
    } catch {
        Write-SbaApiTrace -Api VC -Method POST -Path '/sdk/vim25/SessionManager/Login' -DurationMs $sw.ElapsedMilliseconds `
            -CorrelationId $CorrelationId -ErrorMessage $_.Exception.Message -Context @{ vcenter = $VcHost }
        throw ('vCenter {0}: JSON API login failed: {1}' -f $VcHost, $_.Exception.Message)
    }
    $sid = @($resp.Headers['vmware-api-session-id'])[0]
    if (-not $sid) { throw ('vCenter {0}: JSON API login returned no session.' -f $VcHost) }
    Write-SbaApiTrace -Api VC -Method POST -Path '/sdk/vim25/SessionManager/Login' -StatusCode 200 `
        -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId -Context @{ vcenter = $VcHost; release = $release }
    $script:VimSessions[$VcHost] = @{ Host = $VcHost; Base = $base; Release = $release; SessionId = [string]$sid; Skip = $skip; Counters = $null }
    return $script:VimSessions[$VcHost]
}

function Disconnect-SbaVcVim {
    <#
    .SYNOPSIS
        Logs out every open VI/JSON session (or one), so a refresh that runs
        every hour does not leave a session behind on vCenter each time.
    #>
    [CmdletBinding()]
    param([string]$VcHost)
    $keys = if ($VcHost) { @(Get-SbaVcKey -VcHost $VcHost) } else { @($script:VimSessions.Keys) }
    foreach ($k in $keys) {
        if (-not $script:VimSessions.ContainsKey($k)) { continue }
        $s = $script:VimSessions[$k]
        try {
            $splat = @{ Uri = "$($s.Base)/SessionManager/SessionManager/Logout"; Method = 'Post'; ContentType = 'application/json'
                        Body = '{}'; Headers = @{ 'vmware-api-session-id' = $s.SessionId }; TimeoutSec = 20; ErrorAction = 'Stop' }
            if ($s.Skip) { $splat['SkipCertificateCheck'] = $true }
            [void](Invoke-WebRequest @splat)
        } catch {}
        [void]$script:VimSessions.Remove($k)
    }
}

function Invoke-SbaVcVim {
    <#
    .SYNOPSIS
        One VI/JSON call, logging in on first use and once more on an
        expired session.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VcHost,
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('GET','POST')][string]$Method = 'GET',
        $Body,
        [string]$CorrelationId,
        [switch]$NoRetry
    )
    $VcHost = Get-SbaVcKey -VcHost $VcHost
    $s = if ($script:VimSessions.ContainsKey($VcHost)) { $script:VimSessions[$VcHost] } else { Connect-SbaVcVim -VcHost $VcHost -CorrelationId $CorrelationId }
    $splat = @{ Uri = "$($s.Base)$Path"; Method = $Method; Headers = @{ 'vmware-api-session-id' = $s.SessionId }; TimeoutSec = 120; ErrorAction = 'Stop' }
    if ($s.Skip) { $splat['SkipCertificateCheck'] = $true }
    if ($Method -eq 'POST') {
        $splat['ContentType'] = 'application/json'
        $splat['Body'] = if ($null -eq $Body) { '{}' } else { $Body | ConvertTo-Json -Depth 12 -Compress }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-RestMethod @splat
        Write-SbaApiTrace -Api VC -Method $Method -Path "/sdk/vim25$Path" -StatusCode 200 -DurationMs $sw.ElapsedMilliseconds `
            -CorrelationId $CorrelationId -Context @{ vcenter = $VcHost }
        return $r
    } catch {
        $fault = $null
        try { if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $fault = ($_.ErrorDetails.Message | ConvertFrom-Json)._typeName } } catch {}
        if ($fault -eq 'NotAuthenticated' -and -not $NoRetry) {
            [void]$script:VimSessions.Remove($VcHost)
            [void](Connect-SbaVcVim -VcHost $VcHost -CorrelationId $CorrelationId)
            return (Invoke-SbaVcVim -VcHost $VcHost -Path $Path -Method $Method -Body $Body -CorrelationId $CorrelationId -NoRetry)
        }
        $detail = $_.Exception.Message
        try { if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = '{0} | body: {1}' -f $detail, $_.ErrorDetails.Message } } catch {}
        Write-SbaApiTrace -Api VC -Method $Method -Path "/sdk/vim25$Path" -DurationMs $sw.ElapsedMilliseconds `
            -CorrelationId $CorrelationId -ErrorMessage $detail -Context @{ vcenter = $VcHost }
        throw ('vCenter {0}: {1} /sdk/vim25{2} failed: {3}' -f $VcHost, $Method, $Path, $detail)
    }
}

# ---- screenshots of a lab copy (24/11/2026) --------------------------------
#
# Evidence of what a verified machine's screen showed in the lab. vCenter's
# own /screen page is part of the managed object browser, which vCenter 8
# keeps off, so the picture is taken the documented way: CreateScreenshot_Task
# writes a PNG into the VM's own folder, it is downloaded through /folder
# with the session cookie, and the file is deleted again at once. Only ever
# called for the lab copy, whose folder lives on Veeam's vPower NFS store (or
# the lab's redirect cache) and goes with the lab: nothing is written next to
# a production machine.

function Test-SbaLabCopyName {
    # Whether a VM name in vCenter is the lab copy of a machine: the same
    # name, or the name with a suffix Veeam adds ("dc1_", "dc1 (", "dc1-").
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Candidate, [string]$Name)
    if (-not $Candidate -or -not $Name) { return $false }
    if ($Candidate -ieq $Name) { return $true }
    if ($Candidate.Length -le $Name.Length) { return $false }
    if (-not $Candidate.StartsWith($Name, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return ($Candidate[$Name.Length] -in @('_', ' ', '-', '('))
}

function Find-SbaVcLabCopy {
    <#
    .SYNOPSIS
        The moref of a machine's running copy on a lab's ESXi host, or $null.
    .DESCRIPTION
        The powered-on VMs of the lab's host whose name is the machine's
        (Test-SbaLabCopyName), never the production machine itself
        (-ExcludeMoRef). Exactly one, or none: a guess could photograph the
        wrong machine. With the lab's resource pool (-PoolMoRef) only that
        pool is asked, which holds the lab's own copies: dc1 ran in two labs
        of one host at once, as itself and as another machine's dependency,
        and had no picture (24/11/2026).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$HostMoRef, [Parameter(Mandatory)][string]$Name,
          [string]$ExcludeMoRef, [string]$PoolMoRef, [string]$CorrelationId)
    $where = $(if ($PoolMoRef) { @{ resource_pools = [string[]]@($PoolMoRef); power_states = [string[]]@('POWERED_ON') } } else { @{ hosts = [string[]]@($HostMoRef); power_states = [string[]]@('POWERED_ON') } })
    $vms = $null
    try { $vms = @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -Query $where -CorrelationId $CorrelationId) }
    catch {
        # A pool that is gone (the lab was rebuilt): by the host, as without one.
        if (-not $PoolMoRef) { throw }
        $vms = @(Invoke-SbaVcApi -Path '/api/vcenter/vm' -VcHost $VcHost -Query @{ hosts = [string[]]@($HostMoRef); power_states = [string[]]@('POWERED_ON') } -CorrelationId $CorrelationId)
    }
    $hit = @($vms | Where-Object { $_ -and [string]$_.vm -ne $ExcludeMoRef -and (Test-SbaLabCopyName -Candidate ([string]$_.name) -Name $Name) })
    # Several: the one named as Veeam names its copies, "<name>_<32 hex>".
    if ($hit.Count -gt 1) { $hit = @($hit | Where-Object { [string]$_.name -match ('^' + [regex]::Escape($Name) + '_[0-9a-fA-F]{32}$') }) }
    if ($hit.Count -eq 1) { return [string]$hit[0].vm }
    return $null
}

function Get-SbaVcGuestState {
    <#
    .SYNOPSIS
        What vCenter shows of a VM's guest right now: VMware Tools, address,
        heartbeat, a crash, a question it waits on. Two reads, nothing written.
    .DESCRIPTION
        For a lab copy whose heartbeat does not come (24/11/2026): Veeam only
        says "OS did not boot in the allotted time", also when the sign-in
        screen is there and VMware Tools is what does not answer. Tools is
        'running', 'not running', 'not installed' or 'unknown'.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$MoRef, [string]$CorrelationId, [switch]$Light)
    $f = { param($o, $n) if ($null -ne $o -and $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $sum = Invoke-SbaVcVim -VcHost $VcHost -Path ('/VirtualMachine/{0}/summary' -f $MoRef) -CorrelationId $CorrelationId
    $g = $null
    # -Light: the summary alone; it has no crash and no Tools version.
    if (-not $Light) { try { $g = Invoke-SbaVcVim -VcHost $VcHost -Path ('/VirtualMachine/{0}/guest' -f $MoRef) -CorrelationId $CorrelationId } catch {} }
    $rt = & $f $sum 'runtime'; $qs = & $f $sum 'quickStats'; $sg = & $f $sum 'guest'
    $src = $(if ($g) { $g } else { $sg })
    $run = [string](& $f $src 'toolsRunningStatus'); $ver = [string](& $f $src 'toolsVersionStatus2')
    $tools = $(if ($run -in @('guestToolsRunning', 'guestToolsExecutingScripts')) { 'running' }
               elseif ($ver -eq 'guestToolsNotInstalled') { 'not installed' }
               elseif ($run -eq 'guestToolsNotRunning') { 'not running' } else { 'unknown' })
    $ips = @($(foreach ($n in @(& $f $g 'net')) { if ($n) { @(& $f $n 'ipAddress') } })) + @([string](& $f $src 'ipAddress'))
    $ques = & $f $rt 'question'
    return [pscustomobject]@{
        Power = [string](& $f $rt 'powerState'); Tools = $tools; ToolsVersion = [string](& $f $g 'toolsVersion')
        Ips = @($ips | Where-Object { $_ } | Select-Object -Unique)
        Heartbeat = [string](& $f $qs 'guestHeartbeatStatus'); UptimeSec = [int64](Get-SbaOrElse (& $f $qs 'uptimeSeconds') 0)
        CpuMhz = [int](Get-SbaOrElse (& $f $qs 'overallCpuUsage') 0); Crashed = [bool](& $f $g 'guestKernelCrashed')
        Question = [string]$(if ($ques) { & $f $ques 'text' } else { '' })
    }
}

function Get-SbaVcVmDatacenter {
    # A VM's datacenter (moref and name), up its parents. Cached per vCenter.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$MoRef, [string]$CorrelationId)
    $vk = '{0}|{1}' -f $VcHost, $MoRef
    if ($script:SbaVcDcOf.ContainsKey($vk)) { return $script:SbaVcDcOf[$vk] }
    $cur = Invoke-SbaVcVim -VcHost $VcHost -Path ('/VirtualMachine/{0}/parent' -f $MoRef) -CorrelationId $CorrelationId
    # The copies of one lab share a folder.
    $fk = '{0}|{1}' -f $VcHost, [string]$(if ($cur) { $cur.value })
    if ($cur -and $script:SbaVcDcOf.ContainsKey($fk)) { $script:SbaVcDcOf[$vk] = $script:SbaVcDcOf[$fk]; return $script:SbaVcDcOf[$fk] }
    $guard = 0
    while ($cur -and [string]$cur.type -ne 'Datacenter' -and $guard++ -lt 16) {
        $cur = Invoke-SbaVcVim -VcHost $VcHost -Path ('/{0}/{1}/parent' -f [string]$cur.type, [string]$cur.value) -CorrelationId $CorrelationId
    }
    if (-not $cur -or [string]$cur.type -ne 'Datacenter') { throw 'The machine''s datacenter could not be found.' }
    $key = '{0}|{1}' -f $VcHost, [string]$cur.value
    if (-not $script:SbaVcDcNames.ContainsKey($key)) {
        $n = [string](Invoke-SbaVcVim -VcHost $VcHost -Path ('/Datacenter/{0}/name' -f [string]$cur.value) -CorrelationId $CorrelationId)
        $script:SbaVcDcNames[$key] = $n -replace '%2[fF]', '/' -replace '%5[cC]', '\' -replace '%25', '%'
    }
    $dc = [pscustomobject]@{ MoRef = [string]$cur.value; Name = $script:SbaVcDcNames[$key] }
    $script:SbaVcDcOf[$vk] = $dc; $script:SbaVcDcOf[$fk] = $dc
    return $dc
}
$script:SbaVcDcNames = @{}
$script:SbaVcDcOf = @{}

function Save-SbaVcScreenshot {
    <#
    .SYNOPSIS
        A picture of a VM's console, saved as a JPEG at -OutFile. Returns its
        size in bytes.
    .DESCRIPTION
        CreateScreenshot_Task, the PNG downloaded from the datastore, then
        deleted there; the JPEG is scaled to at most -MaxWidth pixels. The
        datastore file is deleted even when the download or the conversion
        fails. Throws on failure: the caller decides what a missing picture
        means (nothing, for a verification).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$MoRef, [Parameter(Mandatory)][string]$OutFile,
          [int]$MaxWidth = 1024, [int]$Quality = 72, [string]$CorrelationId)
    $VcHost = Get-SbaVcKey -VcHost $VcHost
    $task = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path ('/VirtualMachine/{0}/CreateScreenshot_Task' -f $MoRef) -Body @{} -CorrelationId $CorrelationId
    $info = Wait-SbaVcTask -VcHost $VcHost -Task $task -What 'The screenshot' -TimeoutSec 60 -CorrelationId $CorrelationId
    $dsPath = [string]$(if ($info.result -and $info.result.PSObject.Properties['_value']) { $info.result._value } else { $info.result })
    if ($dsPath -notmatch '^\[(?<ds>[^\]]+)\]\s*(?<p>.+)$') { throw ('vCenter returned an unexpected screenshot path: {0}' -f $dsPath) }
    $ds = $Matches['ds']; $rel = $Matches['p']
    $dc = Get-SbaVcVmDatacenter -VcHost $VcHost -MoRef $MoRef -CorrelationId $CorrelationId
    $png = [IO.Path]::Combine([IO.Path]::GetTempPath(), ('sba-screen-{0}.png' -f [guid]::NewGuid().ToString('N')))
    try {
        $s = $script:VimSessions[$VcHost]
        $web = New-Object Microsoft.PowerShell.Commands.WebRequestSession
        $web.Cookies.Add((New-Object System.Net.Cookie('vmware_soap_session', ('"{0}"' -f $s.SessionId), '/', $VcHost)))
        $url = 'https://{0}/folder/{1}?dcPath={2}&dsName={3}' -f $VcHost, (($rel -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'),
                [uri]::EscapeDataString($dc.Name), [uri]::EscapeDataString($ds)
        $splat = @{ Uri = $url; WebSession = $web; TimeoutSec = 60; OutFile = $png; ErrorAction = 'Stop' }
        if ($s.Skip) { $splat['SkipCertificateCheck'] = $true }
        Invoke-WebRequest @splat
        Add-Type -AssemblyName System.Drawing
        $img = [System.Drawing.Image]::FromFile($png)
        try {
            $w = [Math]::Min($MaxWidth, $img.Width); $h = [int][Math]::Round($img.Height * $w / [double]$img.Width)
            $bmp = New-Object System.Drawing.Bitmap($w, $h)
            try {
                $g = [System.Drawing.Graphics]::FromImage($bmp)
                $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $g.DrawImage($img, 0, 0, $w, $h); $g.Dispose()
                $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
                $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
                $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]$Quality)
                $dir = Split-Path -Parent $OutFile
                if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $bmp.Save($OutFile, $codec, $ep)
            } finally { $bmp.Dispose() }
        } finally { $img.Dispose() }
        return (Get-Item -LiteralPath $OutFile).Length
    } finally {
        Remove-Item -LiteralPath $png -Force -ErrorAction SilentlyContinue
        try {
            $del = Invoke-SbaVcVim -VcHost $VcHost -Method POST -Path '/FileManager/FileManager/DeleteDatastoreFile_Task' `
                        -Body @{ name = $dsPath; datacenter = @{ _typeName = 'ManagedObjectReference'; type = 'Datacenter'; value = $dc.MoRef } } -CorrelationId $CorrelationId
            # Not waited for: the file lies in the lab copy's own folder, which
            # goes with the lab.
            [void]$del
        } catch {
            Write-SbaLogWarn -Component 'VCRest' -CorrelationId $CorrelationId -Message 'Could not remove a screenshot file from the datastore' `
                -Context @{ vcenter = $VcHost; file = $dsPath; error = $_.Exception.Message }
        }
    }
}

function Get-SbaVcHostStats {
    <#
    .SYNOPSIS
        An ESXi host's hardware, its CPU and memory load right now, and
        whether it is in maintenance mode ($null: vCenter did not say).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$HostMoRef, [string]$CorrelationId)
    $sm = Invoke-SbaVcVim -VcHost $VcHost -Path ('/HostSystem/{0}/summary' -f $HostMoRef) -CorrelationId $CorrelationId
    $hw = $sm.hardware; $qs = $sm.quickStats
    $maint = $null
    if ($sm.PSObject.Properties['runtime'] -and $sm.runtime -and $sm.runtime.PSObject.Properties['inMaintenanceMode']) { $maint = [bool]$sm.runtime.inMaintenanceMode }
    $cores  = [int](Get-SbaOrElse $hw.numCpuCores 0)
    # Logical CPUs: ESXi lets a machine have up to this many vCPU.
    $threads = [int](Get-SbaOrElse $hw.numCpuThreads $cores)
    $totMhz = [int64]$cores * [int64](Get-SbaOrElse $hw.cpuMhz 0)
    $memMib = [int64]([int64](Get-SbaOrElse $hw.memorySize 0) / 1MB)
    $cpuUse = [int64](Get-SbaOrElse $qs.overallCpuUsage 0)
    $memUse = [int64](Get-SbaOrElse $qs.overallMemoryUsage 0)     # MB
    return [pscustomobject]@{
        CpuModel = [string]$hw.cpuModel
        Cores    = $cores
        Threads  = $threads
        Maintenance = $maint
        MemUsedMib = $memUse
        CpuMhz   = $totMhz
        MemMib   = $memMib
        CpuPct   = $(if ($totMhz -gt 0) { [Math]::Round($cpuUse * 100.0 / $totMhz, 1) } else { $null })
        MemPct   = $(if ($memMib -gt 0) { [Math]::Round($memUse * 100.0 / $memMib, 1) } else { $null })
    }
}

function Find-SbaVcResourcePool {
    <#
    .SYNOPSIS
        The moref of a resource pool, from the name Veeam gives for a lab and
        the lab's ESXi host. $null when vCenter has none, or more than one.
    .DESCRIPTION
        Pool names are not unique across a vCenter, so the lab's host narrows
        the search. A pool in a cluster belongs to the cluster rather than to
        one host, so a search by host that finds nothing is retried by name
        alone -- and accepted only if exactly one pool carries it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$Name, [string]$HostMoRef, [string]$CorrelationId)
    $base = '/api/vcenter/resource-pool?names=' + [uri]::EscapeDataString($Name)
    $r = @()
    if ($HostMoRef) { $r = @(Invoke-SbaVcApi -VcHost $VcHost -Path ($base + '&hosts=' + [uri]::EscapeDataString($HostMoRef)) -CorrelationId $CorrelationId) }
    if (-not $r.Count) { $r = @(Invoke-SbaVcApi -VcHost $VcHost -Path $base -CorrelationId $CorrelationId) }
    $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['resource_pool'] })
    if ($r.Count -eq 1) { return [string]$r[0].resource_pool }
    return $null
}

function Get-SbaVcPoolState {
    <#
    .SYNOPSIS
        A resource pool's four settings for memory and CPU, and how much of
        its memory it may use right now.
    .DESCRIPTION
        Limits and reservations come back in MB and MHz; a limit of -1 means
        unlimited and is returned as $null. MemMaxUsageMib is vSphere's own
        upper bound on the pool's use -- its limit, or what its parent allows,
        whichever is lower -- and MemUsedMib what its machines use now.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$VcHost, [Parameter(Mandatory)][string]$PoolMoRef, [string]$CorrelationId)
    $cfg = Invoke-SbaVcVim -VcHost $VcHost -Path ('/ResourcePool/{0}/config' -f $PoolMoRef) -CorrelationId $CorrelationId
    $rt  = Invoke-SbaVcVim -VcHost $VcHost -Path ('/ResourcePool/{0}/runtime' -f $PoolMoRef) -CorrelationId $CorrelationId
    $m = $cfg.memoryAllocation; $c = $cfg.cpuAllocation
    $lim = { param($v) if ($null -eq $v -or [int64]$v -lt 0) { $null } else { [int64]$v } }
    $mib = { param($b) if ($null -eq $b) { $null } else { [int64]([int64]$b / 1MB) } }
    return [pscustomobject]@{
        MemLimitMib           = (& $lim $m.limit)
        MemReservationMib     = [int64](Get-SbaOrElse $m.reservation 0)
        MemExpandable         = [bool]$m.expandableReservation
        MemShares             = [string]$m.shares.level
        CpuLimitMhz           = (& $lim $c.limit)
        CpuReservationMhz     = [int64](Get-SbaOrElse $c.reservation 0)
        CpuExpandable         = [bool]$c.expandableReservation
        CpuShares             = [string]$c.shares.level
        MemMaxUsageMib        = (& $mib $rt.memory.maxUsage)
        MemUsedMib            = (& $mib $rt.memory.overallUsage)
        MemUnreservedForVmMib = (& $mib $rt.memory.unreservedForVm)
    }
}

function Get-SbaVcHostPerf {
    <#
    .SYNOPSIS
        A host's CPU and memory use from vCenter's own history, since a moment.
    .DESCRIPTION
        vCenter keeps each statistic at four resolutions: 5 minutes for a day,
        30 minutes for a week, 2 hours for a month, a day for a year. Each
        stretch of the requested span is asked at the finest resolution that
        still covers it, so a first call backfills a year and every later
        call, made within the hour, comes back at five minutes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VcHost,
        [Parameter(Mandatory)][string]$HostMoRef,
        [datetime]$SinceUtc = ([DateTime]::UtcNow.AddDays(-365)),
        [string]$CorrelationId
    )
    $VcHost = Get-SbaVcKey -VcHost $VcHost
    if (-not $script:VimSessions.ContainsKey($VcHost)) { [void](Connect-SbaVcVim -VcHost $VcHost -CorrelationId $CorrelationId) }
    $sess = $script:VimSessions[$VcHost]
    if (-not $sess.Counters) {
        $cpu = $null; $mem = $null
        foreach ($c in @(Invoke-SbaVcVim -VcHost $VcHost -Path '/PerformanceManager/PerfMgr/perfCounter' -CorrelationId $CorrelationId)) {
            if ($c.rollupType -ne 'average' -or $c.nameInfo.key -ne 'usage') { continue }
            if ($c.groupInfo.key -eq 'cpu') { $cpu = [int]$c.key }
            elseif ($c.groupInfo.key -eq 'mem') { $mem = [int]$c.key }
        }
        if ($null -eq $cpu -or $null -eq $mem) { throw ('vCenter {0} has no cpu.usage / mem.usage counters.' -f $VcHost) }
        $sess.Counters = @{ Cpu = $cpu; Mem = $mem }
    }
    $ids = @(@{ _typeName = 'PerfMetricId'; counterId = $sess.Counters.Cpu; instance = '' },
             @{ _typeName = 'PerfMetricId'; counterId = $sess.Counters.Mem; instance = '' })
    $now   = [DateTime]::UtcNow
    $since = $SinceUtc.ToUniversalTime()
    $segs = @(
        @{ Iv = 86400; From = $now.AddDays(-365); To = $now.AddDays(-30) },
        @{ Iv = 7200;  From = $now.AddDays(-30);  To = $now.AddDays(-7) },
        @{ Iv = 1800;  From = $now.AddDays(-7);   To = $now.AddDays(-1) },
        @{ Iv = 300;   From = $now.AddDays(-1);   To = $now }
    )
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($g in $segs) {
        $from = if ($since -gt $g.From) { $since } else { $g.From }
        if ($from -ge $g.To) { continue }
        $spec = @{ querySpec = @(@{
            _typeName  = 'PerfQuerySpec'
            entity     = @{ _typeName = 'ManagedObjectReference'; type = 'HostSystem'; value = $HostMoRef }
            startTime  = $from.ToString('yyyy-MM-ddTHH:mm:ssZ'); endTime = $g.To.ToString('yyyy-MM-ddTHH:mm:ssZ')
            intervalId = $g.Iv; metricId = $ids; format = 'normal'
        }) }
        $res = @(Invoke-SbaVcVim -VcHost $VcHost -Path '/PerformanceManager/PerfMgr/QueryPerf' -Method POST -Body $spec -CorrelationId $CorrelationId)
        foreach ($ent in $res) {
            if (-not $ent -or -not $ent.PSObject.Properties['sampleInfo']) { continue }
            $times = @($ent.sampleInfo)
            $series = @{}
            foreach ($v in @($ent.value)) { $series[[int]$v.id.counterId] = @($v.value) }
            $cpuS = $series[$sess.Counters.Cpu]; $memS = $series[$sess.Counters.Mem]
            for ($i = 0; $i -lt $times.Count; $i++) {
                $t = $times[$i].timestamp
                $at = if ($t -is [datetime]) { if ($t.Kind -eq 'Unspecified') { [DateTime]::SpecifyKind($t, 'Utc') } else { $t.ToUniversalTime() } }
                      else { [DateTime]::Parse([string]$t, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) }
                # Values come in hundredths of a percent; -1 means no sample.
                $c = if ($cpuS -and $i -lt $cpuS.Count -and [double]$cpuS[$i] -ge 0) { [Math]::Round([double]$cpuS[$i] / 100.0, 2) } else { $null }
                $m = if ($memS -and $i -lt $memS.Count -and [double]$memS[$i] -ge 0) { [Math]::Round([double]$memS[$i] / 100.0, 2) } else { $null }
                if ($null -eq $c -and $null -eq $m) { continue }
                [void]$out.Add([pscustomobject]@{ AtUtc = $at; CpuPct = $c; MemPct = $m; IntervalSec = $g.Iv })
            }
        }
    }
    return $out.ToArray()
}

# endregion
