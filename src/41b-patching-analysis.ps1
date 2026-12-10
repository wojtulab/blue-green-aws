# --- PATCHING ANALYSIS (pre-check before Blue/Green patching): one CSV row per instance of the current profile ---
# Rules (owner's checklist): BG everywhere to keep the downtime short, except Oracle, engines without Blue/Green,
# read replicas (own action plan) and stopped instances. OS update only when it is pending AND some patching
# (BG deployment) happens anyway; with nothing to patch the OS update waits for the next month.
# Snagview names (customer data) come only from SnagviewMap in rds_bg_manager.settings.json, never from code.

function global:Get-PatchingEngineFamily {
    <#
    .DESCRIPTION
    Engine name from AWS (oracle-ee, postgres...) or from the customer's text (Oracle, PostgreSQL, Mariadb) -> one key.
    #>
    param([string]$Engine)
    $e = "$Engine".Trim().ToLowerInvariant()
    if ($e -like 'oracle*') { return 'oracle' }
    if ($e -like 'postgres*') { return 'postgres' }
    if ($e -like 'sqlserver*') { return 'sqlserver' }
    if ($e -like 'db2*') { return 'db2' }
    return $e
}

function global:ConvertFrom-PatchingRequestText {
    <#
    .DESCRIPTION
    Parses the customer's answer to the patching request (ticket text, pasted as is):
      1. RDS Oracle 19.0.0.0.ru-2026-07.mrp-2026-07.r1 -> 19.0.0.0.ru-2026-07.mrp-2026-09.r2
      2. RDS Mariadb ([MariaDB](https://...) , ...) 11.4.12 -> 11.4.13 + OS Update
      3. RDS Postgres 16.15 -> OS Update only
      Customer Prod (PROD) planned date: 21.10.2026 - confirmed
    Arrow: the Unicode arrow or '->'. List numbers, markdown links and text in parentheses are skipped; the source
    version is the last token before the arrow. 'X + OS Update' = engine change plus OS update (WithOS).
    A 'planned date' line gives a window; its environment is NONPROD for '(NON-PROD)', PROD for '(PROD)', else ''.
    Returns @{ Targets = @{ <family> = @{ From; To; OSOnly; WithOS } }; Windows = @(@{ Label; Env; Date; Confirmed }); Window = ''; Skipped; Duplicates }
    (Skipped = lines that look like data but were not understood, Duplicates = engines given twice - the last one wins,
    Raw = the text as pasted, so it can be edited again).
    Window is the manual-entry default; Get-PatchingWindow picks the date for an environment.
    #>
    param([AllowEmptyString()][string]$Text)
    $targets = @{}
    $windows = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[string]]::new()
    $dups = [System.Collections.Generic.List[string]]::new()
    # arrows: Unicode arrow, ->, =>, and en/em dash + '>' (what a ticket editor makes of '->')
    $arrow = '(?:' + [char]0x2192 + '|-+>|=>|' + [char]0x2013 + '>|' + [char]0x2014 + '>)'
    foreach ($raw in @("$Text" -split "`r?`n")) {
        # Normalize non-breaking spaces (Teams/Outlook/Jira copy-paste) to regular ASCII spaces
        $cleanRaw = "$raw" -replace "[\u00A0\u2007\u202F]", ' '
        $line = $cleanRaw -replace '^\s*\d+[.)]\s*', ''
        if ($line -match '(?i)^(.*?)planned\s+date\s*:?\s*([^\s:-].*?)\s*(?:-\s*confirmed)?\s*$') {
            $label = ($Matches[1] -replace '\s{2,}', ' ').Trim()
            $date = ($Matches[2] -replace '\s{2,}', ' ').Trim()   # before the next -match: it overwrites $Matches
            $confirmed = $line -match '(?i)confirmed\s*$'
            $envName = if ($label -match '(?i)\b(non[-\s]?prod|pre[-\s]?prod|preprod|staging|stg|uat|qa|test|dev)\b') { 'NONPROD' } elseif ($label -match '(?i)\bprod\b') { 'PROD' } else { '' }
            $windows.Add([PSCustomObject]@{ Label = $label.TrimEnd(':'); Env = $envName; Date = $date; Confirmed = $confirmed })
            continue
        }
        $line = ($line -replace '\[[^\]]*\]\([^)]*\)', ' ') -replace '\([^)]*\)', ' '
        if ($line -notmatch "^\s*RDS\s+([A-Za-z0-9-]+)\s+(.*?)$arrow\s*(.+?)\s*$") {
            # not understood: report it when it looks like data (an arrow, 'RDS <x> ... digit', or 'planned')
            if ($line -match $arrow -or $line -match '(?i)^\s*RDS\s+\S+.*\d' -or $line -match '(?i)planned') { $skipped.Add($cleanRaw.Trim()) }
            continue
        }
        $family = Get-PatchingEngineFamily $Matches[1]
        $to = $Matches[3].Trim()
        $left = @($Matches[2].Trim() -split '\s+' | Where-Object { $_ })
        $from = if ($left.Count) { $left[-1] } else { '' }
        $osOnly = $to -match '(?i)^OS\s*Update'
        $withOs = $false
        if (-not $osOnly -and $to -match '(?i)^(\S+)\s*\+\s*OS\s*Update') { $to = $Matches[1]; $withOs = $true }
        if ($targets.ContainsKey($family)) { $dups.Add($family) }
        $targets[$family] = [PSCustomObject]@{ From = $from; To = $(if ($osOnly) { '' } else { $to }); OSOnly = $osOnly; WithOS = $withOs }
    }
    return [PSCustomObject]@{ Targets = $targets; Windows = $windows.ToArray(); Window = ''; Skipped = $skipped.ToArray(); Duplicates = $dups.ToArray(); Raw = "$Text" }
}

function global:Get-PatchingProfileWindows {
    <#
    .DESCRIPTION
    When a pasted ticket holds dates for multiple profiles/accounts, narrows the window list to lines whose Label
    best matches identifying tokens of -ProfileName (highest token score > 0; generic words like prod/nonprod/test/
    aws/rds/ro/rw are ignored). If no line matches the profile name, returns all windows unchanged.
    #>
    param([object[]]$Windows, [string]$ProfileName = '')
    $list = @($Windows | Where-Object { $_ })
    if ($list.Count -le 1 -or [string]::IsNullOrWhiteSpace($ProfileName)) { return $list }
    $generic = @('aws', 'rds', 'sso', 'ro', 'rw', 'readonly', 'admin', 'poweruser', 'prod', 'nonprod', 'non', 'test', 'dev', 'uat', 'stg', 'stage', 'int', 'qa', 'live', 'db', 'dba', 'eu', 'us', 'ap', 'west', 'east', 'central', 'north', 'south')
    $tokens = @($ProfileName -split '[^A-Za-z0-9]+' | Where-Object { $_.Length -ge 3 -and $generic -notcontains $_.ToLowerInvariant() } | Select-Object -Unique)
    if ($tokens.Count -eq 0) { return $list }
    $scored = @($list | ForEach-Object {
        $lbl = [string]$_.Label
        $score = 0
        foreach ($tok in $tokens) {
            if ($lbl -match ("(?i)(?<![A-Za-z0-9])" + [regex]::Escape($tok) + "(?![A-Za-z0-9])")) { $score++ }
        }
        [PSCustomObject]@{ Win = $_; Score = $score }
    })
    $maxScore = ($scored | Measure-Object -Property Score -Maximum).Maximum
    if ($maxScore -gt 0) { return @($scored | Where-Object { $_.Score -eq $maxScore } | ForEach-Object { $_.Win }) }
    return $list
}

function global:Get-PatchingWindow {
    <#
    .DESCRIPTION
    Maintenance window text for an environment: optionally narrowed to lines matching -ProfileName first, then
    the date labelled with that environment; else the only date for this profile/text; else the only unlabeled date
    (when no date has an environment); else the manual default (Request.Window); else ''.
    #>
    param($Request, [string]$EnvName = '', [string]$ProfileName = '')
    if (-not $Request) { return '' }
    $w = @(Get-PatchingProfileWindows -Windows @($Request.Windows) -ProfileName $ProfileName)   # manual entry has no Windows
    if ($EnvName) { $hit = @($w | Where-Object { $_.Env -eq $EnvName }); if ($hit.Count -eq 1) { return [string]$hit[0].Date } }
    # one date in the text (or narrowed to this profile) applies to everything - unless it is labelled with another environment
    if ($w.Count -eq 1 -and (-not $w[0].Env -or -not $EnvName)) { return [string]$w[0].Date }
    $free = @($w | Where-Object { -not $_.Env })
    if ($free.Count -eq 1 -and -not @($w | Where-Object { $_.Env }).Count) { return [string]$free[0].Date }
    return "$($Request.Window)"
}

function global:Get-PatchingUpgradeKind {
    # '' = no engine change; 'major' when the first version number differs, else 'minor' (Oracle RU/MRP = minor).
    param([string]$Current, [string]$Target)
    if (-not $Target -or $Target -eq $Current) { return '' }
    if ("$Current".Split('.')[0] -ne "$Target".Split('.')[0]) { return 'major' }
    return 'minor'
}

function global:Get-PatchingBGDecision {
    <#
    .DESCRIPTION
    'Blue Green needed' value. Input: Engine, Status, IsReadReplica, OSPending (bool), HasTarget (customer answered
    for this engine), OSOnly, Target, Current. First matching rule wins.
    #>
    param([Parameter(Mandatory = $true)]$Row)
    $family = Get-PatchingEngineFamily $Row.Engine
    if ($family -eq 'oracle') { return 'N (oracle)' }
    if ($family -in 'sqlserver', 'db2') { return 'N (engine not supported)' }
    if ($Row.PSObject.Properties['HasMasterSecret'] -and $Row.HasMasterSecret) { return 'N (Secrets Manager)' }
    if ($Row.IsReadReplica) { return 'N (RR)' }
    if ($Row.Status -eq 'stopped') { return 'N (RDS in stopped state)' }
    if (-not $Row.HasTarget -and -not $Row.OSPending) { return 'TBD (no target version)' }
    $engineChange = (-not $Row.OSOnly) -and $Row.Target -and ($Row.Target -ne $Row.Current)
    if (-not $engineChange -and -not $Row.OSPending) { return 'N (nothing to patch, OS next month)' }
    return 'Y'
}

function global:Get-PatchingBlueGreenMembers {
    # Unfinished Blue/Green deployments -> @{ Greens = green id -> $true; GreenOf = blue id -> 'green-id (STATUS)' }.
    param([object[]]$Deployments = @())
    $greens = @{}
    $greenOf = @{}
    foreach ($d in @($Deployments | Where-Object { $_ -and $_.Status -notin 'SWITCHOVER_COMPLETED', 'DELETING' })) {
        $pairs = @(@($d.SwitchoverDetails) | Where-Object { $_ -and $_.SourceMember -and $_.TargetMember })
        if (-not $pairs.Count -and $d.Source -and $d.Target) { $pairs = @([PSCustomObject]@{ SourceMember = $d.Source; TargetMember = $d.Target }) }
        foreach ($p in $pairs) {
            $src = Get-InstanceIdFromArn ([string]$p.SourceMember)
            $tgt = Get-InstanceIdFromArn ([string]$p.TargetMember)
            $greens[$tgt] = $true
            $greenOf[$src] = "$tgt ($($d.Status))"
        }
    }
    return [PSCustomObject]@{ Greens = $greens; GreenOf = $greenOf }
}

function global:Get-PatchingAnalysisRows {
    <#
    .DESCRIPTION
    Builds the report rows (column names as in the customer checklist).
    -Instances: describe-db-instances objects. -Pending: Get-PendingMaintenanceFlat rows.
    -Request: ConvertFrom-PatchingRequestText result (or $null). -SnagviewMap: hashtable instanceId -> name.
    -PreviousIds: instance ids of the previous report ($null = no previous report, no NEW/REMOVED marks).
    -EnvPatterns: PatchingEnvPatterns; the window of each row is the one of its environment (Get-PatchingWindow).
    -Deployments: describe-blue-green-deployments objects. Green instances of an unfinished deployment are left
    out (AWS creates them on the new OS, so they never have a pending OS update) and their blue gets a comment.
    Old Blue instances left after a switchover (name ends with -old1, -old2...) are left out as well.
    #>
    param(
        [object[]]$Instances = @(),
        [object[]]$Pending = @(),
        $Request = $null,
        [hashtable]$SnagviewMap = @{},
        [string[]]$PreviousIds = $null,
        [object[]]$Deployments = @(),
        [System.Collections.IDictionary]$EnvPatterns = $null,
        [string]$ProfileName = '',
        [string]$ForceEnv = '',
        [string[]]$MissingScopeIds = @()
    )
    $bg = Get-PatchingBlueGreenMembers -Deployments $Deployments
    $greens = $bg.Greens
    $greenOf = $bg.GreenOf
    $targets = if ($Request -and $Request.Targets) { $Request.Targets } else { @{} }
    $map = if ($SnagviewMap) { $SnagviewMap } else { @{} }
    $rows = [System.Collections.Generic.List[object]]::new()
    $seen = @{}

    foreach ($inst in @($Instances | Where-Object { $_ -and $_.DBInstanceIdentifier } | Sort-Object DBInstanceIdentifier)) {
        $id = [string]$inst.DBInstanceIdentifier
        $seen[$id] = $true
        if ($greens.ContainsKey($id) -or $id -match '-old\d+$') { continue }   # green of an unfinished BG / old Blue after a switchover
        $current = [string]$inst.EngineVersion
        $status = [string]$inst.DBInstanceStatus
        $comments = [System.Collections.Generic.List[string]]::new()
        $rowEnv = if ($ForceEnv) { $ForceEnv } else { Get-PatchingEnvironment -Id $id -Patterns $EnvPatterns }
        $window = Get-PatchingWindow -Request $Request -EnvName $rowEnv -ProfileName $ProfileName

        $mine = @($Pending | Where-Object { $_.InstanceID -eq $id })
        $os = @($mine | Where-Object { $_.Action -eq 'system-update' })
        foreach ($o in $os) {
            $c = "OS update $($o.Status)"
            if ($o.AutoApplied) { $c += ", auto-apply $($o.AutoApplied)" }
            $comments.Add($c)
        }
        foreach ($a in @($mine | Where-Object { $_.Action -ne 'system-update' } | Select-Object -ExpandProperty Action -Unique)) { $comments.Add("pending: $a") }

        $t = $targets[(Get-PatchingEngineFamily $inst.Engine)]
        $upgrade = ''
        if ($t) {
            # OS only = no engine change: the target column holds the current version (as in the manual checklist);
            # whether an OS update is really due is the 'OS Update' column (pending system-update in AWS).
            if ($t.OSOnly) { $upgrade = $current; $comments.Add('customer: OS Update only') }
            else {
                $upgrade = $t.To
                if ($t.WithOS) { $comments.Add('customer: + OS Update') }
                $kind = Get-PatchingUpgradeKind -Current $current -Target $t.To
                if ($kind) { $comments.Add("$kind upgrade") }
            }
            if ($t.From -and $t.From -ne $current) { $comments.Add("current $current != request $($t.From)") }
        }

        $isRR = -not [string]::IsNullOrEmpty([string]$inst.ReadReplicaSourceDBInstanceIdentifier)
        if ($isRR) { $comments.Add("RR of $($inst.ReadReplicaSourceDBInstanceIdentifier) - delete before BG, recreate after") }
        $ownedRrs = @()
        if ($inst.PSObject.Properties['ReadReplicaDBInstanceIdentifiers'] -and $inst.ReadReplicaDBInstanceIdentifiers) {
            $ownedRrs += @($inst.ReadReplicaDBInstanceIdentifiers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        }
        if ($inst.PSObject.Properties['ReadReplicaDBClusterIdentifiers'] -and $inst.ReadReplicaDBClusterIdentifiers) {
            $ownedRrs += @($inst.ReadReplicaDBClusterIdentifiers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
        }
        if ($ownedRrs.Count -gt 0) { $comments.Add("Has RR: $($ownedRrs -join ', ') - delete before BG, recreate after") }
        $hasMasterSecret = [bool](Get-RdsMasterSecretArn -Resource $inst)
        if ($hasMasterSecret) { $comments.Add('Master password in Secrets Manager (AWS blocks Blue/Green - use in-place upgrade)') }
        if ($greenOf.ContainsKey($id)) { $comments.Add("BG deployment exists: green $($greenOf[$id])") }
        if ($status -and $status -notin 'available', 'stopped') { $comments.Add("status: $status") }

        $snag = if ($map.ContainsKey($id) -and $map[$id]) { [string]$map[$id] } else { $comments.Add('no Snagview mapping'); 'N/A' }

        $bg = Get-PatchingBGDecision -Row ([PSCustomObject]@{
            Engine = $inst.Engine; Status = $status; IsReadReplica = $isRR; HasMasterSecret = $hasMasterSecret; OSPending = ($os.Count -gt 0)
            HasTarget = [bool]$t; OSOnly = [bool]($t -and $t.OSOnly); Target = $(if ($t) { $t.To } else { '' }); Current = $current
        })

        $rows.Add([PSCustomObject][ordered]@{
            'Instance ID'                    = $id
            'Engine'                         = [string]$inst.Engine
            'Current Version'                = $current
            'Upgrade Versions'               = $upgrade
            'OS Update'                      = $(if ($os.Count) { 'Y' } else { 'N' })
            'Storage Optimization available' = $(if ($inst.IsStorageConfigUpgradeAvailable -eq $true) { 'Y' } else { 'N' })
            'Maintenance Window'             = $window
            'Blue Green needed'              = $bg
            'Comments'                       = ($comments -join '; ')
            'Snagview name'                  = $snag
            'List change'                    = $(if ($null -ne $PreviousIds -and $PreviousIds -notcontains $id) { 'NEW' } else { '' })
        })
    }

    foreach ($miss in @($MissingScopeIds | Where-Object { $_ -and -not $seen.ContainsKey($_) } | Sort-Object -Unique)) {
        $seen[$miss] = $true
        $rows.Add([PSCustomObject][ordered]@{
            'Instance ID' = $miss; 'Engine' = ''; 'Current Version' = ''; 'Upgrade Versions' = ''; 'OS Update' = ''
            'Storage Optimization available' = ''; 'Maintenance Window' = ''; 'Blue Green needed' = ''
            'Comments' = 'listed in scope file, not found in AWS'
            'Snagview name' = $(if ($map.ContainsKey($miss)) { [string]$map[$miss] } else { 'N/A' })
            'List change' = 'MISSING IN AWS'
        })
    }

    foreach ($old in @($PreviousIds | Where-Object { $_ -and -not $seen.ContainsKey($_) } | Sort-Object -Unique)) {
        $rows.Add([PSCustomObject][ordered]@{
            'Instance ID' = $old; 'Engine' = ''; 'Current Version' = ''; 'Upgrade Versions' = ''; 'OS Update' = ''
            'Storage Optimization available' = ''; 'Maintenance Window' = ''; 'Blue Green needed' = ''
            'Comments' = 'not found in AWS (was in the previous report)'
            'Snagview name' = $(if ($map.ContainsKey($old)) { [string]$map[$old] } else { 'N/A' })
            'List change' = 'REMOVED'
        })
    }
    return $rows.ToArray()
}

function global:Get-PatchingEnvironment {
    <#
    .DESCRIPTION
    Environment of an instance by its name: the first PatchingEnvPatterns entry (name -> regex, settings file)
    whose regex matches the identifier; '' when none matches. One AWS profile can hold PROD and NONPROD.
    #>
    param([string]$Id, [System.Collections.IDictionary]$Patterns)
    if ($Patterns) {
        foreach ($k in @($Patterns.Keys)) { if ($Id -match $Patterns[$k]) { return [string]$k } }
    }
    return ''
}

function global:Get-PatchingPreviousIds {
    # Instance ids from the newest report CSV (-ReportName) of this profile/account in the reports folder; $null when none.
    param([string]$ReportName = 'PatchingAnalysis')
    $prefix = (Get-ExportFileBaseName -DefaultFileName $ReportName) -replace '_\d{8}-\d{6}$', ''
    $dir = Get-ExportReportsDirectory
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $file = Get-ChildItem -LiteralPath $dir -Filter "$prefix`_*.csv" -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $file) { return $null }
    Write-Host "Previous report: $($file.Name)" -ForegroundColor DarkGray
    $ids = @(Import-Csv -LiteralPath $file.FullName -Encoding UTF8 | Where-Object { $_.'List change' -ne 'REMOVED' } | ForEach-Object { $_.'Instance ID' } | Where-Object { $_ })
    return [string[]]$ids
}

function global:Get-PatchingRequestSchemaText {
    # The format the parser reads. One line per item; everything else in the text is ignored.
    return @'
Schema (one item per line, other lines are ignored):
  [<label>] [(PROD)|(NON-PROD)] planned date: <date text> [- confirmed]
  RDS <engine> <current version> -> <target version>
  RDS <engine> <current version> -> OS Update only
  RDS <engine> <current version> -> <target version> + OS Update
Rules: <engine> = oracle / mariadb / postgres / mysql ... (one line per engine); the arrow is -> or the Unicode arrow;
  list numbers, markdown links and text in () are skipped; (PROD) / (NON-PROD) in the date line sets its environment,
  a date line without it has no environment; a single date line applies to everything.
Example:
  PROD planned date: 21.10.2026 - confirmed
  NON-PROD planned date: 19.10.2026 - confirmed
  RDS mariadb 11.4.12 -> 11.4.13 + OS Update
  RDS postgres 16.15 -> OS Update only
'@
}

function global:Format-PatchingRequestText {
    # The parsed request written back in the schema above (paste it back after editing).
    param($Request)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($w in @($Request.Windows | Where-Object { $_ })) {
        $label = if ($w.Label) { $w.Label } elseif ($w.Env -eq 'NONPROD') { 'NON-PROD' } else { $w.Env }
        $out.Add((("$label planned date: $($w.Date)" + $(if ($w.Confirmed) { ' - confirmed' } else { '' })).Trim()))
    }
    foreach ($k in @($Request.Targets.Keys | Sort-Object)) {
        $t = $Request.Targets[$k]
        $to = if ($t.OSOnly) { 'OS Update only' } elseif ($t.WithOS) { "$($t.To) + OS Update" } else { $t.To }
        $out.Add((("RDS $k $($t.From) -> $to") -replace '\s{2,}', ' '))
    }
    return ($out -join "`n")
}

function global:Get-PatchingRequestFindings {
    <#
    .DESCRIPTION
    Validates a parsed request against the profile's instances. Returns @{ Level = 'ERROR'|'WARN'|'OK'; Text }.
    ERROR = something in the text was not understood or no data; WARN = understood but suspicious.
    #>
    param($Request, [object[]]$Instances = @(), [string]$ProfileName = '', [string]$SelectedEnv = '')
    $f = [System.Collections.Generic.List[object]]::new()
    $add = { param($l, $t) $f.Add([PSCustomObject]@{ Level = $l; Text = $t }) }
    foreach ($l in @($Request.Skipped)) { & $add 'ERROR' "not understood: $l" }
    foreach ($d in @($Request.Duplicates)) { & $add 'WARN' "engine '$d' given twice - the last line is used" }
    $allWins = @($Request.Windows | Where-Object { $_ })
    $wins = @(Get-PatchingProfileWindows -Windows $allWins -ProfileName $ProfileName)
    if ($SelectedEnv -and $SelectedEnv -notin 'ALL', 'SPLIT') {
        $envWins = @($wins | Where-Object { $_.Env -eq $SelectedEnv })
        if ($envWins.Count -gt 0) { $wins = $envWins }
    }
    if (-not $wins.Count -and -not $Request.Window) { & $add 'WARN' "no 'planned date' line - Maintenance Window stays empty" }
    foreach ($w in $wins) {
        if ($w.Date -notmatch '\d{1,2}\.\d{1,2}\.\d{4}') { & $add 'WARN' "date without dd.mm.yyyy: '$($w.Date)' ($($w.Label))" }
        if (-not $w.Confirmed) { & $add 'WARN' "date not marked confirmed: '$($w.Date)' ($($w.Label))" }
    }
    if ($wins.Count -gt 1 -and @($wins | Where-Object { -not $_.Env }).Count) {
        $hasSelected = ($SelectedEnv -and $SelectedEnv -notin 'ALL', 'SPLIT' -and (Get-PatchingWindow -Request $Request -EnvName $SelectedEnv -ProfileName $ProfileName))
        if (-not $hasSelected) {
            & $add 'WARN' "date line(s) without (PROD)/(NON-PROD): $((@($wins | Where-Object { -not $_.Env } | ForEach-Object { $_.Label + ' ' + $_.Date })) -join '; ') - used only when no date has an environment"
        }
    }
    foreach ($g in @($wins | Where-Object { $_.Env } | Group-Object Env | Where-Object { $_.Count -gt 1 })) {
        & $add 'WARN' "two dates for $($g.Name) ($((@($g.Group.Date)) -join '; ')) - Maintenance Window stays empty"
    }
    if (-not $Request.Targets.Count) { & $add 'ERROR' "no 'RDS <engine> <from> -> <to>' line found" }
    $current = @{}
    foreach ($g in @($Instances | Where-Object { $_.Engine } | Group-Object { Get-PatchingEngineFamily $_.Engine })) {
        $current[$g.Name] = @($g.Group | ForEach-Object { [string]$_.EngineVersion } | Sort-Object -Unique)
    }
    foreach ($k in @($Request.Targets.Keys | Sort-Object)) {
        $t = $Request.Targets[$k]
        if (-not $current.ContainsKey($k)) { & $add 'WARN' "engine '$k' from the text is not on this profile (known: $((@($current.Keys | Sort-Object)) -join ', '))"; continue }
        if ($t.From -and $current[$k] -notcontains $t.From) { & $add 'WARN' "${k}: the text says current $($t.From), AWS has $($current[$k] -join ', ')" }
        if (-not $t.OSOnly -and $t.To -match '\s') { & $add 'ERROR' "${k}: target '$($t.To)' has spaces - write '<version> + OS Update' for engine plus OS update" }
        elseif (-not $t.OSOnly -and $t.To -notmatch '\d') { & $add 'ERROR' "${k}: target '$($t.To)' does not look like a version" }
        if (-not $t.OSOnly -and $t.To -and $t.To -eq $t.From -and -not $t.WithOS) { & $add 'WARN' "${k}: target equals current ($($t.To)) - nothing to patch" }
    }
    foreach ($k in @($current.Keys | Sort-Object)) {
        if (-not $Request.Targets.ContainsKey($k)) { & $add 'WARN' "engine '$k' is on this profile but not in the text - its rows get TBD" }
    }
    if (-not $f.Count) { & $add 'OK' 'text understood, nothing suspicious' }
    return $f.ToArray()
}

function global:Format-PatchingRequestSummary {
    <#
    .DESCRIPTION
    Plain-words summary of how the text was understood: dates per environment and, per engine, the change and how
    many instances of this profile it applies to. Returns @{ Text; Color } lines.
    #>
    param($Request, [object[]]$Instances = @(), [string]$ProfileName = '', [string]$SelectedEnv = '')
    $o = [System.Collections.Generic.List[object]]::new()
    $add = { param($t, $c) $o.Add([PSCustomObject]@{ Text = $t; Color = $c }) }
    & $add 'Dates (maintenance window):' 'White'
    $wins = @($Request.Windows | Where-Object { $_ })
    if ($wins.Count) {
        $profWins = @(Get-PatchingProfileWindows -Windows $wins -ProfileName $ProfileName)
        foreach ($w in $wins) {
            $envText = if ($w.Env) { $w.Env } else { '(no environment)' }
            $inProf = ($profWins -contains $w)
            $usedForEnv = $inProf -and (-not $SelectedEnv -or $SelectedEnv -in 'ALL', 'SPLIT' -or -not $w.Env -or $w.Env -eq $SelectedEnv)
            if ($ProfileName -or ($SelectedEnv -and $SelectedEnv -notin 'ALL', 'SPLIT')) {
                $tag = if ($usedForEnv) { ' [USED]' } else { ' [other profile/env - ignored]' }
                $col = if ($usedForEnv) { 'Green' } else { 'DarkGray' }
            } else {
                $tag = ''
                $col = 'Gray'
            }
            & $add ("  {0,-16} {1}{2}   <- {3}{4}" -f $envText, $w.Date, $(if ($w.Confirmed) { ' (confirmed)' } else { ' (NOT confirmed)' }), $w.Label, $tag) $col
        }
    } elseif ($Request.Window) { & $add "  $($Request.Window)   (entered manually)" 'Gray' }
    else { & $add '  none' 'Yellow' }
    & $add 'Versions:' 'White'
    $byFam = @{}
    foreach ($g in @($Instances | Where-Object { $_.Engine } | Group-Object { Get-PatchingEngineFamily $_.Engine })) { $byFam[$g.Name] = $g.Group }
    foreach ($k in @($Request.Targets.Keys | Sort-Object)) {
        $t = $Request.Targets[$k]
        $what = if ($t.OSOnly) { 'OS Update only (no engine change)' } elseif ($t.WithOS) { "$($t.To) + OS Update" } else { "$($t.To) (engine only; OS update just when pending)" }
        $from = if ($t.From) { $t.From } else { '?' }
        $n = if ($byFam.ContainsKey($k)) { $byFam[$k].Count } else { 0 }
        & $add ("  {0,-10} {1} -> {2}   [{3} instance(s) on this profile]" -f $k, $from, $what, $n) $(if ($n) { 'Gray' } else { 'Yellow' })
    }
    if (-not $Request.Targets.Count) { & $add '  none' 'Yellow' }
    foreach ($k in @($byFam.Keys | Sort-Object)) {
        if (-not $Request.Targets.ContainsKey($k)) { & $add ("  {0,-10} not in the text   [{1} instance(s) on this profile -> TBD]" -f $k, $byFam[$k].Count) 'Yellow' }
    }
    return $o.ToArray()
}

function global:Edit-PatchingText {
    # Opens the text in an editor (Notepad on Windows, $env:VISUAL/$env:EDITOR/nano/vi elsewhere) and returns the
    # saved text; $null when no editor could be started.
    param([string]$Text)
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("patching_text_" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
    try {
        [System.IO.File]::WriteAllText($path, "$Text", (New-Object System.Text.UTF8Encoding($true)))
        $editor = if ($global:IsWindowsOS) { 'notepad.exe' } else { @($env:VISUAL, $env:EDITOR, 'nano', 'vi') | Where-Object { $_ } | Select-Object -First 1 }
        Write-Host "Opening $editor - edit the text, save it and close the window." -ForegroundColor Cyan
        Start-Process -FilePath $editor -ArgumentList "`"$path`"" -Wait -NoNewWindow:(-not $global:IsWindowsOS)
        # the new Windows Notepad can hand the file to a running instance and return at once - so confirm explicitly
        Read-Host 'Press Enter when the file is saved and the editor is closed' | Out-Null
        return "$(Get-Content -LiteralPath $path -Raw -Encoding UTF8)"
    } catch {
        Write-Host "Cannot open an editor ($($_.Exception.Message)) - use 'Paste the text again'." -ForegroundColor Yellow
        return $null
    } finally {
        Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
    }
}

function global:Confirm-PatchingRequest {
    <#
    .DESCRIPTION
    Confirmation step after the text was read: shows how the script understood it and the validator's findings.
    The user accepts, edits the pasted text (editor), edits the normalized text, pastes again, or cancels; after
    every change the text is read again and shown again. Returns the accepted request or $null.
    #>
    param($Request, [object[]]$Instances = @(), [scriptblock]$ReadText, [scriptblock]$EditText = { param($t) Edit-PatchingText -Text $t }, [string]$ProfileName = '', [string]$SelectedEnv = '')
    while ($true) {
        $findings = @(Get-PatchingRequestFindings -Request $Request -Instances $Instances -ProfileName $ProfileName -SelectedEnv $SelectedEnv)
        Write-Host ""
        Write-Host "HOW THE SCRIPT UNDERSTOOD THE TEXT:" -ForegroundColor Cyan
        foreach ($l in @(Format-PatchingRequestSummary -Request $Request -Instances $Instances -ProfileName $ProfileName -SelectedEnv $SelectedEnv)) { Write-Host "  $($l.Text)" -ForegroundColor $l.Color }
        Write-Host "Validation:" -ForegroundColor Cyan
        foreach ($x in $findings) {
            $c = switch ($x.Level) { 'ERROR' { 'Red' } 'WARN' { 'Yellow' } default { 'Green' } }
            Write-Host ("  [{0}] {1}" -f $x.Level, $x.Text) -ForegroundColor $c
        }
        $bad = @($findings | Where-Object { $_.Level -ne 'OK' }).Count
        if ($bad) { Write-Host ""; Write-Host (Get-PatchingRequestSchemaText) -ForegroundColor DarkGray }
        $opts = @('Accept - this is what I meant', 'Edit the pasted text (opens an editor)', 'Edit the normalized text (opens an editor)', 'Paste the text again', 'Cancel')
        $r = Resolve-MenuResult -Result (Show-Menu -Title 'BG patching analysis: is the text understood correctly?' -Options $opts) -Count $opts.Count -ExcludeLast 1
        if ($r.Action -ne 'Selected') { return $null }
        if ($r.Index -eq 0) {
            if (@($findings | Where-Object { $_.Level -eq 'ERROR' }).Count) {
                if ("$(Read-Host 'There are ERRORs - continue anyway? (y/N)')".Trim() -notmatch '^(?i)y') { continue }
            }
            return $Request
        }
        $text = switch ($r.Index) {
            1 { & $EditText $Request.Raw }
            2 { & $EditText (Format-PatchingRequestText -Request $Request) }
            default { & $ReadText }
        }
        if ($null -eq $text) {
            if ($r.Index -eq 3) { return $null }
            continue   # editor not available: keep the current text and ask again
        }
        $Request = ConvertFrom-PatchingRequestText -Text $text
    }
}

function global:Read-PatchingText {
    # Pasted text (finish with END) or the content of a .txt file when the first line is a path; $null = nothing read.
    Write-Host "Paste the text, finish with a line END (or type a path to a .txt file):" -ForegroundColor Cyan
    $lines = [System.Collections.Generic.List[string]]::new()
    while ($true) {
        $l = "$(Read-Host)"
        if ($lines.Count -eq 0 -and $l.Trim() -and (Test-Path -LiteralPath $l.Trim().Trim('"') -PathType Leaf)) {
            return (Get-Content -LiteralPath $l.Trim().Trim('"') -Raw -Encoding UTF8)
        }
        if ($l.Trim() -eq 'END') { break }
        $lines.Add($l)
    }
    return ($lines -join "`n")
}

function global:Read-PatchingRequest {
    <#
    .DESCRIPTION
    Asks for the customer's answer: pasted text / .txt file, manual input per engine, or none (list for the request).
    Returns a ConvertFrom-PatchingRequestText-shaped object, @{} targets for "none", $null when cancelled.
    #>
    param([object[]]$Instances = @(), [string]$ProfileName = '', [string]$SelectedEnv = '')
    $hasCached = (-not [string]::IsNullOrWhiteSpace([string]$script:LastPatchingRequestRaw))
    $opts = [System.Collections.Generic.List[string]]::new()
    $opts.Add('Paste customer answer (or path to .txt)')
    if ($hasCached) { $opts.Add("Reuse last pasted text (from $($script:LastPatchingRequestAt))") }
    $opts.Add('Enter target versions manually (per engine)')
    $opts.Add('No data yet (list for the request)')
    $opts.Add('Cancel')
    $r = Resolve-MenuResult -Result (Show-Menu -Title 'BG patching analysis: target versions' -Options $opts.ToArray()) -Count $opts.Count -ExcludeLast 1
    if ($r.Action -ne 'Selected') { return $null }
    $choice = $opts[$r.Index]
    if ($choice -like 'Paste customer answer*') {
        $text = Read-PatchingText
        if ($null -eq $text) { return $null }
        $req = Confirm-PatchingRequest -Request (ConvertFrom-PatchingRequestText -Text $text) -Instances $Instances -ReadText { Read-PatchingText } -ProfileName $ProfileName -SelectedEnv $SelectedEnv
        if ($req -and -not [string]::IsNullOrWhiteSpace([string]$req.Raw)) {
            $script:LastPatchingRequestRaw = [string]$req.Raw
            $script:LastPatchingRequestAt = (Get-Date -Format 'HH:mm')
        }
        return $req
    }
    if ($choice -like 'Reuse last pasted text*') {
        $req = Confirm-PatchingRequest -Request (ConvertFrom-PatchingRequestText -Text $script:LastPatchingRequestRaw) -Instances $Instances -ReadText { Read-PatchingText } -ProfileName $ProfileName -SelectedEnv $SelectedEnv
        if ($req -and -not [string]::IsNullOrWhiteSpace([string]$req.Raw)) {
            $script:LastPatchingRequestRaw = [string]$req.Raw
            $script:LastPatchingRequestAt = (Get-Date -Format 'HH:mm')
        }
        return $req
    }
    if ($choice -like 'Enter target versions manually*') {
        $targets = @{}
        foreach ($g in @($Instances | Where-Object { $_.Engine } | Group-Object { Get-PatchingEngineFamily $_.Engine } | Sort-Object Name)) {
            $versions = (@($g.Group | ForEach-Object { [string]$_.EngineVersion } | Sort-Object -Unique)) -join ', '
            $a = "$(Read-Host "$($g.Name) (current: $versions) - target version, 'os' = OS Update only, Enter = no data")".Trim()
            if (-not $a) { continue }
            $os = $a -eq 'os'
            $targets[$g.Name] = [PSCustomObject]@{ From = ''; To = $(if ($os) { '' } else { $a }); OSOnly = $os }
        }
        $w = "$(Read-Host 'Maintenance window text (e.g. 18.11.2026 09:00-11:00 AM CEST), Enter = empty')".Trim()
        return [PSCustomObject]@{ Targets = $targets; Windows = @(); Window = $w; Skipped = @(); Duplicates = @() }
    }
    return [PSCustomObject]@{ Targets = @{}; Windows = @(); Window = ''; Skipped = @(); Duplicates = @() }
}

function Test-ClientMatch {
    # A client-specific report runs only for the SSO session saved in Settings (PatchingClient, MinorSheetClient).
    param([string]$Configured, [string]$Session)
    return (-not [string]::IsNullOrWhiteSpace($Configured)) -and ($Session -eq $Configured)
}

function global:Get-PatchingScopeFilePath {
    # Path to the local per-profile/per-environment scope file: clients\scope_<profile>_<ENV>.txt (never committed).
    param([string]$ProfileName, [string]$EnvName, [string]$ClientsDir = '')
    $dir = if ($ClientsDir) { $ClientsDir } else { Join-Path (Get-RdsRootPath) 'clients' }
    $safeProf = Get-ExportSafeFileName -Name ([string]$ProfileName)
    $safeEnv = Get-ExportSafeFileName -Name ([string]$EnvName)
    return Join-Path $dir ("scope_{0}_{1}.txt" -f $safeProf, $safeEnv)
}

function global:Read-PatchingScopeList {
    <#
    .DESCRIPTION
    Reads a scope file (one RDS Instance ID per line; blank lines and #/; comments ignored; first token before
    tab/comma taken if pasted from a table). Returns $null when the file does not exist or has no entries (no filtering).
    #>
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $out = [System.Collections.Generic.List[string]]::new()
    $seen = @{}
    foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
        $line = ("$raw" -replace "[\u00A0\u2007\u202F]", ' ').Trim()
        if (-not $line -or $line.StartsWith('#') -or $line.StartsWith(';')) { continue }
        $id = ($line -split "[\t,;]")[0].Trim().Trim('"').Trim("'")
        if (-not $id) { continue }
        $key = $id.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $out.Add($id)
        }
    }
    if ($out.Count -eq 0) { return $null }
    return $out.ToArray()
}

function global:Get-PatchingScopedInstances {
    # Filters AWS instances to those listed in -ScopeIds (case-insensitive). Returns Matched, Missing, SkippedCount.
    param([object[]]$Instances = @(), [string[]]$ScopeIds = @())
    $all = @($Instances | Where-Object { $_ -and $_.DBInstanceIdentifier })
    $wanted = @{}
    foreach ($s in @($ScopeIds | Where-Object { $_ })) { $wanted["$s".ToLowerInvariant()] = [string]$s }
    $matched = [System.Collections.Generic.List[object]]::new()
    $foundKeys = @{}
    foreach ($i in $all) {
        $k = ([string]$i.DBInstanceIdentifier).ToLowerInvariant()
        if ($wanted.ContainsKey($k)) {
            $matched.Add($i)
            $foundKeys[$k] = $true
        }
    }
    $missing = @($ScopeIds | Where-Object { $_ -and -not $foundKeys.ContainsKey("$_".ToLowerInvariant()) })
    return [PSCustomObject]@{
        Matched      = $matched.ToArray()
        Missing      = $missing
        SkippedCount = ($all.Count - $matched.Count)
    }
}

function global:Edit-PatchingScopeFile {
    # Opens clients\scope_<profile>_<ENV>.txt in an editor (creates folder + template if missing) and reports count.
    param([string]$ProfileName, [string]$EnvName, [string]$ClientsDir = '')
    $path = Get-PatchingScopeFilePath -ProfileName $ProfileName -EnvName $EnvName -ClientsDir $ClientsDir
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $tpl = @(
            "# BG Patching Analysis scope for profile '$ProfileName' ($EnvName)"
            "# One RDS DBInstanceIdentifier per line. Blank lines and lines starting with # are ignored."
            "# Delete all machine names (or remove this file) to include all instances from AWS again."
            ""
        ) -join [Environment]::NewLine
        Write-AtomicTextFile -Path $path -Text $tpl
    }
    $editor = if ($global:IsWindowsOS) { 'notepad.exe' } else { @($env:VISUAL, $env:EDITOR, 'nano', 'vi') | Where-Object { $_ } | Select-Object -First 1 }
    Write-Host "Opening scope file: $path" -ForegroundColor Cyan
    try {
        Start-Process -FilePath $editor -ArgumentList "`"$path`"" -Wait -NoNewWindow:(-not $global:IsWindowsOS)
        Read-Host 'Press Enter when the file is saved and the editor is closed' | Out-Null
    } catch {
        Write-Host "Could not open editor ($($_.Exception.Message)). Edit the file manually: $path" -ForegroundColor Yellow
        Read-Host 'Press Enter to continue...' | Out-Null
    }
    $list = Read-PatchingScopeList -Path $path
    $cnt = if ($list) { $list.Count } else { 0 }
    Write-Host "Scope '$EnvName' now has $cnt instance(s) ($path)." -ForegroundColor $(if ($cnt -gt 0) { 'Green' } else { 'Yellow' })
}

function Show-PatchingAnalysis {
    $session = Get-ProfileSSOSession -ProfileName $global:AWSProfile
    if (-not (Test-ClientMatch -Configured $Global:Config.PatchingClient -Session $session)) {
        $want = if ($Global:Config.PatchingClient) { "'$($Global:Config.PatchingClient)'" } else { '(not set)' }
        Write-Host "BG patching analysis is available only for the client chosen in Settings: $want. Current client: '$session'." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $prof = [string]$global:AWSProfile
    # Environment split (PROD / NONPROD...) from PatchingEnvPatterns and/or clients\scope_<profile>_<ENV>.txt files.
    $patterns = $Global:Config.PatchingEnvPatterns
    $envName = 'ALL'
    $splitMode = $false
    $envKeys = [System.Collections.Generic.List[string]]::new()
    if ($patterns -is [System.Collections.IDictionary] -and $patterns.Count) {
        foreach ($ek in @($patterns.Keys)) { $envKeys.Add([string]$ek) }
    }
    foreach ($defEnv in @('PROD', 'NONPROD')) {
        if ($envKeys -notcontains $defEnv -and (Read-PatchingScopeList -Path (Get-PatchingScopeFilePath -ProfileName $prof -EnvName $defEnv))) {
            $envKeys.Add($defEnv)
        }
    }
    $scopeByEnv = @{}
    if ($envKeys.Count -gt 0) {
        while ($true) {
            $scopeByEnv = @{}
            $opts = [System.Collections.Generic.List[string]]::new()
            foreach ($ek in $envKeys) {
                $scList = Read-PatchingScopeList -Path (Get-PatchingScopeFilePath -ProfileName $prof -EnvName $ek)
                $scopeByEnv[$ek] = $scList
                $hint = if ($scList) { "  [scope: $($scList.Count) instance(s)]" } else { "" }
                $opts.Add("$ek$hint")
            }
            if ($envKeys.Count -gt 1) { $opts.Add("Separate report per environment ($($envKeys -join ' + '))") }
            $opts.Add('ALL (whole profile, ignore scope)')
            $opts.Add("Manage scope files (clients\scope_$(Get-ExportSafeFileName -Name $prof)_*.txt)")
            $opts.Add('Back')
            $r = Resolve-MenuResult -Result (Show-Menu -Title 'BG patching analysis: environment' -Options $opts.ToArray()) -Count $opts.Count -ExcludeLast 1
            if ($r.Action -ne 'Selected') { return }
            $manageIdx = $opts.Count - 2
            if ($r.Index -eq $manageIdx) {
                $mOpts = @($envKeys | ForEach-Object { $p = Get-PatchingScopeFilePath -ProfileName $prof -EnvName $_; $c = if ($scopeByEnv[$_]) { "$($scopeByEnv[$_].Count) instance(s)" } else { 'not set' }; "$_ ($c) -> $(Split-Path -Leaf $p)" }) + @('Back')
                $mr = Resolve-MenuResult -Result (Show-Menu -Title 'Select scope file to edit in Notepad' -Options $mOpts) -Count $mOpts.Count -ExcludeLast 1
                if ($mr.Action -eq 'Selected') { Edit-PatchingScopeFile -ProfileName $prof -EnvName $envKeys[$mr.Index] }
                continue
            }
            if ($r.Index -lt $envKeys.Count) { $envName = [string]$envKeys[$r.Index] }
            elseif ($envKeys.Count -gt 1 -and $r.Index -eq $envKeys.Count) { $envName = 'SPLIT'; $splitMode = $true }
            else { $envName = 'ALL' }
            break
        }
    }

    Show-Header
    Write-Host "BG PATCHING ANALYSIS - profile $prof - $(if ($splitMode) { 'SEPARATE PER ENVIRONMENT' } else { $envName })" -ForegroundColor Yellow
    try {
        $allInstances = @(Get-CachedRDSInstances -Force)
        $targetEnvs = if ($splitMode) { @($envKeys.ToArray()) } else { @($envName) }
        $scopedByEnv = @{}
        $missingByEnv = @{}
        $validatorInstances = [System.Collections.Generic.List[object]]::new()
        $seenVal = @{}
        foreach ($ce in $targetEnvs) {
            if ($ce -eq 'ALL') {
                $scopedByEnv[$ce] = $allInstances
                $missingByEnv[$ce] = @()
            } elseif ($scopeByEnv.ContainsKey($ce) -and $scopeByEnv[$ce]) {
                $sc = Get-PatchingScopedInstances -Instances $allInstances -ScopeIds $scopeByEnv[$ce]
                $scopedByEnv[$ce] = @($sc.Matched)
                $missingByEnv[$ce] = @($sc.Missing)
                $scPath = Split-Path -Leaf (Get-PatchingScopeFilePath -ProfileName $prof -EnvName $ce)
                Write-Host "Scope [$ce] ($scPath): $(@($sc.Matched).Count) of $($allInstances.Count) AWS instance(s) in scope ($($sc.SkippedCount) out of scope skipped)" -ForegroundColor Cyan
                if (@($sc.Missing).Count -gt 0) {
                    Write-Host "Scope warning [$ce]: $(@($sc.Missing).Count) machine(s) in scope file not found in AWS: $($sc.Missing -join ', ')" -ForegroundColor Yellow
                }
            } else {
                if (-not $splitMode) {
                    $other = @($allInstances | Where-Object { -not (Get-PatchingEnvironment -Id $_.DBInstanceIdentifier -Patterns $patterns) })
                    if ($other.Count) { Write-Host "Matching no environment pattern (only in ALL): $(@($other.DBInstanceIdentifier) -join ', ')" -ForegroundColor Yellow }
                }
                $scopedByEnv[$ce] = @($allInstances | Where-Object { (Get-PatchingEnvironment -Id $_.DBInstanceIdentifier -Patterns $patterns) -eq $ce })
                $missingByEnv[$ce] = @()
            }
            foreach ($ci in @($scopedByEnv[$ce])) {
                if ($ci -and $ci.DBInstanceIdentifier -and -not $seenVal.ContainsKey([string]$ci.DBInstanceIdentifier)) {
                    $seenVal[[string]$ci.DBInstanceIdentifier] = $true
                    $validatorInstances.Add($ci)
                }
            }
        }
        if ($validatorInstances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..." | Out-Null
            return
        }
        $pending = @(Get-PendingMaintenanceFlat)
        $deployments = Get-BlueGreenDeployments -Force
        if ($null -eq $deployments) { Write-Host "Blue/Green deployments could not be read - green instances stay in the list." -ForegroundColor Yellow; $deployments = @() }
    } catch {
        Write-Host "Error reading AWS: $_" -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }

    # green instances of unfinished deployments are not in the report - leave them out of the text check too
    $greens = (Get-PatchingBlueGreenMembers -Deployments @($deployments)).Greens
    $request = Read-PatchingRequest -Instances @($validatorInstances.ToArray() | Where-Object { -not $greens.ContainsKey([string]$_.DBInstanceIdentifier) -and [string]$_.DBInstanceIdentifier -notmatch '-old\d+$' }) -ProfileName $prof -SelectedEnv $envName
    if ($null -eq $request) { return }
    $map = if ($Global:Config.SnagviewMap -is [hashtable]) { $Global:Config.SnagviewMap } else { @{} }
    foreach ($curEnv in $targetEnvs) {
        $curInstances = @($scopedByEnv[$curEnv])
        $curMissing = @($missingByEnv[$curEnv])
        if ($curInstances.Count -eq 0 -and $curMissing.Count -eq 0) {
            Write-Host ""
            Write-Host "[$curEnv] No instances match this environment - skipped." -ForegroundColor Yellow
            continue
        }
        $reportName = if ($curEnv -eq 'ALL') { 'PatchingAnalysis' } else { "PatchingAnalysis-$curEnv" }
        if ($splitMode) {
            Write-Host ""
            Write-Host "==================================================" -ForegroundColor Cyan
            Write-Host "  REPORT: $curEnv ($($curInstances.Count) instance(s))" -ForegroundColor Cyan
            Write-Host "==================================================" -ForegroundColor Cyan
        }
        $effWin = Get-PatchingWindow -Request $request -EnvName $(if ($curEnv -eq 'ALL') { '' } else { $curEnv }) -ProfileName $prof
        if ($effWin) { Write-Host "Maintenance Window ($curEnv): $effWin" -ForegroundColor DarkGray }
        $forceRowEnv = if ($curEnv -ne 'ALL' -and $scopeByEnv.ContainsKey($curEnv) -and $scopeByEnv[$curEnv]) { $curEnv } else { '' }
        $rows = @(Get-PatchingAnalysisRows -Instances $curInstances -Pending $pending -Request $request -SnagviewMap $map -PreviousIds (Get-PatchingPreviousIds -ReportName $reportName) -Deployments @($deployments) -EnvPatterns $patterns -ProfileName $prof -ForceEnv $forceRowEnv -MissingScopeIds $curMissing)

        Write-Host ""
        Write-Host ("  {0,-24} {1,-12} {2,-14} {3,-16} {4,-3} {5,-3} {6,-36} {7,-8} {8}" -f 'Instance ID', 'Engine', 'Current', 'Upgrade', 'OS', 'Sto', 'Blue Green needed', 'List', 'Snagview / Comments')
        Write-Host "  $('-' * 140)" -ForegroundColor DarkGray
        foreach ($r in $rows) {
            $color = if ($r.'List change') { 'Magenta' } elseif ($r.'Blue Green needed' -like 'N*') { 'Red' } elseif ($r.'Blue Green needed' -like 'TBD*') { 'Yellow' } else { 'Gray' }
            Write-Host ("  {0,-24} {1,-12} {2,-14} {3,-16} {4,-3} {5,-3} {6,-36} {7,-8} {8}" -f $r.'Instance ID', $r.Engine, $r.'Current Version', $r.'Upgrade Versions', $r.'OS Update', $r.'Storage Optimization available', $r.'Blue Green needed', $r.'List change', "$($r.'Snagview name')  $($r.Comments)") -ForegroundColor $color
        }
        Write-Host ""
        Write-Host "  BG: N for oracle / unsupported engine / Secrets Manager / RR / stopped / nothing to patch; TBD = no target version from the customer." -ForegroundColor DarkGray
        Export-Report -Data $rows -DefaultFileName $reportName -Format CSV -TextColumns 'Current Version', 'Upgrade Versions'
    }
}
