# --- DELETE BLUE/GREEN DEPLOYMENT (role-aware) + MEMBER DELETION HELPERS ---
# Roles come from the deployment status (Get-BGSwDeploymentRoles): before a switchover the Source is
# the PRODUCTION and the Target the GREEN; after it the Target is the PRODUCTION and the Source the
# OLD BLUE. Deleting the current production is never offered.

function New-BGSwFinalSnapshotId {
    # final-<id>-<yyyyMMdd-HHmmss>: starts with a letter, letters/digits/single hyphens, <= 255 chars.
    param([Parameter(Mandatory = $true)][string]$Id)
    $clean = ($Id -replace '[^A-Za-z0-9-]', '-') -replace '-{2,}', '-'
    $clean = $clean.Trim('-')
    if ($clean.Length -gt 200) { $clean = $clean.Substring(0, 200).TrimEnd('-') }
    return "final-$clean-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
}

function Remove-BGSwDeploymentResource {
    <#
    .DESCRIPTION
    delete-blue-green-deployment. -DeleteTarget also deletes the GREEN databases (only valid before a
    switchover). After a switchover AWS rejects the delete-target option, so it is omitted there.
    Returns $true when the delete was initiated (or the deployment is already gone).
    #>
    param([Parameter(Mandatory = $true)][string]$BGDeploymentId, [string]$Status, [switch]$DeleteTarget)
    $cmd = @("rds", "delete-blue-green-deployment", "--blue-green-deployment-identifier", $BGDeploymentId)
    if ($DeleteTarget) { $cmd += "--delete-target" }
    elseif ($Status -ne 'SWITCHOVER_COMPLETED') { $cmd += "--no-delete-target" }
    $cmd += @("--profile", $global:AWSProfile)
    try {
        Invoke-AWS-WithRetry -Arguments $cmd | Out-Null
        Clear-BGDeploymentsCache
        if ($global:DryRun) {
            Write-Host "  [DRY-RUN] The Blue/Green deployment resource '$BGDeploymentId' was not deleted." -ForegroundColor Magenta
        } else {
            $what = if ($DeleteTarget) { " (together with the green databases)" } else { "" }
            Write-Log "Deletion of Blue/Green deployment '$BGDeploymentId' initiated$what." -ForegroundColor Green
        }
        return $true
    } catch {
        $kind = Get-AwsErrorKind $_
        if ($kind -eq 'NotFound') {
            Clear-BGDeploymentsCache
            if ($DeleteTarget) {
                Write-Host "  Blue/Green deployment '$BGDeploymentId' is already gone - its green databases were NOT deleted by this call; check them." -ForegroundColor Yellow
                return $false
            }
            Write-Host "  Blue/Green deployment '$BGDeploymentId' is already gone." -ForegroundColor DarkGray
            return $true
        }
        Write-Log "Deleting Blue/Green deployment '$BGDeploymentId' failed ($kind): $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

function Wait-BGSwDeploymentGone {
    <#
    .DESCRIPTION
    After delete-blue-green-deployment: waits (default up to 180 s, every 5 s) until the deployment no
    longer exists. ESC / Ctrl+C aborts the wait and returns $false (callers must then NOT delete anything).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$BGDeploymentId,
        [int]$TimeoutSeconds = 180,
        [int]$IntervalSeconds = 5,
        [scriptblock]$Fetch,
        [scriptblock]$Now,
        [scriptblock]$Wait
    )
    $start = if ($Now) { & $Now } else { Get-Date }
    Write-Host "  Waiting for the Blue/Green resource to disappear (up to $TimeoutSeconds s, ESC = abort, nothing will be deleted)..." -ForegroundColor DarkGray
    $prevCtrlC = Enter-BGSwCtrlCAsInput
    try {
        while ($true) {
            $state = 'unknown'
            try {
                if ($Fetch) { $d = & $Fetch $BGDeploymentId } else { $d = Get-BlueGreenDeployment -Identifier $BGDeploymentId }
                if ($null -eq $d) {
                    Write-Host "  Blue/Green resource deleted." -ForegroundColor Green
                    return $true
                }
                $state = [string]$d.Status
            } catch {
                $kind = Get-AwsErrorKind $_
                if ($kind -eq 'Auth' -or $kind -eq 'AccessDenied') { return $false }
                $state = "not readable ($kind)"
            }
            $nowT = if ($Now) { & $Now } else { Get-Date }
            $elapsed = ($nowT - $start).TotalSeconds
            Write-Host ("    [{0}] deployment status: {1}" -f (Format-BGSwDuration $elapsed), $state) -ForegroundColor DarkGray
            if ($elapsed -ge $TimeoutSeconds) { return $false }
            $esc = if ($Wait) { [bool](& $Wait $IntervalSeconds) } else { Wait-BGSwEscape -Seconds $IntervalSeconds }
            if ($esc) { return $false }
        }
    } finally {
        Exit-BGSwCtrlCAsInput $prevCtrlC
    }
}

function Wait-BGSwResourceStatus {
    <#
    .DESCRIPTION
    Waits until a DB instance / cluster reaches -Status (e.g. 'stopped'); every 15 s, ESC cancels.
    Returns $true when the status was reached.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Type = 'db',
        [string]$Status = 'stopped',
        [int]$TimeoutSeconds = 1200,
        [int]$IntervalSeconds = 15,
        [scriptblock]$Now,
        [scriptblock]$Wait
    )
    $start = if ($Now) { & $Now } else { Get-Date }
    $prevCtrlC = Enter-BGSwCtrlCAsInput
    try {
        while ($true) {
            $state = 'unknown'
            try {
                $d = Get-BGSwResourceDetails -Id $Id -Type $Type
                if (-not $d) { Write-Host "  '$Id' no longer exists." -ForegroundColor Yellow; return $false }
                $state = $d.Status
                if ($state -eq $Status) {
                    try { Send-BGNotification -Title "RDS Status: $Status" -Message "Database '$Id' reached status '$Status'." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
                    return $true
                }
            } catch {
                $kind = Get-AwsErrorKind $_
                if ($kind -eq 'Auth' -or $kind -eq 'AccessDenied') { return $false }
                $state = "not readable ($kind)"
            }
            $nowT = if ($Now) { & $Now } else { Get-Date }
            $elapsed = ($nowT - $start).TotalSeconds
            Write-Host ("    [{0}] {1}: {2} (waiting for '{3}', ESC = cancel)" -f (Format-BGSwDuration $elapsed), $Id, $state, $Status) -ForegroundColor DarkGray
            if ($elapsed -ge $TimeoutSeconds) { return $false }
            $esc = if ($Wait) { [bool](& $Wait $IntervalSeconds) } else { Wait-BGSwEscape -Seconds $IntervalSeconds }
            if ($esc) { return $false }
        }
    } finally {
        Exit-BGSwCtrlCAsInput $prevCtrlC
    }
}

function Read-BGSwFinalSnapshotChoice {
    <#
    .DESCRIPTION
    Final snapshot decision before deleting a Blue/Green member: Enter = take the final snapshot
    (quota checked with the right slot type: instance or cluster snapshot), SKIP typed exactly = no
    snapshot, Q = cancel. Returns @{ Proceed; SnapshotId } ($null SnapshotId = no final snapshot).
    #>
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Type = 'db', $Details)
    if ($Details -and $Details.IsReadReplica) {
        Write-Host "  '$Id' is a read replica - AWS cannot take a final snapshot of a read replica." -ForegroundColor Yellow
        $resp = "$(Read-Host "  Type SKIP to delete it WITHOUT a final snapshot (anything else cancels)")".Trim()
        if ($resp -ceq 'SKIP') { return [PSCustomObject]@{ Proceed = $true; SnapshotId = $null } }
        return [PSCustomObject]@{ Proceed = $false; SnapshotId = $null }
    }
    $snapId = New-BGSwFinalSnapshotId -Id $Id
    $kind = if ($Type -eq 'cluster') { 'cluster snapshot' } else { 'DB snapshot' }
    Write-Host ""
    Write-Host "  Final $kind '$snapId' is taken by the delete call itself -" -ForegroundColor Cyan
    Write-Host "  RDS removes the database only after that snapshot succeeded." -ForegroundColor Cyan
    while ($true) {
        $resp = "$(Read-Host "  Press Enter to KEEP the final snapshot, type SKIP to delete WITHOUT it, Q to cancel")".Trim()
        if ($resp -eq '') { break }
        if ($resp -ceq 'SKIP') {
            Write-Host "  NO final snapshot will be taken - the data of '$Id' cannot be restored from a final snapshot." -ForegroundColor Red
            if ($Type -eq 'cluster') {
                # DBA-16: Aurora cluster delete still takes a pre-delete cluster snapshot (1 slot)
                if (-not (Confirm-SnapshotQuota -ClusterSlots 1)) {
                    Write-Host "  Cancelled (manual snapshot quota)." -ForegroundColor Yellow
                    return [PSCustomObject]@{ Proceed = $false; SnapshotId = $null }
                }
            }
            return [PSCustomObject]@{ Proceed = $true; SnapshotId = $null }
        }
        if ($resp -ieq 'q') { return [PSCustomObject]@{ Proceed = $false; SnapshotId = $null } }
        Write-Host "  Type exactly SKIP (upper case) to skip the snapshot, Q to cancel, or press Enter to keep it." -ForegroundColor Yellow
    }
    if ($Type -eq 'cluster') { $ok = Confirm-SnapshotQuota -ClusterSlots 2 } else { $ok = Confirm-SnapshotQuota -InstanceSlots 1 }
    if (-not $ok) {
        Write-Host "  Cancelled (manual snapshot quota)." -ForegroundColor Yellow
        return [PSCustomObject]@{ Proceed = $false; SnapshotId = $null }
    }
    return [PSCustomObject]@{ Proceed = $true; SnapshotId = $snapId }
}

function Remove-BGSwMember {
    <#
    .DESCRIPTION
    Deletes ONE Blue/Green member - callers must have verified that it is not the production.
      db      : delete-db-instance --final-db-snapshot-identifier <id> (or --skip-final-snapshot), automated backups kept (W-3)
      cluster : delete-db-instance for each instance of the cluster (Aurora has no per-instance final
                snapshot), then delete-db-cluster --final-db-snapshot-identifier (or --skip-final-snapshot)
    Order (DBA-15): [-DeleteDeploymentId: delete-blue-green-deployment and wait until it is gone, as AWS
    recommends after a switchover] -> deletion protection off (only when it is on) -> delete. When the delete
    fails, deletion protection is switched back on. Returns @{ Ok; Message; DeploymentDeleted }.
    DeploymentDeleted is set only once the deployment is confirmed gone (DBA-14).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Type = 'db',
        [string]$FinalSnapshotId,
        [string]$DeleteDeploymentId,
        [string]$DeploymentStatus = 'SWITCHOVER_COMPLETED',
        [switch]$StartIfStoppedProtected,
        $Details = $null
    )
    $isCluster = ($Type -eq 'cluster')
    $out = [PSCustomObject]@{ Ok = $false; Message = ''; DeploymentDeleted = $false }
    try {
        $d = if ($Details) { $Details } else { Get-BGSwResourceDetails -Id $Id -Type $Type }
    } catch {
        $out.Message = "Could not read '$Id' ($(Get-AwsErrorKind $_)): $($_.Exception.Message) - nothing deleted."
        return $out
    }
    if (-not $d) { $out.Message = "'$Id' does not exist - nothing deleted."; return $out }
    if (-not $isCluster -and $d.ClusterId) {
        $out.Message = "'$Id' is an instance of Aurora cluster '$($d.ClusterId)' - the cluster must be deleted instead. Nothing deleted."
        return $out
    }
    if ($d.Status -eq 'deleting') { $out.Ok = $true; $out.Message = "'$Id' is already being deleted."; return $out }
    $needsStart = ($d.DeletionProtection -and ($d.Status -eq 'stopped' -or ($StartIfStoppedProtected -and $d.Status -eq 'starting')))
    if ($needsStart -and -not $StartIfStoppedProtected) {
        # DBA-13: RDS does not change protection of a stopped database. Never started without explicit opt-in.
        $out.Message = "'$Id' is stopped with deletion protection ON. Start it (start-db-$(if ($isCluster) { 'cluster' } else { 'instance' })), wait until it is available, then delete again - nothing deleted."
        return $out
    }

    $modVerb = if ($isCluster) { 'modify-db-cluster' } else { 'modify-db-instance' }
    $idFlag = if ($isCluster) { '--db-cluster-identifier' } else { '--db-instance-identifier' }

    $failure = $null
    $deletedMembers = @()
    if ($DeleteDeploymentId) {
        Write-Host "  Deleting the Blue/Green deployment resource '$DeleteDeploymentId' first (no database is touched by this step)..." -ForegroundColor Cyan
        if (Remove-BGSwDeploymentResource -BGDeploymentId $DeleteDeploymentId -Status $DeploymentStatus) {
            # BG-1: ESC / Ctrl+C / timeout / auth error while waiting must NOT lead to deleting the database.
            # DBA-14: the flag means "confirmed gone", so it is set after the wait and not before it.
            if ($global:DryRun -or (Wait-BGSwDeploymentGone -BGDeploymentId $DeleteDeploymentId)) {
                $out.DeploymentDeleted = $true
            } else {
                $failure = "the Blue/Green deployment '$DeleteDeploymentId' is still being deleted (or the wait was interrupted), so '$Id' was not deleted - run the delete again"
            }
        } else {
            $failure = "the Blue/Green deployment resource could not be deleted, so '$Id' was not deleted either"
        }
    }

    # If old Blue is stopped/starting with DeletionProtection ON (and operator approved), start + wait for available first.
    if (-not $failure -and $needsStart) { $failure = Start-BGSwMemberForUnprotect -Id $Id -Type $Type -CurrentStatus $d.Status }

    # DBA-15: protection is switched off only now, right before the delete, and switched back on if the delete fails.
    $disabled = $false
    if (-not $failure -and $d.DeletionProtection) {
        Write-Host "  Deletion protection is ON for '$Id' - switching it off for the delete..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", $modVerb, $idFlag, $Id, "--no-deletion-protection", "--apply-immediately", "--profile", $global:AWSProfile) | Out-Null
            $disabled = $true
        } catch {
            $out.Message = "Could not switch off deletion protection on '$Id' ($(Get-AwsErrorKind $_)): $($_.Exception.Message) - nothing deleted."
            if ($d.Status -eq 'stopped') { $out.Message += " RDS may not change a stopped database: start it, wait until it is available and retry." }
            if ($out.DeploymentDeleted) { $out.Message += " The Blue/Green deployment resource was already deleted." }
            return $out
        }
    }

    if (-not $failure -and $isCluster) {
        # DBA-16: a manual cluster snapshot first, available before any member is deleted; a failure deletes nothing
        $safeId = (("$Id").ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
        if (-not $safeId) { $safeId = 'cluster' }
        $preDelSnap = "pre-delete-$safeId-$((Get-Date).ToString('yyyyMMdd-HHmm'))"
        if ($preDelSnap.Length -gt 63) { $preDelSnap = $preDelSnap.Substring(0, 63).TrimEnd('-') }
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", "create-db-cluster-snapshot", "--db-cluster-identifier", $Id, "--db-cluster-snapshot-identifier", $preDelSnap, "--profile", $global:AWSProfile) | Out-Null
            if (-not $global:DryRun -and -not (Wait-InstOpsSnapshotsAvailable -Snapshots @([PSCustomObject]@{ Name = $preDelSnap; IsCluster = $true }))) {
                $failure = "the cluster snapshot '$preDelSnap' did not become available in time - nothing deleted"
            }
        } catch {
            $failure = "the cluster snapshot could not be created ($(Get-AwsErrorKind $_)) - nothing deleted"
        }
    }
    if (-not $failure -and $isCluster) {
        foreach ($m in @($d.Members)) {
            try {
                Invoke-AWS-WithRetry -Arguments @("rds", "delete-db-instance", "--db-instance-identifier", $m, "--profile", $global:AWSProfile) | Out-Null
                $deletedMembers += $m
            } catch {
                $failure = "deleting cluster instance '$m' failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)"
                break
            }
        }
        if (-not $failure) {
            try {
                Invoke-AWS-WithRetry -Arguments ((Get-RdsDeleteArguments -Kind 'cluster' -Id $Id -FinalSnapshotId $FinalSnapshotId) + @("--profile", $global:AWSProfile)) | Out-Null
            } catch {
                $failure = "delete-db-cluster failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)"
            }
        }
    } elseif (-not $failure) {
        try {
            Invoke-AWS-WithRetry -Arguments ((Get-RdsDeleteArguments -Kind 'instance' -Id $Id -FinalSnapshotId $FinalSnapshotId) + @("--profile", $global:AWSProfile)) | Out-Null
        } catch {
            $failure = "delete-db-instance failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)"
        }
    }

    if ($failure) {
        $msg = "Deleting '$Id' FAILED: $failure."
        if ($deletedMembers.Count -gt 0) {
            $msg += " Cluster instances already being deleted: $($deletedMembers -join ', '); the cluster itself (and its data) still exists."
        }
        if ($disabled) {
            try {
                Invoke-AWS-WithRetry -Arguments @("rds", $modVerb, $idFlag, $Id, "--deletion-protection", "--apply-immediately", "--profile", $global:AWSProfile) | Out-Null
                $msg += " Deletion protection was switched back ON."
            } catch {
                $msg += " WARNING: deletion protection could NOT be switched back on ($(Get-AwsErrorKind $_)) - re-enable it manually!"
            }
        }
        Write-Log $msg -NoConsole
        $out.Message = $msg
        return $out
    }

    Clear-InstanceCache
    $what = if ($FinalSnapshotId) { "final snapshot '$FinalSnapshotId'" } else { "NO final snapshot" }
    $out.Ok = $true
    if ($global:DryRun) { $out.Message = "[DRY-RUN] '$Id' was not deleted (a real run deletes it with $what, automated backups kept)."; return $out }
    $out.Message = "Deletion of '$Id' initiated ($what, automated backups kept)."
    if ($isCluster -and $deletedMembers.Count -gt 0) { $out.Message += " Cluster instances: $($deletedMembers -join ', ')." }
    Write-Log $out.Message -NoConsole
    return $out
}


function Test-BGSwNotProduction {
    <#
    .DESCRIPTION
    W-5 / BG-5: a fresh describe of the candidate and of the production, compared by IMMUTABLE resource id (the
    ARN contains the name, and the name moves to the new production at switchover, so ARNs cannot tell them apart).
      -Role old   : the candidate must be the former production - its resource id equals the production resource id
                    saved before the switchover (when that state is known); it must never be the current production.
      -Role green : the candidate must be a different resource from the current production.
    Returns $null when the candidate may be deleted, otherwise the reason. Unreadable or unidentified = refusal.
    #>
    param([Parameter(Mandatory = $true)]$Candidate, [Parameter(Mandatory = $true)]$Production,
          [string]$BGDeploymentId = '', [ValidateSet('old', 'green')][string]$Role = 'old',
          $CandidateDetails = $null, $ProductionDetails = $null)
    try {
        $c = $CandidateDetails; $p = $ProductionDetails
        if (-not $c -and -not $p) {
            $batch = Get-BGSwResourceDetailsBatch -Items @(@{ Key = 'c'; Id = $Candidate.Id; Type = $Candidate.Type }, @{ Key = 'p'; Id = $Production.Id; Type = $Production.Type })
            if (-not $batch['c'].Ok) { return "could not read the resources ($($batch['c'].Kind))" }
            if (-not $batch['p'].Ok) { return "could not read the resources ($($batch['p'].Kind))" }
            $c = $batch['c'].Details; $p = $batch['p'].Details
        } else {
            if (-not $c) { $c = Get-BGSwResourceDetails -Id $Candidate.Id -Type $Candidate.Type }
            if (-not $p) { $p = Get-BGSwResourceDetails -Id $Production.Id -Type $Production.Type }
        }
    } catch {
        return "could not read the resources ($(Get-AwsErrorKind $_))"
    }
    if (-not $p) { return "the production '$($Production.Id)' cannot be read" }
    if (-not $c) { return $null }   # already gone: the caller reports it
    if (-not $c.ResourceId -or -not $p.ResourceId) { return "the resource id of '$($Candidate.Id)' or of production cannot be read" }
    if ($c.ResourceId -eq $p.ResourceId) { return "'$($Candidate.Id)' is the database the production endpoint serves now" }
    if ($Role -eq 'old' -and $BGDeploymentId) {
        $savedProd = Get-BGSwSavedProductionResourceId -BGDeploymentId $BGDeploymentId
        if ($savedProd -and $c.ResourceId -ne $savedProd) {
            return "'$($Candidate.Id)' is not the production that was saved before this switchover (resource id differs)"
        }
    }
    if ($Role -eq 'green' -and $BGDeploymentId) {
        $savedProd = Get-BGSwSavedProductionResourceId -BGDeploymentId $BGDeploymentId
        if ($savedProd -and $c.ResourceId -eq $savedProd) { return "'$($Candidate.Id)' is the production saved before the switchover" }
    }
    return $null
}

function Invoke-BGSwDeleteOldBlue {
    <#
    .DESCRIPTION
    Deletes the OLD BLUE of a switched-over deployment (Delete menu + cleanup wizard): verify the roles,
    final snapshot choice + quota, typed confirmation with the resource name, then deletion protection
    off, the Blue/Green resource (AWS: delete the deployment first, then the old databases) and the old
    Blue with ONE delete call that takes the final snapshot itself. Returns $true when the delete of the
    old Blue was initiated.
    #>
    # -Confirmed / -FinalSnapshot keep|skip (batch delete): no questions; inside the protection window = refused unless -AllowProtectionWindowOverride.
    param(
        [Parameter(Mandatory = $true)][string]$BGDeploymentId,
        [Parameter(Mandatory = $true)]$Roles,
        [ValidateSet('', 'keep', 'skip')][string]$FinalSnapshot = '',
        [switch]$Confirmed,
        [switch]$AllowProtectionWindowOverride,
        [switch]$StartStoppedProtected,
        $PrefetchedOldDetails = $null,
        $PrefetchedProdDetails = $null,
        [switch]$SkipDeploymentDelete
    )
    $old = $Roles.Other
    $prod = $Roles.Production
    if (-not $Roles.SwitchedOver -or -not $Roles.RolesCertain -or [string]::IsNullOrWhiteSpace($old.Id) -or $old.Id -ieq $prod.Id) {
        Write-Host "  REFUSED: there is no verified old Blue (status $($Roles.Status)) - nothing deleted." -ForegroundColor Red
        return $false
    }
    $d = $PrefetchedOldDetails; $pDet = $PrefetchedProdDetails
    if (-not $d -or -not $pDet) {
        $detBatch = Get-BGSwResourceDetailsBatch -Items @(
            @{ Key = 'old'; Id = $old.Id; Type = $old.Type },
            @{ Key = 'prod'; Id = $prod.Id; Type = $prod.Type }
        )
        if (-not $d) {
            if (-not $detBatch['old'].Ok) { Write-Host "  Cannot read the old Blue '$($old.Id)' ($($detBatch['old'].Kind)): $($detBatch['old'].Error) - nothing deleted." -ForegroundColor Red; return $false }
            $d = $detBatch['old'].Details
        }
        if (-not $pDet -and $detBatch['prod'].Ok) { $pDet = $detBatch['prod'].Details }
    }
    if (-not $d) { Write-Host "  The old Blue '$($old.Id)' no longer exists - nothing to delete (the deployment resource can be deleted on its own)." -ForegroundColor Yellow; return $false }
    # W-5 check 1: the deployment is read again right before the delete - status and roles must still be the shown ones
    if (-not $SkipDeploymentDelete) {
        $fresh = Get-BGSwDeploymentFresh -Identifier $BGDeploymentId -Attempts 2 -DelaySeconds 3
        if (-not $fresh.Ok) { Write-Host "  REFUSED: the deployment could not be re-read before the delete - nothing deleted." -ForegroundColor Red; return $false }
        if ($null -ne $fresh.Deployment) {
            $again = Get-BGSwDeploymentRoles -Deployment $fresh.Deployment
            if ([string]$again.Status -ne [string]$Roles.Status -or -not $again.SwitchedOver -or $again.Other.Id -ne $old.Id) {
                Write-Host "  REFUSED: the deployment changed since it was shown (now $($again.Status)) - nothing deleted." -ForegroundColor Red; return $false
            }
        }
    }
    # W-5 check 2 / BG-5: the old Blue is the production that was saved before the switchover (resource id)
    $notProd = Test-BGSwNotProduction -Candidate $old -Production $prod -BGDeploymentId $BGDeploymentId -Role old -CandidateDetails $d -ProductionDetails $pDet
    if ($notProd) { Write-Host "  REFUSED: $notProd - nothing deleted." -ForegroundColor Red; return $false }

    Write-Host ""
    Write-Host "  OLD BLUE to delete : $($old.Id) ($($old.Label)) - status $($d.Status), $($d.Engine) $($d.EngineVersion), deletion protection $(if ($d.DeletionProtection) { 'ON' } else { 'off' })" -ForegroundColor Yellow
    if (@($d.Members).Count -gt 0) { Write-Host "  Cluster instances  : $(@($d.Members) -join ', ')" -ForegroundColor Yellow }
    Write-Host "  PRODUCTION         : $($prod.Id) - not touched" -ForegroundColor Green

    $doStart = [bool]$StartStoppedProtected
    if ($d.Status -eq 'stopping') {
        if ($global:DryRun) { Write-Host "  [DRY-RUN] '$($old.Id)' is stopping - a real run waits until it is stopped." -ForegroundColor Magenta }
        else {
            Write-Host "  '$($old.Id)' is stopping - waiting until stopped (up to 20 min, ESC = cancel)..." -ForegroundColor Cyan
            if (-not (Wait-BGSwResourceStatus -Id $old.Id -Type $old.Type -Status 'stopped' -TimeoutSeconds 1200)) { Write-Host "  Cancelled - '$($old.Id)' is not stopped yet. Nothing deleted." -ForegroundColor Yellow; return $false }
            $d.Status = 'stopped'
        }
    }
    if ($d.DeletionProtection -and $d.Status -eq 'stopped') {
        $doStart = Resolve-BGSwOldBlueDeleteStart -Id $old.Id -Type $old.Type -Confirmed:$Confirmed -StartStoppedProtected:$StartStoppedProtected
        if (-not $doStart) { return $false }
    }

    $window = Get-BGSwProtectionWindow -Arn $d.Arn -TagList $d.TagList -HasTagList:([bool]$d.HasTagList) -BGDeploymentId $BGDeploymentId
    if ($Confirmed -and $window.Protected -and -not $AllowProtectionWindowOverride) { Write-Host "  REFUSED: '$($old.Id)' is inside the $($window.Hours) h protection window - delete it on its own. Nothing deleted." -ForegroundColor Red; return $false }
    if (-not $Confirmed -and -not (Confirm-BGSwProtectionWindow -Id $old.Id -Window $window)) { Write-Host "  Cancelled - nothing deleted." -ForegroundColor Yellow; return $false }

    $choice = if ($FinalSnapshot) { [PSCustomObject]@{ Proceed = -not ($FinalSnapshot -eq 'keep' -and $d.IsReadReplica); SnapshotId = $(if ($FinalSnapshot -eq 'keep') { New-BGSwFinalSnapshotId -Id $old.Id }) } } else { Read-BGSwFinalSnapshotChoice -Id $old.Id -Type $old.Type -Details $d }
    if (-not $choice.Proceed) { Write-Host "  Cancelled - nothing deleted." -ForegroundColor Yellow; return $false }
    Show-RdsPlannedCommand -Arguments (Get-RdsDeleteArguments -Kind ([string]$old.Type) -Id $old.Id -FinalSnapshotId $choice.SnapshotId) -Label 'Delete command (old Blue)'
    if (-not $Confirmed -and -not (Confirm-CriticalAction -Action 'DELETE' -Resources @($old.Id) -RequireResourceName)) { Write-Host "  Cancelled - nothing deleted." -ForegroundColor Yellow; return $false }

    Write-Host ""
    $delBgArg = if ($SkipDeploymentDelete) { '' } else { $BGDeploymentId }
    $r = Remove-BGSwMember -Id $old.Id -Type $old.Type -FinalSnapshotId $choice.SnapshotId -DeleteDeploymentId $delBgArg -DeploymentStatus $Roles.Status -StartIfStoppedProtected:$doStart -Details $d
    $color = if ($r.Ok) { 'Green' } else { 'Red' }
    Write-Host "  $($r.Message)" -ForegroundColor $color
    if (-not $r.Ok -and $r.DeploymentDeleted) {
        Write-Host "  The Blue/Green resource is gone - delete '$($old.Id)' later with 'Delete Instance(s)'." -ForegroundColor Yellow
    }
    if ($r.Ok) {
        Invoke-BGReadReplicaPromptAfterCleanup -PrimaryId $prod.Id -BGDeploymentId $BGDeploymentId
    }
    return $r.Ok
}

function Invoke-BGSwDeleteGreen {
    <#
    .DESCRIPTION
    Before a switchover: deletes the GREEN together with the deployment in one AWS call
    (delete-blue-green-deployment --delete-target) - the simplest correct path: AWS removes every green
    member, the production (Blue) is not touched. No final snapshot exists on this path; the green is a
    copy of production kept in sync by replication. Returns $true when the delete was initiated.
    #>
    param([Parameter(Mandatory = $true)]$Deployment, [Parameter(Mandatory = $true)]$Roles, [switch]$Confirmed)
    $green = $Roles.Other
    $bgId = [string]$Deployment.BlueGreenDeploymentIdentifier
    if ($Roles.SwitchedOver -or -not $Roles.RolesCertain -or [string]::IsNullOrWhiteSpace($green.Id) -or $green.Id -ieq $Roles.Production.Id) {
        Write-Host "  REFUSED: the green cannot be determined safely (status $($Roles.Status)) - nothing deleted." -ForegroundColor Red
        return $false
    }
    $notProd = Test-BGSwNotProduction -Candidate $green -Production $Roles.Production -BGDeploymentId $bgId -Role green
    if ($notProd) {
        Write-Host "  REFUSED: $notProd - nothing deleted." -ForegroundColor Red
        return $false
    }
    # W-5 check 1: the deployment is read again right before the delete
    $fresh = Get-BGSwDeploymentFresh -Identifier $bgId -Attempts 2 -DelaySeconds 3
    if (-not $fresh.Ok -or $null -eq $fresh.Deployment) {
        Write-Host "  REFUSED: the deployment could not be re-read before the delete - nothing deleted." -ForegroundColor Red
        return $false
    }
    $again = Get-BGSwDeploymentRoles -Deployment $fresh.Deployment
    if ([string]$again.Status -ne [string]$Roles.Status -or $again.SwitchedOver -or $again.Other.Id -ne $green.Id) {
        Write-Host "  REFUSED: the deployment changed since it was shown (now $($again.Status)) - nothing deleted." -ForegroundColor Red
        return $false
    }
    Write-Host ""
    Write-Host "  AWS deletes the GREEN '$($green.Id)' ($($green.Label)) and the other green members together with the deployment" -ForegroundColor Yellow
    Write-Host "  (delete-blue-green-deployment --delete-target). The PRODUCTION '$($Roles.Production.Id)' is not touched." -ForegroundColor Yellow
    Write-Host "  No final snapshot is taken: the green is a copy of production kept in sync by replication -" -ForegroundColor Yellow
    Write-Host "  changes made ONLY on the green are lost." -ForegroundColor Yellow
    $d = $null
    try { $d = Get-BGSwResourceDetails -Id $green.Id -Type $green.Type } catch {
        Write-Host "  (Could not read the green's deletion protection setting: $(Get-AwsErrorKind $_))" -ForegroundColor DarkGray
    }
    if (-not $Confirmed -and -not (Confirm-CriticalAction -Action 'DELETE' -Resources @($green.Id) -RequireResourceName)) {
        Write-Host "  Cancelled - nothing deleted." -ForegroundColor Yellow
        return $false
    }
    $modVerb = if ($green.Type -eq 'cluster') { 'modify-db-cluster' } else { 'modify-db-instance' }
    $idFlag = if ($green.Type -eq 'cluster') { '--db-cluster-identifier' } else { '--db-instance-identifier' }
    $disabled = $false
    if ($d -and $d.DeletionProtection) {
        Write-Host "  Deletion protection is ON for '$($green.Id)' - switching it off (AWS requires it for --delete-target)..." -ForegroundColor Cyan
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", $modVerb, $idFlag, $green.Id, "--no-deletion-protection", "--apply-immediately", "--profile", $global:AWSProfile) | Out-Null
            $disabled = $true
        } catch {
            Write-Host "  Could not switch off deletion protection ($(Get-AwsErrorKind $_)): $($_.Exception.Message) - nothing deleted." -ForegroundColor Red
            return $false
        }
    }
    $ok = Remove-BGSwDeploymentResource -BGDeploymentId $bgId -Status $Roles.Status -DeleteTarget
    if (-not $ok -and $disabled) {
        try {
            Invoke-AWS-WithRetry -Arguments @("rds", $modVerb, $idFlag, $green.Id, "--deletion-protection", "--apply-immediately", "--profile", $global:AWSProfile) | Out-Null
            Write-Host "  The delete failed - deletion protection on '$($green.Id)' was switched back ON." -ForegroundColor Yellow
        } catch {
            Write-Host "  WARNING: deletion protection on '$($green.Id)' could NOT be switched back on - re-enable it manually!" -ForegroundColor Red
        }
    }
    if ($ok) { Clear-InstanceCache }
    return $ok
}

function Invoke-BGSwDeleteResourceOnly {
    param([Parameter(Mandatory = $true)]$Deployment, [Parameter(Mandatory = $true)]$Roles, [switch]$Confirmed)
    $bgId = [string]$Deployment.BlueGreenDeploymentIdentifier
    Write-Host ""
    Write-Host "  Deleting the Blue/Green deployment resource does not delete any database." -ForegroundColor White
    if ($Roles.SwitchedOver) {
        Write-Host "  The old Blue '$($Roles.Other.Id)' stays - delete it later or keep it stopped." -ForegroundColor Yellow
        Write-Host "  Note: AWS may lift its read-only protection when the deployment is deleted - make sure no application still writes to it." -ForegroundColor DarkGray
    } else {
        Write-Host "  The GREEN '$($Roles.Other.Id)' keeps running (and costing) as a standalone database - delete it later." -ForegroundColor Yellow
    }
    $confirmName = if ($Deployment.BlueGreenDeploymentName) { [string]$Deployment.BlueGreenDeploymentName } else { $bgId }
    if (-not $Confirmed -and -not (Confirm-CriticalAction -Action 'DELETE' -Resources @($confirmName))) {
        Write-Host "  Cancelled - nothing deleted." -ForegroundColor Yellow
        return $false
    }
    $ok = Remove-BGSwDeploymentResource -BGDeploymentId $bgId -Status $Roles.Status
    if ($ok -and $Roles.SwitchedOver) {
        Write-BGSwAutoStartReminder
        Invoke-BGReadReplicaPromptAfterCleanup -PrimaryId $Roles.Production.Id -BGDeploymentId $bgId
    }
    return $ok
}

function Get-BGSwDeleteOptions {
    <#
    .DESCRIPTION
    Menu entries of the delete flow for a deployment's roles (pure). The current PRODUCTION is never
    a target. Each entry: Label, Action ('resource' | 'oldblue' | 'green' | 'cancel'), TargetId.
    #>
    param([Parameter(Mandatory = $true)]$Roles)
    $opts = @([PSCustomObject]@{ Label = "Delete the Blue/Green deployment resource only (all databases stay)"; Action = 'resource'; TargetId = $null })
    $other = $Roles.Other
    if ($Roles.RolesCertain -and $other.Id -and $other.Id -ine $Roles.Production.Id) {
        if ($Roles.SwitchedOver) {
            $opts += [PSCustomObject]@{ Label = "Delete the OLD BLUE '$($other.Id)' ($($other.Label), final snapshot by default) + the deployment resource"; Action = 'oldblue'; TargetId = $other.Id }
        } else {
            $opts += [PSCustomObject]@{ Label = "Delete the GREEN '$($other.Id)' ($($other.Label)) together with the deployment (AWS --delete-target, no final snapshot)"; Action = 'green'; TargetId = $other.Id }
        }
    }
    $opts += [PSCustomObject]@{ Label = "Cancel"; Action = 'cancel'; TargetId = $null }
    return $opts
}

function Remove-BGDeployment-Interactive {
    if (-not (Assert-WritableProfile 'Delete Blue/Green deployment')) { Read-Host "Press Enter to menu..." | Out-Null; return }
    $picked = @(Select-BGSwDeployment -Title "Select Blue/Green Deployment(s) to DELETE (SPACE = several, Ctrl+A = all shown)" -MultiSelect)
    if ($picked.Count -eq 0) { return }
    if ($picked.Count -gt 1) { Invoke-BGSwDeleteBatch -Deployments $picked; return }
    $picked = $picked[0]
    $bgId = [string]$picked.BlueGreenDeploymentIdentifier

    $choice = $null
    while ($true) {
        # Fresh roles: the list may be up to a minute old, and roles flip with the switchover.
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
        $bg = $fetch.Deployment
        $roles = Get-BGSwDeploymentRoles -Deployment $bg
        $bgName = [string]$bg.BlueGreenDeploymentName

        if ($roles.Status -eq 'SWITCHOVER_IN_PROGRESS') {
            Write-Host "A switchover of '$bgName' is in progress - nothing can be deleted now." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        if ($roles.Status -eq 'DELETING') {
            Write-Host "Deployment '$bgName' is already being deleted." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }

        $opts = @(Get-BGSwDeleteOptions -Roles $roles)
        $roleText = "PRODUCTION: $($roles.Production.Id) | $($roles.OtherRole): $($roles.Other.Id)"
        if (-not $roles.RolesCertain) { $roleText += " (roles unconfirmed while $($roles.Status) - only the resource can be deleted)" }
        $title = "DELETE '$bgName' [$($roles.Status)] - $roleText"
        $res = Resolve-MenuResult -Result (Show-Menu -Title $title -Options $opts) -Count $opts.Count -ExcludeLast 1
        if ($res.Action -eq 'Refresh') { continue }
        if ($res.Action -ne 'Selected') { return }
        $choice = $opts[$res.Index]
        break
    }

    Show-Header
    Write-Host "DELETE BLUE/GREEN DEPLOYMENT: $bgName ($bgId)  [status $($roles.Status)]" -ForegroundColor Magenta
    Write-Host "------------------------------------------------------------"
    Write-Host ("  PRODUCTION     : {0} ({1}) - never deleted here" -f $roles.Production.Id, $roles.Production.Label) -ForegroundColor Green
    Write-Host ("  {0,-15}: {1} ({2})" -f $roles.OtherRole, $roles.Other.Id, $roles.Other.Label) -ForegroundColor Yellow
    Write-Host "------------------------------------------------------------"

    switch ($choice.Action) {
        'resource' { [void](Invoke-BGSwDeleteResourceOnly -Deployment $bg -Roles $roles) }
        'oldblue'  { [void](Invoke-BGSwDeleteOldBlue -BGDeploymentId $bgId -Roles $roles) }
        'green'    { [void](Invoke-BGSwDeleteGreen -Deployment $bg -Roles $roles) }
    }
    Read-Host "Press Enter to menu..." | Out-Null
}
# --- BLUE/GREEN SWITCHOVER (single + batch), POST-SWITCHOVER VERIFICATION, CLEANUP WIZARD ---
# Shared helpers (roles, fresh describe, lag, key polling, picker) live in 18-BG-Monitor.ps1,
# member/resource deletion helpers in 19-BG-Delete.ps1.

function Read-BGSwIntegerInRange {
    <#
    .DESCRIPTION
    Asks for a whole number in Min..Max with a re-prompt on invalid input.
    Enter = -Default, Q = cancel ($null).
    #>
    param([string]$Prompt, [int]$Min, [int]$Max, [int]$Default)
    while ($true) {
        $raw = "$(Read-Host "$Prompt [$Min-$Max, Enter = $Default, Q = cancel]")".Trim()
        if ($raw -eq '') { return $Default }
        if ($raw -ieq 'q') { return $null }
        $n = 0
        if ($raw -match '^\d{1,9}$' -and [int]::TryParse($raw, [ref]$n) -and $n -ge $Min -and $n -le $Max) { return $n }
        Write-Host "  '$raw' is not valid - enter a whole number between $Min and $Max." -ForegroundColor Yellow
    }
}

function Read-BGSwSwitchoverTimeout {
    # Switchover timeout in seconds: AWS accepts 30 (minimum) .. 3600; default 300.
    param([string]$Prompt = "Switchover timeout in seconds (AWS minimum 30)")
    return (Read-BGSwIntegerInRange -Prompt $Prompt -Min 30 -Max 3600 -Default 300)
}

function Write-BGSwAutoStartReminder {
    Write-Host "  Note: AWS auto-starts stopped DBs after 7 days - delete old Blue before then." -ForegroundColor DarkGray
}

function Resolve-BGOldBlueTarget {
    <#
    .DESCRIPTION
    Identifies the OLD Blue after a switchover - the only database the stop / cleanup may touch.
    After a switchover the ORIGINAL source name belongs to the NEW production, so there is no
    fallback to it: a fresh describe (up to -Attempts tries with short waits on errors) must show
    SWITCHOVER_COMPLETED and a Source (via Get-RdsArnInfo, db or cluster) that differs from the
    pre-switchover source identifier.
    Returns @{ Id; Type ('db'|'cluster'); Arn; ProductionId; Deployment } or $null when it refuses
    (the explanation is printed unless -Quiet and is stored in -Reason when given).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$BGDeploymentId,
        [Parameter(Mandatory = $true)][string]$PreSwitchoverSourceId,
        [int]$Attempts = 3,
        [int]$DelaySeconds = 5,
        [switch]$Quiet,
        [ref]$Reason
    )
    $why = $null
    $fetch = Get-BGSwDeploymentFresh -Identifier $BGDeploymentId -Attempts $Attempts -DelaySeconds $DelaySeconds
    if (-not $fetch.Ok) {
        $why = "the deployment could not be read after the switchover ($($fetch.Kind): $($fetch.Error))"
    } elseif ($null -eq $fetch.Deployment) {
        $why = "the deployment no longer exists, so AWS can no longer tell which database is the old Blue"
    } elseif ([string]$fetch.Deployment.Status -ne 'SWITCHOVER_COMPLETED') {
        $why = "the deployment status is $($fetch.Deployment.Status), not SWITCHOVER_COMPLETED"
    } else {
        $roles = Get-BGSwDeploymentRoles -Deployment $fetch.Deployment
        $old = $roles.Source
        if ([string]::IsNullOrWhiteSpace($old.Id)) {
            $why = "the deployment reports no Source"
        } elseif ($old.Id -ieq $PreSwitchoverSourceId.Trim()) {
            $why = "AWS still reports '$($old.Id)' as the Source - after a switchover that name belongs to the NEW production"
        } elseif ($old.Id -ieq $roles.Production.Id) {
            $why = "Source and Target are the same database ('$($old.Id)')"
        } elseif ($old.ArnType -and @('db', 'cluster') -notcontains $old.ArnType) {
            $why = "unexpected Source resource type '$($old.ArnType)'"
        } else {
            if ($Reason) { $Reason.Value = $null }
            return [PSCustomObject]@{
                Id           = $old.Id
                Type         = $old.Type
                Arn          = $old.Arn
                ProductionId = $roles.Production.Id
                Deployment   = $fetch.Deployment
            }
        }
    }
    if ($Reason) { $Reason.Value = $why }
    Write-Log "Old Blue NOT identified for $BGDeploymentId (pre-switchover source '$PreSwitchoverSourceId'): $why" -NoConsole
    if (-not $Quiet) {
        Write-Host "  The old Blue cannot be identified safely: $why." -ForegroundColor Yellow
        Write-Host "  Stop and cleanup of the old Blue are SKIPPED - '$PreSwitchoverSourceId' is now the PRODUCTION name." -ForegroundColor Yellow
        Write-Host "  Check the deployment in the console (the old Blue is usually renamed to '$PreSwitchoverSourceId-old1')." -ForegroundColor DarkGray
    }
    return $null
}

function Get-BGSwSwitchoverPollVerdict {
    <#
    .DESCRIPTION
    Pure decision for one poll of a running switchover:
      IN_PROGRESS            keep waiting (also AVAILABLE before AWS reported SWITCHOVER_IN_PROGRESS)
      SWITCHOVER_COMPLETED   done
      SWITCHOVER_FAILED / INVALID_CONFIGURATION   stop waiting, show StatusDetails
      ROLLED_BACK            back to AVAILABLE after SWITCHOVER_IN_PROGRESS (AWS rolled the switchover
                             back, e.g. timeout) - or still AVAILABLE well after the switchover timeout
      GONE / DELETING        the deployment disappeared / is being deleted
    #>
    param($Deployment, [bool]$SeenInProgress, [double]$ElapsedSeconds, [int]$TimeoutSeconds)
    if ($null -eq $Deployment) {
        return [PSCustomObject]@{ Verdict = 'GONE'; Status = ''; Detail = 'the deployment no longer exists'; SeenInProgress = $SeenInProgress }
    }
    $st = [string]$Deployment.Status
    $detail = [string]$Deployment.StatusDetails
    $seen = $SeenInProgress
    $verdict = 'IN_PROGRESS'
    switch ($st) {
        'SWITCHOVER_COMPLETED'   { $verdict = 'SWITCHOVER_COMPLETED' }
        'SWITCHOVER_FAILED'      { $verdict = 'SWITCHOVER_FAILED' }
        'INVALID_CONFIGURATION'  { $verdict = 'INVALID_CONFIGURATION' }
        'SWITCHOVER_IN_PROGRESS' { $seen = $true }
        'DELETING'               { $verdict = 'DELETING' }
        'AVAILABLE' {
            $suffix = if ($detail) { " ($detail)" } else { "" }
            if ($SeenInProgress) {
                $verdict = 'ROLLED_BACK'
                $detail = "switchover timed out and was rolled back by AWS$suffix"
            } elseif ($ElapsedSeconds -gt ($TimeoutSeconds + 60)) {
                $verdict = 'ROLLED_BACK'
                $detail = "status is AVAILABLE again after the switchover timeout - the switchover was rolled back by AWS (or never started)$suffix"
            }
        }
    }
    return [PSCustomObject]@{ Verdict = $verdict; Status = $st; Detail = $detail; SeenInProgress = $seen }
}

function Invoke-BGSwRollbackRetry {
    <#
    .DESCRIPTION
    Retries a switchover that AWS ROLLED BACK (busy database: the switchover timeout passed). Only items with
    FinalStatus ROLLED_BACK are retried (also a rollback the 15 s poll never saw as SWITCHOVER_IN_PROGRESS - AWS accepted
    our start call, so AVAILABLE after the timeout means it was rolled back); SWITCHOVER_FAILED, INVALID_CONFIGURATION,
    TIMED_OUT, STOPPED_WAITING and the rest end at once. At most -Retries extra attempts (so 3 = 4 attempts in all).
    Every retry is a new promote of production, so before it: -DelaySeconds pause (ESC stops the retries), a fresh
    describe (AVAILABLE, tasks COMPLETED, no new blocking check - items carry FirstBlockingIds), a wait for replica lag
    <= 1 s (at most -LagMaxSeconds) and a 60 s countdown (ESC cancels). The snapshot and the state file are not repeated;
    the timeout stays the same. Sets Attempts / RetryNote on the items; an item that stays ROLLED_BACK says so in StatusDetails.
    -Start / -Poll / -GetFresh / -Gate / -WaitLag / -Pause / -Countdown replace the AWS calls and the waits (tests).
    #>
    param(
        [Parameter(Mandatory = $true)][object[]]$Items,
        [Parameter(Mandatory = $true)][int]$TimeoutSeconds,
        [int]$Retries = 0,
        [int]$DelaySeconds = 600,
        [int]$LagMaxSeconds = 1800,
        [scriptblock]$Start,
        [scriptblock]$Poll,
        [scriptblock]$GetFresh,
        [scriptblock]$Gate,
        [scriptblock]$WaitLag,
        [scriptblock]$Pause,
        [scriptblock]$Countdown
    )
    foreach ($it in $Items) {
        if (-not $it.PSObject.Properties['Attempts']) { $it | Add-Member -NotePropertyName Attempts -NotePropertyValue 1 }
        if (-not $it.PSObject.Properties['RetryNote']) { $it | Add-Member -NotePropertyName RetryNote -NotePropertyValue '' }
    }
    $retryable = { param($i) $i.FinalStatus -eq 'ROLLED_BACK' }
    $stopRetry = $false
    for ($round = 1; $round -le $Retries -and -not $stopRetry; $round++) {
        $rolled = @($Items | Where-Object { & $retryable $_ })
        if ($rolled.Count -eq 0) { break }
        Write-Host ""
        Write-Host "  AWS rolled back the switchover of $(@($rolled.BGName) -join ', '). Retry $round/$Retries in $(Format-BGSwDuration $DelaySeconds) (ESC = no more retries)." -ForegroundColor Yellow
        Write-Log "Rollback retry $round/$Retries scheduled for $(@($rolled.BGName) -join ', ') in $DelaySeconds s" -NoConsole
        $esc = if ($Pause) { [bool](& $Pause $DelaySeconds) } else { [bool](Wait-BGSwCountdown -Seconds $DelaySeconds -Label 'Next attempt in') }
        if ($esc) { foreach ($i in $rolled) { $i.RetryNote = 'retries stopped with ESC' }; break }
        $go = [System.Collections.Generic.List[object]]::new()
        foreach ($i in $rolled) {
            $why = $null
            # fresh read -> wait for the lag -> fresh read again (the lag wait can take long) -> gate, right before the start
            $fr = if ($GetFresh) { & $GetFresh $i.BGId } else { Get-BGSwDeploymentFresh -Identifier $i.BGId -Attempts 3 -DelaySeconds 3 }
            if (-not $fr.Ok -or $null -eq $fr.Deployment) { $why = 'the deployment could not be re-read' }
            else {
                $w = if ($WaitLag) { & $WaitLag $fr.Deployment } else { Wait-BGSwReplicaLag -Deployment $fr.Deployment -MaxWaitSeconds $LagMaxSeconds }
                if ($w.Result -ne 'READY') { $why = "replica lag wait ended with $($w.Result)" }
            }
            if (-not $why) {
                $fr = if ($GetFresh) { & $GetFresh $i.BGId } else { Get-BGSwDeploymentFresh -Identifier $i.BGId -Attempts 3 -DelaySeconds 3 }
                if (-not $fr.Ok -or $null -eq $fr.Deployment) { $why = 'the deployment could not be re-read' }
                elseif ($Gate) { $why = & $Gate $fr.Deployment $i }
                elseif ([string]$fr.Deployment.Status -ne 'AVAILABLE') { $why = "the deployment status is $($fr.Deployment.Status)" }
                elseif (-not (Test-BGSwTasksComplete $fr.Deployment)) { $why = 'not all deployment tasks are COMPLETED' }
                else {
                    $nb = @(Get-BGSwBlockingChecks -Rows @(Get-BGSwPreSwitchoverChecks -Deployment $fr.Deployment) | Where-Object { $_.Id -ne 'lag' -and @($i.FirstBlockingIds) -notcontains $_.Id })
                    if ($nb.Count) { $why = 'checks changed: ' + (@($nb | ForEach-Object { "$($_.Name) $($_.Detail)" }) -join '; ') }
                }
            }
            if ($why) { $i.RetryNote = "not retried: $why"; Write-Host "  $($i.BGName): not retried - $why" -ForegroundColor Red; continue }
            $go.Add($i)
        }
        if ($go.Count -eq 0) { break }
        $esc = if ($Countdown) { [bool](& $Countdown 60) } else { [bool](Wait-BGSwCountdown -Seconds 60 -Label 'Retry starts automatically') }
        if ($esc) { foreach ($i in $go) { $i.RetryNote = 'retry cancelled with ESC' }; Write-Host '  Retry cancelled (ESC).' -ForegroundColor Yellow; break }
        $started = [System.Collections.Generic.List[object]]::new()
        foreach ($i in $go) {
            try {
                if ($Start) { & $Start $i }
                else { Invoke-AWS-WithRetry -Arguments @('rds', 'switchover-blue-green-deployment', '--blue-green-deployment-identifier', $i.BGId, '--switchover-timeout', "$TimeoutSeconds", '--profile', $global:AWSProfile) | Out-Null }
                $i.Attempts++
                Write-Log "Switchover of $($i.BGName) restarted after a rollback (attempt $($i.Attempts))" -ForegroundColor Cyan
                $started.Add($i)
            } catch {
                $i.FinalStatus = 'FAILED_TO_START'
                $i | Add-Member -NotePropertyName SwitchoverError -NotePropertyValue "retry could not be started: $("$($_.Exception.Message)".Trim())" -Force
                Write-Log "Retry of $($i.BGName) could not be started: $($_.Exception.Message)" -ForegroundColor Red
            }
        }
        if ($started.Count -eq 0) { break }
        if ($Poll) { & $Poll @($started.ToArray()) } else { Wait-BGSwSwitchoverCompletion -Items @($started.ToArray()) -TimeoutSeconds $TimeoutSeconds }
    }
    foreach ($i in $Items) {
        if ($i.FinalStatus -eq 'ROLLED_BACK' -and $i.Attempts -gt 1) { $i.StatusDetails = "rolled back $($i.Attempts) times - $($i.StatusDetails)" }
        elseif ($i.FinalStatus -eq 'ROLLED_BACK' -and $i.RetryNote) { $i.StatusDetails = "$($i.StatusDetails) ($($i.RetryNote))" }
    }
}

function Read-BGSwRetryAfterRollback {
    <#
    .DESCRIPTION
    Asked only when a switchover was rolled back by AWS (not before PROMOTE): shows the rolled-back items and their
    last replica lag reason, then Read-BGSwRollbackRetrySettings. Returns @{ Retries; DelaySeconds } (Retries 0 = no retry).
    #>
    param([object[]]$Items)
    $rb = @($Items | Where-Object { $_.FinalStatus -eq 'ROLLED_BACK' })
    if ($rb.Count -eq 0) { return [PSCustomObject]@{ Retries = 0; DelaySeconds = 0 } }
    Write-Host ""
    foreach ($i in $rb) { Write-Host "  $($i.BGName): rolled back by AWS$(if ($i.StatusDetails) { " - $($i.StatusDetails)" })" -ForegroundColor Red }
    $set = Read-BGSwRollbackRetrySettings
    if ($null -eq $set) { return [PSCustomObject]@{ Retries = 0; DelaySeconds = 0 } }
    return $set
}

function Read-BGSwRollbackRetrySettings {
    # Asked once before the PROMOTE confirmation. Returns @{ Retries; DelaySeconds } or $null (cancel). Default 3 (0 = off).
    $n = Read-BGSwIntegerInRange -Prompt "Retries after an AWS rollback (0-3; each attempt can block writes for up to the timeout)" -Min 0 -Max 3 -Default 3
    if ($null -eq $n) { return $null }
    $min = 0
    if ($n -gt 0) {
        $min = Read-BGSwIntegerInRange -Prompt "Minutes to wait before each retry (the replica lag must also be <= 1 s)" -Min 1 -Max 120 -Default 10
        if ($null -eq $min) { return $null }
    }
    return [PSCustomObject]@{ Retries = $n; DelaySeconds = $min * 60 }
}

function Wait-BGSwSwitchoverCompletion {
    <#
    .DESCRIPTION
    Shared poller of the single and the batch switchover: a fresh Get-BlueGreenDeployment per item
    every -IntervalSeconds (15 s) within a budget of the switchover timeout + -ExtraSeconds (300 s).
    Items need BGId and BGName; the function sets FinalStatus (SWITCHOVER_COMPLETED, SWITCHOVER_FAILED,
    INVALID_CONFIGURATION, ROLLED_BACK, GONE, DELETING, TIMED_OUT or STOPPED_WAITING), StatusDetails,
    LastStatus and LastDeployment. ESC (or Ctrl+C) stops waiting - AWS continues the switchover.
    -Fetch / -Now / -Wait replace the describe call, the clock and the pause (tests).
    #>
    param(
        [Parameter(Mandatory = $true)][object[]]$Items,
        [Parameter(Mandatory = $true)][int]$TimeoutSeconds,
        [int]$IntervalSeconds = 15,
        [int]$ExtraSeconds = 300,
        [scriptblock]$Fetch,
        [scriptblock]$Now,
        [scriptblock]$Wait
    )
    foreach ($it in $Items) {
        $it | Add-Member -NotePropertyName FinalStatus -NotePropertyValue 'IN_PROGRESS' -Force
        $it | Add-Member -NotePropertyName SeenInProgress -NotePropertyValue $false -Force
        $it | Add-Member -NotePropertyName StatusDetails -NotePropertyValue '' -Force
        $it | Add-Member -NotePropertyName LastStatus -NotePropertyValue '' -Force
        $it | Add-Member -NotePropertyName LastDeployment -NotePropertyValue $null -Force
        $it | Add-Member -NotePropertyName PollErrors -NotePropertyValue 0 -Force
    }
    $budget = $TimeoutSeconds + $ExtraSeconds
    $start = if ($Now) { & $Now } else { Get-Date }
    Write-Host ""
    Write-Host "Waiting for switchover (poll every ${IntervalSeconds}s, budget $(Format-BGSwDuration $budget), ESC = stop waiting)..." -ForegroundColor Cyan
    $prevCtrlC = Enter-BGSwCtrlCAsInput
    try {
        while ($true) {
            $pending = @($Items | Where-Object { $_.FinalStatus -eq 'IN_PROGRESS' })
            if ($pending.Count -eq 0) { break }
            $esc = if ($Wait) { [bool](& $Wait $IntervalSeconds) } else { Wait-BGSwEscape -Seconds $IntervalSeconds }
            $nowT = if ($Now) { & $Now } else { Get-Date }
            $elapsed = ($nowT - $start).TotalSeconds
            if ($esc) {
                foreach ($it in $pending) { $it.FinalStatus = 'STOPPED_WAITING' }
                Write-Host "  Stopped waiting (AWS continues switchover in background)." -ForegroundColor Yellow
                break
            }
            $remaining = [math]::Max(0, $budget - $elapsed)
            $tickTag = "[{0} / -{1}]" -f (Format-BGSwDuration $elapsed), (Format-BGSwDuration $remaining)
            $authProblem = $null
            $pollMap = if (-not $Fetch -and $pending.Count -gt 1) { Get-BGSwDeploymentsByIdParallel -Ids @($pending | ForEach-Object { $_.BGId }) } else { $null }
            foreach ($it in $pending) {
                $dep = $null
                if ($pollMap) {
                    $pr = $pollMap[$it.BGId]
                    if (-not $pr -or -not $pr.Ok) {
                        $kind = if ($pr) { $pr.Kind } else { 'Unknown' }
                        if ($kind -eq 'Auth' -or $kind -eq 'AccessDenied') { $authProblem = $kind; break }
                        $it.PollErrors = $it.PollErrors + 1; Write-Log "Switchover poll error ($($it.BGName)): $kind" -NoConsole
                        Write-Host "  $tickTag $($it.BGName): poll error ($kind) - retrying" -ForegroundColor DarkYellow; continue
                    }
                    $dep = $pr.Deployment
                } else {
                    try { $dep = if ($Fetch) { & $Fetch $it.BGId } else { Get-BlueGreenDeployment -Identifier $it.BGId } } catch {
                        $kind = Get-AwsErrorKind $_
                        if ($kind -eq 'Auth' -or $kind -eq 'AccessDenied') { $authProblem = $kind; break }
                        $it.PollErrors = $it.PollErrors + 1; Write-Log "Switchover poll error ($($it.BGName)): $kind" -NoConsole
                        Write-Host "  $tickTag $($it.BGName): poll error ($kind) - retrying" -ForegroundColor DarkYellow; continue
                    }
                }
                $it.PollErrors = 0
                $v = Get-BGSwSwitchoverPollVerdict -Deployment $dep -SeenInProgress $it.SeenInProgress -ElapsedSeconds $elapsed -TimeoutSeconds $TimeoutSeconds
                $it.SeenInProgress = $v.SeenInProgress; $it.LastStatus = $v.Status
                $members = ""
                if ($dep) {
                    $sd = @(@($dep.SwitchoverDetails) | Where-Object { $null -ne $_ })
                    if ($sd.Count -gt 0) { $members = " ($(@($sd | Where-Object { $_.Status -eq 'SWITCHOVER_COMPLETED' }).Count)/$($sd.Count))" }
                }
                $shown = if ($v.Status) { $v.Status } else { 'GONE' }
                Write-Log "Switchover poll $tickTag $($it.BGName): $shown$members" -NoConsole
                Write-Host "  $tickTag $($it.BGName): $shown$members" -ForegroundColor (Get-BGSwStatusColor $v.Status)
                if ($v.Verdict -ne 'IN_PROGRESS') { $it.FinalStatus = $v.Verdict; $it.StatusDetails = $v.Detail; $it.LastDeployment = $dep }
            }
            if ($authProblem) {
                # Expired / missing credentials: polling on would only repeat the login prompt every 15 s.
                foreach ($it in @($Items | Where-Object { $_.FinalStatus -eq 'IN_PROGRESS' })) {
                    $it.FinalStatus = 'STOPPED_WAITING'
                    $it.StatusDetails = "the status can no longer be read ($authProblem) - AWS continues the switchover"
                }
                Write-Host "  Stopped waiting: AWS credentials problem ($authProblem). AWS continues the switchover - log in again and follow it in 'Monitor Deployment Status'." -ForegroundColor Yellow
                break
            }
            $still = @($Items | Where-Object { $_.FinalStatus -eq 'IN_PROGRESS' })
            if ($still.Count -gt 0 -and $elapsed -ge $budget) {
                foreach ($it in $still) { $it.FinalStatus = 'TIMED_OUT' }
                break
            }
        }
    } finally {
        Exit-BGSwCtrlCAsInput $prevCtrlC
    }
}

