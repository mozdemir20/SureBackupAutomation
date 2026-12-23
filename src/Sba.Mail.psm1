#Requires -Version 7.0
Set-StrictMode -Version Latest

# region Sba.Mail --------------------------------------------------------------
#
# The run digest.
#
# Veeam's own per-job e-mail can say "SureBackup job finished with Success".
# It cannot say what the operator actually needs to know: how much of the
# estate is now proven recoverable, which machines were checked in this run and
# with which individual tests, what failed and why, what is still waiting, and
# when the sweep will finish. That context only exists in this tool, which is
# why the digest is composed here rather than delegated to
# New-VBRSureBackupJobVerificationOptions -EnableEmailNotification (left off
# deliberately, so the operator is not notified twice).
#
# Sent through System.Net.Mail.SmtpClient: no external dependency, works in an
# air-gapped install. The class is marked obsolete in modern .NET but is fully
# functional and is the only in-box option without adding MailKit.

function Format-SbaDisplayDay {
    <#
    .SYNOPSIS
        A stored 'yyyy-MM-dd' as the DD/MM/YYYY every human-facing text uses.
    .DESCRIPTION
        run_date and friends stay ISO in the database -- they are compared and
        sorted as strings -- and are converted only where a person reads them:
        the digest, its subject line, the alert text. Anything that does not
        parse is returned unchanged rather than dropped.
    #>
    param([string]$Day)
    if (-not $Day) { return '' }
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($Day.Substring(0, [Math]::Min(10, $Day.Length)), 'yyyy-MM-dd',
            [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) {
        return $d.ToString('dd/MM/yyyy', [Globalization.CultureInfo]::InvariantCulture)
    }
    return $Day
}

function Get-SbaSmtpSettings {
    <#
    .SYNOPSIS
        Effective SMTP settings, with the password from the secret store.
    #>
    [CmdletBinding()]
    param()
    $cfg = Import-SbaConfig
    return [pscustomobject]@{
        Host         = [string]$cfg.smtp.host
        Port         = [int](Get-SbaOrElse $cfg.smtp.port 25)
        UseSsl       = [bool]$cfg.smtp.useSsl
        AuthRequired = [bool]$cfg.smtp.authRequired
        Username     = [string]$cfg.smtp.username
        HasPassword  = (Test-SbaSecret -Name 'smtp.password')
        From         = [string]$cfg.smtp.from
        To           = @($cfg.smtp.to)
        Cc           = @($cfg.smtp.cc)
    }
}

function Import-SbaSmtpFromVbr {
    <#
    .SYNOPSIS
        Pre-fills SMTP settings from VBR's own notification configuration.
    .DESCRIPTION
        Backs the "Import from VBR" button. Almost every VBR install already
        has working SMTP configured, so asking the operator to retype it is
        pointless friction and a chance to get it wrong.

        Two routes to the same settings. The REST one is tried first for
        consistency with the rest of the tool, and the PowerShell one exists
        because the REST route is licence-gated: on a customer server
        2026-09-16 this button could only ever have failed, and the health
        page was telling the operator to press it.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    $vbr = $null
    try { $vbr = Get-SbaVbrEmailSettings -CorrelationId $CorrelationId } catch {}
    if (-not $vbr) { $vbr = Get-SbaVeeamEmailSettings -CorrelationId $CorrelationId }
    if (-not $vbr) { throw 'VBR did not return any e-mail settings.' }

    $cfg = Import-SbaConfig
    $cfg.smtp.host         = $vbr.Host
    $cfg.smtp.port         = [int](Get-SbaOrElse $vbr.Port 25)
    $cfg.smtp.useSsl       = [bool]$vbr.UseSsl
    $cfg.smtp.authRequired = [bool]$vbr.AuthRequired
    if ($vbr.From) { $cfg.smtp.from = $vbr.From }
    if ($vbr.To)   { $cfg.smtp.to   = @(($vbr.To -split '[;,]') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    [void](Save-SbaConfig -Config $cfg)

    Write-SbaLogInfo -Component 'Mail' -CorrelationId $CorrelationId -Message 'Imported SMTP settings from VBR' `
        -Context @{ host = $vbr.Host; port = $vbr.Port; ssl = $vbr.UseSsl; auth = $vbr.AuthRequired }
    return (Get-SbaSmtpSettings)
}

function ConvertTo-SbaPlainText {
    <# The readable text of an HTML mail, for its plain-text part: mail clients that show text only, and spam filters, both want one. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Html)
    $t = $Html -replace '(?is)<(head|style|script)\b.*?</\1>', ''
    $t = $t -replace '(?i)<br\s*/?>', "`n" -replace '(?i)</(tr|p|div|h[1-6]|table|li)>', "`n" -replace '(?i)</t[dh]>', '  '
    $t = [regex]::Replace($t, '<[^>]+>', '')
    $t = [System.Net.WebUtility]::HtmlDecode($t) -replace [char]0xA0, ' '
    $t = $t -replace '[ \t]+\r?\n', "`n" -replace '\n{3,}', "`n`n"
    return ($t.Trim() + "`n")
}

function Send-SbaMail {
    <#
    .SYNOPSIS
        Sends one message through the configured SMTP server.
    .DESCRIPTION
        Without -Cc it also goes to the Cc of Notifications. -Cc @() sends it
        to nobody else: an export or a report somebody sends by hand goes to
        the recipients named in its dialog only (25/11/2026).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Subject,
        [Parameter(Mandatory)][string]$HtmlBody,
        [string[]]$To,
        [string[]]$Cc,
        [string[]]$AttachmentPath,
        [string]$CorrelationId
    )
    $s = Get-SbaSmtpSettings
    if (-not $s.Host) { throw 'SMTP server is not configured.' }
    if (-not $s.From) { throw 'SMTP sender address is not configured.' }
    if (-not $To) { $To = $s.To }
    if (-not $PSBoundParameters.ContainsKey('Cc')) { $Cc = $s.Cc }
    if (-not $To -or @($To).Count -eq 0) { throw 'No recipient is configured.' }

    $client = New-Object System.Net.Mail.SmtpClient($s.Host, $s.Port)
    $msg    = New-Object System.Net.Mail.MailMessage
    try {
        $client.EnableSsl = $s.UseSsl
        $client.Timeout   = 60000
        if ($s.AuthRequired) {
            $pw = Get-SbaSecret -Name 'smtp.password'
            if (-not $pw) { throw 'SMTP authentication is enabled but no password is stored.' }
            $client.Credentials = New-Object System.Net.NetworkCredential($s.Username, $pw)
        } else {
            # Explicitly off: otherwise the client offers the process identity
            # to a server that does not want credentials, which some MTAs
            # reject outright.
            $client.UseDefaultCredentials = $false
        }

        $msg.From = New-Object System.Net.Mail.MailAddress($s.From)
        foreach ($t in @($To)) { if ($t) { $msg.To.Add($t.Trim()) } }
        foreach ($c in @($Cc)) { if ($c) { $msg.CC.Add($c.Trim()) } }
        $msg.Subject         = $Subject
        $msg.SubjectEncoding = [Text.Encoding]::UTF8
        $msg.BodyEncoding    = [Text.Encoding]::UTF8
        # Plain text first and the HTML as its alternative: a client that can
        # show only text, and a spam filter, both get a real message body.
        $msg.Body       = ConvertTo-SbaPlainText -Html $HtmlBody
        $msg.IsBodyHtml = $false
        $msg.AlternateViews.Add([System.Net.Mail.AlternateView]::CreateAlternateViewFromString($HtmlBody, [Text.Encoding]::UTF8, 'text/html'))

        foreach ($ap in @($AttachmentPath)) {
            if ($ap -and (Test-Path -LiteralPath $ap)) { $msg.Attachments.Add((New-Object System.Net.Mail.Attachment($ap))) }
        }

        $sw = [Diagnostics.Stopwatch]::StartNew()
        $client.Send($msg)
        $sw.Stop()
        Write-SbaLogInfo -Component 'Mail' -CorrelationId $CorrelationId -Message 'Mail sent' `
            -Context @{ to = (@($To) -join ','); subject = $Subject; durationMs = $sw.ElapsedMilliseconds }
        return $true
    } finally {
        try { $msg.Dispose() } catch {}
        try { $client.Dispose() } catch {}
    }
}

function Send-SbaTestMail {
    [CmdletBinding()]
    param([string[]]$To, [string]$CorrelationId)
    $s = Get-SbaSmtpSettings
    $body = @"
<p style="font:14px/1.5 system-ui,sans-serif">
SureBackup Automation can reach your mail server.
</p>
<table style="font:13px/1.5 system-ui,sans-serif;border-collapse:collapse">
<tr><td style="padding:2px 10px 2px 0;color:#666">Server</td><td>$($s.Host):$($s.Port)</td></tr>
<tr><td style="padding:2px 10px 2px 0;color:#666">TLS</td><td>$(if ($s.UseSsl) { 'enabled' } else { 'disabled' })</td></tr>
<tr><td style="padding:2px 10px 2px 0;color:#666">Auth</td><td>$(if ($s.AuthRequired) { 'yes' } else { 'no' })</td></tr>
<tr><td style="padding:2px 10px 2px 0;color:#666">Sent</td><td>$((Get-Date).ToString('dd/MM/yyyy HH:mm'))</td></tr>
<tr><td style="padding:2px 10px 2px 0;color:#666">Host</td><td>$env:COMPUTERNAME</td></tr>
</table>
"@
    return (Send-SbaMail -Subject 'SureBackup Automation - test message' -HtmlBody $body -To $To -CorrelationId $CorrelationId)
}

function Format-SbaBytes {
    param([AllowNull()]$Bytes)
    if ($null -eq $Bytes -or $Bytes -le 0) { return '-' }
    $b = [double]$Bytes
    foreach ($u in @('B','KB','MB','GB','TB')) {
        if ($b -lt 1024) { return ('{0:0.#} {1}' -f $b, $u) }
        $b = $b / 1024
    }
    return ('{0:0.#} PB' -f $b)
}

function Get-SbaDocPalette {
    <#
    .SYNOPSIS
        The colours and type of every document the tool sends out.
    .DESCRIPTION
        The monthly report, its mail, the export PDFs and the run digest share
        one design (2026-09-30): the console's Swiss layout -- square corners,
        hairlines, a 2px black rule under headings, tight large figures, no
        gradients or shadows -- with Veeam green as the one brand colour,
        because these leave the building. Warning and failure use the
        console's signal orange and red. Literal colours, not variables: mail
        clients have none.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    return @{
        green = '#00B336'; greenInk = '#00864A'; greenBg = '#E3F5E9'
        ink = '#111111'; muted = '#4B4F57'; faint = '#80848D'; line = '#CFD2D8'; soft = '#E1E3E7'
        paper = '#F2F3F5'; track = '#E6E8EC'
        warn = '#E8590C'; warnInk = '#B8470A'; warnBg = '#FCEBDF'; chartWarn = '#E9A100'
        crit = '#C8231F'; critBg = '#F8E1E0'; idle = '#80848D'; idleBg = '#ECEDF0'
        font = "'Space Grotesk','Segoe UI',Helvetica,Arial,sans-serif"
        mono = "'IBM Plex Mono',Consolas,monospace"
    }
}

function Get-SbaDigestHtml {
    <#
    .SYNOPSIS
        Builds the digest body for one run.
    .DESCRIPTION
        Redesigned 2026-09-28 to be the thing a customer is glad to receive: a
        headline that answers "did it work" before anything is read, the four
        numbers, a coverage bar, and one card per machine with every check it
        went through. Restyled 2026-09-30 to the documents' Swiss look (see
        Get-SbaDocPalette): Veeam green bar on top, 2px black rules, square
        corners, no gradients.

        Still table-based with inline styles and no SVG and no background
        images that carry meaning: Outlook ignores most modern CSS and Gmail
        strips SVG. The font stack names Space Grotesk first, but mail clients
        do not load web fonts, so it reads in Segoe UI.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)

    $run = Get-SbaRun -RunId $RunId
    if (-not $run) { throw ("Run {0} not found." -f $RunId) }
    $vms      = @(Get-SbaRunVms -RunId $RunId)
    $advice   = Get-SbaQuotaRecommendation
    $summary  = Get-SbaInventorySummary
    $includeRemaining = [bool](Get-SbaSetting -Key 'notify.includeRemaining')
    $enc = { param($s) [System.Web.HttpUtility]::HtmlEncode([string]$s) }

    $passed  = [int](Get-SbaOrElse $run['passed'] 0)
    $warned  = [int](Get-SbaOrElse $run['warned'] 0)
    $failed  = [int](Get-SbaOrElse $run['failed'] 0)
    $skipped = [int](Get-SbaOrElse $run['skipped'] 0)
    $sel     = [int](Get-SbaOrElse $run['selected'] 0)

    # Palette: the documents' own, as literal colours (mail clients have no variables).
    $P = Get-SbaDocPalette
    $C = @{ ok = $P.greenInk; okBg = $P.greenBg; warn = $P.warnInk; warnBg = $P.warnBg; crit = $P.crit; critBg = $P.critBg
            idle = $P.muted; idleBg = $P.idleBg; ink = $P.ink; muted = $P.muted; faint = $P.faint; line = $P.soft
            rule = $P.line; accent = $P.green; track = $P.track; page = $P.paper }

    # It drew machines and verified none of them: nothing failed, and nothing is known.
    $none = ($sel -gt 0 -and ($passed + $warned + $failed) -eq 0)
    $state = if ($sel -eq 0) { 'idle' } elseif ($failed -gt 0 -or $none) { 'crit' } elseif ($warned -gt 0 -or $skipped -gt 0) { 'warn' } else { 'ok' }
    $mark = @{ ok = $P.green; warn = $P.warn; crit = $P.crit; idle = $P.idle }[$state]
    $headline = switch ($state) {
        'ok'   { if ($sel -eq 1) { 'The machine passed verification' } else { ('All {0} machines passed verification' -f $sel) } }
        'warn' { ('{0} of {1} machines passed, {2} need a look' -f ($passed + $warned), $sel, ($warned + $skipped)) }
        'crit' { if ($none) { if ($sel -eq 1) { 'The machine was not verified' } else { 'None of the {0} machines was verified' -f $sel } } else { ('{0} of {1} machines failed verification' -f $failed, $sel) } }
        default { 'Nothing was verified in this run' }
    }
    $chip = switch ($state) { 'ok' { 'Recoverable' } 'warn' { 'Check the warnings' } 'crit' { 'Action needed' } default { 'No machines' } }
    $sub = $(if ($none) { 'This run says nothing about their backups; the reason is beside each machine. They stay due and are tried again on the next run. Production was not touched.' }
             else { 'Each machine was booted from its latest restore point inside an isolated Veeam virtual lab and tested. Production was not touched.' })
    $nv = @($vms | Where-Object { $_['result'] -eq 'NotVerified' }).Count
    if ($nv) {
        $sub += (' {0} could not be verified because of an infrastructure problem, not a problem with {1}; {2} tried again on the next run.' -f `
            $(if ($nv -eq 1) { 'One machine' } else { '{0} machines' -f $nv }), $(if ($nv -eq 1) { 'its backup' } else { 'their backups' }), $(if ($nv -eq 1) { 'it is' } else { 'they are' }))
    }

    $pill = {
        param($v, [switch]$Big)
        $k = switch ($v) { 'Success' { 'ok' } 'Warning' { 'warn' } 'Failed' { 'crit' } default { 'idle' } }
        $label = switch ($v) { 'Success' { 'Passed' } 'Warning' { 'Warning' } 'Failed' { 'Failed' } 'Skipped' { 'Skipped' } 'NotVerified' { 'Not verified' } 'BootOnly' { 'Booted only' } default { if ($v) { $v } else { 'Pending' } } }
        $pad = if ($Big) { '5px 12px' } else { '2px 8px' }
        $fs  = if ($Big) { '12px' } else { '11px' }
        return ('<span style="display:inline-block;padding:{0};background:{1};color:{2};font-size:{3};font-weight:700;letter-spacing:.02em;white-space:nowrap">{4}</span>' -f $pad, $C["$($k)Bg"], $C[$k], $fs, (& $enc $label))
    }
    $check = {
        param([string]$Name, [string]$v)
        if (-not $v -or $v -eq 'Disabled') { return '' }
        $k = switch ($v) { 'Success' { 'ok' } 'Warning' { 'warn' } 'Failed' { 'crit' } default { 'idle' } }
        $mark = switch ($k) { 'ok' { '&#10003;' } 'crit' { '&#10005;' } 'warn' { '!' } default { '&#8211;' } }
        return ('<span style="display:inline-block;margin:0 6px 6px 0;padding:3px 9px;background:{0};color:{1};font-size:11.5px;font-weight:600;white-space:nowrap">{2}&nbsp;{3}</span>' -f $C["$($k)Bg"], $C[$k], $mark, (& $enc $Name))
    }
    $checkNames = [ordered]@{ heartbeat = 'Heartbeat'; ping = 'Ping'; test_script = 'Application test'; validation = 'Disk integrity'; virus_scan = 'Malware scan'; yara_scan = 'YARA scan' }

    # Every machine's steps, with the times (asked for 05/10/2026): the same
    # timeline the run dock streamed. Since 17/11/2026 every run's mail,
    # scheduled nights included, carries them, because the recipient likes to
    # see what each test did.
    $phaseName = @{ prepare = 'Preparing'; lab = 'Virtual lab'; boot = 'Booting the copy'; test = 'Testing'; cleanup = 'Cleaning up' }
    $timeline = {
        param($rvId)
        $steps = @()
        try { $steps = @(Get-SbaRunVmTimeline -RunVmId $rvId) } catch {}
        if (-not $steps.Count) { return '' }
        $rows = New-Object System.Text.StringBuilder
        $lastPh = ''
        foreach ($st in $steps) {
            if ($st.Phase -ne $lastPh) {
                $lastPh = $st.Phase
                [void]$rows.Append(('<tr><td colspan="3" style="padding:9px 0 3px;font-size:9.5px;font-weight:700;letter-spacing:.1em;text-transform:uppercase;color:{0}">{1}</td></tr>' -f $C.faint, (& $enc $(if ($phaseName[$st.Phase]) { $phaseName[$st.Phase] } else { $st.Phase }))))
            }
            $kk = switch ($st.State) { 'ok' { 'ok' } 'fail' { 'crit' } 'warn' { 'warn' } default { 'idle' } }
            $mk = switch ($kk) { 'ok' { '&#10003;' } 'crit' { '&#10005;' } 'warn' { '!' } default { '&#8211;' } }
            $at = ''
            try { if ($st.StartUtc) { $at = ([datetime]$st.StartUtc).ToLocalTime().ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) } } catch {}
            $du = $(if ($null -ne $st.DurationSec -and $st.DurationSec -gt 0) { Format-SbaDuration -Seconds $st.DurationSec } else { '' })
            $det = $(if ($st.Detail) { ('<div style="font-size:11px;line-height:1.45;color:{0};margin-top:1px">{1}</div>' -f $C.muted, ((& $enc $st.Detail) -replace "\r?\n", '<br>')) } else { '' })
            [void]$rows.Append(('<tr><td valign="top" style="width:62px;padding:4px 8px 4px 0;font-family:{0};font-size:11px;color:{1};white-space:nowrap">{2}</td><td valign="top" style="padding:4px 8px 4px 0;font-size:12px;color:{3}"><span style="display:inline-block;width:14px;color:{4};font-weight:700">{5}</span>{6}{7}</td><td valign="top" align="right" style="padding:4px 0;font-family:{0};font-size:11px;color:{1};white-space:nowrap">{8}</td></tr>' -f `
                $P.mono, $C.faint, $at, $C.ink, $C[$kk], $mk, (& $enc $st.Label), $det, $du))
        }
        return ('<div style="margin-top:10px;padding-top:6px;border-top:1px solid {0}"><div style="font-size:12px;font-weight:700;color:{1};margin:2px 0 2px">What happened</div><table role="presentation" width="100%" cellpadding="0" cellspacing="0">{2}</table></div>' -f $C.line, $C.ink, $rows.ToString())
    }

    # One card per machine.
    $cards = New-Object System.Text.StringBuilder
    foreach ($v in $vms) {
        $res = [string](Get-SbaOrElse $v['result'] '')
        # Every test off: it started, and no more than that was shown.
        if (Test-SbaBootOnlyRow -Row $v) { $res = 'BootOnly' }
        $k = switch ($res) { 'Success' { 'ok' } 'Warning' { 'warn' } 'Failed' { 'crit' } default { 'idle' } }
        $dur = if ($v['duration_sec']) { ('{0}m {1:00}s' -f [int][Math]::Floor([int]$v['duration_sec'] / 60), ([int]$v['duration_sec'] % 60)) } else { '' }
        $rp = ''
        try { if ($v['restore_point_utc']) { $rp = ([datetime]$v['restore_point_utc']).ToLocalTime().ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) } } catch {}
        # More often (23/11/2026): as the run drew it, first, as in the console.
        $mo = $(if ([string]$v['test_frequency'] -eq 'often') { Get-SbaRunVmOftenWord -Row $v } else { '' })
        $meta = @($(if ($mo) { & $enc $mo }), (& $enc (Get-SbaOrElse $v['lab_name'] '')), $(if ($rp) { 'restore point ' + $rp } else { '' }), $dur) | Where-Object { $_ }
        # Where that point lives, as the console shows it under the date.
        $src = @(@([string](Get-SbaOrElse $v['run_job'] ''),
                 [string](Get-SbaOrElse $v['run_repository'] '')) | Where-Object { $_ })
        $srcHtml = $(if ($src.Count) { ('<div style="font-size:11.5px;color:{0};margin:-6px 0 9px">{1}</div>' -f $C.muted, (($src | ForEach-Object { & $enc $_ }) -join ' &nbsp;&middot;&nbsp; ')) } else { '' })
        # What a dynamic lab was set to for this machine, when it was.
        $netNote = [string](Get-SbaOrElse $v['network_note'] '')
        # Every run, scheduled or not (08/11/2026): what the lab held and what
        # was changed for the machine, one network a line.
        if ($netNote) {
            $nn = Get-SbaLabNoteView -Note $netNote
            $srcHtml += ('<div style="font-size:11.5px;line-height:1.5;color:{0};margin:-4px 0 9px">{2}<br>{3}</div>' -f $C.muted, $C.ink,
                (& $enc $nn.Heading), (($nn.Lines | ForEach-Object { & $enc $_ }) -join '<br>'))
        }
        $checks = (($checkNames.Keys | ForEach-Object { & $check $checkNames[$_] ([string](Get-SbaOrElse $v[$_] '')) }) -join '')
        $err = [string](Get-SbaOrElse $v['error_message'] '')
        $errHtml = ''
        if ($err) {
            $hint = $null; try { $hint = Get-SbaFailureHint -Message $err } catch {}
            $errHtml = ('<div style="margin-top:8px;padding:9px 11px;background:{0};color:{1};font-size:12px;line-height:1.5">{2}{3}</div>' -f `
                $C["$($k)Bg"], $C[$k], (& $enc $err),
                $(if ($hint) { ('<div style="margin-top:5px;color:{0}"><b>What to do:</b> {1}</div>' -f $C.ink, (& $enc $hint.Action)) } else { '' }))
        }
        [void]$cards.Append(@"
<tr><td style="padding:0 0 10px 0">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-collapse:separate;border:1px solid $($C.rule);border-left:3px solid $($C[$k])">
    <tr><td style="padding:12px 14px">
      <table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
        <td style="font-size:15px;font-weight:700;color:$($C.ink)">$(& $enc $v['vm_name'])</td>
        <td align="right">$(& $pill $res)</td>
      </tr></table>
      <div style="font-size:12px;color:$($C.muted);margin:3px 0 9px">$($meta -join ' &nbsp;&middot;&nbsp; ')</div>
      $srcHtml
      <div>$checks</div>
      $errHtml
      $(& $timeline ([int]$v['id']))
    </td></tr>
  </table>
</td></tr>
"@)
    }
    if (-not $vms.Count) { [void]$cards.Append(('<tr><td style="padding:14px;color:{0};font-size:13px">No machine was selected for this run.</td></tr>' -f $C.muted)) }

    $remainingHtml = ''
    if ($includeRemaining) {
        # Due by the cycle's end only (every machine in the pool is, since
        # 'seldom' was dropped; kept as the guard it costs nothing to be).
        $cycEnd = (Get-SbaCurrentCycle).End.ToString('yyyy-MM-dd')
        $pool = @(Get-SbaRotationPool | Where-Object { [string]$_['due_date'] -le $cycEnd })
        $names = @($pool | ForEach-Object { [string]$_['name'] })
        $shown = @($names | Select-Object -First 40)
        $more  = $names.Count - $shown.Count
        $chips = if ($shown.Count) {
            (($shown | ForEach-Object { '<span style="display:inline-block;margin:0 6px 6px 0;padding:3px 9px;border:1px solid {0};color:{1};font-size:12px">{2}</span>' -f $C.rule, $C.ink, (& $enc $_) }) -join '') +
            $(if ($more -gt 0) { ('<span style="display:inline-block;padding:4px 6px;color:{0};font-size:12px">and {1} more</span>' -f $C.muted, $more) } else { '' })
        } else { ('<span style="color:{0};font-size:13px">None &mdash; every machine in rotation has been tested this round.</span>' -f $C.ok) }
        $remainingHtml = @"
<tr><td style="padding:22px 32px 0">
  <div style="font-size:15px;font-weight:700;color:$($C.ink);padding-bottom:6px;border-bottom:2px solid $($C.ink);margin-bottom:12px">Still to verify this round <span style="font-weight:400;color:$($C.faint)">$($names.Count)</span></div>
  <div>$chips</div>
</td></tr>
"@
    }

    $cov = [double](Get-SbaOrElse $advice.CurrentCoveragePct 0)
    $covW = [int][Math]::Round([Math]::Min(100, [Math]::Max(0, $cov)))
    $covRest = 100 - $covW
    $stat = {
        param($n, $label, $color)
        return ('<td width="25%" style="padding:14px 12px 12px;border-right:1px solid {0}"><div style="font-size:30px;line-height:1;font-weight:600;letter-spacing:-1px;color:{1}">{2}</div><div style="margin-top:6px;font-size:9.5px;font-weight:700;letter-spacing:.1em;text-transform:uppercase;color:{3}">{4}</div></td>' -f $C.line, $color, $n, $C.muted, $label)
    }
    $inv = {
        param($n, $label)
        return ('<td width="25%" style="padding:10px 12px 10px 0;border-top:1px solid {4}"><div style="font-size:20px;font-weight:600;letter-spacing:-.5px;color:{0}">{1}</div><div style="font-size:11px;color:{2}">{3}</div></td>' -f $C.ink, $n, $C.muted, $label, $C.rule)
    }
    $day = Format-SbaDisplayDay ([string]$run['run_date'])

    return @"
<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>$(& $enc $headline)</title></head>
<body style="margin:0;padding:0;background:$($C.page)">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:$($C.page)"><tr><td align="center" style="padding:28px 12px">
<table role="presentation" width="680" cellpadding="0" cellspacing="0" style="width:100%;max-width:680px;background:#ffffff;border:1px solid $($C.rule);font-family:$($P.font);color:$($C.ink)">

  <tr><td bgcolor="$($C.accent)" style="background:$($C.accent);height:6px;font-size:0;line-height:0">&nbsp;</td></tr>
  <tr><td style="padding:22px 32px 20px;border-bottom:2px solid $($C.ink)">
    <div style="font-size:10.5px;font-weight:700;letter-spacing:.14em;text-transform:uppercase;color:$($P.greenInk)">SureBackup Automation &nbsp;&middot;&nbsp; $day</div>
    <div style="font-size:26px;line-height:1.15;font-weight:700;letter-spacing:-.6px;margin:10px 0 12px;color:$($C.ink)">$(& $enc $headline)</div>
    <div style="font-size:13px;font-weight:700;color:$($C.ink)"><span style="display:inline-block;width:11px;height:11px;background:$mark;margin-right:8px"></span>$chip</div>
    <div style="font-size:13px;line-height:1.55;margin-top:12px;color:$($C.muted)">$sub</div>
  </td></tr>

  <tr><td style="padding:0 32px">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-bottom:1px solid $($C.rule)"><tr>
      $(& $stat $passed 'Passed' $C.ok)$(& $stat $warned 'Warning' $(if ($warned) { $P.warn } else { $C.ink }))$(& $stat $failed 'Failed' $(if ($failed) { $C.crit } else { $C.ink }))
      <td width="25%" style="padding:14px 12px 12px"><div style="font-size:30px;line-height:1;font-weight:600;letter-spacing:-1px;color:$($C.ink)">$skipped</div><div style="margin-top:6px;font-size:9.5px;font-weight:700;letter-spacing:.1em;text-transform:uppercase;color:$($C.muted)">Skipped</div></td>
    </tr></table>
  </td></tr>

  <tr><td style="padding:22px 32px 4px">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
      <td style="font-size:15px;font-weight:700;color:$($C.ink)">Coverage this cycle</td>
      <td align="right" style="font-size:24px;font-weight:600;letter-spacing:-.6px;color:$($C.ink)">$cov%</td>
    </tr></table>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin-top:8px"><tr>
      <td width="$covW%" bgcolor="$($C.accent)" style="background:$($C.accent);height:10px;font-size:0;line-height:0">&nbsp;</td>
      $(if ($covRest -gt 0) { "<td width=`"$covRest%`" bgcolor=`"$($C.track)`" style=`"background:$($C.track);height:10px;font-size:0;line-height:0`">&nbsp;</td>" })
    </tr></table>
    <div style="font-size:13px;line-height:1.5;color:$($C.muted);margin-top:10px">$(& $enc $advice.Verdict) &nbsp;<span style="color:$($C.faint)">($($advice.Verified) of $($advice.Universe) tested, $($advice.PoolRemaining) to go)</span></div>
  </td></tr>

  <tr><td style="padding:26px 32px 0">
    <div style="font-size:15px;font-weight:700;color:$($C.ink);padding-bottom:6px;border-bottom:2px solid $($C.ink);margin-bottom:12px">Machines in this run</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0">$($cards.ToString())</table>
  </td></tr>

  $remainingHtml

  <tr><td style="padding:26px 32px 6px">
    <div style="font-size:15px;font-weight:700;color:$($C.ink);padding-bottom:6px;border-bottom:2px solid $($C.ink);margin-bottom:4px">Estate</div>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
      $(& $inv $summary.Eligible 'in rotation')$(& $inv $summary.NeverVerified 'never verified')$(& $inv $summary.Unprotected 'in vCenter, no backup')$(& $inv $summary.Stale 'gone from vCenter')
    </tr></table>
  </td></tr>

  <tr><td style="padding:22px 32px 24px;border-top:1px solid $($C.rule);font-size:11px;line-height:1.6;color:$($C.faint)">
    SureBackup Automation $(Get-SbaVersion) on <b>$env:COMPUTERNAME</b> &nbsp;&middot;&nbsp; run #$RunId &nbsp;&middot;&nbsp; cycle $(& $enc $run['cycle_label']), round $([string]$run['round']) &nbsp;&middot;&nbsp; ref <span style="font-family:$($P.mono)">$(& $enc $run['correlation_id'])</span>
  </td></tr>

</table>
</td></tr></table>
</body></html>
"@
}

function Get-SbaMaintenanceNoticeHtml {
    <#
    .SYNOPSIS
        Subject and body of the "scheduled runs paused" e-mail, for one window.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Window)
    $P = Get-SbaDocPalette
    $enc = { param($s) [System.Web.HttpUtility]::HtmlEncode([string]$s) }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $s = [datetime]::ParseExact([string]$Window['start_date'], 'yyyy-MM-dd', $inv)
    $e = [datetime]::ParseExact([string]$Window['end_date'], 'yyyy-MM-dd', $inv)
    $resume = $e.AddDays(1).ToString('dd/MM/yyyy', $inv)
    $span = if ($s -eq $e) { $s.ToString('dd/MM/yyyy', $inv) } else { '{0} - {1}' -f $s.ToString('dd/MM/yyyy', $inv), $e.ToString('dd/MM/yyyy', $inv) }
    $nights = [int]($e - (Get-Date).Date).TotalDays + 1
    $reason = [string](Get-SbaOrElse $Window['reason'] '')
    $by = [string](Get-SbaOrElse $Window['created_by'] '')
    $advice = $null; try { $advice = Get-SbaQuotaRecommendation } catch {}

    $subject = 'SureBackup Automation paused {0} - maintenance window until {1}' -f (Get-Date).ToString('dd/MM/yyyy', $inv), $e.ToString('dd/MM/yyyy', $inv)
    $html = @"
<!doctype html><html><head><meta charset="utf-8"><title>$(& $enc $subject)</title></head>
<body style="margin:0;padding:0;background:$($P.paper)">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:$($P.paper)"><tr><td align="center" style="padding:28px 12px">
<table role="presentation" width="620" cellpadding="0" cellspacing="0" style="width:100%;max-width:620px;background:#ffffff;border:1px solid $($P.line);font-family:$($P.font);color:$($P.ink)">
  <tr><td bgcolor="$($P.green)" style="background:$($P.green);height:6px;font-size:0;line-height:0">&nbsp;</td></tr>
  <tr><td style="padding:22px 30px 18px;border-bottom:2px solid $($P.ink)">
    <div style="font-size:10.5px;font-weight:700;letter-spacing:.14em;text-transform:uppercase;color:$($P.greenInk)">SureBackup Automation &middot; Maintenance window</div>
    <div style="font-size:24px;font-weight:700;letter-spacing:-.6px;line-height:1.2;margin-top:8px;color:$($P.ink)">No verification until $($e.ToString('dd/MM/yyyy', $inv))</div>
    <div style="margin-top:12px;font-size:13px;font-weight:700;color:$($P.ink)"><span style="display:inline-block;width:11px;height:11px;background:$($P.warn);margin-right:8px"></span>Scheduled runs paused</div>
  </td></tr>
  <tr><td style="padding:20px 30px 6px;font-size:14px;line-height:1.6;color:$($P.ink)">
    Tonight's scheduled run did not start: a maintenance window is in effect$(if ($reason) { ' (' + (& $enc $reason) + ')' }).
    No machine is booted from its backup while it lasts. Scheduled runs resume on <b>$resume</b>. Verify now in the console still works in the meantime.
  </td></tr>
  <tr><td style="padding:14px 30px 4px">
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-top:1px solid $($P.soft)">
      <tr><td style="padding:9px 0;font-size:12px;color:$($P.muted);width:150px;border-bottom:1px solid $($P.soft)">Window</td><td style="padding:9px 0;font-size:13px;font-weight:600;border-bottom:1px solid $($P.soft)">$span</td></tr>
      <tr><td style="padding:9px 0;font-size:12px;color:$($P.muted);border-bottom:1px solid $($P.soft)">Nights without a run</td><td style="padding:9px 0;font-size:13px;font-weight:600;border-bottom:1px solid $($P.soft)">$nights, tonight included</td></tr>
      $(if ($by) { "<tr><td style=`"padding:9px 0;font-size:12px;color:$($P.muted);border-bottom:1px solid $($P.soft)`">Set by</td><td style=`"padding:9px 0;font-size:13px;font-weight:600;border-bottom:1px solid $($P.soft)`">$(& $enc $by)</td></tr>" })
    </table>
  </td></tr>
  $(if ($advice) { "<tr><td style=`"padding:16px 30px 4px;font-size:13px;line-height:1.55;color:$($P.muted)`"><b style=`"color:$($P.ink)`">Coverage this cycle:</b> $(& $enc $advice.Verdict)</td></tr>" })
  <tr><td style="padding:18px 30px 22px;font-size:12px;line-height:1.5;color:$($P.faint)">This is the only message for this window. The digest returns with the first run after it.</td></tr>
  <tr><td style="padding:12px 30px 18px;border-top:1px solid $($P.line);font-size:11px;color:$($P.faint)">SureBackup Automation $(Get-SbaVersion) on <b>$env:COMPUTERNAME</b></td></tr>
</table></td></tr></table></body></html>
"@
    return [pscustomobject]@{ Subject = $subject; Html = $html }
}

function Send-SbaMaintenanceNotice {
    <#
    .SYNOPSIS
        Tells the digest's recipients that tonight's scheduled run did not
        happen because of a maintenance window, and when runs resume.
    .DESCRIPTION
        Without it a window was silent: the task fired, found the window,
        and stopped, and the people who read the digest every morning saw
        nothing at all -- the same as a server that had stopped working.
        Sent once per window, on the first scheduled night it holds back,
        rather than every night of a two-week freeze. Follows notify.enabled,
        like the digest, but not notify.sendOn: a night with no verification
        is worth knowing whatever the filter for results is.
        Returns $true when a message was sent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Window,
        [string]$CorrelationId
    )
    if (-not [bool](Get-SbaSetting -Key 'notify.enabled')) { return $false }
    $id = [string]$Window['id']
    if ([string](Get-SbaSetting -Key 'maintenance.noticeSentFor') -eq $id) { return $false }

    $doc = Get-SbaMaintenanceNoticeHtml -Window $Window
    [void](Send-SbaMail -Subject $doc.Subject -HtmlBody $doc.Html -CorrelationId $CorrelationId)
    Set-SbaSetting -Key 'maintenance.noticeSentFor' -Value $id
    Write-SbaLogInfo -Component 'Mail' -CorrelationId $CorrelationId -Message 'Maintenance window notice sent' -Context @{ window = $id; until = [string]$Window['end_date'] }
    return $true
}

function Get-SbaMissedRunNoticeHtml {
    <#
    .SYNOPSIS
        Subject and body of the "scheduled run was not made" e-mail.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Miss)
    $P = Get-SbaDocPalette
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $when = $Miss.Slot.ToString('dd/MM/yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    $subject = 'SureBackup Automation - the scheduled run of {0} was not made' -f $when
    $html = @"
<!doctype html><html><head><meta charset="utf-8"><title>$(& $enc $subject)</title></head>
<body style="margin:0;padding:0;background:$($P.paper)">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:$($P.paper)"><tr><td align="center" style="padding:28px 12px">
<table role="presentation" width="620" cellpadding="0" cellspacing="0" style="width:100%;max-width:620px;background:#ffffff;border:1px solid $($P.line);font-family:$($P.font);color:$($P.ink)">
  <tr><td bgcolor="$($P.crit)" style="background:$($P.crit);height:6px;font-size:0;line-height:0">&nbsp;</td></tr>
  <tr><td style="padding:22px 30px 18px;border-bottom:2px solid $($P.ink)">
    <div style="font-size:10.5px;font-weight:700;letter-spacing:.14em;text-transform:uppercase;color:$($P.crit)">SureBackup Automation &middot; Scheduled run</div>
    <div style="font-size:24px;font-weight:700;letter-spacing:-.6px;line-height:1.2;margin-top:8px;color:$($P.ink)">The run of $when was not made</div>
  </td></tr>
  <tr><td style="padding:20px 30px 22px;font-size:14px;line-height:1.6;color:$($P.ink)">
    $(& $enc $Miss.Why) No machine was verified for it$(if ($Miss.Days -gt 1) { '; it is the last of <b>' + $Miss.Days + '</b> in a row' }).
    <div style="margin-top:12px">Start a run by hand on the Dashboard, and check the task on Settings &rsaquo; Schedule.</div>
  </td></tr>
  <tr><td style="padding:12px 30px 18px;border-top:1px solid $($P.line);font-size:11px;color:$($P.faint)">SureBackup Automation $(Get-SbaVersion) on <b>$env:COMPUTERNAME</b> &middot; one message for each run that was not made</td></tr>
</table></td></tr></table></body></html>
"@
    return [pscustomobject]@{ Subject = $subject; Html = $html }
}

function Send-SbaMissedRunNotice {
    <#
    .SYNOPSIS
        Tells the digest's recipients, once, that a scheduled run was not made.
    .DESCRIPTION
        A run that never starts sends no digest, and an inbox that stays quiet
        reads as a quiet night. Follows notify.enabled, not notify.sendOn, like
        the maintenance notice. A failed send is tried again after an hour.
        Returns $true when a message was sent.
    #>
    [CmdletBinding()]
    param([string]$CorrelationId)
    if (-not [bool](Get-SbaSetting -Key 'notify.enabled')) { return $false }
    if (-not (Get-SbaSmtpSettings).Host) { return $false }
    $miss = Get-SbaMissedRun
    if (-not $miss) { return $false }
    $id = $miss.Slot.ToString('yyyy-MM-ddTHH:mm')
    if ([string](Get-SbaSetting -Key 'schedule.missedNoticeFor') -eq $id) { return $false }
    $try = $null
    try { $v = Get-SbaSetting -Key 'schedule.missedNoticeTryUtc'; if ($v) { $try = ([datetime]$v).ToUniversalTime() } } catch {}
    if ($try -and ([datetime]::UtcNow - $try).TotalMinutes -lt 55) { return $false }
    Set-SbaSetting -Key 'schedule.missedNoticeTryUtc' -Value ([datetime]::UtcNow.ToString('o'))
    $doc = Get-SbaMissedRunNoticeHtml -Miss $miss
    [void](Send-SbaMail -Subject $doc.Subject -HtmlBody $doc.Html -CorrelationId $CorrelationId)
    Set-SbaSetting -Key 'schedule.missedNoticeFor' -Value $id
    Set-SbaSetting -Key 'schedule.missedNoticeTryUtc' -Value ''
    Write-SbaLogWarn -Component 'Mail' -CorrelationId $CorrelationId -Message 'Missed run notice sent' -Context @{ slot = $id; inARow = $miss.Days; started = $miss.Started }
    return $true
}

function Get-SbaDigestSubject {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$RunId)
    $run = Get-SbaRun -RunId $RunId
    $passed = [int](Get-SbaOrElse $run['passed'] 0)
    $failed = [int](Get-SbaOrElse $run['failed'] 0)
    $warned = [int](Get-SbaOrElse $run['warned'] 0)
    $skipped = [int](Get-SbaOrElse $run['skipped'] 0)
    $sel    = [int](Get-SbaOrElse $run['selected'] 0)
    # Skipped counts the machines that were not verified (NotVerified,
    # NotRunning, Skipped). They are not a pass: a run whose machines could
    # not be booted (e.g. vPower NFS would not mount) used to say [Success].
    # Same tiers as the digest body.
    $result = if ($failed -gt 0) { 'Failed' } elseif ($sel -gt 0 -and ($passed + $warned) -eq 0) { 'Nothing verified' } elseif ($warned -gt 0 -or $skipped -gt 0) { 'Warning' } elseif ($sel -eq 0) { 'Nothing verified' } else { 'Success' }

    $tpl = [string](Get-SbaSetting -Key 'notify.subjectTemplate')
    if (-not $tpl) { $tpl = '[%Result%] SureBackup Automation %Date% - %Passed%/%Selected% verified' }
    return ($tpl -replace '%Result%',   $result `
                 -replace '%Date%',     (Format-SbaDisplayDay ([string]$run['run_date'])) `
                 -replace '%Passed%',   $passed `
                 -replace '%Failed%',   $failed `
                 -replace '%Warned%',   $warned `
                 -replace '%Selected%', $sel `
                 -replace '%Cycle%',    [string]$run['cycle_label'])
}

function ConvertTo-SbaCsvText {
    <#
    .SYNOPSIS
        Rows as CSV text that Excel opens correctly in any locale.
    .DESCRIPTION
        One rule for every CSV the product writes: a "sep=," first line (so a
        machine whose list separator is ";" still splits the columns), CRLF line
        ends, cells quoted when they hold a comma, a quote or a line break, and a
        guard against spreadsheet formulas: a text cell that begins with = + - @
        (or a tab or return) gets a leading apostrophe, so a machine name or an
        error message can never run as a formula. Numbers are left alone.
        Write it with Write-SbaCsvFile, which adds the byte-order mark.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Header, [AllowNull()][AllowEmptyCollection()][object[]]$Rows = @())
    $cell = {
        param($v)
        if ($null -eq $v) { return '' }
        $t = [string]$v
        if ($t.Length -and $t -match '^[=+\-@\t\r]' -and $t -notmatch '^[+\-]?\d+([.,]\d+)?$') { $t = "'" + $t }
        if ($t -match '[",\r\n]' -or $t -match '^\s|\s$') { return '"' + $t.Replace('"', '""') + '"' }
        return $t
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('sep=,')
    $lines.Add((($Header | ForEach-Object { & $cell $_ }) -join ','))
    foreach ($r in @($Rows | Where-Object { $null -ne $_ })) { $lines.Add(((@(foreach ($c in @($r)) { & $cell $c })) -join ',')) }
    return ($lines -join "`r`n") + "`r`n"
}

function Write-SbaCsvFile {
    <# Writes CSV text as UTF-8 with a byte-order mark: without it Excel reads accented names as garbage. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($true))
    return $Path
}

function Get-SbaRunVmOftenWord {
    <#
    .SYNOPSIS
        How often a run's machine was verified when the run drew it
        (23/11/2026), in the run page's words, for the CSV and the digest.
    .DESCRIPTION
        'Standard', 'More often', 'More often, 2nd of 2 checks this cycle' or
        'More often, extra check, the 2nd was already done'. Empty on rows from
        before it was recorded. A machine drawn and not verified was no check,
        so it has no number.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Row)
    $f = [string](Get-SbaOrElse $Row['test_frequency'] '')
    if ($f -eq 'normal') { return 'Standard' }
    if ($f -ne 'often') { return '' }
    $n = [int](Get-SbaOrElse $Row['freq_parts'] 0); $k = [int](Get-SbaOrElse $Row['freq_part'] 0)
    if ($n -lt 2 -or $k -lt 1) { return 'More often' }
    if ([string]$Row['result'] -and [string]$Row['result'] -notin @('Success', 'Warning', 'Failed')) { return 'More often' }
    $t = $(switch ($k) { 1 { 'st' } 2 { 'nd' } 3 { 'rd' } default { 'th' } })
    if ([int](Get-SbaOrElse $Row['freq_extra'] 0)) { return ('More often, extra check, the {0}{1} was already done' -f $k, $t) }
    return ('More often, {0}{1} of {2} checks this cycle' -f $k, $t, $n)
}

function Export-SbaRunCsv {
    <#
    .SYNOPSIS
        A run's machines as a CSV: the same words and column order as the run's PDF.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [string]$Path
    )
    $runDate = [string](Invoke-SbaDbScalar -Sql 'SELECT run_date FROM run WHERE id = @i;' -Params @{ i = $RunId })
    if (-not $Path) { $Path = Join-Path $env:TEMP ('SureBackup-run-{0}-{1}.csv' -f $(if ($runDate) { $runDate } else { 'unknown' }), $RunId) }
    $word = { param($r) switch ([string]$r) { 'Success' { 'Passed' } 'Warning' { 'Passed, warning' } 'Failed' { 'Failed' } 'NotVerified' { 'Not verified' } 'NotRunning' { 'Did not run' } 'Skipped' { 'Skipped' } default { [string]$r } } }
    $local = { param($u) try { if ($u) { ([datetime]$u).ToLocalTime().ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } else { '' } } catch { [string]$u } }
    $check = { param($v) switch ([string]$v) { 'Success' { 'Passed' } 'Warning' { 'Passed, warning' } 'Failed' { 'Failed' } 'Disabled' { 'Off' } 'InProgress' { 'Not finished' } 'NotRun' { 'Did not run' } default { [string]$v } } }
    $often = { param($r) Get-SbaRunVmOftenWord -Row $r }
    $header = @('Run date', 'Machine', 'Result', 'How often', 'Heartbeat', 'Ping', 'Application test', 'Disk integrity', 'Malware scan', 'YARA scan', 'Lab', 'Backup job', 'Restore point (local time)', 'Duration (s)', 'Reason')
    # The whole pipeline inside @(): with one machine the single row would otherwise
    # come out unwrapped, and be written as one cell per line.
    $rows = @(@(Get-SbaRunVms -RunId $RunId) | ForEach-Object {
        , @($runDate, $_['vm_name'], $(if (Test-SbaBootOnlyRow -Row $_) { 'Booted only' } else { & $word $_['result'] }), (& $often $_), (& $check $_['heartbeat']), (& $check $_['ping']), (& $check $_['test_script']), (& $check $_['validation']), (& $check $_['virus_scan']), (& $check $_['yara_scan']),
            $_['lab_name'], $_['backup_job_name'], (& $local $_['restore_point_utc']), $_['duration_sec'], $_['error_message'])
    })
    [void](Write-SbaCsvFile -Path $Path -Text (ConvertTo-SbaCsvText -Header $header -Rows $rows))
    return $Path
}

function Send-SbaDigest {
    <#
    .SYNOPSIS
        Sends the digest for a run, honouring the send-on rule.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$RunId,
        [string]$CorrelationId,
        [switch]$IgnoreRules
    )
    if (-not [bool](Get-SbaSetting -Key 'notify.enabled') -and -not $IgnoreRules) {
        Write-SbaLogInfo -Component 'Mail' -CorrelationId $CorrelationId -Message 'Digest skipped: notifications are disabled'
        return $false
    }

    $run    = Get-SbaRun -RunId $RunId
    $failed = [int](Get-SbaOrElse $run['failed'] 0)
    $warned = [int](Get-SbaOrElse $run['warned'] 0)
    $skipped = [int](Get-SbaOrElse $run['skipped'] 0)
    $none   = ([int](Get-SbaOrElse $run['selected'] 0) -gt 0 -and ([int](Get-SbaOrElse $run['passed'] 0) + $warned + $failed) -eq 0)
    $rule   = [string](Get-SbaSetting -Key 'notify.sendOn')

    if (-not $IgnoreRules) {
        $send = switch ($rule) {
            # A run that verified nothing is sent whatever the rule (25/11/2026).
            'failuresOnly'        { ($failed -gt 0) -or $none }
            'failuresAndWarnings' { ($failed -gt 0) -or ($warned -gt 0) -or ($skipped -gt 0) }
            default               { $true }
        }
        if (-not $send) {
            [void](Invoke-SbaDbNonQuery -Sql "UPDATE run SET email_status = 'suppressed' WHERE id = @r;" -Params @{ r = $RunId })
            Write-SbaLogInfo -Component 'Mail' -CorrelationId $CorrelationId `
                -Message 'Digest suppressed by send-on rule' -Context @{ rule = $rule; failed = $failed; warned = $warned }
            return $false
        }
    }

    # HtmlEncode lives in System.Web, which is not loaded by default on pwsh.
    Add-Type -AssemblyName System.Web -ErrorAction SilentlyContinue

    $subject = Get-SbaDigestSubject -RunId $RunId
    $body    = Get-SbaDigestHtml   -RunId $RunId
    $attach  = $null
    if ([bool](Get-SbaSetting -Key 'notify.attachCsv')) {
        try { $attach = Export-SbaRunCsv -RunId $RunId } catch {}
    }
    $s = Get-SbaSmtpSettings

    try {
        [void](Send-SbaMail -Subject $subject -HtmlBody $body -AttachmentPath $attach -CorrelationId $CorrelationId)
        [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO email_log (run_id, sent_utc, recipients, subject, status)
VALUES (@r, @now, @to, @sub, 'sent');
'@ -Params @{ r = $RunId; now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); to = (@($s.To) -join ','); sub = $subject })
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE run SET email_status = 'sent', email_error = NULL WHERE id = @r;" -Params @{ r = $RunId })
        return $true
    } catch {
        [void](Invoke-SbaDbNonQuery -Sql @'
INSERT INTO email_log (run_id, sent_utc, recipients, subject, status, error)
VALUES (@r, @now, @to, @sub, 'failed', @err);
'@ -Params @{ r = $RunId; now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); to = (@($s.To) -join ','); sub = $subject; err = $_.Exception.Message })
        [void](Invoke-SbaDbNonQuery -Sql "UPDATE run SET email_status = 'failed', email_error = @e WHERE id = @r;" `
                    -Params @{ e = $_.Exception.Message; r = $RunId })
        throw
    } finally {
        if ($attach -and (Test-Path $attach)) { try { Remove-Item -LiteralPath $attach -Force -ErrorAction SilentlyContinue } catch {} }
    }
}

# endregion

