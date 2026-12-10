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
                return $true
            }
            $elapsed = [int]((Get-Date) - $start).TotalSeconds
            Write-Host ("  [{0,4}s] '{1}' status: {2}" -f $elapsed, $ReplicaId, [string]$inst.DBInstanceStatus) -ForegroundColor DarkGray
        } catch {
            if ("$_" -match 'DBInstanceNotFound') {
                Write-Host "  Read Replica '$ReplicaId' has been deleted." -ForegroundColor Green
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
    if (-not $Plan.IsAurora) {
        if ($SourceInstance.PSObject.Properties['ReadReplicaDBInstanceIdentifiers'] -and $SourceInstance.ReadReplicaDBInstanceIdentifiers) {
            $rawRefs += @($SourceInstance.ReadReplicaDBInstanceIdentifiers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        }
    }
    if ($rawRefs.Count -eq 0) {
        if ($existingSaved.Count -gt 0) {
            $ids = (@($existingSaved | ForEach-Object { [string]$_.ReplicaId }) -join ', ')
            Write-Host "Found saved pre-BG Read Replica backup(s) for '$($Plan.SourceId)': $ids (will be linked to this BG deployment)." -ForegroundColor Cyan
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
    foreach ($ref in $rawRefs) {
        $parsed = Resolve-BGReadReplicaRef -Ref ([string]$ref) -PrimaryRegion $primaryRegion
        $dArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $parsed.ReplicaId, '--profile', $global:AWSProfile)
        if ($parsed.Region) { $dArgs += @('--region', $parsed.Region) }
        $rrInst = $null
        $rrTags = @()
        try {
            $resp = Invoke-AwsJson -Arguments $dArgs
            if ($resp -and $resp.DBInstances) { $rrInst = @($resp.DBInstances)[0] }
        } catch {
            Write-Host "  ERROR: Could not describe Read Replica '$($parsed.ReplicaId)' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host 'Press Enter to cancel...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
        if (-not $rrInst) {
            Write-Host "  ERROR: Read Replica '$($parsed.ReplicaId)' was not returned by AWS." -ForegroundColor Red
            Read-Host 'Press Enter to cancel...' | Out-Null
            return [PSCustomObject]@{ Action = 'Cancel'; StatePaths = @(); RefreshedSource = $SourceInstance }
        }
        if ($rrInst.DBInstanceArn) {
            $tArgs = @('rds', 'list-tags-for-resource', '--resource-name', [string]$rrInst.DBInstanceArn, '--profile', $global:AWSProfile)
            if ($parsed.Region) { $tArgs += @('--region', $parsed.Region) }
            try {
                $tResp = Invoke-AwsJson -Arguments $tArgs
                if ($tResp -and $tResp.TagList) { $rrTags = @($tResp.TagList) }
            } catch {
                Write-Log "Could not read tags for Read Replica '$($parsed.ReplicaId)': $_" -NoConsole
            }
        }
        $snap = Get-BGReadReplicaConfigSnapshot -ReplicaInstance $rrInst -PrimaryInstance $SourceInstance -Tags $rrTags -PrimaryRegion $primaryRegion -ReplicaRegion $parsed.Region
        if ($snap.IsCrossRegion -or -not $snap.SameVpc) { $hasDiffVpcOrCross = $true }
        $fetched.Add([PSCustomObject]@{ Ref = $parsed; Instance = $rrInst; Snapshot = $snap })

        $vpcNote = if ($snap.IsCrossRegion) { "CROSS-REGION ($($snap.ReplicaRegion))" }
                   elseif ($snap.SameVpc) { "SAME VPC ($($snap.ReplicaVpcId))" }
                   else { "DIFFERENT VPC ($($snap.ReplicaVpcId) != primary $primaryVpc)" }
        $vpcColor = if ($snap.IsCrossRegion -or -not $snap.SameVpc) { 'Red' } else { 'Yellow' }
        Write-Host ("  - {0} | {1} | status: {2} | DelProt: {3} | {4}" -f $snap.ReplicaId, $snap.Config.DBInstanceClass, [string]$rrInst.DBInstanceStatus, $(if ($snap.Config.DeletionProtection) { 'ON' } else { 'off' }), $vpcNote) -ForegroundColor $vpcColor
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

    # 4. Build commands and confirm
    $createArgs = @(Get-BGReadReplicaCreateArguments -Snapshot $Record -TargetParameterGroup $targetPg -OmitParameterGroup:$omitPg -TargetOptionGroup $targetOg -OmitOptionGroup:$omitOg -ProfileName $global:AWSProfile)
    $postModArgs = @(Get-BGReadReplicaPostModifyArguments -Snapshot $Record -ProfileName $global:AWSProfile -TargetParameterGroup $targetPg -OmitParameterGroup:$omitPg -PrimaryParameterGroup $primaryPg)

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
    Write-Host ("  Subnet Group/VPC : {0} ({1})" -f $c.DBSubnetGroupName, $c.VpcId) -ForegroundColor White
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
    $Record.Status = 'COMPLETED'
    $Record.RecreatedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $Record.PostModifyPending = ($postModArgs.Count -gt 0)
    if ($Record.StatePath) { Save-BGReadReplicaRecord -Record $Record -Path $Record.StatePath | Out-Null }

    Write-Host "Read Replica '$rrId' creation initiated!" -ForegroundColor Green
    Write-Log "Read Replica recreation initiated: $rrId (source: $primaryId)" -NoConsole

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

    if ($postModArgs.Count -gt 0) {
        Write-Host ""
        Write-Host "NOTE: Some settings (maintenance window / backup retention / CA cert) cannot be set during create-db-instance-read-replica." -ForegroundColor Yellow
        Write-Host "Run once '$rrId' reaches 'available':" -ForegroundColor Yellow
        Write-Host ("  " + (Format-AwsCommand -Arguments $postModArgs)) -ForegroundColor Cyan
    }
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
            $tag = switch ([string]$rec.Status) {
                'DELETED_PRE_BG' { '[PENDING RECREATE]' }
                'BACKED_UP'      { '[BACKED UP]' }
                'COMPLETED'      { '[COMPLETED]' }
                'DISMISSED'      { '[DISMISSED]' }
                default          { "[$($rec.Status)]" }
            }
            $vpcTag = if ($rec.IsCrossRegion) { "cross-region $($rec.ReplicaRegion)" } elseif ($rec.SameVpc) { "same VPC" } else { "diff VPC" }
            $opts += ("{0,-18} {1} (primary: {2}, {3}, saved {4})" -f $tag, $rec.ReplicaId, $rec.PrimaryId, $vpcTag, $rec.SavedAtUtc)
        }
        $opts += "Back to RDS Menu"

        $r = Resolve-MenuResult -Result (Show-Menu -Title "Saved Read Replicas (Profile: $($global:AWSProfile))" -Options $opts) -Count $opts.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { continue }
        if ($r.Action -ne 'Selected') { return }

        $sel = $records[$r.Index]
        $actOpts = @(
            "Recreate Read Replica '$($sel.ReplicaId)' on primary '$($sel.PrimaryId)'",
            "Show saved configuration & client report paths",
            "Mark as DISMISSED (hide from RR PENDING reminder)",
            "Back"
        )
        $ar = Resolve-MenuResult -Result (Show-Menu -Title "Read Replica '$($sel.ReplicaId)' [$($sel.Status)]" -Options $actOpts) -Count $actOpts.Count -ExcludeLast 1
        if ($ar.Action -ne 'Selected') { continue }

        switch ($ar.Index) {
            0 {
                Invoke-BGReadReplicaRecreate -Record $sel | Out-Null
                Read-Host "Press Enter to continue..." | Out-Null
            }
            1 {
                Show-Header
                Write-Host "=== SAVED READ REPLICA CONFIG: $($sel.ReplicaId) ===" -ForegroundColor Cyan
                Write-Host "Status           : $($sel.Status)" -ForegroundColor Yellow
                Write-Host "Primary          : $($sel.PrimaryId) ($($sel.PrimaryEngine) $($sel.PrimaryEngineVersion), VPC $($sel.PrimaryVpcId))" -ForegroundColor White
                Write-Host "Replica VPC/Subn : $($sel.ReplicaVpcId) / $($sel.Config.DBSubnetGroupName)" -ForegroundColor White
                Write-Host "Class / MultiAZ  : $($sel.Config.DBInstanceClass) / MultiAZ=$($sel.Config.MultiAZ) / AZ=$($sel.Config.AvailabilityZone)" -ForegroundColor White
                Write-Host "Security Groups  : $((@($sel.Config.VpcSecurityGroupIds) -join ', '))" -ForegroundColor White
                Write-Host "Parameter Group  : $($sel.Config.DBParameterGroupName)" -ForegroundColor White
                Write-Host "DeletionProtect  : $($sel.Config.DeletionProtection)" -ForegroundColor White
                Write-Host "Tags             : $(@($sel.Config.Tags).Count)" -ForegroundColor White
                Write-Host "Client Report MD : $($sel.ReportMdPath)" -ForegroundColor Green
                Write-Host "Client Report HT : $($sel.ReportHtmlPath)" -ForegroundColor Green
                Write-Host "State JSON       : $($sel.StatePath)" -ForegroundColor DarkGray
                Read-Host "`nPress Enter to continue..." | Out-Null
            }
            2 {
                $sel.Status = 'DISMISSED'
                if ($sel.StatePath) { Save-BGReadReplicaRecord -Record $sel -Path $sel.StatePath | Out-Null }
                Write-Host "Marked '$($sel.ReplicaId)' as DISMISSED." -ForegroundColor Green
                Start-Sleep -Seconds 1
            }
        }
    }
}

function global:Get-DefaultReadReplicaName {
    <#
    .DESCRIPTION
    Builds the default standalone Read Replica identifier by appending 'rr' to the source name
    while keeping it within AWS RDS's 63-character limit.
    #>
    param([Parameter(Mandatory = $true)][string]$SourceId)
    $base = $SourceId.Trim()
    if ($base.Length -gt 61) {
        $base = $base.Substring(0, 61).TrimEnd('-')
    }
    return "${base}rr"
}

function global:Test-ReadReplicaIdentifier {
    <#
    .DESCRIPTION
    Validates an AWS RDS DB instance identifier. Returns $null when valid, or an error string.
    #>
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return "Identifier cannot be empty." }
    if ($Name.Length -gt 63) { return "Identifier exceeds 63 characters (length: $($Name.Length))." }
    if ($Name -notmatch '^[a-zA-Z]') { return "Identifier must start with a letter." }
    if ($Name -notmatch '^[a-zA-Z][a-zA-Z0-9-]*$') { return "Identifier may contain only letters, digits, and hyphens." }
    if ($Name.EndsWith('-')) { return "Identifier cannot end with a hyphen." }
    if ($Name -match '--') { return "Identifier cannot contain two consecutive hyphens (--)." }
    return $null
}

function global:Get-StandaloneReadReplicaCreateArguments {
    <#
    .DESCRIPTION
    Builds aws rds create-db-instance-read-replica arguments cloning the source DB instance
    configuration (same class, region, storage, networking, parameter/option groups, security/PI/logs),
    with Enhanced Monitoring disabled (--monitoring-interval 0) and no new tags sent.
    #>
    param(
        [Parameter(Mandatory = $true)]$SourceInstance,
        [Parameter(Mandatory = $true)][string]$ReplicaId,
        [string]$ProfileName,
        [string]$Region
    )
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = [string]$global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        try { $Region = Get-EffectiveRegion } catch { $Region = [string]$global:AWSRegion }
    }

    $sourceId = [string]$SourceInstance.DBInstanceIdentifier
    $port = $null
    if ($SourceInstance.PSObject.Properties['Endpoint'] -and $SourceInstance.Endpoint -and $SourceInstance.Endpoint.Port) {
        $port = [int]$SourceInstance.Endpoint.Port
    } elseif ($SourceInstance.PSObject.Properties['DbInstancePort'] -and $SourceInstance.DbInstancePort) {
        $port = [int]$SourceInstance.DbInstancePort
    }

    $subnetGroup = ''
    if ($SourceInstance.PSObject.Properties['DBSubnetGroup'] -and $SourceInstance.DBSubnetGroup -and $SourceInstance.DBSubnetGroup.DBSubnetGroupName) {
        $subnetGroup = [string]$SourceInstance.DBSubnetGroup.DBSubnetGroupName
    }

    $sgIds = @()
    if ($SourceInstance.PSObject.Properties['VpcSecurityGroups'] -and $SourceInstance.VpcSecurityGroups) {
        $activeSgs = @($SourceInstance.VpcSecurityGroups | Where-Object { $_ -and $_.VpcSecurityGroupId -and ([string]$_.Status -eq 'active' -or -not $_.Status) })
        if ($activeSgs.Count -eq 0) { $activeSgs = @($SourceInstance.VpcSecurityGroups | Where-Object { $_ -and $_.VpcSecurityGroupId }) }
        $sgIds = @($activeSgs | ForEach-Object { [string]$_.VpcSecurityGroupId } | Select-Object -Unique)
    }

    $pgName = ''
    if ($SourceInstance.PSObject.Properties['DBParameterGroups'] -and $SourceInstance.DBParameterGroups) {
        $fp = @($SourceInstance.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($fp) { $pgName = [string]$fp.DBParameterGroupName }
    }

    $ogName = ''
    if ($SourceInstance.PSObject.Properties['OptionGroupMemberships'] -and $SourceInstance.OptionGroupMemberships) {
        $fo = @($SourceInstance.OptionGroupMemberships | Where-Object { $_ -and $_.OptionGroupName }) | Select-Object -First 1
        if ($fo) { $ogName = [string]$fo.OptionGroupName }
    }

    $a = New-Object System.Collections.Generic.List[string]
    foreach ($x in @('rds', 'create-db-instance-read-replica',
        '--db-instance-identifier', $ReplicaId,
        '--source-db-instance-identifier', $sourceId)) { $a.Add($x) }

    if ($SourceInstance.DBInstanceClass) {
        $a.Add('--db-instance-class'); $a.Add([string]$SourceInstance.DBInstanceClass)
    }
    if ([bool]$SourceInstance.MultiAZ) { $a.Add('--multi-az') } else { $a.Add('--no-multi-az') }
    $a.Add($(if ([bool]$SourceInstance.PubliclyAccessible) { '--publicly-accessible' } else { '--no-publicly-accessible' }))
    if ($null -ne $port -and $port -gt 0) { $a.Add('--port'); $a.Add([string]$port) }
    if ($subnetGroup) { $a.Add('--db-subnet-group-name'); $a.Add($subnetGroup) }
    if ($sgIds.Count -gt 0) {
        $a.Add('--vpc-security-group-ids')
        foreach ($sg in $sgIds) { $a.Add($sg) }
    }
    if ($SourceInstance.PSObject.Properties['NetworkType'] -and $SourceInstance.NetworkType) {
        $a.Add('--network-type'); $a.Add([string]$SourceInstance.NetworkType)
    }
    if ($SourceInstance.StorageType) {
        $a.Add('--storage-type'); $a.Add([string]$SourceInstance.StorageType)
    }
    $isGp3 = ([string]$SourceInstance.StorageType -ieq 'gp3')
    $allocStor = if ($SourceInstance.PSObject.Properties['AllocatedStorage'] -and $SourceInstance.AllocatedStorage) { [int]$SourceInstance.AllocatedStorage } else { 0 }
    $allowGp3Perf = if ($isGp3) { Test-BGReadReplicaSupportsGp3CustomPerf -Engine ([string]$SourceInstance.Engine) -AllocatedStorage $allocStor } else { $true }
    if ($SourceInstance.PSObject.Properties['Iops'] -and $SourceInstance.Iops -and [int]$SourceInstance.Iops -gt 0 -and (-not $isGp3 -or $allowGp3Perf)) {
        $a.Add('--iops'); $a.Add([string][int]$SourceInstance.Iops)
    }
    if ($isGp3 -and $allowGp3Perf -and $SourceInstance.PSObject.Properties['StorageThroughput'] -and $SourceInstance.StorageThroughput -and [int]$SourceInstance.StorageThroughput -gt 0) {
        $a.Add('--storage-throughput'); $a.Add([string][int]$SourceInstance.StorageThroughput)
    }
    if ($SourceInstance.PSObject.Properties['MaxAllocatedStorage'] -and $SourceInstance.MaxAllocatedStorage -and [int]$SourceInstance.MaxAllocatedStorage -gt 0) {
        $a.Add('--max-allocated-storage'); $a.Add([string][int]$SourceInstance.MaxAllocatedStorage)
    }
    if ($SourceInstance.PSObject.Properties['DedicatedLogVolume'] -and [bool]$SourceInstance.DedicatedLogVolume) {
        $a.Add('--dedicated-log-volume')
    }
    if ($pgName -and (Test-BGReadReplicaCreateSupportsParameterGroup -Engine ([string]$SourceInstance.Engine) -IsCrossRegion $false)) {
        $a.Add('--db-parameter-group-name'); $a.Add($pgName)
    }
    if ($ogName -and $ogName -notmatch '^default:') { $a.Add('--option-group-name'); $a.Add($ogName) }

    $a.Add($(if ([bool]$SourceInstance.AutoMinorVersionUpgrade) { '--auto-minor-version-upgrade' } else { '--no-auto-minor-version-upgrade' }))
    $a.Add($(if ([bool]$SourceInstance.CopyTagsToSnapshot) { '--copy-tags-to-snapshot' } else { '--no-copy-tags-to-snapshot' }))
    $a.Add($(if ([bool]$SourceInstance.DeletionProtection) { '--deletion-protection' } else { '--no-deletion-protection' }))
    $a.Add($(if ([bool]$SourceInstance.IAMDatabaseAuthenticationEnabled) { '--enable-iam-database-authentication' } else { '--no-enable-iam-database-authentication' }))

    # Enhanced Monitoring explicitly disabled; no tags sent (Terraform-managed).
    $a.Add('--monitoring-interval'); $a.Add('0')

    if ($SourceInstance.PSObject.Properties['PerformanceInsightsEnabled'] -and [bool]$SourceInstance.PerformanceInsightsEnabled) {
        $a.Add('--enable-performance-insights')
        if ($SourceInstance.PSObject.Properties['PerformanceInsightsKMSKeyId'] -and $SourceInstance.PerformanceInsightsKMSKeyId) {
            $a.Add('--performance-insights-kms-key-id'); $a.Add([string]$SourceInstance.PerformanceInsightsKMSKeyId)
        }
        if ($SourceInstance.PSObject.Properties['PerformanceInsightsRetentionPeriod'] -and $SourceInstance.PerformanceInsightsRetentionPeriod -and [int]$SourceInstance.PerformanceInsightsRetentionPeriod -gt 0) {
            $a.Add('--performance-insights-retention-period'); $a.Add([string][int]$SourceInstance.PerformanceInsightsRetentionPeriod)
        }
    }
    if ($SourceInstance.PSObject.Properties['EnabledCloudwatchLogsExports'] -and $SourceInstance.EnabledCloudwatchLogsExports) {
        $logs = @($SourceInstance.EnabledCloudwatchLogsExports | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        if ($logs.Count -gt 0) {
            $a.Add('--enable-cloudwatch-logs-exports')
            foreach ($lg in $logs) { $a.Add($lg) }
        }
    }

    if ($ProfileName) { $a.Add('--profile'); $a.Add($ProfileName) }
    if ($Region) { $a.Add('--region'); $a.Add($Region) }
    return $a.ToArray()
}

function global:New-ReadReplica-Interactive {
    <#
    .DESCRIPTION
    Standalone wizard to create a new RDS Read Replica in the same region, mirroring the source
    instance's class, storage, networking, parameter/option groups, and security settings, with
    Enhanced Monitoring disabled and no new tags added.
    #>
    param([string]$SourceInstanceId)

    if (-not (Assert-WritableProfile 'Create Read Replica')) { $null = Read-Host 'Press Enter to menu...'; return }

    $region = try { Get-EffectiveRegion } catch { [string]$global:AWSRegion }
    $sourceObj = $null
    if (-not [string]::IsNullOrWhiteSpace($SourceInstanceId)) {
        $sourceId = $SourceInstanceId.Trim()
    } else {
        $instances = @(Get-RDSInstances | Where-Object { $_ })
        if ($instances.Count -eq 0) {
            Write-Log "No RDS instances found." -ForegroundColor Yellow
            $null = Read-Host 'Press Enter to menu...'
            return
        }
        $picked = Select-RDSInstance-Live -Instances $instances -Title 'Create Read Replica - Select Source DB Instance'
        if ($null -eq $picked -or [string]::IsNullOrWhiteSpace([string]$picked.DBInstanceIdentifier)) { return }
        $sourceId = [string]$picked.DBInstanceIdentifier
    }

    # Fetch fresh full details for the selected source
    $descArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $sourceId, '--profile', $global:AWSProfile)
    if ($region) { $descArgs += @('--region', $region) }
    try {
        $resp = Invoke-AwsJson -Arguments $descArgs
        if ($resp -and $resp.DBInstances) { $sourceObj = @($resp.DBInstances)[0] }
    } catch {
        Write-Log "Could not read source DB '$sourceId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        $null = Read-Host 'Press Enter to menu...'
        return
    }
    if (-not $sourceObj) {
        Write-Host "Source DB '$sourceId' was not found." -ForegroundColor Red
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    Show-Header
    Write-Host "=== CREATE READ REPLICA ===" -ForegroundColor Cyan
    Write-Host "  Source : $sourceId ($($sourceObj.Engine) $($sourceObj.EngineVersion), $($sourceObj.DBInstanceStatus))" -ForegroundColor White

    if ($sourceObj.PSObject.Properties['DBClusterIdentifier'] -and $sourceObj.DBClusterIdentifier -and ([string]$sourceObj.Engine -like 'aurora*')) {
        Write-Host ""
        Write-Host "  '$sourceId' belongs to Aurora cluster '$($sourceObj.DBClusterIdentifier)'." -ForegroundColor Yellow
        Write-Host "  Aurora uses reader instances in the cluster (create-db-instance --db-cluster-identifier), not create-db-instance-read-replica." -ForegroundColor DarkGray
        $null = Read-Host 'Press Enter to menu...'
        return
    }
    if ([string]$sourceObj.DBInstanceStatus -ne 'available') {
        Write-Host "  Warning: source status is '$($sourceObj.DBInstanceStatus)' (not 'available')." -ForegroundColor Yellow
        if (-not (Read-InstOpsYesNo -Prompt "Continue anyway? [y/N]" -Default $false)) { return }
    }
    if ($sourceObj.PSObject.Properties['BackupRetentionPeriod'] -and [int]$sourceObj.BackupRetentionPeriod -eq 0) {
        Write-Host "  Warning: automated backups are disabled (BackupRetentionPeriod = 0). AWS requires retention >= 1 day to create a Read Replica." -ForegroundColor Yellow
        if (-not (Read-InstOpsYesNo -Prompt "Continue anyway? [y/N]" -Default $false)) { return }
    }

    $defaultName = Get-DefaultReadReplicaName -SourceId $sourceId
    $replicaId = $null
    Write-Host ""
    while ($true) {
        $raw = "$(Read-Host "Read Replica name [Enter = '$defaultName', Q = cancel]")".Trim()
        if ($raw -match '^(?i)(q|quit|cancel)$') { return }
        $candidate = if ([string]::IsNullOrWhiteSpace($raw)) { $defaultName } else { $raw }
        $err = Test-ReadReplicaIdentifier -Name $candidate
        if ($err) {
            Write-Host "  Invalid name: $err" -ForegroundColor Yellow
            continue
        }
        if ($candidate -ieq $sourceId) {
            Write-Host "  Replica name must differ from the source DB name." -ForegroundColor Yellow
            continue
        }
        # Check whether the target identifier already exists
        $chkArgs = @('rds', 'describe-db-instances', '--db-instance-identifier', $candidate, '--profile', $global:AWSProfile)
        if ($region) { $chkArgs += @('--region', $region) }
        $alreadyExists = $false
        try {
            $chk = Invoke-AwsJson -Arguments $chkArgs
            if ($chk -and $chk.DBInstances -and @($chk.DBInstances).Count -gt 0) { $alreadyExists = $true }
        } catch {
            if ("$_" -notmatch 'DBInstanceNotFound') {
                Write-Log "Could not verify uniqueness of '$candidate': $_" -NoConsole
            }
        }
        if ($alreadyExists) {
            Write-Host "  DB instance '$candidate' already exists - choose another name." -ForegroundColor Yellow
            continue
        }
        $replicaId = $candidate
        break
    }

    $createArgs = @(Get-StandaloneReadReplicaCreateArguments -SourceInstance $sourceObj -ReplicaId $replicaId -ProfileName $global:AWSProfile -Region $region)
    $pgShown = '(default)'
    if ($sourceObj.PSObject.Properties['DBParameterGroups'] -and $sourceObj.DBParameterGroups) {
        $fp = @($sourceObj.DBParameterGroups | Where-Object { $_ -and $_.DBParameterGroupName }) | Select-Object -First 1
        if ($fp) { $pgShown = [string]$fp.DBParameterGroupName }
    }
    $storParts = @([string]$sourceObj.StorageType)
    if ($sourceObj.AllocatedStorage) { $storParts += "$($sourceObj.AllocatedStorage) GiB" }
    if ($sourceObj.PSObject.Properties['MaxAllocatedStorage'] -and $sourceObj.MaxAllocatedStorage -gt 0) { $storParts += "max $($sourceObj.MaxAllocatedStorage) GiB" }
    if ($sourceObj.PSObject.Properties['Iops'] -and $sourceObj.Iops -gt 0) { $storParts += "$($sourceObj.Iops) IOPS" }
    if ($sourceObj.PSObject.Properties['StorageThroughput'] -and $sourceObj.StorageThroughput -gt 0 -and ([string]$sourceObj.StorageType -ieq 'gp3')) { $storParts += "$($sourceObj.StorageThroughput) MiB/s" }

    Write-Host ""
    Write-Host "  Summary:" -ForegroundColor Cyan
    Write-Host "    Source / Replica    : $sourceId -> $replicaId" -ForegroundColor White
    Write-Host "    Region / Class      : $(if ($region) { $region } else { '(profile default)' }) / $($sourceObj.DBInstanceClass) (MultiAZ=$($sourceObj.MultiAZ))" -ForegroundColor White
    Write-Host "    Storage             : $($storParts -join ', ')" -ForegroundColor White
    Write-Host "    Parameter Group     : $pgShown" -ForegroundColor White
    Write-Host "    Deletion Protection : $(if ($sourceObj.DeletionProtection) { 'ON' } else { 'off' })" -ForegroundColor White
    Write-Host "    Enhanced Monitoring : disabled (interval 0)" -ForegroundColor Gray
    Write-Host "    Tags                : none (managed by Terraform)" -ForegroundColor Gray
    Write-Host ""

    Show-RdsPlannedCommand -Arguments $createArgs -Label 'Create Read Replica command'
    if (-not (Confirm-CriticalAction -Action 'CREATE' -Resources @($replicaId))) {
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    try {
        Write-Host "Creating Read Replica '$replicaId'..." -ForegroundColor Green
        Invoke-AwsJson -Arguments $createArgs | Out-Null
    } catch {
        Write-Log "Failed to create Read Replica '$replicaId' ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    if ($global:DryRun) {
        Write-Host "[DRY-RUN] Read Replica was not created." -ForegroundColor Magenta
        $null = Read-Host 'Press Enter to menu...'
        return
    }

    Clear-InstanceCache
    Write-Log "Read Replica '$replicaId' creation initiated (source: $sourceId, region: $region)." -ForegroundColor Green

    try {
        $notifCfg = Get-BGNotificationConfig
        $shouldTrack = ($notifCfg.AutoTrackOnCreate -eq 'ALWAYS')
        if ($notifCfg.AutoTrackOnCreate -eq 'ASK') {
            $shouldTrack = Read-InstOpsYesNo -Prompt "Track '$replicaId' and notify when available? [Y/n]" -Default $true
        }
        if ($shouldTrack) {
            Add-TrackedReadReplicaCreate -ReplicaId $replicaId -SourceDB $sourceId -ProfileName $global:AWSProfile -Region $region | Out-Null
            Write-Host "Tracking '$replicaId' - notification will fire when available." -ForegroundColor Green
        }
    } catch {
        Write-Log "Could not register Read Replica tracking: $_" -NoConsole
    }

    $null = Read-Host 'Press Enter to menu...'
}
