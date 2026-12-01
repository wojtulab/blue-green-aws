# --- REQUIRED PROGRAMS ---
# Shows what the tool needs and what is missing. Each install needs a 'y' and runs the shown winget command (winget checks
# the hash of the file; its licence questions and the Windows administrator prompt stay with the user). Without winget, or
# when it fails, the official page opens in the browser. The tool downloads no installer itself.
# Only missing programs can be installed: updating PowerShell 7 here could close open windows of this tool.

function Find-Application {
    param([string]$Name)
    return (Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
}

function Test-ConsoleInputRedirected {
    try { return [Console]::IsInputRedirected } catch { Write-RdsIgnored $_; return $false }
}

function Get-AwsCliStatus {
    try {
        $raw = "$(& aws --version 2>&1)"
    } catch {
        return [PSCustomObject]@{ Ok = $false; Text = 'AWS CLI not found - version 2 is required' }
    }
    if ($raw -notmatch 'aws-cli/(\d+)') { return [PSCustomObject]@{ Ok = $true; Text = 'AWS CLI found' } }
    if ([int]$Matches[1] -lt 2) { return [PSCustomObject]@{ Ok = $false; Text = 'AWS CLI v1 found - version 2 is required (uninstall v1, it can stay first on PATH)' } }
    return [PSCustomObject]@{ Ok = $true; Text = ($raw -split ' ')[0] }
}

function Get-RequiredPrograms {
    # WingetId '' = no winget package, only the page.
    $aws = Get-AwsCliStatus

    $ps = $PSVersionTable.PSVersion
    $psOk = $ps.Major -ge 7
    $psText = "this window runs $ps"
    if (-not $psOk -and (Find-Application -Name 'pwsh.exe')) {
        $psOk = $true
        $psText = "installed, but this window runs $ps - close the tool and use START_HERE.bat"
    }

    $browsers = @('Chrome', 'Edge' | Where-Object { Get-BrowserExecutable -BrowserName $_ })
    $kph = Test-KeePassHttpUp
    $keePass = $kph -or @("$env:ProgramFiles", "${env:ProgramFiles(x86)}" | Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'KeePass Password Safe 2\KeePass.exe')) }).Count -gt 0
    $forLogin = 'only for automatic SSO login'

    return @(
        [PSCustomObject]@{ Name = 'AWS CLI v2'; Need = 'required'; Ok = $aws.Ok; Status = $aws.Text
            WingetId = 'Amazon.AWSCLI'; Url = 'https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html' }
        [PSCustomObject]@{ Name = 'PowerShell 7'; Need = 'recommended, faster'; Ok = $psOk; Status = $psText
            WingetId = 'Microsoft.PowerShell'; Url = 'https://learn.microsoft.com/en-us/powershell/scripting/install/install-powershell-on-windows' }
        [PSCustomObject]@{ Name = 'Chrome or Edge'; Need = $forLogin; Ok = $browsers.Count -gt 0; Status = $(if ($browsers.Count) { $browsers -join ', ' } else { 'not found' })
            WingetId = 'Google.Chrome'; Url = 'https://www.google.com/chrome/' }
        [PSCustomObject]@{ Name = 'KeePass 2'; Need = $forLogin; Ok = $keePass; Status = $(if ($keePass) { 'found' } else { 'not found (a portable copy is seen only while it runs with KeePassHttp)' })
            WingetId = 'DominikReichl.KeePass'; Url = 'https://keepass.info/download.html' }
        [PSCustomObject]@{ Name = 'KeePassHttp plugin'; Need = $forLogin; Ok = $kph; Status = $(if ($kph) { 'answers' } else { 'no answer: KeePass closed or locked, or the plugin is not installed' })
            WingetId = ''; Url = 'https://github.com/pfn/keepasshttp' }
    )
}

function Update-SessionPath {
    # A new program is on the PATH of the registry, not of this window. Adds what is missing, removes and reorders nothing.
    param([string[]]$Registry = @([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User')))
    $sep = [System.IO.Path]::PathSeparator
    $parts = @($env:PATH -split [regex]::Escape($sep) | Where-Object { $_ })
    foreach ($dir in @($Registry | ForEach-Object { "$_" -split [regex]::Escape($sep) } | Where-Object { $_ })) {
        if ($parts -notcontains $dir) { $parts += $dir }
    }
    $env:PATH = $parts -join $sep
}

function Invoke-WingetInstall {
    # Runs in this console (progress, licence questions) and returns the exit code.
    param([string]$Path, [string]$Id)
    $p = Start-Process -FilePath $Path -ArgumentList "install --id $Id --exact --source winget" -NoNewWindow -PassThru -ErrorAction Stop
    $null = $p.Handle   # PowerShell 5.1 loses the exit code without it
    $p.WaitForExit()    # not -Wait: that also waits for programs the installer leaves running
    return $p.ExitCode
}

function Open-ProgramPage {
    param([string]$Url)
    try { Start-Process $Url -ErrorAction Stop } catch { Write-Host "  Could not open the browser - copy the address: $Url" -ForegroundColor Yellow }
}

function Install-RequiredProgram {
    param($Program)
    $winget = if ($global:IsWindowsOS -and $Program.WingetId) { Find-Application -Name 'winget.exe' }
    if ($winget) {
        Write-Host "  winget install --id $($Program.WingetId) --exact --source winget" -ForegroundColor Cyan
        Write-Host "  winget may show licence questions, and Windows may ask for administrator rights. Company computer: check its rules first." -ForegroundColor Gray
        $answer = Read-Host "  Install $($Program.Name) with this command? (y/N)"
        if ("$answer".Trim() -ieq 'y') {
            try {
                $code = Invoke-WingetInstall -Path $winget -Id $Program.WingetId
                $hex = '0x{0:X8}' -f [int]$code
                Write-Log "winget install $($Program.WingetId): exit code $hex" -NoConsole
                Update-SessionPath
                $now = Get-RequiredPrograms | Where-Object { $_.Name -eq $Program.Name }
                if ($now.Ok) {
                    Write-Host "  $($Program.Name): $($now.Status)" -ForegroundColor Green
                    return
                }
                $why = switch ($hex) {
                    '0x00000000' { 'winget has finished, but this window does not see the program yet - close the tool and start it again' }
                    { $_ -in '0x8A15010F', '0x8A15003A' } { "blocked by the policy of this computer ($hex) - ask your IT department" }
                    '0x8A15010C' { "cancelled ($hex)" }
                    { $_ -in '0x8A150109', '0x8A15010A' } { "Windows must be restarted ($hex)" }
                    default { "winget did not install it (exit code $hex, see its message above)" }
                }
            } catch {
                $why = "winget could not be started: $($_.Exception.Message)"
            }
            Write-Log "$($Program.Name): $why" -ForegroundColor Yellow
        }
    } elseif ($global:IsWindowsOS -and $Program.WingetId) {
        Write-Host "  winget is not available here (it comes with 'App Installer' from the Microsoft Store)." -ForegroundColor Yellow
    }
    Write-Host "  Official page: $($Program.Url)" -ForegroundColor Gray
    $answer = Read-Host "  Open this page in the browser to download it yourself? (y/N)"
    if ("$answer".Trim() -ieq 'y') { Open-ProgramPage -Url $Program.Url }
}

function Show-RequiredPrograms {
    # Plain text, not Show-Menu: it also runs at the start without AWS CLI, which the menu header needs.
    while ($true) {
        $all = @(Get-RequiredPrograms)
        $missing = @($all | Where-Object { -not $_.Ok })
        Write-Host ""
        Write-Host "  Required programs" -ForegroundColor Cyan
        Write-Host "  -----------------" -ForegroundColor DarkGray
        $n = 0
        foreach ($p in $all) {
            if ($p.Ok) {
                Write-Host "  [OK] $($p.Name) ($($p.Need)) - $($p.Status)" -ForegroundColor Green
            } else {
                $n++
                Write-Host "  [$n]  $($p.Name) ($($p.Need)) - $($p.Status)" -ForegroundColor $(if ($p.Need -eq 'required') { 'Red' } else { 'Yellow' })
            }
        }
        if (-not $missing.Count) {
            Write-Host "  Nothing is missing." -ForegroundColor Green
            Read-Host "Press Enter to go back" | Out-Null
            return
        }
        $answer = "$(Read-Host "Number of a missing program to install or download (Enter = back)")".Trim()
        if (-not $answer) { return }
        $i = $answer -as [int]
        if ($i -lt 1 -or $i -gt $missing.Count) {
            Write-Host "  Type a number from 1 to $($missing.Count)." -ForegroundColor Yellow
            continue
        }
        Install-RequiredProgram -Program $missing[$i - 1]
    }
}

function Test-StartupDependencies {
    $critical = $true
    Write-Host ""
    Write-Host "  Dependency check" -ForegroundColor Cyan
    Write-Host "  ----------------" -ForegroundColor DarkGray

    # PowerShell ISE check
    if ($psISE) {
        Write-Host "  [!!] PowerShell ISE is not supported (interactive TUI requires a standard console)." -ForegroundColor Red
        Write-Host "       Please run this script in Windows Terminal or PowerShell (pwsh.exe / powershell.exe)." -ForegroundColor Yellow
        return $false
    }

    # Console input redirected check
    if (Test-ConsoleInputRedirected) {
        Write-Host "  [!!] Console input is redirected. An interactive terminal is required." -ForegroundColor Red
        return $false
    }

    # PowerShell version
    $psVer = $PSVersionTable.PSVersion
    if ($psVer.Major -ge 7) {
        Write-Host "  [OK] PowerShell $($psVer.ToString())" -ForegroundColor Green
    } elseif ($psVer.Major -ge 5) {
        Write-Host "  [OK] PowerShell $($psVer.ToString())  (PowerShell 7 recommended: Settings -> Required programs)" -ForegroundColor Yellow
    } else {
        Write-Host "  [!!] PowerShell $($psVer.ToString()) is not supported — please upgrade to 5.1 or 7+." -ForegroundColor Red
        $critical = $false
    }

    # AWS CLI: without it nothing works, so the list of programs is offered at once
    $aws = Get-AwsCliStatus
    if (-not $aws.Ok) {
        Write-Host "  [!!] $($aws.Text)" -ForegroundColor Red
        $answer = Read-Host "  Show the required programs, with the option to install them? (Y/n)"
        if ($answer -notmatch '^\s*[nN]') {
            Show-RequiredPrograms
            $aws = Get-AwsCliStatus
        }
    }
    if ($aws.Ok) { Write-Host "  [OK] $($aws.Text)" -ForegroundColor Green } else { $critical = $false }

    Write-StartupAwsConfigStatus

    Write-Host ""
    return $critical
}
