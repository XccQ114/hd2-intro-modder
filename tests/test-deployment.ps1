#Requires -Version 5.1
# SPDX-License-Identifier: CC-BY-NC-4.0
# Exercise the checker with private HD2MM and game directory fixtures.
$ErrorActionPreference = 'Stop'
$checker = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\tools\check-deployment.ps1')).Path
$ps51 = (Get-Command powershell.exe -CommandType Application).Source
$bundle = '9ba626afa44a3aa3'
$introType = '5ee65304478f8db5'
$introId = 'c4038098ec6384ab'
$textType = '0d972bab10b40fd3'
$englishId = '1c978e745545d8ae'
$chineseId = '0f4d232e1ea74c41'

function Assert-Fixture($Condition, [string]$Description) {
    if (!$Condition) { throw $Description }
    $script:passed++
}

function New-FixturePatch([string]$Dir, [int]$Slot, [string]$Type, [string]$Id, [byte]$Marker, [byte[]]$Stream = @()) {
    [void][IO.Directory]::CreateDirectory($Dir)
    $file = Join-Path $Dir "$bundle.patch_$Slot"
    $resourceType = [Convert]::ToUInt64($Type, 16)
    $writer = [IO.BinaryWriter]::new([IO.File]::Open($file, 'CreateNew', 'Write'))
    try {
        $writer.Write([uint32]4026531857)
        $writer.Write([uint32]1)
        $writer.Write([uint32]1)
        $writer.BaseStream.Position = 80
        $writer.Write($resourceType)
        $writer.Write([uint64]1)
        $writer.BaseStream.Position = 104
        $writer.Write([Convert]::ToUInt64($Id, 16))
        $writer.Write($resourceType)
        $writer.Write([uint64]184)
        $writer.BaseStream.Position = 160
        $writer.Write([uint32]1)
        $writer.Write([uint32]$Stream.Length)
        $writer.BaseStream.Position = 184
        $writer.Write($Marker)
    } finally { $writer.Dispose() }
    if ($Stream.Length) { [IO.File]::WriteAllBytes($file + '.stream', $Stream) }
    return $file
}

function Add-FixtureMod([string]$Name, [bool]$Enabled, [switch]$InData) {
    $folder = Join-Path $mods $Name
    [void][IO.Directory]::CreateDirectory($folder)
    $id = [guid]::NewGuid().ToString('D')
    @{ Guid = $id; Name = $Name; Description = 'Fixture' } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $folder 'manifest.json') -Encoding UTF8
    $records.Add(@{ Guid = $id; Enabled = $Enabled; Toggled = @(); Selected = @() })
    ConvertTo-Json -InputObject ($records.ToArray()) -Depth 4 | Set-Content -LiteralPath (Join-Path $manager 'enabled.json') -Encoding UTF8
    if ($InData) { return (Join-Path $folder 'data') }
    return $folder
}

function Invoke-FixtureCheck([string[]]$Arguments, [int]$ExpectedExit = 0) {
    $lines = @(& $ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $checker @Arguments -Json)
    if ($LASTEXITCODE -ne $ExpectedExit) { throw "Unexpected checker exit $LASTEXITCODE. $lines" }
    return (($lines -join "`n") | ConvertFrom-Json)
}

function Copy-FixturePair([string]$Source, [int]$Slot) {
    $target = Join-Path $data "$bundle.patch_$Slot"
    [IO.File]::Copy($Source, $target)
    if ([IO.File]::Exists($Source + '.stream')) { [IO.File]::Copy($Source + '.stream', $target + '.stream') }
    return $target
}

function Test-TextTableLanguages {
    # Use the CLI's real file IDs as inputs so a changed locale or swapped ID fails the report test.
    $generator = Join-Path $PSScriptRoot '..\tools\intro-subtitles.py'
    $tables = @(python -B -c "import runpy,sys; [print(k, format(v.file_id, '016x')) for k,v in runpy.run_path(sys.argv[1])['SUPPORTED'].items()]" $generator)
    $labels = @{
        'zh-CN' = 'Simplified Chinese'
        'en-US' = 'English (United States)'
        'zh-TW' = 'Traditional Chinese'
        'en-GB' = 'English (United Kingdom)'
        'fr-FR' = 'French'
        'it-IT' = 'Italian'
        'de-DE' = 'German'
        'es-ES' = 'Spanish (Spain)'
        'es-419' = 'Spanish (Latin America)'
        'pt-PT' = 'Portuguese (Portugal)'
        'pt-BR' = 'Portuguese (Brazil)'
        'ja-JP' = 'Japanese'
        'ko-KR' = 'Korean'
        'pl-PL' = 'Polish'
        'ru-RU' = 'Russian'
    }
    Assert-Fixture ($LASTEXITCODE -eq 0 -and $tables.Count -eq $labels.Count) 'CLI subtitle locale list has changed.'
    $expected = @{}
    foreach ($row in $tables) {
        $code, $id = $row -split ' '
        Assert-Fixture ($labels.Keys -ccontains $code -and !$expected.ContainsKey($id)) "Unexpected CLI locale or duplicate table: $row"
        $expected[$id] = "$($labels[$code]) [$code]"
    }
    $expected['0123456789abcdef'] = 'unknown language'

    $game = Join-Path $sandbox 'language game'
    $data = Join-Path $game 'data'
    $manager = Join-Path $sandbox 'language manager'
    $mods = Join-Path $manager 'Mods'
    $records = [Collections.Generic.List[object]]::new()
    $checkArgs = @('-GameDir', $game, '-ManagerData', $manager)
    [void][IO.Directory]::CreateDirectory($data)
    $slot = 0
    foreach ($copy in 1, 2) {
        foreach ($id in $expected.Keys) {
            $source = Add-FixtureMod "checked text $id $copy" $true
            $file = New-FixturePatch $source 0 $textType $id $copy
            $null = Copy-FixturePair $file $slot
            $slot++
        }
        if ($copy -eq 1) {
            $state = Invoke-FixtureCheck $checkArgs
            Assert-Fixture ($state.textProviderCount -eq $expected.Count -and $state.deployed.Count -eq $expected.Count) 'Some distinct text providers were missed.'
            Assert-Fixture (!$state.conflict -and !$state.checkedTextOverlap.Count -and !$state.diskTextOverlap.Count) 'Distinct text tables were treated as conflicts.'
        }
    }
    $report = @(& $ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $checker @checkArgs)
    Assert-Fixture ($LASTEXITCODE -eq 0 -and $report[0] -match '\|conflict=1\|') 'Duplicate text tables did not produce a conflict.'
    foreach ($id in $expected.Keys) {
        $description = "$($expected[$id]) text table 0x$id."
        Assert-Fixture ($report -ccontains "  Checked mods overlap on $description") "Checked mod report mismatch for $description"
        Assert-Fixture ($report -ccontains "  Game slots overlap on $description") "Game slot report mismatch for $description"
    }
}

$script:passed = 0
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$sandbox = Join-Path $tempRoot ('hd2_deployment_' + [guid]::NewGuid().ToString('N'))
$game = Join-Path $sandbox 'game [fixture]'
$data = Join-Path $game 'data'
$manager = Join-Path $sandbox 'manager library'
$mods = Join-Path $manager 'Mods'
$managerDir = Join-Path $sandbox 'manager program'
$records = [Collections.Generic.List[object]]::new()
$journalArgs = @('-GameDir', $game, '-ManagerData', $manager)
$link = Join-Path $mods ('junction-fixture' + [char]0x202e)
[void][IO.Directory]::CreateDirectory($data)
[void][IO.Directory]::CreateDirectory($managerDir)
try {
    @{ GameDirectory = $game; StorageDirectory = $manager } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $managerDir 'settings.json') -Encoding UTF8
    $a = New-FixturePatch (Add-FixtureMod 'checked opening' $true) 0 $introType $introId 1 @(1,2,3)
    $b = New-FixturePatch (Add-FixtureMod 'unchecked opening' $false -InData) 0 $introType $introId 2 @(4,5,6)
    $null = New-FixturePatch (Add-FixtureMod 'unrelated shared bundle' $true) 0 '535a7bd3e650d799' '1234567890abcdef' 3
    $english = New-FixturePatch (Add-FixtureMod 'checked English text' $true) 0 $textType $englishId 4
    $before = (Get-FileHash -LiteralPath $a).Hash

    $state = Invoke-FixtureCheck @('-ManagerDir', $managerDir)
    Assert-Fixture ($state.ok -and $state.gameSource -eq 'manager-settings' -and $state.managerData -eq $manager) 'HD2MM settings discovery failed.'
    Assert-Fixture ($state.providerCount -eq 2 -and $state.checkedCount -eq 1 -and $state.textProviderCount -eq 1) 'Provider counts included unrelated resources or text as opening video.'
    Assert-Fixture (!$state.deployedCount -and !$state.conflict -and !$state.unknown) 'Checked-but-not-deployed state was misclassified.'
    Assert-Fixture (@($state.providers | Where-Object checked -eq $true | ForEach-Object { $_.pairs[0].deployment }) -notcontains 'deployed') 'An empty game directory reported a deployed provider.'

    $extraVideo = New-FixturePatch ([IO.Path]::GetDirectoryName($a)) 1 $introType $introId 8 @(8,9,10)
    [IO.File]::WriteAllBytes($english + '.stream', [byte[]](1,2,3))
    $state = Invoke-FixtureCheck $journalArgs
    Assert-Fixture ($state.checkedCount -eq 1 -and $state.risks -contains 'multiple-opening-pairs-in-one-checked-provider') 'Multiple videos within one checked provider were missed.'
    Assert-Fixture ($state.risks -contains 'unexpected-stream-in-checked-text-mod') 'An extra stream beside a checked text-only patch was missed.'
    foreach ($file in @($extraVideo, ($extraVideo + '.stream'), ($english + '.stream'))) { [IO.File]::Delete($file) }

    $deployed = Copy-FixturePair $a 0
    $null = Copy-FixturePair $english 1
    $state = Invoke-FixtureCheck ($journalArgs + @('-Patch', $a))
    Assert-Fixture ($state.deployedCount -eq 1 -and !$state.conflict -and $state.deployed[0].referenceMatch) 'Video and companion text should coexist.'
    Assert-Fixture ($state.deployed[1].content -eq 'text-only' -and $state.deployed[1].state -eq 'complete') 'A legal streamless text patch was not recognized.'
    $otherResource = New-FixturePatch $data 7 '535a7bd3e650d799' '1234567890abcdef' 9
    $state = Invoke-FixtureCheck $journalArgs
    Assert-Fixture (!$state.conflict -and !$state.unknown -and $state.deployed[2].attribution -eq 'other-resources-unassessed') 'Unrelated resources produced an opening or subtitle conflict.'
    [IO.File]::Delete($otherResource)

    $duplicateText = New-FixturePatch (Add-FixtureMod 'second checked English text' $true -InData) 2 $textType $englishId 5
    $duplicateDisk = Copy-FixturePair $duplicateText 2
    $otherLanguage = New-FixturePatch $data 3 $textType $chineseId 6
    $state = Invoke-FixtureCheck $journalArgs
    Assert-Fixture ($state.deployedCount -eq 1 -and $state.checkedCount -eq 1 -and $state.conflict) 'Text conflicts changed the opening counts.'
    Assert-Fixture ($state.checkedTextOverlap.Count -eq 1 -and $state.checkedTextOverlap[0] -eq $englishId) 'Checked English overlap was not found.'
    Assert-Fixture ($state.diskTextOverlap.Count -eq 1 -and $state.diskTextOverlap[0] -eq $englishId) 'On-disk language overlap was not distinguished from another language.'
    [IO.File]::Delete($duplicateDisk)
    [IO.File]::Delete($otherLanguage)

    $bDisk = Copy-FixturePair $b 2
    $renumbered = Copy-FixturePair $a 4
    $mismatch = Join-Path $data "$bundle.patch_5"
    [IO.File]::Copy($a, $mismatch)
    [IO.File]::Copy($b + '.stream', $mismatch + '.stream')
    $orphan = Join-Path $data "$bundle.patch_6.stream"
    [IO.File]::Copy($b + '.stream', $orphan)
    $manual = New-FixturePatch $data 7 $introType $introId 7 @(7,8,9)
    $state = Invoke-FixtureCheck $journalArgs
    $disk = @{}
    foreach ($item in $state.deployed) { $disk[$item.slot] = $item }
    Assert-Fixture ($state.risks -contains 'noncanonical-or-noncontiguous-slots') 'Slot gaps were not reported.'
    Assert-Fixture ($state.risks -contains 'multiple-deployed-pairs') 'Multiple opening pairs were not reported.'
    Assert-Fixture ($disk['2'].attribution -eq 'matches-unchecked-provider') 'Unchecked provider bytes on disk were missed.'
    Assert-Fixture ($disk['4'].providerMatches[0].renumbered -and $disk['4'].providerMatches[0].sourceSlot -eq '0') 'An exact renumbered pair did not match.'
    Assert-Fixture ($disk['5'].attribution -eq 'component-mismatch') 'Components from different provider pairs were confused with an exact match.'
    Assert-Fixture ($disk['6'].attribution -eq 'incomplete' -and $disk['6'].patchState -eq 'missing') 'A stream-only slot was not found.'
    Assert-Fixture ($disk['7'].attribution -eq 'manual-or-residual') 'Unmatched opening bytes were not identified.'

    $state = Invoke-FixtureCheck @('-GameDir', $game, '-ManagerData', (Join-Path $sandbox 'missing manager'))
    Assert-Fixture ($state.managerState -eq 'unavailable' -and $null -eq $state.checkedCount -and $state.unknown) 'Unavailable manager records were mistaken for no check marks.'
    Assert-Fixture ($state.deployed[0].attribution -eq 'unattributed') 'The checker inferred manual deployment from unavailable manager data.'
    $state = Invoke-FixtureCheck @('-GameDir', (Join-Path $sandbox 'missing game'), '-ManagerData', $manager) 1
    Assert-Fixture (!$state.ok -and $state.error -like '*game root*') 'An unavailable game root did not produce a JSON error.'

    [void](New-Item -ItemType Junction -Path $link -Target (Join-Path $mods 'checked opening'))
    try {
        $state = Invoke-FixtureCheck $journalArgs
        Assert-Fixture (!$state.catalogComplete -and $state.unknown -and $state.providerCount -eq 2) 'A linked provider directory was followed or silently ignored.'
        Assert-Fixture ($state.notes -contains 'Skipped HD2MM directory [junction-fixture?] because the path includes a reparse point.') 'A skipped junction lacked a safe name and specific reason.'
    } finally { [IO.Directory]::Delete($link) }

    $text = @(& $ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $checker @journalArgs)
    Assert-Fixture ($LASTEXITCODE -eq 0 -and $text[0] -match '^HD2_DEPLOYMENT\|checked=1\|deployed=\d+\|conflict=1\|unknown=0$') 'The GUI summary contract failed.'
    Assert-Fixture ((Get-FileHash -LiteralPath $a).Hash -ceq $before) 'The checker modified a provider file.'
    Test-TextTableLanguages
    "Passed $script:passed deployment checks."
} finally {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($sandbox)) -ne $tempRoot) { throw 'Unexpected test cleanup path.' }
    [IO.Directory]::Delete($sandbox, $true)
}
