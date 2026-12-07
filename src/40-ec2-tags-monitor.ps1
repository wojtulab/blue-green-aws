# --- EC2 WRAPPERS AND FUNCTIONS ---

function Get-EC2Instances {
    <#
    .DESCRIPTION
    All EC2 instances of the active profile/region (the CLI paginates automatically).
    Returns an array (empty on error). -ThrowOnError rethrows the AWS error instead.
    #>
    param([switch]$ThrowOnError)
    Write-Log "Fetching EC2 Instances..." -ForegroundColor Green
    try {
        $data = Invoke-AwsJson -Arguments @("ec2", "describe-instances", "--output", "json", "--profile", $global:AWSProfile)
        $instances = [System.Collections.Generic.List[object]]::new()
        if ($data -and $data.Reservations) {
            foreach ($res in @($data.Reservations)) {
                if ($res.Instances) { foreach ($i in @($res.Instances)) { if ($i) { $instances.Add($i) } } }
            }
        }
        return @($instances)
    } catch {
        if ($ThrowOnError) { throw }
        Write-Log "Error fetching EC2 instances ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        Start-Sleep -Seconds 2
        return @()
    }
}

function Get-EC2DisplayName {
    # Name tag of an EC2 instance/snapshot, or the fallback.
    param($Item, [string]$Fallback = "(No Name)")
    if ($Item -and $Item.Tags) {
        $nameTag = @($Item.Tags) | Where-Object { $_.Key -eq "Name" } | Select-Object -First 1
        if ($nameTag -and -not [string]::IsNullOrWhiteSpace([string]$nameTag.Value)) { return [string]$nameTag.Value }
    }
    return $Fallback
}

function Update-EC2SelectedInstance {
    <#
    .DESCRIPTION
    Re-reads the active EC2 instance ($global:SelectedEC2) so state/volumes are current.
    Returns $true on success; keeps the old object (and returns $false) when the call fails.
    #>
    if (-not $global:SelectedEC2) { return $false }
    $id = $global:SelectedEC2.InstanceId
    try {
        $data = Invoke-AwsJson -Arguments @("ec2", "describe-instances", "--instance-ids", $id, "--output", "json", "--profile", $global:AWSProfile)
        $fresh = $null
        if ($data -and $data.Reservations) {
            foreach ($res in @($data.Reservations)) {
                foreach ($i in @($res.Instances)) { if ($i -and $i.InstanceId -eq $id) { $fresh = $i } }
            }
        }
        if ($fresh) { $global:SelectedEC2 = $fresh; return $true }
        Write-Log "EC2 instance $id was not found any more." -ForegroundColor Yellow
    } catch {
        Write-Log "Could not refresh EC2 instance $id ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Yellow
    }
    return $false
}

function Get-EC2InstanceStateName {
    param($Instance)
    if ($Instance -and $Instance.State -and $Instance.State.Name) { return [string]$Instance.State.Name }
    return "unknown"
}

function Select-ActiveEC2 {
    while ($true) {
        try {
            $instances = @(Get-EC2Instances -ThrowOnError)
        } catch {
            Write-Host "Could not list EC2 instances ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..."
            return
        }
        if ($instances.Count -eq 0) {
            Write-Host "No EC2 instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }

        $options = @()
        foreach ($inst in $instances) {
            $name = Get-EC2DisplayName -Item $inst
            $state = Get-EC2InstanceStateName -Instance $inst
            $options += "$name ($($inst.InstanceId)) [$state]"
        }
        $options += "Cancel"

        $res = Resolve-MenuResult -Result (Show-Menu -Title "Select Active EC2 Instance (F5 = refresh)" -Options $options -EnableFilter) -Count $options.Count -ExcludeLast 1
        if ($res.Action -eq 'Refresh') { continue }
        if ($res.Action -ne 'Selected') { return }

        $global:SelectedEC2 = $instances[$res.Index]
        $name = Get-EC2DisplayName -Item $global:SelectedEC2 -Fallback $global:SelectedEC2.InstanceId
        Write-Log "EC2 Selected: $name ($($global:SelectedEC2.InstanceId))" -ForegroundColor Green
        Start-Sleep -Seconds 1
        return
    }
}

function Show-EC2Reports {
    $instances = @(Get-EC2Instances)
    if ($instances.Count -eq 0) {
        Write-Host "No EC2 instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Show-Header
    Write-Host "EC2 INSTANCE REPORT" -ForegroundColor Yellow
    Write-Host "--------------------------------------------------------------------------------"
    Write-Host ("{0,-30} {1,-20} {2,-15} {3,-20}" -f "Name", "Instance ID", "Status", "Type")
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor Gray

    $exportData = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($inst in $instances) {
        $name = Get-EC2DisplayName -Item $inst
        $state = Get-EC2InstanceStateName -Instance $inst

        Write-Host ("{0,-30} {1,-20} {2,-15} {3,-20}" -f $name, $inst.InstanceId, $state, $inst.InstanceType)

        $exportData.Add([PSCustomObject]@{
            Name = $name
            InstanceId = $inst.InstanceId
            Status = $state
            Type = $inst.InstanceType
            LaunchTime = $inst.LaunchTime
        })
    }
    Write-Host "--------------------------------------------------------------------------------"

    Export-Report -Data $exportData -DefaultFileName "EC2Report"
}

function Show-OtherEC2Reports {
    # Instances grouped by Availability Zone
    $instances = @(Get-EC2Instances)
    if ($instances.Count -eq 0) {
        Write-Host "No EC2 instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Show-Header
    Write-Host "EC2 INSTANCES BY AVAILABILITY ZONE" -ForegroundColor Yellow
    Write-Host "------------------------------------------------------------"

    $grouped = @($instances | Group-Object -Property { if ($_.Placement) { $_.Placement.AvailabilityZone } else { '?' } } | Sort-Object Name)

    foreach ($g in $grouped) {
        Write-Host "Zone: $($g.Name) (Count: $($g.Count))" -ForegroundColor Cyan
        foreach ($inst in $g.Group) {
            $name = Get-EC2DisplayName -Item $inst -Fallback $inst.InstanceId
            Write-Host "  - $name ($($inst.InstanceId)) [$(Get-EC2InstanceStateName -Instance $inst)]"
        }
        Write-Host ""
    }

    Read-Host "Press Enter to menu..."
}

function Start-EC2-Interactive {
    if (!$global:SelectedEC2) {
        Write-Host "No active EC2 instance selected." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }
    if (-not (Assert-WritableProfile 'Start EC2 instance')) { Read-Host 'Press Enter to menu...'; return }

    [void](Update-EC2SelectedInstance)
    $id = $global:SelectedEC2.InstanceId
    $name = Get-EC2DisplayName -Item $global:SelectedEC2 -Fallback $id
    $state = Get-EC2InstanceStateName -Instance $global:SelectedEC2
    if ($state -in @('running', 'pending')) {
        Write-Host "EC2 instance $name ($id) is already $state." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Show-ActionContext
    Write-Host "  Target  : $name ($id) [$state]" -ForegroundColor White
    $answer = Read-Host "Start this EC2 instance? (y/N)"
    if ($answer -ne 'y') {
        Write-Host "Cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Write-Host "Starting EC2 instance: $id" -ForegroundColor Green
    try {
        Invoke-AWS-WithRetry -Arguments @("ec2", "start-instances", "--instance-ids", $id, "--profile", $global:AWSProfile) | Out-Null
        if ($global:DryRun) {
            Write-Host "[DRY-RUN] Start command printed only - nothing was changed." -ForegroundColor Magenta
        } else {
            Write-Host "Start command issued." -ForegroundColor Cyan
            if (Update-EC2SelectedInstance) {
                Write-Host "Current state: $(Get-EC2InstanceStateName -Instance $global:SelectedEC2)" -ForegroundColor Gray
            }
        }
    } catch {
        Write-Host "Failed to start instance $id ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..."
}

function Stop-EC2-Interactive {
    if (!$global:SelectedEC2) {
        Write-Host "No active EC2 instance selected." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }
    if (-not (Assert-WritableProfile 'Stop EC2 instance')) { Read-Host 'Press Enter to menu...'; return }

    [void](Update-EC2SelectedInstance)
    $id = $global:SelectedEC2.InstanceId
    $name = Get-EC2DisplayName -Item $global:SelectedEC2 -Fallback $id
    $state = Get-EC2InstanceStateName -Instance $global:SelectedEC2
    if ($state -in @('stopped', 'stopping', 'terminated', 'shutting-down')) {
        Write-Host "EC2 instance $name ($id) is already $state." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Write-Host "Stopping EC2 instance: $name ($id) [$state]" -ForegroundColor Red
    if (-not (Confirm-CriticalAction -Action 'STOP' -Resources @($id) -CaseInsensitive)) {
        Read-Host "Press Enter to menu..."
        return
    }

    try {
        Invoke-AWS-WithRetry -Arguments @("ec2", "stop-instances", "--instance-ids", $id, "--profile", $global:AWSProfile) | Out-Null
        if ($global:DryRun) {
            Write-Host "[DRY-RUN] Stop command printed only - nothing was changed." -ForegroundColor Magenta
        } else {
            Write-Host "Stop command issued." -ForegroundColor Cyan
            if (Update-EC2SelectedInstance) {
                Write-Host "Current state: $(Get-EC2InstanceStateName -Instance $global:SelectedEC2)" -ForegroundColor Gray
            }
        }
    } catch {
        Write-Host "Failed to stop ${id} ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..."
}

function ConvertTo-EC2AsciiJson {
    # Escapes every non-ASCII character as \uXXXX: the AWS CLI reads file:// parameters in the
    # system code page on Windows, so a pure-ASCII file is read identically everywhere.
    param([string]$Json)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Json.ToCharArray()) {
        if ([int]$ch -gt 127) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function New-EC2SnapshotTagSpecJson {
    <#
    .DESCRIPTION
    --tag-specifications for create-snapshot as JSON (pure ASCII). The shorthand syntax breaks on
    values containing spaces, commas, brackets or '='.
    #>
    param([Parameter(Mandatory = $true)][string]$Name)
    if ($Name.Length -gt 256) { $Name = $Name.Substring(0, 256) }
    $spec = @(
        [ordered]@{
            ResourceType = 'snapshot'
            Tags = @([ordered]@{ Key = 'Name'; Value = $Name })
        }
    )
    $json = ConvertTo-Json -InputObject $spec -Depth 5 -Compress
    return (ConvertTo-EC2AsciiJson -Json $json)
}

function Create-EC2Snapshot-Interactive {
    # Creates snapshots for all EBS volumes attached to the selected instance
    if (!$global:SelectedEC2) {
        Write-Host "No active EC2 instance selected." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }
    if (-not (Assert-WritableProfile 'Create EC2 snapshot')) { Read-Host 'Press Enter to menu...'; return }

    [void](Update-EC2SelectedInstance)
    $inst = $global:SelectedEC2
    $id = $inst.InstanceId
    $volumes = @(@($inst.BlockDeviceMappings) | Where-Object { $_ -and $_.Ebs -and $_.Ebs.VolumeId })
    if ($volumes.Count -eq 0) {
        Write-Host "No EBS volumes attached to $id." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    Show-Header
    $instName = Get-EC2DisplayName -Item $inst -Fallback $id
    Write-Host "Create snapshots for $instName ($id)" -ForegroundColor Green
    foreach ($map in $volumes) { Write-Host "  - $($map.Ebs.VolumeId) ($($map.DeviceName))" -ForegroundColor Gray }
    Show-ActionContext
    $answer = Read-Host "Create $($volumes.Count) snapshot(s)? (y/N)"
    if ($answer -ne 'y') {
        Write-Host "Cancelled." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."
        return
    }

    $stamp = Get-TimeStamp
    foreach ($map in $volumes) {
        $volId = $map.Ebs.VolumeId
        $desc = "Snapshot of $instName ($id) volume $volId via RDS/EC2 Tool" -replace '"', "'"
        if ($desc.Length -gt 255) { $desc = $desc.Substring(0, 255) }
        $snapName = "snap-$instName-$volId-$stamp"

        Write-Host "Volume: $volId" -ForegroundColor Cyan
        $tagFile = Join-Path ([System.IO.Path]::GetTempPath()) ("rdsbg-ec2tags-" + [guid]::NewGuid().ToString('N') + ".json")
        try {
            [System.IO.File]::WriteAllText($tagFile, (New-EC2SnapshotTagSpecJson -Name $snapName), (New-Object System.Text.UTF8Encoding($false)))
            $ec2SnapArgs = @("ec2", "create-snapshot", "--volume-id", $volId, "--description", $desc,
                             "--tag-specifications", "file://$tagFile", "--output", "json", "--profile", $global:AWSProfile)
            $result = Invoke-AwsJson -Arguments $ec2SnapArgs
            if ($global:DryRun) {
                Write-Host "  -> [DRY-RUN] create-snapshot printed only: $snapName" -ForegroundColor Magenta
            } else {
                $snapId = if ($result -and $result.SnapshotId) { $result.SnapshotId } else { '?' }
                Write-Host "  -> Snapshot initiated: $snapId ($snapName)" -ForegroundColor Green
            }
        } catch {
            Write-Host "  -> Failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
        } finally {
            Remove-Item -LiteralPath $tagFile -Force -ErrorAction SilentlyContinue
        }
    }
    Read-Host "Press Enter to menu..."
}

function ConvertTo-EC2SnapshotDate {
    # StartTime is a string on PS 5.1 and a DateTime on PS 7 - returns a UTC DateTime (MinValue if unknown).
    param($Value)
    if ($null -eq $Value) { return [datetime]::MinValue }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $d = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetime]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) { return $d }
    return [datetime]::MinValue
}

function Get-EC2OwnSnapshots {
    <#
    .DESCRIPTION
    EBS snapshots owned by this account, newest first (sorted client-side: the CLI paginates all
    pages, --max-items would return an arbitrary subset). Throws on AWS errors.
    #>
    $data = Invoke-AwsJson -Arguments @("ec2", "describe-snapshots", "--owner-ids", "self", "--output", "json", "--profile", $global:AWSProfile)
    $snaps = @()
    if ($data -and $data.Snapshots) { $snaps = @(@($data.Snapshots) | Where-Object { $_ -and $_.SnapshotId }) }
    return @($snaps | Sort-Object -Property @{ Expression = { ConvertTo-EC2SnapshotDate $_.StartTime }; Descending = $true }, @{ Expression = { $_.SnapshotId }; Descending = $false })
}

function Format-EC2SnapshotOption {
    param($Snapshot)
    $date = ConvertTo-EC2SnapshotDate $Snapshot.StartTime
    $dateStr = if ($date -eq [datetime]::MinValue) { '????-??-?? ??:??' } else { $date.ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
    $name = Get-EC2DisplayName -Item $Snapshot
    $size = if ($Snapshot.VolumeSize) { "$($Snapshot.VolumeSize) GB" } else { "? GB" }
    $state = if ($Snapshot.State) { [string]$Snapshot.State } else { '?' }
    $desc = [string]$Snapshot.Description
    if ($desc.Length -gt 50) { $desc = $desc.Substring(0, 47) + '...' }
    return "$dateStr  $($Snapshot.SnapshotId)  $name  [$size, $state]  $desc"
}

function Remove-EC2Snapshot-Interactive {
    if (-not (Assert-WritableProfile 'Delete EC2 snapshots')) { Read-Host 'Press Enter to menu...'; return }

    while ($true) {
        Show-Header
        Write-Host "Fetching your EC2 snapshots (owner: self, newest first)..." -ForegroundColor Green
        try {
            $snaps = @(Get-EC2OwnSnapshots)
        } catch {
            Write-Host "Could not list EC2 snapshots ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            Read-Host "Press Enter to menu..."
            return
        }
        if ($snaps.Count -eq 0) {
            Write-Host "No snapshots found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }

        $options = @()
        foreach ($s in $snaps) { $options += (Format-EC2SnapshotOption -Snapshot $s) }

        $raw = Show-Menu -Title "Select EC2 snapshots to DELETE ($($snaps.Count), newest first; SPACE = select, F5 = refresh)" -Options $options -EnableFilter -MultiSelect
        $res = Resolve-MenuResult -Result $raw -Count $options.Count -MultiSelect
        if ($res.Action -eq 'Refresh') { continue }
        if ($res.Action -ne 'Selected' -or @($res.Indices).Count -eq 0) { return }

        $selected = @(foreach ($i in $res.Indices) { $snaps[$i] })
        # OPS-3: keep / retain / do-not-delete tag protects the snapshot (same rule as the RDS snapshots)
        $protectedSel = @($selected | Where-Object { Test-RdsSnapProtectedTag -Snapshot $_ })
        if ($protectedSel.Count -gt 0) {
            Write-Host "Skipping $($protectedSel.Count) snapshot(s) protected by a keep / retain / do-not-delete tag: $((@($protectedSel | ForEach-Object { $_.SnapshotId })) -join ', ')" -ForegroundColor Yellow
            $selected = @($selected | Where-Object { -not (Test-RdsSnapProtectedTag -Snapshot $_) })
            if ($selected.Count -eq 0) { Read-Host "Nothing left to delete. Press Enter to menu..."; return }
        }
        Show-Header
        Write-Host "EC2 snapshots to DELETE ($($selected.Count)):" -ForegroundColor Red
        foreach ($s in $selected) { Write-Host "  - $(Format-EC2SnapshotOption -Snapshot $s)" -ForegroundColor White }

        $ids = @($selected | ForEach-Object { [string]$_.SnapshotId })
        if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources $ids)) {
            Read-Host "Press Enter to menu..."
            return
        }

        $ok = 0; $failed = 0
        foreach ($snapId in $ids) {
            Write-Host "Deleting $snapId..." -ForegroundColor Yellow
            try {
                Invoke-AWS-WithRetry -Arguments @("ec2", "delete-snapshot", "--snapshot-id", $snapId, "--profile", $global:AWSProfile) | Out-Null
                if ($global:DryRun) { Write-Host "  [DRY-RUN] printed only." -ForegroundColor Magenta } else { Write-Host "  Deleted." -ForegroundColor Green }
                $ok++
            } catch {
                $failed++
                Write-Host "  Failed ($(Get-AwsErrorKind $_)): $($_.Exception.Message)" -ForegroundColor Red
            }
        }
        $verb = if ($global:DryRun) { 'dry-run' } else { 'deleted' }
        Write-Host ""
        Write-Host "Done: $ok $verb, $failed failed." -ForegroundColor $(if ($failed -gt 0) { 'Yellow' } else { 'Green' })
        Read-Host "Press Enter to menu..."
        return
    }
}
# --- CLOUDWATCH BATCH METRICS + REAL-TIME INSTANCE STATE MONITOR ---

$script:CWBatchMaxQueries = 500         # get-metric-data limit: 500 MetricDataQuery per call
# The message of the last failed batch call ($null = OK). Written only here (below), read through the accessor by other parts.
$script:CWBatchLastError = $null
function global:Get-CWBatchLastError { return $script:CWBatchLastError }
$script:MonitorRefreshSeconds = 10      # monitor data refresh interval

function global:Get-CWMetricQueryChunks {
    <#
    .DESCRIPTION
    Builds the get-metric-data queries for every (metric, resource) pair and splits them into chunks of
    at most -ChunkSize queries. Query ids are m<metricIndex>_<resourceIndex>.
    Returns an array of chunks (each chunk is an array of query hashtables).
    #>
    param(
        [string[]]$Ids,
        [string[]]$MetricNames,
        [string]$Statistic = 'Average',
        [int]$Period = 300,
        [string]$DimensionName = 'DBInstanceIdentifier',
        [int]$ChunkSize = 500
    )
    if ($ChunkSize -lt 1 -or $ChunkSize -gt 500) { $ChunkSize = 500 }
    $all = New-Object System.Collections.Generic.List[object]
    for ($m = 0; $m -lt @($MetricNames).Count; $m++) {
        for ($i = 0; $i -lt @($Ids).Count; $i++) {
            $all.Add(@{
                Id         = "m$($m)_$($i)"
                MetricStat = @{
                    Metric = @{ Namespace = 'AWS/RDS'; MetricName = $MetricNames[$m]; Dimensions = @(@{ Name = $DimensionName; Value = $Ids[$i] }) }
                    Period = $Period
                    Stat   = $Statistic
                }
                ReturnData = $true
            })
        }
    }
    $chunks = New-Object System.Collections.Generic.List[object]
    for ($s = 0; $s -lt $all.Count; $s += $ChunkSize) {
        $n = [math]::Min($ChunkSize, $all.Count - $s)
        $chunks.Add([object[]]$all.GetRange($s, $n).ToArray())
    }
    return , $chunks.ToArray()
}

function Get-RDSCloudWatchMetricsBatch {
    <#
    .DESCRIPTION
    CloudWatch metrics for many instances with batched get-metric-data calls (at most 500 queries per
    call). The queries are written to a temp file and passed as file://<path> (the Windows command
    line is limited to 32,767 characters and Windows PowerShell 5.1 strips inner quotes of native
    arguments); the file is deleted afterwards.

    Default: CPUUtilization + DatabaseConnections (Average, last 10 minutes, latest datapoint) ->
    result[$id] = @{ CPU; Connections; CPUUtilization; DatabaseConnections } (CPU/Connections rounded).
    General use: -MetricNames / -Statistic / -Period / -LookbackMinutes / -DimensionName and
    -Reduce Latest|Minimum|Maximum|Average (how the datapoints of the window are combined);
    the value of each metric is in result[$id][<MetricName>] ($null = no data).
    On error the values stay $null and $script:CWBatchLastError holds the message (-ThrowOnError rethrows).
    #>
    param(
        [string[]]$InstanceIds,
        [string[]]$MetricNames = @('CPUUtilization', 'DatabaseConnections'),
        [string]$Statistic = 'Average',
        [int]$Period = 300,
        [int]$LookbackMinutes = 10,
        [string]$DimensionName = 'DBInstanceIdentifier',
        [ValidateSet('Latest', 'Minimum', 'Maximum', 'Average')][string]$Reduce = 'Latest',
        [switch]$ThrowOnError
    )
    $script:CWBatchLastError = $null
    $ids = @($InstanceIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    $result = @{}
    foreach ($id in $ids) {
        $entry = @{ CPU = $null; Connections = $null }
        foreach ($mn in $MetricNames) { $entry[$mn] = $null }
        $result[$id] = $entry
    }
    if ($ids.Count -eq 0 -or @($MetricNames).Count -eq 0) { return $result }

    $end   = (Get-Date).ToUniversalTime()
    $start = $end.AddMinutes(-[math]::Max(1, $LookbackMinutes))
    $startStr = $start.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    $endStr   = $end.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
    $chunks = Get-CWMetricQueryChunks -Ids $ids -MetricNames $MetricNames -Statistic $Statistic -Period $Period -DimensionName $DimensionName -ChunkSize $script:CWBatchMaxQueries
    $values = @{}   # query id -> list of doubles (timestamp descending)

    foreach ($chunk in $chunks) {
        $tmp = $null
        try {
            $tmp = [System.IO.Path]::GetTempFileName()
            $queryJson = ConvertTo-Json -InputObject @($chunk) -Depth 8 -Compress
            if (-not $queryJson.StartsWith('[')) { $queryJson = "[$queryJson]" }   # the CLI expects a JSON list
            [System.IO.File]::WriteAllText($tmp, $queryJson, (New-Object System.Text.UTF8Encoding($false)))
            $cwArgs = @(
                "cloudwatch", "get-metric-data",
                "--start-time", $startStr, "--end-time", $endStr,
                "--metric-data-queries", "file://$tmp",
                "--scan-by", "TimestampDescending",
                "--output", "json", "--profile", $global:AWSProfile
            )
            $data = Invoke-AwsJson -Arguments $cwArgs
            foreach ($r in @($data.MetricDataResults)) {
                if (-not $r -or -not $r.Id) { continue }
                $vals = @($r.Values | Where-Object { $null -ne $_ })
                if ($vals.Count -eq 0) { continue }
                if (-not $values.ContainsKey([string]$r.Id)) { $values[[string]$r.Id] = New-Object System.Collections.Generic.List[double] }
                foreach ($v in $vals) { $values[[string]$r.Id].Add([double]$v) }   # pages arrive newest first
            }
        } catch {
            $script:CWBatchLastError = "$($_.Exception.Message)"
            if ($ThrowOnError) { throw }
        } finally {
            if ($tmp) { try { [System.IO.File]::Delete($tmp) } catch { Write-RdsIgnored $_ } }
        }
    }

    foreach ($qid in @($values.Keys)) {
        if ($qid -notmatch '^m(\d+)_(\d+)$') { continue }
        $mi = [int]$Matches[1]; $ii = [int]$Matches[2]
        if ($mi -ge @($MetricNames).Count -or $ii -ge $ids.Count) { continue }
        $list = $values[$qid]
        $val = switch ($Reduce) {
            'Minimum' { ($list | Measure-Object -Minimum).Minimum }
            'Maximum' { ($list | Measure-Object -Maximum).Maximum }
            'Average' { ($list | Measure-Object -Average).Average }
            default   { $list[0] }
        }
        $mn = $MetricNames[$mi]
        $result[$ids[$ii]][$mn] = $val
        if ($mn -eq 'CPUUtilization') { $result[$ids[$ii]].CPU = [math]::Round([double]$val, 0) }
        if ($mn -eq 'DatabaseConnections') { $result[$ids[$ii]].Connections = [math]::Round([double]$val, 0) }
    }
    return $result
}

# --- MONITOR: data refresh (timer) is separate from redraw (keys re-render in-memory data) ---

function global:New-MonitorState {
    return [PSCustomObject]@{
        Instances      = @()
        Metrics        = @{}
        DataTime       = $null      # when instances were last refreshed (successfully)
        MetricsTime    = $null      # when metrics were last fetched ($null = never / columns hidden)
        LastAttempt    = $null      # when the last refresh was attempted
        RefreshError   = $null
        MetricsError   = $null
        Filter         = ''
        Page           = 0
        TotalPages     = 1
        PageSize       = 10
        Refreshing     = $false
    }
}

function global:Test-MonitorRefreshDue {
    # $true when the periodic data refresh is due (never refreshed, or IntervalSeconds elapsed).
    param($State, [datetime]$Now = (Get-Date), [int]$IntervalSeconds = $script:MonitorRefreshSeconds)
    if ($null -eq $State.LastAttempt) { return $true }
    return (($Now - $State.LastAttempt).TotalSeconds -ge $IntervalSeconds)
}

function global:Update-MonitorData {
    <#
    .DESCRIPTION
    The ONLY place the monitor calls AWS: fresh instance list (Get-CachedRDSInstances -Force) and,
    when -WithMetrics (CPU/Conns columns visible), one batched CloudWatch query.
    -MetricsOnly fetches only metrics (e.g. the columns just became visible after a resize).
    #>
    param($State, [switch]$WithMetrics, [switch]$MetricsOnly)
    $now = Get-Date
    if (-not $MetricsOnly) {
        $State.LastAttempt = $now
        $before = $global:RDSInstancesCacheTime
        $list = @(Get-CachedRDSInstances -Force -Quiet | Where-Object { $null -ne $_ })
        $after = $global:RDSInstancesCacheTime
        if ($after -and ($null -eq $before -or $after -ne $before) -and $global:RDSInstancesCacheKey -eq (Get-SessionCacheKey)) {
            $State.RefreshError = $null
            $State.DataTime = $after
        } else {
            $State.RefreshError = "refresh failed at $($now.ToString('HH:mm:ss'))"
        }
        $State.Instances = $list
    }
    if ($WithMetrics) {
        $ids = @($State.Instances | ForEach-Object { $_.DBInstanceIdentifier } | Where-Object { $_ })
        $State.Metrics = Get-RDSCloudWatchMetricsBatch -InstanceIds $ids
        $State.MetricsError = Get-CWBatchLastError
        $State.MetricsTime = Get-Date
    } elseif (-not $MetricsOnly) {
        # columns hidden: metrics are not fetched, old values would be stale
        $State.Metrics = @{}
        $State.MetricsTime = $null
    }
}

function global:Get-MonitorFilteredInstances {
    param([array]$Instances, [string]$Filter)
    $all = @($Instances | Where-Object { $null -ne $_ })
    if ([string]::IsNullOrEmpty($Filter)) { return $all }
    $f = [System.Management.Automation.WildcardPattern]::Escape($Filter)
    return @($all | Where-Object { "$($_.DBInstanceIdentifier)" -like "*$f*" })
}

function global:Get-MonitorFrame {
    <#
    .DESCRIPTION
    Renders one monitor frame from in-memory state ONLY (no AWS calls). Returns the frame text and
    updates State.TotalPages / State.PageSize / State.Page (clamped).
    The frame is exactly Height-1 lines, so writing it never scrolls the console.
    #>
    param($State, [int]$Width = 120, [int]$Height = 30)
    if ($Width -lt 40) { $Width = 40 }
    if ($Height -lt 15) { $Height = 15 }
    $showCW = ($Width -ge 160)
    $filtered = @(Get-MonitorFilteredInstances -Instances $State.Instances -Filter $State.Filter)
    $headerLines = @(Get-Header-Lines -Width $Width)
    # header + title + sep + column header + sep + rows + sep + filter + controls = Height - 1
    $pageSize = [math]::Max(3, $Height - 1 - $headerLines.Count - 7)
    $totalItems = $filtered.Count
    $totalPages = [math]::Max(1, [int][math]::Ceiling($totalItems / $pageSize))
    if ($State.Page -ge $totalPages) { $State.Page = $totalPages - 1 }
    if ($State.Page -lt 0) { $State.Page = 0 }
    $State.TotalPages = $totalPages
    $State.PageSize = $pageSize
    $startIdx = $State.Page * $pageSize
    $endIdx = [math]::Min($startIdx + $pageSize, $totalItems) - 1
    $sepLine = "  " + ('-' * [math]::Min(118, $Width - 3))

    $sb = [System.Text.StringBuilder]::new()
    foreach ($hl in $headerLines) { [void]$sb.AppendLine((Pad-Line $hl $Width)) }

    $totalInstances = @($State.Instances).Count
    $titleText = "  REAL-TIME INSTANCE STATE MONITOR"
    if ($totalItems -ne $totalInstances) { $titleText += "  (showing $totalItems of $totalInstances)" }
    else { $titleText += "  ($totalItems instances)" }
    [void]$sb.AppendLine((Pad-Line (Get-AnsiString $titleText -Color Cyan) $Width))
    [void]$sb.AppendLine((Pad-Line (Get-AnsiString $sepLine -Color DarkGray) $Width))

    if ($showCW) {
        $colFmt = "  {0,-35} {1,-15} {2,-15} {3,-45} {4,-6} {5,-6}"
        [void]$sb.AppendLine((Pad-Line (Get-AnsiString ($colFmt -f "Identifier", "Engine", "Status", "Endpoint", "CPU%", "Conns") -Color White) $Width))
    } else {
        $colFmt = "  {0,-35} {1,-15} {2,-15} {3}"
        [void]$sb.AppendLine((Pad-Line (Get-AnsiString ($colFmt -f "Identifier", "Engine", "Status", "Endpoint") -Color White) $Width))
    }
    [void]$sb.AppendLine((Pad-Line (Get-AnsiString $sepLine -Color DarkGray) $Width))

    $rows = 0
    if ($totalItems -eq 0) {
        $msg = if ($State.Filter.Length -gt 0) { "  No instances matching filter." } elseif ($State.PSObject.Properties['Refreshing'] -and $State.Refreshing -and $null -eq $State.DataTime) { "  Loading instances from AWS..." } else { "  No instances found." }
        [void]$sb.AppendLine((Pad-Line (Get-AnsiString $msg -Color Yellow) $Width))
        $rows = 1
    } else {
        for ($ri = $startIdx; $ri -le $endIdx; $ri++) {
            $inst = $filtered[$ri]
            $status = [string]$inst.DBInstanceStatus
            $color = "White"
            if ($status -eq "available") { $color = "Green" }
            elseif ($status -in @("stopped", "stopping", "failed", "storage-full", "incompatible-parameters", "incompatible-network", "inaccessible-encryption-credentials")) { $color = "Red" }
            elseif ($status -in @("creating", "starting", "modifying", "rebooting", "backing-up", "upgrading", "maintenance", "configuring-enhanced-monitoring", "storage-optimization", "renaming")) { $color = "Yellow" }
            $endpoint = if ($inst.Endpoint -and $inst.Endpoint.Address) { [string]$inst.Endpoint.Address } else { "-" }
            if ($showCW) {
                $cw = $State.Metrics[[string]$inst.DBInstanceIdentifier]
                $cpuVal  = if ($cw -and $null -ne $cw.CPU) { "$($cw.CPU)%" } else { "-" }
                $connVal = if ($cw -and $null -ne $cw.Connections) { "$($cw.Connections)" } else { "-" }
                $rowText = $colFmt -f $inst.DBInstanceIdentifier, $inst.Engine, $status, $endpoint, $cpuVal, $connVal
            } else {
                $rowText = $colFmt -f $inst.DBInstanceIdentifier, $inst.Engine, $status, $endpoint
            }
            if ($rowText.Length -gt $Width - 1) { $rowText = $rowText.Substring(0, $Width - 1) }
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString $rowText -Color $color) $Width))
            $rows++
        }
    }
    for ($pad = $rows; $pad -lt $pageSize; $pad++) { [void]$sb.AppendLine((Pad-Line "" $Width)) }

    [void]$sb.AppendLine((Pad-Line (Get-AnsiString $sepLine -Color DarkGray) $Width))

    $filterDisplay = if ($State.Filter.Length -gt 0) { "  Filter: $($State.Filter)_" } else { "  Type to filter by name" }
    $status = @()
    if ($State.DataTime) { $status += "data $($State.DataTime.ToString('HH:mm:ss'))" }
    if ($State.PSObject.Properties['Refreshing'] -and $State.Refreshing) { $status += "refreshing..." }
    if ($State.RefreshError) { $status += "LAST $($State.RefreshError.ToUpper())" }
    if ($showCW -and $State.MetricsError) { $status += "metrics unavailable" }
    $statusText = if ($status.Count -gt 0) { " | " + ($status -join ' | ') + " (auto-refresh $($script:MonitorRefreshSeconds)s)" } else { "" }
    $filterColor = if ($State.RefreshError) { "Red" } elseif ($State.Filter.Length -gt 0) { "Yellow" } else { "DarkGray" }
    [void]$sb.AppendLine((Pad-Line (Get-AnsiString "$filterDisplay$statusText" -Color $filterColor) $Width))

    $escText = if ($State.Filter.Length -gt 0) { 'Clear Filter' } else { 'Exit' }
    $controls = "  Page $($State.Page + 1)/$totalPages | PgUp/PgDn: Navigate | F5: Refresh now | F2/Ctrl+E: Export | ESC: $escText"
    if ($controls.Length -gt $Width - 1) { $controls = $controls.Substring(0, $Width - 1) }
    [void]$sb.Append((Pad-Line (Get-AnsiString $controls -Color DarkGray) ($Width - 1)))
    return $sb.ToString()
}

function global:Invoke-MonitorKey {
    <#
    .DESCRIPTION
    Applies one key press to the monitor state WITHOUT calling AWS. Returns the action:
    'Exit', 'Restart' (F1), 'Refresh' (F5), 'Export' (F2 / Ctrl+E), 'Redraw' or 'None'.
    -Key: a ConsoleKeyInfo or any object with .Key (ConsoleKey name), .KeyChar and .Modifiers.
    Every printable character (including 'e') goes into the filter.
    #>
    param($State, $Key)
    $k = [string]$Key.Key
    $ch = [char]0
    if ($null -ne $Key.KeyChar -and "$($Key.KeyChar)" -ne '') { $ch = [char]$Key.KeyChar }
    $ctrl = $false; $alt = $false
    if ($null -ne $Key.Modifiers -and "$($Key.Modifiers)" -ne '') {
        $mods = [System.ConsoleModifiers]$Key.Modifiers
        $ctrl = (($mods -band [System.ConsoleModifiers]::Control) -ne 0)
        $alt  = (($mods -band [System.ConsoleModifiers]::Alt) -ne 0)
    }
    # AltGr (Polish letters: AltGr+e = 'e-ogonek') arrives as Ctrl+Alt - that is typing, not a shortcut
    $ctrlOnly = $ctrl -and -not $alt

    if ($k -eq 'Enter') { return 'Exit' }
    if ($k -eq 'Escape') {
        if ($State.Filter.Length -gt 0) { $State.Filter = ''; $State.Page = 0; return 'Redraw' }
        return 'Exit'
    }
    if ($k -eq 'F1') { return 'Restart' }
    if ($k -eq 'F5') { return 'Refresh' }
    if ($k -eq 'F2') { return 'Export' }
    if ($ctrlOnly -and ($k -eq 'E' -or [int]$ch -eq 5)) { return 'Export' }
    if ($k -eq 'PageUp') { if ($State.Page -gt 0) { $State.Page-- }; return 'Redraw' }
    if ($k -eq 'PageDown') { if ($State.Page -lt ($State.TotalPages - 1)) { $State.Page++ }; return 'Redraw' }
    if ($k -eq 'Home') { $State.Page = 0; return 'Redraw' }
    if ($k -eq 'End') { $State.Page = [math]::Max(0, $State.TotalPages - 1); return 'Redraw' }
    if ($k -eq 'Backspace') {
        if ($State.Filter.Length -gt 0) { $State.Filter = $State.Filter.Substring(0, $State.Filter.Length - 1); $State.Page = 0; return 'Redraw' }
        return 'None'
    }
    if ([int]$ch -ne 0 -and -not [char]::IsControl($ch) -and -not $ctrlOnly) {
        if ($State.Filter.Length -lt 64) { $State.Filter += [string]$ch; $State.Page = 0 }
        return 'Redraw'
    }
    return 'None'
}

function global:Get-MonitorExportRows {
    param($State)
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($inst in @(Get-MonitorFilteredInstances -Instances $State.Instances -Filter $State.Filter)) {
        $cw = $State.Metrics[[string]$inst.DBInstanceIdentifier]
        $rows.Add([PSCustomObject]@{
            Identifier    = $inst.DBInstanceIdentifier
            Engine        = $inst.Engine
            EngineVersion = $inst.EngineVersion
            InstanceClass = $inst.DBInstanceClass
            Status        = $inst.DBInstanceStatus
            Endpoint      = $(if ($inst.Endpoint -and $inst.Endpoint.Address) { $inst.Endpoint.Address } else { "-" })
            MultiAZ       = $inst.MultiAZ
            StorageGB     = $inst.AllocatedStorage
            CPUPct        = $(if ($cw) { $cw.CPU } else { $null })
            Connections   = $(if ($cw) { $cw.Connections } else { $null })
        })
    }
    return $rows.ToArray()
}

