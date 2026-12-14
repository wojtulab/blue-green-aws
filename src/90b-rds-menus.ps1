# --- RDS MANAGEMENT SUBMENUS ---
# Top-level RDS Management menu and its 5 domain submenus:
# Blue/Green Deployments, Read Replicas, Instances & Maintenance, Snapshots, and Reports.

function Get-BGDeploymentsMenuEntries {
    return @(
        (New-ShellMenuEntry -Label "Create Blue/Green Deployment" -Command 'New-BGDeployment-Interactive'),
        (New-ShellMenuEntry -Label "BG Deployment (multi OS patching only)" -Command 'New-BGOsPatchBatch-Interactive'),
        (New-ShellMenuEntry -Label "Monitor Deployment Status" -Command 'Monitor-BGStatus-Interactive'),
        (New-ShellMenuEntry -Label "Execute Switchover" -Command 'Invoke-Switchover-Interactive'),
        (New-ShellMenuEntry -Label "Batch Switchover + Stop Old Blue" -Command 'Invoke-BatchSwitchoverStop-Interactive'),
        (New-ShellMenuEntry -Label "Delete Blue/Green Deployment" -Command 'Remove-BGDeployment-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to RDS Menu" -Kind 'Back')
    )
}

function Show-BGDeployments-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
        try { Invoke-PendingUpgradeStopPrompts } catch { Write-RdsIgnored $_ }
        $global:InTopLevelMenu = $true
        try { $r = Invoke-ShellEntryMenu -Title "RDS -> Blue/Green Deployments" -Entries (Get-BGDeploymentsMenuEntries) }
        finally { $global:InTopLevelMenu = $false }
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

function Get-ReadReplicasMenuEntries {
    $rrActionCount = try { Get-BGReadReplicaActionCount -ProfileName $global:AWSProfile } catch { 0 }
    $rrMenuLabel = if ($rrActionCount -gt 0) { "Recreate Saved Read Replica [$rrActionCount]" } else { "Recreate Saved Read Replica" }
    return @(
        (New-ShellMenuEntry -Label $rrMenuLabel -Command 'Invoke-BGReadReplicaRecreate-Interactive'),
        (New-ShellMenuEntry -Label "Create Read Replica" -Command 'New-ReadReplica-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to RDS Menu" -Kind 'Back')
    )
}

function Show-ReadReplicas-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
        $r = Invoke-ShellEntryMenu -Title "RDS -> Read Replicas" -Entries (Get-ReadReplicasMenuEntries)
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

function Get-RDSInstancesMenuEntries {
    return @(
        (New-ShellMenuEntry -Label "Monitor Instance State" -Command 'Monitor-RDS-State'),
        (New-ShellMenuEntry -Label "Start Instance(s)" -Command 'Start-RDS-Interactive'),
        (New-ShellMenuEntry -Label "Stop Instance(s)" -Command 'Stop-RDS-Interactive'),
        (New-ShellMenuEntry -Label "Delete Instance(s)" -Command 'Remove-RDS-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Upgrade Database Engine" -Command 'Upgrade-Database-Interactive'),
        (New-ShellMenuEntry -Label "Change Instance Type" -Command 'Set-RDSInstanceClass-Interactive'),
        (New-ShellMenuEntry -Label "Update OS" -Command 'Update-OperatingSystem'),
        (New-ShellMenuEntry -Label "Apply Pending Maintenance" -Command 'Apply-PendingMaintenance'),
        (New-ShellMenuEntry -Label "Tag Management (SSG-MONITORING)" -Command 'Set-RDSMonitoringTag-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to RDS Menu" -Kind 'Back')
    )
}

function Show-RDSInstances-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
        $r = Invoke-ShellEntryMenu -Title "RDS -> Instances & Maintenance" -Entries (Get-RDSInstancesMenuEntries)
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

function Get-RDSSnapshotsMenuEntries {
    return @(
        (New-ShellMenuEntry -Label "Create Snapshot(s)" -Command 'New-MultipleRDSSnapshots-Interactive'),
        (New-ShellMenuEntry -Label "Active Snapshots Progress" -Command 'Monitor-Snapshot-Progress'),
        (New-ShellMenuEntry -Label "Delete Snapshots" -Command 'Remove-RDSSnapshot-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Copy Snapshot (another region)" -Command 'Invoke-RdsSnapCopy-Interactive'),
        (New-ShellMenuEntry -Label "Share Snapshot (other AWS accounts)" -Command 'Invoke-RdsSnapShare-Interactive'),
        (New-ShellMenuEntry -Label "Retention Cleanup (older than N days)" -Command 'Invoke-RdsSnapRetention-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to RDS Menu" -Kind 'Back')
    )
}

function Show-RDSSnapshots-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $r = Invoke-ShellEntryMenu -Title "RDS -> Snapshots" -Entries (Get-RDSSnapshotsMenuEntries)
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

function Get-RDSReportsMenuEntries {
    return @(
        (New-ShellMenuEntry -Label "Instance Reports (single instance)" -Command 'Show-InstanceReports-Menu'),
        (New-ShellMenuEntry -Label "Other Reports (account / fleet)" -Command 'Show-OtherReports-Menu'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to RDS Menu" -Kind 'Back')
    )
}

function Show-RDSReports-Menu {
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $r = Invoke-ShellEntryMenu -Title "RDS -> Reports" -Entries (Get-RDSReportsMenuEntries)
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}

function Get-RdsMenuEntries {
    $rrActionCount = try { Get-BGReadReplicaActionCount -ProfileName $global:AWSProfile } catch { 0 }
    $rrMenuLabel = if ($rrActionCount -gt 0) { "Read Replicas [$rrActionCount] >" } else { "Read Replicas >" }
    return @(
        (New-ShellMenuEntry -Label "Blue/Green Deployments >" -Command 'Show-BGDeployments-Menu'),
        (New-ShellMenuEntry -Label $rrMenuLabel -Command 'Show-ReadReplicas-Menu'),
        (New-ShellMenuEntry -Label "Instances & Maintenance >" -Command 'Show-RDSInstances-Menu'),
        (New-ShellMenuEntry -Label "Snapshots >" -Command 'Show-RDSSnapshots-Menu'),
        (New-ShellMenuEntry -Label "Reports >" -Command 'Show-RDSReports-Menu'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Run Custom AWS Command" -Command 'Invoke-CustomAwsCommand-Interactive'),
        (New-ShellMenuSeparator),
        (New-ShellMenuEntry -Label "Back to Main Menu" -Kind 'Back')
    )
}

function Show-RDS-Menu {
    try { Start-InstanceCacheWarmJob } catch { Write-RdsIgnored $_ }
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
        try { Invoke-PendingUpgradeStopPrompts } catch { Write-RdsIgnored $_ }

        $global:InTopLevelMenu = $true
        try { $r = Invoke-ShellEntryMenu -Title "RDS Management" -Entries (Get-RdsMenuEntries) }
        finally { $global:InTopLevelMenu = $false }
        if ($global:RestartSessionSelection -or $r -in @('Restart', 'Back', 'Quit')) { return }
    }
}
