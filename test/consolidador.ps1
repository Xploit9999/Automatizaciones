$AuditDir = Join-Path $HOME "Documents\archivos_rlm"

$OutputFile = Join-Path $AuditDir "auditoria_consolidada.csv"

Add-Type -AssemblyName Microsoft.VisualBasic

# Obtener todas las auditorias, excluyendo el archivo consolidado
$Files = @(
    Get-ChildItem -LiteralPath $AuditDir -Filter "auditoria_*.csv" -File |
    Where-Object { $_.FullName -ne $OutputFile } |
    Sort-Object Name
)

if ($Files.Count -eq 0) {
    throw "No se encontraron archivos de auditoria."
}

# Crear archivo consolidado
$Writer = [System.IO.StreamWriter]::new(
    $OutputFile,
    $false,
    [System.Text.UTF8Encoding]::new($false)
)

$Writer.WriteLine("request_id,estado,step_id,ruta_archivo,detalle,fecha_utc")

$Total = 0
$Counts = @{}

try {
    foreach ($File in $Files) {

        Write-Host "Procesando: $($File.Name)" -ForegroundColor Cyan

        $Parser = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new(
            $File.FullName
        )

        $Parser.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
        $Parser.SetDelimiters(",")
        $Parser.HasFieldsEnclosedInQuotes = $true
        $Parser.TrimWhiteSpace = $false

        try {
            # Omitir encabezado de cada archivo
            $null = $Parser.ReadFields()

            while (-not $Parser.EndOfData) {

                $Fields = $Parser.ReadFields()

                if ($Fields.Length -ne 6) {
                    throw "Formato inesperado en $($File.Name)"
                }

                # Escapar campos para conservar formato CSV
                $Line = ($Fields | ForEach-Object {
                    '"' + ([string]$_).Replace('"', '""') + '"'
                }) -join ','

                $Writer.WriteLine($Line)

                $Total++

                $Status = $Fields[1]

                if (-not $Counts.ContainsKey($Status)) {
                    $Counts[$Status] = 0
                }

                $Counts[$Status]++
            }
        }
        finally {
            $Parser.Dispose()
        }
    }
}
finally {
    $Writer.Dispose()
}

# Resumen
Write-Host "`nConsolidacion completada." -ForegroundColor Green

Write-Host "Archivos procesados: $($Files.Count)"
Write-Host "Registros consolidados: $Total"
Write-Host "Archivo: $OutputFile"

Write-Host "`nResumen por estado:"

$Counts.GetEnumerator() |
    Sort-Object Name |
    Format-Table Name, Value -AutoSize

