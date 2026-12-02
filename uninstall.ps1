[CmdletBinding()]
param(
    [string]$TaskName = 'KeaRcloneSync'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RootDir = $PSScriptRoot
. (Join-Path $RootDir 'lib\Core.ps1')

# Stop running Scheduled Task if present
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task) {
    try {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    } catch {}
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed Scheduled Task '$TaskName'."
} else {
    Write-Host "Scheduled Task '$TaskName' was not installed."
}

# Stop any running sync-watcher.ps1 PowerShell processes
$watchers = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -like '*sync-watcher.ps1*' }

foreach ($proc in $watchers) {
    try {
        Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "Stopped watcher process (PID: $($proc.ProcessId))."
    } catch {}
}

$removedShortcuts = Remove-FolderManagerShortcuts
foreach ($lnk in $removedShortcuts) {
    Write-Host "Removed shortcut: $lnk"
}

Write-Host "Uninstall complete. Local config.json, logs, and bin/ were kept."
