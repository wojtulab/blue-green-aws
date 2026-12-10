function Wait-BGSwReplicaLag {
    <#
    .DESCRIPTION
    The [W] option of the switchover: waits until a FRESH replica-lag datapoint (not older than
    -FreshSeconds) is <= -Threshold (1 s). Polls every -IntervalSeconds (10 s), shows elapsed/remaining,
    ESC (or Ctrl+C) aborts. Result:
      READY    fresh lag <= threshold
      ABORTED  ESC
      MAXWAIT  the maximum wait passed and the lag never dropped
      NODATA   no fresh datapoint during the whole wait (never switch over blindly)
    -GetLag / -Now / -Wait replace the lag source, the clock and the pause (tests).
    #>
    param(
        $Deployment,
        [Parameter(Mandatory = $true)][int]$MaxWaitSeconds,
        [int]$IntervalSeconds = 10,
        [int]$FreshSeconds = 300,
        [double]$Threshold = 1,
        [int]$ElapsedOffsetSeconds = 0,
        [scriptblock]$GetLag,
        [scriptblock]$Now,
        [scriptblock]$Wait
    )
    $start = if ($Now) { & $Now } else { Get-Date }
    $freshSeen = $false
    $last = $null
    Write-Host ""
    Write-Host "Waiting for replica lag <= $Threshold s (check every $IntervalSeconds s, at most $(Format-BGSwDuration $MaxWaitSeconds)). ESC = pause (continue / force / menu)." -ForegroundColor Cyan
    $prevCtrlC = Enter-BGSwCtrlCAsInput
    try {
        while ($true) {
            if ($GetLag) { $lag = & $GetLag } else { $lag = Get-BGSwLagInfo -Deployment $Deployment -LookbackMinutes 5 -FreshSeconds $FreshSeconds }
            $nowT = if ($Now) { & $Now } else { Get-Date }
            $elapsed = ($nowT - $start).TotalSeconds
            # W-6: the gate decides (a negative lag is BROKEN, never READY)
            $norm = $null
            if ($null -ne $lag) {
                $norm = [PSCustomObject]@{ Value = $lag.Value; AgeSeconds = $lag.AgeSeconds; HasData = ($null -ne $lag.Value)
                    Fresh = ($null -ne $lag.Value -and $null -ne $lag.AgeSeconds -and [double]$lag.AgeSeconds -le $FreshSeconds)
                    Recent = $(if ($lag.PSObject.Properties['Recent']) { $lag.Recent } else { $null }) }
            }
            $gate = if ($norm) { Get-BGSwLagGate -Lag $norm -Threshold $Threshold } else { 'UNKNOWN' }
            $isFresh = ($gate -eq 'READY' -or $gate -eq 'BLOCKED')
            if ($isFresh) { $freshSeen = $true; $last = $lag }
            $text = if ($null -ne $lag) { $lag.Text } else { 'no data' }
            $color = switch ($gate) { 'READY' { 'Green' } 'BROKEN' { 'Red' } 'BLOCKED' { 'Yellow' } default { 'DarkYellow' } }
            Write-Host ("  [{0} elapsed, {1} left] Replica lag: {2}" -f (Format-BGSwDuration ($elapsed + $ElapsedOffsetSeconds)), (Format-BGSwDuration ($MaxWaitSeconds - $elapsed)), $text) -ForegroundColor $color
            if ($gate -eq 'BROKEN') {
                # replication is not running - waiting cannot fix it, so the wait ends now
                return [PSCustomObject]@{ Result = 'BROKEN'; LastLag = $lag; FreshSeen = $freshSeen; ElapsedSeconds = $elapsed }
            }
            if ($gate -eq 'READY') {
                return [PSCustomObject]@{ Result = 'READY'; LastLag = $lag; FreshSeen = $true; ElapsedSeconds = $elapsed }
            }
            if ($elapsed -ge $MaxWaitSeconds) {
                $result = if ($freshSeen) { 'MAXWAIT' } else { 'NODATA' }
                return [PSCustomObject]@{ Result = $result; LastLag = $last; FreshSeen = $freshSeen; ElapsedSeconds = $elapsed }
            }
            $step = [math]::Min([double]$IntervalSeconds, [math]::Max(1, $MaxWaitSeconds - $elapsed))
            $esc = if ($Wait) { [bool](& $Wait $step) } else { Wait-BGSwEscape -Seconds $step }
            if ($esc) {
                return [PSCustomObject]@{ Result = 'ABORTED'; LastLag = $last; FreshSeen = $freshSeen; ElapsedSeconds = $elapsed }
            }
        }
    } finally {
        Exit-BGSwCtrlCAsInput $prevCtrlC
    }
}

function Get-BGSwMaxConnections {
    # CloudWatch DatabaseConnections (Maximum) over the last -Minutes; $null = no data / error.
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Type = 'db', [int]$Minutes = 5)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $end = (Get-Date).ToUniversalTime()
    $start = $end.AddMinutes(-$Minutes)
    $dim = if ($Type -eq 'cluster') { "Name=DBClusterIdentifier,Value=$Id" } else { "Name=DBInstanceIdentifier,Value=$Id" }
    try {
        $data = Invoke-AwsJson -Arguments @(
            "cloudwatch", "get-metric-statistics", "--namespace", "AWS/RDS", "--metric-name", "DatabaseConnections",
            "--dimensions", $dim,
            "--start-time", $start.ToString("yyyy-MM-ddTHH:mm:ssZ", $inv), "--end-time", $end.ToString("yyyy-MM-ddTHH:mm:ssZ", $inv),
            "--period", "60", "--statistics", "Maximum", "--profile", $global:AWSProfile)
        $points = @(@($data.Datapoints) | Where-Object { $null -ne $_ -and $null -ne $_.Maximum })
        if ($points.Count -eq 0) { return $null }
        return [double](($points | Measure-Object -Property Maximum -Maximum).Maximum)
    } catch {
        return $null
    }
}



function Save-BGSwSwitchoverState {
    <#
    .DESCRIPTION
    R2: before a switchover, the state that a check afterwards compares with: production and green (ARN,
    engine, version, status). Written to logs\switchover_<bgId>_<time>.json (the logs folder, never the published
    parts) and remembered for the deployment in this session. Returns the file path, or $null when it
    could not be written - then the switchover does not start.
    #>
    param([string]$BGDeploymentId, [string]$SourceId, [string]$SourceType = 'db', [string]$TargetId = '', [string]$TargetType = 'db', [string]$PreSnapshot = '')
    try {
        $src = Get-BGSwResourceDetails -Id $SourceId -Type $SourceType
        if (-not $src) { return $null }
        $tgt = if ($TargetId) { Get-BGSwResourceDetails -Id $TargetId -Type $TargetType } else { $null }
        $dnsIps = @()
        if ($src.Endpoint -and $src.Endpoint -like '*.*') {
            try { $dnsIps = @([System.Net.Dns]::GetHostAddresses($src.Endpoint) | ForEach-Object { $_.IPAddressToString } | Sort-Object -Unique) } catch { $dnsIps = @() }
        }
        $state = [ordered]@{
            savedAt    = (Get-Date).ToString('o')
            deployment = $BGDeploymentId
            profile    = $global:AWSProfile
            preSnapshot = $PreSnapshot
            # DBA-17: connections of the old endpoint before the switchover (CloudWatch, max over 5 min; $null = no data)
            connectionsBefore = (Get-BGSwMaxConnections -Id $SourceId -Type $SourceType -Minutes 5)
            production = [ordered]@{ id = $SourceId; type = $SourceType; arn = $src.Arn; resourceId = $src.ResourceId; engine = $src.Engine; version = $src.EngineVersion; status = $src.Status; endpoint = $src.Endpoint; dnsIps = $dnsIps }
            green      = $(if ($tgt) { [ordered]@{ id = $TargetId; type = $TargetType; arn = $tgt.Arn; resourceId = $tgt.ResourceId; engine = $tgt.Engine; version = $tgt.EngineVersion; status = $tgt.Status } } else { $null })
        }
        $path = Join-Path $global:LogDir ("switchover_{0}_{1:yyyyMMdd-HHmmss}.json" -f $BGDeploymentId, (Get-Date))
        Write-AtomicTextFile -Path $path -Text ($state | ConvertTo-Json -Depth 5)
        if ($null -eq $global:BGSwStateByDeployment) { $global:BGSwStateByDeployment = @{} }
        $global:BGSwStateByDeployment[$BGDeploymentId] = $path
        return $path
    } catch {
        Write-RdsIgnored $_
        return $null
    }
}

function Invoke-BGSwPostSwitchoverVerification {
    <#
    .DESCRIPTION
    Checklist after SWITCHOVER_COMPLETED: the new production (original identifier) is 'available' and
    runs the green's engine version; the old Blue exists; its DatabaseConnections (informational).
    Custom tags are not added (tags are managed by customer Terraform). -Compact prints one line
    (batch). Returns the results object.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$BGDeploymentId,
        [Parameter(Mandatory = $true)][string]$ProductionId,
        [string]$ProductionType = 'db',
        [string]$ExpectedEngineVersion,
        $OldBlue,
        [switch]$Compact,
        [string]$BaselinePath
    )
    if (-not $BaselinePath -and $global:BGSwStateByDeployment) { $BaselinePath = [string]$global:BGSwStateByDeployment[$BGDeploymentId] }
    $r = [PSCustomObject]@{
        ProductionStatus = $null; ProductionVersion = $null; ProductionOk = $false; VersionOk = $null
        OldBlueExists = $null; OldBlueStatus = $null; Connections = $null; Tagged = $false; TagError = $null
        Summary = ''
    }
    $lines = New-Object System.Collections.Generic.List[object]
    $add = { param($Level, $Text) $lines.Add([PSCustomObject]@{ Level = $Level; Text = $Text }) }

    $before = $null
    if ($BaselinePath -and (Test-Path -LiteralPath $BaselinePath)) {
        try { $before = [System.IO.File]::ReadAllText($BaselinePath) | ConvertFrom-Json }
        catch { & $add 'WARN' "Pre-switchover state file '$BaselinePath' could not be parsed: $($_.Exception.Message)" }
    }

    try {
        $p = Get-BGSwResourceDetails -Id $ProductionId -Type $ProductionType
        if ($p) {
            $r.ProductionStatus = $p.Status
            $r.ProductionVersion = $p.EngineVersion
            $r.ProductionOk = ($p.Status -eq 'available')
            if ($before -and $before.production -and $before.production.resourceId -and $p.Arn) {
                # R2: compare the immutable resource id with the state saved before the switchover (the ARN holds the name,
                # and the name moves to the new production, so an ARN comparison always says 'same')
                if ($p.ResourceId -eq [string]$before.production.resourceId) {
                    $r.ProductionOk = $false
                    & $add 'FAIL' "Production '$ProductionId' still is the resource it was before the switchover (state: $BaselinePath)"
                } elseif ($p.ResourceId) {
                    & $add 'OK' "Production '$ProductionId' is a different resource than before the switchover (state: $BaselinePath)"
                }
            }
            if ($before -and $before.production -and @($before.production.dnsIps).Count -gt 0 -and $p.Endpoint -and $p.Endpoint -like '*.*') {
                try {
                    $nowIps = @([System.Net.Dns]::GetHostAddresses($p.Endpoint) | ForEach-Object { $_.IPAddressToString } | Sort-Object -Unique)
                    $oldIps = @($before.production.dnsIps | ForEach-Object { [string]$_ } | Sort-Object -Unique)
                    if ($nowIps.Count -gt 0) {
                        if (($nowIps -join ',') -ne ($oldIps -join ',')) {
                            & $add 'OK' "DNS for '$($p.Endpoint)' now resolves to $($nowIps -join ', ') (was $($oldIps -join ', '))"
                        } else {
                            & $add 'INFO' "DNS for '$($p.Endpoint)' still resolves to $($nowIps -join ', ') (local DNS cache TTL may still be expiring)"
                        }
                    }
                } catch { $null = $_ }
            }
            if ($r.ProductionOk) { & $add 'OK' "New production '$ProductionId' is available" }
            else { & $add 'WARN' "New production '$ProductionId' status is '$($p.Status)' (expected 'available') - check it" }
            if ($ExpectedEngineVersion) {
                $r.VersionOk = ($p.EngineVersion -eq $ExpectedEngineVersion)
                if ($r.VersionOk) { & $add 'OK' "New production runs $($p.Engine) $($p.EngineVersion) (the green's version)" }
                else { & $add 'WARN' "New production runs $($p.Engine) $($p.EngineVersion) but the green had $ExpectedEngineVersion" }
            } else {
                & $add 'INFO' "New production runs $($p.Engine) $($p.EngineVersion) (green version unknown)"
            }
        } else {
            & $add 'FAIL' "New production '$ProductionId' was NOT found"
        }
    } catch {
        & $add 'WARN' "New production '$ProductionId' could not be checked ($(Get-AwsErrorKind $_))"
    }

    if ($OldBlue) {
        try {
            $o = Get-BGSwResourceDetails -Id $OldBlue.Id -Type $OldBlue.Type
            if ($o) {
                $r.OldBlueExists = $true
                $r.OldBlueStatus = $o.Status
                & $add 'OK' "Old Blue '$($OldBlue.Id)' exists (status: $($o.Status))"
            } else {
                $r.OldBlueExists = $false
                & $add 'WARN' "Old Blue '$($OldBlue.Id)' was not found"
            }
        } catch {
            & $add 'WARN' "Old Blue '$($OldBlue.Id)' could not be checked ($(Get-AwsErrorKind $_))"
        }
        if ($r.OldBlueExists -ne $false) {
            $conn = Get-BGSwMaxConnections -Id $OldBlue.Id -Type $OldBlue.Type -Minutes 5
            $r.Connections = $conn
            if ($before -and $null -ne $before.connectionsBefore) {
                $connBefore = $before.connectionsBefore
                # DBA-17: INFO only - connections on the old endpoint fall to zero over time; zero right after the switchover is normal
                & $add 'INFO' "Connections on the old endpoint: before the switchover $connBefore (max 5 min), now $(if ($null -eq $conn) { 'no data' } else { $conn }) - INFO only"
            }
            if ($null -eq $conn) { & $add 'INFO' "Old Blue connections (CloudWatch, max over 5 min): no data" }
            elseif ($conn -gt 0) { & $add 'INFO' "Old Blue connections (CloudWatch, max over 5 min): $conn - some clients may still use the OLD endpoint" }
            else { & $add 'INFO' "Old Blue connections (CloudWatch, max over 5 min): 0" }
        }
    } else {
        & $add 'WARN' "Old Blue not identified - not checked"
    }

    $prodPart = if ($r.ProductionOk) { "production '$ProductionId' available" } else { "production '$ProductionId' $(if ($r.ProductionStatus) { $r.ProductionStatus } else { 'NOT verified' })" }
    $verPart = if ($r.VersionOk -eq $true) { ", version $($r.ProductionVersion) OK" } elseif ($r.VersionOk -eq $false) { ", version $($r.ProductionVersion) (expected $ExpectedEngineVersion)" } else { "" }
    $r.Summary = "$prodPart$verPart"

    if ($Compact) {
        $color = if ($r.ProductionOk -and $r.VersionOk -ne $false) { 'Green' } else { 'Yellow' }
        Write-Host "    Verify: $($r.Summary)" -ForegroundColor $color
    } else {
        Write-Host ""
        Write-Host "  POST-SWITCHOVER VERIFICATION" -ForegroundColor Cyan
        foreach ($l in $lines) {
            $c = switch ($l.Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } default { 'Gray' } }
            Write-Host ("  [{0,-4}] {1}" -f $l.Level, $l.Text) -ForegroundColor $c
        }
    }
    return $r
}

function Stop-BGSwOldBlue {
    <#
    .DESCRIPTION
    Stops the resolved old Blue: stop-db-instance, or stop-db-cluster for Aurora.
    Returns 'stopping', 'dry-run (not stopped)' or 'stop failed (<kind>): <message>'.
    #>
    param([Parameter(Mandatory = $true)]$OldBlue)
    if ($OldBlue.Type -eq 'cluster') {
        $cmd = @("rds", "stop-db-cluster", "--db-cluster-identifier", $OldBlue.Id, "--profile", $global:AWSProfile)
    } else {
        $cmd = @("rds", "stop-db-instance", "--db-instance-identifier", $OldBlue.Id, "--profile", $global:AWSProfile)
    }
    try {
        Invoke-AWS-WithRetry -Arguments $cmd | Out-Null
        Clear-InstanceCache
        if ($global:DryRun) { return 'dry-run (not stopped)' }
        Write-Log "Stop initiated for old Blue '$($OldBlue.Id)'." -NoConsole
        return 'stopping'
    } catch {
        $kind = Get-AwsErrorKind $_
        $msg = "$($_.Exception.Message)".Trim()
        Write-Log "Stopping old Blue '$($OldBlue.Id)' failed ($kind): $msg" -NoConsole
        if ($kind -eq 'InvalidState') {
            Write-Host "  Hint: RDS may refuse to stop a database that still belongs to a Blue/Green deployment or has read replicas -" -ForegroundColor DarkGray
            Write-Host "  delete the deployment resource first (cleanup wizard) and stop it again." -ForegroundColor DarkGray
        }
        return "stop failed ($kind): $msg"
    }
}

function Invoke-BGSwStopOldBlueWithRetry {
    <#
    .DESCRIPTION
    Priority post-switchover step: stops the old Blue so applications cannot connect to stale data.
    Calls Stop-BGSwOldBlue first; on failure checks whether the old Blue is already stopping/stopped,
    automatically retries transient post-switchover states (e.g. renaming/modifying/backing-up), and
    with -Interactive offers a retry loop ([R] Retry now / [W] Wait & retry / [N] Skip) if it still fails.
    #>
    param(
        [Parameter(Mandatory = $true)]$OldBlue,
        [int]$AutoRetries = 2,
        [int]$RetryDelaySeconds = 20,
        [switch]$Interactive
    )
    $res = Stop-BGSwOldBlue -OldBlue $OldBlue
    if ($res -in @('stopping', 'stopped') -or $res -like 'dry-run*') { return $res }

    $checkAlreadyStopped = {
        try {
            $det = Get-BGSwResourceDetails -Id $OldBlue.Id -Type $OldBlue.Type
            if ($det -and $det.Status) { return [string]$det.Status }
        } catch { Write-RdsIgnored $_ }
        return $null
    }

    $curState = & $checkAlreadyStopped
    if ($curState -in @('stopping', 'stopped')) {
        Write-Host "  Old Blue '$($OldBlue.Id)' is already '$curState'." -ForegroundColor Green
        return $curState
    }

    $isRetryable = ($res -match 'InvalidState|Throttling|Transient|Timeout')
    if ($AutoRetries -gt 0 -and $isRetryable) {
        for ($attempt = 1; $attempt -le $AutoRetries; $attempt++) {
            $stateText = if ($curState) { " (current status: '$curState')" } else { '' }
            Write-Host "  Old Blue '$($OldBlue.Id)' could not be stopped yet$stateText - waiting ${RetryDelaySeconds}s before auto-retry $attempt/$AutoRetries (ESC to skip wait)..." -ForegroundColor Yellow
            $stopKey = Wait-BGSwInterval -Seconds $RetryDelaySeconds
            if ($stopKey -eq 'Escape') { break }
            $curState = & $checkAlreadyStopped
            if ($curState -in @('stopping', 'stopped')) {
                Write-Host "  Old Blue '$($OldBlue.Id)' is now '$curState'." -ForegroundColor Green
                return $curState
            }
            $res = Stop-BGSwOldBlue -OldBlue $OldBlue
            if ($res -in @('stopping', 'stopped') -or $res -like 'dry-run*') { return $res }
            $curState = & $checkAlreadyStopped
            if ($curState -in @('stopping', 'stopped')) { return $curState }
            if ($res -notmatch 'InvalidState|Throttling|Transient|Timeout') { break }
        }
    }

    if (-not $Interactive) { return $res }

    while ($true) {
        Write-Host ""
        Write-Host "  PRIORITY: Old Blue '$($OldBlue.Id)' is STILL RUNNING ($res)!" -ForegroundColor Red
        Write-Host "  Stopping old Blue prevents applications from connecting to stale data." -ForegroundColor Yellow
        $ans = "$(Read-Host "  Retry stopping old Blue '$($OldBlue.Id)'? [R=Retry now (default) / W=Wait ${RetryDelaySeconds}s & retry / N=Leave running]")".Trim()
        if ($ans -match '^(?i)(n|no|s|skip)$') { return $res }
        if ($ans -match '^(?i)(w|wait)$') {
            Write-Host "  Waiting ${RetryDelaySeconds}s before retrying stop of '$($OldBlue.Id)' (ESC to cancel wait)..." -ForegroundColor Cyan
            [void](Wait-BGSwInterval -Seconds $RetryDelaySeconds)
        }
        $curState = & $checkAlreadyStopped
        if ($curState -in @('stopping', 'stopped')) {
            Write-Host "  Old Blue '$($OldBlue.Id)' is now '$curState'." -ForegroundColor Green
            return $curState
        }
        $res = Stop-BGSwOldBlue -OldBlue $OldBlue
        if ($res -in @('stopping', 'stopped') -or $res -like 'dry-run*') { return $res }
    }
}

function Start-PostSwitchoverCleanup {
    <#
    .DESCRIPTION
    Post-switchover cleanup wizard. The old Blue is deleted with ONE delete call that takes the final
    snapshot itself (--final-db-snapshot-identifier; Aurora: the cluster's instances, then
    delete-db-cluster --final-db-snapshot-identifier) - RDS removes the database only after that
    snapshot succeeded. Roles are re-read from AWS first (defense in depth): the wizard refuses to
    touch the current production or anything that is not this deployment's old Blue.
    #>
    param(
        [string]$BGDeploymentId,
        [string]$OldSourceId,
        [string]$OldSourceType,
        [string]$ProductionId
    )

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "  POST-SWITCHOVER CLEANUP WIZARD" -ForegroundColor Green
    Write-Host "========================================" -ForegroundColor Cyan
    if (-not (Assert-WritableProfile 'Post-switchover cleanup')) { Read-Host "Press Enter to continue..." | Out-Null; return }
    if ([string]::IsNullOrWhiteSpace($BGDeploymentId) -or [string]::IsNullOrWhiteSpace($OldSourceId)) {
        Write-Host "Nothing to clean up: the deployment or the old Blue identifier is missing." -ForegroundColor Yellow
        return
    }
    if ($ProductionId -and $OldSourceId -ieq $ProductionId) {
        Write-Host "REFUSED: '$OldSourceId' is the current PRODUCTION identifier - it is never cleaned up." -ForegroundColor Red
        return
    }

    # Defense in depth: the roles come from AWS, not from the caller.
    $fetch = Get-BGSwDeploymentFresh -Identifier $BGDeploymentId
    if (-not $fetch.Ok) {
        Write-Host "REFUSED: the deployment could not be read ($($fetch.Kind): $($fetch.Error)) - roles cannot be verified." -ForegroundColor Red
        return
    }
    if ($null -eq $fetch.Deployment) {
        Write-Host "REFUSED: deployment '$BGDeploymentId' no longer exists - AWS can no longer confirm which database is the old Blue." -ForegroundColor Red
        Write-Host "Check '$OldSourceId' manually and delete it with 'Delete Instance(s)' if it really is the old Blue." -ForegroundColor DarkGray
        return
    }
    $roles = Get-BGSwDeploymentRoles -Deployment $fetch.Deployment
    if ($OldSourceId -ieq $roles.Production.Id) {
        Write-Host "REFUSED: '$OldSourceId' is the current PRODUCTION of this deployment - it is never cleaned up." -ForegroundColor Red
        return
    }
    if (-not $roles.SwitchedOver) {
        Write-Host "REFUSED: the deployment status is $($roles.Status), not SWITCHOVER_COMPLETED - there is no old Blue yet." -ForegroundColor Red
        return
    }
    if ($OldSourceId -ine $roles.Other.Id) {
        Write-Host "REFUSED: '$OldSourceId' is not the old Blue of this deployment (AWS reports '$($roles.Other.Id)')." -ForegroundColor Red
        return
    }
    if ($OldSourceType -and $OldSourceType -ne $roles.Other.Type) {
        Write-Log "Cleanup: caller passed type '$OldSourceType' for '$OldSourceId', AWS reports '$($roles.Other.Type)' - using AWS." -NoConsole
    }

    Write-Host ""
    Write-Host "Old Blue:      $($roles.Other.Id) ($($roles.Other.Label))" -ForegroundColor Yellow
    Write-Host "Production:    $($roles.Production.Id) (never touched)" -ForegroundColor Green
    Write-Host "BG Deployment: $BGDeploymentId" -ForegroundColor Yellow
    Write-Host ""

    $cleanupOptions = @(
        "Delete the old Blue now (final snapshot by default) + delete the Blue/Green deployment resource",
        "Delete the Blue/Green deployment resource only (keep the old Blue for later)",
        "Skip cleanup for now"
    )
    while ($true) {
        $res = Resolve-MenuResult -Result (Show-Menu -Title "Post-Switchover Cleanup - old Blue '$($roles.Other.Id)', production '$($roles.Production.Id)'" -Options $cleanupOptions) -Count $cleanupOptions.Count
        if ($res.Action -ne 'Refresh') { break }
    }
    if ($res.Action -ne 'Selected' -or $res.Index -eq 2) {
        Write-Host "Cleanup deferred. Remember to clean up the old resources later!" -ForegroundColor Yellow
        Write-Host "  - Old Blue:      $($roles.Other.Id)" -ForegroundColor DarkGray
        Write-Host "  - BG Deployment: $BGDeploymentId" -ForegroundColor DarkGray
        Write-Log "POST-SWITCHOVER CLEANUP DEFERRED: OldBlue=$($roles.Other.Id), BGDeployment=$BGDeploymentId" -NoConsole
        return
    }
    if ($res.Index -eq 0) {
        Invoke-BGSwDeleteOldBlue -BGDeploymentId $BGDeploymentId -Roles $roles | Out-Null
        return
    }

    # 1: deployment resource only
    Write-Host ""
    Write-Host "Deleting the Blue/Green deployment resource does not touch any database; '$($roles.Other.Id)' stays." -ForegroundColor White
    Write-Host "Note: AWS may lift the old Blue's read-only protection when the deployment is deleted - make sure no application still writes to it." -ForegroundColor DarkGray
    $confirmName = if ($fetch.Deployment.BlueGreenDeploymentName) { [string]$fetch.Deployment.BlueGreenDeploymentName } else { $BGDeploymentId }
    if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources @($confirmName))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        return
    }
    if (Remove-BGSwDeploymentResource -BGDeploymentId $BGDeploymentId -Status $roles.Status) {
        Write-Host "The old Blue '$($roles.Other.Id)' remains for a later cleanup (it can be deleted with 'Delete Instance(s)')." -ForegroundColor Yellow
        Write-BGSwAutoStartReminder
        Invoke-BGReadReplicaPromptAfterCleanup -PrimaryId $roles.Production.Id -BGDeploymentId $BGDeploymentId
    }
}

function Invoke-BGSwAfterSwitchoverInteractive {
    <#
    .DESCRIPTION
    Single switchover, after SWITCHOVER_COMPLETED: resolve the old Blue (refusing any fallback),
    verification checklist + tags, offer the stop (default Yes) and the cleanup wizard.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$BGDeploymentId,
        [Parameter(Mandatory = $true)][string]$PreSwitchoverSourceId,
        [string]$ProductionType = 'db',
        [string]$ExpectedEngineVersion,
        [Nullable[bool]]$AutoStopOldBlue = $null
    )
    Write-Host ""
    Write-Host "  Switchover completed: '$PreSwitchoverSourceId' is now served by the former Green (new production)." -ForegroundColor Green
    Write-Log "Switchover completed for $BGDeploymentId ('$PreSwitchoverSourceId')." -NoConsole
    $why = $null
    $old = Resolve-BGOldBlueTarget -BGDeploymentId $BGDeploymentId -PreSwitchoverSourceId $PreSwitchoverSourceId -Reason ([ref]$why)
    # W-2: the result is kept - a failed verification must stop the old Blue from being offered for a stop
    $verify = Invoke-BGSwPostSwitchoverVerification -BGDeploymentId $BGDeploymentId -ProductionId $PreSwitchoverSourceId -ProductionType $ProductionType -ExpectedEngineVersion $ExpectedEngineVersion -OldBlue $old
    $verifyOk = ($verify.ProductionOk -and $verify.VersionOk -ne $false)
    if (-not $old) {
        Write-Host ""
        Write-Host "  Stop and cleanup of the old Blue were skipped (see above). Clean up later via 'Delete Blue/Green Deployment'." -ForegroundColor Yellow
        Write-BGSwAutoStartReminder
        return
    }

    Write-Host ""
    $kindText = if ($old.Type -eq 'cluster') { 'Aurora cluster' } else { 'DB instance' }
    if (-not $verifyOk) {
        # W-2: verification did not pass - never auto-stop blindly; explicit typed name required
        if ($AutoStopOldBlue -eq $true) {
            Write-Host "  Auto-stop skipped because post-switchover verification did NOT pass." -ForegroundColor Red
        }
        $stopOld = "$(Read-Host "Verification did NOT pass. Type the name '$($old.Id)' to stop the old Blue anyway, or press Enter to leave it running")".Trim()
        $doStop = ($stopOld -ceq $old.Id)
    } elseif ($AutoStopOldBlue -eq $true) {
        Write-Host "  PRIORITY STEP: Auto-stopping old Blue '$($old.Id)' ($kindText) as selected before switchover..." -ForegroundColor Cyan
        $doStop = $true
    } elseif ($AutoStopOldBlue -eq $false) {
        Write-Host "  Auto-stop was declined before switchover - old Blue '$($old.Id)' left running." -ForegroundColor Yellow
        $doStop = $false
    } elseif ((Get-ProfileEnvironmentClass) -eq 'PROD') {
        # SEC-9: on PROD stopping the old Blue (the former production database) is never a bare Enter
        Write-Host "  PRIORITY STEP: Stop old Blue '$($old.Id)' ($kindText) so applications cannot connect to the old database." -ForegroundColor Cyan
        $stopOld = "$(Read-Host "PROD: type the name '$($old.Id)' to stop the old Blue ($kindText), or press Enter to leave it running")".Trim()
        $doStop = ($stopOld -ceq $old.Id)
    } else {
        Write-Host "  PRIORITY STEP: Stop old Blue '$($old.Id)' ($kindText) so applications cannot connect to the old database." -ForegroundColor Cyan
        $stopOld = "$(Read-Host "Stop the old Blue '$($old.Id)' ($kindText) now? (Y/n)")".Trim()
        $doStop = ($stopOld -notmatch '^(?i)(n|no)$')
    }
    if ($doStop) {
        $stopRes = Invoke-BGSwStopOldBlueWithRetry -OldBlue $old -Interactive
        $c = if ($stopRes -in @('stopping', 'stopped')) { 'Green' } elseif ($stopRes -like 'dry-run*') { 'Magenta' } else { 'Red' }
        Write-Host "  Old Blue '$($old.Id)': $stopRes" -ForegroundColor $c
        Write-BGSwAutoStartReminder
    } else {
        Write-Host "  Old Blue '$($old.Id)' left running (and costing) - applications may still connect to it; stop or delete it ASAP." -ForegroundColor Yellow
    }

    Write-Host ""
    $cleanup = "$(Read-Host "Run the post-switchover cleanup wizard now (delete the old Blue with a final snapshot / the Blue/Green resource)? (y/N)")".Trim()
    if ($cleanup -match '^(?i)(y|yes)$') {
        Start-PostSwitchoverCleanup -BGDeploymentId $BGDeploymentId -OldSourceId $old.Id -OldSourceType $old.Type -ProductionId $PreSwitchoverSourceId
    }
}

function Invoke-Switchover-Interactive {
    if (-not (Assert-WritableProfile 'Blue/Green switchover')) { Read-Host "Press Enter to menu..." | Out-Null; return }
    $picked = Select-BGSwDeployment -Title "Select Deployment to PROMOTE (Switchover)" -ShowReadiness
    if (-not $picked) { return }
    $picked = @($picked)[0]
    $bgId = [string]$picked.BlueGreenDeploymentIdentifier

    # Fresh state (the list may be up to a minute old)
    $fetch = Get-BGSwDeploymentFresh -Identifier $bgId -Attempts 2 -DelaySeconds 3
    if (-not $fetch.Ok) {
        Write-Host "Could not read deployment '$bgId' ($($fetch.Kind)): $($fetch.Error)" -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    if ($null -eq $fetch.Deployment) {
        Write-Host "Deployment '$bgId' no longer exists." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $bgObj = $fetch.Deployment
    $bgName = [string]$bgObj.BlueGreenDeploymentName
    $roles = Get-BGSwDeploymentRoles -Deployment $bgObj
    $sourceId = $roles.Source.Id
    $targetId = $roles.Target.Id
    if ($roles.SwitchedOver) {
        Write-Host "Deployment '$bgName' is already switched over (production: '$($roles.Production.Id)', old Blue: '$($roles.Other.Id)')." -ForegroundColor Yellow
        Write-Host "Use 'Delete Blue/Green Deployment' to clean up." -ForegroundColor DarkGray
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    if ([string]::IsNullOrWhiteSpace($sourceId) -or [string]::IsNullOrWhiteSpace($targetId)) {
        Write-Host "Deployment '$bgName' has no Source/Target - cannot switch over." -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    Show-Header
    $wantAutoStopOldBlue = Read-InstOpsYesNo -Prompt "Automatically stop the old Blue ('$sourceId') right after switchover completes? [Y/n] (default: yes)" -Default $true
    Write-Host ""
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  PRE-SWITCHOVER CHECKLIST" -ForegroundColor Cyan
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  Deployment:                $bgName ($bgId)" -ForegroundColor White
    Write-Host "  PRODUCTION (Blue/Source):  $sourceId  [$($roles.Source.Label)]" -ForegroundColor White
    Write-Host "  GREEN (Target):            $targetId  [$($roles.Target.Label)]" -ForegroundColor White
    Write-Host ""

    # --- R1: the shared check list (the batch flow uses the same function) ---
    Write-Host "  Pre-switchover checks:" -ForegroundColor Cyan
    $rows = @(Get-BGSwPreSwitchoverChecks -Deployment $bgObj)
    foreach ($r in $rows) {
        $rowColor = switch ($r.Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } 'BLOCKED' { 'Yellow' } default { 'Red' } }
        Write-Host ("    [{0,-7}] {1,-24} {2}" -f $r.Status, $r.Name, $r.Detail) -ForegroundColor $rowColor
    }
    $checksTotal = $rows.Count
    $checksPassed = @($rows | Where-Object { $_.Status -eq 'PASS' -or $_.Status -eq 'WARN' }).Count
    $critical = @(Get-BGSwBlockingChecks -Rows $rows | ForEach-Object { "$($_.Name): $($_.Detail)" })
    $lagRow = @($rows | Where-Object { $_.Id -eq 'lag' })[0]
    $lag = $lagRow.Lag
    $greenVersion = [string](@($rows | Where-Object { $_.Id -eq 'versions' })[0].Data.TargetVersion)
    $lagBlocked = ($lagRow.Status -eq 'BLOCKED')
    $firstBlockingIds = @(Get-BGSwBlockingChecks -Rows $rows | ForEach-Object { $_.Id })

    # --- Replica lag above 1 s: re-check / wait / abort ---
    $mode = 'confirm'
    $lagUnknown = ($lagRow.Status -eq 'UNKNOWN')
    if ($lagBlocked -or $lagUnknown) {
        Write-Host ""
        if ($lagBlocked) { Write-Host "  Switchover blocked - the replica lag must drop to <= 1 s." -ForegroundColor Yellow }
        else { Write-Host "  The replica lag is UNKNOWN (no fresh datapoint) and cannot be trusted. Get a fresh measurement first:" -ForegroundColor Yellow }
        Write-Host "  [R] Re-check now" -ForegroundColor Cyan
        Write-Host "  [W] Wait (check every 10 s) and switch over AUTOMATICALLY when the lag is <= 1 s" -ForegroundColor Cyan
        if ($lagUnknown) { Write-Host "  [F] Continue without a fresh measurement (the summary then needs FORCE)" -ForegroundColor DarkYellow }
        Write-Host "  [A] Abort" -ForegroundColor Red
        Write-Host ""
        $lagChoice = "$(Read-Host '  Choice [R/W/A]')".Trim().ToUpper()
        if ($lagChoice -eq 'W') {
            $mode = 'wait'
        } elseif ($lagChoice -eq 'F' -and $lagUnknown) {
            # DBA-6: the operator goes on with the unknown lag; the critical summary below (the lag row) asks for FORCE
        } elseif ($lagChoice -eq 'R') {
            $lag = Get-BGSwLagInfo -Deployment $bgObj -LookbackMinutes 5
            if ((Get-BGSwLagGate -Lag $lag) -eq 'READY') {
                Write-Host "  Replica lag: $($lag.Text) - OK" -ForegroundColor Green
                $checksPassed++
            } else {
                Write-Host "  Replica lag: $($lag.Text) - still too high or not fresh, switchover blocked" -ForegroundColor Red
                $critical += "replica lag $($lag.Text)"
            }
        } else {
            Write-Host "  Switchover aborted." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
    }

    # --- Summary ---
    Write-Host ""
    Write-Host "  ---------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  Result: $checksPassed/$checksTotal checks passed" -NoNewline
    if ($critical.Count -gt 0) {
        Write-Host " - CRITICAL: $($critical -join '; ')" -ForegroundColor Red
        if ($mode -eq 'wait') {
            Write-Host "  The status and tasks are re-checked after the wait: the switchover only starts when the deployment" -ForegroundColor Yellow
            Write-Host "  is AVAILABLE with all tasks COMPLETED." -ForegroundColor Yellow
        } else {
            Write-Host ""
            Write-Host "  Some critical checks failed. The switchover will probably fail or be rolled back." -ForegroundColor Red
            $override = "$(Read-Host "  Type 'FORCE' to proceed anyway, or press Enter to abort")".Trim()
            if ($override -cne "FORCE") {
                Write-Host "  Switchover aborted." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..." | Out-Null
                return
            }
            Write-AuditLog -Arguments @("rds", "switchover-blue-green-deployment", "--blue-green-deployment-identifier", $bgId) -Result 'INFO' -Message "Switchover critical checks overridden with FORCE: $($critical -join '; ')"
        }
    } else {
        Write-Host " - ALL OK" -ForegroundColor Green
    }

    # --- Timeout first (before any lag waiting), then the max wait, then the typed confirmation ---
    Write-Host ""
    $timeout = Read-BGSwSwitchoverTimeout
    if ($null -eq $timeout) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $retrySet = Read-BGSwRollbackRetrySettings
    if ($null -eq $retrySet) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $maxWaitMin = 0
    if ($mode -eq 'wait') {
        $maxWaitMin = Read-BGSwIntegerInRange -Prompt "Maximum time to wait for the replica lag, in minutes" -Min 1 -Max 720 -Default 30
        if ($null -eq $maxWaitMin) {
            Write-Host "Operation cancelled." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        Write-Host ""
        Write-Host "  After the confirmation below the tool checks the replica lag every 10 s for up to $maxWaitMin min and" -ForegroundColor Cyan
        Write-Host "  starts the switchover WITHOUT another prompt as soon as a fresh lag <= 1 s is seen and the deployment" -ForegroundColor Cyan
        Write-Host "  is still AVAILABLE with all tasks COMPLETED. ESC aborts the wait." -ForegroundColor Cyan
    }
    Write-Host "  Switchover timeout: $timeout s" -ForegroundColor White
    Write-Host "  Auto-stop old Blue after switchover: $(if ($wantAutoStopOldBlue) { 'YES (automatic with retry)' } else { 'NO (leave running)' })" -ForegroundColor $(if ($wantAutoStopOldBlue) { 'Cyan' } else { 'Yellow' })
    if ($retrySet.Retries -gt 0) { Write-Host "  If AWS rolls the switchover back: up to $($retrySet.Retries) retries, $($retrySet.DelaySeconds / 60) min apart (each after a fresh check, replica lag <= 1 s and a 60 s countdown)." -ForegroundColor White }
    # R2 restore point: asked here, with the other confirmation questions; taken right before the switchover (after any lag wait)
    $snapOnProd = ((Get-ProfileEnvironmentClass) -eq 'PROD')
    $wantPreSnap = Read-InstOpsYesNo -Prompt $(if ($snapOnProd) { "Create a snapshot of '$sourceId' before the switchover? [Y/n] (PROD: default yes)" } else { "Create a snapshot of '$sourceId' before the switchover? (y/N)" }) -Default $snapOnProd
    if ($wantPreSnap) {
        $quotaOk = if ($sourceType -eq 'cluster') { Confirm-SnapshotQuota -ClusterSlots 1 } else { Confirm-SnapshotQuota -InstanceSlots 1 }
        if (-not $quotaOk) {
            Write-Host "Operation cancelled (manual snapshot quota)." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
    }
    Show-RdsPlannedCommand -Arguments @("rds", "switchover-blue-green-deployment", "--blue-green-deployment-identifier", $bgId, "--switchover-timeout", "$timeout") -Label 'Switchover command'
    if (-not (Confirm-CriticalAction -Action 'PROMOTE' -Resources @($sourceId))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    if ($mode -eq 'wait') {
        if ($global:DryRun) {
            Write-Host "[DRY-RUN] A real run waits here up to $maxWaitMin min for a fresh replica lag <= 1 s (every 10 s), re-checks the deployment and then switches over." -ForegroundColor Magenta
        } else {
            $totalWaitSec = $maxWaitMin * 60
            $elapsedSoFar = 0.0
            $forceLagBypass = $false
            while ($true) {
                $remainingSec = [math]::Max(1, [int][math]::Ceiling($totalWaitSec - $elapsedSoFar))
                $w = Wait-BGSwReplicaLag -Deployment $bgObj -MaxWaitSeconds $remainingSec -ElapsedOffsetSeconds ([int][math]::Floor($elapsedSoFar))
                if ($w.PSObject.Properties['ElapsedSeconds'] -and $null -ne $w.ElapsedSeconds) {
                    $elapsedSoFar += [double]$w.ElapsedSeconds
                }
                if ($w.Result -eq 'READY') { break }
                if ($w.Result -eq 'ABORTED') {
                    $lastText = if ($w.LastLag -and $w.LastLag.PSObject.Properties['Text'] -and $w.LastLag.Text) { [string]$w.LastLag.Text } elseif ($w.LastLag -and $null -ne $w.LastLag.Value) { "$($w.LastLag.Value)s" } else { 'no fresh data' }
                    Write-Host ""
                    Write-Host "  Wait paused (ESC pressed). Last replica lag: $lastText" -ForegroundColor Yellow
                    Write-Host "  [C] Stay here, keep all settings, and re-check replica lag (DEFAULT)" -ForegroundColor Cyan
                    Write-Host "  [F] Force switchover NOW (bypass script's <= 1 s lag gate; AWS still enforces timeout)" -ForegroundColor DarkYellow
                    Write-Host "  [M] Abort and return to main menu" -ForegroundColor Red
                    $escChoice = "$(Read-Host '  Choice [C/F/M] (Enter = C)')".Trim().ToUpper()
                    if ($escChoice -eq 'M') {
                        Write-Host "  Wait aborted - the switchover was NOT started." -ForegroundColor Yellow
                        Write-Log "Switchover of $bgId not started: lag wait aborted by operator." -NoConsole
                        Read-Host "Press Enter to menu..." | Out-Null
                        return
                    }
                    if ($escChoice -eq 'F') {
                        Write-Host ""
                        Write-Host "  Note: AWS CLI 'switchover-blue-green-deployment' has no --force flag." -ForegroundColor Yellow
                        Write-Host "  This bypasses only the script's CloudWatch replica-lag gate (<= 1 s) and starts the switchover now." -ForegroundColor Yellow
                        Write-Host "  AWS will still wait for replication to catch up within the $timeout s timeout (or roll back)." -ForegroundColor Yellow
                        $forceWord = "$(Read-Host "  Type 'FORCE' to start switchover now despite replica lag, or press Enter to resume waiting")".Trim()
                        if ($forceWord -ceq 'FORCE') {
                            Write-AuditLog -Arguments @("rds", "switchover-blue-green-deployment", "--blue-green-deployment-identifier", $bgId) -Result 'INFO' -Message "Switchover lag wait bypassed with FORCE (last lag: $lastText)"
                            if ($firstBlockingIds -notcontains 'lag') { $firstBlockingIds += 'lag' }
                            $forceLagBypass = $true
                            break
                        }
                        Write-Host "  Resuming replica lag wait (all settings preserved)..." -ForegroundColor Cyan
                        continue
                    }
                    Write-Host "  Resuming replica lag wait (all settings preserved)..." -ForegroundColor Cyan
                    continue
                }
                switch ($w.Result) {
                    'BROKEN'  { Write-Host "  Replication is NOT running (ReplicaLag -1) - waiting cannot fix it. The switchover was NOT started." -ForegroundColor Red }
                    'MAXWAIT' { Write-Host "  Maximum wait of $maxWaitMin min reached - the replica lag is still $($w.LastLag.Value)s. The switchover was NOT started." -ForegroundColor Yellow }
                    default   { Write-Host "  No fresh replica-lag data during the whole wait - the switchover was NOT started (never switching over blindly)." -ForegroundColor Yellow }
                }
                Write-Log "Switchover of $bgId not started: lag wait ended with $($w.Result)." -NoConsole
                Read-Host "Press Enter to menu..." | Out-Null
                return
            }
            $re = Get-BGSwDeploymentFresh -Identifier $bgId -Attempts 3 -DelaySeconds 3
            $abort = $null
            if (-not $re.Ok) { $abort = "the deployment could not be re-checked ($($re.Kind): $($re.Error))" }
            elseif ($null -eq $re.Deployment) { $abort = "the deployment no longer exists" }
            elseif ([string]$re.Deployment.Status -ne 'AVAILABLE') { $abort = "the deployment status is now $($re.Deployment.Status)" }
            elseif (-not (Test-BGSwTasksComplete $re.Deployment)) { $abort = "not all deployment tasks are COMPLETED" }
            if ($abort) {
                Write-Host "  Cannot start switchover: $abort - the switchover was NOT started." -ForegroundColor Red
                Read-Host "Press Enter to menu..." | Out-Null
                return
            }
            if ($forceLagBypass) {
                Write-Host "  Deployment is AVAILABLE - starting switchover now (replica lag gate bypassed with FORCE)." -ForegroundColor Yellow
            } else {
                Write-Host "  Replica lag <= 1 s and the deployment is AVAILABLE." -ForegroundColor Green
                # DBA-8: a visible countdown; ESC cancels it (logged). The wait itself was the confirmation - nothing is retyped.
                if (Wait-BGSwCountdown -Seconds 60 -Label 'Switchover starts automatically') {
                    Write-Log "Automatic switchover of $bgId cancelled with ESC during the countdown." -NoConsole
                    Write-Host "  Cancelled (ESC) - the switchover was NOT started." -ForegroundColor Yellow
                    Read-Host "Press Enter to menu..." | Out-Null
                    return
                }
                Write-Host "  Starting the switchover automatically." -ForegroundColor Green
            }
        }
    }

    # R4: the commands of this switchover (dry run) go into its runbook
    Reset-RdsRunbook
    # R2 restore point: PROD default yes. Created and waited for BEFORE the checks below, which therefore run after it.
    $preSnap = ''
    if ($wantPreSnap) {
        $preSnap = New-BGSwPreSwitchSnapshotName -Id $sourceId
        $isClusterSrc = ($roles.Source.Type -eq 'cluster')
        $snapArgs = if ($isClusterSrc) { @('rds', 'create-db-cluster-snapshot', '--db-cluster-identifier', $sourceId, '--db-cluster-snapshot-identifier', $preSnap, '--profile', $global:AWSProfile) } else { @('rds', 'create-db-snapshot', '--db-instance-identifier', $sourceId, '--db-snapshot-identifier', $preSnap, '--profile', $global:AWSProfile) }
        Show-RdsPlannedCommand -Arguments $snapArgs -Label 'Restore point'
        try {
            Invoke-AWS-WithRetry -Arguments $snapArgs | Out-Null
        } catch {
            Write-Host "  The restore point could not be created ($(Get-AwsErrorKind $_)) - the switchover was NOT started." -ForegroundColor Red
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        if (-not $global:DryRun -and -not (Wait-InstOpsSnapshotsAvailable -Snapshots @([PSCustomObject]@{ Name = $preSnap; IsCluster = $isClusterSrc }))) {
            Write-Host "  The restore point '$preSnap' is not available yet - the switchover was NOT started." -ForegroundColor Red
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        Write-Host "  Restore point: $preSnap" -ForegroundColor Green
    }

    # DBA-7: the same checks again, right before the switchover command. Anything that became blocking since the
    # first look stops it; a check the operator overrode with FORCE is not raised again (only new blocking rows count).
    $fresh2 = Get-BGSwDeploymentFresh -Identifier $bgId -Attempts 2 -DelaySeconds 3
    if (-not $fresh2.Ok -or $null -eq $fresh2.Deployment) {
        Write-Host "  The deployment could not be re-read before the switchover - nothing was started." -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $rows2 = @(Get-BGSwPreSwitchoverChecks -Deployment $fresh2.Deployment)
    $checkLagAfterSnap = ($wantPreSnap -and -not $global:DryRun)
    $newBlocking = @(Get-BGSwBlockingChecks -Rows $rows2 | Where-Object { ($checkLagAfterSnap -or $_.Id -ne 'lag') -and $firstBlockingIds -notcontains $_.Id })
    if ($newBlocking.Count -gt 0) {
        Write-Host "  Checks changed since the first look - the switchover was NOT started:" -ForegroundColor Red
        foreach ($nb in $newBlocking) { Write-Host "    [$($nb.Status)] $($nb.Name): $($nb.Detail)" -ForegroundColor Red }
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    $statePath = Save-BGSwSwitchoverState -BGDeploymentId $bgId -SourceId $sourceId -SourceType $roles.Source.Type -TargetId $targetId -TargetType $roles.Target.Type -PreSnapshot $preSnap
    if (-not $statePath) {
        Write-Host "  The state before the switchover could not be saved (logs folder) - the switchover was NOT started." -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    Write-Host "  State before the switchover saved: $statePath" -ForegroundColor DarkGray
    Write-Log "Starting switchover of '$bgName' ($bgId), production '$sourceId', timeout $timeout s..." -ForegroundColor Green
    try {
        Invoke-AWS-WithRetry -Arguments @("rds", "switchover-blue-green-deployment", "--blue-green-deployment-identifier", $bgId, "--switchover-timeout", "$timeout", "--profile", $global:AWSProfile) | Out-Null
    } catch {
        Write-Log "Switchover could not be started ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    Clear-InstanceCache
    Clear-BGDeploymentsCache

    if ($global:DryRun) {
        Write-Host ""
        Write-Host "[DRY-RUN] The switchover was NOT started. A real run would now:" -ForegroundColor Magenta
        Write-Host "  - poll the deployment every 15 s for up to $($timeout + 300) s (stop on failure / rollback)" -ForegroundColor Magenta
        if ($retrySet.Retries -gt 0) { Write-Host "  - after a rollback by AWS: up to $($retrySet.Retries) retries, $($retrySet.DelaySeconds / 60) min apart (fresh check, lag <= 1 s, 60 s countdown)" -ForegroundColor Magenta }
        Write-Host "  - verify the new production '$sourceId'" -ForegroundColor Magenta
        Write-Host "  - $(if ($wantAutoStopOldBlue) { 'automatically stop the old Blue (with retry) and offer the cleanup wizard' } else { 'leave the old Blue running and offer the cleanup wizard' })" -ForegroundColor Magenta
        $runbookPath = Save-RdsRunbook -Title "switchover $bgName" -Checks $rows -StatePath $statePath
        Write-Host "  Runbook written: $runbookPath" -ForegroundColor Magenta
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    Write-Log "Switchover started for $bgId - waiting for completion..." -ForegroundColor Cyan
    $item = [PSCustomObject]@{ BGId = $bgId; BGName = $bgName; FirstBlockingIds = $firstBlockingIds; Attempts = 1; RetryNote = ''; SwitchoverError = '' }
    Wait-BGSwSwitchoverCompletion -Items @($item) -TimeoutSeconds $timeout
    if ($retrySet.Retries -gt 0) {
        $lagMax = if ($maxWaitMin -gt 0) { $maxWaitMin * 60 } else { 1800 }
        Invoke-BGSwRollbackRetry -Items @($item) -TimeoutSeconds $timeout -Retries $retrySet.Retries -DelaySeconds $retrySet.DelaySeconds -LagMaxSeconds $lagMax
    }
    Clear-InstanceCache
    Clear-BGDeploymentsCache
    Write-Log "Switchover of $bgId ended with $($item.FinalStatus) $($item.StatusDetails)" -NoConsole
    if ($item.FinalStatus -eq 'SWITCHOVER_COMPLETED') {
        try { Send-BGNotification -Title 'Blue/Green Switchover Completed' -Message "Deployment '$bgName' ($sourceId) switched over successfully." -Status 'SWITCHOVER_COMPLETED' -Async } catch { Write-RdsIgnored $_ }
    } elseif ($item.FinalStatus -in @('ROLLED_BACK', 'SWITCHOVER_FAILED', 'INVALID_CONFIGURATION', 'TIMED_OUT')) {
        try { Send-BGNotification -Title "Switchover $($item.FinalStatus)" -Message "Deployment '$bgName' ($sourceId) ended with $($item.FinalStatus)." -Status 'SWITCHOVER_FAILED' -Async } catch { Write-RdsIgnored $_ }
    }

    switch ($item.FinalStatus) {
        'SWITCHOVER_COMPLETED' {
            Invoke-BGSwAfterSwitchoverInteractive -BGDeploymentId $bgId -PreSwitchoverSourceId $sourceId -ProductionType $roles.Source.Type -ExpectedEngineVersion $greenVersion -AutoStopOldBlue $wantAutoStopOldBlue
        }
        'ROLLED_BACK' {
            Write-Host ""
            Show-BGSwOutcomeCheck -BGDeploymentId $bgId -ProductionId $sourceId -ProductionType $roles.Source.Type
            Write-Host "  The switchover timed out and was rolled back by AWS$(if ($item.Attempts -gt 1) { " ($($item.Attempts) attempts)" }) - '$sourceId' is still the production (Blue)." -ForegroundColor Red
            if ($item.StatusDetails) { Write-Host "  Details: $($item.StatusDetails)" -ForegroundColor Yellow }
            if ($item.RetryNote) { Write-Host "  Retry: $($item.RetryNote)" -ForegroundColor Yellow }
            Write-Host "  Check the replica lag / long-running transactions and retry, possibly with a longer timeout." -ForegroundColor Yellow
        }
        'SWITCHOVER_FAILED' {
            Write-Host ""
            Show-BGSwOutcomeCheck -BGDeploymentId $bgId -ProductionId $sourceId -ProductionType $roles.Source.Type
            Write-Host "  AWS reports SWITCHOVER_FAILED." -ForegroundColor Red
            Write-Host "  Details: $(if ($item.StatusDetails) { $item.StatusDetails } else { '(no StatusDetails)' })" -ForegroundColor Yellow
            Write-Host "  Check the deployment and the RDS events before retrying. Nothing was stopped or deleted." -ForegroundColor Yellow
        }
        'INVALID_CONFIGURATION' {
            Write-Host ""
            Show-BGSwOutcomeCheck -BGDeploymentId $bgId -ProductionId $sourceId -ProductionType $roles.Source.Type
            Write-Host "  AWS reports INVALID_CONFIGURATION." -ForegroundColor Red
            Write-Host "  Details: $(if ($item.StatusDetails) { $item.StatusDetails } else { '(no StatusDetails)' })" -ForegroundColor Yellow
        }
        'STOPPED_WAITING' {
            Write-Host "  The old Blue was not stopped and no cleanup was offered - do it later via 'Delete Blue/Green Deployment'." -ForegroundColor Yellow
        }
        'TIMED_OUT' {
            Write-Host ""
            Write-Host "  The switchover did not finish within $($timeout + 300) s (last status: $($item.LastStatus))." -ForegroundColor Yellow
            Write-Host "  Follow it in 'Monitor Deployment Status'. The old Blue was not stopped." -ForegroundColor Yellow
        }
        default {
            Write-Host ""
            Write-Host "  The deployment ended in state $($item.FinalStatus): $($item.StatusDetails). Check it in the console." -ForegroundColor Yellow
            if ($item.SwitchoverError) { Write-Host "  Error: $($item.SwitchoverError)" -ForegroundColor Red }
        }
    }
    Read-Host "Press Enter to menu..." | Out-Null
}

