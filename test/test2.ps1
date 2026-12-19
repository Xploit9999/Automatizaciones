
$CsvPath = ".\ids.csv"
$OutputPath = ".\ids_unicos.csv"
$IdColumn = "request_id"

Add-Type -AssemblyName Microsoft.VisualBasic

# Detectar delimitador
$reader = [System.IO.StreamReader]::new($CsvPath)
$headerLine = $reader.ReadLine()
$reader.Dispose()

$delimiter = ','
foreach ($d in @(',', ';', "`t", '|')) {
    if ($headerLine.Contains($d)) {
        $delimiter = $d
        break
    }
}

# Leer CSV secuencialmente
$parser = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new($CsvPath)
$parser.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
$parser.SetDelimiters([string]$delimiter)
$parser.HasFieldsEnclosedInQuotes = $true
$parser.TrimWhiteSpace = $true

$headers = $parser.ReadFields()

$index = -1
for ($i = 0; $i -lt $headers.Length; $i++) {
    if ($headers[$i] -ieq $IdColumn) {
        $index = $i
        break
    }
}

if ($index -eq -1) {
    $parser.Dispose()
    throw "No se encontró la columna '$IdColumn'"
}

# Contadores y HashSet
$seen = [System.Collections.Generic.HashSet[string]]::new(
    [System.StringComparer]::Ordinal
)

$rows = 0
$valid = 0
$duplicates = 0
$invalid = 0

# Crear archivo de salida
$writer = [System.IO.StreamWriter]::new(
    $OutputPath,
    $false,
    [System.Text.UTF8Encoding]::new($false)
)

$writer.WriteLine($IdColumn)

try {
    while (-not $parser.EndOfData) {

        $fields = $parser.ReadFields()
        $rows++

        if ($index -ge $fields.Length -or $fields[$index] -notmatch '^\d{8}$') {
            $invalid++
            continue
        }

        $valid++
        $id = $fields[$index]

        # Exportar solamente IDs válidos y únicos
        if ($seen.Add($id)) {
            $writer.WriteLine($id)
        }
        else {
            $duplicates++
        }

        if ($rows % 100000 -eq 0) {
            Write-Host "Procesados: $rows registros"
        }
    }
}
finally {
    $parser.Dispose()
    $writer.Dispose()
}

# Resultado
[PSCustomObject]@{
    FilasCSV      = $rows
    IDsValidos    = $valid
    IDsUnicos     = $seen.Count
    IDsDuplicados = $duplicates
    IDsInvalidos  = $invalid
    ArchivoSalida = $OutputPath
} | Format-List

