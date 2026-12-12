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
    # Instance(s) from the list: Enter = the highlighted one, SPACE / Ctrl+A = several (type to filter, F5 re-reads, F1 restart).
    # The label shows the current class. Returns the instance objects, nothing on cancel.
    $force = $false
    while ($true) {
        $instances = @(Get-CachedRDSInstances -Force:$force | Where-Object { $_ })
        $force = $false
        if ($instances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $options = @($instances | ForEach-Object { "$($_.DBInstanceIdentifier) ($($_.Engine)) [$($_.DBInstanceStatus)] $($_.DBInstanceClass)" })
        $r = Resolve-MenuResult -Result (Show-Menu -Title 'Change Instance Type - DB instance(s): Enter = this one, SPACE = several (F5 = refresh)' -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return }
        foreach ($i in @($r.Indices)) { $instances[$i] }
        return
    }
}

function Select-InstClassTarget {
    <#
    .DESCRIPTION
    New class for the instance(s): only classes AWS offers for the engine version, license model, storage type and (for
    Multi-AZ) Multi-AZ of EVERY instance given (one call per distinct combination) - so the list never offers a class
    modify-db-instance would refuse. One instance: its current class is left out. The first instance's family comes
    first. Empty list or API error = typed by hand. Returns @{ Action = 'Selected' | 'Cancel'; Value }.
    #>
    param([Parameter(Mandatory = $true)][object[]]$Instances)
    $first = $Instances[0]
    $cur = [string]$first.DBInstanceClass
    $force = $false
    while ($true) {
        $classes = $null
        $seen = @{}
        foreach ($inst in $Instances) {
            $multiAz = "$($inst.MultiAZ)" -eq 'True'
            $key = "$($inst.Engine)|$($inst.EngineVersion)|$($inst.LicenseModel)|$($inst.StorageType)|$multiAz"
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            Write-Host "Fetching instance types for $($inst.Engine) $($inst.EngineVersion) ($($inst.LicenseModel), $($inst.StorageType)$(if ($multiAz) { ', Multi-AZ' }))..." -ForegroundColor Green
            $got = @()
            try {
                $got = @(Get-BGCreateOrderableClasses -Engine ([string]$inst.Engine) -EngineVersion ([string]$inst.EngineVersion) -LicenseModel ([string]$inst.LicenseModel) -StorageType ([string]$inst.StorageType) -MultiAZ:$multiAz -Force:$force)
            } catch {
                Write-Host "Could not list the instance types ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Yellow
            }
            $classes = if ($null -eq $classes) { $got } else { @($classes | Where-Object { $got -contains $_ }) }
        }
        $force = $false
        $classes = @(Get-InstClassMenuOrder -Classes @($classes | Where-Object { $_ -and ($Instances.Count -gt 1 -or $_ -ne $cur) }) -Current $cur)
        $what = if ($Instances.Count -eq 1) { "$($first.DBInstanceIdentifier) (current: $cur)" } else { "$($Instances.Count) instances (types all of them accept)" }
        if ($classes.Count -eq 0) {
            Write-Host "No instance type is listed for $what - type one by hand." -ForegroundColor Yellow
            $m = Read-BGCreateManualInstanceClass -CurrentClass $cur
            if ($m.Action -ne 'OK' -or -not $m.Value) { return [PSCustomObject]@{ Action = 'Cancel'; Value = $null } }
            return [PSCustomObject]@{ Action = 'Selected'; Value = [string]$m.Value }
        }
        $options = @($classes) + 'Cancel'
        $r = Resolve-MenuResult -Result (Show-Menu -Title "New instance type for $what - type to filter, F5 = refresh" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return [PSCustomObject]@{ Action = 'Cancel'; Value = $null } }
        return [PSCustomObject]@{ Action = 'Selected'; Value = [string]$classes[$r.Index] }
    }
}

function Write-InstClassPlanLine {
    # One instance of the plan: type change, the downtime it causes and the notes that matter.
    param($Instance, $Role, [string]$Target)
    $id = [string]$Instance.DBInstanceIdentifier
    $kind = if ($Role.IsAurora) { "Aurora: only this instance of '$($Role.ClusterId)' restarts (writer = writes stop)" } elseif ("$($Instance.MultiAZ)" -eq 'True') { 'Multi-AZ: standby first, then failover (1-2 min outage)' } else { 'Single-AZ: unavailable while the change runs (several minutes)' }
    Write-Host ("  {0,-34} {1} -> {2}" -f $id, $Instance.DBInstanceClass, $Target) -ForegroundColor Yellow
    Write-Host "      $kind" -ForegroundColor DarkYellow
    $pending = if ($Instance.PendingModifiedValues) { [string]$Instance.PendingModifiedValues.DBInstanceClass } else { '' }
    if ($pending) { Write-Host "      NOTE: a change to $pending is already pending - this request replaces it." -ForegroundColor Yellow }
    if ("$($Instance.DBInstanceStatus)" -ne 'available') { Write-Host "      WARNING: status '$($Instance.DBInstanceStatus)' - AWS only accepts modifications when it is 'available'." -ForegroundColor Yellow }
    if ($Role.HasReplicas) { Write-Host "      NOTE: read replicas ($($Role.Replicas -join ', ')) keep their own type - a replica smaller than its source may fall behind." -ForegroundColor Yellow }
}

function Set-RDSInstanceClass-Interactive {
    # ponytail: no pre-change snapshot (a class change keeps the data) and no completion tracking - 'Monitor Instance State' shows it.
    if (-not (Assert-WritableProfile 'Change instance type')) { Read-Host "Press Enter to menu..."; return }
    $picked = @(Select-InstClassInstance)
    if ($picked.Count -eq 0) { return }

    Show-Header
    Write-Host "Reading the current state of $($picked.Count) instance(s)..." -ForegroundColor DarkGray
    $null = Get-CachedRDSInstances -Force
    $items = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $picked) {
        $id = [string]$p.DBInstanceIdentifier
        $inst = Get-CurrentInstanceObject -InstanceId $id
        if (-not $inst) { $skipped.Add("$id - not found (deleted, or the list could not be read)"); continue }
        $role = Get-InstOpsRole -Instance $inst
        if ($role.IsClusterMember -and -not $role.IsAurora) { $skipped.Add("$id - member of the Multi-AZ DB cluster '$($role.ClusterId)': its instance type is changed on the cluster (modify-db-cluster --db-cluster-instance-class), not per instance"); continue }
        $items.Add([PSCustomObject]@{ Id = $id; Inst = $inst; Role = $role })
    }
    foreach ($s in $skipped) { Write-Host $s -ForegroundColor Yellow }
    if ($items.Count -eq 0) { Read-Host "Press Enter to menu..."; return }

    $pick = Select-InstClassTarget -Instances @($items | ForEach-Object { $_.Inst })
    if ($pick.Action -ne 'Selected') { return }
    $target = [string]$pick.Value
    foreach ($x in @($items | Where-Object { [string]$_.Inst.DBInstanceClass -eq $target })) { $skipped.Add("$($x.Id) - already $target"); [void]$items.Remove($x) }

    Show-Header
    Write-Host "CHANGE INSTANCE TYPE -> $target ($($items.Count) instance(s))" -ForegroundColor Magenta
    Write-Host "------------------------------------------"
    foreach ($x in $items) { Write-InstClassPlanLine -Instance $x.Inst -Role $x.Role -Target $target }
    foreach ($s in $skipped) { Write-Host "  Left out: $s" -ForegroundColor DarkYellow }
    if ($items.Count -eq 0) { Write-Host "Nothing to change." -ForegroundColor Yellow; Read-Host "Press Enter to menu..."; return }

    Write-Host ""
    $mw = if ($items.Count -eq 1) { [string]$items[0].Inst.PreferredMaintenanceWindow } else { '' }
    $applyNow = Read-InstOpsYesNo -Prompt "Apply immediately? (y/N) [N = next maintenance window$(if ($mw) { " $mw UTC" } elseif ($items.Count -gt 1) { ' of each instance' })]" -Default $false

    # SSG-MONITORING only matters for a change that runs now, and only on instances that have the tag
    $tagged = @($items | Where-Object { @(@($_.Inst.TagList) | Where-Object { $_ -and $_.Key -eq 'SSG-MONITORING' -and $_.Value }).Count -gt 0 })
    if ($applyNow -and $tagged.Count -gt 0) {
        Write-Host "------------------------------------------"
        Write-Host "REMINDER: Disable monitoring before proceeding!" -ForegroundColor Red -BackgroundColor Yellow
        while ($true) {
            foreach ($x in $tagged) { Write-Host "  $($x.Id): " -NoNewline; Write-InstOpsMonitoringTag -Instance $x.Inst }
            $k = "$(Read-Host "[M] Toggle SSG-MONITORING$(if ($tagged.Count -gt 1) { " on these $($tagged.Count)" }) | [Enter] Continue")".Trim()
            if ($k -notmatch '^(?i)m$') { break }
            foreach ($x in $tagged) {
                Invoke-MonitoringTagToggle -InstanceId $x.Id -InstanceArn $x.Inst.DBInstanceArn -TagList $x.Inst.TagList | Out-Null
                $fresh = Get-CurrentInstanceObject -InstanceId $x.Id -Force
                if ($fresh) { $x.Inst = $fresh }
            }
        }
    }

    Write-Host ""
    Write-Host "Type:      -> $target on $(@($items | ForEach-Object { $_.Id }) -join ', ')" -ForegroundColor Yellow
    Write-Host "Apply:     $(if ($applyNow) { 'IMMEDIATELY (downtime now)' } else { 'next maintenance window' })" -ForegroundColor White
    if (-not (Confirm-CriticalAction -Action 'CHANGE INSTANCE TYPE' -Phrase 'RESIZE' -Resources @($items | ForEach-Object { $_.Id }))) {
        Write-Host "Operation cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $ok = 0
    foreach ($x in $items) {
        try {
            $res = Invoke-AwsJson -Arguments (Get-InstClassModifyArguments -InstanceId $x.Id -TargetClass $target -ApplyNow $applyNow)
            if ($global:DryRun) { Write-Host "[DRY-RUN] $($x.Id): nothing was changed." -ForegroundColor Magenta; continue }
            $ok++
            $db = if ($res) { $res.DBInstance } else { $null }
            $pend = if ($db -and $db.PendingModifiedValues) { [string]$db.PendingModifiedValues.DBInstanceClass } else { '' }
            Write-Host "$($x.Id): request accepted. Status: $(if ($db) { $db.DBInstanceStatus } else { '?' })$(if ($pend) { ", pending type $pend" })" -ForegroundColor Green
        } catch {
            Write-Host "$($x.Id): change failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        }
    }
    Clear-InstanceCache
    if (-not $global:DryRun) {
        if ($items.Count -gt 1) { Write-Host "Accepted: $ok of $($items.Count)" -ForegroundColor $(if ($ok -eq $items.Count) { 'Green' } else { 'Yellow' }) }
        Write-Host "$(if ($applyNow) { "Follow it in 'Monitor Instance State' (modifying -> available)." } else { 'Applied in the next maintenance window.' })" -ForegroundColor DarkGray
    }
    Read-Host "Press Enter to menu..."
}
