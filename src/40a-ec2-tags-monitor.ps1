function Monitor-RDS-State {
    $state = New-MonitorState
    $lastW = -1; $lastH = -1
    $dirty = $true
    try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }
    try { Clear-Host } catch { Write-RdsIgnored $_ }

    try {
        while ($true) {
            try { $winHeight = $Host.UI.RawUI.WindowSize.Height } catch { $winHeight = 30 }
            try { $winWidth = $Host.UI.RawUI.WindowSize.Width } catch { $winWidth = 120 }
            if ($winHeight -lt 15) { $winHeight = 15 }
            $showCW = ($winWidth -ge 160)

            # --- data refresh: timer (every 10 s) or columns that just became visible ---
            $refresh = Test-MonitorRefreshDue -State $state
            $metricsOnly = (-not $refresh) -and $showCW -and $null -eq $state.MetricsTime -and @($state.Instances).Count -gt 0
            if ($refresh -or $metricsOnly) {
                # Cache/log messages go to the line above the footer so they never scroll the frame
                try { [Console]::SetCursorPosition(0, [math]::Max(0, $winHeight - 3)) } catch { Write-RdsIgnored $_ }
                Update-MonitorData -State $state -WithMetrics:$showCW -MetricsOnly:$metricsOnly
                $scrolled = $false
                try { $scrolled = ([Console]::CursorTop -ge $winHeight - 1) -or ([Console]::WindowTop -ne 0) } catch { Write-RdsIgnored $_ }
                if ($scrolled) { try { Clear-Host } catch { Write-RdsIgnored $_ } }
                $dirty = $true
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

            # --- input: keys only change in-memory state ---
            $hasKey = $false
            try { $hasKey = [Console]::KeyAvailable } catch { $hasKey = $false }
            if (-not $hasKey) { Start-Sleep -Milliseconds 100; continue }
            $k = [Console]::ReadKey($true)
            switch (Invoke-MonitorKey -State $state -Key $k) {
                'Exit'    { return }
                'Restart' { $global:RestartSessionSelection = $true; return }
                'Refresh' { $state.LastAttempt = $null }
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
        }
    } finally {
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
            $tagStr   = Get-AnsiString ("{0,-10}" -f $tagLabel) -Color $tagColor
            $status   = Get-AnsiString "$($_.DBInstanceStatus)" -Color $(if ($_.DBInstanceStatus -eq "available") { "Green" } elseif ($_.DBInstanceStatus -match "stop") { "DarkYellow" } else { "Yellow" })
            "  {0,-45} {1} {2}" -f $_.DBInstanceIdentifier, $tagStr, $status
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
