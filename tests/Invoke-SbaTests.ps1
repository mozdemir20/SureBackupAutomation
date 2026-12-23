<#
.SYNOPSIS
    The tool's own checks: the cycle and frequency arithmetic, the monthly
    report's More often rule and the run's frequency stamp, each against a
    throw-away database.
.DESCRIPTION
    No test framework to install (24/11/2026): the server has Pester 3.4 and
    the gallery's Pester 5 reads differently, so this runs on bare
    PowerShell 7. Each check prints PASS or FAIL; the exit code is the number
    of failures.

    Never touches real data: SBA_DATA_DIR points at a new folder under TEMP,
    deleted at the end.

        pwsh -NoProfile -File tests\Invoke-SbaTests.ps1
#>
#Requires -Version 7.0
[CmdletBinding()]
param([switch]$Keep)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$dir = Join-Path ([IO.Path]::GetTempPath()) ('sba-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $dir | Out-Null
$env:SBA_DATA_DIR = $dir
Import-Module (Join-Path $root 'src\Sba.psd1') -DisableNameChecking -Force
Initialize-SbaDb | Out-Null

$script:fails = 0; $script:n = 0
function Test-That([string]$Name, $Actual, $Expected) {
    $script:n++
    $a = ($Actual | ForEach-Object { [string]$_ }) -join ','
    $e = ($Expected | ForEach-Object { [string]$_ }) -join ','
    if ($a -ceq $e) { Write-Host ('PASS  {0}' -f $Name) -ForegroundColor Green }
    else { $script:fails++; Write-Host ('FAIL  {0}: got [{1}], want [{2}]' -f $Name, $a, $e) -ForegroundColor Red }
}
$q = { param($sql, $p = @{}) [void](Invoke-SbaDbNonQuery -Sql $sql -Params $p) }

try {
    # ---- cycle arithmetic --------------------------------------------------
    Test-That 'parts: 30 days, 2x' (Get-SbaCycleParts -Days 30 -Times 2) 2
    Test-That 'parts: 30 days, 3x' (Get-SbaCycleParts -Days 30 -Times 3) 3
    Test-That 'parts: 30 days, 4x' (Get-SbaCycleParts -Days 30 -Times 4) 4
    Test-That 'parts: 8 days, 3x falls back to 2 (a part under 3 days)' (Get-SbaCycleParts -Days 8 -Times 3) 2
    Test-That 'parts: 1 day has no parts' (Get-SbaCycleParts -Days 1 -Times 2) 1
    Test-That 'offsets: 30 days in 3' (Get-SbaPartOffsets -Days 30 -Parts 3) @(0, 10, 20)
    Test-That 'offsets: 31 days in 2 (split on the 16th)' (Get-SbaPartOffsets -Days 31 -Parts 2) @(0, 15)
    Test-That 'offsets: 28 days in 4' (Get-SbaPartOffsets -Days 28 -Parts 4) @(0, 7, 14, 21)

    # ---- the run's frequency, in words -------------------------------------
    $w = { param($h) Get-SbaRunVmOftenWord -Row $h }
    Test-That 'word: old row' (& $w @{ test_frequency = $null }) ''
    Test-That 'word: Standard' (& $w @{ test_frequency = 'normal' }) 'Standard'
    Test-That 'word: 2nd of 2' (& $w @{ test_frequency = 'often'; freq_part = 2; freq_parts = 2; freq_extra = 0; result = 'Success' }) 'More often, 2nd of 2 checks this cycle'
    Test-That 'word: extra' (& $w @{ test_frequency = 'often'; freq_part = 1; freq_parts = 3; freq_extra = 1; result = 'Failed' }) 'More often, extra check, the 1st was already done'
    Test-That 'word: skipped is no check' (& $w @{ test_frequency = 'often'; freq_part = 1; freq_parts = 2; freq_extra = 0; result = 'Skipped' }) 'More often'
    Test-That 'word: no parts' (& $w @{ test_frequency = 'often'; freq_part = 0; freq_parts = 0; freq_extra = 0; result = 'Success' }) 'More often'

    # ---- a small estate ----------------------------------------------------
    # Three machines in rotation: m1 and m2 More often, m3 Standard.
    foreach ($i in 1..3) {
        & $q "INSERT INTO vm (id, vcenter, moref, name, is_present, restorable, is_excluded, test_frequency) VALUES (@i, 'vc', @m, @n, 1, 1, 0, @f);" @{ i = $i; m = "vm-$i"; n = "m$i"; f = $(if ($i -le 2) { 'often' } else { 'normal' }) }
    }
    # October: a 30-day rolling cycle 2026-10-02..10-31 (2x: 02-16, 17-31).
    # November: a cycle that began 2026-11-01 for 20 days (01-10, 11-20), cut
    # short on 11-16 by a Start over that opened 11-16..12-15 (16-30, 01-15).
    & $q "INSERT INTO cycle (id, label, period_start, period_end, quota_per_day, round, status, often_times) VALUES (1, 'a', '2026-10-02', '2026-10-31', 1, 1, 'completed', 2);"
    & $q "INSERT INTO cycle (id, label, period_start, period_end, quota_per_day, round, status, often_times) VALUES (2, 'b', '2026-11-01', '2026-11-20', 1, 1, 'completed', 2);"
    & $q "INSERT INTO cycle (id, label, period_start, period_end, quota_per_day, round, status, often_times) VALUES (3, 'c', '2026-11-16', '2026-12-15', 1, 1, 'active', 2);"

    $mp = Get-SbaMonthCycleParts -Start ([datetime]'2026-10-01') -Today ([datetime]'2026-12-31')
    Test-That 'October: both halves of the cycle ended in it' @($mp.Parts | ForEach-Object { $_.Start.ToString('MM-dd') + '/' + $_.End.ToString('MM-dd') }) @('10-02/10-16', '10-17/10-31')
    $mp = Get-SbaMonthCycleParts -Start ([datetime]'2026-11-01') -Today ([datetime]'2026-12-31')
    Test-That 'November: the cut-short part is not required, the new cycle''s first half is' @($mp.Parts | ForEach-Object { $_.Start.ToString('MM-dd') + '/' + $_.End.ToString('MM-dd') }) @('11-01/11-10', '11-16/11-30')
    $mp = Get-SbaMonthCycleParts -Start ([datetime]'2026-11-01') -Today ([datetime]'2026-11-25')
    Test-That 'November, on the 25th: a part still running is not due' @($mp.Parts | ForEach-Object { $_.End.ToString('MM-dd') }) @('11-10')

    # Runs: before any frequency was recorded (October), then recorded (November).
    $run = 0
    $addRun = { param($cycle, $date, $vm, $result, [switch]$Stamp)
        $script:run++
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status) VALUES (@r, @c, @d, 1, 'completed');" @{ r = $script:run; c = $cycle; d = $date }
        & $q "INSERT INTO run_vm (run_id, vm_id, state, result) VALUES (@r, @v, 'Stopped', @res);" @{ r = $script:run; v = $vm; res = $result }
        if ($Stamp) { Set-SbaRunVmFrequency -RunId $script:run }
    }
    & $addRun 1 '2026-10-05' 1 'Success'
    & $addRun 1 '2026-10-05' 3 'Success'
    $ot = Get-SbaMonthOnTime -Start ([datetime]'2026-10-01') -Today ([datetime]'2026-12-31')
    Test-That 'October (before recording): today''s More often is not held against it' @($ot.ByFrequency.often.Due, $ot.ByFrequency.normal.Due) @(0, 3)
    Test-That 'October: proven = a pass in the month' $ot.Ok.Count 2

    & $addRun 2 '2026-11-03' 1 'Success' -Stamp
    & $addRun 2 '2026-11-04' 1 'Failed' -Stamp
    & $addRun 3 '2026-11-20' 1 'Success' -Stamp
    & $addRun 2 '2026-11-05' 2 'Success' -Stamp
    & $addRun 3 '2026-11-18' 3 'Success' -Stamp
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT rv.vm_id, r.run_date, rv.test_frequency, rv.freq_part, rv.freq_parts, rv.freq_extra FROM run_vm rv JOIN run r ON r.id = rv.run_id WHERE r.run_date >= ''2026-11-01'' ORDER BY r.id;')
    Test-That 'stamp: m1 on 11-03 is part 1 of 2' @($rows[0]['test_frequency'], $rows[0]['freq_part'], $rows[0]['freq_parts'], $rows[0]['freq_extra']) @('often', 1, 2, 0)
    Test-That 'stamp: m1 again on 11-04 is an extra check' $rows[1]['freq_extra'] 1
    Test-That 'stamp: m1 on 11-20 in the new cycle is part 1 of 2 there' @($rows[2]['freq_part'], $rows[2]['freq_extra']) @(1, 0)
    Test-That 'stamp: a Standard machine has no part' @($rows[4]['test_frequency'], $rows[4]['freq_part']) @('normal', 0)

    $ot = Get-SbaMonthOnTime -Start ([datetime]'2026-11-01') -Today ([datetime]'2026-12-31')
    $often = @{}; foreach ($m in $ot.Often) { $often[$m.Name] = $m }
    Test-That 'November: m1 passed in both parts that ended' @($often['m1'].Ok, ($often['m1'].Got -join '+')) @('True', '1+2')
    Test-That 'November: m2 missed the second part' @($often['m2'].Ok, ($often['m2'].Got -join '+')) @('False', '1')
    Test-That 'November: m2''s days in words' @($often['m2'].Pass) @('2026-11-05')
    Test-That 'November: m1''s failure is listed' @($often['m1'].Fail) @('2026-11-04')
    Test-That 'November: Standard m3 is proven' $ot.Ok.Contains(3) $true
    Test-That 'November: the parts as the report prints them' @($ot.Ranges) @('01/11&ndash;10/11', '16/11&ndash;30/11')

    # A pass late in October proves a part that began then and ended in November.
    & $q "INSERT INTO cycle (id, label, period_start, period_end, quota_per_day, round, status, often_times) VALUES (4, 'd', '2027-01-20', '2027-02-18', 1, 1, 'completed', 2);"
    & $addRun 4 '2027-01-25' 2 'Success' -Stamp
    $mp = Get-SbaMonthCycleParts -Start ([datetime]'2027-02-01') -Today ([datetime]'2027-03-31')
    Test-That 'February: the part 01-20..02-03 counts for the month it ended in' @($mp.Parts | ForEach-Object { $_.Start.ToString('MM-dd') + '/' + $_.End.ToString('MM-dd') }) @('01-20/02-03', '02-04/02-18')
    $ot = Get-SbaMonthOnTime -Start ([datetime]'2027-02-01') -Today ([datetime]'2027-03-31')
    $m2 = @($ot.Often | Where-Object Name -eq 'm2')[0]
    Test-That 'February: a January pass proves that part' ($m2.Got -join '+') '1'

    # ---- a run's steps, for its export --------------------------------------
    $one = @(Invoke-SbaDbQuery -Sql 'SELECT id, run_id, vm_id FROM run_vm ORDER BY id LIMIT 1;')[0]
    & $q "INSERT INTO run_vm (run_id, vm_id, state) SELECT @r, id, 'Stopped' FROM vm WHERE id <> @v ORDER BY id LIMIT 1;" @{ r = $one['run_id']; v = $one['vm_id'] }
    $two = @(Invoke-SbaDbQuery -Sql 'SELECT run_id, MIN(id) AS a, MAX(id) AS b FROM run_vm WHERE run_id = @r GROUP BY run_id;' -Params @{ r = $one['run_id'] })
    $rid = [int]$two[0]['run_id']
    foreach ($x in @(@([int]$two[0]['a'], 1, 'Getting virtual lab configuration'), @([int]$two[0]['a'], 2, 'Job finished'), @([int]$two[0]['b'], 1, 'Job finished'))) {
        & $q "INSERT INTO run_vm_log (run_vm_id, seq, title, status, start_utc, end_utc) VALUES (@r, @s, @t, 'Succeeded', '2026-11-24T10:00:00.000Z', '2026-11-24T10:00:05.000Z');" @{ r = $x[0]; s = $x[1]; t = $x[2] }
    }
    $rs = @(Get-SbaRunSteps -RunId $rid)
    Test-That 'steps of a run: each machine with its own' @($rs | ForEach-Object { '{0}:{1}' -f $_.RunVmId, @($_.Steps).Count }) @(('{0}:2' -f $two[0]['a']), ('{0}:1' -f $two[0]['b']))
    Test-That 'steps of a run: the same as the machine''s own timeline' (@($rs[0].Steps) | ConvertTo-Json -Depth 5 -Compress) (@(Get-SbaRunVmTimeline -RunVmId ([int]$two[0]['a'])) | ConvertTo-Json -Depth 5 -Compress)
    Test-That 'steps of a run: none' @(Get-SbaRunSteps -RunId 999999).Count 0
    $doc = ConvertTo-SbaExportDoc -Doc ([pscustomobject]@{ title = 'x'; sections = @(1..120 | ForEach-Object { [pscustomobject]@{ type = 'table'; heading = "Steps of m$_"; columns = @('a'); rows = @(, @('b')) } }) })
    Test-That 'export: a document with a table for each of 120 machines' @($doc.sections).Count 120
    & $q 'DELETE FROM run_vm_log;'
    & $q 'DELETE FROM run_vm WHERE id = @i;' @{ i = $two[0]['b'] }

    # ---- how long a machine's turn takes, from its past ---------------------
    & $q 'CREATE TABLE keep_rv AS SELECT * FROM run_vm;'; & $q 'DELETE FROM run_vm;'
    $tRun = [int](Invoke-SbaDbScalar -Sql 'SELECT MIN(id) FROM run;'); $tVm = @(Invoke-SbaDbQuery -Sql 'SELECT id FROM vm ORDER BY id LIMIT 2;' | ForEach-Object { [int]$_['id'] })
    Test-That 'turns: nothing verified yet' @((Get-SbaVmTurnTimes -VmId $tVm).ByVm.Count, ($null -eq (Get-SbaVmTurnTimes -VmId $tVm).AverageSec)) @(0, $true)
    $addTurn = { param($vm, $dur, $span, $result)
        & $q "INSERT INTO run_vm (run_id, vm_id, state, result, duration_sec) VALUES (@r, @v, 'Stopped', @x, @d);" @{ r = $tRun; v = $vm; x = $result; d = $dur }
        $id = [int](Invoke-SbaDbScalar -Sql 'SELECT MAX(id) FROM run_vm;'); $t0 = [datetime]'2026-11-24T10:00:00Z'
        if ($span) { & $q "INSERT INTO run_vm_log (run_vm_id, seq, title, status, start_utc, end_utc) VALUES (@r, 1, 'x', 'Succeeded', @a, @b);" @{ r = $id; a = $t0.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); b = $t0.ToUniversalTime().AddSeconds($span).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } } }
    & $addTurn $tVm[0] 900 1200 'Success'
    foreach ($x in 300, 360, 420, 480, 540) { & $addTurn $tVm[0] ($x - 100) $x 'Success' }
    & $addTurn $tVm[0] 5 6000 'Skipped'
    $tt = Get-SbaVmTurnTimes -VmId $tVm
    Test-That 'turns: the mean of the last five, first step to last; a skipped one is not counted' @([int]$tt.ByVm[$tVm[0]].Seconds, $tt.ByVm[$tVm[0]].Runs, $tt.ByVm.ContainsKey($tVm[1])) @(420, 5, $false)
    Test-That 'turns: the average of every machine' ([int]$tt.AverageSec) 550
    & $addTurn $tVm[1] 200 0 'Failed'
    Test-That 'turns: no steps kept: its time in the lab and what others took around theirs' ([int](Get-SbaVmTurnTimes -VmId $tVm[1]).ByVm[$tVm[1]].Seconds) 333
    & $q 'DELETE FROM run_vm_log;'; & $q 'DELETE FROM run_vm;'; & $q 'INSERT INTO run_vm SELECT * FROM keep_rv;'; & $q 'DROP TABLE keep_rv;'

    # ---- pictures of the lab copies ----------------------------------------
    Test-That 'copy name: the same name' (Test-SbaLabCopyName -Candidate 'DC1' -Name 'dc1') $true
    Test-That 'copy name: with a suffix' (Test-SbaLabCopyName -Candidate 'dc1_7f3a' -Name 'dc1') $true
    Test-That 'copy name: another machine that starts the same' (Test-SbaLabCopyName -Candidate 'dc10' -Name 'dc1') $false

    # The band under a picture.
    Add-Type -AssemblyName System.Drawing
    $lr = @(Invoke-SbaDbQuery -Sql 'SELECT id FROM run_vm ORDER BY id LIMIT 1;')[0]['id']; $lf = '{0}-ready.jpg' -f $lr
    New-Item -ItemType Directory -Path (Get-SbaScreenDir) -Force | Out-Null
    $b0 = New-Object System.Drawing.Bitmap(640, 400); $b0.Save((Join-Path (Get-SbaScreenDir) $lf), [System.Drawing.Imaging.ImageFormat]::Jpeg); $b0.Dispose()
    $h0 = (Get-FileHash (Join-Path (Get-SbaScreenDir) $lf)).Hash
    & $q "UPDATE run_vm SET screen_file = @f, screen_utc = '2026-11-24T17:51:17.078Z', restore_point_utc = '2026-11-24T12:31:44.386Z', repository_name = 'A repository with a rather long name of its own (SATA)', backup_job_name = NULL WHERE id = @i;" @{ f = $lf; i = $lr }
    $lb = Get-SbaScreenLabelled -RunVmId $lr
    $li = [System.Drawing.Image]::FromStream([IO.MemoryStream]::new($lb))
    Test-That 'label: under the picture, at least 800 wide, the file as it was' @($li.Width, ($li.Height -gt 460), ((Get-FileHash (Join-Path (Get-SbaScreenDir) $lf)).Hash -eq $h0)) @(800, $true, $true)
    $li.Dispose()
    $ff = Get-SbaScreenFacts -RunVmId $lr
    Test-That 'label: its facts' @($ff.Repository, $ff.Job, ($ff.RestorePoint -match '^24/11/2026 \d\d:31$')) @('A repository with a rather long name of its own (SATA)', '', $true)
    Test-That 'label: no picture' ($null -eq (Get-SbaScreenLabelled -RunVmId 999999)) $true
    Remove-Item -LiteralPath (Join-Path (Get-SbaScreenDir) $lf) -Force
    & $q 'UPDATE run_vm SET screen_file = NULL, screen_utc = NULL WHERE id = @i;' @{ i = $lr }

    # Retention: m1 has three passed pictures and one failed, m3 one passed.
    $sd = Get-SbaScreenDir; New-Item -ItemType Directory -Path $sd -Force | Out-Null
    $shots = @(
        @{ vm = 1; res = 'Success'; utc = '2027-03-01T10:00:00.000Z' },
        @{ vm = 1; res = 'Success'; utc = '2027-03-10T10:00:00.000Z' },
        @{ vm = 1; res = 'Warning'; utc = '2027-03-20T10:00:00.000Z' },
        @{ vm = 1; res = 'Failed';  utc = '2027-01-01T10:00:00.000Z' },
        @{ vm = 3; res = 'Success'; utc = '2027-03-05T10:00:00.000Z' })
    foreach ($x in $shots) {
        $script:run++
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status) VALUES (@r, 4, '2027-03-01', 1, 'completed');" @{ r = $script:run }
        & $q "INSERT INTO run_vm (run_id, vm_id, state, result, screen_utc, screen_kind) VALUES (@r, @v, 'Stopped', @res, @u, 'boot');" @{ r = $script:run; v = $x.vm; res = $x.res; u = $x.utc }
        $id = [int](Invoke-SbaDbScalar -Sql 'SELECT last_insert_rowid();')
        $f = '{0}-boot.jpg' -f $id
        [IO.File]::WriteAllBytes((Join-Path $sd $f), (New-Object byte[] 1024))
        & $q 'UPDATE run_vm SET screen_file = @f WHERE id = @id;' @{ f = $f; id = $id }
    }
    [IO.File]::WriteAllBytes((Join-Path $sd '999999-boot.jpg'), (New-Object byte[] 10))
    Test-That 'keep: the old words and the new, and what is neither' @('last', 'last3', 'all90', 'last:7', 'days:14', 'last:0', 'last:101', 'days:3651', 'x', '' | ForEach-Object { $k = ConvertTo-SbaScreenKeep -Value $_; if ($k) { $k.Value } else { '-' } }) @('last:1', 'last:3', 'days:90', 'last:7', 'days:14', '-', '-', '-', '-', '-')
    Set-SbaSetting -Key 'screens.keepFailedDays' -Value 3650
    $sl = { @(Invoke-SbaDbQuery -Sql 'SELECT vm_id, result FROM run_vm WHERE screen_file IS NOT NULL ORDER BY vm_id, screen_utc;' | Where-Object { [string]$_['result'] -ne 'Failed' } | ForEach-Object { [string]$_['vm_id'] }) -join '' }
    Set-SbaSetting -Key 'screens.keepPassed' -Value 'last:2'
    [void](Invoke-SbaScreenRetention -Now ([datetime]'2027-03-25T00:00:00Z'))
    Test-That 'retention: the last two of each machine' (& $sl) '113'
    Set-SbaSetting -Key 'screens.keepPassed' -Value 'last'
    Set-SbaSetting -Key 'screens.keepFailedDays' -Value 30
    $r = Invoke-SbaScreenRetention -Now ([datetime]'2027-03-25T00:00:00Z')
    $left = @(Invoke-SbaDbQuery -Sql 'SELECT vm_id, result FROM run_vm WHERE screen_file IS NOT NULL ORDER BY vm_id, screen_utc;' | ForEach-Object { '{0}:{1}' -f $_['vm_id'], $_['result'] })
    Test-That 'retention: each machine keeps its last passed picture; an old failure goes' $left @('1:Warning', '3:Success')
    Test-That 'retention: a file no verification names is removed' (Test-Path (Join-Path $sd '999999-boot.jpg')) $false
    Test-That 'retention: files on disk match' @(Get-ChildItem $sd -Filter *.jpg).Count 2
    Set-SbaSetting -Key 'screens.maxMB' -Value 0
    $r = Invoke-SbaScreenRetention -Now ([datetime]'2027-03-25T00:00:00Z')
    Test-That 'retention: over the disk limit, everything older goes' @(Get-ChildItem $sd -Filter *.jpg).Count 0

    # ---- vCenters left out on purpose ---------------------------------------
    $al = { param($v, $conf) Resolve-SbaVCenterAlias -VCenter $v -Aliases (Get-SbaVCenterAliasMap -Configured @($conf)) }
    Test-That 'vCenter: one configured, another name is its alias' (& $al 'old-name' @('vc-a.x')) 'vc-a.x'
    Test-That 'vCenter: not when that name was left out' (& $al 'VC-B.x' @('vc-a.x', 'vc-b.x')) 'vc-b.x'
    Test-That 'vCenter: nor an unknown name beside a left-out one' (& $al 'old-name' @('vc-a.x', 'vc-b.x')) 'old-name'
    $c0 = Import-SbaConfig
    $c0.vcenters = @(ConvertTo-SbaVCenterList -Entries @([pscustomobject]@{ host = 'vc-a.x'; username = 'u' })); [void](Save-SbaConfig -Config $c0)
    Set-SbaLeftOutVCenters -VcHost @('VC-B.x', 'vc-a.x', '')
    Test-That 'left out: a configured one does not count' @(Get-SbaLeftOutVCenters) @('vc-b.x')
    & $q "UPDATE vm SET vcenter = 'vc-b.x' WHERE id = 2;"
    & $q "UPDATE vm SET vcenter = 'vc-c.x' WHERE id = 3;"
    $fi = @(Get-SbaConfigAnomalies | Where-Object { $_.Key -like 'config.vcenter.leftOut.*' -or $_.Key -like 'config.vcenter.missing.vc-*' })
    Test-That 'left out: information; another one still an error' @($fi | Sort-Object Key | ForEach-Object { '{0}:{1}' -f $_.Key, $_.Severity }) @('config.vcenter.leftOut.vc-b.x:info', 'config.vcenter.missing.vc-c.x:error')
    Set-SbaLeftOutVCenters -VcHost @()
    Test-That 'left out: emptied' @(Get-SbaLeftOutVCenters).Count 0
    & $q "UPDATE vm SET vcenter = 'vc-a.x' WHERE id IN (2, 3);"

    # ---- steps that ended in a warning are not worded as passed -------------
    $sv = { param($title, $status) @{ title = $title; status = $status; seq = 5; phase = $null; detail = $null; start_utc = ''; end_utc = '' } }
    $v = @(ConvertTo-SbaStepView -VmNames @('m1') -Rows @((& $sv 'm1 - Powering on' 'Warning'), (& $sv 'm1 - Network Mapping' 'Warning'), (& $sv 'm1 - Heartbeat test' 'Succeeded')))
    Test-That 'steps: an unmapped card is not "connected"' $v[1].Label 'Left one or more of its network cards unconnected'
    Test-That 'steps: the power-on warning names the card' ($v[0].Detail -like 'A network card is not connected*') $true
    Test-That 'steps: a passed heartbeat reads as before' ($v[2].Detail -like 'VMware Tools in the guest answered*') $true
    $v = @(ConvertTo-SbaStepView -VmNames @('m1') -Rows @((& $sv 'm1 - Network Mapping' 'Succeeded'), (& $sv 'm1 - Powering on' 'Warning'), (& $sv 'm1 - Heartbeat test' 'Warning')))
    Test-That 'steps: a mapped card reads as before' $v[0].Label 'Connected its network cards to the isolated networks'
    Test-That 'steps: other warnings claim nothing' @($v[1].Detail, $v[2].Detail) @('Veeam finished this step with a warning.', 'Veeam finished this step with a warning.')

    # ---- a dynamic lab and a machine whose tests do not use the network -----
    # Sync-SbaDynamicLabForVm with vCenter and Veeam replaced by stand-ins.
    & $q "UPDATE vm SET role = NULL, test_overrides = NULL WHERE id = 1;"
    Test-That 'needs network: the profile''s ping is on' (Test-SbaVmNeedsNetwork -VmId 1 -Role '') $true
    & $q "UPDATE vm SET test_overrides = '{""test.ping"":false}' WHERE id = 1;"
    Test-That 'needs network: ping off' (Test-SbaVmNeedsNetwork -VmId 1 -Role '') $false
    Test-That 'needs network: ping off, SQL role' (Test-SbaVmNeedsNetwork -VmId 1 -Role 'SQLServer') $true
    Test-That 'needs network: ping off, started with another' (Test-SbaVmNeedsNetwork -VmId 1 -Role '' -Dependencies 1) $true

    $orch = @((Get-Module Sba).NestedModules | Where-Object Name -eq 'Sba.Orchestrator')[0]
    & $orch {
        $script:T = @{}
        function script:Get-SbaVcVmNetworks { if ($script:T.ReadFails) { throw 'vCenter did not answer' }; [pscustomobject]@{ Gateway = '10.9.0.1'; PowerState = $script:T.Power; Networks = @($script:T.Nets | ForEach-Object { $_.PSObject.Copy() }) } }
        function script:Use-SbaBackupNetworks { '' }
        function script:Get-SbaVcNetworkVlans { @{} }
        function script:Get-SbaMasqueradeAvoid { @($script:T.Avoid) }
        function script:Resolve-SbaMultiHostVlans { $script:T.Mh }
        function script:Initialize-SbaMultiHostPortgroups { }
        function script:Set-SbaVeeamLabNetworks { param($VbrLabId, $Networks, $CorrelationId) $script:T.Edits++; $script:T.Sent = @($Networks); @($Networks) }
        function script:Remove-SbaVcIsolatedPortgroups { }
    }
    $card = { param($n, $ip) [pscustomobject]@{ Network = $n; NetworkId = ''; Backing = ''; NicKey = '1'; Ip = $ip; Prefix = $(if ($ip) { 24 } else { 0 }); Vlan = $null } }
    $heldNet = [pscustomobject]@{ Production = 'VLAN-A'; Isolated = 'L - VLAN-A'; Vlan = 5; Gateway = '10.1.0.1'; Mask = '255.255.255.0'; Masquerade = '172.24.0.0'; Dhcp = $true }
    $cs = [uint64]2887254016   # 172.24.0.0
    $clash = @([pscustomobject]@{ Start = $cs; End = $cs + 256; What = 'a route' })
    $sync = {
        param([hashtable]$Case)
        $script:run++
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status) VALUES (@r, 4, '2027-03-02', 1, 'completed');" @{ r = $script:run }
        & $q "INSERT INTO run_vm (run_id, vm_id, state) VALUES (@r, 1, 'Planned');" @{ r = $script:run }
        & $orch { param($c) $script:T = @{ Edits = 0; Sent = @(); ReadFails = $false; Power = 'POWERED_ON'; Nets = @(); Avoid = @(); Mh = $null }; foreach ($k in $c.Keys) { $script:T[$k] = $c[$k] } } $Case
        $queue = [pscustomobject]@{ LabId = 1; VbrLabId = 'x'; LabName = 'L'; LabVCenter = 'vc'; HostMoRef = ''; LabNetworks = @($(if ($Case.ContainsKey('Held')) { $Case.Held } else { $heldNet })) }
        $asg = [pscustomobject]@{ VmId = 1; Name = 'm1'; MoRef = 'vm-1'; VCenter = 'vc'; LabId = 1; Role = [string]$Case['Role'] }
        $deps = @($(if ($Case['Dep']) { [pscustomobject]@{ VmId = 2; Name = 'm2'; MoRef = 'vm-2'; VCenter = 'vc' } }))
        $why = & $orch { param($q0, $a0, $r0, $d0) Sync-SbaDynamicLabForVm -Queue $q0 -Assignment $a0 -RunId $r0 -CorrelationId 't' -Dependencies @($d0) } $queue $asg $script:run $deps
        $t = & $orch { $script:T }
        [pscustomobject]@{ Why = [string]$why; Edits = $t.Edits; Sent = (@($t.Sent | ForEach-Object Production) -join '+'); Masq = (@($t.Sent | ForEach-Object Masquerade) -join '+')
            NoNet = [bool]$asg.PSObject.Properties['NoNetwork']
            Note = [string](Invoke-SbaDbScalar -Sql 'SELECT network_note FROM run_vm WHERE run_id = @r;' -Params @{ r = $script:run })
            Steps = (@(Invoke-SbaDbQuery -Sql 'SELECT l.title, l.detail FROM run_vm_log l JOIN run_vm rv ON rv.id = l.run_vm_id WHERE rv.run_id = @r ORDER BY l.seq;' -Params @{ r = $script:run }) | ForEach-Object { '{0} | {1}' -f $_['title'], $_['detail'] }) -join "`n" }
    }
    $other = @(& $card 'VLAN-B' '10.9.0.20')
    $blind = @(& $card 'VLAN-B' '')
    $x = & $sync @{ Nets = $other }
    Test-That 'lab: ping off leaves it alone' @($x.Edits, $x.Why) @(0, '')
    Test-That 'lab: the note says why' ($x.Note -like 'Lab networks: left as they were; the ping test is off*') $true
    Test-That 'lab: the step names the card left unconnected' ($x.Steps -like '*Not connected, because the lab does not map it: VLAN-B.*') $true
    $x = & $sync @{ Nets = @(& $card 'VLAN-A' '10.5.0.20') }
    Test-That 'lab: ping off, other addressing on its network: left alone' @($x.Edits, ($x.Steps -like '*maps every network the machine is on*')) @(0, $true)
    $x = & $sync @{ Nets = $other; Role = 'SQLServer' }
    Test-That 'lab: an application test still rewrites it' @($x.Edits, $x.Sent) @(1, 'VLAN-B')
    $x = & $sync @{ Nets = $other; Dep = $true }
    Test-That 'lab: a dependency still rewrites it' @($x.Edits, $x.Sent) @(1, 'VLAN-B')
    $x = & $sync @{ Nets = $other; Avoid = $clash }
    Test-That 'lab: a masquerade clash moves the lab''s own network' @($x.Edits, $x.Sent, ($x.Masq -ne '172.24.0.0'), $x.Why) @(1, 'VLAN-A', $true, '')
    $x = & $sync @{ Nets = $other; Held = @() }
    Test-That 'lab: an unknown mapping is rewritten' @($x.Edits, $x.Sent) @(1, 'VLAN-B')
    $x = & $sync @{ Nets = $other; Mh = [pscustomobject]@{ Reason = 'VLAN 7 is also carried elsewhere'; Vlans = @(); Clean = $false; Text = '' } }
    Test-That 'lab: an unsafe multi-host VLAN is still refused' @($x.Edits, ($x.Why -like '*VLAN 7 is also carried*')) @(0, $true)
    $x = & $sync @{ Nets = $blind }
    Test-That 'lab: on, no address from Tools, ping off: starts' @($x.Edits, $x.Why, $x.NoNet) @(0, '', $false)
    $x = & $sync @{ ReadFails = $true }
    Test-That 'lab: networks unreadable, ping off: starts' @($x.Edits, $x.Why) @(0, '')
    $x = & $sync @{ Nets = $blind; Power = 'POWERED_OFF' }
    Test-That 'lab: off in production: without network, as before' @($x.Edits, $x.Why, $x.NoNet) @(0, '', $true)
    $x = & $sync @{ Nets = $blind; Power = 'POWERED_OFF'; Avoid = $clash }
    Test-That 'lab: off, masquerade clash: moved, then without network' @($x.Edits, $x.Sent, $x.NoNet, ($x.Note -like 'No network: *')) @(1, 'VLAN-A', $true, $true)
    Set-SbaSetting -Key 'test.poweredOffWithoutNetwork' -Value $false
    $x = & $sync @{ Nets = $blind; Power = 'POWERED_OFF' }
    Test-That 'lab: off, and booting those switched off: refused' ($x.Why -like '*could not be read from VMware Tools*') $true
    Set-SbaSetting -Key 'test.poweredOffWithoutNetwork' -Value $true
    & $q "UPDATE vm SET test_overrides = NULL WHERE id = 1;"
    $x = & $sync @{ Nets = $other }
    Test-That 'lab: ping on rewrites it, as before' @($x.Edits, $x.Sent) @(1, 'VLAN-B')
    $x = & $sync @{ ReadFails = $true }
    Test-That 'lab: ping on, networks unreadable: not started' ($x.Why -like '*could not be read from vCenter*') $true
    $x = & $sync @{ Nets = $blind }
    Test-That 'lab: ping on, no address: not started' ($x.Why -like '*could not be read from VMware Tools*') $true

    # ---- when the picture of a lab copy is taken ----------------------------
    & $orch {
        $script:Shots = @(); $script:ShotFail = $false
        function script:Find-SbaVcLabCopy { 'vm-9' }
        function script:Save-SbaVcScreenshot { param($VcHost, $MoRef, $OutFile, $CorrelationId) if ($script:ShotFail) { throw 'the copy is gone' }; $script:Shots += (Split-Path -Leaf $OutFile); [IO.File]::WriteAllBytes($OutFile, (New-Object byte[] 10)) }
    }
    $rec = { param($title, $ago, $outcome = 'Succeeded') [pscustomobject]@{ Title = 'm1 - ' + $title; Outcome = $outcome; StartTime = (Get-Date).AddSeconds(-$ago - 5); EndTime = $(if ($outcome -eq 'Succeeded') { (Get-Date).AddSeconds(-$ago) } else { $null }) } }
    $newQ = {
        $script:run++
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status) VALUES (@r, 4, '2027-03-03', 1, 'running');" @{ r = $script:run }
        & $q "INSERT INTO run_vm (run_id, vm_id, state) VALUES (@r, 1, 'Running');" @{ r = $script:run }
        & $orch { $script:Shots = @(); $script:ShotFail = $false }
        @{ Current = [pscustomobject]@{ VmId = 1; Name = 'm1' }; CurrentVeeamName = 'm1'; LabName = 'L'; LabVCenter = 'vc'; HostMoRef = 'h'; StepLog = $null; StartedAt = (Get-Date)
           ShotKind = ''; ShotTries = 0; ShotCopy = ''; PoolMoRef = ''; ShotStep = 0; ShotEnd = 0; ShotFast = $false }
    }
    $shoot = { param($qq, $task, $recs) & $orch { param($a0, $b0, $c0, $d0) Invoke-SbaRunScreenshot -Queue $a0 -RunId $b0 -Task $c0 -Records $d0 } $qq $script:run $task $recs; $kinds = & $orch { $x = @($script:Shots | ForEach-Object { ($_ -split '-')[1] -replace '.jpg', '' }); $script:Shots = @(); $x }; @($kinds) -join '+' }
    $tk = { param($hb, $pg, $sc = 'Disabled') [pscustomobject]@{ Heartbeat = $hb; Ping = $pg; TestScript = $sc } }
    $fileOk = { Test-SbaScreenFileName -Name ([string](Invoke-SbaDbScalar -Sql 'SELECT screen_file FROM run_vm WHERE run_id = @r;' -Params @{ r = $script:run })) }
    $kindDb = { [string](Invoke-SbaDbScalar -Sql 'SELECT screen_kind FROM run_vm WHERE run_id = @r;' -Params @{ r = $script:run }) }

    $qq = & $newQ
    Test-That 'shot: booting: none, polled often' @((& $shoot $qq (& $tk 'NotRunning' 'NotRunning') @((& $rec 'Powering on' 0 'None'))), $qq.ShotFast) @('', $true)
    Test-That 'shot: heartbeat, ping still running: a first one' (& $shoot $qq (& $tk 'Success' 'NotRunning') @((& $rec 'Heartbeat test' 1))) 'boot'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Test-That 'shot: ping just answered: waited for, then taken' (& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 2))) 'ready'
    Test-That 'shot: the wait was about three seconds' ($sw.Elapsed.TotalSeconds -ge 2.5 -and $sw.Elapsed.TotalSeconds -lt 6) $true
    Test-That 'shot: recorded as ready, no longer polled often' @((& $kindDb), $qq.ShotStep) @('ready', 1)
    Test-That 'shot: the console hands a ready picture out' (& $fileOk) $true
    Test-That 'shot: and no other file' @((Test-SbaScreenFileName -Name '1-x.jpg'), (Test-SbaScreenFileName -Name '..\\1-boot.jpg'), (Test-SbaScreenFileName -Name '')) @($false, $false, $false)
    Test-That 'shot: 20 s after the ping: nothing, the next one is near' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 20))), $qq.ShotFast) @('', $true)
    Test-That 'shot: 31 s after: a newer one' (& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 31))) 'ready'
    Test-That 'shot: a failed test replaces it' (& $shoot $qq (& $tk 'Success' 'Success' 'Failed') @((& $rec 'Running ping test(s)' 95))) 'fail'
    Test-That 'shot: and nothing after that' (& $shoot $qq (& $tk 'Success' 'Success' 'Failed') @((& $rec 'Running ping test(s)' 120))) ''
    $qq = & $newQ
    Test-That 'shot: seen late (40 s): one picture, not two' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 40))), $qq.ShotStep) @('ready', 2)
    $qq = & $newQ
    Test-That 'shot: ping off: after the heartbeat, with a first one' (& $shoot $qq (& $tk 'Success' 'Disabled') @((& $rec 'Heartbeat test' 1))) 'boot+ready'
    $qq = & $newQ
    $qq.ShotEnd = 30
    Test-That 'shot: ping and heartbeat off, still starting: none' @((& $shoot $qq (& $tk 'Disabled' 'Disabled') @((& $rec 'Powering on' 0 'None'))), $qq.ShotFast) @('', $true)
    Test-That 'shot: ping and heartbeat off: after the start' (& $shoot $qq (& $tk 'Disabled' 'Disabled') @((& $rec 'Powering on' 3))) 'ready'
    $qq = & $newQ
    Test-That 'shot: powering off already: none' (& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 12), (& $rec 'Powering off' 0 'None'))) ''
    $qq = & $newQ; [void](& $shoot $qq (& $tk 'Success' 'NotRunning') @((& $rec 'Heartbeat test' 1)))
    & $orch { $script:ShotFail = $true }
    Test-That 'shot: too late for a newer one: the first is kept' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 9))), (& $kindDb), $qq.ShotTries) @('', 'boot', 0)
    $qq = & $newQ; $qq.StartedAt = (Get-Date).AddMinutes(-7)
    Test-That 'shot: handed over seven minutes ago, powered on just now: none' (& $shoot $qq (& $tk 'NotRunning' 'NotRunning') @((& $rec 'Powering on' 0 'None'))) ''
    Test-That 'shot: no heartbeat six minutes after the power-on' (& $shoot $qq (& $tk 'NotRunning' 'NotRunning') @((& $rec 'Powering on' 400 'None'))) 'stuck'
    Test-That 'shot: it came up after all' (& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 6))) 'ready'
    $mo = { param($e, $early = $false, $apps = $false) & $orch { param($x, $y, $z) Get-SbaShotMoments -EndSec $x -Early $y -AppTests $z } $e $early $apps }
    Test-That 'shot: one moment, just before the end' @((& $mo 10), (& $mo 30), (& $mo 120)) @(5, 25, 115)
    Test-That 'shot: an early one without a heartbeat test' (& $mo 30 $true) @(5, 25)
    Test-That 'shot: one more while application tests run' (& $mo 30 $false $true) @(25, 90)
    $qq = & $newQ; $qq.ShotEnd = 30; $qq.ShotKind = 'boot'
    Test-That 'shot: near the end it is polled often' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 10))), $qq.ShotFast) @('', $true)
    Test-That 'shot: the last one before the power-off' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 23))), $qq.ShotStep) @('ready', 1)
    Test-That 'shot: and no more after it' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 28))), $qq.ShotFast) @('', $false)
    $qq = & $newQ; $qq.ShotEnd = 120; $qq.ShotKind = 'boot'
    Test-That 'shot: far from the end it is not polled often' @((& $shoot $qq (& $tk 'Success' 'Success') @((& $rec 'Running ping test(s)' 40))), $qq.ShotFast) @('', $false)
    Test-That 'shot: a name with a suffix is another machine' ([bool](& $orch { param($r0) (Get-SbaShotAnchor -Records $r0 -VmName 'm1' -Task $null).Anchor } @([pscustomobject]@{ Title = 'm10 - Running ping test(s)'; Outcome = 'Succeeded'; EndTime = (Get-Date) }))) $false

    # ---- vCenter answers with parts missing (customer bundle 24/11/2026) ----
    $vcm = @((Get-Module Sba).NestedModules | Where-Object Name -eq 'Sba.VcRest')[0]
    $net = & $vcm {
        function script:Invoke-SbaVcApi { [pscustomobject]@{ power_state = 'POWERED_OFF'; nics = [pscustomobject]@{ '4000' = [pscustomobject]@{ backing = [pscustomobject]@{ type = 'STANDARD_PORTGROUP'; network = 'network-1'; network_name = 'VLAN-A' } } } } }
        function script:Invoke-SbaVcVim { '{"net":[{"deviceConfigId":4000,"network":"VLAN-A"},{"deviceConfigId":4001,"ipConfig":{}}],"ipStack":[{},{"ipRouteConfig":{}},{"ipRouteConfig":{"ipRoute":[{"network":"0.0.0.0","prefixLength":0,"gateway":{}}]}}]}' | ConvertFrom-Json }
        Get-SbaVcVmNetworks -MoRef 'vm-1' -VcHost 'vc-a.x'
    }
    Test-That 'vCenter: a card without ipConfig is a card without an address' @($net.Networks[0].Network, $net.Networks[0].Ip, $net.PowerState) @('VLAN-A', '', 'POWERED_OFF')
    $tree = & $vcm {
        function script:Invoke-SbaVcApi { param($Path) if ($Path -eq '/api/vcenter/datacenter') { return [pscustomobject]@{ datacenter = 'dc-1'; name = 'DC' } }; throw 'failed (500): Too many folders. com.vmware.api.vcenter.folder.too_many_matches' }
        $script:VimCalls = @()
        function script:Invoke-SbaVcVim { param($VcHost, $Path, $Method, $Body, $CorrelationId)
            $script:VimCalls += ($Path -split '/')[-1]
            if ($Path -like '*CreateContainerView') { return ('{"type":"ContainerView","value":"view-1"}' | ConvertFrom-Json) }
            if ($Path -like '*/RetrievePropertiesEx') { return ('{"token":"t1","objects":[{"obj":{"type":"Datacenter","value":"dc-1"},"propSet":[{"name":"name","val":{"_typeName":"string","_value":"DC"}},{"name":"parent","val":{"type":"Folder","value":"group-d1"}}]},{"obj":{"type":"Folder","value":"group-v1"},"propSet":[{"name":"name","val":{"_value":"vm"}},{"name":"parent","val":{"type":"Datacenter","value":"dc-1"}}]}]}' | ConvertFrom-Json) }
            if ($Path -like '*ContinueRetrievePropertiesEx') { return ('{"objects":[{"obj":{"type":"Folder","value":"group-v2"},"propSet":[{"name":"name","val":{"_value":"A%2fB"}},{"name":"parent","val":{"type":"Folder","value":"group-v1"}}]},{"obj":{"type":"VirtualMachine","value":"vm-1"},"propSet":[{"name":"parent","val":{"type":"Folder","value":"group-v2"}}]},{"obj":{"type":"VirtualMachine","value":"vm-2"}}]}' | ConvertFrom-Json) }
        }
        $c = @{}; $p = Get-SbaVcVmFolderPaths -VcHost 'vc-a.x' -Chains $c
        [pscustomobject]@{ Path = ($p['vm-1'] -join ' > '); N = $p.Count; Chain = ($c['vm-1'].Label -join '|'); Calls = $script:VimCalls[-1] }
    }
    Test-That 'vCenter: too many folders, read another way' @($tree.Path, $tree.N, $tree.Chain, $tree.Calls) @('DC > A/B', 1, 'datacenter DC|folder DC|folder A/B', 'DestroyView')

    # ---- no heartbeat: what vCenter shows of the copy -----------------------
    $gs = & $vcm {
        function script:Invoke-SbaVcVim { param($VcHost, $Path)
            if ($Path -like '*/summary') { return ('{"runtime":{"powerState":"poweredOn","question":null},"guest":{},"quickStats":{"guestHeartbeatStatus":"gray","uptimeSeconds":372,"overallCpuUsage":120}}' | ConvertFrom-Json) }
            '{"toolsRunningStatus":"guestToolsNotRunning","toolsVersionStatus2":"guestToolsCurrent","toolsVersion":"12384","guestKernelCrashed":false}' | ConvertFrom-Json }
        Get-SbaVcGuestState -VcHost 'vc-a.x' -MoRef 'vm-9'
    }
    Test-That 'guest: Tools not running' @($gs.Power, $gs.Tools, $gs.Heartbeat, $gs.UptimeSec, @($gs.Ips).Count, $gs.Crashed) @('poweredOn', 'not running', 'gray', 372, 0, $false)
    $gt = { param($h) $b = @{ Power = 'poweredOn'; Tools = 'running'; ToolsVersion = ''; Ips = @(); Heartbeat = 'gray'; UptimeSec = 60; CpuMhz = 1; Crashed = $false; Question = '' }; foreach ($k in $h.Keys) { $b[$k] = $h[$k] }; & $orch { param($o) Get-SbaGuestStateText -State $o } ([pscustomobject]$b) }
    Test-That 'guest: worded, not running' (& $gt @{ Tools = 'not running' }).Title 'No heartbeat yet: VMware Tools is not running in the copy'
    Test-That 'guest: worded, running without an address' ((& $gt @{}).Detail -like '*waits for VMware Tools to report a stable IP address*') $true
    Test-That 'guest: worded, not installed' (& $gt @{ Tools = 'not installed' }).Title 'No heartbeat yet: VMware Tools is not installed in the copy'
    Test-That 'guest: worded, a crash first' (& $gt @{ Crashed = $true }).Title 'No heartbeat: the copy''s operating system has crashed'
    Test-That 'guest: worded, a question' ((& $gt @{ Question = 'Did you move it?' }).Detail -like '*It asks: Did you move it?*') $true
    & $orch {
        $script:GuestReads = 0; $script:GuestThrows = $false; $script:CopyName = 'vm-9'
        function script:Get-SbaVcGuestState { if ($script:GuestThrows) { throw 'no answer' }; $script:GuestReads++; [pscustomobject]@{ Power = 'poweredOn'; Tools = 'not running'; ToolsVersion = ''; Ips = @(); Heartbeat = 'gray'; UptimeSec = 360; CpuMhz = 5; Crashed = $false; Question = '' } }
        function script:Find-SbaVcLabCopy { $script:CopyName }
    }
    $newG = { $g0 = & $newQ; $g0.GuestStep = 0; $g0.GuestTries = 0; $g0.BootLimit = 1800; $g0.Current = [pscustomobject]@{ VmId = 1; Name = 'm1'; MoRef = 'vm-1'; VCenter = 'vc' }; $g0.StepLog = & $orch { param($r) New-SbaStepLog -RunId $r -VmId 1 } $script:run; & $orch { $script:GuestReads = 0; $script:GuestThrows = $false; $script:CopyName = 'vm-9' }; $g0 }
    $chk = { param($g0, $hb, $ago, $max = 1800, $out = 'None') & $orch { param($a0, $b0, $c0, $d0, $e0) Invoke-SbaRunGuestCheck -Queue $a0 -RunId $b0 -Task $c0 -Records $d0 -MaxBootSec $e0; $script:GuestReads } $g0 $script:run (& $tk $hb 'NotRunning') @([pscustomobject]@{ Title = 'm1 - Powering on'; Outcome = $out; StartTime = (Get-Date).AddSeconds(-$ago); EndTime = $null }) $max }
    $g0 = & $newG
    Test-That 'guest: not before six minutes' (& $chk $g0 'NotRunning' 300) 0
    Test-That 'guest: at six minutes, once' @((& $chk $g0 'NotRunning' 370), (& $chk $g0 'NotRunning' 390)) @(1, 1)
    Test-That 'guest: again before the limit, then no more' @((& $chk $g0 'NotRunning' 1745), (& $chk $g0 'NotRunning' 1765)) @(2, 2)
    Test-That 'guest: two steps written' ([int](Invoke-SbaDbScalar -Sql "SELECT COUNT(*) FROM run_vm_log l JOIN run_vm rv ON rv.id = l.run_vm_id WHERE rv.run_id = @r AND l.title LIKE 'No heartbeat yet%';" -Params @{ r = $script:run })) 2
    Test-That 'guest: never with a heartbeat' (& $chk (& $newG) 'Success' 900) 0
    Test-That 'guest: never when the heartbeat test is off' (& $chk (& $newG) 'Disabled' 900) 0
    Test-That 'guest: nor once the power-on is over' (& $chk (& $newG) 'NotRunning' 900 1800 'Failed') 0
    Test-That 'guest: a short limit is read once, before it ends' @((& $chk ($g0 = & $newG) 'NotRunning' 200 300), (& $chk $g0 'NotRunning' 245 300), (& $chk $g0 'NotRunning' 290 300)) @(0, 1, 1)
    $g0 = & $newG; & $orch { $script:GuestThrows = $true }
    Test-That 'guest: no answer: tried three times, the run goes on' @((& $chk $g0 'NotRunning' 400), (& $chk $g0 'NotRunning' 420), (& $chk $g0 'NotRunning' 440), $g0.GuestTries) @(0, 0, 0, 3)
    $g0 = & $newG; & $orch { $script:CopyName = $null }
    Test-That 'guest: copy not found: left alone' @((& $chk $g0 'NotRunning' 400), $g0.GuestTries) @(0, 1)
    $pick = & $vcm { function script:Invoke-SbaVcApi { @([pscustomobject]@{ vm = 'vm-5'; name = 'DC_DR01_old' }, [pscustomobject]@{ vm = 'vm-6'; name = 'DC_DR01_90cac4070c19497f9af1b871018a9283' }, [pscustomobject]@{ vm = 'vm-7'; name = 'DC_DR01' }) }; Find-SbaVcLabCopy -VcHost 'v' -HostMoRef 'h' -Name 'DC_DR01' -ExcludeMoRef 'vm-7' }
    Test-That 'copy: Veeam''s own name among several' $pick 'vm-6'
    $pool = & $vcm {
        $script:Asked = @()
        function script:Invoke-SbaVcApi { param($Path, $VcHost, $Query, $CorrelationId)
            $script:Asked += ($Query.Keys | Where-Object { $_ -ne 'power_states' })
            if ($Query.ContainsKey('resource_pools')) { if ($Query.resource_pools[0] -eq 'gone') { throw '404' }; return @([pscustomobject]@{ vm = 'vm-61'; name = 'dc1_33e853aba26f4d4d9faf5f3c1b246d2a' }, [pscustomobject]@{ vm = 'vm-60'; name = 'Virtual_Lab' }) }
            @([pscustomobject]@{ vm = 'vm-61'; name = 'dc1_33e853aba26f4d4d9faf5f3c1b246d2a' }, [pscustomobject]@{ vm = 'vm-62'; name = 'dc1_90cac4070c19497f9af1b871018a9283' }) }
        @((Find-SbaVcLabCopy -VcHost 'v' -HostMoRef 'h' -Name 'dc1' -PoolMoRef 'resgroup-1'), [string](Find-SbaVcLabCopy -VcHost 'v' -HostMoRef 'h' -Name 'dc1'), [string](Find-SbaVcLabCopy -VcHost 'v' -HostMoRef 'h' -Name 'dc1' -PoolMoRef 'gone'), ($script:Asked -join ','))
    }
    Test-That 'copy: two on one host, told apart by the lab''s pool' $pool @('vm-61', '', '', 'resource_pools,hosts,resource_pools,hosts')

    # ---- every test off: "Booted only", or not proven -----------------------
    $bo = { param($h) $b = @{ result = 'Success'; heartbeat = 'Disabled'; ping = 'Disabled'; test_script = 'Disabled'; validation = $null; virus_scan = ''; yara_scan = 'Disabled' }; foreach ($k in $h.Keys) { $b[$k] = $h[$k] }; Test-SbaBootOnlyRow -Row $b }
    Test-That 'boot only: every test off' (& $bo @{}) $true
    Test-That 'boot only: not with a heartbeat, a ping, a scan or an application test' @((& $bo @{ heartbeat = 'Success' }), (& $bo @{ ping = 'Success' }), (& $bo @{ validation = 'Success' }), (& $bo @{ test_script = 'Success' })) @($false, $false, $false, $false)
    Test-That 'boot only: not a failed machine, nor one from before' @((& $bo @{ result = 'Failed' }), (& $bo @{ heartbeat = ''; ping = '' })) @($false, $false)
    $newB = {
        $g0 = & $newG; $g0.BootSeen = $false; $g0.BootNo = 0; $g0.BootTries = 0; $g0.BootReadAt = $null; $g0.BootFast = $false; $g0.BootLimit = 600
        & $q "UPDATE run_vm SET result = 'Success', state = 'Stopped', heartbeat = 'Disabled', ping = 'Disabled', test_script = 'Disabled' WHERE run_id = @r;" @{ r = $script:run }
        & $orch { $script:ToolsNow = 'running'; function script:Get-SbaVcGuestState { if ($script:GuestThrows) { throw 'no answer' }; $script:GuestReads++; [pscustomobject]@{ Power = 'poweredOn'; Tools = $script:ToolsNow; ToolsVersion = ''; Ips = @('10.1.1.5'); Heartbeat = 'green'; UptimeSec = 60; CpuMhz = 5; Crashed = $false; Question = '' } } }
        $g0
    }
    $ev = { param($g0, $tools, $recs) $g0.BootReadAt = $null; & $orch { param($a0, $t0, $b0, $c0) $script:ToolsNow = $t0; Invoke-SbaRunBootEvidence -Queue $a0 -Task $b0 -Records $c0 } $g0 $tools (& $tk 'Disabled' 'Disabled') $recs }
    $end = { param($g0, $recs) & $orch { param($a0, $b0, $c0) [void](Complete-SbaBootOnly -Queue $a0 -RunId $b0 -Records $c0) } $g0 $script:run $recs; [string](Invoke-SbaDbScalar -Sql 'SELECT result FROM run_vm WHERE run_id = @r;' -Params @{ r = $script:run }) }
    $pw = { param($sec, $out = 'Succeeded') [pscustomobject]@{ Title = 'm1 - Powering on'; Outcome = $out; StartTime = (Get-Date).AddSeconds(-$sec - 5); EndTime = $(if ($out -eq 'None') { $null } else { (Get-Date).AddSeconds(-5) }) } }
    $g0 = & $newB; & $ev $g0 'not running' @((& $pw 20 'None')); $f0 = $g0.BootFast; & $ev $g0 'running' @((& $pw 90))
    Test-That 'boot only: polled often while it starts, Tools seen, passed' @($f0, $g0.BootSeen, $g0.BootFast, (& $end $g0 @((& $pw 90)))) @($true, $true, $false, 'Success')
    Test-That 'boot only: one read of vCenter, none while it starts' (& $orch { $script:GuestReads }) 1
    $g0 = & $newB; foreach ($k in 1..5) { & $ev $g0 'not running' @((& $pw 90)) }
    Test-That 'boot only: at most two reads' (& $orch { $script:GuestReads }) 2
    $g0 = & $newB; & $ev $g0 'not running' @((& $pw 595))
    Test-That 'boot only: started, says Veeam, and Tools silent: not verified' (& $end $g0 @((& $pw 595))) 'NotVerified'
    Test-That 'boot only: the reason' ([string](Invoke-SbaDbScalar -Sql 'SELECT error_message FROM run_vm WHERE run_id = @r;' -Params @{ r = $script:run }) -like 'Cannot be verified: every test of this machine is off*') $true
    $g0 = & $newB; & $orch { $script:GuestThrows = $true }; & $ev $g0 'running' @((& $pw 90))
    Test-That 'boot only: vCenter silent, Veeam did not wait the whole limit: passed' (& $end $g0 @((& $pw 90))) 'Success'
    $g0 = & $newB; & $orch { $script:GuestThrows = $true }; & $ev $g0 'running' @((& $pw 598))
    Test-That 'boot only: vCenter silent, Veeam waited the whole limit: not verified' (& $end $g0 @((& $pw 598))) 'NotVerified'
    $g0 = & $newB; & $ev $g0 'not running' @((& $pw 20 'None'))
    Test-That 'boot only: Tools silent only while it was starting proves nothing' (& $end $g0 @((& $pw 90))) 'Success'
    $g0 = & $newB; & $q "UPDATE run_vm SET heartbeat = 'Success' WHERE run_id = @r;" @{ r = $script:run }
    Test-That 'boot only: a machine with a test is left alone' (& $end $g0 @((& $pw 598))) 'Success'
    $g0 = & $newB; & $orch { param($a0, $b0) Invoke-SbaRunBootEvidence -Queue $a0 -Task $b0 -Records @() } $g0 (& $tk 'Success' 'Disabled')
    Test-That 'boot only: and vCenter is not read for it' @((& $orch { $script:GuestReads }), $g0.BootFast) @(0, $false)
    & $q "DELETE FROM run_vm WHERE vm_id = 3;"
    $script:run++; & $q "INSERT INTO run (id, cycle_id, run_date, round, status) VALUES (@r, 4, '2027-03-09', 1, 'completed');" @{ r = $script:run }
    & $q "INSERT INTO run_vm (run_id, vm_id, state, result, heartbeat, ping, test_script) VALUES (@r, 3, 'Stopped', 'Success', 'Disabled', 'Disabled', 'Disabled');" @{ r = $script:run }
    Test-That 'boot only: the machine list knows' ([int](Invoke-SbaDbScalar -Sql 'SELECT boot_only FROM v_vm_last_result WHERE vm_id = 3;')) 1
    & $q "UPDATE vm SET test_overrides = '{""test.heartbeat"":false,""test.ping"":false}', role = NULL, is_present = 1, restorable = 1, is_excluded = 0 WHERE id = 3;"
    $an = @(Get-SbaConfigAnomalies | Where-Object Key -like 'tests.none*')
    Test-That 'boot only: the alert' @($an.Count, $an[0].Key, $an[0].Severity, ($an[0].Finding -like '1 machine with every test off: *')) @(1, 'tests.noneOnMachine', 'info', $true)
    & $q "UPDATE vm SET test_overrides = NULL WHERE id = 3;"

    # ---- named like a domain controller -------------------------------------
    Test-That 'dc: names that are' @('dc1', 'DC', 'DC_DR01', 'DC01-Q1lN', 'PDC01', 'ABCDEFDC01-a1B2', 'SITEDC5-c3D4', 'DC-pW0z', 'srv-dc2.x' | Where-Object { -not (Test-SbaNamedLikeDc -Name $_) }) @()
    Test-That 'dc: names that are not' @('010-dc-prod-01-e5F6', 'DCARCHIVE-iyb0', 'APPDCAPI01-g7H8', 'ADCONNECT', 'DCSrv-DR', 'sql-01', 'TESTPRODCRM1', '' | Where-Object { Test-SbaNamedLikeDc -Name $_ }) @()
    $js = [IO.File]::ReadAllText((Join-Path $root 'webui\app.js'))
    Test-That 'dc: the console has the same pattern' $js.Contains('/^(p|b|ro|ad)?dc\d{0,3}([-_. (]|$)|dc\d{1,3}([-_. (]|$)/i') $true
    & $q "UPDATE vm SET name = 'dc9', role = NULL, is_present = 1, restorable = 1, is_excluded = 0 WHERE id = 3;"
    $an = @(Get-SbaConfigAnomalies | Where-Object Key -eq 'tests.dcWithoutRole')
    Test-That 'dc: the alert' @($an.Count, $an[0].Severity, $an[0].Finding) @(1, 'info', '1 machine is named like a domain controller, without the domain controller role: dc9')
    & $q "UPDATE vm SET role = 'DNSServer,DomainControllerNonAuthoritative' WHERE id = 3;"
    Test-That 'dc: gone with the role' @(Get-SbaConfigAnomalies | Where-Object Key -eq 'tests.dcWithoutRole').Count 0
    & $q "UPDATE vm SET name = 'm3', role = NULL WHERE id = 3;"

    # ---- vCenter is asked no more than it has to be -------------------------
    $vt = & $vcm {
        $script:Calls = New-Object System.Collections.Generic.List[string]
        function script:Invoke-SbaVcApi { param($Path, $VcHost, $Method, $Query, $Body, $CorrelationId)
            [void]$script:Calls.Add($Path)
            if ($Path -eq '/api/cis/tagging/tag') { return @('t1', 't2') }
            if ($Path -eq '/api/cis/tagging/category') { return @('c1') }
            if ($Path -like '/api/cis/tagging/category/*') { return [pscustomobject]@{ name = 'Tier' } }
            if ($Path -like '/api/cis/tagging/tag/*') { return [pscustomobject]@{ name = ($Path -split '/')[-1]; category_id = 'c1' } }
            if ($Path -eq '/api/cis/tagging/tag-association') { return @([pscustomobject]@{ tag_id = 't1'; object_ids = @([pscustomobject]@{ type = 'VirtualMachine'; id = 'vm-1' }) }) }
        }
        $a = Get-SbaVcTagAttachments -VcHost 'vc-a.x'; $n1 = $script:Calls.Count; $script:Calls.Clear()
        $b = Get-SbaVcTagAttachments -VcHost 'vc-a.x'; $n2 = $script:Calls.Count
        [pscustomobject]@{ First = $n1; Second = $n2; Same = (($a.ByObject['VirtualMachine|vm-1'][0].t) + '/' + ($b.ByObject['VirtualMachine|vm-1'][0].c) + '/' + $b.Tags + '/' + $b.Categories) }
    }
    Test-That 'calls: tag names are kept, what they are on is read again' @($vt.First, $vt.Second, $vt.Same) @(6, 2, 't1/Tier/2/1')
    $dc = & $vcm {
        $script:Calls = New-Object System.Collections.Generic.List[string]
        function script:Invoke-SbaVcVim { param($VcHost, $Path, $Method, $Body, $CorrelationId) [void]$script:Calls.Add($Path)
            if ($Path -like '/VirtualMachine/*/parent') { return [pscustomobject]@{ type = 'Folder'; value = 'group-v9' } }
            if ($Path -like '/Folder/*/parent') { return [pscustomobject]@{ type = 'Datacenter'; value = 'dc-9' } }
            'DC nine' }
        foreach ($m0 in 'vm-91', 'vm-91', 'vm-92') { [void](Get-SbaVcVmDatacenter -VcHost 'vc-a.x' -MoRef $m0) }
        $script:Calls.Count
    }
    Test-That 'calls: a copy''s datacenter: four reads for three pictures of two machines' $dc 4
    & $q "UPDATE vm SET vcenter = 'vc-a.x', is_present = 1 WHERE id = 1;"
    $ct = & $vcm { $script:Calls = New-Object System.Collections.Generic.List[string]; function script:Invoke-SbaVcApi { param($Path) [void]$script:Calls.Add($Path); @() }; $r = Test-SbaVcRest -VcHost 'vc-a.x'; @($r.Reachable, ($script:Calls -join ',')) }
    Test-That 'calls: a connection test does not list the estate' $ct @($true, '/api/vcenter/datacenter')

    # ---- the monthly report --------------------------------------------------
    & $q "UPDATE vm SET is_present = 0;"
    foreach ($k in 1..3) { & $q "INSERT INTO vm (vcenter, moref, name, backup_job_name, restorable, is_excluded, is_present, test_frequency, latest_rp_utc, first_seen_utc) VALUES ('vc-r.x', 'vm-r$k', 'rep-$k', 'Job R', 1, 0, 1, 'normal', '2026-07-30T20:00:00Z', '2026-06-01T00:00:00Z');" }
    $rid = @{}; foreach ($k in 1..3) { $rid[$k] = [int](Invoke-SbaDbScalar -Sql "SELECT id FROM vm WHERE moref = 'vm-r$k';") }
    $rcy = [int](Invoke-SbaDbScalar -Sql 'SELECT MAX(id) FROM cycle;')
    foreach ($dd in '05', '20') { & $q "INSERT INTO run (cycle_id, run_date, round, status, trigger, started_utc, ended_utc, passed, failed) VALUES ($rcy, '2026-07-$dd', 1, 'completed', 'schedule', '2026-07-${dd}T20:00:00Z', '2026-07-${dd}T20:20:00Z', 1, 1);" }
    $r1 = [int](Invoke-SbaDbScalar -Sql "SELECT MIN(id) FROM run WHERE run_date = '2026-07-05';"); $r2 = [int](Invoke-SbaDbScalar -Sql "SELECT MIN(id) FROM run WHERE run_date = '2026-07-20';")
    $rv = { param($run, $vm, $res, $day, $ping, $sec) & $q "INSERT INTO run_vm (run_id, vm_id, restore_point_utc, state, result, heartbeat, ping, duration_sec, error_message, backup_job_name, ended_utc) VALUES ($run, $vm, '2026-07-${day}T01:00:00Z', 'Stopped', '$res', 'Success', '$ping', $sec, $(if ($res -eq 'Failed') { "'Running ping test(s)'" } else { 'NULL' }), 'Job R', '2026-07-${day}T20:10:00Z');" }
    & $rv $r1 $rid[1] 'Success' '05' 'Success' 120
    & $rv $r1 $rid[2] 'Failed' '05' 'Failed' 300
    & $rv $r2 $rid[2] 'Success' '20' 'Success' 240
    & $rv $r1 $rid[3] 'Success' '05' 'Success' 60
    & $rv $r2 $rid[3] 'Failed' '20' 'Failed' 300
    $rd = Get-SbaComplianceData -Month '2026-07'
    $rm = @(Get-SbaReportMachines -Data $rd)
    Test-That 'report: the last verdict of each machine' @($rm | Sort-Object Name | ForEach-Object { '{0} {1}' -f $_.Name, $_.State }) @('rep-1 proven', 'rep-2 proven', 'rep-3 failed')
    Test-That 'report: its proven machines are the coverage''s' @(@($rm | Where-Object Proven).Count, $rd.MachinesProven) @(3, 3)
    Test-That 'report: the newest proof, not the newest verification' @($rm | Sort-Object Name | ForEach-Object { '{0} {1:dd}' -f $_.Sec, $_.RpUtc }) @('120 05', '240 20', '60 05')
    $rf = @(Get-SbaReportFindings -Data $rd -Machines $rm -Actions (Get-SbaComplianceActions -Data $rd))
    Test-That 'report: one finding for the failure, with the test that failed' @($rf[0].What, $rf[0].Tone, ($rf[0].Names -join ',')) @('1 machine failed the ping test', 'crit', 'rep-3')
    Test-That 'report: the mail lists what the report lists' @(($mh = Get-SbaComplianceMailHtml -Month '2026-07').Contains('1 machine failed the ping test'), $mh.Contains('rep-2')) @($true, $false)
    $rh = Get-SbaComplianceHtml -Month '2026-07'
    Test-That 'report: complete, one file, on A4 landscape' @(($rh.TrimEnd() -like '*</html>'), ($rh -match 'src="http|href="http'), $rh.Contains('A4 landscape'), (@('rep-1', 'rep-2', 'rep-3' | Where-Object { -not $rh.Contains($_) }).Count)) @($true, $false, $true, 0)
    Test-That 'report: coverage, then time and age, then the findings before the failures' @(@([regex]::Matches($rh, '<h2>([^<]+)</h2>') | ForEach-Object { $_.Groups[1].Value }) | Select-Object -First 4) @('Coverage', 'Verification time and backup age', 'Findings', 'Failed verifications')
    # A run's document with Veeam's log (25/11/2026), also a block of one line.
    $ld = ConvertTo-SbaExportDoc -Doc ('{"title":"Run","landscape":true,"sections":[{"type":"log","heading":"Veeam log of m1","note":"Job.x.log","blocks":[{"t":"Ping","lines":[["10:00:00",0,1,"a <b>"]],"more":3},{"t":"Boot","lines":[["10:00:01",2,9,"bad"],["10:00:02",1,0,"hm"]],"more":0}]},{"type":"log","heading":"Veeam log of m2","note":"No log folder","blocks":[]}]}' | ConvertFrom-Json)
    Test-That 'export: the log''s lines, levels and depth' @(($ld.sections[0].blocks | ForEach-Object { ($_.lines | ForEach-Object { '{0}/{1}/{2}' -f $_.l, $_.d, $_.x }) -join ' ' }) -join '|') @('0/1/a <b>|2/8/bad 1/0/hm')
    $lh = Get-SbaExportHtml -Doc $ld -By 'x'
    Test-That 'export: the log is drawn, escaped; a machine without one says why' @($lh.Contains('a &lt;b&gt;'), ($lh -match '<div class="vl e">'), $lh.Contains('3 more lines in the file'), $lh.Contains('No log folder'), ([regex]::Matches($lh, '<div class="vlog">').Count)) @($true, $true, $true, $true, 1)
    Test-That 'report: the middle and the 90% of a list' @((Get-SbaReportPercentile -Values @(10, 1, 5, 7, 3) -P .5), (Get-SbaReportPercentile -Values @(1..10) -P .9), (Get-SbaReportPercentile -Values @() -P .5)) @(5.0, 9.0, $null)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $deck = { param($mo) $pp = Export-SbaCompliancePptx -Month $mo
        $zz = [IO.Compression.ZipFile]::OpenRead($pp); $o = @{ Bad = 0; Titles = @(); Text = '' }
        try {
            foreach ($en in $zz.Entries) {
                if ($en.FullName -notmatch '\.(xml|rels)$') { continue }
                $sr = [IO.StreamReader]::new($en.Open()); $xt = $sr.ReadToEnd(); $sr.Dispose(); try { [void][xml]$xt } catch { $o.Bad++ }
                if ($en.FullName -match '^ppt/slides/slide(\d+)\.xml$') { $no = [int]$Matches[1]; if ($xt -match '<p:ph type="title"/>.*?<a:t>([^<]*)</a:t>') { $o.Titles += ('{0:D2} {1}' -f $no, $Matches[1]) }; $o.Text += $xt }
            }
        } finally { $zz.Dispose(); Remove-Item -LiteralPath $pp -Force }
        [pscustomobject]$o }
    $dk = & $deck '2026-07'
    Test-That 'slides: the report''s order, every part well formed' @($dk.Bad, ((@($dk.Titles | Sort-Object) | Select-Object -First 5) -join '|')) @(0, '01 Backup verification report|02 Coverage|03 Verification time and backup age|04 Findings|05 Failed verifications')
    Test-That 'slides: every machine, no placeholder left' @((@('rep-1', 'rep-2', 'rep-3' | Where-Object { -not $dk.Text.Contains($_) }).Count), ($dk.Text -match '\{NO\}|\{TOTAL\}')) @(0, $false)
    Test-That 'slides: a month with nothing in it' ((& $deck '2026-01').Bad) 0
    Test-That 'report: a month with nothing in it' ((Get-SbaComplianceHtml -Month '2026-01').Contains('</html>')) $true

    # ---- silent nights (25/11/2026) ------------------------------------------
    # The day guard: a finished Verify now is not the day's run.
    foreach ($tb in 'run_vm_log', 'run_vm', 'run', 'cycle', 'vm') { & $q "DELETE FROM $tb;" }
    $today = (Get-Date).Date; $fd = { param($d) $d.ToString('yyyy-MM-dd') }
    & $q "INSERT INTO cycle (id, label, period_start, period_end, quota_per_day, round, status, often_times) VALUES (50, 'now', @s, @e, 3, 1, 'active', 2);" @{ s = (& $fd $today.AddDays(-8)); e = (& $fd $today.AddDays(11)) }
    $mkRun = { param($id, $day, $trig, $st, $sel = 0, $ok = 0, $bad = 0)
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status, trigger, selected, passed, warned, failed, skipped, started_utc, heartbeat_utc) VALUES (@i, 50, @d, 1, @s, @t, @n, @p, 0, @f, 0, @u, @u);" @{ i = $id; d = (& $fd $day); s = $st; t = $trig; n = $sel; p = $ok; f = $bad; u = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } }
    & $mkRun 900 $today 'ondemand' 'completed' 1 1
    Test-That 'day: a finished Verify now leaves the day open' @(($null -eq (Get-SbaDayRun -Date (& $fd $today))), ($null -eq (Get-SbaRunPreflight))) @($true, $true)
    & $mkRun 901 $today 'manual' 'completed' 3 3; & $mkRun 902 $today 'ondemand' 'completed' 1 1
    Test-That 'day: a run started by hand stands for it, whatever came after' @((Get-SbaDayRun -Date (& $fd $today))['id'], (Get-SbaRunPreflight).Status) @(901, 'skipped-already-ran')
    & $mkRun 903 $today 'ondemand' 'running' 1
    Test-That 'day: two never drive the labs at once' (Get-SbaRunPreflight).Status 'skipped-in-progress'
    & $q "DELETE FROM run;"

    # Slots: the task at 14:00, registered five days ago.
    $now = $today.AddHours(20)
    $tk = { param($h = @{}) $o = @{ Enabled = $true; TimeOfDay = '14:00'; StartsOn = $today.AddDays(-5).AddHours(14); State = 'Ready'; LastRunTime = $today.AddDays(-9); LastTaskResult = 0 }; foreach ($k in $h.Keys) { $o[$k] = $h[$k] }; [pscustomobject]$o }
    Set-SbaSetting -Key 'schedule.resumedUtc' -Value ''
    Test-That 'slots: from the day it was registered, all missed' @(($s = @(Get-SbaScheduleSlots -Now $now -Task (& $tk) -UptimeMinutes 600)).Count, @($s | Where-Object Missed).Count) @(6, 6)
    Test-That 'missed: how many in a row, and that Windows did not start it' @(($m = Get-SbaMissedRun -Now $now -Task (& $tk) -UptimeMinutes 600).Days, $m.Started, ($m.Why -like 'Windows did not start*')) @(6, $false, $true)
    Test-That 'missed: started, and ended without a run' @(($m = Get-SbaMissedRun -Now $now -Task (& $tk @{ LastRunTime = $today.AddHours(14); LastTaskResult = 5 }) -UptimeMinutes 600).Started, ($m.Why -match 'ended without opening a run: Nothing to do - another run')) @($true, $true)
    Test-That 'missed: not judged before two hours, while it runs, or just after a start' @(
        (Get-SbaMissedRun -Now $today.AddHours(15) -Task (& $tk @{ StartsOn = $today.AddHours(14) }) -UptimeMinutes 600), (Get-SbaMissedRun -Now $now -Task (& $tk @{ State = 'Running' }) -UptimeMinutes 600),
        (Get-SbaMissedRun -Now $now -Task (& $tk) -UptimeMinutes 20), (Get-SbaMissedRun -Now $now -Task (& $tk @{ Enabled = $false }) -UptimeMinutes 600), (Get-SbaMissedRun -Now $now -Task $null -UptimeMinutes 600) | Where-Object { $_ }) @()
    Set-SbaSetting -Key 'schedule.resumedUtc' -Value ($today.AddHours(16).ToUniversalTime().ToString('o'))
    Test-That 'missed: not the days it was paused' (@(Get-SbaScheduleSlots -Now $now -Task (& $tk) -UptimeMinutes 600).Count) 0
    Set-SbaSetting -Key 'schedule.resumedUtc' -Value ''
    & $q "INSERT INTO maintenance_window (start_date, end_date, reason) VALUES (@a, @a, 'freeze');" @{ a = (& $fd $today) }
    & $mkRun 910 $today.AddDays(-1) 'schedule' 'completed' 3 3
    Test-That 'missed: not in a maintenance window, so the last one due was made' ($null -eq (Get-SbaMissedRun -Now $now -Task (& $tk) -UptimeMinutes 600)) $true
    & $q "DELETE FROM maintenance_window;"
    & $mkRun 911 $today 'ondemand' 'completed' 1 1
    Test-That 'missed: a Verify now does not stand for it' (Get-SbaMissedRun -Now $now -Task (& $tk) -UptimeMinutes 600).Days 1
    & $mkRun 912 $today 'manual' 'completed' 3 3
    Test-That 'missed: a run by hand does' ($null -eq (Get-SbaMissedRun -Now $now -Task (& $tk) -UptimeMinutes 600)) $true
    $mh = Get-SbaMissedRunNoticeHtml -Miss ([pscustomobject]@{ Slot = [datetime]'2026-11-24 14:00'; Days = 3; Started = $false; Why = 'Windows <b>.' })
    Test-That 'missed: its e-mail' @($mh.Subject, $mh.Html.Contains('Windows &lt;b&gt;.'), $mh.Html.Contains('<b>3</b> in a row')) @('SureBackup Automation - the scheduled run of 24/11/2026 14:00 was not made', $true, $true)

    # A run that verified nothing: an alert, its reason on screen, its digest.
    & $q "DELETE FROM run;"
    & $q "INSERT INTO vm (id, vcenter, moref, name, is_present, restorable, is_excluded, test_frequency, first_seen_utc) VALUES (71, 'vc', 'vm-71', 'sil-1', 1, 1, 0, 'normal', @f);" @{ f = $today.AddDays(-200).ToUniversalTime().ToString('o') }
    & $mkRun 920 $today.AddDays(-2) 'schedule' 'completed' 1 1; & $mkRun 921 $today.AddDays(-1) 'schedule' 'completed' 1 0; & $mkRun 922 $today 'schedule' 'completed' 1 0; & $mkRun 923 $today 'ondemand' 'completed' 1 1
    & $q "INSERT INTO run_vm (run_id, vm_id, state, result, placement_reason) VALUES (922, 71, 'Skipped', 'Skipped', 'No eligible virtual lab. Lab A: no answer');"
    $al = @(Get-SbaAlerts | Where-Object { $_.Key -eq 'run.nothingVerified' })
    Test-That 'nothing verified: the last two runs, with the reason' @($al.Count, $al[0].Title, $al[0].RunId, $al[0].Detail) @(1, 'The last 2 runs verified nothing', 922, 'No eligible virtual lab. Lab A: no answer')
    Test-That 'nothing verified: the run says why' ([string]@(Get-SbaRunVms -RunId 922)[0]['error_message']) 'No eligible virtual lab. Lab A: no answer'
    Test-That 'nothing verified: the digest''s subject' ((Get-SbaDigestSubject -RunId 922) -like '`[Nothing verified`]*') $true
    Test-That 'nothing verified: its body' ((Get-SbaDigestHtml -RunId 922).Contains('The machine was not verified')) $true
    & $mkRun 924 $today 'manual' 'completed' 1 1
    Test-That 'nothing verified: gone after a run that did' (@(Get-SbaAlerts | Where-Object { $_.Key -eq 'run.nothingVerified' }).Count) 0

    # Overdue: the day first promised, whatever cycles were started over since.
    foreach ($tb in 'run_vm', 'run', 'cycle') { & $q "DELETE FROM $tb;" }
    $cyc = { param($id, $from, $to, $st = 'completed') & $q "INSERT INTO cycle (id, label, period_start, period_end, quota_per_day, round, status, often_times) VALUES (@i, @l, @s, @e, 3, 1, @st, 2);" @{ i = $id; l = "c$id"; s = (& $fd $today.AddDays($from)); e = (& $fd $today.AddDays($to)); st = $st } }
    & $cyc 60 -60 -41; & $cyc 61 -40 -11; & $cyc 62 -25 4; & $cyc 63 -8 11 'active'
    $keepMode = Get-SbaSetting -Key 'rotation.cycleMode'; $keepDays = Get-SbaSetting -Key 'rotation.rollingDays'
    Set-SbaSetting -Key 'rotation.cycleMode' -Value 'rollingDays'; Set-SbaSetting -Key 'rotation.rollingDays' -Value 20
    & $q "UPDATE cycle SET label = @l WHERE id = 63;" @{ l = 'rolling-' + (& $fd $today.AddDays(-8)) }
    $seenRun = { param($vm, $ago, $res = 'Success') $script:rid = [int](Invoke-SbaDbScalar -Sql 'SELECT COALESCE(MAX(id), 0) + 1 FROM run;'); & $q "INSERT INTO run (id, cycle_id, run_date, round, status, trigger) VALUES (@i, 60, @d, 1, 'completed', 'schedule');" @{ i = $script:rid; d = (& $fd $today.AddDays(-$ago)) }; & $q "INSERT INTO run_vm (run_id, vm_id, state, result) VALUES (@r, @v, 'Done', @x);" @{ r = $script:rid; v = $vm; x = $res } }
    foreach ($i in 72..75) { & $q "INSERT INTO vm (id, vcenter, moref, name, is_present, restorable, is_excluded, test_frequency, first_seen_utc) VALUES (@i, 'vc', @m, @m, 1, 1, 0, 'normal', @f);" @{ i = $i; m = "vm-$i"; f = $today.AddDays($(if ($i -eq 75) { -5 } else { -200 })).ToUniversalTime().ToString('o') } }
    & $seenRun 71 50; & $seenRun 72 30; & $seenRun 73 15; & $seenRun 74 50 'Failed'
    $dueOf = { param($id) $x = @(Get-SbaVmDue -VmId $id)[0]; '{0} {1}' -f $x.Overdue, $(if ($x.WasDueBy) { [int](([datetime]$x.WasDueBy) - $today).TotalDays }) }
    Test-That 'overdue: cycles cut short do not move the promised day' (& $dueOf 71) 'True -11'
    Test-That 'overdue: its own promised day is still ahead' (& $dueOf 72) 'False '
    Test-That 'overdue: tested within the length of a cycle' (& $dueOf 73) 'False '
    Test-That 'overdue: a failure was a test' (& $dueOf 74) 'True -11'
    Test-That 'overdue: a new machine is not' (& $dueOf 75) 'False '
    # The draw takes the overdue first, by the day each was promised for; a
    # machine that twice could not be verified this round waits its turn again.
    & $q "UPDATE vm SET is_excluded = 1 WHERE id NOT IN (71, 72, 73, 74, 75);"
    $drawn = { param($n, $seed) (@((Select-SbaRotationVms -Quota $n -Seed $seed).Selected | ForEach-Object { $_.VmId } | Sort-Object) -join ' ') }
    Test-That 'draw: the overdue before the rest, whatever the seed' @(@(1..12 | ForEach-Object { & $drawn 2 $_ }) | Select-Object -Unique) @('71 74')
    Test-That 'draw: an overdue machine that is More often too' @((& $q "UPDATE vm SET test_frequency = 'often' WHERE id IN (72, 73);"), @(@(1..12 | ForEach-Object { & $drawn 2 $_ }) | Select-Object -Unique) | Where-Object { $_ }) @('71 74')
    & $q "UPDATE vm SET test_frequency = 'normal' WHERE id IN (72, 73);"
    & $seenRun 71 1 'Skipped'; & $q "UPDATE run SET cycle_id = 63 WHERE id = @i;" @{ i = $script:rid }
    Test-That 'draw: skipped once, still first' @(@(1..12 | ForEach-Object { & $drawn 2 $_ }) | Select-Object -Unique) @('71 74')
    & $seenRun 71 0 'Skipped'; & $q "UPDATE run SET cycle_id = 63 WHERE id = @i;" @{ i = $script:rid }
    $tw = @(1..12 | ForEach-Object { & $drawn 2 $_ })
    Test-That 'draw: skipped twice, it no longer takes every night' @(@($tw | Where-Object { $_ -notlike '*74*' }).Count, (@($tw | Where-Object { $_ -notlike '*71*' }).Count -gt 0)) @(0, $true)
    Test-That 'draw: it stays overdue and in the pool' @((& $dueOf 71), (& $drawn 5 1)) @('True -11', '71 72 73 74 75')
    Set-SbaSetting -Key 'rotation.rollingDays' -Value 90
    & $q "UPDATE cycle SET period_end = @e WHERE id = 63;" @{ e = (& $fd $today.AddDays(81)) }
    Test-That 'overdue: a longer cycle turns nothing overdue' (& $dueOf 71) 'False '
    Set-SbaSetting -Key 'rotation.rollingDays' -Value 20
    & $q "UPDATE vm SET is_excluded = 1 WHERE id = 71;"; & $q "UPDATE cycle SET period_end = @e WHERE id = 63;" @{ e = (& $fd $today.AddDays(11)) }
    Test-That 'overdue: not while set to Don''t verify' (& $dueOf 71) 'False '
    Set-SbaSetting -Key 'rotation.cycleMode' -Value $keepMode; Set-SbaSetting -Key 'rotation.rollingDays' -Value $keepDays

    # ---- the draw (25/11/2026) ---------------------------------------------
    # Ten machines in a 20-day cycle that began eight days ago; the run of
    # every case is a new estate, so no case leans on another.
    $estate = { param([int[]]$Ids = @(1..10))
        foreach ($tb in 'run_vm', 'run', 'cycle', 'vm_dependency', 'vm') { & $q "DELETE FROM $tb;" }
        & $cyc 63 -8 11 'active'
        & $q "UPDATE cycle SET label = @l WHERE id = 63;" @{ l = 'rolling-' + (& $fd $today.AddDays(-8)) }
        foreach ($i in $Ids) { & $q "INSERT INTO vm (id, vcenter, moref, name, is_present, restorable, is_excluded, test_frequency, first_seen_utc, power_state) VALUES (@i, 'vc', @m, @m, 1, 1, 0, 'normal', @f, 'POWERED_ON');" @{ i = $i; m = "vm-$i"; f = $today.AddDays(-7).ToUniversalTime().ToString('o') } } }
    $ran = { param($vm, $ago, $res = 'Success', $round = 1, $err = $null)
        $script:rid = [int](Invoke-SbaDbScalar -Sql 'SELECT COALESCE(MAX(id), 0) + 1 FROM run;')
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status, trigger) VALUES (@i, 63, @d, @r, 'completed', 'schedule');" @{ i = $script:rid; d = (& $fd $today.AddDays(-$ago)); r = $round }
        & $q "INSERT INTO run_vm (run_id, vm_id, state, result, error_message) VALUES (@r, @v, 'Done', @x, @e);" @{ r = $script:rid; v = $vm; x = $res; e = $(if ($err) { $err } else { [DBNull]::Value }) } }
    $ids = { param($n, $seed = 5) @((Select-SbaRotationVms -Quota $n -Seed $seed).Selected | ForEach-Object { $_.VmId }) }
    $set = { param($n, $seed = 5) (@(& $ids $n $seed) | Sort-Object) -join ' ' }
    $always = { param($n) @(1..12 | ForEach-Object { & $set $n $_ } | Select-Object -Unique) }
    Set-SbaSetting -Key 'rotation.cycleMode' -Value 'rollingDays'; Set-SbaSetting -Key 'rotation.rollingDays' -Value 20
    Set-SbaSetting -Key 'rotation.onPoolExhausted' -Value 'newRound'; Set-SbaSetting -Key 'rotation.prioritizeNeverVerified' -Value $true

    & $estate
    Test-That 'draw: one seed, one draw' ((& $ids 4 7) -join ' ') ((& $ids 4 7) -join ' ')
    Test-That 'draw: another seed, another' (@(1..8 | ForEach-Object { & $set 3 $_ } | Select-Object -Unique).Count -gt 1) $true
    Test-That 'draw: no machine twice, and as many as asked for' @(@(& $ids 10 | Select-Object -Unique).Count, @(& $ids 4).Count) @(10, 4)
    & $q "UPDATE vm SET is_excluded = 1 WHERE id = 1; UPDATE vm SET restorable = 0 WHERE id = 2; UPDATE vm SET is_present = 0 WHERE id = 3;"
    Test-That 'draw: not Don''t verify, not without a restore point, not gone' (& $set 10) '4 5 6 7 8 9 10'
    & $estate
    & $ran 1 2; & $ran 2 2 'Warning'; & $ran 3 2 'Failed'; & $ran 4 2 'Skipped'; & $ran 5 2 'NotVerified' 1 'Lab failed'
    Test-That 'draw: a verdict leaves the pool, a failure too; none stays' @((Select-SbaRotationVms -Quota 1 -Seed 1).PoolBefore, (Get-SbaRotationPoolCount -CycleId 63 -Round 1)) @(7, 7)
    Test-That 'draw: what the infrastructure kept from a verdict goes first' (& $always 1) '5'
    & $ran 5 1 'NotVerified' 1 'Lab failed'; & $ran 5 0 'NotVerified' 1 'Lab failed'
    Test-That 'draw: but not after two retries' (@(& $always 1).Count -gt 1) $true
    & $estate @(1..6)
    foreach ($i in 1..4) { & $ran $i 12 }; & $cyc 62 -28 -9; & $q "UPDATE run SET cycle_id = 62;"
    Test-That 'draw: the never verified first' (& $always 2) '5 6'
    Set-SbaSetting -Key 'rotation.prioritizeNeverVerified' -Value $false
    Test-That 'draw: unless that is off' (@(& $always 2).Count -gt 1) $true
    Set-SbaSetting -Key 'rotation.prioritizeNeverVerified' -Value $true
    & $estate @(1..6)
    & $q "UPDATE vm SET test_frequency = 'often' WHERE id IN (3, 4);"
    Test-That 'draw: More often, whose part ends first, before the cycle' (& $always 2) '3 4'
    & $ran 3 1; & $ran 4 1
    Test-That 'draw: verified in this part, it waits for the next' (& $set 6) '1 2 3 4 5 6'
    Test-That 'draw: and only fills an empty place' @((Select-SbaRotationVms -Quota 6 -Seed 2).Selected | Where-Object { $_.Again } | ForEach-Object { $_.VmId } | Sort-Object) @(3, 4)
    & $estate @(1..4)
    & $ran 1 7; & $ran 2 3; & $ran 3 5
    Test-That 'draw: the last night is filled with the longest ago' @((Select-SbaRotationVms -Quota 3 -Seed 2).Selected | ForEach-Object { '{0}{1}' -f $_.VmId, $(if ($_.Again) { '+' }) }) @('4', '1+', '3+')
    Set-SbaSetting -Key 'rotation.onPoolExhausted' -Value 'idle'
    Test-That 'draw: with Rest it is not' (& $set 3) '4'
    & $ran 4 0
    Test-That 'draw: with Rest nothing is drawn once all are' @((Select-SbaRotationVms -Quota 3 -Seed 2 -AllowRoundRollover).Selected).Count 0
    Set-SbaSetting -Key 'rotation.onPoolExhausted' -Value 'newRound'
    $look = Select-SbaRotationVms -Quota 2 -Seed 2
    Test-That 'draw: a look ahead shows the next start without making it' @($look.Round, @($look.Selected).Count, [int](Invoke-SbaDbScalar -Sql 'SELECT round FROM cycle WHERE id = 63;')) @(2, 2, 1)
    $real = Select-SbaRotationVms -Quota 2 -Seed 2 -AllowRoundRollover
    Test-That 'draw: the run makes it, and draws the same' @($real.Round, (@($real.Selected.VmId) -join ' '), [int](Invoke-SbaDbScalar -Sql 'SELECT round FROM cycle WHERE id = 63;')) @(2, (@($look.Selected.VmId) -join ' '), 2)
    & $estate @(1..3)
    & $q "UPDATE vm SET power_state = 'POWERED_OFF' WHERE id = 1;"
    & $ran 1 1 'NotVerified' 1 'Its address could not be read from VMware Tools'
    foreach ($i in 1..3) { & $ran 2 $i 'NotVerified' 1 'dc1 could not be started with it' }
    & $ran 3 1 'NotVerified' 1 'Cannot be verified: every test of this machine is off'
    Test-That 'draw: the three that cannot be judged wait' (Get-SbaRotationPoolCount -CycleId 63 -Round 1) 0
    & $q "UPDATE vm SET power_state = 'POWERED_ON' WHERE id = 1;"
    Test-That 'draw: switched on, it is back' @((Select-SbaRotationVms -Quota 1 -Seed 1).Selected.VmId) @(1)

    # ---- placement (25/11/2026) --------------------------------------------
    # The real Get-SbaLabs over lab rows. Only vCenter is stood in for: the
    # port groups of a machine, by its moref.
    & $estate @(1..20)
    & $q "UPDATE vm SET memory_mib = 1024;"
    $nets = @{}
    & (Get-Command Get-SbaPlacementPlan).ScriptBlock.Module { param($map) $script:tNets = $map; function script:Get-SbaVcVmNetworkNames { param($VcHost, $MoRef, $CorrelationId) return , @($script:tNets[$MoRef]) } } $nets
    $lab = { param($id, $h = @{})
        $f = [ordered]@{ id = $id; vbr_lab_id = "L$id"; name = "Lab $id"; lab_type = 'Advanced'; esxi_host = "esx$id"; esxi_state = 'CONNECTED'; cache_datastore = "ds$id"; cache_free_bytes = 100GB; cache_capacity_bytes = 200GB
            is_enabled = 1; is_present = 1; vcenter = 'vc'; cache_reserve_pct = 20; host_cpu_threads = 16; host_mem_mib = 65536 }
        foreach ($k in $h.Keys) { $f[$k] = $h[$k] }
        $p = @{}; foreach ($k in $f.Keys) { $p[$k] = $f[$k] }
        & $q ('INSERT INTO lab ({0}) VALUES ({1});' -f ($f.Keys -join ', '), (@($f.Keys | ForEach-Object { '@' + $_ }) -join ', ')) $p }
    $labs = { param([hashtable]$Set) & $q 'DELETE FROM lab;'; foreach ($k in $Set.Keys) { & $lab $k $Set[$k] } }
    $m = { param($id, $mem = 1024, $cpu = 1, $gb = 10, $vc = 'vc')
        [pscustomobject]@{ VmId = $id; MoRef = "vm-$id"; VCenter = $vc; Name = "m$id"; CpuCount = $cpu; MemoryMib = $mem; ProvisionedBytes = [int64]($gb * 1GB); BackupJobId = 'j'; BackupJobName = 'j'; RepositoryName = 'r'; Role = ''; SeedRank = $id } }
    $plan = { param($vms) Get-SbaPlacementPlan -Vms @($vms) }
    $where = { param($pl) (@($pl.Assignments | Sort-Object VmId | ForEach-Object { '{0}>{1}' -f $_.VmId, $_.LabId }) -join ' ') }
    Set-SbaSetting -Key 'placement.minutesPerMachine' -Value 20
    foreach ($k in 'placement.testVCenter', 'placement.testFolder', 'placement.testTag') { Set-SbaSetting -Key $k -Value @{} }

    & $labs @{}
    $pl = & $plan (& $m 1)
    Test-That 'place: no lab at all' @(@($pl.Assignments).Count, $pl.Unplaced[0].Reason) @(0, 'No virtual labs were discovered in VBR. Create one in the Veeam console first.')
    & $labs @{ 1 = @{ is_enabled = 0; disabled_reason = 'works' }; 2 = @{ esxi_state = 'DISCONNECTED' }; 3 = @{ lab_type = 'Simple' }; 4 = @{ cache_datastore = '' }; 5 = @{ is_present = 0 } }
    $pl = & $plan (& $m 1)
    Test-That 'place: each lab that cannot be used, and why' @(@($pl.Assignments).Count, ($pl.Unplaced[0].Reason -match 'disabled by operator: works'), ($pl.Unplaced[0].Reason -match 'ESXi host esx2 is DISCONNECTED'), ($pl.Unplaced[0].Reason -match 'basic lab'), ($pl.Unplaced[0].Reason -match 'no cache datastore'), ($pl.Unplaced[0].Reason -match 'Lab 5')) @(0, $true, $true, $true, $true, $false)
    & $labs @{ 1 = @{}; 2 = @{} }
    Test-That 'place: the queues stay even' @((& $plan (1..6 | ForEach-Object { & $m $_ })).Assignments | Group-Object LabId | ForEach-Object { $_.Count }) @(3, 3)
    & $labs @{ 1 = @{ host_mem_pct = 80; host_cpu_pct = 5 }; 2 = @{ host_mem_pct = 20; host_cpu_pct = 30 } }
    Test-That 'place: between equal queues, the less loaded host' (& $where (& $plan (& $m 1))) '1>2'
    & $labs @{ 1 = @{ cap_vms_per_run = 2 }; 2 = @{ cap_vms_per_run = 1 } }
    $pl = & $plan (1..4 | ForEach-Object { & $m $_ })
    Test-That 'place: a lab''s limit for one run' @(@($pl.Assignments).Count, @($pl.Unplaced).Count, ($pl.Unplaced[0].Reason -match 'already holds 2 machines, its limit for one run')) @(3, 1, $true)
    & $labs @{ 1 = @{} }
    $pl = & $plan (1..14 | ForEach-Object { & $m $_ })
    Test-That 'place: what the 240-minute window holds at 20 a machine' @(@($pl.Assignments).Count, @($pl.Unplaced).Count, ($pl.Unplaced[0].Reason -match '240-minute run window')) @(12, 2, $true)
    & $labs @{ 1 = @{ cap_memory_mib = 8192 }; 2 = @{ cap_vcpu = 2 } }
    Test-That 'place: memory and vCPU by the largest machine, not the sum' (& $where (& $plan @((& $m 1 16384 2), (& $m 2 4096 4), (& $m 3 4096 4)))) '1>2 2>1 3>1'
    $pl = & $plan (& $m 1 16384 4)
    Test-That 'place: one that fits nowhere says what each lab lacks' @(@($pl.Assignments).Count, ($pl.Unplaced[0].Reason -match 'Lab 1: its largest machine would need 16384 MiB of 8192 allowed'), ($pl.Unplaced[0].Reason -match 'Lab 2: its largest machine would need 4 vCPU of 2 allowed')) @(0, $true, $true)
    & $labs @{ 1 = @{ cache_free_bytes = 10GB }; 2 = @{} }
    Test-That 'place: the redo log room, a tenth of the disk' (& $where (& $plan (1..2 | ForEach-Object { & $m $_ 1024 1 100 }))) '1>2 2>2'
    & $labs @{ 1 = @{ esxi_host = 'esx' }; 2 = @{ esxi_host = 'esx' } }
    Set-SbaSetting -Key 'placement.hostMemoryBudgetMib' -Value 10240
    $pl = & $plan @((& $m 1 8192), (& $m 2 8192))
    Test-That 'place: two labs of one host share its memory budget' @($pl.Assignments | ForEach-Object { $_.LabId }) @(1, 1)
    Set-SbaSetting -Key 'placement.hostMemoryBudgetMib' -Value 0
    & $labs @{ 1 = @{ vcenter = 'vc2' }; 2 = @{ cap_vms_per_run = 1 } }
    $pl = & $plan @((& $m 1), (& $m 2))
    Test-That 'place: a full lab at home is not left for another vCenter' @((& $where $pl), @($pl.Unplaced).Count) @('1>2', 1)
    $pl = & $plan (& $m 1 1024 1 10 'vc9')
    Test-That 'place: no lab at home, so another vCenter''s, and it says so' @(@($pl.Assignments).Count, $pl.Assignments[0].CrossVCenter, ($pl.Assignments[0].PlacementReason -match 'No virtual lab is configured on any host in this machine''s own vCenter vc9')) @(1, $true, $true)
    & $labs @{ 1 = @{ host_datacenter = 'DR' }; 2 = @{ host_datacenter = 'Prod'; host_mem_pct = 90; host_cpu_pct = 90 } }
    & $q 'UPDATE vm SET vc_folder = @f WHERE id = 1;' @{ f = '["Prod","App"]' }
    Test-That 'place: its own datacenter before a less busy one' (& $where (& $plan (& $m 1))) '1>2'
    & $labs @{ 1 = @{ host_networks_json = '["VM Network"]' }; 2 = @{ host_networks_json = '["vm network","DMZ"]' }; 3 = @{ vcenter = 'vc2'; host_networks_json = '["Far"]' } }
    $nets['vm-1'] = @('VM Network', 'DMZ'); $nets['vm-2'] = @('Far'); $nets['vm-3'] = @('Nowhere'); & $q 'UPDATE vm SET vc_folder = NULL;'
    $pl = & $plan (1..3 | ForEach-Object { & $m $_ })
    Test-That 'place: only a lab with the machine''s port groups' @((& $where $pl), $pl.Unplaced[0].Vm.VmId, ($pl.Unplaced[0].Reason -match 'Lab 1 lacks Nowhere')) @('1>2 2>3', 3, $true)
    $nets.Clear()

    # Where it is verified, when the operator chose: the machine, then its
    # tags, then its deepest folder, then its vCenter. Never widened.
    & $labs @{ 1 = @{}; 2 = @{ vcenter = 'vc2' }; 3 = @{ vcenter = 'vc2' }; 4 = @{ vcenter = 'vc3' } }
    $byWhat = { param($pl) $(if (@($pl.Assignments).Count) { [regex]::Match($pl.Assignments[0].PlacementReason, 'by choice \((.*?)\)').Groups[1].Value } else { 'none' }) }
    Set-SbaSetting -Key 'placement.testVCenter' -Value @{ vc = 'vc3' }
    $pl = & $plan (& $m 1); Test-That 'choice: its vCenter''s' @((& $where $pl), (& $byWhat $pl)) @('1>4', 'Settings > Virtual labs')
    & $q 'UPDATE vm SET vc_folder = @f WHERE id = 1;' @{ f = '["Prod","App","Web"]' }
    Set-SbaSetting -Key 'placement.testFolder' -Value @{ 'vc|prod' = 'vc2'; 'vc|prod/app' = 'own' }
    $pl = & $plan (& $m 1); Test-That 'choice: its deepest folder''s, here its own' (& $where $pl) '1>1'
    Set-SbaSetting -Key 'placement.testFolder' -Value @{ 'vc|prod' = 'lab|3' }
    $pl = & $plan (& $m 1); Test-That 'choice: its folder''s, one lab' @((& $where $pl), (& $byWhat $pl)) @('1>3', 'the setting of its folder Prod')
    & $q 'UPDATE vm SET vc_tags = @t WHERE id = 1;' @{ t = '[{"c":"Tier","t":"Gold"}]' }
    Set-SbaSetting -Key 'placement.testTag' -Value @{ 'tier:gold' = 'lab|2' }
    $pl = & $plan (& $m 1); Test-That 'choice: its tag''s, ahead of its folder''s, named as such' @((& $where $pl), (& $byWhat $pl)) @('1>2', 'the setting of its tag tier:gold')
    & $q "UPDATE vm SET test_vcenter = 'vc3' WHERE id = 1;"
    $pl = & $plan (& $m 1); Test-That 'choice: its own, ahead of all' @((& $where $pl), (& $byWhat $pl)) @('1>4', 'this machine''s own setting')
    & $q "UPDATE vm SET test_vcenter = 'lab|99' WHERE id = 1;"
    $pl = & $plan (& $m 1); Test-That 'choice: one that is gone is not replaced' @(@($pl.Assignments).Count, ($pl.Unplaced[0].Reason -match 'a lab that no longer exists')) @(0, $true)
    & $q "UPDATE vm SET test_vcenter = NULL, vc_folder = NULL, vc_tags = NULL;"
    foreach ($k in 'placement.testVCenter', 'placement.testFolder', 'placement.testTag') { Set-SbaSetting -Key $k -Value @{} }

    # Machines started with others: one group, and never without them.
    & $labs @{ 1 = @{ cap_memory_mib = 4096 }; 2 = @{ cap_memory_mib = 16384 } }
    & $q "UPDATE vm SET memory_mib = 4096, cpu_count = 2, latest_rp_id = 'rp' WHERE id = 11;"
    $dep = { param($a, $b) & $q "INSERT INTO vm_dependency (vm_id, depends_on_vm_id, position, created_utc) VALUES (@a, @b, 0, 'x');" @{ a = $a; b = $b } }
    & $dep 1 11
    $pl = & $plan (& $m 1 2048)
    Test-That 'group: placed by its memory together, its turn longer' @((& $where $pl), $pl.Assignments[0].GroupMemoryMib, @($pl.Assignments[0].Deps.VmId), [int]$pl.Assignments[0].EstimatedMinutes) @('1>2', 6144, 11, 30)
    & $q 'UPDATE vm SET restorable = 0 WHERE id = 11;'
    $pl = & $plan (& $m 1 2048)
    Test-That 'group: not booted alone when one cannot be' @(@($pl.Assignments).Count, $pl.Unplaced[0].Result, ($pl.Unplaced[0].Reason -match 'a machine it is started with cannot be booted')) @(0, 'NotVerified', $true)
    & $q 'UPDATE vm SET restorable = 1 WHERE id = 11;'; & $dep 11 1
    $pl = & $plan (& $m 1 2048)
    Test-That 'group: a loop is named' @(@($pl.Assignments).Count, ($pl.Unplaced[0].Reason -match 'form a loop')) @(0, $true)
    & $q 'DELETE FROM vm_dependency;'

    # ---- labs that cannot work, and what happens to their machines (25/11/2026) --
    $why = { param($id) (@(Get-SbaLabs | Where-Object Id -eq $id).IneligibleReasons -join ' / ') }
    $appl = { param($id, $name, $hostName, $power = 'POWERED_OFF') & $q "INSERT INTO vm (id, vcenter, moref, name, is_present, restorable, is_excluded, is_infrastructure, vc_host, power_state) VALUES (@i, 'vc', @m, @n, 1, 0, 0, 1, @h, @p);" @{ i = $id; m = "ap-$id"; n = $name; h = $hostName; p = $power } }
    & $labs @{ 1 = @{ host_maintenance = 1 }; 2 = @{ host_maintenance = 0 }; 3 = @{} }
    Test-That 'fit: a lab whose host is in maintenance mode is left out' @(((& $why 1) -match 'ESXi host esx1 is in maintenance mode'), (& $why 2), (& $why 3)) @($true, '', '')
    Test-That 'fit: and nothing is placed on it' @((& $plan (1..4 | ForEach-Object { & $m $_ })).Assignments | Where-Object LabId -eq 1).Count 0
    $dynLab = { param($n) @{ dynamic_networks = 1; proxy_appliance = "AP_$n" } }
    & $labs @{ 1 = (& $dynLab 1); 2 = (& $dynLab 2); 3 = (& $dynLab 3); 4 = @{ proxy_appliance = 'AP_4' }; 5 = (& $dynLab 5) }
    & $appl 901 'ap_1' 'ESX1'; & $appl 902 'AP_2' 'esx7'; & $appl 903 'AP_3' 'esx7' 'POWERED_ON'; & $appl 904 'AP_4' 'esx7'; & $appl 905 'AP_5' ''
    Test-That 'fit: an appliance moved off the lab''s host, named with both hosts' @(((& $why 2) -match 'proxy appliance AP_2 is on host esx7, not on the lab''s own host esx2'), (& $why 1)) @($true, '')
    Test-That 'fit: running elsewhere, a lab not rewritten, a host not known: not judged' @((& $why 3), (& $why 4), (& $why 5)) @('', '', '')
    & $appl 906 'AP_2' 'esx2'
    Test-That 'fit: two machines of the appliance''s name, one at home: not judged' (& $why 2) ''
    & $q 'UPDATE vm SET is_present = 0 WHERE id IN (901, 902, 903, 904, 905, 906);'
    & $q 'UPDATE vm SET is_present = 1 WHERE id = 902;'
    $al = @(Get-SbaAlerts | Where-Object { [string]$_.Key -like 'lab.unfit:*' })
    Test-That 'fit: it is an alert, not only a line on the lab' @($al.Count, ([string]$al[0].Title -match 'Lab 2')) @(1, $true)
    & $q 'UPDATE vm SET is_present = 0 WHERE id = 902;'
    & $vcm { function script:Invoke-SbaVcVim { param($VcHost, $Path) ConvertFrom-Json $script:SumJson } }
    $hs = { param($j) & $vcm { param($x) $script:SumJson = $x; Get-SbaVcHostStats -VcHost 'v' -HostMoRef 'h' } $j }
    $base = '"hardware":{"cpuModel":"x","numCpuCores":4,"numCpuThreads":8,"cpuMhz":1000,"memorySize":1073741824},"quickStats":{"overallCpuUsage":1,"overallMemoryUsage":1}'
    Test-That 'fit: the host says whether it is in maintenance mode; silent = unknown' @((& $hs "{$base,""runtime"":{""inMaintenanceMode"":true}}").Maintenance, (& $hs "{$base,""runtime"":{""inMaintenanceMode"":false}}").Maintenance, [string](& $hs "{$base}").Maintenance) @($true, $false, '')

    # The lab shown before the start is the lab used.
    & $labs @{ 1 = @{ host_mem_pct = 10; host_cpu_pct = 10 }; 2 = @{ host_mem_pct = 80; host_cpu_pct = 80 }; 3 = @{ is_enabled = 0 } }
    $pl = Get-SbaPlacementPlan -Vms @(& $m 1) -PreferLab @{ 1 = 2 }
    Test-That 'shown lab: used though another is less loaded' @((& $where $pl), ($pl.Assignments[0].PlacementReason -match 'the lab shown when it was started')) @('1>2', $true)
    $pl = Get-SbaPlacementPlan -Vms @(& $m 1) -PreferLab @{ 1 = 3 }
    Test-That 'shown lab: gone meanwhile, the usual choice, and it says so' @((& $where $pl), ($pl.Assignments[0].PlacementReason -match 'Lab 3, shown when it was started, cannot take it now')) @('1>1', $true)
    & $q "UPDATE vm SET test_vcenter = 'lab|1' WHERE id = 1;"
    Test-That 'shown lab: never past the machine''s own choice' (& $where (Get-SbaPlacementPlan -Vms @(& $m 1) -PreferLab @{ 1 = 2 })) '1>1'
    & $q 'UPDATE vm SET test_vcenter = NULL WHERE id = 1;'
    Test-That 'shown lab: read from the runner''s argument' @((ConvertFrom-SbaVmLabList '14:3, 45:7,x:1,9:,8:0').GetEnumerator() | Sort-Object Name | ForEach-Object { '{0}>{1}' -f $_.Name, $_.Value }) @('14>3', '45>7')

    # A lab that cannot be rewritten: its machine goes to another lab.
    & $labs @{ 1 = @{ dynamic_networks = 1 }; 2 = @{ dynamic_networks = 1 }; 3 = @{ dynamic_networks = 1 } }
    & $orch {
        $script:T = @{ Edits = 0; Sent = @(); ReadFails = $false; Power = 'POWERED_ON'; Nets = @(); Avoid = @(); Mh = $null }
        $script:Bad = @{}; $script:Handed = New-Object System.Collections.Generic.List[string]
        function script:Get-SbaVeeamLabBusyJob { }
        function script:Get-SbaVeeamMountServerProblem { }
        function script:Test-SbaHostMemoryHeadroom { param($LabId) if ($script:Bad["$LabId"] -eq 'maintenance') { $script:SbaLastLabFault = 'fatal'; return 'Host esx is in maintenance mode.' } }
        function script:Set-SbaVeeamLabNetworks { param($VbrLabId, $Networks, $CorrelationId) $b = $script:Bad[$VbrLabId]; if ($b -eq 'ignored') { return @() }; if ($b) { throw $b }; @($Networks) }
        function script:New-SbaVeeamAppGroupVms { param($Assignments) [void]$script:Handed.Add([string]$Assignments[-1].Name); throw 'the test ends here' }
    }
    $mkQueue = { param([int]$LabId)
        [pscustomobject]@{ LabId = $LabId; LabName = "Lab $LabId"; VbrLabId = "L$LabId"; Dynamic = $true; LabVCenter = 'vc'; HostMoRef = ''; LabNetworks = @($heldNet)
            Pending = (New-Object 'System.Collections.Generic.Queue[object]'); Refused = (New-Object System.Collections.Generic.List[object]); StepLog = $null; Current = $null; Done = $false; Tripped = $false; LabFaults = 0; ShotEnd = 0 } }
    $firstRun = 1 + [int](Invoke-SbaDbScalar -Sql 'SELECT COALESCE(MAX(id), 0) FROM run;')
    $lost = 'Unable to set virtual lab. No configuration provided'
    $scene = { param([hashtable]$Bad, [int[]]$Vms, [int]$LabId = 1)
        & $orch { param($b) $script:Bad = $b; $script:Handed.Clear(); $script:T.Nets = @([pscustomobject]@{ Network = 'VLAN-B'; NetworkId = ''; Backing = ''; NicKey = '1'; Ip = '10.9.0.20'; Prefix = 24; Vlan = $null }) } $Bad
        $script:run = 1 + [int](Invoke-SbaDbScalar -Sql 'SELECT COALESCE(MAX(id), 0) FROM run;')
        & $q "INSERT INTO run (id, cycle_id, run_date, round, status, heartbeat_utc) VALUES (@r, @c, '2027-03-02', 1, 'running', '2020-01-01T00:00:00.000Z');" @{ r = $script:run; c = [int](Get-SbaCurrentCycle).Id }
        $lq = New-Object System.Collections.Generic.List[object]
        $qq = & $mkQueue $LabId
        foreach ($v in $Vms) {
            & $q "INSERT INTO run_vm (run_id, vm_id, lab_id, state) VALUES (@r, @v, @l, 'Planned');" @{ r = $script:run; v = $v; l = $LabId }
            $as = (Get-SbaPlacementPlan -Vms @(& $m $v) -OnlyLabIds @($LabId)).Assignments[0]
            $qq.Pending.Enqueue($as)
        }
        [void]$lq.Add($qq)
        [pscustomobject]@{ Run = $script:run; Queue = $qq; Queues = $lq } }
    $next = { param($sc, $qu) & $orch { param($q0, $r0) Start-SbaLabQueueNext -Queue $q0 -RunId $r0 -CorrelationId 't' } $qu $sc.Run }
    $move = { param($sc, $qu) & $orch { param($q0, $l0, $n0, $r0) Move-SbaRefusedMachines -Queue $q0 -LabQueues $l0 -NewQueue $n0 -RunId $r0 -CorrelationId 't' } $qu $sc.Queues $mkQueue $sc.Run }
    $rows = { param($sc) @(Invoke-SbaDbQuery -Sql 'SELECT vm_id, lab_id, state, result, error_message, placement_reason, network_note FROM run_vm WHERE run_id = @r ORDER BY vm_id;' -Params @{ r = $sc.Run }) }

    $sc = & $scene @{ L1 = $lost } @(1, 2)
    $r = & $next $sc $sc.Queue
    Test-That 'move: a lab Veeam no longer finds is given up at once' @($r, $sc.Queue.Tripped, $sc.Queue.Refused.Count, $sc.Queue.Pending.Count) @($false, $true, 1, 1)
    $said = & $move $sc $sc.Queue
    $rw = @(& $rows $sc)[0]
    Test-That 'move: its machine is planned on another lab, the reason kept' @(($rw['lab_id'] -in 2, 3), $rw['state'], [string]$rw['result'], ([string]$rw['placement_reason'] -match '^Moved: .*No configuration provided'), [string]$rw['network_note'], ($said -match 'm1 moved to')) @($true, 'Planned', '', $true, '', $true)
    $to = $sc.Queues[1]
    Test-That 'move: it waits in that lab''s queue' @($sc.Queues.Count, $to.Pending.Count, $to.Pending.Peek().Name, $to.LabId) @(2, 1, 'm1', $rw['lab_id'])
    $note = & $orch { param($q0, $l0, $n0, $r0) Move-SbaQueueAfterLabFault -Queue $q0 -LabQueues $l0 -NewQueue $n0 -RunId $r0 -Fault 'No configuration provided' -AtOnce -CorrelationId 't' } $sc.Queue $sc.Queues $mkQueue $sc.Run
    Test-That 'move: and the rest of its queue with it, not "twice in a row"' @(($note -match 'cannot be used now'), ($note -match 'twice'), $sc.Queue.Pending.Count, (@(& $rows $sc)[1]['lab_id'] -in 2, 3)) @($true, $false, 0, $true)
    [void](& $next $sc $to)
    $steps = (@(Invoke-SbaDbQuery -Sql 'SELECT l.title FROM run_vm_log l JOIN run_vm rv ON rv.id = l.run_vm_id WHERE rv.run_id = @r AND rv.vm_id = 1 ORDER BY l.seq;' -Params @{ r = $sc.Run }) | ForEach-Object { $_['title'] }) -join '; '
    Test-That 'move: the steps tell the whole way: failed there, moved, started here' ($steps -match 'Could not rewrite the lab''s networks; Moved to lab Lab \d; .*Checked the lab') $true
    Test-That 'beat: every step is a sign of life' ([string](Invoke-SbaDbScalar -Sql 'SELECT heartbeat_utc FROM run WHERE id = @r;' -Params @{ r = $sc.Run }) -gt '2021') $true

    $sc = & $scene @{ L1 = 'The server was not reachable' } @(1, 2)
    $r = & $next $sc $sc.Queue
    Test-That 'move: another failure counts, and two in a row end it' @($r, $sc.Queue.Tripped, $sc.Queue.Refused.Count) @($false, $true, 2)
    $sc = & $scene @{ L1 = 'The server was not reachable' } @(1)
    $r = & $next $sc $sc.Queue
    Test-That 'move: one alone does not' @($sc.Queue.Tripped, $sc.Queue.Refused.Count) @($false, 1)
    [void](& $move $sc $sc.Queue)
    Test-That 'move: never back to the lab that refused it, though it is still in use' (@(& $rows $sc)[0]['lab_id'] -in 2, 3) $true
    $sc = & $scene @{ L1 = 'ignored' } @(1)
    [void](& $next $sc $sc.Queue)
    Test-That 'move: a change the lab did not take is the lab''s failure too' $sc.Queue.Refused.Count 1
    $sc = & $scene @{ '1' = 'maintenance' } @(1, 2)
    [void](& $next $sc $sc.Queue)
    Test-That 'move: a host in maintenance mode, seen before the start' @($sc.Queue.Tripped, $sc.Queue.Refused.Count, $sc.Queue.Pending.Count) @($true, 1, 1)
    $sc = & $scene @{ L1 = "Network name cannot contains the following symbols: ~" } @(1)
    [void](& $next $sc $sc.Queue)
    Test-That 'move: a name Veeam refuses is the machine''s, it stays' @($sc.Queue.Refused.Count, $sc.Queue.LabFaults, @(& $rows $sc)[0]['result']) @(0, 0, 'NotVerified')
    $sc = & $scene @{ L1 = $lost; L2 = $lost; L3 = $lost } @(1)
    $qu = $sc.Queue; foreach ($i in 1..4) { [void](& $next $sc $qu); if (-not $qu.Refused.Count) { break }; [void](& $move $sc $qu); $qu = @($sc.Queues | Where-Object { $_.Pending.Count })[0]; if (-not $qu) { break } }
    $rw = @(& $rows $sc)[0]
    Test-That 'move: refused everywhere, Not verified with the reason, never endless' @($rw['state'], $rw['result'], ([string]$rw['error_message'] -match 'No configuration provided'), ([string]$rw['error_message'] -match 'no other lab could take it'), $sc.Queues.Count) @('Skipped', 'NotVerified', $true, $true, 3)

    # A run that is alive is never taken for dead, and what a dead one had
    # already recorded stays.
    & $q "UPDATE run SET status = 'completed' WHERE status = 'running';"
    $sc = & $scene @{} @(1, 2)
    & $q "UPDATE run_vm SET state = 'Skipped', result = 'NotVerified', error_message = 'the lab' WHERE run_id = @r AND vm_id = 1;" @{ r = $sc.Run }
    & $orch { param($r0) Update-SbaRunHeartbeat -RunId $r0 } $sc.Run
    [void](Repair-SbaStaleRuns)
    Test-That 'beat: a run with a fresh sign of life is left alone' ([string](Invoke-SbaDbScalar -Sql 'SELECT status FROM run WHERE id = @r;' -Params @{ r = $sc.Run })) 'running'
    & $q "UPDATE run SET heartbeat_utc = '2020-01-01T00:00:00.000Z' WHERE id = @r;" @{ r = $sc.Run }
    [void](Repair-SbaStaleRuns)
    $rw = @(& $rows $sc)
    Test-That 'beat: a dead one is closed; Not verified stays Not verified' @($rw[0]['result'], $rw[0]['error_message'], $rw[1]['result']) @('NotVerified', 'the lab', 'Skipped')
    & $orch { param($r0) Update-SbaRunHeartbeat -RunId $r0 } $sc.Run
    Test-That 'beat: a closed run is not written to' ([string](Invoke-SbaDbScalar -Sql 'SELECT heartbeat_utc FROM run WHERE id = @r;' -Params @{ r = $sc.Run })) '2020-01-01T00:00:00.000Z'
    $sc = & $scene @{} @(1)
    & $orch { param($r0) Set-SbaRunBeat -RunId $r0 } $sc.Run
    & (@((Get-Module Sba).NestedModules | Where-Object Name -eq 'Sba.Veeam')[0]) { function script:Assert-SbaVeeamReady { }; [void](Invoke-SbaVeeamCall -Cmdlet 'x' -Action { 1 }) }
    Test-That 'beat: so is every Veeam call of the run' ([string](Invoke-SbaDbScalar -Sql 'SELECT heartbeat_utc FROM run WHERE id = @r;' -Params @{ r = $sc.Run }) -gt '2021') $true
    & $orch { Set-SbaRunBeat -RunId 0 }
    & $q "UPDATE run SET status = 'completed' WHERE status = 'running';"
    & $q "INSERT INTO run_vm (run_id, vm_id, state, result, error_message) VALUES (@r, 3, 'Stopped', 'Success', 'Run did not finish - the process ended before this VM was verified');" @{ r = $sc.Run }
    Initialize-SbaDb | Out-Null
    Test-That 'beat: a pass no longer carries the words of a run taken for dead' ([string](Invoke-SbaDbScalar -Sql 'SELECT error_message FROM run_vm WHERE run_id = @r AND vm_id = 3;' -Params @{ r = $sc.Run })) ''
    & $q 'DELETE FROM run_vm_log WHERE run_vm_id IN (SELECT id FROM run_vm WHERE run_id >= @r);' @{ r = $firstRun }; & $q 'DELETE FROM run_vm WHERE run_id >= @r;' @{ r = $firstRun }; & $q 'DELETE FROM run WHERE id >= @r;' @{ r = $firstRun }; & $q 'DELETE FROM vm WHERE id BETWEEN 901 AND 906;'
    Test-That 'don''t verify: many at once, with the reason, and back' @((Set-SbaVmExclusionBulk -VmId @(1, 2) -Excluded $true -Reason 'retired'), [string](Invoke-SbaDbScalar -Sql 'SELECT exclude_reason FROM vm WHERE id = 2;'), (Set-SbaVmExclusionBulk -VmId @(1, 2) -Excluded $false), [string](Invoke-SbaDbScalar -Sql 'SELECT exclude_reason FROM vm WHERE id = 2;')) @(2, 'retired', 2, '')

    # ---- how far a verification went (25/11/2026) --------------------------
    $row = { param($hb, $pi, $ap, $res = 'Success') @{ result = $res; heartbeat = $hb; ping = $pi; test_script = $ap; validation = 'Disabled'; virus_scan = ''; yara_scan = '' } }
    Test-That 'depth: the furthest test that passed' @((Get-SbaTestDepth (& $row 'Success' 'Success' 'Success')), (Get-SbaTestDepth (& $row 'Success' 'Success' 'Disabled')), (Get-SbaTestDepth (& $row 'Success' 'Disabled' 'Disabled')), (Get-SbaTestDepth (& $row 'Disabled' 'Disabled' 'Disabled'))) @('app', 'net', 'hb', 'boot')
    Test-That 'depth: a warning is not a pass' @((Get-SbaTestDepth (& $row 'Success' 'Warning' 'Disabled' 'Warning')), (Get-SbaTestDepth (& $row 'Warning' 'Disabled' 'Disabled' 'Warning'))) @('hb', 'boot')
    Test-That 'depth: only of a verification that passed' @((Get-SbaTestDepth (& $row 'Success' 'Failed' 'Disabled' 'Failed')), (Get-SbaTestDepth (& $row 'Success' 'Disabled' 'Disabled' 'Skipped'))) @('', '')

    & $estate @(1..10)
    $did = { param($vm, $hb, $pi, $ap, $note = '', $res = 'Success', $ago = 1)
        & $ran $vm $ago $res; & $q 'UPDATE run_vm SET heartbeat = @h, ping = @p, test_script = @a, network_note = @n WHERE run_id = @r;' @{ h = $hb; p = $pi; a = $ap; n = $note; r = $script:rid } }
    & $did 1 'Success' 'Success' 'Success'; & $did 2 'Success' 'Success' 'Disabled'; & $did 3 'Success' 'Success' 'Disabled'
    foreach ($i in 4..6) { & $did $i 'Success' 'Disabled' 'Disabled' }; & $did 6 'Success' 'Disabled' 'Disabled' 'No network: the production machine is powered off, so it was booted with its cards not connected and only the heartbeat was tested.'
    & $did 7 'Disabled' 'Disabled' 'Disabled'; & $did 8 'Success' 'Warning' 'Disabled' '' 'Warning'
    & $did 9 'Success' 'Success' 'Disabled' '' 'Success' 3; & $did 9 'Failed' 'NotRunning' 'NotRunning' '' 'Failed' 0
    & $q "UPDATE vm SET role = 'SQLServer' WHERE id IN (1, 3);"
    & $q "UPDATE vm SET test_overrides = @o WHERE id = 4;" @{ o = '{"test.ping":false}' }
    & $q "UPDATE vm SET test_overrides = @o WHERE id = 7;" @{ o = '{"test.heartbeat":false,"test.ping":false}' }
    $dp = Get-SbaVmDepths
    Test-That 'depth: each machine, and what it stopped at' @(1..10 | ForEach-Object { if ($dp.ContainsKey($_)) { '{0}:{1}/{2}' -f $_, $dp[$_].Depth, $dp[$_].Why } else { "$_-" } }) @('1:app/', '2:net/norole', '3:net/appnot', '4:hb/pingoff', '5:hb/next', '6:hb/poweredoff', '7:boot/alloff', '8:hb/pingnot', '9:net/norole', '10-')
    Set-SbaSetting -Key 'test.ping' -Value $false
    Test-That 'depth: the profile''s ping off stops them too' @((Get-SbaVmDepths)[5].Why) @('pingoff')
    Set-SbaSetting -Key 'test.ping' -Value $true
    & $q 'UPDATE vm SET vc_folder = @f WHERE id IN (4, 5);' @{ f = '["DC","App"]' }
    Set-SbaSetting -Key 'tests.groupRules' -Value @{ 'folder:vc|dc/app' = @{ 'test.ping' = $false } }
    & $q 'UPDATE vm SET test_overrides = @o WHERE id = 4;' @{ o = '{"test.ping":true}' }
    $dp = Get-SbaVmDepths
    Test-That 'depth: a folder''s rule before the profile, its own before that' @($dp[5].Why, $dp[4].Why) @('pingoff', 'next')
    Set-SbaSetting -Key 'tests.groupRules' -Value @{}; & $q 'UPDATE vm SET vc_folder = NULL;'
    $vl = @{}; foreach ($x in @(Get-SbaVms -Scope eligible)) { $vl[[int]$x['id']] = $x }
    Test-That 'depth: in the list, with each test''s result' @($vl[2]['depth'], $vl[2]['depth_why'], $vl[2]['depth_tests'], [string]$vl[10]['depth']) @('net', 'norole', 'Success,Success,Disabled', '')
    $es = Get-SbaDashboardEstate
    Test-That 'depth: on the dashboard' @(@($es.Depths).Count, (@($es.Depths | Where-Object { $_[1] -eq 'hb' }).Count)) @(9, 4)
    $mo = $today.ToString('yyyy-MM'); & $q 'UPDATE run SET run_date = @d;' @{ d = (& $fd $today) }
    $rd = Get-SbaComplianceData -Month $mo; $rm = @(Get-SbaReportMachines -Data $rd)
    $rs = Get-SbaReportDepth -Machines $rm
    Test-That 'depth: the report''s machines' @(@($rs | ForEach-Object { '{0} {1}' -f $_.Key, $_.Count })) @('boot 1', 'hb 4', 'net 3', 'app 1')
    Test-That 'depth: the report, its e-mail and slides say it' @(((Get-SbaComplianceHtml -Month $mo) -match 'How far the verifications went'), ((Get-SbaComplianceMailHtml -Month $mo) -match 'as far as the application'), ((& $deck $mo).Text -match 'How far the verifications went')) @($true, $true, $true)
    Set-SbaSetting -Key 'rotation.cycleMode' -Value $keepMode; Set-SbaSetting -Key 'rotation.rollingDays' -Value $keepDays

    # ---- a broken Veeam connection (customer bundle 04/12/2026) ------------
    Test-That 'veeam: internal error is a broken connection' (Test-SbaVeeamSessionBroken -Message 'The request failed due to an internal error.') $true
    Test-That 'veeam: terminated is a broken connection' (Test-SbaVeeamSessionBroken -Message 'Remote connection was terminated. Either re-establish remote connection or use local one') $true
    Test-That 'veeam: a refusal is not' (Test-SbaVeeamSessionBroken -Message 'Host with id ''7349'' was not found') $false
    Test-That 'veeam: reads and writes by name' @('Get-VBRSureBackupSession', 'CBackupSession::Get().Logger.GetLog()', 'SDefaultMountServerHelper::FindDefault*MountHost()', 'Add-VBRSureBackupJob', 'Stop-VBRSureBackupJob', 'Set-VBRViVirtualLab' | ForEach-Object { Test-SbaVeeamReadCall -Cmdlet $_ }) @($true, $true, $true, $false, $false, $false)
    $vee = @((Get-Module Sba).NestedModules | Where-Object Name -eq 'Sba.Veeam')[0]
    & $vee {
        $script:V = @{ Calls = 0; Disc = 0; Conn = 0; ConnFails = $false }
        function script:Assert-SbaVeeamReady { }
        function script:Write-SbaVeeamTrace { }
        function script:Disconnect-VBRServer { $script:V.Disc++ }
        function script:Connect-VBRServer { $script:V.Conn++; if ($script:V.ConnFails) { throw 'Failed to connect' } }
        function script:Get-VBRVirtualLab { if ($script:V.ConnFails) { throw 'The request failed due to an internal error.' } }
        function script:Get-SbaSecret { $null }
        $script:SbaVeeamReconnectAt = [datetime]::MinValue; $script:SbaVeeamReconnect = $null
    }
    $broken = { $script:VC = [int]$script:VC + 1; if ($script:VC -eq 1) { throw 'The request failed due to an internal error.' }; 'answer' }
    $script:VC = 0
    $r1 = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupSession' -AllowFailure -Action $broken
    Test-That 'veeam: a read is asked again after reconnecting' @($r1, $script:VC, (& $vee { $script:V.Disc }), (& $vee { $script:V.Conn }), [bool](Get-SbaVeeamReconnectState).Ok) @('answer', 2, 1, 1, $true)
    & $vee { $script:SbaVeeamReconnectAt = [datetime]::MinValue }
    $script:VC = 0
    $r2 = Invoke-SbaVeeamCall -Cmdlet 'Add-VBRSureBackupJob' -AllowFailure -Action $broken
    Test-That 'veeam: a write reconnects but is not repeated' @([string]$r2, $script:VC, (& $vee { $script:V.Conn })) @('', 1, 2)
    $script:VC = 0
    $r3 = Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -AllowFailure -Action $broken
    Test-That 'veeam: at most one reconnect a minute' @([string]$r3, $script:VC, (& $vee { $script:V.Conn })) @('', 1, 2)
    & $vee { $script:SbaVeeamReconnectAt = [datetime]::MinValue; $script:V.ConnFails = $true }
    $script:VC = 0
    $thrown = $null; try { [void](Invoke-SbaVeeamCall -Cmdlet 'Get-VBRSureBackupJob' -Action $broken) } catch { $thrown = $_.Exception.Message }
    Test-That 'veeam: reconnect refused: the error goes to the caller' @($thrown, $script:VC, [bool](Get-SbaVeeamReconnectState).Ok) @('The request failed due to an internal error.', 1, $false)
    $script:VC = 5
    Test-That 'veeam: other errors are not a reconnect' @((Invoke-SbaVeeamCall -Cmdlet 'Get-VBRJob' -AllowFailure -Action { throw 'Job not found' }), (& $vee { $script:V.Conn })) @($null, 3)

    # ---- YARA lines of a SureBackup job log (VBR 13.2, runs 235/236, 22/12/2026)
    $yaraLog = @(
        '[22.12.2026 16:01:00.000]    <20> [0005]    Info (3)    [SureBackup] [app-01] [YARAScan] Begin ''[C:] Scanning...'''
        '[22.12.2026 16:02:00.000]    <20> [0005]    Info (3)    [SureBackup] [app-01] [YARAScan] End ''[C:] Content scan has been completed'''
        '[22.12.2026 16:02:01.000]    <13> [0005] Warning (2)    [SureBackup] [app-01] [YARAScan] Found a YARA rule match with the SuppressMalwareDetectionNotification tag'
        '[22.12.2026 16:20:00.000]    <21> [0005]    Info (3)    Searching for available antiviruses on host repo-01'
        '[22.12.2026 16:20:15.524]    <21> [0005]    Info (3)    [SureBackup] [app-01] [YARAScan] Begin ''[C:] Scanning...'''
        '[22.12.2026 17:52:24.262]    <19> [0005]   Error (1)    [SureBackup] [app-01] [YARAScan] [SureBackup] [app-01] [YARAScan] [C:] YARA scan has encountered a match'
        '[22.12.2026 17:52:24.279]    <19> [0005]   Error (1)    [SureBackup] [app-01] [YARAScan] End ''[C:] YARA scan has encountered a match'''
        '[22.12.2026 17:52:24.287]    <19> [0005]   Error (1)    [SureBackup] [app-01] [YARAScan] Found a YARA rule match'
    ) -join "`r`n"
    & $vee { param($t) $script:YaraLog = $t; function script:Read-SbaVeeamJobLogTail { param([string]$JobName) $script:YaraLog } } $yaraLog
    $yd = @(Get-SbaVeeamScanDetail -JobName 'x' -Since ([datetime]'2026-12-22 16:19:00'))
    Test-That 'yara: -Since skips the earlier session; volume, match and mount server read' @($yd | ForEach-Object { '{0}|{1}' -f $_.Outcome, ($_.Title -replace ' \|.*$', '') }) @(
        'Succeeded|app-01 - Scan detail: Mounted the disks on repo-01 for the YARA scan'
        'Warning|app-01 - Scan detail: YARA, C: the rule matched here'
        'Failed|app-01 - Scan detail: The YARA rule matched')
    $yd = @(Get-SbaVeeamScanDetail -JobName 'x' -Since ([datetime]'2026-12-22 16:00:30'))
    Test-That 'yara: two sessions in reach: the later match is kept' @($yd | Where-Object { $_.Title -match 'The YARA rule matched' } | ForEach-Object { $_.Outcome }) @('Failed')
    & $vee { $script:YaraLog = ($script:YaraLog -split "`r`n" | Select-Object -First 3) -join "`r`n" }
    $yd = @(Get-SbaVeeamScanDetail -JobName 'x' -Since ([datetime]'2026-12-22 16:00:30'))
    Test-That 'yara: suppressed match' @($yd | ForEach-Object { '{0}|{1}' -f $_.Outcome, ($_.Title -replace ' \|.*$', '') }) @(
        'Succeeded|app-01 - Scan detail: YARA, C: finished'
        'Warning|app-01 - Scan detail: The YARA rule matched; the rule asks Veeam not to raise an alert')

    # ---- Threat Hunter lines (VBR 13.2, run 237, 22/12/2026) ----------------
    $thLog = @(
        '[22.12.2026 20:32:18.502]    <21> [0005]    Info (3)    Searching for available antiviruses on host repo-01'
        '[22.12.2026 20:32:18.508]    <21> [0005]    Info (3)    [CAntivirusServiceOptions] Options: Port: [6175], ThreadCount: [auto], CpuUsePercentage: [80], EngineFolder: [C:\ProgramData\Veeam\Threat Hunter\Engines], ServerCheckSeverity: [0]'
        '[22.12.2026 20:32:26.844]    <21> [0005]    Info (3)    [SureBackup] [app-01] [ScanForVirus] Begin ''[Volume(1f420db8-b882-48b6-9336-ed07a1be13cf)] Scanning...'''
        '[22.12.2026 20:32:26.948]    <21> [0005]    Info (3)    [SureBackup] [app-01] [ScanForVirus] Begin ''[C:] Scanning...'''
        '[22.12.2026 20:38:37.544]    <13> [0005]    Info (3)    [SureBackup] [app-01] [ScanForVirus] End ''[Volume(1f420db8-b882-48b6-9336-ed07a1be13cf)] Content scan has been completed'''
        '[22.12.2026 20:38:37.553]    <13> [0005]    Info (3)    [SureBackup] [app-01] [ScanForVirus] [Volume{1f420db8-b882-48b6-9336-ed07a1be13cf}] No threats detected'
        '[22.12.2026 20:38:47.575]    <13> [0005]   Error (1)    [SureBackup] [app-01] [ScanForVirus] [SureBackup] [app-01] [ScanForVirus] [C:] Threat has been detected'
        '[22.12.2026 20:38:47.576]    <13> [0005]    Info (3)    [SureBackup] [app-01] [ScanForVirus] Threat was detected.'
    ) -join "`r`n"
    & $vee { param($t) $script:YaraLog = $t } $thLog
    $td = @(Get-SbaVeeamScanDetail -JobName 'x' -Since ([datetime]'2026-12-22 20:32:00'))
    Test-That 'threat hunter: engine named, volumes read, the threat a step of its own' @($td | ForEach-Object { '{0}|{1}' -f $_.Outcome, ($_.Title -replace ' \|.*$', '') }) @(
        'Succeeded|app-01 - Scan detail: Mounted the disks on repo-01 for the malware scan'
        'Succeeded|app-01 - Scan detail: A volume without a letter: no threats detected'
        'Warning|app-01 - Scan detail: C: a threat was found here'
        'Failed|app-01 - Scan detail: The malware scan found a threat')
    Test-That 'threat hunter: says which engine' @(($td[0].Title -like '*with Veeam Threat Hunter,*'), ($td[3].Title -like '*Veeam Threat Hunter reported*Veeam_Threat_Hunter-Volume*')) @($true, $true)
    Test-That 'threat hunter: the reason is not read as a missing antivirus' ($null -eq (Get-SbaFailureHint -Message 'Veeam Threat Hunter found a threat in this restore point, and Veeam recorded a malware detection (Infected) for the machine. The step log says where the infected files and the threat names are listed.')) $true

    # ---- the quick re-read leaves a point of another backup alone (22/12/2026)
    & $q "UPDATE vm SET backup_object_id = 'bo-1', backup_id = 'bk-prod', latest_rp_id = 'rp-old', latest_rp_utc = '2026-12-21T15:01:41.000Z' WHERE id = 1;"
    $inv = @((Get-Module Sba).NestedModules | Where-Object Name -eq 'Sba.Inventory')[0]
    & $inv {
        function script:Get-SbaVbrRestCapability { [pscustomobject]@{ DataAccess = $true } }
        function script:Invoke-SbaVbrApiMany { param($Requests, $CorrelationId) @([pscustomobject]@{ data = @([pscustomobject]@{ id = $script:RpNext.Id; backupId = $script:RpNext.Backup; creationTime = '2026-12-22T12:01:29.813Z' }) }) }
        $script:RpNext = @{ Id = 'rp-job9'; Backup = 'bk-job9' }
    }
    $n1 = Update-SbaVmLatestRestorePoints -VmId 1
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT latest_rp_id, latest_rp_utc FROM vm WHERE id = 1;')[0]
    Test-That 'rp re-read: a newer point in another backup changes nothing' @($n1, $row['latest_rp_id'], $row['latest_rp_utc']) @(0, 'rp-old', '2026-12-21T15:01:41.000Z')
    & $inv { $script:RpNext = @{ Id = 'rp-new'; Backup = 'bk-prod' } }
    $n2 = Update-SbaVmLatestRestorePoints -VmId 1
    $row = @(Invoke-SbaDbQuery -Sql 'SELECT latest_rp_id, latest_rp_utc FROM vm WHERE id = 1;')[0]
    Test-That 'rp re-read: a newer point in the same backup is taken' @($n2, $row['latest_rp_id'], $row['latest_rp_utc']) @(1, 'rp-new', '2026-12-22T12:01:29.813Z')

    # ---- a session that cannot be read: the lab is given up ----------------
    $script:run = [int](Invoke-SbaDbScalar -Sql 'SELECT COALESCE(MAX(id), 0) + 1 FROM run;')
    $cyc = [int](Invoke-SbaDbScalar -Sql 'SELECT MAX(id) FROM cycle;')
    & $q "INSERT INTO run (id, cycle_id, run_date, round, status) VALUES (@r, @c, '2027-04-04', 1, 'running');" @{ r = $script:run; c = $cyc }
    & $q "INSERT INTO run_vm (run_id, vm_id, state) VALUES (@r, 1, 'Running'), (@r, 2, 'Queued');" @{ r = $script:run }
    & $orch { $script:Stops = 0; function script:Stop-SbaVeeamRotationJob { $script:Stops++ } }
    $pend = New-Object 'System.Collections.Generic.Queue[object]'; $pend.Enqueue([pscustomobject]@{ VmId = 2; Name = 'm2' })
    $lq = [pscustomobject]@{ LabName = 'L'; SessionId = 's1'; Job = 'job'; JobName = 'job'; Current = [pscustomobject]@{ VmId = 1; Name = 'm1' }; CurrentVeeamName = 'm1'
                             Pending = $pend; Done = $false; LookupFails = 0; LookupFailSince = $null }
    & $orch { param($a0, $b0) Step-SbaSessionLookupFailure -Queue $a0 -RunId $b0 -GiveUpMinutes 30 } $lq $script:run
    Test-That 'lookup: the first failure only counts' @($lq.LookupFails, $lq.Done, ($null -ne $lq.LookupFailSince)) @(1, $false, $true)
    $lq.LookupFailSince = (Get-Date).AddMinutes(-31)
    & $orch { param($a0, $b0) Step-SbaSessionLookupFailure -Queue $a0 -RunId $b0 -GiveUpMinutes 30 } $lq $script:run
    $rows = @(Invoke-SbaDbQuery -Sql 'SELECT vm_id, result, error_message FROM run_vm WHERE run_id = @r ORDER BY vm_id;' -Params @{ r = $script:run })
    Test-That 'lookup: after 30 minutes the lab is given up' @($lq.Done, ($null -eq $lq.Current), $lq.Pending.Count, (& $orch { $script:Stops })) @($true, $true, 0, 1)
    Test-That 'lookup: the machine is not verified, the next not attempted' @($rows[0]['result'], ([string]$rows[0]['error_message'] -like 'Not verified: Veeam stopped answering*31 minutes*'), $rows[1]['result'], ([string]$rows[1]['error_message'] -like 'Not attempted: Veeam stopped answering about L*')) @('Skipped', $true, 'Skipped', $true)

    # ---- a machine that boots slower than its limit -------------------------
    $sb = { param($g, $lim) & $orch { param($a0, $b0) Get-SbaSlowBootNote -Guest $a0 -BootLimitSec $b0 } $g $lim }
    $up = [pscustomobject]@{ AgoSec = 563; Tools = 'running'; Ips = @('10.0.0.105'); Power = 'poweredOn'; Crashed = $false }
    $dn = [pscustomobject]@{ AgoSec = 543; Tools = 'not running'; Ips = @(); Power = 'poweredOn'; Crashed = $false }
    $n1 = & $sb $up 600
    Test-That 'slow boot: Tools up near the limit' @(($n1 -like 'The machine was still starting, not broken:*with address 10.0.0.105*'), ($n1 -like '*but the boot limit is 10 min. *Raise Boot time*to 1200 s (20 min) and*')) @($true, $true)
    $n2 = & $sb $dn 600
    Test-That 'slow boot: Tools not up yet' @(($n2 -like '*VMware Tools had not started yet*'), ($n2 -like '*to 1200 s (20 min) once*')) @($true, $true)
    Test-That 'slow boot: twice a longer limit' ((& $sb $up 1800) -like '*to 3600 s (60 min)*') $true
    Test-That 'slow boot: nothing read, crashed, powered off, or at the maximum' @((& $sb $null 600), (& $sb ([pscustomobject]@{ AgoSec = 540; Tools = 'running'; Ips = @(); Power = 'poweredOn'; Crashed = $true }) 600), (& $sb ([pscustomobject]@{ AgoSec = 540; Tools = ''; Ips = @(); Power = 'poweredOff'; Crashed = $false }) 600), (& $sb $up 7200)) @($null, $null, $null, $null)
}
catch {
    $script:fails++
    Write-Host ('FAIL  the tests stopped: {0}' -f $_) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
}
finally {
    Remove-Module Sba -ErrorAction SilentlyContinue
    [Microsoft.Data.Sqlite.SqliteConnection]::ClearAllPools()
    if (-not $Keep) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Host ''
Write-Host ('{0} checks, {1} failed' -f $script:n, $script:fails) -ForegroundColor $(if ($script:fails) { 'Red' } else { 'Green' })
exit $script:fails
