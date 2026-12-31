# Shared by dependency detection, the build and the standalone encoder.
$RadSwitch = '/V6344'

function Find-Radvideo64Path([string]$ProjectRoot) {
    $cmd = Get-Command radvideo64.exe -CommandType Application -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
            (Join-Path $ProjectRoot 'radvideo64.exe'),
            (Join-Path $ProjectRoot 'RADVideo\radvideo64.exe'),
            (Join-Path $ProjectRoot 'tools\radvideo64.exe'),
            'C:\Program Files\RAD Video Tools\radvideo64.exe',
            'C:\Program Files (x86)\RAD Video Tools\radvideo64.exe',
            'C:\Program Files\RADVideo\radvideo64.exe',
            'C:\Program Files (x86)\RADVideo\radvideo64.exe'
        )) { if (Test-Path -LiteralPath $p -PathType Leaf) { return $p } }
    return $null
}

function Get-ContentHash([string]$Path) {
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
    if ($hash -notmatch '^[0-9a-f]{64}$') { throw "Cannot hash $Path" }
    return $hash.ToLowerInvariant()
}

function Get-ToolIdentity([string]$Path) {
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    $version = [string]$file.VersionInfo.FileVersion
    if (-not $version) { $version = 'unknown' }
    return [ordered]@{ Path=$file.FullName; Version=$version; SHA256=(Get-ContentHash $file.FullName) }
}

function Format-EncoderIdentity($Identity) {
    return "$($Identity.Version) [$($Identity.SHA256.Substring(0, 12))]"
}

# This file is also used by the standalone packager. Only a complete, known
# identity can select the extended format. No wildcard, prefix or date range.
function Get-RadBuildHistory {
    $path = Join-Path $PSScriptRoot '..\rad-builds.json'
    $rows = [IO.File]::ReadAllText($path) | ConvertFrom-Json
    $seen = @{}
    if (!$rows) { throw 'Empty RAD build manifest.' }
    foreach ($row in $rows) {
        if ($row.version -isnot [string] -or $row.version -cnotmatch '^[0-9]{4}\.(?:0[1-9]|1[0-2])\z' -or
            $row.sha256 -isnot [string] -or $row.sha256 -cnotmatch '^[a-f0-9]{64}\z' -or
            $seen.ContainsKey($row.sha256) -or $row.flags -isnot [string] -or
            $row.flags -cnotin '0x00040012','0x08040012' -or
            ($row.flags -ceq '0x08040012' -and $row.version -cnotin '2026.11','2026.12')) {
            throw 'Invalid RAD build manifest.'
        }
        $seen[$row.sha256] = $true
    }
    return $rows
}

function Get-RadCompatibility($Identity) {
    $version = 'unknown'
    $status = 'UNTESTED'
    if ($Identity -and $Identity.Version -is [string] -and
        $Identity.Version -cmatch '^[0-9]{4}\.(?:0[1-9]|1[0-2])(?:\.[0-9]{1,5}){0,2}\z') {
        $version = $Identity.Version
        if ($Identity.SHA256 -is [string] -and $Identity.SHA256 -match '^[a-fA-F0-9]{64}\z') {
            foreach ($build in Get-RadBuildHistory) {
                if ($version -ceq $build.Version -and $Identity.SHA256 -eq $build.SHA256) {
                    $status = if ($build.Flags -ceq '0x00040012') { 'VERIFIED' } else { 'EXTENDED' }
                    break
                }
            }
        }
    }
    $flags = if ($status -eq 'EXTENDED') { [uint32]0x08040012 } else { [uint32]0x40012 }
    [pscustomobject]@{Version=$version; Status=$status; ExpectedFlags=$flags}
}

function Get-RadAdvice($Compatibility) {
    switch ($Compatibility.Status) {
        'EXTENDED' {
            return ("RAD $($Compatibility.Version) uses extended KB2n (0x08040012). " +
                    'The game DLL and full-frame verification are required, including with -Wem.')
        }
        'VERIFIED' { return 'Tested encoder build. Output validation still applies.' }
        default { return 'Untested encoder build. Only the standard KB2n header can pass preflight.' }
    }
}

# Check extended layout before passing any video to the native library. The
# verifier also checks EVERY index entry and decodes every frame. Offsets are
# relative to the start of this BK2, even when embedded in a patch stream.
function Assert-RadExtendedHeader {
    param([Parameter(Mandatory)][IO.Stream]$Stream, [Parameter(Mandatory)][uint32]$Frames,
          [long]$Offset=0, [long]$Length=$Stream.Length)
    $save = $Stream.Position
    try {
        if (!$Frames -or $Frames -gt 1000000 -or $Offset -lt 0 -or $Length -lt 88 -or
            $Offset -gt ($Stream.Length - $Length)) { throw 'Invalid extended BK2 bounds.' }
        $Stream.Position = $Offset
        $reader = [IO.BinaryReader]::new($Stream,[Text.Encoding]::ASCII,$true)
        try {
            $header = $reader.ReadBytes(80)
            if ($header.Length -ne 80 -or [Text.Encoding]::ASCII.GetString($header,0,4) -cne 'KB2n' -or
                [BitConverter]::ToUInt32($header,4) + 8L -ne $Length -or
                [BitConverter]::ToUInt32($header,8) -ne $Frames -or
                [BitConverter]::ToUInt32($header,16) -ne $Frames -or
                [BitConverter]::ToUInt32($header,36) -ne 0x08040012 -or
                [BitConverter]::ToUInt32($header,40) -gt 1) { throw 'Invalid extended KB2n header.' }
            foreach ($pos in 20,24,28,32) {
                $field = [BitConverter]::ToUInt32($header,$pos)
                if (!$field -or ($pos -le 24 -and $field -gt 32767)) { throw 'Invalid extended BK2 video parameters.' }
            }
            # RAD can multiplex the selected source track. Its 12 bytes
            # of track descriptors follow the 32-byte KB2n extension.
            $index = 80L + 12L * [BitConverter]::ToUInt32($header,40)
            $Stream.Position = $Offset + $index
            $start = $index + 4L * ($Frames + 1L)
            $largest = [BitConverter]::ToUInt32($header,12)
            if ($start -ge $Length -or !$largest -or $largest -gt ($Length - $start) -or
                ($reader.ReadUInt32() -band 4294967292L) -ne $start) { throw 'Invalid extended BK2 frame index.' }
            $Stream.Position = $Offset + $start - 4
            if (($reader.ReadUInt32() -band 4294967292L) -ne $Length) { throw 'Invalid extended BK2 final offset.' }
        } finally { $reader.Dispose() }
    } finally { $Stream.Position = $save }
}

function Test-RadDecodeProof([string[]]$Lines, [uint32]$Frames, [int]$ExitCode) {
    if ($ExitCode -ne 0 -or !$Frames) { return $false }
    $text = @($Lines | Where-Object { $_ -ne '' })
    $markers = @($text -cmatch '^HD2_DECODE_')
    return $markers.Count -eq 1 -and $markers[0] -ceq "HD2_DECODE_OK frames=$Frames total=$Frames" -and
        $text[-1] -ceq $markers[0]
}
