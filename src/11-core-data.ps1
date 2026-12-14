# --- HELPER FUNCTIONS ---

# Tu zaczynaja sie funkcje pomocnicze / Helper functions start here

# --- DATA CACHING ---
# Every cache is tagged with the session key (profile|region) it was filled for, so data from one
# account/region can never be shown or acted upon after switching to another (see Reset-SessionState).
$global:RDSInstancesCache = $null
$global:RDSInstancesCacheTime = $null
$global:RDSInstancesCacheKey = $null
$global:RDSCacheWarmJob = $null
$global:RDSCacheWarmJobKey = $null
$global:AWSConfigDataCache = $null
$script:BGDeploymentsCache = $null
$script:BGDeploymentsCacheTime = $null
$script:BGDeploymentsCacheKey = $null

function global:Get-SessionCacheKey {
    return "$($global:AWSProfile)|$($global:AWSRegion)"
}

function Get-AWSDirectoryPath {
    # AWS CLI v2 on Windows resolves '~' to %USERPROFILE% (not %HOME%), elsewhere to $HOME.
    if ($global:IsWindowsOS -or -not $env:HOME) {
        $path = Join-Path ([System.Environment]::GetFolderPath('UserProfile')) ".aws"
    } else {
        $path = Join-Path $env:HOME ".aws"
    }
    return $path
}

function global:Get-AWSConfigFilePath {
    # Honour AWS_CONFIG_FILE like the CLI does.
    if ($env:AWS_CONFIG_FILE) { return $env:AWS_CONFIG_FILE }
    return Join-Path (Get-AWSDirectoryPath) "config"
}

function global:Get-AWSCredentialsFilePath {
    if ($env:AWS_SHARED_CREDENTIALS_FILE) { return $env:AWS_SHARED_CREDENTIALS_FILE }
    return Join-Path (Get-AWSDirectoryPath) "credentials"
}

function Get-InstanceIdFromArn {
    param([string]$Arn)
    if ($Arn -match ":db:(.+)$") { return $matches[1] }
    return $Arn
}

function global:Get-RdsArnInfo {
    <#
    .DESCRIPTION
    Parses an RDS ARN. Returns @{ Type = 'db'|'cluster'|<other>|$null; Id = <identifier or input> }.
    Use it wherever a Blue/Green Source/Target may be an Aurora cluster (arn:...:cluster:<id>).
    #>
    param([string]$Arn)
    if ($Arn -match '^arn:[^:]+:rds:[^:]*:[^:]*:([^:]+):(.+)$') {
        return [PSCustomObject]@{ Type = $Matches[1]; Id = $Matches[2] }
    }
    return [PSCustomObject]@{ Type = $null; Id = $Arn }
}

# --- CONSTANTS ---
$script:MaxManualSnapshots        = 100   # manual DB instance snapshot quota (refreshed from Service Quotas)
$script:MaxManualClusterSnapshots = 100   # manual DB cluster snapshot quota (separate quota in RDS)
$script:CacheTTLSeconds           = 60    # RDS instance / Blue-Green list cache duration
$script:ViewportReserved          = 12    # Lines reserved for header/footer in viewport

# --- SHARED HELPERS ---

function global:Start-BackgroundJob {
    <#
    .DESCRIPTION
    Starts a background job: a thread job (same process, ~ms to start) when Start-ThreadJob exists
    (PowerShell 7 ships it), otherwise a classic Start-Job (separate powershell.exe process on 5.1).
    The scriptblock must be self-contained (no script functions) - pass data via -ArgumentList.
    Re-creates the scriptblock from source text so accidental lexical closures fail fast in testing
    and behave identically across PS 5.1 and PS 7.
    #>
    param(
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @()
    )
    $isolatedBlock = [scriptblock]::Create($ScriptBlock.ToString())
    if (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue) {
        return Start-ThreadJob -ScriptBlock $isolatedBlock -ArgumentList $ArgumentList -ThrottleLimit 16
    }
    return Start-Job -ScriptBlock $isolatedBlock -ArgumentList $ArgumentList
}

function Get-ReplicaLagSeconds {
    <#
    .DESCRIPTION
    Latest CloudWatch lag datapoint (1-minute resolution, Maximum) for one identifier. Default metric
    ReplicaLag on DBInstanceIdentifier; W-7 passes the engine's metric and dimension (Get-BGLagMetric).
    Returns the value in seconds, or $null when there is no data.
    With -Detailed returns @{ Value; Timestamp; AgeSeconds; Error } - Error holds the CloudWatch error text
    (R3 / 1.2: an error is no longer the same as "no data"). Negative values are returned as they are:
    ReplicaLag = -1 means replication is not running (W-6).
    #>
    param(
        [string]$InstanceId,
        [int]$LookbackMinutes = 10,
        [switch]$Detailed,
        [string]$MetricName = 'ReplicaLag',
        [string]$DimensionName = 'DBInstanceIdentifier'
    )
    if ([string]::IsNullOrWhiteSpace($InstanceId)) { return $null }
    try {
        $end   = (Get-Date).ToUniversalTime()
        $start = $end.AddMinutes(-$LookbackMinutes)
        $lagArgs = @(
            "cloudwatch", "get-metric-statistics",
            "--namespace", "AWS/RDS",
            "--metric-name", $MetricName,
            "--dimensions", "Name=$DimensionName,Value=$InstanceId",
            "--start-time",  $start.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture),
            "--end-time",    $end.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture),
            "--period", "60", "--statistics", "Maximum",
            "--output", "json", "--profile", $global:AWSProfile
        )
        $json = (Invoke-AWS-WithRetry -Arguments $lagArgs) -join ""
        if (![string]::IsNullOrWhiteSpace($json)) {
            $data = $json | ConvertFrom-Json
            if ($data.Datapoints -and @($data.Datapoints).Count -gt 0) {
                $sorted = @($data.Datapoints | Sort-Object { [datetime]$_.Timestamp } -Descending)
                $latest = $sorted[0]
                if (-not $Detailed) { return $latest.Maximum }
                $ts = [datetime]$latest.Timestamp
                return [PSCustomObject]@{
                    Value      = $latest.Maximum
                    Timestamp  = $ts
                    AgeSeconds = [math]::Round(((Get-Date).ToUniversalTime() - $ts.ToUniversalTime()).TotalSeconds)
                    Error      = $null
                    # DBA-9: the last three datapoints, newest first - a decision needs them all, not one point
                    Recent     = @($sorted | Select-Object -First 3 | ForEach-Object { [double]$_.Maximum })
                }
            }
        }
    } catch {
        $msg = "$($_.Exception.Message)".Trim()
        Write-Log "Lag read for '$InstanceId' ($MetricName) failed: $msg" -NoConsole
        if ($Detailed) { return [PSCustomObject]@{ Value = $null; Timestamp = $null; AgeSeconds = $null; Error = $msg } }
        return $null
    }
    return $null  # null = no data
}



function Confirm-SnapshotQuota {
    <#
    .DESCRIPTION
    Pre-flight check of the manual snapshot quotas. Instance snapshots and Aurora cluster snapshots
    have SEPARATE quotas in RDS, so pass how many of each the operation needs.
    -RequiredSlots is kept for compatibility and means instance snapshots.
    Returns $true to proceed, $false to abort.
    #>
    param(
        [int]$RequiredSlots = 0,
        [int]$InstanceSlots = 0,
        [int]$ClusterSlots = 0
    )
    if ($RequiredSlots -gt 0 -and $InstanceSlots -eq 0 -and $ClusterSlots -eq 0) { $InstanceSlots = $RequiredSlots }
    if (($InstanceSlots + $ClusterSlots) -le 0) { return $true }

    while ($true) {
        $u = Get-ManualSnapshotUsage -NeedInstance:($InstanceSlots -gt 0) -NeedCluster:($ClusterSlots -gt 0)
        if ($null -eq $u) {
            Write-Host "WARNING: Could not verify the manual snapshot quota (API error)." -ForegroundColor Yellow
            $resp = Read-Host "'F' to proceed anyway, ENTER to re-check, 'Q' to quit"
            if ($resp -eq 'F' -or $resp -eq 'f') { Write-Log "Quota check skipped by user (API error)." -ForegroundColor DarkYellow; return $true }
            if ($resp -eq 'Q' -or $resp -eq 'q') { return $false }
            continue
        }
        $instOk = ($InstanceSlots -eq 0) -or (($u.InstanceCount + $InstanceSlots) -le $u.InstanceQuota)
        $clusOk = ($ClusterSlots -eq 0) -or (($u.ClusterCount + $ClusterSlots) -le $u.ClusterQuota)
        if ($instOk -and $clusOk) {
            $parts = @()
            if ($InstanceSlots -gt 0) { $parts += "instance snapshots $($u.InstanceCount)+$InstanceSlots <= $($u.InstanceQuota)" }
            if ($ClusterSlots -gt 0)  { $parts += "cluster snapshots $($u.ClusterCount)+$ClusterSlots <= $($u.ClusterQuota)" }
            Write-Log "Quota OK: $($parts -join '; ')." -ForegroundColor Green
            return $true
        }
        Write-Host "WARNING: AWS manual snapshot quota would be exceeded!" -ForegroundColor Red
        if (-not $instOk) { Write-Host "  Instance snapshots: $($u.InstanceCount)/$($u.InstanceQuota) used, need $InstanceSlots more." -ForegroundColor Yellow }
        if (-not $clusOk) { Write-Host "  Aurora cluster snapshots: $($u.ClusterCount)/$($u.ClusterQuota) used, need $ClusterSlots more." -ForegroundColor Yellow }
        $resp = Read-Host "Delete old snapshots + ENTER to re-check, 'F' to force anyway, or 'Q' to quit"
        if ($resp -eq 'Q' -or $resp -eq 'q') { return $false }
        if ($resp -eq 'F' -or $resp -eq 'f') {
            Write-Log "Quota override: proceeding despite limit (instance $($u.InstanceCount)/$($u.InstanceQuota), cluster $($u.ClusterCount)/$($u.ClusterQuota))." -ForegroundColor DarkYellow
            return $true
        }
    }
}

function Resolve-SnapshotTarget {
    param([object]$Instance)
    if ($Instance -is [string]) {
        $found = (Get-RDSInstances) | Where-Object { $_.DBInstanceIdentifier -eq $Instance } | Select-Object -First 1
        if ($found) { $Instance = $found }
        else { return @{ IsAurora = $false; TargetId = $Instance; Label = "RDS Instance ($Instance)" } }
    }
    $isAurora = (-not [string]::IsNullOrEmpty($Instance.DBClusterIdentifier)) -and ($Instance.Engine -like "aurora*")
    return @{
        IsAurora = $isAurora
        TargetId = $(if ($isAurora) { $Instance.DBClusterIdentifier } else { $Instance.DBInstanceIdentifier })
        Label    = $(if ($isAurora) { "Aurora Cluster ($($Instance.DBClusterIdentifier))" } else { "RDS Instance ($($Instance.DBInstanceIdentifier))" })
    }
}

function Clear-BGDeploymentsCache {
    # 1.5 / OPS-1: the one place that drops the Blue/Green list (called after every change and by the session reset).
    $script:BGDeploymentsCache = $null
    $script:BGDeploymentsCacheTime = $null
    $script:BGDeploymentsCacheKey = $null
}

function Clear-InstanceCache {
    # After a change in AWS: drop the list AND the background warm job (its result predates the change).
    Clear-BGDeploymentsCache
    $global:RDSInstancesCache = $null
    $global:RDSInstancesCacheTime = $null
    if ($global:RDSCacheWarmJob) {
        try { Remove-Job $global:RDSCacheWarmJob -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
        $global:RDSCacheWarmJob = $null
    }
}

function global:Clear-ParameterGroupCache {
    $script:ParameterGroupCache = @{}
}

function Start-InstanceCacheWarmJob {
    $key = Get-SessionCacheKey
    if ($global:SsoNeedsRefresh) { return }
    $age = if ($global:RDSInstancesCacheTime -and $global:RDSInstancesCacheKey -eq $key) { ((Get-Date) - $global:RDSInstancesCacheTime).TotalSeconds } else { 9999 }
    if ($age -lt $script:CacheTTLSeconds) { return }
    if (-not $global:AWSProfile) { return }
    if ($global:RDSCacheWarmJob -and $global:RDSCacheWarmJob.State -eq 'Running' -and $global:RDSCacheWarmJobKey -eq $key) { return }
    if ($global:RDSCacheWarmJob) { Remove-Job $global:RDSCacheWarmJob -Force -ErrorAction SilentlyContinue; $global:RDSCacheWarmJob = $null }
    $prof = [string]$global:AWSProfile
    $reg  = [string]$global:AWSRegion
    $global:RDSCacheWarmJobKey = $key
    # PS-4: the data is at least as new as the moment the job started; that time is what the cache gets
    $global:RDSCacheWarmJobStart = Get-Date
    $global:RDSCacheWarmJob = Start-BackgroundJob -ScriptBlock {
        param($p, $r)
        try {
            $a = @('rds', 'describe-db-instances', '--query', 'DBInstances[*]', '--output', 'json', '--no-cli-pager', '--profile', $p)
            if ($r) { $a += @('--region', $r) }
            (& aws @a 2>$null) -join ""
        } catch { "" }
    } -ArgumentList @($prof, $reg)
}

function Get-CachedRDSInstances {
    param(
        [switch]$Force,
        [switch]$Quiet    # log to file only (monitors that redraw the screen)
    )
    $cacheDuration = $script:CacheTTLSeconds
    $key = Get-SessionCacheKey

    # Harvest background warm job if completed (or wait for an in-flight one instead of firing a duplicate CLI call)
    if ($global:RDSCacheWarmJob) {
        $jobState = $global:RDSCacheWarmJob.State
        if (-not $Force -and $global:RDSCacheWarmJobKey -eq $key -and ($jobState -eq 'Running' -or $jobState -eq 'NotStarted')) {
            try { Wait-Job -Job $global:RDSCacheWarmJob -Timeout 20 | Out-Null } catch { Write-RdsIgnored $_ }
            $jobState = $global:RDSCacheWarmJob.State
        }
        if ($jobState -eq 'Completed') {
            try {
                $warmJson = Receive-Job $global:RDSCacheWarmJob -ErrorAction SilentlyContinue
                if ($global:RDSCacheWarmJobKey -eq $key -and ![string]::IsNullOrWhiteSpace($warmJson)) {
                    $warmData = $warmJson | ConvertFrom-Json
                    if ($null -ne $warmData) {
                        $global:RDSInstancesCache = @($warmData)
                        $global:RDSInstancesCacheTime = $(if ($global:RDSCacheWarmJobStart) { $global:RDSCacheWarmJobStart } else { Get-Date })
                        $global:RDSInstancesCacheKey = $key
                    }
                }
            } catch {
                Write-Log "Cache warm job returned invalid JSON: $_" -ForegroundColor Yellow
            }
            Remove-Job $global:RDSCacheWarmJob -Force -ErrorAction SilentlyContinue
            $global:RDSCacheWarmJob = $null
        } elseif ($jobState -in 'Failed', 'Stopped' -or $global:RDSCacheWarmJobKey -ne $key) {
            Remove-Job $global:RDSCacheWarmJob -Force -ErrorAction SilentlyContinue
            $global:RDSCacheWarmJob = $null
        }
    }

    # Data from another profile/region is never reused
    if ($global:RDSInstancesCacheKey -ne $key) {
        $global:RDSInstancesCache = $null
        $global:RDSInstancesCacheTime = $null
    }

    $shouldRefresh = $true
    if ($null -ne $global:RDSInstancesCache -and $global:RDSInstancesCacheTime) {
        $age = (Get-Date) - $global:RDSInstancesCacheTime
        if ($age.TotalSeconds -lt $cacheDuration) {
            $shouldRefresh = $false
        }
    }

    if ($Force) { $shouldRefresh = $true }

    if ($shouldRefresh) {
        Write-Log "Refreshing RDS Instance Cache..." -ForegroundColor DarkGray -NoConsole:$Quiet
        try {
            $argsList = @("rds", "describe-db-instances", "--query", "DBInstances[*]", "--output", "json", "--profile", $global:AWSProfile)
            $output = Invoke-AWS-WithRetry -Arguments $argsList
            $json = $output -join ""

            if (![string]::IsNullOrWhiteSpace($json)) {
                $data = $json | ConvertFrom-Json
                if ($data -is [Array]) {
                    $global:RDSInstancesCache = $data
                } elseif ($data) {
                    $global:RDSInstancesCache = @($data)
                } else {
                    $global:RDSInstancesCache = @()
                }
            } else {
                $global:RDSInstancesCache = @()
            }
            $global:RDSInstancesCacheTime = Get-Date
            $global:RDSInstancesCacheKey = $key
            $global:RDSInstancesCacheError = $null
        } catch {
            # PS-5: the failure is kept (Get-RDSInstancesCacheError), so "no access" is not shown as "no instances"
            $global:RDSInstancesCacheError = "$($_.Exception.Message)".Trim()
            Write-Log "Error refreshing cache: $_" -ForegroundColor Red
            # Keep the previous list for THIS profile/region so the UI keeps working; never mix accounts.
            if ($null -eq $global:RDSInstancesCache) { $global:RDSInstancesCache = @() }
        }
    }

    return $global:RDSInstancesCache
}

function global:Get-RDSInstancesCacheError {
    # PS-5: the text of the last failed instance-list refresh (null when the last refresh worked).
    return $global:RDSInstancesCacheError
}

function global:Get-CurrentInstanceObject {
    <#
    .DESCRIPTION
    Returns a fresh copy (from the profile/region-scoped cache) of an instance by identifier.
    Use it instead of a stored object - $global:SelectedInstance is a snapshot taken when the
    instance was selected (status, engine version, tags may have changed since).
    #>
    param([string]$InstanceId, [switch]$Force)
    if ([string]::IsNullOrWhiteSpace($InstanceId)) { return $null }
    return @(Get-CachedRDSInstances -Force:$Force | Where-Object { $_.DBInstanceIdentifier -eq $InstanceId })[0]
}
# --- AWS WRAPPERS ---

function Get-RDSInstances {
    <#
    .DESCRIPTION
    Returns an array of RDS instance objects (uses cache for performance).
    #>
    return Get-CachedRDSInstances
}

function Get-BlueGreenDeployments {
    <#
    .DESCRIPTION
    Returns an array of Blue/Green deployment objects. Results are cached for CacheTTLSeconds
    per profile/region. Use -Force to bypass cache.
    On error returns $null - or throws with -ThrowOnError (use it whenever a decision depends on
    the answer, e.g. resolving the old Blue after a switchover).
    #>
    param([switch]$Force, [switch]$ThrowOnError)
    $now = Get-Date
    $key = Get-SessionCacheKey
    if (-not $Force -and $null -ne $script:BGDeploymentsCache -and $script:BGDeploymentsCacheTime -and
        $script:BGDeploymentsCacheKey -eq $key -and
        ($now - $script:BGDeploymentsCacheTime).TotalSeconds -lt $script:CacheTTLSeconds) {
        return $script:BGDeploymentsCache
    }
    Write-Log "Fetching Blue/Green Deployments..." -ForegroundColor Green
    try {
        $argsList = @("rds", "describe-blue-green-deployments", "--output", "json", "--profile", $global:AWSProfile)
        $output = Invoke-AWS-WithRetry -Arguments $argsList
        $json = $output -join ""

        if ([string]::IsNullOrWhiteSpace($json)) {
            $script:BGDeploymentsCache = @()
            $script:BGDeploymentsCacheTime = $now
            $script:BGDeploymentsCacheKey = $key
            return @()
        }

        $data = $json | ConvertFrom-Json
        $result = if ($data.BlueGreenDeployments) { @($data.BlueGreenDeployments) } else { @() }
        $script:BGDeploymentsCache = $result
        $script:BGDeploymentsCacheTime = $now
        $script:BGDeploymentsCacheKey = $key
        return $result
    } catch {
        if ($ThrowOnError) { throw }
        Write-Log "Error fetching BG deployments: $_" -ForegroundColor Red
        Start-Sleep -Seconds 2
        return $null
    }
}

function global:Update-RdsAndBGCacheParallel {
    <#
    .DESCRIPTION
    Refreshes RDS instances and Blue/Green deployments concurrently when both caches are stale
    (or -Force is set), cutting two sequential Wi-Fi roundtrips to one. Safe fallback on errors.
    #>
    param([switch]$Force, [switch]$Quiet)
    $key = Get-SessionCacheKey
    $now = Get-Date
    $needInst = $Force -or ($global:RDSInstancesCacheKey -ne $key) -or ($null -eq $global:RDSInstancesCache) -or (-not $global:RDSInstancesCacheTime) -or (($now - $global:RDSInstancesCacheTime).TotalSeconds -ge $script:CacheTTLSeconds)
    $needBg = $Force -or ($script:BGDeploymentsCacheKey -ne $key) -or ($null -eq $script:BGDeploymentsCache) -or (-not $script:BGDeploymentsCacheTime) -or (($now - $script:BGDeploymentsCacheTime).TotalSeconds -ge $script:CacheTTLSeconds)
    $out = [PSCustomObject]@{ RanParallel = $false; InstancesOk = (-not $needInst); BGDeploymentsOk = (-not $needBg) }
    if (-not ($needInst -and $needBg)) { return $out }
    if (-not $global:AWSProfile) { return $out }
    Write-Log "Refreshing RDS instances and Blue/Green deployments in parallel..." -ForegroundColor DarkGray -NoConsole:$Quiet
    $specs = @(
        @{ Key = 'inst'; Args = @('rds', 'describe-db-instances', '--query', 'DBInstances[*]', '--output', 'json', '--profile', $global:AWSProfile) }
        @{ Key = 'bg';   Args = @('rds', 'describe-blue-green-deployments', '--output', 'json', '--profile', $global:AWSProfile) }
    )
    $res = Invoke-ParallelAwsRead -Specs $specs -ThrottleLimit 2
    $out.RanParallel = $true
    $doneAt = Get-Date
    $ri = $res['inst']
    if ($ri -and $ri.Ok) {
        $d = $ri.Data
        if ($d -is [Array]) { $global:RDSInstancesCache = $d }
        elseif ($d) { $global:RDSInstancesCache = @($d) }
        else { $global:RDSInstancesCache = @() }
        $global:RDSInstancesCacheTime = $doneAt
        $global:RDSInstancesCacheKey = $key
        $global:RDSInstancesCacheError = $null
        $out.InstancesOk = $true
    }
    $rb = $res['bg']
    if ($rb -and $rb.Ok) {
        $bd = $rb.Data
        $script:BGDeploymentsCache = if ($bd -and $bd.BlueGreenDeployments) { @($bd.BlueGreenDeployments) } else { @() }
        $script:BGDeploymentsCacheTime = $doneAt
        $script:BGDeploymentsCacheKey = $key
        $out.BGDeploymentsOk = $true
    }
    return $out
}

function global:Get-BlueGreenDeployment {
    <#
    .DESCRIPTION
    Fresh (uncached) describe of ONE Blue/Green deployment by identifier.
    Returns the deployment object, $null when it no longer exists (NotFound); throws on any other error.
    #>
    param([Parameter(Mandatory = $true)][string]$Identifier)
    try {
        $data = Invoke-AwsJson -Arguments @("rds", "describe-blue-green-deployments", "--blue-green-deployment-identifier", $Identifier, "--profile", $global:AWSProfile)
    } catch {
        if ((Get-AwsErrorKind $_) -eq 'NotFound') { return $null }
        throw
    }
    if ($data -and $data.BlueGreenDeployments -and @($data.BlueGreenDeployments).Count -gt 0) { return @($data.BlueGreenDeployments)[0] }
    return $null
}

function global:Get-RdsSnapshotQuotas {
    <#
    .DESCRIPTION
    Manual snapshot quotas for the current account/region: instance and cluster snapshots are
    SEPARATE quotas in RDS. Read once per session key from Service Quotas (by quota code, with a
    fallback on the quota name); defaults to 100/100 when Service Quotas is not reachable.
    #>
    $key = Get-SessionCacheKey
    if ($script:SnapshotQuotaCache -and $script:SnapshotQuotaCache.Key -eq $key) { return $script:SnapshotQuotaCache }
    $inst = 100; $clus = 100
    try {
        $q = Invoke-AwsJson -Arguments @("service-quotas", "list-service-quotas", "--service-code", "rds", "--query", "Quotas[].{N:QuotaName,C:QuotaCode,V:Value}", "--profile", $global:AWSProfile)
        if (-not $q -or @($q).Count -eq 0) {
            $q = Invoke-AwsJson -Arguments @("service-quotas", "list-aws-default-service-quotas", "--service-code", "rds", "--query", "Quotas[].{N:QuotaName,C:QuotaCode,V:Value}", "--profile", $global:AWSProfile)
        }
        foreach ($x in @($q)) {
            if (-not $x -or $null -eq $x.V) { continue }
            if ($x.C -eq 'L-272F1212' -or ($x.N -match '(?i)manual' -and $x.N -match '(?i)snapshot' -and $x.N -match '(?i)instance')) { $inst = [int][double]$x.V }
            elseif ($x.N -match '(?i)manual' -and $x.N -match '(?i)snapshot' -and $x.N -match '(?i)cluster') { $clus = [int][double]$x.V }
        }
    } catch {
        Write-Log "Could not read snapshot quotas from Service Quotas ($((Get-AwsErrorKind $_))) - assuming $inst/$clus." -ForegroundColor DarkGray
    }
    $script:MaxManualSnapshots = $inst
    $script:MaxManualClusterSnapshots = $clus
    $script:ManualSnapshotQuotaFetched = $true
    $script:SnapshotQuotaCache = [PSCustomObject]@{ Key = $key; InstanceQuota = $inst; ClusterQuota = $clus }
    return $script:SnapshotQuotaCache
}

function global:Get-ManualSnapshotUsage {
    <#
    .DESCRIPTION
    Returns @{ InstanceCount; ClusterCount; InstanceQuota; ClusterQuota } for the current
    account/region, or $null when the counts could not be read.
    Skips unrequested snapshot types (-NeedInstance / -NeedCluster) and runs required calls in parallel.
    #>
    param([bool]$NeedInstance = $true, [bool]$NeedCluster = $true)
    Write-Log "Checking manual snapshot quota..." -ForegroundColor Cyan
    try {
        $key = Get-SessionCacheKey
        $needQuota = (-not $script:SnapshotQuotaCache -or $script:SnapshotQuotaCache.Key -ne $key)
        $specs = New-Object System.Collections.Generic.List[object]
        if ($NeedInstance) {
            $specs.Add(@{ Key = 'inst'; Json = $false; Args = @('rds', 'describe-db-snapshots', '--snapshot-type', 'manual', '--query', 'length(DBSnapshots)', '--output', 'text', '--profile', $global:AWSProfile) })
        }
        if ($NeedCluster) {
            $specs.Add(@{ Key = 'clus'; Json = $false; Args = @('rds', 'describe-db-cluster-snapshots', '--snapshot-type', 'manual', '--query', 'length(DBClusterSnapshots)', '--output', 'text', '--profile', $global:AWSProfile) })
        }
        if ($needQuota) {
            $specs.Add(@{ Key = 'quota'; Json = $true; Args = @('service-quotas', 'list-service-quotas', '--service-code', 'rds', '--query', 'Quotas[].{N:QuotaName,C:QuotaCode,V:Value}', '--profile', $global:AWSProfile) })
        }
        $res = Invoke-ParallelAwsRead -Specs $specs.ToArray() -ThrottleLimit 3

        $instCount = 0
        if ($NeedInstance) {
            $ri = $res['inst']
            if (-not $ri -or -not $ri.Ok) { throw (New-AwsCliError -Message $(if ($ri) { $ri.Error } else { 'describe-db-snapshots failed' }) -Kind $(if ($ri) { $ri.Kind } else { 'Unknown' }) -Code '' -ExitCode $(if ($ri) { $ri.Exit } else { 255 })) }
            $instLines = @($ri.Raw -split "`r?`n")
            $instCount = [int](@($instLines | Where-Object { "$_".Trim() -match '^\d+$' } | ForEach-Object { [int]"$_".Trim() }) | Measure-Object -Sum).Sum
        }
        $clusCount = 0
        if ($NeedCluster) {
            $rc = $res['clus']
            if (-not $rc -or -not $rc.Ok) { throw (New-AwsCliError -Message $(if ($rc) { $rc.Error } else { 'describe-db-cluster-snapshots failed' }) -Kind $(if ($rc) { $rc.Kind } else { 'Unknown' }) -Code '' -ExitCode $(if ($rc) { $rc.Exit } else { 255 })) }
            $clusLines = @($rc.Raw -split "`r?`n")
            $clusCount = [int](@($clusLines | Where-Object { "$_".Trim() -match '^\d+$' } | ForEach-Object { [int]"$_".Trim() }) | Measure-Object -Sum).Sum
        }
        if ($needQuota -and $res['quota'] -and $res['quota'].Ok -and $res['quota'].Data -and @($res['quota'].Data).Count -gt 0) {
            $inst = 100; $clus = 100
            foreach ($x in @($res['quota'].Data)) {
                if (-not $x -or $null -eq $x.V) { continue }
                if ($x.C -eq 'L-272F1212' -or ($x.N -match '(?i)manual' -and $x.N -match '(?i)snapshot' -and $x.N -match '(?i)instance')) { $inst = [int][double]$x.V }
                elseif ($x.N -match '(?i)manual' -and $x.N -match '(?i)snapshot' -and $x.N -match '(?i)cluster') { $clus = [int][double]$x.V }
            }
            $script:MaxManualSnapshots = $inst
            $script:MaxManualClusterSnapshots = $clus
            $script:ManualSnapshotQuotaFetched = $true
            $script:SnapshotQuotaCache = [PSCustomObject]@{ Key = $key; InstanceQuota = $inst; ClusterQuota = $clus }
        }
        $q = Get-RdsSnapshotQuotas
        return [PSCustomObject]@{
            InstanceCount = $instCount
            ClusterCount  = $clusCount
            InstanceQuota = $q.InstanceQuota
            ClusterQuota  = $q.ClusterQuota
        }
    } catch {
        Write-Log "Error checking snapshot count: $_" -ForegroundColor Red
        return $null
    }
}


# --- ENGINE VERSION / PARAMETER GROUP LOOKUPS (cached per profile/region, 10 min) ---
$script:EngineVersionCache = @{}
$script:ParameterGroupCache = @{}
$script:LookupCacheTTLSeconds = 600

function global:Get-LookupCache {
    param([hashtable]$Cache, [string]$Key)
    if ($Cache -and $Cache.ContainsKey($Key)) {
        $e = $Cache[$Key]
        if (((Get-Date) - $e.Time).TotalSeconds -lt $script:LookupCacheTTLSeconds) { return $e }
    }
    return $null
}

function global:Get-EngineVersionInfo {
    <#
    .DESCRIPTION
    describe-db-engine-versions for one engine version (with --include-all, so deprecated/non-default
    versions are found). Returns the DBEngineVersion object (ValidUpgradeTarget, DBParameterGroupFamily...)
    or $null. Throws on API errors.
    #>
    param([Parameter(Mandatory = $true)][string]$Engine, [Parameter(Mandatory = $true)][string]$EngineVersion, [switch]$Force)
    if (-not $script:EngineVersionCache) { $script:EngineVersionCache = @{} }
    $key = "$(Get-SessionCacheKey)|ev|$Engine|$EngineVersion"
    $hit = Get-LookupCache -Cache $script:EngineVersionCache -Key $key
    if ($hit -and -not $Force) { return $hit.Value }
    $data = Invoke-AwsJson -Arguments @("rds", "describe-db-engine-versions", "--engine", $Engine.Trim(), "--engine-version", $EngineVersion.Trim(), "--include-all", "--profile", $global:AWSProfile)
    $obj = if ($data -and $data.DBEngineVersions) { @($data.DBEngineVersions)[0] } else { $null }
    $script:EngineVersionCache[$key] = @{ Time = Get-Date; Value = $obj }
    return $obj
}

function global:Get-EngineFamilyCacheFile {
    param([Parameter(Mandatory = $true)][string]$Engine)
    if (-not $global:LogDir) { return $null }
    $scope = if ($global:AWSRegion) { $global:AWSRegion } elseif ($env:AWS_REGION) { $env:AWS_REGION } elseif ($env:AWS_DEFAULT_REGION) { $env:AWS_DEFAULT_REGION } elseif ($global:AWSProfile) { "prof_$($global:AWSProfile)" } else { 'default' }
    return (Join-Path (Join-Path $global:LogDir 'cache') ("engine_families_{0}_{1}.json" -f ($scope -replace '[^A-Za-z0-9.-]', '_'), ($Engine.Trim() -replace '[^A-Za-z0-9.-]', '_')))
}

function global:Save-EngineFamilyCache {
    param([Parameter(Mandatory = $true)][string]$Engine, [Parameter(Mandatory = $true)][hashtable]$Map)
    if (-not $script:EngineVersionCache) { $script:EngineVersionCache = @{} }
    $key = "$(Get-SessionCacheKey)|fam|$Engine"
    $script:EngineVersionCache[$key] = @{ Time = Get-Date; Value = $Map }
    if ($Map.Count -gt 0) {
        $diskFile = Get-EngineFamilyCacheFile -Engine $Engine
        if ($diskFile) {
            try {
                $dir = Split-Path -LiteralPath $diskFile -Parent
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                [System.IO.File]::WriteAllText($diskFile, (ConvertTo-Json -InputObject $Map -Compress), (New-Object System.Text.UTF8Encoding($false)))
            } catch { Write-RdsIgnored $_ }
        }
    }
}

function global:Get-EngineFamilyMap {
    <#
    .DESCRIPTION
    ONE call for an engine: hashtable EngineVersion -> DBParameterGroupFamily for every version
    (replaces one describe call per upgrade target). Cached in memory (10 min) and on disk (24 h,
    engine metadata only - no customer data). Throws on API errors.
    #>
    param([Parameter(Mandatory = $true)][string]$Engine, [switch]$Force)
    if (-not $script:EngineVersionCache) { $script:EngineVersionCache = @{} }
    $key = "$(Get-SessionCacheKey)|fam|$Engine"
    $hit = Get-LookupCache -Cache $script:EngineVersionCache -Key $key
    if ($hit -and -not $Force) { return $hit.Value }
    $diskFile = Get-EngineFamilyCacheFile -Engine $Engine
    if (-not $Force -and $diskFile -and (Test-Path -LiteralPath $diskFile) -and ((Get-Date) - (Get-Item -LiteralPath $diskFile).LastWriteTime).TotalHours -lt 24) {
        try {
            $diskObj = [System.IO.File]::ReadAllText($diskFile) | ConvertFrom-Json
            if ($diskObj) {
                $dmap = @{}
                foreach ($p in @($diskObj.PSObject.Properties)) { if ($p -and $p.Name) { $dmap[[string]$p.Name] = [string]$p.Value } }
                if ($dmap.Count -gt 0) {
                    $script:EngineVersionCache[$key] = @{ Time = Get-Date; Value = $dmap }
                    return $dmap
                }
            }
        } catch { Write-RdsIgnored $_ }
    }
    $rows = Invoke-AwsJson -Arguments @("rds", "describe-db-engine-versions", "--engine", $Engine.Trim(), "--include-all", "--query", "DBEngineVersions[].{V:EngineVersion,F:DBParameterGroupFamily}", "--profile", $global:AWSProfile)
    $map = @{}
    foreach ($r in @($rows)) { if ($r -and $r.V) { $map[[string]$r.V] = [string]$r.F } }
    Save-EngineFamilyCache -Engine $Engine -Map $map
    return $map
}

function global:Get-ParameterGroupsByFamily {
    <#
    .DESCRIPTION
    Parameter groups of one family. Returns objects with DBParameterGroupName, Description,
    DBParameterGroupFamily (cluster groups are normalised to the same property names).
    -Cluster lists DB CLUSTER parameter groups (Aurora). Throws on API errors.
    #>
    param([Parameter(Mandatory = $true)][string]$Family, [switch]$Cluster, [switch]$Force)
    if (-not $script:ParameterGroupCache) { $script:ParameterGroupCache = @{} }
    $key = "$(Get-SessionCacheKey)|$(if ($Cluster) { 'cpg' } else { 'pg' })|$Family"
    $hit = Get-LookupCache -Cache $script:ParameterGroupCache -Key $key
    if ($hit -and -not $Force) { return $hit.Value }
    if ($Cluster) {
        $rows = Invoke-AwsJson -Arguments @("rds", "describe-db-cluster-parameter-groups", "--query", "DBClusterParameterGroups[].{Name:DBClusterParameterGroupName,Description:Description,Family:DBParameterGroupFamily}", "--profile", $global:AWSProfile)
    } else {
        $rows = Invoke-AwsJson -Arguments @("rds", "describe-db-parameter-groups", "--filters", "Name=db-parameter-group-family,Values=$Family", "--query", "DBParameterGroups[].{Name:DBParameterGroupName,Description:Description,Family:DBParameterGroupFamily}", "--profile", $global:AWSProfile)
    }
    $list = @(@($rows) | Where-Object { $_ -and $_.Family -eq $Family } | ForEach-Object {
        [PSCustomObject]@{ DBParameterGroupName = [string]$_.Name; Description = [string]$_.Description; DBParameterGroupFamily = [string]$_.Family }
    } | Sort-Object DBParameterGroupName)
    $script:ParameterGroupCache[$key] = @{ Time = Get-Date; Value = $list }
    return $list
}

function global:Get-SortedEngineVersions {
    <#
    .DESCRIPTION
    Sorts objects (or strings) by engine version numerically: 13.2 < 13.10 < 14.1.
    Non-numeric suffixes (e.g. 8.0.mysql_aurora.3.04.0) are compared part by part.
    #>
    # -Property is read inside the key scriptblock below (the analyzer does not see that use)
    param([Parameter(ValueFromPipeline = $true)]$InputObject, [string]$Property = 'EngineVersion', [switch]$Descending)
    begin { $items = [System.Collections.Generic.List[object]]::new() }
    process { if ($null -ne $InputObject) { $items.Add($InputObject) } }
    end {
        $keyFn = {
            param($o)
            $v = if ($o -is [string]) { $o } else { [string]$o.$Property }
            # zero-pad every numeric run so string order == numeric order
            [regex]::Replace($v, '\d+', { param($m) $m.Value.PadLeft(10, '0') })
        }
        $items | Sort-Object -Property @{ Expression = { & $keyFn $_ } } -Descending:$Descending
    }
}

function Test-RdsSnapProtectedTag {
    <#
    .DESCRIPTION
    $true when the snapshot carries a keep / retain / do-not-delete tag (any value, key case-insensitive,
    '_' or ' ' accepted instead of '-').
    #>
    param($Snapshot)
    foreach ($t in @($Snapshot.Tags)) {
        if ($null -eq $t) { continue }
        $k = ("$($t.Key)".Trim().ToLowerInvariant()) -replace '[_\s]+', '-'
        if ($k -in @('keep', 'retain', 'do-not-delete', 'donotdelete')) { return $true }
    }
    return $false
}

function global:Get-RdsMasterSecretArn {
    <#
    .DESCRIPTION
    Returns the AWS Secrets Manager ARN when a DB instance or Aurora cluster uses RDS Managed Master
    Password (MasterUserSecret.SecretArn, or legacy MasterUserSecretArn), otherwise ''.
    #>
    param($Resource)
    if ($null -eq $Resource) { return '' }
    if ($Resource.PSObject.Properties['MasterUserSecret'] -and $Resource.MasterUserSecret) {
        $ms = $Resource.MasterUserSecret
        if ($ms.PSObject.Properties['SecretArn'] -and -not [string]::IsNullOrWhiteSpace([string]$ms.SecretArn)) {
            return [string]$ms.SecretArn
        }
    }
    if ($Resource.PSObject.Properties['MasterUserSecretArn'] -and -not [string]::IsNullOrWhiteSpace([string]$Resource.MasterUserSecretArn)) {
        return [string]$Resource.MasterUserSecretArn
    }
    return ''
}

function Get-BGSwResourceDetails {
    <#
    .DESCRIPTION
    describe-db-instances (Type 'db') or describe-db-clusters (Type 'cluster') for one identifier.
    Returns Id, Type, Status, Engine, EngineVersion, DeletionProtection, Arn, ClusterId (db only),
    Members (cluster instance ids), IsReadReplica - or $null when it does not exist. Throws on other errors.
    #>
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Type = 'db')
    try {
        if ($Type -eq 'cluster') {
            $data = Invoke-AwsJson -Arguments @("rds", "describe-db-clusters", "--db-cluster-identifier", $Id, "--profile", $global:AWSProfile)
            $c = if ($data -and $data.DBClusters) { @($data.DBClusters)[0] } else { $null }
            if (-not $c) { return $null }
            $cHasTags = ($null -ne $c.PSObject.Properties['TagList'])
            $cTags = if ($cHasTags) { @($c.TagList | Where-Object { $_ }) } else { @() }
            return [PSCustomObject]@{
                Id                 = [string]$c.DBClusterIdentifier
                Type               = 'cluster'
                Status             = [string]$c.Status
                Engine             = [string]$c.Engine
                EngineVersion      = [string]$c.EngineVersion
                DeletionProtection = [bool]$c.DeletionProtection
                Arn                = [string]$c.DBClusterArn
                ResourceId         = [string]$c.DbClusterResourceId
                GlobalClusterId    = [string]$c.GlobalClusterIdentifier
                EngineMode         = [string]$c.EngineMode
                BacktrackWindow    = [int]$c.BacktrackWindow
                MasterSecretArn    = (Get-RdsMasterSecretArn -Resource $c)
                ReadReplicas       = @()
                ClusterId          = [string]$c.DBClusterIdentifier
                Members            = @(@($c.DBClusterMembers) | Where-Object { $_ -and $_.DBInstanceIdentifier } | ForEach-Object { [string]$_.DBInstanceIdentifier })
                Endpoint           = [string]$c.Endpoint
                IsReadReplica      = $false
                TagList            = $cTags
                HasTagList         = $cHasTags
            }
        }
        $data = Invoke-AwsJson -Arguments @("rds", "describe-db-instances", "--db-instance-identifier", $Id, "--profile", $global:AWSProfile)
        $d = if ($data -and $data.DBInstances) { @($data.DBInstances)[0] } else { $null }
        if (-not $d) { return $null }
        $dHasTags = ($null -ne $d.PSObject.Properties['TagList'])
        $dTags = if ($dHasTags) { @($d.TagList | Where-Object { $_ }) } else { @() }
        return [PSCustomObject]@{
            Id                 = [string]$d.DBInstanceIdentifier
            Type               = 'db'
            Status             = [string]$d.DBInstanceStatus
            Engine             = [string]$d.Engine
            EngineVersion      = [string]$d.EngineVersion
            DeletionProtection = [bool]$d.DeletionProtection
            Arn                = [string]$d.DBInstanceArn
            ResourceId         = [string]$d.DbiResourceId
            ReadReplicas       = @(@($d.ReadReplicaDBInstanceIdentifiers) | Where-Object { $_ } | ForEach-Object { [string]$_ })
            GlobalClusterId    = ''
            EngineMode         = ''
            BacktrackWindow    = 0
            MasterSecretArn    = (Get-RdsMasterSecretArn -Resource $d)
            ClusterId          = [string]$d.DBClusterIdentifier
            Members            = @()
            Endpoint           = $(if ($d.Endpoint) { [string]$d.Endpoint.Address } else { '' })
            IsReadReplica      = (-not [string]::IsNullOrEmpty([string]$d.ReadReplicaSourceDBInstanceIdentifier))
            TagList            = $dTags
            HasTagList         = $dHasTags
        }
    } catch {
        if ((Get-AwsErrorKind $_) -eq 'NotFound') { return $null }
        throw
    }
}

function global:Get-RdsProxyAttachments {
    # Checks RDS Proxies in the active region to see if any targets $ResourceId (DB instance or Aurora cluster).
    param([Parameter(Mandatory = $true)][string]$ResourceId)
    try {
        $pData = Invoke-AwsJson -Arguments @('rds', 'describe-db-proxies', '--profile', $global:AWSProfile)
        $proxies = @($pData.DBProxies | Where-Object { $_ -and $_.DBProxyName })
        if ($proxies.Count -eq 0) {
            return [PSCustomObject]@{ Checked = $true; TotalProxies = 0; MatchedProxies = @(); Error = $null }
        }
        $matched = New-Object System.Collections.Generic.List[string]
        if ($proxies.Count -eq 1) {
            $tData = Invoke-AwsJson -Arguments @('rds', 'describe-db-proxy-targets', '--db-proxy-name', [string]$proxies[0].DBProxyName, '--profile', $global:AWSProfile)
            $hit = @($tData.Targets | Where-Object { $_ -and [string]$_.RdsResourceId -eq $ResourceId })
            if ($hit.Count -gt 0) { $matched.Add([string]$proxies[0].DBProxyName) }
        } else {
            $specs = @($proxies | ForEach-Object { @{ Key = [string]$_.DBProxyName; Args = @('rds', 'describe-db-proxy-targets', '--db-proxy-name', [string]$_.DBProxyName, '--profile', $global:AWSProfile) } })
            $res = Invoke-ParallelAwsRead -Specs $specs -ThrottleLimit 6
            foreach ($px in $proxies) {
                $r = $res[[string]$px.DBProxyName]
                if (-not $r -or -not $r.Ok) { throw (New-AwsCliError -Message $(if ($r) { $r.Error } else { 'describe-db-proxy-targets failed' }) -Kind $(if ($r) { $r.Kind } else { 'Unknown' }) -Code '' -ExitCode $(if ($r) { $r.Exit } else { 255 })) }
                $hit = @($r.Data.Targets | Where-Object { $_ -and [string]$_.RdsResourceId -eq $ResourceId })
                if ($hit.Count -gt 0) { $matched.Add([string]$px.DBProxyName) }
            }
        }
        return [PSCustomObject]@{ Checked = $true; TotalProxies = $proxies.Count; MatchedProxies = $matched.ToArray(); Error = $null }
    } catch {
        return [PSCustomObject]@{ Checked = $false; TotalProxies = 0; MatchedProxies = @(); Error = (Get-AwsErrorKind $_) }
    }
}

function Get-BGLagMetric {
    <#
    .DESCRIPTION
    W-7 / R3: which CloudWatch metric, dimension and identifier measure the replica lag of a Blue/Green
    target. Aurora MySQL (cluster target): AuroraBinlogReplicaLag on DBClusterIdentifier (the same metric
    tool 41 already reads). RDS database engines (db target): ReplicaLag on DBInstanceIdentifier.
    Anything else (Aurora PostgreSQL, Multi-AZ DB clusters) has no metric verified for this tool: Known is
    $false and the gate reports UNKNOWN (blocking) instead of passing (see AUDIT, D-facts).
    #>
    param([string]$Type, [string]$Engine, [string]$Id)
    if ($Type -eq 'cluster' -and $Engine -eq 'aurora-mysql') {
        return [PSCustomObject]@{ Name = 'AuroraBinlogReplicaLag'; Dimension = 'DBClusterIdentifier'; Id = $Id; Known = $true }
    }
    if ($Type -eq 'db' -and $Engine -and $Engine -notlike 'aurora*') {
        return [PSCustomObject]@{ Name = 'ReplicaLag'; Dimension = 'DBInstanceIdentifier'; Id = $Id; Known = $true }
    }
    return [PSCustomObject]@{ Name = ''; Dimension = ''; Id = $Id; Known = $false }
}

function Get-BGSwProtectionWindow {
    <#
    .DESCRIPTION
    W-4: the old Blue is protected for ProtectionWindowHours (default 24, rds_bg_manager.config.psd1) after
    the switchover, because Blue/Green has no switch-back: while the old Blue exists it is the fast way back.
    Reads the bg-switchover-date tag (from -TagValue, -TagList when already fetched, or list-tags-for-resource),
    then falls back to the local switchover state file (logs\switchover_<bgId>_*.json -> savedAt) because
    custom AWS tags are not written on Terraform-managed accounts. Returns Protected, Known, Hours, Text.
    #>
    param(
        [string]$Arn,
        [string]$TagValue = '',
        [object[]]$TagList = @(),
        [switch]$HasTagList,
        [string]$BGDeploymentId = ''
    )
    $hours = 24
    if ($Global:Config -and $null -ne $Global:Config['ProtectionWindowHours']) {
        $parsedH = 0
        if ([int]::TryParse([string]$Global:Config['ProtectionWindowHours'], [ref]$parsedH) -and $parsedH -ge 0) { $hours = $parsedH }
    }
    $tag = $TagValue.Trim()
    if (-not $tag -and $HasTagList) {
        $tHit = @($TagList | Where-Object { $_ -and $_.Key -eq 'bg-switchover-date' } | ForEach-Object { [string]$_.Value })
        if ($tHit.Count -gt 0) { $tag = $tHit[0].Trim() }
    } elseif (-not $tag -and $Arn -like 'arn:*') {
        try {
            $tag = (@(Invoke-AWS-WithRetry -Arguments @("rds", "list-tags-for-resource", "--resource-name", $Arn, "--query", "TagList[?Key=='bg-switchover-date'].Value", "--output", "text", "--profile", $global:AWSProfile)) -join '').Trim()
        } catch { $tag = '' }
    }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $utc = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    $when = [datetime]::MinValue
    $known = $false
    $srcNote = ''
    if ($tag -and [datetime]::TryParseExact($tag, "yyyy-MM-dd'T'HH:mm:ss'Z'", $inv, $utc, [ref]$when)) { $known = $true }
    elseif ($tag -and [datetime]::TryParseExact($tag, 'yyyy-MM-dd', $inv, $utc, [ref]$when)) { $when = $when.AddDays(1).AddSeconds(-1); $known = $true }

    # Local fallback: switchover_<bgId>_*.json saved by Save-BGSwSwitchoverState (no AWS tags needed)
    if (-not $known -and $BGDeploymentId -and $global:LogDir -and (Test-Path -LiteralPath $global:LogDir)) {
        try {
            $safeId = ($BGDeploymentId -replace '[^A-Za-z0-9_.-]+', '_')
            $files = @(Get-ChildItem -LiteralPath $global:LogDir -Filter "switchover_${safeId}_*.json" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
            foreach ($f in $files) {
                try {
                    $st = [System.IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json
                    if ($st -and $st.savedAt) {
                        $parsedAt = [datetime]::MinValue
                        if ([datetime]::TryParse([string]$st.savedAt, $inv, $utc, [ref]$parsedAt)) {
                            $when = $parsedAt; $known = $true; $srcNote = ', local state'; break
                        }
                    }
                } catch { Write-RdsIgnored $_ }
            }
        } catch { Write-RdsIgnored $_ }
    }
    if (-not $known) {
        return [PSCustomObject]@{ Protected = ($hours -gt 0); Known = $false; Hours = $hours; Text = 'unknown (no switchover date)' }
    }
    $ageHours = ([datetime]::UtcNow - $when).TotalHours
    return [PSCustomObject]@{
        Protected = ($ageHours -lt $hours)
        Known     = $true
        Hours     = $hours
        Text      = ('{0:N1} h ago (switched over {1:yyyy-MM-dd HH:mm} UTC{2})' -f $ageHours, $when, $srcNote)
    }
}

function Confirm-BGSwProtectionWindow {
    <#
    .DESCRIPTION
    W-4: deleting the old Blue inside the protection window needs the resource name typed (not Enter).
    Returns $true when the delete may go on.
    #>
    param([Parameter(Mandatory = $true)][string]$Id, [Parameter(Mandatory = $true)]$Window)
    if (-not $Window.Protected) { return $true }
    Write-Host ""
    Write-Host "  PROTECTION WINDOW: the old Blue was switched over $($Window.Text) - inside the $($Window.Hours) h window." -ForegroundColor Yellow
    Write-Host "  Blue/Green has no switch-back: once the old Blue is deleted, going back means a restore from a snapshot or backup." -ForegroundColor Yellow
    $typed = "$(Read-Host "Type the name '$Id' to delete it inside the window, or press Enter to cancel")".Trim()
    return ($typed -ceq $Id)
}
