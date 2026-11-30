# --- MINOR UPGRADE SHEET: current engine version and the highest available MINOR upgrade for the instances listed
# in clients\<client>.tsv (customer data - the file is local and never committed). Output: an .xlsx whose columns
# match the customer's tracking sheet, so the rows can be copied into it. Read-only for RDS (describe calls only);
# 'sur EC2' rows (SQL Server on EC2) are read through SSM Run Command, without a question (part 41d). ---

$script:MinorSheetHeaders = @(
    'DBInstanceID', 'ENV', 'Type BDD', 'Client', 'Engine', 'EngineVersion', 'Service Level', 'Admin BDD',
    'Certificate to be updated', 'Commentaire',
    'Migration sans recette - Migration without test',
    ('Migration apr' + [char]0x00E8 + 's validation client en hors prod - Migration after test on non-prod database validated with the client'),
    '(M)', '(N)', '(O)', 'Proposed patching date')
# Header row of the xlsx: M-O stay empty (the reference file's Y/N and mailing group are input only), P = the plan.
$script:MinorSheetLabels = @($script:MinorSheetHeaders[0..11]) + @('', '', '', $script:MinorSheetHeaders[15])
$script:PatchTimeNonprod = '12:00'   # one time for every server of a day: nonprod at noon, prod in the evening
$script:PatchTimeProd = '20:00'

# Static on purpose: ec2 describe-regions would itself be one more CloudTrail event per profile.
$script:AwsRegionNames = [ordered]@{
    'eu-west-1' = 'Ireland'; 'eu-west-2' = 'London'; 'eu-west-3' = 'Paris'; 'eu-central-1' = 'Frankfurt'; 'eu-central-2' = 'Zurich'
    'eu-north-1' = 'Stockholm'; 'eu-south-1' = 'Milan'; 'eu-south-2' = 'Spain'
    'us-east-1' = 'N. Virginia'; 'us-east-2' = 'Ohio'; 'us-west-1' = 'N. California'; 'us-west-2' = 'Oregon'; 'ca-central-1' = 'Canada'
    'sa-east-1' = 'Sao Paulo'; 'me-central-1' = 'UAE'; 'il-central-1' = 'Tel Aviv'; 'af-south-1' = 'Cape Town'; 'ap-south-1' = 'Mumbai'
    'ap-northeast-1' = 'Tokyo'; 'ap-northeast-2' = 'Seoul'; 'ap-southeast-1' = 'Singapore'; 'ap-southeast-2' = 'Sydney'
}
# Both on purpose (30.11): with one region the missing instances start the slow widening over all the other ones.
$script:MinorSheetDefaultRegions = @('eu-west-1', 'eu-west-3')

function Format-AwsRegionLabel {
    param([string]$Region)
    if ($script:AwsRegionNames.Contains($Region)) { "$Region ($($script:AwsRegionNames[$Region]))" } else { $Region }
}

function Get-MinorSheetWideRegions {
    # Where a second pass looks for instances the chosen regions did not have: the other European regions.
    # ponytail: Europe only (the clients live there) - widen the list when a client runs elsewhere.
    param([string[]]$Scanned)
    @($script:AwsRegionNames.Keys | Where-Object { $_ -like 'eu-*' -and $_ -notin $Scanned })
}

function Read-MinorSheetRegions {
    # Enter = the default regions; any other text = a tick list with city names. $null = cancelled.
    $def = $script:MinorSheetDefaultRegions
    $ans = "$(Read-Host "Regions to scan: $(@($def | ForEach-Object { Format-AwsRegionLabel $_ }) -join ', ') (Enter = these, any other text, e.g. NO = choose from a list)")".Trim()
    if (-not $ans) { return , [string[]]$def }
    $codes = @($script:AwsRegionNames.Keys)
    $opts = @($codes | ForEach-Object { '{0,-16} {1}' -f $_, $script:AwsRegionNames[$_] })
    $pre = @($def | ForEach-Object { [array]::IndexOf($codes, $_) } | Where-Object { $_ -ge 0 })
    while ($true) {
        $res = Resolve-MenuResult -Result (Show-Menu -Title "Regions to scan - SPACE = select, ENTER = start (nothing selected = $($def -join ', '))" -Options $opts -MultiSelect -InitialSelection $pre) -Count $codes.Count -MultiSelect
        if ($res.Action -eq 'Refresh') { continue }
        if ($res.Action -ne 'Selected') { return $null }
        if (@($res.Indices).Count) { return , [string[]]@($res.Indices | ForEach-Object { $codes[$_] }) }
        return , [string[]]$def
    }
}

function Get-MinorSheetReferencePath {
    # clients\<SSO session>.tsv next to the script; characters not allowed in file names become '_'.
    param([string]$Client)
    $safe = ($Client -replace '[\\/:*?"<>|\x00-\x1f]', '_').Trim()
    if (-not $safe) { throw 'Client name is empty.' }
    $base = if (Get-RdsRootPath) { Get-RdsRootPath } else { (Get-Location).ProviderPath }
    return (Join-Path (Join-Path $base 'clients') "$safe.tsv")
}

function Find-MinorSheetReferenceFile {
    # <client>.tsv first; otherwise any <client>.* (a .txt, .csv or Windows' hidden-extension .tsv.txt). '' when none.
    param([string]$Client)
    $exact = Get-MinorSheetReferencePath -Client $Client
    if (Test-Path -LiteralPath $exact) { return $exact }
    $dir = Split-Path -Parent $exact
    if (-not (Test-Path -LiteralPath $dir)) { return '' }
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($exact)
    $hit = @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -like "$stem.*" -or $_.Name -ieq $stem } | Sort-Object Name | Select-Object -First 1)
    if ($hit.Count) { return $hit[0].FullName }
    return ''
}

function Write-MinorSheetExample {
    # clients\_EXAMPLE.tsv with synthetic data (never read as a client file: the name starts with '_'). Returns the path.
    param([string]$ClientsDir)
    if (-not (Test-Path -LiteralPath $ClientsDir)) { New-Item -ItemType Directory -Path $ClientsDir -Force | Out-Null }
    $path = Join-Path $ClientsDir '_EXAMPLE.tsv'
    if (-not (Test-Path -LiteralPath $path)) {
        $t = "`t"
        $lines = @(
            "# Example (synthetic names). Copy it to <client>.tsv, where <client> is the SSO session name chosen in Settings.",
            "# One instance per line, columns separated by a TAB (paste cells from Excel): DBInstanceID, ENV, Type BDD, Client, Engine.",
            "# Columns F-L are optional (up to 12 as in the customer's sheet): F is replaced from AWS, G-J are copied as they are,",
            "# K/L are copied too, except the one the tool fills (K for nonprod, L for prod). A file with only A-E works.",
            "# ENV = prod or nonprod. Lines starting with # and empty lines are ignored; a header line is optional; rows with Type 'sur EC2' are SQL Server on EC2 (read through SSM).",
            "DBInstanceID${t}ENV${t}Type BDD${t}Client${t}Engine",
            "erp-qual${t}nonprod${t}RDS${t}CLIENT-NONPROD${t}oracle-se2",
            "erp-prod${t}prod${t}RDS${t}CLIENT-PROD${t}oracle-se2",
            "crm-prod${t}prod${t}RDS${t}CLIENT-PROD${t}sqlserver-se",
            "web-dev${t}nonprod${t}RDS${t}CLIENT-NONPROD${t}postgres")
        [System.IO.File]::WriteAllText($path, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
    }
    return $path
}

function Split-MinorSheetLine {
    # Tab first; else ';' or ','; else two or more spaces; else single spaces (ids, ENV and engine contain none).
    param([string]$Line)
    $l = $Line.TrimEnd("`r")
    $parts = if ($l.Contains("`t")) { $l -split "`t" }
    elseif ($l.Contains(';')) { $l -split ';' }
    elseif ($l.Contains(',')) { $l -split ',' }
    elseif ($l -match '\S\s{2,}\S') { $l.Trim() -split '\s{2,}' }
    else { $l.Trim() -split '\s+' }
    return @($parts | ForEach-Object { $_.Trim().Trim('"').Trim() })
}

function Read-MinorSheetText {
    # Text of the reference file: UTF-16 LE/BE (Excel "Unicode Text") and UTF-8 by BOM; without BOM strict UTF-8,
    # and Latin-1 when the bytes are not valid UTF-8 (a file saved in a legacy code page).
    param([string]$Path)
    $b = [System.IO.File]::ReadAllBytes($Path)
    if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return [System.Text.Encoding]::Unicode.GetString($b, 2, $b.Length - 2) }
    if ($b.Length -ge 2 -and $b[0] -eq 0xFE -and $b[1] -eq 0xFF) { return [System.Text.Encoding]::BigEndianUnicode.GetString($b, 2, $b.Length - 2) }
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return [System.Text.Encoding]::UTF8.GetString($b, 3, $b.Length - 3) }
    try { return (New-Object System.Text.UTF8Encoding($false, $true)).GetString($b) }
    catch { return [System.Text.Encoding]::GetEncoding(28591).GetString($b) }
}

function Read-MinorSheetReference {
    <#
    .DESCRIPTION
    Reads the reference list: one instance per line, tab separated (paste from Excel):
    DBInstanceID, ENV (prod / nonprod), Type BDD, Client, Engine, then optionally F-L (12 columns as in the customer's
    sheet; Cols keeps all of them). A header line is optional; further columns are ignored. Rows whose Type column is
    EC2 ('sur EC2') stay in the file order with IsEc2 = $true (read through SSM, part 41d) and are counted in Ec2Count.
    Returns @{ Rows; Problems; Ec2Count }.
    #>
    param([string]$Path)
    $rows = New-Object System.Collections.Generic.List[object]
    $problems = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $n = 0; $ec2 = 0
    foreach ($line in @((Read-MinorSheetText -Path $Path) -split "\r?\n")) {
        $n++
        if ([string]::IsNullOrWhiteSpace($line) -or $line.TrimStart().StartsWith('#')) { continue }
        $c = [System.Collections.Generic.List[string]]@(Split-MinorSheetLine -Line $line)
        if ($c.Count -lt 2 -or -not $c[0]) { $problems.Add("line ${n}: needs at least DBInstanceID and ENV (separated by a tab) - skipped"); continue }
        if ($c[0] -ieq 'DBInstanceID') { continue }
        $get = { param($i) if ($c.Count -gt $i) { $c[$i] } else { '' } }
        $type = & $get 2
        # only the Type column decides (an instance id or comment may contain "EC2"); with space separators 'sur EC2' arrives as two cells
        if ($type -ieq 'sur' -and (& $get 3) -ieq 'EC2') { $c[2] = "$type $($c[3])"; $c.RemoveAt(3); $type = $c[2] }
        $isEc2 = $type -match '(?i)\bEC2\b'
        $env = $c[1].ToLowerInvariant() -replace '[\s_-]', ''
        $inc = (& $get 12).Trim() -notmatch '^(?i)n'   # column M: N = in the sheet as it is, not scanned, not planned; empty = Y
        if ($inc -and $env -notin 'prod', 'nonprod') { $problems.Add("line ${n}: ENV '$($c[1])' must be prod or nonprod - skipped"); continue }
        $key = $c[0].ToLowerInvariant()
        if ($seen.ContainsKey($key)) { $problems.Add("line ${n}: $($c[0]) repeated - skipped"); continue }
        $seen[$key] = $true
        $cols = @(0..13 | ForEach-Object { & $get $_ })
        $isEc2 = $isEc2 -and $inc
        if ($isEc2) { $ec2++ }
        $rows.Add([PSCustomObject]@{ Id = $c[0]; Env = $env; Type = $type; Client = (& $get 3); Engine = (& $get 4); Cols = $cols; IsEc2 = $isEc2; Include = $inc; Group = (& $get 13).Trim() })
    }
    return [PSCustomObject]@{ Rows = $rows.ToArray(); Problems = $problems.ToArray(); Ec2Count = $ec2 }
}

function ConvertTo-EngineVersionKey {
    # '15.00.4480.2.v1' -> 15,0,4480,2,1;  '19.0.0.0.ru-2026-07.rur-2026-07.r1' -> 19,0,0,0,2026,7,2026,7,1
    param([string]$Version)
    $k = New-Object System.Collections.Generic.List[long]
    foreach ($m in [regex]::Matches("$Version", '\d+')) {
        $v = 0L
        if ([long]::TryParse($m.Value, [ref]$v)) { $k.Add($v) } else { $k.Add([long]::MaxValue) }
    }
    return , $k.ToArray()
}

function Compare-EngineVersion {
    # -1 / 0 / 1; numeric part by part, a missing part counts as 0 (so '14.1' < '14.10').
    param([string]$A, [string]$B)
    $x = ConvertTo-EngineVersionKey $A
    $y = ConvertTo-EngineVersionKey $B
    $len = [Math]::Max($x.Count, $y.Count)
    for ($i = 0; $i -lt $len; $i++) {
        $p = if ($i -lt $x.Count) { $x[$i] } else { 0L }
        $q = if ($i -lt $y.Count) { $y[$i] } else { 0L }
        if ($p -lt $q) { return -1 }
        if ($p -gt $q) { return 1 }
    }
    return 0
}

function Get-HighestMinorTarget {
    # Highest ValidUpgradeTarget that is not a major upgrade and is newer than the current version; '' when none.
    param([string]$Current, $Targets)
    $best = ''
    foreach ($t in @($Targets)) {
        if ($null -eq $t -or -not $t.EngineVersion) { continue }
        if ($t.IsMajorVersionUpgrade -eq $true) { continue }
        if ((Compare-EngineVersion $t.EngineVersion $Current) -le 0) { continue }
        if (-not $best -or (Compare-EngineVersion $t.EngineVersion $best) -gt 0) { $best = [string]$t.EngineVersion }
    }
    return $best
}

function Get-MinorTargetFromAws {
    # describe-db-engine-versions for one engine+version (the targets do not depend on the account, but on the region; $Cache avoids repeats).
    param([string]$Engine, [string]$Version, [string]$ProfileName, [string]$Region, [hashtable]$Cache)
    $key = "$Engine|$Version|$Region"   # targets can differ per region
    if ($Cache.ContainsKey($key)) { return $Cache[$key] }
    $a = @('rds', 'describe-db-engine-versions', '--engine', $Engine, '--engine-version', $Version, '--include-all', '--output', 'json', '--profile', $ProfileName)
    if ($Region) { $a += @('--region', $Region) }
    $json = (@(Invoke-AWS-WithRetry -Arguments $a) -join '').Trim()
    $best = ConvertTo-MinorTargetBest -Json $json -Version $Version
    $Cache[$key] = $best
    return $best
}

function ConvertTo-MinorTargetBest {
    # describe-db-engine-versions JSON -> highest minor target of $Version ('' when none).
    param([string]$Json, [string]$Version)
    $targets = @()
    if ($Json) {
        $d = $Json | ConvertFrom-Json
        foreach ($ev in @($d.DBEngineVersions)) { if ($ev.EngineVersion -eq $Version) { $targets += @($ev.ValidUpgradeTarget) } }
    }
    return (Get-HighestMinorTarget -Current $Version -Targets $targets)
}

function Get-MinorSheetMaxPerDay {
    # Settings -> 'Patching plan: max servers per day' (MaxPatchPerDay in settings.json); missing or odd value = 3.
    $m = $Global:Config.MaxPatchPerDay -as [int]
    if ($m -ge 1 -and $m -le 50) { return $m }
    return 3
}

function Get-PatchPlanDays {
    # Patching days from a Monday on: Mon-Thu of each week, Friday only as the reserve after them.
    # Enough days for -Count servers at -PerDay each, never fewer than Mon-Thu (more days = fewer mails a day).
    param([datetime]$Monday, [int]$Count, [int]$PerDay)
    $need = [math]::Max(4, [math]::Ceiling($Count / [double]$PerDay))
    $days = New-Object System.Collections.Generic.List[datetime]
    for ($w = 0; $days.Count -lt $need; $w++) { foreach ($d in 0, 1, 2, 3, 4) { if ($days.Count -lt $need) { $days.Add($Monday.AddDays(7 * $w + $d)) } } }
    return $days.ToArray()
}

function Split-PatchPlanDays {
    <#
    .DESCRIPTION
    Servers of one environment -> days, at most -PerDay a day, as few mailing groups a day as possible: the biggest
    group first, a group bigger than -PerDay in -PerDay pieces; a piece goes to the Mon-Thu day with the fewest groups
    that still has room for all of it (an empty day first), then to the reserve days in date order; when no day has room
    for the whole piece it is split over the days with the most room.
    -Items: @{ Key; Group }. Returns one @{ Date; Keys; Groups } per used day, in date order.
    #>
    param([object[]]$Items, [datetime]$Monday, [int]$PerDay)
    $items = @($Items)
    if (-not $items.Count) { return @() }
    $n = 0   # the first 4 days are Mon-Thu; the rest (Friday, then the next week) are the reserve, filled in date order
    $days = @(Get-PatchPlanDays -Monday $Monday -Count $items.Count -PerDay $PerDay | ForEach-Object {
            [PSCustomObject]@{ Date = $_; Reserve = ($n++ -ge 4); Keys = New-Object System.Collections.Generic.List[string]; Groups = New-Object System.Collections.Generic.List[string] } })
    $order = @(@{ Expression = { [int]$_.Reserve } }, @{ Expression = { if ($_.Reserve) { 0 } else { $_.Groups.Count } } }, 'Date')
    $chunks = foreach ($g in @($items | Group-Object { $_.Group } | Sort-Object @{ Expression = { $_.Count }; Descending = $true }, Name)) {
        $k = @($g.Group | ForEach-Object { $_.Key })
        for ($i = 0; $i -lt $k.Count; $i += $PerDay) { [PSCustomObject]@{ Group = $g.Name; Keys = @($k[$i..([math]::Min($i + $PerDay, $k.Count) - 1)]) } }
    }
    foreach ($c in @($chunks | Sort-Object @{ Expression = { $_.Keys.Count }; Descending = $true })) {
        $fit = @($days | Where-Object { $PerDay - $_.Keys.Count -ge $c.Keys.Count } | Sort-Object $order | Select-Object -First 1)
        # ponytail: no single day has room = split over the roomiest days (one more mail there); exact bin packing if it matters
        $targets = if ($fit.Count) { $fit } else { @($days | Where-Object { $_.Keys.Count -lt $PerDay } | Sort-Object @{ Expression = { [int]$_.Reserve } }, @{ Expression = { $_.Keys.Count } }, Date) }
        $left = [System.Collections.Generic.Queue[string]]::new([string[]]$c.Keys)
        foreach ($d in $targets) {
            while ($left.Count -and $d.Keys.Count -lt $PerDay) { $d.Keys.Add($left.Dequeue()); if (-not $d.Groups.Contains($c.Group)) { $d.Groups.Add($c.Group) } }
            if (-not $left.Count) { break }
        }
    }
    return @($days | Where-Object { $_.Keys.Count })
}

function New-MinorSheetPatchPlan {
    <#
    .DESCRIPTION
    Column O. Servers that need a newer minor: nonprod in the week after the current one (never this week), prod in the
    week after the last nonprod day; at most -PerDay a day, few mailing groups a day (column N; empty = its own mail).
    Excluded rows (column M = N) get 'n/a', current ones 'no patch needed'. Returns @{ Dates (key -> text); Days }.
    #>
    param($Reference, [hashtable]$Found, [hashtable]$Targets, [int]$PerDay = 3, [datetime]$Today = (Get-Date))
    $dates = @{}; $todo = @{ nonprod = @(); prod = @() }
    foreach ($r in @($Reference)) {
        $key = $r.Id.ToLowerInvariant()
        if (-not $r.Include) { $dates[$key] = 'n/a'; continue }
        if (-not $Found.ContainsKey($key)) { $dates[$key] = 'not planned (not found)'; continue }
        if (-not $Targets.ContainsKey($key)) { $dates[$key] = 'not planned (newest version unknown)'; continue }
        if (-not $Targets[$key]) { $dates[$key] = 'no patch needed'; continue }
        $todo[$r.Env] += [PSCustomObject]@{ Key = $key; Group = $(if ($r.Group) { $r.Group } else { "(own) $key" }) }
    }
    $off = (8 - [int]$Today.DayOfWeek) % 7
    $monday = $Today.Date.AddDays($(if ($off) { $off } else { 7 }))
    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($env in 'nonprod', 'prod') {
        $time = if ($env -eq 'prod') { $script:PatchTimeProd } else { $script:PatchTimeNonprod }
        $days = @(Split-PatchPlanDays -Items $todo[$env] -Monday $monday -PerDay $PerDay)
        foreach ($d in $days) {
            # d/M/yyyy H:mm:ss as the customer's sheet; invariant culture, or '/' becomes the local date separator
            foreach ($k in $d.Keys) { $dates[$k] = "$($d.Date.ToString('d/M/yyyy', [System.Globalization.CultureInfo]::InvariantCulture)) ${time}:00" }
            $plan.Add([PSCustomObject]@{ Date = $d.Date; Time = $time; Env = $env; Keys = $d.Keys.ToArray(); Groups = $d.Groups.ToArray() })
        }
        $last = if ($days.Count) { $days[-1].Date } else { $monday }
        $monday = $last.AddDays(-(([int]$last.DayOfWeek + 6) % 7)).AddDays(7)   # prod: the week after the last nonprod day
    }
    [PSCustomObject]@{ Dates = $dates; Days = $plan.ToArray() }
}

function Get-MinorSheetRows {
    <#
    .DESCRIPTION
    One row per reference line, in the order of the file, columns as in the customer's sheet. Everything is copied from
    the file (A-E, G-J, and K/L when present); EngineVersion (F) is what AWS reports, and the highest minor goes to
    'Migration sans recette' (K) for nonprod or to 'Migration apres validation' (L) for prod - empty when there is no
    newer minor. The other of K/L stays as in the file. Instances not found keep the file data unchanged.
    -Found: instance id (lower case) -> @{ Engine; EngineVersion }; -Targets: instance id (lower case) -> version.
    #>
    param($Reference, [hashtable]$Found, [hashtable]$Targets, [hashtable]$Plan = @{})
    $h = $script:MinorSheetHeaders
    foreach ($r in @($Reference)) {
        $key = $r.Id.ToLowerInvariant()
        $cols = if ($r.Cols) { @($r.Cols) } else { @($r.Id, $r.Env, $r.Type, $r.Client, $r.Engine) }
        $o = [ordered]@{}
        for ($i = 0; $i -lt $h.Count; $i++) { $o[$h[$i]] = if ($i -lt 12 -and $i -lt $cols.Count) { [string]$cols[$i] } else { '' } }
        if ($Found.ContainsKey($key)) {
            $o[$h[5]] = [string]$Found[$key].EngineVersion
            $t = if ($Targets.ContainsKey($key)) { [string]$Targets[$key] } else { '' }
            if ($r.Env -eq 'nonprod') { $o[$h[10]] = $t } else { $o[$h[11]] = $t }
        }
        if ($Plan.ContainsKey($key)) { $o[$h[15]] = [string]$Plan[$key] }
        [PSCustomObject]$o
    }
}

function Get-XlsxColumnName {
    param([int]$Index)   # 0 -> A
    $s = ''
    $i = $Index + 1
    while ($i -gt 0) { $m = ($i - 1) % 26; $s = [char](65 + $m) + $s; $i = [int][Math]::Floor(($i - 1) / 26) }
    return $s
}

function ConvertTo-XmlText {
    param([string]$Text)
    $t = [regex]::Replace("$Text", '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
    return [System.Security.SecurityElement]::Escape($t)
}

function Write-SimpleXlsx {
    <#
    .DESCRIPTION
    Minimal .xlsx (one sheet, every value stored as TEXT so 14.22 or 8.4.11 never turn into numbers or dates; bold
    wrapped header, frozen). No Excel and no module needed. Rows: objects; columns taken from -Headers.
    #>
    param([string]$Path, [string[]]$Headers, [object[]]$Rows, [string]$SheetName = 'Sheet1', [string[]]$Labels = $Headers)
    Add-Type -AssemblyName System.IO.Compression
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">')
    [void]$sb.Append('<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>')
    [void]$sb.Append('<cols>')
    for ($c = 0; $c -lt $Headers.Count; $c++) {
        $w = switch ($c) { 0 { 30 } 5 { 38 } 9 { 30 } 10 { 36 } 11 { 36 } default { 16 } }
        [void]$sb.Append("<col min=""$($c + 1)"" max=""$($c + 1)"" width=""$w"" customWidth=""1""/>")
    }
    [void]$sb.Append('</cols><sheetData><row r="1">')
    for ($c = 0; $c -lt $Headers.Count; $c++) {
        [void]$sb.Append("<c r=""$(Get-XlsxColumnName $c)1"" s=""1"" t=""inlineStr""><is><t xml:space=""preserve"">$(ConvertTo-XmlText $Labels[$c])</t></is></c>")
    }
    [void]$sb.Append('</row>')
    $r = 1
    foreach ($row in @($Rows)) {
        $r++
        [void]$sb.Append("<row r=""$r"">")
        for ($c = 0; $c -lt $Headers.Count; $c++) {
            $v = "$($row.($Headers[$c]))"
            if ($v -eq '') { continue }
            [void]$sb.Append("<c r=""$(Get-XlsxColumnName $c)$r"" t=""inlineStr""><is><t xml:space=""preserve"">$(ConvertTo-XmlText $v)</t></is></c>")
        }
        [void]$sb.Append('</row>')
    }
    [void]$sb.Append('</sheetData></worksheet>')

    $parts = [ordered]@{
        '[Content_Types].xml'        = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>'
        '_rels/.rels'                = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>'
        'xl/workbook.xml'            = "<?xml version=""1.0"" encoding=""UTF-8"" standalone=""yes""?><workbook xmlns=""http://schemas.openxmlformats.org/spreadsheetml/2006/main"" xmlns:r=""http://schemas.openxmlformats.org/officeDocument/2006/relationships""><sheets><sheet name=""$(ConvertTo-XmlText $SheetName)"" sheetId=""1"" r:id=""rId1""/></sheets></workbook>"
        'xl/_rels/workbook.xml.rels' = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>'
        'xl/styles.xml'              = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment vertical="top" wrapText="1"/></xf></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>'
        'xl/worksheets/sheet1.xml'   = $sb.ToString()
    }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($name in $parts.Keys) {
                $e = $zip.CreateEntry($name)
                $w = New-Object System.IO.StreamWriter($e.Open(), $utf8)
                try { $w.Write([string]$parts[$name]) } finally { $w.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}

function Show-MinorUpgradeSheet {
    # one bar over all steps (Format-RdsOverallBar); cleared even on an early return so other reports never inherit it
    try { Show-MinorUpgradeSheetCore } finally { $global:RdsOverallBar = $null }
}

function Show-MinorUpgradeSheetCore {
    $session = Get-ProfileSSOSession -ProfileName $global:AWSProfile
    if (-not (Test-ClientMatch -Configured $Global:Config.MinorSheetClient -Session $session)) {
        $want = if ($Global:Config.MinorSheetClient) { "'$($Global:Config.MinorSheetClient)'" } else { '(not set)' }
        Write-Host "Minor upgrade sheet is available only for the client chosen in Settings: $want. Current client: '$session'." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $client = $session
    $refPath = Find-MinorSheetReferenceFile -Client $client
    Show-Header
    Write-Host "MINOR UPGRADE SHEET - client $client (all its AWS profiles)" -ForegroundColor Yellow
    if (-not $refPath) {
        $want = Get-MinorSheetReferencePath -Client $client
        $example = Write-MinorSheetExample -ClientsDir (Split-Path -Parent $want)
        Write-Host "Reference file not found: $want" -ForegroundColor Yellow
        Write-Host "An example is in: $example (copy it to the name above and replace the rows)" -ForegroundColor Gray
        Write-Host "Create it (UTF-8), one instance per line, tab separated, e.g. pasted from Excel:" -ForegroundColor Gray
        Write-Host "  DBInstanceID <TAB> ENV (prod|nonprod) <TAB> Type BDD <TAB> Client <TAB> Engine" -ForegroundColor Gray
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $ref = Read-MinorSheetReference -Path $refPath
    foreach ($p in $ref.Problems) { Write-Host "  $p" -ForegroundColor Yellow }
    if (@($ref.Rows).Count -eq 0) {
        Write-Host "No usable instance in $refPath" -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    Write-Host "Reference: $(@($ref.Rows).Count) instance(s) from $refPath" -ForegroundColor Gray
    if ($ref.Ec2Count) { Write-Host "  $($ref.Ec2Count) row(s) of type EC2: SQL Server read through SSM after the RDS scan." -ForegroundColor Gray }

    $configData = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    $profiles = @($configData.Sessions[$client] | Sort-Object)
    if ($profiles.Count -eq 0) {
        Write-Host "No AWS profiles found for '$client'." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..." | Out-Null
        return
    }
    $extra = Read-MinorSheetRegions
    if ($null -eq $extra) { return }
    $extra = @($extra)
    Write-Host "Regions: $(@($extra | ForEach-Object { Format-AwsRegionLabel $_ }) -join ', ')" -ForegroundColor Gray

    $defaults = @{}
    foreach ($p in $profiles) { $defaults[$p] = Resolve-InventoryProfileRegion -ProfileName $p }
    $global:InventoryLastBadProfiles = @()
    # shares of the bar per step; without EC2 rows the RDS steps take all of it. Unused steps are skipped (never goes back).
    $steps = if ($ref.Ec2Count) { @{ Cred = 0, 10; Rds = 10, 35; Wide = 35, 45; Ver = 45, 55; Ec2 = 55, 85; Ec2Wide = 85, 100 } }
             else { @{ Cred = 0, 15; Rds = 15, 60; Wide = 60, 75; Ver = 75, 100 } }
    $global:RdsOverallBar = @{ From = $steps.Cred[0]; To = $steps.Cred[1] }
    $ok = Invoke-InventorySsoPreCheck -Profiles $profiles -Regions $defaults
    if ($null -eq $ok -or @($ok).Count -eq 0) { return }
    $units = @(New-InventoryScanUnits -Profiles @($ok) -Regions $extra -DefaultRegions $defaults)
    $wideRegions = @(Get-MinorSheetWideRegions -Scanned $extra)
    # ponytail: the file may be edited while the prompts above wait - read it again right before the scan
    $again = Read-MinorSheetReference -Path $refPath
    foreach ($p in @($again.Problems | Where-Object { $_ -notin @($ref.Problems) })) { Write-Host "  $p" -ForegroundColor Yellow }
    if (@($again.Rows).Count -eq 0) { Write-Host "No usable instance in $refPath" -ForegroundColor Yellow; Read-Host "Press Enter to menu..." | Out-Null; return }
    if (@($again.Rows).Count -ne @($ref.Rows).Count) { Write-Host "Reference changed meanwhile: now $(@($again.Rows).Count) instance(s)" -ForegroundColor Gray }
    $ref = $again

    $wanted = @{}
    foreach ($r in $ref.Rows) { if ($r.Include -and -not $r.IsEc2) { $wanted[$r.Id.ToLowerInvariant()] = $true } }
    $found = @{}; $foundAt = @{}; $seenArn = @{}; $ambiguous = New-Object System.Collections.Generic.List[string]
    $scanErrors = New-Object System.Collections.Generic.List[string]
    $scanFailed = New-Object System.Collections.Generic.List[object]   # profile+region whose describe-db-instances failed
    $firstProfile = @{}
    # all profile x region units at once (runspace pool, works on PowerShell 5.1); a unit that failed with a temporary
    # error (throttling, expired SSO, network) is repeated through Invoke-AWS-WithRetry, which retries and offers a login
    # -Wide: the second pass over other regions, only for instances still missing; its failures (e.g. a region not
    # enabled in the account) go to the log, without retries or a login offer
    $scanRds = { param([object[]]$units, [bool]$Wide)
    $jobs = New-Object System.Collections.Generic.List[object]
    for ($k = 0; $k -lt $units.Count; $k++) {
        $a = @('rds', 'describe-db-instances', '--output', 'json', '--profile', $units[$k].Profile, '--no-cli-pager')
        if ($units[$k].Region) { $a += @('--region', $units[$k].Region) }
        $jobs.Add([PSCustomObject]@{ Index = $k; Args = [string[]]$a })
    }
    $byIndex = @{}
    foreach ($r in @(Invoke-ParallelAws -Jobs $jobs.ToArray() -ThrottleLimit 6 -ProgressText "$(if ($Wide) { 'Widening: scanning' } else { 'Scanning' }) $($units.Count) profile/region unit(s) for instances...")) { if ($r) { $byIndex[[int]$r.Index] = $r } }
    for ($k = 0; $k -lt $units.Count; $k++) {
        $u = $units[$k]
        try {
            $r = $byIndex[$k]
            $json = ''
            if ($r -and [int]$r.Exit -eq 0) { $json = "$($r.Out)".Trim() }
            else {
                $errText = if ($r) { ("$($r.Err) $($r.Out)").Trim() } else { 'no result from the parallel worker' }
                $retry = (-not $Wide) -and ((-not $r) -or ((Get-AwsErrorInfo -Text $errText).Kind -in 'Throttling', 'Auth', 'Network'))
                if (-not $retry) { throw $errText }
                $a = @('rds', 'describe-db-instances', '--output', 'json', '--profile', $u.Profile)
                if ($u.Region) { $a += @('--region', $u.Region) }
                $json = (@(Invoke-AWS-WithRetry -Arguments $a) -join '').Trim()
            }
            if (-not $json) { continue }
            foreach ($i in @(($json | ConvertFrom-Json).DBInstances)) {
                $key = ([string]$i.DBInstanceIdentifier).ToLowerInvariant()
                if (-not $wanted.ContainsKey($key) -or ($Wide -and $found.ContainsKey($key))) { continue }
                $arn = [string]$i.DBInstanceArn
                if ($arn -and $seenArn.ContainsKey($arn)) { continue }   # same account reached through another profile
                if ($arn) { $seenArn[$arn] = $true }
                if ($found.ContainsKey($key)) { $ambiguous.Add("$($i.DBInstanceIdentifier): $($foundAt[$key]) and $($u.Profile) $($u.Region)"); continue }
                $found[$key] = [PSCustomObject]@{ Engine = [string]$i.Engine; EngineVersion = [string]$i.EngineVersion }
                $foundAt[$key] = "$($u.Profile) $($u.Region)".Trim()
                $firstProfile[$key] = $u
            }
        } catch {
            if ($Wide) { Write-Log "Minor sheet widening: $($u.Profile) $($u.Region) not scanned: $($_.Exception.Message -replace '\s+', ' ')" -NoConsole; continue }
            $scanFailed.Add([PSCustomObject]@{ Profile = "$($u.Profile) $($u.Region)".Trim(); Reason = (Get-ProfileFailureText -State ([PSCustomObject]@{ Kind = 'Other'; Message = "$($_.Exception.Message)" })) })
        }
    }
    }
    Set-RdsOverallStep ($steps.Rds)
    & $scanRds $units $false
    $missing = @($wanted.Keys | Where-Object { -not $found.ContainsKey($_) })
    if ($missing.Count -and $wideRegions.Count) {
        $wideUnits = @(New-InventoryScanUnits -Profiles @($ok) -Regions $wideRegions)
        Write-Host "  $($missing.Count) RDS instance(s) not found in $($extra -join ', ') - widening to $($wideRegions -join ', ') ($($wideUnits.Count) more call(s))" -ForegroundColor Gray
        Set-RdsOverallStep ($steps.Wide)
        & $scanRds $wideUnits $true
    }

    # the (silent, ~seconds each) describe-db-engine-versions calls: one per engine+version+region, all at once; whatever
    # fails here is not cached and is repeated below one by one through Invoke-AWS-WithRetry (retries, real error text)
    $cache = @{}; $targets = @{}
    $pre = New-Object System.Collections.Generic.List[object]; $preKeys = @{}
    foreach ($key in @($found.Keys)) {
        $u = $firstProfile[$key]; $ck = "$($found[$key].Engine)|$($found[$key].EngineVersion)|$($u.Region)"
        if ($preKeys.ContainsKey($ck)) { continue }
        $a = @('rds', 'describe-db-engine-versions', '--engine', $found[$key].Engine, '--engine-version', $found[$key].EngineVersion, '--include-all', '--output', 'json', '--profile', $u.Profile, '--no-cli-pager')
        if ($u.Region) { $a += @('--region', $u.Region) }
        $preKeys[$ck] = $pre.Count
        $pre.Add([PSCustomObject]@{ Index = $pre.Count; Args = [string[]]$a; Key = $ck; Version = $found[$key].EngineVersion })
    }
    Set-RdsOverallStep ($steps.Ver)
    if ($pre.Count) {
        foreach ($r in @(Invoke-ParallelAws -Jobs $pre.ToArray() -ThrottleLimit 6 -ProgressText "Checking the newest minor version for $($pre.Count) engine/version(s)...")) {
            if (-not $r -or [int]$r.Exit -ne 0) { continue }
            try { $cache[$pre[[int]$r.Index].Key] = ConvertTo-MinorTargetBest -Json "$($r.Out)".Trim() -Version $pre[[int]$r.Index].Version } catch { Write-RdsIgnored $_ }
        }
    }
    foreach ($key in @($found.Keys)) {
        $u = $firstProfile[$key]
        try { $targets[$key] = Get-MinorTargetFromAws -Engine $found[$key].Engine -Version $found[$key].EngineVersion -ProfileName $u.Profile -Region $u.Region -Cache $cache }
        catch { $scanErrors.Add("minor versions of $key ($($found[$key].Engine) $($found[$key].EngineVersion)): $($_.Exception.Message)") }
    }

    $ec2Rows = @($ref.Rows | Where-Object { $_.IsEc2 })
    $ec2 = $null
    if ($ec2Rows.Count) {
        Set-RdsOverallStep ($steps.Ec2)
        $ec2 = Invoke-MinorSheetEc2 -Rows $ec2Rows -Units $units
        $miss = @($ec2Rows | Where-Object { $_.Id -in @($ec2.Missing) })
        if ($miss.Count -and $wideRegions.Count) {
            $wideUnits = @(New-InventoryScanUnits -Profiles @($ok) -Regions $wideRegions)
            Write-Host "  $($miss.Count) EC2 machine(s) not found in $($extra -join ', ') - widening to $($wideRegions -join ', ') ($(2 * $wideUnits.Count) more call(s))" -ForegroundColor Gray
            Set-RdsOverallStep ($steps.Ec2Wide)
            $w = Invoke-MinorSheetEc2 -Rows $miss -Units $wideUnits -Quiet
            foreach ($k in @($w.Found.Keys)) { $ec2.Found[$k] = $w.Found[$k] }
            foreach ($k in @($w.Targets.Keys)) { $ec2.Targets[$k] = $w.Targets[$k] }
            foreach ($k in @($w.Status.Keys)) { $ec2.Status[$k] = $w.Status[$k] }
            $missIds = @($miss | ForEach-Object { $_.Id })
            $ec2.NotCovered = @(@($ec2.NotCovered | Where-Object { ($_ -split ':')[0] -notin $missIds }) + @($w.NotCovered))
        }
        foreach ($k in @($ec2.Found.Keys)) { $found[$k] = $ec2.Found[$k]; if ($ec2.Targets.ContainsKey($k)) { $targets[$k] = $ec2.Targets[$k] } }
    }
    $perDay = Get-MinorSheetMaxPerDay
    $plan = New-MinorSheetPatchPlan -Reference $ref.Rows -Found $found -Targets $targets -PerDay $perDay
    $rows = @(Get-MinorSheetRows -Reference $ref.Rows -Found $found -Targets $targets -Plan $plan.Dates)
    $h = $script:MinorSheetHeaders
    Write-Host ""
    Write-Host ("  {0,-32} {1,-8} {2,-14} {3,-28} {4}" -f 'Instance ID', 'ENV', 'Engine', 'Current', 'Highest minor') 
    Write-Host "  $('-' * 105)" -ForegroundColor DarkGray
    foreach ($r in $rows) {
        $id = $r.($h[0]); $key = $id.ToLowerInvariant()
        $isEc2 = $ec2 -and @($ec2Rows | Where-Object { $_.Id -ieq $id }).Count
        if ($plan.Dates[$key] -eq 'n/a') { Write-Host ("  {0,-32} {1,-8} {2}" -f $id, $r.($h[1]), 'excluded (column M = N)') -ForegroundColor DarkGray; continue }
        if (-not $found.ContainsKey($key)) { Write-Host ("  {0,-32} {1,-8} {2}" -f $id, $r.($h[1]), $(if ($isEc2) { 'EC2: NOT COVERED (see below)' } else { 'NOT FOUND in the scanned profiles/regions' })) -ForegroundColor Red; continue }
        $t = if ($r.($h[1]) -eq 'nonprod') { $r.($h[10]) } else { $r.($h[11]) }
        $color = if ($t) { 'Yellow' } elseif ($targets.ContainsKey($key)) { 'Gray' } else { 'Red' }
        Write-Host ("  {0,-32} {1,-8} {2,-14} {3,-28} {4}" -f $id, $r.($h[1]), $found[$key].Engine, $r.($h[5]), $(if ($t) { $t } elseif ($targets.ContainsKey($key)) { '(no newer minor)' } else { '(unknown - see errors)' })) -ForegroundColor $color
        if ($isEc2 -and $ec2.Status.ContainsKey($key)) { Write-Host ("  {0,-32} {1}" -f '', $ec2.Status[$key]) -ForegroundColor DarkGray }
    }
    if (@($plan.Days).Count) {
        Write-Host ""
        Write-Host "  PATCHING PLAN (column P; max $perDay server(s) a day - Settings; nonprod $script:PatchTimeNonprod, prod $script:PatchTimeProd):" -ForegroundColor Cyan
        foreach ($d in $plan.Days) {
            Write-Host ("    {0} {1} {2,-8} {3}  - {4} mail(s): group {5}" -f $d.Date.ToString('yyyy-MM-dd ddd', [System.Globalization.CultureInfo]::InvariantCulture), $d.Time, $d.Env, ($d.Keys -join ', '), @($d.Groups).Count, ($d.Groups -join ', ')) -ForegroundColor Gray
        }
    }
    if ($ec2 -and $ec2.NotCovered.Count) {
        Write-Host ""
        Write-Host "  EC2 NOT COVERED ($($ec2.NotCovered.Count)):" -ForegroundColor Yellow
        foreach ($m in $ec2.NotCovered) { Write-Host "    - $m" -ForegroundColor Yellow }
    }
    $skipped = @(@($global:InventoryLastBadProfiles) + $scanFailed.ToArray())
    if ($skipped.Count) {
        Write-Host ""
        Write-Host "  NOT SCANNED ($($skipped.Count) profile(s)/region(s) - instances living there are NOT covered):" -ForegroundColor Yellow
        foreach ($sp in $skipped) { Write-Host "    - $($sp.Profile): $($sp.Reason)" -ForegroundColor Yellow }
        $missing = @($rows | Where-Object { -not $found.ContainsKey($_.($h[0]).ToLowerInvariant()) -and $wanted.ContainsKey($_.($h[0]).ToLowerInvariant()) } | ForEach-Object { $_.($h[0]) })
        if ($missing.Count) { Write-Host "  Not found, possibly in those profiles: $($missing -join ', ')" -ForegroundColor Yellow }
        else { Write-Host "  Every instance of the reference file was found in the scanned profiles." -ForegroundColor Gray }
    }
    foreach ($m in $ambiguous) { Write-Host "  Same identifier in two places (first one used): $m" -ForegroundColor Yellow }
    foreach ($m in $scanErrors) { Write-Host "  ERROR: $m" -ForegroundColor Red }

    $name = "MinorUpgrade_$((($client -replace '[^A-Za-z0-9._-]', '_')))_$(Get-Date -Format 'yyyyMMdd-HHmmss').xlsx"
    $out = Join-Path (Get-ExportReportsDirectory) $name
    try {
        Write-SimpleXlsx -Path $out -Headers $h -Labels $script:MinorSheetLabels -Rows $rows -SheetName 'Minor upgrade'
        Write-Host ""
        Write-Host "  Saved: $out" -ForegroundColor Green
        Write-Log "Minor upgrade sheet written: $out ($($rows.Count) rows, $($found.Count) found, $($scanErrors.Count) errors)" -ForegroundColor Gray
        # the scan takes minutes: sound + toast (Notification settings switch them off)
        Send-BGNotification -Title 'Minor upgrade sheet ready' -Message "$name - $($found.Count) of $($rows.Count) found" -Status 'AVAILABLE' -Async
    } catch {
        Write-Host "  Cannot write the file: $($_.Exception.Message)" -ForegroundColor Red
        Send-BGNotification -Title 'Minor upgrade sheet NOT saved' -Message "$($_.Exception.Message)" -Status 'FAILED' -Async
    }
    Read-Host "Press Enter to menu..." | Out-Null
}
