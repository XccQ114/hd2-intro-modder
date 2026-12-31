#Requires -Version 5.1
# SPDX-License-Identifier: CC-BY-NC-4.0
# Read a packaged .patch_N and its .patch_N.stream. -BinkDll enables video2 decoding.
[CmdletBinding(PositionalBinding = $false)]
param(
    [ValidateNotNullOrEmpty()][string]$Patch,
    [ValidateNotNullOrEmpty()][string]$BinkDll
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\tools\scripts\encoder.ps1')
if (!$Patch) { throw 'Specify -Patch with the path to a built .patch_N file.' }
$patchFile = Get-Item -LiteralPath $Patch
if ($patchFile -isnot [IO.FileInfo] -or $patchFile.Name -notmatch '\.patch_[0-9]+\z') {
    throw 'Expected a .patch_N file. Its .stream companion must be in the same directory.'
}

function Read-PatchUInt32($Reader, [long]$Offset) {
    $Reader.BaseStream.Position = $Offset
    return [long]$Reader.ReadUInt32()
}

function Get-AlignedOffset([long]$Length) {
    return $Length + ((16 - ($Length % 16)) % 16)
}

function Assert-ZeroPadding($Reader, [long]$Start, [long]$End) {
    $Reader.BaseStream.Position = $Start
    for ($offset = $Start; $offset -lt $End; $offset++) {
        if ($Reader.ReadByte() -ne 0) { throw "Nonzero stream padding at offset $offset." }
    }
}

function Read-WemHeader($Reader, [long]$Length) {
    $Reader.BaseStream.Position = 0
    if ([Text.Encoding]::ASCII.GetString($Reader.ReadBytes(4)) -cne 'RIFF') { throw 'WEM has no RIFF signature.' }
    if ((8L + $Reader.ReadUInt32()) -ne $Length -or
        [Text.Encoding]::ASCII.GetString($Reader.ReadBytes(4)) -cne 'WAVE') { throw 'WEM has an invalid RIFF/WAVE header or size.' }

    $format = $null
    $hasAudio = $false
    $offset = 12L
    while ($offset -lt $Length) {
        if ($Length - $offset -lt 8) { throw 'WEM has an incomplete RIFF chunk header.' }
        $Reader.BaseStream.Position = $offset
        $id = [Text.Encoding]::ASCII.GetString($Reader.ReadBytes(4))
        $size = [long]$Reader.ReadUInt32()
        $start = $Reader.BaseStream.Position
        $offset = $start + $size
        if ($offset -gt $Length) { throw 'A WEM RIFF chunk exceeds the audio region.' }

        if ($id -ceq 'fmt ') {
            if ($format -or $size -lt 16) { throw 'WEM has an invalid fmt chunk.' }
            $format = [pscustomobject]@{
                Code = $Reader.ReadUInt16(); Channels = $Reader.ReadUInt16()
                SampleRate = $Reader.ReadUInt32(); Samples = $null
            }
            if (!$format.Channels -or !$format.SampleRate) { throw 'WEM has invalid channel or sample rate metadata.' }
            if ($format.Code -eq 0xffff -and $size -eq 66) {
                $Reader.BaseStream.Position = $start + 24
                $format.Samples = $Reader.ReadUInt32()
                if (!$format.Samples) { throw 'Wwise Vorbis fmt reports zero samples.' }
            }
        } elseif ($id -ceq 'data') {
            if ($hasAudio -or !$size) { throw 'WEM has an invalid data chunk.' }
            $hasAudio = $true
        }
        if (($size % 2) -and $offset -lt $Length) { $offset++ }
    }
    if (!$format -or !$hasAudio) { throw 'WEM is missing the fmt or data chunk.' }
    return $format
}

function Read-BinkHeader($Reader, [long]$Offset, [long]$Length, [string]$Label) {
    $Reader.BaseStream.Position = $Offset
    $header = $Reader.ReadBytes(0x28)
    if ([Text.Encoding]::ASCII.GetString($header, 0, 4) -cne 'KB2n') { throw "$Label is missing the KB2n signature." }
    if ((8L + [BitConverter]::ToUInt32($header, 4)) -ne $Length) { throw "$Label Bink size does not match its patch length." }
    return [pscustomobject]@{
        Frames = [BitConverter]::ToUInt32($header, 0x08)
        IndexCapacity = [BitConverter]::ToUInt32($header, 0x10)
        Width = [BitConverter]::ToUInt32($header, 0x14)
        Height = [BitConverter]::ToUInt32($header, 0x18)
        Rate = [BitConverter]::ToUInt32($header, 0x1c)
        Divisor = [BitConverter]::ToUInt32($header, 0x20)
        Flags = [BitConverter]::ToUInt32($header, 0x24)
    }
}

function Confirm-Video2Decode($Stream, [long]$Offset, [long]$Length, [uint32]$Frames, [string]$Dll) {
    $dllFile = Get-Item -LiteralPath $Dll
    if ($dllFile -isnot [IO.FileInfo] -or !$dllFile.Length) { throw 'Specify a decoder DLL file.' }
    $exe = Join-Path $PSScriptRoot '..\tools\binktest\binktest.exe'
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('hd2_built_mod_' + [guid]::NewGuid().ToString('N'))
    $tempExe = Join-Path $temp 'binktest.exe'
    $tempDll = Join-Path $temp 'bink2w64.dll'
    $video = Join-Path $temp 'video2.bk2'
    [void][IO.Directory]::CreateDirectory($temp)
    try {
        [IO.File]::Copy((Get-Item -LiteralPath $exe).FullName, $tempExe)
        [IO.File]::Copy($dllFile.FullName, $tempDll)
        $destination = [IO.File]::Open($video, 'CreateNew', 'Write')
        try {
            $Stream.Position = $Offset
            $buffer = [byte[]]::new(1MB)
            $remaining = $Length
            while ($remaining -gt 0) {
                $count = $Stream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $remaining))
                if (!$count) { throw 'Unexpected end of stream while copying video2.' }
                $destination.Write($buffer, 0, $count)
                $remaining -= $count
            }
        } finally { $destination.Dispose() }

        Push-Location -LiteralPath $temp
        try {
            $ErrorActionPreference = 'Continue'
            $PSNativeCommandUseErrorActionPreference = $false
            $output = @(& $tempExe $video 2>&1 | ForEach-Object { $_.ToString() })
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = 'Stop'
            Pop-Location
        }
        $markers = @($output -cmatch '^HD2_DECODE_OK(?: |$)')
        if ($exitCode -ne 0 -or $markers.Count -ne 1 -or $markers[0] -cne "HD2_DECODE_OK frames=$Frames total=$Frames") {
            throw "Video2 full-frame decode failed (exit $exitCode). $($output -join ' ')"
        }
        return "video2 decode: $Frames/$Frames frames verified"
    } finally {
        foreach ($path in @($tempExe, $tempDll, $video)) { [IO.File]::Delete($path) }
        [IO.Directory]::Delete($temp)
    }
}

$patchReader = [IO.BinaryReader]::new([IO.File]::OpenRead($patchFile.FullName))
$streamReader = $null
try {
    $streamReader = [IO.BinaryReader]::new([IO.File]::OpenRead($patchFile.FullName + '.stream'))
    if ($patchReader.BaseStream.Length -lt 0x30c) { throw 'Patch is too short for the media fields.' }

    # Media fields written by src/make-final-patch2.py.
    $wemLength = Read-PatchUInt32 $patchReader 0x104
    $v1Offset = Read-PatchUInt32 $patchReader 0x130
    $v1Length = Read-PatchUInt32 $patchReader 0x294
    $v2Offset = Read-PatchUInt32 $patchReader 0x2c0
    $v2Length = Read-PatchUInt32 $patchReader 0x2e4
    if ($wemLength -ne (Read-PatchUInt32 $patchReader 0x308)) { throw 'Patch WEM length fields disagree.' }
    foreach ($offset in 0x180, 0x1d0, 0x220, 0x270) {
        if ($v1Offset -ne (Read-PatchUInt32 $patchReader $offset)) { throw 'Patch video1 offset fields disagree.' }
    }
    if ($wemLength -lt 12 -or $v1Length -lt 0x2c -or $v2Length -lt 0x50 -or
        $v1Offset -ne (Get-AlignedOffset $wemLength) -or $v2Offset -ne (Get-AlignedOffset ($v1Offset + $v1Length)) -or
        ($v2Offset + $v2Length) -ne $streamReader.BaseStream.Length) { throw 'Patch media offsets or lengths do not match the stream layout.' }

    Assert-ZeroPadding $streamReader $wemLength $v1Offset
    Assert-ZeroPadding $streamReader ($v1Offset + $v1Length) $v2Offset
    $audio = Read-WemHeader $streamReader $wemLength
    $null = Read-BinkHeader $streamReader $v1Offset $v1Length 'video1'
    $intro = Read-BinkHeader $streamReader $v2Offset $v2Length 'video2'
    if ($intro.Flags -eq 0x08040012) {
        if (!$BinkDll) { throw 'Extended video2 requires -BinkDll for full decoding.' }
        Assert-RadExtendedHeader -Stream $streamReader.BaseStream -Frames $intro.Frames -Offset $v2Offset -Length $v2Length
    } elseif ($intro.Flags -ne 0x40012) { throw ('Unsupported video2 flags 0x{0:X}.' -f $intro.Flags) }
    if (!$intro.Frames -or $intro.Frames -gt $intro.IndexCapacity) { throw 'video2 has an invalid frame count.' }
    if (!$intro.Width -or !$intro.Height -or !$intro.Rate -or !$intro.Divisor) { throw 'video2 has invalid dimensions or frame rate.' }

    $culture = [Globalization.CultureInfo]::InvariantCulture
    $audioSeconds = 'unknown'
    $audioSamples = 'unknown'
    if ($null -ne $audio.Samples) {
        $audioSamples = $audio.Samples
        $audioSeconds = ([double]$audio.Samples / $audio.SampleRate).ToString('0.000', $culture)
    }
    $rate = [double]$intro.Rate / $intro.Divisor
    $videoSeconds = ([double]$intro.Frames / $rate).ToString('0.000', $culture)
    'WEM RIFF/WAVE offset=0 bytes={0} format=0x{1:X4} channels={2} sampleRate={3} samples={4} seconds={5}' -f `
        $wemLength, $audio.Code, $audio.Channels, $audio.SampleRate, $audioSamples, $audioSeconds
    "video1 KB2n offset=$v1Offset bytes=$v1Length"
    'video2 KB2n offset={0} bytes={1} flags=0x{9:X} width={2} height={3} frames={4} fps={5} ({6}/{7}) seconds={8}' -f `
        $v2Offset, $v2Length, $intro.Width, $intro.Height, $intro.Frames, $rate.ToString('0.000', $culture),
        $intro.Rate, $intro.Divisor, $videoSeconds, $intro.Flags
    if ($BinkDll) { Confirm-Video2Decode $streamReader.BaseStream $v2Offset $v2Length $intro.Frames $BinkDll }
    else { 'video2 decode: skipped (pass -BinkDll to verify every frame)' }
} finally {
    if ($streamReader) { $streamReader.Dispose() }
    $patchReader.Dispose()
}
