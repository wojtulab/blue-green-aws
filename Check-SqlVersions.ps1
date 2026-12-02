<#
.SYNOPSIS
    Standalone SQL Server version audit (SQL authentication, no domain needed): scan -> JSON dump -> compare with a builds database.

.DESCRIPTION
    Not part of rds_bg_manager.ps1 (no AWS, no dbatools, nothing from src\). One file, Windows PowerShell 5.1+ or PowerShell 7.
      1. Scan:  connects to every target in -Servers with ONE SQL login, reads SERVERPROPERTY/@@VERSION and writes -ScanFile (JSON).
      2. Check: compares every build in -ScanFile with the dbatools build reference (-BuildsJson) and writes -ReportFile (CSV) + console table.
    Machine without internet: run  -UpdateBuilds  where there is internet, copy sqlbuilds.json next to the script on the client machine.
    Scan and check can also be split:  -ScanOnly  (client machine)  then  -CheckOnly  (anywhere, with the JSON and the builds file).
    -Local: run ON the SQL Server machine (RDP), no login and no list: reads the build of every instance from the registry,
    shows it next to the newest build of the same line and prints a TSV block for Excel (also copied to the clipboard). Writes no files.

.PARAMETER Servers
    File, folder or wildcard. Omitted = every *.lst in .\clients, then next to the script, then in the current folder
    (several found = you pick one). The file is a text file, one target per line, columns separated by TAB (or ;):  name [TAB ip [TAB domain]]
    name = host, host\instance or host,port; ip and domain are optional and only used when the name does not connect
    (DNS broken): the script tries name, then host.domain, then ip (the same \instance / ,port is kept).
    A wrong password is never retried on the next address (no account lockout). Empty lines and lines starting with # are ignored.
.PARAMETER BuildsJson
    The dbatools build list. When the default .\sqlbuilds.json is not in the current folder, the copy next to the script is used.
.PARAMETER Local
    Registry of this machine instead of a SQL login (HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL).
.PARAMETER Credential
    SQL login (user + password, NOT a domain account). Asked once when omitted. One login for the whole list: run the
    script once per list when logins differ.

.EXAMPLE
    .\Check-SqlVersions.ps1 -UpdateBuilds                       # download the builds database and exit
    .\Check-SqlVersions.ps1 -Servers .\clientA.txt              # scan + check
    .\Check-SqlVersions.ps1 -ScanOnly -Servers .\clientA.txt    # only the JSON dump
    .\Check-SqlVersions.ps1 -CheckOnly -ScanFile .\sql_versions.json
    .\Check-SqlVersions.ps1 -Local                              # on the SQL Server machine itself
#>
[CmdletBinding()]
param(
    [string]$Servers = '',
    [string]$ScanFile = '.\sql_versions.json',
    [string]$BuildsJson = '.\sqlbuilds.json',
    [string]$ReportFile = '.\sql_versions_report.csv',
    [System.Management.Automation.PSCredential]$Credential,
    [int]$TimeoutSec = 8,
    [int]$Throttle = 10,
    [switch]$UpdateBuilds,
    [switch]$ScanOnly,
    [switch]$CheckOnly,
    [switch]$Local
)

# --- scan: one runspace per target (works on PowerShell 5.1, no -Parallel); the worker is self-contained ---
$script:ScanWorker = {
    param($Target, $Candidates, $SqlAuth, $Timeout)
    $r = [ordered]@{ Target = $Target; Via = $null; Build = $null; Level = $null; UpdateLevel = $null; Edition = $null; FullVersion = $null; Error = $null; ScannedAt = (Get-Date).ToString('s') }
    $errs = @()
    foreach ($addr in $Candidates) {
        $c = $null; $stop = $false
        try {
            $csb = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $csb['Data Source'] = $addr
            $csb['Initial Catalog'] = 'master'
            $csb['Connect Timeout'] = [int]$Timeout
            $csb['TrustServerCertificate'] = $true
            $csb['Application Name'] = 'Check-SqlVersions'
            $c = New-Object System.Data.SqlClient.SqlConnection -ArgumentList $csb.ConnectionString, $SqlAuth
            $c.Open()
            $cmd = $c.CreateCommand()
            $cmd.CommandTimeout = $Timeout
            $cmd.CommandText = "SELECT CONVERT(varchar(32),SERVERPROPERTY('ProductVersion')), CONVERT(varchar(32),SERVERPROPERTY('ProductLevel')), CONVERT(varchar(32),SERVERPROPERTY('ProductUpdateLevel')), CONVERT(varchar(128),SERVERPROPERTY('Edition')), @@VERSION"
            $rd = $cmd.ExecuteReader()
            if ($rd.Read()) {
                $r.Build = $rd.GetValue(0); $r.Level = $rd.GetValue(1)
                if (-not ($rd.IsDBNull(2))) { $r.UpdateLevel = $rd.GetValue(2) }   # NULL before SQL Server 2017 / SP-only builds
                $r.Edition = $rd.GetValue(3); $r.FullVersion = (($rd.GetValue(4) -split "`n")[0]).Trim()
            }
            $rd.Dispose()
            $r.Via = $addr
        } catch {
            $e = $_.Exception; if ($e.InnerException) { $e = $e.InnerException }
            $m = ("$($e.Message)" -replace '\s+', ' ').Trim(); if ($m.Length -gt 100) { $m = $m.Substring(0, 100) + '...' }
            $errs += "${addr}: $m"
            if ($e -is [System.Data.SqlClient.SqlException] -and $e.Number -in 18456, 18452, 18451) { $stop = $true }   # login refused: the next address is the same server, do not retry the password
        } finally { if ($c) { $c.Dispose() } }
        if ($r.Via -or $stop) { break }
    }
    if (-not $r.Via) { $r.Error = ($errs -join ' | ') }
    [PSCustomObject]$r
}

# --- registry of the local machine: one line per instance  name|id|version|edition|service state ; self-contained, also sent as text through SSM ---
# Note: 64-bit registry view only (32-bit SQL Server on 64-bit Windows sits under Wow6432Node), add that path if it ever shows up
$script:RegistryProbe = {
    $k = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
    if (-not (Test-Path -LiteralPath "$k\Instance Names\SQL")) { return }
    $names = Get-ItemProperty -LiteralPath "$k\Instance Names\SQL"
    foreach ($p in $names.PSObject.Properties) {
        if ($p.Name -in 'PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider') { continue }
        $s = Get-ItemProperty -LiteralPath "$k\$($p.Value)\Setup" -ErrorAction SilentlyContinue
        $v = if ($s.PatchLevel) { $s.PatchLevel } else { $s.Version }
        $svc = if ($p.Name -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { 'MSSQL$' + $p.Name }
        $st = (Get-Service -Name $svc -ErrorAction SilentlyContinue).Status
        '{0}|{1}|{2}|{3}|{4}' -f $p.Name, $p.Value, $v, $s.Edition, $st
    }
}

# The registry keeps the service pack in the 2nd number (13.3.6500.1 = 13.0.6500.1 SP3; 10.53.x = 10.50.x 2008 R2): back to the engine build
function ConvertTo-SqlEngineBuild {
    param([string]$Version)
    if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(\.\d+)?$') { return $Version }
    $minor = if ([int]$Matches[2] -ge 50) { 50 } else { 0 }
    "$($Matches[1]).$minor.$($Matches[3])$($Matches[4])"
}

# One probe line -> a scan row (same shape as the SQL scan); MSSQLSERVER = the default instance
function ConvertFrom-SqlRegistryLine {
    param([Parameter(ValueFromPipeline)][string]$Line, [string]$Computer)
    process {
        $f = $Line.Split('|')
        if ($f.Count -lt 4) { return }
        $build = if ($f[2]) { ConvertTo-SqlEngineBuild $f[2] } else { $null }
        [PSCustomObject][ordered]@{
            Target = if ($f[0] -eq 'MSSQLSERVER') { $Computer } else { "$Computer\$($f[0])" }
            Via = 'registry'; Build = $build; Level = $null; UpdateLevel = $null; Edition = $f[3]; FullVersion = $f[2]
            Error = if ($build) { $null } else { "no version in the registry ($($f[1]))" }; ScannedAt = (Get-Date).ToString('s')
        }
    }
}

# One list line -> @{ Target; Candidates } : the name first, then host.domain, then the ip (keeping \instance / ,port of the name)
function ConvertTo-SqlTarget {
    param([string]$Line)
    $f = @($Line -split "`t|;" | ForEach-Object { $_.Trim() })
    $name = $f[0]
    $ip = if ($f.Count -gt 1 -and $f[1] -ne '-') { $f[1] } else { '' }
    $dom = if ($f.Count -gt 2 -and $f[2] -ne '-') { $f[2].TrimStart('.') } else { '' }
    $host1 = ($name -split '[\\,]')[0]
    $rest = $name.Substring($host1.Length)
    $cand = @($name)
    if ($dom -and $host1 -notlike '*.*') { $cand += "$host1.$dom$rest" }
    if ($ip -and $ip -ne $host1) { $cand += "$ip$rest" }
    [PSCustomObject]@{ Target = $name; Candidates = @($cand | Select-Object -Unique) }
}

# -Servers: a file, a folder or a wildcard; empty = *.lst in clients\ next to the script, next to the script, current folder (first place that has any)
function Find-SqlServerLists {
    param([string]$Path, [string[]]$Dirs)
    if ($Path) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return @((Resolve-Path -LiteralPath $Path).ProviderPath) }
        if (Test-Path -LiteralPath $Path -PathType Container) { return @(Get-ChildItem -LiteralPath $Path -Filter '*.lst' -File | Sort-Object Name | ForEach-Object FullName) }
        return @(Get-ChildItem -Path $Path -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object FullName)
    }
    foreach ($d in $Dirs) {
        $hit = @(if (Test-Path -LiteralPath $d -PathType Container) { Get-ChildItem -LiteralPath $d -Filter '*.lst' -File | Sort-Object Name | ForEach-Object FullName })
        if ($hit.Count) { return $hit }
    }
    return @()
}

function Invoke-SqlVersionScan {
    param([object[]]$Targets, $SqlAuth, [int]$Timeout, [int]$Limit)
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, [math]::Max(1, [math]::Min($Limit, $Targets.Count)))
    $pool.Open()
    $jobs = @()
    try {
        foreach ($t in $Targets) {
            $ps = [System.Management.Automation.PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($script:ScanWorker.ToString()).AddArgument($t.Target).AddArgument([string[]]$t.Candidates).AddArgument($SqlAuth).AddArgument($Timeout)
            $jobs += [PSCustomObject]@{ Ps = $ps; Handle = $ps.BeginInvoke(); Target = $t.Target }
        }
        $last = -1
        do {
            $done = @($jobs | Where-Object { $_.Handle.IsCompleted }).Count
            $pct = [int][math]::Floor(100 * $done / $jobs.Count)
            if ($pct -ne $last) { Write-Host ("`r  Scanning {0} server(s), {1} at a time... ({2,3}%)" -f $Targets.Count, $Limit, $pct) -NoNewline -ForegroundColor DarkGray; $last = $pct }
            if ($done -lt $jobs.Count) { Start-Sleep -Milliseconds 200 }
        } while ($done -lt $jobs.Count)
        Write-Host ''
        foreach ($j in $jobs) {
            $o = @($j.Ps.EndInvoke($j.Handle))
            if ($o.Count -gt 0 -and $o[-1]) { $o[-1] }
            else { [PSCustomObject]@{ Target = $j.Target; Via = $null; Build = $null; Level = $null; UpdateLevel = $null; Edition = $null; FullVersion = $null; Error = 'no result from the worker'; ScannedAt = (Get-Date).ToString('s') } }
        }
    } finally {
        foreach ($j in $jobs) { $j.Ps.Dispose() }
        $pool.Close(); $pool.Dispose()
    }
}

# PowerShell 7 turns JSON dates into DateTime, 5.1 keeps strings: both end as yyyy-MM-dd
function Format-SqlDate($x) { if ($x -is [datetime]) { $x.ToString('yyyy-MM-dd') } elseif ($x) { ([string]$x).Substring(0, [math]::Min(10, ([string]$x).Length)) } else { '' } }

# --- check: one scan row + the dbatools build list -> report row ---
function Get-SqlBuildReport {
    param($Row, $Db)
    $out = [ordered]@{ Target = $Row.Target; Via = $Row.Via; Product = ''; Build = $Row.Build; Level = $Row.Level; CU = $Row.UpdateLevel; Released = ''; LatestCU = ''; LatestBuild = ''; CUsBehind = ''; SupportedUntil = ''; Status = ''; Edition = $Row.Edition; Error = $Row.Error }
    if ($Row.Error -or -not $Row.Build) { $out.Status = 'ERROR'; return [PSCustomObject]$out }
    $p = "$($Row.Build)".Split('.')
    $b3 = [version]($p[0..2] -join '.')                                  # the list has 3-part versions (no revision)
    $line = $Db | Where-Object { $_.Version -like "$($p[0]).$($p[1]).*" } # major.minor: 10.0 (2008) and 10.50 (2008 R2) are different products
    $rel = @($line | Where-Object { -not $_.Name -and -not $_.Retired } | Sort-Object V -Descending)
    if ($rel.Count -eq 0) { $out.Status = 'Unknown product - refresh the builds database'; return [PSCustomObject]$out }
    $nm = $line | Where-Object { $_.Name } | Select-Object -First 1
    if ($nm) { $out.Product = "SQL Server $($nm.Name)" }
    $cur = $line | Where-Object { $_.V -eq $b3 } | Select-Object -First 1
    if ($cur -and $cur.ReleaseDate) { $out.Released = Format-SqlDate $cur.ReleaseDate }
    $sp = $line | Where-Object { $_.SP -and $_.V -le $b3 } | Sort-Object V -Descending | Select-Object -First 1
    if (-not $out.Level -and $sp) { $out.Level = $sp.SP }              # the registry gives no level: last SP/RTM at or below the build
    if (-not $out.CU) {                                                 # nor the CU: last CU at or below the build, on the same SP (a retired CU only on an exact match)
        $c = $line | Where-Object { $_.CU -and ($_.V -lt $b3 -and -not $_.Retired -or $_.V -eq $b3) -and (-not $sp -or $_.V -ge $sp.V) } | Sort-Object V -Descending | Select-Object -First 1
        if ($c) { $out.CU = if ($c.V -eq $b3) { $c.CU } else { "$($c.CU) (GDR)" } }
    }
    $spNew = $line | Where-Object { $_.SP } | Sort-Object V -Descending | Select-Object -First 1
    $cus = @($rel | Where-Object { $_.CU -and (-not $spNew -or $_.V -ge $spNew.V) })   # CUs of the newest SP only (2016 SP3 has none: no SP2 CU17 as "latest")
    if ($cus.Count -gt 0) { $out.LatestCU = "$($cus[0].CU) ($($cus[0].Version))"; $out.CUsBehind = @($cus | Where-Object { $_.V -gt $b3 }).Count }
    # Status within the build's branch (same thousand: 13.0.6xxx = 2016 SP3 GDR, 13.0.7xxx = SP3 Azure Connect, 15.0.4xxx = 2019 CUs).
    # ponytail: a GDR-only branch (2019 RTM-GDR 15.0.2xxx) counts as "Up to date" although CUs exist; LatestCU/CUsBehind show that cross-branch view
    $br = [math]::Floor($b3.Build / 1000)
    $relB = @($rel | Where-Object { [math]::Floor($_.V.Build / 1000) -eq $br })
    if ($relB.Count -eq 0) { $relB = $rel }
    $out.LatestBuild = [string]$relB[0].Version
    $eol = $line | Where-Object { $_.SupportedUntil -and $_.V -le $b3 } | Sort-Object V -Descending | Select-Object -First 1
    if (-not $eol) { $eol = $line | Where-Object { $_.SupportedUntil } | Sort-Object V | Select-Object -First 1 }
    if ($eol) { $out.SupportedUntil = Format-SqlDate $eol.SupportedUntil }
    $out.Status = if ($b3 -gt $relB[0].V) { 'Newer than the database - refresh it' } elseif ($b3 -lt $relB[0].V) { 'Outdated' } else { 'Up to date' }
    if ($out.Status -eq 'Outdated' -and $out.CUsBehind -eq 0) { $out.Status = 'Outdated (newer security build)' }   # on the newest CU, a GDR/security build is newer
    $d = $out.SupportedUntil -as [datetime]
    if ($d -and $d -lt (Get-Date)) { $out.Status += ' / OUT OF SUPPORT' }
    [PSCustomObject]$out
}

function Read-SqlBuilds {
    param([string]$Path)
    $j = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $db = @($j.Data | ForEach-Object { $_ | Add-Member -NotePropertyName V -NotePropertyValue ([version]$_.Version) -PassThru })
    [PSCustomObject]@{ Db = $db; LastUpdated = $j.LastUpdated }
}

if ($MyInvocation.InvocationName -eq '.') { return }   # dot-sourced by the tests: functions only

$ErrorActionPreference = 'Stop'
if ($ScanOnly -and $CheckOnly) { throw '-ScanOnly and -CheckOnly exclude each other.' }
if ($Local -and ($ScanOnly -or $CheckOnly)) { throw '-Local reads this machine and shows the result: no -ScanOnly / -CheckOnly.' }
$root = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).ProviderPath }
if (-not $PSBoundParameters.ContainsKey('BuildsJson') -and -not (Test-Path -LiteralPath $BuildsJson)) { $BuildsJson = Join-Path $root 'sqlbuilds.json' }

if ($UpdateBuilds) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tmp = "$BuildsJson.tmp"
    Invoke-WebRequest -Uri 'https://dataplat.dbatools.io/assets/dbatools-buildref-index.json' -OutFile $tmp -UseBasicParsing
    $n = @((Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json).Data).Count
    if ($n -lt 100) { Remove-Item $tmp -Force; throw "Downloaded file looks wrong ($n entries); $BuildsJson not changed." }
    Move-Item $tmp $BuildsJson -Force
    Write-Host "Builds database saved to $BuildsJson ($n entries). Copy it next to the script on the machine without internet." -ForegroundColor Green
    return
}

if ($Local) {
    $rows = @(& $script:RegistryProbe | ConvertFrom-SqlRegistryLine -Computer $env:COMPUTERNAME)
    if ($rows.Count -eq 0) { throw 'No SQL Server instance in the registry of this machine (HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL).' }
    $scan = [PSCustomObject]@{ ScannedAt = (Get-Date).ToString('s'); Servers = $rows }
} elseif (-not $CheckOnly) {
    $lists = @(Find-SqlServerLists -Path $Servers -Dirs @((Join-Path $root 'clients'), $root, (Get-Location).ProviderPath))
    if ($lists.Count -eq 0) { throw "No server list found ($(if ($Servers) { $Servers } else { '*.lst in clients\, next to the script, current folder' })). A line = name<TAB>ip<TAB>domain." }
    $listFile = $lists[0]
    if ($lists.Count -gt 1) {
        for ($i = 0; $i -lt $lists.Count; $i++) { Write-Host ("  {0}) {1}" -f ($i + 1), $lists[$i]) }
        $n = 0
        if (-not ([int]::TryParse((Read-Host 'Which list'), [ref]$n) -and $n -ge 1 -and $n -le $lists.Count)) { throw 'No list chosen.' }
        $listFile = $lists[$n - 1]
    }
    Write-Host "Server list: $listFile" -ForegroundColor Cyan
    $targets = @(Get-Content -LiteralPath $listFile | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') } | Select-Object -Unique | ForEach-Object { ConvertTo-SqlTarget -Line $_ })
    if ($targets.Count -eq 0) { throw "No targets in $listFile." }
    if (-not $Credential) { $Credential = Get-Credential -Message 'SQL Server login (SQL authentication, used for every server in the list)' }
    $sec = $Credential.Password.Copy(); $sec.MakeReadOnly()
    $sqlCred = New-Object System.Data.SqlClient.SqlCredential($Credential.UserName, $sec)
    $rows = @(Invoke-SqlVersionScan -Targets $targets -SqlAuth $sqlCred -Timeout $TimeoutSec -Limit $Throttle)
    $dump = [ordered]@{ ScannedAt = (Get-Date).ToString('s'); Servers = $rows }
    ConvertTo-Json -InputObject $dump -Depth 4 | Set-Content -LiteralPath $ScanFile -Encoding UTF8
    $bad = @($rows | Where-Object { $_.Error }).Count
    Write-Host ("Scan saved to {0}: {1} ok, {2} failed." -f $ScanFile, ($rows.Count - $bad), $bad) -ForegroundColor Cyan
}
if ($ScanOnly) { return }

if (-not $Local) {
    if (-not (Test-Path -LiteralPath $ScanFile)) { throw "Scan file not found: $ScanFile" }
    $scan = Get-Content -LiteralPath $ScanFile -Raw -Encoding UTF8 | ConvertFrom-Json
}
if (-not (Test-Path -LiteralPath $BuildsJson)) {
    if ($Local) { $rows | Format-Table Target, Build, Edition, Error -AutoSize | Out-String -Width 250 | Write-Host }
    throw "Builds database not found: $BuildsJson. Run -UpdateBuilds on a machine with internet and copy the file next to the script$(if (-not $Local) { ' (the scan is already saved; use -CheckOnly later)' })."
}
$builds = Read-SqlBuilds -Path $BuildsJson
$age = if ($builds.LastUpdated) { ((Get-Date) - [datetime]$builds.LastUpdated).Days } else { $null }
if ($null -ne $age -and $age -gt 45) { Write-Warning "Builds database is $age days old - run -UpdateBuilds to see the newest CUs." }
$report = @(@($scan.Servers) | ForEach-Object { Get-SqlBuildReport -Row $_ -Db $builds.Db })
$cols = 'Target', 'Product', 'Build', 'Level', 'CU', 'LatestBuild', 'LatestCU', 'CUsBehind', 'SupportedUntil', 'Status'
$report | Format-Table ($cols + 'Edition') -AutoSize | Out-String -Width 250 | Write-Host
if ($Local) {
    $tsv = (@(($cols + 'Edition') -join "`t") + @($report | ForEach-Object { $r = $_; (@($cols + 'Edition' | ForEach-Object { "$($r.$_)" }) -join "`t") })) -join "`r`n"
    Write-Host "TSV for Excel (builds database from $(Format-SqlDate $builds.LastUpdated)):" -ForegroundColor Cyan
    Write-Host $tsv
    try { Set-Clipboard -Value $tsv; Write-Host 'Copied to the clipboard.' -ForegroundColor Green } catch { Write-Host 'Clipboard not available: copy the block above.' -ForegroundColor Yellow }
    return
}
$csvOpt = if ($PSVersionTable.PSVersion.Major -lt 6) { @{ NoTypeInformation = $true } } else { @{} }   # 5.1 writes a #TYPE line without it, 7 warns about it
$safeReport = @($report | ForEach-Object {
    $row = [ordered]@{}
    foreach ($p in $_.PSObject.Properties) {
        $v = $p.Value
        if ($v -is [string] -and $v -match '^[=+\-@\t\r\n]' -and $v -notmatch '^[+-]?\d+([.,]\d+)?([eE][+-]?\d+)?$') { $v = "'" + $v }
        $row[$p.Name] = $v
    }
    [PSCustomObject]$row
})
$safeReport | Export-Csv -LiteralPath $ReportFile -Encoding UTF8 -UseCulture @csvOpt
Write-Host ("Report saved to {0} (scan from {1})." -f $ReportFile, $scan.ScannedAt) -ForegroundColor Cyan
