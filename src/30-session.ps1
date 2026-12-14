function Resolve-SSOLoginProfile {
    param([string]$ProfileName)
    # Cross-account role profiles use source_profile; aws sso login must target
    # the root SSO profile (the one with sso_session or sso_start_url), not the derived role profile.
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return $ProfileName }
    $configData = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    if (-not $configData) { return $ProfileName }
    $visited = @{}
    $current = $ProfileName
    while ($configData.SourceProfiles -and $configData.SourceProfiles.ContainsKey($current)) {
        if ($visited[$current]) { break } # guard against cycles
        $visited[$current] = $true
        $parent = $configData.SourceProfiles[$current]
        if ([string]::IsNullOrWhiteSpace($parent)) { break }
        $current = $parent
    }
    return $current
}

function Get-ProfileSSOSession {
    <#
    .DESCRIPTION
    Returns the SSO session name associated with an AWS profile (from sso_session property
    or through source_profile resolution to the root SSO profile).
    #>
    param([string]$ProfileName)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return $null }
    $configData = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    if (-not $configData) { return $null }

    # 1. Direct or resolved ProfileSessions map
    if ($configData.ProfileSessions -and $configData.ProfileSessions.ContainsKey($ProfileName)) {
        return $configData.ProfileSessions[$ProfileName]
    }
    $root = Resolve-SSOLoginProfile -ProfileName $ProfileName
    if ($root -and $configData.ProfileSessions -and $configData.ProfileSessions.ContainsKey($root)) {
        return $configData.ProfileSessions[$root]
    }
    # 2. Check in Sessions lists
    if ($configData.Sessions) {
        foreach ($s in @($configData.Sessions.Keys)) {
            if ($configData.Sessions[$s] -contains $ProfileName -or ($root -and $configData.Sessions[$s] -contains $root)) {
                return $s
            }
        }
    }
    return $null
}

function Open-AwsWebPortal {
    <#
    .DESCRIPTION
    F3 in the menus: opens the AWS access portal (sso_start_url of the profile's SSO session) in the browser chosen in the
    script options (Config.SsoBrowser, private window) and leaves it open next to the tool. With Config.SsoAutomation ON
    the sign-in is done like for 'aws sso login' (KeePass + DevTools) and the window then stays open. NOTE: while that window
    is open its DevTools port (127.0.0.1, random port, temporary private profile) stays open as well.
    Without automation, or when it cannot start, the same browser is opened on the portal for a manual sign-in.
    #>
    param([string]$ProfileName = $global:AWSProfile)
    try {
        $cfg = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
        $sess = Get-ProfileSSOSession -ProfileName $ProfileName
        $url = $null
        if ($sess -and $cfg.SsoSessions -and $cfg.SsoSessions.ContainsKey($sess)) { $url = [string]$cfg.SsoSessions[$sess].StartUrl }
        $u = $null
        if (-not $url -or -not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -ne 'https' -or -not (Test-AwsOwnedHost -HostName $u.Host.ToLowerInvariant())) {
            Write-Log "F3: no usable sso_start_url for profile '$ProfileName' - portal not opened." -NoConsole
            return $false
        }
        $rootProfile = Resolve-SSOLoginProfile -ProfileName $ProfileName
        if ($Global:Config.SsoAutomation) {
            Write-Host ""
            Write-Log "F3: signing in to the AWS portal ('$ProfileName') with KeePass + browser (ESC stops the automation)..." -ForegroundColor Cyan
            if (Start-SSOAutomation -Url $u.AbsoluteUri -ProfileName $rootProfile -KeepOpen) {
                Write-Log "F3: AWS portal open for '$ProfileName' ($($u.Host))." -NoConsole
                return $true
            }
            Write-Log "F3: automatic sign-in not possible - opening the portal for a manual sign-in." -ForegroundColor Yellow
        }
        # Manual: the same browser as the automation, private window, no debugging port
        $name = if ($Global:Config.SsoBrowser) { [string]$Global:Config.SsoBrowser } else { 'Chrome' }
        $exe = Get-BrowserExecutable -BrowserName $name
        if ($exe) {
            $flag = switch ($name) { 'Edge' { '--inprivate' } 'Firefox' { '--private-window' } default { '--incognito' } }
            Start-Process -FilePath $exe -ArgumentList @($flag, $u.AbsoluteUri)
        } else {
            Start-Process $u.AbsoluteUri
        }
        Write-Log "F3: opened the AWS access portal for '$ProfileName' ($($u.Host)) in $name." -NoConsole
        return $true
    } catch {
        Write-Log "F3: could not open the browser: $($_.Exception.Message)" -NoConsole
        return $false
    }
}

function Invoke-SSOLogin {
    <#
    .DESCRIPTION
    Runs 'aws sso login --no-browser' streaming its output, copies the verification URL to
    the system clipboard immediately and waits for auth. With Config.SsoAutomation ON it logs in
    hands-free (Start-SSOAutomation: KeePassHttp + Chrome/Edge) and asks nothing; OFF (default) it
    asks whether to open the link in the default browser for a manual login.
    #>
    param([Alias('Profile')][string]$ProfileName)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) {
        Write-Log "Cannot run 'aws sso login': no profile selected." -ForegroundColor Red
        return $false
    }

    $rootProfile = Resolve-SSOLoginProfile -ProfileName $ProfileName
    $ssoLoginProfile = if ($rootProfile) { $rootProfile } else { $ProfileName }
    if ($ssoLoginProfile -ne $ProfileName) {
        Write-Log "Profile '$ProfileName' chains to root SSO profile '$ssoLoginProfile' — using '$ssoLoginProfile' for SSO authentication." -ForegroundColor Gray
    }

    $urlOpened = $false
    $code = 1
    $origEAP = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'   # stderr lines must not abort the login on PS 5.1
        & aws sso login --profile $ssoLoginProfile --no-browser 2>&1 | ForEach-Object {
            $text = "$_"
            Write-Host $text
            if (-not $urlOpened -and $text -match "(https://\S+)") {
                $url = $matches[1].TrimEnd('.')
                $expHost = Get-SsoExpectedHost -ProfileName $ssoLoginProfile
                $urlHost = ''
                try { $urlHost = ([Uri]$url).Host.ToLowerInvariant() } catch { Write-RdsIgnored $_ }
                # SEC-2: exact host of the profile's sso_start_url, or an AWS OIDC/device host - not any *.awsapps.com
                if ($url -match '^https://' -and ($urlHost -match '^(oidc|device\.sso|portal\.sso)\.[a-z0-9-]+\.amazonaws\.com$' -or ($expHost -and $urlHost -eq $expHost) -or (-not $expHost -and $urlHost -match '\.awsapps\.com$'))) {
                    # 1. Copy immediately to system clipboard
                    $copied = Set-SafeClipboard -Text $url
                    if ($copied) {
                        Write-Host "  [CLIPBOARD] SSO login URL copied automatically to clipboard!" -ForegroundColor Green
                    }

                    # 2. Config.SsoAutomation ON: log in hands-free, ask nothing. OFF: ask before opening the link.
                    $loginLabel = if ($ssoLoginProfile -ne $ProfileName) { "$ssoLoginProfile (root of '$ProfileName')" } else { $ProfileName }
                    if ($Global:Config.SsoAutomation) {
                        Write-Log "SSO automation: logging in '$loginLabel' with KeePass + browser (ESC stops the automation)..." -ForegroundColor Cyan
                        if (-not (Start-SSOAutomation -Url $url -ProfileName $ProfileName)) {
                            Write-Log "Opening the SSO link in the default browser - log in manually (the link is also in the clipboard)." -ForegroundColor Yellow
                            try { Start-Process $url } catch { Write-Log "Failed to open browser - paste the URL from the clipboard." -ForegroundColor Yellow }
                        }
                    } else {
                        $open = Read-Host "  Open the SSO login link for '$loginLabel' in your default browser? (Y/n)"
                        if ($open -notmatch '^\s*[nN]') {
                            try { Start-Process $url } catch { Write-Log "Failed to open browser - paste the URL from the clipboard." -ForegroundColor Yellow }
                        } else {
                            Write-Log "The link is in the clipboard (Ctrl+V) - paste it into the browser of your choice." -ForegroundColor Yellow
                        }
                        Write-Log "Waiting for authorization..." -ForegroundColor Gray
                    }
                } else {
                    Write-Log "Unexpected SSO URL — not opening browser: $url" -ForegroundColor Red
                }
                $urlOpened = $true
            }
        }
        $code = $LASTEXITCODE
    } catch {
        Write-Log "aws sso login failed: $_" -ForegroundColor Red
        $code = 1
    } finally {
        $ErrorActionPreference = $origEAP
    }
    if ($code -ne 0) {
        Write-Log "aws sso login did not complete (exit code $code)." -ForegroundColor Red
        return $false
    }
    return $true
}

$script:VerifiedProfileSessions = @{}

function ConvertFrom-SsoTimestamp {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    $dto = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) {
        return $dto.UtcDateTime
    }
    return $null
}

function Get-ProfileSsoStartUrl {
    param([string]$ProfileName)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return $null }
    $cfg = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    if (-not $cfg) { return $null }
    $sess = Get-ProfileSSOSession -ProfileName $ProfileName
    if ($sess -and $cfg.SsoSessions -and $cfg.SsoSessions.ContainsKey($sess) -and $cfg.SsoSessions[$sess].StartUrl) {
        return [string]$cfg.SsoSessions[$sess].StartUrl
    }
    $root = Resolve-SSOLoginProfile -ProfileName $ProfileName
    foreach ($p in @($ProfileName, $root)) {
        if ($p -and $cfg.ProfileStartUrls -and $cfg.ProfileStartUrls.ContainsKey($p)) {
            return [string]$cfg.ProfileStartUrls[$p]
        }
    }
    return $null
}

function Get-SsoCacheTokenStatus {
    <#
    .DESCRIPTION
    Inspects AWS CLI v2's local sso/cache/*.json for a cached access token matching StartUrl.
    Returns 'Valid' (expiresAt > now + 2 min), 'Refreshable' (expired accessToken with valid refreshToken),
    'Expired' (token found but expired without refreshToken), 'Missing', or 'Unknown'.
    #>
    param([string]$StartUrl)
    if ([string]::IsNullOrWhiteSpace($StartUrl)) { return 'Unknown' }
    $ssoCacheDir = Join-Path (Join-Path (Get-AWSDirectoryPath) 'sso') 'cache'
    if (-not (Test-Path -LiteralPath $ssoCacheDir)) { return 'Missing' }

    $normTarget = $StartUrl.Trim().TrimEnd('/').ToLowerInvariant()
    $nowUtc = (Get-Date).ToUniversalTime()
    $bestStatus = 'Missing'
    $files = @(Get-ChildItem -LiteralPath $ssoCacheDir -Filter '*.json' -File -Force -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        try {
            $obj = (Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop) | ConvertFrom-Json
            if (-not $obj -or [string]::IsNullOrWhiteSpace([string]$obj.accessToken)) { continue }
            $tokUrl = ([string]$obj.startUrl).Trim().TrimEnd('/').ToLowerInvariant()
            if ($tokUrl -ne $normTarget) { continue }
            $expUtc = ConvertFrom-SsoTimestamp $obj.expiresAt
            if ($expUtc -and $expUtc -gt $nowUtc.AddMinutes(2)) {
                return 'Valid'
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$obj.refreshToken)) {
                $regExp = ConvertFrom-SsoTimestamp $obj.registrationExpiresAt
                if (-not $regExp -or $regExp -gt $nowUtc.AddMinutes(1)) {
                    $bestStatus = 'Refreshable'
                    continue
                }
            }
            if ($bestStatus -eq 'Missing') { $bestStatus = 'Expired' }
        } catch { Write-RdsIgnored $_ }
    }
    return $bestStatus
}

function Invoke-SSOLoginPromptAndVerify {
    param([string]$Reason = 'Expired')
    $loginProfile = Resolve-SSOLoginProfile -ProfileName $global:AWSProfile
    if ($loginProfile -ne $global:AWSProfile) {
        Write-Log "Profile '$global:AWSProfile' chains to root SSO profile '$loginProfile' — logging in via '$loginProfile'." -ForegroundColor Gray
    }
    if ($Reason -in @('Missing', 'Expired')) {
        Write-Log "No active local AWS SSO token for '$global:AWSProfile' ($Reason)." -ForegroundColor Yellow
    }
    $resp = if ($Global:Config.SsoAutomation) { 'y' } else { Read-Host "Do you want to run 'aws sso login' now? (Y/n)" }
    if ($resp -ne 'n' -and $resp -ne 'N' -and (Invoke-SSOLogin -ProfileName $loginProfile)) {
        try {
            $id = Invoke-AwsJson -Arguments @("sts", "get-caller-identity", "--profile", $global:AWSProfile)
            if ($id -and $id.Account) {
                $global:AWSAccountId = [string]$id.Account
                $script:VerifiedProfileSessions[$global:AWSProfile] = @{ AccountId = $global:AWSAccountId; CheckedAt = (Get-Date).ToUniversalTime() }
            }
            return $true
        } catch { Write-RdsIgnored $_ }
    }
    Write-Host "AWS calls for '$global:AWSProfile' will fail until you log in (F1 = back to profile selection)." -ForegroundColor Yellow
    Start-Sleep -Seconds 2
    return $false
}

function Check-SSOSession {
    <#
    .DESCRIPTION
    Verifies the credentials of the active profile and records the account ID shown in the header.
    Fast-paths SSO profiles using local sso/cache/*.json + config AccountId when valid, and falls
    back to sts get-caller-identity when refresh/account lookup or non-SSO validation is needed.
    Returns $true when the session is usable.
    #>
    Write-Log "Checking AWS SSO session for '$global:AWSProfile'..." -ForegroundColor Gray
    $cfg = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
    $acctId = if ($cfg -and $cfg.AccountIds -and $cfg.AccountIds.ContainsKey($global:AWSProfile)) { [string]$cfg.AccountIds[$global:AWSProfile] } else { $null }
    $startUrl = Get-ProfileSsoStartUrl -ProfileName $global:AWSProfile
    if ($startUrl) {
        $ssoStatus = Get-SsoCacheTokenStatus -StartUrl $startUrl
        # ponytail: 'Refreshable' (access token past expiresAt, refresh token alive) skips sts too - the CLI refreshes
        # the token on the first real call, and a revoked refresh token surfaces there (Invoke-AWS-WithRetry offers
        # 'aws sso login'). Saves one aws.exe start + OIDC refresh + STS (5-10 s) every time the 1 h access token lapsed.
        if ($ssoStatus -in @('Valid', 'Refreshable') -and $acctId) {
            $global:AWSAccountId = $acctId
            $global:SsoNeedsRefresh = ($ssoStatus -eq 'Refreshable')
            $how = if ($ssoStatus -eq 'Valid') { 'cached' } else { 'cached, token refreshes on first call' }
            Write-Log "AWS SSO session valid ($how) for '$global:AWSProfile' (Account: $acctId)." -ForegroundColor Gray
            return $true
        }
        if ($ssoStatus -in @('Missing', 'Expired')) {
            return (Invoke-SSOLoginPromptAndVerify -Reason $ssoStatus)
        }
    } elseif ($script:VerifiedProfileSessions.ContainsKey($global:AWSProfile)) {
        $entry = $script:VerifiedProfileSessions[$global:AWSProfile]
        if ($entry -and (((Get-Date).ToUniversalTime() - $entry.CheckedAt).TotalMinutes -lt 15)) {
            if ($entry.AccountId) { $global:AWSAccountId = [string]$entry.AccountId }
            Write-Log "AWS session valid (cached) for '$global:AWSProfile'." -ForegroundColor Gray
            return $true
        }
    }

    # why the fast path was missed - a slow check shows the cause in the log
    $tokText = if ($startUrl) { $ssoStatus } else { 'n/a' }
    Write-Log "SSO fast path missed for '$global:AWSProfile' (token: $tokText, start URL: $([bool]$startUrl), account id: $([bool]$acctId)) - calling sts get-caller-identity." -ForegroundColor Gray
    try {
        $id = Invoke-AwsJson -Arguments @("sts", "get-caller-identity", "--profile", $global:AWSProfile)
        if ($id -and $id.Account) {
            $global:AWSAccountId = [string]$id.Account
            $script:VerifiedProfileSessions[$global:AWSProfile] = @{ AccountId = $global:AWSAccountId; CheckedAt = (Get-Date).ToUniversalTime() }
        }
        return $true
    } catch {
        $kind = Get-AwsErrorKind $_
        Write-Log "Session check failed ($kind): $($_.Exception.Message)" -ForegroundColor Yellow
        if ($kind -ne 'Auth') {
            # CORE-2: a network / permission / throttling error is not an expired login - never open the SSO flow for it
            Write-Host "This is not a login problem ($kind) - fix it and retry (F1 = back to profile selection)." -ForegroundColor Yellow
            Start-Sleep -Seconds 2
            return $false
        }
        return (Invoke-SSOLoginPromptAndVerify -Reason 'Auth')
    }
}

function Get-AwsSignInCacheFiles {
    # Fixed folders of AWS CLI v2 (AWS_CONFIG_FILE does not move them): sso\cache = sign-in tokens and client
    # registrations, cli\cache = temporary role keys.
    foreach ($name in 'sso', 'cli') {
        $dir = Join-Path (Join-Path (Get-AWSDirectoryPath) $name) 'cache'
        if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -Force }
    }
}

function Clear-AwsSignInCache {
    <#
    .DESCRIPTION
    Signs out of every SSO session on this computer. 'aws sso logout' ends the sessions on the AWS side, but it leaves
    the keys of assumed roles (source_profile) and stops at a network error, so the cache files are removed here as well.
    Returns $true when it ran (the caller goes back to the client menu).
    #>
    $files = @(Get-AwsSignInCacheFiles)
    Write-Host ""
    if ($files.Count -eq 0) {
        Write-Host "No saved AWS sign-ins found in $(Get-AWSDirectoryPath)." -ForegroundColor Green
        Read-Host "Press Enter to continue..." | Out-Null
        return $false
    }
    Write-Host "Sign out of ALL AWS clients: $($files.Count) file(s) in sso\cache and cli\cache of $(Get-AWSDirectoryPath)" -ForegroundColor Cyan
    Write-Host "  Other windows of this tool, terminals and programs that use the same sign-ins (e.g. IDE plugins) lose them too." -ForegroundColor Yellow
    Write-Host "  Do not do this while a switchover or another operation is running in another window." -ForegroundColor Yellow
    Write-Host "  Not touched: AWS config and credentials files, KeePass pairing, settings of this tool." -ForegroundColor Gray
    $answer = Read-Host "Sign out and remove them? (y/N)"
    if ("$answer".Trim() -ine 'y') { return $false }

    $script:VerifiedProfileSessions = @{}
    Reset-SessionState   # first: its background job could write a new role key
    $code = 1
    $origEAP = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'   # stderr lines must not abort it on PS 5.1
        $out = & aws sso logout --cli-connect-timeout 10 --cli-read-timeout 10 2>&1
        $code = $LASTEXITCODE
        if ($code -ne 0) { Write-Log "aws sso logout: exit code $code; $(@($out) -join ' ')" -NoConsole }
    } catch { Write-RdsIgnored $_ } finally { $ErrorActionPreference = $origEAP }
    if ($code -ne 0) {
        Write-Log "Sign-out on the AWS side not confirmed (no network?) - removing the local files anyway." -ForegroundColor Yellow
    }

    foreach ($f in @(Get-AwsSignInCacheFiles)) {
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { Write-RdsIgnored $_ }
    }
    $left = @(Get-AwsSignInCacheFiles)
    if ($left.Count -gt 0) {
        Write-Log "$($left.Count) file(s) could not be removed (in use, or just written by another program): $(@($left | ForEach-Object { $_.FullName }) -join ', ')" -ForegroundColor Red
        Write-Host "Close other programs that use AWS and repeat." -ForegroundColor Yellow
    } else {
        Write-Log "Signed out: the AWS sign-in cache is empty ($($files.Count) file(s)). The next profile you choose asks for a new login." -ForegroundColor Green
    }
    if (-not $Global:Config.SsoAutomation) {
        Write-Host "With manual login your browser may still be signed in: sign out in the AWS access portal too, or use a private window." -ForegroundColor Gray
    }
    Read-Host "Press Enter to go to the client menu..." | Out-Null
    return $true
}

# --- SESSION STATE / REGION ---

function global:Reset-SessionState {
    <#
    .DESCRIPTION
    Clears everything that belongs to the previous profile/region: active RDS/EC2 selection,
    instance and Blue/Green caches, the cache warm-up job, snapshot quota data and per-session
    lookup caches. Call it whenever $global:AWSProfile or the region changes.
    -KeepRegion keeps the current region override (used when only the region changes).
    #>
    param([switch]$KeepRegion, [switch]$KeepAccount)
    $global:SelectedInstance = $null
    $global:SsoNeedsRefresh = $false
    if (-not $KeepAccount) { $global:AWSAccountId = $null }
    $global:RDSInstancesCache = $null
    $global:RDSInstancesCacheTime = $null
    $global:RDSInstancesCacheKey = $null
    if ($global:RDSCacheWarmJob) {
        try { Stop-Job $global:RDSCacheWarmJob -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
        try { Remove-Job $global:RDSCacheWarmJob -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
    }
    $global:RDSCacheWarmJob = $null
    $global:RDSCacheWarmJobKey = $null
    Clear-BGDeploymentsCache
    $script:ManualSnapshotQuotaFetched = $false
    $script:SnapshotQuotaCache = $null
    $script:EngineVersionCache = @{}
    $script:ParameterGroupCache = @{}
    # 1.5: state that used to survive a profile or client change
    $global:AWSConfigMetadata = $null
    $global:AWSConfigDataCache = $null
    $script:ProfileRegionCache = @{}
    $script:BGCreateOrderableCache = @{}
    $global:SsoLoginLastTry = @{}
    try { Reset-BGWatcherState } catch { Write-RdsIgnored $_ }
    if (-not $KeepRegion) { Set-RegionEnvironment -Region $null }
}

function global:Set-RegionEnvironment {
    # Low-level: apply (or clear) the region override for every AWS CLI child process.
    param([string]$Region)
    if ($Region) {
        $global:AWSRegion = $Region
        $env:AWS_REGION = $Region            # highest precedence after --region (CLI v2)
        $env:AWS_DEFAULT_REGION = $Region
    } else {
        $global:AWSRegion = $null
        foreach ($name in @('AWS_REGION', 'AWS_DEFAULT_REGION')) {
            $orig = $global:OriginalRegionEnv[$name]
            if ($orig) { Set-Item -Path "Env:$name" -Value $orig } else { Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue }
        }
    }
}

function global:Get-ProfileDefaultRegion {
    # Region configured for a profile in ~/.aws/config (cached; 'aws configure get' is slow).
    param([string]$ProfileName = $global:AWSProfile)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return $null }
    if (-not $script:ProfileRegionCache) { $script:ProfileRegionCache = @{} }
    if ($script:ProfileRegionCache.ContainsKey($ProfileName)) { return $script:ProfileRegionCache[$ProfileName] }
    $r = $null
    # 1.6: first the region in the parsed ~/.aws/config (a profile with no region of its own inherits the default one)
    $parsed = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { $null }
    if ($parsed -and $parsed.Regions -and $parsed.Regions.ContainsKey($ProfileName)) { $r = [string]$parsed.Regions[$ProfileName] }
    if (-not $r) {
        $origEAP = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $r = ((& aws configure get region --profile $ProfileName 2>$null) -join '').Trim()
        } catch { Write-RdsIgnored $_; $r = $null } finally { $ErrorActionPreference = $origEAP }
    }
    if (-not $r) { $r = $null }
    $script:ProfileRegionCache[$ProfileName] = $r
    return $r
}

function global:Get-EffectiveRegion {
    <#
    .DESCRIPTION
    The region AWS CLI calls of this session go to, following the CLI precedence:
    override chosen in the tool > AWS_REGION > AWS_DEFAULT_REGION (from the user's environment) > profile config.
    #>
    if ($global:AWSRegion) { return $global:AWSRegion }
    if ($global:OriginalRegionEnv['AWS_REGION']) { return $global:OriginalRegionEnv['AWS_REGION'] }
    if ($global:OriginalRegionEnv['AWS_DEFAULT_REGION']) { return $global:OriginalRegionEnv['AWS_DEFAULT_REGION'] }
    return Get-ProfileDefaultRegion
}

function global:Set-SessionRegion {
    <#
    .DESCRIPTION
    Switches the region for all subsequent AWS calls ($null = back to the profile default).
    Clears the selection and caches (they belong to the previous region); keeps the account ID.
    #>
    param([string]$Region)
    if ($Region -and $Region -notmatch '^[a-z]{2}(-[a-z]+)+-\d+$') { throw "Invalid region name: '$Region'" }
    Reset-SessionState -KeepRegion -KeepAccount
    Set-RegionEnvironment -Region $Region
    Write-Log "Region set to: $(if ($Region) { $Region } else { "profile default ($(Get-EffectiveRegion))" })" -ForegroundColor Cyan
}

function global:Select-SessionRegion-Interactive {
    if (-not $global:AWSProfile) { return }
    Show-Header
    Write-Host "Fetching enabled regions..." -ForegroundColor DarkGray
    $regions = @()
    try {
        $out = Invoke-AWS-WithRetry -Arguments @("ec2", "describe-regions", "--query", "Regions[].RegionName", "--output", "text", "--profile", $global:AWSProfile)
        $regions = @((($out -join ' ') -split '\s+') | Where-Object { $_ } | Sort-Object)
    } catch {
        Write-Log "Could not list regions ($((Get-AwsErrorKind $_))) - showing common regions." -ForegroundColor Yellow
    }
    if ($regions.Count -eq 0) {
        $regions = @('eu-central-1', 'eu-central-2', 'eu-north-1', 'eu-south-1', 'eu-west-1', 'eu-west-2', 'eu-west-3',
                     'us-east-1', 'us-east-2', 'us-west-1', 'us-west-2', 'ca-central-1', 'sa-east-1',
                     'ap-south-1', 'ap-southeast-1', 'ap-southeast-2', 'ap-northeast-1', 'ap-northeast-2', 'me-central-1')
    }
    $default = Get-ProfileDefaultRegion
    $current = Get-EffectiveRegion
    $options = @([PSCustomObject]@{ Label = "Profile default ($(if ($default) { $default } else { 'not set' }))"; Color = 'Cyan'; Value = $null })
    foreach ($r in $regions) {
        $isCur = ($r -eq $current)
        $options += [PSCustomObject]@{ Label = $(if ($isCur) { "$r [CURRENT]" } else { $r }); Color = $(if ($isCur) { 'Green' } else { 'Gray' }); Value = $r }
    }
    $res = Resolve-MenuResult -Result (Show-Menu -Title "Select Region (current: $current)" -Options $options -EnableFilter) -Count $options.Count
    if ($res.Action -ne 'Selected') { return }
    $choice = $options[$res.Index].Value
    if ($choice -eq $global:AWSRegion) { return }
    if (-not $choice -and -not $global:AWSRegion) { return }
    Set-SessionRegion -Region $choice
}

function Remove-AWSProfile-Interactive {
    Write-Log "Fetching profiles to delete..." -ForegroundColor Green
    $origEAP = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $profilesRaw = aws configure list-profiles
        if ($profilesRaw -is [string]) { $profiles = @($profilesRaw) }
        elseif ($profilesRaw -is [Array]) { $profiles = $profilesRaw }
        else { $profiles = @() }
    } catch { return } finally { $ErrorActionPreference = $origEAP }

    if ($profiles.Count -eq 0) {
        Write-Host "No profiles found." -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return
    }

    $profiles += "Cancel"
    $res = Resolve-MenuResult -Result (Show-Menu -Title "Select Profile to DELETE" -Options $profiles -EnableFilter) -Count $profiles.Count -ExcludeLast 1
    if ($res.Action -ne 'Selected') { return }

    $profileToDelete = $profiles[$res.Index]

    if (-not (Confirm-CriticalAction -Action 'DELETE' -Resources @($profileToDelete))) {
        Start-Sleep -Seconds 1
        return
    }

    $files = @((Get-AWSConfigFilePath), (Get-AWSCredentialsFilePath))
    $removedAny = $false

    foreach ($file in $files) {
        if (Test-Path $file) {
            try {
                $lines = [System.IO.File]::ReadAllLines($file)
                $newLines = [System.Collections.Generic.List[string]]::new()
                $skip = $false
                $foundInFile = $false

                foreach ($line in $lines) {
                    # Match [profile name] or [name]
                    # Regex escape is important for names with dots etc
                    if ($line -match "^\s*\[(profile\s+)?$([regex]::Escape($profileToDelete))\]\s*$") {
                        $skip = $true
                        $foundInFile = $true
                        continue
                    }

                    if ($skip) {
                        # If we encounter next section start [..., stop skipping
                        if ($line -match "^\s*\[.*\]") {
                            $skip = $false
                            $newLines.Add($line)
                        }
                        # Else: skip properties of the deleted profile
                    } else {
                        $newLines.Add($line)
                    }
                }

                if ($foundInFile) {
                    # Keep a backup and write WITHOUT a BOM (a BOM breaks the AWS CLI config parser)
                    $backup = "$file.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
                    Copy-Item -Path $file -Destination $backup -Force
                    Write-BGNotifTextFile -Path $file -Text (($newLines.ToArray() -join [Environment]::NewLine) + [Environment]::NewLine)
                    Write-Host "Removed from $file (backup: $backup)" -ForegroundColor Cyan
                    $removedAny = $true
                }
            } catch {
                Write-Host "Error editing $($file): $_" -ForegroundColor Red
            }
        }
    }

    $global:AWSConfigDataCache = $null   # profile list / source_profile chains changed
    if ($script:ProfileRegionCache) { $script:ProfileRegionCache.Remove($profileToDelete) }

    if ($removedAny) {
        Write-Log "Profile '$profileToDelete' deleted from AWS config/credentials." -ForegroundColor Green
        if ($profileToDelete -eq $global:AWSProfile) {
            $global:AWSProfile = $null
            Reset-SessionState
        }
    } else {
        Write-Host "Profile not found in config/credentials files (it might be environment variable based?)." -ForegroundColor Yellow
    }
    Read-Host "Press Enter..."
}

function Get-AWSConfigData {
    # Parse .aws/config to get sessions and roles
    $data = @{
        Sessions        = @{} # SessionName -> List of Profiles
        Roles           = @{} # ProfileName -> RoleName
        Metadata        = @{} # ProfileName -> { Env, Type }
        SourceProfiles  = @{} # ChildProfile -> ParentProfile (for cross-account role chains)
        ProfileSessions  = @{} # ProfileName -> SessionName
        SsoSessions      = @{} # SessionName -> @{ StartUrl, Region }
        AccountIds       = @{} # ProfileName -> 12-digit Account ID (from sso_account_id or role_arn)
        ProfileStartUrls = @{} # ProfileName -> legacy sso_start_url
        AllProfiles      = @() # Every profile name declared in config and credentials (avoids 'aws configure list-profiles')
    }

    $seenProfiles = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $allProfileList = New-Object System.Collections.Generic.List[string]
    $configFile = Get-AWSConfigFilePath

    if (Test-Path $configFile) {
        $content = Get-Content $configFile
        $currentProfile = $null
        $currentSsoSession = $null

        foreach ($line in $content) {
            $line = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#") -or $line.StartsWith(";")) { continue }

            # Check for section headers
            if ($line -match "^\[(?<header>.*)\]$") {
                $header = $matches['header'].Trim()
                if ($header -eq "default") {
                    $currentProfile = "default"
                    $currentSsoSession = $null
                    if ($seenProfiles.Add($currentProfile)) { $allProfileList.Add($currentProfile) }
                } elseif ($header -match "^profile\s+(?<name>.+)") {
                    $currentProfile = $matches['name'].Trim()
                    $currentSsoSession = $null
                    if ($seenProfiles.Add($currentProfile)) { $allProfileList.Add($currentProfile) }
                } elseif ($header -match "^sso-session\s+(?<name>.+)") {
                    $currentSsoSession = $matches['name'].Trim()
                    $currentProfile = $null
                    if (-not $data.SsoSessions.ContainsKey($currentSsoSession)) {
                        $data.SsoSessions[$currentSsoSession] = @{}
                    }
                } else {
                    $currentProfile = $null
                    $currentSsoSession = $null
                }
                continue
            }

            if ($currentSsoSession) {
                if ($line -match "^sso_start_url\s*=\s*(?<val>.+)") {
                    $data.SsoSessions[$currentSsoSession]['StartUrl'] = $matches['val'].Trim()
                } elseif ($line -match "^sso_region\s*=\s*(?<val>.+)") {
                    $data.SsoSessions[$currentSsoSession]['Region'] = $matches['val'].Trim()
                }
            }

            if ($currentProfile) {
                if ($line -match "^sso_session\s*=\s*(?<val>.+)") {
                    $session = $matches['val'].Trim()
                    $data.ProfileSessions[$currentProfile] = $session
                    if (-not $data.Sessions.ContainsKey($session)) {
                        $data.Sessions[$session] = @()
                    }
                    if (-not ($data.Sessions[$session] -contains $currentProfile)) {
                        $data.Sessions[$session] += $currentProfile
                    }
                } elseif ($line -match "^source_profile\s*=\s*(?<val>.+)") {
                    $source = $matches['val'].Trim()
                    $data.SourceProfiles[$currentProfile] = $source
                } elseif ($line -match "^sso_role_name\s*=\s*(?<val>.+)") {
                    $data.Roles[$currentProfile] = $matches['val'].Trim()
                } elseif ($line -match "^env\s*=\s*(?<val>.+)") {
                    if (-not $data.Metadata.ContainsKey($currentProfile)) { $data.Metadata[$currentProfile] = @{} }
                    $data.Metadata[$currentProfile]['Env'] = $matches['val'].Trim()
                } elseif ($line -match "^type\s*=\s*(?<val>.+)") {
                    if (-not $data.Metadata.ContainsKey($currentProfile)) { $data.Metadata[$currentProfile] = @{} }
                    $data.Metadata[$currentProfile]['Type'] = $matches['val'].Trim()
                } elseif ($line -match "^region\s*=\s*(?<val>.+)") {
                    # 1.6: the region of the profile, read from the file already parsed (no 'aws configure get' per profile)
                    if (-not $data.Regions) { $data.Regions = @{} }
                    $data.Regions[$currentProfile] = $matches['val'].Trim()
                } elseif ($line -match "^sso_account_id\s*=\s*(?<val>\d{12})") {
                    $data.AccountIds[$currentProfile] = $matches['val']
                } elseif ($line -match "^role_arn\s*=\s*arn:aws[^:]*:iam::(?<acct>\d{12}):") {
                    if (-not $data.AccountIds.ContainsKey($currentProfile)) {
                        $data.AccountIds[$currentProfile] = $matches['acct']
                    }
                } elseif ($line -match "^sso_start_url\s*=\s*(?<val>.+)") {
                    $data.ProfileStartUrls[$currentProfile] = $matches['val'].Trim()
                }
            }
        }

        # Second Pass: Resolve Source Profiles & assign children to parent sessions
        foreach ($child in @($data.SourceProfiles.Keys)) {
            $visited = @{}
            $curr = $child
            while ($data.SourceProfiles.ContainsKey($curr)) {
                if ($visited[$curr]) { break }
                $visited[$curr] = $true
                $curr = $data.SourceProfiles[$curr]
            }
            $rootParent = $curr
            if ($data.ProfileSessions.ContainsKey($rootParent)) {
                $sess = $data.ProfileSessions[$rootParent]
                $data.ProfileSessions[$child] = $sess
                if (-not $data.Sessions.ContainsKey($sess)) { $data.Sessions[$sess] = @() }
                if (-not ($data.Sessions[$sess] -contains $child)) { $data.Sessions[$sess] += $child }
            } else {
                foreach ($session in @($data.Sessions.Keys)) {
                    if ($data.Sessions[$session] -contains $rootParent) {
                        $data.ProfileSessions[$child] = $session
                        if (-not ($data.Sessions[$session] -contains $child)) {
                            $data.Sessions[$session] += $child
                        }
                        break
                    }
                }
            }
        }
    }
    $credFile = Get-AWSCredentialsFilePath
    if ($credFile -and (Test-Path -LiteralPath $credFile)) {
        try {
            foreach ($cline in (Get-Content -LiteralPath $credFile)) {
                $t = "$cline".Trim()
                if ($t -match '^\[(?<name>[^\]\s]+)\]$') {
                    $pn = $Matches['name'].Trim()
                    if ($pn -and $seenProfiles.Add($pn)) { $allProfileList.Add($pn) }
                }
            }
        } catch { Write-RdsIgnored $_ }
    }
    $data.AllProfiles = $allProfileList.ToArray()
    return $data
}

# niespodzianka, a myslales ze znajdziesz tu ai?


