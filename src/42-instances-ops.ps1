# --- INTERACTIVE FUNCTIONS ---

# --- SHARED HELPERS OF THE INSTANCE AREA (select / start / stop / delete / upgrade / maintenance) ---
# Names carry the 'InstOps' prefix so they never collide with helpers of other areas.

function Test-InstOpsSnapshotName {
    # RDS snapshot identifier rules: 1-255 letters/digits/hyphens, starts with a letter,
    # no two consecutive hyphens, no trailing hyphen.
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -gt 255) { return $false }
    if ($Name -notmatch '^[A-Za-z][A-Za-z0-9-]*$') { return $false }
    if ($Name -match '--' -or $Name -match '-$') { return $false }
    return $true
}

function New-InstOpsSnapshotName {
    # "<prefix>-<id>-<timestamp>", sanitised to a valid snapshot identifier.
    param([string]$Prefix, [string]$Id, [string]$Stamp)
    if (-not $Stamp) { $Stamp = Get-TimeStamp }
    $n = (("$Prefix-$Id-$Stamp") -replace '[^A-Za-z0-9-]', '-') -replace '-{2,}', '-'
    $n = $n.Trim('-')
    if ($n -notmatch '^[A-Za-z]') { $n = "s-$n" }
    if ($n.Length -gt 255) { $n = $n.Substring(0, 255) }
    return $n.TrimEnd('-')
}

function Read-InstOpsSnapshotName {
    # Re-prompts until the name is valid; ENTER keeps the default.
    param([string]$Default, [string]$Prompt = 'Snapshot name')
    while ($true) {
        $resp = "$(Read-Host "$Prompt [ENTER = $Default]")".Trim()
        if (-not $resp) { return $Default }
        if (Test-InstOpsSnapshotName -Name $resp) { return $resp }
        Write-Host "  Invalid snapshot name '$resp': 1-255 letters, digits and hyphens, must start with a letter, no '--' and no trailing hyphen." -ForegroundColor Red
    }
}

function Read-InstOpsYesNo {
    # y/yes/n/no (case-insensitive); ENTER = -Default; anything else re-prompts.
    param([string]$Prompt, [bool]$Default = $false)
    while ($true) {
        $resp = "$(Read-Host $Prompt)".Trim()
        if (-not $resp) { return $Default }
        if ($resp -match '^(?i)(y|yes)$') { return $true }
        if ($resp -match '^(?i)(n|no)$') { return $false }
        Write-Host "  Please answer y or n." -ForegroundColor Yellow
    }
}

function Get-InstOpsRole {
    <#
    .DESCRIPTION
    Topology facts of an instance object: cluster membership (Aurora or Multi-AZ DB cluster),
    read replica, source of read replicas.
    #>
    param($Instance)
    $clusterId = [string]$Instance.DBClusterIdentifier
    $isCluster = -not [string]::IsNullOrWhiteSpace($clusterId)
    $replicas = @(@($Instance.ReadReplicaDBInstanceIdentifiers) + @($Instance.ReadReplicaDBClusterIdentifiers) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    $source = [string]$Instance.ReadReplicaSourceDBInstanceIdentifier
    if (-not $source) { $source = [string]$Instance.ReadReplicaSourceDBClusterIdentifier }
    return [PSCustomObject]@{
        IsClusterMember = $isCluster
        IsAurora        = ($isCluster -and ("$($Instance.Engine)" -like 'aurora*'))
        ClusterId       = $(if ($isCluster) { $clusterId } else { $null })
        IsReplica       = (-not [string]::IsNullOrWhiteSpace($source))
        ReplicaSource   = $source
        HasReplicas     = ($replicas.Count -gt 0)
        Replicas        = [string[]]$replicas
    }
}

function Get-InstOpsBlueGreenMembership {
    <#
    .DESCRIPTION
    Fresh list of Blue/Green deployments turned into a lookup of member resources.
    Returns @{ Ok = $true|$false; Error; Map } where Map keys are 'db:<id>' / 'cluster:<id>' and values
    describe the deployment. Deployments with status SWITCHOVER_COMPLETED are ignored (their old Blue
    is meant to be stopped/deleted afterwards).
    #>
    $map = @{}
    try {
        $bgs = @(Get-BlueGreenDeployments -Force -ThrowOnError | Where-Object { $_ })
    } catch {
        return [PSCustomObject]@{ Ok = $false; Error = "$($_.Exception.Message)"; Map = $map }
    }
    foreach ($bg in $bgs) {
        $status = [string]$bg.Status
        if ($status -eq 'SWITCHOVER_COMPLETED') { continue }
        $name = [string]$bg.BlueGreenDeploymentName
        if (-not $name) { $name = [string]$bg.BlueGreenDeploymentIdentifier }
        $arns = @($bg.Source, $bg.Target)
        foreach ($d in @($bg.SwitchoverDetails)) { if ($d) { $arns += $d.SourceMember; $arns += $d.TargetMember } }
        foreach ($arn in $arns) {
            if ([string]::IsNullOrWhiteSpace([string]$arn)) { continue }
            $info = Get-RdsArnInfo -Arn ([string]$arn)
            if ($info.Type -ne 'db' -and $info.Type -ne 'cluster') { continue }
            $role = if ([string]$arn -eq [string]$bg.Target -or @($bg.SwitchoverDetails | Where-Object { $_ -and [string]$_.TargetMember -eq [string]$arn }).Count -gt 0) { 'Green' } else { 'Blue' }
            $map["$($info.Type):$($info.Id)"] = "'$name' ($role, $status)"
        }
    }
    return [PSCustomObject]@{ Ok = $true; Error = $null; Map = $map }
}

function Get-InstOpsBlueGreenReason {
    # Deployment description when the instance (or its cluster) is a Blue/Green member, else $null.
    param($Instance, $Membership)
    if (-not $Membership -or -not $Membership.Map) { return $null }
    $key = "db:$($Instance.DBInstanceIdentifier)"
    if ($Membership.Map.ContainsKey($key)) { return $Membership.Map[$key] }
    if (-not [string]::IsNullOrWhiteSpace([string]$Instance.DBClusterIdentifier)) {
        $ckey = "cluster:$($Instance.DBClusterIdentifier)"
        if ($Membership.Map.ContainsKey($ckey)) { return $Membership.Map[$ckey] }
    }
    return $null
}

function Get-InstOpsFreshInstances {
    # Forced re-read of the instance list; returns a hashtable id -> instance object.
    $map = @{}
    foreach ($i in @(Get-CachedRDSInstances -Force | Where-Object { $_ })) { $map[[string]$i.DBInstanceIdentifier] = $i }
    return $map
}

function New-InstOpsResult {
    param([string]$Id, [string]$Action, [string]$Result, [string]$Detail = '')
    return [PSCustomObject]@{ Id = $Id; Action = $Action; Result = $Result; Detail = $Detail }
}

function Show-InstOpsSummary {
    # One line per item: RESULT  action  id  detail
    param([object[]]$Results, [string]$Title = 'SUMMARY')
    $rows = @($Results | Where-Object { $_ })
    Write-Host ""
    Write-Host $Title -ForegroundColor Cyan
    Write-Host "------------------------------------------"
    if ($rows.Count -eq 0) { Write-Host "  (nothing was done)" -ForegroundColor DarkGray; return }
    foreach ($r in $rows) {
        $color = switch ($r.Result) { 'OK' { 'Green' } 'DRY-RUN' { 'Magenta' } 'SKIPPED' { 'Yellow' } default { 'Red' } }
        $line = "  {0,-8} {1,-14} {2}" -f $r.Result, $r.Action, $r.Id
        if ($r.Detail) { $line += " - $($r.Detail)" }
        Write-Host $line -ForegroundColor $color
    }
    $ok = @($rows | Where-Object { $_.Result -eq 'OK' -or $_.Result -eq 'DRY-RUN' }).Count
    $bad = @($rows | Where-Object { $_.Result -eq 'FAILED' -or $_.Result -eq 'REFUSED' }).Count
    $skip = @($rows | Where-Object { $_.Result -eq 'SKIPPED' }).Count
    Write-Host ("  Total: {0} done, {1} failed/refused, {2} skipped." -f $ok, $bad, $skip) -ForegroundColor $(if ($bad -gt 0) { 'Yellow' } else { 'Gray' })
}

function Test-InstOpsEscPressed {
    # Non-blocking: $true when ESC is waiting in the console input (never throws on redirected input).
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::Escape) { return $true }
        }
    } catch {
            # polling: no console or no key here - nothing to report, the loop goes on
            $null = $_
        }
    return $false
}

function Wait-InstOpsSnapshotsAvailable {
    <#
    .DESCRIPTION
    Polls snapshot status every -IntervalSeconds until every snapshot is 'available'.
    -Snapshots: objects with Name and IsCluster. ESC skips the wait.
    Returns $true when all are available, $false when skipped, failed or timed out.
    #>
    param([object[]]$Snapshots, [int]$IntervalSeconds = 15, [int]$TimeoutMinutes = 240)
    $pending = @($Snapshots | Where-Object { $_ -and $_.Name })
    if ($pending.Count -eq 0) { return $true }
    $start = Get-Date
    $errors = 0
    $totalSnaps = $pending.Count
    Write-Host "Waiting for $totalSnaps snapshot(s) to become 'available' (checked every $IntervalSeconds s, ESC = stop waiting)..." -ForegroundColor Cyan
    while ($true) {
        $still = @()
        $pctSum = 0
        foreach ($s in $pending) {
            $status = $null
            try {
                if ($s.IsCluster) {
                    $out = Invoke-AWS-WithRetry -Arguments @("rds", "describe-db-cluster-snapshots", "--db-cluster-snapshot-identifier", $s.Name, "--query", "DBClusterSnapshots[0].[Status,PercentProgress]", "--output", "text", "--profile", $global:AWSProfile)
                } else {
                    $out = Invoke-AWS-WithRetry -Arguments @("rds", "describe-db-snapshots", "--db-snapshot-identifier", $s.Name, "--query", "DBSnapshots[0].[Status,PercentProgress]", "--output", "text", "--profile", $global:AWSProfile)
                }
                $parts = @((@($out) -join ' ').Trim() -split '\s+')
                $status = $parts[0]
                $pct = if ($parts.Count -gt 1) { $parts[1] } else { '?' }
            } catch {
                $errors++
                Write-Host "  $($s.Name): could not read status ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Yellow
                if ($errors -ge 5) { Write-Host "  Giving up after repeated errors." -ForegroundColor Red; return $false }
                $still += $s
                continue
            }
            if ($status -eq 'available') {
                Write-Host "  $($s.Name): available" -ForegroundColor Green
            } elseif ($status -match '^(?i)(failed|error|deleted|deleting)$') {
                Write-Host "  $($s.Name): $status - the snapshot will not become available." -ForegroundColor Red
                try { Send-BGNotification -Title 'RDS Snapshot Failed' -Message "Snapshot '$($s.Name)' ended with status: $status" -Status 'FAILED' -Async } catch { Write-RdsIgnored $_ }
                return $false
            } else {
                Write-Host "  $($s.Name): $status ($pct%)" -ForegroundColor DarkGray
                $pNum = 0
                if ([int]::TryParse([string]$pct, [ref]$pNum)) { $pctSum += [math]::Max(0, [math]::Min(100, $pNum)) }
                $still += $s
            }
        }
        $pending = $still
        $doneCount = $totalSnaps - $pending.Count
        if ($pending.Count -eq 0) {
            try { Send-BGNotification -Title 'RDS Snapshots Ready' -Message "$totalSnaps snapshot(s) are now available." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
            return $true
        }
        $overallPct = [int][math]::Floor((($doneCount * 100) + $pctSum) / [math]::Max(1, $totalSnaps))
        $filled = [int][math]::Floor($overallPct / 5)
        Write-Host ("  Progress: [{0}{1}] {2,3}% ({3}/{4} ready)" -f ('#' * $filled), ('-' * (20 - $filled)), $overallPct, $doneCount, $totalSnaps) -ForegroundColor DarkCyan
        if (((Get-Date) - $start).TotalMinutes -ge $TimeoutMinutes) {
            Write-Host "Timed out after $TimeoutMinutes minutes." -ForegroundColor Yellow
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

function Get-InstOpsBGRoleLabel {
    # Blue/Green role of an instance, including Aurora (cluster ARN) deployments.
    param($Instance, [object[]]$BGDeployments)
    $role = Get-Instance-BG-Role -InstanceIdentifier $Instance.DBInstanceIdentifier -BGDeployments $BGDeployments
    if ($role) { return $role }
    $cid = [string]$Instance.DBClusterIdentifier
    if (-not $cid) { return $null }
    foreach ($bg in @($BGDeployments | Where-Object { $_ })) {
        $s = Get-RdsArnInfo -Arn ([string]$bg.Source)
        $t = Get-RdsArnInfo -Arn ([string]$bg.Target)
        if ($s.Type -eq 'cluster' -and $s.Id -eq $cid) { return "Blue (Source cluster)" }
        if ($t.Type -eq 'cluster' -and $t.Id -eq $cid) { return "Green (Target cluster)" }
    }
    return $null
}

function Select-ActiveInstance {
    # F5 re-reads the instance list, F1 goes back to profile selection; neither ever selects an instance.
    $force = $false
    while ($true) {
        $instances = @(Get-CachedRDSInstances -Force:$force | Where-Object { $_ })
        $force = $false
        if ($instances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }

        # Fetch BGs to identify roles
        $bgs = Get-BlueGreenDeployments

        $options = @()
        foreach ($inst in $instances) {
            $role = Get-InstOpsBGRoleLabel -Instance $inst -BGDeployments $bgs
            $label = "$($inst.DBInstanceIdentifier) ($($inst.Engine)) [$($inst.DBInstanceStatus)]"
            if ($role) {
                $label += " [$role]"
                $options += [PSCustomObject]@{ Label = $label; Color = "Green" }
            } else {
                $options += [PSCustomObject]@{ Label = $label; Color = "Gray" }
            }
        }
        $options += "Cancel"

        $r = Resolve-MenuResult -Result (Show-Menu -Title "Select Active Instance (F5 = refresh)" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return }   # Cancel / ESC / F1 (restart flag already set)

        $global:SelectedInstance = $instances[$r.Index]
        Write-Log "Instance Selected: $($global:SelectedInstance.DBInstanceIdentifier)" -ForegroundColor Green
        Start-Sleep -Seconds 1
        return
    }
}
function ConvertTo-InstOpsMaintRow {
    <#
    .DESCRIPTION
    Enriches one Get-PendingMaintenanceFlat row with display data: the resource type/id (the
    ResourceIdentifier can be an instance OR a cluster ARN), availability (Multi-AZ / Single-AZ /
    cluster size) from the instance cache, and where a pre-update snapshot would be taken.
    #>
    param($Item, [object[]]$Instances)
    $info = Get-RdsArnInfo -Arn ([string]$Item.ResourceArn)
    $type = if ($info.Type) { [string]$info.Type } else { 'db' }
    $id = [string]$info.Id
    $avail = 'Multi-AZ: unknown'
    $short = '?'
    $downtime = $false
    $snapCluster = $false
    $snapSource = $id
    if ($type -eq 'cluster') {
        $members = @($Instances | Where-Object { [string]$_.DBClusterIdentifier -eq $id })
        $short = "cluster/$($members.Count)"
        $avail = "cluster with $($members.Count) instance(s)"
        $downtime = ($members.Count -le 1)
        $snapCluster = $true
    } else {
        $inst = @($Instances | Where-Object { [string]$_.DBInstanceIdentifier -eq $id }) | Select-Object -First 1
        if ($inst) {
            if (-not [string]::IsNullOrWhiteSpace([string]$inst.DBClusterIdentifier)) {
                $kind = if ("$($inst.Engine)" -like 'aurora*') { 'Aurora' } else { 'Multi-AZ DB cluster' }
                $avail = "$kind instance of cluster '$($inst.DBClusterIdentifier)' - this instance restarts"
                $short = 'cluster-member'
                $downtime = $true
                $snapCluster = $true
                $snapSource = [string]$inst.DBClusterIdentifier
            } elseif ($inst.MultiAZ -eq $true) {
                $avail = 'Multi-AZ - the standby is updated first, then a failover (short interruption)'
                $short = 'Multi-AZ'
            } else {
                $avail = 'Single-AZ - DOWNTIME while the update is applied'
                $short = 'Single-AZ'
                $downtime = $true
            }
        }
    }
    return [PSCustomObject]@{
        Item = $Item; Arn = [string]$Item.ResourceArn; Type = $type; Id = $id
        Action = [string]$Item.Action; Description = [string]$Item.Description
        Availability = $avail; Short = $short; Downtime = $downtime
        SnapIsCluster = $snapCluster; SnapSource = $snapSource
    }
}

function Get-InstOpsApplyArguments {
    param([string]$ResourceArn, [string]$Action, [string]$OptIn)
    return @("rds", "apply-pending-maintenance-action", "--resource-identifier", $ResourceArn, "--apply-action", $Action, "--opt-in-type", $OptIn, "--profile", $global:AWSProfile)
}

function Invoke-InstOpsMaintenanceApply {
    <#
    .DESCRIPTION
    Applies the selected maintenance actions. PowerShell 7, more than one action, not dry-run, not PROD,
    not read-only: in parallel (Invoke-ParallelAws, raw aws). The parent session runs the guard (W-1),
    writes the STARTED and final audit entries with one id (R5), and sets AWS_MAX_ATTEMPTS=1 (PS-15).
    Failed actions with a temporary error can be retried one by one. Otherwise sequentially through
    Invoke-AWS-WithRetry. Returns result objects (New-InstOpsResult).
    #>
    param([object[]]$Rows, [string]$OptIn)
    $results = New-Object System.Collections.Generic.List[object]
    $tasks = @()
    $n = 0
    foreach ($r in @($Rows)) {
        $a = @(Get-InstOpsApplyArguments -ResourceArn $r.Arn -Action $r.Action -OptIn $OptIn) + @('--no-cli-pager')
        $tasks += [PSCustomObject]@{ Key = $n; Row = $r; Args = [string[]]$a }
        $n++
    }

    $retry = @()
    $profileClass = if ($global:AWSProfile) { Get-ProfileEnvironmentClass -ProfileName $global:AWSProfile } else { 'UNKNOWN' }
    if ($tasks.Count -gt 1 -and -not $global:DryRun -and $profileClass -ne 'PROD' -and -not (Test-ReadOnlyProfile)) {
        Write-Host "Applying $($tasks.Count) action(s) in parallel..." -ForegroundColor Cyan
        $gateError = $null
        try { Test-AwsMutationGate -Arguments $tasks[0].Args } catch { $gateError = $_.Exception.Message }
        if ($gateError) {
            foreach ($t in $tasks) { $results.Add((New-InstOpsResult -Id $t.Row.Id -Action "$($t.Row.Action) ($OptIn)" -Result 'FAILED' -Detail $gateError)) }
            return $results.ToArray()
        }

        $auditIds = @{}
        foreach ($t in $tasks) {
            $auditIds[$t.Key] = New-AuditId
            Write-AuditLog -Arguments $t.Args -Result 'STARTED' -Id $auditIds[$t.Key] -AwsProfile (Get-AwsCallProfile -Arguments $t.Args)
        }
        $savedMaxAttempts = $env:AWS_MAX_ATTEMPTS
        $raw = @()
        try {
            $env:AWS_MAX_ATTEMPTS = '1'
            $jobs = @($tasks | ForEach-Object { [PSCustomObject]@{ Index = $_.Key; Args = $_.Args } })
            $raw = @(Invoke-ParallelAws -Jobs $jobs -ThrottleLimit 10 -ProgressText "Applying $($tasks.Count) maintenance action(s)...")
        } catch {
            Write-Host "Parallel execution error: $($_.Exception.Message)" -ForegroundColor Red
            $raw = @()
        } finally {
            $env:AWS_MAX_ATTEMPTS = $savedMaxAttempts
        }

        $byKey = @{}
        foreach ($p in $raw) { if ($p) { $byKey[[int]$p.Index] = $p } }
        foreach ($t in $tasks) {
            $label = "$($t.Row.Action) ($OptIn)"
            $jobProfile = Get-AwsCallProfile -Arguments $t.Args
            $pr = $byKey[[int]$t.Key]
            if (-not $pr) {
                Write-AuditLog -Arguments $t.Args -Result 'ERROR' -Message 'no result from the parallel runspace' -Id $auditIds[$t.Key] -AwsProfile $jobProfile
                $results.Add((New-InstOpsResult -Id $t.Row.Id -Action $label -Result 'FAILED' -Detail 'no result from the parallel runspace'))
                continue
            }
            if ([int]$pr.Exit -eq 0) {
                Write-AuditLog -Arguments $t.Args -Result 'OK' -Id $auditIds[$t.Key] -AwsProfile $jobProfile
                $results.Add((New-InstOpsResult -Id $t.Row.Id -Action $label -Result 'OK'))
                continue
            }
            $msg = "$($pr.Err)`n$($pr.Out)".Trim()
            if (-not $msg) { $msg = "AWS CLI exited with code $($pr.Exit)" }
            Write-AuditLog -Arguments $t.Args -Result 'ERROR' -Message $msg -Id $auditIds[$t.Key] -AwsProfile $jobProfile
            $kind = (Get-AwsErrorInfo -Text $msg).Kind
            if ($kind -in @('Auth', 'Throttling', 'Network')) { $retry += $t }
            else { $results.Add((New-InstOpsResult -Id $t.Row.Id -Action $label -Result 'FAILED' -Detail $msg)) }
        }
        if ($retry.Count -gt 0) {
            Write-Host "$($retry.Count) action(s) failed with a temporary/login error (expired SSO, throttling or network)." -ForegroundColor Yellow
            if (Read-InstOpsYesNo -Prompt "Retry them one by one now (offers 'aws sso login' if needed)? [Y/n]" -Default $true) {
                $tasks = $retry
            } else {
                foreach ($t in $retry) { $results.Add((New-InstOpsResult -Id $t.Row.Id -Action "$($t.Row.Action) ($OptIn)" -Result 'FAILED' -Detail 'temporary error, retry declined')) }
                return $results.ToArray()
            }
        } else {
            return $results.ToArray()
        }
    }

    $done = if ($global:DryRun) { 'DRY-RUN' } else { 'OK' }
    foreach ($t in $tasks) {
        $label = "$($t.Row.Action) ($OptIn)"
        Write-Host "Applying '$($t.Row.Action)' to '$($t.Row.Id)' ($OptIn)..." -ForegroundColor Yellow
        try {
            Invoke-AWS-WithRetry -Arguments (Get-InstOpsApplyArguments -ResourceArn $t.Row.Arn -Action $t.Row.Action -OptIn $OptIn) | Out-Null
            $results.Add((New-InstOpsResult -Id $t.Row.Id -Action $label -Result $done))
        } catch {
            $results.Add((New-InstOpsResult -Id $t.Row.Id -Action $label -Result 'FAILED' -Detail "$($_.Exception.Message)"))
        }
    }
    return $results.ToArray()
}

function Invoke-InstOpsMaintenanceFlow {
    <#
    .DESCRIPTION
    Shared flow of Update-OperatingSystem (-OsOnly: system-update actions) and Apply-PendingMaintenance:
    select -> Multi-AZ/downtime overview -> timing -> optional snapshots (quota, names, wait) ->
    typed confirmation -> apply -> per-item result lines.
    #>
    param([switch]$OsOnly)
    $what = if ($OsOnly) { 'OS update (system-update)' } else { 'Apply pending maintenance' }
    if (-not (Assert-WritableProfile $what)) { Read-Host "Press Enter to menu..."; return }

    $force = $false
    $selRows = @()
    while ($true) {
        Show-Header
        Write-Host $(if ($OsOnly) { "Fetching Pending OS Updates (system-update)..." } else { "Fetching Pending Maintenance Actions..." }) -ForegroundColor Green
        try {
            $flat = @(Get-PendingMaintenanceFlat | Where-Object { $_ })
        } catch {
            Write-Host "Error fetching pending maintenance ($((Get-AwsErrorKind $_))): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..."
            return
        }
        if ($OsOnly) { $flat = @($flat | Where-Object { $_.Action -eq 'system-update' }) }
        if ($flat.Count -eq 0) {
            Write-Host $(if ($OsOnly) { "No pending OS upgrades found." } else { "No pending maintenance actions found." }) -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $instances = @(Get-CachedRDSInstances -Force:$force | Where-Object { $_ })
        $force = $false
        $rows = @($flat | ForEach-Object { ConvertTo-InstOpsMaintRow -Item $_ -Instances $instances })
        $options = @($rows | ForEach-Object {
            $idLabel = if ($_.Type -eq 'cluster') { "$($_.Id) [cluster]" } else { $_.Id }
            [PSCustomObject]@{
                Label = ("{0,-34} | {1,-16} | {2,-14} | {3}" -f $idLabel, $_.Action, $_.Short, $_.Description)
                Color = $(if ($_.Downtime) { 'Yellow' } else { 'Gray' })
            }
        })
        $title = if ($OsOnly) { "Select Instances to Update OS (SPACE to Select, F5 = refresh)" } else { "Select Maintenance Actions to APPLY (SPACE to Select, F5 = refresh)" }
        $r = Resolve-MenuResult -Result (Show-Menu -Title $title -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return }
        if (@($r.Indices).Count -eq 0) {
            Write-Host "No actions selected." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $selRows = @($r.Indices | ForEach-Object { $rows[$_] })
        break
    }

    # --- Timing ---
    $optIn = $null
    while ($true) {
        Show-Header
        Write-Host "ACTIONS TO APPLY:" -ForegroundColor Cyan
        foreach ($row in $selRows) {
            $kind = if ($row.Type -eq 'cluster') { 'cluster' } else { 'instance' }
            Write-Host " - $($row.Id) [$kind]: $($row.Action) - $($row.Description)"
            Write-Host "     $($row.Availability)" -ForegroundColor $(if ($row.Downtime) { 'Yellow' } else { 'DarkGray' })
        }
        $single = @($selRows | Where-Object { $_.Downtime })
        if ($single.Count -gt 0) {
            Write-Host ""
            Write-Host "WARNING: $($single.Count) item(s) have no standby (Single-AZ / single instance): the update means DOWNTIME for them." -ForegroundColor Red
        }
        Write-Host ""
        $timingOptions = @("Apply Immediately", "Schedule for Next Maintenance Window", "Cancel")
        $t = Resolve-MenuResult -Result (Show-Menu -Title "Select Application Timing (ESC/q to Cancel)" -Options $timingOptions) -Count $timingOptions.Count -ExcludeLast 1
        if ($t.Action -eq 'Refresh') { continue }
        if ($t.Action -ne 'Selected') {
            if ($t.Action -eq 'Restart') { return }
            Write-Host "Operation cancelled." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $optIn = if ($t.Index -eq 0) { "immediate" } else { "next-maintenance" }
        break
    }

    # --- Pre-update snapshots ---
    $snaps = @()
    $waitSnaps = $false
    Write-Host ""
    Write-Host "PRE-UPDATE SAFEGUARDS" -ForegroundColor Cyan
    # DBO-16: on PROD the snapshot before the maintenance action is the default answer
    $snapOnProd = ((Get-ProfileEnvironmentClass) -eq 'PROD')
    if (Read-InstOpsYesNo -Prompt $(if ($snapOnProd) { "Create a snapshot of each selected resource before applying? [Y/n] (PROD: default yes)" } else { "Create a snapshot of each selected resource before applying? (y/N)" }) -Default $snapOnProd) {
        $defPrefix = if ($OsOnly) { 'pre-os-update' } else { 'pre-maintenance' }
        $prefix = $defPrefix
        while ($true) {
            $p = "$(Read-Host "Snapshot name prefix [ENTER = $defPrefix]")".Trim()
            if (-not $p) { $prefix = $defPrefix; break }
            if ((Test-InstOpsSnapshotName -Name $p) -and $p.Length -le 150) { $prefix = $p; break }
            Write-Host "  Invalid prefix '$p': letters, digits and hyphens, must start with a letter, no '--', no trailing hyphen, max 150 characters." -ForegroundColor Red
        }
        $ts = Get-TimeStamp
        $seen = @{}
        foreach ($row in $selRows) {
            $key = "$(if ($row.SnapIsCluster) { 'c' } else { 'i' }):$($row.SnapSource)"
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $snaps += [PSCustomObject]@{ Source = $row.SnapSource; IsCluster = $row.SnapIsCluster; Name = (New-InstOpsSnapshotName -Prefix $prefix -Id $row.SnapSource -Stamp $ts) }
        }
        foreach ($s in $snaps) { Write-Host "  $(if ($s.IsCluster) { 'cluster ' } else { 'instance' }) $($s.Source) -> $($s.Name)" -ForegroundColor Gray }
        $instSlots = @($snaps | Where-Object { -not $_.IsCluster }).Count
        $clusSlots = @($snaps | Where-Object { $_.IsCluster }).Count
        if (-not (Confirm-SnapshotQuota -InstanceSlots $instSlots -ClusterSlots $clusSlots)) {
            Write-Host "Operation cancelled (snapshot quota)." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        if ($optIn -eq 'immediate' -and -not $global:DryRun) {
            $waitSnaps = Read-InstOpsYesNo -Prompt "Wait until the snapshots are 'available' before applying? [Y/n]" -Default $true
        }
    }

    $ids = @($selRows | ForEach-Object { $_.Id } | Select-Object -Unique)
    if (-not (Confirm-CriticalAction -Action 'APPLY' -Resources $ids)) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    # --- Snapshots ---
    $created = @()
    foreach ($s in $snaps) {
        Write-Host "Creating snapshot '$($s.Name)'..." -ForegroundColor Yellow
        try {
            if ($s.IsCluster) {
                $snapArgs = @("rds", "create-db-cluster-snapshot", "--db-cluster-identifier", $s.Source, "--db-cluster-snapshot-identifier", $s.Name, "--profile", $global:AWSProfile)
            } else {
                $snapArgs = @("rds", "create-db-snapshot", "--db-instance-identifier", $s.Source, "--db-snapshot-identifier", $s.Name, "--profile", $global:AWSProfile)
            }
            Invoke-AWS-WithRetry -Arguments $snapArgs | Out-Null
            $created += $s
            Write-Host "  Snapshot initiated." -ForegroundColor Green
        } catch {
            Write-Host "  Snapshot failed: $($_.Exception.Message)" -ForegroundColor Red
            if (-not (Read-InstOpsYesNo -Prompt "Continue anyway? (y/N)" -Default $false)) {
                Write-Host "Operation cancelled - nothing was applied." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."
                return
            }
        }
    }
    if ($waitSnaps -and $created.Count -gt 0) {
        $ready = Wait-InstOpsSnapshotsAvailable -Snapshots $created
        if (-not $ready -and -not (Read-InstOpsYesNo -Prompt "Not all snapshots are available. Apply anyway? (y/N)" -Default $false)) {
            Write-Host "Operation cancelled - nothing was applied (the snapshots keep being created)." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
    }

    # --- Monitoring reminder ---
    Write-Host ""
    Write-Host "REMINDER: Please ensure you have disabled external monitoring (Datadog, Zabbix, CloudWatch Alarms) to avoid false positive alerts during the reboot/update process." -ForegroundColor Red -BackgroundColor Yellow
    Read-Host "Press ENTER to acknowledge and proceed..."

    $results = Invoke-InstOpsMaintenanceApply -Rows $selRows -OptIn $optIn
    Clear-InstanceCache
    Show-InstOpsSummary -Results $results -Title "MAINTENANCE RESULT"
    Read-Host "Press Enter to menu..."
}

function Update-OperatingSystem {
    Invoke-InstOpsMaintenanceFlow -OsOnly
}

function Apply-PendingMaintenance {
    Invoke-InstOpsMaintenanceFlow
}
function Select-MultipleInstances {
    <#
    .DESCRIPTION
    Fetch -> multi-select menu -> F5 (re-fetch and show again) / F1 (restart) / ESC / empty selection.
    Shared by Remove-RDS-Interactive, Start-RDS-Interactive, Stop-RDS-Interactive.
    Returns the selected instance objects, or $null if the caller should just return.
    #>
    param([string]$Title)
    $force = $false
    while ($true) {
        $instances = @(Get-CachedRDSInstances -Force:$force | Where-Object { $_ })
        $force = $false
        if ($instances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return $null
        }

        $options = @($instances | ForEach-Object { "$($_.DBInstanceIdentifier) ($($_.Engine)) [$($_.DBInstanceStatus)]" })
        $r = Resolve-MenuResult -Result (Show-Menu -Title $Title -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return $null }   # ESC / F1 (restart flag already set)

        if (@($r.Indices).Count -eq 0) {
            Write-Host "No instances selected." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return $null
        }
        return @($r.Indices | ForEach-Object { $instances[$_] })
    }
}

function Get-InstOpsDeleteArguments {
    <#
    .DESCRIPTION
    delete-db-instance arguments for one planned deletion. Mode:
      final   - --final-db-snapshot-identifier <SnapshotName>
      replica - --skip-final-snapshot (AWS does not allow a final snapshot of a read replica)
      nosnap  - --skip-final-snapshot --no-delete-automated-backups (user declined the final snapshot; automated backups are kept)
      aurora  - no snapshot option (Aurora instances have no instance-level final snapshot)
    #>
    param([string]$InstanceId, [string]$Mode, [string]$SnapshotName)
    $a = @("rds", "delete-db-instance", "--db-instance-identifier", $InstanceId)
    switch ($Mode) {
        # W-3 supersedes the earlier OPS-4 decision: final and nosnap keep the automated backups (shared builder with tool 46)
        'final'   { $a = @(Get-RdsDeleteArguments -Kind 'instance' -Id $InstanceId -FinalSnapshotId $SnapshotName) }
        'replica' { $a += "--skip-final-snapshot" }
        'nosnap'  { $a = @(Get-RdsDeleteArguments -Kind 'instance' -Id $InstanceId) }
        default   { }
    }
    $a += @("--profile", $global:AWSProfile)
    return $a
}

function Get-InstOpsClusterStatuses {
    # Distinct statuses of all instances of a cluster (from the instance map of Get-InstOpsFreshInstances).
    param([hashtable]$Fresh, [string]$ClusterId)
    return @($Fresh.Values | Where-Object { $_ -and [string]$_.DBClusterIdentifier -eq $ClusterId } | ForEach-Object { [string]$_.DBInstanceStatus } | Select-Object -Unique)
}

function Remove-RDS-Interactive {
    if (-not (Assert-WritableProfile 'Delete instance')) { Read-Host "Press Enter to menu..."; return }
    $selected = @(Select-MultipleInstances -Title "Select Instances to DELETE (SPACE to Select)" | Where-Object { $_ })
    if ($selected.Count -eq 0) { return }

    Show-Header
    Write-Host "Checking the current state of the selected instances..." -ForegroundColor DarkGray
    $fresh = Get-InstOpsFreshInstances
    $bgm = Get-InstOpsBlueGreenMembership
    if (-not $bgm.Ok) {
        Write-Host "WARNING: Blue/Green deployments could not be read ($($bgm.Error))." -ForegroundColor Yellow
        Write-Host "         Deleting a Blue/Green member breaks the deployment." -ForegroundColor Yellow
        if (-not (Read-InstOpsYesNo -Prompt "Continue WITHOUT the Blue/Green membership check? (y/N)" -Default $false)) {
            Write-Host "Operation cancelled." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
    }

    $results = New-Object System.Collections.Generic.List[object]
    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($sel in $selected) {
        $id = [string]$sel.DBInstanceIdentifier
        $inst = $fresh[$id]
        if (-not $inst) { $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'SKIPPED' -Detail 'instance no longer exists')); continue }
        $role = Get-InstOpsRole -Instance $inst
        $bgReason = Get-InstOpsBlueGreenReason -Instance $inst -Membership $bgm
        if ($bgReason) {
            $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'REFUSED' -Detail "member of Blue/Green deployment $bgReason - delete or finish the deployment first"))
            continue
        }
        if ($role.IsClusterMember -and -not $role.IsAurora) {
            $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'REFUSED' -Detail "member of Multi-AZ DB cluster '$($role.ClusterId)' - delete the cluster instead"))
            continue
        }
        if ("$($inst.DBInstanceStatus)" -eq 'deleting') { $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'SKIPPED' -Detail 'already being deleted')); continue }
        $mode = if ($role.IsAurora) { 'aurora' } elseif ($role.IsReplica) { 'replica' } else { 'final' }
        # W-4: the old Blue of a switchover is protected for the window too (the same tag as tool 46)
        $oldTag = @(@($inst.TagList) | Where-Object { $_ -and $_.Key -eq 'bg-old-blue' -and "$($_.Value)" -eq 'true' })
        if ($oldTag.Count -gt 0) {
            $dateTag = (@(@($inst.TagList) | Where-Object { $_ -and $_.Key -eq 'bg-switchover-date' } | ForEach-Object { [string]$_.Value }) + '')[0]
            $win = Get-BGSwProtectionWindow -Arn ([string]$inst.DBInstanceArn) -TagValue $dateTag
            if (-not (Confirm-BGSwProtectionWindow -Id $id -Window $win)) {
                $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'SKIPPED' -Detail 'old Blue inside its protection window - name not typed'))
                continue
            }
        }
        $plan.Add([PSCustomObject]@{ Id = $id; Instance = $inst; Role = $role; Mode = $mode; SnapshotName = $null })
    }

    Show-Header
    Write-Host "INSTANCES TO DELETE:" -ForegroundColor Red
    foreach ($p in $plan) {
        $note = switch ($p.Mode) {
            'aurora'  { "Aurora member of '$($p.Role.ClusterId)' - no final snapshot (the data stays in the cluster storage)" }
            'replica' { "read replica of '$($p.Role.ReplicaSource)' - no final snapshot (AWS does not allow one for replicas)" }
            default   { "standalone instance" }
        }
        Write-Host " - $($p.Id) [$note]" -ForegroundColor Red
        if ($p.Instance.DeletionProtection -eq $true -and $p.Mode -ne 'aurora') { Write-Host "     deletion protection is ON - it will be disabled first (and re-enabled if the delete fails)" -ForegroundColor DarkYellow }
        if ($p.Role.HasReplicas) { Write-Host "     has read replicas ($($p.Role.Replicas -join ', ')) - they are promoted to standalone instances" -ForegroundColor DarkYellow }
    }
    foreach ($r in $results) { Write-Host " ! $($r.Id): $($r.Result) - $($r.Detail)" -ForegroundColor Yellow }

    if ($plan.Count -eq 0) {
        Show-InstOpsSummary -Results $results.ToArray() -Title "DELETE SUMMARY"
        Read-Host "Press Enter to menu..."
        return
    }

    $finals = @($plan | Where-Object { $_.Mode -eq 'final' })
    if ($finals.Count -gt 0) {
        Write-Host ""
        $wantSnap = Read-InstOpsYesNo -Prompt "Create a final snapshot for $($finals.Count) standalone instance(s)? [Y=Yes (Default) / n=No]" -Default $true
        if ($wantSnap) {
            $ts = Get-TimeStamp
            foreach ($p in $finals) {
                $p.SnapshotName = New-InstOpsSnapshotName -Prefix 'final-snap' -Id $p.Id -Stamp $ts
                Write-Host "  Final snapshot of $($p.Id): $($p.SnapshotName)" -ForegroundColor Gray
            }
            if (-not (Confirm-SnapshotQuota -InstanceSlots $finals.Count)) {
                Write-Host "Operation cancelled (snapshot quota)." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."
                return
            }
        } else {
            foreach ($p in $finals) { $p.Mode = 'nosnap' }
            Write-Host "WARNING: without a final snapshot the data of these instances is gone for good (automated backups are KEPT until their retention period ends, so a point-in-time restore stays possible)." -ForegroundColor Red
        }
    }

    foreach ($p in $plan) {
        $pArgs = Get-InstOpsDeleteArguments -InstanceId $p.Id -Mode $p.Mode -SnapshotName $p.SnapshotName
        Show-RdsPlannedCommand -Arguments $pArgs -Label "Delete command ($($p.Id))"
    }
    if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources @($plan | ForEach-Object { $_.Id }))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $done = if ($global:DryRun) { 'DRY-RUN' } else { 'OK' }
    foreach ($p in $plan) {
        $id = $p.Id
        $protDisabled = $false
        # Aurora: deletion protection lives on the cluster, the instance setting cannot be changed
        if ($p.Instance.DeletionProtection -eq $true -and $p.Mode -ne 'aurora') {
            Write-Host "Disabling deletion protection for '$id'..." -ForegroundColor Cyan
            try {
                Invoke-AWS-WithRetry -Arguments @("rds", "modify-db-instance", "--db-instance-identifier", $id, "--no-deletion-protection", "--apply-immediately", "--output", "json", "--profile", $global:AWSProfile) | Out-Null
                $protDisabled = $true
            } catch {
                $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'FAILED' -Detail "could not disable deletion protection: $($_.Exception.Message)"))
                continue
            }
        }

        Write-Host "Deleting '$id'..." -ForegroundColor Yellow
        $delArgs = Get-InstOpsDeleteArguments -InstanceId $id -Mode $p.Mode -SnapshotName $p.SnapshotName
        try {
            Invoke-AWS-WithRetry -Arguments $delArgs | Out-Null
            $detail = switch ($p.Mode) {
                'final'   { "final snapshot $($p.SnapshotName)" }
                'aurora'  { "Aurora member, no instance snapshot" }
                'replica' { "read replica, no final snapshot" }
                default   { "NO final snapshot" }
            }
            $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result $done -Detail $detail))
        } catch {
            $msg = "$($_.Exception.Message)"
            if ($protDisabled) {
                try {
                    Invoke-AWS-WithRetry -Arguments @("rds", "modify-db-instance", "--db-instance-identifier", $id, "--deletion-protection", "--apply-immediately", "--output", "json", "--profile", $global:AWSProfile) | Out-Null
                    $msg += " | deletion protection was re-enabled"
                    Write-Host "  Delete failed - deletion protection of '$id' was re-enabled." -ForegroundColor Yellow
                } catch {
                    $msg += " | WARNING: deletion protection could NOT be re-enabled - re-enable it manually"
                    Write-Host "  WARNING: deletion protection of '$id' is still DISABLED - re-enable it manually!" -ForegroundColor Red
                }
            }
            $results.Add((New-InstOpsResult -Id $id -Action 'delete' -Result 'FAILED' -Detail $msg))
        }
    }

    Clear-InstanceCache   # OPS-1: also drops the background warm job (its result predates this change)
    Show-InstOpsSummary -Results $results.ToArray() -Title "DELETE SUMMARY"
    # Multi-day BG workflow: if an old Blue (*-oldN) was deleted here, remind about any saved Read Replicas waiting to be recreated.
    try {
        $deletedOld = @($results | Where-Object { $_.Result -eq 'OK' -and [string]$_.Id -match '-old\d+$' })
        if ($deletedOld.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$global:TrackedDeploymentsPath)) {
            $rrDir = Join-Path (Split-Path -Parent $global:TrackedDeploymentsPath) 'read_replicas'
            if (Test-Path -LiteralPath $rrDir) {
                $pendingRecs = @()
                foreach ($rf in @(Get-ChildItem -LiteralPath $rrDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
                    try {
                        $rec = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($rf.FullName, [System.Text.Encoding]::UTF8))
                        if ($rec -and [string]$rec.Profile -eq [string]$global:AWSProfile -and [string]$rec.Status -eq 'DELETED_PRE_BG') {
                            $pendingRecs += $rec
                        }
                    } catch { Write-RdsIgnored $_ }
                }
                foreach ($delItem in $deletedOld) {
                    $candPrimary = ([string]$delItem.Id) -replace '-old\d+$', ''
                    $hits = @($pendingRecs | Where-Object { [string]$_.PrimaryId -ieq $candPrimary })
                    if ($hits.Count -gt 0) {
                        $rrNames = (@($hits | ForEach-Object { [string]$_.ReplicaId }) -join ', ')
                        Write-Host ""
                        Write-Host "REMINDER: Primary '$candPrimary' has saved Read Replica(s) ready to recreate: $rrNames" -ForegroundColor Yellow
                        Write-Host "          Open RDS Management -> 'Recreate Saved Read Replica' to recreate them now." -ForegroundColor Cyan
                    }
                }
            }
        }
    } catch { Write-RdsIgnored $_ }
    Read-Host "Press Enter to menu..."
}

