# Get-ProfileColor lives in 04-Core-Guards.ps1 (fail-safe environment classification).

function global:Get-Header-Lines {
    param(
        [int]$Width = 0
    )
    if ($Width -le 0) {
        try { $Width = $Host.UI.RawUI.WindowSize.Width } catch { $Width = 120 }
    }
    $lines = @()

    $lines += Pad-Line (Get-AnsiString "==========================================" -Color Cyan) $Width
    $lines += Pad-Line (Get-AnsiString "   AWS RDS BLUE/GREEN DEPLOYMENT TOOL     " -Color Cyan) $Width
    # PS-8: the background watcher cannot see the deployments (session expired, no network)
    if ($script:BGWatcherBlindSince) {
        $lines += Pad-Line (Get-AnsiString ("   WATCHER BLIND since " + $script:BGWatcherBlindSince.ToString('HH:mm') + " - deployment alerts are not coming (log in again)") -Color Red) $Width
    }
    if ($global:DryRun) {
        $lines += Pad-Line (Get-AnsiString "   *** DRY-RUN MODE: changes are only printed and audited ***" -Color Magenta) $Width
    }

    if ($global:AWSProfile) {
        $profileStr = "   PROFILE: $global:AWSProfile (SSO)"

        $line = ""

        $meta = Get-ProfileMetadata -ProfileName $global:AWSProfile
        $envStr = if ($meta -and $meta['Env']) { $meta['Env'] } else { "?" }
        $typeStr = if ($meta -and $meta['Type']) { $meta['Type'] } else { "?" }
        $cls = Get-ProfileEnvironmentClass
        $warnStr = " [ $envStr / $typeStr -> $cls ]"
        $warnColor = Get-EnvironmentClassColor -Class $cls

        # Combine parts manually to preserve colors in one line
        $part1 = Get-AnsiString $profileStr -Color Magenta
        $part2 = Get-AnsiString $warnStr -Color $warnColor
        $line = "$part1$part2"
        $lines += Pad-Line $line $Width

        $acct = if ($global:AWSAccountId) { $global:AWSAccountId } else { "?" }
        $region = Get-EffectiveRegion
        $regionStr = if ($region) { $region } else { "?" }
        if ($global:AWSRegion) { $regionStr += " (override)" }
        $lines += Pad-Line (Get-AnsiString "   ACCOUNT: $acct | REGION: $regionStr" -Color Magenta) $Width
        # Small hint while tracked deployments wait for a notification (mtime-cached to avoid parsing JSON on every keypress).
        try {
            $cfgStamp = if ($global:NotificationConfigPath -and (Test-Path -LiteralPath $global:NotificationConfigPath)) { (Get-Item -LiteralPath $global:NotificationConfigPath).LastWriteTimeUtc.Ticks } else { -1 }
            $trkStamp = if ($global:TrackedDeploymentsPath -and (Test-Path -LiteralPath $global:TrackedDeploymentsPath)) { (Get-Item -LiteralPath $global:TrackedDeploymentsPath).LastWriteTimeUtc.Ticks } else { -1 }
            $rrDir = if ($global:TrackedDeploymentsPath) { Join-Path (Split-Path -Parent $global:TrackedDeploymentsPath) 'read_replicas' } else { '' }
            $rrStamp = -1
            $rrFiles = @()
            if ($rrDir -and (Test-Path -LiteralPath $rrDir)) {
                $rrFiles = @(Get-ChildItem -LiteralPath $rrDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
                $rrStamp = $rrFiles.Count
                foreach ($rf in $rrFiles) { $rrStamp = "$rrStamp|$($rf.Name):$($rf.LastWriteTimeUtc.Ticks)" }
            }
            $cacheKey = "$($global:NotificationConfigPath)|$cfgStamp|$($global:TrackedDeploymentsPath)|$trkStamp|$rrStamp|$($global:AWSProfile)"
            if (-not $script:HeaderNotifyCache -or $script:HeaderNotifyCache.Key -ne $cacheKey) {
                $cfgN = Get-BGNotificationConfig
                $allTracked = @(Get-TrackedBGDeployments)
                $nActive = @($allTracked | Where-Object { -not (ConvertTo-BGTrackerBool $_.Notified) }).Count
                $nStopPending = @($allTracked | Where-Object {
                    $_ -and $_.PSObject.Properties['Kind'] -and [string]$_.Kind -eq 'ENGINE_UPGRADE' -and
                    [string]$_.Status -eq 'UPGRADE_COMPLETED' -and
                    [string]$_.Profile -eq [string]$global:AWSProfile -and
                    $_.PSObject.Properties['WasStopped'] -and (ConvertTo-BGTrackerBool $_.WasStopped) -and
                    -not ($_.PSObject.Properties['StopPrompted'] -and (ConvertTo-BGTrackerBool $_.StopPrompted))
                }).Count
                $nRrPending = 0
                $nRrAwaitCfg = 0
                foreach ($rf in $rrFiles) {
                    try {
                        $rrObj = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($rf.FullName, [System.Text.Encoding]::UTF8))
                        if ($rrObj -and [string]$rrObj.Profile -eq [string]$global:AWSProfile) {
                            $rrSt = [string]$rrObj.Status
                            if ($rrSt -eq 'DELETED_PRE_BG') {
                                $nRrPending++
                            } elseif ($rrSt -eq 'AWAITING_POST_MODIFY' -or ($rrSt -eq 'COMPLETED' -and $rrObj.PSObject.Properties['PostModifyPending'] -and [bool]$rrObj.PostModifyPending)) {
                                $nRrAwaitCfg++
                            }
                        }
                    } catch { Write-RdsIgnored $_ }
                }
                $how = @(@($(if ($cfgN.EnableDesktopToast) { 'toast' }), $(if ($cfgN.EnableSound) { 'sound' })) | Where-Object { $_ }) -join '+'
                if (-not $how) { $how = 'log only' }
                $script:HeaderNotifyCache = @{ Key = $cacheKey; Active = $nActive; StopPending = $nStopPending; RrPending = $nRrPending; RrAwaitCfg = $nRrAwaitCfg; How = $how }
            }
            if ($script:HeaderNotifyCache.Active -gt 0) {
                $lines += Pad-Line (Get-AnsiString "   notify: $($script:HeaderNotifyCache.Active) tracked ($($script:HeaderNotifyCache.How))" -Color DarkGray) $Width
            }
            if ($script:HeaderNotifyCache.StopPending -gt 0) {
                $lines += Pad-Line (Get-AnsiString "   STOP PENDING: $($script:HeaderNotifyCache.StopPending) upgraded DB(s) were STOPPED before - return to menu to stop" -Color Yellow) $Width
            }
            if ($script:HeaderNotifyCache.RrPending -gt 0) {
                $lines += Pad-Line (Get-AnsiString "   RR PENDING: $($script:HeaderNotifyCache.RrPending) deleted read replica(s) saved for recreate (RDS -> Recreate Saved Read Replica)" -Color Yellow) $Width
            }
            if ($script:HeaderNotifyCache.RrAwaitCfg -gt 0) {
                $lines += Pad-Line (Get-AnsiString "   RR CONFIG: $($script:HeaderNotifyCache.RrAwaitCfg) read replica(s) awaiting post-create modify (RDS -> Recreate Saved Read Replica)" -Color Cyan) $Width
            }
        } catch { Write-RdsIgnored $_ }
    }
    if ($global:SelectedInstance) {
        $lines += Pad-Line (Get-AnsiString "   ACTIVE INSTANCE: $($global:SelectedInstance.DBInstanceIdentifier)" -Color Green) $Width
    }
    $lines += Pad-Line (Get-AnsiString "==========================================" -Color Cyan) $Width

    return $lines
}

function global:Show-Header {
    Clear-Host
    $lines = Get-Header-Lines
    foreach ($line in $lines) {
        [Console]::WriteLine($line)
    }
}

# --- MENU RESULT CODES ---
# Invoke-InteractiveViewportSelection / Show-Menu return either a selection or one of these signals.
# NEVER index an array with a menu result before checking it: $list[-98] silently picks an element
# counted from the END of the list. Use Resolve-MenuResult.
$script:MenuCancel  = -1    # ESC / q
function global:Get-MenuCode {
    # Raw key codes returned by the menu: -98 = F5 (refresh), -99 = F1 (back to client/profile selection; also sets $global:RestartSessionSelection)
    param([Parameter(Mandatory = $true)][ValidateSet('Refresh', 'Restart')][string]$Name)
    switch ($Name) { 'Refresh' { return -98 } 'Restart' { return -99 } }
}

function global:Resolve-MenuResult {
    <#
    .DESCRIPTION
    Normalises a Show-Menu / Invoke-InteractiveViewportSelection result.
    Returns [PSCustomObject]@{ Action; Index; Indices }:
      Action  = 'Selected' | 'Cancel' | 'Refresh' | 'Restart'
      Index   = the selected index (single-select) or -1
      Indices = int[] of selected indices (multi-select; empty array when nothing ticked)
    -Count is the number of options: indices outside 0..Count-1 are treated as Cancel.
    -ExcludeLast N treats the last N options (e.g. a trailing "Cancel"/"Back" entry) as Cancel.
    On Restart it also sets $global:RestartSessionSelection = $true.

    Typical use:
        $r = Resolve-MenuResult -Result (Show-Menu ...) -Count $options.Count -ExcludeLast 1
        if ($r.Action -eq 'Refresh') { <re-fetch>; continue }
        if ($r.Action -ne 'Selected') { return }
        $item = $items[$r.Index]
    #>
    param(
        $Result,
        [Parameter(Mandatory = $true)][int]$Count,
        [int]$ExcludeLast = 0,
        [switch]$MultiSelect
    )
    $out = [PSCustomObject]@{ Action = 'Cancel'; Index = -1; Indices = [int[]]@() }
    if ($null -eq $Result) { return $out }

    # A scalar number (or numeric string) is either a single-select index or a signal (-1/-98/-99).
    if ($Result -is [string] -and $Result -match '^\s*-?\d+\s*$') { $Result = [int]$Result }
    $isSignal = ($Result -is [int] -or $Result -is [long])
    if ($isSignal) {
        $v = [int]$Result
        if ($v -eq (Get-MenuCode -Name Refresh)) { $out.Action = 'Refresh'; return $out }
        if ($v -eq (Get-MenuCode -Name Restart)) { $global:RestartSessionSelection = $true; $out.Action = 'Restart'; return $out }
        if ($v -ge 0 -and $v -lt ($Count - $ExcludeLast)) {   # (multi-select: an unwrapped one-item array)
            $out.Action = 'Selected'; $out.Index = $v; $out.Indices = [int[]]@($v)
        }
        return $out
    }

    # Multi-select returns an array (possibly empty). Keep only valid indices.
    $valid = @(@($Result) | Where-Object { ($_ -is [int] -or $_ -is [long]) -and $_ -ge 0 -and $_ -lt ($Count - $ExcludeLast) } | ForEach-Object { [int]$_ })
    $out.Action = 'Selected'
    $out.Indices = [int[]]$valid
    if ($valid.Count -gt 0) { $out.Index = $valid[0] }
    return $out
}

function global:Show-Menu {
    param (
        [string]$Title,
        [object[]]$Options,
        [switch]$EnableFilter,
        [switch]$MultiSelect,
        [int]$MaxSelectionCount = 0,
        [int[]]$InitialSelection = @()
    )

    # Bridge Show-Menu to Invoke-InteractiveViewportSelection
    # Since Show-Menu returns Index (or Indices), we use -ReturnIndex switch.

    # We need to make sure $Title is captured.
    $capturedTitle = $Title
    $capturedEnable = $EnableFilter

    $headerLogic = {
        param($SearchString, $TotalItems, $FilteredCount)
        $lines = @(Get-Header-Lines)
        if (![string]::IsNullOrEmpty($capturedTitle)) {
            $lines += Get-AnsiString "$capturedTitle" -Color Yellow
            $lines += "------------------------------------------"
        }
        # The filter line is always shown once something was typed (typing filters every menu)
        if ($capturedEnable -or -not [string]::IsNullOrEmpty($SearchString)) {
            $lines += Get-AnsiString "Filter: $SearchString" -Color Cyan
            $lines += "------------------------------------------"
        }
        return $lines
    }.GetNewClosure()

    # Footer logic
    $capturedMaxSel = $MaxSelectionCount
    $footerLogic = {
        param($MultiSelect)
        $lines = @()
        # Data age (only for data of the CURRENT profile/region) + F3 hint
        if ($global:AWSProfile) {
            $parts = @()
            if ($global:RDSInstancesCacheTime -and $global:RDSInstancesCacheKey -eq (Get-SessionCacheKey)) {
                $age = [math]::Round(((Get-Date) - $global:RDSInstancesCacheTime).TotalSeconds)
                $parts += "Data age: ${age}s"
                $parts += "F5 to refresh"
            }
            $parts += "F3 AWS web"
            $parts += "F1 Change client"
            $lines += Get-AnsiString ($parts -join ' | ') -Color DarkGray
        }
        if ($MultiSelect -and $capturedMaxSel -eq 1) {
            $lines += Get-AnsiString "UP/DOWN/PgUp/PgDn: Navigate | ENTER/SPACE: Select | Type to Filter | ESC: Back" -Color DarkGray
        } elseif ($MultiSelect) {
            $lines += Get-AnsiString "UP/DOWN/PgUp/PgDn: Navigate | SPACE: Toggle | Ctrl+A: All shown | ENTER: Confirm (none ticked = highlighted) | Type to Filter | ESC: Back" -Color DarkGray
        } elseif ($capturedEnable) {
            $lines += Get-AnsiString "UP/DOWN/PgUp/PgDn: Navigate | ENTER: Select | Type to Filter | ESC: Back" -Color DarkGray
        } else {
            $lines += Get-AnsiString "UP/DOWN: Navigate | ENTER: Select | ESC/q: Back" -Color DarkGray
        }
        return $lines
    }.GetNewClosure()

    return Invoke-InteractiveViewportSelection -Items $Options `
        -HeaderContent $headerLogic `
        -FooterContent $footerLogic `
        -MultiSelect:$MultiSelect `
        -MaxSelectionCount $MaxSelectionCount `
        -InitialSelection $InitialSelection `
        -QuitOnQ:(-not $EnableFilter) `
        -ReturnIndex
}

function Get-Instance-BG-Role {
    param (
        [string]$InstanceIdentifier,
        [array]$BGDeployments
    )
    if (!$BGDeployments) { return $null }

    foreach ($bg in $BGDeployments) {
        # Source and Target are ARNs (e.g. arn:aws:rds:us-east-1:123456789012:db:my-db-instance)
        # We match against the end of the ARN to support standard RDS identifiers
        if ($bg.Source -match ":db:$InstanceIdentifier$") { return "Blue (Source)" }

        # Target is also an ARN
        if ($bg.Target -match ":db:$InstanceIdentifier$") { return "Green (Target)" }
    }
    return $null
}

function global:Invoke-InteractiveViewportSelection {
    param (
        [Parameter(Mandatory=$true)] [System.Collections.IList]$Items,
        [scriptblock]$HeaderContent, # Should return string array
        [scriptblock]$FooterContent, # Should return string array
        [string[]]$FilterProperties, # If null, filter on ToString or Label
        [switch]$MultiSelect,
        [int]$MaxSelectionCount = 0,
        [int[]]$InitialSelection = @(),
        [switch]$QuitOnQ,      # 'q' (with an empty filter) cancels - used by menus without a filter box
        [switch]$ReturnIndex
    )

    # Initialize State
    $searchString = ""
    $currentIndex = 0
    $windowStart = 0
    $spaceToggled = $false

    # Store indices of selected items (Hash Set for O(1) lookup)
    $selectedIndices = New-Object System.Collections.Generic.HashSet[int]
    if ($InitialSelection) {
        foreach ($idx in $InitialSelection) {
            if ($idx -ge 0 -and $idx -lt $Items.Count) {
                [void]$selectedIndices.Add($idx)
            }
        }
        if ($selectedIndices.Count -gt 0) {
            $firstSel = $InitialSelection[0]
            if ($firstSel -ge 0 -and $firstSel -lt $Items.Count) {
                $currentIndex = $firstSel
            }
        }
    }

    # Hide cursor
    try { [Console]::CursorVisible = $false } catch { Write-RdsIgnored $_ }

    # Initialize StringBuilder for Double Buffering
    $sb = [System.Text.StringBuilder]::new()

    try {
    while ($true) {
        # 1. Filter Data
        $wrappedItems = New-Object System.Collections.Generic.List[psobject]
        for ($i = 0; $i -lt $Items.Count; $i++) {
            $item = $Items[$i]
            $label = if ($item -is [string]) { $item }
                     elseif ($item.PSObject.Properties['Label']) { $item.Label }
                     elseif ($item.DBInstanceIdentifier) { "$($item.DBInstanceIdentifier) ($($item.Engine))" }
                     else { $item.ToString() }

            $match = $true
            if (![string]::IsNullOrEmpty($searchString)) {
                if ($FilterProperties) {
                    $match = $false
                    foreach ($prop in $FilterProperties) {
                        if ("$($item.$prop)".IndexOf($searchString, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $match = $true; break }
                    }
                } else {
                    if ("$label".IndexOf($searchString, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $match = $false }
                }
            }

            if ($match) {
                $wrappedItems.Add([PSCustomObject]@{ OriginalIndex = $i; Item = $item; Label = $label; Color = $item.Color })
            }
        }

        # 2. Boundary Checks
        if ($wrappedItems.Count -eq 0) {
            $currentIndex = 0
        } elseif ($currentIndex -ge $wrappedItems.Count) {
            $currentIndex = $wrappedItems.Count - 1
        }
        if ($currentIndex -lt 0) { $currentIndex = 0 }

        # Scroll Logic
        try { $winHeight = $Host.UI.RawUI.WindowSize.Height } catch { $winHeight = 24 }
        try { $winWidth = $Host.UI.RawUI.WindowSize.Width } catch { $winWidth = 80 }

        # Header and footer are evaluated first: the viewport gets exactly the rows that are left,
        # so the frame never exceeds the window (no scroll on every key, header stays visible).
        if ($HeaderContent) {
            $headerLines = @(& $HeaderContent -SearchString $searchString -TotalItems $Items.Count -FilteredCount $wrappedItems.Count)
        } else {
            $headerLines = @(
                (Get-AnsiString "--- Select Item ---" -Color Cyan),
                (Get-AnsiString "Filter: $searchString" -Color Yellow),
                "----------------------------------------"
            )
        }
        if ($FooterContent) {
            $footerLines = @(& $FooterContent -MultiSelect $MultiSelect)
        } elseif ($MultiSelect) {
            $footerLines = @(Get-AnsiString "UP/DOWN: Navigate | SPACE: Toggle | Ctrl+A: All shown | ENTER: Confirm | Type to Filter" -Color Gray)
        } else {
            $footerLines = @(Get-AnsiString "UP/DOWN: Navigate | ENTER: Select | Type to Filter | ESC: Cancel" -Color Gray)
        }
        $reservedLines = $headerLines.Count + $footerLines.Count + 2   # + separator + last row kept free
        $viewportHeight = $winHeight - $reservedLines
        if ($viewportHeight -lt 3) { $viewportHeight = 3 }

        if ($currentIndex -lt $windowStart) {
            $windowStart = $currentIndex
        } elseif ($currentIndex -ge ($windowStart + $viewportHeight)) {
            $windowStart = $currentIndex - $viewportHeight + 1
        }
        if ($wrappedItems.Count -lt $viewportHeight) { $windowStart = 0 }

        # 3. Render to Buffer
        [void]$sb.Clear()
        try { [Console]::SetCursorPosition(0, 0) } catch { Write-RdsIgnored $_ }

        foreach ($l in $headerLines) {
            [void]$sb.AppendLine((Pad-Line $l $winWidth))
        }

        # Render Viewport
        $endRow = $windowStart + $viewportHeight - 1
        if ($endRow -ge $wrappedItems.Count) { $endRow = $wrappedItems.Count - 1 }

        if ($wrappedItems.Count -eq 0) {
            [void]$sb.AppendLine((Pad-Line (Get-AnsiString "   (No matches)" -Color DarkGray) $winWidth))
        } else {
            for ($i = $windowStart; $i -le $endRow; $i++) {
                $wItem = $wrappedItems[$i]
                $isHighlighted = ($i -eq $currentIndex)
                $isSelected = $selectedIndices.Contains($wItem.OriginalIndex)

                $prefix = if ($MultiSelect) {
                    if ($isSelected) { "[*] " } else { "[ ] " }
                } else {
                    if ($isHighlighted) { "-> " } else { "   " }
                }

                $rawLabel = "$prefix$($wItem.Label)"
                if ($rawLabel.Length -gt $winWidth) {
                    $rawLabel = $rawLabel.Substring(0, $winWidth - 1)
                }

                # Colors
                $fg = "Gray"
                if ($wItem.Color) { $fg = $wItem.Color }

                if ($isHighlighted) {
                    # Black FG on Bright Cyan BG for high contrast across terminal themes
                    $fgCode = "$($global:ESC)[30m"
                    $bgCode = "$($global:ESC)[106m"
                    $lineAnsi = "$fgCode$bgCode$rawLabel$($global:ANSI.Reset)"
                } elseif ($isSelected) {
                    if ($wItem.Color) {
                        if ($wItem.Color -eq "Green") {
                            $lineAnsi = Get-AnsiString $rawLabel -Color "Green"
                        } elseif ($MultiSelect) {
                            $prefixAnsi = Get-AnsiString $prefix -Color "Green"
                            $textPart = if ($rawLabel.Length -gt $prefix.Length) { $rawLabel.Substring($prefix.Length) } else { "" }
                            $textColor = if ($wItem.Color -eq "Gray") { "White" } else { $wItem.Color }
                            $textAnsi = Get-AnsiString $textPart -Color $textColor
                            $lineAnsi = "$prefixAnsi$textAnsi"
                        } else {
                            $lineAnsi = Get-AnsiString $rawLabel -Color $wItem.Color
                        }
                    } else {
                        $lineAnsi = Get-AnsiString $rawLabel -Color "Green"
                    }
                } else {
                    $lineAnsi = Get-AnsiString $rawLabel -Color $fg
                }
                # Optional yellow tag after the label (not part of the label: the filter does not search it)
                if ($wItem.Item.Badge) { $lineAnsi += ' ' + (Get-AnsiString "$($wItem.Item.Badge)" -Color Yellow) }

                [void]$sb.AppendLine((Pad-Line $lineAnsi $winWidth))
            }
        }

        # Fill remaining lines
        $linesPrinted = if ($wrappedItems.Count -gt 0) { $endRow - $windowStart + 1 } else { 1 }
        $remaining = $viewportHeight - $linesPrinted
        if ($remaining -gt 0) {
            for ($k = 0; $k -lt $remaining; $k++) {
                [void]$sb.AppendLine((Pad-Line "" $winWidth))
            }
        }

        [void]$sb.AppendLine((Pad-Line (Get-AnsiString "----------------------------------------" -Color DarkGray) $winWidth))

        foreach ($l in $footerLines) {
            [void]$sb.AppendLine((Pad-Line $l $winWidth))
        }
        # Erase whatever a taller previous frame left below (replaces the old blank-line padding)
        [void]$sb.Append("$($global:ESC)[J")

        # 4. Flush and Write Buffer
        try { [Console]::Write($sb.ToString()) } catch { Write-RdsIgnored $_ }

        # 5. Input Handling Loop
        $redraw = $false
        while (-not [Console]::KeyAvailable) {
            Start-Sleep -Milliseconds 50
            # A newer published version was just found in the background: draw the menu again to show its badge
            if (Receive-UpdateCheck) { $redraw = $true; break }
            # Background deployment watcher: non-blocking, interval-throttled (see 05-Notifications.ps1)
            try { Invoke-BGWatcherTick } catch { Write-RdsIgnored $_ }
            if ($global:InTopLevelMenu -and $global:BGUpgradeStopPromptPending) {
                try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                return (Get-MenuCode 'Refresh')
            }
        }
        if ($redraw) { continue }

        try {
            $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        } catch {
            Start-Sleep -Seconds 1
            return -1
        }

        switch ($key.VirtualKeyCode) {
            27 { # Escape
                try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                if ($ReturnIndex) { return -1 } else { return $null }
            }
            13 { # Enter
                if ($MultiSelect) {
                    try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                    # nothing ticked = the highlighted row (one item needs no SPACE)
                    if ($wrappedItems.Count -gt 0 -and ($selectedIndices.Count -eq 0 -or ($MaxSelectionCount -eq 1 -and -not $spaceToggled))) {
                        $res = @([int]$wrappedItems[$currentIndex].OriginalIndex)
                        return ,$res
                    }
                    $res = @($selectedIndices)
                    return ,$res
                } else {
                    if ($wrappedItems.Count -gt 0) {
                        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                        $sel = $wrappedItems[$currentIndex]
                        if ($ReturnIndex) { return $sel.OriginalIndex }
                        else { return $sel.Item }
                    }
                }
            }
            32 { # Space
                if ($MultiSelect -and $wrappedItems.Count -gt 0) {
                    $spaceToggled = $true
                    $sel = $wrappedItems[$currentIndex]
                    $oid = $sel.OriginalIndex
                    if ($selectedIndices.Contains($oid)) {
                        $selectedIndices.Remove($oid) | Out-Null
                    } else {
                        if ($MaxSelectionCount -gt 0 -and $selectedIndices.Count -ge $MaxSelectionCount) {
                            if ($MaxSelectionCount -eq 1) {
                                $selectedIndices.Clear()
                                $selectedIndices.Add($oid) | Out-Null
                            }
                        } else {
                            $selectedIndices.Add($oid) | Out-Null
                        }
                    }
                } elseif (-not $MultiSelect -and $EnableFilter) {
                    $searchString += ' '
                    $currentIndex = 0
                    $windowStart = 0
                }
            }
            38 { # Up
                if ($currentIndex -gt 0) { $currentIndex-- }
                elseif ($currentIndex -eq 0 -and $wrappedItems.Count -gt 0) { $currentIndex = $wrappedItems.Count - 1 }
            }
            40 { # Down
                if ($currentIndex -lt $wrappedItems.Count - 1) { $currentIndex++ }
                elseif ($currentIndex -eq $wrappedItems.Count - 1) { $currentIndex = 0 }
            }
            8 { # Backspace
                if ($searchString.Length -gt 0) {
                    $searchString = $searchString.Substring(0, $searchString.Length - 1)
                    $currentIndex = 0
                    $windowStart = 0
                }
            }
            112 { # F1
                 if ($ReturnIndex) {
                     $global:RestartSessionSelection = $true
                     return -99
                 }
            }
            114 { # F3: AWS access portal in the default browser (the menu stays as it is)
                [void](Open-AwsWebPortal)
            }
            116 { # F5
                try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                return -98 # Signal Refresh
            }
            33 { # PageUp
                $currentIndex = [math]::Max(0, $currentIndex - $viewportHeight)
            }
            34 { # PageDown
                if ($wrappedItems.Count -gt 0) { $currentIndex = [math]::Min($wrappedItems.Count - 1, $currentIndex + $viewportHeight) }
            }
            36 { # Home
                $currentIndex = 0
            }
            35 { # End
                if ($wrappedItems.Count -gt 0) { $currentIndex = $wrappedItems.Count - 1 }
            }
            Default {
                $char = $key.Character
                if ($MultiSelect -and $MaxSelectionCount -eq 0 -and [int]$char -eq 1) {
                    # Ctrl+A: tick every row the filter shows; when all of them are ticked already, untick them
                    $vis = @($wrappedItems | ForEach-Object { [int]$_.OriginalIndex })
                    $allOn = @($vis | Where-Object { -not $selectedIndices.Contains($_) }).Count -eq 0
                    foreach ($v in $vis) { if ($allOn) { [void]$selectedIndices.Remove($v) } else { [void]$selectedIndices.Add($v) } }
                    $spaceToggled = $true
                    continue
                }
                if ($QuitOnQ -and $searchString.Length -eq 0 -and ($char -eq 'q' -or $char -eq 'Q')) {
                    try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
                    if ($ReturnIndex) { return -1 } else { return $null }
                }
                if (![char]::IsControl($char)) {
                    $searchString += $char
                    $currentIndex = 0
                    $windowStart = 0
                }
            }
        }
    }
    } finally {
        # F1, Ctrl+C and exceptions leave here too - never leave the cursor hidden
        try { [Console]::CursorVisible = $true } catch { Write-RdsIgnored $_ }
    }
}

