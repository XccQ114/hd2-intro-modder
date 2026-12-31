# Windows PowerShell 5.1, STA. No Show/Load/Shown, external scripts or display changes.
param([string]$Exe = (Join-Path $PSScriptRoot '..\hd2-intro-modder.exe'))
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (!('DpiTestThread' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DpiTestThread {
    [DllImport("user32.dll")]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
}
'@
}
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Exe).Path))
$fit = $assembly.GetType('Hd2IntroModder.DpiLayout',$true).GetMethod('Fit',[Reflection.BindingFlags]'Static,NonPublic')
$cases = @(
    @{Name='MainForm';       Args=@();            Width=860; Height=640}
    @{Name='CacheForm';      Args=@('fake');      Width=520; Height=245}
    @{Name='DeploymentForm'; Args=@('fake');      Width=800; Height=475}
    @{Name='SubtitleForm';   Args=@('fake','');   Width=794; Height=420}
    @{Name='DepsForm';       Args=@('fake','');   Width=880; Height=640}
)
function Assert-Layout($Condition, $Message) {
    if (!$Condition) { throw "$mode $($case.Name) $Message" }
}

function Test-Layout($case, $scale, $area) {
    $type = $assembly.GetType("Hd2IntroModder.$($case.Name)",$true)
    $form = [Activator]::CreateInstance($type,[Reflection.BindingFlags]'Instance,Public,NonPublic',$null,[object[]]$case.Args,$null)
    $fonts = @()
    try {
        if ($area) {
            # Construct in a 96-DPI thread. Model the larger system font before
            # exercising exactly the same geometry code as the EXE.
            Assert-Layout ($form.ClientSize.Width -eq $case.Width) 'expected 96 DPI baseline'
            foreach ($element in @($form.Controls) + @($form)) {
                $font = $element.Font
                if ($element -ne $form -and $font.Equals($form.Font)) { continue }
                $newFont = [Drawing.Font]::new($font.FontFamily,($font.SizeInPoints*$scale),$font.Style)
                $fonts += $newFont
                $element.Font = $newFont
            }
            $fit.Invoke($null,@($form,[single]$scale,$area))
            if ($case.Name -eq 'DepsForm') {
                # Resize event already attached in the constructed dialog.
                $type.GetMethod('ReflowDetail',[Reflection.BindingFlags]'NonPublic,Instance').Invoke($form,$null)
            }
            Assert-Layout ($form.Width -le $area.Width -and $form.Height -le $area.Height) 'exceeds work area'
        }
        [void]$form.Handle
        foreach ($child in $form.Controls) { [void]$child.Handle }
        if ($area -and !$form.MinimumSize.IsEmpty -and $area.Width -eq 800) {
            $form.Size = $form.MinimumSize
        }
        $form.PerformLayout()
        $rect = $form.DisplayRectangle
        Assert-Layout (!$form.Visible) 'unexpected visible window'
        if (!$area -or $area.Width -gt 800) {
            Assert-Layout ($rect.Width -ge [Math]::Round($case.Width*$scale)-1 -and
                $rect.Height -ge [Math]::Round($case.Height*$scale)-1) "short content $rect"
        }
        if ($case.Name -eq 'MainForm') {
            $flags = [Reflection.BindingFlags]'Instance,NonPublic'
            $depsType = $assembly.GetType('Hd2IntroModder.DepsForm',$true)
            $parse = $depsType.GetMethod('ParseDeps',[Reflection.BindingFlags]'Static,NonPublic')
            $lines = [string[]]@('CHECK|depsRoot=legacy',
                'DEP|id=radvideo64|installed=1|path=rad.exe|radVersion=2026.12|radStatus=EXTENDED',
                'DEP|id=python|installed=1|path=python.exe','DEP|id=ffmpeg|installed=1|path=ffmpeg.exe',
                'DEP|id=wwise|installed=1|path=wwise.exe','DEP|id=binkdll|installed=1|path=decoder.dll')
            $list = $parse.Invoke($null,@($lines,[string[]]@('','')))
            $type.GetField('btnDeps',$flags).GetValue($form).Enabled = $true
            $type.GetField('lblStatus',$flags).GetValue($form).Text = $type.GetField('dependencyStatus',$flags).GetValue($form)
            $type.GetMethod('ShowDependencySummary',$flags).Invoke($form,(,$list))
            Assert-Layout ($type.GetField('lblHint',$flags).GetValue($form).Text -match 'WEM') 'Missing extended guidance'
        }
        if ($case.Name -eq 'DepsForm') {
            $fields = [Reflection.BindingFlags]'Instance,NonPublic'
            $parse = $type.GetMethod('ParseDepLine',[Reflection.BindingFlags]'Static,NonPublic')
            $deps = $type.GetField('deps',$fields).GetValue($form)
            foreach ($line in 'DEP|id=python|installed=0|auto=1|sources=primary;mirror',
                               'DEP|id=ffmpeg|installed=0|auto=1|sources=primary',
                               'DEP|id=wwise|installed=0|auto=0|url=manual',
                               'DEP|id=radvideo64|installed=1|path=rad.exe|url=vendor|radVersion=2026.12|radStatus=INCOMPATIBLE') {
                $deps.Add($parse.Invoke($null,@($line)))
            }
            $type.GetMethod('FillGrid',$fields).Invoke($form,$null)
            $grid = $type.GetField('grid',$fields).GetValue($form)
            $choices = $grid.Rows[0].Cells['url']
            Assert-Layout ($choices -is [Windows.Forms.DataGridViewComboBoxCell] -and !$choices.ReadOnly -and
                $choices.Value -eq 'primary' -and ($choices.Items -join ',') -eq 'primary,mirror') 'Mirror list not restricted'
            Assert-Layout ($grid.Rows[1].Cells['url'].ReadOnly -and $grid.Rows[2].Cells['url'].ReadOnly) 'Editable fixed source'
            $rad = $grid.Rows[3]
            $grid.CurrentCell = $rad.Cells['name']
            $rad.Selected = $true
            $detail = $type.GetField('lblDetail',$fields).GetValue($form)
            Assert-Layout ($detail.Text -match '2026\.12' -and $rad.Cells['url'].ReadOnly) 'RAD details missing'
            $warning = @($form.Controls | Where-Object { $_ -is [Windows.Forms.Label] -and $_.Text -match 'RAD' -and $_.Bottom -lt $grid.Top })
            Assert-Layout ($warning.Count -eq 1 -and $warning[0].Text -match '\u4fdd\u7559' -and
                $warning[0].Text -notmatch '2026\.1[12]') 'Missing or obsolete RAD warning before download URLs'
            foreach ($label in $warning[0],$detail) {
                $height = [Windows.Forms.TextRenderer]::MeasureText($label.Text,$label.Font,
                    [Drawing.Size]::new($label.Width,4000),[Windows.Forms.TextFormatFlags]::WordBreak).Height
                Assert-Layout ($height -le $label.Height) "Clipped RAD text $height $($label.Height)"
            }
        }
        $seen = @()
        foreach ($c in $form.Controls) {
            if ($c -is [Windows.Forms.Label] -and !$c.Text) { continue }
            $id = "$($c.GetType().Name) $($c.Bounds)"
            Assert-Layout ($rect.Contains($c.Bounds)) "outside $rect $id"
            foreach ($prior in $seen) {
                Assert-Layout (!$prior.Bounds.IntersectsWith($c.Bounds)) "overlap $id with $($prior.Bounds)"
            }
            $seen += $c
            if ($c -is [Windows.Forms.Button]) {
                $text = [Windows.Forms.TextRenderer]::MeasureText($c.Text,$c.Font)
                Assert-Layout ($text.Width -lt $c.Width -and $text.Height -lt $c.Height) "clipped $id $text"
            }
            if ($c -is [Windows.Forms.DataGridView]) {
                Assert-Layout ($c.Columns['name'].Width -ge [Math]::Floor(190*$scale)) 'narrow dependency column'
            }
            if ($c -is [Windows.Forms.ComboBox]) {
                Assert-Layout ($c.Items.Count -eq 15) 'expected 15 languages'
                for ($i=0; $i -lt 15; $i++) {
                    $c.SelectedIndex = $i
                    $label = $c.GetItemText($c.SelectedItem)
                    $width = [Windows.Forms.TextRenderer]::MeasureText($label,$c.Font).Width
                    Assert-Layout ($label -and $width + 21*$scale -lt $c.Width) "clipped language $i"
                }
            }
        }
        if ($case.Name -in 'MainForm','SubtitleForm') {
            $exports = @($seen | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -match 'Export diagnostics' })
            Assert-Layout ($exports.Count -eq 1 -and $exports[0].Text -match '[^\x00-\x7f]') 'Bilingual export missing'
        }
        if ($form.AutoScroll) {
            foreach ($button in $seen | Where-Object { $_ -is [Windows.Forms.Button] }) {
                $form.ScrollControlIntoView($button)
                Assert-Layout ($form.ClientRectangle.Contains($button.Bounds)) "unreachable $($button.Bounds) $([Windows.Forms.TextRenderer]::MeasureText($button.Text,$button.Font))"
            }
        }
        if ($case.Name -eq 'SubtitleForm') {
            Assert-Layout (@($form.Controls | Where-Object { $_ -is [Windows.Forms.ComboBox] }).Count -eq 1) 'selector missing'
        }
    } finally {
        $form.Dispose()
        foreach ($font in $fonts) { $font.Dispose() }
    }
}

# The real application calls SetProcessDPIAware. Scope its equivalent to this
# thread, then switch only this thread to 96 DPI for deterministic simulations.
$original = [DpiTestThread]::SetThreadDpiAwarenessContext([IntPtr](-2))
if (!$original.ToInt64()) { throw 'Cannot enter system-DPI-aware context' }
try {
    [Windows.Forms.Application]::EnableVisualStyles()
    $graphics = [Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    try { $dpi = $graphics.DpiX } finally { $graphics.Dispose() }
    $mode = "system $dpi DPI"
    foreach ($case in $cases) { Test-Layout $case ($dpi/96) $null }
    Write-Output "PASS $mode, 5 hidden forms, 15 languages"
    if (![DpiTestThread]::SetThreadDpiAwarenessContext([IntPtr](-1)).ToInt64()) { throw 'Cannot enter 96 DPI context' }
    foreach ($percent in 100,125,150,200) {
        foreach ($area in [Drawing.Size]::new(3840,2160),[Drawing.Size]::new(800,540)) {
            $mode = "simulated $percent% $area"
            foreach ($case in $cases) { Test-Layout $case ($percent/100) $area }
            Write-Output "PASS $mode, 5 hidden forms, 15 languages"
        }
    }
} finally {
    [void][DpiTestThread]::SetThreadDpiAwarenessContext($original)
}
