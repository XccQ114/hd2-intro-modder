# SPDX-License-Identifier: CC-BY-NC-4.0
param(
    [Parameter(Mandatory = $true)][string]$Sample,
    [Parameter(Mandatory = $true)][string]$BinkDll
)

$ErrorActionPreference = 'Stop'
$exe = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\binktest\binktest.exe'
$testDir = Join-Path ([IO.Path]::GetTempPath()) ('hd2_binktest_' + [Guid]::NewGuid().ToString('N'))
$testExe = Join-Path $testDir 'binktest.exe'
$testDll = Join-Path $testDir 'bink2w64.dll'
$unicodeName = [string][char]0x6D4B + [char]0x8BD5 + ' [clip].bk2'
$goodFile = Join-Path $testDir $unicodeName
$badFile = Join-Path $testDir 'invalid.bk2'

function Assert-BinkResult {
    param([string]$Case, [int]$ExitCode, [string]$ExpectedOutput, [string[]]$Arguments = @())

    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $output = @(& $testExe @Arguments 2>&1 | ForEach-Object { $_.ToString() })
    $actualExit = $LASTEXITCODE
    if ($actualExit -ne $ExitCode -or -not ($output -match $ExpectedOutput) -or
        ($ExitCode -ne 0 -and ($output -match '^HD2_DECODE_OK '))) {
        throw "$Case failed (exit $actualExit, expected $ExitCode). $($output -join ' ')"
    }
    Write-Output "PASS $Case"
}

[IO.Directory]::CreateDirectory($testDir) | Out-Null
try {
    Copy-Item -LiteralPath $exe -Destination $testExe
    Copy-Item -LiteralPath $BinkDll -Destination $testDll
    Copy-Item -LiteralPath $Sample -Destination $goodFile

    $inputStream = [IO.File]::OpenRead($goodFile)
    try {
        $header = New-Object byte[] 12
        if ($inputStream.Read($header, 0, $header.Length) -ne $header.Length -or
            [Text.Encoding]::ASCII.GetString($header, 0, 4) -ne 'KB2n') {
            throw 'Provide a valid, standalone KB2n sample.'
        }
        $total = [BitConverter]::ToUInt32($header, 8)
    } finally {
        $inputStream.Dispose()
    }

    Assert-BinkResult 'all frames and Unicode filename' 0 "^HD2_DECODE_OK frames=$total total=$total$" @($goodFile)
    Assert-BinkResult 'explicit frame limit' 0 "^HD2_DECODE_OK frames=1 total=$total$" @($goodFile, '1')
    Assert-BinkResult 'limit beyond the final frame' 0 "^HD2_DECODE_OK frames=$total total=$total$" @($goodFile, '2147483647')
    Assert-BinkResult 'no arguments' 2 '^Usage:'
    Assert-BinkResult 'invalid limit' 2 '^Usage:' @($goodFile, 'zero')
    Assert-BinkResult 'missing input' 1 '^HD2_DECODE_ERROR ' @((Join-Path $testDir 'missing.bk2'))

    Copy-Item -LiteralPath $goodFile -Destination $badFile
    $bad = [IO.File]::OpenWrite($badFile)
    try {
        $bad.SetLength($bad.Length - 1)
    } finally {
        $bad.Dispose()
    }
    Assert-BinkResult 'truncated input' 1 'file size does not match' @($badFile)

    Copy-Item -LiteralPath $goodFile -Destination $badFile -Force
    $bad = [IO.File]::OpenWrite($badFile)
    try {
        $bad.Position = 8
        $zero = [BitConverter]::GetBytes([uint32]0)
        $bad.Write($zero, 0, $zero.Length)
    } finally {
        $bad.Dispose()
    }
    Assert-BinkResult 'zero frame count' 1 'Invalid Bink frame count' @($badFile)

    Copy-Item -LiteralPath $goodFile -Destination $badFile -Force
    $bad = [IO.File]::OpenWrite($badFile)
    try {
        $magic = [Text.Encoding]::ASCII.GetBytes('KB2z')
        $bad.Write($magic, 0, $magic.Length)
    } finally {
        $bad.Dispose()
    }
    Assert-BinkResult 'native open failure' 1 'BinkOpen failed' @($badFile)
} finally {
    foreach ($file in $testExe, $testDll, $goodFile, $badFile) {
        [IO.File]::Delete($file)
    }
    [IO.Directory]::Delete($testDir)
}
