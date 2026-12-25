# Shared by the PS 5.1 build and the media regression tests. Do not run tools at import.
function Get-MediaNumber($Value) {
    $n = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
    return 0.0
}

function Get-MediaPlan($Probe) {
    $video = $Probe.streams | Where-Object {
        $_.codec_type -eq 'video' -and -not $_.disposition.attached_pic
    } | Select-Object -First 1
    if (-not $video -or $video.width -le 0 -or $video.height -le 0) {
        throw 'No readable video stream. Check the source with ffprobe.'
    }
    $audio = $Probe.streams | Where-Object { $_.codec_type -eq 'audio' } |
        Sort-Object @{Expression={ [int]$_.disposition.default };Descending=$true},index |
        Select-Object -First 1
    $fps = 0.0
    foreach ($rate in @($video.avg_frame_rate, $video.r_frame_rate)) {
        if ($rate -match '^(\d+)/([1-9]\d*)$' -and [double]$Matches[1] -gt 0) {
            $fps = [double]$Matches[1] / [double]$Matches[2]
            break
        }
    }
    $duration = Get-MediaNumber $video.duration
    if ($duration -le 0) { $duration = Get-MediaNumber $Probe.format.duration }
    $w = [int]$video.width
    $h = [int]$video.height
    $aspect = $w / $h
    if ($video.sample_aspect_ratio -match '^([1-9]\d*):([1-9]\d*)$') {
        $aspect *= [double]$Matches[1] / [double]$Matches[2]
    }
    $rotation = [int]($video.side_data_list | Where-Object { $_.rotation } |
        Select-Object -First 1 -ExpandProperty rotation)
    if (($rotation % 180) -ne 0) {
        $w,$h = $h,$w
        $aspect = 1 / $aspect
    }
    # Supply a frame rate only when capping it. Do not round 24000/1001 to 23.
    $filters = @()
    if ($fps -gt 60) { $filters += 'fps=60' }
    if ($h -lt 720 -or $h -gt 1440 -or $w -gt 2560) {
        $tw,$th = if ($h -lt 720) { 1280,720 } else { 2560,1440 }
        $sw = [int][Math]::Max(2.0, 2 * [Math]::Round([Math]::Min([double]$tw, $th * $aspect) / 2))
        $sh = [int][Math]::Max(2.0, 2 * [Math]::Round([Math]::Min([double]$th, $tw / $aspect) / 2))
        $filters += ('scale={0}:{1},setsar=1,pad={2}:{3}:(ow-iw)/2:(oh-ih)/2' -f $sw,$sh,$tw,$th)
    } elseif ($rotation -or $filters.Count -or ($w % 2) -or ($h % 2)) {
        $filters += 'pad=ceil(iw/2)*2:ceil(ih/2)*2'
    }
    return [pscustomobject]@{
        Width=$w; Height=$h; Fps=$fps; Duration=$duration; Filter=($filters -join ',')
        VideoIndex=[int]$video.index; Audio=$audio; VideoStart=(Get-MediaNumber $video.start_time)
    }
}

function Read-MediaPlan([string]$ProbeExe, [string]$Path) {
    $fields = 'stream=index,codec_type,width,height,avg_frame_rate,r_frame_rate,duration,start_time,channels,sample_aspect_ratio:stream_disposition=default,attached_pic:stream_side_data=rotation:format=duration'
    $raw = & $ProbeExe -v error -show_entries $fields -of json $Path
    if ($LASTEXITCODE -ne 0 -or -not $raw) { throw 'ffprobe failed to read the source.' }
    return Get-MediaPlan (($raw -join [Environment]::NewLine) | ConvertFrom-Json)
}

# Use the same absolute stream index as Export-SourceAudio. With no audio
# the explicit video map alone disables automatic stream selection.
function Get-AdaptOptions($Plan, [string]$Codec) {
    $options = @('-map',"0:$($Plan.VideoIndex)")
    if ($Plan.Audio) { $options += @('-map',"0:$($Plan.Audio.index)") }
    $options += @('-vf',$Plan.Filter,'-c:v',$Codec)
    if ($Codec -eq 'h264_nvenc') { $options += @('-preset','p5','-cq','20') }
    else { $options += @('-crf','20') }
    $options += @('-pix_fmt','yuv420p')
    if ($Plan.Audio) { $options += @('-c:a','aac','-b:a','192k','-ar','48000') }
    return $options
}

function Invoke-VideoAdaptation($Ffmpeg, $Probe, $Source, $Plan, $Destination, $CacheDir, $SourceHash, $PendingCache=$null, [switch]$ForceRebuild) {
    # Only filtered inputs need the encoder list and driver information.
    $encoders = & $Ffmpeg -hide_banner -encoders 2>$null | Out-String
    $codecs = @('libx264')
    if ($encoders -match '\bh264_nvenc\b') { $codecs = @('h264_nvenc','libx264') }
    if ($CacheDir) {
        try { $tools = @((Get-FFmpegIdentity $Ffmpeg), (Get-FFmpegIdentity $Probe)) }
        catch {
            Write-Host "[cache] skipping ffmpeg cache: $($_.Exception.Message)" -ForegroundColor Yellow
            $CacheDir = $null
        }
    }
    foreach ($codec in $codecs) {
        $options = @(Get-AdaptOptions $Plan $codec)
        $entry = $null
        if ($CacheDir) {
            $entry = New-AdaptCacheEntry $CacheDir $SourceHash $tools $options
            if (-not $ForceRebuild) {
                $hash = Restore-VideoCache $entry $Destination
                if ($hash) { return $hash }
            }
        }
        Write-Host "  [INFO] converting with $codec ($($options -join ' '))"
        if ($codec -eq 'h264_nvenc') {
            $oldPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $Ffmpeg -nostdin -v error -y -i $Source @options $Destination 2>$null
            } finally { $ErrorActionPreference = $oldPreference }
        } else {
            & $Ffmpeg -nostdin -v error -y -i $Source @options $Destination
        }
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $Destination -PathType Leaf) -and
            (Get-Item -LiteralPath $Destination).Length -gt 0) {
            if ($entry) {
                # Only publish a readable intermediate with the intended streams.
                $converted = Read-MediaPlan $Probe $Destination
                if ([bool]$converted.Audio -ne [bool]$Plan.Audio) { throw 'Unexpected FFmpeg audio mapping' }
                $hash = Get-ContentHash $Destination
                if ($null -ne $PendingCache) {
                    $PendingCache.Entry = $entry
                } else {
                    Save-VideoCache $entry $Destination $hash
                }
                return $hash
            }
            return
        }
        if ($codec -eq 'h264_nvenc') {
            if ([IO.File]::Exists($Destination)) { [IO.File]::Delete($Destination) }
            Write-Host '  [WARN] NVENC failed, retrying with libx264.' -ForegroundColor Yellow
        }
    }
    throw 'ffmpeg could not adapt the source'
}

function Export-SourceAudio([string]$Ffmpeg, [string]$Source, $Plan, [string]$Destination) {
    if (-not $Plan.Audio) { throw 'No source audio track. Supply a ready-made .wem with -Wem.' }
    $filters = @()
    if ($Plan.Audio.channels -eq 1) { $filters += 'pan=stereo|c0=c0|c1=c0' }
    # Keep any intentional offset between the selected tracks, including a late audio start.
    if ($null -ne $Plan.Audio.start_time) {
        $delay = (Get-MediaNumber $Plan.Audio.start_time) - $Plan.VideoStart
        if ($delay -gt 0.001) { $filters += ('adelay={0}:all=1' -f [Math]::Round(1000*$delay)) }
        if ($delay -lt -0.001) {
            $filters += ('atrim=start=' + (-$delay).ToString('0.######',[Globalization.CultureInfo]::InvariantCulture))
        }
    }
    $opts = @()
    if ($filters.Count) { $opts += @('-af', ($filters -join ',')) }
    if ($Plan.Duration -gt 0) {
        $opts += @('-t', $Plan.Duration.ToString('0.######',[Globalization.CultureInfo]::InvariantCulture))
    }
    & $Ffmpeg -nostdin -v error -n -i $Source -map "0:$($Plan.Audio.index)" -vn @opts -c:a pcm_s16le -ar 48000 -ac 2 $Destination
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Destination -PathType Leaf)) {
        throw 'ffmpeg failed to extract the source audio. Check the audio stream or pass -Wem.'
    }
}

function Test-ShortAudio([double]$AudioSeconds, [double]$VideoSeconds) {
    return $VideoSeconds -gt 0 -and (($VideoSeconds - $AudioSeconds) -gt 0.5 -or
        ($VideoSeconds - $AudioSeconds -gt 0.1 -and $AudioSeconds -le ($VideoSeconds * 0.95)))
}

function Test-WemFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $file = [IO.File]::OpenRead($Path)
    try {
        $header = New-Object byte[] 12
        if ($file.Read($header,0,12) -ne 12) { return $false }
        if ([Text.Encoding]::ASCII.GetString($header,0,4) -cne 'RIFF' -or
            [Text.Encoding]::ASCII.GetString($header,8,4) -cne 'WAVE' -or
            ([int64][BitConverter]::ToUInt32($header,4) + 8) -ne $file.Length) { return $false }
        $fmt = $data = $false
        while ($file.Position + 8 -le $file.Length) {
            if ($file.Read($header,0,8) -ne 8) { return $false }
            $id = [Text.Encoding]::ASCII.GetString($header,0,4)
            $size = [int64][BitConverter]::ToUInt32($header,4)
            if ($size -gt ($file.Length - $file.Position)) { return $false }
            if ($id -ceq 'fmt ' -and $size -ge 16) { $fmt = $true }
            if ($id -ceq 'data' -and $size -gt 0) { $data = $true }
            if ($fmt -and $data) { return $true }
            [void]$file.Seek($size + ($size % 2), [IO.SeekOrigin]::Current)
        }
        return $false
    } finally { $file.Dispose() }
}

function Get-WavInfo([string]$Path) {
    $info = @{ Ok = $false; Seconds = 0.0; Rate = 0; Channels = 0; Bits = 0; DataBytes = 0; Silent = $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $info }
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $br = New-Object System.IO.BinaryReader($fs)
        if ([System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'RIFF') { return $info }
        [void]$br.ReadUInt32()
        if ([System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'WAVE') { return $info }
        $rate = 0; $ch = 0; $bits = 0; $byteRate = 0
        [int64]$dataSize = 0; [int64]$dataPos = -1
        while ($fs.Position -le ($fs.Length - 8)) {
            $id = [System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4))
            [int64]$size = $br.ReadUInt32()
            $pad = $size % 2
            if ($id -eq 'fmt ') {
                if ($size -lt 16) { return $info }
                [void]$br.ReadUInt16()
                $ch = [int]$br.ReadUInt16()
                $rate = [int]$br.ReadUInt32()
                $byteRate = [int]$br.ReadUInt32()
                [void]$br.ReadUInt16()
                $bits = [int]$br.ReadUInt16()
                $rest = [int64]$size - 16
                [void]$fs.Seek($rest + $pad, [System.IO.SeekOrigin]::Current)
            } elseif ($id -eq 'data') {
                $dataSize = $size
                $dataPos = [int64]$fs.Position
                # streaming writers leave 0xFFFFFFFF here: clamp to what the file really holds
                $remain = [int64]$fs.Length - $dataPos
                if ($dataSize -gt $remain) { $dataSize = $remain }
                # a sane file puts fmt first; if it did not, keep walking to find it
                if ($rate -gt 0 -and $ch -gt 0) { break }
                [void]$fs.Seek($dataPos + $dataSize + $pad, [System.IO.SeekOrigin]::Begin)
            } else {
                [void]$fs.Seek($size + $pad, [System.IO.SeekOrigin]::Current)
            }
        }
        $info.Rate = $rate; $info.Channels = $ch; $info.Bits = $bits; $info.DataBytes = $dataSize
        # byteRate is the authoritative figure (ADPCM / float / 8-bit all differ from the PCM formula)
        $bytesPerSec = if ($byteRate -gt 0) { [double]$byteRate } else { ([double]$rate * $ch * [Math]::Max(1, $bits)) / 8.0 }
        if ($bytesPerSec -gt 0 -and $dataSize -gt 0) { $info.Seconds = [math]::Round($dataSize / $bytesPerSec, 2) }
        if ($dataPos -ge 0 -and $dataSize -gt 0) {
            # Sample 8 windows spread over the data. First/middle alone called a track with a
            # quiet intro and a quiet middle "silent" even though 90% of it was audio.
            $win = [int64]32768
            $step = [int64][Math]::Max([int64]1, [int64][Math]::Floor($dataSize / 8))
            $silentByte = if ($bits -eq 8) { [byte]128 } else { [byte]0 }
            $allZero = $true
            for ($i = 0; $i -lt 8; $i++) {
                $off = $dataPos + ($step * $i)
                if ($off -ge ($dataPos + $dataSize)) { break }
                $take = [int][Math]::Min($win, ($dataPos + $dataSize - $off))
                [void]$fs.Seek($off, [System.IO.SeekOrigin]::Begin)
                $buf = $br.ReadBytes($take)
                foreach ($by in $buf) { if ($by -ne $silentByte) { $allZero = $false; break } }
                if (-not $allZero) { break }
            }
            $info.Silent = $allZero
        }
        $info.Ok = ($rate -gt 0 -and $ch -gt 0 -and $dataSize -gt 0)
    } catch {
        return $info
    } finally {
        if ($fs) { $fs.Dispose() }
    }
    return $info
}
