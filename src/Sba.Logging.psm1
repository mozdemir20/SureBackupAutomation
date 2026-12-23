#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Logging -----------------------------------------------------------
#
# Structured, rotating log writer for SureBackupAutomation.
#
# Layout
#   <InstallDir>\data\logs\sba.log                        <- active app log
#   <InstallDir>\data\logs\sba-YYYYMMDD-HHMMSS.log        <- archives
#   <InstallDir>\data\logs\api-trace.log                  <- REST call trace
#   <InstallDir>\data\logs\veeam-trace.log                <- Veeam PowerShell trace
#
# Three streams, not one. Stallwatch (the sibling project this is ported from)
# logs only an app stream, and its REST module contains zero log calls -- which
# makes "the customer says it cannot see any VMs" undiagnosable without a live
# session. This tool talks to three remote surfaces (VBR REST, vCenter REST,
# Veeam PowerShell), so every call to each is traced on its own stream: high
# volume, independently rotated, never mixed into the app narrative.
#
# Format (single line, regex-friendly, identical on every stream):
#   2026-09-08T14:23:45.123Z [INFO ] [Orchestrator] [c1f2a4b8] message | {"context":"json"}
#
# Component width is 12. Stallwatch used 8, which truncated 'Collector' to
# 'Collecto'; our longest component name, 'Orchestrator', is exactly 12.
#
# Thread safety
#   One system-wide named mutex per stream ('Global\Sba.Log.<stream>')
#   coordinates the server process and the child Invoke-SbaRun.ps1 process so
#   concurrent appends and rotations stay atomic.
#
# Failure policy
#   If a log cannot be written (disk full, locked) the error is swallowed to
#   avoid a recursive log-loop. Secrets are redacted before persisting.

$script:LogConfig = @{
    MaxFileSizeBytes = 25MB
    MaxArchiveCount  = 10
    MinLevel         = 'INFO'   # DEBUG | INFO | WARN | ERROR
}

$script:LevelOrder = @{ DEBUG = 0; INFO = 1; WARN = 2; ERROR = 3 }

# Stream registry: logical name -> active file base name (no extension).
$script:LogStreams = @{
    app   = 'sba'
    api   = 'api-trace'
    veeam = 'veeam-trace'
}

# Lazy per-stream mutexes, kept for module lifetime.
$script:LogMutexes = @{}

# Redaction applied to message AND serialized context before write.
#
# Stallwatch's list covered only JSON-ish "password":"x" and Password=x; forms.
# Everything after the first five entries is new, and each closes a leak this
# tool would otherwise produce: bearer tokens from the VBR OAuth flow (JWTs are
# long enough to survive truncation and stay valid for 15 minutes), vCenter
# session ids, PowerShell -Password arguments, query-string credentials, and
# the grant_type=password form body used to obtain a VBR token.
$script:RedactionPatterns = @(
    '(?i)("password"\s*:\s*")[^"]+(")'
    '(?i)("secret"\s*:\s*")[^"]+(")'
    '(?i)("token"\s*:\s*")[^"]+(")'
    '(?i)("apikey"\s*:\s*")[^"]+(")'
    # Connection-string form. Ported from stallwatch as [^;]+(;|$), which
    # runs to end-of-line whenever there is no semicolon -- so a JSON context
    # line containing '?password=x"}' lost everything after the secret,
    # including the status and duration fields. Terminate on the same set as
    # the patterns below.
    '(?i)(Password=)[^;"},\s]+()'
    # OAuth / bearer material
    '(?i)(Authorization\s*:\s*Bearer\s+)[^\s"},]+()'
    '(?i)("access_token"\s*:\s*")[^"]+(")'
    '(?i)("refresh_token"\s*:\s*")[^"]+(")'
    # A bare JWT anywhere in the text (three base64url segments).
    '(eyJ[A-Za-z0-9_-]{8,})\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}()'
    # vCenter session id header
    '(?i)(vmware-api-session-id\s*:\s*)[^\s"},]+()'
    # PowerShell-style parameters
    '(?i)(-Password\s+)[^\s"},]+()'
    '(?i)(-SecureString\s+)[^\s"},]+()'
    # Query-string and form credentials
    '(?i)([?&](?:password|pwd|token|access_token|api_key)=)[^&\s"},]+()'
)

function Get-SbaLogDir {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    # Self-contained on purpose: Logging is imported standalone in some paths
    # (the bundle builder, smoke tests), so it must not depend on Sba.psm1.
    # This file lives at <InstallDir>\src\Sba.Logging.psm1.
    if ($env:SBA_DATA_DIR -and (Test-Path $env:SBA_DATA_DIR -IsValid)) {
        $base = $env:SBA_DATA_DIR
    } else {
        $installRoot = Split-Path $PSScriptRoot -Parent
        $base = Join-Path $installRoot 'data'
    }
    $dir = Join-Path $base 'logs'
    if (-not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        catch { Write-Verbose ("Could not create log dir {0}: {1}" -f $dir, $_.Exception.Message) }
    }
    return $dir
}

function Get-SbaLogPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateSet('app','api','veeam')][string]$Stream = 'app')
    return (Join-Path (Get-SbaLogDir) ('{0}.log' -f $script:LogStreams[$Stream]))
}

function Set-SbaLogConfig {
    [CmdletBinding()]
    param(
        [int]$MaxFileSizeBytes,
        [int]$MaxArchiveCount,
        [ValidateSet('DEBUG','INFO','WARN','ERROR')][string]$MinLevel
    )
    if ($PSBoundParameters.ContainsKey('MaxFileSizeBytes') -and $MaxFileSizeBytes -gt 0) {
        $script:LogConfig.MaxFileSizeBytes = $MaxFileSizeBytes
    }
    if ($PSBoundParameters.ContainsKey('MaxArchiveCount') -and $MaxArchiveCount -ge 0) {
        $script:LogConfig.MaxArchiveCount = $MaxArchiveCount
    }
    if ($PSBoundParameters.ContainsKey('MinLevel')) {
        $script:LogConfig.MinLevel = $MinLevel
    }
}

function New-SbaCorrelationId {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return ([guid]::NewGuid().ToString('N').Substring(0, 8))
}

function Get-SbaLogMutex {
    param([Parameter(Mandatory)][string]$Stream)
    if (-not $script:LogMutexes.ContainsKey($Stream)) {
        $m = $null
        try {
            $createdNew = $false
            $m = New-Object System.Threading.Mutex($false, ('Global\Sba.Log.{0}' -f $Stream), [ref]$createdNew)
        } catch {
            # Fall back to a process-local mutex if the Global namespace is
            # restricted (non-admin session, locked-down customer box).
            $m = New-Object System.Threading.Mutex($false, $null)
        }
        $script:LogMutexes[$Stream] = $m
    }
    return $script:LogMutexes[$Stream]
}

function Invoke-SbaLogRotation {
    # Caller already holds the stream's mutex.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ActivePath,
        [Parameter(Mandatory)][string]$LogDir,
        [Parameter(Mandatory)][string]$BaseName
    )

    if (-not (Test-Path $ActivePath)) { return }

    $stamp   = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $archive = Join-Path $LogDir ('{0}-{1}.log' -f $BaseName, $stamp)

    # Same-second collision (deterministic in tests): append a counter rather
    # than lose data.
    $counter = 1
    while (Test-Path $archive) {
        $archive = Join-Path $LogDir ('{0}-{1}-{2}.log' -f $BaseName, $stamp, $counter)
        $counter++
    }

    try { Move-Item -LiteralPath $ActivePath -Destination $archive -Force -ErrorAction Stop }
    catch { Write-Verbose ("Log rotation rename failed: {0}" -f $_.Exception.Message); return }

    # Keep newest N archives for THIS stream only. The filter is anchored on
    # the stream's base name so rotating api-trace never deletes app archives.
    try {
        $archives = Get-ChildItem -LiteralPath $LogDir -Filter ('{0}-*.log' -f $BaseName) -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTimeUtc -Descending
        if ($archives.Count -gt $script:LogConfig.MaxArchiveCount) {
            $archives | Select-Object -Skip $script:LogConfig.MaxArchiveCount | ForEach-Object {
                try { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue } catch {}
            }
        }
    } catch {
        Write-Verbose ("Log retention sweep failed: {0}" -f $_.Exception.Message)
    }
}

function ConvertTo-SbaSafeMessage {
    param([string]$Message)
    if (-not $Message) { return '' }
    $out = $Message
    foreach ($p in $script:RedactionPatterns) {
        $out = [regex]::Replace($out, $p, '${1}***${2}')
    }
    # Strip CR/LF so the one-line-per-event invariant always holds.
    $out = $out -replace "`r", '' -replace "`n", '\n'
    return $out
}

function Format-SbaLogContext {
    param($Context)
    if (-not $Context) { return $null }
    try {
        $json = $Context | ConvertTo-Json -Depth 6 -Compress
        return (ConvertTo-SbaSafeMessage -Message $json)
    } catch {
        return ('{"_serializationError":"' + ($_.Exception.Message -replace '"', "'") + '"}')
    }
}

function Write-SbaLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('DEBUG','INFO','WARN','ERROR')][string]$Level,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Component = 'General',
        [string]$CorrelationId,
        [hashtable]$Context,
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [ValidateSet('app','api','veeam')][string]$Stream = 'app'
    )

    # Level filter. The trace streams deliberately ignore it: an api/veeam
    # entry is written because the caller decided that call is worth tracing,
    # and dropping it at MinLevel=INFO would silently empty the very streams
    # added for customer diagnostics.
    if ($Stream -eq 'app') {
        if ($script:LevelOrder[$Level] -lt $script:LevelOrder[$script:LogConfig.MinLevel]) { return }
    }

    $safeMessage = ConvertTo-SbaSafeMessage -Message $Message

    $ctx = $null
    if ($ErrorRecord) {
        $merged = @{}
        if ($Context) { foreach ($k in $Context.Keys) { $merged[$k] = $Context[$k] } }
        try {
            $merged['exception'] = $ErrorRecord.Exception.Message
            $merged['type']      = $ErrorRecord.Exception.GetType().FullName
            $merged['stack']     = ($ErrorRecord.ScriptStackTrace -as [string])
            # Walk the InnerException chain. TypeInitializationException and
            # friends carry the real cause inside; without this the bundle
            # stops at the useless "type initializer threw" wrapper. That is
            # exactly how the vendored SQLite provider fails when it loads
            # under WOW64, so this loop earns its keep. Cap at 5 levels.
            $inner = $null
            try { $inner = $ErrorRecord.Exception.InnerException } catch {}
            if ($inner) {
                $chain = New-Object System.Collections.Generic.List[object]
                $depth = 0
                while ($inner -and $depth -lt 5) {
                    $entry = @{ type = $inner.GetType().FullName; message = $inner.Message }
                    try { if ($inner.StackTrace) { $entry.stack = $inner.StackTrace } } catch {}
                    [void]$chain.Add([pscustomobject]$entry)
                    try { $inner = $inner.InnerException } catch { $inner = $null }
                    $depth++
                }
                if ($chain.Count -gt 0) { $merged['inner'] = $chain.ToArray() }
            }
        } catch {}
        $ctx = $merged
    } else {
        $ctx = $Context
    }
    $ctxJson = Format-SbaLogContext -Context $ctx

    if (-not $CorrelationId) { $CorrelationId = ('-' * 8) }
    if ($CorrelationId.Length -gt 12) { $CorrelationId = $CorrelationId.Substring(0, 12) }

    $ts   = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $lvl  = $Level.PadRight(5)
    $comp = if ($Component.Length -le 12) { $Component.PadRight(12) } else { $Component.Substring(0, 12) }
    $cid  = $CorrelationId.PadRight(8)

    $line = if ($ctxJson) {
        ('{0} [{1}] [{2}] [{3}] {4} | {5}' -f $ts, $lvl, $comp, $cid, $safeMessage, $ctxJson)
    } else {
        ('{0} [{1}] [{2}] [{3}] {4}'       -f $ts, $lvl, $comp, $cid, $safeMessage)
    }

    $logDir   = Get-SbaLogDir
    $baseName = $script:LogStreams[$Stream]
    $logPath  = Join-Path $logDir ('{0}.log' -f $baseName)

    $mutex = Get-SbaLogMutex -Stream $Stream
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(5000) } catch { $owned = $false }
        # Even on timeout we still attempt the append: losing the mutex is
        # preferable to blocking a run, and each line is one short write.

        if (Test-Path $logPath) {
            $size = 0
            try { $size = (Get-Item -LiteralPath $logPath -ErrorAction Stop).Length } catch {}
            if (($size + $line.Length + 2) -gt $script:LogConfig.MaxFileSizeBytes) {
                Invoke-SbaLogRotation -ActivePath $logPath -LogDir $logDir -BaseName $baseName
            }
        }

        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($line + "`r`n")
            $fs = [System.IO.File]::Open($logPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
        } catch {
            # Silent by policy -- see header.
            Write-Verbose ("Sba log append failed: {0}" -f $_.Exception.Message)
        }
    } finally {
        if ($owned) { try { $mutex.ReleaseMutex() } catch {} }
    }
}

function Write-SbaLogInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Component = 'General',
        [string]$CorrelationId,
        [hashtable]$Context
    )
    Write-SbaLog -Level INFO -Message $Message -Component $Component -CorrelationId $CorrelationId -Context $Context
}

function Write-SbaLogWarn {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Component = 'General',
        [string]$CorrelationId,
        [hashtable]$Context,
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )
    Write-SbaLog -Level WARN -Message $Message -Component $Component -CorrelationId $CorrelationId -Context $Context -ErrorRecord $ErrorRecord
}

function Write-SbaLogError {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Component = 'General',
        [string]$CorrelationId,
        [hashtable]$Context,
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )
    Write-SbaLog -Level ERROR -Message $Message -Component $Component -CorrelationId $CorrelationId -Context $Context -ErrorRecord $ErrorRecord
}

function Write-SbaLogDebug {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [string]$Component = 'General',
        [string]$CorrelationId,
        [hashtable]$Context
    )
    Write-SbaLog -Level DEBUG -Message $Message -Component $Component -CorrelationId $CorrelationId -Context $Context
}

function Write-SbaApiTrace {
    <#
    .SYNOPSIS
        Traces one outbound REST call to the api stream.
    .DESCRIPTION
        Records method, target, status and duration -- never request or
        response bodies, which is what keeps credentials and customer VM data
        out of a bundle that gets e-mailed to support. Failures are logged at
        ERROR so the bundle's error extract picks them up.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('VBR','VC')][string]$Api,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [int]$StatusCode,
        [int]$DurationMs,
        [string]$CorrelationId,
        [hashtable]$Context,
        [string]$ErrorMessage
    )
    $ctx = @{ api = $Api; method = $Method.ToUpperInvariant(); path = $Path }
    if ($PSBoundParameters.ContainsKey('StatusCode')) { $ctx['status']     = $StatusCode }
    if ($PSBoundParameters.ContainsKey('DurationMs')) { $ctx['durationMs'] = $DurationMs }
    if ($Context) { foreach ($k in $Context.Keys) { $ctx[$k] = $Context[$k] } }

    $level = 'INFO'
    $msg   = '{0} {1} {2}' -f $Api, $Method.ToUpperInvariant(), $Path
    if ($ErrorMessage) {
        $level = 'ERROR'
        $ctx['error'] = $ErrorMessage
        $msg = '{0} FAILED' -f $msg
    } elseif ($StatusCode -ge 400) {
        $level = 'WARN'
    }

    Write-SbaLog -Level $level -Message $msg -Component ('{0}Rest' -f $Api) `
                 -CorrelationId $CorrelationId -Context $ctx -Stream api
}

function Write-SbaVeeamTrace {
    <#
    .SYNOPSIS
        Traces one Veeam PowerShell cmdlet invocation to the veeam stream.
    .DESCRIPTION
        The *-VBRSureBackup* calls are the operations that actually fail in
        customer environments (dead labs, deleted backup jobs, cmdlet
        behaviour changes between builds), and none of them are visible over
        REST -- so a trace of what was invoked with which arguments is the only
        forensic record. Parameter values pass through the same redaction as
        every other log line, and objects are rendered as their type name so
        passing -VirtualLab does not dump the whole object graph.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Cmdlet,
        [hashtable]$Parameters,
        [string]$Result,
        [int]$DurationMs,
        [string]$CorrelationId,
        [string]$ErrorMessage
    )
    $ctx = @{ cmdlet = $Cmdlet }
    if ($Parameters) {
        $flat = @{}
        foreach ($k in $Parameters.Keys) {
            $v = $Parameters[$k]
            if ($null -eq $v) { $flat[$k] = 'null'; continue }
            if ($v -is [string] -or $v -is [int] -or $v -is [bool] -or $v -is [guid]) { $flat[$k] = "$v"; continue }
            if ($v -is [System.Array]) { $flat[$k] = ('{0}[{1}]' -f $v.GetType().Name, $v.Count); continue }
            $flat[$k] = ('<{0}>' -f $v.GetType().Name)
        }
        $ctx['parameters'] = $flat
    }
    if ($PSBoundParameters.ContainsKey('DurationMs')) { $ctx['durationMs'] = $DurationMs }
    if ($Result) { $ctx['result'] = $Result }

    $level = 'INFO'
    $msg   = $Cmdlet
    if ($ErrorMessage) {
        $level = 'ERROR'
        $ctx['error'] = $ErrorMessage
        $msg = '{0} FAILED' -f $Cmdlet
    }

    Write-SbaLog -Level $level -Message $msg -Component 'Veeam' `
                 -CorrelationId $CorrelationId -Context $ctx -Stream veeam
}

# region Tail parser -----------------------------------------------------------
#
# Parses a log file's tail into structured objects, for GET
# the diagnostic bundle. FileShare.ReadWrite so a
# concurrent rotation (Move-Item rename) never blocks a read.
#
# Stallwatch wrote this parser and then never wired the route. Here it backs
# the error digest and the JSONL conversion in the diagnostic bundle.

# 2026-09-08T14:23:45.123Z [INFO ] [Orchestrator] [c1f2a4b8] message | {json}
$script:LogLineRegex = [regex]'^(?<ts>\S+)\s+\[(?<lvl>\S+?)\s*\]\s+\[(?<comp>\S+?)\s*\]\s+\[(?<cid>\S+?)\s*\]\s+(?<msg>.*?)(?:\s+\|\s+(?<ctx>\{.*\}))?$'

function ConvertFrom-SbaLogLine {
    param([string]$Line)
    $m = $script:LogLineRegex.Match($Line)
    if (-not $m.Success) {
        return [pscustomobject]@{
            timestamp = $null; level = $null; component = $null
            correlationId = $null; message = $Line; context = $null; raw = $Line
        }
    }
    $ctx = $null
    if ($m.Groups['ctx'].Success -and $m.Groups['ctx'].Value) {
        try { $ctx = $m.Groups['ctx'].Value | ConvertFrom-Json -ErrorAction Stop }
        catch { $ctx = $m.Groups['ctx'].Value }
    }
    [pscustomobject]@{
        timestamp     = $m.Groups['ts'].Value
        level         = $m.Groups['lvl'].Value.Trim()
        component     = $m.Groups['comp'].Value.Trim()
        correlationId = $m.Groups['cid'].Value.Trim()
        message       = $m.Groups['msg'].Value
        context       = $ctx
        raw           = $Line
    }
}

function Get-SbaLogTail {
    [CmdletBinding()]
    param(
        [int]$Lines = 200,
        [ValidateSet('DEBUG','INFO','WARN','ERROR','ALL')][string]$MinLevel = 'ALL',
        [ValidateSet('app','api','veeam')][string]$Stream = 'app',
        [string]$Component,
        [string]$CorrelationId,
        [string]$Search
    )
    $path   = Get-SbaLogPath -Stream $Stream
    $result = [ordered]@{
        lines = @(); totalReturned = 0; totalMatched = 0
        fileBytes = 0; filePath = (Split-Path -Leaf $path); stream = $Stream
    }
    if (-not (Test-Path $path)) { return [pscustomobject]$result }

    $size = 0
    try { $size = (Get-Item -LiteralPath $path -ErrorAction Stop).Length } catch {}
    $result.fileBytes = $size

    $rawLines = New-Object System.Collections.Generic.List[string]
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
            try { while (-not $sr.EndOfStream) { [void]$rawLines.Add($sr.ReadLine()) } }
            finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
    } catch {
        return [pscustomobject]$result
    }

    $parsed = New-Object System.Collections.Generic.List[object]
    foreach ($ln in $rawLines) {
        if (-not $ln) { continue }
        $obj = ConvertFrom-SbaLogLine -Line $ln
        if ($MinLevel -ne 'ALL' -and $obj.level) {
            $lvlOrd = if ($script:LevelOrder.ContainsKey($obj.level)) { $script:LevelOrder[$obj.level] } else { 1 }
            if ($lvlOrd -lt $script:LevelOrder[$MinLevel]) { continue }
        }
        if ($Component     -and $obj.component     -ne $Component)     { continue }
        if ($CorrelationId -and $obj.correlationId -ne $CorrelationId) { continue }
        if ($Search        -and $obj.raw -notmatch [regex]::Escape($Search)) { continue }
        [void]$parsed.Add($obj)
    }

    $result.totalMatched = $parsed.Count

    # Wrap in @() unconditionally. ToArray() on a single-element list unwraps
    # to a scalar on assignment, and under Set-StrictMode reading .Count on
    # that scalar throws "The property 'Count' cannot be found" -- a failure
    # that only appears once a log happens to contain exactly one matching
    # line, which is precisely the case a filtered query hits.
    $arr = @($parsed.ToArray())
    if ($arr.Count -gt $Lines) { $arr = @($arr | Select-Object -Last $Lines) }

    $result.lines         = $arr
    $result.totalReturned = $arr.Count
    return [pscustomobject]$result
}

# endregion

# NOTE: no Export-ModuleMember here. Sba.psd1 lists this file under
# NestedModules and its FunctionsToExport is the public API filter, so the
# internal helpers (Invoke-SbaLogRotation, ConvertTo-SbaSafeMessage,
# Get-SbaLogMutex, Format-SbaLogContext) stay private despite PowerShell's
# default "export every function" rule.
