# Change Instance Type (RDS Management menu): pick the instance, pick the new class, modify-db-instance --db-instance-class.
# Part 49, not 42b: the class list comes from Get-BGCreateOrderableClasses (part 44) and the layering test forbids forward calls.

function Get-InstClassMenuOrder {
    <#
    .DESCRIPTION
    Classes for the picker: the family of the current class first (db.r6i.* for a db.r6i.large instance),
    then the rest in the order given (Get-BGCreateOrderableClasses already sorts by family and size).
    #>
    param([string[]]$Classes, [string]$Current)
    $fam = (@("$Current" -split '\.') | Select-Object -First 2) -join '.'
    $same = @($Classes | Where-Object { $Current -and $_ -like "$fam.*" })
    return @($same + @($Classes | Where-Object { $same -notcontains $_ }))
}

function Get-InstClassModifyArguments {
    param([string]$InstanceId, [string]$TargetClass, [bool]$ApplyNow)
    $a = @('rds', 'modify-db-instance', '--db-instance-identifier', $InstanceId, '--db-instance-class', $TargetClass)
    if ($ApplyNow) { $a += '--apply-immediately' }
    return ($a + @('--output', 'json', '--profile', $global:AWSProfile))
}

function Select-InstClassInstance {
    # One instance from the list (type to filter, F5 re-reads, F1 restart). The label shows the current class. Returns $null on cancel.
    $force = $false
    while ($true) {
        $instances = @(Get-CachedRDSInstances -Force:$force | Where-Object { $_ })
        $force = $false
        if ($instances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return $null
        }
        $options = @($instances | ForEach-Object { "$($_.DBInstanceIdentifier) ($($_.Engine)) [$($_.DBInstanceStatus)] $($_.DBInstanceClass)" })
        $options += 'Cancel'
        $r = Resolve-MenuResult -Result (Show-Menu -Title 'Change Instance Type - select the DB instance (F5 = refresh)' -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return $null }
        return $instances[$r.Index]
    }
}

function Select-InstClassTarget {
    <#
    .DESCRIPTION
    New class for the instance: only classes AWS offers for its engine version, license model, storage type
    and (for Multi-AZ) Multi-AZ - so the list never offers a class modify-db-instance would refuse.
    The current class is left out; its family comes first. Empty list or API error = typed by hand.
    Returns @{ Action = 'Selected' | 'Cancel'; Value }.
    #>
    param($Instance)
    $engine = [string]$Instance.Engine
    $ver = [string]$Instance.EngineVersion
    $cur = [string]$Instance.DBInstanceClass
    $multiAz = "$($Instance.MultiAZ)" -eq 'True'
    $force = $false
    while ($true) {
        Write-Host "Fetching instance types for $engine $ver ($($Instance.LicenseModel), $($Instance.StorageType)$(if ($multiAz) { ', Multi-AZ' }))..." -ForegroundColor Green
        $classes = @()
        try {
            $classes = @(Get-BGCreateOrderableClasses -Engine $engine -EngineVersion $ver -LicenseModel ([string]$Instance.LicenseModel) -StorageType ([string]$Instance.StorageType) -MultiAZ:$multiAz -Force:$force)
        } catch {
            Write-Host "Could not list the instance types ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Yellow
        }
        $force = $false
        $classes = @(Get-InstClassMenuOrder -Classes @($classes | Where-Object { $_ -and $_ -ne $cur }) -Current $cur)
        if ($classes.Count -eq 0) {
            Write-Host "No other instance type is listed for this engine / storage - type one by hand." -ForegroundColor Yellow
            $m = Read-BGCreateManualInstanceClass -CurrentClass $cur
            if ($m.Action -ne 'OK' -or -not $m.Value) { return [PSCustomObject]@{ Action = 'Cancel'; Value = $null } }
            return [PSCustomObject]@{ Action = 'Selected'; Value = [string]$m.Value }
        }
        $options = @($classes) + 'Cancel'
        $r = Resolve-MenuResult -Result (Show-Menu -Title "New instance type for $($Instance.DBInstanceIdentifier) (current: $cur; type to filter, F5 = refresh)" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return [PSCustomObject]@{ Action = 'Cancel'; Value = $null } }
        return [PSCustomObject]@{ Action = 'Selected'; Value = [string]$classes[$r.Index] }
    }
}

function Set-RDSInstanceClass-Interactive {
    # ponytail: no pre-change snapshot (a class change keeps the data) and no completion tracking - 'Monitor Instance State' shows it.
    if (-not (Assert-WritableProfile 'Change instance type')) { Read-Host "Press Enter to menu..."; return }
    $picked = Select-InstClassInstance
    if (-not $picked) { return }
    $id = [string]$picked.DBInstanceIdentifier

    Show-Header
    Write-Host "Reading the current state of '$id'..." -ForegroundColor DarkGray
    $inst = Get-CurrentInstanceObject -InstanceId $id -Force
    if (-not $inst) {
        Write-Host "Instance '$id' was not found (deleted, or the list could not be read)." -ForegroundColor Red
        Read-Host "Press Enter to menu..."
        return
    }
    $role = Get-InstOpsRole -Instance $inst
    if ($role.IsClusterMember -and -not $role.IsAurora) {
        Write-Host "'$id' is a member of the Multi-AZ DB cluster '$($role.ClusterId)': its instance type is changed on the cluster (modify-db-cluster --db-cluster-instance-class), not per instance." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $pick = Select-InstClassTarget -Instance $inst
    if ($pick.Action -ne 'Selected') { return }
    $cur = [string]$inst.DBInstanceClass
    $target = [string]$pick.Value
    $multiAz = "$($inst.MultiAZ)" -eq 'True'

    Show-Header
    Write-Host "CHANGE INSTANCE TYPE: $id  $cur -> $target" -ForegroundColor Magenta
    Write-Host "------------------------------------------"
    if ($role.IsAurora) {
        Write-Host "Aurora: only this instance of cluster '$($role.ClusterId)' changes. It restarts (writer = writes stop for that time)." -ForegroundColor Yellow
    } elseif ($multiAz) {
        Write-Host "Multi-AZ: the standby is changed first, then AWS fails over (short outage, usually 1-2 minutes)." -ForegroundColor Yellow
    } else {
        Write-Host "Single-AZ: the instance is unavailable while the change runs (usually several minutes)." -ForegroundColor Yellow
    }
    $pending = if ($inst.PendingModifiedValues) { [string]$inst.PendingModifiedValues.DBInstanceClass } else { '' }
    if ($pending) { Write-Host "NOTE: a change to $pending is already pending - this request replaces it." -ForegroundColor Yellow }
    if ("$($inst.DBInstanceStatus)" -ne 'available') {
        Write-Host "WARNING: the instance status is '$($inst.DBInstanceStatus)' - AWS only accepts modifications when it is 'available'." -ForegroundColor Yellow
    }
    if ($role.HasReplicas) {
        Write-Host "NOTE: read replicas ($($role.Replicas -join ', ')) keep their own type - a replica smaller than its source may fall behind." -ForegroundColor Yellow
    }

    Write-Host ""
    $mw = [string]$inst.PreferredMaintenanceWindow
    $applyNow = Read-InstOpsYesNo -Prompt "Apply immediately? (y/N) [N = next maintenance window$(if ($mw) { " $mw UTC" })]" -Default $false

    # SSG-MONITORING only matters for a change that runs now, and only when the instance has the tag
    if ($applyNow -and @(@($inst.TagList) | Where-Object { $_ -and $_.Key -eq 'SSG-MONITORING' -and $_.Value }).Count -gt 0) {
        Write-Host "------------------------------------------"
        Write-InstOpsMonitoringTag -Instance $inst
        Write-Host "REMINDER: Disable monitoring before proceeding!" -ForegroundColor Red -BackgroundColor Yellow
        while ($true) {
            $k = "$(Read-Host '[M] Toggle SSG-MONITORING | [Enter] Continue')".Trim()
            if ($k -notmatch '^(?i)m$') { break }
            Invoke-MonitoringTagToggle -InstanceId $id -InstanceArn $inst.DBInstanceArn -TagList $inst.TagList | Out-Null
            $fresh = Get-CurrentInstanceObject -InstanceId $id -Force
            if ($fresh) { $inst = $fresh }
            Write-InstOpsMonitoringTag -Instance $inst
        }
    }

    Write-Host ""
    Write-Host "Instance:  $id" -ForegroundColor White
    Write-Host "Type:      $cur -> $target" -ForegroundColor Yellow
    Write-Host "Apply:     $(if ($applyNow) { 'IMMEDIATELY (downtime now)' } else { 'next maintenance window' })" -ForegroundColor White
    if (-not (Confirm-CriticalAction -Action 'CHANGE INSTANCE TYPE' -Phrase 'RESIZE' -Resources @($id))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    try {
        $res = Invoke-AwsJson -Arguments (Get-InstClassModifyArguments -InstanceId $id -TargetClass $target -ApplyNow $applyNow)
        Clear-InstanceCache
        if ($global:DryRun) {
            Write-Host "[DRY-RUN] Nothing was changed." -ForegroundColor Magenta
        } else {
            $db = if ($res) { $res.DBInstance } else { $null }
            Write-Host "Request accepted. Status: $(if ($db) { $db.DBInstanceStatus } else { '?' })" -ForegroundColor Green
            $pend = if ($db -and $db.PendingModifiedValues) { [string]$db.PendingModifiedValues.DBInstanceClass } else { '' }
            if ($pend) { Write-Host "Pending instance type: $pend$(if (-not $applyNow) { ' (applied in the next maintenance window)' })" -ForegroundColor Gray }
            if ($applyNow) { Write-Host "Follow it in 'Monitor Instance State' (modifying -> available)." -ForegroundColor DarkGray }
        }
    } catch {
        Write-Host "Change failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..."
}
