# PowerShell 5.1. The media commands are local test scripts, not installed tools.
$ErrorActionPreference = 'Stop'
$scripts = Join-Path $PSScriptRoot '..\tools\scripts'
. (Join-Path $scripts 'media.ps1')
. (Join-Path $scripts 'encoder.ps1')
. (Join-Path $scripts 'cache.ps1')

$script:checks = 0
function Assert-Pipeline($Ok, [string]$Message) {
    if (-not $Ok) { throw $Message }
    $script:checks++
}

$fixture = @{
    NvencListed=$true; NvencFails=$true; Driver='1'; ProbeVersion='1'
    Attempts=@(); Versions=0; Probes=0; Serial=0
}
function Get-CimInstance {
    [pscustomobject]@{ Name='fake GPU'; DriverVersion=$fixture.Driver; PNPDeviceID='fake-device' }
}

$toolScript = @'
$global:LASTEXITCODE = 0
$tool = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
switch ($args[0]) {
    '-version' {
        $fixture.Versions++
        if ($tool -eq 'ffprobe') { "ffprobe version $($fixture.ProbeVersion)" }
        else { 'ffmpeg version 1' }
        return
    }
    '-hide_banner' {
        if ($fixture.NvencListed) { 'V..... h264_nvenc' }
        'V..... libx264'
        return
    }
    '-v' {
        $fixture.Probes++
        $payload = [IO.File]::ReadAllLines($args[-1])
        $streams = @(@{ index=0; codec_type='video'; width=1280; height=720; avg_frame_rate='60/1' })
        if ($payload[1] -like '*,*') { $streams += @{ index=1; codec_type='audio'; channels=2 } }
        @{ streams=$streams } | ConvertTo-Json -Depth 4 -Compress
        return
    }
    '-nostdin' {
        $codec = $args[[array]::IndexOf($args, '-c:v') + 1]
        $maps = for ($i = 0; $i -lt $args.Count - 1; $i++) {
            if ($args[$i] -eq '-map') { $args[$i + 1] }
        }
        $fixture.Attempts += @{ Codec=$codec; Maps=($maps -join ','); HasAudioOptions=($args -contains '-c:a') }
        if ([IO.File]::Exists($args[-1])) { throw 'Adaptation did not remove the failed output' }
        if ($codec -eq 'h264_nvenc' -and $fixture.NvencFails) {
            [IO.File]::WriteAllText($args[-1], 'partial NVENC output')
            $global:LASTEXITCODE = 1
            return
        }
        $fixture.Serial++
        [IO.File]::WriteAllLines($args[-1], [string[]]@($codec, ($maps -join ','), $fixture.Serial))
        return
    }
    default { throw "Unexpected $tool call: $args" }
}
'@

function Test-AdaptationRun($Plan, [string]$Codecs, [string]$ExpectedHash, [switch]$Bypass) {
    $destination = Join-Path $dir ('adapted-' + [guid]::NewGuid().ToString('N') + '.mp4')
    $fixture.Attempts = @()
    $fixture.Probes = 0
    $fixture.Versions = 0
    $runCache = $null
    $sourceHash = $null
    if (-not $Bypass) {
        $runCache = $cacheDir
        $sourceHash = Get-ContentHash $source
    }
    $hash = Invoke-VideoAdaptation $ffmpeg $ffprobe $source $Plan $destination $runCache $sourceHash
    $actualCodecs = $fixture.Attempts.Codec -join ','
    Assert-Pipeline ($actualCodecs -ceq $Codecs) "Expected [$Codecs], called [$actualCodecs]"
    $outputHash = Get-ContentHash $destination
    if ($Bypass) {
        Assert-Pipeline (-not $hash -and $fixture.Versions -eq 0 -and $fixture.Probes -eq 0) 'Bypass performed cache work'
    } else {
        Assert-Pipeline ($hash -ceq $outputHash) 'Adapted bytes do not match the returned hash'
    }
    if ($ExpectedHash) {
        Assert-Pipeline ($outputHash -ceq $ExpectedHash -and $fixture.Probes -eq 0) 'Hit changed the bytes or probed an output again'
    } elseif (-not $Bypass) {
        Assert-Pipeline ($fixture.Probes -eq 1) 'A new conversion must be probed once before caching'
    }
    return $outputHash
}

$root = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$dir = Join-Path $root ('hd2_cache_pipeline_' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
try {
    $cacheDir = Join-Path $dir 'cache'
    $source = Join-Path $dir 'source [1].mp4'
    $ffmpeg = Join-Path $dir 'ffmpeg.ps1'
    $ffprobe = Join-Path $dir 'ffprobe.ps1'
    [IO.File]::WriteAllText($source, 'source 1')
    [IO.File]::WriteAllText($ffmpeg, $toolScript, [Text.Encoding]::ASCII)
    [IO.File]::WriteAllText($ffprobe, $toolScript, [Text.Encoding]::ASCII)

    $video = @{ index=1; codec_type='video'; width=1280; height=720; avg_frame_rate='120/1' }
    $first = @{ index=2; codec_type='audio'; disposition=@{ default=0 } }
    $default = @{ index=4; codec_type='audio'; disposition=@{ default=1 } }
    $plan = Get-MediaPlan @{ streams=@($video, $first, $default) }

    $cpuHash = Test-AdaptationRun $plan 'h264_nvenc,libx264'
    Assert-Pipeline (($fixture.Attempts.Maps -join ';') -ceq '0:1,0:4;0:1,0:4') 'Both encoders must map the default audio track'
    $null = Test-AdaptationRun $plan 'h264_nvenc' $cpuHash

    $fixture.NvencFails = $false
    $gpuHash = Test-AdaptationRun $plan 'h264_nvenc'
    Assert-Pipeline ($gpuHash -cne $cpuHash) 'Recovered NVENC reused CPU bytes'
    $null = Test-AdaptationRun $plan '' $gpuHash
    $fixture.Driver = '2'
    $null = Test-AdaptationRun $plan 'h264_nvenc'
    $fixture.Driver = '1'
    $null = Test-AdaptationRun $plan '' $gpuHash

    $fixture.NvencListed = $false
    $null = Test-AdaptationRun $plan '' $cpuHash

    $video.avg_frame_rate = '60/1'
    $video.height = 480
    $filtered = Get-MediaPlan @{ streams=@($video, $first, $default) }
    $filterHash = Test-AdaptationRun $filtered 'libx264'
    $null = Test-AdaptationRun $filtered '' $filterHash

    $first.disposition.default = 1
    $default.disposition.default = 0
    $changedAudio = Get-MediaPlan @{ streams=@($video, $first, $default) }
    $null = Test-AdaptationRun $changedAudio 'libx264'
    Assert-Pipeline ($fixture.Attempts[0].Maps -ceq '0:1,0:2') 'Changed default track was not mapped'
    $silent = Get-MediaPlan @{ streams=@($video) }
    $silentHash = Test-AdaptationRun $silent 'libx264'
    Assert-Pipeline ($fixture.Attempts[0].Maps -ceq '0:1' -and -not $fixture.Attempts[0].HasAudioOptions) 'Silent video requested audio'
    $null = Test-AdaptationRun $silent '' $silentHash

    [IO.File]::WriteAllText($source, 'source 2')
    $null = Test-AdaptationRun $plan 'libx264'
    [IO.File]::WriteAllText($source, 'source 1')
    $null = Test-AdaptationRun $plan '' $cpuHash

    $fixture.ProbeVersion = '2'
    $null = Test-AdaptationRun $plan 'libx264'
    $fixture.ProbeVersion = '1'
    $null = Test-AdaptationRun $plan '' $cpuHash
    [IO.File]::AppendAllText($ffmpeg, "`r`n# changed executable bytes")
    $updatedHash = Test-AdaptationRun $plan 'libx264'

    $entryCount = @(Get-ChildItem -LiteralPath $cacheDir -Filter '*.cache').Count
    $bypassHash = Test-AdaptationRun $plan 'libx264' -Bypass
    Assert-Pipeline ($bypassHash -cne $updatedHash -and @(Get-ChildItem -LiteralPath $cacheDir -Filter '*.cache').Count -eq $entryCount) 'Bypass touched the populated cache'
    $null = Test-AdaptationRun $plan '' $updatedHash
    Write-Host "$script:checks cache pipeline checks passed."
} finally {
    $resolved = (Get-Item -LiteralPath $dir).FullName
    if ($resolved -eq $dir -and $resolved.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
