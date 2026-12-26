#Requires -Version 5.1
# Offline fixtures exercise the real subprocess boundary without RAD, FFmpeg or a game.
$ErrorActionPreference = 'Stop'
$tools = Join-Path (Split-Path $PSScriptRoot -Parent) 'tools'
. (Join-Path $tools 'scripts\encoder.ps1')
. (Join-Path $tools 'scripts\cache.ps1')
. (Join-Path $tools 'scripts\rad-preflight.ps1')

$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$root = Join-Path $base ('hd2_rad_test ' + [char]0x6d4b + [guid]::NewGuid().ToString('N'))
$marker = Join-Path $root 'cache\rad-preflight-v1.ok'
function Assert-Run([string]$Expected, [hashtable]$Options=@{}, [string]$ErrorText='') {
    $failure = ''
    $log = [Collections.Generic.List[string]]::new()
    try {
        Invoke-RadPreflight @params @Options 6>&1 | ForEach-Object { $log.Add($_.ToString()) }
    } catch { $failure = $_.Exception.Message }
    $events = @($log | Where-Object { $_ -clike 'HD2_PREFLIGHT|RAD|*' } | ForEach-Object { $_.Split('|')[-1] })
    if (($events -join ',') -cne $Expected -or ($ErrorText -and $failure -notmatch $ErrorText) -or
        (!$ErrorText -and $failure)) { throw "Expected $Expected $ErrorText. Got $log $failure" }
    Write-Host "PASS $Expected $ErrorText"
}
function Assert-Miss {
    if (Test-RadPreflightCache @params) { throw 'Unexpected preflight cache hit' }
}
try {
    [void][IO.Directory]::CreateDirectory($root)
    $params = @{
        Ffmpeg="$root\fixture.exe"; EncodeScript="$root\encode.ps1"; Verifier="$root\verify.exe"
        Decoder="$root\decoder.dll"; CacheDir="$root\cache"
    }
    [IO.File]::WriteAllText("$root\rad.exe", 'local fixture')
    [IO.File]::WriteAllText($params.Decoder, 'local decoder')
    $params.Encoder = Get-ToolIdentity "$root\rad.exe"
    # One fixture executable plays either native role based on its arguments.
    [IO.File]::WriteAllText("$root\fixture.cs", @'
using System;
using System.IO;
class TestNative {
    static int Main(string[] args) {
        if (args.Length == 1 && args[0] == "wait") { System.Threading.Thread.Sleep(20000); return 0; }
        if (args.Length > 1) {
            if (File.Exists(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "ffmpeg-fail"))) return 3;
            File.WriteAllText(args[args.Length-1], "video");
            return 0;
        }
        byte mode = File.ReadAllBytes(args[0])[60];
        if (!File.Exists(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "bink2w64.dll"))) return 4;
        Console.WriteLine("HD2_DECODE_OK frames=" + (mode == 1 ? 2 : 3) + " total=3");
        return mode == 2 ? 1 : 0;
    }
}
'@)
    $compiler = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $compiler /nologo "/out:$($params.Ffmpeg)" "$root\fixture.cs"
    if ($LASTEXITCODE) { throw 'Native test fixture compilation failed' }
    [IO.File]::Copy($params.Ffmpeg, $params.Verifier)
    try { Invoke-RadProbeTool $params.Ffmpeg 'wait' 250; throw 'Timeout missed' }
    catch { if ($_.Exception.Message -notmatch 'timed out') { throw } }
    Write-Host 'PASS bounded preflight child'
    [IO.File]::WriteAllText($params.EncodeScript, @'
param($Video, $Output, $EncoderPath, $ExpectedSHA256, [switch]$Preflight)
$ErrorActionPreference='Stop'
if (!$Preflight -or $EncoderPath -cne "$PSScriptRoot\rad.exe" -or
    (Get-FileHash -LiteralPath $EncoderPath).Hash -ne $ExpectedSHA256 -or
    [IO.File]::ReadAllText($Video) -ne 'video') { exit 5 }
$mode = [IO.File]::ReadAllText("$PSScriptRoot\mode")
$header = New-Object byte[] 80
[Text.Encoding]::ASCII.GetBytes('KB2n').CopyTo($header,0)
[BitConverter]::GetBytes(0x40012).CopyTo($header,36)
$header[8] = 3
switch ($mode) {
    'short' { $header = New-Object byte[] 40 }
    'magic' { $header[3] = 78 }
    'flags' { $header[39] = 8 }
    'zero' { $header[8] = 0 }
    'partial' { $header[60] = 1 }
    'exit' { $header[60] = 2 }
    'encode' { exit 3 }
}
[IO.File]::WriteAllBytes($Output,$header)
'@)
    [IO.File]::WriteAllText("$root\mode",'ok')
    Assert-Run 'RUN,PASS'
    Assert-Run 'HIT'
    $valid = [IO.File]::ReadAllText($marker)
    Assert-Run 'RUN,PASS' @{NoCache=$true}
    [IO.File]::WriteAllText($marker, 'damaged')
    Assert-Run 'RUN,PASS' @{NoCache=$true}
    if ([IO.File]::ReadAllText($marker) -cne 'damaged') { throw '-NoCache wrote a marker' }
    Assert-Run 'RUN,PASS'
    if ([IO.File]::ReadAllText($marker) -cne $valid) { throw 'Cache not repaired' }
    Assert-Run 'RUN,PASS' @{ForceRebuild=$true}
    $savedSwitch=$RadSwitch
    $RadSwitch='/Vinvalid'
    Assert-Miss
    $RadSwitch=$savedSwitch
    foreach ($key in 'Verifier','Decoder','Ffmpeg','EncodeScript') {
        $orig = $params[$key]
        [IO.File]::AppendAllText($orig, 'different')
        Assert-Miss
        $f = [IO.File]::OpenWrite($orig)
        try { $f.SetLength($f.Length-9) } finally { $f.Dispose() }
    }
    [IO.File]::Copy("$root\rad.exe","$root\second.exe")
    $params.Encoder = Get-ToolIdentity "$root\second.exe"
    Assert-Miss
    $params.Encoder = Get-ToolIdentity "$root\rad.exe"
    [IO.File]::AppendAllText("$root\rad.exe",'!')
    Assert-Miss
    Assert-Run 'FAIL' @{} 'encoder changed'
    $params.Encoder = Get-ToolIdentity "$root\rad.exe"
    Assert-Miss
    Assert-Run 'RUN,PASS'
    foreach ($case in @(
        @('short','Short Bink'), @('magic','KB2N'), @('flags','08040012'), @('zero','frames=0'),
        @('partial','decode failed'), @('exit','decode failed'), @('encode','test encode failed')
    )) {
        [IO.File]::WriteAllText("$root\mode",$case[0])
        Assert-Run 'RUN,FAIL' @{ForceRebuild=$true} $case[1]
        if ([IO.File]::Exists($marker)) { throw "Cached failed $($case[0])" }
    }
    [IO.File]::WriteAllText("$root\ffmpeg-fail",'1')
    Assert-Run 'RUN,FAIL' @{} 'FFmpeg failed'
    [IO.File]::Delete("$root\ffmpeg-fail")
    $params.Decoder=$null
    Assert-Run 'FAIL' @{} 'Missing game decoder'
    [IO.File]::WriteAllText("$root\mode",'flags')
    Assert-Run 'RUN,FAIL' @{AllowMissingDecoder=$true} '08040012'
    [IO.File]::WriteAllText("$root\mode",'ok')
    Assert-Run 'RUN,HEADER_ONLY' @{AllowMissingDecoder=$true}
    $params.Decoder="$root\decoder.dll"
    $params.CacheDir=$null
    Assert-Run 'RUN,PASS'
    if ([IO.File]::Exists($marker)) { throw 'Unexpected cache write' }
    Write-Host 'PASS RAD preflight regression'
} finally {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -ne $base) { throw 'Unsafe cleanup path' }
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root,$true) }
}
