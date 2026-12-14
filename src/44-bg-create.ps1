# --- CREATE BLUE/GREEN DEPLOYMENT (wizard) ---
# Flow: source -> target engine version -> parameter group(s) -> change number / name -> advanced options
#       -> pre-flight checks (17-BG-Preflight.ps1) -> SSG-MONITORING toggle (M) -> summary + typed
#       confirmation -> create (Invoke-AwsJson: audit, dry-run, SSO login, throttling retries).
# Engine data: ONE Get-EngineVersionInfo for the source version (upgrade targets + family), ONE
# Get-EngineFamilyMap for the engine (family of every target), parameter groups only for the family that
# is needed. At most ONE background job (family-map prefetch while the source is picked); it is removed
# on every exit path (try/finally).
# Aurora: when the selected instance is an Aurora cluster member, the Blue/Green source is the CLUSTER.

function global:Get-BGCreateSupportedEngines {
    # Engines supported by RDS Blue/Green deployments.
    return @('mysql', 'mariadb', 'postgres', 'aurora-mysql', 'aurora-postgresql')
}

# --- DEPLOYMENT NAME (CreateBlueGreenDeployment: 1-60 characters, ^[a-zA-Z](-?[a-zA-Z0-9]+)*$) ---

function global:Get-BGCreateNameError {
    <#
    .DESCRIPTION
    Validates a Blue/Green deployment name against the API constraints: 1-60 characters, starts with a
    letter, only letters, digits and single hyphens, no hyphen at the end.
    Returns $null when the name is valid, otherwise a short English reason.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return 'the name is empty' }
    if ($Name.Length -gt 60) { return "the name is too long ($($Name.Length) characters, maximum 60)" }
    if ($Name -cnotmatch '^[A-Za-z]') { return 'the name must start with a letter' }
    $bad = [regex]::Match($Name, '[^A-Za-z0-9-]')
    if ($bad.Success) {
        $c = $bad.Value
        $shown = if ([char]::IsControl($c, 0) -or [char]::IsWhiteSpace($c, 0)) { 'U+{0:X4}' -f [int][char]$c } else { "'$c'" }
        return "invalid character $shown (only letters, digits and hyphens are allowed)"
    }
    if ($Name.Contains('--')) { return "the name must not contain two hyphens in a row ('--')" }
    if ($Name.EndsWith('-')) { return 'the name must not end with a hyphen' }
    # Unambiguous equivalent of the API pattern (the nested quantifier of the original backtracks exponentially)
    if ($Name -cnotmatch '^[A-Za-z][A-Za-z0-9]*(-[A-Za-z0-9]+)*\z') { return 'the name does not match the required pattern' }
    return $null
}

function global:Test-BGCreateDeploymentName {
    # $true when the name satisfies the CreateBlueGreenDeployment constraints (see Get-BGCreateNameError).
    param([AllowNull()][AllowEmptyString()][string]$Name)
    return ($null -eq (Get-BGCreateNameError -Name $Name))
}

function global:ConvertTo-BGCreateNamePart {
    <#
    .DESCRIPTION
    Sanitises free text (change number, identifier) for use inside a deployment name: letters and digits
    are kept, every other character becomes a hyphen, repeated hyphens are collapsed, leading/trailing
    hyphens are removed. 'JIRA_123' -> 'JIRA-123', ' CHG 1/2 ' -> 'CHG-1-2', '___' -> ''.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $s = [regex]::Replace($Text.Trim(), '[^A-Za-z0-9-]', '-')
    $s = [regex]::Replace($s, '-{2,}', '-')
    return $s.Trim('-')
}

function global:Get-BGCreateDefaultName {
    <#
    .DESCRIPTION
    Default deployment name 'bg-deployment-<source>[-<change>]' limited to -MaxLength (60) characters.
    The source part is truncated first so the change suffix survives; the result never ends with a hyphen
    and always passes Get-BGCreateNameError.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceId,
        [AllowNull()][AllowEmptyString()][string]$Change,
        [int]$MaxLength = 60
    )
    $prefix = 'bg-deployment-'
    $src = ConvertTo-BGCreateNamePart -Text $SourceId
    if (-not $src) { $src = 'db' }
    $suffix = ConvertTo-BGCreateNamePart -Text $Change
    $tail = if ($suffix) { "-$suffix" } else { '' }
    $room = $MaxLength - $prefix.Length - $tail.Length
    if ($room -ge 1) {
        if ($src.Length -gt $room) { $src = $src.Substring(0, $room).TrimEnd('-') }
        return "$prefix$src$tail"
    }
    # A change number this long cannot be kept whole: keep a short source part and cut the change.
    $src = $src.Substring(0, [math]::Min(8, $src.Length)).TrimEnd('-')
    $name = "$prefix$src$tail"
    if ($name.Length -gt $MaxLength) { $name = $name.Substring(0, $MaxLength) }
    return $name.TrimEnd('-')
}

function global:Get-BGCreateFreeName {
    # Get-BGCreateDefaultName that is not in -ExistingNames: '<change>-2' ... '<change>-99' on a collision.
    param(
        [Parameter(Mandatory = $true)][string]$SourceId,
        [AllowNull()][AllowEmptyString()][string]$Change,
        [AllowNull()][string[]]$ExistingNames
    )
    $name = Get-BGCreateDefaultName -SourceId $SourceId -Change $Change
    if (-not $ExistingNames -or $ExistingNames -notcontains $name) { return $name }
    for ($n = 2; $n -le 99; $n++) {
        $alt = Get-BGCreateDefaultName -SourceId $SourceId -Change ((@($Change, "$n") | Where-Object { $_ }) -join '-')
        if ($ExistingNames -notcontains $alt) { return $alt }
    }
    return $name
}

function global:ConvertTo-BGCreateTagValue {
    <#
    .DESCRIPTION
    Change number as a tag value that is safe in the CLI shorthand syntax (Key=Change,Value=...):
    letters, digits and _ . : / + @ - are kept, anything else (spaces, commas, quotes, '=') becomes '-'.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $s = [regex]::Replace($Text.Trim(), '[^A-Za-z0-9_.:/+@-]', '-')
    $s = [regex]::Replace($s, '-{2,}', '-').Trim('-')
    if ($s.Length -gt 256) { $s = $s.Substring(0, 256) }
    return $s
}

# --- PLAN (everything that will be sent) ---

function global:New-BGCreatePlan {
    return [PSCustomObject]@{
        Name                          = $null
        SourceId                      = $null    # instance id, or the cluster id for Aurora (tracking SourceDB)
        SourceArn                     = $null    # --source (DB instance ARN or Aurora cluster ARN)
        InstanceId                    = $null    # the selected DB instance
        IsAurora                      = $false
        ClusterId                     = $null
        Engine                        = $null
        CurrentVersion                = $null
        TargetVersion                 = $null
        IsMajorUpgrade                = $false
        CurrentFamily                 = $null
        TargetFamily                  = $null
        CurrentParameterGroup         = $null
        TargetParameterGroup          = $null
        CurrentClusterParameterGroup  = $null
        TargetClusterParameterGroup   = $null
        CurrentInstanceClass          = $null
        TargetInstanceClass           = $null
        CurrentStorageType            = $null
        TargetStorageType             = $null
        CurrentAllocatedStorage       = $null
        TargetAllocatedStorage        = $null
        CurrentIops                   = $null
        TargetIops                    = $null
        CurrentStorageThroughput      = $null
        TargetStorageThroughput       = $null
        StorageConfigUpgradeAvailable = $false
        UpgradeStorageConfig          = $false
        MasterSecretArn               = $null
        ChangeNumber                  = $null
        ChangeTag                     = $null
    }
}

function global:Initialize-BGCreatePlan {
    <#
    .DESCRIPTION
    Builds the wizard plan for a selected DB instance. For an Aurora cluster member the Blue/Green
    source is the CLUSTER: describe-db-clusters gives its ARN, engine version and cluster parameter
    group. Throws on API errors (the caller reports them).
    #>
    param([Parameter(Mandatory = $true)]$Instance)
    $plan = New-BGCreatePlan
    $engine = "$($Instance.Engine)".Trim().ToLowerInvariant()
    $clusterId = "$($Instance.DBClusterIdentifier)".Trim()
    $plan.InstanceId = [string]$Instance.DBInstanceIdentifier
    $plan.SourceId = $plan.InstanceId
    $plan.SourceArn = [string]$Instance.DBInstanceArn
    $plan.Engine = $engine
    $plan.CurrentVersion = "$($Instance.EngineVersion)".Trim()
    $pg = @(@($Instance.DBParameterGroups) | Where-Object { $_ -and $_.DBParameterGroupName })[0]
    if ($pg) { $plan.CurrentParameterGroup = "$($pg.DBParameterGroupName)".Trim() }
    $plan.CurrentInstanceClass = [string]$Instance.DBInstanceClass
    $plan.CurrentStorageType = [string]$Instance.StorageType
    $plan.CurrentAllocatedStorage = $Instance.AllocatedStorage
    $plan.CurrentIops = $Instance.Iops
    $plan.CurrentStorageThroughput = $Instance.StorageThroughput
    $plan.StorageConfigUpgradeAvailable = ($Instance.IsStorageConfigUpgradeAvailable -eq $true)
    $secArn = Get-RdsMasterSecretArn -Resource $Instance
    if ($secArn) { $plan.MasterSecretArn = $secArn }
    if ($clusterId) { $plan.ClusterId = $clusterId }
    if ($engine -like 'aurora*' -and $clusterId) {
        $plan.IsAurora = $true
        $data = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--db-cluster-identifier', $clusterId, '--profile', $global:AWSProfile)
        $cluster = $null
        if ($data -and $data.DBClusters) { $cluster = @($data.DBClusters)[0] }
        if (-not $cluster) { throw "DB cluster '$clusterId' was not found." }
        if (-not $cluster.DBClusterArn) { throw "describe-db-clusters returned no ARN for '$clusterId'." }
        $plan.SourceId = $clusterId
        $plan.SourceArn = [string]$cluster.DBClusterArn
        if ($cluster.Engine) { $plan.Engine = "$($cluster.Engine)".Trim().ToLowerInvariant() }
        if ($cluster.EngineVersion) { $plan.CurrentVersion = "$($cluster.EngineVersion)".Trim() }
        $plan.CurrentClusterParameterGroup = [string]$cluster.DBClusterParameterGroup
        $cSecArn = Get-RdsMasterSecretArn -Resource $cluster
        if ($cSecArn) { $plan.MasterSecretArn = $cSecArn }
    }
    if (-not $plan.SourceArn) { $plan.SourceArn = $plan.SourceId }
    return $plan
}

function global:Get-BGCreateTags {
    # Tags are managed by Terraform: none are sent (AWS would put them on the green resources). Kept as the single place to change that.
    param([Parameter(Mandatory = $true)]$Plan)
    return @()
}

function global:Get-BGCreateCommandArguments {
    <#
    .DESCRIPTION
    The exact 'aws rds create-blue-green-deployment' argument list for a plan. Instance class and storage
    options are never sent for Aurora (the API does not accept them for clusters).
    #>
    param([Parameter(Mandatory = $true)]$Plan)
    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('rds', 'create-blue-green-deployment', '--blue-green-deployment-name', $Plan.Name, '--source', $Plan.SourceArn)) { $a.Add([string]$x) }
    if ($Plan.TargetVersion) { $a.Add('--target-engine-version'); $a.Add([string]$Plan.TargetVersion) }
    if ($Plan.TargetParameterGroup) { $a.Add('--target-db-parameter-group-name'); $a.Add([string]$Plan.TargetParameterGroup) }
    if ($Plan.IsAurora) {
        if ($Plan.TargetClusterParameterGroup) { $a.Add('--target-db-cluster-parameter-group-name'); $a.Add([string]$Plan.TargetClusterParameterGroup) }
    } else {
        if ($Plan.TargetInstanceClass) { $a.Add('--target-db-instance-class'); $a.Add([string]$Plan.TargetInstanceClass) }
        if ($Plan.TargetStorageType) { $a.Add('--target-storage-type'); $a.Add([string]$Plan.TargetStorageType) }
        if ($Plan.TargetAllocatedStorage) { $a.Add('--target-allocated-storage'); $a.Add([string]$Plan.TargetAllocatedStorage) }
        if ($Plan.TargetIops) { $a.Add('--target-iops'); $a.Add([string]$Plan.TargetIops) }
        if ($Plan.TargetStorageThroughput) { $a.Add('--target-storage-throughput'); $a.Add([string]$Plan.TargetStorageThroughput) }
        if ($Plan.UpgradeStorageConfig) { $a.Add('--upgrade-target-storage-config') }
    }
    $tagList = @(Get-BGCreateTags -Plan $Plan)
    if ($tagList.Count -gt 0) { $a.Add('--tags'); foreach ($t in $tagList) { $a.Add([string]$t) } }
    $a.Add('--profile'); $a.Add([string]$global:AWSProfile)
    return $a.ToArray()
}

# --- BACKGROUND PREFETCH (at most one job) ---

function global:Start-BGCreatePrefetchJob {
    <#
    .DESCRIPTION
    Starts ONE background job while the user picks the source: the version -> parameter group family map
    of every supported engine in the list (one describe-db-engine-versions call per engine).
    Returns the job or $null. The caller must remove it (Remove-BGCreatePrefetchJob) on every exit path.
    #>
    param([object[]]$Instances)
    if (-not $global:AWSProfile) { return $null }
    $supported = @(Get-BGCreateSupportedEngines)
    $engines = @(@($Instances) | Where-Object { $_ } | ForEach-Object { "$($_.Engine)".Trim().ToLowerInvariant() } |
        Where-Object { $supported -contains $_ } | Sort-Object -Unique)
    # Skip engines already warm in the 24 h disk cache (avoid redundant background --include-all calls on Wi-Fi)
    $engines = @($engines | Where-Object {
        $df = Get-EngineFamilyCacheFile -Engine $_
        -not ($df -and (Test-Path -LiteralPath $df) -and ((Get-Date) - (Get-Item -LiteralPath $df).LastWriteTime).TotalHours -lt 24)
    })
    if ($engines.Count -eq 0) { return $null }
    if ($global:SsoNeedsRefresh) { return $null }
    try {
        return Start-BackgroundJob -ScriptBlock {
            param($EngineList, $ProfileName, $RegionName)
            $ErrorActionPreference = 'Continue'
            foreach ($eng in @("$EngineList" -split ',')) {
                if (-not $eng) { continue }
                try {
                    $a = @('rds', 'describe-db-engine-versions', '--engine', $eng, '--include-all', '--query', 'DBEngineVersions[].{V:EngineVersion,F:DBParameterGroupFamily}', '--output', 'json', '--no-cli-pager', '--profile', $ProfileName)
                    if ($RegionName) { $a += @('--region', $RegionName) }
                    $out = & aws @a 2>$null
                    if ($LASTEXITCODE -eq 0) { [PSCustomObject]@{ Engine = $eng; Json = (@($out) -join "`n") } }
                } catch { Write-RdsIgnored $_ }
            }
        } -ArgumentList @(($engines -join ','), [string]$global:AWSProfile, [string]$global:AWSRegion)
    } catch {
        return $null
    }
}

function global:Receive-BGCreatePrefetch {
    <#
    .DESCRIPTION
    Harvests the prefetch job: returns the EngineVersion -> family hashtable for -Engine, or $null when the
    job failed / did not finish within -TimeoutSeconds / has no data for that engine. Does not remove the job.
    #>
    param($Job, [string]$Engine, [int]$TimeoutSeconds = 5)
    if (-not $Job) { return $null }
    try {
        # The job emits one result per engine as it goes: take ours as soon as it is there.
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        $hit = $null
        $announced = $false
        while ($true) {
            foreach ($o in @(Receive-Job -Job $Job -ErrorAction SilentlyContinue)) {
                if ($o -and [string]$o.Engine -eq $Engine -and $o.Json) { $hit = $o }
            }
            if ($hit) { break }
            if (@('Running', 'NotStarted') -notcontains [string]$Job.State) { break }
            if ((Get-Date) -ge $deadline) { break }
            if (-not $announced) { Write-Log "Finishing background lookup..." -ForegroundColor DarkGray; $announced = $true }
            $null = Wait-Job -Job $Job -Timeout 1
        }
        if (-not $hit) {
            # PS-14: a failed or unfinished job is logged, not mistaken for "no families"
            Write-Log "Prefetch for '$Engine' gave no data (job state: $($Job.State))" -NoConsole
            return $null
        }
        $parsed = ([string]$hit.Json) | ConvertFrom-Json
        $map = @{}
        foreach ($r in @($parsed)) { if ($r -and $r.V) { $map[[string]$r.V] = [string]$r.F } }
        if ($map.Count -gt 0) {
            Save-EngineFamilyCache -Engine $Engine -Map $map
            return $map
        }
    } catch {
        Write-Log "Prefetch for '$Engine' failed: $($_.Exception.Message)" -NoConsole
    }
    return $null
}

function global:Remove-BGCreatePrefetchJob {
    param($Job)
    if (-not $Job) { return }
    try { Stop-Job -Job $Job -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
    try { Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
}

# --- STEPS ---

function global:Read-BGCreateManualVersion {
    # Fallback when the upgrade targets cannot be read. Returns @{ Action; Version } (Version $null = keep current).
    param([string]$CurrentVersion)
    for ($i = 0; $i -lt 10; $i++) {
        $answer = "$(Read-Host "Enter target engine version manually (Enter = keep current $CurrentVersion, 'q' = quit)")".Trim()
        if ($answer -eq 'q') { return [PSCustomObject]@{ Action = 'Cancel'; Version = $null } }
        if ($answer -eq '' -or $answer -eq $CurrentVersion) { return [PSCustomObject]@{ Action = 'OK'; Version = $null } }
        if ($answer -match '^[0-9][0-9A-Za-z._-]*$') { return [PSCustomObject]@{ Action = 'OK'; Version = $answer } }
        Write-Host "  '$answer' does not look like an engine version (e.g. 16.4 or 8.0.mysql_aurora.3.05.2)." -ForegroundColor Yellow
    }
    Write-Host "  Too many invalid answers - cancelled." -ForegroundColor Yellow
    return [PSCustomObject]@{ Action = 'Cancel'; Version = $null }
}

function global:Select-BGCreateTargetVersion {
    <#
    .DESCRIPTION
    Target engine version menu: 'Keep Current' first and preselected (Cyan), minor targets Green, major
    targets Yellow, sorted numerically. Uses ONE Get-EngineVersionInfo call (F5 = re-read with -Force).
    Returns @{ Action = OK|Cancel|Restart; TargetVersion ($null = keep); IsMajor; CurrentFamily }.
    #>
    param([Parameter(Mandatory = $true)][string]$Engine, [Parameter(Mandatory = $true)][string]$CurrentVersion)
    $out = [PSCustomObject]@{ Action = 'OK'; TargetVersion = $null; IsMajor = $false; CurrentFamily = $null }
    $force = $false
    while ($true) {
        Write-Log "Fetching valid upgrade targets for $Engine $CurrentVersion..." -ForegroundColor Green
        $info = $null
        try {
            $info = Get-EngineVersionInfo -Engine $Engine -EngineVersion $CurrentVersion -Force:$force
        } catch {
            Write-Log "Could not read the upgrade targets ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            $manual = Read-BGCreateManualVersion -CurrentVersion $CurrentVersion
            $out.Action = $manual.Action
            $out.TargetVersion = $manual.Version
            return $out
        }
        if (-not $info) {
            Write-Log "No engine version data returned for $Engine $CurrentVersion." -ForegroundColor Yellow
            $manual = Read-BGCreateManualVersion -CurrentVersion $CurrentVersion
            $out.Action = $manual.Action
            $out.TargetVersion = $manual.Version
            return $out
        }
        $out.CurrentFamily = [string]$info.DBParameterGroupFamily
        $targets = @(@($info.ValidUpgradeTarget) | Where-Object { $_ -and $_.EngineVersion } | Get-SortedEngineVersions -Property EngineVersion)
        if ($targets.Count -eq 0) {
            Write-Host "No upgrade targets are available for $Engine $CurrentVersion - the green environment keeps the current version." -ForegroundColor Yellow
            return $out
        }
        $opts = @([PSCustomObject]@{ Label = "Keep Current ($CurrentVersion)"; Color = 'Cyan'; Value = $null })
        foreach ($t in $targets) {
            $isMajor = ($t.IsMajorVersionUpgrade -eq $true)
            $tag = if ($isMajor) { '[MAJOR]' } else { '[minor]' }
            $desc = if ($t.Description) { " - $($t.Description)" } else { '' }
            $opts += [PSCustomObject]@{ Label = "$($t.EngineVersion) $tag$desc"; Color = $(if ($isMajor) { 'Yellow' } else { 'Green' }); Value = [string]$t.EngineVersion }
        }
        $raw = Show-Menu -Title 'Select Target Engine Version (SPACE to select, ENTER to confirm, ESC to cancel)' -Options $opts -EnableFilter -MultiSelect -MaxSelectionCount 1 -InitialSelection @(0)
        $res = Resolve-MenuResult -Result $raw -Count $opts.Count -MultiSelect
        if ($res.Action -eq 'Refresh') { $force = $true; continue }
        if ($res.Action -ne 'Selected') { $out.Action = $res.Action; return $out }
        $idx = if (@($res.Indices).Count -gt 0) { [int]@($res.Indices)[0] } else { 0 }
        if ($idx -ge 1) {
            $t = $targets[$idx - 1]
            $out.TargetVersion = [string]$t.EngineVersion
            $out.IsMajor = ($t.IsMajorVersionUpgrade -eq $true)
        }
        return $out
    }
}

function global:Resolve-BGCreateTargetFamily {
    <#
    .DESCRIPTION
    Parameter group family for -Version: -KnownFamily when given, otherwise the family map (prefetched or ONE
    Get-EngineFamilyMap call); a single Get-EngineVersionInfo for that version only as a last resort.
    Returns $null when it cannot be determined.
    #>
    param([string]$Engine, [string]$Version, [string]$KnownFamily, [hashtable]$FamilyMap)
    if ($KnownFamily) { return $KnownFamily }
    if (-not $Version) { return $null }
    $map = $FamilyMap
    if (-not ($map -and $map.ContainsKey($Version))) {
        try {
            $map = Get-EngineFamilyMap -Engine $Engine
        } catch {
            Write-Log "Could not read the parameter group families ($(Get-AwsErrorKind $_))." -ForegroundColor Yellow
            $map = $null
        }
    }
    if ($map -and $map.ContainsKey($Version) -and $map[$Version]) { return [string]$map[$Version] }
    try {
        $vi = Get-EngineVersionInfo -Engine $Engine -EngineVersion $Version
        if ($vi -and $vi.DBParameterGroupFamily) { return [string]$vi.DBParameterGroupFamily }
    } catch { Write-RdsIgnored $_ }
    return $null
}

function global:Read-BGCreateManualParameterGroup {
    # Manual parameter group entry. Returns @{ Action; Name } (Name $null = AWS default).
    param([string]$What = 'parameter group')
    for ($i = 0; $i -lt 10; $i++) {
        $answer = "$(Read-Host "Enter the $What name manually [Enter = default, 'q' = quit]")".Trim()
        if ($answer -eq 'q') { return [PSCustomObject]@{ Action = 'Cancel'; Name = $null } }
        if ($answer -eq '') { return [PSCustomObject]@{ Action = 'OK'; Name = $null } }
        if ($answer -match '^[A-Za-z][A-Za-z0-9.-]{0,254}$') { return [PSCustomObject]@{ Action = 'OK'; Name = $answer } }
        Write-Host "  '$answer' is not a valid parameter group name." -ForegroundColor Yellow
    }
    Write-Host "  Too many invalid answers - cancelled." -ForegroundColor Yellow
    return [PSCustomObject]@{ Action = 'Cancel'; Name = $null }
}

function global:Confirm-BGCreateGroupDrop {
    <#
    .DESCRIPTION
    W-9 (DBO-2): the source uses its own (custom) group and the target would get an AWS default group, so
    its settings do not come along. Same-family deployments with 'Default' ($TargetPG empty) keep the
    source's custom group automatically in AWS and do not warn. Shows how many parameters differ (effective
    values, Get-ParamGroupDiff) and asks for the word DEFAULT. Returns $true when the wizard may go on.
    #>
    param([string]$SourcePG, [string]$TargetPG, [string]$Family, [string]$SourceFamily, [string]$What, [switch]$Cluster)
    if ([string]::IsNullOrWhiteSpace($SourcePG) -or $SourcePG -like 'default.*') { return $true }
    $targetEmpty = [string]::IsNullOrWhiteSpace($TargetPG)
    $targetIsDefault = (-not $targetEmpty) -and ($TargetPG -like 'default.*')
    if (-not $targetEmpty -and -not $targetIsDefault) { return $true }
    $sameFamily = (-not [string]::IsNullOrWhiteSpace($SourceFamily)) -and (-not [string]::IsNullOrWhiteSpace($Family)) -and ($SourceFamily -ieq $Family)
    if ($targetEmpty -and $sameFamily) {
        Write-Host "  Same family ($Family): AWS will reuse source $What '$SourcePG' on Green." -ForegroundColor DarkCyan
        return $true
    }
    $count = '?'
    try {
        $defaultName = if ($targetIsDefault) { $TargetPG } else { "default.$Family" }
        $diff = @(Get-ParamGroupDiff -SourceParams (Get-ParamGroupEffectiveParameters -Name $SourcePG -Cluster:$Cluster) -TargetParams (Get-ParamGroupEffectiveParameters -Name $defaultName -Cluster:$Cluster))
        $count = $diff.Count
    } catch { $count = '?' }
    Write-Host ""
    Write-Host "  WARNING: the source uses the custom $What '$SourcePG' ($count parameter(s) differ from the AWS default group)." -ForegroundColor Yellow
    Write-Host "  The default group does not carry those settings over. Pick a custom group of the target family, or type DEFAULT to accept." -ForegroundColor Yellow
    $ans = "$(Read-Host "Type 'DEFAULT' to use the default group anyway, or press Enter to cancel the wizard")".Trim()
    return ($ans -ceq 'DEFAULT')
}

function global:Select-BGCreateParameterGroup {
    <#
    .DESCRIPTION
    Parameter group menu for one family (-Cluster = DB cluster parameter groups). 'Default' first, the
    current group marked [CURRENT] and preselected. F5 re-reads the list.
    Returns @{ Action = OK|Cancel|Restart; Name ($null = AWS default) }.
    #>
    param([string]$Family, [string]$CurrentName, [switch]$Cluster)
    $what = if ($Cluster) { 'Cluster Parameter Group' } else { 'Parameter Group' }
    $out = [PSCustomObject]@{ Action = 'OK'; Name = $null }
    if (-not $Family) {
        Write-Log "Could not determine the parameter group family automatically." -ForegroundColor Yellow
        return (Read-BGCreateManualParameterGroup -What $what.ToLowerInvariant())
    }
    $force = $false
    while ($true) {
        Write-Log "Fetching $($what.ToLowerInvariant())s for family $Family..." -ForegroundColor Green
        $pgs = $null
        try {
            $pgs = @(Get-ParameterGroupsByFamily -Family $Family -Cluster:$Cluster -Force:$force)
        } catch {
            Write-Log "Could not list $($what.ToLowerInvariant())s ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            return (Read-BGCreateManualParameterGroup -What $what.ToLowerInvariant())
        }
        $force = $false
        $pgs = @($pgs | Where-Object { $_ -and $_.DBParameterGroupName })
        if ($pgs.Count -eq 0) {
            Write-Host "No $($what.ToLowerInvariant())s found for family $Family - AWS uses the default group." -ForegroundColor Yellow
            return $out
        }
        $opts = @([PSCustomObject]@{ Label = "Default (Use Source's Group or Engine Default)"; Color = 'Gray'; Value = $null })
        $init = 0
        for ($i = 0; $i -lt $pgs.Count; $i++) {
            $n = "$($pgs[$i].DBParameterGroupName)".Trim()
            $d = [string]$pgs[$i].Description
            $isCur = ($CurrentName -and $n -eq $CurrentName.Trim())
            $base = if (-not [string]::IsNullOrWhiteSpace($d)) { "$n ($d)" } else { $n }
            if ($isCur) { $init = $i + 1 }
            $opts += [PSCustomObject]@{ Label = $(if ($isCur) { "$base [CURRENT]" } else { $base }); Color = $(if ($isCur) { 'Green' } else { 'Gray' }); Value = $n }
        }
        $title = if ($CurrentName) { "Select $what (Family: $Family | Current: $CurrentName)" } else { "Select $what (Family: $Family)" }
        $raw = Show-Menu -Title $title -Options $opts -EnableFilter -MultiSelect -MaxSelectionCount 1 -InitialSelection @($init)
        $res = Resolve-MenuResult -Result $raw -Count $opts.Count -MultiSelect
        if ($res.Action -eq 'Refresh') { $force = $true; continue }
        if ($res.Action -ne 'Selected') { $out.Action = $res.Action; return $out }
        $idx = if (@($res.Indices).Count -gt 0) { [int]@($res.Indices)[0] } else { 0 }
        if ($idx -ge 1) { $out.Name = [string]$opts[$idx].Value }
        return $out
    }
}

function global:Read-BGCreateChangeNumber {
    # Change number (remembered for the session in $global:LastBGChangeNr). Returns the trimmed text or $null.
    Write-Host "`n[Change Reference]" -ForegroundColor Cyan
    if ($global:LastBGChangeNr) {
        $changeNr = Read-Host "Change number [Enter = '$global:LastBGChangeNr', 'x' to clear]"
        if ([string]::IsNullOrWhiteSpace($changeNr)) {
            $changeNr = $global:LastBGChangeNr
        } elseif ("$changeNr".Trim() -eq 'x') {
            $changeNr = ''
        }
    } else {
        $changeNr = Read-Host "Change number [Enter to skip]"
    }
    $global:LastBGChangeNr = if ([string]::IsNullOrWhiteSpace($changeNr)) { $null } else { "$changeNr".Trim() }
    return $global:LastBGChangeNr
}

function global:Read-BGCreateDeploymentName {
    <#
    .DESCRIPTION
    Name prompt: Enter accepts the default, anything typed REPLACES the whole name, invalid or already used
    names are explained and asked again, 'q' quits. Returns @{ Action = OK|Cancel; Name }.
    #>
    param([Parameter(Mandatory = $true)][string]$DefaultName, [string[]]$ExistingNames)
    Write-Host "`n[Deployment Naming]" -ForegroundColor Cyan
    Write-Host "  Default name : $DefaultName" -ForegroundColor White
    Write-Host "  Rules        : 1-60 characters - letters, digits and single hyphens; starts with a letter; no hyphen at the end." -ForegroundColor DarkGray
    for ($i = 0; $i -lt 10; $i++) {
        $answer = "$(Read-Host "Deployment name [Enter = default, 'q' = quit]")".Trim()
        if ($answer -eq 'q') { return [PSCustomObject]@{ Action = 'Cancel'; Name = $null } }
        $candidate = if ($answer) { $answer } else { $DefaultName }
        $problem = Get-BGCreateNameError -Name $candidate
        if ($problem) {
            Write-Host "  '$candidate' cannot be used: $problem." -ForegroundColor Yellow
            continue
        }
        if (@($ExistingNames) -contains $candidate) {
            Write-Host "  A Blue/Green deployment named '$candidate' already exists - choose another name." -ForegroundColor Yellow
            continue
        }
        return [PSCustomObject]@{ Action = 'OK'; Name = $candidate }
    }
    Write-Host "  Too many invalid names - cancelled." -ForegroundColor Yellow
    return [PSCustomObject]@{ Action = 'Cancel'; Name = $null }
}

function global:Read-BGCreateInteger {
    # Integer prompt: Enter = no change (unless -Required), 'q' = quit. Returns @{ Action = OK|Cancel; Value }.
    param([string]$Prompt, [long]$Min = 1, [long]$Max = 2147483647, [switch]$Required)
    for ($i = 0; $i -lt 10; $i++) {
        $answer = "$(Read-Host $Prompt)".Trim()
        if ($answer -eq 'q') { return [PSCustomObject]@{ Action = 'Cancel'; Value = $null } }
        if ($answer -eq '') {
            if ($Required) { Write-Host "  A value is required here." -ForegroundColor Yellow; continue }
            return [PSCustomObject]@{ Action = 'OK'; Value = $null }
        }
        [long]$n = 0
        if ($answer -match '^\d+$' -and [long]::TryParse($answer, [ref]$n) -and $n -ge $Min -and $n -le $Max) {
            return [PSCustomObject]@{ Action = 'OK'; Value = [int]$n }
        }
        Write-Host "  Enter a whole number between $Min and $Max." -ForegroundColor Yellow
    }
    Write-Host "  Too many invalid answers - cancelled." -ForegroundColor Yellow
    return [PSCustomObject]@{ Action = 'Cancel'; Value = $null }
}

function global:Get-BGCreateInstanceClassSortKey {
    # db.r6g.2xlarge -> 'db.r6g|0006|db.r6g.2xlarge' (family, then size, then name)
    param([string]$Class)
    $parts = @("$Class" -split '\.')
    $family = if ($parts.Count -ge 2) { "$($parts[0]).$($parts[1])" } else { "$Class" }
    $size = if ($parts.Count -ge 3) { $parts[2] } else { '' }
    $rank = 999
    if ($size -eq 'nano') { $rank = 0 }
    elseif ($size -eq 'micro') { $rank = 1 }
    elseif ($size -eq 'small') { $rank = 2 }
    elseif ($size -eq 'medium') { $rank = 3 }
    elseif ($size -eq 'large') { $rank = 4 }
    elseif ($size -eq 'xlarge') { $rank = 5 }
    elseif ($size -match '^(\d+)xlarge$') { $rank = 4 + [int]$Matches[1] }
    return ('{0}|{1:D4}|{2}' -f $family, $rank, $Class)
}

$script:BGCreateOrderableCache = @{}

function global:Get-BGCreateOrderableClasses {
    <#
    .DESCRIPTION
    Unique, sorted DB instance classes orderable for an engine version
    (describe-orderable-db-instance-options). Cached per profile/region. Throws on API errors.
    Optional filters (Change Instance Type): -LicenseModel, -StorageType and -MultiAZ (only Multi-AZ capable
    classes) - without them the list is every class of the version, as the Blue/Green wizard uses it.
    #>
    param([Parameter(Mandatory = $true)][string]$Engine, [Parameter(Mandatory = $true)][string]$EngineVersion, [switch]$Force,
        [string]$LicenseModel, [string]$StorageType, [switch]$MultiAZ)
    if (-not $script:BGCreateOrderableCache) { $script:BGCreateOrderableCache = @{} }
    $filter = if ($LicenseModel -or $StorageType -or $MultiAZ) { "_$LicenseModel-$StorageType-$(if ($MultiAZ) { 'maz' })" -replace '[^A-Za-z0-9._-]', '_' } else { '' }
    $key = "$(Get-SessionCacheKey)|$Engine|$EngineVersion|$filter"
    if (-not $Force -and $script:BGCreateOrderableCache.ContainsKey($key)) { return $script:BGCreateOrderableCache[$key] }
    # DBO-15: the list is also kept on disk for 24 h (instance class names only - no customer data), scoped by region
    $cacheRegion = Get-EffectiveRegion
    if (-not $cacheRegion) { $cacheRegion = 'default' }
    $diskFile = Join-Path (Join-Path $global:LogDir 'cache') ("orderable_{0}_{1}_{2}{3}.json" -f ($cacheRegion -replace '[^A-Za-z0-9.-]', '_'), (("$Engine" -replace '[^A-Za-z0-9.-]', '_')), (("$EngineVersion" -replace '[^A-Za-z0-9.-]', '_')), $filter)
    if (-not $Force -and (Test-Path -LiteralPath $diskFile) -and ((Get-Date) - (Get-Item -LiteralPath $diskFile).LastWriteTime).TotalHours -lt 24) {
        try {
            $disk = @([System.IO.File]::ReadAllText($diskFile) | ConvertFrom-Json)
            if ($disk.Count -gt 0) { $script:BGCreateOrderableCache[$key] = @($disk | ForEach-Object { [string]$_ }); return $script:BGCreateOrderableCache[$key] }
        } catch { Write-RdsIgnored $_ }
    }
    $awsArgs = @('rds', 'describe-orderable-db-instance-options', '--engine', $Engine, '--engine-version', $EngineVersion)
    if ($LicenseModel) { $awsArgs += @('--license-model', $LicenseModel) }
    if ($StorageType -or $MultiAZ) {
        # ponytail: storage type / Multi-AZ filtered here, not in a JMESPath filter - no quotes to survive native argument passing
        $opts = @(Invoke-AwsJson -Arguments ($awsArgs + @('--query', 'OrderableDBInstanceOptions[].{c:DBInstanceClass,s:StorageType,m:MultiAZCapable}', '--profile', $global:AWSProfile)))
        $rows = @($opts | Where-Object { $_ -and (-not $StorageType -or "$($_.s)" -eq $StorageType) -and (-not $MultiAZ -or "$($_.m)" -eq 'True') } | ForEach-Object { $_.c })
    } else {
        $rows = @(Invoke-AwsJson -Arguments ($awsArgs + @('--query', 'OrderableDBInstanceOptions[].DBInstanceClass', '--profile', $global:AWSProfile)))
    }
    $classes = @($rows | Where-Object { $_ } | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique |
        Sort-Object -Property @{ Expression = { Get-BGCreateInstanceClassSortKey -Class $_ } })
    $script:BGCreateOrderableCache[$key] = $classes
    try {
        $dir = Split-Path -LiteralPath $diskFile -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ($classes.Count -gt 0) { [System.IO.File]::WriteAllText($diskFile, (ConvertTo-Json -InputObject @($classes) -Compress), (New-Object System.Text.UTF8Encoding($false))) }
    } catch { Write-RdsIgnored $_ }
    return $classes
}

function global:Read-BGCreateManualInstanceClass {
    # Manual instance class entry. Returns @{ Action; Value } (Value $null = keep current).
    param([string]$CurrentClass)
    for ($i = 0; $i -lt 10; $i++) {
        $answer = "$(Read-Host "Target instance class, e.g. db.r6g.large [Enter = keep $CurrentClass, 'q' = quit]")".Trim()
        if ($answer -eq 'q') { return [PSCustomObject]@{ Action = 'Cancel'; Value = $null } }
        if ($answer -eq '' -or $answer -eq $CurrentClass) { return [PSCustomObject]@{ Action = 'OK'; Value = $null } }
        if ($answer -match '^db\.[a-z0-9]+\.[a-z0-9-]+$') { return [PSCustomObject]@{ Action = 'OK'; Value = $answer.ToLowerInvariant() } }
        Write-Host "  '$answer' is not an instance class (db.<family>.<size>)." -ForegroundColor Yellow
    }
    Write-Host "  Too many invalid answers - cancelled." -ForegroundColor Yellow
    return [PSCustomObject]@{ Action = 'Cancel'; Value = $null }
}

function global:Get-BGCreateStorageMinimum {
    <#
    .DESCRIPTION
    Smallest allocated storage (GiB) green may get. AWS lets a Blue/Green deployment shrink storage down to
    used space x 1.2, never below the type minimum (io1/io2 100 GiB, other types 20 GiB). Without a known used
    size ($UsedGiB $null) shrinking is not offered: the minimum is the current size.
    #>
    param([int]$CurrentGiB, $UsedGiB, [string]$StorageType)
    $typeMin = if (@('io1', 'io2') -contains $StorageType) { 100 } else { 20 }
    if ($null -eq $UsedGiB) { return [math]::Max($typeMin, $CurrentGiB) }
    return [int][math]::Max($typeMin, [math]::Ceiling([double]$UsedGiB * 1.2))
}

function global:Read-BGCreateAdvancedOptions {
    <#
    .DESCRIPTION
    Optional step (default No): after 'y' a checklist of what to change on the green DB instance (instance class,
    storage type, allocated storage, IOPS, throughput, --upgrade-target-storage-config); only the ticked items are
    asked, always in this order. A changed storage type asks IOPS/throughput for the new type by itself.
    gp3 below the striping threshold (400 GiB; 200 for Oracle/SQL Server) has a fixed baseline: no IOPS/throughput.
    Allocated storage can shrink to used space x 1.2 (CloudWatch FreeStorageSpace). Fills the Target* fields.
    Not offered for Aurora (the API does not accept these options for clusters).
    Returns 'OK', 'Cancel' or 'Restart'.
    #>
    param([Parameter(Mandatory = $true)]$Plan)
    Write-Host ""
    Write-Host "[Advanced options]" -ForegroundColor Cyan
    if ($Plan.IsAurora) {
        Write-Host "  Instance class and storage options do not apply to Aurora Blue/Green deployments" -ForegroundColor DarkGray
        Write-Host "  (modify the instances of the green cluster after it is created)." -ForegroundColor DarkGray
        return 'OK'
    }
    $ans = "$(Read-Host 'Change instance class / storage of the green instance? (y/N, Enter = No)')".Trim()
    if ($ans -notmatch '^y(es)?$') { return 'OK' }

    $curClass = [string]$Plan.CurrentInstanceClass
    $curType = [string]$Plan.CurrentStorageType
    $curAlloc = 0
    if ($null -ne $Plan.CurrentAllocatedStorage) { $curAlloc = [int]$Plan.CurrentAllocatedStorage }
    $none = '-'
    $items = @(
        [PSCustomObject]@{ Key = 'class'; Label = "Instance class (current: $curClass)" }
        [PSCustomObject]@{ Key = 'type'; Label = "Storage type (current: $curType)" }
        [PSCustomObject]@{ Key = 'alloc'; Label = "Allocated storage (current: $curAlloc GiB; grow or shrink)" })
    if (@('gp3', 'io1', 'io2') -contains $curType) { $items += [PSCustomObject]@{ Key = 'iops'; Label = "Provisioned IOPS (current: $(if ($Plan.CurrentIops) { $Plan.CurrentIops } else { $none }))" } }
    if ($curType -eq 'gp3') { $items += [PSCustomObject]@{ Key = 'tp'; Label = "Storage throughput (current: $(if ($Plan.CurrentStorageThroughput) { "$($Plan.CurrentStorageThroughput) MiB/s" } else { $none }))" } }
    $upgLabel = 'Upgrade storage file system configuration (--upgrade-target-storage-config)'
    if ($Plan.StorageConfigUpgradeAvailable) { $items += [PSCustomObject]@{ Key = 'upg'; Label = "$upgLabel - AWS reports an upgrade is available"; Color = 'Yellow' } }
    else { $items += [PSCustomObject]@{ Key = 'upg'; Label = $upgLabel } }
    while ($true) {
        $res = Resolve-MenuResult -Result (Show-Menu -Title 'What to change on green - SPACE = tick, ENTER = confirm (none ticked = highlighted)' -Options $items -MultiSelect) -Count $items.Count -MultiSelect
        if ($res.Action -eq 'Refresh') { $force = $true; continue }
        if ($res.Action -ne 'Selected') { return $res.Action }
        break
    }
    $want = @{}
    foreach ($i in @($res.Indices)) { $want[$items[$i].Key] = $true }
    if ($want.Count -eq 0) { return 'OK' }

    # 1. Instance class (orderable classes for the version green will run)
    $engVer = if ($Plan.TargetVersion) { [string]$Plan.TargetVersion } else { [string]$Plan.CurrentVersion }
    $force = $false
    while ($want.class) {
        Write-Log "Fetching orderable instance classes for $($Plan.Engine) $engVer..." -ForegroundColor Green
        $classes = $null
        try {
            $classes = @(Get-BGCreateOrderableClasses -Engine $Plan.Engine -EngineVersion $engVer -Force:$force)
        } catch {
            Write-Log "Could not list the orderable instance classes ($(Get-AwsErrorKind $_))." -ForegroundColor Yellow
            $m = Read-BGCreateManualInstanceClass -CurrentClass $curClass
            if ($m.Action -ne 'OK') { return $m.Action }
            $Plan.TargetInstanceClass = $m.Value
            break
        }
        if ($classes.Count -eq 0) {
            Write-Host "No orderable instance classes returned for $($Plan.Engine) $engVer - keeping $curClass." -ForegroundColor Yellow
            break
        }
        $opts = @([PSCustomObject]@{ Label = "Keep current ($curClass)"; Color = 'Cyan'; Value = $null })
        foreach ($c in $classes) {
            $isCur = ($c -eq $curClass)
            $opts += [PSCustomObject]@{ Label = $(if ($isCur) { "$c [CURRENT]" } else { $c }); Color = $(if ($isCur) { 'Green' } else { 'Gray' }); Value = $c }
        }
        $title = "Target instance class (ENTER on the first line keeps $curClass)"
        if ($curClass -and $classes -notcontains $curClass) { $title = "Target instance class - the current $curClass is NOT offered for $($Plan.Engine) $engVer" }
        $res = Resolve-MenuResult -Result (Show-Menu -Title $title -Options $opts -EnableFilter) -Count $opts.Count
        if ($res.Action -eq 'Refresh') { $force = $true; continue }
        if ($res.Action -ne 'Selected') { return $res.Action }
        $v = $opts[$res.Index].Value
        if ($v -and $v -ne $curClass) { $Plan.TargetInstanceClass = [string]$v }
        break
    }

    # 2. Storage type
    while ($want.type) {
        $opts = @([PSCustomObject]@{ Label = "Keep current ($curType)"; Color = 'Cyan'; Value = $null })
        foreach ($t in @('gp3', 'gp2', 'io1', 'io2')) {
            $isCur = ($t -eq $curType)
            $opts += [PSCustomObject]@{ Label = $(if ($isCur) { "$t [CURRENT]" } else { $t }); Color = $(if ($isCur) { 'Green' } else { 'Gray' }); Value = $t }
        }
        $res = Resolve-MenuResult -Result (Show-Menu -Title "Target storage type (current: $curType)" -Options $opts) -Count $opts.Count
        if ($res.Action -eq 'Refresh') { $force = $true; continue }
        if ($res.Action -ne 'Selected') { return $res.Action }
        $v = $opts[$res.Index].Value
        if ($v -and $v -ne $curType) { $Plan.TargetStorageType = [string]$v }
        break
    }
    $effType = if ($Plan.TargetStorageType) { [string]$Plan.TargetStorageType } else { $curType }
    $typeChanged = [bool]$Plan.TargetStorageType
    if ($want.type -or $want.alloc -or $want.iops -or $want.tp) {
        Show-Header
        Write-Host "[Advanced options] instance class: $(if ($Plan.TargetInstanceClass) { $Plan.TargetInstanceClass } else { "$curClass (unchanged)" }), storage type: $effType" -ForegroundColor Cyan
    }

    # 3. Allocated storage (GiB): grow, or shrink down to used space x 1.2. Also asked when the new type needs more (io1/io2: 100 GiB).
    if ($want.alloc -or $curAlloc -lt (Get-BGCreateStorageMinimum -CurrentGiB 0 -UsedGiB 0 -StorageType $effType)) {
        $usedGiB = $null
        try {
            $m = Get-RDSCloudWatchMetricsBatch -InstanceIds @([string]$Plan.InstanceId) -MetricNames @('FreeStorageSpace') -Statistic 'Minimum' -Period 300 -LookbackMinutes 30 -Reduce 'Minimum'
            $free = if ($m -and $m.ContainsKey([string]$Plan.InstanceId)) { $m[[string]$Plan.InstanceId]['FreeStorageSpace'] } else { $null }
            if ($null -ne $free -and $curAlloc -gt 0) { $usedGiB = [math]::Max(0, $curAlloc - ([double]$free / 1GB)) }
        } catch { Write-RdsIgnored $_ }
        $minAlloc = Get-BGCreateStorageMinimum -CurrentGiB $curAlloc -UsedGiB $usedGiB -StorageType $effType
        if ($null -ne $usedGiB) {
            Write-Host ("  Used: {0:N0} GiB of {1} GiB - green can shrink down to {2} GiB (used x 1.2). Shrinking upgrades the storage configuration and the creation takes longer." -f $usedGiB, $curAlloc, $minAlloc) -ForegroundColor DarkGray
        } else {
            Write-Host "  Used space unknown (no CloudWatch FreeStorageSpace) - shrinking is not offered." -ForegroundColor DarkGray
        }
        $keepText = if ($curAlloc -ge $minAlloc) { "Enter = keep $curAlloc" } else { "Enter = keep $curAlloc is below the $effType minimum - required" }
        $r = Read-BGCreateInteger -Prompt "Allocated storage in GiB, $minAlloc-65536 [$keepText, 'q' = quit]" -Min $minAlloc -Max 65536 -Required:($curAlloc -lt $minAlloc)
        if ($r.Action -ne 'OK') { return $r.Action }
        if ($null -ne $r.Value -and $r.Value -ne $curAlloc) { $Plan.TargetAllocatedStorage = $r.Value }
    }
    $effAlloc = if ($Plan.TargetAllocatedStorage) { [int]$Plan.TargetAllocatedStorage } else { $curAlloc }
    $gp3Fixed = ($effType -eq 'gp3') -and -not (Test-BGReadReplicaSupportsGp3CustomPerf -Engine ([string]$Plan.Engine) -AllocatedStorage $effAlloc)
    if ($gp3Fixed -and ($want.iops -or $want.tp -or $typeChanged)) {
        Write-Host "  gp3 at $effAlloc GiB has a fixed baseline (3000 IOPS, 125 MiB/s) - AWS rejects other values, so IOPS and throughput are not asked." -ForegroundColor DarkGray
    }

    # 4. Provisioned IOPS (gp3 above the threshold / io1 / io2). io1 <-> io2 offers the current IOPS and sends it.
    if (($want.iops -or $typeChanged) -and -not $gp3Fixed -and @('gp3', 'io1', 'io2') -contains $effType) {
        $ioToIo = $typeChanged -and (@('io1', 'io2') -contains $effType) -and (@('io1', 'io2') -contains $curType)
        $curIops = $null
        if ($Plan.CurrentIops -and (-not $typeChanged -or $ioToIo)) { $curIops = [int]$Plan.CurrentIops }
        $needIops = (@('io1', 'io2') -contains $effType) -and -not $curIops
        $keep = if ($needIops) { "required for $effType" } elseif ($curIops) { "Enter = keep $curIops" } else { 'Enter = AWS default' }
        $r = Read-BGCreateInteger -Prompt "Provisioned IOPS [$keep, 'q' = quit]" -Min 1 -Max 1000000 -Required:$needIops
        if ($r.Action -ne 'OK') { return $r.Action }
        if ($null -ne $r.Value -and $r.Value -ne $curIops) { $Plan.TargetIops = $r.Value }
        elseif ($ioToIo -and $curIops) { $Plan.TargetIops = $curIops }   # sent explicitly: AWS is not asked to carry it over
    }

    # 5. Storage throughput (gp3 above the threshold)
    if (($want.tp -or $typeChanged) -and -not $gp3Fixed -and $effType -eq 'gp3') {
        $curTp = $null
        if ($Plan.CurrentStorageThroughput -and -not $typeChanged) { $curTp = [int]$Plan.CurrentStorageThroughput }
        $keep = if ($curTp) { "Enter = keep $curTp" } else { 'Enter = AWS default' }
        $r = Read-BGCreateInteger -Prompt "Storage throughput in MiB/s [$keep, 'q' = quit]" -Min 1 -Max 100000
        if ($r.Action -ne 'OK') { return $r.Action }
        if ($null -ne $r.Value -and $r.Value -ne $curTp) { $Plan.TargetStorageThroughput = $r.Value }
    }

    # 6. Storage file system configuration upgrade: ticking it is the answer
    if ($want.upg) { $Plan.UpgradeStorageConfig = $true }
    return 'OK'
}

function global:Invoke-BGCreateMonitoringStep {
    # 'M' step: offer to toggle SSG-MONITORING on the source instance before the deployment is created.
    # The toggle is computed from the tag list, so read it fresh (cached data only as a fallback).
    param([string]$InstanceId)
    $inst = $null
    try {
        $d = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--db-instance-identifier', $InstanceId, '--profile', $global:AWSProfile)
        if ($d -and $d.DBInstances) { $inst = @($d.DBInstances)[0] }
    } catch {
        $inst = $null
    }
    if (-not $inst) { $inst = Get-CurrentInstanceObject -InstanceId $InstanceId }
    if (-not $inst) { return }
    $tag = @(@($inst.TagList) | Where-Object { $_ -and $_.Key -eq 'SSG-MONITORING' })[0]
    if (-not $tag -or -not $tag.Value) { return }
    $val = [string]$tag.Value
    Write-Host ""
    Write-Host "  SSG-MONITORING on ${InstanceId}: $val" -ForegroundColor $(if ($val -eq 'ENABLE') { 'Red' } else { 'Green' })
    $k = "$(Read-Host '  Press M to toggle monitoring tag before deploying, or Enter to skip')".Trim()
    if ($k -eq 'M') {
        Invoke-MonitoringTagToggle -InstanceId $inst.DBInstanceIdentifier -InstanceArn $inst.DBInstanceArn -TagList $inst.TagList | Out-Null
    }
}

function global:Show-BGCreateSummary {
    # Everything that will be sent, plus the exact CLI command. Rows that change something are Yellow, unchanged ones gray.
    param([Parameter(Mandatory = $true)]$Plan, [string[]]$Arguments)
    $rows = New-Object System.Collections.Generic.List[object]
    $add = { param($k, $v, $chg) $rows.Add([PSCustomObject]@{ K = $k; V = $v; Chg = [bool]$chg }) }
    & $add 'Deployment name' $Plan.Name $true
    if ($Plan.IsAurora) {
        & $add 'Source' "$($Plan.SourceId) (Aurora cluster; selected instance $($Plan.InstanceId))" $false
    } else {
        & $add 'Source' "$($Plan.SourceId) (DB instance)" $false
    }
    & $add 'Source ARN' $Plan.SourceArn $false
    if ($Plan.TargetVersion) {
        $kind = if ($Plan.IsMajorUpgrade) { ' (MAJOR version upgrade)' } else { '' }
        & $add 'Engine version' "$($Plan.Engine) $($Plan.CurrentVersion) -> $($Plan.TargetVersion)$kind" $true
    } else {
        & $add 'Engine version' "$($Plan.Engine) $($Plan.CurrentVersion) (unchanged)" $false
    }
    if ($Plan.TargetFamily) { & $add 'Parameter group family' $Plan.TargetFamily ([bool]$Plan.TargetVersion) }
    if ($Plan.IsAurora) {
        $v = if ($Plan.TargetClusterParameterGroup) { $Plan.TargetClusterParameterGroup } else { 'not specified (AWS default)' }
        & $add 'Cluster parameter group' "$v (source: $($Plan.CurrentClusterParameterGroup))" ($Plan.TargetClusterParameterGroup -and $Plan.TargetClusterParameterGroup -ne $Plan.CurrentClusterParameterGroup)
    }
    $v = if ($Plan.TargetParameterGroup) { $Plan.TargetParameterGroup } else { 'not specified (AWS default)' }
    & $add 'DB parameter group' "$v (source: $($Plan.CurrentParameterGroup))" ($Plan.TargetParameterGroup -and $Plan.TargetParameterGroup -ne $Plan.CurrentParameterGroup)
    if (-not $Plan.IsAurora) {
        & $add 'Instance class' $(if ($Plan.TargetInstanceClass) { "$($Plan.TargetInstanceClass) (source: $($Plan.CurrentInstanceClass))" } else { "unchanged ($($Plan.CurrentInstanceClass))" }) ([bool]$Plan.TargetInstanceClass)
        & $add 'Storage type' $(if ($Plan.TargetStorageType) { "$($Plan.TargetStorageType) (source: $($Plan.CurrentStorageType))" } else { "unchanged ($($Plan.CurrentStorageType))" }) ([bool]$Plan.TargetStorageType)
        & $add 'Allocated storage' $(if ($Plan.TargetAllocatedStorage) { "$($Plan.TargetAllocatedStorage) GiB (source: $($Plan.CurrentAllocatedStorage) GiB)" } else { "unchanged ($($Plan.CurrentAllocatedStorage) GiB)" }) ([bool]$Plan.TargetAllocatedStorage)
        if ($Plan.TargetIops) { & $add 'Provisioned IOPS' "$($Plan.TargetIops) (source: $(if ($Plan.CurrentIops) { $Plan.CurrentIops } else { '-' }))" $true }
        if ($Plan.TargetStorageThroughput) { & $add 'Storage throughput' "$($Plan.TargetStorageThroughput) MiB/s (source: $(if ($Plan.CurrentStorageThroughput) { $Plan.CurrentStorageThroughput } else { '-' }))" $true }
        & $add 'Storage config upgrade' $(if ($Plan.UpgradeStorageConfig) { 'yes' } else { 'no' }) ([bool]$Plan.UpgradeStorageConfig)
    }
    $tagText = @(Get-BGCreateTags -Plan $Plan | ForEach-Object { $_ -replace '^Key=', '' -replace ',Value=', '=' }) -join ', '
    & $add 'Tags' $(if ($tagText) { $tagText } else { 'none sent (managed by Terraform)' }) ([bool]$tagText)
    & $add 'Green identifiers' 'generated automatically by AWS' $false
Write-Host ""
    Write-Host "=== Blue/Green deployment summary ===" -ForegroundColor Cyan
    foreach ($r in $rows) { Write-Host ("  {0,-24}: {1}" -f $r.K, $r.V) -ForegroundColor $(if ($r.Chg) { 'Yellow' } else { 'Gray' }) }
    Write-Host "  (Yellow = changed vs. source, gray = unchanged)" -ForegroundColor DarkGray
    if ($Arguments) {
        Write-Log "BG Create planned command: $(Format-AwsCommand -Arguments $Arguments)" -NoConsole
    }
}

