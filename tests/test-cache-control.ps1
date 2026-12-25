# Windows PowerShell 5.1. Run maintenance only in a private project copy.
$ErrorActionPreference = 'Stop'

function Assert-Control($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

function Assert-ControlStats($Result, [long[]]$Expected) {
    $expectedLine = 'HD2_CACHE_STATS|' + ($Expected -join '|')
    Assert-Control (@($Result).Count -eq 1 -and $Result -ceq $expectedLine) "Expected $expectedLine; got $Result"
}

function Assert-Rejected([scriptblock]$Call) {
    $rejected = $false
    try { & $Call | Out-Null } catch { $rejected = $true }
    Assert-Control $rejected 'Expected the cache command to throw.'
}

function Save-Fixture([string]$Stage, [string]$Name, [int]$Age) {
    $entry = New-VideoCacheEntry $cacheRoot $Stage ([ordered]@{ Fixture = $Name })
    Save-VideoCache $entry $source $hash $verification 6>$null
    [IO.File]::SetLastWriteTimeUtc($entry.Path, [DateTime]::UtcNow.AddMinutes(-$Age))
    return Get-Item -LiteralPath $entry.Path
}

$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$sandbox = Join-Path $tempRoot ('hd2_cache_control_' + [guid]::NewGuid().ToString('N'))
$toolsCopy = Join-Path $sandbox 'tools'
$scriptsCopy = Join-Path $toolsCopy 'scripts'
$control = Join-Path $toolsCopy 'cache-control.ps1'
$outputRoot = Join-Path $sandbox 'output'
$cacheRoot = Join-Path $outputRoot '.hd2-cache-v1'
$junction = Join-Path $cacheRoot ('bk2-' + ('a' * 64) + '.cache')
$outputJunction = $false
$entryJunction = $false
[void][IO.Directory]::CreateDirectory($scriptsCopy)
try {
    $repoTools = Join-Path $PSScriptRoot '..\tools'
    Copy-Item -LiteralPath (Join-Path $repoTools 'cache-control.ps1') -Destination $control
    Copy-Item -LiteralPath (Join-Path $repoTools 'scripts\cache.ps1') -Destination $scriptsCopy
    . (Join-Path $scriptsCopy 'cache.ps1')

    $empty = @(0,0,0,0,0,0,0,0)
    Assert-ControlStats (& $control -Action Stats) $empty
    Assert-ControlStats (& $control -Action Trim) $empty
    Assert-Control (![IO.Directory]::Exists($outputRoot)) 'Reading an empty cache created directories.'
    Assert-Rejected { & $control -Action Stats -Stage All }
    Assert-Rejected { & $control -Action Clear -LimitGiB 0 }
    Assert-Rejected { & $control -Action SetLimit }
    Assert-Rejected { & $control -Action SetLimit -LimitGiB 1.5 }
    Assert-Rejected { & $control -Action SetLimit -LimitGiB 1025 }
    Assert-Rejected { & $control -Action Clear -Path $sandbox }

    $source = Join-Path $sandbox 'owned.bin'
    [IO.File]::WriteAllBytes($source, [byte[]]::new(600))
    $hash = (Get-FileHash -LiteralPath $source).Hash.ToLowerInvariant()
    $verification = @{ Frames = 1; DecoderSHA256 = $hash; VerifierSHA256 = $hash }
    $old = Save-Fixture 'ffmpeg' 'old' 50
    $middle = Save-Fixture 'bk2' 'middle' 40
    $new = Save-Fixture 'ffmpeg' 'new' 30
    $limitPath = Join-Path $cacheRoot 'limit-gib.txt'
    $unknown = Join-Path $cacheRoot 'unrelated.txt'
    $staging = $old.FullName + '.' + [guid]::NewGuid().ToString('N')
    $foreign = Join-Path $cacheRoot ('ffmpeg-' + ('f' * 64) + '.cache')
    [IO.File]::WriteAllText($unknown, 'keep')
    [IO.File]::Copy($old.FullName, $staging)
    [IO.File]::Copy($old.FullName, $foreign) # Valid envelope with the wrong key.
    [void](New-Item -ItemType Junction -Path $junction -Target $sandbox)
    $entryJunction = $true
    $linked = Join-Path $cacheRoot ('ffmpeg-' + ('e' * 64) + '.cache')
    [void](New-Item -ItemType HardLink -Path $linked -Target $old.FullName)
    Assert-ControlStats (& $control -Action Stats) @(1,$new.Length,1,$middle.Length,0,0,0,3)
    [IO.File]::Delete($linked)

    $adaptBytes = $old.Length + $new.Length
    Assert-ControlStats (& $control -Action SetLimit -LimitGiB 1) @(2,$adaptBytes,1,$middle.Length,1,0,0,1)
    Assert-ControlStats (& $control -Action Stats) @(2,$adaptBytes,1,$middle.Length,1,0,0,1)
    Assert-ControlStats (& $control -Action SetLimit -LimitGiB 0) @(2,$adaptBytes,1,$middle.Length,0,0,0,1)

    # Keep real CLI behavior and filesystem operations. Scale only the byte
    # multiplier in a second private copy so the quota needs no large files.
    $scaledControl = Join-Path $toolsCopy 'cache-control-small-quota.ps1'
    $controlText = [IO.File]::ReadAllText($control)
    Assert-Control ($controlText.Contains('$limit * 1GB')) 'Update the small-quota fixture for the limit conversion.'
    $smallLimit = $middle.Length + $new.Length
    [IO.File]::WriteAllText($scaledControl, $controlText.Replace('$limit * 1GB', ('$limit * ' + $smallLimit)))
    Assert-ControlStats (& $scaledControl -Action SetLimit -LimitGiB 1) @(1,$new.Length,1,$middle.Length,1,1,$old.Length,1)
    Assert-Control (![IO.File]::Exists($old.FullName)) 'SetLimit did not evict the oldest entry.'
    $latest = Save-Fixture 'ffmpeg' 'last' 20
    Assert-ControlStats (& $scaledControl -Action Trim) @(2,($new.Length + $latest.Length),0,0,1,1,$middle.Length,1)
    Assert-Control (![IO.File]::Exists($middle.FullName)) 'Trim did not evict the oldest entry across stages.'

    $bk2 = Save-Fixture 'bk2' 'clear' 10
    Assert-ControlStats (& $control -Action Clear -Stage FFmpeg) @(0,0,1,$bk2.Length,1,2,($new.Length + $latest.Length),1)
    $reader = [IO.File]::OpenRead($bk2.FullName)
    try { Assert-ControlStats (& $control -Action Clear) @(0,0,1,$bk2.Length,1,0,0,2) }
    finally { $reader.Dispose() }
    Assert-ControlStats (& $control -Action Clear) @(0,0,0,0,1,1,$bk2.Length,1)
    foreach ($path in @($unknown, $staging, $foreign, $limitPath)) {
        Assert-Control ([IO.File]::Exists($path)) "Clear touched a protected file: $path"
    }
    Assert-Control ([IO.Directory]::Exists($junction)) 'Clear touched a cache-shaped junction.'
    [IO.Directory]::Delete($junction)
    $entryJunction = $false

    # Publish a different record for the same key just before the key lock.
    $race = Save-Fixture 'ffmpeg' 'race' 5
    $oldRace = $race.FullName + '.old-fixture'
    [IO.File]::Move($race.FullName, $oldRace)
    $replacement = Save-Fixture 'ffmpeg' 'race' 5
    $replacementPath = $race.FullName + '.replacement-fixture'
    [IO.File]::Move($replacement.FullName, $replacementPath)
    [IO.File]::SetLastWriteTimeUtc($replacementPath, [IO.File]::GetLastWriteTimeUtc($oldRace))
    [IO.File]::Move($oldRace, $race.FullName)
    $replacementHash = (Get-FileHash -LiteralPath $replacementPath).Hash
    Add-Content -LiteralPath (Join-Path $scriptsCopy 'cache.ps1') -Encoding ASCII -Value @'

$testOriginalCommit = ${function:Invoke-CacheCommit}
function Invoke-CacheCommit($Entry, [scriptblock]$Commit) {
    if ($Entry.Path) {
        $replacement = $Entry.Path + '.replacement-fixture'
        if ([IO.File]::Exists($replacement)) {
            [IO.File]::Replace($replacement, $Entry.Path, [NullString]::Value)
        }
    }
    & $testOriginalCommit $Entry $Commit
}
'@
    Assert-ControlStats (& $control -Action Clear -Stage FFmpeg) @(1,$race.Length,0,0,1,0,0,2)
    Assert-Control ((Get-FileHash -LiteralPath $race.FullName).Hash -ceq $replacementHash) 'Clear deleted a concurrent replacement.'

    [IO.File]::WriteAllText($limitPath, 'foreign')
    Assert-Rejected { & $control -Action SetLimit -LimitGiB 1 }
    Assert-Control ([IO.File]::ReadAllText($limitPath) -ceq 'foreign') 'SetLimit replaced a foreign configuration file.'
    [IO.Directory]::Move($outputRoot, (Join-Path $sandbox 'saved-output'))
    [void](New-Item -ItemType Junction -Path $outputRoot -Target (Join-Path $sandbox 'saved-output'))
    $outputJunction = $true
    Assert-Rejected { & $control -Action Clear }
    Write-Host 'Cache control isolation, statistics, quota and deletion checks passed.'
} finally {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($sandbox)) -ne $tempRoot) { throw 'Unexpected test cleanup path.' }
    if ($outputJunction) { [IO.Directory]::Delete($outputRoot) }
    if ($entryJunction) { [IO.Directory]::Delete($junction) }
    [IO.Directory]::Delete($sandbox, $true)
}
