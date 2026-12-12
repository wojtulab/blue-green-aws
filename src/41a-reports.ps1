function Show-RDSRecommendations {
    Show-Header
    Write-Host "Fetching RDS Recommendations (Compute Optimizer)..." -ForegroundColor Green

    $instances = @(Get-RDSInstances | Where-Object { $null -ne $_ })
    if ($instances.Count -eq 0) {
        Write-Host "No instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    try {
        $recData = Invoke-AwsJson -Arguments @("compute-optimizer", "get-rds-database-recommendations", "--profile", $global:AWSProfile)
        $recommendations = @($recData.rdsDatabaseRecommendations | Where-Object { $null -ne $_ })
        if ($recommendations.Count -eq 0) {
            Write-Host "No active recommendations found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
    } catch {
        Write-Host "Error fetching recommendations ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Ensure Compute Optimizer is enabled in this region/account." -ForegroundColor DarkGray
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    Show-Header
    Write-Host "RDS RECOMMENDATIONS (Compute Optimizer)" -ForegroundColor Yellow
    Write-Host ('-' * 120)
    Write-Host ("{0,-30} {1,-15} {2,-10} {3,-20} {4,-20} {5}" -f "Identifier", "Current Class", "Engine", "Finding", "Recommendation", "Reason")
    Write-Host ('-' * 120) -ForegroundColor Gray

    $exportData = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($inst in $instances) {
        $arn = $inst.DBInstanceArn
        $rec = $recommendations | Where-Object { $_.resourceArn -eq $arn } | Select-Object -First 1
        $finding = "No Data"; $recClass = "-"; $reason = "-"; $color = "Gray"
        if ($rec) {
            $finding = $rec.finding
            $opts = @($rec.recommendationOptions | Where-Object { $null -ne $_ })
            if ($opts.Count -gt 0) { $recClass = $opts[0].dbInstanceClass }
            if ($rec.findingReasonCodes) { $reason = @($rec.findingReasonCodes) -join ", " }
            switch ($finding) {
                "Optimized"        { $color = "Green" }
                "OverProvisioned"  { $color = "Yellow" }
                "UnderProvisioned" { $color = "Red" }
                Default            { $color = "White" }
            }
        }
        Write-Host ("{0,-30} {1,-15} {2,-10} {3,-20} {4,-20} {5}" -f $inst.DBInstanceIdentifier, $inst.DBInstanceClass, $inst.Engine, $finding, $recClass, $reason) -ForegroundColor $color
        $exportData.Add([PSCustomObject]@{
            Identifier     = $inst.DBInstanceIdentifier
            CurrentClass   = $inst.DBInstanceClass
            Engine         = $inst.Engine
            Finding        = $finding
            Recommendation = $recClass
            Reason         = $reason
        })
    }
    Write-Host ('-' * 120)
    # Export-Report asks "Enter to menu / E to export" - that is the only pause
    Export-Report -Data $exportData -DefaultFileName "RDSRecommendations"
}

function global:Get-RdsAlarmResourceLabel {
    # DB instance / cluster dimension of an alarm, '-' when none.
    param($Alarm)
    foreach ($d in @($Alarm.Dimensions)) {
        if (-not $d) { continue }
        if ($d.Name -eq 'DBInstanceIdentifier') { return [string]$d.Value }
        if ($d.Name -eq 'DBClusterIdentifier') { return "cluster:$($d.Value)" }
    }
    return '-'
}

function Show-CloudWatchAlarms {
    Show-Header
    Write-Host "Fetching CloudWatch Alarms for AWS/RDS namespace..." -ForegroundColor Green

    try {
        # ONE call for every state; the namespace filter runs server-side in the CLI query
        $alarmArgs = @("cloudwatch", "describe-alarms", "--query", "MetricAlarms[?Namespace=='AWS/RDS']", "--profile", $global:AWSProfile)
        $allAlarms = @(Invoke-AwsJson -Arguments $alarmArgs | Where-Object { $null -ne $_ -and $_.AlarmName })
    } catch {
        Write-Host "Error fetching alarms ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    if ($allAlarms.Count -eq 0) {
        Write-Host "`nNo CloudWatch Alarms found for AWS/RDS namespace." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    $sorted = @($allAlarms | Sort-Object @{ Expression = {
        switch ($_.StateValue) { "ALARM" { 0 } "INSUFFICIENT_DATA" { 1 } default { 2 } }
    } }, @{ Expression = { [string]$_.AlarmName } })

    Write-Host "`nFound $($allAlarms.Count) RDS alarm(s):" -ForegroundColor Cyan
    Write-Host ('-' * 120)
    Write-Host ("{0,-40} {1,-12} {2,-25} {3,-8} {4,-15} {5,-25}" -f "Alarm Name", "State", "Metric", "Op", "Threshold", "DB Resource") -ForegroundColor White
    Write-Host ('-' * 120) -ForegroundColor Gray

    $exportData = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($alarm in $sorted) {
        $color = switch ($alarm.StateValue) {
            "OK"                { "Green" }
            "ALARM"             { "Red" }
            "INSUFFICIENT_DATA" { "Yellow" }
            default             { "White" }
        }
        $dbInst = Get-RdsAlarmResourceLabel -Alarm $alarm
        $op = switch ($alarm.ComparisonOperator) {
            "GreaterThanThreshold"          { ">" }
            "GreaterThanOrEqualToThreshold" { ">=" }
            "LessThanThreshold"             { "<" }
            "LessThanOrEqualToThreshold"    { "<=" }
            default                         { [string]$alarm.ComparisonOperator }
        }
        $alarmName = [string]$alarm.AlarmName
        $name = if ($alarmName.Length -gt 38) { $alarmName.Substring(0, 38) + ".." } else { $alarmName }
        Write-Host ("{0,-40} {1,-12} {2,-25} {3,-8} {4,-15} {5,-25}" -f $name, $alarm.StateValue, $alarm.MetricName, $op, $alarm.Threshold, $dbInst) -ForegroundColor $color
        $exportData.Add([PSCustomObject]@{
            AlarmName   = $alarmName
            State       = $alarm.StateValue
            Metric      = $alarm.MetricName
            Operator    = $op
            Threshold   = $alarm.Threshold
            DBResource  = $dbInst
            StateReason = $alarm.StateReason
        })
    }
    Write-Host ('-' * 120)

    $alarmCount = @($allAlarms | Where-Object { $_.StateValue -eq "ALARM" }).Count
    $okCount = @($allAlarms | Where-Object { $_.StateValue -eq "OK" }).Count
    $insuffCount = @($allAlarms | Where-Object { $_.StateValue -eq "INSUFFICIENT_DATA" }).Count
    Write-Host ""
    if ($alarmCount -gt 0) { Write-Host "  ALARM: $alarmCount" -ForegroundColor Red -NoNewline }
    Write-Host "  OK: $okCount" -ForegroundColor Green -NoNewline
    if ($insuffCount -gt 0) { Write-Host "  INSUFFICIENT_DATA: $insuffCount" -ForegroundColor Yellow -NoNewline }
    Write-Host ""

    Export-Report -Data $exportData -DefaultFileName "CloudWatchAlarms-RDS"
}

function global:Get-SnapshotRetentionRows {
    <#
    .DESCRIPTION
    Rows of the retention audit for manual instance and cluster snapshots. A snapshot that is still
    being created has no SnapshotCreateTime: AgeDays 0, Created '(in progress)', Status as returned.
    #>
    param([array]$InstanceSnapshots, [array]$ClusterSnapshots, [datetime]$NowUtc = (Get-Date).ToUniversalTime())
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($set in @(@{ Type = 'instance'; Items = $InstanceSnapshots }, @{ Type = 'cluster'; Items = $ClusterSnapshots })) {
        foreach ($s in @($set.Items)) {
            if ($null -eq $s) { continue }
            $created = ConvertTo-ReportDateTime $s.SnapshotCreateTime
            $age = 0
            if ($created) { $age = [int][math]::Max(0, [math]::Floor(($NowUtc - $created).TotalDays)) }
            $createdText = if ($created) { $created.ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else {
                $pct = if ($null -ne $s.PercentProgress) { ", $($s.PercentProgress)%" } else { '' }
                "(in progress$pct)"
            }
            $rows.Add([PSCustomObject]@{
                Type     = $set.Type
                Snapshot = [string]$s.DBSnapshotIdentifier
                Source   = [string]$s.DBInstanceIdentifier
                AgeDays  = $age
                Created  = $createdText
                SizeGB   = $s.AllocatedStorage
                Status   = [string]$s.Status
            })
        }
    }
    return $rows.ToArray()
}

function global:Write-ReportQuotaLine {
    param([string]$Label, [int]$Count, [int]$Quota)
    $ratio = if ($Quota -gt 0) { $Count / $Quota } else { 1 }
    $color = if ($ratio -gt 0.85) { "Red" } elseif ($ratio -gt 0.70) { "Yellow" } else { "Green" }
    $pct = if ($Quota -gt 0) { " ($([math]::Round($ratio * 100))%)" } else { "" }
    Write-Host ("  {0,-30} {1} / {2}{3}" -f $Label, $Count, $Quota, $pct) -ForegroundColor $color
}

function Show-SnapshotRetentionAudit {
    Show-Header
    Write-Host "Fetching manual snapshots..." -ForegroundColor Cyan

    try {
        $instSnaps = @(Invoke-AwsJson -Arguments @(
            "rds", "describe-db-snapshots", "--snapshot-type", "manual",
            "--query", "DBSnapshots[*].{DBSnapshotIdentifier:DBSnapshotIdentifier,DBInstanceIdentifier:DBInstanceIdentifier,SnapshotCreateTime:SnapshotCreateTime,AllocatedStorage:AllocatedStorage,Status:Status,PercentProgress:PercentProgress}",
            "--profile", $global:AWSProfile
        ) | Where-Object { $null -ne $_ })
    } catch {
        Write-Host "Error fetching instance snapshots ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $clusterSnaps = @()
    $clusterError = $null
    try {
        $clusterSnaps = @(Invoke-AwsJson -Arguments @(
            "rds", "describe-db-cluster-snapshots", "--snapshot-type", "manual",
            "--query", "DBClusterSnapshots[*].{DBSnapshotIdentifier:DBClusterSnapshotIdentifier,DBInstanceIdentifier:DBClusterIdentifier,SnapshotCreateTime:SnapshotCreateTime,AllocatedStorage:AllocatedStorage,Status:Status,PercentProgress:PercentProgress}",
            "--profile", $global:AWSProfile
        ) | Where-Object { $null -ne $_ })
    } catch {
        $clusterError = "$($_.Exception.Message)"
        Write-Log "Warning: Could not fetch cluster snapshots: $clusterError" -ForegroundColor DarkGray
    }

    $rows = @(Get-SnapshotRetentionRows -InstanceSnapshots $instSnaps -ClusterSnapshots $clusterSnaps)
    $quotas = Get-RdsSnapshotQuotas
    Write-Host ""
    Write-ReportQuotaLine -Label "Manual instance snapshots:" -Count $instSnaps.Count -Quota $quotas.InstanceQuota
    if ($clusterError) {
        Write-Host ("  {0,-30} unknown (could not be read)" -f "Manual cluster snapshots:") -ForegroundColor Yellow
    } else {
        Write-ReportQuotaLine -Label "Manual cluster snapshots:" -Count $clusterSnaps.Count -Quota $quotas.ClusterQuota
    }
    Write-Host "  (instance and Aurora cluster snapshots have separate quotas)" -ForegroundColor DarkGray

    if ($rows.Count -eq 0) {
        Write-Host "`nNo manual snapshots found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    $b7 = @($rows | Where-Object { $_.AgeDays -lt 7 }).Count
    $b30 = @($rows | Where-Object { $_.AgeDays -ge 7 -and $_.AgeDays -lt 30 }).Count
    $b90 = @($rows | Where-Object { $_.AgeDays -ge 30 -and $_.AgeDays -le 90 }).Count
    $b91 = @($rows | Where-Object { $_.AgeDays -gt 90 }).Count
    $busy = @($rows | Where-Object { $_.Status -ne 'available' }).Count
    Write-Host ("  Age <7d: {0}  |  7-30d: {1}  |  30-90d: {2}  |  >90d: {3}{4}" -f $b7, $b30, $b90, $b91, $(if ($busy -gt 0) { "  |  not available (creating...): $busy" } else { "" })) -ForegroundColor Cyan

    Write-Host ""
    Write-Host ("  {0,-9} {1,-50} {2,-25} {3,-7} {4,-17} {5,-7} {6}" -f "Type", "Snapshot", "Source", "AgeDays", "Created", "SizeGB", "Status") -ForegroundColor White
    Write-Host "  $('-' * 125)" -ForegroundColor DarkGray
    foreach ($row in ($rows | Sort-Object AgeDays -Descending)) {
        $rc = if ($row.Status -ne 'available') { "Cyan" } elseif ($row.AgeDays -gt 90) { "Red" } elseif ($row.AgeDays -gt 30) { "Yellow" } else { "Green" }
        $name = if ($row.Snapshot.Length -gt 48) { $row.Snapshot.Substring(0, 48) + ".." } else { $row.Snapshot }
        Write-Host ("  {0,-9} {1,-50} {2,-25} {3,-7} {4,-17} {5,-7} {6}" -f $row.Type, $name, $row.Source, $row.AgeDays, $row.Created, $row.SizeGB, $row.Status) -ForegroundColor $rc
    }
    Write-Host ""
    Export-Report -Data $rows -DefaultFileName "SnapshotRetentionAudit"
}

function global:Get-StorageHealthRows {
    <#
    .DESCRIPTION
    Rows of the storage health report from the instance list and a FreeStorageSpace map
    (instance id -> bytes, $null = no data). Aurora storage is managed by the cluster
    -> 'aurora (auto)'. Used% is only computed when AllocatedStorage > 0. Each row has a Color.
    #>
    param([array]$Instances, [hashtable]$FreeBytes)
    if (-not $FreeBytes) { $FreeBytes = @{} }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($inst in @($Instances)) {
        if ($null -eq $inst) { continue }
        $id = [string]$inst.DBInstanceIdentifier
        $isAurora = ("$($inst.Engine)" -like 'aurora*')
        $alloc = 0.0
        $hasAlloc = ($null -ne $inst.AllocatedStorage) -and [double]::TryParse("$($inst.AllocatedStorage)", [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$alloc)
        $maxAlloc = if ($null -ne $inst.MaxAllocatedStorage -and "$($inst.MaxAllocatedStorage)" -ne '') { $inst.MaxAllocatedStorage } else { '-' }
        $freeGB = '-'; $usedPct = '-'; $color = 'White'
        if ($isAurora) {
            $usedPct = 'aurora (auto)'
            $maxAlloc = '-'
            $color = 'Gray'
        } else {
            $free = $null
            if ($FreeBytes.ContainsKey($id)) { $free = $FreeBytes[$id] }
            if ($null -ne $free) {
                $freeGB = [math]::Round([double]$free / 1GB, 1)
                if ($hasAlloc -and $alloc -gt 0) {
                    $allocBytes = $alloc * 1GB
                    $pct = [math]::Round(($allocBytes - [double]$free) / $allocBytes * 100, 1)
                    if ($pct -lt 0) { $pct = 0 }
                    if ($pct -gt 100) { $pct = 100 }
                    $usedPct = $pct
                    $color = if ($pct -ge 90) { "Red" } elseif ($pct -ge 80) { "Yellow" } else { "Green" }
                }
            }
        }
        $rows.Add([PSCustomObject]@{
            Instance       = $id
            Engine         = $inst.Engine
            AllocatedGB    = $(if ($isAurora) { '-' } elseif ($hasAlloc) { $inst.AllocatedStorage } else { '-' })
            MaxAllocatedGB = $maxAlloc
            FreeGB         = $freeGB
            UsedPct        = $usedPct
            Status         = $inst.DBInstanceStatus
            Color          = $color
        })
    }
    return $rows.ToArray()
}

function Show-StorageHealth {
    Show-Header
    Write-Host "Fetching storage metrics from CloudWatch (FreeStorageSpace, minimum of the last 30 minutes)..." -ForegroundColor Cyan

    $instances = @(Get-RDSInstances | Where-Object { $null -ne $_ })
    if ($instances.Count -eq 0) {
        Write-Host "No RDS instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    # One batched get-metric-data for all non-Aurora instances (Aurora storage is cluster-managed)
    $ids = @($instances | Where-Object { "$($_.Engine)" -notlike 'aurora*' } | ForEach-Object { [string]$_.DBInstanceIdentifier } | Where-Object { $_ })
    $free = @{}
    $metricsError = $null
    if ($ids.Count -gt 0) {
        $m = Get-RDSCloudWatchMetricsBatch -InstanceIds $ids -MetricNames @('FreeStorageSpace') -Statistic 'Minimum' -Period 300 -LookbackMinutes 30 -Reduce 'Minimum'
        $metricsError = Get-CWBatchLastError
        foreach ($id in $ids) { if ($m.ContainsKey($id)) { $free[$id] = $m[$id]['FreeStorageSpace'] } }
    }
    $rows = @(Get-StorageHealthRows -Instances $instances -FreeBytes $free)

    if ($metricsError) {
        Write-Host "WARNING: CloudWatch metrics could not be read: $metricsError" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host ("  {0,-40} {1,-18} {2,-12} {3,-12} {4,-10} {5,-14} {6}" -f "Instance", "Engine", "AllocatedGB", "MaxAllocGB", "FreeGB", "Used%", "Status") -ForegroundColor White
    Write-Host "  $('-' * 120)" -ForegroundColor DarkGray
    foreach ($r in $rows) {
        Write-Host ("  {0,-40} {1,-18} {2,-12} {3,-12} {4,-10} {5,-14} {6}" -f $r.Instance, $r.Engine, $r.AllocatedGB, $r.MaxAllocatedGB, $r.FreeGB, $r.UsedPct, $r.Status) -ForegroundColor $r.Color
    }
    Write-Host ""
    Write-Host "  Used% >= 80 yellow, >= 90 red. MaxAllocGB = storage autoscaling limit ('-' = autoscaling off)." -ForegroundColor DarkGray
    Export-Report -Data @($rows | Select-Object -Property * -ExcludeProperty Color) -DefaultFileName "StorageHealth"
}

function Show-InstanceReports-Menu {
    # Instance picked from its own list on entry; $global:SelectedInstance holds it only while this submenu is open
    # (the reports read it through Get-ReportsActiveInstance).
    $picked = @(Select-RdsInstanceList -Title 'Instance Reports - DB instance (F5 = refresh)' -Single)
    if ($picked.Count -eq 0) { return }
    $global:SelectedInstance = $picked[0]
    try {
        while ($true) {
            if ($global:RestartSessionSelection) { return }
            $menuOptions = @("Details", "Recent Snapshots (Last 5)", "Last 30 Days Snapshots", "Blue/Green Replica Lag", "Database Logs (tail / download / search / follow)", "RDS Events (Last 24h)", "Back")
            $r = Resolve-MenuResult -Result (Show-Menu -Title "Instance Reports: $($global:SelectedInstance.DBInstanceIdentifier)" -Options $menuOptions) -Count $menuOptions.Count -ExcludeLast 1
            if ($r.Action -eq 'Refresh') { Get-CachedRDSInstances -Force | Out-Null; continue }
            if ($r.Action -ne 'Selected') { return }
            switch ($r.Index) {
                0 { Show-Instance-Details }
                1 { Show-RecentSnapshots }
                2 { Show-Last30DaysSnapshots }
                3 { Show-BGReplicaLag }
                4 { Show-DatabaseLogs }
                5 { Show-RDSEvents }
            }
        }
    } finally { $global:SelectedInstance = $null }
}

function global:Get-AwsCallDiagnosticsData {
    # Aggregates logs\aws_calls_*.jsonl into per-operation latency (p50/p95 ms) and error/throttling counts.
    param([string]$LogDir = $global:LogDir)
    $rows = New-Object System.Collections.Generic.List[object]
    if (-not $LogDir -or -not (Test-Path -LiteralPath $LogDir)) { return @() }
    $files = @(Get-ChildItem -LiteralPath $LogDir -Filter 'aws_calls_*.jsonl' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    if ($files.Count -eq 0) { return @() }
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($f in $files) {
        foreach ($line in @([System.IO.File]::ReadAllLines($f.FullName))) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $e = ConvertFrom-Json -InputObject $line; if ($e -and $e.service) { $entries.Add($e) } } catch { $null = $_ }
        }
    }
    if ($entries.Count -eq 0) { return @() }
    foreach ($g in @($entries | Group-Object { "$($_.service) $($_.op)" })) {
        $ms = @($g.Group | ForEach-Object { [int]$_.ms } | Sort-Object)
        $n = $ms.Count
        $p50 = $ms[[int][math]::Floor(($n - 1) * 0.50)]
        $p95 = $ms[[int][math]::Floor(($n - 1) * 0.95)]
        $throttled = @($g.Group | Where-Object { [string]$_.kind -eq 'Throttling' }).Count
        $authErr = @($g.Group | Where-Object { [string]$_.kind -eq 'Auth' }).Count
        $errors = @($g.Group | Where-Object { [int]$_.exit -ne 0 }).Count
        $rows.Add([PSCustomObject]@{
            Operation  = $g.Name
            Calls      = $n
            P50Ms      = $p50
            P95Ms      = $p95
            MaxMs      = $ms[-1]
            Errors     = $errors
            Throttling = $throttled
            AuthErrors = $authErr
        })
    }
    return @($rows | Sort-Object P95Ms -Descending)
}

function Show-AwsCallDiagnostics {
    Show-Header
    Write-Host "AWS CLI CALL DIAGNOSTICS (logs\aws_calls_*.jsonl)" -ForegroundColor Cyan
    Write-Host "--------------------------------------------------" -ForegroundColor DarkGray
    $data = @(Get-AwsCallDiagnosticsData)
    if ($data.Count -eq 0) {
        Write-Host "No AWS CLI call telemetry recorded yet." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    Write-Host ("{0,-44} {1,6} {2,7} {3,7} {4,7} {5,6} {6,6}" -f 'Operation', 'Calls', 'p50ms', 'p95ms', 'maxms', 'Err', 'Throt') -ForegroundColor White
    Write-Host ("-" * 92) -ForegroundColor DarkGray
    foreach ($r in ($data | Select-Object -First 30)) {
        $col = if ($r.Errors -gt 0 -or $r.Throttling -gt 0) { 'Yellow' } elseif ($r.P95Ms -ge 5000) { 'DarkYellow' } else { 'Gray' }
        $op = if ($r.Operation.Length -gt 44) { $r.Operation.Substring(0, 43) + '~' } else { $r.Operation }
        Write-Host ("{0,-44} {1,6} {2,7} {3,7} {4,7} {5,6} {6,6}" -f $op, $r.Calls, $r.P50Ms, $r.P95Ms, $r.MaxMs, $r.Errors, $r.Throttling) -ForegroundColor $col
    }
    Write-Host ""
    Export-Report -Data $data -DefaultFileName "AwsCallDiagnostics"
}

function Show-OtherReports-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $menuOptions = @("Pending OS Upgrade", "DB All Details", "DB Versions (Compact)", "Recommendation list", "CloudWatch Alarms (RDS)", "Storage Health", "Snapshot Retention Audit", "BG patching analysis", "Minor upgrade sheet", "AWS Call Diagnostics", "Back")
        $r = Resolve-MenuResult -Result (Show-Menu -Title "Other Reports" -Options $menuOptions) -Count $menuOptions.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { Get-CachedRDSInstances -Force | Out-Null; continue }
        if ($r.Action -ne 'Selected') { return }
        switch ($r.Index) {
            0 { Show-PendingMaintenance }
            1 { Show-DBAllDetails }
            2 { Show-DBVersionsCompact }
            3 { Show-RDSRecommendations }
            4 { Show-CloudWatchAlarms }
            5 { Show-StorageHealth }
            6 { Show-SnapshotRetentionAudit }
            7 { Show-PatchingAnalysis }
            8 { Show-MinorUpgradeSheet }
            9 { Show-AwsCallDiagnostics }
        }
    }
}

function global:Get-InstanceUpgradeAvailability {
    <#
    .DESCRIPTION
    Checks ValidUpgradeTarget for the given engine/version via cached Get-EngineVersionInfo and returns
    the highest available minor and major engine versions (sorted numerically via Get-SortedEngineVersions).
    Never throws: on API error returns Checked = $false with an error summary.
    #>
    param(
        [string]$Engine,
        [string]$EngineVersion
    )
    $out = [PSCustomObject]@{
        Checked      = $false
        HighestMinor = $null
        MinorCount   = 0
        HighestMajor = $null
        MajorCount   = 0
        MinorDisplay = 'N/A'
        MajorDisplay = 'N/A'
        Error        = $null
    }
    if ([string]::IsNullOrWhiteSpace($Engine) -or [string]::IsNullOrWhiteSpace($EngineVersion)) { return $out }
    try {
        $info = Get-EngineVersionInfo -Engine $Engine -EngineVersion $EngineVersion
        $targets = if ($info -and $info.ValidUpgradeTarget) {
            @($info.ValidUpgradeTarget | Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.EngineVersion) -and ([string]$_.EngineVersion -ne $EngineVersion) })
        } else { @() }
        $minors = @($targets | Where-Object { -not ($_.IsMajorVersionUpgrade -eq $true -or "$($_.IsMajorVersionUpgrade)" -eq 'True') } | Get-SortedEngineVersions)
        $majors = @($targets | Where-Object { ($_.IsMajorVersionUpgrade -eq $true -or "$($_.IsMajorVersionUpgrade)" -eq 'True') } | Get-SortedEngineVersions)

        $out.Checked = $true
        $out.MinorCount = $minors.Count
        $out.MajorCount = $majors.Count
        if ($minors.Count -gt 0) {
            $out.HighestMinor = [string]$minors[$minors.Count - 1].EngineVersion
            $out.MinorDisplay = "YES -> $($out.HighestMinor) ($($minors.Count) available)"
        } else {
            $out.MinorDisplay = 'No (latest minor)'
        }
        if ($majors.Count -gt 0) {
            $out.HighestMajor = [string]$majors[$majors.Count - 1].EngineVersion
            $out.MajorDisplay = "YES -> $($out.HighestMajor) ($($majors.Count) available)"
        } else {
            $out.MajorDisplay = 'No'
        }
    } catch {
        $kind = Get-AwsErrorKind $_
        $out.Error = $kind
        $out.MinorDisplay = "Unavailable ($kind)"
        $out.MajorDisplay = "Unavailable ($kind)"
    }
    return $out
}

function global:Get-InstancePendingMaintenanceSummary {
    <#
    .DESCRIPTION
    Queries describe-pending-maintenance-actions for the given resource ARN(s) (DB instance and optional
    Aurora cluster) and separates OS updates (system-update) from other pending maintenance actions.
    Never throws: on API error returns Checked = $false.
    #>
    param([string[]]$ResourceArns)
    $out = [PSCustomObject]@{
        Checked         = $false
        HasOSUpdate     = $false
        OSUpdateDisplay = 'N/A'
        OtherActions    = @()
        AllDisplay      = 'None'
        Error           = $null
    }
    $arns = @($ResourceArns | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    if ($arns.Count -eq 0) { return $out }

    $osParts = New-Object System.Collections.Generic.List[string]
    $otherParts = New-Object System.Collections.Generic.List[string]
    $anyOk = $false
    $lastErr = $null

    foreach ($arn in $arns) {
        try {
            $data = Invoke-AwsJson -Arguments @('rds', 'describe-pending-maintenance-actions', '--resource-identifier', $arn, '--profile', $global:AWSProfile)
            $anyOk = $true
            if (-not $data -or -not $data.PendingMaintenanceActions) { continue }
            foreach ($p in @($data.PendingMaintenanceActions)) {
                if (-not $p -or -not $p.PendingMaintenanceActionDetails) { continue }
                foreach ($d in @($p.PendingMaintenanceActionDetails)) {
                    if (-not $d) { continue }
                    $act = [string]$d.Action
                    $desc = [string]$d.Description
                    $meta = @()
                    if ($d.OptInStatus) { $meta += "opt-in: $($d.OptInStatus)" }
                    if ($d.AutoAppliedAfterDate) { $meta += "auto: $($d.AutoAppliedAfterDate)" }
                    if ($d.ForcedApplyDate) { $meta += "forced: $($d.ForcedApplyDate)" }
                    if ($d.CurrentApplyDate) { $meta += "scheduled: $($d.CurrentApplyDate)" }
                    $suffix = if ($meta.Count -gt 0) { " [$($meta -join ', ')]" } else { '' }
                    if ($act -eq 'system-update') {
                        $label = if ($desc) { "$desc$suffix" } else { "OS update available$suffix" }
                        $osParts.Add($label)
                    } else {
                        $label = if ($desc) { "${act}: ${desc}${suffix}" } else { "${act}${suffix}" }
                        $otherParts.Add($label)
                    }
                }
            }
        } catch {
            $lastErr = Get-AwsErrorKind $_
        }
    }

    if (-not $anyOk) {
        $out.Error = $lastErr
        $out.OSUpdateDisplay = "Unavailable ($lastErr)"
        $out.AllDisplay = "Unavailable ($lastErr)"
        return $out
    }

    $out.Checked = $true
    $out.HasOSUpdate = ($osParts.Count -gt 0)
    $out.OSUpdateDisplay = if ($osParts.Count -gt 0) { "YES - $($osParts -join '; ')" } else { 'No (up to date)' }
    $out.OtherActions = @($otherParts.ToArray())
    $all = @()
    if ($osParts.Count -gt 0) { $all += "OS Update: $($osParts -join '; ')" }
    if ($otherParts.Count -gt 0) { $all += ($otherParts -join '; ') }
    $out.AllDisplay = if ($all.Count -gt 0) { $all -join ' | ' } else { 'None' }
    return $out
}

