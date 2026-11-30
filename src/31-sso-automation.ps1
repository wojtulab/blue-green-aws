function global:Set-SafeClipboard {
    <#
    .DESCRIPTION
    Safely copies text to the system clipboard across Windows PowerShell 5.1,
    PowerShell 7+ (Windows/Linux/macOS), clip.exe, xclip, wl-copy without throwing errors.
    #>
    param([Parameter(Mandatory = $true)][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    try {
        if (Get-Command Set-Clipboard -ErrorAction SilentlyContinue) {
            Set-Clipboard -Value $Text -ErrorAction Stop
            return $true
        }
    } catch { Write-RdsIgnored $_ }
    try {
        if ($global:IsWindowsOS) {
            $Text | clip.exe 2>$null
            return ($LASTEXITCODE -eq 0)
        }
    } catch { Write-RdsIgnored $_ }
    try {
        if (Get-Command xclip -ErrorAction SilentlyContinue) {
            $Text | xclip -selection clipboard 2>$null
            return ($LASTEXITCODE -eq 0)
        }
    } catch { Write-RdsIgnored $_ }
    try {
        if (Get-Command wl-copy -ErrorAction SilentlyContinue) {
            $Text | wl-copy 2>$null
            return ($LASTEXITCODE -eq 0)
        }
    } catch { Write-RdsIgnored $_ }
    return $false
}

# ==============================================================================
# INTEGRACJA KEEPASSHTTP (PORT 19455) I BEZDOTYKOWEGO LOGOWANIA AWS SSO (CHROME CDP)
# ==============================================================================

function Encrypt-KPHString {
    param([byte[]]$Key, [byte[]]$IV, [string]$PlainText)
    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $Key
    $aes.IV = $IV
    $encryptor = $aes.CreateEncryptor()
    $plainBytes = [System.Text.Encoding]::UTF8.GetBytes($PlainText)
    $cipherBytes = $encryptor.TransformFinalBlock($plainBytes, 0, $plainBytes.Length)
    return [Convert]::ToBase64String($cipherBytes)
}

function Decrypt-KPHString {
    param([byte[]]$Key, [byte[]]$IV, [string]$CipherTextBase64)
    if ([string]::IsNullOrEmpty($CipherTextBase64)) { return "" }
    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $Key
    $aes.IV = $IV
    $decryptor = $aes.CreateDecryptor()
    $cipherBytes = [Convert]::FromBase64String($CipherTextBase64)
    $plainBytes = $decryptor.TransformFinalBlock($cipherBytes, 0, $cipherBytes.Length)
    return [System.Text.Encoding]::UTF8.GetString($plainBytes)
}

function Get-TOTPCode {
    param([string]$Base32Secret, [long]$UnixTime = -1)   # UnixTime: fixed time for tests, -1 = now
    if ([string]::IsNullOrWhiteSpace($Base32Secret)) { return $null }
    
    if ($Base32Secret -match "secret=([A-Za-z0-9]+)") {
        $Base32Secret = $matches[1]
    }
    
    $cleanSecret = $Base32Secret.Trim().ToUpper() -replace "[\s\-=]", ""
    $alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    $bytes = [System.Collections.Generic.List[byte]]::new()
    $buffer = 0
    $bitsLeft = 0
    foreach ($c in $cleanSecret.ToCharArray()) {
        $val = $alphabet.IndexOf($c)
        if ($val -lt 0) { continue }
        $buffer = ($buffer -shl 5) -bor $val
        $bitsLeft += 5
        if ($bitsLeft -ge 8) {
            $bitsLeft -= 8
            $bytes.Add([byte](($buffer -shr $bitsLeft) -band 0xFF))
        }
    }
    $key = $bytes.ToArray()
    if ($key.Length -eq 0) { return $null }   # unreadable seed: no code (a fake "000000" would be typed and burn login attempts)

    $unixTime = if ($UnixTime -ge 0) { $UnixTime } else { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    $step = [long][Math]::Floor($unixTime / 30)
    $stepBytes = [BitConverter]::GetBytes($step)
    if ([BitConverter]::IsLittleEndian) { [Array]::Reverse($stepBytes) }

    $hmac = [System.Security.Cryptography.HMACSHA1]::new($key)
    $hash = $hmac.ComputeHash($stepBytes)
    $offset = $hash[$hash.Length - 1] -band 0x0F
    $binary = (($hash[$offset] -band 0x7F) -shl 24) -bor `
              (($hash[$offset + 1] -band 0xFF) -shl 16) -bor `
              (($hash[$offset + 2] -band 0xFF) -shl 8) -bor `
              ($hash[$offset + 3] -band 0xFF)
    $code = $binary % 1000000
    return $code.ToString("D6")
}

function Get-KPHConfigFile {
    $awsDir = Join-Path $HOME ".aws"
    if (-not (Test-Path $awsDir)) { New-Item -ItemType Directory -Path $awsDir -Force | Out-Null }
    return (Join-Path $awsDir "keepasshttp_token.json")
}

function Save-KPHConfig {
    param([string]$Id, [string]$KeyBase64)
    $cfg = @{
        Id        = $Id
        CreatedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }
    if ($global:IsWindowsOS) {
        # DPAPI: readable only by this Windows user on this machine (the key decrypts every entry KeePassHttp returns)
        $cfg.KeyProtected = [System.Net.NetworkCredential]::new('', $KeyBase64).SecurePassword | ConvertFrom-SecureString
    } else {
        $cfg.Key = $KeyBase64
    }
    $targetFile = Get-KPHConfigFile
    $cfg | ConvertTo-Json | Set-Content -Path $targetFile -Encoding UTF8
    Write-Host ("  [SUCCESS] KeePass association saved to: " + $targetFile) -ForegroundColor Green
}

function Load-KPHConfig {
    $targetFile = Get-KPHConfigFile
    if (-not (Test-Path $targetFile)) { return $null }
    try {
        $content = Get-Content -Path $targetFile -Raw -Encoding UTF8
        $cfg = $content | ConvertFrom-Json
        if ($cfg.KeyProtected) {
            $ss = ConvertTo-SecureString $cfg.KeyProtected
            # W-12: the key is set with the .NET property API, not a cmdlet (its value would be logged by Module Logging)
            $keyText = [System.Net.NetworkCredential]::new('', $ss).Password
            if ($cfg.PSObject.Properties['Key']) { $cfg.Key = $keyText }
            else { $cfg.PSObject.Properties.Add([System.Management.Automation.PSNoteProperty]::new('Key', $keyText)) }
        } elseif ($cfg.Key -and $global:IsWindowsOS) {
            Save-KPHConfig -Id $cfg.Id -KeyBase64 $cfg.Key   # one-time migration of a plaintext key
        }
        if (-not $cfg.Key) { return $null }
        return $cfg
    } catch {
        return $null
    }
}

function ConvertTo-JsStringLiteral {
    <#
    .DESCRIPTION
    W-12 (SEC2-2): a JavaScript string literal built with .NET only. The secret never goes through a cmdlet
    (ConvertTo-Json): with Module Logging on, cmdlet parameter values are written to the event log.
    Escapes quotes, backslashes, control characters and < > & (safe inside an HTML/JS context).
    #>
    param([AllowNull()][string]$Text)
    $bs = [string][char]92
    $dq = [string][char]34
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($dq)
    if ($null -ne $Text) {
        foreach ($ch in $Text.ToCharArray()) {
            $code = [int]$ch
            if ($code -eq 34) { [void]$sb.Append($bs + $dq) }
            elseif ($code -eq 92) { [void]$sb.Append($bs + $bs) }
            elseif ($code -lt 0x20 -or $code -eq 0x2028 -or $code -eq 0x2029 -or $code -eq 0x3C -or $code -eq 0x3E -or $code -eq 0x26) {
                [void]$sb.Append($bs + 'u' + ('{0:x4}' -f $code))
            }
            else { [void]$sb.Append($ch) }
        }
    }
    [void]$sb.Append($dq)
    return $sb.ToString()
}

function Invoke-KPHRequest {
    param([hashtable]$Payload)
    $urls = @("http://127.0.0.1:19455/")   # SEC2-8: loopback address only (no 'localhost' name resolution)
    $json = $Payload | ConvertTo-Json -Depth 5
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    foreach ($url in $urls) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.Method = "POST"
            $req.ContentType = "application/json"
            $req.Timeout = 8000
            $req.Proxy = [System.Net.GlobalProxySelection]::GetEmptyWebProxy()
            $req.ContentLength = $bytes.Length

            $stream = $req.GetRequestStream()
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Close()

            $resp = $req.GetResponse()
            $respStream = $resp.GetResponseStream()
            $reader = [System.IO.StreamReader]::new($respStream, [System.Text.Encoding]::UTF8)
            $respText = $reader.ReadToEnd()
            $reader.Close()
            $resp.Close()

            return ($respText | ConvertFrom-Json)
        } catch [System.Net.WebException] {
            if ($url -eq $urls[-1]) {
                return $null
            }
        } catch {
            if ($url -eq $urls[-1]) {
                return $null
            }
        }
    }
    return $null
}

function Register-KPHClient {
    Write-Host ""
    Write-Host "=== Parowanie skryptu z KeePassHttp ===" -ForegroundColor Cyan
    Write-Host "Waiting for KeePassHttp connection (check prompt in KeePass window)..." -ForegroundColor Cyan
    
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $keyBytes = [byte[]]::new(32)
    $ivBytes = [byte[]]::new(16)
    $rng.GetBytes($keyBytes)
    $rng.GetBytes($ivBytes)

    $keyB64 = [Convert]::ToBase64String($keyBytes)
    $ivB64 = [Convert]::ToBase64String($ivBytes)
    $verifier = Encrypt-KPHString -Key $keyBytes -IV $ivBytes -PlainText $ivB64

    $payload = @{
        RequestType = "associate"
        Key         = $keyB64
        Nonce       = $ivB64
        Verifier    = $verifier
    }

    $resp = Invoke-KPHRequest -Payload $payload
    if (-not $resp) { return $false }

    # SEC2-8: the answer must prove it knows our key - the verifier decrypts to the nonce (as for get-logins)
    $verifiedAnswer = $false
    try {
        $respIV = [Convert]::FromBase64String([string]$resp.Nonce)
        $verifiedAnswer = ((Decrypt-KPHString -Key $keyBytes -IV $respIV -CipherTextBase64 ([string]$resp.Verifier)) -eq [string]$resp.Nonce)
    } catch { $verifiedAnswer = $false }
    if ($resp.Success -eq $true -and -not $verifiedAnswer) {
        Write-Host "  [ERROR] KeePassHttp answer could not be verified - pairing NOT saved (check the KeePass plugin)." -ForegroundColor Red
        return $false
    }

    if ($resp.Success -eq $true) {
        Write-Host ("  [OK] KeePass accepted connection! Identifier: " + $resp.Id) -ForegroundColor Green
        Save-KPHConfig -Id $resp.Id -KeyBase64 $keyB64
        return $true
    } else {
        Write-Host "  [ERROR] KeePass rejected association or request was cancelled in GUI." -ForegroundColor Red
        return $false
    }
}

function Get-KPHLoginEntry {
    param([Parameter(Mandatory=$true)][string]$SearchTarget)

    $cfg = Load-KPHConfig
    if (-not $cfg) {
        Write-Host "  [INFO] No saved KeePassHttp association found. Starting pairing..." -ForegroundColor Cyan
        $ok = Register-KPHClient
        if (-not $ok) { return $null }
        $cfg = Load-KPHConfig
        if (-not $cfg) { return $null }
    }

    $keyBytes = [Convert]::FromBase64String($cfg.Key)

    $targetsToTry = @($SearchTarget)
    if ($SearchTarget -notmatch "^https?://") {
        $targetsToTry += ("https://" + $SearchTarget.TrimStart('/'))
        $targetsToTry += ("http://" + $SearchTarget.TrimStart('/'))
    }

    foreach ($currentTarget in $targetsToTry) {
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $ivBytes = [byte[]]::new(16)
        $rng.GetBytes($ivBytes)
        $ivB64 = [Convert]::ToBase64String($ivBytes)
        $verifier = Encrypt-KPHString -Key $keyBytes -IV $ivBytes -PlainText $ivB64

        $urlEnc = Encrypt-KPHString -Key $keyBytes -IV $ivBytes -PlainText $currentTarget

        $payload = @{
            RequestType   = "get-logins"
            SortSelection = "true"
            Id            = $cfg.Id
            Nonce         = $ivB64
            Verifier      = $verifier
            Url           = $urlEnc
            SubmitUrl     = $urlEnc
        }

        $resp = Invoke-KPHRequest -Payload $payload
        if (-not $resp -or -not $resp.Success) {
            continue
        }

        if ($resp.Entries -and $resp.Entries.Count -gt 0) {
            $respIVBytes = [Convert]::FromBase64String($resp.Nonce)
            # The answer must prove it knows our key (something else may listen on port 19455)
            $respOk = $false
            try { $respOk = ((Decrypt-KPHString -Key $keyBytes -IV $respIVBytes -CipherTextBase64 $resp.Verifier) -eq $resp.Nonce) } catch { Write-RdsIgnored $_ }
            if (-not $respOk) {
                Write-Host "  [KEEPASS] Response failed verification - ignored." -ForegroundColor Red
                continue
            }

            $results = @()
            foreach ($entry in $resp.Entries) {
                $login = Decrypt-KPHString -Key $keyBytes -IV $respIVBytes -CipherTextBase64 $entry.Login
                $password = Decrypt-KPHString -Key $keyBytes -IV $respIVBytes -CipherTextBase64 $entry.Password
                $name = Decrypt-KPHString -Key $keyBytes -IV $respIVBytes -CipherTextBase64 $entry.Name

                $totpSecret = $null
                $fieldsDict = @{}
                if ($entry.StringFields) {
                    foreach ($field in $entry.StringFields) {
                        $fKey = Decrypt-KPHString -Key $keyBytes -IV $respIVBytes -CipherTextBase64 $field.Key
                        $fVal = Decrypt-KPHString -Key $keyBytes -IV $respIVBytes -CipherTextBase64 $field.Value
                        $fieldsDict[$fKey] = $fVal
                        if ($fKey -match "(?i)\b(otp|totp)\b|timeotp-secret" -and -not $totpSecret) {
                            $totpSecret = $fVal
                        }
                    }
                }

                $currentOtp = $null
                if ($totpSecret) {
                    $currentOtp = Get-TOTPCode -Base32Secret $totpSecret
                }

                $results += [PSCustomObject]@{
                    Title        = $name
                    Login        = $login
                    Password     = $password
                    TotpSecret   = $totpSecret
                    CurrentOtp   = $currentOtp
                }
            }
            return ,$results   # always an array: a single PSCustomObject has no .Count on PowerShell 5.1
        }
    }

    return $null
}

function Resolve-KPHSearchTarget {
    param([string]$ProfileName, [switch]$NoPrompt)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return "aws://default" }
    
    $mapFile = Join-Path ([Environment]::GetFolderPath("UserProfile")) ".aws/keepass_profile_map.json"
    $map = @{}
    if (Test-Path $mapFile) {
        try {
            $content = Get-Content -Path $mapFile -Raw -Encoding UTF8
            $loaded = $content | ConvertFrom-Json
            if ($loaded) {
                foreach ($prop in $loaded.PSObject.Properties) {
                    # SEC2-7: the saved key is trusted only in the aws://<name> form (it is searched in KeePass)
                    if ([string]$prop.Value -cmatch '^aws://[A-Za-z0-9._@+-]{1,128}$') { $map[$prop.Name] = [string]$prop.Value }
                    else { Write-Log "SSO: ignored a saved KeePass search key that is not aws://<name> (profile '$($prop.Name)')" -NoConsole }
                }
            }
        } catch { Write-RdsIgnored $_ }
    }

    # Resolve root SSO profile (source_profile chaining) and SSO session name
    $rootProfile = Resolve-SSOLoginProfile -ProfileName $ProfileName
    $ssoSession = Get-ProfileSSOSession -ProfileName $ProfileName

    # 1. Check saved direct mapping (and verify it actually returns entries in KeePass)
    $savedKey = $null
    if ($map.ContainsKey($ProfileName) -and -not [string]::IsNullOrWhiteSpace($map[$ProfileName])) {
        $savedKey = $map[$ProfileName]
    } elseif ($rootProfile -and $map.ContainsKey($rootProfile) -and -not [string]::IsNullOrWhiteSpace($map[$rootProfile])) {
        $savedKey = $map[$rootProfile]
    } elseif ($ssoSession -and $map.ContainsKey($ssoSession) -and -not [string]::IsNullOrWhiteSpace($map[$ssoSession])) {
        $savedKey = $map[$ssoSession]
    }

    if ($savedKey) {
        try {
            $testEntries = Get-KPHLoginEntry -SearchTarget $savedKey
            if ($testEntries -and $testEntries.Count -gt 0) {
                return $savedKey
            }
        } catch { Write-RdsIgnored $_ }
    }

    # 2. Build prioritized candidate list
    $rawCandidates = @()
    # A) Root profile / SSO session candidates (highest priority for chained cross-account profiles: a per-project profile whose source_profile is the tenant root)
    if ($rootProfile -and $rootProfile -ne $ProfileName) {
        $rawCandidates += ("aws://" + $rootProfile)
        $rawCandidates += $rootProfile
    }
    if ($ssoSession -and $ssoSession -ne $rootProfile -and $ssoSession -ne $ProfileName) {
        $rawCandidates += ("aws://" + $ssoSession)
        $rawCandidates += $ssoSession
    } elseif ($ssoSession -and ($rawCandidates -notcontains ("aws://" + $ssoSession))) {
        $rawCandidates += ("aws://" + $ssoSession)
    }

    # B) Specific profile candidates
    $rawCandidates += ("aws://" + $ProfileName)
    $rawCandidates += $ProfileName

    # C) Hints from Config.SsoKeePassHints: a profile name containing the hint also tries 'aws://<hint>'.
    #    Not hard-coded here on purpose - these are customer names. They live in rds_bg_manager.settings.json, which is never committed.
    $probeNames = @($ProfileName, $rootProfile, $ssoSession) -join " "
    $hintCandidates = @()
    foreach ($hint in @($Global:Config.SsoKeePassHints)) {
        if ([string]::IsNullOrWhiteSpace($hint)) { continue }
        $hintText = ([string]$hint).Trim()
        $candidate = "aws://" + $hintText
        if ($probeNames -match ('(?i)' + [regex]::Escape($hintText)) -and $rawCandidates -notcontains $candidate) {
            $hintCandidates += $candidate
        }
    }
    # Two hints matching the same profile mean the hint list cannot tell the accounts apart. Automation must
    # not guess which customer's credentials to type, so it uses no hint at all (SEC-11 only sees one search).
    if ($NoPrompt -and $hintCandidates.Count -gt 1) {
        Write-Log "KeePass: $($hintCandidates.Count) hints match profile '$ProfileName' - hints skipped (ambiguous)" -ForegroundColor Yellow -NoConsole
        $hintCandidates = @()
    }
    $rawCandidates += $hintCandidates

    # Deduplicate while preserving order
    $candidates = @()
    foreach ($c in $rawCandidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and $candidates -notcontains $c) {
            $candidates += $c
        }
    }

    # Check in KeePass which candidate returns entries
    foreach ($cand in $candidates) {
        try {
            $entries = Get-KPHLoginEntry -SearchTarget $cand
            if ($entries -and $entries.Count -gt 0) {
                $map[$ProfileName] = $cand
                # A hint is a guess, so it is remembered for this profile only. Caching it under the root profile
                # or the SSO session would hand the same entry to every sibling profile of that session.
                if ($hintCandidates -notcontains $cand) {
                    if ($rootProfile) { $map[$rootProfile] = $cand }
                    if ($ssoSession) { $map[$ssoSession] = $cand }
                }
                try {
                    $dir = Split-Path $mapFile -Parent
                    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                    $map | ConvertTo-Json | Set-Content -Path $mapFile -Encoding UTF8
                } catch { Write-RdsIgnored $_ }
                Write-Host "  [KEEPASS] Resolved target for '$ProfileName' -> '$cand'" -ForegroundColor Green
                return $cand
            }
        } catch { Write-RdsIgnored $_ }
    }

    if ($NoPrompt) { return $null }   # SSO automation asks nothing

    # 3. If not found, ask user once for SearchUrl in KeePass
    $defaultCandidate = if ($rootProfile -and $rootProfile -ne $ProfileName) { "aws://" + $rootProfile } else { "aws://" + $ProfileName }
    Write-Host ""
    Write-Host ("  [KEEPASS] Could not automatically find an entry for profile '" + $ProfileName + "'" + $(if ($rootProfile -and $rootProfile -ne $ProfileName) { " (root: '$rootProfile')" } else { "" }) + ".") -ForegroundColor Yellow
    Write-Host ("  Enter entry URL in KeePass database (e.g. '" + $defaultCandidate + "'):") -ForegroundColor Cyan
    $userUrl = Read-Host ("  KeePass URL [Enter = " + $defaultCandidate + "]")
    if ([string]::IsNullOrWhiteSpace($userUrl)) {
        $userUrl = $defaultCandidate
    } else {
        $userUrl = $userUrl.Trim()
    }

    $map[$ProfileName] = $userUrl
    if ($rootProfile) { $map[$rootProfile] = $userUrl }
    try {
        $dir = Split-Path $mapFile -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $map | ConvertTo-Json | Set-Content -Path $mapFile -Encoding UTF8
    } catch { Write-RdsIgnored $_ }

    return $userUrl
}
function Get-BrowserExecutable {
    param([string]$BrowserName = "Chrome")
    if (-not $global:IsWindowsOS) { return $null }

    # 1. Rejestr App Paths (najbardziej niezawodna metoda w Windows)
    $regKey = switch ($BrowserName) {
        "Chrome"  { "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" }
        "Edge"    { "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe" }
        "Firefox" { "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\firefox.exe" }
    }
    if ($regKey -and (Test-Path $regKey)) {
        try {
            $regPath = (Get-ItemProperty -Path $regKey -ErrorAction SilentlyContinue).'(default)'
            if ($regPath -and (Test-Path $regPath)) { return $regPath }
        } catch { Write-RdsIgnored $_ }
    }

    # 2. Standardowe katalogi instalacji
    $progFiles = $env:ProgramFiles
    $progFilesX86 = if (${env:ProgramFiles(x86)}) { ${env:ProgramFiles(x86)} } else { $env:ProgramFiles }   # 32-bit Windows has no (x86)
    $localApp = if ($env:LocalAppData) { $env:LocalAppData } else { $env:ProgramFiles }

    $candidates = switch ($BrowserName) {
        "Chrome" {
            @(
                (Join-Path $progFiles "Google\Chrome\Application\chrome.exe"),
                (Join-Path $progFilesX86 "Google\Chrome\Application\chrome.exe"),
                (Join-Path $localApp "Google\Chrome\Application\chrome.exe")
            )
        }
        "Edge" {
            @(
                (Join-Path $progFilesX86 "Microsoft\Edge\Application\msedge.exe"),
                (Join-Path $progFiles "Microsoft\Edge\Application\msedge.exe")
            )
        }
        "Firefox" {
            @(
                (Join-Path $progFiles "Mozilla Firefox\firefox.exe"),
                (Join-Path $progFilesX86 "Mozilla Firefox\firefox.exe")
            )
        }
    }

    foreach ($cand in $candidates) {
        if ($cand -and (Test-Path $cand)) { return $cand }
    }

    # PATH is not searched on purpose: the browser receives the credentials, so only registered/standard locations count.
    return $null
}

$script:cdpId = 0

function Send-CDPCommand {
    param(
        $WebSocket,
        [string]$Method,
        [hashtable]$Params = @{},
        [int]$TimeoutMs = 3000
    )
    if (-not $WebSocket -or $WebSocket.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
        return $null
    }

    if (-not $script:cdpId) { $script:cdpId = 0 }
    $script:cdpId++
    $currentId = $script:cdpId
    $msg = @{
        id     = $currentId
        method = $Method
        params = $Params
    } | ConvertTo-Json -Compress -Depth 10

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
    $segment = [ArraySegment[byte]]::new($bytes)

    $ctsSend = [System.Threading.CancellationTokenSource]::new(2000)
    try {
        $WebSocket.SendAsync($segment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $ctsSend.Token).Wait()
    } catch {
        return $null
    } finally {
        $ctsSend.Dispose()
    }

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (-not $WebSocket -or $WebSocket.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
            return $null
        }

        $rem = [int][Math]::Max(100, ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        $ctsRecv = [System.Threading.CancellationTokenSource]::new($rem)
        $buffer = [byte[]]::new(65536)
        $seg = [ArraySegment[byte]]::new($buffer)

        try {
            $recvTask = $WebSocket.ReceiveAsync($seg, $ctsRecv.Token)
            $recvTask.Wait()
            $received = $recvTask.Result

            if ($received.Count -gt 0) {
                $respText = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $received.Count)
                $parsed = $respText | ConvertFrom-Json
                if ($parsed -and $parsed.id -eq $currentId) {
                    return $parsed
                }
            }
        } catch {
            return $null
        } finally {
            $ctsRecv.Dispose()
        }
        Start-Sleep -Milliseconds 20
    }
    return $null
}

function Get-SsoDebuggerTargetList {
    <#
    .DESCRIPTION
    Raw DevTools target list, FLATTENED. Invoke-RestMethod emits a JSON array as ONE object, so
    @(Invoke-RestMethod ...) is an array holding one array: $_ in the pipeline is then the whole list
    and $_.type returns every type joined together ("browser_ui page service_worker ..."), which makes
    every filter match the wrong thing. The code that worked piped the result straight into
    Where-Object, which unrolls it; keep the unrolling explicit instead of relying on that.
    '/json' is the older alias of '/json/list' - try both rather than depend on one build's endpoint.
    #>
    param([int]$Port)
    $raw = $null
    foreach ($path in '/json/list', '/json') {
        try { $raw = Invoke-RestMethod -Uri ("http://127.0.0.1:" + $Port + $path) -TimeoutSec 2 -ErrorAction Stop } catch { $raw = $null }
        if ($raw) { break }
    }
    $out = @()
    foreach ($a in @($raw)) { foreach ($b in @($a)) { if ($null -ne $b) { $out += $b } } }
    return @($out)
}

function Get-SsoDebuggerTargets {
    <#
    .DESCRIPTION
    Attachable tabs from the DevTools target list. Chrome exposes its own UI widgets as targets of
    type 'page' too - the omnibox popup, DevTools itself, extension popups. Those never navigate to a
    login page, so attaching to one made every credential check refuse a host like
    'omnibox-popup.top-chrome'. Ordinary chrome:// pages (new tab, welcome) ARE kept: the window can
    start on one before it navigates, and credentials are guarded separately by Test-SsoActiveTabAllowed.
    #>
    param([int]$Port)
    return @(Get-SsoDebuggerTargetList -Port $Port | Where-Object {
        $_.type -eq 'page' -and $_.webSocketDebuggerUrl -and
        ("$($_.url)" -notmatch '^(devtools|chrome-extension|chrome-untrusted)://') -and
        ("$($_.url)" -notmatch '(?i)\.top-chrome')
    })
}

function Get-SsoTargetsSummary {
    # One line per DevTools target (type + url, truncated) - printed when no tab can be attached,
    # so the next run does not need another round of guessing.
    param([int]$Port)
    $tabs = @(Get-SsoDebuggerTargetList -Port $Port)
    if ($tabs.Count -eq 0) { return @('    (DevTools returned an empty target list)') }
    return @($tabs | ForEach-Object {
        $u = "$($_.url)"
        if ($u.Length -gt 90) { $u = $u.Substring(0, 90) + '...' }
        "    type=" + "$($_.type)" + " ws=" + [bool]$_.webSocketDebuggerUrl + " url=" + $u
    })
}

function Connect-ActiveTabWebSocket {
    param([int]$Port = 9222, [string[]]$AllowedHosts = @())
    try {
        $pages = @(Get-SsoDebuggerTargets -Port $Port)
        if ($pages.Count -eq 0) { return $null }

        # 1. a tab already on a host where credentials may be typed, 2. any other real web page,
        # 3. a blank tab, 4. whatever is left (a chrome:// start page that is about to navigate).
        $target = @($pages | Where-Object { Test-SsoUrlAllowed -Url $_.url -AllowedHosts $AllowedHosts } | Select-Object -First 1)[0]
        if (-not $target) { $target = @($pages | Where-Object { "$($_.url)" -match '^https?://' } | Select-Object -First 1)[0] }
        if (-not $target) { $target = @($pages | Where-Object { "$($_.url)" -eq 'about:blank' } | Select-Object -First 1)[0] }
        if (-not $target) { $target = $pages[0] }
        if (-not $target) { return $null }

        # Close the browser's own welcome / new-tab noise, never the tab we attached to.
        foreach ($p in $pages) {
            if ($p.id -ne $target.id -and ("$($p.title)" -match 'Welcome|First Run|Personalize|Tracking|New Tab')) {
                try { Invoke-RestMethod -Uri ("http://127.0.0.1:" + $Port + "/json/close/" + $p.id) -TimeoutSec 1 | Out-Null } catch { Write-RdsIgnored $_ }
            }
        }

        $ws = [System.Net.WebSockets.ClientWebSocket]::new()
        $cts = [System.Threading.CancellationTokenSource]::new(4000)
        $ws.ConnectAsync([Uri]$target.webSocketDebuggerUrl, $cts.Token).Wait()

        if ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            return @{ WebSocket = $ws; Page = $target }
        }
    } catch { Write-RdsIgnored $_ }
    return $null
}

function Test-SsoUrlAllowed {
    # SEC-1/SEC-2: decision made in PowerShell (not in page JS that the page can tamper with).
    # $true only for https and a host equal to / a subdomain of one of -AllowedHosts.
    param([string]$Url, [string[]]$AllowedHosts)
    $u = $null
    if (-not [Uri]::TryCreate("$Url", [UriKind]::Absolute, [ref]$u)) { return $false }
    if ($u.Scheme -ne 'https') { return $false }
    $h = $u.Host.ToLowerInvariant()
    foreach ($a in @($AllowedHosts)) {
        $a = "$a".Trim().ToLowerInvariant()
        if (-not $a) { continue }
        if ($a.StartsWith('*.')) { if ($h.EndsWith($a.Substring(1))) { return $true } }
        elseif ($h -eq $a) { return $true }
    }
    return $false
}

function Test-SsoHostEntry {
    # SEC2-5: an allowed-host entry is a host with at least two labels ('login.example.com') or '*.example.com'.
    # No scheme, port, path or single label - such an entry would allow far more than the one page meant.
    param([string]$Entry)
    return ([string]$Entry -cmatch '^(\*\.)?[a-z0-9-]+(\.[a-z0-9-]+)+$')
}

function Test-AwsOwnedHost {
    # SEC2-6: hosts that belong to AWS (access portal and sign-in), for the sso_start_url check.
    param([string]$HostName)
    return ([string]$HostName -match '(^|\.)(awsapps\.com|amazonaws\.com|aws\.amazon\.com)$')
}

function Get-SsoExpectedHost {
    # Exact host of the sso_start_url of the profile's SSO session (null when unknown).
    param([string]$ProfileName)
    try {
        $cfg = if ($global:AWSConfigDataCache) { $global:AWSConfigDataCache } else { Get-AWSConfigData }
        $sess = Get-ProfileSSOSession -ProfileName $ProfileName
        if ($sess -and $cfg.SsoSessions -and $cfg.SsoSessions.ContainsKey($sess) -and $cfg.SsoSessions[$sess].StartUrl) {
            $u = $null
            if ([Uri]::TryCreate([string]$cfg.SsoSessions[$sess].StartUrl, [UriKind]::Absolute, [ref]$u) -and $u.Scheme -eq 'https') { return $u.Host.ToLowerInvariant() }
        }
    } catch { Write-RdsIgnored $_ }
    return $null
}

function Get-SsoActiveTabUrl {
    # CURRENT url of the automated tab, read from the DevTools target list ($null when unreadable).
    # Retried: during a navigation the target can be missing from one listing and back in the next,
    # and a single miss used to refuse a correct login page.
    param([int]$Port, [string]$PageId, [int]$Attempts = 3)
    for ($i = 0; $i -lt [Math]::Max(1, $Attempts); $i++) {
        if ($i -gt 0) { Start-Sleep -Milliseconds 250 }
        $tab = @(Get-SsoDebuggerTargets -Port $Port | Where-Object { $_.id -eq $PageId })[0]
        if ($tab -and "$($tab.url)") { return [string]$tab.url }
    }
    return $null
}

function Write-SsoBlockedHint {
    # Says WHERE the page was when SEC-1 refused to type, and how to allow it. Without this the refusal
    # is indistinguishable from a broken tool (the host is the one thing the user has to act on).
    param([string]$Url, [string[]]$AllowedHosts, [switch]$First)
    $h = $null
    if ($Url) { $u = $null; if ([Uri]::TryCreate("$Url", [UriKind]::Absolute, [ref]$u)) { $h = $u.Host.ToLowerInvariant() } }
    if ($h) {
        Write-Host ("  [BLOCKED] Credentials NOT typed: '" + $h + "' is not an allowed https login host.") -ForegroundColor Red
    } else {
        Write-Host "  [BLOCKED] Credentials NOT typed: the tab url could not be read from DevTools." -ForegroundColor Red
    }
    # Also to the log file: the console message scrolls away, and this host is the one thing the user
    # has to copy into the config.
    if ($h) { Write-Log ("SSO automation BLOCKED: login page host '" + $h + "' is not allowed (allowed: " + (@($AllowedHosts) -join ', ') + ")") -NoConsole }
    if (-not $First) { return }
    Write-Host ("            Allowed: " + (@($AllowedHosts) -join ', ')) -ForegroundColor DarkGray
    if ($h) {
        Write-Host ("            Host: " + $h) -ForegroundColor Yellow
        Write-Host "            If this is really your company login page, add its exact host to SsoAllowedHosts in rds_bg_manager.config.psd1 (check the address first)." -ForegroundColor Yellow
    }
}

function Test-SsoActiveTabAllowed {
    # Reads the CURRENT url of the automated tab from the DevTools /json list right before typing.
    param([int]$Port, [string]$PageId, [string[]]$AllowedHosts)
    $url = Get-SsoActiveTabUrl -Port $Port -PageId $PageId
    if (-not $url) { return $false }
    return (Test-SsoUrlAllowed -Url $url -AllowedHosts $AllowedHosts)
}

