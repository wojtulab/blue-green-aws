function Show-RdsSnapDeletionSummary {
    param($Summary)
    Write-Host ""
    Write-Host "SUMMARY" -ForegroundColor Magenta
    if ($Summary.DryRun -gt 0) { Write-Host "  Dry-run (not deleted): $($Summary.DryRun)" -ForegroundColor Magenta }
    Write-Host "  Deleted : $($Summary.Deleted)" -ForegroundColor Green
    if ($Summary.Gone -gt 0) { Write-Host "  Already gone: $($Summary.Gone)" -ForegroundColor DarkGray }
    if ($Summary.Protected -gt 0) { Write-Host "  Skipped (protected tag): $($Summary.Protected)" -ForegroundColor Yellow }
    $color = if ($Summary.Failed -gt 0) { 'Red' } else { 'Gray' }
    Write-Host "  Failed  : $($Summary.Failed)" -ForegroundColor $color
    foreach ($f in @($Summary.Results | Where-Object { $_.Status -eq 'FAILED' })) {
        Write-Host "    - $($f.Id): $($f.Msg)" -ForegroundColor Red
    }
}

function Remove-RDSSnapshot-Interactive {
    if (-not (Assert-WritableProfile 'Delete snapshots')) { Read-Host 'Press Enter to menu...'; return }

    $inv = $null
    $snaps = @()
    $r = $null
    while ($true) {
        if ($null -eq $inv) {
            Show-Header
            Write-Host "Fetching ALL manual snapshots (this may take a moment)..." -ForegroundColor Green
            try {
                $inv = Get-RdsSnapInventory
            } catch {
                $d = Get-RdsSnapErrorDetail $_
                Write-Host "Error reading snapshots ($($d.Kind)): $($d.Message)" -ForegroundColor Red
                Read-Host "Press Enter to menu..."
                return
            }
            foreach ($w in @($inv.Warnings)) { Write-Log "Warning: $w" -ForegroundColor DarkYellow }
        }
        $snaps = @($inv.Snapshots)
        if ($snaps.Count -eq 0) {
            Write-Host "No manual snapshots found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $options = @($snaps | ForEach-Object { [PSCustomObject]@{ Label = $_.Label; Color = $_.Color } })
        $orphanCount = @($snaps | Where-Object { $_.IsOrphan -eq $true }).Count
        $title = "DELETE SNAPSHOTS - manual: $($snaps.Count), orphans: $orphanCount (filter: name/source, F5 refresh)"
        if (-not $inv.OrphanCheck) { $title = "DELETE SNAPSHOTS - manual: $($snaps.Count), orphan check unavailable (F5 refresh)" }
        $r = Resolve-RdsSnapMenuResult -Result (Show-Menu -Title $title -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        if ($r.Action -eq 'Refresh') { $inv = $null; continue }
        if ($r.Action -ne 'Selected') { return }
        break
    }
    if ($r.Indices.Count -eq 0) {
        Write-Host "No snapshots selected." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $selected = @($r.Indices | ForEach-Object { $snaps[$_] })
    $busy = @($selected | Where-Object { $_.Status -in @('creating', 'deleting') })
    $toDelete = @($selected | Where-Object { $_.Status -notin @('creating', 'deleting') })

    Show-Header
    if ($busy.Count -gt 0) {
        Write-Host "NOTE: $($busy.Count) snapshot(s) skipped (still creating / already deleting):" -ForegroundColor Yellow
        foreach ($b in $busy) { Write-Host "  - $($b.Id) [$($b.Status)]" -ForegroundColor DarkYellow }
        Write-Host ""
    }
    if ($toDelete.Count -eq 0) {
        Write-Host "Nothing left to delete." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $orphans = @($toDelete | Where-Object { $_.IsOrphan -eq $true })
    if ($orphans.Count -gt 0) {
        Write-Host "WARNING: $($orphans.Count) selected snapshot(s) are ORPHANS - their source instance/cluster no longer exists." -ForegroundColor Red -BackgroundColor Yellow
        Write-Host "They may be the LAST COPY of a deleted database. Deleting them cannot be undone." -ForegroundColor Red
        foreach ($o in $orphans) { Write-Host "  - $($o.Id) (source: $($o.SourceId), $($o.AgeDays)d, $($o.SizeGB) GB)" -ForegroundColor Red }
        $ans = "$(Read-Host "Type 'ORPHANS' to delete them as well, or press ENTER to keep them (they are removed from the selection)")".Trim()
        if ($ans -cne 'ORPHANS') {
            $toDelete = @($toDelete | Where-Object { $_.IsOrphan -ne $true })
            Write-Host "Orphan snapshots kept." -ForegroundColor Green
            if ($toDelete.Count -eq 0) {
                Write-Host "Nothing left to delete." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."
                return
            }
        }
        Write-Host ""
    }

    $gb = (@($toDelete | ForEach-Object { if ($_.SizeGB) { [int]$_.SizeGB } else { 0 } }) | Measure-Object -Sum).Sum
    Write-Host "WARNING: You have selected $($toDelete.Count) manual snapshot(s) ($gb GB allocated) for deletion." -ForegroundColor Red -BackgroundColor Yellow
    Write-Host "--------------------------------------------------" -ForegroundColor Red
    $limitDisplay = 15
    $n = 0
    foreach ($s in $toDelete) {
        if ($n -lt $limitDisplay) { Write-Host " - $($s.Label)" -ForegroundColor Red }
        $n++
    }
    if ($toDelete.Count -gt $limitDisplay) { Write-Host " ... and $($toDelete.Count - $limitDisplay) more." -ForegroundColor Red }
    Write-Host "--------------------------------------------------" -ForegroundColor Red

    if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources @($toDelete | ForEach-Object { $_.Id }))) {
        Write-Host "Operation cancelled."
        Read-Host "Press Enter to menu..."
        return
    }
    $summary = Invoke-RdsSnapDeletion -Snapshots $toDelete
    Show-RdsSnapDeletionSummary -Summary $summary
    Read-Host "Press Enter to menu..."
}

# --- PROGRESS MONITOR ---

function Get-RdsSnapMonitorRows {
    <#
    .DESCRIPTION
    The 10 most recent snapshots (instance + cluster; in progress or created in the last 10 days).
    Returns @{ Rows; Warning }. Throws when the instance snapshots cannot be read.
    #>
    $tenDaysAgo = (Get-Date).ToUniversalTime().AddDays(-10).ToString("yyyy-MM-dd")
    $rows = New-Object System.Collections.Generic.List[object]
    $warning = ''
    $query = "DBSnapshots[?Status=='creating' || Status=='backing-up' || SnapshotCreateTime >= '$tenDaysAgo'] | sort_by(@, &SnapshotCreateTime || '9999-12-31')[-10:]"
    $clusterQuery = "DBClusterSnapshots[?Status=='creating' || Status=='backing-up' || SnapshotCreateTime >= '$tenDaysAgo'] | sort_by(@, &SnapshotCreateTime || '9999-12-31')[-10:]"
    # both reads run at once (raw, read-only); a failed or unparsable one is simply repeated the old way below, so errors/warnings stay as before
    $pre = @{}
    $jobs = @(
        [PSCustomObject]@{ Index = 0; Args = [string[]]@('rds', 'describe-db-snapshots', '--query', $query, '--profile', $global:AWSProfile, '--output', 'json', '--no-cli-pager') },
        [PSCustomObject]@{ Index = 1; Args = [string[]]@('rds', 'describe-db-cluster-snapshots', '--query', $clusterQuery, '--profile', $global:AWSProfile, '--output', 'json', '--no-cli-pager') }
    )
    foreach ($r in @(Invoke-ParallelAws -Jobs $jobs -ThrottleLimit 2)) {
        if ($r -and [int]$r.Exit -eq 0 -and "$($r.Out)".Trim()) { try { $pre[[int]$r.Index] = @("$($r.Out)" | ConvertFrom-Json) } catch { Write-RdsIgnored $_ } }
    }
    $instRaw = if ($pre.ContainsKey(0)) { $pre[0] } else { Invoke-AwsJson -Arguments @("rds", "describe-db-snapshots", "--query", $query, "--profile", $global:AWSProfile) }
    foreach ($s in @($instRaw)) {
        if ($s) { $rows.Add((ConvertTo-RdsSnapRecord -Raw $s -Kind 'instance')) }
    }
    try {
        $clusterRaw = if ($pre.ContainsKey(1)) { $pre[1] } else { Invoke-AwsJson -Arguments @("rds", "describe-db-cluster-snapshots", "--query", $clusterQuery, "--profile", $global:AWSProfile) }
        foreach ($s in @($clusterRaw)) {
            if ($s) { $rows.Add((ConvertTo-RdsSnapRecord -Raw $s -Kind 'cluster')) }
        }
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        $warning = "Cluster snapshots unavailable ($($d.Kind))"
    }
    # newest first; snapshots without a create time yet (just started) on top; keep 10
    $sorted = @($rows | Sort-Object -Property @{ Expression = { if ($null -ne $_.CreateTimeUtc) { $_.CreateTimeUtc } else { [datetime]::MaxValue } } } -Descending | Select-Object -First 10)
    return [PSCustomObject]@{ Rows = $sorted; Warning = $warning }
}

function Get-RdsSnapMonitorFrame {
    <#
    .DESCRIPTION
    The monitor body as a FIXED number of lines (title, column header, -Slots rows, status, error),
    every line cut to the window width and padded, so a shorter list overwrites old rows (no ghosts).
    #>
    param([object[]]$Rows, [string]$ErrorText = '', [string]$StatusText = '', [int]$Width = 120, [int]$Slots = 10)
    if ($Width -lt 20) { $Width = 20 }
    $max = $Width - 1
    $fmt = "{0,-40} {1,-8} {2,-12} {3,-10} {4,-26} {5,-12} {6,8} {7,7}"
    $out = New-Object System.Collections.Generic.List[string]
    $add = {
        param([string]$Text, [string]$Color)
        if ($Text.Length -gt $max) { $Text = $Text.Substring(0, $max) }
        $line = if ($Color) { Get-AnsiString $Text -Color $Color } else { $Text }
        $out.Add((Pad-Line $line $Width))
    }
    & $add "Monitoring Snapshots (Last 10) - ENTER/ESC: back | F5: refresh now" 'Yellow'
    & $add ('-' * 120) 'Gray'
    & $add ($fmt -f "Snapshot Name", "Type", "Engine", "Version", "Source", "Status", "Progress", "Storage") 'White'
    & $add ('-' * 120) 'Gray'
    $list = @($Rows | Where-Object { $_ })
    for ($i = 0; $i -lt $Slots; $i++) {
        if ($i -lt $list.Count) {
            $s = $list[$i]
            $pct = if ($null -ne $s.PercentProgress -and "$($s.PercentProgress)" -ne '') { "$($s.PercentProgress)%" } else { "-" }
            $storage = if ($s.SizeGB) { "$($s.SizeGB)G" } else { "-" }
            $type = if ($s.Kind -eq 'cluster') { 'cluster' } else { 'instance' }
            $color = 'White'
            if ($s.Status -eq 'available') { $color = 'Green' }
            elseif ($s.Status -in @('creating', 'backing-up', 'copying')) { $color = 'Cyan' }
            elseif ($s.Status -in @('failed', 'incompatible-restore', 'deleting')) { $color = 'Red' }
            & $add ($fmt -f $s.Id, $type, $s.Engine, $s.EngineVersion, $s.SourceId, $s.Status, $pct, $storage) $color
        } elseif ($i -eq 0 -and $list.Count -eq 0) {
            & $add "No snapshots found." 'Gray'
        } else {
            & $add '' ''
        }
    }
    & $add ('-' * 120) 'Gray'
    & $add $StatusText 'DarkGray'
    if ($ErrorText) { & $add $ErrorText 'Red' } else { & $add '' '' }
    & $add '' ''
    return $out.ToArray()
}

function Wait-RdsSnapMonitorKey {
    <#
    .DESCRIPTION
    Waits up to -Seconds, polling the keyboard every 100 ms. Returns 'exit' (ENTER/ESC), 'refresh' (F5)
    or 'timeout'.
    #>
    param([int]$Seconds = 5)
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        try {
            while ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::Enter -or $k.Key -eq [ConsoleKey]::Escape) { return 'exit' }
                if ($k.Key -eq [ConsoleKey]::F5) { return 'refresh' }
            }
        } catch {
            # polling: no console or no key here - nothing to report, the loop goes on
            $null = $_
        }
        if ((Get-Date) -ge $deadline) { break }
        try { Invoke-BGWatcherTick | Out-Null } catch { Write-RdsIgnored $_ }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return 'timeout'
}

function Monitor-Snapshot-Progress {
    param([int]$RefreshSeconds = 5)
    Clear-Host
    try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }
    $rows = @()
    $err = ''
    $lastOk = $null
    try {
        while ($true) {
            try {
                $data = Get-RdsSnapMonitorRows
                $rows = @($data.Rows)
                $err = $data.Warning
                $lastOk = Get-Date
            } catch {
                $d = Get-RdsSnapErrorDetail $_
                $first = ("$($d.Message)" -split "`n")[0]
                $err = "API error ($($d.Kind)) at $(Get-Date -Format 'HH:mm:ss'): $first - retrying in $RefreshSeconds s (data below may be stale)"
                Write-Log "Error checking snapshots: $($d.Message)" -NoConsole
            }
            try { $width = $Host.UI.RawUI.WindowSize.Width } catch { $width = 120 }
            if (-not $width -or $width -lt 20) { $width = 120 }
            $width = $width - 1   # never fill the last column: an exactly full line auto-wraps on some consoles
            $status = if ($lastOk) { "Last refresh: $($lastOk.ToString('HH:mm:ss')) | auto refresh every $RefreshSeconds s" } else { "No data yet" }
            $sb = New-Object System.Text.StringBuilder
            foreach ($hl in @(Get-Header-Lines -Width $width)) { [void]$sb.AppendLine((Pad-Line $hl $width)) }
            foreach ($l in (Get-RdsSnapMonitorFrame -Rows $rows -ErrorText $err -StatusText $status -Width $width)) { [void]$sb.AppendLine($l) }
            try { [Console]::SetCursorPosition(0, 0) } catch { Write-RdsIgnored $_ }
            try { [Console]::Write($sb.ToString()) } catch { Write-RdsIgnored $_ }

            if ($global:TEST_RUN_ONCE) { break }
            $action = Wait-RdsSnapMonitorKey -Seconds $RefreshSeconds
            if ($action -eq 'exit') { break }
        }
    } finally {
        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
    }
}
# --- SNAPSHOT TOOLS: cross-region copy, sharing with other accounts, retention cleanup ---
# Entry point: Show-SnapshotTools-Menu. Shared snapshot helpers (Get-RdsSnapInventory, Read-RdsSnapName,
# Invoke-RdsSnapDeletion ...) live in 16-Snapshots.ps1.

$script:RdsSnapFallbackRegions = @(
    'eu-central-1', 'eu-central-2', 'eu-north-1', 'eu-south-1', 'eu-south-2', 'eu-west-1', 'eu-west-2', 'eu-west-3',
    'us-east-1', 'us-east-2', 'us-west-1', 'us-west-2', 'ca-central-1', 'sa-east-1',
    'ap-south-1', 'ap-southeast-1', 'ap-southeast-2', 'ap-northeast-1', 'ap-northeast-2', 'ap-northeast-3', 'me-central-1'
)

function Show-SnapshotTools-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $options = @(
            "Copy a manual snapshot to another region",
            "Share a manual snapshot with other AWS accounts",
            "Retention cleanup (delete manual snapshots older than N days, with preview)",
            "Back"
        )
        $r = Resolve-MenuResult -Result (Show-Menu -Title "SNAPSHOT TOOLS" -Options $options) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }
        switch ($r.Index) {
            0 { Invoke-RdsSnapCopy-Interactive }
            1 { Invoke-RdsSnapShare-Interactive }
            2 { Invoke-RdsSnapRetention-Interactive }
        }
    }
}

function Select-RdsSnapFromInventory {
    <#
    .DESCRIPTION
    Single-select picker over the manual snapshots (instance + Aurora cluster). F5 re-reads them.
    Returns the snapshot record or $null (ESC / F1 / nothing found).
    #>
    param([string]$Title = 'Select a manual snapshot', [switch]$AvailableOnly)
    $inv = $null
    while ($true) {
        if ($null -eq $inv) {
            Show-Header
            Write-Host "Fetching manual snapshots..." -ForegroundColor Green
            try {
                $inv = Get-RdsSnapInventory -SkipOrphanCheck
            } catch {
                $d = Get-RdsSnapErrorDetail $_
                Write-Host "Error reading snapshots ($($d.Kind)): $($d.Message)" -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                return $null
            }
            foreach ($w in @($inv.Warnings)) { Write-Log "Warning: $w" -ForegroundColor DarkYellow }
        }
        $list = @($inv.Snapshots | Where-Object { -not $AvailableOnly -or $_.Status -eq 'available' })
        if ($list.Count -eq 0) {
            $what = if ($AvailableOnly) { "No manual snapshots in status 'available' found." } else { "No manual snapshots found." }
            Write-Host $what -ForegroundColor Yellow
            Read-Host "Press Enter to continue..."
            return $null
        }
        $opts = @($list | ForEach-Object { [PSCustomObject]@{ Label = $_.Label; Color = $_.Color } })
        $r = Resolve-MenuResult -Result (Show-Menu -Title "$Title (F5 refresh)" -Options $opts -EnableFilter) -Count $opts.Count
        if ($r.Action -eq 'Refresh') { $inv = $null; continue }
        if ($r.Action -ne 'Selected') { return $null }
        return $list[$r.Index]
    }
}

function Get-RdsSnapRegionList {
    <#
    .DESCRIPTION
    Regions enabled for the account (ec2 describe-regions), or a built-in list when that call fails.
    #>
    $regions = @()
    try {
        $out = Invoke-AWS-WithRetry -Arguments @("ec2", "describe-regions", "--query", "Regions[].RegionName", "--output", "text", "--profile", $global:AWSProfile)
        $regions = @((($out -join ' ') -split '\s+') | Where-Object { $_ -match '^[a-z]{2}(-[a-z]+)+-\d+$' } | Sort-Object -Unique)
    } catch {
        Write-Log "Could not list regions ($((Get-AwsErrorKind $_))) - showing common regions." -ForegroundColor Yellow
    }
    if ($regions.Count -eq 0) { $regions = @($script:RdsSnapFallbackRegions | Sort-Object) }
    return $regions
}

function Get-RdsSnapArn {
    <#
    .DESCRIPTION
    The snapshot ARN (from describe output, or built from region + account when missing).
    #>
    param([Parameter(Mandatory = $true)]$Snapshot, [string]$Region)
    if ($Snapshot.Arn) { return [string]$Snapshot.Arn }
    if (-not $Region -or -not $global:AWSAccountId) { throw "Cannot determine the ARN of snapshot '$($Snapshot.Id)' (region/account unknown)." }
    $type = if ($Snapshot.Kind -eq 'cluster') { 'cluster-snapshot' } else { 'snapshot' }
    return "arn:aws:rds:${Region}:$($global:AWSAccountId):${type}:$($Snapshot.Id)"
}

function Get-RdsSnapCopyArguments {
    <#
    .DESCRIPTION
    AWS CLI arguments for a cross-region copy (run against the TARGET region with --region).
    Instance: copy-db-snapshot; Aurora cluster: copy-db-cluster-snapshot.
    #>
    param(
        [Parameter(Mandatory = $true)]$Snapshot,
        [Parameter(Mandatory = $true)][string]$TargetName,
        [Parameter(Mandatory = $true)][string]$SourceRegion,
        [Parameter(Mandatory = $true)][string]$TargetRegion,
        [string]$KmsKeyId,
        [bool]$CopyTags = $true
    )
    $arn = Get-RdsSnapArn -Snapshot $Snapshot -Region $SourceRegion
    if ($Snapshot.Kind -eq 'cluster') {
        $a = @("rds", "copy-db-cluster-snapshot", "--source-db-cluster-snapshot-identifier", $arn, "--target-db-cluster-snapshot-identifier", $TargetName)
    } else {
        $a = @("rds", "copy-db-snapshot", "--source-db-snapshot-identifier", $arn, "--target-db-snapshot-identifier", $TargetName)
    }
    $a += @("--source-region", $SourceRegion, "--region", $TargetRegion)
    if (-not [string]::IsNullOrWhiteSpace($KmsKeyId)) { $a += @("--kms-key-id", $KmsKeyId.Trim()) }
    if ($CopyTags) { $a += "--copy-tags" }
    $a += @("--profile", $global:AWSProfile)
    return [string[]]$a
}

function Invoke-RdsSnapCopy-Interactive {
    if (-not (Assert-WritableProfile 'Copy snapshot')) { Read-Host 'Press Enter to continue...'; return }
    $srcRegion = Get-EffectiveRegion
    if (-not $srcRegion) {
        Write-Host "The current region is unknown (no region in the profile / environment). Select a region first." -ForegroundColor Red
        Read-Host "Press Enter to continue..."
        return
    }
    $snap = Select-RdsSnapFromInventory -Title "COPY SNAPSHOT TO ANOTHER REGION - source snapshot in $srcRegion" -AvailableOnly
    if (-not $snap) { return }

    Show-Header
    Write-Host "Fetching regions..." -ForegroundColor DarkGray
    $regions = @(Get-RdsSnapRegionList | Where-Object { $_ -ne $srcRegion })
    if ($regions.Count -eq 0) {
        Write-Host "No other region available." -ForegroundColor Yellow
        Read-Host "Press Enter to continue..."
        return
    }
    $targetRegion = $null
    while ($true) {
        $r = Resolve-MenuResult -Result (Show-Menu -Title "Target region for '$($snap.Id)' (source: $srcRegion)" -Options $regions -EnableFilter) -Count $regions.Count
        if ($r.Action -eq 'Refresh') {
            $fresh = @(Get-RdsSnapRegionList | Where-Object { $_ -ne $srcRegion })
            if ($fresh.Count -gt 0) { $regions = $fresh }
            continue
        }
        if ($r.Action -ne 'Selected') { return }
        $targetRegion = $regions[$r.Index]
        break
    }

    Show-Header
    Write-Host "COPY SNAPSHOT TO ANOTHER REGION" -ForegroundColor Cyan
    Write-Host "  Source : $($snap.Id) ($($snap.Kind), $($snap.SizeGB) GB, region $srcRegion)" -ForegroundColor Gray
    Write-Host "  Target : region $targetRegion" -ForegroundColor Gray
    $name = Read-RdsSnapName -Default $snap.Id -Prompt "Target snapshot name in $targetRegion"
    if (-not $name) { Write-Host "Cancelled." -ForegroundColor Yellow; return }

    $ct = "$(Read-Host 'Copy tags to the new snapshot? (Y/n)')".Trim()
    $copyTags = ($ct -notmatch '^[nN]')

    $kms = ''
    if ($snap.Encrypted) {
        Write-Host ""
        Write-Host "The snapshot is ENCRYPTED (key: $($snap.KmsKeyId))." -ForegroundColor Yellow
        Write-Host "KMS keys are regional - a key that exists in $targetRegion is required for the copy." -ForegroundColor Yellow
        for ($i = 0; $i -lt 5; $i++) {
            $k = "$(Read-Host "KMS key in $targetRegion (key ARN, key id or alias/...) [ENTER = alias/aws/rds]")".Trim()
            if (-not $k) { $k = 'alias/aws/rds' }
            if ($k -match '\s') { Write-Host "A KMS key identifier cannot contain spaces." -ForegroundColor Red; continue }
            if ($k -match '^arn:' -and $k -notmatch [regex]::Escape(":${targetRegion}:")) {
                Write-Host "That key ARN is not in $targetRegion - KMS keys cannot be used across regions." -ForegroundColor Red
                continue
            }
            $kms = $k
            break
        }
        if (-not $kms) { Write-Host "Cancelled." -ForegroundColor Yellow; return }
    }

    try {
        $a = Get-RdsSnapCopyArguments -Snapshot $snap -TargetName $name -SourceRegion $srcRegion -TargetRegion $targetRegion -KmsKeyId $kms -CopyTags $copyTags
    } catch {
        Write-Host "$_" -ForegroundColor Red
        Read-Host "Press Enter to continue..."
        return
    }

    Write-Host ""
    Write-Host "Summary:" -ForegroundColor Cyan
    Write-Host "  Source ARN    : $(Get-RdsSnapArn -Snapshot $snap -Region $srcRegion)"
    Write-Host "  Target        : $name in $targetRegion"
    if ($kms) { Write-Host "  KMS key       : $kms (in $targetRegion)" }
    Write-Host "  Copy tags     : $(if ($copyTags) { 'yes' } else { 'no' })"
    Write-Host "  NOTE: the manual snapshot quota of the TARGET region is not checked." -ForegroundColor Yellow
    Write-Host "  NOTE: cross-region copies incur data transfer and storage costs." -ForegroundColor DarkGray
    Write-Host "  Command: $(Format-AwsCommand -Arguments $a)" -ForegroundColor DarkGray
    Show-ActionContext
    $go = "$(Read-Host 'Start the copy? (y/N)')".Trim()
    if ($go -ne 'y' -and $go -ne 'Y') { Write-Host "Cancelled." -ForegroundColor Yellow; Read-Host "Press Enter to continue..."; return }

    try {
        $resp = Invoke-AwsJson -Arguments $a
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        Write-Host "Copy failed ($($d.Kind)): $($d.Message)" -ForegroundColor Red
        if ("$($d.Code) $($d.Message)" -match '(?i)AlreadyExists') { Write-Host "A snapshot named '$name' already exists in $targetRegion - choose another name." -ForegroundColor Yellow }
        elseif ("$($d.Code) $($d.Message)" -match '(?i)KMS|key') { Write-Host "Check that the KMS key exists in $targetRegion and that you may use it." -ForegroundColor Yellow }
        elseif (Test-RdsSnapQuotaError -Text $d.Message) { Write-Host "The manual snapshot quota of $targetRegion is exhausted." -ForegroundColor Yellow }
        Read-Host "Press Enter to continue..."
        return
    }
    if ($global:DryRun) {
        Write-Host "DRY-RUN: the command was printed and audited, nothing was copied." -ForegroundColor Magenta
    } else {
        $o = $null
        if ($resp) { $o = if ($snap.Kind -eq 'cluster') { $resp.DBClusterSnapshot } else { $resp.DBSnapshot } }
        Write-Host "Copy started." -ForegroundColor Green
        if ($o) {
            $newId = if ($snap.Kind -eq 'cluster') { $o.DBClusterSnapshotIdentifier } else { $o.DBSnapshotIdentifier }
            $newArn = if ($snap.Kind -eq 'cluster') { $o.DBClusterSnapshotArn } else { $o.DBSnapshotArn }
            $pct = if ($null -ne $o.PercentProgress) { "$($o.PercentProgress)%" } else { '-' }
            Write-Host "  Snapshot : $newId" -ForegroundColor Gray
            Write-Host "  Status   : $($o.Status) ($pct)" -ForegroundColor Gray
            if ($newArn) { Write-Host "  ARN      : $newArn" -ForegroundColor Gray }
        }
        Write-Host "Track it in region $targetRegion (the snapshot monitor shows the current region only)." -ForegroundColor DarkGray
    }
    Read-Host "Press Enter to continue..."
}

# --- SHARE ---

function Test-RdsSnapAccountId {
    param([string]$AccountId)
    return ("$AccountId" -match '^[0-9]{12}$')
}

function ConvertTo-RdsSnapAccountIds {
    <#
    .DESCRIPTION
    Parses account IDs separated by commas/semicolons/spaces. Returns @{ Valid; Invalid } where Invalid
    holds "<value> (<reason>)" strings. The own account and 'all' (public) are rejected.
    #>
    param([string]$Text, [string]$OwnAccountId = $global:AWSAccountId)
    $valid = New-Object System.Collections.Generic.List[string]
    $invalid = New-Object System.Collections.Generic.List[string]
    foreach ($p in @("$Text" -split '[\s,;]+')) {
        $v = $p.Trim()
        if (-not $v) { continue }
        if ($v -ieq 'all') { $invalid.Add("$v (making a snapshot public is not supported here)"); continue }
        if (-not (Test-RdsSnapAccountId -AccountId $v)) { $invalid.Add("$v (an AWS account ID has exactly 12 digits)"); continue }
        if ($OwnAccountId -and $v -eq $OwnAccountId) { $invalid.Add("$v (this is the current account)"); continue }
        if (-not $valid.Contains($v)) { $valid.Add($v) }
    }
    return [PSCustomObject]@{ Valid = $valid.ToArray(); Invalid = $invalid.ToArray() }
}

function Get-RdsSnapShareArguments {
    param([Parameter(Mandatory = $true)]$Snapshot, [string[]]$Add = @(), [string[]]$Remove = @())
    if ($Snapshot.Kind -eq 'cluster') {
        $a = @("rds", "modify-db-cluster-snapshot-attribute", "--db-cluster-snapshot-identifier", $Snapshot.Id)
    } else {
        $a = @("rds", "modify-db-snapshot-attribute", "--db-snapshot-identifier", $Snapshot.Id)
    }
    $a += @("--attribute-name", "restore")
    $addList = @($Add | Where-Object { $_ })
    $remList = @($Remove | Where-Object { $_ })
    if ($addList.Count -gt 0) { $a += "--values-to-add"; $a += $addList }
    if ($remList.Count -gt 0) { $a += "--values-to-remove"; $a += $remList }
    $a += @("--profile", $global:AWSProfile)
    return [string[]]$a
}

function Get-RdsSnapShares {
    <#
    .DESCRIPTION
    Account IDs (or 'all') the snapshot is shared with ('restore' attribute). Throws on API errors.
    #>
    param([Parameter(Mandatory = $true)]$Snapshot)
    if ($Snapshot.Kind -eq 'cluster') {
        $data = Invoke-AwsJson -Arguments @("rds", "describe-db-cluster-snapshot-attributes", "--db-cluster-snapshot-identifier", $Snapshot.Id, "--profile", $global:AWSProfile)
        $attrs = if ($data -and $data.DBClusterSnapshotAttributesResult) { @($data.DBClusterSnapshotAttributesResult.DBClusterSnapshotAttributes) } else { @() }
    } else {
        $data = Invoke-AwsJson -Arguments @("rds", "describe-db-snapshot-attributes", "--db-snapshot-identifier", $Snapshot.Id, "--profile", $global:AWSProfile)
        $attrs = if ($data -and $data.DBSnapshotAttributesResult) { @($data.DBSnapshotAttributesResult.DBSnapshotAttributes) } else { @() }
    }
    $vals = @()
    foreach ($at in $attrs) {
        if ($at -and $at.AttributeName -eq 'restore') { $vals += @($at.AttributeValues | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
    }
    return $vals
}

function Get-RdsSnapKeyManager {
    <#
    .DESCRIPTION
    'AWS' (AWS managed key such as aws/rds - cannot be shared), 'CUSTOMER', or $null when unknown.
    #>
    param([string]$KmsKeyId)
    if (-not $KmsKeyId) { return $null }
    try {
        $out = Invoke-AWS-WithRetry -Arguments @("kms", "describe-key", "--key-id", $KmsKeyId, "--query", "KeyMetadata.KeyManager", "--output", "text", "--profile", $global:AWSProfile)
        $v = "$(@($out) -join '')".Trim()
        if ($v -in @('AWS', 'CUSTOMER')) { return $v }
    } catch { Write-RdsIgnored $_ }
    return $null
}

function Invoke-RdsSnapShare-Interactive {
    $snap = Select-RdsSnapFromInventory -Title "SHARE SNAPSHOT WITH OTHER AWS ACCOUNTS - select a manual snapshot" -AvailableOnly
    if (-not $snap) { return }
    $keyManager = $null
    if ($snap.Encrypted) { $keyManager = Get-RdsSnapKeyManager -KmsKeyId $snap.KmsKeyId }

    while ($true) {
        if ($global:RestartSessionSelection) { return }
        Show-Header
        Write-Host "SHARE SNAPSHOT: $($snap.Id) ($($snap.Kind), source $($snap.SourceId))" -ForegroundColor Cyan
        $shares = $null
        try {
            $shares = @(Get-RdsSnapShares -Snapshot $snap)
        } catch {
            $d = Get-RdsSnapErrorDetail $_
            Write-Host "Could not read the current shares ($($d.Kind)): $($d.Message)" -ForegroundColor Red
        }
        if ($null -ne $shares) {
            if ($shares.Count -eq 0) { Write-Host "Currently shared with: (nobody)" -ForegroundColor Gray }
            else { Write-Host "Currently shared with: $($shares -join ', ')" -ForegroundColor Gray }
            if ($shares -contains 'all') { Write-Host "WARNING: this snapshot is PUBLIC (shared with 'all')!" -ForegroundColor Red }
        }
        if ($snap.Encrypted) {
            Write-Host ""
            Write-Host "The snapshot is ENCRYPTED (key: $($snap.KmsKeyId))." -ForegroundColor Yellow
            Write-Host "  - Encrypted snapshots can only be shared when they use a CUSTOMER-MANAGED KMS key (not aws/rds)." -ForegroundColor Yellow
            Write-Host "  - The target account also needs access to that key (key policy / grant)." -ForegroundColor Yellow
            if ($keyManager -eq 'AWS') { Write-Host "  This snapshot uses an AWS MANAGED key - it CANNOT be shared. Copy it with a customer-managed key first." -ForegroundColor Red }
        }
        $options = @("Add account(s)", "Remove a share", "Back")
        $r = Resolve-MenuResult -Result (Show-Menu -Title "Share '$($snap.Id)'" -Options $options) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }

        if ($r.Index -eq 0) {
            if ($keyManager -eq 'AWS') {
                Write-Host "Cannot share: the snapshot is encrypted with an AWS managed KMS key." -ForegroundColor Red
                Read-Host "Press Enter to continue..."
                continue
            }
            if (-not (Assert-WritableProfile 'Share snapshot')) { Read-Host 'Press Enter to continue...'; continue }
            $ids = @()
            for ($i = 0; $i -lt 10; $i++) {
                $txt = "$(Read-Host 'AWS account ID(s) to share with (12 digits, comma separated; ENTER = cancel)')".Trim()
                if (-not $txt) { break }
                $parsed = ConvertTo-RdsSnapAccountIds -Text $txt
                if ($parsed.Invalid.Count -gt 0) {
                    foreach ($bad in $parsed.Invalid) { Write-Host "  Invalid: $bad" -ForegroundColor Red }
                    Write-Host "Please enter the list again." -ForegroundColor Yellow
                    continue
                }
                $ids = @($parsed.Valid | Where-Object { $null -eq $shares -or $shares -notcontains $_ })
                if ($ids.Count -eq 0) { Write-Host "All of these accounts already have access." -ForegroundColor Yellow }
                break
            }
            if ($ids.Count -eq 0) { continue }
            Write-Host "Snapshot '$($snap.Id)' will be shared (restore permission) with: $($ids -join ', ')" -ForegroundColor Yellow
            if (-not (Confirm-CriticalAction -Action 'SHARE' -Resources @($snap.Id))) { Read-Host 'Press Enter to continue...'; continue }
            try {
                Invoke-AWS-WithRetry -Arguments (Get-RdsSnapShareArguments -Snapshot $snap -Add $ids) | Out-Null
                if ($global:DryRun) { Write-Host "DRY-RUN: nothing was changed." -ForegroundColor Magenta }
                else { Write-Host "Shared with $($ids -join ', ')." -ForegroundColor Green }
            } catch {
                $d = Get-RdsSnapErrorDetail $_
                Write-Host "Sharing failed ($($d.Kind)): $($d.Message)" -ForegroundColor Red
            }
            Read-Host "Press Enter to continue..."
        } elseif ($r.Index -eq 1) {
            if ($null -eq $shares -or $shares.Count -eq 0) {
                Write-Host "The snapshot is not shared (or the shares could not be read)." -ForegroundColor Yellow
                Read-Host "Press Enter to continue..."
                continue
            }
            $rm = Resolve-RdsSnapMenuResult -Result (Show-Menu -Title "Remove shares of '$($snap.Id)' (SPACE to select)" -Options $shares -MultiSelect) -Count $shares.Count -MultiSelect
            if ($rm.Action -ne 'Selected' -or $rm.Indices.Count -eq 0) { continue }
            $remove = @($rm.Indices | ForEach-Object { $shares[$_] })
            if (-not (Assert-WritableProfile 'Remove snapshot share')) { Read-Host 'Press Enter to continue...'; continue }
            $ok = "$(Read-Host "Remove access of $($remove -join ', ')? (y/N)")".Trim()
            if ($ok -ne 'y' -and $ok -ne 'Y') { continue }
            try {
                Invoke-AWS-WithRetry -Arguments (Get-RdsSnapShareArguments -Snapshot $snap -Remove $remove) | Out-Null
                if ($global:DryRun) { Write-Host "DRY-RUN: nothing was changed." -ForegroundColor Magenta }
                else { Write-Host "Access removed for $($remove -join ', ')." -ForegroundColor Green }
            } catch {
                $d = Get-RdsSnapErrorDetail $_
                Write-Host "Removing the share failed ($($d.Kind)): $($d.Message)" -ForegroundColor Red
            }
            Read-Host "Press Enter to continue..."
        }
    }
}

# --- RETENTION CLEANUP ---


function Select-RdsSnapRetention {
    <#
    .DESCRIPTION
    Pure selection for the retention cleanup. From snapshot records (Get-RdsSnapInventory) picks the
    MANUAL snapshots older than -OlderThanDays whose id or source contains -Filter (optional, case-insensitive).
    Never selects: protected tags (keep/retain/do-not-delete), status other than 'available', and -
    unless -IncludeOrphans - orphans or snapshots whose orphan state is unknown.
    Returns @{ Selected; Protected; SkippedOrphans; SkippedNotAvailable }.
    #>
    param(
        [object[]]$Snapshots,
        [Parameter(Mandatory = $true)][ValidateRange(1, 100000)][int]$OlderThanDays,
        [string]$Filter = '',
        [switch]$IncludeOrphans,
        [datetime]$NowUtc = [datetime]::UtcNow
    )
    $sel = New-Object System.Collections.Generic.List[object]
    $prot = New-Object System.Collections.Generic.List[object]
    $orph = New-Object System.Collections.Generic.List[object]
    $na = New-Object System.Collections.Generic.List[object]
    $f = "$Filter".Trim()
    foreach ($s in @($Snapshots)) {
        if ($null -eq $s) { continue }
        if ($s.SnapshotType -and $s.SnapshotType -ne 'manual') { continue }
        if ($f) {
            $hit = ("$($s.Id)".IndexOf($f, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or ("$($s.SourceId)".IndexOf($f, [StringComparison]::OrdinalIgnoreCase) -ge 0)
            if (-not $hit) { continue }
        }
        if ($null -eq $s.CreateTimeUtc) { continue }
        $age = ($NowUtc - [datetime]$s.CreateTimeUtc).TotalDays
        if ($age -le $OlderThanDays) { continue }
        if (Test-RdsSnapProtectedTag -Snapshot $s) { $prot.Add($s); continue }
        if ($s.Status -ne 'available') { $na.Add($s); continue }
        if ($s.IsOrphan -ne $false -and -not $IncludeOrphans) { $orph.Add($s); continue }
        $sel.Add($s)
    }
    return [PSCustomObject]@{
        Selected            = $sel.ToArray()
        Protected           = $prot.ToArray()
        SkippedOrphans      = $orph.ToArray()
        SkippedNotAvailable = $na.ToArray()
    }
}

function Read-RdsSnapRetentionDays {
    for ($i = 0; $i -lt 10; $i++) {
        $t = "$(Read-Host 'Delete manual snapshots OLDER THAN how many days? (integer >= 1, ENTER = cancel)')".Trim()
        if (-not $t) { return $null }
        if ($t -match '^[0-9]{1,5}$' -and [int]$t -ge 1) { return [int]$t }
        Write-Host "Please enter a whole number between 1 and 99999." -ForegroundColor Red
    }
    return $null
}

function Invoke-RdsSnapRetention-Interactive {
    Show-Header
    Write-Host "RETENTION CLEANUP (manual snapshots)" -ForegroundColor Cyan
    Write-Host "Never deleted: snapshots tagged keep / retain / do-not-delete, snapshots not in 'available' state," -ForegroundColor DarkGray
    Write-Host "and - unless you opt in - ORPHANS (source DB deleted; possibly the last copy of its data)." -ForegroundColor DarkGray
    Write-Host ""
    $days = Read-RdsSnapRetentionDays
    if ($null -eq $days) { return }
    $filter = "$(Read-Host 'Optional filter: only snapshots whose name or source contains (ENTER = all)')".Trim()
    $inclOrph = ("$(Read-Host "Include ORPHAN snapshots? Type 'YES' to include them, ENTER = exclude")".Trim() -ceq 'YES')

    Write-Host "Fetching manual snapshots..." -ForegroundColor Green
    try {
        $inv = Get-RdsSnapInventory
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        Write-Host "Error reading snapshots ($($d.Kind)): $($d.Message)" -ForegroundColor Red
        Read-Host "Press Enter to continue..."
        return
    }
    $now = [datetime]::UtcNow
    $res = Select-RdsSnapRetention -Snapshots $inv.Snapshots -OlderThanDays $days -Filter $filter -IncludeOrphans:$inclOrph -NowUtc $now

    Show-Header
    $crit = "older than $days day(s)"
    if ($filter) { $crit += ", name/source contains '$filter'" }
    if ($inclOrph) { $crit += ", orphans INCLUDED" }
    Write-Host "RETENTION CLEANUP PREVIEW - $crit" -ForegroundColor Cyan
    foreach ($w in @($inv.Warnings)) { Write-Host "Warning: $w" -ForegroundColor DarkYellow }
    if (-not $inv.OrphanCheck -and -not $inclOrph) { Write-Host "Orphan state unknown - such snapshots are excluded unless you opt in." -ForegroundColor DarkYellow }
    $fmt = "{0,-50} {1,-30} {2,6} {3,7}  {4}"
    Write-Host ($fmt -f 'Snapshot', 'Source', 'Age(d)', 'GB', 'Flags') -ForegroundColor White
    Write-Host ('-' * 110) -ForegroundColor Gray
    $totalGb = 0
    foreach ($s in $res.Selected) {
        $flags = @()
        if ($s.Kind -eq 'cluster') { $flags += 'AURORA' }
        if ($s.IsOrphan -eq $true) { $flags += 'ORPHAN' } elseif ($null -eq $s.IsOrphan) { $flags += 'ORPHAN?' }
        if ($s.Encrypted) { $flags += 'ENCRYPTED' }
        $gb = if ($s.SizeGB) { [int]$s.SizeGB } else { 0 }
        $totalGb += $gb
        $age = [int][math]::Floor(($now - [datetime]$s.CreateTimeUtc).TotalDays)
        $color = if ($s.IsOrphan -ne $false) { 'DarkYellow' } else { 'Gray' }
        Write-Host ($fmt -f $s.Id, $s.SourceId, $age, $gb, ($flags -join ',')) -ForegroundColor $color
    }
    Write-Host ('-' * 110) -ForegroundColor Gray
    Write-Host "To delete: $($res.Selected.Count) snapshot(s), $totalGb GB allocated." -ForegroundColor Yellow
    if ($res.Protected.Count -gt 0) { Write-Host "Excluded (keep/retain/do-not-delete tag): $($res.Protected.Count)" -ForegroundColor Green }
    if ($res.SkippedOrphans.Count -gt 0) { Write-Host "Excluded (orphan or orphan state unknown): $($res.SkippedOrphans.Count)" -ForegroundColor Green }
    if ($res.SkippedNotAvailable.Count -gt 0) { Write-Host "Excluded (not 'available'): $($res.SkippedNotAvailable.Count)" -ForegroundColor DarkGray }

    if ($res.Selected.Count -eq 0) {
        Write-Host "Nothing to delete." -ForegroundColor Green
        Read-Host "Press Enter to continue..."
        return
    }
    if (-not (Assert-WritableProfile 'Delete snapshots (retention cleanup)')) { Read-Host 'Press Enter to continue...'; return }
    if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources @($res.Selected | ForEach-Object { $_.Id }))) {
        Read-Host "Press Enter to continue..."
        return
    }
    $summary = Invoke-RdsSnapDeletion -Snapshots $res.Selected
    Show-RdsSnapDeletionSummary -Summary $summary
    Read-Host "Press Enter to continue..."
}
