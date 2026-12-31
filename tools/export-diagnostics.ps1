#Requires -Version 5.1
# SPDX-License-Identifier: CC-BY-NC-4.0
# Only fixed keys, known codes and aggregate counts enter the report. Never
# serialize a helper response, exception, file name, log or configuration.
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$GameDir,
    [string]$Language,
    [string]$RadStatus,
    [string]$SpaceStatus
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = [IO.Path]::GetDirectoryName($PSScriptRoot)
$target = [IO.Path]::Combine($root, 'output', 'diagnostics')
$cache = [IO.Path]::Combine($root, 'output', '.hd2-cache-v1')

function Get-KnownCode($Value, [string[]]$Allowed) {
    if ($Value -is [string]) {
        foreach ($code in $Allowed) {
            if ($code.Equals($Value, [StringComparison]::Ordinal)) { return $code }
        }
    }
    return 'unknown'
}

function Test-LocalDirectory([string]$Path, [switch]$AllowMissing) {
    if ($Path -notmatch '\A[A-Za-z]:\\[^:]*\z' -or $Path -match '[. ](?=\\|\z)') { return $false }
    if ([IO.DriveInfo]::new($Path.Substring(0,3)).DriveType -ne 'Fixed') { return $false }
    $current = $Path.Substring(0,3)
    foreach ($part in $Path.Substring(3).Split('\')) {
        if (!$part) { continue }
        $current = [IO.Path]::Combine($current,$part)
        try { $attributes = [IO.File]::GetAttributes($current) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return [bool]$AllowMissing }
        if (!($attributes -band [IO.FileAttributes]::Directory) -or
            ($attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    }
    return $true
}

function Assert-OutsideGame([string]$Folder) {
    if (!$Folder) { return }
    $gameRoot = [IO.Path]::GetFullPath($Folder).TrimEnd('\') + '\'
    if (($target + '\').StartsWith($gameRoot,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unsafe destination.'
    }
}

function Get-RadRecord {
    # Only the marker format is checked. An identity match requires a real build.
    try {
        if (!(Test-LocalDirectory $cache -AllowMissing)) { return 'unknown' }
        $marker = Join-Path $cache 'rad-preflight-v1.ok'
        if (![IO.File]::Exists($marker)) { return 'missing' }
        $item = Get-Item -LiteralPath $marker -Force
        if ($item.LinkType -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return 'unknown' }
        if ($item.Length -le 160 -and [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($marker)) -cmatch
            '\AHD2_RAD_PREFLIGHT_V1\|[0-9a-f]{64}\|KB2n\|(?:0x40012|0x08040012)\|DECODED\|3\z') { return 'present' }
        return 'invalid'
    } catch { return 'unknown' }
}

function Get-CacheSummary {
    try {
        $stats = @(& (Join-Path $PSScriptRoot 'cache-control.ps1') -Action Stats 2>&1 3>&1 4>&1 5>&1 6>&1)
        if ($stats.Count -eq 1 -and $stats[0] -is [string] -and $stats[0] -cmatch
            '\AHD2_CACHE_STATS\|([0-9]{1,8})\|([0-9]{1,18})\|([0-9]{1,8})\|([0-9]{1,18})\|([0-9]{1,4})\|0\|0\|([0-9]{1,8})\z' -and [int]$Matches[5] -le 1024) {
            return [ordered]@{
                ffmpegCount = [int]$Matches[1]; ffmpegMiB = [math]::Ceiling([long]$Matches[2] / 1MB)
                bk2Count = [int]$Matches[3]; bk2MiB = [math]::Ceiling([long]$Matches[4] / 1MB)
                limitGiB = [int]$Matches[5]; skipped = [int]$Matches[6]
            }
        }
    } catch { }
    return $null
}

function Get-DeploymentSummary($Result) {
    if ($Result.ok -isnot [bool] -or !$Result.ok -or $Result.conflict -isnot [bool] -or
        $Result.unknown -isnot [bool]) { return $null }
    foreach ($count in @($Result.checkedCount,$Result.deployedCount)) {
        if ($null -ne $count -and (($count -isnot [int] -and $count -isnot [long]) -or
            $count -lt 0 -or $count -gt 1000000)) { return $null }
    }
    if ($null -eq $Result.deployedCount) { return $null }
    return [ordered]@{
        checked = $Result.checkedCount; deployed = $Result.deployedCount
        conflict = $Result.conflict; incomplete = ($Result.unknown -or $null -eq $Result.checkedCount)
    }
}

function Get-SubtitleStatus([string]$Python, [string]$Game, [string]$Locale) {
    try {
        $script = Join-Path $PSScriptRoot 'intro-subtitles.py'
        if ($Locale -eq 'unknown' -or !$Game -or !(Test-LocalDirectory $Game) -or
            $Python -notmatch '\A[A-Za-z]:\\[^:]*\\(?:python|py)\.exe\z' -or
            !(Test-LocalDirectory ([IO.Path]::GetDirectoryName($Python))) -or
            ![IO.File]::Exists($Python) -or ![IO.File]::Exists($script)) { return 'unknown' }
        $line = @(& $Python -B $script --diagnose --game-dir $Game --language $Locale 2>&1)
        if ($line.Count -ne 1 -or $line[0] -isnot [string]) { return 'unknown' }
        $parts = $line[0].Split('|')
        if ($parts.Count -ne 3 -or !$parts[0].Equals('HD2_SUBTITLE_DIAG') -or !$parts[2].Equals($Locale)) { return 'unknown' }
        if ($LASTEXITCODE -eq 0) { return Get-KnownCode $parts[1] @('OK') }
        if ($LASTEXITCODE -eq 1) {
            return Get-KnownCode $parts[1] @('GAME_DATA','INDEX_CHANGED','ARCHIVE_INVALID','TABLE_MISSING',
                'TABLE_CHANGED','CUE_CHANGED','CONFLICT','PATCH_INVALID','OUTPUT_ERROR')
        }
    } catch { }
    return 'unknown'
}

try {
    if (!(Test-LocalDirectory $target -AllowMissing)) { throw 'Unsafe destination.' }
    if ($GameDir) {
        $GameDir = [IO.Path]::GetFullPath($GameDir)
        Assert-OutsideGame $GameDir
    }

    $deps = [ordered]@{ python = $null; ffmpeg = $null; radvideo64 = $null; wwise = $null; binkdll = $null }
    $python = ''
    $buildStatus = 'unknown'
    $check = $null
    try {
        $check = & (Join-Path $PSScriptRoot 'deps.ps1') -Check 2>&1 3>&1 4>&1 5>&1 6>&1 | ConvertFrom-Json
        foreach ($key in @($deps.Keys)) {
            $hits = @($check.deps | Where-Object { $_.id -is [string] -and $_.id.Equals($key) })
            if ($hits.Count -ne 1 -or $hits[0].installed -isnot [bool]) { continue }
            $deps[$key] = $hits[0].installed
            if ($key -eq 'radvideo64' -and $deps[$key]) {
                # Do not export executable hashes, paths or arbitrary version strings.
                $buildStatus = Get-KnownCode $hits[0].radStatus @('VERIFIED','EXTENDED','INCOMPATIBLE','UNTESTED')
            }
            if ($key -eq 'python' -and $deps[$key] -and $hits[0].path -is [string]) { $python = $hits[0].path }
        }
    } catch { }
    if ($check.gameDir -is [string]) { Assert-OutsideGame $check.gameDir }

    $deployment = $null
    try {
        $options = @{Json=$true}
        if ($GameDir) { $options.GameDir = $GameDir }
        $deployment = & (Join-Path $PSScriptRoot 'check-deployment.ps1') @options 2>&1 3>&1 4>&1 5>&1 6>&1 | ConvertFrom-Json
    } catch { }
    if ($deployment.gameDir -is [string]) {
        Assert-OutsideGame $deployment.gameDir
        if (!$GameDir) { $GameDir = $deployment.gameDir }
    }
    $locale = Get-KnownCode $Language @('zh-CN','zh-TW','en-US','en-GB','fr-FR','it-IT','de-DE',
        'es-ES','es-419','pt-PT','pt-BR','ja-JP','ko-KR','pl-PL','ru-RU')
    $pins = [ordered]@{ python='unknown'; ffmpeg='unknown' }
    try {
        $manifest = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'dependencies.json')) | ConvertFrom-Json
        $pins.python = Get-KnownCode $manifest.python.version @('3.12.10')
        $pins.ffmpeg = Get-KnownCode $manifest.ffmpeg.version @('8.1.1')
    } catch { }
    $free = $null
    try { $free = [math]::Floor([IO.DriveInfo]::new([IO.Path]::GetPathRoot($target)).AvailableFreeSpace / 1GB) } catch { }
    $report = [ordered]@{
        schema = 1
        version = '1.4.2.0'
        powershell = '{0}.{1}' -f $PSVersionTable.PSVersion.Major,$PSVersionTable.PSVersion.Minor
        os64 = [Environment]::Is64BitOperatingSystem
        downloadVersions = $pins
        detected = $deps
        cache = Get-CacheSummary
        outputFreeGiB = $free
        lastSpaceCheck = Get-KnownCode $SpaceStatus @('OK','LOW','INSUFFICIENT','UNKNOWN')
        rad = [ordered]@{
            buildHistory = $buildStatus
            cacheRecord = Get-RadRecord
            lastPreflight = Get-KnownCode $RadStatus @('HIT','PASS','HEADER_ONLY','FAIL')
        }
        deployment = Get-DeploymentSummary $deployment
        subtitles = [ordered]@{ language = $locale; status = Get-SubtitleStatus $python $GameDir $locale }
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($report | ConvertTo-Json -Depth 5))
    if (!(Test-LocalDirectory $target -AllowMissing)) { throw 'Unsafe destination.' }
    [void][IO.Directory]::CreateDirectory($target)
    if (!(Test-LocalDirectory $target)) { throw 'Unsafe destination.' }
    $name = 'hd2-diagnostics-' + [guid]::NewGuid().ToString('N') + '.json'
    # Publish only a complete file, including when the volume fills during export.
    $final = Join-Path $target $name
    $pending = $final + '.partial'
    $stream = [IO.File]::Open($pending,'CreateNew','Write','None')
    try {
        try { $stream.Write($bytes,0,$bytes.Length) } finally { $stream.Dispose() }
        if (!(Test-LocalDirectory $target)) { throw 'Unsafe destination.' }
        [IO.File]::Move($pending,$final)
    } catch {
        if (Test-LocalDirectory $target) { [IO.File]::Delete($pending) }
        throw
    }
    "HD2_DIAGNOSTICS|$name"
} catch {
    'HD2_DIAGNOSTICS_ERROR'
    exit 1
}
