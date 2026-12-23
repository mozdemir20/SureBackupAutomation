#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Governance -------------------------------------------------------
#
# What an organisation needs around the verification itself: a record of who
# changed what (audit_log), days on which nothing may run (maintenance_window),
# how coverage and results move month by month (trends), and the monthly
# compliance report that puts all of it on one page for an auditor.
#
# Everything reads the tool's own database. Nothing here talks to Veeam or
# vCenter, so every function is cheap enough to call from a page load and safe
# to call while a run is in progress.

# region Audit ----------------------------------------------------------------

function ConvertTo-SbaMaskedDetail {
    <#
    .SYNOPSIS
        A request body with every secret-looking value replaced by '***'.
    .DESCRIPTION
        By key name, recursively: password, pw, secret, token, key material.
        The audit log is shown to administrators and included in the support
        bundle, so it must never carry a credential -- not even one that was
        rejected.
    #>
    param($Value, [int]$Depth = 0)
    if ($null -eq $Value -or $Depth -gt 6) { return $Value }
    if ($Value -is [string] -or $Value -is [ValueType]) { return $Value }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [pscustomobject]) {
        $out = [ordered]@{}
        $pairs = if ($Value -is [System.Collections.IDictionary]) { $Value.GetEnumerator() | ForEach-Object { @{ K = [string]$_.Key; V = $_.Value } } }
                 else { $Value.PSObject.Properties | ForEach-Object { @{ K = $_.Name; V = $_.Value } } }
        foreach ($p in @($pairs)) {
            if ($p.K -match '(?i)pass|^pw|_pw$|secret|token|apikey|credential|^value$') { $out[$p.K] = '***' }
            else { $out[$p.K] = ConvertTo-SbaMaskedDetail -Value $p.V -Depth ($Depth + 1) }
        }
        return $out
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        return @($Value | Select-Object -First 50 | ForEach-Object { ConvertTo-SbaMaskedDetail -Value $_ -Depth ($Depth + 1) })
    }
    return [string]$Value
}

function Write-SbaAudit {
    <#
    .SYNOPSIS
        Appends one entry to the audit log. Never throws.
    .DESCRIPTION
        An audit write that fails must not fail the change it records -- the
        operator's action has already happened -- so a failure is logged and
        swallowed.
    #>
    [CmdletBinding()]
    param(
        [string]$Username,
        [Parameter(Mandatory)][string]$Action,
        [string]$Target,
        [string]$Method,
        [string]$Path,
        [int]$Status,
        $Detail,
        [string]$Remote
    )
    try {
        # Routes that exist to carry a credential keep no body at all, whatever
        # its field names: /api/config/secret sends the password as "value",
        # which a mask by name alone let through in clear (found in testing,
        # 2026-09-28, before this ever shipped).
        if ($Path -match '(?i)/secret|/password|/auth/|/bootstrap|/export/') { $Detail = $null }
        $json = $null
        if ($null -ne $Detail) {
            $json = ConvertTo-Json -InputObject (ConvertTo-SbaMaskedDetail -Value $Detail) -Depth 8 -Compress
            if ($json.Length -gt 4000) { $json = $json.Substring(0, 4000) }
        }
        [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO audit_log (at_utc, username, action, target, method, path, status, detail, remote)
VALUES (@at, @u, @a, @t, @m, @p, @s, @d, @r);
'@ -Params @{
            at = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); u = $Username; a = $Action; t = $Target
            m = $Method; p = $Path; s = $Status; d = $json; r = $Remote
        })
    } catch {
        try { Write-SbaLogWarn -Component 'Audit' -Message 'Audit entry could not be written' -Context @{ action = $Action; error = $_.Exception.Message } } catch {}
    }
}

function Get-SbaAuditDescription {
    <#
    .SYNOPSIS
        A console request, in words: what was done, and to what.
    .DESCRIPTION
        Returns $null for requests that change nothing worth recording (a
        client-side error report, a connection test's own probe). The route
        table mirrors Start-SbaServer.ps1; a route missing here is still
        recorded, as its method and path.
    #>
    [CmdletBinding()]
    param([string]$Method, [string]$Path, $Body, [int]$Status)
    $m = $Method.ToUpperInvariant()
    $b = $Body
    $prop = { param($n) if ($null -ne $b -and $b.PSObject.Properties[$n]) { $b.$n } else { $null } }
    $vmName = { param($id) try { [string](Invoke-SbaDbScalar -Sql 'SELECT name FROM vm WHERE id = @i;' -Params @{ i = [int]$id }) } catch { "machine $id" } }
    $userName = { param($id) try { [string](Invoke-SbaDbScalar -Sql 'SELECT username FROM app_user WHERE id = @i;' -Params @{ i = [int]$id }) } catch { "user $id" } }
    $labName = { param($id) try { [string](Invoke-SbaDbScalar -Sql 'SELECT name FROM lab WHERE id = @i;' -Params @{ i = [int]$id }) } catch { "lab $id" } }
    $ok = ($Status -lt 400)
    $d = { param($a, $t) [pscustomobject]@{ Action = $(if ($ok) { $a } else { $a + ' (refused)' }); Target = $t } }

    switch -Regex ($Path) {
        '^/api/maintenance/log$'        { return $null }
        '^/api/auth/state$'             { return $null }
        '^/api/auth/login$'             { return [pscustomobject]@{ Action = $(if ($ok) { 'Signed in' } else { 'Sign-in failed' }); Target = [string](& $prop 'username') } }
        '^/api/auth/logout$'            { return (& $d 'Signed out' '') }
        '^/api/auth/theme$'             { return $null }
        '^/api/auth/password$'          { return (& $d 'Changed own password' '') }
        '^/api/auth/bootstrap$'         { return (& $d 'Created the first administrator' ([string](& $prop 'username'))) }
        '^/api/users$'                  { return (& $d 'Added user' ('{0} ({1})' -f (& $prop 'username'), (& $prop 'role'))) }
        '^/api/users/(\d+)/password$'   { return (& $d 'Reset password' (& $userName $Matches[1])) }
        '^/api/users/(\d+)$' {
            $u = & $userName $Matches[1]
            if ($m -eq 'DELETE') { return (& $d 'Deleted user' $u) }
            $parts = @()
            if ($null -ne (& $prop 'role'))        { $parts += ('access -> ' + (& $prop 'role')) }
            if ($null -ne (& $prop 'isEnabled'))   { $parts += $(if (& $prop 'isEnabled') { 'sign-in enabled' } else { 'sign-in disabled' }) }
            if ($null -ne (& $prop 'displayName')) { $parts += 'display name' }
            return (& $d ('Changed user: ' + ($parts -join ', ')) $u)
        }
        '^/api/settings$'               { return (& $d 'Changed settings' (($(if ($b) { @($b.PSObject.Properties.Name) } else { @() })) -join ', ')) }
        '^/api/config$'                 { return (& $d 'Changed connections or configuration' '') }
        '^/api/config/secret$'          { return (& $d 'Stored a password' ([string](& $prop 'name'))) }
        '^/api/connections/test$'       { return (& $d 'Tested connections' '') }
        '^/api/inventory/refresh$'      { return (& $d 'Started an inventory refresh' '') }
        '^/api/schedule$' {
            switch ($m) {
                'DELETE' { return (& $d 'Removed the scheduled task' '') }
                'PATCH'  { return (& $d $(if (& $prop 'enabled') { 'Resumed the schedule' } else { 'Paused the schedule' }) '') }
                default  { return (& $d 'Changed the schedule' ('{0} as {1}' -f (& $prop 'timeOfDay'), (& $prop 'runAsUser'))) }
            }
        }
        '^/api/run$'                    { return (& $d 'Started a verification run' '') }
        '^/api/runs/(\d+)/stop$'        { return (& $d 'Stopped a run' ('run ' + $Matches[1])) }
        '^/api/verify$' {
            $ids = @(& $prop 'vmIds')
            $names = @($ids | Select-Object -First 5 | ForEach-Object { & $vmName $_ })
            $more = if ($ids.Count -gt 5) { (' and {0} more' -f ($ids.Count - 5)) } else { '' }
            return (& $d ('Verified {0} now' -f (Format-SbaCount -N $ids.Count -One 'machine')) (($names -join ', ') + $more))
        }
        '^/api/sandboxes$' {
            $ids = @(& $prop 'vmIds')
            $names = @($ids | Select-Object -First 5 | ForEach-Object { & $vmName $_ })
            $more = if ($ids.Count -gt 5) { (' and {0} more' -f ($ids.Count - 5)) } else { '' }
            return (& $d ('Created a sandbox in {0}' -f (& $labName (& $prop 'labId'))) (($names -join ', ') + $more))
        }
        '^/api/sandboxes/(\d+)/stop$'   {
            $sl = $null; try { $sl = [string](Invoke-SbaDbScalar -Sql 'SELECT l.name FROM sandbox s JOIN lab l ON l.id = s.lab_id WHERE s.id = @i;' -Params @{ i = [int]$Matches[1] }) } catch {}
            return (& $d 'Stopped a sandbox' $(if ($sl) { $sl } else { 'sandbox ' + $Matches[1] }))
        }
        '^/api/vms/exclude$' {
            $ids = @(& $prop 'vmIds')
            $names = @($ids | Select-Object -First 5 | ForEach-Object { & $vmName $_ })
            $more = if ($ids.Count -gt 5) { (' and {0} more' -f ($ids.Count - 5)) } else { '' }
            $verb = if (& $prop 'excluded') { "Set to Don't verify:" } else { 'Set to be verified again:' }
            return (& $d ('{0} {1}' -f $verb, (Format-SbaCount -N $ids.Count -One 'machine')) (($names -join ', ') + $more))
        }
        '^/api/vms/frequency$' {
            $ids = @(& $prop 'vmIds')
            $names = @($ids | Select-Object -First 5 | ForEach-Object { & $vmName $_ })
            $more = if ($ids.Count -gt 5) { (' and {0} more' -f ($ids.Count - 5)) } else { '' }
            $fq = [string](& $prop 'frequency')
            if ($fq -eq 'inherit') { return (& $d ('Set test frequency back to its folder and tag rules: {0}' -f (Format-SbaCount -N $ids.Count -One 'machine')) (($names -join ', ') + $more)) }
            $word = switch ($fq) { 'often' { 'More often' } 'paused' { "Don't verify" } default { 'Standard' } }
            return (& $d ('Set test frequency to {0}: {1}' -f $word, (Format-SbaCount -N $ids.Count -One 'machine')) (($names -join ', ') + $more))
        }
        '^/api/vms/(\d+)/exclude$'      { return (& $d $(if (& $prop 'excluded') { "Set machine to Don't verify" } else { 'Set machine to be verified again' }) (& $vmName $Matches[1])) }
        '^/api/vms/(\d+)/tests$'        { if ($Method -eq 'GET') { return $null }; $o = & $prop 'overrides'; $n = $(if ($o) { @($o.PSObject.Properties | Where-Object { $null -ne $_.Value }).Count } else { 0 }); return (& $d $(if ($n) { 'Set machine test settings (' + $n + ')' } else { 'Reset machine test settings to the profile' }) (& $vmName $Matches[1])) }
        '^/api/vms/(\d+)/testvcenter$'  { $w = [string](& $prop 'vcenter'); return (& $d ('Set where it is verified: ' + $(if (-not $w) { 'as the vCenter setting says' } elseif ($w -eq 'own') { 'its own vCenter' } else { 'vCenter ' + $w })) (& $vmName $Matches[1])) }
        '^/api/vms/(\d+)/dependencies$' {
            if ($Method -eq 'GET') { return $null }
            $names = @(@(& $prop 'dependsOn') | Where-Object { $null -ne $_ -and [string]$_ -ne '' } | ForEach-Object { & $vmName $_ })
            return (& $d $(if ($names.Count) { 'Set the machines started with it: ' + ($names -join ', ') } else { 'Cleared the machines started with it' }) (& $vmName $Matches[1]))
        }
        '^/api/vms/(\d+)/role$'         { return (& $d ('Set roles: ' + $(if (& $prop 'role') { [string](& $prop 'role') } else { 'none' })) (& $vmName $Matches[1])) }
        '^/api/labs/(\d+)$' {
            $ln = & $labName $Matches[1]
            if ($null -ne $b -and $b.PSObject.Properties['isEnabled'] -and -not [bool]$b.isEnabled -and $b.PSObject.Properties['disabledReason']) {
                $r = ([string]$b.disabledReason).Trim()
                return (& $d 'Took a lab out of service' $(if ($r) { '{0} ({1})' -f $ln, $r } else { $ln }))
            }
            return (& $d 'Changed lab settings' $ln)
        }
        '^/api/rotation/quota$'         { return (& $d ('Set quota to {0} per run' -f (& $prop 'quota')) '') }
        '^/api/rotation/round$'         { return (& $d 'Started the cycle over: every machine is due again' '') }
        '^/api/rotation/round/undo$'    { return (& $d 'Took back the start over' '') }
        '^/api/alerts$'                 { return (& $d ('Marked alert ' + [string](& $prop 'status')) ([string](& $prop 'key'))) }
        '^/api/smtp$'                   { return (& $d 'Changed e-mail settings' '') }
        '^/api/smtp/import-vbr$'        { return (& $d 'Imported e-mail settings from VBR' '') }
        '^/api/smtp/test$'              { return (& $d 'Sent a test e-mail' '') }
        '^/api/digest/(\d+)/send$'      { return (& $d 'Sent a digest' ('run ' + $Matches[1])) }
        '^/api/maintenance/cleanup$'    { return (& $d $(if (& $prop 'dryRun') { 'Previewed cleanup' } else { 'Ran cleanup' }) '') }
        '^/api/maintenance/export$'     { return (& $d 'Exported a support bundle' '') }
        '^/api/windows$'                { return (& $d 'Added a maintenance window' ('{0} - {1}{2}' -f (Format-SbaDisplayDay ([string](& $prop 'start'))), (Format-SbaDisplayDay ([string](& $prop 'end'))), $(if (& $prop 'reason') { ' (' + (& $prop 'reason') + ')' } else { '' }))) }
        '^/api/windows/(\d+)$' {
            # Described before the delete, while the window can still be read.
            $w = $null; try { $w = @(Invoke-SbaDbQuery -Sql 'SELECT start_date, end_date, reason FROM maintenance_window WHERE id = @i;' -Params @{ i = [int]$Matches[1] })[0] } catch {}
            $t = if ($w) { '{0} - {1}{2}' -f (Format-SbaDisplayDay ([string]$w['start_date'])), (Format-SbaDisplayDay ([string]$w['end_date'])), $(if ($w['reason']) { ' (' + [string]$w['reason'] + ')' } else { '' }) } else { 'window ' + $Matches[1] }
            return (& $d 'Removed a maintenance window' $t)
        }
        '^/api/export/document$'        { return $null }
        # Written by the handler itself, with the job and the machine.
        '^/api/runvm/\d+/joblogs/open$' { return $null }
        '^/api/export/mail$'            { return (& $d 'E-mailed an export' ('{0} to {1}' -f $(if ($b -and $b.doc) { [string]$b.doc.title } else { '?' }), ([string](& $prop 'to')))) }
        '^/api/report/auto$'            { if ($Method -ne 'POST') { return $null }
        $when = ''
        if ($null -ne (& $prop 'sendDay') -or $null -ne (& $prop 'sendTime')) { $when = (' on day {0} at {1}' -f (& $prop 'sendDay'), (& $prop 'sendTime')) }
        return (& $d $(if ([bool](& $prop 'enabled')) { 'Turned on the monthly report e-mail' + $when } else { 'Turned off the monthly report e-mail' }) (([string](& $prop 'recipients')) -replace '[,;\s]+', ', ').Trim(', ')) }
        '^/api/report/compliance/send$' { return (& $d 'Sent the compliance report' ([string](& $prop 'month'))) }
    }
    return (& $d ('{0} {1}' -f $m, $Path) '')
}

function Get-SbaAuditPage {
    <#
    .SYNOPSIS
        One page of the audit log, newest first, with the total and the users seen.
    #>
    [CmdletBinding()]
    param(
        [int]$Page = 1, [int]$Size = 50,
        [string]$User, [string]$Search, [string]$From, [string]$To
    )
    if ($Page -lt 1) { $Page = 1 }
    if ($Size -lt 1) { $Size = 50 }
    if ($Size -gt 100000) { $Size = 100000 }
    $w = New-Object System.Collections.Generic.List[string]; $p = @{}
    if ($User)   { [void]$w.Add('username = @u'); $p['u'] = $User }
    if ($Search) { [void]$w.Add('(action LIKE @q OR target LIKE @q OR username LIKE @q)'); $p['q'] = '%' + $Search.Trim() + '%' }
    if ($From -match '^\d{4}-\d{2}-\d{2}$') { [void]$w.Add('at_utc >= @f'); $p['f'] = $From }
    if ($To   -match '^\d{4}-\d{2}-\d{2}$') { [void]$w.Add('at_utc < @t');  $p['t'] = ([datetime]::ParseExact($To, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).AddDays(1).ToString('yyyy-MM-dd') }
    $where = if ($w.Count) { 'WHERE ' + ($w -join ' AND ') } else { '' }
    $total = [int](Invoke-SbaDbScalar -Sql "SELECT COUNT(*) FROM audit_log $where;" -Params $p)
    $p['lim'] = $Size; $p['off'] = ($Page - 1) * $Size
    $rows = @(Invoke-SbaDbQuery -Sql "SELECT id, at_utc, username, action, target, status, detail, remote FROM audit_log $where ORDER BY at_utc DESC, id DESC LIMIT @lim OFFSET @off;" -Params $p)
    $users = @(Invoke-SbaDbQuery -Sql 'SELECT DISTINCT username FROM audit_log WHERE username IS NOT NULL AND username <> '''' ORDER BY username;' | ForEach-Object { [string]$_['username'] })
    return [pscustomobject]@{ total = $total; page = $Page; size = $Size; rows = $rows; users = $users }
}

# endregion

# region Maintenance windows ---------------------------------------------------

function Test-SbaIsoDay {
    param([string]$Day)
    $d = [datetime]::MinValue
    return ($Day -match '^\d{4}-\d{2}-\d{2}$' -and
            [datetime]::TryParseExact($Day, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d))
}

function Get-SbaMaintenanceWindows {
    <#
    .SYNOPSIS
        Maintenance windows, soonest first. Past ones only with -IncludePast.
    #>
    [CmdletBinding()]
    param([switch]$IncludePast)
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $sql = if ($IncludePast) { 'SELECT * FROM maintenance_window ORDER BY start_date DESC, id DESC LIMIT 200;' }
           else { 'SELECT * FROM maintenance_window WHERE end_date >= @d ORDER BY start_date, id;' }
    return @(Invoke-SbaDbQuery -Sql $sql -Params @{ d = $today })
}

function Add-SbaMaintenanceWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Start,
        [Parameter(Mandatory)][string]$End,
        [string]$Reason,
        [string]$By
    )
    if (-not (Test-SbaIsoDay $Start) -or -not (Test-SbaIsoDay $End)) { throw 'Dates must be given as yyyy-MM-dd.' }
    if ($End -lt $Start) { throw 'The window ends before it starts.' }
    if ($End -lt (Get-Date).ToString('yyyy-MM-dd')) { throw 'That window is entirely in the past.' }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $len = ([datetime]::ParseExact($End, 'yyyy-MM-dd', $inv) - [datetime]::ParseExact($Start, 'yyyy-MM-dd', $inv)).TotalDays + 1
    if ($len -gt 366) { throw 'A window can be at most a year long. Nothing would be verified for all of it.' }
    if ($Reason -and $Reason.Trim().Length -gt 200) { throw 'Keep the reason under 200 characters.' }

    # Windows may touch but not overlap. Two windows over the same days have
    # no single answer to "why was nothing verified on the 14th", removing one
    # would leave the other silently in force, and the report would list the
    # same night twice.
    $clash = @(Invoke-SbaDbQuery -Sql 'SELECT start_date, end_date, reason FROM maintenance_window WHERE start_date <= @e AND end_date >= @s ORDER BY start_date LIMIT 1;' `
                    -Params @{ s = $Start; e = $End })
    if ($clash.Count) {
        $c = $clash[0]
        $span = if ([string]$c['start_date'] -eq [string]$c['end_date']) { Format-SbaDisplayDay ([string]$c['start_date']) }
                else { '{0} - {1}' -f (Format-SbaDisplayDay ([string]$c['start_date'])), (Format-SbaDisplayDay ([string]$c['end_date'])) }
        throw ('These dates overlap the window {0}{1}. Remove that window first, or choose days outside it.' -f `
            $span, $(if ($c['reason'] -and $c['reason'] -isnot [DBNull]) { ' (' + [string]$c['reason'] + ')' } else { '' }))
    }
    [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO maintenance_window (start_date, end_date, reason, created_by, created_utc) VALUES (@s, @e, @r, @b, @c);
'@ -Params @{ s = $Start; e = $End; r = $(if ($Reason) { $Reason.Trim() } else { $null }); b = $By; c = [DateTime]::UtcNow.ToString('o') })
    return (Get-SbaMaintenanceWindows)
}

function Remove-SbaMaintenanceWindow {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Id)
    [void](Invoke-SbaDbNonQuery -Sql 'DELETE FROM maintenance_window WHERE id = @i;' -Params @{ i = $Id })
    return (Get-SbaMaintenanceWindows)
}

function Get-SbaMaintenanceWindowFor {
    <#
    .SYNOPSIS
        The maintenance window covering a date, or $null.
    #>
    [CmdletBinding()]
    param([datetime]$Date = (Get-Date).Date)
    $d = $Date.ToString('yyyy-MM-dd')
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM maintenance_window WHERE start_date <= @d AND end_date >= @d ORDER BY end_date DESC LIMIT 1;' -Params @{ d = $d })
    if ($rows.Count) { return $rows[0] }
    return $null
}

function Get-SbaMaintenanceDayCount {
    <#
    .SYNOPSIS
        How many days between two dates (inclusive) fall inside a window.
    .DESCRIPTION
        Used by the quota recommendation: nights on which nothing may run are
        not nights the sweep can count on.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][datetime]$From, [Parameter(Mandatory)][datetime]$To)
    $f = $From.Date; $t = $To.Date
    if ($t -lt $f) { return 0 }
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT start_date, end_date FROM maintenance_window WHERE end_date >= @f AND start_date <= @t;' `
                -Params @{ f = $f.ToString('yyyy-MM-dd'); t = $t.ToString('yyyy-MM-dd') })
    if (-not $rows.Count) { return 0 }
    $days = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($r in $rows) {
        $s = [datetime]::ParseExact([string]$r['start_date'], 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        $e = [datetime]::ParseExact([string]$r['end_date'], 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        if ($s -lt $f) { $s = $f }; if ($e -gt $t) { $e = $t }
        for ($x = $s; $x -le $e; $x = $x.AddDays(1)) { [void]$days.Add($x.ToString('yyyy-MM-dd')) }
    }
    return $days.Count
}

# endregion

# region Trends ----------------------------------------------------------------

# "Proven" means one thing everywhere: a machine that is eligible now and had
# at least one passing verification (Success or Warning) in the period. The
# trends and the report used to disagree for the same month -- 100% and 88% --
# because one counted any machine that ever passed, including ones that have
# since left the estate, and the other only machines whose LAST verdict passed.
function Get-SbaEligibleVmIdSet {
    $set = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($r in @(Invoke-SbaDbQuery -Sql 'SELECT id FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0;')) { [void]$set.Add([int]$r['id']) }
    return , $set
}

# "1st", "2nd", "3rd", "11th", "21st": a day of the month as the report writes it.
function Format-SbaOrdinalDay {
    param([int]$N)
    $t = $(if ($N % 100 -in 11, 12, 13) { 'th' } else { switch ($N % 10) { 1 { 'st' } 2 { 'nd' } 3 { 'rd' } default { 'th' } } })
    return "$N$t"
}

function Get-SbaOftenIntro {
    # The report's line above its More often machines (HTML; the deck decodes it).
    param([int]$Count, [string[]]$Ranges)
    $who = $(if ($Count -eq 1) { '1 machine is' } else { '{0} machines are' -f $Count })
    if (-not @($Ranges).Count) { return ('{0} verified More often. No part of the cycle has ended yet this month, so for now each needs one pass in the month.' -f $who) }
    return ('{0} verified More often: each had to pass once in every part of the cycle that ended this month ({1}).' -f $who, (@($Ranges) -join ', '))
}

function Get-SbaMonthCycleParts {
    <#
    .SYNOPSIS
        The parts of the tool's own cycles that ended in a calendar month
        (24/11/2026): the periods in which a More often machine had to pass.
    .DESCRIPTION
        The report used to cut the month itself in halves (1st-15th,
        16th-end) while the tool cuts its cycles, and the two disagreed
        whenever a cycle was not the calendar month (a rolling window): a
        machine on time for the tool could read "No pass in the 1st-15th".
        Now each cycle is cut as the tool cuts it (Get-SbaCycleParts with the
        cycle's own often_times, Get-SbaPartOffsets), and a part counts for
        the month it ends in.

        A cycle ends where the next one begins (a Start over or a change of
        window opens a new cycle while the old one's dates still run on). A
        part the next cycle cut short is not required: nobody can have
        missed a period that never got to finish, as in the pool (PrevFull).
        A part still running today is not required either: it is not due
        yet. A part that began in the month before counts whole, so a pass
        on the 28th of last month proves a part that ended on the 3rd.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][datetime]$Start, [datetime]$Today = (Get-Date).Date)
    $s = $Start.Date; $e = $s.AddMonths(1).AddDays(-1)
    $cycles = @(Invoke-SbaDbQuery -Sql 'SELECT id, period_start, period_end, often_times FROM cycle ORDER BY period_start, id;')
    $out = New-Object System.Collections.Generic.List[object]
    $times = 0
    for ($i = 0; $i -lt $cycles.Count; $i++) {
        $c = $cycles[$i]
        $cs = ([datetime]$c['period_start']).Date; $ce = ([datetime]$c['period_end']).Date
        # Where it really ended: the day before a later cycle began.
        $eff = $ce
        for ($j = $i + 1; $j -lt $cycles.Count; $j++) {
            $ns = ([datetime]$cycles[$j]['period_start']).Date
            if ($ns -gt $cs) { if ($ns.AddDays(-1) -lt $eff) { $eff = $ns.AddDays(-1) }; break }
        }
        if ($eff -lt $s.AddDays(-62) -or $cs -gt $e) { continue }
        $n = $(if ($c['often_times'] -is [DBNull] -or $null -eq $c['often_times']) { Get-SbaOftenTimes } else { [int]$c['often_times'] })
        # The More often times of the cycle in force at the month's end, for the label.
        if ($cs -le $e -and $eff -ge $s) { $times = $n }
        $days = [int]($ce - $cs).TotalDays + 1
        $parts = Get-SbaCycleParts -Days $days -Times $n
        if ($parts -lt 2) { continue }
        $offs = @(Get-SbaPartOffsets -Days $days -Parts $parts)
        for ($k = 0; $k -lt $parts; $k++) {
            $ps = $cs.AddDays($offs[$k])
            $pe = $(if ($k -lt $parts - 1) { $cs.AddDays($offs[$k + 1] - 1) } else { $ce })
            if ($pe -gt $eff) { continue }                 # cut short by the next cycle
            if ($pe -lt $s -or $pe -gt $e) { continue }    # ends in another month
            if ($pe -ge $Today) { continue }               # not due yet
            $out.Add([pscustomobject]@{ Start = $ps; End = $pe; CycleId = [int]$c['id'] })
        }
    }
    return [pscustomobject]@{ Parts = @($out | Sort-Object End, Start); Times = $(if ($times) { $times } else { Get-SbaOftenTimes }) }
}

function Get-SbaMonthOnTime {
    <#
    .SYNOPSIS
        For one calendar month: which machines in rotation were due in it and
        which of those were proven in time, by their test frequency.
    .DESCRIPTION
        The report's coverage since the test frequencies, in one place.
        "Proven" is a pass (Success or Warning), as the report has always
        counted it.

          Standard     in time with a pass in the month.
          More often   in time with a pass in each part of the tool's cycles
                       that ended in the month (Get-SbaMonthCycleParts,
                       24/11/2026). With no part ended yet, a pass in the
                       month, as Standard.

        A machine's frequency is the one it had when the month's runs drew
        it (run_vm.test_frequency, from 23/11/2026), its latest in the month;
        a machine with no such run is judged by its frequency today, and in
        a month that ended before frequencies were first recorded, as
        Standard (How often did not exist before 1.8.0).

        With every machine Standard, Due is the eligible estate and Ok the
        machines proven in the month: exactly the coverage of before.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][datetime]$Start, [datetime]$Today = (Get-Date).Date)
    $s = $Start.Date; $e = $s.AddMonths(1).AddDays(-1)
    $f = 'yyyy-MM-dd'
    $mp = Get-SbaMonthCycleParts -Start $s -Today $Today
    $plist = @($mp.Parts); $parts = $plist.Count
    $from = $s
    foreach ($pp in $plist) { if ($pp.Start -lt $from) { $from = $pp.Start } }
    $passM = New-Object 'System.Collections.Generic.HashSet[int]'
    $passP = @{}   # vm id -> set of part numbers (1..parts) with a pass
    # Every pass and failure's day in the month, for the report's More often
    # sentences: vm id -> @{ Pass = days; Fail = days }.
    $daysOf = @{}
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.vm_id, r.run_date, rv.result FROM run_vm rv JOIN run r ON r.id = rv.run_id
WHERE  rv.result IN ('Success','Warning','Failed') AND r.run_date >= @s AND r.run_date <= @e
ORDER  BY r.run_date;
'@ -Params @{ s = $from.ToString($f); e = $e.ToString($f) })) {
        $id = [int]$r['vm_id']; $d = [string]$r['run_date']; $dt = [datetime]$d
        $failed = ([string]$r['result'] -eq 'Failed')
        if ($dt -ge $s) {
            if (-not $daysOf.ContainsKey($id)) { $daysOf[$id] = @{ Pass = New-Object System.Collections.Generic.List[string]; Fail = New-Object System.Collections.Generic.List[string] } }
            if ($failed) { if (-not $daysOf[$id].Fail.Contains($d)) { $daysOf[$id].Fail.Add($d) } }
            else { if (-not $daysOf[$id].Pass.Contains($d)) { $daysOf[$id].Pass.Add($d) }; [void]$passM.Add($id) }
        }
        if ($failed) { continue }
        for ($i = 0; $i -lt $parts; $i++) {
            if ($dt -ge $plist[$i].Start -and $dt -le $plist[$i].End) {
                if (-not $passP.ContainsKey($id)) { $passP[$id] = New-Object 'System.Collections.Generic.HashSet[int]' }
                [void]$passP[$id].Add($i + 1)
            }
        }
    }
    # The frequency each machine had when this month's runs drew it.
    $histFreq = @{}
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.vm_id, rv.test_frequency FROM run_vm rv JOIN run r ON r.id = rv.run_id
WHERE  rv.test_frequency IS NOT NULL AND r.run_date >= @s AND r.run_date <= @e
ORDER  BY r.run_date, rv.id;
'@ -Params @{ s = $s.ToString($f); e = $e.ToString($f) })) { $histFreq[[int]$r['vm_id']] = [string]$r['test_frequency'] }
    # A month that ended before the frequencies were first recorded was
    # verified with every machine Standard: How often did not exist before
    # 1.8.0, so today's More often must not be held against it.
    $firstRec = Invoke-SbaDbScalar -Sql 'SELECT MIN(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE rv.test_frequency IS NOT NULL;'
    $beforeRec = (-not $firstRec -or $firstRec -is [DBNull] -or [string]$firstRec -gt $e.ToString($f))

    $due = New-Object 'System.Collections.Generic.HashSet[int]'; $ok = New-Object 'System.Collections.Generic.HashSet[int]'
    # For the report's "Not proven" list: each machine's frequency, and for a
    # More often one not in time, the parts it was proven in.
    $freqOf = @{}; $partsOf = @{}
    $often = New-Object System.Collections.Generic.List[object]
    $by = [ordered]@{ often = @{ Due = 0; Ok = 0 }; normal = @{ Due = 0; Ok = 0 } }
    foreach ($r in @(Invoke-SbaDbQuery -Sql "SELECT id, name, CASE WHEN test_frequency = 'often' THEN 'often' ELSE 'normal' END AS f FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0 ORDER BY name COLLATE NOCASE;")) {
        $id = [int]$r['id']
        $k = [string]$r['f']
        if ($histFreq.ContainsKey($id)) { $k = $(if ($histFreq[$id] -eq 'often') { 'often' } else { 'normal' }) }
        elseif ($beforeRec) { $k = 'normal' }
        # @(), not $(): a subexpression turns an empty list into $null.
        $got = @(if ($passP.ContainsKey($id)) { $passP[$id] })
        $isOk = $(if ($k -eq 'often' -and $parts) { $got.Count -ge $parts } else { $passM.Contains($id) })
        [void]$due.Add($id); $by[$k].Due++; $freqOf[$id] = $k
        if ($k -eq 'often' -and -not $isOk) { $partsOf[$id] = @($got | Sort-Object) }
        if ($isOk) { [void]$ok.Add($id); $by[$k].Ok++ }
        if ($k -eq 'often') {
            $dd = $daysOf[$id]
            $often.Add([pscustomobject]@{ Id = $id; Name = [string]$r['name']; Ok = [bool]$isOk; Got = @($got | Sort-Object)
                Pass = @(if ($dd) { $dd.Pass }); Fail = @(if ($dd) { $dd.Fail }) })
        }
    }
    # Each part as "17/11–26/11".
    $ranges = @($plist | ForEach-Object { '{0}&ndash;{1}' -f $_.Start.ToString('dd/MM'), $_.End.ToString('dd/MM') })
    return [pscustomobject]@{
        Due = $due; Ok = $ok; ByFrequency = $by; Parts = $parts; Ranges = $ranges; Times = [int]$mp.Times
        FreqOf = $freqOf; PartsOf = $partsOf; Often = $often.ToArray()
        Mixed = ($by.often.Due -gt 0)
    }
}

function Get-SbaTrends {
    <#
    .SYNOPSIS
        Month by month: runs, verifications, results, machines proven, and how
        old the proven restore points were.
    .DESCRIPTION
        "Machines proven" is distinct machines with at least one passing
        verification (Success or Warning) that month; coverage divides it by
        today's eligible estate, since the eligible count at the time was not
        recorded -- stated as such on the page.
    #>
    [CmdletBinding()]
    param([ValidateRange(1, 60)][int]$Months = 12, [ValidatePattern('^\d{4}-(0[1-9]|1[0-2])$')][string]$EndMonth)
    $endFirst = if ($EndMonth) { [datetime]::ParseExact($EndMonth + '-01', 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } else { (Get-Date -Day 1).Date }
    $start = $endFirst.AddMonths(-($Months - 1))
    $from = $start.ToString('yyyy-MM-dd')
    $until = $endFirst.AddMonths(1).ToString('yyyy-MM-dd')
    $rows = @(Invoke-SbaDbQuery -Sql @'
SELECT substr(r.run_date, 1, 7) AS month, rv.vm_id, rv.result, rv.restore_point_utc, rv.ended_utc, r.id AS run_id
FROM   run_vm rv JOIN run r ON r.id = rv.run_id
WHERE  r.run_date >= @f AND r.run_date < @u;
'@ -Params @{ f = $from; u = $until })
    $eligible = Get-SbaEligibleVmIdSet
    $universe = $eligible.Count
    # The estate each month is rebuilt from when each machine was first and last
    # seen (the size at the time was not recorded): a machine counts in a month
    # if it had been seen by the month's end and was still there, or last seen,
    # on or after its start. Infrastructure machines (vCLS, lab proxies), machines
    # excluded from verification, and machines that never had a restore point are out,
    # so the figure matches the eligible estate the report counts today.
    $seen = @(Invoke-SbaDbQuery -Sql 'SELECT first_seen_utc AS f, last_seen_utc AS l, is_present AS p FROM vm WHERE COALESCE(is_infrastructure, 0) = 0 AND COALESCE(is_excluded, 0) = 0 AND (COALESCE(restore_points, 0) > 0 OR latest_rp_utc IS NOT NULL);' | ForEach-Object {
        $f = $null; $l = $null
        try { if ($_['f']) { $f = ([datetime]$_['f']).ToLocalTime() } } catch {}
        try { if ($_['l']) { $l = ([datetime]$_['l']).ToLocalTime() } } catch {}
        [pscustomobject]@{ First = $f; Last = $l; Present = ([int]$_['p'] -eq 1) }
    })
    $firstAny = @($seen | Where-Object { $null -ne $_.First } | Sort-Object First | Select-Object -First 1)
    $out = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $Months; $i++) {
        $mk = $start.AddMonths($i).ToString('yyyy-MM')
        $mStart = $start.AddMonths($i); $mEnd = $mStart.AddMonths(1)
        $estate = $null
        if ($firstAny.Count -and $firstAny[0].First -lt $mEnd) {
            $estate = @($seen | Where-Object { ($null -eq $_.First -or $_.First -lt $mEnd) -and ($_.Present -or ($null -ne $_.Last -and $_.Last -ge $mStart)) }).Count
        }
        $mrows = @($rows | Where-Object { $_['month'] -eq $mk })
        $real = @($mrows | Where-Object { $_['result'] -in @('Success', 'Warning', 'Failed') })
        $passedVms = @($real | Where-Object { $_['result'] -in @('Success', 'Warning') -and $eligible.Contains([int]$_['vm_id']) } |
                       ForEach-Object { [int]$_['vm_id'] } | Select-Object -Unique)
        $ages = @($real | Where-Object { $_['restore_point_utc'] -and $_['ended_utc'] } | ForEach-Object {
            try { (([datetime]$_['ended_utc']) - ([datetime]$_['restore_point_utc'])).TotalHours } catch { $null }
        } | Where-Object { $null -ne $_ -and $_ -ge 0 } | Sort-Object)
        $median = if ($ages.Count) { [Math]::Round($ages[[int][Math]::Floor(($ages.Count - 1) / 2)], 1) } else { $null }
        $verifiedVms = @($real | ForEach-Object { [int]$_['vm_id'] } | Select-Object -Unique).Count
        $pass = @($real | Where-Object { $_['result'] -eq 'Success' }).Count
        $warn = @($real | Where-Object { $_['result'] -eq 'Warning' }).Count
        $fail = @($real | Where-Object { $_['result'] -eq 'Failed' }).Count
        [void]$out.Add([pscustomobject]@{
            Month          = $mk
            Runs           = @($mrows | ForEach-Object { $_['run_id'] } | Select-Object -Unique).Count
            Verifications  = $real.Count
            Passed         = $pass
            Warned         = $warn
            Failed         = $fail
            Skipped        = ($mrows.Count - $real.Count)
            PassRatePct    = $(if ($real.Count) { [Math]::Round(($pass + $warn) * 100.0 / $real.Count, 1) } else { $null })
            MachinesProven = $passedVms.Count
            MachinesVerified = $verifiedVms
            Estate         = $estate
            # In time against each machine's frequency (Get-SbaMonthOnTime):
            # with every machine Normal, the passed share of today's estate.
            CoveragePct    = $(try { $ot = Get-SbaMonthOnTime -Start $mStart
                                     if ($ot.Due.Count -gt 0) { [Math]::Min(100, [Math]::Round($ot.Ok.Count * 100.0 / $ot.Due.Count, 1)) } else { $null } }
                               catch { if ($universe -gt 0) { [Math]::Min(100, [Math]::Round($passedVms.Count * 100.0 / $universe, 1)) } else { $null } })
            MedianRpAgeH   = $median
        })
    }

    # Machines that have gone longest without proof: eligible, and either
    # never passed or last passed longest ago.
    $overdue = @(Invoke-SbaDbQuery -Sql @'
SELECT v.id, v.name, v.vcenter, v.backup_job_name,
       (SELECT MAX(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id
        WHERE rv.vm_id = v.id AND rv.result IN ('Success','Warning')) AS last_proven
FROM   vm v
WHERE  v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0
ORDER  BY (last_proven IS NOT NULL), last_proven, v.name COLLATE NOCASE
LIMIT  15;
'@)
    return [pscustomobject]@{ Months = $out.ToArray(); Universe = $universe; Overdue = $overdue }
}

# endregion

# region Compliance report -----------------------------------------------------

function Get-SbaTrendChartHtml {
    <#
    .SYNOPSIS
        The last months at a glance: how many machines there were, how many were
        verified, and what share of the verifications passed. An inline SVG and
        four figures, for the monthly report (page, PDF and slides share it).
    .DESCRIPTION
        Bars: the estate (outlined) with the machines verified that month drawn
        into it. Line: the pass rate, against the right-hand scale. Every number
        is also in the hover text. The size of the estate in earlier months is
        rebuilt from when each machine was first and last seen; the note under
        the chart says so.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Trends)
    $P = Get-SbaDocPalette
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $num = { param($n) ([double]$n).ToString('0.##', $inv) }
    $months = @($Trends.Months)
    $n = $months.Count
    if (-not $n) { return '' }
    $W = 920; $H = 276; $L = 46; $R = 44; $T = 44; $B = 48
    $pw = $W - $L - $R; $ph = $H - $T - $B; $slot = $pw / $n; $bw = [Math]::Min(46, $slot * 0.62)
    $top = 0
    foreach ($m in $months) { $e = if ($null -ne $m.Estate) { [int]$m.Estate } else { 0 }; $top = [Math]::Max([Math]::Max($top, $e), [int]$m.MachinesVerified) }
    $want = [Math]::Max(5, $top * 1.4)   # bars stay below the band the pass-rate dots live in
    $mag = [Math]::Pow(10, [Math]::Floor([Math]::Log10($want)))
    $nice = $mag; foreach ($k in 1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10) { if ($mag * $k -ge $want) { $nice = $mag * $k; break } }
    $yM = { param($v) $T + $ph - ([double]$v / $nice) * $ph }
    $yP = { param($v) $T + $ph - ([double]$v / 100) * $ph }
    $svg = New-Object System.Text.StringBuilder
    [void]$svg.Append(('<svg viewBox="0 0 {0} {1}" width="100%" role="img" aria-label="Machines, tested machines and pass rate by month" style="display:block;max-width:100%;font-family:{2}">' -f $W, $H, $P.font))
    # grid and the two scales
    foreach ($g in 0, 0.5, 1) {
        $y = & $yM ($nice * $g)
        [void]$svg.Append(('<line x1="{0}" x2="{1}" y1="{2}" y2="{2}" stroke="{3}" stroke-width="{4}"{5}/>' -f $L, ($W - $R), (& $num $y), $(if ($g -eq 0) { $P.ink } else { $P.line }), $(if ($g -eq 0) { 1.2 } else { 1 }), $(if ($g -eq 0) { '' } else { ' stroke-dasharray="3 4"' })))
        [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="end" font-size="9.5" fill="{2}">{3}</text>' -f ($L - 8), (& $num ($y + 3.5)), $P.muted, (& $num ($nice * $g))))
        [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="start" font-size="9.5" fill="{2}">{3}%</text>' -f ($W - $R + 8), (& $num ($y + 3.5)), $P.muted, (& $num (100 * $g))))
    }
    # bars
    $dots = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $n; $i++) {
        $m = $months[$i]
        $cx = $L + $slot * ($i + 0.5); $x0 = $cx - $bw / 2
        $est = $m.Estate; $ver = [int]$m.MachinesVerified
        $label = [datetime]::ParseExact($m.Month + '-01', 'yyyy-MM-dd', $inv)
        $tip = '{0}: {1} machines, {2} tested{3}, {4}, {5}.' -f $label.ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-GB')),
            $(if ($null -ne $est) { $est } else { 'unknown number of' }), $ver,
            $(if ($null -ne $est -and $est -gt 0) { ' ({0}%)' -f [Math]::Round(100.0 * $ver / $est) } else { '' }),
            $(if ($null -ne $m.PassRatePct) { 'pass rate {0}%' -f (& $num $m.PassRatePct) } else { 'no verifications' }),
            ('{0} {1}' -f $m.Runs, $(if ($m.Runs -eq 1) { 'run' } else { 'runs' }))
        [void]$svg.Append('<g><title>' + (& $enc $tip) + '</title>')
        [void]$svg.Append(('<rect x="{0}" y="{1}" width="{2}" height="{3}" fill="transparent"/>' -f (& $num ($cx - $slot / 2)), $T, (& $num $slot), $ph))
        if ($null -ne $est -and $est -gt 0) {
            $ye = & $yM $est
            [void]$svg.Append(('<rect x="{0}" y="{1}" width="{2}" height="{3}" fill="{4}" stroke="{5}" stroke-width="1"/>' -f (& $num $x0), (& $num $ye), (& $num $bw), (& $num ($T + $ph - $ye)), $P.idleBg, $P.faint))
            [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="middle" font-size="9.5" fill="{2}">{3}</text>' -f (& $num $cx), (& $num ($ye - 5)), $P.muted, $est))
        }
        if ($ver -gt 0) {
            $yv = & $yM $ver
            [void]$svg.Append(('<rect x="{0}" y="{1}" width="{2}" height="{3}" fill="{4}"/>' -f (& $num ($x0 + $bw * 0.18)), (& $num $yv), (& $num ($bw * 0.64)), (& $num ($T + $ph - $yv)), $P.green))
            if (($T + $ph - $yv) -ge 15) { [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="middle" font-size="9.5" font-weight="700" fill="#fff">{2}</text>' -f (& $num $cx), (& $num ($T + $ph - 5)), $ver)) }
        }
        [void]$svg.Append('</g>')
        # month label: the month, and the year under January and under the first month
        [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="middle" font-size="10" fill="{2}" font-weight="600">{3}</text>' -f (& $num $cx), ($H - 28), $P.ink, $label.ToString('MMM', [Globalization.CultureInfo]::GetCultureInfo('en-GB'))))
        if ($label.Month -eq 1 -or $i -eq 0) { [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="middle" font-size="9" fill="{2}">{3}</text>' -f (& $num $cx), ($H - 16), $P.muted, $label.Year)) }
        if ($null -ne $m.PassRatePct) { [void]$dots.Add([pscustomobject]@{ I = $i; X = $cx; V = [double]$m.PassRatePct }) }
    }
    # the pass-rate line, broken where a month has no verifications
    $seg = New-Object System.Collections.Generic.List[string]
    $prev = -2
    foreach ($d in $dots) {
        $pt = '{0},{1}' -f (& $num $d.X), (& $num (& $yP $d.V))
        if ($d.I -eq $prev + 1 -and $seg.Count) { $seg[$seg.Count - 1] += ' ' + $pt } else { [void]$seg.Add($pt) }
        $prev = $d.I
    }
    foreach ($sg in $seg) { if ($sg -match ' ') { [void]$svg.Append(('<polyline points="{0}" fill="none" stroke="{1}" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>' -f $sg, $P.ink)) } }
    foreach ($d in $dots) {
        $col = if ($d.V -ge 95) { $P.green } elseif ($d.V -ge 75) { $P.chartWarn } else { $P.crit }
        $y = & $yP $d.V
        [void]$svg.Append(('<circle cx="{0}" cy="{1}" r="4.2" fill="#fff" stroke="{2}" stroke-width="2.4"/>' -f (& $num $d.X), (& $num $y), $col))
        [void]$svg.Append(('<text x="{0}" y="{1}" text-anchor="middle" font-size="9.5" font-weight="700" fill="{2}">{3}%</text>' -f (& $num $d.X), (& $num ($y - 9)), $P.ink, (& $num ([Math]::Round($d.V)))))
    }
    # legend
    $lx = $L
    [void]$svg.Append(('<rect x="{0}" y="14" width="12" height="10" fill="{1}" stroke="{2}"/><text x="{3}" y="23" font-size="10" fill="{4}">Machines in the estate</text>' -f $lx, $P.idleBg, $P.faint, ($lx + 18), $P.ink))
    $lx += 150
    [void]$svg.Append(('<rect x="{0}" y="14" width="12" height="10" fill="{1}"/><text x="{2}" y="23" font-size="10" fill="{3}">Machines tested</text>' -f $lx, $P.green, ($lx + 18), $P.ink))
    $lx += 124
    [void]$svg.Append(('<line x1="{0}" x2="{1}" y1="19" y2="19" stroke="{2}" stroke-width="2"/><circle cx="{3}" cy="19" r="3.6" fill="#fff" stroke="{4}" stroke-width="2.2"/><text x="{5}" y="23" font-size="10" fill="{6}">Pass rate (right scale)</text>' -f $lx, ($lx + 22), $P.ink, ($lx + 11), $P.green, ($lx + 30), $P.ink))
    [void]$svg.Append('</svg>')

    # four figures under it
    $with = @($months | Where-Object { $_.Verifications -gt 0 })
    $verifs = 0; $passed = 0; foreach ($m in $with) { $verifs += [int]$m.Verifications; $passed += [int]$m.Passed + [int]$m.Warned }
    $shares = @($months | Where-Object { $null -ne $_.Estate -and $_.Estate -gt 0 -and $_.MachinesVerified -gt 0 } | ForEach-Object { 100.0 * $_.MachinesVerified / $_.Estate })
    $avgShare = if ($shares.Count) { [Math]::Round((($shares | Measure-Object -Average).Average), 0) } else { $null }
    $last = $months[$n - 1]
    $estNow = $last.Estate
    $tile = { param($label, $value, $sub) ('<div class="tt"><span>{0}</span><b>{1}</b><i>{2}</i></div>' -f $label, $value, $sub) }
    $tiles = (& $tile 'Machines now' $(if ($null -ne $estNow) { $estNow } else { '&ndash;' }) 'in the estate') +
             (& $tile 'Tested in a month' $(if ($null -ne $avgShare) { "$avgShare%" } else { '&ndash;' }) 'of the estate, on average') +
             (& $tile 'Pass rate' $(if ($verifs) { ('{0}%' -f [Math]::Round(100.0 * $passed / $verifs)) } else { '&ndash;' }) ('over {0:N0} verifications' -f $verifs)) +
             (& $tile 'Months with verifications' ('{0} of {1}' -f $with.Count, $n) 'in this period')
    $note = 'Earlier months count each machine from when it was first seen until it was last seen; the size of the estate at the time was not recorded.'
    return ('<div class="trend">' + $svg.ToString() + '</div><div class="tts">' + $tiles + '</div><p class="note" style="margin-top:8px">' + (& $enc $note) + '</p>')
}

function Get-SbaComplianceData {
    <#
    .SYNOPSIS
        Everything the monthly compliance report states, for one month.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^\d{4}-\d{2}$')][string]$Month)
    $start = [datetime]::ParseExact($Month + '-01', 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    $end = $start.AddMonths(1).AddDays(-1)
    $p = @{ f = $start.ToString('yyyy-MM-dd'); t = $end.ToString('yyyy-MM-dd') }

    $runs = @(Invoke-SbaDbQuery -Sql "SELECT * FROM run WHERE run_date >= @f AND run_date <= @t AND status <> 'planned' ORDER BY run_date, id;" -Params $p)
    $ver = @(Invoke-SbaDbQuery -Sql @'
SELECT rv.vm_id, v.name, v.vcenter, v.moref, COALESCE(rv.backup_job_name, v.backup_job_name) AS job, r.run_date, rv.result,
       rv.restore_point_utc, rv.ended_utc, rv.error_message, l.name AS lab_name, rv.id AS run_vm_id, rv.screen_file,
       rv.heartbeat, rv.ping, rv.test_script, rv.validation, rv.virus_scan, rv.yara_scan
FROM   run_vm rv JOIN run r ON r.id = rv.run_id JOIN vm v ON v.id = rv.vm_id
LEFT JOIN lab l ON l.id = rv.lab_id
WHERE  r.run_date >= @f AND r.run_date <= @t AND rv.result IN ('Success','Warning','Failed')
ORDER  BY r.run_date, rv.id;
'@ -Params $p)

    # Latest verdict per machine in the month.
    $byVm = [ordered]@{}
    foreach ($v in $ver) { $byVm[[string]$v['vm_id']] = $v }
    $counts = @{}; foreach ($v in $ver) { $k = [string]$v['vm_id']; $counts[$k] = 1 + [int](Get-SbaOrElse $counts[$k] 0) }
    $machines = @(foreach ($k in $byVm.Keys) {
        $v = $byVm[$k]
        $age = $null
        try { if ($v['restore_point_utc'] -and $v['ended_utc']) { $age = [Math]::Round((([datetime]$v['ended_utc']) - ([datetime]$v['restore_point_utc'])).TotalHours, 1) } } catch {}
        [pscustomobject]@{
            Name = [string]$v['name']; VCenter = [string]$v['vcenter']; Job = [string]$v['job']
            LastVerified = [string]$v['run_date']; Result = [string]$v['result']
            RestorePointUtc = $v['restore_point_utc']; RpAgeHours = $age; Times = $counts[$k]
        }
    })
    $machines = @($machines | Sort-Object Name)
    $eligible = Get-SbaEligibleVmIdSet
    # Coverage is the machines DUE this month that were proven in time
    # (Get-SbaMonthOnTime, 22/11/2026). With every machine Normal, due is the
    # eligible estate and in time is proven this month, as it always was.
    $ot = Get-SbaMonthOnTime -Start $start
    $universe = $ot.Due.Count
    $proven = $ot.Ok.Count
    $failedNow = @($machines | Where-Object { $_.Result -eq 'Failed' })

    $ages = @($machines | Where-Object { $null -ne $_.RpAgeHours } | ForEach-Object { $_.RpAgeHours } | Sort-Object)
    $inv = Get-SbaInventorySummary
    $excluded = @(Invoke-SbaDbQuery -Sql 'SELECT name, exclude_reason FROM vm WHERE is_excluded = 1 ORDER BY name COLLATE NOCASE;')
    # Due this month and not proven in time: a More often one proven in some
    # of its parts only is in (Get-SbaMonthOnTime).
    $neverProven = @(Invoke-SbaDbQuery -Sql @'
SELECT v.id, v.name, v.backup_job_name, COALESCE(v.test_frequency, 'normal') AS test_frequency,
       (SELECT MAX(r.run_date) FROM run_vm rv JOIN run r ON r.id = rv.run_id
         WHERE rv.vm_id = v.id AND rv.result IN ('Success','Warning')) AS last_proven
FROM vm v
WHERE v.is_present = 1 AND v.restorable = 1 AND v.is_excluded = 0
ORDER BY v.name COLLATE NOCASE;
'@ | Where-Object { $ot.Due.Contains([int]$_['id']) -and -not $ot.Ok.Contains([int]$_['id']) })
    $windows = @(Invoke-SbaDbQuery -Sql 'SELECT * FROM maintenance_window WHERE end_date >= @f AND start_date <= @t ORDER BY start_date;' -Params $p)
    # The audit log is not part of the report (30/10/2026): it is about the
    # machines' verification, and the Audit log page exports its own.

    # For the report's charts: every day of the month, results per day.
    $daily = @(for ($x = $start; $x -le $end; $x = $x.AddDays(1)) {
        $k = $x.ToString('yyyy-MM-dd')
        $dv = @($ver | Where-Object { $_['run_date'] -eq $k })
        [pscustomobject]@{ Day = $x.Day; Date = $k
            Passed = @($dv | Where-Object { $_['result'] -eq 'Success' }).Count
            Warned = @($dv | Where-Object { $_['result'] -eq 'Warning' }).Count
            Failed = @($dv | Where-Object { $_['result'] -eq 'Failed' }).Count
            Blocked = [bool](@($windows | Where-Object { $_['start_date'] -le $k -and $_['end_date'] -ge $k }).Count) }
    })
    # Coverage by backup job, over today's eligible machines.
    $provenIds = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($v in $ver) { if ($v['result'] -in @('Success', 'Warning')) { [void]$provenIds.Add([int]$v['vm_id']) } }
    $jobs = @(Invoke-SbaDbQuery -Sql 'SELECT id, COALESCE(backup_job_name, ''(no job)'') AS job FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0;' |
        Where-Object { $ot.Due.Contains([int]$_['id']) } |
        Group-Object { [string]$_['job'] } | ForEach-Object {
            $ids = @($_.Group | ForEach-Object { [int]$_['id'] })
            $pv = @($ids | Where-Object { $ot.Ok.Contains($_) }).Count
            [pscustomobject]@{ Job = $_.Name; Eligible = $ids.Count; Proven = $pv; Pct = [Math]::Round($pv * 100.0 / [Math]::Max(1, $ids.Count)) }
        } | Sort-Object Pct, Job)
    # How old the proven points were.
    $buckets = [ordered]@{ 'Under 24 hours' = 0; '1 - 3 days' = 0; '3 - 7 days' = 0; '7 - 30 days' = 0; 'Over 30 days' = 0 }
    foreach ($h in $ages) {
        if ($h -lt 24) { $buckets['Under 24 hours']++ } elseif ($h -lt 72) { $buckets['1 - 3 days']++ } elseif ($h -lt 168) { $buckets['3 - 7 days']++ }
        elseif ($h -lt 720) { $buckets['7 - 30 days']++ } else { $buckets['Over 30 days']++ }
    }
    # One entry per machine: its latest failure, and how many times it failed
    # this month. The same machine failing on three nights is one problem to
    # look at, not three -- and it is listed with the reason it gave last.
    $failures = @($ver | Where-Object { $_['result'] -eq 'Failed' } | Group-Object { [string]$_['vm_id'] } | ForEach-Object {
        $last = $_.Group[-1]
        $withReason = @($_.Group | Where-Object { $_['error_message'] })
        $msg = if ($withReason.Count) { [string]$withReason[-1]['error_message'] } else { '' }
        $hint = $null; if ($msg) { try { $hint = Get-SbaFailureHint -Message $msg } catch {} }
        # The newest picture of a failed verification's lab copy (24/11/2026).
        $shot = @($_.Group | Where-Object { $_['screen_file'] -and -not ($_['screen_file'] -is [DBNull]) }) | Select-Object -Last 1
        [pscustomobject]@{ Date = [string]$last['run_date']; Name = [string]$last['name']; Lab = [string]$last['lab_name']
                           Screen = $(if ($shot) { [string]$shot['screen_file'] } else { '' })
                           ScreenRv = $(if ($shot) { [int]$shot['run_vm_id'] } else { 0 })
                           Times = $_.Count
                           Error = $(if ($msg) { $msg } else { 'No reason was recorded for this failure.' })
                           Action = $(if ($hint) { [string]$hint.Action } else { '' }) }
    } | Sort-Object Date -Descending)

    # The virtual labs this month (31/10/2026): what each verified, how it
    # ended, how long it was busy and how long a machine took there.
    $labRows = @(Invoke-SbaDbQuery -Sql @'
SELECT l.name AS lab, l.esxi_host AS host, rv.result, rv.duration_sec, r.run_date
FROM   run_vm rv JOIN run r ON r.id = rv.run_id JOIN lab l ON l.id = rv.lab_id
WHERE  r.run_date >= @f AND r.run_date <= @t AND rv.result IN ('Success','Warning','Failed','NotVerified');
'@ -Params $p)
    $labTotal = [Math]::Max(1, @($labRows | Where-Object { $_['result'] -ne 'NotVerified' }).Count)
    $labs = @($labRows | Group-Object { [string]$_['lab'] } | ForEach-Object {
        $g = @($_.Group); $real = @($g | Where-Object { $_['result'] -ne 'NotVerified' })
        $dur = @($g | Where-Object { $_['duration_sec'] } | ForEach-Object { [double]$_['duration_sec'] })
        $sum = ($dur | Measure-Object -Sum).Sum
        [pscustomobject]@{
            Lab           = $_.Name
            Host          = [string]$g[0]['host']
            Verifications = $real.Count
            Passed        = @($real | Where-Object { $_['result'] -in @('Success', 'Warning') }).Count
            Failed        = @($real | Where-Object { $_['result'] -eq 'Failed' }).Count
            NotVerified   = $g.Count - $real.Count
            BusySec       = [double](Get-SbaOrElse $sum 0)
            AvgMin        = $(if ($dur.Count) { [Math]::Round($sum / $dur.Count / 60, 1) } else { $null })
            Days          = @($g | ForEach-Object { [string]$_['run_date'] } | Select-Object -Unique).Count
            SharePct      = [Math]::Round($real.Count * 100.0 / $labTotal)
        }
    } | Sort-Object Verifications -Descending)

    # Every eligible machine proven this month, with its latest pass: the
    # same set MachinesProven counts (for the deck's appendix, 31/10/2026).
    $provenList = @($ver | Where-Object { $_['result'] -in @('Success', 'Warning') -and $eligible.Contains([int]$_['vm_id']) } |
        Group-Object { [string]$_['vm_id'] } | ForEach-Object {
            $v = $_.Group[-1]; $age = $null
            try { if ($v['restore_point_utc'] -and $v['ended_utc']) { $age = [Math]::Round((([datetime]$v['ended_utc']) - ([datetime]$v['restore_point_utc'])).TotalHours, 1) } } catch {}
            [pscustomobject]@{ Name = [string]$v['name']; Job = [string]$v['job']; Date = [string]$v['run_date']; Result = [string]$v['result']
                               RestorePointUtc = $v['restore_point_utc']; RpAgeHours = $age; Times = $_.Count }
        } | Sort-Object Name)

    # Sandboxes started this month (20/11/2026): machines booted on request
    # and left running. Reported on their own; never part of coverage or a
    # pass rate. Left out, with a line in the log, if they cannot be read.
    $sandboxes = $null
    try { $sandboxes = Get-SbaSandboxUsage -From $p.f -To $p.t }
    catch { Write-SbaLogWarn -Component 'Report' -Message 'The sandboxes of the month could not be read' -Context @{ error = $_.Exception.Message } }

    return [pscustomobject]@{
        Month          = $Month
        Sandboxes      = $sandboxes
        ProvenList     = $provenList
        Labs           = $labs
        Daily          = $daily
        Jobs           = $jobs
        AgeBuckets     = $buckets
        FailureDetail  = $failures
        PeriodStart    = $p.f
        PeriodEnd      = $p.t
        GeneratedUtc   = [DateTime]::UtcNow.ToString('o')
        Server         = $env:COMPUTERNAME
        Version        = Get-SbaVersion
        Universe       = $universe
        MachinesTested = $machines.Count
        MachinesProven = $proven
        # Proven this month by starting only: every test off in its last pass.
        BootOnly       = @($byVm.Values | Where-Object { $ot.Ok.Contains([int]$_['vm_id']) -and (Test-SbaBootOnlyRow -Row $_) }).Count
        CoveragePct    = $(if ($universe -gt 0) { [Math]::Min(100, [Math]::Round($proven * 100.0 / $universe, 1)) } else { 0 })
        # Test frequencies in use this month: the report then says "due"
        # machines and how the three are counted (Get-SbaMonthOnTime).
        Frequencies    = $(if ($ot.Mixed) { $ot.ByFrequency } else { $null })
        Parts          = $ot.Parts
        PartRanges     = $ot.Ranges
        OftenTimes     = $ot.Times
        FreqOf         = $ot.FreqOf
        PartsOf        = $ot.PartsOf
        OftenMachines  = $ot.Often
        Runs           = $runs.Count
        Verifications  = $ver.Count
        Passed         = @($ver | Where-Object { $_['result'] -eq 'Success' }).Count
        Warned         = @($ver | Where-Object { $_['result'] -eq 'Warning' }).Count
        Failed         = @($ver | Where-Object { $_['result'] -eq 'Failed' }).Count
        MedianRpAgeH   = $(if ($ages.Count) { $ages[[int][Math]::Floor(($ages.Count - 1) / 2)] } else { $null })
        WorstRpAgeH    = $(if ($ages.Count) { $ages[-1] } else { $null })
        Unprotected    = [int]$inv.Unprotected
        Machines       = $machines
        FailedMachines = $failedNow
        Failures       = @($ver | Where-Object { $_['result'] -eq 'Failed' })
        NotProven      = $neverProven
        Excluded       = $excluded
        Windows        = $windows
    }
}

$script:SbaDocFontCss = $null

function Get-SbaDocFontCss {
    <#
    .SYNOPSIS
        @font-face rules for the report's fonts, embedded as data: URIs.
    .DESCRIPTION
        The HTML report and the export PDFs are self-contained documents that
        are mailed, archived and opened years later on machines without the
        fonts, so the woff2 files the console ships (webui/vendor/fonts) are
        embedded rather than linked -- about 70 KB. Mail bodies do not get
        this: mail clients ignore web fonts and fall back to Segoe UI.
        Returns '' when the files are missing, and the fallback stack applies.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if ($null -ne $script:SbaDocFontCss) { return $script:SbaDocFontCss }
    $dir = Join-Path (Get-SbaInstallDir) 'webui\vendor\fonts'
    $faces = @(
        @('Space Grotesk', '300 700', 'space-grotesk-latin-wght-normal.woff2', 'U+0000-00FF, U+0131, U+0152-0153, U+02BB-02BC, U+02C6, U+02DA, U+02DC, U+0304, U+0308, U+0329, U+2000-206F, U+20AC, U+2122, U+2191, U+2193, U+2212, U+2215, U+FEFF, U+FFFD'),
        @('Space Grotesk', '300 700', 'space-grotesk-latin-ext-wght-normal.woff2', 'U+0100-02BA, U+02BD-02C5, U+02C7-02CC, U+02CE-02D7, U+02DD-02FF, U+1D00-1DBF, U+1E00-1E9F, U+1EF2-1EFF, U+2020, U+20A0-20AB, U+20AD-20C0, U+2113, U+2C60-2C7F, U+A720-A7FF'),
        @('IBM Plex Mono', '400', 'ibm-plex-mono-latin-400-normal.woff2', 'U+0000-00FF, U+2000-206F')
    )
    $css = New-Object System.Text.StringBuilder
    foreach ($f in $faces) {
        $p = Join-Path $dir $f[2]
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($p))
        [void]$css.Append(("@font-face {{ font-family:'{0}'; font-style:normal; font-weight:{1}; src:url(data:font/woff2;base64,{2}) format('woff2'); unicode-range:{3}; }}`n" -f $f[0], $f[1], $b64, $f[3]))
    }
    $script:SbaDocFontCss = $css.ToString()
    return $script:SbaDocFontCss
}

function Get-SbaTimeZoneLabel {
    <# "server time, UTC+03:00": said on every document, so a printed time is never ambiguous. #>
    $off = [TimeZoneInfo]::Local.GetUtcOffset([datetime]::Now)
    return ('server time, UTC{0}{1:hh\:mm}' -f $(if ($off.Ticks -lt 0) { '-' } else { '+' }), $off)
}

function Get-SbaDocPageCss {
    <#
    .SYNOPSIS
        The @page rule of every printed document: size, margins, and the running
        header and footer (product and document top, generation time and page
        number bottom).
    .DESCRIPTION
        Done with CSS margin boxes, which the browser prints itself on every page
        (the PDF is made with --no-pdf-header-footer, so the browser's own URL
        and date line is off). A browser too old for margin boxes ignores the
        block and prints the page without the running lines.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Title, [string]$Size = 'A4', [string]$By)
    $P = Get-SbaDocPalette
    $q = { param($t) '"' + ((([string]$t) -replace '\\', '\\' -replace '"', '\"' -replace '[\r\n]+', ' ')) + '"' }
    $cut = { param($t, $n) $x = [string]$t; if ($x.Length -gt $n) { $x.Substring(0, $n - 1) + '…' } else { $x } }
    $when = (Get-Date).ToString('dd/MM/yyyy HH:mm')
    $left = 'SureBackup Automation v' + (Get-SbaVersion) + ' · ' + (& $cut $Kind 40)
    $foot = 'Generated ' + $when + ' (' + (Get-SbaTimeZoneLabel) + ')' + $(if ($By) { ' · ' + $By })
    $mono = "font: 8px/1 $($P.mono); color: $($P.faint); letter-spacing: .04em;"
    return @"
  @page { size: $Size; margin: 17mm 11mm 16mm;
    @top-left { content: $(& $q $left); $mono }
    @top-right { content: $(& $q (& $cut $Title 70)); $mono }
    @bottom-left { content: $(& $q $foot); $mono }
    @bottom-right { content: "Page " counter(page) " of " counter(pages); $mono } }
"@
}

function Get-SbaReportMachines {
    <#
    .SYNOPSIS
        One row for every machine due in the month, for the report's technical
        part: how often it is verified, what it passed on which day, its newest
        verified backup and its last verdict (24/11/2026).
    .DESCRIPTION
        State: failed (its last verdict of the month), open (not verified in
        time) or verified. Verified is the report's own count, by the rules of
        Get-SbaMonthOnTime: a More often machine with a part missing is not,
        though it passed, and one that failed after its pass still is. AgeH is how old
        the newest verified restore point is at the month's end, or now while
        the month runs. An old verified backup does not mean an old backup: LatestRpH
        is the machine's newest restore point today.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Data)
    $p = @{ f = $Data.PeriodStart; t = $Data.PeriodEnd }
    $ref = [datetime]::ParseExact($Data.PeriodEnd, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture).AddDays(1).ToUniversalTime()
    $now = [datetime]::UtcNow
    $running = $now -lt $ref
    if ($running) { $ref = $now }
    $utc = { param($x) if ($null -eq $x -or $x -is [DBNull] -or -not "$x") { return $null }; try { ([datetime]::Parse([string]$x, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime() } catch { $null } }
    $txt = { param($x) if ($null -eq $x -or $x -is [DBNull]) { '' } else { [string]$x } }
    $rows = @{}
    foreach ($r in @(Invoke-SbaDbQuery -Sql @'
SELECT rv.id, rv.vm_id, rv.result, rv.heartbeat, rv.ping, rv.test_script, rv.validation, rv.virus_scan, rv.yara_scan, rv.duration_sec,
       rv.restore_point_utc, rv.repository_name, rv.error_message, rv.ended_utc, r.run_date, l.name AS lab_name
FROM   run_vm rv JOIN run r ON r.id = rv.run_id LEFT JOIN lab l ON l.id = rv.lab_id
WHERE  r.run_date >= @f AND r.run_date <= @t AND rv.result IN ('Success','Warning','Failed')
ORDER  BY r.run_date, rv.id;
'@ -Params $p)) {
        $id = [int]$r['vm_id']
        if (-not $rows.ContainsKey($id)) { $rows[$id] = New-Object System.Collections.Generic.List[object] }
        $rows[$id].Add($r)
    }
    $notProven = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($x in @($Data.NotProven)) { [void]$notProven.Add([int]$x['id']) }
    $gotOf = @{}; foreach ($o in @($Data.OftenMachines)) { $gotOf[[int]$o.Id] = @($o.Got).Count }
    $out = foreach ($v in @(Invoke-SbaDbQuery -Sql 'SELECT id, name, vcenter, backup_job_name, latest_rp_utc FROM vm WHERE is_present = 1 AND restorable = 1 AND is_excluded = 0 ORDER BY name COLLATE NOCASE;')) {
        $id = [int]$v['id']
        if (-not $Data.FreqOf.ContainsKey($id)) { continue }
        $l = @(if ($rows.ContainsKey($id)) { $rows[$id] })
        $last = $(if ($l.Count) { $l[-1] } else { $null })
        $pass = @($l | Where-Object { $_['result'] -ne 'Failed' })
        $lp = $(if ($pass.Count) { $pass[-1] } else { $null })
        $days = @{}
        foreach ($x in $l) { $days[[int]([string]$x['run_date']).Substring(8, 2)] = [string]$x['result'] }
        $often = ([string]$Data.FreqOf[$id] -eq 'often')
        $rp = $(if ($lp) { & $utc $lp['restore_point_utc'] } else { $null })
        $lrp = & $utc $v['latest_rp_utc']
        [pscustomobject]@{
            Id = $id; Name = [string]$v['name']; VCenter = (& $txt $v['vcenter']); Job = $(if (& $txt $v['backup_job_name']) { & $txt $v['backup_job_name'] } else { '(no job)' })
            Often = $often
            State = $(if ($last -and $last['result'] -eq 'Failed') { 'failed' } elseif ($notProven.Contains($id)) { 'open' } else { 'proven' })
            Proven = (-not $notProven.Contains($id))
            Passes = $pass.Count
            Parts = $(if ($often -and [int]$Data.Parts) { '{0}/{1}' -f [int](Get-SbaOrElse $gotOf[$id] 0), [int]$Data.Parts } else { '' })
            Days = $days
            Tests = @(foreach ($k in 'heartbeat', 'ping', 'test_script', 'validation', 'virus_scan', 'yara_scan') { if ($last) { & $txt $last[$k] } else { '' } })
            BootOnly = [bool]($lp -and (Test-SbaBootOnlyRow -Row $lp))
            Depth = $(if ($lp) { Get-SbaTestDepth -Row $lp } else { '' })
            Verified = $(if ($last) { [string]$last['run_date'] } else { '' }); Result = $(if ($last) { [string]$last['result'] } else { '' })
            Lab = $(if ($last) { & $txt $last['lab_name'] } else { '' }); Error = $(if ($last) { & $txt $last['error_message'] } else { '' })
            Repository = $(if ($lp) { & $txt $lp['repository_name'] } else { '' })
            Sec = $(if ($lp -and $lp['duration_sec'] -and -not ($lp['duration_sec'] -is [DBNull])) { [int]$lp['duration_sec'] } else { $null })
            RpUtc = $rp; AgeH = $(if ($rp) { [Math]::Max(0.0, ($ref - $rp).TotalHours) } else { $null })
            # A Standard machine's verified backup grows up to a month old by design; a More often one's should not.
            Late = [bool]($rp -and ($ref - $rp).TotalHours -gt $(if ($often) { 168 } else { 744 }))
            LatestRpH = $(if ($running -and $lrp) { ($now - $lrp).TotalHours } else { $null })
        }
    }
    return @($out)
}

function Get-SbaReportPercentile {
    # The value at share -P of a list (nearest rank); $null for an empty one.
    param([double[]]$Values, [double]$P)
    $s = @($Values | Sort-Object)
    if (-not $s.Count) { return $null }
    return [double]$s[[int][Math]::Min($s.Count - 1, [Math]::Max(0, [Math]::Ceiling($s.Count * $P) - 1))]
}

function Get-SbaReportFindings {
    <#
    .SYNOPSIS
        What the month leaves open, most severe first: one line for a cause,
        not for a machine. Each: Tone (crit/warn), What, Machines, More, Do.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Data, [Parameter(Mandatory)][AllowEmptyCollection()]$Machines, [Parameter(Mandatory)]$Actions)
    $f = New-Object System.Collections.Generic.List[object]
    $add = { param($tone, $what, $names, $note, $do) $f.Add([pscustomobject]@{ Tone = $tone; What = $what; Names = @($names); Note = $note; Do = $do }) }
    $cnt = { param($n, $w) if ($n -eq 1) { "1 $w" } else { "$n ${w}s" } }
    $age = { param($h) if ($h -lt 48) { '{0} hours' -f [Math]::Round($h) } else { '{0} days' -f [Math]::Round($h / 24) } }
    # Failures by what fixes them: the same hint is the same cause.
    foreach ($g in @($Actions.Failed | Group-Object { if ($_.Action) { 'a:' + $_.Action } else { 'e:' + (([string]$_.Error) -replace '\d+', '#').Substring(0, [Math]::Min(70, (([string]$_.Error) -replace '\d+', '#').Length)) } } | Sort-Object Count -Descending)) {
        $e = [string]$g.Group[0].Error
        $first = [string]$g.Group[0].Name
        $row = @($Machines | Where-Object { $_.Name -eq $first }) | Select-Object -First 1
        $bad = @(if ($row) { for ($i = 0; $i -lt 6; $i++) { if ([string]$row.Tests[$i] -eq 'Failed') { ('heartbeat', 'ping', 'application', 'disk integrity', 'malware', 'YARA')[$i] } } })
        $what = $(if ($bad.Count) { '{0} failed the {1} test{2}' -f (& $cnt $g.Count 'machine'), ($bad -join ' and '), $(if ($bad.Count -gt 1) { 's' }) }
                  else { '{0} failed: {1}' -f (& $cnt $g.Count 'machine'), $(if ($e.Length -gt 110) { $e.Substring(0, 108).TrimEnd() + [char]0x2026 } else { $e.TrimEnd('.') }) })
        # The first step only; the whole advice is with the failure itself.
        $do = ([string]$g.Group[0].Action -split '(?<=[a-z"])[.:;]\s', 2)[0].TrimEnd('.')
        if ($do) { $do += '.' }
        & $add 'crit' $what @($g.Group | ForEach-Object Name) '' $do
    }
    $stop = @($Machines | Where-Object { $null -ne $_.LatestRpH -and $_.LatestRpH -gt 168 } | Sort-Object LatestRpH -Descending)
    if ($stop.Count) { & $add 'crit' ('{0} with no new backup for over a week' -f (& $cnt $stop.Count 'machine')) @($stop | ForEach-Object Name) ('oldest {0}' -f (& $age $stop[0].LatestRpH)) 'Check that the backup job still runs and includes the machine.' }
    $openO = @($Machines | Where-Object { $_.State -eq 'open' -and $_.Often })
    if ($openO.Count) { & $add 'warn' ('{0} not verified as often as planned' -f (& $cnt $openO.Count 'More often machine')) @($openO | ForEach-Object Name) '' 'Raise the machines per run if this repeats.' }
    $openS = @($Machines | Where-Object { $_.State -eq 'open' -and -not $_.Often })
    if ($openS.Count) { & $add 'warn' ('{0} not verified this month' -f (& $cnt $openS.Count 'Standard machine')) @($openS | ForEach-Object Name) '' 'Raise the machines per run if the cycle ends before they are reached.' }
    $old = @($Machines | Where-Object { $_.Proven -and $_.Late -and -not ($null -ne $_.LatestRpH -and $_.LatestRpH -gt 168) } | Sort-Object AgeH -Descending)
    if ($old.Count) { & $add 'warn' ('{0} whose last verified backup is too old' -f (& $cnt $old.Count 'machine')) @($old | ForEach-Object Name) ('oldest {0} (More often machines: over a week; Standard: over a month)' -f (& $age $old[0].AgeH)) 'Newer backups are not verified yet. Raise the machines per run.' }
    $bo = @($Machines | Where-Object { $_.Proven -and $_.BootOnly })
    if ($bo.Count) { & $add 'warn' ('{0} only started, with every test off' -f (& $cnt $bo.Count 'machine')) @($bo | ForEach-Object Name) '' 'Turn on the heartbeat or ping test, or give the machine its role.' }
    if ([int]$Data.Unprotected) { & $add 'warn' ('{0} in vCenter without any backup, outside this report' -f (& $cnt ([int]$Data.Unprotected) 'machine')) @() '' 'Protect them, or record why not. Listed on Virtual Machines, Unprotected.' }
    $nr = @($Data.Excluded | Where-Object { -not $_['exclude_reason'] -or $_['exclude_reason'] -is [DBNull] })
    if ($nr.Count) { & $add 'info' ("{0} set to Don't verify with no reason recorded" -f (& $cnt $nr.Count 'machine')) @($nr | ForEach-Object { [string]$_['name'] }) '' 'Record the reason in the machine''s Tests window.' }
    return @($f.ToArray())
}

function Get-SbaReportDepth {
    <#
    .SYNOPSIS
        How far the last passed verification of each verified machine went,
        as counts from least to most: Key, Label, Count, Color. For the
        report, its e-mail and the slides (25/11/2026).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()]$Machines)
    $ok = @($Machines | Where-Object { $_.Proven -and $_.Depth })
    return @(foreach ($x in @(@('boot', 'start only', '8A8E97'), @('hb', 'heartbeat', 'A3C7B2'), @('net', 'network', '5F9E7B'), @('app', 'application', '23774A'))) {
        [pscustomobject]@{ Key = $x[0]; Label = $x[1]; Color = $x[2]; Count = @($ok | Where-Object { $_.Depth -eq $x[0] }).Count } })
}

function Get-SbaReportSpread {
    <#
    .SYNOPSIS
        How many verified machines took how long to verify, and how old their
        last verified backup is, in a few plain bands; with the longest and the
        oldest three by name. For the report and the slides (24/11/2026: the
        scatter chart and the percentiles meant nothing to its readers).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()]$Machines)
    $band = { param($list, $prop, $defs)
        $out = @(foreach ($d in $defs) {
            $in = @($list | Where-Object { $v = [double]$_.$prop; $v -ge $d[1] -and $v -lt $d[2] })
            [pscustomobject]@{ Label = $d[0]; Count = $in.Count; Often = @($in | Where-Object Often).Count; Late = [bool]$d[3] } })
        # From the first band with a machine in it to the last.
        $f = -1; $l = -1; for ($i = 0; $i -lt $out.Count; $i++) { if ($out[$i].Count) { if ($f -lt 0) { $f = $i }; $l = $i } }
        if ($f -lt 0) { return @() }
        return @($out[$f..$l]) }
    $t = @($Machines | Where-Object { $_.Proven -and $null -ne $_.Sec -and $_.Sec -gt 0 })
    $g = @($Machines | Where-Object { $_.Proven -and $null -ne $_.AgeH })
    $max = [double]::MaxValue
    return [pscustomobject]@{
        Time    = @(& $band $t 'Sec' @(@('Under 2 minutes', 0, 120, $false), @('2 to 5 minutes', 120, 300, $false), @('5 to 10 minutes', 300, 600, $false), @('10 to 20 minutes', 600, 1200, $false), @('Over 20 minutes', 1200, $max, $false)))
        Age     = @(& $band $g 'AgeH' @(@('Under 2 days', 0, 48, $false), @('2 to 7 days', 48, 168, $false), @('1 to 2 weeks', 168, 336, $false), @('2 to 4 weeks', 336, 744, $false), @('Over a month', 744, $max, $true)))
        Longest = @($t | Sort-Object Sec -Descending | Select-Object -First 3)
        Oldest  = @($g | Sort-Object AgeH -Descending | Select-Object -First 3)
        Usual   = (Get-SbaReportPercentile -Values ([double[]]@($t | ForEach-Object { [double]$_.Sec })) -P .5)
        UsualAge = (Get-SbaReportPercentile -Values ([double[]]@($g | ForEach-Object { [double]$_.AgeH })) -P .5)
    }
}

function Get-SbaReportShots {
    <#
    .SYNOPSIS
        The month's pictures of machines in the lab, one a machine (its
        newest), the most telling first. For the report and the slides.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Data)
    try {
        return @(Invoke-SbaDbQuery -Sql @'
SELECT rv.id, v.name, rv.screen_file, rv.result FROM run_vm rv JOIN run r ON r.id = rv.run_id JOIN vm v ON v.id = rv.vm_id
WHERE rv.screen_file IS NOT NULL AND r.run_date >= @f AND r.run_date <= @t ORDER BY rv.id DESC;
'@ -Params @{ f = $Data.PeriodStart; t = $Data.PeriodEnd } | Where-Object { (Test-SbaScreenFileName -Name ([string]$_['screen_file'])) -and (Test-Path -LiteralPath (Join-Path (Get-SbaScreenDir) ([string]$_['screen_file']))) } |
            Group-Object { [string]$_['name'] } | ForEach-Object { $g = $_.Group[0]; $path = Join-Path (Get-SbaScreenDir) ([string]$g['screen_file'])
                # A dark text console compresses to very little: those come after the sign-in screens.
                [pscustomobject]@{ Id = [int]$g['id']; Name = [string]$g['name']; Result = [string]$g['result']; Path = $path; Len = (Get-Item -LiteralPath $path).Length } } | Sort-Object Len -Descending)
    } catch {
        Write-SbaLogWarn -Component 'Report' -Message 'The pictures of the month could not be read' -Context @{ error = $_.Exception.Message }
        return @()
    }
}

function Get-SbaComplianceHtml {
    <#
    .SYNOPSIS
        The monthly compliance report as one self-contained HTML document.
    .DESCRIPTION
        Redesigned 24/11/2026 as a technical report on A4 landscape: the
        month's figures and what they leave open first, then coverage (by how
        often, by backup job), verification times and backup age, failures
        with their errors, every machine on one line -- how often it is
        verified, its tests, its days, its newest verified backup -- the labs and runs,
        the pictures, twelve months, what is left out, and how it was produced.
        Laid out for 50 machines and for 2,000: one line for a cause and for a
        machine, tables that break across pages. No sign-off block
        (31/10/2026): nobody signs it on paper.

        Self-contained (inline CSS, no external files) so it survives being
        mailed, archived and opened years later. Dates are DD/MM/YYYY.
    #>
    # -Embed leaves out the Save as PDF bar: the Reports page shows the
    # document itself, where the page's own buttons do that.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Month, [switch]$Embed)
    $d = Get-SbaComplianceData -Month $Month
    $mach = @(Get-SbaReportMachines -Data $d)
    $act = Get-SbaComplianceActions -Data $d
    $find = @(Get-SbaReportFindings -Data $d -Machines $mach -Actions $act)
    $inv = [Globalization.CultureInfo]::InvariantCulture; $gb = [Globalization.CultureInfo]::GetCultureInfo('en-GB')
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $day = { param($s) if ($s) { Format-SbaDisplayDay ([string]$s) } else { '' } }
    $dm  = { param($s) if ($s) { $t = [string]$s; $t.Substring(8, 2) + '/' + $t.Substring(5, 2) } else { '' } }
    $dt  = { param($s) try { if ($s) { ([datetime]$s).ToLocalTime().ToString('dd/MM/yyyy HH:mm', $inv) } else { '' } } catch { [string]$s } }
    $dts = { param($s) try { if ($s) { ([datetime]$s).ToLocalTime().ToString('dd/MM HH:mm', $inv) } else { '' } } catch { '' } }
    $hrs = { param($h) if ($null -eq $h) { '&ndash;' } elseif ($h -lt 48) { '{0} h' -f [Math]::Round($h) } else { '{0} d' -f [Math]::Round($h / 24) } }
    $age = { param($h) if ($null -eq $h) { '&ndash;' } elseif ($h -lt 48) { '{0} hours' -f [Math]::Round($h) } else { '{0} days' -f [Math]::Round($h / 24) } }
    $ms  = { param($s) if ($null -eq $s) { '&ndash;' } else { $x = [int]$s; if ($x -lt 60) { '{0}s' -f $x } elseif ($x -lt 3600) { '{0}m {1}s' -f [int][Math]::Floor($x / 60), ($x % 60) } else { '{0}h {1}m' -f [int][Math]::Floor($x / 3600), [int][Math]::Floor(($x % 3600) / 60) } } }
    $pct = { param($a, $b) if ([int]$b) { [Math]::Round([int]$a * 100.0 / [int]$b) } else { 0 } }
    $start = [datetime]::ParseExact($Month + '-01', 'yyyy-MM-dd', $inv); $dim = [DateTime]::DaysInMonth($start.Year, $start.Month)
    $monthName = $start.ToString('MMMM yyyy', $gb)
    $P = Get-SbaDocPalette
    $current = (Get-Date).ToString('yyyy-MM') -eq $Month
    $cov = [double]$d.CoveragePct
    $tone = if ($cov -ge 95 -and $d.FailedMachines.Count -eq 0) { 'ok' } elseif ($cov -ge 75) { 'warn' } else { 'crit' }
    $verdict = switch ($tone) { 'ok' { 'Fully verified' } 'warn' { 'Mostly verified' } default { 'Attention needed' } }
    $bar = { param($v, $w) '<span class="bar"><i style="width:{0}%;background:{1}"></i></span>' -f $(if ($v -le 0) { 0 } else { [Math]::Max(1, $v) }), $(if ($v -ge 80) { $P.greenInk } elseif ($v -ge 50) { $P.chartWarn } else { $P.crit }) }
    $mark = { param($o) if ($o) { '<u class="fq two"><i></i><i></i></u>' } else { '<u class="fq"><i></i></u>' } }
    $names = { param($l, $n) $l = @($l); $t = (@($l | Select-Object -First $n | ForEach-Object { & $enc $_ }) -join ', '); if ($l.Count -gt $n) { $t += ' and {0} more' -f ($l.Count - $n) }; $t }

    $proven = @($mach | Where-Object { $_.Proven })
    $mixed = [bool]$d.Frequencies
    $spread = Get-SbaReportSpread -Machines $mach

    # ---- pictures of the month, the most telling first -----------------------
    $shots = @(Get-SbaReportShots -Data $d)
    $img = { param($path) 'data:image/jpeg;base64,' + [Convert]::ToBase64String([IO.File]::ReadAllBytes($path)) }
    $hero = @($shots | Where-Object { $_.Result -in @('Success', 'Warning') -and $_.Len -gt 15000 }) | Select-Object -First 1
    $heroHtml = ''
    if ($hero) { $hf = Get-SbaScreenFacts -RunVmId $hero.Id
        $heroHtml = '<figure class="hero"><img alt="" src="' + (& $img $hero.Path) + '"><figcaption><b>' + (& $enc $hero.Name) + '</b> in the lab, ' + (& $enc $hf.Taken) + $(if ($hf.RestorePoint) { '<br>from its restore point of ' + (& $enc $hf.RestorePoint) }) + '</figcaption></figure>' }

    $sb = New-Object System.Text.StringBuilder
    $a = { param($x) [void]$sb.Append($x) }
    $script:SbaSecNo = 0
    $sec = { param($t, $sub, $cls) $script:SbaSecNo++; '<section class="{3}"><div class="sec-h"><span class="sec-n">{0}</span><h2>{1}</h2></div>{2}' -f $script:SbaSecNo, $t, $(if ($sub) { '<p class="sub">' + $sub + '</p>' } else { '' }), $cls }

    & $a @"
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Backup verification report &middot; $(& $enc $monthName)</title>
<style>
$(Get-SbaDocFontCss)
$(Get-SbaDocPageCss -Kind 'Verification report' -Title $monthName -Size 'A4 landscape')
  * { box-sizing:border-box; -webkit-print-color-adjust:exact; print-color-adjust:exact; }
  body { margin:0; background:$($P.paper); color:$($P.ink); font-family:$($P.font); font-size:12px; line-height:1.45; }
  .page { max-width:1120px; margin:28px auto; background:#fff; border:1px solid $($P.line); padding:0 0 26px; }
  body.embed { background:#fff; } body.embed .page { margin:0; max-width:none; border:0; }
  .in { padding:0 44px; }
  .top { display:flex; background:#000; color:#fff; min-height:250px; border-top:6px solid $($P.green); }
  .top-l { flex:1; min-width:0; padding:32px 34px 26px 44px; display:flex; flex-direction:column; }
  h1 { margin:0; font-size:40px; line-height:1.05; letter-spacing:-.03em; font-weight:700; }
  .top .per { margin-top:6px; font-size:15px; color:#C9CDD3; }
  .top dl { display:grid; grid-template-columns:max-content 1fr; gap:3px 16px; margin:auto 0 0; padding-top:12px; font-size:11.5px; } .top dt { color:#9BA0A8; } .top dd { margin:0; }
  .hero { position:relative; overflow:hidden; width:430px; flex:none; margin:0; background:#111; } .hero img { position:absolute; inset:0 0 1px; width:100%; height:calc(100% - 1px); object-fit:cover; object-position:0 72%; }
  .hero figcaption { position:absolute; right:0; bottom:0; padding:8px 14px 9px; background:#000; color:#C9CDD3; font-size:11px; line-height:1.35; } .hero b { color:#fff; }
  .figs { display:grid; grid-auto-flow:column; grid-auto-columns:1fr; border-bottom:2px solid $($P.ink); margin:0 44px; }
  .fig { padding:16px 14px 14px 0; min-width:0; } .fig + .fig { border-left:1px solid $($P.line); padding-left:14px; }
  .fig b { display:block; font-size:27px; line-height:1.05; letter-spacing:-.03em; font-weight:700; font-variant-numeric:tabular-nums; white-space:nowrap; } .fig b small { font-size:14px; font-weight:500; color:$($P.muted); letter-spacing:0; }
  .fig span { display:block; margin-top:5px; font-size:11.5px; line-height:1.35; color:$($P.muted); } .fig .k { margin:0 0 3px; color:$($P.ink); font-weight:600; }
  section { padding:30px 44px 0; } .sec-h { display:flex; align-items:baseline; gap:12px; border-bottom:2px solid $($P.ink); padding-bottom:7px; margin-bottom:10px; break-after:avoid; } .sec-n { font-family:$($P.mono); font-size:12px; color:$($P.greenInk); } h2 { margin:0; font-size:19px; letter-spacing:-.02em; font-weight:700; } h3 { margin:18px 0 6px; font-size:13.5px; break-after:avoid; }
  .sub { break-after:avoid; break-inside:avoid; margin:0 0 10px; color:$($P.muted); max-width:105ch; }
  table { width:100%; border-collapse:collapse; } thead { display:table-header-group; } th { padding:4px 8px 5px 0; text-align:left; font-size:11px; font-weight:600; color:$($P.muted); border-bottom:1.5px solid $($P.ink); vertical-align:bottom; } td.r + td:not(.r):not(.bc), th.r + th:not(.r) { padding-left:14px; } td { padding:5px 8px 5px 0; border-bottom:1px solid $($P.soft); vertical-align:top; } tr { break-inside:avoid; }
  .r { text-align:right; font-variant-numeric:tabular-nums; white-space:nowrap; } th.r { text-align:right; } .nw { white-space:nowrap; } .b { font-weight:600; } .mu { color:$($P.muted); } .crit { color:$($P.crit); } .warn { color:$($P.warnInk); } .ok { color:$($P.greenInk); }
  .bar { display:block; height:8px; min-width:60px; background:$($P.track); } .bar i { display:block; height:100%; } td.bc { width:130px; padding-top:9px; }
  .fd td { padding:8px 14px 9px 0; } .fd td:first-child { width:20px; padding-top:11px; } .fd i { display:block; width:11px; height:11px; } .fd .w { font-size:13px; font-weight:600; } .fd .n { margin-top:1px; color:$($P.muted); font-size:11.5px; }
  .clear { padding:12px 14px; background:$($P.greenBg); }
  .two { break-inside:avoid; display:grid; grid-template-columns:1.25fr 1fr; gap:40px; align-items:start; } .two > * { min-width:0; }
  .fail { break-inside:avoid; break-after:avoid; padding-top:10px; } .fail h3 { margin:0; font-size:14px; } .fail pre { margin:6px 0 0; padding:7px 10px; background:$($P.critBg); font:11px/1.5 $($P.mono); white-space:pre-wrap; overflow-wrap:anywhere; } .fail p { margin:6px 0 2px; max-width:130ch; } .ft { margin:4px 0 8px; } .ft td, .ft th { padding-top:3px; padding-bottom:3px; } .fp { margin:6px 0 10px; }
   .cv { margin:4px 0 6px; } .cv-bar { display:flex; gap:3px; height:26px; } .cv-bar i { min-width:4px; } .cv-k { display:flex; flex-wrap:wrap; align-items:baseline; gap:4px 34px; margin-top:9px; font-size:13px; color:$($P.muted); } .cv-k div { display:flex; align-items:baseline; gap:7px; } .cv-k i { width:11px; height:11px; } .cv-k b { font-size:19px; letter-spacing:-.02em; color:$($P.ink); } .cv-k .cv-was { margin-left:auto; } .cvt td.bc { width:220px; } .cvt td { vertical-align:middle; padding-top:5px; } .cvt td.bc { padding-top:5px; } .cv-n { min-width:190px; }
  .hs-r { display:grid; grid-template-columns:118px minmax(0,1fr) 40px 46px; gap:12px; align-items:center; padding:5px 0; font-size:12px; break-inside:avoid; } .hs-r > div { height:16px; background:$($P.soft); } .hs-r i { display:block; height:100%; } .hs-r b { text-align:right; font-size:14px; } .hs-r em { font-style:normal; color:$($P.muted); white-space:nowrap; } .hs-t { margin:10px 0 0; color:$($P.muted); } .hs-t span { margin-right:10px; } .hs-t b { color:$($P.ink); }
 .fq { display:inline-flex; gap:2px; width:10px; text-decoration:none; vertical-align:-1px; } .fq i { width:4px; height:10px; background:#B4B8C0; } .fq.two i { background:$($P.ink); }
  .ml { font-size:10.5px; table-layout:fixed; } .ml td { padding:2px 8px 2px 0; line-height:1.3; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; vertical-align:middle; } .ml th { font-size:10px; } .ml .g td { padding:12px 0 3px; border-bottom:1.5px solid $($P.ink); font-size:12.5px; font-weight:700; } .ml .g span { float:right; font-weight:500; }
  .tl { font-family:$($P.mono); font-size:10.5px; letter-spacing:.12em; } .tl i { font-style:normal; color:#C9CCD2; } .tl .ok { color:$($P.greenInk); font-weight:400; } .tl .fl { background:$($P.crit); color:#fff; } .tl .wn { background:$($P.chartWarn); color:#111; } .tl .nr { color:$($P.muted); }
  .st { position:relative; height:11px; background:#EDEEF1; } .st i { position:absolute; top:0; bottom:0; width:calc(100%/$dim - 1px); }
  .cols { columns:4; column-gap:26px; font-size:11px; } .cols div { display:flex; gap:7px; align-items:baseline; break-inside:avoid; border-bottom:1px solid $($P.soft); padding:2.5px 0; } .c3 { columns:3; font-size:10px; } .c3 div { display:grid; grid-template-columns:minmax(0,1fr) 40px 40px 52px; padding:1.5px 0; } .c3 b { font-weight:600; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; } .c3 div span { text-align:right; } .cols div span { margin-left:auto; color:$($P.muted); white-space:nowrap; }
  .rn { display:grid; grid-template-columns:1fr 1fr; gap:0 40px; align-items:start; }
  .sheet { display:grid; grid-template-columns:repeat(4,1fr); gap:14px 12px; } .sheet figure { margin:0; break-inside:avoid; } .sheet img { display:block; width:100%; aspect-ratio:16/10; object-fit:cover; object-position:0 0; background:#000; border:1px solid $($P.line); } .sheet figcaption { margin-top:3px; font-size:10.5px; line-height:1.35; color:$($P.muted); } .sheet b { color:$($P.ink); }
  .tts { break-inside:avoid; display:grid; grid-template-columns:repeat(4,1fr); gap:20px; border-top:2px solid $($P.ink); padding:10px 0; margin-top:10px; } .tts span { display:block; font-size:11px; color:$($P.muted); } .tts b { display:block; font-size:20px; letter-spacing:-.02em; } .tts i { font-style:normal; font-size:11px; color:$($P.muted); } .note { margin:8px 0 0; color:$($P.muted); font-size:11.5px; } .tt { min-width:0; }
  .key { break-inside:avoid; break-after:avoid; display:flex; flex-wrap:wrap; gap:4px 18px; margin:0 0 8px; font-size:11px; color:$($P.muted); } .key span { display:inline-flex; align-items:center; gap:6px; } .key em { font-style:normal; width:9px; height:9px; }
  .method { margin:30px 44px 0; padding:14px 18px; background:$($P.paper); font-size:11.5px; color:$($P.muted); break-inside:avoid; } .method b { color:$($P.ink); }
  .foot { display:flex; justify-content:space-between; gap:16px; flex-wrap:wrap; margin:22px 44px 0; padding-top:9px; border-top:1px solid $($P.line); font-family:$($P.mono); font-size:10px; color:$($P.faint); }
  .toolbar { position:sticky; top:0; z-index:5; display:flex; justify-content:flex-end; max-width:1120px; margin:16px auto -12px; } .toolbar button { font:600 12.5px $($P.font); padding:8px 14px; border:1px solid $($P.greenInk); background:$($P.greenInk); color:#fff; cursor:pointer; }
  @media print { body { background:#fff; font-size:10.5px; } .page { margin:0; border:0; max-width:none; padding:0; } .toolbar { display:none; } section, .in { padding-left:0; padding-right:0; } section { padding-top:14px; } .figs, .method, .foot { margin-left:0; margin-right:0; } .top { min-height:180px; } .top-l { padding:18px 26px 16px 26px; } h1 { font-size:33px; } .hero { width:360px; } .fd-sub { display:none; } .fd .w { font-size:11px; } .fd .n, .fd td { font-size:10px; } .fd td { padding:3px 12px 4px 0; line-height:1.3; } .fd td:first-child { padding-top:6px; } .fd .n { margin-top:0; } .rn td { padding-top:2.5px; padding-bottom:2.5px; } .chart { break-inside:avoid; } .fig b { font-size:23px; } .fig { padding-top:11px; padding-bottom:10px; } .fig span { font-size:10.5px; } .ml { font-size:9px; } .ml td { padding:1.2px 6px 1.2px 0; } .tl { font-size:9px; } .st { height:9px; } }
  @media screen and (max-width:820px) { section { padding-left:18px; padding-right:18px; } .figs, .method, .foot { margin-left:18px; margin-right:18px; } .figs { grid-auto-flow:row; } .fig + .fig { border-left:0; padding-left:0; } .top { flex-direction:column; } .hero { width:100%; height:200px; } .two { grid-template-columns:1fr; } .cols { columns:1; } .rn { grid-template-columns:1fr; } .sheet { grid-template-columns:repeat(2,1fr); } .mlw { overflow-x:auto; } .ml { min-width:900px; } }
</style></head><body$(if ($Embed) { ' class="embed"' })>
$(if (-not $Embed) { '<div class="toolbar"><button onclick="window.print()">Save as PDF</button></div>' })
<div class="page">
"@
    # ---- head -----------------------------------------------------------------
    $cycle = $null; try { $cycle = Get-SbaCurrentCycle } catch {}
    $labN = @($d.Labs).Count
    $facts = @(
        @('Backup server', (& $enc $d.Server)),
        @('Scope', ('{0} machines{1}' -f $d.Universe, $(if ($mixed) { ': {0} More often ({1}&times; a cycle), {2} Standard' -f $d.Frequencies.often.Due, $d.OftenTimes, $d.Frequencies.normal.Due }))),
        @('Method', ('{0} runs, {1} verifications in {2} virtual lab{3}' -f $d.Runs, $d.Verifications, $labN, $(if ($labN -eq 1) { '' } else { 's' }))),
        @('Generated', ((& $dt $d.GeneratedUtc) + ', SureBackup Automation v' + (& $enc $d.Version))))
    & $a ('<header class="top"><div class="top-l"><h1>Backup verification report</h1><div class="per">{0}, {1} to {2}{3}</div><dl>{4}</dl></div>{5}</header>' -f (& $enc $monthName), (& $day $d.PeriodStart), (& $day $(if ($current) { (Get-Date).ToString('yyyy-MM-dd') } else { $d.PeriodEnd })), $(if ($current) { ', month in progress' }),
        (@($facts | ForEach-Object { '<dt>' + $_[0] + '</dt><dd>' + $_[1] + '</dd>' }) -join ''), $heroHtml)
    $passN = [int]$d.Passed + [int]$d.Warned
    $fig = { param($k, $v, $s, $c) '<div class="fig"><span class="k">{0}</span><b{3}>{1}</b><span>{2}</span></div>' -f $k, $v, $s, $(if ($c) { ' class="' + $c + '"' }) }
    $need = $act.Failed.Count + @($mach | Where-Object { $_.State -eq 'open' }).Count
    & $a ('<div class="figs">' +
        (& $fig 'Verified' ('{0}<small> of {1}</small>' -f $d.MachinesProven, $d.Universe) ('{0}% of the machines. {1}' -f [Math]::Round($cov), $verdict) $(if ($tone -eq 'ok') { 'ok' } elseif ($tone -eq 'crit') { 'crit' } else { 'warn' })) +
        $(if ($mixed) { (& $fig 'More often' ('{0}<small> of {1}</small>' -f $d.Frequencies.often.Ok, $d.Frequencies.often.Due) ('verified as often as planned, {0}&times; a cycle' -f $d.OftenTimes) '') + (& $fig 'Standard' ('{0}<small> of {1}</small>' -f $d.Frequencies.normal.Ok, $d.Frequencies.normal.Due) 'verified this month' '') }) +
        (& $fig 'Pass rate' $(if ($d.Verifications) { '{0}<small>%</small>' -f [Math]::Round($passN * 100.0 / $d.Verifications) } else { '&ndash;' }) ('{0} passed, {1} failed' -f $passN, $d.Failed) '') +
        (& $fig 'A verification takes' $(& $ms $spread.Usual) ('usually; the longest took {0}' -f $(if ($spread.Longest.Count) { & $ms $spread.Longest[0].Sec } else { '&ndash;' })) '') +
        (& $fig 'Last verified backup' $(& $hrs $spread.UsualAge) ('old, usually; the oldest {0}' -f $(if ($spread.Oldest.Count) { & $hrs $spread.Oldest[0].AgeH } else { '&ndash;' })) '') +
        (& $fig 'Open' $need (('{0} failed, {1} ' + $(if ($current) { 'still to verify' } else { 'not verified as planned' })) -f $act.Failed.Count, @($mach | Where-Object { $_.State -eq 'open' }).Count) $(if ($need) { 'crit' } else { 'ok' })) + '</div>')

    # ---- coverage ------------------------------------------------------------------
    & $a (& $sec 'Coverage' 'A machine is verified when its backup started in the lab and passed its tests this month.' '')
    $nOk = @($mach | Where-Object Proven).Count; $nFail = @($mach | Where-Object { -not $_.Proven -and $_.State -eq 'failed' }).Count; $nOpen = $mach.Count - $nOk - $nFail
    $openWord = $(if ($current) { 'still to verify' } else { 'not verified as planned' })
    if ($mach.Count) {
        & $a '<div class="cv"><div class="cv-bar">'
        foreach ($x in @(@($nOk, $P.greenInk), @($nFail, $P.crit), @($nOpen, '#D3D6DB'))) { if ($x[0]) { & $a ('<i style="flex:{0};background:{1}"></i>' -f $x[0], $x[1]) } }
        & $a ('</div><div class="cv-k"><div><i style="background:{0}"></i><b>{1}</b> verified</div><div><i style="background:{2}"></i><b>{3}</b> failed</div><div><i style="background:#D3D6DB"></i><b>{4}</b> {5}</div>' -f $P.greenInk, $nOk, $P.crit, $nFail, $nOpen, $openWord)
        try {
            $ps = $start.AddMonths(-1)
            $had = [int](Invoke-SbaDbScalar -Sql "SELECT COUNT(*) FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE rv.result IN ('Success','Warning','Failed') AND r.run_date >= @f AND r.run_date <= @t;" -Params @{ f = $ps.ToString('yyyy-MM-dd'); t = $start.AddDays(-1).ToString('yyyy-MM-dd') })
            if ($had) { $po = Get-SbaMonthOnTime -Start $ps; & $a ('<div class="cv-was">{0}: {1} of {2} verified</div>' -f $ps.ToString('MMMM', $gb), $po.Ok.Count, $po.Due.Count) }
        } catch { Write-SbaLogWarn -Component 'Report' -Message 'The month before could not be counted' -Context @{ error = $_.Exception.Message } }
        & $a '</div></div>'
        $dep = @(Get-SbaReportDepth -Machines $mach); $depN = [int](($dep | Measure-Object Count -Sum).Sum)
        if ($depN) {
            & $a ('<h3>How far the verifications went</h3><div class="sub">Each verified machine at the furthest test its last passed verification got through: its start only, VMware Tools answering (heartbeat), a ping (network), its role&#39;s test (application).</div><div class="cv"><div class="cv-bar">' +
                (@($dep | Where-Object Count | ForEach-Object { '<i style="flex:{0};background:#{1}"></i>' -f $_.Count, $_.Color }) -join '') + '</div><div class="cv-k">' +
                (@($dep | ForEach-Object { '<div><i style="background:#{0}"></i><b>{1}</b> {2}</div>' -f $_.Color, $_.Count, $_.Label }) -join '') + '</div></div>')
        }
    }
    $cvRow = { param($label, $ok, $n) $pc = & $pct $ok $n; '<td class="cv-n">{0}</td><td class="r nw">{1} of {2}</td><td class="bc">{3}</td><td class="r">{4}%</td>' -f $label, $ok, $n, (& $bar $pc), $pc }
    if ($mixed) {
        & $a '<h3>By how often</h3><table class="cvt"><thead><tr><th>How often</th><th class="r">Verified as planned</th><th></th><th class="r"></th><th>What is planned</th></tr></thead><tbody>'
        & $a ('<tr>{0}<td class="mu">{1}</td></tr>' -f (& $cvRow ((& $mark $true) + ' <span class="b">More often</span>') $d.Frequencies.often.Ok $d.Frequencies.often.Due),
            $(if ($d.Parts) { '{0} times a cycle: once in each part that ended this month ({1})' -f $d.OftenTimes, ($d.PartRanges -join ', ') } else { '{0} times a cycle. No part of the cycle has ended this month yet, so once is enough for now' -f $d.OftenTimes }))
        & $a ('<tr>{0}<td class="mu">Once a month</td></tr></tbody></table>' -f (& $cvRow ((& $mark $false) + ' <span class="b">Standard</span>') $d.Frequencies.normal.Ok $d.Frequencies.normal.Due))
    }
    & $a ('<h3>By backup job</h3><table class="cvt"><thead><tr><th>Backup job</th><th class="r">Verified</th><th></th><th></th><th class="r">Failed</th><th class="r">{0}</th></tr></thead><tbody>' -f $(if ($current) { 'Still to verify' } else { 'Not as planned' }))
    foreach ($g in @($mach | Group-Object Job | Sort-Object @{ Expression = { @($_.Group | Where-Object { $_.Proven }).Count / [double]$_.Count } }, @{ Expression = { $_.Count }; Descending = $true })) {
        $ok1 = @($g.Group | Where-Object Proven).Count; $fl = @($g.Group | Where-Object { -not $_.Proven -and $_.State -eq 'failed' }).Count; $op = $g.Count - $ok1 - $fl
        & $a ('<tr>{0}<td class="r{1}">{2}</td><td class="r{3}">{4}</td></tr>' -f (& $cvRow ('<span class="b">' + (& $enc $g.Name) + '</span>') $ok1 $g.Count), $(if ($fl) { ' crit' } else { ' mu' }), $fl, $(if ($op) { ' warn' } else { ' mu' }), $op) }
    if (-not $mach.Count) { & $a '<tr><td colspan="6" class="mu">No machine is in rotation.</td></tr>' }
    & $a '</tbody></table></section>'

    # ---- time and age --------------------------------------------------------------------
    if ($spread.Time.Count -or $spread.Age.Count) {
        & $a (& $sec 'Verification time and backup age' 'Of the verified machines.' '')
        $hist = { param($bands)
            $top = [Math]::Max(1, ($bands | Measure-Object Count -Maximum).Maximum)
            '<div class="hs">' + (@(foreach ($b in $bands) { '<div class="hs-r"><span>{0}</span><div><i style="width:{1}%;background:{2}"></i></div><b>{3}</b><em>{4}</em></div>' -f $b.Label, $(if ($b.Count) { [Math]::Max(1, [Math]::Round($b.Count * 100.0 / $top)) } else { 0 }), $(if ($b.Late) { $P.warn } else { $P.greenInk }), $b.Count, $(if ($b.Often) { (& $mark $true) + ' ' + $b.Often }) }) -join '') + '</div>' }
        $names3 = { param($label, $l, $f) if (@($l).Count) { '<p class="hs-t"><span>{0}</span>{1}</p>' -f $label, (@(foreach ($m in @($l)) { '<b>{0}</b> {1}' -f (& $enc $m.Name), (& $f $m) }) -join ', ') } }
        & $a '<div class="two" style="grid-template-columns:1fr 1fr">'
        & $a ('<div><h3 style="margin-top:0">How long did a verification take?</h3>{0}{1}</div>' -f $(if ($spread.Time.Count) { & $hist $spread.Time } else { '<p class="mu">Not recorded.</p>' }), (& $names3 'Longest' $spread.Longest { param($m) & $ms $m.Sec }))
        & $a ('<div><h3 style="margin-top:0">How old is the last verified backup{2}?</h3>{0}{1}</div>' -f $(if ($spread.Age.Count) { & $hist $spread.Age } else { '<p class="mu">Not recorded.</p>' }), (& $names3 'Oldest' $spread.Oldest { param($m) & $age $m.AgeH }), $(if ($current) { '' } else { ' at the end of the month' }))
        & $a ('</div><p class="note">Number of machines in each group{0}. Time is in the lab: starting the machine from its backup and running its tests.</p></section>' -f $(if ($mixed) { '; ' + (& $mark $true) + ' of them More often' }))
    }

    # ---- findings ---------------------------------------------------------------
    & $a (& $sec 'Findings' '' '')
    if ($find.Count) { & $a '<p class="sub fd-sub">Most severe first. Machines with the same cause share a line.</p>' }
    if ($find.Count) {
        & $a '<table class="fd"><tbody>'
        foreach ($f in $find) {
            & $a ('<tr><td><i style="background:{0}"></i></td><td><div class="w">{1}</div>{2}</td><td style="width:42%">{3}</td></tr>' -f $(switch ($f.Tone) { 'crit' { $P.crit } 'warn' { $P.chartWarn } default { '#B4B8C0' } }), (& $enc $f.What),
                $(if ($f.Names.Count -or $f.Note) { '<div class="n">' + ((@($(if ($f.Names.Count) { & $names $f.Names 7 }), $(if ($f.Note) { & $enc $f.Note })) | Where-Object { $_ }) -join '; ') + '</div>' }), (& $enc $f.Do)) }
        & $a '</tbody></table>'
    } else { & $a '<div class="clear"><b>Nothing is open.</b> Every machine was verified, none ended on a failure, and no verified backup is too old.</div>' }
    & $a '</section>'

    # ---- failures --------------------------------------------------------------------------
    $byName = @{}; foreach ($m in $mach) { $byName[[string]$m.Name] = $m }
    $later = @($d.FailureDetail | Where-Object { $n = $_.Name; -not @($act.Failed | Where-Object { $_.Name -eq $n }).Count })
    if ($act.Failed.Count -or $later.Count) {
        & $a (& $sec 'Failed verifications' ('{0} ended the month on a failure{1}.' -f $act.Failed.Count, $(if ($later.Count) { '; {0} failed and passed afterwards' -f $later.Count })) '')
        # One block for a cause: its error and what to do once, its machines
        # one line each, up to four of their pictures.
        foreach ($g in @($act.Failed | Group-Object { if ($_.Action) { 'a:' + $_.Action } else { 'e:' + (([string]$_.Error) -replace '\d+', '#') } } | Sort-Object Count -Descending)) {
            $errs = @($g.Group | ForEach-Object { [string]$_.Error } | Select-Object -Unique)
            $bad = @(foreach ($f in $g.Group) { $mm = $byName[[string]$f.Name]; if ($mm) { for ($i = 0; $i -lt 6; $i++) { if ([string]$mm.Tests[$i] -eq 'Failed') { ('Heartbeat', 'Ping', 'Application', 'Disk integrity', 'Malware', 'YARA')[$i] } } } }) | Select-Object -Unique
            $bad = @($bad)
            $pics = @(foreach ($f in @($g.Group | Where-Object { $_.Screen -and (Test-SbaScreenFileName -Name ([string]$_.Screen)) })) {
                $sp = Join-Path (Get-SbaScreenDir) $f.Screen
                if (Test-Path -LiteralPath $sp) {
                    $cap = '<b>' + (& $enc $f.Name) + '</b>'
                    if ([bool](Get-SbaSetting -Key 'screens.label') -and $f.ScreenRv) { $sf = Get-SbaScreenFacts -RunVmId $f.ScreenRv; if ($sf) { $cap = (@($cap, $(if ($sf.RestorePoint) { 'Restore point ' + (& $enc $sf.RestorePoint) }), $(if ($sf.Repository) { & $enc $sf.Repository }), $(if ($sf.Taken) { 'Taken ' + (& $enc $sf.Taken) })) | Where-Object { $_ }) -join '<br>' } }
                    '<figure><img alt="Its screen in the lab" src="' + (& $img $sp) + '"><figcaption>' + $cap + '</figcaption></figure>' } }) | Select-Object -First 4
            & $a ('<div class="fail"><h3>{0}</h3>{1}{2}</div>' -f $(if ($bad.Count) { '{0} failed' -f ($bad -join ', ') } else { 'Did not pass' }), $(if ($errs.Count -eq 1) { '<pre>' + (& $enc $errs[0]) + '</pre>' }), $(if ($g.Group[0].Action) { '<p>' + (& $enc $g.Group[0].Action) + '</p>' }))
            & $a ('<table class="ft"><thead><tr><th>Machine</th><th>Backup job</th><th>Lab</th><th>Last failed</th><th class="r">Failures</th>{0}</tr></thead><tbody>' -f $(if ($errs.Count -gt 1) { '<th>Error</th>' }))
            foreach ($f in @($g.Group | Sort-Object Name)) { $mm = $byName[[string]$f.Name]
                & $a ('<tr><td class="nw">{0} <span class="b">{1}</span></td><td class="mu">{2}</td><td class="mu">{3}</td><td class="nw">{4}</td><td class="r">{5}</td>{6}</tr>' -f $(if ($mm) { & $mark $mm.Often }), (& $enc $f.Name), $(if ($mm) { & $enc $mm.Job }), (& $enc $f.Lab), (& $day $f.Date), $f.Times, $(if ($errs.Count -gt 1) { '<td class="mu">' + (& $enc $(if ($f.Error.Length -gt 180) { $f.Error.Substring(0, 178) + [char]0x2026 } else { $f.Error })) + '</td>' })) }
            & $a ('</tbody></table>{0}' -f $(if (@($pics).Count) { '<div class="sheet fp">' + (@($pics) -join '') + '</div>' })) }
        if ($later.Count) { & $a ('<h3>Failed, then passed</h3><table><thead><tr><th>Machine</th><th class="r">Failures</th><th>Last failure</th><th>Error</th></tr></thead><tbody>'); foreach ($f in $later) { & $a ('<tr><td class="b nw">{0}</td><td class="r">{1}</td><td class="nw">{2}</td><td class="mu">{3}</td></tr>' -f (& $enc $f.Name), $f.Times, (& $day $f.Date), (& $enc $(if ($f.Error.Length -gt 180) { $f.Error.Substring(0, 178) + [char]0x2026 } else { $f.Error }))) }; & $a '</tbody></table>' }
        & $a '</section>'
    }

    # ---- every machine ------------------------------------------------------------------------
    & $a (& $sec 'Machines' ('Every machine, with its last result of the month and its last verified backup. Failed and not verified first.') '')
    & $a ('<div class="key"><span>{0} More often</span><span>{1} Standard</span><span><em style="background:{2}"></em>passed</span><span><em style="background:{3}"></em>passed with a warning</span><span><em style="background:{4}"></em>failed</span><span>Tests: H heartbeat, P ping, A application, D disk integrity, M malware, Y YARA; grey off</span><span>Restore point: the last verified one, or the day the machine was last verified</span></div>' -f (& $mark $true), (& $mark $false), $P.greenInk, $P.chartWarn, $P.crit)
    & $a ('<div class="mlw"><table class="ml"><colgroup><col style="width:16px"><col style="width:12.5%"><col style="width:15%"><col style="width:74px"><col style="width:68px"><col><col style="width:44px"><col style="width:44px"><col style="width:92px"><col style="width:44px"><col style="width:58px"><col style="width:13%"></colgroup><thead><tr><th></th><th>Machine</th><th>Backup job</th><th>State</th><th>Tests</th><th>Days 1 to {0}</th><th class="r">Passes</th><th class="r">Last tested</th><th class="r">Restore point</th><th class="r">Age</th><th class="r">Time</th><th>Lab</th></tr></thead><tbody>' -f $dim)
    $L6 = 'H', 'P', 'A', 'D', 'M', 'Y'
    $compact = @()
    $lastOf = @{}; foreach ($x in @($d.NotProven)) { $lastOf[[int]$x['id']] = [string]$x['last_proven'] }
    $rank = @{ failed = 0; open = 1; proven = 2 }
    $groups = @(); if ($mixed) { $groups += , @('More often, {0}&times; a cycle' -f $d.OftenTimes; $true) }; $groups += , @($(if ($mixed) { 'Standard' } else { 'Machines' }); $false)
    foreach ($gp in $groups) {
        $gl = @($mach | Where-Object { $_.Often -eq $gp[1] } | Sort-Object @{ Expression = { $rank[$_.State] } }, Name)
        if (-not $gl.Count) { continue }
        & $a ('<tr class="g"><td colspan="12">{0}<span>{1} of {2} verified</span></td></tr>' -f $gp[0], @($gl | Where-Object { $_.Proven }).Count, $gl.Count)
        # Over 400 machines, the Standard ones with nothing to note are listed
        # in columns: 2,000 machines stay near 25 pages.
        $rest = @()
        if ($mach.Count -gt 400 -and -not $gp[1]) { $rest = @($gl | Where-Object { $_.State -eq 'proven' -and -not $_.BootOnly -and -not $_.Late }); $in = New-Object 'System.Collections.Generic.HashSet[int]'; foreach ($m in $rest) { [void]$in.Add([int]$m.Id) }; $gl = @($gl | Where-Object { -not $in.Contains([int]$_.Id) }) }
        foreach ($m in $gl) {
            $ts = New-Object System.Text.StringBuilder
            for ($i = 0; $i -lt 6; $i++) { $v = [string]$m.Tests[$i]; [void]$ts.Append('<i' + $(switch ($v) { 'Success' { ' class="ok"' } 'Failed' { ' class="fl"' } 'Warning' { ' class="wn"' } 'NotRunning' { ' class="nr"' } default { '' } }) + '>' + $L6[$i] + '</i>') }
            $dy = New-Object System.Text.StringBuilder
            foreach ($k in $m.Days.Keys) { [void]$dy.Append(('<i style="left:{0}%;background:{1}"></i>' -f (($k - 1) * 100.0 / $dim).ToString('0.##', $inv), $(switch ($m.Days[$k]) { 'Success' { $P.greenInk } 'Warning' { $P.chartWarn } default { $P.crit } }))) }
            & $a ('<tr><td>{0}</td><td class="b" title="{1}">{1}</td><td class="mu" title="{2}">{2}</td><td class="{3}">{4}</td><td class="tl">{5}</td><td><div class="st">{6}</div></td><td class="r">{7}</td><td class="r">{8}</td><td class="r">{9}</td><td class="r{10}">{11}</td><td class="r">{12}</td><td class="mu" title="{13}">{13}</td></tr>' -f (& $mark $m.Often), (& $enc $m.Name), (& $enc $m.Job),
                $(switch ($m.State) { 'failed' { 'crit b' } 'open' { 'warn' } default { 'ok' } }), $(switch ($m.State) { 'failed' { 'Failed' } 'open' { if ($m.Passes) { 'Behind plan' } else { 'Not verified' } } default { if ($m.BootOnly) { 'Booted only' } else { 'Verified' } } }),
                $ts.ToString(), $dy.ToString(), $(if ($m.Parts) { $m.Parts } else { $m.Passes }), (& $dm $m.Verified), $(if ($m.RpUtc) { & $dts $m.RpUtc } elseif (-not $m.Proven) { $lp = $lastOf[[int]$m.Id]; if ($lp) { '<span class="mu">last ' + (& $day $lp) + '</span>' } else { '<span class="crit">never verified</span>' } }), $(if ($m.Late) { ' warn' }), (& $hrs $m.AgeH), (& $ms $m.Sec), (& $enc $m.Lab)) }
        if ($rest.Count) { $compact = $rest }
    }
    if (-not $mach.Count) { & $a '<tr><td colspan="12" class="mu">No machine is in rotation.</td></tr>' }
    & $a '</tbody></table></div>'
    if ($mixed -and $d.Parts) { & $a '<p class="note">Passes of a More often machine: parts of the cycle with a pass, of those that ended this month.</p>' }
    if ($compact.Count) {
        & $a ('<h3>Standard, verified, {0}</h3><p class="sub">Last tested, age of the verified backup, verification time.</p><div class="cols c3">' -f $compact.Count)
        foreach ($m in @($compact | Sort-Object Name)) { & $a ('<div><b>{0}</b><span>{1}</span><span>{2}</span><span>{3}</span></div>' -f (& $enc $m.Name), (& $dm $m.Verified), (& $hrs $m.AgeH), (& $ms $m.Sec)) }
        & $a '</div>' }
    & $a '</section>'

    # ---- labs and runs -----------------------------------------------------------------------------
    $labs = @($d.Labs); $busy = 0.0; foreach ($lb in $labs) { $busy += [double]$lb.BusySec }
    & $a (& $sec 'Virtual labs and runs' $(if ($labs.Count) { '{0} {1}, busy {2} hours in all.' -f $labs.Count, $(if ($labs.Count -eq 1) { 'lab' } else { 'labs' }), [Math]::Round($busy / 3600, 1) } else { 'No virtual lab verified a machine this month.' }) '')
    if ($labs.Count) {
        & $a '<table><thead><tr><th>Lab</th><th>ESXi host</th><th class="r">Tested</th><th class="r">Passed</th><th class="r">Failed</th><th class="r">Could not verify</th><th class="r">Busy</th><th class="r">Per machine</th><th class="r">Days used</th><th></th><th class="r">Share</th></tr></thead><tbody>'
        foreach ($lb in $labs) { & $a ('<tr><td class="b">{0}</td><td class="mu">{1}</td><td class="r">{2}</td><td class="r">{3}</td><td class="r{4}">{5}</td><td class="r{6}">{7}</td><td class="r">{8} h</td><td class="r">{9}</td><td class="r">{10}</td><td class="bc"><span class="bar"><i style="width:{11}%;background:{12}"></i></span></td><td class="r">{11}%</td></tr>' -f (& $enc $lb.Lab), (& $enc $lb.Host), $lb.Verifications, $lb.Passed, $(if ($lb.Failed) { ' crit' }), $lb.Failed, $(if ($lb.NotVerified) { ' warn' }), $lb.NotVerified, [Math]::Round($lb.BusySec / 3600, 1), $(if ($null -ne $lb.AvgMin) { '{0} min' -f $lb.AvgMin } else { '&ndash;' }), $lb.Days, [Math]::Max(1, $lb.SharePct), $P.greenInk) }
        & $a '</tbody></table>'
        if (@($labs | Where-Object NotVerified).Count) { & $a '<p class="note">Could not verify: the lab or the repository kept the machine from a fair test. Not counted as a result; tried again on the next run.</p>' } }
    $rl = @(Invoke-SbaDbQuery -Sql "SELECT run_date, started_utc, ended_utc, status, trigger, passed, warned, failed, skipped FROM run WHERE run_date >= @f AND run_date <= @t AND status <> 'planned' ORDER BY run_date, id;" -Params @{ f = $d.PeriodStart; t = $d.PeriodEnd })
    if ($rl.Count) {
        $tw = @{ schedule = 'Scheduled'; manual = 'By hand'; ondemand = 'On demand' }
        & $a '<h3>Runs</h3><div class="rn">'
        $half = [int][Math]::Ceiling($rl.Count / 2.0); $ri = 0
        foreach ($r in $rl) {
            if ($ri -eq 0 -or $ri -eq $half) { & $a ($(if ($ri) { '</tbody></table>' }) + '<table><thead><tr><th>Started</th><th>How</th><th class="r">Length</th><th class="r">Passed</th><th class="r">Failed</th><th class="r">Not reached</th><th>End</th></tr></thead><tbody>') }
            $ri++
            $len = ''; try { if ($r['started_utc'] -and $r['ended_utc'] -and -not ($r['ended_utc'] -is [DBNull])) { $len = & $ms ([int](([datetime]$r['ended_utc']) - ([datetime]$r['started_utc'])).TotalSeconds) } } catch {}
            $fn = [int](Get-SbaOrElse $r['failed'] 0)
            & $a ('<tr><td class="nw">{0}</td><td>{1}</td><td class="r">{2}</td><td class="r">{3}</td><td class="r{4}">{5}</td><td class="r">{6}</td><td class="mu">{7}</td></tr>' -f $(if ($r['started_utc'] -and -not ($r['started_utc'] -is [DBNull])) { & $dts $r['started_utc'] } else { & $dm $r['run_date'] }), $(Get-SbaOrElse $tw[[string]$r['trigger']] (& $enc $r['trigger'])), $len, ([int](Get-SbaOrElse $r['passed'] 0) + [int](Get-SbaOrElse $r['warned'] 0)), $(if ($fn) { ' crit' }), $fn, [int](Get-SbaOrElse $r['skipped'] 0), $(switch ([string]$r['status']) { 'completed' { 'completed' } 'aborted' { 'stopped' } 'running' { 'running' } default { & $enc $_ } })) }
        & $a '</tbody></table></div>' }
    & $a '</section>'

    # ---- sandboxes ------------------------------------------------------------------------------------
    $sbx = $d.Sandboxes
    if ($sbx -and $sbx.Count) {
        $dur = { param($s) if ($null -eq $s -or $s -eq '') { '&ndash;' } elseif ($s -lt 3600) { '{0} min' -f [Math]::Max(1, [Math]::Round($s / 60)) } elseif ($s -lt 172800) { '{0:N1} h' -f ($s / 3600) } else { '{0:N0} days' -f ($s / 86400) } }
        & $a (& $sec 'Sandboxes' ('{0} started with {1} machine{2}, in use for {3}, labs held for {4}. Machines started from backup on request; not verifications.' -f $sbx.Count, $sbx.Machines, $(if ($sbx.Machines -eq 1) { '' } else { 's' }), (& $dur $sbx.UpSec), (& $dur $sbx.HeldSec)) '')
        & $a '<table><thead><tr><th>Started</th><th>Lab</th><th>Machines</th><th>Started by</th><th>Result</th><th class="r">Ready after</th><th class="r">In use</th><th>Stopped by</th></tr></thead><tbody>'
        foreach ($r in @($sbx.Rows | Sort-Object CreatedUtc)) {
            $res = switch ($r.Outcome) { 'active' { 'Still running' } 'ready' { 'Was ready' } 'early' { 'Stopped while starting' } default { '<span class="crit">Not started</span>' + $(if ($r.Error) { '<div class="mu">' + (& $enc $(if ($r.Error.Length -gt 160) { $r.Error.Substring(0, 159) + [char]0x2026 } else { $r.Error })) + '</div>' }) } }
            & $a ('<tr><td class="nw">{0}</td><td class="b">{1}</td><td>{2}</td><td>{3}</td><td>{4}</td><td class="r">{5}</td><td class="r">{6}</td><td>{7}</td></tr>' -f (& $dt $r.CreatedUtc), (& $enc $r.LabName), (@($r.Machines | ForEach-Object { & $enc $_ }) -join ', '), (& $enc $r.CreatedBy), $res, (& $dur $r.ReadySec), (& $dur $r.UpSec), $(if ($r.StopRequestedBy) { & $enc $r.StopRequestedBy } else { '<span class="mu">&ndash;</span>' })) }
        & $a '</tbody></table></section>' }

    # ---- pictures ----------------------------------------------------------------------------------------
    if ($shots.Count) {
        $show = @($shots | Select-Object -First 12)
        & $a (& $sec 'Screens in the lab' ('{0} of {1} machines pictured this month, just before their copy was switched off.' -f $show.Count, $shots.Count) '')
        & $a '<div class="sheet">'
        foreach ($s in $show) { $sf = Get-SbaScreenFacts -RunVmId $s.Id; & $a ('<figure><img alt="" src="{0}"><figcaption><b>{1}</b>, {2}{3}</figcaption></figure>' -f (& $img $s.Path), (& $enc $s.Name), (& $enc $sf.Taken), $(if ($sf.RestorePoint) { '<br>restore point ' + (& $enc $sf.RestorePoint) })) }
        & $a '</div></section>' }

    # ---- twelve months ---------------------------------------------------------------------------------------
    $trendHtml = ''
    try { $tr = Get-SbaTrends -Months 12 -EndMonth $Month; if (@($tr.Months | Where-Object { $_.MachinesVerified -or $_.Estate }).Count) { $trendHtml = Get-SbaTrendChartHtml -Trends $tr } } catch { Write-SbaLogWarn -Component 'Report' -Message 'The 12-month chart could not be built' -Context @{ error = $_.Exception.Message } }
    if ($trendHtml) { & $a ((& $sec 'The last 12 months' 'Machines in the estate, machines tested and the share of verifications that passed.' '') + '<div class="chart">' + $trendHtml + '</div></section>') }

    # ---- left out ------------------------------------------------------------------------------------------------
    & $a (& $sec 'Left out and maintenance' '' '')
    & $a ('<div class="two" style="grid-template-columns:1fr 1fr"><div><h3 style="margin-top:0">Set to Don''t verify, {0}</h3>' -f $d.Excluded.Count)
    if ($d.Excluded.Count) { & $a '<table><tbody>'; foreach ($x in $d.Excluded) { & $a ('<tr><td class="b nw">{0}</td><td>{1}</td></tr>' -f (& $enc $x['name']), $(if ($x['exclude_reason'] -and -not ($x['exclude_reason'] -is [DBNull])) { & $enc $x['exclude_reason'] } else { '<span class="mu">no reason recorded</span>' })) }; & $a '</tbody></table>' } else { & $a '<p class="mu">No machine is set to Don''t verify.</p>' }
    & $a ('</div><div><h3 style="margin-top:0">Maintenance windows, {0}</h3>' -f $d.Windows.Count)
    if ($d.Windows.Count) { & $a '<table><tbody>'; foreach ($w in $d.Windows) { & $a ('<tr><td class="b nw">{0}{1}</td><td>{2}</td><td class="mu">{3}</td></tr>' -f (& $day $w['start_date']), $(if ($w['end_date'] -ne $w['start_date']) { ' &ndash; ' + (& $day $w['end_date']) }), (& $enc $w['reason']), (& $enc $w['created_by'])) }; & $a '</tbody></table>' } else { & $a '<p class="mu">No scheduled run was held this month.</p>' }
    & $a '</div></div></section>'

    & $a @"
  <div class="method"><b>How this was produced.</b> Each verification started the machine's own restore point in an isolated Veeam virtual lab, where it cannot reach production, and ran the configured checks: heartbeat, ping, and application tests where a role is assigned. Production machines and their backups were not touched.
    <b>Machines</b> are today's rotation: present in vCenter, with a restore point a lab can start, not set to Don't verify. <b>Verified</b> is a verification that passed, with or without a warning, in the month$(if ($mixed) { '; for a More often machine, in each part of the tool''s cycle that ended in the month' + $(if ($d.Parts) { ' (' + ($d.PartRanges -join ', ') + ')' } else { ' (none has ended yet, so a pass in the month)' }) + ', by the frequency the month''s runs drew it with' }). <b>Time</b> is the machine's verification in the lab, start to end. <b>Usually</b> means half of the machines are at or under that figure. The <b>last verified backup</b> is the newest restore point that passed; a newer one may exist that is not verified yet. $($d.Unprotected) machines in vCenter have no backup and are outside the scope.</div>
  <div class="foot"><span>Generated $(& $dt $d.GeneratedUtc)</span><span>$($d.Runs) runs, $($d.Verifications) verifications</span><span>SureBackup Automation v$(& $enc $d.Version) on $(& $enc $d.Server)</span></div>
</div>
</body></html>
"@
    return $sb.ToString()
}

function Get-SbaComplianceMailHtml {
    <#
    .SYNOPSIS
        The e-mail that carries the monthly report: a summary a mail client
        can render, with the full report attached.
    .DESCRIPTION
        The report itself draws its charts in SVG, which Gmail strips and
        Outlook ignores, so the message body is the same report in tables
        -- the verdict, the figures, coverage as a bar, the findings --
        and the document with the charts rides along as the attachment.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Month)
    $d = Get-SbaComplianceData -Month $Month
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $monthName = ([datetime]::ParseExact($Month + '-01', 'yyyy-MM-dd', $inv)).ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-GB'))
    $cov = [double]$d.CoveragePct
    $who = 'machines in rotation'
    $tone = if ($cov -ge 95 -and $d.FailedMachines.Count -eq 0) { 'ok' } elseif ($cov -ge 75) { 'warn' } else { 'crit' }
    $P = Get-SbaDocPalette
    $toneCol = @{ ok = $P.green; warn = $P.warn; crit = $P.crit }[$tone]
    $title = switch ($tone) { 'ok' { 'Fully verified' } 'warn' { 'Mostly verified' } default { 'Attention needed' } }
    $covW = [int][Math]::Round([Math]::Min(100, [Math]::Max(0, $cov))); $rest = 100 - $covW
    $stat = { param($n, $l, $c, [switch]$Last) '<td width="25%" style="padding:14px 12px 12px;{3}"><div style="font-size:30px;line-height:1;font-weight:600;letter-spacing:-1px;color:{0}">{1}</div><div style="margin-top:6px;font-size:9.5px;font-weight:700;letter-spacing:.1em;text-transform:uppercase;color:{4}">{2}</div></td>' -f $c, $n, $l, $(if ($Last) { '' } else { 'border-right:1px solid ' + $P.soft }), $P.muted }
    # The report's own findings, so the message and the document it carries
    # say the same: a machine that failed and passed afterwards is not listed.
    $mach = @(Get-SbaReportMachines -Data $d)
    $act = Get-SbaComplianceActions -Data $d
    $find = @(Get-SbaReportFindings -Data $d -Machines $mach -Actions $act)
    $fails = ((@($find | Select-Object -First 8) | ForEach-Object {
        $nm = ((@($_.Names | Select-Object -First 5 | ForEach-Object { & $enc $_ }) -join ', ') + $(if ($_.Names.Count -gt 5) { ' and {0} more' -f ($_.Names.Count - 5) }))
        '<tr><td width="20" valign="top" style="padding:12px 0 11px;border-bottom:1px solid {0}"><span style="display:inline-block;width:10px;height:10px;background:{1}"></span></td><td style="padding:9px 0 10px;border-bottom:1px solid {0};font-size:13px;line-height:1.5"><b>{2}</b>{3}{4}</td></tr>' -f `
            $P.line, $(switch ($_.Tone) { 'crit' { $P.crit } 'warn' { $P.chartWarn } default { '#B4B8C0' } }), (& $enc $_.What),
            $(if ($nm -or $_.Note) { '<div style="font-size:12px;color:' + $P.muted + '">' + ((@($nm, (& $enc $_.Note)) | Where-Object { $_ }) -join '; ') + '</div>' }),
            $(if ($_.Do) { '<div style="font-size:12px">' + (& $enc $_.Do) + '</div>' })
    }) -join '')
    if ($find.Count -gt 8) { $fails += ('<tr><td></td><td style="padding:10px 0;font-size:12.5px;color:{0}">and {1} more, in the attached report.</td></tr>' -f $P.muted, ($find.Count - 8)) }
    $secs = [double[]]@($mach | Where-Object { $_.Proven -and $null -ne $_.Sec } | ForEach-Object { [double]$_.Sec })
    $med = Get-SbaReportPercentile -Values $secs -P .5
    $medT = $(if ($null -eq $med) { '&ndash;' } else { '{0}m {1}s' -f [int][Math]::Floor($med / 60), ([int]$med % 60) })
    $open = $act.Failed.Count + @($mach | Where-Object { $_.State -eq 'open' }).Count
    $label = { param($t) '<div style="font-size:15px;font-weight:700;letter-spacing:-.2px;color:{0};padding-bottom:6px;border-bottom:2px solid {0};margin-bottom:12px">{1}</div>' -f $P.ink, $t }
    $failBlock = if ($fails) { '<tr><td style="padding:26px 32px 0">' + (& $label 'Findings') + '<table role="presentation" width="100%" cellpadding="0" cellspacing="0">' + $fails + '</table></td></tr>' } else { '' }
    # How far the verifications went, in one sentence (25/11/2026).
    $depBlock = ''
    $dep = @(Get-SbaReportDepth -Machines $mach); $depN = [int](($dep | Measure-Object Count -Sum).Sum)
    if ($depN) {
        $dc = @{}; foreach ($x in $dep) { $dc[$x.Key] = $x.Count }
        $depBlock = '<tr><td style="padding:26px 32px 0">' + (& $label 'How far the verifications went') + ('<div style="font-size:13.5px;line-height:1.6;color:{0}">Of the {1} verified, {2} as far as the application, {3} the network (a ping) and {4} the heartbeat; of {5} only the start was seen.</div></td></tr>' -f $P.ink, $depN, $dc.app, $dc.net, $dc.hb, $dc.boot)
    }
    # Sandboxes of the month, in one sentence (20/11/2026); the table is in the report.
    $sbxBlock = ''
    $sbx = $d.Sandboxes
    if ($sbx -and $sbx.Count) {
        $h = { param($s) if ($s -lt 3600) { '{0} min' -f [Math]::Max(1, [Math]::Round($s / 60)) } else { '{0:N1} hours' -f ($s / 3600) } }
        $sbxBlock = '<tr><td style="padding:26px 32px 0">' + (& $label 'Sandboxes') + ('<div style="font-size:13.5px;line-height:1.6;color:{0}">{1} {2} started with {3} {4}, in use for {5} in all{6}. Sandboxes are machines booted on request for someone to work in; they are not verifications and do not count toward coverage.</div>' -f `
            $P.ink, $sbx.Count, $(if ($sbx.Count -eq 1) { 'sandbox was' } else { 'sandboxes were' }), $sbx.Machines, $(if ($sbx.Machines -eq 1) { 'machine' } else { 'machines' }), (& $h $sbx.UpSec),
            $(if ($sbx.NotStarted) { '; <span style="color:{0}">{1} could not be started</span>' -f $P.crit, $sbx.NotStarted } else { '' })) + '</td></tr>'
    }
    return @"
<!doctype html><html><head><meta charset="utf-8"><title>Backup verification report $(& $enc $monthName)</title></head>
<body style="margin:0;padding:0;background:$($P.paper)">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:$($P.paper)"><tr><td align="center" style="padding:28px 12px">
<table role="presentation" width="680" cellpadding="0" cellspacing="0" style="width:100%;max-width:680px;background:#ffffff;border:1px solid $($P.line);font-family:$($P.font);color:$($P.ink)">
  <tr><td bgcolor="$($P.green)" style="background:$($P.green);height:6px;font-size:0;line-height:0">&nbsp;</td></tr>
  <tr><td style="padding:24px 32px 20px;border-bottom:2px solid $($P.ink)">
    <div style="font-size:10.5px;font-weight:700;letter-spacing:.14em;text-transform:uppercase;color:$($P.greenInk)">SureBackup Automation &middot; Monthly verification report</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin-top:8px"><tr>
      <td valign="bottom"><div style="font-size:32px;font-weight:700;letter-spacing:-1px;line-height:1.05;color:$($P.ink)">$(& $enc $monthName)</div>
          <div style="margin-top:12px;font-size:14px;font-weight:700;color:$($P.ink)"><span style="display:inline-block;width:11px;height:11px;background:$toneCol;margin-right:8px"></span>$title</div></td>
      <td align="right" valign="bottom"><div style="font-size:48px;font-weight:600;letter-spacing:-1.5px;line-height:1;color:$($P.ink)">$([Math]::Round($cov))%</div><div style="font-size:9.5px;font-weight:700;letter-spacing:.12em;color:$($P.muted)">COVERAGE</div></td>
    </tr></table>
  </td></tr>
  <tr><td style="padding:0 32px"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-bottom:1px solid $($P.line)"><tr>
    $(& $stat ("$($d.MachinesProven)/$($d.Universe)") 'machines verified' $P.ink)$(& $stat $(if ($d.Verifications) { '{0}%' -f [Math]::Round(($d.Passed + $d.Warned) * 100.0 / $d.Verifications) } else { '&ndash;' }) ('pass rate, {0} runs' -f $d.Runs) $P.ink)$(& $stat $medT 'usual time of one' $P.ink)$(& $stat $open 'failed or not verified' $(if ($open) { $P.crit } else { $P.greenInk }) -Last)
  </tr></table></td></tr>
  <tr><td style="padding:22px 32px 0">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
      <td width="$covW%" bgcolor="$($P.green)" style="background:$($P.green);height:10px;font-size:0;line-height:0">&nbsp;</td>$(if ($rest -gt 0) { "<td width=`"$rest%`" bgcolor=`"$($P.track)`" style=`"background:$($P.track);height:10px;font-size:0;line-height:0`">&nbsp;</td>" })
    </tr></table>
    <div style="font-size:14px;line-height:1.6;color:$($P.ink);margin-top:12px">$($d.MachinesProven) of $($d.Universe) $who were verified: booted from their backups in an isolated lab, and passed their tests, in $(& $enc $monthName)$(if ($d.NotProven.Count) { "; $($d.NotProven.Count) were not" } else { ', every machine in rotation' }).</div>
  </td></tr>
  $depBlock
  $failBlock
  $sbxBlock
  <tr><td style="padding:26px 32px 28px">
    <table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;border-left:3px solid $($P.green);background:$($P.greenBg)"><tr><td style="padding:12px 16px;font-size:13px;line-height:1.55;color:$($P.ink)">
      <b>The full report is attached as a PDF:</b> every machine with its tests, days and last verified backup, verification times, every failure with what to do, labs and runs.
    </td></tr></table>
  </td></tr>
  <tr><td style="padding:14px 32px 20px;border-top:1px solid $($P.line);font-size:11px;color:$($P.faint)">SureBackup Automation v$(& $enc $d.Version) on <b>$(& $enc $d.Server)</b></td></tr>
</table></td></tr></table></body></html>
"@
}

function Find-SbaHeadlessBrowser {
    <#
    .SYNOPSIS
        A Chromium browser that can print a page to PDF, or $null.
    .DESCRIPTION
        Edge first: Windows Server 2022 ships with it, so every supported
        backup server has one without installing anything -- which matters on
        servers with no internet access, where a PDF library could not be
        fetched. Chrome is the fallback.
    #>
    foreach ($p in @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
                     "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
                     "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
                     "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe")) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}

function Export-SbaCompliancePdf {
    <#
    .SYNOPSIS
        The monthly report as a PDF file. Returns its path; the caller deletes it.
    .DESCRIPTION
        The HTML report printed by a headless Edge (or Chrome), so the PDF is
        the very document the console shows, laid out by its print stylesheet
        on A4 with colours kept. A throwaway profile directory keeps the
        headless instance from attaching to a browser the operator has open.
        Throws when no browser is available or it produced nothing.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^\d{4}-\d{2}$')][string]$Month, [int]$TimeoutSec = 90)
    if (-not (Find-SbaHeadlessBrowser)) { throw 'No Microsoft Edge or Google Chrome was found on this server to print the PDF. Open the report and use Save as PDF instead.' }
    return (ConvertTo-SbaPdf -Html (Get-SbaComplianceHtml -Month $Month) -Name ('SureBackup-verification-report-' + $Month) -TimeoutSec $TimeoutSec)
}

function Get-SbaComplianceActions {
    <#
    .SYNOPSIS
        What the month's report says needs action, worked out once for the
        HTML report and the slides.
    .DESCRIPTION
        Action is owed on a machine whose LATEST verdict this month failed
        (one that failed and then passed is fine), on one not verified this
        month, and on one verified against a restore point over a week old. A
        failed machine is listed once, under its failure.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Data)
    $failedNames = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($fm in $Data.FailedMachines) { [void]$failedNames.Add([string]$fm.Name) }
    $failNow = @($Data.FailureDetail | Where-Object { $failedNames.Contains([string]$_.Name) })
    $notProven = @($Data.NotProven | Where-Object { -not $failedNames.Contains([string]$_['name']) })
    $oldRp = @($Data.Machines | Where-Object { $_.Result -ne 'Failed' -and $null -ne $_.RpAgeHours -and $_.RpAgeHours -gt 168 } | Sort-Object RpAgeHours -Descending)
    return [pscustomobject]@{ Failed = $failNow; NotProven = $notProven; OldRp = $oldRp; Count = $failNow.Count + $notProven.Count + $oldRp.Count }
}

function Export-SbaCompliancePptx {
    <#
    .SYNOPSIS
        The monthly report as a PowerPoint deck. Returns its path; the caller
        deletes it.
    .DESCRIPTION
        For the meeting where the month is presented (31/10/2026). Since
        24/11/2026 it is the report in slides: the same head with the picture
        and the figures, the findings, coverage, verification time and backup
        age, the failures, the labs, the pictures, the month day by day, the
        last twelve months, and the machines as the appendix, 15 to a slide
        and at most ten slides. The full evidence stays in the PDF.

        Written as Open XML by hand, so it needs neither Office nor any
        library on the backup server. Text is real text and every shape is a
        plain PowerPoint shape, so the deck can be edited. Segoe UI, because
        the console's fonts are not on the machines that will open it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^\d{4}-\d{2}$')][string]$Month)
    $d = Get-SbaComplianceData -Month $Month
    $act = Get-SbaComplianceActions -Data $d
    $mach = @(Get-SbaReportMachines -Data $d)
    $find = @(Get-SbaReportFindings -Data $d -Machines $mach -Actions $act)
    $spread = Get-SbaReportSpread -Machines $mach
    $openN = @($mach | Where-Object { $_.State -eq 'open' }).Count
    $mixed = [bool]$d.Frequencies
    $shots = @(Get-SbaReportShots -Data $d)
    $ms = { param($q) if ($null -eq $q) { '-' } else { '{0}m {1}s' -f [int][Math]::Floor($q / 60), ([int]$q % 60) } }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $start = [datetime]::ParseExact($Month + '-01', 'yyyy-MM-dd', $inv)
    $monthName = $start.ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-GB'))
    $current = (Get-Date).ToString('yyyy-MM') -eq $Month
    $P = Get-SbaDocPalette
    $hex = { param($c) ([string]$c).TrimStart('#').ToUpperInvariant() }
    $INK = & $hex $P.ink; $MUTED = & $hex $P.muted; $FAINT = & $hex $P.faint; $LINE = & $hex $P.line; $SOFT = & $hex $P.soft
    $GREEN = & $hex $P.green; $GREENINK = & $hex $P.greenInk; $WARN = & $hex $P.warn; $CWARN = & $hex $P.chartWarn; $CRIT = & $hex $P.crit
    $TRACK = & $hex $P.track; $PAPER = & $hex $P.paper; $GREENBG = & $hex $P.greenBg
    $hrs = { param($h) if ($null -eq $h) { '-' } elseif ($h -lt 48) { '{0} h' -f [Math]::Round($h) } else { '{0} days' -f [Math]::Round($h / 24) } }
    $x = { param($s) [System.Security.SecurityElement]::Escape([string]$s) }
    $nm = { param($s, [int]$n) $t = [string]$s; if ($t.Length -le $n) { $t } else { $t.Substring(0, $n - 1) + '…' } }
    $clip = { param([string]$s, [int]$n) if ($s.Length -le $n) { $s } else { $s.Substring(0, $s.LastIndexOf(' ', $n - 1) + 1).TrimEnd(' ', ',', ';', ':') + '…' } }
    $E = 9525   # EMU per pixel, on a 1280 x 720 grid

    # ---- shapes ---------------------------------------------------------------
    $script:pptxId = 2
    $run = { param([string]$t, [double]$sz, [string]$c = $INK, [bool]$b = $false)
        '<a:r><a:rPr lang="en-GB" sz="{0}" b="{1}" dirty="0"><a:solidFill><a:srgbClr val="{2}"/></a:solidFill><a:latin typeface="Segoe UI"/><a:cs typeface="Segoe UI"/></a:rPr><a:t>{3}</a:t></a:r>' -f `
            [int]($sz * 100), $(if ($b) { 1 } else { 0 }), $c, (& $x $t) }
    $para = { param([string[]]$runs, [string]$algn = 'l', [double]$after = 0)
        '<a:p><a:pPr algn="{0}"><a:spcBef><a:spcPts val="0"/></a:spcBef><a:spcAft><a:spcPts val="{1}"/></a:spcAft></a:pPr>{2}<a:endParaRPr lang="en-GB" dirty="0"/></a:p>' -f $algn, [int]($after * 100), ($runs -join '') }
    $box = { param([double]$l, [double]$t, [double]$w, [double]$h, [string]$fill = '', [string]$paras = '', [string]$anchor = 't', [string]$line = '', [string]$geom = 'rect')
        $id = $script:pptxId++
        $f = if ($fill) { '<a:solidFill><a:srgbClr val="' + $fill + '"/></a:solidFill>' } else { '<a:noFill/>' }
        $ln = if ($line) { '<a:ln w="12700"><a:solidFill><a:srgbClr val="' + $line + '"/></a:solidFill></a:ln>' } else { '<a:ln><a:noFill/></a:ln>' }
        $body = if ($paras) { $paras } else { '<a:p><a:endParaRPr lang="en-GB" dirty="0"/></a:p>' }
        '<p:sp><p:nvSpPr><p:cNvPr id="{0}" name="Shape {0}"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="{1}" y="{2}"/><a:ext cx="{3}" cy="{4}"/></a:xfrm><a:prstGeom prst="{9}"><a:avLst/></a:prstGeom>{5}{6}</p:spPr><p:txBody><a:bodyPr wrap="square" lIns="0" tIns="0" rIns="0" bIns="0" anchor="{7}"><a:noAutofit/></a:bodyPr><a:lstStyle/>{8}</p:txBody></p:sp>' -f `
            $id, [long]($l * $E), [long]($t * $E), [long]([Math]::Max(1, $w) * $E), [long]([Math]::Max(1, $h) * $E), $f, $ln, $anchor, $body, $geom }
    $text = { param([double]$l, [double]$t, [double]$w, [double]$h, [string]$s, [double]$sz, [string]$c = $INK, [bool]$b = $false, [string]$algn = 'l', [string]$anchor = 't')
        & $box $l $t $w $h '' (& $para @(& $run $s $sz $c $b) $algn) $anchor }
    # A picture, cut to fill its frame. Each file is in the package once.
    $media = New-Object System.Collections.Generic.List[string]
    $jpegSize = { param([string]$path)
        $by = [IO.File]::ReadAllBytes($path); $q = 2
        while ($q -lt $by.Length - 9) {
            if ($by[$q] -ne 0xFF) { $q++; continue }
            $mk = $by[$q + 1]
            if ($mk -ge 0xC0 -and $mk -le 0xCF -and $mk -notin 0xC4, 0xC8, 0xCC) { return @(([int]$by[$q + 7] * 256 + $by[$q + 8]), ([int]$by[$q + 5] * 256 + $by[$q + 6])) }
            $q += 2 + [int]$by[$q + 2] * 256 + $by[$q + 3]
        }
        return @(4, 3) }
    $pic = { param([string]$path, [double]$l, [double]$t, [double]$w, [double]$h, [string]$alt, [double]$at = 0.0)
        $n = $media.IndexOf($path); if ($n -lt 0) { [void]$media.Add($path); $n = $media.Count - 1 }
        $sz = & $jpegSize $path; $have = [double]$sz[0] / $sz[1]; $need = $w / $h
        $cl = 0; $cr = 0; $ctp = 0; $cb = 0
        if ($have -gt $need) { $cut = 1 - $need / $have; $cr = $cut } else { $cut = 1 - $have / $need; $ctp = $cut * $at; $cb = $cut * (1 - $at) }
        $id = $script:pptxId++
        '<p:pic><p:nvPicPr><p:cNvPr id="{0}" name="Picture {0}" descr="{1}"/><p:cNvPicPr><a:picLocks noChangeAspect="1"/></p:cNvPicPr><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed="rIdImg{2}"/><a:srcRect l="{3}" t="{4}" r="{5}" b="{6}"/><a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr><a:xfrm><a:off x="{7}" y="{8}"/><a:ext cx="{9}" cy="{10}"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr></p:pic>' -f `
            $id, (& $x $alt), ($n + 1), [int]($cl * 100000), [int]($ctp * 100000), [int]($cr * 100000), [int]($cb * 100000), [long]($l * $E), [long]($t * $E), [long]($w * $E), [long]($h * $E) }
    $kicker = { param([string]$s) (& $asTitle (& $text 64 46 1152 44 $s 26 $INK $true)) + (& $box 64 96 1152 2 $INK) }
    # A real title placeholder (23/11/2026): PowerPoint's outline, a screen
    # reader and "Go to slide" name each slide by it, where a plain text box
    # left every slide called "Slide 1", "Slide 2". Looks exactly the same.
    $asTitle = { param([string]$xml) $i = $xml.IndexOf('<p:cNvSpPr/><p:nvPr/>'); if ($i -lt 0) { return $xml }
        $xml.Substring(0, $i) + '<p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="title"/></p:nvPr>' + $xml.Substring($i + '<p:cNvSpPr/><p:nvPr/>'.Length) }
    $title = { param([string]$s) & $text 64 108 1152 26 $s 15 $INK $true }
    $footer = { param([int]$n)
        (& $box 64 664 1152 1 $LINE) +
        (& $text 64 674 800 18 ('SureBackup Automation  ·  Backup verification report  ·  {0}' -f $monthName) 9 $FAINT) +
        (& $text 1016 674 200 18 '{NO} / {TOTAL}' 9 $FAINT $false 'r') }   # filled in once the slides are in order
    $top = { & $box 0 0 1280 8 $GREEN }

    $cov = [double]$d.CoveragePct
    $who = 'machines in rotation'
    $tone = if ($cov -ge 95 -and $d.FailedMachines.Count -eq 0) { 'ok' } elseif ($cov -ge 75) { 'warn' } else { 'crit' }
    $toneCol = @{ ok = $GREEN; warn = $WARN; crit = $CRIT }[$tone]
    $verdict = switch ($tone) { 'ok' { 'Fully verified' } 'warn' { 'Mostly verified' } default { 'Attention needed' } }
    $gaps = @($(if ($act.Failed.Count) { '{0} ended the month on a failed verification' -f $act.Failed.Count }),
              $(if ($act.NotProven.Count) { '{0}{1} {2}' -f $act.NotProven.Count, $(if ($act.Failed.Count) { ' more' } else { '' }), $(if ($current) { $(if ($act.NotProven.Count -eq 1) { 'is still to verify' } else { 'are still to verify' }) } else { $(if ($act.NotProven.Count -eq 1) { 'was not verified as planned' } else { 'were not verified as planned' }) }) })) | Where-Object { $_ }
    $lead = if ($d.Universe -eq 0) { 'No machine was in rotation this month.' }
            else { ('{0} of {1} {2} were verified: booted from their own backups in an isolated lab, and passed their tests.' -f $d.MachinesProven, $d.Universe, $who) +
                   $(if (-not @($gaps).Count) { ' That is every machine in rotation.' } else { ' ' + (@($gaps) -join '; ') + '.' }) }

    $slides = New-Object System.Collections.Generic.List[string]

    # 1. the report's head: what it covers, a machine's own screen, the figures
    $labN = @($d.Labs).Count; $hero = @($shots | Where-Object { $_.Result -in @('Success', 'Warning') -and $_.Len -gt 15000 }) | Select-Object -First 1
    $s = (& $box 0 0 1280 400 '000000')
    if ($hero) {
        $hf = Get-SbaScreenFacts -RunVmId $hero.Id
        $s += (& $pic $hero.Path 740 8 540 392 ('The screen of ' + $hero.Name + ' in the lab') 0.7) + (& $box 972 346 308 54 '000000') +
              (& $box 986 354 290 40 '' ((& $para @((& $run $hero.Name 11 'FFFFFF' $true), (& $run (' in the lab, ' + $hf.Taken) 11 'C9CDD3'))) + $(if ($hf.RestorePoint) { & $para @(& $run ('from its restore point of ' + $hf.RestorePoint) 11 'C9CDD3') } else { '' })) 't')
    }
    $s += (& $top) + (& $asTitle (& $text 64 64 660 56 'Backup verification report' 38 'FFFFFF' $true)) +
          (& $text 64 130 660 28 ('{0}, {1} to {2}{3}' -f $monthName, (Format-SbaDisplayDay $d.PeriodStart), (Format-SbaDisplayDay $(if ($current) { (Get-Date).ToString('yyyy-MM-dd') } else { $d.PeriodEnd })), $(if ($current) { ', month in progress' } else { '' })) 15 'C9CDD3')
    $fy = 254
    foreach ($q in @(@('Backup server', [string]$d.Server),
                     @('Scope', ('{0} machines{1}' -f $d.Universe, $(if ($mixed) { ': {0} More often ({1}× a cycle), {2} Standard' -f $d.Frequencies.often.Due, $d.OftenTimes, $d.Frequencies.normal.Due } else { '' }))),
                     @('Method', ('{0} runs, {1} verifications in {2} virtual lab{3}' -f $d.Runs, $d.Verifications, $labN, $(if ($labN -eq 1) { '' } else { 's' }))),
                     @('Generated', ((Get-Date).ToString('dd/MM/yyyy HH:mm', $inv) + ', SureBackup Automation v' + $d.Version)))) {
        $s += (& $text 64 $fy 130 20 $q[0] 12 '9BA0A8') + (& $text 196 $fy 530 20 $q[1] 12 'FFFFFF'); $fy += 28 }
    $passN = [int]$d.Passed + [int]$d.Warned; $needsSub = (('{0} failed, {1} ' + $(if ($current) { 'still to verify' } else { 'not verified as planned' })) -f $act.Failed.Count, $openN)
    $figs = @(, @('Verified', ([string]$d.MachinesProven), (' of {0}' -f $d.Universe), ('{0}% of the machines. {1}' -f [Math]::Round($cov), $verdict), (@{ ok = $GREENINK; warn = $WARN; crit = $CRIT }[$tone])))
    if ($mixed) {
        $figs += , @('More often', ([string]$d.Frequencies.often.Ok), (' of {0}' -f $d.Frequencies.often.Due), ('verified as often as planned, {0}× a cycle' -f $d.OftenTimes), $INK)
        $figs += , @('Standard', ([string]$d.Frequencies.normal.Ok), (' of {0}' -f $d.Frequencies.normal.Due), 'verified this month', $INK) }
    $figs += , @('Pass rate', $(if ($d.Verifications) { '{0}%' -f [Math]::Round($passN * 100.0 / $d.Verifications) } else { '–' }), '', ('{0} passed, {1} failed' -f $passN, $d.Failed), $INK)
    $figs += , @('A verification takes', $(if ($null -ne $spread.Usual) { & $ms $spread.Usual } else { '–' }), '', $(if ($spread.Longest.Count) { 'usually; the longest took {0}' -f (& $ms $spread.Longest[0].Sec) } else { '' }), $INK)
    $figs += , @('Last verified backup', $(if ($null -ne $spread.UsualAge) { & $hrs $spread.UsualAge } else { '–' }), '', $(if ($spread.Oldest.Count) { 'old, usually; the oldest {0}' -f (& $hrs $spread.Oldest[0].AgeH) } else { '' }), $INK)
    $figs += , @('Open', ([string]($act.Failed.Count + $openN)), '', $needsSub, $(if ($act.Failed.Count + $openN) { $CRIT } else { $GREENINK }))
    $fw = 1152.0 / $figs.Count
    for ($i = 0; $i -lt $figs.Count; $i++) {
        $l = 64 + $i * $fw; $q = $figs[$i]
        if ($i) { $s += (& $box ($l - 12) 428 1 136 $LINE) }
        $s += (& $text $l 428 ($fw - 16) 20 $q[0] 11.5 $INK $true) +
              (& $box $l 450 ($fw - 10) 46 '' (& $para @((& $run $q[1] 25 $q[4] $true), (& $run $q[2] 13 $MUTED))) 't') + (& $box $l 504 ($fw - 24) 60 '' (& $para @(& $run $q[3] 10.5 $MUTED)) 't') }
    $s += (& $box 64 580 1152 2 $INK) + (& $text 64 596 1152 44 $lead 14 $INK) + (& $footer 1)
    [void]$slides.Add($s)

    # 1b. the last twelve months: the report's chart, drawn in shapes so it can be edited
    $tr = $null
    try { $tr = Get-SbaTrends -Months 12 -EndMonth $Month } catch { Write-SbaLogWarn -Component 'Report' -Message 'The 12-month slide could not be built' -Context @{ error = $_.Exception.Message } }
    if ($tr -and @($tr.Months).Count) {
        $tm = @($tr.Months); $monthN = $tm.Count
        $cL = 120.0; $cR = 1160.0; $cT = 218.0; $cH = 252.0; $slotW = ($cR - $cL) / $monthN; $barW = [Math]::Min(52.0, $slotW * 0.62)
        $topV = 0; foreach ($m in $tm) { $estN = if ($null -ne $m.Estate) { [int]$m.Estate } else { 0 }; $topV = [Math]::Max([Math]::Max($topV, $estN), [int]$m.MachinesVerified) }
        $want = [Math]::Max(5, $topV * 1.4); $mag = [Math]::Pow(10, [Math]::Floor([Math]::Log10($want))); $nice = $mag
        foreach ($k in 1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10) { if ($mag * $k -ge $want) { $nice = $mag * $k; break } }
        $yM = { param($v) $cT + $cH - ([double]$v / $nice) * $cH }
        $yP = { param($v) $cT + $cH - ([double]$v / 100) * $cH }
        $lineShape = { param([double]$x1, [double]$y1, [double]$x2, [double]$y2, [string]$c)
            $id = $script:pptxId++
            $flip = if ($y2 -lt $y1) { ' flipV="1"' } else { '' }
            '<p:cxnSp><p:nvCxnSpPr><p:cNvPr id="{0}" name="Line {0}"/><p:cNvCxnSpPr/><p:nvPr/></p:nvCxnSpPr><p:spPr><a:xfrm{1}><a:off x="{2}" y="{3}"/><a:ext cx="{4}" cy="{5}"/></a:xfrm><a:prstGeom prst="line"><a:avLst/></a:prstGeom><a:ln w="28575" cap="rnd"><a:solidFill><a:srgbClr val="{6}"/></a:solidFill></a:ln></p:spPr></p:cxnSp>' -f `
                $id, $flip, [long]([Math]::Min($x1, $x2) * $E), [long]([Math]::Min($y1, $y2) * $E), [long]([Math]::Abs($x2 - $x1) * $E), [long]([Math]::Abs($y2 - $y1) * $E), $c }
        $s = (& $top) + (& $kicker 'The last 12 months') + (& $title 'Machines, tested machines and pass rate') +
             (& $text 64 138 1100 20 'Month by month: the machines in the estate, the machines tested, and the share of tests that passed.' 12 $MUTED)
        # legend
        $s += (& $box 120 187 12 10 $TRACK '' 't' $FAINT) + (& $text 138 181 190 18 'Machines in the estate' 10.5 $INK) +
              (& $box 330 187 12 10 $GREEN) + (& $text 348 181 150 18 'Machines tested' 10.5 $INK) +
              (& $box 500 186 12 12 'FFFFFF' '' 't' $INK 'ellipse') + (& $text 518 181 260 18 'Pass rate (right scale)' 10.5 $INK)
        # grid and scales
        foreach ($g in 0, 0.5, 1) {
            $y = & $yM ($nice * $g)
            $s += (& $box $cL $y ($cR - $cL) $(if ($g -eq 0) { 1.5 } else { 1 }) $(if ($g -eq 0) { $INK } else { $SOFT })) +
                  (& $text 64 ($y - 8) 50 16 ([string][Math]::Round($nice * $g)) 10 $MUTED $false 'r') +
                  (& $text ($cR + 8) ($y - 8) 50 16 ('{0}%' -f [int](100 * $g)) 10 $MUTED)
        }
        $pts = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $monthN; $i++) {
            $m = $tm[$i]; $cx = $cL + $slotW * ($i + 0.5); $x0 = $cx - $barW / 2
            $est = $m.Estate; $ver = [int]$m.MachinesVerified
            if ($null -ne $est -and $est -gt 0) {
                $ye = & $yM $est
                $s += (& $box $x0 $ye $barW ($cT + $cH - $ye) $TRACK '' 't' $FAINT) + (& $text ($cx - 30) ($ye - 20) 60 16 ([string]$est) 10 $MUTED $false 'ctr')
            }
            if ($ver -gt 0) {
                $yv = & $yM $ver
                $s += (& $box ($x0 + $barW * 0.18) $yv ($barW * 0.64) ($cT + $cH - $yv) $GREEN)
                if (($cT + $cH - $yv) -ge 18) { $s += (& $text ($cx - 30) ($cT + $cH - 20) 60 16 ([string]$ver) 10 'FFFFFF' $true 'ctr') }
            }
            $lab = [datetime]::ParseExact($m.Month + '-01', 'yyyy-MM-dd', $inv)
            $s += (& $text ($cx - 36) ($cT + $cH + 8) 72 16 $lab.ToString('MMM', [Globalization.CultureInfo]::GetCultureInfo('en-GB')) 10.5 $INK $true 'ctr')
            if ($lab.Month -eq 1 -or $i -eq 0) { $s += (& $text ($cx - 36) ($cT + $cH + 24) 72 14 ([string]$lab.Year) 9 $MUTED $false 'ctr') }
            if ($null -ne $m.PassRatePct) { [void]$pts.Add([pscustomobject]@{ I = $i; X = $cx; Y = (& $yP $m.PassRatePct); V = [double]$m.PassRatePct }) }
        }
        for ($j = 1; $j -lt $pts.Count; $j++) { if ($pts[$j].I -eq $pts[$j - 1].I + 1) { $s += (& $lineShape $pts[$j - 1].X $pts[$j - 1].Y $pts[$j].X $pts[$j].Y $INK) } }
        foreach ($pt in $pts) {
            $col = if ($pt.V -ge 95) { $GREEN } elseif ($pt.V -ge 75) { $CWARN } else { $CRIT }
            $s += (& $box ($pt.X - 6) ($pt.Y - 6) 12 12 'FFFFFF' '' 't' $col 'ellipse') + (& $text ($pt.X - 30) ($pt.Y - 26) 60 16 ('{0}%' -f [Math]::Round($pt.V)) 10 $INK $true 'ctr')
        }
        # four figures
        $with = @($tm | Where-Object { $_.Verifications -gt 0 }); $vs = 0; $ps = 0
        foreach ($m in $with) { $vs += [int]$m.Verifications; $ps += [int]$m.Passed + [int]$m.Warned }
        $shares = @($tm | Where-Object { $null -ne $_.Estate -and $_.Estate -gt 0 -and $_.MachinesVerified -gt 0 } | ForEach-Object { 100.0 * $_.MachinesVerified / $_.Estate })
        $avgShare = if ($shares.Count) { [Math]::Round(($shares | Measure-Object -Average).Average) } else { $null }
        $tileDef = @(
            @('Machines now', $(if ($null -ne $tm[$monthN - 1].Estate) { [string]$tm[$monthN - 1].Estate } else { '-' }), 'in the estate'),
            @('Tested in a month', $(if ($null -ne $avgShare) { "$avgShare%" } else { '-' }), 'of the estate, on average'),
            @('Pass rate', $(if ($vs) { '{0}%' -f [Math]::Round(100.0 * $ps / $vs) } else { '-' }), ('over {0:N0} verifications' -f $vs)),
            @('Months with verifications', ('{0} of {1}' -f $with.Count, $monthN), 'in this period'))
        for ($t = 0; $t -lt 4; $t++) {
            $l = 64 + $t * 288
            $s += (& $box $l 536 270 2 $INK) + (& $text $l 546 270 16 $tileDef[$t][0] 9.5 $MUTED $true) + (& $text $l 562 270 36 $tileDef[$t][1] 24 $INK $true) + (& $text $l 600 270 16 $tileDef[$t][2] 10.5 $MUTED)
        }
        $s += (& $text 64 626 1152 16 'Earlier months count each machine from when it was first seen until it was last seen; the size of the estate at the time was not recorded.' 9 $FAINT) + (& $footer 2)
        [void]$slides.Add($s)
    }

    # 3. coverage: one bar, then by how often and by job, as the report has it
    $nOk = @($mach | Where-Object Proven).Count; $nFail = @($mach | Where-Object { -not $_.Proven -and $_.State -eq 'failed' }).Count; $nOpen = $mach.Count - $nOk - $nFail
    $openWord = $(if ($current) { 'still to verify' } else { 'not verified as planned' })
    $s = (& $top) + (& $kicker 'Coverage') + (& $title ('{0} of {1} machines verified' -f $nOk, $mach.Count)) +
         (& $text 64 136 1152 20 'A machine is verified when its backup started in the lab and passed its tests this month.' 12 $MUTED)
    if ($mach.Count) {
        $bx = 64.0; $segs = @(@($nOk, $GREENINK, 'verified'), @($nFail, $CRIT, 'failed'), @($nOpen, 'D3D6DB', $openWord)); $kx = 64.0
        foreach ($q in $segs) { if ($q[0]) { $w = 1152.0 * $q[0] / $mach.Count; $s += (& $box $bx 168 ([Math]::Max(3, $w - 2)) 34 $q[1]); $bx += $w } }
        foreach ($q in $segs) { $s += (& $box $kx 219 12 12 $q[1]) + (& $box ($kx + 20) 211 220 28 '' (& $para @((& $run ([string]$q[0]) 16 $INK $true), (& $run (' ' + $q[2]) 12.5 $MUTED))) 't'); $kx += 60 + 8.2 * ($q[2].Length + ([string]$q[0]).Length) }
        try {
            $psM = $start.AddMonths(-1)
            $had = [int](Invoke-SbaDbScalar -Sql "SELECT COUNT(*) FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE rv.result IN ('Success','Warning','Failed') AND r.run_date >= @f AND r.run_date <= @t;" -Params @{ f = $psM.ToString('yyyy-MM-dd'); t = $start.AddDays(-1).ToString('yyyy-MM-dd') })
            if ($had) { $po = Get-SbaMonthOnTime -Start $psM; $s += (& $text 816 214 400 20 ('{0}: {1} of {2} verified' -f $psM.ToString('MMMM', [Globalization.CultureInfo]::GetCultureInfo('en-GB')), $po.Ok.Count, $po.Due.Count) 12.5 $MUTED $false 'r') }
        } catch { Write-SbaLogWarn -Component 'Report' -Message 'The month before could not be counted' -Context @{ error = $_.Exception.Message } }
    }
    $cvLine = { param([double]$y, [string]$label, [int]$ok, [int]$n, [int]$fl, [int]$op, [double]$h)
        $pc = $(if ($n) { [Math]::Round($ok * 100.0 / $n) } else { 0 }); $col = $(if ($pc -ge 80) { $GREENINK } elseif ($pc -ge 50) { $CWARN } else { $CRIT }); $m = $y + $h / 2
        (& $text 64 ($m - 11) 410 22 (& $nm $label 52) 12.5 $INK $true) + (& $text 474 ($m - 11) 110 22 ('{0} of {1}' -f $ok, $n) 12.5 $INK $false 'r') +
        (& $box 606 ($m - 5) 330 10 $TRACK) + $(if ($ok) { & $box 606 ($m - 5) ([Math]::Max(2, 330.0 * [Math]::Min(100, $pc) / 100)) 10 $col } else { '' }) + (& $text 944 ($m - 11) 60 22 ('{0}%' -f $pc) 12.5 $INK $true 'r') +
        (& $text 1010 ($m - 11) 80 22 ([string]$fl) 12.5 $(if ($fl) { $CRIT } else { $FAINT }) $false 'r') + (& $text 1096 ($m - 11) 120 22 ([string]$op) 12.5 $(if ($op) { $WARN } else { $FAINT }) $false 'r') + (& $box 64 ($y + $h) 1152 1 $SOFT) }
    $cvHead = { param([double]$y, [string]$label) (& $text 64 $y 400 18 $label 11 $MUTED $true) + (& $text 474 $y 110 18 'Verified' 11 $MUTED $true 'r') + (& $text 1010 $y 80 18 'Failed' 11 $MUTED $true 'r') + (& $text 1096 $y 120 18 $(if ($current) { 'Still to verify' } else { 'Not as planned' }) 11 $MUTED $true 'r') + (& $box 64 ($y + 20) 1152 1 $INK) }
    $cvOf = { param($l) $l = @($l); $k1 = @($l | Where-Object Proven).Count; $k2 = @($l | Where-Object { -not $_.Proven -and $_.State -eq 'failed' }).Count; @($k1, $l.Count, $k2, ($l.Count - $k1 - $k2)) }
    $y = 256.0
    $dep = @(Get-SbaReportDepth -Machines $mach)
    if ([int](($dep | Measure-Object Count -Sum).Sum)) {
        $s += (& $text 64 252 1152 20 ('How far the verifications went: {0}' -f (@($dep | Sort-Object { -[array]::IndexOf(@('boot', 'hb', 'net', 'app'), $_.Key) } | ForEach-Object { '{0} {1}' -f $_.Count, $_.Label }) -join ', ')) 12.5 $INK)
        $y = 284.0
    }
    if ($mixed) {
        $s += (& $cvHead $y 'By how often'); $y += 22
        foreach ($q in @(@(('More often, {0}× a cycle' -f $d.OftenTimes), $true), @('Standard, once a month', $false))) { $want = $q[1]; $c4 = & $cvOf @($mach | Where-Object { $_.Often -eq $want }); $s += (& $cvLine $y $q[0] $c4[0] $c4[1] $c4[2] $c4[3] 30); $y += 30 }
        $y += 20 }
    $jobG = @($mach | Group-Object Job | Sort-Object @{ Expression = { @($_.Group | Where-Object { $_.Proven }).Count / [double]$_.Count } }, @{ Expression = { $_.Count }; Descending = $true })
    $s += (& $cvHead $y 'By backup job, least covered first'); $y += 22
    $jMax = [int][Math]::Floor((640 - $y) / 28); $jShow = $(if ($jobG.Count -gt $jMax) { $jMax - 1 } else { $jobG.Count })
    foreach ($q in @($jobG | Select-Object -First $jShow)) { $c4 = & $cvOf $q.Group; $s += (& $cvLine $y $q.Name $c4[0] $c4[1] $c4[2] $c4[3] 28); $y += 28 }
    if ($jobG.Count -gt $jShow) { $s += (& $text 64 ($y + 5) 800 18 ('{0} more jobs in the full report.' -f ($jobG.Count - $jShow)) 11 $FAINT) }
    if (-not $mach.Count) { $s += (& $text 64 ($y + 8) 800 20 'No machine is in rotation.' 13 $FAINT) }
    $s += (& $footer 4)
    [void]$slides.Add($s)

    # 3b. the More often machines (23/11/2026), as in the report: only in a
    # month with any behind plan. How many passed as often as planned, then one
    # line for each that did not, with its days.
    $om = @($d.OftenMachines)
    # (A machine that failed is already on the slide before.)
    $failedN = @($act.Failed | ForEach-Object { [string]$_.Name })
    if ($d.Frequencies -and @($om | Where-Object { -not $_.Ok -and $failedN -notcontains $_.Name }).Count) {
        $plain = { param($t) [System.Net.WebUtility]::HtmlDecode([string]$t) }
        $okN = @($om | Where-Object { $_.Ok }).Count
        $rngs = @($d.PartRanges | ForEach-Object { & $plain $_ })
        $jn = { param($xs, $w) $xs = @($xs); if ($xs.Count -le 1) { $xs -join '' } else { ($xs[0..($xs.Count - 2)] -join ', ') + " $w " + $xs[-1] } }
        $miss = @($om | Where-Object { -not $_.Ok })
        $s = (& $top) + (& $kicker 'More often machines') +
             (& $title $(if ($okN -eq $om.Count) { 'All {0} passed as often as planned' -f $okN } else { '{0} of {1} passed as often as planned' -f $okN, $om.Count })) +
             (& $text 64 138 1100 20 (& $plain (Get-SbaOftenIntro -Count $om.Count -Ranges @($d.PartRanges))) 12 $MUTED)
        if ($miss.Count) {
            $s += (& $text 64 196 600 16 'Not as often as planned' 10 $MUTED $true) + (& $box 64 216 1152 1 $INK)
            $mrows = [Math]::Min(9, $miss.Count)
            for ($i = 0; $i -lt $mrows; $i++) {
                $m = $miss[$i]; $y = 224 + $i * 44
                $did = @()
                if (@($m.Pass).Count) { $did += 'passed on ' + (& $jn @($m.Pass | ForEach-Object { Format-SbaDisplayDay $_ }) 'and') }
                if (@($m.Fail).Count) { $did += 'failed on ' + (& $jn @($m.Fail | ForEach-Object { Format-SbaDisplayDay $_ }) 'and') }
                $what = $(if ($did.Count) { ($did -join ' and ') + '.' } else { 'was not verified this month.' })
                $gap = @(for ($k = 1; $k -le [int]$d.Parts; $k++) { if (@($m.Got) -notcontains $k) { $rngs[$k - 1] } })
                $gapT = $(if (-not $did.Count) { '' } elseif (-not $d.Parts) { 'No pass this month.' } elseif ($gap.Count) { 'No pass in ' + (& $jn $gap 'or') + '.' } else { '' })
                $s += (& $box 64 ($y + 6) 1152 30 '' (& $para @((& $run ((& $nm $m.Name 40) + '  ') 13 $INK $true), (& $run ($what + ' ') 13 $INK), (& $run $gapT 13 $CRIT))) 't') +
                      (& $box 64 ($y + 42) 1152 1 $SOFT)
            }
            if ($miss.Count -gt $mrows) { $s += (& $text 64 (232 + $mrows * 44) 800 20 ('{0} more in the full report.' -f ($miss.Count - $mrows)) 11 $FAINT) }
        } else {
            $s += (& $box 64 210 1152 56 $GREENBG (& $para @(& $run 'Every machine verified More often passed as often as planned.' 14 $GREENINK $true)) 'ctr')
        }
        $s += (& $footer 0)
        [void]$slides.Add($s)
    }


    # 3c. verification time and backup age, in the report's plain bands (24/11/2026)
    if ($spread.Time.Count -or $spread.Age.Count) {
        $s = (& $top) + (& $kicker 'Verification time and backup age') + (& $title $(if ($null -ne $spread.Usual) { 'A verification usually takes {0}' -f (& $ms $spread.Usual) } else { 'How old the last verified backup is' })) +
             (& $text 64 138 1152 20 ('Number of verified machines in each group. Time is in the lab: starting the machine from its backup and running its tests.') 12 $MUTED)
        $panel = { param($l, $head, $bands, $foot)
            $o = (& $text $l 206 540 22 $head 15 $INK $true) + (& $box $l 236 540 1 $INK)
            $mx = [Math]::Max(1, ($bands | Measure-Object Count -Maximum).Maximum); $n = 0
            foreach ($bd in @($bands)) { $y = 252 + $n * 52; $n++
                $o += (& $text $l ($y + 8) 150 20 $bd.Label 12.5 $INK) + (& $box ($l + 160) ($y + 4) 300 26 $SOFT) + $(if ($bd.Count) { & $box ($l + 160) ($y + 4) ([Math]::Max(3, 300.0 * $bd.Count / $mx)) 26 $(if ($bd.Late) { $WARN } else { $GREENINK }) }) + (& $text ($l + 466) ($y + 6) 74 22 ([string]$bd.Count) 15 $INK $true 'r') }
            $o + (& $box $l 530 540 60 '' (& $para @(& $run $foot 12 $MUTED)) 't') }
        $nm3 = { param($l, $f) (@(foreach ($m in @($l)) { '{0} {1}' -f (& $nm $m.Name 28), (& $f $m) }) -join ', ') }
        if ($spread.Time.Count) { $s += (& $panel 64 'How long did a verification take?' $spread.Time ('Longest: ' + (& $nm3 $spread.Longest { param($m) & $ms $m.Sec }))) }
        if ($spread.Age.Count) { $s += (& $panel 676 ('How old is the last verified backup{0}?' -f $(if ($current) { '' } else { ' at month end' })) $spread.Age ('Oldest: ' + (& $nm3 $spread.Oldest { param($m) & $hrs $m.AgeH }))) }
        $s += (& $footer 0)
        [void]$slides.Add($s)
    }

    # 3d. the failures, one block for a cause
    if ($act.Failed.Count) {
        $byName = @{}; foreach ($m in $mach) { $byName[[string]$m.Name] = $m }
        $cause = @($act.Failed | Group-Object { if ($_.Action) { 'a:' + $_.Action } else { 'e:' + (([string]$_.Error) -replace '\d+', '#') } } | Sort-Object Count -Descending)
        $s = (& $top) + (& $kicker 'Failed verifications') + (& $title ('{0} {1} ended the month on a failure' -f $act.Failed.Count, $(if ($act.Failed.Count -eq 1) { 'machine' } else { 'machines' })))
        $y = 154.0; $shown = 0
        foreach ($g in @($cause | Select-Object -First 3)) {
            $bad = @(@(foreach ($f in $g.Group) { $mm = $byName[[string]$f.Name]; if ($mm) { for ($i = 0; $i -lt 6; $i++) { if ([string]$mm.Tests[$i] -eq 'Failed') { ('Heartbeat', 'Ping', 'Application', 'Disk integrity', 'Malware', 'YARA')[$i] } } } }) | Select-Object -Unique)
            $first = $g.Group[0]; $shot = @($g.Group | Where-Object { $_.Screen -and (Test-SbaScreenFileName -Name ([string]$_.Screen)) -and (Test-Path -LiteralPath (Join-Path (Get-SbaScreenDir) $_.Screen)) }) | Select-Object -First 1
            $w = $(if ($shot) { 930 } else { 1152 })
            $who3 = (@($g.Group | Select-Object -First 4 | ForEach-Object { $_.Name + $(if ($_.Date) { ' (' + (Format-SbaDisplayDay $_.Date) + ')' }) }) -join ', ') + $(if ($g.Count -gt 4) { ' and {0} more' -f ($g.Count - 4) } else { '' })
            $s += (& $text 64 $y $w 22 $(if ($bad.Count) { '{0} failed' -f ($bad -join ', ') } else { 'Did not pass' }) 15 $INK $true) + (& $text 64 ($y + 24) $w 20 (& $nm $who3 140) 12 $MUTED) +
                  (& $box 64 ($y + 48) $w 40 (& $hex $P.critBg) (& $para @(& $run ('  ' + (& $clip ([string]$first.Error) $(if ($shot) { 190 } else { 240 }))) 11 $INK)) 'ctr') +
                  $(if ($first.Action) { & $box 64 ($y + 94) $w 46 '' (& $para @(& $run (& $clip ([string]$first.Action) $(if ($shot) { 250 } else { 320 })) 11.5 $INK)) 't' } else { '' })
            if ($shot) { $s += (& $pic (Join-Path (Get-SbaScreenDir) $shot.Screen) 1016 $y 200 125 ('The screen of ' + $shot.Name + ' in the lab')) + (& $text 1016 ($y + 127) 200 14 $shot.Name 9 $MUTED) }
            $y += 160; $shown++
        }
        if ($cause.Count -gt $shown) { $s += (& $text 64 638 900 18 ('{0} more causes in the full report.' -f ($cause.Count - $shown)) 11 $FAINT) }
        $s += (& $footer 0)
        [void]$slides.Add($s)
    }

    # 4. the virtual labs
    $labs = @($d.Labs)
    $lrows = [Math]::Min(8, $labs.Count)
    $s = (& $top) + (& $kicker 'The virtual labs') + (& $title $(if ($labs.Count) { '{0} hours of verification in {1} {2}' -f ([Math]::Round(($labs | Measure-Object BusySec -Sum).Sum / 3600, 1)), $labs.Count, $(if ($labs.Count -eq 1) { 'lab' } else { 'labs' }) } else { 'No lab was used this month' })) +
         (& $text 64 138 900 20 'Each lab: how many machines it tested, how they ended, how long it was busy and how long a machine took.' 12 $MUTED) +
         (& $text 64 196 330 16 'Lab' 10 $MUTED $true) + (& $text 400 196 110 16 'Tested' 10 $MUTED $true 'r') + (& $text 520 196 110 16 'Passed' 10 $MUTED $true 'r') +
         (& $text 640 196 110 16 'Failed' 10 $MUTED $true 'r') + (& $text 760 196 120 16 'Busy' 10 $MUTED $true 'r') + (& $text 890 196 130 16 'Per machine' 10 $MUTED $true 'r') +
         (& $text 1030 196 186 16 'Share' 10 $MUTED $true 'r') + (& $box 64 216 1152 1 $INK)
    $lh = [Math]::Min(52, [Math]::Floor(420 / [Math]::Max(1, $lrows)))
    for ($i = 0; $i -lt $lrows; $i++) {
        $lb = $labs[$i]; $y = 224 + $i * $lh
        $s += (& $text 64 ($y + 4) 330 20 (& $nm $lb.Lab 40) 13 $INK $true) + (& $text 64 ($y + 24) 330 16 (& $nm $lb.Host 52) 10 $FAINT) +
              (& $text 400 ($y + 8) 110 20 ([string]$lb.Verifications) 13 $INK $false 'r') + (& $text 520 ($y + 8) 110 20 ([string]$lb.Passed) 13 $GREENINK $false 'r') +
              (& $text 640 ($y + 8) 110 20 ([string]$lb.Failed) 13 $(if ($lb.Failed) { $CRIT } else { $INK }) $false 'r') +
              (& $text 760 ($y + 8) 120 20 ('{0} h' -f [Math]::Round($lb.BusySec / 3600, 1)) 13 $INK $false 'r') +
              (& $text 890 ($y + 8) 130 20 $(if ($null -ne $lb.AvgMin) { '{0} min' -f $lb.AvgMin } else { '-' }) 13 $INK $false 'r') +
              (& $box 1060 ($y + 13) 110 10 $TRACK) + (& $box 1060 ($y + 13) ([Math]::Max(2, 110 * $lb.SharePct / 100)) 10 $GREEN) +
              (& $text 1176 ($y + 8) 40 20 ('{0}%' -f $lb.SharePct) 12 $INK $true 'r') + (& $box 64 ($y + $lh - 2) 1152 1 $SOFT)
    }
    if ($labs.Count -gt $lrows) { $s += (& $text 64 (232 + $lrows * $lh) 800 20 ('{0} more labs in the full report.' -f ($labs.Count - $lrows)) 11 $FAINT) }
    $s += (& $footer 5)
    [void]$slides.Add($s)

    # 4b. sandboxes (20/11/2026): only in a month that had any. Not verifications.
    $sbx = $d.Sandboxes
    if ($sbx -and $sbx.Count) {
        $sdur = { param($x) if ($null -eq $x -or $x -eq '') { '-' } elseif ($x -lt 3600) { '{0} min' -f [Math]::Max(1, [Math]::Round($x / 60)) } else { '{0:N1} h' -f ($x / 3600) } }
        $srows = @($sbx.Rows | Sort-Object CreatedUtc -Descending | Select-Object -First 8)
        $s = (& $top) + (& $kicker 'Sandboxes') +
             (& $title ('{0} {1} with {2} {3}' -f $sbx.Count, $(if ($sbx.Count -eq 1) { 'sandbox' } else { 'sandboxes' }), $sbx.Machines, $(if ($sbx.Machines -eq 1) { 'machine' } else { 'machines' }))) +
             (& $text 64 138 1152 20 ('Machines booted from backup on request and left running. In use {0}, labs held {1}{2}. Not verifications: they do not count toward coverage.' -f (& $sdur $sbx.UpSec), (& $sdur $sbx.HeldSec), $(if ($sbx.NotStarted) { '; {0} could not be started' -f $sbx.NotStarted } else { '' })) 12 $MUTED) +
             (& $text 64 196 170 16 'Started' 10 $MUTED $true) + (& $text 240 196 250 16 'Lab' 10 $MUTED $true) + (& $text 500 196 330 16 'Machines' 10 $MUTED $true) +
             (& $text 840 196 140 16 'By' 10 $MUTED $true) + (& $text 990 196 130 16 'Result' 10 $MUTED $true) + (& $text 1126 196 90 16 'In use' 10 $MUTED $true 'r') + (& $box 64 216 1152 1 $INK)
        $i = 0
        foreach ($r in $srows) {
            $y = 224 + $i * 50; $i++
            $when = try { ([datetime]::Parse($r.CreatedUtc, $null, 'RoundtripKind')).ToLocalTime().ToString('dd/MM/yyyy HH:mm', $inv) } catch { [string]$r.CreatedUtc }
            $res = switch ($r.Outcome) { 'ready' { @('Was ready', $GREENINK) } 'active' { @('Still running', $INK) } 'early' { @('Stopped early', $MUTED) } default { @('Not started', $CRIT) } }
            $s += (& $text 64 ($y + 8) 170 20 $when 12 $INK) + (& $text 240 ($y + 8) 250 20 (& $nm $r.LabName 32) 12 $INK $true) +
                  (& $text 500 ($y + 8) 330 20 (& $nm ($r.Machines -join ', ') 44) 12 $INK) + (& $text 840 ($y + 8) 140 20 (& $nm $r.CreatedBy 18) 12 $INK) +
                  (& $text 990 ($y + 8) 130 20 $res[0] 12 $res[1] $true) + (& $text 1126 ($y + 8) 90 20 (& $sdur $r.UpSec) 12 $INK $false 'r') + (& $box 64 ($y + 48) 1152 1 $SOFT)
        }
        if ($sbx.Count -gt $srows.Count) { $s += (& $text 64 (232 + $srows.Count * 50) 800 20 ('{0} more in the full report.' -f ($sbx.Count - $srows.Count)) 11 $FAINT) }
        $s += (& $footer 5)
        [void]$slides.Add($s)
    }

    # 4c. screens in the lab: up to eight, the most telling first
    if ($shots.Count) {
        $show = @($shots | Select-Object -First 8)
        $s = (& $top) + (& $kicker 'Screens in the lab') + (& $title ('{0} of {1} machines pictured this month, just before their copy was switched off' -f $show.Count, $shots.Count))
        for ($i = 0; $i -lt $show.Count; $i++) {
            $sf = Get-SbaScreenFacts -RunVmId $show[$i].Id; $l = 64 + ($i % 4) * 292; $y = 156 + [Math]::Floor($i / 4) * 246
            $s += (& $pic $show[$i].Path $l $y 276 172 ('The screen of ' + $show[$i].Name + ' in the lab')) + (& $text $l ($y + 178) 276 18 (& $nm $show[$i].Name 34) 12 $INK $true) +
                  (& $text $l ($y + 197) 276 16 $sf.Taken 10.5 $MUTED) + $(if ($sf.RestorePoint) { & $text $l ($y + 213) 276 16 ('restore point ' + $sf.RestorePoint) 10.5 $MUTED } else { '' }) }
        $s += (& $footer 0)
        [void]$slides.Add($s)
    }

    # 5. the month day by day, as a calendar: the same one the report has,
    # because a bar per day read as noise (31/10/2026).
    $days = @($d.Daily)
    $runDays = @($days | Where-Object { ($_.Passed + $_.Warned + $_.Failed) -gt 0 }).Count
    $s = (& $top) + (& $kicker 'The month, day by day') + (& $title ('{0} verifications on {1} {2}' -f $d.Verifications, $runDays, $(if ($runDays -eq 1) { 'day' } else { 'days' })))
    $lead0 = ([int]$start.DayOfWeek + 6) % 7
    $weeks = [Math]::Ceiling(($lead0 + $days.Count) / 7)
    $gx = 64; $gy = 178; $gap = 6; $cw = (1152 - 6 * $gap) / 7
    $ch = [Math]::Floor((440 - ($weeks - 1) * $gap) / $weeks)
    $wd = 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'
    for ($c = 0; $c -lt 7; $c++) { $s += (& $text ($gx + $c * ($cw + $gap)) ($gy - 22) $cw 16 $wd[$c] 9.5 $FAINT $true) }
    $todayD = (Get-Date).Date
    for ($i = 0; $i -lt $days.Count; $i++) {
        $dd = $days[$i]; $slot = $lead0 + $i
        $l = $gx + ($slot % 7) * ($cw + $gap); $t = $gy + [Math]::Floor($slot / 7) * ($ch + $gap)
        $n = $dd.Passed + $dd.Warned + $dd.Failed
        $future = ([datetime]::ParseExact($dd.Date, 'yyyy-MM-dd', $inv)) -gt $todayD
        $fill = if ($future) { $PAPER } elseif ($dd.Blocked) { (& $hex $P.warnBg) } else { 'FFFFFF' }
        # not $line: PowerShell variables ignore case, and that overwrote $LINE, the rule colour of every later slide's footer
        $cellLine = if ($future) { '' } elseif ($n) { $LINE } else { $SOFT }
        $s += (& $box $l $t $cw $ch $fill '' 't' $cellLine) + (& $text ($l + 8) ($t + 6) 40 14 ([string]$dd.Day) 9.5 $MUTED)
        if (-not $future -and $dd.Blocked) { $s += (& $text ($l + 8) ($t + 24) ($cw - 16) 16 'maintenance' 10 $MUTED) }
        elseif ($n) {
            $s += (& $box ($l + 8) ($t + 20) ($cw - 16) 26 '' (& $para @((& $run ([string]$n) 17 $INK $true), (& $run ' tested' 10 $MUTED))) 't')
            if ($dd.Failed) { $s += (& $text ($l + 8) ($t + 44) ($cw - 16) 14 ('{0} failed' -f $dd.Failed) 9.5 $CRIT $true) }
            $bw = $cw - 16; $bx = $l + 8
            foreach ($part in @(@($dd.Passed, $GREEN), @($dd.Warned, $CWARN), @($dd.Failed, $CRIT))) {
                if ($part[0] -le 0) { continue }
                $w = $bw * $part[0] / $n
                $s += (& $box $bx ($t + $ch - 9) $w 4 $part[1]); $bx += $w
            }
        } elseif (-not $future) { $s += (& $text ($l + 8) ($t + 24) ($cw - 16) 16 'no verification' 9.5 $FAINT) }
    }
    $lg = 64
    foreach ($k in @(@('passed', $GREEN), @('passed with a warning', $CWARN), @('failed', $CRIT), @('maintenance window', (& $hex $P.warnBg)))) {
        $s += (& $box $lg 640 10 10 $k[1] '' 't' $(if ($k[0] -eq 'maintenance window') { $LINE } else { '' })) + (& $text ($lg + 16) 636 200 16 $k[0] 10 $MUTED); $lg += 46 + 6.2 * $k[0].Length
    }
    $s += (& $footer 6)
    [void]$slides.Add($s)

    # 6. the findings, as the report has them
    $s = (& $top) + (& $kicker 'Findings') + (& $title $(if ($find.Count) { '{0} {1}' -f $find.Count, $(if ($find.Count -eq 1) { 'finding' } else { 'findings' }) } else { 'Nothing is open' }))
    if (-not $find.Count) {
        $s += (& $box 64 190 1152 120 $GREENBG (& $para @(& $run 'Every machine was verified this month, none ended on a failure, and no verified backup is too old.' 18 $INK)) 'ctr')
    } else {
        $frows = [Math]::Min(8, $find.Count); $fh = [Math]::Min(62, [Math]::Floor(464 / $frows))
        for ($i = 0; $i -lt $frows; $i++) {
            $f = $find[$i]; $y = 160 + $i * $fh
            $nms = ((@($f.Names | Select-Object -First 4) -join ', ') + $(if ($f.Names.Count -gt 4) { ' and {0} more' -f ($f.Names.Count - 4) }))
            $sub = (@($nms, $f.Note) | Where-Object { $_ }) -join '; '
            $s += (& $box 64 ($y + 10) 10 10 $(switch ($f.Tone) { 'crit' { $CRIT } 'warn' { $CWARN } default { 'B4B8C0' } })) +
                  (& $text 86 ($y + 4) 620 20 (& $nm $f.What 78) 13 $INK $true) + (& $text 86 ($y + 26) 620 18 (& $nm $sub 86) 10.5 $MUTED) +
                  (& $box 730 ($y + 5) 486 46 '' (& $para @(& $run (& $clip $f.Do 160) 11.5 $INK)) 't') + (& $box 64 ($y + $fh - 2) 1152 1 $SOFT)
        }
        if ($find.Count -gt $frows) { $s += (& $text 86 (164 + $frows * $fh) 800 16 ('{0} more in the full report.' -f ($find.Count - $frows)) 10 $FAINT) }
    }
    $s += (& $text 64 640 1152 18 'Every machine with its tests, days and last verified backup, the failures with their errors, the labs and the runs are in the full report (PDF).' 10 $FAINT) + (& $footer 7)
    [void]$slides.Add($s)

    # Appendix: the machines as the report lists them (More often first, failed
    # and not verified first), 15 to a slide, ten slides at most.
    $rank = @{ failed = 0; open = 1; proven = 2 }
    $allM = @($mach | Sort-Object @{ Expression = { -not $_.Often } }, @{ Expression = { $rank[$_.State] } }, Name); $per = 15
    $lastOf = @{}; foreach ($q in @($d.NotProven)) { $lastOf[[int]$q['id']] = [string]$q['last_proven'] }
    $pages = [Math]::Min(10, [Math]::Max(1, [Math]::Ceiling($allM.Count / $per)))
    $dt = { param($u) try { if ($u) { ([datetime]$u).ToLocalTime().ToString('dd/MM/yyyy HH:mm', $inv) } else { '' } } catch { [string]$u } }
    for ($pg = 0; $pg -lt $pages; $pg++) {
        $s = (& $top) + (& $kicker ('Machines' + $(if ($pages -gt 1) { ', {0} of {1}' -f ($pg + 1), $pages } else { '' }))) +
             (& $title ('Every machine in rotation{0}' -f $(if ($allM.Count -gt $pages * $per) { ', the first {0} of {1}; all are in the report' -f ($pages * $per), $allM.Count } else { '' }))) +
             (& $text 84 144 300 16 'Machine' 10.5 $MUTED $true) + (& $text 400 144 290 16 'Backup job' 10.5 $MUTED $true) + (& $text 700 144 100 16 'State' 10.5 $MUTED $true) +
             (& $text 806 144 96 16 'Last tested' 10.5 $MUTED $true) + (& $text 906 144 150 16 'Restore point' 10.5 $MUTED $true) + (& $text 1060 144 76 16 'Age' 10.5 $MUTED $true 'r') + (& $text 1140 144 76 16 'Time' 10.5 $MUTED $true 'r') + (& $box 64 164 1152 1 $INK)
        $rows = @($allM | Select-Object -Skip ($pg * $per) -First $per)
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $m = $rows[$i]; $y = 168 + $i * 30.5
            $st = $(switch ($m.State) { 'failed' { @('Failed', $CRIT) } 'open' { @($(if ($m.Passes) { 'Behind plan' } else { 'Not verified' }), $WARN) } default { @($(if ($m.BootOnly) { 'Booted only' } else { 'Verified' }), $GREENINK) } })
            $s += $(if ($m.Often) { (& $box 64 ($y + 9) 4 12 $INK) + (& $box 70 ($y + 9) 4 12 $INK) } else { & $box 64 ($y + 9) 4 12 'B4B8C0' }) +
                  (& $text 84 ($y + 5) 310 20 (& $nm $m.Name 40) 12 $INK $true) + (& $text 400 ($y + 6) 290 18 (& $nm $m.Job 40) 11 $MUTED) + (& $text 700 ($y + 6) 104 18 $st[0] 11 $st[1] ($m.State -eq 'failed')) +
                  (& $text 806 ($y + 6) 96 18 $(if ($m.Verified) { Format-SbaDisplayDay $m.Verified } else { '' }) 11 $INK) +
                  (& $text 906 ($y + 6) 160 18 $(if ($m.RpUtc) { & $dt $m.RpUtc } elseif (-not $m.Proven) { $lp = $lastOf[[int]$m.Id]; if ($lp) { 'last ' + (Format-SbaDisplayDay $lp) } else { 'never verified' } } else { '' }) 11 $MUTED) +
                  (& $text 1060 ($y + 6) 76 18 $(if ($null -ne $m.AgeH) { & $hrs $m.AgeH } else { '' }) 11 $(if ($m.Late) { $WARN } else { $INK }) $false 'r') +
                  (& $text 1140 ($y + 6) 76 18 $(if ($null -ne $m.Sec) { & $ms $m.Sec } else { '' }) 11 $INK $false 'r') + (& $box 64 ($y + 30) 1152 1 $SOFT)
        }
        if (-not $allM.Count) { $s += (& $text 64 190 800 20 'No machine is in rotation.' 13 $FAINT) }
        $s += $(if ($mixed) { (& $box 64 638 4 12 $INK) + (& $box 70 638 4 12 $INK) + (& $text 82 635 90 18 'More often' 10.5 $MUTED) + (& $box 176 638 4 12 'B4B8C0') + (& $text 188 635 90 18 'Standard' 10.5 $MUTED) } else { '' }) +
              (& $text 300 635 916 18 'Restore point: the newest verified one, or when the machine was last verified.' 10.5 $MUTED $false 'r') + (& $footer (8 + $pg))
        [void]$slides.Add($s)
    }
    # In the report's order, whatever order they were built in.
    $order = @('Backup verification report', 'Coverage', 'Verification time and backup age', 'Findings', 'Failed verifications', 'More often machines', 'The virtual labs', 'Screens in the lab', 'The month, day by day', 'The last 12 months', 'Sandboxes', 'Machines')
    $built = @($slides.ToArray()); $slides = New-Object System.Collections.Generic.List[string]
    foreach ($o in $order) { foreach ($q in $built) { if ($q -match '<p:ph type="title"/>.*?<a:t>([^<]*)</a:t>' -and ($Matches[1] -eq $o -or ($o -eq 'Machines' -and $Matches[1] -like 'Machines,*'))) { [void]$slides.Add($q) } } }
    for ($i = 0; $i -lt $slides.Count; $i++) { $slides[$i] = $slides[$i].Replace('{NO}', [string]($i + 1)).Replace('{TOTAL}', [string]$slides.Count) }

    # Speaker notes (23/11/2026): what to say on each slide, in sentences, from
    # the same figures the slide shows. Recognised by the slide's title.
    $nf = { param($n, [string]$one, [string]$many) '{0} {1}' -f $n, $(if ([int]$n -eq 1) { $one } else { $many }) }
    $labsN = @($d.Labs)
    $noteOf = { param([string]$xml)
        $k = { param([string]$t) $xml -match '<p:ph type="title"/>.*?<a:t>([^<]*)</a:t>' -and $Matches[1].StartsWith((& $x $t)) }
        if (& $k 'Backup verification report') {
            return @($verdict + ' for ' + $monthName + '. ' + $lead.Trim(),
                     $(if ($current) { 'The month is still running; these are the figures so far.' }),
                     'Every machine counted here was booted from its own backup in an isolated Veeam lab, on its own, and passed its tests.') }
        if (& $k 'The last 12 months') {
            return @('Month by month: the machines in the estate, the machines tested, and the share of tests that passed.',
                     'The size of the estate in earlier months is reconstructed from when each machine was first and last seen, so it is an estimate.') }
        if (& $k 'Coverage') {
            $low = @($d.Jobs | Where-Object { $_.Pct -lt 100 } | Select-Object -First 3)
            return @(('{0} verified, {1} failed, {2} {3}.' -f $nOk, $nFail, $nOpen, $openWord),
                     $(if ($low.Count) { 'Least covered jobs: ' + ((@($low | ForEach-Object { '{0} at {1}% ({2} of {3})' -f $_.Job, $_.Pct, $_.Proven, $_.Eligible })) -join '; ') + '.' } else { 'Every job is fully covered.' })) }
        if (& $k 'Failed verifications') {
            return @($act.Failed | Select-Object -First 8 | ForEach-Object { '{0}: {1}' -f $_.Name, $(if ($_.Action) { $_.Action } else { $_.Error }) }) }
        if (& $k 'Screens in the lab') { return @('Each picture is the console of the copy in the isolated lab, taken before it was switched off.') }
        if (& $k 'More often machines') { return @('Machines verified several times a cycle, and the ones that did not pass as often as planned.') }
        if (& $k 'The virtual labs') {
            $top1 = @($labsN | Sort-Object Verifications -Descending | Select-Object -First 1)
            return @($(if ($labsN.Count) { '{0} tested machines this month.' -f (& $nf $labsN.Count 'lab' 'labs') } else { 'No lab verified a machine this month.' }),
                     $(if ($top1.Count) { 'The busiest was {0} with {1}.' -f $top1[0].Lab, (& $nf $top1[0].Verifications 'verification' 'verifications') })) }
        if (& $k 'Sandboxes') {
            return @('Sandboxes are machines booted from backup on request and left running for someone to use.',
                     'They are not verifications and count toward no coverage or pass rate.') }
        if (& $k 'The month, day by day') {
            return @('Each day shows how many machines were tested, and how many of them failed.',
                     $(if (@($d.Windows).Count) { 'Days in a maintenance window are marked: no run was made on them.' }),
                     $(if ($d.Failed) { 'Days with a failure show it in red; the findings say what to do.' })) }
        if (& $k 'Verification time and backup age') {
            return @('Left: how many machines took how long to verify. Right: how old the last verified backup is.',
                     'Measured in the lab; a recovery also depends on the storage and network available then.',
                     $(if ($spread.Oldest.Count) { 'The oldest is ' + $spread.Oldest[0].Name + ', ' + (& $hrs $spread.Oldest[0].AgeH) + '.' })) }
        if (& $k 'Findings') {
            if (-not $find.Count) { return @('Nothing is open this month.') }
            return @($find | ForEach-Object { $_.What + '.' + $(if ($_.Do) { ' ' + $_.Do }) }) }
        if (& $k 'Machines') {
            return @('Every machine in rotation, with its last verdict of the month and its newest verified restore point. More often machines first; failed and not verified before the others.') }
        return @()
    }
    $notes = @(foreach ($sx in $slides) { ((@(& $noteOf $sx) | Where-Object { $_ }) -join "`n") })

    # ---- the package ------------------------------------------------------------
    $ns = 'xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"'
    $hdr = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' + "`r`n"
    $tree = '<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>'
    $rel = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
    $parts = [ordered]@{}
    $ct = '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>' + $(if ($media.Count) { '<Default Extension="jpg" ContentType="image/jpeg"/>' } else { '' }) +
          '<Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>' +
          '<Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/>' +
          '<Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>' +
          '<Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>' +
          '<Override PartName="/ppt/presProps.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presProps+xml"/>' +
          '<Override PartName="/ppt/viewProps.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.viewProps+xml"/>' +
          '<Override PartName="/ppt/tableStyles.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.tableStyles+xml"/>' +
          '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>' +
          '<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>'
    for ($i = 1; $i -le $slides.Count; $i++) { $ct += '<Override PartName="/ppt/slides/slide{0}.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/>' -f $i }
    $ct += '<Override PartName="/ppt/notesMasters/notesMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.notesMaster+xml"/>' +
           '<Override PartName="/ppt/theme/theme2.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>'
    for ($i = 1; $i -le $slides.Count; $i++) { $ct += '<Override PartName="/ppt/notesSlides/notesSlide{0}.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml"/>' -f $i }
    $parts['[Content_Types].xml'] = $ct + '</Types>'
    $parts['_rels/.rels'] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/officeDocument" Target="ppt/presentation.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="' + $rel + '/extended-properties" Target="docProps/app.xml"/></Relationships>'
    $now = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $parts['docProps/core.xml'] = '<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><dc:title>' + (& $x ('Backup verification report ' + $monthName)) + '</dc:title><dc:creator>SureBackup Automation</dc:creator><dcterms:created xsi:type="dcterms:W3CDTF">' + $now + '</dcterms:created><dcterms:modified xsi:type="dcterms:W3CDTF">' + $now + '</dcterms:modified></cp:coreProperties>'
    $parts['docProps/app.xml'] = '<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties"><Application>SureBackup Automation</Application><Slides>' + $slides.Count + '</Slides></Properties>'
    $ids = ''; $prel = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/slideMaster" Target="slideMasters/slideMaster1.xml"/><Relationship Id="rId2" Type="' + $rel + '/theme" Target="theme/theme1.xml"/><Relationship Id="rId3" Type="' + $rel + '/presProps" Target="presProps.xml"/><Relationship Id="rId4" Type="' + $rel + '/viewProps" Target="viewProps.xml"/><Relationship Id="rId5" Type="' + $rel + '/tableStyles" Target="tableStyles.xml"/>'
    for ($i = 1; $i -le $slides.Count; $i++) { $ids += '<p:sldId id="{0}" r:id="rId{1}"/>' -f (255 + $i), (5 + $i); $prel += '<Relationship Id="rId{0}" Type="{1}/slide" Target="slides/slide{2}.xml"/>' -f (5 + $i), $rel, $i }
    $prel += '<Relationship Id="rIdNotes" Type="' + $rel + '/notesMaster" Target="notesMasters/notesMaster1.xml"/>'
    $parts['ppt/presentation.xml'] = '<p:presentation ' + $ns + ' saveSubsetFonts="1"><p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst><p:notesMasterIdLst><p:notesMasterId r:id="rIdNotes"/></p:notesMasterIdLst><p:sldIdLst>' + $ids + '</p:sldIdLst><p:sldSz cx="12192000" cy="6858000"/><p:notesSz cx="6858000" cy="9144000"/></p:presentation>'
    $parts['ppt/_rels/presentation.xml.rels'] = $prel + '</Relationships>'
    $parts['ppt/presProps.xml'] = '<p:presentationPr ' + $ns + '/>'
    $parts['ppt/viewProps.xml'] = '<p:viewPr ' + $ns + '><p:normalViewPr><p:restoredLeft sz="15620"/><p:restoredTop sz="94660"/></p:normalViewPr><p:gridSpacing cx="76200" cy="76200"/></p:viewPr>'
    $parts['ppt/tableStyles.xml'] = '<a:tblStyleLst xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" def="{5C22544A-7EE6-4342-B048-85BDC9FD1C3A}"/>'
    $parts['ppt/slideMasters/slideMaster1.xml'] = '<p:sldMaster ' + $ns + '><p:cSld><p:bg><p:bgPr><a:solidFill><a:srgbClr val="FFFFFF"/></a:solidFill><a:effectLst/></p:bgPr></p:bg><p:spTree>' + $tree + '</p:spTree></p:cSld><p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/><p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst><p:txStyles><p:titleStyle><a:lvl1pPr><a:defRPr sz="3200"><a:latin typeface="Segoe UI"/></a:defRPr></a:lvl1pPr></p:titleStyle><p:bodyStyle><a:lvl1pPr><a:defRPr sz="1800"><a:latin typeface="Segoe UI"/></a:defRPr></a:lvl1pPr></p:bodyStyle><p:otherStyle><a:lvl1pPr><a:defRPr sz="1800"><a:latin typeface="Segoe UI"/></a:defRPr></a:lvl1pPr></p:otherStyle></p:txStyles></p:sldMaster>'
    $parts['ppt/slideMasters/_rels/slideMaster1.xml.rels'] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/slideLayout" Target="../slideLayouts/slideLayout1.xml"/><Relationship Id="rId2" Type="' + $rel + '/theme" Target="../theme/theme1.xml"/></Relationships>'
    $parts['ppt/slideLayouts/slideLayout1.xml'] = '<p:sldLayout ' + $ns + ' type="blank" preserve="1"><p:cSld name="Blank"><p:spTree>' + $tree + '</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>'
    $parts['ppt/slideLayouts/_rels/slideLayout1.xml.rels'] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/slideMaster" Target="../slideMasters/slideMaster1.xml"/></Relationships>'
    $clr = { param($n, $v) '<a:{0}><a:srgbClr val="{1}"/></a:{0}>' -f $n, $v }
    $font = '<a:latin typeface="Segoe UI"/><a:ea typeface=""/><a:cs typeface=""/>'
    $parts['ppt/theme/theme1.xml'] = '<a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="SureBackup"><a:themeElements><a:clrScheme name="SureBackup">' +
        (& $clr 'dk1' $INK) + (& $clr 'lt1' 'FFFFFF') + (& $clr 'dk2' $MUTED) + (& $clr 'lt2' $PAPER) + (& $clr 'accent1' $GREEN) + (& $clr 'accent2' $GREENINK) +
        (& $clr 'accent3' $CWARN) + (& $clr 'accent4' $WARN) + (& $clr 'accent5' $CRIT) + (& $clr 'accent6' $FAINT) + (& $clr 'hlink' $GREENINK) + (& $clr 'folHlink' $MUTED) +
        '</a:clrScheme><a:fontScheme name="SureBackup"><a:majorFont>' + $font + '</a:majorFont><a:minorFont>' + $font + '</a:minorFont></a:fontScheme><a:fmtScheme name="SureBackup"><a:fillStyleLst>' +
        ('<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>' * 3) + '</a:fillStyleLst><a:lnStyleLst>' + ('<a:ln w="6350"><a:solidFill><a:schemeClr val="phClr"/></a:solidFill></a:ln>' * 3) +
        '</a:lnStyleLst><a:effectStyleLst>' + ('<a:effectStyle><a:effectLst/></a:effectStyle>' * 3) + '</a:effectStyleLst><a:bgFillStyleLst>' + ('<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>' * 3) +
        '</a:bgFillStyleLst></a:fmtScheme></a:themeElements><a:objectDefaults/><a:extraClrSchemeLst/></a:theme>'
    for ($i = 1; $i -le $slides.Count; $i++) {
        $parts["ppt/slides/slide$i.xml"] = '<p:sld ' + $ns + '><p:cSld><p:spTree>' + $tree + $slides[$i - 1] + '</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>'
        $parts["ppt/slides/_rels/slide$i.xml.rels"] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/slideLayout" Target="../slideLayouts/slideLayout1.xml"/><Relationship Id="rId2" Type="' + $rel + '/notesSlide" Target="../notesSlides/notesSlide' + $i + '.xml"/>' +
            ((@([regex]::Matches($slides[$i - 1], 'r:embed="rIdImg(\d+)"') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object -Unique) | ForEach-Object { '<Relationship Id="rIdImg' + $_ + '" Type="' + $rel + '/image" Target="../media/image' + $_ + '.jpg"/>' }) -join '') + '</Relationships>'
        $nparas = (@(([string]$notes[$i - 1]) -split "`n" | Where-Object { $_ }) | ForEach-Object { '<a:p><a:r><a:rPr lang="en-GB" sz="1200" dirty="0"/><a:t>' + (& $x $_) + '</a:t></a:r></a:p>' }) -join ''
        if (-not $nparas) { $nparas = '<a:p><a:endParaRPr lang="en-GB" dirty="0"/></a:p>' }
        $parts["ppt/notesSlides/notesSlide$i.xml"] = '<p:notes ' + $ns + '><p:cSld><p:spTree>' + $tree +
            '<p:sp><p:nvSpPr><p:cNvPr id="2" name="Slide Image"/><p:cNvSpPr><a:spLocks noGrp="1" noRot="1" noChangeAspect="1"/></p:cNvSpPr><p:nvPr><p:ph type="sldImg"/></p:nvPr></p:nvSpPr><p:spPr/></p:sp>' +
            '<p:sp><p:nvSpPr><p:cNvPr id="3" name="Notes"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="body" idx="1"/></p:nvPr></p:nvSpPr><p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/>' + $nparas + '</p:txBody></p:sp>' +
            '</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>'
        $parts["ppt/notesSlides/_rels/notesSlide$i.xml.rels"] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/notesMaster" Target="../notesMasters/notesMaster1.xml"/><Relationship Id="rId2" Type="' + $rel + '/slide" Target="../slides/slide' + $i + '.xml"/></Relationships>'
    }
    # The notes pages' master: the slide picture above, the notes below, on A4 portrait.
    $parts['ppt/notesMasters/notesMaster1.xml'] = '<p:notesMaster ' + $ns + '><p:cSld><p:bg><p:bgRef idx="1001"><a:schemeClr val="bg1"/></p:bgRef></p:bg><p:spTree>' + $tree +
        '<p:sp><p:nvSpPr><p:cNvPr id="2" name="Slide Image Placeholder"/><p:cNvSpPr><a:spLocks noGrp="1" noRot="1" noChangeAspect="1"/></p:cNvSpPr><p:nvPr><p:ph type="sldImg" idx="2"/></p:nvPr></p:nvSpPr><p:spPr><a:xfrm><a:off x="381000" y="685800"/><a:ext cx="6096000" cy="3429000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/><a:ln w="12700"><a:solidFill><a:srgbClr val="' + $LINE + '"/></a:solidFill></a:ln></p:spPr></p:sp>' +
        '<p:sp><p:nvSpPr><p:cNvPr id="3" name="Notes Placeholder"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="body" sz="quarter" idx="3"/></p:nvPr></p:nvSpPr><p:spPr><a:xfrm><a:off x="685800" y="4343400"/><a:ext cx="5486400" cy="4114800"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:endParaRPr lang="en-GB"/></a:p></p:txBody></p:sp>' +
        '</p:spTree></p:cSld><p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/>' +
        '<p:notesStyle><a:lvl1pPr marL="0" algn="l"><a:defRPr sz="1200"><a:solidFill><a:schemeClr val="tx1"/></a:solidFill><a:latin typeface="Segoe UI"/><a:cs typeface="Segoe UI"/></a:defRPr></a:lvl1pPr></p:notesStyle></p:notesMaster>'
    $parts['ppt/notesMasters/_rels/notesMaster1.xml.rels'] = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $rel + '/theme" Target="../theme/theme2.xml"/></Relationships>'
    $parts['ppt/theme/theme2.xml'] = $parts['ppt/theme/theme1.xml']

    Add-Type -AssemblyName System.IO.Compression
    $path = Join-Path ([IO.Path]::GetTempPath()) ('sba-report-{0}-{1}.pptx' -f $Month, [guid]::NewGuid().ToString('N').Substring(0, 8))
    $utf8 = [Text.UTF8Encoding]::new($false)
    $fs = [IO.File]::Open($path, [IO.FileMode]::CreateNew)
    try {
        $zip = [IO.Compression.ZipArchive]::new($fs, [IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($k in $parts.Keys) {
                $w = New-Object IO.StreamWriter(($zip.CreateEntry($k, [IO.Compression.CompressionLevel]::Optimal)).Open(), $utf8)
                try { $w.Write($hdr + $parts[$k]) } finally { $w.Dispose() }
            }
            for ($i = 0; $i -lt $media.Count; $i++) {
                $es = ($zip.CreateEntry(('ppt/media/image{0}.jpg' -f ($i + 1)), [IO.Compression.CompressionLevel]::NoCompression)).Open()
                try { $by = [IO.File]::ReadAllBytes($media[$i]); $es.Write($by, 0, $by.Length) } finally { $es.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
    return $path
}

# The monthly e-mail's subject line (31/10/2026). The operator's template
# with {month}, {coverage}, {proven}, {eligible} and {failed} filled in;
# empty means the default.
$script:SbaReportSubjectDefault = 'SureBackup Automation - Backup verification report {month} - {coverage}% coverage, {failed} failed'
function Format-SbaReportSubject {
    [CmdletBinding()]
    param([string]$Template, [Parameter(Mandatory)][string]$Month, [Parameter(Mandatory)]$Data)
    $t = if ($Template -and $Template.Trim()) { $Template.Trim() } else { $script:SbaReportSubjectDefault }
    $s = $t.Replace('{month}', $Month).Replace('{coverage}', [string]$Data.CoveragePct).Replace('{proven}', [string]$Data.MachinesProven).
            Replace('{eligible}', [string]$Data.Universe).Replace('{failed}', [string]$Data.Failed)
    return ($s -replace '[\r\n]+', ' ')
}
function Get-SbaReportSubjectDefault { return $script:SbaReportSubjectDefault }

function Get-SbaReportRecipients {
    <#
    .SYNOPSIS
        Who receives the monthly report: its own list, else the digest's.
    #>
    [CmdletBinding()]
    param()
    $own = @([string](Get-SbaSetting -Key 'report.recipients') -split '[,;\s]+' | Where-Object { $_ })
    if ($own.Count) { return $own }
    return @((Get-SbaSmtpSettings).To | Where-Object { $_ })
}

function Send-SbaComplianceReport {
    <#
    .SYNOPSIS
        Mails the month's report, the full report attached as a PDF.
    .DESCRIPTION
        To the report's own recipients (report.recipients), falling back to
        the digest recipients, unless -To names others; with the subject the
        operator set (report.subject) unless -Subject gives one. When no
        browser can print the PDF the HTML report is attached instead, so the
        mail still goes out. -NoCc leaves the Cc of Notifications out: sent by
        hand, it goes to the recipients named in the dialog only.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidatePattern('^\d{4}-\d{2}$')][string]$Month, [string[]]$To, [string]$Subject, [switch]$NoCc, [string]$CorrelationId)
    $d = Get-SbaComplianceData -Month $Month
    $usual = @(Get-SbaReportRecipients)
    if (-not $To) { $To = $usual }
    # Sent by hand to somebody else, the month has not gone to its usual
    # readers: the automatic e-mail on its chosen day must still go.
    $toUsual = -not @(Compare-Object @($To | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique) @($usual | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object -Unique)).Count
    $file = $null; $named = $null
    try {
        try { $file = Export-SbaCompliancePdf -Month $Month }
        catch {
            Write-SbaLogWarn -Component 'Report' -CorrelationId $CorrelationId -Message 'PDF could not be produced; attaching the HTML report' -Context @{ month = $Month; error = $_.Exception.Message }
            $file = Join-Path ([IO.Path]::GetTempPath()) ('SureBackup-verification-report-{0}.html' -f $Month)
            [IO.File]::WriteAllText($file, (Get-SbaComplianceHtml -Month $Month), [Text.UTF8Encoding]::new($false))
        }
        # The attachment keeps a clean name; the temp file carries a unique suffix.
        $named = Join-Path ([IO.Path]::GetTempPath()) ('sba-mail-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $named -Force | Out-Null
        $clean = Join-Path $named ('SureBackup-verification-report-{0}{1}' -f $Month, [IO.Path]::GetExtension($file))
        Move-Item -LiteralPath $file -Destination $clean -Force
        $file = $clean
        $monthName = ([datetime]::ParseExact($Month + '-01', 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).ToString('MMMM yyyy', [Globalization.CultureInfo]::GetCultureInfo('en-GB'))
        $subject = if ($Subject -and $Subject.Trim()) { ($Subject.Trim() -replace '[\r\n]+', ' ') } else { Format-SbaReportSubject -Template ([string](Get-SbaSetting -Key 'report.subject')) -Month $monthName -Data $d }
        # A mail-safe summary as the body; the full report, charts and all, attached.
        $cc = $(if ($NoCc) { @{ Cc = @() } } else { @{} })
        Send-SbaMail -Subject $subject -HtmlBody (Get-SbaComplianceMailHtml -Month $Month) -To $To @cc -AttachmentPath $file -CorrelationId $CorrelationId
    } finally {
        if ($file)  { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        if ($named) { Remove-Item -LiteralPath $named -Recurse -Force -ErrorAction SilentlyContinue }
    }
    # Only a finished month counts as sent (30/10/2026). A report sent by
    # hand in the middle of the month is a partial one, and marking it sent
    # made the automatic report of the whole month skip it on its day.
    if ($toUsual -and $Month -lt (Get-Date).ToString('yyyy-MM')) {
        try { Set-SbaSetting -Key 'report.lastSentMonth' -Value $Month } catch {}
    }
}

function Get-SbaMonthlyReportMoment {
    <#
    .SYNOPSIS
        The moment this month's report goes out: the chosen day and time.
    .DESCRIPTION
        report.sendDay (1-28, so every month has it) at report.sendTime. A day
        or time that cannot be read falls back to the 1st at 08:00.
    #>
    [CmdletBinding()]
    param([datetime]$Now = (Get-Date))
    $day = 1; $h = 8; $m = 0
    try { $d = [int](Get-SbaSetting -Key 'report.sendDay'); if ($d -ge 1 -and $d -le 28) { $day = $d } } catch {}
    try {
        $t = [string](Get-SbaSetting -Key 'report.sendTime')
        if ($t -match '^\s*([01]?\d|2[0-3]):([0-5]\d)\s*$') { $h = [int]$Matches[1]; $m = [int]$Matches[2] }
    } catch {}
    return (Get-Date -Year $Now.Year -Month $Now.Month -Day $day -Hour $h -Minute $m -Second 0 -Millisecond 0)
}

function Invoke-SbaMonthlyReportIfDue {
    <#
    .SYNOPSIS
        Sends last month's report once, at the chosen day and time, when enabled.
    .DESCRIPTION
        Called from the background inventory task, which runs every five
        minutes whether or not the console is open. Due from the chosen day
        and time of a month, for the month before, once; a failure (or a
        console that was off at that moment) is retried on the next call
        until the month ends, rather than marked sent.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    if (-not [bool](Get-SbaSetting -Key 'report.monthlyEmail')) { return $false }
    $today = Get-Date
    if ($today -lt (Get-SbaMonthlyReportMoment -Now $today)) { return $false }
    $prev = $today.AddMonths(-1).ToString('yyyy-MM')
    if ([string](Get-SbaSetting -Key 'report.lastSentMonth') -eq $prev) { return $false }
    if (-not (Get-SbaSmtpSettings).Host) { return $false }
    # A failing send (SMTP down) is tried again at most once an hour: every
    # attempt renders the whole report as a PDF first.
    $last = $null
    try { $last = [datetime](Get-SbaSetting -Key 'report.lastAttemptUtc') } catch {}
    if ($last -and ([datetime]::UtcNow - $last.ToUniversalTime()).TotalMinutes -lt 55) { return $false }
    try { Set-SbaSetting -Key 'report.lastAttemptUtc' -Value ([datetime]::UtcNow.ToString('o')) } catch {}
    Send-SbaComplianceReport -Month $prev -CorrelationId $CorrelationId
    Write-SbaLogInfo -Component 'Report' -CorrelationId $CorrelationId -Message 'Monthly compliance report sent' -Context @{ month = $prev }
    return $true
}

# endregion
# region Exports: any page's table or record as a PDF or an e-mail -------------

<#
    The console sends DATA, never markup: a title, a subtitle and a list of
    sections -- key/value facts, tables, a paragraph. Every string is encoded
    here, so nothing a page sends can put a tag or a script into the document
    the server's own browser then renders. A cell is a string, or
    @{ v = 'text'; tone = 'ok|warn|crit|idle|info' } to draw it as a badge.
#>

$script:SbaExportLimits = @{ Sections = 1000; Columns = 40; Rows = 20000; Items = 200; Cell = 4000; Text = 20000; LogLines = 60000; LogText = 1000 }

function ConvertTo-SbaExportDoc {
    <#
    .SYNOPSIS
        Validates and normalises an export request body into a document.
    .DESCRIPTION
        Every optional field is read through $gp: the module runs under
        strict mode, where reading a property a page left out throws.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Doc)
    $L = $script:SbaExportLimits
    $gp = { param($o, $n) if ($null -ne $o -and $o -isnot [string] -and $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $cut = { param($x, $n) $t = [string]$x; if ($t.Length -gt $n) { $t.Substring(0, $n) + '…' } else { $t } }
    $cell = {
        param($c)
        if ($null -eq $c) { return [pscustomobject]@{ v = ''; tone = $null } }
        if ($c -is [string] -or $c -is [ValueType]) { return [pscustomobject]@{ v = (& $cut $c $L.Cell); tone = $null } }
        $tone = [string](& $gp $c 'tone')
        if ($tone -notin @('ok', 'warn', 'crit', 'idle', 'info')) { $tone = $null }
        [pscustomobject]@{ v = (& $cut (& $gp $c 'v') $L.Cell); tone = $tone }
    }
    $title = & $cut (& $gp $Doc 'title') 200
    if (-not $title.Trim()) { throw 'The export has no title.' }
    $secs = @(& $gp $Doc 'sections')
    if ($secs.Count -gt $L.Sections) { throw "An export can have at most $($L.Sections) sections." }
    $out = [System.Collections.Generic.List[object]]::new(); $logLines = 0
    foreach ($sec in $secs) {
        if ($null -eq $sec) { continue }
        $heading = & $cut (& $gp $sec 'heading') 200
        switch ([string](& $gp $sec 'type')) {
            'kv' {
                $items = [System.Collections.Generic.List[object]]::new()
                foreach ($it in @(& $gp $sec 'items')) {
                    if ($items.Count -ge $L.Items) { break }
                    $pair = @($it)
                    $items.Add([pscustomobject]@{ k = (& $cut $pair[0] 200); c = (& $cell $(if ($pair.Count -gt 1) { $pair[1] } else { '' })) })
                }
                $out.Add([pscustomobject]@{ type = 'kv'; heading = $heading; items = $items.ToArray() })
            }
            'table' {
                $cols = @(@(& $gp $sec 'columns') | Select-Object -First $L.Columns | ForEach-Object { & $cut $_ 120 })
                $src = @(& $gp $sec 'rows')
                if ($src.Count -gt $L.Rows) { throw ('This export has {0:N0} rows; a document can hold at most {1:N0}. Narrow the filters or the date range and export again.' -f $src.Count, $L.Rows) }
                $rows = [System.Collections.Generic.List[object]]::new()
                foreach ($r in $src) {
                    $cells = @($r)
                    $row = [object[]]::new($cols.Count)
                    for ($i = 0; $i -lt $cols.Count; $i++) { $row[$i] = & $cell $(if ($i -lt $cells.Count) { $cells[$i] } else { '' }) }
                    $rows.Add($row)
                }
                $out.Add([pscustomobject]@{ type = 'table'; heading = $heading; columns = $cols; rows = $rows.ToArray(); note = (& $cut (& $gp $sec 'note') 400) })
            }
            'log' {
                # Veeam's log of one machine, step by step (25/11/2026): a line
                # is [time, level, depth, text]. Plain loops, no script blocks:
                # there are thousands of lines.
                $blocks = [System.Collections.Generic.List[object]]::new()
                foreach ($b in @(& $gp $sec 'blocks')) {
                    if ($null -eq $b) { continue }
                    $lines = [System.Collections.Generic.List[object]]::new()
                    foreach ($ln in @(& $gp $b 'lines')) {
                        $q = @($ln); if ($q.Count -lt 4) { continue }
                        if (++$logLines -gt $L.LogLines) { throw ('The Veeam log of these machines is over {0:N0} lines, too long for a PDF. Search for fewer machines, or save a CSV.' -f $L.LogLines) }
                        $tx = [string]$q[3]; if ($tx.Length -gt $L.LogText) { $tx = $tx.Substring(0, $L.LogText) + '…' }
                        $lv = 0; [void][int]::TryParse([string]$q[1], [ref]$lv); $dp = 0; [void][int]::TryParse([string]$q[2], [ref]$dp)
                        $tm = [string]$q[0]; if ($tm.Length -gt 8) { $tm = $tm.Substring(0, 8) }
                        $lines.Add([pscustomobject]@{ t = $tm; l = [Math]::Max(0, [Math]::Min(2, $lv)); d = [Math]::Max(0, [Math]::Min(8, $dp)); x = $tx })
                    }
                    $mr = 0; [void][int]::TryParse([string](& $gp $b 'more'), [ref]$mr)
                    $blocks.Add([pscustomobject]@{ t = (& $cut (& $gp $b 't') 200); lines = $lines.ToArray(); more = $mr })
                }
                $out.Add([pscustomobject]@{ type = 'log'; heading = $heading; note = (& $cut (& $gp $sec 'note') 400); blocks = $blocks.ToArray() })
            }
            'text' { $out.Add([pscustomobject]@{ type = 'text'; heading = $heading; text = (& $cut (& $gp $sec 'text') $L.Text) }) }
            default { }
        }
    }
    $fn = ([string](& $gp $Doc 'filename')) -replace '[^\w\-. ]', '' -replace '\s+', '-'
    if (-not $fn) { $fn = 'SureBackup-export' }
    $kind = [string](& $gp $Doc 'kind')
    [pscustomobject]@{
        title     = $title
        subtitle  = & $cut (& $gp $Doc 'subtitle') 400
        kind      = & $cut $(if ($kind) { $kind } else { 'Export' }) 60
        filename  = $fn.Substring(0, [Math]::Min(100, $fn.Length))
        landscape = [bool](& $gp $Doc 'landscape')
        sections  = $out.ToArray()
    }
}

function Get-SbaExportHtml {
    <#
    .SYNOPSIS
        The printable document for an export: the report's look, on A4, with a
        running header and footer, a cover summary and page numbers.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Doc, [string]$By)
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $cellHtml = { param($c) if ($c.tone) { '<span class="b ' + $c.tone + '">' + (& $enc $c.v) + '</span>' } else { (& $enc $c.v) -replace "`n", '<br>' } }
    $rowsText = { param($n) if ($n -eq 1) { '1 row' } else { ('{0:N0} rows' -f $n) } }
    $when = (Get-Date).ToString('dd/MM/yyyy HH:mm')
    $tables = @($Doc.sections | Where-Object { $_.type -eq 'table' })
    $totalRows = 0; foreach ($t in $tables) { $totalRows += @($t.rows).Count }
    $widest = 0; foreach ($t in $tables) { $widest = [Math]::Max($widest, @($t.columns).Count) }
    # A wide table needs the page on its side.
    $landscape = [bool]$Doc.landscape -or $widest -gt 6
    $body = foreach ($s in $Doc.sections) {
        $h = if ($s.heading) { '<h2>' + (& $enc $s.heading) + '</h2>' } else { '' }
        switch ($s.type) {
            'kv' {
                $h + '<div class="kv">' + (($s.items | ForEach-Object { '<div><span>' + (& $enc $_.k) + '</span><b>' + (& $cellHtml $_.c) + '</b></div>' }) -join '') + '</div>'
            }
            'table' {
                # A column of short values (a date, a user, a status: none over
                # 24 characters) is kept on one line (23/11/2026). Every cell
                # could break anywhere, so in a wide table the date of an audit
                # entry came out on three lines and "nobody19" on two.
                $nc = @($s.columns).Count
                # Shortest first, and no more than about 110 characters kept
                # whole in all, so a table of many short columns still fits the page.
                $widest = @(for ($ci = 0; $ci -lt $nc; $ci++) {
                    $mx = ([string]@($s.columns)[$ci]).Length
                    foreach ($r in $s.rows) { $c = @($r)[$ci]; $l = ([string]$(if ($null -ne $c -and $c.PSObject.Properties['v']) { $c.v } else { $c })).Length; if ($l -gt $mx) { $mx = $l } }
                    $mx
                })
                $short = @(for ($ci = 0; $ci -lt $nc; $ci++) { $false })
                $room = 110
                foreach ($ci in @(0..([Math]::Max(0, $nc - 1)) | Sort-Object { $widest[$_] })) {
                    if ($nc -eq 0 -or $widest[$ci] -gt 24 -or $widest[$ci] -gt $room) { break }
                    $short[$ci] = $true; $room -= $widest[$ci]
                }
                $tdOpen = { param($ci) if ($ci -lt $short.Count -and $short[$ci]) { '<td class="nw">' } else { '<td>' } }
                $th = (@(for ($ci = 0; $ci -lt $nc; $ci++) { $(if ($short[$ci]) { '<th class="nw">' } else { '<th>' }) + (& $enc @($s.columns)[$ci]) + '</th>' })) -join ''
                $n = @($s.rows).Count
                $tr = if ($n) { (@(foreach ($r in $s.rows) { $ci = 0; '<tr>' + ((@(foreach ($c in $r) { (& $tdOpen $ci) + (& $cellHtml $c) + '</td>'; $ci++ })) -join '') + '</tr>' })) -join '' }
                      else { '<tr class="none"><td colspan="' + [Math]::Max(1, @($s.columns).Count) + '">No rows match these filters.</td></tr>' }
                $h + '<table><thead><tr>' + $th + '</tr></thead><tbody>' + $tr + '</tbody></table>' +
                    $(if ($s.note) { '<div class="note">' + (& $enc $s.note) + '</div>' } else { '' }) +
                    '<div class="count">' + (& $rowsText $n) + '</div>'
            }
            'log' {
                $sb = New-Object System.Text.StringBuilder
                [void]$sb.Append($h)
                if ($s.note) { [void]$sb.Append('<div class="vn">' + (& $enc $s.note) + '</div>') }
                if (@($s.blocks).Count) {
                    [void]$sb.Append('<div class="vlog">')
                    foreach ($b in $s.blocks) {
                        [void]$sb.Append('<h4>' + (& $enc $b.t) + '</h4>')
                        foreach ($ln in $b.lines) {
                            [void]$sb.Append('<div class="vl').Append($(if ($ln.l -eq 2) { ' e' } elseif ($ln.l -eq 1) { ' w' } else { '' })).Append('"><time>').Append([System.Net.WebUtility]::HtmlEncode($ln.t)).Append('</time><span style="padding-left:').Append([Math]::Min(4, $ln.d) * 8).Append('px">').Append([System.Net.WebUtility]::HtmlEncode($ln.x)).Append('</span></div>')
                        }
                        if ($b.more) { [void]$sb.Append('<div class="vl m"><time></time><span>' + $b.more + ' more lines in the file</span></div>') }
                    }
                    [void]$sb.Append('</div>')
                }
                $sb.ToString()
            }
            'text' { $h + '<p>' + ((& $enc $s.text) -replace "`n", '<br>') + '</p>' }
        }
    }
    $size = if ($landscape) { 'A4 landscape' } else { 'A4' }
    $P = Get-SbaDocPalette
    $fontCss = Get-SbaDocFontCss
    $pageCss = Get-SbaDocPageCss -Kind $Doc.kind -Title $Doc.title -Size $size -By $By
    $scope = if ($Doc.subtitle) { $Doc.subtitle } else { 'All records' }
    $summary = '<div class="sum"><div><span>Records</span><b>' + (& $enc (& $rowsText $totalRows)) + $(if ($tables.Count -gt 1) { ' <i>in ' + $tables.Count + ' tables</i>' } else { '' }) + '</b></div>' +
        '<div><span>Scope</span><b>' + (& $enc $scope) + '</b></div>' +
        '<div><span>Generated</span><b>' + $when + $(if ($By) { ' <i>by ' + (& $enc $By) + '</i>' } else { '' }) + '</b></div>' +
        '<div><span>Source</span><b>' + (& $enc $env:COMPUTERNAME) + ' <i>' + (& $enc (Get-SbaTimeZoneLabel)) + '</i></b></div></div>'
    $mark = '<svg class="mark" viewBox="0 0 32 32" width="26" height="26" aria-hidden="true"><rect width="32" height="32" fill="' + $P.green + '"/><path d="M8 16.5l5.2 5.2L24 10.6" fill="none" stroke="#fff" stroke-width="3.4" stroke-linecap="square"/></svg>'
    return @"
<!doctype html><html lang="en"><head><meta charset="utf-8"><title>$(& $enc $Doc.title)</title>
<style>
$fontCss
$pageCss
  * { box-sizing: border-box; -webkit-print-color-adjust: exact; print-color-adjust: exact; }
  body { margin: 0; font-family: $($P.font); color: $($P.ink); font-size: 11px; }
  .band { border-top: 6px solid $($P.green); border-bottom: 2px solid $($P.ink); padding: 14px 0 12px; }
  .band .brand { display: flex; align-items: center; gap: 9px; }
  .band .k { font-size: 9.5px; font-weight: 700; letter-spacing: .14em; text-transform: uppercase; color: $($P.greenInk); }
  .band h1 { margin: 8px 0 0; font-size: 24px; line-height: 1.15; font-weight: 700; letter-spacing: -.03em; }
  .band .s { margin-top: 5px; font-size: 12px; color: $($P.muted); }
  .sum { display: grid; grid-template-columns: 1fr 1.6fr 1.4fr 1.2fr; border-bottom: 1px solid $($P.line); margin-bottom: 4px; }
  .sum > div { padding: 9px 12px 9px 0; }
  .sum span { display: block; font-size: 8.5px; font-weight: 700; letter-spacing: .09em; text-transform: uppercase; color: $($P.muted); }
  .sum b { display: block; margin-top: 2px; font-size: 11.5px; font-weight: 600; word-break: break-word; }
  .sum i { font-style: normal; font-weight: 400; color: $($P.muted); }
  h2 { font-size: 14px; font-weight: 700; letter-spacing: -.01em; margin: 20px 0 8px; break-after: avoid; }
  .kv { display: grid; grid-template-columns: repeat(3, 1fr); border-top: 2px solid $($P.ink); }
  .kv div { border-bottom: 1px solid $($P.soft); padding: 7px 10px 7px 0; break-inside: avoid; }
  .kv > div > span { display: block; font-size: 8.5px; font-weight: 700; letter-spacing: .09em; text-transform: uppercase; color: $($P.muted); }
  .kv b { display: block; margin-top: 2px; font-size: 12px; font-weight: 600; word-break: break-word; }
  table { width: 100%; border-collapse: collapse; }
  thead { display: table-header-group; }
  th { text-align: left; font-size: 8.5px; font-weight: 700; letter-spacing: .09em; text-transform: uppercase; color: $($P.ink); padding: 6px 7px; border-bottom: 2px solid $($P.ink); }
  td { padding: 5px 7px; border-bottom: 1px solid $($P.soft); vertical-align: top; word-break: break-word; }
  td.nw, th.nw { white-space: nowrap; word-break: normal; }
  tbody tr:nth-child(even) td { background: #FAFAFB; }
  tr { break-inside: avoid; }
  tr.none td { padding: 14px 7px; color: $($P.muted); text-align: center; background: transparent; }
  .b { display: inline-block; padding: 1px 7px; font-size: 9.5px; font-weight: 700; white-space: nowrap; }
  .b.ok { background: $($P.greenBg); color: $($P.greenInk); } .b.warn { background: $($P.warnBg); color: $($P.warnInk); }
  .b.crit { background: $($P.critBg); color: $($P.crit); } .b.idle { background: $($P.idleBg); color: $($P.muted); } .b.info { background: $($P.idleBg); color: $($P.ink); }
  .note { margin-top: 6px; color: $($P.muted); font-size: 10px; }
  .count { margin-top: 4px; color: $($P.faint); font-family: $($P.mono); font-size: 9px; text-align: right; }
  p { font-size: 11.5px; line-height: 1.55; margin: 0; }
  /* Veeam's log: two columns of small type, its steps as headings. */
  .vn { margin: -4px 0 6px; color: $($P.muted); font-family: $($P.mono); font-size: 8.5px; }
  .vlog { columns: $(if ($landscape) { 2 } else { 1 }); column-gap: 22px; border-top: 2px solid $($P.ink); padding-top: 4px; }
  .vlog h4 { margin: 7px 0 2px; padding-bottom: 2px; border-bottom: 1px solid $($P.line); font-size: 9.5px; font-weight: 700; break-after: avoid; }
  .vl { display: flex; gap: 8px; font-family: $($P.mono); font-size: 7.4px; line-height: 1.38; break-inside: avoid; }
  .vl time { flex: 0 0 36px; color: $($P.faint); }
  .vl span { min-width: 0; overflow-wrap: anywhere; white-space: pre-wrap; }
  .vl.w span { color: $($P.warnInk); } .vl.e span { color: $($P.crit); font-weight: 700; } .vl.m span { color: $($P.muted); font-style: italic; }
  .foot { margin-top: 18px; padding-top: 8px; border-top: 1px solid $($P.line); color: $($P.faint); font-size: 9px; }
</style></head><body>
<div class="band"><div class="brand">$mark<div class="k">SureBackup Automation &middot; $(& $enc $Doc.kind)</div></div><h1>$(& $enc $Doc.title)</h1>$(if ($Doc.subtitle) { '<div class="s">' + (& $enc $Doc.subtitle) + '</div>' })</div>
$summary
$($body -join "`n")
</body></html>
"@
}

function Get-SbaHeadlessBrowsers {
    # Every Chromium browser on the server that can print to PDF, Edge first.
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
                     "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
                     "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
                     "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe")) {
        if ($p -and (Test-Path -LiteralPath $p) -and -not $out.Contains($p)) { [void]$out.Add($p) }
    }
    return $out.ToArray()
}

function Get-SbaBrowserPolicyHint {
    # A group policy that keeps a browser from opening local files stops it
    # printing the report, and says nothing about it. Named when found.
    $hints = New-Object System.Collections.Generic.List[string]
    foreach ($k in @(@{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'; Name = 'Microsoft Edge' }, @{ Path = 'HKLM:\SOFTWARE\Policies\Google\Chrome'; Name = 'Google Chrome' })) {
        try {
            $bl = Get-ItemProperty -LiteralPath (Join-Path $k.Path 'URLBlocklist') -ErrorAction Stop
            $vals = @($bl.PSObject.Properties | Where-Object { $_.Name -match '^\d+$' } | ForEach-Object { [string]$_.Value })
            if (@($vals | Where-Object { $_ -eq '*' -or $_ -like 'file:*' }).Count) { [void]$hints.Add(('A group policy blocks local files in {0} (URLBlocklist: {1}).' -f $k.Name, (($vals | Where-Object { $_ -eq '*' -or $_ -like 'file:*' }) -join ', '))) }
        } catch {}
        try {
            $hm = (Get-ItemProperty -LiteralPath $k.Path -Name 'HeadlessMode' -ErrorAction Stop).HeadlessMode
            if ([int]$hm -eq 2) { [void]$hints.Add(('A group policy turns off headless mode in {0} (HeadlessMode = 2).' -f $k.Name)) }
        } catch {}
    }
    return ($hints -join ' ')
}

function ConvertTo-SbaPdf {
    <#
    .SYNOPSIS
        Prints an HTML document to a PDF file with the server's own Edge
        (or Chrome). Returns the PDF's path; the caller deletes it.
    .DESCRIPTION
        A throwaway profile directory keeps the headless instance from
        attaching to a browser an operator has open. Throws when no browser
        is available or it produced nothing.

        Each browser on the server is tried in turn, first in the new headless
        mode and then in the classic one: a customer's Edge (05/10/2026) exited
        without a PDF and without a word, and the error said only that. The
        browser's own log is kept for the message now, with any group policy
        that would explain it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Html, [string]$Name = 'SureBackup-export', [int]$TimeoutSec = 90)
    # One budget for every attempt together (23/11/2026). It used to be given
    # to each of up to eight attempts (two browsers, four modes): a browser
    # that hung held the console -- which answers one request at a time --
    # for up to sixteen minutes. A PDF prints in seconds; an attempt gets at
    # most 40 of them, and all of them together $TimeoutSec.
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(10, $TimeoutSec))
    $browsers = @(Get-SbaHeadlessBrowsers)
    if (-not $browsers.Count) { throw 'No Microsoft Edge or Google Chrome was found on this server to print the PDF.' }
    $work = Join-Path ([IO.Path]::GetTempPath()) ('sba-pdf-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $htmlFile = Join-Path $work 'doc.html'
    $pdf = Join-Path ([IO.Path]::GetTempPath()) ('{0}-{1}.pdf' -f $Name, [guid]::NewGuid().ToString('N').Substring(0, 8))
    $attempts = New-Object System.Collections.Generic.List[string]
    try {
        [IO.File]::WriteAllText($htmlFile, $Html, [Text.UTF8Encoding]::new($false))
        $n = 0
        foreach ($browser in $browsers) {
            if (($deadline - [DateTime]::UtcNow).TotalSeconds -lt 5) { break }
            # The server runs elevated; Chromium started as an administrator
            # can exit 0 without printing unless its sandbox is off, so the
            # same two modes are tried again without it.
            foreach ($mode in @('--headless=new', '--headless', '--headless=new --no-sandbox', '--headless --no-sandbox')) {
                $left = [int][Math]::Floor(($deadline - [DateTime]::UtcNow).TotalSeconds)
                if ($left -lt 5) { [void]$attempts.Add('no time left for further attempts'); break }
                $wait = [Math]::Min(40, $left)
                $n++
                $errFile = Join-Path $work ('err{0}.txt' -f $n)
                $a = @($mode.Split(' ')) + @('--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-extensions',
                       '--allow-file-access-from-files', '--enable-logging=stderr', '--v=0',
                       ('--user-data-dir="{0}"' -f (Join-Path $work ('profile{0}' -f $n))), '--no-pdf-header-footer',
                       ('--print-to-pdf="{0}"' -f $pdf), ('"file:///{0}"' -f $htmlFile.Replace('\', '/')))
                $p = Start-Process -FilePath $browser -ArgumentList $a -PassThru -WindowStyle Hidden -RedirectStandardError $errFile
                if (-not $p.WaitForExit($wait * 1000)) {
                    try { $p.Kill($true) } catch {}
                    [void]$attempts.Add(('{0} {1}: did not finish in {2} s' -f [IO.Path]::GetFileName($browser), $mode, $wait))
                    continue
                }
                # The process started is only Edge's launcher (23/11/2026): it
                # exits at once and its own child prints, so a long document's
                # PDF appeared seconds after the check below had already called
                # the attempt a failure (an audit log of 1,362 rows: 3.6 s
                # late). Wait while a process of this attempt's profile still
                # runs or the file is still growing, within the budget.
                $prof = Join-Path $work ('profile{0}' -f $n)
                $settle = [DateTime]::UtcNow.AddSeconds([Math]::Max(0, [Math]::Min(40, ($deadline - [DateTime]::UtcNow).TotalSeconds)))
                $lastLen = -1
                while ([DateTime]::UtcNow -lt $settle) {
                    $len = $(if (Test-Path -LiteralPath $pdf) { (Get-Item -LiteralPath $pdf).Length } else { -1 })
                    $busy = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'" -ErrorAction SilentlyContinue |
                              Where-Object { $_.CommandLine -and $_.CommandLine.Contains($prof) }).Count -gt 0
                    if (-not $busy -and ($len -lt 0 -or ($len -ge 1000 -and $len -eq $lastLen))) { break }
                    $lastLen = $len
                    Start-Sleep -Milliseconds 400
                }
                if ((Test-Path -LiteralPath $pdf) -and (Get-Item -LiteralPath $pdf).Length -ge 1000) { return $pdf }
                $why = ''
                try {
                    $why = @(Get-Content -LiteralPath $errFile -ErrorAction Stop | Where-Object { $_ -match '(?i)ERROR|FATAL|denied|blocked|policy' } |
                             ForEach-Object { ($_ -replace '^\[[^\]]*\]\s*', '').Trim() } | Select-Object -Last 1) -join ''
                } catch {}
                $code = $null; try { $code = $p.ExitCode } catch {}
                [void]$attempts.Add(('{0} {1}: exit code {2}{3}' -f [IO.Path]::GetFileName($browser), $mode, $code, $(if ($why) { ', ' + $why } else { ', no output' })))
            }
        }
        $hint = Get-SbaBrowserPolicyHint
        throw ('The browser did not produce a PDF ({0}).{1}' -f ($attempts -join '; '), $(if ($hint) { ' ' + $hint } else { '' }))
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-SbaExportCsv {
    <#
    .SYNOPSIS
        The export's tables as CSV text (the product's one CSV rule: see ConvertTo-SbaCsvText).
    .DESCRIPTION
        A document with several tables gets its tables one after the other, each
        under its heading, separated by a blank line. The key/value sections of
        the PDF are not data and stay out.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Doc)
    $tables = @($Doc.sections | Where-Object { $_.type -eq 'table' })
    if ($tables.Count -eq 1) {
        $t = $tables[0]
        return (ConvertTo-SbaCsvText -Header @($t.columns) -Rows @(foreach ($r in $t.rows) { , @(foreach ($c in $r) { $c.v }) }))
    }
    $parts = foreach ($t in $tables) {
        $one = ConvertTo-SbaCsvText -Header @($t.columns) -Rows @(foreach ($r in $t.rows) { , @(foreach ($c in $r) { $c.v }) })
        $one = $one -replace '^sep=,\r\n', ''
        $(if ($t.heading) { '"' + ([string]$t.heading).Replace('"', '""') + '"' + "`r`n" } else { '' }) + $one
    }
    return 'sep=,' + "`r`n" + (($parts) -join "`r`n")
}

function Send-SbaExport {
    <#
    .SYNOPSIS
        Mails an export: a short note in the body, the document attached as
        a PDF and/or its tables as CSV.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Doc,
        [Parameter(Mandatory)][string[]]$To,
        [string]$Subject,
        [string]$Note,
        [bool]$Pdf = $true,
        [bool]$Csv = $false,
        [string]$By,
        [string]$CorrelationId
    )
    if (-not $Pdf -and -not $Csv) { throw 'Choose at least one attachment: PDF or CSV.' }
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('sba-mail-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        $files = @()
        $names = @()
        $pdfNote = ''
        if ($Pdf) {
            $html = Get-SbaExportHtml -Doc $Doc -By $By
            try {
                $tmp = ConvertTo-SbaPdf -Html $html -Name $Doc.filename
                $f = Join-Path $dir ($Doc.filename + '.pdf'); Move-Item -LiteralPath $tmp -Destination $f -Force
                $files += $f; $names += ($Doc.filename + '.pdf')
            } catch {
                # No browser to print with: the same document goes as a web page
                # (it opens anywhere and prints from there) and the mail says so.
                Write-SbaLogWarn -Component 'Export' -CorrelationId $CorrelationId -Message 'PDF could not be made for a mailed export; sent as HTML' -Context @{ error = $_.Exception.Message }
                $f = Join-Path $dir ($Doc.filename + '.html')
                [IO.File]::WriteAllText($f, $html, [Text.UTF8Encoding]::new($false))
                $files += $f; $names += ($Doc.filename + '.html')
                $pdfNote = 'The PDF could not be produced on the server, so the same document is attached as a web page. Open it and print it to PDF if you need one.'
            }
        }
        if ($Csv) {
            $f = Join-Path $dir ($Doc.filename + '.csv')
            [IO.File]::WriteAllText($f, (ConvertTo-SbaExportCsv -Doc $Doc), [Text.UTF8Encoding]::new($true))
            $files += $f; $names += ($Doc.filename + '.csv')
        }
        if (-not $Subject) { $Subject = 'SureBackup Automation - ' + $Doc.title }
        $P = Get-SbaDocPalette
        $tbls = @($Doc.sections | Where-Object { $_.type -eq 'table' }); $nrows = 0; foreach ($t in $tbls) { $nrows += @($t.rows).Count }
        $facts = (@($(if ($tbls.Count) { if ($nrows -eq 1) { '1 record' } else { ('{0:N0} records' -f $nrows) } }), ('as of ' + (Get-Date).ToString('dd/MM/yyyy HH:mm') + ' (' + (Get-SbaTimeZoneLabel) + ')')) | Where-Object { $_ }) -join ' &middot; '
        $noteHtml = if ($Note) { '<tr><td style="padding:18px 28px 0;font-size:14px;line-height:1.6;color:' + $P.ink + '">' + ((& $enc $Note) -replace "`n", '<br>') + '</td></tr>' } else { '' }
        $html = @"
<!doctype html><html><head><meta charset="utf-8"></head><body style="margin:0;padding:0;background:$($P.paper)">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:$($P.paper)"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="620" cellpadding="0" cellspacing="0" style="width:100%;max-width:620px;background:#ffffff;border:1px solid $($P.line);font-family:$($P.font);color:$($P.ink)">
  <tr><td bgcolor="$($P.green)" style="background:$($P.green);height:6px;font-size:0;line-height:0">&nbsp;</td></tr>
  <tr><td style="padding:20px 28px 16px;border-bottom:2px solid $($P.ink)">
    <div style="font-size:10.5px;font-weight:700;letter-spacing:.14em;text-transform:uppercase;color:$($P.greenInk)">SureBackup Automation &middot; $(& $enc $Doc.kind)</div>
    <div style="font-size:24px;font-weight:700;letter-spacing:-.6px;line-height:1.2;margin-top:6px;color:$($P.ink)">$(& $enc $Doc.title)</div>
    $(if ($Doc.subtitle) { '<div style="font-size:13px;margin-top:6px;color:' + $P.muted + '">' + (& $enc $Doc.subtitle) + '</div>' })
  </td></tr>
  $noteHtml
  <tr><td style="padding:18px 28px 22px">
    <table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;border-left:3px solid $($P.green);background:$($P.greenBg)"><tr><td style="padding:12px 14px;font-size:13px;color:$($P.ink)">
      <b>Attached:</b> $(($names | ForEach-Object { & $enc $_ }) -join ', ')<div style="margin-top:4px;color:$($P.muted);font-size:12px">$facts</div>$(if ($pdfNote) { '<div style="margin-top:6px;color:' + $P.warnInk + ';font-size:12px">' + (& $enc $pdfNote) + '</div>' })
    </td></tr></table>
  </td></tr>
  <tr><td style="padding:12px 28px 20px;border-top:1px solid $($P.line);font-size:11px;color:$($P.faint)">Sent$(if ($By) { ' by ' + (& $enc $By) }) from SureBackup Automation v$(& $enc (Get-SbaVersion)) on <b>$(& $enc $env:COMPUTERNAME)</b></td></tr>
</table></td></tr></table></body></html>
"@
        Send-SbaMail -Subject $Subject -HtmlBody $html -To $To -Cc @() -AttachmentPath $files -CorrelationId $CorrelationId | Out-Null
        return $names
    } finally {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# endregion

# endregion
