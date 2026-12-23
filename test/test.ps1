#requires -Version 5.1
<#
.SYNOPSIS
  Descarga masiva de logs de despliegue (output_*.txt) desde BMC BRPM / RLM sin usar la API REST.
#>
[CmdletBinding()]
param(
    [string]$CsvPath              = '.\ids.csv',
    [string]$IdColumn             = 'request_id',
    [string]$IdPattern            = '(?<!\d)\d{8}(?!\d)',
    [string]$BaseUrl              = '',
    [string]$Cookie               = $env:BRPM_COOKIE,
    [string]$CookieFile           = '.\cookie.txt',
    [string]$RpmSession           = $env:BRPM_RPM_SESSION,
    [string]$Login                = $env:BRPM_LOGIN,
    [string]$XsrfToken            = $env:BRPM_XSRF_TOKEN,
    [string]$UserAgent            = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) BrpmLogDownloader/1.0',
    [hashtable]$Headers           = @{},
    [string]$OutDir               = (Join-Path (Join-Path $HOME 'Documents') 'archivos_rlm'),
    [int]$ThrottleLimit           = 6,
    [int]$MaxRetries              = 5,
    [int]$TimeoutSec              = 60,
    [int]$DownloadTimeoutSec      = 300,
    [string]$StepNamePattern      = '(?i)^\s*Deploy\b.*$',
    [string]$StepFallbackPattern    = '(?i)\bDeploy(ment|s|ing|ed)?\b',
    [string]$ConfigPushPattern      = '(?i)\bCONFIG\s+PUSH\s+TO\s+GIT\b',
    [string]$StepXhrTemplate      = '/brpm/requests/{request_id}/steps/load_tab_data?display_only=true&id={step_id}&li_id=st_notes',
    [string]$StepsListXhrTemplate = '/brpm/requests/{request_id}/show_steps',
    [string]$DumpDir              = '',
    [string]$LoginPattern         = '(sign_in|login|logon|logout|sso|saml|session/new)',
    [int]$ExpiredQuorum           = 3,
    [switch]$ForceXhr,
    [string]$AuditPath            = '',
    [switch]$RetrySkipped,
    [switch]$PassThru,
    [object]$WebSession           = $null   # WebRequestSession que ya funciona
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

function Add-Audit {
    param($Writer, $Id, $Estado, $Step, $Ruta, $Detalle)
    $cells = @($Id, $Estado, $Step, $Ruta, $Detalle, [DateTime]::UtcNow.ToString('s')) |
        ForEach-Object { '"' + (([string]$_) -replace '"', '""') + '"' }
    $Writer.WriteLine($cells -join ',')
}

function Test-RealPermissionDenied {
    param([string]$Body, [string]$DeniedText)
    if ([string]::IsNullOrEmpty($Body)) { return $false }
    if ($Body.IndexOf($DeniedText, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
    # Una pagina real de request/steps puede citar la frase en notas u ocultos.
    if ($Body -match '(?i)\bclass\s*=\s*["''][^"'']*\bstep_name\b|\bid\s*=\s*["'']step_\d+') { return $false }
    return $Body -match '(?i)<(h1|h2|title|div[^>]*class=["''][^"'']*(alert|flash|error|permission|denied)[^"'']*["''])[^>]*>[\s\S]{0,400}appropriate permissions to access'
}

function Test-LoginPage {
    param([string]$Body)
    if ($Body -notmatch '(?i)<input[^>]*type\s*=\s*["'']password["'']') { return $false }
    # El HTML inicial de un request NO trae step_name ni step_N, solo steps_list/first_step_row.
    return $Body -notmatch '(?i)steps_list|first_step_row|steps_placeholder|step_name|step_\d+|automation_results'
}

function Get-RetryDelayMs {
    param([int]$Try, $Response)
    if ($Response -and $Response.Headers.RetryAfter -and $Response.Headers.RetryAfter.Delta) {
        return [int][Math]::Min(300000, $Response.Headers.RetryAfter.Delta.TotalMilliseconds)
    }
    return [int]([Math]::Min(60000, 1000 * [Math]::Pow(2, $Try)) + (Get-Random -Maximum 500))
}

# Un GET con reintentos. Con -Dest, una respuesta 2xx que no sea HTML se guarda en disco.
function Invoke-Http {
    param($Client, $Cfg, [string]$Url, [switch]$Xhr, [string]$Dest)
    $tmp = if ($Dest) { "$Dest.part" } else { '' }
    for ($try = 0; $try -le $Cfg.MaxRetries; $try++) {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
        if ($Xhr) {
            # Los headers del request tienen prioridad sobre DefaultRequestHeaders.
            [void]$req.Headers.TryAddWithoutValidation('X-Requested-With', 'XMLHttpRequest')
            [void]$req.Headers.TryAddWithoutValidation('Accept', 'text/javascript, text/html, application/xml, text/xml, */*')
        }
        $limit = if ($Dest) { $Cfg.DownloadTimeoutSec } else { $Cfg.TimeoutSec }
        $cts   = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($limit))
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $resp  = $null
        try {
            $resp = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode
            if (($code -eq 429 -or $code -ge 500) -and $try -lt $Cfg.MaxRetries) {
                Start-Sleep -Milliseconds (Get-RetryDelayMs $try $resp)
                continue
            }
            $type = "$($resp.Content.Headers.ContentType.MediaType)"
            $out  = @{ Code = $code; Body = ''; Location = "$($resp.Headers.Location)"; Type = $type; Error = $null; Saved = $false }
            $save = $Dest -and $code -ge 200 -and $code -lt 300 -and $type -notmatch 'html'

            # Con ResponseHeadersRead, HttpClient.Timeout no cubre el cuerpo: se limita aqui.
            $fs = $null
            try {
                if ($save) {
                    $fs   = [System.IO.File]::Create($tmp)
                    $task = $resp.Content.CopyToAsync($fs)
                } else {
                    $task = $resp.Content.ReadAsStringAsync()
                }
                $left = [int][Math]::Max(1000, $limit * 1000 - $clock.ElapsedMilliseconds)
                if (-not $task.Wait($left)) {
                    $resp.Dispose()
                    throw [System.TimeoutException]::new("Timeout de $limit s leyendo la respuesta")
                }
                if (-not $save) { $out.Body = $task.Result }
            }
            finally { if ($fs) { $fs.Dispose() } }

            if ($save) {
                $len      = [System.IO.FileInfo]::new($tmp).Length
                $expected = $resp.Content.Headers.ContentLength
                if ($len -le 0) { throw 'Archivo vacio' }
                if ($expected -and $len -ne $expected) { throw "Descarga truncada ($len de $expected bytes)" }
                if ([System.IO.File]::Exists($Dest)) { [System.IO.File]::Delete($Dest) }
                [System.IO.File]::Move($tmp, $Dest)
                $out.Saved = $true
            }
            return [pscustomobject]$out
        }
        catch {
            if ($try -ge $Cfg.MaxRetries) {
                return [pscustomobject]@{ Code = 0; Body = ''; Location = ''; Type = ''; Error = $_.Exception.GetBaseException().Message; Saved = $false }
            }
            Start-Sleep -Milliseconds (Get-RetryDelayMs $try $null)
        }
        finally {
            if ($resp) { $resp.Dispose() }
            $req.Dispose()
            $cts.Dispose()
            if ($tmp -and [System.IO.File]::Exists($tmp)) { [System.IO.File]::Delete($tmp) }
        }
    }
}

# Sigue redirecciones y clasifica. 'Expired' aqui es solo una SOSPECHA.
function Get-Page {
    param($Client, $Cfg, [string]$Url, [switch]$Xhr, [string]$Dest)
    $origin = ([Uri]$Url).GetLeftPart([UriPartial]::Authority)
    $new = { param($kind, $detail, $body, $code)
        [pscustomobject]@{ Kind = $kind; Detail = $detail; Body = $body; Code = $code } }

    $target = $Url; $viaLogin = $false; $retried = $false; $trace = @()
    for ($hop = 0; $hop -le 8; $hop++) {
        $r = Invoke-Http -Client $Client -Cfg $Cfg -Url $Url -Xhr:$Xhr -Dest $Dest
        if ($r.Error) { return & $new 'Error' $r.Error '' 0 }
        if ($r.Saved) { return & $new 'OK' '' '' $r.Code }
        $trace += "$($r.Code) $(([Uri]$Url).AbsolutePath)"   # sin query: puede traer tokens

        if ($r.Code -in 301, 302, 303, 307, 308) {
            if (-not $r.Location) { return & $new 'Error' "HTTP $($r.Code) sin Location" '' $r.Code }
            $next = [Uri]::new([Uri]$Url, $r.Location)
            # Un paso por login no implica sesion vencida: el servidor puede renovarla
            # con la cookie 'login' y volver. Se sigue y se juzga la pagina final.
            $isLogin = $next.AbsolutePath -match $Cfg.LoginPattern
            if ($next.GetLeftPart([UriPartial]::Authority) -ne $origin) {
                $kind = if ($isLogin) { 'Expired' } else { 'Error' }
                return & $new $kind "Redirect a otro host: $($next.Host)$($next.AbsolutePath) [$($trace -join ' > ')]" '' $r.Code
            }
            if ($isLogin) { $viaLogin = $true }
            $Url = $next.AbsoluteUri
            continue
        }

        $title  = [regex]::Match($r.Body, '(?is)<title>\s*(.*?)\s*</title>').Groups[1].Value
        $detail = "HTTP $($r.Code) $($r.Type) $title".Trim() + " [$($trace -join ' > ')]"
        if ($viaLogin -and ([Uri]$Url).AbsolutePath -ne ([Uri]$target).AbsolutePath) {
            # El login no devolvio a la URL pedida: un segundo intento ya con las cookies nuevas.
            if (-not $retried) { $retried = $true; $viaLogin = $false; $Url = $target; continue }
            return & $new 'Expired' "Redirige a login: $detail" $r.Body $r.Code
        }
        if (Test-RealPermissionDenied -Body $r.Body -DeniedText $Cfg.DeniedText) { return & $new 'Denied' $detail $r.Body $r.Code }
        if ($r.Code -in 401, 403)    { return & $new 'Expired' $detail $r.Body $r.Code }
        if ($r.Code -eq 404)         { return & $new 'NotFound' $detail $r.Body $r.Code }
        if ($r.Code -ge 300)         { return & $new 'Error' $detail $r.Body $r.Code }
        if (Test-LoginPage $r.Body)  { return & $new 'Expired' "Pagina de login: $detail" $r.Body $r.Code }
        if ($Dest)                   { return & $new 'Error' "Se esperaba el .txt: $detail" $r.Body $r.Code }
        return & $new 'OK' '' $r.Body $r.Code
    }
    $kind = if ($viaLogin) { 'Expired' } else { 'Error' }
    return & $new $kind "Demasiadas redirecciones [$($trace -join ' > ')]" '' 0
}

# Ante una sospecha, se prueba la sesion contra una pagina que ya funciono (canary).
function Get-CheckedPage {
    param($Client, $Cfg, $St, [string]$Url, [switch]$Xhr, [string]$Dest)
    $p = Get-Page -Client $Client -Cfg $Cfg -Url $Url -Xhr:$Xhr -Dest $Dest
    if ($p.Kind -ne 'Expired') {
        if ($p.Kind -eq 'OK') { $St.Suspects = 0 }
        return $p
    }
    if ($St.Canary) {
        $probe = Get-Page -Client $Client -Cfg $Cfg -Url $St.Canary
        if ($probe.Kind -eq 'OK') {
            # La sesion esta viva: el problema es solo de esta solicitud.
            if ($p.Code -eq 403) { $p.Kind = 'Denied' }
            elseif ($p.Code -ge 200 -and $p.Code -lt 300 -and -not $Dest) { $p.Kind = 'OK' }
            else { $p.Kind = 'Error'; $p.Detail = "Sesion activa; fallo puntual: $($p.Detail)" }
            return $p
        }
        if ($probe.Kind -eq 'Expired') {
            $St.Reason = $p.Detail; $St.Abort = $true
            return $p
        }
        $p.Kind = 'Error'; $p.Detail = "No se pudo verificar la sesion: $($probe.Detail)"
        return $p
    }
    # Sin canary todavia: hace falta quorum de sospechas seguidas.
    [System.Threading.Monitor]::Enter($St.SyncRoot)
    try {
        $St.Suspects = $St.Suspects + 1
        if ($St.Suspects -ge $St.Quorum) { $St.Reason = $p.Detail; $St.Abort = $true }
    }
    finally { [System.Threading.Monitor]::Exit($St.SyncRoot) }
    return $p
}

function Find-StepsByPattern {
    param([string]$Html, [string]$Pattern)
    if ([string]::IsNullOrEmpty($Html) -or [string]::IsNullOrEmpty($Pattern)) { return @() }
    $norm = $Html -replace '\\u003[cC]', '<' -replace '\\u003[eE]', '>' -replace '\\"', '"' -replace '\\/', '/' -replace '\\[nrt]', ' '

    $ids   = @([regex]::Matches($norm, '(?i)<td[^>]*\btitle\s*=\s*["''](\d{6,})["'']'))
    $idIdx = 0
    $names = @([regex]::Matches($norm, '(?i)<td[^>]*\bclass\s*=\s*["''][^"'']*\bstep_name\b[^"'']*["''][^>]*>'))
    $found = [ordered]@{}
    $results = New-Object System.Collections.Generic.List[object]

    foreach ($n in $names) {
        $title = [regex]::Match($n.Value, '(?i)\btitle\s*=\s*["'']([^"'']*)["'']')
        $name  = if ($title.Success) { [System.Net.WebUtility]::HtmlDecode($title.Groups[1].Value).Trim() } else { '' }
        if (-not $name -or $name -notmatch $Pattern) { continue }

        while ($idIdx + 1 -lt $ids.Count -and $ids[$idIdx + 1].Index -lt $n.Index) { $idIdx++ }
        if ($idIdx -ge $ids.Count -or $ids[$idIdx].Index -ge $n.Index) { continue }

        $owner = $ids[$idIdx]
        $sid   = $owner.Groups[1].Value
        if ($found.Contains($sid)) { continue }
        $end = if ($idIdx + 1 -lt $ids.Count) { $ids[$idIdx + 1].Index } else { $norm.Length }
        $seg = $norm.Substring($owner.Index, $end - $owner.Index)
        $found[$sid] = $true
        $results.Add([pscustomobject]@{ StepId = $sid; StepName = $name; Segment = $seg })
    }
    if ($results.Count -gt 0) { return $results.ToArray() }

    # Respaldo: formato id="step_<n>"
    $ms  = [regex]::Matches($norm, '(?i)\bid\s*=\s*["'']step_(\d+)["'']')
    $map = [ordered]@{}
    $namesMap = [ordered]@{}
    for ($i = 0; $i -lt $ms.Count; $i++) {
        $sid = $ms[$i].Groups[1].Value
        $end = if ($i + 1 -lt $ms.Count) { $ms[$i + 1].Index } else { $norm.Length }
        $seg = $norm.Substring($ms[$i].Index, $end - $ms[$i].Index)
        if ($map.Contains($sid)) { $map[$sid] += $seg } else { $map[$sid] = $seg }
    }
    foreach ($sid in $map.Keys) {
        $matchedName = $null
        foreach ($frag in [regex]::Split($map[$sid], '<[^>]+>')) {
            $t = [System.Net.WebUtility]::HtmlDecode($frag).Trim()
            if ($t -and $t -match $Pattern) { $matchedName = $t; break }
        }
        if ($null -ne $matchedName -and -not $namesMap.Contains($sid)) {
            $namesMap[$sid] = $true
            $results.Add([pscustomobject]@{ StepId = $sid; StepName = $matchedName; Segment = $map[$sid] })
        }
    }
    return $results.ToArray()
}

function Find-OutputLink {
    param([string]$Text, [string]$RequestId, [string]$StepId, [switch]$Generic)
    $t  = [System.Net.WebUtility]::HtmlDecode(($Text -replace '\\/', '/' -replace '\\"', '"'))
    $rx = '(/[^"''\s<>]*?automation_results/requests/' + [regex]::Escape($RequestId) + '/[^"''\s<>/]+/step_' + [regex]::Escape($StepId) + '/output_[^"''\s<>]*?\.txt)'
    $m  = [regex]::Matches($t, $rx, 'IgnoreCase')
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    if ($Generic) {
        $m2 = [regex]::Matches($t, '(?i)class\s*=\s*["'']output_link["''][^>]*>\s*<a[^>]*\bhref\s*=\s*["'']([^"'']+\.txt[^"'']*)["'']')
        if ($m2.Count -gt 0) { return $m2[$m2.Count - 1].Groups[1].Value }
    }
    return $null
}

function Complete-Failure {
    param($Page, $Id, [string]$StepId, [string]$Stage, $Cfg, $Audit, $Skip)
    if ($Cfg.DumpDir -and $Page.Body) {
        [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${Id}_$($Page.Kind)_$Stage.html"), $Page.Body)
    }
    switch ($Page.Kind) {
        'Denied'   { Add-Audit $Audit $Id 'NoPermission' $StepId '' "${Stage}: $($Page.Detail)"; $Skip.WriteLine("$Id`t$([DateTime]::UtcNow.ToString('s'))") }
        'NotFound' { Add-Audit $Audit $Id 'NotFound' $StepId '' "${Stage}: $($Page.Detail)" }
        'Expired'  { Add-Audit $Audit $Id 'Error' $StepId '' "SesionExpirada(${Stage}): $($Page.Detail)" }
        default    { Add-Audit $Audit $Id 'Error' $StepId '' "${Stage}: $($Page.Detail)" }
    }
}

function Invoke-Request {
    param($Id, $Client, $Cfg, $St, $Audit, $Skip, $Push)
    $id     = [string]$Id
    $dest   = Join-Path $Cfg.RequestsDir "solicitud_${id}_.txt"
    $stepId = ''
    try {
        $fi = [System.IO.FileInfo]::new($dest)
        if ($fi.Exists -and $fi.Length -gt 0) {
            Add-Audit $Audit $id 'Downloaded' '' $dest 'YaExistia'
            return
        }

        $mainUrl = "$($Cfg.Base)/brpm/requests/$id"
        $p = Get-CheckedPage -Client $Client -Cfg $Cfg -St $St -Url $mainUrl
        if ($p.Kind -ne 'OK') { Complete-Failure $p $id '' 'request' $Cfg $Audit $Skip; return }
        if ($p.Body -match '(?i)steps_list|first_step_row') { $St.Canary = $mainUrl }

        if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_main.html"), $p.Body) }
        $html = $p.Body

        # Cascada de busqueda de steps:
        # 1) Principal (Deploy al inicio)
        # 2) Secundario (Deploy/Deployment en cualquier parte)
        # 3) Solo reporte (CONFIG PUSH TO GIT -> no descarga)
        $tier  = 'Primary'
        $steps = @(Find-StepsByPattern -Html $html -Pattern $Cfg.StepPattern)

        if ($steps.Count -eq 0 -and $Cfg.StepsListXhr) {
            $lx = $Cfg.StepsListXhr.Replace('{request_id}', $id)
            $lp = Get-CheckedPage -Client $Client -Cfg $Cfg -St $St -Url "$($Cfg.Base)$lx" -Xhr
            # Si la lista falla no se puede afirmar NoDeployStep.
            if ($lp.Kind -ne 'OK') { Complete-Failure $lp $id '' 'lista_steps' $Cfg $Audit $Skip; return }
            if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_stepslist.txt"), $lp.Body) }
            $html  = $html + "`n" + $lp.Body
            $steps = @(Find-StepsByPattern -Html $html -Pattern $Cfg.StepPattern)
        }

        if ($steps.Count -eq 0 -and $Cfg.StepFallbackPattern) {
            $steps = @(Find-StepsByPattern -Html $html -Pattern $Cfg.StepFallbackPattern)
            if ($steps.Count -gt 0) { $tier = 'Fallback' }
        }

        if ($steps.Count -eq 0 -and $Cfg.ConfigPushPattern) {
            $cfgSteps = @(Find-StepsByPattern -Html $html -Pattern $Cfg.ConfigPushPattern)
            if ($cfgSteps.Count -gt 0) {
                $lastCfg = $cfgSteps[$cfgSteps.Count - 1]
                Add-Audit $Audit $id 'ConfigPushToGit' $lastCfg.StepId '' "Step=$($lastCfg.StepName) (sin descarga)"
                $Push.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))")
                return
            }
        }

        if ($steps.Count -eq 0) {
            $nMark = [regex]::Matches($html, 'step_name|id\s*=\s*\\?["'']step_\d+').Count
            Add-Audit $Audit $id 'NoDeployStep' '' '' "marcadores de step en HTML: $nMark (revisar patrones o -StepsListXhrTemplate)"
            return
        }

        [array]::Reverse($steps)
        $link = $null; $origin = 'HTML'; $matchedStepName = ''
        foreach ($s in $steps) {
            $stepId = $s.StepId
            $matchedStepName = $s.StepName
            if (-not $Cfg.ForceXhr) {
                $link = Find-OutputLink $s.Segment $id $s.StepId -Generic
                if (-not $link) { $link = Find-OutputLink $html $id $s.StepId }
            }
            if (-not $link) {
                $origin = 'XHR'
                $x  = $Cfg.XhrTemplate.Replace('{request_id}', $id).Replace('{step_id}', $s.StepId)
                $xp = Get-CheckedPage -Client $Client -Cfg $Cfg -St $St -Url "$($Cfg.Base)$x" -Xhr
                if ($xp.Kind -ne 'OK') { Complete-Failure $xp $id $stepId 'step' $Cfg $Audit $Skip; return }
                if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_step_$($s.StepId).txt"), $xp.Body) }
                $link = Find-OutputLink $xp.Body $id $s.StepId -Generic
            }
            if ($link) { break }
        }

        if (-not $link) {
            Add-Audit $Audit $id 'Error' $stepId '' "SinEnlaceLog (tier=$tier, step=$matchedStepName)"
            return
        }

        $url = [Uri]::new([Uri]$Cfg.Base, $link)
        if ($url.GetLeftPart([UriPartial]::Authority) -ne ([Uri]$Cfg.Base).GetLeftPart([UriPartial]::Authority)) {
            Add-Audit $Audit $id 'Error' $stepId '' "Enlace a otro host: $($url.AbsoluteUri)"
            return
        }
        $dl = Get-CheckedPage -Client $Client -Cfg $Cfg -St $St -Url $url.AbsoluteUri -Dest $dest
        if ($dl.Kind -eq 'OK') { Add-Audit $Audit $id 'Downloaded' $stepId $dest "via $origin (${tier}: $matchedStepName)" }
        else { Complete-Failure $dl $id $stepId 'descarga' $Cfg $Audit $Skip }
    }
    catch { Add-Audit $Audit $id 'Error' $stepId '' $_.Exception.Message }
}

# ---------------------------------------------------------------- Preparacion

function Resolve-FullPath {
    param([string]$Path)
    # .NET resuelve rutas relativas contra el directorio del proceso, no contra $PWD.
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

$baseUri = $null
if (-not [Uri]::TryCreate($BaseUrl.TrimEnd('/'), [UriKind]::Absolute, [ref]$baseUri) -or $baseUri.Scheme -notin 'http', 'https') {
    throw "-BaseUrl debe ser una URL absoluta http(s). Valor actual: '$BaseUrl'"
}

if ($WebSession) {
    # Se usan tal cual las cookies y el User-Agent de la sesion entregada.
    $Cookie = ''; $RpmSession = ''; $Login = ''; $XsrfToken = ''
    if ($WebSession.UserAgent) { $UserAgent = $WebSession.UserAgent }
}
$source = 'parametros -Cookie/-RpmSession o variables de entorno BRPM_*'
if (-not $WebSession -and -not $Cookie -and -not $RpmSession -and (Test-Path -LiteralPath $CookieFile)) {
    $Cookie = Get-Content -LiteralPath $CookieFile -Raw
    $source = "archivo $CookieFile"
}
if (-not $WebSession -and -not $Cookie -and -not $RpmSession) {
    throw "Falta la sesion: use -RpmSession/-Login/-XsrfToken, -Cookie, `$env:BRPM_COOKIE o $CookieFile"
}
$Cookie = ("$Cookie" -replace '^\s*Cookie:\s*', '').Trim()

if (-not (Test-Path -LiteralPath $CsvPath)) { throw "No existe $CsvPath" }
$lines = @(Get-Content -LiteralPath $CsvPath | Where-Object { $_ -and $_.Trim() })
if ($lines.Count -eq 0) { throw "$CsvPath esta vacio" }
$first = $lines[0].Trim().Trim([char]0xFEFF)
if ($first -match '^["'']?\d') {
    $raw = $lines
} else {
    $delim = ','
    foreach ($d in ',', ';', "`t", '|') { if ($first.Contains($d)) { $delim = $d; break } }
    $rows = @(Import-Csv -LiteralPath $CsvPath -Delimiter $delim)
    if ($rows.Count -eq 0) { throw "$CsvPath no tiene filas de datos" }
    $props = @($rows[0].PSObject.Properties.Name)
    $col   = if ($props -contains $IdColumn) { $IdColumn } else { $props[0] }
    $raw   = @($rows | ForEach-Object { $_.$col })
}

$OutDir      = Resolve-FullPath $OutDir
$RequestsDir = Join-Path $OutDir 'solicitudes'
$AuditDir    = Join-Path $OutDir 'auditoria'
[void][System.IO.Directory]::CreateDirectory($RequestsDir)
[void][System.IO.Directory]::CreateDirectory($AuditDir)
if ($DumpDir) { $DumpDir = Resolve-FullPath $DumpDir; [void][System.IO.Directory]::CreateDirectory($DumpDir) }

# Omitidos de corridas anteriores. El omitidos_sin_permiso.log antiguo NO se lee:
# registraba como sin permiso cualquier 401/403, incluidas sesiones vencidas.
$skipPath = Join-Path $AuditDir 'omitidos_permiso_v2.log'
$pushPath = Join-Path $AuditDir 'config_push_to_git.log'
$omit = New-Object 'System.Collections.Generic.HashSet[string]'
if (-not $RetrySkipped) {
    foreach ($f in $skipPath, $pushPath) {
        if (Test-Path -LiteralPath $f) {
            foreach ($l in [System.IO.File]::ReadAllLines($f)) { [void]$omit.Add($l.Split("`t")[0]) }
        }
    }
}

$idRx = [regex]$IdPattern
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
$ids  = New-Object 'System.Collections.Generic.List[string]'
$omitted = 0; $matched = 0
foreach ($r in $raw) {
    $mm = $idRx.Match([string]$r)
    if (-not $mm.Success -or -not $seen.Add($mm.Value)) { continue }
    $matched++
    if ($omit.Contains($mm.Value)) { $omitted++ } else { [void]$ids.Add($mm.Value) }
}
if ($matched -eq 0) { throw "No se encontraron IDs que cumplan $IdPattern" }

Get-ChildItem -LiteralPath $RequestsDir -Filter '*.part' -ErrorAction SilentlyContinue | Remove-Item -Force

$jar = if ($WebSession) { $source = '-WebSession'; $WebSession.Cookies } else { [System.Net.CookieContainer]::new() }
function Add-SessionCookie {
    param([string]$Name, [string]$Value)
    try {
        $ck = [System.Net.Cookie]::new($Name, $Value)
        $ck.Path = '/'
        # Add(Uri, Cookie) evita problemas de dominio con hosts sin punto o IP.
        $jar.Add($baseUri, $ck)
    }
    catch {
        if ($Name -in '_rpm_session', 'login') { throw "Cookie '$Name' invalida (copie el valor URL-encoded, sin ; ni ,): $($_.Exception.Message)" }
        Write-Warning "Cookie ignorada: $Name"
    }
}
foreach ($pair in $Cookie.Split([char[]]";`r`n", [StringSplitOptions]::RemoveEmptyEntries)) {
    $i = $pair.IndexOf('=')
    if ($i -ge 1) { Add-SessionCookie $pair.Substring(0, $i).Trim() $pair.Substring($i + 1).Trim() }
}
$named = @{ '_rpm_session' = $RpmSession; 'login' = $Login; 'XSRF-TOKEN' = $XsrfToken }
foreach ($name in $named.Keys) { if ($named[$name]) { Add-SessionCookie $name $named[$name].Trim() } }
$sent = @($jar.GetCookies($baseUri) | ForEach-Object { $_.Name })
if ($sent.Count -eq 0) { throw "Ninguna cookie quedo asociada a $($baseUri.AbsoluteUri)" }
Write-Host "Sesion desde ${source}. Cookies que se enviaran: $($sent -join ', ')"

[System.Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(10, $ThrottleLimit * 2)
$handler = [System.Net.Http.HttpClientHandler]::new()
$handler.CookieContainer        = $jar
$handler.UseCookies             = $true
$handler.AllowAutoRedirect      = $false
$handler.AutomaticDecompression = [System.Net.DecompressionMethods]'GZip,Deflate'
$client = [System.Net.Http.HttpClient]::new($handler)
$client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan   # el limite va por request (CancellationToken)
$client.DefaultRequestHeaders.UserAgent.ParseAdd($UserAgent)
foreach ($h in $Headers.GetEnumerator()) {
    # Accept-Encoding del navegador (br, zstd) devuelve cuerpos que .NET Framework no descomprime.
    if ($h.Key -in 'Cookie', 'User-Agent', 'Accept-Encoding', 'If-None-Match', 'If-Modified-Since', 'Host', 'Connection', 'Content-Length') { continue }
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation([string]$h.Key, [string]$h.Value)
}

$cfg = @{
    Base                = $baseUri.AbsoluteUri.TrimEnd('/')
    RequestsDir         = $RequestsDir
    MaxRetries          = $MaxRetries
    TimeoutSec          = $TimeoutSec
    DownloadTimeoutSec  = $DownloadTimeoutSec
    StepPattern         = $StepNamePattern
    StepFallbackPattern = $StepFallbackPattern
    ConfigPushPattern   = $ConfigPushPattern
    XhrTemplate         = $StepXhrTemplate
    StepsListXhr        = $StepsListXhrTemplate
    LoginPattern        = $LoginPattern
    ForceXhr            = [bool]$ForceXhr
    DumpDir             = $DumpDir
    DeniedText          = 'You do not have the appropriate permissions to access the page you requested'
}

$state = [hashtable]::Synchronized(@{
    Abort    = $false
    Reason   = ''
    Canary   = ''
    Suspects = 0
    Quorum   = [Math]::Max(1, $ExpiredQuorum)
    Done     = 0
})

if (-not $AuditPath) { $AuditPath = Join-Path $AuditDir ("auditoria_{0}.csv" -f (Get-Date -Format 'yyyyMMdd_HHmmss_fff')) }
$AuditPath = Resolve-FullPath $AuditPath

function New-LogWriter {
    param([string]$Path, [string]$Header)
    $isNew = -not (Test-Path -LiteralPath $Path)
    $sw = [System.IO.StreamWriter]::new($Path, $true, [System.Text.UTF8Encoding]::new($false))
    $sw.AutoFlush = $true
    if ($Header -and $isNew) { $sw.WriteLine($Header) }
    [System.IO.TextWriter]::Synchronized($sw)
}

$queue = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
foreach ($i in $ids) { $queue.Enqueue($i) }

$iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
foreach ($name in 'Add-Audit', 'Test-RealPermissionDenied', 'Test-LoginPage', 'Get-RetryDelayMs', 'Invoke-Http', 'Get-Page',
                  'Get-CheckedPage', 'Find-StepsByPattern', 'Find-OutputLink', 'Complete-Failure', 'Invoke-Request') {
    $body = (Get-Command $name -CommandType Function).Definition
    $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new($name, $body))
}

$worker = {
    param($Queue, $Client, $Cfg, $St, $Audit, $Skip, $Push)
    $ErrorActionPreference = 'Stop'
    $item = $null
    while (-not $St.Abort -and $Queue.TryDequeue([ref]$item)) {
        try { Invoke-Request -Id $item -Client $Client -Cfg $Cfg -St $St -Audit $Audit -Skip $Skip -Push $Push }
        catch { Add-Audit $Audit $item 'Error' '' '' $_.Exception.Message }
        finally {
            [System.Threading.Monitor]::Enter($St.SyncRoot)
            try { $St.Done = $St.Done + 1 } finally { [System.Threading.Monitor]::Exit($St.SyncRoot) }
        }
    }
}

$audit = $null; $skip = $null; $push = $null; $pool = $null; $jobs = @()
try {
    $audit = New-LogWriter $AuditPath 'request_id,estado,step_id,ruta_archivo,detalle,fecha_utc'
    $skip  = New-LogWriter $skipPath ''
    $push  = New-LogWriter $pushPath ''
    $pool  = [runspacefactory]::CreateRunspacePool(1, $ThrottleLimit, $iss, $Host)
    $pool.Open()
    $jobs = @(foreach ($n in 1..$ThrottleLimit) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($worker.ToString()).AddArgument($queue).AddArgument($client).AddArgument($cfg).AddArgument($state).AddArgument($audit).AddArgument($skip).AddArgument($push)
        [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    })

    $tick = 0
    while (@($jobs | Where-Object { -not $_.Handle.IsCompleted }).Count -gt 0) {
        Start-Sleep -Milliseconds 500
        if ((++$tick % 10) -eq 0) { Write-Host ("Progreso: {0}/{1}" -f $state.Done, $ids.Count) }
    }
    foreach ($j in $jobs) {
        try { [void]$j.PS.EndInvoke($j.Handle) } catch { Write-Warning "Worker detenido: $($_.Exception.Message)" }
        foreach ($e in $j.PS.Streams.Error) { Write-Warning "Error en worker: $e" }
    }
}
finally {
    $state.Abort = $state.Abort -or ($jobs.Count -gt 0 -and @($jobs | Where-Object { -not $_.Handle.IsCompleted }).Count -gt 0)
    foreach ($j in $jobs) { $j.PS.Dispose() }
    if ($pool)  { $pool.Dispose() }
    if ($audit) { $audit.Dispose() }
    if ($skip)  { $skip.Dispose() }
    if ($push)  { $push.Dispose() }
    $client.Dispose(); $handler.Dispose()
}

# Resumen ligero sin Import-Csv masivo
$counts = @{}
$sr = [System.IO.StreamReader]::new($AuditPath)
try {
    $null = $sr.ReadLine()
    while ($null -ne ($line = $sr.ReadLine())) {
        $cols = $line -split ',', 3
        if ($cols.Count -ge 2) {
            $estado = $cols[1].Trim('"')
            $counts[$estado] = ([int]$counts[$estado]) + 1
        }
    }
} finally { $sr.Dispose() }
$counts.GetEnumerator() | Sort-Object Name | ForEach-Object {
    Write-Host ("  {0,-16} {1}" -f $_.Key, $_.Value)
}
if ($omitted) { Write-Host "  Omitidos por corridas previas: $omitted (use -RetrySkipped para reintentarlos)" }
if ($state.Abort) {
    Write-Warning "Ejecucion abortada: la sesion expiro o se interrumpio ($($state.Reason)). Renueve la cookie y vuelva a ejecutar; se reanuda sola."
} elseif ($queue.Count -gt 0) {
    Write-Warning "Quedaron $($queue.Count) solicitudes sin procesar (workers detenidos)."
}
Write-Host "Auditoria: $AuditPath"

if ($PassThru) {
    [pscustomobject]@{
        Total = $ids.Count; Omitidos = $omitted; Pendientes = $queue.Count
        Abortado = [bool]$state.Abort; Motivo = $state.Reason; Counts = $counts; AuditPath = $AuditPath
    }
}
