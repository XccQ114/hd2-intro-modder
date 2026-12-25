# Shared by build-mod.ps1 and tools/deps.ps1. Keep ASCII for PowerShell 5.1.
# Path.unlink(missing_ok=True) in intro-subtitles.py requires Python 3.8.
function Test-Hd2PythonRuntime([string]$Executable) {
    try {
        $banner = (& $Executable --version 2>&1)
        if ($LASTEXITCODE -ne 0 -or @($banner).Count -ne 1) { return $false }
        return ([string]$banner).Trim() -cmatch '^Python 3\.([0-9]+)\.[0-9]+(?:(?:a|b|rc)[0-9]+)?$' -and
            [int]$Matches[1] -ge 8
    } catch { return $false }
}

function Find-Hd2PythonRuntime([string]$DepsRoot) {
    # Try every executable, even when an obsolete version shadows a later one.
    $seen = @{}
    foreach ($name in 'python.exe','py.exe') {
        foreach ($command in Get-Command $name -CommandType Application -All -ErrorAction SilentlyContinue) {
            $path = $command.Source
            if (!$path -or $seen.ContainsKey($path)) { continue }
            $seen[$path] = $true
            if (Test-Hd2PythonRuntime $path) { return $path }
        }
    }
    # Only the version directory is a wildcard. A literal [12] in a parent
    # directory must never select the interpreter from its sibling 1 or 2.
    $programs = [WildcardPattern]::Escape((Join-Path $env:LOCALAPPDATA 'Programs\Python'))
    foreach ($lookup in @(
        @{ LiteralPath = Join-Path $DepsRoot 'python\python.exe' },
        @{ LiteralPath = Join-Path $env:LOCALAPPDATA 'Python\bin\python.exe' },
        @{ Path = $programs + '\*\python.exe' },
        @{ Path = 'C:\Python*\python.exe' },
        @{ Path = 'C:\Program Files\Python*\python.exe' },
        @{ Path = 'C:\Program Files (x86)\Python*\python.exe' }
    )) {
        foreach ($item in Get-Item @lookup -ErrorAction SilentlyContinue) {
            $path = $item.FullName
            if ($item.PSIsContainer -or $seen.ContainsKey($path)) { continue }
            $seen[$path] = $true
            if (Test-Hd2PythonRuntime $path) { return $path }
        }
    }
    return $null
}
