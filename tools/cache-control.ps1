# Windows PowerShell 5.1. The only managed root is the project's default cache.
[CmdletBinding(PositionalBinding = $false)]
param(
    [ValidateSet('Stats', 'Clear', 'SetLimit', 'Trim')][string]$Action,
    [ValidateSet('All', 'FFmpeg', 'BK2')][string]$Stage = 'All',
    [ValidatePattern('\A[0-9]{1,4}\z')][string]$LimitGiB
)

$ErrorActionPreference = 'Stop'
if (!$Action) { throw 'Specify -Action Stats, Clear, SetLimit or Trim.' }
if ($PSBoundParameters.ContainsKey('Stage') -and $Action -ne 'Clear') { throw '-Stage requires -Action Clear.' }
if ($Action -eq 'SetLimit') {
    if (!$PSBoundParameters.ContainsKey('LimitGiB') -or [int]$LimitGiB -gt 1024) { throw 'Specify -LimitGiB 0 through 1024.' }
} elseif ($PSBoundParameters.ContainsKey('LimitGiB')) {
    throw '-LimitGiB requires -Action SetLimit.'
}

. (Join-Path $PSScriptRoot 'scripts\cache.ps1')
$cacheRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\output\.hd2-cache-v1'))
$outputRoot = [IO.Path]::GetDirectoryName($cacheRoot)
$limitPath = Join-Path $cacheRoot 'limit-gib.txt'
$directoryChain = [Collections.Generic.List[string]]::new()
for ($directory = [IO.DirectoryInfo]::new($cacheRoot); $directory; $directory = $directory.Parent) {
    $directoryChain.Insert(0, $directory.FullName)
}

function Test-ControlRoot([switch]$Create) {
    foreach ($path in $directoryChain) {
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
            if (!$Create -or ($path -ne $outputRoot -and $path -ne $cacheRoot)) { return $false }
            [void][IO.Directory]::CreateDirectory($path)
            $attributes = [IO.File]::GetAttributes($path)
        }
        if (!($attributes -band [IO.FileAttributes]::Directory) -or
            ($attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "Unsafe cache directory: $path" }
    }
    return $true
}

function Get-ControlFile([string]$Path) {
    $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.LinkType) {
        throw "Unsafe cache file: $Path"
    }
    return $file
}

function Get-ControlKey([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-ControlLimit {
    try { [void][IO.File]::GetAttributes($limitPath) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return 0 }
    $file = Get-ControlFile $limitPath
    if ($file.Length -lt 1 -or $file.Length -gt 6) { throw 'Invalid cache limit file.' }
    $value = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($limitPath))
    if ($value -cnotmatch '\A[0-9]{1,4}(?:\r?\n)?\z' -or [int]$value -gt 1024) { throw 'Invalid cache limit file.' }
    return [int]$value
}

function Set-ControlLimit([int]$Limit) {
    if (!(Test-ControlRoot -Create)) { throw 'Cannot create the cache directory.' }
    [void](Get-ControlLimit)
    $temp = $limitPath + '.' + [guid]::NewGuid().ToString('N')
    $created = $false
    try {
        $stream = [IO.File]::Open($temp, 'CreateNew', 'Write')
        $created = $true
        try {
            $bytes = [Text.Encoding]::ASCII.GetBytes($Limit.ToString([Globalization.CultureInfo]::InvariantCulture))
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $stream.Dispose() }
        if (!(Test-ControlRoot)) { throw 'Cache directory disappeared.' }
        [void](Get-ControlLimit)
        if ([IO.File]::Exists($limitPath)) {
            [IO.File]::Replace($temp, $limitPath, [NullString]::Value)
        } else {
            [IO.File]::Move($temp, $limitPath)
        }
    } finally {
        if ($created -and (Test-ControlRoot)) { [IO.File]::Delete($temp) }
    }
}

function Get-ControlEntry([string]$Path, [string]$Stage, [string]$Key) {
    $file = Get-ControlFile $Path
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        $record = Read-VideoCacheRecord $reader
        if ($record.Id -isnot [string] -or $record.Id -cnotmatch '\A[0-9a-f]{32}\z' -or
            $record.Recipe -isnot [string] -or (Get-ControlKey $record.Recipe) -cne $Key -or
            !(Test-CacheHash $record.SHA256) -or ($record.Length -isnot [int] -and $record.Length -isnot [long]) -or
            $record.Length -le 0 -or $record.Length -ne ($reader.BaseStream.Length - $reader.BaseStream.Position) -or
            ($Stage -eq 'bk2' -and !(Test-CacheVerification $record.Verification))) { throw 'Invalid cache record.' }
        return [pscustomobject]@{
            Path = $Path; Stage = $Stage; Key = $Key; Id = $record.Id
            Length = $reader.BaseStream.Length; LastWriteTimeUtc = $file.LastWriteTimeUtc
        }
    } finally { $reader.Dispose() }
}

function Get-ControlInventory {
    $entries = [Collections.Generic.List[object]]::new()
    $skipped = 0
    if (Test-ControlRoot) {
        foreach ($path in [IO.Directory]::EnumerateFiles($cacheRoot)) {
            if ([IO.Path]::GetFileName($path) -cmatch '\A(ffmpeg|bk2)-([0-9a-f]{64})\.cache\z') {
                try { $entries.Add((Get-ControlEntry $path $Matches[1] $Matches[2])) }
                catch { $skipped++ }
            }
        }
    }
    return [pscustomobject]@{ Entries = $entries; Skipped = $skipped }
}

function Remove-ControlEntry($Entry) {
    return Invoke-CacheCommit $Entry {
        if (!(Test-ControlRoot)) { return $false }
        $current = Get-ControlEntry $Entry.Path $Entry.Stage $Entry.Key
        if ($current.Id -cne $Entry.Id -or $current.Length -ne $Entry.Length -or
            $current.LastWriteTimeUtc -ne $Entry.LastWriteTimeUtc) { return $false }
        if (!(Test-ControlRoot)) { return $false }
        [void](Get-ControlFile $Entry.Path)
        [IO.File]::Delete($Entry.Path)
        return $true
    }
}

function Get-ControlBytes($Entries) {
    $bytes = [long]0
    foreach ($entry in $Entries) { $bytes += $entry.Length }
    return $bytes
}

# Keep a settings update and its trim ordered with every management command.
# Per-entry locks separately coordinate deletion with cache publication.
$controlLock = @{ Key = 'Control_' + (Get-ControlKey $cacheRoot.ToUpperInvariant()) }
Invoke-CacheCommit $controlLock {
    if ($Action -eq 'SetLimit') { Set-ControlLimit ([int]$LimitGiB) }
    $limit = 0
    if (Test-ControlRoot) { $limit = Get-ControlLimit }
    $inventory = Get-ControlInventory
    $skipped = $inventory.Skipped
    $removed = 0
    $removedBytes = [long]0
    if ($Action -eq 'Clear' -or ($Action -in 'Trim', 'SetLimit' -and $limit -gt 0)) {
        $limitBytes = [long]$limit * 1GB
        $remaining = Get-ControlBytes $inventory.Entries
        foreach ($entry in ($inventory.Entries | Sort-Object LastWriteTimeUtc, Path)) {
            if ($Action -eq 'Clear') {
                if ($Stage -ne 'All' -and $Stage -ne $entry.Stage) { continue }
            } elseif ($remaining -le $limitBytes) { break }

            $deleted = $false
            try { $deleted = Remove-ControlEntry $entry } catch { }
            if ($deleted) {
                $remaining -= $entry.Length
                $removed++
                $removedBytes += $entry.Length
            } else {
                $skipped++
                if ($Action -ne 'Clear') { $remaining = Get-ControlBytes (Get-ControlInventory).Entries }
            }
        }
        $inventory = Get-ControlInventory
    }
    $ffmpeg = @($inventory.Entries | Where-Object Stage -eq 'ffmpeg')
    $bk2 = @($inventory.Entries | Where-Object Stage -eq 'bk2')
    'HD2_CACHE_STATS|{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f $ffmpeg.Count, (Get-ControlBytes $ffmpeg),
        $bk2.Count, (Get-ControlBytes $bk2), $limit, $removed, $removedBytes, $skipped
}
