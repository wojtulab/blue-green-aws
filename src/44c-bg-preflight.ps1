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
    # User-modified parameters of one group in ONE small describe call (--source user: engine defaults
    # already pass Test-BGPreflightRequirement, so downloading ~450 default rows across 5 pages is avoided).
    param([string]$Group, [switch]$Cluster)
    $cmd = if ($Cluster) { @('rds', 'describe-db-cluster-parameters', '--db-cluster-parameter-group-name', $Group) } else { @('rds', 'describe-db-parameters', '--db-parameter-group-name', $Group) }
    $data = Invoke-AwsJson -Arguments ($cmd + @('--source', 'user', '--profile', $global:AWSProfile))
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
    if (-not [int]::TryParse([string]$val, [ref]$num)) {
        # AWS RDS engine default formulas like GREATEST({DBInstanceVCPU*2},8): check guaranteed integer floor
        if ($val -match '^\s*GREATEST\s*\((.+)\)\s*$') {
            $floor = $null
            foreach ($part in ($Matches[1] -split ',')) {
                $n = 0
                if ([int]::TryParse($part.Trim(), [ref]$n)) {
                    if ($null -eq $floor -or $n -gt $floor) { $floor = $n }
                }
            }
            if ($null -ne $floor -and $floor -ge [int]$Req.Min) {
                return New-BGPreflightResult "Parameter $($Req.Parameter)" 'PASS' "$val in '$Group' (guaranteed >= $floor, minimum $($Req.Min))"
            }
        }
        return New-BGPreflightResult "Parameter $($Req.Parameter)" 'WARN' "value '$val' in '$Group' is not a number"
    }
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
    if (Get-RdsMasterSecretArn -Resource $Cluster) { $rows.Add((New-BGPreflightResult 'Aurora master password' 'FAIL' 'managed master password (Secrets Manager) is not supported with blue/green')) }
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
      - Source: rds.logical_replication (= 1), binlog_format (= ROW), replication numeric params,
        Parameter apply status (pending-reboot -> reboot source)
      - Target (Green): Target rds.logical_replication (= 1), Target binlog_format (= ROW)
    #>
    param([object[]]$Results)
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($Results | Where-Object { $_ -and $_.Status -eq 'FAIL' })) {
        $chk = [string]$r.Check
        if ($chk -eq 'rds.logical_replication') {
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Scope = 'Source'; Check = $chk; Parameter = 'rds.logical_replication'; Value = '1'; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -eq 'binlog_format') {
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Scope = 'Source'; Check = $chk; Parameter = 'binlog_format'; Value = 'ROW'; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -eq 'Target rds.logical_replication') {
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Scope = 'Target'; Check = $chk; Parameter = 'rds.logical_replication'; Value = '1'; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -eq 'Target binlog_format') {
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Scope = 'Target'; Check = $chk; Parameter = 'binlog_format'; Value = 'ROW'; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -match '^Parameter (max_replication_slots|max_wal_senders|max_logical_replication_workers|max_worker_processes)$') {
            $pName = $Matches[1]
            $minVal = '10'
            if ([string]$r.Detail -match 'below (\d+)') {
                $parsedMin = [int]$Matches[1]
                $minVal = [string]([math]::Max($parsedMin, 1))
            }
            $out.Add([PSCustomObject]@{ Kind = 'Param'; Scope = 'Source'; Check = $chk; Parameter = $pName; Value = $minVal; ApplyMethod = 'pending-reboot' })
        } elseif ($chk -eq 'Parameter apply status') {
            $out.Add([PSCustomObject]@{ Kind = 'Reboot'; Scope = 'Source'; Check = $chk; Parameter = $null; Value = $null; ApplyMethod = $null })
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

function Invoke-BGPreflightEnsureCustomGroup {
    <#
    .DESCRIPTION
    Creates (or reuses) a custom DB / cluster parameter group in $Family (when -CreateIfMissing is set)
    and applies $ParamSpecs. Clears the parameter group cache after creating a new group.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$GroupName,
        [string]$Family = '',
        [Parameter(Mandatory = $true)][string]$SourceId,
        [string[]]$ParamSpecs = @(),
        [string]$ParamDesc = '',
        [switch]$IsAurora,
        [switch]$CreateIfMissing
    )
    $grpLabel = if ($IsAurora) { 'DB cluster parameter group' } else { 'DB parameter group' }
    if ($CreateIfMissing) {
        $pgExists = $false
        try {
            $existingPgs = @(Get-ParameterGroupsByFamily -Family $Family -Cluster:$IsAurora -Force)
            if (@($existingPgs | Where-Object { [string]$_.DBParameterGroupName -ieq $GroupName }).Count -gt 0) {
                $pgExists = $true
            }
        } catch { Write-RdsIgnored $_ }

        if ($pgExists) {
            Write-Host "  Reusing existing custom $grpLabel '$GroupName' (family '$Family')." -ForegroundColor Cyan
        } else {
            $createPgArgs = if ($IsAurora) {
                @('rds', 'create-db-cluster-parameter-group', '--db-cluster-parameter-group-name', $GroupName, '--db-parameter-group-family', $Family, '--description', "Custom cluster PG for Blue/Green ($SourceId)", '--profile', $global:AWSProfile)
            } else {
                @('rds', 'create-db-parameter-group', '--db-parameter-group-name', $GroupName, '--db-parameter-group-family', $Family, '--description', "Custom PG for Blue/Green ($SourceId)", '--profile', $global:AWSProfile)
            }
            Write-Host "  Creating custom $grpLabel '$GroupName' (family '$Family')..." -ForegroundColor Cyan
            try {
                Invoke-AWS-WithRetry -Arguments $createPgArgs | Out-Null
                Clear-ParameterGroupCache
            } catch {
                Write-Host "  ERROR creating $grpLabel '$GroupName' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
                return $false
            }
        }
    }

    if ($ParamSpecs.Count -gt 0) {
        $modPgArgs = if ($IsAurora) {
            @('rds', 'modify-db-cluster-parameter-group', '--db-cluster-parameter-group-name', $GroupName, '--parameters') + $ParamSpecs + @('--profile', $global:AWSProfile)
        } else {
            @('rds', 'modify-db-parameter-group', '--db-parameter-group-name', $GroupName, '--parameters') + $ParamSpecs + @('--profile', $global:AWSProfile)
        }
        Write-Host "  Updating '$GroupName': $ParamDesc..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments $modPgArgs | Out-Null
        } catch {
            Write-Host "  ERROR modifying $grpLabel '$GroupName' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            return $false
        }
    }
    return $true
}

function global:Invoke-BGPreflightAutoFix {
    <#
    .DESCRIPTION
    Offers to automatically remediate fixable Blue/Green pre-flight failures on BOTH source (Blue) and
    destination (Green) parameter groups (e.g. rds.logical_replication=0, binlog_format=OFF, pending-reboot).
    When source changes are needed, attaches/modifies + reboots source and waits until 'available' and
    'in-sync'. When only the Green target PG needs fixing, applies it without rebooting the source.
    Returns @{ Fixed = $true|$false; RefreshedSource = $inst }.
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

    $srcIssues = @($issues | Where-Object { $_.Scope -eq 'Source' })
    $srcParamIssues = @($srcIssues | Where-Object { $_.Kind -eq 'Param' })
    $tgtParamIssues = @($issues | Where-Object { $_.Scope -eq 'Target' -and $_.Kind -eq 'Param' })
    $needSrcFix = ($srcIssues.Count -gt 0)
    $needSrcParam = ($srcParamIssues.Count -gt 0)
    $needTgtFix = ($tgtParamIssues.Count -gt 0)
    $isAurora = [bool]$Plan.IsAurora
    $sourceId = [string]$Plan.SourceId

    # Determine current source parameter group, cluster members (if Aurora), and engine families
    $curSrcPg = ''
    $clusterMembers = @()
    if ($isAurora) {
        try {
            $cResp = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--db-cluster-identifier', $sourceId, '--profile', $global:AWSProfile)
            $cl = if ($cResp -and $cResp.DBClusters) { @($cResp.DBClusters)[0] } else { $null }
            if ($cl) {
                $curSrcPg = [string]$cl.DBClusterParameterGroup
                $clusterMembers = @($cl.DBClusterMembers | Where-Object { $_ -and $_.DBInstanceIdentifier } | ForEach-Object { [string]$_.DBInstanceIdentifier })
            }
        } catch {
            Write-Log "Auto-fix could not read cluster '$sourceId': $_" -NoConsole
        }
    } else {
        $pg0 = @($SourceInstance.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($pg0) { $curSrcPg = [string]$pg0.DBParameterGroupName }
    }
    $isDefaultSrcPg = [bool]($curSrcPg -match '^default\.')
    $srcFamily = if ($Plan.CurrentFamily) { [string]$Plan.CurrentFamily } else { Resolve-BGCreateTargetFamily -Engine ([string]$Plan.Engine) -Version ([string]$Plan.CurrentVersion) }
    $tgtFamily = if ($Plan.TargetFamily) { [string]$Plan.TargetFamily } else { $srcFamily }
    $sameFamily = (-not [string]::IsNullOrWhiteSpace($srcFamily)) -and (-not [string]::IsNullOrWhiteSpace($tgtFamily)) -and ($srcFamily -ieq $tgtFamily)

    $curTgtPg = if ($isAurora) { [string]$Plan.TargetClusterParameterGroup } else { [string]$Plan.TargetParameterGroup }
    $isDefaultOrEmptyTgtPg = ([string]::IsNullOrWhiteSpace($curTgtPg) -or ($curTgtPg -match '^default\.'))

    if ($needSrcParam -and $isDefaultSrcPg -and [string]::IsNullOrWhiteSpace($srcFamily)) {
        Write-Host "  Auto-fix skipped: could not determine source parameter group family for '$($Plan.Engine) $($Plan.CurrentVersion)'." -ForegroundColor DarkGray
        return $noFix
    }

    # Decide Green target parameter group remediation:
    # - FollowSource   : same family and Green uses default/source's old PG -> point Green to Source's fixed custom PG
    # - ModifyExisting : Green already points to a distinct custom PG that failed Target check -> modify it in place
    # - CreateNew      : Green uses default/empty PG in a different family (major upgrade) or no custom source PG -> create custom PG for Green
    $tgtAction = 'None'
    if ($needSrcParam -and $isDefaultSrcPg -and $sameFamily -and ($isDefaultOrEmptyTgtPg -or ($curTgtPg -ieq $curSrcPg))) {
        $tgtAction = 'FollowSource'
    } elseif ($needTgtFix) {
        if (-not $isDefaultOrEmptyTgtPg -and ($curTgtPg -ine $curSrcPg)) {
            $tgtAction = 'ModifyExisting'
        } elseif ($sameFamily -and ($needSrcParam -or (-not $isDefaultSrcPg -and $curSrcPg))) {
            $tgtAction = 'FollowSource'
        } else {
            $tgtAction = 'CreateNew'
        }
    }

    if ($tgtAction -eq 'CreateNew' -and [string]::IsNullOrWhiteSpace($tgtFamily)) {
        Write-Host "  Auto-fix skipped: could not determine Green target parameter group family." -ForegroundColor DarkGray
        return $noFix
    }

    $issueNames = (@($issues | ForEach-Object { $_.Check }) | Select-Object -Unique) -join ', '
    $srcParamDesc = (@($srcParamIssues | ForEach-Object { "$($_.Parameter)=$($_.Value)" }) -join ', ')
    $tgtParamDesc = (@($tgtParamIssues | ForEach-Object { "$($_.Parameter)=$($_.Value)" }) -join ', ')
    $suggestedSrcPg = if ($isDefaultSrcPg) { New-BGCustomParamGroupName -SourceId $sourceId -Family $srcFamily } else { $curSrcPg }
    $suggestedTgtPg = if ($tgtAction -eq 'CreateNew') { New-BGCustomParamGroupName -SourceId $sourceId -Family $tgtFamily } else { $curTgtPg }
    $grpLabel = if ($isAurora) { 'DB cluster parameter group' } else { 'DB parameter group' }

    Write-Host ""
    Write-Host "Auto-fix available for pre-flight failure(s): $issueNames" -ForegroundColor Cyan
    if ($needSrcFix) {
        Write-Host "  WARNING: This operation will REBOOT '$sourceId' (causes brief downtime!)." -ForegroundColor Yellow
    } else {
        Write-Host "  Note: Source '$sourceId' will NOT be rebooted (changes apply to the Green target $grpLabel only)." -ForegroundColor DarkCyan
    }
    $stepNum = 1
    if ($needSrcParam -and $isDefaultSrcPg) {
        Write-Host "  $stepNum. Create (or reuse) custom source $grpLabel '$suggestedSrcPg' (family '$srcFamily')" -ForegroundColor Gray; $stepNum++
        Write-Host "  $stepNum. Set $srcParamDesc (pending-reboot) in '$suggestedSrcPg'" -ForegroundColor Gray; $stepNum++
        Write-Host "  $stepNum. Attach '$suggestedSrcPg' to '$sourceId' (--apply-immediately) and wait for 'available'" -ForegroundColor Gray; $stepNum++
    } elseif ($needSrcParam) {
        Write-Host "  $stepNum. Set $srcParamDesc (pending-reboot) in custom source $grpLabel '$curSrcPg'" -ForegroundColor Gray; $stepNum++
    }
    if ($tgtAction -eq 'FollowSource') {
        Write-Host "  $stepNum. Update Green target $grpLabel to '$suggestedSrcPg' (matches source)" -ForegroundColor Gray; $stepNum++
    } elseif ($tgtAction -eq 'ModifyExisting') {
        Write-Host "  $stepNum. Set $tgtParamDesc (pending-reboot) in Green target $grpLabel '$curTgtPg'" -ForegroundColor Gray; $stepNum++
    } elseif ($tgtAction -eq 'CreateNew') {
        Write-Host "  $stepNum. Create (or reuse) custom Green target $grpLabel '$suggestedTgtPg' (family '$tgtFamily'), set $tgtParamDesc, and select it for Green" -ForegroundColor Gray; $stepNum++
    }
    if ($needSrcFix) {
        Write-Host "  $stepNum. Reboot '$sourceId' and wait until 'available' and 'in-sync'" -ForegroundColor Gray; $stepNum++
    }
    Write-Host "  $stepNum. Re-run pre-flight checks and continue Blue/Green creation" -ForegroundColor Gray

    $promptMsg = if ($needSrcFix) { 'Fix automatically in the background now (includes reboot)? (y/N)' } else { 'Fix Green target parameter group automatically now (no reboot)? (y/N)' }
    $ans = "$(Read-Host $promptMsg)".Trim()
    if ($ans -notmatch '^(?i)(y|yes)$') { return $noFix }

    if (-not (Assert-WritableProfile 'Auto-fix Blue/Green pre-flight prerequisites')) { return $noFix }
    if ($needSrcFix -and (Get-ProfileEnvironmentClass) -eq 'PROD') {
        if (-not (Confirm-CriticalAction -Action 'REBOOT' -Resources @($sourceId) -RequireResourceName)) {
            Write-Host "Auto-fix cancelled." -ForegroundColor Yellow
            return $noFix
        }
    }

    # --- Step A: Source parameter group (create/reuse + modify + attach) ---
    $srcTargetPg = $curSrcPg
    if ($needSrcParam) {
        if ($isDefaultSrcPg) {
            $pgInput = "$(Read-Host "Custom $grpLabel name [Enter = '$suggestedSrcPg']")".Trim()
            $srcTargetPg = if ($pgInput) { $pgInput } else { $suggestedSrcPg }
            if ($srcTargetPg -match '^default\.') {
                Write-Host "  ERROR: Cannot use a default parameter group ('$srcTargetPg'). Auto-fix aborted." -ForegroundColor Red
                return $noFix
            }
        }
        $srcSpecs = @($srcParamIssues | ForEach-Object { "ParameterName=$($_.Parameter),ParameterValue=$($_.Value),ApplyMethod=$($_.ApplyMethod)" })
        if (-not (Invoke-BGPreflightEnsureCustomGroup -GroupName $srcTargetPg -Family $srcFamily -SourceId $sourceId -ParamSpecs $srcSpecs -ParamDesc $srcParamDesc -IsAurora:$isAurora -CreateIfMissing:$isDefaultSrcPg)) {
            return $noFix
        }
        if ($srcTargetPg -and ($srcTargetPg -ine $curSrcPg)) {
            $attachArgs = if ($isAurora) {
                @('rds', 'modify-db-cluster', '--db-cluster-identifier', $sourceId, '--db-cluster-parameter-group-name', $srcTargetPg, '--apply-immediately', '--profile', $global:AWSProfile)
            } else {
                @('rds', 'modify-db-instance', '--db-instance-identifier', $sourceId, '--db-parameter-group-name', $srcTargetPg, '--apply-immediately', '--profile', $global:AWSProfile)
            }
            Write-Host "  Attaching '$srcTargetPg' to '$sourceId' (--apply-immediately)..." -ForegroundColor Cyan
            try {
                Invoke-AWS-WithRetry -Arguments $attachArgs | Out-Null
            } catch {
                Write-Host "  ERROR attaching '$srcTargetPg' to '$sourceId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
                return $noFix
            }
            if (-not $global:DryRun) {
                if (-not (Wait-BGPreflightSourceReady -SourceId $sourceId -IsAurora:$isAurora -PollSeconds $PollSeconds)) {
                    return $noFix
                }
            }
            if ($isAurora) {
                if ($Plan.PSObject.Properties['CurrentClusterParameterGroup']) { $Plan.CurrentClusterParameterGroup = $srcTargetPg }
            } else {
                if ($Plan.PSObject.Properties['CurrentParameterGroup']) { $Plan.CurrentParameterGroup = $srcTargetPg }
            }
        }
    }

    # --- Step B: Green target parameter group (align / modify / create) ---
    if ($tgtAction -eq 'FollowSource') {
        $greenPg = $srcTargetPg
        if ($greenPg) {
            if ($isAurora) {
                if ($Plan.PSObject.Properties['TargetClusterParameterGroup']) { $Plan.TargetClusterParameterGroup = $greenPg }
                Write-Host "  Updated Green target cluster parameter group to '$greenPg'." -ForegroundColor DarkCyan
            } else {
                if ($Plan.PSObject.Properties['TargetParameterGroup']) { $Plan.TargetParameterGroup = $greenPg }
                Write-Host "  Updated Green target parameter group to '$greenPg'." -ForegroundColor DarkCyan
            }
        }
    } elseif ($tgtAction -eq 'ModifyExisting') {
        $tgtSpecs = @($tgtParamIssues | ForEach-Object { "ParameterName=$($_.Parameter),ParameterValue=$($_.Value),ApplyMethod=$($_.ApplyMethod)" })
        if (-not (Invoke-BGPreflightEnsureCustomGroup -GroupName $curTgtPg -Family $tgtFamily -SourceId $sourceId -ParamSpecs $tgtSpecs -ParamDesc $tgtParamDesc -IsAurora:$isAurora)) {
            return $noFix
        }
    } elseif ($tgtAction -eq 'CreateNew') {
        $tgtInput = "$(Read-Host "Custom Green target $grpLabel name [Enter = '$suggestedTgtPg']")".Trim()
        $greenPg = if ($tgtInput) { $tgtInput } else { $suggestedTgtPg }
        if ($greenPg -match '^default\.') {
            Write-Host "  ERROR: Cannot use a default parameter group ('$greenPg'). Auto-fix aborted." -ForegroundColor Red
            return $noFix
        }
        $tgtSpecs = @($tgtParamIssues | ForEach-Object { "ParameterName=$($_.Parameter),ParameterValue=$($_.Value),ApplyMethod=$($_.ApplyMethod)" })
        if (-not (Invoke-BGPreflightEnsureCustomGroup -GroupName $greenPg -Family $tgtFamily -SourceId $sourceId -ParamSpecs $tgtSpecs -ParamDesc $tgtParamDesc -IsAurora:$isAurora -CreateIfMissing)) {
            return $noFix
        }
        if ($isAurora) {
            if ($Plan.PSObject.Properties['TargetClusterParameterGroup']) { $Plan.TargetClusterParameterGroup = $greenPg }
            Write-Host "  Updated Green target cluster parameter group to '$greenPg'." -ForegroundColor DarkCyan
        } else {
            if ($Plan.PSObject.Properties['TargetParameterGroup']) { $Plan.TargetParameterGroup = $greenPg }
            Write-Host "  Updated Green target parameter group to '$greenPg'." -ForegroundColor DarkCyan
        }
    }

    # --- Step C: Reboot source (only when source changes or pending-reboot require it) ---
    if ($needSrcFix) {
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
    }

    if ($global:DryRun) {
        Write-Host "  [DRY-RUN] Auto-fix commands were logged only; nothing was changed in AWS." -ForegroundColor Magenta
        return $noFix
    }

    if ($needSrcFix) {
        if (-not (Wait-BGPreflightSourceReady -SourceId $sourceId -IsAurora:$isAurora -RequireInSync -PollSeconds $PollSeconds)) {
            Write-Host "  Wait did not finish. Re-run 'Create Blue/Green Deployment' once '$sourceId' is available and in-sync." -ForegroundColor Yellow
            return $noFix
        }
        Clear-InstanceCache
    }

    $refreshed = $SourceInstance
    if ($needSrcFix) {
        try {
            $fresh = Get-CurrentInstanceObject -InstanceId ([string]$Plan.InstanceId)
            if ($fresh) { $refreshed = $fresh }
        } catch { Write-RdsIgnored $_ }
    }

    Write-Host "  Auto-fix complete! Re-running pre-flight checks..." -ForegroundColor Green
    return [PSCustomObject]@{ Fixed = $true; RefreshedSource = $refreshed }
}

