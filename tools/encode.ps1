# SPDX-License-Identifier: CC-BY-NC-4.0
# encode.ps1 - radvideo64 encode wrapper (handles non-ASCII paths + waits for the GUI encoder to finish)
# Usage: powershell -ExecutionPolicy Bypass -File encode.ps1 -Video <source.mp4> [-Output <out.bk2>]
#   Track this run's own RAD process. Wait for the final file to stabilize before cleanup.
param(
    [Parameter(Mandatory=$true)][string]$Video,
    [string]$Output = "",
    [string]$EncoderPath,
    [string]$ExpectedSHA256,
    [long]$EstimatedBk2Bytes = 0,
    [switch]$Preflight
)

$ErrorActionPreference = 'Stop'

# ---- locate package root (this file lives in <package>\tools\) ----
$root = Split-Path -Parent $PSScriptRoot

. (Join-Path $PSScriptRoot 'scripts\encoder.ps1')
if (-not $EncoderPath) { $EncoderPath = Find-Radvideo64Path $root }
if (-not $EncoderPath) {
    Write-Host "[ERROR] radvideo64.exe not found. Install RAD Video Tools, or drop radvideo64.exe into: $root" -ForegroundColor Red
    exit 1
}
# ---- check input ----
if (-not (Test-Path -LiteralPath $Video)) {
    Write-Host ("[ERROR] input not found: " + $Video) -ForegroundColor Red
    exit 1
}
$inputFull = (Resolve-Path -LiteralPath $Video).Path

# Which encoder build produced the file matters: the flags word (/V6344 -> 0x40012 on the
# verified builds) is written by bink2c itself, so a "wrong flags" report is only actionable
# when the encoder identity comes with it. Print path + file version up front - after the
# input check, so a wrong path never shows "[OK]" before the error.
$identity = Get-ToolIdentity $EncoderPath
if ($ExpectedSHA256 -and $ExpectedSHA256 -ne $identity.SHA256) {
    throw 'RAD encoder changed since the dependency check. Retry the build.'
}
$rvPath = $identity.Path
Write-Host "[OK] encoder: $rvPath  (v$(Format-EncoderIdentity $identity))"

# ---- output path ----
if (-not $Output) {
    $Output = [System.IO.Path]::ChangeExtension($inputFull, '.bk2')
}
$outputFull = $Output
if (-not [System.IO.Path]::IsPathRooted($outputFull)) {
    $outputFull = Join-Path (Get-Location).Path $outputFull
}

# ---- ASCII check ----
function Test-Ascii([string]$s) {
    foreach ($ch in $s.ToCharArray()) { if ([int]$ch -gt 127) { return $false } }
    return $true
}

# ---- wait for the GUI encoder to finish ----
# radvideo64 (bink2c) writes the output as "<out>.tmp" FIRST, then renames it to the
# final "<out>" when compression completes (observed: 4K/120fps source wrote
# video.bk2.tmp at ~9 MB/min). So:
#   - .tmp exists and grows  -> encoding in progress, keep waiting (never kill yet)
#   - final file exists + ~6s stable -> done
# Timeout raised to 2h: large sources (4K/120fps) legitimately take 60-90 min.
function Wait-Bk2([string]$path, [System.Diagnostics.Process]$Encoder, [int]$timeoutSec = 7200) {
    $tmpPath = $path + '.tmp'
    $elapsed = 0
    $lastSize = -1
    $stable = 0
    $lastReport = -1
    while ($elapsed -lt $timeoutSec) {
        $exists = Test-Path -LiteralPath $path
        $size = if ($exists) { (Get-Item -LiteralPath $path).Length } else { 0 }
        $tmpExists = Test-Path -LiteralPath $tmpPath
        $tmpSize = if ($tmpExists) { (Get-Item -LiteralPath $tmpPath).Length } else { 0 }
        $procAlive = -not $Encoder.HasExited
        if ($exists -and $size -gt 0) {
            if ($size -eq $lastSize) {
                $stable++
                if ($stable -ge 3) { return $true }   # stable ~6s = done
            } else {
                $stable = 0
                $lastSize = $size
            }
        } else {
            $stable = 0
            $lastSize = -1
        }
        # progress hint: .tmp still growing = still encoding (report every 60s so
        # the user knows it is working, not hung)
        if ($tmpExists -and $tmpSize -gt 0 -and ($elapsed - $lastReport -ge 60)) {
            Write-Host ("  ... encoding in progress: temp {0:N1} MB, {1}s elapsed (large sources may take a while)" -f ($tmpSize / 1MB), $elapsed) -ForegroundColor DarkGray
            $lastReport = $elapsed
        }
        if (-not $procAlive -and $elapsed -gt 15) {
            if ($exists -and $size -gt 0) { return $true }
            return $false
        }
        Start-Sleep -Seconds 2
        $elapsed += 2
    }
    return $false
}

$needInputCopy = -not (Test-Ascii $inputFull)
$needOutputCopy = -not (Test-Ascii $outputFull)
$needTranscode = $needInputCopy -or $needOutputCopy

# ASCII-only work dir: radvideo64 hangs on non-ASCII paths, and %TEMP% itself carries the
# user name, which is not ASCII on every machine - so fall back to the system drive.
function Get-AsciiWorkDir {
    foreach ($c in @((Join-Path $env:TEMP 'hd2_encode_tmp'), (Join-Path $env:SystemDrive 'hd2_encode_tmp'))) {
        if (Test-Ascii $c) { return $c }
    }
    return (Join-Path $env:SystemDrive 'hd2_encode_tmp')
}

# Hold one encoder slot for this Windows session and clean up only the process we started.
function Invoke-RadEncode([string]$Source, [string]$Target) {
    $mutex = New-Object System.Threading.Mutex($false, 'Local\HD2IntroModder_RAD')
    $owned = $false
    $encoder = $null
    try {
        try { $owned = $mutex.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'Another build is using the RAD encoder. Retry when it finishes.' }
        if (Get-Process -Name radvideo64 -ErrorAction SilentlyContinue) {
            throw 'RAD Video Tools is already running. Close it or wait for the current encode before retrying.'
        }
        # Never accept stale output after a failed overwrite, or delete the input itself.
        foreach ($stale in @($outputFull, ($outputFull + '.tmp'))) {
            if ([IO.Path]::GetFullPath($stale) -eq $inputFull) { throw 'Output would overwrite the source.' }
        }
        foreach ($stale in @($outputFull, ($outputFull + '.tmp'))) {
            if (Test-Path -LiteralPath $stale -PathType Leaf) { Remove-Item -LiteralPath $stale -Force }
        }
        $argsLine = 'bink2c "{0}" "{1}" {2}' -f $Source, $Target, $RadSwitch
        $encoder = Start-Process -FilePath $rvPath -ArgumentList $argsLine -WindowStyle Hidden -PassThru
        # Bound failed smoke tests without changing the long-video timeout.
        if ($Preflight) { return Wait-Bk2 $Target $encoder 60 }
        return Wait-Bk2 $Target $encoder
    } finally {
        if ($encoder) {
            try {
                if (-not $encoder.HasExited) {
                    $encoder.Kill()
                    [void]$encoder.WaitForExit(3000)
                }
            } catch [System.InvalidOperationException] {
                # The GUI exited between HasExited and Kill.
            } finally { $encoder.Dispose() }
        }
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# ---- encode ----
$ok = $false
if (-not $needTranscode) {
    Write-Host "[OK] ASCII paths, encoding directly."
    Write-Host ("     in:  " + $inputFull)
    Write-Host ("     out: " + $outputFull)
    Write-Host "  calling radvideo64.exe..."
    # /V6344 = 200 (Bink 2 + Bink Audio 2) + 6144 (4 slices). Measured on this project:
    # dropping the switch writes 0x40010, which the game decodes into a crash; 3 slices
    # writes 0x40011 and 8 slices 0x40013 - only 4 slices gives the required 0x40012.
    $ok = Invoke-RadEncode $inputFull $outputFull
} else {
    Write-Host "[INFO] non-ASCII path detected, copying to ASCII temp dir first."
    $tmpDir = Get-AsciiWorkDir
    # The ASCII staging area may be on a third drive. Even an ASCII source
    # needs a full copy here when only the output path contains Unicode.
    . (Join-Path $PSScriptRoot 'scripts\disk-space.ps1')
    $copyBytes = (Get-Item -LiteralPath $inputFull).Length
    if ($EstimatedBk2Bytes -le 0) { $EstimatedBk2Bytes = $copyBytes }
    Assert-Hd2SpaceBudget PLAN (Get-Hd2VolumeSpace $tmpDir) ($copyBytes + $EstimatedBk2Bytes) $copyBytes
    if (-not (Test-Path -LiteralPath $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir | Out-Null }
    Write-Host ("     work dir: " + $tmpDir)
    $stamp = [guid]::NewGuid().ToString('N')
    $tmpIn  = Join-Path $tmpDir ("in_"  + $stamp + [System.IO.Path]::GetExtension($inputFull))
    $tmpOut = Join-Path $tmpDir ("out_" + $stamp + '.bk2')
    try {
        Copy-Item -LiteralPath $inputFull -Destination $tmpIn
        $ok = Invoke-RadEncode $tmpIn $tmpOut
        if ($ok) {
            $outDir = Split-Path $outputFull -Parent
            if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
            $encodedBytes = (Get-Item -LiteralPath $tmpOut).Length
            Assert-Hd2SpaceBudget PLAN (Get-Hd2VolumeSpace $outDir) $encodedBytes $encodedBytes
            Copy-Item -LiteralPath $tmpOut -Destination $outputFull -Force
        }
    } finally {
        Remove-Item -LiteralPath $tmpIn,$tmpOut,($tmpOut + '.tmp') -Force -ErrorAction SilentlyContinue
    }
}

# ---- result ----
if ($ok -and (Test-Path -LiteralPath $outputFull) -and ((Get-Item -LiteralPath $outputFull).Length -gt 0)) {
    Write-Host "===== encode done =====" -ForegroundColor Green
    Write-Host ("output: " + $outputFull + "  (" + (Get-Item -LiteralPath $outputFull).Length + " bytes)")
} else {
    Write-Host "[ERROR] encode failed." -ForegroundColor Red
    exit 1
}
