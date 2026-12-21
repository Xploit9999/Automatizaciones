#requires -Version 5.1
<#
.SYNOPSIS
  Descarga masiva de logs de despliegue (output_*.txt) desde BMC BRPM / RLM sin usar la API REST.

.DESCRIPTION
  Por cada request_id de ids.csv:
    1. GET /brpm/requests/<id> (HttpClient reutilizable, cookie de sesion).
    2. Detecta "sin permisos" -> NoPermission (se registra en omitidos_sin_permiso.log).
    3. Parsea los steps (id="step_<n>") y localiza el que se llame "Deploy" / "Deploy Package".
    4. Busca el enlace  .../automation_results/requests/<id>/<componente>/step_<n>/output_*.txt
       a) en el HTML inicial; b) si no esta, via XHR (-StepXhrTemplate).
    5. Descarga en streaming a  solicitud_<id>_.txt  (via .part + rename atomico).
  Concurrencia con RunspacePool (Windows PowerShell 5.1); un unico HttpClient/HttpClientHandler compartido.
  Los TXT se guardan en <OutDir>\solicitudes y las auditorias en <OutDir>\auditoria.

.EXAMPLE
  .\Get-BrpmLogs.ps1 -CsvPath .\ids.csv -ThrottleLimit 6 `
      -RpmSession '...' -Login '...' -XsrfToken '...' `
      -UserAgent 'Mozilla/5.0 ...' -Headers @{ 'X-CSRF-Token' = '...' }
  # Alternativa: cadena cruda del header Cookie  ->  -Cookie '_rpm_session=...; login=...; XSRF-TOKEN=...'
#>
[CmdletBinding()]
param(
    [string]$CsvPath   = '.\ids.csv',
    [string]$IdColumn  = 'request_id',
    [string]$IdPattern = '(?<!\d)\d{8}(?!\d)',       # regex del ID: 8 digitos exactos (no recorta numeros mas largos)
    [string]$BaseUrl   = '',
    [string]$Cookie    = $env:BRPM_COOKIE,          # "nombre=valor; nombre2=valor2"
    [string]$CookieFile = '.\cookie.txt',           # alternativa a -Cookie / $env:BRPM_COOKIE
    # Cookies nombradas (misma forma que la sesion que ya funciona con Invoke-WebRequest)
    [string]$RpmSession = $env:BRPM_RPM_SESSION,    # cookie _rpm_session
    [string]$Login      = $env:BRPM_LOGIN,          # cookie login
    [string]$XsrfToken  = $env:BRPM_XSRF_TOKEN,     # cookie XSRF-TOKEN
    [string]$UserAgent  = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) BrpmLogDownloader/1.0',
    [hashtable]$Headers = @{},                      # los mismos -Headers @{...} del Invoke-WebRequest
    [string]$OutDir    = (Join-Path (Join-Path $HOME 'Documents') 'archivos_rlm'),
    [int]$ThrottleLimit = 6,                        # peticiones en paralelo
    [int]$MaxRetries   = 5,                         # reintentos ante 429/5xx/timeouts
    [int]$TimeoutSec   = 60,
    [string]$StepNamePattern = '^\s*Deploy(\s+Package\b.*)?\s*$',   # regex sobre el texto del step
    # Endpoint XHR (fallback). {request_id} y {step_id} se sustituyen. VERIFICAR con DevTools (ver guia).
    [string]$StepXhrTemplate = '/brpm/requests/{request_id}/steps/load_tab_data?display_only=true&id={step_id}&li_id=st_notes',
    # Si el HTML de /requests/<id> NO trae la lista de steps (se carga por AJAX), endpoint que SI la devuelve.
    [string]$StepsListXhrTemplate = '/brpm/requests/{request_id}/show_steps',   # XHR que carga la lista de steps (confirmado en DevTools)
    [string]$DumpDir = '',                          # si se indica, guarda el HTML/XHR crudo (diagnostico)
    [string]$LoginPattern = '(sign_in|login|logon|logout|sso|saml|session/new)',
    [switch]$ForceXhr                               # ignora el HTML inicial y usa siempre XHR
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------- Funciones (se re-inyectan en cada runspace)

function Add-Audit {
    param($Writer, $Id, $Estado, $Step, $Ruta, $Detalle)
    $cells = @($Id, $Estado, $Step, $Ruta, $Detalle, [DateTime]::UtcNow.ToString('s')) |
        ForEach-Object { '"' + (([string]$_) -replace '"', '""') + '"' }
    $Writer.WriteLine($cells -join ',')
}

# GET con reintentos/backoff. Devuelve Code, Body, Location, Error.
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

# Pagina completa clasificada: Kind = OK | Denied | Expired | NotFound | Error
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
        # 200 con formulario de login (sin redireccion)
        if ($r.Body -match '(?i)type\s*=\s*["'']password["'']' -and $r.Body -notmatch 'step_\d+') {
            return [pscustomobject]@{ Kind = 'Expired'; Body = ''; Detail = 'Pagina de login' }
        }
        return [pscustomobject]@{ Kind = 'OK'; Body = $r.Body; Detail = '' }
    }
}

# Descarga en streaming a disco (.part -> rename). Kind = OK | Denied | Expired | Error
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
            if ([System.IO.File]::Exists($Dest)) { [System.IO.File]::Delete($Dest) }
            [System.IO.File]::Move($tmp, $Dest)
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

# Steps cuyo texto coincide con el patron. Devuelve StepId + Segment (HTML desde su marcador hasta el siguiente step).
function Find-DeployStep {
    param([string]$Html, [string]$Pattern)
    # Respuestas JS/JSON de XHR traen el HTML escapado (\" \/ \u003c): se normaliza antes de buscar
    $Html = $Html -replace '\\u003[cC]', '<' -replace '\\u003[eE]', '>' -replace '\\"', '"' -replace '\\/', '/' -replace '\\[nrt]', ' '
    # Formato de show_steps: <td title="<step_id>"> ... <td class="step_name" title="<nombre del step>">
    $ids   = @([regex]::Matches($Html, '(?i)<td[^>]*\btitle\s*=\s*["''](\d{6,})["'']'))
    $names = @([regex]::Matches($Html, '(?i)<td[^>]*\bclass\s*=\s*["''][^"'']*\bstep_name\b[^"'']*["''][^>]*>'))
    $found = [ordered]@{}
    foreach ($n in $names) {
        $title = [regex]::Match($n.Value, '(?i)\btitle\s*=\s*["'']([^"'']*)["'']')
        $name  = if ($title.Success) { [System.Net.WebUtility]::HtmlDecode($title.Groups[1].Value).Trim() } else { '' }
        if (-not $name -or $name -notmatch $Pattern) { continue }
        # id del step = ultimo <td title="digitos"> anterior a esta celda
        $owner = $null
        foreach ($m in $ids) { if ($m.Index -lt $n.Index) { $owner = $m } else { break } }
        if (-not $owner) { continue }
        $sid = $owner.Groups[1].Value
        if ($found.Contains($sid)) { continue }
        $next = $ids | Where-Object { $_.Index -gt $owner.Index } | Select-Object -First 1
        $end  = if ($next) { $next.Index } else { $Html.Length }
        $found[$sid] = $Html.Substring($owner.Index, $end - $owner.Index)
    }
    if ($found.Count -gt 0) {
        foreach ($sid in $found.Keys) { [pscustomobject]@{ StepId = $sid; Segment = $found[$sid] } }
        return
    }
    # Respaldo (formato antiguo): marcadores id="step_<n>"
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

# Ruta relativa del output_*.txt del step (HTML o respuesta JS/XHR con "\/" escapado). Si hay varias, la ultima.
function Find-OutputLink {
    param([string]$Text, [string]$RequestId, [string]$StepId, [switch]$Generic)
    $t  = [System.Net.WebUtility]::HtmlDecode(($Text -replace '\\/', '/' -replace '\\"', '"'))
    $rx = '(/[^"''\s<>]*?automation_results/requests/' + $RequestId + '/[^"''\s<>/]+/step_' + $StepId + '/output_[^"''\s<>]*?\.txt)'
    $m  = [regex]::Matches($t, $rx, 'IgnoreCase')
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    # Respaldo: <span class="output_link"><a href="..."> (solo para texto que pertenece a ESTE step)
    if ($Generic) {
        $m2 = [regex]::Matches($t, '(?i)class\s*=\s*["'']output_link["''][^>]*>\s*<a[^>]*\bhref\s*=\s*["'']([^"'']+\.txt[^"'']*)["'']')
        if ($m2.Count -gt 0) { return $m2[$m2.Count - 1].Groups[1].Value }
    }
    return $null
}

# Procesa un request_id (cuerpo que antes vivia dentro de ForEach-Object -Parallel).
function Invoke-Request {
    param($Id, $Client, $Cfg, $St, $Audit, $Skip)
    $id   = [string]$Id
    # La descarga y la comprobacion de idempotencia usan la carpeta solicitudes.
    $dest = Join-Path $Cfg.RequestsDir "solicitud_${id}_.txt"
    $stepId = ''
    try {
        # Idempotencia: ya descargado
        $fi = [System.IO.FileInfo]::new($dest)
        if ($fi.Exists -and $fi.Length -gt 0) { Add-Audit $Audit $id 'Downloaded' '' $dest 'YaExistia'; return }

        $p = Get-Page -Client $Client -Cfg $Cfg -Url "$($Cfg.Base)/brpm/requests/$id"
        switch ($p.Kind) {
            'Expired'  { $St.Abort = $true; $St.Reason = $p.Detail; Add-Audit $Audit $id 'Error' '' '' "SesionExpirada: $($p.Detail)"; return }
            'Denied'   { Add-Audit $Audit $id 'NoPermission' '' '' ''; $Skip.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))"); return }
            'NotFound' { Add-Audit $Audit $id 'NotFound' '' '' $p.Detail; return }
            'Error'    { Add-Audit $Audit $id 'Error' '' '' $p.Detail; return }
        }

        if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_main.html"), $p.Body) }
        $html  = $p.Body
        $steps = @(Find-DeployStep -Html $html -Pattern $Cfg.StepPattern)
        # La lista de steps puede cargarse por AJAX (el HTML inicial solo trae el encabezado): se pide aparte
        if ($steps.Count -eq 0 -and $Cfg.StepsListXhr) {
            $lx = $Cfg.StepsListXhr.Replace('{request_id}', $id)
            $lp = Get-Page -Client $Client -Cfg $Cfg -Url "$($Cfg.Base)$lx" -Xhr
            if ($lp.Kind -eq 'Expired') { $St.Abort = $true; $St.Reason = $lp.Detail; Add-Audit $Audit $id 'Error' '' '' "SesionExpirada(lista steps): $($lp.Detail)"; return }
            if ($lp.Kind -eq 'OK') {
                if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_stepslist.txt"), $lp.Body) }
                $html  = $html + "`n" + $lp.Body
                $steps = @(Find-DeployStep -Html $html -Pattern $Cfg.StepPattern)
            }
        }
        if ($steps.Count -eq 0) {
            $nMark = [regex]::Matches($html, 'step_name|id\s*=\s*\\?["'']step_\d+').Count
            Add-Audit $Audit $id 'NoDeployStep' '' '' "marcadores de step en HTML: $nMark (si 0, revisar -StepsListXhrTemplate; si >0, revisar -StepNamePattern)"
            return
        }
        [array]::Reverse($steps)   # si hay varios "Deploy", se prefiere el ultimo con log

        $link = $null; $origin = 'HTML'
        foreach ($s in $steps) {
            $stepId = $s.StepId
            if (-not $Cfg.ForceXhr) {
                $link = Find-OutputLink $s.Segment $id $s.StepId -Generic
                if (-not $link) { $link = Find-OutputLink $html $id $s.StepId }
            }
            if (-not $link) {
                $origin = 'XHR'
                $x  = $Cfg.XhrTemplate.Replace('{request_id}', $id).Replace('{step_id}', $s.StepId)
                $xp = Get-Page -Client $Client -Cfg $Cfg -Url "$($Cfg.Base)$x" -Xhr
                if ($xp.Kind -eq 'Expired') { $St.Abort = $true; $St.Reason = $xp.Detail; Add-Audit $Audit $id 'Error' $stepId '' "SesionExpirada(XHR): $($xp.Detail)"; return }
                if ($xp.Kind -eq 'OK') {
                    if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_step_$($s.StepId).txt"), $xp.Body) }
                    $link = Find-OutputLink $xp.Body $id $s.StepId -Generic
                }
            }
            if ($link) { break }
        }
        if (-not $link) { Add-Audit $Audit $id 'Error' $stepId '' 'SinEnlaceLog (revisar -StepXhrTemplate)'; return }

        $url = [Uri]::new([Uri]$Cfg.Base, $link).AbsoluteUri
        $dl  = Save-Download -Client $Client -Cfg $Cfg -Url $url -Dest $dest
        switch ($dl.Kind) {
            'OK'      { Add-Audit $Audit $id 'Downloaded' $stepId $dest "via $origin" }
            'Denied'  { Add-Audit $Audit $id 'NoPermission' $stepId '' 'Denegado al descargar el log'; $Skip.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))") }
            'Expired' { $St.Abort = $true; $St.Reason = $dl.Detail; Add-Audit $Audit $id 'Error' $stepId '' "SesionExpirada(descarga): $($dl.Detail)" }
            default   { Add-Audit $Audit $id 'Error' $stepId '' $dl.Detail }
        }
    }
    catch { Add-Audit $Audit $id 'Error' $stepId '' $_.Exception.Message }
}

# ---------------------------------------------------------------- Preparacion

# Cookie
if (-not $Cookie -and -not $RpmSession -and (Test-Path $CookieFile)) { $Cookie = Get-Content $CookieFile -Raw }
if (-not $Cookie -and -not $RpmSession) {
    throw "Falta la sesion: use -RpmSession/-Login/-XsrfToken, -Cookie, `$env:BRPM_COOKIE o $CookieFile"
}
$Cookie = ("$Cookie" -replace '^\s*Cookie:\s*', '').Trim()

# IDs: CSV con encabezado (delimitador autodetectado) o lista sin encabezado
if (-not (Test-Path $CsvPath)) { throw "No existe $CsvPath" }
$lines = @(Get-Content $CsvPath | Where-Object { $_ -and $_.Trim() })   # ignora lineas vacias
if ($lines.Count -eq 0) { throw "$CsvPath esta vacio" }
$first = $lines[0].Trim().Trim([char]0xFEFF)
if ($first -match '^["'']?\d') {
    $raw = $lines                                   # sin encabezado: cada linea es un dato
} else {
    $delim = $null
    foreach ($d in ',', ';', "`t", '|') { if ($first.Contains($d)) { $delim = $d; break } }
    if (-not $delim) { $delim = ',' }
    $rows = @(Import-Csv $CsvPath -Delimiter $delim)
    if ($rows.Count -eq 0) { throw "$CsvPath no tiene filas de datos" }
    $props = @($rows[0].PSObject.Properties.Name)
    $col   = if ($props -contains $IdColumn) { $IdColumn } else { $props[0] }
    if ($props -notcontains $IdColumn) { Write-Warning "No existe la columna '$IdColumn'; se usa '$col'." }
    Write-Host "Columna de IDs: $col (delimitador: '$delim')"
    $raw = @($rows | ForEach-Object { $_.$col })
}

# Extraccion + conteos para que se vea exactamente cuantos IDs se leyeron y cuantos se descartaron
$idRx  = [regex]$IdPattern
$valid = New-Object 'System.Collections.Generic.List[string]'
$sinId = New-Object 'System.Collections.Generic.List[string]'
foreach ($r in $raw) {
    $mm = $idRx.Match([string]$r)
    if ($mm.Success) { [void]$valid.Add($mm.Value) } else { [void]$sinId.Add([string]$r) }
}
$ids = @($valid | Select-Object -Unique)
Write-Host ("Filas leidas: {0} | con ID valido: {1} | IDs unicos: {2} | duplicados descartados: {3} | sin ID valido: {4}" -f $raw.Count, $valid.Count, $ids.Count, ($valid.Count - $ids.Count), $sinId.Count)
if ($sinId.Count -gt 0) { Write-Warning ("Filas sin ID valido (ejemplos): " + ((@($sinId | Select-Object -First 5)) -join ' | ')) }
if ($ids.Count -eq 0) { throw "No se encontraron IDs que cumplan $IdPattern" }

# Estructura de salida:
#   <OutDir>\solicitudes  -> archivos TXT descargados y archivos .part
#   <OutDir>\auditoria    -> auditorias CSV y omitidos_sin_permiso.log
$RequestsDir = Join-Path $OutDir 'solicitudes'
$AuditDir    = Join-Path $OutDir 'auditoria'

[void](New-Item -ItemType Directory -Force -Path $OutDir)
[void](New-Item -ItemType Directory -Force -Path $RequestsDir)
[void](New-Item -ItemType Directory -Force -Path $AuditDir)
if ($DumpDir) { [void](New-Item -ItemType Directory -Force -Path $DumpDir) }

# Limpiar restos de descargas interrumpidas solamente en solicitudes.
Get-ChildItem $RequestsDir -Filter '*.part' -ErrorAction SilentlyContinue | Remove-Item -Force

# HttpClient unico y compartido (thread-safe) con CookieContainer
$baseUri = [Uri]($BaseUrl.TrimEnd('/'))
$jar = [System.Net.CookieContainer]::new()
foreach ($pair in $Cookie.Split([char[]]';', [StringSplitOptions]::RemoveEmptyEntries)) {
    $i = $pair.IndexOf('=')
    if ($i -lt 1) { continue }
    try { $jar.Add([System.Net.Cookie]::new($pair.Substring(0, $i).Trim(), $pair.Substring($i + 1).Trim(), '/', $baseUri.Host)) }
    catch { Write-Warning "Cookie ignorada: $($pair.Substring(0, $i))" }
}
# Cookies nombradas (equivalente a $sesion.Cookies.Add(New-Object System.Net.Cookie(...)))
foreach ($c in @{ '_rpm_session' = $RpmSession; 'login' = $Login; 'XSRF-TOKEN' = $XsrfToken }.GetEnumerator()) {
    if ($c.Value) { $jar.Add([System.Net.Cookie]::new($c.Key, $c.Value, '/', $baseUri.Host)) }
}
[System.Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(10, $ThrottleLimit * 2)
$handler = [System.Net.Http.HttpClientHandler]::new()
$handler.CookieContainer         = $jar
$handler.UseCookies              = $true
$handler.AllowAutoRedirect       = $false     # redirecciones manuales para detectar login
$handler.AutomaticDecompression  = [System.Net.DecompressionMethods]'GZip,Deflate'
$client = [System.Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
$client.DefaultRequestHeaders.UserAgent.ParseAdd($UserAgent)
# Mismos -Headers @{...} que usa Invoke-WebRequest (Cookie/User-Agent se manejan por separado)
foreach ($h in $Headers.GetEnumerator()) {
    if ($h.Key -in 'Cookie', 'User-Agent') { continue }
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation([string]$h.Key, [string]$h.Value)
}

# Config, estado y logs compartidos
$cfg = @{
    Base = $baseUri.AbsoluteUri.TrimEnd('/'); OutDir = $OutDir
    RequestsDir = $RequestsDir; AuditDir = $AuditDir; MaxRetries = $MaxRetries
    StepPattern = $StepNamePattern; XhrTemplate = $StepXhrTemplate; LoginPattern = $LoginPattern
    ForceXhr = [bool]$ForceXhr; StepsListXhr = $StepsListXhrTemplate; DumpDir = $DumpDir
    DeniedText = 'You do not have the appropriate permissions to access the page you requested'
}
$state = [hashtable]::Synchronized(@{ Abort = $false; Reason = '' })
$done  = [System.Collections.Concurrent.ConcurrentBag[int]]::new()
$total = $ids.Count

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$auditPath = Join-Path $AuditDir "auditoria_$stamp.csv"
$mk = { param($p, $hdr)
    $sw = [System.IO.StreamWriter]::new($p, $true, [System.Text.UTF8Encoding]::new($false)); $sw.AutoFlush = $true
    if ($hdr) { $sw.WriteLine($hdr) }
    [System.IO.TextWriter]::Synchronized($sw) }
$audit = & $mk $auditPath 'request_id,estado,step_id,ruta_archivo,detalle,fecha_utc'
$skip  = & $mk (Join-Path $AuditDir 'omitidos_sin_permiso.log') $null

# Funciones a re-inyectar en cada runspace de -Parallel
$fnDefs = 'Add-Audit', 'Send-Text', 'Get-Page', 'Save-Download', 'Find-DeployStep', 'Find-OutputLink', 'Invoke-Request' |
    ForEach-Object { @{ Name = $_; Body = (Get-Command $_ -CommandType Function).ScriptBlock.ToString() } }

Write-Host "IDs unicos a procesar: $total | Workers en paralelo: $ThrottleLimit"
Write-Host "Solicitudes: $RequestsDir"
Write-Host "Auditoria:   $AuditDir"
$sw = [System.Diagnostics.Stopwatch]::StartNew()

# ---------------------------------------------------------------- Proceso principal (RunspacePool, PS 5.1)

# Cada worker toma IDs de una cola compartida (evita crear 10,000+ pipelines)
$queue = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
foreach ($i in $ids) { $queue.Enqueue([string]$i) }

$worker = {
    param($Queue, $Client, $Cfg, $St, $Audit, $Skip, $Done, $FnDefs)
    foreach ($f in $FnDefs) { Set-Item "function:$($f.Name)" ([scriptblock]::Create($f.Body)) }
    $item = $null
    while (-not $St.Abort -and $Queue.TryDequeue([ref]$item)) {
        try { Invoke-Request -Id $item -Client $Client -Cfg $Cfg -St $St -Audit $Audit -Skip $Skip }
        catch { Add-Audit $Audit $item 'Error' '' '' $_.Exception.Message }
        finally { $Done.Add(1) }
    }
}

$pool = [runspacefactory]::CreateRunspacePool(1, $ThrottleLimit)
$pool.Open()
$jobs = @(foreach ($n in 1..$ThrottleLimit) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript($worker).AddArgument($queue).AddArgument($client).AddArgument($cfg).AddArgument($state).AddArgument($audit).AddArgument($skip).AddArgument($done).AddArgument($fnDefs)
    [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
})

try {
    # El hilo principal solo muestra progreso mientras los workers trabajan
    while (@($jobs | Where-Object { -not $_.Handle.IsCompleted }).Count -gt 0) {
        Start-Sleep -Seconds 5
        Write-Host ("Progreso: {0}/{1}" -f $done.Count, $total)
    }
    foreach ($j in $jobs) {
        try { [void]$j.PS.EndInvoke($j.Handle) } catch { Write-Warning $_.Exception.Message }
        $j.PS.Dispose()
    }
    $pool.Close(); $pool.Dispose()
}
finally {
    $audit.Dispose(); $skip.Dispose(); $client.Dispose(); $handler.Dispose()
    $sw.Stop()
}

# ---------------------------------------------------------------- Resumen
Write-Host ("`nTiempo: {0:hh\:mm\:ss}" -f $sw.Elapsed)
Import-Csv $auditPath | Group-Object estado | Sort-Object Name | ForEach-Object { Write-Host ("  {0,-13} {1}" -f $_.Name, $_.Count) }
if ($state.Abort) {
    Write-Warning "Ejecucion abortada: la sesion expiro ($($state.Reason)). Renueve la cookie y vuelva a ejecutar; se reanuda sola."
}
Write-Host "Auditoria: $auditPath"
