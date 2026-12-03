function Start-AutomatedBrowserSSO {
    param(
        [Parameter(Mandatory=$true)][string]$StartUrl,
        [Parameter(Mandatory=$true)][PSCustomObject]$Credentials,
        [Parameter(Mandatory=$false)][string]$TargetBrowser = "Chrome",
        # F3 (access portal): log in, then LEAVE the window open for the user (also when the automation does not finish)
        [switch]$KeepOpen,
        # Optional AWS portal URL (sso_start_url) to navigate to when keeping/minimizing the window after CLI login (replaces dead 127.0.0.1 callback page)
        [Parameter(Mandatory=$false)][string]$PostLoginUrl = '',
        [Parameter(Mandatory=$false)][int]$Port = 0,   # 0 = the browser picks a free port (no clash with another debug session)
        # Hosts (exact, or *.host for subdomains; https only) where login, password and TOTP may be typed
        [Parameter(Mandatory=$false)][string[]]$AllowedHosts = @('*.awsapps.com', 'signin.aws', '*.signin.aws', 'signin.aws.amazon.com', '*.microsoftonline.com', 'login.microsoft.com', 'login.live.com')
    )

    $resolvedBrowser = $TargetBrowser
    $browserExe = Get-BrowserExecutable -BrowserName $resolvedBrowser
    if (-not $browserExe) {
        $other = if ($resolvedBrowser -eq "Chrome") { "Edge" } else { "Chrome" }
        Write-Host ("  [WARNING] " + $resolvedBrowser + " was not found. Attempting to use " + $other + "...") -ForegroundColor Yellow
        $resolvedBrowser = $other
        $browserExe = Get-BrowserExecutable -BrowserName $other
    }

    if (-not $browserExe) {
        Write-Host ("  [ERROR] Browser executable not found: " + $resolvedBrowser) -ForegroundColor Red
        return $false
    }

    Write-Host ("  [CDP] Selected browser: " + $resolvedBrowser + " (" + $browserExe + ")") -ForegroundColor Cyan

    # Temporary profile in Incognito mode with full Windows identity isolation (CloudAP / PRT)
    # Leftovers of earlier runs (window left open for manual login, crash)
    try {
        Get-ChildItem -Path $env:TEMP -Directory -Filter 'browser_sso_clean_*' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    } catch { Write-RdsIgnored $_ }
    $uniqueId = [Guid]::NewGuid().ToString("N")
    $tempDir = Join-Path $env:TEMP ("browser_sso_clean_" + $uniqueId)
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    $privateFlag = if ($resolvedBrowser -eq "Edge") { "--inprivate" } else { "--incognito" }

    $browserArgs = @(
        ("--remote-debugging-port=" + $Port),
        ('--user-data-dir="' + $tempDir + '"'),
        $privateFlag,
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-fre",
        "--edge-fre-suppression",
        "--no-service-autorun",
        "--disable-extensions",
        "--disable-sync",
        "--disable-features=CloudApAuth,CloudApAuthAttachAsHeader,msImplicitSignIn,msEdgeSingleSignOn,msEdgeSync,msHub,msEdgeHub,msEdgeSidebarV2,OptimizationHints",
        "--auth-server-allowlist=_",
        "--auth-schemes=basic,digest",
        "--disable-background-networking",
        "--window-size=1280,900",
        "--new-window",
        $StartUrl
    )

    $passkey = New-SsoPasskeyState
    $proc = Start-Process -FilePath $browserExe -ArgumentList $browserArgs -PassThru
    Start-Sleep -Seconds 2

    if ($Port -le 0) {
        # The browser writes the port it chose to <profile>\DevToolsActivePort (first line)
        $portFile = Join-Path $tempDir "DevToolsActivePort"
        for ($i = 0; $i -lt 30 -and -not (Test-Path $portFile); $i++) { Start-Sleep -Milliseconds 500 }
        try { $Port = [int](@(Get-Content -Path $portFile -ErrorAction Stop)[0]) } catch { $Port = 0 }
    }

    # Connect CDP to login tab
    $conn = $null
    for ($i = 0; $i -lt 25; $i++) {
        $conn = Connect-ActiveTabWebSocket -Port $Port -AllowedHosts $AllowedHosts
        if ($conn) { break }
        Start-Sleep -Milliseconds 500
    }

    if (-not $conn) {
        Write-Host ("  [ERROR] Failed to connect to CDP port (" + $Port + ") for " + $resolvedBrowser + ".") -ForegroundColor Red
        Write-Host "          DevTools targets seen:" -ForegroundColor DarkGray
        foreach ($line in @(Get-SsoTargetsSummary -Port $Port)) { Write-Host $line -ForegroundColor DarkGray }
        Write-Log ("SSO automation: no attachable tab on CDP port " + $Port + " - targets: " + ((@(Get-SsoTargetsSummary -Port $Port) | ForEach-Object { $_.Trim() }) -join ' | ')) -NoConsole
        $proc = Resolve-SsoBrowserProcess -Process $proc -ProfileId $uniqueId
        try { if ($proc -and -not $proc.HasExited) { $proc.Kill() } } catch { Write-RdsIgnored $_ }
        try { Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
        return $false
    }

    $ws = $conn.WebSocket
    $activePage = $conn.Page
    Write-Host ("  [CDP] Connected to tab: " + $activePage.title) -ForegroundColor Green
    Write-Host "  [CDP] Starting automated SSO login (ADFS / Entra ID / AWS)..." -ForegroundColor Cyan

    $maxSeconds = 90
    $startTime = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $lastOtpCode = ""
    $lastPrintedState = ""
    $errCount = 0
    $otpTries = 0
    $reconnectShown = $false
    $loginSucceeded = $false
    $endReason = ''   # for the log

    # Injected first into every script: nothing is read or typed outside https on an allowed host.
    $hostsJson = ConvertTo-Json -InputObject @($AllowedHosts | ForEach-Object { "$_".Trim().ToLower() } | Where-Object { $_ }) -Compress
    $jsGuard = '    { const ok = ' + $hostsJson + '; const h = location.hostname.toLowerCase(); if (location.protocol !== "https:" || !ok.some(a => h === a || h.endsWith("." + a))) return "ORIGIN_DENIED:" + h; }'
    $originDenied = {
        param($r)
        $v = $null
        try { $v = $r.result.result.value } catch { Write-RdsIgnored $_ }
        if ("$v" -like 'ORIGIN_DENIED:*') {
            Write-Host ("  [BLOCKED] Credentials NOT typed: '" + "$v".Substring(14) + "' is not an allowed login host.") -ForegroundColor Red
        }
    }

    $tabAllowed = {
        $ok = Test-SsoActiveTabAllowed -Port $Port -PageId $activePage.id -AllowedHosts $AllowedHosts
        if ($ok) { $script:SsoBlockedCount = 0 }   # count CONSECUTIVE refusals, not refusals in total
        return $ok
    }
    # The SEC-1 refusal used to say nothing about WHERE the page was, so a missing company login host
    # looked like a broken tool and the loop retried the same page until the timeout. Name the host,
    # name the fix, and stop after a few refusals so the caller falls back to manual login.
    $script:SsoBlockedCount = 0
    $tabBlocked = {
        $script:SsoBlockedCount++
        Write-SsoBlockedHint -Url (Get-SsoActiveTabUrl -Port $Port -PageId $activePage.id) -AllowedHosts $AllowedHosts -First:($script:SsoBlockedCount -eq 1)
        Start-Sleep -Seconds 2
    }

    try {
        while (([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $startTime) -lt $maxSeconds) {
            $proc = Resolve-SsoBrowserProcess -Process $proc -ProfileId $uniqueId
            if ($proc -and $proc.HasExited) {
                Write-Host "  [CDP] Browser window was closed." -ForegroundColor Yellow
                $endReason = 'the browser window was closed'
                break
            }
            try {
                if ([Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq 'Escape') {
                    Write-Host "  [CDP] ESC - automation stopped." -ForegroundColor Yellow
                    $endReason = 'ESC'
                    break
                }
            } catch { Write-RdsIgnored $_ }

            # Passkey window of Windows: pick the line chosen in Settings; a touch or a QR scan needs more time (once, 270 s from now)
            if ((Invoke-SsoPasskeyStep -State $passkey -AllowedHosts $AllowedHosts) -and -not $passkey.Extended) {
                $passkey.Extended = $true
                $maxSeconds = [int]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $startTime) + 270
            }
            if (Test-SsoPasskeyOpen -State $passkey -GetUrl { Get-SsoActiveTabUrl -Port $Port -PageId $activePage.id -Attempts 1 }) {
                Start-Sleep -Milliseconds 400
                continue
            }

            # Refusing to type on the same page over and over gets nowhere: hand the window to the user.
            if ($script:SsoBlockedCount -ge 4) {
                Write-Host "  [CDP] Automation stopped: the login page stayed on a host where credentials must not be typed." -ForegroundColor Yellow
                Write-Host "        Finish the login yourself in the open browser window (the tool waits for the session)." -ForegroundColor Yellow
                $endReason = 'login host not allowed'
                break
            }

            if (-not $ws -or $ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
                if (-not $reconnectShown) { Write-Host "  [CDP] Reconnecting after context change..." -ForegroundColor Gray; $reconnectShown = $true }
                $newConn = Connect-ActiveTabWebSocket -Port $Port -AllowedHosts $AllowedHosts
                if ($newConn) {
                    if ($ws -and $ws -ne $newConn.WebSocket) { try { $ws.Dispose() } catch { Write-RdsIgnored $_ } }
                    $ws = $newConn.WebSocket
                    $activePage = $newConn.Page
                }
                Start-Sleep -Milliseconds 400
                continue
            }

            $loginJson = ConvertTo-JsStringLiteral -Text ([string]$Credentials.Login)
            $hasTotp = if ($Credentials.TotpSecret) { "true" } else { "false" }
            # 3b (F3 only): the access portal itself is the goal - signed in = tab title 'Accounts | AWS access portal' (the portal has its own search box, so inputs cannot be used) and no password field
            $portalJs = ''
            if ($KeepOpen) {
                $portalJs = (@(
                    '    if (location.pathname.startsWith("/start") && /^(Accounts|Applications|Konta|Aplikacje)\s*\|\s*AWS access portal/i.test(document.title) && !Array.from(document.querySelectorAll("input[type=password]")).some(i => isVisible(i))) {',
                    '        return "SUCCESS";',
                    '    }'
                ) -join "`n")
            }
            $jsCheck = @(
                '(() => {',
                # Last hop: the local callback of 'aws sso login' (http://127.0.0.1:<port>/oauth/callback). Nothing is typed there, only the result is read.
                '    if (/^(127\.0\.0\.1|localhost|\[::1\])$/.test(location.hostname) && location.pathname.startsWith("/oauth/callback")) {',
                '        const t = document.body ? document.body.innerText : "";',
                '        return /credentials have been shared|you can now close/i.test(t) ? "SUCCESS" : "WAITING: AWS CLI callback";',
                '    }',
                $jsGuard,
                '    if (document.readyState === "loading") { return "WAITING: Loading page..."; }',
                '    const url = window.location.href;',
                '    const bodyText = document.body ? document.body.innerText : "";',
                ('    const expUser = (' + $loginJson + ' || "").trim().toLowerCase();'),
                ('    const hasTotpKey = ' + $hasTotp + ';'),
                '    ',
                '    const isVisible = (el) => {',
                '        if (!el) return false;',
                '        const style = window.getComputedStyle(el);',
                '        if (style.display === "none" || style.visibility === "hidden" || style.opacity === "0") return false;',
                '        if (el.offsetParent === null && style.position !== "fixed") return false;',
                '        const rect = el.getBoundingClientRect();',
                '        if (rect.width <= 0 && rect.height <= 0) return false;',
                '        return true;',
                '    };',
                '    const trigger = (target) => {',
                '        if (!target) return;',
                '        try { target.focus(); } catch(e){}',
                '        try { target.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true })); } catch(e){}',
                '        try { target.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true })); } catch(e){}',
                '        try { target.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true })); } catch(e){}',
                '        try { target.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true })); } catch(e){}',
                '        try { target.click(); } catch(e){}',
                '    };',
                '    ',
                '    // 1. AWS Device Code screen: Confirm and continue',
                '    const confirmBtn = document.querySelector("#cli_verification_btn, button[type=\"submit\"]");',
                '    if (confirmBtn && isVisible(confirmBtn) && /confirm|potwierd/i.test(confirmBtn.innerText)) {',
                '        confirmBtn.click();',
                '        return "CLICKED_CONFIRM";',
                '    }',
                '    ',
                '    // 2. AWS Consent screen: Allow / Allow access (CloudScape UI)',
                '    const findButtons = (root) => {',
                '        let list = Array.from(root.querySelectorAll("button, input[type=\"submit\"], [role=\"button\"], a.awsui_button, awsui-button, [data-testid*=\"allow\"], [data-testid*=\"consent\"]"));',
                '        try {',
                '            const all = root.querySelectorAll("*");',
                '            for (const el of all) {',
                '                if (el.shadowRoot) list = list.concat(findButtons(el.shadowRoot));',
                '            }',
                '        } catch(e){}',
                '        return list;',
                '    };',
                '    const allButtons = findButtons(document);',
                '    let allowBtn = allButtons.find(b => {',
                '        if (!isVisible(b)) return false;',
                '        const testId = (b.getAttribute("data-testid") || "").toLowerCase();',
                '        if (testId.includes("allow") && !testId.includes("deny")) return true;',
                '        const txt = (b.innerText || b.textContent || b.value || "").trim().toLowerCase();',
                '        if (txt.includes("deny") || txt.includes("odmow") || txt.includes("odmów") || txt.includes("detail")) return false;',
                '        return txt === "allow access" || txt === "allow" || txt === "zezwól na dostęp" || txt === "zezwól" || /allow access|zezwól na dostęp/i.test(txt);',
                '    });',
                '    if (!allowBtn) {',
                '        allowBtn = allButtons.find(b => {',
                '            if (!isVisible(b)) return false;',
                '            const txt = (b.innerText || b.textContent || b.value || "").trim().toLowerCase();',
                '            if (txt.includes("deny") || txt.includes("odmow") || txt.includes("odmów") || txt.includes("detail")) return false;',
                '            return /allow|zezw/i.test(txt);',
                '        });',
                '    }',
                '    if (allowBtn) {',
                '        try { allowBtn.scrollIntoView({ behavior: "instant", block: "center" }); } catch(e){}',
                '        allowBtn.focus();',
                '        const trigger = (target) => {',
                '            if (!target) return;',
                '            try { target.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true })); } catch(e){}',
                '            try { target.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true })); } catch(e){}',
                '            try { target.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true })); } catch(e){}',
                '            try { target.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true })); } catch(e){}',
                '            try { target.click(); } catch(e){}',
                '        };',
                '        trigger(allowBtn);',
                '        const innerBtn = allowBtn.querySelector("button");',
                '        if (innerBtn) { trigger(innerBtn); }',
                '        const parentBtn = allowBtn.closest("button");',
                '        if (parentBtn && parentBtn !== allowBtn) { trigger(parentBtn); }',
                '        return "CLICKED_ALLOW";',
                '    }',
                '    ',
                '    // 3. AWS Success',
                '    if (/credentials have been shared/i.test(bodyText) || (/request approved|authentication complete|all set|you can now close|zamknąć tę kartę|sukces|zatwierdz/i.test(bodyText) && !allowBtn)) {',
                '        return "SUCCESS";',
                '    }',
                '    ',
                $portalJs,
                '    // 4. Microsoft: Stay signed in screen (KMSI)',
                '    const kmsiBtn = document.querySelector("#idBtn_Back");',   # "No": do not stay signed in
                '    if (kmsiBtn && isVisible(kmsiBtn) && /stay signed|nie wylogowuj|zmniejsz|reduce/i.test(bodyText)) {',
                '        kmsiBtn.click();',
                '        return "CLICKED_KMSI";',
                '    }',
                '    ',
                '    // 5. Check for login errors',
                '    const errEl = document.querySelector("#errorText, #errorMessage, #usernameError, #passwordError, div[role=\"alert\"], .alert-error");',
                '    if (errEl && isVisible(errEl) && errEl.innerText.trim().length > 0) {',
                '        const errTxt = errEl.innerText.trim().replace(/\\s+/g, " ");',
                '        if (/incorrect|bledny|błędny|not exist|nie istnieje|lock|zablokow/i.test(errTxt)) {',
                '            return "AUTH_ERROR: " + errTxt.substring(0, 100);',
                '        }',
                '    }',
                '    ',
                '    // 6. Microsoft Account Picker',
                '    const otherTile = document.querySelector("#otherTile, div[data-test-id=\"otherTile\"], #otherTileText");',
                '    if (otherTile && isVisible(otherTile)) {',
                '        const tiles = document.querySelectorAll(".tile, div[role=\"button\"], div[data-test-id=\"accountTile\"]");',
                '        let matchedTile = null;',
                '        for (const t of tiles) {',
                '            if (isVisible(t) && t.innerText && t.innerText.toLowerCase().includes(expUser)) {',
                '                matchedTile = t;',
                '                break;',
                '            }',
                '        }',
                '        if (matchedTile) {',
                '            matchedTile.click();',
                '            return "CLICKED_ACCOUNT_TILE";',
                '        }',
                '        otherTile.click();',
                '        return "CLICKED_OTHER_ACCOUNT";',
                '    }',
                '    ',
                '// 7. MFA / TOTP Code (AWS CloudScape / Entra ID / ADFS)',
                'const findOtpInput = () => {',
                '    const std = document.querySelector("input#idTxtBx_SAOTCC_OTC, input#verificationCodeInput, input#vipOtcInput, input#totpInput, input[name=\"VerificationCode\" i], input[name=\"Passcode\" i], input[name=\"otc\" i], input[name=\"otp\" i], input#awsui-input-2, input[placeholder*=\"code\" i], input[placeholder*=\"kod\" i], input[aria-label*=\"code\" i], input[aria-label*=\"kod\" i]");',
                '    if (std && isVisible(std)) return std;',
                '    const awsOtp = Array.from(document.querySelectorAll("input.awsui-input, input[type=\"text\"], input[inputmode=\"numeric\"], input[type=\"tel\"]")).find(el => {',
                '        if (!isVisible(el)) return false;',
                '        if (el.type === "password" || el.type === "hidden" || el.type === "checkbox") return false;',
                '        const ph = (el.placeholder || "").toLowerCase();',
                '        const aria = (el.getAttribute("aria-label") || "").toLowerCase();',
                '        const name = (el.name || "").toLowerCase();',
                '        if (ph.includes("code") || ph.includes("kod") || aria.includes("code") || aria.includes("kod") || name.includes("otp") || name.includes("mfa")) return true;',
                '        const container = el.closest("form, div");',
                '        const text = (container ? container.innerText : "").toLowerCase();',
                '        return text.includes("enter code") || text.includes("verification code") || text.includes("kod weryfikacyjny") || text.includes("authenticator") || text.includes("mfa");',
                '    });',
                '    return awsOtp || null;',
                '};',
                'const otpInput = findOtpInput();',
                'if (otpInput) {',
                '    return "NEED_OTP";',
                '}',
                '    ',
                '// 8. Alternative MFA option on Microsoft (only if TOTP secret available)',
                'if (hasTotpKey) {',
                '    const altMfa = document.querySelector("#idA_SAOTCS_ProofUp, #signInAnotherWay");',
                '    if (altMfa && isVisible(altMfa) && /another way|inna metoda|nie mog/i.test(altMfa.innerText)) {',
                '        altMfa.click();',
                '        return "CLICKED_ALT_MFA";',
                '    }',
                '    const codeOption = document.querySelector("div[data-value=\"PhoneAppOTP\"], div[data-value=\"OneWaySMS\"]");',
                '    if (codeOption && isVisible(codeOption)) {',
                '        codeOption.click();',
                '        return "SELECTED_CODE_MFA";',
                '    }',
                '} else {',
                '    if (/approve a request|zatwierd.*aplikacj|check your mobile/i.test(bodyText)) {',
                '        return "WAITING_FOR_MOBILE_MFA";',
                '    }',
                '}',
                '    ',
                '// 9. Login form elements (Entra ID, ADFS, AWS Native CloudScape)',
                'const findUserInput = () => {',
                '    const ms = document.querySelector("input#i0116, input[name=\"loginfmt\"], input[type=\"email\"], input[placeholder*=\"@\"]");',
                '    if (ms && isVisible(ms)) return ms;',
                '    const adfs = document.querySelector("input#userNameInput, input[name=\"UserName\"]");',
                '    if (adfs && isVisible(adfs)) return adfs;',
                '    const direct = document.querySelector("input#awsui-input-0, input[name=\"username\" i], input[name=\"login\" i], input[placeholder*=\"username\" i], input[placeholder*=\"login\" i]");',
                '    if (direct && isVisible(direct)) return direct;',
                '    const fallback = Array.from(document.querySelectorAll("input.awsui-input, input[type=\"text\"]")).find(el => {',
                '        if (!isVisible(el)) return false;',
                '        if (el.type === "password" || el.type === "hidden" || el.type === "checkbox" || el.type === "radio") return false;',
                '        const ph = (el.placeholder || "").toLowerCase();',
                '        const aria = (el.getAttribute("aria-label") || "").toLowerCase();',
                '        if (ph.includes("code") || ph.includes("kod") || ph.includes("search") || aria.includes("code") || aria.includes("kod") || aria.includes("search")) return false;',
                '        return true;',
                '    });',
                '    return fallback || null;',
                '};',
                'const findPassInput = () => {',
                '    const p = document.querySelector("input#i0118, input#passwordInput, input[name=\"passwd\" i], input[name=\"Password\" i], input[type=\"password\"]");',
                '    if (p && isVisible(p)) return p;',
                '    return null;',
                '};',
                '    ',
                'const curUserInput = findUserInput();',
                'const curPassInput = findPassInput();',
                '    ',
                '// Combined form (both fields visible - e.g. ADFS or combined AWS screens)',
                'if (curUserInput && curPassInput && isVisible(curUserInput) && isVisible(curPassInput)) {',
                '    const curUser = (curUserInput.value || "").trim().toLowerCase();',
                '    const curPass = curPassInput.value || "";',
                '    if (curUser !== expUser || curPass.length === 0) {',
                '        return "NEED_CREDENTIALS";',
                '    }',
                '}',
                '    ',
                '// Username step (username visible, password hidden/absent - e.g. Entra ID or AWS Sign In step 1)',
                'if (curUserInput && (!curPassInput || !isVisible(curPassInput))) {',
                '    const curUser = (curUserInput.value || "").trim().toLowerCase();',
                '    if (curUser !== expUser) {',
                '        return "NEED_LOGIN";',
                '    } else {',
                '        const nextBtn = document.querySelector("#idSIButton9, #submitButton, button[type=\"submit\"], input[type=\"submit\"], .awsui-button[variant=\"primary\"], button.awsui_variant-primary") ||',
                '                        Array.from(document.querySelectorAll("button, input[type=\"submit\"]")).find(b => isVisible(b) && /next|dalej|sign in|zaloguj|submit/i.test((b.innerText || b.value || "").trim()));',
                '        if (nextBtn && isVisible(nextBtn)) {',
                '            trigger(nextBtn);',
                '            return "CLICKED_NEXT";',
                '        }',
                '    }',
                '}',
                '    ',
                '// Check if different user is displayed on AWS Sign In password screen',
                'if (curPassInput && bodyText.includes("not you?")) {',
                '    if (expUser && !bodyText.toLowerCase().includes(expUser)) {',
                '        const notYouLink = Array.from(document.querySelectorAll("a, button, [role=\"button\"]")).find(el => isVisible(el) && /not you/i.test(el.innerText || ""));',
                '        if (notYouLink) {',
                '            trigger(notYouLink);',
                '            return "CLICKED_NOT_YOU";',
                '        }',
                '    }',
                '}',
                '    ',
                '// Password step (password visible, username hidden/absent - e.g. Entra ID step 2 or AWS Sign In step 2)',
                'if (curPassInput && (!curUserInput || !isVisible(curUserInput))) {',
                '    const curPass = curPassInput.value || "";',
                '    if (curPass.length === 0) {',
                '        return "NEED_PASSWORD";',
                '    } else {',
                '        const passBtn = document.querySelector("#idSIButton9, #submitButton, button[type=\"submit\"], input[type=\"submit\"], .awsui-button[variant=\"primary\"], button.awsui_variant-primary") ||',
                '                        Array.from(document.querySelectorAll("button, input[type=\"submit\"]")).find(b => isVisible(b) && /sign in|zaloguj|submit|next|dalej/i.test((b.innerText || b.value || "").trim()));',
                '        if (passBtn && isVisible(passBtn)) {',
                '            if (passBtn.disabled) passBtn.disabled = false;',
                '            trigger(passBtn);',
                '            return "CLICKED_NEXT";',
                '        }',
                '    }',
                '}',
                '    ',
                '    return "WAITING: " + (document.title ? document.title : url.substring(0, 45));',
                '})()'
            ) -join "`n"

            $res = Send-CDPCommand -WebSocket $ws -Method "Runtime.evaluate" -Params @{
                expression    = $jsCheck
                returnByValue = $true
                awaitPromise  = $true
            }

            $pageState = $null
            if ($res -and $res.result) {
                if ($res.result.exceptionDetails) {
                    $ex = $res.result.exceptionDetails
                    $desc = if ($ex.exception -and $ex.exception.description) { $ex.exception.description } else { $ex.text }
                    Write-Host ("  [CDP JS] " + $desc) -ForegroundColor Yellow
                }
                if ($res.result.result -and $res.result.result.value) {
                    $pageState = $res.result.result.value
                } elseif ($res.result.value) {
                    $pageState = $res.result.value
                }
            }

            if (-not $pageState) {
                $newConn = Connect-ActiveTabWebSocket -Port $Port -AllowedHosts $AllowedHosts
                if ($newConn) {
                    if ($newConn.Page.title -ne $activePage.title) {
                        Write-Host ("  [CDP] Tab updated: " + $newConn.Page.title) -ForegroundColor Gray
                        $activePage = $newConn.Page
                    }
                    if ($ws -and $ws -ne $newConn.WebSocket) { try { $ws.Dispose() } catch { Write-RdsIgnored $_ } }
                    $ws = $newConn.WebSocket
                }
                Start-Sleep -Milliseconds 400
                continue
            }

            if ($pageState -ne $lastPrintedState) {
                Write-Host ("  -> State: " + $pageState) -ForegroundColor Gray
                Write-Log ("SSO page: " + ("$pageState" -replace 'https?://\S*', '(url)')) -NoConsole   # a login url can hold a code
                $lastPrintedState = $pageState
            }

            if ($pageState -eq "CLICKED_CONFIRM") {
                Write-Host "  [OK] Clicked 'Confirm and continue'" -ForegroundColor Green
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "CLICKED_NOT_YOU") {
                Write-Host "  [INFO] Detected different user in AWS session. Clicked 'not you?' to switch to KeePass account..." -ForegroundColor Yellow
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "CLICKED_KMSI") {
                Write-Host "  [OK] Answered 'No' to 'Stay signed in' (KMSI)" -ForegroundColor Green
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "CLICKED_OTHER_ACCOUNT") {
                Write-Host "  [OK] Switched account list to 'Use another account'" -ForegroundColor Green
                Start-Sleep -Seconds 1
            }
            elseif ($pageState -eq "CLICKED_ACCOUNT_TILE") {
                Write-Host ("  [OK] Selected account from list: " + $Credentials.Login) -ForegroundColor Green
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "CLICKED_NEXT" -or $pageState -eq "CLICKED_ENTRA_NEXT") {
                Write-Host "  [OK] Advancing to next step..." -ForegroundColor Green
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "CLICKED_ALT_MFA" -or $pageState -eq "SELECTED_CODE_MFA") {
                Write-Host "  [INFO] Switching to TOTP code verification..." -ForegroundColor Cyan
                Start-Sleep -Seconds 1
            }
            elseif ($pageState -eq "WAITING_FOR_MOBILE_MFA") {
                Write-Host "  [INFO] Waiting for mobile Authenticator approval prompt..." -ForegroundColor Yellow
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -like "ORIGIN_DENIED:*") {
                $deniedHost = "$pageState".Substring(14)
                if ($deniedHost) {
                    Write-Host ("  [BLOCKED] '" + $deniedHost + "' is not an allowed login host - nothing is typed there.") -ForegroundColor Red
                    Write-Host ("            If this is your company login page, add '" + $deniedHost + "' to SsoAllowedHosts in rds_bg_manager.config.psd1 (exact host, check it first)") -ForegroundColor Yellow
                    Write-Host "            (or to the 'SSO-Origins' string field of the KeePass entry), or log in manually in the open window." -ForegroundColor Yellow
                }
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -like "AUTH_ERROR*") {
                $errCount++
                Write-Host ("  " + $pageState) -ForegroundColor Red
                if ($errCount -ge 2) {
                    Write-Host "  [WARNING] Login was rejected. Hint: complete login manually in the open window..." -ForegroundColor Yellow
                    Start-Sleep -Seconds 4
                } else {
                    Start-Sleep -Seconds 2
                }
            }
            elseif ($pageState -eq "NEED_ENTRA_LOGIN" -or $pageState -eq "NEED_LOGIN") {
                Write-Host ("  [INFO] Entering login from KeePass (" + $Credentials.Login + ")...") -ForegroundColor Cyan
                $loginJson = ConvertTo-JsStringLiteral -Text ([string]$Credentials.Login)
                $jsLogin = @(
                    '(() => {',
                    $jsGuard,
                    ('    const userVal = ' + $loginJson + ';'),
                    '    const trigger = (target) => {',
                    '        if (!target) return;',
                    '        try { target.focus(); } catch(e){}',
                    '        try { target.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.click(); } catch(e){}',
                    '    };',
                    '    let u = document.querySelector("input#i0116, input[name=\"loginfmt\"], input#userNameInput, input[name=\"UserName\"], input#awsui-input-0, input[name=\"username\" i], input[type=\"email\"]");',
                    '    if (!u) {',
                    '        u = Array.from(document.querySelectorAll("input.awsui-input, input[type=\"text\"]")).find(el => {',
                    '            if (el.type === "password" || el.type === "hidden" || el.type === "checkbox") return false;',
                    '            const ph = (el.placeholder || "").toLowerCase();',
                    '            const aria = (el.getAttribute("aria-label") || "").toLowerCase();',
                    '            return !ph.includes("code") && !ph.includes("kod") && !ph.includes("search") && !aria.includes("code") && !aria.includes("search");',
                    '        });',
                    '    }',
                    '    if (u) {',
                    '        u.focus();',
                    '        try { u.select(); document.execCommand("selectAll", false, null); document.execCommand("delete", false, null); } catch(e){}',
                    '        try { document.execCommand("insertText", false, userVal); } catch(e){}',
                    '        if (u.value !== userVal) {',
                    '            u.value = userVal;',
                    '            try {',
                    '                const s = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");',
                    '                if (s && s.set) { s.set.call(u, userVal); }',
                    '            } catch(e){}',
                    '        }',
                    '        u.dispatchEvent(new Event("input", { bubbles: true }));',
                    '        u.dispatchEvent(new Event("change", { bubbles: true }));',
                    '        setTimeout(() => {',
                    '            const btn = document.querySelector("#idSIButton9, #submitButton, button[type=\"submit\"], input[type=\"submit\"], .awsui-button[variant=\"primary\"], button.awsui_variant-primary") ||',
                    '                        Array.from(document.querySelectorAll("button, input[type=\"submit\"]")).find(b => /next|dalej|sign in|zaloguj|submit/i.test((b.innerText || b.value || "").trim()));',
                    '            if (btn) {',
                    '                if (btn.disabled) { btn.disabled = false; }',
                    '                trigger(btn);',
                    '            }',
                    '        }, 350);',
                    '        return true;',
                    '    }',
                    '    return false;',
                    '})()'
                ) -join "`n"
                if (& $tabAllowed) {
                    & $originDenied (Send-CDPCommand -WebSocket $ws -Method "Runtime.evaluate" -Params @{ expression = $jsLogin; returnByValue = $true })
                } else { & $tabBlocked }
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "NEED_ADFS_CREDENTIALS" -or $pageState -eq "NEED_CREDENTIALS") {
                Write-Host ("  [INFO] Entering credentials from KeePass (Login: " + $Credentials.Login + ")...") -ForegroundColor Cyan

                $loginJson = ConvertTo-JsStringLiteral -Text ([string]$Credentials.Login)
                $passJson = ConvertTo-JsStringLiteral -Text ([string]$Credentials.Password)
                $jsCreds = @(
                    '(() => {',
                    $jsGuard,
                    ('    const userVal = ' + $loginJson + ';'),
                    ('    const passVal = ' + $passJson + ';'),
                    '    const trigger = (target) => {',
                    '        if (!target) return;',
                    '        try { target.focus(); } catch(e){}',
                    '        try { target.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.click(); } catch(e){}',
                    '    };',
                    '    let u = document.querySelector("input#userNameInput, input#i0116, input[name=\"UserName\"], input[name=\"loginfmt\"], input#awsui-input-0, input[name=\"username\" i], input[type=\"email\"]");',
                    '    if (!u) {',
                    '        u = Array.from(document.querySelectorAll("input.awsui-input, input[type=\"text\"]")).find(el => {',
                    '            if (el.type === "password" || el.type === "hidden" || el.type === "checkbox") return false;',
                    '            const ph = (el.placeholder || "").toLowerCase();',
                    '            return !ph.includes("code") && !ph.includes("kod") && !ph.includes("search");',
                    '        });',
                    '    }',
                    '    const p = document.querySelector("input#passwordInput, input#i0118, input[name=\"Password\"], input[name=\"passwd\"], input[type=\"password\"]");',
                    '    const setField = (el, val) => {',
                    '        if (!el) return;',
                    '        el.focus();',
                    '        try { el.select(); document.execCommand("selectAll", false, null); document.execCommand("delete", false, null); } catch(e){}',
                    '        try { document.execCommand("insertText", false, val); } catch(e){}',
                    '        if (el.value !== val) {',
                    '            el.value = val;',
                    '            const s = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");',
                    '            if (s && s.set) { s.set.call(el, val); }',
                    '        }',
                    '        el.dispatchEvent(new Event("input", { bubbles: true }));',
                    '        el.dispatchEvent(new Event("change", { bubbles: true }));',
                    '    };',
                    '    setField(u, userVal);',
                    '    setField(p, passVal);',
                    '    setTimeout(() => {',
                    '        const btn = document.querySelector("#submitButton, #idSIButton9, button[type=\"submit\"], input[type=\"submit\"], .awsui-button[variant=\"primary\"], button.awsui_variant-primary") ||',
                    '                    Array.from(document.querySelectorAll("button, input[type=\"submit\"]")).find(b => /submit|sign in|zaloguj|next|dalej/i.test((b.innerText || b.value || "").trim()));',
                    '        if (btn) {',
                    '            if (btn.disabled) { btn.disabled = false; }',
                    '            trigger(btn);',
                    '            return;',
                    '        }',
                    '        if (window.Login && typeof window.Login.submitLoginRequest === "function") {',
                    '            try { window.Login.submitLoginRequest(); return; } catch(e){}',
                    '        }',
                    '        const form = document.querySelector("form#loginForm, form");',
                    '        if (form) { try { form.submit(); } catch(e){} }',
                    '    }, 400);',
                    '    return true;',
                    '})()'
                ) -join "`n"
                if (& $tabAllowed) {
                    & $originDenied (Send-CDPCommand -WebSocket $ws -Method "Runtime.evaluate" -Params @{ expression = $jsCreds; returnByValue = $true })
                } else { & $tabBlocked }
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "NEED_ENTRA_PASSWORD" -or $pageState -eq "NEED_PASSWORD") {
                Write-Host "  [INFO] Entering password from KeePass..." -ForegroundColor Cyan

                $passJson = ConvertTo-JsStringLiteral -Text ([string]$Credentials.Password)
                $jsPass = @(
                    '(() => {',
                    $jsGuard,
                    ('    const passVal = ' + $passJson + ';'),
                    '    const trigger = (target) => {',
                    '        if (!target) return;',
                    '        try { target.focus(); } catch(e){}',
                    '        try { target.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true })); } catch(e){}',
                    '        try { target.click(); } catch(e){}',
                    '    };',
                    '    const p = document.querySelector("input#i0118, input#passwordInput, input[name=\"passwd\"], input[name=\"Password\"], input[type=\"password\"]");',
                    '    if (p) {',
                    '        p.focus();',
                    '        try { p.select(); document.execCommand("selectAll", false, null); document.execCommand("delete", false, null); } catch(e){}',
                    '        try { document.execCommand("insertText", false, passVal); } catch(e){}',
                    '        if (p.value !== passVal) {',
                    '            p.value = passVal;',
                    '            const s = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");',
                    '            if (s && s.set) { s.set.call(p, passVal); }',
                    '        }',
                    '        p.dispatchEvent(new Event("input", { bubbles: true }));',
                    '        p.dispatchEvent(new Event("change", { bubbles: true }));',
                    '    }',
                    '    setTimeout(() => {',
                    '        const btn = document.querySelector("#idSIButton9, #submitButton, button[type=\"submit\"], input[type=\"submit\"], .awsui-button[variant=\"primary\"], button.awsui_variant-primary") ||',
                    '                    Array.from(document.querySelectorAll("button, input[type=\"submit\"]")).find(b => /sign in|zaloguj|submit|next|dalej/i.test((b.innerText || b.value || "").trim()));',
                    '        if (btn) {',
                    '            if (btn.disabled) { btn.disabled = false; }',
                    '            trigger(btn);',
                    '            return;',
                    '        }',
                    '        if (window.Login && typeof window.Login.submitLoginRequest === "function") {',
                    '            try { window.Login.submitLoginRequest(); return; } catch(e){}',
                    '        }',
                    '    }, 350);',
                    '    return true;',
                    '})()'
                ) -join "`n"
                if (& $tabAllowed) {
                    & $originDenied (Send-CDPCommand -WebSocket $ws -Method "Runtime.evaluate" -Params @{ expression = $jsPass; returnByValue = $true })
                } else { & $tabBlocked }
                Start-Sleep -Seconds 2
            }
            elseif ($pageState -eq "NEED_OTP") {
                $otp = if ($Credentials.TotpSecret) { Get-TOTPCode -Base32Secret $Credentials.TotpSecret } else { $null }
                if ($otp -and $otpTries -ge 3) {
                    if ($otpTries -eq 3) { Write-Host "  [WARNING] 3 TOTP codes were not accepted - enter the code manually in the browser window." -ForegroundColor Yellow; $otpTries++ }
                    Start-Sleep -Seconds 2
                } elseif ($otp -and $otp -ne $lastOtpCode) {
                    # A code is sent once; a rejected one is never retyped (lockout protection)
                    $lastOtpCode = $otp
                    $otpTries++
                    Write-Host "  [INFO] Submitting TOTP code..." -ForegroundColor Yellow
                    $otpJson = ConvertTo-JsStringLiteral -Text ([string]$otp)
                    $jsOtp = @(
                        '(() => {',
                        $jsGuard,
                        ('    const val = ' + $otpJson + ';'),
                        '    const trigger = (target) => {',
                        '        if (!target) return;',
                        '        try { target.focus(); } catch(e){}',
                        '        try { target.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true, cancelable: true })); } catch(e){}',
                        '        try { target.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true })); } catch(e){}',
                        '        try { target.dispatchEvent(new PointerEvent("pointerup", { bubbles: true, cancelable: true })); } catch(e){}',
                        '        try { target.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true })); } catch(e){}',
                        '        try { target.click(); } catch(e){}',
                        '    };',
                        '    const findOtp = () => {',
                        '        const std = document.querySelector("input#idTxtBx_SAOTCC_OTC, input#verificationCodeInput, input#vipOtcInput, input#totpInput, input[name=\"VerificationCode\" i], input[name=\"Passcode\" i], input[name=\"otc\" i], input[name=\"otp\" i], input#awsui-input-2, input[placeholder*=\"code\" i], input[placeholder*=\"kod\" i], input[aria-label*=\"code\" i], input[aria-label*=\"kod\" i]");',
                        '        if (std) return std;',
                        '        return Array.from(document.querySelectorAll("input.awsui-input, input[type=\"text\"], input[type=\"tel\"], input[inputmode=\"numeric\"]")).find(el => {',
                        '            if (el.type === "password" || el.type === "hidden" || el.type === "checkbox") return false;',
                        '            const ph = (el.placeholder || "").toLowerCase();',
                        '            const aria = (el.getAttribute("aria-label") || "").toLowerCase();',
                        '            const name = (el.name || "").toLowerCase();',
                        '            if (ph.includes("code") || ph.includes("kod") || aria.includes("code") || aria.includes("kod") || name.includes("otp") || name.includes("mfa")) return true;',
                        '            const container = el.closest("form, div");',
                        '            const text = (container ? container.innerText : "").toLowerCase();',
                        '            return text.includes("enter code") || text.includes("verification code") || text.includes("kod weryfikacyjny") || text.includes("authenticator") || text.includes("mfa");',
                        '        });',
                        '    };',
                        '    const o = findOtp();',
                        '    if (o) {',
                        '        o.focus();',
                        '        try { o.select(); document.execCommand("selectAll", false, null); document.execCommand("delete", false, null); } catch(e){}',
                        '        try { document.execCommand("insertText", false, val); } catch(e){}',
                        '        if (o.value !== val) {',
                        '            o.value = val;',
                        '            const s = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");',
                        '            if (s && s.set) { s.set.call(o, val); }',
                        '        }',
                        '        o.dispatchEvent(new Event("input", { bubbles: true }));',
                        '        o.dispatchEvent(new Event("change", { bubbles: true }));',
                        '        setTimeout(() => {',
                        '            const btn = document.querySelector("#submitButton, #idSubmit_SAOTCC_Continue, #idSIButton9, button[type=\"submit\"], input[type=\"submit\"], .awsui-button[variant=\"primary\"], button.awsui_variant-primary") ||',
                        '                        Array.from(document.querySelectorAll("button, input[type=\"submit\"]")).find(b => /submit|verify|sign in|next|zaloguj|dalej/i.test((b.innerText || b.value || "").trim()));',
                        '            if (btn) {',
                        '                if (btn.disabled) { btn.disabled = false; }',
                        '                trigger(btn);',
                        '                return;',
                        '            }',
                        '            if (window.Login && typeof window.Login.submitLoginRequest === "function") { try { window.Login.submitLoginRequest(); return; } catch(e){} }',
                        '            if (window.Login && typeof window.Login.Submit === "function") { try { window.Login.Submit(); return; } catch(e){} }',
                        '        }, 350);',
                        '        return true;',
                        '    }',
                        '    return false;',
                        '})()'
                    ) -join "`n"
                    if (& $tabAllowed) {
                        & $originDenied (Send-CDPCommand -WebSocket $ws -Method "Runtime.evaluate" -Params @{ expression = $jsOtp; awaitPromise = $true; returnByValue = $true })
                    } else { & $tabBlocked }
                    Start-Sleep -Seconds 3
                } elseif (-not $otp) {
                    Write-Host "  [INFO] OTP code field detected. No TOTP secret in KeePass - enter code manually in browser window..." -ForegroundColor Yellow
                    Start-Sleep -Seconds 2
                }
            }
            elseif ($pageState -eq "CLICKED_ALLOW") {
                Write-Host "  [OK] Clicked 'Allow access' (Consent granted)!" -ForegroundColor Green
                Start-Sleep -Seconds 3
            }
            elseif ($pageState -eq "SUCCESS") {
                Write-Host ""
                Write-Host "  [SUCCESS] SSO authorization completed successfully!" -ForegroundColor Green
                $loginSucceeded = $true
                $endReason = 'logged in'
                break
            }

            Start-Sleep -Milliseconds 400
        }
        if (-not $endReason) {
            $endReason = 'time limit'
            Write-Host "  [CDP] Time limit reached ($maxSeconds s) - automation stopped." -ForegroundColor Yellow
        }
    } finally {
        Write-Log "SSO automation ended after $([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $startTime) s: $(if ($endReason) { $endReason } else { 'error or Ctrl+C' })" -NoConsole
        $proc = Resolve-SsoBrowserProcess -Process $proc -ProfileId $uniqueId
        $afterLogin = if ($Global:Config -and $Global:Config.SsoAfterLogin -in 'Close', 'Minimize', 'Keep') { [string]$Global:Config.SsoAfterLogin } else { 'Close' }
        $keepAfterSuccess = ($loginSucceeded -and ($KeepOpen -or $afterLogin -in 'Minimize', 'Keep'))
        # Login done: close, or navigate to the client's AWS portal and keep/minimize the browser window (Settings: SsoAfterLogin)
        $portalOpened = $false
        $minimized = $false
        if ($loginSucceeded -and -not $keepAfterSuccess) {
            try { [void](Send-CDPCommand -WebSocket $ws -Method "Browser.close" -TimeoutMs 1500) } catch { Write-RdsIgnored $_ }
        } elseif ($loginSucceeded -and -not $KeepOpen -and $afterLogin -in 'Minimize', 'Keep') {
            if ($PostLoginUrl -and $PostLoginUrl -like 'https://*') {
                try {
                    if (-not $ws -or $ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
                        $reConn = Connect-ActiveTabWebSocket -Port $Port -AllowedHosts $AllowedHosts
                        if ($reConn) {
                            if ($ws -and $ws -ne $reConn.WebSocket) { try { $ws.Dispose() } catch { Write-RdsIgnored $_ } }
                            $ws = $reConn.WebSocket
                            $activePage = $reConn.Page
                        }
                    }
                    $navResp = Send-CDPCommand -WebSocket $ws -Method "Page.navigate" -Params @{ url = $PostLoginUrl } -TimeoutMs 2500
                    if ($navResp -and $navResp.result -and -not $navResp.error -and -not $navResp.result.errorText) {
                        $portalOpened = $true
                    }
                } catch { Write-RdsIgnored $_ }
            }
            if ($afterLogin -eq 'Minimize') {
                # 1. Prefer Browser-level CDP WebSocket (/json/version) where Browser.getWindowForTarget & setWindowBounds are officially supported
                $bws = $null
                try {
                    $ver = Invoke-RestMethod -Uri ("http://127.0.0.1:" + $Port + "/json/version") -TimeoutSec 2 -ErrorAction Stop
                    if ($ver -and $ver.webSocketDebuggerUrl) {
                        $bws = [System.Net.WebSockets.ClientWebSocket]::new()
                        $ctsB = [System.Threading.CancellationTokenSource]::new(2000)
                        try { $bws.ConnectAsync([Uri]$ver.webSocketDebuggerUrl, $ctsB.Token).Wait() } finally { $ctsB.Dispose() }
                        if ($bws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                            $targetParams = if ($activePage -and $activePage.id) { @{ targetId = [string]$activePage.id } } else { @{} }
                            $winResp = Send-CDPCommand -WebSocket $bws -Method "Browser.getWindowForTarget" -Params $targetParams -TimeoutMs 1500
                            if ($winResp -and $winResp.result -and -not $winResp.error -and $null -ne $winResp.result.windowId) {
                                $setResp = Send-CDPCommand -WebSocket $bws -Method "Browser.setWindowBounds" -Params @{ windowId = [int]$winResp.result.windowId; bounds = @{ windowState = 'minimized' } } -TimeoutMs 1500
                                if ($setResp -and -not $setResp.error) { $minimized = $true }
                            }
                        }
                    }
                } catch { Write-RdsIgnored $_ } finally {
                    if ($bws) { try { $bws.Dispose() } catch { Write-RdsIgnored $_ } }
                }
                # 2. Fallback: Page-level WebSocket
                if (-not $minimized -and $ws -and $ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                    try {
                        $winResp = Send-CDPCommand -WebSocket $ws -Method "Browser.getWindowForTarget" -TimeoutMs 1500
                        if ($winResp -and $winResp.result -and -not $winResp.error -and $null -ne $winResp.result.windowId) {
                            $setResp = Send-CDPCommand -WebSocket $ws -Method "Browser.setWindowBounds" -Params @{ windowId = [int]$winResp.result.windowId; bounds = @{ windowState = 'minimized' } } -TimeoutMs 1500
                            if ($setResp -and -not $setResp.error) { $minimized = $true }
                        }
                    } catch { Write-RdsIgnored $_ }
                }
                # 3. Fallback on Windows: Win32 ShowWindow(SW_MINIMIZE = 6) - independent of WindowMode setting
                if (-not $minimized -and $global:IsWindowsOS -and $proc -and -not $proc.HasExited) {
                    try {
                        if (-not ('RdsBg.Win32ShowWindow' -as [type])) {
                            Add-Type -Namespace RdsBg -Name Win32ShowWindow -MemberDefinition '[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);'
                        }
                        $proc.Refresh()
                        if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
                            [void][RdsBg.Win32ShowWindow]::ShowWindow($proc.MainWindowHandle, 6)
                            $minimized = $true
                        }
                    } catch { Write-RdsIgnored $_ }
                }
            }
        }
        try {
            if ($ws -and $ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "Done", [System.Threading.CancellationToken]::None).Wait(1000)
            }
        } catch { Write-RdsIgnored $_ }
        try { if ($ws) { $ws.Dispose() } } catch { Write-RdsIgnored $_ }
        $browserGone = (-not $proc) -or $proc.HasExited
        # SEC2-4: unless configured to stay open (KeepOpen or SsoAfterLogin = Keep/Minimize on success), close the browser started by this run.
        # Only processes that carry this run's temporary profile are touched.
        $keepWindow = (($KeepOpen -or $keepAfterSuccess) -and -not $browserGone)
        if (-not $keepWindow) {
            try { if (-not $browserGone) { $proc.CloseMainWindow() | Out-Null } } catch { Write-RdsIgnored $_ }
            Start-Sleep -Seconds 1
            try { if ($proc -and -not $proc.HasExited) { $proc.Kill() } } catch { Write-RdsIgnored $_ }
            # Whatever still runs on the temporary profile (the started process may have handed over to another one)
            try {
                Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction Stop |
                    Where-Object { $_.CommandLine -like "*$uniqueId*" } |
                    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            } catch { Write-RdsIgnored $_ }
            if ($loginSucceeded) { Write-Host "  [CDP] Browser closed." -ForegroundColor Gray }
            for ($i = 0; $i -lt 5 -and (Test-Path $tempDir); $i++) {
                Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
                if (Test-Path $tempDir) { Start-Sleep -Milliseconds 300 }
            }
        } else {
            $portalNote = if ($portalOpened) { " (AWS portal opened: $PostLoginUrl)" } else { "" }
            if ($loginSucceeded -and -not $KeepOpen -and $afterLogin -eq 'Minimize' -and $minimized) { Write-Host "  [CDP] Logged in - browser minimized$portalNote." -ForegroundColor Green }
            elseif ($loginSucceeded) { Write-Host "  [CDP] Logged in - the browser window stays open for you$portalNote." -ForegroundColor Green }
            else { Write-Host "  [CDP] Automation did not finish - the browser window stays open: complete the login there, then close it." -ForegroundColor Yellow }
        }
    }

    # $true = logged in, or the window is still open for a manual finish
    return ($loginSucceeded -or -not $browserGone)
}
