function Select-RDSInstance-Live {
    # Wrapper for legacy/specific calls using the new engine
    param (
        [array]$Instances, # Used only for the first render; F5 refresh always re-fetches via Get-CachedRDSInstances -Force
        [string]$Title = "Select Instance"
    )

    $currentItems = if ($Instances) { @($Instances) } else { @(Get-CachedRDSInstances) }
    # PS-5: an empty list after a failed refresh is not the same as "no instances" - say so
    $listError = Get-RDSInstancesCacheError
    if ($listError -and @($currentItems).Count -eq 0) {
        Write-Host "The instance list could not be read: $listError" -ForegroundColor Red
        Write-Host "Check the profile, the SSO login and the permissions (rds:DescribeDBInstances), then press F5 to retry." -ForegroundColor Yellow
    }
    if ($currentItems.Count -eq 0) { return $null }

    $header = {
        param($SearchString, $TotalItems, $FilteredCount)
        $lines = @(Get-Header-Lines)
        $lines += Get-AnsiString "$Title" -Color Cyan
        $lines += Get-AnsiString "Search filter: $SearchString" -Color Yellow
        $lines += Get-AnsiString "Showing $FilteredCount / $TotalItems items" -Color DarkGray
        $lines += Get-AnsiString "--------------------------------------------------" -Color DarkGray
        return $lines
    }.GetNewClosure()

    while ($true) {
        $raw = Invoke-InteractiveViewportSelection -Items $currentItems -HeaderContent $header -FilterProperties @("DBInstanceIdentifier", "Engine") -ReturnIndex
        $r = Resolve-MenuResult -Result $raw -Count $currentItems.Count
        if ($r.Action -eq 'Refresh') {
            $currentItems = @(Get-CachedRDSInstances -Force)
            if ($currentItems.Count -eq 0) { return $null }
            continue
        }
        if ($r.Action -ne 'Selected') { return $null }   # ESC, or F1 (Resolve-MenuResult set the restart flag)
        return $currentItems[$r.Index]
    }
}

function Get-InstOpsBGRoleLabel {
    # Blue/Green role of an instance, including Aurora (cluster ARN) deployments.
    param($Instance, [object[]]$BGDeployments)
    $role = Get-Instance-BG-Role -InstanceIdentifier $Instance.DBInstanceIdentifier -BGDeployments $BGDeployments
    if ($role) { return $role }
    $cid = [string]$Instance.DBClusterIdentifier
    if (-not $cid) { return $null }
    foreach ($bg in @($BGDeployments | Where-Object { $_ })) {
        $s = Get-RdsArnInfo -Arn ([string]$bg.Source)
        $t = Get-RdsArnInfo -Arn ([string]$bg.Target)
        if ($s.Type -eq 'cluster' -and $s.Id -eq $cid) { return "Blue (Source cluster)" }
        if ($t.Type -eq 'cluster' -and $t.Id -eq $cid) { return "Green (Target cluster)" }
    }
    return $null
}

function Select-RdsInstanceList {
    <#
    .DESCRIPTION
    DB instance(s) from the list, Blue/Green members in green. Enter = the highlighted one, SPACE / Ctrl+A =
    several (type to filter, F5 re-reads, F1 restart). -Single = one instance only (no ticking).
    Returns the instance objects, nothing on cancel.
    #>
    param([string]$Title = 'Select DB instance(s) (F5 = refresh)', [switch]$Single)
    $force = $false
    while ($true) {
        [void](Update-RdsAndBGCacheParallel -Force:$force)
        $instances = @(Get-CachedRDSInstances -Force:$force | Where-Object { $_ })
        $force = $false
        if ($instances.Count -eq 0) {
            Write-Host "No instances found." -ForegroundColor Yellow
            Read-Host "Press Enter to menu..."
            return
        }
        $bgs = Get-BlueGreenDeployments
        $options = @(foreach ($inst in $instances) {
            $label = "$($inst.DBInstanceIdentifier) ($($inst.Engine)) [$($inst.DBInstanceStatus)]"
            $role = Get-InstOpsBGRoleLabel -Instance $inst -BGDeployments $bgs
            if ($role) { [PSCustomObject]@{ Label = "$label [$role]"; Color = 'Green' } } else { [PSCustomObject]@{ Label = $label; Color = 'Gray' } }
        })
        $raw = if ($Single) { Show-Menu -Title $Title -Options $options -EnableFilter } else { Show-Menu -Title $Title -Options $options -EnableFilter -MultiSelect }
        $r = Resolve-MenuResult -Result $raw -Count $options.Count -MultiSelect:(-not $Single)
        if ($r.Action -eq 'Refresh') { $force = $true; continue }
        if ($r.Action -ne 'Selected') { return }   # Cancel / ESC / F1 (restart flag already set)
        foreach ($i in @($r.Indices)) { $instances[$i] }
        return
    }
}

# --- REPORT EXPORT (CSV / HTML / JSON) ---
# Export-Report is called by every report. Helpers below are pure (no prompts) so they can be tested.

function global:Get-ExportReportsDirectory {
    <#
    .DESCRIPTION
    Folder where reports and downloaded files are written by default: <script folder>\reports
    (falls back to the current folder when the script path is unknown).
    #>
    $base = if (Get-RdsRootPath) { Get-RdsRootPath } else { $PSScriptRoot }
    if ([string]::IsNullOrWhiteSpace($base)) { $base = (Get-Location).ProviderPath }
    return (Join-Path $base 'reports')
}

function global:Get-ExportSafeFileName {
    <#
    .DESCRIPTION
    Replaces characters that are invalid in file names (on Windows AND elsewhere: \ / : * ? " < > |
    and control characters) with '_'. Returns 'report' for an empty result.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Name)
    if ($null -eq $Name) { $Name = '' }
    $invalid = @([System.IO.Path]::GetInvalidFileNameChars()) + @([char[]]'\/:*?"<>|')
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Name.ToCharArray()) {
        if (($invalid -contains $ch) -or [char]::IsControl($ch)) { [void]$sb.Append('_') } else { [void]$sb.Append($ch) }
    }
    $out = $sb.ToString().Trim().TrimEnd('.')
    if ([string]::IsNullOrWhiteSpace($out)) { $out = 'report' }
    return $out
}

function global:Get-ExportFileBaseName {
    <#
    .DESCRIPTION
    Default export file name (without extension): <DefaultFileName>_<profile>_<account>_<yyyyMMdd-HHmmss>,
    with invalid file-name characters replaced. A trailing timestamp that callers used to append
    ('-yyyyMMdd-HHmm' from Get-TimeStamp) is removed so the name does not carry two timestamps.
    #>
    param([string]$DefaultFileName, [datetime]$Now = (Get-Date))
    $name = "$DefaultFileName" -replace '[-_]\d{8}-\d{4,6}$', ''
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'report' }
    $parts = @($name)
    if (-not [string]::IsNullOrWhiteSpace($global:AWSProfile)) { $parts += [string]$global:AWSProfile }
    if (-not [string]::IsNullOrWhiteSpace($global:AWSAccountId)) { $parts += [string]$global:AWSAccountId }
    $parts += $Now.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
    return (Get-ExportSafeFileName -Name ($parts -join '_'))
}

function global:ConvertTo-ExportCell {
    <#
    .DESCRIPTION
    Flattens one value for a CSV/HTML cell: $null -> '', dates -> ISO 8601, arrays -> elements joined
    with '; ' (each element flattened), objects/hashtables -> compact JSON, everything else -> string.
    Without this, nested values were exported as 'System.Object[]'.
    #>
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [string]) { return $Value }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-ddTHH:mm:ssK', [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [bool]) { return $(if ($Value) { 'True' } else { 'False' }) }
    if ($Value -is [System.IFormattable] -and $Value.GetType().IsValueType) {
        return $Value.ToString($null, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        try { return (ConvertTo-Json -InputObject $Value -Compress -Depth 5) } catch { return "$Value" }
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = foreach ($v in $Value) { ConvertTo-ExportCell -Value $v }
        return (@($items) -join '; ')
    }
    if ($Value.GetType().FullName -eq 'System.Management.Automation.PSCustomObject') {
        try { return (ConvertTo-Json -InputObject $Value -Compress -Depth 5) } catch { return "$Value" }
    }
    return "$Value"
}

function global:Get-ExportRowValue {
    # Value of one column of one row (hashtable key or object property); $null when missing.
    param($Row, [string]$Column)
    if ($null -eq $Row) { return $null }
    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.Contains($Column)) { return $Row[$Column] }
        return $null
    }
    if ($Row -is [string] -or $Row.GetType().IsValueType) {
        if ($Column -eq 'Value') { return $Row }
        return $null
    }
    $p = $Row.PSObject.Properties[$Column]
    if ($p) { return $p.Value }
    return $null
}

function global:Get-ExportColumns {
    <#
    .DESCRIPTION
    Union of the property names over ALL rows, in order of first appearance (rows of a report do not
    always have the same properties). Scalar rows (strings/numbers) get the column 'Value'.
    #>
    param([array]$Data)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $cols = New-Object System.Collections.Generic.List[string]
    foreach ($row in @($Data)) {
        if ($null -eq $row) { continue }
        $names = @()
        if ($row -is [System.Collections.IDictionary]) { $names = @($row.Keys | ForEach-Object { [string]$_ }) }
        elseif ($row -is [string] -or $row.GetType().IsValueType) { $names = @('Value') }
        else { $names = @($row.PSObject.Properties | Where-Object { $_.MemberType -ne 'Method' } | ForEach-Object { $_.Name }) }
        foreach ($n in $names) { if ($seen.Add($n)) { $cols.Add($n) } }
    }
    return $cols.ToArray()
}

function global:Protect-ExportCsvCell {
    <#
    .DESCRIPTION
    CSV formula-injection guard: a value starting with = + - @ (or TAB / CR) is prefixed with a single
    quote so spreadsheet applications show it as text instead of evaluating it. Plain numbers such
    as -5 or -0.25 are left alone.
    #>
    param([AllowEmptyString()][AllowNull()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ($Text -match '^[=+\-@\t\r\n]' -and $Text -notmatch '^[+-]?\d+([.,]\d+)?([eE][+-]?\d+)?$') { return "'" + $Text }
    return $Text
}

function global:ConvertTo-ExportCsv {
    <#
    .DESCRIPTION
    CSV text (RFC 4180, every field quoted, CRLF) with flattened values and the formula guard.
    Returns @{ Text; GuardedCells }.
    -TextColumns: in these columns a value like 16.10 (digits, one dot or comma, digits) is written as ="16.10" so Excel
    keeps it as text (16.10 -> 16.1, 16.4 -> a date in pl-PL). Nothing else gets this exception.
    #>
    param([array]$Data, [string[]]$Columns, [string[]]$TextColumns = @())
    if (-not $Columns) { $Columns = Get-ExportColumns -Data $Data }
    $sb = New-Object System.Text.StringBuilder
    $guarded = 0
    $q = { param($s) '"' + ($s -replace '"', '""') + '"' }
    [void]$sb.Append((@($Columns | ForEach-Object { & $q (Protect-ExportCsvCell -Text $_) }) -join ','))
    [void]$sb.Append("`r`n")
    foreach ($row in @($Data)) {
        if ($null -eq $row) { continue }
        $cells = foreach ($c in $Columns) {
            $flat = ConvertTo-ExportCell -Value (Get-ExportRowValue -Row $row -Column $c)
            if ($c -in $TextColumns -and $flat -match '^\d+[.,]\d+$') { & $q ('="' + $flat + '"'); continue }
            $safe = Protect-ExportCsvCell -Text $flat
            if ($safe -ne $flat) { $guarded++ }
            & $q $safe
        }
        [void]$sb.Append((@($cells) -join ','))
        [void]$sb.Append("`r`n")
    }
    return [PSCustomObject]@{ Text = $sb.ToString(); GuardedCells = $guarded }
}

function global:ConvertTo-ExportJson {
    <#
    .DESCRIPTION
    JSON array of the rows (ConvertTo-Json -Depth 8). Top-level DateTime properties are written as
    ISO 8601 strings so Windows PowerShell 5.1 does not produce '\/Date(...)\/' values.
    #>
    param([array]$Data)
    $rows = foreach ($row in @($Data)) {
        if ($null -eq $row) { continue }
        if ($row -is [string] -or $row.GetType().IsValueType -or $row -is [System.Collections.IDictionary]) { $row; continue }
        $o = [ordered]@{}
        foreach ($p in @($row.PSObject.Properties | Where-Object { $_.MemberType -ne 'Method' })) {
            $v = $p.Value
            if ($v -is [datetime]) { $v = ConvertTo-ExportCell -Value $v }
            $o[$p.Name] = $v
        }
        [PSCustomObject]$o
    }
    $arr = @($rows)
    if ($arr.Count -eq 0) { return '[]' }
    $json = ConvertTo-Json -InputObject $arr -Depth 8
    # PS 5.1 serialises a one-element array as the element itself - keep it an array
    if (-not $json.TrimStart().StartsWith('[')) { $json = "[`r`n$json`r`n]" }
    return $json
}

function global:Write-ExportTextFile {
    # Writes text as UTF-8 (explicit encoding: the 5.1 defaults are ANSI/UTF-16). -Bom for Excel CSV.
    param([Parameter(Mandatory = $true)][string]$Path, [AllowEmptyString()][string]$Text, [switch]$Bom)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    if ($dir -and -not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
    [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding([bool]$Bom)))
    return $full
}

function global:ConvertTo-ExportHtml {
    param([array]$Data, [string]$Title, [string[]]$Columns)
    if (-not $Columns) { $Columns = Get-ExportColumns -Data $Data }
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $titleHtml = & $enc $Title
    $creator = & $enc ([Environment]::UserName -replace '^.*\\' -replace '@.*$')
    $ctx = @()
    if ($global:AWSProfile) { $ctx += "Profile: $(& $enc $global:AWSProfile)" }
    if ($global:AWSAccountId) { $ctx += "Account: $(& $enc $global:AWSAccountId)" }
    $ctxText = if ($ctx.Count -gt 0) { ' | ' + ($ctx -join ' | ') } else { '' }
    $rowCount = @($Data | Where-Object { $null -ne $_ }).Count

    $htmlSb = [System.Text.StringBuilder]::new()
    [void]$htmlSb.AppendLine(@"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:">
<title>$titleHtml</title>
<style>
  body { font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; margin: 20px; background: #fafbfc; color: #333; }
  h2 { color: #1e3a5f; margin-bottom: 4px; }
  .meta { color: #888; font-size: 0.85em; margin-bottom: 12px; }
  .bar { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; margin-bottom: 10px; }
  .bar input[type=text] { padding: 6px 10px; border: 1px solid #b8c2cc; border-radius: 4px; min-width: 260px; }
  .bar button, .bar summary { padding: 5px 12px; border: 1px solid #b8c2cc; border-radius: 4px; background: #fff; cursor: pointer; }
  .bar details { position: relative; }
  .bar details div { position: absolute; z-index: 20; background: #fff; border: 1px solid #b8c2cc; border-radius: 4px; padding: 8px 12px; max-height: 60vh; overflow: auto; box-shadow: 0 2px 8px rgba(0,0,0,.2); white-space: nowrap; }
  .bar details label { display: block; padding: 2px 0; }
  #cnt { color: #555; font-size: 0.9em; }
  .wrap { overflow: auto; max-height: 80vh; box-shadow: 0 1px 4px rgba(0,0,0,0.15); }
  table { border-collapse: separate; border-spacing: 0; width: 100%; }
  th { background: #1e3a5f; color: #fff; padding: 8px 12px; text-align: left; font-weight: 600; position: sticky; top: 0; z-index: 2; white-space: nowrap; user-select: none; }
  th.s { cursor: pointer; }
  th.asc::after { content: ' \25B2'; } th.desc::after { content: ' \25BC'; }
  tr.f th { background: #dfe6ee; padding: 4px 6px; z-index: 2; }
  tr.f input, tr.f select { width: 100%; box-sizing: border-box; padding: 3px 4px; font-size: 0.9em; }
  td { padding: 7px 12px; border-bottom: 1px solid #d5dbe2; vertical-align: top; line-height: 1.45; max-width: 420px; overflow-wrap: anywhere; background: #fff; }
  tr.alt td { background: #eaf0f7; }
  tr:hover td { background: #d4e6fb; }
  tr.on td { background: #fff1b8; }
  td.sel, th:first-child { width: 28px; text-align: center; }
  td.dim { color: #b5bcc4; }
  .pill, .chip { display: inline-block; padding: 1px 9px; border-radius: 10px; font-size: 0.88em; white-space: nowrap; }
  .chip { margin: 0 4px 2px 0; border-radius: 4px; font-weight: 600; font-size: 0.8em; }
  .ok { background: #d3f0dc; color: #14602e; } .warn { background: #ffe9b8; color: #7a4a00; }
  .bad { background: #f9d0d0; color: #8a1414; } .neu { background: #e3e7ec; color: #444; }
  [hidden] { display: none !important; }
  .footer { color: #888; font-size: 0.8em; margin-top: 12px; }
</style>
</head>
<body>
<h2>$titleHtml</h2>
<div class="meta">Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | Created by: $creator$ctxText</div>
<div class="bar">
  <input type="text" id="q" placeholder="Search all columns (space = AND)">
  <label><input type="checkbox" id="so"> selected only</label>
  <details><summary>Columns</summary><div id="cols"></div></details>
  <button id="clr">Clear filters</button>
  <button id="dsel">Deselect all</button>
  <button id="csv">Download CSV (selected, else visible)</button>
  <span id="cnt"></span>
</div>
<div class="wrap"><table id="t">
<thead><tr>
"@)
    foreach ($prop in $Columns) {
        [void]$htmlSb.AppendLine("  <th>$(& $enc $prop)</th>")
    }
    [void]$htmlSb.AppendLine("</tr></thead>")
    [void]$htmlSb.AppendLine("<tbody>")
    foreach ($row in @($Data)) {
        if ($null -eq $row) { continue }
        [void]$htmlSb.Append("<tr>")
        foreach ($prop in $Columns) {
            $val = ConvertTo-ExportCell -Value (Get-ExportRowValue -Row $row -Column $prop)
            [void]$htmlSb.Append("<td>$(& $enc $val)</td>")
        }
        [void]$htmlSb.AppendLine("</tr>")
    }
    [void]$htmlSb.AppendLine("</tbody></table></div>")
    [void]$htmlSb.AppendLine("<div class='footer'>Rows: $rowCount | AWS RDS Blue/Green Deployment Manager</div>")
    [void]$htmlSb.AppendLine(@'
<script>
(function () {
  const $ = id => document.getElementById(id);
  const t = $('t'), tb = t.tBodies[0], hr = t.tHead.rows[0];
  const rows = [].slice.call(tb.rows);
  const el = (tag, cls, txt) => { const e = document.createElement(tag); if (cls) e.className = cls; if (txt != null) e.textContent = txt; return e; };
  const hue = s => { let h = 0; for (let i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) >>> 0; return h % 10; };
  const pal = document.head.appendChild(el('style'));
  for (let k = 0; k < 10; k++) pal.textContent += '.p' + k + '{background:hsl(' + k * 36 + ',65%,88%);color:hsl(' + k * 36 + ',55%,25%)}';
  const ST_BAD = /fail|stopped|error|incompatible|deleting|terminated|inaccessible|unavailable/i,
        ST_WARN = /stopping|pending|modifying|upgrading|backing|rebooting|creating|switching|storage-optim|configuring/i,
        ST_OK = /^(available|running|active|in-use|completed|enabled|associated)$/i,
        FLAG_BAD = /^(NOENC|PUBLIC|PUBLIC-IP|UNENC-VOL|NO-BACKUP)$/;

  const th0 = el('th'), all = el('input'); all.type = 'checkbox'; th0.appendChild(all); hr.insertBefore(th0, hr.firstChild);
  const names = [].map.call(hr.cells, c => c.textContent), n = names.length;

  rows.forEach(r => {
    const cb = el('input'); cb.type = 'checkbox'; cb.addEventListener('change', () => { r.classList.toggle('on', cb.checked); apply(); });
    r.insertCell(0).className = 'sel'; r.cells[0].appendChild(cb);
    const parts = [];
    for (let i = 1; i < n; i++) {
      const td = r.cells[i], v = td.textContent, nm = names[i];
      td.dataset.v = v; parts.push(v);
      if (v === '-' || v === '') { td.className = 'dim'; continue; }
      if (nm === 'Type' || nm === 'Profile') { td.textContent = ''; td.appendChild(el('span', 'pill p' + hue(v), v)); }
      else if (nm === 'Status') { td.textContent = ''; td.appendChild(el('span', 'pill ' + (ST_BAD.test(v) ? 'bad' : ST_WARN.test(v) ? 'warn' : ST_OK.test(v) ? 'ok' : 'neu'), v)); }
      else if (nm === 'Flags') { td.textContent = ''; v.split(/[\s,]+/).forEach(f => { if (f) td.appendChild(el('span', 'chip ' + (FLAG_BAD.test(f) ? 'bad' : 'warn'), f)); }); }
    }
    r.dataset.s = parts.join('\u0001').toLowerCase();
  });

  const fr = t.tHead.insertRow(); fr.className = 'f'; const fils = [];
  for (let i = 0; i < n; i++) {
    const th = el('th'); fr.appendChild(th); fils.push(null);
    if (i === 0) continue;
    const ks = Object.keys(rows.reduce((o, r) => (o[r.cells[i].dataset.v] = 1, o), {})).sort();
    let f;
    if (ks.length <= 15) { f = el('select'); f.add(new Option('', '')); ks.forEach(k => f.add(new Option(k, k))); }
    else { f = el('input'); f.placeholder = 'filter'; }
    f.addEventListener('input', apply); th.appendChild(f); fils[i] = f;
  }
  [].forEach.call(fr.cells, c => c.style.top = hr.offsetHeight + 'px');

  function apply() {
    const terms = $('q').value.toLowerCase().split(/\s+/).filter(Boolean), so = $('so').checked;
    let vis = 0, sel = 0, alt = 0;
    rows.forEach(r => {
      const on = r.cells[0].firstChild.checked; if (on) sel++;
      let ok = (!so || on) && terms.every(x => r.dataset.s.indexOf(x) >= 0);
      for (let i = 1; ok && i < n; i++) {
        const v = fils[i].value; if (!v) continue;
        const c = r.cells[i].dataset.v;
        ok = fils[i].tagName === 'SELECT' ? c === v : c.toLowerCase().indexOf(v.toLowerCase()) >= 0;
      }
      r.hidden = !ok;
      if (ok) { vis++; r.classList.toggle('alt', alt++ % 2 === 1); }
    });
    $('cnt').textContent = vis + ' / ' + rows.length + ' rows, ' + sel + ' selected';
  }

  let sc = -1, sd = 1;
  const cmp = (a, b) => (a !== '' && b !== '' && !isNaN(a) && !isNaN(b)) ? a - b : a.localeCompare(b, undefined, { numeric: true });
  for (let i = 1; i < n; i++) {
    hr.cells[i].classList.add('s');
    hr.cells[i].addEventListener('click', () => {
      sd = sc === i ? -sd : 1; sc = i;
      [].forEach.call(hr.cells, c => c.classList.remove('asc', 'desc')); hr.cells[i].classList.add(sd > 0 ? 'asc' : 'desc');
      rows.sort((a, b) => cmp(a.cells[i].dataset.v, b.cells[i].dataset.v) * sd).forEach(r => tb.appendChild(r));
      apply();
    });
  }

  const colStyle = document.head.appendChild(el('style'));
  const hid = new Set();
  for (let i = 1; i < n; i++) {
    const lb = el('label'), cb = el('input'); cb.type = 'checkbox'; cb.checked = true;
    cb.addEventListener('change', () => {
      cb.checked ? hid.delete(i) : hid.add(i);
      colStyle.textContent = [...hid].map(k => '#t th:nth-child(' + (k + 1) + '),#t td:nth-child(' + (k + 1) + '){display:none}').join('');
    });
    lb.appendChild(cb); lb.appendChild(document.createTextNode(' ' + names[i])); $('cols').appendChild(lb);
  }

  all.addEventListener('change', () => { rows.forEach(r => { if (!r.hidden) { r.cells[0].firstChild.checked = all.checked; r.classList.toggle('on', all.checked); } }); apply(); });
  $('q').addEventListener('input', apply); $('so').addEventListener('change', apply);
  $('clr').addEventListener('click', () => { $('q').value = ''; $('so').checked = false; fils.forEach(f => f && (f.value = '')); apply(); });
  $('dsel').addEventListener('click', () => { all.checked = false; rows.forEach(r => { r.cells[0].firstChild.checked = false; r.classList.remove('on'); }); apply(); });
  $('csv').addEventListener('click', () => {
    const picked = rows.filter(r => r.cells[0].firstChild.checked), src = picked.length ? picked : rows.filter(r => !r.hidden);
    const cols = []; for (let i = 1; i < n; i++) if (!hid.has(i)) cols.push(i);
    const guard = s => (/^[=+\-@\t\r\n]/.test(s) && !/^[+-]?\d+([.,]\d+)?([eE][+-]?\d+)?$/.test(s)) ? "'" + s : s;
    const q = s => '"' + guard(String(s)).replace(/"/g, '""') + '"';
    const csv = [cols.map(i => q(names[i]))].concat(src.map(r => cols.map(i => q(r.cells[i].dataset.v)))).map(l => l.join(',')).join('\r\n');
    const a = el('a'); a.href = URL.createObjectURL(new Blob(['\ufeff' + csv], { type: 'text/csv' })); a.download = document.title + '-selected.csv'; a.click();
  });
  apply();
})();
</script>
'@)
    [void]$htmlSb.AppendLine("</body></html>")
    return $htmlSb.ToString()
}

function global:Get-XlsxColumnName {
    param([int]$Index)   # 0 -> A
    $s = ''
    $i = $Index + 1
    while ($i -gt 0) { $m = ($i - 1) % 26; $s = [char](65 + $m) + $s; $i = [int][Math]::Floor(($i - 1) / 26) }
    return $s
}

function global:ConvertTo-XmlText {
    param([string]$Text)
    $t = [regex]::Replace("$Text", '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
    return [System.Security.SecurityElement]::Escape($t)
}

function global:Write-SimpleXlsx {
    <#
    .DESCRIPTION
    Minimal .xlsx (one sheet, every value stored as TEXT so 14.22 or 8.4.11 never turn into numbers or dates; bold
    wrapped header, frozen). No Excel and no module needed. Rows: objects; columns taken from -Headers.
    #>
    param([string]$Path, [string[]]$Headers, [object[]]$Rows, [string]$SheetName = 'Sheet1', [string[]]$Labels = $Headers)
    Add-Type -AssemblyName System.IO.Compression
    $safeSheet = ([string]$SheetName -replace '[:\\/\?\*\[\]]', '_').Trim()
    if (-not $safeSheet) { $safeSheet = 'Sheet1' }
    if ($safeSheet.Length -gt 31) { $safeSheet = $safeSheet.Substring(0, 31) }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">')
    [void]$sb.Append('<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>')
    [void]$sb.Append('<cols>')
    for ($c = 0; $c -lt $Headers.Count; $c++) {
        $maxLen = ([string]$Labels[$c]).Length
        foreach ($row in @($Rows | Select-Object -First 200)) {
            $vl = ("$($row.($Headers[$c]))").Length
            if ($vl -gt $maxLen) { $maxLen = $vl }
        }
        $w = [math]::Max(12, [math]::Min(48, $maxLen + 4))
        [void]$sb.Append("<col min=""$($c + 1)"" max=""$($c + 1)"" width=""$w"" customWidth=""1""/>")
    }
    [void]$sb.Append('</cols><sheetData><row r="1">')
    for ($c = 0; $c -lt $Headers.Count; $c++) {
        [void]$sb.Append("<c r=""$(Get-XlsxColumnName $c)1"" s=""1"" t=""inlineStr""><is><t xml:space=""preserve"">$(ConvertTo-XmlText $Labels[$c])</t></is></c>")
    }
    [void]$sb.Append('</row>')
    $r = 1
    foreach ($row in @($Rows)) {
        $r++
        [void]$sb.Append("<row r=""$r"">")
        for ($c = 0; $c -lt $Headers.Count; $c++) {
            $v = "$($row.($Headers[$c]))"
            if ($v -eq '') { continue }
            [void]$sb.Append("<c r=""$(Get-XlsxColumnName $c)$r"" t=""inlineStr""><is><t xml:space=""preserve"">$(ConvertTo-XmlText $v)</t></is></c>")
        }
        [void]$sb.Append('</row>')
    }
    [void]$sb.Append('</sheetData></worksheet>')

    $parts = [ordered]@{
        '[Content_Types].xml'        = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>'
        '_rels/.rels'                = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>'
        'xl/workbook.xml'            = "<?xml version=""1.0"" encoding=""UTF-8"" standalone=""yes""?><workbook xmlns=""http://schemas.openxmlformats.org/spreadsheetml/2006/main"" xmlns:r=""http://schemas.openxmlformats.org/officeDocument/2006/relationships""><sheets><sheet name=""$(ConvertTo-XmlText $safeSheet)"" sheetId=""1"" r:id=""rId1""/></sheets></workbook>"
        'xl/_rels/workbook.xml.rels' = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>'
        'xl/styles.xml'              = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1" applyAlignment="1"><alignment vertical="top" wrapText="1"/></xf></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>'
        'xl/worksheets/sheet1.xml'   = $sb.ToString()
    }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.tmp-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $fs = [System.IO.File]::Open($tmp, [System.IO.FileMode]::CreateNew)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($name in $parts.Keys) {
                $e = $zip.CreateEntry($name)
                $w = New-Object System.IO.StreamWriter($e.Open(), $utf8)
                try { $w.Write([string]$parts[$name]) } finally { $w.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    [System.IO.File]::Move($tmp, $Path)
}

function Export-Report {
    <#
    .DESCRIPTION
    Offers to export report rows as CSV, HTML or JSON (UTF-8). Default file:
    reports\<DefaultFileName>_<profile>_<account>_<yyyyMMdd-HHmmss>.<ext>; asks before overwriting.
    Optional: -SkipPrompt (the caller already asked, e.g. the monitor's F2), -Format CSV|HTML|JSON,
    -Path (skips the path prompt), -Force (overwrite without asking).
    The path of the written file is kept in $global:LastExportReportPath ($null when nothing was written).
    #>
    param (
        [array]$Data,
        [string]$DefaultFileName,
        [switch]$SkipPrompt,
        [string]$Format = '',      # CSV | HTML | JSON; empty = ask
        [string]$Path,
        [switch]$Force,
        [string[]]$TextColumns = @()   # CSV: columns whose NN.NN values stay text in Excel (ConvertTo-ExportCsv)
    )

    $global:LastExportReportPath = $null
    if (!$Data -or $Data.Count -eq 0) { return }
    if ($Format -and @('CSV', 'HTML', 'JSON', 'XLSX') -notcontains $Format) { throw "Export-Report: unknown format '$Format' (CSV, HTML, JSON or XLSX)." }
    if ($Format) { $Format = $Format.ToUpperInvariant() }

    if (-not $SkipPrompt) {
        $userInput = Read-Host "Press Enter to menu, or 'E' to export data"
        if ($userInput -ne 'E' -and $userInput -ne 'e') { return }
    }

    if (-not $Format) {
        Write-Host "`nSelect Export Format:"
        Write-Host "1. CSV"
        Write-Host "2. HTML"
        Write-Host "3. JSON"
        Write-Host "4. XLSX"
        $choice = "$(Read-Host 'Select (1/2/3/4)')".Trim()
        switch ($choice) {
            '1' { $Format = 'CSV' }
            '2' { $Format = 'HTML' }
            '3' { $Format = 'JSON' }
            '4' { $Format = 'XLSX' }
            default {
                Write-Host "Invalid format. Export cancelled." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..." | Out-Null
                return
            }
        }
    }
    $ext = switch ($Format) { 'CSV' { '.csv' } 'HTML' { '.html' } 'XLSX' { '.xlsx' } default { '.json' } }

    $baseName = Get-ExportFileBaseName -DefaultFileName $DefaultFileName
    $defaultPath = Join-Path (Get-ExportReportsDirectory) "$baseName$ext"
    if (-not $Path) {
        $Path = "$(Read-Host "Enter output file path (default: $defaultPath)")".Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($Path)) { $Path = $defaultPath }
    }

    try {
        # An existing folder -> default file name inside it
        if (Test-Path -LiteralPath $Path -PathType Container) { $Path = Join-Path $Path "$baseName$ext" }

        if ((Test-Path -LiteralPath $Path -PathType Leaf) -and -not $Force) {
            $ow = "$(Read-Host "File '$Path' already exists. Overwrite? (y/N)")".Trim()
            if ($ow -ne 'y' -and $ow -ne 'Y') {
                Write-Host "Export cancelled - existing file kept." -ForegroundColor Yellow
                Read-Host "Press Enter to menu..." | Out-Null
                return
            }
        }

        $title = Get-ExportSafeFileName -Name ([System.IO.Path]::GetFileNameWithoutExtension($Path))
        $columns = Get-ExportColumns -Data $Data
        $note = $null
        if ($Format -eq 'CSV') {
            $csv = ConvertTo-ExportCsv -Data $Data -Columns $columns -TextColumns $TextColumns
            $written = Write-ExportTextFile -Path $Path -Text $csv.Text -Bom   # BOM: Excel detects UTF-8
            $note = "Note: CSV cells starting with = + - @ are prefixed with a single quote (formula-injection guard); $($csv.GuardedCells) cell(s) affected."
        } elseif ($Format -eq 'HTML') {
            $html = ConvertTo-ExportHtml -Data $Data -Title $title -Columns $columns
            $written = Write-ExportTextFile -Path $Path -Text $html
        } elseif ($Format -eq 'XLSX') {
            Write-SimpleXlsx -Path $Path -Headers $columns -Rows $Data -SheetName $title
            $written = [System.IO.Path]::GetFullPath($Path)
        } else {
            $json = ConvertTo-ExportJson -Data $Data
            $written = Write-ExportTextFile -Path $Path -Text $json
        }
        $global:LastExportReportPath = $written
        Write-Host "Exported $(@($Data).Count) row(s) to $written" -ForegroundColor Green
        if ($note) { Write-Host $note -ForegroundColor DarkGray }
    } catch {
        Write-Host "Export failed: $($_.Exception.Message)" -ForegroundColor Red
    }
    Read-Host "Press Enter to menu..." | Out-Null
}

function global:Receive-UpdateCheck {
    # Non-blocking: collects the background version check (Start-UpdateCheckJob) once it has finished.
    # Returns $true only at the moment a newer version is found ($global:UpdateAvailable), so the menu redraws once.
    if (-not $global:UpdateCheckJob -or [string]$global:UpdateCheckJob.State -in @('NotStarted', 'Running')) { return $false }
    $job = $global:UpdateCheckJob
    $global:UpdateCheckJob = $null
    $got = $null
    try { $got = @(Receive-Job -Job $job -ErrorAction SilentlyContinue) | Where-Object { $_ } | Select-Object -First 1 } catch { Write-RdsIgnored $_ }
    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { Write-RdsIgnored $_ }
    if ($got -isnot [System.Collections.IDictionary]) { return $false }
    $global:UpdateAvailable = [PSCustomObject]@{ NewVersion = [string]$got['NewVersion']; CurrentVersion = [string]$got['CurrentVersion'] }
    return $true
}
