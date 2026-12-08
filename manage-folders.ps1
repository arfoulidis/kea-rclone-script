[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$FromInstaller
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure STA apartment state for WinForms FolderBrowserDialog
if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    $relaunchArgs = @('-STA', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
        $relaunchArgs += @('-ConfigPath', $ConfigPath)
    }
    if ($FromInstaller) {
        $relaunchArgs += '-FromInstaller'
    }
    $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $relaunchArgs -Wait -PassThru
    exit $proc.ExitCode
}

$RootDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $RootDir 'config.json'
}

. (Join-Path $RootDir 'lib\Core.ps1')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    $examplePath = Join-Path $RootDir 'config.example.json'
    if (Test-Path -LiteralPath $examplePath) {
        Copy-Item -LiteralPath $examplePath -Destination $ConfigPath
    } else {
        [System.Windows.Forms.MessageBox]::Show(
            "Configuration file not found:`n$ConfigPath",
            'Kea Rclone Sync',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        exit 1
    }
}

try {
    $config = Get-AppConfig -ConfigPath $ConfigPath
} catch {
    [System.Windows.Forms.MessageBox]::Show(
        "Could not load config.json:`n$($_.Exception.Message)",
        'Kea Rclone Sync',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
}

$rcloneExe = Resolve-RclonePath -RootDir $RootDir -ConfiguredPath $config.rclonePath

function Show-UiException {
    param(
        [Parameter(Mandatory = $true)]
        $ErrorRecord,

        [string]$Action = 'perform this action'
    )

    $line = if ($null -ne $ErrorRecord.InvocationInfo) { $ErrorRecord.InvocationInfo.ScriptLineNumber } else { '?' }
    $msg = "Failed to ${Action} (line ${line}):`n$($ErrorRecord.Exception.Message)"
    if (-not [string]::IsNullOrWhiteSpace($ErrorRecord.ScriptStackTrace)) {
        $msg += "`n`n$($ErrorRecord.ScriptStackTrace)"
    }
    [System.Windows.Forms.MessageBox]::Show(
        $msg,
        'Kea Rclone Sync - Error',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
}

function Show-LocalFolderPicker {
    param(
        [string]$InitialPath = '',
        [string]$Description = 'Select a local folder to back up to Google Drive'
    )

    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = $Description
    $dialog.ShowNewFolderButton = $true
    if (-not [string]::IsNullOrWhiteSpace($InitialPath) -and (Test-Path -LiteralPath $InitialPath -PathType Container)) {
        $dialog.SelectedPath = $InitialPath
    }

    try {
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
            return $dialog.SelectedPath
        }
        return $null
    } finally {
        $dialog.Dispose()
    }
}

function Show-FolderEditDialog {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [string]$RemoteName,

        [System.Windows.Forms.IWin32Window]$Owner = $null,
        [string]$LocalPath = '',
        [string]$RemotePath = '',
        [bool]$Enabled = $true,
        [object[]]$ExtraArgs = @(),
        [string[]]$ExistingLocalPaths = @()
    )

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.Size = New-Object System.Drawing.Size(560, 255)
    $dlg.MinimumSize = New-Object System.Drawing.Size(480, 255)
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    $lblLocal = New-Object System.Windows.Forms.Label
    $lblLocal.Text = 'Local folder:'
    $lblLocal.Location = New-Object System.Drawing.Point(16, 18)
    $lblLocal.AutoSize = $true
    $dlg.Controls.Add($lblLocal)

    $txtLocal = New-Object System.Windows.Forms.TextBox
    $txtLocal.Location = New-Object System.Drawing.Point(16, 38)
    $txtLocal.Size = New-Object System.Drawing.Size(422, 24)
    $txtLocal.Text = $LocalPath
    $dlg.Controls.Add($txtLocal)

    $btnBrowse = New-Object System.Windows.Forms.Button
    $btnBrowse.Text = 'Browse...'
    $btnBrowse.Location = New-Object System.Drawing.Point(446, 36)
    $btnBrowse.Size = New-Object System.Drawing.Size(84, 27)
    $dlg.Controls.Add($btnBrowse)

    $lblRemote = New-Object System.Windows.Forms.Label
    $lblRemote.Text = 'Google Drive folder path:'
    $lblRemote.Location = New-Object System.Drawing.Point(16, 76)
    $lblRemote.AutoSize = $true
    $dlg.Controls.Add($lblRemote)

    $txtRemote = New-Object System.Windows.Forms.TextBox
    $txtRemote.Location = New-Object System.Drawing.Point(16, 96)
    $txtRemote.Size = New-Object System.Drawing.Size(514, 24)
    $txtRemote.Text = $RemotePath
    $dlg.Controls.Add($txtRemote)

    $lblPreview = New-Object System.Windows.Forms.Label
    $lblPreview.Location = New-Object System.Drawing.Point(16, 124)
    $lblPreview.Size = New-Object System.Drawing.Size(514, 20)
    $lblPreview.ForeColor = [System.Drawing.SystemColors]::GrayText
    $dlg.Controls.Add($lblPreview)

    $chkEnabled = New-Object System.Windows.Forms.CheckBox
    $chkEnabled.Text = 'Enabled (include in automatic sync)'
    $chkEnabled.Location = New-Object System.Drawing.Point(16, 150)
    $chkEnabled.AutoSize = $true
    $chkEnabled.Checked = $Enabled
    $dlg.Controls.Add($chkEnabled)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'OK'
    $btnOk.Location = New-Object System.Drawing.Point(362, 180)
    $btnOk.Size = New-Object System.Drawing.Size(80, 28)
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Location = New-Object System.Drawing.Point(450, 180)
    $btnCancel.Size = New-Object System.Drawing.Size(80, 28)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnCancel)

    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    $state = [PSCustomObject]@{
        LastAutoRemote = if (-not [string]::IsNullOrWhiteSpace($LocalPath)) { Get-DefaultRemoteFolderPath -LocalPath $LocalPath } else { '' }
        Result         = $null
    }

    $updatePreview = {
        $cleanRemote = ([string]$txtRemote.Text).Trim().TrimStart('/')
        $prefix = "${RemoteName}:"
        if ($cleanRemote.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $cleanRemote = $cleanRemote.Substring($prefix.Length).TrimStart('/')
        }
        $lblPreview.Text = "Destination: ${RemoteName}:$cleanRemote"
    }

    & $updatePreview
    $txtRemote.Add_TextChanged($updatePreview)

    $btnBrowse.Add_Click({
        try {
            $picked = Show-LocalFolderPicker -InitialPath ([string]$txtLocal.Text).Trim()
            if ($picked) {
                $oldAuto = $state.LastAutoRemote
                $newAuto = Get-DefaultRemoteFolderPath -LocalPath $picked
                $txtLocal.Text = $picked
                if ([string]::IsNullOrWhiteSpace($txtRemote.Text) -or ([string]$txtRemote.Text).Trim() -ieq $oldAuto) {
                    $txtRemote.Text = $newAuto
                }
                $state.LastAutoRemote = $newAuto
            }
        } catch {
            Show-UiException -ErrorRecord $_ -Action 'browse for folder'
        }
    })

    $btnOk.Add_Click({
        try {
            $localVal = ([string]$txtLocal.Text).Trim()
            $remoteVal = ([string]$txtRemote.Text).Trim().TrimStart('/')
            $prefix = "${RemoteName}:"
            if ($remoteVal.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $remoteVal = $remoteVal.Substring($prefix.Length).TrimStart('/')
            }

            if ([string]::IsNullOrWhiteSpace($localVal)) {
                [System.Windows.Forms.MessageBox]::Show(
                    'Please select or enter a local folder path.',
                    'Missing Local Folder',
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                ) | Out-Null
                return
            }

            if ([string]::IsNullOrWhiteSpace($remoteVal)) {
                [System.Windows.Forms.MessageBox]::Show(
                    'Please enter a Google Drive destination path (for example: Backups/User/Documents).',
                    'Missing Google Drive Path',
                    [System.Windows.Forms.MessageBoxButtons]::OK,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                ) | Out-Null
                return
            }

            $normalizedLocal = $localVal.TrimEnd('\', '/')
            foreach ($existing in @($ExistingLocalPaths)) {
                if ($null -eq $existing) { continue }
                if (([string]$existing).TrimEnd('\', '/') -ieq $normalizedLocal) {
                    [System.Windows.Forms.MessageBox]::Show(
                        "This local folder is already in the list:`n$localVal",
                        'Duplicate Folder',
                        [System.Windows.Forms.MessageBoxButtons]::OK,
                        [System.Windows.Forms.MessageBoxIcon]::Warning
                    ) | Out-Null
                    return
                }
            }

            if (-not (Test-Path -LiteralPath $localVal -PathType Container)) {
                $ans = [System.Windows.Forms.MessageBox]::Show(
                    "Local folder does not currently exist:`n$localVal`n`nAdd it anyway? (The watcher will skip it until it exists.)",
                    'Folder Not Found',
                    [System.Windows.Forms.MessageBoxButtons]::YesNo,
                    [System.Windows.Forms.MessageBoxIcon]::Warning
                )
                if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
                    return
                }
            }

            $state.Result = [PSCustomObject]@{
                local     = $localVal
                remote    = $remoteVal
                enabled   = [bool]$chkEnabled.Checked
                extraArgs = [object[]]@($ExtraArgs)
            }
            $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dlg.Close()
        } catch {
            Show-UiException -ErrorRecord $_ -Action 'save folder entry'
        }
    })

    try {
        $res = if ($null -ne $Owner) { $dlg.ShowDialog($Owner) } else { $dlg.ShowDialog() }
        if ($res -eq [System.Windows.Forms.DialogResult]::OK) {
            return $state.Result
        }
        return $null
    } finally {
        $dlg.Dispose()
    }
}

# Build initial folder list (omit unedited template placeholder if it is the only entry)
$initialFolders = @()
$configuredFolders = @($config.folders)
if ($configuredFolders.Count -eq 1 -and (Test-IsPlaceholderFolder -Folder $configuredFolders[0])) {
    $initialFolders = @()
} else {
    foreach ($f in $configuredFolders) {
        if ($null -eq $f) { continue }
        $initialFolders += [PSCustomObject]@{
            local     = ([string](Get-ConfigValue -Object $f -PropertyName 'local' -Default '')).Trim()
            remote    = ([string](Get-ConfigValue -Object $f -PropertyName 'remote' -Default '')).Trim().TrimStart('/')
            enabled   = [bool](Get-ConfigValue -Object $f -PropertyName 'enabled' -Default $true)
            extraArgs = [object[]]@(Get-ConfigValue -Object $f -PropertyName 'extraArgs' -Default @())
        }
    }
}

# Main Window
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Kea Rclone Sync - Backup Folders'
$form.Size = New-Object System.Drawing.Size(760, 470)
$form.MinimumSize = New-Object System.Drawing.Size(640, 380)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

# Top bar: instructions + remote status
$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = 'Choose which local folders to back up to Google Drive when your PC is idle.'
$lblTitle.Location = New-Object System.Drawing.Point(16, 14)
$lblTitle.Size = New-Object System.Drawing.Size(540, 20)
$lblTitle.Anchor = 'Top, Left, Right'
$form.Controls.Add($lblTitle)

$lblRemoteStatus = New-Object System.Windows.Forms.Label
$lblRemoteStatus.Location = New-Object System.Drawing.Point(16, 38)
$lblRemoteStatus.Size = New-Object System.Drawing.Size(520, 20)
$lblRemoteStatus.Anchor = 'Top, Left, Right'
$form.Controls.Add($lblRemoteStatus)

$btnConfigRemote = New-Object System.Windows.Forms.Button
$btnConfigRemote.Text = 'Configure Remote...'
$btnConfigRemote.Location = New-Object System.Drawing.Point(592, 18)
$btnConfigRemote.Size = New-Object System.Drawing.Size(136, 30)
$btnConfigRemote.Anchor = 'Top, Right'
$form.Controls.Add($btnConfigRemote)

# Folder ListView
$listView = New-Object System.Windows.Forms.ListView
$listView.Location = New-Object System.Drawing.Point(16, 68)
$listView.Size = New-Object System.Drawing.Size(596, 290)
$listView.Anchor = 'Top, Bottom, Left, Right'
$listView.View = [System.Windows.Forms.View]::Details
$listView.CheckBoxes = $true
$listView.FullRowSelect = $true
$listView.GridLines = $true
$listView.HideSelection = $false
$listView.MultiSelect = $false
[void]$listView.Columns.Add('Sync', 52)
[void]$listView.Columns.Add('Local Folder', 278)
[void]$listView.Columns.Add("Google Drive Path ($($config.remoteName):)", 258)
$form.Controls.Add($listView)

# Action buttons on right side
$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = 'Add Folder...'
$btnAdd.Location = New-Object System.Drawing.Point(624, 68)
$btnAdd.Size = New-Object System.Drawing.Size(104, 32)
$btnAdd.Anchor = 'Top, Right'
$form.Controls.Add($btnAdd)

$btnEdit = New-Object System.Windows.Forms.Button
$btnEdit.Text = 'Edit...'
$btnEdit.Location = New-Object System.Drawing.Point(624, 108)
$btnEdit.Size = New-Object System.Drawing.Size(104, 30)
$btnEdit.Anchor = 'Top, Right'
$btnEdit.Enabled = $false
$form.Controls.Add($btnEdit)

$btnRemove = New-Object System.Windows.Forms.Button
$btnRemove.Text = 'Remove'
$btnRemove.Location = New-Object System.Drawing.Point(624, 146)
$btnRemove.Size = New-Object System.Drawing.Size(104, 30)
$btnRemove.Anchor = 'Top, Right'
$btnRemove.Enabled = $false
$form.Controls.Add($btnRemove)

# Bottom bar
$lblFooter = New-Object System.Windows.Forms.Label
$lblFooter.Text = if ($FromInstaller) {
    'Click Save && Start Sync to save your folders and start the background watcher.'
} else {
    'Changes are applied automatically on the next watcher check.'
}
$lblFooter.Location = New-Object System.Drawing.Point(16, 376)
$lblFooter.Size = New-Object System.Drawing.Size(440, 24)
$lblFooter.Anchor = 'Bottom, Left, Right'
$lblFooter.ForeColor = [System.Drawing.SystemColors]::GrayText
$form.Controls.Add($lblFooter)

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = if ($FromInstaller) { 'Save && Start Sync' } else { 'OK' }
$btnSave.Location = New-Object System.Drawing.Point(494, 370)
$btnSave.Size = New-Object System.Drawing.Size(140, 32)
$btnSave.Anchor = 'Bottom, Right'
$form.Controls.Add($btnSave)

$btnCancel = New-Object System.Windows.Forms.Button
$btnCancel.Text = 'Cancel'
$btnCancel.Location = New-Object System.Drawing.Point(642, 370)
$btnCancel.Size = New-Object System.Drawing.Size(86, 32)
$btnCancel.Anchor = 'Bottom, Right'
$btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
$form.Controls.Add($btnCancel)

$form.AcceptButton = $btnSave
$form.CancelButton = $btnCancel

$refreshRemoteStatus = {
    $configured = Test-RcloneRemoteConfigured -RcloneExe $rcloneExe -RemoteName $config.remoteName -RcloneConfigPath $config.rcloneConfigPath
    if ($configured) {
        $lblRemoteStatus.Text = "Remote '$($config.remoteName):' is configured (mode: $($config.mode))."
        $lblRemoteStatus.ForeColor = [System.Drawing.Color]::DarkGreen
    } else {
        $lblRemoteStatus.Text = "Remote '$($config.remoteName):' is not configured yet. Click 'Configure Remote...' to connect Google Drive."
        $lblRemoteStatus.ForeColor = [System.Drawing.Color]::DarkOrange
    }
}

$addListViewRow = {
    param($folderObj)
    $item = New-Object System.Windows.Forms.ListViewItem('')
    $item.Checked = [bool]$folderObj.enabled
    [void]$item.SubItems.Add([string]$folderObj.local)
    [void]$item.SubItems.Add([string]$folderObj.remote)
    $item.Tag = $folderObj
    [void]$listView.Items.Add($item)
}

$updateSelectionButtons = {
    $hasSelection = ($listView.SelectedItems.Count -gt 0)
    $btnEdit.Enabled = $hasSelection
    $btnRemove.Enabled = $hasSelection
}

$getExistingLocalPaths = {
    param($excludeItem)
    $paths = @()
    foreach ($it in $listView.Items) {
        if ($null -ne $excludeItem -and [object]::ReferenceEquals($it, $excludeItem)) {
            continue
        }
        if ($null -ne $it.Tag -and $null -ne $it.Tag.local) {
            $paths += [string]$it.Tag.local
        }
    }
    return $paths
}

$editSelectedItem = {
    try {
        if ($listView.SelectedItems.Count -eq 0) {
            return
        }
        $item = $listView.SelectedItems[0]
        $folderObj = $item.Tag
        $others = & $getExistingLocalPaths $item
        $updated = Show-FolderEditDialog `
            -Title 'Edit Backup Folder' `
            -RemoteName $config.remoteName `
            -Owner $form `
            -LocalPath $folderObj.local `
            -RemotePath $folderObj.remote `
            -Enabled ([bool]$item.Checked) `
            -ExtraArgs $folderObj.extraArgs `
            -ExistingLocalPaths $others

        if ($null -ne $updated) {
            $item.Tag = $updated
            $item.Checked = [bool]$updated.enabled
            $item.SubItems[1].Text = $updated.local
            $item.SubItems[2].Text = $updated.remote
        }
    } catch {
        Show-UiException -ErrorRecord $_ -Action 'edit folder'
    }
}

# Populate initial list
foreach ($folder in $initialFolders) {
    & $addListViewRow $folder
}
& $refreshRemoteStatus

$suppressCheck = [PSCustomObject]@{ Value = $false }
$listView.Add_MouseDown({
    param($sender, $e)
    if ($e.Clicks -gt 1) {
        $suppressCheck.Value = $true
    }
})
$listView.Add_ItemCheck({
    param($sender, $e)
    if ($suppressCheck.Value) {
        $e.NewValue = $e.CurrentValue
        $suppressCheck.Value = $false
    }
})
$listView.Add_SelectedIndexChanged($updateSelectionButtons)
$listView.Add_ItemChecked({
    param($sender, $e)
    if ($null -ne $e.Item -and $null -ne $e.Item.Tag) {
        $e.Item.Tag.enabled = [bool]$e.Item.Checked
    }
})
$listView.Add_DoubleClick($editSelectedItem)

$btnConfigRemote.Add_Click({
    try {
        if ([string]::IsNullOrWhiteSpace($rcloneExe) -or -not (Test-Path -LiteralPath $rcloneExe)) {
            [System.Windows.Forms.MessageBox]::Show(
                'rclone.exe was not found. Run install.ps1 first to download rclone.',
                'rclone Not Found',
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning
            ) | Out-Null
            return
        }

        $rcloneArgs = @('config')
        if (-not [string]::IsNullOrWhiteSpace($config.rcloneConfigPath)) {
            $rcloneArgs += @('--config', $config.rcloneConfigPath)
        }

        Start-Process -FilePath $rcloneExe -ArgumentList $rcloneArgs -Wait
        & $refreshRemoteStatus
    } catch {
        Show-UiException -ErrorRecord $_ -Action 'configure rclone remote'
    }
})

$btnAdd.Add_Click({
    try {
        $picked = Show-LocalFolderPicker
        if (-not $picked) {
            return
        }

        $defaultRemote = Get-DefaultRemoteFolderPath -LocalPath $picked
        $others = & $getExistingLocalPaths $null
        $added = Show-FolderEditDialog `
            -Title 'Add Backup Folder' `
            -RemoteName $config.remoteName `
            -Owner $form `
            -LocalPath $picked `
            -RemotePath $defaultRemote `
            -Enabled $true `
            -ExistingLocalPaths $others

        if ($null -ne $added) {
            & $addListViewRow $added
        }
    } catch {
        Show-UiException -ErrorRecord $_ -Action 'add backup folder'
    }
})

$btnEdit.Add_Click($editSelectedItem)

$btnRemove.Add_Click({
    try {
        if ($listView.SelectedItems.Count -eq 0) {
            return
        }
        $item = $listView.SelectedItems[0]
        $listView.Items.Remove($item)
        & $updateSelectionButtons
    } catch {
        Show-UiException -ErrorRecord $_ -Action 'remove folder'
    }
})

$btnSave.Add_Click({
    try {
        $foldersToSave = @()
        $enabledCount = 0
        foreach ($item in $listView.Items) {
            $f = $item.Tag
            if ($null -eq $f) { continue }
            $f.enabled = [bool]$item.Checked
            if ($f.enabled) {
                $enabledCount++
            }
            $foldersToSave += $f
        }

        if ($enabledCount -eq 0) {
            $ans = [System.Windows.Forms.MessageBox]::Show(
                'No enabled backup folders are configured. Save anyway?',
                'No Folders Enabled',
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question
            )
            if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) {
                return
            }
        }

        Save-AppConfigFolders -ConfigPath $ConfigPath -Folders $foldersToSave
        $form.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $form.Close()
    } catch {
        Show-UiException -ErrorRecord $_ -Action 'save config.json'
    }
})

$dialogResult = $form.ShowDialog()
$form.Dispose()

if ($dialogResult -eq [System.Windows.Forms.DialogResult]::OK) {
    exit 0
}
exit 2
