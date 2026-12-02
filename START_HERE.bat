@echo off
setlocal
cd /d "%~dp0"

echo Starting AWS RDS Blue/Green Deployment Manager...

REM Full path to Windows PowerShell 5.1 (never a PATH lookup: a file named powershell.exe in the current folder would run)
set "WINPS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%WINPS%" (
    echo Windows PowerShell 5.1 was not found at "%WINPS%".
    pause
    exit /b 1
)

REM 1. Unblock PowerShell scripts if downloaded from internet/Teams
REM    (also src\*.ps1 - a zip downloaded from GitHub marks every file, and the loader dot-sources them)
set "RDS_ROOT=%~dp0"
"%WINPS%" -NoProfile -Command "Get-ChildItem -Path (Join-Path $env:RDS_ROOT 'rds_bg_manager*.ps1'),(Join-Path $env:RDS_ROOT 'src\*.ps1') -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue"

REM 2. Prefer PowerShell 7 (pwsh) if installed, fallback to Windows PowerShell 5.1.
REM    The pwsh path is taken from the PATH search, then used in full.
set "PWSH="
for %%P in (pwsh.exe) do if not "%%~$PATH:P"=="" set "PWSH=%%~$PATH:P"
if defined PWSH (
    "%PWSH%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0rds_bg_manager.ps1" %*
) else (
    "%WINPS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0rds_bg_manager.ps1" %*
)

if %ERRORLEVEL% neq 0 (
    echo.
    echo Script ended with exit code %ERRORLEVEL%.
    pause
)
