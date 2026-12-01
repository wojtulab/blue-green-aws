# --- CONFIGURATION ---
# Paths are set by the entry script (rds_bg_manager*.ps1); fallbacks only for direct dot-sourcing of this part.
if (-not $script:ScriptFilePath) { $script:ScriptFilePath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path } }
if (-not $script:RootPath) { $script:RootPath = if ($script:ScriptFilePath) { Split-Path -Parent $script:ScriptFilePath } else { (Get-Location).ProviderPath } }
# Read access for the other parts: the entry-script folder and the running version (owners: this part and 00-Header.ps1).
function global:Get-RdsRootPath { return $script:RootPath }
function global:Get-RdsToolVersion { return $script:ToolVersion }
# SEC2-9: the config is DATA (.psd1, read by Import-PowerShellDataFile, which refuses code). The former
# rds_bg_manager.config.ps1 is still read, through the same data-only parser, so an existing file keeps working.
$ConfigPath = Join-Path $script:RootPath "rds_bg_manager.config.psd1"
if (-not (Test-Path -LiteralPath $ConfigPath)) { $ConfigPath = Join-Path $script:RootPath "rds_bg_manager.config.ps1" }
$Global:Config = @{
    WindowTitle        = "AWS RDS Blue/Green Manager"
    # Version check only - the tool never downloads or replaces itself.
    # UpdateUrl must be the RAW url of the release repo's src/00-Header.ps1 (it carries '# VERSION:').
    UpdateUrl          = "https://raw.githubusercontent.com/wojtulab/blue-green-aws/refs/heads/main/src/00-Header.ps1"
    # Page opened in the browser when a newer version is published, so the user downloads it by hand.
    RepoUrl            = "https://github.com/wojtulab/blue-green-aws"
    LogFileFormat      = "rds_manager_{0:yyyyMMdd}.log"
    LogRetentionDays   = 30        # 0 = keep daily logs forever
    AuditRetentionDays = 365       # 0 = keep audit logs (logs/audit_*.jsonl) forever
    SsoAutomation      = $false    # $true = hands-free SSO login (KeePassHttp + Chrome/Edge), asks nothing; $false = manual login in the browser
    SsoAllowedHosts    = @()       # extra exact hosts (https only) where SSO automation may type credentials, e.g. 'login.example.com'; '*.example.com' also covers subdomains
    SsoBrowser         = 'Chrome'  # browser driven by SSO automation: 'Chrome' or 'Edge'
    SsoKeePassHints    = @()       # extra KeePass lookup keys tried when a profile name contains one of them, e.g. @('acme') tries 'aws://acme'
                                   # Customer/tenant names: set ONLY in rds_bg_manager.settings.json (gitignored).
                                   # Deliberately NOT a valid key of rds_bg_manager.config.psd1 - that file is committed.
    MinorSheetClient   = ''        # SSO session (client) for which the minor upgrade sheet is available; set in Settings
    PatchingClient     = ''        # SSO session (client) for which BG patching analysis is available; set in Settings, empty = report locked
    WindowMode         = 'Maximized' # console window at start: 'Maximized' or 'Normal'
    ProtectionWindowHours = 24     # W-4: hours after a switchover in which deleting the old Blue needs its name typed
}

if (Test-Path -LiteralPath $ConfigPath) {
    # SEC2-9: data only. Import-PowerShellDataFile refuses commands and assignments, so a config file cannot run code.
    $validKeys = @('WindowTitle', 'UpdateUrl', 'RepoUrl', 'LogFileFormat', 'LogRetentionDays', 'AuditRetentionDays',
                   'SsoAutomation', 'SsoAllowedHosts', 'SsoBrowser', 'SsoPasskey', 'WindowMode', 'ProtectionWindowHours')
    try {
        $LoadedConfig = Import-PowerShellDataFile -LiteralPath $ConfigPath
        foreach ($key in @($LoadedConfig.Keys)) {
            # SsoKeePassHints holds customer names and this config file is committed - it is settings-file only.
            if ($key -eq 'SsoKeePassHints') {
                Write-Host "Config Warning: 'SsoKeePassHints' is ignored here - put it in rds_bg_manager.settings.json (not committed)." -ForegroundColor Yellow
                continue
            }
            if ($key -notin $validKeys) {
                Write-Host "Config Warning: unknown key '$key' is ignored (valid: $($validKeys -join ', '))" -ForegroundColor Yellow
                continue
            }
            $Global:Config[$key] = $LoadedConfig[$key]
        }
    } catch {
        Write-Host "Config Error: Failed to load '$ConfigPath' (only a plain @{ Key = Value } hashtable is allowed)" -ForegroundColor Red
        Write-Host "  Details: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "  The script will continue with default settings." -ForegroundColor Yellow
        Start-Sleep -Seconds 3
    }
}

# --- USER SETTINGS: changed in the Settings menu, kept between runs, override rds_bg_manager.config.psd1 ---
$script:SettingsPath = Join-Path $script:RootPath "rds_bg_manager.settings.json"
function Import-UserSettings {
    param([string]$Path = $script:SettingsPath)
    if (Test-Path $Path) {
        try {
            $s = Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in 'SsoAutomation', 'SsoBrowser', 'SsoPasskey', 'WindowMode', 'MaxPatchPerDay') {
                if ($null -ne $s.$k) { $Global:Config[$k] = $s.$k }
            }
            # Array key: @() also normalizes a single value, which ConvertTo-Json in 5.1 can write as a bare string
            if ($null -ne $s.SsoKeePassHints) { $Global:Config.SsoKeePassHints = @($s.SsoKeePassHints) }
            # PatchingClient: name of the one SSO session (client) that BG patching analysis is meant for
            if ($null -ne $s.PatchingClient) { $Global:Config.PatchingClient = "$($s.PatchingClient)".Trim() }
            if ($null -ne $s.MinorSheetClient) { $Global:Config.MinorSheetClient = "$($s.MinorSheetClient)".Trim() }
            # SnagviewMap: { "<instance id>": "<Snagview name>" } for the Patching analysis report (customer data, settings file only)
            if ($null -ne $s.SnagviewMap) {
                $m = @{}
                foreach ($p in $s.SnagviewMap.PSObject.Properties) { if ("$($p.Value)".Trim()) { $m[$p.Name] = "$($p.Value)".Trim() } }
                $Global:Config.SnagviewMap = $m
            }
            # PatchingEnvPatterns: { "PROD": "<regex>", "NONPROD": "<regex>" } - environment by instance name (customer naming)
            if ($null -ne $s.PatchingEnvPatterns) {
                $e = [ordered]@{}
                foreach ($p in $s.PatchingEnvPatterns.PSObject.Properties) {
                    try { [void][regex]::new("$($p.Value)"); if ("$($p.Value)".Trim()) { $e[$p.Name] = "$($p.Value)" } }
                    catch { Write-Host "Settings Warning: PatchingEnvPatterns.$($p.Name) is not a valid regex - ignored." -ForegroundColor Yellow }
                }
                $Global:Config.PatchingEnvPatterns = $e
            }
        } catch {
            Write-Host "Settings Warning: cannot read '$Path' ($($_.Exception.Message)) - defaults used." -ForegroundColor Yellow
        }
    }
    # Anything unexpected (hand-edited file) falls back to the safe default
    $Global:Config.SsoAutomation = ($Global:Config.SsoAutomation -eq $true)
    if ($Global:Config.SsoBrowser -notin 'Chrome', 'Edge') { $Global:Config.SsoBrowser = 'Chrome' }
    if ($Global:Config.WindowMode -notin 'Maximized', 'Normal') { $Global:Config.WindowMode = 'Maximized' }
    if ($Global:Config.PatchingClient -isnot [string]) { $Global:Config.PatchingClient = '' }
    if ($Global:Config.MinorSheetClient -isnot [string]) { $Global:Config.MinorSheetClient = '' }
    if ($Global:Config.SnagviewMap -isnot [hashtable]) { $Global:Config.SnagviewMap = @{} }
    if ($Global:Config.PatchingEnvPatterns -isnot [System.Collections.IDictionary]) { $Global:Config.PatchingEnvPatterns = [ordered]@{} }
    # A hint becomes part of a KeePass search URL ("aws://<hint>") and is substring-matched against profile names,
    # so only plain name characters are accepted and a hint shorter than 3 characters is dropped (it would match anything).
    $Global:Config.SsoKeePassHints = @(@($Global:Config.SsoKeePassHints) |
        Where-Object { $_ -is [string] -and -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_.Length -ge 3 -and $_ -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' })
}
function Save-UserSettings {
    param([string]$Path = $script:SettingsPath)
    try {
        # SsoKeePassHints, SnagviewMap and PatchingEnvPatterns are written back as well - without them, saving any setting would drop what the user keeps here.
        [ordered]@{
            SsoAutomation   = [bool]$Global:Config.SsoAutomation
            SsoBrowser      = "$($Global:Config.SsoBrowser)"; SsoPasskey = "$($Global:Config.SsoPasskey)"   # SsoPasskey is checked when used (Get-SsoPasskeyChoice)
            WindowMode      = "$($Global:Config.WindowMode)"
            SsoKeePassHints = [string[]]@($Global:Config.SsoKeePassHints)
            PatchingClient  = "$($Global:Config.PatchingClient)"
            MinorSheetClient = "$($Global:Config.MinorSheetClient)"
            MaxPatchPerDay  = $Global:Config.MaxPatchPerDay   # checked when used (Get-MinorSheetMaxPerDay, default 3)
            SnagviewMap     = $Global:Config.SnagviewMap
            PatchingEnvPatterns = $Global:Config.PatchingEnvPatterns
        } | ConvertTo-Json | Set-Content -Path $Path -Encoding UTF8 -ErrorAction Stop
        return $true
    } catch {
        Write-Host "Settings Warning: cannot save '$Path' ($($_.Exception.Message)) - the change lasts only for this session." -ForegroundColor Yellow
        Start-Sleep -Seconds 3
        return $false
    }
}
Import-UserSettings

try { $Host.UI.RawUI.WindowTitle = $Global:Config.WindowTitle } catch { Write-RdsIgnored $_ }
$ErrorActionPreference = "Stop"

# Platform flag that also works on Windows PowerShell 5.1 (where $IsWindows does not exist)
$global:IsWindowsOS = ($PSVersionTable.PSVersion.Major -lt 6) -or [bool]$IsWindows

function Invoke-ConsoleWindowMode {
    # Config.WindowMode: 'Maximized' maximizes the console window, 'Normal' restores it (only when -Restore: at start nothing is touched).
    param([string]$Mode = $Global:Config.WindowMode, [switch]$Restore)
    if (-not $global:IsWindowsOS) { return }
    if ($Mode -ne 'Maximized' -and -not $Restore) { return }
    try {
        if (-not ('RdsBg.Win32Window' -as [type])) {
            Add-Type -Namespace RdsBg -Name Win32Window -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
'@
        }
        $h = [RdsBg.Win32Window]::GetConsoleWindow()
        if ($h -eq [IntPtr]::Zero) { return }
        # Windows Terminal: the console window is a hidden stub owned by the real window. Showing the stub itself
        # puts an invisible window over the terminal (title bar buttons stop reacting) - always go to the root owner.
        $root = [RdsBg.Win32Window]::GetAncestor($h, 3)   # 3 = GA_ROOTOWNER (classic console: the window itself)
        if ($root -ne [IntPtr]::Zero) { $h = $root }
        # Asked the way the title bar button does it, so the terminal resizes itself: WM_SYSCOMMAND + SC_MAXIMIZE / SC_RESTORE
        $cmd = if ($Mode -eq 'Maximized') { 0xF030 } else { 0xF120 }
        [void][RdsBg.Win32Window]::PostMessage($h, 0x0112, [IntPtr]$cmd, [IntPtr]::Zero)
    } catch { Write-RdsIgnored $_ }
}
Invoke-ConsoleWindowMode

# --- SESSION STATE (cleared by Reset-SessionState whenever the profile or region changes) ---
$global:AWSProfile = $null
$global:AWSAccountId = $null
$global:AWSRegion = $null            # $null = the profile's own default region
$global:SelectedInstance = $null
$global:SelectedEC2 = $null
$global:DryRun = $false              # when $true, mutating AWS calls are only printed + audited
# Region variables inherited from the user's environment - restored when a region override is cleared
$global:OriginalRegionEnv = @{ AWS_REGION = $env:AWS_REGION; AWS_DEFAULT_REGION = $env:AWS_DEFAULT_REGION }

# --- LOGGING LOCATIONS ---
# LogFileFormat may be a bare file name (-> <script dir>\logs) or an absolute path.
$global:LogFile = $Global:Config.LogFileFormat -f (Get-Date)
if (-not [System.IO.Path]::IsPathRooted($global:LogFile)) {
    $logDir = Join-Path $script:RootPath "logs"
    $global:LogFile = Join-Path $logDir $global:LogFile
} else {
    $logDir = Split-Path -Path $global:LogFile -Parent
}
try { if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null } } catch { Write-RdsIgnored $_ }
$global:LogDir = $logDir
$global:NotificationConfigPath = Join-Path $script:RootPath "rds_bg_notifications.json"
$global:TrackedDeploymentsPath = Join-Path $logDir "tracked_deployments.json"
$global:EnableBGWatcher = $true
$global:LastBGWatcherCheck = Get-Date
$global:UpdateUrl = $Global:Config.UpdateUrl
if ($global:UpdateUrl -and $global:UpdateUrl -notmatch '^https://') {
    Write-Host "Config Warning: UpdateUrl must be an https:// URL. The version check is disabled." -ForegroundColor Yellow
    $global:UpdateUrl = $null
}
# Only an https:// page may be opened in the browser, and only from the config file - never a URL
# that came from the network.
$global:RepoUrl = $Global:Config.RepoUrl
if ($global:RepoUrl -and $global:RepoUrl -notmatch '^https://') {
    Write-Host "Config Warning: RepoUrl must be an https:// URL. The 'open the repository' step is disabled." -ForegroundColor Yellow
    $global:RepoUrl = $null
}
# --- ANSI CONSTANTS & HELPERS ---
$global:ESC = [char]27
$global:ANSI = @{
    Reset      = "$($global:ESC)[0m"
    Black      = "$($global:ESC)[30m"
    Red        = "$($global:ESC)[31m"
    Green      = "$($global:ESC)[32m"
    Yellow     = "$($global:ESC)[93m" # Bright Yellow
    Blue       = "$($global:ESC)[34m"
    Magenta    = "$($global:ESC)[35m"
    Cyan       = "$($global:ESC)[36m"
    White      = "$($global:ESC)[37m"
    Gray       = "$($global:ESC)[90m"
    DarkGray   = "$($global:ESC)[90m"
    DarkYellow = "$($global:ESC)[33m" # Standard Dim Yellow/Orange
}

function global:Get-AnsiColor {
    param([string]$ColorName)
    if ($global:ANSI.ContainsKey($ColorName)) { return $global:ANSI[$ColorName] }
    return $global:ANSI.White
}

function global:Get-AnsiString {
    param(
        [string]$Text,
        [string]$Color = "White"
    )
    $c = Get-AnsiColor $Color
    return "$c$Text$($global:ANSI.Reset)"
}

function global:Strip-Ansi {
    param([string]$Text)
    return $Text -replace "\e\[[0-9;]*m", ""
}

function global:Pad-Line {
    param(
        [string]$Line,
        [int]$Width = 0
    )
    if ($Width -eq 0) {
        try { $Width = $Host.UI.RawUI.WindowSize.Width } catch { $Width = 120 }
    }

    $clean = Strip-Ansi $Line
    $len = $clean.Length

    if ($len -lt $Width) {
        return $Line + (" " * ($Width - $len))
    }
    if ($len -gt $Width -and $Width -gt 0) {
        # Too long: cut the visible text to the window width, keep the colour sequences (no line wrap = no frame scroll)
        $out = [System.Text.StringBuilder]::new()
        $vis = 0
        foreach ($part in [regex]::Split($Line, "(\e\[[0-9;]*m)")) {
            if ($part -match "^\e\[") { [void]$out.Append($part); continue }
            $room = $Width - $vis
            if ($room -le 0) { continue }
            if ($part.Length -gt $room) { $part = $part.Substring(0, $room) }
            [void]$out.Append($part)
            $vis += $part.Length
        }
        return $out.ToString()
    }
    return $Line
}
# --- AWS CLI DEFAULTS (process-wide, inherited by background jobs and parallel runspaces) ---
# The CLI's own retry layer handles transient throttling/network errors before our wrapper sees them.
if (-not $env:AWS_RETRY_MODE)   { $env:AWS_RETRY_MODE = 'adaptive' }
if (-not $env:AWS_MAX_ATTEMPTS) { $env:AWS_MAX_ATTEMPTS = '6' }
# PS-12: tags and names with Polish characters must reach aws unchanged (the console may default to another code page)
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { Write-RdsIgnored $_ }
try { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { Write-RdsIgnored $_ }

function global:Get-LogFilePath {
    <#
    .DESCRIPTION
    Daily log file for "now" (re-evaluated on every write, so a session that runs past midnight
    starts a new file instead of appending to yesterday's).
    #>
    $name = $Global:Config.LogFileFormat -f (Get-Date)
    if ([System.IO.Path]::IsPathRooted($name)) { return $name }
    return Join-Path $global:LogDir $name
}

function global:Write-RdsIgnored {
    <#
    .DESCRIPTION
    A failure the tool chooses to carry on past is written to the daily log (file only), not dropped silently
    (PSAvoidUsingEmptyCatchBlock). Safe in runspaces and thread jobs where Write-Log is not defined.
    #>
    param($ErrorRecord)
    try {
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
            $where = if ($ErrorRecord -and $ErrorRecord.InvocationInfo) { [string]$ErrorRecord.InvocationInfo.MyCommand.Name } else { '' }
            $what = if ($ErrorRecord -and $ErrorRecord.Exception) { [string]$ErrorRecord.Exception.Message } else { '' }
            # each distinct failure is written once per session (a redraw or poll that keeps failing must not flood the log)
            if ($null -eq $global:RdsIgnoredSeen) { $global:RdsIgnoredSeen = @{} }
            $key = $where + '|' + $what
            if (-not $global:RdsIgnoredSeen.ContainsKey($key)) {
                $global:RdsIgnoredSeen[$key] = 1
                Write-Log ("[ignored] " + $where + ": " + $what) -NoConsole
            } else {
                $global:RdsIgnoredSeen[$key] = 1 + [int]$global:RdsIgnoredSeen[$key]
            }
        }
    } catch { $null = $_ }
}

function Write-Log {
    param (
        [string]$Message,
        [ConsoleColor]$ForegroundColor = [ConsoleColor]::Gray,
        [ConsoleColor]$BackgroundColor = [ConsoleColor]::Black,
        [switch]$NoNewline,
        [switch]$NoConsole   # file only - for background/idle code that must not draw over a menu
    )

    # Write to Console
    if ($NoConsole) {
        # nothing on screen
    } elseif ($NoNewline) {
        Write-Host $Message -ForegroundColor $ForegroundColor -BackgroundColor $BackgroundColor -NoNewline
    } else {
        Write-Host $Message -ForegroundColor $ForegroundColor -BackgroundColor $BackgroundColor
    }

    # Write to File (strip colors, add timestamp). UTF-8 so Polish characters survive on PS 5.1.
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $cleanMessage = $Message -replace "\e\[[0-9;]*m", ""
    try {
        $global:LogFile = Get-LogFilePath
        Add-TextLine -Path $global:LogFile -Text "[$timestamp] $cleanMessage`r`n"
    } catch {
        # PS-7 / 1.2: the entry is lost; the count is shown when the tool exits
        $global:LogLinesLost = 1 + [int]$global:LogLinesLost
    }
}

function global:Invoke-LogRetention {
    <#
    .DESCRIPTION
    Deletes daily logs older than LogRetentionDays and audit logs older than AuditRetentionDays
    (0 = keep forever). Only files that match this tool's own naming patterns are touched.
    #>
    try {
        $logDays = [int]$Global:Config.LogRetentionDays
        $auditDays = [int]$Global:Config.AuditRetentionDays
        # SEC2-11: the audit trail keeps at least 90 days, whatever the config says (0 = forever stays 0)
        if ($auditDays -gt 0 -and $auditDays -lt 90) { $auditDays = 90 }
        if (-not (Test-Path $global:LogDir)) { return }
        $prefix = ([string]$Global:Config.LogFileFormat -split '\{0', 2)[0]
        $prefix = Split-Path -Leaf $prefix
        if ($logDays -gt 0 -and $prefix) {
            $cut = (Get-Date).AddDays(-$logDays)
            Get-ChildItem -Path $global:LogDir -Filter "$prefix*" -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $cut } | Remove-Item -Force -ErrorAction SilentlyContinue
        }
        if ($auditDays -gt 0) {
            $cut = (Get-Date).AddDays(-$auditDays)
            Get-ChildItem -Path $global:LogDir -Filter 'audit_*.jsonl' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt $cut } | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    } catch { Write-RdsIgnored $_ }
}

# --- AWS ERROR CLASSIFICATION ---

function global:Get-AwsErrorInfo {
    <#
    .DESCRIPTION
    Classifies AWS CLI error text. Returns @{ Code = <AWS error code or $null>; Kind = <category> }.
    Kind: Throttling | Auth | AccessDenied | NotFound | InvalidState | Validation | Network | Other
    #>
    param([string]$Text)
    $code = $null
    if ($Text -match 'An error occurred \(([^)]+)\)') { $code = $Matches[1] }
    $probe = "$code $Text"
    $kind = 'Other'
    if     ($probe -match '(?i)Throttl|RequestLimitExceeded|TooManyRequests|Rate exceeded|SlowDown|RequestThrottled|PriorRequestNotComplete') { $kind = 'Throttling' }
    elseif ($probe -match '(?i)ExpiredToken|Token has expired|UnauthorizedSSOTokenError|Error loading SSO Token|SSO session associated with this profile|refresh failed|sso.{0,40}(expired|invalid)|InvalidClientTokenId|The security token included in the request is invalid') { $kind = 'Auth' }
    elseif ($probe -match '(?i)AccessDenied|UnauthorizedOperation|not authorized|AuthorizationError') { $kind = 'AccessDenied' }
    elseif ($probe -match '(?i)NotFound|does not exist|NoSuch') { $kind = 'NotFound' }
    elseif ($probe -match '(?i)Invalid[A-Za-z]*State') { $kind = 'InvalidState' }
    elseif ($probe -match '(?i)InvalidParameter|ValidationError|ParamValidation|Unknown options|usage: aws|InvalidParameterCombination|InvalidParameterValue') { $kind = 'Validation' }
    elseif ($probe -match '(?i)Could not connect|Connect timeout|Read timeout|EndpointConnectionError|ConnectionClosedError|SSLError|Connection was closed') { $kind = 'Network' }
    return [PSCustomObject]@{ Code = $code; Kind = $kind }
}

function global:Get-AwsErrorKind {
    <#
    .DESCRIPTION
    Returns the AwsErrorKind attached by Invoke-AWS-WithRetry to an exception / ErrorRecord
    (use in catch blocks: if ((Get-AwsErrorKind $_) -eq 'NotFound') { ... }).
    #>
    param($ErrorObject)
    $ex = if ($ErrorObject -is [System.Management.Automation.ErrorRecord]) { $ErrorObject.Exception } else { $ErrorObject }
    if ($ex -and $ex.Data -and $ex.Data.Contains('AwsErrorKind')) { return [string]$ex.Data['AwsErrorKind'] }
    if ($ex) { return (Get-AwsErrorInfo -Text $ex.Message).Kind }
    return 'Other'
}

function global:Format-AwsCommand {
    param([string[]]$Arguments)
    $parts = foreach ($a in $Arguments) {
        if ($null -eq $a) { continue }
        if ("$a" -match '[\s"''`]' -or "$a" -eq '') { '"' + ("$a" -replace '"', '\"') + '"' } else { "$a" }
    }
    return 'aws ' + ($parts -join ' ')
}

function global:Test-AwsMutatingCall {
    <#
    .DESCRIPTION
    $true when the CLI call changes something (create/delete/modify/start/stop/switchover/apply/add-tags...).
    Read-only verbs (describe/list/get/download/wait/...) and sts/configure/sso/help are never mutating.
    SEC2-14: the CLI form is 'aws <service> <command> [options]'. The command is the token right after the
    service. A call of any other shape (an option first, or no command) counts as mutating: when unsure, refuse.
    #>
    param([string[]]$Arguments)
    $tokens = @($Arguments | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
    if ($tokens.Count -lt 2) { return $false }
    if ($tokens[0] -like '--*') { return $true }
    $service = $tokens[0]
    $verb = $tokens[1]
    if ($verb -like '--*') { return $true }
    if ($service -in @('sts', 'configure', 'sso', 'help')) { return $false }
    return ($verb -notmatch '^(describe|list|get|download|wait|help|filter|lookup|search|batch-get|view|show|test|validate|estimate|preview|generate-db-auth-token)')
}

function global:Test-AuditWritable {
    # CORE-7: $true when the audit file can be appended to (checked without writing a record).
    try {
        $path = Join-Path $global:LogDir ("audit_{0:yyyyMM}.jsonl" -f (Get-Date))
        $fs = New-Object System.IO.FileStream($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        $fs.Dispose()
        return $true
    } catch { return $false }
}

function global:Add-TextLine {
    <#
    .DESCRIPTION
    Appends text to a log file. FileShare.ReadWrite, so two processes (or a watcher and the main
    session) can write at once; a few short retries (PS-7). Throws when every attempt fails.
    #>
    param([string]$Path, [string]$Text)
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)
    $lastError = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
            return
        } catch {
            $lastError = $_
            Start-Sleep -Milliseconds (50 * $attempt)
        }
    }
    throw $lastError
}

function global:Write-AwsCallTelemetry {
    <#
    .DESCRIPTION
    R5: one line per AWS CLI call in logs\aws_calls_yyyyMM.jsonl - service, operation, duration (ms), attempts,
    exit code, error kind. Shows which calls are slow or throttled. Never throws.
    #>
    param([string[]]$Arguments, [string]$AwsProfile, [System.Diagnostics.Stopwatch]$Stopwatch, [int]$Attempts, [int]$ExitCode, [string]$Kind = '')
    try {
        if (-not $global:LogDir) { return }
        $tokens = @($Arguments | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
        $entry = [ordered]@{
            ts       = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
            profile  = $AwsProfile
            service  = $(if ($tokens.Count -gt 0) { $tokens[0] } else { '' })
            op       = $(if ($tokens.Count -gt 1) { $tokens[1] } else { '' })
            ms       = [int]$Stopwatch.ElapsedMilliseconds
            attempts = $Attempts
            exit     = $ExitCode
            kind     = $Kind
        }
        $path = Join-Path $global:LogDir ("aws_calls_{0:yyyyMM}.jsonl" -f (Get-Date))
        Add-TextLine -Path $path -Text (([PSCustomObject]$entry | ConvertTo-Json -Compress) + "`n")
    } catch { Write-RdsIgnored $_ }
}

function global:Get-TextSha256 {
    # sha256 (lower-case hex) of a text as UTF-8 without BOM.
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return -join ($sha.ComputeHash((New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) }
    finally { $sha.Dispose() }
}

function global:Get-AuditChainHead {
    # Hash of the last audit line of this file ('start' for an empty or new file). Cached per file for this session.
    param([string]$Path)
    if ($global:AuditChainHead -and $global:AuditChainHead.Path -eq $Path) { return $global:AuditChainHead.Hash }
    $last = $null
    if (Test-Path -LiteralPath $Path) {
        $lines = @([System.IO.File]::ReadAllLines($Path) | Where-Object { $_.Trim() })
        if ($lines.Count -gt 0) { $last = $lines[-1] }
    }
    $hash = if ($last) { Get-TextSha256 -Text $last } else { 'start' }
    $global:AuditChainHead = @{ Path = $Path; Hash = $hash }
    return $hash
}

function global:Test-AuditChain {
    # SEC2-11: $true when every line's 'prev' is the hash of the line before it (lines written before the chain
    # existed have no 'prev' and are not checked).
    param([string]$Path)
    $prevLine = $null
    foreach ($line in @([System.IO.File]::ReadAllLines($Path) | Where-Object { $_.Trim() })) {
        $e = ConvertFrom-Json -InputObject $line
        if ($null -ne $e.prev) {
            $expected = if ($prevLine) { Get-TextSha256 -Text $prevLine } else { 'start' }
            if ([string]$e.prev -ne $expected) { return $false }
        }
        $prevLine = $line
    }
    return $true
}

function global:New-AuditId {
    # R5/SEC2-12: id shared by the STARTED entry and the final entry of one CLI call.
    return [guid]::NewGuid().ToString('N').Substring(0, 12)
}

function global:Get-AwsCallProfile {
    # Profile a CLI call runs under: the value after --profile, otherwise the session profile.
    param([string[]]$Arguments)
    $a = @($Arguments)
    $i = [array]::IndexOf($a, '--profile')
    if ($i -ge 0 -and $i -lt $a.Count - 1) { return [string]$a[$i + 1] }
    return [string]$global:AWSProfile
}

function global:Get-RdsDeleteArguments {
    <#
    .DESCRIPTION
    W-3 / OPS-4: the one builder for delete-db-instance and delete-db-cluster calls (tools 42 and 46).
    Final snapshot when a name is given, otherwise --skip-final-snapshot. Automated backups are KEPT
    (--no-delete-automated-backups): they stay restorable until their retention period ends. -DropAutomatedBackups
    is the old default of tool 42 ('final' mode, decision OPS-4) and leaves the flag out.
    #>
    param([string]$Kind = 'instance', [Parameter(Mandatory = $true)][string]$Id, [string]$FinalSnapshotId, [switch]$DropAutomatedBackups)
    if ($Kind -eq 'cluster') { $cmd = @('rds', 'delete-db-cluster', '--db-cluster-identifier', $Id) }
    else { $cmd = @('rds', 'delete-db-instance', '--db-instance-identifier', $Id) }
    if ($FinalSnapshotId) { $snap = @('--final-db-snapshot-identifier', $FinalSnapshotId) } else { $snap = @('--skip-final-snapshot') }
    $keep = if ($DropAutomatedBackups) { @() } else { @('--no-delete-automated-backups') }
    return [string[]]($cmd + $snap + $keep)
}

function global:Test-AwsMutationGate {
    <#
    .DESCRIPTION
    The checks every MUTATING call must pass before it starts, whatever runs it: a read-only profile
    (type = ro) is refused; on a PROD profile nothing changes without a writable audit log (CORE-7).
    Invoke-AWS-WithRetry calls it, and so do the parallel fan-outs in the parent session (W-1: the
    runspaces only run raw `aws`, they never skip these checks). Throws when refused. -AllowReadOnlyProfile: no ro refusal (41d registry read only).
    #>
    param([string[]]$Arguments, [switch]$NoAudit, [switch]$AllowReadOnlyProfile)
    $callProfile = Get-AwsCallProfile -Arguments $Arguments
    $cmd = Format-AwsCommand -Arguments $Arguments
    if (-not $AllowReadOnlyProfile -and $callProfile -and (Get-Command Test-ReadOnlyProfile -ErrorAction SilentlyContinue) -and (Test-ReadOnlyProfile -ProfileName $callProfile)) {
        throw (New-AwsCliError -Message "Blocked: profile '$callProfile' is read-only (type = ro): $cmd" -Kind 'Validation' -Code 'ReadOnlyProfile' -ExitCode 255)
    }
    if (-not $NoAudit -and -not (Test-AuditWritable) -and ((Get-ProfileEnvironmentClass -ProfileName $callProfile) -eq 'PROD')) {
        throw (New-AwsCliError -Message "Blocked: the audit log cannot be written (folder '$global:LogDir'), so no change is allowed on the PROD profile '$callProfile': $cmd" -Kind 'Validation' -Code 'AuditUnavailable' -ExitCode 255)
    }
}

function global:Get-AuditUnfinished {
    <#
    .DESCRIPTION
    R5: STARTED entries of this month and the previous one with no final entry under the same id. The previous
    session stopped during those calls, so their outcome is unknown and must be checked in AWS.
    #>
    try {
        $paths = @((Join-Path $global:LogDir ("audit_{0:yyyyMM}.jsonl" -f (Get-Date))), (Join-Path $global:LogDir ("audit_{0:yyyyMM}.jsonl" -f (Get-Date).AddMonths(-1))))
        $started = @{}
        $finished = @{}
        foreach ($path in $paths) {
            if (-not (Test-Path -LiteralPath $path)) { continue }
            foreach ($line in [System.IO.File]::ReadAllLines($path)) {
                if (-not $line.Trim()) { continue }
                try { $e = ConvertFrom-Json -InputObject $line } catch { continue }
                if (-not $e.id) { continue }
                if ($e.result -eq 'STARTED') { $started[[string]$e.id] = $e } else { $finished[[string]$e.id] = $true }
            }
        }
        return @($started.Keys | Where-Object { -not $finished.ContainsKey($_) } | ForEach-Object { $started[$_] })
    } catch { return @() }
}

function global:Invoke-ParallelAws {
    <#
    .DESCRIPTION
    R5/W-1: runs raw `aws` calls concurrently in a runspace pool (works on PowerShell 5.1 too - no
    -Parallel). Jobs are objects with Index and Args (string[]). A worker only runs the CLI and keeps
    stdout and stderr apart; the caller has already passed Test-AwsMutationGate, writes the audit entries
    and retries temporary errors (see Invoke-RdsSnapCreateTasksParallel). Returns Index, Exit, Out, Err. -ProgressText: percent line while running.
    #>
    param([object[]]$Jobs, [int]$ThrottleLimit = 10, [string]$ProgressText = '')
    $list = @($Jobs | Where-Object { $_ })
    if ($list.Count -eq 0) { return @() }
    $worker = @'
param([string[]]$AwsArgs)
$lines = $null; $code = 0
try { $lines = & aws @AwsArgs 2>&1; $code = $LASTEXITCODE } catch { $lines = @("$_"); $code = 255 }
$o = New-Object System.Collections.Generic.List[string]
$e = New-Object System.Collections.Generic.List[string]
foreach ($l in @($lines)) {
    if ($null -eq $l) { continue }
    if ($l -is [System.Management.Automation.ErrorRecord]) { $e.Add("$l") } else { $o.Add([string]$l) }
}
[PSCustomObject]@{ Exit = $code; Out = ($o -join "`n"); Err = ($e -join "`n") }
'@
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, [math]::Max(1, [math]::Min($ThrottleLimit, $list.Count)))
    $pool.Open()
    $running = New-Object System.Collections.Generic.List[object]
    $results = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($j in $list) {
            $ps = [System.Management.Automation.PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($worker).AddParameter('AwsArgs', [string[]]$j.Args)
            $running.Add([PSCustomObject]@{ Index = $j.Index; Ps = $ps; Handle = $ps.BeginInvoke() })
        }
        if ($ProgressText) { $last = -1; $n = $running.Count   # one line redrawn in place: "<text> ( nn%)"
            do { $done = @($running | Where-Object { $_.Handle.IsCompleted }).Count; $pct = [int][math]::Floor(100 * $done / $n); if ($pct -ne $last) { Write-Host ("`r  {0}{1} ({2,3}%)" -f (Format-RdsOverallBar $pct), $ProgressText, $pct) -NoNewline -ForegroundColor DarkGray; $last = $pct }; if ($done -lt $n) { [System.Threading.Thread]::Sleep(150) } } while ($done -lt $n)
            Write-Host '' }
        foreach ($r in $running) {
            $out = @($r.Ps.EndInvoke($r.Handle))
            if ($out.Count -gt 0 -and $out[0]) {
                $results.Add([PSCustomObject]@{ Index = $r.Index; Exit = [int]$out[0].Exit; Out = [string]$out[0].Out; Err = [string]$out[0].Err })
            } else {
                $msg = (@($r.Ps.Streams.Error | ForEach-Object { "$_" }) -join "`n")
                if (-not $msg) { $msg = 'no result from the runspace' }
                $results.Add([PSCustomObject]@{ Index = $r.Index; Exit = 255; Out = ''; Err = $msg })
            }
        }
    } finally {
        foreach ($r in $running) { $r.Ps.Dispose() }
        $pool.Close()
        $pool.Dispose()
    }
    return $results.ToArray()
}

function global:Write-AuditLog {
    <#
    .DESCRIPTION
    Appends one JSON line per mutating operation to logs\audit_yyyyMM.jsonl:
    timestamp, OS user, host, AWS profile/account/region, the exact command, result.
    STARTED is written before the CLI call and its final entry (OK/ERROR) repeats the same id (R5,
    SEC2-12): a STARTED without a final entry means the call was interrupted - see Get-AuditUnfinished.
    #>
    param(
        [string[]]$Arguments,
        [ValidateSet('STARTED', 'OK', 'ERROR', 'DRY-RUN', 'INFO')][string]$Result,
        [string]$Message = '',
        [string]$Id = '',
        [string]$AwsProfile = ''
    )
    try {
        $entry = [ordered]@{
            ts      = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz', [System.Globalization.CultureInfo]::InvariantCulture)
            user    = [Environment]::UserName
            host    = [Environment]::MachineName
            profile = $(if ($AwsProfile) { $AwsProfile } else { $global:AWSProfile })
            account = $global:AWSAccountId
            region  = $(if ($global:AWSRegion) { $global:AWSRegion } else { 'profile-default' })
            command = (Format-AwsCommand -Arguments $Arguments)
            result  = $Result
            id      = $Id
            message = $(if ($Message.Length -gt 600) { $Message.Substring(0, 600) } else { $Message })
        }
        # SEC2-11: 'prev' links every line to the one before it (sha256 of that line), so an edited or removed line breaks the chain
        $path = Join-Path $global:LogDir ("audit_{0:yyyyMM}.jsonl" -f (Get-Date))
        $entry['prev'] = Get-AuditChainHead -Path $path
        $line = ([PSCustomObject]$entry | ConvertTo-Json -Compress -Depth 3)
        Add-TextLine -Path $path -Text ($line + "`n")
        $global:AuditChainHead = @{ Path = $path; Hash = (Get-TextSha256 -Text $line) }
    } catch {
        if (-not $global:AuditWriteWarned) {
            $global:AuditWriteWarned = $true
            Write-Host "[AUDIT] Cannot write the audit log ($($_.Exception.Message)) - operations in this session are NOT audited." -ForegroundColor Red
        }
    }
}

function global:New-AwsCliError {
    param([string]$Message, [string]$Kind, [string]$Code, [int]$ExitCode)
    $ex = New-Object System.Exception($Message)
    $ex.Data['AwsErrorKind'] = $Kind
    $ex.Data['AwsErrorCode'] = $Code
    $ex.Data['ExitCode'] = $ExitCode
    return $ex
}

function Invoke-AWS-WithRetry {
    <#
    .DESCRIPTION
    Runs the AWS CLI and returns its STDOUT lines (stderr is kept separately, so CLI warnings can no
    longer corrupt JSON). Throws on failure - including when all retries are exhausted - with
    Exception.Data['AwsErrorKind'] set (see Get-AwsErrorInfo / Get-AwsErrorKind).

    - Throttling: exponential backoff + jitter, up to -MaxRetries extra attempts, then throws.
    - Expired SSO token: offers 'aws sso login' once, then retries.
    - Mutating calls are written to the audit log; with $global:DryRun they are only printed + audited
      and an empty result is returned (check $global:DryRun before parsing a mutating call's output).
    - A missing --profile value throws instead of silently falling back to the [default] profile.
    #>
    param(
        [string[]]$Arguments,
        [int]$MaxRetries = 3,
        [switch]$NoAudit, [switch]$AllowReadOnlyProfile   # see Test-AwsMutationGate
    )

    $argsList = [System.Collections.Generic.List[string]]::new()
    foreach ($a in $Arguments) { if ($null -ne $a) { $argsList.Add([string]$a) } }
    $pIdx = $argsList.IndexOf('--profile')
    if ($pIdx -ge 0 -and ($pIdx -eq $argsList.Count - 1 -or [string]::IsNullOrWhiteSpace($argsList[$pIdx + 1]) -or $argsList[$pIdx + 1] -like '--*')) {
        throw (New-AwsCliError -Message "No AWS profile selected (refusing to run against the default profile): $(Format-AwsCommand -Arguments $Arguments)" -Kind 'Validation' -Code 'NoProfile' -ExitCode 255)
    }
    if (-not $argsList.Contains('--no-cli-pager')) { $argsList.Add('--no-cli-pager') }
    $finalArgs = $argsList.ToArray()

    $isMutating = Test-AwsMutatingCall -Arguments $finalArgs
    if ($isMutating -and $global:DryRun) {
        Write-Log "[DRY-RUN] $(Format-AwsCommand -Arguments $finalArgs)" -ForegroundColor Magenta
        Add-RdsRunbookStep -Arguments $finalArgs   # R4: the runbook of this dry run
        if (-not $NoAudit) { Write-AuditLog -Arguments $finalArgs -Result 'DRY-RUN' }
        return @()
    }
    # Read-only profile and PROD without audit (CORE-7): the same gate the parallel fan-outs call (W-1).
    if ($isMutating) { Test-AwsMutationGate -Arguments $finalArgs -NoAudit:$NoAudit -AllowReadOnlyProfile:$AllowReadOnlyProfile }

    $callProfile = Get-AwsCallProfile -Arguments $finalArgs
    $callClock = [System.Diagnostics.Stopwatch]::StartNew()
    # R5 / SEC2-12: STARTED goes to the log before the CLI runs; the final entry repeats its id.
    $auditId = New-AuditId
    if ($isMutating -and -not $NoAudit) { Write-AuditLog -Arguments $finalArgs -Result 'STARTED' -Id $auditId -AwsProfile $callProfile }
    if ($null -eq $global:SsoLoginLastTry) { $global:SsoLoginLastTry = @{} }

    $attempt = 0
    $loginTried = $false
    while ($true) {
        $attempt++
        $raw = $null
        $exitCode = 0
        $origEAP = $ErrorActionPreference
        $origMaxAttempts = $env:AWS_MAX_ATTEMPTS
        try {
            $ErrorActionPreference = 'Continue'   # native stderr must not become a terminating error (PS 5.1)
            # PS-15: the CLI must not retry a mutating call itself (a create could run twice); the retry below is ours and explicit
            if ($isMutating) { $env:AWS_MAX_ATTEMPTS = '1' }
            $raw = & aws @finalArgs 2>&1
            $exitCode = $LASTEXITCODE
        } catch {
            $raw = @("$_")
            $exitCode = 255
        } finally {
            $ErrorActionPreference = $origEAP
            $env:AWS_MAX_ATTEMPTS = $origMaxAttempts
        }

        $stdout = [System.Collections.Generic.List[string]]::new()
        $stderr = [System.Collections.Generic.List[string]]::new()
        foreach ($line in @($raw)) {
            if ($null -eq $line) { continue }
            if ($line -is [System.Management.Automation.ErrorRecord]) { $stderr.Add("$line") } else { $stdout.Add([string]$line) }
        }

        if ($exitCode -eq 0) {
            if ($isMutating -and -not $NoAudit) { Write-AuditLog -Arguments $finalArgs -Result 'OK' -Id $auditId -AwsProfile $callProfile }
            Write-AwsCallTelemetry -Arguments $finalArgs -AwsProfile $callProfile -Stopwatch $callClock -Attempts $attempt -ExitCode 0
            return $stdout.ToArray()
        }

        $errText = (@($stderr) + @($stdout) -join "`n").Trim()
        if (-not $errText) { $errText = "AWS CLI exited with code $exitCode" }
        $info = Get-AwsErrorInfo -Text $errText

        # W-11: the login is offered for the profile this call runs under, at most once a minute per profile
        $loginRecent = $global:SsoLoginLastTry.ContainsKey($callProfile) -and (((Get-Date) - [datetime]$global:SsoLoginLastTry[$callProfile]).TotalSeconds -lt 60)
        if ($info.Kind -eq 'Auth' -and -not $loginTried -and -not $loginRecent) {
            $loginTried = $true
            $global:SsoLoginLastTry[$callProfile] = Get-Date
            Write-Log "AWS SSO token has expired or is invalid." -ForegroundColor Yellow
            $resp = if ($Global:Config.SsoAutomation) { 'y' } else { Read-Host "Do you want to run 'aws sso login' and retry? (Y/n)" }
            if ($resp -notmatch '^\s*[nN]') {
                $loginProfile = Resolve-SSOLoginProfile -ProfileName $callProfile
                if ($loginProfile -ne $callProfile) {
                    Write-Log "Logging in via root SSO profile '$loginProfile'..." -ForegroundColor Gray
                }
                if (Invoke-SSOLogin -Profile $loginProfile) {
                    Write-Log "Login completed. Retrying command..." -ForegroundColor Green
                    continue
                }
                Write-Log "Login failed." -ForegroundColor Red
            }
        }

        if ($info.Kind -eq 'Throttling' -and $attempt -le $MaxRetries) {
            $sleepMs = [int]([math]::Min(20, [math]::Pow(2, $attempt)) * 1000) + (Get-Random -Minimum 0 -Maximum 1000)
            Write-Log "AWS throttling detected ($($info.Code)). Retry $attempt/$MaxRetries in $($sleepMs)ms..." -ForegroundColor DarkGray
            Start-Sleep -Milliseconds $sleepMs
            continue
        }

        if ($isMutating -and -not $NoAudit) { Write-AuditLog -Arguments $finalArgs -Result 'ERROR' -Message $errText -Id $auditId -AwsProfile $callProfile }
        $suffix = if ($info.Kind -eq 'Throttling') { " (gave up after $attempt attempts)" } else { "" }
        Write-AwsCallTelemetry -Arguments $finalArgs -AwsProfile $callProfile -Stopwatch $callClock -Attempts $attempt -ExitCode $exitCode -Kind $info.Kind
        throw (New-AwsCliError -Message "$errText$suffix" -Kind $info.Kind -Code $info.Code -ExitCode $exitCode)
    }
}

function global:Invoke-AwsJson {
    <#
    .DESCRIPTION
    Invoke-AWS-WithRetry + JSON parsing. Adds '--output json' when no --output is given.
    Returns the parsed object, or $null for empty output (e.g. dry-run of a mutating call).
    #>
    param([string[]]$Arguments, [int]$MaxRetries = 3)
    $a = @($Arguments)
    if ($a -notcontains '--output') { $a += @('--output', 'json') }
    $out = Invoke-AWS-WithRetry -Arguments $a -MaxRetries $MaxRetries
    $json = (@($out) -join "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($json)) { return $null }
    return ($json | ConvertFrom-Json)
}

function Get-TimeStamp {
    return Get-Date -Format "yyyyMMdd-HHmm"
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
