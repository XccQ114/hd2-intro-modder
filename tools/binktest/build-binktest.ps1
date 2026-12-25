# SPDX-License-Identifier: CC-BY-NC-4.0
param([switch]$AudioOnly)

$ErrorActionPreference = 'Stop'

$compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
    throw 'The 64-bit .NET Framework C# compiler is required to build binktest.exe.'
}

$targets = @(@{ Source = 'BinkExtractAudio.cs'; Output = 'BinkExtractAudio.exe' })
if (-not $AudioOnly) {
    $targets += @{ Source = 'BinkTest.cs'; Output = 'binktest.exe' }
}

foreach ($target in $targets) {
    $source = Join-Path $PSScriptRoot $target.Source
    $output = Join-Path $PSScriptRoot $target.Output
    & $compiler /nologo /target:exe /platform:x64 /optimize+ "/out:$output" $source
    if ($LASTEXITCODE -ne 0) {
        throw "$($target.Output) compilation failed (exit $LASTEXITCODE)."
    }
}
