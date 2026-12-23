#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$InputCsv             = '.\ids_unicos.csv',
    [string]$ScraperPath          = '.\Get-BrpmLogs.ps1',
    [string]$IdColumn             = 'request_id',
    [int]$BatchSize               = 10000,
    [int]$ThrottleLimit           = 6,
    [string]$OutDir               = (Join-Path (Join-Path $HOME 'Documents') 'archivos_rlm'),
    [string]$BatchRoot            = '.\brpm_batches',
    [string]$ResumeRunDir         = '',
    [hashtable]$ScraperParameters = @{},
    [string]$IdPattern            = '(?<!\d)\d{8}(?!\d)',
    [int]$SuspectMinRecords       = 50
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName Microsoft.VisualBasic

if ($BatchSize -lt 1)     { throw 'BatchSize debe ser mayor que cero.' }
if ($ThrottleLimit -lt 1) { throw 'ThrottleLimit debe ser mayor que cero.' }
if (-not (Test-Path -LiteralPath $InputCsv -PathType Leaf))    { throw "No existe el archivo CSV: $InputCsv" }
if (-not (Test-Path -LiteralPath $ScraperPath -PathType Leaf)) { throw "No existe el script scraper: $ScraperPath" }

function Resolve-FullPath {
    param([string]$Path)
    # [IO.Path]::GetFullPath usa el directorio del proceso, no $PWD.
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

$InputCsv    = Resolve-FullPath $InputCsv
$ScraperPath = Resolve-FullPath $ScraperPath
$OutDir      = Resolve-FullPath $OutDir
$BatchRoot   = Resolve-FullPath $BatchRoot
$AuditDir    = Join-Path $OutDir 'auditoria'
$RunDir      = if ($ResumeRunDir) { Resolve-FullPath $ResumeRunDir }
               else { Join-Path $BatchRoot ('run_{0}' -f (Get-Date -Format 'yyyyMMdd_HHmmss')) }
[void][System.IO.Directory]::CreateDirectory($AuditDir)
[void][System.IO.Directory]::CreateDirectory($RunDir)
$ManifestPath = Join-Path $RunDir 'manifest_lotes.csv'

$manifest = @{}
if (Test-Path -LiteralPath $ManifestPath) {
    foreach ($row in (Import-Csv -LiteralPath $ManifestPath)) { $manifest[[int]$row.lote] = $row }
}

function Save-Manifest {
    param($Map, [string]$Path)
    $tmp = "$Path.tmp"
    $Map.Values | Sort-Object { [int]$_.lote } |
        Select-Object lote, registros, estado, hash, auditoria, resumen, fecha_utc |
        Export-Csv -LiteralPath $tmp -NoTypeInformation -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Invoke-ScraperBatch {
    param([string]$BatchPath, [int]$BatchNumber, [int]$Records)

    # El hash evita saltar un lote cuyo contenido cambio (CSV de entrada distinto).
    $hash = (Get-FileHash -LiteralPath $BatchPath -Algorithm SHA256).Hash
    if ($manifest.ContainsKey($BatchNumber) -and $manifest[$BatchNumber].estado -eq 'Done' -and $manifest[$BatchNumber].hash -eq $hash) {
        Write-Host "Lote $BatchNumber ya marcado Done en manifest; se omite." -ForegroundColor DarkGray
        return
    }

    $params = @{}
    foreach ($k in $ScraperParameters.Keys) { $params[$k] = $ScraperParameters[$k] }
    $params['CsvPath']       = $BatchPath
    $params['IdColumn']      = $IdColumn
    $params['IdPattern']     = $IdPattern
    $params['OutDir']        = $OutDir
    $params['ThrottleLimit'] = $ThrottleLimit
    $params['AuditPath']     = Join-Path $AuditDir ('auditoria_{0}_lote{1:D4}.csv' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), $BatchNumber)
    $params['PassThru']      = $true

    Write-Host "`nLote $BatchNumber | Registros: $Records" -ForegroundColor Cyan
    $result = & $ScraperPath @params | Select-Object -Last 1
    if (-not $result -or -not $result.AuditPath) { throw "El scraper no devolvio resultado para el lote $BatchNumber." }

    $c = $result.Counts
    $summary = ($c.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '
    Write-Host "Lote $BatchNumber resumen: $summary" -ForegroundColor Green

    $unresolved = [int]$c['Error'] + [int]$c['NoDeployStep']
    $status = if ($result.Abortado) { 'Expired' }
              elseif ($result.Total -ge $SuspectMinRecords -and $unresolved -eq $result.Total) { 'Suspect' }
              elseif ($result.Pendientes -gt 0 -or [int]$c['Error'] -gt 0) { 'Partial' }
              else { 'Done' }

    $manifest[$BatchNumber] = [pscustomobject]@{
        lote      = $BatchNumber
        registros = $Records
        estado    = $status
        hash      = $hash
        auditoria = Split-Path -Leaf $result.AuditPath
        resumen   = $summary
        fecha_utc = [DateTime]::UtcNow.ToString('s')
    }
    Save-Manifest $manifest $ManifestPath

    if ($status -eq 'Expired') {
        throw "La sesion BRPM expiro durante el lote $BatchNumber. Renueva la cookie y reanuda con -ResumeRunDir '$RunDir'."
    }
    if ($status -eq 'Suspect') {
        throw "Lote $BatchNumber sin ningun resultado util (todo Error/NoDeployStep). Revisa la auditoria antes de seguir; reanuda con -ResumeRunDir '$RunDir'."
    }
}

# Lectura en streaming y generacion/ejecucion por lotes
$headerReader = [System.IO.StreamReader]::new($InputCsv)
try { $headerLine = $headerReader.ReadLine() } finally { $headerReader.Dispose() }
if ([string]::IsNullOrWhiteSpace($headerLine)) { throw "El CSV esta vacio: $InputCsv" }

$delimiter = ','
foreach ($d in @(',', ';', "`t", '|')) { if ($headerLine.Contains($d)) { $delimiter = $d; break } }

$parser = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new($InputCsv)
$parser.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
$parser.SetDelimiters([string]$delimiter)
$parser.HasFieldsEnclosedInQuotes = $true
$parser.TrimWhiteSpace = $true

$headers = $parser.ReadFields()
$idIndex = -1
for ($i = 0; $i -lt $headers.Length; $i++) {
    if ($headers[$i].Trim().Trim([char]0xFEFF) -ieq $IdColumn) { $idIndex = $i; break }
}
if ($idIndex -lt 0) { $parser.Dispose(); throw "No se encontro la columna '$IdColumn'." }

$batchNumber = 0; $batchCount = 0; $writer = $null; $batchPath = $null
$idRx = [regex]$IdPattern
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
try {
    while (-not $parser.EndOfData) {
        try { $fields = $parser.ReadFields() }
        catch [Microsoft.VisualBasic.FileIO.MalformedLineException] {
            Write-Warning "Linea CSV mal formada, se omite: $($parser.ErrorLineNumber)"
            continue
        }
        if ($null -eq $fields -or $idIndex -ge $fields.Length) { continue }
        $m = $idRx.Match([string]$fields[$idIndex])
        if (-not $m.Success -or -not $seen.Add($m.Value)) { continue }
        $id = $m.Value

        if ($null -eq $writer) {
            $batchNumber++
            $batchPath = Join-Path $RunDir ('ids_{0:D4}.csv' -f $batchNumber)
            $writer = [System.IO.StreamWriter]::new($batchPath, $false, [System.Text.UTF8Encoding]::new($false))
            $writer.WriteLine($IdColumn)
        }
        $writer.WriteLine($id)
        $batchCount++

        if ($batchCount -ge $BatchSize) {
            $writer.Dispose(); $writer = $null
            Invoke-ScraperBatch -BatchPath $batchPath -BatchNumber $batchNumber -Records $batchCount
            $batchCount = 0
        }
    }
    if ($batchCount -gt 0) {
        $writer.Dispose(); $writer = $null
        Invoke-ScraperBatch -BatchPath $batchPath -BatchNumber $batchNumber -Records $batchCount
    }
}
finally {
    if ($writer) { $writer.Dispose() }
    $parser.Dispose()
}
