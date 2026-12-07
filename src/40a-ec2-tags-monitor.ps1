$script:MonitorAbandonedJobs = New-Object System.Collections.Generic.List[object]

function Clear-MonitorAbandonedJobs {
    if ($script:MonitorAbandonedJobs.Count -eq 0) { return }
    foreach ($j in @($script:MonitorAbandonedJobs.ToArray())) {
        try {
            if ($null -eq $j -or [string]$j.State -notin @('NotStarted', 'Running', 'Stopping')) {
                if ($j) { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue }
                [void]$script:MonitorAbandonedJobs.Remove($j)
            }
        } catch { [void]$script:MonitorAbandonedJobs.Remove($j) }
    }
}

function Stop-MonitorRefreshJobNoWait {
    param($Job)
    if (-not $Job) { return }
    try {
        if ($Job -is [System.Management.Automation.Job2]) { $Job.StopJobAsync() }
        else { Stop-Job -Job $Job -ErrorAction SilentlyContinue }
    } catch { Write-RdsIgnored $_ }
    $script:MonitorAbandonedJobs.Add($Job)
}

function Start-MonitorRefreshJob {
    <#
    .DESCRIPTION
    Starts ONE non-blocking background job that fetches fresh RDS instances (and optional CloudWatch
    CPU/Connections metrics when the terminal is wide enough). Keeping AWS CLI off the UI thread makes
    ESC and keyboard input respond immediately even while AWS calls are in flight.
    #>
    param($State, [switch]$WithMetrics, [switch]$MetricsOnly)
    $prof = [string]$global:AWSProfile
    $reg = [string]$global:AWSRegion
    $key = Get-SessionCacheKey
    $ids = @()
    if ($MetricsOnly) {
        $ids = @($State.Instances | ForEach-Object { [string]$_.DBInstanceIdentifier } | Where-Object { $_ } | Select-Object -Unique)
    }
    $idsJson = ConvertTo-Json -InputObject @($ids) -Compress
    $startedAt = Get-Date
    $State.Refreshing = $true
    $State.LastAttempt = $startedAt

    $sb = {
        param([string]$AwsProfile, [string]$Region, [bool]$WithMetrics, [bool]$MetricsOnly, [string]$IdsJson, [string]$SessionKey, [datetime]$StartedAt)
        $ErrorActionPreference = 'Continue'
        $outObj = [ordered]@{
            Ok           = $true
            Instances    = $null
            Metrics      = @{}
            MetricsError = $null
            Error        = $null
            StartedAt    = $StartedAt
            WithMetrics  = $WithMetrics
            MetricsOnly  = $MetricsOnly
            SessionKey   = $SessionKey
        }
        try {
            $baseArgs = @('--output', 'json', '--no-cli-pager', '--profile', $AwsProfile)
            if ($Region) { $baseArgs += @('--region', $Region) }
            $ids = @()
            if (-not $MetricsOnly) {
                $raw = & aws rds describe-db-instances --query 'DBInstances[*]' @baseArgs 2>&1
                $code = $LASTEXITCODE
                $stdout = New-Object System.Collections.Generic.List[string]
                $stderr = New-Object System.Collections.Generic.List[string]
                foreach ($l in @($raw)) {
                    if ($null -eq $l) { continue }
                    if ($l -is [System.Management.Automation.ErrorRecord]) { $stderr.Add("$l") } else { $stdout.Add([string]$l) }
                }
                if ($code -ne 0) {
                    $outObj.Ok = $false
                    $txt = ((@($stderr) + @($stdout)) -join ' ').Trim()
                    if (-not $txt) { $txt = "AWS CLI exited with code $code" }
                    $outObj.Error = $txt
                    return [PSCustomObject]$outObj
                }
                $parsed = ConvertFrom-Json -InputObject ((@($stdout)) -join "`n")
                $list = @($parsed | Where-Object { $null -ne $_ })
                $outObj.Instances = $list
                $ids = @($list | ForEach-Object { [string]$_.DBInstanceIdentifier } | Where-Object { $_ } | Select-Object -Unique)
            } else {
                try { $ids = @((ConvertFrom-Json -InputObject $IdsJson) | Where-Object { $_ }) } catch { $ids = @() }
            }

            if ($WithMetrics -and $ids.Count -gt 0) {
                $metrics = @{}
                foreach ($id in $ids) { $metrics[$id] = @{ CPU = $null; Connections = $null } }
                $end = (Get-Date).ToUniversalTime()
                $start = $end.AddMinutes(-10)
                $startStr = $start.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
                $endStr = $end.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
                $mNames = @('CPUUtilization', 'DatabaseConnections')
                $allQ = New-Object System.Collections.Generic.List[object]
                for ($m = 0; $m -lt $mNames.Count; $m++) {
                    for ($i = 0; $i -lt $ids.Count; $i++) {
                        $allQ.Add(@{
                            Id         = "m$($m)_$($i)"
                            MetricStat = @{
                                Metric = @{ Namespace = 'AWS/RDS'; MetricName = $mNames[$m]; Dimensions = @(@{ Name = 'DBInstanceIdentifier'; Value = $ids[$i] }) }
                                Period = 300
                                Stat   = 'Average'
                            }
                            ReturnData = $true
                        })
                    }
                }
                for ($s = 0; $s -lt $allQ.Count; $s += 500) {
                    $n = [math]::Min(500, $allQ.Count - $s)
                    $chunk = [object[]]$allQ.GetRange($s, $n).ToArray()
                    $tmp = $null
                    try {
                        $tmp = [System.IO.Path]::GetTempFileName()
                        $qJson = ConvertTo-Json -InputObject @($chunk) -Depth 8 -Compress
                        if (-not $qJson.StartsWith('[')) { $qJson = "[$qJson]" }
                        [System.IO.File]::WriteAllText($tmp, $qJson, (New-Object System.Text.UTF8Encoding($false)))
                        $cwRaw = & aws cloudwatch get-metric-data --start-time $startStr --end-time $endStr --metric-data-queries "file://$tmp" --scan-by TimestampDescending @baseArgs 2>&1
                        $cwCode = $LASTEXITCODE
                        $cwOut = New-Object System.Collections.Generic.List[string]
                        $cwErr = New-Object System.Collections.Generic.List[string]
                        foreach ($l in @($cwRaw)) {
                            if ($null -eq $l) { continue }
                            if ($l -is [System.Management.Automation.ErrorRecord]) { $cwErr.Add("$l") } else { $cwOut.Add([string]$l) }
                        }
                        if ($cwCode -ne 0) {
                            $outObj.MetricsError = ((@($cwErr) + @($cwOut)) -join ' ').Trim()
                        } else {
                            $cwData = ConvertFrom-Json -InputObject ((@($cwOut)) -join "`n")
                            foreach ($r in @($cwData.MetricDataResults)) {
                                if (-not $r -or -not $r.Id) { continue }
                                $vals = @($r.Values | Where-Object { $null -ne $_ })
                                if ($vals.Count -eq 0) { continue }
                                if ([string]$r.Id -match '^m(\d+)_(\d+)$') {
                                    $mi = [int]$Matches[1]; $ii = [int]$Matches[2]
                                    if ($ii -lt $ids.Count) {
                                        if ($mi -eq 0) { $metrics[$ids[$ii]].CPU = [math]::Round([double]$vals[0], 0) }
                                        elseif ($mi -eq 1) { $metrics[$ids[$ii]].Connections = [math]::Round([double]$vals[0], 0) }
                                    }
                                }
                            }
                        }
                    } catch {
                        $outObj.MetricsError = "$_"
                    } finally {
                        if ($tmp) { try { [System.IO.File]::Delete($tmp) } catch { $null = $_ } }
                    }
                }
                $outObj.Metrics = $metrics
            }
        } catch {
            $outObj.Ok = $false
            $outObj.Error = "$_"
        }
        return [PSCustomObject]$outObj
    }
    return (Start-BackgroundJob -ScriptBlock $sb -ArgumentList @($prof, $reg, [bool]$WithMetrics, [bool]$MetricsOnly, $idsJson, $key, $startedAt))
}

function Receive-MonitorRefreshJob {
    param($State, $Job, [datetime]$StartedAt, [int]$TimeoutSeconds = 90)
    if (-not $Job) { return [PSCustomObject]@{ Done = $false; Changed = $false } }
    $jState = [string]$Job.State
    if ($jState -in @('NotStarted', 'Running', 'Stopping')) {
        if (((Get-Date) - $StartedAt).TotalSeconds -ge $TimeoutSeconds) {
            Stop-MonitorRefreshJobNoWait -Job $Job
            $State.Refreshing = $false
            $State.LastAttempt = Get-Date
            $State.RefreshError = "refresh timed out at $((Get-Date).ToString('HH:mm:ss'))"
            return [PSCustomObject]@{ Done = $true; Changed = $true }
        }
        return [PSCustomObject]@{ Done = $false; Changed = $false }
    }

    $res = $null
    try { $res = @(Receive-Job -Job $Job -ErrorAction SilentlyContinue) | Select-Object -Last 1 } catch { Write-RdsIgnored $_ }
    try { Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
    $State.Refreshing = $false
    $State.LastAttempt = Get-Date

    if (-not $res -or -not $res.Ok) {
        $State.RefreshError = "refresh failed at $((Get-Date).ToString('HH:mm:ss'))"
        return [PSCustomObject]@{ Done = $true; Changed = $true }
    }
    if (-not $res.MetricsOnly) {
        $list = @($res.Instances | Where-Object { $null -ne $_ })
        $State.Instances = $list
        $State.DataTime = $res.StartedAt
        $State.RefreshError = $null
        if ([string]$res.SessionKey -eq (Get-SessionCacheKey)) {
            $global:RDSInstancesCache = $list
            $global:RDSInstancesCacheTime = $res.StartedAt
            $global:RDSInstancesCacheKey = [string]$res.SessionKey
        }
    }
    if ($res.WithMetrics) {
        $State.Metrics = if ($res.Metrics) { $res.Metrics } else { @{} }
        $State.MetricsError = $res.MetricsError
        $State.MetricsTime = Get-Date
    } elseif (-not $res.MetricsOnly) {
        $State.Metrics = @{}
        $State.MetricsTime = $null
    }
    return [PSCustomObject]@{ Done = $true; Changed = $true }
}

function Monitor-RDS-State {
    $state = New-MonitorState
    # Seed from warm session cache for instant initial paint; background job immediately fetches fresh state.
    if ($global:RDSInstancesCache -and $global:RDSInstancesCacheKey -eq (Get-SessionCacheKey)) {
        $state.Instances = @($global:RDSInstancesCache | Where-Object { $null -ne $_ })
        $state.DataTime = $global:RDSInstancesCacheTime
    }
    $lastW = -1; $lastH = -1
    $dirty = $true
    $refreshJob = $null
    $refreshJobStarted = [datetime]::MinValue
    try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }
    try { Clear-Host } catch { Write-RdsIgnored $_ }

    try {
        while ($true) {
            Clear-MonitorAbandonedJobs

            # --- input FIRST: ESC and filter/navigation keys are processed immediately (0 ms wait) ---
            $hasKey = $false
            try { $hasKey = [Console]::KeyAvailable } catch { $hasKey = $false }
            while ($hasKey) {
                $k = [Console]::ReadKey($true)
                switch (Invoke-MonitorKey -State $state -Key $k) {
                    'Exit'    { return }
                    'Restart' { $global:RestartSessionSelection = $true; return }
                    'Refresh' {
                        if ($refreshJob) {
                            Stop-MonitorRefreshJobNoWait -Job $refreshJob
                            $refreshJob = $null
                            $state.Refreshing = $false
                        }
                        $state.LastAttempt = $null
                    }
                    'Redraw'  { $dirty = $true }
                    'Export'  {
                        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                        Clear-Host
                        $rows = Get-MonitorExportRows -State $state
                        if (@($rows).Count -eq 0) {
                            Write-Host "Nothing to export (no instances in the current view)." -ForegroundColor Yellow
                            Read-Host "Press Enter to return to the monitor..." | Out-Null
                        } else {
                            Export-Report -Data $rows -DefaultFileName "RDS-InstanceState" -SkipPrompt
                        }
                        try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }
                        Clear-Host
                        $dirty = $true
                    }
                }
                try { $hasKey = [Console]::KeyAvailable } catch { $hasKey = $false }
            }

            try { $winHeight = $Host.UI.RawUI.WindowSize.Height } catch { $winHeight = 30 }
            try { $winWidth = $Host.UI.RawUI.WindowSize.Width } catch { $winWidth = 120 }
            if ($winHeight -lt 15) { $winHeight = 15 }
            $showCW = ($winWidth -ge 160)

            # --- harvest finished background refresh (non-blocking) ---
            if ($refreshJob) {
                $hr = Receive-MonitorRefreshJob -State $state -Job $refreshJob -StartedAt $refreshJobStarted
                if ($hr.Done) { $refreshJob = $null }
                if ($hr.Changed) { $dirty = $true }
            }

            # --- data refresh: timer (every 10 s) or columns that just became visible ---
            $refresh = Test-MonitorRefreshDue -State $state
            $metricsOnly = (-not $refresh) -and $showCW -and $null -eq $state.MetricsTime -and @($state.Instances).Count -gt 0
            if (-not $refreshJob -and ($refresh -or $metricsOnly)) {
                if ($global:TEST_RUN_ONCE) {
                    try { [Console]::SetCursorPosition(0, [math]::Max(0, $winHeight - 3)) } catch { Write-RdsIgnored $_ }
                    Update-MonitorData -State $state -WithMetrics:$showCW -MetricsOnly:$metricsOnly
                    $dirty = $true
                } else {
                    $refreshJob = Start-MonitorRefreshJob -State $state -WithMetrics:$showCW -MetricsOnly:$metricsOnly
                    $refreshJobStarted = Get-Date
                    $dirty = $true
                }
            }

            # --- redraw: only when something changed ---
            if ($winWidth -ne $lastW -or $winHeight -ne $lastH) {
                if ($lastW -ge 0) { try { Clear-Host } catch { Write-RdsIgnored $_ } }
                $lastW = $winWidth; $lastH = $winHeight; $dirty = $true
            }
            if ($dirty) {
                $frame = Get-MonitorFrame -State $state -Width $winWidth -Height $winHeight
                try { [Console]::SetCursorPosition(0, 0) } catch { Write-RdsIgnored $_ }
                try { [Console]::Write($frame) } catch { Write-RdsIgnored $_ }
                $dirty = $false
            }

            if ($global:TEST_RUN_ONCE) { break }

            try { if (Invoke-BGWatcherTick) { $dirty = $true } } catch { Write-RdsIgnored $_ }
            Start-Sleep -Milliseconds 30
        }
    } finally {
        if ($refreshJob) { Stop-MonitorRefreshJobNoWait -Job $refreshJob }
        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
    }
}
# ---- SSG-MONITORING tag management ----------------------------------------------------------------
# The tag is only ever switched between ENABLE and DISABLE on instances that already carry it (it is
# never created from scratch). Every change goes through Invoke-AWS-WithRetry (audit + dry-run).

function Get-MonitoringTagValue {
    # Value of SSG-MONITORING in a TagList ($null when the tag is missing).
    param([object[]]$TagList)
    $t = @(@($TagList) | Where-Object { $null -ne $_ -and $_.Key -eq 'SSG-MONITORING' })
    if ($t.Count -eq 0) { return $null }
    $v = [string]$t[0].Value
    if ([string]::IsNullOrEmpty($v)) { return $null }
    return $v
}

function Get-MonitoringTagFreshInstance {
    <#
    .DESCRIPTION
    Re-reads one instance right before its tag is changed, so a stale list can never flip the tag the
    wrong way. Returns @{ Instance = <object or $null>; Gone = <$true when AWS says it does not exist> }.
    A targeted describe is tried first; on any other error the (forced) instance cache is used.
    #>
    param([string]$InstanceId)
    $out = [PSCustomObject]@{ Instance = $null; Gone = $false }
    if ([string]::IsNullOrWhiteSpace($InstanceId)) { return $out }
    try {
        $d = Invoke-AwsJson -Arguments @('rds', 'describe-db-instances', '--db-instance-identifier', $InstanceId, '--profile', $global:AWSProfile)
        if ($d -and $d.DBInstances) { $out.Instance = @($d.DBInstances)[0] }
        if ($out.Instance) { return $out }
    } catch {
        if ((Get-AwsErrorKind $_) -eq 'NotFound') { $out.Gone = $true; return $out }
        Write-Log "Could not re-read '$InstanceId' ($((Get-AwsErrorKind $_))) - using the refreshed instance list." -ForegroundColor DarkGray
    }
    $before = Get-Date
    $inst = Get-CurrentInstanceObject -InstanceId $InstanceId -Force
    # Get-CachedRDSInstances keeps the old list when the refresh fails - that list may be stale, so it is not used
    if ($global:RDSInstancesCacheTime -and $global:RDSInstancesCacheTime -ge $before) { $out.Instance = $inst }
    return $out
}

function Clear-MonitoringTagInstanceCache {
    # OPS-1: Clear-InstanceCache drops the list AND the background warm job (its result predates this change).
    Clear-InstanceCache
}

function Set-RDSMonitoringTag-Interactive {
    if (-not (Assert-WritableProfile 'Changing the SSG-MONITORING tag')) { Read-Host "Press Enter to menu..."; return }

    $instances = @(Get-CachedRDSInstances)
    if ($instances.Count -eq 0) {
        Write-Host "No RDS instances found." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."; return
    }

    $colHeader = Get-AnsiString ("  {0,-45} {1,-10} {2}" -f "Instance", "Monitoring", "Status") -Color White

    $headerBlock = {
        param($SearchString, $TotalItems, $FilteredCount)
        $lines = @(Get-Header-Lines)
        $lines += Get-AnsiString "SSG-MONITORING Tag Management" -Color Yellow
        $lines += "------------------------------------------"
        $lines += Get-AnsiString "Filter: $SearchString" -Color Cyan
        $lines += "------------------------------------------"
        $lines += $colHeader
        $lines += "------------------------------------------"
        return $lines
    }.GetNewClosure()

    $footerBlock = {
        param($MultiSelect)
        return @(Get-AnsiString "UP/DOWN: Navigate  |  SPACE: Toggle  |  ENTER: Confirm  |  F5: Refresh  |  Type: Filter  |  ESC: Back" -Color DarkGray)
    }

    $res = $null
    while ($true) {
        $options = @($instances | ForEach-Object {
            $tagVal   = Get-MonitoringTagValue -TagList $_.TagList
            $tagColor = if ($tagVal -eq "ENABLE") { "Green" } elseif ($tagVal -eq "DISABLE") { "Red" } else { "DarkGray" }
            $tagLabel = if ($tagVal) { $tagVal } else { "---" }
            [PSCustomObject]@{
                Label = ("  {0,-45} {1,-10} {2}" -f $_.DBInstanceIdentifier, $tagLabel, $_.DBInstanceStatus)
                Color = $tagColor
            }
        })

        $raw = Invoke-InteractiveViewportSelection `
            -Items $options `
            -HeaderContent $headerBlock `
            -FooterContent $footerBlock `
            -MultiSelect `
            -ReturnIndex
        $res = Resolve-MenuResult -Result $raw -Count $options.Count -MultiSelect

        if ($res.Action -eq 'Refresh') {
            $instances = @(Get-CachedRDSInstances -Force)
            if ($instances.Count -eq 0) {
                Write-Host "No RDS instances found." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..."; return
            }
            continue
        }
        break
    }

    if ($res.Action -ne 'Selected') { return }   # ESC / F1 (Resolve-MenuResult set the restart flag)
    if ($res.Indices.Count -eq 0) {
        Write-Host "No instances selected." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."; return
    }

    $selected = @($res.Indices | ForEach-Object { $instances[$_] })
    Write-Host ""
    Write-Host "Selected instances:" -ForegroundColor Cyan
    $selected | ForEach-Object { Write-Host "  - $($_.DBInstanceIdentifier)" -ForegroundColor White }
    Write-Host ""

    $actionOptions = @("ENABLE monitoring", "DISABLE monitoring")
    $act = $null
    while ($true) {
        $act = Resolve-MenuResult -Result (Show-Menu -Title "Set SSG-MONITORING tag to:" -Options $actionOptions) -Count $actionOptions.Count
        if ($act.Action -ne 'Refresh') { break }
    }
    if ($act.Action -ne 'Selected') { return }
    $tagValue = if ($act.Index -eq 0) { "ENABLE" } else { "DISABLE" }
    $tagColor = if ($tagValue -eq "ENABLE") { "Green" } else { "DarkYellow" }

    Show-ActionContext
    Write-Host ""
    $confirm = "$(Read-Host "Set SSG-MONITORING=$tagValue on $($selected.Count) instance(s)? (y/N)")".Trim()
    if ($confirm -ne 'y' -and $confirm -ne 'Y') {
        Write-Host "Cancelled." -ForegroundColor Gray
        Read-Host "Press Enter to menu..."; return
    }

    # Re-read the current values once: the list shown may be minutes old.
    $fresh = @{}
    foreach ($i in @(Get-CachedRDSInstances -Force)) { if ($i -and $i.DBInstanceIdentifier) { $fresh[[string]$i.DBInstanceIdentifier] = $i } }

    Write-Host ""
    $verb = if ($global:DryRun) { "[DRY-RUN] Would set" } else { "Setting" }
    Write-Host "$verb SSG-MONITORING=$tagValue on $($selected.Count) instance(s)..." -ForegroundColor $tagColor

    $ok = 0; $fail = 0; $skip = 0; $same = 0; $dry = 0
    foreach ($inst in $selected) {
        $id   = [string]$inst.DBInstanceIdentifier
        $cur  = if ($fresh.ContainsKey($id)) { $fresh[$id] } else { $null }
        if (-not $cur) {
            Write-Host "  SKIP $id - instance not found any more" -ForegroundColor DarkGray
            $skip++; continue
        }
        $arn    = if ($cur.DBInstanceArn) { [string]$cur.DBInstanceArn } else { [string]$inst.DBInstanceArn }
        $tagVal = Get-MonitoringTagValue -TagList $cur.TagList
        if (-not $tagVal) {
            Write-Host "  SKIP $id - tag SSG-MONITORING does not exist" -ForegroundColor DarkGray
            $skip++; continue
        }
        if ($tagVal -eq $tagValue) {
            Write-Host "  SAME $id - already $tagValue" -ForegroundColor DarkGray
            $same++; continue
        }
        try {
            Invoke-AWS-WithRetry -Arguments @(
                "rds", "add-tags-to-resource",
                "--resource-name", $arn,
                "--tags", "Key=SSG-MONITORING,Value=$tagValue",
                "--profile", $global:AWSProfile
            ) | Out-Null
            if ($global:DryRun) {
                Write-Host "  DRY-RUN $id - would change $tagVal -> $tagValue" -ForegroundColor Magenta
                $dry++
            } else {
                Write-Host "  OK   $id ($tagVal -> $tagValue)" -ForegroundColor $tagColor
                $ok++
            }
        } catch {
            Write-Host "  FAIL $id : $($_.Exception.Message)" -ForegroundColor Red
            $fail++
        }
    }

    Write-Host ""
    if ($global:DryRun) {
        Write-Host "Dry-run: $dry would change, $same already $tagValue, $skip skipped, $fail failed. Nothing was changed." -ForegroundColor Magenta
    } else {
        Write-Host "Done: $ok OK, $fail failed, $same already $tagValue, $skip skipped (tag not present / instance gone)." -ForegroundColor $(if ($fail -gt 0) { "Yellow" } else { "Green" })
    }
    Clear-MonitoringTagInstanceCache   # tag values refresh on the next load
    Read-Host "Press Enter to menu..."
}

function Invoke-MonitoringTagToggle {
    <#
    .DESCRIPTION
    Toggles SSG-MONITORING (ENABLE <-> DISABLE) on one instance after a Y/n confirmation.
    The CURRENT value is re-read from AWS first (-TagList is only a fallback hint), so a stale list can
    never flip the tag the wrong way. Returns $true when the tag was changed.
    #>
    param(
        [string]$InstanceId,
        [string]$InstanceArn,
        [object[]]$TagList
    )
    if (-not (Assert-WritableProfile 'Toggling the SSG-MONITORING tag')) {
        Read-Host "  Press Enter to continue..." | Out-Null
        return $false
    }

    $fresh = Get-MonitoringTagFreshInstance -InstanceId $InstanceId
    if ($fresh.Gone) {
        Write-Host "  Instance '$InstanceId' no longer exists - nothing to toggle." -ForegroundColor Yellow
        Read-Host "  Press Enter to continue..." | Out-Null
        return $false
    }
    if (-not $fresh.Instance) {
        Write-Host "  Could not read the current SSG-MONITORING value of '$InstanceId' - not toggling." -ForegroundColor Yellow
        Read-Host "  Press Enter to continue..." | Out-Null
        return $false
    }
    $inst = $fresh.Instance
    if ($inst.DBInstanceArn) { $InstanceArn = [string]$inst.DBInstanceArn }

    $tagVal = Get-MonitoringTagValue -TagList $inst.TagList
    if (-not $tagVal) {
        Write-Host "  SSG-MONITORING tag does not exist on '$InstanceId' - nothing to toggle." -ForegroundColor DarkGray
        Read-Host "  Press Enter to continue..." | Out-Null
        return $false
    }
    $oldHint = Get-MonitoringTagValue -TagList $TagList
    $newVal   = if ($tagVal -eq "ENABLE") { "DISABLE" } else { "ENABLE" }
    $newColor = if ($newVal -eq "ENABLE") { "Green" } else { "DarkYellow" }
    Write-Host ""
    Write-Host "  SSG-MONITORING on $InstanceId  (profile $($global:AWSProfile) [$(Get-ProfileEnvironmentClass)])" -ForegroundColor White
    if ($oldHint -and $oldHint -ne $tagVal) {
        Write-Host "  Note: the value shown earlier ($oldHint) was out of date." -ForegroundColor Yellow
    }
    Write-Host "  Current: $tagVal  ->  New: $newVal" -ForegroundColor $newColor
    if ($global:DryRun) { Write-Host "  DRY-RUN: the command is only printed and audited." -ForegroundColor Magenta }
    if ((Get-ProfileEnvironmentClass) -eq 'PROD') {
        # SEC-10: default is NO on PROD
        $ok = Read-Host "  PROD profile - confirm toggle? [y/N]"
        if ($ok -notmatch '^\s*[yY]') { Write-Host "  Cancelled." -ForegroundColor Gray; return $false }
    } else {
        $ok = Read-Host "  Confirm toggle? [Y/n]"
        if ($ok -match '^\s*[nN]') { Write-Host "  Cancelled." -ForegroundColor Gray; return $false }
    }
    try {
        Invoke-AWS-WithRetry -Arguments @(
            "rds", "add-tags-to-resource",
            "--resource-name", $InstanceArn,
            "--tags", "Key=SSG-MONITORING,Value=$newVal",
            "--profile", $global:AWSProfile
        ) | Out-Null
        if ($global:DryRun) {
            Write-Host "  DRY-RUN: would set SSG-MONITORING = $newVal on $InstanceId (nothing changed)." -ForegroundColor Magenta
            return $false
        }
        Write-Host "  Done: SSG-MONITORING = $newVal on $InstanceId" -ForegroundColor $newColor
        Clear-MonitoringTagInstanceCache
        return $true
    } catch {
        Write-Host "  FAIL: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}
