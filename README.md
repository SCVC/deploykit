# deploykit

[![CI](https://github.com/SCVC/deploykit/actions/workflows/ci.yml/badge.svg)](https://github.com/SCVC/deploykit/actions/workflows/ci.yml)

**Volunteer Center of Santa Cruz County — IT device deployment kit.**

Cross-platform scripts to onboard, offboard, secure, and back up staff machines
(macOS + Windows). One command sets up a new device: remote support, SIEM agent,
osquery fleet, managed browser, and the standard app suite.

> **No secrets in this repo.** Tokens, keys, and hostnames live in a git-ignored
> `config.env` you supply per deployment. See [`config.env.example`](config.env.example).

---

## Quick start

### macOS
```bash
brew install scvc/tap/deploykit        # (once the tap is published)
# — or, no Homebrew:
curl -fsSL https://raw.githubusercontent.com/SCVC/deploykit/main/install.sh | bash
```

### Windows 11 (PowerShell as Administrator)
```powershell
irm https://raw.githubusercontent.com/SCVC/deploykit/main/install.ps1 | iex
```

The installer pulls the repo, helps you create `config.env`, then runs the setup
for your OS.

**Unattended (Windows):** to image a machine hands-off, run the Windows setup with
`-Auto` — it installs whatever's missing and reconciles the rest, with no menu or prompts:

```powershell
.\windows\setup.ps1 -Auto
```

`-Auto` reads `WAZUH_ENROLL_PASSWORD`, `CHROME_ORG` (`CC`|`VC`), `SNIPE_URL`/`SNIPE_API_TOKEN`
and the usual `RUSTDESK_*`/`FLEET_*` values from `config.env`; anything a step needs but can't find is
**WARN-skipped**, never prompted for, so the run never blocks. Override per-run with
`-Org`, `-AgentName` or `-StaffUser`, and add `-Force` to enroll Wazuh even if the manager
reachability preflight fails.

---

## What it does

| Area | macOS | Windows |
|---|---|---|
| Onboard a new machine (apps + prefs) | `onboarding/macos-onboard.sh` | `onboarding/windows-onboard.ps1` |
| Full setup (remote/SIEM/fleet/browser) | `macos/setup.sh` | `windows/setup.ps1` |
| Wazuh SIEM enrollment | `macos/wazuh-enroll.sh` | `windows/wazuh-enroll.ps1` |
| FleetDM (osquery) enrollment | `macos/fleet-enroll.sh` | `windows/fleet-enroll.ps1` |
| Backup / cleanup helpers | `scripts/*.sh` | — |

Integrates with **RustDesk** (remote support), **Wazuh** (SIEM), **FleetDM/osquery**,
**Chrome Browser Cloud Management**, and **Snipe-IT** (asset inventory — the machine's
Name tag follows it into the SIEM, Fleet and the computer name).

### Asset naming (Snipe-IT)

With `SNIPE_URL` + `SNIPE_API_TOKEN` set, `setup.ps1` looks this machine up in Snipe-IT
**by hardware serial** and makes its Name tag the single identity for the device:

- **Already in Snipe-IT** → it adopts that asset's name.
- **Not in Snipe-IT** → it auto-creates the asset (status `SNIPE_NEW_STATUS_ID`, model
  `SNIPE_FALLBACK_MODEL_ID`), **flagged for review**, then adopts that name. Leave either
  id blank to look-up-only and never create.

The adopted name becomes the **Wazuh agent name**, and — when `SNIPE_RENAME_COMPUTER=1`
(default) — the **Windows computer name** (applied on the next reboot; Fleet then shows it
too). Use a **dedicated Snipe-IT API user limited to create/edit assets**, never an admin
token: the token inherits its user's permissions and ships in every machine's `config.env`.
Renames are skipped for domain-joined machines and for tags that aren't valid NetBIOS names,
and any Snipe-IT error is non-fatal (it warns and keeps the current name).

## Healing drift

If a machine already has these agents but they've **drifted** — pointing at an old/dead
URL or gone offline — run `macos/setup.sh` (or `windows/setup.ps1`) and pick **`h`**. It
reconciles **Fleet, Wazuh, and RustDesk** against `config.env`: repoints + restarts
whatever's stale (e.g. an agent still aimed at a retired domain), and leaves alone whatever's
already correct or not installed. On Windows, `setup.ps1 -Auto` does the same reconcile for
anything already installed while installing whatever's missing.

## Configuration

```bash
cp config.env.example config.env     # then fill in your org's real values
```
`config.env` is git-ignored and never committed. Each setup script reads it from
the repo root (or beside the script). The Wazuh enrollment password is prompted
securely at runtime, never stored.

### Wazuh enrollment host

`WAZUH_ENROLL_HOST` must reach the manager on **raw TCP 1515** (registration) and
**1514** (agent comms). Those are not HTTP and do not survive an HTTPS-only reverse
proxy or CDN — point this at a **DNS-only** record (Cloudflare grey cloud) resolving
to the manager's IP, or at its LAN/VPN address. Using the proxied *dashboard*
hostname resolves and loads the UI but drops 1514/1515, so the agent never enrolls.

Enrollment now **aborts** when those ports are unreachable; `--force` (macOS) or
`-Force` (Windows) overrides the check if you know the path is open.

If the manager is published only on the internal network, **connect to the VPN
before enrolling** — and keep it up afterwards, or the agent reports as
disconnected/inactive whenever the tunnel is down.

A registration that is refused *after* the port check passes (classically
`Connection reset by peer`) is almost always a **duplicate**: a machine enrolled
earlier — often against a previous manager hostname — still holds a record under
that name or IP. The scripts now say so and print the removal commands:

```bash
/var/ossec/bin/manage_agents -l              # on the manager: find the stale entry
/var/ossec/bin/manage_agents -r <agent-id>   # remove it, then re-run enrollment
```

### Cloudflare Access & Installer Centralization

Fleet packages (`FLEET_PKG_URL` / `FLEET_MSI_URL`) and the macOS Chrome package
(`CHROME_PKG_URL`) are served from `deploy.scvolunteercenter.org`, which sits behind
**Cloudflare Access**. The setup scripts attach the service-token headers only to installer
URLs that match `CF_ACCESS_HOST`, so a deployment machine fetching from the deploy host
**must** set valid `CF_ACCESS_HOST`, `CF_ACCESS_CLIENT_ID`, and `CF_ACCESS_CLIENT_SECRET`
in `config.env` — otherwise those requests return `403 Forbidden`. (On Windows, Chrome
installs from Google's enterprise MSI, and RustDesk auto-resolves its latest GitHub release
on both platforms, so those fetches use no token.)

### Microsoft Office Product Key (`OFFICE_PIDKEY`)

`onboarding/office-deployment-config.xml` deploys Office Standard 2019 Volume. By default,
leaving `OFFICE_PIDKEY` unset in `config.env` activates Office via KMS (GVLK applied automatically).
To use MAK activation, provide your MAK key via `OFFICE_PIDKEY` in `config.env`; the Windows onboarding
script automatically injects it into a runtime copy of the ODT config during setup.

### FleetDM agent package

Fleet's agent is built per organization — the Fleet URL and enroll secret are
compiled into the package — so there is nothing generic to download. Build it once
with [`fleetctl`](https://fleetdm.com/docs/using-fleet/fleetctl-cli) and host it
where machines can fetch it:

```bash
fleetctl login                                    # against your Fleet server
fleetctl package --type=pkg --fleet-desktop \
  --fleet-url=https://fleet.example.com \
  --enroll-secret=<your-enroll-secret>            # .pkg for macOS
fleetctl package --type=msi --fleet-desktop \
  --fleet-url=https://fleet.example.com \
  --enroll-secret=<your-enroll-secret>            # .msi for Windows
```

Publish the artifacts (GitHub Release, internal share, object storage — optionally
behind Cloudflare Access) and set `FLEET_PKG_URL` / `FLEET_MSI_URL` in `config.env`,
or drop them at `installers/fleet-osquery.pkg` / `installers\fleet-osquery.msi` on
the kit. With neither set, `fleet-enroll.*` **skips cleanly** and prints these steps —
the rest of the setup still runs.

## Repository layout

```
deploykit/
├── install.sh / install.ps1   # bootstrap (curl|bash / irm|iex)
├── config.env.example          # copy → config.env (git-ignored)
├── macos/      windows/        # per-OS setup + Wazuh / Fleet enrollment
├── onboarding/                 # new-machine app + preference bootstrap
├── scripts/                    # backup / cleanup / checklist helpers
├── docs/                       # implementation notes
└── .github/workflows/ci.yml    # shellcheck + secret-scan guard
```

## Vendor installers

Large installers (Chrome, Wazuh, Fleet, RustDesk) are **not** committed. The Fleet packages and
the macOS Chrome package are served from the gated VCSC deploy host (`deploy.scvolunteercenter.org`,
behind Cloudflare Access); on Windows, Chrome installs from Google's enterprise MSI, and RustDesk
auto-resolves its latest GitHub release on both platforms — see [ROADMAP](#roadmap).

## Contributing

See **[CONTRIBUTING.md](CONTRIBUTING.md)** for the full workflow, and **[SECURITY.md](SECURITY.md)**
to report vulnerabilities privately. In short:

- `main` is **protected** — changes land only via a pull request with **all CI checks green**,
  **signed commits**, and **linear history**. `make lint` runs ShellCheck locally.
- Every PR runs five gates: **`shellcheck` · `powershell-lint` · `secret-scan` · `shell-hygiene` · `actionlint`**.
- Keep `config.env.example` **placeholder-only**; document new settings there and in this README.
- Record user-facing changes in **[CHANGELOG.md](CHANGELOG.md)** under `Unreleased`.

## Roadmap

### Apps & deployment
- [ ] **Konica Minolta MFP** drivers/profiles (C258 / C308 / C458) — per site
- [ ] **RustDesk** — unattended install + VC config (static password set at runtime)
- [ ] **RustDesk** — post-install script to pull hostname + IP and report to inventory
- [ ] **Microsoft Office** — macOS (suite `.pkg` + Volume License **Serializer** for perpetual) &
  Windows (**Office Deployment Tool** + `configuration.xml`, installed under `C:\Program Files\Microsoft Office`)
- [ ] **Zoom** — macOS
- [ ] Homebrew tap (`scvc/tap/deploykit`)
- [ ] `install.ps1` Windows bootstrap

### Maintenance & lifecycle
- [ ] **OS & software updates** — macOS (`softwareupdate`) & Windows (Windows Update / `winget upgrade`)
- [ ] Offboarding automation (account deprovision runbook + scripts)

### Done
- [x] Runtime installer fetch — macOS (Chrome/RustDesk/Wazuh auto; Fleet via `FLEET_PKG_URL`)
- [x] Windows Fleet install uses `FLEET_MSI_URL` — parity with macOS
- [x] Self-heal / drift-reconcile (Fleet/Wazuh/RustDesk) — macOS + Windows
- [x] Wazuh preflight aborts on unreachable 1515/1514 (`--force` to override)
- [x] Dedicated Fleet enroll scripts that skip cleanly when no package is configured
- [x] CI hardening + contribution governance (branch protection, PR template, CONTRIBUTING/SECURITY)

## License

MIT — see [LICENSE](LICENSE).
