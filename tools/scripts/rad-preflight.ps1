# SPDX-License-Identifier: CC-BY-NC-4.0
# Dot-source after encoder.ps1 and cache.ps1. No user's media enters the probe.
function Format-RadPreflightFlags([uint32]$Flags) {
    if ($Flags -eq 0x40012) { return '0x40012' } # Keep the original V1 spelling.
    if ($Flags -eq 0x08040012) { return '0x08040012' }
    throw 'Unknown RAD preflight flags.'
}

function Get-RadPreflightEntry($Encoder, $Ffmpeg, $EncodeScript, $Verifier, $Decoder, $CacheDir,
    $Compatibility=(Get-RadCompatibility $Encoder)) {
    $flagsText = Format-RadPreflightFlags $Compatibility.ExpectedFlags
    # Include the probe itself (sample settings, frame count and validation rules).
    # Only the digest is persisted. This single marker is independent of L1/L2.
    $entry = New-VideoCacheEntry $CacheDir 'rad' ([ordered]@{
        Encoder=$Encoder; Command='bink2c'; Switch=$RadSwitch
        ProbeSHA256=(Get-ContentHash $PSCommandPath); Flags=$flagsText
        HeaderCheckSHA256=(Get-ContentHash (Join-Path $PSScriptRoot 'encoder.ps1'))
        WrapperSHA256=(Get-ContentHash $EncodeScript)
        Ffmpeg=(Get-ToolIdentity $Ffmpeg)
        Decoder=(Get-ToolIdentity $Decoder); Verifier=(Get-ToolIdentity $Verifier)
    })
    return [pscustomobject]@{
        Path=(Join-Path $CacheDir 'rad-preflight-v1.ok')
        Record="HD2_RAD_PREFLIGHT_V1|$($entry.Key)|KB2n|$flagsText|DECODED|3"
    }
}

function Test-RadPreflightRecord($Entry) {
    try {
        $file = Get-Item -LiteralPath $Entry.Path -Force -ErrorAction Stop
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $file.Length -ne $Entry.Record.Length) { return $false }
        return $Entry.Record.Equals([Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($file.FullName)))
    } catch { return $false }
}

# Optional read-only diagnostic. A missing tool cannot substantiate a pass.
function Test-RadPreflightCache($Encoder, $Ffmpeg, $EncodeScript, $Verifier, $Decoder, $CacheDir) {
    if (!$Decoder -or !$CacheDir) { return $false }
    try {
        if ((Get-ContentHash $Encoder.Path) -cne $Encoder.SHA256) { return $false }
        $entry = Get-RadPreflightEntry $Encoder $Ffmpeg $EncodeScript $Verifier $Decoder $CacheDir
        return Test-RadPreflightRecord $entry
    } catch { return $false }
}

function Save-RadPreflightRecord($Entry) {
    $temp = $Entry.Path + '.' + [guid]::NewGuid().ToString('N')
    try {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Entry.Path))
        [IO.File]::WriteAllText($temp, $Entry.Record, [Text.Encoding]::ASCII)
        if ([IO.File]::Exists($Entry.Path)) {
            if ([IO.File]::GetAttributes($Entry.Path) -band [IO.FileAttributes]::ReparsePoint) {
                throw 'redirected marker'
            }
            [IO.File]::Replace($temp, $Entry.Path, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $Entry.Path)
        }
    } catch {
        Write-Host "[preflight] marker write skipped: $($_.Exception.Message)" -ForegroundColor Yellow
    } finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
    }
}

# Arguments are fixed switches and generated file paths, never shell commands.
function Invoke-RadProbeTool([string]$Exe, [string]$Arguments, [int]$TimeoutMs = 60000) {
    $process = [Diagnostics.Process]::new()
    try {
        $process.StartInfo.FileName = $Exe
        $process.StartInfo.Arguments = $Arguments
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardOutput = $true
        if (!$process.Start()) { throw 'Cannot start preflight tool.' }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        if (!$process.WaitForExit($TimeoutMs)) {
            if (!$process.HasExited) { $process.Kill() }
            [void]$process.WaitForExit(5000)
            throw "Preflight timed out waiting for $([IO.Path]::GetFileName($Exe))."
        }
        if (!$stdout.Wait(5000)) { throw 'Preflight output timed out.' }
        return @{ Code=$process.ExitCode; Lines=($stdout.Result -split '\r?\n') }
    } finally { $process.Dispose() }
}

function Invoke-RadPreflight($Encoder, [string]$Ffmpeg, [string]$EncodeScript, [string]$Verifier,
    [string]$Decoder, [string]$CacheDir, [switch]$ForceRebuild, [switch]$NoCache, [switch]$AllowMissingDecoder) {
    $ErrorActionPreference = 'Stop'
    $entry = $null
    $work = $null
    $locks = [Collections.Generic.List[IO.FileStream]]::new()
    try {
        $compatibility = Get-RadCompatibility $Encoder
        $extended = $compatibility.Status -ceq 'EXTENDED'
        $flagsText = Format-RadPreflightFlags $compatibility.ExpectedFlags
        if (!$Decoder -and ($extended -or !$AllowMissingDecoder)) {
            throw 'Missing game decoder. Supply -GameDir. Extended RAD output requires full decoding even with -Wem.'
        }
        # Hold the exact tools used for this decision until verification and publication finish.
        $tools = @($Encoder.Path, $EncodeScript, $Ffmpeg)
        if ($Decoder) { $tools += @($Verifier, $Decoder) }
        foreach ($tool in $tools) { $locks.Add([IO.File]::OpenRead($tool)) }
        if (![IO.Path]::IsPathRooted($Encoder.Path) -or (Get-ContentHash $Encoder.Path) -cne $Encoder.SHA256) {
            throw 'RAD encoder changed since the dependency check. Retry the build.'
        }
        if ($CacheDir -and !$NoCache -and $Decoder) {
            $entry = Get-RadPreflightEntry $Encoder $Ffmpeg $EncodeScript $Verifier $Decoder $CacheDir $compatibility
            if (Test-RadPreflightRecord $entry) {
                if (!$ForceRebuild) {
                    Write-Host 'HD2_PREFLIGHT|RAD|HIT'
                    return
                }
                # A failed forced retry must not leave a stale pass for this environment.
                [IO.File]::Delete($entry.Path)
            }
        }

        Write-Host 'HD2_PREFLIGHT|RAD|RUN'
        Write-Host "[preflight] RAD bink2c $RadSwitch, three test frames, encoder SHA256=$($Encoder.SHA256)"
        $path = Join-Path ([IO.Path]::GetTempPath()) ('hd2_rad_' + [guid]::NewGuid().ToString('N'))
        $work = (New-Item -ItemType Directory -Path $path).FullName
        $video = Join-Path $work 'probe.mp4'
        $bk2 = Join-Path $work 'probe.bk2'
        $sampleArgs = '-hide_banner -loglevel error -nostdin -f lavfi -i testsrc2=size=1280x720:rate=30 -frames:v 3 -an -c:v libx264 -pix_fmt yuv420p -preset ultrafast "{0}"' -f $video
        $sample = Invoke-RadProbeTool $Ffmpeg $sampleArgs
        if ($sample.Code -ne 0 -or ![IO.File]::Exists($video) -or !(Get-Item -LiteralPath $video).Length) {
            throw 'FFmpeg failed to create the three-frame test video.'
        }
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File $EncodeScript -Video $video -Output $bk2 -EncoderPath $Encoder.Path -ExpectedSHA256 $Encoder.SHA256 -Preflight |
            ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0 -or ![IO.File]::Exists($bk2)) {
            throw 'RAD test encode failed. Close other RAD instances and check the encoder installation.'
        }
        $stream = [IO.File]::OpenRead($bk2)
        $locks.Add($stream)
        $header = New-Object byte[] 0x50
        if ($stream.Read($header, 0, $header.Length) -ne $header.Length) { throw 'Short Bink test header.' }
        $magic = [Text.Encoding]::ASCII.GetString($header, 0, 4)
        $flags = [BitConverter]::ToUInt32($header, 0x24)
        $frames = [BitConverter]::ToUInt32($header, 8)
        if (!$magic.Equals('KB2n') -or $flags -ne $compatibility.ExpectedFlags -or $frames -ne 3) {
            throw "Incompatible RAD output ($magic, flags=0x$($flags.ToString('X8')), frames=$frames). Expected KB2n, $flagsText and 3 frames. Use a tested RAD 2025.05 or 2026.06 build."
        }
        if ($extended) { Assert-RadExtendedHeader -Stream $stream -Frames $frames }
        if (!$Decoder) {
            Write-Host 'HD2_PREFLIGHT|RAD|HEADER_ONLY'
            Write-Host '[preflight] -Wem without the game decoder. Header only, no verification marker saved.' -ForegroundColor Yellow
            return
        }

        $testExe = Join-Path $work 'binktest.exe'
        [IO.File]::Copy($Verifier, $testExe)
        [IO.File]::Copy($Decoder, (Join-Path $work 'bink2w64.dll'))
        $result = Invoke-RadProbeTool $testExe ('"{0}"' -f $bk2)
        if (!(Test-RadDecodeProof $result.Lines $frames $result.Code)) {
            throw "Full-frame decode failed or incomplete (exit $($result.Code)). Check binktest.exe and the game decoder."
        }
        if ($entry) { Save-RadPreflightRecord $entry }
        Write-Host "[preflight] KB2n, flags=$flagsText, 3/3 frames decoded."
        Write-Host 'HD2_PREFLIGHT|RAD|PASS'
    } catch {
        Write-Host 'HD2_PREFLIGHT|RAD|FAIL'
        throw "RAD preflight failed: $($_.Exception.Message)"
    } finally {
        foreach ($lock in $locks) { $lock.Dispose() }
        if ($work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
