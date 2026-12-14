function Start-RDS-Interactive {
    if (-not (Assert-WritableProfile 'Start instance')) { Read-Host "Press Enter to menu..."; return }
    $selected = @(Select-MultipleInstances -Title "Select Instances to START (SPACE to Select)" | Where-Object { $_ })
    if ($selected.Count -eq 0) { return }

    Show-Header
    Write-Host "Checking the current state of the selected instances..." -ForegroundColor DarkGray
    $fresh = Get-InstOpsFreshInstances -MaxCacheAgeSeconds 5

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
    $instFresh = ($null -ne $global:RDSInstancesCache -and $global:RDSInstancesCacheTime -and $global:RDSInstancesCacheKey -eq (Get-SessionCacheKey) -and ((Get-Date) - $global:RDSInstancesCacheTime).TotalSeconds -lt 5)
    if ($instFresh) {
        $fresh = Get-InstOpsFreshInstances -MaxCacheAgeSeconds 5
        $bgm = Get-InstOpsBlueGreenMembership
    } else {
        $par = Update-RdsAndBGCacheParallel -Force
        $fresh = Get-InstOpsFreshInstances -MaxCacheAgeSeconds $(if ($par.InstancesOk) { 15 } else { 0 })
        $bgm = Get-InstOpsBlueGreenMembership -UseFreshCache:$par.BGDeploymentsOk
    }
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

function Wait-InstOpsResourceAvailable {
    <#
    .DESCRIPTION
    Polls an RDS instance or cluster until it reaches 'available' (including all cluster members),
    then waits -SettleSeconds and re-checks once to catch automatic post-start backups/snapshots
    that AWS often initiates shortly after start-db-instance / start-db-cluster.
    ESC skips the wait. Returns $true when stably available, $false when skipped, failed or timed out.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ResourceId,
        [switch]$IsCluster,
        [int]$IntervalSeconds = 15,
        [int]$SettleSeconds = 30,
        [int]$TimeoutMinutes = 60
    )
    $start = Get-Date
    $errors = 0
    $settled = $false
    $resLabel = if ($IsCluster) { "cluster '$ResourceId'" } else { "instance '$ResourceId'" }
    Write-Host "Waiting for $resLabel to become 'available' (checked every ${IntervalSeconds}s, ESC = stop waiting)..." -ForegroundColor Cyan

    while ($true) {
        $status = $null
        $notReadyMembers = @()
        try {
            if ($IsCluster) {
                $cd = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--db-cluster-identifier', $ResourceId, '--profile', $global:AWSProfile)
                $cl = if ($cd -and $cd.DBClusters) { @($cd.DBClusters)[0] } else { $null }
                if (-not $cl) { Write-Host "  Cluster '$ResourceId' was not found." -ForegroundColor Red; return $false }
                $status = [string]$cl.Status
                if ($status -eq 'available') {
                    $md = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--filters', "Name=db-cluster-id,Values=$ResourceId", '--profile', $global:AWSProfile)
                    foreach ($m in @($md.DBInstances | Where-Object { $_ })) {
                        if ([string]$m.DBInstanceStatus -ne 'available') {
                            $notReadyMembers += "$($m.DBInstanceIdentifier): $($m.DBInstanceStatus)"
                        }
                    }
                }
            } else {
                $idObj = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--db-instance-identifier', $ResourceId, '--profile', $global:AWSProfile)
                $inst = if ($idObj -and $idObj.DBInstances) { @($idObj.DBInstances)[0] } else { $null }
                if (-not $inst) { Write-Host "  Instance '$ResourceId' was not found." -ForegroundColor Red; return $false }
                $status = [string]$inst.DBInstanceStatus
            }
            $errors = 0
        } catch {
            $errors++
            Write-Host "  $($ResourceId): could not read status ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Yellow
            if ($errors -ge 5) { Write-Host "  Giving up after repeated errors." -ForegroundColor Red; return $false }
        }

        if ($status -match '^(?i)(failed|incompatible-parameters|incompatible-option-group|incompatible-network|restore-error|storage-full|deleted|deleting)$') {
            Write-Host "  $($ResourceId): $status - cannot proceed with upgrade." -ForegroundColor Red
            return $false
        }

        if ($status -eq 'available' -and $notReadyMembers.Count -eq 0) {
            if (-not $settled -and $SettleSeconds -gt 0) {
                $settled = $true
                Write-Host "  $($ResourceId): available - waiting ${SettleSeconds}s to ensure AWS does not start a post-start backup (ESC = continue now)..." -ForegroundColor Green
                $settleSlices = [math]::Max(1, $SettleSeconds * 4)
                for ($si = 0; $si -lt $settleSlices; $si++) {
                    if (Test-InstOpsEscPressed) { Write-Host "  Settle wait skipped (ESC)." -ForegroundColor Yellow; return $true }
                    if (($si % 20) -eq 0) { try { Invoke-BGWatcherTick | Out-Null } catch { Write-RdsIgnored $_ } }
                    Start-Sleep -Milliseconds 250
                }
                continue
            }
            Write-Host "  $($ResourceId): available (ready for upgrade)" -ForegroundColor Green
            try { Send-BGNotification -Title 'RDS Ready for Upgrade' -Message "$resLabel is now available and ready for engine upgrade." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
            return $true
        }

        if ($settled) {
            $settled = $false
            $extra = if ($notReadyMembers.Count -gt 0) { " ($($notReadyMembers -join ', '))" } else { '' }
            Write-Host "  $($ResourceId): entered '$status'$extra (post-start backup/activity) - waiting until 'available' again..." -ForegroundColor Yellow
        } elseif ($status) {
            $extra = if ($notReadyMembers.Count -gt 0) { " (members: $($notReadyMembers -join ', '))" } else { '' }
            Write-Host "  $($ResourceId): $status$extra" -ForegroundColor DarkGray
        }

        if (((Get-Date) - $start).TotalMinutes -ge $TimeoutMinutes) {
            Write-Host "Timed out after $TimeoutMinutes minutes waiting for $resLabel to become 'available'." -ForegroundColor Yellow
            return $false
        }
        $slices = [math]::Max(1, $IntervalSeconds * 4)
        for ($i = 0; $i -lt $slices; $i++) {
            if (Test-InstOpsEscPressed) { Write-Host "Wait skipped (ESC)." -ForegroundColor Yellow; return $false }
            if (($i % 20) -eq 0) { try { Invoke-BGWatcherTick | Out-Null } catch { Write-RdsIgnored $_ } }
            Start-Sleep -Milliseconds 250
        }
    }
}

function Invoke-InstOpsOfferStopAfterCancel {
    param(
        [string]$ResourceId,
        [switch]$IsCluster,
        [switch]$NoPrompt
    )
    if ($global:DryRun -or [string]::IsNullOrWhiteSpace($ResourceId)) { return }
    $resLabel = if ($IsCluster) { 'Cluster' } else { 'Instance' }
    if (-not $NoPrompt) {
        Write-Host ""
        if (-not (Read-InstOpsYesNo -Prompt "$resLabel '$ResourceId' was STOPPED before this upgrade flow. Stop it again now? [Y/n]" -Default $true)) { return }
    }
    $stopArgs = if ($IsCluster) {
        @('rds', 'stop-db-cluster', '--db-cluster-identifier', $ResourceId, '--profile', $global:AWSProfile)
    } else {
        @('rds', 'stop-db-instance', '--db-instance-identifier', $ResourceId, '--profile', $global:AWSProfile)
    }
    try {
        Write-Host "Stopping $resLabel '$ResourceId'..." -ForegroundColor Yellow
        Invoke-AWS-WithRetry -Arguments $stopArgs | Out-Null
        Clear-InstanceCache
        Write-Host "Stop initiated for '$ResourceId'." -ForegroundColor Green
    } catch {
        Write-Host "Failed to stop '$ResourceId' ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
    }
}

function Register-InstOpsUpgradeTracking {
    # Notifications: auto-track the engine upgrade (ALWAYS / ASK / DISABLED from the notification config), matching Blue/Green.
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [string]$FromVersion,
        [string]$ResourceArn,
        [switch]$WasStopped
    )
    $targetId = if ($Plan.IsCluster) { [string]$Plan.ClusterId } else { [string]$Plan.InstanceId }
    $resType = if ($Plan.IsCluster) { 'cluster' } else { 'instance' }
    $region = $null
    if ($ResourceArn -and $ResourceArn -match '^arn:[^:]+:rds:([^:]+):') { $region = $Matches[1] }
    try {
        $notifCfg = Get-BGNotificationConfig
        $shouldTrack = $false
        if ($notifCfg.AutoTrackOnCreate -eq 'ALWAYS') {
            $shouldTrack = $true
            $stopNote = if ($WasStopped) { ' and prompted to stop it again' } else { '' }
            Write-Host "`n[Notifications] Auto-tracking enabled. You will be notified$stopNote when the engine upgrade finishes." -ForegroundColor Green
        } elseif ($notifCfg.AutoTrackOnCreate -eq 'ASK' -or $WasStopped) {
            $stopNote = if ($WasStopped) { ' and prompt to stop it again' } else { '' }
            $ans = Read-Host "`nTrack this engine upgrade and notify when finished (Toast + Sound$stopNote)? (Y/n)"
            if ($ans -notmatch '^(?i)n') { $shouldTrack = $true }
        }
        if ($shouldTrack) {
            $added = Add-TrackedEngineUpgrade -ResourceId $targetId -ResourceType $resType -FromVersion $FromVersion -TargetVersion ([string]$Plan.TargetVersion) -Profile $global:AWSProfile -Region $region -WasStopped:$WasStopped
            if ($added) {
                Write-Host "Engine upgrade registered for notifications! ($targetId -> $($Plan.TargetVersion))" -ForegroundColor Green
            }
        }
    } catch {
        Write-Log "Could not register engine upgrade for tracking: $_" -ForegroundColor DarkGray
    }
}

function Upgrade-Database-Interactive {
    # Without -InstanceId: instance(s) from the list, then the wizard for each in turn ('q' between them stops).
    param([string]$InstanceId)
    if (-not (Assert-WritableProfile 'Engine upgrade')) { Read-Host "Press Enter to menu..."; return }
    if (-not $InstanceId) {
        $picked = @(Select-RdsInstanceList -Title 'Upgrade Database Engine - DB instance(s): Enter = this one, SPACE = several (F5 = refresh)')
        for ($n = 0; $n -lt $picked.Count; $n++) {
            if ($global:RestartSessionSelection) { return }
            $id = [string]$picked[$n].DBInstanceIdentifier
            if ($n -gt 0 -and "$(Read-Host "Next instance: '$id' ($($n + 1)/$($picked.Count)). [Enter] continue, q = stop")".Trim() -ieq 'q') { return }
            Upgrade-Database-Interactive -InstanceId $id
        }
        return
    }

    $selId = $InstanceId
    Show-Header
    Write-Host "Reading the current state of '$selId'..." -ForegroundColor DarkGray
    $instance = Get-CurrentInstanceObject -InstanceId $selId -Force
    if (-not $instance) {
        Write-Host "Instance '$selId' was not found (deleted, or the list could not be read)." -ForegroundColor Red
        Read-Host "Press Enter to menu..."
        return
    }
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

    # --- Stopped resource: start first and wait for stable 'available' (including any post-start backup) ---
    $wasStopped = $false
    $startTargetId = if ($role.IsClusterMember) { $role.ClusterId } else { $selId }
    $curStatus = if ($role.IsClusterMember -and $cluster) { [string]$cluster.Status } else { [string]$instance.DBInstanceStatus }
    if ($curStatus -eq 'stopped') {
        $resKindLabel = if ($role.IsClusterMember) { "cluster '$startTargetId'" } else { "instance '$startTargetId'" }
        Show-Header
        Write-Host "UPGRADE DATABASE ENGINE - DATABASE IS STOPPED" -ForegroundColor Yellow
        Write-Host "------------------------------------------"
        Write-Host "Selected $resKindLabel is currently STOPPED." -ForegroundColor Yellow
        Write-Host "AWS RDS requires it to be 'available' before upgrading the engine." -ForegroundColor Gray
        Write-Host "After starting, AWS may also run an automatic backup before it settles in 'available'." -ForegroundColor DarkGray
        Write-Host "The tool will remember that it was STOPPED and ask whether to stop it again after the upgrade completes." -ForegroundColor Cyan
        Write-Host ""
        if (-not (Read-InstOpsYesNo -Prompt "Start $resKindLabel now and wait until it is 'available'? [Y/n]" -Default $true)) {
            Write-Host "Operation cancelled." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $startArgs = if ($role.IsClusterMember) {
            @('rds', 'start-db-cluster', '--db-cluster-identifier', $startTargetId, '--profile', $global:AWSProfile)
        } else {
            @('rds', 'start-db-instance', '--db-instance-identifier', $startTargetId, '--profile', $global:AWSProfile)
        }
        try {
            Write-Host "Starting $resKindLabel..." -ForegroundColor Cyan
            Invoke-AWS-WithRetry -Arguments $startArgs | Out-Null
            Clear-InstanceCache
            $wasStopped = $true
        } catch {
            Write-Host "Failed to start $resKindLabel ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..."
            return
        }
        if ($global:DryRun) {
            Write-Host "[DRY-RUN] Start not executed; continuing upgrade preview..." -ForegroundColor Magenta
        } else {
            $availOk = Wait-InstOpsResourceAvailable -ResourceId $startTargetId -IsCluster:$role.IsClusterMember
            if (-not $availOk -and -not (Read-InstOpsYesNo -Prompt "$resKindLabel is not stably 'available' yet. Continue to version selection anyway? (y/N)" -Default $false)) {
                Invoke-InstOpsOfferStopAfterCancel -ResourceId $startTargetId -IsCluster:$role.IsClusterMember
                Read-Host "Press Enter to menu..."
                return
            }
            $refreshed = Get-CurrentInstanceObject -InstanceId $selId -Force
            if ($refreshed) { $instance = $refreshed; $curVer = [string]$instance.EngineVersion }
            if ($role.IsClusterMember) {
                try {
                    $cd2 = Invoke-AwsJson -Arguments @("rds", "describe-db-clusters", "--db-cluster-identifier", $role.ClusterId, "--profile", $global:AWSProfile)
                    if ($cd2 -and $cd2.DBClusters) { $cluster = @($cd2.DBClusters)[0]; if ($cluster.EngineVersion) { $curVer = [string]$cluster.EngineVersion } }
                } catch { Write-RdsIgnored $_ }
            }
        }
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
        if ($r.Action -ne 'Selected') {
            if ($wasStopped) { Invoke-InstOpsOfferStopAfterCancel -ResourceId $startTargetId -IsCluster:$role.IsClusterMember }
            return
        }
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

    # --- Monitoring tag (M): only for an instance that has the SSG-MONITORING tag ---
    if (@(@($instance.TagList) | Where-Object { $_ -and $_.Key -eq 'SSG-MONITORING' -and $_.Value }).Count -gt 0) {
        Write-Host "------------------------------------------"
        Write-InstOpsMonitoringTag -Instance $instance
        Write-Host "REMINDER: Disable monitoring before proceeding!" -ForegroundColor Red -BackgroundColor Yellow
        Write-Host "------------------------------------------"
        while ($true) {
            $preKey = Read-Host "[M] Toggle SSG-MONITORING | [Enter] Continue with upgrade"
            if ($preKey -ne "M" -and $preKey -ne "m") { break }
            Invoke-MonitoringTagToggle -InstanceId $instance.DBInstanceIdentifier -InstanceArn $instance.DBInstanceArn -TagList $instance.TagList | Out-Null
            $refreshed = Get-CurrentInstanceObject -InstanceId $selId -Force
            if ($refreshed) { $instance = $refreshed }
            Write-InstOpsMonitoringTag -Instance $instance
        }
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
    if ($wasStopped) { Write-Host "Previous state: STOPPED (will ask to stop again after upgrade completes)" -ForegroundColor Yellow }
    $confirmId = if ($plan.IsCluster) { $plan.ClusterId } else { $selId }
    if (-not (Confirm-CriticalAction -Action 'UPGRADE' -Resources @($confirmId))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        if ($wasStopped) { Invoke-InstOpsOfferStopAfterCancel -ResourceId $startTargetId -IsCluster:$role.IsClusterMember }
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
            if ($plan.ApplyNow) {
                $resArn = if ($plan.IsCluster -and $cluster -and $cluster.DBClusterArn) { [string]$cluster.DBClusterArn } else { [string]$instance.DBInstanceArn }
                Register-InstOpsUpgradeTracking -Plan $plan -FromVersion $curVer -ResourceArn $resArn -WasStopped:$wasStopped
            } else {
                Write-Host "(Scheduled for next maintenance window - background completion notifications apply to immediate upgrades.)" -ForegroundColor DarkGray
                if ($wasStopped) {
                    Write-Host "NOTE: '$startTargetId' was STOPPED before this flow; maintenance-window upgrades only run while the database is available." -ForegroundColor Yellow
                    if (Read-InstOpsYesNo -Prompt "Stop '$startTargetId' again now anyway? (y/N)" -Default $false) {
                        Invoke-InstOpsOfferStopAfterCancel -ResourceId $startTargetId -IsCluster:$role.IsClusterMember -NoPrompt
                    }
                }
            }
        }
    } catch {
        Write-Host "Upgrade failed ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
        if ($wasStopped) { Invoke-InstOpsOfferStopAfterCancel -ResourceId $startTargetId -IsCluster:$role.IsClusterMember }
    }
    Read-Host "Press Enter to menu..."
}
