function Compare-ParameterGroups {
    <#
    .DESCRIPTION
    Shows the parameters that differ between two parameter groups (user-modified on either side,
    compared against the other side's effective value). -Cluster compares DB CLUSTER parameter
    groups (Aurora).
    #>
    param(
        [string]$SourcePG,
        [string]$TargetPG,
        [switch]$Cluster
    )

    Show-Header
    $kind = if ($Cluster) { 'DB cluster parameter groups' } else { 'DB parameter groups' }
    Write-Host "Comparing $kind..." -ForegroundColor Green
    Write-Host "  Source: $SourcePG" -ForegroundColor White
    Write-Host "  Target: $TargetPG" -ForegroundColor White
    Write-Host ""

    if ([string]::IsNullOrWhiteSpace($SourcePG) -or [string]::IsNullOrWhiteSpace($TargetPG)) {
        Write-Host "Both parameter group names are required." -ForegroundColor Yellow
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    try {
        $srcParams = Get-ParamGroupEffectiveParameters -Name $SourcePG -Cluster:$Cluster
        $tgtParams = if ($TargetPG -eq $SourcePG) { $srcParams } else { Get-ParamGroupEffectiveParameters -Name $TargetPG -Cluster:$Cluster }
    } catch {
        $kindErr = Get-AwsErrorKind $_
        Write-Host "Error reading parameter groups ($kindErr): $($_.Exception.Message)" -ForegroundColor Red
        if ($kindErr -eq 'NotFound' -and -not $Cluster) {
            Write-Host "Tip: Aurora clusters use DB CLUSTER parameter groups (compare them with -Cluster)." -ForegroundColor DarkGray
        }
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    $diffs = @(Get-ParamGroupDiff -SourceParams $srcParams -TargetParams $tgtParams)
    $userCount = @($srcParams.Values | Where-Object { $_.Source -eq 'user' }).Count + @($tgtParams.Values | Where-Object { $_.Source -eq 'user' }).Count

    if ($diffs.Count -eq 0) {
        Write-Host "No differences found ($userCount user-modified parameter(s) checked against the effective values, case-sensitive)." -ForegroundColor Green
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    $fit = { param($s, $w) $t = [string]$s; if ($t.Length -gt $w) { $t.Substring(0, $w - 2) + '..' } else { $t } }
    Write-Host "Found $($diffs.Count) difference(s) (values compared case-sensitively):" -ForegroundColor Yellow
    Write-Host ('-' * 120)
    Write-Host ("{0,-40} {1,-39} {2,-39}" -f "Parameter", (& $fit "Source ($SourcePG)" 39), (& $fit "Target ($TargetPG)" 39)) -ForegroundColor White
    Write-Host ('-' * 120) -ForegroundColor Gray
    foreach ($d in $diffs) {
        Write-Host ("{0,-40} {1,-39} {2,-39}" -f (& $fit $d.Parameter 40), (& $fit $d.Source 39), (& $fit $d.Target 39)) -ForegroundColor Cyan
    }
    Write-Host ('-' * 120)
    Write-Host "Values in parentheses are not set in the group itself: (engine-default: X) / (system: X) = effective default, (not set) = no value." -ForegroundColor DarkGray

    Export-Report -Data $diffs -DefaultFileName "PG-Compare-$SourcePG-vs-$TargetPG"
}

function New-BGOsPatchBatch-Interactive {
    <#
    .DESCRIPTION
    RDS Management -> "BG Deployment (multi OS patching only)": change number -> instances (Space) -> summary -> Enter.
    Each deployment keeps the source as it is (no target version, parameter group, class, storage, tags or
    SSG-MONITORING change): AWS builds the green environment on the current OS. No pre-flight: a source AWS
    refuses is reported and the others go on. Instances with Read Replicas, and replicas themselves, are
    deselected (the replica procedure is in 'Create Blue/Green Deployment'). Aurora members = one deployment per cluster.
    #>
    if (-not (Assert-WritableProfile 'Create Blue/Green deployment')) { $null = Read-Host 'Press Enter to menu...'; return }
    try {
        Show-Header
        Write-Host "=== BG DEPLOYMENT (MULTI OS PATCHING ONLY) ===" -ForegroundColor Cyan
        Write-Host "Green = the same engine version, parameter group, class and storage; AWS builds it on the current OS." -ForegroundColor Gray
        $change = Read-BGCreateChangeNumber
        $title = if ($change) { "BG OS patching - change $change (Space = select, Enter = continue)" } else { 'BG OS patching (Space = select, Enter = continue)' }
        $picked = Select-MultipleInstances -Title $title
        if (-not $picked) { return }

        Write-Host "Reading the selected instances..." -ForegroundColor Cyan
        $names = [System.Collections.Generic.List[string]]::new()
        $osArns = @{}
        $preRes = Invoke-ParallelAwsRead -Specs @(
            @{ Key = 'bgs';   Args = @('rds', 'describe-blue-green-deployments', '--profile', $global:AWSProfile) }
            @{ Key = 'maint'; Args = @('rds', 'describe-pending-maintenance-actions', '--profile', $global:AWSProfile) }
        ) -ThrottleLimit 2
        if ($preRes['bgs'] -and $preRes['bgs'].Ok) {
            $bgList = if ($preRes['bgs'].Data -and $preRes['bgs'].Data.BlueGreenDeployments) { @($preRes['bgs'].Data.BlueGreenDeployments) } else { @() }
            foreach ($bg in $bgList) { if ($bg -and $bg.BlueGreenDeploymentName) { $names.Add([string]$bg.BlueGreenDeploymentName) } }
        } else {
            Write-Host "Could not list existing Blue/Green deployments ($(if ($preRes['bgs']) { $preRes['bgs'].Kind } else { 'Unknown' })) - AWS rejects a duplicate name." -ForegroundColor Yellow
        }
        # ponytail: one account-wide describe-pending-maintenance-actions; '?' when it fails (the deployments do not depend on it)
        if ($preRes['maint'] -and $preRes['maint'].Ok) {
            $pmItems = if ($preRes['maint'].Data -and $preRes['maint'].Data.PendingMaintenanceActions) { @($preRes['maint'].Data.PendingMaintenanceActions) } else { @() }
            foreach ($pm in $pmItems) {
                if (-not $pm) { continue }
                foreach ($d in @($pm.PendingMaintenanceActionDetails)) {
                    if ($d -and [string]$d.Action -eq 'system-update') { $osArns[[string]$pm.ResourceIdentifier] = $true }
                }
            }
        } else { $osArns = $null }

        $plans = [System.Collections.Generic.List[object]]::new()
        $skipped = [System.Collections.Generic.List[string]]::new()
        $seenClusterPlan = @{}
        foreach ($inst in @($picked)) {
            $id = [string]$inst.DBInstanceIdentifier
            $rr = @(@($inst.ReadReplicaDBInstanceIdentifiers) | Where-Object { $_ })
            if ($rr.Count -gt 0) { $skipped.Add("$id - has Read Replica(s) $($rr -join ', '): use 'Create Blue/Green Deployment'"); continue }
            if ($inst.ReadReplicaSourceDBInstanceIdentifier) { $skipped.Add("$id - is a Read Replica of $($inst.ReadReplicaSourceDBInstanceIdentifier): use 'Create Blue/Green Deployment'"); continue }
            $cidKey = if ("$($inst.Engine)" -like 'aurora*' -and $inst.DBClusterIdentifier) { [string]$inst.DBClusterIdentifier } else { '' }
            if ($cidKey -and $seenClusterPlan.ContainsKey($cidKey)) {
                $dup = $seenClusterPlan[$cidKey]
                if ($null -ne $osArns -and $osArns[[string]$inst.DBInstanceArn]) { $dup.OsUpdate = 'pending' }
                continue
            }
            try { $plan = Initialize-BGCreatePlan -Instance $inst }
            catch { $skipped.Add("$id - could not read the details ($(Get-AwsErrorKind $_)): $($_.Exception.Message)"); continue }
            $os = if ($null -eq $osArns) { '?' } elseif ($osArns[[string]$inst.DBInstanceArn] -or $osArns[[string]$plan.SourceArn]) { 'pending' } else { 'none' }
            $dup = @($plans | Where-Object { $_.SourceArn -eq $plan.SourceArn })[0]
            if ($dup) {
                if ($os -eq 'pending') { $dup.OsUpdate = 'pending' }
                if ($cidKey) { $seenClusterPlan[$cidKey] = $dup }
                continue
            }
            $plan | Add-Member -NotePropertyName OsUpdate -NotePropertyValue $os
            $plan.ChangeNumber = $change
            $plan.Name = Get-BGCreateFreeName -SourceId $plan.SourceId -Change $change -ExistingNames $names.ToArray()
            $names.Add($plan.Name)
            $plans.Add($plan)
            if ($cidKey) { $seenClusterPlan[$cidKey] = $plan }
        }

        Show-Header
        Write-Host "=== BG DEPLOYMENT (MULTI OS PATCHING ONLY) - SUMMARY ===" -ForegroundColor Cyan
        Write-Host "Change: $(if ($change) { $change } else { '(none)' })" -ForegroundColor White
        Write-Host ""
        if ($plans.Count -gt 0) {
            Write-Host ("  {0,-34} {1,-26} {2,-10} {3}" -f 'Source', 'Engine', 'OS update', 'Deployment name') -ForegroundColor White
            foreach ($p in $plans) {
                $color = switch ($p.OsUpdate) { 'pending' { 'Green' } 'none' { 'Yellow' } default { 'Gray' } }
                Write-Host ("  {0,-34} {1,-26} {2,-10} {3}" -f $p.SourceId, "$($p.Engine) $($p.CurrentVersion)", $p.OsUpdate, $p.Name) -ForegroundColor $color
            }
            if (@($plans | Where-Object { $_.OsUpdate -eq 'none' }).Count -gt 0) {
                Write-Host "  'none' = no pending OS update (system-update) on that source: its green brings no OS change." -ForegroundColor Yellow
            }
        }
        if ($skipped.Count -gt 0) {
            Write-Host ""
            Write-Host "Deselected:" -ForegroundColor Yellow
            foreach ($s in $skipped) { Write-Host "  $s" -ForegroundColor Yellow }
        }
        Write-Host ""
        if ($plans.Count -eq 0) {
            Write-Host "Nothing to create." -ForegroundColor Yellow
            $null = Read-Host 'Press Enter to menu...'
            return
        }
        $ans = "$(Read-Host "Enter = create $($plans.Count) deployment(s), anything else = cancel")".Trim()
        if ($ans) { Write-Host "Cancelled - nothing created." -ForegroundColor Yellow; $null = Read-Host 'Press Enter to menu...'; return }

        $created = 0
        $failed = [System.Collections.Generic.List[string]]::new()
        foreach ($p in $plans) {
            Write-Host ""
            $bgId = Invoke-BGCreateDeployment -Plan $p -Arguments (Get-BGCreateCommandArguments -Plan $p) -NoPrompt
            if ($bgId) { $created++ } elseif (-not $global:DryRun) { $failed.Add($p.SourceId) }
        }
        Write-Host ""
        Write-Host "Created: $created of $($plans.Count)" -ForegroundColor $(if ($failed.Count -eq 0) { 'Green' } else { 'Yellow' })
        if ($failed.Count -gt 0) { Write-Host "Failed (see the errors above): $($failed -join ', ')" -ForegroundColor Red }
        if ($skipped.Count -gt 0) { Write-Host "Deselected: $($skipped.Count) (listed in the summary)" -ForegroundColor Yellow }
        $null = Read-Host 'Press Enter to menu...'
    } catch {
        Write-Log "Unexpected error in BG OS patching ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        if ($_.ScriptStackTrace) { Write-Log "Script Stack Trace:`n$($_.ScriptStackTrace)" -NoConsole }
        $null = Read-Host 'Press Enter to menu...'
    }
}
