# --- RDS SNAPSHOTS: create (single / multiple), delete, progress monitor ---
# Shared helpers used here and by the Snapshot Tools (16-Snapshots-Tools.ps1) carry the 'RdsSnap' prefix.

# --- SNAPSHOT NAMES ---
# RDS rules for DB snapshot / DB cluster snapshot identifiers: 1-255 characters, first character a
# letter, only ASCII letters, digits and hyphens, no two consecutive hyphens, no trailing hyphen.

function Get-RdsSnapNameError {
    <#
    .DESCRIPTION
    Returns '' when -Name is a valid snapshot identifier, otherwise the reason (English text).
    #>
    param([AllowNull()][AllowEmptyString()][string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return 'The name is empty.' }
    if ($Name.Length -gt 255) { return "The name is too long ($($Name.Length) characters, max 255)." }
    if ($Name -cnotmatch '^[A-Za-z]') { return 'The name must start with a letter.' }
    if ($Name -cnotmatch '^[A-Za-z0-9-]+$') { return 'Only letters (A-Z, a-z), digits and hyphens are allowed.' }
    if ($Name.Contains('--')) { return 'Two consecutive hyphens are not allowed.' }
    if ($Name.EndsWith('-')) { return 'The name must not end with a hyphen.' }
    return ''
}

function Test-RdsSnapName {
    param([AllowNull()][AllowEmptyString()][string]$Name)
    return ((Get-RdsSnapNameError -Name $Name) -eq '')
}

function ConvertTo-RdsSnapNameSuffix {
    <#
    .DESCRIPTION
    Sanitises a user-supplied suffix (ticket number...) for use in a snapshot name:
    every character other than A-Z, a-z, 0-9 becomes '-', runs of hyphens collapse, edges are trimmed.
    'CHG_123' -> 'CHG-123', ' INC 42/a ' -> 'INC-42-a'.
    #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $s = $Text.Trim() -creplace '[^A-Za-z0-9-]', '-'
    $s = $s -replace '-{2,}', '-'
    return $s.Trim('-')
}

function New-RdsSnapName {
    <#
    .DESCRIPTION
    Joins name parts with '-' and returns a VALID snapshot identifier: hyphen runs collapsed, edges
    trimmed, 'snap-' prepended when it would not start with a letter, cut to 255 characters.
    Empty parts are skipped.
    #>
    param([string[]]$Parts)
    $clean = @($Parts | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ConvertTo-RdsSnapNameSuffix -Text $_ } | Where-Object { $_ })
    $s = ($clean -join '-') -replace '-{2,}', '-'
    $s = $s.Trim('-')
    if ($s -cnotmatch '^[A-Za-z]') { $s = ('snap-' + $s).Trim('-') }
    if ($s.Length -gt 255) { $s = $s.Substring(0, 255).TrimEnd('-') }
    return $s
}

function Get-RdsSnapNameVariant {
    <#
    .DESCRIPTION
    A different, valid name derived from -Name for a new attempt ('x' -> 'x-r2', 'x-r2' -> 'x-r3').
    #>
    param([string]$Name, [int]$Attempt = 2)
    $base = $Name -replace '-r\d+$', ''
    $tag = "r$Attempt"
    if ($base.Length + $tag.Length + 1 -gt 255) { $base = $base.Substring(0, 255 - $tag.Length - 1) }
    return New-RdsSnapName -Parts @($base, $tag)
}

function Read-RdsSnapName {
    <#
    .DESCRIPTION
    Prompts for a snapshot name until a valid one is given. ENTER takes -Default, 'cancel' returns $null.
    Invalid input shows the reason and asks again (never drops the user back to the menu).
    #>
    param([string]$Default, [string]$Prompt = 'Enter snapshot name')
    for ($i = 0; $i -lt 10; $i++) {
        $p = if ($Default) { "$Prompt [ENTER = $Default, 'cancel' = back]" } else { "$Prompt ('cancel' or ENTER = back)" }
        $in = "$(Read-Host $p)".Trim()
        if ($in -ieq 'cancel') { return $null }
        if (-not $in -and -not $Default) { return $null }
        $name = if ($in) { $in } else { $Default }
        $err = Get-RdsSnapNameError -Name $name
        if (-not $err) { return $name }
        Write-Host "Invalid snapshot name '$name': $err" -ForegroundColor Red
        Write-Host "Rules: 1-255 characters, starts with a letter, letters/digits/hyphens only, no '--', no trailing hyphen." -ForegroundColor DarkGray
        if (-not $in) { $Default = '' }   # an invalid default is not offered again
    }
    Write-Host "Too many invalid attempts - cancelled." -ForegroundColor Yellow
    return $null
}

function Read-RdsSnapSuffix {
    <#
    .DESCRIPTION
    Asks for an optional suffix (ticket number) and returns it sanitised (see ConvertTo-RdsSnapNameSuffix).
    #>
    param([string]$Prompt = 'Ticket number/suffix for the snapshot name? (Leave blank for none)')
    $raw = "$(Read-Host $Prompt)".Trim()
    if (-not $raw) { return '' }
    $s = ConvertTo-RdsSnapNameSuffix -Text $raw
    if (-not $s) {
        Write-Host "Suffix '$raw' contains no usable characters - ignored." -ForegroundColor Yellow
    } elseif ($s -cne $raw) {
        Write-Host "Suffix adjusted to '$s' (snapshot names allow only letters, digits and single hyphens)." -ForegroundColor Yellow
    }
    return $s
}

# --- COMMON DATA HELPERS ---

function ConvertTo-RdsSnapUtcDate {
    <#
    .DESCRIPTION
    Snapshot timestamps are strings on PowerShell 5.1 (ConvertFrom-Json) and DateTime on 7.
    Returns a UTC DateTime or $null.
    #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc)
    }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    $s = "$Value".Trim()
    if (-not $s) { return $null }
    $dto = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([DateTimeOffset]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dto)) { return $dto.UtcDateTime }
    return $null
}

function Get-RdsSnapErrorDetail {
    <#
    .DESCRIPTION
    Code / Kind / Message of a failed AWS call (ErrorRecord from Invoke-AWS-WithRetry).
    #>
    param($ErrorObject)
    $ex = if ($ErrorObject -is [System.Management.Automation.ErrorRecord]) { $ErrorObject.Exception } else { $ErrorObject }
    $msg = if ($ex -and $ex.Message) { [string]$ex.Message } else { "$ErrorObject" }
    $code = ''
    if ($ex -and $ex.Data -and $ex.Data.Contains('AwsErrorCode') -and $ex.Data['AwsErrorCode']) { $code = [string]$ex.Data['AwsErrorCode'] }
    if (-not $code) { $code = [string](Get-AwsErrorInfo -Text $msg).Code }
    return [PSCustomObject]@{ Code = $code; Kind = (Get-AwsErrorKind $ErrorObject); Message = $msg }
}

function Test-RdsSnapQuotaError {
    param([string]$Text)
    return ($Text -match '(?i)SnapshotQuotaExceeded|snapshot quota|maximum number of .{0,40}snapshots')
}

function Test-RdsSnapNameConflict {
    <#
    .DESCRIPTION
    $true when a create call failed because of the NAME (already exists / invalid identifier), so
    retrying with the same name is pointless and a new name must be asked for.
    #>
    param($Result)
    if ("$($Result.Code)" -match '(?i)AlreadyExists') { return $true }
    if ("$($Result.Msg)" -match '(?i)already exists') { return $true }
    if ($Result.Kind -eq 'Validation' -and "$($Result.Code)" -ne 'NoProfile') { return $true }
    return $false
}

function ConvertTo-RdsSnapRecord {
    <#
    .DESCRIPTION
    Normalises a raw DBSnapshot / DBClusterSnapshot object. -InstanceIds / -ClusterIds are HashSets of
    existing sources ($null = unknown, then IsOrphan is $null).
    #>
    param($Raw, [ValidateSet('instance', 'cluster')][string]$Kind, $InstanceIds = $null, $ClusterIds = $null, [datetime]$NowUtc = [datetime]::UtcNow)
    if ($Kind -eq 'cluster') {
        $id = [string]$Raw.DBClusterSnapshotIdentifier; $src = [string]$Raw.DBClusterIdentifier; $arn = [string]$Raw.DBClusterSnapshotArn
        $set = $ClusterIds
    } else {
        $id = [string]$Raw.DBSnapshotIdentifier; $src = [string]$Raw.DBInstanceIdentifier; $arn = [string]$Raw.DBSnapshotArn
        $set = $InstanceIds
    }
    $created = ConvertTo-RdsSnapUtcDate $Raw.SnapshotCreateTime
    $ageExact = $null; $ageDays = $null
    if ($null -ne $created) {
        $ageExact = ($NowUtc - $created).TotalDays
        $ageDays = [int][math]::Floor([math]::Max(0, $ageExact))
    }
    $isOrphan = $null
    if ($null -ne $set -and $src) { $isOrphan = -not $set.Contains($src) }
    $size = $null
    if ($null -ne $Raw.AllocatedStorage -and "$($Raw.AllocatedStorage)" -ne '') { $size = [int]$Raw.AllocatedStorage }
    $rec = [PSCustomObject]@{
        Id                   = $id
        Kind                 = $Kind
        SourceId             = $src
        Engine               = [string]$Raw.Engine
        EngineVersion        = [string]$Raw.EngineVersion
        Status               = [string]$Raw.Status
        PercentProgress      = $Raw.PercentProgress
        SnapshotType         = [string]$Raw.SnapshotType
        CreateTimeUtc        = $created
        AgeDaysExact         = $ageExact
        AgeDays              = $ageDays
        SizeGB               = $size
        Encrypted            = [bool]$Raw.StorageEncrypted
        KmsKeyId             = [string]$Raw.KmsKeyId
        Arn                  = $arn
        Tags                 = @($Raw.TagList | Where-Object { $null -ne $_ })
        IsOrphan             = $isOrphan
        # compatibility with the old record shape
        DBSnapshotIdentifier = $id
        SourceIdentifier     = $src
        SnapshotKind         = $Kind
        AllocatedStorage     = $size
        SnapshotCreateTime   = $Raw.SnapshotCreateTime
        Label                = ''
        Color                = 'Gray'
    }
    $rec.Label = Format-RdsSnapLabel -Snapshot $rec
    $rec.Color = if ($rec.IsOrphan -eq $true) { 'DarkYellow' } elseif ($rec.Status -ne 'available') { 'DarkGray' } else { 'Gray' }
    return $rec
}

function Format-RdsSnapLabel {
    param($Snapshot)
    $type = if ($Snapshot.Kind -eq 'cluster') { '[AURORA]' } else { '[RDS]   ' }
    $age = if ($null -ne $Snapshot.AgeDays) { "$($Snapshot.AgeDays)d" } else { '-' }
    $size = if ($null -ne $Snapshot.SizeGB) { "$($Snapshot.SizeGB) GB" } else { '- GB' }
    $src = if ($Snapshot.SourceId) { $Snapshot.SourceId } else { '?' }
    $flag = if ($Snapshot.IsOrphan -eq $true) { ' [ORPHAN]' } else { '' }
    return ("{0} {1,-45} src: {2,-28} age: {3,5} {4,9}  {5}{6}" -f $type, $Snapshot.Id, $src, $age, $size, $Snapshot.Status, $flag)
}

function Get-RdsSnapInventory {
    <#
    .DESCRIPTION
    All MANUAL instance + Aurora cluster snapshots of the current profile/region as normalised records
    (ConvertTo-RdsSnapRecord), newest first. Unless -SkipOrphanCheck, the existing instances/clusters are
    read too and every record gets IsOrphan ($true = source DB no longer exists; $null = unknown).
    Returns @{ Snapshots; OrphanCheck (bool); Warnings }. Throws when the instance snapshots cannot be read.
    #>
    param([switch]$SkipOrphanCheck)
    $warnings = New-Object System.Collections.Generic.List[string]
    $instData = Invoke-AwsJson -Arguments @("rds", "describe-db-snapshots", "--snapshot-type", "manual", "--profile", $global:AWSProfile)
    $instRaw = @()
    if ($instData -and $instData.DBSnapshots) { $instRaw = @($instData.DBSnapshots) }
    $clusRaw = @()
    try {
        $clusData = Invoke-AwsJson -Arguments @("rds", "describe-db-cluster-snapshots", "--snapshot-type", "manual", "--profile", $global:AWSProfile)
        if ($clusData -and $clusData.DBClusterSnapshots) { $clusRaw = @($clusData.DBClusterSnapshots) }
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        $warnings.Add("Aurora cluster snapshots could not be read ($($d.Kind)): $($d.Message)")
    }

    $instIds = $null; $clusIds = $null; $orphanCheck = $false
    if (-not $SkipOrphanCheck) {
        try {
            $ii = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($x in @(Invoke-AwsJson -Arguments @("rds", "describe-db-instances", "--query", "DBInstances[].DBInstanceIdentifier", "--profile", $global:AWSProfile))) {
                if ($x) { [void]$ii.Add([string]$x) }
            }
            $cc = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($x in @(Invoke-AwsJson -Arguments @("rds", "describe-db-clusters", "--query", "DBClusters[].DBClusterIdentifier", "--profile", $global:AWSProfile))) {
                if ($x) { [void]$cc.Add([string]$x) }
            }
            $instIds = $ii; $clusIds = $cc; $orphanCheck = $true
        } catch {
            $d = Get-RdsSnapErrorDetail $_
            $warnings.Add("Orphan check unavailable - existing instances/clusters could not be read ($($d.Kind)).")
        }
    }

    $now = [datetime]::UtcNow
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($s in $instRaw) { if ($s) { $list.Add((ConvertTo-RdsSnapRecord -Raw $s -Kind 'instance' -InstanceIds $instIds -ClusterIds $clusIds -NowUtc $now)) } }
    foreach ($s in $clusRaw) { if ($s) { $list.Add((ConvertTo-RdsSnapRecord -Raw $s -Kind 'cluster' -InstanceIds $instIds -ClusterIds $clusIds -NowUtc $now)) } }
    $sorted = @($list | Sort-Object -Property @{ Expression = { if ($null -ne $_.CreateTimeUtc) { $_.CreateTimeUtc } else { [datetime]::MaxValue } } } -Descending)
    return [PSCustomObject]@{ Snapshots = $sorted; OrphanCheck = $orphanCheck; Warnings = $warnings.ToArray() }
}

function Resolve-RdsSnapMenuResult {
    <#
    .DESCRIPTION
    Resolve-MenuResult that also accepts a multi-select result unrolled to a single scalar index
    (a one-element array can unroll on its way through the pipeline).
    #>
    param($Result, [int]$Count, [int]$ExcludeLast = 0, [switch]$MultiSelect)
    if ($MultiSelect -and ($Result -is [int] -or $Result -is [long]) -and $Result -ge 0) { $Result = [object[]]@([int]$Result) }
    return Resolve-MenuResult -Result $Result -Count $Count -ExcludeLast $ExcludeLast -MultiSelect:$MultiSelect
}

# --- CREATE: tasks, execution (sequential / parallel), quota ---

function New-RdsSnapCreateTaskList {
    <#
    .DESCRIPTION
    One task per snapshot TARGET: Aurora instances snapshot their cluster (once per cluster), other
    instances themselves. Names: <Prefix>-<target id>[-<Suffix>] (valid, see New-RdsSnapName).
    Returns @{ Tasks; Skipped (labels of instances sharing an already listed cluster) }.
    #>
    param([object[]]$Instances, [string]$Prefix, [string]$Suffix)
    $tasks = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[string]
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($inst in @($Instances)) {
        if (-not $inst) { continue }
        $t = Resolve-SnapshotTarget -Instance $inst
        if (-not $seen.Add([string]$t.TargetId)) {
            if ($t.IsAurora) { $skipped.Add("$($inst.DBInstanceIdentifier) (same cluster: $($t.TargetId))") }
            continue
        }
        $tasks.Add([PSCustomObject]@{
            Identifier        = [string]$inst.DBInstanceIdentifier
            TargetId          = [string]$t.TargetId
            ClusterIdentifier = $(if ($t.IsAurora) { [string]$t.TargetId } else { $null })
            IsAurora          = [bool]$t.IsAurora
            SnapName          = (New-RdsSnapName -Parts @($Prefix, $t.TargetId, $Suffix))
        })
    }
    return [PSCustomObject]@{ Tasks = $tasks.ToArray(); Skipped = $skipped.ToArray() }
}

function Get-RdsSnapCreateArguments {
    param([Parameter(Mandatory = $true)]$Task)
    $target = if ($Task.TargetId) { $Task.TargetId } elseif ($Task.IsAurora) { $Task.ClusterIdentifier } else { $Task.Identifier }
    if ($Task.IsAurora) {
        return [string[]]@("rds", "create-db-cluster-snapshot", "--db-cluster-identifier", $target, "--db-cluster-snapshot-identifier", $Task.SnapName, "--profile", $global:AWSProfile)
    }
    return [string[]]@("rds", "create-db-snapshot", "--db-instance-identifier", $target, "--db-snapshot-identifier", $Task.SnapName, "--profile", $global:AWSProfile)
}

function New-RdsSnapTaskResult {
    param($Task, [string]$Status, [string]$Msg, [string]$Code = '', [string]$Kind = '')
    return [PSCustomObject]@{
        Id       = $Task.Identifier
        TargetId = $Task.TargetId
        SnapName = $Task.SnapName
        IsAurora = [bool]$Task.IsAurora
        Status   = $Status      # OK | ERROR | DRY-RUN
        Msg      = $Msg
        Code     = $Code
        Kind     = $Kind
        Task     = $Task
    }
}

function Invoke-RdsSnapCreateTask {
    <#
    .DESCRIPTION
    Creates ONE snapshot through Invoke-AWS-WithRetry (exit code checked, stderr separated, retries,
    SSO login, audit, dry-run). Returns a result object (Status OK / ERROR / DRY-RUN).
    #>
    param([Parameter(Mandatory = $true)]$Task)
    $a = Get-RdsSnapCreateArguments -Task $Task
    try {
        Invoke-AWS-WithRetry -Arguments $a | Out-Null
        if ($global:DryRun) { return New-RdsSnapTaskResult -Task $Task -Status 'DRY-RUN' -Msg 'Command printed (dry-run), nothing created' }
        return New-RdsSnapTaskResult -Task $Task -Status 'OK' -Msg "Snapshot '$($Task.SnapName)' initiated"
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        return New-RdsSnapTaskResult -Task $Task -Status 'ERROR' -Msg $d.Message -Code $d.Code -Kind $d.Kind
    }
}

function Invoke-RdsSnapCreateTasksParallel {
    <#
    .DESCRIPTION
    PowerShell 7, more than one task, not dry-run, not PROD, not read-only: the create calls run in
    parallel runspaces (Invoke-ParallelAws, raw aws). The parent session does everything that needs
    state: the guard (Test-AwsMutationGate, W-1), STARTED and final audit entries with one id (R5),
    AWS_MAX_ATTEMPTS=1 for the fan-out (PS-15), and one more try through Invoke-AWS-WithRetry for
    temporary errors (throttling, expired SSO, network). Everything else runs one by one through the wrapper.
    #>
    param([object[]]$Tasks, [int]$ThrottleLimit = 10)
    $jobs = New-Object System.Collections.Generic.List[object]
    $i = 0
    foreach ($t in @($Tasks)) {
        if (-not $t) { continue }
        $jobs.Add([PSCustomObject]@{ Index = $i; Task = $t; Args = [string[]]@((Get-RdsSnapCreateArguments -Task $t) + '--no-cli-pager') })
        $i++
    }
    if ($jobs.Count -eq 0) { return @() }
    if (-not $global:AWSProfile) {
        return @($jobs | ForEach-Object { New-RdsSnapTaskResult -Task $_.Task -Status 'ERROR' -Msg 'No AWS profile selected' -Code 'NoProfile' -Kind 'Validation' })
    }
    $profileClass = Get-ProfileEnvironmentClass -ProfileName $global:AWSProfile
    if ($global:DryRun -or $PSVersionTable.PSVersion.Major -lt 7 -or $profileClass -eq 'PROD' -or (Test-ReadOnlyProfile)) {
        return @(Invoke-RdsSnapCreateTasks -Tasks $Tasks -Sequential)
    }
    try {
        Test-AwsMutationGate -Arguments $jobs[0].Args
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        return @($jobs | ForEach-Object { New-RdsSnapTaskResult -Task $_.Task -Status 'ERROR' -Msg $d.Message -Code $d.Code -Kind $d.Kind })
    }

    $auditIds = @{}
    foreach ($j in $jobs) {
        $auditIds[$j.Index] = New-AuditId
        Write-AuditLog -Arguments $j.Args -Result 'STARTED' -Id $auditIds[$j.Index] -AwsProfile (Get-AwsCallProfile -Arguments $j.Args)
    }
    $raw = @()
    $savedMaxAttempts = $env:AWS_MAX_ATTEMPTS
    try {
        $env:AWS_MAX_ATTEMPTS = '1'
        $raw = @(Invoke-ParallelAws -Jobs $jobs -ThrottleLimit $ThrottleLimit)
    } catch {
        $d = Get-RdsSnapErrorDetail $_
        Write-Host "Parallel execution error: $($d.Message)" -ForegroundColor Red
        $raw = @()
    } finally {
        $env:AWS_MAX_ATTEMPTS = $savedMaxAttempts
    }

    $byIndex = @{}
    foreach ($r in $raw) { if ($r) { $byIndex[[int]$r.Index] = $r } }
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($j in $jobs) {
        $jobProfile = Get-AwsCallProfile -Arguments $j.Args
        $r = $byIndex[[int]$j.Index]
        if (-not $r) {
            Write-AuditLog -Arguments $j.Args -Result 'ERROR' -Message 'no result from the parallel worker' -Id $auditIds[$j.Index] -AwsProfile $jobProfile
            $results.Add((New-RdsSnapTaskResult -Task $j.Task -Status 'ERROR' -Msg 'No result from the parallel worker (not executed?)'))
            continue
        }
        if ([int]$r.Exit -eq 0) {
            Write-AuditLog -Arguments $j.Args -Result 'OK' -Id $auditIds[$j.Index] -AwsProfile $jobProfile
            $results.Add((New-RdsSnapTaskResult -Task $j.Task -Status 'OK' -Msg "Snapshot '$($j.Task.SnapName)' initiated"))
            continue
        }
        $errText = "$($r.Err)".Trim()
        if (-not $errText) { $errText = "$($r.Out)".Trim() }
        if (-not $errText) { $errText = "AWS CLI exited with code $($r.Exit)" }
        $info = Get-AwsErrorInfo -Text $errText
        Write-AuditLog -Arguments $j.Args -Result 'ERROR' -Message $errText -Id $auditIds[$j.Index] -AwsProfile $jobProfile
        if ($info.Kind -in @('Auth', 'Throttling', 'Network')) {
            # W-1: temporary error - one more try through the wrapper (its own retries, SSO offer, own audit entries)
            $results.Add((Invoke-RdsSnapCreateTask -Task $j.Task))
        } else {
            $results.Add((New-RdsSnapTaskResult -Task $j.Task -Status 'ERROR' -Msg $errText -Code ([string]$info.Code) -Kind $info.Kind))
        }
    }
    return $results.ToArray()
}

function Invoke-RdsSnapCreateTasks {
    <#
    .DESCRIPTION
    Runs snapshot create tasks: in parallel on PowerShell 7 (more than one task), otherwise - or with
    -Sequential - one by one through Invoke-AWS-WithRetry. Returns the result objects.
    #>
    param([object[]]$Tasks, [switch]$Sequential)
    $list = @($Tasks | Where-Object { $_ })
    if (-not $Sequential -and $list.Count -gt 1 -and $PSVersionTable.PSVersion.Major -ge 7) {
        return @(Invoke-RdsSnapCreateTasksParallel -Tasks $list)
    }
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($t in $list) {
        $r = Invoke-RdsSnapCreateTask -Task $t
        $results.Add($r)
        switch ($r.Status) {
            'OK'      { Write-Host "Snapshot initiated: $($t.TargetId) -> $($t.SnapName)" -ForegroundColor Green }
            'DRY-RUN' { Write-Host "[DRY-RUN] $($t.TargetId) -> $($t.SnapName)" -ForegroundColor Magenta }
            default   { Write-Host "Failed ($($t.TargetId)): $($r.Msg)" -ForegroundColor Red }
        }
    }
    return $results.ToArray()
}

function Get-RdsSnapQuotaSlots {
    <#
    .DESCRIPTION
    Instance and Aurora cluster snapshots count against SEPARATE RDS quotas.
    #>
    param([object[]]$Tasks)
    $all = @($Tasks | Where-Object { $_ })
    $clus = @($all | Where-Object { $_.IsAurora }).Count
    return [PSCustomObject]@{ InstanceSlots = ($all.Count - $clus); ClusterSlots = $clus }
}

function Show-RdsSnapQuotaHelp {
    <#
    .DESCRIPTION
    When failed results look like quota errors, explains WHICH quota (instance or cluster) is exhausted
    with the current usage. Returns $true when a quota problem was shown.
    #>
    param([object[]]$Failed)
    $instQ = @($Failed | Where-Object { $_ -and -not $_.IsAurora -and (Test-RdsSnapQuotaError -Text $_.Msg) }).Count
    $clusQ = @($Failed | Where-Object { $_ -and $_.IsAurora -and (Test-RdsSnapQuotaError -Text $_.Msg) }).Count
    if (($instQ + $clusQ) -eq 0) { return $false }
    Write-Host ""
    Write-Host "QUOTA LIMIT EXCEEDED" -ForegroundColor Red -BackgroundColor Yellow
    $u = Get-ManualSnapshotUsage
    if ($instQ -gt 0) {
        $usage = if ($u) { "$($u.InstanceCount)/$($u.InstanceQuota) used" } else { 'current usage unknown' }
        Write-Host "  Manual DB INSTANCE snapshots quota (per account/region): $usage - $instQ snapshot(s) failed." -ForegroundColor Yellow
    }
    if ($clusQ -gt 0) {
        $usage = if ($u) { "$($u.ClusterCount)/$($u.ClusterQuota) used" } else { 'current usage unknown' }
        Write-Host "  Manual DB CLUSTER (Aurora) snapshots quota (per account/region): $usage - $clusQ snapshot(s) failed." -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "RECOMMENDED ACTION:" -ForegroundColor Cyan
    Write-Host "  1. Delete old/unnecessary manual snapshots (Delete Snapshots or Snapshot Tools -> Retention cleanup)" -ForegroundColor White
    Write-Host "  2. Or request a quota increase in Service Quotas (Amazon RDS)" -ForegroundColor White
    Write-Host "  3. Retry the failed snapshots" -ForegroundColor White
    return $true
}

function Show-RdsSnapCreateSummary {
    param([object[]]$Results)
    Write-Host "`nEXECUTION SUMMARY" -ForegroundColor Magenta
    Write-Host "------------------------------------------------------------"
    foreach ($r in @($Results)) {
        if (-not $r) { continue }
        switch ($r.Status) {
            'OK'      { Write-Host "  [OK]      $($r.TargetId): $($r.Msg)" -ForegroundColor Green }
            'DRY-RUN' { Write-Host "  [DRY-RUN] $($r.TargetId): $($r.SnapName)" -ForegroundColor Magenta }
            default   { Write-Host "  [FAIL]    $($r.TargetId) ($($r.SnapName)): $($r.Msg)" -ForegroundColor Red }
        }
    }
    Write-Host "------------------------------------------------------------"
    $ok = @($Results | Where-Object { $_ -and $_.Status -eq 'OK' }).Count
    $dry = @($Results | Where-Object { $_ -and $_.Status -eq 'DRY-RUN' }).Count
    $bad = @($Results | Where-Object { $_ -and $_.Status -eq 'ERROR' }).Count
    $color = if ($bad -gt 0) { 'Yellow' } else { 'Green' }
    $text = "Results: $ok succeeded, $bad failed"
    if ($dry -gt 0) { $text += ", $dry dry-run" }
    Write-Host $text -ForegroundColor $color
}

# --- CREATE: interactive ---

function New-RDSSnapshot-Interactive {
    if (!$global:SelectedInstance) {
        Write-Log "No active instance selected. Please select an instance first." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }
    if (-not (Assert-WritableProfile 'Create snapshot')) { Read-Host 'Press Enter to menu...'; return }

    $selectedID = [string]$global:SelectedInstance.DBInstanceIdentifier
    # $global:SelectedInstance is a copy taken at selection time - use fresh data
    $inst = Get-CurrentInstanceObject -InstanceId $selectedID -Force
    if (-not $inst) {
        Write-Host "Instance '$selectedID' was not found in the current profile/region (deleted, or the instance list could not be read)." -ForegroundColor Red
        Read-Host "Press Enter to menu..."
        return
    }
    $target = Resolve-SnapshotTarget -Instance $inst
    if ($inst.DBInstanceStatus -and $inst.DBInstanceStatus -ne 'available') {
        Write-Host "WARNING: instance status is '$($inst.DBInstanceStatus)' - AWS may reject the snapshot." -ForegroundColor Yellow
    }

    $quotaOk = if ($target.IsAurora) { Confirm-SnapshotQuota -ClusterSlots 1 } else { Confirm-SnapshotQuota -InstanceSlots 1 }
    if (-not $quotaOk) { return }

    Write-Host "Creating snapshot for active instance: $selectedID" -ForegroundColor Green
    Write-Host "(Target: $($target.Label))" -ForegroundColor DarkGray

    $usrSuffix = Read-RdsSnapSuffix -Prompt "Do you want to add a ticket number/suffix to the snapshot name? (Leave blank for default)"
    $defaultSnapName = New-RdsSnapName -Parts @("$selectedID-pre-bg-$(Get-TimeStamp)", $usrSuffix)

    Write-Host "`nDefault Snapshot Name: $defaultSnapName" -ForegroundColor Gray
    $snapName = Read-RdsSnapName -Default $defaultSnapName -Prompt "Enter snapshot name"
    if (-not $snapName) { Write-Host "Cancelled." -ForegroundColor Yellow; return }

    $task = [PSCustomObject]@{
        Identifier        = $selectedID
        TargetId          = [string]$target.TargetId
        ClusterIdentifier = $(if ($target.IsAurora) { [string]$target.TargetId } else { $null })
        IsAurora          = [bool]$target.IsAurora
        SnapName          = $snapName
    }

    $attempt = 0
    while ($true) {
        $attempt++
        Write-Log "`nCreating snapshot '$($task.SnapName)'..." -ForegroundColor Green
        $res = Invoke-RdsSnapCreateTask -Task $task
        if ($res.Status -eq 'DRY-RUN') {
            Write-Host "DRY-RUN: the command was printed and audited, no snapshot was created." -ForegroundColor Magenta
            Read-Host "Press Enter to menu..."
            return
        }
        if ($res.Status -eq 'OK') {
            Write-Log "Success! Snapshot creation of '$($task.SnapName)' initiated in background." -ForegroundColor Cyan
            $monitor = Read-Host "Do you want to monitor progress? (Y/n)"
            if ($monitor -ne "n") { Monitor-Snapshot-Progress }
            return
        }

        Write-Log "Failed to create snapshot: $($res.Msg)" -ForegroundColor Red
        if ($attempt -ge 10) {
            Write-Host "Giving up after $attempt attempts." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        if (Test-RdsSnapNameConflict -Result $res) {
            Write-Host "The name '$($task.SnapName)' cannot be used (already exists or invalid). Enter a NEW name." -ForegroundColor Yellow
            $newName = Read-RdsSnapName -Default (Get-RdsSnapNameVariant -Name $task.SnapName -Attempt ($attempt + 1)) -Prompt "New snapshot name"
            if (-not $newName) {
                Write-Host "Cancelled." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."
                return
            }
            $task.SnapName = $newName
            continue
        }
        [void](Show-RdsSnapQuotaHelp -Failed @($res))
        $retryChoice = Read-Host "An error occurred. Retry the snapshot creation? (y to retry, ENTER to return to the menu)"
        if ($retryChoice -ne 'y') {
            Read-Host "Press Enter to menu..."
            return
        }
        Write-Host "Retrying..." -ForegroundColor Yellow
    }
}

function New-MultipleRDSSnapshots-Interactive {
    if (-not (Assert-WritableProfile 'Create snapshots')) { Read-Host 'Press Enter to menu...'; return }

    $instances = @(Get-RDSInstances | Where-Object { $_ })
    $r = $null
    while ($true) {
        if ($instances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $options = @($instances | ForEach-Object {
            $t = Resolve-SnapshotTarget -Instance $_
            $extra = if ($t.IsAurora) { " -> Aurora cluster $($t.TargetId)" } else { '' }
            "$($_.DBInstanceIdentifier) ($($_.Engine)) [$($_.DBInstanceStatus)]$extra"
        })
        $r = Resolve-RdsSnapMenuResult -Result (Show-Menu -Title "Create Multiple Snapshots (SPACE to Select, F5 refresh)" -Options $options -EnableFilter -MultiSelect) -Count $options.Count -MultiSelect
        if ($r.Action -eq 'Refresh') { $instances = @(Get-CachedRDSInstances -Force | Where-Object { $_ }); continue }
        if ($r.Action -ne 'Selected') { return }
        break
    }
    if ($r.Indices.Count -eq 0) {
        Write-Host "No instances selected." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }
    $selectedInst = @($r.Indices | ForEach-Object { $instances[$_] })

    Show-Header
    Write-Host "SELECTED INSTANCES FOR SNAPSHOT:" -ForegroundColor Green
    foreach ($i in $selectedInst) { Write-Host " - $($i.DBInstanceIdentifier)" }

    $defaultPrefix = "multisnap-$(Get-TimeStamp)"
    $plan = $null
    for ($try = 1; $try -le 5; $try++) {
        $usrSuffix = Read-RdsSnapSuffix -Prompt "Do you want to add a ticket number/suffix to the snapshot names? (Leave blank for default)"
        $plan = New-RdsSnapCreateTaskList -Instances $selectedInst -Prefix $defaultPrefix -Suffix $usrSuffix
        $bad = @($plan.Tasks | Where-Object { -not (Test-RdsSnapName -Name $_.SnapName) })
        if ($bad.Count -eq 0) { break }
        foreach ($b in $bad) { Write-Host "Invalid generated name '$($b.SnapName)': $(Get-RdsSnapNameError -Name $b.SnapName)" -ForegroundColor Red }
        if ($try -eq 5) { Read-Host "Press Enter to menu..."; return }
        Write-Host "Please enter a different suffix." -ForegroundColor Yellow
    }

    if ($plan.Skipped.Count -gt 0) {
        Write-Host ""
        Write-Host "NOTE: Skipped $($plan.Skipped.Count) instance(s) sharing an Aurora Cluster already in the list:" -ForegroundColor Yellow
        $plan.Skipped | ForEach-Object { Write-Host "  - $_" -ForegroundColor DarkYellow }
        Write-Host "(Aurora snapshots target the cluster, not individual instances.)" -ForegroundColor DarkGray
    }
    $taskList = @($plan.Tasks)
    if ($taskList.Count -eq 0) {
        Write-Host "No unique targets remaining after deduplication." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Write-Host "`nSnapshots to create:" -ForegroundColor Gray
    foreach ($t in $taskList) {
        $kind = if ($t.IsAurora) { 'cluster ' } else { 'instance' }
        Write-Host ("  [{0}] {1,-40} -> {2}" -f $kind, $t.TargetId, $t.SnapName) -ForegroundColor Gray
    }

    $slots = Get-RdsSnapQuotaSlots -Tasks $taskList
    if (-not (Confirm-SnapshotQuota -InstanceSlots $slots.InstanceSlots -ClusterSlots $slots.ClusterSlots)) { return }

    $confirm = Read-Host "Press Enter to execute, or type 'cancel'"
    if ("$confirm".Trim() -ieq "cancel") { return }

    $currentTaskList = $taskList
    $useSequential = $false
    $anyOk = $false
    $round = 1
    while ($true) {
        $mode = if (-not $useSequential -and $currentTaskList.Count -gt 1 -and $PSVersionTable.PSVersion.Major -ge 7) { 'in parallel' } else { 'sequentially' }
        Write-Host "Processing $($currentTaskList.Count) snapshot(s) $mode..." -ForegroundColor Cyan
        $results = @(Invoke-RdsSnapCreateTasks -Tasks $currentTaskList -Sequential:$useSequential)
        Show-RdsSnapCreateSummary -Results $results
        if (@($results | Where-Object { $_.Status -eq 'OK' }).Count -gt 0) { $anyOk = $true }

        $failed = @($results | Where-Object { $_.Status -eq 'ERROR' })
        if ($failed.Count -eq 0) { break }

        if (-not (Show-RdsSnapQuotaHelp -Failed $failed)) {
            Write-Host ""
            Write-Host "Some snapshots failed to create. Check the error messages above." -ForegroundColor Yellow
            Write-Host "This may be caused by:" -ForegroundColor Yellow
            Write-Host "  - A snapshot with the same name already exists (a retry uses a new name)" -ForegroundColor White
            Write-Host "  - Instance/cluster is in a state that doesn't allow snapshots" -ForegroundColor White
            Write-Host "  - Expired SSO session / missing permissions" -ForegroundColor White
            Write-Host "  - Network/API throttling issues" -ForegroundColor White
        }

        Write-Host ""
        $retryChoice = Read-Host "Type 'R' to RETRY failed snapshots, or press ENTER to continue"
        if ($retryChoice -ne 'R' -and $retryChoice -ne 'r') { break }

        $round++
        $retryTasks = New-Object System.Collections.Generic.List[object]
        foreach ($f in $failed) {
            $t = $f.Task
            if (Test-RdsSnapNameConflict -Result $f) {
                $newName = Get-RdsSnapNameVariant -Name $t.SnapName -Attempt $round
                Write-Host "  $($t.TargetId): new name '$newName' (previous name was rejected)" -ForegroundColor DarkYellow
                $t = [PSCustomObject]@{ Identifier = $t.Identifier; TargetId = $t.TargetId; ClusterIdentifier = $t.ClusterIdentifier; IsAurora = $t.IsAurora; SnapName = $newName }
            }
            $retryTasks.Add($t)
        }
        # Expired SSO: the sequential path goes through the wrapper, which offers 'aws sso login'
        if (@($failed | Where-Object { $_.Kind -eq 'Auth' }).Count -gt 0) { $useSequential = $true }
        $currentTaskList = $retryTasks.ToArray()
        Write-Host "`nRetrying $($currentTaskList.Count) failed snapshot(s)..." -ForegroundColor Cyan
        $slots = Get-RdsSnapQuotaSlots -Tasks $currentTaskList
        if (-not (Confirm-SnapshotQuota -InstanceSlots $slots.InstanceSlots -ClusterSlots $slots.ClusterSlots)) { break }
    }

    if ($anyOk -and -not $global:DryRun) {
        $monitor = Read-Host "Do you want to monitor progress of all snapshots? (Y/n)"
        if ($monitor -ne "n") { Monitor-Snapshot-Progress }
    } else {
        Read-Host "Press Enter to menu..."
    }
}

# --- DELETE ---

function Invoke-RdsSnapDeletion {
    <#
    .DESCRIPTION
    Deletes the given snapshot records one by one; an error on one item does not stop the loop.
    Returns @{ Deleted; Failed; Gone (already deleted); Protected (keep tag); DryRun; Results }.
    #>
    param([object[]]$Snapshots)
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($s in @($Snapshots | Where-Object { $_ })) {
        # OPS-3: the manual path respects the same keep / retain / do-not-delete tag as the retention cleanup
        if (Test-RdsSnapProtectedTag -Snapshot $s) {
            Write-Host "Skipping '$($s.Id)': protected by a keep / retain / do-not-delete tag (remove the tag first)." -ForegroundColor Yellow
            $results.Add([PSCustomObject]@{ Id = $s.Id; Status = 'PROTECTED'; Msg = 'protected tag' })
            continue
        }
        if ($s.Kind -eq 'cluster') {
            $a = @("rds", "delete-db-cluster-snapshot", "--db-cluster-snapshot-identifier", $s.Id, "--profile", $global:AWSProfile)
        } else {
            $a = @("rds", "delete-db-snapshot", "--db-snapshot-identifier", $s.Id, "--profile", $global:AWSProfile)
        }
        Write-Host "Deleting '$($s.Id)'..." -ForegroundColor Yellow -NoNewline
        try {
            Invoke-AWS-WithRetry -Arguments $a | Out-Null
            if ($global:DryRun) {
                Write-Host " [DRY-RUN]" -ForegroundColor Magenta
                $results.Add([PSCustomObject]@{ Id = $s.Id; Status = 'DRY-RUN'; Msg = '' })
            } else {
                Write-Host " deleted." -ForegroundColor Green
                $results.Add([PSCustomObject]@{ Id = $s.Id; Status = 'DELETED'; Msg = '' })
            }
        } catch {
            $d = Get-RdsSnapErrorDetail $_
            if ($d.Kind -eq 'NotFound') {
                Write-Host " already gone." -ForegroundColor DarkGray
                $results.Add([PSCustomObject]@{ Id = $s.Id; Status = 'GONE'; Msg = $d.Message })
            } else {
                Write-Host " FAILED: $($d.Message)" -ForegroundColor Red
                $results.Add([PSCustomObject]@{ Id = $s.Id; Status = 'FAILED'; Msg = $d.Message })
            }
        }
    }
    $all = $results.ToArray()
    return [PSCustomObject]@{
        Deleted = @($all | Where-Object { $_.Status -eq 'DELETED' }).Count
        Failed  = @($all | Where-Object { $_.Status -eq 'FAILED' }).Count
        Gone    = @($all | Where-Object { $_.Status -eq 'GONE' }).Count
        Protected = @($all | Where-Object { $_.Status -eq 'PROTECTED' }).Count
        DryRun  = @($all | Where-Object { $_.Status -eq 'DRY-RUN' }).Count
        Results = $all
    }
}

