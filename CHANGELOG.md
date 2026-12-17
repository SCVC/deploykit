# Changelog

All notable changes to deploykit are documented here.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
this project aims for [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **Gated Office install (`OFFICE_SETUP_URL`, `onboarding/windows-onboard.ps1`)**: the Office
  Deployment Tool is now fetched from the deploy host behind Cloudflare Access — authenticated
  with the same `CF_ACCESS_*` service token as the Fleet packages — instead of being staged by
  hand. `windows-onboard.ps1` downloads and extracts the ODT, then streams Office from the
  Microsoft CDN per the config (falls back to winget when `OFFICE_SETUP_URL` is blank). The ODT
  config now targets **Office Standard 2019 Volume**. KMS by default; MAK via `OFFICE_PIDKEY`.
- **Unattended Windows setup (`windows/setup.ps1 -Auto`)**: installs whatever's missing
  and reconciles whatever's already there, with no menu and no prompts. Reads the agent
  name, Wazuh enrollment password and Chrome org (`CHROME_ORG=CC|VC`) from `config.env`
  (new `WAZUH_AGENT_NAME` / `CHROME_ORG` keys), WARN-skips any step whose inputs are
  missing instead of blocking, and exits non-zero if any step hard-fails. Overridable with
  `-Org` / `-AgentName` / `-StaffUser` / `-Force`. The interactive menu is unchanged.
- **Office ODT configuration (`onboarding/office-deployment-config.xml`)**: replaced the broken multi-root file (which leaked product keys) with a clean, valid Office Standard 2019 Volume manifest using KMS activation by default, supporting runtime MAK key injection via `OFFICE_PIDKEY` in `config.env` (`windows-onboard.ps1`).
- **Fleet enroll scripts** (`macos/fleet-enroll.sh`, `windows/fleet-enroll.ps1`) —
  install fleetd from `FLEET_PKG_URL` / `FLEET_MSI_URL` (or a package staged in
  `installers/`), and **skip cleanly** with `fleetctl package` build-and-host
  guidance when neither is configured. `setup.sh` / `setup.ps1` now delegate to
  them instead of installing Fleet inline.
- **`--force` / `-Force`** on the Wazuh enrollment scripts, to enroll anyway when
  the 1515/1514 preflight check fails.
- README: how to build and host the org-specific Fleet package, and what
  `WAZUH_ENROLL_HOST` has to be able to reach.
- **Contribution governance:** PR template, `CONTRIBUTING.md`, `SECURITY.md`, `CODEOWNERS`,
  issue templates, and this changelog.
- **CI hardening:** new `shell-hygiene` (shebang + `set -u`) and `actionlint` (workflow lint)
  jobs; branch protection on `main` requiring green checks, signed commits, and linear history.
- `.editorconfig` for consistent charset, line endings, and trailing-whitespace handling.

### Fixed
- **Wazuh enrollment ignored `config.env`**: `setup.ps1` invoked `wazuh-enroll.ps1` with no
  arguments, so the child script fell back to its built-in `wazuh.example.com` default and
  never saw the configured `WAZUH_MANAGER` (or agent name / password). `setup.ps1` now
  forwards them. Fleet download failures now report the HTTP status, and a Cloudflare Access
  `403` says to check the `CF_ACCESS_*` service token rather than just "download failed".

### Changed
- **Installer centralization:** moved the Fleet packages and the macOS Chrome package to the gated VCSC deploy host (`deploy.scvolunteercenter.org`); Windows Chrome still installs from Google's enterprise MSI and RustDesk still auto-resolves from GitHub.
- **Cloudflare Access authentication:** made the Cloudflare Access service-token settings (`CF_ACCESS_HOST`, `CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET`) required for deploy-host fetches in `config.env`, and documented them in the README.
- **Office configuration and README:** documented `OFFICE_PIDKEY` and updated the README vendor installer references and configuration guide.
- Documented the professional PR workflow and CI gates in the README.

### Fixed
- **Wazuh enrollment no longer fails silently** against an HTTPS-only
  (e.g. Cloudflare-proxied) hostname: the 1515/1514 preflight now **aborts** with
  an actionable error — use a DNS-only record or the manager's LAN/VPN IP —
  instead of warning and enrolling blind (#16). The macOS check also falls back to
  bash `/dev/tcp` when `nc` is missing, rather than skipping.
- Dropped the misleading `siem.example.org` enrollment-host example that
  encouraged pointing enrollment at the dashboard hostname (#16).
- Colour codes in `macos/wazuh-enroll.sh` no longer print literally inside
  heredocs (usage text, troubleshooting, preflight guidance).
- **Failed enrollments are no longer reported as successful.** `agent-auth` exits
  0 on a rejected registration, and its result was discarded with `|| true`;
  the macOS script now judges the attempt on its output and on whether a key
  landed, and aborts with a diagnosis instead (#20). On a machine that was
  enrolled before, the key must be a *new* one — the stale key already in
  `client.keys` no longer counts as success.
- Enrollment failures are classified and explained. A reset points at the
  manager's own authd log first — it is the only place that says *why* — then
  covers the two usual verdicts: an invalid enrollment password, or a
  duplicate/stale agent record, with the `manage_agents -l` / `-r` removal
  commands. Windows reads the same verdict out of `ossec.log` after the MSI
  enrolls (#20).
- Preflight guidance and the troubleshooting block now call out the
  VPN-only-manager case: connect first, and expect disconnected agents whenever
  the tunnel drops (#20).
- **`agent-auth` was never passed the enrollment password.** The call used
  `-f <file>`, which is not an `agent-auth` option — it accepts `-P <password>`
  or reads `authd.pass`. agent-auth exited on the usage error without contacting
  the manager at all, and `|| true` hid it. The flag is gone; the password comes
  from `authd.pass`, which `write_authd_pass()` already writes moments earlier
  (and which keeps it out of `ps`). Found on the first real-machine test.
- A failed enrollment no longer claims "the manager refused the registration"
  when the manager was never reached: agent-auth usage errors and connection
  failures are now reported as what they are.
- **`macos/setup.sh` aborted on startup** with `RUSTDESK_DMG_ARM: unbound variable`
  for any kit built from `config.env.example`: the installer filenames
  (`RUSTDESK_DMG_ARM`, `RUSTDESK_DMG_INTEL`, `CHROME_PKG`) were referenced but
  never assigned. They now default in `setup.sh`, overridable in `config.env`.

## Prior work

### Added
- **Self-heal / drift-reconcile** (`h` menu option) for already-installed agents —
  repoints Fleet / Wazuh / RustDesk back to `config.env` when they drift or go offline
  (macOS `setup.sh` and Windows `setup.ps1`).
- **PowerShell CI:** parse every `*.ps1` with the PowerShell parser + PSScriptAnalyzer.
- **Runtime installer fetch:** Chrome, RustDesk, Wazuh, and Fleet installers download at
  run time (Fleet via `FLEET_PKG_URL` / `FLEET_MSI_URL`, optionally behind Cloudflare Access).

### Security
- Public, secret-free repository: all sensitive values externalized to a git-ignored
  `config.env`; `secret-scan` CI gate blocks tracked `config.env` and internal hosts/tokens.
