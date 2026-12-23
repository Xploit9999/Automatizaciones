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
    [switch]$ForceXhr
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

function Add-Audit {
    param($Writer, $Id, $Estado, $Step, $Ruta, $Detalle)
    $cells = @($Id, $Estado, $Step, $Ruta, $Detalle, [DateTime]::UtcNow.ToString('s')) |
        ForEach-Object { '"' + (([string]$_) -replace '"', '""') + '"' }
    $Writer.WriteLine($cells -join ',')
}

function Test-RealPermissionDenied {
    param([int]$Code, [string]$Body, [string]$DeniedText)
    if ($Code -in 401, 403) { return $true }
    if ([string]::IsNullOrEmpty($Body)) { return $false }

    # Evita falsos positivos por banners ocultos o comentarios dentro de pasos:
    # solo se considera denegado si aparece en titulo/h1/h2/alerta principal o bloque corto de acceso
    $hasPhrase = $Body.IndexOf($DeniedText, [StringComparison]::OrdinalIgnoreCase) -ge 0
    if (-not $hasPhrase) { return $false }

    # Si la pagina tiene estructura de request/steps real, un match suelto suele ser ruido
    $looksLikeRequestPage = ($Body -match '(?i)\bclass\s*=\s*["''][^"'']*\bstep_name\b' -or $Body -match '(?i)\bid\s*=\s*["'']step_\d+')
    if ($looksLikeRequestPage) { return $false }

    $inHeaderOrAlert = $Body -match '(?i)<(h1|h2|title|div[^>]*class=["''][^"'']*(alert|flash|error|permission|denied)[^"'']*["''])[^>]*>[\s\S]{0,400}appropriate permissions to access'
    return $inHeaderOrAlert
}

function Send-Text {
    param($Client, $Cfg, [string]$Url, [switch]$Xhr)
    for ($try = 0; $try -le $Cfg.MaxRetries; $try++) {
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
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
        if (Test-RealPermissionDenied -Code $r.Code -Body $r.Body -DeniedText $Cfg.DeniedText) {
            return [pscustomobject]@{ Kind = 'Denied'; Body = ''; Detail = "HTTP $($r.Code)" }
        }
        if ($r.Code -in 401, 403) { return [pscustomobject]@{ Kind = 'Expired'; Body = ''; Detail = "HTTP $($r.Code)" } }
        if ($r.Code -eq 404)      { return [pscustomobject]@{ Kind = 'NotFound'; Body = ''; Detail = 'HTTP 404' } }
        if ($r.Code -ge 400)      { return [pscustomobject]@{ Kind = 'Error'; Body = ''; Detail = "HTTP $($r.Code)" } }
        if ($r.Body -match '(?i)type\s*=\s*["'']password["'']' -and $r.Body -notmatch 'step_\d+' -and $r.Body -notmatch 'step_name') {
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
        $cts  = [System.Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($Cfg.DownloadTimeoutSec))
        $resp = $null
        try {
            $resp = $Client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cts.Token).GetAwaiter().GetResult()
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
                if ($code -in 401, 403) { return [pscustomobject]@{ Kind = 'Expired'; Detail = "HTTP $code" } }
                if (Test-RealPermissionDenied -Code $code -Body $b -DeniedText $Cfg.DeniedText) {
                    return [pscustomobject]@{ Kind = 'Denied'; Detail = "HTTP $code" }
                }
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
        finally {
            if ($resp) { $resp.Dispose() }
            $cts.Dispose()
        }
    }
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

function Register-Expired {
    param($St, [string]$Reason)
    $count = [System.Threading.Interlocked]::Increment([ref]$St.ExpiredStreak)
    if ($count -ge $St.ExpiredQuorum) {
        $St.Abort  = $true
        $St.Reason = $Reason
        return $true
    }
    return $false
}

function Reset-ExpiredStreak {
    param($St)
    [System.Threading.Interlocked]::Exchange([ref]$St.ExpiredStreak, 0) | Out-Null
}

function Invoke-Request {
    param($Id, $Client, $Cfg, $St, $Audit, $Skip)
    $id     = [string]$Id
    $dest   = Join-Path $Cfg.RequestsDir "solicitud_${id}_.txt"
    $stepId = ''
    try {
        $fi = [System.IO.FileInfo]::new($dest)
        if ($fi.Exists -and $fi.Length -gt 0) {
            Reset-ExpiredStreak $St
            Add-Audit $Audit $id 'Downloaded' '' $dest 'YaExistia'
            return
        }

        $p = Get-Page -Client $Client -Cfg $Cfg -Url "$($Cfg.Base)/brpm/requests/$id"
        switch ($p.Kind) {
            'Expired'  {
                $aborted = Register-Expired $St $p.Detail
                Add-Audit $Audit $id 'Error' '' '' "SesionExpirada(quorum=$($St.ExpiredStreak)/$($St.ExpiredQuorum)): $($p.Detail)"
                return
            }
            'Denied'   {
                Reset-ExpiredStreak $St
                Add-Audit $Audit $id 'NoPermission' '' '' $p.Detail
                $Skip.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))")
                return
            }
            'NotFound' { Reset-ExpiredStreak $St; Add-Audit $Audit $id 'NotFound' '' '' $p.Detail; return }
            'Error'    { Add-Audit $Audit $id 'Error' '' '' $p.Detail; return }
        }
        Reset-ExpiredStreak $St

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
            $lp = Get-Page -Client $Client -Cfg $Cfg -Url "$($Cfg.Base)$lx" -Xhr
            if ($lp.Kind -eq 'Expired') {
                Register-Expired $St $lp.Detail | Out-Null
                Add-Audit $Audit $id 'Error' '' '' "SesionExpirada(lista steps): $($lp.Detail)"
                return
            }
            if ($lp.Kind -eq 'OK') {
                if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_stepslist.txt"), $lp.Body) }
                $html  = $html + "`n" + $lp.Body
                $steps = @(Find-StepsByPattern -Html $html -Pattern $Cfg.StepPattern)
            }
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
                $xp = Get-Page -Client $Client -Cfg $Cfg -Url "$($Cfg.Base)$x" -Xhr
                if ($xp.Kind -eq 'Expired') {
                    Register-Expired $St $xp.Detail | Out-Null
                    Add-Audit $Audit $id 'Error' $stepId '' "SesionExpirada(XHR): $($xp.Detail)"
                    return
                }
                if ($xp.Kind -eq 'OK') {
                    if ($Cfg.DumpDir) { [System.IO.File]::WriteAllText((Join-Path $Cfg.DumpDir "raw_${id}_step_$($s.StepId).txt"), $xp.Body) }
                    $link = Find-OutputLink $xp.Body $id $s.StepId -Generic
                }
            }
            if ($link) { break }
        }

        if (-not $link) {
            Add-Audit $Audit $id 'Error' $stepId '' "SinEnlaceLog (tier=$tier, step=$matchedStepName)"
            return
        }

        $url = [Uri]::new([Uri]$Cfg.Base, $link).AbsoluteUri
        $dl  = Save-Download -Client $Client -Cfg $Cfg -Url $url -Dest $dest
        switch ($dl.Kind) {
            'OK'      { Add-Audit $Audit $id 'Downloaded' $stepId $dest "via $origin ($tier: $matchedStepName)" }
            'Denied'  { Add-Audit $Audit $id 'NoPermission' $stepId '' $dl.Detail; $Skip.WriteLine("$id`t$([DateTime]::UtcNow.ToString('s'))") }
            'Expired' { Register-Expired $St $dl.Detail | Out-Null; Add-Audit $Audit $id 'Error' $stepId '' "SesionExpirada(descarga): $($dl.Detail)" }
            default   { Add-Audit $Audit $id 'Error' $stepId '' $dl.Detail }
        }
    }
    catch { Add-Audit $Audit $id 'Error' $stepId '' $_.Exception.Message }
}

# ---------------------------------------------------------------- Preparacion

if (-not $Cookie -and -not $RpmSession -and (Test-Path -LiteralPath $CookieFile)) { $Cookie = Get-Content -LiteralPath $CookieFile -Raw }
if (-not $Cookie -and -not $RpmSession) {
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

$idRx  = [regex]$IdPattern
$valid = New-Object 'System.Collections.Generic.List[string]'
foreach ($r in $raw) {
    $mm = $idRx.Match([string]$r)
    if ($mm.Success) { [void]$valid.Add($mm.Value) }
}
$ids = @($valid | Select-Object -Unique)
if ($ids.Count -eq 0) { throw "No se encontraron IDs que cumplan $IdPattern" }

$RequestsDir = Join-Path $OutDir 'solicitudes'
$AuditDir    = Join-Path $OutDir 'auditoria'
[void][System.IO.Directory]::CreateDirectory($OutDir)
[void][System.IO.Directory]::CreateDirectory($RequestsDir)
[void][System.IO.Directory]::CreateDirectory($AuditDir)
if ($DumpDir) { [void][System.IO.Directory]::CreateDirectory($DumpDir) }

Get-ChildItem -LiteralPath $RequestsDir -Filter '*.part' -ErrorAction SilentlyContinue | Remove-Item -Force

$baseUri = [Uri]($BaseUrl.TrimEnd('/'))
$jar = [System.Net.CookieContainer]::new()
foreach ($pair in $Cookie.Split([char[]]';', [StringSplitOptions]::RemoveEmptyEntries)) {
    $i = $pair.IndexOf('=')
    if ($i -lt 1) { continue }
    try { $jar.Add([System.Net.Cookie]::new($pair.Substring(0, $i).Trim(), $pair.Substring($i + 1).Trim(), '/', $baseUri.Host)) }
    catch { Write-Warning "Cookie ignorada: $($pair.Substring(0, $i))" }
}
foreach ($c in @{ '_rpm_session' = $RpmSession; 'login' = $Login; 'XSRF-TOKEN' = $XsrfToken }.GetEnumerator()) {
    if ($c.Value) {
        try { $jar.Add([System.Net.Cookie]::new($c.Key, $c.Value, '/', $baseUri.Host)) }
        catch { Write-Warning "Cookie nombrada ignorada: $($c.Key)" }
    }
}
[System.Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(10, $ThrottleLimit * 2)
$handler = [System.Net.Http.HttpClientHandler]::new()
$handler.CookieContainer        = $jar
$handler.UseCookies             = $true
$handler.AllowAutoRedirect      = $false
$handler.AutomaticDecompression = [System.Net.DecompressionMethods]'GZip,Deflate'
$client = [System.Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
$client.DefaultRequestHeaders.UserAgent.ParseAdd($UserAgent)
foreach ($h in $Headers.GetEnumerator()) {
    if ($h.Key -in 'Cookie', 'User-Agent') { continue }
    [void]$client.DefaultRequestHeaders.TryAddWithoutValidation([string]$h.Key, [string]$h.Value)
}

$cfg = @{
    Base               = $baseUri.AbsoluteUri.TrimEnd('/')
    OutDir             = $OutDir
    RequestsDir        = $RequestsDir
    AuditDir           = $AuditDir
    MaxRetries         = $MaxRetries
    DownloadTimeoutSec = $DownloadTimeoutSec
    StepPattern        = $StepNamePattern
    StepFallbackPattern = $StepFallbackPattern
    ConfigPushPattern  = $ConfigPushPattern
    XhrTemplate        = $StepXhrTemplate
    LoginPattern       = $LoginPattern
    ForceXhr           = [bool]$ForceXhr
    StepsListXhr       = $StepsListXhrTemplate
    DumpDir            = $DumpDir
    DeniedText         = 'You do not have the appropriate permissions to access the page you requested'
}

$state = [hashtable]::Synchronized(@{
    Abort         = $false
    Reason        = ''
    ExpiredStreak = 0
    ExpiredQuorum = [Math]::Max(1, $ExpiredQuorum)
})
$done  = [System.Collections.Concurrent.ConcurrentBag[int]]::new()
$total = $ids.Count

$stamp     = Get-Date -Format 'yyyyMMdd_HHmmss'
$auditPath = Join-Path $AuditDir "auditoria_$stamp.csv"
$mk = { param($p, $hdr)
    $sw = [System.IO.StreamWriter]::new($p, $true, [System.Text.UTF8Encoding]::new($false))
    $sw.AutoFlush = $true
    if ($hdr) { $sw.WriteLine($hdr) }
    [System.IO.TextWriter]::Synchronized($sw) }
$audit = & $mk $auditPath 'request_id,estado,step_id,ruta_archivo,detalle,fecha_utc'
$skip  = & $mk (Join-Path $AuditDir 'omitidos_sin_permiso.log') $null

$fnDefs = 'Add-Audit', 'Test-RealPermissionDenied', 'Send-Text', 'Get-Page', 'Save-Download',
          'Find-StepsByPattern', 'Find-OutputLink', 'Register-Expired', 'Reset-ExpiredStreak', 'Invoke-Request' |
    ForEach-Object { @{ Name = $_; Body = (Get-Command $_ -CommandType Function).ScriptBlock.ToString() } }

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
}

# Resumen ligero sin Import-Csv masivo
$counts = @{}
$sr = [System.IO.StreamReader]::new($auditPath)
try {
    $null = $sr.ReadLine()
    while ($null -ne ($line = $sr.ReadLine())) {
        $cols = $line -split ','
        if ($cols.Count -ge 2) {
            $estado = $cols[1].Trim('"')
            $counts[$estado] = ([int]$counts[$estado]) + 1
        }
    }
} finally { $sr.Dispose() }
$counts.GetEnumerator() | Sort-Object Name | ForEach-Object {
    Write-Host ("  {0,-16} {1}" -f $_.Key, $_.Value)
}
if ($state.Abort) {
    Write-Warning "Ejecucion abortada: la sesion expiro ($($state.Reason)). Renueve la cookie y vuelva a ejecutar; se reanuda sola."
}
Write-Host "Auditoria: $auditPath"
