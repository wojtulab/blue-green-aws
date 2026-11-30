# --- MINOR UPGRADE SHEET, SQL Server on EC2 ('sur EC2' rows): the build is read from the registry of the machine
# through SSM Run Command and compared with the dbatools build list (sqlbuilds.json next to the script).
# The comparison is PORTED from Check-SqlVersions.ps1 (not dot-sourced: that file is outside the manifest, SEC2-10);
# tests\MinorSheetEc2.Tests.ps1 checks that both give the same answers and send the same registry probe. ---

# Same text as $script:RegistryProbe in Check-SqlVersions.ps1 (a test compares them): one line per instance  name|id|version|edition|service state
# ponytail: 64-bit registry view only (32-bit SQL Server on 64-bit Windows sits under Wow6432Node), add that path if it ever shows up
$script:SqlRegistryProbe = {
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
$script:SqlBuildsUrl = 'https://dataplat.dbatools.io/assets/dbatools-buildref-index.json'
$script:SsmPendingStatus = @('Pending', 'InProgress', 'Delayed', 'Cancelling')

function ConvertTo-Ec2SqlEngineBuild {
    # Registry keeps the service pack in the 2nd number: 13.3.6500.1 -> 13.0.6500.1, 10.53.x -> 10.50.x (2008 R2). Anything else unchanged.
    param([string]$Version)
    if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(\.\d+)?$') { return $Version }
    $minor = if ([int]$Matches[2] -ge 50) { 50 } else { 0 }
    "$($Matches[1]).$minor.$($Matches[3])$($Matches[4])"
}

function ConvertFrom-Ec2SqlRegistryLine {
    # One probe line -> @{ Instance; Build; Edition; Raw; State } (State = service status, e.g. Running/Stopped, '' when unknown); MSSQLSERVER = the default instance. $null for a line that is not a probe line.
    param([string]$Line)
    $f = $Line.Trim().Split('|')
    if ($f.Count -lt 4 -or -not $f[0]) { return $null }
    [PSCustomObject]@{ Instance = $f[0]; Build = $(if ($f[2]) { ConvertTo-Ec2SqlEngineBuild $f[2] } else { $null }); Edition = $f[3]; Raw = $f[2]; State = $(if ($f.Count -gt 4) { $f[4].Trim() } else { '' }) }
}

function Read-Ec2SqlBuilds {
    param([string]$Path)
    $j = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $db = @($j.Data | ForEach-Object { $_ | Add-Member -NotePropertyName V -NotePropertyValue ([version]$_.Version) -PassThru -Force })
    [PSCustomObject]@{ Db = $db; LastUpdated = $j.LastUpdated }
}

function Get-Ec2SqlBuildStatus {
    <#
    .DESCRIPTION
    Port of Get-SqlBuildReport (Check-SqlVersions.ps1): a build + the dbatools list -> Product, Level, CU, LatestBuild
    (newest of the same branch = same thousand of the build number), LatestCU, CUsBehind, SupportedUntil, Status.
    ponytail: a GDR-only branch (2019 RTM-GDR 15.0.2xxx) counts as "Up to date" although CUs exist; LatestCU/CUsBehind show that cross-branch view
    #>
    param([string]$Build, $Db, [string]$Level, [string]$CU)
    $fmt = { param($x) if ($x -is [datetime]) { $x.ToString('yyyy-MM-dd') } elseif ($x) { ([string]$x).Substring(0, [math]::Min(10, ([string]$x).Length)) } else { '' } }
    $out = [ordered]@{ Product = ''; Build = $Build; Level = $Level; CU = $CU; Released = ''; LatestCU = ''; LatestBuild = ''; CUsBehind = ''; SupportedUntil = ''; Status = '' }
    if (-not $Build -or $Build -notmatch '^\d+\.\d+\.\d+') { $out.Status = 'ERROR'; return [PSCustomObject]$out }
    $p = $Build.Split('.')
    $b3 = [version]($p[0..2] -join '.')
    $line = $Db | Where-Object { $_.Version -like "$($p[0]).$($p[1]).*" }
    $rel = @($line | Where-Object { -not $_.Name -and -not $_.Retired } | Sort-Object V -Descending)
    if ($rel.Count -eq 0) { $out.Status = 'Unknown product - refresh the builds database'; return [PSCustomObject]$out }
    $nm = $line | Where-Object { $_.Name } | Select-Object -First 1
    if ($nm) { $out.Product = "SQL Server $($nm.Name)" }
    $cur = $line | Where-Object { $_.V -eq $b3 } | Select-Object -First 1
    if ($cur -and $cur.ReleaseDate) { $out.Released = & $fmt $cur.ReleaseDate }
    $sp = $line | Where-Object { $_.SP -and $_.V -le $b3 } | Sort-Object V -Descending | Select-Object -First 1
    if (-not $out.Level -and $sp) { $out.Level = $sp.SP }
    if (-not $out.CU) {
        $c = $line | Where-Object { $_.CU -and ($_.V -lt $b3 -and -not $_.Retired -or $_.V -eq $b3) -and (-not $sp -or $_.V -ge $sp.V) } | Sort-Object V -Descending | Select-Object -First 1
        if ($c) { $out.CU = if ($c.V -eq $b3) { $c.CU } else { "$($c.CU) (GDR)" } }
    }
    $spNew = $line | Where-Object { $_.SP } | Sort-Object V -Descending | Select-Object -First 1
    $cus = @($rel | Where-Object { $_.CU -and (-not $spNew -or $_.V -ge $spNew.V) })
    if ($cus.Count -gt 0) { $out.LatestCU = "$($cus[0].CU) ($($cus[0].Version))"; $out.CUsBehind = @($cus | Where-Object { $_.V -gt $b3 }).Count }
    $br = [math]::Floor($b3.Build / 1000)
    $relB = @($rel | Where-Object { [math]::Floor($_.V.Build / 1000) -eq $br })
    if ($relB.Count -eq 0) { $relB = $rel }
    $out.LatestBuild = [string]$relB[0].Version
    $eol = $line | Where-Object { $_.SupportedUntil -and $_.V -le $b3 } | Sort-Object V -Descending | Select-Object -First 1
    if (-not $eol) { $eol = $line | Where-Object { $_.SupportedUntil } | Sort-Object V | Select-Object -First 1 }
    if ($eol) { $out.SupportedUntil = & $fmt $eol.SupportedUntil }
    $out.Status = if ($b3 -gt $relB[0].V) { 'Newer than the database - refresh it' } elseif ($b3 -lt $relB[0].V) { 'Outdated' } else { 'Up to date' }
    if ($out.Status -eq 'Outdated' -and $out.CUsBehind -eq 0) { $out.Status = 'Outdated (newer security build)' }
    $d = $out.SupportedUntil -as [datetime]
    if ($d -and $d -lt (Get-Date)) { $out.Status += ' / OUT OF SUPPORT' }
    [PSCustomObject]$out
}

function Resolve-Ec2SqlInstance {
    <#
    .DESCRIPTION
    Reference id ('i-0abc', 'host', 'host.domain', 'host\INSTANCE', 'host,port' or an IP) -> one EC2 instance, from the
    describe-instances (-Ec2) and ssm describe-instance-information (-Ssm) lists of all scanned units.
    Order: an instance id as is; else the short host name vs the SSM ComputerName, then the EC2 tag Name, then the private IP.
    Returns @{ InstanceId; Unit; Reason } - Reason set (and InstanceId empty or kept) when it cannot be probed.
    -Ec2 / -Ssm items: @{ InstanceId; Name; Ip; Unit } / @{ InstanceId; ComputerName; Ip; Platform; Ping; Unit }.
    #>
    param([string]$Id, [object[]]$Ec2, [object[]]$Ssm)
    $hostName = ($Id -split '[\\,]')[0].Trim()
    $short = $hostName.Split('.')[0]
    $isIp = $hostName -match '^\d{1,3}(\.\d{1,3}){3}$'
    $hits = @()
    $how = ''
    if ($hostName -match '^i-[0-9a-f]{8,17}$') { $how = 'instance id'; $hits = @($Ec2 | Where-Object { $_.InstanceId -eq $hostName }) + @($Ssm | Where-Object { $_.InstanceId -eq $hostName }) }
    elseif ($isIp) { $how = 'IP'; $hits = @($Ssm | Where-Object { $_.Ip -eq $hostName }) + @($Ec2 | Where-Object { $_.Ip -eq $hostName }) }
    else {
        $how = 'SSM computer name'
        $hits = @($Ssm | Where-Object { $_.ComputerName -and ([string]$_.ComputerName).Split('.')[0] -ieq $short })
        if (-not $hits.Count) { $how = 'EC2 tag Name'; $hits = @($Ec2 | Where-Object { $_.Name -and ($_.Name -ieq $hostName -or $_.Name -ieq $short) }) }
    }
    $ids = @($hits | ForEach-Object { $_.InstanceId } | Select-Object -Unique)
    if ($ids.Count -eq 0) { return [PSCustomObject]@{ InstanceId = ''; Unit = $null; Reason = 'no EC2 instance with this id, SSM computer name, Name tag or IP in the scanned profiles/regions'; How = $how; Detail = '' } }
    if ($ids.Count -gt 1) { return [PSCustomObject]@{ InstanceId = ''; Unit = $null; Reason = "ambiguous: $($ids -join ', ')"; How = $how; Detail = '' } }
    $s = @($Ssm | Where-Object { $_.InstanceId -eq $ids[0] }) | Select-Object -First 1
    $unit = if ($s) { $s.Unit } else { (@($hits) | Select-Object -First 1).Unit }
    $e = @($Ec2 | Where-Object { $_.InstanceId -eq $ids[0] })
    $iam = @($e | Where-Object { $_.IamProfile } | ForEach-Object { $_.IamProfile }) | Select-Object -First 1
    $state = @($e | Where-Object { $_.State } | ForEach-Object { $_.State }) | Select-Object -First 1
    $detail = "EC2 state=$(if ($state) { $state } else { '?' }) IAM profile=$(if ($iam) { $iam } elseif ($e.Count) { 'none' } else { '?' }); " +
              $(if ($s) { "SSM name=$($s.ComputerName) platform=$($s.Platform) ping=$($s.Ping)" } else { 'not on the SSM list' })
    $reason = if (-not $s) {
                  if ($e.Count -and -not $iam) { 'not managed by SSM: the machine has no IAM instance profile (needs one with AmazonSSMManagedInstanceCore)' }
                  elseif ($state -and $state -ne 'running') { "not managed by SSM: EC2 state is $state" }
                  else { 'not managed by SSM (agent not registered: not installed, stopped or no route to the SSM endpoints)' }
              }
              elseif ($s.Platform -ne 'Windows') { "SSM platform is $($s.Platform), the registry read needs Windows" }
              elseif ($s.Ping -ne 'Online') { "SSM agent is $($s.Ping)" }
              else { '' }
    [PSCustomObject]@{ InstanceId = $ids[0]; Unit = $unit; Reason = $reason; How = $how; Detail = $detail }
}

function ConvertFrom-Ec2ListJson {
    # describe-instances / describe-instance-information JSON of one unit -> the flat items Resolve-Ec2SqlInstance reads.
    param([string]$Ec2Json, [string]$SsmJson, $Unit)
    $ec2 = @(); $ssm = @()
    if ($Ec2Json) {
        foreach ($res in @(($Ec2Json | ConvertFrom-Json).Reservations)) {
            foreach ($i in @($res.Instances)) {
                if (-not $i) { continue }
                $n = @($i.Tags | Where-Object { $_.Key -eq 'Name' } | ForEach-Object { [string]$_.Value }) | Select-Object -First 1
                $iam = if ($i.IamInstanceProfile) { [string]$i.IamInstanceProfile.Arn } else { '' }
                $state = if ($i.State) { [string]$i.State.Name } else { '' }
                $ec2 += [PSCustomObject]@{ InstanceId = [string]$i.InstanceId; Name = $n; Ip = [string]$i.PrivateIpAddress; IamProfile = $iam; State = $state; Unit = $Unit }
            }
        }
    }
    if ($SsmJson) {
        foreach ($i in @(($SsmJson | ConvertFrom-Json).InstanceInformationList)) {
            if (-not $i) { continue }
            $ssm += [PSCustomObject]@{ InstanceId = [string]$i.InstanceId; ComputerName = [string]$i.ComputerName; Ip = [string]$i.IPAddress; Platform = [string]$i.PlatformType; Ping = [string]$i.PingStatus; Unit = $Unit }
        }
    }
    [PSCustomObject]@{ Ec2 = $ec2; Ssm = $ssm }
}

function New-Ec2SqlSendCommandArgs {
    # ssm send-command for <= 50 instance ids (the API limit); the script goes in a file:// JSON written by the caller.
    param([string[]]$InstanceIds, [string]$ParamFile, [string]$ProfileName, [string]$Region)
    if ($InstanceIds.Count -lt 1 -or $InstanceIds.Count -gt 50) { throw "send-command takes 1 to 50 instance ids (got $($InstanceIds.Count))." }
    $a = @('ssm', 'send-command', '--document-name', 'AWS-RunPowerShellScript', '--instance-ids') + $InstanceIds +
         @('--parameters', "file://$ParamFile", '--comment', 'RDS BG Manager: SQL Server version (registry read only)', '--timeout-seconds', '60', '--output', 'json', '--profile', $ProfileName)
    if ($Region) { $a += @('--region', $Region) }
    return [string[]]$a
}

function ConvertTo-Ec2SqlProbeParams {
    # --parameters JSON (pure ASCII, see ConvertTo-EC2AsciiJson): the probe as the one command of AWS-RunPowerShellScript.
    ConvertTo-EC2AsciiJson -Json (ConvertTo-Json -InputObject @{ commands = @($script:SqlRegistryProbe.ToString()) } -Compress)
}

function ConvertFrom-SsmInvocations {
    # list-command-invocations --details JSON -> instance id -> @{ Status; Output; Done }. Pending/InProgress/Delayed = not done.
    param([string]$Json)
    $map = @{}
    if (-not $Json) { return $map }
    foreach ($ci in @(($Json | ConvertFrom-Json).CommandInvocations)) {
        if (-not $ci) { continue }
        $outText = (@($ci.CommandPlugins) | ForEach-Object { [string]$_.Output }) -join "`n"
        $map[[string]$ci.InstanceId] = [PSCustomObject]@{ Status = [string]$ci.Status; Output = $outText; Done = ([string]$ci.Status -notin $script:SsmPendingStatus) }
    }
    return $map
}

function Select-Ec2SqlInstanceLine {
    # Probe output of one machine + the reference id -> the instance line it means: 'host\NAME' -> NAME; else the instance
    # whose service runs (default, SQLEXPRESS or any named one); none running = the first listed. @{ Line; Note } - Line $null when nothing fits.
    param([string]$Output, [string]$Id)
    $lines = @("$Output" -split "\r?\n" | ForEach-Object { ConvertFrom-Ec2SqlRegistryLine $_ } | Where-Object { $_ })
    if ($lines.Count -eq 0) { return [PSCustomObject]@{ Line = $null; Note = 'no SQL Server instance in the registry' } }
    $want = if ($Id -match '\\(.+)$') { $Matches[1].Trim() } else { '' }
    $pick = if ($want) { $lines | Where-Object { $_.Instance -ieq $want } | Select-Object -First 1 }
            else {
                # ponytail: several running = the first listed (any of them will do, decided 25.11); the rest go to the note
                $run = @($lines | Where-Object { $_.State -eq 'Running' })
                @(if ($run.Count) { $run } else { $lines })[0]
            }
    $others = @($lines | Where-Object { $_ -ne $pick } | ForEach-Object { "$($_.Instance) $($_.Build)$(if ($_.State -and $_.State -ne 'Running') { " ($($_.State))" })" })
    if (-not $pick) { return [PSCustomObject]@{ Line = $null; Note = "instance not found; the machine has: $($others -join ', ')" } }
    $note = if ($others.Count) { "other instance(s): $($others -join ', ')" } else { '' }
    [PSCustomObject]@{ Line = $pick; Note = $note }
}

function Get-Ec2SqlBuildsDb {
    # sqlbuilds.json next to the script; missing or older than 45 days = downloaded without asking (the workstation has internet).
    # Download failed = the old list (if any) and where to put a manually downloaded file. $null when none.
    $base = if (Get-RdsRootPath) { Get-RdsRootPath } else { (Get-Location).ProviderPath }
    $path = Join-Path $base 'sqlbuilds.json'
    $db = $null
    if (Test-Path -LiteralPath $path) { try { $db = Read-Ec2SqlBuilds -Path $path } catch { Write-RdsIgnored $_ } }
    $age = if ($db -and $db.LastUpdated) { ((Get-Date) - [datetime]$db.LastUpdated).Days } else { $null }
    if ($db -and ($null -eq $age -or $age -le 45)) { return $db }
    Write-Host "  SQL Server builds list $(if ($db) { "is $age days old" } else { 'not found' }), downloading it..." -ForegroundColor DarkGray
    $tmp = "$path.tmp"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $script:SqlBuildsUrl -OutFile $tmp -UseBasicParsing
        $n = @((Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json).Data).Count
        if ($n -lt 100) { throw "the file looks wrong ($n entries)" }
        Move-Item -LiteralPath $tmp -Destination $path -Force
        Write-Host "  Builds list saved: $path ($n entries)" -ForegroundColor Green
        return (Read-Ec2SqlBuilds -Path $path)
    } catch {
        Write-Host "  Builds list not downloaded: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "  Download it manually: $script:SqlBuildsUrl and save it as $path$(if ($db) { ' (using the old list now)' })" -ForegroundColor Yellow
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        return $db
    }
}

function Invoke-MinorSheetEc2 {
    <#
    .DESCRIPTION
    'sur EC2' rows of the reference file. Finds each machine with read-only calls in every unit (ec2 describe-instances,
    ssm describe-instance-information), then sends (no question, decided 25.11) $script:SqlRegistryProbe with SSM Run Command through
    Invoke-AWS-WithRetry: send-command counts as a change, so it is audited, refused on PROD without a writable audit
    log and only printed in dry run. Read-only profiles (type = ro) are TRIED anyway (-AllowReadOnlyProfile, decided 25.11:
    the probe only reads the registry); when AWS refuses, the row says so and points to Check-SqlVersions.ps1 -Local. Waits up to 120 s for the answers and compares
    the builds with sqlbuilds.json. Returns @{ Found; Targets; Status; NotCovered }; Found/Targets are keyed by the
    lower-case reference id like the RDS rows (Targets = newest build of the same branch when outdated, else '').
    #>
    param([object[]]$Rows, [object[]]$Units, [switch]$Quiet)
    $found = @{}; $targets = @{}; $status = @{}
    $nc = New-Object System.Collections.Generic.List[string]
    $missing = New-Object System.Collections.Generic.List[string]   # ids with no machine in these units (a wider pass may find them)
    $result = { [PSCustomObject]@{ Found = $found; Targets = $targets; Status = $status; NotCovered = $nc.ToArray(); Missing = $missing.ToArray() } }
    $sqlRows = @()
    foreach ($r in @($Rows)) {
        if ($r.Engine -and $r.Engine -notmatch '(?i)sql ?server|mssql') { $nc.Add("$($r.Id): engine '$($r.Engine)' - only SQL Server is read on EC2"); continue }
        $sqlRows += $r
    }
    if (-not $sqlRows.Count -or -not @($Units).Count) { return (& $result) }

    $bar = $global:RdsOverallBar   # lookup = first half of the share the report gave this step, SSM wait = second half
    $mid = if ($bar) { [int](($bar.From + $bar.To) / 2) } else { 0 }
    if ($bar) { Set-RdsOverallStep @($bar.From, $mid) }
    $jobs = New-Object System.Collections.Generic.List[object]
    foreach ($u in @($Units)) {
        foreach ($cmd in @(@('ec2', 'describe-instances'), @('ssm', 'describe-instance-information'))) {
            $a = $cmd + @('--output', 'json', '--profile', $u.Profile, '--no-cli-pager')
            if ($u.Region) { $a += @('--region', $u.Region) }
            $jobs.Add([PSCustomObject]@{ Index = $jobs.Count; Args = [string[]]$a })
        }
    }
    $byIndex = @{}
    foreach ($r in @(Invoke-ParallelAws -Jobs $jobs.ToArray() -ThrottleLimit 6 -ProgressText "Looking up $($sqlRows.Count) EC2 machine(s) in $(@($Units).Count) profile/region unit(s)...")) { if ($r) { $byIndex[[int]$r.Index] = $r } }
    $ec2 = @(); $ssm = @(); $ssmDenied = @{}   # units whose SSM list failed (e.g. AccessDenied): their machines are still tried
    for ($k = 0; $k -lt @($Units).Count; $k++) {
        $u = @($Units)[$k]; $e = $byIndex[2 * $k]; $s = $byIndex[2 * $k + 1]
        if (-not $s -or [int]$s.Exit -ne 0) { $ssmDenied["$($u.Profile)|$($u.Region)"] = $true }
        foreach ($x in @($e, $s)) {
            if ($x -and [int]$x.Exit -eq 0) { continue }
            $msg = "(profile $("$($u.Profile) $($u.Region)".Trim())): $(@(if ($x) { "$($x.Err) $($x.Out)".Trim() } else { 'no result' })[0] -replace '\s+', ' ')"
            # the EC2 list worked = no machine is hidden by a refused SSM list (tag-matched ones still get send-command): log only
            if ($Quiet -or ($x -eq $s -and $e -and [int]$e.Exit -eq 0)) { Write-Log "EC2 lookup $(if ($Quiet) { '(widening) failed' } else { 'SSM list refused, EC2 list used' }): $msg" -NoConsole } else { $nc.Add($msg) }
        }
        Write-Log ("EC2 lookup {0} {1}: describe-instances exit={2}, describe-instance-information exit={3}" -f $u.Profile, $u.Region, $(if ($e) { $e.Exit } else { 'none' }), $(if ($s) { $s.Exit } else { 'none' })) -NoConsole
        try {
            $l = ConvertFrom-Ec2ListJson -Ec2Json $(if ($e -and [int]$e.Exit -eq 0) { "$($e.Out)" }) -SsmJson $(if ($s -and [int]$s.Exit -eq 0) { "$($s.Out)" }) -Unit $u
            $ec2 += $l.Ec2; $ssm += $l.Ssm
            Write-Log ("EC2 lookup {0} {1}: {2} EC2 instance(s), {3} SSM managed" -f $u.Profile, $u.Region, @($l.Ec2).Count, @($l.Ssm).Count) -NoConsole
        } catch { $nc.Add("(profile $("$($u.Profile) $($u.Region)".Trim())): unreadable answer - $($_.Exception.Message)") }
    }

    $plan = [ordered]@{}   # instance id -> @{ Unit; Ids } (several rows may name the same machine)
    foreach ($r in $sqlRows) {
        $res = Resolve-Ec2SqlInstance -Id $r.Id -Ec2 $ec2 -Ssm $ssm
        # ponytail: found by EC2 only and SSM could not be listed there = unknown, not 'no agent': send-command decides
        if ($res.InstanceId -and $res.Reason -like 'not managed by SSM*' -and $ssmDenied["$($res.Unit.Profile)|$($res.Unit.Region)"]) { $res.Reason = '' }
        Write-Log ("EC2 row {0}: matched by {1} -> {2} via {3} {4}; {5}; {6}" -f $r.Id, $res.How, $(if ($res.InstanceId) { $res.InstanceId } else { '-' }), $res.Unit.Profile, $res.Unit.Region, $res.Detail, $(if ($res.Reason) { "skipped: $($res.Reason)" } else { 'send-command' })) -NoConsole
        if (-not $res.InstanceId -and $res.Reason -like 'no EC2 instance*') { $missing.Add($r.Id) }
        if ($res.Reason) { $nc.Add("$($r.Id): $($res.Reason)$(if ($res.InstanceId) { " ($($res.InstanceId))" })"); continue }
        if (-not $plan.Contains($res.InstanceId)) { $plan[$res.InstanceId] = [PSCustomObject]@{ Unit = $res.Unit; Ids = New-Object System.Collections.Generic.List[string] } }
        $plan[$res.InstanceId].Ids.Add($r.Id)
    }
    if ($plan.Count -eq 0) { return (& $result) }
    Write-Host "  Reading the SQL Server version on $($plan.Count) EC2 machine(s) with SSM Run Command (registry read only)..." -ForegroundColor DarkGray

    $sent = New-Object System.Collections.Generic.List[object]
    $paramFile = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($paramFile, (ConvertTo-Ec2SqlProbeParams), (New-Object System.Text.UTF8Encoding($false)))
        foreach ($g in @($plan.Keys | Group-Object { "$($plan[$_].Unit.Profile)|$($plan[$_].Unit.Region)" })) {
            $u = $plan[$g.Group[0]].Unit
            $all = @($g.Group)
            for ($i = 0; $i -lt $all.Count; $i += 50) {
                $chunk = [string[]]@($all[$i..([math]::Min($i + 49, $all.Count - 1))])
                $why = ''
                try {
                    $out = (@(Invoke-AWS-WithRetry -Arguments (New-Ec2SqlSendCommandArgs -InstanceIds $chunk -ParamFile $paramFile -ProfileName $u.Profile -Region $u.Region) -AllowReadOnlyProfile) -join '').Trim()
                    $cid = if ($out) { [string]($out | ConvertFrom-Json).Command.CommandId } else { '' }
                    Write-Log "EC2 send-command $($u.Profile) $($u.Region): command id '$cid' for $($chunk -join ', ')" -NoConsole
                    if ($cid) { $sent.Add([PSCustomObject]@{ Unit = $u; CommandId = $cid; Ids = $chunk }) }
                    else { $why = if ($global:DryRun) { 'dry run - send-command only printed' } else { 'send-command returned no command id' } }
                } catch { $why = "send-command refused or failed: $($_.Exception.Message) - check on the machine: Check-SqlVersions.ps1 -Local" }
                if ($why) { foreach ($iid in $chunk) { foreach ($id in $plan[$iid].Ids) { $nc.Add("${id}: $why") } } }
            }
        }
    } finally { Remove-Item -LiteralPath $paramFile -Force -ErrorAction SilentlyContinue }

    if ($bar) { Set-RdsOverallStep @($mid, $bar.To) }
    $answers = @{}
    $total = @($sent | ForEach-Object { $_.Ids.Count } | Measure-Object -Sum).Sum
    if ($total) {
        $deadline = (Get-Date).AddSeconds(120); $last = -1
        do {
            $pending = 0
            foreach ($c in $sent) {
                if (-not @($c.Ids | Where-Object { -not $answers[$_] -or -not $answers[$_].Done }).Count) { continue }
                $a = @('ssm', 'list-command-invocations', '--command-id', $c.CommandId, '--details', '--output', 'json', '--profile', $c.Unit.Profile)
                if ($c.Unit.Region) { $a += @('--region', $c.Unit.Region) }
                $m = @{}
                try { $m = ConvertFrom-SsmInvocations -Json ((@(Invoke-AWS-WithRetry -Arguments $a) -join '').Trim()) } catch { Write-RdsIgnored $_ }
                foreach ($iid in $c.Ids) { if ($m.ContainsKey($iid)) { $answers[$iid] = $m[$iid] } }
            }
            $pending = @($sent | ForEach-Object { $_.Ids } | Where-Object { -not $answers[$_] -or -not $answers[$_].Done }).Count
            $pct = [int][math]::Floor(100 * ($total - $pending) / $total)
            if ($pct -ne $last) { Write-Host ("`r  {0}Waiting for SSM on {1} machine(s)... ({2,3}%)" -f (Format-RdsOverallBar $pct), $total, $pct) -NoNewline -ForegroundColor DarkGray; $last = $pct }
            if ($pending -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
        } while ($pending -and (Get-Date) -lt $deadline)
        Write-Host ''
    }

    $db = if ($sent.Count) { Get-Ec2SqlBuildsDb } else { $null }
    foreach ($c in $sent) {
        foreach ($iid in $c.Ids) {
            $inv = $answers[$iid]
            Write-Log ("EC2 answer {0}: {1}; output: {2}" -f $iid, $(if ($inv) { $inv.Status } else { 'none' }), $(if ($inv) { ("$($inv.Output)" -replace '\s+', ' ').Trim() } else { '' })) -NoConsole
            foreach ($id in $plan[$iid].Ids) {
                if (-not $inv -or -not $inv.Done) { $nc.Add("${id}: no answer from SSM within 120 s ($iid$(if ($inv) { ", $($inv.Status)" }))"); continue }
                if ($inv.Status -ne 'Success') { $nc.Add("${id}: SSM $($inv.Status) on $iid $(("$($inv.Output)" -replace '\s+', ' ').Trim())".Trim()); continue }
                $sel = Select-Ec2SqlInstanceLine -Output $inv.Output -Id $id
                if (-not $sel.Line -or -not $sel.Line.Build) { $nc.Add("${id}: $(if ($sel.Line) { "no version in the registry for $($sel.Line.Instance)" } else { $sel.Note }) ($iid)"); continue }
                $key = $id.ToLowerInvariant()
                $found[$key] = [PSCustomObject]@{ Engine = 'sqlserver (EC2)'; EngineVersion = [string]$sel.Line.Build }
                if ($db) {
                    $st = Get-Ec2SqlBuildStatus -Build $sel.Line.Build -Db $db.Db
                    $targets[$key] = if ($st.Status -like 'Outdated*') { $st.LatestBuild } else { '' }
                    $status[$key] = (@("$($st.Product) $($st.Level) $($st.CU)".Trim(), $st.Status, $sel.Note) | Where-Object { $_ }) -join ' - '
                } else { $status[$key] = (@('no builds list: newest build not checked', $sel.Note) | Where-Object { $_ }) -join ' - ' }
            }
        }
    }
    return (& $result)
}
