# --- BLUE/GREEN READ REPLICA LIFECYCLE (DOCUMENT, DELETE PRE-BG, RECREATE POST-CLEANUP) ---
# Standard workflow when a Blue/Green primary has one or more Read Replicas:
#   1. Document full Read Replica configuration (client reports .md + .html in reports\, JSON state in logs\read_replicas\).
#   2. Disable DeletionProtection if enabled (remembering to restore it), delete Read Replica (--skip-final-snapshot), wait until gone.
#   3. Create Blue/Green deployment on the primary, link saved Read Replica record(s) to the BG deployment.
#   4. Perform switchover and delete BG + old Blue.
#   5. Recreate Read Replica(s) on the upgraded primary with the saved configuration (adapting PG if major upgrade).

function global:Get-BGReadReplicaStateDir {
    if (-not [string]::IsNullOrWhiteSpace([string]$global:TrackedDeploymentsPath)) {
        $parent = Split-Path -Parent $global:TrackedDeploymentsPath
        if ($parent) { return (Join-Path $parent 'read_replicas') }
    }
    $root = if (Get-RdsRootPath) { Get-RdsRootPath } else { (Get-Location).ProviderPath }
    return (Join-Path (Join-Path $root 'logs') 'read_replicas')
}

function global:Save-BGReadReplicaRecord {
    param(
        [Parameter(Mandatory = $true)]$Record,
        [string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        if ($Record.PSObject.Properties['StatePath'] -and $Record.StatePath) { $Path = [string]$Record.StatePath }
    }
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Save-BGReadReplicaRecord: target path is required.' }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = ConvertTo-Json -InputObject $Record -Depth 8
    Write-AtomicTextFile -Path $Path -Text ($json + "`n")
    return $Path
}

function global:Get-BGReadReplicaRecords {
    param(
        [string]$ProfileName,
        [string]$SourceId,
        [string]$BGDeploymentId,
        [string[]]$Statuses
    )
    $dir = Get-BGReadReplicaStateDir
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $raw = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
            if ([string]::IsNullOrWhiteSpace($raw)) { continue }
            $obj = ConvertFrom-Json -InputObject $raw
            if ($null -eq $obj) { continue }
            if ($obj.PSObject.Properties['StatePath']) { $obj.StatePath = $f.FullName }
            else { $obj | Add-Member -NotePropertyName 'StatePath' -NotePropertyValue $f.FullName -Force }

            if ($ProfileName -and [string]$obj.Profile -ne $ProfileName) { continue }
            if ($Statuses -and $Statuses.Count -gt 0 -and ([string]$obj.Status -notin $Statuses)) { continue }
            if ($SourceId -or $BGDeploymentId) {
                $matchSrc = ($SourceId -and [string]$obj.PrimaryId -ieq $SourceId)
                $matchBg = ($BGDeploymentId -and $obj.PSObject.Properties['BGDeploymentId'] -and [string]$obj.BGDeploymentId -eq $BGDeploymentId)
                if (-not ($matchSrc -or $matchBg)) { continue }
            }
            $out.Add($obj)
        } catch {
            Write-Log "Could not read saved Read Replica state '$($f.FullName)': $_" -NoConsole
        }
    }
    return @($out | Sort-Object -Property @(
        @{ Expression = {
            $st = [string]$_.Status
            $pm = ($_.PSObject.Properties['PostModifyPending'] -and [bool]$_.PostModifyPending -and $st -ne 'DISMISSED')
            if ($st -eq 'DELETED_PRE_BG') { 0 }
            elseif ($st -eq 'AWAITING_POST_MODIFY' -or $pm) { 1 }
            elseif ($st -eq 'BACKED_UP') { 2 }
            elseif ($st -eq 'COMPLETED') { 3 }
            else { 4 }
        }; Ascending = $true },
        @{ Expression = { [string]$_.SavedAtUtc }; Descending = $true }
    ))
}

function global:Get-BGReadReplicaActionCount {
    <#
    .DESCRIPTION
    Returns the number of saved Read Replica records for the given profile that still need action:
    either pending recreation (DELETED_PRE_BG) or awaiting post-create modify (AWAITING_POST_MODIFY /
    PostModifyPending = $true). Used to show a [N] badge in the RDS menu.
    #>
    param([string]$ProfileName)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return 0 }
    $recs = @(Get-BGReadReplicaRecords -ProfileName $ProfileName)
    $cnt = 0
    foreach ($r in $recs) {
        $st = [string]$r.Status
        if ($st -eq 'DELETED_PRE_BG' -or $st -eq 'AWAITING_POST_MODIFY' -or ($st -eq 'COMPLETED' -and $r.PSObject.Properties['PostModifyPending'] -and [bool]$r.PostModifyPending)) {
            $cnt++
        }
    }
    return $cnt
}

function global:Resolve-BGReadReplicaRef {
    <#
    .DESCRIPTION
    Parses an entry from ReadReplicaDBInstanceIdentifiers: either a plain DB instance id (same region)
    or an ARN arn:aws:rds:<region>:<acct>:db:<id> (cross-region replica).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Ref,
        [string]$PrimaryRegion
    )
    $clean = $Ref.Trim()
    if ($clean -match '^arn:[^:]+:rds:(?<reg>[^:]+):(?<acct>\d+):db:(?<id>.+)$') {
        $rrReg = $Matches['reg']
        $cross = [bool]($PrimaryRegion -and ($rrReg -ine $PrimaryRegion))
        return [PSCustomObject]@{
            ReplicaId     = $Matches['id']
            Region        = $rrReg
            AccountId     = $Matches['acct']
            IsCrossRegion = $cross
            RawRef        = $clean
        }
    }
    return [PSCustomObject]@{
        ReplicaId     = $clean
        Region        = $PrimaryRegion
        AccountId     = $null
        IsCrossRegion = $false
        RawRef        = $clean
    }
}

function global:Get-BGReadReplicaConfigSnapshot {
    <#
    .DESCRIPTION
    Pure helper that captures the full configuration of a Read Replica (instance JSON + tags) relative
    to its primary DB instance, for client documentation and post-BG recreation.
    #>
    param(
        [Parameter(Mandatory = $true)]$ReplicaInstance,
        [Parameter(Mandatory = $true)]$PrimaryInstance,
        [object[]]$Tags = @(),
        [string]$PrimaryRegion = '',
        [string]$ReplicaRegion = '',
        [string]$ProfileName = $global:AWSProfile,
        [string]$AccountId = $global:AWSAccountId
    )
    if ([string]::IsNullOrWhiteSpace($ReplicaRegion)) { $ReplicaRegion = $PrimaryRegion }
    $primaryVpc = ''
    if ($PrimaryInstance.PSObject.Properties['DBSubnetGroup'] -and $PrimaryInstance.DBSubnetGroup) {
        $primaryVpc = [string]$PrimaryInstance.DBSubnetGroup.VpcId
    }
    $replicaVpc = ''
    $subnetGroup = ''
    if ($ReplicaInstance.PSObject.Properties['DBSubnetGroup'] -and $ReplicaInstance.DBSubnetGroup) {
        $replicaVpc = [string]$ReplicaInstance.DBSubnetGroup.VpcId
        $subnetGroup = [string]$ReplicaInstance.DBSubnetGroup.DBSubnetGroupName
    }
    $isCross = [bool]($PrimaryRegion -and $ReplicaRegion -and ($PrimaryRegion -ine $ReplicaRegion))
    $sameVpc = [bool]((-not $isCross) -and $primaryVpc -and $replicaVpc -and ($primaryVpc -eq $replicaVpc))

    $sgIds = @()
    if ($ReplicaInstance.PSObject.Properties['VpcSecurityGroups'] -and $ReplicaInstance.VpcSecurityGroups) {
        $sgIds = @($ReplicaInstance.VpcSecurityGroups | Where-Object { $_ -and $_.VpcSecurityGroupId } | ForEach-Object { [string]$_.VpcSecurityGroupId } | Sort-Object -Unique)
    }
    $pgName = ''
    if ($ReplicaInstance.PSObject.Properties['DBParameterGroups'] -and $ReplicaInstance.DBParameterGroups) {
        $firstPg = @($ReplicaInstance.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($firstPg) { $pgName = [string]$firstPg.DBParameterGroupName }
    }
    $ogName = ''
    if ($ReplicaInstance.PSObject.Properties['OptionGroupMemberships'] -and $ReplicaInstance.OptionGroupMemberships) {
        $firstOg = @($ReplicaInstance.OptionGroupMemberships | Where-Object { $_ -and $_.OptionGroupName }) | Select-Object -First 1
        if ($firstOg) { $ogName = [string]$firstOg.OptionGroupName }
    }
    $port = $null
    if ($ReplicaInstance.PSObject.Properties['Endpoint'] -and $ReplicaInstance.Endpoint -and $ReplicaInstance.Endpoint.Port) {
        $port = [int]$ReplicaInstance.Endpoint.Port
    } elseif ($ReplicaInstance.PSObject.Properties['DbInstancePort'] -and [int]$ReplicaInstance.DbInstancePort -gt 0) {
        $port = [int]$ReplicaInstance.DbInstancePort
    }

    $logExports = @()
    if ($ReplicaInstance.PSObject.Properties['EnabledCloudwatchLogsExports'] -and $ReplicaInstance.EnabledCloudwatchLogsExports) {
        $logExports = @($ReplicaInstance.EnabledCloudwatchLogsExports | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    }

    $normTags = @()
    foreach ($t in @($Tags | Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Key) })) {
        $normTags += [PSCustomObject][ordered]@{ Key = [string]$t.Key; Value = [string]$t.Value }
    }

    $piEnabled = [bool]($ReplicaInstance.PSObject.Properties['PerformanceInsightsEnabled'] -and $ReplicaInstance.PerformanceInsightsEnabled)
    $piKms = if ($ReplicaInstance.PSObject.Properties['PerformanceInsightsKMSKeyId']) { [string]$ReplicaInstance.PerformanceInsightsKMSKeyId } else { '' }
    $piRet = if ($ReplicaInstance.PSObject.Properties['PerformanceInsightsRetentionPeriod'] -and $ReplicaInstance.PerformanceInsightsRetentionPeriod) { [int]$ReplicaInstance.PerformanceInsightsRetentionPeriod } else { 0 }
    $monInt = if ($ReplicaInstance.PSObject.Properties['MonitoringInterval'] -and $ReplicaInstance.MonitoringInterval) { [int]$ReplicaInstance.MonitoringInterval } else { 0 }
    $monRole = if ($ReplicaInstance.PSObject.Properties['MonitoringRoleArn']) { [string]$ReplicaInstance.MonitoringRoleArn } else { '' }

    $cfg = [PSCustomObject][ordered]@{
        DBInstanceIdentifier                 = [string]$ReplicaInstance.DBInstanceIdentifier
        SourceDBInstanceIdentifier           = [string]$PrimaryInstance.DBInstanceIdentifier
        SourceDBInstanceArn                  = [string]$PrimaryInstance.DBInstanceArn
        Engine                               = [string]$ReplicaInstance.Engine
        EngineVersion                        = [string]$ReplicaInstance.EngineVersion
        DBInstanceClass                      = [string]$ReplicaInstance.DBInstanceClass
        LicenseModel                         = [string]$ReplicaInstance.LicenseModel
        AvailabilityZone                     = [string]$ReplicaInstance.AvailabilityZone
        MultiAZ                              = [bool]$ReplicaInstance.MultiAZ
        PubliclyAccessible                   = [bool]$ReplicaInstance.PubliclyAccessible
        Port                                 = $port
        NetworkType                          = $(if ($ReplicaInstance.PSObject.Properties['NetworkType'] -and $ReplicaInstance.NetworkType) { [string]$ReplicaInstance.NetworkType } else { '' })
        DBSubnetGroupName                    = $subnetGroup
        VpcId                                = $replicaVpc
        VpcSecurityGroupIds                  = @($sgIds)
        StorageType                          = [string]$ReplicaInstance.StorageType
        AllocatedStorage                     = $(if ($ReplicaInstance.AllocatedStorage) { [int]$ReplicaInstance.AllocatedStorage } else { 0 })
        MaxAllocatedStorage                  = $(if ($ReplicaInstance.PSObject.Properties['MaxAllocatedStorage'] -and $ReplicaInstance.MaxAllocatedStorage) { [int]$ReplicaInstance.MaxAllocatedStorage } else { 0 })
        Iops                                 = $(if ($ReplicaInstance.PSObject.Properties['Iops'] -and $ReplicaInstance.Iops) { [int]$ReplicaInstance.Iops } else { 0 })
        StorageThroughput                    = $(if ($ReplicaInstance.PSObject.Properties['StorageThroughput'] -and $ReplicaInstance.StorageThroughput) { [int]$ReplicaInstance.StorageThroughput } else { 0 })
        StorageEncrypted                     = [bool]$ReplicaInstance.StorageEncrypted
        KmsKeyId                             = $(if ($ReplicaInstance.PSObject.Properties['KmsKeyId']) { [string]$ReplicaInstance.KmsKeyId } else { '' })
        DedicatedLogVolume                   = [bool]($ReplicaInstance.PSObject.Properties['DedicatedLogVolume'] -and $ReplicaInstance.DedicatedLogVolume)
        DBParameterGroupName                 = $pgName
        OptionGroupName                      = $ogName
        AutoMinorVersionUpgrade              = [bool]$ReplicaInstance.AutoMinorVersionUpgrade
        CopyTagsToSnapshot                   = [bool]$ReplicaInstance.CopyTagsToSnapshot
        DeletionProtection                   = [bool]$ReplicaInstance.DeletionProtection
        IAMDatabaseAuthenticationEnabled     = [bool]$ReplicaInstance.IAMDatabaseAuthenticationEnabled
        CACertificateIdentifier              = $(if ($ReplicaInstance.PSObject.Properties['CACertificateIdentifier']) { [string]$ReplicaInstance.CACertificateIdentifier } else { '' })
        MonitoringInterval                   = $monInt
        MonitoringRoleArn                    = $monRole
        PerformanceInsightsEnabled           = $piEnabled
        PerformanceInsightsKMSKeyId          = $piKms
        PerformanceInsightsRetentionPeriod   = $piRet
        EnabledCloudwatchLogsExports         = @($logExports)
        BackupRetentionPeriod                = $(if ($ReplicaInstance.PSObject.Properties['BackupRetentionPeriod'] -and $null -ne $ReplicaInstance.BackupRetentionPeriod) { [int]$ReplicaInstance.BackupRetentionPeriod } else { 0 })
        PreferredBackupWindow                = $(if ($ReplicaInstance.PSObject.Properties['PreferredBackupWindow']) { [string]$ReplicaInstance.PreferredBackupWindow } else { '' })
        PreferredMaintenanceWindow           = $(if ($ReplicaInstance.PSObject.Properties['PreferredMaintenanceWindow']) { [string]$ReplicaInstance.PreferredMaintenanceWindow } else { '' })
        Tags                                 = @($normTags)
    }

    return [PSCustomObject][ordered]@{
        SchemaVersion        = 1
        Status               = 'BACKED_UP'
        SavedAtUtc           = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        Profile              = [string]$ProfileName
        AccountId            = [string]$AccountId
        PrimaryRegion        = [string]$PrimaryRegion
        ReplicaRegion        = [string]$ReplicaRegion
        IsCrossRegion        = $isCross
        PrimaryId            = [string]$PrimaryInstance.DBInstanceIdentifier
        PrimaryArn           = [string]$PrimaryInstance.DBInstanceArn
        PrimaryVpcId         = $primaryVpc
        PrimaryEngine        = [string]$PrimaryInstance.Engine
        PrimaryEngineVersion = [string]$PrimaryInstance.EngineVersion
        ReplicaId            = [string]$ReplicaInstance.DBInstanceIdentifier
        ReplicaArn           = [string]$ReplicaInstance.DBInstanceArn
        ReplicaVpcId         = $replicaVpc
        SameVpc              = $sameVpc
        BGDeploymentId       = $null
        BGDeploymentName     = $null
        DeletedAtUtc         = $null
        RecreatedAtUtc       = $null
        PostModifyPending    = $false
        PostModifyArgs       = @()
        PostModifyCompletedAtUtc = $null
        ReportMdPath         = $null
        ReportHtmlPath       = $null
        StatePath            = $null
        Config               = $cfg
    }
}

function global:Test-BGReadReplicaCreateSupportsParameterGroup {
    <#
    .DESCRIPTION
    Returns $true when AWS CreateDBInstanceReadReplica accepts --db-parameter-group-name for the given
    engine and cross-region mode. Per AWS RDS API docs, only Oracle, Db2, and cross-Region MySQL accept
    it at creation time; PostgreSQL, MariaDB, SQL Server, and same-Region MySQL reject it with
    InvalidParameterCombination (same-Region replicas automatically inherit the source's parameter group).
    #>
    param(
        [string]$Engine,
        [bool]$IsCrossRegion = $false
    )
    $e = ([string]$Engine).ToLowerInvariant()
    if ($e -like 'oracle*' -or $e -like 'db2*') { return $true }
    if ($e -eq 'mysql' -and $IsCrossRegion) { return $true }
    return $false
}

function global:Test-BGReadReplicaSupportsGp3CustomPerf {
    <#
    .DESCRIPTION
    Returns $true when AWS RDS allows specifying custom --iops / --storage-throughput for gp3 storage.
    Below the striping threshold (400 GiB for postgres/mysql/mariadb/db2, 200 GiB for oracle/sqlserver),
    gp3 uses fixed baseline 3000 IOPS / 125 MiB/s and AWS rejects explicit --iops / --storage-throughput.
    #>
    param(
        [string]$Engine,
        [int]$AllocatedStorage
    )
    if ($AllocatedStorage -le 0) { return $false }
    $e = ([string]$Engine).ToLowerInvariant()
    $threshold = if ($e -like 'oracle*' -or $e -like 'sqlserver*') { 200 } else { 400 }
    return ($AllocatedStorage -ge $threshold)
}

function global:Get-BGReadReplicaCreateArguments {
    <#
    .DESCRIPTION
    Builds the exact aws rds create-db-instance-read-replica argument list from a saved snapshot.
    Optional TargetParameterGroup / TargetOptionGroup override the saved groups (e.g. after a major upgrade).
    For cross-Region replicas AND same-Region replicas in a different VPC than the primary, uses the full
    source DB instance ARN and --source-region (AWS CLI v2 auto-generates PreSignedUrl), which AWS RDS
    requires to accept a DB subnet group belonging to another VPC.
    #>
    param(
        [Parameter(Mandatory = $true)]$Snapshot,
        [string]$TargetParameterGroup,
        [switch]$OmitParameterGroup,
        [string]$TargetOptionGroup,
        [switch]$OmitOptionGroup,
        [string]$ProfileName,
        [string]$SourceArn,
        [string]$PrimaryVpcId,
        [string]$ReplicaVpcId
    )
    $c = $Snapshot.Config
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$Snapshot.Profile }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }

    $isCross = [bool]$Snapshot.IsCrossRegion
    $effPrimaryVpc = if (-not [string]::IsNullOrWhiteSpace($PrimaryVpcId)) { $PrimaryVpcId }
                     elseif ($Snapshot.PSObject.Properties['PrimaryVpcId'] -and $Snapshot.PrimaryVpcId) { [string]$Snapshot.PrimaryVpcId }
                     else { '' }
    $effReplicaVpc = if (-not [string]::IsNullOrWhiteSpace($ReplicaVpcId)) { $ReplicaVpcId }
                     elseif ($c.PSObject.Properties['VpcId'] -and $c.VpcId) { [string]$c.VpcId }
                     elseif ($Snapshot.PSObject.Properties['ReplicaVpcId'] -and $Snapshot.ReplicaVpcId) { [string]$Snapshot.ReplicaVpcId }
                     else { '' }
    $isDiffVpc = [bool]((-not $isCross) -and $effPrimaryVpc -and $effReplicaVpc -and ($effPrimaryVpc -ine $effReplicaVpc))
    $effSourceArn = if (-not [string]::IsNullOrWhiteSpace($SourceArn)) { $SourceArn }
                    elseif ($c.PSObject.Properties['SourceDBInstanceArn'] -and $c.SourceDBInstanceArn) { [string]$c.SourceDBInstanceArn }
                    elseif ($Snapshot.PSObject.Properties['PrimaryArn'] -and $Snapshot.PrimaryArn) { [string]$Snapshot.PrimaryArn }
                    else { '' }
    $useSourceArn = ($isCross -or $isDiffVpc)
    $srcParam = if ($useSourceArn -and $effSourceArn) { $effSourceArn } else { [string]$Snapshot.PrimaryId }
    $srcReg = if ($Snapshot.PSObject.Properties['PrimaryRegion'] -and $Snapshot.PrimaryRegion) { [string]$Snapshot.PrimaryRegion } else { '' }
    if (-not $srcReg -and $effSourceArn -match '^arn:[^:]+:rds:([^:]+):') { $srcReg = $Matches[1] }

    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('rds', 'create-db-instance-read-replica',
        '--db-instance-identifier', [string]$c.DBInstanceIdentifier,
        '--source-db-instance-identifier', $srcParam)) { $a.Add($x) }
    if ($useSourceArn -and $srcReg) {
        $a.Add('--source-region'); $a.Add($srcReg)
    }

    if ($c.DBInstanceClass) { $a.Add('--db-instance-class'); $a.Add([string]$c.DBInstanceClass) }
    if ([bool]$c.MultiAZ) {
        $a.Add('--multi-az')
    } else {
        $a.Add('--no-multi-az')
        if ($c.AvailabilityZone) { $a.Add('--availability-zone'); $a.Add([string]$c.AvailabilityZone) }
    }
    $a.Add($(if ([bool]$c.PubliclyAccessible) { '--publicly-accessible' } else { '--no-publicly-accessible' }))
    if ($null -ne $c.Port -and [int]$c.Port -gt 0) { $a.Add('--port'); $a.Add([string]$c.Port) }
    if ($c.DBSubnetGroupName) { $a.Add('--db-subnet-group-name'); $a.Add([string]$c.DBSubnetGroupName) }
    $sgs = @($c.VpcSecurityGroupIds | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($sgs.Count -gt 0) {
        $a.Add('--vpc-security-group-ids')
        foreach ($sg in $sgs) { $a.Add([string]$sg) }
    }
    if ($c.NetworkType) { $a.Add('--network-type'); $a.Add([string]$c.NetworkType) }
    if ($c.StorageType) { $a.Add('--storage-type'); $a.Add([string]$c.StorageType) }
    $isGp3 = ([string]$c.StorageType -ieq 'gp3')
    $allowGp3Perf = if ($isGp3) { Test-BGReadReplicaSupportsGp3CustomPerf -Engine ([string]$c.Engine) -AllocatedStorage ([int]$c.AllocatedStorage) } else { $true }
    if ($c.Iops -and [int]$c.Iops -gt 0 -and (-not $isGp3 -or $allowGp3Perf)) {
        $a.Add('--iops'); $a.Add([string][int]$c.Iops)
    }
    if ($isGp3 -and $allowGp3Perf -and $c.StorageThroughput -and [int]$c.StorageThroughput -gt 0) {
        $a.Add('--storage-throughput'); $a.Add([string][int]$c.StorageThroughput)
    }
    if ($c.MaxAllocatedStorage -and [int]$c.MaxAllocatedStorage -gt 0) {
        $a.Add('--max-allocated-storage'); $a.Add([string][int]$c.MaxAllocatedStorage)
    }
    # AWS: same-region encrypted read replicas inherit the source KMS key automatically and must not pass --kms-key-id.
    if ($Snapshot.IsCrossRegion -and [bool]$c.StorageEncrypted -and $c.KmsKeyId) {
        $a.Add('--kms-key-id'); $a.Add([string]$c.KmsKeyId)
    }
    if ([bool]$c.DedicatedLogVolume) { $a.Add('--dedicated-log-volume') }

    if (-not $OmitParameterGroup -and (Test-BGReadReplicaCreateSupportsParameterGroup -Engine ([string]$c.Engine) -IsCrossRegion ([bool]$Snapshot.IsCrossRegion))) {
        $pg = if (-not [string]::IsNullOrWhiteSpace($TargetParameterGroup)) { $TargetParameterGroup } else { [string]$c.DBParameterGroupName }
        if ($pg) { $a.Add('--db-parameter-group-name'); $a.Add($pg) }
    }

    if (-not $OmitOptionGroup) {
        $og = if (-not [string]::IsNullOrWhiteSpace($TargetOptionGroup)) { $TargetOptionGroup } else { [string]$c.OptionGroupName }
        if ($og -and $og -notmatch '^default:') { $a.Add('--option-group-name'); $a.Add($og) }
    }

    $a.Add($(if ([bool]$c.AutoMinorVersionUpgrade) { '--auto-minor-version-upgrade' } else { '--no-auto-minor-version-upgrade' }))
    $a.Add($(if ([bool]$c.CopyTagsToSnapshot) { '--copy-tags-to-snapshot' } else { '--no-copy-tags-to-snapshot' }))
    $a.Add($(if ([bool]$c.DeletionProtection) { '--deletion-protection' } else { '--no-deletion-protection' }))
    $a.Add($(if ([bool]$c.IAMDatabaseAuthenticationEnabled) { '--enable-iam-database-authentication' } else { '--no-enable-iam-database-authentication' }))
    # CA at create time: otherwise the replica gets the region default (rds-ca-rsa2048-g1) until the post-modify runs.
    if ($c.CACertificateIdentifier) { $a.Add('--ca-certificate-identifier'); $a.Add([string]$c.CACertificateIdentifier) }

    if ($c.MonitoringInterval -and [int]$c.MonitoringInterval -gt 0) {
        $a.Add('--monitoring-interval'); $a.Add([string][int]$c.MonitoringInterval)
        if ($c.MonitoringRoleArn) { $a.Add('--monitoring-role-arn'); $a.Add([string]$c.MonitoringRoleArn) }
    }
    if ([bool]$c.PerformanceInsightsEnabled) {
        $a.Add('--enable-performance-insights')
        if ($c.PerformanceInsightsKMSKeyId) { $a.Add('--performance-insights-kms-key-id'); $a.Add([string]$c.PerformanceInsightsKMSKeyId) }
        if ($c.PerformanceInsightsRetentionPeriod -and [int]$c.PerformanceInsightsRetentionPeriod -gt 0) {
            $a.Add('--performance-insights-retention-period'); $a.Add([string][int]$c.PerformanceInsightsRetentionPeriod)
        }
    }
    $logs = @($c.EnabledCloudwatchLogsExports | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($logs.Count -gt 0) {
        $a.Add('--enable-cloudwatch-logs-exports')
        foreach ($lg in $logs) { $a.Add([string]$lg) }
    }
    $tags = @($c.Tags | Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Key) })
    if ($tags.Count -gt 0) {
        $a.Add('--tags')
        foreach ($t in $tags) { $a.Add("Key=$($t.Key),Value=$($t.Value)") }
    }

    if ($ProfileName) { $a.Add('--profile'); $a.Add($ProfileName) }
    $reg = if ($Snapshot.ReplicaRegion) { [string]$Snapshot.ReplicaRegion } else { [string]$Snapshot.PrimaryRegion }
    if ($reg) { $a.Add('--region'); $a.Add($reg) }
    return $a.ToArray()
}

function global:Get-BGReadReplicaPostModifyArguments {
    <#
    .DESCRIPTION
    Returns an aws rds modify-db-instance argument list for settings that create-db-instance-read-replica
    cannot set at creation time (maintenance window, backup retention/window, CA certificate, and DB parameter
    group when AWS forbids specifying it during creation and it differs from the inherited group). Returns @()
    when no post-create modify is needed.
    #>
    param(
        [Parameter(Mandatory = $true)]$Snapshot,
        [string]$ProfileName,
        [string]$TargetParameterGroup,
        [switch]$OmitParameterGroup,
        [string]$PrimaryParameterGroup
    )
    $c = $Snapshot.Config
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$Snapshot.Profile }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }

    $extra = New-Object System.Collections.Generic.List[string]
    if (-not $OmitParameterGroup -and -not (Test-BGReadReplicaCreateSupportsParameterGroup -Engine ([string]$c.Engine) -IsCrossRegion ([bool]$Snapshot.IsCrossRegion))) {
        $pg = if (-not [string]::IsNullOrWhiteSpace($TargetParameterGroup)) { $TargetParameterGroup } else { [string]$c.DBParameterGroupName }
        $needsPostPg = $false
        if ($pg) {
            if ([bool]$Snapshot.IsCrossRegion) {
                if ($pg -notmatch '^default\.') { $needsPostPg = $true }
            } elseif (-not [string]::IsNullOrWhiteSpace($PrimaryParameterGroup)) {
                if ($pg -ine $PrimaryParameterGroup) { $needsPostPg = $true }
            }
        }
        if ($needsPostPg) {
            $extra.Add('--db-parameter-group-name'); $extra.Add($pg)
        }
    }
    if ($c.PreferredMaintenanceWindow) {
        $extra.Add('--preferred-maintenance-window'); $extra.Add([string]$c.PreferredMaintenanceWindow)
    }
    if ($null -ne $c.BackupRetentionPeriod -and [int]$c.BackupRetentionPeriod -gt 0) {
        $extra.Add('--backup-retention-period'); $extra.Add([string][int]$c.BackupRetentionPeriod)
    }
    if ($c.PreferredBackupWindow) {
        $extra.Add('--preferred-backup-window'); $extra.Add([string]$c.PreferredBackupWindow)
    }
    if ($c.CACertificateIdentifier) {
        $extra.Add('--ca-certificate-identifier'); $extra.Add([string]$c.CACertificateIdentifier)
    }
    if ($extra.Count -eq 0) { return @() }

    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('rds', 'modify-db-instance', '--db-instance-identifier', [string]$c.DBInstanceIdentifier)) { $a.Add($x) }
    foreach ($x in $extra) { $a.Add($x) }
    $a.Add('--apply-immediately')
    if ($ProfileName) { $a.Add('--profile'); $a.Add($ProfileName) }
    $reg = if ($Snapshot.ReplicaRegion) { [string]$Snapshot.ReplicaRegion } else { [string]$Snapshot.PrimaryRegion }
    if ($reg) { $a.Add('--region'); $a.Add($reg) }
    return $a.ToArray()
}

function global:Get-BGReadReplicaPendingModifyArgs {
    <#
    .DESCRIPTION
    Returns the pending post-create modify-db-instance argument array for a saved Read Replica record,
    or @() when no post-create modify is pending. Supports both records that saved PostModifyArgs
    explicitly and older records that only have PostModifyPending = $true.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [string]$ProfileName
    )
    if (-not $Record) { return @() }
    $st = [string]$Record.Status
    if ($st -eq 'DISMISSED' -or $st -eq 'DELETED_PRE_BG' -or $st -eq 'BACKED_UP') { return @() }
    $isPending = ($st -eq 'AWAITING_POST_MODIFY') -or ($Record.PSObject.Properties['PostModifyPending'] -and [bool]$Record.PostModifyPending)
    if (-not $isPending) { return @() }

    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }
    $saved = @()
    if ($Record.PSObject.Properties['PostModifyArgs'] -and $Record.PostModifyArgs) {
        $saved = @($Record.PostModifyArgs | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    }
    if ($saved.Count -gt 0) {
        if ($ProfileName) {
            $out = New-Object System.Collections.Generic.List[string]
            $hasProf = $false
            for ($i = 0; $i -lt $saved.Count; $i++) {
                if ($saved[$i] -eq '--profile' -and ($i + 1) -lt $saved.Count) {
                    $out.Add('--profile'); $out.Add($ProfileName); $hasProf = $true; $i++
                } else {
                    $out.Add($saved[$i])
                }
            }
            if (-not $hasProf) { $out.Add('--profile'); $out.Add($ProfileName) }
            return $out.ToArray()
        }
        return $saved
    }

    # Backward compatibility for records created before PostModifyArgs existed
    return @(Get-BGReadReplicaPostModifyArguments -Snapshot $Record -ProfileName $ProfileName)
}

function global:Export-BGReadReplicaClientReport {
    <#
    .DESCRIPTION
    Documents all Read Replica settings as client reports (.md + .html) in the reports folder and saves
    the machine state .json in logs\read_replicas\. Updates ReportMdPath, ReportHtmlPath, StatePath on
    the snapshot and returns paths.
    #>
    param(
        [Parameter(Mandatory = $true)]$Snapshot,
        [datetime]$Now = (Get-Date)
    )
    $repDir = Get-ExportReportsDirectory
    if (-not (Test-Path -LiteralPath $repDir)) { New-Item -ItemType Directory -Path $repDir -Force | Out-Null }

    $baseName = Get-ExportFileBaseName -DefaultFileName ("ReadReplicaConfig_" + [string]$Snapshot.ReplicaId) -Now $Now
    $mdPath = Join-Path $repDir "$baseName.md"
    $htmlPath = Join-Path $repDir "$baseName.html"

    $c = $Snapshot.Config
    $vpcStatus = if ($Snapshot.IsCrossRegion) { "CROSS-REGION ($($Snapshot.PrimaryRegion) -> $($Snapshot.ReplicaRegion))" }
                 elseif ($Snapshot.SameVpc) { "SAME VPC ($($Snapshot.ReplicaVpcId))" }
                 else { "DIFFERENT VPC (Primary: $($Snapshot.PrimaryVpcId) vs Replica: $($Snapshot.ReplicaVpcId))" }

    $rows = New-Object System.Collections.Generic.List[object]
    $addRow = {
        param([string]$Sec, [string]$Key, $Val)
        $txt = if ($null -eq $Val) { '' }
               elseif ($Val -is [array]) { (@($Val) -join ', ') }
               else { [string]$Val }
        $rows.Add([PSCustomObject][ordered]@{ Section = $Sec; Setting = $Key; Value = $txt })
    }

    & $addRow 'Overview' 'Saved At (UTC)' $Snapshot.SavedAtUtc
    & $addRow 'Overview' 'AWS Profile / Account' "$($Snapshot.Profile) ($($Snapshot.AccountId))"
    & $addRow 'Overview' 'Primary DB Instance' "$($Snapshot.PrimaryId) ($($Snapshot.PrimaryEngine) $($Snapshot.PrimaryEngineVersion), region $($Snapshot.PrimaryRegion))"
    & $addRow 'Overview' 'Read Replica ID' $Snapshot.ReplicaId
    & $addRow 'Overview' 'Read Replica ARN' $Snapshot.ReplicaArn
    & $addRow 'Overview' 'VPC / Region Alignment' $vpcStatus
    & $addRow 'Compute & Network' 'DB Instance Class' $c.DBInstanceClass
    & $addRow 'Compute & Network' 'Engine / Version' "$($c.Engine) $($c.EngineVersion)"
    & $addRow 'Compute & Network' 'License Model' $c.LicenseModel
    & $addRow 'Compute & Network' 'Availability Zone' $c.AvailabilityZone
    & $addRow 'Compute & Network' 'Multi-AZ' $c.MultiAZ
    & $addRow 'Compute & Network' 'Publicly Accessible' $c.PubliclyAccessible
    & $addRow 'Compute & Network' 'Port' $c.Port
    & $addRow 'Compute & Network' 'Network Type' $c.NetworkType
    & $addRow 'Compute & Network' 'DB Subnet Group' $c.DBSubnetGroupName
    & $addRow 'Compute & Network' 'VPC ID' $c.VpcId
    & $addRow 'Compute & Network' 'VPC Security Groups' @($c.VpcSecurityGroupIds)
    & $addRow 'Storage & Encryption' 'Storage Type' $c.StorageType
    & $addRow 'Storage & Encryption' 'Allocated Storage (GiB)' $c.AllocatedStorage
    & $addRow 'Storage & Encryption' 'Max Allocated Storage (GiB)' $c.MaxAllocatedStorage
    & $addRow 'Storage & Encryption' 'IOPS' $c.Iops
    & $addRow 'Storage & Encryption' 'Storage Throughput (MiB/s)' $c.StorageThroughput
    & $addRow 'Storage & Encryption' 'Storage Encrypted' $c.StorageEncrypted
    & $addRow 'Storage & Encryption' 'KMS Key ID' $c.KmsKeyId
    & $addRow 'Storage & Encryption' 'Dedicated Log Volume' $c.DedicatedLogVolume
    & $addRow 'Groups & Security' 'DB Parameter Group' $c.DBParameterGroupName
    & $addRow 'Groups & Security' 'Option Group' $c.OptionGroupName
    & $addRow 'Groups & Security' 'Deletion Protection' $c.DeletionProtection
    & $addRow 'Groups & Security' 'Auto Minor Version Upgrade' $c.AutoMinorVersionUpgrade
    & $addRow 'Groups & Security' 'Copy Tags to Snapshot' $c.CopyTagsToSnapshot
    & $addRow 'Groups & Security' 'IAM DB Authentication' $c.IAMDatabaseAuthenticationEnabled
    & $addRow 'Groups & Security' 'CA Certificate' $c.CACertificateIdentifier
    & $addRow 'Backup & Maintenance' 'Backup Retention Period (days)' $c.BackupRetentionPeriod
    & $addRow 'Backup & Maintenance' 'Preferred Backup Window' $c.PreferredBackupWindow
    & $addRow 'Backup & Maintenance' 'Preferred Maintenance Window' $c.PreferredMaintenanceWindow
    & $addRow 'Monitoring & Logs' 'Enhanced Monitoring Interval (s)' $c.MonitoringInterval
    & $addRow 'Monitoring & Logs' 'Monitoring Role ARN' $c.MonitoringRoleArn
    & $addRow 'Monitoring & Logs' 'Performance Insights Enabled' $c.PerformanceInsightsEnabled
    & $addRow 'Monitoring & Logs' 'Performance Insights KMS Key' $c.PerformanceInsightsKMSKeyId
    & $addRow 'Monitoring & Logs' 'Performance Insights Retention (days)' $c.PerformanceInsightsRetentionPeriod
    & $addRow 'Monitoring & Logs' 'CloudWatch Log Exports' @($c.EnabledCloudwatchLogsExports)
    if (@($c.Tags).Count -gt 0) {
        foreach ($t in @($c.Tags)) { & $addRow 'Tags' ([string]$t.Key) ([string]$t.Value) }
    } else {
        & $addRow 'Tags' '(none)' ''
    }

    $createCmd = Format-AwsCommand -Arguments (Get-BGReadReplicaCreateArguments -Snapshot $Snapshot)
    $modifyArgs = @(Get-BGReadReplicaPostModifyArguments -Snapshot $Snapshot)
    $modifyCmd = if ($modifyArgs.Count -gt 0) { Format-AwsCommand -Arguments $modifyArgs } else { '' }

    $md = New-Object System.Collections.Generic.List[string]
    $md.Add("# Read Replica Configuration Report: $($Snapshot.ReplicaId)")
    $md.Add('')
    $md.Add("Pre-Blue/Green configuration backup for Read Replica **$($Snapshot.ReplicaId)** (source primary: **$($Snapshot.PrimaryId)**).")
    $md.Add('')
    $md.Add('## Configuration')
    $md.Add('')
    $md.Add('| Section | Setting | Value |')
    $md.Add('|---|---|---|')
    foreach ($r in $rows) {
        $v = ([string]$r.Value) -replace '\|', '/'
        $md.Add("| $($r.Section) | $($r.Setting) | $v |")
    }
    $md.Add('')
    $md.Add('## Planned Recreation Command (after Blue/Green switchover & cleanup)')
    $md.Add('')
    $md.Add('```bash')
    $md.Add($createCmd)
    $md.Add('```')
    if ($modifyCmd) {
        $md.Add('')
        $md.Add('### Optional Post-Create Modify (once replica is `available`)')
        $md.Add('')
        $md.Add('```bash')
        $md.Add($modifyCmd)
        $md.Add('```')
    }
    Write-AtomicTextFile -Path $mdPath -Text (($md -join "`r`n") + "`r`n")

    $htmlTitle = "Read Replica Configuration Report - $($Snapshot.ReplicaId) (Primary: $($Snapshot.PrimaryId))"
    $html = ConvertTo-ExportHtml -Data $rows.ToArray() -Title $htmlTitle
    Write-AtomicTextFile -Path $htmlPath -Text $html

    $stateDir = Get-BGReadReplicaStateDir
    $stamp = $Now.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
    $stateFile = Get-ExportSafeFileName -Name ("$($Snapshot.Profile)_$($Snapshot.PrimaryId)_$($Snapshot.ReplicaId)_$stamp")
    $statePath = Join-Path $stateDir "$stateFile.json"

    $Snapshot.ReportMdPath = $mdPath
    $Snapshot.ReportHtmlPath = $htmlPath
    $Snapshot.StatePath = $statePath
    Save-BGReadReplicaRecord -Record $Snapshot -Path $statePath | Out-Null

    return [PSCustomObject]@{
        MdPath    = $mdPath
        HtmlPath  = $htmlPath
        StatePath = $statePath
        Snapshot  = $Snapshot
    }
}

