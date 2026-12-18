#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoPath,
    [Parameter(Mandatory)][string]$ExePath,
    [ValidatePattern('^[KT]:[\\/]?$')][string[]]$ShareRoots = @('K:\', 'T:\'),
    [hashtable]$SearchRoots = @{},
    [string]$LocalRoot = (Join-Path $env:TEMP 'rf-vertailu-data'),
    [string]$ResultsRoot = (Join-Path $PSScriptRoot 'results'),
    [ValidateSet('Launch','Search','SearchUi','Copy','Delete')][string[]]$Stages = @('Launch','Search','SearchUi','Copy','Delete'),
    [ValidateRange(10,900)][int]$UiTimeoutSeconds = 120,
    # An 8 GiB upload at ~9 MiB/s takes ~900 s, so the native step needs more headroom.
    [ValidateRange(60,14400)][int]$NativeTimeoutSeconds = 3600,
    [ValidateSet('A','B')][string[]]$CopyDatasets = @('A','B'),
    [ValidateSet('share-to-local','local-to-share')][string[]]$CopyDirections = @('share-to-local','local-to-share')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/Engine.ps1"
. "$PSScriptRoot/Ui.ps1"
$RepoPath = (Resolve-Path -LiteralPath $RepoPath).ProviderPath
$ExePath = (Resolve-Path -LiteralPath $ExePath).ProviderPath
$LocalRoot = [IO.Path]::GetFullPath($LocalRoot)
$ResultsRoot = [IO.Path]::GetFullPath($ResultsRoot)
foreach ($local in @($LocalRoot, $ResultsRoot)) {
    if ($local -notmatch '^[A-Za-z]:\\' -or
        [IO.DriveInfo]::new([IO.Path]::GetPathRoot($local)).DriveType -ne [IO.DriveType]::Fixed) {
        throw "Local path must be on a fixed disk: $local"
    }
    Assert-PlainPath $local
}
$ShareRoots = @($ShareRoots | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + ':\' } | Select-Object -Unique)
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$localRun = Join-Path $LocalRoot $runId
$resultDir = Join-Path $ResultsRoot $runId
$null = [IO.Directory]::CreateDirectory($LocalRoot)
$null = [IO.Directory]::CreateDirectory($ResultsRoot)
New-EmptyDirectory $localRun
New-EmptyDirectory $resultDir
$csv = Join-Path $resultDir 'runs.csv'
$log = Join-Path $resultDir 'native.log'
$rows = [Collections.Generic.List[object]]::new()
$owned = @{}
$shareMappings = @{}
$notes = [Collections.Generic.List[string]]::new()
$queries = @('Kardex', '14691*', 'sisältö:Kardex')
$heavy = 'C:/Obsidian/Claude/90-System/scripts/heavy.ps1'

function Invoke-Live([string]$Name, [hashtable]$Variables) {
    $info = [Diagnostics.ProcessStartInfo]::new($testExe)
    $info.WorkingDirectory = $localRun
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($arg in @('--ignored', '--nocapture', '--test-threads=1', $Name)) { $info.ArgumentList.Add($arg) }
    foreach ($key in @('RF_SRC','RF_DST','RF_REMOTE','RF_Q','RF_SQL_ONLY','RF_OP','RF_APP','RF_CONFIG','RF_EXE','RF_FOLDER','RF_TITLE')) {
        $null = $info.Environment.Remove($key)
    }
    foreach ($key in $Variables.Keys) { $info.Environment[$key] = [string]$Variables[$key] }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit($NativeTimeoutSeconds * 1000)) {
            $process.Kill($true)
            $process.WaitForExit()
            throw "Timed out: $Name"
        }
        $output = $stdout.GetAwaiter().GetResult()
        Add-Content -LiteralPath $log -Value @(((Get-Date -Format o) + " $Name"), $output, $stderr.GetAwaiter().GetResult())
        if ($process.ExitCode -ne 0 -or $output -notmatch '(?m)^running 1 test\s*$') {
            throw "$Name failed (exit $($process.ExitCode)). See native.log."
        }
        $output
    } finally { $process.Dispose() }
}

function Get-Marker([string]$Output, [string]$Pattern) {
    $match = [regex]::Match($Output, $Pattern, [Text.RegularExpressions.RegexOptions]::Multiline)
    if (!$match.Success) { throw 'Measurement marker missing from native test output.' }
    $match
}

function Add-Sample([string]$Share, [string]$Case, [string]$Variant, [int]$Round, [string]$App, [scriptblock]$Measure) {
    # Creating <resultDir>\STOP aborts between samples so the outer finally still cleans up.
    if (Test-Path -LiteralPath (Join-Path $resultDir 'STOP')) { throw 'Stop requested (STOP file).' }
    Write-Host "[$Share] $Case $Variant | round $Round | $App"
    try { $sample = & $Measure }
    catch {
        Write-Warning $_
        $sample = @{ Status = 'error'; Detail = $_.Exception.Message }
    }
    $row = [pscustomobject][ordered]@{
        Share = $Share; Case = $Case; Variant = $Variant; App = $App
        Round = $Round; Phase = $(if ($Round -eq 0) { 'first' } else { 'warm' })
        Status = ($sample['Status'] ?? 'ok'); FirstMs = $sample['FirstMs']; TotalMs = $sample['TotalMs']
        Hits = $sample['Hits']; Files = $sample['Files']; Bytes = $sample['Bytes']
        MiBs = $sample['MiBs']; FilesPerSecond = $sample['FilesPerSecond']; Detail = $sample['Detail']
    }
    $rows.Add($row)
    $row | Export-Csv -LiteralPath $csv -Append -NoTypeInformation -Encoding utf8
}

function Get-AppOrder([int]$Round, [int]$Offset) {
    if (($Round + $Offset) % 2 -eq 0) { 'rustyfiles'; 'Explorer' } else { 'Explorer'; 'rustyfiles' }
}

function Measure-FileOperation([string]$App, [string]$Op, [string]$Source, [string]$Destination, $Expected) {
    $engine = if ($App -eq 'rustyfiles') { 'rusty' } else { 'shell' }
    if ($Op -eq 'delete') { Assert-ShareTarget $Source -Tree }
    $output = Invoke-Live rf_network_operation_live @{ RF_OP = "$engine-$Op"; RF_SRC = $Source; RF_DST = $Destination }
    $ms = [double](Get-Marker $output '\bRF_MS ([0-9.]+)').Groups[1].Value
    if ($Op -eq 'delete') {
        if (Get-PlainItem $Source) { throw "Delete verification failed: $Source" }
    } else {
        Assert-Stats $Expected (Get-TreeStats (Join-Path $Destination (Split-Path -Leaf $Source)))
    }
    @{
        TotalMs = $ms; Files = $Expected.Count; Bytes = $Expected.Bytes
        MiBs = $(if ($Op -eq 'copy') { $Expected.Bytes / 1MB / ($ms / 1000) })
        FilesPerSecond = $Expected.Count / ($ms / 1000)
    }
}

function Format-Metric($Values) {
    $sorted = @($Values | Sort-Object)
    if (!$sorted.Count) { return '—' }
    $i = [int][Math]::Floor($sorted.Count / 2)
    $median = if ($sorted.Count % 2) { $sorted[$i] } else { ($sorted[$i-1] + $sorted[$i]) / 2 }
    '{0:0.##} [{1:0.##}–{2:0.##}]' -f $median, $sorted[0], $sorted[-1]
}

function Write-Summary {
    $lines = [Collections.Generic.List[string]]::new()
    $lines.AddRange([string[]]@(
        '# rustyfiles vs Windows File Explorer', '',
        "- Run: $runId", "- Machine: $env:COMPUTERNAME / Windows $([Environment]::OSVersion.Version) / PowerShell $($PSVersionTable.PSVersion)",
        "- App executable: $ExePath", "- Local workspace (retained): $localRun",
        '- First is the first sample in this scenario. Cache state is uncontrolled.',
        '- Warm cells show median [min–max], with the number of complete samples. UI values and visual settling are estimates.',
        '- Search engine queries are capped at 200. See runs.csv for individual outcomes and native.log for raw Rust output.',
        '', '## Machine and run notes', ''
    ))
    foreach ($command in @(
        { Get-CimInstance Win32_Processor | ForEach-Object { "CPU: $($_.Name), $($_.NumberOfCores) cores / $($_.NumberOfLogicalProcessors) logical" } },
        { Get-NetAdapter | Where-Object Status -eq Up | ForEach-Object { "NIC: $($_.Name), link $($_.LinkSpeed)" } },
        { Get-SmbConnection | ForEach-Object { "SMB: $($_.ServerName)/$($_.ShareName), dialect $($_.Dialect)" } },
        { Get-MpComputerStatus | ForEach-Object { "Defender: antivirus=$($_.AntivirusEnabled), realtime=$($_.RealTimeProtectionEnabled)" } }
    )) {
        try {
            $values = @(& $command)
            if (!$values.Count) { $lines.Add('- Machine query returned no rows.') }
            foreach ($value in $values) { $lines.Add("- $value") }
        } catch { $lines.Add("- Machine query unavailable: $($_.Exception.Message)") }
    }
    foreach ($note in $notes) { $lines.Add("- $note") }
    $lines.AddRange([string[]]@('', '## Results', '',
        '| Share | Case | Variant | App | First run first / total ms | First run hits / MiB/s / files/s | Warm n | Warm first ms | Warm total ms | Warm hits | Warm MiB/s | Warm files/s |',
        '|---|---|---|---|---|---|---:|---|---|---|---|---|'))
    foreach ($group in $rows | Group-Object Share, Case, Variant, App) {
        $first = $group.Group[0]
        $warm = @($group.Group | Where-Object { $_.Phase -eq 'warm' -and $_.Status -eq 'ok' })
        $firstMs = if ($first.Status -in @('ok','partial')) { '{0:0.##} / {1:0.##}' -f $first.FirstMs, $first.TotalMs } else { $first.Status }
        $firstRates = '{0} / {1:0.##} / {2:0.##}' -f $first.Hits, $first.MiBs, $first.FilesPerSecond
        $stats = foreach ($field in @('FirstMs','TotalMs','Hits','MiBs','FilesPerSecond')) {
            Format-Metric @($warm | ForEach-Object { if ($null -ne $_.$field) { $_.$field } })
        }
        $lines.Add("| $($first.Share) | $($first.Case) | $($first.Variant) | $($first.App) | $firstMs | $firstRates | $($warm.Count) | $($stats -join ' | ') |")
    }
    $lines | Set-Content -LiteralPath (Join-Path $resultDir 'summary.md') -Encoding utf8
}

try {
    Write-Host "Results: $resultDir"
    $commit = & git -C $RepoPath rev-parse HEAD
    if ($LASTEXITCODE -eq 0) { $notes.Add("Repository HEAD: $commit (with benchmark patch applied in the working tree).") }

    $writesShare = 'Copy' -in $Stages -or 'Delete' -in $Stages
    foreach ($root in $ShareRoots) {
        $drive = $root.Substring(0,2)
        $mapping = @(Get-SmbMapping -LocalPath $drive -ErrorAction Stop)
        if ($mapping.Count -ne 1 -or $mapping[0].RemotePath -notmatch '^\\\\[^\\]+\\[^\\]+$') {
            throw "Expected one SMB share mapping for $drive"
        }
        $null = Get-Item -LiteralPath $root
        $shareMappings[$drive] = $mapping[0].RemotePath
        $notes.Add("Mapping $drive → $($mapping[0].RemotePath)")
        if ($writesShare -and (Get-PlainItem (Join-Path $root '_rf-vertailu'))) {
            throw "Existing test directory on $drive. Move or inspect it before running. It will be left intact."
        }
        if ($SearchRoots.ContainsKey($drive) -and $SearchRoots[$drive] -notmatch '^\\\\[A-Za-z0-9.-]+\\[^\\/]+$') {
            throw "Invalid UNC search root for $drive"
        }
    }

    if (@($Stages | Where-Object { $_ -ne 'SearchUi' }).Count) {
        Write-Host 'Building rf-win release test binary via heavy.ps1'
        Push-Location -LiteralPath $RepoPath
        try {
            $messages = & pwsh -NoProfile -File $heavy cargo test -p rf-win --release --lib --no-run --message-format=json
            if ($LASTEXITCODE -ne 0) { throw "rf-win build failed: $LASTEXITCODE" }
        } finally { Pop-Location }
        $artifacts = @($messages | ForEach-Object {
            $m = $_ | ConvertFrom-Json -AsHashtable -ErrorAction SilentlyContinue
            if ($m -and $m['reason'] -eq 'compiler-artifact' -and $m['target']['name'] -eq 'rf_win' -and $m['profile']['test'] -and $m['executable']) {
                $m['executable']
            }
        } | Select-Object -Unique)
        if ($artifacts.Count -ne 1) { throw 'Could not identify rf-win test executable in Cargo JSON.' }
        $testExe = $artifacts[0]
        foreach ($test in @('wsearch_remote_live','rf_network_operation_live','rf_network_window_live')) {
            $listed = & $testExe --list $test
            if ($LASTEXITCODE -ne 0 -or ($listed -join [Environment]::NewLine) -notmatch ($test + ': test')) {
                throw "Test $test missing. Apply the benchmark patch to the STRIX checkout."
            }
        }
    }
    $config = Join-Path $localRun 'settings'
    New-EmptyDirectory $config
    @('restore_session = false', 'run_in_background = false', 'auto_update = false',
      'star_asked = true', 'starts = 1', 'search_index = false', 'name_index = false',
      'directlook_enabled = false', 'tips_off = true') |
        Set-Content -LiteralPath (Join-Path $config 'settings.toml') -Encoding utf8
    if ('Launch' -in $Stages) {
        $launchFolder = Join-Path $localRun "start"
        New-EmptyDirectory $launchFolder
        $launchCases = @([pscustomobject]@{ Share = 'local'; Case = 'Start'; Path = $launchFolder })
        $launchCases += foreach ($root in $ShareRoots) {
            [pscustomobject]@{ Share = $root; Case = 'OpenRoot'; Path = $root }
        }
        foreach ($launch in $launchCases) {
            foreach ($round in 0..3) {
                foreach ($app in Get-AppOrder $round $launchCases.IndexOf($launch)) {
                    Add-Sample $launch.Share $launch.Case '' $round $app {
                        $out = Invoke-Live rf_network_window_live @{
                            RF_APP = $app; RF_CONFIG = $config; RF_EXE = $ExePath; RF_FOLDER = $launch.Path
                        }
                        $match = Get-Marker $out '\bRF_WINDOW ([0-9.]+) ([0-9.]+) (true|false)'
                        @{
                            FirstMs = [double]$match.Groups[1].Value
                            TotalMs = [double]$match.Groups[2].Value
                            Detail = "Existing window-owner process=$($match.Groups[3].Value)"
                        }
                    }
                }
            }
        }
    }

    $uiError = $null
    if ('SearchUi' -in $Stages) {
        try {
            if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Start pwsh with -STA for UI timing.' }
            Initialize-Ui
        } catch { $uiError = $_.Exception.Message; $notes.Add("UI unavailable: $uiError") }
    }

    $offset = 0
    foreach ($root in $ShareRoots) {
        $drive = $root.Substring(0,2)
        $searchRoot = if ($SearchRoots.ContainsKey($drive)) { $SearchRoots[$drive] } else { $root }
        foreach ($query in $queries) {
            if ('Search' -in $Stages) {
                $sqlError = $null
                $sql = $null
                try {
                    $out = Invoke-Live wsearch_remote_live @{ RF_REMOTE = $searchRoot; RF_Q = $query; RF_SQL_ONLY = 1 }
                    $sql = (Get-Marker $out '\bRF_SQL ([^\r\n]+)').Groups[1].Value
                } catch { $sqlError = $_.Exception.Message }
                foreach ($round in 0..3) {
                    foreach ($app in Get-AppOrder $round $offset) {
                        Add-Sample $root 'SearchEngine' $query $round $app {
                            if ($app -eq 'Explorer') {
                                if ($sqlError) { throw $sqlError }
                                Measure-OleDb $sql
                            } else {
                                $out = Invoke-Live wsearch_remote_live @{ RF_REMOTE = $searchRoot; RF_Q = $query }
                                $match = Get-Marker $out 'hits=(\d+) first=(?:Some\(([^)]+)\)|None) all=(\S+)'
                                @{
                                    Hits = [int]$match.Groups[1].Value
                                    FirstMs = $(if ($match.Groups[2].Success) { Convert-RustDuration $match.Groups[2].Value })
                                    TotalMs = Convert-RustDuration $match.Groups[3].Value
                                }
                            }
                        }
                    }
                }
            }
            $offset++
        }
        if ('SearchUi' -in $Stages) {
            foreach ($query in $queries) {
                foreach ($round in 0..3) {
                    Add-Sample $root 'SearchUI' $query $round 'Explorer' {
                        if ($uiError) { throw $uiError }
                        Measure-ExplorerUi $root $query
                    }
                }
            }
            if (!$uiError) {
                Write-Host "[$root] Inspecting rustyfiles UI Automation tree"
                try { $notes.Add("GPUI $root — $(Test-RustyfilesUi $root $config)") }
                catch { $notes.Add("GPUI $root probe unavailable: $($_.Exception.Message)") }
            }
        }
    }

    if ($writesShare) {
        $sources = Join-Path $localRun 'sources'
        New-EmptyDirectory $sources
        $dataSets = if ('Copy' -in $Stages) { 'A','B' } else { 'B' }
        $estimate = if ('Copy' -in $Stages) { (1 + 8 * $ShareRoots.Count) * 9GB } else { 1GB }
        if ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($LocalRoot)).AvailableFreeSpace -lt $estimate) {
            throw "Local drive needs at least $([Math]::Ceiling($estimate / 1GB)) GiB free. Benchmark downloads are retained."
        }
        New-Fixtures $sources -SmallOnly:('Copy' -notin $Stages)
        $sizes = @{}
        foreach ($dataset in $dataSets) { $sizes[$dataset] = Get-TreeStats (Join-Path $sources $dataset) }

        foreach ($root in $ShareRoots) {
            $base = Join-Path $root '_rf-vertailu'
            New-EmptyDirectory $base
            # Track ownership only after atomically creating the run marker.
            $marker = [IO.File]::Open((Join-Path $base 'owner.txt'), 'CreateNew', 'Write', 'None')
            $ownerBytes = [Text.Encoding]::UTF8.GetBytes($runId)
            try { $marker.Write($ownerBytes, 0, $ownerBytes.Length) } finally { $marker.Dispose() }
            $owned[$base] = $true
            $shareSource = Join-Path $base 'sources'
            Assert-ShareTarget $shareSource
            New-EmptyDirectory $shareSource
            foreach ($dataset in $dataSets) {
                Write-Host "[$root] Preparing dataset $dataset"
                $fixture = Join-Path $shareSource $dataset
                Copy-Setup (Join-Path $sources $dataset) $fixture
                Assert-Stats $sizes[$dataset] (Get-TreeStats $fixture)
            }

            if ('Copy' -in $Stages) {
                foreach ($dataset in @($dataSets | Where-Object { $_ -in $CopyDatasets })) {
                    foreach ($direction in $CopyDirections) {
                        foreach ($round in 0..3) {
                            foreach ($app in Get-AppOrder $round $offset) {
                                Add-Sample $root 'Copy' "$dataset $direction" $round $app {
                                    $name = "copy-$($root.Substring(0,1))-$dataset-$direction-$app-$round"
                                    if ($direction -eq 'share-to-local') {
                                        $src = Join-Path $shareSource $dataset
                                        $dst = Join-Path $localRun $name
                                        New-EmptyDirectory $dst
                                        Measure-FileOperation $app copy $src $dst $sizes[$dataset]
                                    } else {
                                        $src = Join-Path $sources $dataset
                                        $dst = Join-Path $base $name
                                        Assert-ShareTarget $dst
                                        New-EmptyDirectory $dst
                                        try { Measure-FileOperation $app copy $src $dst $sizes[$dataset] }
                                        finally { Remove-TestTree $dst }
                                    }
                                }
                            }
                        }
                        $offset++
                    }
                }
            }
            if ('Delete' -in $Stages) {
                $deleteParent = Join-Path $base 'delete'
                Assert-ShareTarget $deleteParent
                New-EmptyDirectory $deleteParent
                $target = Join-Path $deleteParent 'B'
                foreach ($round in 0..3) {
                    foreach ($app in Get-AppOrder $round $offset) {
                        Add-Sample $root 'Delete' 'B permanent' $round $app {
                            Copy-Setup (Join-Path $shareSource 'B') $target
                            Assert-Stats $sizes['B'] (Get-TreeStats $target)
                            try { Measure-FileOperation $app delete $target '' $sizes['B'] }
                            finally { if (Get-PlainItem $target) { Remove-TestTree $target } }
                        }
                    }
                }
            }
            $offset++
        }
    }
} catch {
    $notes.Add("Run aborted: $($_.Exception.Message)")
    throw
} finally {
    $cleanupFailed = $false
    foreach ($base in @($owned.Keys)) {
        try {
            Write-Host "Cleaning $base"
            Remove-TestTree $base
        } catch {
            $cleanupFailed = $true
            $notes.Add("Cleanup failed for $base — $($_.Exception.Message)")
            Write-Warning $_
        }
    }
    if (!$rows.Count) {
        Set-Content -LiteralPath $csv -Value 'Share,Case,Variant,App,Round,Phase,Status,FirstMs,TotalMs,Hits,Files,Bytes,MiBs,FilesPerSecond,Detail' -Encoding utf8
    }
    Write-Summary
    if ($cleanupFailed) { throw "One or more share directories could not be cleaned. See $resultDir\summary.md" }
    Write-Host "Results written to $resultDir"
}


