[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:USERPROFILE 'Apps\kea-rclone-script'),
    [string]$RepoUrl = 'https://github.com/arfoulidis/kea-rclone-script.git',
    [string]$Branch = 'main',
    [switch]$SkipGitInstall,
    [switch]$NoGui
)

& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    function Initialize-Tls12 {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        } catch {
            # Ignore on runtimes where TLS is managed automatically
        }
    }

    function Update-SessionPath {
        $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $combined = @()
        foreach ($segment in @($machinePath, $userPath, $env:Path)) {
            if ([string]::IsNullOrWhiteSpace($segment)) { continue }
            foreach ($entry in ($segment -split ';')) {
                $trimmed = $entry.Trim()
                if (-not [string]::IsNullOrWhiteSpace($trimmed) -and ($combined -notcontains $trimmed)) {
                    $combined += $trimmed
                }
            }
        }
        $env:Path = $combined -join ';'
    }

    function Resolve-GitExe {
        $cmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source) -and (Test-Path -LiteralPath $cmd.Source)) {
            return $cmd.Source
        }

        $candidates = @()
        $progFiles = [Environment]::GetEnvironmentVariable('ProgramFiles')
        $progFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
        $localAppData = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')

        if (-not [string]::IsNullOrWhiteSpace($progFiles)) {
            $candidates += (Join-Path $progFiles 'Git\cmd\git.exe')
        }
        if (-not [string]::IsNullOrWhiteSpace($progFilesX86)) {
            $candidates += (Join-Path $progFilesX86 'Git\cmd\git.exe')
        }
        if (-not [string]::IsNullOrWhiteSpace($localAppData)) {
            $candidates += (Join-Path $localAppData 'Programs\Git\cmd\git.exe')
        }

        foreach ($candidate in $candidates) {
            if (Test-Path -LiteralPath $candidate) {
                $gitDir = Split-Path -Path $candidate -Parent
                if (($env:Path -split ';') -notcontains $gitDir) {
                    $env:Path = "$gitDir;$env:Path"
                }
                return $candidate
            }
        }

        return $null
    }

    function Get-GitInstallerArchPattern {
        $arch = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITEW6432')
        if ([string]::IsNullOrWhiteSpace($arch)) {
            $arch = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE')
        }
        if ([string]::IsNullOrWhiteSpace($arch)) {
            $arch = 'AMD64'
        }

        switch ($arch.ToUpperInvariant()) {
            'ARM64' { return '^Git-[0-9.]+-arm64\.exe$' }
            'X86'   { return '^Git-[0-9.]+-32-bit\.exe$' }
            default { return '^Git-[0-9.]+-64-bit\.exe$' }
        }
    }

    function Install-GitForWindows {
        # 1. Prefer winget when available
        $winget = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $winget) {
            Write-Host 'Installing Git via winget...'
            try {
                & $winget.Source install --id Git.Git -e --source winget --accept-package-agreements --accept-source-agreements --silent | Out-Host
                if ($LASTEXITCODE -eq 0) {
                    Update-SessionPath
                    $resolved = Resolve-GitExe
                    if ($null -ne $resolved) {
                        return $resolved
                    }
                } else {
                    Write-Warning "winget exited with code $LASTEXITCODE; falling back to Git for Windows installer."
                }
            } catch {
                Write-Warning "winget install failed ($($_.Exception.Message)); falling back to Git for Windows installer."
            }
        }

        # 2. Fallback: download official Git for Windows installer from GitHub Releases
        Initialize-Tls12
        $headers = @{ 'User-Agent' = 'kea-rclone-script-setup' }
        Write-Host 'Fetching latest Git for Windows release...'
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -Headers $headers -UseBasicParsing

        $pattern = Get-GitInstallerArchPattern
        $asset = @($release.assets) | Where-Object { $_.name -match $pattern } | Select-Object -First 1
        if ($null -eq $asset -or [string]::IsNullOrWhiteSpace($asset.browser_download_url)) {
            throw "Could not find a Git for Windows installer matching '$pattern'."
        }

        $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("kea-git-setup-" + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

        try {
            $installerPath = Join-Path $tempDir $asset.name
            Write-Host "Downloading $($asset.name)..."
            Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $installerPath -Headers $headers -UseBasicParsing

            if (-not [string]::IsNullOrWhiteSpace($release.body)) {
                $hashRegex = '(?im)\|\s*' + [regex]::Escape($asset.name) + '\s*\|\s*([0-9a-f]{64})\s*\|'
                $hashMatch = [regex]::Match([string]$release.body, $hashRegex)
                if ($hashMatch.Success) {
                    $expectedHash = $hashMatch.Groups[1].Value.ToLowerInvariant()
                    $actualHash = (Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($actualHash -ne $expectedHash) {
                        throw "SHA256 mismatch for $($asset.name) (expected $expectedHash, got $actualHash)."
                    }
                    Write-Host 'Verified Git installer SHA256 checksum.'
                }
            }

            Write-Host 'Running Git for Windows installer...'
            $proc = Start-Process -FilePath $installerPath -ArgumentList @(
                '/VERYSILENT',
                '/NORESTART',
                '/NOCANCEL',
                '/SP-',
                '/CLOSEAPPLICATIONS',
                '/RESTARTAPPLICATIONS'
            ) -Wait -PassThru

            if ($proc.ExitCode -ne 0) {
                throw "Git installer exited with code $($proc.ExitCode)."
            }
        } finally {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        Update-SessionPath
        $resolvedAfter = Resolve-GitExe
        if ($null -eq $resolvedAfter) {
            throw 'Git installation completed, but git.exe could not be located. Restart PowerShell and run setup.ps1 again.'
        }
        return $resolvedAfter
    }

    # Step 1: Ensure Git is installed
    $gitExe = Resolve-GitExe
    if ($null -eq $gitExe) {
        if ($SkipGitInstall) {
            throw 'Git is not installed and -SkipGitInstall was specified.'
        }
        $gitExe = Install-GitForWindows
    }
    $gitVersion = (& $gitExe --version 2>&1 | Select-Object -First 1)
    Write-Host "Using Git: $gitVersion ($gitExe)"

    # Step 2: Clone or update repository
    $gitDir = Join-Path $InstallDir '.git'
    if (Test-Path -LiteralPath $gitDir) {
        Write-Host "Updating existing installation in $InstallDir..."
        $dirty = & $gitExe -C $InstallDir status --porcelain --untracked-files=no 2>$null
        if ($dirty) {
            Write-Warning 'Local changes detected in repository; skipping git pull.'
        } else {
            & $gitExe -C $InstallDir pull --ff-only origin $Branch
            if ($LASTEXITCODE -ne 0) {
                Write-Warning "git pull exited with code $LASTEXITCODE; continuing with existing files."
            }
        }
    } elseif (Test-Path -LiteralPath $InstallDir) {
        $existingItems = @(Get-ChildItem -LiteralPath $InstallDir -Force)
        if ($existingItems.Count -gt 0) {
            throw "Install directory '$InstallDir' already exists and is not an empty folder or a Git repository. Remove it or pass -InstallDir with a different path."
        }
        Write-Host "Cloning $RepoUrl into $InstallDir..."
        & $gitExe clone --branch $Branch $RepoUrl $InstallDir
        if ($LASTEXITCODE -ne 0) {
            throw "git clone failed with exit code $LASTEXITCODE."
        }
    } else {
        $parentDir = Split-Path -Path $InstallDir -Parent
        if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        Write-Host "Cloning $RepoUrl into $InstallDir..."
        & $gitExe clone --branch $Branch $RepoUrl $InstallDir
        if ($LASTEXITCODE -ne 0) {
            throw "git clone failed with exit code $LASTEXITCODE."
        }
    }

    # Step 3: Run installer (installs rclone, registers task & shortcuts, and opens backup setup dialog)
    $installScript = Join-Path $InstallDir 'install.ps1'
    if (-not (Test-Path -LiteralPath $installScript)) {
        throw "Installer script not found: $installScript"
    }

    Write-Host "Running installer: $installScript"
    $installArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installScript)
    if ($NoGui) {
        $installArgs += '-NoGui'
    }

    & powershell.exe @installArgs
    if ($LASTEXITCODE -ne 0) {
        throw "install.ps1 failed with exit code $LASTEXITCODE."
    }
}
