# --- BLUE/GREEN: SHARED HELPERS (monitor, switchover, delete, cleanup) ---
# Every helper of this area carries the 'BGSw' infix so it can never collide with (and silently
# override) a helper of another area - the build concatenates all parts into one script.

function ConvertTo-BGSwUtcDate {
    <#
    .DESCRIPTION
    JSON dates stay strings on PowerShell 5.1 but become DateTime on 7 (Local or Utc kind).
    Returns a UTC DateTime, or $null when the value cannot be parsed. AWS times without an offset are UTC.
    #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    $dto = [System.DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([System.DateTimeOffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dto)) {
        return $dto.UtcDateTime
    }
    return $null
}

function Format-BGSwDuration {
    param([double]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $ts = [timespan]::FromSeconds([math]::Floor($Seconds))
    return ("{0:d2}:{1:d2}:{2:d2}" -f [int][math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
}

function Get-BGSwMemberRef {
    <#
    .DESCRIPTION
    Normalises a Blue/Green Source/Target (or SwitchoverDetails member) ARN through Get-RdsArnInfo.
    Returns Id, Type ('db' or 'cluster' - Aurora Blue/Green deployments use cluster ARNs), Arn,
    ArnType (the raw ARN resource type, e.g. 'cluster-endpoint' for endpoint members) and Label.
    #>
    param([string]$Arn)
    $info = Get-RdsArnInfo -Arn $Arn
    $type = if ($info.Type -eq 'cluster') { 'cluster' } else { 'db' }
    $label = if ($type -eq 'cluster') { 'Aurora cluster' } else { 'DB instance' }
    return [PSCustomObject]@{ Id = [string]$info.Id; Type = $type; Arn = $Arn; ArnType = $info.Type; Label = $label }
}

function Get-BGSwDeploymentRoles {
    <#
    .DESCRIPTION
    Who is who in a Blue/Green deployment, derived from its status:
      SWITCHOVER_COMPLETED -> Target is the PRODUCTION, Source is the OLD BLUE (renamed, e.g. <name>-old1)
      otherwise            -> Source is the PRODUCTION, Target is the GREEN
    RolesCertain is $false while a switchover is running / failed / is invalid / the deployment is being deleted:
    nothing may be deleted on such a guess.
    #>
    param([Parameter(Mandatory = $true)]$Deployment)
    $status = [string]$Deployment.Status
    $src = Get-BGSwMemberRef -Arn ([string]$Deployment.Source)
    $tgt = Get-BGSwMemberRef -Arn ([string]$Deployment.Target)
    $switched = ($status -eq 'SWITCHOVER_COMPLETED')
    # W-5: INVALID_CONFIGURATION (e.g. after a manual promote) does not say which side is which - roles are not certain
    $certain = @('SWITCHOVER_COMPLETED', 'AVAILABLE', 'PROVISIONING') -contains $status
    if ($switched) { $prod = $tgt; $other = $src; $otherRole = 'OLD BLUE' }
    else { $prod = $src; $other = $tgt; $otherRole = 'GREEN' }
    return [PSCustomObject]@{
        Status       = $status
        SwitchedOver = $switched
        RolesCertain = $certain
        Source       = $src
        Target       = $tgt
        Production   = $prod
        Other        = $other
        OtherRole    = $otherRole
        IsCluster    = ($src.Type -eq 'cluster' -or $tgt.Type -eq 'cluster')
    }
}

function Get-BGSwGreenNotReady {
    <#
    .DESCRIPTION
    AVAILABLE on the deployment only means the green resources were CREATED; the green instance may still be in
    'storage-initialization' etc. Returns $null when every green instance is 'available', otherwise a short text
    (also when the check fails - never a false "ready").
    #>
    param([Parameter(Mandatory = $true)]$Deployment)
    try {
        $tgt = Get-BGSwMemberRef -Arn ([string]$Deployment.Target)
        $states = @()
        if ($tgt.Type -eq 'cluster') {
            $c = Invoke-AwsJson -Arguments @('rds', 'describe-db-clusters', '--db-cluster-identifier', $tgt.Id, '--profile', $global:AWSProfile)
            $states += @(@($c.DBClusters) | Where-Object { $_ } | ForEach-Object { "$($_.DBClusterIdentifier): $($_.Status)" })
            $i = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--filters', "Name=db-cluster-id,Values=$($tgt.Id)", '--profile', $global:AWSProfile)
            $states += @(@($i.DBInstances) | Where-Object { $_ } | ForEach-Object { "$($_.DBInstanceIdentifier): $($_.DBInstanceStatus)" })
        } else {
            $i = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--db-instance-identifier', $tgt.Id, '--profile', $global:AWSProfile)
            $states += @(@($i.DBInstances) | Where-Object { $_ } | ForEach-Object { "$($_.DBInstanceIdentifier): $($_.DBInstanceStatus)" })
        }
        if ($states.Count -eq 0) { return 'green instance not returned' }
        $bad = @($states | Where-Object { $_ -notmatch ': available$' })
        if ($bad.Count -gt 0) { return ($bad -join '; ') }
        return $null
    } catch {
        return "green readiness check failed: $($_.Exception.Message)"
    }
}

function Get-BGSwDeploymentFresh {
    <#
    .DESCRIPTION
    Fresh (uncached) describe of one deployment with a few retries on transient errors.
    Returns @{ Ok; Deployment; Error; Kind }:
      Ok=$true,  Deployment=<obj>   - read
      Ok=$true,  Deployment=$null   - the deployment no longer exists
      Ok=$false                     - every attempt failed (do NOT guess anything from that)
    Auth / AccessDenied / Validation errors are not retried (the wrapper already offered an SSO login).
    #>
    param([Parameter(Mandatory = $true)][string]$Identifier, [int]$Attempts = 3, [int]$DelaySeconds = 5)
    if ($Attempts -lt 1) { $Attempts = 1 }
    $lastMsg = $null
    $lastKind = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $d = Get-BlueGreenDeployment -Identifier $Identifier
            return [PSCustomObject]@{ Ok = $true; Deployment = $d; Error = $null; Kind = $null }
        } catch {
            $lastKind = Get-AwsErrorKind $_
            $lastMsg = "$($_.Exception.Message)".Trim()
            Write-Log "Reading Blue/Green deployment $Identifier failed (attempt $i/$Attempts, $lastKind): $lastMsg" -ForegroundColor DarkYellow
            if (@('Auth', 'AccessDenied', 'Validation') -contains $lastKind) { break }
            if ($i -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
        }
    }
    return [PSCustomObject]@{ Ok = $false; Deployment = $null; Error = $lastMsg; Kind = $lastKind }
}



function Get-BGSwLagInfo {
    <#
    .DESCRIPTION
    Replica lag of the GREEN side of a (not yet switched over) deployment, read with the metric that
    matches the target's engine and type (Get-BGLagMetric, W-7). Only a Fresh value (not older than
    -FreshSeconds, DBA-6: 300 s) may be trusted for a decision. Returns Value (seconds, may be negative),
    AgeSeconds, Fresh, HasData, IsAurora, Text, and Error (CloudWatch error text, if any).
    #>
    param([Parameter(Mandatory = $true)]$Deployment, [int]$LookbackMinutes = 10, [int]$FreshSeconds = 300, [string]$TargetEngine = '')
    $roles = Get-BGSwDeploymentRoles -Deployment $Deployment
    $tgt = $roles.Target
    $isAurora = ($tgt.Type -eq 'cluster')
    $engine = $TargetEngine
    if (-not $engine -and $tgt.Id) {
        try { $det = Get-BGSwResourceDetails -Id $tgt.Id -Type $tgt.Type; if ($det) { $engine = [string]$det.Engine } } catch { $engine = '' }
    }
    $metric = Get-BGLagMetric -Type $tgt.Type -Engine $engine -Id $tgt.Id
    if (-not $metric.Known) {
        return [PSCustomObject]@{ Value = $null; AgeSeconds = $null; Fresh = $false; HasData = $false; IsAurora = $isAurora; Error = $null; Text = "no verified lag metric for $($tgt.Type) '$($tgt.Id)' (engine '$engine')" }
    }
    $l = Get-ReplicaLagSeconds -InstanceId $metric.Id -MetricName $metric.Name -DimensionName $metric.Dimension -LookbackMinutes $LookbackMinutes -Detailed
    if ($null -eq $l -or $null -eq $l.Value) {
        $err = if ($l -and $l.Error) { [string]$l.Error } else { $null }
        $why = if ($err) { "CloudWatch error: $err" } else { 'no datapoint' }
        return [PSCustomObject]@{ Value = $null; AgeSeconds = $null; Fresh = $false; HasData = $false; IsAurora = $isAurora; Error = $err; Text = "$($metric.Name): $why" }
    }
    $v = [math]::Round([double]$l.Value, 2)
    $fresh = ($null -ne $l.AgeSeconds -and [double]$l.AgeSeconds -le $FreshSeconds)
    $stale = if ($fresh) { '' } else { 'STALE - ' }
    $recent = @($l.Recent | ForEach-Object { [math]::Round([double]$_, 2) })
    return [PSCustomObject]@{ Value = $v; AgeSeconds = $l.AgeSeconds; Fresh = $fresh; HasData = $true; IsAurora = $isAurora; Error = $null; Recent = $recent; Text = "${v}s ($($stale)age $($l.AgeSeconds)s, $($metric.Name))" }
}

function Get-BGSwLagGate {
    <#
    .DESCRIPTION
    ONE decision for every switchover path (single, batch, wait) from a Get-BGSwLagInfo result:
      READY    fresh datapoint, 0 <= lag <= -Threshold seconds
      BLOCKED  fresh datapoint, lag > -Threshold
      BROKEN   lag < 0 (W-6: ReplicaLag -1 = replication is not running; never a pass, whatever the age)
      UNKNOWN  anything else: stale, missing, CloudWatch error, or no verified metric (blocking, needs FORCE)
    There is no NA result any more: a lag that cannot be measured is UNKNOWN, never a pass.
    #>
    param([Parameter(Mandatory = $true)]$Lag, [double]$Threshold = 1)
    if ($Lag.HasData -and $null -ne $Lag.Value -and [double]$Lag.Value -lt 0) { return 'BROKEN' }
    if (-not ($Lag.Fresh -and $null -ne $Lag.Value)) { return 'UNKNOWN' }
    # DBA-9: READY needs the last three datapoints (when the lag source supplies them) all inside [0, threshold]
    if ($Lag.PSObject.Properties['Recent'] -and $null -ne $Lag.Recent) {
        $recent = @($Lag.Recent)
        if (@($recent | Where-Object { [double]$_ -lt 0 }).Count -gt 0) { return 'BROKEN' }
        if (@($recent | Where-Object { [double]$_ -gt $Threshold }).Count -gt 0) { return 'BLOCKED' }
        if ($recent.Count -lt 3) { return 'UNKNOWN' }
        return 'READY'
    }
    if ([double]$Lag.Value -gt $Threshold) { return 'BLOCKED' }
    return 'READY'
}

function Test-BGSwTasksComplete {
    # $true when every task of the deployment is COMPLETED (no task data counts as complete).
    param($Deployment)
    $tasks = @(@($Deployment.Tasks) | Where-Object { $null -ne $_ })
    $open = @($tasks | Where-Object { $_.Status -ne 'COMPLETED' -and $_.Status -ne 'N/A' })
    return ($open.Count -eq 0)
}

function Read-BGSwKey {
    # Next pending key (ConsoleKeyInfo) or $null - also when there is no interactive console.
    try {
        if ([Console]::KeyAvailable) { return [Console]::ReadKey($true) }
    } catch {
            # polling: no console or no key here - nothing to report, the loop goes on
            $null = $_
        }
    return $null
}

function Test-BGSwConsoleKeys {
    # $false when keys cannot be polled (input redirected, ISE, tests).
    try { [void][Console]::KeyAvailable; return $true } catch { return $false }
}

function Enter-BGSwCtrlCAsInput {
    <#
    .DESCRIPTION
    While waiting, Ctrl+C is read as a key (handled like ESC) instead of killing the whole tool.
    Returns the previous setting (pass it to Exit-BGSwCtrlCAsInput) or $null when not supported.
    #>
    try {
        $prev = [Console]::TreatControlCAsInput
        [Console]::TreatControlCAsInput = $true
        return $prev
    } catch { return $null }
}

function Exit-BGSwCtrlCAsInput {
    param($Previous)
    if ($null -eq $Previous) { return }
    try { [Console]::TreatControlCAsInput = [bool]$Previous } catch { Write-RdsIgnored $_ }
}

function Wait-BGSwInterval {
    <#
    .DESCRIPTION
    Waits up to -Seconds while polling the keyboard. Returns the name of the first pressed key listed
    in -StopKeys ('Escape', 'Enter', 'F5', 'M'...), 'Escape' for Ctrl+C, or $null when the time ran out.
    Without an interactive console it simply sleeps.
    #>
    param([double]$Seconds, [string[]]$StopKeys = @('Escape'))
    if ($Seconds -le 0) { return $null }
    if (-not (Test-BGSwConsoleKeys)) {
        Start-Sleep -Milliseconds ([int]($Seconds * 1000))
        return $null
    }
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $k = Read-BGSwKey
        while ($null -ne $k) {
            $name = [string]$k.Key
            if ($name -eq 'C' -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) { return 'Escape' }
            if ($StopKeys -contains $name) { return $name }
            $k = Read-BGSwKey
        }
        try { Invoke-BGWatcherTick | Out-Null } catch { Write-RdsIgnored $_ }
        Start-Sleep -Milliseconds 100
    }
    return $null
}

function Wait-BGSwEscape {
    # Pause between polls; $true when the user pressed ESC (or Ctrl+C).
    param([double]$Seconds)
    return ((Wait-BGSwInterval -Seconds $Seconds -StopKeys @('Escape')) -eq 'Escape')
}

function Format-BGSwDeploymentLabel {
    param($Deployment, [switch]$ShowReadiness)
    $label = "{0} ({1}) [{2}]" -f $Deployment.BlueGreenDeploymentName, $Deployment.BlueGreenDeploymentIdentifier, $Deployment.Status
    if ($ShowReadiness) {
        $mark = if ($Deployment.Status -eq 'AVAILABLE') { '[READY]' } else { '[NOT READY]' }
        $label = "$mark $label"
    }
    return $label
}

function Select-BGSwDeployment {
    <#
    .DESCRIPTION
    Deployment picker shared by monitor / switchover / batch / delete. Always goes through
    Resolve-MenuResult: F5 re-reads the list from AWS, ESC / F1 / Cancel return nothing (F1 also sets
    the restart flag). Emits the selected deployment object(s) from the list - callers re-read a fresh
    copy (Get-BGSwDeploymentFresh) before acting on it.
    #>
    param([string]$Title, [switch]$MultiSelect, [switch]$ShowReadiness)
    $force = $false
    while ($true) {
        try {
            $bgs = @(Get-BlueGreenDeployments -Force:$force -ThrowOnError | Where-Object { $null -ne $_ })
        } catch {
            Write-Host "Could not list Blue/Green deployments ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        $force = $false
        if ($bgs.Count -eq 0) {
            Write-Host "No Blue/Green deployments found for profile '$($global:AWSProfile)' in this region." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        $options = @($bgs | ForEach-Object { Format-BGSwDeploymentLabel -Deployment $_ -ShowReadiness:$ShowReadiness })
        if ($MultiSelect) {
            $res = Resolve-MenuResult -Result (Show-Menu -Title $Title -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        } else {
            $options += "Cancel"
            $res = Resolve-MenuResult -Result (Show-Menu -Title $Title -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        }
        if ($res.Action -eq 'Refresh') { $force = $true; continue }
        if ($res.Action -ne 'Selected') { return }
        foreach ($i in @($res.Indices)) { $bgs[$i] }
        return
    }
}

function Get-BGSwStatusColor {
    param([string]$Status)
    switch ($Status) {
        "AVAILABLE"              { return "Green" }
        "SWITCHOVER_COMPLETED"   { return "Green" }
        "COMPLETED"              { return "Green" }
        "PROVISIONING"           { return "Yellow" }
        "PRE_SWITCHOVER"         { return "Yellow" }
        "SWITCHOVER_IN_PROGRESS" { return "Cyan" }
        "IN_PROGRESS"            { return "Cyan" }
        "INVALID_CONFIGURATION"  { return "Red" }
        "SWITCHOVER_FAILED"      { return "Red" }
        "FAILED"                 { return "Red" }
        "MISSING_SOURCE"         { return "Red" }
        "MISSING_TARGET"         { return "Red" }
        "DELETING"               { return "DarkYellow" }
        "PENDING"                { return "DarkGray" }
    }
    return "White"
}

function Get-BGSwEngineText {
    # "[engine version]" for a member, cached per type|id in -Cache (one describe per identifier).
    param([hashtable]$Cache, $Member)
    if (-not $Member -or -not $Member.Id) { return "" }
    $key = "$($Member.Type)|$($Member.Id)"
    if (-not $Cache.ContainsKey($key)) {
        try {
            $d = Get-BGSwResourceDetails -Id $Member.Id -Type $Member.Type
            $Cache[$key] = if ($d) { "[$($d.Engine) $($d.EngineVersion)]" } else { "[not found]" }
        } catch {
            $Cache[$key] = "[?]"
        }
    }
    return $Cache[$key]
}

function Monitor-BGStatus-Interactive {
    $picked = @(Select-BGSwDeployment -Title "Select Deployment(s) to Monitor (SPACE = several, Ctrl+A = all shown)" -MultiSelect)
    if ($picked.Count -eq 0) { return }
    if ($picked.Count -gt 1) { Show-BGSwMultiMonitor -Ids @($picked | ForEach-Object { [string]$_.BlueGreenDeploymentIdentifier }); return }
    $picked = $picked[0]

    $bgId = [string]$picked.BlueGreenDeploymentIdentifier
    $bgName = [string]$picked.BlueGreenDeploymentName
    $bg = $picked
    $engineCache = @{}
    $sb = [System.Text.StringBuilder]::new()
    $line = "  --------------------------------------------------------------------"

    $prevCtrlC = Enter-BGSwCtrlCAsInput
    try {
        try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }
        while ($true) {
            # --- Fresh describe on every refresh ---
            $errText = $null
            $fresh = $null
            try {
                $fresh = Get-BlueGreenDeployment -Identifier $bgId
            } catch {
                $kind = Get-AwsErrorKind $_
                if ($kind -eq 'Auth' -or $kind -eq 'AccessDenied') {
                    try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                    Write-Host ""
                    Write-Host "Cannot read deployment '$bgName' ($kind): $($_.Exception.Message)" -ForegroundColor Red
                    Read-Host "Press Enter to menu..." | Out-Null
                    return
                }
                $fresh = $bg   # keep showing the last known state, retry on the next refresh
                $errText = "Refresh failed ($kind) - showing the last known state, retrying: $($_.Exception.Message)"
            }
            if ($null -eq $fresh) {
                try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                Write-Host ""
                Write-Host "Deployment '$bgName' ($bgId) no longer exists (it was deleted)." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..." | Out-Null
                return
            }
            $bg = $fresh
            $status = [string]$bg.Status
            $roles = Get-BGSwDeploymentRoles -Deployment $bg
            $greenNotReady = $null
            $tgtEngineForLag = ''
            # Pre-populate source/target engine details in parallel on first render (and reuse target details for AVAILABLE readiness + lag)
            $srcKey = "$($roles.Source.Type)|$($roles.Source.Id)"
            $tgtKey = "$($roles.Target.Type)|$($roles.Target.Id)"
            $needSrcDet = ($roles.Source.Id -and -not $engineCache.ContainsKey($srcKey))
            $needTgtDet = ($roles.Target.Id -and (($status -eq 'AVAILABLE' -and $roles.Target.Type -ne 'cluster') -or -not $engineCache.ContainsKey($tgtKey)))
            if ($needSrcDet -or $needTgtDet) {
                $monItems = New-Object System.Collections.Generic.List[object]
                if ($needSrcDet) { $monItems.Add(@{ Key = 'src'; Id = $roles.Source.Id; Type = $roles.Source.Type }) }
                if ($needTgtDet) { $monItems.Add(@{ Key = 'tgt'; Id = $roles.Target.Id; Type = $roles.Target.Type }) }
                $monDet = Get-BGSwResourceDetailsBatch -Items $monItems.ToArray() -ThrottleLimit 2
                if ($needSrcDet) {
                    $rs = $monDet['src']
                    $engineCache[$srcKey] = if ($rs -and $rs.Ok) { if ($rs.Details) { "[$($rs.Details.Engine) $($rs.Details.EngineVersion)]" } else { '[not found]' } } else { '[?]' }
                }
                if ($needTgtDet) {
                    $rt = $monDet['tgt']
                    if ($rt -and $rt.Ok -and $rt.Details) {
                        $engineCache[$tgtKey] = "[$($rt.Details.Engine) $($rt.Details.EngineVersion)]"
                        $tgtEngineForLag = [string]$rt.Details.Engine
                        if ($status -eq 'AVAILABLE' -and $roles.Target.Type -ne 'cluster' -and $rt.Details.Status -ne 'available') {
                            $greenNotReady = "$($rt.Details.Id): $($rt.Details.Status)"
                        }
                    } elseif ($rt -and $rt.Ok) {
                        $engineCache[$tgtKey] = '[not found]'
                        if ($status -eq 'AVAILABLE' -and $roles.Target.Type -ne 'cluster') { $greenNotReady = 'green instance not returned' }
                    } else {
                        $engineCache[$tgtKey] = '[?]'
                        if ($status -eq 'AVAILABLE' -and $roles.Target.Type -ne 'cluster') { $greenNotReady = "green readiness check failed: $(if ($rt) { $rt.Error } else { 'unknown' })" }
                    }
                }
            }
            if ($status -eq 'AVAILABLE' -and $roles.Target.Type -eq 'cluster') { $greenNotReady = Get-BGSwGreenNotReady -Deployment $bg }
            if (-not $tgtEngineForLag -and $engineCache.ContainsKey($tgtKey) -and $engineCache[$tgtKey] -match '^\[([^\s\]]+)') { $tgtEngineForLag = $Matches[1] }

            # --- Replica lag (green side, only meaningful before the switchover) ---
            if ($status -eq 'PROVISIONING') { $lagText = 'N/A (provisioning)'; $lagColor = 'DarkGray' }
            elseif ($roles.SwitchedOver) { $lagText = 'n/a (switched over)'; $lagColor = 'DarkGray' }
            else {
                # DBO-13: CloudWatch lag is read at most once a minute (the screen refreshes every 15 s, from memory between reads);
                # each new reading is also appended to logs\lag_<deployment>.jsonl (DBA-6 history)
                $lagKey = [string]$bg.BlueGreenDeploymentIdentifier
                if (-not $script:BGMonLag -or $script:BGMonLag.Key -ne $lagKey -or ((Get-Date) - $script:BGMonLag.Time).TotalSeconds -ge 60) {
                    $script:BGMonLag = @{ Key = $lagKey; Time = (Get-Date); Lag = (Get-BGSwLagInfo -Deployment $bg -TargetEngine $tgtEngineForLag) }
                    Add-BGSwLagSample -BGDeploymentId $lagKey -Lag $script:BGMonLag.Lag
                }
                $lag = $script:BGMonLag.Lag
                $lagText = $lag.Text
                $lagColor = if (-not $lag.HasData) { 'DarkGray' } elseif (-not $lag.Fresh) { 'DarkYellow' } elseif ([double]$lag.Value -le 1) { 'Green' } else { 'Yellow' }
            }

            # --- Build frame ---
            try { $winWidth = $Host.UI.RawUI.WindowSize.Width } catch { $winWidth = 120 }
            if (-not $winWidth -or $winWidth -lt 40) { $winWidth = 120 }
            [void]$sb.Clear()
            foreach ($hl in @(Get-Header-Lines -Width $winWidth)) { [void]$sb.AppendLine((Pad-Line $hl $winWidth)) }

            [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  BLUE/GREEN DEPLOYMENT MONITOR" -Color Yellow) $winWidth))
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  ID:   $bgId" -Color White) $winWidth))
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  Name: $bgName" -Color White) $winWidth))
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString $line -Color DarkGray) $winWidth))

            $elapsed = ""
            $created = ConvertTo-BGSwUtcDate $bg.CreateTime
            if ($created) { $elapsed = Format-BGSwDuration -Seconds ((Get-Date).ToUniversalTime() - $created).TotalSeconds }
            $statusLine = "  STATUS: $(Get-AnsiString $status -Color (Get-BGSwStatusColor $status))"
            if ($elapsed) { $statusLine += (Get-AnsiString "           Elapsed: $elapsed" -Color DarkGray) }
            if ($greenNotReady) { $statusLine += (Get-AnsiString "  (green not ready: $greenNotReady)" -Color Yellow) }
            [void]$sb.AppendLine((Pad-Line $statusLine $winWidth))

            # Notification marking (tracker owned by the notifications area - atomic under Enter-BGTrackerLock)
            if ($status -in @("AVAILABLE", "SWITCHOVER_COMPLETED", "FAILED", "SWITCHOVER_FAILED", "INVALID_CONFIGURATION") -and -not $errText -and -not $greenNotReady) {
                try {
                    $monRes = [PSCustomObject]@{
                        BgId      = $bgId
                        Status    = $status
                        NotFound  = $false
                        Error     = $null
                        Region    = (Get-EffectiveRegion)
                        Profile   = $global:AWSProfile
                        Ambiguous = $false
                    }
                    [void](Update-BGTrackerFromResults -Results @($monRes) -LockTimeoutMs 1500 -Async)
                } catch { Write-RdsIgnored $_ }
            }

            if ($status -eq "AVAILABLE") {
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  *** DEPLOYMENT IS READY FOR SWITCHOVER! ***" -Color Green) $winWidth))
            }
            if ($bg.StatusDetails) {
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  Details: $($bg.StatusDetails)" -Color DarkGray) $winWidth))
            }
            if ($errText) {
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  $errText" -Color Red) $winWidth))
            }
            [void]$sb.AppendLine((Pad-Line "" $winWidth))

            # Members with their CURRENT roles
            $kindSuffix = if ($roles.IsCluster) { " (Aurora cluster)" } else { "" }
            if ($roles.SwitchedOver) {
                $srcLabel = "  Old Blue (Source):         $($roles.Source.Id)$kindSuffix  $(Get-BGSwEngineText -Cache $engineCache -Member $roles.Source)"
                $tgtLabel = "  New PRODUCTION (Target):   $($roles.Target.Id)$kindSuffix  $(Get-BGSwEngineText -Cache $engineCache -Member $roles.Target)"
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString $srcLabel -Color DarkYellow) $winWidth))
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString $tgtLabel -Color Green) $winWidth))
            } else {
                $note = if ($roles.RolesCertain) { "" } else { "  (roles unconfirmed while $status)" }
                $srcLabel = "  Blue (Source) PRODUCTION:  $($roles.Source.Id)$kindSuffix  $(Get-BGSwEngineText -Cache $engineCache -Member $roles.Source)$note"
                $tgtLabel = "  Green (Target):            $($roles.Target.Id)$kindSuffix  $(Get-BGSwEngineText -Cache $engineCache -Member $roles.Target)"
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString $srcLabel -Color Cyan) $winWidth))
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString $tgtLabel -Color Green) $winWidth))
            }
            $lagTrend = if (-not $roles.SwitchedOver) { Get-BGSwLagTrendText -BGDeploymentId $bgId } else { '' }
            $lagDisplay = if ($lagTrend) { "$lagText  [$lagTrend]" } else { $lagText }
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  Replica Lag:               $lagDisplay" -Color $lagColor) $winWidth))
            [void]$sb.AppendLine((Pad-Line "" $winWidth))

            # SwitchoverDetails table
            $sw = @(@($bg.SwitchoverDetails) | Where-Object { $null -ne $_ })
            if ($sw.Count -gt 0) {
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  SWITCHOVER RESOURCES:" -Color Yellow) $winWidth))
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString $line -Color DarkGray) $winWidth))
                $colFmt = "  {0,-35} {1,-35} {2}"
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString ($colFmt -f "Source", "Target", "Status") -Color White) $winWidth))
                foreach ($sd in $sw) {
                    $srcMember = (Get-RdsArnInfo -Arn ([string]$sd.SourceMember)).Id
                    $tgtMember = (Get-RdsArnInfo -Arn ([string]$sd.TargetMember)).Id
                    $rowText = $colFmt -f $srcMember, $tgtMember, $sd.Status
                    [void]$sb.AppendLine((Pad-Line (Get-AnsiString $rowText -Color (Get-BGSwStatusColor ([string]$sd.Status))) $winWidth))
                }
                [void]$sb.AppendLine((Pad-Line "" $winWidth))
            }

            # Tasks checklist with progress bar
            $tasks = @(@($bg.Tasks) | Where-Object { $null -ne $_ })
            if ($tasks.Count -gt 0) {
                $doneTasks = @($tasks | Where-Object { [string]$_.Status -eq 'COMPLETED' }).Count
                $taskPct = [int][math]::Floor(($doneTasks * 100) / $tasks.Count)
                $filled = [int][math]::Floor($taskPct / 5)
                $taskBar = "[{0}{1}] {2,3}% ({3}/{4} completed)" -f ('#' * $filled), ('-' * (20 - $filled)), $taskPct, $doneTasks, $tasks.Count
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  TASKS: $taskBar" -Color Yellow) $winWidth))
                [void]$sb.AppendLine((Pad-Line (Get-AnsiString $line -Color DarkGray) $winWidth))
                $textInfo = (Get-Culture).TextInfo
                foreach ($task in $tasks) {
                    $icon = switch ([string]$task.Status) {
                        "COMPLETED" { "[#]" }
                        "IN_PROGRESS" { "[~]" }
                        "PENDING" { "[ ]" }
                        "FAILED" { "[X]" }
                        default { "[?]" }
                    }
                    $taskName = $textInfo.ToTitleCase(([string]$task.Name -replace '_', ' ').ToLower())
                    $taskLine = "  $icon $("{0,-45}" -f $taskName) $($task.Status)"
                    [void]$sb.AppendLine((Pad-Line (Get-AnsiString $taskLine -Color (Get-BGSwStatusColor ([string]$task.Status))) $winWidth))
                }
                [void]$sb.AppendLine((Pad-Line "" $winWidth))
            }

            [void]$sb.AppendLine((Pad-Line (Get-AnsiString $line -Color DarkGray) $winWidth))
            $refreshTime = Get-Date -Format "HH:mm:ss"
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString "  Last refresh: $refreshTime (every 15 s) | F5: Refresh now | M: Toggle Monitoring (Blue/Source) | ENTER/ESC: Exit" -Color DarkGray) $winWidth))
            for ($i = 0; $i -lt 4; $i++) { [void]$sb.AppendLine((Pad-Line "" $winWidth)) }

            try { [Console]::SetCursorPosition(0, 0) } catch { Write-RdsIgnored $_ }
            try { [Console]::Write($sb.ToString()) } catch { Write-RdsIgnored $_ }

            # --- Wait up to 15 s; F5 refreshes immediately ---
            $key = Wait-BGSwInterval -Seconds 15 -StopKeys @('Escape', 'Enter', 'F5', 'M')
            if ($key -eq 'Escape' -or $key -eq 'Enter') { break }
            if ($key -eq 'M') {
                try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                Exit-BGSwCtrlCAsInput $prevCtrlC
                # DBA-19: the tag belongs to the PRODUCTION (after a switchover that is the former green, not the old Blue)
                $monitored = $roles.Production
                $srcId = $monitored.Id
                if ($monitored.Type -eq 'cluster') {
                    Write-Host "  '$srcId' is an Aurora cluster - toggle SSG-MONITORING on its instances from Tag Management." -ForegroundColor Yellow
                } elseif (Assert-WritableProfile 'Toggle SSG-MONITORING') {
                    $monInst = Get-CurrentInstanceObject -InstanceId $srcId
                    if ($monInst) {
                        Invoke-MonitoringTagToggle -InstanceId $srcId -InstanceArn $monInst.DBInstanceArn -TagList $monInst.TagList | Out-Null
                    } else {
                        Write-Host "  Cannot find '$srcId' in the instance list." -ForegroundColor Yellow
                    }
                }
                Read-Host "  Press Enter to resume monitor..." | Out-Null
                $prevCtrlC = Enter-BGSwCtrlCAsInput
                try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }
            }
            # F5 or timeout: next refresh
        }
    } finally {
        Exit-BGSwCtrlCAsInput $prevCtrlC
        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
    }
}

function Show-BGSwMultiMonitor {
    <#
    .DESCRIPTION
    'Monitor Deployment Status' with more than one deployment ticked: one table from ONE describe-blue-green-deployments
    call every 15 s (name, status, tasks done/total, production -> the other side). ESC / Enter = back, F5 = now.
    The full dashboard (replica lag, engine versions, M) stays the single-deployment view.
    #>
    param([Parameter(Mandatory = $true)][string[]]$Ids)
    $prevCtrlC = Enter-BGSwCtrlCAsInput
    try {
        while ($true) {
            $err = $null
            $all = @()
            try { $all = @(Get-BlueGreenDeployments -Force -ThrowOnError | Where-Object { $_ }) } catch { $err = "$(Get-AwsErrorKind $_): $($_.Exception.Message)" }
            Show-Header
            Write-Host "BLUE/GREEN DEPLOYMENTS: $($Ids.Count) selected  $(Get-Date -Format 'HH:mm:ss')  (refresh 15 s | F5 = now | ESC/Enter = back)" -ForegroundColor Cyan
            Write-Host ("  {0,-44} {1,-24} {2,-6} {3}" -f 'Name', 'Status', 'Tasks', 'Production -> other') -ForegroundColor White
            if ($err) {
                Write-Host "  Could not read the deployments ($err) - next try in 15 s." -ForegroundColor Red
            } else {
                $counts = [ordered]@{}
                foreach ($id in $Ids) {
                    $bg = @($all | Where-Object { [string]$_.BlueGreenDeploymentIdentifier -eq $id })[0]
                    $st = if ($bg) { [string]$bg.Status } else { 'GONE' }
                    $counts[$st] = 1 + [int]$counts[$st]
                    if (-not $bg) { Write-Host ("  {0,-44} {1}" -f $id, 'GONE (deleted)') -ForegroundColor DarkGray; continue }
                    $tasks = @(@($bg.Tasks) | Where-Object { $null -ne $_ })
                    $done = @($tasks | Where-Object { [string]$_.Status -eq 'COMPLETED' }).Count
                    $roles = Get-BGSwDeploymentRoles -Deployment $bg
                    Write-Host ("  {0,-44} {1,-24} {2,-6} {3} -> {4}" -f $bg.BlueGreenDeploymentName, $st, "$done/$($tasks.Count)", $roles.Production.Id, $roles.Other.Id) -ForegroundColor (Get-BGSwStatusColor $st)
                }
                Write-Host ""
                Write-Host ("  " + (@($counts.Keys | ForEach-Object { "$_ $($counts[$_])" }) -join ' | ')) -ForegroundColor Gray
            }
            $key = Wait-BGSwInterval -Seconds 15 -StopKeys @('Escape', 'Enter', 'F5')
            if ($key -eq 'Escape' -or $key -eq 'Enter') { break }
        }
    } finally {
        Exit-BGSwCtrlCAsInput $prevCtrlC
    }
}
