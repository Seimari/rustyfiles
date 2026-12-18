function Initialize-Ui {
    Add-Type -AssemblyName WindowsBase, UIAutomationTypes, UIAutomationClient, System.Windows.Forms
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class BenchWindows {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
}
"@
}

function Find-UiType($Element, $Type, [switch]$All) {
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ControlTypeProperty, $Type)
    if ($All) {
        $items = $Element.FindAll([Windows.Automation.TreeScope]::Descendants, $condition)
        foreach ($item in $items) { $item }
    } else {
        $Element.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    }
}

function Get-ShellWindowAtRoot($Shell, $Seen, [string]$Root) {
    foreach ($candidate in $Shell.Windows()) {
        try {
            if (!$Seen.Contains([long]$candidate.HWND) -and
                [IO.Path]::GetFileName($candidate.FullName) -ieq 'explorer.exe' -and
                $candidate.Document.Folder.Self.Path.TrimEnd('\') -ieq $Root.TrimEnd('\')) {
                return $candidate
            }
        } catch { continue }
    }
}

function Get-UiList($Window) {
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::AutomationIdProperty, 'ItemsView')
    $list = $Window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    if ($list) { return $list }
    Find-UiType $Window ([Windows.Automation.ControlType]::List) -All |
        Where-Object { $_.Current.ClassName -eq 'UIItemsView' } | Select-Object -First 1
}

function Get-FirstResult($List) {
    if (!$List) { return }
    $item = Find-UiType $List ([Windows.Automation.ControlType]::ListItem)
    if (!$item) { $item = Find-UiType $List ([Windows.Automation.ControlType]::DataItem) }
    if ($item) { $item.Current.Name }
}

function Measure-ExplorerUi([string]$Root, [string]$Query) {
    $shell = New-Object -ComObject Shell.Application
    $seen = [Collections.Generic.HashSet[long]]::new()
    foreach ($entry in $shell.Windows()) { $null = $seen.Add([long]$entry.HWND) }
    $window = $null
    try {
        $null = Start-Process -FilePath "$env:WINDIR/explorer.exe" -ArgumentList "/n,$Root"
        $wait = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 100
            $window = Get-ShellWindowAtRoot $shell $seen $Root
        } until ($window -or $wait.Elapsed.TotalSeconds -ge 20)
        if (!$window) { throw 'No new Explorer window confirmed at the mapped root.' }

        $hwnd = [IntPtr][long]$window.HWND
        $element = [Windows.Automation.AutomationElement]::FromHandle($hwnd)
        $null = [BenchWindows]::SetForegroundWindow($hwnd)
        if ([BenchWindows]::GetForegroundWindow() -ne $hwnd) { throw 'Explorer did not take foreground focus.' }
        $oldList = Get-UiList $element
        if (!$oldList) { throw 'Explorer file list is not exposed via ItemsView.' }
        $oldRuntimeId = $oldList.GetRuntimeId() -join ','
        $oldPath = $window.Document.Folder.Self.Path
        [Windows.Forms.SendKeys]::SendWait('^e')
        Start-Sleep -Milliseconds 150
        $edit = [Windows.Automation.AutomationElement]::FocusedElement
        $value = $null
        if (!$edit -or $edit.Current.ProcessId -ne $element.Current.ProcessId -or
            $edit.Current.ControlType -ne [Windows.Automation.ControlType]::Edit -or
            !$edit.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$value)) {
            throw 'Ctrl+E did not focus a writable UIA search edit.'
        }
        $value.SetValue($Query)
        if ([BenchWindows]::GetForegroundWindow() -ne $hwnd) { throw 'Explorer lost focus before Enter.' }

        $timer = [Diagnostics.Stopwatch]::StartNew()
        [Windows.Forms.SendKeys]::SendWait('{ENTER}')
        $first = $null
        $stableSince = $null
        $signature = ''
        while ($timer.Elapsed.TotalSeconds -lt $UiTimeoutSeconds) {
            try {
                $list = Get-UiList $element
                $path = $window.Document.Folder.Self.Path
                # Ignore original folder rows while Explorer switches into search.
                if ($list -and $path -and ($path -ne $oldPath -or ($list.GetRuntimeId() -join ',') -ne $oldRuntimeId)) {
                    $name = Get-FirstResult $list
                    if ($name -and $null -eq $first) { $first = $timer.Elapsed.TotalMilliseconds }
                    $progress = @(Find-UiType $element ([Windows.Automation.ControlType]::ProgressBar) -All |
                        Where-Object { !$_.Current.IsOffscreen })
                    $current = $null
                    try { $current = [long]$window.Document.Folder.Items().Count } catch {}
                    if ($name -and !$progress.Count -and $null -ne $current -and $current -gt 0) {
                        $next = "$name|$current"
                        $now = $timer.Elapsed.TotalMilliseconds
                        if ($next -ne $signature -or $null -eq $stableSince) {
                            $stableSince = $now
                            $signature = $next
                        } elseif ($now - $stableSince -ge 3000) {
                            return @{ FirstMs = $first; TotalMs = $now; Hits = $current; Detail = 'UI heuristic: unchanged first item and Shell count, no visible progress for 3 s' }
                        }
                    } else { $stableSince = $null }
                } else { $stableSince = $null }
            } catch [Windows.Automation.ElementNotAvailableException] { $stableSince = $null }
            Start-Sleep -Milliseconds 100
        }
        @{ FirstMs = $first; Status = 'partial'; Detail = 'No stable populated search view before timeout. Zero hits cannot be distinguished reliably.' }
    } finally {
        if ($window) { try { $window.Quit() } catch { Write-Warning $_ } }
    }
}

function Test-RustyfilesUi([string]$Root, [string]$Config) {
    $info = [Diagnostics.ProcessStartInfo]::new($ExePath)
    $info.ArgumentList.Add($Root)
    $info.Environment['RUSTYFILES_MULTI_INSTANCE'] = '1'
    $info.Environment['RUSTYFILES_CONFIG_DIR'] = $Config
    $info.Environment['RUSTYFILES_MUTE'] = '1'
    $process = [Diagnostics.Process]::Start($info)
    try {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 200
            $process.Refresh()
            if ($process.HasExited) { throw 'GPUI process exited before inspection.' }
        } until ($process.MainWindowHandle -ne [IntPtr]::Zero -or $wait.Elapsed.TotalSeconds -ge 20)
        if ($process.MainWindowHandle -eq [IntPtr]::Zero) { throw 'No GPUI main window.' }
        $element = [Windows.Automation.AutomationElement]::FromHandle($process.MainWindowHandle)
        $wait.Restart()
        do {
            $list = Find-UiType $element ([Windows.Automation.ControlType]::List)
            $item = Get-FirstResult $list
            if ($item) { return 'GPUI exposes a populated List with items. Search timing omitted: result-view transition and completion signal unverified.' }
            Start-Sleep -Milliseconds 250
        } until ($wait.Elapsed.TotalSeconds -ge 5)
        'GPUI probe found no populated UIA List/ListItem or List/DataItem in the share view. Search UI timing omitted.'
    } finally {
        if (!$process.HasExited) {
            $null = $process.CloseMainWindow()
            if (!$process.WaitForExit(3000)) { $process.Kill(); $process.WaitForExit() }
        }
        $process.Dispose()
    }
}
