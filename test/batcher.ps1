#requires -Version 5.1
<#
.SYNOPSIS
    Divide un CSV de solicitudes BRPM en lotes y ejecuta Get-BrpmLogs.ps1 secuencialmente.

.DESCRIPTION
    Lee el CSV de entrada en streaming, crea archivos CSV por lote y ejecuta el scraper
    para cada lote. Los resultados se guardan en una carpeta comun OutDir, que el scraper
    organiza en las subcarpetas solicitudes y auditoria.

    La reanudacion se apoya en la idempotencia de Get-BrpmLogs.ps1: los TXT existentes
    y no vacios en OutDir\solicitudes se omiten en ejecuciones posteriores.
#>

[CmdletBinding()]
param(
    [string]$InputCsv = '.\ids_unicos.csv',
    [string]$ScraperPath = '.\Get-BrpmLogs.ps1',
    [string]$IdColumn = 'request_id',
    [int]$BatchSize = 10000,
    [int]$ThrottleLimit = 6,
    [string]$OutDir = (Join-Path (Join-Path $HOME 'Documents') 'archivos_rlm'),
    [string]$BatchRoot = '.\brpm_batches',
    [hashtable]$ScraperParameters = @{}
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName Microsoft.VisualBasic

# -----------------------------------------------------------------------------
# Validaciones y rutas
# -----------------------------------------------------------------------------

if ($BatchSize -lt 1) {
    throw 'BatchSize debe ser mayor que cero.'
}
if ($ThrottleLimit -lt 1) {
    throw 'ThrottleLimit debe ser mayor que cero.'
}
if (-not (Test-Path -LiteralPath $InputCsv -PathType Leaf)) {
    throw "No existe el archivo CSV: $InputCsv"
}
if (-not (Test-Path -LiteralPath $ScraperPath -PathType Leaf)) {
    throw "No existe el script scraper: $ScraperPath"
}

$InputCsv = (Resolve-Path -LiteralPath $InputCsv).Path
$ScraperPath = (Resolve-Path -LiteralPath $ScraperPath).Path
$OutDir = [System.IO.Path]::GetFullPath($OutDir)
$BatchRoot = [System.IO.Path]::GetFullPath($BatchRoot)

$RequestsDir = Join-Path $OutDir 'solicitudes'
$AuditDir = Join-Path $OutDir 'auditoria'

[void][System.IO.Directory]::CreateDirectory($OutDir)
[void][System.IO.Directory]::CreateDirectory($RequestsDir)
[void][System.IO.Directory]::CreateDirectory($AuditDir)
[void][System.IO.Directory]::CreateDirectory($BatchRoot)

$RunDir = Join-Path $BatchRoot ('run_{0}' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
[void][System.IO.Directory]::CreateDirectory($RunDir)

# -----------------------------------------------------------------------------
# Detectar delimitador y localizar columna de IDs
# -----------------------------------------------------------------------------

$headerReader = [System.IO.StreamReader]::new($InputCsv)
try {
    $headerLine = $headerReader.ReadLine()
}
finally {
    $headerReader.Dispose()
}

if ([string]::IsNullOrWhiteSpace($headerLine)) {
    throw "El CSV esta vacio: $InputCsv"
}

$delimiter = ','
foreach ($candidate in @(',', ';', "`t", '|')) {
    if ($headerLine.Contains($candidate)) {
        $delimiter = $candidate
        break
    }
}

$parser = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new($InputCsv)
$parser.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
$parser.SetDelimiters([string]$delimiter)
$parser.HasFieldsEnclosedInQuotes = $true
$parser.TrimWhiteSpace = $true

$headers = $parser.ReadFields()
$idIndex = -1

for ($i = 0; $i -lt $headers.Length; $i++) {
    $headerName = $headers[$i].Trim().Trim([char]0xFEFF)
    if ($headerName -ieq $IdColumn) {
        $idIndex = $i
        break
    }
}

if ($idIndex -lt 0) {
    $parser.Dispose()
    throw "No se encontro la columna '$IdColumn' en el CSV."
}

# -----------------------------------------------------------------------------
# Ejecutar un lote
# -----------------------------------------------------------------------------

function Invoke-ScraperBatch {
    param(
        [string]$BatchPath,
        [int]$BatchNumber,
        [int]$Records
    )

    $params = @{}
    foreach ($key in $ScraperParameters.Keys) {
        $params[$key] = $ScraperParameters[$key]
    }

    # Estos valores siempre los controla el wrapper.
    $params['CsvPath'] = $BatchPath
    $params['IdColumn'] = $IdColumn
    $params['OutDir'] = $OutDir
    $params['ThrottleLimit'] = $ThrottleLimit

    # Identificar la auditoria que se cree/actualice durante este lote.
    $started = Get-Date

    Write-Host ''
    Write-Host ('=' * 68) -ForegroundColor DarkGray
    Write-Host ("Lote {0} | Registros: {1}" -f $BatchNumber, $Records) -ForegroundColor Cyan
    Write-Host "Entrada: $BatchPath"
    Write-Host "Solicitudes: $RequestsDir"
    Write-Host "Auditoria: $AuditDir"
    Write-Host ('=' * 68) -ForegroundColor DarkGray

    & $ScraperPath @params

    $auditFile = Get-ChildItem -LiteralPath $AuditDir -Filter 'auditoria_*.csv' -File |
        Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-1) } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if (-not $auditFile) {
        throw "No se encontro una auditoria nueva para el lote $BatchNumber. Se detiene el wrapper para evitar continuar sin verificar el resultado."
    }

    $sessionExpired = Select-String -LiteralPath $auditFile.FullName `
        -SimpleMatch 'SesionExpirada' -Quiet

    if ($sessionExpired) {
        throw "La sesion BRPM expiro durante el lote $BatchNumber. Renueva la sesion y vuelve a ejecutar el wrapper. Los TXT ya descargados se conservaran por idempotencia."
    }

    Write-Host "Lote $BatchNumber finalizado. Auditoria: $($auditFile.Name)" -ForegroundColor Green
}

# -----------------------------------------------------------------------------
# Crear lotes y ejecutarlos secuencialmente
# -----------------------------------------------------------------------------

$totalRows = 0
$validRows = 0
$invalidRows = 0
$processedRows = 0
$batchNumber = 0
$batchCount = 0
$writer = $null
$batchPath = $null
$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

try {
    Write-Host 'Iniciando procesamiento BRPM/RLM...' -ForegroundColor Green
    Write-Host "CSV: $InputCsv"
    Write-Host "Tamano del lote: $BatchSize"
    Write-Host "Concurrencia del scraper: $ThrottleLimit"
    Write-Host "Salida: $OutDir"
    Write-Host "Carpeta de lotes: $RunDir"
    Write-Host ''

    while (-not $parser.EndOfData) {
        $fields = $parser.ReadFields()
        $totalRows++

        if ($idIndex -ge $fields.Length) {
            $invalidRows++
            continue
        }

        $id = ([string]$fields[$idIndex]).Trim()
        if ($id -notmatch '^\d{8}$') {
            $invalidRows++
            continue
        }

        $validRows++

        if ($null -eq $writer) {
            $batchNumber++
            $batchPath = Join-Path $RunDir ('ids_{0:D4}.csv' -f $batchNumber)

            $writer = [System.IO.StreamWriter]::new(
                $batchPath,
                $false,
                [System.Text.UTF8Encoding]::new($false)
            )
            $writer.WriteLine($IdColumn)
        }

        # IDs de ocho digitos: se pueden escribir directamente como campo CSV.
        $writer.WriteLine($id)
        $batchCount++

        if ($batchCount -ge $BatchSize) {
            $writer.Dispose()
            $writer = $null

            Invoke-ScraperBatch `
                -BatchPath $batchPath `
                -BatchNumber $batchNumber `
                -Records $batchCount

            $processedRows += $batchCount
            $batchCount = 0
        }

        if ($totalRows % 50000 -eq 0) {
            Write-Host ("Leidos: {0} | IDs validos: {1} | Invalidos: {2}" -f $totalRows, $validRows, $invalidRows) -ForegroundColor DarkCyan
        }
    }

    # Ejecutar el ultimo lote, si quedan registros.
    if ($batchCount -gt 0) {
        $writer.Dispose()
        $writer = $null

        Invoke-ScraperBatch `
            -BatchPath $batchPath `
            -BatchNumber $batchNumber `
            -Records $batchCount

        $processedRows += $batchCount
        $batchCount = 0
    }
}
finally {
    if ($writer) {
        $writer.Dispose()
    }
    $parser.Dispose()
    $stopwatch.Stop()
}

# -----------------------------------------------------------------------------
# Resumen
# -----------------------------------------------------------------------------

Write-Host ''
Write-Host ('=' * 68) -ForegroundColor Green
Write-Host 'PROCESAMIENTO COMPLETADO' -ForegroundColor Green
Write-Host ('=' * 68) -ForegroundColor Green

[PSCustomObject]@{
    FilasLeidas        = $totalRows
    IDsValidos         = $validRows
    IDsInvalidos       = $invalidRows
    LotesEjecutados    = $batchNumber
    RegistrosEnLotes   = $processedRows
    TamanoLote         = $BatchSize
    Concurrencia       = $ThrottleLimit
    Tiempo             = $stopwatch.Elapsed.ToString('hh\:mm\:ss')
    CarpetaLotes       = $RunDir
    CarpetaSolicitudes = $RequestsDir
    CarpetaAuditorias  = $AuditDir
} | Format-List

