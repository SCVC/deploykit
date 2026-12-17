# ============================================================
# Staff Windows setup - RustDesk / Wazuh / FleetDM / Chrome CBCM
#
#   Set-ExecutionPolicy -Scope Process Bypass -Force
#   .\setup.ps1                 # interactive menu (pick steps)
#   .\setup.ps1 -Auto           # hands-off: install what's missing, reconcile the rest
#
# -Auto installs every component that should be on a staff machine and is not,
# then heals (reconciles to config.env) the ones already there - no menu, no
# prompts. It reads what it needs from config.env:
#   WAZUH_MANAGER, WAZUH_AGENT_NAME (default: PC name), WAZUH_ENROLL_PASSWORD,
#   CHROME_ORG (CC|VC, picks the Chrome CBCM token), plus the usual RUSTDESK_*/FLEET_*.
#   SNIPE_URL + SNIPE_API_TOKEN (pull this machine's Name tag from Snipe-IT by
#   serial, or auto-register it) - the adopted name drives the Wazuh agent name
#   and, when SNIPE_RENAME_COMPUTER=1, the Windows computer name.
# Anything a step needs but can't find is WARN-skipped, never prompted for, so
# the run never blocks. Override on the command line with -Org / -AgentName /
# -StaffUser, and add -Force to enroll Wazuh even if the manager preflight fails.
# ============================================================

param(
    [switch]$Auto,          # non-interactive: install missing + reconcile present
    [string]$StaffUser = "",# staff account to configure (default: auto-detected)
    [string]$Org       = "",# CC|VC - which Chrome CBCM token to apply
    [string]$AgentName = "",# Wazuh agent name (default: WAZUH_AGENT_NAME / PC name)
    [switch]$Force          # pass through to wazuh-enroll (enroll despite preflight)
)

# ---------- org settings - loaded from config.env (NEVER hardcode secrets) ----
# config.env is git-ignored and supplied per deployment. Copy config.env.example to config.env.
$SD = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigFile = @((Join-Path $SD "config.env"),(Join-Path $SD "..\config.env")) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $ConfigFile) { Write-Host "config.env not found - copy config.env.example to config.env and fill in your org values." -ForegroundColor Red; exit 1 }
Get-Content $ConfigFile | ForEach-Object {
    if ($_ -match '^\s*([A-Z_]+)\s*=\s*"?([^"#]*)"?') { Set-Variable -Name $Matches[1] -Value $Matches[2].Trim() -Scope Script }
}
$RUSTDESK_RELAY = $RUSTDESK_HOST

# Installer filenames
$RUSTDESK_EXE = "rustdesk-x86_64.exe"
$CHROME_MSI   = "googlechrome64.msi"
$CHROME_URL   = "https://dl.google.com/dl/chrome/install/googlechromestandaloneenterprise64.msi"

# ---------- paths / logging ------------------------------------
$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$Installers = Join-Path $ScriptDir "installers"
$DataDir    = $ScriptDir
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $DataDir "logs") | Out-Null
    $testFile = Join-Path $DataDir ".write-test"
    New-Item -ItemType File -Force -Path $testFile | Out-Null
    Remove-Item $testFile -Force
} catch {
    $DataDir = "C:\ProgramData\staff-setup"
    New-Item -ItemType Directory -Force -Path (Join-Path $DataDir "logs") | Out-Null
    Write-Host "USB is read-only - logs/backups go to $DataDir" -ForegroundColor Yellow
}
$LogDir     = Join-Path $DataDir "logs"
$BackupBase = Join-Path $DataDir "backups"
$LogFile    = Join-Path $LogDir ("{0}-{1}.log" -f $env:COMPUTERNAME, (Get-Date -Format "yyyyMMdd-HHmmss"))

function Log($msg, $color = "Gray") {
    $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $msg
    Write-Host $line -ForegroundColor $color
    try { Add-Content -Path $LogFile -Value $line } catch {}
}
function Ok($msg)   { Log "[ OK ] $msg" "Green" }
function Warn($msg) { Log "[WARN] $msg" "Yellow" }
function Fail($msg) { Log "[FAIL] $msg" "Red" }

# ---------- Snipe-IT asset inventory (assets.scvolunteercenter.org) ----------
# Resolve this machine's canonical Name tag from Snipe-IT by hardware serial:
#   found     -> adopt its name (drives the Wazuh agent name + the computer name)
#   not found -> auto-create the asset, flagged for review, then adopt that name
# Uses a DEDICATED, limited-permission API token (create/edit assets only) from
# config.env - never an admin token. Every failure here is non-fatal: the run
# warns and carries on with the existing computer name.
$script:AssetName    = ""
$script:SnipeAsset   = $null
$script:RebootNeeded = $false

function Snipe-Enabled {
    return [bool]($SNIPE_URL -and $SNIPE_API_TOKEN -and
                  $SNIPE_URL -notmatch 'example\.' -and $SNIPE_API_TOKEN -notmatch '^<')
}

function Invoke-Snipe($Method, $Path, $Body = $null) {
    $uri = ($SNIPE_URL.TrimEnd('/')) + $Path
    $headers = @{ Authorization = "Bearer $SNIPE_API_TOKEN"; Accept = "application/json" }
    try {
        if ($Body) {
            return Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers `
                -ContentType "application/json" -Body ($Body | ConvertTo-Json -Depth 6) -TimeoutSec 30
        }
        return Invoke-RestMethod -Uri $uri -Method $Method -Headers $headers -TimeoutSec 30
    } catch {
        Warn "Snipe-IT API $Method $Path failed: $($_.Exception.Message)"
        return $null
    }
}

function Get-MachineSerial {
    $s = ""
    try { $s = (Get-CimInstance Win32_BIOS -ErrorAction Stop).SerialNumber } catch {}
    if ($s) { $s = $s.Trim() }
    # Reject placeholder/junk serials that would mis-match or collide across machines.
    $bad = @('', 'To be filled by O.E.M.', 'System Serial Number', 'Default string',
             '0', 'None', 'Not Applicable', 'N/A', 'Not Specified', 'Unknown')
    if ($bad -contains $s) { return "" }
    return $s
}

function Convert-ToComputerName($raw) {
    # Valid NetBIOS name: <=15 chars, [A-Z0-9-], not all-numeric, no leading/trailing '-'.
    if (-not $raw) { return $null }
    $n = ($raw.ToUpper() -replace '[^A-Z0-9-]', '-') -replace '-{2,}', '-'
    $n = $n.Trim('-')
    if ($n.Length -gt 15) { $n = $n.Substring(0, 15).Trim('-') }
    if (-not $n)          { return $null }
    if ($n -match '^\d+$'){ return $null }   # all-numeric names are not valid
    return $n
}

function Resolve-AssetName {
    if (-not (Snipe-Enabled)) {
        Warn "Snipe-IT not configured (SNIPE_URL / SNIPE_API_TOKEN) - skipping asset name sync."
        return $null
    }
    $serial = Get-MachineSerial
    if (-not $serial) {
        Warn "No usable hardware serial - cannot match/register this machine in Snipe-IT. Skipped."
        return $null
    }
    Log "Snipe-IT: looking up asset by serial '$serial' ..."
    $enc  = [uri]::EscapeDataString($serial)
    $resp = Invoke-Snipe GET "/api/v1/hardware?serial=$enc"
    if ($null -eq $resp) { return $null }    # API error already warned

    if ([int]$resp.total -ge 1) {
        $asset = $resp.rows[0]
        $name  = if ($asset.name) { $asset.name } else { $asset.asset_tag }
        $script:SnipeAsset = $asset
        Ok "Matched Snipe-IT asset #$($asset.id) tag '$($asset.asset_tag)' (name '$name')."
        return $name
    }

    # Unknown machine -> auto-create, flagged for review.
    if (-not ($SNIPE_NEW_STATUS_ID -and $SNIPE_FALLBACK_MODEL_ID)) {
        Warn "Serial '$serial' not in Snipe-IT and SNIPE_NEW_STATUS_ID / SNIPE_FALLBACK_MODEL_ID are unset - not auto-registering. Skipped."
        return $null
    }
    $model = ""
    try { $model = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).Model } catch {}
    $body = @{
        serial    = $serial
        name      = $env:COMPUTERNAME
        status_id = [int]$SNIPE_NEW_STATUS_ID
        model_id  = [int]$SNIPE_FALLBACK_MODEL_ID
        notes     = "Auto-registered by deploykit on $(Get-Date -Format 'yyyy-MM-dd'). Detected model: '$model'. Review model / location / tag."
    }
    Log "Snipe-IT: serial not found - creating asset (flagged for review) ..."
    $created = Invoke-Snipe POST "/api/v1/hardware" $body
    if ($created -and $created.status -eq 'success') {
        $a    = $created.payload
        $name = if ($a.name) { $a.name } else { $a.asset_tag }
        $script:SnipeAsset = $a
        Ok "Created Snipe-IT asset #$($a.id) tag '$($a.asset_tag)' (serial $serial) - flagged for review."
        return $name
    }
    $msg = if ($created) { ($created.messages | Out-String).Trim() } else { "no response" }
    Warn "Snipe-IT asset create failed: $msg"
    return $null
}

function Apply-AssetName($name) {
    if (-not $name) { return }
    $script:AssetName = $name
    Log "Adopting Snipe-IT Name tag '$name' (Wazuh agent name + computer name)."
    if ($SNIPE_RENAME_COMPUTER -eq '0') { return }
    $cn = Convert-ToComputerName $name
    if (-not $cn) {
        Warn "Name tag '$name' is not a valid Windows computer name - using it for agents only, not renaming."
        return
    }
    if ($cn -eq $env:COMPUTERNAME) { Ok "Computer name already '$cn'."; return }
    $domainJoined = $false
    try { $domainJoined = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch {}
    if ($domainJoined) {
        Warn "Machine is domain-joined - not renaming to '$cn' (needs domain credentials). Agents still use the Name tag."
        return
    }
    try {
        Rename-Computer -NewName $cn -Force -ErrorAction Stop
        $script:RebootNeeded = $true
        Ok "Computer will be renamed to '$cn' on next reboot."
    } catch {
        Warn "Rename to '$cn' failed: $($_.Exception.Message)"
    }
}

function Sync-Asset {
    $name = Resolve-AssetName
    if ($name) { Apply-AssetName $name; return $true }
    return $false
}

# Fetch-Installer <filename> <url> [-Always]
# Downloads <url> and returns a usable path.
function Fetch-Installer($name, $url, [switch]$Always) {
    $cached = Join-Path $Installers $name

    if ((Test-Path $cached) -and (-not $Always)) {
        Log "Using cached installers\$name"
        return $cached
    }
    if (-not $url) {
        if (Test-Path $cached) { return $cached }
        Fail "Missing installer: installers\$name (no download source - it must be supplied)."
        return $null
    }

    $dest = $cached
    try {
        New-Item -ItemType Directory -Force -Path $Installers -ErrorAction Stop | Out-Null
        $t = Join-Path $Installers ".write-test"
        New-Item -ItemType File -Force -Path $t -ErrorAction Stop | Out-Null
        Remove-Item $t -Force
    } catch {
        $dest = Join-Path $env:TEMP $name
    }

    Log "Downloading $name ..."
    Log "  $url"
    $part = "$dest.part"
    try {
        $ProgressPreference = 'SilentlyContinue'   # much faster downloads
        # Cloudflare Access service-token headers ONLY for the Access-protected host (never vendor CDNs)
        $hdrs = @{}
        if ($CF_ACCESS_CLIENT_ID -and $CF_ACCESS_HOST -and ($url -like "*$CF_ACCESS_HOST*")) {
            $hdrs['CF-Access-Client-Id'] = $CF_ACCESS_CLIENT_ID; $hdrs['CF-Access-Client-Secret'] = $CF_ACCESS_CLIENT_SECRET
        }
        Invoke-WebRequest -Uri $url -OutFile $part -Headers $hdrs -UseBasicParsing -ErrorAction Stop
        Move-Item $part $dest -Force
        $mb = [math]::Round((Get-Item $dest).Length / 1MB, 1)
        Ok "Downloaded $name ($mb MB)"
        return $dest
    } catch {
        Remove-Item $part -Force -ErrorAction SilentlyContinue
        if (Test-Path $cached) {
            Warn "Download failed - falling back to cached installers\$name"
            return $cached
        }
        Fail "Download failed and nothing cached - check internet access."
        return $null
    }
}

function Resolve-RustDesk {
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/rustdesk/rustdesk/releases/latest" `
               -UseBasicParsing -ErrorAction Stop
        if ($rel.tag_name) {
            return @{
                Tag = $rel.tag_name
                Url = "https://github.com/rustdesk/rustdesk/releases/download/$($rel.tag_name)/rustdesk-$($rel.tag_name)-x86_64.exe"
            }
        }
    } catch {}
    return $null
}

# ---------- preflight ------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal] `
    [Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "Please re-run from an elevated PowerShell (Run as administrator)." -ForegroundColor Red
    exit 1
}

# ---------- staff user detection --------------------------------
function Detect-TargetUser {
    # Explicit -StaffUser wins (used by -Auto imaging and manual override).
    if ($StaffUser) {
        $prof = Join-Path "C:\Users" $StaffUser
        if ((Test-Path $prof) -or $Auto) {
            if (-not (Test-Path $prof)) { Warn "No profile at $prof yet - using it anyway for config paths." }
            $script:StaffUser = $StaffUser; $script:StaffHome = $prof; return
        }
        Write-Host "No profile at C:\Users\$StaffUser - falling back to detection." -ForegroundColor Yellow
    }

    $guess = $null
    # Who ?!
    try {
        $cs = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
        if ($cs) { $guess = $cs.Split('\')[-1] }
    } catch {}
    if (-not $guess) {
        try {
            $expl = Get-WmiObject Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop |
                Select-Object -First 1
            if ($expl) { $guess = $expl.GetOwner().User }
        } catch {}
    }
    if (-not $guess) { $guess = $env:USERNAME }

    # -Auto never prompts: take the best guess and move on.
    if ($Auto) {
        $script:StaffUser = $guess
        $script:StaffHome = Join-Path "C:\Users" $guess
        Log "Auto: configuring staff user '$guess'."
        return
    }

    while ($true) {
        $name = Read-Host "Staff user account to configure [$guess]"
        if (-not $name) { $name = $guess }
        $prof = Join-Path "C:\Users" $name
        if (Test-Path $prof) {
            $script:StaffUser = $name
            $script:StaffHome = $prof
            return
        }
        Write-Host "No profile at C:\Users\$name. Accounts on this PC:" -ForegroundColor Yellow
        Get-ChildItem "C:\Users" -Directory |
            Where-Object { $_.Name -notin "Public","Default","Default User","All Users" } |
            ForEach-Object { Write-Host "  $($_.Name)" }
    }
}

Detect-TargetUser
Log "=== Staff Windows setup on $env:COMPUTERNAME (staff user: $StaffUser) ===" "Cyan"

# ---------- status checks (read-only) ---------------------------
function Status-RustDesk {
    $exe = "C:\Program Files\RustDesk\rustdesk.exe"
    if (-not (Test-Path $exe)) { return @("not installed", "Yellow") }
    $v = (Get-Item $exe).VersionInfo.ProductVersion
    $cfg = "C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml"
    if ((Test-Path $cfg) -and (Select-String -Path $cfg -Pattern $RUSTDESK_HOST -Quiet)) {
        return @("v$v, configured for $RUSTDESK_HOST", "Green")
    }
    return @("v$v, NOT configured for our server", "Red")
}

function Status-Wazuh {
    $svc = Get-Service WazuhSvc -ErrorAction SilentlyContinue
    if (-not $svc) { return @("not installed", "Yellow") }
    $keys = "C:\Program Files (x86)\ossec-agent\client.keys"
    $conf = "C:\Program Files (x86)\ossec-agent\ossec.conf"
    $agent = ""
    if ((Test-Path $keys) -and (Get-Item $keys).Length -gt 0) {
        $agent = ((Get-Content $keys -First 1) -split " ")[1]
    }
    $mgrOk = (Test-Path $conf) -and (Select-String -Path $conf -Pattern $WAZUH_MANAGER -Quiet)
    if ($mgrOk -and $agent -and $svc.Status -eq "Running") {
        return @("enrolled as '$agent' -> $WAZUH_MANAGER, running", "Green")
    }
    return @("service $($svc.Status), enrolled as '$agent', manager ok: $mgrOk", "Red")
}

function Status-Fleet {
    $svc = Get-Service "Fleet osquery" -ErrorAction SilentlyContinue
    if (-not $svc) { return @("not installed", "Yellow") }
    if ($svc.Status -eq "Running") {
        return @("installed, service running (verify host at $FLEET_URL)", "Green")
    }
    return @("installed, service $($svc.Status)", "Red")
}

function Status-Chrome {
    $exe = "C:\Program Files\Google\Chrome\Application\chrome.exe"
    if (-not (Test-Path $exe)) { $exe = "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe" }
    if (-not (Test-Path $exe)) { return @("not installed", "Yellow") }
    $v = (Get-Item $exe).VersionInfo.ProductVersion
    $tok = (Get-ItemProperty "HKLM:\SOFTWARE\Policies\Google\Chrome" -Name CloudManagementEnrollmentToken -ErrorAction SilentlyContinue).CloudManagementEnrollmentToken
    switch ($tok) {
        $null            { return @("v$v, NOT enrolled (no token)", "Red") }
        $CHROME_TOKEN_CC { return @("v$v, enrollment token in place (CC)", "Green") }
        $CHROME_TOKEN_VC { return @("v$v, enrollment token in place (VC)", "Green") }
        default          { return @("v$v, has an UNRECOGNIZED enrollment token", "Red") }
    }
}

function Show-Status {
    Write-Host ""
    Write-Host "== Current status - $env:COMPUTERNAME ==" -ForegroundColor Cyan
    foreach ($row in @(
        @("RustDesk:", (Status-RustDesk)),
        @("Wazuh:",    (Status-Wazuh)),
        @("FleetDM:",  (Status-Fleet)),
        @("Chrome:",   (Status-Chrome))
    )) {
        Write-Host ("  {0,-10} " -f $row[0]) -NoNewline
        Write-Host $row[1][0] -ForegroundColor $row[1][1]
    }
    Write-Host ""
}

# ---------- 1) RustDesk install ---------------------------------
function Install-RustDesk {
    Log "--- RustDesk: install/update ---"
    $rdExe = "C:\Program Files\RustDesk\rustdesk.exe"
    $current = $null
    if (Test-Path $rdExe) {
        $current = (Get-Item $rdExe).VersionInfo.ProductVersion
        Log "RustDesk $current currently installed."
    }

    $exe = $null
    $rel = Resolve-RustDesk
    if ($rel) {
        Log "Current release: $($rel.Tag)"
        if ($current -and $current.StartsWith($rel.Tag)) {
            Ok "Already on the current version ($current) - nothing to do."
            return $true
        }
        $exe = Fetch-Installer "rustdesk-$($rel.Tag)-x86_64.exe" $rel.Url
    } else {
        Warn "Could not reach GitHub to check the current RustDesk version."
    }
    if (-not $exe) {
        # offline: newest cached RustDesk installer
        $exe = Get-ChildItem (Join-Path $Installers "rustdesk-*x86_64.exe") -ErrorAction SilentlyContinue |
               Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
        if ($exe) { Warn "Using cached $(Split-Path $exe -Leaf)" }
    }
    if (-not $exe) { Fail "No RustDesk installer available (offline and nothing cached)."; return $false }

    Stop-Process -Name rustdesk -Force -ErrorAction SilentlyContinue
    $p = Start-Process $exe -ArgumentList "--silent-install" -Wait -PassThru
    Start-Sleep -Seconds 5
    if (Test-Path "C:\Program Files\RustDesk\rustdesk.exe") {
        $v = (Get-Item "C:\Program Files\RustDesk\rustdesk.exe").VersionInfo.ProductVersion
        Ok "RustDesk $v installed (service mode)."
        return $true
    }
    Fail "RustDesk install did not complete (exit $($p.ExitCode))."
    return $false
}

# ---------- 2) Wazuh (wazuh-enroll.ps1) ------------
function Do-Wazuh {
    Log "--- Wazuh: install + enroll (via wazuh-enroll.ps1) ---"
    $ws = Join-Path $ScriptDir "wazuh-enroll.ps1"
    if (-not (Test-Path $ws)) { Fail "wazuh-enroll.ps1 not found next to setup.ps1."; return $false }
    # Forward the manager/name/password from config.env. Without this the child
    # script falls back to its own 'wazuh.example.com' default and ignores
    # config.env entirely. Only pass values we actually have, so an interactive
    # run still prompts for whatever is missing.
    $wargs = @{}
    if ($WAZUH_MANAGER)         { $wargs['Manager']   = $WAZUH_MANAGER }
    $an = if ($AgentName)            { $AgentName }
          elseif ($script:AssetName) { $script:AssetName }   # Snipe-IT Name tag wins
          elseif ($WAZUH_AGENT_NAME) { $WAZUH_AGENT_NAME }
          elseif ($Auto)             { $env:COMPUTERNAME }
          else                       { "" }
    if ($an)                    { $wargs['AgentName'] = $an }
    if ($WAZUH_ENROLL_PASSWORD) { $wargs['Password']  = $WAZUH_ENROLL_PASSWORD }
    if ($Force)                 { $wargs['Force']      = $true }
    & $ws @wargs
    return ($LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE)
}

# ---------- 3) Fleet (fleet-enroll.ps1) -------------------------
function Install-Fleet {
    Log "--- FleetDM: install fleetd (via fleet-enroll.ps1) ---"
    $fe = Join-Path $ScriptDir "fleet-enroll.ps1"
    if (-not (Test-Path $fe)) { Fail "fleet-enroll.ps1 not found next to setup.ps1."; return $false }
    # fleet-enroll.ps1 reads FLEET_* / CF_ACCESS_* from config.env itself; it skips
    # cleanly (exit 0) with fleetctl build-and-host guidance when no package is set.
    & $fe
    return ($LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE)
}

# ---------- 4) Chrome install -----------------------------------
function Install-Chrome {
    Log "--- Google Chrome: install ---"
    $exists = (Test-Path "C:\Program Files\Google\Chrome\Application\chrome.exe") -or
              (Test-Path "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe")
    if ($exists) { Ok "Chrome already installed (it self-updates; leaving it alone)."; return $true }
    $msi = Fetch-Installer $CHROME_MSI $CHROME_URL -Always
    if (-not $msi) { return $false }
    $p = Start-Process msiexec.exe -ArgumentList "/i", "`"$msi`"", "/qn" -Wait -PassThru
    if ($p.ExitCode -ne 0) { Fail "Chrome MSI failed (exit $($p.ExitCode))."; return $false }
    Ok "Chrome installed."
    return $true
}

# ---------- 5) RustDesk config ----------------------------------
function Config-RustDesk {
    Log "--- RustDesk: point at our ID/relay server ---"
    if (-not (Test-Path "C:\Program Files\RustDesk\rustdesk.exe")) {
        Fail "RustDesk is not installed - run its install step first."
        return $false
    }
    Stop-Service -Name RustDesk -ErrorAction SilentlyContinue
    Stop-Process -Name rustdesk -Force -ErrorAction SilentlyContinue

    $toml = @"
rendezvous_server = '$($RUSTDESK_HOST):21116'

[options]
custom-rendezvous-server = '$RUSTDESK_HOST'
relay-server = '$RUSTDESK_RELAY'
key = '$RUSTDESK_KEY'
"@
    # service config (unattended access) + staff user's config
    $targets = @(
        "C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config",
        (Join-Path $StaffHome "AppData\Roaming\RustDesk\config")
    )
    foreach ($dir in $targets) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Set-Content -Path (Join-Path $dir "RustDesk2.toml") -Value $toml -Encoding ASCII
        Ok "Config written: $dir\RustDesk2.toml"
    }
    Start-Service -Name RustDesk -ErrorAction SilentlyContinue
    Ok "RustDesk pointed at $RUSTDESK_HOST. Open RustDesk and confirm it says Ready."
    return $true
}

# ---------- 6) Chrome config (bookmarks backup + token) ---------
function Backup-ChromeBookmarks {
    $chromeDir = Join-Path $StaffHome "AppData\Local\Google\Chrome\User Data"
    if (-not (Test-Path $chromeDir)) {
        Log "No Chrome user data for $StaffUser yet - nothing to back up."
        return
    }
    $dest = Join-Path $BackupBase $env:COMPUTERNAME
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $found = $false
    Get-ChildItem $chromeDir -Directory |
        Where-Object { $_.Name -eq "Default" -or $_.Name -like "Profile *" } |
        ForEach-Object {
            $bm = Join-Path $_.FullName "Bookmarks"
            if (Test-Path $bm) {
                $out = Join-Path $dest ("{0}-Bookmarks-{1}.json" -f ($_.Name -replace " ","_"), $stamp)
                Copy-Item $bm $out -Force
                Ok "Bookmarks backed up: $out"
                $found = $true
            }
        }
    if (-not $found) { Log "No bookmark files found for $StaffUser." }
}

function Resolve-ChromeOrg($orgIn) {
    switch -Regex ("$orgIn") {
        '^(1|cc|CC)$' { return @("CC", $CHROME_TOKEN_CC) }
        '^(2|vc|VC)$' { return @("VC", $CHROME_TOKEN_VC) }
    }
    return $null
}

function Config-Chrome($OrgIn = "") {
    Log "--- Chrome: enroll in browser cloud management ---"
    $exists = (Test-Path "C:\Program Files\Google\Chrome\Application\chrome.exe") -or
              (Test-Path "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe")
    if (-not $exists) { Fail "Chrome is not installed - run its install step first."; return $false }

    Backup-ChromeBookmarks

    # Resolve the org non-interactively when given (config ORG / -Org / caller);
    # only prompt in interactive mode when it can't be resolved.
    $resolved = if ($OrgIn) { Resolve-ChromeOrg $OrgIn } else { $null }
    if (-not $resolved -and -not $Auto) {
        while (-not $resolved) {
            $ans = Read-Host "Which org is this staff member under? [1=CC, 2=VC]"
            $resolved = Resolve-ChromeOrg $ans
            if (-not $resolved) { Write-Host "Please enter 1 (CC) or 2 (VC)." -ForegroundColor Yellow }
        }
    }
    if (-not $resolved) {
        Warn "No org given - set CHROME_ORG=CC|VC in config.env (or pass -Org) to enroll Chrome. Skipped."
        return $false
    }
    $org = $resolved[0]; $token = $resolved[1]
    if (-not $token -or $token -like "*<*") {
        Warn "Chrome CBCM token for $org is not set in config.env (CHROME_TOKEN_$org). Skipped."
        return $false
    }
    New-Item -Path "HKLM:\SOFTWARE\Policies\Google\Chrome" -Force | Out-Null
    Set-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Google\Chrome" `
        -Name "CloudManagementEnrollmentToken" -Value $token
    Ok "$org enrollment token written to registry. Chrome enrolls on next launch."
    Log "Verify in Google Admin -> Managed browsers, or chrome://management on this PC."
    return $true
}

# ---------- heal / reconcile (fix drifted / offline agents) ------
# Each Heal-* checks an already-installed service against config.env and repoints
# only what's stale (old/dead URL) or offline. Skips anything not installed.

function Heal-Fleet {
    $svc = Get-Service "Fleet osquery" -ErrorAction SilentlyContinue
    if (-not $svc) { Log "Fleet not installed here - nothing to heal."; return $true }
    $cur = Get-ChildItem "C:\Program Files\Orbit" -Recurse -File -ErrorAction SilentlyContinue |
           Select-String -Pattern 'https?://fleet\.[a-z0-9.-]+' -ErrorAction SilentlyContinue |
           ForEach-Object { $_.Matches.Value } | Select-Object -Unique -First 1
    if (($cur -ne $FLEET_URL) -or ($svc.Status -ne "Running")) {
        Warn "Fleet drift - configured for '$cur', service $($svc.Status); expected $FLEET_URL."
        Log "Re-installing fleetd from the current package (repoints URL + re-enrolls)."
        return (Install-Fleet)
    }
    Ok "Fleet already on $FLEET_URL and running - no change."
    return $true
}

function Heal-Wazuh {
    $svc = Get-Service WazuhSvc -ErrorAction SilentlyContinue
    if (-not $svc) { Log "Wazuh not installed here - nothing to heal."; return $true }
    $conf = "C:\Program Files (x86)\ossec-agent\ossec.conf"
    $cur = ""
    if (Test-Path $conf) {
        $m = Select-String -Path $conf -Pattern '<address>([^<]+)</address>' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($m) { $cur = $m.Matches[0].Groups[1].Value.Trim() }
    }
    if (($cur -ne $WAZUH_MANAGER) -or ($svc.Status -ne "Running")) {
        Warn "Wazuh drift - manager '$cur', service $($svc.Status); expected $WAZUH_MANAGER."
        if (Test-Path $conf) {
            Copy-Item $conf "$conf.deploykit-bak-$(Get-Date -Format yyyyMMdd-HHmmss)" -Force
            (Get-Content $conf -Raw) -replace '<address>[^<]*</address>', "<address>$WAZUH_MANAGER</address>" |
                Set-Content $conf -Encoding ASCII
            Log "Repointed ossec.conf to $WAZUH_MANAGER; restarting the agent."
        }
        Restart-Service WazuhSvc -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
        $svc = Get-Service WazuhSvc -ErrorAction SilentlyContinue
        if ($svc.Status -eq "Running") { Ok "Wazuh repointed to $WAZUH_MANAGER and running."; return $true }
        Fail "Wazuh restarted but not running - may need a fresh enroll (menu option 2)."
        return $false
    }
    Ok "Wazuh already on $WAZUH_MANAGER and running - no change."
    return $true
}

function Heal-RustDesk {
    if (-not (Test-Path "C:\Program Files\RustDesk\rustdesk.exe")) {
        Log "RustDesk not installed here - nothing to heal."; return $true
    }
    $cfg = "C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk\config\RustDesk2.toml"
    if ((-not (Test-Path $cfg)) -or -not (Select-String -Path $cfg -Pattern $RUSTDESK_HOST -Quiet -ErrorAction SilentlyContinue)) {
        Warn "RustDesk drift - not pointed at $RUSTDESK_HOST; reconfiguring."
        return (Config-RustDesk)
    }
    Ok "RustDesk already pointed at $RUSTDESK_HOST - no change."
    return $true
}

function Heal-All {
    Log "=== Heal / reconcile: checking installed services against config.env ==="
    Heal-Fleet    | Out-Null
    Heal-Wazuh    | Out-Null
    Heal-RustDesk | Out-Null
    Log "=== Heal complete ==="
    return $true
}

# ---------- runner -----------------------------------------------
$Results = @()
function Run-Step($label, $fn, $arg) {
    $ok = if ($PSBoundParameters.ContainsKey('arg')) { & $fn $arg } else { & $fn }
    if ($ok) { $script:Results += "  [OK]   $label" } else { $script:Results += "  [FAIL] $label" }
}
function Skip-Step($label, $why) {
    Warn "$label skipped: $why"
    $script:Results += "  [SKIP] $label"
}

# ---------- -Auto: install missing + reconcile present -----------
function Invoke-Auto {
    Log "=== AUTO: install what's missing, reconcile what's there ($env:COMPUTERNAME) ===" "Cyan"

    # Asset identity FIRST: resolve the Name tag from Snipe-IT (or auto-register)
    # so Wazuh enrolls under it and a rename is queued before anything else runs.
    if (Snipe-Enabled) {
        Run-Step "Asset name (Snipe-IT)" ${function:Sync-Asset}
    } else {
        Skip-Step "Asset name (Snipe-IT)" "set SNIPE_URL + SNIPE_API_TOKEN in config.env"
    }

    # RustDesk: install if absent, then always (re)point at our server.
    if (-not (Test-Path "C:\Program Files\RustDesk\rustdesk.exe")) {
        Run-Step "RustDesk install" ${function:Install-RustDesk}
    }
    Run-Step "RustDesk config" ${function:Config-RustDesk}

    # Wazuh: heal if present; otherwise enroll - but only if we can do it
    # unattended (password required; name/manager fall back sensibly).
    if (Get-Service WazuhSvc -ErrorAction SilentlyContinue) {
        Run-Step "Wazuh reconcile" ${function:Heal-Wazuh}
    } elseif ($WAZUH_ENROLL_PASSWORD) {
        Run-Step "Wazuh install+enroll" ${function:Do-Wazuh}
    } else {
        Skip-Step "Wazuh install+enroll" "set WAZUH_ENROLL_PASSWORD (and WAZUH_MANAGER) in config.env"
    }

    # Fleet: heal if present, otherwise install (install also enrolls).
    if (Get-Service "Fleet osquery" -ErrorAction SilentlyContinue) {
        Run-Step "Fleet reconcile" ${function:Heal-Fleet}
    } else {
        Run-Step "FleetDM install" ${function:Install-Fleet}
    }

    # Chrome: install if absent, then enroll in CBCM using the configured org.
    if (-not ((Test-Path "C:\Program Files\Google\Chrome\Application\chrome.exe") -or
              (Test-Path "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe"))) {
        Run-Step "Chrome install" ${function:Install-Chrome}
    }
    $autoOrg = if ($Org) { $Org } elseif ($CHROME_ORG) { $CHROME_ORG } else { "" }
    if ($autoOrg) {
        Run-Step "Chrome config" ${function:Config-Chrome} $autoOrg
    } else {
        Skip-Step "Chrome config" "set CHROME_ORG=CC|VC in config.env (or pass -Org) to enroll Chrome"
    }
}

if ($Auto) {
    Show-Status
    Invoke-Auto
    Show-Status
    Write-Host ""
    Write-Host "=== Summary for $env:COMPUTERNAME ===" -ForegroundColor Cyan
    if ($Results.Count) { $Results | ForEach-Object {
        if ($_ -match "\[OK\]")      { Write-Host $_ -ForegroundColor Green }
        elseif ($_ -match "\[SKIP\]"){ Write-Host $_ -ForegroundColor Yellow }
        else                         { Write-Host $_ -ForegroundColor Red }
    }} else { Write-Host "  (nothing was run)" }
    if ($script:RebootNeeded) {
        Warn "A computer rename is pending - reboot to apply it (Wazuh/Fleet already use the new name)."
    }
    Log "Log saved to: $LogFile"
    # Non-zero exit if any step hard-failed, so imaging tooling can detect it.
    if ($Results | Where-Object { $_ -match "\[FAIL\]" }) { exit 1 }
    exit 0
}

# ---------- menu -------------------------------------------------
Show-Status
while ($true) {
    Write-Host "Pick steps (space-separated for several, e.g. '5 6'):" -ForegroundColor White
    Write-Host "  Install / update" -ForegroundColor Yellow
    Write-Host "    1) RustDesk        3) FleetDM (installing also enrolls)"
    Write-Host "    4) Chrome"
    Write-Host "  Install + configure in one go" -ForegroundColor Yellow
    Write-Host "    2) Wazuh agent  -> installs + enrolls (asks agent name)"
    Write-Host "  Configure only (already installed)" -ForegroundColor Yellow
    Write-Host "    5) RustDesk -> point at our ID/relay server"
    Write-Host "    6) Chrome   -> backup bookmarks + enroll in management"
    Write-Host "    7) Asset    -> pull/register Name tag from Snipe-IT (may rename PC)"
    Write-Host "  Heal (fix installed services that drifted / went offline)" -ForegroundColor Yellow
    Write-Host "    h) reconcile Fleet/Wazuh/RustDesk to config.env"
    Write-Host "  Bundles" -ForegroundColor Yellow
    Write-Host "    a) everything (1-6)"
    Write-Host "  s) Show status     q) Quit"
    $choice = Read-Host ">"

    switch -Regex ($choice) {
        '^[qQ]$' { $choice = $null }
        '^[sS]$' { Show-Status; continue }
        '^[hH]$' { Heal-All; Show-Status; continue }
        '^[aA]$' { $choice = "7 1 2 3 4 5 6" }
    }
    if (-not $choice) { break }

    $ran = $false
    foreach ($c in ($choice -split '\s+')) {
        switch ($c) {
            "1" { Run-Step "RustDesk install"     ${function:Install-RustDesk}; $ran = $true }
            "2" { Run-Step "Wazuh install+enroll" ${function:Do-Wazuh};         $ran = $true }
            "3" { Run-Step "FleetDM install"      ${function:Install-Fleet};    $ran = $true }
            "4" { Run-Step "Chrome install"       ${function:Install-Chrome};   $ran = $true }
            "5" { Run-Step "RustDesk config"      ${function:Config-RustDesk};  $ran = $true }
            "6" { Run-Step "Chrome config"        ${function:Config-Chrome};    $ran = $true }
            "7" { Run-Step "Asset name (Snipe-IT)" ${function:Sync-Asset};       $ran = $true }
            default { if ($c) { Write-Host "Unknown option: $c" } }
        }
    }
    if ($ran) { Show-Status }
}

Write-Host ""
Write-Host "=== Summary for $env:COMPUTERNAME ===" -ForegroundColor Cyan
if ($Results.Count) { $Results | ForEach-Object {
    if ($_ -match "OK")   { Write-Host $_ -ForegroundColor Green }
    else                  { Write-Host $_ -ForegroundColor Red }
}} else { Write-Host "  (nothing was run)" }
Log "Log saved to: $LogFile"
