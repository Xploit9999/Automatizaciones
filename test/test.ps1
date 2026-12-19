[CmdletBinding()]
param(
    [string]$CsvPath   = '.\ids.csv',
    [string]$IdColumn  = 'request_id',
    [string]$BaseUrl   = ''
    [string]$Cookie    = $env:BRPM_COOKIE,         
    [string]$CookieFile = '.\cookie.txt',          
    [string]$RpmSession = $env:BRPM_RPM_SESSION,    
    [string]$Login      = $env:BRPM_LOGIN,          
    [string]$XsrfToken  = $env:BRPM_XSRF_TOKEN,     
    [string]$UserAgent  = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) BrpmLogDownloader/1.0',
    [hashtable]$Headers = @{},                      
    [string]$OutDir    = (Join-Path (Join-Path $HOME 'Documents') 'archivos_rlm'),
    [int]$ThrottleLimit = 6,                        
    [int]$MaxRetries   = 5,                         
    [int]$TimeoutSec   = 60,
    [string]$StepNamePattern = '^\s*Deploy(\s+Package)?\s*$',   
    [string]$StepXhrTemplate = '/brpm/requests/{request_id}/steps/{step_id}',
    [string]$LoginPattern = '(sign_in|login|logon|logout|sso|saml|session/new)',
    [switch]$ForceXhr                               
)

$ErrorActionPreference = 'Stop'

function Add-Audit {
    param($Writer, $Id, $Estado, $Step, $Ruta, $Detalle)
    $cells = @($Id, $Estado, $Step, $Ruta, $Detalle, [DateTime]::UtcNow.ToString('s')) |
        ForEach-Object { '"' + (([string]$_) -replace '"', '""') + '"' }
    $Writer.WriteLine($cells -join ',')
}

function Send-Text {
    param($Client, $Cfg, [string]$Url, [switch]$Xhr)
    for ($try = 0; $try -le $Cfg.MaxRetries; $try++) {
        $req  = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
        if ($Xhr) {
            if (-not $Client.DefaultRequestHeaders.Contains('X-Requested-With')) {
                [void]$req.Headers.TryAddWithoutValidation('X-Requested-With', 'XMLHttpRequest')
            }
            if (-not $Client.DefaultRequestHeaders.Contains('Accept')) {
                [void]$req.Headers.TryAddWithoutValidation('Accept', 'text/javascript, text/html, application/xml, text/xml, */*')
            }
        }
        $resp = $null
        try {
            $resp = $Client.SendAsync($req).GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode
            if (($code -eq 429 -or $code -ge 500) -and $try -lt $Cfg.MaxRetries) {
                $delay = [Math]::Min(60000, 1000 * [Math]::Pow(2, $try)) + (Get-Random -Maximum 500)
                $ra = $resp.Headers.RetryAfter
                if ($ra -and $ra.Delta) { $delay = [int]$ra.Delta.TotalMilliseconds }
                Start-Sleep -Milliseconds $delay
                continue
            }
            $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $loc  = if ($resp.Headers.Location) { $resp.Headers.Location.ToString() } else { '' }
            return [pscustomobject]@{ Code = $code; Body = $body; Location = $loc; Error = $null }
        }
        catch {
            if ($try -ge $Cfg.MaxRetries) {
                return [pscustomobject]@{ Code = 0; Body = ''; Location = ''; Error = $_.Exception.Message }
            }
            Start-Sleep -Milliseconds ([Math]::Min(60000, 1000 * [Math]::Pow(2, $try)) + (Get-Random -Maximum 500))
        }
        finally { if ($resp) { $resp.Dispose() } }
    }
}

function Get-Page {
    param($Client, $Cfg, [string]$Url, [switch]$Xhr)
    $hops = 0
    while ($true) {
        $r = Send-Text -Client $Client -Cfg $Cfg -Url $Url -Xhr:$Xhr
        if ($r.Error) { return [pscustomobject]@{ Kind = 'Error'; Body = ''; Detail = $r.Error } }

        if ($r.Code -in 301, 302, 303, 307, 308) {
            if ($r.Location -match $Cfg.LoginPattern) { return [pscustomobject]@{ Kind = 'Expired'; Body = ''; Detail = "Redirect a $($r.Location)" } }
            if (++$hops -gt 3) { return [pscustomobject]@{ Kind = 'Error'; Body = ''; Detail = 'Demasiadas redirecciones' } }
            $Url = [Uri]::new([Uri]$Url, $r.Location).AbsoluteUri
            continue
        }
        if ($r.Body.IndexOf($Cfg.DeniedText, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            return [pscustomobject]@{ Kind = 'Denied'; Body = ''; Detail = '' }
        }
        if ($r.Code -in 401, 403) { return [pscustomobject]@{ Kind = 'Expired'; Body = ''; Detail = "HTTP $($r.Code)" } }
        if ($r.Code -eq 404)      { return [pscustomobject]@{ Kind = 'NotFound'; Body = ''; Detail = 'HTTP 404' } }
        if ($r.Code -ge 400)      { return [pscustomobject]@{ Kind = 'Error'; Body = ''; Detail = "HTTP $($r.Code)" } }
        if ($r.Body -match '(?i)type\s*=\s*["'']password["'']' -and $r.Body -notmatch 'step_\d+') {
            return [pscustomobject]@{ Kind = 'Expired'; Body = ''; Detail = 'Pagina de login' }
        }
        return [pscustomobject]@{ Kind = 'OK'; Body = $r.Body; Detail = '' }
    }
}

function Save-Download {
    param($Client, $Cfg, [string]$Url, [string]$Dest)
    $tmp = "$Dest.part"
    for ($try = 0; $try -le $Cfg.MaxRetries; $try++) {
        $req  = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
        $resp = $null
        try {
            $resp = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode
            if (($code -eq 429 -or $code -ge 500) -and $try -lt $Cfg.MaxRetries) {
                $delay = [Math]::Min(60000, 1000 * [Math]::Pow(2, $try)) + (Get-Random -Maximum 500)
                $ra = $resp.Headers.RetryAfter
                if ($ra -and $ra.Delta) { $delay = [int]$ra.Delta.TotalMilliseconds }
                Start-Sleep -Milliseconds $delay
                continue
            }
            if ($code -in 301, 302, 303, 307, 308) {
                $loc = "$($resp.Headers.Location)"
                $k = if ($loc -match $Cfg.LoginPattern) { 'Expired' } else { 'Error' }
                return [pscustomobject]@{ Kind = $k; Detail = "Redirect a $loc" }
            }
            $ctype = "$($resp.Content.Headers.ContentType.MediaType)"
            if ($code -ge 400 -or $ctype -match 'html') {
                $b = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if ($b.IndexOf($Cfg.DeniedText, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return [pscustomobject]@{ Kind = 'Denied'; Detail = '' } }
                if ($code -in 401, 403 -or $b -match '(?i)type\s*=\s*["'']password["'']') { return [pscustomobject]@{ Kind = 'Expired'; Detail = "HTTP $code" } }
                return [pscustomobject]@{ Kind = 'Error'; Detail = "HTTP $code / $ctype" }
            }
            $fs = [System.IO.File]::Create($tmp)
            try { $resp.Content.CopyToAsync($fs).GetAwaiter().GetResult() } finally { $fs.Dispose() }
            if ([System.IO.FileInfo]::new($tmp).Length -le 0) {
                Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                return [pscustomobject]@{ Kind = 'Error'; Detail = 'Archivo vacio' }
            }
            [System.IO.File]::Move($tmp, $Dest, $true)
            return [pscustomobject]@{ Kind = 'OK'; Detail = '' }
        }
        catch {
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            if ($try -ge $Cfg.MaxRetries) { return [pscustomobject]@{ Kind = 'Error'; Detail = $_.Exception.Message } }
            Start-Sleep -Milliseconds ([Math]::Min(60000, 1000 * [Math]::Pow(2, $try)) + (Get-Random -Maximum 500))
        }
        finally { if ($resp) { $resp.Dispose() } }
    }
}

function Find-DeployStep {
    param([string]$Html, [string]$Pattern)
    $ms  = [regex]::Matches($Html, '(?i)\bid\s*=\s*["'']step_(\d+)["'']')
    $map = [ordered]@{}
    for ($i = 0; $i -lt $ms.Count; $i++) {
        $sid = $ms[$i].Groups[1].Value
        $end = if ($i + 1 -lt $ms.Count) { $ms[$i + 1].Index } else { $Html.Length }
        $seg = $Html.Substring($ms[$i].Index, $end - $ms[$i].Index)
        if ($map.Contains($sid)) { $map[$sid] += $seg } else { $map[$sid] = $seg }
    }
    foreach ($sid in $map.Keys) {
        $isDeploy = $false
        foreach ($frag in [regex]::Split($map[$sid], '<[^>]+>')) {
            $t = [System.Net.WebUtility]::HtmlDecode($frag).Trim()
            if ($t -and $t -match $Pattern) { $isDeploy = $true; break }
        }
        if ($isDeploy) { [pscustomobject]@{ StepId = $sid; Segment = $map[$sid] } }
    }
}

function Find-OutputLink {
    param([string]$Text, [string]$RequestId, [string]$StepId)
    $t  = [System.Net.WebUtility]::HtmlDecode(($Text -replace '\\/', '/' -replace '\\"', '"'))
    $rx = '(/[^"''\s<>]*?automation_results/requests/' + $RequestId + '/[^"''\s<>/]+/step_' + $StepId + '/output_[^"''\s<>]*?\.txt)'
    $m  = [regex]::Matches($t, $rx, 'IgnoreCase')
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

if (-not $Cookie -and -not $RpmSession -and (Test-Path $CookieFile)) { $Cookie = Get-Content $CookieFile -Raw }
if (-not $Cookie -and -not $RpmSession) {
    throw "Falta la sesion: use -RpmSession/-Login/-XsrfToken, -Cookie, `$env:BRPM_COOKIE o $CookieFile"
}
$Cookie = ("$Cookie" -replace '^\s*Cookie:\s*', '').Trim()

if (-not (Test-Path $CsvPath)) { throw "No existe $CsvPath" }
$lines = Get-Content $CsvPath
if ($lines[0].Trim() -match '^\d{8}$') {
    $raw = $lines
} else {
    $rows = Import-Csv $CsvPath
    $col  = if ($rows[0].PSObject.Properties.Name -contains $IdColumn) { $IdColumn } else { $rows[0].PSObject.Properties.Name[0] }
    Write-Host "Columna de IDs: $col"
    $raw = $rows | ForEach-Object { $_.$col }
}
$ids = @($raw | ForEach-Object { if ("$_" -match '\d{8}') { $Matches[0] } } | Select-Object -Unique)
if ($ids.Count -eq 0) { throw 'No se encontraron IDs de 8 digitos.' }

[void](New-Item -ItemType Directory -Force -Path $OutDir)
Get-ChildItem $OutDir -Filter '*.part' -ErrorAction SilentlyContinue | Remove-Item -Force  

$baseUri = [Uri]($BaseUrl.TrimEnd('/'))
$jar = [System.Net.CookieContainer]::new()
foreach ($pair in $Cookie.Split(';', [StringSplitOptions]::RemoveEmptyEntries)) {
    $i = $pair.IndexOf('=')
    if ($i -lt 1) { continue }
    try { $jar.Add([System.Net.Cookie]::new($pair.Substring(0, $i).Trim(), $pair.Substring($i + 1).Trim(), '/', $baseUri.Host)) }
    catch { Write-Warning "Cookie ignorada: $($pair.Substring(0, $i))" }
}

foreach ($c in @{ '_rpm_session' = $RpmSession; 'login' = $Login; 'XSRF-TOKEN' = $XsrfToken }.GetEnumerator()) {
    if ($c.Value) { $jar.Add([System.Net.Cookie]::new($c.Key, $c.Value, '/', $baseUri.Host)) }
}
$handler = [System.Net.Http.SocketsHttpHandler]::new()
$handler.CookieContainer         = $jar
$handler.UseCookies              = $true
$handler.AllowAutoRedirect       = $false     
$handler.AutomaticDecompression  = [System.Net.DecompressionMethods]::All
$handler.PooledConnectionLifetime = [TimeSpan]::FromMinutes(5)
$handler.MaxConnectionsPerServer = [Math]::Max(2, $ThrottleLimit)
$client = [System.Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
$client.DefaultRequestHeaders.UserAgent.ParseAdd($UserAgent)

foreach ($h in $Headers.GetEnumerator()) {
    if ($h.Key -in 'Cookie', 'User-Agent') { continue }
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation([string]$h.Key, [string]$h.Value)
}

$cfg = @{
    Base = $baseUri.AbsoluteUri.TrimEnd('/'); OutDir = $OutDir; MaxRetries = $MaxRetries
    StepPattern = $StepNamePattern; XhrTemplate = $StepXhrTemplate; LoginPattern = $LoginPattern
    ForceXhr = [bool]$ForceXhr
    DeniedText = 'You do not have the appropriate permissions to access the page you requested'
}
$state = [hashtable]::Synchronized(@{ Abort = $false; Reason = '' })
$done  = [System.Collections.Concurrent.ConcurrentBag[int]]::new()
$total = $ids.Count

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$auditPath = Join-Path $OutDir "auditoria_$stamp.csv"
$mk = { param($p, $hdr)
    $sw = [System.IO.StreamWriter]::new($p, $true, [System.Text.UTF8Encoding]::new($false)); $sw.AutoFlush = $true
    if ($hdr) { $sw.WriteLine($hdr) }
    [System.IO.TextWriter]::Synchronized($sw) }
$audit = & $mk $auditPath 'request_id,estado,step_id,ruta_archivo,detalle,fecha_utc'
$skip  = & $mk (Join-Path $OutDir 'omitidos_sin_permiso.log') $null

$fnDefs = 'Add-Audit', 'Send-Text', 'Get-Page', 'Save-Download', 'Find-DeployStep', 'Find-OutputLink' |
    ForEach-Object { @{ Name = $_; Body = (Get-Command $_ -CommandType Function).ScriptBlock.ToString() } }

Write-Host "IDs: $total | Concurrencia: $ThrottleLimit | Salida: $OutDir"
$sw = [System.Diagnostics.Stopwatch]::StartNew()

try {
    $ids | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        foreach ($f in $using:fnDefs) { Set-Item "function:$($f.Name)" ([scriptblock]::Create($f.Body)) }
        $cfg = $using:cfg; $client = $using:client; $st = $using:state
        $audit = $using:audit; $skip = $using:skip; $done = $using:done
        $id = $_
        if ($st.Abort) { return }

        $dest = Join-Path $cfg.OutDir "solicitud_${id}_.txt"
        $stepId = ''
        try {
            $fi = [System.IO.FileInfo]::new($dest)
            if ($fi.Exists -and $fi.Length -gt 0) { Add-Audit $audit $id 'Downloaded' '' $dest 'YaExistia'; return }

            $p = Get-Page -Client $client -Cfg $cfg -Url "$($cfg.Base)/brpm/requests/$id"
            switch ($p.Kind) {
                'Expired'  { $st.Abort = $true; $st.Reason = $p.Detail; Add-Audit $audit $id 'Error' '' '' "SesionExpirada: $($p.Detail)"; return }
                'Denied'   { Add-Audit $audit $id 'NoPermission' '' '' ''; $skip.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))"); return }
                'NotFound' { Add-Audit $audit $id 'NotFound' '' '' $p.Detail; return }
                'Error'    { Add-Audit $audit $id 'Error' '' '' $p.Detail; return }
            }

            $steps = @(Find-DeployStep -Html $p.Body -Pattern $cfg.StepPattern)
            if ($steps.Count -eq 0) { Add-Audit $audit $id 'NoDeployStep' '' '' ''; return }
            [array]::Reverse($steps)  

            $link = $null; $origin = 'HTML'
            foreach ($s in $steps) {
                $stepId = $s.StepId
                if (-not $cfg.ForceXhr) {
                    $link = Find-OutputLink $s.Segment $id $s.StepId
                    if (-not $link) { $link = Find-OutputLink $p.Body $id $s.StepId }
                }
                if (-not $link) {
                    $origin = 'XHR'
                    $x  = $cfg.XhrTemplate.Replace('{request_id}', $id).Replace('{step_id}', $s.StepId)
                    $xp = Get-Page -Client $client -Cfg $cfg -Url "$($cfg.Base)$x" -Xhr
                    if ($xp.Kind -eq 'Expired') { $st.Abort = $true; $st.Reason = $xp.Detail; Add-Audit $audit $id 'Error' $stepId '' "SesionExpirada(XHR): $($xp.Detail)"; return }
                    if ($xp.Kind -eq 'OK') { $link = Find-OutputLink $xp.Body $id $s.StepId }
                }
                if ($link) { break }
            }
            if (-not $link) { Add-Audit $audit $id 'Error' $stepId '' 'SinEnlaceLog (revisar -StepXhrTemplate)'; return }

            $url = [Uri]::new([Uri]$cfg.Base, $link).AbsoluteUri
            $dl  = Save-Download -Client $client -Cfg $cfg -Url $url -Dest $dest
            switch ($dl.Kind) {
                'OK'      { Add-Audit $audit $id 'Downloaded' $stepId $dest "via $origin" }
                'Denied'  { Add-Audit $audit $id 'NoPermission' $stepId '' 'Denegado al descargar el log'; $skip.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))") }
                'Expired' { $st.Abort = $true; $st.Reason = $dl.Detail; Add-Audit $audit $id 'Error' $stepId '' "SesionExpirada(descarga): $($dl.Detail)" }
                default   { Add-Audit $audit $id 'Error' $stepId '' $dl.Detail }
            }
        }
        catch { Add-Audit $audit $id 'Error' $stepId '' $_.Exception.Message }
        finally {
            $done.Add(1)
            $n = $done.Count
            if ($n % 100 -eq 0) { Write-Host ("Progreso: {0}" -f $n) }
        }
    }
}
finally {
    $audit.Dispose(); $skip.Dispose(); $client.Dispose(); $handler.Dispose()
    $sw.Stop()
}

Write-Host ("`nTiempo: {0:hh\:mm\:ss}" -f $sw.Elapsed)
Import-Csv $auditPath | Group-Object estado | Sort-Object Name | ForEach-Object { Write-Host ("  {0,-13} {1}" -f $_.Name, $_.Count) }
if ($state.Abort) {
    Write-Warning "Ejecucion abortada: la sesion expiro ($($state.Reason)). Renueve la cookie y vuelva a ejecutar; se reanuda sola."
}
Write-Host "Auditoria: $auditPath"
