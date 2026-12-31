#Requires -Version 5.1
# Inspect an existing, isolated source-and-runtime release candidate in place.
# Invoke with -Root and the path of the existing candidate directory.
[CmdletBinding(PositionalBinding = $false)]
param([ValidateNotNullOrEmpty()][string]$Root)

$ErrorActionPreference = 'Stop'
if (!$Root) { throw 'Specify -Root with an existing local candidate directory.' }

$provider = $null
$drive = $null
$rootPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root, [ref]$provider, [ref]$drive)
if ($provider.Name -ne 'FileSystem' -or $rootPath.StartsWith('\\')) { throw 'The candidate must be on a local filesystem.' }
$rootPath = [IO.Path]::GetFullPath($rootPath)
$volume = [IO.Path]::GetPathRoot($rootPath)
if ($rootPath.TrimEnd('\') -eq $volume.TrimEnd('\') -or [IO.DriveInfo]::new($volume).DriveType -eq 'Network') {
    throw 'Specify a local candidate directory below the volume root.'
}

$parents = [Collections.Generic.List[string]]::new()
for ($part = [IO.DirectoryInfo]::new($rootPath); $part; $part = $part.Parent) {
    $parents.Insert(0, $part.FullName)
}
foreach ($parent in $parents) {
    $attributes = [IO.File]::GetAttributes($parent)
    if (!($attributes -band [IO.FileAttributes]::Directory) -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'The candidate and its parent directories must be ordinary directories.'
    }
}

$template = 'assets/9ba626afa44a3aa3.patch_0'
# Pin the vetted blank template so a generated patch with the same name fails.
$templateHash = '861E28AA3CCF55A82B089EDFB42AC038EAB356E462180749169EE877A2133718'
$required = @(
    'README.md'
    'CHANGELOG.md'
    'LICENSE'
    'NOTICE.md'
    'docs/HOW-IT-WORKS.md'
    'docs/HOW-IT-WORKS-cn.md'
    'config.example.json'
    'hd2-intro-modder.exe'
    'install-rightclick.bat'
    'build-mod.ps1'
    'gui/Hd2IntroModderGui.cs'
    'gui/build-gui.ps1'
    'src/make-final-patch2.py'
    'src/parse-patch.py'
    'tools/deps.ps1'
    'tools/dependencies.json'
    'tools/rad-builds.json'
    'tools/export-diagnostics.ps1'
    'tools/cache-control.ps1'
    'tools/check-deployment.ps1'
    'tools/encode.ps1'
    'tools/extract-vanilla.py'
    'tools/intro-subtitles.py'
    'tools/scripts/analyze-bink.ps1'
    'tools/scripts/cache.ps1'
    'tools/scripts/deps-root.ps1'
    'tools/scripts/disk-space.ps1'
    'tools/scripts/rad-preflight.ps1'
    'tools/scripts/encoder.ps1'
    'tools/scripts/media.ps1'
    'tools/scripts/python-runtime.ps1'
    'tools/binktest/BinkExtractAudio.cs'
    'tools/binktest/BinkExtractAudio.exe'
    'tools/binktest/BinkTest.cs'
    'tools/binktest/binktest.exe'
    'tools/binktest/build-binktest.ps1'
    'tests/test-binktest.ps1'
    'tests/test-build-output.ps1'
    'tests/test-built-mod.ps1'
    'tests/test-deployment.ps1'
    'tests/test-deps-staging.ps1'
    'tests/test-deps-integrity.ps1'
    'tests/test-diagnostics.ps1'
    'tests/test-deps-root.ps1'
    'tests/test-disk-space.ps1'
    'tests/test-rad-preflight.ps1'
    'tests/test-rad-compatibility.ps1'
    'tests/test-deployment-ui.ps1'
    'tests/test-dpi.ps1'
    'tests/test_intro_subtitles.py'
    'tests/verify_intro_languages.py'
    'tests/test-cache-control.ps1'
    'tests/test-cache-io.ps1'
    'tests/test-cache-pipeline.ps1'
    'tests/test-cache-ui.ps1'
    'tests/test-clean-deps.ps1'
    'tests/test-cache.ps1'
    'tests/test-media.ps1'
    'tests/test-release-layout.ps1'
    'tests/test_extract_vanilla.py'
    'tests/test_make_final_patch2.py'
    'tests/test_parse_patch.py'
    $template
)
$optional = @(
    '.gitattributes'
    '.gitignore'
    '.github/ISSUE_TEMPLATE/bug_report.yml'
    '.github/ISSUE_TEMPLATE/config.yml'
    '.github/ISSUE_TEMPLATE/question.yml'
)
$defaultUnits = @(
    'Attenuations', 'Busses', 'Containers', 'Control Surface Sessions', 'Conversion Settings', 'Devices',
    'Dynamic Dialogue', 'Effects', 'Events', 'Game Parameters', 'Metadata', 'Mixing Sessions', 'Modulators',
    'Presets', 'Queries', 'Sidechain Mixes', 'SoundBanks', 'Soundcaster Sessions', 'States', 'Switches', 'Triggers',
    'Virtual Acoustics'
)
$factoryUnits = @(
    'Attenuations/Factory Attenuations.wwu'
    'Conversion Settings/Factory Conversion Settings.wwu'
    'Effects/Factory Effects.wwu'
    'Presets/Factory Spatial Audio.wwu'
    'Queries/Factory Queries.wwu'
)
foreach ($project in 'intro-convert', 'intro-convert-2026') {
    $projectPath = "wwise-project/$project"
    $required += "$projectPath/intro-convert.wproj"
    $optional += "$projectPath/.gitignore", "$projectPath/.p4ignore"
    foreach ($unit in $defaultUnits) { $required += "$projectPath/$unit/Default Work Unit.wwu" }
    foreach ($unit in $factoryUnits) { $required += "$projectPath/$unit" }
}
# Only read known files and enter directories from the manifest. Unknown
# subtrees are rejected at their entry points without reading their contents.
$allowedFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$allowedDirectories = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($file in ($required + $optional)) {
    [void]$allowedFiles.Add($file)
    $path = $file
    while (($slash = $path.LastIndexOf('/')) -ge 0) {
        $path = $path.Substring(0, $slash)
        [void]$allowedDirectories.Add($path)
    }
}

$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$problems = [Collections.Generic.List[string]]::new()
$pending = [Collections.Generic.Stack[string]]::new()
$pending.Push($rootPath)
$prefixLength = $rootPath.TrimEnd('\').Length + 1
while ($pending.Count -gt 0) {
    foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($pending.Pop())) {
        $relative = $path.Substring($prefixLength).Replace('\', '/')
        $isFile = $allowedFiles.Contains($relative)
        $isDirectory = $allowedDirectories.Contains($relative)
        if (!$isFile -and !$isDirectory) {
            $problems.Add("Unexpected path: $relative")
            continue
        }

        [void]$seen.Add($relative)
        $attributes = [IO.File]::GetAttributes($path)
        if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
            $problems.Add("Reparse point: $relative")
            continue
        }
        if ([bool]($attributes -band [IO.FileAttributes]::Directory) -ne $isDirectory) {
            $problems.Add("Wrong item type: $relative")
            continue
        }
        if ($isDirectory) {
            $pending.Push($path)
            continue
        }

        $file = Get-Item -LiteralPath $path -Force
        if ($file.LinkType) {
            $problems.Add("Linked file: $relative")
        } elseif (!$file.Length) {
            $problems.Add("Empty file: $relative")
        } elseif ($relative -ceq $template) {
            if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -cne $templateHash) {
                $problems.Add("Unexpected template hash: $relative")
            }
        } elseif ($relative.EndsWith('.ps1', [StringComparison]::Ordinal)) {
            $parseErrors = $null
            [void][Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
            foreach ($parseError in $parseErrors) {
                $problems.Add("PowerShell syntax error in ${relative}:$($parseError.Extent.StartLineNumber): $($parseError.ErrorId)")
            }
        }
    }
}
foreach ($path in $required) {
    if (!$seen.Contains($path)) { $problems.Add("Missing required file: $path") }
}

# Only read version metadata once both paths have passed the link checks.
if ($problems.Count -eq 0) {
    $exe = Join-Path $rootPath 'hd2-intro-modder.exe'
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).FileVersion
    $source = [IO.File]::ReadAllText((Join-Path $rootPath 'gui/Hd2IntroModderGui.cs'))
    if ($version -notmatch '^\d+\.\d+\.\d+\.\d+$' -or
        !$source.Contains(('AssemblyFileVersion("{0}")' -f $version)) -or
        !$source.Contains(('AssemblyVersion("{0}")' -f $version))) {
        $problems.Add('The GUI executable version does not match its source. Rebuild the GUI.')
    }
}
if ($problems.Count -gt 0) { throw ("Release layout check failed:`n" + (($problems | Sort-Object) -join "`n")) }
Write-Output "Release layout check passed ($($required.Count) required files)."
