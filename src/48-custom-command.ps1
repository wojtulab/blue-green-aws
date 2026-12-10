# --- RUN CUSTOM AWS COMMAND (SAFE DIRECT AWS CLI EXECUTION WITH AUDIT & GUARDS) ---

$script:CustomAwsCommandHistory = New-Object System.Collections.Generic.List[string]

function global:Split-CustomAwsCommandLine {
    <#
    .DESCRIPTION
    Tokenizes a user-entered AWS CLI command line into an argument array without shell interpolation.
    Supports single and double quotes, strips a leading 'aws' / 'aws.exe' token, and rejects
    unclosed quotes or shell chaining operators.
    #>
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return @() }
    $s = $CommandLine.Trim()

    $tokens = New-Object System.Collections.Generic.List[string]
    $cur = New-Object System.Text.StringBuilder
    $quote = [char]0
    $hasToken = $false

    for ($i = 0; $i -lt $s.Length; $i++) {
        $ch = $s[$i]
        if ($quote -ne [char]0) {
            if ($ch -eq '\' -and $quote -eq '"' -and ($i + 1) -lt $s.Length -and $s[$i + 1] -in @('"', '\')) {
                [void]$cur.Append($s[$i + 1])
                $i++
            } elseif ($ch -eq $quote) {
                $quote = [char]0
            } else {
                [void]$cur.Append($ch)
            }
            continue
        }

        if ($ch -eq '"' -or $ch -eq "'") {
            $quote = $ch
            $hasToken = $true
            continue
        }
        if ([char]::IsWhiteSpace($ch)) {
            if ($hasToken) {
                $tokens.Add($cur.ToString())
                [void]$cur.Clear()
                $hasToken = $false
            }
            continue
        }
        [void]$cur.Append($ch)
        $hasToken = $true
    }

    if ($quote -ne [char]0) {
        throw "Unclosed quote ($quote) in command line."
    }
    if ($hasToken) {
        $tokens.Add($cur.ToString())
    }

    $arr = $tokens.ToArray()
    if ($arr.Count -gt 0 -and ($arr[0] -ieq 'aws' -or $arr[0] -ieq 'aws.exe')) {
        $arr = if ($arr.Count -gt 1) { @($arr[1..($arr.Count - 1)]) } else { @() }
    }
    foreach ($t in $arr) {
        if ($t -in @('|', '||', '&&', ';', '>', '>>', '<')) {
            throw "Shell operator '$t' is not supported - enter a single AWS CLI command only."
        }
    }
    return $arr
}

function global:Resolve-CustomAwsCommandArguments {
    <#
    .DESCRIPTION
    Normalizes parsed AWS CLI arguments: injects active --profile and --region if omitted,
    classifies read-only vs mutating via Test-AwsMutatingCall, extracts target resource identifier
    for confirmation prompts, and checks whether the chosen profile differs from the active session.
    #>
    param(
        [Parameter(Mandatory = $true)][string[]]$RawArgs,
        [string]$DefaultProfile,
        [string]$DefaultRegion
    )
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($x in $RawArgs) { $list.Add([string]$x) }

    $hasProfile = $false
    $explicitProfile = ''
    $hasRegion = $false
    $explicitRegion = ''
    $targets = New-Object System.Collections.Generic.List[string]
    $targetFlags = @(
        '--db-instance-identifier',
        '--db-cluster-identifier',
        '--blue-green-deployment-identifier',
        '--blue-green-deployment-name',
        '--db-snapshot-identifier',
        '--db-cluster-snapshot-identifier',
        '--db-parameter-group-name',
        '--db-cluster-parameter-group-name',
        '--resource-name',
        '--resource-identifier'
    )

    for ($i = 0; $i -lt $list.Count; $i++) {
        $tok = $list[$i]
        if ($tok -eq '--profile' -and ($i + 1) -lt $list.Count) {
            $hasProfile = $true; $explicitProfile = $list[$i + 1]; $i++; continue
        }
        if ($tok -like '--profile=*') {
            $hasProfile = $true; $explicitProfile = $tok.Substring(10); continue
        }
        if ($tok -eq '--region' -and ($i + 1) -lt $list.Count) {
            $hasRegion = $true; $explicitRegion = $list[$i + 1]; $i++; continue
        }
        if ($tok -like '--region=*') {
            $hasRegion = $true; $explicitRegion = $tok.Substring(9); continue
        }
        if ($targetFlags -contains $tok -and ($i + 1) -lt $list.Count) {
            $val = $list[$i + 1]
            if (-not [string]::IsNullOrWhiteSpace($val) -and -not $targets.Contains($val)) { $targets.Add($val) }
            $i++; continue
        }
    }

    $effProfile = if ($hasProfile) { $explicitProfile } else { $DefaultProfile }
    $effRegion  = if ($hasRegion)  { $explicitRegion }  else { $DefaultRegion }
    if (-not $hasProfile -and -not [string]::IsNullOrWhiteSpace($DefaultProfile)) {
        $list.Add('--profile'); $list.Add($DefaultProfile)
    }
    if (-not $hasRegion -and -not [string]::IsNullOrWhiteSpace($DefaultRegion)) {
        $list.Add('--region'); $list.Add($DefaultRegion)
    }

    $finalArgs = $list.ToArray()
    $isMutating = Test-AwsMutatingCall -Arguments $finalArgs
    $risk = Get-RdsCommandRisk -Arguments $finalArgs
    $profileMismatch = ($hasProfile -and -not [string]::IsNullOrWhiteSpace($DefaultProfile) -and ($explicitProfile -ine $DefaultProfile))

    return [PSCustomObject]@{
        Arguments       = $finalArgs
        Profile         = $effProfile
        Region          = $effRegion
        IsMutating      = [bool]$isMutating
        Risk            = $risk
        Targets         = $targets.ToArray()
        ProfileMismatch = [bool]$profileMismatch
    }
}

function global:Invoke-CustomAwsCommand-Interactive {
    <#
    .DESCRIPTION
    Interactive runner for custom AWS CLI commands inside the tool. Uses Invoke-AWS-WithRetry so
    SSO re-login, read-only profile guard, PROD typed confirmation, audit logging, and DryRun
    apply automatically.
    #>
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $effRegion = try { Get-EffectiveRegion } catch { [string]$global:AWSRegion }
        $envClass = Get-ProfileEnvironmentClass
        $isRo = Test-ReadOnlyProfile

        Show-Header
        Write-Host "=== RUN CUSTOM AWS COMMAND ===" -ForegroundColor Cyan
        Write-Host ("  Profile: {0} [{1}{2}] | Region: {3}" -f $global:AWSProfile, $envClass, $(if ($isRo) { ', READ-ONLY' } else { '' }), $(if ($effRegion) { $effRegion } else { '(default)' })) -ForegroundColor White
        Write-Host "  Enter an AWS CLI command (with or without leading 'aws'). --profile / --region are added automatically." -ForegroundColor DarkGray
        Write-Host "  Type 'Q' or press Enter on an empty line to return to menu." -ForegroundColor DarkGray
        if ($script:CustomAwsCommandHistory.Count -gt 0) {
            Write-Host ""
            Write-Host "  Recent commands (type !<n> to re-run):" -ForegroundColor DarkGray
            $startIdx = [math]::Max(0, $script:CustomAwsCommandHistory.Count - 5)
            for ($h = $startIdx; $h -lt $script:CustomAwsCommandHistory.Count; $h++) {
                Write-Host ("    !{0}  {1}" -f ($h + 1), $script:CustomAwsCommandHistory[$h]) -ForegroundColor DarkGray
            }
        }
        Write-Host ""

        $rawLine = "$(Read-Host 'AWS command (Enter/Q = menu)')".Trim()
        if ([string]::IsNullOrWhiteSpace($rawLine) -or $rawLine -match '^(?i)(q|quit|exit|back)$') { return }

        if ($rawLine -match '^!(\d+)$') {
            $idx = [int]$Matches[1] - 1
            if ($idx -lt 0 -or $idx -ge $script:CustomAwsCommandHistory.Count) {
                Write-Host "  History entry !$($Matches[1]) not found." -ForegroundColor Yellow
                $null = Read-Host 'Press Enter to continue...'
                continue
            }
            $rawLine = $script:CustomAwsCommandHistory[$idx]
            Write-Host "  Re-running: $rawLine" -ForegroundColor Cyan
        }

        $parsed = $null
        try {
            $parsed = @(Split-CustomAwsCommandLine -CommandLine $rawLine)
        } catch {
            Write-Host "  Parse error: $($_.Exception.Message)" -ForegroundColor Red
            $null = Read-Host 'Press Enter to continue...'
            continue
        }
        if ($parsed.Count -lt 2) {
            Write-Host "  Enter at least service and operation (e.g. 'rds describe-db-instances' or 'aws rds modify-db-instance ...')." -ForegroundColor Yellow
            $null = Read-Host 'Press Enter to continue...'
            continue
        }

        $resolved = Resolve-CustomAwsCommandArguments -RawArgs $parsed -DefaultProfile ([string]$global:AWSProfile) -DefaultRegion ([string]$effRegion)
        $cmdDisplay = Format-AwsCommand -Arguments $resolved.Arguments
        $callMode = if ($resolved.IsMutating) { 'MUTATING' } else { 'READ-ONLY' }
        $modeColor = if ($resolved.IsMutating) { if ($resolved.Risk.Irreversible) { 'Red' } else { 'Yellow' } } else { 'Green' }

        Write-Host ""
        Write-Host "  Command : $cmdDisplay" -ForegroundColor White
        Write-Host "  Mode    : $callMode" -ForegroundColor $modeColor
        if ($resolved.ProfileMismatch) {
            Write-Host "  WARNING : Explicit --profile '$($resolved.Profile)' differs from active session profile '$($global:AWSProfile)'!" -ForegroundColor Yellow
        }

        if ($resolved.IsMutating) {
            if (Test-ReadOnlyProfile -ProfileName $resolved.Profile) {
                Write-Host "  BLOCKED : Profile '$($resolved.Profile)' is READ-ONLY - mutating commands are not allowed." -ForegroundColor Red
                $null = Read-Host 'Press Enter to continue...'
                continue
            }
            Show-RdsPlannedCommand -Arguments $resolved.Arguments -Label 'Custom AWS command'
            $confirmResources = if ($resolved.Targets.Count -gt 0) { $resolved.Targets } else { @("$($parsed[0]) $($parsed[1])") }
            if (-not (Confirm-CriticalAction -Action 'EXECUTE' -Resources $confirmResources)) {
                $null = Read-Host 'Press Enter to continue...'
                continue
            }
        }

        if ($script:CustomAwsCommandHistory.Count -eq 0 -or $script:CustomAwsCommandHistory[$script:CustomAwsCommandHistory.Count - 1] -ne $rawLine) {
            $script:CustomAwsCommandHistory.Add($rawLine)
        }

        Write-Log "Running custom AWS command [$callMode]: $cmdDisplay" -NoConsole
        Write-Host ""
        Write-Host "Running..." -ForegroundColor Cyan
        try {
            $output = Invoke-AWS-WithRetry -Arguments $resolved.Arguments
            if ($global:DryRun -and $resolved.IsMutating) {
                Write-Host "[DRY-RUN] Mutating command was not executed." -ForegroundColor Magenta
            } else {
                $textOut = if ($null -eq $output) { '' } else { (@($output) -join "`n").TrimEnd() }
                if ([string]::IsNullOrWhiteSpace($textOut)) {
                    Write-Host "Command succeeded (no output)." -ForegroundColor Green
                } else {
                    $outLines = @($textOut -split "`r?`n")
                    $maxPreview = 60
                    if ($outLines.Count -le $maxPreview) {
                        Write-Host $textOut -ForegroundColor Gray
                    } else {
                        Write-Host (($outLines[0..($maxPreview - 1)]) -join "`n") -ForegroundColor Gray
                        Write-Host ""
                        Write-Host "... ($($outLines.Count - $maxPreview) more lines omitted on screen)" -ForegroundColor Yellow
                        try {
                            if ($global:LogDir -and (Test-Path -LiteralPath $global:LogDir)) {
                                $outFile = Join-Path $global:LogDir ("custom_cmd_" + (Get-Date).ToString('yyyyMMdd_HHmmss') + ".txt")
                                Write-AtomicTextFile -Path $outFile -Text ($textOut + "`n")
                                Write-Host "Full output saved to: $outFile" -ForegroundColor Cyan
                            }
                        } catch { Write-RdsIgnored $_ }
                    }
                    Write-Host ""
                    Write-Host "Command succeeded." -ForegroundColor Green
                }
                if ($resolved.IsMutating -and $parsed[0] -ieq 'rds') {
                    Clear-InstanceCache
                    Clear-BGDeploymentsCache
                }
            }
        } catch {
            $kind = Get-AwsErrorKind $_
            Write-Log "Custom AWS command failed ($kind): $($_.Exception.Message)" -ForegroundColor Red
        }

        Write-Host ""
        $null = Read-Host 'Press Enter for another command (or Enter again to exit)...'
    }
}
