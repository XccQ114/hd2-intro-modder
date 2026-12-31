#Requires -Version 5.1
# Run against a trusted, clean local release candidate. Each run keeps a fresh copy.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Root,
    [Parameter(Mandatory)][string]$WorkDir,
    [string]$Version = '1.4.2.0'
)
$ErrorActionPreference = 'Stop'
$source = (Get-Item -LiteralPath $Root).FullName
$work = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)
foreach ($path in @($source,$work)) {
    if ($path -notmatch '^[A-Za-z]:\\' -or [IO.DriveInfo]::new($path.Substring(0,3)).DriveType -ne 'Fixed') {
        throw 'Use local fixed drives'
    }
    for ($parent = [IO.DirectoryInfo]::new($path); $parent; $parent = $parent.Parent) {
        if ($parent.Exists -and ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Unexpected link: $parent"
        }
    }
}
if ($work.TrimEnd('\').StartsWith($source.TrimEnd('\') + '\',[StringComparison]::OrdinalIgnoreCase) -or
    $work.TrimEnd('\') -eq $source.TrimEnd('\')) { throw 'WorkDir must be outside Root' }
function Copy-CleanTree($From,$To) {
    [void][IO.Directory]::CreateDirectory($To)
    foreach ($item in Get-ChildItem -Force -LiteralPath $From) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Unexpected link: $item" }
        if ($From -eq $source -and $item.Name -in '.git','config.json','deps','output','log','cache') {
            throw 'Use a clean release candidate'
        }
        $dest = Join-Path $To $item.Name
        if ($item.PSIsContainer) { Copy-CleanTree $item.FullName $dest }
        else { [IO.File]::Copy($item.FullName,$dest) }
    }
}
$run = Join-Path $work ([guid]::NewGuid().ToString('N'))
$copy = Join-Path $run 'clean candidate'
Copy-CleanTree $source $copy
Write-Host "Evidence: $run"
$exe = Get-Item -LiteralPath (Join-Path $copy 'hd2-intro-modder.exe')
if ($exe.VersionInfo.FileVersion -ne $Version -or $exe.VersionInfo.ProductVersion -ne $Version) {
    throw "Expected file and product version $Version"
}
$build = Join-Path $copy 'build-mod.ps1'
$deps = Join-Path $copy 'tools\deps.ps1'
$video = Join-Path $run 'sample.mp4'
$wem = Join-Path $run 'sample.wem'
$outDir = Join-Path $run 'existing output'
[void][IO.Directory]::CreateDirectory($outDir)
[IO.File]::WriteAllText((Join-Path $outDir 'keep.txt'),'keep')
[IO.File]::WriteAllText($video,'synthetic')
[IO.File]::WriteAllBytes($wem,[Convert]::FromBase64String('UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQIAAAAAAA=='))

# Replace only host probes and stop immediately after the real dependency gate.
# No actual game location, PATH executable, download, transcript or pipeline.
function Get-CimInstance {}
function Read-Host {}
function Start-Transcript {}
function Stop-Transcript {}
function Set-TestHook($File,$Marker,$Hook,[switch]$Cut) {
    $body = [IO.File]::ReadAllText($File)
    $index = $body.IndexOf($Marker,[StringComparison]::Ordinal)
    if ($index -lt 0 -or $index -ne $body.LastIndexOf($Marker,[StringComparison]::Ordinal)) {
        throw "Review changed gate: $Marker"
    }
    if ($Cut) { $body = $body.Substring(0,$index) }
    [IO.File]::WriteAllText($File,$body.Insert($index,$Hook + "`r`n"),[Text.Encoding]::UTF8)
}
Set-TestHook $build '# The stamp only means' 'Write-Host "GATE PASSED"; exit 0' -Cut
Set-TestHook $build '# ================= scan' @"
function Find-Radvideo64Path { if ('rad' -in `$present) { `$video } }
function Find-Python { if ('python' -in `$present) { 'synthetic-python.invalid' } }
function Find-Ffmpeg { if ('ffmpeg' -in `$present) { 'synthetic-ffmpeg.invalid' } }
function Find-Ffprobe { if ('ffprobe' -in `$present) { 'synthetic-ffprobe.invalid' } }
function Find-WwiseConsole { if ('wwise' -in `$present) { `$video } }
function Find-Hd2GameDir {}
function Find-BinkDll { if ('decoder' -in `$present) { 'synthetic-decoder.invalid' } }
"@
Set-TestHook $deps 'if ($Check) {' @"
function Find-Radvideo64Path {}
function Find-PythonPath {}
function Find-WwiseConsolePath {}
function Find-Hd2GameDirPath {}
function Find-FfmpegPath { if ('ffmpeg' -in `$present) { 'ffmpeg.exe' } }
function Find-FfprobePath { if ('ffprobe' -in `$present) { 'ffprobe.exe' } }
function Test-UrlReachable { throw 'Unexpected network request' }
function Invoke-DepFetch { throw 'Unexpected download' }
"@
function Get-Snapshot {
    foreach ($item in Get-ChildItem -LiteralPath $run -Force -Recurse | Sort-Object FullName) {
        $item.FullName
        if (!$item.PSIsContainer) { (Get-FileHash -LiteralPath $item.FullName).Hash }
    }
}
$before = Get-Snapshot
foreach ($pair in 'none','ffmpeg','ffprobe','ffmpeg ffprobe') {
    $present = $pair.Split(' ')
    $status = & $deps -Check | ConvertFrom-Json
    $lines = @(& $deps -Check -Lines 6>&1 | ForEach-Object { [string]$_ })
    if ($status.projectRoot -ne $copy -or $status.gameDir -or !$status.wproj -or
        ($status.deps.id -join ',') -ne 'radvideo64,python,ffmpeg,wwise,binkdll' -or
        $lines.Count -ne 6 -or $lines[0] -notlike 'CHECK|*') { throw "Bad checklist for $pair" }
    if ($lines[0] -notmatch '\|depsRoot64=([a-zA-Z0-9+/=]+)$' -or
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) -cne $status.depsRoot) {
        throw 'Dependency root did not round-trip'
    }
    foreach ($dep in $status.deps) {
        $expected = $dep.id -eq 'ffmpeg' -and $present.Count -eq 2
        $auto = $dep.id -in 'python','ffmpeg'
        $pattern = "^DEP\|id=$($dep.id)\|.*\|installed=$([int]$expected)\|auto=$([int]$auto)\|"
        $row = @($lines -match $pattern)
        if ($row.Count -ne 1 -or $row[0] -notmatch '\|path64=([^|]*)\|' -or
            [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) -cne $dep.path) {
            throw "Dependency path did not round-trip: $pair / $($dep.id)"
        }
        if ($dep.id -eq 'radvideo64') {
            if ($dep.radVersion -cne 'unknown' -or $dep.radStatus -cne 'UNTESTED' -or
                $row[0] -cnotmatch '\|radVersion=unknown\|radStatus=UNTESTED$') { throw 'Missing RAD identity not handled' }
        } elseif ($row[0] -match '\|rad(?:Version|Status)=') { throw 'RAD status on unrelated dependency' }
        if ($dep.installed -ne $expected -or $dep.auto -ne $auto) { throw "Mismatch: $pair / $($dep.id)" }
    }
}
if (Compare-Object $before (Get-Snapshot)) { throw 'Check wrote files' }
Write-Host 'PASS 4 JSON and line checklist pairs, no writes'
# Allow the log directory created on each invocation, but no additional writes.
[void][IO.Directory]::CreateDirectory((Join-Path $copy 'log'))
function Test-Gate($Name,$Present,$Audio,$Reasons) {
    $before = Get-Snapshot
    $text = (& $build -Video $video -Wem $Audio -Out $outDir 6>&1 | Out-String)
    $code = $LASTEXITCODE
    if (Compare-Object $before (Get-Snapshot)) { throw "$Name wrote files" }
    $actual = @([regex]::Matches($text,'(?m)^  - (.+)$') | ForEach-Object { $_.Groups[1].Value.Trim() })
    if ($text -match 'Unexpected error' -or $code -ne [int][bool]$Reasons -or
        ($Reasons -and $text -notmatch 'Blocked|invalid RIFF/WAVE') -or
        (!$Reasons -and $text -notmatch 'GATE PASSED')) { throw "$Name failed: $text" }
    if ($Reasons -eq 'invalid') {
        if ($text -notmatch 'invalid RIFF/WAVE') { throw "$Name accepted invalid audio" }
    } else {
        if ($actual.Count -ne @($Reasons).Count) { throw "$Name unexpected blockers: $text" }
        foreach ($reason in $Reasons) {
            if (!($actual -like "$reason*")) { throw "$Name missing $reason : $text" }
        }
    }
    $text | Set-Content -LiteralPath (Join-Path $run "$Name.txt") -Encoding UTF8
    Write-Host "PASS $Name"
}
$core = 'rad','python','ffmpeg','ffprobe'
$all = $core + 'wwise','decoder'
Test-Gate clean @() '' @('game decoder','built-in assets','radvideo64','python','audio not','ffmpeg/')
Test-Gate cleanWem @() $wem @('built-in assets','radvideo64','python','ffmpeg/')
Test-Gate invalidWem @() $video 'invalid'
Test-Gate missingWem @() (Join-Path $run 'absent.wem') 'invalid'
Test-Gate missingNotice $all '' @('built-in assets')
$notice = New-Object byte[] 80
[Text.Encoding]::ASCII.GetBytes('KB2n').CopyTo($notice,0)
$notice[4] = 72
$notice[8] = 1
[IO.File]::WriteAllBytes((Join-Path $copy 'assets\83cc35d311ee2648.stream'),$notice)
Test-Gate defaults $all '' @()
Test-Gate suppliedWem $core $wem @()
Test-Gate defaultAudio $core '' @('game decoder','audio not')
Test-Gate noDecoder ($core + 'wwise') '' @('game decoder')
Test-Gate noWwise ($core + 'decoder') '' @('audio not')
foreach ($tool in $core) {
    $reason = @{rad='radvideo64'; python='python'; ffmpeg='ffmpeg/'; ffprobe='ffmpeg/'}[$tool]
    Test-Gate "missing-$tool" ($core -ne $tool) $wem @($reason)
}
Write-Host "PASS $Version, 14 dependency gates; stopped before stamp/config/encoding"
# Exercise both production wrappers without invoking any installed interpreter.
function Test-PythonSelection {
    . (Join-Path $copy 'tools\scripts\python-runtime.ps1')
    $DepsRoot = Join-Path $copy 'deps'
    foreach ($file in $build,$deps) {
        $ast = [scriptblock]::Create([IO.File]::ReadAllText($file)).Ast
        $fn = $ast.Find({param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -in 'Find-Python','Find-PythonPath'
        },$true)
        if (!$fn) { throw "Missing Python wrapper in $file" }
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    function Get-Command($Name,$CommandType,[switch]$All,$ErrorAction) {
        if (!$All -or $CommandType -ne 'Application') { throw 'Need all PATH candidates' }
        foreach ($candidate in $commands[$Name]) { [pscustomobject]@{Source=$candidate} }
    }
    function Get-Item($Path,$LiteralPath,$ErrorAction) {
        if ($LiteralPath -eq (Join-Path $DepsRoot 'python\python.exe')) { $files = $localPython }
        elseif ($Path -and $Path.Contains('Programs\Python\*')) { $files = $wildcard }
        else { return }
        foreach ($f in $files) { [pscustomobject]@{FullName=$f; PSIsContainer=$false} }
    }
    function Check-Selection($Case,$Expected,$Commands,$LocalPython,$Wildcard) {
        foreach ($entry in 'Find-Python','Find-PythonPath') {
            $actual = & $entry
            if ([string]$actual -cne $Expected) { throw "$Case / $entry returned '$actual', expected '$Expected'" }
        }
    }
    $bad = Join-Path $run 'old.cmd'
    $ok = Join-Path $run 'ok.cmd'
    $next = Join-Path $run 'next.cmd'
    $err = Join-Path $run 'error.cmd'
    [IO.File]::WriteAllText($bad,"@echo Python 3.6.15")
    [IO.File]::WriteAllText($ok,"@echo Python 3.8.0")
    [IO.File]::WriteAllText($next,"@echo Python 3.12.10")
    [IO.File]::WriteAllLines($err,@('@echo Python 3.10.0','@exit /b 1'))
    Check-Selection absent '' @{}
    Check-Selection old '' @{'python.exe'=$bad}
    Check-Selection launcher $next @{'python.exe'=$bad; 'py.exe'=$next}
    Check-Selection shadowed $ok @{'python.exe'=@($bad,$ok); 'py.exe'=$next}
    Check-Selection embedded $ok @{'python.exe'=$err} $ok
    Check-Selection wildcard $next @{} $bad @($bad,$next)
    [IO.File]::WriteAllText($bad,"@echo Python 3.7.17")
    Check-Selection below '' @{'python.exe'=$bad}
    [IO.File]::WriteAllText($bad,"@echo Python 2.7.18")
    Check-Selection legacy '' @{'python.exe'=$bad}
    [IO.File]::WriteAllText($bad,"@echo Not Python 3.12.10")
    Check-Selection malformed '' @{'python.exe'=$bad}
    # Real filesystem lookup, with inert files and an equally valid-looking
    # sibling. Stub the banner probe so even a wrong match cannot be executed.
    function Test-BracketPaths {
        function Test-Hd2PythonRuntime { return $true }
        function Get-Item($Path,$LiteralPath,$ErrorAction) {
            if ($LiteralPath) {
                Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath -ErrorAction SilentlyContinue
            } elseif ($Path -and $Path.Contains('Programs\Python\*')) {
                Microsoft.PowerShell.Management\Get-Item -Path $Path -ErrorAction SilentlyContinue
            }
        }
        $savedLocal = $env:LOCALAPPDATA
        try {
            $env:LOCALAPPDATA = Join-Path $run 'profile[12]'
            $DepsRoot = Join-Path $run 'deps[12]'
            $embedded = Join-Path $DepsRoot 'python\python.exe'
            $fixed = Join-Path $env:LOCALAPPDATA 'Python\bin\python.exe'
            $versioned = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
            foreach ($file in $versioned,$fixed,$embedded) {
                $sibling = $run + $file.Substring($run.Length).Replace('[12]','1')
                foreach ($target in $file,$sibling) {
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                    [IO.File]::WriteAllText($target,'not executable')
                }
                Check-Selection brackets $file @{}
            }
        } finally { $env:LOCALAPPDATA = $savedLocal }
    }
    Test-BracketPaths
    Write-Host 'PASS 12 Python runtime cases through both finders'
}
Test-PythonSelection
