#Requires -Version 7.0
<#
    Sba.Auth.psm1 -- users, passwords and sessions.

    The UI used to have no login at all: it bound localhost and that was the
    whole security model. That is fine for one administrator on the VBR server
    and useless the moment a second person needs to *look* at coverage without
    being able to change the rotation, re-register the Scheduled Task or read
    the credential state.

    Two roles, deliberately only two:

      admin      everything, including credentials, schedule, run-now and users
      readonly   every GET, nothing that mutates

    The authorisation rule is enforced by HTTP verb in the server rather than
    endpoint by endpoint (see Start-SbaServer.ps1). A per-endpoint allow-list
    rots the moment somebody adds a route and forgets the list; "no readonly
    user may issue a non-GET" cannot rot, and a new mutating endpoint is
    protected the day it is written.

    Passwords are PBKDF2-HMAC-SHA256, never reversible -- unlike the DPAPI
    secret store in Sba.psm1, which must be reversible because VBR and vCenter
    need the plaintext back. Two different problems, two different primitives.
#>

# OWASP's 2023 floor for PBKDF2-HMAC-SHA256. Stored per row so raising it later
# does not invalidate existing passwords: an old hash still verifies with its
# own iteration count and is silently upgraded on the next successful login.
$script:SbaPbkdf2Iterations = 210000
$script:SbaSaltBytes        = 16
$script:SbaKeyBytes         = 32

# Two hours without activity is the longest a session may idle, and the value an
# administrator can only lower (security.idleLogoutMinutes). A forgotten browser
# on a shared console is not a door left open for a shift.
$script:SbaSessionMaxMinutes = 120
$script:SbaSessionMinMinutes = 10

# How stale the session row may get before the sliding expiry is written back.
#
# Every authenticated request resolves its token through Get-SbaSessionUser,
# and that used to UPDATE the row every single time. The live run view polls
# every four seconds and the dashboard every fifteen, so a console left open
# produced a database write several times a minute, for ever -- each one its
# own connection, on a listener that answers one request at a time.
#
# Five minutes against a twelve-hour session is invisible: the expiry still
# slides for anyone working continuously, just in five-minute steps. Nobody
# can perceive the difference and the write disappears from the hot path.
$script:SbaSessionSlideMinutes = 5

function Get-SbaSessionMinutes {
    <#
    .SYNOPSIS
        How long a session lives after its last request: the administrator's
        idle sign-out, 10 to 120 minutes. Anything else stored (a missing or
        damaged value, an old 0) means the 120 minute ceiling.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param()
    $idle = 0
    try { $idle = [int](Get-SbaSetting -Key 'security.idleLogoutMinutes') } catch {}
    if ($idle -ge $script:SbaSessionMinMinutes -and $idle -le $script:SbaSessionMaxMinutes) { return $idle }
    return $script:SbaSessionMaxMinutes
}

# Five strikes, then fifteen minutes. Slow enough to make online guessing
# pointless, short enough that a fat-fingered operator is not locked out of
# their own console for the evening.
$script:SbaMaxFailedLogins  = 5
$script:SbaLockoutMinutes   = 15

# Eight characters. The console binds localhost only, so the threat model is
# "who is sitting at the VBR server" rather than an internet-facing login --
# but a product that ships to customers cannot make that call on their behalf,
# and a one-character floor reads as an oversight in a security review whatever
# the reasoning behind it.
#
# Length only, deliberately: a rule demanding an upper case letter, a digit and
# one symbol measurably pushes people towards 'Password1!' and away from
# passphrases. Nothing else in the product hard-codes a length, and existing
# passwords are unaffected because the check runs only when one is set.
$script:SbaMinPasswordLength = 8

# region Hashing ---------------------------------------------------------------

function New-SbaRandomBytes {
    [CmdletBinding()]
    [OutputType([byte[]])]
    param([int]$Count = 32)
    return [System.Security.Cryptography.RandomNumberGenerator]::GetBytes($Count)
}

function New-SbaToken {
    <#
    .SYNOPSIS
        A 256-bit session token as lowercase hex.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return [System.BitConverter]::ToString((New-SbaRandomBytes -Count 32)).Replace('-', '').ToLowerInvariant()
}

function Get-SbaTokenHash {
    <#
    .SYNOPSIS
        SHA-256 of a session token, hex.
    .DESCRIPTION
        Only the hash is stored. Anyone who can read sba.db -- a diagnostic
        bundle, a backup of the data directory, a support upload -- therefore
        cannot mint a working cookie from it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Token)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Token))
        return [System.BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function New-SbaPasswordHash {
    <#
    .SYNOPSIS
        Derives a PBKDF2 hash and returns hash, salt and iteration count.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Password)

    $salt = New-SbaRandomBytes -Count $script:SbaSaltBytes
    $kdf  = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
                $Password, $salt, $script:SbaPbkdf2Iterations,
                [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        return [pscustomobject]@{
            Hash       = [Convert]::ToBase64String($kdf.GetBytes($script:SbaKeyBytes))
            Salt       = [Convert]::ToBase64String($salt)
            Iterations = $script:SbaPbkdf2Iterations
        }
    } finally { $kdf.Dispose() }
}

function Test-SbaPasswordHash {
    <#
    .SYNOPSIS
        Constant-time verification of a candidate password against a stored hash.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Password,
        [Parameter(Mandatory)][string]$Hash,
        [Parameter(Mandatory)][string]$Salt,
        [Parameter(Mandatory)][int]$Iterations
    )
    try {
        $saltBytes = [Convert]::FromBase64String($Salt)
        $expected  = [Convert]::FromBase64String($Hash)
        $kdf = [System.Security.Cryptography.Rfc2898DeriveBytes]::new(
                    $Password, $saltBytes, $Iterations,
                    [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        try {
            $actual = $kdf.GetBytes($expected.Length)
            # FixedTimeEquals rather than -eq: a comparison that returns early
            # leaks the length of the matching prefix through timing, which is
            # enough to reconstruct a hash offline.
            return [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($expected, $actual)
        } finally { $kdf.Dispose() }
    } catch {
        return $false
    }
}

function Test-SbaPasswordPolicy {
    <#
    .SYNOPSIS
        Returns $null when the password is acceptable, otherwise the reason.
    .DESCRIPTION
        Length only, against $script:SbaMinPasswordLength. Composition rules
        (one upper, one digit, one symbol) measurably push people towards
        Password1! and away from passphrases, so the floor is length and
        nothing else.

        An empty password is still refused whatever the floor is: a blank
        password is not a weak credential, it is no credential, and it would
        make the sign-in form a formality.
    #>
    [CmdletBinding()]
    param([string]$Password)
    if ([string]::IsNullOrEmpty($Password)) { return 'A password is required.' }
    if ($Password.Length -lt $script:SbaMinPasswordLength) {
        # Singular reads as "at least 1 character", not "1 characters".
        $unit = if ($script:SbaMinPasswordLength -eq 1) { 'character' } else { 'characters' }
        return ('The password must be at least {0} {1}.' -f $script:SbaMinPasswordLength, $unit)
    }
    return $null
}

function Get-SbaPasswordPolicy {
    [CmdletBinding()]
    param()
    return [pscustomobject]@{
        MinLength      = $script:SbaMinPasswordLength
        SessionMinutes = (Get-SbaSessionMinutes)
        MaxFailed     = $script:SbaMaxFailedLogins
        LockoutMinutes = $script:SbaLockoutMinutes
    }
}

# endregion

# region Users -----------------------------------------------------------------

function ConvertTo-SbaUserDto {
    <#
    .SYNOPSIS
        Strips every password column before a user row can reach the API.
    #>
    param($Row)
    if (-not $Row) { return $null }
    return [pscustomobject]@{
        Id           = [int]$Row['id']
        Username     = [string]$Row['username']
        DisplayName  = [string](Get-SbaOrElse $Row['display_name'] '')
        Role         = [string]$Row['role']
        IsEnabled    = [bool][int](Get-SbaOrElse $Row['is_enabled'] 1)
        MustChange   = [bool][int](Get-SbaOrElse $Row['must_change'] 0)
        CreatedUtc   = [string](Get-SbaOrElse $Row['created_utc'] '')
        LastLoginUtc = [string](Get-SbaOrElse $Row['last_login_utc'] '')
        LockedUntil  = [string](Get-SbaOrElse $Row['locked_until_utc'] '')
        FailedCount  = [int](Get-SbaOrElse $Row['failed_count'] 0)
        Theme        = [string](Get-SbaOrElse $Row['theme'] 'petrol')
    }
}

# The accent colours the console ships (webui/tokens.css, body[data-accent]).
# The 2026-09-28 set (ember, ocean, graphite, orchid) and copper and slate (until
# 24/11/2026) are gone; an account still holding one of those is shown the
# default until it picks again.
$script:SbaThemes = @('ink', 'petrol', 'cobalt', 'iris', 'plum', 'veeam')

function Set-SbaUserTheme {
    <#
    .SYNOPSIS
        Stores the colour theme a user chose for their own console.
    .DESCRIPTION
        Per account rather than per browser, so the choice follows the person
        to whichever machine they sign in from. Presentation only: nothing in
        the tool's behaviour, its mail or its reports depends on it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$UserId, [Parameter(Mandatory)][string]$Theme)
    $t = $Theme.Trim().ToLowerInvariant()
    if ($t -notin $script:SbaThemes) { throw ('Unknown theme. Choose one of: {0}.' -f ($script:SbaThemes -join ', ')) }
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET theme = @t WHERE id = @id;' -Params @{ t = $(if ($t -eq 'petrol') { $null } else { $t }); id = $UserId })
    return (ConvertTo-SbaUserDto -Row (Get-SbaUser -Id $UserId))
}

function Get-SbaUserCount {
    [CmdletBinding()]
    [OutputType([int])]
    param()
    return [int](Invoke-SbaDbScalar -Sql 'SELECT COUNT(*) FROM app_user;')
}

function Test-SbaAuthBootstrap {
    <#
    .SYNOPSIS
        True while no user exists, which is the only time the bootstrap
        endpoint will create one without a session.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    return ((Get-SbaUserCount) -eq 0)
}

function Get-SbaUsers {
    [CmdletBinding()]
    param()
    return @(Invoke-SbaDbQuery -Sql 'SELECT * FROM app_user ORDER BY role, username;' |
             ForEach-Object { ConvertTo-SbaUserDto -Row $_ })
}

function Get-SbaUser {
    [CmdletBinding()]
    param(
        [int]$Id,
        [string]$Username
    )
    # Assigned inside each branch, never as $rows = if (...) { @(...) }. A
    # single-element array returned through an if-expression is unrolled back
    # to the bare row, and a row here is an OrderedDictionary -- which supports
    # integer indexing, so the guard below would pass and $rows[0] would
    # silently hand back column 0 (the id) instead of the row.
    $rows = @()
    if ($Id) {
        $rows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM app_user WHERE id = @i;' -Params @{ i = $Id })
    } else {
        $rows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM app_user WHERE username = @u COLLATE NOCASE;' -Params @{ u = $Username })
    }
    if ($rows.Count -eq 0) { return $null }
    return $rows[0]
}

function New-SbaUser {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Username,
        # AllowEmptyString so an empty field reaches Test-SbaPasswordPolicy and
        # comes back as "A password is required." Without it PowerShell refuses
        # the binding first and the API returns its own plumbing -- "Cannot bind
        # argument to parameter 'Password' because it is an empty string."
        [Parameter(Mandatory)][AllowEmptyString()][string]$Password,
        [ValidateSet('admin','readonly')][string]$Role = 'readonly',
        [string]$DisplayName = '',
        [switch]$MustChange
    )

    $name = $Username.Trim()
    if ($name -notmatch '^[A-Za-z0-9._\-@]{3,64}$') {
        throw 'The user name must be 3-64 characters: letters, digits, dot, dash, underscore or @.'
    }
    $bad = Test-SbaPasswordPolicy -Password $Password
    if ($bad) { throw $bad }
    if (Get-SbaUser -Username $name) { throw ('A user named "{0}" already exists.' -f $name) }

    $h = New-SbaPasswordHash -Password $Password
    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO app_user (username, display_name, role, pw_hash, pw_salt, pw_iter,
                      is_enabled, must_change, created_utc)
VALUES (@u, @d, @r, @h, @s, @i, 1, @m, @c);
'@ -Params @{
        u = $name; d = $DisplayName; r = $Role
        h = $h.Hash; s = $h.Salt; i = $h.Iterations
        m = [int][bool]$MustChange
        c = (Get-Date).ToUniversalTime().ToString('o')
    })

    Write-SbaLogInfo -Component 'Auth' -Message 'User created' -Context @{ user = $name; role = $Role }
    return (ConvertTo-SbaUserDto -Row (Get-SbaUser -Username $name))
}

function Set-SbaUserPassword {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$UserId,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Password,
        [switch]$MustChange
    )
    $bad = Test-SbaPasswordPolicy -Password $Password
    if ($bad) { throw $bad }
    $u = Get-SbaUser -Id $UserId
    if (-not $u) { throw 'No such user.' }

    $h = New-SbaPasswordHash -Password $Password
    [void](Invoke-SbaDbNonQuery -Sql @'
UPDATE app_user
SET    pw_hash = @h, pw_salt = @s, pw_iter = @i, must_change = @m,
       failed_count = 0, locked_until_utc = NULL
WHERE  id = @id;
'@ -Params @{ h = $h.Hash; s = $h.Salt; i = $h.Iterations; m = [int][bool]$MustChange; id = $UserId })

    # A password change is a revocation: every other browser holding a session
    # for this account must be logged out, or changing a leaked password
    # accomplishes nothing.
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_session WHERE user_id = @id;' -Params @{ id = $UserId })

    Write-SbaLogInfo -Component 'Auth' -Message 'Password changed' -Context @{ user = [string]$u['username'] }
    return $true
}

function Assert-SbaNotLastAdmin {
    <#
    .SYNOPSIS
        Throws if removing this user's admin rights would leave none.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$UserId)
    $others = [int](Invoke-SbaDbScalar -Sql @'
SELECT COUNT(*) FROM app_user WHERE role = 'admin' AND is_enabled = 1 AND id <> @id;
'@ -Params @{ id = $UserId })
    if ($others -lt 1) {
        throw 'This is the last enabled administrator. Promote another user first, or the console becomes unmanageable.'
    }
}

function Set-SbaUserRole {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$UserId,
        [Parameter(Mandatory)][ValidateSet('admin','readonly')][string]$Role
    )
    $u = Get-SbaUser -Id $UserId
    if (-not $u) { throw 'No such user.' }

    # Demoting the last administrator locks everybody out of the settings
    # permanently -- the UI has no back door and no recovery mode.
    if ([string]$u['role'] -eq 'admin' -and $Role -ne 'admin') { Assert-SbaNotLastAdmin -UserId $UserId }

    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET role = @r WHERE id = @id;' -Params @{ r = $Role; id = $UserId })
    Write-SbaLogInfo -Component 'Auth' -Message 'Role changed' -Context @{ user = [string]$u['username']; role = $Role }
    return (ConvertTo-SbaUserDto -Row (Get-SbaUser -Id $UserId))
}

function Set-SbaUserEnabled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$UserId,
        [Parameter(Mandatory)][bool]$Enabled
    )
    $u = Get-SbaUser -Id $UserId
    if (-not $u) { throw 'No such user.' }
    if (-not $Enabled -and [string]$u['role'] -eq 'admin') { Assert-SbaNotLastAdmin -UserId $UserId }

    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET is_enabled = @e, failed_count = 0, locked_until_utc = NULL WHERE id = @id;' `
                -Params @{ e = [int]$Enabled; id = $UserId })
    if (-not $Enabled) {
        [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_session WHERE user_id = @id;' -Params @{ id = $UserId })
    }
    Write-SbaLogInfo -Component 'Auth' -Message 'User enabled state changed' -Context @{ user = [string]$u['username']; enabled = $Enabled }
    return (ConvertTo-SbaUserDto -Row (Get-SbaUser -Id $UserId))
}

function Set-SbaUserProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$UserId,
        [string]$DisplayName = ''
    )
    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET display_name = @d WHERE id = @id;' -Params @{ d = $DisplayName; id = $UserId })
    return (ConvertTo-SbaUserDto -Row (Get-SbaUser -Id $UserId))
}

function Remove-SbaUser {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$UserId)
    $u = Get-SbaUser -Id $UserId
    if (-not $u) { throw 'No such user.' }
    if ([string]$u['role'] -eq 'admin') { Assert-SbaNotLastAdmin -UserId $UserId }

    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_session WHERE user_id = @id;' -Params @{ id = $UserId })
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_user WHERE id = @id;' -Params @{ id = $UserId })
    Write-SbaLogInfo -Component 'Auth' -Message 'User deleted' -Context @{ user = [string]$u['username'] }
    return $true
}

# endregion

# region Sessions --------------------------------------------------------------

function Invoke-SbaLogin {
    <#
    .SYNOPSIS
        Verifies credentials and, on success, returns a new session token.
    .DESCRIPTION
        The failure path is deliberately uniform: unknown user, wrong password
        and disabled account all return the same message, so the login form is
        not a user-name oracle. The log line is specific -- an administrator
        reading sba.log should be able to tell the three apart.
    #>
    [CmdletBinding()]
    param(
        # Both AllowEmptyString: a blank field is a failed sign-in like any
        # other and must return the same uniform message, not a binding error
        # that tells the caller which box was left empty.
        [Parameter(Mandatory)][AllowEmptyString()][string]$Username,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Password,
        [string]$Remote = '',
        [string]$UserAgent = '',
        [string]$CorrelationId = ''
    )

    $generic = 'The user name or password is incorrect.'
    $row = Get-SbaUser -Username $Username

    if (-not $row) {
        Write-SbaLogWarn -Component 'Auth' -CorrelationId $CorrelationId `
            -Message 'Login failed: no such user' -Context @{ user = $Username; remote = $Remote }
        # Burn roughly the time a real verification costs, so a missing user is
        # not distinguishable from a wrong password with a stopwatch.
        [void](New-SbaPasswordHash -Password 'timing-equaliser')
        throw $generic
    }

    $userId = [int]$row['id']
    $name   = [string]$row['username']

    if (-not [int](Get-SbaOrElse $row['is_enabled'] 1)) {
        Write-SbaLogWarn -Component 'Auth' -CorrelationId $CorrelationId `
            -Message 'Login failed: account disabled' -Context @{ user = $name; remote = $Remote }
        throw $generic
    }

    $lockedUntil = [string](Get-SbaOrElse $row['locked_until_utc'] '')
    if ($lockedUntil) {
        $until = [datetime]::MinValue
        if ([datetime]::TryParse($lockedUntil, [ref]$until)) {
            $until = $until.ToUniversalTime()
            if ($until -gt [datetime]::UtcNow) {
                $mins = [int][Math]::Ceiling(($until - [datetime]::UtcNow).TotalMinutes)
                Write-SbaLogWarn -Component 'Auth' -CorrelationId $CorrelationId `
                    -Message 'Login refused: account locked' -Context @{ user = $name; remote = $Remote; minutes = $mins }
                throw ('This account is locked for another {0} minute(s) after too many failed attempts.' -f $mins)
            }
        }
    }

    $ok = Test-SbaPasswordHash -Password $Password `
            -Hash ([string]$row['pw_hash']) -Salt ([string]$row['pw_salt']) `
            -Iterations ([int]$row['pw_iter'])

    if (-not $ok) {
        $failed = [int](Get-SbaOrElse $row['failed_count'] 0) + 1
        $lock   = $null
        if ($failed -ge $script:SbaMaxFailedLogins) {
            $lock   = [datetime]::UtcNow.AddMinutes($script:SbaLockoutMinutes).ToString('o')
            $failed = 0
        }
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET failed_count = @f, locked_until_utc = @l WHERE id = @id;' `
                    -Params @{ f = $failed; l = $lock; id = $userId })
        Write-SbaLogWarn -Component 'Auth' -CorrelationId $CorrelationId `
            -Message 'Login failed: wrong password' -Context @{ user = $name; remote = $Remote; locked = [bool]$lock }
        throw $generic
    }

    # Successful login. Re-hash if the stored iteration count has fallen behind
    # the current floor: the plaintext is in hand exactly once, here.
    if ([int]$row['pw_iter'] -lt $script:SbaPbkdf2Iterations) {
        $h = New-SbaPasswordHash -Password $Password
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET pw_hash = @h, pw_salt = @s, pw_iter = @i WHERE id = @id;' `
                    -Params @{ h = $h.Hash; s = $h.Salt; i = $h.Iterations; id = $userId })
        Write-SbaLogInfo -Component 'Auth' -CorrelationId $CorrelationId `
            -Message 'Password hash upgraded to the current iteration count' -Context @{ user = $name }
    }

    [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_user SET failed_count = 0, locked_until_utc = NULL, last_login_utc = @t WHERE id = @id;' `
                -Params @{ t = (Get-Date).ToUniversalTime().ToString('o'); id = $userId })

    $token = New-SbaToken
    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO app_session (token_hash, user_id, created_utc, expires_utc, last_seen_utc, remote, user_agent)
VALUES (@t, @u, @c, @e, @c, @r, @a);
'@ -Params @{
        t = (Get-SbaTokenHash -Token $token)
        u = $userId
        c = (Get-Date).ToUniversalTime().ToString('o')
        e = [datetime]::UtcNow.AddMinutes((Get-SbaSessionMinutes)).ToString('o')
        r = $Remote
        a = $UserAgent
    })

    Remove-SbaExpiredSessions

    Write-SbaLogInfo -Component 'Auth' -CorrelationId $CorrelationId `
        -Message 'Login succeeded' -Context @{ user = $name; role = [string]$row['role']; remote = $Remote }

    return [pscustomobject]@{
        Token = $token
        User  = (ConvertTo-SbaUserDto -Row (Get-SbaUser -Id $userId))
        Minutes = (Get-SbaSessionMinutes)
    }
}

function Get-SbaSessionUser {
    <#
    .SYNOPSIS
        Resolves a session token to its user, or $null.
    .DESCRIPTION
        Also slides the expiry forward, so an operator working continuously is
        never logged out mid-task while an idle tab still expires on schedule.
    #>
    [CmdletBinding()]
    param([string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return $null }

    $hash = Get-SbaTokenHash -Token $Token
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT s.expires_utc AS session_expires, s.last_seen_utc AS session_last_seen, u.*
FROM   app_session s JOIN app_user u ON u.id = s.user_id
WHERE  s.token_hash = @t;
'@ -Params @{ t = $hash })
    if ($rows.Count -eq 0) { return $null }

    $row = $rows[0]
    $exp = [datetime]::MinValue
    if (-not [datetime]::TryParse([string]$row['session_expires'], [ref]$exp)) { return $null }
    if ($exp.ToUniversalTime() -le [datetime]::UtcNow) {
        [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_session WHERE token_hash = @t;' -Params @{ t = $hash })
        return $null
    }
    if (-not [int](Get-SbaOrElse $row['is_enabled'] 1)) { return $null }

    # Slide the expiry, but only when the row is old enough to be worth a
    # write -- see $script:SbaSessionSlideMinutes. A row that cannot be parsed
    # is written, so a damaged timestamp heals instead of freezing the session.
    $slide = $true
    $seen  = [string](Get-SbaOrElse $row['session_last_seen'] '')
    if ($seen) {
        $seenAt = [datetime]::MinValue
        if ([datetime]::TryParse($seen, [ref]$seenAt) -and
            $seenAt.ToUniversalTime() -gt [datetime]::UtcNow.AddMinutes(-$script:SbaSessionSlideMinutes)) {
            $slide = $false
        }
    }
    if ($slide) {
        [void](Invoke-SbaDbNonQuery -Sql 'UPDATE app_session SET last_seen_utc = @n, expires_utc = @e WHERE token_hash = @t;' `
                    -Params @{
                        n = (Get-Date).ToUniversalTime().ToString('o')
                        e = [datetime]::UtcNow.AddMinutes((Get-SbaSessionMinutes)).ToString('o')
                        t = $hash
                    })
    }

    return (ConvertTo-SbaUserDto -Row $row)
}

function Remove-SbaSession {
    [CmdletBinding()]
    param([string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return $false }
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_session WHERE token_hash = @t;' `
                -Params @{ t = (Get-SbaTokenHash -Token $Token) })
    return $true
}

function Remove-SbaExpiredSessions {
    [CmdletBinding()]
    param()
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM app_session WHERE expires_utc <= @n;' `
                -Params @{ n = (Get-Date).ToUniversalTime().ToString('o') })
}

# endregion
