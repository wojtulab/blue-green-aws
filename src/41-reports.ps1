# --- REPORTS FUNCTIONS ---

function global:ConvertTo-ReportDateTime {
    <#
    .DESCRIPTION
    Parses an AWS timestamp (string on PS 5.1, DateTime on PS 7) into a UTC DateTime.
    Returns $null for a missing/unparseable value (e.g. a snapshot that is still being created).
    #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    $s = "$Value".Trim()
    if (-not $s) { return $null }
    $dto = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([DateTimeOffset]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dto)) { return $dto.UtcDateTime }
    return $null
}

function global:Get-ReportsActiveInstance {
    <#
    .DESCRIPTION
    Fresh object of the active instance (Get-CurrentInstanceObject) instead of the stale
    $global:SelectedInstance snapshot. Prints why and returns $null when there is none.
    #>
    if (-not $global:SelectedInstance) {
        Write-Host "No active instance selected. Please select an instance first." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return $null
    }
    $id = [string]$global:SelectedInstance.DBInstanceIdentifier
    $inst = Get-CurrentInstanceObject -InstanceId $id
    if (-not $inst) {
        Write-Host "Instance '$id' was not found in the current profile/region (deleted, renamed or the list could not be read)." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return $null
    }
    return $inst
}

function Show-Instance-Details {
    $Instance = Get-ReportsActiveInstance
    if (-not $Instance) { return }
    Show-Header
    Write-Host "INSTANCE DETAILS: $($Instance.DBInstanceIdentifier)" -ForegroundColor Yellow
    Write-Host "------------------------------------------"

    $endpoint = if ($Instance.Endpoint -and $Instance.Endpoint.Address) { "$($Instance.Endpoint.Address):$($Instance.Endpoint.Port)" } else { "N/A" }
    Write-Host "Endpoint:        $endpoint" -ForegroundColor White
    Write-Host "Engine:          $($Instance.Engine) ($($Instance.EngineVersion))" -ForegroundColor White
    Write-Host "Class:           $($Instance.DBInstanceClass)" -ForegroundColor White
    if ($Instance.DBClusterIdentifier) {
        Write-Host "Aurora cluster:  $($Instance.DBClusterIdentifier)" -ForegroundColor White
    }
    $pgPending = $false
    $pgParts = New-Object System.Collections.Generic.List[string]
    foreach ($pg in @($Instance.DBParameterGroups)) {
        if (-not $pg) { continue }
        $st = if ($pg.PSObject.Properties['ParameterApplyStatus'] -and $pg.ParameterApplyStatus) { [string]$pg.ParameterApplyStatus } else { '' }
        if ($st -and $st -ne 'in-sync') { $pgPending = $true }
        $pgParts.Add($(if ($st) { "$($pg.DBParameterGroupName) ($st)" } else { "$($pg.DBParameterGroupName)" }))
    }
    $pgs = if ($pgParts.Count -gt 0) { $pgParts -join ", " } else { "None" }
    Write-Host "Param Groups:    $pgs" -ForegroundColor $(if ($pgPending) { 'Yellow' } else { 'White' })
    $statusColor = if ([string]$Instance.DBInstanceStatus -eq 'available') { 'Green' } elseif ([string]$Instance.DBInstanceStatus -eq 'stopped') { 'Yellow' } else { 'Cyan' }
    Write-Host "Status:          $($Instance.DBInstanceStatus)" -ForegroundColor $statusColor

    # Patching & Upgrades (OS update / pending maintenance + highest minor/major upgrade)
    $maintArns = @()
    if ($Instance.PSObject.Properties['DBInstanceArn'] -and $Instance.DBInstanceArn) { $maintArns += [string]$Instance.DBInstanceArn }
    if ($Instance.DBClusterIdentifier -and [string]$Instance.DBInstanceArn -match '^(arn:[^:]+:rds:[^:]+:\d+):db:') {
        $maintArns += "$($Matches[1]):cluster:$($Instance.DBClusterIdentifier)"
    }
    $maint = Get-InstancePendingMaintenanceSummary -ResourceArns $maintArns
    $upg = Get-InstanceUpgradeAvailability -Engine ([string]$Instance.Engine) -EngineVersion ([string]$Instance.EngineVersion)

    $osColor = if (-not $maint.Checked) { 'DarkGray' } elseif ($maint.HasOSUpdate) { 'Yellow' } else { 'Green' }
    Write-Host "Pending OS Upd:  $($maint.OSUpdateDisplay)" -ForegroundColor $osColor
    if ($maint.OtherActions.Count -gt 0) {
        Write-Host "Other Maint.:    $($maint.OtherActions -join '; ')" -ForegroundColor Yellow
    }
    $minorColor = if (-not $upg.Checked) { 'DarkGray' } elseif ($upg.HighestMinor) { 'Yellow' } else { 'Green' }
    Write-Host "Minor Update:    $($upg.MinorDisplay)" -ForegroundColor $minorColor
    $majorColor = if (-not $upg.Checked) { 'DarkGray' } elseif ($upg.HighestMajor) { 'Cyan' } else { 'Gray' }
    Write-Host "Major Update:    $($upg.MajorDisplay)" -ForegroundColor $majorColor

    # Pending modified values (e.g. pending reboot / class / version change)
    $pendingMods = @()
    if ($Instance.PSObject.Properties['PendingModifiedValues'] -and $Instance.PendingModifiedValues) {
        foreach ($prop in $Instance.PendingModifiedValues.PSObject.Properties) {
            if ($null -ne $prop.Value -and -not [string]::IsNullOrWhiteSpace("$($prop.Value)")) {
                $pendingMods += "$($prop.Name)=$($prop.Value)"
            }
        }
    }
    $pendingModsDisplay = if ($pendingMods.Count -gt 0) { $pendingMods -join ', ' } else { 'None' }
    if ($pendingMods.Count -gt 0) {
        Write-Host "Pending Changes: $pendingModsDisplay" -ForegroundColor Yellow
    }

    # Network, HA, Storage & Protection (all from $Instance - zero extra AWS calls)
    $azDisplay = if ($Instance.MultiAZ -eq $true) {
        $sec = if ($Instance.PSObject.Properties['SecondaryAvailabilityZone'] -and $Instance.SecondaryAvailabilityZone) { " / $($Instance.SecondaryAvailabilityZone)" } else { '' }
        "Multi-AZ ($($Instance.AvailabilityZone)$sec)"
    } elseif ($Instance.AvailabilityZone) { "Single-AZ ($($Instance.AvailabilityZone))" } else { 'N/A' }
    $vpcDisplay = if ($Instance.PSObject.Properties['DBSubnetGroup'] -and $Instance.DBSubnetGroup) {
        "$($Instance.DBSubnetGroup.VpcId) / $($Instance.DBSubnetGroup.DBSubnetGroupName)"
    } else { 'N/A' }

    $storParts = @()
    if ($Instance.StorageType) { $storParts += [string]$Instance.StorageType }
    if ($Instance.AllocatedStorage) {
        $maxStr = if ($Instance.PSObject.Properties['MaxAllocatedStorage'] -and $Instance.MaxAllocatedStorage) { " (max $($Instance.MaxAllocatedStorage) GiB)" } else { '' }
        $storParts += "$($Instance.AllocatedStorage) GiB$maxStr"
    }
    if ($Instance.PSObject.Properties['Iops'] -and $Instance.Iops) { $storParts += "$($Instance.Iops) IOPS" }
    if ($Instance.PSObject.Properties['StorageThroughput'] -and $Instance.StorageThroughput) { $storParts += "$($Instance.StorageThroughput) MiB/s" }
    if ($Instance.StorageEncrypted -eq $true) { $storParts += 'Encrypted' }
    $storageDisplay = if ($storParts.Count -gt 0) { $storParts -join ', ' } else { 'N/A' }
    $storOpt = if ($Instance.PSObject.Properties['IsStorageConfigUpgradeAvailable'] -and $Instance.IsStorageConfigUpgradeAvailable -eq $true) { 'Available' } else { 'No' }

    $delProt = if ($Instance.DeletionProtection -eq $true) { 'ON' } else { 'OFF' }
    $backupRet = if ($null -ne $Instance.BackupRetentionPeriod) { "$($Instance.BackupRetentionPeriod)d" } else { 'N/A' }
    $maintWin = if ($Instance.PreferredMaintenanceWindow) { [string]$Instance.PreferredMaintenanceWindow } else { 'N/A' }
    $autoMinor = if ($Instance.AutoMinorVersionUpgrade -eq $true) { 'ON' } else { 'OFF' }
    $caCert = if ($Instance.PSObject.Properties['CACertificateIdentifier'] -and $Instance.CACertificateIdentifier) { [string]$Instance.CACertificateIdentifier } else { 'N/A' }

    Write-Host "HA / AZ:         $azDisplay" -ForegroundColor White
    Write-Host "VPC / Subnet:    $vpcDisplay" -ForegroundColor White
    Write-Host "Storage:         $storageDisplay" -ForegroundColor White
    if ($storOpt -eq 'Available') { Write-Host "Storage Optim.:  Available" -ForegroundColor Yellow }
    Write-Host "Deletion Prot.:  $delProt" -ForegroundColor $(if ($delProt -eq 'ON') { 'Green' } else { 'Yellow' })
    Write-Host "Backup / Maint:  Retention $backupRet | Window: $maintWin | AutoMinor: $autoMinor" -ForegroundColor Gray
    Write-Host "CA Certificate:  $caCert" -ForegroundColor Gray

    # Read Replicas (both directions)
    $ownedReplicas = @()
    if ($Instance.PSObject.Properties['ReadReplicaDBInstanceIdentifiers'] -and $Instance.ReadReplicaDBInstanceIdentifiers) {
        $ownedReplicas += @($Instance.ReadReplicaDBInstanceIdentifiers | Where-Object { $_ } | ForEach-Object { [string]$_ })
    }
    if ($Instance.PSObject.Properties['ReadReplicaDBClusterIdentifiers'] -and $Instance.ReadReplicaDBClusterIdentifiers) {
        $ownedReplicas += @($Instance.ReadReplicaDBClusterIdentifiers | Where-Object { $_ } | ForEach-Object { [string]$_ })
    }
    $ownedReplicasDisplay = if ($ownedReplicas.Count -gt 0) { $ownedReplicas -join ', ' } else { 'None' }
    if ($ownedReplicas.Count -gt 0) {
        Write-Host "Read Replicas:   $ownedReplicasDisplay" -ForegroundColor Yellow
    }

    $replicaLagDisplay = "N/A (Not a Read Replica)"
    if ($Instance.ReadReplicaSourceDBInstanceIdentifier) {
        Write-Host "Read Replica of: $($Instance.ReadReplicaSourceDBInstanceIdentifier)" -ForegroundColor Cyan
        $lagSec = Get-ReplicaLagSeconds -InstanceId $Instance.DBInstanceIdentifier -LookbackMinutes 10
        $replicaLagDisplay = if ($null -ne $lagSec) { "$([math]::Round([double]$lagSec, 1)) s" } else { "No Data (CloudWatch)" }
        Write-Host "Replica Lag:     $replicaLagDisplay" -ForegroundColor Cyan
    } else {
        Write-Host "Replica Lag:     $replicaLagDisplay" -ForegroundColor Gray
    }
    Write-Host "------------------------------------------"

    $exportObj = [PSCustomObject][ordered]@{
        DBInstanceIdentifier = $Instance.DBInstanceIdentifier
        Endpoint             = $endpoint
        Engine               = "$($Instance.Engine) ($($Instance.EngineVersion))"
        Class                = $Instance.DBInstanceClass
        Cluster              = $Instance.DBClusterIdentifier
        ParameterGroups      = $pgs
        Status               = $Instance.DBInstanceStatus
        PendingOSUpdate      = $maint.OSUpdateDisplay
        PendingMaintenance   = $maint.AllDisplay
        MinorUpdateAvailable = $upg.MinorDisplay
        HighestMinorVersion  = $(if ($upg.HighestMinor) { $upg.HighestMinor } else { '' })
        MajorUpdateAvailable = $upg.MajorDisplay
        HighestMajorVersion  = $(if ($upg.HighestMajor) { $upg.HighestMajor } else { '' })
        PendingChanges       = $pendingModsDisplay
        HA_AZ                = $azDisplay
        VPC_Subnet           = $vpcDisplay
        Storage              = $storageDisplay
        StorageOptimization  = $storOpt
        DeletionProtection   = $delProt
        BackupRetention      = $backupRet
        MaintenanceWindow    = $maintWin
        AutoMinorUpgrade     = $autoMinor
        CACertificate        = $caCert
        ReadReplicas         = $ownedReplicasDisplay
        ReplicaLag           = $replicaLagDisplay
    }
    Export-Report -Data @($exportObj) -DefaultFileName "InstanceDetails-$($Instance.DBInstanceIdentifier)"
}

function global:ConvertTo-ReportSnapshotRows {
    <#
    .DESCRIPTION
    Flat, sortable rows for instance or cluster snapshots. A snapshot that is still being created has
    no SnapshotCreateTime: it is sorted as the newest and shown as '(in progress, N%)'.
    -Days > 0 keeps snapshots of the last N days (in-progress ones always), -First N keeps the newest N.
    #>
    param([array]$Snapshots, [switch]$Cluster, [int]$Days = 0, [int]$First = 0, [datetime]$NowUtc = (Get-Date).ToUniversalTime())
    $rows = foreach ($s in @($Snapshots)) {
        if ($null -eq $s) { continue }
        $created = ConvertTo-ReportDateTime $s.SnapshotCreateTime
        if ($Days -gt 0 -and $created -and $created -lt $NowUtc.AddDays(-$Days)) { continue }
        $createdText = if ($created) { $created.ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else {
            $pct = if ($null -ne $s.PercentProgress) { ", $($s.PercentProgress)%" } else { '' }
            "(in progress$pct)"
        }
        [PSCustomObject]@{
            Identifier = $(if ($Cluster) { $s.DBClusterSnapshotIdentifier } else { $s.DBSnapshotIdentifier })
            Type       = $s.SnapshotType
            Status     = $s.Status
            CreateTime = $createdText
            SizeGB     = $s.AllocatedStorage
            SortKey    = $(if ($created) { $created } else { [datetime]::MaxValue })
        }
    }
    $sorted = @($rows | Sort-Object -Property SortKey -Descending)
    if ($First -gt 0) { $sorted = @($sorted | Select-Object -First $First) }
    return @($sorted | Select-Object -Property Identifier, Type, Status, CreateTime, SizeGB)
}

function global:Show-ReportSnapshotList {
    # Shared body of Show-RecentSnapshots (-First 5) and Show-Last30DaysSnapshots (-Days 30).
    param([int]$Days = 0, [int]$First = 0, [string]$FileTag = 'Snapshots')
    $inst = Get-ReportsActiveInstance
    if (-not $inst) { return }
    Show-Header
    $id = $inst.DBInstanceIdentifier
    $target = Resolve-SnapshotTarget -Instance $inst
    $what = if ($Days -gt 0) { "from the last $Days days" } else { "(last $First)" }
    Write-Host "Fetching snapshots $what for $id ($($target.Label))..." -ForegroundColor Green
    try {
        if ($target.IsAurora) {
            $data = Invoke-AwsJson -Arguments @("rds", "describe-db-cluster-snapshots", "--db-cluster-identifier", $target.TargetId, "--profile", $global:AWSProfile)
            $rows = @(ConvertTo-ReportSnapshotRows -Snapshots @($data.DBClusterSnapshots) -Cluster -Days $Days -First $First)
        } else {
            $data = Invoke-AwsJson -Arguments @("rds", "describe-db-snapshots", "--db-instance-identifier", $target.TargetId, "--profile", $global:AWSProfile)
            $rows = @(ConvertTo-ReportSnapshotRows -Snapshots @($data.DBSnapshots) -Days $Days -First $First)
        }
    } catch {
        Write-Host "Error fetching snapshots ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $rows = @($rows)
    if ($rows.Count -eq 0) {
        Write-Host "No snapshots found $what." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    Write-Host "SNAPSHOTS $($what.ToUpper()) FOR $($target.TargetId):" -ForegroundColor Yellow
    Write-Host ('-' * 100)
    Write-Host ("{0,-45} {1,-10} {2,-12} {3,-22} {4,8}" -f "Identifier", "Type", "Status", "Create Time", "Size(GB)")
    Write-Host ('-' * 100) -ForegroundColor Gray
    foreach ($r in $rows) {
        $color = if ($r.Status -eq 'available') { 'White' } else { 'Yellow' }
        Write-Host ("{0,-45} {1,-10} {2,-12} {3,-22} {4,8}" -f $r.Identifier, $r.Type, $r.Status, $r.CreateTime, $r.SizeGB) -ForegroundColor $color
    }
    Write-Host ('-' * 100)
    Export-Report -Data $rows -DefaultFileName "$FileTag-$id"
}

function Show-RecentSnapshots {
    Show-ReportSnapshotList -First 5 -FileTag 'Snapshots'
}

function Show-Last30DaysSnapshots {
    Show-ReportSnapshotList -Days 30 -FileTag 'Snapshots-30Days'
}

function Show-BGReplicaLag {
    $inst = Get-ReportsActiveInstance
    if (-not $inst) { return }
    Show-Header
    $id = $inst.DBInstanceIdentifier
    # Aurora Blue/Green deployments use CLUSTER ARNs as Source/Target
    $isAurora = (-not [string]::IsNullOrEmpty($inst.DBClusterIdentifier)) -and ($inst.Engine -like 'aurora*')
    $myType = if ($isAurora) { 'cluster' } else { 'db' }
    $myId = if ($isAurora) { [string]$inst.DBClusterIdentifier } else { [string]$id }
    Write-Host "Fetching Blue/Green replica lag for $myType '$myId'..." -ForegroundColor Green

    $bgs = Get-BlueGreenDeployments -Force
    if ($null -eq $bgs) {
        Write-Host "Could not read the Blue/Green deployments (see the error above)." -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $matched = @(foreach ($bg in @($bgs)) {
        if (-not $bg) { continue }
        $s = Get-RdsArnInfo -Arn ([string]$bg.Source)
        $t = Get-RdsArnInfo -Arn ([string]$bg.Target)
        if ($s.Type -eq $myType -and $s.Id -eq $myId) { [PSCustomObject]@{ BG = $bg; Role = 'Blue (source)' } }
        elseif ($t.Type -eq $myType -and $t.Id -eq $myId) { [PSCustomObject]@{ BG = $bg; Role = 'Green (target)' } }
    })
    if ($matched.Count -eq 0) {
        Write-Host "'$myId' is not part of any Blue/Green deployment." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $finished = @('SWITCHOVER_COMPLETED', 'DELETING', 'PROVISIONING_FAILED', 'SWITCHOVER_FAILED', 'INVALID_CONFIGURATION')
    $pick = @($matched | Where-Object { $finished -notcontains [string]$_.BG.Status }) + @($matched) | Select-Object -First 1
    $foundBG = $pick.BG

    # W-7 / R3: the same metric choice as the switchover gate (Get-BGLagMetric); the measurement time is shown (DBO-7)
    $green = Get-RdsArnInfo -Arn ([string]$foundBG.Target)
    $engine = ''
    if ($green.Id) { try { $gd = Get-BGSwResourceDetails -Id $green.Id -Type $green.Type; if ($gd) { $engine = [string]$gd.Engine } } catch { $engine = '' } }
    $lm = Get-BGLagMetric -Type $green.Type -Engine $engine -Id $green.Id
    $metric = if ($lm.Known) { $lm.Name } else { 'no verified metric for this engine' }
    $lagInfo = if ($lm.Known) { Get-ReplicaLagSeconds -InstanceId $lm.Id -MetricName $lm.Name -DimensionName $lm.Dimension -LookbackMinutes 10 -Detailed } else { $null }
    $greenId = if ($green.Id) { $green.Id } else { 'Unknown' }
    if ($lagInfo -and $null -ne $lagInfo.Value) {
        $lagText = "$([math]::Round([double]$lagInfo.Value, 1)) seconds (measured $($lagInfo.Timestamp.ToString('yyyy-MM-dd HH:mm:ss')) UTC, $($lagInfo.AgeSeconds) s ago)"
    } elseif ($lagInfo -and $lagInfo.Error) {
        $lagText = "CloudWatch error: $($lagInfo.Error)"
    } else {
        $lagText = 'No Data'
    }

    Write-Host "BG Deployment:  $($foundBG.BlueGreenDeploymentName) [$($foundBG.Status)]" -ForegroundColor White
    Write-Host "This resource:  $myId ($($pick.Role))" -ForegroundColor White
    Write-Host "Green:          $greenId ($(if ($green.Type) { $green.Type } else { '?' }))" -ForegroundColor White
    Write-Host "Replica Lag:    $lagText (CloudWatch $metric, last 10 min)" -ForegroundColor Cyan
    $lagVal = if ($lagInfo -and $null -ne $lagInfo.Value) { [math]::Round([double]$lagInfo.Value, 1) } else { $null }
    if ($null -eq $lagVal -and $green.Type -eq 'cluster') {
        Write-Host "                (AuroraBinlogReplicaLag is published for Aurora MySQL only.)" -ForegroundColor DarkGray
    }
    Write-Host "-------------------------------------------------------------------"

    $exportObj = [PSCustomObject]@{
        BGDeployment      = $foundBG.BlueGreenDeploymentName
        Status            = $foundBG.Status
        Source            = $foundBG.Source
        Green             = $greenId
        Metric            = $metric
        ReplicaLagSeconds = $lagVal
    }
    Export-Report -Data @($exportObj) -DefaultFileName "ReplicaLag-$id"
}

# --- DATABASE LOG VIEWER ---

$script:DbLogMaxSearchResults = 500

function global:Get-DbLogFullLines {
    <#
    .DESCRIPTION
    Downloads the WHOLE log file (download-db-log-file-portion --starting-token 0 --output text: the CLI
    pages through the file). Returns the lines as string[]. Throws on API errors.
    #>
    param([Parameter(Mandatory = $true)][string]$InstanceId, [Parameter(Mandatory = $true)][string]$LogFileName)
    $out = @(Invoke-AWS-WithRetry -Arguments @("rds", "download-db-log-file-portion", "--db-instance-identifier", $InstanceId,
            "--log-file-name", $LogFileName, "--starting-token", "0", "--output", "text", "--profile", $global:AWSProfile))
    # text output of an empty file is the literal 'None'
    if ($out.Count -eq 1 -and "$($out[0])".Trim() -eq 'None') { $out = @() }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($l in $out) { if ($null -ne $l) { $lines.Add(([string]$l).TrimEnd("`r")) } }
    # the CLI ends the text output with a newline -> drop trailing empty lines
    while ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }
    return $lines.ToArray()
}

function global:Find-DbLogMatches {
    <#
    .DESCRIPTION
    Searches log lines for a substring (default, case-insensitive) or a regex (-Regex).
    Returns @{ Matches = rows (LineNumber, Line) up to -MaxResults; Total; Truncated; Error }.
    An invalid regex returns Error (no exception).
    #>
    param([string[]]$Lines, [string]$Pattern, [switch]$Regex, [switch]$CaseSensitive, [int]$MaxResults = 500)
    $res = [PSCustomObject]@{ Matches = @(); Total = 0; Truncated = $false; Error = $null }
    if ([string]::IsNullOrEmpty($Pattern)) { $res.Error = 'Empty search pattern.'; return $res }
    $rx = $null
    if ($Regex) {
        $opts = [System.Text.RegularExpressions.RegexOptions]::None
        if (-not $CaseSensitive) { $opts = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase }
        try { $rx = New-Object System.Text.RegularExpressions.Regex($Pattern, $opts, [TimeSpan]::FromSeconds(2)) }
        catch {
            $ex = $_.Exception
            if ($ex.InnerException) { $ex = $ex.InnerException }
            $res.Error = "Invalid regular expression: $($ex.Message)"
            return $res
        }
    }
    $cmp = if ($CaseSensitive) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    $found = New-Object System.Collections.Generic.List[object]
    $total = 0
    for ($i = 0; $i -lt @($Lines).Count; $i++) {
        $line = [string]$Lines[$i]
        $hit = $false
        if ($rx) {
            try { $hit = $rx.IsMatch($line) } catch { $hit = $false }   # match timeout on a pathological line
        } else {
            $hit = $line.IndexOf($Pattern, $cmp) -ge 0
        }
        if ($hit) {
            $total++
            if ($found.Count -lt $MaxResults) { $found.Add([PSCustomObject]@{ LineNumber = $i + 1; Line = $line }) }
        }
    }
    $res.Matches = $found.ToArray()
    $res.Total = $total
    $res.Truncated = ($total -gt $found.Count)
    return $res
}

function global:Get-DbLogFollowStep {
    <#
    .DESCRIPTION
    Pure step of the follow mode: takes one download-db-log-file-portion response (LogFileData, Marker,
    AdditionalDataPending), the previous marker and the incomplete last line of the previous portion
    (-Carry). Returns @{ Lines (complete new lines); Marker (next marker; previous one when the response
    has none); Pending; Carry (incomplete last line, printed when more data arrives) }.
    #>
    param($Portion, [string]$Marker, [string]$Carry = '')
    $data = ''
    if ($Portion -and $null -ne $Portion.LogFileData) { $data = [string]$Portion.LogFileData }
    $next = $Marker
    if ($Portion -and -not [string]::IsNullOrEmpty([string]$Portion.Marker)) { $next = [string]$Portion.Marker }
    $pending = $false
    if ($Portion -and $Portion.AdditionalDataPending) { $pending = ("$($Portion.AdditionalDataPending)" -eq 'True') }
    $text = ("$Carry$data") -replace "`r`n", "`n"
    $parts = $text.Split([char]10)
    $complete = @()
    if ($parts.Count -gt 1) { $complete = @($parts[0..($parts.Count - 2)]) }
    return [PSCustomObject]@{
        Lines   = [string[]]$complete
        Marker  = $next
        Pending = $pending
        Carry   = [string]$parts[$parts.Count - 1]
    }
}

function global:Read-DbLogLineCount {
    # Asks for N (1..100000, default 20). Returns the number or $null when invalid.
    $raw = "$(Read-Host 'Number of last lines to show (1-100000, default: 20)')".Trim()
    if (-not $raw) { return 20 }
    $n = 0
    if ([int]::TryParse($raw, [ref]$n) -and $n -ge 1 -and $n -le 100000) { return $n }
    Write-Host "Invalid number '$raw' - enter a whole number between 1 and 100000." -ForegroundColor Yellow
    return $null
}

function global:Show-DbLogTail {
    param([string]$InstanceId, [string]$LogFileName)
    $n = Read-DbLogLineCount
    if ($null -eq $n) { Read-Host "Press Enter to continue..." | Out-Null; return }
    Write-Host "Downloading log '$LogFileName'..." -ForegroundColor Green
    try {
        $lines = @(Get-DbLogFullLines -InstanceId $InstanceId -LogFileName $LogFileName)
    } catch {
        Write-Host "Failed to download log ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }
    if (@($lines).Count -eq 0) {
        Write-Host "Log file is empty." -ForegroundColor Yellow
    } else {
        $start = [math]::Max(0, $lines.Count - $n)
        Write-Host "`n--- LAST $($lines.Count - $start) OF $($lines.Count) LINES OF $LogFileName ---" -ForegroundColor Cyan
        for ($i = $start; $i -lt $lines.Count; $i++) { Write-Host $lines[$i] }
        Write-Host "--- END OF LOG PREVIEW ---`n" -ForegroundColor Cyan
    }
    Read-Host "Press Enter to continue..." | Out-Null
}

function global:Save-DbLogFile {
    # Downloads the full log into the reports folder (UTF-8). Returns the written path or $null.
    param([string]$InstanceId, [string]$LogFileName, [switch]$NoPause)
    Write-Host "Downloading the full log '$LogFileName'..." -ForegroundColor Green
    $path = $null
    try {
        $lines = @(Get-DbLogFullLines -InstanceId $InstanceId -LogFileName $LogFileName)
        $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
        $name = Get-ExportSafeFileName -Name "$($InstanceId)_$($LogFileName)_$stamp"
        $target = Join-Path (Get-ExportReportsDirectory) "$name.log"
        $text = if (@($lines).Count -gt 0) { ($lines -join [Environment]::NewLine) + [Environment]::NewLine } else { '' }
        $path = Write-ExportTextFile -Path $target -Text $text
        Write-Host "Saved $(@($lines).Count) line(s) to $path" -ForegroundColor Green
    } catch {
        Write-Host "Failed to download/save log ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
    }
    if (-not $NoPause) { Read-Host "Press Enter to continue..." | Out-Null }
    return $path
}

function global:Search-DbLog {
    param([string]$InstanceId, [string]$LogFileName)
    $pattern = Read-Host "Search for (empty = cancel)"
    if ([string]::IsNullOrEmpty($pattern)) { return }
    $mode = "$(Read-Host 'Match as [S]ubstring (default) or [R]egex? (case-insensitive)')".Trim()
    $useRegex = ($mode -eq 'r' -or $mode -eq 'R')
    if ($useRegex) {
        $probe = Find-DbLogMatches -Lines @() -Pattern $pattern -Regex
        if ($probe.Error) {
            Write-Host $probe.Error -ForegroundColor Red
            Read-Host "Press Enter to continue..." | Out-Null
            return
        }
    }
    Write-Host "Downloading log '$LogFileName'..." -ForegroundColor Green
    try {
        $lines = @(Get-DbLogFullLines -InstanceId $InstanceId -LogFileName $LogFileName)
    } catch {
        Write-Host "Failed to download log ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }
    $res = Find-DbLogMatches -Lines $lines -Pattern $pattern -Regex:$useRegex -MaxResults $script:DbLogMaxSearchResults
    if ($res.Error) { Write-Host $res.Error -ForegroundColor Red; Read-Host "Press Enter to continue..." | Out-Null; return }
    $kind = if ($useRegex) { 'regex' } else { 'substring' }
    if ($res.Total -eq 0) {
        Write-Host "No lines match $kind '$pattern' ($(@($lines).Count) lines searched)." -ForegroundColor Yellow
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }
    Write-Host "`n--- $($res.Total) LINE(S) MATCH $($kind.ToUpper()) '$pattern' IN $LogFileName ---" -ForegroundColor Cyan
    foreach ($m in $res.Matches) { Write-Host ("{0,7}: {1}" -f $m.LineNumber, $m.Line) }
    if ($res.Truncated) {
        Write-Host "--- Showing the first $(@($res.Matches).Count) of $($res.Total) matches; download the full file to see everything. ---" -ForegroundColor Yellow
    } else {
        Write-Host "--- END OF MATCHES ---" -ForegroundColor Cyan
    }
    Export-Report -Data @($res.Matches) -DefaultFileName "LogSearch-$InstanceId"
}

function global:Wait-DbLogFollowKey {
    # Waits up to -Seconds; returns $true when ESC or Enter was pressed (stop following).
    param([int]$Seconds = 5)
    for ($i = 0; $i -lt ($Seconds * 10); $i++) {
        $has = $false
        try { $has = [Console]::KeyAvailable } catch { $has = $false }
        if ($has) {
            try {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq 'Escape' -or $k.Key -eq 'Enter') { return $true }
            } catch {
            # polling: no console or no key here - nothing to report, the loop goes on
            $null = $_
        }
        }
        if (($i % 20) -eq 0) { try { Invoke-BGWatcherTick | Out-Null } catch { Write-RdsIgnored $_ } }
        Start-Sleep -Milliseconds 100
    }
    return $false
}

function global:Watch-DbLog {
    <#
    .DESCRIPTION
    Follow mode: prints the last lines, then polls every -PollSeconds with
    download-db-log-file-portion --marker <last marker> and prints only new lines.
    ESC/Enter stops. -MaxPolls limits the polls (tests).
    #>
    param([string]$InstanceId, [string]$LogFileName, [int]$PollSeconds = 5, [int]$MaxPolls = 0, [int]$InitialLines = 20)
    $base = @("rds", "download-db-log-file-portion", "--db-instance-identifier", $InstanceId, "--log-file-name", $LogFileName)
    Write-Host "Following '$LogFileName' on $InstanceId - new lines every $PollSeconds s. Press ESC or Enter to stop." -ForegroundColor Cyan
    $marker = $null
    $carry = ''
    try {
        $p = Invoke-AwsJson -Arguments ($base + @("--number-of-lines", "$InitialLines", "--no-paginate", "--profile", $global:AWSProfile))
        $step = Get-DbLogFollowStep -Portion $p -Marker '' -Carry ''
        foreach ($l in $step.Lines) { Write-Host $l }
        $marker = $step.Marker
        $carry = $step.Carry
    } catch {
        Write-Host "Cannot read the log ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }
    if ([string]::IsNullOrEmpty($marker)) {
        Write-Host "The API returned no position marker - follow mode is not possible for this file." -ForegroundColor Yellow
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    $polls = 0
    $errors = 0
    $stopReason = 'stopped by user'
    while ($true) {
        if ($MaxPolls -gt 0 -and $polls -ge $MaxPolls) { $stopReason = 'poll limit reached'; break }
        if (Wait-DbLogFollowKey -Seconds $PollSeconds) { break }
        $polls++
        $burst = 0
        $fatal = $false
        do {
            $step = $null
            try {
                $p = Invoke-AwsJson -Arguments ($base + @("--marker", $marker, "--no-paginate", "--profile", $global:AWSProfile))
                $errors = 0
                $step = Get-DbLogFollowStep -Portion $p -Marker $marker -Carry $carry
                foreach ($l in $step.Lines) { Write-Host $l }
                $marker = $step.Marker
                $carry = $step.Carry
            } catch {
                $errors++
                $kind = Get-AwsErrorKind $_
                Write-Host "[poll failed ($kind): $($_.Exception.Message)]" -ForegroundColor Red
                if ($kind -eq 'NotFound') { $stopReason = 'log file no longer exists (rotated or deleted)'; $fatal = $true }
                elseif ($errors -ge 3) { $stopReason = 'three polls in a row failed'; $fatal = $true }
            }
            $burst++
        } while ($step -and $step.Pending -and $burst -lt 20)
        if ($fatal) { break }
    }
    if ($carry) { Write-Host $carry }
    Write-Host "--- Follow mode ended: $stopReason. ---" -ForegroundColor Cyan
    Read-Host "Press Enter to continue..." | Out-Null
}

function View-LogContent {
    <#
    .DESCRIPTION
    Per-log-file menu: tail, download the full file, search (substring/regex), follow.
    #>
    param (
        [string]$LogFileName,
        [string]$InstanceIdentifier,
        [double]$SizeBytes = -1
    )
    $sizeText = if ($SizeBytes -ge 0) { " ($([math]::Round($SizeBytes / 1024, 1)) KB)" } else { '' }
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $options = @(
            "Tail - show the last N lines",
            "Download the full file to the reports folder",
            "Search - substring or regex, with line numbers",
            "Follow - print new lines every 5 s (ESC/Enter stops)",
            "Back"
        )
        $r = Resolve-MenuResult -Result (Show-Menu -Title "Log: $LogFileName$sizeText on $InstanceIdentifier" -Options $options) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }
        Show-Header
        switch ($r.Index) {
            0 { Show-DbLogTail -InstanceId $InstanceIdentifier -LogFileName $LogFileName }
            1 { Save-DbLogFile -InstanceId $InstanceIdentifier -LogFileName $LogFileName | Out-Null }
            2 { Search-DbLog -InstanceId $InstanceIdentifier -LogFileName $LogFileName }
            3 { Watch-DbLog -InstanceId $InstanceIdentifier -LogFileName $LogFileName }
        }
    }
}

function Show-DatabaseLogs {
    $inst = Get-ReportsActiveInstance
    if (-not $inst) { return }
    $selectedID = [string]$inst.DBInstanceIdentifier
    $epoch = New-Object DateTime(1970, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)

    while ($true) {
        if ($global:RestartSessionSelection) { return }
        Show-Header
        Write-Host "Fetching log files of $selectedID..." -ForegroundColor Green
        try {
            $data = Invoke-AwsJson -Arguments @("rds", "describe-db-log-files", "--db-instance-identifier", $selectedID, "--profile", $global:AWSProfile)
        } catch {
            Write-Host "Error fetching logs ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        $logs = @(@($data.DescribeDBLogFiles) | Where-Object { $_ -and $_.LogFileName } |
                Sort-Object -Property @{ Expression = { [double]$_.LastWritten } } -Descending | Select-Object -First 50)
        if ($logs.Count -eq 0) {
            Write-Host "No log files found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }

        $options = @()
        $rows = @()
        foreach ($log in $logs) {
            $sizeKB = [math]::Round([double]$log.Size / 1024, 1)
            $date = $epoch.AddMilliseconds([double]$log.LastWritten).ToLocalTime()
            $options += ("{0,-45} | {1,10} KB | {2}" -f $log.LogFileName, $sizeKB, $date.ToString('yyyy-MM-dd HH:mm:ss'))
            $rows += [PSCustomObject]@{ LogFileName = $log.LogFileName; SizeKB = $sizeKB; LastWritten = $date.ToString('yyyy-MM-dd HH:mm:ss') }
        }
        $options += "Export List"
        $options += "Back"

        $r = Resolve-MenuResult -Result (Show-Menu -Title "Log files of $selectedID (newest $($logs.Count))" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }
        if ($r.Index -eq $options.Count - 2) {
            Export-Report -Data $rows -DefaultFileName "LogList-$selectedID"
            continue
        }
        $selectedLog = $logs[$r.Index]
        View-LogContent -LogFileName $selectedLog.LogFileName -InstanceIdentifier $selectedID -SizeBytes ([double]$selectedLog.Size)
    }
}

function Show-RDSEvents {
    $inst = Get-ReportsActiveInstance
    if (-not $inst) { return }
    $selectedID = [string]$inst.DBInstanceIdentifier
    Show-Header
    Write-Host "Fetching RDS Events for $selectedID (Last 24 Hours)..." -ForegroundColor Green
    
    try {
        $evArgs = @("rds", "describe-events", "--source-identifier", $selectedID, "--source-type", "db-instance", "--duration", "1440", "--output", "json", "--profile", $global:AWSProfile)
        $evOutput = Invoke-AWS-WithRetry -Arguments $evArgs
        $json = $evOutput -join ""
        if ([string]::IsNullOrWhiteSpace($json)) { 
            Write-Host "No events found." -ForegroundColor Yellow
        } else {
            $data = $json | ConvertFrom-Json
            if ($data.Events) {
                Write-Host ("{0,-25} {1,-30} {2}" -f "Time", "Source ID", "Message")
                Write-Host "---------------------------------------------------------------------------------------" -ForegroundColor Gray
                
                $exportData = [System.Collections.Generic.List[PSCustomObject]]::new()
                foreach ($ev in $data.Events) {
                    Write-Host ("{0,-25} {1,-30} {2}" -f $ev.Date, $ev.SourceIdentifier, $ev.Message)
                    
                    $categories = if ($ev.EventCategories) { $ev.EventCategories -join ", " } else { "" }
                    $exportData.Add([PSCustomObject]@{
                        Date = $ev.Date
                        SourceIdentifier = $ev.SourceIdentifier
                        Message = $ev.Message
                        EventCategories = $categories
                    })
                }
                Write-Host "---------------------------------------------------------------------------------------"
                
                Export-Report -Data $exportData -DefaultFileName "Events-$selectedID"
                return
            } else {
                Write-Host "No events found in the last 24 hours." -ForegroundColor Yellow
            }
        }
    } catch {
        Write-Host "Error fetching events: $_" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..."
}

function Get-PendingMaintenanceFlat {
    <#
    .DESCRIPTION
    Fetches describe-pending-maintenance-actions once and flattens it to one row per
    (resource, action-detail) pair. Shared by Show-PendingMaintenance, Update-OperatingSystem,
    and Apply-PendingMaintenance so they don't each re-fetch/re-parse the same account-wide call.
    #>
    $argsList = @("rds", "describe-pending-maintenance-actions", "--output", "json", "--profile", $global:AWSProfile)
    $output = Invoke-AWS-WithRetry -Arguments $argsList
    $json = $output -join ""
    if ([string]::IsNullOrWhiteSpace($json)) { return @() }

    $data = $json | ConvertFrom-Json
    if (!$data.PendingMaintenanceActions) { return @() }

    $flatList = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($p in $data.PendingMaintenanceActions) {
        if (!$p.PendingMaintenanceActionDetails) { continue }
        $id = Get-InstanceIdFromArn $p.ResourceIdentifier
        foreach ($d in $p.PendingMaintenanceActionDetails) {
            $flatList.Add([PSCustomObject]@{
                ResourceArn = $p.ResourceIdentifier
                InstanceID = $id
                Action = $d.Action
                Description = $d.Description
                Status = $(if ($d.CurrentApplyDate) { "Scheduled" } else { "Available" })
                AutoApplied = $d.AutoAppliedAfterDate
            })
        }
    }
    return $flatList
}

function Show-PendingMaintenance {
    Show-Header
    Write-Host "Fetching Pending Maintenance Actions..." -ForegroundColor Green

    try {
        $flatList = Get-PendingMaintenanceFlat
        if ($flatList.Count -eq 0) {
            Write-Host "No pending maintenance actions found." -ForegroundColor Yellow
        } else {
            Write-Host ("{0,-30} {1,-20} {2}" -f "Instance ID", "Action", "Description")
            Write-Host "---------------------------------------------------------------------------------------" -ForegroundColor Gray

            $exportData = [System.Collections.Generic.List[PSCustomObject]]::new()
            foreach ($group in ($flatList | Group-Object ResourceArn)) {
                $instanceId = $group.Group[0].InstanceID
                foreach ($detail in $group.Group) {
                    Write-Host ("{0,-30} {1,-20} {2}" -f $instanceId, $detail.Action, $detail.Description)
                }
                $detailsText = $group.Group | ForEach-Object { "$($_.Action): $($_.Description)" }

                $exportData.Add([PSCustomObject]@{
                    InstanceID = $instanceId
                    ResourceIdentifier = $group.Name
                    Details = $detailsText -join "; "
                })
            }
            Write-Host "---------------------------------------------------------------------------------------"

            Export-Report -Data $exportData -DefaultFileName "PendingMaintenance"
            return
        }
    } catch {
        Write-Host "Error fetching maintenance info: $_" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..."
}

function Show-DBAllDetails {
    $instances = Get-RDSInstances
    if (!$instances) { 
        Write-Host "No instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return 
    }
    
    Show-Header
    Write-Host "DB ALL DETAILS (Versions, Storage, Backup)" -ForegroundColor Yellow
    Write-Host "------------------------------------------------------------------------------------------------"
    Write-Host ("{0,-30} {1,-15} {2,-10} {3,-20} {4,-10}" -f "Identifier", "Engine", "Version", "Storage", "Backup(d)")
    Write-Host "------------------------------------------------------------------------------------------------" -ForegroundColor Gray
    
    foreach ($inst in $instances) {
        $storage = "$($inst.StorageType) ($($inst.AllocatedStorage)GB)"
        $backup = if ($null -ne $inst.BackupRetentionPeriod) { $inst.BackupRetentionPeriod } else { "0" }
        
        Write-Host ("{0,-30} {1,-15} {2,-10} {3,-20} {4,-10}" -f $inst.DBInstanceIdentifier, $inst.Engine, $inst.EngineVersion, $storage, $backup)
    }
    Write-Host "------------------------------------------------------------------------------------------------"
    
    Export-Report -Data $instances -DefaultFileName "DBAllDetails"
}

function Show-DBVersionsCompact {
    $instances = Get-RDSInstances
    if (!$instances) { 
        Write-Host "No instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return 
    }
    
    Show-Header
    Write-Host "DB VERSIONS (Compact)" -ForegroundColor Yellow
    Write-Host "------------------------------------------------------------------------------------------------"
    Write-Host ("{0,-35} {1,-15} {2,-10} {3}" -f "Identifier", "Engine", "Version", "AutoMinorUpgrade")
    Write-Host "------------------------------------------------------------------------------------------------" -ForegroundColor Gray
    
    $exportData = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($inst in $instances) {
        $auto = if ($inst.AutoMinorVersionUpgrade) { "True" } else { "False" }
        Write-Host ("{0,-35} {1,-15} {2,-10} {3}" -f $inst.DBInstanceIdentifier, $inst.Engine, $inst.EngineVersion, $auto)
        
        $exportData.Add([PSCustomObject]@{
            DBInstanceIdentifier = $inst.DBInstanceIdentifier
            Engine = $inst.Engine
            EngineVersion = $inst.EngineVersion
            AutoMinorVersionUpgrade = $inst.AutoMinorVersionUpgrade
        })
    }
    Write-Host "------------------------------------------------------------------------------------------------"
    
    Export-Report -Data $exportData -DefaultFileName "DBVersionsCompact"
}

