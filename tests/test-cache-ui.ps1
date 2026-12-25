# Exercise an offscreen .NET Framework WinForms build under Windows PowerShell 5.1.
# Only the isolated fake build and Stats command below may run.
param([string]$Exe = (Join-Path $PSScriptRoot '..\hd2-intro-modder.exe'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Exe).Path))
$main = $assembly.GetType('Hd2IntroModder.MainForm',$true)
$stats = $assembly.GetType('Hd2IntroModder.CacheStats',$true)
$static = [Reflection.BindingFlags]'Static,Public,NonPublic'
$instance = [Reflection.BindingFlags]'Instance,Public,NonPublic'
$script:checks = 0
function Assert-Ui($Condition,[string]$Message) {
    if (!$Condition) { throw $Message }
    $script:checks++
}
function Get-UiField([string]$Name) { return $main.GetField($Name,$instance).GetValue($form) }
function Set-UiField([string]$Name,$Value) { $main.GetField($Name,$instance).SetValue($form,$Value) }
function Wait-UiIdle {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        [Windows.Forms.Application]::DoEvents()
        if ($timer.Elapsed.TotalSeconds -gt 15) { throw 'UI did not return to idle' }
        Start-Sleep -Milliseconds 15
    } while ((Get-UiField proc) -or (Get-UiField cacheBusy))
    [Windows.Forms.Application]::DoEvents()
}
$parser = $main.GetMethod('TryParseCacheEvent',$static)
foreach ($stage in 'L1','L2') {
    foreach ($state in 'HIT','MISS','FORCE','SKIP','OFF','REJECT') {
        $values = [object[]]@("HD2_CACHE|$stage|$state",$null,$null)
        Assert-Ui ($parser.Invoke($null,$values) -and $values[1] -ceq $stage -and $values[2] -ceq $state) 'Event roundtrip'
    }
}
foreach ($bad in 'HD2_CACHE|L3|HIT','HD2_CACHE|L1|INVALID','HD2_CACHE|L2|HIT|x','[cache] bk2 hit','HD2_CACHE_STATS|1') {
    Assert-Ui (!$parser.Invoke($null,@($bad,$null,$null))) 'Malformed event accepted'
}
$parseStats = $stats.GetMethod('TryParse',$static)
$values = [object[]]@('HD2_CACHE_STATS|3|5368709120|2|4294967296|10|1|12|0',$null)
Assert-Ui ($parseStats.Invoke($null,$values)) 'Expected 64-bit statistics'
Assert-Ui ($stats.GetField('FfmpegBytes',$instance).GetValue($values[1]) -eq 5GB) 'Statistics truncated'
foreach ($bad in 'HD2_CACHE_STATS|0|1','HD2_CACHE_STATS|-1|0|0|0|0|0|0|0','bad|1|1|1|1|1|1|1|1') {
    Assert-Ui (!$parseStats.Invoke($null,@($bad,$null))) 'Malformed stats accepted'
}

$dir = Join-Path ([IO.Path]::GetTempPath()) ('hd2_ui_' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
$form = $null
try {
    $fake = Join-Path $dir 'build-mod.ps1'
    $control = Join-Path $dir 'cache-control.ps1'
    [IO.File]::WriteAllText($control, @'
param([string]$Action)
if ($Action -ne 'Stats') { throw 'Unexpected UI operation' }
'HD2_CACHE_STATS|1|1073741824|2|2147483648|8|0|0|0'
'@)
    [IO.File]::WriteAllText($fake, @'
param([string]$Video,[switch]$ForceRebuild)
if ($ForceRebuild) {
    Write-Host 'HD2_CACHE|L1|FORCE'
    Write-Host 'HD2_CACHE|L2|OFF'
    Write-Host '[SKIP] no bink2w64.dll'
    exit 0
}
Write-Host 'HD2_CACHE|L1|SKIP'
Write-Host 'HD2_CACHE|L2|HIT'
Write-Host 'HD2_CACHE|L2|REJECT'
exit 1
'@)
    $form = [Activator]::CreateInstance($main)
    [void]$form.Handle
    Set-UiField rootDir $dir
    Set-UiField scriptPath $fake
    Set-UiField cacheScriptPath $control
    (Get-UiField txtVideo).Text = $fake
    $force = Get-UiField chkForceRebuild
    $buildArgs = $main.GetMethod('BuildArguments',$instance)
    Assert-Ui ($buildArgs.Invoke($form,@($fake.PSObject.BaseObject,'')) -notmatch 'ForceRebuild|NoCache') 'Default should reuse cache'
    $force.Checked = $true
    Assert-Ui ($buildArgs.Invoke($form,@($fake.PSObject.BaseObject,'')) -match ' -ForceRebuild\b') 'Force checkbox not connected'
    $start = $main.GetMethod('StartBuild',$instance)
    [void]$start.Invoke($form,$null)
    Assert-Ui (!$force.Checked -and !$force.Enabled -and !(Get-UiField btnCache).Enabled) 'Build controls not locked or one-shot flag retained'
    Wait-UiIdle
    Assert-Ui ((Get-UiField skippedVideoCheck) -and (Get-UiField lblStatus).Text -notmatch 'exit 0') 'Last-line decode warning lost'
    Assert-Ui ((Get-UiField lblCacheUsage).Text -match '8 GiB') 'Usage was not refreshed after build'
    Assert-Ui ((Get-UiField btnCache).Enabled -and $force.Enabled) 'Build controls not restored'
    $l1 = (Get-UiField lblCacheL1).Text
    $l2 = (Get-UiField lblCacheL2).Text
    [void]$start.Invoke($form,$null)
    Wait-UiIdle
    Assert-Ui (!(Get-UiField skippedVideoCheck) -and (Get-UiField lblStatus).Text -match 'exit 1') 'Previous build status leaked'
    Assert-Ui ((Get-UiField lblCacheL1).Text -ne $l1 -and (Get-UiField lblCacheL2).Text -ne $l2) 'Stage events did not update'
    $rejected = (Get-UiField lblCacheL2).Text
    [void]$main.GetMethod('ApplyCacheEvent',$instance).Invoke($form,@('L2','REJECT'))
    Assert-Ui ((Get-UiField lblCacheL2).Text -ceq $rejected) 'Final rejection lost'
    $dialogType = $assembly.GetType('Hd2IntroModder.CacheForm',$true)
    $dialog = [Activator]::CreateInstance($dialogType,$instance,$null,@($control.PSObject.BaseObject),$null)
    try {
        [void]$dialog.Handle
        $run = $dialogType.GetMethod('Run',$instance)
        $busy = $dialogType.GetField('busy',$instance)
        $clear = $dialogType.GetField('btnClearAll',$instance).GetValue($dialog)
        Assert-Ui (!$clear.Enabled) 'Clear enabled without statistics'
        [void]$run.Invoke($dialog,@('Stats'))
        Assert-Ui ($busy.GetValue($dialog) -and !$clear.Enabled) 'Dialog not locked during query'
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($busy.GetValue($dialog)) {
            [Windows.Forms.Application]::DoEvents()
            if ($timer.Elapsed.TotalSeconds -gt 15) { throw 'Dialog refresh timed out' }
            Start-Sleep -Milliseconds 15
        }
        Assert-Ui ($clear.Enabled) 'Clear disabled for nonempty cache'
        Assert-Ui ($dialogType.GetField('numLimit',$instance).GetValue($dialog).Value -eq 8) 'Missing configured limit'
        Assert-Ui ($dialogType.GetField('lblFfmpeg',$instance).GetValue($dialog).Text -match '1 GiB') 'Wrong FFmpeg usage'
        Assert-Ui ($dialogType.GetField('lblBk2',$instance).GetValue($dialog).Text -match '2 GiB') 'Wrong BK2 usage'
    } finally { $dialog.Dispose() }
    Write-Host "$script:checks cache UI checks passed."
} finally {
    if ($form) { $form.Dispose() }
    if ([IO.Directory]::Exists($dir)) { Remove-Item -LiteralPath $dir -Recurse -Force }
}
