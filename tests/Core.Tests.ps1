Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RootDir = Split-Path -Path $PSScriptRoot -Parent
. (Join-Path $RootDir 'lib\Core.ps1')

$script:Passed = 0
$script:Failed = 0

function Assert-Equal {
    param(
        $Expected,
        $Actual,
        [string]$Message
    )

    if ($Expected -eq $Actual) {
        $script:Passed++
    } else {
        $script:Failed++
        Write-Host "FAIL: $Message (expected '$Expected', got '$Actual')" -ForegroundColor Red
    }
}

# 1. Syntax check all PowerShell scripts in repository
$psFiles = Get-ChildItem -LiteralPath $RootDir -Recurse -Filter '*.ps1' -File
foreach ($file in $psFiles) {
    $ok = Test-PowerShellSyntax -Path $file.FullName
    Assert-Equal $true $ok "PowerShell syntax valid: $($file.Name)"
}

# 2. Load and validate config.example.json
$cfg = Get-AppConfig -ConfigPath (Join-Path $RootDir 'config.example.json')
Assert-Equal 'gdrive' $cfg.remoteName 'Default remoteName'
Assert-Equal 'sync' $cfg.mode 'Default mode'
Assert-Equal 5 $cfg.idleMinutes 'Default idleMinutes'
Assert-Equal $true $cfg.autoUpdate.enabled 'AutoUpdate enabled by default'

# 3. Verify schedule boundaries for all 7 days
# Reference week in 2026:
#   2026-11-23 = Monday
#   2026-11-24 = Tuesday
#   2026-11-25 = Wednesday
#   2026-11-26 = Thursday
#   2026-11-27 = Friday
#   2026-11-28 = Saturday
#   2026-11-29 = Sunday
$scheduleCases = @(
    # Monday: 15:30 - 07:00 (+ overnight from Sunday 00:00 - 07:00)
    @{ Time = '2026-11-23 06:59'; Expected = $true;  Label = 'Mon 06:59 (from Sun overnight)' }
    @{ Time = '2026-11-23 07:00'; Expected = $false; Label = 'Mon 07:00 (window closed)' }
    @{ Time = '2026-11-23 15:29'; Expected = $false; Label = 'Mon 15:29 (before start)' }
    @{ Time = '2026-11-23 15:30'; Expected = $true;  Label = 'Mon 15:30 (start)' }
    @{ Time = '2026-11-23 19:00'; Expected = $true;  Label = 'Mon 19:00 (active)' }
    @{ Time = '2026-11-23 23:59'; Expected = $true;  Label = 'Mon 23:59 (active)' }

    # Tuesday: 15:30 - 18:00 and 21:00 - 07:00 (+ overnight from Mon 00:00 - 07:00)
    @{ Time = '2026-11-24 00:00'; Expected = $true;  Label = 'Tue 00:00 (from Mon overnight)' }
    @{ Time = '2026-11-24 06:59'; Expected = $true;  Label = 'Tue 06:59 (from Mon overnight)' }
    @{ Time = '2026-11-24 07:00'; Expected = $false; Label = 'Tue 07:00 (closed)' }
    @{ Time = '2026-11-24 15:29'; Expected = $false; Label = 'Tue 15:29 (before first window)' }
    @{ Time = '2026-11-24 15:30'; Expected = $true;  Label = 'Tue 15:30 (first window start)' }
    @{ Time = '2026-11-24 17:59'; Expected = $true;  Label = 'Tue 17:59 (first window active)' }
    @{ Time = '2026-11-24 18:00'; Expected = $false; Label = 'Tue 18:00 (gap start)' }
    @{ Time = '2026-11-24 19:30'; Expected = $false; Label = 'Tue 19:30 (gap middle)' }
    @{ Time = '2026-11-24 20:59'; Expected = $false; Label = 'Tue 20:59 (before second window)' }
    @{ Time = '2026-11-24 21:00'; Expected = $true;  Label = 'Tue 21:00 (second window start)' }
    @{ Time = '2026-11-24 23:30'; Expected = $true;  Label = 'Tue 23:30 (second window active)' }

    # Wednesday: 15:30 - 07:00
    @{ Time = '2026-11-25 06:59'; Expected = $true;  Label = 'Wed 06:59 (from Tue overnight)' }
    @{ Time = '2026-11-25 07:00'; Expected = $false; Label = 'Wed 07:00 (closed)' }
    @{ Time = '2026-11-25 15:30'; Expected = $true;  Label = 'Wed 15:30 (start)' }
    @{ Time = '2026-11-25 19:00'; Expected = $true;  Label = 'Wed 19:00 (no evening gap on Wed)' }

    # Thursday: 15:30 - 18:00 and 21:00 - 07:00
    @{ Time = '2026-11-26 06:59'; Expected = $true;  Label = 'Thu 06:59 (from Wed overnight)' }
    @{ Time = '2026-11-26 15:30'; Expected = $true;  Label = 'Thu 15:30 (first window)' }
    @{ Time = '2026-11-26 18:00'; Expected = $false; Label = 'Thu 18:00 (gap)' }
    @{ Time = '2026-11-26 20:59'; Expected = $false; Label = 'Thu 20:59 (gap)' }
    @{ Time = '2026-11-26 21:00'; Expected = $true;  Label = 'Thu 21:00 (second window)' }

    # Friday: 15:30 - 18:00 and 21:00 - 07:00
    @{ Time = '2026-11-27 15:30'; Expected = $true;  Label = 'Fri 15:30 (first window)' }
    @{ Time = '2026-11-27 18:00'; Expected = $false; Label = 'Fri 18:00 (gap)' }
    @{ Time = '2026-11-27 21:00'; Expected = $true;  Label = 'Fri 21:00 (second window)' }

    # Saturday: 15:30 - 07:00
    @{ Time = '2026-11-28 06:59'; Expected = $true;  Label = 'Sat 06:59 (from Fri overnight)' }
    @{ Time = '2026-11-28 07:00'; Expected = $false; Label = 'Sat 07:00 (closed)' }
    @{ Time = '2026-11-28 15:30'; Expected = $true;  Label = 'Sat 15:30 (start)' }
    @{ Time = '2026-11-28 19:00'; Expected = $true;  Label = 'Sat 19:00 (active)' }

    # Sunday: 15:30 - 07:00
    @{ Time = '2026-11-29 06:59'; Expected = $true;  Label = 'Sun 06:59 (from Sat overnight)' }
    @{ Time = '2026-11-29 07:00'; Expected = $false; Label = 'Sun 07:00 (closed)' }
    @{ Time = '2026-11-29 15:29'; Expected = $false; Label = 'Sun 15:29 (before start)' }
    @{ Time = '2026-11-29 15:30'; Expected = $true;  Label = 'Sun 15:30 (start)' }
    @{ Time = '2026-11-29 19:30'; Expected = $true;  Label = 'Sun 19:30 (active)' }
)

foreach ($case in $scheduleCases) {
    $dt = [DateTime]::ParseExact($case.Time, 'yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    $actual = Test-InScheduleWindow -Schedule $cfg.schedule -Now $dt
    Assert-Equal $case.Expected $actual $case.Label
}

# 4. Custom non-overnight schedule should NOT carry past midnight
$customSchedule = @{
    Monday  = @(@{ start = '09:00'; end = '17:00' })
    Tuesday = @(@{ start = '09:00'; end = '17:00' })
}
$tueEarly = [DateTime]::ParseExact('2026-11-24 03:00', 'yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
Assert-Equal $false (Test-InScheduleWindow -Schedule $customSchedule -Now $tueEarly) 'Non-overnight Mon window does not carry into Tue 03:00'

# 5. Process argument escaping (spaces and trailing backslashes)
Assert-Equal 'simple' (Format-ProcessArgument -Argument 'simple') 'Simple arg unchanged'
Assert-Equal '"C:\My Folder"' (Format-ProcessArgument -Argument 'C:\My Folder') 'Space arg quoted'
Assert-Equal '"C:\My Folder\\"' (Format-ProcessArgument -Argument 'C:\My Folder\') 'Trailing backslash escaped'

# 6. Idle time P/Invoke returns non-negative TimeSpan
$idle = Get-UserIdleTime
Assert-Equal $true ($null -ne $idle -and $idle.TotalMilliseconds -ge 0) 'Get-UserIdleTime returns valid TimeSpan'

# 7. Resolve rclone release archive and checksum URLs from the published version
$release = Get-RcloneReleaseMetadata `
    -Version 'v1.76.0' `
    -Arch 'amd64'
Assert-Equal 'rclone-v1.76.0-windows-amd64.zip' $release.ZipName 'Rclone release archive uses versioned filename'
Assert-Equal 'https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-windows-amd64.zip' $release.ZipUrl 'Rclone archive URL uses version directory'
Assert-Equal 'https://downloads.rclone.org/v1.76.0/SHA256SUMS' $release.SumsUrl 'Rclone checksum URL uses version directory'

$invalidVersionRejected = $false
try {
    Get-RcloneReleaseMetadata -Version 'latest' -Arch 'amd64' | Out-Null
} catch {
    $invalidVersionRejected = $true
}
Assert-Equal $true $invalidVersionRejected 'Rclone release version must be versioned'

Write-Host "Tests completed: $script:Passed passed, $script:Failed failed."
if ($script:Failed -gt 0) {
    exit 1
}
