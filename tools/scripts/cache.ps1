# Local, disposable video cache. One file per entry: a length-prefixed UTF-8
# JSON record followed by the payload. Publish both together on the same volume.
function New-VideoCacheEntry([string]$Directory, [string]$Stage, $Recipe) {
    $json = ConvertTo-Json -InputObject $Recipe -Compress -Depth 10
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($json))
        $key = [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
    return [pscustomobject]@{
        Stage=$Stage; Key=$key; Recipe=$json; RestoredId=$null
        Path=(Join-Path $Directory "$Stage-$key.cache")
    }
}

function New-Bk2CacheEntry([string]$Directory, [string]$InputHash, $Encoder) {
    $recipe = [ordered]@{
        InputSHA256=$InputHash; Encoder=$Encoder; Command='bink2c'; Switch=$RadSwitch
    }
    # Keep existing standard L2 keys. An extended build must never reuse an
    # entry made under the earlier, standard-only policy for the same encoder.
    $compatibility = Get-RadCompatibility $Encoder
    if ($compatibility.Status -ceq 'EXTENDED') { $recipe.ExpectedFlags = $compatibility.ExpectedFlags }
    return New-VideoCacheEntry $Directory 'bk2' $recipe
}

# This record describes the original validation only. The current build must
# always run its own header and full decode checks, even with identical tools.
function Test-CacheHash($Value) {
    return ($Value -is [string] -and $Value -cmatch '\A[0-9a-f]{64}\z')
}

function Test-CacheVerification($Record) {
    $frames = $Record.Frames
    return (($frames -is [int] -or $frames -is [long] -or $frames -is [uint32]) -and
        $frames -gt 0 -and $frames -le [uint32]::MaxValue -and
        (Test-CacheHash $Record.DecoderSHA256) -and (Test-CacheHash $Record.VerifierSHA256))
}

function Read-VideoCacheRecord($Reader) {
    $size = $Reader.ReadInt32()
    if ($size -lt 1 -or $size -gt 65536) { throw 'bad record length' }
    return ([Text.Encoding]::UTF8.GetString($Reader.ReadBytes($size)) | ConvertFrom-Json)
}

# Serialize only the final rename and conditional eviction for the same key.
# Never hold this lock during a media copy, encode or decode.
function Invoke-CacheCommit($Entry, [scriptblock]$Commit) {
    $mutex = [Threading.Mutex]::new($false, ('Local\HD2Cache_' + $Entry.Key))
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(3000) }
        catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'cache entry is busy' }
        & $Commit
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Remove-RejectedVideoCache($Entry) {
    if (-not $Entry.RestoredId -or $Entry.Stage -ne 'bk2' -or
        [IO.Path]::GetFileName($Entry.Path) -cne "bk2-$($Entry.Key).cache") { return }
    try {
        Invoke-CacheCommit $Entry {
            $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Entry.Path))
            try { $current = Read-VideoCacheRecord $reader } finally { $reader.Dispose() }
            if ($Entry.RestoredId.Equals($current.Id)) { Remove-Item -LiteralPath $Entry.Path -ErrorAction Stop }
        }
    } catch {
        Write-Host "[cache] eviction skipped: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Restore-VideoCache($Entry, [string]$Destination) {
    if (-not $Entry) { return }
    $outputFile = $null
    $temp = "$Destination.partial"
    try {
        if (-not [IO.File]::Exists($Entry.Path)) {
            Write-Host "[cache] $($Entry.Stage) miss"
            return
        }
        $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Entry.Path))
        try {
            $meta = Read-VideoCacheRecord $reader
            # PowerShell compares by coercing the right operand to the left
            # operand's type. A JSON boolean must never compare equal to a recipe.
            if ($meta.Id -isnot [string] -or $meta.Id -cnotmatch '\A[0-9a-f]{32}\z' -or
                $meta.Recipe -isnot [string] -or -not $Entry.Recipe.Equals($meta.Recipe) -or
                -not (Test-CacheHash $meta.SHA256) -or
                ($meta.Length -isnot [int] -and $meta.Length -isnot [long]) -or
                $meta.Length -le 0 -or $meta.Length -ne ($reader.BaseStream.Length - $reader.BaseStream.Position)) {
                throw 'wrong recipe or incomplete payload'
            }
            if ($Entry.Stage -eq 'bk2' -and -not (Test-CacheVerification $meta.Verification)) {
                throw 'missing decode record'
            }
            $outputFile = [IO.File]::Open($temp, 'CreateNew', 'Write')
            try { $reader.BaseStream.CopyTo($outputFile, 1MB) } finally { $outputFile.Dispose() }
        } finally { $reader.Dispose() }
        $hash = Get-ContentHash $temp
        if ($hash -cne $meta.SHA256) { throw 'SHA256 mismatch' }
        [IO.File]::Move($temp, $Destination)
        $Entry.RestoredId = $meta.Id
        Write-Host "[cache] $($Entry.Stage) hit (SHA256 checked)"
        return $hash
    } catch {
        Write-Host "[cache] $($Entry.Stage) miss: $($_.Exception.Message)" -ForegroundColor Yellow
    } finally {
        if ($outputFile) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}

function Save-VideoCache($Entry, [string]$Source, [string]$Hash, $Verification) {
    if (-not $Entry) { return }
    $temp = $Entry.Path + '.' + [guid]::NewGuid().ToString('N')
    try {
        if ($Entry.Stage -eq 'bk2' -and -not (Test-CacheVerification $Verification)) {
            throw 'missing decode record'
        }
        $payload = [IO.File]::OpenRead($Source)
        try {
            if ($payload.Length -le 0) { throw 'empty payload' }
            if (-not $Hash) { $Hash = Get-ContentHash $Source }
            $meta = [ordered]@{
                Id=[guid]::NewGuid().ToString('N')
                Recipe=$Entry.Recipe; Length=$payload.Length; SHA256=$Hash; Verification=$Verification
            }
            $json = ConvertTo-Json -InputObject $meta -Depth 6 -Compress
            $header = [Text.Encoding]::UTF8.GetBytes($json)
            if ($header.Length -gt 65536) { throw 'record too large' }
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Entry.Path))
            $file = [IO.File]::Open($temp, 'CreateNew', 'Write')
            try {
                $file.Write([BitConverter]::GetBytes($header.Length), 0, 4)
                $file.Write($header, 0, $header.Length)
                $payload.CopyTo($file, 1MB)
            } finally { $file.Dispose() }
        } finally { $payload.Dispose() }
        Invoke-CacheCommit $Entry {
            if ([IO.File]::Exists($Entry.Path)) {
                [IO.File]::Replace($temp, $Entry.Path, "$temp.old")
            } else {
                [IO.File]::Move($temp, $Entry.Path)
            }
        }
        Write-Host "[cache] $($Entry.Stage) stored"
    } catch {
        Write-Host "[cache] $($Entry.Stage) write skipped: $($_.Exception.Message)" -ForegroundColor Yellow
    } finally {
        Remove-Item -LiteralPath $temp,"$temp.old" -Force -ErrorAction SilentlyContinue
    }
}

function Get-FFmpegIdentity([string]$Path) {
    $identity = Get-ToolIdentity $Path
    # Many Windows builds have no FileVersion. Include linked library versions.
    $version = & $Path -version
    if ($LASTEXITCODE -ne 0 -or -not $version) { throw "Cannot query $Path version" }
    $identity.Runtime = @($version | Where-Object { $_ -match '^(ffmpeg |ffprobe |lib)' })
    return $identity
}

function New-AdaptCacheEntry([string]$Directory, [string]$SourceHash, $Tools, $Options) {
    $drivers = @()
    if ($Options -contains 'h264_nvenc') {
        try {
            $drivers = @(Get-CimInstance Win32_VideoController -Property Name,DriverVersion,PNPDeviceID -ErrorAction Stop |
                Sort-Object PNPDeviceID | ForEach-Object { "$($_.PNPDeviceID)|$($_.Name)|$($_.DriverVersion)" })
            if (-not $drivers.Count) { throw 'no video controller identity' }
        } catch {
            Write-Host "[cache] skipping NVENC cache: $($_.Exception.Message)" -ForegroundColor Yellow
            return
        }
    }
    return New-VideoCacheEntry $Directory 'ffmpeg' ([ordered]@{
        SourceSHA256=$SourceHash; Tools=$Tools; Options=$Options; Drivers=$drivers; Container='mp4'
    })
}
