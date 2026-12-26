#Requires -Version 5.1
# Offline staging only. All executable names below contain plain text.
[CmdletBinding()]
param([string]$WorkDir = [IO.Path]::GetTempPath())
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$scriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\deps.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
# Load just these functions. Never enter the real host probes or HTTP helper.
$definitions = @()
foreach ($name in 'Read-DepManifest','Get-DepAttributes','Assert-DepDirectory','Assert-DepTree','Remove-DepScratch',
    'Restore-DepSwitch','Publish-DepDirectory','Expand-VerifiedDependency','Install-Dep','Invoke-DownloadDeps',
    'Invoke-DepDownloads','Invoke-SingleDep') {
    $definition = $ast.Find({ param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $false)
    if (!$definition) { throw "Missing function: $name" }
    $definitions += $definition.Extent.Text
    . ([scriptblock]::Create($definition.Extent.Text))
}
$DepManifest = Read-DepManifest (Join-Path (Split-Path -Parent $scriptPath) 'dependencies.json')
$PythonVersion = $DepManifest.python.version
$v = [version]$PythonVersion
$stem = 'python' + $v.Major + $v.Minor
$work = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)
if ($work -notmatch '^[A-Za-z]:\\' -or [IO.DriveInfo]::new($work.Substring(0,3)).DriveType -ne 'Fixed') {
    throw 'Use a local fixed drive for WorkDir.'
}
Assert-DepDirectory $work
$run = Join-Path $work ('hd2-stage-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $run -ErrorAction Stop | Out-Null
Write-Host "Synthetic fixtures: $run"
$DepsRoot = Join-Path $run 'mock deps'
$python = Join-Path $DepsRoot 'python'
$bin = Join-Path $DepsRoot 'ffmpeg\bin'
foreach ($dir in $python, $bin, (Join-Path $DepsRoot '_download'), (Join-Path $DepsRoot '_stage_python')) {
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir 'keep.txt'), 'previous')
}

function New-TestZip([hashtable]$Contents) {
    $dir = Join-Path $run ([guid]::NewGuid().ToString('N'))
    foreach ($entry in $Contents.GetEnumerator()) {
        $path = Join-Path $dir $entry.Key
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllText($path, $entry.Value)
    }
    [IO.Compression.ZipFile]::CreateFromDirectory($dir, ($dir + '.zip'))
    return ($dir + '.zip')
}
function Assert-Previous($Directory) {
    if ([IO.File]::ReadAllText((Join-Path $Directory 'keep.txt')) -cne 'previous') {
        throw "Previous directory changed: $Directory"
    }
}
function Assert-Rejected($Kind, $Zip) {
    # Pin each deliberately malformed fixture so that extraction/layout
    # validation still runs independently of the new digest gate.
    $DepManifest.$Kind.sha256 = (Get-FileHash -LiteralPath $Zip).Hash
    if (Install-Dep $Kind $Zip) { throw "Accepted incomplete $Kind archive" }
    Assert-Previous $python
    Assert-Previous $bin
}
$broken = Join-Path $run 'broken.zip'
[IO.File]::WriteAllText($broken, 'not a zip')
Assert-Rejected python $broken
Assert-Rejected python (New-TestZip @{'README'='text'})
Assert-Rejected python (New-TestZip @{'python.exe'='x'; "$stem.zip"='x'})
Assert-Rejected python (New-TestZip @{'python.exe'='x'; "$stem.dll"='x'; "$stem.zip"=''})
Assert-Rejected ffmpeg (New-TestZip @{'ffprobe.exe'='x'})
Assert-Rejected ffmpeg (New-TestZip @{'ffmpeg.exe'='x'; 'other\ffprobe.exe'='x'})
Assert-Rejected ffmpeg (New-TestZip @{'ffmpeg.exe'=''; 'ffprobe.exe'='x'})

# The payload disappearing after validation forces a failure between renames.
$failed = $false
$absent = Join-Path $DepsRoot ('_stage_' + [guid]::NewGuid().ToString('N'))
try { Publish-DepDirectory python $absent } catch { $failed = $true }
if (!$failed) { throw 'Unexpected promotion of missing directory' }
Assert-Previous $python

$goodPy = New-TestZip @{'python.exe'='one'; "$stem.dll"='two'; "$stem.zip"='three'}
$goodFF = New-TestZip @{'bundle\bin\ffmpeg.exe'='four'; 'bundle\bin\ffprobe.exe'='five'}
$DepManifest.python.sha256 = (Get-FileHash -LiteralPath $goodPy).Hash
$DepManifest.ffmpeg.sha256 = (Get-FileHash -LiteralPath $goodFF).Hash
$busy = [IO.FileStream]::new(($python + '.install.lock'), [IO.FileMode]::CreateNew,
    [IO.FileAccess]::Write, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
try {
    $failed = $false
    try { Install-Dep python $goodPy } catch { $failed = $true }
    if (!$failed) { throw 'Concurrent publication was not blocked' }
    Assert-Previous $python
} finally { $busy.Dispose() }
if ((Install-Dep python $goodPy) -ne (Join-Path $python 'python.exe')) { throw 'Wrong Python output' }
if ([IO.File]::ReadAllText((Join-Path $python 'python.exe')) -cne 'one') { throw 'Python switch failed' }

function Get-DepSpecs { [pscustomobject]@{ id='ffmpeg'; name='test'; auto=$true; sources=$mirrors } }
function Get-DepStatus { [pscustomobject]@{ installed=$false } }
$Which = @('ffmpeg')
$Source = ''
$partial = New-TestZip @{'ffmpeg.exe'='no probe'}
function Invoke-DepFetch($Url, $Destination) {
    $file = if ($Url -eq 'first') { $partial } elseif ($Url -eq 'second') { $goodFF } else { throw 'Unknown fixture' }
    [IO.File]::Copy($file, $Destination, $true)
    return $true
}
function Get-TestSummary {
    $result = @(Invoke-DownloadDeps 6>&1 | ForEach-Object { [string]$_ })
    return (($result[-1] -replace '^\[\[DEPS_RESULT\]\]', '') | ConvertFrom-Json)
}
$mirrors = @('first')
$summary = Get-TestSummary
if ($summary.results.Count -ne 1 -or $summary.results[0].ok -ne $false -or $summary.results[0].path) {
    throw 'Incomplete mirror archive reported success'
}
Assert-Previous $bin
$mirrors = @('first','second')
$summary = Get-TestSummary
if (!$summary.results[0].ok -or $summary.results[0].path -ne (Join-Path $bin 'ffmpeg.exe') -or
    [IO.File]::ReadAllText((Join-Path $bin 'ffprobe.exe')) -cne 'five') { throw 'Mirror fallback failed' }
foreach ($dst in $python, $bin) {
    $backup = @([IO.Directory]::GetDirectories([IO.Path]::GetDirectoryName($dst), ([IO.Path]::GetFileName($dst) + '.previous-*')))
    if ($backup.Count -ne 1) { throw "Expected a single backup for $dst" }
    Assert-Previous $backup[0]
}
Assert-Previous (Join-Path $DepsRoot '_download')
Assert-Previous (Join-Path $DepsRoot '_stage_python')
if (Get-ChildItem -LiteralPath $DepsRoot -Recurse -Force | Where-Object {
    $_.Name -match '^_(stage|download)_[0-9a-f]{32}$|\.install\.(lock|pending.*)$'
}) { throw 'Staging data left behind' }
Write-Host 'PASS 7 invalid archives, rollback, lock contention, Python switch, mirror failure and fallback, backups and cleanup'

# Keep the real param block, download functions and exit handling. The only
# available "sources" are text fixtures. No host probe or network code is copied.
$dispatch = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if ($Download)') }
if (!$dispatch) { throw 'Missing download dispatch' }
$entry = Join-Path $run 'offline.ps1'
[IO.File]::Copy($goodPy, (Join-Path $run 'good-py.zip'))
[IO.File]::Copy($goodFF, (Join-Path $run 'good-ff.zip'))
$fake = @'
$ErrorActionPreference = 'Stop'
$DepManifest = @{
    python = @{sha256=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'good-py.zip')).Hash}
    ffmpeg = @{sha256=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'good-ff.zip')).Hash}
}
function Get-DepSpecs {
    [pscustomobject]@{ id='python'; name='python'; auto=$true; sources=@('missing','good-py','throw') }
    [pscustomobject]@{ id='ffmpeg'; name='ffmpeg'; auto=$true; sources=@('missing','good-ff') }
    [pscustomobject]@{ id='wwise'; name='wwise'; auto=$false; sources=@() }
}
function Get-DepStatus($Spec) {
    [pscustomobject]@{ installed=($DepsRoot.EndsWith('installed')); path='already-present' }
}
function Invoke-DepFetch($Url, $Destination) {
    if ($Url -eq 'missing') { return $false }
    if (!$Source.Contains('=' + $Url)) { return $false }
    if ($Url -notin 'good-py','good-ff') { throw 'Simulated fetch exception' }
    [IO.File]::Copy((Join-Path $PSScriptRoot ($Url + '.zip')), $Destination, $true)
    return $true
}
'@
$body = @($ast.ParamBlock.Extent.Text, "`$PythonVersion = '$PythonVersion'", $fake) + $definitions + $dispatch.Extent.Text
[IO.File]::WriteAllLines($entry, [string[]]$body, [Text.Encoding]::UTF8)

function Test-Selection($Label, [string[]]$Items, $Sources, $Expected, [int]$Code, [switch]$Process) {
    $root = Join-Path $run $Label
    $PSNativeCommandUseErrorActionPreference = $false
    if ($Process) {
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $entry -Download -DepsRoot $root -Which $Items[0] -Source $Sources
    } else {
        $output = & $entry -Download -DepsRoot $root -Which $Items -Source $Sources 6>&1
    }
    $actual = $LASTEXITCODE
    $json = @($output | ForEach-Object { [string]$_ } | Where-Object { $_.StartsWith('[[DEPS_RESULT]]') })
    if ($actual -ne $Code -or $json.Count -ne 1) { throw "$Label exit $actual / $output" }
    $summary = ($json[0] -replace '^\[\[DEPS_RESULT\]\]', '') | ConvertFrom-Json
    $states = @($summary.results | ForEach-Object { "$($_.id)/$([int]$_.ok)/$([int]$_.skipped)" }) -join ','
    if ($states -cne $Expected) { throw "$Label unexpected result: $states / $output" }
    if (!$Expected -and (Test-Path -LiteralPath $root)) { throw "$Label created a directory before validation" }
}
$both = 'python=good-py;ffmpeg=good-ff'
Test-Selection gui 'python,ffmpeg' $both 'python/1/0,ffmpeg/1/0' 0 -Process
Test-Selection array @('ffmpeg','python') $both 'ffmpeg/1/0,python/1/0' 0
Test-Selection mixed @(' PYTHON,ffmpeg ', 'python') $both 'python/1/0,ffmpeg/1/0' 0
Test-Selection installed @('ffmpeg','python') '' 'ffmpeg/1/1,python/1/1' 0
Test-Selection partial 'python,ffmpeg' 'python=good-py' 'python/1/0,ffmpeg/0/0' 1 -Process
Test-Selection failure 'python,ffmpeg' 'python=missing' 'python/0/0,ffmpeg/0/0' 1 -Process
Test-Selection exception 'python,ffmpeg' 'python=throw;ffmpeg=good-ff' 'python/0/0,ffmpeg/1/0' 1
Test-Selection unknown 'python,other' $both '' 1
Test-Selection manual 'python,wwise' $both '' 1
Test-Selection empty @() $both '' 1
Test-Selection blank @('python',' ') $both '' 1
Test-Selection trailing 'python,' $both '' 1 -Process
Test-Selection interior 'python,,ffmpeg' $both '' 1
Write-Host 'PASS 13 offline selections, including 4 powershell.exe -File calls'
