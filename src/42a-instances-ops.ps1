function Start-RDS-Interactive {
    if (-not (Assert-WritableProfile 'Start instance')) { Read-Host "Press Enter to menu..."; return }
    $selected = @(Select-MultipleInstances -Title "Select Instances to START (SPACE to Select)" | Where-Object { $_ })
    if ($selected.Count -eq 0) { return }

    Show-Header
    Write-Host "Checking the current state of the selected instances..." -ForegroundColor DarkGray
    $fresh = Get-InstOpsFreshInstances

    $results = New-Object System.Collections.Generic.List[object]
    $instTargets = New-Object System.Collections.Generic.List[string]
    $clusterTargets = New-Object System.Collections.Generic.List[string]
    $clusterMembers = @{}
    foreach ($sel in $selected) {
        $id = [string]$sel.DBInstanceIdentifier
        $inst = $fresh[$id]
        if (-not $inst) { $results.Add((New-InstOpsResult -Id $id -Action 'start' -Result 'SKIPPED' -Detail 'instance no longer exists')); continue }
        $role = Get-InstOpsRole -Instance $inst
        if ($role.IsClusterMember) {
            # Cluster members are started together with their cluster (start-db-cluster), once per cluster
            if (-not $clusterMembers.ContainsKey($role.ClusterId)) { $clusterMembers[$role.ClusterId] = @(); $clusterTargets.Add($role.ClusterId) }
            $clusterMembers[$role.ClusterId] += $id
            continue
        }
        if ("$($inst.DBInstanceStatus)" -eq 'available') { $results.Add((New-InstOpsResult -Id $id -Action 'start' -Result 'SKIPPED' -Detail 'already running (available)')); continue }
        $instTargets.Add($id)
    }

    foreach ($c in @($clusterTargets)) {
        $sts = @(Get-InstOpsClusterStatuses -Fresh $fresh -ClusterId $c)
        if ($sts.Count -gt 0 -and @($sts | Where-Object { $_ -ne 'available' }).Count -eq 0) {
            $results.Add((New-InstOpsResult -Id $c -Action 'start-cluster' -Result 'SKIPPED' -Detail 'cluster already running (all instances available)'))
            [void]$clusterTargets.Remove($c)
        }
    }

    Write-Host "TO START:" -ForegroundColor Cyan
    foreach ($id in $instTargets) { Write-Host " - instance $id" }
    foreach ($c in $clusterTargets) { Write-Host " - cluster $c (selected members: $($clusterMembers[$c] -join ', ') - a cluster member can only be started with its cluster)" }
    foreach ($r in $results) { Write-Host " ! $($r.Id): $($r.Result) - $($r.Detail)" -ForegroundColor Yellow }

    if (($instTargets.Count + $clusterTargets.Count) -eq 0) {
        Show-InstOpsSummary -Results $results.ToArray() -Title "START SUMMARY"
        Read-Host "Press Enter to menu..."
        return
    }
    Show-ActionContext
    if (-not (Read-InstOpsYesNo -Prompt "Proceed? [Y/n]" -Default $true)) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $done = if ($global:DryRun) { 'DRY-RUN' } else { 'OK' }
    foreach ($id in $instTargets) {
        Write-Host "Starting '$id'..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", "start-db-instance", "--db-instance-identifier", $id, "--profile", $global:AWSProfile) | Out-Null
            $results.Add((New-InstOpsResult -Id $id -Action 'start' -Result $done))
        } catch {
            $results.Add((New-InstOpsResult -Id $id -Action 'start' -Result 'FAILED' -Detail "$($_.Exception.Message)"))
        }
    }
    foreach ($c in $clusterTargets) {
        Write-Host "Starting cluster '$c'..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", "start-db-cluster", "--db-cluster-identifier", $c, "--profile", $global:AWSProfile) | Out-Null
            $results.Add((New-InstOpsResult -Id $c -Action 'start-cluster' -Result $done -Detail "members: $($clusterMembers[$c] -join ', ')"))
        } catch {
            $results.Add((New-InstOpsResult -Id $c -Action 'start-cluster' -Result 'FAILED' -Detail "$($_.Exception.Message)"))
        }
    }

    Clear-InstanceCache
    Show-InstOpsSummary -Results $results.ToArray() -Title "START SUMMARY"
    Read-Host "Press Enter to menu..."
}

function Stop-RDS-Interactive {
    if (-not (Assert-WritableProfile 'Stop instance')) { Read-Host "Press Enter to menu..."; return }
    $selected = @(Select-MultipleInstances -Title "Select Instances to STOP (SPACE to Select)" | Where-Object { $_ })
    if ($selected.Count -eq 0) { return }

    Show-Header
    Write-Host "Checking the current state of the selected instances..." -ForegroundColor DarkGray
    $fresh = Get-InstOpsFreshInstances
    $bgm = Get-InstOpsBlueGreenMembership
    if (-not $bgm.Ok) {
        Write-Host "WARNING: Blue/Green deployments could not be read ($($bgm.Error))." -ForegroundColor Yellow
        if (-not (Read-InstOpsYesNo -Prompt "Continue WITHOUT the Blue/Green membership check? (y/N)" -Default $false)) {
            Write-Host "Operation cancelled." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
    }

    $results = New-Object System.Collections.Generic.List[object]
    $instTargets = New-Object System.Collections.Generic.List[string]
    $clusterTargets = New-Object System.Collections.Generic.List[string]
    $clusterMembers = @{}
    foreach ($sel in $selected) {
        $id = [string]$sel.DBInstanceIdentifier
        $inst = $fresh[$id]
        if (-not $inst) { $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result 'SKIPPED' -Detail 'instance no longer exists')); continue }
        $role = Get-InstOpsRole -Instance $inst
        $bgReason = Get-InstOpsBlueGreenReason -Instance $inst -Membership $bgm
        if ($bgReason) { $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result 'SKIPPED' -Detail "member of Blue/Green deployment $bgReason")); continue }
        if ($role.IsClusterMember) {
            if (-not $clusterMembers.ContainsKey($role.ClusterId)) { $clusterMembers[$role.ClusterId] = @(); $clusterTargets.Add($role.ClusterId) }
            $clusterMembers[$role.ClusterId] += $id
            continue
        }
        if ($role.IsReplica) { $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result 'SKIPPED' -Detail "read replica of '$($role.ReplicaSource)' - AWS cannot stop read replicas")); continue }
        if ($role.HasReplicas) { $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result 'SKIPPED' -Detail "has read replicas ($($role.Replicas -join ', ')) - AWS cannot stop a replication source")); continue }
        $st = "$($inst.DBInstanceStatus)"
        if ($st -eq 'stopped' -or $st -eq 'stopping') { $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result 'SKIPPED' -Detail "already $st")); continue }
        $instTargets.Add($id)
    }

    foreach ($c in @($clusterTargets)) {
        $sts = @(Get-InstOpsClusterStatuses -Fresh $fresh -ClusterId $c)
        if ($sts.Count -gt 0 -and @($sts | Where-Object { $_ -ne 'stopped' -and $_ -ne 'stopping' }).Count -eq 0) {
            foreach ($m in $clusterMembers[$c]) { $results.Add((New-InstOpsResult -Id $m -Action 'stop' -Result 'SKIPPED' -Detail "cluster '$c' is already stopped")) }
            [void]$clusterTargets.Remove($c)
        }
    }

    # Cluster members cannot be stopped one by one: offer stop-db-cluster (once per cluster) or skip them
    if ($clusterTargets.Count -gt 0) {
        $all = @(Get-CachedRDSInstances | Where-Object { $_ })
        Write-Host ""
        Write-Host "Aurora / Multi-AZ DB cluster members cannot be stopped individually - only the whole cluster can be stopped:" -ForegroundColor Yellow
        foreach ($c in $clusterTargets) {
            $members = @($all | Where-Object { [string]$_.DBClusterIdentifier -eq $c } | ForEach-Object { [string]$_.DBInstanceIdentifier })
            if ($members.Count -eq 0) { $members = $clusterMembers[$c] }
            Write-Host " - cluster $c (stops ALL its instances: $($members -join ', '))" -ForegroundColor Yellow
        }
        if (-not (Read-InstOpsYesNo -Prompt "Stop these cluster(s) instead? (y/N)" -Default $false)) {
            foreach ($c in $clusterTargets) {
                foreach ($m in $clusterMembers[$c]) { $results.Add((New-InstOpsResult -Id $m -Action 'stop' -Result 'SKIPPED' -Detail "member of cluster '$c' (cluster stop declined)")) }
            }
            $clusterTargets.Clear()
        }
    }

    Show-Header
    Write-Host "TO STOP:" -ForegroundColor Red
    foreach ($id in $instTargets) { Write-Host " - instance $id" -ForegroundColor Red }
    foreach ($c in $clusterTargets) { Write-Host " - cluster $c" -ForegroundColor Red }
    foreach ($r in $results) { Write-Host " ! $($r.Id): $($r.Result) - $($r.Detail)" -ForegroundColor Yellow }

    if (($instTargets.Count + $clusterTargets.Count) -eq 0) {
        Show-InstOpsSummary -Results $results.ToArray() -Title "STOP SUMMARY"
        Read-Host "Press Enter to menu..."
        return
    }
    Write-Host ""
    Write-Host "NOTE: AWS automatically STARTS a stopped instance/cluster again after 7 days." -ForegroundColor Yellow

    if (-not (Confirm-CriticalAction -Action 'STOP' -Resources @(@($instTargets) + @($clusterTargets)) -CaseInsensitive)) {
        Write-Host "  Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $done = if ($global:DryRun) { 'DRY-RUN' } else { 'OK' }
    foreach ($id in $instTargets) {
        Write-Host "Stopping '$id'..." -ForegroundColor Yellow
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", "stop-db-instance", "--db-instance-identifier", $id, "--profile", $global:AWSProfile) | Out-Null
            $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result $done))
        } catch {
            $results.Add((New-InstOpsResult -Id $id -Action 'stop' -Result 'FAILED' -Detail "$($_.Exception.Message)"))
        }
    }
    foreach ($c in $clusterTargets) {
        Write-Host "Stopping cluster '$c'..." -ForegroundColor Yellow
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", "stop-db-cluster", "--db-cluster-identifier", $c, "--profile", $global:AWSProfile) | Out-Null
            $results.Add((New-InstOpsResult -Id $c -Action 'stop-cluster' -Result $done -Detail "selected members: $($clusterMembers[$c] -join ', ')"))
        } catch {
            $results.Add((New-InstOpsResult -Id $c -Action 'stop-cluster' -Result 'FAILED' -Detail "$($_.Exception.Message)"))
        }
    }

    Clear-InstanceCache
    Show-InstOpsSummary -Results $results.ToArray() -Title "STOP SUMMARY"
    Read-Host "Press Enter to menu..."
}
function Select-InstOpsParameterGroup {
    <#
    .DESCRIPTION
    Menu of the parameter groups of one family (plus 'default.<family>') for a major upgrade.
    Returns @{ Ok = $true; Name } or @{ Ok = $false } on cancel / API error.
    #>
    param([string]$Family, [switch]$Cluster, [string]$Current, [string]$What = 'parameter group')
    $force = $false
    while ($true) {
        try {
            $groups = @(Get-ParameterGroupsByFamily -Family $Family -Cluster:$Cluster -Force:$force | Where-Object { $_ })
        } catch {
            Write-Host "Could not read the $What options of family '$Family' ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
            return [PSCustomObject]@{ Ok = $false; Name = $null }
        }
        $force = $false
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($g in $groups) { if ($g.DBParameterGroupName -and -not $names.Contains([string]$g.DBParameterGroupName)) { $names.Add([string]$g.DBParameterGroupName) } }
        $def = "default.$Family"
        if (-not $names.Contains($def)) { $names.Add($def) }
        $options = @($names | ForEach-Object {
            if ($_ -eq $def) { "$_ (AWS default - custom settings of '$Current' are NOT carried over)" } else { $_ }
        })
        $options += "Cancel"
        $r = Resolve-MenuResult -Result (Show-Menu -Title "Select the $What for family $Family (current: $Current)" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return [PSCustomObject]@{ Ok = $false; Name = $null } }
        return [PSCustomObject]@{ Ok = $true; Name = $names[$r.Index] }
    }
}

function Select-InstOpsOptionGroup {
    # DBO-12: a major upgrade needs an option group that belongs to the TARGET major version. Lists the custom groups
    # AWS offers for the engine and that major version; returns @{ Ok; Name }. Ok = $false refuses the upgrade.
    param([string]$Engine, [string]$TargetVersion)
    $parts = @("$TargetVersion" -split '\.')
    $major = if ($Engine -like 'mysql*' -or $Engine -like 'mariadb*') { (@($parts[0..1]) -join '.') } else { $parts[0] }
    try {
        $data = Invoke-AwsJson -Arguments @('rds', 'describe-option-groups', '--engine-name', $Engine, '--major-engine-version', $major, '--profile', $global:AWSProfile)
    } catch {
        Write-Host "Option groups could not be read ($(Get-AwsErrorKind $_)) - the upgrade is refused." -ForegroundColor Red
        return @{ Ok = $false; Name = $null }
    }
    $names = @(@($data.OptionGroupsList) | ForEach-Object { [string]$_.OptionGroupName } | Where-Object { $_ -and $_ -notlike 'default:*' })
    if ($names.Count -eq 0) {
        Write-Host "No custom option group exists for $Engine $major. Create one for that major version first - the upgrade is refused." -ForegroundColor Red
        return @{ Ok = $false; Name = $null }
    }
    for ($i = 0; $i -lt $names.Count; $i++) { Write-Host ("  [{0}] {1}" -f ($i + 1), $names[$i]) }
    $ans = "$(Read-Host "Option group for $Engine $major [1-$($names.Count), Enter = cancel]")".Trim()
    $n = 0
    if (-not [int]::TryParse($ans, [ref]$n) -or $n -lt 1 -or $n -gt $names.Count) { return @{ Ok = $false; Name = $null } }
    return @{ Ok = $true; Name = $names[$n - 1] }
}

function Get-InstOpsUpgradeArguments {
    <#
    .DESCRIPTION
    modify-db-instance / modify-db-cluster arguments of an engine upgrade.
    Plan: IsCluster, IsAurora, InstanceId, ClusterId, TargetVersion, IsMajor, ApplyNow,
          ParameterGroup (instance), ClusterParameterGroup, InstanceParameterGroup (Aurora major only).
    #>
    param($Plan)
    if ($Plan.IsCluster) {
        $a = @("rds", "modify-db-cluster", "--db-cluster-identifier", $Plan.ClusterId, "--engine-version", $Plan.TargetVersion)
        if ($Plan.IsMajor) { $a += "--allow-major-version-upgrade" }
        if ($Plan.ClusterParameterGroup) { $a += @("--db-cluster-parameter-group-name", $Plan.ClusterParameterGroup) }
        if ($Plan.IsAurora -and $Plan.IsMajor -and $Plan.InstanceParameterGroup) { $a += @("--db-instance-parameter-group-name", $Plan.InstanceParameterGroup) }
    } else {
        $a = @("rds", "modify-db-instance", "--db-instance-identifier", $Plan.InstanceId, "--engine-version", $Plan.TargetVersion)
        if ($Plan.IsMajor) { $a += "--allow-major-version-upgrade" }
        if ($Plan.ParameterGroup) { $a += @("--db-parameter-group-name", $Plan.ParameterGroup) }
        if ($Plan.OptionGroup) { $a += @("--option-group-name", $Plan.OptionGroup) }   # DBO-12
    }
    if ($Plan.ApplyNow) { $a += "--apply-immediately" }
    $a += @("--output", "json", "--profile", $global:AWSProfile)
    return $a
}

function Write-InstOpsMonitoringTag {
    param($Instance)
    $monTagVal = (@($Instance.TagList) | Where-Object { $_ -and $_.Key -eq "SSG-MONITORING" } | Select-Object -First 1).Value
    if (-not $monTagVal) { $monTagVal = "(no tag)" }
    $monColor = if ($monTagVal -eq "ENABLE") { "Red" } elseif ($monTagVal -eq "DISABLE") { "Green" } else { "Gray" }
    Write-Host "SSG-MONITORING: $monTagVal" -ForegroundColor $monColor
}

function Upgrade-Database-Interactive {
    if (!$global:SelectedInstance) {
        Write-Host "No active instance selected. Please select an instance first." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }
    if (-not (Assert-WritableProfile 'Engine upgrade')) { Read-Host "Press Enter to menu..."; return }

    $selId = [string]$global:SelectedInstance.DBInstanceIdentifier
    Show-Header
    Write-Host "Reading the current state of '$selId'..." -ForegroundColor DarkGray
    $instance = Get-CurrentInstanceObject -InstanceId $selId -Force
    if (-not $instance) {
        Write-Host "Instance '$selId' was not found (deleted, or the list could not be read)." -ForegroundColor Red
        Read-Host "Press Enter to menu..."
        return
    }
    $global:SelectedInstance = $instance

    $role = Get-InstOpsRole -Instance $instance
    $engine = [string]$instance.Engine
    $curVer = [string]$instance.EngineVersion

    # Aurora / Multi-AZ DB cluster: the engine version belongs to the cluster
    $cluster = $null
    if ($role.IsClusterMember) {
        try {
            $cd = Invoke-AwsJson -Arguments @("rds", "describe-db-clusters", "--db-cluster-identifier", $role.ClusterId, "--profile", $global:AWSProfile)
            if ($cd -and $cd.DBClusters) { $cluster = @($cd.DBClusters)[0] }
        } catch {
            Write-Host "Could not read cluster '$($role.ClusterId)' ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..."
            return
        }
        if ($cluster -and $cluster.EngineVersion) { $curVer = [string]$cluster.EngineVersion }
    }

    $force = $false
    $curInfo = $null
    $selectedTarget = $null
    while ($true) {
        Show-Header
        Write-Host "UPGRADE DATABASE ENGINE" -ForegroundColor Yellow
        Write-Host "------------------------------------------"
        Write-Host "Current Instance: $selId" -ForegroundColor White
        if ($role.IsClusterMember) { Write-Host "Cluster:          $($role.ClusterId) (the whole cluster is upgraded)" -ForegroundColor White }
        Write-Host "Current Engine:   $engine" -ForegroundColor White
        Write-Host "Current Version:  $curVer" -ForegroundColor White
        Write-Host "Status:           $($instance.DBInstanceStatus)" -ForegroundColor White
        Write-Host "------------------------------------------"
        Write-Host "Fetching available upgrade versions..." -ForegroundColor Green
        try {
            $curInfo = Get-EngineVersionInfo -Engine $engine -EngineVersion $curVer -Force:$force
        } catch {
            Write-Host "Error fetching upgrade info ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..."
            return
        }
        $force = $false
        $targets = @(@($curInfo.ValidUpgradeTarget) | Where-Object { $_ -and $_.EngineVersion } | Get-SortedEngineVersions)
        if (-not $curInfo -or $targets.Count -eq 0) {
            Write-Host "No valid upgrade targets found for this version ($curVer)." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $options = @($targets | ForEach-Object { "$($_.EngineVersion) $(if ($_.IsMajorVersionUpgrade) { '[MAJOR]' } else { '[minor]' }) - $($_.Description)" })
        $options += "Cancel"
        $r = Resolve-MenuResult -Result (Show-Menu -Title "Select Target Version (Current: $curVer)" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return }
        $selectedTarget = $targets[$r.Index]
        break
    }

    $targetVer = [string]$selectedTarget.EngineVersion
    $isMajor = ($selectedTarget.IsMajorVersionUpgrade -eq $true -or "$($selectedTarget.IsMajorVersionUpgrade)" -eq 'True')
    $plan = [PSCustomObject]@{
        IsCluster = $role.IsClusterMember; IsAurora = $role.IsAurora; InstanceId = $selId; ClusterId = $role.ClusterId
        TargetVersion = $targetVer; IsMajor = $isMajor; ApplyNow = $false
        ParameterGroup = $null; ClusterParameterGroup = $null; InstanceParameterGroup = $null; OptionGroup = $null
    }

    Show-Header
    Write-Host "UPGRADE: $selId $curVer -> $targetVer $(if ($isMajor) { '[MAJOR]' } else { '[minor]' })" -ForegroundColor Magenta
    Write-Host "------------------------------------------"

    # --- Major upgrade: parameter groups must belong to the TARGET family ---
    if ($isMajor) {
        $curFamily = [string]$curInfo.DBParameterGroupFamily
        $targetFamily = $null
        try {
            $fmap = Get-EngineFamilyMap -Engine $engine
            if ($fmap -and $fmap.ContainsKey($targetVer)) { $targetFamily = [string]$fmap[$targetVer] }
            if (-not $targetFamily) {
                $ti = Get-EngineVersionInfo -Engine $engine -EngineVersion $targetVer
                if ($ti) { $targetFamily = [string]$ti.DBParameterGroupFamily }
            }
        } catch {
            Write-Host "Could not determine the parameter group family of $targetVer ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Yellow
        }

        $curPg = [string](@($instance.DBParameterGroups) | Where-Object { $_ } | Select-Object -First 1).DBParameterGroupName
        $curCpg = if ($cluster) { [string]$cluster.DBClusterParameterGroup } else { '' }
        $instPgCustom = @()
        if ($role.IsAurora) {
            # one instance parameter group is applied to every instance of the cluster
            $members = @(Get-CachedRDSInstances | Where-Object { $_ -and [string]$_.DBClusterIdentifier -eq $role.ClusterId })
            if ($members.Count -eq 0) { $members = @($instance) }
            $instPgCustom = @($members | ForEach-Object { @($_.DBParameterGroups) | Where-Object { $_ } | ForEach-Object { [string]$_.DBParameterGroupName } } | Where-Object { $_ -and $_ -notlike 'default.*' } | Select-Object -Unique)
        } elseif (-not $role.IsClusterMember -and $curPg -and $curPg -notlike 'default.*') {
            $instPgCustom = @($curPg)
        }
        $needCluster = ($role.IsClusterMember -and $curCpg -and $curCpg -notlike 'default.*')
        $needInstance = ($instPgCustom.Count -gt 0 -and ($role.IsAurora -or -not $role.IsClusterMember))

        if (($needCluster -or $needInstance) -and -not $targetFamily) {
            Write-Host "The instance uses a custom parameter group, but the target family is unknown - AWS may reject the upgrade." -ForegroundColor Yellow
            if (-not (Read-InstOpsYesNo -Prompt "Continue without changing parameter groups? (y/N)" -Default $false)) { Write-Host "Operation cancelled." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }
        } elseif ($targetFamily -and $targetFamily -ne $curFamily) {
            Write-Host "Parameter group family: $curFamily -> $targetFamily" -ForegroundColor Cyan
            if ($needCluster) {
                Write-Host "Custom cluster parameter group '$curCpg' cannot be used with $targetFamily - choose one of the target family." -ForegroundColor Yellow
                $pick = Select-InstOpsParameterGroup -Family $targetFamily -Cluster -Current $curCpg -What 'cluster parameter group'
                if (-not $pick.Ok) { Write-Host "Operation cancelled." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }
                $plan.ClusterParameterGroup = $pick.Name
            }
            if ($needInstance) {
                Write-Host "Custom parameter group(s) '$($instPgCustom -join ', ')' cannot be used with $targetFamily - choose one of the target family." -ForegroundColor Yellow
                $pick = Select-InstOpsParameterGroup -Family $targetFamily -Current ($instPgCustom -join ', ') -What 'parameter group'
                if (-not $pick.Ok) { Write-Host "Operation cancelled." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }
                if ($role.IsAurora) { $plan.InstanceParameterGroup = $pick.Name } else { $plan.ParameterGroup = $pick.Name }
            }
        }
        $customOg = @(@($instance.OptionGroupMemberships) | Where-Object { $_ -and $_.OptionGroupName -and [string]$_.OptionGroupName -notlike 'default:*' })
        if ($customOg.Count -gt 0 -and $isMajor -and -not $role.IsAurora) {
            # DBO-12: the option group must belong to the target major version - pick one, or refuse before the call
            $og = Select-InstOpsOptionGroup -Engine ([string]$instance.Engine) -TargetVersion $targetVer
            if (-not $og.Ok) { Write-Host "Operation cancelled." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }
            $plan.OptionGroup = $og.Name
        } elseif ($customOg.Count -gt 0 -and -not $isMajor) {
            Write-Host "INFO: custom option group '$($customOg[0].OptionGroupName)' is kept (no major version change)." -ForegroundColor DarkGray
        } elseif ($customOg.Count -gt 0 -and $role.IsAurora) {
            Write-Host "INFO: Aurora cluster upgrade does not change instance option group '$($customOg[0].OptionGroupName)'." -ForegroundColor DarkGray
        }
        if ((Get-ProfileEnvironmentClass) -eq 'PROD') {
            Write-Host "INFO: for PROD major upgrades a Blue/Green deployment (minimal downtime, tested Green first) is recommended." -ForegroundColor Cyan
        }
    }

    if ($role.HasReplicas) {
        Write-Host "WARNING: '$selId' has read replicas ($($role.Replicas -join ', '))." -ForegroundColor Yellow
        Write-Host "         Upgrade order matters: MySQL/MariaDB replicas must be upgraded BEFORE the source; PostgreSQL in-region replicas are upgraded with the source (cross-region replicas are not)." -ForegroundColor Yellow
    }
    if ($role.IsReplica) {
        Write-Host "NOTE: '$selId' is a read replica of '$($role.ReplicaSource)'." -ForegroundColor Yellow
    }
    if ("$($instance.DBInstanceStatus)" -ne 'available') {
        Write-Host "WARNING: the instance status is '$($instance.DBInstanceStatus)' - AWS only accepts modifications when it is 'available'." -ForegroundColor Yellow
    }

    # --- Monitoring tag (M) ---
    Write-Host "------------------------------------------"
    Write-InstOpsMonitoringTag -Instance $instance
    Write-Host "REMINDER: Disable monitoring before proceeding!" -ForegroundColor Red -BackgroundColor Yellow
    Write-Host "------------------------------------------"
    while ($true) {
        $preKey = Read-Host "[M] Toggle SSG-MONITORING | [Enter] Continue with upgrade"
        if ($preKey -ne "M" -and $preKey -ne "m") { break }
        Invoke-MonitoringTagToggle -InstanceId $instance.DBInstanceIdentifier -InstanceArn $instance.DBInstanceArn -TagList $instance.TagList | Out-Null
        $refreshed = Get-CurrentInstanceObject -InstanceId $selId -Force
        if ($refreshed) { $instance = $refreshed; $global:SelectedInstance = $refreshed }
        Write-InstOpsMonitoringTag -Instance $instance
    }

    # --- Pre-upgrade snapshot ---
    $snapIsCluster = $role.IsClusterMember
    $snapSource = if ($snapIsCluster) { $role.ClusterId } else { $selId }
    $snapName = New-InstOpsSnapshotName -Prefix 'rds-before-upgrade' -Id $snapSource
    Write-Host ""
    Write-Host "[Snapshot Options] $(if ($snapIsCluster) { "Cluster snapshot of '$snapSource'" } else { "Instance snapshot of '$snapSource'" })" -ForegroundColor Cyan
    Write-Host "Default Name: $snapName" -ForegroundColor Gray
    $wantSnap = $true
    while ($true) {
        $snapChoice = "$(Read-Host "Create Pre-Upgrade Snapshot? [Y=Yes (Default) / n=No / c=Change Name]")".Trim()
        if (-not $snapChoice -or $snapChoice -match '^(?i)(y|yes)$') { break }
        if ($snapChoice -match '^(?i)(n|no)$') { $wantSnap = $false; break }
        if ($snapChoice -match '^(?i)c$') { $snapName = Read-InstOpsSnapshotName -Default $snapName; break }
        Write-Host "  Please answer y, n or c." -ForegroundColor Yellow
    }
    $waitSnap = $false
    if ($wantSnap) {
        $quotaOk = if ($snapIsCluster) { Confirm-SnapshotQuota -ClusterSlots 1 } else { Confirm-SnapshotQuota -InstanceSlots 1 }
        if (-not $quotaOk) { Write-Host "Operation cancelled (snapshot quota)." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }
        if (-not $global:DryRun) {
            $waitSnap = Read-InstOpsYesNo -Prompt "Wait until the snapshot is 'available' before starting the upgrade? [Y/n]" -Default $true
        }
    } else {
        Write-Log "Skipping pre-upgrade snapshot." -ForegroundColor Yellow
    }

    Write-Host ""
    $plan.ApplyNow = Read-InstOpsYesNo -Prompt "Apply Immediately? (y/N) [N = next maintenance window]" -Default $false

    Show-Header
    Write-Host "UPGRADE CONFIRMATION" -ForegroundColor Magenta
    Write-Host "------------------------------------------"
    Write-Host "Target:         $(if ($plan.IsCluster) { "cluster $($plan.ClusterId)" } else { "instance $selId" })" -ForegroundColor White
    Write-Host "Version:        $curVer -> $targetVer $(if ($isMajor) { '[MAJOR]' } else { '[minor]' })" -ForegroundColor Yellow
    if ($plan.ParameterGroup) { Write-Host "Parameter group: $($plan.ParameterGroup)" -ForegroundColor White }
    if ($plan.ClusterParameterGroup) { Write-Host "Cluster parameter group: $($plan.ClusterParameterGroup)" -ForegroundColor White }
    if ($plan.InstanceParameterGroup) { Write-Host "Instance parameter group: $($plan.InstanceParameterGroup)" -ForegroundColor White }
    if ($plan.OptionGroup) { Write-Host "Option group:   $($plan.OptionGroup)" -ForegroundColor White }
    Write-Host "Snapshot:       $(if ($wantSnap) { $snapName } else { 'none' })" -ForegroundColor White
    Write-Host "Apply:          $(if ($plan.ApplyNow) { 'IMMEDIATELY (downtime now)' } else { 'next maintenance window' })" -ForegroundColor White
    $confirmId = if ($plan.IsCluster) { $plan.ClusterId } else { $selId }
    if (-not (Confirm-CriticalAction -Action 'UPGRADE' -Resources @($confirmId))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    if ($wantSnap) {
        Write-Host "Creating snapshot '$snapName'..." -ForegroundColor Green
        $snapOk = $true
        try {
            if ($snapIsCluster) {
                $snapArgs = @("rds", "create-db-cluster-snapshot", "--db-cluster-identifier", $snapSource, "--db-cluster-snapshot-identifier", $snapName, "--profile", $global:AWSProfile)
            } else {
                $snapArgs = @("rds", "create-db-snapshot", "--db-instance-identifier", $snapSource, "--db-snapshot-identifier", $snapName, "--profile", $global:AWSProfile)
            }
            Invoke-AWS-WithRetry -Arguments $snapArgs | Out-Null
            Write-Host "Snapshot creation initiated." -ForegroundColor Green
        } catch {
            $snapOk = $false
            Write-Host "Failed to create snapshot: $($_.Exception.Message)" -ForegroundColor Red
            if (-not (Read-InstOpsYesNo -Prompt "Continue with the upgrade WITHOUT a snapshot? (y/N)" -Default $false)) { Write-Host "Operation cancelled." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }
        }
        if ($snapOk -and $waitSnap) {
            $ready = Wait-InstOpsSnapshotsAvailable -Snapshots @([PSCustomObject]@{ Name = $snapName; IsCluster = $snapIsCluster })
            if (-not $ready -and -not (Read-InstOpsYesNo -Prompt "The snapshot is not available yet. Start the upgrade anyway? (y/N)" -Default $false)) {
                Write-Host "Operation cancelled (the snapshot keeps being created)." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."
                return
            }
        }
    }

    Write-Host "Initiating modification..." -ForegroundColor Green
    try {
        $res = Invoke-AwsJson -Arguments (Get-InstOpsUpgradeArguments -Plan $plan)
        Clear-InstanceCache
        if ($global:DryRun) {
            Write-Host "[DRY-RUN] Nothing was changed." -ForegroundColor Magenta
        } else {
            Write-Host "Upgrade request accepted." -ForegroundColor Cyan
            if ($plan.IsCluster) {
                $status = if ($res -and $res.DBCluster) { $res.DBCluster.Status } else { '?' }
                $pending = if ($res -and $res.DBCluster -and $res.DBCluster.PendingModifiedValues) { $res.DBCluster.PendingModifiedValues.EngineVersion } else { $null }
            } else {
                $status = if ($res -and $res.DBInstance) { $res.DBInstance.DBInstanceStatus } else { '?' }
                $pending = if ($res -and $res.DBInstance -and $res.DBInstance.PendingModifiedValues) { $res.DBInstance.PendingModifiedValues.EngineVersion } else { $null }
            }
            Write-Host "Status: $status" -ForegroundColor Gray
            if ($pending) { Write-Host "Pending engine version: $pending $(if (-not $plan.ApplyNow) { '(applied in the next maintenance window)' })" -ForegroundColor Gray }
        }
    } catch {
        Write-Host "Upgrade failed ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..."
}
