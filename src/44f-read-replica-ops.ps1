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
    configuration (same class, region, storage, parameter/option groups, security/PI/logs),
    with optional target DB subnet group / VPC / security groups / availability zone overrides.
    When TargetVpcId differs from the source DB instance's VPC, uses the source DB instance ARN
    and --source-region (AWS CLI v2 auto-generates PreSignedUrl) so AWS RDS accepts the target VPC.
    Enhanced Monitoring is disabled (--monitoring-interval 0) and no new tags are sent.
    #>
    param(
        [Parameter(Mandatory = $true)]$SourceInstance,
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$ProfileName,
        [string]$Region,
        [string]$SubnetGroupName,
        [string]$TargetVpcId,
        [string[]]$SecurityGroupIds,
        [string]$AvailabilityZone
    )
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        try { $Region = Get-EffectiveRegion } catch { $Region = [string]$global:AWSRegion }
    }

    $sourceId = [string]$SourceInstance.DBInstanceIdentifier
    $sourceArn = if ($SourceInstance.PSObject.Properties['DBInstanceArn'] -and $SourceInstance.DBInstanceArn) { [string]$SourceInstance.DBInstanceArn } else { '' }
    $sourceVpc = if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup -and $SourceInstance.DBSubnetGroup.VpcId) { [string]$SourceInstance.DBSubnetGroup.VpcId } else { '' }

    $port = $null
    if ($SourceInstance.PSObject.Properties['Endpoint'] -and $SourceInstance.Endpoint -and $SourceInstance.Endpoint.Port) {
        $port = [int]$SourceInstance.Endpoint.Port
    } elseif ($SourceInstance.PSObject.Properties['DbInstancePort'] -and $SourceInstance.DbInstancePort) {
        $port = [int]$SourceInstance.DbInstancePort
    }

    $subnetGroup = if (-not [string]::IsNullOrWhiteSpace($SubnetGroupName)) {
        $SubnetGroupName.Trim()
    } elseif ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup -and $SourceInstance.DBSubnetGroup.DBSubnetGroupName) {
        [string]$SourceInstance.DBSubnetGroup.DBSubnetGroupName
    } else { '' }

    $effVpc = if (-not [string]::IsNullOrWhiteSpace($TargetVpcId)) { $TargetVpcId.Trim() } else { $sourceVpc }
    $isDiffVpc = [bool]($sourceVpc -and $effVpc -and ($sourceVpc -ine $effVpc))
    $srcParam = if ($isDiffVpc -and $sourceArn) { $sourceArn } else { $sourceId }
    $srcReg = $Region
    if (-not $srcReg -and $sourceArn -match '^arn:[^:]+:rds:([^:]+):') { $srcReg = $Matches[1] }

    $explicitSgs = @($SecurityGroupIds | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() } | Select-Object -Unique)
    $sgIds = @()
    if ($explicitSgs.Count -gt 0) {
        $sgIds = $explicitSgs
    } elseif (-not $isDiffVpc -and $SourceInstance.PSObject.Properties['VpcSecurityGroups'] -and $SourceInstance.VpcSecurityGroups) {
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
        '--source-db-instance-identifier', $srcParam)) { $a.Add($x) }
    if ($isDiffVpc -and $srcReg) {
        $a.Add('--source-region'); $a.Add($srcReg)
    }

    if ($SourceInstance.DBInstanceClass) {
        $a.Add('--db-instance-class'); $a.Add([string]$SourceInstance.DBInstanceClass)
    }
    if ([bool]$SourceInstance.MultiAZ) {
        $a.Add('--multi-az')
    } else {
        $a.Add('--no-multi-az')
        if (-not [string]::IsNullOrWhiteSpace($AvailabilityZone)) {
            $a.Add('--availability-zone'); $a.Add($AvailabilityZone.Trim())
        }
    }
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
    # CA at create time: otherwise the replica gets the region default (rds-ca-rsa2048-g1) until the post-modify runs.
    if ($SourceInstance.PSObject.Properties['CACertificateIdentifier'] -and $SourceInstance.CACertificateIdentifier) {
        $a.Add('--ca-certificate-identifier'); $a.Add([string]$SourceInstance.CACertificateIdentifier)
    }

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

function global:Get-StandaloneReadReplicaPostModifyArguments {
    <#
    .DESCRIPTION
    Builds aws rds modify-db-instance arguments for settings that create-db-instance-read-replica
    cannot apply at creation time (maintenance window, backup retention, backup window, CA cert).
    Returns @() when no post-create modify is needed.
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

    $extra = New-Object System.Collections.Generic.List[string]
    if ($SourceInstance.PSObject.Properties['PreferredMaintenanceWindow'] -and $SourceInstance.PreferredMaintenanceWindow) {
        $extra.Add('--preferred-maintenance-window'); $extra.Add([string]$SourceInstance.PreferredMaintenanceWindow)
    }
    if ($SourceInstance.PSObject.Properties['BackupRetentionPeriod'] -and $null -ne $SourceInstance.BackupRetentionPeriod -and [int]$SourceInstance.BackupRetentionPeriod -gt 0) {
        $extra.Add('--backup-retention-period'); $extra.Add([string][int]$SourceInstance.BackupRetentionPeriod)
    }
    if ($SourceInstance.PSObject.Properties['PreferredBackupWindow'] -and $SourceInstance.PreferredBackupWindow) {
        $extra.Add('--preferred-backup-window'); $extra.Add([string]$SourceInstance.PreferredBackupWindow)
    }
    if ($SourceInstance.PSObject.Properties['CACertificateIdentifier'] -and $SourceInstance.CACertificateIdentifier) {
        $extra.Add('--ca-certificate-identifier'); $extra.Add([string]$SourceInstance.CACertificateIdentifier)
    }
    if ($extra.Count -eq 0) { return @() }

    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('rds', 'modify-db-instance', '--db-instance-identifier', $ReplicaId)) { $a.Add($x) }
    foreach ($x in $extra) { $a.Add($x) }
    $a.Add('--apply-immediately')
    if ($ProfileName) { $a.Add('--profile'); $a.Add($ProfileName) }
    if ($Region) { $a.Add('--region'); $a.Add($Region) }
    return $a.ToArray()
}

function Select-ReadReplicaSubnetGroup {
    <#
    .DESCRIPTION
    Lists DB subnet groups in the target region and lets the operator pick one (determining the
    replica's VPC and available Availability Zones). Source's subnet group is listed first.
    #>
    param(
        [Parameter(Mandatory = $true)]$SourceInstance,
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$Region
    )
    $srcSubnet = if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup) { [string]$SourceInstance.DBSubnetGroup.DBSubnetGroupName } else { '' }
    $srcVpc = if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup) { [string]$SourceInstance.DBSubnetGroup.VpcId } else { '' }

    $descArgs = @('rds', 'describe-db-subnet-groups', '--profile', $global:AWSProfile)
    if ($Region) { $descArgs += @('--region', $Region) }
    $groups = @()
    try {
        $resp = Invoke-AwsJson -Arguments $descArgs
        if ($resp -and $resp.DBSubnetGroups) { $groups = @($resp.DBSubnetGroups | Where-Object { $_ -and $_.DBSubnetGroupName }) }
    } catch {
        Write-Log "Could not list DB subnet groups in '$Region': $_" -NoConsole
    }
    if ($groups.Count -eq 0) {
        return [PSCustomObject]@{ Action = 'Fallback'; SubnetGroupName = $srcSubnet; VpcId = $srcVpc; AvailabilityZones = @() }
    }

    $ordered = @($groups | Sort-Object -Property @(
        @{ Expression = { if ([string]$_.DBSubnetGroupName -ieq $srcSubnet) { 0 } elseif ($srcVpc -and [string]$_.VpcId -ieq $srcVpc) { 1 } else { 2 } }; Ascending = $true },
        @{ Expression = { [string]$_.DBSubnetGroupName }; Ascending = $true }
    ))
    $opts = New-Object System.Collections.Generic.List[string]
    foreach ($g in $ordered) {
        $gName = [string]$g.DBSubnetGroupName
        $gVpc = [string]$g.VpcId
        $azs = @($g.Subnets | Where-Object { $_ -and $_.SubnetAvailabilityZone -and $_.SubnetAvailabilityZone.Name } | ForEach-Object { [string]$_.SubnetAvailabilityZone.Name } | Sort-Object -Unique)
        $tag = if ($gName -ieq $srcSubnet) { 'source subnet group / same VPC' }
               elseif ($srcVpc -and $gVpc -ieq $srcVpc) { 'same VPC' }
               else { 'DIFFERENT VPC' }
        $azText = if ($azs.Count -gt 0) { " | AZs: $($azs -join ',')" } else { '' }
        $opts.Add("$gName  ($gVpc)$azText  [$tag]")
    }

    $title = "Select DB Subnet Group (VPC) for '$ReplicaId' (source: $srcSubnet / $srcVpc)"
    $res = Resolve-MenuResult -Result (Show-Menu -Title $title -Options $opts.ToArray() -EnableFilter) -Count $opts.Count
    if ($res.Action -ne 'Selected') {
        return [PSCustomObject]@{ Action = 'Cancel'; SubnetGroupName = ''; VpcId = ''; AvailabilityZones = @() }
    }
    $picked = $ordered[$res.Index]
    $pickedAzs = @($picked.Subnets | Where-Object { $_ -and $_.SubnetAvailabilityZone -and $_.SubnetAvailabilityZone.Name } | ForEach-Object { [string]$_.SubnetAvailabilityZone.Name } | Sort-Object -Unique)
    return [PSCustomObject]@{
        Action            = 'Selected'
        SubnetGroupName   = [string]$picked.DBSubnetGroupName
        VpcId             = [string]$picked.VpcId
        AvailabilityZones = @($pickedAzs)
    }
}

function Select-ReadReplicaSecurityGroups {
    <#
    .DESCRIPTION
    Lists VPC security groups belonging strictly to -TargetVpcId (matching the chosen DB subnet group)
    and lets the operator select one or more with SPACE + ENTER.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$TargetVpcId,
        [string]$TargetSubnetGroup,
        [Parameter(Mandatory = $true)]$SourceInstance,
        [string]$Region
    )
    $srcVpc = if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup) { [string]$SourceInstance.DBSubnetGroup.VpcId } else { '' }
    $srcSgs = @()
    if ($SourceInstance.PSObject.Properties['VpcSecurityGroups'] -and $SourceInstance.VpcSecurityGroups) {
        $srcSgs = @($SourceInstance.VpcSecurityGroups | Where-Object { $_ -and $_.VpcSecurityGroupId -and ([string]$_.Status -eq 'active' -or -not $_.Status) } | ForEach-Object { [string]$_.VpcSecurityGroupId } | Select-Object -Unique)
    }
    $sameVpc = [bool]($srcVpc -and ($TargetVpcId -ieq $srcVpc))

    $ec2Args = @('ec2', 'describe-security-groups', '--filters', "Name=vpc-id,Values=$TargetVpcId", '--profile', $global:AWSProfile)
    if ($Region) { $ec2Args += @('--region', $Region) }
    $sgs = @()
    try {
        $resp = Invoke-AwsJson -Arguments $ec2Args
        if ($resp -and $resp.SecurityGroups) { $sgs = @($resp.SecurityGroups | Where-Object { $_ -and $_.GroupId }) }
    } catch {
        Write-Log "Could not list security groups in VPC '$TargetVpcId': $_" -NoConsole
    }

    if ($sgs.Count -eq 0) {
        if ($sameVpc) {
            return [PSCustomObject]@{ Action = 'Fallback'; SecurityGroupIds = @($srcSgs) }
        }
        Write-Host "  Could not list VPC security groups in '$TargetVpcId' ($TargetSubnetGroup)." -ForegroundColor Yellow
        $rawSgs = "$(Read-Host "  Enter VPC security group ID(s) in $TargetVpcId (space/comma separated, Enter = VPC default, Q = cancel)")".Trim()
        if ($rawSgs -match '^(?i)(q|quit|cancel)$') {
            return [PSCustomObject]@{ Action = 'Cancel'; SecurityGroupIds = @() }
        }
        $manual = @($rawSgs -split '[\s,]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
        return [PSCustomObject]@{ Action = 'Selected'; SecurityGroupIds = @($manual) }
    }

    $ordered = @($sgs | Sort-Object -Property @(
        @{ Expression = { if ($sameVpc -and ($srcSgs -contains [string]$_.GroupId)) { 0 } elseif ([string]$_.GroupName -ieq 'default') { 2 } else { 1 } }; Ascending = $true },
        @{ Expression = { [string]$_.GroupName }; Ascending = $true }
    ))
    $opts = New-Object System.Collections.Generic.List[string]
    $initSel = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $ordered.Count; $i++) {
        $g = $ordered[$i]
        $gId = [string]$g.GroupId
        $gName = [string]$g.GroupName
        $gDesc = [string]$g.Description
        if ($gDesc.Length -gt 48) { $gDesc = $gDesc.Substring(0, 45) + '...' }
        $mark = if ($sameVpc -and ($srcSgs -contains $gId)) { ' [source]' } else { '' }
        $descPart = if ($gDesc) { " - $gDesc" } else { '' }
        $opts.Add("$gName ($gId)$mark$descPart")
        if ($sameVpc -and ($srcSgs -contains $gId)) { $initSel.Add($i) }
    }

    $title = "Select VPC Security Groups in $TargetVpcId ($TargetSubnetGroup) - SPACE: toggle, ENTER: confirm"
    $raw = Show-Menu -Title $title -Options $opts.ToArray() -EnableFilter -MultiSelect -InitialSelection $initSel.ToArray()
    $res = Resolve-MenuResult -Result $raw -Count $opts.Count -MultiSelect
    if ($res.Action -ne 'Selected' -or @($res.Indices).Count -eq 0) {
        return [PSCustomObject]@{ Action = 'Cancel'; SecurityGroupIds = @() }
    }
    $pickedIds = @($res.Indices | ForEach-Object { [string]$ordered[$_].GroupId } | Select-Object -Unique)
    return [PSCustomObject]@{ Action = 'Selected'; SecurityGroupIds = @($pickedIds) }
}

function Select-ReadReplicaAvailabilityZone {
    <#
    .DESCRIPTION
    Lets the operator choose an Availability Zone from the chosen DB subnet group's AZs
    (or No preference) for Single-AZ Read Replicas. Multi-AZ skips AZ selection.
    #>
    param(
        [string[]]$AvailableZones,
        [Parameter(Mandatory = $true)]$SourceInstance,
        [Parameter(Mandatory = $true)][string]$ReplicaId
    )
    if ([bool]$SourceInstance.MultiAZ) {
        return [PSCustomObject]@{ Action = 'Selected'; AvailabilityZone = '' }
    }
    $zones = @($AvailableZones | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Sort-Object -Unique)
    if ($zones.Count -eq 0) {
        return [PSCustomObject]@{ Action = 'Selected'; AvailabilityZone = '' }
    }
    $srcAz = if ($SourceInstance.PSObject.Properties['AvailabilityZone']) { [string]$SourceInstance.AvailabilityZone } else { '' }
    $opts = New-Object System.Collections.Generic.List[string]
    $opts.Add('No preference (AWS chooses)')
    foreach ($z in $zones) {
        $suffix = if ($srcAz -and $z -ieq $srcAz) { ' (source AZ)' } else { '' }
        $opts.Add("$z$suffix")
    }
    $title = "Select Availability Zone for '$ReplicaId' (source AZ: $(if ($srcAz) { $srcAz } else { 'unknown' }))"
    $res = Resolve-MenuResult -Result (Show-Menu -Title $title -Options $opts.ToArray()) -Count $opts.Count
    if ($res.Action -ne 'Selected') {
        return [PSCustomObject]@{ Action = 'Cancel'; AvailabilityZone = '' }
    }
    $chosen = if ($res.Index -eq 0) { '' } else { [string]$zones[$res.Index - 1] }
    return [PSCustomObject]@{ Action = 'Selected'; AvailabilityZone = $chosen }
}

function global:New-ReadReplica-Interactive {
    <#
    .DESCRIPTION
    Standalone wizard to create a new RDS Read Replica in the same region, mirroring the source
    instance's class, storage, parameter/option groups, and security settings, with interactive
    selection of DB subnet group (VPC), VPC security groups belonging to that subnet group's VPC,
    and Availability Zone (for Single-AZ). Enhanced Monitoring is disabled and no new tags are added.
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

    $sourceVpc = if ($sourceObj.PSObject.Properties['DBSubnetGroup'] -and $sourceObj.DBSubnetGroup) { [string]$sourceObj.DBSubnetGroup.VpcId } else { '' }
    $sourceAz = if ($sourceObj.PSObject.Properties['AvailabilityZone']) { [string]$sourceObj.AvailabilityZone } else { '' }

    # Select DB subnet group (determines VPC) -> Existing VPC security groups in that VPC -> Availability Zone
    $sgPick = Select-ReadReplicaSubnetGroup -SourceInstance $sourceObj -ReplicaId $replicaId -Region $region
    if ($sgPick.Action -eq 'Cancel') { return }
    $chosenSubnetGroup = [string]$sgPick.SubnetGroupName
    $chosenVpc = [string]$sgPick.VpcId
    $chosenSgs = @()
    if ($chosenVpc) {
        $vpcSgPick = Select-ReadReplicaSecurityGroups -TargetVpcId $chosenVpc -TargetSubnetGroup $chosenSubnetGroup -SourceInstance $sourceObj -Region $region
        if ($vpcSgPick.Action -eq 'Cancel') { return }
        $chosenSgs = @($vpcSgPick.SecurityGroupIds)
    }
    $azPick = Select-ReadReplicaAvailabilityZone -AvailableZones @($sgPick.AvailabilityZones) -SourceInstance $sourceObj -ReplicaId $replicaId
    if ($azPick.Action -eq 'Cancel') { return }
    $chosenAz = [string]$azPick.AvailabilityZone

    $isDiffVpc = [bool]($sourceVpc -and $chosenVpc -and ($sourceVpc -ine $chosenVpc))
    $createArgs = @(Get-StandaloneReadReplicaCreateArguments -SourceInstance $sourceObj -ReplicaId $replicaId -ProfileName $global:AWSProfile -Region $region -SubnetGroupName $chosenSubnetGroup -TargetVpcId $chosenVpc -SecurityGroupIds $chosenSgs -AvailabilityZone $chosenAz)
    $postModArgs = @(Get-StandaloneReadReplicaPostModifyArguments -SourceInstance $sourceObj -ReplicaId $replicaId -ProfileName $global:AWSProfile -Region $region)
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
    $bkRet = if ($sourceObj.PSObject.Properties['BackupRetentionPeriod'] -and $null -ne $sourceObj.BackupRetentionPeriod) { [int]$sourceObj.BackupRetentionPeriod } else { 0 }
    $bkWin = if ($sourceObj.PSObject.Properties['PreferredBackupWindow'] -and $sourceObj.PreferredBackupWindow) { [string]$sourceObj.PreferredBackupWindow } else { '(default)' }
    $caShown = if ($sourceObj.PSObject.Properties['CACertificateIdentifier'] -and $sourceObj.CACertificateIdentifier) { [string]$sourceObj.CACertificateIdentifier } else { '(default)' }
    $azShown = if ([bool]$sourceObj.MultiAZ) { 'Multi-AZ' } elseif ($chosenAz) { "$chosenAz$(if ($sourceAz) { " (source: $sourceAz)" })" } else { "AWS default$(if ($sourceAz) { " (source: $sourceAz)" })" }
    $vpcNote = if ($isDiffVpc) { " [DIFFERENT VPC from source $sourceVpc -> Source ARN + --source-region]" } else { '' }

    Write-Host ""
    Write-Host "  Summary:" -ForegroundColor Cyan
    Write-Host "    Source / Replica    : $sourceId -> $replicaId" -ForegroundColor White
    Write-Host "    Region / Class      : $(if ($region) { $region } else { '(profile default)' }) / $($sourceObj.DBInstanceClass) (MultiAZ=$($sourceObj.MultiAZ))" -ForegroundColor White
    Write-Host "    Availability Zone   : $azShown" -ForegroundColor White
    Write-Host "    Subnet Group / VPC  : $chosenSubnetGroup ($chosenVpc)$vpcNote" -ForegroundColor $(if ($isDiffVpc) { 'Yellow' } else { 'White' })
    Write-Host "    Security Groups     : $(if ($chosenSgs.Count -gt 0) { $chosenSgs -join ', ' } else { '(VPC default)' })" -ForegroundColor White
    Write-Host "    Storage             : $($storParts -join ', ')" -ForegroundColor White
    Write-Host "    Parameter Group     : $pgShown" -ForegroundColor White
    Write-Host "    Backup / Window     : $bkRet day(s), window $bkWin" -ForegroundColor White
    Write-Host "    CA Certificate      : $caShown" -ForegroundColor White
    Write-Host "    Deletion Protection : $(if ($sourceObj.DeletionProtection) { 'ON' } else { 'off' })" -ForegroundColor White
    Write-Host "    Enhanced Monitoring : disabled (interval 0)" -ForegroundColor Gray
    Write-Host "    Tags                : none (managed by Terraform)" -ForegroundColor Gray
    Write-Host ""

    Show-RdsPlannedCommand -Arguments $createArgs -Label 'Create Read Replica command'
    if ($postModArgs.Count -gt 0) {
        Write-Log "Planned Follow-up modify command (after replica is available): $(Format-AwsCommand -Arguments $postModArgs)" -NoConsole
    }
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

    if ($postModArgs.Count -gt 0) {
        $rec = Get-BGReadReplicaConfigSnapshot -PrimaryInstance $sourceObj -ReplicaInstance $sourceObj -ProfileName $global:AWSProfile -PrimaryRegion $region -ReplicaRegion $region
        $rec.ReplicaId = $replicaId
        $rec.ReplicaArn = ''
        $rec.ReplicaVpcId = $chosenVpc
        $rec.SameVpc = (-not $isDiffVpc)
        $rec.Config.DBInstanceIdentifier = $replicaId
        $rec.Config.DBSubnetGroupName = $chosenSubnetGroup
        $rec.Config.VpcId = $chosenVpc
        $rec.Config.VpcSecurityGroupIds = @($chosenSgs)
        $rec.Config.AvailabilityZone = $chosenAz
        $rec.Config.MonitoringInterval = 0
        $rec.Config.MonitoringRoleArn = ''
        $rec.Config.Tags = @()
        $rec.Status = 'AWAITING_POST_MODIFY'
        $rec.RecreatedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $rec.PostModifyPending = $true
        $rec.PostModifyArgs = @($postModArgs)
        $stateDir = Get-BGReadReplicaStateDir
        $ts = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
        $safeName = $replicaId -replace '[^a-zA-Z0-9._-]', '_'
        $statePath = Join-Path $stateDir "rr_${safeName}_${ts}.json"
        $rec.StatePath = $statePath
        Save-BGReadReplicaRecord -Record $rec -Path $statePath | Out-Null
        $script:HeaderNotifyCache = $null

        Write-Host ""
        Write-Host "NOTE: Backup retention / backup window / maintenance window cannot be set during creation." -ForegroundColor Yellow
        $choice = "$(Read-Host "  [W] Wait until '$replicaId' is available and apply now [DEFAULT], or [M] Return to menu (saved under 'Recreate Saved Read Replica')")".Trim().ToUpper()
        if ($choice -ne 'M') {
            Invoke-BGReadReplicaApplyPostModify -Record $rec -WaitIfNotReady | Out-Null
            $null = Read-Host 'Press Enter to menu...'
            return
        }
        Write-Host "Saved for later: open 'Recreate Saved Read Replica' -> '$replicaId' [AWAITING CONFIG] to run." -ForegroundColor Cyan
    }

    $null = Read-Host 'Press Enter to menu...'
}
