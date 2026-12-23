#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba (root) ------------------------------------------------------------
#
# Paths, configuration, secret storage and PowerShell-host resolution for
# SureBackupAutomation.
#
# Layout (everything writable lives under the install root, never ProgramData
# -- same convention as the sibling stallwatch project, whose customers
# explicitly asked for that):
#
#   <InstallDir>\src\                 modules (read-only)
#   <InstallDir>\webui\               static UI (read-only)
#   <InstallDir>\lib\                 vendored SQLite (read-only)
#   <InstallDir>\data\                ALL runtime state, Users:(M) via install hook
#     config.json                     connection + serving settings, NO secrets
#     .secrets                        DPAPI-encrypted credential blobs
#     sba.db                          SQLite: inventory, cycles, runs, history
#     logs\                           app + api-trace + veeam-trace
#     runlogs\                        headless run console output
#
# Config vs database, deliberately split:
#   config.json  = how to connect and how to serve. Bootstrap only. Editable
#                  by hand, safe to put in a diagnostic bundle once sanitized.
#   sba.db       = what to do. Quota, cycle mode, test profile, lab budgets,
#                  exclusions -- everything the operator changes in the UI.
# That keeps hand-editable plumbing separate from operational state, and means
# a corrupt config never loses verification history.

# Fallback only. Get-SbaVersion reads Sba.psd1 first, so the manifest is the
# single place to bump -- but keep this in step with it, because the fallback
# is what a customer sees in a support bundle if the manifest cannot be read,
# which is exactly when a wrong version number costs the most.
$script:SbaVersion = '1.2.0'

# PS 5.1 has no null-coalescing operator, and SQLite columns come back as
# $null constantly. Lives in the root module because several nested modules
# need it and a manifest's nested modules cannot call each other.
function Get-SbaOrElse {
    param($Value, $Default)
    if ($null -ne $Value) { $Value } else { $Default }
}

function Format-SbaCount {
    <#
    .SYNOPSIS
        A count and the right noun: 1 run, 2 runs.
    .DESCRIPTION
        "1 machine(s)" is how a report announces that nobody wrote it, and
        several of these strings are read by people who never open the
        console -- the digest e-mail, the diagnostic bundle.

        Lives in the root module for the same reason Get-SbaOrElse does: a
        manifest's nested modules cannot call each other, and rotation,
        reporting and mail all need it.
    #>
    param([int]$N, [string]$One, [string]$Many)
    if (-not $Many) { $Many = $One + 's' }
    return ('{0} {1}' -f $N, $(if ($N -eq 1) { $One } else { $Many }))
}

# region Paths -----------------------------------------------------------------

function Get-SbaInstallDir {
    <#
    .SYNOPSIS
        The directory the installer dropped the tool into.
    .DESCRIPTION
        This module lives at <InstallDir>\src\Sba.psm1, so one level up from
        the module's own directory is the install root -- regardless of the
        path the operator chose at install time, and equally correct in the
        dev tree.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return (Split-Path -Parent $PSScriptRoot)
}

function Get-SbaDataDir {
    <#
    .SYNOPSIS
        Writable runtime directory. Override with $env:SBA_DATA_DIR (used by
        the test harness so it never tramples real data).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($env:SBA_DATA_DIR -and (Test-Path $env:SBA_DATA_DIR -IsValid)) {
        $dir = $env:SBA_DATA_DIR
    } else {
        $dir = Join-Path (Get-SbaInstallDir) 'data'
    }
    if (-not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        catch { Write-Verbose ('Could not create {0}: {1}' -f $dir, $_.Exception.Message) }
    }
    return $dir
}

function Get-SbaRunlogDir {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $dir = Join-Path (Get-SbaDataDir) 'runlogs'
    if (-not (Test-Path $dir)) {
        try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch {}
    }
    return $dir
}

function Get-SbaConfigPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return (Join-Path (Get-SbaDataDir) 'config.json')
}

function Get-SbaVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    # Prefer the manifest so there is exactly one place to bump the version.
    try {
        $psd1 = Join-Path $PSScriptRoot 'Sba.psd1'
        if (Test-Path $psd1) {
            $data = Import-PowerShellDataFile -Path $psd1 -ErrorAction Stop
            if ($data.ModuleVersion) { return [string]$data.ModuleVersion }
        }
    } catch {}
    return $script:SbaVersion
}

# endregion

# region Secret storage --------------------------------------------------------
#
# Secrets are kept out of config.json entirely and live in data\.secrets as
# DPAPI blobs. config.json therefore never needs redaction to be safe, and
# .secrets is excluded from the diagnostic bundle by name.
#
# DPAPI scope: LocalMachine, NOT CurrentUser.
#
# This is the one place we knowingly diverge from stallwatch, and the reason
# matters. Stallwatch is interactive-only, so CurrentUser scope is free. This
# tool's whole point is the unattended nightly run, which fires from a
# Windows Scheduled Task -- frequently as SYSTEM or a service account, not as
# the human who typed the password into the web UI. With CurrentUser scope
# that run cannot decrypt anything and every night fails with a credential
# error that looks like a Veeam problem.
#
# LocalMachine means any account on this host could decrypt the blob, so the
# file is ACL'd down to Administrators + SYSTEM (see Protect-SbaSecretStore).
# The threat model that remains -- a local administrator reading VBR
# credentials -- is one they already have by virtue of being an admin on the
# backup server.

function Protect-SbaString {
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Plain)
    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($Plain)
    $prot  = [System.Security.Cryptography.ProtectedData]::Protect(
                $bytes, $null,
                [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Convert]::ToBase64String($prot)
}

function Unprotect-SbaString {
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Base64)
    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
    try {
        $bytes = [Convert]::FromBase64String($Base64)
        $plain = [System.Security.Cryptography.ProtectedData]::Unprotect(
                    $bytes, $null,
                    [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return [System.Text.Encoding]::Unicode.GetString($plain)
    } catch { return $null }
}

function Get-SbaSecretStorePath {
    [OutputType([string])]
    param()
    return (Join-Path (Get-SbaDataDir) '.secrets')
}

# The only two identities allowed near the credential store, as SIDs rather
# than names. 'BUILTIN\Administrators' and 'NT AUTHORITY\SYSTEM' are LOCALISED
# on a non-English Windows -- a Turkish server calls the first one
# 'BUILTIN\Yöneticiler' -- so building an access rule from those literals
# throws IdentityNotMappedException there and the hardening below silently
# did nothing on exactly the installs least likely to be audited. A SID is the
# same on every locale.
$script:SbaSecretStoreSids = @(
    [System.Security.Principal.SecurityIdentifier]::new(
        [System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
    [System.Security.Principal.SecurityIdentifier]::new(
        [System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
)

function Protect-SbaSecretStore {
    <#
    .SYNOPSIS
        Restricts data\.secrets to Administrators + SYSTEM.
    .DESCRIPTION
        The install hook grants BUILTIN\Users modify rights on the whole data
        directory so non-admin runs can write logs and the database. That is
        fine for logs and wrong for the credential store, so inheritance is
        broken on this one file and the ACL rebuilt from scratch.

        Called on every secret write AND at the start of the server and the
        runner. The startup call is not redundant: the install hook re-grants
        BUILTIN\Users over the whole data tree on every UPGRADE, which lands an
        explicit ACE on an existing .secrets and undoes this -- and since the
        DPAPI scope is LocalMachine, anything that can read the file can
        decrypt it. Re-asserting it on startup closes that window without
        anyone having to remember to re-enter a password after an upgrade.

        Still best-effort: on a workgroup box, an odd filesystem, or when the
        caller lacks WRITE_DAC this fails, and a failure to tighten an ACL must
        not stop the tool from working. It is no longer SILENT, though -- it
        logs, and Test-SbaSecretStoreProtection puts it on the health page.
    #>
    [CmdletBinding()]
    param([string]$Path = (Get-SbaSecretStorePath))
    if (-not (Test-Path $Path)) { return $false }
    try {
        $acl = Get-Acl -Path $Path
        $acl.SetAccessRuleProtection($true, $false)   # break inheritance, drop inherited
        foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRule($rule) }
        foreach ($sid in $script:SbaSecretStoreSids) {
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $sid, 'FullControl', 'Allow')))
        }
        # -WhatIf:$false explicitly. Invoke-SbaRun.ps1 declares
        # SupportsShouldProcess, so a dry run sets $WhatIfPreference for the
        # whole process and Set-Acl -- which honours it -- would print
        # 'What if: Performing the operation "Set-Acl"' and change nothing.
        # Two reasons that is wrong: the message is noise in the middle of a
        # plan the operator is reading, and a dry run is precisely what gets
        # run first after an upgrade, which is the moment the ACL is loose.
        # Re-locking a credential file is a repair, not part of the operation
        # -WhatIf is simulating -- that is booting machines and recording a run.
        Set-Acl -Path $Path -AclObject $acl -ErrorAction Stop -WhatIf:$false
        return $true
    } catch {
        # Warn, not Verbose. This is the difference between "the VBR password
        # is readable by administrators only" and "by every account on the
        # backup server", and it used to be discoverable only by running the
        # function by hand and looking at the return value nobody read.
        try {
            Write-SbaLogWarn -Component 'Secrets' `
                -Message 'Could not restrict the credential store to Administrators and SYSTEM' `
                -Context @{ path = $Path; error = $_.Exception.Message }
        } catch {}
        Write-Verbose ('Could not tighten ACL on {0}: {1}' -f $Path, $_.Exception.Message)
        return $false
    }
}

function Test-SbaSecretStoreProtection {
    <#
    .SYNOPSIS
        Who can reach data\.secrets, without changing anything.
    .DESCRIPTION
        Reports Ok only when the file's ACL grants nobody but Administrators
        and SYSTEM. Anything else is worth saying out loud, because the DPAPI
        scope is LocalMachine by necessity -- the nightly Scheduled Task runs
        as SYSTEM and could not decrypt a CurrentUser blob -- so file
        permissions are the ONLY thing standing between a local user and the
        VBR and vCenter passwords.

        NotApplicable while no secret has ever been stored: there is no file,
        so there is nothing to report and a red row would be a false alarm on
        a fresh install.
    #>
    [CmdletBinding()]
    param([string]$Path = (Get-SbaSecretStorePath))

    if (-not (Test-Path $Path)) {
        return [pscustomobject]@{ Applicable = $false; Ok = $true; Extra = @()
                                  Detail = 'no credentials stored yet' }
    }
    try {
        $allowed = @($script:SbaSecretStoreSids | ForEach-Object { $_.Value })
        $extra   = New-Object System.Collections.Generic.List[string]
        $acl = Get-Acl -Path $Path
        foreach ($rule in @($acl.Access)) {
            if ($rule.AccessControlType -ne 'Allow') { continue }
            $sid = $null
            try {
                $sid = [string]$rule.IdentityReference.Translate(
                           [System.Security.Principal.SecurityIdentifier]).Value
            } catch { $sid = [string]$rule.IdentityReference.Value }
            if ($allowed -contains $sid) { continue }
            $who = [string]$rule.IdentityReference.Value
            if (-not $extra.Contains($who)) { [void]$extra.Add($who) }
        }
        if ($extra.Count -eq 0) {
            return [pscustomobject]@{ Applicable = $true; Ok = $true; Extra = @()
                                      Detail = 'restricted to Administrators and SYSTEM' }
        }
        return [pscustomobject]@{
            Applicable = $true; Ok = $false; Extra = $extra.ToArray()
            Detail = ('also readable by {0}' -f ($extra -join ', '))
        }
    } catch {
        return [pscustomobject]@{ Applicable = $true; Ok = $false; Extra = @()
                                  Detail = ('the permissions could not be read: {0}' -f $_.Exception.Message) }
    }
}

function Get-SbaSecretMap {
    # Internal: the whole decrypted store as a hashtable of name -> plaintext.
    [OutputType([hashtable])]
    param()
    $out  = @{}
    $path = Get-SbaSecretStorePath
    if (-not (Test-Path $path)) { return $out }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
        if (-not $raw) { return $out }
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
        foreach ($p in $obj.PSObject.Properties) {
            if ($p.Name -like '_*') { continue }
            $out[$p.Name] = Unprotect-SbaString -Base64 ([string]$p.Value)
        }
    } catch {
        Write-Verbose ('Secret store unreadable: {0}' -f $_.Exception.Message)
    }
    return $out
}

function Set-SbaSecret {
    <#
    .SYNOPSIS
        Stores (or clears) one named secret. Passing an empty value removes it.
    .EXAMPLE
        Set-SbaSecret -Name vbr.password -Value 'hunter2'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]{1,64}$')][string]$Name,
        [Parameter(Mandatory)][AllowEmptyString()][AllowNull()][string]$Value
    )
    $path = Get-SbaSecretStorePath
    $blobs = [ordered]@{}
    if (Test-Path $path) {
        try {
            $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            foreach ($p in $obj.PSObject.Properties) { $blobs[$p.Name] = $p.Value }
        } catch {}
    }
    if ([string]::IsNullOrEmpty($Value)) {
        if ($blobs.Contains($Name)) { $blobs.Remove($Name) }
    } else {
        $blobs[$Name] = Protect-SbaString -Plain $Value
    }
    $blobs['_scope']   = 'LocalMachine'
    $blobs['_written'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')

    try {
        ([pscustomobject]$blobs | ConvertTo-Json -Depth 3) |
            Set-Content -LiteralPath $path -Encoding UTF8 -ErrorAction Stop
    } catch {
        # The store is Administrators + SYSTEM only, so this is a console that
        # is not elevated. Say what to do instead of a bare path error.
        if ($_.Exception -is [System.UnauthorizedAccessException]) {
            throw ('Windows refused access to data\.secrets, which only administrators can open. ' +
                   'Close the console and start it again with Run as administrator.')
        }
        throw
    }
    [void](Protect-SbaSecretStore -Path $path)
}

function Get-SbaSecret {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)
    $map = Get-SbaSecretMap
    if ($map.ContainsKey($Name)) { return $map[$Name] }
    return $null
}

function Test-SbaSecret {
    # True when a secret is present, without ever returning its value --
    # this is what the UI and health checks call.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)
    $v = Get-SbaSecret -Name $Name
    return (-not [string]::IsNullOrEmpty($v))
}

# endregion

# region Configuration --------------------------------------------------------

function Get-SbaDefaultConfig {
    [CmdletBinding()]
    param()
    [ordered]@{
        server  = [ordered]@{ host = 'localhost'; port = 8090; autoOpen = $true }
        vbr     = [ordered]@{
            baseUrl       = 'https://localhost:9419'
            apiVersion    = '1.3-rev1'
            username      = ''
            skipCertCheck = $true
        }
        # A LIST, because one VBR routinely protects VMs from several vCenters
        # -- production and DR, or one per site. Each entry is connected to
        # independently and each VM is matched only against the vCenter its
        # backup actually came from.
        #
        # The pre-1.1 single 'vcenter' object is still read and folded into
        # this list on load, so an upgrade needs no hand-editing.
        vcenters = @()
        smtp    = [ordered]@{
            host = ''; port = 25; useSsl = $false; authRequired = $false
            username = ''; from = ''; to = @(); cc = @()
        }
        logging = [ordered]@{ maxFileSizeMB = 25; maxArchiveCount = 10; minLevel = 'INFO' }
        run     = [ordered]@{ time = '22:00'; maxDurationMinutes = 240 }
    }
}

function ConvertTo-SbaLocalVbrUrl {
    <#
    .SYNOPSIS
        A VBR REST base URL with the host forced to localhost, keeping whatever
        port it carried.
    .DESCRIPTION
        This tool runs on the backup server. Not by preference -- there is no
        alternative:

          * Virtual labs, application groups and SureBackup jobs have no
            representation at all in the VBR REST API. They are reachable only
            through Veeam.Backup.PowerShell, which ships with the console and
            talks to the local service.
          * VBR 13 cannot authenticate a headless session to a REMOTE backup
            server. Its identity client keeps a private list of accepted
            certificates, finds it empty on a fresh machine, and tries to
            prompt for the server's self-signed certificate. A background
            process cannot answer that, and the acceptance is stored per
            Windows account, so a Scheduled Task running as SYSTEM could never
            inherit an administrator's answer. Measured 2026-09-14 on a console
            machine with every port open and the REST gateway answering 200.

        So a remote host in this setting was never a working configuration --
        only a way to reach a console that looks healthy, because both REST
        checks pass against a remote VBR, while being incapable of verifying
        anything. Rather than validate the host and refuse, it is normalised
        away here: on load and on save, so a config file hand-edited back to a
        remote server cannot quietly take effect either. The Connections page
        offers the port alone.

        The port is kept, because a VBR whose REST service was moved off 9419
        is an ordinary, supported setup.

        Multiple backup servers are handled the same way the product is
        deployed: one installation per VBR, each with its own database,
        schedule and dashboard port.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Url)

    # Read the port off the text rather than from [Uri].Port, which answers 443
    # for a URL that never named a port and would silently move the endpoint.
    $port = 9419
    if ([string]$Url -match ':(\d{1,5})(?:/|$)') {
        $n = [int]$Matches[1]
        if ($n -ge 1 -and $n -le 65535) { $port = $n }
    }
    return ('https://localhost:{0}' -f $port)
}

function Import-SbaConfig {
    <#
    .SYNOPSIS
        Loads data\config.json, merged over the defaults so a missing or
        partial file still yields a complete, usable object.
    #>
    [CmdletBinding()]
    param([string]$Path = (Get-SbaConfigPath))

    $cfg    = Get-SbaDefaultConfig
    $legacy = $null
    if (Test-Path $Path) {
        try {
            $raw  = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
            $disk = $raw | ConvertFrom-Json -ErrorAction Stop
            foreach ($section in @($cfg.Keys)) {
                if ($section -eq 'vcenters') { continue }   # a list, merged below
                if (-not $disk.PSObject.Properties[$section]) { continue }
                $dv = $disk.$section
                if ($null -eq $dv) { continue }
                # Only overwrite keys we know about: an unrecognised key in the
                # file is ignored rather than silently becoming config.
                foreach ($k in @($cfg[$section].Keys)) {
                    if ($dv.PSObject.Properties[$k]) { $cfg[$section][$k] = $dv.$k }
                }
            }
            if ($disk.PSObject.Properties['vcenters']) { $cfg.vcenters = @($disk.vcenters) }
            if ($disk.PSObject.Properties['vcenter'])  { $legacy = $disk.vcenter }
        } catch {
            Write-Verbose ('config.json unreadable, using defaults: {0}' -f $_.Exception.Message)
        }
    }

    $cfg.vcenters = @(ConvertTo-SbaVCenterList -Entries $cfg.vcenters -Legacy $legacy)

    # The VBR endpoint is always local; only the port comes off the file.
    # Applied on every load, not as a one-off migration, so an upgrade from a
    # config naming a remote server needs no hand-editing and a later manual
    # edit back to one cannot take effect. vCenters are untouched: they are
    # genuinely remote, and several of them.
    $cfg.vbr.baseUrl = ConvertTo-SbaLocalVbrUrl -Url ([string]$cfg.vbr.baseUrl)

    return [pscustomobject]@{
        server   = [pscustomobject]$cfg.server
        vbr      = [pscustomobject]$cfg.vbr
        vcenters = $cfg.vcenters
        smtp     = [pscustomobject]$cfg.smtp
        logging  = [pscustomobject]$cfg.logging
        run      = [pscustomobject]$cfg.run
        _path    = $Path
    }
}

function ConvertTo-SbaVCenterList {
    <#
    .SYNOPSIS
        Normalises whatever the config file held into a clean vCenter list.
    .DESCRIPTION
        Accepts the 1.1 'vcenters' array and the pre-1.1 single 'vcenter'
        object, and produces one shape for the rest of the product: entries
        with host, username, skipCertCheck, all hosts trimmed and lower-cased.

        Lower-casing matters more than it looks. The host string is the key
        that ties a vCenter to its secret, to its VMs and to its labs, and it
        arrives from three places that disagree on case: the operator typing
        into the UI, VBR's backup object path, and vCenter's own API. Keying
        on the raw string would silently split one vCenter into two.

        The legacy object is folded in only when its host is not already in
        the list, so an upgraded config that has since gained the same vCenter
        through the UI does not end up holding it twice.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        $Entries,
        $Legacy
    )
    $out  = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    $add = {
        param($e)
        if (-not $e) { return }
        $h = ''
        try { $h = ([string]$e.host).Trim().ToLowerInvariant() } catch {}
        if (-not $h) { return }
        if (-not $seen.Add($h)) { return }
        $u = ''; $s = $true
        try { if ($e.PSObject.Properties['username']) { $u = [string]$e.username } } catch {}
        try { if ($e.PSObject.Properties['skipCertCheck']) { $s = [bool]$e.skipCertCheck } } catch {}
        [void]$out.Add([pscustomobject]@{ host = $h; username = $u; skipCertCheck = $s })
    }

    foreach ($e in @($Entries)) { & $add $e }
    & $add $Legacy

    return $out.ToArray()
}

function Update-SbaVCenterSecrets {
    <#
    .SYNOPSIS
        Moves a pre-1.1 'vcenter.password' onto its per-host key. Idempotent.
    .DESCRIPTION
        Runs once at startup. The old store held exactly one vCenter password
        under a fixed name; 1.1 keys it by host. Without this an upgrade looks
        like a credential loss -- the vCenter is still configured, the password
        is still on disk, and the tool asks for it again.

        Only ever fires when there is exactly one configured vCenter: with
        several, there is no way to know which one the old password belonged
        to, and guessing would hand one vCenter's credential to another.
        The legacy secret is left in place rather than deleted, so a downgrade
        still finds it.
    #>
    [CmdletBinding()]
    param($Config)
    try {
        $vcs = @($Config.vcenters)
        if ($vcs.Count -ne 1) { return }
        $target = Get-SbaVCenterSecretName -VcHost $vcs[0].host
        if (Test-SbaSecret -Name $target) { return }
        $old = Get-SbaSecret -Name 'vcenter.password'
        if (-not $old) { return }
        Set-SbaSecret -Name $target -Value $old
        Write-SbaLogInfo -Component 'Config' -Message 'Migrated the vCenter password to its per-host key' `
            -Context @{ vcenter = $vcs[0].host }
    } catch {
        Write-Verbose ('vCenter secret migration skipped: {0}' -f $_.Exception.Message)
    }
}

function Get-SbaVCenterSecretName {
    <#
    .SYNOPSIS
        The secret-store key holding one vCenter's password.
    .DESCRIPTION
        Per host, because there is no longer a single vCenter password. The
        pre-1.1 name was the bare 'vcenter.password'; Update-SbaVCenterSecrets
        migrates that to the per-host form on first load so an upgraded
        install does not prompt for a password it already has.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$VcHost)
    return ('vcenter.{0}.password' -f ([string]$VcHost).Trim().ToLowerInvariant())
}

function Save-SbaConfig {
    <#
    .SYNOPSIS
        Writes config.json atomically (temp file + move), so a crash mid-write
        cannot leave a truncated config that bricks the next start.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [string]$Path = (Get-SbaConfigPath)
    )
    $out = [ordered]@{}
    foreach ($s in @('server','vbr','vcenters','smtp','logging','run')) {
        if ($Config.PSObject.Properties[$s]) { $out[$s] = $Config.$s }
    }
    # 'vcenters' is always written, even when empty, and the legacy 'vcenter'
    # key is never written back. Leaving the old key in the file would let a
    # downgrade silently resurrect a single-vCenter view of a multi-vCenter
    # estate, which is the failure this release exists to remove.
    if (-not $out.Contains('vcenters')) { $out['vcenters'] = @() }

    # Normalised on the way out as well as on the way in, so what the file says
    # is what the tool will do. Copied rather than edited in place: a caller
    # that goes on using its own object should not find it changed underneath.
    if ($out.Contains('vbr') -and $null -ne $out['vbr']) {
        $vbr = [ordered]@{}
        foreach ($p in $out['vbr'].PSObject.Properties) { $vbr[$p.Name] = $p.Value }
        $vbr['baseUrl'] = ConvertTo-SbaLocalVbrUrl -Url ([string]$vbr['baseUrl'])
        $out['vbr'] = [pscustomobject]$vbr
    }

    $json = ([pscustomobject]$out | ConvertTo-Json -Depth 6)
    $tmp  = "$Path.tmp"
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
    return $Path
}

function Set-SbaLogConfigFromConfig {
    # Applies the logging section to the logger. Called once at process start
    # by both the server and the headless runner.
    [CmdletBinding()]
    param($Config = (Import-SbaConfig))
    try {
        $mb  = [int]$Config.logging.maxFileSizeMB
        $cnt = [int]$Config.logging.maxArchiveCount
        $lvl = [string]$Config.logging.minLevel
        if ($mb  -lt 1 -or $mb  -gt 500) { $mb  = 25 }
        if ($cnt -lt 1 -or $cnt -gt 50)  { $cnt = 10 }
        if ($lvl -notin @('DEBUG','INFO','WARN','ERROR')) { $lvl = 'INFO' }
        Set-SbaLogConfig -MaxFileSizeBytes ($mb * 1MB) -MaxArchiveCount $cnt -MinLevel $lvl
    } catch {
        Write-Verbose ('Could not apply logging config: {0}' -f $_.Exception.Message)
    }
}

# endregion

# region PowerShell host resolution -------------------------------------------

function Assert-SbaRestHost {
    <#
    .SYNOPSIS
        Fails fast when the current host cannot make REST calls.
    .DESCRIPTION
        Lives in the root module rather than beside the REST clients because
        both Sba.VbrRest and Sba.VcRest need it: a manifest's nested modules
        can call functions in the root module, but not in each other.

        The check itself: Windows PowerShell 5.1 cannot complete a TLS
        handshake with the VBR REST service on port 9419 -- it fails with "The
        underlying connection was closed" even with TLS 1.2 forced -- while
        pwsh 7 with -SkipCertificateCheck succeeds. Better one clear message
        here than an obscure SSL error deep in a nightly run.
    #>
    [CmdletBinding()]
    param()
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        throw ('SureBackupAutomation requires PowerShell 7 for REST calls. Windows PowerShell ' +
               '5.1 cannot complete a TLS handshake with the VBR REST service on port 9419 ' +
               '("The underlying connection was closed"). Current host: PowerShell {0}.' -f $PSVersionTable.PSVersion)
    }
}

function Get-VbrModuleRequiredPSVersion {
    <#
    .SYNOPSIS
        The PowerShell version Veeam.Backup.PowerShell's manifest demands, or
        $null if neither lookup produced a value.
    .DESCRIPTION
        VBR 12.x wants PS 5.1; VBR 13.x wants PS 7.0+. Loading the module under
        the wrong edition fails loudly -- TypeInitializationException on 12+PS7,
        or a "minimum version 7.0" refusal on 13+PS5.1 -- so the spawner has to
        know before it picks an executable.

        Get-Module -ListAvailable looks like the natural way to read the
        manifest, but under Windows PowerShell 5.1 it silently filters out
        modules whose manifest declares a 7.0+ requirement. So on a VBR 13 host
        a 5.1 host process would not see the module at all and would conclude
        "use 5.1", spawning a doomed child. Fall back to parsing the psd1
        directly, which is immune to that filtering.

        (Ported from stallwatch, where this exact bug was diagnosed.)
    #>
    [CmdletBinding()]
    [OutputType([version])]
    param()

    try {
        $m = Get-Module -ListAvailable -Name Veeam.Backup.PowerShell -ErrorAction SilentlyContinue |
            Sort-Object Version -Descending | Select-Object -First 1
        if ($m -and $m.PowerShellVersion) { return [version]$m.PowerShellVersion }
    } catch {}

    $candidates = New-Object System.Collections.Generic.List[string]
    [void]$candidates.Add('C:\Program Files\Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1')
    try {
        foreach ($p in ($env:PSModulePath -split ';')) {
            if (-not $p) { continue }
            [void]$candidates.Add((Join-Path $p 'Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1'))
        }
    } catch {}
    foreach ($mp in $candidates) {
        if (-not (Test-Path $mp)) { continue }
        try {
            $data = Import-PowerShellDataFile -Path $mp -ErrorAction Stop
            if ($data -and $data.ContainsKey('PowerShellVersion') -and $data.PowerShellVersion) {
                return [version]$data.PowerShellVersion
            }
        } catch {}
    }
    return $null
}

function Resolve-SbaPowerShellHost {
    <#
    .SYNOPSIS
        Absolute path to the executable that should run Veeam PowerShell work.
    .DESCRIPTION
        Two constraints stack here:

        1. Edition. Whatever Veeam.Backup.PowerShell's manifest demands
           (see Get-VbrModuleRequiredPSVersion). On this VBR 13 host that is
           pwsh 7.

        2. Bitness. The vendored e_sqlite3.dll is 64-bit native, so a 32-bit
           host cannot load the database at all. Inno Setup shortcuts launch
           the 32-bit powershell.exe on 64-bit Windows, which is why
           Sysnative / ProgramW6432 are probed explicitly rather than trusting
           whatever is on PATH.
    #>
    [CmdletBinding()]
    param()

    $required = Get-VbrModuleRequiredPSVersion
    $needs7   = ($null -ne $required -and $required.Major -ge 7)

    $result = [ordered]@{
        Path            = $null
        Edition         = $null
        RequiredVersion = if ($required) { $required.ToString() } else { $null }
        Is64Bit         = $true
        Warnings        = @()
    }
    $warn = New-Object System.Collections.Generic.List[string]

    if ($needs7) {
        $cands = @(
            (Join-Path $env:ProgramW6432 'PowerShell\7\pwsh.exe'),
            'C:\Program Files\PowerShell\7\pwsh.exe',
            (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe')
        )
        foreach ($c in $cands) {
            if ($c -and (Test-Path $c)) { $result.Path = $c; $result.Edition = 'Core'; break }
        }
        if (-not $result.Path) {
            try {
                $cmd = Get-Command pwsh -ErrorAction Stop
                $result.Path = $cmd.Source; $result.Edition = 'Core'
            } catch {}
        }
        if (-not $result.Path) {
            [void]$warn.Add(("Veeam.Backup.PowerShell requires PowerShell {0} but pwsh.exe was not found. " +
                             "Install PowerShell 7 -- SureBackup operations cannot run without it.") -f $required)
        }
    } else {
        # Windows PowerShell, forced 64-bit. Sysnative is the redirector a
        # 32-bit process uses to reach the real System32.
        $cands = @(
            (Join-Path $env:WinDir 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'),
            (Join-Path $env:WinDir 'System32\WindowsPowerShell\v1.0\powershell.exe')
        )
        foreach ($c in $cands) {
            if ($c -and (Test-Path $c)) { $result.Path = $c; $result.Edition = 'Desktop'; break }
        }
        if (-not $result.Path) { [void]$warn.Add('Could not locate a 64-bit powershell.exe.') }
    }

    if (-not [Environment]::Is64BitProcess) {
        [void]$warn.Add(('Current process is 32-bit; child work will be spawned via {0} to reach the ' +
                         'native 64-bit SQLite provider.') -f ($result.Path))
        $result.Is64Bit = $false
    }

    $result.Warnings = $warn.ToArray()
    return [pscustomobject]$result
}

function Get-SbaVbrUnsupportedMessage {
    # One sentence for every place that finds a VBR older than 13, so the
    # health page, the inventory error and the Connections test agree.
    param([string]$Version)
    $found = $(if ($Version) { 'Veeam Backup & Replication {0} is installed' -f $Version } else { 'This Veeam Backup & Replication is older than 13' })
    return ('{0}. SureBackupAutomation supports Veeam Backup & Replication 13 and later only; ' +
            'version 12 is not supported.') -f $found
}

function Get-SbaVeeamModuleVersion {
    <#
    .SYNOPSIS
        Veeam.Backup.PowerShell's version from its manifest, without importing
        it, or $null when the module is not installed.
    .DESCRIPTION
        The manifest's ModuleVersion follows the VBR build: 13.0.1.x on VBR-01,
        12.3.2.3617 on VBR12-01. Read as data because importing a 12.x module
        under pwsh 7 is exactly what fails.
    #>
    [CmdletBinding()]
    [OutputType([version])]
    param()
    $paths = New-Object System.Collections.Generic.List[string]
    [void]$paths.Add('C:\Program Files\Veeam\Backup and Replication\Console\Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1')
    try {
        foreach ($p in ($env:PSModulePath -split ';')) {
            if ($p) { [void]$paths.Add((Join-Path $p 'Veeam.Backup.PowerShell\Veeam.Backup.PowerShell.psd1')) }
        }
    } catch {}
    foreach ($mp in $paths) {
        if (-not (Test-Path -LiteralPath $mp)) { continue }
        try {
            $v = (Import-PowerShellDataFile -LiteralPath $mp -ErrorAction Stop).ModuleVersion
            if ($v) { return [version]$v }
        } catch {}
    }
    return $null
}

function Initialize-SbaVeeamModule {
    <#
    .SYNOPSIS
        Imports Veeam.Backup.PowerShell into the CURRENT session.
    .DESCRIPTION
        Must be called from a host that satisfies the module's edition
        requirement -- use Resolve-SbaPowerShellHost to pick that host before
        spawning. Returns a status object instead of throwing so callers can
        report a clean "Veeam module unavailable" health state.

        Note the -WarningAction: on v13 the import emits an unapproved-verb
        warning that is harmless but pollutes every run's output.
    #>
    [CmdletBinding()]
    param()

    $result = [ordered]@{
        Available     = $false
        ModuleVersion = $null
        PSVersion     = $PSVersionTable.PSVersion.ToString()
        PSEdition     = $PSVersionTable.PSEdition
        Warnings      = @()
        Error         = $null
    }
    $warn = New-Object System.Collections.Generic.List[string]

    # Broaden TLS before the Veeam assemblies run their static initializers.
    # On hosts where only TLS 1.0/1.1 are implicitly enabled this is a known
    # cause of TypeInitializationException inside Veeam.Backup.Common.
    try {
        $tls = [System.Net.SecurityProtocolType]::Tls12
        try { $tls = $tls -bor [System.Net.SecurityProtocolType]::Tls13 } catch {}
        [System.Net.ServicePointManager]::SecurityProtocol =
            [System.Net.ServicePointManager]::SecurityProtocol -bor $tls
    } catch {}

    # VBR 12 is refused by name before the import. Its module loads only in
    # Windows PowerShell 5.1, and under pwsh 7 it dies inside Veeam's own
    # static initializer ("The type initializer for
    # 'Veeam.Backup.Common.SSslOptions' threw an exception" -- a customer's
    # 12.3.1, 01/10/2026), which says nothing about the real cause.
    $installed = Get-SbaVeeamModuleVersion
    if ($installed -and $installed.Major -lt 13) {
        $result.ModuleVersion = $installed.ToString()
        $result.Error = (Get-SbaVbrUnsupportedMessage -Version $installed.ToString())
        [void]$warn.Add($result.Error)
        $result.Warnings = $warn.ToArray()
        return [pscustomobject]$result
    }

    try {
        if (-not (Get-Module -Name Veeam.Backup.PowerShell)) {
            Import-Module Veeam.Backup.PowerShell -WarningAction SilentlyContinue -ErrorAction Stop
        }
        $m = Get-Module -Name Veeam.Backup.PowerShell
        $result.Available     = $true
        $result.ModuleVersion = if ($m) { $m.Version.ToString() } else { $null }
    } catch {
        $result.Error = $_.Exception.Message
        [void]$warn.Add(('Veeam.Backup.PowerShell import failed: {0}' -f $_.Exception.Message))
    }

    $result.Warnings = $warn.ToArray()
    return [pscustomobject]$result
}

# endregion
