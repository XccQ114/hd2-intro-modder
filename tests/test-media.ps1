# PowerShell 5.1. Pass -MonoSource <mono video> for the optional FFmpeg regression.
param([string]$MonoSource, [string]$FFmpeg='ffmpeg', [string]$FFprobe='ffprobe')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\tools\scripts\media.ps1')
$script:count = 0
function Assert-Media($ok, [string]$message) {
    if (-not $ok) { throw $message }
    $script:count++
}

$video = @{index=0;codec_type='video';width=1920;height=1080;avg_frame_rate='30000/1001';duration='5.000'}
$probe = @{streams=@($video)}
$p = Get-MediaPlan $probe
Assert-Media ($p.Filter -eq '' -and !$p.Audio) 'unexpected transcode or audio'
Assert-Media ([math]::Abs($p.Fps-29.97003) -lt 0.00001) 'fractional FPS'
$video.width=640; $video.height=480; $video.avg_frame_rate='60000/1001'
$p = Get-MediaPlan $probe
Assert-Media ($p.Filter -eq 'scale=960:720,setsar=1,pad=1280:720:(ow-iw)/2:(oh-ih)/2') '4:3 padding and rate preservation'
$video.width=3840; $video.height=2160; $video.avg_frame_rate='24000/1001'
$p = Get-MediaPlan $probe
Assert-Media ($p.Filter.StartsWith('scale=2560:1440') -and $p.Filter -notmatch 'fps') '4K rate preservation'
$video.avg_frame_rate='0/0'; $video.r_frame_rate='120/1'
$p = Get-MediaPlan $probe
Assert-Media ($p.Filter.StartsWith('fps=60,scale=2560:1440')) 'fps cap or r_frame_rate fallback'
$video.side_data_list=@(@{rotation=90} | ForEach-Object { [pscustomobject]$_ })
$p = Get-MediaPlan $probe
Assert-Media ($p.Height -eq 3840 -and $p.Filter.Contains('scale=810:1440')) 'rotated video'
$probe.streams+=@([pscustomobject]@{index=1;codec_type='audio';disposition=@{default=0}},
    [pscustomobject]@{index=2;codec_type='audio';disposition=@{default=1}})
Assert-Media ((Get-MediaPlan $probe).Audio.index -eq 2) 'default track selection'
Assert-Media (Test-ShortAudio 2.5 5) 'exactly half duration was missed'
Assert-Media (!(Test-ShortAudio 4.98 5)) 'AAC rounding should not trigger a warning'
Assert-Media (Test-ShortAudio 59 60) 'one second missing at the end'
$failed = $false
try { $null = Get-MediaPlan @{streams=@()} } catch { $failed = $true }
Assert-Media $failed 'missing video'

$work = Join-Path ([IO.Path]::GetTempPath()) ('hd2-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $bad = Join-Path $work 'bad.wem'
    [IO.File]::WriteAllBytes($bad, [Text.Encoding]::ASCII.GetBytes('RIFF1234WAVEdata'))
    Assert-Media (!(Test-WemFile $bad)) 'WEM missing data must fail'
    $bk2 = Join-Path $work 'rate.bk2'
    $head = New-Object byte[] 80
    [BitConverter]::GetBytes(240).CopyTo($head,8)
    [BitConverter]::GetBytes(250).CopyTo($head,16)
    [BitConverter]::GetBytes(24000).CopyTo($head,28)
    [BitConverter]::GetBytes(1001).CopyTo($head,32)
    [IO.File]::WriteAllBytes($bk2,$head)
    $row = & (Join-Path $PSScriptRoot '..\tools\scripts\analyze-bink.ps1') -Paths $bk2
    Assert-Media ($row[-1] -match '23[.,]976024fps\s+10[.,]01s') 'BK2 fractional duration'

    if ($MonoSource) {
        $plan = Read-MediaPlan $FFprobe $MonoSource
        Assert-Media ($plan.Audio.channels -eq 1 -and $plan.Duration -gt 0) 'expected a mono fixture'
        $wav = Join-Path $work 'out.wav'
        Export-SourceAudio $FFmpeg $MonoSource $plan $wav
        $info = Get-WavInfo $wav
        Assert-Media ($info.Ok -and $info.Channels -eq 2 -and $info.Rate -eq 48000 -and $info.Bits -eq 16) 'PCM format'
        Assert-Media ([math]::Abs($info.Seconds-$plan.Duration) -lt 0.05) 'mono PCM duration'
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
Write-Host "$script:count media checks passed."
