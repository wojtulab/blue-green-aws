# --- MENUS ---
# Every menu is built from an ordered list of entries (New-ShellMenuEntry), so the option shown at
# position N always runs the action of entry N - indices can never drift from a separate switch.
#   Kind = 'Action'    -> runs Command (a function name, resolved at run time) or Action (scriptblock)
#          'Separator' -> not selectable (selecting it just re-shows the menu)
#          'Back'      -> leaves the menu
#          'Quit'      -> leaves the main menu with 'Quit'

$script:ShellMenuSeparator = "------------------------------------------"

function New-ShellMenuEntry {
    param(
        [string]$Label,
        [string]$Command,
        [scriptblock]$Action,
        [ValidateSet('Action', 'Separator', 'Back', 'Quit')][string]$Kind = 'Action',
        [string]$Color
    )
    if ($Kind -eq 'Separator' -and -not $Label) { $Label = $script:ShellMenuSeparator }
    if (-not $Color) { $Color = $(if ($Kind -eq 'Separator') { 'DarkGray' } else { 'Gray' }) }
    return [PSCustomObject]@{ Label = $Label; Command = $Command; Action = $Action; Kind = $Kind; Color = $Color }
}

function New-ShellMenuSeparator {
    return (New-ShellMenuEntry -Kind 'Separator')
}

function Invoke-ShellMenuEntry {
    <#
    .DESCRIPTION
    Runs one menu entry. A missing function (feature file not part of this build) shows a message
    instead of crashing; an unexpected error is shown and logged and the menu continues.
    #>
    param([Parameter(Mandatory = $true)]$Entry)
    if ($Entry.Kind -ne 'Action') { return }
    try {
        if ($Entry.Action) {
            & $Entry.Action
        } elseif ($Entry.Command) {
            if (-not (Get-Command -Name $Entry.Command -ErrorAction SilentlyContinue)) {
                Write-Host ""
                Write-Host "'$($Entry.Label)' is not available in this version (function $($Entry.Command) is missing)." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."
                return
            }
            & $Entry.Command
        }
    } catch {
        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
        Write-Log "Unexpected error in '$($Entry.Label)': $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to menu..."
    }
}

function Invoke-ShellEntryMenu {
    <#
    .DESCRIPTION
    Shows a menu built from entries once and runs the chosen entry.
    Returns 'Done' (an action ran / nothing to do), 'Refresh' (F5), 'Back' (ESC or Back entry),
    'Restart' (F1) or 'Quit'.
    #>
    param([string]$Title, [object[]]$Entries)
    $entries = @($Entries)
    $raw = Show-Menu -Title $Title -Options $entries
    $res = Resolve-MenuResult -Result $raw -Count $entries.Count
    if ($global:RestartSessionSelection -or $res.Action -eq 'Restart') { return 'Restart' }
    if ($res.Action -eq 'Refresh') { return 'Refresh' }
    if ($res.Action -ne 'Selected') { return 'Back' }
    $entry = $entries[$res.Index]
    switch ($entry.Kind) {
        'Back' { return 'Back' }
        'Quit' { return 'Quit' }
        'Separator' { return 'Done' }
    }
    Invoke-ShellMenuEntry -Entry $entry
    return 'Done'
}

function Get-RdsMenuEntries {
    $rrActionCount = try { Get-BGReadReplicaActionCount -ProfileName $global:AWSProfile } catch { 0 }
    $rrMenuLabel = if ($rrActionCount -gt 0) { "Recreate Saved Read Replica [$rrActionCount]" } else { "Recreate Saved Read Replica" }
    return @(
        (New-ShellMenuEntry -Label "Select Active Instance" -Command 'Select-ActiveInstance'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Instance Reports" -Command 'Show-InstanceReports-Menu'),
        (New-ShellMenuEntry -Label "Other Reports" -Command 'Show-OtherReports-Menu'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Start Instance(s)" -Command 'Start-RDS-Interactive'),
        (New-ShellMenuEntry -Label "Stop Instance(s)" -Command 'Stop-RDS-Interactive'),
        (New-ShellMenuEntry -Label "Delete Instance(s)" -Command 'Remove-RDS-Interactive'),
        (New-ShellMenuEntry -Label "Monitor Instance State" -Command 'Monitor-RDS-State'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Create Snapshot" -Command 'New-RDSSnapshot-Interactive'),
        (New-ShellMenuEntry -Label "Create Multiple Snapshots" -Command 'New-MultipleRDSSnapshots-Interactive'),
        (New-ShellMenuEntry -Label "Delete Snapshots" -Command 'Remove-RDSSnapshot-Interactive'),
        (New-ShellMenuEntry -Label "Active Snapshots Progress" -Command 'Monitor-Snapshot-Progress'),
        (New-ShellMenuEntry -Label "Snapshot Tools (copy / share / retention cleanup)" -Command 'Show-SnapshotTools-Menu'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Create Blue/Green Deployment" -Command 'New-BGDeployment-Interactive'),
        (New-ShellMenuEntry -Label "BG Deployment (multi OS patching only)" -Command 'New-BGOsPatchBatch-Interactive'),
        (New-ShellMenuEntry -Label "Delete Blue/Green Deployment" -Command 'Remove-BGDeployment-Interactive'),
        (New-ShellMenuEntry -Label "Create Read Replica" -Command 'New-ReadReplica-Interactive'),
        (New-ShellMenuEntry -Label "Monitor Deployment Status" -Command 'Monitor-BGStatus-Interactive'),
        (New-ShellMenuEntry -Label "Upgrade Database Engine" -Command 'Upgrade-Database-Interactive'),
        (New-ShellMenuEntry -Label "Change Instance Type" -Command 'Set-RDSInstanceClass-Interactive'),
        (New-ShellMenuEntry -Label "Update OS" -Command 'Update-OperatingSystem'),
        (New-ShellMenuEntry -Label "Execute Switchover" -Command 'Invoke-Switchover-Interactive'),
        (New-ShellMenuEntry -Label "Batch Switchover + Stop Old Blue" -Command 'Invoke-BatchSwitchoverStop-Interactive'),
        (New-ShellMenuEntry -Label $rrMenuLabel -Command 'Invoke-BGReadReplicaRecreate-Interactive'),
        (New-ShellMenuEntry -Label "Apply Pending Maintenance" -Command 'Apply-PendingMaintenance'),
        (New-ShellMenuEntry -Label "Run Custom AWS Command" -Command 'Invoke-CustomAwsCommand-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Tag Management (SSG-MONITORING)" -Command 'Set-RDSMonitoringTag-Interactive'),
        (New-ShellMenuEntry -Label "Notification Settings & Tracker" -Command 'Show-NotificationSettings-Menu'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to Main Menu" -Kind 'Back')
    )
}

function Show-RDS-Menu {
    try { Start-InstanceCacheWarmJob } catch { Write-RdsIgnored $_ }
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
        try { Invoke-PendingUpgradeStopPrompts } catch { Write-RdsIgnored $_ }

        $global:InTopLevelMenu = $true
        try { $r = Invoke-ShellEntryMenu -Title "RDS Management" -Entries (Get-RdsMenuEntries) }
        finally { $global:InTopLevelMenu = $false }
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

function Get-EC2MenuEntries {
    $ec2Name = "None"
    if ($global:SelectedEC2) {
        $ec2Name = Get-EC2DisplayName -Item $global:SelectedEC2 -Fallback $global:SelectedEC2.InstanceId
        if ($global:SelectedEC2.State -and $global:SelectedEC2.State.Name) { $ec2Name += " [$($global:SelectedEC2.State.Name)]" }
    }
    return @(
        (New-ShellMenuEntry -Label "Select Active EC2 (Current: $ec2Name)" -Command 'Select-ActiveEC2'),
        (New-ShellMenuEntry -Label "EC2 Reports" -Command 'Show-EC2Reports'),
        (New-ShellMenuEntry -Label "Other Reports (Zones)" -Command 'Show-OtherEC2Reports'),
        (New-ShellMenuEntry -Label "Start EC2" -Command 'Start-EC2-Interactive'),
        (New-ShellMenuEntry -Label "Stop EC2" -Command 'Stop-EC2-Interactive'),
        (New-ShellMenuEntry -Label "Create Snapshot" -Command 'Create-EC2Snapshot-Interactive'),
        (New-ShellMenuEntry -Label "Remove Snapshot" -Command 'Remove-EC2Snapshot-Interactive'),
        (New-ShellMenuEntry -Label "Back to Main Menu" -Kind 'Back')
    )
}

function Show-EC2-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $r = Invoke-ShellEntryMenu -Title "EC2 Management" -Entries (Get-EC2MenuEntries)
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

# --- MAIN MENU ---

function Switch-ShellDryRunMode {
    # Flips $global:DryRun. The header shows a banner while dry-run is on.
    $global:DryRun = -not [bool]$global:DryRun
    Write-Host ""
    if ($global:DryRun) {
        Write-Log "Dry-run mode is ON: create/modify/delete/start/stop calls are only printed and written to the audit log. Nothing is changed in AWS." -ForegroundColor Magenta
    } else {
        Write-Log "Dry-run mode is OFF: AWS commands are executed for real again." -ForegroundColor Yellow
    }
    Read-Host "Press Enter to continue..."
}

function Get-SettingsLabel {
    $sso = if ($Global:Config.SsoAutomation) { "AUTOMATIC, $($Global:Config.SsoBrowser)" } else { "MANUAL" }
    return "Settings (SSO login: $sso; window: $($Global:Config.WindowMode)$(if (Test-SsoNeedsAdmin) { '; passkey picking OFF: not administrator' }))"
}

function Edit-AWSConfigFile {
    # Opens the AWS CLI config (~/.aws/config or AWS_CONFIG_FILE) in Notepad++, or in Notepad when Notepad++ is not installed.
    $file = Get-AWSConfigFilePath
    if (-not (Test-Path $file)) {
        Write-Log "AWS config file not found: $file" -ForegroundColor Yellow
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }
    $editor = @(
        (Join-Path "$env:ProgramFiles" 'Notepad++\notepad++.exe'),
        (Join-Path "${env:ProgramFiles(x86)}" 'Notepad++\notepad++.exe')
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if (-not $editor) { $editor = 'notepad.exe' }
    try {
        Start-Process -FilePath $editor -ArgumentList ('"' + $file + '"')
        Write-Log "Opened $file in $editor" -ForegroundColor Gray
        Read-Host "Save the file in the editor, then press Enter to reload the profiles" | Out-Null
    } catch {
        Write-Log "Cannot start the editor '$editor': $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to continue..." | Out-Null
    }
    $global:AWSConfigDataCache = $null   # profiles / sessions may have changed
    $global:AWSConfigMetadata = $null   # 1.5: the classification (PROD/NONPROD/RO) came from the edited file
}

function Select-ClientSetting {
    # Picks the one client (SSO session of ~/.aws/config) a client-specific report is meant for; saved at once.
    param([string]$Key, [string]$Title)
    $cd = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    $sessions = @(@($cd.Sessions.Keys) | Sort-Object)
    $opts = @($sessions) + 'None (lock the report)' + 'Back'
    $r = Resolve-MenuResult -Result (Show-Menu -Title "$Title - client (SSO session)" -Options $opts -EnableFilter) -Count $opts.Count -ExcludeLast 1
    if ($r.Action -ne 'Selected') { return }
    $Global:Config[$Key] = if ($r.Index -lt $sessions.Count) { [string]$sessions[$r.Index] } else { '' }
    [void](Save-UserSettings)
    Write-Log "Settings changed: $Key=$($Global:Config[$Key])" -ForegroundColor Gray
}

function Show-SettingsMenu {
    # Every change is saved at once to rds_bg_manager.settings.json (next to the script) and survives a restart.
    while ($true) {
        $c = $Global:Config
        $ssoText = if ($c.SsoAutomation) { "AUTOMATIC - KeePass + browser, asks nothing" } else { "MANUAL - you log in in the browser" }
        $afterLoginLabel = switch ($c.SsoAfterLogin) {
            'Minimize' { 'MINIMIZE - open AWS portal, minimize window' }
            'Keep'     { 'KEEP OPEN - open AWS portal, keep window' }
            default    { 'CLOSE - close browser after login' }
        }
        $options = @(
            "SSO login: $ssoText",
            "SSO automation browser: $($c.SsoBrowser)",
            "SSO passkey window: $(Get-SsoPasskeyLabel)",
            "SSO automation after login: $afterLoginLabel",
            "Window at start: $($c.WindowMode)",
            "BG patching analysis client: $(if ($c.PatchingClient) { $c.PatchingClient } else { '(not set - report locked)' })",
            "Minor upgrade sheet client: $(if ($c.MinorSheetClient) { $c.MinorSheetClient } else { '(not set - report locked)' })",
            "Patching plan (minor upgrade sheet): max servers per day: $(Get-MinorSheetMaxPerDay)",
            "Edit AWS config file ($(Get-AWSConfigFilePath))",
            "Required programs (show / install: AWS CLI, PowerShell 7; recommended ones)",
            "Sign out of AWS (clear the saved SSO sign-ins of all clients)",
            "Back"
        )
        $res = Resolve-MenuResult -Result (Show-Menu -Title "Settings - select a line to change it (saved in rds_bg_manager.settings.json)" -Options $options) -Count $options.Count -ExcludeLast 1
        if ($res.Action -eq 'Refresh') { continue }
        if ($res.Action -ne 'Selected') { return }
        switch ($res.Index) {
            0 { $c.SsoAutomation = -not [bool]$c.SsoAutomation }
            1 { $c.SsoBrowser = if ($c.SsoBrowser -eq 'Chrome') { 'Edge' } else { 'Chrome' } }
            2 { $c.SsoPasskey = switch (Get-SsoPasskeyChoice) { 'Manual' { 'SecurityKey' } 'SecurityKey' { 'Phone' } default { 'Manual' } } }
            3 { $c.SsoAfterLogin = switch ($c.SsoAfterLogin) { 'Close' { 'Minimize' } 'Minimize' { 'Keep' } default { 'Close' } } }
            4 {
                $c.WindowMode = if ($c.WindowMode -eq 'Maximized') { 'Normal' } else { 'Maximized' }
                Invoke-ConsoleWindowMode -Restore
            }
            5 { Select-ClientSetting -Key 'PatchingClient' -Title 'BG patching analysis'; continue }
            6 { Select-ClientSetting -Key 'MinorSheetClient' -Title 'Minor upgrade sheet'; continue }
            7 { $n = "$(Read-Host "Max servers patched per day (1-50, now $(Get-MinorSheetMaxPerDay))")".Trim() -as [int]; if ($n -ge 1 -and $n -le 50) { $c.MaxPatchPerDay = $n } else { continue } }
            8 { Edit-AWSConfigFile; continue }
            9 { Show-RequiredPrograms; continue }
            10 { if (Clear-AwsSignInCache) { $global:RestartSessionSelection = $true; return }; continue }
            default { return }
        }
        [void](Save-UserSettings)
        Write-Log "Settings changed: SsoAutomation=$($c.SsoAutomation); SsoBrowser=$($c.SsoBrowser); SsoPasskey=$(Get-SsoPasskeyChoice); SsoAfterLogin=$($c.SsoAfterLogin); WindowMode=$($c.WindowMode)" -ForegroundColor Gray
    }
}

function Get-MainMenuEntries {
    $region = $null
    try { $region = Get-EffectiveRegion } catch { Write-RdsIgnored $_ }
    if (-not $region) { $region = 'not set' }
    $dryLabel = if ($global:DryRun) { "Dry-run mode: ON (select to turn OFF)" } else { "Dry-run mode: OFF (select to turn ON)" }
    $dryColor = if ($global:DryRun) { 'Magenta' } else { 'Gray' }
    $ssoColor = if ($Global:Config.SsoAutomation) { 'Cyan' } else { 'Gray' }
    return @(
        (New-ShellMenuEntry -Label "RDS Management" -Command 'Show-RDS-Menu'),
        (New-ShellMenuEntry -Label "EC2 Management" -Command 'Show-EC2-Menu'),
        (New-ShellMenuEntry -Label "Client Resource Inventory" -Command 'Show-ClientInventory'),
        (New-ShellMenuEntry -Label "Notification Settings & Tracker" -Command 'Show-NotificationSettings-Menu'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Change Region (current: $region)" -Command 'Select-SessionRegion-Interactive'),
        (New-ShellMenuEntry -Label $dryLabel -Command 'Switch-ShellDryRunMode' -Color $dryColor),
        (New-ShellMenuEntry -Label (Get-SettingsLabel) -Command 'Show-SettingsMenu' -Color $ssoColor),
        (New-ShellMenuEntry -Label "View Audit Log" -Command 'Show-AuditLog-View'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Quit" -Kind 'Quit')
    )
}

function Show-MainMenu {
    <#
    .DESCRIPTION
    Main menu loop. Returns 'Restart' (F1 - back to client/profile selection) or 'Quit'.
    ESC asks 'Quit? (y/N)'.
    #>
    while ($true) {
        if ($global:RestartSessionSelection) { return 'Restart' }
        try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
        try { Invoke-PendingUpgradeStopPrompts } catch { Write-RdsIgnored $_ }

        $global:InTopLevelMenu = $true
        try { $r = Invoke-ShellEntryMenu -Title "Main Menu" -Entries (Get-MainMenuEntries) }
        finally { $global:InTopLevelMenu = $false }
        if ($global:RestartSessionSelection -or $r -eq 'Restart') { return 'Restart' }
        if ($r -eq 'Quit') { return 'Quit' }
        if ($r -eq 'Back') {
            $answer = Read-Host "Quit? (y/N)"
            if ("$answer".Trim() -ieq 'y') { return 'Quit' }
        }
    }
}

# --- AUDIT LOG VIEW ---

function Get-ShellAuditLogFiles {
    # audit_yyyyMM.jsonl files in the log folder, newest month first.
    param([string]$LogDir = $global:LogDir)
    if (-not $LogDir -or -not (Test-Path -LiteralPath $LogDir)) { return @() }
    $files = @(Get-ChildItem -LiteralPath $LogDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^audit_\d{6}\.jsonl$' })
    return @($files | Sort-Object -Property Name -Descending)
}

function Format-ShellAuditTimestamp {
    # 'ts' is a string on PS 5.1 and may be a DateTime on PS 7 (ConvertFrom-Json converts ISO dates).
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd HH:mm:ss') }
    if ($Value -is [System.DateTimeOffset]) { return $Value.ToString('yyyy-MM-dd HH:mm:ss') }
    $s = [string]$Value
    if ($s -match '^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})') { return "$($Matches[1]) $($Matches[2])" }
    return $s
}

function Read-ShellAuditLogEntries {
    <#
    .DESCRIPTION
    Parses one audit_yyyyMM.jsonl file. Returns the newest -Max entries (newest first) that contain
    -Filter (case-insensitive, any column). Damaged lines are skipped. .Total = matching entries.
    #>
    param([Parameter(Mandatory = $true)][string]$Path, [string]$Filter, [int]$Max = 50)
    if (-not (Test-Path -LiteralPath $Path)) { return [PSCustomObject]@{ Entries = [object[]]@(); Total = 0; Skipped = 0 } }
    $lines = New-Object System.Collections.Generic.List[string]
    $fs = $null; $reader = $null
    try {
        # FileShare.ReadWrite: the tool (or another session) may be appending at the same time
        $fs = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $reader = [System.IO.StreamReader]::new($fs, [System.Text.UTF8Encoding]::new($false), $true)
        while ($null -ne ($l = $reader.ReadLine())) { if ($l.Trim()) { $lines.Add($l) } }
    } finally {
        if ($reader) { $reader.Dispose() } elseif ($fs) { $fs.Dispose() }
    }

    $entries = New-Object System.Collections.Generic.List[object]
    $total = 0; $skipped = 0
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $o = $null
        try { $o = $lines[$i] | ConvertFrom-Json } catch { $skipped++; continue }
        if (-not $o) { $skipped++; continue }
        $row = [PSCustomObject]@{
            Time    = (Format-ShellAuditTimestamp $o.ts)
            Result  = [string]$o.result
            Profile = [string]$o.profile
            Account = [string]$o.account
            Region  = [string]$o.region
            Command = [string]$o.command
            User    = [string]$o.user
            Message = [string]$o.message
        }
        if ($Filter) {
            $hay = "$($row.Time) $($row.Result) $($row.Profile) $($row.Account) $($row.Region) $($row.Command) $($row.User) $($row.Message)"
            if ($hay.IndexOf($Filter, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        }
        $total++
        if ($entries.Count -lt $Max) { $entries.Add($row) }
    }
    return [PSCustomObject]@{ Entries = [object[]]$entries.ToArray(); Total = $total; Skipped = $skipped }
}

function Show-AuditLog-View {
    $files = @(Get-ShellAuditLogFiles)
    $currentName = "audit_{0:yyyyMM}.jsonl" -f (Get-Date)
    $path = Join-Path $global:LogDir $currentName
    if (-not (Test-Path -LiteralPath $path) -and $files.Count -gt 0) { $path = $files[0].FullName }
    $filter = ''

    while ($true) {
        Show-Header
        $leaf = Split-Path -Leaf $path
        $data = $null
        try { $data = Read-ShellAuditLogEntries -Path $path -Filter $filter -Max 50 } catch {
            Write-Host "Could not read $($path): $($_.Exception.Message)" -ForegroundColor Red
        }
        $chainTag = ''
        $chainColor = 'DarkGray'
        if (Test-Path -LiteralPath $path) {
            if (Test-AuditChain -Path $path) { $chainTag = '  [CHAIN OK]'; $chainColor = 'Green' }
            else { $chainTag = '  [CHAIN BROKEN - TAMPERED OR CORRUPT]'; $chainColor = 'Red' }
        }
        Write-Host "AUDIT LOG - $leaf$(if ($filter) { "  (filter: '$filter')" })" -ForegroundColor Yellow -NoNewline
        if ($chainTag) { Write-Host $chainTag -ForegroundColor $chainColor } else { Write-Host "" }
        if (-not (Test-Path -LiteralPath $path)) {
            Write-Host "No audit entries yet ($path)." -ForegroundColor DarkGray
        } elseif ($data) {
            Write-Host "Newest first - showing $(@($data.Entries).Count) of $($data.Total) matching entr$(if ($data.Total -eq 1) { 'y' } else { 'ies' })$(if ($data.Skipped) { " ($($data.Skipped) unreadable line(s) skipped)" })" -ForegroundColor DarkGray
            Write-Host ("{0,-19} {1,-7} {2,-24} {3,-12} {4,-15} {5}" -f 'Time', 'Result', 'Profile', 'Account', 'Region', 'Command') -ForegroundColor Cyan
            Write-Host ("-" * 110) -ForegroundColor DarkGray
            foreach ($e in @($data.Entries)) {
                $color = switch ($e.Result) { 'ERROR' { 'Red' } 'DRY-RUN' { 'Magenta' } 'OK' { 'Gray' } default { 'DarkGray' } }
                $prof = $e.Profile; if ($prof.Length -gt 24) { $prof = $prof.Substring(0, 23) + '~' }
                $reg = $e.Region; if ($reg.Length -gt 15) { $reg = $reg.Substring(0, 14) + '~' }
                Write-Host ("{0,-19} {1,-7} {2,-24} {3,-12} {4,-15} {5}" -f $e.Time, $e.Result, $prof, $e.Account, $reg, $e.Command) -ForegroundColor $color
            }
        }
        Write-Host ""
        $choice = Read-Host "F = filter text, C = clear filter, M = other month, E = export, Enter = back"
        switch ("$choice".Trim().ToUpperInvariant()) {
            'F' { $filter = "$(Read-Host 'Filter text (empty = no filter)')".Trim() }
            'C' { $filter = '' }
            'E' {
                if ($data -and @($data.Entries).Count -gt 0) {
                    Export-Report -Data @($data.Entries) -DefaultFileName "AuditLog" -SkipPrompt
                } else {
                    Write-Host "Nothing to export." -ForegroundColor Yellow
                    Read-Host "Press Enter..." | Out-Null
                }
            }
            'M' {
                $files = @(Get-ShellAuditLogFiles)
                if ($files.Count -eq 0) {
                    Write-Host "No audit log files in $($global:LogDir)." -ForegroundColor Yellow
                    Read-Host "Press Enter..."
                } else {
                    $opts = @($files | ForEach-Object { $_.Name })
                    $res = Resolve-MenuResult -Result (Show-Menu -Title "Select audit log month" -Options $opts) -Count $opts.Count
                    if ($res.Action -eq 'Selected') { $path = $files[$res.Index].FullName }
                    if ($res.Action -eq 'Restart') { return }
                }
            }
            default { return }
        }
    }
}
# --- VERSION CHECK (no self-update) ---
# The tool NEVER downloads or replaces itself. It only reads the '# VERSION:' line of Config.UpdateUrl
# (the raw src/00-Header.ps1 of the release repo), compares it with $script:ToolVersion of the running
# copy and, if the user agrees, opens Config.RepoUrl in the browser. The files are downloaded by hand.
# Rationale: the tool now ships as a loader plus src\*.ps1, so replacing one file in place cannot
# produce a consistent version, and a half-updated set of parts is worse than an outdated one.

$script:OtaVersionRegex = '(?m)^\s*#\s*VERSION:\s*(\d+\.\d+\.\d+\.\d+)'
$script:OtaLastError = $null

$script:OtaHttpClient = $null

function Get-OtaPayload {
    <#
    .DESCRIPTION
    Downloads a URL and returns its content as byte[] ($null on any error, incl. 404).
    Uses modern System.Net.Http.HttpClient (HTTP/2 connection pooling, no obsolete ServicePointManager
    warnings) on PowerShell 7+ (.NET 6+), and falls back to HttpWebRequest with TLS 1.2 on Windows
    PowerShell 5.1. Tests replace this function.
    #>
    param([Parameter(Mandatory = $true)][string]$Url, [int]$TimeoutMs = 10000, [long]$MaxBytes = 52428800)
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        $cts = $null; $resp = $null; $stream = $null; $ms = $null
        try {
            if (-not $script:OtaHttpClient) {
                $handler = [System.Net.Http.HttpClientHandler]::new()
                $handler.UseProxy = $true
                try { $handler.DefaultProxyCredentials = [System.Net.CredentialCache]::DefaultNetworkCredentials } catch { Write-RdsIgnored $_ }
                $client = [System.Net.Http.HttpClient]::new($handler)
                $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
                [void]$client.DefaultRequestHeaders.UserAgent.TryParseAdd("RDS-BG-Manager")
                $script:OtaHttpClient = $client
            }
            $cts = [System.Threading.CancellationTokenSource]::new($TimeoutMs)
            $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, [System.Uri]::new($Url))
            $resp = $script:OtaHttpClient.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
            [void]$resp.EnsureSuccessStatusCode()
            if ($resp.Content.Headers.ContentLength -and $resp.Content.Headers.ContentLength -gt $MaxBytes) {
                throw "Download larger than $MaxBytes bytes - refused."
            }
            $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $ms = [System.IO.MemoryStream]::new()
            $buffer = New-Object byte[] 65536
            while (($n = $stream.ReadAsync($buffer, 0, $buffer.Length, $cts.Token).GetAwaiter().GetResult()) -gt 0) {
                $ms.Write($buffer, 0, $n)
                if ($ms.Length -gt $MaxBytes) { throw "Download larger than $MaxBytes bytes - refused." }
            }
            $bytes = $ms.ToArray()
            return , $bytes
        } catch {
            $ex = $_.Exception
            if ($ex.InnerException) { $ex = $ex.InnerException }
            $script:OtaLastError = "$Url : $($ex.Message)"
            return $null
        } finally {
            if ($ms)     { try { $ms.Dispose() } catch { Write-RdsIgnored $_ } }
            if ($stream) { try { $stream.Dispose() } catch { Write-RdsIgnored $_ } }
            if ($resp)   { try { $resp.Dispose() } catch { Write-RdsIgnored $_ } }
            if ($cts)    { try { $cts.Dispose() } catch { Write-RdsIgnored $_ } }
        }
    }

    $response = $null; $stream = $null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $request = [System.Net.HttpWebRequest]::Create([System.Uri]::new($Url))
        $request.Timeout = $TimeoutMs
        $request.ReadWriteTimeout = $TimeoutMs
        $request.UserAgent = "RDS-BG-Manager"
        try { if ($request.Proxy) { $request.Proxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials } } catch { Write-RdsIgnored $_ }
        $response = $request.GetResponse()
        $stream = $response.GetResponseStream()
        $ms = New-Object System.IO.MemoryStream
        $buffer = New-Object byte[] 65536
        while (($n = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $ms.Write($buffer, 0, $n)
            if ($ms.Length -gt $MaxBytes) { throw "Download larger than $MaxBytes bytes - refused." }
        }
        $bytes = $ms.ToArray()
        return , $bytes
    } catch {
        $script:OtaLastError = "$Url : $($_.Exception.Message)"
        return $null
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { Write-RdsIgnored $_ } }
        if ($response) { try { $response.Close() } catch { Write-RdsIgnored $_ } }
    }
}

function Get-OtaScriptVersion {
    # [version] from the '# VERSION: a.b.c.d' header of a script (bytes or file), $null if missing.
    # -Raw returns the text exactly as published: [version] would print '2026.11.13.01' as '2026.11.13.1'.
    param([byte[]]$Bytes, [string]$Path, [switch]$Raw)
    try {
        if ($Path) {
            if (-not (Test-Path -LiteralPath $Path)) { return $null }
            $Bytes = [System.IO.File]::ReadAllBytes($Path)
        }
        if (-not $Bytes -or $Bytes.Length -eq 0) { return $null }
        $count = [Math]::Min($Bytes.Length, 65536)   # the header is at the top
        $text = (New-Object System.Text.UTF8Encoding($false)).GetString($Bytes, 0, $count).TrimStart([char]0xFEFF)
        $m = [regex]::Match($text, $script:OtaVersionRegex)
        if ($m.Success) {
            if ($Raw) { return $m.Groups[1].Value }
            return [version]$m.Groups[1].Value
        }
    } catch { Write-RdsIgnored $_ }
    return $null
}

function Get-RunningToolVersion {
    # [version] of the running copy, from $script:ToolVersion in 00-Header.ps1 ($null if missing).
    # Not read from a file: the entry script is a loader and carries no '# VERSION:' header.
    $v = Get-RdsToolVersion
    if (-not $v) { return $null }
    try { return [version]$v } catch { return $null }
}

function Check-For-Updates-Silent {
    <#
    .DESCRIPTION
    Reads the published version from Config.UpdateUrl and compares it with the running one
    ($script:ToolVersion). Returns @{ HasUpdate; NewVersion; CurrentVersion } when the published
    version is strictly newer, otherwise $null. NOTHING is installed - see Open-ReleasePage.
    $script:OtaLastError tells why nothing was returned after a failure.
    #>
    param()
    $script:OtaLastError = $null
    try {
        if (-not $global:UpdateUrl) { $script:OtaLastError = "No update URL configured."; return $null }
        $current = Get-RunningToolVersion
        if (-not $current) { $script:OtaLastError = "Cannot determine the running version (the version constant is missing)."; return $null }

        $bytes = Get-OtaPayload -Url $global:UpdateUrl
        if ($null -eq $bytes) {
            if (-not $script:OtaLastError) { $script:OtaLastError = "Download failed: $($global:UpdateUrl)" }
            return $null
        }
        $remote = Get-OtaScriptVersion -Bytes ([byte[]]$bytes)
        if (-not $remote) { $script:OtaLastError = "$($global:UpdateUrl) has no '# VERSION:' header - it must be the raw src/00-Header.ps1 of the release repo."; return $null }
        if ($remote -gt $current) {
            return @{
                HasUpdate      = $true
                NewVersion     = [string](Get-OtaScriptVersion -Bytes ([byte[]]$bytes) -Raw)
                CurrentVersion = [string](Get-RdsToolVersion)
            }
        }
    } catch {
        $script:OtaLastError = $_.Exception.Message
    }
    return $null
}

function Open-ReleasePage {
    <#
    .DESCRIPTION
    Opens Config.RepoUrl in the default browser so the user downloads the new version themselves.
    The URL comes from the config file only (validated as https:// at startup) - never from the
    network. Returns $true when the browser was started. The URL is always printed as well, because
    a remote session may have no browser.
    #>
    param()
    if (-not $global:RepoUrl) {
        Write-Host "No RepoUrl in rds_bg_manager.config.psd1 - nothing to open." -ForegroundColor Yellow
        return $false
    }
    Write-Host "Repository: $global:RepoUrl" -ForegroundColor Cyan
    Write-Host "Download the new version by hand and replace the whole src\ folder next to rds_bg_manager.ps1." -ForegroundColor Gray
    try {
        Start-Process -FilePath $global:RepoUrl -ErrorAction Stop | Out-Null
        return $true
    } catch {
        Write-Host "Could not open the browser ($($_.Exception.Message)) - open the address above manually." -ForegroundColor Yellow
        return $false
    }
}

function Check-For-Updates-Interactive {
    param()
    Show-Header
    Write-Host "Checking the published version..." -ForegroundColor Green
    Write-Host "Source: $global:UpdateUrl" -ForegroundColor Gray

    $updateInfo = Check-For-Updates-Silent
    if ($updateInfo) {
        $global:UpdateAvailable = $updateInfo
        Write-Host "`nCurrent Version:   $($updateInfo.CurrentVersion)" -ForegroundColor White
        Write-Host "Published Version: $($updateInfo.NewVersion)" -ForegroundColor Green
        Write-Host "`nA newer version is published. The tool does not update itself." -ForegroundColor Green
        $open = Read-Host "Open the repository in the browser? (y/N)"
        if ("$open".Trim() -ieq 'y') { [void](Open-ReleasePage) }
    } else {
        $cur = Get-RunningToolVersion
        if ($cur) { Write-Host "Current Version: $cur" -ForegroundColor White }
        if ($script:OtaLastError) {
            Write-Host "Could not check the published version: $($script:OtaLastError)" -ForegroundColor Yellow
        } else {
            Write-Host "You are running the latest published version." -ForegroundColor Green
        }
    }
    Read-Host "Press Enter to menu..."
}
function Get-StartupAwsConfigSummary {
    <#
    .DESCRIPTION
    Counts the sections of an AWS config file: [profile x] and [default] profiles, [sso-session x]
    sections and legacy SSO profiles (sso_start_url directly in the profile, no sso-session).
    #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $profiles = 0; $sessions = 0; $legacy = 0; $hasDefault = $false
    $section = $null; $isProfile = $false; $sectionLegacy = $false
    foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        if ($line -match '^\[\s*(.+?)\s*\]$') {
            if ($isProfile -and $sectionLegacy) { $legacy++ }
            $section = $Matches[1]; $isProfile = $false; $sectionLegacy = $false
            if ($section -eq 'default') { $profiles++; $hasDefault = $true; $isProfile = $true }
            elseif ($section -match '^profile\s+\S') { $profiles++; $isProfile = $true }
            elseif ($section -match '^sso-session\s+\S') { $sessions++ }
            continue
        }
        if ($isProfile -and $line -match '^sso_start_url\s*=') { $sectionLegacy = $true }
    }
    if ($isProfile -and $sectionLegacy) { $legacy++ }
    return [PSCustomObject]@{ Profiles = $profiles; Sessions = $sessions; LegacySso = $legacy; HasDefault = $hasDefault }
}

function Write-StartupAwsConfigStatus {
    # Not critical: prints what the AWS config file contains (or how to create one).
    # AWS config file (honours AWS_CONFIG_FILE like the CLI)
    $awsConfigPath = Get-AWSConfigFilePath
    if (Test-Path -LiteralPath $awsConfigPath) {
        try {
            $summary = Get-StartupAwsConfigSummary -Path $awsConfigPath
            if ($summary.Profiles -gt 0 -or $summary.Sessions -gt 0) {
                $legacyText = if ($summary.LegacySso -gt 0) { ", $($summary.LegacySso) legacy SSO profile(s) with sso_start_url" } else { "" }
                $defaultText = if ($summary.HasDefault) { " incl. [default]" } else { "" }
                Write-Host "  [OK] AWS config ($($summary.Profiles) profile(s)$defaultText, $($summary.Sessions) SSO session(s)$legacyText)  - $awsConfigPath" -ForegroundColor Green
            } else {
                Write-Host "  [??] AWS config exists but has no profiles or SSO sessions." -ForegroundColor Yellow
                Write-Host "       Run: aws configure sso" -ForegroundColor DarkGray
            }
        } catch {
            Write-Host "  [??] AWS config found but could not be read: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    } else {
        Write-Host "  [??] AWS config not found at: $awsConfigPath" -ForegroundColor Yellow
        Write-Host "       Run: aws configure sso" -ForegroundColor DarkGray
    }
}

# --- INITIALIZATION ---

function Start-UpdateCheckJob {
    # PS-17: the published version is read in a background job (a slow or missing network never delays the start).
    # The job is self-contained (no script functions): it returns @{ NewVersion; CurrentVersion } or $null.
    if (-not $global:UpdateUrl) { return $null }
    return Start-BackgroundJob -ScriptBlock {
        param($Url, $Current)
        try {
            $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 8 -MaximumRedirection 3
            # a UTF-8 BOM stays at the start of the text (U+FEFF, or its three bytes read as Latin-1) and would hide '# VERSION:'
            $rawContent = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
            $content = $rawContent.TrimStart([char]0xFEFF, [char]0xEF, [char]0xBB, [char]0xBF)
            if ($content.Length -gt 2MB) { return $null }   # SEC2-15..22: a version header is small; a large answer is not read
            if ($content -match '(?m)^#\s*VERSION:\s*(\d+\.\d+\.\d+\.\d+)') {
                $remote = $Matches[1]
                if ([version]$remote -gt [version]$Current) { return @{ NewVersion = $remote; CurrentVersion = $Current } }
            }
        } catch { $null = $_ }
        return $null
    } -ArgumentList @([string]$global:UpdateUrl, [string](Get-RdsToolVersion))
}

function Show-UpdateNotice {
    # Harvests the background version check when it has finished and shows the notice once (default answer: No).
    [void](Receive-UpdateCheck)
    if ($global:UpdateAvailable -and -not $global:UpdateNoticeShown) {
        $global:UpdateNoticeShown = $true
        Write-Host ""
        Write-Host "====================================================" -ForegroundColor Cyan
        Write-Host "  NEW VERSION PUBLISHED" -ForegroundColor Green
        Write-Host "  Current:   $($global:UpdateAvailable.CurrentVersion)" -ForegroundColor White
        Write-Host "  Published: $($global:UpdateAvailable.NewVersion)" -ForegroundColor Green
        Write-Host "  The tool does not update itself - download it by hand." -ForegroundColor Gray
        Write-Host "====================================================" -ForegroundColor Cyan
        Write-Host ""
        $updateChoice = Read-Host "Open the repository in the browser? (y/N)"
        if ("$updateChoice".Trim() -ieq 'y') {
            [void](Open-ReleasePage)
            Read-Host "Press Enter to continue with the current version..."
        } else {
            Write-Host "Continuing with the current version." -ForegroundColor DarkGray
        }
    }

}

function Start-RdsMain {
    # Dependency check — abort on critical failures (missing AWS CLI, unsupported PS)
    if (-not (Test-StartupDependencies)) {
        Write-Host "One or more critical dependencies are missing. Please resolve them and restart the script." -ForegroundColor Red
        Read-Host "Press Enter to exit"
        exit 1
    }
    if (Invoke-SsoElevation) { return }   # a copy with administrator rights took over (passkey picking)

    Invoke-LogRetention
    if ((Get-RdsRootPath) -match '(?i)OneDrive') {
        Write-Host "WARNING: the tool folder is inside OneDrive - logs, the audit trail and the settings would be synchronised to the cloud." -ForegroundColor Yellow
    }

    # R5: calls that were started and never got a recorded result (the previous session stopped during them)
    $unfinished = @(Get-AuditUnfinished)
    if ($unfinished.Count -gt 0) {
        Write-Host "WARNING: $($unfinished.Count) AWS change(s) were started but have no recorded result (outcome UNKNOWN - check them in AWS):" -ForegroundColor Red
        foreach ($u in @($unfinished | Select-Object -First 5)) {
            Write-Host "  $($u.ts)  profile $($u.profile)  $($u.command)" -ForegroundColor Yellow
        }
    }

    # PS-17: the version check runs in the background; its answer is shown at the next menu (see Show-UpdateNotice)
    $global:UpdateCheckJob = Start-UpdateCheckJob
    $global:UpdateAvailable = $null
    Show-UpdateNotice
    # (the notice block itself lives in Show-UpdateNotice)
    # PS-18: the region variables set by the tool are put back however the tool ends (Quit included)
    $savedRegionEnv = @{ AWS_REGION = $env:AWS_REGION; AWS_DEFAULT_REGION = $env:AWS_DEFAULT_REGION }
    try {
        while ($true) {
            $global:AWSConfigDataCache = $null  # Clear config cache on session restart
            # Loop wrapper for Select-AWSProfile to avoid deep recursion (3.7)
            while ($true) {
                $global:RestartSessionSelection = $false   # also after F1 / sign-out in the client menu itself
                $result = Select-AWSProfile
                if ($result -ne "__RESTART__") { break }
            }

            Show-UpdateNotice
            # --- old Blues waiting for a decision (once per profile and region in this session) ---
            $oldBlueKey = "$global:AWSProfile|$global:AWSRegion"
            if ($oldBlueKey -ne $script:OldBlueNoticeKey) {
                $script:OldBlueNoticeKey = $oldBlueKey
                if (Show-BGSwOldBluesPending) { Read-Host "Press Enter to continue to the menu" | Out-Null }
            }

            # --- MAIN LOOP --- ('Restart' = F1 back to profile selection)
            $mainResult = Show-MainMenu
            if ($mainResult -eq 'Quit') {
                try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                Clear-Host
                if ($global:LogLinesLost -and [int]$global:LogLinesLost -gt 0) {
                    Write-Host "Note: $($global:LogLinesLost) log line(s) could not be written to the log file during this session." -ForegroundColor Yellow
                }
                Write-Host "Exiting..."
                return
            }
        }
    } finally {
        $env:AWS_REGION = $savedRegionEnv['AWS_REGION']
        $env:AWS_DEFAULT_REGION = $savedRegionEnv['AWS_DEFAULT_REGION']
    }
}

function Select-Client-Session {
    Write-Log "Reading AWS Configuration..." -ForegroundColor Green
    $configData = Get-AWSConfigData
    $global:AWSConfigDataCache = $configData

    # Ensure array even if single session
    $sessions = @($configData.Sessions.Keys | Sort-Object)
    if ($sessions.Count -eq 0) {
        return $null # No sessions found, fall back to listing all profiles
    }

    $options = @($sessions)

    # Version check (notify only - the tool never updates itself)
    # Badge is read at every redraw: [NEW] appears as soon as the background check has found a newer version
    $otaEntry = [PSCustomObject]@{ Label = "Check Published Version" } |
        Add-Member -MemberType ScriptProperty -Name Badge -Value { if ($global:UpdateAvailable) { '[NEW]' } } -PassThru
    $options += "------------------------------------------"
    $options += $otaEntry
    $options += "Show All Profiles"
    $options += (Get-SettingsLabel)

    $idx = Show-Menu -Title "Select Client (SSO Session)" -Options $options -EnableFilter

    # F5 / F1 re-show this menu (previously they fell into the 'ESC = exit' branch and closed the tool)
    if ($idx -eq (Get-MenuCode -Name Refresh) -or $idx -eq (Get-MenuCode -Name Restart)) { return "__OTA__" }

    # OTA option
    if ($idx -eq ($options.Count - 3)) {
        Check-For-Updates-Interactive
        return "__OTA__"  # Signal to re-show client menu
    }

    if ($idx -eq ($options.Count - 1)) {
        Show-SettingsMenu
        return "__OTA__"  # re-show client menu
    }

    if ($idx -eq ($options.Count - 2)) { return $null } # Show All
    if ($idx -lt 0) { exit } # Cancel (ESC at root = exit)
    if ($idx -ge $sessions.Count) { return "__OTA__" } # Separator row selected - just re-show

    $selectedSession = $sessions[$idx]
    return @{
        SessionName = $selectedSession
        Profiles = $configData.Sessions[$selectedSession]
        ConfigData = $configData
    }
}

function Select-AWSProfile {
    # 1. Select Session
    $sessionInfo = Select-Client-Session
    if ($sessionInfo -eq "__OTA__") { return "__RESTART__" }

    Write-Log "Loading AWS Profiles..." -ForegroundColor Green
    $origEAP = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $allProfiles = aws configure list-profiles
        if ($allProfiles -is [string]) { $allProfiles = @($allProfiles) }
        elseif ($allProfiles -is [Array]) { }
        else { $allProfiles = @() }
    } catch {
        Write-Log "Error listing profiles: $_" -ForegroundColor Red
        $allProfiles = @()
    } finally {
        $ErrorActionPreference = $origEAP
    }

    # Store config metadata globally for header use
    if ($sessionInfo) {
        $global:AWSConfigMetadata = $sessionInfo.ConfigData.Metadata
    } else {
        # Cache AWS config data to avoid re-parsing
        if (!$global:AWSConfigDataCache) {
            $global:AWSConfigDataCache = Get-AWSConfigData
        }
        $global:AWSConfigMetadata = $global:AWSConfigDataCache.Metadata
    }

    # 2. Filter Profiles if session selected
    if ($sessionInfo) {
        # Filter allProfiles to only those in sessionInfo.Profiles
        $filteredProfiles = $allProfiles | Where-Object { $sessionInfo.Profiles -contains $_ }
        $displayProfilesRaw = @($filteredProfiles)
    } else {
        $displayProfilesRaw = $allProfiles
    }

    # Create color-coded options for better readability
    $displayProfiles = @()
    foreach ($prof in $displayProfilesRaw) {
        $meta = if ($global:AWSConfigMetadata.ContainsKey($prof)) { $global:AWSConfigMetadata[$prof] } else { $null }
        $typeVal = if ($meta -and $meta.Type) { $meta.Type } else { "" }
        $envVal = if ($meta -and $meta.Env) { $meta.Env } else { "" }

        $color = Get-ProfileColor -ProfileName $prof -Type $typeVal -Env $envVal
        $cls = Get-ProfileEnvironmentClass -ProfileName $prof -Type $typeVal -Env $envVal

        $label = "$prof [$(if ($envVal) { $envVal } else { '?' }) / $(if ($typeVal) { $typeVal } else { '?' }) -> $cls]"

        $displayProfiles += [PSCustomObject]@{ Label = $label; Color = $color; Value = $prof }
    }

    # Add options
    $displayProfiles += "Add New Profile (aws configure sso)"
    $displayProfiles += "Delete Profile"
    $displayProfiles += "Back/Exit"

    $title = if ($sessionInfo) { "Select AWS Profile (Client: $($sessionInfo.SessionName))" } else { "Select AWS Profile" }
    $idx = Show-Menu -Title $title -Options $displayProfiles -EnableFilter

    # Exit/Back, F5, F1 - always go back to client selection (never index the list with a signal value)
    if ($idx -isnot [int] -or $idx -lt 0 -or $idx -ge $displayProfiles.Count -or $idx -eq ($displayProfiles.Count - 1)) {
        $global:RestartSessionSelection = $false
        return "__RESTART__"
    }

    # Delete Profile
    if ($idx -eq ($displayProfiles.Count - 2)) {
        Remove-AWSProfile-Interactive
        return "__RESTART__" # Reload profiles after deletion
    }

    # Add New Profile
    if ($idx -eq ($displayProfiles.Count - 3)) {
        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
        Clear-Host
        Write-Log "Starting AWS SSO Configuration..." -ForegroundColor Cyan
        $origEAP = $ErrorActionPreference
        try { $ErrorActionPreference = 'Continue'; aws configure sso } finally { $ErrorActionPreference = $origEAP }
        $global:AWSConfigDataCache = $null   # new profile / session -> re-parse config
        Write-Log "Configuration complete." -ForegroundColor Green
        Read-Host "Press Enter to reload profiles..."
        return "__RESTART__" # Signal outer loop to reload instead of recursive call
    }

    $selectedItem = $displayProfiles[$idx]
    $newProfile = if ($selectedItem -is [string]) { $selectedItem } else { $selectedItem.Value }

    # Everything cached/selected so far belongs to the previous profile - drop it BEFORE switching.
    Reset-SessionState
    $global:AWSProfile = $newProfile

    # Update Window Title
    # Format: Client | Profile - Role
    $clientName = if ($sessionInfo) { $sessionInfo.SessionName } else { "UnknownClient" }

    # Try to find role if we have config data, otherwise parse again or skip
    $roleName = "UnknownRole"
    if ($sessionInfo -and $sessionInfo.ConfigData.Roles.ContainsKey($global:AWSProfile)) {
        $roleName = $sessionInfo.ConfigData.Roles[$global:AWSProfile]
    } else {
        # Fallback parsing if we didn't get session info (e.g. Show All)
        $tempData = Get-AWSConfigData
        if ($tempData.Roles.ContainsKey($global:AWSProfile)) {
            $roleName = $tempData.Roles[$global:AWSProfile]
        }
        # Try to find session if missing
        if ($clientName -eq "UnknownClient") {
             foreach ($key in $tempData.Sessions.Keys) {
                 if ($tempData.Sessions[$key] -contains $global:AWSProfile) {
                     $clientName = $key
                     break
                 }
             }
        }
    }

    try { $Host.UI.RawUI.WindowTitle = "$clientName | $global:AWSProfile - $roleName" } catch { Write-RdsIgnored $_ }

    Check-SSOSession | Out-Null
}
