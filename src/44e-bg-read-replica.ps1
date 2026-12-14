# --- BLUE/GREEN READ REPLICA INTERACTIVE WORKFLOWS (PRE-BG DELETE & POST-CLEANUP RECREATE) ---

function Wait-BGReadReplicaDeleted {
    param(
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$Region,
        [int]$TimeoutSeconds = 1800,
        [int]$PollSeconds = 15
    )
    if ($global:DryRun) {
        Write-Host "  [DRY-RUN] Skipping wait for Read Replica '$ReplicaId' deletion." -ForegroundColor Magenta
        return $true
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $start = Get-Date
    Write-Host "  Waiting for Read Replica '$ReplicaId' to be completely deleted (ESC to cancel waiting)..." -ForegroundColor Cyan
    while ((Get-Date) -lt $deadline) {
        $argsList = @('rds', 'describe-db-instances', '--db-instance-identifier', $ReplicaId, '--profile', $global:AWSProfile)
        if ($Region) { $argsList += @('--region', $Region) }
        try {
            $resp = Invoke-AwsJson -Arguments $argsList
            $inst = if ($resp -and $resp.DBInstances) { @($resp.DBInstances)[0] } else { $null }
            if (-not $inst) {
                Write-Host "  Read Replica '$ReplicaId' has been deleted." -ForegroundColor Green
                try { Send-BGNotification -Title 'RDS Read Replica Deleted' -Message "Read Replica '$ReplicaId' has been deleted." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
                return $true
            }
            $elapsed = [int]((Get-Date) - $start).TotalSeconds
            Write-Host ("  [{0,4}s] '{1}' status: {2}" -f $elapsed, $ReplicaId, [string]$inst.DBInstanceStatus) -ForegroundColor DarkGray
        } catch {
            if ("$_" -match 'DBInstanceNotFound') {
                Write-Host "  Read Replica '$ReplicaId' has been deleted." -ForegroundColor Green
                try { Send-BGNotification -Title 'RDS Read Replica Deleted' -Message "Read Replica '$ReplicaId' has been deleted." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
                return $true
            }
            Write-Host "  Error polling '$ReplicaId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Yellow
        }
        $waitEnd = (Get-Date).AddSeconds([math]::Max(1, $PollSeconds))
        while ((Get-Date) -lt $waitEnd) {
            try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::Escape) {
                        Write-Host "  Wait cancelled by user (ESC). The Read Replica config backup is safely saved." -ForegroundColor Yellow
                        return $false
                    }
                }
            } catch { Write-RdsIgnored $_ }
            Start-Sleep -Milliseconds 100
        }
    }
    Write-Host "  Timed out waiting for Read Replica '$ReplicaId' to finish deleting." -ForegroundColor Yellow
    return $false
}

function global:Invoke-BGCreateReadReplicaPreStep {
    <#
    .DESCRIPTION
    Pre-Blue/Green step called right after source selection in New-BGDeployment-Interactive.
    Standard procedure: always document (client report .md + .html + JSON state) and delete Read Replicas
    before creating the Blue/Green deployment, then recreate them after switchover and old Blue cleanup.
    Returns @{ Action = 'Continue'|'Cancel'; StatePaths = @(...); RefreshedSource = $obj }.
    #>
    param(
        [Parameter(Mandatory = $true)]$SourceInstance,
        [Parameter(Mandatory = $true)]$Plan
    )
    $existingSaved = @(Get-BGReadReplicaRecords -ProfileName $global:AWSProfile -SourceId $Plan.SourceId -Statuses @('DELETED_PRE_BG'))
    $linkedPaths = New-Object System.Collections.Generic.List[string]
    foreach ($rec in $existingSaved) {
        if ($rec.StatePath) { $linkedPaths.Add([string]$rec.StatePath) }
    }

    $rawRefs = @()
    $clusterReplicaRefs = @()
    if (-not $Plan.IsAurora) {
        if ($SourceInstance.PSObject.Properties['ReadReplicaDBInstanceIdentifiers'] -and $SourceInstance.ReadReplicaDBInstanceIdentifiers) {
            $rawRefs += @($SourceInstance.ReadReplicaDBInstanceIdentifiers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        }
        if ($SourceInstance.PSObject.Properties['ReadReplicaDBClusterIdentifiers'] -and $SourceInstance.ReadReplicaDBClusterIdentifiers) {
            $clusterReplicaRefs += @($SourceInstance.ReadReplicaDBClusterIdentifiers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        }
    }
    if ($rawRefs.Count -eq 0 -and $clusterReplicaRefs.Count -eq 0) {
        if ($existingSaved.Count -gt 0) {
            $ids = (@($existingSaved | ForEach-Object { [string]$_.ReplicaId }) -join ', ')
            Write-Host "Found saved pre-BG Read Replica backup(s) for '$($Plan.SourceId)': $ids (will be linked to this BG deployment)." -ForegroundColor Cyan
        }
        return [PSCustomObject]@{ Action = 'Continue'; StatePaths = $linkedPaths.ToArray(); RefreshedSource = $SourceInstance }
    }
    if ($rawRefs.Count -eq 0 -and $clusterReplicaRefs.Count -gt 0) {
        Show-Header
        Write-Host "=== AURORA READ REPLICA CLUSTER(S) DETECTED ON '$($Plan.SourceId)' ===" -ForegroundColor Red
        Write-Host ("ReadReplicaDBClusterIdentifiers: " + ($clusterReplicaRefs -join ', ')) -ForegroundColor Yellow
        Write-Host "AWS Blue/Green deployments may reject primaries with attached Aurora Read Replica clusters." -ForegroundColor Yellow
        Write-Host "These are DB clusters (not standalone DB instances) and must be handled/removed as clusters before Blue/Green." -ForegroundColor Gray
        $goCl = "$(Read-Host 'Continue Blue/Green creation anyway? (y/N)')".Trim()
        if ($goCl -notmatch '^(?i)(y|yes)$') {
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
        return [PSCustomObject]@{ Action = 'Continue'; StatePaths = $linkedPaths.ToArray(); RefreshedSource = $SourceInstance }
    }

    $primaryRegion = try { Get-EffectiveRegion } catch { [string]$global:AWSRegion }
    if (-not $primaryRegion -and [string]$SourceInstance.DBInstanceArn -match '^arn:[^:]+:rds:([^:]+):') { $primaryRegion = $Matches[1] }
    $primaryVpc = if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup) { [string]$SourceInstance.DBSubnetGroup.VpcId } else { '' }

    Show-Header
    Write-Host "=== READ REPLICA(S) DETECTED ON '$($Plan.SourceId)' ===" -ForegroundColor Yellow
    Write-Host "Standard Blue/Green procedure requires:" -ForegroundColor White
    Write-Host "  1. Document all Read Replica configurations (client report + saved state)" -ForegroundColor Gray
    Write-Host "  2. Delete the Read Replica(s) before creating the Blue/Green deployment" -ForegroundColor Gray
    Write-Host "  3. Create BG -> Switchover -> Delete BG & old Blue -> Recreate Read Replica(s)" -ForegroundColor Gray
    Write-Host ""
    Write-Host "Inspecting $($rawRefs.Count) Read Replica(s)..." -ForegroundColor Cyan

    $fetched = New-Object System.Collections.Generic.List[object]
    $hasDiffVpcOrCross = $false
    if ($clusterReplicaRefs.Count -gt 0) {
        Write-Host ("WARNING: Primary also has Aurora Read Replica cluster(s) (ReadReplicaDBClusterIdentifiers): " + ($clusterReplicaRefs -join ', ')) -ForegroundColor Red
        Write-Host "         Cluster replicas are NOT deleted automatically; remove them separately if needed." -ForegroundColor Yellow
    }
    $parsedRefs = @($rawRefs | ForEach-Object { Resolve-BGReadReplicaRef -Ref ([string]$_) -PrimaryRegion $primaryRegion })
    $rrSpecs = New-Object System.Collections.Generic.List[object]
    $seenRegions = @{}
    for ($idx = 0; $idx -lt $parsedRefs.Count; $idx++) {
        $pr = $parsedRefs[$idx]
        $dArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $pr.ReplicaId, '--profile', $global:AWSProfile)
        if ($pr.Region) { $dArgs += @('--region', $pr.Region) }
        $rrSpecs.Add(@{ Key = "rr$idx"; Args = $dArgs })
        $regKey = if ($pr.Region) { [string]$pr.Region } else { '__default__' }
        if (-not $seenRegions.ContainsKey($regKey)) {
            $seenRegions[$regKey] = $true
            $cwArgs = @('cloudwatch', 'describe-alarms', '--profile', $global:AWSProfile)
            if ($pr.Region) { $cwArgs += @('--region', $pr.Region) }
            $rrSpecs.Add(@{ Key = "cw_$regKey"; Args = $cwArgs })
            $evArgs = @('rds', 'describe-event-subscriptions', '--profile', $global:AWSProfile)
            if ($pr.Region) { $evArgs += @('--region', $pr.Region) }
            $rrSpecs.Add(@{ Key = "ev_$regKey"; Args = $evArgs })
        }
    }
    $rrResMap = Invoke-ParallelAwsRead -Specs $rrSpecs.ToArray() -ThrottleLimit 6
    for ($idx = 0; $idx -lt $parsedRefs.Count; $idx++) {
        $parsed = $parsedRefs[$idx]
        $rrRes = $rrResMap["rr$idx"]
        $rrInst = $null
        $rrTags = @()
        if (-not $rrRes -or -not $rrRes.Ok) {
            Write-Host "  ERROR: Could not describe Read Replica '$($parsed.ReplicaId)' ($(if ($rrRes) { $rrRes.Kind } else { 'Unknown' })): $(if ($rrRes) { $rrRes.Error } else { 'describe failed' })" -ForegroundColor Red
            Read-Host 'Press Enter to cancel...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
        if ($rrRes.Data -and $rrRes.Data.DBInstances) { $rrInst = @($rrRes.Data.DBInstances)[0] }
        if (-not $rrInst) {
            Write-Host "  ERROR: Read Replica '$($parsed.ReplicaId)' was not returned by AWS." -ForegroundColor Red
            Read-Host 'Press Enter to cancel...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
        if ($null -ne $rrInst.PSObject.Properties['TagList'] -and @($rrInst.TagList).Count -gt 0) {
            $rrTags = @($rrInst.TagList)
        } elseif ($rrInst.DBInstanceArn -and $null -eq $rrInst.PSObject.Properties['TagList']) {
            $tArgs = @('rds', 'list-tags-for-resource', '--resource-name', [string]$rrInst.DBInstanceArn, '--profile', $global:AWSProfile)
            if ($parsed.Region) { $tArgs += @('--region', $parsed.Region) }
            try {
                $tResp = Invoke-AwsJson -Arguments $tArgs
                if ($tResp -and $tResp.TagList) { $rrTags = @($tResp.TagList) }
            } catch {
                Write-Log "Could not read tags for Read Replica '$($parsed.ReplicaId)': $_" -NoConsole
            }
        }

        $regKey = if ($parsed.Region) { [string]$parsed.Region } else { '__default__' }
        $extraInfo = $null
        $matchedAlarms = @()
        $matchedSubs = @()
        $cwRes = $rrResMap["cw_$regKey"]
        if ($cwRes -and $cwRes.Ok -and $cwRes.Data -and $cwRes.Data.PSObject.Properties['MetricAlarms'] -and $cwRes.Data.MetricAlarms) {
            foreach ($al in @($cwRes.Data.MetricAlarms)) {
                if (-not $al -or -not $al.PSObject.Properties['Dimensions'] -or -not $al.Dimensions) { continue }
                $hit = @($al.Dimensions | Where-Object { $_ -and [string]$_.Name -eq 'DBInstanceIdentifier' -and [string]$_.Value -ieq [string]$parsed.ReplicaId })
                if ($hit.Count -gt 0 -and $al.AlarmName) { $matchedAlarms += [string]$al.AlarmName }
            }
        } elseif ($cwRes -and -not $cwRes.Ok) {
            Write-Log "Could not read CloudWatch alarms in region '$regKey' for Read Replica '$($parsed.ReplicaId)': $($cwRes.Error)" -NoConsole
        }
        $evRes = $rrResMap["ev_$regKey"]
        if ($evRes -and $evRes.Ok -and $evRes.Data -and $evRes.Data.PSObject.Properties['EventSubscriptionsList'] -and $evRes.Data.EventSubscriptionsList) {
            foreach ($sub in @($evRes.Data.EventSubscriptionsList)) {
                if (-not $sub) { continue }
                $srcType = if ($sub.PSObject.Properties['SourceType']) { [string]$sub.SourceType } else { '' }
                if ($srcType -and $srcType -ine 'db-instance') { continue }
                $srcIds = if ($sub.PSObject.Properties['SourceIdsList'] -and $sub.SourceIdsList) { @($sub.SourceIdsList | ForEach-Object { [string]$_ }) } else { @() }
                if ($srcIds.Count -eq 0 -or ($srcIds -contains [string]$parsed.ReplicaId)) {
                    $subName = if ($sub.PSObject.Properties['CustSubscriptionId'] -and $sub.CustSubscriptionId) { [string]$sub.CustSubscriptionId } else { [string]$sub.EventSubscriptionArn }
                    if ($subName) { $matchedSubs += $subName }
                }
            }
        } elseif ($evRes -and -not $evRes.Ok) {
            Write-Log "Could not read RDS event subscriptions in region '$regKey' for Read Replica '$($parsed.ReplicaId)': $($evRes.Error)" -NoConsole
        }
        if (($cwRes -and $cwRes.Ok) -or ($evRes -and $evRes.Ok)) {
            $extraInfo = @{
                CloudWatchAlarms   = @($matchedAlarms | Sort-Object -Unique)
                EventSubscriptions = @($matchedSubs | Sort-Object -Unique)
            }
        }

        $snap = Get-BGReadReplicaConfigSnapshot -ReplicaInstance $rrInst -PrimaryInstance $SourceInstance -Tags $rrTags -PrimaryRegion $primaryRegion -ReplicaRegion $parsed.Region -ExtraInfo $extraInfo
        if ($snap.IsCrossRegion -or -not $snap.SameVpc) { $hasDiffVpcOrCross = $true }
        $fetched.Add([PSCustomObject]@{ Ref = $parsed; Instance = $rrInst; Snapshot = $snap })

        $vpcNote = if ($snap.IsCrossRegion) { "CROSS-REGION ($($snap.ReplicaRegion))" }
                   elseif ($snap.SameVpc) { "SAME VPC ($($snap.ReplicaVpcId))" }
                   else { "DIFFERENT VPC ($($snap.ReplicaVpcId) != primary $primaryVpc)" }
        $vpcColor = if ($snap.IsCrossRegion -or -not $snap.SameVpc) { 'Red' } else { 'Yellow' }
        Write-Host ("  - {0} | {1} | status: {2} | DelProt: {3} | {4}" -f $snap.ReplicaId, $snap.Config.DBInstanceClass, [string]$rrInst.DBInstanceStatus, $(if ($snap.Config.DeletionProtection) { 'ON' } else { 'off' }), $vpcNote) -ForegroundColor $vpcColor
        if ($snap.Config.PSObject.Properties['CascadingReadReplicas'] -and @($snap.Config.CascadingReadReplicas).Count -gt 0) {
            Write-Host ("    WARNING: CASCADING Read Replica(s) attached to '{0}': {1}" -f $snap.ReplicaId, (@($snap.Config.CascadingReadReplicas) -join ', ')) -ForegroundColor Red
        }
        if ($snap.Config.PSObject.Properties['PendingModifiedValues'] -and $snap.Config.PendingModifiedValues) {
            Write-Host ("    WARNING: Unapplied PendingModifiedValues on '{0}': {1}" -f $snap.ReplicaId, ($snap.Config.PendingModifiedValues | ConvertTo-Json -Depth 4 -Compress)) -ForegroundColor Yellow
        }
        if ($snap.Config.PSObject.Properties['DBParameterGroupApplyStatus'] -and $snap.Config.DBParameterGroupApplyStatus -and ($snap.Config.DBParameterGroupApplyStatus -ine 'in-sync')) {
            Write-Host ("    Note: Parameter Group '{0}' status is '{1}' (not in-sync)" -f $snap.Config.DBParameterGroupName, $snap.Config.DBParameterGroupApplyStatus) -ForegroundColor Yellow
        }
        if ($snap.Config.PSObject.Properties['AssociatedRoles'] -and @($snap.Config.AssociatedRoles).Count -gt 0) {
            Write-Host ("    Note: {0} IAM role(s) attached (will be saved & re-attached post-create)" -f @($snap.Config.AssociatedRoles).Count) -ForegroundColor Cyan
        }
        if ($snap.Config.PSObject.Properties['DomainMemberships'] -and @($snap.Config.DomainMemberships).Count -gt 0) {
            $dmNames = (@($snap.Config.DomainMemberships | ForEach-Object { if ($_.Domain) { $_.Domain } else { $_.FQDN } }) -join ', ')
            Write-Host ("    Note: Active Directory domain membership: {0}" -f $dmNames) -ForegroundColor Cyan
        }
    }
    Write-Host ""

    $opts = @(
        "Document config (client report) & DELETE Read Replica(s) now, wait, then continue BG [Recommended]",
        "Document config ONLY (save client report) and return to menu",
        "Skip deletion and continue BG with existing Read Replica(s)",
        "Cancel"
    )
    $r = Resolve-MenuResult -Result (Show-Menu -Title "Read Replica(s) on '$($Plan.SourceId)' - Choose Action" -Options $opts) -Count $opts.Count -ExcludeLast 1
    if ($r.Action -ne 'Selected') {
        return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
    }
    if ($r.Index -eq 2) {
        if ($hasDiffVpcOrCross) {
            Write-Host "WARNING: At least one Read Replica is in a DIFFERENT VPC or Region. AWS Blue/Green does not support this and creation will likely fail." -ForegroundColor Red
            $go = "$(Read-Host 'Continue anyway? (y/N)')".Trim()
            if ($go -notmatch '^(?i)(y|yes)$') { return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance } }
        }
        return [PSCustomObject]@{ Action = 'Continue'; StatePaths = $linkedPaths.ToArray(); RefreshedSource = $SourceInstance }
    }

    # Index 0 (document + delete) or Index 1 (document only)
    $savedItems = New-Object System.Collections.Generic.List[object]
    foreach ($f in $fetched) {
        $exp = Export-BGReadReplicaClientReport -Snapshot $f.Snapshot
        if (-not (Test-Path -LiteralPath $exp.MdPath) -or -not (Test-Path -LiteralPath $exp.StatePath)) {
            Write-Host "ERROR: Failed to verify saved Read Replica report/state on disk. Aborting before any deletion." -ForegroundColor Red
            Read-Host 'Press Enter to menu...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
        $savedItems.Add($exp)
        Write-Host "Saved client report (MD)   : $($exp.MdPath)" -ForegroundColor Green
        Write-Host "Saved client report (HTML) : $($exp.HtmlPath)" -ForegroundColor Green
        Write-Host "Saved recreation state     : $($exp.StatePath)" -ForegroundColor DarkGray
        Write-Log "Read Replica config backed up: $($f.Snapshot.ReplicaId) -> $($exp.MdPath) | $($exp.StatePath)" -NoConsole
    }

    if ($r.Index -eq 1) {
        Write-Host "`nClient report(s) saved. No Read Replica was deleted." -ForegroundColor Cyan
        Read-Host 'Press Enter to menu...' | Out-Null
        return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
    }

    # Index 0: delete each Read Replica and wait until gone
    foreach ($exp in $savedItems) {
        $snap = $exp.Snapshot
        $rrId = [string]$snap.ReplicaId
        $rrReg = if ($snap.ReplicaRegion) { [string]$snap.ReplicaRegion } else { $primaryRegion }
        $delArgs = @('rds', 'delete-db-instance', '--db-instance-identifier', $rrId, '--skip-final-snapshot', '--profile', $global:AWSProfile)
        if ($rrReg) { $delArgs += @('--region', $rrReg) }

        Write-Host ""
        Write-Host "Read Replica '$rrId' configuration is documented and saved." -ForegroundColor Cyan
        if ($snap.Config.DeletionProtection) {
            Write-Host "  Note: DeletionProtection is ON - it will be disabled first (and restored when recreating)." -ForegroundColor Yellow
        }
        Show-RdsPlannedCommand -Arguments $delArgs -Label "Delete Read Replica '$rrId'"
        if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources @($rrId) -RequireResourceName)) {
            Write-Host "Deletion of '$rrId' cancelled. Blue/Green creation aborted (backup reports remain saved)." -ForegroundColor Yellow
            Read-Host 'Press Enter to menu...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }

        try {
            if ($snap.Config.DeletionProtection) {
                $modArgs = @('rds', 'modify-db-instance', '--db-instance-identifier', $rrId, '--no-deletion-protection', '--apply-immediately', '--profile', $global:AWSProfile)
                if ($rrReg) { $modArgs += @('--region', $rrReg) }
                Write-Host "  Disabling DeletionProtection on '$rrId'..." -ForegroundColor Yellow
                Invoke-AWS-WithRetry -Arguments $modArgs | Out-Null
            }
            Write-Host "  Deleting Read Replica '$rrId' (no final snapshot)..." -ForegroundColor Yellow
            Invoke-AWS-WithRetry -Arguments $delArgs | Out-Null
        } catch {
            Write-Host "  ERROR deleting Read Replica '$rrId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host 'Press Enter to menu...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }

        if (-not $global:DryRun) {
            $snap.Status = 'DELETED_PRE_BG'
            $snap.DeletedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            Save-BGReadReplicaRecord -Record $snap -Path $exp.StatePath | Out-Null
            $linkedPaths.Add([string]$exp.StatePath)
        }

        if (-not (Wait-BGReadReplicaDeleted -ReplicaId $rrId -Region $rrReg)) {
            Write-Host "Read Replica '$rrId' is still deleting. Re-run 'Create Blue/Green Deployment' once deletion finishes; the saved config will be linked automatically." -ForegroundColor Yellow
            Read-Host 'Press Enter to menu...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
    }

    Clear-InstanceCache
    $refreshed = $SourceInstance
    if (-not $global:DryRun) {
        try {
            $fresh = Get-CurrentInstanceObject -InstanceId $Plan.SourceId
            if ($fresh) { $refreshed = $fresh }
        } catch { Write-RdsIgnored $_ }
    }
    return [PSCustomObject]@{ Action = 'Continue'; StatePaths = $linkedPaths.ToArray(); RefreshedSource = $refreshed }
}

function global:Set-BGReadReplicaDeploymentLink {
    param(
        [string[]]$StatePaths,
        [string]$BGDeploymentId,
        [string]$BGDeploymentName
    )
    if (-not $StatePaths -or $StatePaths.Count -eq 0 -or [string]::IsNullOrWhiteSpace($BGDeploymentId)) { return }
    foreach ($p in @($StatePaths | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) {
        try {
            $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            $rec = ConvertFrom-Json -InputObject $raw
            if ($null -eq $rec) { continue }
            if ($rec.PSObject.Properties['BGDeploymentId']) { $rec.BGDeploymentId = $BGDeploymentId }
            else { $rec | Add-Member -NotePropertyName 'BGDeploymentId' -NotePropertyValue $BGDeploymentId -Force }
            if ($rec.PSObject.Properties['BGDeploymentName']) { $rec.BGDeploymentName = $BGDeploymentName }
            else { $rec | Add-Member -NotePropertyName 'BGDeploymentName' -NotePropertyValue $BGDeploymentName -Force }
            Save-BGReadReplicaRecord -Record $rec -Path $p | Out-Null
        } catch {
            Write-Log "Could not link Read Replica state '$p' to BG '$BGDeploymentId': $_" -NoConsole
        }
    }
}

function global:Find-BGReadReplicaActiveDeployment {
    <#
    .DESCRIPTION
    Returns any Blue/Green deployment that still references the given PrimaryId or BGDeploymentId
    (so we can warn/block recreating a Read Replica before switchover and BG cleanup are complete).
    #>
    param(
        [object[]]$Deployments,
        [Parameter(Mandatory = $true)][string]$PrimaryId,
        [string]$BGDeploymentId
    )
    $esc = [regex]::Escape($PrimaryId)
    $arnRx = "(?i):(db|cluster):$esc$"
    $hits = @()
    foreach ($bg in @($Deployments | Where-Object { $_ })) {
        $id = [string]$bg.BlueGreenDeploymentIdentifier
        if ($BGDeploymentId -and $id -eq $BGDeploymentId) { $hits += $bg; continue }
        $src = [string]$bg.Source
        $tgt = [string]$bg.Target
        if (($src -and $src -match $arnRx) -or ($tgt -and $tgt -match $arnRx)) { $hits += $bg; continue }
        $matchedDetail = $false
        if ($bg.PSObject.Properties['SwitchoverDetails'] -and $bg.SwitchoverDetails) {
            foreach ($sd in @($bg.SwitchoverDetails | Where-Object { $_ })) {
                if (([string]$sd.SourceMember -match $arnRx) -or ([string]$sd.TargetMember -match $arnRx)) {
                    $matchedDetail = $true; break
                }
            }
        }
        if ($matchedDetail) { $hits += $bg }
    }
    return $hits
}

function global:Invoke-BGReadReplicaRecreate {
    <#
    .DESCRIPTION
    Recreates a previously documented & deleted Read Replica from its saved state record.
    Handles minor/major engine family parameter group compatibility, DryRun, tracker notification,
    and optional post-create modify-db-instance settings.
    #>
    param([Parameter(Mandatory = $true)]$Record)

    if (-not (Assert-WritableProfile 'Recreate Read Replica')) { return $false }

    $c = $Record.Config
    $rrId = [string]$Record.ReplicaId
    $primaryId = [string]$Record.PrimaryId
    $primaryReg = if ($Record.PrimaryRegion) { [string]$Record.PrimaryRegion } else { try { Get-EffectiveRegion } catch { [string]$global:AWSRegion } }
    $rrReg = if ($Record.ReplicaRegion) { [string]$Record.ReplicaRegion } else { $primaryReg }

    Show-Header
    Write-Host "=== RECREATE READ REPLICA: $rrId ===" -ForegroundColor Cyan
    Write-Host "Primary DB         : $primaryId" -ForegroundColor White
    Write-Host "Saved At (UTC)     : $($Record.SavedAtUtc)" -ForegroundColor Gray
    if ($Record.ReportMdPath) { Write-Host "Client Report (MD) : $($Record.ReportMdPath)" -ForegroundColor DarkGray }
    if ($Record.ReportHtmlPath) { Write-Host "Client Report(HTML): $($Record.ReportHtmlPath)" -ForegroundColor DarkGray }
    Write-Host ""

    # 1. Verify primary exists and is available
    $pArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $primaryId, '--profile', $global:AWSProfile)
    if ($primaryReg) { $pArgs += @('--region', $primaryReg) }
    $primaryInst = $null
    try {
        $pResp = Invoke-AwsJson -Arguments $pArgs
        if ($pResp -and $pResp.DBInstances) { $primaryInst = @($pResp.DBInstances)[0] }
    } catch {
        Write-Host "ERROR: Primary DB '$primaryId' could not be read ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
    if (-not $primaryInst) {
        Write-Host "ERROR: Primary DB '$primaryId' was not found." -ForegroundColor Red
        return $false
    }
    $pStatus = [string]$primaryInst.DBInstanceStatus
    $pVer = [string]$primaryInst.EngineVersion
    Write-Host "Primary Status     : $pStatus ($($primaryInst.Engine) $pVer)" -ForegroundColor $(if ($pStatus -eq 'available') { 'Green' } else { 'Yellow' })
    if ($pStatus -ne 'available') {
        $go = "$(Read-Host "Primary '$primaryId' is '$pStatus' (not 'available'). Continue anyway? (y/N)")".Trim()
        if ($go -notmatch '^(?i)(y|yes)$') { return $false }
    }

    # 1b. Guard against recreating too early (multi-day BG window: BG deployment still exists!)
    $bgArgs = @('rds', 'describe-blue-green-deployments', '--profile', $global:AWSProfile)
    if ($primaryReg) { $bgArgs += @('--region', $primaryReg) }
    $activeBgs = @()
    try {
        $bgResp = Invoke-AwsJson -Arguments $bgArgs
        if ($bgResp -and $bgResp.BlueGreenDeployments) {
            $activeBgs = @(Find-BGReadReplicaActiveDeployment -Deployments @($bgResp.BlueGreenDeployments) -PrimaryId $primaryId -BGDeploymentId ([string]$Record.BGDeploymentId))
        }
    } catch {
        Write-Log "Could not check active Blue/Green deployments before recreating '$rrId': $_" -NoConsole
    }
    if ($activeBgs.Count -gt 0) {
        Write-Host ""
        Write-Host "WARNING: Active Blue/Green deployment(s) still exist for '$primaryId'!" -ForegroundColor Red
        foreach ($ab in $activeBgs) {
            $abStatus = [string]$ab.Status
            Write-Host ("  - {0} ({1})  Status: {2}" -f [string]$ab.BlueGreenDeploymentName, [string]$ab.BlueGreenDeploymentIdentifier, $abStatus) -ForegroundColor Yellow
            if ($abStatus -in @('PROVISIONING', 'AVAILABLE', 'SWITCHOVER_IN_PROGRESS')) {
                Write-Host "    Switchover has NOT completed yet! Recreating '$rrId' now would attach it to the OLD primary before switchover." -ForegroundColor Red
            } else {
                Write-Host "    Standard procedure: delete the Blue/Green deployment and old Blue first, then recreate the Read Replica." -ForegroundColor Yellow
            }
        }
        $forceRr = "$(Read-Host "Recreate Read Replica '$rrId' anyway despite active BG deployment? (y/N)")".Trim()
        if ($forceRr -notmatch '^(?i)(y|yes)$') {
            Write-Host "Cancelled. Finish switchover and delete the BG deployment + old Blue first, then recreate '$rrId'." -ForegroundColor Yellow
            return $false
        }
    }

    # 2. Check if Read Replica already exists
    $chkArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $rrId, '--profile', $global:AWSProfile)
    if ($rrReg) { $chkArgs += @('--region', $rrReg) }
    $exists = $false
    try {
        $chkResp = Invoke-AwsJson -Arguments $chkArgs
        if ($chkResp -and $chkResp.DBInstances -and @($chkResp.DBInstances).Count -gt 0) { $exists = $true }
    } catch {
        if ("$_" -notmatch 'DBInstanceNotFound') {
            Write-Host "Warning: could not verify whether '$rrId' already exists ($(Get-AwsErrorKind $_))." -ForegroundColor Yellow
        }
    }
    if ($exists) {
        Write-Host "Read Replica '$rrId' ALREADY exists in AWS!" -ForegroundColor Yellow
        $mark = "$(Read-Host "Mark this saved record as COMPLETED? (Y/n)")".Trim()
        if ($mark -notmatch '^(?i)(n|no)$') {
            $Record.Status = 'COMPLETED'
            $Record.RecreatedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            if ($Record.StatePath) { Save-BGReadReplicaRecord -Record $Record -Path $Record.StatePath | Out-Null }
            Write-Host "Marked as COMPLETED." -ForegroundColor Green
        }
        return $false
    }

    # 3. Check parameter/option group compatibility if engine version changed (major upgrade)
    $primaryPg = ''
    if ($primaryInst.PSObject.Properties['DBParameterGroups'] -and $primaryInst.DBParameterGroups) {
        $fp = @($primaryInst.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($fp) { $primaryPg = [string]$fp.DBParameterGroupName }
    }
    $targetPg = [string]$c.DBParameterGroupName
    $omitPg = $false
    $targetOg = [string]$c.OptionGroupName
    $omitOg = $false
    $famMap = $null
    try { $famMap = Get-EngineFamilyMap -Engine ([string]$primaryInst.Engine) } catch { $famMap = $null }
    $oldFam = Resolve-BGCreateTargetFamily -Engine ([string]$Record.PrimaryEngine) -Version ([string]$Record.PrimaryEngineVersion) -FamilyMap $famMap
    $newFam = Resolve-BGCreateTargetFamily -Engine ([string]$primaryInst.Engine) -Version $pVer -FamilyMap $famMap
    if ($oldFam -and $newFam -and ($oldFam -ine $newFam)) {
        Write-Host ""
        Write-Host "MAJOR UPGRADE DETECTED: engine family changed ($oldFam -> $newFam)." -ForegroundColor Yellow
        Write-Host "Saved parameter group '$targetPg' belongs to '$oldFam' and cannot be used on '$newFam'." -ForegroundColor Yellow
        $pgPick = Select-BGCreateParameterGroup -Family $newFam -CurrentName $primaryPg
        if ($pgPick.Action -ne 'OK') {
            Write-Host "Cancelled." -ForegroundColor Yellow
            return $false
        }
        $targetPg = [string]$pgPick.Name
        if ([string]::IsNullOrWhiteSpace($targetPg)) { $omitPg = $true }
        if ($targetOg -and $targetOg -notmatch '^default:') {
            Write-Host "Saved custom option group '$targetOg' may not match new engine family '$newFam'." -ForegroundColor Yellow
            $keepOg = "$(Read-Host "Keep option group '$targetOg'? (y/N - N omits it to use AWS default)")".Trim()
            if ($keepOg -notmatch '^(?i)(y|yes)$') { $omitOg = $true }
        }
    }

    # 3b. Resolve live primary ARN/VPC and target VPC so same-Region different-VPC replicas use the full
    # source ARN + --source-region (auto-generating PreSignedUrl in AWS CLI v2), which AWS requires for a
    # DB subnet group in another VPC. Never falls back to the primary's VPC.
    $primarySubnetGroup = if ($primaryInst.PSObject.Properties['DBSubnetGroup'] -and $primaryInst.DBSubnetGroup) { $primaryInst.DBSubnetGroup } else { $null }
    $primaryVpcNow = if ($primarySubnetGroup -and $primarySubnetGroup.VpcId) { [string]$primarySubnetGroup.VpcId } elseif ($Record.PSObject.Properties['PrimaryVpcId']) { [string]$Record.PrimaryVpcId } else { '' }
    $primaryArnNow = if ($primaryInst.PSObject.Properties['DBInstanceArn'] -and $primaryInst.DBInstanceArn) { [string]$primaryInst.DBInstanceArn }
                     elseif ($c.PSObject.Properties['SourceDBInstanceArn'] -and $c.SourceDBInstanceArn) { [string]$c.SourceDBInstanceArn }
                     elseif ($Record.PSObject.Properties['PrimaryArn'] -and $Record.PrimaryArn) { [string]$Record.PrimaryArn }
                     else { '' }
    $replicaVpcNow = if ($c.PSObject.Properties['VpcId'] -and $c.VpcId) { [string]$c.VpcId } elseif ($Record.PSObject.Properties['ReplicaVpcId']) { [string]$Record.ReplicaVpcId } else { '' }
    if (-not [bool]$Record.IsCrossRegion -and -not $replicaVpcNow -and $c.DBSubnetGroupName) {
        try {
            $sgDescArgs = @('rds', 'describe-db-subnet-groups', '--db-subnet-group-name', [string]$c.DBSubnetGroupName, '--profile', $global:AWSProfile)
            if ($rrReg) { $sgDescArgs += @('--region', $rrReg) }
            $sgResp = Invoke-AwsJson -Arguments $sgDescArgs
            if ($sgResp -and $sgResp.DBSubnetGroups) { $replicaVpcNow = [string](@($sgResp.DBSubnetGroups)[0].VpcId) }
        } catch { Write-RdsIgnored $_ }
    }
    $isDiffVpcNow = [bool]((-not [bool]$Record.IsCrossRegion) -and $primaryVpcNow -and $replicaVpcNow -and ($primaryVpcNow -ine $replicaVpcNow))

    # 4. Build commands and confirm
    $createOpts = @{
        TargetParameterGroup = $targetPg
        OmitParameterGroup   = $omitPg
        TargetOptionGroup    = $targetOg
        OmitOptionGroup      = $omitOg
        ProfileName          = $global:AWSProfile
        SourceArn            = $primaryArnNow
        PrimaryVpcId         = $primaryVpcNow
        ReplicaVpcId         = $replicaVpcNow
    }
    $primaryAllocNow = if ($primaryInst.PSObject.Properties['AllocatedStorage'] -and $primaryInst.AllocatedStorage) { [int]$primaryInst.AllocatedStorage } else { 0 }
    $createArgs = @(Get-BGReadReplicaCreateArguments -Snapshot $Record @createOpts)
    $postModArgs = @(Get-BGReadReplicaPostModifyArguments -Snapshot $Record -ProfileName $global:AWSProfile -TargetParameterGroup $targetPg -OmitParameterGroup:$omitPg -PrimaryParameterGroup $primaryPg -PrimaryAllocatedStorage $primaryAllocNow)
    $postRoleArgs = @(Get-BGReadReplicaPostRoleArguments -Snapshot $Record -ProfileName $global:AWSProfile)

    $pgCreateSupported = Test-BGReadReplicaCreateSupportsParameterGroup -Engine ([string]$c.Engine) -IsCrossRegion ([bool]$Record.IsCrossRegion)
    $pgDisplay = if ([string]::IsNullOrWhiteSpace($targetPg)) {
        '(default)'
    } elseif ($pgCreateSupported) {
        $targetPg
    } elseif (-not [bool]$Record.IsCrossRegion -and $primaryPg -and $targetPg -ieq $primaryPg) {
        "$targetPg (inherited from primary by AWS)"
    } else {
        "$targetPg (post-create modify; AWS does not accept PG at create for $($c.Engine))"
    }

    Write-Host ""
    Write-Host "Recreation Summary:" -ForegroundColor Cyan
    Write-Host ("  Replica ID       : {0}" -f $rrId) -ForegroundColor White
    Write-Host ("  Class / MultiAZ  : {0} / MultiAZ={1} / AZ={2}" -f $c.DBInstanceClass, $c.MultiAZ, $c.AvailabilityZone) -ForegroundColor White
    $vpcNote = if ($isDiffVpcNow) { " [DIFFERENT VPC from primary $primaryVpcNow -> Source ARN + --source-region]" } else { '' }
    Write-Host ("  Subnet Group/VPC : {0} ({1}){2}" -f $c.DBSubnetGroupName, $replicaVpcNow, $vpcNote) -ForegroundColor $(if ($isDiffVpcNow) { 'Yellow' } else { 'White' })
    Write-Host ("  Security Groups  : {0}" -f ((@($c.VpcSecurityGroupIds) -join ', '))) -ForegroundColor White
    Write-Host ("  Storage          : {0} (Max={1}, IOPS={2}, Thru={3})" -f $c.StorageType, $c.MaxAllocatedStorage, $c.Iops, $c.StorageThroughput) -ForegroundColor White
    Write-Host ("  Parameter Group  : {0}" -f $pgDisplay) -ForegroundColor White
    Write-Host ("  DeletionProtect  : {0}" -f $(if ($c.DeletionProtection) { 'ON' } else { 'off' })) -ForegroundColor White
    Write-Host ("  Tags             : {0}" -f @($c.Tags).Count) -ForegroundColor White
    Write-Host ""

    Show-RdsPlannedCommand -Arguments $createArgs -Label 'Create Read Replica command'
    if ($postModArgs.Count -gt 0) {
        Show-RdsPlannedCommand -Arguments $postModArgs -Label 'Follow-up modify command (after replica is available)'
    }
    foreach ($rCmd in $postRoleArgs) {
        Show-RdsPlannedCommand -Arguments $rCmd.Args -Label 'Follow-up IAM role attachment (after replica is available)'
    }
    if (-not (Confirm-CriticalAction -Action 'CREATE' -Resources @($rrId))) {
        Write-Host "Cancelled." -ForegroundColor Yellow
        return $false
    }

    try {
        Write-Host "Initiating Read Replica creation for '$rrId'..." -ForegroundColor Green
        Invoke-AwsJson -Arguments $createArgs | Out-Null
    } catch {
        Write-Host "ERROR creating Read Replica '$rrId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }

    if ($global:DryRun) {
        Write-Host "[DRY-RUN] Read Replica was not created." -ForegroundColor Magenta
        return $true
    }

    Clear-InstanceCache
    $Record.RecreatedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $hasPostMod = ($postModArgs.Count -gt 0 -or $postRoleArgs.Count -gt 0)
    $Record.Status = if ($hasPostMod) { 'AWAITING_POST_MODIFY' } else { 'COMPLETED' }
    $Record.PostModifyPending = $hasPostMod
    if ($Record.PSObject.Properties['PostModifyArgs']) { $Record.PostModifyArgs = @($postModArgs) }
    else { $Record | Add-Member -NotePropertyName 'PostModifyArgs' -NotePropertyValue @($postModArgs) -Force }
    if ($Record.PSObject.Properties['PostRoleArgs']) { $Record.PostRoleArgs = @($postRoleArgs) }
    else { $Record | Add-Member -NotePropertyName 'PostRoleArgs' -NotePropertyValue @($postRoleArgs) -Force }
    if ($Record.StatePath) { Save-BGReadReplicaRecord -Record $Record -Path $Record.StatePath | Out-Null }
    $script:HeaderNotifyCache = $null

    Write-Host "Read Replica '$rrId' creation initiated!" -ForegroundColor Green
    Write-Log "Read Replica recreation initiated: $rrId (source: $primaryId, postModifyPending: $hasPostMod)" -NoConsole

    # Register completion notification in tracker
    try {
        $notifCfg = Get-BGNotificationConfig
        $shouldTrack = ($notifCfg.AutoTrackOnCreate -eq 'ALWAYS')
        if ($notifCfg.AutoTrackOnCreate -eq 'ASK') {
            $ans = "$(Read-Host "Track '$rrId' and notify when it becomes available? [Y/n]")".Trim()
            if ($ans -notmatch '^(?i)(n|no)$') { $shouldTrack = $true }
        }
        if ($shouldTrack) {
            Add-TrackedReadReplicaCreate -ReplicaId $rrId -SourceDB $primaryId -ProfileName $global:AWSProfile -Region $rrReg | Out-Null
            Write-Host "[Notifications] Tracking '$rrId' - you will be notified when it is available." -ForegroundColor Green
        }
    } catch {
        Write-Log "Could not register Read Replica tracking: $_" -NoConsole
    }

    if ($hasPostMod) {
        Write-Host ""
        Write-Host "Post-create config saved for '$rrId' (maintenance window / backups / CA cert / PG / storage / IAM roles):" -ForegroundColor Yellow
        if ($postModArgs.Count -gt 0) {
            Write-Host ("  " + (Format-AwsCommand -Arguments $postModArgs)) -ForegroundColor DarkGray
        }
        foreach ($rCmd in $postRoleArgs) {
            Write-Host ("  " + (Format-AwsCommand -Arguments $rCmd.Args)) -ForegroundColor DarkGray
        }
        Write-Host "  [W] Wait until '$rrId' is 'available' and run this command automatically (ESC cancels wait) [DEFAULT]" -ForegroundColor Cyan
        Write-Host "  [M] Return to menu now - run it later via 'Recreate Saved Read Replica'" -ForegroundColor White
        $pmChoice = "$(Read-Host 'Choice [W/M] (Enter = W)')".Trim().ToUpper()
        if ($pmChoice -ne 'M') {
            Invoke-BGReadReplicaApplyPostModify -Record $Record -WaitIfNotReady | Out-Null
        } else {
            Write-Host "Command saved under 'Recreate Saved Read Replica' -> '$rrId' [AWAITING CONFIG]." -ForegroundColor Cyan
        }
    }
    return $true
}

function global:Get-BGReadReplicaLiveStatus {
    <#
    .DESCRIPTION
    Queries the current DBInstanceStatus of a Read Replica in AWS.
    Returns 'available', 'creating', 'modifying', ..., 'not found', or 'unknown'.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$Region
    )
    $a = @('rds', 'describe-db-instances', '--db-instance-identifier', $ReplicaId, '--profile', $global:AWSProfile)
    if ($Region) { $a += @('--region', $Region) }
    try {
        $resp = Invoke-AwsJson -Arguments $a
        if ($resp -and $resp.DBInstances -and @($resp.DBInstances).Count -gt 0) {
            $st = [string](@($resp.DBInstances)[0].DBInstanceStatus)
            if ($st) { return $st }
        }
        return 'not found'
    } catch {
        if ("$_" -match 'DBInstanceNotFound') { return 'not found' }
        Write-Log "Could not query live status for Read Replica '$ReplicaId': $_" -NoConsole
        return 'unknown'
    }
}

function global:Wait-BGReadReplicaAvailable {
    <#
    .DESCRIPTION
    Polls AWS until a Read Replica reaches status 'available'. ESC cancels waiting cleanly while
    leaving the saved post-create modify command intact for later execution.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$Region,
        [int]$TimeoutSeconds = 21600,
        [int]$PollSeconds = 20
    )
    if ($global:DryRun) {
        Write-Host "  [DRY-RUN] Skipping wait for '$ReplicaId' to become available." -ForegroundColor Magenta
        return $true
    }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $start = Get-Date
    Write-Host "  Waiting for Read Replica '$ReplicaId' to become 'available' (poll every ${PollSeconds}s, ESC = back to menu)..." -ForegroundColor Cyan
    while ((Get-Date) -lt $deadline) {
        $st = Get-BGReadReplicaLiveStatus -ReplicaId $ReplicaId -Region $Region
        if ($st -eq 'available') {
            Write-Host "  Read Replica '$ReplicaId' is now 'available'." -ForegroundColor Green
            try { Send-BGNotification -Title 'RDS Read Replica Ready' -Message "Read Replica '$ReplicaId' is available - ready to apply post-create config." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
            return $true
        }
        if ($st -eq 'not found') {
            Write-Host "  Read Replica '$ReplicaId' was not found in AWS." -ForegroundColor Red
            return $false
        }
        $elapsed = [int]((Get-Date) - $start).TotalSeconds
        Write-Host ("  [{0,4}s] '{1}' status: {2}" -f $elapsed, $ReplicaId, $st) -ForegroundColor DarkGray
        $waitEnd = (Get-Date).AddSeconds([math]::Max(1, $PollSeconds))
        while ((Get-Date) -lt $waitEnd) {
            try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
            try {
                if ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::Escape) {
                        Write-Host "  Wait cancelled (ESC). Command remains saved in 'Recreate Saved Read Replica'." -ForegroundColor Yellow
                        return $false
                    }
                }
            } catch { Write-RdsIgnored $_ }
            Start-Sleep -Milliseconds 100
        }
    }
    Write-Host "  Timed out waiting for '$ReplicaId' to become available. Run the saved command later from 'Recreate Saved Read Replica'." -ForegroundColor Yellow
    return $false
}

function global:Invoke-BGReadReplicaApplyPostModify {
    <#
    .DESCRIPTION
    Applies the saved post-create modify-db-instance command (maintenance window, backup retention,
    CA cert, or deferred parameter group) for a recreated Read Replica. Checks readiness first and
    supports waiting until 'available'. Marks the saved record COMPLETED upon success.
    #>
    param(
        [Parameter(Mandatory = $true)]$Record,
        [switch]$WaitIfNotReady
    )
    if (-not (Assert-WritableProfile 'Apply Read Replica post-create config')) { return $false }

    $rrId = [string]$Record.ReplicaId
    $rrReg = if ($Record.ReplicaRegion) { [string]$Record.ReplicaRegion } elseif ($Record.PrimaryRegion) { [string]$Record.PrimaryRegion } else { try { Get-EffectiveRegion } catch { [string]$global:AWSRegion } }
    $modArgs = @(Get-BGReadReplicaPendingModifyArgs -Record $Record -ProfileName $global:AWSProfile)
    $roleArgSets = @(Get-BGReadReplicaPendingRoleArgs -Record $Record -ProfileName $global:AWSProfile)
    if ($modArgs.Count -eq 0 -and $roleArgSets.Count -eq 0) {
        Write-Host "No awaiting post-create commands for '$rrId'." -ForegroundColor Yellow
        return $false
    }

    Write-Host ""
    Write-Host "=== COMPLETE READ REPLICA CONFIG: $rrId ===" -ForegroundColor Cyan
    if ($modArgs.Count -gt 0) {
        Write-Host "  Command: $(Format-AwsCommand -Arguments $modArgs)" -ForegroundColor White
    }
    foreach ($rCmd in $roleArgSets) {
        Write-Host "  IAM Role: $(Format-AwsCommand -Arguments $rCmd.Args)" -ForegroundColor White
    }

    $liveStatus = Get-BGReadReplicaLiveStatus -ReplicaId $rrId -Region $rrReg
    if ($liveStatus -eq 'not found') {
        Write-Host "  Read Replica '$rrId' does not exist in AWS yet. Recreate it first." -ForegroundColor Red
        return $false
    }
    if ($liveStatus -ne 'available') {
        if ($WaitIfNotReady) {
            if (-not (Wait-BGReadReplicaAvailable -ReplicaId $rrId -Region $rrReg)) { return $false }
        } else {
            Write-Host "  Read Replica '$rrId' is not ready yet (current status: '$liveStatus')." -ForegroundColor Yellow
            $waitAns = "$(Read-Host "  [W] Wait until 'available' and run automatically, or [Enter] return to menu")".Trim().ToUpper()
            if ($waitAns -ne 'W') { return $false }
            if (-not (Wait-BGReadReplicaAvailable -ReplicaId $rrId -Region $rrReg)) { return $false }
        }
    } else {
        Write-Host "  Status : available [READY]" -ForegroundColor Green
    }

    if ($modArgs.Count -gt 0) {
        Show-RdsPlannedCommand -Arguments $modArgs -Label 'Apply Read Replica config'
    }
    foreach ($rCmd in $roleArgSets) {
        Show-RdsPlannedCommand -Arguments $rCmd.Args -Label 'Attach IAM role to Read Replica'
    }
    if (-not (Confirm-CriticalAction -Action 'MODIFY' -Resources @($rrId))) {
        Write-Host "Cancelled. Command remains saved." -ForegroundColor Yellow
        return $false
    }

    $remainingRoles = New-Object System.Collections.Generic.List[object]
    $modSucceeded = ($modArgs.Count -eq 0)
    try {
        if ($modArgs.Count -gt 0) {
            Write-Host "Applying saved configuration to '$rrId'..." -ForegroundColor Green
            Invoke-AwsJson -Arguments $modArgs | Out-Null
            $modSucceeded = $true
        }
        for ($ri = 0; $ri -lt $roleArgSets.Count; $ri++) {
            $rCmd = $roleArgSets[$ri]
            try {
                Write-Host "Attaching saved IAM role to '$rrId'..." -ForegroundColor Green
                Invoke-AwsJson -Arguments $rCmd.Args | Out-Null
            } catch {
                for ($rj = $ri; $rj -lt $roleArgSets.Count; $rj++) { $remainingRoles.Add($roleArgSets[$rj]) }
                throw
            }
        }
    } catch {
        if (-not $global:DryRun -and $modSucceeded -and $remainingRoles.Count -gt 0) {
            if ($Record.PSObject.Properties['PostModifyArgs']) { $Record.PostModifyArgs = @() }
            if ($Record.PSObject.Properties['PostRoleArgs']) { $Record.PostRoleArgs = @($remainingRoles.ToArray()) }
            else { $Record | Add-Member -NotePropertyName 'PostRoleArgs' -NotePropertyValue @($remainingRoles.ToArray()) -Force }
            if ($Record.StatePath) { Save-BGReadReplicaRecord -Record $Record -Path $Record.StatePath | Out-Null }
        }
        Write-Log "Failed applying post-create config to '$rrId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Command remains saved - retry once '$rrId' is ready." -ForegroundColor Yellow
        return $false
    }

    if ($global:DryRun) {
        Write-Host "[DRY-RUN] Post-create modify was not executed." -ForegroundColor Magenta
        return $true
    }

    Clear-InstanceCache
    $Record.Status = 'COMPLETED'
    $Record.PostModifyPending = $false
    if ($Record.PSObject.Properties['PostModifyArgs']) { $Record.PostModifyArgs = @() }
    if ($Record.PSObject.Properties['PostRoleArgs']) { $Record.PostRoleArgs = @() }
    $doneUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    if ($Record.PSObject.Properties['PostModifyCompletedAtUtc']) { $Record.PostModifyCompletedAtUtc = $doneUtc }
    else { $Record | Add-Member -NotePropertyName 'PostModifyCompletedAtUtc' -NotePropertyValue $doneUtc -Force }
    if ($Record.StatePath) { Save-BGReadReplicaRecord -Record $Record -Path $Record.StatePath | Out-Null }
    $script:HeaderNotifyCache = $null

    Write-Log "Read Replica '$rrId' post-create configuration applied successfully." -ForegroundColor Green
    return $true
}

function global:Invoke-BGReadReplicaPromptAfterCleanup {
    <#
    .DESCRIPTION
    Called after BG deployment + old Blue cleanup succeeds. Checks for saved DELETED_PRE_BG Read Replica
    records matching the primary (or BGDeploymentId) and offers to recreate them immediately.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PrimaryId,
        [string]$BGDeploymentId
    )
    $pending = @(Get-BGReadReplicaRecords -ProfileName $global:AWSProfile -SourceId $PrimaryId -BGDeploymentId $BGDeploymentId -Statuses @('DELETED_PRE_BG'))
    if ($pending.Count -eq 0) { return }

    $names = (@($pending | ForEach-Object { [string]$_.ReplicaId }) -join ', ')
    Write-Host ""
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "  SAVED READ REPLICA(S) READY TO RECREATE" -ForegroundColor Yellow
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Primary '$PrimaryId' had $($pending.Count) Read Replica(s) deleted before Blue/Green: $names" -ForegroundColor White
    $ans = "$(Read-Host "Recreate saved Read Replica(s) now with saved configuration? [Y/n]")".Trim()
    if ($ans -match '^(?i)(n|no)$') {
        Write-Host "Deferred. You can recreate them later via 'Recreate Saved Read Replica' in the RDS menu." -ForegroundColor Yellow
        return
    }
    foreach ($rec in $pending) {
        Invoke-BGReadReplicaRecreate -Record $rec | Out-Null
    }
}

function global:Invoke-BGReadReplicaRecreate-Interactive {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $records = @(Get-BGReadReplicaRecords -ProfileName $global:AWSProfile)
        if ($records.Count -eq 0) {
            Show-Header
            Write-Host "No saved Read Replica configuration backups found for profile '$($global:AWSProfile)'." -ForegroundColor Yellow
            Write-Host "Backups are created automatically when creating a Blue/Green deployment on an instance with Read Replicas." -ForegroundColor DarkGray
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }

        $opts = @()
        foreach ($rec in $records) {
            $recPendingMod = @(Get-BGReadReplicaPendingModifyArgs -Record $rec -ProfileName $global:AWSProfile)
            $recPendingRoles = @(Get-BGReadReplicaPendingRoleArgs -Record $rec -ProfileName $global:AWSProfile)
            $tag = if ($recPendingMod.Count -gt 0 -or $recPendingRoles.Count -gt 0) {
                '[AWAITING CONFIG]'
            } else {
                switch ([string]$rec.Status) {
                    'DELETED_PRE_BG'       { '[PENDING RECREATE]' }
                    'AWAITING_POST_MODIFY' { '[AWAITING CONFIG]' }
                    'BACKED_UP'            { '[BACKED UP]' }
                    'COMPLETED'            { '[COMPLETED]' }
                    'DISMISSED'            { '[DISMISSED]' }
                    default                { "[$($rec.Status)]" }
                }
            }
            $vpcTag = if ($rec.IsCrossRegion) { "cross-region $($rec.ReplicaRegion)" } elseif ($rec.SameVpc) { "same VPC" } else { "diff VPC" }
            $opts += ("{0,-18} {1} (primary: {2}, {3}, saved {4})" -f $tag, $rec.ReplicaId, $rec.PrimaryId, $vpcTag, $rec.SavedAtUtc)
        }
        $opts += "Back to RDS Menu"

        $r = Resolve-MenuResult -Result (Show-Menu -Title "Saved Read Replicas (Profile: $($global:AWSProfile))" -Options $opts) -Count $opts.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }

        $sel = $records[$r.Index]
        $selStatePath = [string]$sel.StatePath
        while ($true) {
            if ($global:RestartSessionSelection) { return }
            if ($selStatePath -and (Test-Path -LiteralPath $selStatePath)) {
                try {
                    $reloadedSel = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($selStatePath, [System.Text.Encoding]::UTF8))
                    if ($reloadedSel) {
                        if ($reloadedSel.PSObject.Properties['StatePath']) { $reloadedSel.StatePath = $selStatePath }
                        else { $reloadedSel | Add-Member -NotePropertyName 'StatePath' -NotePropertyValue $selStatePath -Force }
                        $sel = $reloadedSel
                    }
                } catch { Write-RdsIgnored $_ }
            }

            $pendingMod = @(Get-BGReadReplicaPendingModifyArgs -Record $sel -ProfileName $global:AWSProfile)
            $pendingRoles = @(Get-BGReadReplicaPendingRoleArgs -Record $sel -ProfileName $global:AWSProfile)
            $hasAwait = ($pendingMod.Count -gt 0 -or $pendingRoles.Count -gt 0)
            $selReg = if ($sel.ReplicaRegion) { [string]$sel.ReplicaRegion } elseif ($sel.PrimaryRegion) { [string]$sel.PrimaryRegion } else { try { Get-EffectiveRegion } catch { [string]$global:AWSRegion } }
            $liveSt = Get-BGReadReplicaLiveStatus -ReplicaId ([string]$sel.ReplicaId) -Region $selReg

            $actions = New-Object System.Collections.Generic.List[object]
            if ($hasAwait) {
                $readyBadge = if ($liveSt -eq 'available') { '[READY]' } else { "[not ready: $liveSt]" }
                $actions.Add([PSCustomObject]@{ Key = 'apply'; Label = "Run awaiting commands to complete full config $readyBadge" })
            }
            $recreateBadge = if ($liveSt -eq 'not found') { '[READY to recreate]' } elseif ($liveSt -eq 'unknown') { '[status: unknown]' } else { "[already exists: $liveSt]" }
            $actions.Add([PSCustomObject]@{ Key = 'recreate'; Label = "Recreate Read Replica '$($sel.ReplicaId)' on primary '$($sel.PrimaryId)' $recreateBadge" })
            $actions.Add([PSCustomObject]@{ Key = 'show';     Label = "Show saved configuration & client report paths" })
            $actions.Add([PSCustomObject]@{ Key = 'dismiss';  Label = "Mark as DISMISSED (hide from RR PENDING reminder)" })
            $actions.Add([PSCustomObject]@{ Key = 'remove';   Label = "Remove saved entry from list (keeps client reports)" })
            $actions.Add([PSCustomObject]@{ Key = 'back';     Label = "Back" })

            $actOpts = @($actions | ForEach-Object { $_.Label })
            $titleTag = if ($hasAwait) { 'AWAITING CONFIG' } else { [string]$sel.Status }
            $ar = Resolve-MenuResult -Result (Show-Menu -Title "Read Replica '$($sel.ReplicaId)' [$titleTag] (F5 = refresh status)" -Options $actOpts) -Count $actOpts.Count -ExcludeLast 1
            if ($ar.Action -eq 'Refresh') { continue }
            if ($ar.Action -ne 'Selected') { break }

            $chosenKey = [string]$actions[$ar.Index].Key
            switch ($chosenKey) {
                'apply' {
                    Invoke-BGReadReplicaApplyPostModify -Record $sel | Out-Null
                    Read-Host "Press Enter to continue..." | Out-Null
                }
                'recreate' {
                    Invoke-BGReadReplicaRecreate -Record $sel | Out-Null
                    Read-Host "Press Enter to continue..." | Out-Null
                }
                'show' {
                    Show-Header
                    Write-Host "=== SAVED READ REPLICA CONFIG: $($sel.ReplicaId) ===" -ForegroundColor Cyan
                    Write-Host "Status           : $titleTag (AWS live: $liveSt)" -ForegroundColor Yellow
                    Write-Host "Primary          : $($sel.PrimaryId) ($($sel.PrimaryEngine) $($sel.PrimaryEngineVersion), VPC $($sel.PrimaryVpcId))" -ForegroundColor White
                    Write-Host "Replica VPC/Subn : $($sel.ReplicaVpcId) / $($sel.Config.DBSubnetGroupName)" -ForegroundColor White
                    Write-Host "Class / MultiAZ  : $($sel.Config.DBInstanceClass) / MultiAZ=$($sel.Config.MultiAZ) / AZ=$($sel.Config.AvailabilityZone)" -ForegroundColor White
                    Write-Host "Security Groups  : $((@($sel.Config.VpcSecurityGroupIds) -join ', '))" -ForegroundColor White
                    Write-Host "Parameter Group  : $($sel.Config.DBParameterGroupName)" -ForegroundColor White
                    Write-Host "DeletionProtect  : $($sel.Config.DeletionProtection)" -ForegroundColor White
                    Write-Host "Tags             : $(@($sel.Config.Tags).Count)" -ForegroundColor White
                    if ($pendingMod.Count -gt 0) {
                        Write-Host "Pending Modify   : $(Format-AwsCommand -Arguments $pendingMod)" -ForegroundColor Cyan
                    }
                    foreach ($rCmd in $pendingRoles) {
                        Write-Host "Pending IAM Role : $(Format-AwsCommand -Arguments $rCmd.Args)" -ForegroundColor Cyan
                    }
                    Write-Host "Client Report MD : $($sel.ReportMdPath)" -ForegroundColor Green
                    Write-Host "Client Report HT : $($sel.ReportHtmlPath)" -ForegroundColor Green
                    Write-Host "State JSON       : $($sel.StatePath)" -ForegroundColor DarkGray
                    Read-Host "`nPress Enter to continue..." | Out-Null
                }
                'dismiss' {
                    $sel.Status = 'DISMISSED'
                    $sel.PostModifyPending = $false
                    if ($sel.StatePath) { Save-BGReadReplicaRecord -Record $sel -Path $sel.StatePath | Out-Null }
                    $script:HeaderNotifyCache = $null
                    Write-Host "Marked '$($sel.ReplicaId)' as DISMISSED." -ForegroundColor Green
                    Start-Sleep -Seconds 1
                    break
                }
                'remove' {
                    if (Read-InstOpsYesNo -Prompt "Remove '$($sel.ReplicaId)' from saved list? (client reports in reports\ are kept) [y/N]" -Default $false) {
                        if ($sel.StatePath -and (Test-Path -LiteralPath $sel.StatePath)) {
                            try {
                                Remove-Item -LiteralPath $sel.StatePath -Force
                                $script:HeaderNotifyCache = $null
                                Write-Host "Removed '$($sel.ReplicaId)' from saved list." -ForegroundColor Green
                            } catch {
                                Write-Host "Could not remove state file: $($_.Exception.Message)" -ForegroundColor Red
                            }
                        } else {
                            Write-Host "State file was already removed." -ForegroundColor Yellow
                        }
                        Start-Sleep -Seconds 1
                        break
                    }
                }
            }
            if ($chosenKey -in @('dismiss', 'remove') -and (-not $selStatePath -or -not (Test-Path -LiteralPath $selStatePath) -or [string]$sel.Status -eq 'DISMISSED')) { break }
        }
    }
}
