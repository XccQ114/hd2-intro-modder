#Requires -Version 5.1
# Simulate disk inventory and map its synthetic paths to a private fixture.
# All dependency files contain inert text. No real volume roots are probed.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\tools\scripts\deps-root.ps1')
$base = [IO.Path]::GetTempPath()
$parents = @()
for ($dir = [IO.DirectoryInfo]::new($base); $dir; $dir = $dir.Parent) {
    $parents = @($dir.FullName) + $parents
}
foreach ($parent in $parents) {
    if (!(Test-Hd2DepNode $parent -Directory)) { throw 'Use a local temporary directory.' }
}
$run = Join-Path $base ('hd2-deps-root-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $run -ErrorAction Stop | Out-Null
$project = Join-Path $run 'project[12]'
$local = Join-Path $project 'deps'
$override = Join-Path $run 'chosen[12]'
$left = Join-Path $run 'left'
$right = Join-Path $run 'right'
$system = $run.Substring(0,2)
$a,$b = @('U:','V:','W:') -ne $system | Select-Object -First 2
$first = $a + '\hd2-intro-modder-deps'
$second = $b + '\hd2-intro-modder-deps'
$inspect = (Get-Command Get-Hd2DepRootState).ScriptBlock
function Get-Hd2DepRootState([string]$Path) {
    if ($Path -eq $first) { $Path = $left }
    elseif ($Path -eq $second) { $Path = $right }
    elseif (!$Path.StartsWith($run + '\')) { throw "Unexpected lookup $Path" }
    & $inspect $Path
}
$script:queries = 0
function Get-CimInstance($ClassName,$Filter,$ErrorAction) {
    $script:queries++
    if ($ClassName -ne 'Win32_LogicalDisk' -or $Filter -ne 'DriveType=3') { throw 'Unexpected WMI query' }
    if ($noInventory) { throw 'Simulated CIM error' }
    $disks
}
function Assert-Root($Expected,$Case) {
    $actual = @(Get-DepsRoot -Project $project)
    if ($actual.Count -ne 1 -or $actual[0] -cne $Expected) { throw "$Case returned $actual, expected $Expected" }
}
function Write-Fixture($Path,$Value='data') {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path,$Value)
}
function Assert-Unsafe($Path) {
    try { [void](Get-DepsRoot -Project $project -Override $Path) }
    catch {
        if ($_.Exception.Message -notmatch 'Invalid dependency override|Expected a local|Unsafe dependency path') { throw }
        return
    }
    throw "Accepted unsafe override $Path"
}

$original = $env:SystemDrive
try {
    $env:SystemDrive = $a
    Assert-Root $local 'non-system project'
    $env:SystemDrive = $system
    if ((Get-DepsRoot -Project $project -Override $override) -cne $override -or $script:queries) {
        throw 'Unexpected inventory lookup or explicit override change'
    }
    Assert-Unsafe ($system + '\')
    Assert-Unsafe ($system + 'relative')
    Assert-Unsafe ($override + ':alternate')
    Assert-Unsafe '\\server.invalid\share'
    $noInventory = $true
    Assert-Root $local 'inventory unavailable'
    $noInventory = $false
    $disks = @(
        @{DeviceID=$system;FreeSpace=5TB}
        @{DeviceID='bad:\relative';FreeSpace=9TB}
    )
    Assert-Root $local 'no secondary drive'
    $d1 = @{DeviceID=$a;FreeSpace=20GB}
    $d2 = @{DeviceID=$b;FreeSpace=30GB}
    $disks += $d2,$d1
    Assert-Root $second 'largest free space'
    $d1.FreeSpace = 30GB
    Assert-Root $first 'stable tie'
    if ([IO.Directory]::GetFileSystemEntries($run).Count) { throw 'Selection wrote files' }
    Write-Host 'PASS explicit, non-system, CIM failure, drive filtering and initial space order'

    Write-Fixture "$left\python\python.exe"
    Write-Fixture "$left\python\python312.dll"
    Write-Fixture "$left\python\python312.zip" ''
    Write-Fixture "$left\.deps-ok"
    $d1.FreeSpace = 1GB
    Assert-Root $second 'partial Python and unrelated stamp'
    Write-Fixture "$left\python\python312.zip"
    Assert-Root $first 'existing Python'
    Write-Fixture "$right\ffmpeg\bin\ffmpeg.exe"
    Assert-Root $first 'partial FFmpeg'
    Write-Fixture "$right\ffmpeg\bin\ffprobe.exe"
    Assert-Root $first 'two existing disks'
    $d1.FreeSpace = 90GB
    $d2.FreeSpace = 10GB
    Assert-Root $first 'stable existing disk order'
    Write-Fixture "$right\python\python.exe"
    Write-Fixture "$right\python\python312.dll"
    Write-Fixture "$right\python\python312.zip"
    Assert-Root $second 'most complete existing disk'
    Write-Host 'PASS complete and incomplete layouts and free-space changes'

    $token = 'a' * 32
    $journal = "$left\ffmpeg\bin.install.pending"
    $backup = "$left\ffmpeg\bin.previous-$token"
    Write-Fixture $journal ('hd2-deps-v1/ffmpeg/' + ('../' * 10) + '..')
    Assert-Root $second 'invalid journal'
    Write-Fixture $journal ('hd2-deps-v1/ffmpeg/' + $token)
    Assert-Root $second 'missing live and backup'
    Write-Fixture "$backup\keep.txt"
    Assert-Root $first 'recoverable FFmpeg'
    if (![IO.File]::Exists($journal) -or ![IO.Directory]::Exists($backup)) { throw 'Selection attempted recovery' }
    if ((Get-DepsRoot -Project $project -Override $right) -cne $right) { throw 'Overrode confirmed destination' }
    Write-Fixture $journal ('hd2-deps-v1/python/' + $token)
    Assert-Root $second 'wrong journal type'
    Write-Fixture "$local\python.install.pending" ('hd2-deps-v1/python/' + $token)
    Write-Fixture "$local\python.previous-$token\keep.txt"
    Assert-Root $local 'local pending'
    Write-Fixture "$local\python.install.pending" 'bad'
    Write-Fixture "$local\python\python.exe"
    Write-Fixture "$local\python\python312.dll"
    Write-Fixture "$local\python\python312.zip"
    $disks = @($d2)
    $right = Join-Path $run 'empty'
    Assert-Root $local 'existing local install'
    Write-Host 'PASS local and alternate pending journal checks, no recovery writes'

    $outside = Join-Path $run 'outside'
    Write-Fixture "$outside\keep.txt"
    $left = Join-Path $run 'linked'
    $disks = @($d1,$d2)
    Write-Fixture "$right\ffmpeg\bin\ffmpeg.exe"
    Write-Fixture "$right\ffmpeg\bin\ffprobe.exe"
    Write-Fixture "$left\python\python.exe"
    Write-Fixture "$left\python\python312.dll"
    Write-Fixture "$left\python\python312.zip"
    $local = Join-Path $run 'fresh\deps'
    $project = [IO.Path]::GetDirectoryName($local)
    $links = @()
    try {
        foreach ($link in "$left\ffmpeg",$override) {
            New-Item -ItemType Junction -Path $link -Target $outside -ErrorAction Stop | Out-Null
            $links += $link
        }
        Assert-Root $second 'linked nested directory'
        Assert-Unsafe $override
        Assert-Unsafe "$override\deps"
        $left = $override
        Assert-Root $second 'linked candidate root'
    } finally {
        # Delete only the two fixture junctions, never walk their targets.
        foreach ($link in $links) {
            if ([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::ReparsePoint) {
                [IO.Directory]::Delete($link)
            }
        }
    }
    if ([IO.File]::ReadAllText("$outside\keep.txt") -cne 'data') { throw 'Linked destination changed' }
    Write-Host 'PASS linked roots, ancestors and child directories refused'
} finally { $env:SystemDrive = $original }
