# --- NOTIFICATION & DEPLOYMENT TRACKER ---
#
# State file : $global:TrackedDeploymentsPath (logs\tracked_deployments.json) - always a JSON array.
# Lock file  : tracked_deployments.lock next to it (FileShare.None) - serialises read-modify-write
#              between several windows of the tool, so a deployment is notified exactly once.
# Watcher    : Invoke-BGWatcherTick (called every ~50 ms from menu idle loops) never blocks: it starts ONE
#              background job per CheckIntervalSeconds and a later tick harvests it.

$script:BGTrackerLockDepth = 0
$script:BGTrackerLockStream = $null
$script:BGTrackerCorruptNotice = $null
$script:BGTrackerLastSummary = $null
$script:BGWatcherIntervalSeconds = $null
$script:BGWatcherJob = $null
$script:BGWatcherJobStarted = $null
$script:BGWatcherJobTimeoutSeconds = 600
$script:BGWatcherAbandonedJobs = New-Object System.Collections.Generic.List[object]
$script:BGNotifySoundJobs = New-Object System.Collections.Generic.List[object]
$script:BGNotifiedIds = @{}
$script:BGTrackerSuccessStatuses = @('AVAILABLE', 'SWITCHOVER_COMPLETED', 'UPGRADE_COMPLETED', 'REPLICA_READY')
$script:BGTrackerErrorStatuses = @('INVALID_CONFIGURATION', 'SWITCHOVER_FAILED', 'FAILED')
$script:BGTrackerIntervalChoices = @(30, 60, 120, 300)
$script:BGToastAppId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'

# --- small conversion helpers ---

function ConvertTo-BGTrackerInt {
    param($Value, [int]$Default)
    if ($null -eq $Value) { return $Default }
    $n = 0
    if ([int]::TryParse(([string]$Value).Trim(), [ref]$n)) { return $n }
    return $Default
}

function ConvertTo-BGTrackerBool {
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [string]) { return ($Value.Trim() -eq 'true' -or $Value.Trim() -eq '1') }
    return [bool]$Value
}

function ConvertTo-BGTrackerDate {
    # Dates are stored as 'yyyy-MM-dd HH:mm:ss' strings; PS 7 may hand back DateTime for ISO strings.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value }
    $s = ([string]$Value).Trim()
    if (-not $s) { return $null }
    $dt = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AllowWhiteSpaces
    if ([datetime]::TryParseExact($s, 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dt)) { return $dt }
    if ([datetime]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$dt)) { return $dt }
    return $null
}

function Format-BGTrackerDate {
    param($Value)
    $dt = ConvertTo-BGTrackerDate $Value
    if ($dt) { return $dt.ToString('yyyy-MM-dd HH:mm:ss') }
    if ($null -eq $Value) { return '' }
    return [string]$Value
}

function Set-BGTrackerProperty {
    # Sets a property on a PSCustomObject read from JSON (adds it when an older file does not have it).
    param($Item, [string]$Name, $Value)
    if ($null -eq $Item) { return }
    if ($Item.PSObject.Properties[$Name]) { $Item.$Name = $Value }
    else { $Item | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force }
}

function Write-BGNotifTextFile {
    param([string]$Path, [string]$Text)
    Write-AtomicTextFile -Path $Path -Text $Text
}

# --- CONFIG ---

function global:Get-BGNotificationConfig {
    $default = [ordered]@{
        EnableDesktopToast   = $true
        EnableSound          = $true
        AutoTrackOnCreate    = "ALWAYS"  # ALWAYS, ASK, DISABLED
        CheckIntervalSeconds = 60
        RetentionDays        = 7         # 0 = disabled, >0 = auto-clean completed older than N days
        SoundFrequency       = 800
        SoundDurationMs      = 300
    }

    $apply = {
        param($src)
        if ($null -ne $src.EnableDesktopToast)   { $default.EnableDesktopToast = ConvertTo-BGTrackerBool $src.EnableDesktopToast }
        if ($null -ne $src.EnableSound)          { $default.EnableSound = ConvertTo-BGTrackerBool $src.EnableSound }
        if ($null -ne $src.AutoTrackOnCreate) {
            $v = ([string]$src.AutoTrackOnCreate).Trim().ToUpperInvariant()
            if ($v -in @('ALWAYS', 'ASK', 'DISABLED')) { $default.AutoTrackOnCreate = $v }
        }
        if ($null -ne $src.CheckIntervalSeconds) { $default.CheckIntervalSeconds = ConvertTo-BGTrackerInt $src.CheckIntervalSeconds $default.CheckIntervalSeconds }
        if ($null -ne $src.RetentionDays)        { $default.RetentionDays = ConvertTo-BGTrackerInt $src.RetentionDays $default.RetentionDays }
        if ($null -ne $src.SoundFrequency)       { $default.SoundFrequency = ConvertTo-BGTrackerInt $src.SoundFrequency $default.SoundFrequency }
        if ($null -ne $src.SoundDurationMs)      { $default.SoundDurationMs = ConvertTo-BGTrackerInt $src.SoundDurationMs $default.SoundDurationMs }
    }

    # Fallback to rds_bg_manager.config.psd1 if present
    if ($Global:Config -and $Global:Config.Notification -is [System.Collections.IDictionary]) {
        try { & $apply ([PSCustomObject]$Global:Config.Notification) } catch { Write-RdsIgnored $_ }
    }

    # Dedicated JSON config file has highest priority (and is updated by UI menu)
    if ($global:NotificationConfigPath -and (Test-Path -LiteralPath $global:NotificationConfigPath)) {
        try {
            $content = [System.IO.File]::ReadAllText($global:NotificationConfigPath)
            if (![string]::IsNullOrWhiteSpace($content)) {
                $json = ConvertFrom-Json -InputObject $content
                if ($json -and $json -isnot [System.Array]) { & $apply $json }
            }
        } catch {
            # A broken config file is never overwritten here - defaults apply until it is fixed or saved from the menu.
            Write-RdsIgnored $_
        }
    } elseif ($global:NotificationConfigPath) {
        try { Write-BGNotifTextFile -Path $global:NotificationConfigPath -Text ([PSCustomObject]$default | ConvertTo-Json -Depth 5) } catch { Write-RdsIgnored $_ }
    }

    return [PSCustomObject]$default
}

function global:Save-BGNotificationConfig {
    param([PSCustomObject]$Config)
    try {
        $jsonStr = $Config | ConvertTo-Json -Depth 5
        Write-BGNotifTextFile -Path $global:NotificationConfigPath -Text $jsonStr
        $script:BGWatcherIntervalSeconds = $null   # the watcher re-reads CheckIntervalSeconds
        return $true
    } catch {
        Write-Log "Failed to save notification config: $_" -ForegroundColor Yellow
        return $false
    } finally {
        $script:BGWatcherIntervalSeconds = $null
    }
}

function Get-BGWatcherIntervalSeconds {
    if (-not $script:BGWatcherIntervalSeconds) {
        $sec = 60
        try {
            $v = [int](Get-BGNotificationConfig).CheckIntervalSeconds
            if ($v -gt 0) { $sec = $v }
        } catch { Write-RdsIgnored $_ }
        $script:BGWatcherIntervalSeconds = [math]::Max(15, $sec)
    }
    return [int]$script:BGWatcherIntervalSeconds
}

# --- STATE FILE (lock, read, atomic write) ---

function Get-BGTrackerLockPath {
    $dir = Split-Path -Path $global:TrackedDeploymentsPath -Parent
    if (-not $dir) { $dir = '.' }
    return (Join-Path $dir 'tracked_deployments.lock')
}

function Enter-BGTrackerLock {
    <#
    .DESCRIPTION
    Takes the cross-process tracker lock (re-entrant inside this process). Returns $false when another
    window still holds it after -TimeoutMs. Always pair a $true result with Exit-BGTrackerLock.
    #>
    param([int]$TimeoutMs = 5000)
    if ($script:BGTrackerLockDepth -gt 0 -and $script:BGTrackerLockStream) {
        $script:BGTrackerLockDepth++
        return $true
    }
    $path = Get-BGTrackerLockPath
    try {
        $dir = Split-Path -Path $path -Parent
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    } catch { Write-RdsIgnored $_ }
    $deadline = (Get-Date).AddMilliseconds([math]::Max(0, $TimeoutMs))
    while ($true) {
        try {
            $script:BGTrackerLockStream = [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $script:BGTrackerLockDepth = 1
            return $true
        } catch {
            if ((Get-Date) -ge $deadline) { return $false }
            [System.Threading.Thread]::Sleep(100)
        }
    }
}

function Exit-BGTrackerLock {
    if ($script:BGTrackerLockDepth -gt 1) { $script:BGTrackerLockDepth--; return }
    $script:BGTrackerLockDepth = 0
    if ($script:BGTrackerLockStream) {
        try { $script:BGTrackerLockStream.Dispose() } catch { Write-RdsIgnored $_ }
    }
    $script:BGTrackerLockStream = $null
}

function Read-BGTrackerFile {
    <#
    .DESCRIPTION
    Reads the tracker file. Returns @{ Ok; Items; Error }.
    Ok = $false only when the file exists but cannot be READ (sharing violation, permissions) - callers
    must then not write (they would overwrite data they never saw).
    A file that cannot be PARSED is renamed to *.corrupt-<timestamp>, a warning is logged and kept for
    the tracker view, and an empty list is returned (Ok = $true).
    Accepts both a JSON array and a single object (files written by older versions).
    #>
    $path = $global:TrackedDeploymentsPath
    $res = [PSCustomObject]@{ Ok = $true; Items = @(); Error = $null }
    if (-not $path -or -not [System.IO.File]::Exists($path)) { return $res }

    $content = $null
    for ($i = 0; $i -lt 5; $i++) {
        try { $content = [System.IO.File]::ReadAllText($path); break }
        catch {
            $res.Error = "$($_.Exception.Message)"
            if ($i -lt 4) { [System.Threading.Thread]::Sleep(100) }
        }
    }
    if ($null -eq $content) {
        if (-not [System.IO.File]::Exists($path)) { $res.Error = $null; return $res }   # replaced/deleted meanwhile
        $res.Ok = $false
        return $res
    }
    $res.Error = $null
    if ([string]::IsNullOrWhiteSpace($content)) { return $res }

    $data = $null
    $valid = $true
    try {
        $data = ConvertFrom-Json -InputObject $content
    } catch { $valid = $false }
    $items = @()
    if ($valid -and $null -ne $data) {
        $items = @($data)   # assigned first: a top-level array stays one object on PS 5.1 until wrapped
        foreach ($it in $items) {
            if ($null -eq $it -or $it -isnot [System.Management.Automation.PSCustomObject]) { $valid = $false; break }
        }
    }
    if (-not $valid) {
        $backup = "$path.corrupt-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        $n = 1
        while ([System.IO.File]::Exists($backup)) { $n++; $backup = "$path.corrupt-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$n" }
        $moved = $false
        try { [System.IO.File]::Move($path, $backup); $moved = $true } catch { Write-RdsIgnored $_ }
        if ($moved) {
            $msg = "Tracked deployments file was corrupt and has been moved to '$backup'. Tracking starts with an empty list."
        } else {
            $msg = "Tracked deployments file '$path' is corrupt and could not be renamed."
            $res.Ok = $false   # never overwrite a file we could not back up
        }
        $script:BGTrackerCorruptNotice = $msg
        try { Write-Log "WARNING: $msg" -NoConsole } catch { Write-RdsIgnored $_ }
        $res.Error = $msg
        return $res
    }
    $res.Items = $items
    return $res
}

function Write-BGTrackerFile {
    param([object[]]$Items)
    $list = @($Items | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) { $json = '[]' }
    else { $json = ConvertTo-Json -InputObject $list -Depth 5 }
    Write-BGNotifTextFile -Path $global:TrackedDeploymentsPath -Text $json
}

function global:Get-TrackedBGDeployments {
    $r = Read-BGTrackerFile
    return $r.Items
}

function global:Save-TrackedBGDeployments {
    param([array]$Deployments)
    # PS-9: without the lock the file is never written - it would overwrite another window's change. Retry, then a visible error.
    $locked = $false
    try {
        for ($attempt = 1; $attempt -le 3 -and -not $locked; $attempt++) { $locked = Enter-BGTrackerLock -TimeoutMs 5000 }
        if (-not $locked) {
            Write-Host "Tracker NOT saved: another window holds the tracker lock. Close the other window, then retry." -ForegroundColor Red
            Write-Log "Tracker not saved - lock busy after 3 attempts." -NoConsole
            return $false
        }
        Write-BGTrackerFile -Items @($Deployments)
        return $true
    } catch {
        Write-Log "Failed to save tracked deployments: $_" -ForegroundColor Yellow
        return $false
    } finally {
        if ($locked) { Exit-BGTrackerLock }
    }
}

function global:Add-TrackedBGDeployment {
    param(
        [string]$BgId,
        [string]$BgName,
        [string]$SourceDB,
        [Alias('Profile')][string]$ProfileName,
        [string]$TargetVersion,
        [string]$Region
    )
    if ([string]::IsNullOrWhiteSpace($BgId)) { return }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = $global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        try { $Region = Get-EffectiveRegion } catch { $Region = $global:AWSRegion }
    }

    if (-not (Enter-BGTrackerLock -TimeoutMs 5000)) {
        Write-Log "Could not register deployment for tracking: tracker file is locked by another window." -ForegroundColor Yellow
        return
    }
    try {
        $r = Read-BGTrackerFile
        if (-not $r.Ok) {
            Write-Log "Could not register deployment for tracking: $($r.Error)" -ForegroundColor Yellow
            return
        }
        $list = @($r.Items)
        $existing = @($list | Where-Object { [string]$_.BgId -eq $BgId })
        if ($existing.Count -gt 0) { return $list }

        $newItem = [PSCustomObject]@{
            BgId          = $BgId
            BgName        = $BgName
            SourceDB      = $SourceDB
            Profile       = $ProfileName
            Region        = $Region
            TargetVersion = $TargetVersion
            CreatedAt     = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            Status        = "PROVISIONING"
            Notified      = $false
            CompletedAt   = $null
            LastChecked   = $null
            LastError     = $null
        }
        $list += $newItem
        Write-BGTrackerFile -Items $list
        Write-Log "Tracked deployment registered: $BgName ($BgId)" -ForegroundColor DarkGray
        return $list
    } catch {
        Write-Log "Could not register deployment for tracking: $_" -ForegroundColor Yellow
    } finally {
        Exit-BGTrackerLock
    }
}

function global:Add-TrackedEngineUpgrade {
    param(
        [string]$ResourceId,
        [ValidateSet('instance', 'cluster')][string]$ResourceType = 'instance',
        [string]$FromVersion,
        [string]$TargetVersion,
        [Alias('Profile')][string]$ProfileName,
        [string]$Region,
        [switch]$WasStopped
    )
    if ([string]::IsNullOrWhiteSpace($ResourceId) -or [string]::IsNullOrWhiteSpace($TargetVersion)) { return }
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { $ProfileName = $global:AWSProfile }
    if ([string]::IsNullOrWhiteSpace($Region)) {
        try { $Region = Get-EffectiveRegion } catch { $Region = $global:AWSRegion }
    }
    $resTag = if ($ResourceType -eq 'cluster') { 'cluster' } else { 'db' }
    $labelName = if ($ResourceType -eq 'cluster') { "[Upgrade cluster] $ResourceId" } else { "[Upgrade] $ResourceId" }

    if (-not (Enter-BGTrackerLock -TimeoutMs 5000)) {
        Write-Log "Could not register engine upgrade for tracking: tracker file is locked by another window." -ForegroundColor Yellow
        return
    }
    try {
        $r = Read-BGTrackerFile
        if (-not $r.Ok) {
            Write-Log "Could not register engine upgrade for tracking: $($r.Error)" -ForegroundColor Yellow
            return
        }
        $list = @($r.Items)
        $existing = @($list | Where-Object {
            $_ -and $_.PSObject.Properties['Kind'] -and [string]$_.Kind -eq 'ENGINE_UPGRADE' -and
            -not (ConvertTo-BGTrackerBool $_.Notified) -and
            [string]$_.SourceDB -eq $ResourceId -and
            [string]$_.TargetVersion -eq $TargetVersion -and
            [string]$_.Profile -eq $ProfileName -and
            ($(if ($_.PSObject.Properties['ResourceType']) { [string]$_.ResourceType } else { 'instance' }) -eq $ResourceType)
        })
        if ($existing.Count -gt 0) { return $list }

        $baseId = "upg:$resTag`:$ResourceId`:$TargetVersion`:$(Get-Date -Format 'yyyyMMddHHmmss')"
        $bgId = $baseId
        $suffix = 1
        while (@($list | Where-Object { $_ -and [string]$_.BgId -eq $bgId }).Count -gt 0) {
            $suffix++
            $bgId = "$baseId-$suffix"
        }

        $newItem = [PSCustomObject]@{
            BgId          = $bgId
            Kind          = 'ENGINE_UPGRADE'
            ResourceType  = $ResourceType
            BgName        = $labelName
            SourceDB      = $ResourceId
            FromVersion   = $FromVersion
            Profile       = $ProfileName
            Region        = $Region
            TargetVersion = $TargetVersion
            CreatedAt     = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            Status        = "UPGRADING"
            Notified      = $false
            WasStopped    = [bool]$WasStopped
            StopPrompted  = $false
            SeenActive    = $false
            StaleChecks   = 0
            CompletedAt   = $null
            LastChecked   = $null
            LastError     = $null
            LastDetail    = $null
        }
        $list += $newItem
        Write-BGTrackerFile -Items $list
        Write-Log "Tracked engine upgrade registered: $labelName ($FromVersion -> $TargetVersion, $bgId)" -ForegroundColor DarkGray
        return $list
    } catch {
        Write-Log "Could not register engine upgrade for tracking: $_" -ForegroundColor Yellow
    } finally {
        Exit-BGTrackerLock
    }
}

# --- NOTIFICATION OUTPUT (sound + toast) ---

function Get-BGNotificationSoundPattern {
    <#
    .DESCRIPTION
    Returns the chime as a flat int array (freq, ms, freq, ms, ...). The built-in success/error patterns
    are designed for SoundFrequency 800 Hz / SoundDurationMs 300 ms and scaled from the configured values.
    #>
    param([string]$Status, [int]$Frequency = 800, [int]$DurationMs = 300)
    if ($Frequency -le 0) { $Frequency = 800 }
    if ($DurationMs -le 0) { $DurationMs = 300 }
    $fScale = $Frequency / 800.0
    $dScale = $DurationMs / 300.0
    if ($Status -in $script:BGTrackerSuccessStatuses) { $base = @(700, 150, 900, 150, 1200, 300) }
    else { $base = @(1000, 200, 600, 300) }
    $out = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt $base.Count; $i += 2) {
        $f = [int][math]::Round($base[$i] * $fScale)
        $d = [int][math]::Round($base[$i + 1] * $dScale)
        $out.Add([int][math]::Min(32767, [math]::Max(37, $f)))
        $out.Add([int][math]::Min(5000, [math]::Max(10, $d)))
    }
    return , $out.ToArray()
}

function Clear-BGNotificationSoundJobs {
    if ($script:BGNotifySoundJobs.Count -eq 0 -and $script:BGWatcherAbandonedJobs.Count -eq 0) { return }
    foreach ($list in @($script:BGNotifySoundJobs, $script:BGWatcherAbandonedJobs)) {
        foreach ($j in @($list.ToArray())) {
            try {
                if ($null -eq $j -or [string]$j.State -notin @('NotStarted', 'Running', 'Stopping')) {
                    if ($j) { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue }
                    [void]$list.Remove($j)
                }
            } catch { [void]$list.Remove($j) }
        }
    }
}

function Invoke-BGNotificationSound {
    param([string]$Status, [int]$Frequency = 800, [int]$DurationMs = 300, [switch]$Async)
    $pattern = Get-BGNotificationSoundPattern -Status $Status -Frequency $Frequency -DurationMs $DurationMs
    if (-not $global:IsWindowsOS) {
        try { [System.Console]::Write([char]7) } catch { Write-RdsIgnored $_ }
        return
    }
    if ($Async) {
        try {
            $j = Start-BackgroundJob -ScriptBlock {
                param([string]$p)
                $v = @($p -split ',' | ForEach-Object { [int]$_ })
                for ($i = 0; $i + 1 -lt $v.Count; $i += 2) {
                    try { [System.Console]::Beep($v[$i], $v[$i + 1]) } catch { $null = $_ }
                }
            } -ArgumentList @(($pattern -join ','))
            if ($j) { $script:BGNotifySoundJobs.Add($j) }
            return
        } catch { Write-RdsIgnored $_ }
    }
    try {
        for ($i = 0; $i + 1 -lt $pattern.Count; $i += 2) { [System.Console]::Beep($pattern[$i], $pattern[$i + 1]) }
    } catch {
        try { [System.Console]::Write([char]7) } catch { Write-RdsIgnored $_ }
    }
}

function Get-BGToastScriptText {
    <#
    .DESCRIPTION
    Windows PowerShell 5.1 script that shows a toast (registered PowerShell AppUserModelID) and, with
    -WithBalloonFallback, falls back to a tray balloon that is disposed after a few seconds.
    Title/message travel as base64 (UTF-8), so no quoting/escaping issue can break the script.
    #>
    param([string]$Title, [string]$Message, [string]$BalloonIcon = 'Info', [switch]$WithBalloonFallback)
    $t64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string]$Title))
    $m64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string]$Message))
    if ($BalloonIcon -notin @('Info', 'Warning', 'Error')) { $BalloonIcon = 'Info' }
    $core = @'
$ErrorActionPreference = 'Stop'
$t = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__T__'))
$m = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__M__'))
$toastShown = $false
try {
    $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $x = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
    $n = $x.GetElementsByTagName('text')
    $null = $n.Item(0).AppendChild($x.CreateTextNode($t))
    $null = $n.Item(1).AppendChild($x.CreateTextNode($m))
    $toast = [Windows.UI.Notifications.ToastNotification]::new($x)
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('__APPID__').Show($toast)
    $toastShown = $true
} catch {
    if (-not $__BALLOON__) { throw }
}
'@
    $balloon = @'
if (-not $toastShown) {
    $ni = $null
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $ni = New-Object System.Windows.Forms.NotifyIcon
        $ni.Icon = [System.Drawing.SystemIcons]::Information
        $ni.BalloonTipTitle = $t
        $ni.BalloonTipText = $m
        $ni.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::__ICON__
        $ni.Visible = $true
        $ni.ShowBalloonTip(8000)
        Start-Sleep -Seconds 9
    } catch { $null = $_ } finally {
        if ($ni) { try { $ni.Visible = $false; $ni.Dispose() } catch { $null = $_ } }
    }
}
'@
    $text = $core.Replace('__T__', $t64).Replace('__M__', $m64).Replace('__APPID__', $script:BGToastAppId)
    if ($WithBalloonFallback) {
        $text = $text.Replace('$__BALLOON__', '$true') + "`n" + $balloon.Replace('__ICON__', $BalloonIcon)
    } else {
        $text = $text.Replace('$__BALLOON__', '$false')
    }
    return $text
}

function Start-BGNotifyProcess {
    # Fire-and-forget native process with an argument list that needs no quoting (PS 7 / .NET Core).
    param([string]$FilePath, [string[]]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $false
    $psi.RedirectStandardError = $false
    $psi.CreateNoWindow = $true
    if ($psi.PSObject.Properties['ArgumentList'] -and $null -ne $psi.ArgumentList) {
        foreach ($a in $Arguments) { $psi.ArgumentList.Add([string]$a) }
    } else {
        $psi.Arguments = (@($Arguments | ForEach-Object { '"' + ([string]$_ -replace '"', "'") + '"' }) -join ' ')
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($p) { try { $p.Dispose() } catch { Write-RdsIgnored $_ } }
}

function Show-BGNotificationToast {
    param([string]$Title, [string]$Message, [string]$Status)
    $isOk = $Status -in $script:BGTrackerSuccessStatuses
    if ($Message.Length -gt 400) { $Message = $Message.Substring(0, 400) }
    if ($Title.Length -gt 120) { $Title = $Title.Substring(0, 120) }

    if ($global:IsWindowsOS) {
        $shown = $false
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            # Windows PowerShell 5.1: WinRT toast in-process (fast) with PowerShell's registered AppId.
            try {
                & ([scriptblock]::Create((Get-BGToastScriptText -Title $Title -Message $Message)))
                $shown = $true
            } catch { Write-RdsIgnored $_ }
        }
        if (-not $shown) {
            # PowerShell 7 has no WinRT projection: a hidden, detached Windows PowerShell shows it
            # (toast, or a tray balloon that it disposes itself after a few seconds).
            $icon = 'Info'
            if (-not $isOk) { $icon = 'Error' }
            $childScript = Get-BGToastScriptText -Title $Title -Message $Message -BalloonIcon $icon -WithBalloonFallback
            $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childScript))
            $exe = $null
            if ($env:SystemRoot) {
                $cand = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                if (Test-Path -LiteralPath $cand) { $exe = $cand }
            }
            if (-not $exe) { $exe = 'powershell.exe' }
            Start-Process -FilePath $exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-EncodedCommand', $enc) | Out-Null
        }
        return
    }

    # Native notifiers get plain text: double quotes/backslashes replaced (no quoting surprises).
    $t = ([string]$Title -replace '["\\]', "'")
    $m = ([string]$Message -replace '["\\]', "'")
    $isMac = [bool](Get-Variable -Name IsMacOS -ValueOnly -ErrorAction SilentlyContinue)
    if ($isMac) {
        $osa = Get-Command osascript -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($osa) {
            # Text is passed as argv - never interpolated into AppleScript source.
            Start-BGNotifyProcess -FilePath $osa.Source -Arguments @('-e', 'on run argv', '-e', 'display notification (item 2 of argv) with title (item 1 of argv)', '-e', 'end run', $t, $m)
        }
        return
    }
    $ns = Get-Command notify-send -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($ns) {
        $urgency = 'critical'
        if ($isOk) { $urgency = 'normal' }
        Start-BGNotifyProcess -FilePath $ns.Source -Arguments @('-a', 'RDS BG Manager', '-u', $urgency, '--', $t, $m)
    }
}

function global:Send-BGNotification {
    <#
    .DESCRIPTION
    Sound chime (SoundFrequency / SoundDurationMs scale the pattern) + desktop notification.
    Never throws. -Async plays the chime in a background job (used by the menu watcher).
    #>
    param(
        [string]$Title = "AWS RDS Blue/Green Ready",
        [string]$Message = "Deployment is ready.",
        [string]$Status = "AVAILABLE",
        [switch]$Async
    )
    try {
        $cfg = Get-BGNotificationConfig
        if ($cfg.EnableSound) {
            try { Invoke-BGNotificationSound -Status $Status -Frequency $cfg.SoundFrequency -DurationMs $cfg.SoundDurationMs -Async:$Async } catch { Write-RdsIgnored $_ }
        }
        if ($cfg.EnableDesktopToast) {
            try { Show-BGNotificationToast -Title $Title -Message $Message -Status $Status }
            catch { try { Write-Log "Desktop notification failed: $($_.Exception.Message)" -NoConsole } catch { Write-RdsIgnored $_ } }
        }
    } catch { Write-RdsIgnored $_ }
}

# --- RETENTION ---

function global:Cleanup-TrackedBGDeployments {
    param([int]$Days = -1, [switch]$Quiet)
    $retention = $Days
    if ($retention -lt 0) {
        $retention = 7
        try { $retention = [int](Get-BGNotificationConfig).RetentionDays } catch { Write-RdsIgnored $_ }
    }
    if ($retention -le 0) { return }

    if (-not (Enter-BGTrackerLock -TimeoutMs 1000)) { return }
    try {
        $r = Read-BGTrackerFile
        if (-not $r.Ok) { return }
        $tracked = @($r.Items)
        if ($tracked.Count -eq 0) { return }

        $cutoff = (Get-Date).AddDays(-$retention)
        $cleaned = @()
        $removedCount = 0
        foreach ($item in $tracked) {
            if (ConvertTo-BGTrackerBool $item.Notified) {
                $dt = ConvertTo-BGTrackerDate $item.CompletedAt
                if (-not $dt) { $dt = ConvertTo-BGTrackerDate $item.CreatedAt }
                if ($dt -and $dt -lt $cutoff) { $removedCount++; continue }
            }
            $cleaned += $item
        }
        if ($removedCount -gt 0) {
            Write-BGTrackerFile -Items $cleaned
            $msg = "Auto-cleaned $removedCount completed deployment(s) older than $retention day(s)."
            if ($Quiet) { Write-Log $msg -NoConsole } else { Write-Log $msg -ForegroundColor DarkGray }
        }
    } catch {
        try { Write-Log "Tracker cleanup failed: $_" -NoConsole } catch { Write-RdsIgnored $_ }
    } finally {
        Exit-BGTrackerLock
    }
}

# --- STATUS CHECK (background job + shared result handling) ---

function Get-BGWatcherJobScript {
    # Self-contained (runs in a thread job / Start-Job): raw aws per tracked deployment, stderr separate.
    return {
        param([string]$ItemsJson)
        $ErrorActionPreference = 'Continue'
        $items = @()
        try {
            $parsed = ConvertFrom-Json -InputObject $ItemsJson
            $items = @($parsed)
        } catch { $null = $_ }
        foreach ($it in $items) {
            if ($null -eq $it) { continue }
            $kind = if ($it.PSObject.Properties['Kind'] -and $it.Kind) { [string]$it.Kind } else { 'BG' }
            $res = [ordered]@{
                BgId              = [string]$it.BgId
                Status            = $null
                NotFound          = $false
                Error             = $null
                Region            = $null
                Profile           = [string]$it.Profile
                Ambiguous         = [bool]$it.Ambiguous
                Detail            = $null
                CurrentVersion    = $null
                HasPendingUpgrade = $false
            }
            try {
                if ([string]::IsNullOrWhiteSpace([string]$it.Profile)) {
                    $res.Error = 'No AWS profile recorded for this tracked item.'
                } elseif ($kind -eq 'ENGINE_UPGRADE' -or $kind -eq 'READ_REPLICA_CREATE') {
                    $ra = @('--profile', [string]$it.Profile, '--output', 'json', '--no-cli-pager')
                    if ($it.Region) { $ra += @('--region', [string]$it.Region) }
                    $tgtVer = ([string]$it.TargetVersion).Trim()
                    $srcId = [string]$it.SourceDB
                    $resType = if ($it.PSObject.Properties['ResourceType'] -and [string]$it.ResourceType -eq 'cluster') { 'cluster' } else { 'instance' }
                    $errStatusRx = '^(?i)(failed|incompatible-parameters|incompatible-option-group|incompatible-network|restore-error|storage-full|inaccessible-encryption-credentials|inaccessible-encryption-credentials-recoverable)$'

                    if ($resType -eq 'cluster') {
                        $raw = & aws rds describe-db-clusters --db-cluster-identifier $srcId @ra 2>&1
                        $code = $LASTEXITCODE
                        $out = New-Object System.Collections.Generic.List[string]
                        $err = New-Object System.Collections.Generic.List[string]
                        foreach ($l in @($raw)) {
                            if ($null -eq $l) { continue }
                            if ($l -is [System.Management.Automation.ErrorRecord]) { $err.Add("$l") } else { $out.Add([string]$l) }
                        }
                        if ($code -ne 0) {
                            $txt = ((@($err) + @($out)) -join ' ').Trim()
                            if ($txt -match 'DBClusterNotFound') { $res.NotFound = $true }
                            else {
                                if (-not $txt) { $txt = "AWS CLI exited with code $code" }
                                if ($txt.Length -gt 400) { $txt = $txt.Substring(0, 400) }
                                $res.Error = $txt
                            }
                        } else {
                            $data = ConvertFrom-Json -InputObject ((@($out)) -join "`n")
                            if ($null -eq $data -or -not $data.PSObject.Properties['DBClusters']) {
                                $res.Error = 'Unexpected response from describe-db-clusters.'
                            } else {
                                $cls = @($data.DBClusters | Where-Object { $null -ne $_ })
                                if ($cls.Count -eq 0) {
                                    $res.NotFound = $true
                                } else {
                                    $cl = $cls[0]
                                    if ([string]$cl.DBClusterArn -match '^arn:[^:]+:rds:([^:]+):') { $res.Region = $Matches[1] }
                                    $curVer = ([string]$cl.EngineVersion).Trim()
                                    $st = ([string]$cl.Status).Trim()
                                    $pendVer = ''
                                    if ($cl.PSObject.Properties['PendingModifiedValues'] -and $cl.PendingModifiedValues -and $cl.PendingModifiedValues.PSObject.Properties['EngineVersion'] -and $cl.PendingModifiedValues.EngineVersion) {
                                        $pendVer = ([string]$cl.PendingModifiedValues.EngineVersion).Trim()
                                    }
                                    $res.CurrentVersion = $curVer
                                    $res.HasPendingUpgrade = ($pendVer -ne '')
                                    if (-not $st) {
                                        $res.Error = 'DB cluster has no status in the response.'
                                    } elseif ($st -match $errStatusRx) {
                                        $res.Status = 'FAILED'
                                        $res.Detail = "DB cluster status is '$st' (version: $curVer)"
                                    } elseif ($curVer -eq $tgtVer -and $st -eq 'available') {
                                        $o2 = & aws rds describe-db-instances --filters "Name=db-cluster-id,Values=$srcId" @ra 2>&1
                                        if ($LASTEXITCODE -ne 0) {
                                            $why = (@($o2) | ForEach-Object { "$_" }) -join ' '
                                            if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
                                            $res.Error = "Cluster is available on $tgtVer, but member check failed: $why"
                                        } else {
                                            $mData = ConvertFrom-Json -InputObject ((@($o2) | ForEach-Object { "$_" }) -join "`n")
                                            $mStates = @($mData.DBInstances | Where-Object { $null -ne $_ } | ForEach-Object { "$($_.DBInstanceIdentifier): $($_.DBInstanceStatus)" })
                                            $notReady = @($mStates | Where-Object { $_ -notmatch ': available$' })
                                            if ($notReady.Count -gt 0) {
                                                $res.Status = 'UPGRADING'
                                                $res.Detail = ($notReady -join '; ')
                                            } else {
                                                $res.Status = 'UPGRADE_COMPLETED'
                                            }
                                        }
                                    } elseif ($st -eq 'available' -and $curVer -ne $tgtVer -and -not $pendVer) {
                                        $res.Status = 'AVAILABLE_OLD_VERSION'
                                        $res.Detail = "cluster returned to 'available' on version $curVer (expected $tgtVer)"
                                    } elseif ($st -eq 'available' -and $pendVer) {
                                        $res.Status = 'PENDING_UPGRADE'
                                        $res.Detail = "pending version: $pendVer"
                                    } else {
                                        $res.Status = $st.ToUpperInvariant()
                                        if ($curVer -eq $tgtVer) { $res.Detail = "cluster upgraded to $curVer, waiting for 'available' (currently: $st)" }
                                    }
                                }
                            }
                        }
                    } else {
                        $raw = & aws rds describe-db-instances --db-instance-identifier $srcId @ra 2>&1
                        $code = $LASTEXITCODE
                        $out = New-Object System.Collections.Generic.List[string]
                        $err = New-Object System.Collections.Generic.List[string]
                        foreach ($l in @($raw)) {
                            if ($null -eq $l) { continue }
                            if ($l -is [System.Management.Automation.ErrorRecord]) { $err.Add("$l") } else { $out.Add([string]$l) }
                        }
                        if ($code -ne 0) {
                            $txt = ((@($err) + @($out)) -join ' ').Trim()
                            if ($txt -match 'DBInstanceNotFound') { $res.NotFound = $true }
                            else {
                                if (-not $txt) { $txt = "AWS CLI exited with code $code" }
                                if ($txt.Length -gt 400) { $txt = $txt.Substring(0, 400) }
                                $res.Error = $txt
                            }
                        } else {
                            $data = ConvertFrom-Json -InputObject ((@($out)) -join "`n")
                            if ($null -eq $data -or -not $data.PSObject.Properties['DBInstances']) {
                                $res.Error = 'Unexpected response from describe-db-instances.'
                            } else {
                                $insts = @($data.DBInstances | Where-Object { $null -ne $_ })
                                if ($insts.Count -eq 0) {
                                    $res.NotFound = $true
                                } else {
                                    $inst = $insts[0]
                                    if ([string]$inst.DBInstanceArn -match '^arn:[^:]+:rds:([^:]+):') { $res.Region = $Matches[1] }
                                    $curVer = ([string]$inst.EngineVersion).Trim()
                                    $st = ([string]$inst.DBInstanceStatus).Trim()
                                    $pendVer = ''
                                    if ($inst.PSObject.Properties['PendingModifiedValues'] -and $inst.PendingModifiedValues -and $inst.PendingModifiedValues.PSObject.Properties['EngineVersion'] -and $inst.PendingModifiedValues.EngineVersion) {
                                        $pendVer = ([string]$inst.PendingModifiedValues.EngineVersion).Trim()
                                    }
                                    $res.CurrentVersion = $curVer
                                    $res.HasPendingUpgrade = ($pendVer -ne '')
                                    if (-not $st) {
                                        $res.Error = 'DB instance has no status in the response.'
                                    } elseif ($st -match $errStatusRx) {
                                        $res.Status = 'FAILED'
                                        $res.Detail = "DB instance status is '$st' (version: $curVer)"
                                    } elseif ($kind -eq 'READ_REPLICA_CREATE') {
                                        if ($st -eq 'available') { $res.Status = 'REPLICA_READY' }
                                        else { $res.Status = $st.ToUpperInvariant() }
                                    } elseif ($curVer -eq $tgtVer -and $st -eq 'available') {
                                        $res.Status = 'UPGRADE_COMPLETED'
                                    } elseif ($st -eq 'available' -and $curVer -ne $tgtVer -and -not $pendVer) {
                                        $res.Status = 'AVAILABLE_OLD_VERSION'
                                        $res.Detail = "returned to 'available' on version $curVer (expected $tgtVer)"
                                    } elseif ($st -eq 'available' -and $pendVer) {
                                        $res.Status = 'PENDING_UPGRADE'
                                        $res.Detail = "pending version: $pendVer"
                                    } else {
                                        $res.Status = $st.ToUpperInvariant()
                                        if ($curVer -eq $tgtVer) { $res.Detail = "upgraded to $curVer, waiting for 'available' (currently: $st)" }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    $a = @('rds', 'describe-blue-green-deployments', '--blue-green-deployment-identifier', [string]$it.BgId,
                           '--profile', [string]$it.Profile, '--output', 'json', '--no-cli-pager')
                    if ($it.Region) { $a += @('--region', [string]$it.Region) }
                    $raw = & aws @a 2>&1
                    $code = $LASTEXITCODE
                    $out = New-Object System.Collections.Generic.List[string]
                    $err = New-Object System.Collections.Generic.List[string]
                    foreach ($l in @($raw)) {
                        if ($null -eq $l) { continue }
                        if ($l -is [System.Management.Automation.ErrorRecord]) { $err.Add("$l") } else { $out.Add([string]$l) }
                    }
                    if ($code -ne 0) {
                        $txt = ((@($err) + @($out)) -join ' ').Trim()
                        if ($txt -match 'BlueGreenDeploymentNotFound') {
                            $res.NotFound = $true
                        } else {
                            if (-not $txt) { $txt = "AWS CLI exited with code $code" }
                            if ($txt.Length -gt 400) { $txt = $txt.Substring(0, 400) }
                            $res.Error = $txt
                        }
                    } else {
                        $data = ConvertFrom-Json -InputObject ((@($out)) -join "`n")
                        if ($null -eq $data -or -not $data.PSObject.Properties['BlueGreenDeployments']) {
                            $res.Error = 'Unexpected response from describe-blue-green-deployments.'
                        } else {
                            $bgs = @($data.BlueGreenDeployments | Where-Object { $null -ne $_ })
                            if ($bgs.Count -eq 0) {
                                $res.NotFound = $true
                            } else {
                                $bg = @($bgs | Where-Object { [string]$_.BlueGreenDeploymentIdentifier -eq [string]$it.BgId })
                                if ($bg.Count -gt 0) { $bg = $bg[0] } else { $bg = $bgs[0] }
                                if ([string]$bg.Source -match '^arn:[^:]+:rds:([^:]+):') { $res.Region = $Matches[1] }
                                if ([string]::IsNullOrWhiteSpace([string]$bg.Status)) { $res.Error = 'Deployment has no status in the response.' }
                                else { $res.Status = [string]$bg.Status }
                                # The deployment says AVAILABLE as soon as the green resources are CREATED; the green instance can still be
                                # in 'storage-initialization' etc. Only report AVAILABLE when every green instance is 'available' too.
                                # Any doubt (check failed, no target, nothing found) keeps the deployment pending - never a false "ready".
                                if ($res.Status -eq 'AVAILABLE') {
                                    $tgt = [string]$bg.Target
                                    $ra = @('--profile', [string]$it.Profile, '--output', 'json', '--no-cli-pager')
                                    $reg = if ($it.Region) { [string]$it.Region } else { $res.Region }
                                    if ($reg) { $ra += @('--region', $reg) }
                                    $states = $null
                                    $why = $null
                                    try {
                                        if ($tgt -match '^arn:[^:]+:rds:[^:]+:\d+:db:(?<id>.+)$') {
                                            $o = & aws rds describe-db-instances --db-instance-identifier $Matches['id'] @ra 2>&1
                                            if ($LASTEXITCODE -eq 0) { $states = @((ConvertFrom-Json -InputObject ((@($o) | ForEach-Object { "$_" }) -join "`n")).DBInstances | ForEach-Object { "$($_.DBInstanceIdentifier): $($_.DBInstanceStatus)" }) }
                                            else { $why = (@($o) | ForEach-Object { "$_" }) -join ' ' }
                                        } elseif ($tgt -match '^arn:[^:]+:rds:[^:]+:\d+:cluster:(?<id>.+)$') {
                                            $o = & aws rds describe-db-clusters --db-cluster-identifier $Matches['id'] @ra 2>&1
                                            if ($LASTEXITCODE -eq 0) {
                                                $states = @((ConvertFrom-Json -InputObject ((@($o) | ForEach-Object { "$_" }) -join "`n")).DBClusters | ForEach-Object { "$($_.DBClusterIdentifier): $($_.Status)" })
                                                $o2 = & aws rds describe-db-instances --filters "Name=db-cluster-id,Values=$($Matches['id'])" @ra 2>&1
                                                if ($LASTEXITCODE -eq 0) { $states += @((ConvertFrom-Json -InputObject ((@($o2) | ForEach-Object { "$_" }) -join "`n")).DBInstances | ForEach-Object { "$($_.DBInstanceIdentifier): $($_.DBInstanceStatus)" }) }
                                                else { $why = (@($o2) | ForEach-Object { "$_" }) -join ' '; $states = $null }
                                            } else { $why = (@($o) | ForEach-Object { "$_" }) -join ' ' }
                                        } else { $why = "unknown green target '$tgt'" }
                                    } catch { $why = "$_" }
                                    if ($why -or -not $states -or @($states).Count -eq 0) {
                                        if (-not $why) { $why = 'no green instance returned' }
                                        if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
                                        $res.Status = $null
                                        $res.Error = "AVAILABLE, but the green readiness check failed: $why"
                                    } elseif (@($states | Where-Object { $_ -notmatch ': available$' }).Count -gt 0) {
                                        $res.Status = 'PROVISIONING'   # still pending: not a success status, not an error status
                                        $res.Detail = (@($states | Where-Object { $_ -notmatch ': available$' }) -join '; ')
                                    }
                                }
                            }
                        }
                    }
                }
            } catch {
                $res.Error = "$_"
            }
            [PSCustomObject]$res
        }
    }
}

function Get-BGTrackerQueryItems {
    # Pending (not yet notified) tracked deployments as job input: BgId, Profile, Region, Ambiguous.
    $r = Read-BGTrackerFile
    $q = @()
    foreach ($it in @($r.Items)) {
        if ($null -eq $it -or [string]::IsNullOrWhiteSpace([string]$it.BgId)) { continue }
        if (ConvertTo-BGTrackerBool $it.Notified) { continue }
        $prof = [string]$it.Profile
        $region = $null
        if ($it.PSObject.Properties['Region']) { $region = [string]$it.Region }
        # Older entries have no region (and maybe no profile): a "not found" may then just mean
        # "looked in the wrong region/account" and must not mark the deployment as deleted.
        $ambiguous = [string]::IsNullOrWhiteSpace($prof) -or ([string]::IsNullOrWhiteSpace($region) -and [bool]$global:AWSRegion)
        if ([string]::IsNullOrWhiteSpace($prof)) { $prof = [string]$global:AWSProfile }
        $kind = if ($it.PSObject.Properties['Kind'] -and $it.Kind) { [string]$it.Kind } else { 'BG' }
        $resType = if ($it.PSObject.Properties['ResourceType'] -and $it.ResourceType) { [string]$it.ResourceType } else { 'instance' }
        $q += [PSCustomObject]@{
            BgId          = [string]$it.BgId
            Kind          = $kind
            ResourceType  = $resType
            SourceDB      = [string]$it.SourceDB
            TargetVersion = [string]$it.TargetVersion
            Profile       = $prof
            Region        = $region
            Ambiguous     = $ambiguous
        }
    }
    return $q
}

function Start-BGWatcherCheckJob {
    # Starts ONE background status check of all pending tracked deployments. Returns the job or $null.
    $q = @(Get-BGTrackerQueryItems)
    if ($q.Count -eq 0) { return $null }
    $json = ConvertTo-Json -InputObject $q -Depth 3 -Compress
    $job = Start-BackgroundJob -ScriptBlock (Get-BGWatcherJobScript) -ArgumentList @($json)
    $script:BGWatcherJob = $job
    $script:BGWatcherJobStarted = Get-Date
    return $job
}

