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

# Office Configuration — Office Standard 2019 (Volume) via the Office Deployment Tool.
# Enabled by setting OFFICE_SETUP_URL in config.env (the gated deploy host, behind
# Cloudflare Access). If it is blank, Office falls back to winget.
$odtPath = Join-Path $PSScriptRoot "office-deployment-config.xml"

# Read a KEY="value" (or KEY=value) line from config.env, ignoring commented lines.
function Get-ConfigValue($file, $key) {
    if (-not $file) { return "" }
    $pattern = '^\s*' + [regex]::Escape($key) + '\s*=\s*"?([^"\r\n]*)"?'
    $m = Select-String -Path $file -Pattern $pattern | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value.Trim() }
    return ""
}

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

# 3. Configure Microsoft Office Standard 2019 (Volume) via the Office Deployment Tool.
#    The ODT (setup.exe) is fetched from the gated deploy host — OFFICE_SETUP_URL,
#    behind Cloudflare Access — authenticated with the same CF_ACCESS_* service token
#    the kit uses for the Fleet agent. No product key is committed: if OFFICE_PIDKEY is
#    set it is injected into a runtime copy of the ODT config for MAK activation;
#    otherwise activation relies on KMS (GVLK applied automatically).
$configEnv = @(".\config.env", "..\config.env", "$PSScriptRoot\..\config.env", "$PSScriptRoot\config.env") |
             Where-Object { Test-Path $_ } | Select-Object -First 1
$officeSetupUrl = Get-ConfigValue $configEnv "OFFICE_SETUP_URL"
$officePidKey   = Get-ConfigValue $configEnv "OFFICE_PIDKEY"
$cfId           = Get-ConfigValue $configEnv "CF_ACCESS_CLIENT_ID"
$cfSecret       = Get-ConfigValue $configEnv "CF_ACCESS_CLIENT_SECRET"

if ($officeSetupUrl -and (Test-Path $odtPath)) {
    Write-Host "Installing Microsoft Office Standard 2019 via ODT..." -ForegroundColor Yellow
    $odtDir = Join-Path $env:TEMP "vcsc-odt"
    New-Item -ItemType Directory -Force -Path $odtDir | Out-Null
    $odtExe = Join-Path $odtDir "officedeploymenttool.exe"

    # Fetch the ODT self-extractor from the gated deploy host. The CF Access service
    # token is sent only when both halves are configured.
    $headers = @{}
    if ($cfId -and $cfSecret) {
        $headers["CF-Access-Client-Id"]     = $cfId
        $headers["CF-Access-Client-Secret"] = $cfSecret
    }
    try {
        Invoke-WebRequest -Uri $officeSetupUrl -Headers $headers -OutFile $odtExe -UseBasicParsing -TimeoutSec 180
    } catch {
        Write-Host "Failed to download the Office Deployment Tool from the deploy host: $_" -ForegroundColor Red
        $odtExe = $null
    }

    if ($odtExe -and (Test-Path $odtExe)) {
        # Extract setup.exe from the self-extracting ODT.
        Start-Process -FilePath $odtExe -ArgumentList "/quiet", "/extract:$odtDir" -Wait
        $setupExe = Join-Path $odtDir "setup.exe"
        if (Test-Path $setupExe) {
            $configToUse = $odtPath
            $runtimeCopy = $null
            if ($officePidKey) {
                # Inject the MAK key into a runtime copy — never written back to the repo file.
                [xml]$odt = Get-Content $odtPath
                $odt.Configuration.Add.Product.SetAttribute("PIDKEY", $officePidKey)
                $runtimeCopy = Join-Path $odtDir "odt-runtime.xml"
                $odt.Save($runtimeCopy)
                $configToUse = $runtimeCopy
                Write-Host "Injected volume product key for MAK activation." -ForegroundColor Gray
            } else {
                Write-Host "No OFFICE_PIDKEY set - relying on KMS (GVLK)." -ForegroundColor Gray
            }
            & $setupExe /configure $configToUse
            if ($runtimeCopy -and (Test-Path $runtimeCopy)) { Remove-Item $runtimeCopy -Force }
        } else {
            Write-Host "Could not extract setup.exe from the ODT. Skipping Office installation." -ForegroundColor Red
        }
    }
} else {
    if (-not $officeSetupUrl) {
        Write-Host "OFFICE_SETUP_URL not set in config.env - installing Microsoft Office via Winget (Fallback)..." -ForegroundColor Yellow
    } else {
        Write-Host "ODT config not found next to this script - installing Microsoft Office via Winget (Fallback)..." -ForegroundColor Yellow
    }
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