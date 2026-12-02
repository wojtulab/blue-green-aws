# ---- Client Resource Inventory: optional scan modules ----------------------------------------
# Nothing selected in the module menu = the original 7-column scan (Profile/Type/Name/Status/Engine/Class/Endpoint).
# Prefix = column goes right after Profile; Heavy = excluded from the [ALL] shortcut (needs input / costs money).
$script:InventoryModules = @(
    @{ Key='Account';     Prefix=$true;  Columns=@('AccountId');                                              Label='Account ID';          Desc='AccountId column (1 sts call per scan unit)' }
    @{ Key='Regions';     Prefix=$true;  Heavy=$true; Columns=@('Region');                                    Label='Multi-region';        Desc='scan more than the profile default region (asks which)' }
    @{ Key='Storage';     Columns=@('StorageType','StorageGB','Iops','Throughput','MaxStorageGB');            Label='Storage';             Desc='disk type, size, IOPS, throughput, autoscaling limit (EC2: EBS volumes)' }
    @{ Key='HA';          Columns=@('Role','MultiAZ','AZ');                                                   Label='Availability';        Desc='Multi-AZ, AZ, writer/reader/replica role' }
    @{ Key='Security';    Columns=@('Encrypted','Public','DelProtect','IamAuth','CACert');                    Label='Security';            Desc='encryption, public access, deletion protection, IAM auth, CA cert' }
    @{ Key='Config';      Columns=@('Created','BackupDays','AutoMinor','MaintWindow','ParamGroup','PerfInsights','Capacity','AMI','IamProfile'); Label='Configuration'; Desc='created, backup retention, auto minor upgrade, maint. window, param group, PI, ACU, AMI' }
    @{ Key='Tags';        Columns=@('Monitoring','Tags');                                                     Label='Tags';                Desc='SSG-MONITORING value + all tags' }
    @{ Key='BG';          Columns=@('BGSource','BGTarget');                                                   Label='Blue/Green details';  Desc='Blue (source) and Green (target) names of each deployment' }
    @{ Key='Snapshots';   Columns=@('Snapshots','SnapshotGB');                                                Label='Manual snapshots';    Desc='count (+GB for instances) per instance/cluster (2 extra calls)' }
    @{ Key='Metrics';     Columns=@('CPU14d','ConnMax14d');                                                   Label='Usage (CloudWatch)';  Desc='14-day avg CPU, max connections (idle detection)' }
    @{ Key='Maintenance'; Columns=@('Pending');                                                               Label='Pending maintenance'; Desc='pending maintenance actions per RDS resource' }
    @{ Key='Flags';       Columns=@('Flags');                                                                 Label='Audit flags';         Desc='NOENC PUBLIC NO-BACKUP NO-DELPROT SINGLE-AZ GP2 STOPPED OLD-CA IDLE ...' }
    @{ Key='Recs';        Columns=@('AWSRecs');                                                               Label='AWS recommendations'; Desc='RDS recommendations + Compute Optimizer (RDS, EC2) per resource (needs CO opt-in)' }
    @{ Key='Hygiene';     Columns=@();                                                                        Label='Waste finder';        Desc='extra rows: unattached EBS, unassociated Elastic IPs, orphaned manual snapshots' }
    @{ Key='Other';       Columns=@();                                                                        Label='Other services';      Desc='extra rows: RDS Proxy, ElastiCache, OpenSearch' }
    @{ Key='Cost';        Heavy=$true; Columns=@('CostUSD');                                                  Label='Cost (last month)';   Desc='extra rows: RDS/EC2 bill from Cost Explorer (~$0.01 per profile)' }
    @{ Key='Errors';      Columns=@();                                                                        Label='Scan problems';       Desc='list calls that failed (AccessDenied, expired SSO...) instead of skipping silently' }
    @{ Key='Summary';     Columns=@();                                                                        Label='Summary';             Desc='totals per type and per profile' }
)

# One scan unit = one profile in one region. Returns @{ Rows; Errors }. Self-contained (no script
# functions) because on PS7 it is re-created from text inside ForEach-Object -Parallel runspaces.
function Invoke-InventoryScanPool {
    # PS-16: the scan units run in a runspace pool, so PowerShell 5.1 is parallel too. The scan block is passed as text
    # (it is self-contained) and results come back in the order of the units.
    param([object[]]$Units, $Opt, [int]$ThrottleLimit = 5, [string]$ProgressText = '')
    $text = $script:InventoryScanBlock.ToString()
    $list = @($Units)
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, [math]::Max(1, [math]::Min($ThrottleLimit, $list.Count)))
    $pool.Open()
    $running = New-Object System.Collections.Generic.List[object]
    try {
        for ($k = 0; $k -lt $list.Count; $k++) {
            $ps = [System.Management.Automation.PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript('param($Text, $Unit, $Options) try { $sb = [scriptblock]::Create($Text); & $sb $Unit $Options } catch { [PSCustomObject]@{ Rows = @(); Errors = @("$($Unit.Profile) [scan failed]: $($_.Exception.Message)") } }')
            [void]$ps.AddArgument($text).AddArgument($list[$k]).AddArgument($Opt)
            $running.Add([PSCustomObject]@{ Index = $k; Ps = $ps; Handle = $ps.BeginInvoke() })
        }
        if ($ProgressText -and $running.Count -gt 0) { $last = -1; $n = $running.Count   # one line redrawn in place, like Invoke-ParallelAws
            do { $done = @($running | Where-Object { $_.Handle.IsCompleted }).Count; $pct = [int][math]::Floor(100 * $done / $n); if ($pct -ne $last) { Write-Host ("`r  {0} ({1,3}%)" -f $ProgressText, $pct) -NoNewline -ForegroundColor DarkGray; $last = $pct }; if ($done -lt $n) { [System.Threading.Thread]::Sleep(150) } } while ($done -lt $n)
            Write-Host '' }
        $out = New-Object 'object[]' $list.Count
        foreach ($r in $running) {
            $got = @($r.Ps.EndInvoke($r.Handle))
            $out[$r.Index] = if ($got.Count -gt 0) { $got[-1] } else { [PSCustomObject]@{ Rows = @(); Errors = @("unit $($r.Index): no result from the pool") } }
        }
        return $out
    } finally {
        foreach ($r in $running) { $r.Ps.Dispose() }
        $pool.Close()
        $pool.Dispose()
    }
}

$script:InventoryScanBlock = {
    param($unit, $opt)
    $ErrorActionPreference = 'Continue'
    $prof   = $unit.Profile
    $region = $unit.Region
    $tag    = if ($region) { "$prof/$region" } else { $prof }
    $rows   = [System.Collections.Generic.List[object]]::new()
    $errs   = [System.Collections.Generic.List[string]]::new()
    $base   = @('--profile', $prof, '--output', 'json', '--no-cli-pager')
    if ($region) { $base += @('--region', $region) }

    function Q([string[]]$a) {
        $o    = & aws @a @base 2>&1
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            $m = (@($o | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join ' ') -replace '\s+', ' '
            if ($m.Length -gt 170) { $m = $m.Substring(0, 170) }
            $errs.Add("$tag [$($a[0]) $($a[1])]: $($m.Trim())")
            return
        }
        $txt = (@($o | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join '')
        if (-not $txt) { return }
        try { return ($txt | ConvertFrom-Json) } catch { $errs.Add("$tag [$($a[0]) $($a[1])]: bad JSON"); return }
    }
    function Fv($x) { if ($null -eq $x -or "$x" -eq '') { $null } elseif ($x -is [bool]) { if ($x) { 'Yes' } else { 'No' } } else { $x } }
    # dates: PS 5.1 keeps JSON dates as strings, PS 7 turns them into DateTime - show both as the UTC date
    function Fd($x) {
        if (-not $x) { return }
        if ($x -is [datetime]) { return $x.ToUniversalTime().ToString('yyyy-MM-dd') }
        try { ([datetime]::Parse("$x", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToString('yyyy-MM-dd') } catch { "$x" }
    }
    function Ftags($t) { if ($t) { (@($t | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ') } }
    function Ftag($t, $k) { ($t | Where-Object { $_.Key -eq $k } | Select-Object -First 1).Value }
    function Fid($arn) { "$arn" -replace '^.*:', '' }
    function AddRow($type, $name, $status, $engine, $class, $endpoint, $x) {
        $r = [ordered]@{ Profile = $prof; Type = $type; Name = $name; Status = $status; Engine = $engine; Class = $class; Endpoint = $endpoint }
        if ($acct)  { $r.AccountId = $acct }
        if ($opt.Regions) { $r.Region = $regionLabel }
        if ($x) { foreach ($k in $x.Keys) { $r[$k] = $x[$k] } }
        $rows.Add([PSCustomObject]$r)
    }
    function Flg([string[]]$f) { if ($f.Count) { $f -join ',' } }

    $acct = $null
    if ($opt.Account) { $acct = Q @('sts', 'get-caller-identity', '--query', 'Account') }
    $regionLabel = $region
    if ($opt.Regions -and -not $region) { $regionLabel = ((& aws configure get region --profile $prof 2>$null) -join '').Trim() }

    # ---- core describes (always fetched with full field set; only selected modules show the extras)
    $instances = @(Q @('rds', 'describe-db-instances', '--query', 'DBInstances[*].{Id:DBInstanceIdentifier,Engine:Engine,Ver:EngineVersion,Status:DBInstanceStatus,Class:DBInstanceClass,Endpoint:Endpoint.Address,StorageType:StorageType,Alloc:AllocatedStorage,MaxAlloc:MaxAllocatedStorage,Iops:Iops,Thru:StorageThroughput,MultiAZ:MultiAZ,AZ:AvailabilityZone,Enc:StorageEncrypted,Public:PubliclyAccessible,DelProt:DeletionProtection,Backup:BackupRetentionPeriod,AutoMinor:AutoMinorVersionUpgrade,Maint:PreferredMaintenanceWindow,CA:CACertificateIdentifier,PI:PerformanceInsightsEnabled,Created:InstanceCreateTime,Replica:ReadReplicaSourceDBInstanceIdentifier,Cluster:DBClusterIdentifier,IamAuth:IAMDatabaseAuthenticationEnabled,PG:DBParameterGroups[0].DBParameterGroupName,Tags:TagList}'))
    $clusters  = @(Q @('rds', 'describe-db-clusters', '--query', 'DBClusters[*].{Id:DBClusterIdentifier,Status:Status,Engine:Engine,Ver:EngineVersion,Endpoint:Endpoint,StorageType:StorageType,MultiAZ:MultiAZ,Enc:StorageEncrypted,DelProt:DeletionProtection,Backup:BackupRetentionPeriod,AutoMinor:AutoMinorVersionUpgrade,Maint:PreferredMaintenanceWindow,Created:ClusterCreateTime,Members:DBClusterMembers[*].{Id:DBInstanceIdentifier,W:IsClusterWriter},Sls:ServerlessV2ScalingConfiguration,PG:DBClusterParameterGroup,IamAuth:IAMDatabaseAuthenticationEnabled,Tags:TagList}'))
    $bgd       = Q @('rds', 'describe-blue-green-deployments', '--query', 'BlueGreenDeployments[*].{Name:BlueGreenDeploymentName,Status:Status,Source:Source,Target:Target,Created:CreateTime,Tags:Tags}')
    $bgd       = @($bgd)
    $ec2       = @(Q @('ec2', 'describe-instances', '--filters', 'Name=instance-state-name,Values=pending,running,stopping,stopped', '--query', 'Reservations[].Instances[].{Id:InstanceId,State:State.Name,Type:InstanceType,Ip:PrivateIpAddress,PubIp:PublicIpAddress,Az:Placement.AvailabilityZone,Launch:LaunchTime,Ami:ImageId,Iam:IamInstanceProfile.Arn,Tags:Tags}'))

    # ---- optional extra calls
    $vols = @()
    if ($opt.Storage -or $opt.Security -or $opt.Flags -or $opt.Hygiene) {
        $vols = @(Q @('ec2', 'describe-volumes', '--query', 'Volumes[*].{Id:VolumeId,Type:VolumeType,Size:Size,Iops:Iops,Thru:Throughput,Enc:Encrypted,State:State,Inst:Attachments[0].InstanceId}'))
    }
    $snapI = @(); $snapC = @()
    if ($opt.Snapshots -or $opt.Hygiene) {
        $snapI = @(Q @('rds', 'describe-db-snapshots', '--snapshot-type', 'manual', '--query', 'DBSnapshots[*].{Id:DBInstanceIdentifier,Size:AllocatedStorage}'))
        $snapC = @(Q @('rds', 'describe-db-cluster-snapshots', '--snapshot-type', 'manual', '--query', 'DBClusterSnapshots[*].{Id:DBClusterIdentifier}'))
    }
    $pending = @{}
    if ($opt.Maintenance) {
        foreach ($p in @(Q @('rds', 'describe-pending-maintenance-actions', '--query', 'PendingMaintenanceActions[*].{Arn:ResourceIdentifier,Acts:PendingMaintenanceActionDetails[*].Action}'))) {
            $pending[(Fid $p.Arn)] = (@($p.Acts) -join ',')
        }
    }
    $met = @{}
    if ($opt.Metrics) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($i in $instances) { if ($i.Status -eq 'available') { $items.Add(@{ Kind = 'rds'; Id = $i.Id }) } }
        foreach ($e in $ec2)       { if ($e.State -eq 'running')    { $items.Add(@{ Kind = 'ec2'; Id = $e.Id }) } }
        $end = (Get-Date).ToUniversalTime(); $start = $end.AddDays(-14)
        for ($off = 0; $off -lt $items.Count; $off += 200) {
            $chunk = $items.GetRange($off, [math]::Min(200, $items.Count - $off))
            $qs = @()
            for ($j = 0; $j -lt $chunk.Count; $j++) {
                $it = $chunk[$j]
                if ($it.Kind -eq 'rds') { $ns = 'AWS/RDS'; $dim = 'DBInstanceIdentifier' } else { $ns = 'AWS/EC2'; $dim = 'InstanceId' }
                $d = @(@{ Name = $dim; Value = $it.Id })
                $qs += @{ Id = "c$j"; ReturnData = $true; MetricStat = @{ Metric = @{ Namespace = $ns; MetricName = 'CPUUtilization'; Dimensions = $d }; Period = 86400; Stat = 'Average' } }
                if ($it.Kind -eq 'rds') {
                    $qs += @{ Id = "n$j"; ReturnData = $true; MetricStat = @{ Metric = @{ Namespace = $ns; MetricName = 'DatabaseConnections'; Dimensions = $d }; Period = 86400; Stat = 'Maximum' } }
                }
            }
            $tmp = [System.IO.Path]::GetTempFileName()
            try {
                [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject @($qs) -Depth 6 -Compress))
                $res = Q @('cloudwatch', 'get-metric-data', '--start-time', $start.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture), '--end-time', $end.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture), '--metric-data-queries', "file://$tmp", '--query', 'MetricDataResults[*].{Id:Id,V:Values}')
            } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
            foreach ($r in @($res)) {
                if (-not $r.V -or @($r.V).Count -eq 0) { continue }
                $it = $chunk[[int]($r.Id.Substring(1))]
                $k  = "$($it.Kind):$($it.Id)"
                if (-not $met.ContainsKey($k)) { $met[$k] = @{} }
                if ($r.Id.StartsWith('c')) { $met[$k].Cpu  = [math]::Round(((@($r.V) | Measure-Object -Average).Average), 1) }
                else                       { $met[$k].Conn = [math]::Round(((@($r.V) | Measure-Object -Maximum).Maximum), 0) }
            }
        }
    }

    # AWS recommendations: RDS Recommendations (DevOps Guru for RDS) + Compute Optimizer, keyed by resource id
    $recs = @{}
    function AddRec($arn, $text) {
        $k = "$arn" -replace '^.*[:/]'
        if (-not $recs.ContainsKey($k)) { $recs[$k] = [System.Collections.Generic.List[string]]::new() }
        $recs[$k].Add($text)
    }
    function Frec($k) { if ($recs.ContainsKey($k)) { $recs[$k] -join '; ' } }
    if ($opt.Recs) {
        foreach ($r in @(Q @('rds', 'describe-db-recommendations', '--query', "DBRecommendations[?Status=='active'].{Arn:ResourceArn,Sev:Severity,T:TypeDetection,Id:TypeId}"))) {
            AddRec $r.Arn "RDS [$($r.Sev)] $(if ($r.T) { $r.T } else { $r.Id })"
        }
        $co = Q @('compute-optimizer', 'get-rds-database-recommendations')
        $coList = if ($co.rdsDBRecommendations) { $co.rdsDBRecommendations } else { $co.rdsDatabaseRecommendations }
        foreach ($r in @($coList)) {
            $fi = if ($r.instanceFinding) { $r.instanceFinding } else { $r.finding }
            $opts = if ($r.instanceRecommendationOptions) { $r.instanceRecommendationOptions } else { $r.recommendationOptions }
            $to = @($opts)[0].dbInstanceClass
            if ($fi -and $fi -ne 'Optimized') { AddRec $r.resourceArn "CO instance: $fi$(if ($to) { " -> $to" })" }
            if ($r.storageFinding -and $r.storageFinding -ne 'Optimized') { AddRec $r.resourceArn "CO storage: $($r.storageFinding)" }
        }
        foreach ($r in @(Q @('compute-optimizer', 'get-ec2-instance-recommendations', '--query', 'instanceRecommendations[*].{Arn:instanceArn,F:finding,T:recommendationOptions[0].instanceType}'))) {
            if ($r.F -and $r.F -ne 'Optimized') { AddRec $r.Arn "CO: $($r.F)$(if ($r.T) { " -> $($r.T)" })" }
        }
    }

    # ---- lookups
    $clStype = @{}; $clRole = @{}
    foreach ($c in $clusters) {
        $clStype[$c.Id] = if ($c.StorageType) { $c.StorageType } else { 'aurora' }
        foreach ($m in @($c.Members)) { $clRole[$m.Id] = if ($m.W) { 'Writer' } else { 'Reader' } }
    }
    $snapCnt = @{}; $snapGb = @{}
    foreach ($s in $snapI) { $snapCnt[$s.Id] = 1 + [int]$snapCnt[$s.Id]; $snapGb[$s.Id] = [int]$s.Size + [int]$snapGb[$s.Id] }
    foreach ($s in $snapC) { $snapCnt[$s.Id] = 1 + [int]$snapCnt[$s.Id] }
    $volBy = @{}
    foreach ($v in $vols) { if ($v.Inst) { if (-not $volBy.ContainsKey($v.Inst)) { $volBy[$v.Inst] = @() }; $volBy[$v.Inst] += $v } }

    # ---- RDS / Aurora instances
    foreach ($i in $instances) {
        $aurora = $i.Engine -like 'aurora*'
        $role = if ($i.Replica) { "Replica of $($i.Replica)" } elseif ($i.Cluster) { $clRole[$i.Id] } else { 'Standalone' }
        $mk = "rds:$($i.Id)"
        $f = @()
        if ($i.Enc -eq $false) { $f += 'NOENC' }
        if ($i.Public -eq $true) { $f += 'PUBLIC' }
        if ($i.Backup -eq 0 -and -not $i.Replica) { $f += 'NO-BACKUP' }
        if ($i.DelProt -eq $false) { $f += 'NO-DELPROT' }
        if (-not $aurora -and $i.MultiAZ -eq $false -and -not $i.Replica) { $f += 'SINGLE-AZ' }
        if ($i.StorageType -eq 'gp2') { $f += 'GP2' }
        if ($i.Status -eq 'stopped') { $f += 'STOPPED' }
        if ($i.CA -eq 'rds-ca-2019') { $f += 'OLD-CA' }
        if ($met.ContainsKey($mk) -and $met[$mk].Conn -eq 0 -and $met[$mk].Cpu -lt 5) { $f += 'IDLE' }
        AddRow $(if ($aurora) { 'Aurora Instance' } else { 'RDS Instance' }) $i.Id $i.Status "$($i.Engine) $($i.Ver)" $i.Class $i.Endpoint @{
            StorageType = $(if ($aurora) { $clStype[$i.Cluster] } else { $i.StorageType })
            StorageGB = $(if ($aurora) { $null } else { $i.Alloc })
            Iops = $i.Iops; Throughput = $i.Thru; MaxStorageGB = $i.MaxAlloc
            Role = $role; MultiAZ = Fv $i.MultiAZ; AZ = $i.AZ
            Encrypted = Fv $i.Enc; Public = Fv $i.Public; DelProtect = Fv $i.DelProt; IamAuth = Fv $i.IamAuth; CACert = $i.CA
            Created = Fd $i.Created; BackupDays = $i.Backup; AutoMinor = Fv $i.AutoMinor; MaintWindow = $i.Maint; ParamGroup = $i.PG; PerfInsights = Fv $i.PI
            Monitoring = Ftag $i.Tags 'SSG-MONITORING'; Tags = Ftags $i.Tags
            Snapshots = $snapCnt[$i.Id]; SnapshotGB = $snapGb[$i.Id]
            CPU14d = $met[$mk].Cpu; ConnMax14d = $met[$mk].Conn
            Pending = $pending[$i.Id]
            AWSRecs = Frec $i.Id
            Flags = Flg $f
        }
    }

    # ---- Aurora clusters
    foreach ($c in $clusters) {
        $w = @($c.Members | Where-Object { $_.W }).Count; $rd = @($c.Members).Count - $w
        $f = @()
        if ($c.Enc -eq $false) { $f += 'NOENC' }
        if ($c.Backup -eq 0) { $f += 'NO-BACKUP' }
        if ($c.DelProt -eq $false) { $f += 'NO-DELPROT' }
        AddRow 'Aurora Cluster' $c.Id $c.Status "$($c.Engine) $($c.Ver)" '-' $c.Endpoint @{
            StorageType = $clStype[$c.Id]
            Role = "${w}W/${rd}R"; MultiAZ = Fv $c.MultiAZ
            Encrypted = Fv $c.Enc; DelProtect = Fv $c.DelProt; IamAuth = Fv $c.IamAuth
            Created = Fd $c.Created; BackupDays = $c.Backup; AutoMinor = Fv $c.AutoMinor; MaintWindow = $c.Maint; ParamGroup = $c.PG
            Capacity = $(if ($c.Sls) { "Serverless v2 $($c.Sls.MinCapacity)-$($c.Sls.MaxCapacity) ACU" })
            Monitoring = Ftag $c.Tags 'SSG-MONITORING'; Tags = Ftags $c.Tags
            Snapshots = $snapCnt[$c.Id]
            Pending = $pending[$c.Id]
            AWSRecs = Frec $c.Id
            Flags = Flg $f
        }
    }

    # ---- Blue/Green
    foreach ($b in $bgd) {
        AddRow 'Blue/Green' $b.Name $b.Status '-' '-' '-' @{
            BGSource = Fid $b.Source; BGTarget = Fid $b.Target; Created = Fd $b.Created
            Monitoring = Ftag $b.Tags 'SSG-MONITORING'; Tags = Ftags $b.Tags
        }
    }

    # ---- EC2
    foreach ($e in $ec2) {
        $nameTag = Ftag $e.Tags 'Name'
        $v = if ($volBy.ContainsKey($e.Id)) { @($volBy[$e.Id]) } else { @() }
        $mk = "ec2:$($e.Id)"
        $f = @()
        if ($e.PubIp) { $f += 'PUBLIC-IP' }
        if ($e.State -eq 'stopped') { $f += 'STOPPED' }
        if ($v.Count -and @($v | Where-Object { -not $_.Enc }).Count) { $f += 'UNENC-VOL' }
        if ($v.Count -and @($v | Where-Object { $_.Type -eq 'gp2' }).Count) { $f += 'GP2' }
        if ($met.ContainsKey($mk) -and $met[$mk].Cpu -lt 2) { $f += 'IDLE' }
        AddRow 'EC2' $(if ($nameTag) { $nameTag } else { $e.Id }) $e.State $e.Type '-' $(if ($e.Ip) { $e.Ip } else { '-' }) @{
            StorageType = $(if ($v.Count) { (@($v | ForEach-Object { $_.Type } | Select-Object -Unique) -join '/') })
            StorageGB = $(if ($v.Count) { (@($v | ForEach-Object { [int]$_.Size }) | Measure-Object -Sum).Sum })
            Iops = $(if ($v.Count) { (@($v | ForEach-Object { [int]$_.Iops }) | Measure-Object -Sum).Sum })
            Throughput = $(if ($v.Count) { (@($v | ForEach-Object { [int]$_.Thru }) | Measure-Object -Sum).Sum })
            AZ = $e.Az
            Encrypted = $(if ($v.Count) { if (@($v | Where-Object { -not $_.Enc }).Count) { 'No' } else { 'Yes' } })
            Public = $(if ($e.PubIp) { 'Yes' } else { 'No' })
            Created = Fd $e.Launch; AMI = $e.Ami; IamProfile = $(if ($e.Iam) { Fid $e.Iam })
            Monitoring = Ftag $e.Tags 'SSG-MONITORING'; Tags = Ftags $e.Tags
            CPU14d = $met[$mk].Cpu
            AWSRecs = Frec $e.Id
            Flags = Flg $f
        }
    }

    # ---- waste finder
    if ($opt.Hygiene) {
        foreach ($v in $vols) {
            if ($v.State -eq 'available') { AddRow 'EBS Unattached' "$($v.Id) ($($v.Type), $($v.Size) GB)" $v.State '-' $v.Type '-' @{ StorageType = $v.Type; StorageGB = $v.Size; Iops = $v.Iops; Throughput = $v.Thru; Encrypted = Fv $v.Enc } }
        }
        foreach ($a in @(Q @('ec2', 'describe-addresses', '--query', 'Addresses[*].{Ip:PublicIp,Assoc:AssociationId}'))) {
            if (-not $a.Assoc) { AddRow 'Elastic IP Unused' $a.Ip 'unassociated' '-' '-' $a.Ip }
        }
        $liveI = @{}; foreach ($i in $instances) { $liveI[$i.Id] = $true }
        $liveC = @{}; foreach ($c in $clusters)  { $liveC[$c.Id] = $true }
        $orI = @($snapI | Where-Object { -not $liveI.ContainsKey($_.Id) })
        $orC = @($snapC | Where-Object { -not $liveC.ContainsKey($_.Id) })
        if ($orI.Count + $orC.Count -gt 0) {
            $gb = (@($orI | ForEach-Object { [int]$_.Size }) | Measure-Object -Sum).Sum
            AddRow 'Orphan Snapshots' "$($orI.Count) instance + $($orC.Count) cluster manual snapshot(s) of deleted DBs" 'manual' '-' '-' '-' @{ Snapshots = $orI.Count + $orC.Count; SnapshotGB = $gb; StorageGB = $gb }
        }
    }

    # ---- other services
    if ($opt.Other) {
        foreach ($p in @(Q @('rds', 'describe-db-proxies', '--query', 'DBProxies[*].{Id:DBProxyName,Status:Status,Engine:EngineFamily,Endpoint:Endpoint}'))) {
            AddRow 'RDS Proxy' $p.Id $p.Status $p.Engine '-' $p.Endpoint
        }
        foreach ($c in @(Q @('elasticache', 'describe-cache-clusters', '--query', 'CacheClusters[*].{Id:CacheClusterId,Status:CacheClusterStatus,Engine:Engine,Ver:EngineVersion,Type:CacheNodeType,Nodes:NumCacheNodes}'))) {
            AddRow 'ElastiCache' $c.Id $c.Status "$($c.Engine) $($c.Ver)" $c.Type '-' @{ Capacity = "$($c.Nodes) node(s)" }
        }
        $names = @(Q @('opensearch', 'list-domain-names', '--query', 'DomainNames[*].DomainName'))
        if ($names.Count) {
            foreach ($d in @(Q (@('opensearch', 'describe-domains', '--domain-names') + $names + @('--query', 'DomainStatusList[*].{Id:DomainName,Ver:EngineVersion,Type:ClusterConfig.InstanceType,N:ClusterConfig.InstanceCount,VT:EBSOptions.VolumeType,VS:EBSOptions.VolumeSize,Ep:Endpoint,Proc:Processing}'))) ) {
                AddRow 'OpenSearch' $d.Id $(if ($d.Proc) { 'processing' } else { 'active' }) $d.Ver $d.Type $d.Ep @{ Capacity = "$($d.N) node(s)"; StorageType = $d.VT; StorageGB = $d.VS }
            }
        }
    }

    # ---- last month's bill (once per profile, region-independent)
    if ($opt.Cost -and $unit.First) {
        $m1 = (Get-Date -Day 1).Date; $m0 = $m1.AddMonths(-1)
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            [System.IO.File]::WriteAllText($tmp, '{"Dimensions":{"Key":"SERVICE","Values":["Amazon Relational Database Service","Amazon Elastic Compute Cloud - Compute","EC2 - Other"]}}')
            $ce = Q @('ce', 'get-cost-and-usage', '--time-period', "Start=$($m0.ToString('yyyy-MM-dd')),End=$($m1.ToString('yyyy-MM-dd'))", '--granularity', 'MONTHLY', '--metrics', 'UnblendedCost', '--group-by', 'Type=DIMENSION,Key=SERVICE', '--filter', "file://$tmp", '--query', 'ResultsByTime[0].Groups[*].{Svc:Keys[0],Cost:Metrics.UnblendedCost.Amount}')
        } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
        foreach ($c in @($ce)) { AddRow 'Cost' $c.Svc $m0.ToString('yyyy-MM') '-' '-' '-' @{ CostUSD = [math]::Round([double]$c.Cost, 2) } }
    }

    return [PSCustomObject]@{ Rows = $rows; Errors = $errs }
}

function Select-InventoryModules {
    # Returns a hashtable of enabled module keys (empty = standard scan), or $null when cancelled
    # (ESC; F1 also sets $global:RestartSessionSelection through Resolve-MenuResult).
    $mods = $script:InventoryModules
    $opts = @("[ALL]  every option below except Multi-region and Cost")
    foreach ($m in $mods) { $opts += ("{0,-20} {1}" -f $m.Label, $m.Desc) }

    while ($true) {
        $res = Resolve-MenuResult -Result (Show-Menu -Title "Inventory scan - SPACE = add to scan, ENTER = start (nothing selected = standard scan)" -Options $opts -MultiSelect) -Count $opts.Count -MultiSelect
        if ($res.Action -eq 'Refresh') { continue }
        if ($res.Action -ne 'Selected') { return $null }
        break
    }

    $sel = @($res.Indices)
    $opt = @{}
    $all = $sel -contains 0
    for ($i = 0; $i -lt $mods.Count; $i++) {
        if ($sel -contains ($i + 1) -or ($all -and -not $mods[$i].Heavy)) { $opt[$mods[$i].Key] = $true }
    }
    return $opt
}

function Resolve-InventoryProfileRegion {
    <#
    .DESCRIPTION
    Region a scan unit of another profile must use when the user asked for the "profile default":
    the region configured for THAT profile (the process-wide AWS_REGION override set by
    Set-SessionRegion would otherwise be inherited by every aws child process). Falls back to the
    session's effective region when the profile has none.
    #>
    param([string]$ProfileName)
    $r = Get-ProfileDefaultRegion -ProfileName $ProfileName
    if (-not $r) { $r = Get-EffectiveRegion }
    if (-not $r) { return $null }
    return [string]$r
}

function New-InventoryScanUnits {
    <#
    .DESCRIPTION
    One unit per profile x region. A $null region (= profile default) is resolved here, in the main
    thread, into the profile's own region so the self-contained scan block always passes --region.
    #>
    param([string[]]$Profiles, [object[]]$Regions = @($null), [hashtable]$DefaultRegions = @{})
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($p in @($Profiles)) {
        $first = $true
        foreach ($r in @($Regions)) {
            $reg = $r
            if (-not $reg) {
                if ($DefaultRegions.ContainsKey($p)) { $reg = $DefaultRegions[$p] } else { $reg = Resolve-InventoryProfileRegion -ProfileName $p }
            }
            $list.Add(@{ Profile = $p; Region = $(if ($reg) { [string]$reg } else { $null }); First = $first })
            $first = $false
        }
    }
    return $list.ToArray()     # callers wrap the result in @()
}

function Get-InventoryProfileAuthState {
    <#
    .DESCRIPTION
    'sts get-caller-identity' for one profile WITHOUT the per-call login prompt of Invoke-AWS-WithRetry
    (the inventory asks once per SSO session instead). Read-only, so a raw call is fine here.
    Returns @{ Profile; Ok; Kind; Message; Account }.
    #>
    param([string]$ProfileName, [string]$Region)
    $state = [PSCustomObject]@{ Profile = $ProfileName; Ok = $false; Kind = 'Other'; Message = ''; Account = $null }
    $a = @('sts', 'get-caller-identity', '--profile', $ProfileName, '--output', 'json', '--no-cli-pager')
    if ($Region) { $a += @('--region', $Region) }
    $raw = $null; $code = 255
    $origEAP = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $raw = & aws @a 2>&1
        $code = $LASTEXITCODE
    } catch {
        $raw = @("$_"); $code = 255
    } finally { $ErrorActionPreference = $origEAP }
    $out = @(); $err = @()
    foreach ($l in @($raw)) {
        if ($null -eq $l) { continue }
        if ($l -is [System.Management.Automation.ErrorRecord]) { $err += "$l" } else { $out += [string]$l }
    }
    return (ConvertTo-InventoryAuthState -State $state -Code $code -Out $out -Err $err)
}

function ConvertTo-InventoryAuthState {
    # Fills the state of one 'sts get-caller-identity' result (exit code, stdout lines, stderr lines).
    param($State, [int]$Code, [string[]]$Out = @(), [string[]]$Err = @())
    $state = $State; $code = $Code; $out = @($Out); $err = @($Err)
    if ($code -eq 0) {
        $state.Ok = $true; $state.Kind = 'OK'
        try {
            $id = (($out -join "`n").Trim()) | ConvertFrom-Json
            if ($id -and $id.Account) { $state.Account = [string]$id.Account }
        } catch { Write-RdsIgnored $_ }
        return $state
    }
    $text = ((@($err) + @($out)) -join ' ').Trim() -replace '\s+', ' '
    if (-not $text) { $text = "AWS CLI exited with code $code" }
    $state.Kind = (Get-AwsErrorInfo -Text $text).Kind
    $state.Message = $(if ($text.Length -gt 600) { $text.Substring(0, 600) } else { $text })
    return $state
}

function Get-InventoryProfileAuthStates {
    <#
    .DESCRIPTION
    The same check as Get-InventoryProfileAuthState for many profiles at once (one runspace pool, raw read-only
    'sts get-caller-identity'; the AWS CLI start-up of ~1-2 s per profile no longer adds up). Returns profile -> state.
    #>
    param([string[]]$Profiles, [hashtable]$Regions = @{}, [int]$ThrottleLimit = 8, [string]$ProgressText = '')
    $list = @($Profiles | Where-Object { $_ })
    $states = @{}
    foreach ($p in $list) { $states[$p] = [PSCustomObject]@{ Profile = $p; Ok = $false; Kind = 'Other'; Message = ''; Account = $null } }
    if ($list.Count -le 1 -and $ProgressText) { Write-Host "  $ProgressText" -ForegroundColor DarkGray }
    if ($list.Count -le 1) { foreach ($p in $list) { $states[$p] = Get-InventoryProfileAuthState -ProfileName $p -Region $Regions[$p] }; return $states }
    $jobs = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = @('sts', 'get-caller-identity', '--profile', $list[$i], '--output', 'json', '--no-cli-pager')
        if ($Regions[$list[$i]]) { $a += @('--region', [string]$Regions[$list[$i]]) }
        $jobs.Add([PSCustomObject]@{ Index = $i; Args = [string[]]$a })
    }
    $byIndex = @{}
    foreach ($r in @(Invoke-ParallelAws -Jobs $jobs.ToArray() -ThrottleLimit $ThrottleLimit -ProgressText $ProgressText)) { if ($r) { $byIndex[[int]$r.Index] = $r } }
    for ($i = 0; $i -lt $list.Count; $i++) {
        $p = $list[$i]; $r = $byIndex[$i]
        if (-not $r) { $states[$p] = Get-InventoryProfileAuthState -ProfileName $p -Region $Regions[$p]; continue }
        $states[$p] = ConvertTo-InventoryAuthState -State $states[$p] -Code ([int]$r.Exit) -Out @(("$($r.Out)" -split "`n")) -Err @(("$($r.Err)" -split "`n") | Where-Object { $_ })
    }
    return $states
}

function Get-InventorySsoSessionKey {
    # Which 'aws sso login' covers a profile: @{ Key = <sso-session name or login profile>; LoginProfile }.
    param([string]$ProfileName, $ConfigData)
    $login = Resolve-SSOLoginProfile -ProfileName $ProfileName
    if (-not $login) { $login = $ProfileName }
    $key = $null
    if ($ConfigData -and $ConfigData.Sessions) {
        foreach ($s in @($ConfigData.Sessions.Keys | Sort-Object)) {
            if (@($ConfigData.Sessions[$s]) -contains $login) { $key = [string]$s; break }
        }
    }
    if (-not $key) { $key = "profile:$login" }
    return [PSCustomObject]@{ Key = $key; LoginProfile = $login }
}

function Get-ProfileFailureText {
    # One readable line for a profile that cannot be scanned: what AWS said, plus what it usually means.
    param($State)
    if ($State.Kind -eq 'Auth') { return 'SSO session expired/invalid' }
    $m = "$($State.Message)"
    $hint = ''
    if ($m -match 'AssumeRole' -and $m -match 'AccessDenied') { $hint = ' => your user may not assume the role of this profile (no access to that account)' }
    elseif ($m -match 'AccessDenied|not authorized') { $hint = ' => no permission for this call in that account' }
    return "$($State.Kind): $m$hint"
}

function Invoke-InventorySsoPreCheck {
    <#
    .DESCRIPTION
    Checks every selected profile before the scan (expired SSO tokens used to give silently empty results).
    Offers ONE 'aws sso login' per SSO session for the profiles with an expired/invalid session, re-checks
    them, then lets the user continue with the profiles that work. Returns the profiles to scan
    (string[]) or $null when the user cancels / nothing is usable.
    #>
    param([string[]]$Profiles, [hashtable]$Regions = @{})
    $configData = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    $Profiles = @($Profiles)

    $states = [ordered]@{}
    $first = Get-InventoryProfileAuthStates -Profiles $Profiles -Regions $Regions -ProgressText "Checking credentials of $($Profiles.Count) profile(s)..."
    foreach ($p in $Profiles) { $states[$p] = $first[$p] }

    $expired = @($Profiles | Where-Object { -not $states[$_].Ok -and $states[$_].Kind -eq 'Auth' })
    if ($expired.Count -gt 0) {
        Write-Host ""
        Write-Host "  SSO session expired or invalid for $($expired.Count) profile(s):" -ForegroundColor Yellow
        foreach ($p in $expired) { Write-Host "    - $p" -ForegroundColor Yellow }
        $groups = [ordered]@{}
        foreach ($p in $expired) {
            $k = Get-InventorySsoSessionKey -ProfileName $p -ConfigData $configData
            if (-not $groups.Contains($k.Key)) { $groups[$k.Key] = [PSCustomObject]@{ Key = $k.Key; LoginProfile = $k.LoginProfile; Profiles = @() } }
            $groups[$k.Key].Profiles += $p
        }
        foreach ($g in @($groups.Values)) {
            $label = if ($g.Key -like 'profile:*') { "profile '$($g.LoginProfile)'" } else { "SSO session '$($g.Key)' (via profile '$($g.LoginProfile)')" }
            $resp = if ($Global:Config.SsoAutomation) { 'y' } else { "$(Read-Host "  Run 'aws sso login' for ${label}? (Y/n)")".Trim() }
            if ($resp -eq 'n' -or $resp -eq 'N') { continue }
            if (Invoke-SSOLogin -ProfileName $g.LoginProfile) {
                $again = Get-InventoryProfileAuthStates -Profiles $g.Profiles -Regions $Regions -ProgressText "Re-checking credentials of $(@($g.Profiles).Count) profile(s)..."
                foreach ($p in $g.Profiles) { $states[$p] = $again[$p] }
            } else {
                Write-Host "  Login for $label did not complete." -ForegroundColor Red
            }
        }
    }

    $valid = @($Profiles | Where-Object { $states[$_].Ok })
    $bad   = @($Profiles | Where-Object { -not $states[$_].Ok })
    $global:InventoryLastBadProfiles = @($bad | ForEach-Object { [PSCustomObject]@{ Profile = $_; Reason = (Get-ProfileFailureText -State $states[$_]) } })
    if ($bad.Count -eq 0) { return , [string[]]$valid }

    Write-Host ""
    Write-Host "  These profiles cannot be scanned:" -ForegroundColor Red
    foreach ($p in $bad) {
        $s = $states[$p]
        Write-Host "    - ${p}: $(Get-ProfileFailureText -State $s)" -ForegroundColor DarkYellow
    }
    if ($valid.Count -eq 0) {
        Write-Host "  No profile of this client can be scanned." -ForegroundColor Red
        Read-Host "Press Enter to menu..." | Out-Null
        return $null
    }
    $resp = "$(Read-Host "  Continue with the $($valid.Count) working profile(s)? (Y/n)")".Trim()
    if ($resp -eq 'n' -or $resp -eq 'N') { return $null }
    return , [string[]]$valid
}

function Show-ClientInventory {
    $configData = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }

    # ---- client (SSO session)
    $sessionName = $null
    while ($true) {
        $sessions = @($configData.Sessions.Keys | Sort-Object)
        if ($sessions.Count -eq 0) {
            Write-Host "No SSO sessions found in AWS config." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."; return
        }
        $res = Resolve-MenuResult -Result (Show-Menu -Title "Client Resource Inventory - Select Client" -Options $sessions -EnableFilter) -Count $sessions.Count
        if ($res.Action -eq 'Refresh') {
            $configData = Get-AWSConfigData
            $global:AWSConfigDataCache = $configData
            continue
        }
        if ($res.Action -ne 'Selected') { return }
        $sessionName = $sessions[$res.Index]
        break
    }
    $profiles = @($configData.Sessions[$sessionName] | Sort-Object)
    if ($profiles.Count -eq 0) {
        Write-Host "No profiles found for '$sessionName'." -ForegroundColor Yellow
        Read-Host "Press Enter to menu..."; return
    }

    # ---- profiles (nothing ticked = all)
    if ($profiles.Count -gt 1) {
        while ($true) {
            $res = Resolve-MenuResult -Result (Show-Menu -Title "$sessionName - SPACE = scan only selected profiles, ENTER = start (nothing selected = all $($profiles.Count))" -Options $profiles -MultiSelect) -Count $profiles.Count -MultiSelect
            if ($res.Action -eq 'Refresh') { continue }
            if ($res.Action -ne 'Selected') { return }
            break
        }
        if ($res.Indices.Count -gt 0) { $profiles = @($res.Indices | ForEach-Object { $profiles[$_] }) }
    }

    $opt = Select-InventoryModules
    if ($null -eq $opt) { return }

    # ---- "profile default" region of every profile (main thread; the scan block passes it as --region)
    $defaultRegions = @{}
    foreach ($p in $profiles) { $defaultRegions[$p] = Resolve-InventoryProfileRegion -ProfileName $p }

    $global:RdsOverallBar = @{ From = 0; To = 25 }
    try {
        # ---- credentials: expired SSO tokens used to produce silently empty results
        $checked = Invoke-InventorySsoPreCheck -Profiles $profiles -Regions $defaultRegions
        if ($null -eq $checked -or @($checked).Count -eq 0) { return }
        $skippedProfiles = @($profiles | Where-Object { @($checked) -notcontains $_ })
        $profiles = @($checked)

        # Regions: $null = profile default (resolved per profile in New-InventoryScanUnits)
        $regions = @($null)
        if ($opt.Regions) {
            $in = "$(Read-Host "Regions, comma-separated (e.g. eu-west-1,us-east-1), 'all' = every enabled region, Enter = profile default")".Trim()
            if ($in -eq 'all') {
                $list = @()
                try {
                    $ra = @('ec2', 'describe-regions', '--query', 'Regions[*].RegionName', '--output', 'text', '--profile', $profiles[0])
                    if ($defaultRegions[$profiles[0]]) { $ra += @('--region', $defaultRegions[$profiles[0]]) }
                    $list = @(((Invoke-AWS-WithRetry -Arguments $ra) -join ' ') -split '\s+' | Where-Object { $_ })
                } catch {
                    Write-Log "Could not list regions ($((Get-AwsErrorKind $_)))." -ForegroundColor Yellow
                }
                if ($list.Count -gt 0) { $regions = @($list | Sort-Object) } else { Write-Host "  Could not list regions - using profile default." -ForegroundColor Yellow }
            } elseif ($in) {
                $regions = @($in -split '[,\s]+' | Where-Object { $_ -match '^[a-z]{2}(-[a-z]+)+-\d+$' } | Select-Object -Unique)
                if ($regions.Count -eq 0) { Write-Host "  No valid region names - using profile default." -ForegroundColor Yellow; $regions = @($null) }
            }
        }

        $units = @(New-InventoryScanUnits -Profiles $profiles -Regions $regions -DefaultRegions $defaultRegions)

        $active = @($script:InventoryModules | Where-Object { $opt[$_.Key] } | ForEach-Object { $_.Label })
        Clear-Host
        Write-Host ""
        Write-Host "  Client Resource Inventory: $sessionName" -ForegroundColor Cyan
        Write-Host "  Scanning $($profiles.Count) profile(s) x $($regions.Count) region(s) — RDS, Aurora, Blue/Green, EC2" -ForegroundColor Gray
        if ($active) { Write-Host "  + $($active -join ', ')" -ForegroundColor Gray }
        if ($skippedProfiles.Count -gt 0) { Write-Host "  Skipped (no valid session): $($skippedProfiles -join ', ')" -ForegroundColor DarkYellow }
        Write-Host ""

        Set-RdsOverallStep @(25, 100)
        # PS-16: the units are scanned in a runspace pool (PowerShell 5.1 too; -Parallel exists only in PowerShell 7)
        $results = @()
        if (@($units).Count -gt 0) {
            $results = @(Invoke-InventoryScanPool -Units @($units) -Opt $opt -ThrottleLimit 5 -ProgressText ("Scanning {0} unit(s), up to 5 at a time..." -f @($units).Count))
        }
    } finally {
        $global:RdsOverallBar = $null
    }

    # Normalize: one fixed column set (core 7 + columns of selected modules), '-' for blanks
    $selMods = @($script:InventoryModules | Where-Object { $opt[$_.Key] })
    $cols = @('Profile') + @($selMods | Where-Object { $_.Prefix } | ForEach-Object { $_.Columns }) +
            @('Type', 'Name', 'Status', 'Engine', 'Class', 'Endpoint') +
            @($selMods | Where-Object { -not $_.Prefix } | ForEach-Object { $_.Columns })
    $rows = [System.Collections.Generic.List[PSCustomObject]]::new()
    foreach ($res in $results) {
        foreach ($r in $res.Rows) {
            $o = [ordered]@{}
            foreach ($c in $cols) {
                $v = $r.$c
                $o[$c] = if ($null -eq $v -or "$v" -eq '') { '-' } else { $v }
            }
            $rows.Add([PSCustomObject]$o)
        }
    }

    Write-Host ""
    Write-Host "  Total: $($rows.Count) resource(s) across $($profiles.Count) profile(s)$(if ($skippedProfiles.Count -gt 0) { " ($($skippedProfiles.Count) skipped: no valid session)" })" -ForegroundColor Cyan
    Write-Host ""

    if ($rows.Count -eq 0) {
        Write-Host "  No resources found. Check that SSO tokens are valid for this client." -ForegroundColor Yellow
    } else {
        $sortKeys = @('Profile') + @(if ($cols -contains 'Region') { 'Region' }) + @('Type', 'Name')
        $sorted = @($rows | Sort-Object $sortKeys)
        if ($selMods.Count -eq 0) {
            $sorted | Format-Table -AutoSize | Out-Host
        } else {
            # wide data: one table per resource type, hiding columns empty for that type and splitting
            # the rest into chunks that fit the console width (key columns repeated in every chunk)
            $maxW = 0
            try { $maxW = $Host.UI.RawUI.WindowSize.Width } catch { Write-RdsIgnored $_ }
            if ($maxW -lt 60) { $maxW = 120 }
            $keys = @('Profile') + @($selMods | Where-Object { $_.Prefix } | ForEach-Object { $_.Columns }) + @('Name')
            foreach ($g in ($sorted | Group-Object Type)) {
                Write-Host "  $($g.Name) ($($g.Count))" -ForegroundColor Yellow
                $width = @{}
                foreach ($c in $cols) {
                    $width[$c] = 1 + (@($c.Length) + @($g.Group | ForEach-Object { "$($_.$c)".Length }) | Measure-Object -Maximum).Maximum
                }
                $rest = @($cols | Where-Object { $c = $_; $c -ne 'Type' -and $c -notin $keys -and @($g.Group | Where-Object { "$($_.$c)" -ne '-' }).Count -gt 0 })
                $keyW  = ($keys | ForEach-Object { $width[$_] } | Measure-Object -Sum).Sum
                $chunk = @(); $cur = $keyW
                foreach ($c in $rest) {
                    if ($chunk.Count -gt 0 -and $cur + $width[$c] -gt $maxW - 2) {
                        $g.Group | Format-Table -Property ($keys + $chunk) -AutoSize | Out-Host
                        $chunk = @(); $cur = $keyW
                    }
                    $chunk += $c; $cur += $width[$c]
                }
                $g.Group | Format-Table -Property ($keys + $chunk) -AutoSize | Out-Host
            }
        }

        if ($opt.Summary) {
            Write-Host "  Summary per type" -ForegroundColor Yellow
            $sorted | Group-Object Type | ForEach-Object {
                $o = [ordered]@{ Type = $_.Name; Count = $_.Count }
                if ($cols -contains 'StorageGB') { $o.StorageGB = [int](@($_.Group | Where-Object { "$($_.StorageGB)" -ne '-' } | ForEach-Object { [double]$_.StorageGB }) | Measure-Object -Sum).Sum }
                [PSCustomObject]$o
            } | Format-Table -AutoSize | Out-Host
            Write-Host "  Summary per profile" -ForegroundColor Yellow
            $sorted | Group-Object Profile | ForEach-Object { [PSCustomObject]@{ Profile = $_.Name; Resources = $_.Count } } | Format-Table -AutoSize | Out-Host
        }
    }

    # W-10: the failed-call count is always in the footer; the detail list is the 'Errors' module
    $errList = @($results | ForEach-Object { $_.Errors } | Sort-Object -Unique)
    if ($errList.Count -eq 0) {
        Write-Host "  Scan problems: none" -ForegroundColor Green
        try { Send-BGNotification -Title 'Inventory Scan Completed' -Message "Client '$sessionName': $($rows.Count) resource(s) scanned with 0 errors." -Status 'AVAILABLE' -Async } catch { Write-RdsIgnored $_ }
    } else {
        Write-Host "  Scan problems: $($errList.Count) call(s) returned nothing (rows missing from this report) - see the 'Errors' module" -ForegroundColor Red
        try { Send-BGNotification -Title 'Inventory Scan Completed (with errors)' -Message "Client '$sessionName': $($rows.Count) resource(s), $($errList.Count) failed call(s)." -Status 'FAILED' -Async } catch { Write-RdsIgnored $_ }
    }
    if ($opt.Errors) {
        if ($errList.Count -gt 0) {
            Write-Host "  Scan problems — these calls returned nothing:" -ForegroundColor Red
            $errList | ForEach-Object {
                if ($_ -match '^(\S+) \[(.+?)\]: (.*)$') { [PSCustomObject]@{ Tag = $Matches[1]; Call = $Matches[2]; Msg = ($Matches[3] -replace ' when calling the .*? operation', '') } }
            } | Group-Object Tag, Msg | ForEach-Object {
                Write-Host "    $($_.Group[0].Tag): $($_.Count) call(s) failed — $($_.Group[0].Msg)" -ForegroundColor DarkYellow
                Write-Host "      $(($_.Group | ForEach-Object { $_.Call }) -join ', ')" -ForegroundColor DarkGray
            }
        }
        Write-Host ""
    }

    if ($rows.Count -eq 0) { Read-Host "Press Enter to menu..."; return }
    # W-10: the failed calls go to a sidecar file next to the exported report (pseudo-rows would corrupt the CSV)
    $exportStamp = Get-TimeStamp
    $safeSession = Get-ExportSafeFileName -Name $sessionName
    $global:LastExportReportPath = $null
    Export-Report -Data $sorted -DefaultFileName "inventory_${safeSession}_$exportStamp"
    if ($errList.Count -gt 0 -and $global:LastExportReportPath) {
        try {
            $sidecarDir = Split-Path -Parent $global:LastExportReportPath
            $sidecarBase = [System.IO.Path]::GetFileNameWithoutExtension($global:LastExportReportPath)
            $sidecar = Join-Path $sidecarDir "${sidecarBase}_scan_errors.txt"
            $text = (@("Inventory scan: $($errList.Count) call(s) returned nothing - the report is missing these rows.", '') + @($errList)) -join "`r`n"
            [System.IO.File]::WriteAllText($sidecar, $text + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
            Write-Host "  Scan problems written to: $sidecar" -ForegroundColor DarkYellow
        } catch { Write-RdsIgnored $_ }
    }
}
