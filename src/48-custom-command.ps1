# --- RUN CUSTOM AWS COMMAND (SAFE DIRECT AWS CLI EXECUTION WITH AUDIT & GUARDS) ---

$script:CustomAwsCommandHistory = New-Object System.Collections.Generic.List[string]
$script:CustomAwsPipelineProfile = ''
$script:CustomAwsPipelineRegion = ''
$script:CustomAwsKnownServices = @(
    'rds', 'ec2', 'cloudtrail', 'cloudwatch', 'logs', 'kms', 'iam', 'sts',
    's3', 's3api', 'ssm', 'route53', 'sns', 'sqs', 'secretsmanager',
    'backup', 'dms', 'events', 'organizations', 'support', 'resourcegroupstaggingapi'
)
$script:CustomAwsBlockedShellCmds = @(
    'invoke-expression', 'iex', 'start-process', 'saps', 'start',
    'cmd', 'cmd.exe', 'powershell', 'powershell.exe', 'pwsh', 'pwsh.exe'
)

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

function global:Resolve-CustomAwsPipeline {
    <#
    .DESCRIPTION
    Parses a PowerShell pipeline / expression containing one or more 'aws ...' commands using
    PowerShell's native AST parser, classifies every embedded AWS CLI call (read-only vs mutating,
    profile/region injection, targets), rejects shell-escape commands that could bypass safety gates,
    and rewrites each 'aws' invocation to Invoke-CustomAwsPipelineCall so it runs through
    Invoke-AWS-WithRetry (SSO auto-relogin, audit log, mutation gate, DryRun).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$CommandLine,
        [string]$DefaultProfile,
        [string]$DefaultRegion
    )
    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        throw 'Command line is empty.'
    }

    $workLine = $CommandLine.Trim()
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($workLine, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        throw "PowerShell syntax error: $($parseErrors[0].Message)"
    }

    $allCmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
    $awsCmds = @($allCmds | Where-Object { $n = $_.GetCommandName(); $n -ieq 'aws' -or $n -ieq 'aws.exe' })

    # Allow omitting leading 'aws' in simple pipes like 'rds describe-db-instances | ConvertFrom-Json'
    if ($awsCmds.Count -eq 0 -and $allCmds.Count -gt 0) {
        $firstCmd = $allCmds | Sort-Object { $_.Extent.StartOffset } | Select-Object -First 1
        $firstName = $firstCmd.GetCommandName()
        if ($firstCmd.Extent.StartOffset -eq 0 -and $firstName -and ($script:CustomAwsKnownServices -contains $firstName.ToLowerInvariant()) -and $firstCmd.CommandElements.Count -ge 2) {
            $workLine = "aws $workLine"
            $tokens = $null; $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($workLine, [ref]$tokens, [ref]$parseErrors)
            if ($parseErrors -and $parseErrors.Count -gt 0) {
                throw "PowerShell syntax error: $($parseErrors[0].Message)"
            }
            $allCmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
            $awsCmds = @($allCmds | Where-Object { $n = $_.GetCommandName(); $n -ieq 'aws' -or $n -ieq 'aws.exe' })
        }
    }

    foreach ($cmdAst in $allCmds) {
        $cmdName = $cmdAst.GetCommandName()
        if ([string]::IsNullOrWhiteSpace($cmdName)) {
            throw "Dynamic command invocation ('$($cmdAst.Extent.Text)') is not allowed in Run Custom AWS Command."
        }
        if ($script:CustomAwsBlockedShellCmds -contains $cmdName.ToLowerInvariant()) {
            throw "Command '$cmdName' is not allowed in Run Custom AWS Command (bypasses AWS safety gates)."
        }
    }

    if ($awsCmds.Count -eq 0) {
        throw "PowerShell pipeline must contain at least one 'aws' command (e.g. 'aws rds describe-db-instances ... | ConvertFrom-Json')."
    }

    $resolvedList = New-Object System.Collections.Generic.List[object]
    $allTargets = New-Object System.Collections.Generic.List[string]
    $allProfiles = New-Object System.Collections.Generic.List[string]
    $mutProfiles = New-Object System.Collections.Generic.List[string]
    $anyMutating = $false
    $anyIrreversible = $false
    $anyMismatch = $false
    $hasRdsMutating = $false

    foreach ($cmdAst in ($awsCmds | Sort-Object { $_.Extent.StartOffset })) {
        $rawElems = New-Object System.Collections.Generic.List[string]
        for ($ei = 1; $ei -lt $cmdAst.CommandElements.Count; $ei++) {
            $el = $cmdAst.CommandElements[$ei]
            if ($el -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                $rawElems.Add([string]$el.Value)
            } elseif ($el -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
                $rawElems.Add([string]$el.Value)
            } else {
                $rawElems.Add([string]$el.Extent.Text)
            }
        }
        $rawArr = $rawElems.ToArray()
        if ($rawArr.Count -lt 2) {
            throw "Each 'aws' command must include at least service and operation (found: '$($cmdAst.Extent.Text)')."
        }
        $res = Resolve-CustomAwsCommandArguments -RawArgs $rawArr -DefaultProfile $DefaultProfile -DefaultRegion $DefaultRegion
        # Dynamic service or operation name (e.g. aws rds $op) cannot be proven read-only -> treat as mutating.
        $isDynamicOp = ($rawArr[0] -match '^\$|^\(' -or $rawArr[1] -match '^\$|^\(')
        $isMut = [bool]$res.IsMutating -or $isDynamicOp
        $entry = [PSCustomObject]@{
            Arguments       = $res.Arguments
            RawArgs         = $rawArr
            Profile         = $res.Profile
            Region          = $res.Region
            IsMutating      = $isMut
            Risk            = $res.Risk
            Targets         = $res.Targets
            ProfileMismatch = $res.ProfileMismatch
        }
        $resolvedList.Add($entry)
        if ($entry.Profile -and -not $allProfiles.Contains($entry.Profile)) { $allProfiles.Add($entry.Profile) }
        if ($entry.ProfileMismatch) { $anyMismatch = $true }
        if ($isMut) {
            $anyMutating = $true
            if ($entry.Risk -and $entry.Risk.Irreversible) { $anyIrreversible = $true }
            if ($entry.Profile -and -not $mutProfiles.Contains($entry.Profile)) { $mutProfiles.Add($entry.Profile) }
            if ($rawArr[0] -ieq 'rds') { $hasRdsMutating = $true }
        }
        foreach ($t in @($entry.Targets)) {
            if ($t -and -not $allTargets.Contains($t)) { $allTargets.Add($t) }
        }
    }

    $rewritten = $workLine
    foreach ($cmdAst in ($awsCmds | Sort-Object { $_.CommandElements[0].Extent.StartOffset } -Descending)) {
        $e0 = $cmdAst.CommandElements[0].Extent
        $rewritten = $rewritten.Substring(0, $e0.StartOffset) + 'Invoke-CustomAwsPipelineCall' + $rewritten.Substring($e0.EndOffset)
    }

    return [PSCustomObject]@{
        RewrittenScript  = $rewritten
        AwsCommands      = $resolvedList.ToArray()
        IsMutating       = $anyMutating
        HasIrreversible  = $anyIrreversible
        HasRdsMutating   = $hasRdsMutating
        Targets          = $allTargets.ToArray()
        ProfileMismatch  = $anyMismatch
        Profiles         = $allProfiles.ToArray()
        MutatingProfiles = $mutProfiles.ToArray()
    }
}

function global:Invoke-CustomAwsPipelineCall {
    # No param() / [CmdletBinding()]: every CLI flag (--profile, --region, --output, -o, --query, etc.)
    # arrives untouched in $args. Comma-separated values (e.g. AttributeKey=...,AttributeValue=...) are
    # parsed by PowerShell as arrays when calling a function; rejoin them with ',' for the AWS CLI.
    $flat = New-Object System.Collections.Generic.List[string]
    foreach ($item in $args) {
        if ($item -is [System.Array]) {
            $flat.Add((@($item | ForEach-Object { [string]$_ }) -join ','))
        } elseif ($null -ne $item) {
            $flat.Add([string]$item)
        }
    }
    $resolved = Resolve-CustomAwsCommandArguments -RawArgs $flat.ToArray() -DefaultProfile $script:CustomAwsPipelineProfile -DefaultRegion $script:CustomAwsPipelineRegion
    $out = Invoke-AWS-WithRetry -Arguments $resolved.Arguments
    if ($null -eq $out) { return }
    $lines = @($out | ForEach-Object { [string]$_ })
    if ($lines.Count -eq 0) { return }
    $joined = ($lines -join "`n")
    $trimmed = $joined.TrimStart()
    if ($trimmed.StartsWith('{') -or $trimmed.StartsWith('[')) {
        # Emit JSON as a single string so '| ConvertFrom-Json' works in both Windows PowerShell 5.1 and PS 7.
        return $joined
    }
    return $lines
}

function global:Invoke-CustomAwsPowerShellPipeline {
    param(
        [Parameter(Mandatory = $true)][string]$RewrittenScript,
        [string]$DefaultProfile,
        [string]$DefaultRegion
    )
    $prevProfile = $script:CustomAwsPipelineProfile
    $prevRegion = $script:CustomAwsPipelineRegion
    $script:CustomAwsPipelineProfile = [string]$DefaultProfile
    $script:CustomAwsPipelineRegion = [string]$DefaultRegion
    try {
        $sb = [scriptblock]::Create($RewrittenScript)
        $rawOut = @(& $sb)
        if ($rawOut.Count -eq 0) { return '' }
        $allStrings = $true
        foreach ($item in $rawOut) {
            if ($null -ne $item -and -not ($item -is [string])) { $allStrings = $false; break }
        }
        if ($allStrings) {
            return (($rawOut | ForEach-Object { [string]$_ }) -join "`n").TrimEnd()
        }
        return (($rawOut | Out-String -Width 4096).TrimEnd())
    } finally {
        $script:CustomAwsPipelineProfile = $prevProfile
        $script:CustomAwsPipelineRegion = $prevRegion
    }
}

function global:Invoke-CustomAwsCommand-Interactive {
    <#
    .DESCRIPTION
    Interactive runner for custom AWS CLI commands (and PowerShell pipelines wrapping 'aws ...')
    inside the tool. Uses Invoke-AWS-WithRetry so SSO re-login, read-only profile guard, PROD typed
    confirmation, audit logging, and DryRun apply automatically.
    #>
    while ($true) {
        if ($global:RestartSessionSelection) { return }
        $effRegion = try { Get-EffectiveRegion } catch { [string]$global:AWSRegion }
        $envClass = Get-ProfileEnvironmentClass
        $isRo = Test-ReadOnlyProfile

        Show-Header
        Write-Host "=== RUN CUSTOM AWS COMMAND ===" -ForegroundColor Cyan
        Write-Host ("  Profile: {0} [{1}{2}] | Region: {3}" -f $global:AWSProfile, $envClass, $(if ($isRo) { ', READ-ONLY' } else { '' }), $(if ($effRegion) { $effRegion } else { '(default)' })) -ForegroundColor White
        Write-Host "  Enter an AWS CLI command (with or without 'aws'), or a PowerShell pipeline wrapping 'aws ...' (e.g. | ConvertFrom-Json)." -ForegroundColor DarkGray
        Write-Host "  --profile / --region are added automatically when omitted. Type 'Q' or Enter on an empty line to return." -ForegroundColor DarkGray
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

        $isPipelineMode = $false
        $parsed = $null
        $pipeInfo = $null
        if ($rawLine -match '^\s*\(' -or $rawLine -match '\|') {
            $isPipelineMode = $true
        } else {
            try {
                $parsed = @(Split-CustomAwsCommandLine -CommandLine $rawLine)
            } catch {
                if ($_.Exception.Message -match 'Shell operator') {
                    $isPipelineMode = $true
                } else {
                    Write-Host "  Parse error: $($_.Exception.Message)" -ForegroundColor Red
                    $null = Read-Host 'Press Enter to continue...'
                    continue
                }
            }
        }

        if ($isPipelineMode) {
            try {
                $pipeInfo = Resolve-CustomAwsPipeline -CommandLine $rawLine -DefaultProfile ([string]$global:AWSProfile) -DefaultRegion ([string]$effRegion)
            } catch {
                Write-Host "  Parse error: $($_.Exception.Message)" -ForegroundColor Red
                $null = Read-Host 'Press Enter to continue...'
                continue
            }

            $callMode = if ($pipeInfo.IsMutating) { 'MUTATING (PowerShell pipeline)' } else { 'READ-ONLY (PowerShell pipeline)' }
            $modeColor = if ($pipeInfo.IsMutating) { if ($pipeInfo.HasIrreversible) { 'Red' } else { 'Yellow' } } else { 'Green' }

            Write-Host ""
            Write-Host "  Pipeline : $rawLine" -ForegroundColor White
            foreach ($ac in @($pipeInfo.AwsCommands)) {
                Write-Host ("  AWS call : {0}" -f (Format-AwsCommand -Arguments $ac.Arguments)) -ForegroundColor DarkGray
            }
            Write-Host "  Mode     : $callMode" -ForegroundColor $modeColor
            if ($pipeInfo.ProfileMismatch) {
                $otherProfs = @($pipeInfo.Profiles | Where-Object { $_ -ine $global:AWSProfile })
                Write-Host "  WARNING  : Explicit --profile '$($otherProfs -join ', ')' differs from active session profile '$($global:AWSProfile)'!" -ForegroundColor Yellow
            }

            if ($pipeInfo.IsMutating) {
                foreach ($mp in @($pipeInfo.MutatingProfiles)) {
                    if (Test-ReadOnlyProfile -ProfileName $mp) {
                        Write-Host "  BLOCKED  : Profile '$mp' is READ-ONLY - mutating commands are not allowed." -ForegroundColor Red
                        $null = Read-Host 'Press Enter to continue...'
                        $pipeInfo = $null
                        break
                    }
                }
                if ($null -eq $pipeInfo) { continue }
                foreach ($ac in @($pipeInfo.AwsCommands | Where-Object { $_.IsMutating })) {
                    Show-RdsPlannedCommand -Arguments $ac.Arguments -Label 'Custom AWS command (pipeline)'
                }
                $confirmResources = if ($pipeInfo.Targets.Count -gt 0) { $pipeInfo.Targets } else { @('custom aws pipeline') }
                if (-not (Confirm-CriticalAction -Action 'EXECUTE' -Resources $confirmResources)) {
                    $null = Read-Host 'Press Enter to continue...'
                    continue
                }
            }

            if ($script:CustomAwsCommandHistory.Count -eq 0 -or $script:CustomAwsCommandHistory[$script:CustomAwsCommandHistory.Count - 1] -ne $rawLine) {
                $script:CustomAwsCommandHistory.Add($rawLine)
            }

            Write-Log "Running custom AWS pipeline [$callMode]: $rawLine" -NoConsole
            Write-Host ""
            Write-Host "Running..." -ForegroundColor Cyan
            try {
                if ($global:DryRun -and $pipeInfo.IsMutating) {
                    Write-Host "[DRY-RUN] Mutating pipeline was not executed." -ForegroundColor Magenta
                } else {
                    $textOut = Invoke-CustomAwsPowerShellPipeline -RewrittenScript $pipeInfo.RewrittenScript -DefaultProfile ([string]$global:AWSProfile) -DefaultRegion ([string]$effRegion)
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
                    if ($pipeInfo.HasRdsMutating) {
                        Clear-InstanceCache
                        Clear-BGDeploymentsCache
                    }
                }
            } catch {
                $kind = Get-AwsErrorKind $_
                Write-Log "Custom AWS pipeline failed ($kind): $($_.Exception.Message)" -ForegroundColor Red
            }

            Write-Host ""
            $null = Read-Host 'Press Enter for another command (or Enter again to exit)...'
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
