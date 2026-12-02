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

