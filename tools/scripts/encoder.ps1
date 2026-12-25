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
