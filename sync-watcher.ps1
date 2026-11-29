[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$RunOnce,
    [switch]$ForceSync,
    [switch]$CheckStatus,
    [switch]$UpdateNow,
    [switch]$Console
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RootDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $RootDir 'config.json'
}

. (Join-Path $RootDir 'lib\Core.ps1')

function Stop-ProcessTreeSafe {
    param(
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.Process]$Process
    )

    try {
        if (-not $Process.HasExited) {
            $Process.Kill()
            $null = $Process.WaitForExit(5000)
        }
    } catch {
        # Process may have already exited
    }
}

function Invoke-RcloneFolderSync {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RcloneExe,

        [Parameter(Mandatory = $true)]
        $Config,

        [Parameter(Mandatory = $true)]
        $Folder,

        [switch]$IgnoreGuards
    )

    $localPath = ([string]$Folder.local).Trim()
    $remoteSub = ([string]$Folder.remote).Trim().TrimStart('/')

    if ([string]::IsNullOrWhiteSpace($localPath) -or [string]::IsNullOrWhiteSpace($remoteSub)) {
        Write-AppLog -RootDir $RootDir -Level 'WARN' -Message 'Skipping folder entry with empty local or remote path.' -Console:$Console
        return [PSCustomObject]@{ Success = $false; Interrupted = $false; Skipped = $true }
    }

    if (-not (Test-Path -LiteralPath $localPath -PathType Container)) {
        Write-AppLog -RootDir $RootDir -Level 'WARN' -Message "Local folder not found (skipping for safety): $localPath" -Console:$Console
        return [PSCustomObject]@{ Success = $false; Interrupted = $false; Skipped = $true }
    }

    $remoteTarget = "{0}:{1}" -f $Config.remoteName, $remoteSub
    $logsDir = Join-Path $RootDir 'logs'
    if (-not (Test-Path -LiteralPath $logsDir)) {
        New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
    }
    $rcloneLog = Join-Path $logsDir ("rclone-{0}.log" -f (Get-Date).ToString('yyyy-MM-dd'))

    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add($Config.mode)
    $argsList.Add($localPath)
    $argsList.Add($remoteTarget)

    if (-not [string]::IsNullOrWhiteSpace($Config.rcloneConfigPath)) {
        $argsList.Add('--config')
        $argsList.Add($Config.rcloneConfigPath)
    }

    foreach ($flag in $Config.rcloneFlags) {
        if (-not [string]::IsNullOrWhiteSpace([string]$flag)) {
            $argsList.Add([string]$flag)
        }
    }

    $extraArgs = Get-ConfigValue -Object $Folder -PropertyName 'extraArgs' -Default @()
    foreach ($extra in @($extraArgs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$extra)) {
            $argsList.Add([string]$extra)
        }
    }

    $argsList.Add('--log-file')
    $argsList.Add($rcloneLog)

    $argString = Join-ProcessArguments -Arguments $argsList.ToArray()

    Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Starting rclone $($Config.mode): '$localPath' -> '$remoteTarget'" -Console:$Console

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $RcloneExe
    $psi.Arguments = $argString
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $RootDir

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $interrupted = $false
    $interruptReason = ''

    try {
        if (-not $proc.Start()) {
            throw "Failed to start rclone process."
        }

        while (-not $proc.WaitForExit(3000)) {
            if (-not $IgnoreGuards) {
                if ($Config.stopOnActivity) {
                    $idleNow = Get-UserIdleTime
                    if ($null -ne $idleNow -and $idleNow.TotalSeconds -lt 15) {
                        $interrupted = $true
                        $interruptReason = 'user activity detected'
                        Stop-ProcessTreeSafe -Process $proc
                        break
                    }
                }

                if ($Config.stopOutsideWindow) {
                    if (-not (Test-InScheduleWindow -Schedule $Config.schedule)) {
                        $interrupted = $true
                        $interruptReason = 'schedule window ended'
                        Stop-ProcessTreeSafe -Process $proc
                        break
                    }
                }
            }
        }

        if ($interrupted) {
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Paused rclone for '$localPath' ($interruptReason)." -Console:$Console
            return [PSCustomObject]@{ Success = $false; Interrupted = $true; Skipped = $false }
        }

        $exitCode = $proc.ExitCode
        if ($exitCode -eq 0) {
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Completed rclone $($Config.mode) for '$localPath'." -Console:$Console
            return [PSCustomObject]@{ Success = $true; Interrupted = $false; Skipped = $false }
        }

        Write-AppLog -RootDir $RootDir -Level 'ERROR' -Message "rclone failed for '$localPath' with exit code $exitCode. Check $rcloneLog." -Console:$Console
        return [PSCustomObject]@{ Success = $false; Interrupted = $false; Skipped = $false }
    } finally {
        $proc.Dispose()
    }
}

function Invoke-SyncPass {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RcloneExe,

        [Parameter(Mandatory = $true)]
        $Config,

        [switch]$IgnoreGuards
    )

    $enabledFolders = @($Config.folders | Where-Object {
        $enabledVal = Get-ConfigValue -Object $_ -PropertyName 'enabled' -Default $true
        [bool]$enabledVal
    })

    if ($enabledFolders.Count -eq 0) {
        Write-AppLog -RootDir $RootDir -Level 'WARN' -Message 'No enabled folders configured in config.json.' -Console:$Console
        return [PSCustomObject]@{ AllSucceeded = $false; Interrupted = $false; RanAny = $false }
    }

    $allOk = $true
    $ranAny = $false

    foreach ($folder in $enabledFolders) {
        $result = Invoke-RcloneFolderSync -RcloneExe $RcloneExe -Config $Config -Folder $folder -IgnoreGuards:$IgnoreGuards
        if ($result.Interrupted) {
            return [PSCustomObject]@{ AllSucceeded = $false; Interrupted = $true; RanAny = $true }
        }
        if (-not $result.Skipped) {
            $ranAny = $true
        }
        if (-not $result.Success) {
            $allOk = $false
        }
    }

    return [PSCustomObject]@{ AllSucceeded = $allOk; Interrupted = $false; RanAny = $ranAny }
}

function Invoke-AutoUpdateCheck {
    param(
        [Parameter(Mandatory = $true)]
        $Config,

        [Parameter(Mandatory = $true)]
        $State,

        [string]$RcloneExe,

        [switch]$Force
    )

    if (-not $Force -and -not $Config.autoUpdate.enabled) {
        return $false
    }

    $nowUtc = [DateTime]::UtcNow
    if (-not $Force -and -not [string]::IsNullOrWhiteSpace($State.lastUpdateCheckUtc)) {
        try {
            $lastCheck = [DateTime]::Parse($State.lastUpdateCheckUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
            if (($nowUtc - $lastCheck).TotalHours -lt $Config.autoUpdate.checkIntervalHours) {
                return $false
            }
        } catch {
            # Ignore invalid timestamp and proceed with check
        }
    }

    $State.lastUpdateCheckUtc = $nowUtc.ToString('o')
    Save-AppState -RootDir $RootDir -State $State

    if ($Config.autoUpdate.updateRclone -and -not [string]::IsNullOrWhiteSpace($RcloneExe)) {
        $null = Update-RcloneBinary -RootDir $RootDir -RcloneExe $RcloneExe -Console:$Console
    }

    $scriptUpdated = $false
    if ($Config.autoUpdate.updateScript) {
        $upd = Update-ScriptRepository -RootDir $RootDir -Repo $Config.autoUpdate.repo -Branch $Config.autoUpdate.branch -State $State -Console:$Console
        if ($upd.Updated) {
            $scriptUpdated = $true
            Save-AppState -RootDir $RootDir -State $State
        }
    }

    return $scriptUpdated
}

function Restart-Self {
    param(
        [switch]$UseConsole
    )

    Write-AppLog -RootDir $RootDir -Level 'INFO' -Message 'Restarting watcher to apply updated scripts...' -Console:$UseConsole

    if ($UseConsole) {
        $watcherScript = Join-Path $RootDir 'sync-watcher.ps1'
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watcherScript, '-ConfigPath', $ConfigPath, '-Console')
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList | Out-Null
    } else {
        $vbsPath = Join-Path $RootDir 'run-hidden.vbs'
        if (Test-Path -LiteralPath $vbsPath) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList @('//B', '//NoLogo', $vbsPath) | Out-Null
        } else {
            $watcherScript = Join-Path $RootDir 'sync-watcher.ps1'
            $argList = @('-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $watcherScript, '-ConfigPath', $ConfigPath)
            Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden | Out-Null
        }
    }
}

# --- One-shot status check mode ---
if ($CheckStatus) {
    $cfg = Get-AppConfig -ConfigPath $ConfigPath
    $now = Get-Date
    $inWindow = Test-InScheduleWindow -Schedule $cfg.schedule -Now $now
    $idle = Get-UserIdleTime
    $rclone = Resolve-RclonePath -RootDir $RootDir -ConfiguredPath $cfg.rclonePath
    $rcloneVer = if ($rclone) { Get-RcloneVersionString -RcloneExe $rclone } else { 'not found' }
    $enabledCount = @($cfg.folders | Where-Object { [bool](Get-ConfigValue -Object $_ -PropertyName 'enabled' -Default $true) }).Count

    [PSCustomObject]@{
        LocalTime       = $now.ToString('yyyy-MM-dd HH:mm:ss (dddd)')
        InWindow        = $inWindow
        IdleSeconds     = if ($null -ne $idle) { [math]::Round($idle.TotalSeconds, 1) } else { $null }
        IdleThreshold   = "$($cfg.idleMinutes) min"
        EnabledFolders  = $enabledCount
        RclonePath      = $rclone
        RcloneVersion   = $rcloneVer
        AutoUpdate      = $cfg.autoUpdate.enabled
    } | Format-List
    exit 0
}

# --- One-shot update mode ---
if ($UpdateNow) {
    $cfg = Get-AppConfig -ConfigPath $ConfigPath
    $state = Get-AppState -RootDir $RootDir
    $rclone = Resolve-RclonePath -RootDir $RootDir -ConfiguredPath $cfg.rclonePath -AutoInstall -Console
    $updated = Invoke-AutoUpdateCheck -Config $cfg -State $state -RcloneExe $rclone -Force
    Write-Host ("Update check complete. Script updated: {0}" -f $updated)
    exit 0
}

# --- Force immediate sync mode ---
if ($ForceSync) {
    $cfg = Get-AppConfig -ConfigPath $ConfigPath
    $rclone = Resolve-RclonePath -RootDir $RootDir -ConfiguredPath $cfg.rclonePath -AutoInstall -Console:$Console
    $res = Invoke-SyncPass -RcloneExe $rclone -Config $cfg -IgnoreGuards
    if ($res.AllSucceeded -and $res.RanAny) {
        $state = Get-AppState -RootDir $RootDir
        $state.lastSyncUtc = [DateTime]::UtcNow.ToString('o')
        Save-AppState -RootDir $RootDir -State $state
        exit 0
    }
    exit 1
}

# --- Acquire single-instance mutex ---
$mutexName = 'Local\KeaRcloneSyncWatcher'
$mutex = New-Object System.Threading.Mutex($false, $mutexName)
$hasMutex = $false

for ($attempt = 0; $attempt -lt 5; $attempt++) {
    try {
        if ($mutex.WaitOne(0, $false)) {
            $hasMutex = $true
            break
        }
    } catch [System.Threading.AbandonedMutexException] {
        $hasMutex = $true
        break
    }
    Start-Sleep -Seconds 1
}

if (-not $hasMutex) {
    $mutex.Dispose()
    exit 0
}

$shouldRestart = $false

try {
    Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Watcher started (PID: $PID, Config: $ConfigPath)." -Console:$Console
    $lastCleanupDate = ''

    while ($true) {
        $pollSeconds = 30

        try {
            $config = Get-AppConfig -ConfigPath $ConfigPath
            $pollSeconds = [Math]::Max(5, $config.pollSeconds)
            $state = Get-AppState -RootDir $RootDir

            # Daily log cleanup
            $todayKey = (Get-Date).ToString('yyyy-MM-dd')
            if ($todayKey -ne $lastCleanupDate) {
                Invoke-LogCleanup -RootDir $RootDir -MaxLogDays $config.logging.maxLogDays
                $lastCleanupDate = $todayKey
            }

            $rcloneExe = Resolve-RclonePath -RootDir $RootDir -ConfiguredPath $config.rclonePath -AutoInstall -Console:$Console

            # Periodic self-update & rclone update
            $scriptUpdated = Invoke-AutoUpdateCheck -Config $config -State $state -RcloneExe $rcloneExe
            if ($scriptUpdated -and -not $RunOnce) {
                $shouldRestart = $true
                break
            }

            # Evaluate schedule window and idle time
            $now = Get-Date
            $inWindow = Test-InScheduleWindow -Schedule $config.schedule -Now $now
            if ($inWindow) {
                $idleTime = Get-UserIdleTime
                if ($null -ne $idleTime -and $idleTime.TotalMinutes -ge $config.idleMinutes) {
                    $cooldownElapsed = $true
                    if (-not [string]::IsNullOrWhiteSpace($state.lastSyncUtc)) {
                        try {
                            $lastSync = [DateTime]::Parse($state.lastSyncUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
                            if (([DateTime]::UtcNow - $lastSync).TotalMinutes -lt $config.minMinutesBetweenSyncs) {
                                $cooldownElapsed = $false
                            }
                        } catch {
                            $cooldownElapsed = $true
                        }
                    }

                    if ($cooldownElapsed) {
                        Write-AppLog -RootDir $RootDir -Level 'INFO' -Message ("Conditions met (window active, idle {0:N1} min). Starting sync pass." -f $idleTime.TotalMinutes) -Console:$Console
                        $syncResult = Invoke-SyncPass -RcloneExe $rcloneExe -Config $config
                        if ($syncResult.AllSucceeded -and $syncResult.RanAny -and -not $syncResult.Interrupted) {
                            $state.lastSyncUtc = [DateTime]::UtcNow.ToString('o')
                            Save-AppState -RootDir $RootDir -State $state
                        }
                    }
                }
            }
        } catch {
            Write-AppLog -RootDir $RootDir -Level 'ERROR' -Message "Watcher loop error: $($_.Exception.Message)" -Console:$Console
        }

        if ($RunOnce) {
            break
        }

        Start-Sleep -Seconds $pollSeconds
    }
} finally {
    if ($hasMutex) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    $mutex.Dispose()
}

if ($shouldRestart) {
    Restart-Self -UseConsole:$Console
}
