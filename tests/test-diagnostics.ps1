# Windows PowerShell 5.1 / PowerShell 7. No discovery outside isolated fixtures.
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('private_diags_' + [guid]::NewGuid().ToString('N'))
$tools = Join-Path $root 'tools'
$game = Join-Path $root "private_game [a] &'"
$cache = Join-Path $root 'output\.hd2-cache-v1'
$target = Join-Path $root 'output\diagnostics'
$exporter = Join-Path $tools 'export-diagnostics.ps1'
$marker = Join-Path $cache 'rad-preflight-v1.ok'
$script:checks = 0
function Assert-Report($Condition, $Message) {
    if (!$Condition) { throw $Message }
    $script:checks++
}
function Write-Fixture([string]$Name, [string]$Body) {
    [IO.File]::WriteAllText((Join-Path $tools $Name),$Body)
}
function Read-Report([string]$Locale = 'fr-FR') {
    $line = @(& $exporter -GameDir $game -Language $Locale -RadStatus FAIL -SpaceStatus INSUFFICIENT *>&1)
    Assert-Report ($line.Count -eq 1 -and $line[0] -cmatch '\AHD2_DIAGNOSTICS\|(hd2-diagnostics-[0-9a-f]{32}\.json)\z') "Invalid response: $line"
    $json = [IO.File]::ReadAllText((Join-Path $target $Matches[1]))
    Assert-Report ($json -notmatch 'private|[\\/@]|https?|[0-9a-f]{32}|[^\x00-\x7f]') 'Leaked private text, path, hash or URL'
    return ($json | ConvertFrom-Json)
}
try {
    foreach ($dir in $tools,$cache,$game) { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($file in 'export-diagnostics.ps1','dependencies.json') {
        [IO.File]::Copy((Join-Path $PSScriptRoot "..\tools\$file"),(Join-Path $tools $file))
    }
    Write-Fixture 'deps.ps1' @'
param([switch]$Check)
if (!$Check -or $args.Count) { throw 'private command' }
@{
    projectRoot="private_path"; depsRoot="private_user"; note="private log"
    deps=@(
        @{id="python";installed=$true;path=(Get-Command python.exe -CommandType Application | Select-Object -First 1).Source},
        @{id="ffmpeg";installed=$false;path="private_title"},
        @{id="radvideo64";installed=$true;path="private_command";radVersion="private_build";radStatus="VERIFIED"},
        @{id="wwise";installed="private_ordinary_string"},
        @{id="private_dep";installed=$true}
    )
} | ConvertTo-Json -Depth 5
'@
    Write-Fixture 'cache-control.ps1' @'
param([string]$Action)
if ($Action -ne 'Stats' -or $args.Count) { throw 'unsafe' }
'HD2_CACHE_STATS|2|1048576|3|5368709120|8|0|0|1'
'@
    Write-Fixture 'check-deployment.ps1' @'
param([string]$GameDir,[switch]$Json)
if (!$Json -or !$GameDir -or $args.Count) { throw 'unsafe' }
@{
    ok=$true; conflict=$true;unknown=$true;gameDir=$GameDir;checkedCount=$null;deployedCount=2
    providers=@(@{title="private_mod";id="private_id"}); risks=@("private_identifier")
    notes=@("private_note"); managerData="private_host"; hash=("a"*64)
} | ConvertTo-Json -Depth 5
exit 0
'@
    Write-Fixture 'intro-subtitles.py' @'
import sys
from pathlib import Path
assert sys.dont_write_bytecode
assert sys.argv[1:3] == ['--diagnose', '--game-dir']
assert Path(sys.argv[3]).name == "private_game [a] &'"
assert sys.argv[4:] == ['--language', 'fr-FR']
print('HD2_SUBTITLE_DIAG|CUE_CHANGED|fr-FR')
sys.exit(1)
'@
    [IO.File]::WriteAllText($marker,('HD2_RAD_PREFLIGHT_V1|' + ('b'*64) + '|KB2n|0x40012|DECODED|3'))
    $report = Read-Report
    Assert-Report ($report.version -eq '1.4.2.0' -and $report.outputFreeGiB -ge 0) 'Version or space missing'
    Assert-Report ($report.detected.python -and $report.detected.ffmpeg -is [bool] -and !$report.detected.ffmpeg -and
        $report.detected.radvideo64 -and $null -eq $report.detected.wwise) 'Incorrect dependency status'
    Assert-Report ($report.downloadVersions.python -eq '3.12.10' -and $report.downloadVersions.ffmpeg -eq '8.1.1') 'Download pins'
    Assert-Report ($report.cache.bk2MiB -eq 5120 -and $report.cache.skipped -eq 1) 'Invalid cache summary'
    Assert-Report ($report.rad.buildHistory -ceq 'VERIFIED') 'Missing advisory status'
    Assert-Report ($report.rad.cacheRecord -ceq 'present' -and $report.rad.lastPreflight -ceq 'FAIL' -and
        $report.lastSpaceCheck -ceq 'INSUFFICIENT') 'Marker incorrectly treated as current pass'
    Assert-Report ($report.deployment.conflict -and $report.deployment.incomplete -and
        $report.deployment.deployed -eq 2 -and $null -eq $report.deployment.checked) 'Invalid deployment summary'
    Assert-Report ($report.subtitles.status -ceq 'CUE_CHANGED' -and $report.subtitles.language -ceq 'fr-FR') 'Lost subtitle category'
    $normal = [IO.File]::ReadAllText((Join-Path $tools 'deps.ps1'))
    Write-Fixture 'deps.ps1' ($normal.Replace('VERIFIED','EXTENDED'))
    [IO.File]::WriteAllText($marker,('HD2_RAD_PREFLIGHT_V1|' + ('a'*64) + '|KB2n|0x08040012|DECODED|3'))
    $extended = Read-Report
    Assert-Report ($extended.rad.buildHistory -ceq 'EXTENDED' -and $extended.rad.cacheRecord -ceq 'present') 'Lost extended status'
    Write-Fixture 'deps.ps1' $normal
    Write-Fixture 'intro-subtitles.py' "print('HD2_SUBTITLE_DIAG|OK|fr-FR')"
    Assert-Report ((Read-Report).subtitles.status -ceq 'OK') 'Valid subtitle response ignored'
    Write-Fixture 'intro-subtitles.py' "print('HD2_SUBTITLE_DIAG|OK|fr-FR\nprivate_error')"
    Write-Fixture 'dependencies.json' '{"python":{"version":"private_pin"},"ffmpeg":{"version":"1.2.3"}}'
    Write-Fixture 'cache-control.ps1' "param([string]$([char]36)Action); throw 'private_exception'"
    Write-Fixture 'check-deployment.ps1' @'
param([string]$GameDir,[switch]$Json)
'{"ok":true,"conflict":false,"unknown":false,"checkedCount":"private_value","deployedCount":2}'
'@
    [IO.File]::WriteAllText($marker,'private_marker')
    $savedDeps = [IO.File]::ReadAllText((Join-Path $tools 'deps.ps1'))
    Write-Fixture 'deps.ps1' ($savedDeps.Replace('VERIFIED','private_value'))
    $bad = Read-Report
    Assert-Report ($bad.rad.buildHistory -ceq 'unknown') 'Unlisted encoder status'
    Write-Fixture 'deps.ps1' $savedDeps
    Assert-Report ($null -eq $bad.deployment -and $null -eq $bad.cache -and
        $bad.rad.cacheRecord -eq 'invalid' -and $bad.downloadVersions.ffmpeg -eq 'unknown' -and
        $bad.subtitles.status -eq 'unknown') 'Malformed response accepted'
    Assert-Report ((Read-Report 'private_locale').subtitles.language -eq 'unknown') 'Unlisted locale accepted'
    Assert-Report ([IO.Directory]::GetFiles($target).Length -eq 5) 'Reused report file'
    Assert-Report (![IO.Directory]::GetFileSystemEntries($game).Length) 'Game was modified'
    # Combine the production read-only helpers on an isolated, changed index.
    [void][IO.Directory]::CreateDirectory((Join-Path $tools 'scripts'))
    foreach ($file in 'cache-control.ps1','scripts\cache.ps1','intro-subtitles.py','extract-vanilla.py') {
        [IO.File]::Copy((Join-Path $PSScriptRoot "..\tools\$file"),(Join-Path $tools $file),$true)
    }
    [IO.File]::Copy((Join-Path $PSScriptRoot '..\tools\check-deployment.ps1'),(Join-Path $tools 'deployment-fixture.ps1'))
    Write-Fixture 'check-deployment.ps1' @'
param([string]$GameDir,[switch]$Json)
if (!$Json -or !$GameDir) { throw 'Missing game fixture' }
& (Join-Path $PSScriptRoot 'deployment-fixture.ps1') -Json -GameDir $GameDir -ManagerData (Join-Path $PSScriptRoot 'manager')
'@
    $data = Join-Path $game 'data'
    [void][IO.Directory]::CreateDirectory($data)
    $index = Join-Path $data 'bundles.nxa'
    [IO.File]::WriteAllText($index,'private_index')
    $combined = Read-Report
    Assert-Report ($combined.subtitles.status -ceq 'INDEX_CHANGED') 'Changed game index not identified'
    Assert-Report ($combined.deployment.deployed -eq 0 -and $combined.deployment.incomplete) 'Missing manager not marked unknown'
    Assert-Report ($combined.cache.ffmpegCount -eq 0 -and $combined.cache.bk2Count -eq 0) 'Real cache command failed'
    Assert-Report ([IO.File]::ReadAllText($index) -ceq 'private_index' -and
        [IO.Directory]::GetFileSystemEntries($data).Length -eq 1) 'Game index fixture modified'
    $errorLine = @(& $exporter -GameDir $root *>&1)
    Assert-Report ($LASTEXITCODE -eq 1 -and $errorLine.Count -eq 1 -and
        $errorLine[0] -ceq 'HD2_DIAGNOSTICS_ERROR' -and [IO.Directory]::GetFiles($target).Length -eq 6) 'Unsafe destination accepted'
    [IO.Directory]::Move($target,(Join-Path $root 'saved'))
    $external = Join-Path $root 'outside'
    [void][IO.Directory]::CreateDirectory($external)
    [void](New-Item -ItemType Junction -Path $target -Target $external)
    try {
        $errorLine = @(& $exporter *>&1)
        Assert-Report ($LASTEXITCODE -eq 1 -and $errorLine.Count -eq 1 -and
            $errorLine[0] -ceq 'HD2_DIAGNOSTICS_ERROR' -and ![IO.Directory]::GetFileSystemEntries($external).Length) 'Followed output junction'
    } finally { [IO.Directory]::Delete($target) }
    Write-Output "$script:checks diagnostics checks passed."
} finally {
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root,$true) }
}
