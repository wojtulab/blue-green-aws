function Get-BGSwPendingMaintenance {
    # Pending maintenance actions of one resource (action names). Throws on AWS errors - the caller decides.
    param([string]$Arn)
    if (-not $Arn -or $Arn -notlike 'arn:*') { return @() }
    $data = Invoke-AwsJson -Arguments @("rds", "describe-pending-maintenance-actions", "--resource-identifier", $Arn, "--profile", $global:AWSProfile)
    return @(@($data.PendingMaintenanceActions) | ForEach-Object { @($_.PendingMaintenanceActionDetails) } | Where-Object { $_ } | ForEach-Object { [string]$_.Action })
}

function Get-BGSwPreSwitchoverChecks {
    <#
    .DESCRIPTION
    R1 / DBA-7: THE list of checks before a switchover. The single flow and the batch flow both call it, and the
    single flow calls it again right before the switchover command. Read-only: fresh describes, no cache.
    Row: Id, Name, Status (PASS | WARN | FAIL | UNKNOWN | BLOCKED), Blocking, Detail, Lag.
      Blocking $true: the switchover is not allowed without FORCE (FAIL and UNKNOWN always block).
      BLOCKED: lag above the threshold - the operator may wait for it (not a failure of the deployment).
    Aurora rules are the ones the AWS "Limitations and considerations for Aurora blue/green deployments" page
    states as not supported; documented limits that cannot be checked from here are WARN rows.
    #>
    param(
        [Parameter(Mandatory = $true)]$Deployment,
        [int]$LookbackMinutes = 15,
        $Lag = $null,
        [switch]$SkipLag,
        $SourceDetails = $null,
        $TargetDetails = $null,
        [hashtable]$PendingMaintenanceMap = $null
    )
    $rows = New-Object System.Collections.Generic.List[object]
    $add = { param($Id, $Name, $Status, $Blocking, $Detail, $Lag = $null, $Data = $null) $rows.Add([PSCustomObject]@{ Id = $Id; Name = $Name; Status = $Status; Blocking = [bool]$Blocking; Detail = $Detail; Lag = $Lag; Data = $Data }) }

    # 1. deployment status
    $st = [string]$Deployment.Status
    if ($st -eq 'AVAILABLE') { & $add 'status' 'Deployment status' 'PASS' $false 'AVAILABLE' }
    else { & $add 'status' 'Deployment status' 'FAIL' $true "$st (must be AVAILABLE)" }

    # 2. tasks
    $tasks = @(@($Deployment.Tasks) | Where-Object { $null -ne $_ })
    if ($tasks.Count -eq 0) { & $add 'tasks' 'Tasks' 'WARN' $false 'no task data' }
    elseif (Test-BGSwTasksComplete $Deployment) { & $add 'tasks' 'Tasks' 'PASS' $false 'all COMPLETED' }
    else { & $add 'tasks' 'Tasks' 'FAIL' $true ('incomplete: ' + (@($tasks | Where-Object { $_.Status -ne 'COMPLETED' -and $_.Status -ne 'N/A' } | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', ')) }

    # 3. roles
    $roles = Get-BGSwDeploymentRoles -Deployment $Deployment
    if ($roles.RolesCertain) { & $add 'roles' 'Roles' 'PASS' $false "certain ($($roles.Status))" }
    else { & $add 'roles' 'Roles' 'FAIL' $true "not certain while $($roles.Status)" }

    # 4. engine versions and both members (fetched in parallel when not pre-supplied)
    $srcD = $SourceDetails; $tgtD = $TargetDetails
    if (-not $srcD -or -not $tgtD) {
        $detItems = New-Object System.Collections.Generic.List[object]
        if (-not $srcD -and $roles.Source.Id) { $detItems.Add(@{ Key = 'src'; Id = $roles.Source.Id; Type = $roles.Source.Type }) }
        if (-not $tgtD -and $roles.Target.Id) { $detItems.Add(@{ Key = 'tgt'; Id = $roles.Target.Id; Type = $roles.Target.Type }) }
        if ($detItems.Count -gt 0) {
            $detMap = Get-BGSwResourceDetailsBatch -Items $detItems.ToArray() -ThrottleLimit 2
            if (-not $srcD -and $detMap['src'] -and $detMap['src'].Ok) { $srcD = $detMap['src'].Details }
            if (-not $tgtD -and $detMap['tgt'] -and $detMap['tgt'].Ok) { $tgtD = $detMap['tgt'].Details }
        }
    }
    if ($srcD -and $tgtD) {
        & $add 'versions' 'Engine versions' 'PASS' $false "$($srcD.Engine) $($srcD.EngineVersion) -> $($tgtD.EngineVersion)" $null @{
            SourceVersion = [string]$srcD.EngineVersion; TargetVersion = [string]$tgtD.EngineVersion
            SourceDetails = $srcD; TargetDetails = $tgtD
        }
    } else {
        & $add 'versions' 'Engine versions' 'UNKNOWN' $true 'could not read both members' $null @{ SourceDetails = $srcD; TargetDetails = $tgtD }
    }

    # 5 + 8 parallel batch: CloudWatch lag (if needed) + pending maintenance (if not in map)
    $lag = $Lag
    $needLag = (-not $SkipLag -and $null -eq $lag)
    $needMaint = ($srcD -and $srcD.Arn -and $srcD.Arn -like 'arn:*' -and ($null -eq $PendingMaintenanceMap))
    $tgtEngine = if ($tgtD) { [string]$tgtD.Engine } else { '' }
    $metric = if ($needLag) { Get-BGLagMetric -Type $roles.Target.Type -Engine $tgtEngine -Id $roles.Target.Id } else { $null }
    $parSpecs = New-Object System.Collections.Generic.List[object]
    if ($needLag -and $metric -and $metric.Known) {
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $endT = (Get-Date).ToUniversalTime(); $startT = $endT.AddMinutes(-$LookbackMinutes)
        $parSpecs.Add(@{ Key = 'lag'; Args = @(
            'cloudwatch', 'get-metric-statistics', '--namespace', 'AWS/RDS', '--metric-name', $metric.Name,
            '--dimensions', "Name=$($metric.Dimension),Value=$($metric.Id)",
            '--start-time', $startT.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv), '--end-time', $endT.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv),
            '--period', '60', '--statistics', 'Maximum', '--output', 'json', '--profile', $global:AWSProfile) })
    }
    if ($needMaint) {
        $parSpecs.Add(@{ Key = 'maint'; Args = @('rds', 'describe-pending-maintenance-actions', '--resource-identifier', [string]$srcD.Arn, '--profile', $global:AWSProfile) })
    }
    $parOut = if ($parSpecs.Count -gt 0) { Invoke-ParallelAwsRead -Specs $parSpecs.ToArray() -ThrottleLimit 2 } else { @{} }

    if (-not $SkipLag) {
        if ($null -eq $lag) {
            if (-not $metric -or -not $metric.Known) {
                $lag = [PSCustomObject]@{ Value = $null; AgeSeconds = $null; Fresh = $false; HasData = $false; IsAurora = ($roles.Target.Type -eq 'cluster'); Error = $null; Text = "no verified lag metric for $($roles.Target.Type) '$($roles.Target.Id)' (engine '$tgtEngine')" }
            } else {
                $rl = $parOut['lag']
                if ($rl -and $rl.Ok -and $rl.Data -and $rl.Data.Datapoints -and @($rl.Data.Datapoints).Count -gt 0) {
                    $sorted = @($rl.Data.Datapoints | Sort-Object { [datetime]$_.Timestamp } -Descending)
                    $latest = $sorted[0]; $ts = [datetime]$latest.Timestamp
                    $ageSec = [math]::Round(((Get-Date).ToUniversalTime() - $ts.ToUniversalTime()).TotalSeconds)
                    $v = [math]::Round([double]$latest.Maximum, 2)
                    $fresh = ($ageSec -le 300)
                    $stale = if ($fresh) { '' } else { 'STALE - ' }
                    $recent = @($sorted | Select-Object -First 3 | ForEach-Object { [math]::Round([double]$_.Maximum, 2) })
                    $lag = [PSCustomObject]@{ Value = $v; AgeSeconds = $ageSec; Fresh = $fresh; HasData = $true; IsAurora = ($roles.Target.Type -eq 'cluster'); Error = $null; Recent = $recent; Text = "${v}s ($($stale)age ${ageSec}s, $($metric.Name))" }
                } else {
                    $err = if ($rl -and -not $rl.Ok) { $rl.Error } else { $null }
                    $why = if ($err) { "CloudWatch error: $err" } else { 'no datapoint' }
                    $lag = [PSCustomObject]@{ Value = $null; AgeSeconds = $null; Fresh = $false; HasData = $false; IsAurora = ($roles.Target.Type -eq 'cluster'); Error = $err; Text = "$($metric.Name): $why" }
                }
            }
        }
        $gate = Get-BGSwLagGate -Lag $lag
        switch ($gate) {
            'READY'   { & $add 'lag' 'Replica lag' 'PASS' $false $lag.Text $lag }
            'BLOCKED' { & $add 'lag' 'Replica lag' 'BLOCKED' $true $lag.Text $lag }
            'BROKEN'  { & $add 'lag' 'Replica lag' 'FAIL' $true "replication is not running - $($lag.Text)" $lag }
            default   { & $add 'lag' 'Replica lag' 'UNKNOWN' $true "no fresh datapoint - $($lag.Text)" $lag }
        }
    }

    # 6. documented Aurora limits (only when the production is an Aurora cluster)
    if ($srcD -and $srcD.Type -eq 'cluster') {
        if ($srcD.GlobalClusterId) { & $add 'aurora-global' 'Aurora global database' 'FAIL' $true "'$($srcD.Id)' is a member of global database '$($srcD.GlobalClusterId)' - not supported with blue/green" }
        if ($srcD.EngineMode -eq 'serverless') { & $add 'aurora-serverless' 'Aurora Serverless v1' 'FAIL' $true 'Serverless v1 clusters are not supported with blue/green' }
        if ($srcD.Status -eq 'stopped') { & $add 'aurora-stopped' 'Cluster state' 'FAIL' $true 'the cluster is stopped - a cluster in a blue/green deployment cannot be stopped or started' }
        if ($srcD.MasterSecretArn) { & $add 'aurora-secret' 'Master password' 'FAIL' $true 'managed master password (Secrets Manager) is not supported with blue/green' }
        if ($srcD.BacktrackWindow -gt 0) { & $add 'aurora-backtrack' 'Backtrack' 'WARN' $false "backtrack window $($srcD.BacktrackWindow) s - a forced backtrack on the blue breaks the deployment" }
        if ($srcD.Engine -eq 'aurora-postgresql') { & $add 'aurora-pg-limits' 'Aurora PostgreSQL limits' 'WARN' $false 'DDL/DCL, large objects and sequences are not replicated to green - review (not checkable here)' }
        $px = Get-RdsProxyAttachments -ResourceId $srcD.Id
        if (-not $px.Checked) {
            & $add 'aurora-proxy' 'RDS Proxy' 'WARN' $false "could not verify ($($px.Error)) - blue/green does not support RDS Proxy on the blue cluster"
        } elseif (@($px.MatchedProxies).Count -gt 0) {
            & $add 'aurora-proxy' 'RDS Proxy' 'FAIL' $true "RDS Proxy attached: $($px.MatchedProxies -join ', ') - blue/green does not support RDS Proxy on the blue cluster"
        } else {
            & $add 'aurora-proxy' 'RDS Proxy' 'PASS' $false "no RDS Proxy targets '$($srcD.Id)' (checked $($px.TotalProxies) proxy(ies))"
        }
    }

    # 7. read replicas of the production (DBA-12): they stay on the old Blue and block its stop / delete
    if ($srcD -and @($srcD.ReadReplicas).Count -gt 0) {
        & $add 'read-replicas' 'Read replicas' 'WARN' $false ("production has read replicas: " + (@($srcD.ReadReplicas) -join ', ') + ' - they block stopping or deleting the old Blue')
    }

    # 8. pending maintenance actions of the production (DBA-13 / R1)
    if ($srcD -and $srcD.Arn -and $srcD.Arn -like 'arn:*') {
        if ($null -ne $PendingMaintenanceMap) {
            $pending = if ($PendingMaintenanceMap.ContainsKey([string]$srcD.Arn)) { @($PendingMaintenanceMap[[string]$srcD.Arn]) } else { @() }
            if ($pending.Count -gt 0) { & $add 'maintenance' 'Pending maintenance' 'WARN' $false ("pending: " + ($pending -join ', ')) }
            else { & $add 'maintenance' 'Pending maintenance' 'PASS' $false 'none' }
        } else {
            $rm = $parOut['maint']
            if ($rm -and $rm.Ok) {
                $pending = @(@($rm.Data.PendingMaintenanceActions) | ForEach-Object { @($_.PendingMaintenanceActionDetails) } | Where-Object { $_ } | ForEach-Object { [string]$_.Action })
                if ($pending.Count -gt 0) { & $add 'maintenance' 'Pending maintenance' 'WARN' $false ("pending: " + ($pending -join ', ')) }
                else { & $add 'maintenance' 'Pending maintenance' 'PASS' $false 'none' }
            } else {
                & $add 'maintenance' 'Pending maintenance' 'UNKNOWN' $false "could not read ($(if ($rm) { $rm.Kind } else { 'Unknown' }))"
            }
        }
    }
    return $rows.ToArray()
}

function Get-BGSwBlockingChecks {
    # The rows that stop a switchover without FORCE (lag BLOCKED is handled by the wait options, so it is not listed here).
    param([object[]]$Rows)
    return @($Rows | Where-Object { $_ -and $_.Blocking -and $_.Status -ne 'BLOCKED' })
}





function Save-RdsRunbook {
    # R4: the runbook of a dry run as Markdown and JSON in the reports folder: ordered commands, the check results
    # (R1), the state file (R2) and the undo line per operation. Returns the Markdown path.
    param([string]$Title, [object[]]$Checks = @(), [string]$StatePath = '')
    $dir = Get-ExportReportsDirectory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $steps = @($global:RdsRunbookSteps | Where-Object { $_ })
    $safeTitle = ($Title -replace '[^A-Za-z0-9_.-]+', '_').Trim('_')
    $base = Join-Path $dir ("runbook_{0}_{1}" -f $safeTitle, $stamp)
    $md = New-Object System.Collections.Generic.List[string]
    $md.Add("# Runbook: $Title")
    $md.Add('')
    $md.Add("Generated $stamp (dry run - nothing was changed). Commands in the order they would run.")
    $md.Add('')
    if ($StatePath) { $md.Add("State before the change: ``$StatePath``"); $md.Add('') }
    if (@($Checks).Count -gt 0) {
        $md.Add('## Checks')
        $md.Add('')
        $md.Add('| Check | Status | Detail |')
        $md.Add('|---|---|---|')
        foreach ($c in @($Checks)) { $md.Add("| $($c.Name) | $($c.Status) | $(("$($c.Detail)") -replace '\|', '/') |") }
        $md.Add('')
    }
    $md.Add('## Steps')
    $md.Add('')
    if ($steps.Count -eq 0) { $md.Add('(no change commands)') }
    foreach ($s in $steps) {
        $md.Add("$($s.Order). ``$($s.Command)``")
        $md.Add("   - effect: $(if ($s.Irreversible) { 'IRREVERSIBLE' } else { 'reversible' })")
        $md.Add("   - undo: $($s.Rollback)")
    }
    $md.Add('')
    $md.Add('Reversible = can be undone with the command in the undo line. Irreversible = the undo needs a restore, or is impossible.')
    [System.IO.File]::WriteAllText("$base.md", ($md -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $json = [ordered]@{ title = $Title; generated = $stamp; stateFile = $StatePath; checks = @($Checks | ForEach-Object { [ordered]@{ name = $_.Name; status = $_.Status; detail = "$($_.Detail)" } }); steps = @($steps | ForEach-Object { [ordered]@{ order = $_.Order; command = $_.Command; irreversible = $_.Irreversible; undo = $_.Rollback } }) }
    [System.IO.File]::WriteAllText("$base.json", (($json | ConvertTo-Json -Depth 6) + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    return "$base.md"
}

function Wait-BGSwCountdown {
    # DBA-8: counts down -Seconds (the remaining time is printed every 10 s); $true when ESC was pressed.
    param([int]$Seconds = 60, [string]$Label = 'Starting')
    for ($left = $Seconds; $left -gt 0; $left -= 10) {
        Write-Host ("  {0}: {1} s left - ESC cancels" -f $Label, $left) -ForegroundColor Yellow
        if (Wait-BGSwEscape -Seconds ([math]::Min(10, $left))) { return $true }
    }
    return $false
}

function Show-BGSwOutcomeCheck {
    # DBA-18: after a failed or rolled-back switchover the state is READ, not guessed: the production is described again and
    # compared with the state saved before the switchover (immutable resource id).
    param([string]$BGDeploymentId, [string]$ProductionId, [string]$ProductionType = 'db')
    $saved = Get-BGSwSavedProductionResourceId -BGDeploymentId $BGDeploymentId
    try {
        $p = Get-BGSwResourceDetails -Id $ProductionId -Type $ProductionType
    } catch {
        Write-Host "  Production '$ProductionId' could not be read ($(Get-AwsErrorKind $_)) - its state is UNKNOWN." -ForegroundColor Red
        return
    }
    if (-not $p) { Write-Host "  Production '$ProductionId' does not exist now." -ForegroundColor Red; return }
    if (-not $saved) { Write-Host "  Production '$ProductionId': status $($p.Status) (no state saved for this deployment in this session - the resource cannot be compared)." -ForegroundColor Yellow; return }
    if ($p.ResourceId -eq $saved) { Write-Host "  Production '$ProductionId' is UNCHANGED - the same resource as before the switchover (status $($p.Status))." -ForegroundColor Green }
    else { Write-Host "  Production '$ProductionId' is a DIFFERENT resource than before the switchover (status $($p.Status)) - check it before any other step." -ForegroundColor Red }
}

function New-BGSwPreSwitchSnapshotName {
    # Snapshot identifier for the restore point before a switchover: lower-case letters, digits and single hyphens, max 63.
    param([string]$Id)
    $clean = (("$Id").ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    $name = "pre-switch-$clean-$((Get-Date).ToString('yyyyMMdd-HHmm'))"
    if ($name.Length -gt 63) { $name = $name.Substring(0, 63).TrimEnd('-') }
    return $name
}

function Show-BGSwOldBluesPending {
    # Returns $true when at least one old Blue is listed.
    # Start of a profile session: the old Blues (tag bg-old-blue=true) that still wait for a decision, with the time since
    # their switchover. A stopped instance is started again by AWS after 7 days (the reminder).
    try {
        $nowUtc = [datetime]::UtcNow
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $utc = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        $pending = @()
        $instList = @(Get-CachedRDSInstances -Quiet)
        $hasClusters = $false
        foreach ($i in $instList) {
            if ($i -and -not [string]::IsNullOrWhiteSpace([string]$i.DBClusterIdentifier)) { $hasClusters = $true }
            $tags = @($i.TagList | Where-Object { $_ })
            if (@($tags | Where-Object { $_.Key -eq 'bg-old-blue' -and "$($_.Value)" -eq 'true' }).Count -eq 0) { continue }
            $dateText = [string](@($tags | Where-Object { $_.Key -eq 'bg-switchover-date' } | ForEach-Object { $_.Value }) + '')[0]
            $when = [datetime]::MinValue
            $age = 'unknown age'
            if ($dateText -and [datetime]::TryParseExact($dateText, "yyyy-MM-dd'T'HH:mm:ss'Z'", $inv, $utc, [ref]$when)) {
                $age = ('{0:N0} h ago' -f ($nowUtc - $when).TotalHours)
            } elseif ($dateText -and [datetime]::TryParseExact($dateText, 'yyyy-MM-dd', $inv, $utc, [ref]$when)) {
                $age = ('about {0:N0} day(s) ago' -f ($nowUtc - $when).TotalDays)
            }
            $pending += "$($i.DBInstanceIdentifier) [$($i.DBInstanceStatus)], switched over $age"
        }
        if ($hasClusters) {
            try {
                $clData = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--profile', $global:AWSProfile)
                foreach ($cl in @($clData.DBClusters)) {
                    if (-not $cl) { continue }
                    $tags = @($cl.TagList | Where-Object { $_ })
                    if (@($tags | Where-Object { $_.Key -eq 'bg-old-blue' -and "$($_.Value)" -eq 'true' }).Count -eq 0) { continue }
                    $dateText = [string](@($tags | Where-Object { $_.Key -eq 'bg-switchover-date' } | ForEach-Object { $_.Value }) + '')[0]
                    $when = [datetime]::MinValue
                    $age = 'unknown age'
                    if ($dateText -and [datetime]::TryParseExact($dateText, "yyyy-MM-dd'T'HH:mm:ss'Z'", $inv, $utc, [ref]$when)) {
                        $age = ('{0:N0} h ago' -f ($nowUtc - $when).TotalHours)
                    } elseif ($dateText -and [datetime]::TryParseExact($dateText, 'yyyy-MM-dd', $inv, $utc, [ref]$when)) {
                        $age = ('about {0:N0} day(s) ago' -f ($nowUtc - $when).TotalDays)
                    }
                    $pending += "$($cl.DBClusterIdentifier) [Aurora cluster, $($cl.Status)], switched over $age"
                }
            } catch { Write-RdsIgnored $_ }
        }
        if ($pending.Count -gt 0) {
            Write-Host "Old Blue(s) waiting for a decision (delete or keep):" -ForegroundColor Yellow
            foreach ($p in $pending) { Write-Host "  - $p" -ForegroundColor Yellow }
            Write-Host "  A stopped instance is started again by AWS after 7 days. Use 'Delete Blue/Green Deployment'." -ForegroundColor DarkYellow
        }
        return ($pending.Count -gt 0)
    } catch { Write-RdsIgnored $_; return $false }
}

function global:Get-BGSwLagTrendText {
    # Reads the last numeric lag samples from logs\lag_<bgId>.jsonl and returns a short trend string (or '').
    param([string]$BGDeploymentId, [int]$MaxPoints = 5)
    if (-not $BGDeploymentId -or -not $global:LogDir) { return '' }
    try {
        $path = Join-Path $global:LogDir ("lag_{0}.jsonl" -f ($BGDeploymentId -replace '[^A-Za-z0-9._-]', '_'))
        if (-not (Test-Path -LiteralPath $path)) { return '' }
        $vals = New-Object System.Collections.Generic.List[double]
        foreach ($line in @([System.IO.File]::ReadAllLines($path) | Select-Object -Last 20)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try {
                $obj = ConvertFrom-Json -InputObject $line
                if ($null -ne $obj.value -and [double]$obj.value -ge 0) { $vals.Add([math]::Round([double]$obj.value, 1)) }
            } catch { $null = $_ }
        }
        if ($vals.Count -lt 2) { return '' }
        $tail = @($vals | Select-Object -Last $MaxPoints)
        $dir = if ($tail[-1] -lt $tail[0]) { 'falling' } elseif ($tail[-1] -gt $tail[0]) { 'rising' } else { 'steady' }
        return ('trend: ' + (@($tail | ForEach-Object { "${_}s" }) -join ' -> ') + " ($dir)")
    } catch { return '' }
}

function Add-BGSwLagSample {
    # DBA-6/R3 history: one line per lag reading of a deployment in logs\lag_<deployment>.jsonl (the trend is read from it).
    param([string]$BGDeploymentId, $Lag)
    try {
        if (-not $Lag) { return }
        $safe = ("$BGDeploymentId" -replace '[^A-Za-z0-9_.-]+', '_')
        $line = [ordered]@{ ts = (Get-Date).ToString('o'); value = $Lag.Value; ageSeconds = $Lag.AgeSeconds; fresh = [bool]$Lag.Fresh; text = "$($Lag.Text)" }
        Add-TextLine -Path (Join-Path $global:LogDir "lag_$safe.jsonl") -Text (([PSCustomObject]$line | ConvertTo-Json -Compress) + "`n")
    } catch { Write-RdsIgnored $_ }
}

function Get-BGSwSavedProductionResourceId {
    # R2/W-5: the immutable resource id (DbiResourceId / DbClusterResourceId) of the production that was saved before
    # the switchover of this deployment, or $null when no state is known for it in this session.
    param([string]$BGDeploymentId)
    if (-not $global:BGSwStateByDeployment -or -not $global:BGSwStateByDeployment.ContainsKey($BGDeploymentId)) { return $null }
    $path = [string]$global:BGSwStateByDeployment[$BGDeploymentId]
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $saved = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
        if ($saved.production -and $saved.production.resourceId) { return [string]$saved.production.resourceId }
    } catch { Write-RdsIgnored $_ }
    return $null
}

function ConvertTo-BGSwResourceDetailObject {
    param($Raw, [string]$Type = 'db')
    if (-not $Raw) { return $null }
    if ($Type -eq 'cluster') {
        $c = if ($Raw.PSObject.Properties['DBClusters'] -and $Raw.DBClusters) { @($Raw.DBClusters)[0] } else { $null }
        if (-not $c) { return $null }
        $cHasTags = ($null -ne $c.PSObject.Properties['TagList'])
        $cTags = if ($cHasTags) { @($c.TagList | Where-Object { $_ }) } else { @() }
        return [PSCustomObject]@{
            Id = [string]$c.DBClusterIdentifier; Type = 'cluster'; Status = [string]$c.Status
            Engine = [string]$c.Engine; EngineVersion = [string]$c.EngineVersion
            DeletionProtection = [bool]$c.DeletionProtection; Arn = [string]$c.DBClusterArn
            ResourceId = [string]$c.DbClusterResourceId; GlobalClusterId = [string]$c.GlobalClusterIdentifier
            EngineMode = [string]$c.EngineMode; BacktrackWindow = [int]$c.BacktrackWindow
            MasterSecretArn = (Get-RdsMasterSecretArn -Resource $c); ReadReplicas = @()
            ClusterId = [string]$c.DBClusterIdentifier
            Members = @(@($c.DBClusterMembers) | Where-Object { $_ -and $_.DBInstanceIdentifier } | ForEach-Object { [string]$_.DBInstanceIdentifier })
            Endpoint = [string]$c.Endpoint; IsReadReplica = $false; TagList = $cTags; HasTagList = $cHasTags
        }
    }
    $d = if ($Raw.PSObject.Properties['DBInstances'] -and $Raw.DBInstances) { @($Raw.DBInstances)[0] } else { $null }
    if (-not $d) { return $null }
    $dHasTags = ($null -ne $d.PSObject.Properties['TagList'])
    $dTags = if ($dHasTags) { @($d.TagList | Where-Object { $_ }) } else { @() }
    return [PSCustomObject]@{
        Id = [string]$d.DBInstanceIdentifier; Type = 'db'; Status = [string]$d.DBInstanceStatus
        Engine = [string]$d.Engine; EngineVersion = [string]$d.EngineVersion
        DeletionProtection = [bool]$d.DeletionProtection; Arn = [string]$d.DBInstanceArn
        ResourceId = [string]$d.DbiResourceId
        ReadReplicas = @(@($d.ReadReplicaDBInstanceIdentifiers) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        GlobalClusterId = ''; EngineMode = ''; BacktrackWindow = 0
        MasterSecretArn = (Get-RdsMasterSecretArn -Resource $d); ClusterId = [string]$d.DBClusterIdentifier
        Members = @(); Endpoint = $(if ($d.Endpoint) { [string]$d.Endpoint.Address } else { '' })
        IsReadReplica = (-not [string]::IsNullOrEmpty([string]$d.ReadReplicaSourceDBInstanceIdentifier))
        TagList = $dTags; HasTagList = $dHasTags
    }
}

function Get-BGSwResourceDetailsBatch {
    <#
    .DESCRIPTION
    Fetches Get-BGSwResourceDetails for multiple { Key; Id; Type } specs in parallel via Invoke-ParallelAwsRead.
    Deduplicates identical Type|Id requests. Returns hashtable Key -> @{ Ok; Details; Kind; Error }.
    #>
    param([object[]]$Items, [int]$ThrottleLimit = 6)
    $out = @{}
    $list = @($Items | Where-Object { $_ -and $_.Key -and $_.Id })
    if ($list.Count -eq 0) { return $out }
    $unique = @{}
    $specs = New-Object System.Collections.Generic.List[object]
    foreach ($it in $list) {
        $t = if ($it.Type) { [string]$it.Type } else { 'db' }
        $uKey = "$t|$($it.Id)"
        if (-not $unique.ContainsKey($uKey)) {
            $unique[$uKey] = $t
            $cliArgs = if ($t -eq 'cluster') { @('rds', 'describe-db-clusters', '--db-cluster-identifier', [string]$it.Id, '--profile', $global:AWSProfile) }
                    else { @('rds', 'describe-db-instances', '--db-instance-identifier', [string]$it.Id, '--profile', $global:AWSProfile) }
            $specs.Add(@{ Key = $uKey; Args = $cliArgs })
        }
    }
    $res = Invoke-ParallelAwsRead -Specs $specs.ToArray() -ThrottleLimit $ThrottleLimit
    foreach ($it in $list) {
        $t = if ($it.Type) { [string]$it.Type } else { 'db' }
        $r = $res["$t|$($it.Id)"]
        if ($r -and $r.Ok) {
            $out[[string]$it.Key] = [PSCustomObject]@{ Ok = $true; Details = (ConvertTo-BGSwResourceDetailObject -Raw $r.Data -Type $t); Kind = ''; Error = '' }
        } elseif ($r -and $r.Kind -eq 'NotFound') {
            $out[[string]$it.Key] = [PSCustomObject]@{ Ok = $true; Details = $null; Kind = 'NotFound'; Error = '' }
        } else {
            $out[[string]$it.Key] = [PSCustomObject]@{ Ok = $false; Details = $null; Kind = $(if ($r) { $r.Kind } else { 'Unknown' }); Error = $(if ($r) { $r.Error } else { 'describe failed' }) }
        }
    }
    return $out
}

function Get-BGSwDeploymentsByIdParallel {
    # Fetches multiple Blue/Green deployments by identifier concurrently. Returns hashtable Id -> @{ Ok; Deployment; Kind; Error }.
    param([string[]]$Ids, [int]$ThrottleLimit = 6)
    $out = @{}
    $list = @($Ids | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    if ($list.Count -eq 0) { return $out }
    $specs = @($list | ForEach-Object { @{ Key = $_; Args = @('rds', 'describe-blue-green-deployments', '--blue-green-deployment-identifier', $_, '--profile', $global:AWSProfile) } })
    $res = Invoke-ParallelAwsRead -Specs $specs -ThrottleLimit $ThrottleLimit
    foreach ($id in $list) {
        $r = $res[$id]
        if ($r -and $r.Ok) {
            $dep = if ($r.Data -and $r.Data.BlueGreenDeployments -and @($r.Data.BlueGreenDeployments).Count -gt 0) { @($r.Data.BlueGreenDeployments)[0] } else { $null }
            $out[$id] = [PSCustomObject]@{ Ok = $true; Deployment = $dep; Kind = ''; Error = '' }
        } elseif ($r -and $r.Kind -eq 'NotFound') {
            $out[$id] = [PSCustomObject]@{ Ok = $true; Deployment = $null; Kind = 'NotFound'; Error = '' }
        } else {
            $out[$id] = [PSCustomObject]@{ Ok = $false; Deployment = $null; Kind = $(if ($r) { $r.Kind } else { 'Unknown' }); Error = $(if ($r) { $r.Error } else { 'describe failed' }) }
        }
    }
    return $out
}
