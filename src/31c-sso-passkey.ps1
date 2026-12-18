# --- PASSKEY WINDOW OF WINDOWS ("Windows Security") ---
# Some tenants ask for a passkey after login / password / TOTP. Windows draws that window itself (CredentialUIBroker.exe),
# so DevTools cannot see it. Config.SsoPasskey 'SecurityKey' / 'Phone' answers it through UI Automation: picks that line,
# or first clicks 'Choose a different passkey' when the window opens on another passkey (Windows 11 25H2 may open straight
# on the phone QR code). With 'SecurityKey' a PIN saved in Settings is typed into the PIN field. The key touch and the QR
# scan always stay with the user. Window layout (class, list, caption icon, Next / OK button, link, PIN field) as documented
# by github.com/Aldaviva/AuthenticatorChooser.
# Since the January 2026 update (KB5074109 and the matching ones, Microsoft KB5080542) Windows accepts this input only from
# UIAccess programs and from programs run as administrator. With the picking on, the start asks for those rights through the
# normal Windows prompt (UAC, Invoke-SsoElevation); refused = a warning, and the user picks the line.

# Sign-in windows only - the window that SAVES a new passkey has the same two lines and must never be answered here.
# ponytail: English, Polish and French Windows; another display language = the user picks (add its texts here).
$script:SsoPasskeyTitle = '^\s*(Choose a passkey|Sign in with (your|a) passkey|Wybierz klucz dostępu|(Logowanie|Zaloguj się) przy użyciu klucza dostępu|Choisir une clé d.accès|Connectez-vous avec (votre|une) clé d.accès)\s*$'
$script:SsoPasskeyLine = @{
    SecurityKey = 'Security key|Klucz zabezpieczeń|Clé de sécurité'
    Phone       = 'iPad.*Android'   # the QR code line; an already paired phone is listed under its own name
}
# Windows 11 25H2: the other passkeys are behind this link, the window opens on one of them
$script:SsoPasskeyOther = '^\s*(Choose a different passkey|Wybierz inny klucz dostępu|Choisir une autre clé d.accès)\s*$'
# Name of the shown passkey, a line of its own. The saved PIN goes only under it, never into a Windows Hello PIN field.
$script:SsoPasskeyKeyName = '^\s*(Security key|Klucz zabezpieczeń|Clé de sécurité)\s*$'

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

function Test-SsoPasskeySignIn {
    # '' = a passkey SIGN-IN window that names a site of THIS login; else the reason to leave it alone
    param([string[]]$Texts, [string[]]$AllowedHosts)
    if (-not @($Texts | Where-Object { $_ -match $script:SsoPasskeyTitle })) { return 'not a known passkey sign-in window (or another Windows language)' }
    foreach ($t in @($Texts)) {
        foreach ($m in [regex]::Matches("$t", '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+')) {
            $site = $m.Value.ToLowerInvariant()
            # A site may use its parent domain as the passkey name (login.example.com -> example.com)
            if ((Test-SsoUrlAllowed -Url "https://$site/" -AllowedHosts $AllowedHosts) -or
                @($AllowedHosts | Where-Object { "$_".ToLowerInvariant().EndsWith(".$site") })) { return '' }
        }
    }
    return 'the window does not name a site of this login'
}

function Get-SsoPasskeyPick {
    <#
    .DESCRIPTION
    Decides which line of the passkey window to pick. Index = position in -Items, -1 = leave the window alone (see Reason).
    The window must be a sign-in window, name a site of THIS login, and have exactly one matching line.
    #>
    param([string[]]$Texts, [string[]]$Items, [string]$Choice, [string[]]$AllowedHosts)
    $why = Test-SsoPasskeySignIn -Texts $Texts -AllowedHosts $AllowedHosts
    if ($why) { return [PSCustomObject]@{ Index = -1; Reason = $why } }
    $hits = @(for ($i = 0; $i -lt @($Items).Count; $i++) { if (@($Items)[$i] -match $script:SsoPasskeyLine[$Choice]) { $i } })
    if ($hits.Count -ne 1) { return [PSCustomObject]@{ Index = -1; Reason = "$($hits.Count) lines match '$Choice'" } }
    return [PSCustomObject]@{ Index = $hits[0]; Reason = '' }
}

function Get-SsoPasskeyPlan {
    <#
    .DESCRIPTION
    What to do with one window (Get-SsoPasskeyWindow): 'Pick' = select line Index of the list; 'Other' = the window shows
    another passkey (Windows 11 25H2 may open on the phone QR code): click 'Choose a different passkey' for the list;
    'Here' = it already shows the chosen one; '' = leave it alone (Reason).
    #>
    param($Window, [string]$Choice, [string[]]$AllowedHosts)
    $plan = { param($do, $why, $at = -1) [PSCustomObject]@{ Do = $do; Index = $at; Reason = $why } }
    if (@($Window.Items).Count) {
        $p = Get-SsoPasskeyPick -Texts $Window.Texts -Items $Window.Items -Choice $Choice -AllowedHosts $AllowedHosts
        if ($p.Index -ge 0) { return (& $plan 'Pick' '' $p.Index) }
        return (& $plan '' $p.Reason)
    }
    $why = Test-SsoPasskeySignIn -Texts $Window.Texts -AllowedHosts $AllowedHosts
    if ($why) { return (& $plan '' $why) }
    if (@($Window.Texts | Where-Object { $_ -match $script:SsoPasskeyLine[$Choice] }).Count) { return (& $plan 'Here' '') }
    if ($Window.Link) { return (& $plan 'Other' '') }
    return (& $plan '' "another passkey is shown and there is no 'Choose a different passkey' link")
}

# --- Security key PIN saved in Settings ('SSO security key PIN') ---
function Get-SsoPinFile { return (Join-Path (Join-Path $HOME '.aws') 'rds_bg_security_key_pin.json') }

function Test-SsoPinSaved { return [bool]($global:IsWindowsOS -and (Test-Path -LiteralPath (Get-SsoPinFile))) }

function Save-SsoPin {
    # DPAPI: readable only by this Windows account on this computer (also when the tool runs as administrator: same account)
    param([Parameter(Mandatory = $true)][securestring]$Pin)
    $file = Get-SsoPinFile
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    @{ PinProtected = ($Pin | ConvertFrom-SecureString); SavedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') } |
        ConvertTo-Json | Set-Content -LiteralPath $file -Encoding UTF8
}

function Get-SsoSavedPin {
    # The saved PIN, or '' (none, not Windows, or saved by another Windows account / on another computer)
    if (-not (Test-SsoPinSaved)) { return '' }
    try {
        $blob = "$((Get-Content -LiteralPath (Get-SsoPinFile) -Raw -Encoding UTF8 | ConvertFrom-Json).PinProtected)"
        if (-not $blob) { return '' }
        # .NET, not a cmdlet: with Module Logging on, cmdlet parameter values are written to the event log (W-12)
        return [System.Net.NetworkCredential]::new('', (ConvertTo-SecureString $blob)).Password
    } catch { Write-RdsIgnored $_; return '' }
}

function Remove-SsoPin {
    try { Remove-Item -LiteralPath (Get-SsoPinFile) -Force -ErrorAction Stop } catch { Write-RdsIgnored $_ }
}

function Get-SsoPinLabel {
    # Text of the Settings line
    if (-not (Test-SsoPinSaved)) { return 'NOT SAVED - you type it' }
    $text = 'SAVED - typed for you (encrypted for your Windows account)'
    if ((Get-SsoPasskeyChoice) -ne 'SecurityKey') { $text += ' (used only with SECURITY KEY)' }
    return $text
}

function Edit-SsoPin {
    # Settings line 'SSO security key PIN': save, change or remove the PIN
    Write-Host ''
    Write-Host 'Security key PIN (the FIDO2 PIN of the YubiKey), typed for you in the Windows passkey window.' -ForegroundColor Cyan
    if (-not $global:IsWindowsOS) { Write-Host '  Only on Windows.' -ForegroundColor Yellow; Read-Host 'Press Enter' | Out-Null; return }
    Write-Host '  Saved encrypted (Windows DPAPI): only your Windows account on this computer can read it. Whoever can run' -ForegroundColor Gray
    Write-Host '  programs as you AND holds the key signs in without knowing the PIN. Touching the key always stays with you.' -ForegroundColor Gray
    Write-Host '  Typed once per login. When Windows asks for it again, the saved PIN is removed: wrong PINs lock the key.' -ForegroundColor Gray
    if (Test-SsoPinSaved) {
        $a = "$(Read-Host 'A PIN is saved: [c] change, [r] remove, Enter = back')".Trim().ToLowerInvariant()
        if ($a -eq 'r') { Remove-SsoPin; Write-Log 'Security key PIN removed (Settings).' -ForegroundColor Gray; return }
        if ($a -ne 'c') { return }
    }
    $first = Read-Host 'Security key PIN (hidden; Enter = cancel)' -AsSecureString
    if (-not $first -or $first.Length -eq 0) { return }
    $why = ''
    if ($first.Length -lt 4 -or $first.Length -gt 63) { $why = 'a security key PIN has 4 to 63 characters' }
    else {
        $again = Read-Host 'The same PIN again' -AsSecureString
        if (-not $again -or [System.Net.NetworkCredential]::new('', $first).Password -cne [System.Net.NetworkCredential]::new('', $again).Password) { $why = 'the two PINs differ' }
    }
    if (-not $why) {
        try { Save-SsoPin -Pin $first; Write-Log "Security key PIN saved (Settings): $(Get-SsoPinFile)" -ForegroundColor Green; return }
        catch { $why = $_.Exception.Message }
    }
    Write-Host "  Not saved: $why." -ForegroundColor Yellow
    Read-Host 'Press Enter' | Out-Null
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
    # is no list, or when Windows does not let this process look inside. Link = 'Choose a different passkey', Pin = password
    # fields (PinLength = characters in the only one, -1 = unknown; the text itself is never read), Ok = the Next / OK button.
    foreach ($h in @(Get-SsoPasskeyHandle)) {
        $all = [System.Windows.Automation.Condition]::TrueCondition
        $w = [PSCustomObject]@{ Handle = $h; Root = $null; Elements = @(); Items = @(); Texts = @(); Link = $null; Pin = @(); PinLength = -1; Ok = $null }
        try {
            $w.Root = [System.Windows.Automation.AutomationElement]::FromHandle($h)
            $nodes = @($w.Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $all))
            $w.Texts = @($nodes | ForEach-Object { $_.Current.Name } | Where-Object { $_ })
            $list = $nodes | Where-Object { $_.Current.ClassName -eq 'ListView' } | Select-Object -First 1
            if ($list) {
                $w.Elements = @($list.FindAll([System.Windows.Automation.TreeScope]::Children, $all))
                $w.Items = @($w.Elements | ForEach-Object { "$($_.Current.Name)" })
            }
            $w.Link = $nodes | Where-Object { $_.Current.ClassName -eq 'Hyperlink' -and "$($_.Current.Name)" -match $script:SsoPasskeyOther } | Select-Object -First 1
            $w.Ok = $nodes | Where-Object { $_.Current.AutomationId -eq 'OkButton' } | Select-Object -First 1
            $w.Pin = @($nodes | Where-Object { $_.Current.IsPassword })
            if ($w.Pin.Count -eq 1) { $w.PinLength = Get-SsoPinFieldLength -Field $w.Pin[0] }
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
    # windows that are already open belong to something else (Ignore). Ours = sign-in windows of this login (put on top).
    $state = @{ Ignore = @(); Ours = @() }
    if ((Get-SsoPasskeyChoice) -ne 'Manual') { try { $state.Ignore = @(Get-SsoPasskeyHandle) } catch { Write-RdsIgnored $_ } }
    return $state
}

function Test-SsoPasskeyOpen {
    <#
    .DESCRIPTION
    One round of the SSO loop, after Invoke-SsoPasskeyStep. $true = a passkey window is open: the caller must not touch the
    page, because a click or a new page cancels the request and closes the window. It ends when the page changes (Windows
    may keep a finished window) or when no window was open for 10 rounds (about 4 s: the QR code can be a second window).
    Sign-in windows of this login (Ours, as soon as Invoke-SsoPasskeyStep has read them), the picked window and those opened
    after the pick are put on top, once each. The browser was driven without a real mouse click, so a new window gets no
    right to come to the front: it could stay behind the browser or open minimized (only its taskbar icon flashes).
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
            if ($now.State -in 'closed', 'hidden') { continue }
            if (@($State.Ours) -notcontains $w.Handle) {
                if (-not $State.ContainsKey('Picked')) { continue }
                if ($w.Handle -ne $State.Picked -and $State.AtPick -contains $w.Handle) { continue }
            }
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

function Invoke-SsoPasskeyOther {
    # 'Choose a different passkey' (Windows 11 25H2): the window shows the list of passkeys instead
    param($Window)
    $Window.Link.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Get-SsoPinFieldLength {
    # Number of characters in the PIN field (only the count is used), -1 = cannot be read
    param($Field)
    try {
        $p = $null
        if ($Field.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) { return "$($p.Current.Value)".Length }
    } catch { Write-RdsIgnored $_ }
    return -1
}

function Set-SsoPasskeyPin {
    # Puts the PIN into the only password field, then presses OK. '' = done; else why not (OK is then not pressed).
    param($Window, [string]$Pin)
    $field = @($Window.Pin)[0]
    $p = $null
    if (-not $Window.Ok) { return 'no OK button' }
    if (-not $field.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) { return 'the PIN field takes no text from other programs' }
    $p.SetValue($Pin)
    # A blocked input raises no error: OK only when the field holds as many characters as the PIN
    if ((Get-SsoPinFieldLength -Field $field) -ne $Pin.Length) { return 'Windows did not take the PIN' }
    $Window.Ok.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    return ''
}

function Get-SsoPasskeyTodo {
    param([string]$Choice)
    if ($Choice -ne 'SecurityKey') { return 'scan the QR code with your phone' }
    if (Test-SsoPinSaved) { return 'touch the security key (its saved PIN is typed for you)' }
    return 'insert / touch the security key (and enter its PIN if asked)'
}

function Invoke-SsoPasskeyPin {
    <#
    .DESCRIPTION
    One round after the pick: types the PIN saved in Settings into the security key PIN field and presses OK. Once per
    login, only into a window of this login (not ignored) that is a sign-in window of its site, shows 'Security key' and has
    exactly one password field. For 10 s after that it watches: Windows asking again (the field back after it was gone, or
    emptied) = a wrong PIN. The saved PIN is then removed: every wrong PIN counts, and 8 in a row block the key until a
    reset that deletes its passkeys. Returns $true when the user has something to do now (touch the key, or type the PIN).
    #>
    param([hashtable]$State, [object[]]$Windows, [string[]]$AllowedHosts)
    if ($State.PinDone) { return $false }
    $asks = @(foreach ($w in @($Windows)) {
        if (@($State.Ignore) -contains $w.Handle -or @($w.Pin).Count -ne 1) { continue }
        if (-not @($w.Texts | Where-Object { $_ -match $script:SsoPasskeyKeyName }).Count) { continue }
        if (Test-SsoPasskeySignIn -Texts $w.Texts -AllowedHosts $AllowedHosts) { continue }
        $w
    })

    if ($State.PinAt) {
        $after = ((Get-Date) - $State.PinAt).TotalSeconds
        if (-not $asks.Count) {
            # Gone: another screen was read (touch the key) or the window closed. An unreadable round proves nothing.
            if (-not @($Windows).Count -or @($Windows | Where-Object { @($_.Texts).Count }).Count) { $State.PinGone = $true }
        } elseif ($State.PinGone -or ($after -ge 2 -and $asks[0].Ok -and $asks[0].PinLength -eq 0)) {
            $State.PinDone = $true
            Remove-SsoPin
            Write-Log "Windows asks for the security key PIN again: the saved PIN looks WRONG and was removed (wrong PINs count, 8 in a row lock the key). Type the PIN yourself now; save the right one in Settings -> 'SSO security key PIN'." -ForegroundColor Red
            return $true
        }
        if ($after -le 10) { return $false }
        $State.PinDone = $true
        if (-not $asks.Count) { return $false }
        Write-Log "Security key PIN: the PIN field is still open - press OK yourself (or type the PIN)." -ForegroundColor Yellow
        return $true
    }

    if ((Get-SsoPasskeyChoice) -ne 'SecurityKey' -or -not (Test-SsoPinSaved)) { $State.PinDone = $true; return $false }
    if (-not $asks.Count) { return $false }   # not asked (yet): the list, 'insert the key', or a key without a PIN
    $State.PinAt = Get-Date   # before typing: never twice in one login, also after an error
    $why = 'the saved PIN cannot be read (saved by another Windows account or on another computer?)'
    $pin = Get-SsoSavedPin
    if ($pin) { try { $why = Set-SsoPasskeyPin -Window $asks[0] -Pin $pin } catch { $why = $_.Exception.Message } }
    $pin = $null
    if ($why) {
        $State.PinDone = $true
        Write-Log "Security key PIN not typed ($why): type it yourself (if the field already shows dots, press OK)." -ForegroundColor Yellow
        return $true
    }
    Write-Log "Security key PIN typed - now touch the security key." -ForegroundColor Green
    return $true
}

function Invoke-SsoPasskeyStep {
    <#
    .DESCRIPTION
    One round of the SSO loop. -State is a hashtable kept by the caller (New-SsoPasskeyState). Returns $true when the user has
    something to do now (touch the key, scan the code, or pick the line), so the caller can allow more time.
    One successful pick per login (before it at most two clicks on 'Choose a different passkey'): after it the window
    belongs to the user ('Choose a different passkey', 'Try again'); only the saved PIN is typed (Invoke-SsoPasskeyPin).
    #>
    param([hashtable]$State, [string[]]$AllowedHosts)
    $choice = Get-SsoPasskeyChoice
    if ($choice -eq 'Manual' -or ($State.Done -and $State.PinDone)) { return $false }
    try {
        $windows = @(Get-SsoPasskeyWindow | Where-Object { @($State.Ignore) -notcontains $_.Handle })
        if ($State.Done) { return (Invoke-SsoPasskeyPin -State $State -Windows $windows -AllowedHosts $AllowedHosts) }
        if (-not $windows.Count) { $State.Seen = 0; return $false }
        $State.Seen = 1 + [int]$State.Seen

        $why = ''
        foreach ($w in $windows) {
            $plan = Get-SsoPasskeyPlan -Window $w -Choice $choice -AllowedHosts $AllowedHosts
            if (-not $plan.Do) {
                if (@($w.Texts).Count) { $why = "$($plan.Reason)$(if (@($w.Items).Count) { "; lines: $($w.Items -join ' | ')" })" }
                continue
            }
            if (@($State.Ours) -notcontains $w.Handle) { $State.Ours = @($State.Ours) + $w.Handle }   # put on top (Test-SsoPasskeyOpen)
            if (-not $State.ContainsKey('AtPick') -and $plan.Do -ne 'Other') { $State.AtPick = @($windows | ForEach-Object { $_.Handle }) }

            if ($plan.Do -eq 'Here') {
                $State.Done = $true
                $State.Picked = $w.Handle
                Write-Log "Passkey window already shows the $(if ($choice -eq 'SecurityKey') { 'security key' } else { 'phone QR code' }) - now $(Get-SsoPasskeyTodo -Choice $choice)." -ForegroundColor Green
                return $true
            }

            if ($plan.Do -eq 'Other') {
                $why = "Windows ignored the click on 'Choose a different passkey'"
                if ([int]$State.OtherTries -ge 2) { continue }
                $State.OtherTries = 1 + [int]$State.OtherTries
                try { Invoke-SsoPasskeyOther -Window $w } catch { $why = "the click on 'Choose a different passkey' failed: $($_.Exception.Message)" }
                for ($i = 0; $i -lt 6; $i++) {
                    Start-Sleep -Milliseconds 500
                    if (@(Get-SsoPasskeyWindow | Where-Object { @($_.Items).Count }).Count) {
                        Write-Log "Passkey window: 'Choose a different passkey' clicked (it showed another passkey) - the list is open." -NoConsole
                        return $false
                    }
                }
                break
            }

            $State.Tries = 1 + [int]$State.Tries
            $why = 'Windows ignored the selection'
            try { Invoke-SsoPasskeySelect -Window $w -Index $plan.Index } catch { $why = "the selection failed: $($_.Exception.Message)" }
            # A blocked selection raises no error: it worked only when the list is gone or a new window has opened (selecting
            # again would restart the QR code). A window that is open but cannot be read now (no texts) proves nothing.
            for ($i = 0; $i -lt 6; $i++) {
                Start-Sleep -Milliseconds 500
                $seen = @(Get-SsoPasskeyWindow)
                $opened = @($seen | Where-Object { $State.AtPick -notcontains $_.Handle }).Count
                if (-not $opened -and @($seen | Where-Object { $_.Handle -eq $w.Handle -and (@($_.Items).Count -or -not @($_.Texts).Count) }).Count) { continue }
                $State.Done = $true
                $State.Picked = $w.Handle
                Write-Log "Passkey window: '$($w.Items[$plan.Index])' selected - now $(Get-SsoPasskeyTodo -Choice $choice). Window not visible? Click its icon on the taskbar." -ForegroundColor Green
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
        $State.PinDone = $true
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
