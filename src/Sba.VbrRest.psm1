#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.VbrRest -----------------------------------------------------------
#
# VBR REST API v1.3-rev1 client.
#
# This module owns everything the tool can legitimately do over REST: protected
# VM discovery, restore points, restorability, provisioned size, VM -> backup
# job mapping, job census, managed servers and the SMTP defaults.
#
# It deliberately does NOT touch SureBackup. Verified on this build: the whole
# classic SureBackup surface is absent from REST -- 0 occurrences of
# VirtualLab / ApplicationGroup in the 332-path spec, 'SureBackup' rejected as
# an EJobType with HTTP 400, and even the *sessions* invisible
# (?typeFilter=SureBackup returns total:0 while Get-VBRSureBackupSession
# returns 50). Labs, jobs, sessions and per-VM results live in Sba.Veeam.psm1.
#
# Host requirement: PowerShell 7. On 5.1, Invoke-RestMethod against port 9419
# fails with "The underlying connection was closed" even with TLS 1.2 forced.

$script:VbrSession = $null

# The licence verdict for this process, cached after the first data call that
# settled it. Re-probed only on request: a licence can be installed while the
# service runs, but nothing is gained by asking VBR again on every call.
$script:VbrRestriction = $null

function Test-SbaVbrLicenseMessage {
    <#
    .SYNOPSIS
        Whether a VBR REST failure is the licence gate rather than a fault.
    .DESCRIPTION
        The REST API is an Enterprise Plus / VUL feature. On a lesser edition
        VBR does NOT answer 401 or 403 -- it answers 400 with

            {"errorCode":"UnknownError","message":"License restrictions apply.",
             "title":"License restrictions apply.","status":400}

        for every data endpoint, while /api/oauth2/token and
        /api/v1/serverInfo keep working. Measured on a customer bundle
        2026-09-16 (VBR 13.0.2.29): login 200, serverInfo 200,
        backupObjects 400, managedServers 400.

        That combination is what makes the failure expensive to diagnose -- the
        connection test passes, the credentials are right, the port is right,
        and only the calls carrying data come back empty. So it is matched
        explicitly and named, rather than reported as a bad request.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Detail)
    if (-not $Detail) { return $false }
    return ($Detail -imatch 'License\s+restrictions?\s+apply')
}

function Set-SbaVbrRestriction {
    # Recorded once per process. The warning is emitted on first detection
    # only: the inventory path alone would otherwise log it per machine, and
    # the log is the thing we ask the customer to send.
    [CmdletBinding()]
    param([string]$Path, [string]$Detail, [string]$CorrelationId)
    if ($script:VbrRestriction -and $script:VbrRestriction.Restricted) { return }
    $script:VbrRestriction = @{
        Restricted  = $true
        Path        = $Path
        Detail      = $Detail
        DetectedUtc = [DateTime]::UtcNow
    }
    Write-SbaLogWarn -Component 'VbrRest' -CorrelationId $CorrelationId `
        -Message 'VBR REST data endpoints are closed by license restrictions; the Veeam PowerShell module will be used instead' `
        -Context @{ path = $Path; vbrMessage = 'License restrictions apply.' }
}

function Get-SbaVbrLicenseHint {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return ('The VBR REST API is an Enterprise Plus / VUL feature. The license on this backup server does not ' +
            'include it, so VBR answers every REST data request with HTTP 400 "License restrictions apply." while ' +
            'still accepting the login -- which is why the connection test passes. No setting here fixes that: ' +
            'either install a license covering the REST API, or leave it. Discovery, restore points, sizing and ' +
            'job mapping run through the local Veeam PowerShell module instead, which no edition restricts. ' +
            'Get-VBRInstalledLicense on this server shows the edition in force.')
}

function Get-SbaVbrRestCapability {
    <#
    .SYNOPSIS
        Whether REST can actually return data, as opposed to merely answering.
    .DESCRIPTION
        Test-SbaVbrRest calls /api/v1/serverInfo, which is open on every
        edition, so it cannot tell a usable REST API from a licence-gated one.
        This probes the cheapest real data endpoint instead and caches the
        verdict for the process.

        Never throws: the caller is choosing a data source, and an exception
        there would turn a recoverable situation into an outage.
    #>
    [CmdletBinding()]
    param([switch]$Refresh, [string]$CorrelationId)

    if ($script:VbrRestriction -and -not $Refresh) {
        $isRestricted = [bool]$script:VbrRestriction.Restricted
        return [pscustomobject]@{
            DataAccess = -not $isRestricted
            Restricted = $isRestricted
            Detail     = [string]$script:VbrRestriction.Detail
            Hint       = $(if ($isRestricted) { Get-SbaVbrLicenseHint } else { $null })
            Probed     = $false
        }
    }

    $restricted = $false
    $detail     = $null
    $ok         = $false
    try {
        [void](Invoke-SbaVbrApi -Path '/api/v1/backupObjects' -Query @{ limit = 1 } -CorrelationId $CorrelationId)
        $ok = $true
        $script:VbrRestriction = @{
            Restricted = $false; Path = '/api/v1/backupObjects'; Detail = $null; DetectedUtc = [DateTime]::UtcNow
        }
    } catch {
        $detail = $_.Exception.Message
        # Invoke-SbaVbrApi has already recorded the restriction when that is
        # what this was; anything else is a genuine fault and stays uncached,
        # so the next call retries instead of inheriting a verdict.
        $restricted = [bool]($script:VbrRestriction -and $script:VbrRestriction.Restricted)
    }
    return [pscustomobject]@{
        DataAccess = $ok
        Restricted = $restricted
        Detail     = $detail
        Hint       = $(if ($restricted) { Get-SbaVbrLicenseHint } else { $null })
        Probed     = $true
    }
}

function Get-SbaVbrSessionState {
    [CmdletBinding()]
    param()
    if (-not $script:VbrSession) { return $null }
    return [pscustomobject]@{
        BaseUrl     = $script:VbrSession.BaseUrl
        ApiVersion  = $script:VbrSession.ApiVersion
        Username    = $script:VbrSession.Username
        Connected   = [bool]$script:VbrSession.AccessToken
        ExpiresUtc  = $script:VbrSession.ExpiresUtc
        SecondsLeft = if ($script:VbrSession.ExpiresUtc) {
                          [int]([Math]::Max(0, ($script:VbrSession.ExpiresUtc - [DateTime]::UtcNow).TotalSeconds))
                      } else { 0 }
    }
}

function Connect-SbaVbrRest {
    <#
    .SYNOPSIS
        Acquires a bearer token from the VBR REST API.
    .DESCRIPTION
        Credentials default to config.json (username) plus the DPAPI secret
        store (password), so the unattended nightly run needs no arguments.
    #>
    [CmdletBinding()]
    param(
        [string]$BaseUrl,
        [string]$ApiVersion,
        [string]$Username,
        [string]$Password,
        [switch]$SkipCertificateCheck,
        [string]$CorrelationId
    )
    Assert-SbaRestHost

    $cfg = Import-SbaConfig
    if (-not $BaseUrl)    { $BaseUrl    = $cfg.vbr.baseUrl }
    if (-not $ApiVersion) { $ApiVersion = $cfg.vbr.apiVersion }
    if (-not $Username)   { $Username   = $cfg.vbr.username }
    if (-not $Password)   { $Password   = Get-SbaSecret -Name 'vbr.password' }
    if (-not $PSBoundParameters.ContainsKey('SkipCertificateCheck')) {
        $SkipCertificateCheck = [bool]$cfg.vbr.skipCertCheck
    }

    if (-not $Username) { throw 'VBR username is not configured.' }
    if (-not $Password) { throw 'VBR password is not stored. Save it in Settings > Connections first.' }

    $uri  = ('{0}/api/oauth2/token' -f $BaseUrl.TrimEnd('/'))
    $body = @{ grant_type = 'password'; username = $Username; password = $Password }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $splat = @{
            Uri         = $uri
            Method      = 'Post'
            Headers     = @{ 'x-api-version' = $ApiVersion }
            Body        = $body
            ContentType = 'application/x-www-form-urlencoded'
            ErrorAction = 'Stop'
        }
        if ($SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
        $r = Invoke-RestMethod @splat
        $sw.Stop()

        $script:VbrSession = @{
            BaseUrl              = $BaseUrl.TrimEnd('/')
            ApiVersion           = $ApiVersion
            Username             = $Username
            AccessToken          = $r.access_token
            RefreshToken         = $r.refresh_token
            # Renew at 80% of lifetime. The token lives 900s and an inventory
            # refresh plus a long poll can straddle that boundary, so waiting
            # for a 401 would mean a mid-run failure on a real request.
            ExpiresUtc           = [DateTime]::UtcNow.AddSeconds([int]$r.expires_in)
            RenewAtUtc           = [DateTime]::UtcNow.AddSeconds([int]([int]$r.expires_in * 0.8))
            SkipCertificateCheck = [bool]$SkipCertificateCheck
        }
        Write-SbaApiTrace -Api VBR -Method POST -Path '/api/oauth2/token' -StatusCode 200 `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
            -Context @{ expiresIn = [int]$r.expires_in }
        return (Get-SbaVbrSessionState)
    } catch {
        $sw.Stop()
        Write-SbaApiTrace -Api VBR -Method POST -Path '/api/oauth2/token' `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
            -ErrorMessage $_.Exception.Message
        $script:VbrSession = $null
        # 400 NotImplemented is VBR saying it does not know this x-api-version,
        # and the only one it can be is older than 13: measured on VBR12-01
        # (12.3.2), 1.3-rev0 and 1.3-rev1 get 400 NotImplemented while 1.2-rev1
        # gets 401 for a wrong password. A bare "400 (Bad Request)" sent a
        # customer looking at their credentials instead.
        $status = 0; $code = ''
        try { $status = [int]$_.Exception.Response.StatusCode } catch {}
        try { $code = [string]($_.ErrorDetails.Message | ConvertFrom-Json -ErrorAction Stop).errorCode } catch {}
        if ($status -eq 400 -and $code -eq 'NotImplemented') {
            throw (Get-SbaVbrUnsupportedMessage -Version '')
        }
        throw
    }
}

function Disconnect-SbaVbrRest {
    [CmdletBinding()]
    param()
    $script:VbrSession = $null
}

function Update-SbaVbrToken {
    # Renews via refresh_token when past RenewAtUtc, falling back to a fresh
    # password grant (the refresh chain can be invalidated server-side).
    param([string]$CorrelationId)
    if (-not $script:VbrSession) { [void](Connect-SbaVbrRest -CorrelationId $CorrelationId); return }
    if ([DateTime]::UtcNow -lt $script:VbrSession.RenewAtUtc) { return }

    $uri  = ('{0}/api/oauth2/token' -f $script:VbrSession.BaseUrl)
    $body = @{ grant_type = 'refresh_token'; refresh_token = $script:VbrSession.RefreshToken }
    $sw   = [Diagnostics.Stopwatch]::StartNew()
    try {
        $splat = @{
            Uri = $uri; Method = 'Post'
            Headers = @{ 'x-api-version' = $script:VbrSession.ApiVersion }
            Body = $body; ContentType = 'application/x-www-form-urlencoded'; ErrorAction = 'Stop'
        }
        if ($script:VbrSession.SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
        $r = Invoke-RestMethod @splat
        $sw.Stop()
        $script:VbrSession.AccessToken  = $r.access_token
        $script:VbrSession.RefreshToken = $r.refresh_token
        $script:VbrSession.ExpiresUtc   = [DateTime]::UtcNow.AddSeconds([int]$r.expires_in)
        $script:VbrSession.RenewAtUtc   = [DateTime]::UtcNow.AddSeconds([int]([int]$r.expires_in * 0.8))
        Write-SbaApiTrace -Api VBR -Method POST -Path '/api/oauth2/token (refresh)' -StatusCode 200 `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId
    } catch {
        $sw.Stop()
        Write-SbaLogWarn -Component 'VbrRest' -CorrelationId $CorrelationId `
            -Message 'Token refresh failed, re-authenticating with password grant' `
            -Context @{ error = $_.Exception.Message }
        [void](Connect-SbaVbrRest -CorrelationId $CorrelationId)
    }
}

function Invoke-SbaVbrApi {
    <#
    .SYNOPSIS
        One VBR REST call, with automatic token renewal and api-stream tracing.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [ValidateSet('GET','POST','PUT','DELETE')][string]$Method = 'GET',
        [hashtable]$Query,
        $Body,
        [string]$CorrelationId,
        [int]$TimeoutSec = 120
    )
    Assert-SbaRestHost
    if (-not $script:VbrSession) { [void](Connect-SbaVbrRest -CorrelationId $CorrelationId) }
    Update-SbaVbrToken -CorrelationId $CorrelationId

    $url = ('{0}{1}' -f $script:VbrSession.BaseUrl, $Path)
    if ($Query -and $Query.Count) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($kv in $Query.GetEnumerator()) {
            if ($null -eq $kv.Value) { continue }
            # Array values repeat the parameter: typeFilter and resultFilter
            # are declared as arrays in the spec and only work that way.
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
        Uri         = $url
        Method      = $Method
        Headers     = @{
            'x-api-version' = $script:VbrSession.ApiVersion
            'Authorization' = ('Bearer {0}' -f $script:VbrSession.AccessToken)
        }
        TimeoutSec  = $TimeoutSec
        ErrorAction = 'Stop'
    }
    if ($script:VbrSession.SkipCertificateCheck) { $splat['SkipCertificateCheck'] = $true }
    if ($null -ne $Body) {
        $splat['Body']        = ($Body | ConvertTo-Json -Depth 12)
        $splat['ContentType'] = 'application/json'
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $r = Invoke-RestMethod @splat
        $sw.Stop()
        Write-SbaApiTrace -Api VBR -Method $Method -Path $Path -StatusCode 200 `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId
        return $r
    } catch {
        $sw.Stop()
        $status = 0
        $detail = $_.Exception.Message
        try {
            if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            # VBR returns a useful body on 4xx ({errorCode, message, data.invalidParams});
            # the bare exception message alone is rarely enough to diagnose.
            if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
                $detail = '{0} | body: {1}' -f $detail, $_.ErrorDetails.Message
            }
        } catch {}
        Write-SbaApiTrace -Api VBR -Method $Method -Path $Path -StatusCode $status `
            -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId -ErrorMessage $detail

        # A licence gate is not a failed request, and calling it one sends the
        # operator after the port, the certificate and the credentials in turn
        # -- all of which are fine. Name it here, once, in the sentence the
        # caller will surface.
        if (Test-SbaVbrLicenseMessage -Detail $detail) {
            Set-SbaVbrRestriction -Path $Path -Detail $detail -CorrelationId $CorrelationId
            $licMsg = ('VBR REST {0} {1} is not available under the license installed on this backup server ' +
                       '(VBR answered 400 "License restrictions apply."). The REST API needs Enterprise Plus or VUL.') `
                      -f $Method, $Path
            throw $licMsg
        }
        throw ('VBR {0} {1} failed ({2}): {3}' -f $Method, $Path, $status, $detail)
    }
}

function Get-SbaVbrPaged {
    <#
    .SYNOPSIS
        Walks a {data, pagination} collection endpoint and returns every item.
    .DESCRIPTION
        Never trusts pagination.total to equal the number of items actually
        serialized. Verified on this build: GET /api/v1/jobs reports total 26
        but only ever yields 25 objects, silently dropping a Proxmox job it
        cannot model. A loop written as "while collected -lt total" against
        that endpoint spins forever, so termination is driven by an empty or
        short page instead.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$Query,
        [int]$PageSize = 200,
        [int]$MaxPages = 200,
        [string]$CorrelationId
    )
    $all   = New-Object System.Collections.Generic.List[object]
    $skip  = 0
    $page  = 0
    $total = $null

    while ($page -lt $MaxPages) {
        $q = @{}
        if ($Query) { foreach ($kv in $Query.GetEnumerator()) { $q[$kv.Key] = $kv.Value } }
        $q['skip']  = $skip
        $q['limit'] = $PageSize

        $r = Invoke-SbaVbrApi -Path $Path -Query $q -CorrelationId $CorrelationId
        $batch = @()
        if ($r -and $r.PSObject.Properties['data'] -and $r.data) { $batch = @($r.data) }
        if ($r -and $r.PSObject.Properties['pagination'] -and $null -eq $total) {
            $total = [int]$r.pagination.total
        }

        foreach ($item in $batch) { [void]$all.Add($item) }
        $page++

        if ($batch.Count -lt $PageSize) { break }   # short page = last page
        $skip += $batch.Count
    }

    if ($null -ne $total -and $all.Count -ne $total) {
        Write-SbaLogWarn -Component 'VbrRest' -CorrelationId $CorrelationId `
            -Message 'Collection returned fewer items than pagination.total; the API dropped objects it cannot model' `
            -Context @{ path = $Path; reported = $total; retrieved = $all.Count }
    }
    return $all.ToArray()
}

# region Domain queries --------------------------------------------------------

function Test-SbaVbrRest {
    <#
    .SYNOPSIS
        Health probe. Returns a status object; never throws.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $out = [ordered]@{ Reachable = $false; Name = $null; BuildVersion = $null; DatabaseVendor = $null; Error = $null }
    try {
        $si = Invoke-SbaVbrApi -Path '/api/v1/serverInfo' -CorrelationId $CorrelationId
        $out.Reachable      = $true
        $out.Name           = $si.name
        $out.BuildVersion   = $si.buildVersion
        $out.DatabaseVendor = $si.databaseVendor
    } catch { $out.Error = $_.Exception.Message }
    return [pscustomobject]$out
}

# One HttpClient for the process, rebuilt only if the certificate setting
# changes. Kept apart from Invoke-RestMethod, which cannot overlap requests.
$script:VbrHttp = $null

function Get-SbaVbrHttpClient {
    $skip = [bool]$script:VbrSession.SkipCertificateCheck
    if ($script:VbrHttp -and $script:VbrHttp.SkipCert -eq $skip) { return $script:VbrHttp.Client }
    $h = [System.Net.Http.HttpClientHandler]::new()
    # The framework's own delegate, not a scriptblock: the callback runs on a
    # thread-pool thread, where a PowerShell scriptblock has no runspace to
    # run in and takes the process down.
    if ($skip) { $h.ServerCertificateCustomValidationCallback = [System.Net.Http.HttpClientHandler]::DangerousAcceptAnyServerCertificateValidator }
    $h.MaxConnectionsPerServer = 16
    $c = [System.Net.Http.HttpClient]::new($h)
    $c.Timeout = [TimeSpan]::FromSeconds(120)
    $script:VbrHttp = @{ Client = $c; SkipCert = $skip }
    return $c
}

function ConvertTo-SbaVbrQueryString {
    param([hashtable]$Query)
    if (-not $Query -or -not $Query.Count) { return '' }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($kv in $Query.GetEnumerator()) {
        if ($null -eq $kv.Value) { continue }
        foreach ($v in @($kv.Value)) {
            [void]$parts.Add(('{0}={1}' -f $kv.Key, [Uri]::EscapeDataString([string]$v)))
        }
    }
    if (-not $parts.Count) { return '' }
    return '?' + ($parts -join '&')
}

function Invoke-SbaVbrApiMany {
    <#
    .SYNOPSIS
        Many independent VBR REST GETs, a few at a time. Results in input order.
    .DESCRIPTION
        The inventory refresh reads the newest restore point of every protected
        machine, and its disks, one request each. Sequentially that was the
        whole cost of a refresh: about a thousand round trips on a 500-machine
        estate, each waiting for the last. VBR answers these in parallel
        without complaint, so up to Throttle are kept in flight.

        Each request is traced exactly like Invoke-SbaVbrApi traces one, with
        its own duration. A request that fails here -- any status but 2xx, a
        timeout, a token that expired mid-batch -- is retried once through
        Invoke-SbaVbrApi, which renews the token and turns a licence gate or a
        VBR error body into the sentence it always produced. If that fails
        too, the result is $null, which is what every caller already did with
        a failed single call.
    .PARAMETER Requests
        Each item: @{ Path = '/api/v1/...'; Query = @{...} }.
    .PARAMETER OnDone
        Called as & $OnDone <done> <total> after each completion.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Requests,
        [ValidateRange(1, 32)][int]$Throttle = 8,
        [string]$CorrelationId,
        [scriptblock]$OnDone
    )
    $n = $Requests.Count
    $results = [object[]]::new($n)
    if ($n -eq 0) { return , $results }

    Assert-SbaRestHost
    if (-not $script:VbrSession) { [void](Connect-SbaVbrRest -CorrelationId $CorrelationId) }
    $client = Get-SbaVbrHttpClient

    $tasks = New-Object System.Collections.Generic.List[object]
    $idxs  = New-Object System.Collections.Generic.List[int]
    $sws   = New-Object System.Collections.Generic.List[object]
    $retry = New-Object System.Collections.Generic.List[int]
    $next = 0; $done = 0

    while ($done -lt $n) {
        while ($next -lt $n -and $tasks.Count -lt $Throttle) {
            # Cheap unless the token is due, and then it must happen before
            # the next request goes out rather than after it fails.
            Update-SbaVbrToken -CorrelationId $CorrelationId
            $rq  = $Requests[$next]
            # Query is optional: a request that is only a path (a backup looked
            # up by id) has none, and under strict mode reading it as a property
            # threw -- the whole REST inventory then fell back to the slow
            # PowerShell module on every refresh that needed such a lookup.
            $rqQuery = $null
            if ($rq -is [System.Collections.IDictionary]) { if ($rq.Contains('Query')) { $rqQuery = $rq['Query'] } }
            elseif ($rq.PSObject.Properties['Query']) { $rqQuery = $rq.Query }
            $url = $script:VbrSession.BaseUrl + [string]$rq.Path + (ConvertTo-SbaVbrQueryString -Query $rqQuery)
            $msg = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $url)
            [void]$msg.Headers.TryAddWithoutValidation('x-api-version', [string]$script:VbrSession.ApiVersion)
            [void]$msg.Headers.TryAddWithoutValidation('Authorization', ('Bearer {0}' -f $script:VbrSession.AccessToken))
            [void]$msg.Headers.TryAddWithoutValidation('Accept', 'application/json')
            [void]$tasks.Add($client.SendAsync($msg))
            [void]$idxs.Add($next)
            [void]$sws.Add([Diagnostics.Stopwatch]::StartNew())
            $next++
        }

        $k   = [System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$tasks.ToArray())
        $t   = $tasks[$k]; $i = $idxs[$k]; $sw = $sws[$k]
        $tasks.RemoveAt($k); $idxs.RemoveAt($k); $sws.RemoveAt($k)
        $path = [string]$Requests[$i].Path
        try {
            $resp = $t.GetAwaiter().GetResult()
            try {
                $code = [int]$resp.StatusCode
                if ($resp.IsSuccessStatusCode) {
                    $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                    $sw.Stop()
                    $results[$i] = $(if ($body) { $body | ConvertFrom-Json -Depth 32 } else { $null })
                    Write-SbaApiTrace -Api VBR -Method GET -Path $path -StatusCode $code `
                        -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId
                } else {
                    $sw.Stop()
                    Write-SbaApiTrace -Api VBR -Method GET -Path $path -StatusCode $code `
                        -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
                        -ErrorMessage 'concurrent request failed; retrying on its own'
                    [void]$retry.Add($i)
                }
            } finally { $resp.Dispose() }
        } catch {
            $sw.Stop()
            $ex = $_.Exception; while ($ex.InnerException) { $ex = $ex.InnerException }
            Write-SbaApiTrace -Api VBR -Method GET -Path $path -StatusCode 0 `
                -DurationMs $sw.ElapsedMilliseconds -CorrelationId $CorrelationId `
                -ErrorMessage ('concurrent request failed; retrying on its own: ' + $ex.Message)
            [void]$retry.Add($i)
        }
        $done++
        if ($OnDone) { & $OnDone $done $n }
    }

    foreach ($i in $retry) {
        try {
            $results[$i] = Invoke-SbaVbrApi -Path ([string]$Requests[$i].Path) -Query $Requests[$i].Query `
                                -CorrelationId $CorrelationId
        } catch { $results[$i] = $null }
    }
    return , $results
}

function Get-SbaVbrBackupObjects {
    <#
    .SYNOPSIS
        VMware backup objects -- the raw protected-VM list.
    .DESCRIPTION
        Identity is objectId (the vSphere MoRef), never name: in this
        environment 10 names map to two MoRefs each, so a name-keyed join
        merges distinct machines. The `id` field is the per-backup GUID.
    #>
    [CmdletBinding()]
    param(
        [string]$PlatformName = 'VMware',
        [string]$CorrelationId
    )
    return (Get-SbaVbrPaged -Path '/api/v1/backupObjects' -PageSize 500 `
                -Query @{ platformNameFilter = $PlatformName } -CorrelationId $CorrelationId)
}

function Get-SbaVbrJobIdFromDiskUid {
    <#
    .SYNOPSIS
        Extracts the backup job id from a disk uid composite key.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Uid)
    if (-not $Uid) { return $null }
    $parts = $Uid -split ':'
    if ($parts.Count -ge 1 -and $parts[0] -match '^[0-9a-fA-F-]{36}$') { return $parts[0] }
    return $null
}

function Get-SbaVbrBackups {
    <#
    .SYNOPSIS
        Every backup VBR holds. Each carries repositoryName, so one walk maps
        a machine's backup to the repository it is on.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    return (Get-SbaVbrPaged -Path '/api/v1/backups' -PageSize 200 -CorrelationId $CorrelationId)
}

function Get-SbaVbrJobStates {
    <#
    .SYNOPSIS
        The authoritative job census.
    .DESCRIPTION
        Preferred over /api/v1/jobs, which drops jobs it cannot model -- 26
        reported, 25 returned on this build, the missing one a Proxmox job
        whose /jobs/{id} answers HTTP 400 "Specify job of supported platform
        type". /jobs/states returns all 26.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    return (Get-SbaVbrPaged -Path '/api/v1/jobs/states' -PageSize 200 -CorrelationId $CorrelationId)
}

function Get-SbaVbrManagedServers {
    [CmdletBinding()]
    param([string]$CorrelationId)
    return (Get-SbaVbrPaged -Path '/api/v1/backupInfrastructure/managedServers' -CorrelationId $CorrelationId)
}

function Get-SbaVbrVCenterHint {
    <#
    .SYNOPSIS
        Discovers the registered vCenter (host + username) from VBR.
    .DESCRIPTION
        Lets the setup wizard pre-fill the vCenter connection so the operator
        only supplies a password. viHostType 'VC' distinguishes a vCenter from
        a standalone ESXi host; the credential name is resolved through
        /credentials, which never returns secret material.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $out = New-Object System.Collections.Generic.List[object]
    try {
        $servers = Get-SbaVbrManagedServers -CorrelationId $CorrelationId
        $creds   = @{}
        try {
            foreach ($c in (Get-SbaVbrPaged -Path '/api/v1/credentials' -CorrelationId $CorrelationId)) {
                $creds[[string]$c.id] = $c
            }
        } catch {}
        foreach ($s in $servers) {
            if ($s.type -ne 'ViHost') { continue }
            # A ViHost record omits keys the Windows/Linux host records carry,
            # so every field must be probed rather than assumed present.
            $isVc = $false
            if ($s.PSObject.Properties['viHostType']) { $isVc = ($s.viHostType -eq 'VC') }
            $credId = if ($s.PSObject.Properties['credentialsId']) { [string]$s.credentialsId } else { $null }
            $user   = if ($credId -and $creds.ContainsKey($credId)) { $creds[$credId].username } else { $null }
            [void]$out.Add([pscustomobject]@{
                Name       = $s.name
                Id         = $s.id
                IsVCenter  = $isVc
                Status     = if ($s.PSObject.Properties['status']) { $s.status } else { $null }
                Port       = if ($s.PSObject.Properties['port'])   { $s.port }   else { $null }
                Username   = $user
                CredentialId = $credId
            })
        }
    } catch {
        Write-SbaLogWarn -Component 'VbrRest' -CorrelationId $CorrelationId `
            -Message 'Could not read managed servers for vCenter discovery' -Context @{ error = $_.Exception.Message }
    }
    return $out.ToArray()
}

function Get-SbaVbrEmailSettings {
    <#
    .SYNOPSIS
        VBR's own SMTP configuration, for the "Import from VBR" button.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    try {
        $e = Invoke-SbaVbrApi -Path '/api/v1/generalOptions/emailSettings' -CorrelationId $CorrelationId
        return [pscustomobject]@{
            Host         = $e.smtpServerName
            Port         = $e.advancedSmtpOptions.port
            UseSsl       = [bool]$e.advancedSmtpOptions.SSLEnabled
            AuthRequired = [bool]$e.advancedSmtpOptions.authRequired
            From         = $e.emailSettings.from
            To           = $e.emailSettings.to
            Enabled      = [bool]$e.notificationsEnabled
        }
    } catch {
        Write-SbaLogWarn -Component 'VbrRest' -CorrelationId $CorrelationId `
            -Message 'Could not read VBR email settings' -Context @{ error = $_.Exception.Message }
        return $null
    }
}

# endregion
