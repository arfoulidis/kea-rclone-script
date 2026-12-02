Set-StrictMode -Version Latest

$script:ManagedUpdateFiles = @(
    'sync-watcher.ps1',
    'lib/Core.ps1',
    'install.ps1',
    'uninstall.ps1',
    'run-hidden.vbs',
    'manage-folders.ps1',
    'manage-folders.vbs',
    'config.example.json'
)

function Initialize-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
        # Ignore on runtimes where TLS is managed automatically
    }
}

function Write-AppLog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO',

        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [switch]$Console
    )

    $logsDir = Join-Path $RootDir 'logs'
    if (-not (Test-Path -LiteralPath $logsDir)) {
        New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
    }

    $now = Get-Date
    $logFile = Join-Path $logsDir ("watcher-{0}.log" -f $now.ToString('yyyy-MM-dd'))
    $line = "[{0}] [{1}] {2}" -f $now.ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message

    try {
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8 -ErrorAction Stop
    } catch {
        # Best effort logging; never crash watcher because of transient file lock
    }

    if ($Console) {
        Write-Host $line
    }
}

function Invoke-LogCleanup {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [int]$MaxLogDays = 14
    )

    if ($MaxLogDays -le 0) {
        return
    }

    $logsDir = Join-Path $RootDir 'logs'
    if (-not (Test-Path -LiteralPath $logsDir)) {
        return
    }

    $cutoff = (Get-Date).AddDays(-$MaxLogDays)
    Get-ChildItem -LiteralPath $logsDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Get-UserIdleTime {
    if (-not ('KeaRclone.Win32Idle' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace KeaRclone
{
    public static class Win32Idle
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct LASTINPUTINFO
        {
            public uint cbSize;
            public uint dwTime;
        }

        [DllImport("user32.dll")]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

        [DllImport("kernel32.dll")]
        private static extern uint GetTickCount();

        public static long GetIdleMilliseconds()
        {
            LASTINPUTINFO lii = new LASTINPUTINFO();
            lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
            if (!GetLastInputInfo(ref lii))
            {
                return -1;
            }
            uint tickCount = GetTickCount();
            uint idleTicks = unchecked(tickCount - lii.dwTime);
            return (long)idleTicks;
        }
    }
}
'@
    }

    $ms = [KeaRclone.Win32Idle]::GetIdleMilliseconds()
    if ($ms -lt 0) {
        return $null
    }
    return [TimeSpan]::FromMilliseconds($ms)
}

function ConvertTo-TimeOfDay {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    $trimmed = $Value.Trim()
    if ($trimmed -eq '24:00' -or $trimmed -eq '24:00:00') {
        return [TimeSpan]::FromHours(24)
    }

    $parsed = [TimeSpan]::Zero
    if ([TimeSpan]::TryParseExact($trimmed, 'hh\:mm', [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
        return $parsed
    }
    if ([TimeSpan]::TryParseExact($trimmed, 'h\:mm', [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
        return $parsed
    }
    if ([TimeSpan]::TryParseExact($trimmed, 'hh\:mm\:ss', [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) {
        return $parsed
    }

    throw "Invalid time format '$Value'. Expected HH:mm (24-hour)."
}

function Get-DayScheduleWindows {
    param(
        [Parameter(Mandatory = $true)]
        $Schedule,

        [Parameter(Mandatory = $true)]
        [string]$DayName
    )

    if ($null -eq $Schedule) {
        return @()
    }

    if ($Schedule -is [System.Collections.IDictionary]) {
        if ($Schedule.Contains($DayName)) {
            return @($Schedule[$DayName])
        }
        return @()
    }

    $prop = $Schedule.PSObject.Properties[$DayName]
    if ($null -ne $prop -and $null -ne $prop.Value) {
        return @($prop.Value)
    }

    return @()
}

function Test-InScheduleWindow {
    param(
        [Parameter(Mandatory = $true)]
        $Schedule,

        [DateTime]$Now = (Get-Date)
    )

    $tod = $Now.TimeOfDay
    $todayName = $Now.DayOfWeek.ToString()
    $yesterdayName = $Now.AddDays(-1).DayOfWeek.ToString()

    # Check windows starting today
    foreach ($window in (Get-DayScheduleWindows -Schedule $Schedule -DayName $todayName)) {
        if ($null -eq $window) { continue }
        $start = ConvertTo-TimeOfDay -Value $window.start
        $end = ConvertTo-TimeOfDay -Value $window.end

        if ($start -eq $end) {
            return $true
        }
        if ($start -lt $end) {
            if ($tod -ge $start -and $tod -lt $end) {
                return $true
            }
        } else {
            # Overnight window starting today (e.g. 15:30 -> 07:00)
            if ($tod -ge $start) {
                return $true
            }
        }
    }

    # Check overnight windows that started yesterday and carry past midnight
    foreach ($window in (Get-DayScheduleWindows -Schedule $Schedule -DayName $yesterdayName)) {
        if ($null -eq $window) { continue }
        $start = ConvertTo-TimeOfDay -Value $window.start
        $end = ConvertTo-TimeOfDay -Value $window.end

        if ($start -gt $end -and $tod -lt $end) {
            return $true
        }
    }

    return $false
}

function Get-DefaultSchedule {
    return [ordered]@{
        Monday    = @(@{ start = '15:30'; end = '07:00' })
        Tuesday   = @(@{ start = '15:30'; end = '18:00' }, @{ start = '21:00'; end = '07:00' })
        Wednesday = @(@{ start = '15:30'; end = '07:00' })
        Thursday  = @(@{ start = '15:30'; end = '18:00' }, @{ start = '21:00'; end = '07:00' })
        Friday    = @(@{ start = '15:30'; end = '18:00' }, @{ start = '21:00'; end = '07:00' })
        Saturday  = @(@{ start = '15:30'; end = '07:00' })
        Sunday    = @(@{ start = '15:30'; end = '07:00' })
    }
}

function Get-ConfigValue {
    param(
        $Object,
        [string]$PropertyName,
        $Default
    )

    if ($null -eq $Object) {
        return $Default
    }

    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($PropertyName) -and $null -ne $Object[$PropertyName]) {
            return $Object[$PropertyName]
        }
        return $Default
    }

    $prop = $Object.PSObject.Properties[$PropertyName]
    if ($null -ne $prop -and $null -ne $prop.Value) {
        return $prop.Value
    }

    return $Default
}

function Get-AppConfig {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath
    )

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath. Copy config.example.json to config.json and configure your folders."
    }

    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

    $mode = [string](Get-ConfigValue -Object $raw -PropertyName 'mode' -Default 'sync')
    if ($mode -notin @('sync', 'copy', 'bisync')) {
        throw "Unsupported mode '$mode'. Allowed values: sync, copy, bisync."
    }

    $autoUpdateRaw = Get-ConfigValue -Object $raw -PropertyName 'autoUpdate' -Default $null
    $loggingRaw = Get-ConfigValue -Object $raw -PropertyName 'logging' -Default $null

    $schedule = Get-ConfigValue -Object $raw -PropertyName 'schedule' -Default (Get-DefaultSchedule)

    # Validate all schedule timestamps up front
    foreach ($day in @('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday')) {
        foreach ($window in (Get-DayScheduleWindows -Schedule $schedule -DayName $day)) {
            if ($null -eq $window) { continue }
            $null = ConvertTo-TimeOfDay -Value $window.start
            $null = ConvertTo-TimeOfDay -Value $window.end
        }
    }

    return [PSCustomObject]@{
        remoteName             = [string](Get-ConfigValue -Object $raw -PropertyName 'remoteName' -Default 'gdrive')
        rclonePath             = [string](Get-ConfigValue -Object $raw -PropertyName 'rclonePath' -Default '')
        rcloneConfigPath       = [string](Get-ConfigValue -Object $raw -PropertyName 'rcloneConfigPath' -Default '')
        mode                   = $mode
        idleMinutes            = [double](Get-ConfigValue -Object $raw -PropertyName 'idleMinutes' -Default 5)
        pollSeconds            = [int](Get-ConfigValue -Object $raw -PropertyName 'pollSeconds' -Default 30)
        minMinutesBetweenSyncs = [double](Get-ConfigValue -Object $raw -PropertyName 'minMinutesBetweenSyncs' -Default 30)
        stopOnActivity         = [bool](Get-ConfigValue -Object $raw -PropertyName 'stopOnActivity' -Default $true)
        stopOutsideWindow      = [bool](Get-ConfigValue -Object $raw -PropertyName 'stopOutsideWindow' -Default $true)
        schedule               = $schedule
        folders                = @(Get-ConfigValue -Object $raw -PropertyName 'folders' -Default @())
        rcloneFlags            = @(Get-ConfigValue -Object $raw -PropertyName 'rcloneFlags' -Default @('--fast-list', '--transfers=4', '--checkers=8', '--drive-chunk-size=64M', '--log-level=INFO'))
        autoUpdate             = [PSCustomObject]@{
            enabled            = [bool](Get-ConfigValue -Object $autoUpdateRaw -PropertyName 'enabled' -Default $true)
            updateScript       = [bool](Get-ConfigValue -Object $autoUpdateRaw -PropertyName 'updateScript' -Default $true)
            updateRclone       = [bool](Get-ConfigValue -Object $autoUpdateRaw -PropertyName 'updateRclone' -Default $true)
            checkIntervalHours = [double](Get-ConfigValue -Object $autoUpdateRaw -PropertyName 'checkIntervalHours' -Default 24)
            repo               = [string](Get-ConfigValue -Object $autoUpdateRaw -PropertyName 'repo' -Default 'arfoulidis/kea-rclone-script')
            branch             = [string](Get-ConfigValue -Object $autoUpdateRaw -PropertyName 'branch' -Default 'main')
        }
        logging                = [PSCustomObject]@{
            maxLogDays = [int](Get-ConfigValue -Object $loggingRaw -PropertyName 'maxLogDays' -Default 14)
        }
    }
}

function Get-DefaultRemoteFolderPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$LocalPath,

        [string]$UserName = $env:USERNAME
    )

    $safeUser = if ([string]::IsNullOrWhiteSpace($UserName)) { 'User' } else { $UserName.Trim() }
    $safeUser = [regex]::Replace($safeUser, '[\\/:*?"<>|]+', '_').Trim('_')
    if ([string]::IsNullOrWhiteSpace($safeUser)) {
        $safeUser = 'User'
    }

    $trimmed = $LocalPath.Trim().TrimEnd('\', '/')
    if ($trimmed -match '^([A-Za-z]):$') {
        $leaf = "Drive-$($Matches[1].ToUpperInvariant())"
    } else {
        $leaf = Split-Path -Path $trimmed -Leaf
        if ([string]::IsNullOrWhiteSpace($leaf)) {
            $leaf = 'Folder'
        }
    }

    $safeLeaf = [regex]::Replace($leaf.Trim(), '[\\/:*?"<>|]+', '_').Trim('_')
    if ([string]::IsNullOrWhiteSpace($safeLeaf)) {
        $safeLeaf = 'Folder'
    }

    return "Backups/$safeUser/$safeLeaf"
}

function Test-IsPlaceholderFolder {
    param(
        $Folder
    )

    if ($null -eq $Folder) {
        return $false
    }

    $local = ([string](Get-ConfigValue -Object $Folder -PropertyName 'local' -Default '')).Trim()
    $remote = ([string](Get-ConfigValue -Object $Folder -PropertyName 'remote' -Default '')).Trim().Trim('/')
    $enabled = [bool](Get-ConfigValue -Object $Folder -PropertyName 'enabled' -Default $true)

    return (-not $enabled) -and
        ($local -ieq 'C:\Users\YourUser\Documents') -and
        ($remote -ieq 'Backups/Documents')
}

function Save-AppConfigFolders {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [AllowEmptyCollection()]
        [object[]]$Folders = @()
    )

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath"
    }

    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

    $normalized = New-Object System.Collections.Generic.List[object]
    foreach ($folder in @($Folders)) {
        if ($null -eq $folder) {
            continue
        }

        $localVal = ([string](Get-ConfigValue -Object $folder -PropertyName 'local' -Default '')).Trim()
        $remoteVal = ([string](Get-ConfigValue -Object $folder -PropertyName 'remote' -Default '')).Trim().TrimStart('/')
        $enabledVal = [bool](Get-ConfigValue -Object $folder -PropertyName 'enabled' -Default $true)
        $extraRaw = Get-ConfigValue -Object $folder -PropertyName 'extraArgs' -Default @()
        $extraList = @()
        foreach ($arg in @($extraRaw)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$arg)) {
                $extraList += [string]$arg
            }
        }

        $normalized.Add([ordered]@{
            local     = $localVal
            remote    = $remoteVal
            enabled   = $enabledVal
            extraArgs = [object[]]$extraList
        })
    }

    $foldersArray = [object[]]$normalized.ToArray()
    if ($null -ne $raw.PSObject.Properties['folders']) {
        $raw.folders = $foldersArray
    } else {
        $raw | Add-Member -NotePropertyName 'folders' -NotePropertyValue $foldersArray
    }

    $json = ($raw | ConvertTo-Json -Depth 10) + [Environment]::NewLine
    $tmpPath = "$ConfigPath.tmp"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmpPath, $json, $utf8NoBom)
    Move-Item -LiteralPath $tmpPath -Destination $ConfigPath -Force
}

function Test-RcloneRemoteConfigured {
    param(
        [string]$RcloneExe,

        [Parameter(Mandatory = $true)]
        [string]$RemoteName,

        [string]$RcloneConfigPath = ''
    )

    if ([string]::IsNullOrWhiteSpace($RcloneExe) -or -not (Test-Path -LiteralPath $RcloneExe)) {
        return $false
    }

    $target = $RemoteName.Trim().TrimEnd(':')
    if ([string]::IsNullOrWhiteSpace($target)) {
        return $false
    }

    $args = @('listremotes')
    if (-not [string]::IsNullOrWhiteSpace($RcloneConfigPath)) {
        $args += @('--config', $RcloneConfigPath)
    }

    try {
        $output = & $RcloneExe @args 2>$null
        if ($LASTEXITCODE -ne 0) {
            return $false
        }
        foreach ($line in @($output)) {
            if (([string]$line).Trim() -ieq "${target}:") {
                return $true
            }
        }
    } catch {
        return $false
    }

    return $false
}

function Get-FolderManagerShortcutPaths {
    param(
        [string]$ShortcutName = 'Kea Rclone Sync - Manage Folders',
        [string]$StartMenuDir = '',
        [string]$DesktopDir = ''
    )

    if ([string]::IsNullOrWhiteSpace($StartMenuDir)) {
        $StartMenuDir = [Environment]::GetFolderPath('Programs')
    }
    if ([string]::IsNullOrWhiteSpace($DesktopDir)) {
        $DesktopDir = [Environment]::GetFolderPath('Desktop')
    }

    return [PSCustomObject]@{
        StartMenu = Join-Path $StartMenuDir ("$ShortcutName.lnk")
        Desktop   = Join-Path $DesktopDir ("$ShortcutName.lnk")
    }
}

function Install-FolderManagerShortcuts {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [string]$ShortcutName = 'Kea Rclone Sync - Manage Folders',
        [string]$StartMenuDir = '',
        [string]$DesktopDir = ''
    )

    $launcherPath = Join-Path $RootDir 'manage-folders.vbs'
    if (-not (Test-Path -LiteralPath $launcherPath)) {
        throw "Missing folder manager launcher: $launcherPath"
    }

    $paths = Get-FolderManagerShortcutPaths -ShortcutName $ShortcutName -StartMenuDir $StartMenuDir -DesktopDir $DesktopDir
    $wsh = New-Object -ComObject WScript.Shell
    $created = @()

    try {
        foreach ($lnkPath in @($paths.StartMenu, $paths.Desktop)) {
            $parentDir = Split-Path -Path $lnkPath -Parent
            if (-not (Test-Path -LiteralPath $parentDir)) {
                New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
            }

            $shortcut = $wsh.CreateShortcut($lnkPath)
            $shortcut.TargetPath = 'wscript.exe'
            $shortcut.Arguments = ('//B //NoLogo "{0}"' -f $launcherPath)
            $shortcut.WorkingDirectory = $RootDir
            $shortcut.Description = 'Add, edit, or remove folders synced by Kea Rclone Sync.'
            $shortcut.IconLocation = (Join-Path $env:SystemRoot 'System32\shell32.dll') + ',4'
            $shortcut.Save()
            $created += $lnkPath
        }
    } finally {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($wsh)
    }

    return $created
}

function Remove-FolderManagerShortcuts {
    param(
        [string]$ShortcutName = 'Kea Rclone Sync - Manage Folders',
        [string]$StartMenuDir = '',
        [string]$DesktopDir = ''
    )

    $paths = Get-FolderManagerShortcutPaths -ShortcutName $ShortcutName -StartMenuDir $StartMenuDir -DesktopDir $DesktopDir
    $removed = @()

    foreach ($lnkPath in @($paths.StartMenu, $paths.Desktop)) {
        if (Test-Path -LiteralPath $lnkPath) {
            Remove-Item -LiteralPath $lnkPath -Force -ErrorAction SilentlyContinue
            $removed += $lnkPath
        }
    }

    return $removed
}

function Get-AppState {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir
    )

    $statePath = Join-Path $RootDir 'state\state.json'
    if (Test-Path -LiteralPath $statePath) {
        try {
            $loaded = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            return [PSCustomObject]@{
                lastUpdateCheckUtc = [string](Get-ConfigValue -Object $loaded -PropertyName 'lastUpdateCheckUtc' -Default '')
                lastSyncUtc        = [string](Get-ConfigValue -Object $loaded -PropertyName 'lastSyncUtc' -Default '')
                scriptCommitSha    = [string](Get-ConfigValue -Object $loaded -PropertyName 'scriptCommitSha' -Default '')
            }
        } catch {
            # Fall back to clean state on corrupt JSON
        }
    }

    return [PSCustomObject]@{
        lastUpdateCheckUtc = ''
        lastSyncUtc        = ''
        scriptCommitSha    = ''
    }
}

function Save-AppState {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [Parameter(Mandatory = $true)]
        $State
    )

    $stateDir = Join-Path $RootDir 'state'
    if (-not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }

    $statePath = Join-Path $stateDir 'state.json'
    $tmpPath = "$statePath.tmp"
    $json = $State | ConvertTo-Json -Depth 5
    Set-Content -LiteralPath $tmpPath -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmpPath -Destination $statePath -Force
}

function Test-PowerShellSyntax {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $tokens = $null
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    return ($null -eq $errors -or $errors.Count -eq 0)
}

function Format-ProcessArgument {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Argument
    )

    if ($Argument.Length -eq 0) {
        return '""'
    }

    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    $escaped = [regex]::Replace($Argument, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Join-ProcessArguments {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    return (($Arguments | ForEach-Object { Format-ProcessArgument -Argument $_ }) -join ' ')
}

function Get-RcloneDownloadArch {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) {
        $arch = $env:PROCESSOR_ARCHITEW6432
    }

    switch ($arch.ToUpperInvariant()) {
        'ARM64' { return 'arm64' }
        'X86'   { return '386' }
        default { return 'amd64' }
    }
}

function Get-RcloneReleaseMetadata {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Version,

        [Parameter(Mandatory = $true)]
        [string]$Arch
    )

    if ($Version -notmatch '^v\d+(?:\.\d+)+$') {
        throw "Unexpected rclone version: $Version"
    }

    $zipName = "rclone-$Version-windows-$Arch.zip"
    $releaseBaseUrl = "https://downloads.rclone.org/$Version/"
    return [pscustomobject]@{
        ZipName = $zipName
        ZipUrl  = "$releaseBaseUrl$zipName"
        SumsUrl = "${releaseBaseUrl}SHA256SUMS"
    }
}

function Install-RcloneBinary {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [switch]$Console
    )

    Initialize-Tls12

    $arch = Get-RcloneDownloadArch
    $versionUrl = 'https://downloads.rclone.org/version.txt'

    Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Checking latest rclone version from $versionUrl..." -Console:$Console
    $versionResponse = Invoke-WebRequest -Uri $versionUrl -UseBasicParsing
    $versionText = ([string]$versionResponse.Content).Trim()
    if ($versionText -notmatch '^rclone\s+(v\d+(?:\.\d+)+)$') {
        throw "Could not parse an rclone version from $versionUrl."
    }

    $version = $Matches[1]
    $release = Get-RcloneReleaseMetadata -Version $version -Arch $arch
    $zipName = $release.ZipName
    $sumsUrl = $release.SumsUrl

    $binDir = Join-Path $RootDir 'bin'
    if (-not (Test-Path -LiteralPath $binDir)) {
        New-Item -ItemType Directory -Path $binDir -Force | Out-Null
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("kea-rclone-dl-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    try {
        $zipPath = Join-Path $tempDir $zipName
        Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Downloading $($release.ZipUrl)..." -Console:$Console
        Invoke-WebRequest -Uri $release.ZipUrl -OutFile $zipPath -UseBasicParsing

        Write-AppLog -RootDir $RootDir -Level 'INFO' -Message 'Verifying rclone SHA256 checksum...' -Console:$Console
        $sumsResp = Invoke-WebRequest -Uri $sumsUrl -UseBasicParsing
        if ($sumsResp.Content -is [byte[]]) {
            $sumsContent = [System.Text.Encoding]::UTF8.GetString($sumsResp.Content)
        } else {
            $sumsContent = [string]$sumsResp.Content
        }
        $expectedHash = $null
        foreach ($line in ($sumsContent -split "`r?`n")) {
            if ($line -match ("^([0-9a-fA-F]{64})\s+\*?" + [regex]::Escape($zipName) + "$")) {
                $expectedHash = $Matches[1].ToLowerInvariant()
                break
            }
        }

        if (-not $expectedHash) {
            throw "Could not find checksum for $zipName in $sumsUrl."
        }

        $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $expectedHash) {
            throw "SHA256 mismatch for $zipName (expected $expectedHash, got $actualHash)."
        }

        $extractDir = Join-Path $tempDir 'extracted'
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
        $extractedExe = Get-ChildItem -LiteralPath $extractDir -Recurse -Filter 'rclone.exe' -File | Select-Object -First 1
        if (-not $extractedExe) {
            throw 'rclone.exe not found inside downloaded archive.'
        }

        $targetExe = Join-Path $binDir 'rclone.exe'
        Copy-Item -LiteralPath $extractedExe.FullName -Destination $targetExe -Force
        Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Installed rclone to $targetExe." -Console:$Console
        return $targetExe
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-RclonePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [string]$ConfiguredPath = '',

        [switch]$AutoInstall,

        [switch]$Console
    )

    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath)) {
        if (Test-Path -LiteralPath $ConfiguredPath) {
            return (Resolve-Path -LiteralPath $ConfiguredPath).Path
        }
        throw "Configured rclonePath does not exist: $ConfiguredPath"
    }

    $localExe = Join-Path $RootDir 'bin\rclone.exe'
    if (Test-Path -LiteralPath $localExe) {
        return $localExe
    }

    if ($AutoInstall) {
        return (Install-RcloneBinary -RootDir $RootDir -Console:$Console)
    }

    $cmd = Get-Command rclone -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    return $null
}

function Get-RcloneVersionString {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RcloneExe
    )

    try {
        $output = & $RcloneExe version 2>&1
        $firstLine = ($output | Select-Object -First 1)
        if ($firstLine) {
            return $firstLine.ToString().Trim()
        }
    } catch {
        # Ignore
    }
    return 'unknown'
}

function Update-RcloneBinary {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [Parameter(Mandatory = $true)]
        [string]$RcloneExe,

        [switch]$Console
    )

    $beforeVersion = Get-RcloneVersionString -RcloneExe $RcloneExe
    Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Checking rclone updates (current: $beforeVersion)..." -Console:$Console

    try {
        $output = & $RcloneExe selfupdate --stable 2>&1
        $exitCode = $LASTEXITCODE
        $summary = (($output | ForEach-Object { $_.ToString().Trim() }) -join ' | ')

        if ($exitCode -ne 0) {
            Write-AppLog -RootDir $RootDir -Level 'WARN' -Message "rclone selfupdate exited with code $exitCode. Output: $summary. Tip: use bundled bin\rclone.exe if system path is not writable." -Console:$Console
            return $false
        }

        $afterVersion = Get-RcloneVersionString -RcloneExe $RcloneExe
        if ($afterVersion -ne $beforeVersion) {
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Updated rclone: $beforeVersion -> $afterVersion." -Console:$Console
            return $true
        }

        Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "rclone is already up to date ($afterVersion)." -Console:$Console
        return $false
    } catch {
        Write-AppLog -RootDir $RootDir -Level 'WARN' -Message "Failed to auto-update rclone: $($_.Exception.Message)" -Console:$Console
        return $false
    }
}

function Update-ScriptRepository {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,

        [Parameter(Mandatory = $true)]
        [string]$Repo,

        [string]$Branch = 'main',

        [Parameter(Mandatory = $true)]
        $State,

        [switch]$Console
    )

    Initialize-Tls12

    $gitDir = Join-Path $RootDir '.git'
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue

    if ((Test-Path -LiteralPath $gitDir) -and $gitCmd) {
        try {
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Checking script updates via git (branch: $Branch)..." -Console:$Console
            & git -C $RootDir fetch origin $Branch --quiet 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                Write-AppLog -RootDir $RootDir -Level 'WARN' -Message 'git fetch failed; skipping script update.' -Console:$Console
                return [PSCustomObject]@{ Updated = $false; Method = 'git'; Version = '' }
            }

            $localShaRaw = (& git -C $RootDir rev-parse HEAD 2>$null)
            $remoteShaRaw = (& git -C $RootDir rev-parse "origin/$Branch" 2>$null)
            $localSha = if ($localShaRaw) { ([string]$localShaRaw).Trim() } else { '' }
            $remoteSha = if ($remoteShaRaw) { ([string]$remoteShaRaw).Trim() } else { '' }
            if (-not $localSha -or -not $remoteSha) {
                return [PSCustomObject]@{ Updated = $false; Method = 'git'; Version = '' }
            }

            if ($localSha -eq $remoteSha) {
                Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Script is up to date ($($localSha.Substring(0, 7)))." -Console:$Console
                return [PSCustomObject]@{ Updated = $false; Method = 'git'; Version = $localSha }
            }

            $dirty = & git -C $RootDir status --porcelain --untracked-files=no 2>$null
            if ($dirty) {
                Write-AppLog -RootDir $RootDir -Level 'WARN' -Message 'Tracked local changes detected; skipping git pull to avoid overwriting edits.' -Console:$Console
                return [PSCustomObject]@{ Updated = $false; Method = 'git'; Version = $localSha }
            }

            $pullOutput = & git -C $RootDir pull --ff-only origin $Branch 2>&1
            if ($LASTEXITCODE -ne 0) {
                Write-AppLog -RootDir $RootDir -Level 'WARN' -Message "git pull --ff-only failed: $($pullOutput -join ' ')" -Console:$Console
                return [PSCustomObject]@{ Updated = $false; Method = 'git'; Version = $localSha }
            }

            $newSha = (& git -C $RootDir rev-parse HEAD 2>$null).Trim()
            $State.scriptCommitSha = $newSha
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Script updated via git: $($localSha.Substring(0, 7)) -> $($newSha.Substring(0, 7))." -Console:$Console
            return [PSCustomObject]@{ Updated = $true; Method = 'git'; Version = $newSha }
        } catch {
            Write-AppLog -RootDir $RootDir -Level 'WARN' -Message "Git self-update error: $($_.Exception.Message)" -Console:$Console
            return [PSCustomObject]@{ Updated = $false; Method = 'git'; Version = '' }
        }
    }

    # Standalone (non-git) fallback via GitHub API + raw files
    try {
        Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Checking script updates via GitHub ($Repo@$Branch)..." -Console:$Console
        $headers = @{ 'User-Agent' = 'kea-rclone-script-updater' }
        $commitInfo = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/commits/$Branch" -Headers $headers -UseBasicParsing
        $remoteSha = [string]$commitInfo.sha
        if ([string]::IsNullOrWhiteSpace($remoteSha)) {
            return [PSCustomObject]@{ Updated = $false; Method = 'github-raw'; Version = '' }
        }

        if ($State.scriptCommitSha -eq $remoteSha) {
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Script is up to date ($($remoteSha.Substring(0, 7)))." -Console:$Console
            return [PSCustomObject]@{ Updated = $false; Method = 'github-raw'; Version = $remoteSha }
        }

        $stagingDir = Join-Path ([System.IO.Path]::GetTempPath()) ("kea-rclone-upd-" + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $stagingDir -Force | Out-Null

        try {
            foreach ($relPath in $script:ManagedUpdateFiles) {
                $url = "https://raw.githubusercontent.com/$Repo/$remoteSha/$relPath"
                $destStage = Join-Path $stagingDir ($relPath -replace '/', '\')
                $destParent = Split-Path -Path $destStage -Parent
                if (-not (Test-Path -LiteralPath $destParent)) {
                    New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                }

                Invoke-WebRequest -Uri $url -OutFile $destStage -Headers $headers -UseBasicParsing

                if ($relPath.EndsWith('.ps1')) {
                    if (-not (Test-PowerShellSyntax -Path $destStage)) {
                        throw "Syntax validation failed for downloaded file: $relPath"
                    }
                }
            }

            foreach ($relPath in $script:ManagedUpdateFiles) {
                $srcStage = Join-Path $stagingDir ($relPath -replace '/', '\')
                $destReal = Join-Path $RootDir ($relPath -replace '/', '\')
                $destParent = Split-Path -Path $destReal -Parent
                if (-not (Test-Path -LiteralPath $destParent)) {
                    New-Item -ItemType Directory -Path $destParent -Force | Out-Null
                }
                Copy-Item -LiteralPath $srcStage -Destination $destReal -Force
            }

            $State.scriptCommitSha = $remoteSha
            Write-AppLog -RootDir $RootDir -Level 'INFO' -Message "Script updated via GitHub raw to $($remoteSha.Substring(0, 7))." -Console:$Console
            return [PSCustomObject]@{ Updated = $true; Method = 'github-raw'; Version = $remoteSha }
        } finally {
            Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    } catch {
        Write-AppLog -RootDir $RootDir -Level 'WARN' -Message "GitHub self-update error: $($_.Exception.Message)" -Console:$Console
        return [PSCustomObject]@{ Updated = $false; Method = 'github-raw'; Version = '' }
    }
}
