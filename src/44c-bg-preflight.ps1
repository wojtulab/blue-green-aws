function global:Get-BGPreflightRequirementTable {
    # R1 / DBO-10: parameters that must be set for logical replication, per engine. Min = the lowest value accepted.
    # The minimum of 1 is a sanity bound; the values AWS requires for the target size are to be confirmed in the docs.
    param([string]$Engine)
    if (@('postgres', 'aurora-postgresql') -contains $Engine) {
        return @(
            @{ Parameter = 'max_replication_slots'; Min = 1 }
            @{ Parameter = 'max_wal_senders'; Min = 1 }
            @{ Parameter = 'max_logical_replication_workers'; Min = 1 }
            @{ Parameter = 'max_worker_processes'; Min = 1 }
        )
    }
    return @()
}

function global:Get-BGPreflightParameterMap {
    # All parameters of one group in ONE describe call (name -> value); the requirement table reads from it.
    param([string]$Group, [switch]$Cluster)
    $cmd = if ($Cluster) { @('rds', 'describe-db-cluster-parameters', '--db-cluster-parameter-group-name', $Group) } else { @('rds', 'describe-db-parameters', '--db-parameter-group-name', $Group) }
    $data = Invoke-AwsJson -Arguments ($cmd + @('--profile', $global:AWSProfile))
    $map = @{}
    foreach ($p in @($data.Parameters)) { if ($p -and $p.ParameterName -and $null -ne $p.ParameterValue) { $map[[string]$p.ParameterName] = [string]$p.ParameterValue } }
    return $map
}

function global:Test-BGPreflightRequirement {
    # One row of the requirement table, read from the parameter map of the group that applies.
    param([hashtable]$Req, [string]$Group, [hashtable]$Map)
    $val = if ($Map.ContainsKey($Req.Parameter)) { [string]$Map[$Req.Parameter] } else { '' }
    # not listed in the group = the engine default is in effect (all of these defaults are above the minimum)
    if (-not $val) { return New-BGPreflightResult "Parameter $($Req.Parameter)" 'PASS' "engine default in effect in '$Group' (minimum $($Req.Min))" }
    $num = 0
    if (-not [int]::TryParse([string]$val, [ref]$num)) { return New-BGPreflightResult "Parameter $($Req.Parameter)" 'WARN' "value '$val' in '$Group' is not a number" }
    if ($num -lt [int]$Req.Min) { return New-BGPreflightResult "Parameter $($Req.Parameter)" 'FAIL' "$num in '$Group' is below $($Req.Min) - raise it in a custom group and reboot the source" }
    return New-BGPreflightResult "Parameter $($Req.Parameter)" 'PASS' "$num in '$Group'"
}

function global:Get-BGPreflightAuroraDocRows {
    # DBO-9: the Aurora limits the AWS docs state for blue/green deployments, checked on the cluster data the preflight already has.
    # Unsupported configurations are FAIL; documented limits that need a deeper check are WARN.
    param($Cluster)
    $rows = New-Object System.Collections.Generic.List[object]
    if (-not $Cluster) { return @() }
    if ([string]$Cluster.GlobalClusterIdentifier) { $rows.Add((New-BGPreflightResult 'Aurora global database' 'FAIL' "member of global database '$($Cluster.GlobalClusterIdentifier)' - not supported with blue/green")) }
    if ([string]$Cluster.EngineMode -eq 'serverless') { $rows.Add((New-BGPreflightResult 'Aurora Serverless v1' 'FAIL' 'Serverless v1 clusters are not supported with blue/green')) }
    if ([string]$Cluster.MasterUserSecretArn) { $rows.Add((New-BGPreflightResult 'Aurora master password' 'FAIL' 'managed master password (Secrets Manager) is not supported with blue/green')) }
    if ([int]$Cluster.BacktrackWindow -gt 0) { $rows.Add((New-BGPreflightResult 'Aurora backtrack' 'WARN' 'backtrack enabled - a forced backtrack on the blue breaks the deployment; MySQL green clusters are created without backtrack')) }
    $cid = [string]$Cluster.DBClusterIdentifier
    if ($cid) {
        $px = Get-RdsProxyAttachments -ResourceId $cid
        if (-not $px.Checked) {
            $rows.Add((New-BGPreflightResult 'Aurora RDS Proxy' 'WARN' "could not verify ($($px.Error)) - blue/green does not support RDS Proxy on the blue cluster"))
        } elseif (@($px.MatchedProxies).Count -gt 0) {
            $rows.Add((New-BGPreflightResult 'Aurora RDS Proxy' 'FAIL' "RDS Proxy attached: $($px.MatchedProxies -join ', ') - blue/green does not support RDS Proxy on the blue cluster"))
        } else {
            $rows.Add((New-BGPreflightResult 'Aurora RDS Proxy' 'PASS' "no RDS Proxy targets '$cid' (checked $($px.TotalProxies) proxy(ies))"))
        }
    } else {
        $rows.Add((New-BGPreflightResult 'Aurora RDS Proxy' 'WARN' 'cluster id unknown - RDS Proxy not verified'))
    }
    return $rows.ToArray()
}

function global:Get-BGPreflightR1Results {
    # R1 (creation): the requirement table, the orderable class for the target version (DBO-8) and the Aurora docs rules.
    param($Inst, $Cluster, [string]$Engine, [switch]$IsAurora, [string]$TargetEngineVersion, [string]$TargetInstanceClass)
    $rows = New-Object System.Collections.Generic.List[object]
    $group = if ($IsAurora) { [string]$Cluster.DBClusterParameterGroup } else { [string](@(@($Inst.DBParameterGroups) | Where-Object { $_ -and $_.DBParameterGroupName })[0].DBParameterGroupName) }
    $reqs = @(Get-BGPreflightRequirementTable -Engine $Engine)
    if ($reqs.Count -gt 0) {
        $map = $null
        if ($group) {
            try { $map = Get-BGPreflightParameterMap -Group $group -Cluster:$IsAurora } catch { $mapKind = Get-AwsErrorKind $_ }
        }
        foreach ($req in $reqs) {
            if (-not $group) { $rows.Add((New-BGPreflightResult "Parameter $($req.Parameter)" 'WARN' 'parameter group unknown - not verified')); continue }
            if ($null -eq $map) { $rows.Add((New-BGPreflightResult "Parameter $($req.Parameter)" 'WARN' "could not verify ($mapKind)")); continue }
            $rows.Add((Test-BGPreflightRequirement -Req $req -Group $group -Map $map))
        }
    }
    $checkClass = if ($TargetInstanceClass) { $TargetInstanceClass } else { [string]$Inst.DBInstanceClass }
    if ($TargetEngineVersion -and $checkClass) {
        try {
            $classes = @(Get-BGCreateOrderableClasses -Engine $Engine -EngineVersion $TargetEngineVersion)
            if ($classes -contains $checkClass) { $rows.Add((New-BGPreflightResult 'Instance class' 'PASS' "$checkClass is orderable for $Engine $TargetEngineVersion")) }
            else { $rows.Add((New-BGPreflightResult 'Instance class' 'FAIL' "$checkClass is not orderable for $Engine $TargetEngineVersion - choose a class from the list in the wizard")) }
        } catch {
            $rows.Add((New-BGPreflightResult 'Instance class' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
        }
    }
    if ($IsAurora -and $Cluster) { foreach ($r in @(Get-BGPreflightAuroraDocRows -Cluster $Cluster)) { $rows.Add($r) } }
    return $rows.ToArray()
}

# --- PRE-FLIGHT AUTO-REMEDIATION (LOGICAL REPLICATION / BINLOG / PENDING REBOOT) ---

function global:Get-BGPreflightAutoFixableIssues {
    <#
    .DESCRIPTION
    Inspects pre-flight FAIL rows and returns the subset that can be fixed automatically in AWS:
      - rds.logical_replication (PostgreSQL / Aurora PostgreSQL -> set = 1 in custom PG + reboot)
      - binlog_format (Aurora MySQL -> set = ROW in custom cluster PG + reboot)
      - Parameter <name> below minimum (raise in custom PG + reboot)
      - Parameter apply status (pending-reboot -> reboot source)
    #>
    param([object[]]$Results)
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($Results | Where-Object { $_ -and $_.Status -eq 'FAIL' })) {
        $chk = [string]$r.Check
        if ($chk -eq 'rds.logical_replication') {
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Check = $chk; Parameter = 'rds.logical_replication'; Value = '1'; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -eq 'binlog_format') {
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Check = $chk; Parameter = 'binlog_format'; Value = 'ROW'; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -match '^Parameter (max_replication_slots|max_wal_senders|max_logical_replication_workers|max_worker_processes)$') {
            $pName = $Matches[1]
            $minVal = '10'
            if ([string]$r.Detail -match 'below (\d+)') {
                $parsedMin = [int]$Matches[1]
                $minVal = [string]([math]::Max($parsedMin, 1))
            }
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Check = $chk; Parameter = $pName; Value = $minVal; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -eq 'Parameter apply status') {
            $out.Add([PSCustomObject]@{ Kind = 'Reboot'; Check = $chk; Parameter = $null; Value = $null; ApplyMethod = $null })
        }
    }
    return $out.ToArray()
}

function global:New-BGCustomParamGroupName {
    <#
    .DESCRIPTION
    Builds a valid AWS RDS custom parameter group name (lowercase letters, digits, single hyphens,
    starts with a letter, <= 255 chars) from SourceId and engine family.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceId,
        [string]$Family = ''
    )
    $raw = if ($Family) { "$SourceId-$Family-bg" } else { "$SourceId-bg-pg" }
    $clean = ($raw.ToLowerInvariant() -replace '[^a-z0-9-]+', '-' -replace '-{2,}', '-').Trim('-')
    if (-not $clean -or $clean -notmatch '^[a-z]') { $clean = "bg-$clean" }
    if ($clean.Length -gt 255) { $clean = $clean.Substring(0, 255).TrimEnd('-') }
    return $clean
}

function Wait-BGPreflightSourceReady {
    <#
    .DESCRIPTION
    Polls the source DB instance (or Aurora cluster + members) until status is 'available' and, when
    -RequireInSync is set, every parameter group apply status is 'in-sync'. Supports ESC to cancel waiting.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceId,
        [switch]$IsAurora,
        [switch]$RequireInSync,
        [int]$TimeoutSeconds = 1800,
        [int]$PollSeconds = 15
    )
    if ($global:DryRun) {
        Write-Host "  [DRY-RUN] Skipping wait for '$SourceId'." -ForegroundColor Magenta
        return $true
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $start = Get-Date
    $goal = if ($RequireInSync) { "'available' and parameter group 'in-sync'" } else { "'available'" }
    Write-Host "  Waiting for '$SourceId' to reach $goal (ESC to cancel waiting)..." -ForegroundColor Cyan

    while ((Get-Date) -lt $deadline) {
        $elapsed = [int]((Get-Date) - $start).TotalSeconds
        try {
            if ($IsAurora) {
                $cResp = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--db-cluster-identifier', $SourceId, '--profile', $global:AWSProfile)
                $cl = if ($cResp -and $cResp.DBClusters) { @($cResp.DBClusters)[0] } else { $null }
                if ($cl) {
                    $cStatus = [string]$cl.Status
                    $mResp = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--filters', "Name=db-cluster-id,Values=$SourceId", '--profile', $global:AWSProfile)
                    $mems = if ($mResp -and $mResp.DBInstances) { @($mResp.DBInstances) } else { @() }
                    $notAvail = @($mems | Where-Object { [string]$_.DBInstanceStatus -ne 'available' })
                    $notSync = @()
                    if ($RequireInSync) {
                        $notSync += @($cl.DBClusterMembers | Where-Object { $_.DBClusterParameterGroupStatus -and [string]$_.DBClusterParameterGroupStatus -ne 'in-sync' })
                        foreach ($m in $mems) {
                            $notSync += @($m.DBParameterGroups | Where-Object { $_.ParameterApplyStatus -and [string]$_.ParameterApplyStatus -ne 'in-sync' })
                        }
                    }
                    if ($cStatus -eq 'available' -and $notAvail.Count -eq 0 -and $notSync.Count -eq 0) {
                        Write-Host "  Cluster '$SourceId' is ready ($goal)." -ForegroundColor Green
                        return $true
                    }
                    $memNote = if ($notAvail.Count -gt 0) { ($notAvail | ForEach-Object { "$($_.DBInstanceIdentifier):$($_.DBInstanceStatus)" }) -join ', ' } else { 'members available' }
                    $syncNote = if ($notSync.Count -gt 0) { '; pending-reboot' } else { '' }
                    Write-Host ("  [{0,4}s] cluster '{1}': {2} ({3}{4})" -f $elapsed, $SourceId, $cStatus, $memNote, $syncNote) -ForegroundColor DarkGray
                }
            } else {
                $iResp = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--db-instance-identifier', $SourceId, '--profile', $global:AWSProfile)
                $inst = if ($iResp -and $iResp.DBInstances) { @($iResp.DBInstances)[0] } else { $null }
                if ($inst) {
                    $iStatus = [string]$inst.DBInstanceStatus
                    $pgStatuses = @($inst.DBParameterGroups | Where-Object { $_ -and $_.ParameterApplyStatus } | ForEach-Object { [string]$_.ParameterApplyStatus })
                    $allSync = (@($pgStatuses | Where-Object { $_ -ne 'in-sync' }).Count -eq 0)
                    if ($iStatus -eq 'available' -and (-not $RequireInSync -or $allSync)) {
                        Write-Host "  Instance '$SourceId' is ready ($goal)." -ForegroundColor Green
                        return $true
                    }
                    $pgText = if ($pgStatuses.Count -gt 0) { $pgStatuses -join ',' } else { 'unknown' }
                    Write-Host ("  [{0,4}s] '{1}': status={2}, paramGroup={3}" -f $elapsed, $SourceId, $iStatus, $pgText) -ForegroundColor DarkGray
                }
            }
        } catch {
            Write-Host "  [{0,4}s] Error polling '{1}' ({2}): {3}" -f $elapsed, $SourceId, (Get-AwsErrorKind $_), $_.Exception.Message -ForegroundColor Yellow
        }

        if ($PollSeconds -le 0) { continue }
        $waitEnd = (Get-Date).AddSeconds($PollSeconds)
        while ((Get-Date) -lt $waitEnd) {
            try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::Escape) {
                        Write-Host "  Wait cancelled by user (ESC)." -ForegroundColor Yellow
                        return $false
                    }
                }
            } catch { Write-RdsIgnored $_ }
            Start-Sleep -Milliseconds 100
        }
    }
    Write-Host "  Timed out waiting for '$SourceId' to become ready." -ForegroundColor Yellow
    return $false
}

function global:Invoke-BGPreflightAutoFix {
    <#
    .DESCRIPTION
    Offers to automatically remediate fixable Blue/Green pre-flight failures (e.g. rds.logical_replication=0
    in a default or custom parameter group, binlog_format=OFF, or pending-reboot), waits for modify + reboot
    until 'available' and 'in-sync', and returns @{ Fixed = $true|$false; RefreshedSource = $inst }.
    #>
    param(
        [Parameter(Mandatory = $true)][object[]]$Results,
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$SourceInstance,
        [int]$PollSeconds = 15
    )
    $noFix = [PSCustomObject]@{ Fixed = $false; RefreshedSource = $SourceInstance }
    $issues = @(Get-BGPreflightAutoFixableIssues -Results $Results)
    if ($issues.Count -eq 0) { return $noFix }

    $paramIssues = @($issues | Where-Object { $_.Kind -eq 'Param' })
    $needParamChange = ($paramIssues.Count -gt 0)
    $isAurora = [bool]$Plan.IsAurora
    $sourceId = [string]$Plan.SourceId

    # Determine current source parameter group, cluster members (if Aurora), and engine family
    $curPg = ''
    $clusterMembers = @()
    if ($isAurora) {
        try {
            $cResp = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--db-cluster-identifier', $sourceId, '--profile', $global:AWSProfile)
            $cl = if ($cResp -and $cResp.DBClusters) { @($cResp.DBClusters)[0] } else { $null }
            if ($cl) {
                $curPg = [string]$cl.DBClusterParameterGroup
                $clusterMembers = @($cl.DBClusterMembers | Where-Object { $_ -and $_.DBInstanceIdentifier } | ForEach-Object { [string]$_.DBInstanceIdentifier })
            }
        } catch {
            Write-Log "Auto-fix could not read cluster '$sourceId': $_" -NoConsole
        }
    } else {
        $pg0 = @($SourceInstance.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($pg0) { $curPg = [string]$pg0.DBParameterGroupName }
    }
    $isDefaultPg = [bool]($curPg -match '^default\.')
    $family = if ($Plan.CurrentFamily) { [string]$Plan.CurrentFamily } else { Resolve-BGCreateTargetFamily -Engine ([string]$Plan.Engine) -Version ([string]$Plan.CurrentVersion) }
    if ($needParamChange -and $isDefaultPg -and [string]::IsNullOrWhiteSpace($family)) {
        Write-Host "  Auto-fix skipped: could not determine engine parameter group family for '$($Plan.Engine) $($Plan.CurrentVersion)'." -ForegroundColor DarkGray
        return $noFix
    }

    $issueNames = (@($issues | ForEach-Object { $_.Check }) | Select-Object -Unique) -join ', '
    $paramDesc = (@($paramIssues | ForEach-Object { "$($_.Parameter)=$($_.Value)" }) -join ', ')
    $suggestedPg = if ($isDefaultPg) { New-BGCustomParamGroupName -SourceId $sourceId -Family $family } else { $curPg }
    $grpLabel = if ($isAurora) { 'DB cluster parameter group' } else { 'DB parameter group' }

    Write-Host ""
    Write-Host "Auto-fix available for pre-flight failure(s): $issueNames" -ForegroundColor Cyan
    Write-Host "  WARNING: This operation will REBOOT '$sourceId' (causes brief downtime!)." -ForegroundColor Yellow
    $stepNum = 1
    if ($needParamChange -and $isDefaultPg) {
        Write-Host "  $stepNum. Create (or reuse) custom $grpLabel '$suggestedPg' (family '$family')" -ForegroundColor Gray; $stepNum++
        Write-Host "  $stepNum. Set $paramDesc (pending-reboot) in '$suggestedPg'" -ForegroundColor Gray; $stepNum++
        Write-Host "  $stepNum. Attach '$suggestedPg' to '$sourceId' (--apply-immediately) and wait for 'available'" -ForegroundColor Gray; $stepNum++
    } elseif ($needParamChange) {
        Write-Host "  $stepNum. Set $paramDesc (pending-reboot) in custom $grpLabel '$curPg'" -ForegroundColor Gray; $stepNum++
    }
    Write-Host "  $stepNum. Reboot '$sourceId' and wait until 'available' and 'in-sync'" -ForegroundColor Gray; $stepNum++
    Write-Host "  $stepNum. Re-run pre-flight checks and continue Blue/Green creation" -ForegroundColor Gray

    $ans = "$(Read-Host "Fix automatically in the background now (includes reboot)? (y/N)")".Trim()
    if ($ans -notmatch '^(?i)(y|yes)$') { return $noFix }

    if (-not (Assert-WritableProfile 'Auto-fix Blue/Green pre-flight prerequisites')) { return $noFix }
    if ((Get-ProfileEnvironmentClass) -eq 'PROD') {
        if (-not (Confirm-CriticalAction -Action 'REBOOT' -Resources @($sourceId) -RequireResourceName)) {
            Write-Host "Auto-fix cancelled." -ForegroundColor Yellow
            return $noFix
        }
    }

    $targetPg = $curPg
    if ($needParamChange -and $isDefaultPg) {
        $pgInput = "$(Read-Host "Custom $grpLabel name [Enter = '$suggestedPg']")".Trim()
        $targetPg = if ($pgInput) { $pgInput } else { $suggestedPg }
        if ($targetPg -match '^default\.') {
            Write-Host "  ERROR: Cannot use a default parameter group ('$targetPg'). Auto-fix aborted." -ForegroundColor Red
            return $noFix
        }

        # Check whether the chosen custom group already exists in this family
        $pgExists = $false
        try {
            $existingPgs = @(Get-ParameterGroupsByFamily -Family $family -Cluster:$isAurora -Force)
            if (@($existingPgs | Where-Object { [string]$_.DBParameterGroupName -ieq $targetPg }).Count -gt 0) {
                $pgExists = $true
            }
        } catch { Write-RdsIgnored $_ }

        if ($pgExists) {
            Write-Host "  Reusing existing custom $grpLabel '$targetPg' (family '$family')." -ForegroundColor Cyan
        } else {
            $createPgArgs = if ($isAurora) {
                @('rds', 'create-db-cluster-parameter-group', '--db-cluster-parameter-group-name', $targetPg, '--db-parameter-group-family', $family, '--description', "Custom cluster PG for Blue/Green ($sourceId)", '--profile', $global:AWSProfile)
            } else {
                @('rds', 'create-db-parameter-group', '--db-parameter-group-name', $targetPg, '--db-parameter-group-family', $family, '--description', "Custom PG for Blue/Green ($sourceId)", '--profile', $global:AWSProfile)
            }
            Write-Host "  Creating custom $grpLabel '$targetPg' (family '$family')..." -ForegroundColor Cyan
            try {
                Invoke-AWS-WithRetry -Arguments $createPgArgs | Out-Null
            } catch {
                Write-Host "  ERROR creating $grpLabel '$targetPg' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
                return $noFix
            }
        }
    }

    if ($needParamChange) {
        $paramSpecs = @($paramIssues | ForEach-Object { "ParameterName=$($_.Parameter),ParameterValue=$($_.Value),ApplyMethod=$($_.ApplyMethod)" })
        $modPgArgs = if ($isAurora) {
            @('rds', 'modify-db-cluster-parameter-group', '--db-cluster-parameter-group-name', $targetPg, '--parameters') + $paramSpecs + @('--profile', $global:AWSProfile)
        } else {
            @('rds', 'modify-db-parameter-group', '--db-parameter-group-name', $targetPg, '--parameters') + $paramSpecs + @('--profile', $global:AWSProfile)
        }
        Write-Host "  Updating '$targetPg': $paramDesc..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments $modPgArgs | Out-Null
        } catch {
            Write-Host "  ERROR modifying $grpLabel '$targetPg' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            return $noFix
        }
    }

    if ($needParamChange -and $targetPg -and ($targetPg -ine $curPg)) {
        $attachArgs = if ($isAurora) {
            @('rds', 'modify-db-cluster', '--db-cluster-identifier', $sourceId, '--db-cluster-parameter-group-name', $targetPg, '--apply-immediately', '--profile', $global:AWSProfile)
        } else {
            @('rds', 'modify-db-instance', '--db-instance-identifier', $sourceId, '--db-parameter-group-name', $targetPg, '--apply-immediately', '--profile', $global:AWSProfile)
        }
        Write-Host "  Attaching '$targetPg' to '$sourceId' (--apply-immediately)..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments $attachArgs | Out-Null
        } catch {
            Write-Host "  ERROR attaching '$targetPg' to '$sourceId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            return $noFix
        }
        if (-not (Wait-BGPreflightSourceReady -SourceId $sourceId -IsAurora:$isAurora -PollSeconds $PollSeconds)) {
            return $noFix
        }
        # Keep Green target parameter group aligned when same family and Green had no custom group or old default group
        if ($Plan.TargetFamily -and $family -and ($Plan.TargetFamily -ieq $family)) {
            if ($isAurora) {
                if (-not $Plan.TargetClusterParameterGroup -or $Plan.TargetClusterParameterGroup -ieq $curPg) {
                    $Plan.TargetClusterParameterGroup = $targetPg
                    Write-Host "  Updated Green target cluster parameter group to '$targetPg'." -ForegroundColor DarkCyan
                }
            } else {
                if (-not $Plan.TargetParameterGroup -or $Plan.TargetParameterGroup -ieq $curPg) {
                    $Plan.TargetParameterGroup = $targetPg
                    Write-Host "  Updated Green target parameter group to '$targetPg'." -ForegroundColor DarkCyan
                }
            }
        }
    }

    # Reboot source so static parameters take effect and status becomes in-sync
    $rebootTargets = if ($isAurora) {
        if ($clusterMembers.Count -gt 0) { $clusterMembers } else { @([string]$Plan.InstanceId) }
    } else {
        @($sourceId)
    }
    foreach ($rt in $rebootTargets) {
        Write-Host "  Rebooting '$rt' to apply parameter changes..." -ForegroundColor Yellow
        try {
            Invoke-AWS-WithRetry -Arguments @('rds', 'reboot-db-instance', '--db-instance-identifier', $rt, '--profile', $global:AWSProfile) | Out-Null
        } catch {
            Write-Host "  ERROR rebooting '$rt' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            return $noFix
        }
    }

    if ($global:DryRun) {
        Write-Host "  [DRY-RUN] Auto-fix commands were logged only; nothing was changed in AWS." -ForegroundColor Magenta
        return $noFix
    }

    if (-not (Wait-BGPreflightSourceReady -SourceId $sourceId -IsAurora:$isAurora -RequireInSync -PollSeconds $PollSeconds)) {
        Write-Host "  Wait did not finish. Re-run 'Create Blue/Green Deployment' once '$sourceId' is available and in-sync." -ForegroundColor Yellow
        return $noFix
    }

    Clear-InstanceCache
    $refreshed = $SourceInstance
    try {
        $fresh = Get-CurrentInstanceObject -InstanceId ([string]$Plan.InstanceId)
        if ($fresh) { $refreshed = $fresh }
    } catch { Write-RdsIgnored $_ }

    Write-Host "  Auto-fix complete! Re-running pre-flight checks..." -ForegroundColor Green
    return [PSCustomObject]@{ Fixed = $true; RefreshedSource = $refreshed }
}

