# Kea Rclone Sync (Windows)

A lightweight Windows background watcher that automatically syncs a configurable list of local folders to Google Drive via `rclone` when the computer is idle during configured time windows. Supports automatic self-updating for both the script and `rclone`.

## Features

- **Starts with Windows**: Registers a silent per-user Scheduled Task (`KeaRcloneSync`) at logon via `run-hidden.vbs` (no console window flash, no administrator privileges required).
- **Idle-aware syncing**: Uses Windows `GetLastInputInfo` to start syncing only after the PC has been inactive for `idleMinutes` (default: 5 minutes).
- **Pause on user return**: Optionally stops an active sync immediately when mouse/keyboard input resumes (`stopOnActivity: true`) or when a schedule window ends (`stopOutsideWindow: true`), then resumes on the next idle period.
- **Overnight schedule support**:
  - **Monday, Wednesday, Saturday, Sunday**: `15:30 - 07:00`
  - **Tuesday, Thursday, Friday**: `15:30 - 18:00` and `21:00 - 07:00`
- **Auto-updates itself and `rclone`**:
  - Downloads official `rclone.exe` with SHA256 verification into a user-writable `bin\` folder and updates it periodically via `rclone selfupdate --stable`.
  - Updates the script via `git pull --ff-only` (when cloned with Git) or via GitHub API/raw files with PowerShell syntax validation (when downloaded as a ZIP), then restarts cleanly.
- **Safe for public repos**: User-specific `config.json`, `bin\`, `logs\`, and `state\` are gitignored and preserved across updates.
- **Missing-folder guard**: Skips any local folder that does not currently exist (such as an unmounted drive) so `rclone sync` never deletes remote files by mistake.

## Quick Start

1. **Clone into a permanent folder and run the installer**
   ```powershell
   New-Item -ItemType Directory -Path "$env:USERPROFILE\Apps" -Force | Out-Null
   Set-Location "$env:USERPROFILE\Apps"
   git clone https://github.com/arfoulidis/kea-rclone-script.git
   Set-Location .\kea-rclone-script
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```
   This installs into a user-writable folder outside OneDrive-synced locations, downloads `rclone.exe` into `.\bin\rclone.exe`, creates `config.json` from `config.example.json`, and registers the `KeaRcloneSync` Windows logon task pointing to this directory.

2. **Configure Google Drive in `rclone`**
   ```powershell
   .\bin\rclone.exe config
   ```
   Create a new remote named `gdrive` (or match `remoteName` in `config.json`) with storage type `drive` (Google Drive) and complete the OAuth browser login.

3. **Configure your folders**
   Edit `config.json`, list your local/remote folder pairs, and set `"enabled": true` on each folder you want synced:
   ```json
   "folders": [
     {
       "local": "C:\\Users\\YourUser\\Documents",
       "remote": "Backups/Documents",
       "enabled": true,
       "extraArgs": []
     }
   ]
   ```

   > **Note on `mode`**: The default mode is `"sync"`, which makes the Google Drive destination match the local folder (including deletions). Set `"mode": "copy"` if you only want to upload new/changed files without deleting anything on Google Drive.

4. **Start the background task**
   ```powershell
   Start-ScheduledTask -TaskName 'KeaRcloneSync'
   ```

## Useful Commands

Check current schedule window, idle time, and rclone status:
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-watcher.ps1 -CheckStatus
```

Run an immediate manual sync (ignores schedule and idle checks):
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-watcher.ps1 -ForceSync -Console
```

Trigger an immediate update check for both the script and `rclone`:
```powershell
powershell -ExecutionPolicy Bypass -File .\sync-watcher.ps1 -UpdateNow
```

Uninstall the Windows startup task and stop the watcher:
```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
```

Run automated tests:
```powershell
powershell -ExecutionPolicy Bypass -File .\tests\Core.Tests.ps1
```

## Configuration Reference (`config.json`)

| Key | Default | Description |
| --- | --- | --- |
| `remoteName` | `"gdrive"` | Name of the rclone remote from `rclone config`. |
| `rclonePath` | `""` | Optional explicit path to `rclone.exe`. Leave empty to use bundled `bin\rclone.exe`. |
| `rcloneConfigPath` | `""` | Optional explicit path to `rclone.conf`. Leave empty to use rclone's default config location. |
| `mode` | `"sync"` | Rclone command: `"sync"`, `"copy"`, or `"bisync"`. |
| `idleMinutes` | `5` | Minutes of keyboard/mouse inactivity required before starting a sync. |
| `pollSeconds` | `30` | How often the watcher checks schedule and idle status. |
| `minMinutesBetweenSyncs` | `30` | Minimum wait after a completed sync pass before syncing again. |
| `stopOnActivity` | `true` | Stop rclone immediately if user activity resumes during a sync. |
| `stopOutsideWindow` | `true` | Stop rclone immediately if the scheduled window closes during a sync. |
| `schedule` | *(see above)* | Per-day array of `{ "start": "HH:mm", "end": "HH:mm" }` 24-hour windows. Windows where `end < start` span overnight. |
| `folders` | `[]` | Array of `{ "local", "remote", "enabled", "extraArgs" }` folder sync rules. |
| `rcloneFlags` | *(see example)* | Global flags passed to every rclone invocation. |
| `autoUpdate.enabled` | `true` | Enable periodic auto-update checks. |
| `autoUpdate.updateScript` | `true` | Auto-update scripts from GitHub. |
| `autoUpdate.updateRclone` | `true` | Auto-update `rclone.exe` via `rclone selfupdate --stable`. |
| `autoUpdate.checkIntervalHours` | `24` | Hours between update checks. |
| `logging.maxLogDays` | `14` | Days to retain daily log files in `logs\`. |

## Logs

- Watcher activity: `logs\watcher-YYYY-MM-DD.log`
- Rclone transfer details: `logs\rclone-YYYY-MM-DD.log`
