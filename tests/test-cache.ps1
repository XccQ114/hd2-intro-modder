# PowerShell 5.1. No commercial binaries, game, GPU or network required.
$ErrorActionPreference = 'Stop'
$scripts = Join-Path $PSScriptRoot '..\tools\scripts'
. (Join-Path $scripts 'media.ps1')
. (Join-Path $scripts 'encoder.ps1')
. (Join-Path $scripts 'cache.ps1')
$script:checks = 0
function Assert-Cache($Ok, [string]$Message) {
    if (-not $Ok) { throw $Message }
    $script:checks++
}

$dir = Join-Path ([IO.Path]::GetTempPath()) ('hd2_cache_' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
try {
    $source = Join-Path $dir 'input [1].mp4'
    $copy = Join-Path $dir 'copy.mp4'
    $target = Join-Path $dir 'restored.mp4'
    [IO.File]::WriteAllBytes($source, [byte[]](1,2,3,4))
    [IO.File]::Copy($source, $copy)
    $hash = Get-ContentHash $source
    Assert-Cache ($hash.Length -eq 64 -and $hash -ceq (Get-ContentHash $copy)) 'hash depends on filename'
    $timestamp = [IO.File]::GetLastWriteTimeUtc($source)
    [IO.File]::WriteAllBytes($source, [byte[]](1,2,3,5))
    [IO.File]::SetLastWriteTimeUtc($source, $timestamp)
    $other = Get-ContentHash $source
    Assert-Cache ($hash -ne $other) 'same time and size were mistaken for same bytes'

    $plan = [pscustomobject]@{ VideoIndex=1; Audio=@{index=3}; Filter='fps=60' }
    $tools = @([ordered]@{Path='ffmpeg.exe';SHA256=$hash}, [ordered]@{Path='ffprobe.exe';SHA256=$other})
    function Get-TestAdaptEntry {
        New-AdaptCacheEntry $dir $hash $tools @(Get-AdaptOptions $plan 'libx264')
    }
    $options = @(Get-AdaptOptions $plan 'libx264')
    Assert-Cache (($options -join ' ') -match '^-map 0:1 -map 0:3 -vf fps=60 ') 'wrong default track'
    $adapt = Get-TestAdaptEntry
    $plan.Audio = $null
    $silent = @(Get-AdaptOptions $plan 'libx264')
    Assert-Cache (($silent -join ' ') -notmatch '0:3|aac|0:a|:a ' -and $silent[1] -eq '0:1') 'silent source mapped audio'
    Assert-Cache ($adapt.Key -ne (Get-TestAdaptEntry).Key) 'missing audio had identical key'
    $plan.Audio = @{index=2}
    Assert-Cache ($adapt.Key -ne (Get-TestAdaptEntry).Key) 'changed audio stream'
    $plan.Audio.index=3
    $plan.VideoIndex=0
    Assert-Cache ($adapt.Key -ne (Get-TestAdaptEntry).Key) 'changed video stream'
    $plan.VideoIndex=1
    $plan.Filter='fps=30'
    Assert-Cache ($adapt.Key -ne (Get-TestAdaptEntry).Key) 'changed filter'
    $plan.Filter='fps=60'
    $tools[1].SHA256=$hash
    Assert-Cache ($adapt.Key -ne (Get-TestAdaptEntry).Key) 'changed probe'
    $tools[1].SHA256=$other
    $tools[0].SHA256=$other
    Assert-Cache ($adapt.Key -ne (Get-TestAdaptEntry).Key) 'changed FFmpeg'
    $tools[0].SHA256=$hash
    Assert-Cache ($adapt.Key -eq (Get-TestAdaptEntry).Key) 'unstable key'
    Assert-Cache ($adapt.Key -ne (New-AdaptCacheEntry $dir $other $tools $options).Key) 'changed source'

    # Simulate driver changes independently of the host GPU.
    function Get-CimInstance { [pscustomobject]@{Name='test';DriverVersion=$driver;PNPDeviceID='gpu'} }
    $driver='1'
    $nvOptions = @(Get-AdaptOptions $plan 'h264_nvenc')
    $gpu = New-AdaptCacheEntry $dir $hash $tools $nvOptions
    Assert-Cache ($gpu -and $gpu.Key -ne $adapt.Key) 'CPU and GPU mixed'
    $driver='2'
    Assert-Cache ($gpu.Key -ne (New-AdaptCacheEntry $dir $hash $tools $nvOptions).Key) 'changed driver'
    Assert-Cache ($adapt.Key -eq (Get-TestAdaptEntry).Key) 'driver affected CPU'

    $encoder = [ordered]@{Path='encoder.exe';Version='1';SHA256=$hash}
    $bk = New-Bk2CacheEntry $dir $hash $encoder
    Assert-Cache ($bk.Key -ne (New-Bk2CacheEntry $dir $other $encoder).Key) 'different RAD bytes'
    foreach ($field in @('Path','Version','SHA256')) {
        $saved = $encoder[$field]
        $encoder[$field] = $saved.Substring(0, $saved.Length-1) + 'x'
        Assert-Cache ($bk.Key -ne (New-Bk2CacheEntry $dir $hash $encoder).Key) "ignored encoder $field suffix"
        $encoder[$field] = $saved
    }
    $originalSwitch = $RadSwitch
    $RadSwitch='/Vtest'
    Assert-Cache ($bk.Key -ne (New-Bk2CacheEntry $dir $hash $encoder).Key) 'ignored RAD switch'
    $RadSwitch=$originalSwitch
    Assert-Cache ($bk.Key -eq (New-Bk2CacheEntry $dir (Get-ContentHash $copy) $encoder).Key) 'same actual input'

    # Compare against the pre-extension key using the exact same identity.
    $extendedEntries = @()
    foreach ($build in Get-RadBuildHistory) {
        $identity = [ordered]@{Version=$build.Version; SHA256=$build.SHA256}
        $legacy = New-VideoCacheEntry $dir 'bk2' ([ordered]@{
            InputSHA256=$hash; Encoder=$identity; Command='bink2c'; Switch=$RadSwitch
        })
        $current = New-Bk2CacheEntry $dir $hash $identity
        if ($build.Version -in '2026.11','2026.12') {
            Assert-Cache ($current.Key -cne $legacy.Key) "standard L2 reused for $($build.Version)"
            Assert-Cache (($current.Recipe | ConvertFrom-Json).ExpectedFlags -eq 0x08040012) 'missing extended flags'
            $extendedEntries += $current
            $identity.SHA256 = $other
            $unknownRecipe = (New-Bk2CacheEntry $dir $hash $identity).Recipe | ConvertFrom-Json
            Assert-Cache (!$unknownRecipe.ExpectedFlags) 'accepted version without exact hash'
        } else {
            Assert-Cache ($current.Key -ceq $legacy.Key) "invalidated standard L2 for $($build.Version)"
        }
    }
    Assert-Cache ($extendedEntries.Count -eq 2 -and $extendedEntries[0].Key -cne $extendedEntries[1].Key) 'extended encoders mixed'

    Save-VideoCache $bk $copy $hash
    Assert-Cache (![IO.File]::Exists($bk.Path)) 'unverified BK2 stored'
    $verified = @{Frames=1;DecoderSHA256=$hash;VerifierSHA256=$other}
    Assert-Cache (!(Test-CacheVerification @{Frames='garbage';DecoderSHA256=$hash;VerifierSHA256=$hash})) 'string frame count'
    Assert-Cache (!(Test-CacheVerification @{Frames=1;DecoderSHA256=@($hash);VerifierSHA256=$hash})) 'array hash'
    Assert-Cache (!(Test-CacheHash ($hash + [char]10))) 'newline after digest'
    foreach ($badField in @('Recipe','Length','SHA256')) {
        $record = @{Id=[guid]::NewGuid().ToString('N'); Recipe=$adapt.Recipe; Length=4; SHA256=$hash}
        $record[$badField] = $true
        $json = [Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Compress))
        $bytes = [BitConverter]::GetBytes($json.Length) + $json + [IO.File]::ReadAllBytes($copy)
        [IO.File]::WriteAllBytes($adapt.Path,$bytes)
        Assert-Cache (!(Restore-VideoCache $adapt $target)) "accepted boolean $badField"
    }
    [IO.File]::Delete($adapt.Path)
    Save-VideoCache $bk $copy $hash $verified
    $extendedEntry = $extendedEntries[0]
    [IO.File]::Copy($bk.Path,$extendedEntry.Path)
    Assert-Cache (!(Restore-VideoCache $extendedEntry $target)) 'restored standard recipe for extended output'
    Save-VideoCache $extendedEntry $copy $hash $verified
    Assert-Cache ((Restore-VideoCache $extendedEntry $target) -ceq $hash) 'extended cache round trip'
    [IO.File]::Delete($target)
    Assert-Cache ((Restore-VideoCache $bk $target) -eq $hash) 'cannot restore verified entry'
    [IO.File]::Delete($target)
    Save-VideoCache $bk $copy $hash $verified
    Remove-RejectedVideoCache $bk
    Assert-Cache ([IO.File]::Exists($bk.Path)) 'late rejection deleted a concurrent replacement'
    Assert-Cache ((Restore-VideoCache $bk $target) -eq $hash) 'cannot read replacement'
    Remove-Item -LiteralPath $target -ErrorAction Stop
    [IO.File]::Copy($bk.Path,$adapt.Path)
    Remove-RejectedVideoCache $bk
    Assert-Cache (![IO.File]::Exists($bk.Path)) 'rejected generation was retained'
    Assert-Cache (!(Restore-VideoCache $adapt $target)) 'accepted wrong recipe'
    foreach ($invalid in @('empty','short','oversize','damaged')) {
        Save-VideoCache $adapt $copy $hash
        $raw = [IO.File]::ReadAllBytes($adapt.Path)
        switch ($invalid) {
            'empty' { $raw = [byte[]]@() }
            'short' { $raw = $raw[0..($raw.Length-2)] }
            'oversize' { $raw = [BitConverter]::GetBytes(100000000) }
            'damaged' { $raw[-1] = $raw[-1] -bxor 1 }
        }
        [IO.File]::WriteAllBytes($adapt.Path, $raw)
        Assert-Cache (!(Restore-VideoCache $adapt $target)) "accepted $invalid cache"
        Assert-Cache (![IO.File]::Exists($target) -and ![IO.File]::Exists("$target.partial")) "leaked $invalid data"
    }
    Save-VideoCache $adapt $copy $hash
    Assert-Cache ((Restore-VideoCache $adapt $target) -ceq $hash) 'atomic repair'
    [IO.File]::WriteAllText($target,'independent')
    Assert-Cache ((Get-ContentHash $copy) -eq $hash) 'changed source'
    [IO.File]::Delete($target)
    Assert-Cache ((Restore-VideoCache $adapt $target) -ceq $hash) 'cache shared a writable output'
    $blocked = New-Bk2CacheEntry $copy $other $encoder
    Save-VideoCache $blocked $source $other $verified
    Assert-Cache ((Get-ContentHash $copy) -eq $hash) 'cache path collision'
    Assert-Cache (@(Get-ChildItem -LiteralPath $dir | Where-Object { $_.Name -like '*.cache.*' }).Count -eq 0) 'left cache temp files'
    Write-Host "$script:checks cache checks passed."
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force
}
