<#
    Entry point of the AWS RDS Blue/Green Deployment Manager.
    This file only loads the parts in src\ (ordinal order: 00-Header first, 99-Main last) - all the
    code lives there, one area per file. Start it with rds_bg_manager.bat or 'pwsh .\rds_bg_manager.ps1'.
    The parts must match src.manifest.json (SEC2-10): run 'pwsh .\dev\build.ps1 -Manifest' after every change
    in src\. A part that is missing, extra or altered stops the start. Updating a release: replace the WHOLE
    src\ folder and src.manifest.json together, never merge into them.
    This file deliberately has no '# VERSION:' header; the running version is $script:ToolVersion in
    src\00-Header.ps1, and the tool never replaces itself (it only opens the repository in a browser).
    $env:RDS_SRC_DIR overrides the parts folder and skips the manifest check (development only).
#>
$script:ScriptFilePath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
$script:RootPath = Split-Path -Parent $script:ScriptFilePath
$script:RdsEntryInvocation = $MyInvocation.InvocationName
$__rdsSrc = if ($env:RDS_SRC_DIR) { $env:RDS_SRC_DIR } else { Join-Path $script:RootPath 'src' }
$__rdsParts = [string[]]@(Get-ChildItem -LiteralPath $__rdsSrc -Filter '*.ps1' -File | ForEach-Object { $_.Name })
[Array]::Sort($__rdsParts, [StringComparer]::Ordinal)
if ($__rdsParts.Count -eq 0 -or $__rdsParts[-1] -notlike '99-*') { throw "No parts (or no 99-Main.ps1) in $__rdsSrc" }
if (-not $env:RDS_SRC_DIR) {
    # SEC2-10: same hash rule as build.ps1 (text, LF line endings, BOM ignored, UTF-8, SHA-256)
    $__rdsManifest = Join-Path $script:RootPath 'src.manifest.json'
    if (-not (Test-Path -LiteralPath $__rdsManifest)) { throw "src.manifest.json is missing - run: pwsh .\dev\build.ps1 -Manifest" }
    $__rdsExpected = @{}
    foreach ($__rdsEntry in @((Get-Content -LiteralPath $__rdsManifest -Raw -Encoding UTF8 | ConvertFrom-Json).parts)) {
        $__rdsExpected[[string]$__rdsEntry.name] = [string]$__rdsEntry.sha256
    }
    $__rdsBad = New-Object System.Collections.Generic.List[string]
    if ($__rdsExpected.Count -ne $__rdsParts.Count) { $__rdsBad.Add("the list of parts differs from the manifest ($($__rdsParts.Count) found, $($__rdsExpected.Count) listed)") }
    $__rdsUtf8 = New-Object System.Text.UTF8Encoding($false)
    $__rdsSha = [System.Security.Cryptography.SHA256]::Create()
    foreach ($__rdsName in $__rdsParts) {
        $__rdsText = [System.IO.File]::ReadAllText((Join-Path $__rdsSrc $__rdsName), $__rdsUtf8)
        if ($__rdsText.Length -gt 0 -and $__rdsText[0] -eq [char]0xFEFF) { $__rdsText = $__rdsText.Substring(1) }
        $__rdsText = $__rdsText -replace "`r`n", "`n"
        $__rdsHash = -join ($__rdsSha.ComputeHash($__rdsUtf8.GetBytes($__rdsText)) | ForEach-Object { $_.ToString('x2') })
        if (-not $__rdsExpected.ContainsKey($__rdsName) -or $__rdsExpected[$__rdsName] -ne $__rdsHash) { $__rdsBad.Add($__rdsName) }
    }
    if ($__rdsBad.Count -gt 0) {
        throw "Parts do not match src.manifest.json: $($__rdsBad -join '; '). Restore src\ from the release, or after your own edit run: pwsh .\dev\build.ps1 -Manifest"
    }
}
foreach ($__rdsPart in $__rdsParts) { . (Join-Path $__rdsSrc $__rdsPart) }
