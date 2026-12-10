# --- STANDALONE READ REPLICA CREATION (RDS MENU -> CREATE READ REPLICA) ---

function global:Get-DefaultReadReplicaName {
    <#
    .DESCRIPTION
    Builds the default standalone Read Replica identifier by appending 'rr' to the source name
    while keeping it within AWS RDS's 63-character limit.
    #>
    param([Parameter(Mandatory = $true)][string]$SourceId)
    $base = $SourceId.Trim()
    if ($base.Length -gt 61) {
        $base = $base.Substring(0, 61).TrimEnd('-')
    }
    return "${base}rr"
}

function global:Test-ReadReplicaIdentifier {
    <#
    .DESCRIPTION
    Validates an AWS RDS DB instance identifier. Returns $null when valid, or an error string.
    #>
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return "Identifier cannot be empty." }
    if ($Name.Length -gt 63) { return "Identifier exceeds 63 characters (length: $($Name.Length))." }
    if ($Name -notmatch '^[a-zA-Z]') { return "Identifier must start with a letter." }
    if ($Name -notmatch '^[a-zA-Z][a-zA-Z0-9-]*$') { return "Identifier may contain only letters, digits, and hyphens." }
    if ($Name.EndsWith('-')) { return "Identifier cannot end with a hyphen." }
    if ($Name -match '--') { return "Identifier cannot contain two consecutive hyphens (--)." }
    return $null
}

function global:Get-StandaloneReadReplicaCreateArguments {
    <#
    .DESCRIPTION
    Builds aws rds create-db-instance-read-replica arguments cloning the source DB instance
    configuration (same class, region, storage, networking, parameter/option groups, security/PI/logs),
    with Enhanced Monitoring disabled (--monitoring-interval 0) and no new tags sent.
    #>
    param(
        [Parameter(Mandatory = $true)]$SourceInstance,
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$ProfileName,
        [string]$Region
    )
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        try { $Region = Get-EffectiveRegion } catch { $Region = [string]$global:AWSRegion }
    }

    $sourceId = [string]$SourceInstance.DBInstanceIdentifier
    $port = $null
    if ($SourceInstance.PSObject.Properties['Endpoint'] -and $SourceInstance.Endpoint -and $SourceInstance.Endpoint.Port) {
        $port = [int]$SourceInstance.Endpoint.Port
    } elseif ($SourceInstance.PSObject.Properties['DbInstancePort'] -and $SourceInstance.DbInstancePort) {
        $port = [int]$SourceInstance.DbInstancePort
    }

    $subnetGroup = ''
    if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup -and $SourceInstance.DBSubnetGroup.DBSubnetGroupName) {
        $subnetGroup = [string]$SourceInstance.DBSubnetGroup.DBSubnetGroupName
    }

    $sgIds = @()
    if ($SourceInstance.PSObject.Properties['VpcSecurityGroups'] -and $SourceInstance.VpcSecurityGroups) {
        $activeSgs = @($SourceInstance.VpcSecurityGroups | Where-Object { $_ -and $_.VpcSecurityGroupId -and ([string]$_.Status -eq 'active' -or -not $_.Status) })
        if ($activeSgs.Count -eq 0) { $activeSgs = @($SourceInstance.VpcSecurityGroups | Where-Object { $_ -and $_.VpcSecurityGroupId }) }
        $sgIds = @($activeSgs | ForEach-Object { [string]$_.VpcSecurityGroupId } | Select-Object -Unique)
    }

    $pgName = ''
    if ($SourceInstance.PSObject.Properties['DBParameterGroups'] -and $SourceInstance.DBParameterGroups) {
        $fp = @($SourceInstance.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($fp) { $pgName = [string]$fp.DBParameterGroupName }
    }

    $ogName = ''
    if ($SourceInstance.PSObject.Properties['OptionGroupMemberships'] -and $SourceInstance.OptionGroupMemberships) {
        $fo = @($SourceInstance.OptionGroupMemberships | Where-Object { $_ -and $_.OptionGroupName }) | Select-Object -First 1
        if ($fo) { $ogName = [string]$fo.OptionGroupName }
    }

    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('rds', 'create-db-instance-read-replica',
        '--db-instance-identifier', $ReplicaId,
        '--source-db-instance-identifier', $sourceId)) { $a.Add($x) }

    if ($SourceInstance.DBInstanceClass) {
        $a.Add('--db-instance-class'); $a.Add([string]$SourceInstance.DBInstanceClass)
    }
    if ([bool]$SourceInstance.MultiAZ) { $a.Add('--multi-az') } else { $a.Add('--no-multi-az') }
    $a.Add($(if ([bool]$SourceInstance.PubliclyAccessible) { '--publicly-accessible' } else { '--no-publicly-accessible' }))
    if ($null -ne $port -and $port -gt 0) { $a.Add('--port'); $a.Add([string]$port) }
    if ($subnetGroup) { $a.Add('--db-subnet-group-name'); $a.Add($subnetGroup) }
    if ($sgIds.Count -gt 0) {
        $a.Add('--vpc-security-group-ids')
        foreach ($sg in $sgIds) { $a.Add($sg) }
    }
    if ($SourceInstance.PSObject.Properties['NetworkType'] -and $SourceInstance.NetworkType) {
        $a.Add('--network-type'); $a.Add([string]$SourceInstance.NetworkType)
    }
    if ($SourceInstance.StorageType) {
        $a.Add('--storage-type'); $a.Add([string]$SourceInstance.StorageType)
    }
    $isGp3 = ([string]$SourceInstance.StorageType -ieq 'gp3')
    $allocStor = if ($SourceInstance.PSObject.Properties['AllocatedStorage'] -and $SourceInstance.AllocatedStorage) { [int]$SourceInstance.AllocatedStorage } else { 0 }
    $allowGp3Perf = if ($isGp3) { Test-BGReadReplicaSupportsGp3CustomPerf -Engine ([string]$SourceInstance.Engine) -AllocatedStorage $allocStor } else { $true }
    if ($SourceInstance.PSObject.Properties['Iops'] -and $SourceInstance.Iops -and [int]$SourceInstance.Iops -gt 0 -and (-not $isGp3 -or $allowGp3Perf)) {
        $a.Add('--iops'); $a.Add([string][int]$SourceInstance.Iops)
    }
    if ($isGp3 -and $allowGp3Perf -and $SourceInstance.PSObject.Properties['StorageThroughput'] -and $SourceInstance.StorageThroughput -and [int]$SourceInstance.StorageThroughput -gt 0) {
        $a.Add('--storage-throughput'); $a.Add([string][int]$SourceInstance.StorageThroughput)
    }
    if ($SourceInstance.PSObject.Properties['MaxAllocatedStorage'] -and $SourceInstance.MaxAllocatedStorage -and [int]$SourceInstance.MaxAllocatedStorage -gt 0) {
        $a.Add('--max-allocated-storage'); $a.Add([string][int]$SourceInstance.MaxAllocatedStorage)
    }
    if ($SourceInstance.PSObject.Properties['DedicatedLogVolume'] -and [bool]$SourceInstance.DedicatedLogVolume) {
        $a.Add('--dedicated-log-volume')
    }
    if ($pgName -and (Test-BGReadReplicaCreateSupportsParameterGroup -Engine ([string]$SourceInstance.Engine) -IsCrossRegion $false)) {
        $a.Add('--db-parameter-group-name'); $a.Add($pgName)
    }
    if ($ogName -and $ogName -notmatch '^default:') { $a.Add('--option-group-name'); $a.Add($ogName) }

    $a.Add($(if ([bool]$SourceInstance.AutoMinorVersionUpgrade) { '--auto-minor-version-upgrade' } else { '--no-auto-minor-version-upgrade' }))
    $a.Add($(if ([bool]$SourceInstance.CopyTagsToSnapshot) { '--copy-tags-to-snapshot' } else { '--no-copy-tags-to-snapshot' }))
    $a.Add($(if ([bool]$SourceInstance.DeletionProtection) { '--deletion-protection' } else { '--no-deletion-protection' }))
    $a.Add($(if ([bool]$SourceInstance.IAMDatabaseAuthenticationEnabled) { '--enable-iam-database-authentication' } else { '--no-enable-iam-database-authentication' }))

    # Enhanced Monitoring explicitly disabled; no tags sent (Terraform-managed).
    $a.Add('--monitoring-interval'); $a.Add('0')

    if ($SourceInstance.PSObject.Properties['PerformanceInsightsEnabled'] -and [bool]$SourceInstance.PerformanceInsightsEnabled) {
        $a.Add('--enable-performance-insights')
        if ($SourceInstance.PSObject.Properties['PerformanceInsightsKMSKeyId'] -and $SourceInstance.PerformanceInsightsKMSKeyId) {
            $a.Add('--performance-insights-kms-key-id'); $a.Add([string]$SourceInstance.PerformanceInsightsKMSKeyId)
        }
        if ($SourceInstance.PSObject.Properties['PerformanceInsightsRetentionPeriod'] -and $SourceInstance.PerformanceInsightsRetentionPeriod -and [int]$SourceInstance.PerformanceInsightsRetentionPeriod -gt 0) {
            $a.Add('--performance-insights-retention-period'); $a.Add([string][int]$SourceInstance.PerformanceInsightsRetentionPeriod)
        }
    }
    if ($SourceInstance.PSObject.Properties['EnabledCloudwatchLogsExports'] -and $SourceInstance.EnabledCloudwatchLogsExports) {
        $logs = @($SourceInstance.EnabledCloudwatchLogsExports | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        if ($logs.Count -gt 0) {
            $a.Add('--enable-cloudwatch-logs-exports')
            foreach ($lg in $logs) { $a.Add($lg) }
        }
    }

    if ($ProfileName) { $a.Add('--profile'); $a.Add($ProfileName) }
    if ($Region) { $a.Add('--region'); $a.Add($Region) }
    return $a.ToArray()
}

function global:New-ReadReplica-Interactive {
    <#
    .DESCRIPTION
    Standalone wizard to create a new RDS Read Replica in the same region, mirroring the source
    instance's class, storage, networking, parameter/option groups, and security settings, with
    Enhanced Monitoring disabled and no new tags added.
    #>
    param([string]$SourceInstanceId)

    if (-not (Assert-WritableProfile 'Create Read Replica')) { $null = Read-Host 'Press Enter to menu...'; return }

    $region = try { Get-EffectiveRegion } catch { [string]$global:AWSRegion }
    $sourceObj = $null
    if (-not [string]::IsNullOrWhiteSpace($SourceInstanceId)) {
        $sourceId = $SourceInstanceId.Trim()
    } else {
        $instances = @(Get-RDSInstances | Where-Object { $_ })
        if ($instances.Count -eq 0) {
            Write-Log "No RDS instances found." -ForegroundColor Yellow
            $null = Read-Host 'Press Enter to menu...'
            return
        }
        $picked = Select-RDSInstance-Live -Instances $instances -Title 'Create Read Replica - Select Source DB Instance'
        if ($null -eq $picked -or [string]::IsNullOrWhiteSpace([string]$picked.DBInstanceIdentifier)) { return }
        $sourceId = [string]$picked.DBInstanceIdentifier
    }

    # Fetch fresh full details for the selected source
    $descArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $sourceId, '--profile', $global:AWSProfile)
    if ($region) { $descArgs += @('--region', $region) }
    try {
        $resp = Invoke-AwsJson -Arguments $descArgs
        if ($resp -and $resp.DBInstances) { $sourceObj = @($resp.DBInstances)[0] }
    } catch {
        Write-Log "Could not read source DB '$sourceId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        $null = Read-Host 'Press Enter to menu...'
        return
    }
    if (-not $sourceObj) {
        Write-Host "Source DB '$sourceId' was not found." -ForegroundColor Red
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    Show-Header
    Write-Host "=== CREATE READ REPLICA ===" -ForegroundColor Cyan
    Write-Host "  Source : $sourceId ($($sourceObj.Engine) $($sourceObj.EngineVersion), $($sourceObj.DBInstanceStatus))" -ForegroundColor White

    if ($sourceObj.PSObject.Properties['DBClusterIdentifier'] -and $sourceObj.DBClusterIdentifier -and ([string]$sourceObj.Engine -like 'aurora*')) {
        Write-Host ""
        Write-Host "  '$sourceId' belongs to Aurora cluster '$($sourceObj.DBClusterIdentifier)'." -ForegroundColor Yellow
        Write-Host "  Aurora uses reader instances in the cluster (create-db-instance --db-cluster-identifier), not create-db-instance-read-replica." -ForegroundColor DarkGray
        $null = Read-Host 'Press Enter to menu...'
        return
    }
    if ([string]$sourceObj.DBInstanceStatus -ne 'available') {
        Write-Host "  Warning: source status is '$($sourceObj.DBInstanceStatus)' (not 'available')." -ForegroundColor Yellow
        if (-not (Read-InstOpsYesNo -Prompt "Continue anyway? [y/N]" -Default $false)) { return }
    }
    if ($sourceObj.PSObject.Properties['BackupRetentionPeriod'] -and [int]$sourceObj.BackupRetentionPeriod -eq 0) {
        Write-Host "  Warning: automated backups are disabled (BackupRetentionPeriod = 0). AWS requires retention >= 1 day to create a Read Replica." -ForegroundColor Yellow
        if (-not (Read-InstOpsYesNo -Prompt "Continue anyway? [y/N]" -Default $false)) { return }
    }

    $defaultName = Get-DefaultReadReplicaName -SourceId $sourceId
    $replicaId = $null
    Write-Host ""
    while ($true) {
        $raw = "$(Read-Host "Read Replica name [Enter = '$defaultName', Q = cancel]")".Trim()
        if ($raw -match '^(?i)(q|quit|cancel)$') { return }
        $candidate = if ([string]::IsNullOrWhiteSpace($raw)) { $defaultName } else { $raw }
        $err = Test-ReadReplicaIdentifier -Name $candidate
        if ($err) {
            Write-Host "  Invalid name: $err" -ForegroundColor Yellow
            continue
        }
        if ($candidate -ieq $sourceId) {
            Write-Host "  Replica name must differ from the source DB name." -ForegroundColor Yellow
            continue
        }
        $chkArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $candidate, '--profile', $global:AWSProfile)
        if ($region) { $chkArgs += @('--region', $region) }
        $alreadyExists = $false
        try {
            $chk = Invoke-AwsJson -Arguments $chkArgs
            if ($chk -and $chk.DBInstances -and @($chk.DBInstances).Count -gt 0) { $alreadyExists = $true }
        } catch {
            if ("$_" -notmatch 'DBInstanceNotFound') {
                Write-Log "Could not verify uniqueness of '$candidate': $_" -NoConsole
            }
        }
        if ($alreadyExists) {
            Write-Host "  DB instance '$candidate' already exists - choose another name." -ForegroundColor Yellow
            continue
        }
        $replicaId = $candidate
        break
    }

    $createArgs = @(Get-StandaloneReadReplicaCreateArguments -SourceInstance $sourceObj -ReplicaId $replicaId -ProfileName $global:AWSProfile -Region $region)
    $pgShown = '(default)'
    if ($sourceObj.PSObject.Properties['DBParameterGroups'] -and $sourceObj.DBParameterGroups) {
        $fp = @($sourceObj.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($fp) { $pgShown = [string]$fp.DBParameterGroupName }
    }
    $storParts = @([string]$sourceObj.StorageType)
    if ($sourceObj.AllocatedStorage) { $storParts += "$($sourceObj.AllocatedStorage) GiB" }
    if ($sourceObj.PSObject.Properties['MaxAllocatedStorage'] -and $sourceObj.MaxAllocatedStorage -gt 0) { $storParts += "max $($sourceObj.MaxAllocatedStorage) GiB" }
    if ($sourceObj.PSObject.Properties['Iops'] -and $sourceObj.Iops -gt 0) { $storParts += "$($sourceObj.Iops) IOPS" }
    if ($sourceObj.PSObject.Properties['StorageThroughput'] -and $sourceObj.StorageThroughput -gt 0 -and ([string]$sourceObj.StorageType -ieq 'gp3')) { $storParts += "$($sourceObj.StorageThroughput) MiB/s" }

    Write-Host ""
    Write-Host "  Summary:" -ForegroundColor Cyan
    Write-Host "    Source / Replica    : $sourceId -> $replicaId" -ForegroundColor White
    Write-Host "    Region / Class      : $(if ($region) { $region } else { '(profile default)' }) / $($sourceObj.DBInstanceClass) (MultiAZ=$($sourceObj.MultiAZ))" -ForegroundColor White
    Write-Host "    Storage             : $($storParts -join ', ')" -ForegroundColor White
    Write-Host "    Parameter Group     : $pgShown" -ForegroundColor White
    Write-Host "    Deletion Protection : $(if ($sourceObj.DeletionProtection) { 'ON' } else { 'off' })" -ForegroundColor White
    Write-Host "    Enhanced Monitoring : disabled (interval 0)" -ForegroundColor Gray
    Write-Host "    Tags                : none (managed by Terraform)" -ForegroundColor Gray
    Write-Host ""

    Show-RdsPlannedCommand -Arguments $createArgs -Label 'Create Read Replica command'
    if (-not (Confirm-CriticalAction -Action 'CREATE' -Resources @($replicaId))) {
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    try {
        Write-Host "Creating Read Replica '$replicaId'..." -ForegroundColor Green
        Invoke-AwsJson -Arguments $createArgs | Out-Null
    } catch {
        Write-Log "Failed to create Read Replica '$replicaId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    if ($global:DryRun) {
        Write-Host "[DRY-RUN] Read Replica was not created." -ForegroundColor Magenta
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    Clear-InstanceCache
    Write-Log "Read Replica '$replicaId' creation initiated (source: $sourceId, region: $region)." -ForegroundColor Green

    try {
        $notifCfg = Get-BGNotificationConfig
        $shouldTrack = ($notifCfg.AutoTrackOnCreate -eq 'ALWAYS')
        if ($notifCfg.AutoTrackOnCreate -eq 'ASK') {
            $shouldTrack = Read-InstOpsYesNo -Prompt "Track '$replicaId' and notify when available? [Y/n]" -Default $true
        }
        if ($shouldTrack) {
            Add-TrackedReadReplicaCreate -ReplicaId $replicaId -SourceDB $sourceId -ProfileName $global:AWSProfile -Region $region | Out-Null
            Write-Host "Tracking '$replicaId' - notification will fire when available." -ForegroundColor Green
        }
    } catch {
        Write-Log "Could not register Read Replica tracking: $_" -NoConsole
    }

    $null = Read-Host 'Press Enter to menu...'
}
