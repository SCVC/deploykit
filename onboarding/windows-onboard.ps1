# VCSC Windows 11 Onboarding Script
# Run as Administrator

# Check for Admin privileges
if (-NOT ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    Write-Warning "You usually do not have Administrator rights. Please re-run as Administrator."
    # Note: Winget can install some apps as user, but system configs need admin.
}

# Configuration
$softwareList = @(
    "Google.Chrome",
    "Microsoft.VisualStudioCode",
    "Microsoft.Teams",
    "Slack.Slack",
    "Zoom.Zoom",
    "Bitwarden.Bitwarden",
    "7zip.7zip",
    "Notepad++.Notepad++",
    "Git.Git"
)

# Office Configuration (Optional - requires setup files)
$useOfficeODT = $false # Set to $true if you deploy ODT XML
$odtPath = ".\office-deployment-config.xml"

Write-Host "Starting VCSC Windows Onboarding..." -ForegroundColor Cyan

# 1. Update Winget (Implicitly happens on first use)
Write-Host "Checking Winget availability..." -ForegroundColor Yellow
try {
    winget --version
} catch {
    Write-Host "Winget not found. Please install App Installer from Microsoft Store." -ForegroundColor Red
    exit
}

# 2. Install Software via Winget
Write-Host "Installing software via Winget..." -ForegroundColor Yellow
foreach ($app in $softwareList) {
    Write-Host "Installing $app..." -ForegroundColor Gray
    winget install --id $app --accept-package-agreements --accept-source-agreements -e
}

# 3. Configure Microsoft Office via ODT (Office Standard 2019 Volume).
#    The product key is NEVER committed. If OFFICE_PIDKEY is set in config.env it is
#    injected into a runtime copy of the ODT config for MAK activation; otherwise the
#    build relies on KMS (GVLK applied automatically).
if ($useOfficeODT -and (Test-Path $odtPath)) {
    Write-Host "Installing Microsoft Office via ODT..." -ForegroundColor Yellow
    # Assumes setup.exe (Office Deployment Tool) is in the same directory.
    # https://www.microsoft.com/en-us/download/details.aspx?id=49117
    if (Test-Path ".\setup.exe") {
        # Read OFFICE_PIDKEY from config.env (repo root or beside this script), if present.
        $officePidKey = ""
        $configEnv = @(".\config.env", "..\config.env", "$PSScriptRoot\..\config.env") |
                     Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($configEnv) {
            $m = Select-String -Path $configEnv -Pattern '^\s*OFFICE_PIDKEY\s*=\s*"?([^"\r\n]*)"?' |
                 Select-Object -First 1
            if ($m) { $officePidKey = $m.Matches[0].Groups[1].Value.Trim() }
        }

        $configToUse = $odtPath
        $runtimeCopy = $null
        if ($officePidKey) {
            # Inject the MAK key into a runtime copy — never written back to the repo file.
            [xml]$odt = Get-Content $odtPath
            $odt.Configuration.Add.Product.SetAttribute("PIDKEY", $officePidKey)
            $runtimeCopy = Join-Path $env:TEMP "odt-runtime.xml"
            $odt.Save($runtimeCopy)
            $configToUse = $runtimeCopy
            Write-Host "Injected volume product key for MAK activation." -ForegroundColor Gray
        } else {
            Write-Host "No OFFICE_PIDKEY set - relying on KMS (GVLK)." -ForegroundColor Gray
        }

        .\setup.exe /configure $configToUse

        if ($runtimeCopy -and (Test-Path $runtimeCopy)) { Remove-Item $runtimeCopy -Force }
    } else {
        Write-Host "setup.exe not found. Skipping Office installation." -ForegroundColor Red
        Write-Host "Download the Office Deployment Tool: https://www.microsoft.com/en-us/download/details.aspx?id=49117" -ForegroundColor Red
    }
} else {
    Write-Host "Trying to install Microsoft Office via Winget (Fallback)..." -ForegroundColor Yellow
    # Note: Click-to-Run via Winget often requires license activation later
    winget install --id "Microsoft.Office" --accept-package-agreements --accept-source-agreements -e
}

# 4. Windows Configuration
Write-Host "Applying system configurations..." -ForegroundColor Yellow

# Example: Disable Consumer Experience (Start Menu suggestions)
$regPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent"
if (-not (Test-Path $regPath)) {
    New-Item -Path $regPath -Force | Out-Null
}
Set-ItemProperty -Path $regPath -Name "DisableWindowsConsumerFeatures" -Value 1 -Type DWord

# Example: Show File Extensions
Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" -Name "HideFileExt" -Value 0

Write-Host "Onboarding complete. Please reboot if Office was installed." -ForegroundColor Green