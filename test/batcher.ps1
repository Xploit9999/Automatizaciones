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
    [hashtable]$ScraperParameters = @{}
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName Microsoft.VisualBasic

if ($BatchSize -lt 1)     { throw 'BatchSize debe ser mayor que cero.' }
if ($ThrottleLimit -lt 1) { throw 'ThrottleLimit debe ser mayor que cero.' }
if (-not (Test-Path -LiteralPath $InputCsv -PathType Leaf))    { throw "No existe el archivo CSV: $InputCsv" }
if (-not (Test-Path -LiteralPath $ScraperPath -PathType Leaf)) { throw "No existe el script scraper: $ScraperPath" }

$InputCsv    = (Resolve-Path -LiteralPath $InputCsv).Path
$ScraperPath = (Resolve-Path -LiteralPath $ScraperPath).Path
$OutDir      = [System.IO.Path]::GetFullPath($OutDir)
$BatchRoot   = [System.IO.Path]::GetFullPath($BatchRoot)

$RequestsDir = Join-Path $OutDir 'solicitudes'
$AuditDir    = Join-Path $OutDir 'auditoria'
[void][System.IO.Directory]::CreateDirectory($RequestsDir)
[void][System.IO.Directory]::CreateDirectory($AuditDir)
[void][System.IO.Directory]::CreateDirectory($BatchRoot)

$RunDir = if ($ResumeRunDir) { [System.IO.Path]::GetFullPath($ResumeRunDir) }
          else { Join-Path $BatchRoot ('run_{0}' -f (Get-Date -Format 'yyyyMMdd_HHmmss')) }
[void][System.IO.Directory]::CreateDirectory($RunDir)
$ManifestPath = Join-Path $RunDir 'manifest_lotes.csv'

function Get-AuditCounts {
    param([string]$AuditPath)
    $map = @{}
    if (-not $AuditPath -or -not (Test-Path -LiteralPath $AuditPath)) { return $map }
    $sr = [System.IO.StreamReader]::new($AuditPath)
    try {
        $null = $sr.ReadLine()
        while ($null -ne ($line = $sr.ReadLine())) {
            $cols = $line -split ','
            if ($cols.Count -ge 2) {
                $k = $cols[1].Trim('"')
                $map[$k] = ([int]$map[$k]) + 1
            }
        }
    } finally { $sr.Dispose() }
    return $map
}

function Test-BatchAlreadyDownloaded {
    param([string]$BatchPath, [string]$RequestsDir)
    $lines = Get-Content -LiteralPath $BatchPath | Select-Object -Skip 1
    if ($lines.Count -eq 0) { return $false }
    foreach ($id in $lines) {
        $id = $id.Trim()
        if (-not $id) { continue }
        $f = Join-Path $RequestsDir "solicitud_${id}_.txt"
        if (-not (Test-Path -LiteralPath $f) -or ([System.IO.FileInfo]::new($f).Length -le 0)) {
            return $false
        }
    }
    return $true
}

$manifest = @{}
if (Test-Path -LiteralPath $ManifestPath) {
    foreach ($row in (Import-Csv -LiteralPath $ManifestPath)) {
        $manifest[[int]$row.lote] = $row
    }
}

function Save-Manifest {
    param($Map, [string]$Path)
    $rows = $Map.Values | Sort-Object { [int]$_.lote }
    $rows | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
}

function Invoke-ScraperBatch {
    param([string]$BatchPath, [int]$BatchNumber, [int]$Records)

    if ($manifest.ContainsKey($BatchNumber) -and $manifest[$BatchNumber].estado -eq 'Done') {
        Write-Host "Lote $BatchNumber ya marcado Done en manifest; se omite." -ForegroundColor DarkGray
        return
    }
    if (Test-BatchAlreadyDownloaded -BatchPath $BatchPath -RequestsDir $RequestsDir) {
        Write-Host "Lote $BatchNumber ya tiene todos sus TXT descargados; se marca Done." -ForegroundColor DarkGray
        $manifest[$BatchNumber] = [pscustomobject]@{
            lote = $BatchNumber; registros = $Records; estado = 'Done'
            auditoria = $manifest[$BatchNumber].auditoria; fecha_utc = [DateTime]::UtcNow.ToString('s')
        }
        Save-Manifest $manifest $ManifestPath
        return
    }

    $params = @{}
    foreach ($k in $ScraperParameters.Keys) { $params[$k] = $ScraperParameters[$k] }
    $params['CsvPath']       = $BatchPath
    $params['IdColumn']      = $IdColumn
    $params['OutDir']        = $OutDir
    $params['ThrottleLimit'] = $ThrottleLimit

    $started = Get-Date
    Write-Host "`nLote $BatchNumber | Registros: $Records" -ForegroundColor Cyan
    & $ScraperPath @params

    $auditFile = Get-ChildItem -LiteralPath $AuditDir -Filter 'auditoria_*.csv' -File |
        Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-2) } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1

    if (-not $auditFile) {
        throw "No se encontro auditoria nueva para el lote $BatchNumber."
    }

    $counts = Get-AuditCounts -AuditPath $auditFile.FullName
    $summary = ($counts.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '
    Write-Host "Lote $BatchNumber resumen: $summary" -ForegroundColor Green

    $expiredHits = Select-String -LiteralPath $auditFile.FullName -SimpleMatch 'SesionExpirada(quorum=' -Quiet
    $status = if ($expiredHits) { 'Expired' } else { 'Done' }

    $manifest[$BatchNumber] = [pscustomobject]@{
        lote      = $BatchNumber
        registros = $Records
        estado    = $status
        auditoria = $auditFile.Name
        resumen   = $summary
        fecha_utc = [DateTime]::UtcNow.ToString('s')
    }
    Save-Manifest $manifest $ManifestPath

    if ($status -eq 'Expired') {
        throw "La sesion BRPM expiro durante el lote $BatchNumber. Renueva la cookie y reanuda con -ResumeRunDir '$RunDir'."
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
try {
    while (-not $parser.EndOfData) {
        $fields = $parser.ReadFields()
        if ($idIndex -ge $fields.Length) { continue }
        $id = ([string]$fields[$idIndex]).Trim()
        if ($id -notmatch '^\d{8}$') { continue }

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
