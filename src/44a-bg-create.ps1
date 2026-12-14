function global:Show-BGCreateError {
    # Explains a failed create call; keeps the parameter group comparison offer for mismatch errors.
    param($Plan, [string[]]$Arguments, $ErrorRecord)
    $ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
    $msg = if ($ex) { [string]$ex.Message } else { "$ErrorRecord" }
    $isAws = ($ex -and $ex.Data -and $ex.Data.Contains('AwsErrorKind'))
    if (-not $isAws) {
        Write-Log "The create call returned an unexpected response: $msg" -ForegroundColor Red
        Write-Host "The deployment may have been created - check 'Monitor Deployment Status' before retrying." -ForegroundColor Yellow
        Clear-BGDeploymentsCache
        return
    }
    $kind = Get-AwsErrorKind $ErrorRecord
    $code = [string]$ex.Data['AwsErrorCode']
    Write-Log "Deployment Failed ($kind): $msg" -ForegroundColor Red
    Write-Log "Failed command: $(Format-AwsCommand -Arguments $Arguments)" -NoConsole
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord] -and $ErrorRecord.ScriptStackTrace) {
        Write-Log "Script Stack Trace:`n$($ErrorRecord.ScriptStackTrace)" -NoConsole
    }
    $probe = "$code $msg"
    $hint = $null
    if ($kind -eq 'AccessDenied') { $hint = 'your role is not allowed to create Blue/Green deployments (rds:CreateBlueGreenDeployment and related permissions).' }
    elseif ($kind -eq 'Network') { $hint = "the request may still have reached AWS - check 'Monitor Deployment Status' before retrying." }
    elseif ($probe -match 'BlueGreenDeploymentAlreadyExists') { $hint = 'a deployment with this name already exists, or the source already belongs to a Blue/Green deployment.' }
    elseif ($probe -match 'InvalidDBInstanceState|InvalidDBClusterState') { $hint = "the source is not in a state that allows a deployment (it must be 'available')." }
    elseif ($probe -match 'DBParameterGroupNotFound|DBClusterParameterGroupNotFound') { $hint = 'the chosen parameter group does not exist in this account/region.' }
    elseif ($probe -match 'QuotaExceeded') { $hint = 'an account quota is exhausted (DB instances, storage or Blue/Green deployments).' }
    elseif ($probe -match 'Secrets Manager') { $hint = "AWS Blue/Green deployments do not support databases whose master password is managed by AWS Secrets Manager. Use in-place 'Upgrade Database Engine' instead." }
    elseif ($probe -match 'StorageTypeNotSupported|InvalidParameterCombination|InvalidParameterValue') { $hint = 'AWS rejected an option - check the instance class / storage settings in the summary above.' }
    if ($hint) { Write-Host "Hint: $hint" -ForegroundColor Yellow }

    # Parameter group mismatch (e.g. lower_case_table_names on MySQL/MariaDB): offer the comparison
    if (($probe -notmatch 'Secrets Manager') -and ($msg -match 'lower_case_table_names|SourceDatabaseNotSupported|SourceClusterNotSupported|parameter.{0,20}group|ParameterGroupFamily')) {
        Write-Host ""
        $pgHint = if ($Plan -and $Plan.Engine -like '*postgres*') {
            'This error may be caused by a source/target configuration or parameter mismatch.'
        } else {
            'This error is often caused by a parameter mismatch (e.g. lower_case_table_names).'
        }
        Write-Host $pgHint -ForegroundColor Yellow
        if ($Plan.IsAurora) {
            $tgtCpg = if ($Plan.TargetClusterParameterGroup) { $Plan.TargetClusterParameterGroup } elseif ($Plan.TargetFamily) { "default.$($Plan.TargetFamily)" } else { 'default' }
            Write-Host "  Source cluster PG : $($Plan.CurrentClusterParameterGroup)" -ForegroundColor Cyan
            Write-Host "  Target cluster PG : $tgtCpg" -ForegroundColor Cyan
        }
        $srcPg = [string]$Plan.CurrentParameterGroup
        $tgtPg = if ($Plan.TargetParameterGroup) { [string]$Plan.TargetParameterGroup } elseif ($Plan.TargetFamily) { "default.$($Plan.TargetFamily)" } else { $null }
        if ($srcPg -and $tgtPg -and $srcPg -ne $tgtPg) {
            Write-Host "  Source PG : $srcPg" -ForegroundColor Cyan
            Write-Host "  Target PG : $tgtPg" -ForegroundColor Cyan
            $cmpChoice = "$(Read-Host 'Compare parameter groups to find differences? (y/N)')".Trim()
            if ($cmpChoice -eq 'y') { Compare-ParameterGroups -SourcePG $srcPg -TargetPG $tgtPg | Out-Null }
        }
    }
}

function global:Register-BGCreateTracking {
    # Notifications: auto-track the new deployment (ALWAYS / ASK / DISABLED from the notification config).
    # -NoPrompt (batch): ASK takes its default answer (track) instead of asking once per deployment.
    param([Parameter(Mandatory = $true)]$Plan, [Parameter(Mandatory = $true)][string]$BgId, [switch]$NoPrompt)
    $displayVer = if ($Plan.TargetVersion) { [string]$Plan.TargetVersion } else { "Current ($($Plan.CurrentVersion))" }
    try {
        $notifCfg = Get-BGNotificationConfig
        $shouldTrack = $false
        if ($notifCfg.AutoTrackOnCreate -eq 'ALWAYS') {
            $shouldTrack = $true
            Write-Host "`n[Notifications] Auto-tracking enabled. You will be notified when deployment is ready." -ForegroundColor Green
        } elseif ($notifCfg.AutoTrackOnCreate -eq 'ASK' -and $NoPrompt) {
            $shouldTrack = $true
        } elseif ($notifCfg.AutoTrackOnCreate -eq 'ASK') {
            $ans = Read-Host "`nTrack this deployment and notify when ready (Toast + Sound)? (Y/n)"
            if ($ans -ne 'n') { $shouldTrack = $true }
        }
        if ($shouldTrack) {
            Add-TrackedBGDeployment -BgId $BgId -BgName $Plan.Name -SourceDB $Plan.SourceId -Profile $global:AWSProfile -TargetVersion $displayVer | Out-Null
            Write-Host "Deployment registered for notifications! (ID: $BgId)" -ForegroundColor Green
        }
    } catch {
        Write-Log "Could not register deployment for tracking: $_" -ForegroundColor DarkGray
    }
}

function global:Invoke-BGCreateDeployment {
    <#
    .DESCRIPTION
    Runs create-blue-green-deployment through Invoke-AwsJson (audit log, dry-run, SSO login, throttling
    retries). Dry-run: nothing is created and nothing is tracked. Returns the new deployment id or $null.
    #>
    param([Parameter(Mandatory = $true)]$Plan, [Parameter(Mandatory = $true)][string[]]$Arguments, [switch]$NoPrompt)
    Write-Log "Creating Blue/Green deployment '$($Plan.Name)'..." -ForegroundColor Green
    $result = $null
    try {
        $result = Invoke-AwsJson -Arguments $Arguments
    } catch {
        Show-BGCreateError -Plan $Plan -Arguments $Arguments -ErrorRecord $_
        return $null
    }
    if ($global:DryRun) {
        Write-Host ""
        Write-Host "[DRY-RUN] deployment not created" -ForegroundColor Magenta
        return $null
    }
    Clear-BGDeploymentsCache
    $bgId = ''
    if ($result -and $result.BlueGreenDeployment) { $bgId = [string]$result.BlueGreenDeployment.BlueGreenDeploymentIdentifier }
    if (-not $bgId) {
        Write-Log "AWS accepted the request but returned no deployment identifier - check 'Monitor Deployment Status'." -ForegroundColor Yellow
        return $null
    }
    Write-Log "Deployment Created Successfully!" -ForegroundColor Cyan
    Write-Log "BG Identifier: $bgId" -ForegroundColor Yellow
    Write-Log "Use the 'Monitor' function to track progress."
    Register-BGCreateTracking -Plan $Plan -BgId $bgId -NoPrompt:$NoPrompt
    return $bgId
}

# --- WIZARD ---

function New-BGDeployment-Interactive {
    <#
    .DESCRIPTION
    Interactive wizard that creates an RDS Blue/Green deployment (RDS DB instance or Aurora cluster).
    -SourceInstanceId skips the source picker (for example to use the active instance).
    #>
    param([string]$SourceInstanceId)

    if (-not (Assert-WritableProfile 'Create Blue/Green deployment')) { $null = Read-Host 'Press Enter to menu...'; return }

    $prefetchJob = $null
    try {
        # 1. Source
        $sourceObj = $null
        if (-not [string]::IsNullOrWhiteSpace($SourceInstanceId)) {
            $sourceObj = Get-CurrentInstanceObject -InstanceId $SourceInstanceId.Trim()
            if (-not $sourceObj) {
                Write-Log "DB instance '$SourceInstanceId' was not found in this profile/region." -ForegroundColor Yellow
                $null = Read-Host 'Press Enter to menu...'
                return
            }
        } else {
            $instances = @(Get-RDSInstances | Where-Object { $_ })
            if ($instances.Count -eq 0) {
                Write-Log "No instances found. Cannot create BG deployment." -ForegroundColor Yellow
                $null = Read-Host 'Press Enter to menu...'
                return
            }
            # The engine family lookup runs in the background while the user picks the source.
            $prefetchJob = Start-BGCreatePrefetchJob -Instances $instances
            $sourceObj = Select-RDSInstance-Live -Instances $instances -Title 'Step 1: Select Source DB for Blue/Green Deployment'
        }
        if ($null -eq $sourceObj -or [string]::IsNullOrWhiteSpace([string]$sourceObj.DBInstanceIdentifier)) { return }

        try {
            $plan = Initialize-BGCreatePlan -Instance $sourceObj
        } catch {
            Write-Log "Could not read the source details ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            $null = Read-Host 'Press Enter to menu...'
            return
        }
        if (-not $plan.Engine -or -not $plan.CurrentVersion) {
            Write-Log "The engine / engine version of '$($plan.SourceId)' is unknown - refresh the instance list (F5) and try again." -ForegroundColor Red
            $null = Read-Host 'Press Enter to menu...'
            return
        }

        Show-Header
        $srcLabel = if ($plan.IsAurora) { "Aurora cluster $($plan.SourceId) (selected instance $($plan.InstanceId))" } else { $plan.SourceId }
        Write-Host "Configuration for Source: $srcLabel ($($plan.Engine) $($plan.CurrentVersion))" -ForegroundColor Cyan
        $blocker = $null
        if (@(Get-BGCreateSupportedEngines) -notcontains $plan.Engine) {
            $blocker = "engine '$($plan.Engine)' is not supported by RDS Blue/Green deployments (supported: $((Get-BGCreateSupportedEngines) -join ', '))."
        } elseif ($plan.ClusterId -and -not $plan.IsAurora) {
            $blocker = "'$($plan.InstanceId)' is a member of the Multi-AZ DB cluster '$($plan.ClusterId)', which this wizard does not support."
        } elseif ($plan.MasterSecretArn) {
            $blocker = "'$($plan.SourceId)' uses an AWS Secrets Manager managed master password, which AWS does not support for Blue/Green deployments (use in-place 'Upgrade Database Engine' instead)."
        }
        if ($blocker) {
            Write-Host "WARNING: $blocker" -ForegroundColor Yellow
            $go = "$(Read-Host 'The pre-flight check will fail. Continue anyway? (y/N)')".Trim()
            if ($go -notmatch '^y(es)?$') { return }
        }

        # 1b. Pre-BG Read Replica workflow (document config -> delete -> recreate after BG cleanup)
        $rrPre = Invoke-BGCreateReadReplicaPreStep -SourceInstance $sourceObj -Plan $plan
        if ($rrPre.Action -ne 'Continue') { return }
        $linkedRrPaths = @($rrPre.StatePaths)
        if ($rrPre.RefreshedSource) { $sourceObj = $rrPre.RefreshedSource }

        # 2. Target engine version (one describe call)
        $ver = Select-BGCreateTargetVersion -Engine $plan.Engine -CurrentVersion $plan.CurrentVersion
        if ($ver.Action -ne 'OK') { return }
        $plan.TargetVersion = $ver.TargetVersion
        $plan.IsMajorUpgrade = [bool]$ver.IsMajor
        $plan.CurrentFamily = $ver.CurrentFamily
        $displayVer = if ($plan.TargetVersion) { $plan.TargetVersion } else { "Current ($($plan.CurrentVersion))" }
        Write-Host "Target Version Selected: $displayVer" -ForegroundColor Green

        # Family of the green environment: the current family, or the target's from ONE family-map call
        $needMap = ([bool]$plan.TargetVersion) -or (-not $plan.CurrentFamily)
        $prefetched = $null
        if ($prefetchJob) {
            if ($needMap) { $prefetched = Receive-BGCreatePrefetch -Job $prefetchJob -Engine $plan.Engine }
            Remove-BGCreatePrefetchJob -Job $prefetchJob
            $prefetchJob = $null
        }
        $familyVersion = if ($plan.TargetVersion) { $plan.TargetVersion } else { $plan.CurrentVersion }
        $knownFamily = if ($plan.TargetVersion) { $null } else { $plan.CurrentFamily }
        $plan.TargetFamily = Resolve-BGCreateTargetFamily -Engine $plan.Engine -Version $familyVersion -KnownFamily $knownFamily -FamilyMap $prefetched
        if (-not $plan.CurrentFamily -and -not $plan.TargetVersion) { $plan.CurrentFamily = $plan.TargetFamily }

        # 3. Parameter group(s) - only the family that is needed
        if ($plan.IsAurora) {
            $r = Select-BGCreateParameterGroup -Family $plan.TargetFamily -CurrentName $plan.CurrentClusterParameterGroup -Cluster
            if ($r.Action -ne 'OK') { return }
            $plan.TargetClusterParameterGroup = $r.Name
            Write-Host "Cluster Parameter Group Selected: $(if ($r.Name) { $r.Name } else { 'Default' })" -ForegroundColor Green
        }
        $r = Select-BGCreateParameterGroup -Family $plan.TargetFamily -CurrentName $plan.CurrentParameterGroup
        if ($r.Action -ne 'OK') { return }
        $plan.TargetParameterGroup = $r.Name
        Write-Host "Parameter Group Selected: $(if ($r.Name) { $r.Name } else { 'Default' })" -ForegroundColor Green
        if ($plan.IsAurora -and -not (Confirm-BGCreateGroupDrop -SourcePG $plan.CurrentClusterParameterGroup -TargetPG $plan.TargetClusterParameterGroup -Family $plan.TargetFamily -SourceFamily $plan.CurrentFamily -What 'cluster parameter group' -Cluster)) {
            Write-Host "  Cancelled - nothing created." -ForegroundColor Yellow
            return
        }
        if (-not (Confirm-BGCreateGroupDrop -SourcePG $plan.CurrentParameterGroup -TargetPG $plan.TargetParameterGroup -Family $plan.TargetFamily -SourceFamily $plan.CurrentFamily -What 'parameter group')) {
            Write-Host "  Cancelled - nothing created." -ForegroundColor Yellow
            return
        }
        if ($plan.TargetParameterGroup -and $plan.CurrentParameterGroup -and $plan.TargetParameterGroup -ne $plan.CurrentParameterGroup) {
            $cmpChoice = "$(Read-Host "Compare parameter groups '$($plan.CurrentParameterGroup)' vs '$($plan.TargetParameterGroup)'? (y/N)")".Trim()
            if ($cmpChoice -eq 'y') { Compare-ParameterGroups -SourcePG $plan.CurrentParameterGroup -TargetPG $plan.TargetParameterGroup | Out-Null }
        }

        # 4. Change number + deployment name
        Show-Header
        $change = Read-BGCreateChangeNumber
        $plan.ChangeNumber = $change
        $plan.ChangeTag = ConvertTo-BGCreateTagValue -Text $change
        if ($change -and -not (ConvertTo-BGCreateNamePart -Text $change)) {
            Write-Host "  The change number has no letters or digits usable in a name - the default name has no change part." -ForegroundColor DarkGray
        }
        $existingNames = $null
        $fetchedBgsForPreflight = $null
        try {
            $fetchedBgsForPreflight = @(@(Get-BlueGreenDeployments -Force -ThrowOnError) | Where-Object { $_ })
            $existingNames = @($fetchedBgsForPreflight | ForEach-Object { [string]$_.BlueGreenDeploymentName } | Where-Object { $_ })
        } catch {
            Write-Host "Could not list existing Blue/Green deployments ($(Get-AwsErrorKind $_)) - the name is checked again before creating." -ForegroundColor Yellow
        }
        $defaultName = Get-BGCreateFreeName -SourceId $plan.SourceId -Change $change -ExistingNames $existingNames
        $nameResult = Read-BGCreateDeploymentName -DefaultName $defaultName -ExistingNames $existingNames
        if ($nameResult.Action -ne 'OK') { return }
        $plan.Name = $nameResult.Name
        Write-Host "Green DB Identifier:     (Generated automatically by AWS)" -ForegroundColor Gray

        # 5. Advanced options (RDS instances only)
        $adv = Read-BGCreateAdvancedOptions -Plan $plan
        if ($adv -ne 'OK') { return }

        # 6. Pre-flight checks on fresh data (with optional auto-fix & re-check for PG logical replication / reboot)
        Show-Header
        Write-Host "Running pre-flight checks for '$($plan.Name)'..." -ForegroundColor Cyan
        $buildPf = {
            $h = @{ SourceInstanceId = $plan.InstanceId; DeploymentName = $plan.Name; CachedInstance = $sourceObj }
            if ($plan.TargetVersion) { $h.TargetEngineVersion = $plan.TargetVersion }
            if ($plan.TargetFamily) { $h.TargetFamily = $plan.TargetFamily }
            if ($plan.TargetParameterGroup) { $h.TargetParameterGroupName = $plan.TargetParameterGroup }
            if ($plan.TargetClusterParameterGroup) { $h.TargetClusterParameterGroupName = $plan.TargetClusterParameterGroup }
            if ($plan.TargetInstanceClass) { $h.TargetInstanceClass = $plan.TargetInstanceClass }
            if ($null -ne $fetchedBgsForPreflight) { $h.KnownBlueGreenDeployments = $fetchedBgsForPreflight }
            return $h
        }
        $pf = & $buildPf
        $checks = @(Test-BGDeploymentPreflight @pf)
        Show-BGPreflightResults -Results $checks
        $autoFix = Invoke-BGPreflightAutoFix -Results $checks -Plan $plan -SourceInstance $sourceObj
        if ($autoFix.Fixed) {
            if ($autoFix.RefreshedSource) { $sourceObj = $autoFix.RefreshedSource }
            $fetchedBgsForPreflight = $null
            $pf = & $buildPf
            $checks = @(Test-BGDeploymentPreflight @pf)
            Show-BGPreflightResults -Results $checks
        }
        $cmdArgs = @(Get-BGCreateCommandArguments -Plan $plan)
        if (-not (Confirm-BGPreflightResults -Results $checks -Arguments $cmdArgs)) {
            Write-Host "Blue/Green deployment creation cancelled." -ForegroundColor Yellow
            $null = Read-Host 'Press Enter to menu...'
            return
        }

        # 7. Summary + typed confirmation (PROD: the source name)
        Show-BGCreateSummary -Plan $plan -Arguments $cmdArgs
        Show-RdsPlannedCommand -Arguments $cmdArgs -Label 'Create command'
        if (-not (Confirm-CriticalAction -Action 'CREATE' -Resources @($plan.SourceId))) {
            $null = Read-Host 'Press Enter to menu...'
            return
        }

        # 8. Optional SSG-MONITORING toggle on the source instance (M) - only AFTER the confirmation (BG-4):
        #    cancelling the wizard must not leave a changed tag on the production instance.
        Invoke-BGCreateMonitoringStep -InstanceId $plan.InstanceId

        # 9. Create
        $createdBgId = Invoke-BGCreateDeployment -Plan $plan -Arguments $cmdArgs
        if ($createdBgId -and $linkedRrPaths.Count -gt 0) {
            Set-BGReadReplicaDeploymentLink -StatePaths $linkedRrPaths -BGDeploymentId $createdBgId -BGDeploymentName $plan.Name
        }
        $null = Read-Host 'Press Enter to menu...'
    } catch {
        # Never take the whole tool down: report, log the details and go back to the menu.
        Write-Log "Unexpected error in the Blue/Green wizard ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        if ($_.ScriptStackTrace) { Write-Log "Script Stack Trace:`n$($_.ScriptStackTrace)" -NoConsole }
        $null = Read-Host 'Press Enter to menu...'
    } finally {
        if ($prefetchJob) { Remove-BGCreatePrefetchJob -Job $prefetchJob }
    }
}
# --- BLUE/GREEN DEPLOYMENT PRE-FLIGHT VALIDATOR ---
# Test-BGDeploymentPreflight runs after all wizard choices and before the create call. It works on FRESH
# data (describe calls), returns rows { Check; Status = PASS|WARN|FAIL; Detail } and never throws: an API
# error inside a check becomes WARN 'could not verify (<kind>)'.
# Show-BGPreflightResults prints the coloured table; Confirm-BGPreflightResults asks FORCE for FAILs and
# Enter for WARNs.

function global:New-BGPreflightResult {
    param([string]$Check, [ValidateSet('PASS', 'WARN', 'FAIL')][string]$Status, [string]$Detail)
    return [PSCustomObject]@{ Check = $Check; Status = $Status; Detail = $Detail }
}

function global:Get-BGPreflightParameterValue {
    # Value of one user-modified parameter in a DB parameter group (-Cluster: DB cluster parameter group); $null when not set.
    # Uses --source user so RDS returns 1 small page instead of all ~450 engine defaults. Throws on API errors.
    param([Parameter(Mandatory = $true)][string]$Group, [Parameter(Mandatory = $true)][string]$Parameter, [switch]$Cluster)
    $query = "Parameters[?ParameterName=='$Parameter'].ParameterValue"
    $cmd = if ($Cluster) { @('rds', 'describe-db-cluster-parameters', '--db-cluster-parameter-group-name', $Group) } else { @('rds', 'describe-db-parameters', '--db-parameter-group-name', $Group) }
    $vals = @(Invoke-AwsJson -Arguments ($cmd + @('--query', $query, '--source', 'user', '--profile', $global:AWSProfile)))
    return @($vals | Where-Object { $null -ne $_ } | ForEach-Object { "$_".Trim() } | Where-Object { $_ -ne '' })[0]
}

function global:Get-BGPreflightGroupFamilyResult {
    # Checks that a chosen (custom) target parameter group belongs to the target family.
    param([Parameter(Mandatory = $true)][string]$Name, [string]$ExpectedFamily, [switch]$Cluster)
    $check = if ($Cluster) { 'Target cluster param group' } else { 'Target parameter group' }
    try {
        if ($Cluster) {
            $out = Invoke-AWS-WithRetry -Arguments @('rds', 'describe-db-cluster-parameter-groups', '--db-cluster-parameter-group-name', $Name,
                '--query', 'DBClusterParameterGroups[0].DBParameterGroupFamily', '--output', 'text', '--profile', $global:AWSProfile)
        } else {
            $out = Invoke-AWS-WithRetry -Arguments @('rds', 'describe-db-parameter-groups', '--db-parameter-group-name', $Name,
                '--query', 'DBParameterGroups[0].DBParameterGroupFamily', '--output', 'text', '--profile', $global:AWSProfile)
        }
        $fam = (@($out) -join '').Trim()
        if (-not $fam -or $fam -eq 'None') { return (New-BGPreflightResult $check 'WARN' "could not verify (no family returned for '$Name')") }
        if (-not $ExpectedFamily) { return (New-BGPreflightResult $check 'WARN' "'$Name' is $fam - could not verify (target family unknown)") }
        if ($fam -eq $ExpectedFamily) { return (New-BGPreflightResult $check 'PASS' "'$Name' ($fam)") }
        return (New-BGPreflightResult $check 'FAIL' "'$Name' belongs to family $fam, but the target version needs $ExpectedFamily")
    } catch {
        $kind = Get-AwsErrorKind $_
        if ($kind -eq 'NotFound') { return (New-BGPreflightResult $check 'FAIL' "parameter group '$Name' does not exist") }
        return (New-BGPreflightResult $check 'WARN' "could not verify ($kind)")
    }
}

function global:Test-BGDeploymentPreflight {
    <#
    .DESCRIPTION
    Pre-flight validation of a Blue/Green deployment request. Returns objects
    { Check; Status = PASS|WARN|FAIL; Detail }. Never throws.
    -SourceInstanceId is the selected DB instance (for Aurora a member of the source cluster).
    -CachedInstance is used only when the fresh describe fails.
    Checks: source status, engine support, Multi-AZ DB cluster, automated backups, existing Blue/Green
    deployments (source or target), read replica source / replicas, parameter apply status,
    rds.logical_replication (PostgreSQL) / binlog_format (Aurora MySQL), target engine version, target parameter group family(ies),
    deployment name (valid + unique).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$SourceInstanceId,
        [string]$DeploymentName,
        [string]$TargetEngineVersion,
        [string]$TargetFamily,
        [string]$TargetParameterGroupName,
        [string]$TargetClusterParameterGroupName,
        [string]$TargetInstanceClass,
        [object]$CachedInstance,
        [object[]]$KnownBlueGreenDeployments
    )
    $results = New-Object System.Collections.Generic.List[object]
    $supported = @(Get-BGCreateSupportedEngines)
    try {
        # --- Stage 1 (parallel): fresh source instance + BG list (if not just fetched) + target PG family checks ---
        $s1Specs = New-Object System.Collections.Generic.List[object]
        $s1Specs.Add(@{ Key = 'inst'; Args = @('rds', 'describe-db-instances', '--db-instance-identifier', $SourceInstanceId, '--profile', $global:AWSProfile) })
        $hasKnownBgs = $PSBoundParameters.ContainsKey('KnownBlueGreenDeployments') -and ($null -ne $KnownBlueGreenDeployments)
        if (-not $hasKnownBgs) {
            $s1Specs.Add(@{ Key = 'bgs'; Args = @('rds', 'describe-blue-green-deployments', '--profile', $global:AWSProfile) })
        }
        if ($TargetParameterGroupName) {
            $s1Specs.Add(@{ Key = 'tpg'; Json = $false; Args = @('rds', 'describe-db-parameter-groups', '--db-parameter-group-name', $TargetParameterGroupName, '--query', 'DBParameterGroups[0].DBParameterGroupFamily', '--output', 'text', '--profile', $global:AWSProfile) })
        }
        if ($TargetClusterParameterGroupName) {
            $s1Specs.Add(@{ Key = 'tcpg'; Json = $false; Args = @('rds', 'describe-db-cluster-parameter-groups', '--db-cluster-parameter-group-name', $TargetClusterParameterGroupName, '--query', 'DBClusterParameterGroups[0].DBParameterGroupFamily', '--output', 'text', '--profile', $global:AWSProfile) })
        }
        $s1 = Invoke-ParallelAwsRead -Specs $s1Specs.ToArray() -ThrottleLimit 4

        $inst = $null
        $instKind = $null
        $ri = $s1['inst']
        if ($ri -and $ri.Ok) {
            if ($ri.Data -and $ri.Data.DBInstances) { $inst = @($ri.Data.DBInstances)[0] }
            if (-not $inst) { $instKind = 'NotFound' }
        } else {
            $instKind = if ($ri) { $ri.Kind } else { 'Unknown' }
        }
        $fromCache = $false
        if ($instKind -eq 'NotFound') {
            $results.Add((New-BGPreflightResult 'Source instance' 'FAIL' "DB instance '$SourceInstanceId' was not found (deleted or renamed?)"))
            $inst = $null
        } elseif ($instKind) {
            $inst = $CachedInstance
            if (-not $inst) { try { $inst = Get-CurrentInstanceObject -InstanceId $SourceInstanceId } catch { $inst = $null } }
            $fromCache = $true
            $results.Add((New-BGPreflightResult 'Source instance' 'WARN' "could not verify ($instKind) - the checks below use cached data"))
        }

        # Blue/Green deployments (needed for the "already part of" and the name checks)
        $bgs = @()
        $bgKind = $null
        if ($hasKnownBgs) {
            $bgs = @($KnownBlueGreenDeployments | Where-Object { $_ })
        } else {
            $rb = $s1['bgs']
            if ($rb -and $rb.Ok) {
                $bgs = if ($rb.Data -and $rb.Data.BlueGreenDeployments) { @($rb.Data.BlueGreenDeployments | Where-Object { $_ }) } else { @() }
            } else {
                $bgKind = if ($rb) { $rb.Kind } else { 'Unknown' }
            }
        }

        $isAurora = $false
        $isPostgres = $false
        $isAuroraMySql = $false
        $srcGrp = $null
        $isMajorTarget = $false

        if ($inst) {
            $engine = "$($inst.Engine)".Trim().ToLowerInvariant()
            $clusterId = "$($inst.DBClusterIdentifier)".Trim()
            $isAurora = ($engine -like 'aurora*') -and ($clusterId -ne '')
            $isPostgres = @('postgres', 'aurora-postgresql') -contains $engine
            $cluster = $null
            $clusterKind = $null
            $members = @($inst)
            if ($isAurora) {
                $aurRes = Invoke-ParallelAwsRead -Specs @(
                    @{ Key = 'cl';  Args = @('rds', 'describe-db-clusters', '--db-cluster-identifier', $clusterId, '--profile', $global:AWSProfile) }
                    @{ Key = 'mem'; Args = @('rds', 'describe-db-instances', '--filters', "Name=db-cluster-id,Values=$clusterId", '--profile', $global:AWSProfile) }
                ) -ThrottleLimit 2
                if ($aurRes['cl'] -and $aurRes['cl'].Ok) {
                    if ($aurRes['cl'].Data -and $aurRes['cl'].Data.DBClusters) { $cluster = @($aurRes['cl'].Data.DBClusters)[0] }
                    if (-not $cluster) { $clusterKind = 'NotFound' }
                } else {
                    $clusterKind = if ($aurRes['cl']) { $aurRes['cl'].Kind } else { 'Unknown' }
                }
                if ($aurRes['mem'] -and $aurRes['mem'].Ok -and $aurRes['mem'].Data -and $aurRes['mem'].Data.DBInstances) {
                    $fresh = @(@($aurRes['mem'].Data.DBInstances) | Where-Object { $_ })
                    if ($fresh.Count -gt 0) { $members = $fresh }
                }
            }

            # Source status
            try {
                if ($isAurora) {
                    if ($clusterKind) {
                        $results.Add((New-BGPreflightResult 'Source status' 'WARN' "could not verify ($clusterKind)"))
                    } else {
                        $cs = [string]$cluster.Status
                        $notAvail = @($members | Where-Object { [string]$_.DBInstanceStatus -ne 'available' } | ForEach-Object { "$($_.DBInstanceIdentifier) is '$($_.DBInstanceStatus)'" })
                        if ($cs -ne 'available') {
                            $results.Add((New-BGPreflightResult 'Source status' 'FAIL' "cluster '$clusterId' is '$cs' - it must be 'available'"))
                        } elseif ($notAvail.Count -gt 0) {
                            $results.Add((New-BGPreflightResult 'Source status' 'WARN' "cluster is available, but $($notAvail -join ', ')"))
                        } else {
                            $results.Add((New-BGPreflightResult 'Source status' 'PASS' "cluster '$clusterId' and $($members.Count) instance(s) available"))
                        }
                    }
                } else {
                    $st = [string]$inst.DBInstanceStatus
                    if ($fromCache) {
                        $results.Add((New-BGPreflightResult 'Source status' 'WARN' "could not verify ($instKind) - cached status '$st'"))
                    } elseif ($st -eq 'available') {
                        $results.Add((New-BGPreflightResult 'Source status' 'PASS' 'available'))
                    } else {
                        $results.Add((New-BGPreflightResult 'Source status' 'FAIL' "status is '$st' - it must be 'available'"))
                    }
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Source status' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }

            # Engine supported by Blue/Green
            if ($supported -contains $engine) {
                $results.Add((New-BGPreflightResult 'Engine supported' 'PASS' $engine))
            } else {
                $results.Add((New-BGPreflightResult 'Engine supported' 'FAIL' "'$engine' is not supported by RDS Blue/Green deployments (supported: $($supported -join ', '))"))
            }

            # Multi-AZ DB cluster (non-Aurora engine with a cluster id)
            if ($clusterId -and -not ($engine -like 'aurora*')) {
                $results.Add((New-BGPreflightResult 'Multi-AZ DB cluster' 'FAIL' "the instance is a member of the Multi-AZ DB cluster '$clusterId' - not supported"))
            } else {
                $results.Add((New-BGPreflightResult 'Multi-AZ DB cluster' 'PASS' 'not a Multi-AZ DB cluster member'))
            }

            # Managed master password in AWS Secrets Manager (RDS instances; Aurora clusters are checked in Get-BGPreflightAuroraDocRows)
            if (-not $isAurora) {
                $instSecretArn = Get-RdsMasterSecretArn -Resource $inst
                if ($instSecretArn) {
                    $results.Add((New-BGPreflightResult 'Master password' 'FAIL' "managed by AWS Secrets Manager ($instSecretArn) - AWS Blue/Green deployments do not support Secrets Manager managed passwords (use in-place Upgrade Database Engine)"))
                }
            }

            # Automated backups
            try {
                if ($isAurora -and $clusterKind) {
                    $results.Add((New-BGPreflightResult 'Automated backups' 'WARN' "could not verify ($clusterKind)"))
                } else {
                    $ret = if ($isAurora) { $cluster.BackupRetentionPeriod } else { $inst.BackupRetentionPeriod }
                    if ($null -eq $ret -or "$ret" -notmatch '^\d+$') {
                        $results.Add((New-BGPreflightResult 'Automated backups' 'WARN' 'could not verify (no BackupRetentionPeriod in the response)'))
                    } elseif ([int]"$ret" -gt 0) {
                        $results.Add((New-BGPreflightResult 'Automated backups' 'PASS' "retention $ret day(s)"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Automated backups' 'FAIL' 'automated backups are disabled (BackupRetentionPeriod = 0) - enable them first'))
                    }
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Automated backups' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }

            # Already the source or target of a Blue/Green deployment
            try {
                if ($bgKind) {
                    $results.Add((New-BGPreflightResult 'Existing Blue/Green' 'WARN' "could not verify ($bgKind)"))
                } else {
                    $ids = @(@($inst.DBInstanceIdentifier) + @($members | ForEach-Object { $_.DBInstanceIdentifier }) + @($(if ($isAurora) { $clusterId })) |
                        Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
                    $hits = New-Object System.Collections.Generic.List[string]
                    foreach ($bg in $bgs) {
                        $roles = New-Object System.Collections.Generic.List[string]
                        if ($bg.Source -and $ids -contains (Get-RdsArnInfo -Arn ([string]$bg.Source)).Id) { $roles.Add('source') }
                        if ($bg.Target -and $ids -contains (Get-RdsArnInfo -Arn ([string]$bg.Target)).Id) { $roles.Add('target') }
                        foreach ($sd in @($bg.SwitchoverDetails)) {
                            if (-not $sd) { continue }
                            if ($sd.SourceMember -and $ids -contains (Get-RdsArnInfo -Arn ([string]$sd.SourceMember)).Id -and -not $roles.Contains('source')) { $roles.Add('source') }
                            if ($sd.TargetMember -and $ids -contains (Get-RdsArnInfo -Arn ([string]$sd.TargetMember)).Id -and -not $roles.Contains('target')) { $roles.Add('target') }
                        }
                        if ($roles.Count -gt 0) {
                            $hits.Add("'$($bg.BlueGreenDeploymentName)' ($($bg.BlueGreenDeploymentIdentifier), $($bg.Status)) as $($roles -join '/')")
                        }
                    }
                    if ($hits.Count -gt 0) {
                        $results.Add((New-BGPreflightResult 'Existing Blue/Green' 'FAIL' "already part of $($hits -join '; ') - delete that deployment first"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Existing Blue/Green' 'PASS' 'not part of another Blue/Green deployment'))
                    }
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Existing Blue/Green' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }

            # The source is itself a replica
            try {
                if ($isAurora) {
                    if ($clusterKind) {
                        $results.Add((New-BGPreflightResult 'Source is a read replica' 'WARN' "could not verify ($clusterKind)"))
                    } elseif ($cluster.ReplicationSourceIdentifier) {
                        $results.Add((New-BGPreflightResult 'Source is a read replica' 'WARN' "the cluster is itself a replica of '$($cluster.ReplicationSourceIdentifier)' - check the Blue/Green limitations for replicas"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Source is a read replica' 'PASS' 'no'))
                    }
                } else {
                    $srcOf = [string]$inst.ReadReplicaSourceDBInstanceIdentifier
                    if (-not $srcOf) { $srcOf = [string]$inst.ReadReplicaSourceDBClusterIdentifier }
                    if ($srcOf) {
                        $results.Add((New-BGPreflightResult 'Source is a read replica' 'WARN' "the source is itself a read replica of '$srcOf' - check the Blue/Green limitations for replicas"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Source is a read replica' 'PASS' 'no'))
                    }
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Source is a read replica' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }

            # The source has read replicas
            try {
                if ($isAurora -and $clusterKind) {
                    $results.Add((New-BGPreflightResult 'Read replicas' 'WARN' "could not verify ($clusterKind)"))
                } else {
                    $reps = if ($isAurora) { @($cluster.ReadReplicaIdentifiers) } else { @($inst.ReadReplicaDBInstanceIdentifiers) + @($inst.ReadReplicaDBClusterIdentifiers) }
                    $reps = @($reps | Where-Object { $_ } | ForEach-Object { [string]$_ })
                    if ($reps.Count -gt 0) {
                        $results.Add((New-BGPreflightResult 'Read replicas' 'WARN' "$($reps.Count) replica(s): $($reps -join ', ') - standard procedure: document and delete before BG (if kept, recreated in green; cross-Region replicas are not supported)"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Read replicas' 'PASS' 'none'))
                    }
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Read replicas' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }

            # Parameter groups applied (pending-reboot blocks logical replication changes)
            try {
                $pending = New-Object System.Collections.Generic.List[string]
                foreach ($m in $members) {
                    foreach ($g in @($m.DBParameterGroups)) {
                        if ($g -and $g.ParameterApplyStatus -and [string]$g.ParameterApplyStatus -ne 'in-sync') {
                            $pending.Add("$($m.DBInstanceIdentifier): $($g.DBParameterGroupName) is $($g.ParameterApplyStatus)")
                        }
                    }
                }
                if ($isAurora -and $cluster) {
                    foreach ($cm in @($cluster.DBClusterMembers)) {
                        if ($cm -and $cm.DBClusterParameterGroupStatus -and [string]$cm.DBClusterParameterGroupStatus -ne 'in-sync') {
                            $pending.Add("$($cm.DBInstanceIdentifier): cluster parameter group is $($cm.DBClusterParameterGroupStatus)")
                        }
                    }
                }
                if ($pending.Count -gt 0) {
                    # W-8: the parameters that make replication work (rds.logical_replication, binlog_format) need the reboot first
                    if ($isPostgres -or ($engine -eq 'aurora-mysql' -and $isAurora)) {
                        $results.Add((New-BGPreflightResult 'Parameter apply status' 'FAIL' "$($pending -join '; ') - reboot the source first (replication settings are applied only after a reboot)"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Parameter apply status' 'WARN' "$($pending -join '; ') - reboot to apply the pending changes before creating"))
                    }
                } else {
                    $results.Add((New-BGPreflightResult 'Parameter apply status' 'PASS' 'in-sync'))
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Parameter apply status' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }

            # Replication prerequisites in the source (cluster) parameter group:
            # PostgreSQL / Aurora PostgreSQL need rds.logical_replication = 1, Aurora MySQL needs binary logging.
            $isAuroraMySql = ($engine -eq 'aurora-mysql') -and $isAurora
            if ($isPostgres -or $isAuroraMySql) {
                $pName = if ($isPostgres) { 'rds.logical_replication' } else { 'binlog_format' }
                try {
                    if ($isAurora) {
                        if ($cluster) { $srcGrp = [string]$cluster.DBClusterParameterGroup }
                    } else {
                        $pg0 = @(@($inst.DBParameterGroups) | Where-Object { $_ -and $_.DBParameterGroupName })[0]
                        if ($pg0) { $srcGrp = [string]$pg0.DBParameterGroupName }
                    }
                    if (-not $srcGrp) {
                        $why = if ($clusterKind) { $clusterKind } else { 'parameter group unknown' }
                        $results.Add((New-BGPreflightResult $pName 'WARN' "could not verify ($why)"))
                    } else {
                        $val = Get-BGPreflightParameterValue -Group $srcGrp -Parameter $pName -Cluster:$isAurora
                        $kindOfGroup = if ($isAurora) { 'DB cluster parameter group' } else { 'DB parameter group' }
                        if ($isPostgres) {
                            if (@('1', 'on') -contains $val) {
                                $results.Add((New-BGPreflightResult $pName 'PASS' "$val in '$srcGrp'"))
                            } else {
                                $shown = if ($val) { "'$val'" } else { 'not set (default 0)' }
                                $results.Add((New-BGPreflightResult $pName 'FAIL' "$shown in '$srcGrp' - set rds.logical_replication = 1 in a custom $kindOfGroup (default groups cannot be changed) and reboot the source"))
                            }
                        } else {
                            if ($val -and $val -ne 'OFF') {
                                $results.Add((New-BGPreflightResult $pName 'PASS' "binary logging on ($val) in '$srcGrp'"))
                            } else {
                                $shown = if ($val) { "'$val'" } else { 'not set (default OFF)' }
                                $results.Add((New-BGPreflightResult $pName 'FAIL' "binary logging is off ($shown) in '$srcGrp' - set binlog_format (e.g. ROW) in a custom $kindOfGroup and reboot the writer"))
                            }
                        }
                    }
                } catch {
                    $results.Add((New-BGPreflightResult $pName 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
                }
            }

            # Target engine version must be a valid upgrade target of the CURRENT version
            if ($TargetEngineVersion) {
                try {
                    $curVer = if ($isAurora -and $cluster -and $cluster.EngineVersion) { [string]$cluster.EngineVersion } else { [string]$inst.EngineVersion }
                    $info = Get-EngineVersionInfo -Engine $engine -EngineVersion $curVer
                    if (-not $info) {
                        $results.Add((New-BGPreflightResult 'Target engine version' 'WARN' "could not verify (no engine version data for $engine $curVer)"))
                    } else {
                        $valid = @(@($info.ValidUpgradeTarget) | Where-Object { $_ -and $_.EngineVersion })
                        $hit = @($valid | Where-Object { [string]$_.EngineVersion -eq $TargetEngineVersion })[0]
                        if ($hit) {
                            $isMajorTarget = ($hit.IsMajorVersionUpgrade -eq $true)
                            $major = if ($isMajorTarget) { ' (major upgrade)' } else { '' }
                            $results.Add((New-BGPreflightResult 'Target engine version' 'PASS' "$curVer -> $TargetEngineVersion$major"))
                        } else {
                            $list = @($valid | Get-SortedEngineVersions -Property EngineVersion | ForEach-Object { [string]$_.EngineVersion })
                            $shownList = if ($list.Count -eq 0) { 'none' } elseif ($list.Count -le 8) { $list -join ', ' } else { ($list[0..7] -join ', ') + ", ... (+$($list.Count - 8))" }
                            $results.Add((New-BGPreflightResult 'Target engine version' 'FAIL' "$TargetEngineVersion is not a valid upgrade target for $engine $curVer (valid: $shownList)"))
                        }
                    }
                } catch {
                    $results.Add((New-BGPreflightResult 'Target engine version' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
                }
            }
        }

        # Chosen custom target parameter group(s) must belong to the target family (pre-fetched in Stage 1)
        if ($TargetParameterGroupName) {
            $rtpg = $s1['tpg']
            if ($rtpg -and $rtpg.Ok) {
                $fam = ([string]$rtpg.Raw).Trim()
                if (-not $fam -or $fam -eq 'None') { $results.Add((New-BGPreflightResult 'Target parameter group' 'WARN' "could not verify (no family returned for '$TargetParameterGroupName')")) }
                elseif (-not $TargetFamily) { $results.Add((New-BGPreflightResult 'Target parameter group' 'WARN' "'$TargetParameterGroupName' is $fam - could not verify (target family unknown)")) }
                elseif ($fam -eq $TargetFamily) { $results.Add((New-BGPreflightResult 'Target parameter group' 'PASS' "'$TargetParameterGroupName' ($fam)")) }
                else { $results.Add((New-BGPreflightResult 'Target parameter group' 'FAIL' "'$TargetParameterGroupName' belongs to family $fam, but the target version needs $TargetFamily")) }
            } elseif ($rtpg -and $rtpg.Kind -eq 'NotFound') {
                $results.Add((New-BGPreflightResult 'Target parameter group' 'FAIL' "parameter group '$TargetParameterGroupName' does not exist"))
            } else {
                $results.Add((New-BGPreflightResult 'Target parameter group' 'WARN' "could not verify ($(if ($rtpg) { $rtpg.Kind } else { 'Unknown' }))"))
            }
        }
        if ($TargetClusterParameterGroupName) {
            $rtcpg = $s1['tcpg']
            if ($rtcpg -and $rtcpg.Ok) {
                $fam = ([string]$rtcpg.Raw).Trim()
                if (-not $fam -or $fam -eq 'None') { $results.Add((New-BGPreflightResult 'Target cluster param group' 'WARN' "could not verify (no family returned for '$TargetClusterParameterGroupName')")) }
                elseif (-not $TargetFamily) { $results.Add((New-BGPreflightResult 'Target cluster param group' 'WARN' "'$TargetClusterParameterGroupName' is $fam - could not verify (target family unknown)")) }
                elseif ($fam -eq $TargetFamily) { $results.Add((New-BGPreflightResult 'Target cluster param group' 'PASS' "'$TargetClusterParameterGroupName' ($fam)")) }
                else { $results.Add((New-BGPreflightResult 'Target cluster param group' 'FAIL' "'$TargetClusterParameterGroupName' belongs to family $fam, but the target version needs $TargetFamily")) }
            } elseif ($rtcpg -and $rtcpg.Kind -eq 'NotFound') {
                $results.Add((New-BGPreflightResult 'Target cluster param group' 'FAIL' "parameter group '$TargetClusterParameterGroupName' does not exist"))
            } else {
                $results.Add((New-BGPreflightResult 'Target cluster param group' 'WARN' "could not verify ($(if ($rtcpg) { $rtcpg.Kind } else { 'Unknown' }))"))
            }
        }

        # Replication prerequisites in the target (Green) parameter group when it differs from source
        if ($inst -and ($isPostgres -or $isAuroraMySql)) {
            $tgtGrpCheckName = if ($isAurora) { 'Target cluster param group' } else { 'Target parameter group' }
            $tgtGrpFailed = (@($results | Where-Object { $_.Check -eq $tgtGrpCheckName -and $_.Status -eq 'FAIL' }).Count -gt 0)
            $tgtGrp = if ($isAurora) { $TargetClusterParameterGroupName } else { $TargetParameterGroupName }
            if (-not $tgtGrp -and $isMajorTarget -and $TargetFamily) {
                $tgtGrp = "default.$TargetFamily"
            }
            if (-not $tgtGrpFailed -and $tgtGrp -and ($tgtGrp -ine $srcGrp)) {
                $pName = if ($isPostgres) { 'rds.logical_replication' } else { 'binlog_format' }
                $kindOfGroup = if ($isAurora) { 'DB cluster parameter group' } else { 'DB parameter group' }
                try {
                    $tVal = Get-BGPreflightParameterValue -Group $tgtGrp -Parameter $pName -Cluster:$isAurora
                    if ($isPostgres) {
                        if (@('1', 'on') -contains $tVal) {
                            $results.Add((New-BGPreflightResult "Target $pName" 'PASS' "$tVal in '$tgtGrp'"))
                        } else {
                            $tShown = if ($tVal) { "'$tVal'" } else { 'not set (default 0)' }
                            $results.Add((New-BGPreflightResult "Target $pName" 'FAIL' "$tShown in '$tgtGrp' - set rds.logical_replication = 1 in a custom target $kindOfGroup (default groups cannot be changed)"))
                        }
                    } else {
                        if ($tVal -and $tVal -ne 'OFF') {
                            $results.Add((New-BGPreflightResult "Target $pName" 'PASS' "binary logging on ($tVal) in '$tgtGrp'"))
                        } else {
                            $tShown = if ($tVal) { "'$tVal'" } else { 'not set (default OFF)' }
                            $results.Add((New-BGPreflightResult "Target $pName" 'FAIL' "binary logging is off ($tShown) in '$tgtGrp' - set binlog_format (e.g. ROW) in a custom target $kindOfGroup"))
                        }
                    }
                } catch {
                    $results.Add((New-BGPreflightResult "Target $pName" 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
                }
            }
        }

        # Deployment name: valid and unique
        # R1 (44c): requirement table, orderable class (DBO-8), documented Aurora limits (DBO-9)
        if ($inst) {
            foreach ($r in @(Get-BGPreflightR1Results -Inst $inst -Cluster $cluster -Engine $engine -IsAurora:$isAurora -TargetEngineVersion $TargetEngineVersion -TargetInstanceClass $TargetInstanceClass)) { $results.Add($r) }
        }
        if ($PSBoundParameters.ContainsKey('DeploymentName')) {
            try {
                $problem = Get-BGCreateNameError -Name $DeploymentName
                if ($problem) {
                    $results.Add((New-BGPreflightResult 'Deployment name' 'FAIL' "'$DeploymentName': $problem"))
                } elseif ($bgKind) {
                    $results.Add((New-BGPreflightResult 'Deployment name' 'WARN' "'$DeploymentName' is valid; uniqueness could not be verified ($bgKind)"))
                } else {
                    $dup = @($bgs | Where-Object { [string]$_.BlueGreenDeploymentName -eq $DeploymentName })[0]
                    if ($dup) {
                        $results.Add((New-BGPreflightResult 'Deployment name' 'FAIL' "a deployment named '$DeploymentName' already exists ($($dup.BlueGreenDeploymentIdentifier), $($dup.Status))"))
                    } else {
                        $results.Add((New-BGPreflightResult 'Deployment name' 'PASS' "'$DeploymentName' is valid and unique"))
                    }
                }
            } catch {
                $results.Add((New-BGPreflightResult 'Deployment name' 'WARN' "could not verify ($(Get-AwsErrorKind $_))"))
            }
        }
    } catch {
        $results.Add((New-BGPreflightResult 'Pre-flight' 'WARN' "could not complete all checks ($(Get-AwsErrorKind $_)): $($_.Exception.Message)"))
    }
    return $results.ToArray()
}

function global:Show-BGPreflightResults {
    # Coloured table of Test-BGDeploymentPreflight results (also written to the log file).
    param([object[]]$Results)
    Write-Host ""
    Write-Host "Pre-flight checks" -ForegroundColor Cyan
    Write-Host ("  {0,-28} {1,-6} {2}" -f 'Check', 'Result', 'Detail') -ForegroundColor White
    Write-Host ("  " + ('-' * 100)) -ForegroundColor DarkGray
    foreach ($r in @($Results)) {
        if (-not $r) { continue }
        $color = if ($r.Status -eq 'PASS') { 'Green' } elseif ($r.Status -eq 'WARN') { 'Yellow' } else { 'Red' }
        Write-Host ("  {0,-28} {1,-6} {2}" -f $r.Check, $r.Status, $r.Detail) -ForegroundColor $color
        Write-Log "Pre-flight [$($r.Status)] $($r.Check): $($r.Detail)" -NoConsole
    }
}

function global:Confirm-BGPreflightResults {
    <#
    .DESCRIPTION
    Decides whether the wizard may continue: any FAIL blocks unless the user types FORCE (audited);
    WARNs need Enter ('q' cancels). Returns $true to continue.
    #>
    param([object[]]$Results, [string[]]$Arguments = @())
    $fails = @(@($Results) | Where-Object { $_ -and $_.Status -eq 'FAIL' })
    $warns = @(@($Results) | Where-Object { $_ -and $_.Status -eq 'WARN' })
    Write-Host ""
    if ($fails.Count -gt 0) {
        Write-Host "$($fails.Count) pre-flight check(s) FAILED - AWS will most likely reject the request, or the deployment/switchover will not work." -ForegroundColor Red
        $resp = "$(Read-Host 'Type FORCE to continue anyway, or press Enter to cancel')".Trim()
        if ($resp -ceq 'FORCE') {
            $failed = (@($fails | ForEach-Object { $_.Check }) -join ', ')
            Write-Log "Pre-flight failures overridden with FORCE: $failed" -ForegroundColor DarkYellow
            if (@($Arguments).Count -gt 0) { Write-AuditLog -Arguments $Arguments -Result 'INFO' -Message "Pre-flight FAIL overridden with FORCE: $failed" }
            return $true
        }
        return $false
    }
    if ($warns.Count -gt 0) {
        $resp = "$(Read-Host "$($warns.Count) warning(s) above - press Enter to continue or 'q' to cancel")".Trim()
        if ($resp -eq 'q') { return $false }
        return $true
    }
    Write-Host "All pre-flight checks passed." -ForegroundColor Green
    return $true
}
# --- PARAMETER GROUP COMPARISON ---

function global:Get-ParamGroupEffectiveParameters {
    <#
    .DESCRIPTION
    ALL parameters of one (cluster) parameter group with their effective value and source
    (user / engine-default / system), in ONE paginated call. Returns a hashtable
    ParameterName -> @{ Value; Source }. Throws on API errors.
    #>
    param([Parameter(Mandatory = $true)][string]$Name, [switch]$Cluster)
    if ($Cluster) {
        $data = Invoke-AwsJson -Arguments @("rds", "describe-db-cluster-parameters", "--db-cluster-parameter-group-name", $Name, "--profile", $global:AWSProfile)
    } else {
        $data = Invoke-AwsJson -Arguments @("rds", "describe-db-parameters", "--db-parameter-group-name", $Name, "--profile", $global:AWSProfile)
    }
    $map = @{}
    $list = if ($data -and $data.PSObject.Properties['Parameters']) { @($data.Parameters) } else { @($data) }
    foreach ($p in $list) {
        if (-not $p -or -not $p.ParameterName) { continue }
        $map[[string]$p.ParameterName] = [PSCustomObject]@{
            Value  = $(if ($null -ne $p.ParameterValue) { [string]$p.ParameterValue } else { $null })
            Source = [string]$p.Source
        }
    }
    return $map
}

function global:Format-ParamGroupValue {
    # How a parameter's effective value is shown: user value as-is, otherwise '(<source>: X)' / '(not set)'.
    param($Entry)
    if ($null -eq $Entry) { return '(not set)' }
    if ($Entry.Source -eq 'user') {
        if ([string]::IsNullOrEmpty($Entry.Value)) { return '(empty)' }
        return $Entry.Value
    }
    if ([string]::IsNullOrEmpty($Entry.Value)) { return '(not set)' }
    $src = if ($Entry.Source) { $Entry.Source } else { 'engine-default' }
    return "($($src): $($Entry.Value))"
}

function global:Get-ParamGroupDiff {
    <#
    .DESCRIPTION
    Compares the union of the USER-modified parameters of both groups against each side's EFFECTIVE
    value (case-sensitive: 'ON' and 'on' are different). Input: two maps from
    Get-ParamGroupEffectiveParameters. Returns rows Parameter / Source / Target / SourceOrigin / TargetOrigin.
    #>
    param([hashtable]$SourceParams, [hashtable]$TargetParams)
    if (-not $SourceParams) { $SourceParams = @{} }
    if (-not $TargetParams) { $TargetParams = @{} }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($SourceParams, $TargetParams)) {
        foreach ($k in @($m.Keys)) { if ($m[$k].Source -eq 'user' -and $seen.Add([string]$k)) { $names.Add([string]$k) } }
    }
    $names.Sort([StringComparer]::OrdinalIgnoreCase)
    $diffs = New-Object System.Collections.Generic.List[object]
    foreach ($n in $names) {
        $s = if ($SourceParams.ContainsKey($n)) { $SourceParams[$n] } else { $null }
        $t = if ($TargetParams.ContainsKey($n)) { $TargetParams[$n] } else { $null }
        $sv = if ($s) { [string]$s.Value } else { '' }
        $tv = if ($t) { [string]$t.Value } else { '' }
        $missingOnOneSide = ($null -eq $s) -ne ($null -eq $t)
        if (($sv -cne $tv) -or $missingOnOneSide) {
            $diffs.Add([PSCustomObject]@{
                Parameter    = $n
                Source       = Format-ParamGroupValue -Entry $s
                Target       = Format-ParamGroupValue -Entry $t
                SourceOrigin = $(if ($s) { $s.Source } else { 'missing' })
                TargetOrigin = $(if ($t) { $t.Source } else { 'missing' })
            })
        }
    }
    return $diffs.ToArray()
}

