# --- PASSKEY WINDOW OF WINDOWS ("Windows Security") ---
# Some tenants ask for a passkey after login / password / TOTP. Windows draws that window itself (CredentialUIBroker.exe),
# so DevTools cannot see it. Config.SsoPasskey 'SecurityKey' / 'Phone' picks that line through UI Automation. Only the line is
# picked: the key touch, its PIN and the QR scan always stay with the user. Window layout (class, list, caption icon,
# Next button) as documented by github.com/Aldaviva/AuthenticatorChooser.
# Since the January 2026 update (KB5074109 and the matching ones, Microsoft KB5080542) Windows accepts this input only from
# UIAccess programs and from programs run as administrator. With the picking on, the start asks for those rights through the
# normal Windows prompt (UAC, Invoke-SsoElevation); refused = a warning, and the user picks the line.

# Sign-in windows only - the window that SAVES a new passkey has the same two lines and must never be answered here.
# ponytail: English, Polish and French Windows; another display language = the user picks (add its texts here).
$script:SsoPasskeyTitle = '^\s*(Choose a passkey|Sign in with your passkey|Wybierz klucz dostępu|Logowanie przy użyciu klucza dostępu|Choisir une clé d.accès|Connectez-vous avec votre clé d.accès)\s*$'
$script:SsoPasskeyLine = @{
    SecurityKey = 'Security key|Klucz zabezpieczeń|Clé de sécurité'
    Phone       = 'iPad.*Android'   # the QR code line; an already paired phone is listed under its own name
}

function Get-SsoPasskeyChoice {
    # Checked when used: anything unexpected (hand-edited file) = 'Manual', the user picks.
    $c = "$($Global:Config.SsoPasskey)"
    if ($c -in 'SecurityKey', 'Phone') { return $c }
    return 'Manual'
}

function Test-SsoElevated {
    if (-not $global:IsWindowsOS) { return $false }
    try {
        $me = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        return $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { Write-RdsIgnored $_; return $false }
}

function Get-SsoUserSid {
    try { return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch { Write-RdsIgnored $_; return '' }
}

function Test-SsoNeedsAdmin {
    # Automatic picking is on, but Windows will ignore it: this process has no administrator rights
    return [bool]($global:IsWindowsOS -and $Global:Config.SsoAutomation -and (Get-SsoPasskeyChoice) -ne 'Manual' -and -not (Test-SsoElevated))
}

function Start-SsoElevatedCopy {
    # Starts the tool again in a new window through the Windows administrator prompt. Returns '' when it runs, else the reason.
    param([string]$Sid)
    try {
        $line = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -ElevatedFrom {1}' -f $script:ScriptFilePath, $Sid
        $p = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $line -Verb RunAs -PassThru -ErrorAction Stop
    } catch { return $_.Exception.Message }
    # E.g. a mapped network drive does not exist for the administrator: the new window cannot find the script and closes
    try { if ($p.WaitForExit(5000)) { return 'the new window closed at once (is the tool on a mapped network drive?)' } } catch { Write-RdsIgnored $_ }
    return ''
}

function Invoke-SsoElevation {
    <#
    .DESCRIPTION
    Called once at the start. Returns $true when this window must stop: a copy with administrator rights took over, or
    the prompt was answered with another Windows account (its own ~/.aws and KeePass pairing, so the wrong AWS profiles).
    '-ElevatedFrom <account SID>' on the command line marks that copy; it never starts another one.
    #>
    param([string[]]$CommandLine = [Environment]::GetCommandLineArgs())
    $at = [Array]::IndexOf($CommandLine, '-ElevatedFrom')
    $sid = Get-SsoUserSid
    if ($at -ge 0 -and $at + 1 -lt $CommandLine.Count -and $sid -and $CommandLine[$at + 1] -ne $sid) {
        Write-Log "The administrator prompt was answered with another Windows account ($env:USERNAME). It has its own AWS profiles and KeePass pairing, so the tool stops here." -ForegroundColor Red
        Write-Host "Start the tool again and answer No to the prompt, then set Settings -> 'SSO passkey window' to ASK ME." -ForegroundColor Yellow
        Read-Host "Press Enter to close" | Out-Null
        return $true
    }
    if (-not (Test-SsoNeedsAdmin)) { return $false }

    $why = 'the new window has no administrator rights either'
    if ($at -lt 0) {
        Write-Host "SSO passkey window: automatic picking needs administrator rights - answer Yes to the Windows prompt (the tool opens in a new window)." -ForegroundColor Cyan
        $why = Start-SsoElevatedCopy -Sid $sid
        if (-not $why) { return $true }
    }
    Write-Log "WARNING: the tool is NOT running as administrator ($why)." -ForegroundColor Yellow
    Write-Host "  Windows will ignore the automatic passkey choice: you will pick the line yourself. Everything else works." -ForegroundColor Yellow
    Write-Host "  To fix it, start the tool again and answer Yes. To stop this question: Settings -> 'SSO passkey window' -> ASK ME." -ForegroundColor Yellow
    Read-Host "Press Enter to continue" | Out-Null   # the first menu clears the screen
    return $false
}

function Get-SsoPasskeyLabel {
    # Text of the Settings line
    $c = Get-SsoPasskeyChoice
    if ($c -eq 'Manual') { return 'ASK ME - you pick in the Windows window' }
    $text = if ($c -eq 'SecurityKey') { 'SECURITY KEY (YubiKey) - picked for you' } else { 'PHONE (QR code) - picked for you' }
    if (-not $Global:Config.SsoAutomation) { return "$text (only with AUTOMATIC SSO login)" }
    if (-not (Test-SsoElevated)) { return "$text (NOT ACTIVE: not administrator - restart the tool, it will ask)" }
    return $text
}

function Get-SsoPasskeyPick {
    <#
    .DESCRIPTION
    Decides which line of the passkey window to pick. Index = position in -Items, -1 = leave the window alone (see Reason).
    The window must be a sign-in window, name a site of THIS login, and have exactly one matching line.
    #>
    param([string[]]$Texts, [string[]]$Items, [string]$Choice, [string[]]$AllowedHosts)
    $no = { param($why) [PSCustomObject]@{ Index = -1; Reason = $why } }
    if (-not @($Texts | Where-Object { $_ -match $script:SsoPasskeyTitle })) { return (& $no 'not a known passkey sign-in window (or another Windows language)') }

    $siteOk = $false
    foreach ($t in @($Texts)) {
        foreach ($m in [regex]::Matches("$t", '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+')) {
            $site = $m.Value.ToLowerInvariant()
            # A site may use its parent domain as the passkey name (login.example.com -> example.com)
            if ((Test-SsoUrlAllowed -Url "https://$site/" -AllowedHosts $AllowedHosts) -or
                @($AllowedHosts | Where-Object { "$_".ToLowerInvariant().EndsWith(".$site") })) { $siteOk = $true }
        }
    }
    if (-not $siteOk) { return (& $no 'the window does not name a site of this login') }

    $hits = @(for ($i = 0; $i -lt @($Items).Count; $i++) { if (@($Items)[$i] -match $script:SsoPasskeyLine[$Choice]) { $i } })
    if ($hits.Count -ne 1) { return (& $no "$($hits.Count) lines match '$Choice'") }
    return [PSCustomObject]@{ Index = $hits[0]; Reason = '' }
}

function Get-SsoPasskeyHandle {
    # Handles of every visible (also minimized) window of the Windows credential dialog class; nothing inside is read.
    if (-not $global:IsWindowsOS) { return }
    if (-not ('RdsBg.PasskeyWindow' -as [type])) {
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
        Add-Type -Namespace RdsBg -Name PasskeyWindow -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string className, IntPtr title);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
[DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int command);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
'@
    }
    $h = [IntPtr]::Zero
    # FindWindowEx, not the UI Automation desktop tree: there the dialog hangs under the browser window that owns it
    while (($h = [RdsBg.PasskeyWindow]::FindWindowEx([IntPtr]::Zero, $h, 'Credential Dialog Xaml Host', [IntPtr]::Zero)) -ne [IntPtr]::Zero) {
        if ([RdsBg.PasskeyWindow]::IsWindowVisible($h)) { $h }
    }
}

function Get-SsoPasskeyWindow {
    # Every open window of the Windows credential dialog class (UAC and password prompts share it). Items is empty when there
    # is no list, or when Windows does not let this process look inside.
    foreach ($h in @(Get-SsoPasskeyHandle)) {
        $all = [System.Windows.Automation.Condition]::TrueCondition
        $w = [PSCustomObject]@{ Handle = $h; Root = $null; Elements = @(); Items = @(); Texts = @() }
        try {
            $w.Root = [System.Windows.Automation.AutomationElement]::FromHandle($h)
            $nodes = @($w.Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $all))
            $w.Texts = @($nodes | ForEach-Object { $_.Current.Name } | Where-Object { $_ })
            $list = $nodes | Where-Object { $_.Current.ClassName -eq 'ListView' } | Select-Object -First 1
            if ($list) {
                $w.Elements = @($list.FindAll([System.Windows.Automation.TreeScope]::Children, $all))
                $w.Items = @($w.Elements | ForEach-Object { "$($_.Current.Name)" })
            }
        } catch { Write-RdsIgnored $_ }   # still being drawn, just closed, or not readable: the next round looks again
        $w
    }
}

function Get-SsoPasskeyWindowState {
    # State of one window and the program the user is in (for the log)
    param($Handle)
    $front = [RdsBg.PasskeyWindow]::GetForegroundWindow()
    $state = if (-not [RdsBg.PasskeyWindow]::IsWindow($Handle)) { 'closed' }
    elseif (-not [RdsBg.PasskeyWindow]::IsWindowVisible($Handle)) { 'hidden' }
    elseif ([RdsBg.PasskeyWindow]::IsIconic($Handle)) { 'minimized' }
    elseif ($front -eq $Handle) { 'open, active' } else { 'open, not active' }
    $name = '?'
    try {
        $id = [uint32]0
        [void][RdsBg.PasskeyWindow]::GetWindowThreadProcessId($front, [ref]$id)
        $name = (Get-Process -Id $id -ErrorAction Stop).ProcessName
    } catch { Write-RdsIgnored $_ }
    return [PSCustomObject]@{ State = $state; Active = $name }
}

function Show-SsoPasskeyWindow {
    # Keeps the window above the others (restored when minimized) without taking the keyboard. Not SetForegroundWindow:
    # Windows refuses it to a program that did not get the last click or key, and only flashes the taskbar icon.
    param($Handle)
    if ([RdsBg.PasskeyWindow]::IsIconic($Handle)) { [void][RdsBg.PasskeyWindow]::ShowWindowAsync($Handle, 4) }   # SW_SHOWNOACTIVATE
    # HWND_TOPMOST; SWP_NOSIZE + NOMOVE + NOACTIVATE + ASYNCWINDOWPOS (never waits for a window that does not answer)
    return [RdsBg.PasskeyWindow]::SetWindowPos($Handle, [IntPtr](-1), 0, 0, 0, 0, 0x4013)
}

function New-SsoPasskeyState {
    # State of one login for Invoke-SsoPasskeyStep and Test-SsoPasskeyOpen. Call it before the browser starts: credential
    # windows that are already open belong to something else (Ignore).
    $state = @{ Ignore = @() }
    if ((Get-SsoPasskeyChoice) -ne 'Manual') { try { $state.Ignore = @(Get-SsoPasskeyHandle) } catch { Write-RdsIgnored $_ } }
    return $state
}

function Test-SsoPasskeyOpen {
    <#
    .DESCRIPTION
    One round of the SSO loop, after Invoke-SsoPasskeyStep. $true = a passkey window is open: the caller must not touch the
    page, because a click or a new page cancels the request and closes the window. It ends when the page changes (Windows
    may keep a finished window) or when no window was open for 10 rounds (about 4 s: the QR code can be a second window).
    After a successful pick, the picked window and those opened later are put on top, once each. A selection without a
    real mouse click gives a new window no right to come to the front, so it could stay behind the browser.
    #>
    param([hashtable]$State, [scriptblock]$GetUrl)
    if ((Get-SsoPasskeyChoice) -eq 'Manual') { return $false }
    try {
        $open = @(Get-SsoPasskeyHandle | Where-Object { @($State.Ignore) -notcontains $_ })
        if (-not $State.Open) {
            if (-not $open.Count) { return $false }
            $State.Open = $true; $State.Quiet = 0; $State.PageUrl = ''; $State.Windows = [ordered]@{}
            Write-Log "Passkey window is open: nothing is clicked or typed on the page until it is closed." -ForegroundColor Gray
        }
        $State.Quiet = if ($open.Count) { 0 } else { 1 + $State.Quiet }

        foreach ($h in $open) {
            if (-not $State.Windows.Contains("$h")) { $State.Windows["$h"] = @{ Handle = $h; Last = ''; Raised = $false; Restored = $false; Rounds = 0 } }
        }
        foreach ($w in @($State.Windows.Values)) {
            $now = Get-SsoPasskeyWindowState -Handle $w.Handle
            if ($now.State -ne $w.Last) {
                Write-Log "Passkey window $($w.Handle): $($now.State) (active program: $($now.Active))" -NoConsole
                $w.Last = $now.State
            }
            if ($now.State -in 'closed', 'hidden' -or -not $State.ContainsKey('Picked')) { continue }
            if ($w.Handle -ne $State.Picked -and $State.AtPick -contains $w.Handle) { continue }
            # Once on top; minimized within about 8 s = restored once. Later it was the user: left alone.
            $w.Rounds++
            $min = $now.State -eq 'minimized'
            if ($w.Raised -and -not ($min -and -not $w.Restored -and $w.Rounds -le 20)) { continue }
            $w.Raised = $true
            if ($min) { $w.Restored = $true }
            if (Show-SsoPasskeyWindow -Handle $w.Handle) {
                Write-Log "Passkey window $($w.Handle): put on top$(if ($min) { ', restored' })" -NoConsole
            } else {
                Write-Log "The passkey window could not be put on top: if you do not see it, click its icon on the taskbar." -ForegroundColor Yellow
            }
        }

        $url = "$(& $GetUrl)" -replace '#.*$'
        if ($url -and -not $State.PageUrl) { $State.PageUrl = $url }
        $why = if ($url -and $url -ne $State.PageUrl) { 'the page has changed' } elseif ($State.Quiet -ge 10) { 'the window is closed' }
        if (-not $why) { return $true }
        Write-Log "Passkey: the login goes on ($why)." -NoConsole
        $State.Open = $false
        $State.Ignore = @($State.Ignore) + $open
        return $false
    } catch { Write-RdsIgnored $_; return $false }
}

function Invoke-SsoPasskeySelect {
    param($Window, [int]$Index)
    # Older window design (caption icon 'WindowLogo'): pick, then Next. The newer one confirms as soon as a line is selected.
    $next = $null
    $icon = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetFirstChild($Window.Root)
    if ($icon -and $icon.Current.AutomationId -eq 'WindowLogo') {
        $byId = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'OkButton')
        $next = $Window.Root.FindFirst([System.Windows.Automation.TreeScope]::Children, $byId)
    }
    $Window.Elements[$Index].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($next) { $next.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
}

function Invoke-SsoPasskeyStep {
    <#
    .DESCRIPTION
    One round of the SSO loop. -State is a hashtable kept by the caller (New-SsoPasskeyState). Returns $true when the user has
    something to do now (touch the key, scan the code, or pick the line), so the caller can allow more time.
    One successful pick per login: after it the window belongs to the user ('Choose a different passkey', 'Try again').
    #>
    param([hashtable]$State, [string[]]$AllowedHosts)
    $choice = Get-SsoPasskeyChoice
    if ($choice -eq 'Manual' -or $State.Done) { return $false }
    try {
        $windows = @(Get-SsoPasskeyWindow)
        if (-not $windows.Count) { $State.Seen = 0; return $false }
        $State.Seen = 1 + [int]$State.Seen

        $why = ''
        foreach ($w in $windows) {
            if (-not @($w.Items).Count) { continue }
            $pick = Get-SsoPasskeyPick -Texts $w.Texts -Items $w.Items -Choice $choice -AllowedHosts $AllowedHosts
            if ($pick.Index -lt 0) { $why = "$($pick.Reason); lines: $($w.Items -join ' | ')"; continue }

            if (-not $State.ContainsKey('AtPick')) { $State.AtPick = @($windows | ForEach-Object { $_.Handle }) }
            $State.Tries = 1 + [int]$State.Tries
            $why = 'Windows ignored the selection'
            try { Invoke-SsoPasskeySelect -Window $w -Index $pick.Index } catch { $why = "the selection failed: $($_.Exception.Message)" }
            # A blocked selection raises no error: it worked only when the list is gone or a new window has opened (selecting
            # again would restart the QR code). A window that is open but cannot be read now (no texts) proves nothing.
            for ($i = 0; $i -lt 6; $i++) {
                Start-Sleep -Milliseconds 500
                $seen = @(Get-SsoPasskeyWindow)
                $opened = @($seen | Where-Object { $State.AtPick -notcontains $_.Handle }).Count
                if (-not $opened -and @($seen | Where-Object { $_.Handle -eq $w.Handle -and (@($_.Items).Count -or -not @($_.Texts).Count) }).Count) { continue }
                $State.Done = $true
                $State.Picked = $w.Handle
                $State.Ignore = @(@($State.Ignore) | Where-Object { $_ -ne $w.Handle })
                $todo = if ($choice -eq 'SecurityKey') { 'insert / touch the security key (and enter its PIN if asked)' } else { 'scan the QR code with your phone' }
                Write-Log "Passkey window: '$($w.Items[$pick.Index])' selected - now $todo. Window not visible? Click its icon on the taskbar." -ForegroundColor Green
                return $true
            }
            if ($State.Tries -ge 3) { $State.Done = $true }
            break
        }

        # Say it once: after 3 failed picks, or when the window has stayed open for about 4 s (it is drawn step by step)
        if ($State.Told -or (-not $State.Done -and $State.Seen -lt 10)) { return $false }
        $State.Told = $true
        Write-Log "Passkey window: pick the line yourself in the Windows Security window." -ForegroundColor Yellow
        if (-not (Test-SsoElevated)) {
            Write-Log "  Windows (updates since January 2026) accepts automatic picking only from a program run as administrator; this tool is not." -ForegroundColor Yellow
        }
        Write-Log "Passkey window not answered ($choice): $(if ($why) { $why } else { 'no list could be read' })" -NoConsole
        return $true
    } catch {
        $State.Done = $true
        Write-Log "Passkey window: automatic picking is not available ($($_.Exception.Message)) - pick the line yourself." -ForegroundColor Yellow
        return $true
    }
}

function Resolve-SsoBrowserProcess {
    <#
    .DESCRIPTION
    Chrome and Edge started by an administrator start themselves again without those rights, and the first process exits.
    That is not a closed window: returns the main browser process that runs on this login's temporary profile.
    Otherwise returns -Process unchanged.
    #>
    param($Process, [Parameter(Mandatory = $true)][string]$ProfileId)
    if (-not $Process -or -not $Process.HasExited) { return $Process }
    try {
        $main = Get-CimInstance Win32_Process -Filter "Name='chrome.exe' OR Name='msedge.exe'" -ErrorAction Stop |
            Where-Object { $_.CommandLine -like "*$ProfileId*" -and $_.CommandLine -notlike '*--type=*' } | Select-Object -First 1
        if ($main) { return (Get-Process -Id $main.ProcessId -ErrorAction Stop) }
    } catch { Write-RdsIgnored $_ }
    return $Process
}
