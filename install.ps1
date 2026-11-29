[CmdletBinding()]
param(
    [string]$TaskName = 'KeaRcloneSync',
    [switch]$SkipRcloneDownload,
    [switch]$StartNow
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RootDir = $PSScriptRoot
. (Join-Path $RootDir 'lib\Core.ps1')

Write-Host "Installing Kea Rclone Sync from: $RootDir"

# 1. Create config.json from template if missing
$configPath = Join-Path $RootDir 'config.json'
$examplePath = Join-Path $RootDir 'config.example.json'
if (-not (Test-Path -LiteralPath $configPath)) {
    Copy-Item -LiteralPath $examplePath -Destination $configPath
    Write-Host "Created config.json from config.example.json."
    Write-Host "IMPORTANT: Edit $configPath to add your folders and set enabled=true."
} else {
    Write-Host "Existing config.json preserved."
}

# 2. Ensure bundled rclone.exe is available (user-writable so rclone selfupdate works without admin)
$rcloneExe = Join-Path $RootDir 'bin\rclone.exe'
if (-not $SkipRcloneDownload -and -not (Test-Path -LiteralPath $rcloneExe)) {
    $rcloneExe = Install-RcloneBinary -RootDir $RootDir -Console
} elseif (Test-Path -LiteralPath $rcloneExe) {
    Write-Host "Bundled rclone already present: $rcloneExe ($(Get-RcloneVersionString -RcloneExe $rcloneExe))"
}

# 3. Register Windows Scheduled Task to start silently at user logon
$vbsPath = Join-Path $RootDir 'run-hidden.vbs'
if (-not (Test-Path -LiteralPath $vbsPath)) {
    throw "Missing launcher script: $vbsPath"
}

$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('//B //NoLogo "{0}"' -f $vbsPath) -WorkingDirectory $RootDir
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -MultipleInstances IgnoreNew `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 5) `
    -StartWhenAvailable

$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description 'Auto-syncs configured folders to Google Drive via rclone when PC is idle during scheduled hours.' `
    -Force | Out-Null

Write-Host "Registered Scheduled Task '$TaskName' (starts silently at Windows logon)."

if ($StartNow) {
    Start-ScheduledTask -TaskName $TaskName
    Write-Host "Started '$TaskName' now."
} else {
    Write-Host ""
    Write-Host "Next steps:"
    Write-Host "  1. Configure Google Drive remote (if not already done):"
    Write-Host "       .\bin\rclone.exe config"
    Write-Host "  2. Edit .\config.json with your remote name and folders (set enabled: true)."
    Write-Host "  3. Start watcher now or reboot:"
    Write-Host "       Start-ScheduledTask -TaskName '$TaskName'"
}
