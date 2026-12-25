#Requires -Version 5.1
# Optional local integration. Uses installed RAD and FFmpeg, a short video,
# and caller-owned fixtures. No generated data goes into the project or game.
param(
    [Parameter(Mandatory=$true)][string]$Video,
    [Parameter(Mandatory=$true)][string]$Wem,
    [Parameter(Mandatory=$true)][string]$Notice,
    [Parameter(Mandatory=$true)][string]$BinkDll
)
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot -Parent
$base=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$root=Join-Path $base ('hd2-output-' + [guid]::NewGuid().ToString('N'))
$jobs=@()
function Start-Fixture([string]$Name,[string]$Options) {
    $arguments='-NoProfile -ExecutionPolicy Bypass -File "{0}\build-mod.ps1" -Video "{0}\intro.mp4" -Wem "{0}\audio.wem" -GameDir "{0}\game" {1}' -f $root,$Options
    $p=New-Object Diagnostics.Process
    $p.StartInfo.FileName='powershell.exe'
    $p.StartInfo.Arguments=$arguments
    $p.StartInfo.UseShellExecute=$false
    $p.StartInfo.CreateNoWindow=$true
    $p.StartInfo.WorkingDirectory=$root
    $p.StartInfo.RedirectStandardInput=$true
    $p.StartInfo.RedirectStandardOutput=$true
    $p.StartInfo.RedirectStandardError=$true
    [void]$p.Start()
    $script:jobs += $p
    $p.StandardInput.Close()
    return [pscustomobject]@{ Child=$p; Output=$p.StandardOutput.ReadToEndAsync(); Err=$p.StandardError.ReadToEndAsync() }
}
function Wait-Fixture($Run,[string]$Name,[int]$Expected=0) {
    if (!$Run.Child.WaitForExit(180000)) { throw "$Name timed out" }
    $log=$Run.Output.Result
    if ($Run.Child.ExitCode -ne $Expected -or ($Expected -eq 0 -and $log -notmatch 'HD2_DECODE_OK')) {
        throw "$Name failed (exit $($Run.Child.ExitCode)): $log $($Run.Err.Result)"
    }
    if ($Name -in 'first','second' -and $log -notmatch 'HD2_CACHE\|L2\|HIT') { throw 'Expected a warm build' }
}
try {
    [void][IO.Directory]::CreateDirectory($root)
    foreach ($f in 'build-mod.ps1','assets\9ba626afa44a3aa3.patch_0','src\make-final-patch2.py',
        'tools\encode.ps1','tools\cache-control.ps1','tools\scripts\cache.ps1','tools\scripts\media.ps1',
        'tools\scripts\encoder.ps1','tools\scripts\python-runtime.ps1','tools\binktest\binktest.exe') {
        $dest=Join-Path $root $f
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
        [IO.File]::Copy((Join-Path $repo $f),$dest)
    }
    [void][IO.Directory]::CreateDirectory("$root\game\bin")
    [void][IO.Directory]::CreateDirectory("$root\output")
    Copy-Item -LiteralPath $Video -Destination "$root\intro.mp4"
    Copy-Item -LiteralPath $Wem -Destination "$root\audio.wem"
    Copy-Item -LiteralPath $BinkDll -Destination "$root\game\bin\bink2w64.dll"
    Copy-Item -LiteralPath $Notice -Destination "$root\assets\83cc35d311ee2648.stream"
    [IO.File]::WriteAllText("$root\output\intro.zip",'existing zip')
    Wait-Fixture (Start-Fixture 'warmup' ('-Out "{0}\reference"' -f $root)) 'warmup'
    $a=Start-Fixture 'first' '-Zip'
    $b=Start-Fixture 'second' '-Zip'
    Wait-Fixture $a 'first'
    Wait-Fixture $b 'second'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    foreach ($i in 2,3) {
        $target="$root\output\intro-$i"
        foreach ($suffix in '', '.stream') {
            $filename='9ba626afa44a3aa3.patch_0'+$suffix
            if ((Get-FileHash -LiteralPath "$target\$filename").Hash -ne
                (Get-FileHash -LiteralPath "$root\reference\$filename").Hash) { throw 'Output mismatch' }
        }
        $zip=[IO.Compression.ZipFile]::OpenRead("$target.zip")
        try { if ($zip.Entries.Count -ne 2) { throw 'Unexpected ZIP contents' } } finally { $zip.Dispose() }
    }
    Wait-Fixture (Start-Fixture 'collision' ('-Out "{0}\output\intro" -Zip' -f $root)) 'collision' 1
    if ([IO.File]::ReadAllText("$root\output\intro.zip") -cne 'existing zip' -or
        (Test-Path -LiteralPath "$root\output\intro")) { throw 'Existing ZIP was not protected' }
    Write-Host 'Concurrent warm builds, verified output pairs and old ZIP protection passed.'
} finally {
    foreach ($p in $jobs) {
        if (!$p.HasExited) { [void]$p.WaitForExit(180000) }
        if (!$p.HasExited) { throw "Test worker still active. Keep $root until it exits." }
        $p.Dispose()
    }
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -ne $base) { throw 'Unsafe cleanup path' }
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root,$true) }
}
