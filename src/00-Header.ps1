# VERSION: 2026.12.10.58
<#
.SYNOPSIS
    AWS RDS Blue/Green Deployment Manager
    Platform: Windows (PowerShell)
    Dependencies: AWS CLI v2 configured with IAM Identity Center (SSO)

.AUTHOR
    Wojciech Kuncewicz DBA

.CHANGELOG
    2026-11-25 (.20)
    - Minor upgrade sheet: 'sur EC2' rows (SQL Server on EC2) are no longer skipped. The machine is found read-only
      (ec2 describe-instances + ssm describe-instance-information: instance id, SSM computer name, Name tag or IP), then,
      after a y/N question, SSM Run Command (AWS-RunPowerShellScript) reads the registry build of the instances. send-command
      goes through Invoke-AWS-WithRetry: audited, refused on read-only profiles and on PROD without audit, printed only in dry
      run. F = registry build, K/L = newest build of the same branch from sqlbuilds.json (dbatools list next to the script,
      download offered when missing or > 45 days). Non-SQL engines, Linux, no SSM agent, ambiguous names, N, dry run and refusals
      go to "EC2 NOT COVERED". New part 41d-minor-sheet-ec2.ps1 (comparison ported from Check-SqlVersions.ps1, parity test).
    2026-11-25 (.19)
    - Snapshot monitor: instance and cluster snapshots are read at once (Invoke-ParallelAws) instead of one after the other;
      a failed read is repeated the old way (Invoke-AwsJson), so errors and the "Cluster snapshots unavailable" warning are unchanged.
    2026-11-25 (.18)
    - Client Resource Inventory: the scan of profile/region units shows a percent line ("Scanning 19 unit(s), up to 5 at a
      time... ( 42%)", Invoke-InventoryScanPool -ProgressText) instead of a silent wait.
    2026-11-25 (.17)
    - Minor upgrade sheet: the silent step after the instance scan (describe-db-engine-versions, one call per
      engine+version+region, was sequential) now runs in parallel with its own percent line; failures fall back to the
      one-by-one call with retries as before.
    2026-11-25 (.16)
    - Progress in percent for the parallel credential check and the Minor upgrade sheet scan: one line redrawn in place,
      e.g. "Checking credentials of 21 profile(s)... ( 32%)" (Invoke-ParallelAws -ProgressText).
    2026-11-25 (.15)
    - Faster credential check and Minor upgrade sheet scan: 'sts get-caller-identity' for all profiles
      (Get-InventoryProfileAuthStates, also used by the inventory) and 'describe-db-instances' for all profile x region
      units run in one runspace pool (Invoke-ParallelAws, 8 / 6 at a time, works on PowerShell 5.1) instead of one by
      one. A scan unit that failed with throttling/expired SSO/network is repeated through Invoke-AWS-WithRetry.
    2026-11-25 (.14)
    - Minor upgrade sheet (.25): column M = Y/N (N = copied, not scanned or planned), N = mailing group (input only: M-O of the sheet stay
      empty), P = proposed patching date d/M/yyyy HH:mm:ss (nonprod next week 12:00, prod the week after 20:00, Mon-Thu + Friday reserve, MaxPatchPerDay in Settings).
    - Minor upgrade sheet: the reference file may hold up to 12 columns (A-L). Engine (E) and G-J are copied from the
      file, F comes from AWS, K/L are copied except the computed one (K nonprod / L prod) which is the highest minor
      or EMPTY when there is none. A file with only A-E still works.
    - EC2 rows are recognised by the Type column only ('sur EC2'; with space separators the two cells 'sur' 'EC2'),
      no longer by "EC2" anywhere in the line; the number skipped is printed.
    - describe-db-instances failures (e.g. AccessDenied after a successful sts) join the NOT SCANNED block with the
      plain-words hint; 'Not found, possibly in those profiles' appears when anything was not scanned.
    - Version cache key is Engine|Version|Region. The file is read as UTF-16 LE/BE or UTF-8 by BOM; without BOM as
      strict UTF-8 with a Latin-1 fallback (Excel "Unicode Text" files work).
    2026-11-25 (.13)
    - Profiles that cannot be scanned (inventory and Minor upgrade sheet): the full AWS message (600 characters, was 200)
      plus a plain hint (e.g. AssumeRole AccessDenied = your user may not assume that role). The Minor upgrade sheet
      ends with a NOT SCANNED block and the reference instances that were not found (possibly in those profiles).
    2026-11-25 (.12)
    - Minor upgrade sheet: tolerant reference file. Found as clients\<client>.tsv or any <client>.* (.txt, .csv,
      hidden-extension .tsv.txt); columns split on tab, ';', ',', two spaces or single spaces; '#' lines ignored.
      When the file is missing the report writes clients\_EXAMPLE.tsv (synthetic rows) and prints its path.
    2026-11-25 (.11)
    - New report "Minor upgrade sheet" (RDS Management -> Other Reports), for ONE client chosen in Settings
      ("Minor upgrade sheet client", MinorSheetClient in rds_bg_manager.settings.json). Reads the instances from
      clients\<client>.tsv (DBInstanceID, ENV, Type BDD, Client, Engine; tab separated, pasted from Excel; local file,
      never committed), scans ALL AWS profiles of the client (optional extra regions), takes the current engine and
      version from AWS and the highest MINOR upgrade from describe-db-engine-versions (ValidUpgradeTarget, major
      upgrades excluded). Writes reports\MinorUpgrade_<client>_<time>.xlsx in the columns of the customer's sheet:
      the target goes to K (nonprod) or L (prod). Read-only. Rows of type EC2 are skipped.
    2026-11-25 (.10)
    - Report renamed to "BG patching analysis" (Other Reports menu, screen titles). CSV names stay PatchingAnalysis_*
      so the NEW/REMOVED comparison with earlier reports keeps working.
    - The report is available for one client only: Settings -> "BG patching analysis client" picks the SSO session
      (Select-ClientSetting), saved as PatchingClient in rds_bg_manager.settings.json. Not set or another client =
      the report refuses to run (Test-PatchingClient).
    2026-11-18 (.09)
    - Switchover (single and batch): optional retries after an AWS ROLLBACK (busy database, switchover timeout passed).
      Asked once before the PROMOTE confirmation: "Retries after an AWS rollback (0-3)" (default 0 = off) and minutes
      between retries. Each retry (Invoke-BGSwRollbackRetry) follows a pause (ESC stops), a fresh check (AVAILABLE, tasks
      COMPLETED, no new blocking check), a wait for replica lag <= 1 s and a 60 s countdown (ESC cancels). Only a
      ROLLED_BACK seen after SWITCHOVER_IN_PROGRESS is retried - never SWITCHOVER_FAILED, INVALID_CONFIGURATION,
      TIMED_OUT or STOPPED_WAITING. Snapshot and state file are not repeated; the timeout stays the same.
    2026-11-17 (.08)
    - Patching analysis CSV: Current Version / Upgrade Versions like 16.10 are written as ="16.10" (Export-Report
      -TextColumns -> ConvertTo-ExportCsv), so Excel does not turn them into 16.1 or a date (pl-PL). Only NN.NN
      values in those columns; the formula guard stays for every other cell.
    2026-11-17 (.07)
    - Patching analysis (review fixes): a lone date of another environment is no longer given to the rows of this
      one; the validator reports a target with spaces ("11.4.13 and OS update") as ERROR with a hint and two dates
      for one environment as WARN; the text check no longer counts green instances of unfinished deployments
      (Get-PatchingBlueGreenMembers shared with the report rows). Tests and README use synthetic instance names.
    2026-11-17 (.06)
    - Patching analysis: confirmation step after the customer text - "HOW THE SCRIPT UNDERSTOOD THE TEXT" (dates per
      environment, per engine the change and the number of instances of the profile it applies to, engines missing
      from the text) plus the validator. Not as meant: "Edit the pasted text" opens the ORIGINAL pasted text in an
      editor (Notepad on Windows), "Edit the normalized text" opens the normalized form, "Paste the text again";
      after every change the text is read and shown again.
    2026-11-17 (.05)
    - Patching analysis: validator for the customer text. After parsing, the screen shows the normalized text
      (the schema the parser reads, editable and pasteable again), findings (ERROR = line not understood / no data,
      WARN = no date, unconfirmed date, version differs from AWS, engine only on one side, duplicate engine) and the
      schema; choices: accept / correct (paste again) / cancel. More arrows accepted (=>, en/em dash). Fixed: the
      manual window was lost (no Windows field), "planned date:" without a date was read as a date.
    2026-11-17 (.04)
    - Patching analysis: the customer's ticket text is read as is - numbered lists, markdown links, "X + OS Update",
      several 'planned date' lines. Dates are kept per environment ((NON-PROD) / (PROD) in the line) and every row
      gets the window of its own environment; the dates found are listed on the screen.
    2026-11-17 (.03)
    - Patching analysis: 'OS Update only' from the customer no longer fills 'Upgrade Versions' (read as "OS update
      needed" on rows without a pending system-update) - the column holds the current version, the customer's
      choice goes to Comments. Green instances of unfinished Blue/Green deployments are left out (created on the
      new OS, always N); their blue gets "BG deployment exists: green <id> (<status>)".
    2026-11-17 (.02)
    - Patching analysis: environment menu (PROD / NONPROD / ALL) - one profile holds both; environment by
      instance name from PatchingEnvPatterns (name -> regex) in rds_bg_manager.settings.json; separate CSV and
      previous-report comparison per environment (PatchingAnalysis-<ENV>_...); instances matching no pattern listed.
    2026-11-17 (.01)
    - FEATURE: Patching analysis (RDS Management > Other Reports): Blue/Green pre-check of the current profile
      as CSV in the customer checklist layout (current version, target from the customer's answer, OS update
      pending, storage config upgrade, window, BG needed with reason, Snagview name, NEW/REMOVED vs the previous
      report). Customer answer pasted / read from .txt or typed per engine. Snagview names only from
      SnagviewMap in rds_bg_manager.settings.json (not committed).
    2026-11-13 (.06) - audit implementation (docs/AUDIT_AND_ROADMAP, local):
      W-1/R5: one mutation gate (RO profile, PROD without audit) for the wrapper and the parallel fan-outs;
              parallel runner Invoke-ParallelAws (runspace pool, works on 5.1); STARTED/OK audit pairs with ids;
              unfinished calls shown at start; per-call telemetry in logs\aws_calls_yyyyMM.jsonl.
      W-2: old Blue is stopped only after a passed verification (single and batch).
      W-3/W-4/DBA-14/15: automated backups kept; protection window (ProtectionWindowHours) with typed name;
              deployment resource deleted before protection is switched off; delete targets cross-checked.
      W-5: INVALID_CONFIGURATION roles are uncertain; production cross-check before any delete.
      W-6/W-7/R3: lag metric by engine; -1 = BROKEN (never READY); no NA; errors reported as errors.
      W-8/W-9: pending-reboot on replication parameters = FAIL; custom group replaced by default needs DEFAULT.
      W-10: failed inventory calls counted in the footer. W-11: SSO login offered once a minute per profile.
      W-12: secrets never go through cmdlets (ConvertTo-JsStringLiteral).
      SEC2-5..11, 14: exact allowed hosts, AWS-owned start URL check, KeePassHttp loopback + verifier,
              data-only config (.psd1), manifest of parts (src.manifest.json), hash-chained audit, classifier.
      R2: state saved before a switchover (logs\switchover_*.json); verification compares with it.
      Architecture: parts over 1000 lines split at function boundaries (inventory of functions and statements unchanged).
    2026-11-13 (.05)
    - SSO automation BUGFIX (the actual reason .03 and .04 could not attach to a tab): Invoke-RestMethod
      emits a JSON array as ONE object, so @(Invoke-RestMethod .../json/list) was an array holding one
      array. In the pipeline $_ was then the whole list and $_.type returned every type joined
      ("browser_ui page browser_ui service_worker ..."), so no filter could ever match a single target.
      The code that worked piped the result straight into Where-Object, which unrolls it.
      Get-SsoDebuggerTargetList now unrolls it explicitly, and the diagnostic prints one line per target.

    2026-11-13 (.04)
    - SSO automation BUGFIX: .03 excluded every chrome:// target, including the ordinary tab the window
      starts on, so no tab could be attached and the tool gave up with "Failed to connect to CDP port".
      Only Chrome's own UI widgets are excluded now (*.top-chrome, devtools://, chrome-extension://,
      chrome-untrusted://); a chrome://new-tab-page tab stays attachable, and credentials are still
      guarded separately by Test-SsoActiveTabAllowed before anything is typed.
    - When no tab can be attached, the DevTools target list (type + url) is printed and written to
      logs\rds_manager_*.log instead of only the port number.
    - The target list is read from '/json/list' and, if that yields nothing, from the older '/json'.

    2026-11-13 (.03)
    - SSO automation BUGFIX (this is why automated login stopped working, not the host allowlist):
      Chrome exposes its own UI as DevTools targets of type 'page' (chrome://omnibox-popup.top-chrome,
      devtools://, chrome-extension://). The tab picker fell back to the first target in the list, so the
      automation could attach to the omnibox popup and every credential check then refused the host
      'omnibox-popup.top-chrome'. Get-SsoDebuggerTargets keeps only http(s)/about:blank pages, and the
      picker prefers a tab already on an allowed login host (no hard-coded company names any more).
    - Reading the tab url is retried: during a navigation the target is briefly absent from the DevTools
      listing, which refused a correct page once per step ("the tab url could not be read from DevTools").
    - The blocked host also goes to logs\rds_manager_*.log, and only 4 CONSECUTIVE refusals stop the
      automation (a single transient miss no longer counts).

    2026-11-13 (.02)
    - SSO automation: a SEC-1 refusal now says WHICH host the page was on and prints the exact
      SsoAllowedHosts line to add (Write-SsoBlockedHint); after three refusals the automation stops and
      hands the open browser window to the user instead of retrying the same page until the timeout.
      Before, the only message was "the page is not on an allowed https host", which is indistinguishable
      from a broken tool.

    2026-11-13 (.01)
    - ARCHITECTURE: the tool ships as a loader (rds_bg_manager.ps1) plus the parts in src\ - the single
      built file is gone. The loader dot-sources every src\*.ps1 in ordinal order.
    - UPDATES: no self-update any more. The tool only CHECKS the published version and, when the user
      agrees, opens Config.RepoUrl in the browser so the files are downloaded by hand. Nothing is
      downloaded over the running script, nothing is replaced, no backups are made. Removed:
      Install-OtaUpdate, Test-OtaHash, Remove-OtaOldBackups, Restart-OtaScript, Get-OtaSignatureInfo,
      Get-OtaHashUrl and the config keys UpdateHashUrl, UpdateRequireHash, UpdateBackupCount.
    - The running version now comes from $script:ToolVersion in this part (the loader has no
      '# VERSION:' header), and the published version from the '# VERSION:' line of Config.UpdateUrl,
      which must point at the raw src/00-Header.ps1 of the release repo.

    2026-11-12 (.03)
    - PRIVACY: the KeePass lookup heuristic no longer carries customer names. They come from
      Config.SsoKeePassHints, which is read ONLY from rds_bg_manager.settings.json (never committed) and is
      rejected in rds_bg_manager.config.ps1, because that file is committed; build.ps1 has a leak guard
      (.leakwords, $env:RDS_LEAKWORDS) that fails the build if such a name reaches the published single file.
    - A hint needs at least 3 characters of [A-Za-z0-9._-]; two hints matching one profile mean automated
      login uses no hint at all (it must not guess whose credentials to type), and a hint-derived KeePass key
      is remembered for that profile only, never for the root profile or the whole SSO session.
    2026-11-12
    - AUDIT FIXES (docs/audyt-modules-2026-11-11): BG-1 ESC/Ctrl+C/timeout while waiting for the Blue/Green resource now aborts the delete (nothing is deleted, protection restored); BG-2 replica-lag gate (Get-BGSwLagGate: READY/BLOCKED/UNKNOWN/NA) - a missing fresh datapoint needs FORCE (single) or excludes the deployment (batch), Aurora without measurable lag is a documented exception; BG-3 batch lag retry pause is interruptible; BG-4 SSG-MONITORING tag step runs only after the CREATE confirmation; BG-6 FORCE on switchover is audited.
    - OPS-1 all instance-cache invalidations use Clear-InstanceCache; OPS-3 manual RDS/EC2 snapshot deletion skips keep/retain/do-not-delete tags; OPS-4 delete without final snapshot passes --no-delete-automated-backups.
    - SECURITY: SEC-1 host of the SSO page is checked in PowerShell (DevTools tab URL) right before credentials are typed; SEC-2 exact hosts only (sso_start_url host, AWS OIDC hosts, Microsoft login hosts), KeePass SSO-Origins no longer adds hosts; SEC-6 read-only profiles never use the parallel path; SEC-9/10 PROD: stopping old Blue needs the typed name, tag toggle defaults to No; SEC-11 several matching KeePass entries refuse automation; CORE-7 (owner decision) a mutating call on a PROD profile is blocked when the audit log cannot be written.
    - CORE-2 session check opens the SSO login only for Auth errors.
    2026-10-19
    - ARCHITECTURE: developed as parts in src\ and built into this single file by build.ps1 (UTF-8 with BOM,
      parse check, SHA-256 file for OTA). Do not edit rds_bg_manager.ps1 directly. See docs\DEVELOPMENT.md.
    - BUGFIX (critical): the script did not start on Windows PowerShell 5.1 - without a BOM, 5.1 read it as ANSI
      and characters like the em dash became quotes (44 parse errors). The file now has a BOM.
    - BUGFIX (critical): switching profile (F1) kept the active instance, the instance/Blue-Green caches and the
      cache warm-up job of the previous account - actions could hit a same-named instance in the new account.
      All state is reset on profile/region change and every cache is keyed by profile|region.
    - BUGFIX (critical): F5/F1 in selection menus were used as list indices ($list[-98] = an item from the end):
      wrong active instance/EC2/deployment/upgrade target, F5 on the client screen closed the tool, ESC in EC2
      snapshot delete could delete the LAST snapshot. All menus go through Resolve-MenuResult.
    - BUGFIX (critical): after a switchover the old Blue could fall back to the ORIGINAL name (= new production)
      and be stopped by default. The old Blue is now resolved from a fresh describe or the stop is skipped.
    - BUGFIX (critical): Delete Instance(s) with a final snapshot always failed (--db-snapshot-identifier is not a
      delete-db-instance option) after deletion protection was already disabled. Fixed flag; protection is
      restored when a delete fails; replicas/Aurora members handled.
    - BUGFIX (critical): Delete Blue/Green offered the current PRODUCTION with --skip-final-snapshot. Roles are
      shown, production is never offered, final snapshots by default, typed resource name.
    - BUGFIX: AWS wrapper returned $null after exhausted throttling retries (operations reported success) and
      mixed CLI warnings (stderr) into JSON. It now throws, classifies errors and keeps stderr apart.
    - BUGFIX: auto-switchover [W] still waited for input; switchover timeout validated (30-3600 s), failures and
      rollbacks detected; snapshot quota uses the separate instance/cluster quotas; retention audit no longer
      crashes on snapshots being created; tracked deployments that were deleted no longer stay pending forever;
      PS 5.1 multi-snapshot path reported failures as OK; numeric engine-version sorting; case-sensitive PG compare.
    - SECURITY: OTA downloads are verified with SHA-256 (and Authenticode when the local script is signed),
      written byte-for-byte, kept in timestamped backups; the update prompt defaults to No.
    - SAFETY: environment classes from ~/.aws/config (missing env = PROD), read-only profiles blocked for every
      change, PROD confirmations require the resource name, profile/account/region shown before every action.
    - FEATURE: dry-run mode and an audit log (logs\audit_yyyyMM.jsonl) of every changing AWS call; audit viewer.
    - FEATURE: region switcher; account ID and region in the header.
    - FEATURE: Blue/Green pre-flight validator; advanced create options (instance class, storage type/size,
      IOPS/throughput, tags); Aurora Blue/Green; post-switchover verification and tagging of the old Blue.
    - FEATURE: Snapshot Tools - copy to another region, share with accounts, retention cleanup with preview.
    - FEATURE: database log viewer - full download, search, follow mode. JSON export; export file names contain
      profile, account and time.
    - PERFORMANCE: non-blocking background deployment watcher; no more one-process-per-version job storm in the
      Blue/Green wizard; batched CloudWatch calls (monitor, storage health); thread jobs on PS7.
    - UX: Monitor export moved to F2 (filter accepts 'e'); PgUp/PgDn/Home/End in menus; 'q' closes menus without a
      filter box; ESC leaves RDS/EC2/report menus.
    - TESTS/CI: Pester suite with a fake AWS CLI (tests\), PSScriptAnalyzer settings, GitHub Actions on
      Windows PowerShell 5.1 and PowerShell 7.

    2026-10-16
    - FEATURE: Blue/Green Deployment Notifications & Tracker:
      * Desktop Toast notification (Windows WinRT/NotifyIcon / Linux notify-send) and sound chime when deployment reaches AVAILABLE (ready for switchover) or FAILED.
      * Isolated tracking of ONLY user-created/user-selected deployments in local state file (`logs/tracked_deployments.json`), completely ignoring other concurrent AWS deployments.
      * External configuration file `rds_bg_notifications.json` with dedicated TUI settings menu (`Show-NotificationSettings-Menu`).
      * Auto-track option (ALWAYS notify without asking / ASK / DISABLED) configurable per user.
      * Background checking while idle in any menu and integrated readiness alert in `Monitor-BGStatus-Interactive`.
      * Interactive attachment of existing AWS deployments (`Add-ExistingBGDeployments-Interactive`) with live search/filtering and multi-select (SPACE to select, ENTER to confirm).
      * Retention policy & automatic cleanup (`Cleanup-TrackedBGDeployments`): configurable `RetentionDays` (default: 7 days) automatically purges completed records (`Notified: true`) older than retention window.
    - FEATURE: 'Create Blue/Green Deployment' UI enhancements:
      * Target Engine Version: Minor upgrades highlighted in Green, Major upgrades highlighted in Yellow (less safe), 'Keep Current' highlighted in Cyan and pre-selected by default (toggable with SPACE).
      * Parameter Group: Shows current instance Parameter Group in title, exact-match current PG highlighted in Green with [CURRENT] tag, and pre-selected by default.
      * TUI Engine: Added -InitialSelection support to Show-Menu and Invoke-InteractiveViewportSelection with multi-select semantic color preservation.
    2026-10-09
    - CHANGE: Daily log files (`rds_manager_YYYYMMDD.log`) now go to a `logs` folder next to the script (created on startup) instead of the current directory. An absolute `LogFileFormat` in the config is still honoured.
    - FEATURE: Client Resource Inventory module "AWS recommendations" (column AWSRecs): active RDS Recommendations (`rds describe-db-recommendations`) plus Compute Optimizer findings for RDS instances/storage and EC2 (non-Optimized only, with the suggested size). Compute Optimizer needs opt-in per account; if it is not enabled the failed call shows up under "Scan problems".
    - FEATURE: Client Resource Inventory now opens a module menu before the scan (SPACE = add, ENTER = start). Nothing selected = the original 7-column scan, unchanged. Modules: Account ID, Multi-region (asks for regions / 'all'), Storage (type/GB/IOPS/throughput/autoscaling max; EC2 via EBS volumes), Availability (Multi-AZ, AZ, writer/reader/replica role), Security (encryption, public, deletion protection, IAM auth, CA cert), Configuration (created, backup days, auto minor upgrade, maint. window, parameter group, PI, Serverless v2 ACU, AMI, IAM profile), Tags, Blue/Green source/target, Manual snapshots (count/GB), Usage (14-day CPU / max connections from CloudWatch), Pending maintenance, Audit flags (NOENC PUBLIC NO-BACKUP NO-DELPROT SINGLE-AZ GP2 STOPPED OLD-CA IDLE ...), Waste finder (unattached EBS, unassociated Elastic IPs, orphaned manual snapshots), Other services (RDS Proxy, ElastiCache, OpenSearch), Cost (last month's RDS/EC2 bill from Cost Explorer), Scan problems (failed calls grouped per profile/region instead of silently skipped), Summary.
    - CHANGE: Exports (CSV/HTML) now default to a `reports` folder next to the script (created on demand). HTML header shows "Created by: <OS username, no domain>" instead of the AWS profile.
    - REMOVED: "AWS Sessions (Assume/Granted)" main menu entry and `Show-AWSSessions-Menu`.
    - FEATURE: HTML export (`Export-Report`, all reports) is now interactive: global search, per-column filters (dropdown for <=15 distinct values), click-to-sort, row checkboxes + "selected only", column show/hide, CSV download of selected/visible rows; sticky header, stronger zebra striping, colored pills for Type/Profile/Status and chips for audit Flags.
    - FEATURE: Client Resource Inventory asks which profiles of the client to scan (SPACE = pick, nothing selected = all; skipped when the client has one profile).
    - REFACTOR: the PS7-parallel and PS5.1-sequential inventory scans shared ~190 duplicated lines; both now run one scan scriptblock (`$script:InventoryScanBlock`) per profile x region.
    - UX: with modules selected the report is printed as one table per resource type, empty columns hidden, columns split into chunks that fit the console width. CSV/HTML export always contains every selected column.
    2026-07-08
    - FEATURE: Post-switchover "Zatrzymac stary Blue?" prompt now defaults to Yes — Enter stops the old Blue instance, type 'n' to skip. Forces apps still pointed at the old endpoint to fail over to the new one.
    - FEATURE: `New-BGDeployment-Interactive` asks for a task number before naming the deployment; if given, it's appended to the default name (`bg-deployment-<source>-<task>`). Remembered for the session in `$global:LastBGTaskNr` — next deployment offers Enter-to-reuse or 'x' to clear.
    - BUGFIX: `Invoke-SSOLogin` only auto-opened the browser for `*.awsapps.com` URLs; newer `aws sso login` OIDC flows use `oidc.<region>.amazonaws.com`, which was rejected and printed a redundant "Unexpected SSO URL" warning instead of opening the browser. Domain check now also accepts `*.amazonaws.com`.

    2026-06-17
    - FEATURE: Tag Management (`Set-RDSMonitoringTag-Interactive`) — multi-select RDS instances and toggle SSG-MONITORING tag (ENABLE/DISABLE). Instances without the tag are skipped with a message (tag is never created from scratch).
    - FEATURE: `Invoke-MonitoringTagToggle` — inline helper to toggle SSG-MONITORING on a single instance; used by keyboard shortcut M in upgrade/BG flows.
    - UX: Press M in `Upgrade-Database-Interactive` confirmation screen to toggle SSG-MONITORING before proceeding. Loop allows multiple toggles; tag value refreshes after each change.
    - UX: Press M in `Monitor-BGStatus-Interactive` live dashboard to toggle SSG-MONITORING on Blue (Source) instance. Monitor pauses, applies change, resumes on Enter.
    - UX: Press M in `New-BGDeployment-Interactive` wizard before deployment creation to toggle SSG-MONITORING on source instance.
    - UX: Upgrade Confirmation screen shows SSG-MONITORING tag value (red=ENABLE, green=DISABLE, gray=not set).
    - UX: Tag Management selection list shows colored ENABLE/GREEN, DISABLE/RED, ---/GRAY values with column headers (Instance / Monitoring / Status) and F5 refresh.
    - BUGFIX: Read-Only profile detection uses `type` field from `~/.aws/config` metadata instead of profile name regex — fixes false positive on profiles like CUSTOM-PROD that contain "ro" in name.
    - BUGFIX: Manual snapshot count now sums instance snapshots + Aurora cluster snapshots (was instance-only). Quota fetched from AWS Service Quotas API (L-272F1212) instead of hardcoded 100.
    - BUGFIX: Snapshot quota check now supports force-bypass option (F key) to proceed despite quota warning.
    - BUGFIX: Retry loop condition fixed (`-lt` instead of `-le`) — was executing 4 retries instead of 3.
    - SECURITY: OTA download validates downloaded version is strictly newer than current before applying.
    - SECURITY: SSO URL validated against `*.awsapps.com` domain before opening browser via `Start-Process`.
    - SECURITY: Snapshot name sanitized — must match `^[a-zA-Z][a-zA-Z0-9\-]{0,254}$`.
    - SECURITY: `UpdateUrl` forced to https:// at config load; invalid values are nulled out.
    - SECURITY: Delete-RDS loop uses `continue` on deletion-protection disable failure instead of aborting.
    - SECURITY: STOP confirmation now case-insensitive (`.ToUpper() -eq "STOP"`).
    - FEATURE: Storage Health report (`Show-StorageHealth`) — per-instance FreeStorageSpace from CloudWatch, Used% with color coding (red ≥90%, yellow ≥80%). In Other Reports menu.
    - FEATURE: Snapshot Retention Audit (`Show-SnapshotRetentionAudit`) — all manual snapshots with age buckets (<7d / 7-30d / 30-90d / >90d), quota usage bar, per-row age coloring. In Other Reports menu.
    - FEATURE: `Monitor-RDS-State` shows CPU% and Connections columns when terminal width ≥160 (fetched via `Get-RDSCloudWatchMetrics`).
    - PERFORMANCE: Blue/Green deployments cached (`$script:BGDeploymentsCache`) with 60s TTL; cache invalidated after create/delete/switchover.
    - PERFORMANCE: `ClientInventory` runs parallel AWS calls on PS7 (`ForEach-Object -Parallel -ThrottleLimit 5`); sequential fallback on PS5.1.
    - PERFORMANCE: `--query` projections added to all 3 ClientInventory AWS describe calls to reduce payload.
    - PERFORMANCE: `(Get-Culture).TextInfo` cached before task loop in BG monitor to avoid per-iteration culture lookup.

    2026-05-27
    - FEATURE: Client Resource Inventory (`Show-ClientInventory`) — new Main Menu option that scans all AWS profiles within a selected SSO session (client) and lists every RDS instance, Aurora instance, Aurora cluster, Blue/Green deployment, and EC2 instance (terminated excluded) with per-profile progress. Columns: Profile, Type, Name, Status, Engine, Class, Endpoint. Sorted by Profile → Type → Name. Supports CSV/HTML export via `Export-Report`. Errors (AccessDenied, no resources) are silently skipped per profile.

    2026-05-26 (Part 2)
    - STARTUP: Added `Test-StartupDependencies` check at launch — verifies PowerShell version (5.1 OK, 7 recommended; below 5.1 → fatal), AWS CLI v2 presence (v1 or missing → fatal), and `~/.aws/config` existence with at least one profile/SSO session (warning only). Provides `winget` install hints for missing components. Script exits with message on critical failures.

    2026-05-26
    - BUGFIX: Fixed "Missing sso_start_url / sso_region" error for cross-account role profiles (e.g. child role profiles assuming parent SSO session). These profiles use `source_profile` chaining, not a direct `sso_session`. `aws sso login` must target the root SSO profile. Added `Resolve-SSOLoginProfile` which walks the `source_profile` chain to find the correct login target.
    - BUGFIX: `Get-AWSConfigData` now exposes `SourceProfiles` (child → parent map) in its return value so the chain can be resolved without re-parsing the config file.
    - UX: Added `Invoke-SSOLogin` helper — runs `aws sso login --no-browser` and streams output line-by-line so the verification URL is visible immediately. Once the URL is detected in the stream, the default browser is opened automatically via `Start-Process`. Previously, buffering the full command output caused a silent hang while waiting for auth that never started.
    - UX: Both SSO login paths (`Check-SSOSession` and the expired-token retry in `Invoke-AWS-WithRetry`) now use the new `Invoke-SSOLogin` and `Resolve-SSOLoginProfile` helpers.

    2026-06-19
    - FEATURE: Full Aurora Cluster snapshot support across all snapshot operations. New helper `Resolve-SnapshotTarget` detects Aurora cluster membership (Engine=aurora* + DBClusterIdentifier) and routes to correct AWS API automatically.
    - FIX: `New-RDSSnapshot-Interactive` — now calls `create-db-cluster-snapshot` for Aurora cluster members instead of failing with InvalidParameterValue.
    - FIX: `New-MultipleRDSSnapshots-Interactive` — both sequential (PS5.1) and parallel (PS7) paths now Aurora-aware; task objects carry ClusterIdentifier and IsAurora flags.
    - FIX: `Remove-RDSSnapshot-Interactive` — fetches and merges both `describe-db-snapshots` (RDS) and `describe-db-cluster-snapshots` (Aurora) into unified list; deletes using correct API per item.
    - FIX: `Show-RecentSnapshots` / `Show-Last30DaysSnapshots` — route to cluster snapshot API when selected instance is Aurora.
    - FIX: `Start-PostSwitchoverCleanup` — resolves old source instance via cache to determine Aurora; uses cluster snapshot for cleanup.
    - FIX: `Update-OperatingSystem` pre-snapshot — Aurora-aware via `Resolve-SnapshotTarget`.
    - FIX: `Upgrade-Database-Interactive` pre-upgrade snapshot — Aurora-aware; shows target type in UI.
    - IMPROVEMENT: `Monitor-Snapshot-Progress` — now monitors both instance and cluster snapshots, merged and sorted by recency.
    - IMPROVEMENT: `Show-SnapshotRetentionAudit` — now includes Aurora cluster snapshots in age-bucket audit and quota count.
    - FIX: `Upgrade-Database-Interactive` — engine upgrade now uses `modify-db-cluster` for Aurora (was `modify-db-instance`); status parsed from `DBCluster.Status`.
    - FIX: `Start-PostSwitchoverCleanup` — deletion protection disable and cluster deletion now use `modify-db-cluster` / `delete-db-cluster` for Aurora.
    - FIX: `New-MultipleRDSSnapshots-Interactive` — deduplicates Aurora instances sharing the same cluster; one snapshot per cluster; warns user about skipped duplicates.

    2026-05-25
    - PERFORMANCE: Optimized 'Create Blue/Green Deployment' pre-load sequence. Split pre-load job into two stages: engine-version lookup (fast path, ~3-5s wait) + parameter-group lookup (background job while user selects version). Reduced wait timeouts from 30s → 8s (engine) / 15s (upgrade versions) / 12s (parameter groups). Eliminates ~25s UI freeze during "Finalising pre-load..." for typical AWS call delays.

    2026-02-18 (Part 4)
    - UI: Styled HTML report exports — dark blue header background (#1e3a5f), white header text, alternating row colors (white/#f2f4f7 zebra stripes), hover highlight effect. Added report title, generation timestamp, AWS profile, and row count footer.

    2026-02-18 (Part 3)
    - FEATURE: Pre-Switchover Checklist — 4-point validation (deployment status, tasks completion, replica lag ≤1s, engine versions) with `FORCE` override option.
    - FEATURE: CloudWatch Alarms Dashboard — fetches all alarms in `AWS/RDS` namespace, color-coded (ALARM/OK/INSUFFICIENT_DATA), with summary and CSV/HTML export.
    - FEATURE: Parameter Group Comparison (`Compare-ParameterGroups`) — diffs user-modified parameters between source and target PGs. Auto-prompted during BG creation when a different PG is selected.
    - FEATURE: Monitor Export — press `E` in `Monitor-RDS-State` to export current filtered view to CSV/HTML (identifier, engine, version, class, status, endpoint, MultiAZ, storage).
    - FEATURE: Post-Switchover Cleanup Wizard — offers 3 options after switchover: snapshot+delete old source, delete BG resource only, or defer cleanup. Never auto-deletes.
    - RELIABILITY: Migrated 17 remaining raw `aws` CLI calls to `Invoke-AWS-WithRetry` (RDS: create/delete-db-snapshot, describe-db-engine-versions ×2, describe-db-parameter-groups, modify-db-instance, delete-blue-green-deployment, delete-db-instance, switchover, start/stop-db-instance, download-db-log-file-portion; EC2: start/stop-instances, create/describe/delete-snapshot).
    - CONFIG: Enhanced config file validation — validates hashtable format, warns on unknown keys, shows detailed parse errors with line numbers. Supports both `$LoadedConfig = @{...}` and bare `@{...}` config styles.
    - OTA: Startup update check now shows version comparison banner and prompts user to update (auto-backup + restart) or skip.
    - OTA: Relocated OTA option from Main Menu to `Select-Client-Session` menu. Main Menu simplified to 4 options.
    - BUGFIX: `Show-All-Profiles` back/exit now returns `__RESTART__` to client selection instead of terminating the script.

    2026-02-18 (Part 2)
    - FEATURE: `Monitor-RDS-State` now supports live name filtering (type to filter, Backspace to delete, ESC to clear) and PgUp/PgDn pagination for large instance lists.
    - FEATURE: Expanded `Monitor-BGStatus-Interactive` into a full dashboard with SwitchoverDetails table, Tasks checklist, Replica Lag, engine versions, elapsed time, and flicker-free rendering.
    - RELIABILITY: Fixed exponential backoff starting at 1s instead of 2s (`retryCount + 1`).
    - RELIABILITY: Migrated 8 raw `aws` CLI calls to `Invoke-AWS-WithRetry` for consistent throttling/SSO-token handling.
    - RELIABILITY: Added `$LASTEXITCODE` checks to EC2 Start/Stop commands.
    - UX: Added ESC/Enter exit to `Monitor-BGStatus-Interactive` (was CTRL+C only).
    - UX: Replaced `Clear-Host` with `SetCursorPosition` in `Monitor-RDS-State` and `Monitor-Snapshot-Progress` to eliminate screen flicker.
    - PERFORMANCE: Replaced array concatenation in `Get-EC2Instances` with `List[object].Add()`.
    - REFACTOR: Extracted `Get-InstanceIdFromArn` helper to deduplicate ARN parsing (was 7x inline).
    - REFACTOR: Replaced `$detailsText +=` loop with `ForEach-Object` pipeline in `Show-PendingMaintenance`.
    - BUGFIX: Added `-Encoding UTF8` to `Export-Report` CSV/HTML exports (was system default = UTF-16 BOM on PS 5.1).
    - BUGFIX: Added input validation (`[int]` cast) to `View-LogContent` line count prompt.

    2026-02-18
    - SECURITY: Replaced dangerous `Invoke-Expression` config loading with safe dot-sourcing (`. $ConfigPath`).
    - BUGFIX: Fixed operator precedence bug in SSO token expiration detection (`-or`/`-and` without parentheses caused false negatives).
    - BUGFIX: Added `$LASTEXITCODE` check in `Check-SSOSession` — native AWS CLI errors were silently ignored.
    - BUGFIX: Renamed reserved `$input` variable to `$userInput` to avoid PowerShell automatic variable shadowing.
    - SCOPE FIX: Added `global:` prefix to `Get-AnsiColor`, `Get-AnsiString`, `Strip-Ansi`, and `Pad-Line` to fix "not recognized" errors in `.GetNewClosure()` scriptblocks on Windows PowerShell.
    - PERFORMANCE: `Get-RDSInstances` now delegates to `Get-CachedRDSInstances` — eliminates ~10 redundant AWS API calls per session.
    - PERFORMANCE: AWS config data (`Get-AWSConfigData`) is now cached in `$global:AWSConfigDataCache`.
    - PERFORMANCE: Replaced array concatenation (`$exportData +=`) with `List[PSCustomObject].Add()` in 5 export/report functions (O(n) vs O(n²)).
    - REFACTOR: Extracted `Get-AWSDirectoryPath` helper to deduplicate `.aws` directory resolution logic.
    - REFACTOR: Removed dead/unused `$header` scriptblock in `Show-Menu` (21 lines).
    - REFACTOR: Replaced recursive `Select-AWSProfile` calls with `__RESTART__` signal pattern and loop wrapper to prevent stack overflow.
    - CACHE: Added cache invalidation (`$global:RDSInstancesCache = $null`) after Start/Stop/Delete instance operations.
    - OTA: Added 10-second timeout to update check (`HttpWebRequest`) to prevent startup hang when GitHub is unreachable.
    - UI: Fixed typo "founded new" → "new version found" in OTA menu label.
    - UI: Fixed inconsistent indentation in Main Menu options and switch block.

    2026-02-17
    - UI FIX: Fixed "ghosting" artifacts in the interactive menu footer by implementing exclusive rendering logic and screen clearing padding.
    - UI: Standardized menu navigation hints in the footer for consistent UX.
    - REFACTOR: Exported core UI functions (Show-Header, Show-Menu, Invoke-InteractiveViewportSelection) to the global scope to prevent potential syntax/scope issues in certain execution contexts.
    - MONITORING: Updated 'Monitor RDS State' to refresh every 10 seconds (previously 5s) while preserving manual F5 refresh.

    2026-02-16 (Part 3)
    - ARCHITECTURAL OPTIMIZATION: Replaced array concatenation (`+=`) with `System.Collections.Generic.List[psobject]` in the interactive menu engine (`Invoke-InteractiveViewportSelection`) to improve rendering performance.
    - JSON PARSING OPTIMIZATION: Global refactor of AWS CLI JSON parsing. Replaced slower `| Out-String | ConvertFrom-Json` pattern with faster `($output -join "") | ConvertFrom-Json`.
    - RESILIENCE: Implemented Exponential Backoff with Jitter in `Invoke-AWS-WithRetry` to handle AWS Throttling and Rate Limit exceptions gracefully (Max Retries increased to 3).

    2026-02-16 (Part 2)
    - PERFORMANCE OPTIMIZATION: Implemented Data Caching for RDS Instance lists (TTL: 60s).
      This drastically speeds up menu navigation by avoiding repetitive AWS CLI calls.
    - ADDED F5 REFRESH: Users can now press 'F5' in interactive menus and monitoring views to force a cache refresh.
    - PARALLEL EXECUTION: 'Create Multiple Snapshots' and 'Update OS' now run in parallel (PowerShell 7+), significantly reducing execution time for batch operations.
    - UI: Added "Data age" indicator to the frozen header.

    2026-02-16 (Part 1)
    - Major Rendering Engine Overhaul: Implemented Double-Buffered "Virtual Screen" rendering for interactive menus.
      This eliminates screen flickering by constructing the full frame in memory and updating it in a single pass using [Console]::SetCursorPosition.
    - Added ANSI helper functions to replace direct Write-Host calls, improving performance and enabling complex string manipulation for the UI.
    - Updated 'Show-Menu', 'Select-RDSInstance-Live', and 'Remove-RDSSnapshot-Interactive' to support the new non-blocking rendering architecture.

    2026-02-12
    - Refactored 'Delete Snapshots' to use the new viewport engine, allowing search, multi-selection, and bulk deletion of all manual snapshots (removed 50-item limit).
    - Added 'Pre-flight Snapshot Quota Check' for single and multiple snapshot workflows.
      The tool now verifies if the 100 manual snapshot limit is reached before attempting creation, allowing users to retry after cleanup.

    2026-02-11
    - Maintenance Release: Verified stability of recent safety patches.
    - Documentation Update: Refined internal documentation strings.

    2026-02-10
    - Enhanced 'Apply Pending Maintenance': The confirmation prompt ("Apply Immediately?") is now a cancellable menu supporting 'q' and 'ESC' to exit safely at any time.
    - Updated Show-Menu to support 'q' key for cancellation when filtering is disabled.
    - Fixed critical safety bug in Multi-Select menus (Update OS, Apply Maintenance, Create Multiple Snapshots) where cancelling via ESC could trigger actions on the last item.
    - Fixed 'Delete Blue/Green Deployment': Removed redundant 'Cancel' option from instance termination menu (ESC is used to exit).
    - Improved error logging for 'Create Blue/Green Deployment' to capture full exception details (including stack trace) for better debugging.
    - Added 'Update OS' feature to RDS Management menu. This specialized workflow focuses on applying 'system-update' actions with mandatory safeguards (Snapshot and Monitoring alerts) and immediate application.
    - Added 'Apply Pending Maintenance' feature to RDS Management menu. Allows interactive selection and batch application of pending maintenance actions (e.g., OS updates) with immediate or scheduled opt-in.
    - Removed pre-filtering by Engine in 'Select Active Instance' to allow immediate access to the full instance list with live filtering.
    - Added 'Monitor Instance State' to RDS Management menu for real-time status tracking of all instances.
    - Updated text in Upgrade Database reminder to be generic ("Disable monitoring") rather than specific.
    - Fixed 'Upgrade Database Engine' logic: Now explicitly queries 'describe-db-engine-versions' with '--include-all' to ensure the current version's metadata is found, resolving the "No valid upgrade targets found" issue for older/non-default versions.
    - Added 'Recommendation list' report to 'Other Reports' menu.
    - This new feature fetches RDS instances and correlates them with AWS Compute Optimizer findings to display optimization recommendations (Over/Under-provisioned status, recommended instance class, reason codes).
    - Enhanced 'Delete Instance(s)' to automatically disable 'Deletion Protection' (if enabled) before attempting deletion, notifying the user of this action.
    - Fixed 'Monitor-Snapshot-Progress' to correctly include and prioritize in-progress snapshots ('creating', 'backing-up') which often lack a creation timestamp initially.
    - Updated snapshot sorting logic to treat missing timestamps as "newest" so they appear at the top of the list.
    - Added automatic SSO Token refresh prompt: If AWS CLI returns 'Token has expired', the tool now prompts to run 'aws sso login' and retries the command.
    - Fixed critical 'No instances selected' bug in Start/Stop/Delete workflows by preventing array unrolling in Show-Menu and updating boolean checks.
    - Enhanced 'Delete Blue/Green Deployment': Added Replica Lag check (Source & Green) before deletion.
    - Improved Menu UI: Added separator lines for better readability and updated navigation logic to skip them.
    - Fixed 'Create Blue/Green Deployment' bug: Removed unsupported '--target-db-instance-identifier' parameter. Green DB names are generated by AWS.
    - Removed 'Green DB Name' user input prompt to avoid confusion.

    2026-02-09
    - Fixed 'Create Blue/Green Deployment' error handling: Now correctly captures and displays AWS CLI stderr messages by separating output streams.
    - Fixed 'Could not determine parameter group family' error by adding --include-all to engine version lookup.
    - Added argument trimming to Engine and EngineVersion to prevent whitespace issues.
    - Fixed 'Delete Blue/Green Deployment' menu bug (Removed 'Cancel' option to prevent list misalignment).
    - Improved error logging for 'Create Blue/Green Deployment' (Full error trace capture to file).
    - Improved debugging info for Parameter Group Family detection.
    - Added F1 key navigation in menus to return to Client/Session Selection screen.
    - Modified Monitor-Snapshot-Progress to be a global monitor (Last 10 snapshots) without parameters.
    - Updated profile color logic: All non-production environments in RW mode are now Orange (DarkYellow).
    - Refined color rules: Green (Any RO), Orange (Non-Prod RW), Red (Prod RW).
    - Added DarkYellow (Orange) warning color for INT/PRE/DEV environments in RW mode
    - Added automatic OTA update check at startup; Menu displays [founded new: VER] if update exists
    - Added parsing of 'env' and 'type' fields from .aws/config
    - Added color-coded environment warnings in Header and Profile Selection
    - Updated 'Create Blue/Green Deployment' to use interactive menus for Target Version and Parameter Group selection
    - Added 'MaxSelectionCount' support to Show-Menu to enable single-select mode with checkbox-style interaction
    - Fixed bug in single-instance selection menu where options were not array-wrapped

    2026-02-06
    - Fixed critical bug in Client (Session) selection when only one session exists (array vs string casting)
    - Improved AWS Config parsing robustness (correctly handles interleaved [sso-session] sections)
    - Added Client (Session) Selection step before Profile Selection
    - Window Title now reflects Client | Profile - Role
    - Added interactive 'Delete Profile' option to AWS Profile selection menu
    - Added README.md documentation
    - Changed default Window Title to 'AWS RDS BLUE/GREEN DEPLOYMENT TOOL by WK'
    - Fixed OTA version check logic to use [version] type comparison and handle regex robustness
    - Added 'Create multiple snapshots' feature with multi-select menu
    - Added 'Delete Snapshots' feature
    - Moved configuration to external file (rds_bg_manager.config.ps1)
    - Modified Show-Menu to support multi-selection (Space to toggle)
    - Modified Monitor-Snapshot-Progress to show last 10 snapshots (all types) using --max-items
    - Updated snapshot monitoring columns to include storage and reordered fields

    2026-02-04
    - Split DB Versions report into 'DB All Details' and 'DB Versions (Compact)'
    - Added full script logging to file (rds_manager_YYYYMMDD.log)
    - Added CSV/HTML export for all reports
    - Added dynamic AWS Profile discovery (aws configure list-profiles) and SSO setup
    - Added Engine filtering for instance lists
    - Added interactive Log Viewer (tail -last 20)
    - Fixed Write-Host formatting and PowerShell 5.1 compatibility issues

    2026-02-03
    - Initial implementation of interactive arrow-key navigation
    - Added visual highlighting for Blue/Green instances
    - Added Instance Reports structure (Details, Snapshots, Replica Lag, Logs, Events)
    - Added Other Reports (Pending OS Upgrade, DB Versions)
#>

# Running version, in code: the entry script is a loader without a '# VERSION:' header, so the update
# check cannot read it from a file. Must stay equal to the '# VERSION:' line at the top of this part
# (tests/Core.Tests.ps1 asserts it).
$script:ToolVersion = '2026.12.10.58'
