# Check paths lexically, then refuse reparse points in the existing path/tree.
function Get-PlainItem([string]$Path) {
    try { Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { return }
}

function Assert-PlainPath([string]$Path, [switch]$Tree) {
    for ($p = $Path; $p; $p = [IO.Path]::GetDirectoryName($p)) {
        $item = Get-PlainItem $p
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Reparse point refused: $p"
        }
    }
    if ($Tree -and (Get-PlainItem $Path)) {
        $pending = [Collections.Generic.Stack[string]]::new()
        $pending.Push($Path)
        while ($pending.Count) {
            foreach ($item in Get-ChildItem -LiteralPath ($pending.Pop()) -Force -ErrorAction Stop) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw "Reparse point refused: $($item.FullName)"
                }
                if ($item.PSIsContainer) { $pending.Push($item.FullName) }
            }
        }
    }
}

function Assert-ShareTarget([string]$Path, [switch]$Tree) {
    if ($Path -notmatch '^[KT]:\\_rf-vertailu(?:\\[A-Za-z0-9_-]+)*$' -or
        [IO.Path]::GetFullPath($Path) -cne $Path) {
        throw "Unsafe share target: $Path"
    }
    $base = ($Path.Substring(0, 3) + '_rf-vertailu')
    if (!$owned.ContainsKey($base)) { throw "Test directory is not owned by this run: $base" }
    $drive = $Path.Substring(0, 2)
    $mapping = @(Get-SmbMapping -LocalPath $drive -ErrorAction Stop)
    if ($mapping.Count -ne 1 -or $mapping[0].RemotePath -ine $shareMappings[$drive]) {
        throw "SMB mapping changed: $drive"
    }
    $marker = Join-Path $base 'owner.txt'
    Assert-PlainPath $marker
    if ([IO.File]::ReadAllText($marker) -cne $runId) { throw "Ownership changed: $base" }
    Assert-PlainPath $Path -Tree:$Tree
}

function Remove-TestTree([string]$Path) {
    Assert-ShareTarget $Path -Tree
    if (Get-PlainItem $Path) { Remove-Item -LiteralPath $Path -Force -Recurse -ErrorAction Stop }
    if (Get-PlainItem $Path) { throw "Tree remains: $Path" }
}

function New-EmptyDirectory([string]$Path) {
    Assert-PlainPath $Path
    if (Get-PlainItem $Path) { throw "Directory already exists: $Path" }
    $null = New-Item -ItemType Directory -Path $Path -ErrorAction Stop
}

function Get-TreeStats([string]$Path) {
    $count = [long]0
    $bytes = [long]0
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    if (!$item.PSIsContainer) { return [pscustomobject]@{ Count = 1; Bytes = $item.Length } }
    foreach ($file in [IO.Directory]::EnumerateFiles($Path, '*', [IO.SearchOption]::AllDirectories)) {
        $count++
        $bytes += [IO.FileInfo]::new($file).Length
    }
    [pscustomobject]@{ Count = $count; Bytes = $bytes }
}

function Copy-Setup([string]$Source, [string]$Target) {
    Assert-ShareTarget $Target
    if (Get-PlainItem $Target) { throw "Setup target already exists: $Target" }
    if ([IO.File]::Exists($Source)) {
        [IO.File]::Copy($Source, $Target)
        return
    }
    $null = [IO.Directory]::CreateDirectory($Target)
    foreach ($file in [IO.Directory]::EnumerateFiles($Source, '*', [IO.SearchOption]::AllDirectories)) {
        $to = Join-Path $Target ([IO.Path]::GetRelativePath($Source, $file))
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($to))
        [IO.File]::Copy($file, $to)
    }
}

function New-Fixtures([string]$Root, [switch]$SmallOnly) {
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        if (!$SmallOnly) {
            Write-Host "Generating 8 GiB in $Root"
            $buffer = [byte[]]::new(4MB)
            $stream = [IO.File]::Open((Join-Path $Root 'A'), 'CreateNew', 'Write', 'None')
            try {
                for ($i = 0; $i -lt 2048; $i++) {
                    $random.GetBytes($buffer)
                    $stream.Write($buffer, 0, $buffer.Length)
                    if ($i % 256 -eq 255) { Write-Host "  A: $((1 + $i) / 256) GiB" }
                }
                $stream.Flush($true)
            } finally { $stream.Dispose() }
        }
        Write-Host "Generating 20,000 files in $Root"
        $sizes = [Random]::new(14691)
        $buffer = [byte[]]::new(64KB)
        foreach ($folder in 0..99) {
            $dir = Join-Path $Root "B/d$folder"
            New-EmptyDirectory $dir
            foreach ($index in 0..199) {
                $length = $sizes.Next(4KB, 64KB + 1)
                $random.GetBytes($buffer)
                $stream = [IO.File]::Open((Join-Path $dir "f$index.bin"), 'CreateNew', 'Write', 'None')
                try { $stream.Write($buffer, 0, $length) } finally { $stream.Dispose() }
            }
        }
    } finally { $random.Dispose() }
}


function Assert-Stats($Expected, $Actual) {
    if ($Expected.Count -ne $Actual.Count -or $Expected.Bytes -ne $Actual.Bytes) {
        throw "Verification failed: expected $($Expected.Count) files / $($Expected.Bytes) bytes, got $($Actual.Count) / $($Actual.Bytes)."
    }
}

function Measure-OleDb([string]$Sql) {
    # ADODB gives a forward-only, server-side cursor over Search.CollatorDSO.
    $connection = New-Object -ComObject ADODB.Connection
    $recordset = $null
    try {
        $connection.ConnectionTimeout = 30
        $connection.CommandTimeout = 180
        $recordset = New-Object -ComObject ADODB.Recordset
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $connection.Open("Provider=Search.CollatorDSO;Extended Properties='Application=Windows';")
        $recordset.Open($Sql, $connection, 0, 1, 1)
        $first = $null
        $hits = 0
        while (!$recordset.EOF) {
            if (!$hits) { $first = $timer.Elapsed.TotalMilliseconds }
            $hits++
            $recordset.MoveNext()
        }
        @{ FirstMs = $first; TotalMs = $timer.Elapsed.TotalMilliseconds; Hits = $hits }
    } finally {
        if ($recordset) {
            if ($recordset.State) { $recordset.Close() }
            $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($recordset)
        }
        if ($connection.State) { $connection.Close() }
        $null = [Runtime.InteropServices.Marshal]::ReleaseComObject($connection)
    }
}

function Convert-RustDuration([string]$Value) {
    if ($Value -notmatch '^([0-9.]+)(ns|µs|us|ms|s)$') { throw "Unexpected Rust duration: $Value" }
    $scale = @{ ns = 0.000001; 'µs' = 0.001; us = 0.001; ms = 1; s = 1000 }
    [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) * $scale[$Matches[2]]
}







