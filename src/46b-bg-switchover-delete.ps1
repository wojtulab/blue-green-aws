function Invoke-BatchSwitchoverStop-Interactive {
    <#
    .DESCRIPTION
    Batch version of Invoke-Switchover-Interactive: multi-select several Blue/Green deployments,
    switch all of them over, then stop each old Blue once its switchover completed. There is no
    per-deployment stop Y/n - auto-stop is the point of this command. The old Blue is identified with
    Resolve-BGOldBlueTarget (no fallback to the original name, which is the new production); a stop
    that is skipped gets its reason in the summary.
    #>
    if (-not (Assert-WritableProfile 'Batch switchover')) { Read-Host "Press Enter to menu..." | Out-Null; return }

    # The status is part of the label, so typing e.g. AVAILABLE in the picker filters by status.
    $picked = @(Select-BGSwDeployment -Title "Select Deployments for Batch Switchover + Stop Old Blue (type e.g. AVAILABLE to filter by status)" -MultiSelect -ShowReadiness)
    if ($picked.Count -eq 0) { return }

    # No questions up front: timeout 300 s, lag re-check every 5 s; rollback retries are asked only after a rollback.
    $timeout = 300
    $lagRetryDelay = 5
    $retrySet = $null

    # --- Pre-check (fresh status / tasks / replica lag, fetched in parallel across the batch) ---
    Write-Host "Checking $($picked.Count) selected deployment(s)..." -ForegroundColor Cyan
    $maxLagRetries = 3
    $candidates = @()
    $bgPreMap = Get-BGSwDeploymentsByIdParallel -Ids @($picked | ForEach-Object { [string]$_.BlueGreenDeploymentIdentifier })
    # Pre-fetch source & target details + account-wide pending maintenance in parallel for eligible deployments
    $preDetItems = New-Object System.Collections.Generic.List[object]
    $preEntries = New-Object System.Collections.Generic.List[object]
    foreach ($p in $picked) {
        $c = [PSCustomObject]@{
            BGId = [string]$p.BlueGreenDeploymentIdentifier; BGName = [string]$p.BlueGreenDeploymentName
            SourceId = ''; SourceType = 'db'; TargetVersion = $null; SourceVersion = $null; Status = [string]$p.Status
            TasksOk = $false; LagText = 'not checked'; LagAttempt = 0; Eligible = $false; FailReason = ''
            FinalStatus = ''; SwitchoverError = ''; Attempts = 1; RetryNote = ''; OldBlueId = ''; OldBlueType = ''; StopResult = ''; Verify = $null
            FirstBlockingIds = @(); Checks = @()
        }
        $candidates += $c
        $rBg = $bgPreMap[$c.BGId]
        $bgObj = $null
        if ($rBg -and $rBg.Ok) { $bgObj = $rBg.Deployment }
        else {
            $fetch = Get-BGSwDeploymentFresh -Identifier $c.BGId -Attempts 2 -DelaySeconds 3
            if (-not $fetch.Ok) { $c.FailReason = "could not read the deployment ($($fetch.Kind))"; continue }
            $bgObj = $fetch.Deployment
        }
        if ($null -eq $bgObj) { $c.FailReason = "the deployment no longer exists"; continue }
        $roles = Get-BGSwDeploymentRoles -Deployment $bgObj
        $c.Status = $roles.Status; $c.SourceId = $roles.Source.Id; $c.SourceType = $roles.Source.Type
        $reasons = @()
        if ($roles.SwitchedOver) { $reasons += "already switched over" }
        elseif ($c.Status -ne 'AVAILABLE') { $reasons += "status is $($c.Status)" }
        $c.TasksOk = Test-BGSwTasksComplete $bgObj
        if (-not $c.TasksOk) { $reasons += "tasks incomplete" }
        if ([string]::IsNullOrWhiteSpace($c.SourceId)) { $reasons += "no Source" }
        if ($reasons.Count -gt 0) { $c.FailReason = ($reasons -join '; '); continue }
        $preEntries.Add([PSCustomObject]@{ Cand = $c; Bg = $bgObj; Roles = $roles })
        $preDetItems.Add(@{ Key = "s:$($c.BGId)"; Id = $roles.Source.Id; Type = $roles.Source.Type })
        $preDetItems.Add(@{ Key = "t:$($c.BGId)"; Id = $roles.Target.Id; Type = $roles.Target.Type })
    }
    $preDetMap = if ($preDetItems.Count -gt 0) { Get-BGSwResourceDetailsBatch -Items $preDetItems.ToArray() -ThrottleLimit 6 } else { @{} }
    # Parallel batch: CloudWatch lag for every candidate + one account-wide describe-pending-maintenance-actions
    $lagMaintSpecs = New-Object System.Collections.Generic.List[object]
    $metricByBg = @{}
    if ($preEntries.Count -gt 0) {
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $endT = (Get-Date).ToUniversalTime(); $startT = $endT.AddMinutes(-15)
        $lagMaintSpecs.Add(@{ Key = 'pm'; Args = @('rds', 'describe-pending-maintenance-actions', '--profile', $global:AWSProfile) })
        foreach ($pe in $preEntries) {
            $td = if ($preDetMap["t:$($pe.Cand.BGId)"] -and $preDetMap["t:$($pe.Cand.BGId)"].Ok) { $preDetMap["t:$($pe.Cand.BGId)"].Details } else { $null }
            $eng = if ($td) { [string]$td.Engine } else { '' }
            $m = Get-BGLagMetric -Type $pe.Roles.Target.Type -Engine $eng -Id $pe.Roles.Target.Id
            $metricByBg[$pe.Cand.BGId] = @{ Metric = $m; Engine = $eng }
            if ($m.Known) {
                $lagMaintSpecs.Add(@{ Key = "lag:$($pe.Cand.BGId)"; Args = @(
                    'cloudwatch', 'get-metric-statistics', '--namespace', 'AWS/RDS', '--metric-name', $m.Name,
                    '--dimensions', "Name=$($m.Dimension),Value=$($m.Id)",
                    '--start-time', $startT.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv), '--end-time', $endT.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv),
                    '--period', '60', '--statistics', 'Maximum', '--output', 'json', '--profile', $global:AWSProfile) })
            }
        }
    }
    $lmOut = if ($lagMaintSpecs.Count -gt 0) { Invoke-ParallelAwsRead -Specs $lagMaintSpecs.ToArray() -ThrottleLimit 6 } else { @{} }
    $pmMap = $null
    if ($lmOut['pm'] -and $lmOut['pm'].Ok) {
        $pmMap = @{}
        foreach ($pm in @($lmOut['pm'].Data.PendingMaintenanceActions)) {
            if (-not $pm -or -not $pm.ResourceIdentifier) { continue }
            $acts = @(@($pm.PendingMaintenanceActionDetails) | Where-Object { $_ } | ForEach-Object { [string]$_.Action })
            $pmMap[[string]$pm.ResourceIdentifier] = $acts
        }
    }
    foreach ($pe in $preEntries) {
        $c = $pe.Cand; $bgObj = $pe.Bg; $roles = $pe.Roles
        $srcD = if ($preDetMap["s:$($c.BGId)"] -and $preDetMap["s:$($c.BGId)"].Ok) { $preDetMap["s:$($c.BGId)"].Details } else { $null }
        $tgtD = if ($preDetMap["t:$($c.BGId)"] -and $preDetMap["t:$($c.BGId)"].Ok) { $preDetMap["t:$($c.BGId)"].Details } else { $null }
        $mi = $metricByBg[$c.BGId]
        $m = $mi.Metric
        if (-not $m.Known) {
            $lag = [PSCustomObject]@{ Value = $null; AgeSeconds = $null; Fresh = $false; HasData = $false; IsAurora = ($roles.Target.Type -eq 'cluster'); Error = $null; Text = "no verified lag metric for $($roles.Target.Type) '$($roles.Target.Id)' (engine '$($mi.Engine)')" }
        } else {
            $rl = $lmOut["lag:$($c.BGId)"]
            if ($rl -and $rl.Ok -and $rl.Data -and $rl.Data.Datapoints -and @($rl.Data.Datapoints).Count -gt 0) {
                $sorted = @($rl.Data.Datapoints | Sort-Object { [datetime]$_.Timestamp } -Descending)
                $latest = $sorted[0]; $ts = [datetime]$latest.Timestamp
                $ageSec = [math]::Round(((Get-Date).ToUniversalTime() - $ts.ToUniversalTime()).TotalSeconds)
                $v = [math]::Round([double]$latest.Maximum, 2); $fresh = ($ageSec -le 300)
                $stale = if ($fresh) { '' } else { 'STALE - ' }
                $recent = @($sorted | Select-Object -First 3 | ForEach-Object { [math]::Round([double]$_.Maximum, 2) })
                $lag = [PSCustomObject]@{ Value = $v; AgeSeconds = $ageSec; Fresh = $fresh; HasData = $true; IsAurora = ($roles.Target.Type -eq 'cluster'); Error = $null; Recent = $recent; Text = "${v}s ($($stale)age ${ageSec}s, $($m.Name))" }
            } else {
                $err = if ($rl -and -not $rl.Ok) { $rl.Error } else { $null }
                $why = if ($err) { "CloudWatch error: $err" } else { 'no datapoint' }
                $lag = [PSCustomObject]@{ Value = $null; AgeSeconds = $null; Fresh = $false; HasData = $false; IsAurora = ($roles.Target.Type -eq 'cluster'); Error = $err; Text = "$($m.Name): $why" }
            }
        }
        $lagEsc = $false
        while ((Get-BGSwLagGate -Lag $lag) -eq 'BLOCKED' -and $c.LagAttempt -lt $maxLagRetries -and -not $lagEsc) {
            $c.LagAttempt++
            Write-Log "Replica lag $($lag.Text) on $($c.BGName) - retry $($c.LagAttempt)/$maxLagRetries in ${lagRetryDelay}s (ESC = stop retrying)..." -ForegroundColor Yellow
            $lagEsc = Wait-BGSwEscape -Seconds $lagRetryDelay
            $lag = Get-BGSwLagInfo -Deployment $bgObj -LookbackMinutes 5 -TargetEngine $mi.Engine
        }
        $c.LagText = $lag.Text
        $reasons = @()
        $rows = @(Get-BGSwPreSwitchoverChecks -Deployment $bgObj -Lag $lag -SourceDetails $srcD -TargetDetails $tgtD -PendingMaintenanceMap $pmMap)
        $c.Checks = $rows
        $c.FirstBlockingIds = @(Get-BGSwBlockingChecks -Rows $rows | ForEach-Object { $_.Id })
        foreach ($row in @(Get-BGSwBlockingChecks -Rows $rows | Where-Object { $_.Id -ne 'lag' -and @('status', 'tasks', 'roles') -notcontains $_.Id })) {
            $reasons += "$($row.Name): $($row.Detail)"
        }
        switch (Get-BGSwLagGate -Lag $lag) {
            'BLOCKED' { $reasons += "replica lag $($lag.Text) after $($c.LagAttempt) retries" }
            'BROKEN' { $reasons += "replica lag BROKEN ($($lag.Text)) - replication is not running" }
            'UNKNOWN' { $reasons += "replica lag unknown ($($lag.Text)) - run the single switchover and FORCE it if you accept that" }
        }
        $c.TargetVersion = if ($tgtD -and $tgtD.EngineVersion) { [string]$tgtD.EngineVersion } else { 'UNKNOWN' }
        $c.SourceVersion = if ($srcD -and $srcD.EngineVersion) { [string]$srcD.EngineVersion } else { 'UNKNOWN' }
        if ($c.TargetVersion -eq 'UNKNOWN') { $reasons += 'target engine version could not be read' }
        $c.Eligible = ($reasons.Count -eq 0)
        $c.FailReason = ($reasons -join "; ")
    }

    Show-Header
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  BATCH SWITCHOVER + STOP OLD BLUE - PRE-CHECK" -ForegroundColor Cyan
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host ""
    foreach ($c in $candidates) {
        $lagText = $c.LagText
        if ($c.LagAttempt -gt 0) { $lagText += " (after $($c.LagAttempt) retries)" }
        $tasksText = if ($c.TasksOk) { "OK" } else { "INCOMPLETE" }
        $tag = if ($c.Eligible) { "[INCLUDE]" } else { "[SKIP]   " }
        $color = if ($c.Eligible) { "Green" } else { "Red" }
        $reason = if ($c.Eligible) { "" } else { "  -> $($c.FailReason)" }
        $verText = "Version=$($c.SourceVersion) -> $(if ($c.TargetVersion) { $c.TargetVersion } else { '?' })"
        Write-Host "  $tag $($c.BGName)  Status=$($c.Status) Tasks=$tasksText Lag=$lagText $verText$reason" -ForegroundColor $color
    }
    Write-Host ""

    $toRun = @($candidates | Where-Object { $_.Eligible })
    if ($toRun.Count -eq 0) {
        Write-Host "No selected deployment passed the pre-check. Nothing to do." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    Write-Host "This will SWITCH OVER (timeout $timeout s each) and then STOP the old Blue of:" -ForegroundColor Yellow
    if ($retrySet -and $retrySet.Retries -gt 0) { Write-Host "  After a rollback by AWS each deployment is retried up to $($retrySet.Retries) times, $($retrySet.DelaySeconds / 60) min apart (fresh check, lag <= 1 s, 60 s countdown)." -ForegroundColor Yellow }
    foreach ($c in $toRun) {
        Write-Host "  - $($c.BGName)  (production '$($c.SourceId)'; the old Blue is identified from AWS after the switchover)" -ForegroundColor White
    }
    Write-Host ""
    foreach ($c in $toRun) { Show-RdsPlannedCommand -Arguments @("rds", "switchover-blue-green-deployment", "--blue-green-deployment-identifier", $c.BGId, "--switchover-timeout", "$timeout") -Label "Switchover command ($($c.BGName))" }
    # One confirmation for the whole batch (also on PROD: one name for one deployment, 'PROMOTE <n>' for several)
    $batchConfirmed = [bool](Confirm-CriticalAction -Action 'PROMOTE' -Resources @($toRun | ForEach-Object { $_.SourceId }))
    if (-not $batchConfirmed) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    Show-Header
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  BATCH SWITCHOVER + STOP OLD BLUE - RUNNING" -ForegroundColor Cyan
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host ""

    Reset-RdsRunbook   # R4: the commands of this batch (dry run) go into its runbook
    # --- DBA-7 + R2, per deployment right before its switchover (parallel re-read + checks, then state file) ---
    $stateOk = New-Object System.Collections.Generic.List[object]
    $reBgMap = Get-BGSwDeploymentsByIdParallel -Ids @($toRun | ForEach-Object { $_.BGId })
    $reDetItems = New-Object System.Collections.Generic.List[object]
    $reConnSpecs = New-Object System.Collections.Generic.List[object]
    $reDepByBg = @{}
    $inv2 = [System.Globalization.CultureInfo]::InvariantCulture
    $endT2 = (Get-Date).ToUniversalTime(); $startT2 = $endT2.AddMinutes(-5)
    foreach ($c in $toRun) {
        $rb = $reBgMap[$c.BGId]
        $dep2 = if ($rb -and $rb.Ok) { $rb.Deployment } else { $f2 = Get-BGSwDeploymentFresh -Identifier $c.BGId -Attempts 2 -DelaySeconds 3; if ($f2.Ok) { $f2.Deployment } else { $null } }
        if ($null -eq $dep2) {
            $c.SwitchoverError = 'deployment could not be re-read before the switchover - not started'
            $c.FinalStatus = 'NOT STARTED'; $c.Eligible = $false; $c.FailReason = $c.SwitchoverError
            continue
        }
        $reDepByBg[$c.BGId] = $dep2
        $ro2 = Get-BGSwDeploymentRoles -Deployment $dep2
        $reDetItems.Add(@{ Key = "s:$($c.BGId)"; Id = $ro2.Source.Id; Type = $ro2.Source.Type })
        $reDetItems.Add(@{ Key = "t:$($c.BGId)"; Id = $ro2.Target.Id; Type = $ro2.Target.Type })
        $dim2 = if ($c.SourceType -eq 'cluster') { "Name=DBClusterIdentifier,Value=$($c.SourceId)" } else { "Name=DBInstanceIdentifier,Value=$($c.SourceId)" }
        $reConnSpecs.Add(@{ Key = "conn:$($c.BGId)"; Args = @('cloudwatch', 'get-metric-statistics', '--namespace', 'AWS/RDS', '--metric-name', 'DatabaseConnections', '--dimensions', $dim2, '--start-time', $startT2.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv2), '--end-time', $endT2.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv2), '--period', '60', '--statistics', 'Maximum', '--profile', $global:AWSProfile) })
    }
    $reDetMap = if ($reDetItems.Count -gt 0) { Get-BGSwResourceDetailsBatch -Items $reDetItems.ToArray() -ThrottleLimit 6 } else { @{} }
    if ($reConnSpecs.Count -gt 0) { $reConnSpecs.Add(@{ Key = 'pm'; Args = @('rds', 'describe-pending-maintenance-actions', '--profile', $global:AWSProfile) }) }
    $reConnOut = if ($reConnSpecs.Count -gt 0) { Invoke-ParallelAwsRead -Specs $reConnSpecs.ToArray() -ThrottleLimit 6 } else { @{} }
    $rePmMap = $null
    if ($reConnOut['pm'] -and $reConnOut['pm'].Ok) {
        $rePmMap = @{}
        foreach ($pm in @($reConnOut['pm'].Data.PendingMaintenanceActions)) {
            if (-not $pm -or -not $pm.ResourceIdentifier) { continue }
            $rePmMap[[string]$pm.ResourceIdentifier] = @(@($pm.PendingMaintenanceActionDetails) | Where-Object { $_ } | ForEach-Object { [string]$_.Action })
        }
    }
    foreach ($c in $toRun) {
        if (-not $reDepByBg.ContainsKey($c.BGId)) { continue }
        $srcD2 = if ($reDetMap["s:$($c.BGId)"] -and $reDetMap["s:$($c.BGId)"].Ok) { $reDetMap["s:$($c.BGId)"].Details } else { $null }
        $tgtD2 = if ($reDetMap["t:$($c.BGId)"] -and $reDetMap["t:$($c.BGId)"].Ok) { $reDetMap["t:$($c.BGId)"].Details } else { $null }
        $rows2 = @(Get-BGSwPreSwitchoverChecks -Deployment $reDepByBg[$c.BGId] -SkipLag -SourceDetails $srcD2 -TargetDetails $tgtD2 -PendingMaintenanceMap $rePmMap)
        $newBlocking = @(Get-BGSwBlockingChecks -Rows $rows2 | Where-Object { $_.Id -ne 'lag' -and @($c.FirstBlockingIds) -notcontains $_.Id })
        if ($newBlocking.Count -gt 0) {
            $c.SwitchoverError = 'checks changed since the first look: ' + (@($newBlocking | ForEach-Object { "$($_.Name) $($_.Detail)" }) -join '; ') + ' - not started'
            $c.FinalStatus = 'NOT STARTED'; $c.Eligible = $false; $c.FailReason = $c.SwitchoverError
            continue
        }
        $connBefore2 = $null
        $rc2 = $reConnOut["conn:$($c.BGId)"]
        if ($rc2 -and $rc2.Ok -and $rc2.Data) {
            $pts2 = @(@($rc2.Data.Datapoints) | Where-Object { $null -ne $_ -and $null -ne $_.Maximum })
            if ($pts2.Count -gt 0) { $connBefore2 = [double](($pts2 | Measure-Object -Property Maximum -Maximum).Maximum) }
        }
        if (Save-BGSwSwitchoverState -BGDeploymentId $c.BGId -SourceId $c.SourceId -SourceType $c.SourceType -SourceDetails $srcD2 -ConnectionsBefore $connBefore2 -HasConnectionsBefore) { $stateOk.Add($c) }
        else {
            $c.SwitchoverError = 'state before the switchover could not be saved - not started'
            $c.FinalStatus = 'NOT STARTED'; $c.Eligible = $false; $c.FailReason = $c.SwitchoverError
        }
    }
    $toRun = @($stateOk.ToArray())   # not @($list): array conversion of a List fails on this PowerShell

    # --- DBA-10: on PROD the switchovers run ONE AFTER THE OTHER: the next one starts only after this one COMPLETED and its
    #     verification passed, and the batch stops at the first failure. Elsewhere they start together and are polled together.
    $sequential = (((Get-ProfileEnvironmentClass) -eq 'PROD') -and (@($toRun).Count -gt 1))
    $groups = if ($sequential) { @($toRun | ForEach-Object { , @($_) }) } else { , @($toRun) }
    $stopBatch = $false
    $anyOldBlueStopped = $false
    foreach ($group in $groups) {
        if ($stopBatch) {
            foreach ($c in @($group)) { $c.FinalStatus = "NOT STARTED"; $c.SwitchoverError = "an earlier switchover of this batch did not complete (sequential on PROD)" }
            continue
        }
        # --- Kick-off of this group ---
        foreach ($c in @($group)) {
            try {
                Invoke-AWS-WithRetry -Arguments @("rds", "switchover-blue-green-deployment", "--blue-green-deployment-identifier", $c.BGId, "--switchover-timeout", "$timeout", "--profile", $global:AWSProfile) | Out-Null
                $c.FinalStatus = "IN_PROGRESS"
                Write-Log "Switchover started for $($c.BGName)" -ForegroundColor Cyan
            } catch {
                $c.FinalStatus = "FAILED_TO_START"
                $c.SwitchoverError = "$($_.Exception.Message)".Trim()
                Write-Log "Failed to start switchover for $($c.BGName): $($c.SwitchoverError)" -ForegroundColor Red
            }
        }
        Clear-InstanceCache
        Clear-BGDeploymentsCache
        if ($global:DryRun) { continue }

        $started = @($group | Where-Object { $_.FinalStatus -eq "IN_PROGRESS" })
        if ($started.Count -gt 0) {
            Write-Host ""
            Write-Host "Polling switchover status for $($started.Count) deployment(s)..." -ForegroundColor Cyan
            Wait-BGSwSwitchoverCompletion -Items $started -TimeoutSeconds $timeout
            if ($null -eq $retrySet -and @($started | Where-Object { $_.FinalStatus -eq 'ROLLED_BACK' }).Count -gt 0) { $retrySet = Read-BGSwRetryAfterRollback -Items $started }
            if ($retrySet -and $retrySet.Retries -gt 0) { Invoke-BGSwRollbackRetry -Items $started -TimeoutSeconds $timeout -Retries $retrySet.Retries -DelaySeconds $retrySet.DelaySeconds }
        }
        Clear-InstanceCache
        Clear-BGDeploymentsCache

        # --- Old Blue: identify safely, verify + tag, stop ---
        $toStop = @($started | Where-Object { $_.FinalStatus -eq "SWITCHOVER_COMPLETED" })
        if ($toStop.Count -gt 0) { $anyOldBlueStopped = $true }
        foreach ($c in $toStop) {
            Write-Host ""
            Write-Host "  $($c.BGName): switchover completed - identifying the old Blue..." -ForegroundColor Cyan
            $why = $null
            $old = Resolve-BGOldBlueTarget -BGDeploymentId $c.BGId -PreSwitchoverSourceId $c.SourceId -Quiet -Reason ([ref]$why)
            if (-not $old) {
                $c.StopResult = "NOT stopped - old Blue not identified safely: $why"
                Write-Host "    $($c.StopResult)" -ForegroundColor Yellow
                continue
            }
            $c.OldBlueId = $old.Id
            $c.OldBlueType = $old.Type
            $c.Verify = Invoke-BGSwPostSwitchoverVerification -BGDeploymentId $c.BGId -ProductionId $c.SourceId -ProductionType $c.SourceType -ExpectedEngineVersion $c.TargetVersion -OldBlue $old -Compact
            # W-2: the stop follows the verification result; a failed check leaves this old Blue running
            if (-not ($c.Verify.ProductionOk -and $c.Verify.VersionOk -ne $false)) {
                $c.StopResult = "NOT stopped - verification did not pass; old Blue '$($old.Id)' stays running (check production, then stop it by hand)"
                Write-Host "    $($c.StopResult)" -ForegroundColor Yellow
                continue
            }
            $c.StopResult = Invoke-BGSwStopOldBlueWithRetry -OldBlue $old -AutoRetries 12 -RetryDelaySeconds 25
            Write-Host "    Old Blue '$($old.Id)': $($c.StopResult)" -ForegroundColor Gray
        }
        Clear-InstanceCache

        # --- Report the real old Blue state once (stopping takes minutes, checked in parallel) ---
        $pendingStops = @($toStop | Where-Object { $_.StopResult -eq "stopping" })
        if ($pendingStops.Count -gt 0) {
            Write-Host ""
            Write-Host "Checking old Blue status..." -ForegroundColor Cyan
            $psItems = @($pendingStops | ForEach-Object { @{ Key = $_.OldBlueId; Id = $_.OldBlueId; Type = $_.OldBlueType } })
            $psMap = Get-BGSwResourceDetailsBatch -Items $psItems -ThrottleLimit 6
            foreach ($c in $pendingStops) {
                $pr = $psMap[$c.OldBlueId]
                if ($pr -and $pr.Ok -and $pr.Details -and $pr.Details.Status) { $c.StopResult = $pr.Details.Status }
                Write-Host "    $($c.OldBlueId): $($c.StopResult)" -ForegroundColor Gray
            }
        }
        Clear-InstanceCache
        if ($sequential) {
            $failedInGroup = @($group | Where-Object {
                $_.FinalStatus -ne "SWITCHOVER_COMPLETED" -or -not ($_.Verify -and $_.Verify.ProductionOk -and $_.Verify.VersionOk -ne $false)
            })
            if ($failedInGroup.Count -gt 0) {
                $stopBatch = $true
                $whyStop = if ($failedInGroup[0].FinalStatus -ne "SWITCHOVER_COMPLETED") { "did not complete ($($failedInGroup[0].FinalStatus))" } else { "failed post-switchover verification" }
                Write-Host "  Batch stopped: '$($failedInGroup[0].BGName)' $whyStop - the remaining deployments are NOT started." -ForegroundColor Red
            }
        }
    }

    if ($global:DryRun) {
        Write-Host ""
        Write-Host "[DRY-RUN] No switchover was started. A real run would poll every 15 s (up to $($timeout + 300) s), then for each" -ForegroundColor Magenta
        if ($retrySet -and $retrySet.Retries -gt 0) { Write-Host "after a rollback by AWS it would retry up to $($retrySet.Retries) times, $($retrySet.DelaySeconds / 60) min apart, and then for each" -ForegroundColor Magenta }
        Write-Host "completed deployment identify the old Blue from AWS, verify the new production and stop the old Blue." -ForegroundColor Magenta
        $batchRunbook = Save-RdsRunbook -Title "batch switchover" -Checks @($toRun | ForEach-Object { $_.Checks } | Where-Object { $_ })
        Write-Host "Runbook written: $batchRunbook" -ForegroundColor Magenta
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    Clear-InstanceCache
    $failedStops = @($toRun | Where-Object { $_.FinalStatus -eq 'SWITCHOVER_COMPLETED' -and $_.OldBlueId -and $_.StopResult -like 'stop failed*' })
    if ($failedStops.Count -gt 0) {
        Write-Host ""
        Write-Host "PRIORITY: $($failedStops.Count) old Blue database(s) failed to stop:" -ForegroundColor Red
        foreach ($fc in $failedStops) {
            Write-Host "  - $($fc.OldBlueId) ($($fc.BGName)): $($fc.StopResult)" -ForegroundColor Yellow
        }
        $retryBatch = "$(Read-Host "Retry stopping failed old Blue database(s) now? [Y/n]")".Trim()
        if ($retryBatch -notmatch '^(?i)(n|no)$') {
            foreach ($fc in $failedStops) {
                $fcOld = [PSCustomObject]@{ Id = $fc.OldBlueId; Type = $fc.OldBlueType }
                $fc.StopResult = Invoke-BGSwStopOldBlueWithRetry -OldBlue $fcOld -AutoRetries 0 -RetryDelaySeconds 20 -Interactive
                if ($fc.StopResult -in @('stopping', 'stopped')) { $anyOldBlueStopped = $true }
            }
            Clear-InstanceCache
        }
    }
    $batchOk = @($toRun | Where-Object { $_.FinalStatus -eq 'SWITCHOVER_COMPLETED' }).Count
    $batchFail = @($toRun | Where-Object { $_.FinalStatus -ne 'SWITCHOVER_COMPLETED' }).Count
    if ($toRun.Count -gt 0) {
        $bStatus = if ($batchFail -eq 0) { 'SWITCHOVER_COMPLETED' } else { 'SWITCHOVER_FAILED' }
        try { Send-BGNotification -Title 'Batch Switchover Finished' -Message "$batchOk completed, $batchFail failed/not started." -Status $bStatus -Async } catch { Write-RdsIgnored $_ }
    }

    # --- Summary ---
    Show-Header
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  BATCH SWITCHOVER + STOP OLD BLUE - SUMMARY" -ForegroundColor Cyan
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host ""
    foreach ($c in $toRun) {
        Write-Host "  $($c.BGName)" -ForegroundColor White
        if ($c.FinalStatus -eq "FAILED_TO_START") {
            Write-Host "    Switchover: FAILED TO START - $($c.SwitchoverError)" -ForegroundColor Red
            Write-Host ""
            continue
        }
        if ($c.FinalStatus -eq "NOT STARTED") {
            Write-Host "    Switchover: NOT STARTED - $($c.SwitchoverError)" -ForegroundColor Yellow
            Write-Host ""
            continue
        }
        $swColor = if ($c.FinalStatus -eq "SWITCHOVER_COMPLETED") { "Green" } else { "Red" }
        Write-Host "    Switchover: $($c.FinalStatus)" -ForegroundColor $swColor
        if ($c.StatusDetails -and $c.FinalStatus -ne "SWITCHOVER_COMPLETED") { Write-Host "    Details:    $($c.StatusDetails)" -ForegroundColor Yellow }
        if ($c.FinalStatus -eq "SWITCHOVER_COMPLETED") {
            if ($c.Verify) { Write-Host "    Verify:     $($c.Verify.Summary)" -ForegroundColor Gray }
            $stopColor = if ($c.StopResult -eq "stopped") { "Green" } elseif ($c.StopResult -like "stopping*") { "Yellow" } else { "Red" }
            $oldName = if ($c.OldBlueId) { $c.OldBlueId } else { "?" }
            Write-Host "    Old Blue ($oldName): $($c.StopResult)" -ForegroundColor $stopColor
        } elseif ($c.FinalStatus -in @("STOPPED_WAITING", "TIMED_OUT")) {
            Write-Host "    AWS continues the switchover - the old Blue was NOT stopped. Follow it in 'Monitor Deployment Status'." -ForegroundColor Yellow
        }
        Write-Host ""
    }
    $skipped = @($candidates | Where-Object { -not $_.Eligible })
    if ($skipped.Count -gt 0) {
        Write-Host "  Skipped (failed pre-check):" -ForegroundColor Yellow
        foreach ($c in $skipped) { Write-Host "    - $($c.BGName): $($c.FailReason)" -ForegroundColor DarkYellow }
    }
    if ($anyOldBlueStopped) { Write-BGSwAutoStartReminder }

    # Plain-text, copy-paste-ready lines for client communication (no colours/prefixes)
    Write-Host ""
    Write-Host "  --------------------------------------------- (copy below) -----" -ForegroundColor DarkGray
    foreach ($c in $toRun) {
        $line = switch ($c.FinalStatus) {
            "FAILED_TO_START"      { "$($c.BGName) switchover failed to start" }
            "NOT STARTED"          { "$($c.BGName) not started ($($c.SwitchoverError))" }
            "SWITCHOVER_COMPLETED" { if ($c.OldBlueId) { "$($c.BGName) switchover complete, $($c.OldBlueId) $($c.StopResult)" } else { "$($c.BGName) switchover complete, old Blue $($c.StopResult)" } }
            "ROLLED_BACK"          { "$($c.BGName) switchover timed out and was rolled back by AWS$(if ($c.Attempts -gt 1) { " ($($c.Attempts) attempts)" }) (production unchanged)" }
            "TIMED_OUT"            { "$($c.BGName) switchover still in progress (stopped waiting after the time budget)" }
            "STOPPED_WAITING"      { "$($c.BGName) switchover still in progress (stopped waiting)" }
            default                { "$($c.BGName) switchover failed (status: $($c.FinalStatus))" }
        }
        Write-Host $line
    }
    foreach ($c in $skipped) {
        Write-Host "$($c.BGName) skipped, pre-check failed ($($c.FailReason))"
    }
    Write-Host "  ---------------------------------------------------------------" -ForegroundColor DarkGray

    Read-Host "Press Enter to menu..." | Out-Null
}

function Resolve-BGSwOldBlueDeleteStart {
    <#
    .DESCRIPTION
    AWS RDS cannot disable Deletion Protection on a stopped database. In interactive single delete,
    offers to start it briefly (default Yes); in -Confirmed batch delete, honors -StartStoppedProtected.
    #>
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Type = 'db', [switch]$Confirmed, [switch]$StartStoppedProtected)
    if ($Confirmed) {
        if ($StartStoppedProtected) { return $true }
        $startCmd = if ($Type -eq 'cluster') { 'start-db-cluster' } else { 'start-db-instance' }
        Write-Host "  Cannot delete '$Id': database is 'stopped' with Deletion Protection ON (start declined; use $startCmd)." -ForegroundColor Red
        return $false
    }
    Write-Host "  NOTE: '$Id' is 'stopped' with Deletion Protection ON." -ForegroundColor Yellow
    Write-Host "  AWS RDS cannot disable Deletion Protection while stopped - it must be started briefly first," -ForegroundColor Yellow
    Write-Host "  then Deletion Protection will be turned off and the database deleted." -ForegroundColor Yellow
    if (-not (Read-InstOpsYesNo -Prompt "  Start '$Id' briefly so Deletion Protection can be disabled and it can be deleted? [Y/n]" -Default $true)) {
        Write-Host "  Cancelled - '$Id' stays stopped with Deletion Protection ON. Nothing deleted." -ForegroundColor Yellow
        return $false
    }
    return $true
}

function Start-BGSwMemberForUnprotect {
    <#
    .DESCRIPTION
    Starts a stopped DB instance / Aurora cluster so AWS allows --no-deletion-protection, then waits
    until it reaches 'available' (ESC cancels safely). Returns $null on success, else failure reason.
    #>
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Type = 'db', [string]$CurrentStatus = 'stopped')
    $isCluster = ($Type -eq 'cluster')
    $startVerb = if ($isCluster) { 'start-db-cluster' } else { 'start-db-instance' }
    $idFlag = if ($isCluster) { '--db-cluster-identifier' } else { '--db-instance-identifier' }
    if ($CurrentStatus -ne 'starting') {
        Write-Host "  Starting '$Id' briefly so Deletion Protection can be disabled..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments @('rds', $startVerb, $idFlag, $Id, '--profile', $global:AWSProfile) | Out-Null
        } catch {
            $kind = Get-AwsErrorKind $_
            # If already starting / available, check state before giving up
            $chk = try { Get-BGSwResourceDetails -Id $Id -Type $Type } catch { $null }
            if ($chk -and $chk.Status -eq 'available') { return $null }
            if (-not ($chk -and $chk.Status -eq 'starting')) {
                return "could not start '$Id' to disable deletion protection ($kind): $($_.Exception.Message)"
            }
        }
    }
    if ($global:DryRun) {
        Write-Host "  [DRY-RUN] Would wait for '$Id' to become 'available' before disabling Deletion Protection." -ForegroundColor Magenta
        return $null
    }
    Write-Host "  Waiting for '$Id' to reach 'available' (up to 20 min, ESC = cancel without deleting)..." -ForegroundColor Cyan
    if (-not (Wait-BGSwResourceStatus -Id $Id -Type $Type -Status 'available' -TimeoutSeconds 1200)) {
        return "'$Id' did not become 'available' in time (or wait was cancelled), so deletion protection was not touched and it was not deleted"
    }
    return $null
}

function Invoke-BGSwDeleteBatch {
    <#
    .DESCRIPTION
    'Delete Blue/Green Deployment' with more than one deployment ticked: fresh roles for each (fetched in parallel),
    ONE action for all (resource only / old Blue / green), deployments the action does not fit are left alone and
    listed, explicit batch prompt for old Blues inside/unknown 24 h protection window or stopped with Deletion
    Protection ON (started concurrently in AWS after BG resource removal), ONE final snapshot choice, summary and
    ONE typed confirmation ("DELETE <n>"), then the single-delete functions with -Confirmed.
    #>
    param([Parameter(Mandatory = $true)][object[]]$Deployments)
    Show-Header
    Write-Host "Reading $($Deployments.Count) deployment(s)..." -ForegroundColor Cyan
    $rows = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()

    $bgSpecs = New-Object System.Collections.Generic.List[object]
    foreach ($p in $Deployments) {
        $id = [string]$p.BlueGreenDeploymentIdentifier
        $bgSpecs.Add(@{ Key = $id; Args = @('rds', 'describe-blue-green-deployments', '--blue-green-deployment-identifier', $id, '--profile', $global:AWSProfile) })
    }
    $bgMap = Invoke-ParallelAwsRead -Specs $bgSpecs.ToArray() -ThrottleLimit 6
    foreach ($p in $Deployments) {
        $id = [string]$p.BlueGreenDeploymentIdentifier
        $name = if ($p.BlueGreenDeploymentName) { [string]$p.BlueGreenDeploymentName } else { $id }
        $rBg = $bgMap[$id]
        $dep = $null
        if ($rBg -and $rBg.Ok) {
            if ($rBg.Data -and $rBg.Data.BlueGreenDeployments -and @($rBg.Data.BlueGreenDeployments).Count -gt 0) { $dep = @($rBg.Data.BlueGreenDeployments)[0] }
        } elseif ($rBg -and $rBg.Kind -eq 'NotFound') {
            $dep = $null
        } else {
            $f = Get-BGSwDeploymentFresh -Identifier $id -Attempts 2 -DelaySeconds 3
            if (-not $f.Ok) { $skipped.Add("$name - could not be read ($($f.Kind))"); continue }
            $dep = $f.Deployment
        }
        if ($null -eq $dep) { $skipped.Add("$name - no longer exists"); continue }
        $roles = Get-BGSwDeploymentRoles -Deployment $dep
        if (@('SWITCHOVER_IN_PROGRESS', 'DELETING') -contains [string]$roles.Status) { $skipped.Add("$name - $($roles.Status), nothing can be deleted now"); continue }
        $rows.Add([PSCustomObject]@{ Id = $id; Name = $name; Bg = $dep; Roles = $roles; Target = $null; Type = $null; Details = $null; ProdDetails = $null; Window = $null; NeedsStart = $false })
    }

    $acts = @(
        [PSCustomObject]@{ Label = 'Delete the Blue/Green deployment resources only (all databases stay)'; Action = 'resource' },
        [PSCustomObject]@{ Label = 'Delete the OLD BLUE + the deployment resource (switched-over deployments; final snapshot by default)'; Action = 'oldblue' },
        [PSCustomObject]@{ Label = 'Delete the GREEN together with the deployment (not switched over; AWS --delete-target, no final snapshot)'; Action = 'green' },
        [PSCustomObject]@{ Label = 'Cancel'; Action = 'cancel' })
    $action = 'cancel'
    if ($rows.Count -gt 0) {
        $r = Resolve-MenuResult -Result (Show-Menu -Title "DELETE $($rows.Count) Blue/Green deployment(s) - one action for all" -Options $acts) -Count $acts.Count -ExcludeLast 1
        if ($r.Action -ne 'Selected') { return }
        $action = $acts[$r.Index].Action
    }

    # For oldblue, pre-fetch all old Blue + Production details in one parallel batch
    $detMap = @{}
    if ($action -eq 'oldblue' -and $rows.Count -gt 0) {
        $detItems = New-Object System.Collections.Generic.List[object]
        foreach ($x in $rows) {
            $ro = $x.Roles
            $other = $ro.Other
            $certain = $ro.RolesCertain -and $other.Id -and $other.Id -ine $ro.Production.Id
            if ($certain -and $ro.SwitchedOver) {
                $detItems.Add(@{ Key = "old:$($x.Id)"; Id = $other.Id; Type = $other.Type })
                $detItems.Add(@{ Key = "prod:$($x.Id)"; Id = $ro.Production.Id; Type = $ro.Production.Type })
            }
        }
        if ($detItems.Count -gt 0) { $detMap = Get-BGSwResourceDetailsBatch -Items $detItems.ToArray() -ThrottleLimit 6 }
    }

    $todo = [System.Collections.Generic.List[object]]::new()
    foreach ($x in $rows) {
        $ro = $x.Roles
        $other = $ro.Other
        $certain = $ro.RolesCertain -and $other.Id -and $other.Id -ine $ro.Production.Id
        if ($action -eq 'oldblue') {
            if (-not ($certain -and $ro.SwitchedOver)) { $skipped.Add("$($x.Name) - not switched over ($($ro.Status))"); continue }
            $dr = $detMap["old:$($x.Id)"]
            if (-not $dr -or -not $dr.Ok) { $skipped.Add("$($x.Name) - old Blue '$($other.Id)' could not be read ($(if ($dr) { $dr.Kind } else { 'Unknown' }))"); continue }
            $d = $dr.Details
            if (-not $d) { $skipped.Add("$($x.Name) - old Blue '$($other.Id)' is already gone: use 'resource only'"); continue }
            if ($d.IsReadReplica) { $skipped.Add("$($x.Name) - old Blue '$($other.Id)' is a read replica (no final snapshot possible): delete it alone"); continue }
            $x.Details = $d
            if ($detMap["prod:$($x.Id)"] -and $detMap["prod:$($x.Id)"].Ok) { $x.ProdDetails = $detMap["prod:$($x.Id)"].Details }
            $x.Window = Get-BGSwProtectionWindow -Arn $d.Arn -TagList $d.TagList -HasTagList:([bool]$d.HasTagList) -BGDeploymentId $x.Id
            $x.NeedsStart = [bool]($d.DeletionProtection -and $d.Status -eq 'stopped')
            $x.Target = [string]$other.Id
            $x.Type = [string]$other.Type
        } elseif ($action -eq 'green') {
            if (-not ($certain -and -not $ro.SwitchedOver)) { $skipped.Add("$($x.Name) - switched over or roles unconfirmed ($($ro.Status))"); continue }
            $x.Target = [string]$other.Id
        }
        $todo.Add($x)
    }

    $allowWindowOverride = $false
    $allowStartStopped = $false
    if ($action -eq 'oldblue' -and $todo.Count -gt 0) {
        $protItems = @($todo | Where-Object { $_.Window -and $_.Window.Protected })
        if ($protItems.Count -gt 0) {
            Write-Host ""
            Write-Host "PROTECTION WINDOW: $($protItems.Count) old Blue(s) are inside the $($protItems[0].Window.Hours) h window (or have no recorded switchover date):" -ForegroundColor Yellow
            foreach ($pi in $protItems) { Write-Host "  - $($pi.Target) ($($pi.Name)): $($pi.Window.Text)" -ForegroundColor Yellow }
            Write-Host "Blue/Green has no switch-back: once deleted, going back means restoring from a snapshot or backup." -ForegroundColor DarkYellow
            if ((Get-ProfileEnvironmentClass) -eq 'PROD') {
                $pwAns = "$(Read-Host "PROD: type 'OVERRIDE' to include these $($protItems.Count) old Blue(s) in the batch delete, or Enter to skip them")".Trim()
                $allowWindowOverride = ($pwAns -ceq 'OVERRIDE')
            } else {
                $allowWindowOverride = Read-InstOpsYesNo -Prompt "Include these $($protItems.Count) old Blue(s) in the batch delete? (y/N)" -Default $false
            }
            if (-not $allowWindowOverride) {
                $kept = [System.Collections.Generic.List[object]]::new()
                foreach ($x in $todo) {
                    if ($x.Window -and $x.Window.Protected) { $skipped.Add("$($x.Name) - old Blue '$($x.Target)' skipped (protection window: $($x.Window.Text))") }
                    else { $kept.Add($x) }
                }
                $todo = $kept
            }
        }
        $startItems = @($todo | Where-Object { $_.NeedsStart })
        if ($startItems.Count -gt 0) {
            Write-Host ""
            Write-Host "STOPPED + DELETION PROTECTION ON: $($startItems.Count) old Blue(s) ($((@($startItems | ForEach-Object { $_.Target }) -join ', ')))." -ForegroundColor Yellow
            Write-Host "AWS RDS cannot disable Deletion Protection on a stopped database - they must be started briefly first." -ForegroundColor Yellow
            if ($startItems.Count -gt 1) { Write-Host "In batch delete, all $($startItems.Count) will be started concurrently after removing their Blue/Green resources." -ForegroundColor Cyan }
            $allowStartStopped = Read-InstOpsYesNo -Prompt "Start these $($startItems.Count) stopped old Blue(s) briefly to disable Deletion Protection and delete them? [Y/n]" -Default $true
            if (-not $allowStartStopped) {
                $kept2 = [System.Collections.Generic.List[object]]::new()
                foreach ($x in $todo) {
                    if ($x.NeedsStart) { $skipped.Add("$($x.Name) - old Blue '$($x.Target)' is stopped with deletion protection ON (start declined)") }
                    else { $kept2.Add($x) }
                }
                $todo = $kept2
            }
        }
    }

    $snap = ''
    if ($action -eq 'oldblue' -and $todo.Count -gt 0) {
        Write-Host ""
        $resp = "$(Read-Host "Final snapshot of each old Blue: Enter = KEEP, SKIP = delete WITHOUT, anything else = cancel")".Trim()
        if ($resp -eq '') { $snap = 'keep' } elseif ($resp -ceq 'SKIP') { $snap = 'skip' } else { Write-Host "Cancelled - nothing deleted." -ForegroundColor Yellow; Read-Host "Press Enter to menu..." | Out-Null; return }
        $nCl = @($todo | Where-Object { $_.Type -eq 'cluster' }).Count
        $nInst = $todo.Count - $nCl
        # DBA-16: an Aurora cluster delete takes a pre-delete cluster snapshot even without a final one
        $quotaOk = if ($snap -eq 'keep') { Confirm-SnapshotQuota -InstanceSlots $nInst -ClusterSlots (2 * $nCl) } elseif ($nCl -gt 0) { Confirm-SnapshotQuota -ClusterSlots $nCl } else { $true }
        if (-not $quotaOk) { Write-Host "Cancelled (manual snapshot quota) - nothing deleted." -ForegroundColor Yellow; Read-Host "Press Enter to menu..." | Out-Null; return }
    }

    Show-Header
    Write-Host "DELETE BLUE/GREEN DEPLOYMENTS - $(@($acts | Where-Object { $_.Action -eq $action })[0].Label)" -ForegroundColor Magenta
    Write-Host "------------------------------------------------------------"
    foreach ($x in $todo) {
        $what = if ($x.Target) { "delete $($x.Target)" } else { 'deployment resource only' }
        $flags = New-Object System.Collections.Generic.List[string]
        if ($x.NeedsStart) { $flags.Add('start briefly to unprotect') }
        if ($x.Window -and $x.Window.Protected) { $flags.Add('window override') }
        $note = if ($flags.Count -gt 0) { "  [$($flags -join '; ')]" } else { '' }
        Write-Host ("  {0,-40} [{1}]  production {2} stays | {3}{4}" -f $x.Name, $x.Roles.Status, $x.Roles.Production.Id, $what, $note) -ForegroundColor Yellow
    }
    if ($snap) { Write-Host "  Final snapshot: $(if ($snap -eq 'keep') { 'YES, one per old Blue' } else { 'NO' })" -ForegroundColor $(if ($snap -eq 'keep') { 'Cyan' } else { 'Red' }) }
    if ($skipped.Count -gt 0) {
        Write-Host ""
        Write-Host "Left alone:" -ForegroundColor DarkYellow
        foreach ($s in $skipped) { Write-Host "  $s" -ForegroundColor DarkYellow }
    }
    Write-Host "------------------------------------------------------------"
    if ($todo.Count -eq 0) {
        Write-Host "Nothing to delete." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $targets = @($todo | ForEach-Object { if ($_.Target) { $_.Target } else { $_.Name } })
    if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources $targets -RequireResourceName)) {
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    # Concurrent start path when 2+ stopped protected old Blues need starting: remove BG resources & start all at once
    $done = 0
    $multiStart = if ($action -eq 'oldblue' -and $allowStartStopped) { @($todo | Where-Object { $_.NeedsStart }) } else { @() }
    $preStarted = @{}
    if ($multiStart.Count -gt 1 -and -not $global:DryRun) {
        Write-Host ""
        Write-Host "Deleting $($multiStart.Count) Blue/Green resource(s) and starting stopped old Blues concurrently..." -ForegroundColor Cyan
        $bgDeleted = [System.Collections.Generic.List[object]]::new()
        foreach ($x in $multiStart) {
            $np = Test-BGSwNotProduction -Candidate $x.Roles.Other -Production $x.Roles.Production -BGDeploymentId $x.Id -Role old -CandidateDetails $x.Details -ProductionDetails $x.ProdDetails
            if ($np) { Write-Host "  REFUSED ($($x.Name)): $np" -ForegroundColor Red; $preStarted[$x.Id] = 'failed'; continue }
            if (Remove-BGSwDeploymentResource -BGDeploymentId $x.Id -Status $x.Roles.Status) { $bgDeleted.Add($x) }
            else { Write-Host "  Could not delete Blue/Green resource '$($x.Id)' - skipping '$($x.Target)'." -ForegroundColor Red; $preStarted[$x.Id] = 'failed' }
        }
        # Wait until all deleted BG resources disappear (1 list call per 5 s)
        $waitIds = [System.Collections.Generic.List[string]]::new()
        foreach ($x in $bgDeleted) { $waitIds.Add($x.Id) }
        $bgDeadline = (Get-Date).AddSeconds(180)
        while ($waitIds.Count -gt 0 -and (Get-Date) -lt $bgDeadline) {
            try {
                $allBgs = @(Get-BlueGreenDeployments -Force -ThrowOnError | Where-Object { $_ })
                $alive = @{}
                foreach ($b in $allBgs) { $alive[[string]$b.BlueGreenDeploymentIdentifier] = $true }
                $still = [System.Collections.Generic.List[string]]::new()
                foreach ($wid in $waitIds) { if ($alive.ContainsKey($wid)) { $still.Add($wid) } }
                $waitIds = $still
                if ($waitIds.Count -eq 0) { break }
            } catch { Write-RdsIgnored $_ }
            if (Wait-BGSwEscape -Seconds 5) { break }
        }
        foreach ($x in $bgDeleted) {
            if ($waitIds -contains $x.Id) {
                Write-Host "  Blue/Green resource '$($x.Id)' still deleting - skipping '$($x.Target)'." -ForegroundColor Yellow
                $preStarted[$x.Id] = 'failed'
                continue
            }
            $sVerb = if ($x.Type -eq 'cluster') { 'start-db-cluster' } else { 'start-db-instance' }
            $sFlag = if ($x.Type -eq 'cluster') { '--db-cluster-identifier' } else { '--db-instance-identifier' }
            try {
                Write-Host "  Starting '$($x.Target)'..." -ForegroundColor Cyan
                Invoke-AWS-WithRetry -Arguments @('rds', $sVerb, $sFlag, $x.Target, '--profile', $global:AWSProfile) | Out-Null
                $x.Details.Status = 'starting'
                $preStarted[$x.Id] = 'started'
            } catch {
                Write-Host "  Could not start '$($x.Target)' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
                $preStarted[$x.Id] = 'failed'
            }
        }
    }

    foreach ($x in $todo) {
        if ($preStarted[$x.Id] -eq 'failed') { continue }
        Write-Host ""
        Write-Host "--- $($x.Name) ---" -ForegroundColor Cyan
        $ok = switch ($action) {
            'resource' { Invoke-BGSwDeleteResourceOnly -Deployment $x.Bg -Roles $x.Roles -Confirmed }
            'oldblue' {
                $skipBgDel = ($preStarted[$x.Id] -eq 'started')
                Invoke-BGSwDeleteOldBlue -BGDeploymentId $x.Id -Roles $x.Roles -FinalSnapshot $snap -Confirmed `
                    -AllowProtectionWindowOverride:$allowWindowOverride -StartStoppedProtected:$allowStartStopped `
                    -PrefetchedOldDetails $x.Details -PrefetchedProdDetails $x.ProdDetails -SkipDeploymentDelete:$skipBgDel
            }
            'green' { Invoke-BGSwDeleteGreen -Deployment $x.Bg -Roles $x.Roles -Confirmed }
        }
        if (@($ok)[-1] -eq $true) { $done++ }
    }
    Write-Host ""
    Write-Host "Delete started for $done of $($todo.Count)." -ForegroundColor $(if ($done -eq $todo.Count) { 'Green' } else { 'Yellow' })
    Read-Host "Press Enter to menu..." | Out-Null
}
