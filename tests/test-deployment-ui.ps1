# Windows PowerShell 5.1. Load WinForms offscreen. Only local fixtures perform checks or generation.
param([string]$Exe = (Join-Path $PSScriptRoot '..\hd2-intro-modder.exe'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$path = (Resolve-Path -LiteralPath $Exe).Path
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($path))
$dialogType = $assembly.GetType('Hd2IntroModder.DeploymentForm',$true)
$instance = [Reflection.BindingFlags]'Instance,Public,NonPublic'
$script:checks = 0
function Assert-DeploymentUi($Condition,[string]$Message) {
    if (!$Condition) { throw $Message }
    $script:checks++
}
function Get-DialogField([string]$Name) {
    return $dialogType.GetField($Name,$instance).GetValue($dialog)
}
function Start-FakeCheck {
    [void]$dialogType.GetMethod('CheckNow',$instance).Invoke($dialog,$null)
    Assert-DeploymentUi ((Get-DialogField busy) -and !(Get-DialogField check).Enabled -and
        !(Get-DialogField game).Enabled -and !(Get-DialogField browse).Enabled) 'Expected busy state'
}
function Wait-FakeCheck {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        [Windows.Forms.Application]::DoEvents()
        if ($timer.Elapsed.TotalSeconds -gt 15) { throw 'Checker did not finish' }
        Start-Sleep -Milliseconds 10
    } while (Get-DialogField busy)
    Assert-DeploymentUi ((Get-DialogField check).Enabled -and (Get-DialogField game).Enabled -and
        (Get-DialogField browse).Enabled) 'Controls not restored'
}
Assert-DeploymentUi ($assembly.GetName().Version.ToString() -eq '1.4.1.0') 'Assembly version'
Assert-DeploymentUi ([Diagnostics.FileVersionInfo]::GetVersionInfo($path).FileVersion -eq '1.4.1.0') 'File version'

$root = Join-Path ([IO.Path]::GetTempPath()) ('hd2_deploy_' + [guid]::NewGuid().ToString('N'))
$dialog = $null
$main = $null
try {
    $folder = Join-Path $root ([char]0x6e38 + [string][char]0x620f + " [test] & 'check';$" + '(Write-Output X)')
    [void][IO.Directory]::CreateDirectory($folder)
    $fake = Join-Path $root 'test checker.ps1'
    [IO.File]::WriteAllText($fake,@'
param([string]$GameDir)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
if ($args.Count -ne 0) { throw 'unexpected arguments' }
if (!$PSBoundParameters.ContainsKey('GameDir')) {
    'HD2_DEPLOYMENT|checked=unknown|deployed=0|conflict=0|unknown=1'
    'No manager data'
    exit 0
}
if ($GameDir -cne [IO.Directory]::GetDirectories($PSScriptRoot)[0]) { throw 'wrong folder' }
'HD2_DEPLOYMENT|checked=2|deployed=1|conflict=1|unknown=0'
'Details from selected root: ' + [char]0x6e38 + [char]0x620f
exit 0
'@)
    $mainType = $assembly.GetType('Hd2IntroModder.MainForm',$true)
    $main = [Activator]::CreateInstance($mainType)
    $button = $mainType.GetField('btnDeployment',$instance).GetValue($main)
    Assert-DeploymentUi ($button.Text -match 'Deployment' -and $button.Text -match '[^\x00-\x7F]') 'Missing bilingual entry'
    [void]$main.Handle
    $main.Size = $main.MinimumSize
    $main.PerformLayout()
    Assert-DeploymentUi ($main.ClientRectangle.Contains($button.Bounds)) 'Clipped deployment button'
    foreach ($other in 'lblHint','lblCacheL2','btnCache','txtLog') {
        $bounds = $mainType.GetField($other,$instance).GetValue($main).Bounds
        Assert-DeploymentUi (!$button.Bounds.IntersectsWith($bounds)) "Overlaps $other"
    }
    $mainType.GetField('rootDir',$instance).SetValue($main,$root.PSObject.BaseObject)
    $busy = $mainType.GetField('cacheBusy',$instance)
    foreach ($value in $true,$false) {
        $busy.SetValue($main,$value)
        [void]$mainType.GetMethod('UpdateCacheControls',$instance).Invoke($main,$null)
        Assert-DeploymentUi ($button.Enabled -ne $value) 'Build and cache exclusion'
    }
    $dialog = [Activator]::CreateInstance($dialogType,$instance,$null,@($fake.PSObject.BaseObject),$null)
    [void]$dialog.Handle
    $status = Get-DialogField status
    $counts = Get-DialogField counts
    $report = Get-DialogField report
    $game = Get-DialogField game
    Assert-DeploymentUi ($report.ReadOnly -and $dialog.Text -match 'Deployment') 'Read-only report'
    Start-FakeCheck
    Wait-FakeCheck
    Assert-DeploymentUi ($counts.Text -match 'unknown.+Deployed pairs: 0' -and $status.Text -match 'status unknown') 'Unknown manager shown as safe'
    $game.Text = $folder + '\'
    Assert-DeploymentUi (!$counts.Text -and !$status.Text -and !$report.Text) 'Old folder result retained'
    Start-FakeCheck
    Wait-FakeCheck
    Assert-DeploymentUi ($counts.Text -match 'Checked: 2.+Deployed pairs: 1' -and $status.Text -match 'Conflict detected') 'Conflict with exit 0'
    Assert-DeploymentUi ($report.Text -ceq ('Details from selected root: ' + [char]0x6e38 + [char]0x620f)) 'Lost UTF-8 checker details'
    $game.Text = $folder + '" -ManagerData "invalid'
    Start-FakeCheck
    Wait-FakeCheck
    Assert-DeploymentUi (!$counts.Text -and $report.Text -match 'existing game folder') 'Invalid folder accepted'
    $game.Clear()
    [IO.File]::WriteAllText($fake,"'HD2_DEPLOYMENT|checked=0|deployed=0|conflict=0|unknown=0'")
    Start-FakeCheck
    Wait-FakeCheck
    Assert-DeploymentUi ($status.Text -match 'No conflict detected' -and $counts.Text -match 'Checked: 0') 'Empty deployment'
    foreach ($body in "'bad report'", "'HD2_DEPLOYMENT|checked=1|deployed=1|conflict=0|unknown=0'; exit 1") {
        [IO.File]::WriteAllText($fake,$body)
        Start-FakeCheck
        Wait-FakeCheck
        Assert-DeploymentUi (!$counts.Text -and $status.Text -match 'unavailable') 'Error treated as success'
    }
    [IO.File]::Delete($fake)
    Start-FakeCheck
    Wait-FakeCheck
    Assert-DeploymentUi (!$counts.Text -and $report.Text -match 'Missing script') 'Missing checker'
    Assert-DeploymentUi ([IO.Directory]::GetFileSystemEntries($folder).Length -eq 0) 'Modified game folder'
    # Exercise the experimental entry without accessing real game files or management tools.
    $type = $assembly.GetType('Hd2IntroModder.SubtitleForm',$true)
    Assert-DeploymentUi ((Get-DialogField subtitles).Enabled) 'Optional subtitle action unavailable'
    $tools = Join-Path $root 'tools'
    [void][IO.Directory]::CreateDirectory($tools)
    [IO.File]::WriteAllText((Join-Path $tools 'deps.ps1'),@'
param([switch]$Check,[switch]$Lines)
if (!$Check -or !$Lines -or $args.Count) { throw 'Expected a read-only dependency query' }
$python = (Get-Command python -ErrorAction Stop).Source
'DEP|id=python|installed=1|path=lossy|path64=' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($python))
'@)
    $cli = Join-Path $tools 'intro-subtitles.py'
    [IO.File]::WriteAllText($cli,@'
import sys
from pathlib import Path
args = sys.argv[1:]
assert len(args) == 6 and args[::2] == ['--game-dir', '--language', '--out-dir']
folder, locale, dest = args[1::2]
assert Path(folder).is_dir() and '[test]' in folder
assert Path(dest).name.startswith('intro-subtitles-' + locale + '-')
path = Path(dest)
assert path.parent == Path(__file__).parent.parent / 'output'
assert not path.exists()
path.mkdir(parents=True)
name = '9ba626afa44a3aa3.patch_1'
(path / name).write_text(locale, encoding='ascii')
print('HD2_INTRO_SUBTITLES|OK|' + locale + '|' + name)
'@)
    [IO.File]::WriteAllText((Join-Path $tools 'export-diagnostics.ps1'),@'
param([string]$GameDir,[string]$Language)
if ($args.Count -or $Language -cne 'zh-CN' -or $GameDir -notmatch '\[test\]') { throw 'missing arguments' }
$dest = Join-Path $PSScriptRoot '..\output\diagnostics'
[void][IO.Directory]::CreateDirectory($dest)
$name = 'hd2-diagnostics-' + [guid]::NewGuid().ToString('N') + '.json'
[IO.File]::WriteAllText((Join-Path $dest $name),'{}')
'HD2_DIAGNOSTICS|' + $name
'@)
    $panel = [Activator]::CreateInstance($type,$instance,$null,@($tools.PSObject.BaseObject,''),$null)
    try {
        [void]$panel.Handle
        function Get-SubtitleField([string]$Name) { return $type.GetField($Name,$instance).GetValue($panel) }
        function Invoke-SubtitleFixture([string]$Method = "Generate") {
            [void]$type.GetMethod($Method,$instance).Invoke($panel,$null)
            Assert-DeploymentUi ((Get-SubtitleField busy) -and !$submit.Enabled -and !$locale.Enabled -and !$field.Enabled) 'Generation busy state'
            $timer = [Diagnostics.Stopwatch]::StartNew()
            do {
                [Windows.Forms.Application]::DoEvents()
                if ($timer.Elapsed.TotalSeconds -gt 20) { throw 'Subtitle generation did not finish' }
                Start-Sleep -Milliseconds 10
            } while (Get-SubtitleField busy)
            Assert-DeploymentUi ($submit.Enabled -and $locale.Enabled -and $field.Enabled) 'Generation stayed locked'
        }
        $locale = Get-SubtitleField language
        $submit = Get-SubtitleField generate
        $diagnose = Get-SubtitleField diagnose
        Assert-DeploymentUi (!$diagnose.Enabled -and $diagnose.Text -match 'Export diagnostics') 'Subtitle diagnostics should require selection'
        $field = Get-SubtitleField game
        $result = Get-SubtitleField result
        Assert-DeploymentUi ($locale.SelectedIndex -eq -1 -and !$submit.Enabled) 'Default language must be unselected'
        $locale.SelectedIndex = 0
        Assert-DeploymentUi (!$submit.Enabled) 'Missing game folder accepted'
        $locale.SelectedIndex = -1
        $field.Text = $folder
        Assert-DeploymentUi (!$submit.Enabled) 'Missing language accepted'
        # Load the same allowlist as argparse, without calling main or touching game data.
        $generator = Join-Path $PSScriptRoot '..\tools\intro-subtitles.py'
        $codes = @(python -B -c "import runpy,sys; print(*runpy.run_path(sys.argv[1])['SUPPORTED'],sep=chr(10))" $generator)
        Assert-DeploymentUi ($LASTEXITCODE -eq 0 -and $codes.Count -eq 15) 'Expected 15 CLI languages'
        Assert-DeploymentUi ($locale.DropDownStyle -eq 'DropDownList' -and $locale.Items.Count -eq $codes.Count) 'Expected explicit single-language selection'
        Assert-DeploymentUi ($locale.Right -lt $submit.Left) 'Language selector overlaps the generate button'
        $displayCodes = @()
        foreach ($item in $locale.Items) {
            $label = $locale.GetItemText($item)
            Assert-DeploymentUi ($label -cmatch '^[\u4e00-\u9fff].+ / [A-Za-z].+ \(([a-z]{2,3}(?:-[A-Za-z0-9]+)*)\)$') "Missing bilingual label or code: $label"
            $code = $Matches[1]
            Assert-DeploymentUi ($codes -ccontains $code -and $displayCodes -cnotcontains $code) "Unsupported or duplicate code: $code"
            $displayCodes += $code
            $width = [Windows.Forms.TextRenderer]::MeasureText($label,$locale.Font).Width
            Assert-DeploymentUi ($width + [Windows.Forms.SystemInformation]::VerticalScrollBarWidth -lt $locale.Width) "Clipped label: $label"
        }
        Assert-DeploymentUi ($displayCodes[0] -ceq 'zh-CN' -and $displayCodes[1] -ceq 'en-US') 'Changed original language choices'
        $paths = @()
        foreach ($i in (0..($displayCodes.Count - 1)) + @(0)) {
            $locale.SelectedIndex = $i
            Assert-DeploymentUi (!$result.Text) 'Previous language result still visible'
            Invoke-SubtitleFixture
            $expected = $displayCodes[$i]
            $dest = $result.Lines[-1]
            Assert-DeploymentUi ($result.Text -match 'Generated, not installed' -and
                [IO.Path]::GetFileName($dest) -ceq '9ba626afa44a3aa3.patch_1' -and
                [IO.File]::ReadAllText($dest) -ceq $expected) ('Wrong subtitle output: ' + $result.Text)
            Assert-DeploymentUi ($paths -notcontains $dest) 'Repeated generation reused output path'
            $paths += $dest
        }
        Assert-DeploymentUi ([IO.Directory]::GetFileSystemEntries($folder).Length -eq 0) 'Generation modified game directory'
        Invoke-SubtitleFixture Diagnose
        Assert-DeploymentUi ($diagnose.Enabled -and $result.Text -match 'Diagnostics saved locally') 'Subtitle export arguments'
        [IO.File]::WriteAllText($cli,"import sys; sys.exit('ERROR: [CUE_CHANGED] private_message')")
        Invoke-SubtitleFixture
        Assert-DeploymentUi ($result.Text -match 'Opening subtitle changed') 'Missing translated subtitle failure'
        $field.Text = $root
        Invoke-SubtitleFixture
        Assert-DeploymentUi ($result.Text -match 'outside the game folder') 'Output under game directory accepted'
        $field.Text = $folder
        [IO.File]::WriteAllText($cli,"print('HD2_INTRO_SUBTITLES|OK|zh-CN|9ba626afa44a3aa3.patch_1')")
        Invoke-SubtitleFixture
        Assert-DeploymentUi ($result.Text -match 'Patch not confirmed') 'False success with no patch'
        [IO.File]::WriteAllText($cli,"import sys; sys.exit('test failure')")
        Invoke-SubtitleFixture
        Assert-DeploymentUi ($result.Text -match 'Generation failed' -and $result.Text -match 'test failure') 'Lost failure details'
    } finally { $panel.Dispose() }
    # Preserve exactly the displayed folder through powershell.exe -File. The
    # fixture only returns its arguments. It cannot install or download anything.
    $project = Join-Path $root ([char]0x6d4b + [string][char]0x8bd5 + " [project] & 'sample';$" + '(Write-Output X)')
    [void][IO.Directory]::CreateDirectory($project)
    $probe = Join-Path $project 'check destination.ps1'
    [IO.File]::WriteAllText($probe,@'
param([switch]$Download,[string]$Which,[string]$Source,[string]$DepsRoot)
if (!$Download -or $args.Count -or $Which -cne 'python,ffmpeg' -or $Source -cne 'python=a;ffmpeg=b') { exit 1 }
[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($DepsRoot))
'@)
    $depType = $assembly.GetType('Hd2IntroModder.DepsForm',$true)
    $dep = [Activator]::CreateInstance($depType,$instance,$null,@($probe.PSObject.BaseObject,$project.PSObject.BaseObject),$null)
    try {
        $static = [Reflection.BindingFlags]'Static,NonPublic'
        $parseDep = $depType.GetMethod('ParseDepLine',$static)
        $pythonPath = Join-Path $project ([char]::ConvertFromUtf32(0x1F3B5) + '\python.exe')
        $encodedPath = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pythonPath))
        $prefix = 'DEP|id=python|installed=1|path='
        $entry = $parseDep.Invoke($null,@($prefix + "lossy|path64=$encodedPath"))
        Assert-DeploymentUi ($entry.Installed -and $entry.Path -ceq $pythonPath) 'Lost Unicode Python path'
        $entry = $parseDep.Invoke($null,@($prefix + $pythonPath))
        Assert-DeploymentUi ($entry.Path -ceq $pythonPath) 'Legacy Python path lost'
        foreach ($bad in 'invalid!', '/w==', '') {
            $entry = $parseDep.Invoke($null,@($prefix + "legacy|path64=$bad"))
            Assert-DeploymentUi (!$entry.Path -and !$entry.Installed) 'Malformed encoded Python path accepted'
        }
        $parser = $depType.GetMethod('ParseCheckLine',$static)
        $validate = $depType.GetMethod('ValidateDownloadRoot',$instance)
        $dest = [IO.Path]::Combine($project,'deps')
        $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dest))
        $roots = [string[]]::new(2)
        $parser.Invoke($null,@("CHECK|depsRoot=lossy|depsRoot64=$b64",$roots))
        Assert-DeploymentUi ($roots[0] -ceq $dest) 'Lost Unicode destination'
        foreach ($bad in 'invalid!', '/w==', '') {
            $parser.Invoke($null,@("CHECK|depsRoot=$dest|depsRoot64=$bad",$roots))
            Assert-DeploymentUi (!$roots[0]) 'Malformed UTF-8 or Base64 accepted'
        }
        $parser.Invoke($null,@("CHECK|depsRoot=$dest",$roots))
        Assert-DeploymentUi ($roots[0] -ceq $dest) 'Legacy path lost'
        foreach ($bad in '', 'relative', "$dest\..\deps", ($dest + '" -Which x'), $probe, $folder) {
            Assert-DeploymentUi (!$validate.Invoke($dep,@([string]$bad))) 'Unexpected download root accepted'
        }
        $confirmed = $validate.Invoke($dep,@($dest + '\'))
        Assert-DeploymentUi ($confirmed -ceq $dest) 'First install path rejected'
        $tail = $depType.GetMethod('DownloadArguments',$static).Invoke($null,@($confirmed,'python,ffmpeg','python=a;ffmpeg=b'))
        $output = $depType.GetMethod('RunSync',$instance).Invoke($dep,@($tail))
        Assert-DeploymentUi ($output.Count -eq 1 -and $output[0] -ceq $b64) 'Confirmed destination changed in transit'
        [IO.File]::WriteAllText($dest,'occupied')
        Assert-DeploymentUi (!$validate.Invoke($dep,@($dest))) 'Regular file accepted as a directory'
        [IO.File]::Delete($dest)
        [void][IO.Directory]::CreateDirectory($dest)
        Assert-DeploymentUi ($validate.Invoke($dep,@($dest)) -ceq $dest) 'Existing directory rejected'
    } finally { $dep.Dispose() }
    Write-Host "$script:checks deployment UI checks passed."
} finally {
    if ($dialog) { $dialog.Dispose() }
    if ($main) { $main.Dispose() }
    if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root,$true) }
}
