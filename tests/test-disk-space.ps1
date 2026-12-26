#Requires -Version 5.1
# Offline sizing tests. Never fill/modify a volume to simulate ENOSPC.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\tools\scripts\disk-space.ps1')
function Check($Ok, $Name) { if (!$Ok) { throw "Failed: $Name" } }
$media = @{ Filter='scale=640:720,pad=1280:720:320:0'; Width=320; Height=360; Duration=10; Fps=120 }
$plan = Get-Hd2SpacePlan $media 1024 100 15 12 -ExternalWem -UseCache -Zip
Check ($plan.Work -eq (1280 * 720 * 60 * 10 * 0.06)) 'scaled frame and frame-rate cap'
Check ($plan.Cache -eq $plan.Work -and $plan.Archive -eq ($plan.Package + 1MB)) 'cache and zip'
Check ($plan.OutputMinimum -eq 127 -and $plan.WorkMinimum -eq 0) 'external WEM'
$audio = Get-Hd2SpacePlan $media 1024 100 15 0
Check ($audio.OutputMinimum -eq 115 -and $audio.Work -gt $plan.Work -and $audio.WorkMinimum -eq 0) 'short source audio must not block'
Check ($audio.Cache -eq 0 -and $audio.Archive -eq 0) 'optional steps'
$media.Filter=''; $media.Duration=[double]::NaN
$direct = Get-Hd2SpacePlan $media 5GB 100 15 10 -ExternalWem
Check ($direct.Work -eq 5GB) 'unknown duration and 64-bit input'
Check ((Measure-Hd2PackageBytes 100 15 17 5GB) -eq (5GB + 148)) 'aligned streams'
Check ((Measure-Hd2PackageBytes 100 16 16 1) -eq 133) 'no extra block'
Check ($null -eq (Get-Hd2VolumeSpace '\\test.invalid\unreachable\out')) 'UNC'
Check ($null -ne (Get-Hd2VolumeSpace $PSScriptRoot)) 'local drive'

$volume = @{ Volume='A'; Free=16MB + 42 }
Check ((Assert-Hd2SpaceBudget PACK $volume 42 42 6>&1 | Out-String) -match 'HD2_SPACE\|PACK\|OK\|16777258\|16777258') 'exact boundary'
Check ((Assert-Hd2SpaceBudget ZIP $volume 100 0 6>&1 | Out-String) -match 'ZIP\|LOW') 'estimate only'
Check ((Assert-Hd2SpaceBudget PLAN $null 50 10 6>&1 | Out-String) -match 'PLAN\|UNKNOWN') 'unknown free space'
function Get-Hd2VolumeSpace($Path) { @{ Volume=$Path; Free=16MB + 200 } }
$case = @{ Work=200; Cache=200; Package=200; Archive=0; WorkMinimum=100; OutputMinimum=101 }
$lines = Test-Hd2BuildSpace $case A B 6>&1 | Out-String
Check ($lines -match 'PLAN\|LOW\|16777616' -and $lines -match 'PLAN\|OK\|16777416') 'separate volumes'
try { Test-Hd2BuildSpace $case A A 6>$null; throw 'accepted insufficient combined space' }
catch { if ($_.Exception.Message -notmatch 'Insufficient disk space') { throw } }
Write-Host 'PASS disk estimates, per-volume budgets and hard limits'
