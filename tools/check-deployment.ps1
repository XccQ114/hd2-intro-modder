#Requires -Version 5.1
# SPDX-License-Identifier: CC-BY-NC-4.0
# Read-only comparison of HD2MM's opening patch sources and the game's data folder.
[CmdletBinding(PositionalBinding = $false)]
param(
    [ValidateNotNullOrEmpty()][string]$GameDir,
    [ValidateNotNullOrEmpty()][string]$ManagerData,
    [ValidateNotNullOrEmpty()][string]$ManagerDir,
    [ValidateNotNullOrEmpty()][string]$Patch,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$bundle = '9ba626afa44a3aa3'
$patchPattern = '\A9ba626afa44a3aa3\.patch_([0-9]+)(\.stream)?\z'

function ConvertTo-LocalPath([string]$Path, [switch]$RequireAbsolute) {
    if ($RequireAbsolute -and $Path -notmatch '\A[A-Za-z]:[\\/]') { throw 'Expected an absolute local path.' }
    $provider = $null
    $drive = $null
    $value = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem' -or $value -notmatch '\A[A-Za-z]:\\[^:]*\z') { throw 'Expected a local filesystem path.' }
    $value = [IO.Path]::GetFullPath($value)
    if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($value)).DriveType -ne 'Fixed') { throw 'Expected a fixed local drive.' }
    return $value
}

function Get-PathKind([string]$Path, [ref]$Reason) {
    $suffix = [regex]::Match($Path, '[. ](?=\\|\z)')
    if ($suffix.Success) {
        if ($Reason) {
            $Reason.Value = if ($suffix.Value -eq ' ') { 'a path component has a trailing space (U+0020)' }
                else { 'a path component has a trailing dot (U+002E)' }
        }
        return 'unsafe'
    }
    $root = [IO.Path]::GetPathRoot($Path)
    $current = $root
    $parts = @($Path.Substring($root.Length).Split('\') | Where-Object { $_ })
    if (!$parts.Count) { return 'directory' }
    try {
        for ($i = 0; $i -lt $parts.Count; $i++) {
            $current = [IO.Path]::Combine($current, $parts[$i])
            $attributes = [IO.File]::GetAttributes($current)
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
                if ($Reason) { $Reason.Value = 'the path includes a reparse point' }
                return 'unsafe'
            }
            if (!($attributes -band [IO.FileAttributes]::Directory)) {
                if ($Reason) { $Reason.Value = 'the path contains a file where a directory is expected' }
                if ($i -eq $parts.Count - 1) { return 'file' }
                return 'unsafe'
            }
        }
        return 'directory'
    } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
        if ($Reason) { $Reason.Value = 'the path is no longer available' }
        return 'missing'
    } catch {
        if ($Reason) { $Reason.Value = 'the directory metadata is unreadable' }
        return 'unreadable'
    }
}

function Add-SkippedFolderNote($Notes, [ref]$Count, [string]$Name, [string]$Reason) {
    $Count.Value++
    if ($Count.Value -gt 8) { return }
    $label = [regex]::Replace($Name, '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', '?')
    if ($label.Length -gt 96) { $label = $label.Substring(0, 76) + '...' + $label.Substring($label.Length - 17) }
    # A truncation boundary can split a UTF-16 surrogate pair.
    $label = [regex]::Replace($label, '[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]', '?')
    $Notes.Add("Skipped HD2MM directory [$label] because $Reason.")
}

function Read-LocalText([string]$Path, [int]$MaxBytes) {
    if ((Get-PathKind $Path) -ne 'file') { throw 'A settings or metadata file is unavailable or unsafe.' }
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($stream.Length -gt $MaxBytes) { throw 'A metadata file exceeds the size limit.' }
        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true), $true)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Find-Install($Settings) {
    if ($GameDir) {
        $root = ConvertTo-LocalPath $GameDir
        if ((Get-PathKind (Join-Path $root 'data')) -ne 'directory') { throw 'The specified game root has no accessible, ordinary data directory.' }
        return @{ Path = $root; Source = 'argument' }
    }
    if ($Settings.GameDirectory -is [string]) {
        try {
            $root = ConvertTo-LocalPath $Settings.GameDirectory -RequireAbsolute
            if ((Get-PathKind (Join-Path $root 'data')) -eq 'directory') { return @{ Path = $root; Source = 'manager-settings' } }
        } catch { }
    }

    $steamRoots = @()
    foreach ($key in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        try {
            $steam = Get-ItemProperty -LiteralPath $key
            $steamRoots += @($steam.SteamPath, $steam.InstallPath) | Where-Object { $_ }
        } catch { }
    }
    foreach ($programs in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if ($programs) { $steamRoots += Join-Path $programs 'Steam' }
    }
    $libraries = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($candidate in $steamRoots) {
        try {
            $steam = ConvertTo-LocalPath $candidate -RequireAbsolute
            if ((Get-PathKind $steam) -ne 'directory') { continue }
            if (!$libraries.Add($steam)) { continue }
            $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
            if ((Get-PathKind $vdf) -eq 'file') {
                $text = Read-LocalText $vdf 1MB
                foreach ($match in [regex]::Matches($text, '"path"\s*"([^"\r\n]+)"')) {
                    try { [void]$libraries.Add((ConvertTo-LocalPath ($match.Groups[1].Value.Replace('\\', '\')) -RequireAbsolute)) } catch { }
                }
            }
        } catch { }
    }
    $installs = @($libraries | ForEach-Object { Join-Path $_ 'steamapps\common\Helldivers 2' } | Where-Object {
        (Get-PathKind (Join-Path $_ 'data')) -eq 'directory' -and (Get-PathKind (Join-Path $_ 'bin\helldivers2.exe')) -eq 'file'
    })
    if ($installs.Count -gt 1) { throw 'Multiple Steam installations found. Specify -GameDir.' }
    if ($installs.Count -eq 1) { return @{ Path = $installs[0]; Source = 'steam' } }
    throw 'No local game installation found. Specify -GameDir or an HD2MM -ManagerDir.'
}

function Read-PatchContents($File) {
    # Legacy TOC layout from src/parse-patch.py. Read descriptors, not payloads.
    $reader = [IO.BinaryReader]::new($File, [Text.Encoding]::ASCII, $true)
    try {
        if ($File.Length -lt 72 -or $reader.ReadUInt32() -ne 4026531857) { throw 'Unrecognized patch header.' }
        $types = [long]$reader.ReadUInt32()
        $entries = [long]$reader.ReadUInt32()
        $start = 72L + 32L * $types
        $end = $start + 80L * $entries
        if (!$types -or $types -gt $entries -or $entries -gt 100000 -or $end -gt $File.Length) { throw 'Invalid patch TOC bounds.' }
        $typeCounts = @{}
        for ($i = 0; $i -lt $types; $i++) {
            $File.Position = 80L + 32L * $i
            $type = $reader.ReadUInt64().ToString('x16')
            $count = $reader.ReadUInt64()
            if (!$count -or $count -gt $entries -or $typeCounts.ContainsKey($type)) { throw 'Invalid patch resource types.' }
            $typeCounts[$type] = [long]$count
        }
        $textIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $video = $false
        $videoHasStream = $false
        $onlyText = $true
        $streamEnd = 0L
        for ($i = 0; $i -lt $entries; $i++) {
            $offset = $start + 80L * $i
            $File.Position = $offset
            $id = $reader.ReadUInt64().ToString('x16')
            $type = $reader.ReadUInt64().ToString('x16')
            $tocOffset = $reader.ReadUInt64()
            $streamOffset = $reader.ReadUInt64()
            $File.Position = $offset + 56L
            $tocSize = $reader.ReadUInt32()
            $streamSize = $reader.ReadUInt32()
            $gpuSize = $reader.ReadUInt32()
            if (!$typeCounts.ContainsKey($type) -or $typeCounts[$type] -le 0 -or
                ($tocSize -and ($tocSize -gt $File.Length -or $tocOffset -lt $end -or $tocOffset -gt ($File.Length - [long]$tocSize))) -or
                ($streamSize -and $streamOffset -gt ([long]::MaxValue - [long]$streamSize))) { throw 'Invalid patch resource bounds.' }
            $typeCounts[$type]--
            if ($streamSize) { $streamEnd = [Math]::Max($streamEnd, [long]$streamOffset + [long]$streamSize) }

            if ($type -ceq '0d972bab10b40fd3' -and $tocSize -and !$streamSize -and !$gpuSize) {
                [void]$textIds.Add($id)
            } else {
                $onlyText = $false
                if ($type -ceq '5ee65304478f8db5' -and $id -ceq 'c4038098ec6384ab') {
                    if ($video) { throw 'Duplicate opening video resource.' }
                    $video = $true
                    $videoHasStream = $streamSize -gt 0
                }
            }
        }
        if (@($typeCounts.Values | Where-Object { $_ }).Count) { throw 'Patch resource counts disagree.' }
        $kind = if ($video) { 'opening' } elseif ($onlyText) { 'text-only' } else { 'other' }
        return [pscustomobject]@{
            kind = $kind; textTables = @($textIds | Sort-Object); streamEnd = $streamEnd; videoHasStream = $videoHasStream
        }
    } finally { $reader.Dispose() }
}

function New-Pair([string]$Path, [string]$Slot, [string]$Location) {
    $streamPath = $Path + '.stream'
    $patchKind = Get-PathKind $Path
    $streamKind = Get-PathKind $streamPath
    $pair = [pscustomobject][ordered]@{
        slot = $Slot; location = $Location; state = 'incomplete'; patchState = $patchKind; streamState = $streamKind
        content = 'unrecognized'; textTables = @()
        patchPath = $Path; streamPath = $streamPath; patchHash = $null; streamHash = $null
    }
    $patchFile = $null
    $streamFile = $null
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        if ($patchKind -eq 'file') { $patchFile = [IO.File]::OpenRead($Path) }
        if ($patchFile -and $patchFile.Length) {
            $contents = Read-PatchContents $patchFile
            $pair.content = $contents.kind
            $pair.textTables = @($contents.textTables)
            if ($pair.content -eq 'other' -and !$pair.textTables.Count) {
                $pair.state = 'unassessed'
                return $pair
            }
            $patchFile.Position = 0
            $pair.patchHash = [BitConverter]::ToString($sha.ComputeHash($patchFile)).Replace('-', '').ToLowerInvariant()
        } elseif ($patchFile) { $pair.patchState = 'empty' }
        if ($streamKind -eq 'file' -and $pair.content -ne 'text-only') { $streamFile = [IO.File]::OpenRead($streamPath) }
        if ($streamFile -and $streamFile.Length) {
            $pair.streamHash = [BitConverter]::ToString($sha.ComputeHash($streamFile)).Replace('-', '').ToLowerInvariant()
        } elseif ($streamFile) { $pair.streamState = 'empty' }
        if ($pair.content -eq 'text-only') {
            if ($streamKind -eq 'missing') { $pair.state = 'complete' }
            elseif ($streamKind -eq 'file') { $pair.state = 'unexpected-stream' }
            else { $pair.state = 'unknown' }
        } elseif ($pair.content -eq 'other') { $pair.state = 'unassessed' }
        elseif ($pair.content -eq 'opening' -and $contents.videoHasStream -and $pair.streamHash -and $streamFile.Length -ge $contents.streamEnd) {
            $pair.state = 'complete'
        }
        elseif (@($patchKind, $streamKind) -match '^(unsafe|unreadable)$') { $pair.state = 'unknown' }
    } catch { $pair.state = 'unknown' }
    finally {
        if ($streamFile) { $streamFile.Dispose() }
        if ($patchFile) { $patchFile.Dispose() }
        $sha.Dispose()
    }
    return $pair
}

function Get-Pairs([string]$Directory, [string]$Location) {
    if ((Get-PathKind $Directory) -ne 'directory') { throw 'A patch directory became unavailable or unsafe.' }
    $names = @{}
    foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($Directory, "$bundle.patch_*")) {
        $leaf = [IO.Path]::GetFileName($path)
        if ($leaf -match $patchPattern) {
            $slot = $Matches[1]
            $patchPath = if ($Matches[2]) { $path.Substring(0, $path.Length - 7) } else { $path }
            $names[$slot] = $patchPath
        }
    }
    foreach ($slot in ($names.Keys | Sort-Object Length, @{Expression={$_}})) {
        New-Pair $names[$slot] $slot $Location
    }
}

function Get-NormalGuid($Value) {
    $id = [guid]::Empty
    if ($Value -is [string] -and [guid]::TryParseExact($Value, 'D', [ref]$id)) { return $id.ToString('D') }
    return $null
}

function Test-EqualPair($Left, $Right) {
    return ($Left.state -eq 'complete' -and $Right.state -eq 'complete' -and
        $Left.content -ceq $Right.content -and
        $Left.patchHash -ceq $Right.patchHash -and $Left.streamHash -ceq $Right.streamHash)
}

function Test-EqualComponent($Left, $Right) {
    if ($Left.content -eq 'text-only' -or $Right.content -eq 'text-only') { return $false }
    return (($Left.patchHash -and $Left.patchHash -ceq $Right.patchHash) -or
        ($Left.streamHash -and $Left.streamHash -ceq $Right.streamHash))
}

function Get-TextOverlap($Patches) {
    $owners = @{}
    foreach ($pair in $Patches) {
        foreach ($id in $pair.textTables) {
            if (!$owners.ContainsKey($id)) { $owners[$id] = 0 }
            $owners[$id]++
        }
    }
    return @($owners.Keys | Where-Object { $owners[$_] -gt 1 } | Sort-Object)
}

function Get-TextLanguage([string]$Id) {
    # Resource IDs from intro-subtitles.py. The read-only checker runs without Python.
    switch ($Id) {
        '0f4d232e1ea74c41' { 'Simplified Chinese [zh-CN]' }
        '1c978e745545d8ae' { 'English (United States) [en-US]' }
        '0603a65953e81b5a' { 'Traditional Chinese [zh-TW]' }
        '74c0cfd909201bf7' { 'English (United Kingdom) [en-GB]' }
        '81d0e1f8a3d8887a' { 'French [fr-FR]' }
        'ee9a3247ca3509e0' { 'Italian [it-IT]' }
        '71bf1225053c786a' { 'German [de-DE]' }
        '4433547ad1883346' { 'Spanish (Spain) [es-ES]' }
        '8f70f696b046349a' { 'Spanish (Latin America) [es-419]' }
        '2b0286662e27738c' { 'Portuguese (Portugal) [pt-PT]' }
        '45de54dde958bb4e' { 'Portuguese (Brazil) [pt-BR]' }
        'e292a8332afdfc61' { 'Japanese [ja-JP]' }
        'c720e98c3dbb76b4' { 'Korean [ko-KR]' }
        '2424b67e8e29634c' { 'Polish [pl-PL]' }
        '429f0aeb683cda41' { 'Russian [ru-RU]' }
        default { 'unknown language' }
    }
}

function Get-Deployment {
    $notes = [Collections.Generic.List[string]]::new()
    $risk = [Collections.Generic.List[string]]::new()
    $settings = $null
    $defaultManager = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Helldivers2ModManager' }
    $manager = if ($ManagerData) { ConvertTo-LocalPath $ManagerData } elseif ($defaultManager) { ConvertTo-LocalPath $defaultManager }
    $settingsRoot = if ($ManagerDir) { ConvertTo-LocalPath $ManagerDir } else { $manager }
    if ($settingsRoot) {
        $settingsFile = Join-Path $settingsRoot 'settings.json'
        $settingsKind = Get-PathKind $settingsFile
        if ($settingsKind -ne 'missing') {
            try { $settings = Read-LocalText $settingsFile 1MB | ConvertFrom-Json }
            catch { $notes.Add('HD2MM settings are unreadable or unsupported.') }
        }
        if (!$ManagerData -and $settings.StorageDirectory) {
            try { $manager = ConvertTo-LocalPath $settings.StorageDirectory -RequireAbsolute }
            catch {
                $manager = $null
                $notes.Add('The configured HD2MM storage path is unavailable or unsafe.')
            }
        }
    }

    $install = Find-Install $settings
    $gameData = Join-Path $install.Path 'data'
    $diskPairs = @(Get-Pairs $gameData 'game')

    $reference = $null
    if ($Patch) {
        $referencePath = ConvertTo-LocalPath $Patch
        if ([IO.Path]::GetFileName($referencePath) -notmatch $patchPattern -or $Matches[2]) {
            throw ('-Patch must point to a ' + $bundle + '.patch_N file.')
        }
        $reference = New-Pair $referencePath $Matches[1] 'reference'
        if ($reference.patchState -eq 'missing') { throw 'The reference patch does not exist.' }
        if ($reference.state -ne 'complete') { $notes.Add('The reference patch pair is incomplete or unreadable.') }
    }

    $providers = [Collections.Generic.List[object]]::new()
    $enabled = @{}
    $managerState = 'unavailable'
    $catalogComplete = $false
    $skippedFolders = 0
    $mods = if ($manager) { Join-Path $manager 'Mods' }
    $reason = ''
    $modsKind = if ($mods) { Get-PathKind $mods ([ref]$reason) } else { 'missing' }
    if ($modsKind -eq 'directory') {
        $managerState = 'available'
        $catalogComplete = $true
        try {
            $raw = Read-LocalText (Join-Path $manager 'enabled.json') 4MB
            if (!$raw.TrimStart().StartsWith('[')) { throw 'Expected an HD2MM enabled array.' }
            foreach ($record in (ConvertFrom-Json $raw)) {
                $id = Get-NormalGuid $record.Guid
                if (!$id -or $record.Enabled -isnot [bool]) {
                    $managerState = 'partial'
                    if ($id) { $enabled[$id] = $null }
                } elseif ($enabled.ContainsKey($id)) {
                    $managerState = 'partial'
                    $enabled[$id] = $null
                } else { $enabled[$id] = $record.Enabled }
            }
        } catch { $managerState = 'unknown' }
        try { $folders = @([IO.Directory]::EnumerateDirectories($mods) | Sort-Object) }
        catch {
            $folders = @()
            Add-SkippedFolderNote $notes ([ref]$skippedFolders) 'Mods' 'the directory could not be listed'
        }
        foreach ($folder in $folders) {
            $folderName = [IO.Path]::GetFileName($folder)
            if ((Get-PathKind $folder ([ref]$reason)) -ne 'directory') {
                Add-SkippedFolderNote $notes ([ref]$skippedFolders) $folderName $reason
                continue
            }
            $scanName = $folderName
            try {
                $pairs = @(Get-Pairs $folder 'mod-root')
                $dataFolder = Join-Path $folder 'data'
                $dataKind = Get-PathKind $dataFolder ([ref]$reason)
                $scanName = "$folderName\data"
                if ($dataKind -eq 'directory') { $pairs += @(Get-Pairs $dataFolder 'mod-data') }
                elseif ($dataKind -ne 'missing') { Add-SkippedFolderNote $notes ([ref]$skippedFolders) $scanName $reason }
            } catch {
                Add-SkippedFolderNote $notes ([ref]$skippedFolders) $scanName 'the opening files could not be listed'
                continue
            }
            $pairs = @($pairs | Where-Object { $_.content -ne 'other' -or $_.textTables.Count })
            if (!$pairs.Count) { continue }

            $name = $folderName
            $modId = $null
            try {
                $manifest = Read-LocalText (Join-Path $folder 'manifest.json') 1MB | ConvertFrom-Json
                $modId = Get-NormalGuid $manifest.Guid
                if ($manifest.Name -is [string] -and $manifest.Name) { $name = $manifest.Name }
            } catch { }
            $providers.Add([pscustomobject][ordered]@{
                number = $providers.Count + 1; name = $name; id = $modId; folder = $folder
                checked = $null; pairs = @($pairs)
            })
        }
    } elseif ($modsKind -ne 'missing') { Add-SkippedFolderNote $notes ([ref]$skippedFolders) 'Mods' $reason }
    if ($skippedFolders -gt 8) { $notes.Add("Skipped $($skippedFolders - 8) additional HD2MM directories.") }
    if ($skippedFolders) { $catalogComplete = $false }

    foreach ($provider in $providers) {
        $id = $provider.id
        if ($id -and $managerState -in 'available', 'partial' -and $enabled.ContainsKey($id)) {
            $sameId = @($providers | Where-Object { $_.id -ceq $id })
            if ($sameId.Count -eq 1) { $provider.checked = $enabled[$id] }
        }
    }
    $unknownProviders = @($providers | Where-Object { $null -eq $_.checked }).Count
    $openingProviders = @($providers | Where-Object { @($_.pairs | Where-Object content -eq 'opening').Count })
    $textProviders = @($providers | Where-Object { @($_.pairs | Where-Object { $_.textTables.Count }).Count })
    $checkedCount = $null
    if ($managerState -in 'available', 'partial') { $checkedCount = @($openingProviders | Where-Object { $_.checked -eq $true }).Count }
    if ($managerState -ne 'available') { $notes.Add('HD2MM check marks could not be read or verified completely.') }
    if ($unknownProviders) { $notes.Add('Some opening providers lack a unique matching HD2MM enable record.') }

    $unknown = !$catalogComplete -or $managerState -ne 'available' -or $unknownProviders -gt 0
    $completePairs = @($diskPairs | Where-Object state -eq 'complete')
    $openingPairs = @($completePairs | Where-Object content -eq 'opening')
    $checkedTextPairs = @($textProviders | Where-Object { $_.checked -eq $true } | ForEach-Object { $_.pairs })
    $checkedTextOverlap = @(Get-TextOverlap $checkedTextPairs)
    $diskTextOverlap = @(Get-TextOverlap $diskPairs)
    if ($checkedCount -gt 1) { $risk.Add('multiple-checked-providers') }
    $checkedWithMultipleOpenings = @($openingProviders | Where-Object {
        $_.checked -eq $true -and @($_.pairs | Where-Object { $_.content -eq 'opening' -and $_.state -eq 'complete' }).Count -gt 1
    })
    if ($checkedWithMultipleOpenings.Count) { $risk.Add('multiple-opening-pairs-in-one-checked-provider') }
    if ($openingPairs.Count -gt 1) { $risk.Add('multiple-deployed-pairs') }
    if ($checkedTextOverlap.Count) { $risk.Add('same-text-table-in-checked-mods') }
    if ($diskTextOverlap.Count) { $risk.Add('same-text-table-in-game-slots') }
    if (@($checkedTextPairs | Where-Object state -eq 'unexpected-stream').Count) { $risk.Add('unexpected-stream-in-checked-text-mod') }

    $slots = [Collections.Generic.HashSet[uint32]]::new()
    $badSlot = $false
    $lastRelevantSlot = $null
    foreach ($pair in $diskPairs) {
        $relevant = $pair.content -ne 'other' -or $pair.textTables.Count -gt 0
        $slot = [uint32]0
        if (![uint32]::TryParse($pair.slot, [ref]$slot) -or $slot.ToString() -cne $pair.slot) {
            if ($relevant) { $badSlot = $true }
            continue
        }
        if ($pair.patchState -eq 'file') { [void]$slots.Add($slot) }
        if ($relevant -and ($null -eq $lastRelevantSlot -or $slot -gt $lastRelevantSlot)) { $lastRelevantSlot = $slot }
    }
    $next = [uint32]0
    if ($null -ne $lastRelevantSlot) {
        foreach ($slot in ($slots | Sort-Object)) {
            if ($slot -gt $lastRelevantSlot -or $slot -ne $next) { break }
            $next++
        }
        if ($next -le $lastRelevantSlot) { $badSlot = $true }
    }
    if ($badSlot) { $risk.Add('noncanonical-or-noncontiguous-slots') }

    foreach ($provider in $providers) {
        foreach ($pair in $provider.pairs) {
            $matched = @($completePairs | Where-Object { Test-EqualPair $pair $_ })
            $state = if ($pair.state -ne 'complete') { $pair.state }
                elseif ($matched.Count) { 'deployed' }
                elseif (@($diskPairs | Where-Object state -eq 'unknown').Count) { 'unknown' }
                else { 'not-deployed' }
            if ($state -eq 'unknown') { $unknown = $true }
            if ($provider.checked -eq $true -and $pair.state -eq 'incomplete' -and !$risk.Contains('checked-provider-incomplete')) {
                $risk.Add('checked-provider-incomplete')
            }
            $pair | Add-Member -NotePropertyName deployment -NotePropertyValue $state
            $pair | Add-Member -NotePropertyName matchingSlots -NotePropertyValue @($matched | ForEach-Object { $_.slot })
        }
    }

    foreach ($pair in $diskPairs) {
        $matches = [Collections.Generic.List[object]]::new()
        $partialMatch = $false
        foreach ($provider in $providers) {
            foreach ($source in $provider.pairs) {
                if (Test-EqualPair $pair $source) {
                    $matches.Add([pscustomobject]@{
                        provider = $provider.number; checked = $provider.checked; sourceSlot = $source.slot
                        sourceLocation = $source.location; renumbered = ($source.slot -cne $pair.slot)
                    })
                } elseif (Test-EqualComponent $pair $source) { $partialMatch = $true }
            }
        }
        $referenceMatch = $reference -and (Test-EqualPair $pair $reference)
        if ($reference -and !$referenceMatch -and (Test-EqualComponent $pair $reference)) { $partialMatch = $true }

        if ($pair.state -eq 'unknown') { $state = 'unknown'; $unknown = $true }
        elseif ($pair.state -eq 'unassessed') { $state = 'other-resources-unassessed' }
        elseif ($pair.state -in 'incomplete', 'unexpected-stream') { $state = $pair.state }
        elseif ($matches.Count -gt 1) { $state = 'ambiguous-provider' }
        elseif ($matches.Count -eq 1) {
            if ($matches[0].checked -eq $true) { $state = 'matches-checked-provider' }
            elseif ($matches[0].checked -eq $false) { $state = 'matches-unchecked-provider' }
            else { $state = 'matches-provider-check-unknown' }
        } elseif ($partialMatch) { $state = 'component-mismatch' }
        elseif (!$catalogComplete) { $state = 'unattributed'; $unknown = $true }
        else { $state = 'manual-or-residual' }

        if ($state -in 'incomplete', 'unexpected-stream', 'component-mismatch', 'ambiguous-provider', 'matches-unchecked-provider') {
            if (!$risk.Contains($state)) { $risk.Add($state) }
        }
        $checkedMatches = @($matches | Where-Object { $_.checked -eq $true }).Count
        if ($pair.content -eq 'opening' -and $pair.state -eq 'complete' -and $checkedCount -gt 0 -and !$checkedMatches -and
            !$risk.Contains('deployed-pair-differs-from-checked-provider')) {
            $risk.Add('deployed-pair-differs-from-checked-provider')
        }
        $pair | Add-Member -NotePropertyName attribution -NotePropertyValue $state
        $pair | Add-Member -NotePropertyName providerMatches -NotePropertyValue $matches.ToArray()
        $pair | Add-Member -NotePropertyName referenceMatch -NotePropertyValue ([bool]$referenceMatch)
    }

    if ($reference) {
        $matched = @($completePairs | Where-Object { Test-EqualPair $_ $reference })
        $reference | Add-Member -NotePropertyName matchingSlots -NotePropertyValue @($matched | ForEach-Object { $_.slot })
        if ($reference.state -ne 'complete') { $unknown = $true }
    }
    return [pscustomobject][ordered]@{
        ok = $true; bundle = $bundle; gameDir = $install.Path; gameSource = $install.Source; managerData = $manager
        managerState = $managerState; catalogComplete = $catalogComplete; checkedCount = $checkedCount
        providerCount = $openingProviders.Count; textProviderCount = $textProviders.Count; deployedCount = $openingPairs.Count
        conflict = ($risk.Count -gt 0); unknown = $unknown
        checkedTextOverlap = $checkedTextOverlap; diskTextOverlap = $diskTextOverlap
        risks = $risk.ToArray(); notes = $notes.ToArray(); providers = $providers.ToArray(); deployed = $diskPairs; reference = $reference
    }
}

function Format-OutputLine([string]$Text) {
    return [regex]::Replace($Text, '[\x00-\x1f\x7f-\x9f]', '?')
}

$previousEncoding = $null
try {
    $previousEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
} catch { }
try {
    $result = Get-Deployment
    if ($Json) { $result | ConvertTo-Json -Depth 12; exit 0 }
    $checked = if ($null -ne $result.checkedCount) { $result.checkedCount } else { 'unknown' }
    'HD2_DEPLOYMENT|checked={0}|deployed={1}|conflict={2}|unknown={3}' -f $checked, $result.deployedCount,
        [int]$result.conflict, [int]$result.unknown
    Format-OutputLine "Game directory: $($result.gameDir) [$($result.gameSource)]"
    "Scope: bundle $($result.bundle) only. Other bundles and game load priority are outside this check."
    'HD2MM sources are inspected in each mod folder and its direct data folder.'
    "HD2MM records: $($result.managerState); opening providers: $($result.providerCount); text providers: $($result.textProviderCount)."
    if (!$result.deployed.Count) { 'No opening patch or stream files were found in the game data directory.' }
    foreach ($provider in $result.providers) {
        $mark = if ($null -eq $provider.checked) { 'check mark unknown' } elseif ($provider.checked) { 'checked' } else { 'unchecked' }
        Format-OutputLine "Provider #$($provider.number): $($provider.name) [$mark]"
        foreach ($pair in $provider.pairs) {
            $slotsText = if ($pair.matchingSlots.Count) { " (game slot $($pair.matchingSlots -join ', '))" } else { '' }
            "  Source slot $($pair.slot) [$($pair.location); $($pair.content)]: $($pair.deployment)$slotsText."
        }
    }
    foreach ($pair in $result.deployed) {
        "Game slot $($pair.slot): $($pair.attribution) [$($pair.content); patch: $($pair.patchState); stream: $($pair.streamState)]."
        foreach ($match in $pair.providerMatches) {
            $numbering = if ($match.renumbered) { 'renumbered' } else { 'same slot' }
            $hashSubject = if ($pair.content -eq 'text-only') { 'The text patch hash matches' } else { 'Both hashes match' }
            "  $hashSubject provider #$($match.provider), source slot $($match.sourceSlot) ($numbering)."
        }
        if ($pair.referenceMatch) { '  The content matches the supplied reference.' }
    }
    if ($result.reference) {
        $matches = if ($result.reference.matchingSlots.Count) { $result.reference.matchingSlots -join ', ' } else { 'none' }
        "Reference pair: $($result.reference.state); matching game slots: $matches."
    }
    foreach ($risk in $result.risks) { 'Risk: ' + $risk.Replace('-', ' ') + '.' }
    foreach ($id in $result.checkedTextOverlap) { "  Checked mods overlap on $(Get-TextLanguage $id) text table 0x$id." }
    foreach ($id in $result.diskTextOverlap) { "  Game slots overlap on $(Get-TextLanguage $id) text table 0x$id." }
    foreach ($note in $result.notes) { $note }
    'Hash matches describe files on disk. Game loading and deployment history are unverified.'
    exit 0
} catch {
    $message = $_.Exception.Message
    if ($Json) { [pscustomobject]@{ ok = $false; error = $message } | ConvertTo-Json -Depth 3 }
    else { Format-OutputLine "HD2_DEPLOYMENT_ERROR $message" }
    exit 1
} finally {
    if ($previousEncoding) {
        try { [Console]::OutputEncoding = $previousEncoding } catch { }
    }
}
