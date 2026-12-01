# --- PASSKEY WINDOW OF WINDOWS ("Windows Security") ---
# Some tenants ask for a passkey after login / password / TOTP. Windows draws that window itself (CredentialUIBroker.exe),
# so DevTools cannot see it. Config.SsoPasskey 'SecurityKey' / 'Phone' picks that line through UI Automation. Only the line is
# picked: the key touch, its PIN and the QR scan always stay with the user. Window layout (class, list, caption icon,
# Next button) as documented by github.com/Aldaviva/AuthenticatorChooser.
# Since the January 2026 update (KB5074109 and the matching ones, Microsoft KB5080542) Windows accepts this input only from
# UIAccess programs and from programs run as administrator. The tool never elevates itself: without those rights it says so.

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

function Get-SsoPasskeyLabel {
    # Text of the Settings line
    $c = Get-SsoPasskeyChoice
    if ($c -eq 'Manual') { return 'ASK ME - you pick in the Windows window' }
    $text = if ($c -eq 'SecurityKey') { 'SECURITY KEY (YubiKey) - picked for you' } else { 'PHONE (QR code) - picked for you' }
    if (-not $Global:Config.SsoAutomation) { return "$text (only with AUTOMATIC SSO login)" }
    if (-not (Test-SsoElevated)) { return "$text (needs 'Run as administrator')" }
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

function Get-SsoPasskeyWindow {
    # Every open window of the Windows credential dialog class (UAC and password prompts share it). Items is empty when there
    # is no list, or when Windows does not let this process look inside.
    if (-not $global:IsWindowsOS) { return }
    if (-not ('RdsBg.PasskeyWindow' -as [type])) {
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
        Add-Type -Namespace RdsBg -Name PasskeyWindow -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string className, IntPtr title);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
'@
    }
    $all = [System.Windows.Automation.Condition]::TrueCondition
    $h = [IntPtr]::Zero
    # FindWindowEx, not the UI Automation desktop tree: there the dialog hangs under the browser window that owns it
    while (($h = [RdsBg.PasskeyWindow]::FindWindowEx([IntPtr]::Zero, $h, 'Credential Dialog Xaml Host', [IntPtr]::Zero)) -ne [IntPtr]::Zero) {
        if (-not [RdsBg.PasskeyWindow]::IsWindowVisible($h)) { continue }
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
    One round of the SSO loop. -State is a hashtable kept by the caller (start with @{}). Returns $true when the user has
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

            $State.Tries = 1 + [int]$State.Tries
            $why = 'Windows ignored the selection'
            try { Invoke-SsoPasskeySelect -Window $w -Index $pick.Index } catch { $why = "the selection failed: $($_.Exception.Message)" }
            # A blocked selection raises no error: it worked only when the list is gone. A window that is open but cannot
            # be read at this moment (no texts) proves nothing.
            for ($i = 0; $i -lt 6; $i++) {
                Start-Sleep -Milliseconds 500
                if (@(Get-SsoPasskeyWindow | Where-Object { $_.Handle -eq $w.Handle -and (@($_.Items).Count -or -not @($_.Texts).Count) }).Count) { continue }
                $State.Done = $true
                $todo = if ($choice -eq 'SecurityKey') { 'insert / touch the security key (and enter its PIN if asked)' } else { 'scan the QR code with your phone' }
                Write-Log "Passkey window: '$($w.Items[$pick.Index])' selected - now $todo." -ForegroundColor Green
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
