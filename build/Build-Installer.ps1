<#
.SYNOPSIS
    Compiles the SureBackupAutomation Inno Setup installer.

.DESCRIPTION
    Reads the version from src\Sba.psd1 so there is exactly one place to bump
    it, verifies every file the .iss references actually exists, then invokes
    ISCC.

    The pre-flight file check exists because the .iss lists every source file
    explicitly rather than globbing. That is the right choice -- a glob in the
    sibling stallwatch project once shipped a partial module set to customers
    -- but it means adding a module without updating the .iss would silently
    produce a broken installer. This check turns that into a build failure.

.PARAMETER IsccPath
    Override the Inno Setup compiler location.
#>
[CmdletBinding()]
param(
    [string]$IsccPath
)
$ErrorActionPreference = 'Stop'

$buildDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$root     = Split-Path -Parent $buildDir
$iss      = Join-Path $buildDir 'installer.iss'

# --- version -----------------------------------------------------------------
$psd1 = Join-Path $root 'src\Sba.psd1'
$data = Import-PowerShellDataFile -Path $psd1
$version = [string]$data.ModuleVersion
Write-Host ('Version {0} (from src\Sba.psd1)' -f $version)

# --- pre-flight: every Source: line must resolve -----------------------------
$missing = New-Object System.Collections.Generic.List[string]
foreach ($line in (Get-Content -LiteralPath $iss)) {
    if ($line -notmatch '^\s*Source:\s*"([^"]+)"') { continue }
    $rel = $Matches[1]
    $full = [System.IO.Path]::GetFullPath((Join-Path $buildDir $rel))
    if (-not (Test-Path $full)) { [void]$missing.Add($rel) }
}
if ($missing.Count) {
    Write-Host ''
    Write-Host 'The installer script references files that do not exist:' -ForegroundColor Red
    foreach ($m in $missing) { Write-Host ('  {0}' -f $m) -ForegroundColor Red }
    throw 'Fix build\installer.iss before building.'
}
Write-Host 'Pre-flight: every referenced file exists.'

# --- every module must be listed --------------------------------------------
$issText = Get-Content -LiteralPath $iss -Raw
$unlisted = New-Object System.Collections.Generic.List[string]
foreach ($f in (Get-ChildItem (Join-Path $root 'src') -Filter '*.psm1')) {
    if ($issText -notmatch [regex]::Escape($f.Name)) { [void]$unlisted.Add($f.Name) }
}
if ($unlisted.Count) {
    Write-Host ''
    Write-Host 'These modules exist in src\ but are NOT in the installer:' -ForegroundColor Red
    foreach ($m in $unlisted) { Write-Host ('  {0}' -f $m) -ForegroundColor Red }
    throw 'Add them to build\installer.iss [Files].'
}
Write-Host 'Pre-flight: every module in src\ is listed.'

# --- cache stamps (24/11/2026) -----------------------------------------------
# index.html loads its scripts and styles as name?v=N so a browser never keeps
# last version's file. N was bumped by hand and could be forgotten; the build
# now stamps each with the first 10 hex digits of the file's own SHA-256, so a
# changed file always gets a new address and an unchanged one keeps its own.
$html = Join-Path $root 'webui\index.html'
$text = [IO.File]::ReadAllText($html)
$before = $text
foreach ($f in 'app.js', 'styles.css', 'tokens.css', 'favicon.svg') {
    $p = Join-Path $root ('webui\' + $f)
    $h = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.Substring(0, 10).ToLowerInvariant()
    $text = [regex]::Replace($text, '(?<=["/]' + [regex]::Escape($f) + '\?v=)[^"]+', $h)
    Write-Host ('Stamp: {0}?v={1}' -f $f, $h)
}
if ($text -ne $before) { [IO.File]::WriteAllText($html, $text, (New-Object System.Text.UTF8Encoding($false))) }

# --- compile -----------------------------------------------------------------
if (-not $IsccPath) {
    $IsccPath = @(
        'C:\Program Files (x86)\Inno Setup 6\ISCC.exe',
        'C:\Program Files\Inno Setup 6\ISCC.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $IsccPath -or -not (Test-Path $IsccPath)) {
    throw 'ISCC.exe not found. Install Inno Setup 6 or pass -IsccPath.'
}

$dist = Join-Path $buildDir 'dist'
if (-not (Test-Path $dist)) { New-Item -ItemType Directory -Path $dist -Force | Out-Null }

Write-Host ('Compiling with {0}' -f $IsccPath)
& $IsccPath ('/DAppVersion={0}' -f $version) $iss
if ($LASTEXITCODE -ne 0) { throw ('ISCC failed with exit code {0}' -f $LASTEXITCODE) }

$out = Join-Path $dist ('SureBackupAutomationSetup-{0}.exe' -f $version)
if (Test-Path $out) {
    $mb = [Math]::Round((Get-Item $out).Length / 1MB, 1)
    Write-Host ''
    Write-Host ('Built {0} ({1} MB)' -f $out, $mb) -ForegroundColor Green
} else {
    Write-Warning 'ISCC reported success but the expected output was not found.'
}
