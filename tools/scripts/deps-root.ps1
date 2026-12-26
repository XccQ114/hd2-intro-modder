# Shared by deps.ps1 and build-mod.ps1. Selection is read-only.
# Only an explicit download can recover a pending transaction.
function Test-Hd2DepNode([string]$Path, [switch]$Directory) {
    try { $attrs = [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException] { return $false }
    catch [IO.DirectoryNotFoundException] { return $false }
    if (($attrs -band [IO.FileAttributes]::ReparsePoint) -or
        [bool]($attrs -band [IO.FileAttributes]::Directory) -ne [bool]$Directory) {
        throw [IO.IOException]::new("Unsafe dependency path: $Path")
    }
    return $true
}

function Get-Hd2DepRootState([string]$Path) {
    # Check ancestors before accessing children. Never recurse into an
    # unrelated folder, search old backups by wildcard, or run an executable.
    $dir = [IO.DirectoryInfo]::new($Path)
    $parents = @()
    while ($dir) { $parents = @($dir.FullName) + $parents; $dir = $dir.Parent }
    $state = @{ Pending=0; Installed=0 }
    foreach ($parent in $parents) {
        if (!(Test-Hd2DepNode $parent -Directory)) {
            if ($parent -eq $parents[0]) { throw [IO.IOException]::new('Dependency drive unavailable.') }
            return $state
        }
    }
    [void](Test-Hd2DepNode "$Path\.deps-ok")
    [void](Test-Hd2DepNode "$Path\ffmpeg" -Directory)
    foreach ($kind in 'python','ffmpeg') {
        if ($kind -eq 'python') {
            $dest = "$Path\python"
            $required = 'python.exe','python312.dll','python312.zip'
        } else {
            $dest = "$Path\ffmpeg\bin"
            $required = 'ffmpeg.exe','ffprobe.exe'
        }
        $live = Test-Hd2DepNode $dest -Directory
        $journal = $dest + '.install.pending'
        $prefix = "hd2-deps-v1/$kind/"
        if ((Test-Hd2DepNode $journal) -and [IO.FileInfo]::new($journal).Length -eq ($prefix.Length + 32) -and
            [IO.File]::ReadAllText($journal) -cmatch ('^' + $prefix + '([a-f0-9]{32})\z')) {
            $backup = Test-Hd2DepNode ($dest + '.previous-' + $Matches[1]) -Directory
            if ($live -or $backup) { $state.Pending++ }
        }
        if (!$live) { continue }
        $complete = $true
        foreach ($name in $required) {
            $file = "$dest\$name"
            if (!(Test-Hd2DepNode $file) -or ![IO.FileInfo]::new($file).Length) { $complete = $false }
        }
        if ($complete) { $state.Installed++ }
    }
    return $state
}

function Get-DepsRoot {
    param([string]$Project, [string]$Override)
    if ($Override) {
        # Respect the directory confirmed by the caller. Never silently switch
        # drives if it has since become unsafe.
        # Allow ordinary relative paths and fully qualified drive paths.
        if ($Override -match '^[\\/]' -or ($Override.Contains(':') -and
            $Override -notmatch '^[A-Za-z]:[\\/][^:]*\z')) { throw 'Invalid dependency override.' }
        $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Override)
        if ($path -notmatch '^[A-Za-z]:\\.') { throw 'Expected a local dependency directory.' }
        [void](Get-Hd2DepRootState $path)
        return $path
    }
    if (!$Project -or ![IO.Path]::IsPathRooted($Project)) { throw 'Expected an absolute project path.' }
    $local = [IO.Path]::Combine($Project, 'deps')
    if (!$env:SystemDrive -or [IO.Path]::GetPathRoot($Project).TrimEnd('\') -ne $env:SystemDrive) {
        [void](Get-Hd2DepRootState $local)
        return $local
    }

    # A project on the system drive may already have local dependencies from
    # when no other fixed drive was available. Include it as the last fallback.
    $candidates = @([pscustomobject]@{ Path=$local; Free=-1L })
    try { $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop) }
    catch { $disks = @() }
    foreach ($disk in $disks) {
        $id = [string]$disk.DeviceID
        if ($id -notmatch '^[A-Za-z]:\z' -or $id -eq $env:SystemDrive) { continue }
        $candidates += [pscustomobject]@{ Path=($id + '\hd2-intro-modder-deps'); Free=[long]$disk.FreeSpace }
    }
    $choices = foreach ($candidate in $candidates) {
        try { $state = Get-Hd2DepRootState $candidate.Path }
        catch [IO.IOException] { continue }
        catch [UnauthorizedAccessException] { continue }
        # Ties between existing installations must also survive space changes.
        [pscustomobject]@{
            Path=$candidate.Path
            Pending=$state.Pending
            Installed=$state.Installed
            Free=$(if ($state.Pending -or $state.Installed) { 0L } else { $candidate.Free })
        }
    }
    if (!$choices) { throw 'No safe dependency directory available.' }
    $winner = $choices | Sort-Object @{Expression='Pending';Descending=$true},
        @{Expression='Installed';Descending=$true}, @{Expression='Free';Descending=$true}, Path |
        Select-Object -First 1
    return $winner.Path
}
