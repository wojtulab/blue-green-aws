

function Get-RdsCommandRisk {
    # R4 / OPS-7: what a change command does to the data and how to undo it, keyed by the operation (the token after the service).
    param([string[]]$Arguments)
    $tokens = @($Arguments | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
    $verb = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }
    $irreversible = $false
    $rollback = 'no automatic undo - check the state in AWS before repeating'
    switch ($verb) {
        'create-blue-green-deployment' { $rollback = 'delete-blue-green-deployment with --delete-target removes the green again (nothing is copied back)' }
        'switchover-blue-green-deployment' { $irreversible = $true; $rollback = 'no switch-back in Blue/Green: the old Blue (tagged bg-old-blue) is the fast way back until it is deleted; after that restore from snapshot or backup' }
        'delete-blue-green-deployment' { $irreversible = $true; $rollback = 'the deployment resource is not restored - create it again (the databases stay)' }
        'delete-db-instance' { $irreversible = $true; $rollback = 'restore from the final snapshot, or point-in-time from the automated backups KEPT by --no-delete-automated-backups (until retention ends)' }
        'delete-db-cluster' { $irreversible = $true; $rollback = 'restore from the final snapshot, or point-in-time from the automated backups KEPT by --no-delete-automated-backups (until retention ends)' }
        'delete-db-snapshot' { $irreversible = $true; $rollback = 'the snapshot is gone - restore is not possible' }
        'delete-db-cluster-snapshot' { $irreversible = $true; $rollback = 'the snapshot is gone - restore is not possible' }
        { $_ -in @('modify-db-instance', 'modify-db-cluster') } {
            $irreversible = (@($tokens) -contains '--engine-version')
            $rollback = if ($irreversible) { 'an engine version change cannot be reversed - restore from a snapshot taken before the change' } else { 'reverse the setting with the same command and the previous value' }
        }
        'apply-pending-maintenance-action' { $irreversible = $true; $rollback = 'maintenance cannot be rolled back - restore from a snapshot taken before it' }
        'stop-db-instance' { $rollback = 'start-db-instance (AWS starts it again after 7 days by itself)' }
        'stop-db-cluster' { $rollback = 'start-db-cluster (AWS starts it again after 7 days by itself)' }
        'start-db-instance' { $rollback = 'stop-db-instance' }
        'start-db-cluster' { $rollback = 'stop-db-cluster' }
        'create-db-snapshot' { $rollback = 'delete-db-snapshot (cost stops then)' }
        'create-db-cluster-snapshot' { $rollback = 'delete-db-cluster-snapshot (cost stops then)' }
        'add-tags-to-resource' { $rollback = 'remove-tags-from-resource' }
    }
    return [PSCustomObject]@{ Verb = $verb; Irreversible = [bool]$irreversible; Rollback = $rollback }
}

function Reset-RdsRunbook {
    # Starts a new runbook (a dry run or the planning of one operation).
    $global:RdsRunbookSteps = New-Object System.Collections.Generic.List[object]
}

function Add-RdsRunbookStep {
    # Called by the AWS wrapper for every mutating call that dry-run does not execute (R4).
    param([string[]]$Arguments)
    if ($null -eq $global:RdsRunbookSteps) { Reset-RdsRunbook }
    $risk = Get-RdsCommandRisk -Arguments $Arguments
    $global:RdsRunbookSteps.Add([PSCustomObject]@{
        Order = $global:RdsRunbookSteps.Count + 1
        Command = (Format-AwsCommand -Arguments $Arguments)
        Verb = $risk.Verb
        Irreversible = $risk.Irreversible
        Rollback = $risk.Rollback
    })
}

function Show-RdsPlannedCommand {
    # OPS-7 / R4: the exact command(s) of an operation, printed before its confirmation, with the undo line.
    param([string[]]$Arguments, [string]$Label = 'Command')
    $risk = Get-RdsCommandRisk -Arguments $Arguments
    Write-Host "  $($Label): $(Format-AwsCommand -Arguments $Arguments)" -ForegroundColor White
    $warn = if ($risk.Irreversible) { 'IRREVERSIBLE' } else { 'reversible' }
    Write-Host "  Effect: $warn. Undo: $($risk.Rollback)" -ForegroundColor $(if ($risk.Irreversible) { 'Red' } else { 'Gray' })
}
