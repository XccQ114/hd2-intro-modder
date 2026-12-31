# deps.ps1 - dependency detection and opt-in download helper for hd2-intro-modder.
#
# This script never downloads anything on its own. The GUI (or the user) must call it
# with -Download explicitly, which is how "user consent" is enforced.
#
# Modes (pick one):
#   -Check                                   detect every dependency, print JSON
#   -TestSources                             probe every download URL, print JSON
#   -Download -Which ffmpeg,python [-Source "id=url;id=url"]   fetch + extract those deps
#
# Download location policy:
#   project not on the system drive          -> <project>\deps
#   project on the system drive, other fixed drives exist
#                                            -> <other drive>\hd2-intro-modder-deps
#   project on the system drive, no other drive
#                                            -> <project>\deps   (nothing to avoid)
#
# Auto downloads only use sources in dependencies.json and require its SHA-256.
# Everything stays inside the deps root; the staged download is deleted afterwards.
#
# NOTE: keep this file pure ASCII. Windows PowerShell 5.1 reads BOM-less script files
# using the system ANSI code page, so non-ASCII text here breaks parsing. All Chinese
# user-facing text lives in the GUI (Hd2IntroModderGui.cs), keyed by the stable ids.

[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$TestSources,
    [switch]$Download,
    [string[]]$Which = @(),
    [string]$Source = "",
    [string]$DepsRoot = "",
    [int]$ProbeTimeoutSec = 25,
    [switch]$Lines
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# deps.ps1 lives in <project>\tools\
$ProjectRoot = Split-Path -Parent $PSScriptRoot
if (-not $ProjectRoot) { $ProjectRoot = $PSScriptRoot }

function Read-DepManifest([string]$Path) {
    $manifest = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    foreach ($id in 'python','ffmpeg') {
        $pin = $manifest.$id
        if ($pin.version -isnot [string] -or $pin.version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+\z' -or
            $pin.sha256 -isnot [string] -or $pin.sha256 -notmatch '^[0-9a-f]{64}\z' -or
            $pin.sources -isnot [array] -or !$pin.sources.Count) {
            throw "Invalid dependency pin for $id"
        }
        $v = $pin.version
        $allowed = if ($id -eq 'python') {
            "https://www.python.org/ftp/python/$v/python-$v-embed-amd64.zip"
            "https://mirrors.huaweicloud.com/python/$v/python-$v-embed-amd64.zip"
        } else {
            "https://github.com/GyanD/codexffmpeg/releases/download/$v/ffmpeg-$v-essentials_build.zip"
        }
        foreach ($url in $pin.sources) {
            if ($url -isnot [string] -or $allowed -cnotcontains $url) { throw "Invalid source for $id" }
        }
    }
    return $manifest
}
$DepManifest = Read-DepManifest (Join-Path $PSScriptRoot 'dependencies.json')
$PythonVersion = $DepManifest.python.version

# Several vendor sites answer a bare curl with 000/403 while working fine in a browser
# (measured: audiokinetic.com fails without this, answers 202 with it), so every probe
# carries a browser User-Agent.
$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'

# ---------------------------------------------------------------- paths

. (Join-Path $PSScriptRoot 'scripts\deps-root.ps1')
$DepsRoot = Get-DepsRoot -Project $ProjectRoot -Override $DepsRoot

# ---------------------------------------------------------------- finders
# These mirror the finders in build-mod.ps1, extended with the deps folder so that a
# dependency downloaded by this script is picked up by the generator on the next run.

. (Join-Path $PSScriptRoot 'scripts\encoder.ps1')

function Find-FfmpegPath {
    $cmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            (Join-Path $DepsRoot 'ffmpeg\bin\ffmpeg.exe'),
            'C:\Program Files\ffmpeg\bin\ffmpeg.exe',
            'C:\ffmpeg\bin\ffmpeg.exe'
        )) { if (Test-Path -LiteralPath $p) { return $p } }
    return $null
}

function Find-FfprobePath {
    $cmd = Get-Command ffprobe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            (Join-Path $DepsRoot 'ffmpeg\bin\ffprobe.exe'),
            'C:\Program Files\ffmpeg\bin\ffprobe.exe',
            'C:\ffmpeg\bin\ffprobe.exe'
        )) { if (Test-Path -LiteralPath $p) { return $p } }
    return $null
}

. (Join-Path $PSScriptRoot 'scripts\python-runtime.ps1')
function Find-PythonPath { return Find-Hd2PythonRuntime $DepsRoot }

function Find-WwiseConsolePath {
    $cmd = Get-Command WwiseConsole -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    # a path saved by a previous run
    try {
        $cfgFile = Join-Path $ProjectRoot 'config.json'
        if (Test-Path -LiteralPath $cfgFile) {
            $cfgObj = Get-Content -LiteralPath $cfgFile -Raw | ConvertFrom-Json
            $saved = [string]$cfgObj.wwise
            if ($saved -and (Test-Path -LiteralPath $saved)) { return $saved }
        }
    } catch { }
    foreach ($d in @((Join-Path $ProjectRoot 'Wwise'), 'C:\Audiokinetic', 'C:\Program Files\Audiokinetic', 'C:\Program Files (x86)\Audiokinetic')) {
        if (Test-Path -LiteralPath $d) {
            $hit = Get-ChildItem -LiteralPath $d -Recurse -Filter 'WwiseConsole.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    }
    # keep this in step with Find-WwiseConsole in build-mod.ps1: Wwise Launcher installs
    # anywhere, and the dependency panel used to report [MISS] for a perfectly good install.
    try {
        $ws = New-Object -ComObject WScript.Shell
        foreach ($ld in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory'), [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('CommonPrograms'))) {
            if (-not $ld -or -not (Test-Path -LiteralPath $ld)) { continue }
            foreach ($lnk in @(Get-ChildItem -LiteralPath $ld -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
                try {
                    $target = [string]$ws.CreateShortcut($lnk.FullName).TargetPath
                    if (-not $target) { continue }
                    $td = Split-Path -Parent $target
                    if (-not $td -or -not (Test-Path -LiteralPath $td)) { continue }
                    $direct = Join-Path $td 'WwiseConsole.exe'
                    if (Test-Path -LiteralPath $direct) { return $direct }
                } catch { }
            }
        }
    } catch { }
    foreach ($drv in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        if (-not $drv.Root) { continue }
        $p = Join-Path $drv.Root 'Audiokinetic'
        if (Test-Path -LiteralPath $p) {
            $hit = Get-ChildItem -LiteralPath $p -Recurse -Filter 'WwiseConsole.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    }
    return $null
}

function Get-WwiseMajorPath {
    # Mirrors Get-WwiseMajor in build-mod.ps1: the installed Wwise major decides which
    # bundled project can be used, because an older Wwise cannot open a project that a
    # newer one has already upgraded.
    $exe = Find-WwiseConsolePath
    if (-not $exe) { return 0 }
    try {
        $m = [regex]::Match([string](Get-Item -LiteralPath $exe).VersionInfo.FileVersion, '^(\d{4})')
        if ($m.Success) { return [int]$m.Groups[1].Value }
    } catch { }
    return 0
}

function Find-WprojPath {
    $cfgFile = Join-Path $ProjectRoot 'config.json'
    if (Test-Path -LiteralPath $cfgFile) {
        try {
            $j = Get-Content -LiteralPath $cfgFile -Raw | ConvertFrom-Json
            if ($j.wproj -and (Test-Path -LiteralPath $j.wproj)) { return [string]$j.wproj }
        } catch { }
    }
    # Two projects ship with the package; prefer the one matching the installed major.
    $major = Get-WwiseMajorPath
    $bundled = @()
    if ($major -ge 2026) { $bundled += (Join-Path $ProjectRoot 'wwise-project\intro-convert-2026\intro-convert.wproj') }
    $bundled += (Join-Path $ProjectRoot 'wwise-project\intro-convert\intro-convert.wproj')
    foreach ($b in $bundled) { if (Test-Path -LiteralPath $b) { return $b } }
    $hit = Get-ChildItem -LiteralPath $ProjectRoot -Recurse -Filter '*.wproj' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    return $null
}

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

function Find-Hd2GameDirPath {
    $cfgFile = Join-Path $ProjectRoot 'config.json'
    if (Test-Path -LiteralPath $cfgFile) {
        try {
            $j = Get-Content -LiteralPath $cfgFile -Raw | ConvertFrom-Json
            if ($j.gameDir -and (Test-Path -LiteralPath (Join-Path ([string]$j.gameDir) 'bin\bink2w64.dll'))) {
                return [string]$j.gameDir
            }
        } catch { }
    }
    foreach ($lib in (Get-SteamLibraryRoots)) {
        $d = Join-Path $lib 'steamapps\common\Helldivers 2'
        if (Test-Path -LiteralPath (Join-Path $d 'bin\bink2w64.dll')) { return $d }
    }
    $mmCfg = Join-Path $env:LOCALAPPDATA 'Helldivers2ModManager\settings.json'
    if (Test-Path -LiteralPath $mmCfg) {
        try {
            $j = Get-Content -LiteralPath $mmCfg -Raw | ConvertFrom-Json
            if ($j.GameDirectory -and (Test-Path -LiteralPath (Join-Path ([string]$j.GameDirectory) 'bin\bink2w64.dll'))) {
                return [string]$j.GameDirectory
            }
        } catch { }
    }
    $drives = @()
    try { $drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | ForEach-Object { $_.DeviceID }) } catch { }
    foreach ($drv in $drives) {
        foreach ($rel in @('SteamLibrary', 'Steam', 'Program Files (x86)\Steam', 'Program Files\Steam', 'steam', 'Games\Steam')) {
            $d = Join-Path $drv (Join-Path $rel 'steamapps\common\Helldivers 2')
            if (Test-Path -LiteralPath (Join-Path $d 'bin\bink2w64.dll')) { return $d }
        }
    }
    return $null
}

# ---------------------------------------------------------------- dependency table

function Get-DepSpecs {
    return @(
        [PSCustomObject]@{
            id        = 'radvideo64'
            name      = 'RAD Video Tools'
            required  = $true
            auto      = $false
            condition = 'Always required - the video encoder (bink2c)'
            note      = 'Commercial software, free to use. The vendor only ships an interactive installer, so it cannot be fetched automatically - please install it manually.'
            url       = 'https://www.radgametools.com/bnkdown.htm'
            sources   = @()
            detect    = 'radvideo64'
        },
        [PSCustomObject]@{
            id        = 'python'
            name      = 'Python 3.8+'
            required  = $true
            auto      = $true
            condition = 'Always required - packages the patch container'
            note      = 'The embeddable build is enough: the project scripts only use the standard library.'
            url       = $DepManifest.python.sources[0]
            sources   = $DepManifest.python.sources
            detect    = 'python'
        },
        [PSCustomObject]@{
            id        = 'ffmpeg'
            name      = 'ffmpeg + ffprobe'
            required  = $true
            auto      = $true
            condition = 'Probes source streams, adapts video and extracts source audio as stereo PCM'
            note      = 'Without it a low-resolution source produces a mod that shows corrupted video in game, and a high-resolution source takes so long it will not finish.'
            url       = $DepManifest.ffmpeg.sources[0]
            sources   = $DepManifest.ffmpeg.sources
            detect    = 'ffmpeg'
        },
        [PSCustomObject]@{
            id        = 'wwise'
            name      = 'Wwise (WwiseConsole.exe)'
            required  = $true
            auto      = $false
            condition = 'Required by the default flow - converts the audio into the .wem the game reads'
            note      = 'Needs a free Audiokinetic account and the Wwise Launcher, so it cannot be fetched automatically. If you already have a ready-made .wem you can pass -Wem to skip it.'
            url       = 'https://www.audiokinetic.com/download/'
            sources   = @()
            detect    = 'wwise'
        },
        [PSCustomObject]@{
            id        = 'binkdll'
            name      = 'bink2w64.dll (taken from your game)'
            required  = $true
            auto      = $false
            condition = 'Extended RAD output requires the game DLL even with a supplied WEM. Only the legacy format can skip full-frame verification with a supplied WEM and an available notice video.'
            note      = 'Commercial DLL, not redistributed. The script reads the copy your Helldivers 2 install already has.'
            url       = ''
            sources   = @()
            detect    = 'binkdll'
        }
    )
}

function Get-DepStatus {
    param($Spec)
    $path = $null
    switch ($Spec.detect) {
        'radvideo64' { $path = Find-Radvideo64Path $ProjectRoot }
        'python' { $path = Find-PythonPath }
        'ffmpeg' {
            $f = Find-FfmpegPath
            if ($f -and (Find-FfprobePath)) { $path = $f }
        }
        'wwise' { $path = Find-WwiseConsolePath }
        'binkdll' {
            $g = Find-Hd2GameDirPath
            if ($g) {
                $dll = Join-Path $g 'bin\bink2w64.dll'
                if (Test-Path -LiteralPath $dll) { $path = $dll }
            }
        }
    }
    $status = [PSCustomObject]@{
        id        = $Spec.id
        name      = $Spec.name
        required  = $Spec.required
        auto      = $Spec.auto
        condition = $Spec.condition
        note      = $Spec.note
        url       = $Spec.url
        sources   = $Spec.sources
        installed = [bool]$path
        path      = $(if ($path) { $path } else { '' })
    }
    if ($Spec.id -eq 'radvideo64') {
        # File metadata and a digest only. A dependency check never runs RAD.
        $identity = $null
        if ($path) {
            try { $identity = Get-ToolIdentity $path }
            catch { $status.installed = $false }
        }
        $rad = Get-RadCompatibility $identity
        $status | Add-Member NoteProperty radVersion $rad.Version
        $status | Add-Member NoteProperty radStatus $rad.Status
    }
    return $status
}

# ---------------------------------------------------------------- network helpers

function Get-CurlExe {
    $p = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    throw 'Windows system curl.exe is required.'
}

function Test-UrlReachable {
    param([string]$Url, [int]$TimeoutSec = 25, [switch]$InfoPage)
    $curl = Get-CurlExe
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $code = ''
    $prev = $ErrorActionPreference
    # curl writes diagnostics to stderr; with ErrorActionPreference=Stop PowerShell turns
    # that into a terminating NativeCommandError, so relax it around the call.
    $ErrorActionPreference = 'Continue'
    try {
        # --ssl-no-revoke: a reachability probe must not fail just because the machine
        # cannot fetch the certificate revocation list (measured on a machine where the
        # CDN answered 202 only once revocation checking was skipped). Scoped to the
        # probe on purpose - Invoke-DepFetch keeps the strict default so a real download
        # still validates the chain.
        $code = (& $curl -q -sS -L --proto '=https' --ssl-no-revoke -o NUL -w '%{http_code}' --max-time $TimeoutSec -r 0-0 -A $UserAgent $Url 2>$null | Out-String).Trim()
    } catch { $code = 'error' }
    finally { $ErrorActionPreference = $prev }
    $sw.Stop()
    $ok = ($code -eq '200' -or $code -eq '206')
    # 429 = the mirror is reachable but throttling us right now (measured on the Huawei
    # Cloud python mirror after repeated probes). Another mirror or a later retry works,
    # so this must not read as "unreachable".
    if (-not $ok -and $code -eq '429') { $ok = $true }
    if (-not $ok -and $InfoPage) {
        # An info page only has to open in a browser. Vendors behind a CDN routinely answer
        # scripted probes with 202/403 while the page itself is perfectly usable.
        # 000 is excluded explicitly: it means curl never got a response at all, and "000"
        # would otherwise match the three-digit pattern and be reported as reachable.
        if ($code -match '^\d{3}$' -and $code -ne '000' -and $code -ne '404' -and $code -ne '410') { $ok = $true }
    }
    [PSCustomObject]@{
        url  = $Url
        http = $code
        ms   = [int]$sw.Elapsed.TotalMilliseconds
        ok   = $ok
    }
}

function Invoke-DepFetch {
    param([string]$Url, [string]$Destination)
    $curl = Get-CurlExe
    if (Test-Path -LiteralPath $Destination) { throw 'Download destination already exists.' }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = -1
    try {
        # -sS: no progress meter (it goes to stderr and used to abort the whole script),
        # but still report real errors. Progress is echoed by the caller instead.
        # -A: the same browser UA the probe uses. Without it a mirror could answer the
        # reachability probe (which sends a UA) with 200 and then reject the real download.
        & $curl -q --proto '=https' --proto-redir '=https' -L --fail --retry 2 --connect-timeout 20 --max-time 3600 -sS -A $UserAgent -o $Destination $Url 2>&1 | Out-Null
        $code = $LASTEXITCODE
    } catch {
        $code = -1
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($code -ne 0) { return $false }
    return ((Test-Path -LiteralPath $Destination) -and ((Get-Item -LiteralPath $Destination).Length -gt 0))
}

# ---------------------------------------------------------------- extract + install

function Get-DepAttributes([string]$Path) {
    try { $attributes = [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException] { return $null }
    catch [IO.DirectoryNotFoundException] { return $null }
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked dependency path: $Path" }
    return $attributes
}

function Assert-DepDirectory([string]$Path) {
    $dir = [IO.DirectoryInfo]::new($Path)
    if ($dir.Parent) { Assert-DepDirectory $dir.Parent.FullName }
    $attributes = Get-DepAttributes $dir.FullName
    if ($null -ne $attributes -and !($attributes -band [IO.FileAttributes]::Directory)) {
        throw "Expected dependency directory: $Path"
    }
}

function Assert-DepTree([string]$Path) {
    foreach ($item in [IO.DirectoryInfo]::new($Path).GetFileSystemInfos()) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked dependency entry: $item" }
        if ($item.Attributes -band [IO.FileAttributes]::Directory) { Assert-DepTree $item.FullName }
    }
}

function Remove-DepScratch([string]$Root, [string]$Path) {
    # Only the exact random directory created by this invocation, never a glob.
    if ([IO.Path]::GetDirectoryName($Path).TrimEnd('\') -ne $Root.TrimEnd('\') -or
        [IO.Path]::GetFileName($Path) -cnotmatch '^_(stage|download)_[0-9a-f]{32}\z') {
        throw 'Unexpected scratch path.'
    }
    Assert-DepDirectory $Path
    if ([IO.Directory]::Exists($Path)) {
        Assert-DepTree $Path
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

function Restore-DepSwitch([string]$Destination, [string]$Kind) {
    # Caller holds the install lock. Only a nonce can come from the journal.
    # Never accept stored paths, search for a backup, or delete a directory.
    $pending = $Destination + '.install.pending'
    if ($null -eq (Get-DepAttributes $pending)) { return }
    $prefix = 'hd2-deps-v1/' + $Kind + '/'
    $file = [IO.FileInfo]::new($pending)
    if (!$file.Exists -or $file.Length -ne ($prefix.Length + 32) -or
        [IO.File]::ReadAllText($pending) -cnotmatch ('^' + $prefix + '([a-f0-9]{32})\z')) {
        throw "Invalid install journal. Preserved $pending"
    }
    $backup = $Destination + '.previous-' + $Matches[1]
    Assert-DepDirectory $Destination
    Assert-DepDirectory $backup
    if (![IO.Directory]::Exists($Destination)) {
        if (![IO.Directory]::Exists($backup)) { throw "Missing previous dependency. Preserved $pending" }
        Assert-DepTree $backup
        [IO.Directory]::Move($backup, $Destination)
        Write-Host "[deps] restored previous $Kind installation."
    }
    # A live directory means the first rename never ran, rollback succeeded,
    # or promotion already completed. Preserve it and any previous directory.
    [IO.File]::Delete($pending)
}

function Publish-DepDirectory([ValidateSet('python','ffmpeg')][string]$Kind, [string]$Payload) {
    $root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DepsRoot)
    $relative = if ($Kind -eq 'python') { 'python' } else { 'ffmpeg\bin' }
    $destination = Join-Path $root $relative
    Assert-DepDirectory $destination
    if ($Payload) {
        $Payload = [IO.Path]::GetFullPath($Payload)
        $prefix = $root.TrimEnd('\') + '\'
        if (!$Payload.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
            $Payload.Substring($prefix.Length) -cnotmatch '^_stage_[0-9a-f]{32}(\\|\z)') {
            throw 'Unexpected dependency payload path.'
        }
        Assert-DepDirectory $Payload
    }
    if (!$Payload -and $null -eq (Get-DepAttributes ($destination + '.install.pending'))) {
        if ([IO.Directory]::Exists($destination)) { Assert-DepTree $destination }
        return
    }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
    $lock = [IO.FileStream]::new(($destination + '.install.lock'), [IO.FileMode]::CreateNew,
        [IO.FileAccess]::Write, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
    try {
        Restore-DepSwitch $destination $Kind
        if ([IO.Directory]::Exists($destination)) { Assert-DepTree $destination }
        # The only no-payload path through the lock is journal recovery.
        if (!$Payload) { return $true }
        if (![IO.Directory]::Exists($destination)) {
            [IO.Directory]::Move($Payload, $destination)
            return
        }
        # Make a complete, flushed journal visible before the first rename.
        # A hard stop before publication leaves only inert, unreferenced data.
        $token = [guid]::NewGuid().ToString('N')
        $backup = $destination + '.previous-' + $token
        $pending = $destination + '.install.pending'
        $temp = $pending + '-' + $token
        $bytes = [Text.Encoding]::ASCII.GetBytes("hd2-deps-v1/$Kind/$token")
        $journal = [IO.File]::Open($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $journal.Write($bytes, 0, $bytes.Length)
            $journal.Flush($true)
        } finally { $journal.Dispose() }
        [IO.File]::Move($temp, $pending)
        try {
            [IO.Directory]::Move($destination, $backup)
            [IO.Directory]::Move($Payload, $destination)
        } catch {
            Restore-DepSwitch $destination $Kind
            throw
        }
        [IO.File]::Delete($pending)
        Write-Host "[deps] previous directory saved at $backup"
    } finally { $lock.Dispose() }
}

function Expand-VerifiedDependency([string]$ZipPath, [string]$Stage, [string]$Expected) {
    if ($Expected -notmatch '^[0-9a-f]{64}\z') { throw 'Missing or invalid SHA-256 pin.' }
    Assert-DepDirectory ([IO.Path]::GetDirectoryName($ZipPath))
    if ([IO.File]::GetAttributes($ZipPath) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Refusing linked archive.'
    }
    # Hash and unpack the same open handle. Do not even create the extraction
    # directory until the digest matches the trusted local manifest.
    $stream = [IO.File]::OpenRead($ZipPath)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $actual = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
        finally { $sha.Dispose() }
        if ($actual -ne $Expected) { throw "SHA-256 mismatch. Expected $Expected, got $actual" }
        $stream.Position = 0
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read)
        try { [IO.Compression.ZipFileExtensions]::ExtractToDirectory($archive, $Stage) }
        finally { $archive.Dispose() }
    } finally { $stream.Dispose() }
}

function Install-Dep {
    param([ValidateSet('ffmpeg','python')][string]$Kind, [string]$ZipPath)
    $root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DepsRoot)
    Assert-DepDirectory $root
    $stage = Join-Path $root ('_stage_' + [guid]::NewGuid().ToString('N'))
    if (Test-Path -LiteralPath $stage) { throw 'Staging directory already exists.' }
    try {
        try {
            Expand-VerifiedDependency $ZipPath $stage $DepManifest.$Kind.sha256
        } catch {
            Write-Host ('[deps] verification or extraction failed: ' + $_.Exception.Message)
            return $null
        }
        Assert-DepTree $stage
        if ($Kind -eq 'ffmpeg') {
            $exe = Get-ChildItem -LiteralPath $stage -Recurse -Filter 'ffmpeg.exe' -File |
                Select-Object -First 1
            if (!$exe) { Write-Host '[deps] missing ffmpeg.exe'; return $null }
            $payload = $exe.Directory.FullName
            $destination = Join-Path $root 'ffmpeg\bin'
            $required = @('ffmpeg.exe','ffprobe.exe')
        } else {
            $payload = $stage
            $destination = Join-Path $root 'python'
            $version = [version]$PythonVersion
            $stem = 'python' + $version.Major + $version.Minor
            $required = @('python.exe', "$stem.dll", "$stem.zip")
        }
        # Check the bundled layout without executing a program from the archive.
        foreach ($name in $required) {
            $file = [IO.FileInfo]::new((Join-Path $payload $name))
            if (!$file.Exists -or !$file.Length -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Write-Host "[deps] missing or invalid $name"
                return $null
            }
        }
        Publish-DepDirectory $Kind $payload
        return (Join-Path $destination $required[0])
    } finally {
        Remove-DepScratch $root $stage
    }
}

# ---------------------------------------------------------------- modes

function Invoke-Check {
    $specs = Get-DepSpecs
    $statuses = @()
    foreach ($s in $specs) { $statuses += Get-DepStatus -Spec $s }
    [PSCustomObject]@{
        projectRoot   = $ProjectRoot
        depsRoot      = $DepsRoot
        pythonVersion = $PythonVersion
        wproj         = $(if (Find-WprojPath) { Find-WprojPath } else { '' })
        gameDir       = $(if (Find-Hd2GameDirPath) { Find-Hd2GameDirPath } else { '' })
        deps          = $statuses
    } | ConvertTo-Json -Depth 6
}

function Invoke-TestSources {
    $specs = Get-DepSpecs
    $out = @()
    foreach ($s in $specs) {
        $urls = @()
        $kind = 'info'
        if ($s.auto -and $s.sources.Count -gt 0) { $urls = $s.sources; $kind = 'download' }
        elseif ($s.url) { $urls = @($s.url) }
        if ($urls.Count -eq 0) { continue }
        $probes = @()
        foreach ($u in $urls) { $probes += (Test-UrlReachable -Url $u -TimeoutSec $ProbeTimeoutSec -InfoPage:(-not $s.auto)) }
        $out += [PSCustomObject]@{ id = $s.id; name = $s.name; kind = $kind; probes = $probes }
    }
    [PSCustomObject]@{
        depsRoot  = $DepsRoot
        checkedAt = (Get-Date).ToString('s')
        results   = $out
    } | ConvertTo-Json -Depth 6
}

function Invoke-DownloadDeps([ref]$Succeeded) {
    $specs = Get-DepSpecs
    # powershell.exe -File passes a comma list as one string. Native PowerShell
    # callers can also supply a string array. Validate the whole selection first.
    $selected = @()
    $invalid = !$Which.Count
    if ($invalid) { Write-Host '[deps] -Which requires at least one dependency.' }
    foreach ($item in $Which) {
        foreach ($part in ([string]$item).Split(',')) {
            $id = $part.Trim()
            $spec = $specs | Where-Object { $_.id -eq $id } | Select-Object -First 1
            if (!$id -or !$spec -or !$spec.auto) {
                $invalid = $true
                if (!$id) { Write-Host '[deps] empty dependency in -Which.' }
                elseif (!$spec) { Write-Host ('[deps] unknown dependency: ' + $id) }
                else { Write-Host ('[deps] ' + $spec.name + ' cannot be downloaded automatically, install it manually: ' + $spec.url) }
            } elseif ($selected.id -notcontains $spec.id) {
                $selected += $spec
            }
        }
    }
    # The GUI sends id=url pairs. A preference can only reorder pinned sources.
    $overrideMap = @{}
    if ($Source) {
        foreach ($pair in ($Source -split ';')) {
            $k,$v = $pair.Trim() -split '=', 2
            $pref = $specs | Where-Object { $_.id -eq $k -and $_.auto }
            if (!$pref -or $overrideMap.ContainsKey($k) -or $pref.sources -cnotcontains $v) {
                Write-Host '[deps] Invalid or unlisted download source.'
                $invalid = $true
                break
            }
            $overrideMap[$k] = $v
        }
    }
    if ($invalid) {
        if ($null -ne $Succeeded) { $Succeeded.Value = $false }
        Write-Host ('[[DEPS_RESULT]]' + ([PSCustomObject]@{ depsRoot = $DepsRoot; results = @() } | ConvertTo-Json -Compress))
        return
    }

    $root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DepsRoot)
    Assert-DepDirectory $root
    [void][IO.Directory]::CreateDirectory($root)
    $downloadDir = Join-Path $root ('_download_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $downloadDir -ErrorAction Stop | Out-Null
    try { $done = @(Invoke-DepDownloads $downloadDir $overrideMap $selected) }
    finally { Remove-DepScratch $root $downloadDir }
    if ($null -ne $Succeeded) {
        $Succeeded.Value = ($done.Count -eq $selected.Count -and $done.Count -gt 0 -and !($done | Where-Object { !$_.ok }))
    }
    Write-Host ('[[DEPS_RESULT]]' + ([PSCustomObject]@{ depsRoot = $DepsRoot; results = $done } | ConvertTo-Json -Depth 5 -Compress))
}

function Invoke-DepDownloads($downloadDir, $overrideMap, $specs) {
    foreach ($spec in $specs) {
        $id = $spec.id
        try {
            Invoke-SingleDep $downloadDir $overrideMap $spec
        } catch {
            Write-Host ("[deps] $id failed: " + $_.Exception.Message)
            [PSCustomObject]@{ id = $id; ok = $false; skipped = $false; path = '' }
        }
    }
}

function Invoke-SingleDep($downloadDir, $overrideMap, $spec) {
    $id = $spec.id
    # Explicit -Download only. Restore before detection, even if offline.
    $recovered = Publish-DepDirectory $id
    if ($recovered -or !$overrideMap.ContainsKey($id)) {
        $current = Get-DepStatus -Spec $spec
        if ($current.installed) {
            Write-Host ('[deps] ' + $spec.name + ' already present, skipped.')
            return [PSCustomObject]@{ id = $id; ok = $true; skipped = $true; path = $current.path }
        }
    }

    $tryList = @()
    if ($overrideMap.ContainsKey($id)) { $tryList += $overrideMap[$id] }
    foreach ($u in $spec.sources) { if ($tryList -notcontains $u) { $tryList += $u } }

    $installed = $null
    foreach ($u in $tryList) {
        Assert-DepDirectory $downloadDir
        $zip = Join-Path $downloadDir ($id + '-' + [guid]::NewGuid().ToString('N') + '.zip')
        Write-Host ('[deps] downloading ' + $spec.name + ' from ' + $u)
        if (Invoke-DepFetch -Url $u -Destination $zip) {
            Write-Host ('[deps] fetched ' + [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1) + ' MB, verifying SHA-256...')
            $installed = Install-Dep -Kind $id -ZipPath $zip
            if ($installed) { break }
            Write-Host '[deps] archive rejected.'
        } else {
            Write-Host '[deps] mirror unreachable or download failed, trying next mirror.'
        }
    }
    return [PSCustomObject]@{
        id      = $id
        ok      = [bool]$installed
        skipped = $false
        path    = $(if ($installed) { $installed } else { '' })
    }
}

# ---------------------------------------------------------------- line format
# The GUI parses these instead of JSON: the C# compiler shipped with .NET Framework
# 4.x targets C# 5 and has no JSON reader, and pulling in System.Web.Extensions just
# for this would add a build dependency. Split each field at the first '=' only.

function Format-CheckLines {
    $specs = Get-DepSpecs
    Write-Host ('CHECK|projectRoot=' + $ProjectRoot + '|depsRoot=' + $DepsRoot +
        '|pythonVersion=' + $PythonVersion +
        '|wproj=' + $(if (Find-WprojPath) { Find-WprojPath } else { '' }) +
        '|gameDir=' + $(if (Find-Hd2GameDirPath) { Find-Hd2GameDirPath } else { '' }) +
        '|depsRoot64=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($DepsRoot)))
    foreach ($s in $specs) {
        $st = Get-DepStatus -Spec $s
        $extra = ''
        if ($st.id -eq 'radvideo64') {
            $extra = '|radVersion=' + $st.radVersion + '|radStatus=' + $st.radStatus
        }
        Write-Host ('DEP|id=' + $st.id + '|name=' + $st.name +
            '|installed=' + $(if ($st.installed) { '1' } else { '0' }) +
            '|auto=' + $(if ($st.auto) { '1' } else { '0' }) +
            '|condition=' + $st.condition +
            '|note=' + $st.note +
            '|url=' + $st.url +
            '|path=' + $st.path +
            '|path64=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$st.path)) +
            '|sources=' + ($st.sources -join ';') + $extra)
    }
}

function Format-TestLines {
    $specs = Get-DepSpecs
    foreach ($s in $specs) {
        # Downloadable deps expose their mirrors; the others expose the official page the
        # user must visit by hand. Both are worth probing: someone who cannot reach the
        # RAD / Wwise page should find that out here, not after a failed install attempt.
        $urls = @()
        $kind = 'info'
        if ($s.auto -and $s.sources.Count -gt 0) { $urls = $s.sources; $kind = 'download' }
        elseif ($s.url) { $urls = @($s.url) }
        if ($urls.Count -eq 0) { continue }
        foreach ($u in $urls) {
            $r = Test-UrlReachable -Url $u -TimeoutSec $ProbeTimeoutSec -InfoPage:(-not $s.auto)
            Write-Host ('SRC|id=' + $s.id + '|url=' + $r.url + '|http=' + $r.http +
                '|ms=' + $r.ms + '|ok=' + $(if ($r.ok) { '1' } else { '0' }) + '|kind=' + $kind)
        }
    }
}

# ---------------------------------------------------------------- dispatch

if ($Check) { if ($Lines) { Format-CheckLines } else { Invoke-Check }; return }
if ($TestSources) { if ($Lines) { Format-TestLines } else { Invoke-TestSources }; return }
if ($Download) {
    $succeeded = $false
    Invoke-DownloadDeps ([ref]$succeeded)
    if (!$succeeded) { exit 1 }
    exit 0
}

Write-Host 'deps.ps1 - hd2-intro-modder dependency helper'
Write-Host '  -Check                                          detect dependencies'
Write-Host '  -TestSources                                    probe download mirrors'
Write-Host '  -Download -Which ffmpeg,python [-Source id=url;id=url]   download + extract'
Write-Host ''
Write-Host 'Add -Lines to -Check / -TestSources for the machine-readable line format.'
