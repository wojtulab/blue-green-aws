function global:Write-AtomicTextFile {
    # UTF-8 without BOM, temp file + replace (a crash or a second window never sees a half-written file).
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.tmp-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
    $lastErr = $null
    for ($i = 0; $i -lt 5; $i++) {
        try {
            if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($tmp, $Path, $null) }
            else { [System.IO.File]::Move($tmp, $Path) }
            return
        } catch {
            $lastErr = $_
            [System.Threading.Thread]::Sleep(100)
        }
    }
    try {
        [System.IO.File]::Copy($tmp, $Path, $true)
        [System.IO.File]::Delete($tmp)
        return
    } catch {
        try { [System.IO.File]::Delete($tmp) } catch { Write-RdsIgnored $_ }
        if ($lastErr) { throw $lastErr }
        throw
    }
}

function Get-TimeStamp {
    return Get-Date -Format "yyyyMMdd-HHmm"
}

function global:Format-RdsOverallBar {
    # Text bar of a whole multi-step report, put before a step's own percent line. $global:RdsOverallBar = @{ From; To }
    # is the share of the report this step covers (set by the report, cleared in its finally); none set = ''.
    param([int]$Pct)
    $b = $global:RdsOverallBar
    if (-not $b) { return '' }
    $t = [int][math]::Min(100, [math]::Floor($b.From + ($b.To - $b.From) * $Pct / 100))
    $n = [int][math]::Floor($t / 5)
    '[{0}{1}] {2,3}% | ' -f ('#' * $n), ('-' * (20 - $n)), $t
}

function global:Set-RdsOverallStep {
    param([int[]]$Range)   # @(from, to) in percent of the whole report
    if ($global:RdsOverallBar) { $global:RdsOverallBar = @{ From = $Range[0]; To = $Range[1] } }
}
# --- SAFETY GUARDS FOR MUTATING OPERATIONS ---
# Environment class of the active profile, derived from the custom 'env' / 'type' keys in ~/.aws/config:
#   RO      - type = ro / readonly (or, when 'type' is missing, a profile name like *-ro-*)
#   NONPROD - env looks like dev/int/test/qa/uat/pre/stg/sandbox...
#   PROD    - everything else, INCLUDING a missing 'env' (fail-safe: unknown is treated as production)

$script:NonProdEnvRegex = '(?i)^(dev|develop|development|int|integration|test|tst|qa|uat|sit|pre|preprod|pre-prod|stg|stage|staging|sandbox|sbx|nonprod|non-prod|np|demo|lab|perf|poc)([-_ ]|\d|$)'
$script:ReadOnlyTypeRegex = '(?i)^(ro|readonly|read-only)$'
$script:ReadOnlyNameRegex = '(?i)(^|[-_])(ro|readonly)($|[-_])'

function global:Get-ProfileMetadata {
    param([string]$ProfileName = $global:AWSProfile)
    # The metadata was filled only by the profile picker: a profile chosen any other way (saved/last profile, CLI,
    # cache reset) showed '? / ? -> PROD' although ~/.aws/config has env/type. Load it lazily from the config.
    if ($ProfileName -and -not $global:AWSConfigMetadata) {
        try {
            if (-not $global:AWSConfigDataCache) { $global:AWSConfigDataCache = Get-AWSConfigData }
            $global:AWSConfigMetadata = $global:AWSConfigDataCache.Metadata
        } catch { Write-RdsIgnored $_ }
    }
    if ($ProfileName -and $global:AWSConfigMetadata -and $global:AWSConfigMetadata.ContainsKey($ProfileName)) {
        return $global:AWSConfigMetadata[$ProfileName]
    }
    return $null
}

function global:Get-ProfileEnvironmentClass {
    <#
    .DESCRIPTION
    Returns 'RO', 'NONPROD' or 'PROD' for a profile. Pass -Type/-Env to classify explicit values
    (profile picker), otherwise the metadata parsed from ~/.aws/config is used.
    #>
    param(
        [string]$ProfileName = $global:AWSProfile,
        [AllowEmptyString()][AllowNull()][string]$Type,
        [AllowEmptyString()][AllowNull()][string]$Env
    )
    if (-not $PSBoundParameters.ContainsKey('Type') -and -not $PSBoundParameters.ContainsKey('Env')) {
        $meta = Get-ProfileMetadata -ProfileName $ProfileName
        if ($meta) { $Type = $meta['Type']; $Env = $meta['Env'] }
    }
    if ($Type -and $Type -ne '?') {
        if ($Type -match $script:ReadOnlyTypeRegex) { return 'RO' }
    } elseif ($ProfileName -match $script:ReadOnlyNameRegex) {
        return 'RO'
    }
    if ($Env -and $Env -ne '?' -and $Env -match $script:NonProdEnvRegex) { return 'NONPROD' }
    return 'PROD'
}

function Get-ProfileColor {
    param (
        [string]$ProfileName,
        [string]$Type,
        [string]$Env
    )
    switch (Get-ProfileEnvironmentClass -ProfileName $ProfileName -Type $Type -Env $Env) {
        'RO'      { return 'Green' }
        'NONPROD' { return 'DarkYellow' }   # Orange
        default   { return 'Red' }
    }
}

function global:Test-ReadOnlyProfile {
    param([string]$ProfileName = $global:AWSProfile)
    return ((Get-ProfileEnvironmentClass -ProfileName $ProfileName) -eq 'RO')
}

function global:Assert-WritableProfile {
    <#
    .DESCRIPTION
    Call before any mutating operation. Returns $false (and prints why) when the active profile is
    read-only. Dry-run mode is allowed on read-only profiles because nothing is executed.
    Usage:  if (-not (Assert-WritableProfile 'Delete instance')) { Read-Host 'Press Enter to menu...'; return }
    #>
    param([string]$Action = 'This operation')
    if ($global:DryRun) { return $true }
    if (Test-ReadOnlyProfile) {
        Write-Host ""
        Write-Host "[BLOCKED] $Action is not allowed: profile '$($global:AWSProfile)' is read-only (type = ro)." -ForegroundColor Red
        Write-Host "Switch to a read-write profile (F1) or turn on Dry-run mode to preview the commands." -ForegroundColor Yellow
        return $false
    }
    return $true
}

function global:Get-EnvironmentClassColor {
    param([string]$Class = (Get-ProfileEnvironmentClass))
    switch ($Class) { 'RO' { 'Green' } 'NONPROD' { 'DarkYellow' } default { 'Red' } }
}

function global:Show-ActionContext {
    <#
    .DESCRIPTION
    Prints WHERE an action will run (profile, environment class, account, region, dry-run).
    Shown by Confirm-CriticalAction - call it directly on confirmation screens that use their own prompt.
    #>
    $cls = Get-ProfileEnvironmentClass
    $color = Get-EnvironmentClassColor -Class $cls
    $acct = if ($global:AWSAccountId) { $global:AWSAccountId } else { 'unknown' }
    $region = Get-EffectiveRegion
    Write-Host ""
    Write-Host ("  Profile : {0}  [{1}]" -f $global:AWSProfile, $cls) -ForegroundColor $color
    Write-Host ("  Account : {0}" -f $acct) -ForegroundColor $color
    Write-Host ("  Region  : {0}" -f $(if ($region) { $region } else { 'unknown' })) -ForegroundColor $color
    if ($global:DryRun) {
        Write-Host "  Mode    : DRY-RUN - commands are printed and audited, nothing is changed" -ForegroundColor Magenta
    }
}

function global:Confirm-CriticalAction {
    <#
    .DESCRIPTION
    Typed confirmation for destructive/critical operations. Shows the action context first.
      - PROD profile (or -RequireResourceName): the user types the resource identifier
        (single resource) or "<PHRASE> <count>" (several resources).
      - otherwise: the user types the phrase (default: the action word, e.g. DELETE).
    Resource identifiers are compared case-insensitively, phrases case-sensitively unless -CaseInsensitive.
    Returns $true only on an exact match.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Action,
        [string[]]$Resources = @(),
        [string]$Phrase,
        [switch]$RequireResourceName,
        [switch]$CaseInsensitive
    )
    if (-not $Phrase) { $Phrase = $Action.ToUpper() }
    $res = @($Resources | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    Show-ActionContext
    if ($res.Count -gt 0) {
        $shown = if ($res.Count -le 10) { $res -join ', ' } else { (($res | Select-Object -First 10) -join ', ') + " ... (+$($res.Count - 10) more)" }
        Write-Host "  Target  : $shown" -ForegroundColor White
    }
    Write-Host ""
    $isProd = (Get-ProfileEnvironmentClass) -eq 'PROD'
    $byName = ($isProd -or $RequireResourceName) -and $res.Count -gt 0
    if ($byName -and $res.Count -eq 1) {
        $expected = $res[0]
        $prompt = "Type the resource name '$expected' to confirm $Action"
        $resp = "$(Read-Host $prompt)".Trim()
        $ok = ($resp -ieq $expected)
    } elseif ($byName) {
        $expected = "$Phrase $($res.Count)"
        $prompt = "Type '$expected' to confirm $Action of $($res.Count) resources"
        $resp = "$(Read-Host $prompt)".Trim()
        $ok = if ($CaseInsensitive) { $resp -ieq $expected } else { $resp -ceq $expected }
    } else {
        $expected = $Phrase
        $resp = "$(Read-Host "Type '$Phrase' to confirm")".Trim()
        $ok = if ($CaseInsensitive) { $resp -ieq $expected } else { $resp -ceq $expected }
    }
    if (-not $ok) {
        if ($resp) { Write-Host "  Expected '$expected', got '$resp' - cancelled." -ForegroundColor Yellow }
        else { Write-Host "  Cancelled." -ForegroundColor Yellow }
    }
    return $ok
}

function Get-RdsCommandRisk {
    # R4 / OPS-7: what a change command does to the data and how to undo it, keyed by the operation (the token after the service).
    param([string[]]$Arguments)
    $tokens = @($Arguments | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
    $verb = if ($tokens.Count -gt 1) { $tokens[1] } else { '' }
    $irreversible = $false
    $rollback = 'no automatic undo - check the state in AWS before repeating'
    switch ($verb) {
        'create-blue-green-deployment' { $rollback = 'delete-blue-green-deployment with --delete-target removes the green again (nothing is copied back)' }
        'switchover-blue-green-deployment' { $irreversible = $true; $rollback = 'no switch-back in Blue/Green: the old Blue (*-oldN) is the fast way back until it is deleted; after that restore from snapshot or backup' }
        'delete-blue-green-deployment' { $irreversible = $true; $rollback = 'the deployment resource is not restored - create it again (the databases stay)' }
        { $_ -in @('delete-db-instance', 'delete-db-cluster') } {
            $irreversible = $true
            $keepsAuto = (@($tokens) -contains '--no-delete-automated-backups')
            $rollback = if ($keepsAuto) { 'restore from the final snapshot, or point-in-time from the automated backups KEPT by --no-delete-automated-backups (until retention ends)' } else { 'automated backups are DELETED with the database - restore only from the final snapshot (if taken)' }
        }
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
    # OPS-7 / R4: always logs the exact command and undo line to the log file; on screen keeps output concise
    # (full command is printed in DryRun; irreversible ops show a one-line warning).
    param([string[]]$Arguments, [string]$Label = 'Command')
    $risk = Get-RdsCommandRisk -Arguments $Arguments
    $cmdText = Format-AwsCommand -Arguments $Arguments
    $warn = if ($risk.Irreversible) { 'IRREVERSIBLE' } else { 'reversible' }
    Write-Log "Planned $($Label): $cmdText | Effect: $warn | Undo: $($risk.Rollback)" -NoConsole
    if ($global:DryRun) {
        Write-Host "  $($Label): $cmdText" -ForegroundColor White
        Write-Host "  Effect: $warn. Undo: $($risk.Rollback)" -ForegroundColor $(if ($risk.Irreversible) { 'Red' } else { 'Gray' })
    } elseif ($risk.Irreversible) {
        Write-Host "  Warning: IRREVERSIBLE operation (full command & undo details in log)." -ForegroundColor Red
    }
}

function global:Invoke-ParallelAwsRead {
    <#
    .DESCRIPTION
    Runs multiple read-only AWS CLI calls concurrently via Invoke-ParallelAws (PS 5.1+ safe).
    Specs: objects/hashtables with Key, Args (string[]), and optional Json (bool, default $true).
    Refuses mutating calls. When $global:SsoNeedsRefresh is set, runs the first spec sequentially
    via Invoke-AWS-WithRetry so SSO OIDC refresh never races across parallel processes.
    Auth / Throttling failures fall back to Invoke-AWS-WithRetry (login prompt / backoff preserved).
    Returns hashtable Key -> @{ Ok; Data; Raw; Kind; Error; Exit }.
    #>
    param(
        [object[]]$Specs,
        [int]$ThrottleLimit = 6
    )
    $map = @{}
    $list = @($Specs | Where-Object { $_ -and $_.Key -and $_.Args })
    if ($list.Count -eq 0) { return $map }

    $norm = New-Object System.Collections.Generic.List[object]
    foreach ($s in $list) {
        $a = @($s.Args | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
        if (Test-AwsMutatingCall -Arguments $a) {
            throw (New-AwsCliError -Message "Invoke-ParallelAwsRead refused a mutating call: $(Format-AwsCommand -Arguments $a)" -Kind 'Validation' -Code 'MutatingNotAllowed' -ExitCode 255)
        }
        $wantJson = $true
        if ($s -is [System.Collections.IDictionary]) {
            if ($s.Contains('Json')) { $wantJson = [bool]$s['Json'] }
        } elseif ($s.PSObject.Properties['Json']) {
            $wantJson = [bool]$s.Json
        }
        if ($wantJson -and ($a -notcontains '--output')) { $a += @('--output', 'json') }
        $norm.Add([PSCustomObject]@{ Key = [string]$s.Key; Args = [string[]]$a; Json = $wantJson })
    }

    $runOne = {
        param($spec)
        try {
            $out = Invoke-AWS-WithRetry -Arguments $spec.Args
            $raw = (@($out) -join "`n").Trim()
            $data = $null
            if ($spec.Json -and -not [string]::IsNullOrWhiteSpace($raw)) { $data = $raw | ConvertFrom-Json }
            return [PSCustomObject]@{ Ok = $true; Data = $data; Raw = $raw; Kind = ''; Error = ''; Exit = 0 }
        } catch {
            $kind = Get-AwsErrorKind $_
            $code = if ($_.Exception -and $_.Exception.Data -and $_.Exception.Data['ExitCode']) { [int]$_.Exception.Data['ExitCode'] } else { 255 }
            return [PSCustomObject]@{ Ok = $false; Data = $null; Raw = ''; Kind = $kind; Error = "$($_.Exception.Message)".Trim(); Exit = $code }
        }
    }

    if ($norm.Count -eq 1) {
        $map[$norm[0].Key] = & $runOne $norm[0]
        return $map
    }

    $startIdx = 0
    # Avoid concurrent OIDC token refresh races on the first call after profile switch
    if ($global:SsoNeedsRefresh) {
        $map[$norm[0].Key] = & $runOne $norm[0]
        $startIdx = 1
        if (($norm.Count - $startIdx) -eq 1) {
            $map[$norm[1].Key] = & $runOne $norm[1]
            return $map
        }
    }

    $jobs = New-Object System.Collections.Generic.List[object]
    for ($i = $startIdx; $i -lt $norm.Count; $i++) {
        $jobs.Add([PSCustomObject]@{ Index = $i; Args = $norm[$i].Args })
    }
    $rawRes = @(Invoke-ParallelAws -Jobs $jobs.ToArray() -ThrottleLimit $ThrottleLimit)
    foreach ($r in $rawRes) {
        $spec = $norm[$r.Index]
        if ($r.Exit -eq 0) {
            $global:SsoNeedsRefresh = $false
            $raw = ([string]$r.Out).Trim()
            $data = $null
            try {
                if ($spec.Json -and -not [string]::IsNullOrWhiteSpace($raw)) { $data = $raw | ConvertFrom-Json }
                $map[$spec.Key] = [PSCustomObject]@{ Ok = $true; Data = $data; Raw = $raw; Kind = ''; Error = ''; Exit = 0 }
            } catch {
                $map[$spec.Key] = [PSCustomObject]@{ Ok = $false; Data = $null; Raw = $raw; Kind = 'ParseError'; Error = "$($_.Exception.Message)".Trim(); Exit = 0 }
            }
            if ($r.PSObject.Properties['Ms'] -and $global:LogDir) {
                try {
                    $tokens = @($spec.Args | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
                    $entry = [ordered]@{
                        ts       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                        profile  = (Get-AwsCallProfile -Arguments $spec.Args)
                        service  = $(if ($tokens.Count -gt 0) { $tokens[0] } else { '' })
                        op       = $(if ($tokens.Count -gt 1) { $tokens[1] } else { '' })
                        ms       = [int]$r.Ms
                        attempts = 1
                        exit     = 0
                        kind     = ''
                    }
                    Add-TextLine -Path (Join-Path $global:LogDir ("aws_calls_{0:yyyyMM}.jsonl" -f (Get-Date))) -Text (([PSCustomObject]$entry | ConvertTo-Json -Compress) + "`n")
                } catch { Write-RdsIgnored $_ }
            }
            continue
        }
        $errText = (@([string]$r.Err, [string]$r.Out) | Where-Object { $_ } ) -join "`n"
        $errText = $errText.Trim()
        if (-not $errText) { $errText = "AWS CLI exited with code $($r.Exit)" }
        $info = Get-AwsErrorInfo -Text $errText
        if ($info.Kind -eq 'Auth' -or $info.Kind -eq 'Throttling') {
            $map[$spec.Key] = & $runOne $spec
        } else {
            $map[$spec.Key] = [PSCustomObject]@{ Ok = $false; Data = $null; Raw = ([string]$r.Out).Trim(); Kind = $info.Kind; Error = $errText; Exit = [int]$r.Exit }
        }
    }
    return $map
}
