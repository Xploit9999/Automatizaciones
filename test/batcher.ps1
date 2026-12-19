[CmdletBinding()]
param(
    [string]$InputCsv = ".\ids_unicos.csv",
    [string]$ScraperPath = ".\Get-BrpmLogs.ps1",
    [string]$IdColumn = "request_id",

    [int]$BatchSize = 10000,
    [int]$ThrottleLimit = 6,

    [string]$OutDir = (Join-Path $HOME "Documents\archivos_rlm"),
    [string]$BatchRoot = ".\brpm_batches",

    # Parametros adicionales para Get-BrpmLogs.ps1
    [hashtable]$ScraperParameters = @{}
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName Microsoft.VisualBasic

# ------------------------------------------------------------
# Preparacion
# ------------------------------------------------------------

$InputCsv = (Resolve-Path -LiteralPath $InputCsv).Path
$ScraperPath = (Resolve-Path -LiteralPath $ScraperPath).Path

$OutDir = [System.IO.Path]::GetFullPath($OutDir)
$BatchRoot = [System.IO.Path]::GetFullPath($BatchRoot)

[System.IO.Directory]::CreateDirectory($OutDir) | Out-Null

$RunDir = Join-Path $BatchRoot (
    "run_{0}" -f (Get-Date -Format "yyyyMMdd_HHmmss")
)

[System.IO.Directory]::CreateDirectory($RunDir) | Out-Null

# ------------------------------------------------------------
# Detectar delimitador CSV
# ------------------------------------------------------------

$HeaderReader = [System.IO.StreamReader]::new($InputCsv)

try {
    $HeaderLine = $HeaderReader.ReadLine()
}
finally {
    $HeaderReader.Dispose()
}

if (!$HeaderLine) {
    throw "El archivo CSV esta vacio."
}

$Delimiter = ","

foreach ($d in @(",", ";", "`t", "|")) {
    if ($HeaderLine.Contains($d)) {
        $Delimiter = $d
        break
    }
}

# ------------------------------------------------------------
# Inicializar parser
# ------------------------------------------------------------

$Parser = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new($InputCsv)

$Parser.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
$Parser.SetDelimiters([string]$Delimiter)
$Parser.HasFieldsEnclosedInQuotes = $true
$Parser.TrimWhiteSpace = $true

$Headers = $Parser.ReadFields()

# Buscar columna request_id
$IdIndex = -1

for ($i = 0; $i -lt $Headers.Length; $i++) {

    $Column = $Headers[$i].Trim().Trim([char]0xFEFF)

    if ($Column -ieq $IdColumn) {
        $IdIndex = $i
        break
    }
}

if ($IdIndex -eq -1) {
    $Parser.Dispose()
    throw "No se encontro la columna '$IdColumn'."
}

# ------------------------------------------------------------
# Funcion para ejecutar cada lote
# ------------------------------------------------------------

function Invoke-ScraperBatch {

    param(
        [string]$BatchPath,
        [int]$BatchNumber,
        [int]$Records
    )

    $Params = @{}

    # Reutilizar parametros adicionales de autenticacion/configuracion
    foreach ($Key in $ScraperParameters.Keys) {
        $Params[$Key] = $ScraperParameters[$Key]
    }

    # Sobrescribir parametros propios del lote
    $Params["CsvPath"] = $BatchPath
    $Params["IdColumn"] = $IdColumn
    $Params["OutDir"] = $OutDir
    $Params["ThrottleLimit"] = $ThrottleLimit

    Write-Host ""
    Write-Host "========================================" -ForegroundColor DarkGray
    Write-Host "Lote: $BatchNumber | Registros: $Records" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor DarkGray

    $Started = Get-Date

    # Ejecutar scraper
    & $ScraperPath @Params

    if (-not $?) {
        throw "Error ejecutando el scraper en el lote $BatchNumber."
    }

    # Comprobar si el scraper detecto expiracion de sesion
    $Audit = Get-ChildItem -LiteralPath $OutDir -Filter "auditoria_*.csv" -File |
        Where-Object { $_.LastWriteTime -ge $Started.AddSeconds(-2) } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($Audit -and (Select-String -LiteralPath $Audit.FullName `
        -SimpleMatch "SesionExpirada" -Quiet)) {

        throw "Sesion expirada durante el lote $BatchNumber. Ejecucion detenida."
    }

    Write-Host "Lote $BatchNumber finalizado." -ForegroundColor Green
}

# ------------------------------------------------------------
# Contadores
# ------------------------------------------------------------

$TotalRows = 0
$ValidRows = 0
$InvalidRows = 0
$ProcessedRows = 0

$BatchNumber = 0
$BatchCount = 0

$Writer = $null
$BatchPath = $null

# ------------------------------------------------------------
# Procesamiento streaming
# ------------------------------------------------------------

try {

    Write-Host "Iniciando procesamiento RLM..." -ForegroundColor Green
    Write-Host "Archivo: $InputCsv"
    Write-Host "Tamano del lote: $BatchSize"
    Write-Host "Concurrencia: $ThrottleLimit"
    Write-Host "Salida: $OutDir"
    Write-Host ""

    while (-not $Parser.EndOfData) {

        $Fields = $Parser.ReadFields()
        $TotalRows++

        # Validar ID de 8 digitos
        if (
            $IdIndex -ge $Fields.Length -or
            $Fields[$IdIndex] -notmatch '^\d{8}$'
        ) {
            $InvalidRows++
            continue
        }

        $Id = $Fields[$IdIndex]
        $ValidRows++

        # Crear nuevo archivo de lote cuando sea necesario
        if ($null -eq $Writer) {

            $BatchNumber++

            $BatchPath = Join-Path $RunDir (
                "ids_{0:D4}.csv" -f $BatchNumber
            )

            $Writer = [System.IO.StreamWriter]::new(
                $BatchPath,
                $false,
                [System.Text.UTF8Encoding]::new($false)
            )

            $Writer.WriteLine($IdColumn)
        }

        $Writer.WriteLine($Id)
        $BatchCount++

        # Ejecutar al completar el lote
        if ($BatchCount -ge $BatchSize) {

            $Writer.Dispose()
            $Writer = $null

            Invoke-ScraperBatch `
                -BatchPath $BatchPath `
                -BatchNumber $BatchNumber `
                -Records $BatchCount

            $ProcessedRows += $BatchCount
            $BatchCount = 0
        }

        if ($TotalRows % 50000 -eq 0) {
            Write-Host "IDs leidos: $TotalRows | Validos: $ValidRows"
        }
    }

    # Ejecutar ultimo lote (si tiene registros pendientes)
    if ($BatchCount -gt 0) {

        $Writer.Dispose()
        $Writer = $null

        Invoke-ScraperBatch `
            -BatchPath $BatchPath `
            -BatchNumber $BatchNumber `
            -Records $BatchCount

        $ProcessedRows += $BatchCount
    }

}
finally {

    if ($Writer) {
        $Writer.Dispose()
    }

    $Parser.Dispose()
}

# ------------------------------------------------------------
# Resumen final
# ------------------------------------------------------------

Write-Host ""
Write-Host "========================================" -ForegroundColor Green
Write-Host "PROCESAMIENTO COMPLETADO" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Green

[PSCustomObject]@{
    FilasLeidas       = $TotalRows
    IDsValidos        = $ValidRows
    IDsInvalidos      = $InvalidRows
    LotesEjecutados   = $BatchNumber
    RegistrosEnLotes  = $ProcessedRows
    TamanoLote        = $BatchSize
    Concurrencia      = $ThrottleLimit
    CarpetaLotes      = $RunDir
    CarpetaResultados = $OutDir
} | Format-List

