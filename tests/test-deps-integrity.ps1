#Requires -Version 5.1
# Synthetic files only. Never load host probes, curl, or a downloaded program.
[CmdletBinding()]
param([string]$WorkDir = [IO.Path]::GetTempPath())
$ErrorActionPreference = 'Stop'
$tools = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $tools 'deps.ps1'), [ref]$null, [ref]$errors)
if ($errors) { throw $errors[0] }
$functions = foreach ($name in 'Read-DepManifest','Get-DepSpecs','Get-DepAttributes','Assert-DepDirectory',
    'Assert-DepTree','Remove-DepScratch','Restore-DepSwitch','Publish-DepDirectory','Expand-VerifiedDependency',
    'Install-Dep','Invoke-DownloadDeps','Invoke-DepDownloads','Invoke-SingleDep') {
    $fn = $ast.Find({ param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $false)
    if (!$fn) { throw "Missing function $name" }
    $fn.Extent.Text
}
$body = $functions -join [Environment]::NewLine
. ([scriptblock]::Create($body))
$work = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)
if ($work -notmatch '^[A-Za-z]:\\' -or [IO.DriveInfo]::new($work.Substring(0,3)).DriveType -ne 'Fixed') {
    throw 'Use a local fixed drive for WorkDir.'
}
Assert-DepDirectory $work
$run = Join-Path $work ('hd2-integrity-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $run -ErrorAction Stop | Out-Null
Write-Host "Evidence: $run"
function Assert-Blocked($Code, $Reason) {
    try { & $Code } catch {
        if ($_.Exception.Message -notmatch $Reason) { throw }
        return
    }
    throw "Expected failure: $Reason"
}
function New-Sentinel($Dir, $Value) {
    [void][IO.Directory]::CreateDirectory($Dir)
    [IO.File]::WriteAllText((Join-Path $Dir 'keep.txt'), $Value)
}
function Assert-Sentinel($Dir, $Value) {
    if ([IO.File]::ReadAllText((Join-Path $Dir 'keep.txt')) -cne $Value) {
        throw "Unexpected data in $Dir"
    }
}

$manifestPath = Join-Path $tools 'dependencies.json'
$DepManifest = Read-DepManifest $manifestPath
$PythonVersion = $DepManifest.python.version
if ($PythonVersion -cne '3.12.10' -or $DepManifest.ffmpeg.version -cne '8.1.1' -or
    $DepManifest.python.sha256 -cne '4acbed6dd1c744b0376e3b1cf57ce906f9dc9e95e68824584c8099a63025a3c3' -or
    $DepManifest.ffmpeg.sha256 -cne '6f58ce889f59c311410f7d2b18895b33c03456463486f3b1ebc93d97a0f54541' -or
    $DepManifest.python.sha256Source -cne ($DepManifest.python.sources[0] + '.sigstore') -or
    $DepManifest.ffmpeg.sha256Source -cne 'https://api.github.com/repos/GyanD/codexffmpeg/releases/tags/8.1.1') {
    throw 'Review versions, sources and trusted digests before changing pins.'
}
$bad = Join-Path $run 'bad.json'
foreach ($invalid in 'missing','short','bad-url','moving','wrong-version') {
    $m = Read-DepManifest $manifestPath
    switch ($invalid) {
        missing { $m.python.sha256 = $null }
        short { $m.ffmpeg.sha256 = '1234' }
        bad-url { $m.python.sources += 'https://example.invalid/python.zip' }
        moving { $m.ffmpeg.sources[0] = $m.ffmpeg.sources[0].Replace('8.1.1','latest') }
        wrong-version { $m.python.version = '3.12.9' }
    }
    [IO.File]::WriteAllText($bad,($m | ConvertTo-Json -Depth 4))
    Assert-Blocked { Read-DepManifest $bad } 'Invalid'
}
$script:fetches = 0
function Invoke-DepFetch($Url, $Destination) {
    $script:fetches++
    [IO.File]::Copy($testZip, $Destination)
    return $true
}
function Get-DepStatus($Spec) {
    $dir = if ($Spec.id -eq 'python') { 'python' } else { 'ffmpeg\bin' }
    $file = Join-Path (Join-Path $DepsRoot $dir) 'keep.txt'
    return [pscustomobject]@{installed=[IO.File]::Exists($file);path=$file}
}
function Invoke-TestDownload {
    $success = $false
    $log = @(Invoke-DownloadDeps ([ref]$success) 6>&1 | ForEach-Object { [string]$_ })
    $summary = ($log[-1] -replace '^\[\[DEPS_RESULT\]\]', '') | ConvertFrom-Json
    if ($success -ne $ExpectSuccess) { throw "Unexpected exit status: $log" }
    return $summary
}
$DepsRoot = Join-Path $run 'deps[12]'
$Which = @('python,ffmpeg')
$ExpectSuccess = $false
foreach ($Source in 'python=https://example.invalid/', 'ffmpeg=file:///test', 'python',
    ('python=' + $DepManifest.ffmpeg.sources[0]), ('python=' + $DepManifest.python.sources[0] + ';python=x')) {
    if ((Invoke-TestDownload).results.Count -or [IO.Directory]::Exists($DepsRoot) -or $script:fetches) {
        throw 'Unlisted download reached the filesystem or network'
    }
}
Write-Host 'PASS pins, invalid manifests and disallowed sources'

# Supply a complete but untrusted archive to every source, including explicit
# GUI preferences. Its layout would be accepted if the digest gate were missed.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$fake = Join-Path $run 'fake'
[void][IO.Directory]::CreateDirectory($fake)
foreach ($name in 'python.exe','python312.dll','python312.zip','ffmpeg.exe','ffprobe.exe') {
    [IO.File]::WriteAllText((Join-Path $fake $name), 'text')
}
$testZip = Join-Path $run 'complete.zip'
[IO.Compression.ZipFile]::CreateFromDirectory($fake, $testZip)
$stage = Join-Path $run 'must not exist'
Assert-Blocked { Expand-VerifiedDependency $testZip $stage $DepManifest.python.sha256 } 'SHA-256 mismatch'
if ([IO.Directory]::Exists($stage)) { throw 'Unverified content was extracted' }
$python = Join-Path $DepsRoot 'python'
$bin = Join-Path $DepsRoot 'ffmpeg\bin'
New-Sentinel $python 'old'
New-Sentinel $bin 'old'
$Source = 'python=' + $DepManifest.python.sources[-1] + ';ffmpeg=' + $DepManifest.ffmpeg.sources[0]
$result = Invoke-TestDownload
if ($result.results.Count -ne 2 -or $result.results.ok -contains $true -or
    $script:fetches -ne ($DepManifest.python.sources.Count + $DepManifest.ffmpeg.sources.Count)) {
    throw 'Expected all mirrors to reject the untrusted archive'
}
Assert-Sentinel $python 'old'
Assert-Sentinel $bin 'old'
if (Get-ChildItem -LiteralPath $DepsRoot -Force -Recurse | Where-Object { $_.Name -match 'previous|install|_stage|_download' }) {
    throw 'Unexpected staging or publication after hash failure'
}
Write-Host 'PASS SHA-256 rejected both packages before extraction or publication'

# Stop the child process inside the production critical section. No catch or
# finally runs. The next explicit download must repair the state before probes.
$engine = (Get-Process -Id $PID).Path
$PSNativeCommandUseErrorActionPreference = $false
$guiSource = $Source
$Source = ''
$ExpectSuccess = $true
$script:fetches = 0
$scriptFile = Join-Path $run 'interrupt.ps1'
$header = @'
param($DepsRoot,$Kind,$Payload)
$ErrorActionPreference = 'Stop'
'@
$stops = @(
    '[IO.File]::Move($temp, $pending)',
    '[IO.Directory]::Move($destination, $backup)',
    '[IO.File]::Delete($pending)'
)
foreach ($index in 0,1,2) {
    $DepsRoot = Join-Path $run "interrupted-$index"
    $targets = @{python=(Join-Path $DepsRoot 'python'); ffmpeg=(Join-Path $DepsRoot 'ffmpeg\bin')}
    $anchor = $stops[$index]
    $pos = $body.LastIndexOf($anchor,[StringComparison]::Ordinal)
    if ($pos -lt 0) { throw "Review interrupt anchor $anchor" }
    if ($index -ne 2) { $pos += $anchor.Length }
    $interrupt = $body.Insert($pos, ([Environment]::NewLine + '[Environment]::Exit(37)' + [Environment]::NewLine))
    [IO.File]::WriteAllLines($scriptFile, [string[]]@($header,$interrupt,'Publish-DepDirectory $Kind $Payload'))
    foreach ($kind in 'python','ffmpeg') {
        $dest = $targets[$kind]
        New-Sentinel $dest 'old'
        New-Sentinel ($dest + '.previous-' + ('a' * 32)) 'unrelated'
        $payload = Join-Path $DepsRoot ('_stage_' + [guid]::NewGuid().ToString('N'))
        New-Sentinel $payload 'new'
        & $engine -NoProfile -ExecutionPolicy Bypass -File $scriptFile $DepsRoot $kind $payload
        if ($LASTEXITCODE -ne 37 -or ![IO.File]::Exists($dest + '.install.pending') -or
            [IO.Directory]::Exists($dest) -ne ($index -ne 1)) { throw "Failed to interrupt $kind at $index" }
    }
    foreach ($attempt in 1,2) {
        # First retry uses the GUI source selection. Both retries must work offline.
        $Source = if ($attempt -eq 1) { $guiSource } else { '' }
        $result = Invoke-TestDownload
        if ($result.results.Count -ne 2 -or $result.results.skipped -contains $false -or $script:fetches) {
            throw 'Recovery did not precede detection'
        }
        foreach ($dest in $targets.Values) {
            if ([IO.File]::Exists($dest + '.install.pending') -or [IO.File]::Exists($dest + '.install.lock')) {
                throw 'Transaction not closed'
            }
            Assert-Sentinel ($dest + '.previous-' + ('a' * 32)) 'unrelated'
            $backups = @([IO.Directory]::GetDirectories([IO.Path]::GetDirectoryName($dest),([IO.Path]::GetFileName($dest) + '.previous-*')))
            if ($index -eq 2) {
                Assert-Sentinel $dest 'new'
                if ($backups.Count -ne 2) { throw 'Lost previous installation' }
                Assert-Sentinel ($backups -notlike ('*' + ('a' * 32)))[0] 'old'
            } else {
                Assert-Sentinel $dest 'old'
                if ($backups.Count -ne 1) { throw 'Wrong backup restored' }
            }
        }
    }
}
Write-Host 'PASS 6 hard exits, two-dependency recovery and idempotent retry'

$DepsRoot = Join-Path $run 'guard'
$dest = Join-Path $DepsRoot 'python'
$journal = $dest + '.install.pending'
$token = 'b' * 32
$backup = $dest + '.previous-' + $token
New-Sentinel $DepsRoot 'guard'
foreach ($value in 'broken',('hd2-deps-v1/python/' + ('../' * 10) + '..'),('hd2-deps-v1/ffmpeg/' + $token)) {
    [IO.File]::WriteAllText($journal,$value)
    Assert-Blocked { Publish-DepDirectory python } 'Invalid install journal'
    if ([IO.File]::ReadAllText($journal) -cne $value) { throw 'Invalid journal changed' }
}
[IO.File]::WriteAllText($journal,('hd2-deps-v1/python/' + $token))
Assert-Blocked { Publish-DepDirectory python } 'Missing previous dependency'
$outside = Join-Path $run 'unrelated'
New-Sentinel $outside 'outside'
Assert-Blocked { Publish-DepDirectory python $outside } 'Unexpected dependency payload path'
New-Item -ItemType Junction -Path $backup -Target $outside -ErrorAction Stop | Out-Null
Assert-Blocked { Publish-DepDirectory python } 'Linked dependency path'
$scratch = Join-Path $DepsRoot ('_stage_' + [guid]::NewGuid().ToString('N'))
New-Sentinel $scratch 'scratch'
New-Item -ItemType Junction -Path (Join-Path $scratch 'nested') -Target $outside -ErrorAction Stop | Out-Null
Assert-Blocked { Remove-DepScratch $DepsRoot $scratch } 'Linked dependency entry'
Assert-Sentinel $outside 'outside'
Assert-Sentinel $scratch 'scratch'
if (![IO.File]::Exists($journal) -or [IO.Directory]::Exists($dest)) { throw 'Ambiguous recovery modified data' }
Write-Host 'PASS invalid journals, missing backup, linked backup and linked scratch retained'
