#Requires -Version 5.1
# Offline. Exercise the real dependency formatters with a synthetic file identity.
$ErrorActionPreference = 'Stop'
$tools = Join-Path $PSScriptRoot '..\tools'
. (Join-Path $tools 'scripts\encoder.ps1')
$count = 0
function Check($Condition, $What) {
    if (!$Condition) { throw "Failed: $What" }
    $script:count++
}
$expected = @{
    '2025.05' = @('00df5b03a4e5a09df1d36799b512b3fef72e1027feb994b6aa20afbd27ea89f8','VERIFIED')
    '2026.06' = @('783c15fd5b355457203fa760fc3d768b1354fc78a2c086ef82c3d3b6a9ebf810','VERIFIED')
    '2026.11' = @('c14a2c016f7effaae511fe7c9f3472cbf6136f34b567c82377a0276ca1891c74','EXTENDED')
    '2026.12' = @('4ff8d776859e0a48d7f0978a96cfabf4e8171d049b7fbe986dc0d8b785efb628','EXTENDED')
}
$builds = @(Get-RadBuildHistory)
Check ($builds.Count -eq $expected.Count -and @($builds.SHA256 | Sort-Object -Unique).Count -eq $expected.Count) 'unique builds'
Check ($RadSwitch -ceq '/V6344') 'review compatibility evidence before changing compressor settings'

# Read the dependency function definitions only, without host probes or downloads.
$errors = $null
$tree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $tools 'deps.ps1'),[ref]$null,[ref]$errors)
if ($errors) { throw $errors[0] }
foreach ($name in 'Get-DepSpecs','Get-DepStatus','Format-CheckLines') {
    $fn = $tree.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    . ([scriptblock]::Create($fn.Extent.Text))
}
$DepManifest = Get-Content -LiteralPath (Join-Path $tools 'dependencies.json') -Raw | ConvertFrom-Json
$dllSpec = Get-DepSpecs | Where-Object { $_.id -eq 'binkdll' }
Check ($dllSpec.condition -match 'Extended .*requires the game DLL even with a supplied WEM') 'extended decoder requirement'
Check ($dllSpec.condition -match 'Only the legacy format can skip .* with a supplied WEM and an available notice video') 'legacy decoder exception'
$ProjectRoot = 'fixture'
$DepsRoot = 'fixture'
function Find-WprojPath {}
function Find-Hd2GameDirPath {}
function Find-Radvideo64Path { 'fixture\radvideo64.exe' }
function Get-ToolIdentity { $script:identity }
$radSpec = Get-DepSpecs | Where-Object { $_.id -eq 'radvideo64' }
function Get-DepSpecs { $radSpec }

foreach ($build in $builds) {
    $v = $build.Version
    $expectedStatus = $expected[$v][1]
    Check ($build.SHA256 -cmatch '^[0-9a-f]{64}\z' -and $build.SHA256 -ceq $expected[$v][0]) "identity $v"
    $identity = @{ Version=$v; SHA256=$expected[$v][0].ToUpperInvariant() }
    $result = Get-RadCompatibility $identity
    Check ($result.Status -ceq $expectedStatus -and $result.Version -ceq $v) "build $v"
    $flags = if ($expectedStatus -ceq 'EXTENDED') { 0x08040012 } else { 0x40012 }
    Check ($result.ExpectedFlags -eq $flags) "flags $v"
    $row = Get-DepStatus (Get-DepSpecs)
    Check ($row.installed -and $row.radStatus -ceq $expectedStatus -and $row.radVersion -ceq $v) "detected $v"
    $lines = @(Format-CheckLines 6>&1)
    Check ($lines.Count -eq 2 -and $lines[1].ToString().EndsWith("|radVersion=$v|radStatus=$expectedStatus")) "GUI fields $v"
    Check ((Get-RadAdvice $result).Contains('0x08040012') -eq ($expectedStatus -eq 'EXTENDED')) "advice $v"
    $identity.SHA256 = $build.SHA256.Substring(0,63) + $(if ($build.SHA256.EndsWith('0')) { '1' } else { '0' })
    Check ((Get-RadCompatibility $identity).Status -ceq 'UNTESTED') "same version and 63-digit prefix $v"
    $identity.SHA256 = $build.SHA256.Substring(0,12)
    Check ((Get-RadCompatibility $identity).Status -ceq 'UNTESTED') "partial hash $v"
}
foreach ($v in '2026.09','2026.10','2027.01','2032.04.1','2026.12.1') {
    $identity = @{Version=$v;SHA256=$builds[0].SHA256}
    $result = Get-RadCompatibility $identity
    Check ($result.Status -ceq 'UNTESTED' -and $result.Version -ceq $v -and
        (Get-RadAdvice $result) -match 'preflight') "unverified version $v"
}
foreach ($v in 'unknown','2026.13','2026.12|radStatus=VERIFIED',"2026.12`n",@('2026.12')) {
    $identity = @{Version=$v;SHA256=$builds[-1].SHA256}
    $result = Get-RadCompatibility $identity
    Check ($result.Status -ceq 'UNTESTED' -and $result.Version -ceq 'unknown') 'invalid version'
}
function Get-ToolIdentity { throw 'unreadable fixture' }
$row = Get-DepStatus (Get-DepSpecs)
Check (!$row.installed -and $row.radVersion -ceq 'unknown' -and $row.radStatus -ceq 'UNTESTED') 'unreadable'
# The real finished movie may contain one multiplexed track even though
# the synthetic preflight is silent. Offsets remain relative to video2.
function New-ExtendedSample($Tracks) {
    $base = 80 + 12 * $Tracks
    $len = $base + 16 + 48
    $data = [byte[]]::new($len)
    [Text.Encoding]::ASCII.GetBytes('KB2n').CopyTo($data,0)
    $values = @(($len - 8),3,16,3,1280,720,30,1,0x08040012,$Tracks)
    for ($i=0;$i -lt $values.Length;$i++) { [BitConverter]::GetBytes([uint32]$values[$i]).CopyTo($data,4+4*$i) }
    for ($i=0;$i -le 3;$i++) { [BitConverter]::GetBytes([uint32]($base+16+16*$i)).CopyTo($data,$base+4*$i) }
    return ,$data
}
foreach ($tracks in 0,1,2) {
    $sample = New-ExtendedSample $tracks
    foreach ($mutate in -1,4,8,12,16,20,24,28,32,36,40,($sample.Length-64),($sample.Length-52)) {
        $bytes = [byte[]]$sample.Clone()
        if ($mutate -ge 0) {
            $bad = if ($mutate -in 28,32) { 0 } else { [uint32]::MaxValue }
            [BitConverter]::GetBytes([uint32]$bad).CopyTo($bytes,$mutate)
        }
        $stream = [IO.MemoryStream]::new([byte[]](@(1,2,3,4)+$bytes))
        try {
            $stream.Position=2
            $ok=$true
            try { Assert-RadExtendedHeader -Stream $stream -Frames 3 -Offset 4 -Length $bytes.Length }
            catch { $ok=$false }
            Check ($ok -eq ($mutate -eq -1 -and $tracks -le 1) -and $stream.Position -eq 2) "layout $tracks/$mutate"
        } finally { $stream.Dispose() }
    }
}
$marker='HD2_DECODE_OK frames=3 total=3'
Check (Test-RadDecodeProof @('progress',$marker,'') 3 0) 'complete decode'
Check (!(Test-RadDecodeProof @($marker,$marker) 3 0)) 'duplicate decode'
Check (!(Test-RadDecodeProof @('HD2_DECODE_ERROR broken',$marker) 3 0)) 'mixed decoder output'
Check (!(Test-RadDecodeProof @($marker,'trailing output') 3 0)) 'trailing decoder error'
Check (!(Test-RadDecodeProof @($marker) 3 1)) 'nonzero exit'
Check (!(Test-RadDecodeProof @($marker) 4 0)) 'wrong total'
Check (!(Test-RadDecodeProof @() 4 0)) 'empty response'

$buildTree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\build-mod.ps1'),[ref]$null,[ref]$errors)
if ($errors) { throw $errors[0] }
$finder = $buildTree.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Find-BinkDll'},$true)
. ([scriptblock]::Create($finder.Extent.Text))
& {
    $Bink = 'local'
    $GameDir = ''
    function Test-Path($LiteralPath,$PathType) { $PathType -eq 'Leaf' -and $LiteralPath -in 'local\bink2w64.dll','game\bin\bink2w64.dll' }
    Check ((Find-BinkDll 'game') -eq 'local\bink2w64.dll') 'standard fallback'
    Check ((Find-BinkDll 'game' -RequireGame) -eq 'game\bin\bink2w64.dll') 'extended chooses game DLL'
    Check ($null -eq (Find-BinkDll 'missing' -RequireGame)) 'extended refuses stale DLL'
    Check ($null -eq (Find-BinkDll '' -RequireGame)) 'extended requires game'
}
Write-Host "PASS $count RAD history and dependency checks"
