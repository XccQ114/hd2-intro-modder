# build-mod.ps1 - HD2 intro replacement mod generator (local development build)
# Usage:
#   powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video video.mp4
#   powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video video.mp4 -Num 1 -Zip
#   powershell -ExecutionPolicy Bypass -File build-mod.ps1 -Video video.mp4 -Wem audio.wem
# Options:
#   -Video  source MP4 (required)
#   -Num    patch number, default 0 (must be 0..N with no gaps if other mods installed)
#   -Wem    ready-made .wem audio (skip Wwise)
#   -Out    output dir (default: output\<video-name>\)
#   -Zip    zip the result
#   -NoCache skip both reads and writes of the video cache
#   -ForceRebuild ignore both levels and refresh them after a successful build
#   -Wwise  path to WwiseConsole.exe (or its folder)
#   -Wproj  path to a Wwise Audio Conversion project (.wproj)
#   -GameDir path to the Helldivers 2 install (its bink2w64.dll is needed for video
#            validation; auto-detected from Steam/registry otherwise)

param(
    [Parameter(Position=0)][string]$Video,
    [int]$Num = 0,
    [string]$Wem = "",
    [string]$Out = "",
    [switch]$Zip,
    [string]$Wwise = "",
    [string]$Wproj = "",
    [string]$GameDir = "",
    [switch]$NoCache,
    [switch]$ForceRebuild
)

$NoticeWork = $null
$SourceLock = $null
$Bk2Lock = $null
$BuildWork = $null
$BinkWorkDir = $null
$BuildId = [guid]::NewGuid().ToString('N')

function Stop-Script([int]$code = 0) {
    if ($SourceLock) { $SourceLock.Dispose() }
    if ($Bk2Lock) { $Bk2Lock.Dispose() }
    # Only remove paths created for this build. Never clean the caller's -Out.
    foreach ($path in @($BinkWorkDir, $BuildWork, $NoticeWork)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    try { Stop-Transcript | Out-Null } catch { }
    try { if (-not [Console]::IsInputRedirected) { Read-Host "Press Enter to close this window" } } catch { }
    exit $code
}

if ($NoCache -and $ForceRebuild) {
    Write-Host '[FATAL] Choose either -ForceRebuild (refresh) or -NoCache (bypass).' -ForegroundColor Red
    Stop-Script 1
}

if (-not $Video) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Filter = "MP4 files (*.mp4)|*.mp4|All files (*.*)|*.*"
        $ofd.Title = "Select the MP4 to turn into an HD2 intro mod"
        if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            $Video = $ofd.FileName
        } else {
            Write-Host "No file selected. Exiting." -ForegroundColor Red
            Stop-Script 1
        }
    } catch {
        Write-Host "Usage: build-mod.ps1 <video.mp4> [-Num 0] [-Wem audio.wem] [-Zip]" -ForegroundColor Cyan
        Write-Host "  or run without arguments to pick a file." -ForegroundColor Cyan
        Stop-Script 1
    }
}

$ErrorActionPreference = 'Stop'

# ---- logging + global error trap (never close silently; always write a log) ----
# each run writes a timestamped log into log\; keep the latest 20, delete older ones
$LogDir = Join-Path $PSScriptRoot 'log'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$LogFile = Join-Path $LogDir ("build-mod-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $BuildId + ".log")
$oldLogs = @(Get-ChildItem -LiteralPath $LogDir -Filter 'build-mod-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 19)
foreach ($l in $oldLogs) { Remove-Item -LiteralPath $l.FullName -Force -ErrorAction SilentlyContinue }
# flags-mismatch reports get the same rotation, otherwise a machine that keeps failing fills
# the log folder with one report per attempt.
$oldReports = @(Get-ChildItem -LiteralPath $LogDir -Filter 'flags-mismatch-*.txt' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 19)
foreach ($r in $oldReports) { Remove-Item -LiteralPath $r.FullName -Force -ErrorAction SilentlyContinue }
try { Start-Transcript -Path $LogFile -Force | Out-Null } catch { }
trap {
    Write-Host ""
    Write-Host ("[ERROR] Unexpected error: " + $_.Exception.Message) -ForegroundColor Red
    Write-Host ($_.ScriptStackTrace) -ForegroundColor DarkGray
    Stop-Script 1
}

# ---- paths ----
$Root    = $PSScriptRoot
$Tools   = Join-Path $Root 'tools'
$Bink    = Join-Path $Tools 'binktest'
$Scripts = Join-Path $Tools 'scripts'      # PowerShell helper scripts
$PySrc   = Join-Path $Root 'src'           # Python modules (also the coverage-gate target)
$Assets  = Join-Path $Root 'assets'
$OutRoot = Join-Path $Root 'output'
$CfgFile = Join-Path $Root 'config.json'

$EncodePs1   = Join-Path $Tools 'encode.ps1'
$MakePatchPy = Join-Path $PySrc 'make-final-patch2.py'
. (Join-Path $Scripts 'media.ps1')
. (Join-Path $Scripts 'encoder.ps1')
. (Join-Path $Scripts 'cache.ps1')
. (Join-Path $Scripts 'disk-space.ps1')
. (Join-Path $Scripts 'rad-preflight.ps1')
$BinkTest    = Join-Path $Bink 'binktest.exe'
$V1   = Join-Path $Assets '83cc35d311ee2648.stream'
$Base = Join-Path $Assets '9ba626afa44a3aa3.patch_0'

# ---- dependency cache (same policy as tools\deps.ps1) ----
# Downloaded dependencies live here. Keep them inside the project, unless the project
# itself sits on the system drive and another fixed drive is available - then that other
# drive is used so the system drive stays clean.
. (Join-Path $Scripts 'deps-root.ps1')
$DepsRoot = Get-DepsRoot -Project $Root

# A build that cannot produce a usable mod is quarantined into output\failed\ instead of
# being handed to the user. Oldest quarantined builds are pruned beyond this count.
$MaxFailedKept = 10

# Dependency scan verbosity: the full checklist is printed on the first run and whenever
# something is missing. Once a run got past the dependency gate, this stamp makes later
# runs print a one-line summary instead - the checks themselves still run (they are cheap),
# they just stop being noise. Any blocked run drops the stamp, so the next run is verbose
# again. Delete the file to force a full listing.
$DepsStamp = Join-Path $DepsRoot '.deps-ok'
$verboseDeps = -not (Test-Path -LiteralPath $DepsStamp)

function W([string]$msg, [string]$color = 'White') { Write-Host $msg -ForegroundColor $color }

# Quarantine a half-built output folder so the user can never pick up an unusable mod.
# At most $MaxFailedKept quarantined builds are kept; the oldest ones are removed first.
function Move-FailedOutput {
    param([string]$Dir, [string]$Reason, [string]$Stamp = '')
    if (-not (Test-Path -LiteralPath $Dir)) { return }
    if ($Bk2Lock) { $Bk2Lock.Dispose() }
    $failedRoot = Join-Path $OutRoot 'failed'
    foreach ($parent in @($OutRoot,$failedRoot)) {
        if ((Test-Path -LiteralPath $parent) -and
            ([IO.File]::GetAttributes($parent) -band [IO.FileAttributes]::ReparsePoint)) {
            W '  [WARN] quarantine skipped on a redirected output directory.' 'Yellow'
            return
        }
    }
    New-Item -ItemType Directory -Path $failedRoot -Force | Out-Null
    # A caller that already wrote a report naming the quarantine path passes its own stamp,
    # so the report and the folder agree to the second.
    if (-not $Stamp) { $Stamp = Get-Date -Format 'yyyyMMdd-HHmmss' }
    $dest = Join-Path $failedRoot ((Split-Path $Dir -Leaf) + '-' + $Stamp)
    try { Set-Content -LiteralPath (Join-Path $Dir 'FAILED.txt') -Value $Reason -Encoding utf8 } catch { }
    Move-Item -LiteralPath $Dir -Destination $dest -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $dest) { W ("  [QUARANTINE] unusable output moved to: " + $dest) "Red" }
    $all = @(Get-ChildItem -LiteralPath $failedRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -cmatch '^work-[0-9a-f]{32}-[0-9]{8}-[0-9]{6}$' -and
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
            (Test-Path -LiteralPath (Join-Path $_.FullName 'FAILED.txt') -PathType Leaf) } |
        Sort-Object LastWriteTime -Descending)
    if ($all.Count -gt $MaxFailedKept) {
        foreach ($d in ($all | Select-Object -Skip $MaxFailedKept)) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
            W ("  [cleanup] removed old failed build: " + $d.Name) "DarkGray"
        }
    }
}

# ---- config ----
# Keep $cfg a hashtable rather than the raw PSCustomObject from ConvertFrom-Json:
# a key that is absent from an older config.json must still be assignable, otherwise
# saving a newly detected path throws "property cannot be found on this object".
$cfg = @{ wwise = ""; wproj = ""; gameDir = "" }
if (Test-Path -LiteralPath $CfgFile) {
    try {
        $loaded = Get-Content -LiteralPath $CfgFile -Raw | ConvertFrom-Json
        foreach ($k in @('wwise', 'wproj', 'gameDir')) {
            $prop = $loaded.PSObject.Properties[$k]
            if ($prop -and $prop.Value) { $cfg[$k] = [string]$prop.Value }
        }
    } catch { }
}
function Save-Cfg {
    if (!$cfg.wwise -and !$cfg.wproj -and !$cfg.gameDir) { return }
    $guard = $null
    # Concurrent builds must never truncate a shared preferences file.
    $tmp = $CfgFile + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    $created = $false
    try {
        $guard = [IO.FileStream]::new(($CfgFile + '.lock'), [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
        $o = [pscustomobject]@{}
        if ([IO.File]::Exists($CfgFile)) {
            if ([IO.File]::GetAttributes($CfgFile) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked config' }
            $o = [IO.File]::ReadAllText($CfgFile) | ConvertFrom-Json
            if ($o -isnot [pscustomobject]) { throw 'Invalid config' }
        }
        $changed = $false
        foreach ($key in 'wwise','wproj','gameDir') {
            if ($cfg[$key] -and !$o.PSObject.Properties[$key].Value) {
                $o | Add-Member -MemberType NoteProperty -Name $key -Value ([string]$cfg[$key]) -Force
                $changed = $true
            }
        }
        if (!$changed) { return }
        $bytes = [Text.Encoding]::UTF8.GetBytes([string][char]0xFEFF + ($o | ConvertTo-Json -Depth 100))
        $file = [IO.File]::Open($tmp, 'CreateNew', 'Write', 'None')
        $created = $true
        try { $file.Write($bytes, 0, $bytes.Length) } finally { $file.Dispose() }
        if ([IO.File]::Exists($CfgFile)) {
            if ([IO.File]::GetAttributes($CfgFile) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked config' }
            [IO.File]::Replace($tmp, $CfgFile, [System.Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($tmp, $CfgFile) }
        $created = $false
    } catch {
        W '[WARN] Could not save optional preferences. Continuing with current settings.' 'Yellow'
    } finally {
        if ($created) { try { [IO.File]::Delete($tmp) } catch { } }
        if ($guard) { $guard.Dispose() }
    }
}

# ---- finders ----
# RAD Video Tools 2026.11 (the current download as of 2026-11-26) writes an extra flags bit on
# top of the accepted value. Measured locally on 2026.11 with the same clip, versus 2025.05 and
# 2026.06 which both produce the plain 0x40012:
#     /V6344 -> 0x08040012    /V200 -> 0x08040012    /V2248 -> 0x05040010
#     /V8392 -> 0x0E040013    /V270 -> 0x0A040016
# No /V combination tried with 2026.11 removed that bit, which matches the external report
# ("do not use the November build; the old one works"). Because a future build could fix this
# again, the version is only WARNED about - the flags gate stays the single source of truth.
function Get-EncoderWarning([string]$Info) {
    $m = [regex]::Match([string]$Info, '^(\d{4})\.(\d{2})')
    if (-not $m.Success) { return '' }
    $year = [int]$m.Groups[1].Value
    $month = [int]$m.Groups[2].Value
    if (($year -gt 2026) -or ($year -eq 2026 -and $month -ge 11)) {
        return ('this encoder (v' + $m.Groups[1].Value + '.' + $m.Groups[2].Value +
            ') is known to add flags bit 27 (/V6344 -> 0x08040012), so the result will be refused at the flags check. ' +
            'Install RAD Video Tools 2026.06 or older (the maintainer verified 2025.05 and 2026.06).')
    }
    return ''
}

# Human-readable breakdown of the flags word.
#
# Evidence level, stated honestly: the /V -> flags NUMBERS below are byte-verified on this
# machine (same clip, one /V switch at a time). The bit MEANINGS are an inference from those
# numbers plus RAD's own /V documentation - RAD publishes no flags bit map, so "bits 0-1 =
# slice mode" etc. must not be quoted as an established fact. What is certain is the
# acceptance rule: the game only takes 0x40012 from a KB2n container.
#   bits 0-1  steps with the /V slice setting  /V2248->00, 4296->01, 6344->10, 8392->11
#   bit 2     set only by the HDR /V values    /V270 -> 0x40014, /V270+6144 -> 0x40016
#   bit 4     set on every KB2* output seen so far (KB2j/KB2m files never set bit 18)
#   bit 18    set on every KB2n output seen so far  (/V201, which drops it, writes KB2j)
# Bit 18 co-varies perfectly with the KB2n container in all 36 samples, so "Bink Audio 2
# track" and "KB2n container" could not be separated here - do not treat it as proven.
function Describe-Flags([uint32]$Flags, [string]$Magic = '') {
    $parts = @()
    # A non-KB2n container has a different header layout, so decoding its flags with these
    # rules would produce confident nonsense (measured: a Bink1 file with flags 0 decodes
    # to "2 slices, no Bink Audio 2").
    if ($Magic -and $Magic -ne 'KB2n') {
        return ('container ' + $Magic + ' - not a KB2n intro container, so the flags bit meanings below do not apply (raw flags 0x' + $Flags.ToString('X8') + ')')
    }
    $slice = [int]($Flags -band 0x3)
    $parts += @('slice bits 00', 'slice bits 01', 'slice bits 10', 'slice bits 11')[$slice]
    if ($Flags -band 0x4) { $parts += 'bit 2 set (HDR /V value)' }
    if ($Flags -band 0x10) { $parts += 'bit 4 set' } else { $parts += 'bit 4 CLEAR (never seen on a KB2* output)' }
    if ($Flags -band 0x40000) { $parts += 'bit 18 set' } else { $parts += 'bit 18 CLEAR (never seen on a KB2n output)' }
    if ($Flags -band 0x8000000) { $parts += 'bit 27 set (RAD Video Tools 2026.11 writes it; 2025.05/2026.06 never do)' }
    $knownMask = [uint32]::MaxValue -bxor [uint32]0x8040017   # every bit except 0-1, 2, 4, 18, 27
    $unknown = $Flags -band $knownMask
    if ($unknown) { $parts += ('bits not measured anywhere 0x' + $unknown.ToString('X')) }
    return ($parts -join ', ')
}

. (Join-Path $Scripts 'python-runtime.ps1')
function Find-Python { return Find-Hd2PythonRuntime $DepsRoot }

function Find-WwiseConsole {
    $hits = @()
    if ($Wwise) {
        if ((Test-Path -LiteralPath $Wwise -PathType Leaf) -and ((Split-Path $Wwise -Leaf) -eq 'WwiseConsole.exe')) { return $Wwise }
        $hits += Get-ChildItem -LiteralPath $Wwise -Recurse -Filter WwiseConsole.exe -ErrorAction SilentlyContinue
    }
    if ($cfg.wwise -and (Test-Path -LiteralPath $cfg.wwise)) { return ([string]$cfg.wwise) }
    foreach ($d in @((Join-Path $Root 'Wwise'), 'C:\Audiokinetic', 'C:\Program Files\Audiokinetic', 'C:\Program Files (x86)\Audiokinetic')) {
        if (Test-Path -LiteralPath $d) {
            $hits += Get-ChildItem -LiteralPath $d -Recurse -Filter WwiseConsole.exe -ErrorAction SilentlyContinue
        }
    }
    # Wwise Launcher happily installs outside C:\Audiokinetic (any drive, any folder), and then
    # the list above finds nothing while the desktop shortcut still opens it - the first user
    # report of exactly that. Look where the shortcuts point, then at every drive root.
    if (-not $hits) {
        try {
            $ws = New-Object -ComObject WScript.Shell
            $lnkDirs = @(
                [Environment]::GetFolderPath('Desktop'),
                [Environment]::GetFolderPath('CommonDesktopDirectory'),
                [Environment]::GetFolderPath('Programs'),
                [Environment]::GetFolderPath('CommonPrograms')
            )
            foreach ($ld in $lnkDirs) {
                if (-not $ld -or -not (Test-Path -LiteralPath $ld)) { continue }
                foreach ($lnk in @(Get-ChildItem -LiteralPath $ld -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
                    try {
                        $target = [string]$ws.CreateShortcut($lnk.FullName).TargetPath
                        if (-not $target) { continue }
                        $td = Split-Path -Parent $target
                        if (-not $td -or -not (Test-Path -LiteralPath $td)) { continue }
                        $direct = Join-Path $td 'WwiseConsole.exe'
                        if (Test-Path -LiteralPath $direct) { $hits += (Get-Item -LiteralPath $direct) }
                    } catch { }
                }
                if ($hits) { break }
            }
        } catch { }
    }
    if (-not $hits) {
        # a mapped network drive that is offline (or an empty optical drive) can throw here, and
        # the global ErrorActionPreference is Stop - never let the probe kill the whole run
        foreach ($drv in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
            if (-not $drv.Root) { continue }
            try {
                $p = Join-Path $drv.Root 'Audiokinetic'
                if (Test-Path -LiteralPath $p) {
                    $hits += Get-ChildItem -LiteralPath $p -Recurse -Filter WwiseConsole.exe -ErrorAction SilentlyContinue
                }
            } catch { }
        }
    }
    if ($hits) { return $hits[0].FullName }
    return $null
}

function Get-WwiseMajor {
    # The installed Wwise major decides which bundled project is usable: a newer Wwise
    # upgrades an older project in place and irreversibly (see Copy-WwiseProject), while an
    # older Wwise refuses to open a project a newer one already upgraded.
    if (-not $ww) { return 0 }
    try {
        $m = [regex]::Match([string](Get-Item -LiteralPath $ww).VersionInfo.FileVersion, '^(\d{4})')
        if ($m.Success) { return [int]$m.Groups[1].Value }
    } catch { }
    return 0
}

function Get-WprojMajor {
    # Reads WwiseVersion="v2026.1.3" out of the project header; 0 when it cannot be read.
    param([string]$Path)
    try {
        $head = (Get-Content -LiteralPath $Path -TotalCount 3 -ErrorAction Stop) -join ' '
        $m = [regex]::Match($head, 'WwiseVersion="v(\d{4})')
        if ($m.Success) { return [int]$m.Groups[1].Value }
    } catch { }
    return 0
}

function Find-Wproj {
    if ($Wproj -and (Test-Path -LiteralPath $Wproj)) { return $Wproj }
    $major = Get-WwiseMajor
    # A remembered path is reused only when it is not newer than the Wwise in use - pointing
    # 2025.x at a project a newer Wwise already upgraded just fails to load.
    if ($cfg.wproj -and (Test-Path -LiteralPath $cfg.wproj)) {
        $cfgMajor = Get-WprojMajor -Path $cfg.wproj
        if (($major -le 0) -or ($cfgMajor -le 0) -or ($cfgMajor -le $major)) { return ([string]$cfg.wproj) }
    }
    # Two projects ship with the package; prefer the one matching the installed major.
    $bundled = @()
    if ($major -ge 2026) { $bundled += (Join-Path $Root 'wwise-project\intro-convert-2026\intro-convert.wproj') }
    $bundled += (Join-Path $Root 'wwise-project\intro-convert\intro-convert.wproj')
    foreach ($b in $bundled) { if (Test-Path -LiteralPath $b) { return $b } }
    $hits = Get-ChildItem -LiteralPath $Root -Recurse -Filter *.wproj -ErrorAction SilentlyContinue
    if ($hits) { return $hits[0].FullName }
    return $null
}

function Copy-WwiseProject {
    # A .wproj is only the entry point: its work units live in the same folder and migrate
    # rewrites all of them, so the whole folder has to be copied. Returns the copied .wproj.
    param([string]$Project, [string]$WorkRoot)
    $srcDir = Split-Path -Parent $Project
    $dstDir = Join-Path $WorkRoot ('project-' + (Split-Path $srcDir -Leaf))
    if (Test-Path -LiteralPath $dstDir) { Remove-Item -LiteralPath $dstDir -Recurse -Force -ErrorAction SilentlyContinue }
    Copy-Item -LiteralPath $srcDir -Destination $dstDir -Recurse -Force
    return (Join-Path $dstDir (Split-Path $Project -Leaf))
}

function Find-Ffmpeg {
    $cmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            (Join-Path $DepsRoot 'ffmpeg\bin\ffmpeg.exe'),
            'C:\Program Files\ffmpeg\bin\ffmpeg.exe',
            'C:\ffmpeg\bin\ffmpeg.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Find-Ffprobe {
    $cmd = Get-Command ffprobe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            (Join-Path $DepsRoot 'ffmpeg\bin\ffprobe.exe'),
            'C:\Program Files\ffmpeg\bin\ffprobe.exe',
            'C:\ffmpeg\bin\ffprobe.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

# ---- Helldivers 2 install (notice reconstruction and full video check) ----
function Get-SteamLibraryRoots {
    $roots = @()
    $steam = $null
    foreach ($k in @('HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam')) {
        try {
            $p = Get-ItemProperty -Path $k -ErrorAction Stop
            foreach ($v in @($p.SteamPath, $p.InstallPath)) {
                if ($v) { $steam = ($v -replace '/', '\'); break }
            }
        } catch { }
        if ($steam) { break }
    }
    if (-not $steam) { return $roots }
    $roots += $steam
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        $hits = Select-String -LiteralPath $vdf -Pattern '"path"\s+"(.+?)"' -AllMatches -ErrorAction SilentlyContinue
        foreach ($h in $hits) {
            foreach ($m in $h.Matches) { $roots += ($m.Groups[1].Value -replace '\\\\', '\') }
        }
    }
    return ($roots | Select-Object -Unique)
}

function Find-Hd2GameDir {
    # 1) explicit -GameDir, then the path remembered from a previous run.
    #    Accept either the game root or its bin\ folder.
    if ($GameDir) {
        # Never silently mix an explicit installation with a remembered one.
        if (-not (Test-Path -LiteralPath $GameDir -PathType Container)) {
            throw "Game directory does not exist: $GameDir"
        }
        $selected = Get-Item -LiteralPath $GameDir
        if ($selected.Name -eq 'bin') { $selected = $selected.Parent }
        return $selected.FullName
    }
    foreach ($c in @([string]$cfg.gameDir)) {
        if (-not $c) { continue }
        foreach ($d in @($c, (Split-Path $c -Parent))) {
            if ($d -and (Test-Path -LiteralPath (Join-Path $d 'bin\bink2w64.dll'))) { return $d }
        }
    }
    # 2) Steam registry + every library folder it points at
    foreach ($lib in (Get-SteamLibraryRoots)) {
        $d = Join-Path $lib 'steamapps\common\Helldivers 2'
        if (Test-Path -LiteralPath (Join-Path $d 'bin\bink2w64.dll')) { return $d }
    }
    # 3) the mod manager's config, when it happens to sit in AppData
    $mmCfg = Join-Path $env:LOCALAPPDATA 'Helldivers2ModManager\settings.json'
    if (Test-Path -LiteralPath $mmCfg) {
        try {
            $j = Get-Content -LiteralPath $mmCfg -Raw | ConvertFrom-Json
            if ($j.GameDirectory -and (Test-Path -LiteralPath (Join-Path ([string]$j.GameDirectory) 'bin\bink2w64.dll'))) {
                return [string]$j.GameDirectory
            }
        } catch { }
    }
    # 4) common install paths on every fixed drive
    try {
        $drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | ForEach-Object { $_.DeviceID })
    } catch { $drives = @() }
    foreach ($drv in $drives) {
        foreach ($rel in @('SteamLibrary', 'Steam', 'Program Files (x86)\Steam', 'Program Files\Steam', 'steam', 'Games\Steam')) {
            $d = Join-Path $drv (Join-Path $rel 'steamapps\common\Helldivers 2')
            if (Test-Path -LiteralPath (Join-Path $d 'bin\bink2w64.dll')) { return $d }
        }
    }
    return $null
}

function Find-BinkDll([string]$InstallDir) {
    # An explicit installation takes priority over the local default.
    $local = Join-Path $Bink 'bink2w64.dll'
    if (-not $GameDir -and (Test-Path -LiteralPath $local -PathType Leaf)) { return $local }
    # b) the copy every Helldivers 2 installation already ships
    if ($InstallDir) {
        $dll = Join-Path $InstallDir 'bin\bink2w64.dll'
        if (Test-Path -LiteralPath $dll) { return $dll }
    }
    return $null
}

# ================= scan =================
W "=== HD2 intro mod generator ===" "Cyan"

if (-not (Test-Path -LiteralPath $Video)) { W "[FATAL] input not found: $Video" "Red"; Stop-Script 1 }

$rv = Find-Radvideo64Path $Root
$rvInfo = 'not found'
if ($rv) {
    $radIdentity = Get-ToolIdentity $rv
    $rv = $radIdentity.Path
    $rvInfo = Format-EncoderIdentity $radIdentity
}
$rvWarn = Get-EncoderWarning $rvInfo
$py     = Find-Python
$ww = $null
if (-not $Wem) {
    $ww = Find-WwiseConsole
    $wproj = Find-Wproj
}
$gameDirFound = Find-Hd2GameDir
if ($GameDir) {
    W "  [INFO] resolved game directory: $gameDirFound" "DarkGray"
}
$ffmpegExe  = Find-Ffmpeg
$ffprobeExe = Find-Ffprobe

# ---- vanilla notice video: bundled when present, otherwise rebuilt from the player's game ----
# The notice is Helldivers 2 game data, so it is deliberately NOT redistributed with this
# package (which keeps the published download free of game assets). When
# assets\83cc35d311ee2648.stream is absent we rebuild it from the player's own
# bundles.*.nxa - byte-for-byte identical to what the game ships (verified by SHA256).
function Test-NoticeStream([string]$Path) {
    # The vanilla notice has its own format rules. Do not apply the intro flag gate.
    if (-not [IO.File]::Exists($Path)) { return $false }
    $file = [IO.File]::OpenRead($Path)
    try {
        $head = New-Object byte[] 12
        return ($file.Length -ge 0x50 -and $file.Read($head,0,12) -eq 12 -and
            [Text.Encoding]::ASCII.GetString($head,0,4) -ceq 'KB2n' -and
            [BitConverter]::ToUInt32($head,8) -gt 0 -and
            ([long][BitConverter]::ToUInt32($head,4) + 8) -eq $file.Length)
    } finally { $file.Dispose() }
}

$NoticePackage = '83cc35d311ee2648'
$defaultNotice = $V1
$explicitBundles = $false
if ($GameDir) {
    $dataDir = Join-Path $gameDirFound 'data'
    if ((Test-Path -LiteralPath $dataDir -PathType Container) -and
        (Get-ChildItem -LiteralPath $dataDir -Filter 'bundles.*.nxa' -File | Select-Object -First 1)) {
        # Never overwrite the default notice when building against another install.
        $explicitBundles = $true
    } elseif (Test-Path -LiteralPath $V1 -PathType Leaf) {
        W "  [WARN] no bundles under $dataDir. Using the existing notice: $V1" "Yellow"
    }
}
if ($explicitBundles -or -not (Test-NoticeStream $defaultNotice)) {
    $NoticeWork = Join-Path $OutRoot ('notice-' + $BuildId)
    $V1 = Join-Path $NoticeWork ($NoticePackage + '.stream')
    W "[0] vanilla notice video (not bundled - rebuilding from your game)" "Yellow"
    $ExtractPy = Join-Path $Tools 'extract-vanilla.py'
    if (-not $gameDirFound) {
        W "  [MISS] Helldivers 2 install not found - pass -GameDir <path>" "Red"
    } elseif (-not $py) {
        W "  [MISS] python is required to rebuild the notice video" "Red"
    } elseif (-not (Test-Path -LiteralPath $ExtractPy)) {
        W "  [MISS] missing helper: $ExtractPy" "Red"
    } else {
        # All siblings stay private. Publish only a complete stream, never replace
        # the user's files or delete pre-existing package/gpu_resources siblings.
        & $py $ExtractPy (Join-Path $gameDirFound 'data') $NoticePackage $NoticeWork
        if ($LASTEXITCODE -ne 0 -or -not (Test-NoticeStream $V1)) {
            throw 'Notice extraction failed or produced an incomplete stream.'
        }
        if (-not $GameDir) {
            try {
                [IO.File]::Move($V1,$defaultNotice)
                $V1 = $defaultNotice
            } catch [IO.IOException] {
                if (-not [IO.File]::Exists($defaultNotice)) { throw }
                W '  [INFO] kept existing notice and used the fresh private copy.' 'DarkGray'
            }
        }
        W ("  [OK]   rebuilt from bundles (" + (Get-Item -LiteralPath $V1).Length + " bytes)") "Green"
    }
}

# built-in assets
$builtin = @(
    @{ n = 'base container';  p = $Base },
    @{ n = 'notice video';    p = $V1 },
    @{ n = 'binktest.exe';    p = $BinkTest },
    @{ n = 'make-final-patch2.py'; p = $MakePatchPy },
    @{ n = 'encode.ps1';      p = $EncodePs1 }
)
$builtinOk = $true
if ($verboseDeps) { W "[1] built-in tools" "Yellow" }
foreach ($b in $builtin) {
    if (Test-Path -LiteralPath $b.p) { if ($verboseDeps) { W ("  [OK]   " + $b.n) "Green" } }
    else { W ("  [MISS] " + $b.n + "  <- " + $b.p) "Red"; $builtinOk = $false }
}

if ($verboseDeps) { W "[2] radvideo64 (video encoder)" "Yellow" }
if ($rv) { W "  [OK]   $rv  (v$rvInfo)" "Green" }
else { W "  [MISS] Install RAD Video Tools (free) from https://www.radgametools.com/bnkdown.htm" "Red"
       W "         or drop radvideo64.exe into: $Root" "Red" }
# Warn on every run, cached or not: this one costs the user an entire encode if it is missed.
if ($rvWarn) {
    W "  [WARN] $rvWarn" "Yellow"
    W "         Check the version: right-click radvideo64.exe -> Properties -> Details" "DarkGray"
}

if ($verboseDeps) { W "[3] python (packager)" "Yellow" }
if ($py) { if ($verboseDeps) { W "  [OK]   $py" "Green" } }
else { W "  [MISS] Install Python 3.8+ from https://www.python.org/downloads/ (tick 'Add to PATH')" "Red" }

if ($verboseDeps) { W "[4] ffmpeg + ffprobe (resolution guards)" "Yellow" }
if ($ffmpegExe -and $ffprobeExe) { if ($verboseDeps) { W "  [OK]   $ffmpegExe" "Green" } }
else {
    W "  [MISS] ffmpeg/ffprobe not found." "Red"
    W "         Without ffprobe the source resolution cannot be inspected, so the script" "Red"
    W "         cannot tell whether a source needs rescaling - and a source below 720p" "Red"
    W "         produces a mod that shows corrupted video in game. Both are required." "Red"
    W "         Easiest: open the GUI and use its dependency panel." "DarkGray"
    W "         Or run: powershell -ExecutionPolicy Bypass -File tools\deps.ps1 -Download -Which ffmpeg" "DarkGray"
}

if ($verboseDeps) { W "[5] audio" "Yellow" }
if ($Wem) {
    if (-not (Test-Path -LiteralPath $Wem -PathType Leaf) -or -not (Test-WemFile (Resolve-Path -LiteralPath $Wem).Path)) {
        W "  [FATAL] -Wem missing or invalid RIFF/WAVE file: $Wem" "Red"
        Stop-Script 1
    }
    $Wem = (Resolve-Path -LiteralPath $Wem).Path
    if ($verboseDeps) { W "  [OK]   ready-made wem: $Wem" "Green" }
} elseif ($ww -and $wproj) {
    if ($verboseDeps) { W "  [OK]   WwiseConsole: $ww" "Green" }
    if ($verboseDeps) { W "  [OK]   wproj: $wproj" "Green" }
} else {
    if (-not $ww)  { W "  [MISS] WwiseConsole.exe (Wwise, free, needs Audiokinetic account; recommended 2025.1.2 or newer)" "Red"
                     W "         download: https://www.audiokinetic.com/download/  (install, then rerun)" "Red"
                     W "         Installed somewhere else? pass -Wwise <path to WwiseConsole.exe>, or copy the" "DarkGray"
                     W "         folder that contains WwiseConsole.exe into: $Root\Wwise" "DarkGray" }
    if (-not $wproj) { W "  [MISS] Wwise Audio Conversion project (.wproj) - create in Wwise Authoring (Audio Conversion template), or pass -Wproj" "Red" }
    W "         OR pass a ready-made .wem via -Wem to skip Wwise entirely." "Yellow"
}

# Keep the existing -Wem option for building without a local decoder.
if ($verboseDeps) { W "[6] bink2w64.dll (full video decode)" "Yellow" }
$binkDll = Find-BinkDll $gameDirFound
if ($binkDll) {
    if ($verboseDeps -or $GameDir) { W "  [OK]   $binkDll" "Green" }
} else {
    W "  [MISS] bink2w64.dll not found. Supply -GameDir for full verification." "Red"
}

# ---- hard blockers ----
$fatal = @()
if (-not $binkDll -and -not $Wem) { $fatal += 'game decoder missing (provide -GameDir)' }
if ($Num -lt 0) { $fatal += 'patch number must be non-negative' }
if (-not $builtinOk) { $fatal += 'built-in assets missing (incomplete package)' }
if (-not $rv)        { $fatal += 'radvideo64.exe missing' }
if (-not $py)        { $fatal += 'python missing' }
if (-not $Wem -and (-not $ww -or -not $wproj)) { $fatal += 'audio not available (no -Wem, no Wwise+wproj)' }
if (-not $ffmpegExe -or -not $ffprobeExe) { $fatal += 'ffmpeg/ffprobe missing (needed so that any resolution still yields a usable mod)' }
if ($fatal.Count -gt 0) {
    Remove-Item -LiteralPath $DepsStamp -Force -ErrorAction SilentlyContinue
    W "" "Red"
    W "Blocked - fix the following, then rerun:" "Red"
    foreach ($f in $fatal) { W "  - $f" "Red" }
    W "" "Yellow"
    W "Missing pieces can be fetched from the GUI dependency panel, or with:" "Yellow"
    W "  powershell -ExecutionPolicy Bypass -File tools\deps.ps1 -Download -Which ffmpeg,python" "DarkGray"
    Stop-Script 1
}

# The stamp only means "this machine has everything the pipeline needs": it is written
# once the dependency gate is passed, and dropped again by any blocked run so that the
# next attempt prints the full checklist.
New-Item -ItemType Directory -Path $DepsRoot -Force | Out-Null
try { Set-Content -LiteralPath $DepsStamp -Value ((Get-Date).ToString('s')) -Encoding ascii -ErrorAction SilentlyContinue } catch { }
if (-not $verboseDeps) { W "[deps] all dependencies present (cached; delete deps\.deps-ok to list everything)" "DarkGray" }

# ---- remember Wwise path (and the game dir, so the next run skips the search) ----
if ($ww -and -not $cfg.wwise) { $cfg.wwise = $ww }
if (-not $Wem -and $wproj -and -not $cfg.wproj) { $cfg.wproj = $wproj }
if ($gameDirFound -and -not $cfg.gameDir -and -not $GameDir) { $cfg.gameDir = $gameDirFound }
Save-Cfg

# Inspect once, before starting RAD or creating files in the requested output.
$SrcVideo = (Resolve-Path -LiteralPath $Video).Path
$Video = $SrcVideo
$cacheDir = $null
if (-not $NoCache) {
    $cacheDir = Join-Path $OutRoot '.hd2-cache-v1'
    foreach ($path in @($OutRoot,$cacheDir)) {
        if ([IO.Directory]::Exists($path) -and ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) {
            W "[cache] disabled on a redirected output or cache directory." "Yellow"
            $cacheDir = $null
            break
        }
    }
    # Keep the probe, hash, transcode, RAD and audio on the same snapshot.
    $SourceLock = [IO.File]::OpenRead($SrcVideo)
}
$media = Read-MediaPlan $ffprobeExe $SrcVideo
$srcW = $media.Width; $srcH = $media.Height; $fps = $media.Fps
if (-not $Wem -and -not $media.Audio) {
    W "[FATAL] No audio track in the source. Pass -Wem with a ready-made wem." "Red"
    Stop-Script 1
}

# ================= output dir =================
$automaticOut = -not $Out
if ($automaticOut) {
    $dirName = [System.IO.Path]::GetFileNameWithoutExtension($Video).TrimEnd(' ', '.')
    if (-not $dirName -or $dirName -in @('failed','.hd2-cache-v1')) { $dirName = 'mod' }
    $Out = Join-Path $OutRoot $dirName
    $i = 2
    while ((Test-Path -LiteralPath $Out) -or (Test-Path -LiteralPath ($Out + '.zip'))) {
        $Out = Join-Path $OutRoot "$dirName-$i"
        $i++
    }
}
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
if (-not $automaticOut -and $Zip -and (Test-Path -LiteralPath ($Out + '.zip'))) {
    throw "ZIP already exists: $Out.zip. Choose a different -Out."
}
$wemBytes = 0L
if ($Wem) { $wemBytes = (Get-Item -LiteralPath $Wem).Length }
$planArgs = @{
    Media=$media; SourceBytes=(Get-Item -LiteralPath $SrcVideo).Length
    BaseBytes=(Get-Item -LiteralPath $Base).Length; NoticeBytes=(Get-Item -LiteralPath $V1).Length
    WemBytes=$wemBytes; ExternalWem=[bool]$Wem; UseCache=[bool]$cacheDir; Zip=[bool]$Zip
}
$spacePlan = Get-Hd2SpacePlan @planArgs
Test-Hd2BuildSpace $spacePlan $OutRoot $Out

$radCheck = @{
    Encoder=$radIdentity; Ffmpeg=$ffmpegExe; EncodeScript=$EncodePs1; Verifier=$BinkTest
    Decoder=$binkDll; CacheDir=$cacheDir; ForceRebuild=[bool]$ForceRebuild
    NoCache=[bool]$NoCache; AllowMissingDecoder=[bool]$Wem
}
# Check before a possibly long adaptation. For direct inputs a verified
# L2 hit uses no encoder, so defer the probe until after the cache lookup.
if ($media.Filter) { Invoke-RadPreflight @radCheck }

$BuildWork = Join-Path $OutRoot ("work-" + $BuildId)
New-Item -ItemType Directory -Path $BuildWork -Force | Out-Null
W "Output: $Out" "Cyan"

$Bk2 = Join-Path $BuildWork 'video.bk2'
$pendingAdapt = @{}
$videoHash = $null
if ($cacheDir -and ($media.Filter -or $binkDll)) { $videoHash = Get-ContentHash $SrcVideo }
if ($media.Filter) {
    $Video = Join-Path $BuildWork 'converted.mp4'
    W "  [INFO] adapting $($srcW)x$($srcH): $($media.Filter)" "Yellow"
    try {
        $videoHash = Invoke-VideoAdaptation $ffmpegExe $ffprobeExe $SrcVideo $media $Video $cacheDir $videoHash $pendingAdapt -ForceRebuild:$ForceRebuild
    } catch {
        Move-FailedOutput -Dir $BuildWork -Reason "ffmpeg could not adapt the source"
        throw
    }
    if (-not $videoHash) { Write-Host 'HD2_CACHE|L1|OFF' }
    elseif ($ForceRebuild) { Write-Host 'HD2_CACHE|L1|FORCE' }
    elseif ($pendingAdapt.Entry) { Write-Host 'HD2_CACHE|L1|MISS' }
    else { Write-Host 'HD2_CACHE|L1|HIT' }
} else {
    Write-Host 'HD2_CACHE|L1|SKIP'
}

# ================= 1. encode =================
W "" "Cyan"
W "[1/4] Encoding video (RAD closes automatically)..." "Yellow"
$verification = $null
$bk2Entry = $null
$bk2Hit = $false
if ($cacheDir -and $binkDll) {
    # Hash the actual RAD input. L1 already computed this for converted files.
    if (-not $videoHash) { $videoHash = Get-ContentHash $Video }
    $bk2Entry = New-Bk2CacheEntry $cacheDir $videoHash $radIdentity
    if (-not $ForceRebuild) { $bk2Hit = [bool](Restore-VideoCache $bk2Entry $Bk2) }
}
if (-not $bk2Entry) { Write-Host 'HD2_CACHE|L2|OFF' }
elseif ($ForceRebuild) { Write-Host 'HD2_CACHE|L2|FORCE' }
elseif ($bk2Hit) { Write-Host 'HD2_CACHE|L2|HIT' }
else { Write-Host 'HD2_CACHE|L2|MISS' }
if (-not $bk2Hit) {
    if (-not $media.Filter) { Invoke-RadPreflight @radCheck }
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File $EncodePs1 -Video $Video -Output $Bk2 -EncoderPath $rv -ExpectedSHA256 $radIdentity.SHA256 -EstimatedBk2Bytes $spacePlan.Bk2
    if ($LASTEXITCODE -ne 0) { W "[FATAL] encode failed" "Red"; Stop-Script 1 }
    if (-not (Test-Path -LiteralPath $Bk2) -or (Get-Item -LiteralPath $Bk2).Length -eq 0) { W "[FATAL] encode produced no output" "Red"; Stop-Script 1 }
}

function Reject-Bk2CacheHit {
    if ($bk2Hit) {
        Write-Host 'HD2_CACHE|L2|REJECT'
        W "[cache] rejecting bk2 after validation failure" "Yellow"
        Remove-RejectedVideoCache $bk2Entry
    }
}

# flags check (must be 0x40012)
# Raised to a hard gate in v1.1.0 after a bit-level comparison: 0x40010 crashes the game.
# v1.3.0: the check now reports WHAT the flags mean and WHICH encoder build wrote them,
# because a bare "flags=0x..." line (the shape of the only external bug report so far,
# flags=0x8040012) cannot be diagnosed without the encoder identity.
$header = New-Object byte[] 0x50
# Keep the checked bytes stable until packaging and cache publication finish.
$Bk2Lock = [IO.File]::OpenRead($Bk2)
$bytesRead = $Bk2Lock.Read($header, 0, $header.Length)
if ($bytesRead -eq $header.Length) {
    $magic = [Text.Encoding]::ASCII.GetString($header, 0, 4)
    $flags = [BitConverter]::ToUInt32($header, 0x24)
    $expectedFrames = [BitConverter]::ToUInt32($header, 8)
    if ($magic -ceq 'KB2n' -and $flags -eq 0x40012 -and $expectedFrames -gt 0) {
        W "  [OK]   flags=0x40012 (game-compatible)" "Green"
    } else {
        Reject-Bk2CacheHit
        $diff = $flags -bxor [uint32]0x40012
        $flagsText = Describe-Flags $flags $magic
        $reason = if ($magic -cne 'KB2n') { 'encoded .bk2 does not have the KB2n signature' }
                  elseif (-not $expectedFrames) { 'encoded .bk2 has zero frames' }
                  else { 'encoded .bk2 has flags=0x' + $flags.ToString('X8') + ' instead of 0x40012' }
        W "  [FATAL] $reason" "Red"
        W ("          container: " + $(if ($magic) { $magic } else { 'unreadable' }) + "   differing bits vs 0x40012: 0x" + $diff.ToString('X8')) "Red"
        W ("          decoded: " + $flagsText) "Red"
        W "          Refusing to produce a mod that can crash the game." "Red"
        # ---- write a report the user can paste back verbatim ----
        # fps is formatted with the invariant culture: "{0:N2}" turns 59.94 into "59,94" on
        # a de-DE machine, which then looks like a different number in the report.
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $srcDesc = 'unknown'
        if ($srcW -and $srcH) { $srcDesc = ("{0}x{1}" -f $srcW, $srcH) }
        if ($fps) { $srcDesc = $srcDesc + (' @ ' + ([double]$fps).ToString('0.00', $inv) + 'fps') }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $quarantine = Join-Path (Join-Path $OutRoot 'failed') ((Split-Path $BuildWork -Leaf) + '-' + $stamp)
        $rep = @()
        $rep += 'HD2 intro modder - flags mismatch report'
        $rep += ('generated : ' + (Get-Date).ToString('s'))
        $rep += ('source    : ' + $SrcVideo + '  [' + $srcDesc + ']')
        if ($Video -ne $SrcVideo) { $rep += ('encodedFrom: ' + $Video + '  (intermediate re-encode made by the resolution guards)') }
        $rep += ('output    : ' + $Out)
        $rep += ('encoded   : ' + $Bk2)
        $rep += ('quarantine: ' + $quarantine)
        if ($bk2Hit) { $rep += 'cache     : rejected cached video' }
        $rep += ('encoder   : ' + $rv + '  (v' + $rvInfo + ')')
        $rep += ('sha256    : ' + $radIdentity.SHA256)
        if ($rvWarn) { $rep += ('advice    : ' + $rvWarn) }
        $rep += ('container : ' + $(if ($magic) { $magic } else { 'unreadable' }) + '  (the game only accepts KB2n)')
        $rep += ('command   : radvideo64.exe bink2c "<in>" "<out>" ' + $RadSwitch)
        $rep += ('flags     : 0x' + $flags.ToString('X8') + '   expected 0x40012   diff 0x' + $diff.ToString('X8'))
        $rep += ('decoded   : ' + $flagsText)
        $rep += ('expected  : ' + (Describe-Flags ([uint32]0x40012) $magic) + '   (what the game wants)')
        $rep += ''
        $rep += 'Measured /V -> flags values on the maintainer machine (same clip, one switch at a time):'
        $rep += '  no /V -> 0x40010   /V2248 -> 0x40010   /V4296 -> 0x40011   /V6344 -> 0x40012'
        $rep += '  /V8392 -> 0x40013  /V270  -> 0x40014   /V270+6144 -> 0x40016  /V201 -> 0x00000010'
        $rep += 'The bit MEANINGS above are inferred from those numbers plus the way RAD names its'
        $rep += '/V switches (no public flags bit map exists) - they are not read out of the format.'
        $rep += 'Only the acceptance rule is verified: the game takes 0x40012 from a KB2n container,'
        $rep += 'and 0x40010 crashes in game.'
        $rep += 'Encoders verified to write 0x40012 with /V6344 (same source clip):'
        $rep += '  RAD Video Tools 2025.05  (sha256 00df5b03a4e5...)   OK'
        $rep += '  RAD Video Tools 2026.06  (sha256 783c15fd5b35...)   OK'
        $rep += '  RAD Video Tools 2026.11  (sha256 c14a2c016f7e...)   WRITES 0x08040012 - do not use'
        $rep += 'On 2026.11 no /V combination avoided the extra bit (measured /V200, /V2248,'
        $rep += '/V6344, /V8392, /V270 - all keep it), so installing an older build is the fix.'
        $rep += ''
        $rep += 'Please send this file back together with:'
        $rep += '  - the RAD Video Tools installer version you used (right-click radvideo64.exe -> Details)'
        $rep += '  - whether you changed any setting inside the Bink Video Compressor window'
        $rep += 'Do NOT hand-patch the header: only a re-encode with a correct encoder is verified.'
        $repFile = Join-Path $LogDir ('flags-mismatch-' + $stamp + '.txt')
        try { Set-Content -LiteralPath $repFile -Value $rep -Encoding utf8 } catch { }
        foreach ($l in $rep) { W ('          ' + $l) "DarkGray" }
        if (Test-Path -LiteralPath $repFile) { W ('  [REPORT] saved: ' + $repFile) "Yellow" }
        Move-FailedOutput -Dir $BuildWork -Reason $reason -Stamp $stamp
        Stop-Script 1
    }
} else {
    Reject-Bk2CacheHit
    W "  [FATAL] could not read the .bk2 flags - the mod cannot be verified as game-compatible." "Red"
    W ("          encoder: " + $rv + "  (v" + $rvInfo + ")") "DarkGray"
    Move-FailedOutput -Dir $BuildWork -Reason "could not parse the .bk2 flags"
    Stop-Script 1
}

# ================= 2. audio =================
W "" "Cyan"
W "[2/4] Audio..." "Yellow"
$WemFile = ""
if ($Wem) {
    $WemFile = $Wem
    W "  using provided wem: $WemFile" "Green"
} else {
    $Wav = Join-Path $BuildWork 'audio.wav'
    W "  extracting source track $($media.Audio.index) -> stereo PCM with ffmpeg..." "Yellow"
    Export-SourceAudio $ffmpegExe $SrcVideo $media $Wav
    $wavInfo = Get-WavInfo $Wav
    if (-not $wavInfo.Ok -or $wavInfo.DataBytes -le 0 -or $wavInfo.Channels -ne 2 -or
        $wavInfo.Rate -ne 48000 -or $wavInfo.Bits -ne 16) {
        throw 'ffmpeg produced missing or invalid PCM audio.'
    }
    W ("  [i]    track: {0} Hz, {1} ch, {2}-bit, {3}s" -f $wavInfo.Rate, $wavInfo.Channels, $wavInfo.Bits, $wavInfo.Seconds) "DarkGray"
    if ($wavInfo.Silent) {
        W "  [WARN] the sampled parts of the source audio are silent. Check the source or pass -Wem." "Yellow"
    }
    if (Test-ShortAudio $wavInfo.Seconds $media.Duration) {
        W ("  [WARN] the track is only {0:N2}s of the video's {1:N2}s - it will fall silent early." -f $wavInfo.Seconds, $media.Duration) "Yellow"
    }
    W "  converting wav -> wem (Wwise Vorbis)..." "Yellow"
    $Wsources = Join-Path $BuildWork 'wsources.xml'
    $WemOutDir = Join-Path $BuildWork 'wwise'
    New-Item -ItemType Directory -Path $WemOutDir -Force | Out-Null
    $escapedRoot = [Security.SecurityElement]::Escape($BuildWork)
    $xml = "<?xml version=`"1.0`" encoding=`"utf-8`"?>`n<ExternalSourcesList SchemaVersion=`"1`" Root=`"$escapedRoot`">`n  <Source Path=`"audio.wav`" Conversion=`"Vorbis Quality High`" Destination=`"audio`"/>`n</ExternalSourcesList>"
    [System.IO.File]::WriteAllText($Wsources, $xml, (New-Object System.Text.UTF8Encoding($false)))
    # migrate upgrades the project format IN PLACE and that upgrade cannot be undone
    # (measured: a project migrated to 2026's schema 139 can no longer be opened by
    # 2025.1.2). Run migrate/convert against a copy inside the output folder so the
    # package's own wwise-project\ is never rewritten.
    $wprojWork = Copy-WwiseProject -Project $wproj -WorkRoot $WemOutDir
    & $ww migrate $wprojWork --quiet
    if ($LASTEXITCODE -ne 0) { throw "Wwise migrate failed (exit $LASTEXITCODE)." }
    & $ww convert-external-source $wprojWork --platform Windows --source-file $Wsources --output $WemOutDir
    $WemFile = Join-Path $WemOutDir 'Windows\audio.wem'
    if ($LASTEXITCODE -ne 0 -or -not (Test-WemFile $WemFile)) {
        W "  [FATAL] wem conversion failed - check Wwise logs, or pass -Wem with a ready-made wem" "Red"; Stop-Script 1
    }
    W "  [OK]   wem: $WemFile" "Green"
}

# Do not overwrite a previously working patch until the new video passes verification.
W "" "Cyan"
W "[3/4] Verify (full-frame decode)..." "Yellow"
if (-not $binkDll) {
    W "  [SKIP] no bink2w64.dll - the video is NOT verified frame by frame." "Yellow"
} else {
    $BinkWorkDir = Join-Path $env:TEMP ("hd2_bink_" + $BuildId)
    New-Item -ItemType Directory -Path $BinkWorkDir | Out-Null
    Copy-Item -LiteralPath $BinkTest,$binkDll -Destination $BinkWorkDir
    $BinkWorkTest = Join-Path $BinkWorkDir 'binktest.exe'
    $decoded = $false
    & $BinkWorkTest $Bk2 | ForEach-Object {
        W $_ "DarkGray"
        if ($_ -ceq "HD2_DECODE_OK frames=$expectedFrames total=$expectedFrames" -and $expectedFrames -gt 0) {
            $decoded = $true
        }
    }
    $decodeExit = $LASTEXITCODE
    if ($decodeExit -ne 0 -or -not $decoded) {
        Reject-Bk2CacheHit
        W "  [FATAL] full-frame decode failed or incomplete. Check the decoder and binktest.exe." "Red"
        Move-FailedOutput -Dir $BuildWork -Reason "binktest incomplete or failed (exit $decodeExit)"
        Stop-Script 1
    }
    W "  [OK]   decode passed" "Green"
    if ($bk2Entry) {
        try {
            $verification = [ordered]@{
                Frames=$expectedFrames
                DecoderSHA256=(Get-ContentHash (Join-Path $BinkWorkDir 'bink2w64.dll'))
                VerifierSHA256=(Get-ContentHash $BinkWorkTest)
            }
            W "[cache] verified $expectedFrames frames with DLL SHA256=$($verification.DecoderSHA256) verifier SHA256=$($verification.VerifierSHA256)" "DarkGray"
        } catch { W "[cache] skipping bk2 cache: $($_.Exception.Message)" "Yellow" }
    }
}

W "" "Cyan"
W "[4/4] Packaging patch_$Num..." "Yellow"
$packDir = if ($automaticOut) { Join-Path $BuildWork 'package' } else { $Out }
$packageBytes = Measure-Hd2PackageBytes (Get-Item -LiteralPath $Base).Length (Get-Item -LiteralPath $V1).Length (Get-Item -LiteralPath $WemFile).Length $Bk2Lock.Length
$packBudget = $packageBytes
if ($Zip) { $packBudget += $packageBytes + 1MB }
Assert-Hd2SpaceBudget PACK (Get-Hd2VolumeSpace $packDir) $packBudget $packageBytes
& $py $MakePatchPy --wem $WemFile --v2 $Bk2 --v1 $V1 --base $Base --out $packDir --num $Num
if ($LASTEXITCODE -ne 0) { W "[FATAL] package failed" "Red"; Stop-Script 1 }

# Publish the whole default directory without overwriting another build.
# A concurrent writer can take a name between the initial check and the move.
if ($automaticOut) {
    while ($true) {
        if (-not (Test-Path -LiteralPath ($Out + '.zip'))) {
            try {
                [IO.Directory]::Move($packDir,$Out)
                break
            } catch [IO.IOException] {
                if (-not (Test-Path -LiteralPath $Out)) { throw }
            }
        }
        $Out = Join-Path $OutRoot "$dirName-$i"
        $i++
    }
}
$patchFile = Join-Path $Out "9ba626afa44a3aa3.patch_$Num"
$streamFile = $patchFile + '.stream'
$zipPath = $Out + '.zip'
if ($Zip) {
    $zipBudget = (Get-Item -LiteralPath $patchFile).Length + (Get-Item -LiteralPath $streamFile).Length + 1MB
    Assert-Hd2SpaceBudget ZIP (Get-Hd2VolumeSpace (Split-Path -Parent $zipPath)) $zipBudget 0L
    $zipTemp = Join-Path (Split-Path -Parent $zipPath) ("hd2-" + $BuildId + '.zip')
    try {
        Compress-Archive -LiteralPath $patchFile,$streamFile -DestinationPath $zipTemp
        [IO.File]::Move($zipTemp,$zipPath)
    } finally {
        if ([IO.File]::Exists($zipTemp)) { Remove-Item -LiteralPath $zipTemp -ErrorAction SilentlyContinue }
    }
}
W "" "Cyan"
# Give the requested package and ZIP first use of the available disk space.
if ($pendingAdapt.Entry) { Save-VideoCache $pendingAdapt.Entry $Video $videoHash }
if ($bk2Entry -and -not $bk2Hit -and $verification) {
    Save-VideoCache $bk2Entry $Bk2 '' $verification
}
# Capacity enforcement is best effort. A control error cannot invalidate
# a verified patch or turn a successful package operation into a failure.
if ($cacheDir -and (Test-Path -LiteralPath (Join-Path $cacheDir 'limit-gib.txt') -PathType Leaf)) {
    try {
        $statsLine = & (Join-Path $Tools 'cache-control.ps1') -Action Trim
        $stats = $statsLine -split '\|'
        if ($stats.Count -ne 9 -or $stats[0] -cne 'HD2_CACHE_STATS') { throw 'Invalid cache statistics.' }
        if ([long]$stats[6] -gt 0) { W "[cache] quota removed $($stats[6]) entries ($($stats[7]) bytes)" "DarkGray" }
        if ([long]$stats[8] -gt 0) { W "[cache] skipped $($stats[8]) busy or unsafe entries" "Yellow" }
    } catch { W "[cache] quota check skipped: $($_.Exception.Message)" "Yellow" }
}
W "=== done ===" "Green"
W ("  patch : " + $patchFile) "Green"
W ("  stream: " + $streamFile) "Green"
if ($Zip) { W ("  zip   : " + $zipPath) "Green" }
W ""
W "Install: copy both files into 'Helldivers 2\data\'." "White"
W "  - patch numbers must be 0..N with no gaps, or the mod is ignored." "White"

Stop-Script 0
