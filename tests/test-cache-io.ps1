# Windows PowerShell 5.1. Uses only synthetic files in a private temp directory.
$ErrorActionPreference = 'Stop'
$cacheScript = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\tools\scripts\cache.ps1')).Path
. $cacheScript

function Get-ContentHash([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-CacheIo($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-NoWriterStaging($Entry, [string]$Orphan) {
    $files = [IO.Directory]::GetFiles([IO.Path]::GetDirectoryName($Entry.Path))
    $leaks = $files | Where-Object {
        $_.StartsWith($Entry.Path + '.', [StringComparison]::OrdinalIgnoreCase) -and $_ -cne $Orphan
    }
    Assert-CacheIo (!$leaks) "Cache write leaked staging files: $leaks"
}

function Assert-RestoredEntry($Entry, [string]$Target, [string[]]$ExpectedHashes) {
    $hash = Restore-VideoCache $Entry $Target 6>$null
    Assert-CacheIo ($ExpectedHashes -ccontains $hash) 'Expected a complete cache hit.'
    Assert-CacheIo ((Get-ContentHash $Target) -ceq $hash) 'Restored bytes differ from the returned hash.'
    [IO.File]::Delete($Target)
}

function Invoke-DiskFullSave($Entry, [string]$Source, [string]$Hash) {
    # Replace just the copy call in a local copy of the function. The real
    # header write, exception handling, stream disposal and cleanup still run.
    $definition = (Get-Command Save-VideoCache -CommandType Function).ScriptBlock.Ast
    $copy = $definition.Find({
        param($node)
        $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
            $node.Extent.Text -like '$payload.CopyTo(*'
    }, $true)
    Assert-CacheIo ($null -ne $copy) 'Update the disk-full injection point for the cache writer.'
    $offset = $copy.Extent.StartOffset - $definition.Extent.StartOffset
    $text = $definition.Extent.Text.Remove($offset, $copy.Extent.Text.Length).Insert($offset, @'
& {
    $file.WriteByte([byte]($payload.ReadByte()))
    throw [IO.IOException]::new('simulated disk full', -2147024784) # ERROR_DISK_FULL
}
'@)
    . ([scriptblock]::Create($text))
    $messages = @(Save-VideoCache $Entry $Source $Hash 6>&1)
    Assert-CacheIo ($messages -like '*write skipped:*simulated disk full*') 'The injected disk-full error did not reach the cache handler.'
}

function Test-ConcurrentCacheIo($Entry, [string]$Target, [string[]]$Sources, [string[]]$Hashes) {
    $rounds = 12
    $barrier = [Threading.Barrier]::new(3)
    $writers = @()
    try {
        $writeCache = {
            param($CacheScript, $Entry, $Source, $Hash, $Barrier, $Rounds)
            $ErrorActionPreference = 'Stop'
            . $CacheScript
            for ($round = 0; $round -lt $Rounds; $round++) {
                if (-not $Barrier.SignalAndWait(10000)) { throw 'Timed out waiting for concurrent cache I/O.' }
                Save-VideoCache $Entry $Source $Hash 6>$null
            }
        }
        for ($i = 0; $i -lt $Sources.Count; $i++) {
            $worker = [PowerShell]::Create()
            $writer = [pscustomobject]@{ Worker = $worker; Invocation = $null }
            $writers += $writer
            [void]$worker.AddScript($writeCache.ToString()).AddArgument($cacheScript).AddArgument($Entry).
                AddArgument($Sources[$i]).AddArgument($Hashes[$i + 1]).AddArgument($barrier).AddArgument($rounds)
            $writer.Invocation = $worker.BeginInvoke()
        }

        $hits = 0
        for ($round = 0; $round -lt $rounds; $round++) {
            Assert-CacheIo ($barrier.SignalAndWait(10000)) 'Timed out waiting for the cache writers.'
            $result = @(Restore-VideoCache $Entry $Target 6>&1)
            $hash = $result | Where-Object { $_ -is [string] }
            if ($hash) {
                Assert-CacheIo ($Hashes -ccontains $hash) 'Concurrent reader got an unexpected generation.'
                Assert-CacheIo ((Get-ContentHash $Target) -ceq $hash) 'Concurrent reader got inconsistent bytes.'
                [IO.File]::Delete($Target)
                $hits++
            } else {
                # Windows can briefly deny sharing during publication.
                Assert-CacheIo (![IO.File]::Exists($Target)) 'Concurrent miss left a published output.'
                Assert-CacheIo (!($result -match 'bad record length|incomplete payload|SHA256 mismatch')) 'Concurrent reader saw a corrupt cache entry.'
            }
            Assert-CacheIo (![IO.File]::Exists("$Target.partial")) 'Concurrent read leaked a partial output.'
        }
        foreach ($writer in $writers) {
            Assert-CacheIo ($writer.Invocation.AsyncWaitHandle.WaitOne(10000)) 'A cache writer did not finish.'
            $writer.Worker.EndInvoke($writer.Invocation)
            Assert-CacheIo (!$writer.Worker.HadErrors) 'A cache writer failed outside the cache handler.'
        }
        Assert-CacheIo ($hits -gt 0) 'No concurrent reads restored an entry.'
        Assert-RestoredEntry $Entry $Target $Hashes[1..2]
        Write-Host "$hits of $rounds concurrent reads restored verified bytes. Final entry matched a writer."
    } finally {
        foreach ($writer in $writers) { $writer.Worker.Dispose() }
        $barrier.Dispose()
    }
}

$dir = Join-Path ([IO.Path]::GetTempPath()) ('hd2_cache_io_' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
try {
    $entry = New-VideoCacheEntry $dir 'ffmpeg' ([ordered]@{ Fixture = 'cache I/O' })
    $target = Join-Path $dir 'restored.bin'
    $sources = @()
    $hashes = @()
    foreach ($generation in 0..2) {
        $source = Join-Path $dir "generation-$generation.bin"
        $bytes = [byte[]]::new(2MB + $generation)
        $bytes[0] = $generation
        $bytes[-1] = $generation + 1
        [IO.File]::WriteAllBytes($source, $bytes)
        $sources += $source
        $hashes += Get-ContentHash $source
    }

    $orphan = $entry.Path + '.' + [guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllBytes($orphan, [BitConverter]::GetBytes(100))
    Assert-CacheIo (!(Restore-VideoCache $entry $target 6>$null)) 'An interrupted write was treated as a hit.'
    Assert-CacheIo (![IO.File]::Exists($target) -and ![IO.File]::Exists("$target.partial")) 'An interrupted write left output.'

    Invoke-DiskFullSave $entry $sources[0] $hashes[0]
    Assert-CacheIo (![IO.File]::Exists($entry.Path)) 'Disk full published an incomplete new entry.'
    Assert-NoWriterStaging $entry $orphan

    Save-VideoCache $entry $sources[0] $hashes[0] 6>$null
    Assert-RestoredEntry $entry $target $hashes[0]
    $oldRecordHash = Get-ContentHash $entry.Path
    Invoke-DiskFullSave $entry $sources[1] $hashes[1]
    Assert-CacheIo ((Get-ContentHash $entry.Path) -ceq $oldRecordHash) 'Disk full changed the old cache entry.'
    Assert-RestoredEntry $entry $target $hashes[0]
    Assert-NoWriterStaging $entry $orphan
    Write-Host 'Interrupted staging and disk-full recovery passed.'

    Test-ConcurrentCacheIo $entry $target $sources[1..2] $hashes
    Assert-NoWriterStaging $entry $orphan
} finally {
    foreach ($file in [IO.Directory]::GetFiles($dir)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($dir)
}
