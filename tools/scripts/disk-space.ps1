# PS 5.1. Forecast compressed media, then measure again before publishing.
# No paths are included in the machine-readable status.
function Get-Hd2VolumeSpace([string]$Path) {
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $root = [IO.Path]::GetPathRoot($full)
        if ($root -notmatch '^[A-Za-z]:\\$') { return $null }
        $drive = [IO.DriveInfo]::new($root)
        if (!$drive.IsReady -or $drive.DriveType -eq 'Network') { return $null }
        # A junction or mounted folder can point at another volume. Avoid
        # treating free bytes on the parent drive as space at that destination.
        $dir = [IO.DirectoryInfo]::new($full)
        while ($dir) {
            if ($dir.Exists -and ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $null }
            $dir = $dir.Parent
        }
        return [pscustomobject]@{ Volume=$drive.Name; Free=[long]$drive.AvailableFreeSpace }
    } catch { return $null }
}

function Get-Hd2SpacePlan {
    param($Media, [long]$SourceBytes, [long]$BaseBytes, [long]$NoticeBytes,
          [long]$WemBytes, [switch]$ExternalWem, [switch]$UseCache, [switch]$Zip)
    $seconds = [double]$Media.Duration
    if ([double]::IsInfinity($seconds) -or [double]::IsNaN($seconds) -or $seconds -le 0) { $seconds = 0 }
    # /V6344 is a quality target, not a constant bitrate. These are planning
    # estimates, not guaranteed upper bounds. Unknown duration uses input size.
    $pixels = [double]$Media.Width * [double]$Media.Height
    if ($Media.Filter -match 'pad=(\d+):(\d+)') { $pixels = [double]$Matches[1] * [double]$Matches[2] }
    $fps = [double]$Media.Fps
    if ([double]::IsNaN($fps) -or $fps -le 0) { $fps = 30 }
    $samples = $seconds * [Math]::Min(60.0, $fps) * $pixels
    $bk2 = [long][Math]::Ceiling($(if ($samples -gt 0) { $samples * 0.04 } else { [double]$SourceBytes }))
    $adapt = 0L
    if ($Media.Filter) {
        $adapt = [long][Math]::Ceiling($(if ($samples -gt 0) { $samples * 0.02 } else { [double]$SourceBytes }))
    }
    $pcm = 0L
    if (!$ExternalWem) {
        $pcm = [long][Math]::Ceiling($seconds * 48000 * 2 * 2)
        $WemBytes = [long][Math]::Ceiling($seconds * 32000)
    }
    $work = $bk2 + $adapt + $pcm
    if (!$ExternalWem) { $work += $WemBytes + 8MB }
    $cache = 0L
    if ($UseCache) { $cache = $bk2 + $adapt }
    $package = $BaseBytes + $NoticeBytes + $WemBytes + $bk2 + 30L
    $minimum = $BaseBytes + $NoticeBytes
    if ($ExternalWem) { $minimum += $WemBytes }
    $zipBytes = 0L
    if ($Zip) { $zipBytes = $package + 1MB }
    [pscustomobject]@{
        Work=$work; Bk2=$bk2; Cache=$cache; Package=$package; Archive=$zipBytes
        # A short audio track can end before the video. PCM is an estimate.
        WorkMinimum=0L; OutputMinimum=$minimum
    }
}

function Assert-Hd2SpaceBudget {
    param([ValidateSet('PLAN','PACK','ZIP')][string]$Stage, $Space,
          [long]$Forecast, [long]$Minimum)
    $reserve = 16MB
    $required = [long][Math]::Max($Forecast, $Minimum) + $reserve
    if ($null -eq $Space) {
        Write-Host "HD2_SPACE|$Stage|UNKNOWN|$required|0"
        Write-Host "[disk] $Stage free space unavailable (network, redirected or inaccessible volume). Check manually." -ForegroundColor Yellow
        return
    }
    $free = [long]$Space.Free
    # A forecast alone must not block a highly compressible movie or a cache
    # hit. Reject below the known minimum and the working safety reserve.
    $status = if ($free -lt ($Minimum + $reserve)) { 'INSUFFICIENT' }
              elseif ($free -lt $required) { 'LOW' } else { 'OK' }
    Write-Host "HD2_SPACE|$Stage|$status|$required|$free"
    $label = "[disk] $Stage $($Space.Volume) available $([Math]::Floor($free / 1MB)) MiB, estimate $([Math]::Ceiling($required / 1MB)) MiB including reserve."
    if ($status -eq 'INSUFFICIENT') {
        throw "$label Insufficient disk space. Free at least $([Math]::Ceiling(($Minimum + $reserve - $free) / 1MB)) more MiB or change the destination."
    }
    if ($status -eq 'LOW') { Write-Host "$label Low space: the build may not fit." -ForegroundColor Yellow }
    else { Write-Host $label -ForegroundColor DarkGray }
}

function Test-Hd2BuildSpace($Plan, [string]$WorkRoot, [string]$OutputDir) {
    $work = Get-Hd2VolumeSpace $WorkRoot
    $dest = Get-Hd2VolumeSpace $OutputDir
    $first = $Plan.Work + $Plan.Cache
    $second = $Plan.Package + $Plan.Archive
    if ($work -and $dest -and $work.Volume -eq $dest.Volume) {
        Assert-Hd2SpaceBudget PLAN $work ($first + $second) ($Plan.WorkMinimum + $Plan.OutputMinimum)
    } else {
        Assert-Hd2SpaceBudget PLAN $work $first $Plan.WorkMinimum
        Assert-Hd2SpaceBudget PLAN $dest $second $Plan.OutputMinimum
    }
}

function Measure-Hd2PackageBytes([long]$BaseBytes, [long]$NoticeBytes, [long]$WemBytes, [long]$Bk2Bytes) {
    # Both stored streams before video2 are individually padded to 16 bytes.
    return $BaseBytes + $NoticeBytes + ((16 - ($NoticeBytes % 16)) % 16) +
        $WemBytes + ((16 - ($WemBytes % 16)) % 16) + $Bk2Bytes
}
