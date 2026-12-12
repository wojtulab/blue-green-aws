# AWS RDS Blue/Green Deployment Manager

Interactive PowerShell tool for managing AWS RDS instances, Blue/Green deployments, snapshots, and maintenance — built for DBA workflows with IAM Identity Center (SSO) authentication.

> **Author:** Wojciech Kuncewicz DBA

---

## Features

### RDS Instance Management

| Feature | Description |
|---------|-------------|
| **Start / Stop / Delete Instance(s)** | Multi-select batch operations with safety confirmations |
| **Monitor Instance State** | Real-time dashboard with live name filtering and PgUp/PgDn pagination |

### Blue/Green Deployments

| Feature | Description |
|---------|-------------|
| **Create Blue/Green Deployment** | Interactive wizard (change number, engine version, parameter group selection; optional checklist of green changes - instance class, storage type, size incl. shrinking, IOPS, throughput - only ticked items are asked); optimized pre-load (engine versions ~3-5s, parameter groups load in background) |
| **BG Deployment (multi OS patching only)** | Change number, Space-select several instances, summary, Enter: one plain deployment per source (same version, parameter group, class, storage; no tags) so AWS builds green on the current OS. Instances with Read Replicas are deselected (use the wizard) |
| **Monitor Deployment Status** | One deployment: full dashboard (status, tasks checklist, replica lag, engine versions, elapsed time). Several (SPACE / Ctrl+A): one table refreshed every 15 s (status, tasks, production -> other side) |
| **Execute Switchover** | Promote Green to production with safety checks |
| **Delete Blue/Green Deployment** | Pre-deletion replica lag check, auto-disable deletion protection. Several deployments: one action for all (resource only / old Blue / green), one final snapshot answer, one typed `DELETE <n>`; an old Blue inside the protection window is left out |
| **Upgrade Database Engine** | Pick one or more instances; the guided upgrade wizard runs for each in turn (`q` between them stops) |
| **Change Instance Type** | Pick one or more instances, then the new class from a filtered list of the classes AWS offers for the engine version, license, storage type and Multi-AZ of every one of them; apply now or in the maintenance window |
| **Update OS** | Batch system-update application with safeguards |
| **Notifications & Tracker** | Desktop Toast & sound alert on `AVAILABLE`/`FAILED`; isolated tracking of user deployments with auto-retention |

### Snapshots

| Feature | Description |
|---------|-------------|
| **Create Snapshot(s)** | One instance: custom name allowed. Several: parallel execution (PS7+). Quota pre-check (100 limit) |
| **Delete Snapshots** | Search, multi-select, bulk deletion |
| **Active Snapshots Progress** | Real-time progress monitor for in-flight snapshots |

### Reports

| Report | Description |
|--------|-------------|
| **Instance Details** | Full instance configuration dump |
| **Recent Snapshots / Last 30 Days** | Per-instance snapshot history |
| **Blue/Green Replica Lag** | Real-time CloudWatch metrics |
| **Database Logs** | Interactive log file viewer |
| **RDS Events (24h)** | Recent event stream |
| **Pending OS Upgrade** | Instances with pending maintenance |
| **DB All Details / Versions** | Cross-instance engine comparison |
| **Recommendation List** | AWS Compute Optimizer findings |
| **Storage Health** | CloudWatch storage metrics with Used% and color-coded thresholds |
| **Snapshot Retention Audit** | Manual snapshot age distribution and quota audit |
| **BG Patching Analysis** | Blue/Green patching readiness for one configured client (CSV) |
| **Minor Upgrade Sheet** | Highest minor (not major) upgrade target for a client's instance list, with a proposed patching date — `.xlsx` |

All reports support **CSV/HTML export**.

### EC2 Management

Basic EC2 instance operations: start, stop and create snapshots (one or more instances: Enter = the highlighted one, SPACE / Ctrl+A = several), remove snapshots, and reports.

### AWS Sessions

- **IAM Identity Center (SSO)** authentication flow
- **Cross-account role profiles** (`source_profile` chaining) — automatically resolves the root SSO profile for login (e.g. `child-role-profile → root-sso-profile`)
- Automatic SSO token refresh on expiration — streams the verification URL live and opens the default browser; URL is also visible in the terminal for copy/paste into incognito
- **Sign out of AWS** (Settings) — ends the SSO sessions of all clients (`aws sso logout`) and clears `~/.aws/sso/cache` and `~/.aws/cli/cache`, including assumed-role keys; AWS config and credentials files stay
- Color-coded profiles by environment: 🟢 Read-Only | 🟠 Non-Prod RW | 🔴 Prod RW

---

## Requirements

| Requirement | Version |
|-------------|---------|
| **PowerShell** | 7 (still starts on 5.1, slower: no parallel execution) |
| **AWS CLI** | v2, configured with IAM Identity Center |
| **OS** | Windows (primary), Linux/macOS (partial) |

---

## Installation (Windows)

1. **PowerShell 7**: `winget install --id Microsoft.PowerShell --source winget`, or the `.msi` from the [PowerShell releases page](https://github.com/PowerShell/PowerShell/releases/latest).
2. **AWS CLI v2** from the [AWS CLI page](https://aws.amazon.com/cli/); check with `aws --version`. You can skip steps 1 and 2: without AWS CLI v2 the tool offers a list of required programs at the start.
3. **Download the tool**: [**one zip with the whole tool**](https://github.com/wojtulab/blue-green-aws/archive/refs/heads/main.zip) (the same as **Code → Download ZIP**), and unpack the contents of its `blue-green-aws-main` folder to a folder, e.g. `C:\Tools\rds-manager\`. Keep the `src\` folder next to `rds_bg_manager.ps1` — the main file loads the parts from there and checks them against `src.manifest.json`.
4. **Run**: double-click **`START_HERE.bat`**. It unblocks the downloaded files (including `src\*.ps1`), bypasses the execution policy for this run and starts PowerShell 7, or Windows PowerShell 5.1 when 7 is not installed.

**Required programs** (also in Settings) shows what is installed and what is missing: AWS CLI v2 and PowerShell 7 (the tool still starts on 5.1). A separate list holds recommended programs, which are not necessary: Chrome or Edge, KeePass 2 and the KeePassHttp plugin, all for automatic SSO login. After your `y` it installs a missing program with the shown `winget` command (there is no winget package for the plugin in this list), or it opens the official download page. Licence questions and the Windows administrator prompt stay with you. It does not update installed programs.

Manual start: `pwsh -ExecutionPolicy Bypass -File .\rds_bg_manager.ps1` (unblock first: `Get-ChildItem -Recurse *.ps1 | Unblock-File`).

---

## Updating

At startup the tool checks whether a newer version is published (10 s timeout) and, if you agree, opens this repository in the browser. **It never downloads or replaces itself** — you update by hand:

1. Close the tool.
2. **Delete the old `src\` folder** — the tool refuses to start when `src\` holds a part not listed in `src.manifest.json`.
3. Download the [new zip](https://github.com/wojtulab/blue-green-aws/archive/refs/heads/main.zip), open its `blue-green-aws-main` folder and copy **its contents** over your folder (not the `blue-green-aws-main` folder itself).
4. Start with **`START_HERE.bat`**. Old files in the main folder can be deleted: `rds_bg_manager.bat` (now `START_HERE.bat`), `README.md`, `schema_patching_bg.txt` and `create_sqlserver_login.sql` (now in `readme\`).

Your `rds_bg_manager.settings.json`, `clients\`, `logs\`, `reports\` and `sqlbuilds.json` stay untouched.

---

### AWS CLI Setup

The tool requires AWS CLI v2 with at least one SSO profile configured:

```powershell
aws configure sso
```

Profiles should be defined in `%USERPROFILE%\.aws\config` with optional `env` and `type` fields for color-coding:

```ini
[sso-session my-company]
sso_start_url = https://my-company.awsapps.com/start/
sso_region = eu-west-1
sso_registration_scopes = sso:account:access

[profile my-prod-admin]
sso_session = my-company
sso_account_id = 123456789012
sso_role_name = AdministratorAccess
region = eu-west-1
# Optional metadata for UI color-coding:
env = prod
type = rw
```

Cross-account role profiles (assume-role via `source_profile`) are also supported — the tool automatically resolves the login chain:

```ini
[profile my-cross-account]
source_profile = my-prod-admin
role_arn = arn:aws:iam::999999999999:role/MyRole
region = eu-west-1
env = prod
type = rw
```

---


---

## Configuration

**`rds_bg_manager.config.psd1`** (next to the script) — data only, no code:

| Key | Description |
|-----|-------------|
| `WindowTitle` | Terminal window title |
| `UpdateUrl` | Raw URL of this repo's `src/00-Header.ps1` — version check only |
| `RepoUrl` | Page opened in the browser when a newer version is out (must be `https://`) |
| `LogFileFormat` | Log file name pattern (`{0}` = date) |
| `SsoAllowedHosts` | Extra login hosts the optional SSO automation may type credentials into (e.g. a company ADFS page) |
| `SsoPasskey` | Windows passkey window during the optional SSO automation: `Manual` (default, you pick), `SecurityKey` or `Phone` (QR code); also in Settings |
| `ProtectionWindowHours` | Hours after a switchover during which deleting the old Blue needs its name typed (default 24) |

**Passkey window.** With `SecurityKey` or `Phone` the SSO automation picks that line in the Windows Security window; touching the key, its PIN and scanning the QR code stay with you. After the pick that window is kept above the others, and nothing is clicked or typed on the login page while it is open. Windows updates since January 2026 ([KB5080542](https://support.microsoft.com/en-us/topic/new-behavior-restricting-certain-applications-to-autofill-credentials-introduced-by-the-windows-january-2026-security-update-29c0bc94-2588-41f9-8534-f058aa5214d5)) accept this only from programs **run as administrator**, which Microsoft describes as a temporary mitigation for tightly controlled environments. With one of these values and automatic SSO login on, the tool asks for those rights at the start through the normal Windows prompt (UAC) and opens in a new window. If you answer No, it shows a warning, keeps working, and you pick the line yourself; `Manual` turns the prompt off. Use the same Windows account in the prompt (with another one the tool stops), keep the tool folder writable by administrators only, and check your company policy first. Supported Windows display languages: English, Polish, French.

Choices made in the **Settings** menu are saved in `rds_bg_manager.settings.json` (created by the tool; contains no secrets — it is not part of this repo).

---

## Keyboard Controls

### Menus

| Key | Action |
|-----|--------|
| `↑` `↓` | Navigate |
| `Enter` | Select |
| `Space` | Toggle selection (multi-select menus) |
| `Esc` | Back / Cancel |
| `F1` | Return to Client/Session selection |
| `F5` | Force cache refresh |
| Type text | Live search filter |

### Monitor Views

| Key | Action |
|-----|--------|
| Type text | Live filter by instance name |
| `Backspace` | Remove last filter character |
| `Esc` | Clear filter (or exit if filter empty) |
| `PgUp` / `PgDn` | Navigate pages |
| `F5` | Force data refresh |
| `Enter` | Exit monitor |

---

## Minor Upgrade Sheet (RDS Management → Other Reports)

Works for the client chosen in **Settings → Minor upgrade sheet client**.

1. Put the client's instance list in `clients\<SSO session name>.tsv` — one instance per line, tab-separated: `DBInstanceID`, `ENV` (`prod`/`nonprod`), `Type`, `Client`, `Engine` (optional further columns up to 12; cells pasted from Excel work). If the file is missing, the tool writes `clients\_EXAMPLE.tsv`.
2. The tool scans every AWS profile of the client in the chosen regions (Enter = `eu-west-1` + `eu-west-3`, any other text = choose from a list) and looks up instances it did not find in the other European regions.
3. Target = the highest valid upgrade target that is **not** a major version upgrade.
4. Output: `reports\MinorUpgrade_<client>_<time>.xlsx` with a proposed patching date — nonprod next week at 12:00, prod a week later at 20:00, Monday–Thursday (Friday as spare), at most *N* servers per day (Settings).

Rows with Type `sur EC2` (SQL Server on EC2) are read through SSM Run Command (registry read only, no change on the machine). The SSO role needs `ssm:DescribeInstanceInformation`, `ssm:SendCommand` and `ssm:ListCommandInvocations`; without them those rows are listed as **EC2 NOT COVERED** — use `Check-SqlVersions.ps1 -Local` on the server instead.

---

## Check-SqlVersions.ps1 (standalone)

SQL Server version and CU check against the dbatools build list — no AWS, PowerShell 5.1+.

```powershell
.\Check-SqlVersions.ps1 -UpdateBuilds          # download sqlbuilds.json (machine with internet)
.\Check-SqlVersions.ps1                        # scan the servers from clients\*.lst with one SQL login
.\Check-SqlVersions.ps1 -Local                 # on the server itself (RDP): registry, no login, TSV for Excel
```

Server list line: `name<TAB>ip<TAB>domain` (ip and domain optional; name may carry `\instance` or `,port`). Create the minimal login with `readme\create_sqlserver_login.sql` (CONNECT SQL only). Output: `sql_versions_report.csv` and a console table (Product, Build, CU, LatestCU, CUsBehind, SupportedUntil, Status).

---

## Files

```
START_HERE.bat                  Windows launcher (unblock, bypass policy, prefers pwsh)
rds_bg_manager.ps1              Main file: checks src\ against src.manifest.json and loads it
src\*.ps1, src.manifest.json    The tool's code, in parts
rds_bg_manager.config.psd1      Configuration
Check-SqlVersions.ps1           Standalone SQL Server version check
readme\README.md                This file
readme\create_sqlserver_login.sql  Minimal login for Check-SqlVersions.ps1
readme\schema_patching_bg.txt   Input format for BG Patching Analysis

Created by the tool:
rds_bg_manager.settings.json    Settings menu choices
rds_bg_notifications.json       Notifications & tracking
logs\                           Daily log, audit log (audit_YYYYMM.jsonl), deployment tracker
reports\                        Report exports
clients\                        Your client instance / server lists
```

Reports and inventories contain instance names — keep them out of public places.

---

## License

Internal tool — © Wojciech Kuncewicz
