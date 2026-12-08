function Update-BGTrackerFromResults {
    <#
    .DESCRIPTION
    Applies status results ({BgId; Status; NotFound; Error; Region; Ambiguous}) to the tracker file under
    the lock, re-reading the file inside the lock so an entry another window already notified is skipped.
    Terminal statuses mark the entry Notified and send ONE notification (after the lock is released).
    Returns a summary object.
    #>
    param([object[]]$Results, [int]$LockTimeoutMs = 5000, [switch]$Async)
    $sum = [PSCustomObject]@{
        Applied = $false; Checked = 0; Completed = 0; Failed = 0; Deleted = 0; ErrorCount = 0
        Errors = @(); Notifications = @()
    }
    $res = @($Results | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.BgId) })
    if ($res.Count -eq 0) { $sum.Applied = $true; return $sum }

    if (-not (Enter-BGTrackerLock -TimeoutMs $LockTimeoutMs)) {
        Write-Log "Tracker file locked by another window - status results skipped (next check will retry)." -NoConsole
        return $sum
    }
    $toNotify = @()
    try {
        $r = Read-BGTrackerFile
        if (-not $r.Ok) {
            Write-Log "Tracker file could not be read - status results skipped: $($r.Error)" -NoConsole
            return $sum
        }
        $list = @($r.Items)
        $now = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $changed = $false
        foreach ($x in $res) {
            $item = $null
            foreach ($cand in $list) { if ($null -ne $cand -and [string]$cand.BgId -eq [string]$x.BgId) { $item = $cand; break } }
            if ($null -eq $item -or (ConvertTo-BGTrackerBool $item.Notified)) { continue }
            $changed = $true
            $sum.Checked++
            Set-BGTrackerProperty $item 'LastChecked' $now
            $label = "'$($item.BgName)' ($($item.SourceDB), $($item.BgId))"

            if ($x.Error) {
                $prevError = $null
                if ($item.PSObject.Properties['LastError']) { $prevError = [string]$item.LastError }
                Set-BGTrackerProperty $item 'LastError' ([string]$x.Error)
                $sum.ErrorCount++
                $sum.Errors += [PSCustomObject]@{ BgId = [string]$x.BgId; Profile = [string]$x.Profile; Error = [string]$x.Error }
                # logged once per distinct error (an expired SSO session would otherwise log every interval)
                if ($prevError -ne [string]$x.Error) { Write-Log "[TRACKER] Status check failed for $label : $($x.Error)" -NoConsole }
                continue
            }
            $isUpgrade = ($item.PSObject.Properties['Kind'] -and [string]$item.Kind -eq 'ENGINE_UPGRADE')
            $isReplicaCreate = ($item.PSObject.Properties['Kind'] -and [string]$item.Kind -eq 'READ_REPLICA_CREATE')
            if (ConvertTo-BGTrackerBool $x.NotFound) {
                if (ConvertTo-BGTrackerBool $x.Ambiguous) {
                    $e = "Not found with profile '$($x.Profile)' in the current region; this entry has no recorded region, so it is not marked as deleted."
                    Set-BGTrackerProperty $item 'LastError' $e
                    $sum.ErrorCount++
                    $sum.Errors += [PSCustomObject]@{ BgId = [string]$x.BgId; Profile = [string]$x.Profile; Error = $e }
                    continue
                }
                Set-BGTrackerProperty $item 'Status' 'DELETED'
                Set-BGTrackerProperty $item 'Notified' $true
                Set-BGTrackerProperty $item 'CompletedAt' $now
                Set-BGTrackerProperty $item 'LastError' $null
                Set-BGTrackerProperty $item 'LastDetail' $null
                $sum.Deleted++
                if ($isUpgrade) {
                    Write-Log "[TRACKER] Engine upgrade target $label no longer exists - marked DELETED." -NoConsole
                } elseif ($isReplicaCreate) {
                    Write-Log "[TRACKER] Read Replica $label no longer exists - marked DELETED." -NoConsole
                } else {
                    Write-Log "[TRACKER] Deployment $label no longer exists - marked DELETED." -NoConsole
                }
                continue
            }

            Set-BGTrackerProperty $item 'LastError' $null
            $detailText = if ($x.PSObject.Properties['Detail'] -and $x.Detail) { [string]$x.Detail } else { $null }
            Set-BGTrackerProperty $item 'LastDetail' $detailText
            if ($x.Region -and -not ($item.PSObject.Properties['Region'] -and $item.Region)) { Set-BGTrackerProperty $item 'Region' ([string]$x.Region) }
            $st = [string]$x.Status
            if ($isUpgrade) {
                $failDetail = if ($detailText) { $detailText } else { $st }
                if ($st -eq 'AVAILABLE_OLD_VERSION') {
                    $stale = 1 + (ConvertTo-BGTrackerInt $(if ($item.PSObject.Properties['StaleChecks']) { $item.StaleChecks } else { 0 }) 0)
                    $seenActive = ($item.PSObject.Properties['SeenActive'] -and (ConvertTo-BGTrackerBool $item.SeenActive))
                    Set-BGTrackerProperty $item 'StaleChecks' $stale
                    if (($seenActive -and $stale -ge 2) -or ($stale -ge 3)) {
                        $st = 'FAILED'
                        $failDetail = "$failDetail. Check AWS RDS Events."
                    } else {
                        $st = 'PENDING_UPGRADE'
                    }
                } else {
                    Set-BGTrackerProperty $item 'StaleChecks' 0
                    if ($st -in @('UPGRADING', 'MODIFYING', 'REBOOTING', 'BACKING-UP', 'MIGRATING', 'CONFIGURING-ENHANCED-MONITORING', 'CONFIGURING-IAM-DATABASE-AUTH', 'CONFIGURING-LOG-EXPORTS')) {
                        Set-BGTrackerProperty $item 'SeenActive' $true
                    }
                }
                if ($st) { Set-BGTrackerProperty $item 'Status' $st }
                if ($st -in $script:BGTrackerSuccessStatuses) {
                    Set-BGTrackerProperty $item 'Notified' $true
                    Set-BGTrackerProperty $item 'CompletedAt' $now
                    Set-BGTrackerProperty $item 'LastDetail' $null
                    $sum.Completed++
                    $resLabel = if ($item.PSObject.Properties['ResourceType'] -and [string]$item.ResourceType -eq 'cluster') { 'Cluster' } else { 'Instance' }
                    $verPart = if ($item.PSObject.Properties['FromVersion'] -and $item.FromVersion) { " ($($item.FromVersion) -> $($item.TargetVersion))" } elseif ($item.TargetVersion) { " to $($item.TargetVersion)" } else { '' }
                    $wasStopped = ($item.PSObject.Properties['WasStopped'] -and (ConvertTo-BGTrackerBool $item.WasStopped))
                    $stopHint = if ($wasStopped) { ' Previously STOPPED - confirm stop in menu.' } else { '' }
                    if ($wasStopped -and [string]$item.Profile -eq [string]$global:AWSProfile) {
                        $global:BGUpgradeStopPromptPending = $true
                    }
                    $msg = "$resLabel '$($item.SourceDB)' engine upgrade completed$verPart and is available.$stopHint"
                    Write-Log "[NOTIFICATION] $msg" -NoConsole
                    $toNotify += [PSCustomObject]@{ BgId = [string]$item.BgId; Title = 'RDS Engine Upgrade Completed'; Message = $msg; Status = $st }
                } elseif ($st -in $script:BGTrackerErrorStatuses) {
                    Set-BGTrackerProperty $item 'Notified' $true
                    Set-BGTrackerProperty $item 'CompletedAt' $now
                    $sum.Failed++
                    $msg = "Engine upgrade of '$($item.SourceDB)' failed: $failDetail"
                    Write-Log "[NOTIFICATION] $msg" -NoConsole
                    $toNotify += [PSCustomObject]@{ BgId = [string]$item.BgId; Title = 'RDS Engine Upgrade Failed'; Message = $msg; Status = $st }
                }
            } elseif ($isReplicaCreate) {
                if ($st) { Set-BGTrackerProperty $item 'Status' $st }
                if ($st -in $script:BGTrackerSuccessStatuses) {
                    Set-BGTrackerProperty $item 'Notified' $true
                    Set-BGTrackerProperty $item 'CompletedAt' $now
                    Set-BGTrackerProperty $item 'LastDetail' $null
                    $sum.Completed++
                    $primPart = if ($item.PSObject.Properties['PrimaryDB'] -and $item.PrimaryDB) { " (of '$($item.PrimaryDB)')" } else { '' }
                    $msg = "Read Replica '$($item.SourceDB)'$primPart is now available."
                    Write-Log "[NOTIFICATION] $msg" -NoConsole
                    $toNotify += [PSCustomObject]@{ BgId = [string]$item.BgId; Title = 'RDS Read Replica Ready'; Message = $msg; Status = $st }
                } elseif ($st -in $script:BGTrackerErrorStatuses) {
                    Set-BGTrackerProperty $item 'Notified' $true
                    Set-BGTrackerProperty $item 'CompletedAt' $now
                    $sum.Failed++
                    $failDetail = if ($detailText) { $detailText } else { $st }
                    $msg = "Read Replica '$($item.SourceDB)' creation failed: $failDetail"
                    Write-Log "[NOTIFICATION] $msg" -NoConsole
                    $toNotify += [PSCustomObject]@{ BgId = [string]$item.BgId; Title = 'RDS Read Replica Failed'; Message = $msg; Status = $st }
                }
            } else {
                if ($st) { Set-BGTrackerProperty $item 'Status' $st }
                if ($st -in $script:BGTrackerSuccessStatuses) {
                    Set-BGTrackerProperty $item 'Notified' $true
                    Set-BGTrackerProperty $item 'CompletedAt' $now
                    $sum.Completed++
                    $msg = "Deployment $label is $st and ready for switchover."
                    if ($st -eq 'SWITCHOVER_COMPLETED') { $msg = "Deployment $label switchover completed." }
                    Write-Log "[NOTIFICATION] $msg" -NoConsole
                    $toNotify += [PSCustomObject]@{ BgId = [string]$item.BgId; Title = 'RDS Blue/Green ready'; Message = $msg; Status = $st }
                } elseif ($st -in $script:BGTrackerErrorStatuses) {
                    Set-BGTrackerProperty $item 'Notified' $true
                    Set-BGTrackerProperty $item 'CompletedAt' $now
                    $sum.Failed++
                    $msg = "Deployment $label failed: $st"
                    Write-Log "[NOTIFICATION] $msg" -NoConsole
                    $toNotify += [PSCustomObject]@{ BgId = [string]$item.BgId; Title = 'RDS Blue/Green error'; Message = $msg; Status = $st }
                }
            }
        }
        if ($changed) {
            try { Write-BGTrackerFile -Items $list }
            catch { Write-Log "Failed to save tracked deployments: $_" -NoConsole }
        }
        $sum.Applied = $true
    } catch {
        try { Write-Log "Applying tracker results failed: $_" -NoConsole } catch { Write-RdsIgnored $_ }
    } finally {
        Exit-BGTrackerLock
    }

    foreach ($n in $toNotify) {
        # In-session guard as well: if the file could not be written, do not notify twice in this window.
        if ($script:BGNotifiedIds.ContainsKey($n.BgId + '|' + $n.Status)) { continue }
        $script:BGNotifiedIds[$n.BgId + '|' + $n.Status] = $true
        $sum.Notifications += $n
        try { Send-BGNotification -Title $n.Title -Message $n.Message -Status $n.Status -Async:$Async } catch { Write-RdsIgnored $_ }
    }
    $script:BGTrackerLastSummary = $sum
    return $sum
}

function Receive-BGWatcherJob {
    # Harvests the finished watcher job, removes it and applies its results. Returns the summary.
    param([int]$LockTimeoutMs = 5000, [switch]$Async)
    $job = $script:BGWatcherJob
    $script:BGWatcherJob = $null
    $script:BGWatcherJobStarted = $null
    if (-not $job) { return $null }
    $results = @()
    try { $results = @(Receive-Job -Job $job -ErrorAction SilentlyContinue) } catch { Write-RdsIgnored $_ }
    $state = [string]$job.State
    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
    if ($state -eq 'Failed') {
        $reason = ''
        try { $reason = [string]$job.JobStateInfo.Reason } catch { Write-RdsIgnored $_ }
        Write-Log "[TRACKER] Background status check failed: $reason" -NoConsole
    }
    # PS-8: a failed/empty job means the watcher is blind immediately; consecutive all-error ticks (e.g. expired SSO / network) trigger blind after 2 ticks
    $allErrored = (@($results).Count -gt 0 -and @($results | Where-Object { $null -ne $_ -and -not $_.Error }).Count -eq 0)
    $hardBlind = ($state -eq 'Failed' -or @($results).Count -eq 0)
    if ($allErrored) {
        $script:BGWatcherErrorStreak = 1 + [int]$script:BGWatcherErrorStreak
    } elseif (-not $hardBlind) {
        $script:BGWatcherErrorStreak = 0
    }
    if ($hardBlind -or ($allErrored -and [int]$script:BGWatcherErrorStreak -ge 2)) {
        if (-not $script:BGWatcherBlindSince) {
            $script:BGWatcherBlindSince = Get-Date
            try { Send-BGNotification -Title 'Blue/Green watcher is blind' -Message "No deployment status since $($script:BGWatcherBlindSince.ToString('HH:mm')) - log in again" -Status 'FAILED' -Async:$Async } catch { Write-RdsIgnored $_ }
        }
    } elseif (-not $allErrored -and $script:BGWatcherBlindSince) {
        Write-Log "[TRACKER] Watcher sees the deployments again (blind since $($script:BGWatcherBlindSince.ToString('HH:mm')))." -NoConsole
        $script:BGWatcherBlindSince = $null
    }
    return (Update-BGTrackerFromResults -Results $results -LockTimeoutMs $LockTimeoutMs -Async:$Async)
}

function Stop-BGWatcherJobNoWait {
    # Abandons a hung job without blocking; it is removed by a later tick once it has finished.
    if ($script:BGWatcherJob) {
        $j = $script:BGWatcherJob
        try {
            if ($j -is [System.Management.Automation.Job2]) { $j.StopJobAsync() }
            else { Stop-Job -Job $j -ErrorAction SilentlyContinue }
        } catch { Write-RdsIgnored $_ }
        $script:BGWatcherAbandonedJobs.Add($j)
    }
    $script:BGWatcherJob = $null
    $script:BGWatcherJobStarted = $null
}

function global:Get-BGWatcherStatus {
    # Read-only view of the watcher state (for menus and tests).
    $job = $script:BGWatcherJob
    $state = $null
    if ($job) { $state = [string]$job.State }
    return [PSCustomObject]@{
        Job             = $job
        JobState        = $state
        IntervalSeconds = (Get-BGWatcherIntervalSeconds)
        LastCheck       = $global:LastBGWatcherCheck
        LastSummary     = $script:BGTrackerLastSummary
    }
}

function global:Reset-BGWatcherState {
    # Drops the running check (without waiting) and the cached interval. Used after profile changes and by tests.
    Stop-BGWatcherJobNoWait
    $script:BGWatcherIntervalSeconds = $null
    $script:BGTrackerLastSummary = $null
    $script:BGWatcherBlindSince = $null
    $script:BGWatcherErrorStreak = 0
    $script:BGNotifiedIds = @{}
    $script:BGStopDeferredIds = @{}
    $global:BGUpgradeStopPromptPending = $false
}

function global:Add-TrackedReadReplicaCreate {
    param(
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$SourceDB = '',
        [Alias('Profile')][string]$ProfileName,
        [string]$Region
    )
    if ([string]::IsNullOrWhiteSpace($ReplicaId)) { return }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = $global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        try { $Region = Get-EffectiveRegion } catch { $Region = $global:AWSRegion }
    }
    if (-not (Enter-BGTrackerLock -TimeoutMs 5000)) {
        Write-Log "Could not register Read Replica for tracking: tracker file is locked by another window." -ForegroundColor Yellow
        return
    }
    try {
        $r = Read-BGTrackerFile
        if (-not $r.Ok) {
            Write-Log "Could not register Read Replica for tracking: $($r.Error)" -ForegroundColor Yellow
            return
        }
        $list = @($r.Items)
        $existing = @($list | Where-Object {
            $_ -and $_.PSObject.Properties['Kind'] -and [string]$_.Kind -eq 'READ_REPLICA_CREATE' -and
            -not (ConvertTo-BGTrackerBool $_.Notified) -and
            [string]$_.SourceDB -eq $ReplicaId -and
            [string]$_.Profile -eq $ProfileName
        })
        if ($existing.Count -gt 0) { return $list }

        $baseId = "rr:$ReplicaId`:$(Get-Date -Format 'yyyyMMddHHmmss')"
        $bgId = $baseId
        $suffix = 1
        while (@($list | Where-Object { $_ -and [string]$_.BgId -eq $bgId }).Count -gt 0) {
            $suffix++
            $bgId = "$baseId-$suffix"
        }

        $newItem = [PSCustomObject]@{
            BgId          = $bgId
            Kind          = 'READ_REPLICA_CREATE'
            ResourceType  = 'instance'
            BgName        = "[Read Replica] $ReplicaId"
            SourceDB      = $ReplicaId
            PrimaryDB     = $SourceDB
            Profile       = $ProfileName
            Region        = $Region
            TargetVersion = 'Read Replica'
            CreatedAt     = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            Status        = "CREATING"
            Notified      = $false
            CompletedAt   = $null
            LastChecked   = $null
            LastError     = $null
            LastDetail    = $null
        }
        $list += $newItem
        Write-BGTrackerFile -Items $list
        Write-Log "Tracked Read Replica creation registered: $ReplicaId ($bgId)" -NoConsole
        return $list
    } catch {
        Write-Log "Could not register Read Replica for tracking: $_" -ForegroundColor Yellow
    } finally {
        Exit-BGTrackerLock
    }
}

function global:Get-PendingUpgradeStopItems {
    # Returns completed ENGINE_UPGRADE tracker items that were STOPPED before upgrade and not yet answered.
    param([string]$ProfileName = $global:AWSProfile)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return @() }
    $r = Read-BGTrackerFile
    if (-not $r.Ok) { return @() }
    $out = @()
    foreach ($it in @($r.Items)) {
        if ($null -eq $it) { continue }
        if (-not ($it.PSObject.Properties['Kind'] -and [string]$it.Kind -eq 'ENGINE_UPGRADE')) { continue }
        if ([string]$it.Status -ne 'UPGRADE_COMPLETED') { continue }
        if ([string]$it.Profile -ne $ProfileName) { continue }
        if (-not ($it.PSObject.Properties['WasStopped'] -and (ConvertTo-BGTrackerBool $it.WasStopped))) { continue }
        if ($it.PSObject.Properties['StopPrompted'] -and (ConvertTo-BGTrackerBool $it.StopPrompted)) { continue }
        if ($script:BGStopDeferredIds -and $script:BGStopDeferredIds.ContainsKey([string]$it.BgId)) { continue }
        $out += $it
    }
    return $out
}

function Set-TrackedUpgradeStopPrompted {
    param([string]$BgId, [bool]$Prompted = $true)
    if ([string]::IsNullOrWhiteSpace($BgId)) { return }
    if (-not (Enter-BGTrackerLock -TimeoutMs 5000)) { return }
    try {
        $r = Read-BGTrackerFile
        if (-not $r.Ok) { return }
        $list = @($r.Items)
        $changed = $false
        foreach ($it in $list) {
            if ($null -ne $it -and [string]$it.BgId -eq $BgId) {
                Set-BGTrackerProperty $it 'StopPrompted' $Prompted
                $changed = $true
                break
            }
        }
        if ($changed) { Write-BGTrackerFile -Items $list }
    } catch {
        Write-Log "Could not update StopPrompted for '$BgId': $_" -NoConsole
    } finally {
        Exit-BGTrackerLock
    }
}

function global:Invoke-PendingUpgradeStopPrompts {
    <#
    .DESCRIPTION
    Prompts to stop any RDS instance/cluster that was STOPPED before an engine upgrade and has now
    completed upgrading on the current AWS profile. Marks StopPrompted once answered.
    #>
    $global:BGUpgradeStopPromptPending = $false
    $pending = @(Get-PendingUpgradeStopItems -ProfileName $global:AWSProfile)
    if ($pending.Count -eq 0) { return }
    if (-not $script:BGStopDeferredIds) { $script:BGStopDeferredIds = @{} }
    if (-not (Assert-WritableProfile 'Stop upgraded instance')) {
        foreach ($p in $pending) { $script:BGStopDeferredIds[[string]$p.BgId] = $true }
        return
    }

    foreach ($item in $pending) {
        $isCluster = ($item.PSObject.Properties['ResourceType'] -and [string]$item.ResourceType -eq 'cluster')
        $resLabel = if ($isCluster) { 'Cluster' } else { 'Instance' }
        $srcId = [string]$item.SourceDB
        $verPart = if ($item.PSObject.Properties['FromVersion'] -and $item.FromVersion) { "$($item.FromVersion) -> $($item.TargetVersion)" } else { [string]$item.TargetVersion }

        Show-Header
        Write-Host "=== ENGINE UPGRADE COMPLETED (PREVIOUSLY STOPPED) ===" -ForegroundColor Cyan
        Write-Host "$resLabel '$srcId' ($verPart) has finished upgrading and is now 'available'." -ForegroundColor Green
        Write-Host "This $($resLabel.ToLowerInvariant()) was STOPPED before the upgrade started." -ForegroundColor Yellow
        Write-Host "NOTE: AWS automatically STARTS a stopped instance/cluster again after 7 days." -ForegroundColor DarkGray
        Write-Host ""
        $ans = "$(Read-Host "Stop $resLabel '$srcId' now? [Y/n]")".Trim()
        if ($ans -match '^(?i)(n|no)$') {
            Set-TrackedUpgradeStopPrompted -BgId ([string]$item.BgId) -Prompted $true
            Write-Host "Leaving '$srcId' running." -ForegroundColor Gray
            Read-Host "Press Enter to continue..." | Out-Null
            continue
        }

        $stopArgs = if ($isCluster) {
            @('rds', 'stop-db-cluster', '--db-cluster-identifier', $srcId, '--profile', $global:AWSProfile)
        } else {
            @('rds', 'stop-db-instance', '--db-instance-identifier', $srcId, '--profile', $global:AWSProfile)
        }
        if ($item.PSObject.Properties['Region'] -and $item.Region) { $stopArgs += @('--region', [string]$item.Region) }
        try {
            Write-Host "Stopping $resLabel '$srcId'..." -ForegroundColor Yellow
            Invoke-AWS-WithRetry -Arguments $stopArgs | Out-Null
            Clear-InstanceCache
            if ($global:DryRun) {
                Write-Host "[DRY-RUN] Stop was not executed." -ForegroundColor Magenta
            } else {
                Write-Host "Stop initiated for '$srcId'." -ForegroundColor Green
            }
            Set-TrackedUpgradeStopPrompted -BgId ([string]$item.BgId) -Prompted $true
        } catch {
            Write-Host "Failed to stop '$srcId' ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
            $keep = "$(Read-Host "Remind again later to stop '$srcId'? [Y/n]")".Trim()
            if ($keep -match '^(?i)(n|no)$') {
                Set-TrackedUpgradeStopPrompted -BgId ([string]$item.BgId) -Prompted $true
            } else {
                $script:BGStopDeferredIds[[string]$item.BgId] = $true
            }
        }
        Read-Host "Press Enter to continue..." | Out-Null
    }
}

function global:Check-TrackedBGDeployments {
    <#
    .DESCRIPTION
    Manual (synchronous) refresh of all pending tracked deployments. Uses the same background job and
    result handling as the watcher, waiting for it (max -TimeoutSeconds). -PassThru returns the summary.
    #>
    param([switch]$Silent, [int]$TimeoutSeconds = 120, [switch]$PassThru, [switch]$NoLoginPrompt)

    try { Cleanup-TrackedBGDeployments -Quiet } catch { Write-RdsIgnored $_ }

    # A watcher check already running: wait for it and apply it first (no double query).
    if ($script:BGWatcherJob) {
        try { Wait-Job -Job $script:BGWatcherJob -Timeout $TimeoutSeconds | Out-Null } catch { Write-RdsIgnored $_ }
        if ($script:BGWatcherJob -and [string]$script:BGWatcherJob.State -notin @('NotStarted', 'Running', 'Stopping')) {
            [void](Receive-BGWatcherJob -LockTimeoutMs 5000)
        } else {
            Stop-BGWatcherJobNoWait
        }
    }

    $sum = $null
    $job = $null
    try { $job = Start-BGWatcherCheckJob } catch {
        if (-not $Silent) { Write-Host "Could not start the status check: $($_.Exception.Message)" -ForegroundColor Red }
        return
    }
    $global:LastBGWatcherCheck = Get-Date
    if (-not $job) {
        if (-not $Silent) { Write-Host "No pending tracked deployments to check." -ForegroundColor DarkGray }
        if ($PassThru) { return $null }
        return
    }
    try { Wait-Job -Job $job -Timeout $TimeoutSeconds | Out-Null } catch { Write-RdsIgnored $_ }
    if ([string]$job.State -in @('NotStarted', 'Running', 'Stopping')) {
        Stop-BGWatcherJobNoWait
        if (-not $Silent) { Write-Host "Status check did not finish within $TimeoutSeconds s - it will be retried automatically." -ForegroundColor Yellow }
        if ($PassThru) { return $null }
        return
    }
    $sum = Receive-BGWatcherJob -LockTimeoutMs 5000

    if (-not $Silent -and $sum) {
        if (-not $sum.Applied) {
            Write-Host "Results could not be saved (tracker file busy or unreadable) - try again." -ForegroundColor Yellow
        } else {
            $color = 'Green'
            if ($sum.ErrorCount -gt 0) { $color = 'Yellow' }
            Write-Host ("Checked {0}: {1} ready, {2} failed, {3} deleted, {4} error(s)." -f $sum.Checked, $sum.Completed, $sum.Failed, $sum.Deleted, $sum.ErrorCount) -ForegroundColor $color
            foreach ($e in @($sum.Errors)) { Write-Host "  $($e.BgId) [$($e.Profile)]: $($e.Error)" -ForegroundColor DarkYellow }
        }
        if (-not $NoLoginPrompt) {
            $authProfiles = @($sum.Errors | Where-Object { $_.Profile -and (Get-AwsErrorInfo -Text $_.Error).Kind -eq 'Auth' } | ForEach-Object { $_.Profile } | Select-Object -Unique)
            $loggedIn = $false
            foreach ($p in $authProfiles) {
                $ans = if ($Global:Config.SsoAutomation) { 'y' } else { Read-Host "SSO session for profile '$p' has expired. Run 'aws sso login' now? (y/N)" }
                if ($ans -match '^[yYtT]') {
                    $loginProfile = $p
                    try { $loginProfile = Resolve-SSOLoginProfile -ProfileName $p } catch { Write-RdsIgnored $_ }
                    if (Invoke-SSOLogin -ProfileName $loginProfile) { $loggedIn = $true }
                }
            }
            if ($loggedIn) {
                Write-Host "Re-checking..." -ForegroundColor DarkGray
                return (Check-TrackedBGDeployments -TimeoutSeconds $TimeoutSeconds -PassThru:$PassThru -NoLoginPrompt)
            }
        }
    }
    if ($PassThru) { return $sum }
}

function global:Invoke-BGWatcherTick {
    <#
    .DESCRIPTION
    Called from idle loops (menus) every ~50 ms. MUST return immediately: it harvests a finished
    background check, and starts a new one only when CheckIntervalSeconds (min 15) has elapsed.
    Never writes to the console (file log only); the toast/sound is the notification.
    #>
    if (-not $global:EnableBGWatcher) { return }
    try {
        Clear-BGNotificationSoundJobs
        $job = $script:BGWatcherJob
        if ($job) {
            $state = [string]$job.State
            if ($state -notin @('NotStarted', 'Running', 'Stopping')) {
                [void](Receive-BGWatcherJob -LockTimeoutMs 750 -Async)
            } elseif ($script:BGWatcherJobStarted -and ((Get-Date) - $script:BGWatcherJobStarted).TotalSeconds -gt $script:BGWatcherJobTimeoutSeconds) {
                Write-Log "[TRACKER] Background status check timed out - abandoned." -NoConsole
                Stop-BGWatcherJobNoWait
            }
            return
        }
        if (-not $global:LastBGWatcherCheck) { $global:LastBGWatcherCheck = Get-Date; return }
        if (((Get-Date) - $global:LastBGWatcherCheck).TotalSeconds -lt (Get-BGWatcherIntervalSeconds)) { return }
        $global:LastBGWatcherCheck = Get-Date
        try { Cleanup-TrackedBGDeployments -Quiet } catch { Write-RdsIgnored $_ }
        [void](Start-BGWatcherCheckJob)
    } catch {
        try { Write-Log "[TRACKER] Watcher tick failed: $($_.Exception.Message)" -NoConsole } catch { Write-RdsIgnored $_ }
    }
}

# --- INTERACTIVE ---

function global:Add-ExistingBGDeployments-Interactive {
    while ($true) {
        Show-Header
        Write-Host "Fetching Blue/Green Deployments from AWS (Profile: $global:AWSProfile)..." -ForegroundColor Cyan
        $awsBgs = @()
        try {
            $awsBgs = @(Get-BlueGreenDeployments -Force -ThrowOnError | Where-Object { $null -ne $_ })
        } catch {
            Write-Host "`nCould not list Blue/Green deployments ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "`nPress Enter to return..." | Out-Null
            return
        }

        if ($awsBgs.Count -eq 0) {
            Write-Host "`nNo Blue/Green deployments found in AWS account/profile: $global:AWSProfile" -ForegroundColor Yellow
            Read-Host "`nPress Enter to return..." | Out-Null
            return
        }

        $r0 = Read-BGTrackerFile
        $trackedIds = @(@($r0.Items) | ForEach-Object { [string]$_.BgId })
        $sessionRegion = $null
        try { $sessionRegion = Get-EffectiveRegion } catch { $sessionRegion = $global:AWSRegion }

        $options = @()
        $bgMapping = @()
        foreach ($bg in $awsBgs) {
            $bgId = [string]$bg.BlueGreenDeploymentIdentifier
            $bgName = [string]$bg.BlueGreenDeploymentName
            $sourceDb = (Get-RdsArnInfo -Arn ([string]$bg.Source)).Id
            $region = $sessionRegion
            if ([string]$bg.Source -match '^arn:[^:]+:rds:([^:]+):') { $region = $Matches[1] }
            $targetVer = "N/A"
            if ($bg.TargetEngineVersion) { $targetVer = [string]$bg.TargetEngineVersion }
            $isAlready = $trackedIds -contains $bgId
            $marker = ""
            if ($isAlready) { $marker = " [ALREADY TRACKED]" }

            $options += ("{0,-32} | DB: {1,-14} | Status: {2,-16} | Target: {3,-10}{4}" -f $bgName, $sourceDb, $bg.Status, $targetVer, $marker)
            $bgMapping += [PSCustomObject]@{
                BgId = $bgId; BgName = $bgName; SourceDB = $sourceDb; Status = [string]$bg.Status
                TargetVersion = $targetVer; Region = $region; IsAlready = $isAlready
            }
        }

        $title = "Select AWS Deployments to Track (SPACE to Toggle, ENTER to Confirm)"
        $sel = Resolve-MenuResult -Result (Show-Menu -Title $title -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        if ($sel.Action -eq 'Refresh') { continue }
        if ($sel.Action -ne 'Selected') { return }
        if (@($sel.Indices).Count -eq 0) {
            Write-Host "`nNo deployments selected." -ForegroundColor Yellow
            Start-Sleep -Seconds 1
            return
        }

        if (-not (Enter-BGTrackerLock -TimeoutMs 5000)) {
            Write-Host "`nThe tracker file is locked by another window - try again." -ForegroundColor Yellow
            Read-Host "Press Enter to return..." | Out-Null
            return
        }
        $addedCount = 0
        $alreadyCount = 0
        $saveError = $null
        try {
            $r = Read-BGTrackerFile
            if (-not $r.Ok) { throw "Tracker file could not be read: $($r.Error)" }
            $tracked = @($r.Items)
            $ids = @($tracked | ForEach-Object { [string]$_.BgId })
            foreach ($idx in @($sel.Indices)) {
                $item = $bgMapping[$idx]
                if ($ids -contains $item.BgId) { $alreadyCount++; continue }
                $tracked += [PSCustomObject]@{
                    BgId          = $item.BgId
                    BgName        = $item.BgName
                    SourceDB      = $item.SourceDB
                    Profile       = $global:AWSProfile
                    Region        = $item.Region
                    TargetVersion = $item.TargetVersion
                    CreatedAt     = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
                    Status        = $item.Status
                    Notified      = $false
                    CompletedAt   = $null
                    LastChecked   = $null
                    LastError     = $null
                }
                $ids += $item.BgId
                $addedCount++
            }
            if ($addedCount -gt 0) { Write-BGTrackerFile -Items $tracked }
        } catch {
            $saveError = "$_"
        } finally {
            Exit-BGTrackerLock
        }

        if ($saveError) {
            Write-Host "`nCould not save the tracker: $saveError" -ForegroundColor Red
        } elseif ($addedCount -gt 0) {
            Write-Host "`nSuccessfully added $addedCount deployment(s) to tracker!" -ForegroundColor Green
            if ($alreadyCount -gt 0) { Write-Host "($alreadyCount deployment(s) were already in tracker)" -ForegroundColor DarkGray }
        } else {
            Write-Host "`nAll selected deployment(s) were already in tracker." -ForegroundColor Yellow
        }
        Start-Sleep -Seconds 2
        return
    }
}

function Remove-TrackedBGDeployments-Interactive {
    # Removes entries from the local tracker only (nothing is changed in AWS).
    $tracked = @(Get-TrackedBGDeployments)
    if ($tracked.Count -eq 0) { return }
    $options = @($tracked | ForEach-Object { "{0,-36} {1,-14} {2,-22} {3}" -f $_.BgName, $_.SourceDB, $_.Status, $_.BgId })
    $sel = Resolve-MenuResult -Result (Show-Menu -Title "Remove entries from the local tracker (SPACE to Toggle, ENTER to Confirm)" -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
    if ($sel.Action -ne 'Selected' -or @($sel.Indices).Count -eq 0) { return }
    $ids = @($sel.Indices | ForEach-Object { [string]$tracked[$_].BgId })
    if (-not (Enter-BGTrackerLock -TimeoutMs 5000)) {
        Write-Host "The tracker file is locked by another window - try again." -ForegroundColor Yellow
        Start-Sleep -Seconds 2
        return
    }
    try {
        $r = Read-BGTrackerFile
        if ($r.Ok) {
            $keep = @(@($r.Items) | Where-Object { $ids -notcontains [string]$_.BgId })
            Write-BGTrackerFile -Items $keep
            Write-Log "Removed $($ids.Count) entr(y/ies) from the deployment tracker: $($ids -join ', ')" -ForegroundColor Green
        }
    } catch {
        Write-Host "Could not save the tracker: $_" -ForegroundColor Red
    } finally {
        Exit-BGTrackerLock
    }
    Start-Sleep -Seconds 1
}

function global:Show-TrackedDeployments-View {
    $notice = $null
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Cleanup-TrackedBGDeployments -Quiet } catch { Write-RdsIgnored $_ }
        $tracked = @(Get-TrackedBGDeployments)
        Show-Header
        Write-Host "=== MY TRACKED DEPLOYMENTS & UPGRADES ===" -ForegroundColor Cyan
        Write-Host "(Blue/Green deployments and engine upgrades started or selected by you)`n" -ForegroundColor DarkGray
        if ($script:BGTrackerCorruptNotice) {
            Write-Host "WARNING: $($script:BGTrackerCorruptNotice)`n" -ForegroundColor Yellow
            $script:BGTrackerCorruptNotice = $null
        }
        if ($notice) {
            foreach ($l in @($notice)) { Write-Host $l -ForegroundColor DarkCyan }
            Write-Host ""
            $notice = $null
        }

        if ($tracked.Count -eq 0) {
            Write-Host "No tracked deployments or engine upgrades found." -ForegroundColor Yellow
            Write-Host "When you create/attach a Blue/Green Deployment or start an Engine Upgrade, it will appear here." -ForegroundColor DarkGray
            Write-Host "`n[A] Attach / Track existing AWS deployments | [Enter] Back" -ForegroundColor Cyan
            $k = Read-Host
            if ($k -match '^[aA]') { Add-ExistingBGDeployments-Interactive; continue }
            return
        }

        Write-Host ("{0,-36} {1,-14} {2,-22} {3,-20} {4}" -f "Name / ID", "Source DB", "Status", "Created At", "Notified") -ForegroundColor White
        Write-Host ("-" * 110) -ForegroundColor DarkGray
        foreach ($d in $tracked) {
            $status = [string]$d.Status
            $stColor = switch ($status) {
                "AVAILABLE" { "Green" }
                "SWITCHOVER_COMPLETED" { "Green" }
                "UPGRADE_COMPLETED" { "Green" }
                "REPLICA_READY" { "Green" }
                "PROVISIONING" { "Yellow" }
                "CREATING" { "Yellow" }
                "SWITCHOVER_IN_PROGRESS" { "Yellow" }
                "UPGRADING" { "Yellow" }
                "MODIFYING" { "Yellow" }
                "REBOOTING" { "Yellow" }
                "BACKING-UP" { "Yellow" }
                "PENDING_UPGRADE" { "Yellow" }
                "MIGRATING" { "Yellow" }
                "DELETING" { "DarkGray" }
                "DELETED" { "DarkGray" }
                default { "Red" }
            }
            $isNotified = ConvertTo-BGTrackerBool $d.Notified
            $notifStr = "[Pending]"
            $notifColor = "DarkYellow"
            if ($isNotified) { $notifStr = "[Notified]"; $notifColor = "Green" }
            if ($status -eq 'DELETED') { $notifStr = "[Deleted]"; $notifColor = "DarkGray" }

            $line1 = "{0,-36} {1,-14} " -f $d.BgName, $d.SourceDB
            $statusPart = Get-AnsiString ("{0,-22}" -f $status) -Color $stColor
            $datePart = " {0,-20} " -f (Format-BGTrackerDate $d.CreatedAt)
            $notifPart = Get-AnsiString $notifStr -Color $notifColor
            Write-Host "$line1$statusPart$datePart$notifPart"

            $verStr = if ($d.PSObject.Properties['FromVersion'] -and $d.FromVersion) { "Version: $($d.FromVersion) -> $($d.TargetVersion)" } else { "Target: $($d.TargetVersion)" }
            $info = "  ID: $($d.BgId) | $verStr | Profile: $($d.Profile)"
            if ($d.PSObject.Properties['WasStopped'] -and (ConvertTo-BGTrackerBool $d.WasStopped)) {
                $stopTag = if ($d.PSObject.Properties['StopPrompted'] -and (ConvertTo-BGTrackerBool $d.StopPrompted)) { 'Was STOPPED (handled)' } else { 'Was STOPPED (will ask to stop)' }
                $info += " | $stopTag"
            }
            if ($d.PSObject.Properties['Region'] -and $d.Region) { $info += " | Region: $($d.Region)" }
            if ($d.PSObject.Properties['LastChecked'] -and $d.LastChecked) { $info += " | Checked: $(Format-BGTrackerDate $d.LastChecked)" }
            Write-Host $info -ForegroundColor DarkGray
            if ($d.PSObject.Properties['LastDetail'] -and $d.LastDetail -and -not $isNotified) {
                Write-Host "  Detail: $($d.LastDetail)" -ForegroundColor DarkGray
            }
            if ($d.PSObject.Properties['LastError'] -and $d.LastError -and -not $isNotified) {
                Write-Host "  Last check error: $($d.LastError)" -ForegroundColor DarkYellow
            }
        }

        $interval = Get-BGWatcherIntervalSeconds
        Write-Host "`nPending deployments are checked in the background every $interval s while a menu is open." -ForegroundColor DarkGray
        Write-Host "[R] Refresh status from AWS now | [A] Attach / Track existing AWS deployments | [X] Remove entries | [Enter] Back" -ForegroundColor Cyan
        $key = Read-Host
        if ($key -match '^[rR]') {
            Write-Host "Checking AWS status for tracked deployments..." -ForegroundColor DarkGray
            $sum = Check-TrackedBGDeployments -PassThru
            if ($sum) {
                $notice = @("Last refresh: checked $($sum.Checked), $($sum.Completed) ready, $($sum.Failed) failed, $($sum.Deleted) deleted, $($sum.ErrorCount) error(s).")
                Invoke-PendingUpgradeStopPrompts
            }
        } elseif ($key -match '^[aA]') {
            Add-ExistingBGDeployments-Interactive
        } elseif ($key -match '^[xX]') {
            Remove-TrackedBGDeployments-Interactive
        } else {
            return
        }
    }
}

function global:Show-NotificationSettings-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Cleanup-TrackedBGDeployments -Quiet } catch { Write-RdsIgnored $_ }
        $cfg = Get-BGNotificationConfig
        $tracked = @(Get-TrackedBGDeployments)
        $activeCount = @($tracked | Where-Object { -not (ConvertTo-BGTrackerBool $_.Notified) }).Count
        $doneCount = @($tracked | Where-Object { ConvertTo-BGTrackerBool $_.Notified }).Count

        $toastStatus = "[DISABLED]"
        if ($cfg.EnableDesktopToast) { $toastStatus = "[ENABLED]" }
        $soundStatus = "[DISABLED]"
        if ($cfg.EnableSound) { $soundStatus = "[ENABLED]" }
        $autoStatus = "[$($cfg.AutoTrackOnCreate)]"
        $retentionStatus = "[DISABLED (Manual)]"
        if ($cfg.RetentionDays -gt 0) { $retentionStatus = "[$($cfg.RetentionDays) days]" }
        $effInterval = [math]::Max(15, [int]$cfg.CheckIntervalSeconds)
        if ([int]$cfg.CheckIntervalSeconds -le 0) { $effInterval = 60 }
        $intervalStatus = "[$effInterval s]"

        $options = @(
            "Desktop Toast Notification : $toastStatus",
            "Notification Sound         : $soundStatus",
            "Auto-track on Creation     : $autoStatus",
            "Completed Retention Period : $retentionStatus",
            "Background Check Interval  : $intervalStatus",
            "------------------------------------------",
            "Track Existing AWS Deployments (Filter & Select from AWS)",
            "View My Tracked Deployments ($activeCount active, $doneCount completed)",
            "Test Notification (Play Sound + Show Toast)",
            "Clear Completed Deployments ($doneCount completed)",
            "------------------------------------------",
            "Back to Previous Menu"
        )

        $r = Resolve-MenuResult -Result (Show-Menu -Title "Notification Settings & Deployment Tracker" -Options $options) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }   # Cancel, or Restart (flag already set)

        switch ($r.Index) {
            0 {
                $cfg.EnableDesktopToast = -not $cfg.EnableDesktopToast
                Save-BGNotificationConfig -Config $cfg | Out-Null
            }
            1 {
                $cfg.EnableSound = -not $cfg.EnableSound
                Save-BGNotificationConfig -Config $cfg | Out-Null
            }
            2 { # ALWAYS -> ASK -> DISABLED -> ALWAYS
                $cfg.AutoTrackOnCreate = switch ($cfg.AutoTrackOnCreate) {
                    "ALWAYS"   { "ASK" }
                    "ASK"      { "DISABLED" }
                    "DISABLED" { "ALWAYS" }
                    default    { "ALWAYS" }
                }
                Save-BGNotificationConfig -Config $cfg | Out-Null
            }
            3 { # 7 -> 14 -> 30 -> 1 -> 0 -> 7
                $cfg.RetentionDays = switch ([int]$cfg.RetentionDays) {
                    7  { 14 }
                    14 { 30 }
                    30 { 1 }
                    1  { 0 }
                    0  { 7 }
                    default { 7 }
                }
                Save-BGNotificationConfig -Config $cfg | Out-Null
            }
            4 { # 30 -> 60 -> 120 -> 300 -> 30
                $choices = $script:BGTrackerIntervalChoices
                $pos = [array]::IndexOf($choices, [int]$cfg.CheckIntervalSeconds)
                if ($pos -lt 0) { $cfg.CheckIntervalSeconds = 60 }
                else { $cfg.CheckIntervalSeconds = $choices[($pos + 1) % $choices.Count] }
                Save-BGNotificationConfig -Config $cfg | Out-Null
                $script:BGWatcherIntervalSeconds = $null
            }
            6 { Add-ExistingBGDeployments-Interactive }
            7 { Show-TrackedDeployments-View }
            8 {
                Write-Host "`nTesting notification..." -ForegroundColor Cyan
                Send-BGNotification -Title "RDS BG Manager Test" -Message "This is a test notification from AWS RDS BG Manager." -Status "AVAILABLE"
                Write-Host "Notification sent. Check desktop and sound." -ForegroundColor Green
                Start-Sleep -Seconds 2
            }
            9 {
                $cleared = 0
                if (Enter-BGTrackerLock -TimeoutMs 5000) {
                    try {
                        $rr = Read-BGTrackerFile
                        if ($rr.Ok) {
                            $all = @($rr.Items)
                            $remaining = @($all | Where-Object { -not (ConvertTo-BGTrackerBool $_.Notified) })
                            $cleared = $all.Count - $remaining.Count
                            if ($cleared -gt 0) { Write-BGTrackerFile -Items $remaining }
                        }
                    } catch {
                        Write-Host "Could not save the tracker: $_" -ForegroundColor Red
                    } finally {
                        Exit-BGTrackerLock
                    }
                    Write-Host "`nCleared $cleared completed deployment(s)." -ForegroundColor Green
                } else {
                    Write-Host "`nThe tracker file is locked by another window - try again." -ForegroundColor Yellow
                }
                Start-Sleep -Seconds 1
            }
            default { }   # separators
        }
    }
}
