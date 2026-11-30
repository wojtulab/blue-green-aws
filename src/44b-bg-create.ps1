function Compare-ParameterGroups {
    <#
    .DESCRIPTION
    Shows the parameters that differ between two parameter groups (user-modified on either side,
    compared against the other side's effective value). -Cluster compares DB CLUSTER parameter
    groups (Aurora).
    #>
    param(
        [string]$SourcePG,
        [string]$TargetPG,
        [switch]$Cluster
    )

    Show-Header
    $kind = if ($Cluster) { 'DB cluster parameter groups' } else { 'DB parameter groups' }
    Write-Host "Comparing $kind..." -ForegroundColor Green
    Write-Host "  Source: $SourcePG" -ForegroundColor White
    Write-Host "  Target: $TargetPG" -ForegroundColor White
    Write-Host ""

    if ([string]::IsNullOrWhiteSpace($SourcePG) -or [string]::IsNullOrWhiteSpace($TargetPG)) {
        Write-Host "Both parameter group names are required." -ForegroundColor Yellow
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    try {
        $srcParams = Get-ParamGroupEffectiveParameters -Name $SourcePG -Cluster:$Cluster
        $tgtParams = if ($TargetPG -eq $SourcePG) { $srcParams } else { Get-ParamGroupEffectiveParameters -Name $TargetPG -Cluster:$Cluster }
    } catch {
        $kindErr = Get-AwsErrorKind $_
        Write-Host "Error reading parameter groups ($kindErr): $($_.Exception.Message)" -ForegroundColor Red
        if ($kindErr -eq 'NotFound' -and -not $Cluster) {
            Write-Host "Tip: Aurora clusters use DB CLUSTER parameter groups (compare them with -Cluster)." -ForegroundColor DarkGray
        }
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    $diffs = @(Get-ParamGroupDiff -SourceParams $srcParams -TargetParams $tgtParams)
    $userCount = @($srcParams.Values | Where-Object { $_.Source -eq 'user' }).Count + @($tgtParams.Values | Where-Object { $_.Source -eq 'user' }).Count

    if ($diffs.Count -eq 0) {
        Write-Host "No differences found ($userCount user-modified parameter(s) checked against the effective values, case-sensitive)." -ForegroundColor Green
        Read-Host "Press Enter to continue..." | Out-Null
        return
    }

    $fit = { param($s, $w) $t = [string]$s; if ($t.Length -gt $w) { $t.Substring(0, $w - 2) + '..' } else { $t } }
    Write-Host "Found $($diffs.Count) difference(s) (values compared case-sensitively):" -ForegroundColor Yellow
    Write-Host ('-' * 120)
    Write-Host ("{0,-40} {1,-39} {2,-39}" -f "Parameter", (& $fit "Source ($SourcePG)" 39), (& $fit "Target ($TargetPG)" 39)) -ForegroundColor White
    Write-Host ('-' * 120) -ForegroundColor Gray
    foreach ($d in $diffs) {
        Write-Host ("{0,-40} {1,-39} {2,-39}" -f (& $fit $d.Parameter 40), (& $fit $d.Source 39), (& $fit $d.Target 39)) -ForegroundColor Cyan
    }
    Write-Host ('-' * 120)
    Write-Host "Values in parentheses are not set in the group itself: (engine-default: X) / (system: X) = effective default, (not set) = no value." -ForegroundColor DarkGray

    Export-Report -Data $diffs -DefaultFileName "PG-Compare-$SourcePG-vs-$TargetPG"
}
