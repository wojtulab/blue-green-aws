function Test-KeePassHttpUp {
    # $true = something listens on the KeePassHttp port (KeePass runs, its database is open)
    $tcp = [System.Net.Sockets.TcpClient]::new()
    try { return ($tcp.ConnectAsync("127.0.0.1", 19455).Wait(500) -and $tcp.Connected) } catch { Write-RdsIgnored $_; return $false } finally { $tcp.Dispose() }
}

function Start-SSOAutomation {
    # Hands-free SSO login (Config.SsoAutomation): KeePassHttp entry -> Chrome/Edge driven over DevTools. Asks nothing.
    # $false = could not start (the caller opens the link in the default browser instead).
    param([string]$Url, [string]$ProfileName, [switch]$KeepOpen)
    try {
        if (-not (Get-BrowserExecutable -BrowserName "Chrome") -and -not (Get-BrowserExecutable -BrowserName "Edge")) {
            Write-Log "SSO automation: Chrome/Edge not found." -ForegroundColor Yellow
            return $false
        }
        if (-not (Test-KeePassHttpUp)) {
            Write-Log "SSO automation: KeePassHttp does not answer on 127.0.0.1:19455 (KeePass closed or locked)." -ForegroundColor Yellow
            return $false
        }
        $target = Resolve-KPHSearchTarget -ProfileName $ProfileName -NoPrompt
        $entries = if ($target) { Get-KPHLoginEntry -SearchTarget $target } else { $null }
        if (-not $entries) {
            Write-Log "SSO automation: no KeePass entry for profile '$ProfileName' (entry URL expected: aws://$ProfileName)." -ForegroundColor Yellow
            return $false
        }
        $cred = @($entries)[0]
        # Which entries KeePass returned for the search (title, login, UUID - never the password or the TOTP seed)
        $many = @($entries).Count -gt 1
        Write-Log ("KeePass: search '" + $target + "' (profile '" + $ProfileName + "') matched " + @($entries).Count + " entr" + $(if ($many) { "ies - the first one is used:" } else { "y:" })) -ForegroundColor $(if ($many) { 'Yellow' } else { 'Gray' })
        $n = 0
        foreach ($e in @($entries)) {
            $n++
            Write-Log ("  " + $(if ($n -eq 1) { "[USED]" } else { "[skip]" }) + " title='" + $e.Title + "' login='" + "$($e.Login)".Trim() + "' uuid=" + $e.Uuid) -ForegroundColor Gray
        }
        if ($many) {
            Write-Log ("  To get one match: keep '" + $target + "' in the URL field of the right entry only (change the URL of the others).") -ForegroundColor Yellow
            # SEC-11: hands-free typing never guesses between several entries (could be another customer's account)
            Write-Log "SSO automation refused: more than one KeePass entry matches - log in manually." -ForegroundColor Red
            return $false
        }
        $cred.Login = "$($cred.Login)".Trim()
        $cred.Password = "$($cred.Password)".Trim()

        # SEC-2: exact hosts only. The AWS access-portal host comes from the profile's sso_start_url; no blanket *.awsapps.com,
        # and no hosts taken from the KeePass entry (SSO-Origins) - extra hosts only from the config file (SsoAllowedHosts).
        $expected = Get-SsoExpectedHost -ProfileName $ProfileName
        if (-not $expected) {
            Write-Log "SSO automation: cannot determine sso_start_url host for '$ProfileName' - automation refused (log in manually)." -ForegroundColor Yellow
            return $false
        }
        # SEC2-6: a start URL outside AWS is trusted only when the user listed that exact host
        $explicitHosts = @(@($Global:Config.SsoAllowedHosts) | ForEach-Object { "$_".Trim().ToLower() })
        if (-not (Test-AwsOwnedHost -HostName $expected) -and ($explicitHosts -notcontains $expected)) {
            Write-Log "SSO automation refused: the sso_start_url host '$expected' is not an AWS domain and is not in SsoAllowedHosts (check ~/.aws/config)." -ForegroundColor Yellow
            return $false
        }
        $urlHost = ([Uri]$Url).Host.ToLowerInvariant()
        $awsOidcHost = ($urlHost -match '^(oidc|device\.sso)\.[a-z0-9-]+\.amazonaws\.com$')   # AWS-owned hosts only
        $hosts = @($expected, 'signin.aws', '*.signin.aws', 'signin.aws.amazon.com', 'login.microsoftonline.com', 'login.microsoft.com', 'login.live.com')
        if ($awsOidcHost -or $urlHost -eq $expected) { $hosts += $urlHost }
        foreach ($extra in $explicitHosts) {
            if (-not $extra) { continue }
            if (Test-SsoHostEntry -Entry $extra) { $hosts += $extra }
            else { Write-Log "SSO: SsoAllowedHosts entry '$extra' ignored (use a host such as login.example.com, or *.example.com)" -ForegroundColor Yellow }
        }
        $hosts = @($hosts | ForEach-Object { "$_".Trim().ToLower() } | Where-Object { $_ } | Select-Object -Unique)

        $postLoginUrl = ''
        if (-not $KeepOpen) {
            try {
                $cfg = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
                $sess = Get-ProfileSSOSession -ProfileName $ProfileName
                $startUrl = if ($sess -and $cfg.SsoSessions -and $cfg.SsoSessions.ContainsKey($sess)) { [string]$cfg.SsoSessions[$sess].StartUrl } else { '' }
                if (-not $startUrl) {
                    # Legacy format: sso_start_url directly under [profile <name>]
                    $cfgFile = Get-AWSConfigFilePath
                    if ($cfgFile -and (Test-Path -LiteralPath $cfgFile)) {
                        $targets = @($ProfileName, (Resolve-SSOLoginProfile -ProfileName $ProfileName)) | Where-Object { $_ } | Select-Object -Unique
                        $inMatch = $false
                        foreach ($ln in [System.IO.File]::ReadAllLines($cfgFile)) {
                            $t = $ln.Trim()
                            if ($t -match '^\[(?:profile\s+)?([^\]]+)\]$') {
                                $inMatch = ($targets -contains $Matches[1].Trim())
                            } elseif ($inMatch -and $t -match '^sso_start_url\s*=\s*(.+)$') {
                                $startUrl = $Matches[1].Trim()
                                break
                            }
                        }
                    }
                }
                $su = $null
                if ($startUrl -and [Uri]::TryCreate($startUrl, [UriKind]::Absolute, [ref]$su) -and $su.Scheme -eq 'https') {
                    $sh = $su.Host.ToLowerInvariant()
                    if ((Test-AwsOwnedHost -HostName $sh) -or ($explicitHosts -contains $sh)) { $postLoginUrl = $su.AbsoluteUri }
                }
            } catch { Write-RdsIgnored $_ }
        }

        $result = Start-AutomatedBrowserSSO -StartUrl $Url -Credentials $cred -TargetBrowser $Global:Config.SsoBrowser -AllowedHosts $hosts -KeepOpen:$KeepOpen -PostLoginUrl $postLoginUrl
        return [bool](@($result)[-1])
    } catch {
        Write-Log "SSO automation failed: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}
