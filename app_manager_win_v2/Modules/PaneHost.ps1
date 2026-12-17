#Requires -Version 7.0
<#
.SYNOPSIS
What each Windows Terminal pane of app_manager_win_v2 runs: it registers the pane, runs the app, and stops it when the
manager asks.

.DESCRIPTION
The manager writes the pane's registry entry (-StateFile, with the run command) and opens a pane running this script.
It then:
  1. records its process id, start time and Windows Terminal window in the entry, so the manager can tell the pane is
     running and bring its window forward;
  2. watches for <entry>.stop on a background thread: when it appears, Ctrl+C goes to this console (the app and this
     script), and the script exits 0, which makes Windows Terminal close the pane;
  3. runs the app command, as the tuios edition's windows do: a banner, the command, its exit code, then a wait:
     Enter runs the app again in this pane, Ctrl+D closes the pane (as Windows Terminal offers for a failed tab).
  4. restarts the app in this pane when the manager asks (restart and update keep the pane where it is): while
     <entry>.restart exists Ctrl+C goes to the app as for a stop, but this script stays. Once the app has ended, "hold"
     in the file keeps the pane waiting (e.g. while the manager updates the app), and "go" runs the app again, with the
     command in the entry then (the manager writes the current one).
A Ctrl+C typed in the pane stops the app only: this script ignores it (unless the manager asked to stop), so the pane
stays open with its output and can restart the app.
#>
param([Parameter(Mandatory)][string]$StateFile)

# The app command runs in this script's scope: keep this script's own names unusual
$__AppManagerStopFile = [IO.Path]::ChangeExtension($StateFile, '.stop')
$__AppManagerRestartFile = [IO.Path]::ChangeExtension($StateFile, '.restart')
$__AppManagerUtf8 = [System.Text.UTF8Encoding]::new($false)

try {
    $__AppManagerPane = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
} catch {
    Write-Host "This pane's entry is gone ($StateFile). Start the app from the manager." -ForegroundColor Yellow
    Read-Host 'Press Enter to close this pane...' | Out-Null
    exit 0
}

if (-not ('AppManagerWt.PaneHost' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
namespace AppManagerWt {
    public static class PaneHost {
        [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);
        [DllImport("kernel32.dll")] static extern bool GenerateConsoleCtrlEvent(uint ctrlEvent, uint processGroupId);
        [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(CtrlHandler handler, bool add);
        delegate bool CtrlHandler(uint ctrlType);
        static CtrlHandler keepHandler;

        // Set when a Ctrl+C typed in the pane reached the app
        public static volatile bool CtrlCSeen;

        // The Windows Terminal window hosting this console (its pseudo-console window's root owner)
        public static long WindowHandle() { return GetAncestor(GetConsoleWindow(), 3).ToInt64(); }

        // Send Ctrl+C to every process of this console while either file exists: at once, then every 3 s
        public static void WatchFiles(string stopPath, string restartPath) {
            var thread = new Thread(() => {
                var sent = DateTime.MinValue;
                while (true) {
                    if ((File.Exists(stopPath) || File.Exists(restartPath)) && (DateTime.UtcNow - sent).TotalSeconds >= 3) {
                        sent = DateTime.UtcNow;
                        GenerateConsoleCtrlEvent(0, 0);
                    }
                    Thread.Sleep(250);
                }
            });
            thread.IsBackground = true;
            thread.Start();
        }

        // Keep a typed Ctrl+C from PowerShell (it would end this script, and Windows Terminal would close the pane); the
        // app still gets it. While the stop file exists, PowerShell gets it too, so a stop from the manager ends the script.
        public static void IgnoreTypedCtrlC(string stopPath) {
            keepHandler = ctrlType => {
                if (ctrlType != 0 || File.Exists(stopPath)) { return false; }
                CtrlCSeen = true;
                return true;
            };
            SetConsoleCtrlHandler(keepHandler, true);
        }
    }
}
'@
}

function Test-AppManagerPaneOwner {
    $current = $null
    try { $current = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop } catch {}
    return $current -and $current.HostPid -eq $PID
}

# The entry is the manager's record of a running pane; it goes when the app ends
function Unregister-AppManagerPane {
    if (Test-AppManagerPaneOwner) { Remove-Item -LiteralPath $StateFile -ErrorAction SilentlyContinue }
}

# Another pane already runs this app (e.g. Enter pressed in an old pane to run it again): leave that one be
if ($__AppManagerPane.HostPid -and $__AppManagerPane.HostPid -ne $PID) {
    $__AppManagerOther = Get-Process -Id ([int]$__AppManagerPane.HostPid) -ErrorAction SilentlyContinue
    if ($__AppManagerOther -and $__AppManagerOther.StartTime.ToFileTimeUtc() -eq [int64]$__AppManagerPane.HostStart) {
        Write-Host "'$($__AppManagerPane.Name)' is already running in another pane (PID $($__AppManagerPane.HostPid))." -ForegroundColor Yellow
        Read-Host 'Press Enter to close this pane...' | Out-Null
        exit 0
    }
}

# Register: this process (its start time tells it from a later process with the same id) and its window
$__AppManagerPane.HostPid = $PID
$__AppManagerPane.HostStart = (Get-Process -Id $PID).StartTime.ToFileTimeUtc()
$__AppManagerPane.WindowHandle = [AppManagerWt.PaneHost]::WindowHandle()
Remove-Item -LiteralPath $__AppManagerStopFile, $__AppManagerRestartFile -ErrorAction SilentlyContinue
[System.IO.File]::WriteAllText($StateFile, (ConvertTo-Json -InputObject $__AppManagerPane -Depth 5), $__AppManagerUtf8)
[AppManagerWt.PaneHost]::WatchFiles($__AppManagerStopFile, $__AppManagerRestartFile)
[AppManagerWt.PaneHost]::IgnoreTypedCtrlC($__AppManagerStopFile)

$Host.UI.RawUI.WindowTitle = [string]$__AppManagerPane.Name
try {
    while ($true) {
        Set-Location -LiteralPath ([string]$__AppManagerPane.WorkingDirectory)
        Write-Host "=== Starting: $($__AppManagerPane.Name) ===" -ForegroundColor Cyan
        Write-Host "Directory: $($__AppManagerPane.WorkingDirectory)"
        Write-Host '---'

        [AppManagerWt.PaneHost]::CtrlCSeen = $false
        $global:LASTEXITCODE = 0
        try {
            . ([scriptblock]::Create([string]$__AppManagerPane.RunCommand))
            $__AppManagerExitCode = if ($null -eq $LASTEXITCODE) { 0 } else { $LASTEXITCODE }
        } catch {
            Write-Error $_ -ErrorAction Continue
            $__AppManagerExitCode = 1
        }
        # The app ended (by itself or by a typed Ctrl+C). The pane stays registered while it waits, as a tuios window
        # stays, so a stop or restart from the manager still closes it.
        Write-Host ''
        if (Test-Path -LiteralPath $__AppManagerRestartFile) { Write-Host '=== App stopped by the manager ===' -ForegroundColor Yellow }
        elseif ([AppManagerWt.PaneHost]::CtrlCSeen) { Write-Host '=== App stopped (Ctrl+C) ===' -ForegroundColor Yellow }
        else { Write-Host "=== App exited with code $__AppManagerExitCode ===" -ForegroundColor Yellow }
        # Wait for a key, a restart or a stop from the manager (a console read would not see them, so poll for all)
        Write-Host 'Press Enter to restart the app, or Ctrl+D to close this pane.'
        $__AppManagerRestart = $false
        $__AppManagerHeld = $false
        while (-not (Test-Path -LiteralPath $__AppManagerStopFile)) {
            if (Test-Path -LiteralPath $__AppManagerRestartFile) {
                $__AppManagerSignal = ''
                try { $__AppManagerSignal = ([string](Get-Content -LiteralPath $__AppManagerRestartFile -Raw -ErrorAction Stop)).Trim() } catch {}
                if ($__AppManagerSignal -eq 'go') {
                    Remove-Item -LiteralPath $__AppManagerRestartFile -ErrorAction SilentlyContinue
                    # Let the watcher see the file gone, so no Ctrl+C reaches the new run
                    Start-Sleep -Milliseconds 400
                    $__AppManagerRestart = $true
                    break
                }
                if (-not $__AppManagerHeld) { Write-Host 'Paused by the manager (e.g. updating); the app starts again when it is done.' -ForegroundColor Cyan; $__AppManagerHeld = $true }
            } elseif ([Console]::KeyAvailable) {
                $__AppManagerKey = [Console]::ReadKey($true)
                if ($__AppManagerKey.Key -eq [ConsoleKey]::Enter) { $__AppManagerRestart = $true; break }
                if ($__AppManagerKey.Key -eq [ConsoleKey]::D -and ($__AppManagerKey.Modifiers -band [ConsoleModifiers]::Control)) { break }
            }
            Start-Sleep -Milliseconds 200
        }
        if (-not $__AppManagerRestart) { break }
        # The command may have changed (the manager writes the current one before a restart)
        try {
            $__AppManagerFresh = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($__AppManagerFresh.RunCommand) { $__AppManagerPane.RunCommand = $__AppManagerFresh.RunCommand }
            if ($__AppManagerFresh.WorkingDirectory) { $__AppManagerPane.WorkingDirectory = $__AppManagerFresh.WorkingDirectory }
        } catch {}
        Write-Host ''
    }
} finally {
    Unregister-AppManagerPane
    # Exit 0 closes the pane: after Ctrl+D, or when the manager asked to stop
    [Environment]::Exit(0)
}
