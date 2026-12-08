# Kea Rclone Sync (Windows)

A lightweight Windows background watcher that automatically syncs a configurable list of local folders to Google Drive via `rclone` when the computer is idle during configured time windows. Supports automatic self-updating for both the script and `rclone`.

## Features

- **Starts with Windows**: Registers a silent per-user Scheduled Task (`KeaRcloneSync`) at logon via `run-hidden.vbs` (no console window flash, no administrator privileges required).
- **Easy folder manager GUI**: Opens a native Windows popup during install to pick folders to back up (auto-suggesting `Backups/<User>/<FolderName>`) and installs Start Menu + Desktop shortcuts (`Kea Rclone Sync - Manage Folders`) to add, edit, toggle, or remove folders anytime without editing JSON.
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

1. **One-step install (installs Git if missing, clones the repo, and opens the setup dialog)**
   ```powershell
   irm https://raw.githubusercontent.com/arfoulidis/kea-rclone-script/main/setup.ps1 | iex
   ```

   Or download and run `setup.ps1` directly:
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\setup.ps1
   ```

   **Manual install / update**
   ```powershell
   New-Item -ItemType Directory -Path "$env:USERPROFILE\Apps" -Force | Out-Null
   Set-Location "$env:USERPROFILE\Apps"
   git clone https://github.com/arfoulidis/kea-rclone-script.git
   Set-Location .\kea-rclone-script
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```

   **Update**
   ```powershell
   Set-Location "$env:USERPROFILE\Apps\kea-rclone-script"
   git pull --ff-only
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```

   This installs Git (if needed), downloads `rclone.exe` into `.\bin\rclone.exe`, creates `config.json`, registers the `KeaRcloneSync` Windows logon task, creates Start Menu and Desktop shortcuts, and opens the **Backup Folders** window.

2. **Connect Google Drive and choose your folders**
   - In the **Backup Folders** window, click **Configure Remote...** (or run `.\bin\rclone.exe config`) to create a Google Drive remote named `gdrive`.
   - Click **Add Folder...** to pick each local folder you want backed up. The destination defaults to `Backups/<User>/<FolderName>` and can be edited before adding.
   - Click **Save & Start Sync** to save `config.json` and start the background watcher immediately.

   > **Note on `mode`**: The default mode is `"sync"`, which makes the Google Drive destination match the local folder (including deletions). Set `"mode": "copy"` in `config.json` if you only want to upload new/changed files without deleting anything on Google Drive.

3. **Manage folders anytime**
   Open **Kea Rclone Sync - Manage Folders** from the Desktop or Start Menu (or run `.\manage-folders.ps1`) to add, edit, enable/disable, or remove folders. The running watcher picks up saved changes automatically on its next poll.

   *(For headless/scripted installs, run `.\install.ps1 -NoGui`.)*

## Useful Commands

Open the folder manager GUI:
```powershell
powershell -STA -ExecutionPolicy Bypass -File .\manage-folders.ps1
```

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
