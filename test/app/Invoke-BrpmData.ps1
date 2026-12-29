#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Audit','Extract')]
    [string]$Task = 'Audit',
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$TaskId = '',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName Microsoft.VisualBasic

# -----------------------------------------------------------------------------
# Configuration and paths
# -----------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "No se encontro el archivo de configuracion: $ConfigPath"
}

$script:ConfigPath = [System.IO.Path]::GetFullPath($ConfigPath)
$script:ProjectDir = $PSScriptRoot
$script:Config = Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
$rootConfigured = [Environment]::ExpandEnvironmentVariables([string]$script:Config.RootDir)
$script:RootDir = [System.IO.Path]::GetFullPath($rootConfigured)
$script:RequestsDir = Join-Path $script:RootDir 'solicitudes'
$script:AuditDir = Join-Path $script:RootDir 'auditoria'
$script:AuditConsolidated = Join-Path $script:AuditDir 'auditoria_consolidada.csv'
$script:RequestConsolidated = Join-Path $script:AuditDir 'solicitudes_consolidada.csv'
$script:RequestJournal = Join-Path $script:AuditDir 'solicitudes_estado.csv'
$script:RequestCheckpoint = Join-Path $script:AuditDir 'solicitudes_checkpoint.json'
$script:SummaryPath = Join-Path $script:AuditDir 'resumen.json'
$script:AuditSummaryPath = Join-Path $script:AuditDir 'auditoria_resumen.json'
$script:JobStatePath = Join-Path $script:AuditDir 'job-state.json'

[void][System.IO.Directory]::CreateDirectory($script:RootDir)
[void][System.IO.Directory]::CreateDirectory($script:RequestsDir)
[void][System.IO.Directory]::CreateDirectory($script:AuditDir)

$script:CsvHeaders = @($script:Config.CsvHeaders)
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# -----------------------------------------------------------------------------
# General helpers
# -----------------------------------------------------------------------------

function ConvertTo-CsvLine {
    param([object[]]$Values)
    $cells = [System.Collections.Generic.List[string]]::new()
    foreach ($value in $Values) {
        $s = [string]$value
        if ($null -eq $s) { $s = '' }
        $s = [regex]::Replace($s, '[\r\n]+', ' ')
        $cells.Add('"' + $s.Replace('"', '""') + '"')
    }
    return ($cells -join ',')
}

function ConvertFrom-CsvLine {
    param([string]$Line)
    $fields = [System.Collections.Generic.List[string]]::new()
    $builder = [System.Text.StringBuilder]::new()
    $quoted = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $ch = $Line[$i]
        if ($ch -eq [char]34) {
            if ($quoted -and ($i + 1) -lt $Line.Length -and $Line[$i + 1] -eq [char]34) {
                [void]$builder.Append([char]34)
                $i++
            }
            else {
                $quoted = -not $quoted
            }
        }
        elseif ($ch -eq [char]44 -and -not $quoted) {
            $fields.Add($builder.ToString())
            [void]$builder.Clear()
        }
        else {
            [void]$builder.Append($ch)
        }
    }
    $fields.Add($builder.ToString())
    return ,$fields.ToArray()
}

function Write-JsonFile {
    param([string]$Path, [object]$Value)
    $json = ConvertTo-Json -InputObject $Value -Depth 10
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, $script:Utf8NoBom)
    if ([System.IO.File]::Exists($Path)) {
        [System.IO.File]::Delete($Path)
    }
    [System.IO.File]::Move($tmp, $Path)
}

function Read-JsonFile {
    param([string]$Path, [object]$Default)
    if (-not [System.IO.File]::Exists($Path)) { return $Default }
    try {
        return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
    }
    catch {
        return $Default
    }
}

function Set-JobState {
    param(
        [string]$Status,
        [string]$TaskName,
        [int64]$Processed = 0,
        [int64]$Total = 0,
        [string]$Message = '',
        [string]$ErrorMessage = ''
    )
    $percent = 0
    if ($Total -gt 0) { $percent = [Math]::Min(100, [Math]::Round(($Processed / [double]$Total) * 100, 1)) }
    $started = (Get-Date).ToString('o')
    $old = Read-JsonFile -Path $script:JobStatePath -Default $null
    if ($old -and $old.id -eq $script:TaskId) { $started = [string]$old.started }
    $state = [ordered]@{
        id = $script:TaskId
        task = $TaskName
        status = $Status
        processed = $Processed
        total = $Total
        percent = $percent
        message = $Message
        error = $ErrorMessage
        processId = $PID
        started = $started
        updated = (Get-Date).ToString('o')
    }
    Write-JsonFile -Path $script:JobStatePath -Value $state
}

function Repair-AppendCsv {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return }
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
    try {
        if ($stream.Length -eq 0) { return }
        $stream.Position = $stream.Length - 1
        if ($stream.ReadByte() -eq 10) { return }
        $position = $stream.Length - 1
        while ($position -ge 0) {
            $stream.Position = $position
            if ($stream.ReadByte() -eq 10) {
                $stream.SetLength($position + 1)
                $stream.Flush()
                return
            }
            $position--
        }
        $stream.SetLength(0)
        $stream.Flush()
    }
    finally { $stream.Dispose() }
}

function Replace-File {
    param([string]$Source, [string]$Destination)
    $backup = "$Destination.previous"
    if (-not [System.IO.File]::Exists($Destination)) {
        [System.IO.File]::Move($Source, $Destination)
        return
    }
    if ([System.IO.File]::Exists($backup)) { [System.IO.File]::Delete($backup) }
    try {
        [System.IO.File]::Replace($Source, $Destination, $backup, $true)
        if ([System.IO.File]::Exists($backup)) { [System.IO.File]::Delete($backup) }
    }
    catch {
        # Fallback for filesystems that do not support File.Replace.
        if (-not [System.IO.File]::Exists($Destination) -and [System.IO.File]::Exists($backup)) {
            [System.IO.File]::Move($backup, $Destination)
        }
        if ([System.IO.File]::Exists($Destination)) { [System.IO.File]::Delete($Destination) }
        [System.IO.File]::Move($Source, $Destination)
        if ([System.IO.File]::Exists($backup)) { [System.IO.File]::Delete($backup) }
    }
}

function New-TextFieldParser {
    param([string]$Path, [string]$Delimiter = ',')
    $p = [Microsoft.VisualBasic.FileIO.TextFieldParser]::new($Path)
    $p.TextFieldType = [Microsoft.VisualBasic.FileIO.FieldType]::Delimited
    $p.SetDelimiters($Delimiter)
    $p.HasFieldsEnclosedInQuotes = $true
    $p.TrimWhiteSpace = $false
    return $p
}

function Get-ConfigDictionary {
    param([object]$Object)
    $dict = [System.Collections.Generic.Dictionary[string,string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($property in $Object.PSObject.Properties) {
        $dict[$property.Name] = [string]$property.Value
    }
    return ,$dict
}

# -----------------------------------------------------------------------------
# Audit consolidation: latest record by request_id, using a disk spool.
# Memory retains only request_id -> (timestamp, spool offset), not every row.
# -----------------------------------------------------------------------------

function Merge-AuditFiles {
    $files = @(
        Get-ChildItem -LiteralPath $script:AuditDir -Filter ([string]$script:Config.AuditFilePattern) -File |
        Where-Object { $_.Name -notmatch '^auditoria_consolidada(?:\.|$)' } |
        Sort-Object Name
    )

    $spoolPath = Join-Path $script:AuditDir 'audit_merge_spool.bin'
    $tempOutput = Join-Path $script:AuditDir 'auditoria_consolidada.tmp.csv'
    $index = [System.Collections.Generic.Dictionary[string,long[]]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $scanned = 0
    $fileNumber = 0

    if ([System.IO.File]::Exists($spoolPath)) { [System.IO.File]::Delete($spoolPath) }
    $spool = [System.IO.File]::Open($spoolPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $binaryWriter = [System.IO.BinaryWriter]::new($spool, [System.Text.Encoding]::UTF8, $true)

    try {
        foreach ($file in $files) {
            $fileNumber++
            Set-JobState -Status 'Running' -TaskName 'audit' -Processed $fileNumber -Total $files.Count -Message ("Leyendo " + $file.Name)
            $parser = New-TextFieldParser -Path $file.FullName
            try {
                if (-not $parser.EndOfData) { $null = $parser.ReadFields() }
                while (-not $parser.EndOfData) {
                    $fields = $parser.ReadFields()
                    if ($fields.Length -lt 6) { continue }
                    $id = [string]$fields[0]
                    if ([string]::IsNullOrWhiteSpace($id)) { continue }
                    $ticks = $file.LastWriteTimeUtc.Ticks
                    try { $ticks = ([DateTimeOffset]::Parse($fields[5], [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime.Ticks } catch { }
                    if ($index.ContainsKey($id) -and $ticks -lt $index[$id][0]) { continue }

                    $line = ConvertTo-CsvLine -Values $fields
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes($line)
                    $offset = $spool.Position
                    $binaryWriter.Write([int]$bytes.Length)
                    $binaryWriter.Write($bytes)
                    $index[$id] = [long[]]@($ticks, $offset)
                    $scanned++
                    if (($scanned % 5000) -eq 0) {
                        Set-JobState -Status 'Running' -TaskName 'audit' -Processed $scanned -Total 0 -Message ("Registros de auditoria leidos: " + $scanned)
                    }
                }
            }
            finally { $parser.Dispose() }
        }

        $binaryWriter.Flush()
        $spool.Position = 0
        $binaryReader = [System.IO.BinaryReader]::new($spool, [System.Text.Encoding]::UTF8, $true)
        $writer = [System.IO.StreamWriter]::new($tempOutput, $false, $script:Utf8NoBom)
        try {
            $writer.WriteLine('request_id,estado,step_id,ruta_archivo,detalle,fecha_utc')
            $written = 0
            foreach ($entry in $index.GetEnumerator()) {
                $spool.Position = $entry.Value[1]
                $length = $binaryReader.ReadInt32()
                $recordBytes = $binaryReader.ReadBytes($length)
                $writer.WriteLine([System.Text.Encoding]::UTF8.GetString($recordBytes))
                $written++
                if (($written % 10000) -eq 0) {
                    Set-JobState -Status 'Running' -TaskName 'audit' -Processed $written -Total $index.Count -Message ("Consolidando auditorias: " + $written)
                }
            }
        }
        finally { $writer.Dispose(); $binaryReader.Dispose() }
    }
    finally {
        $binaryWriter.Dispose()
        $spool.Dispose()
        if ([System.IO.File]::Exists($spoolPath)) { [System.IO.File]::Delete($spoolPath) }
    }

    Replace-File -Source $tempOutput -Destination $script:AuditConsolidated

    # Build audit state counts for dashboard KPIs.
    $counts = @{}
    if ([System.IO.File]::Exists($script:AuditConsolidated)) {
        $parser = New-TextFieldParser -Path $script:AuditConsolidated
        try {
            if (-not $parser.EndOfData) { $null = $parser.ReadFields() }
            while (-not $parser.EndOfData) {
                $fields = $parser.ReadFields()
                if ($fields.Length -lt 2) { continue }
                $state = [string]$fields[1]
                if (-not $counts.ContainsKey($state)) { $counts[$state] = 0 }
                $counts[$state]++
            }
        }
        finally { $parser.Dispose() }
    }
    Write-JsonFile -Path $script:AuditSummaryPath -Value ([ordered]@{ total = $index.Count; byState = $counts; updated = (Get-Date).ToString('o') })
    return $index.Count
}

# -----------------------------------------------------------------------------
# Request extraction helper compiled once; each file is streamed line-by-line.
# -----------------------------------------------------------------------------

$extractorSource = @'
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace BrpmLocalApp {
    public sealed class ExtractResult {
        public string SourceId;
        public string LastWriteUtc;
        public string[] Fields;
        public string Error;
    }

    public static class ExtractorLogFormatsV5 {
        private static string CleanValue(string value) {
            if (value == null) return String.Empty;
            value = value.Replace("\\r", " ").Replace("\\n", " ").Replace("\\t", " ");
            value = value.Replace("\\\"", "\"").Replace("\\\\", "\\");
            value = Regex.Replace(value, @"\s+", " ").Trim();

            if (value.Length >= 2 &&
                ((value[0] == '"' && value[value.Length - 1] == '"') ||
                 (value[0] == '\'' && value[value.Length - 1] == '\''))) {
                value = value.Substring(1, value.Length - 2).Trim();
            }

            if (String.Equals(value, "null", StringComparison.OrdinalIgnoreCase)) return String.Empty;
            return value;
        }

        private static bool IsActiveStack(string stackText, string stackName) {
            if (String.IsNullOrEmpty(stackText)) return false;
            string pattern = @"(?i)(?<![A-Za-z0-9_])" + Regex.Escape(stackName) + @"(?![A-Za-z0-9_])";
            return Regex.IsMatch(stackText, pattern);
        }

        private static bool TryGetSetting(IDictionary map, string key, out string value) {
            value = String.Empty;
            if (map == null || String.IsNullOrEmpty(key)) return false;
            foreach (DictionaryEntry entry in map) {
                if (String.Equals(Convert.ToString(entry.Key, CultureInfo.InvariantCulture), key, StringComparison.OrdinalIgnoreCase)) {
                    value = entry.Value == null ? String.Empty : Convert.ToString(entry.Value, CultureInfo.InvariantCulture);
                    return true;
                }
            }
            return false;
        }

        private static bool TryGetStackRoute(IDictionary routes, string stack, out IDictionary route) {
            route = null;
            if (routes == null) return false;
            foreach (DictionaryEntry entry in routes) {
                if (String.Equals(Convert.ToString(entry.Key, CultureInfo.InvariantCulture), stack, StringComparison.OrdinalIgnoreCase)) {
                    route = entry.Value as IDictionary;
                    return route != null;
                }
            }
            return false;
        }

        private static string NormalizeServerName(string value) {
            if (String.IsNullOrWhiteSpace(value)) return String.Empty;
            StringBuilder builder = new StringBuilder(value.Length);
            foreach (char ch in value) {
                if (!Char.IsWhiteSpace(ch)) builder.Append(Char.ToUpperInvariant(ch));
            }
            return builder.ToString();
        }

        private static string FindServerGroup(
            Dictionary<string, string> values,
            string serverName,
            Regex serverNameRegex,
            Regex serverDnsRegex) {

            string expected = NormalizeServerName(serverName);
            if (expected.Length == 0) return null;

            foreach (KeyValuePair<string, string> item in values) {
                Match match = serverNameRegex.Match(item.Key);
                if (match.Success && NormalizeServerName(item.Value) == expected) {
                    return match.Groups["group"].Value;
                }
            }

            foreach (KeyValuePair<string, string> item in values) {
                Match match = serverDnsRegex.Match(item.Key);
                if (match.Success && NormalizeServerName(item.Value) == expected) {
                    return match.Groups["group"].Value;
                }
            }
            return null;
        }

        private static void SplitServerList(string text, List<string> servers) {
            string[] parts = (text ?? String.Empty).Split(new char[] { ',' }, StringSplitOptions.RemoveEmptyEntries);
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string part in parts) {
                string value = CleanValue(part);
                if (value.Length > 0 && seen.Add(value)) servers.Add(value);
            }
        }

        private static string GetUnifiedServerOs(
            List<string> servers,
            Dictionary<string, string> values,
            Regex serverNameRegex,
            Regex serverDnsRegex,
            string serverOsVariablePattern) {

            if (servers == null || servers.Count == 0) return "-";
            List<string> operatingSystems = new List<string>();
            HashSet<string> seenOs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int missing = 0;

            foreach (string server in servers) {
                string group = FindServerGroup(values, server, serverNameRegex, serverDnsRegex);
                if (String.IsNullOrEmpty(group)) {
                    missing++;
                    continue;
                }

                string osKey = serverOsVariablePattern.Replace("{group}", group);
                string osValue;
                if (!values.TryGetValue(osKey, out osValue) || String.IsNullOrWhiteSpace(osValue)) {
                    missing++;
                    continue;
                }

                osValue = CleanValue(osValue);
                if (osValue.Length > 0 && seenOs.Add(osValue)) operatingSystems.Add(osValue);
                else if (osValue.Length == 0) missing++;
            }

            if (operatingSystems.Count == 0) return "-";
            string result = operatingSystems.Count == 1
                ? operatingSystems[0]
                : "Mixto: " + String.Join("/", operatingSystems.ToArray());
            if (missing > 0) result += " (" + missing.ToString(CultureInfo.InvariantCulture) + " sin dato)";
            return result;
        }

        private static void SetFieldFromVariable(
            string[] fields,
            Dictionary<string, int> headerIndex,
            string header,
            Dictionary<string, string> values,
            string variableName) {

            int target;
            string value;
            if (headerIndex.TryGetValue(header, out target) &&
                !String.IsNullOrWhiteSpace(variableName) &&
                values.TryGetValue(variableName, out value) &&
                !String.IsNullOrWhiteSpace(value)) {
                fields[target] = CleanValue(value);
            }
        }

        private static void ApplyServerRoute(
            string[] fields,
            Dictionary<string, int> headerIndex,
            Dictionary<string, string> values,
            IDictionary route,
            string serversListVariable,
            Regex serverNameRegex,
            Regex serverDnsRegex,
            string serverOsVariablePattern) {

            string pivotServerVariable;
            string pivotOsVariable;
            string pivotOsMode;
            string destinationServerVariable;
            string destinationOsVariable;
            string destinationOsMode;
            string destinationOsServersVariable;

            TryGetSetting(route, "PivotServerVariable", out pivotServerVariable);
            TryGetSetting(route, "PivotOsVariable", out pivotOsVariable);
            TryGetSetting(route, "PivotOsMode", out pivotOsMode);
            TryGetSetting(route, "DestinationServerVariable", out destinationServerVariable);
            TryGetSetting(route, "DestinationOsVariable", out destinationOsVariable);
            TryGetSetting(route, "DestinationOsMode", out destinationOsMode);
            TryGetSetting(route, "DestinationOsServersVariable", out destinationOsServersVariable);

            // -----------------------------------------------------------------
            // Pivot: the same source variable (normally `servers`) supplies both
            // the pivot host list and, when requested, the pivot OS aggregation.
            // -----------------------------------------------------------------
            List<string> pivotServers = new List<string>();
            string pivotServerText;
            if (!String.IsNullOrWhiteSpace(pivotServerVariable) &&
                values.TryGetValue(pivotServerVariable, out pivotServerText) &&
                !String.IsNullOrWhiteSpace(pivotServerText)) {

                SplitServerList(pivotServerText, pivotServers);
                int pivotServerIndex;
                if (headerIndex.TryGetValue("Servidor_Pivote", out pivotServerIndex)) {
                    fields[pivotServerIndex] = pivotServers.Count > 0
                        ? String.Join(", ", pivotServers.ToArray())
                        : CleanValue(pivotServerText);
                }
            }

            // An explicitly configured OS variable has precedence when it is
            // present in the log. If absent, FromServers remains a valid fallback.
            bool pivotOsWasSet = false;
            if (!String.IsNullOrWhiteSpace(pivotOsVariable)) {
                int explicitPivotOsIndex;
                string explicitPivotOsValue;
                if (headerIndex.TryGetValue("OS_Pivote", out explicitPivotOsIndex) &&
                    values.TryGetValue(pivotOsVariable, out explicitPivotOsValue) &&
                    !String.IsNullOrWhiteSpace(explicitPivotOsValue)) {
                    fields[explicitPivotOsIndex] = CleanValue(explicitPivotOsValue);
                    pivotOsWasSet = true;
                }
            }

            // PivotOsMode=FromServers derives OS_Pivote from the same pivot
            // host list used by PivotServerVariable (normally `servers`).
            if (!pivotOsWasSet &&
                String.Equals(pivotOsMode, "FromServers", StringComparison.OrdinalIgnoreCase)) {
                string pivotOsSourceVariable = !String.IsNullOrWhiteSpace(pivotServerVariable)
                    ? pivotServerVariable
                    : serversListVariable;
                string pivotOsSourceText;
                int pivotOsIndex;
                if (headerIndex.TryGetValue("OS_Pivote", out pivotOsIndex) &&
                    !String.IsNullOrWhiteSpace(pivotOsSourceVariable) &&
                    values.TryGetValue(pivotOsSourceVariable, out pivotOsSourceText) &&
                    !String.IsNullOrWhiteSpace(pivotOsSourceText)) {

                    List<string> serversForPivotOs = new List<string>();
                    if (String.Equals(pivotOsSourceVariable, pivotServerVariable, StringComparison.OrdinalIgnoreCase) &&
                        pivotServers.Count > 0) {
                        serversForPivotOs = pivotServers;
                    }
                    else {
                        SplitServerList(pivotOsSourceText, serversForPivotOs);
                    }

                    fields[pivotOsIndex] = GetUnifiedServerOs(
                        serversForPivotOs, values, serverNameRegex, serverDnsRegex, serverOsVariablePattern);
                }
            }

            // -----------------------------------------------------------------
            // Destination real: when configured, this route overrides a
            // StackVariableMap value. Leave it unset to preserve stack-specific
            // destinations such as OPENSHIFT_URL or ORACLE_SID.
            // -----------------------------------------------------------------
            int destinationIndex;
            if (!String.IsNullOrWhiteSpace(destinationServerVariable) &&
                headerIndex.TryGetValue("Destino_Real", out destinationIndex)) {

                string destinationValue;
                if (values.TryGetValue(destinationServerVariable, out destinationValue) &&
                    !String.IsNullOrWhiteSpace(destinationValue)) {
                    if (String.Equals(destinationServerVariable, serversListVariable, StringComparison.OrdinalIgnoreCase)) {
                        List<string> destinationServers = new List<string>();
                        SplitServerList(destinationValue, destinationServers);
                        fields[destinationIndex] = destinationServers.Count > 0
                            ? String.Join(", ", destinationServers.ToArray())
                            : "-";
                    }
                    else {
                        fields[destinationIndex] = CleanValue(destinationValue);
                    }
                }
            }

            // -----------------------------------------------------------------
            // Destination OS is independent from Pivot OS. A direct variable
            // takes precedence; otherwise DestinationOsMode=FromServers derives
            // Destino_OS from DestinationOsServersVariable, then from the
            // configured destination server variable, and finally `servers`.
            // -----------------------------------------------------------------
            int destinationOsIndex;
            if (!headerIndex.TryGetValue("Destino_OS", out destinationOsIndex)) return;

            bool destinationOsWasSet = false;
            if (!String.IsNullOrWhiteSpace(destinationOsVariable)) {
                string osValue;
                if (values.TryGetValue(destinationOsVariable, out osValue) && !String.IsNullOrWhiteSpace(osValue)) {
                    fields[destinationOsIndex] = CleanValue(osValue);
                    destinationOsWasSet = true;
                }
            }

            if (!destinationOsWasSet &&
                String.Equals(destinationOsMode, "FromServers", StringComparison.OrdinalIgnoreCase)) {

                string destinationOsSourceVariable = destinationOsServersVariable;
                if (String.IsNullOrWhiteSpace(destinationOsSourceVariable)) {
                    destinationOsSourceVariable = !String.IsNullOrWhiteSpace(destinationServerVariable)
                        ? destinationServerVariable
                        : serversListVariable;
                }

                string serversText;
                if (values.TryGetValue(destinationOsSourceVariable, out serversText) &&
                    !String.IsNullOrWhiteSpace(serversText)) {
                    List<string> destinationServers = new List<string>();
                    SplitServerList(serversText, destinationServers);
                    fields[destinationOsIndex] = GetUnifiedServerOs(
                        destinationServers, values, serverNameRegex, serverDnsRegex, serverOsVariablePattern);
                }
            }
        }

        public static List<ExtractResult> ProcessBatch(
            string[] paths,
            Regex generalVariableRegex,
            Regex stackVariableRegex,
            string[] headers,
            Dictionary<string, string> generalMap,
            IDictionary stackMap,
            IDictionary stackServerMap,
            string serversListVariable,
            string serverNamePattern,
            string serverDnsPattern,
            string serverOsVariablePattern,
            string[] stackPrecedence,
            int maxDegree) {

            ConcurrentBag<ExtractResult> bag = new ConcurrentBag<ExtractResult>();
            ParallelOptions options = new ParallelOptions();
            options.MaxDegreeOfParallelism = Math.Max(1, maxDegree);

            RegexOptions serverOptions = RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled;
            Regex serverNameRegex = new Regex(serverNamePattern, serverOptions);
            Regex serverDnsRegex = new Regex(serverDnsPattern, serverOptions);

            Parallel.ForEach(paths, options, path => {
                ExtractResult result = new ExtractResult();
                try {
                    string name = Path.GetFileName(path);
                    Match fileMatch = Regex.Match(name, @"^solicitud_(\d{8})_\.txt$", RegexOptions.IgnoreCase);
                    if (!fileMatch.Success) throw new InvalidDataException("Nombre de archivo no reconocido: " + name);
                    result.SourceId = fileMatch.Groups[1].Value;
                    result.LastWriteUtc = File.GetLastWriteTimeUtc(path).ToString("o", CultureInfo.InvariantCulture);

                    Dictionary<string, string> values = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    using (StreamReader reader = new StreamReader(path, Encoding.UTF8, true)) {
                        string line;
                        while ((line = reader.ReadLine()) != null) {
                            Match generalMatch = generalVariableRegex.Match(line);
                            if (generalMatch.Success) {
                                string key = generalMatch.Groups["key"].Value;
                                string value = generalMatch.Groups["value"].Value;
                                values[key] = CleanValue(value);
                                continue;
                            }

                            Match stackMatch = stackVariableRegex.Match(line);
                            if (stackMatch.Success) {
                                string key = stackMatch.Groups["key"].Value;
                                string value = stackMatch.Groups["value"].Value;
                                values[key] = CleanValue(value);
                            }
                        }
                    }

                    string[] fields = new string[headers.Length];
                    for (int i = 0; i < fields.Length; i++) fields[i] = "-";
                    Dictionary<string, int> headerIndex = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
                    for (int i = 0; i < headers.Length; i++) headerIndex[headers[i]] = i;

                    foreach (KeyValuePair<string, string> mapping in generalMap) {
                        string value;
                        int target;
                        if (values.TryGetValue(mapping.Key, out value) && !String.IsNullOrWhiteSpace(value) &&
                            headerIndex.TryGetValue(mapping.Value, out target)) {
                            fields[target] = CleanValue(value);
                        }
                    }

                    string stackValue = String.Empty;
                    int stackIndex;
                    if (headerIndex.TryGetValue("Tech_Stack", out stackIndex)) stackValue = fields[stackIndex];

                    // Stack-specific variables (FID, OPENSHIFT_URL, ORACLEDB_SID, etc.) obey StackPrecedence.
                    // StackServerMap is applied afterward and can explicitly override Destino_Real / Destino_OS.
                    foreach (string stack in stackPrecedence) {
                        if (!stackMap.Contains(stack) || !IsActiveStack(stackValue, stack)) continue;
                        Dictionary<string, string> stackMappings = stackMap[stack] as Dictionary<string, string>;
                        if (stackMappings == null) continue;
                        foreach (KeyValuePair<string, string> mapping in stackMappings) {
                            string value;
                            int target;
                            if (values.TryGetValue(mapping.Key, out value) && !String.IsNullOrWhiteSpace(value) &&
                                headerIndex.TryGetValue(mapping.Value, out target) &&
                                (String.IsNullOrWhiteSpace(fields[target]) || fields[target] == "-")) {
                                fields[target] = CleanValue(value);
                            }
                        }
                    }

                    // Apply the first matching server route. Pivot mappings are optional per stack.
                    foreach (string stack in stackPrecedence) {
                        if (!IsActiveStack(stackValue, stack)) continue;
                        IDictionary route;
                        if (TryGetStackRoute(stackServerMap, stack, out route)) {
                            ApplyServerRoute(fields, headerIndex, values, route, serversListVariable,
                                serverNameRegex, serverDnsRegex, serverOsVariablePattern);
                            break;
                        }
                    }

                    // Empty, missing or null values are consistently represented as '-'.
                    for (int i = 0; i < fields.Length; i++) {
                        if (String.IsNullOrWhiteSpace(fields[i])) fields[i] = "-";
                    }
                    result.Fields = fields;
                }
                catch (Exception ex) {
                    result.Error = ex.Message;
                }
                bag.Add(result);
            });
            return bag.ToList();
        }
    }
}
'@

function Initialize-Extractor {
    if (-not ('BrpmLocalApp.ExtractorLogFormatsV5' -as [type])) {
        Add-Type -TypeDefinition $extractorSource -Language CSharp -ReferencedAssemblies @('System.dll','System.Core.dll')
    }
}

function New-VariableRegexes {
    $generalNames = @(
        $script:Config.GeneralVariableMap.PSObject.Properties | ForEach-Object { $_.Name }
    )

    # Also recognize any general-format variable referenced by StackServerMap.
    # This keeps custom pivot/destination variable names configurable in JSON.
    $routeVariableNames = @(
        foreach ($stackRoute in $script:Config.StackServerMap.PSObject.Properties) {
            foreach ($property in $stackRoute.Value.PSObject.Properties) {
                if ($property.Name -in @(
                    'PivotServerVariable', 'PivotOsVariable',
                    'DestinationServerVariable', 'DestinationOsVariable',
                    'DestinationOsServersVariable'
                )) {
                    $value = [string]$property.Value
                    if (-not [string]::IsNullOrWhiteSpace($value)) { $value }
                }
            }
        }
    )
    $generalNames = @($generalNames + $routeVariableNames)

    $stackNames = @(
        foreach ($stack in $script:Config.StackVariableMap.PSObject.Properties) {
            foreach ($property in $stack.Value.PSObject.Properties) {
                $property.Name
            }
        }
    )

    # Stack variables can appear in two BRPM/RPD formats:
    #   1) General-style: VARIABLE: VALUE (e.g. when deployment stops before starting)
    #   2) Stack log:     HH:mm:ss|INFO> VARIABLE => VALUE (when deployment starts)
    # Include StackVariableMap keys in the general-style matcher as well.
    $generalNames = @($generalNames + $stackNames)

    if ($generalNames.Count -eq 0) { throw 'GeneralVariableMap y StackVariableMap no contienen variables.' }
    if ($stackNames.Count -eq 0) { throw 'StackVariableMap no contiene variables.' }

    $generalAlternation = (@($generalNames | Select-Object -Unique | Sort-Object Length -Descending) |
        ForEach-Object { [regex]::Escape($_) }) -join '|'

    $stackAlternation = (@($stackNames | Select-Object -Unique | Sort-Object Length -Descending) |
        ForEach-Object { [regex]::Escape($_) }) -join '|'

    $options = [System.Text.RegularExpressions.RegexOptions]::Compiled -bor
               [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
               [System.Text.RegularExpressions.RegexOptions]::CultureInvariant

    # Do not stop at commas: values in deployment logs can contain commas, URLs,
    # paths, spaces or additional '=' characters.
    $serverConfig = $script:Config.ServerVariableConfig
    $serversListVariable = [string]$serverConfig.ServersListVariable
    if ([string]::IsNullOrWhiteSpace($serversListVariable)) { $serversListVariable = 'servers' }
    $generalKeyPattern = '(?:' + $generalAlternation + '|' + [regex]::Escape($serversListVariable) + '|server\d+_(?:name|dns|os_type_value))'
    $generalPattern = '^\s*(?<key>' + $generalKeyPattern + ')\s*:\s*(?<value>.*)$'

    # BRPM/RPD stack output format, e.g. 12:33:39|INFO> OPENSHIFT_URL => https://...
    $stackPattern = '^\s*\d{2}:\d{2}:\d{2}\s*\|\s*INFO\s*>\s*(?<key>' +
                    $stackAlternation + ')\s*=>\s*(?<value>.*)$'

    return @{
        General = [System.Text.RegularExpressions.Regex]::new($generalPattern, $options)
        Stack   = [System.Text.RegularExpressions.Regex]::new($stackPattern, $options)
    }
}

function Convert-ConfigMaps {
    $general = Get-ConfigDictionary $script:Config.GeneralVariableMap
    $stacks = @{}
    foreach ($stack in $script:Config.StackVariableMap.PSObject.Properties) {
        $stacks[$stack.Name] = Get-ConfigDictionary $stack.Value
    }

    $serverRoutes = @{}
    if ($script:Config.StackServerMap) {
        foreach ($stack in $script:Config.StackServerMap.PSObject.Properties) {
            $serverRoutes[$stack.Name] = Get-ConfigDictionary $stack.Value
        }
    }

    $serverConfig = $script:Config.ServerVariableConfig
    $serversListVariable = [string]$serverConfig.ServersListVariable
    if ([string]::IsNullOrWhiteSpace($serversListVariable)) { $serversListVariable = 'servers' }

    $serverNamePattern = [string]$serverConfig.ServerNamePattern
    if ([string]::IsNullOrWhiteSpace($serverNamePattern)) { $serverNamePattern = '^server(?<group>\d+)000_name$' }

    $serverDnsPattern = [string]$serverConfig.ServerDnsPattern
    if ([string]::IsNullOrWhiteSpace($serverDnsPattern)) { $serverDnsPattern = '^server(?<group>\d+)001_dns$' }

    $serverOsVariablePattern = [string]$serverConfig.ServerOsVariablePattern
    if ([string]::IsNullOrWhiteSpace($serverOsVariablePattern)) { $serverOsVariablePattern = 'server{group}004_os_type_value' }

    return @{
        General = $general
        Stacks = $stacks
        ServerRoutes = $serverRoutes
        ServersListVariable = $serversListVariable
        ServerNamePattern = $serverNamePattern
        ServerDnsPattern = $serverDnsPattern
        ServerOsVariablePattern = $serverOsVariablePattern
        Precedence = [string[]]$script:Config.StackPrecedence
    }
}

function Load-ProcessedIds {
    param([string]$JournalPath)
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not [System.IO.File]::Exists($JournalPath)) { return ,$set }
    Repair-AppendCsv -Path $JournalPath
    $parser = New-TextFieldParser -Path $JournalPath
    try {
        if (-not $parser.EndOfData) { $null = $parser.ReadFields() }
        while (-not $parser.EndOfData) {
            $fields = $parser.ReadFields()
            if ($fields.Length -gt 0 -and -not [string]::IsNullOrWhiteSpace($fields[0])) {
                [void]$set.Add([string]$fields[0])
            }
        }
    }
    finally { $parser.Dispose() }
    return ,$set
}

function Build-RequestConsolidated {
    param([string]$JournalPath)
    $temp = "$($script:RequestConsolidated).tmp"
    $writer = [System.IO.StreamWriter]::new($temp, $false, $script:Utf8NoBom)
    $writer.WriteLine((ConvertTo-CsvLine -Values $script:CsvHeaders))
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $byStack = @{}
    $byEnvironment = @{}
    $byEnvironmentType = @{}
    $total = 0

    try {
        if ([System.IO.File]::Exists($JournalPath)) {
            $parser = New-TextFieldParser -Path $JournalPath
            try {
                if (-not $parser.EndOfData) { $null = $parser.ReadFields() }
                while (-not $parser.EndOfData) {
                    $fields = $parser.ReadFields()
                    if ($fields.Length -lt ($script:CsvHeaders.Count + 2)) { continue }
                    $sourceId = [string]$fields[0]
                    if (-not $seen.Add($sourceId)) { continue }
                    $mapped = [System.Collections.Generic.List[string]]::new()
                    for ($i = 2; $i -lt ($script:CsvHeaders.Count + 2); $i++) { $mapped.Add([string]$fields[$i]) }
                    $writer.WriteLine((ConvertTo-CsvLine -Values $mapped.ToArray()))
                    $total++
                    $stack = $mapped[2]
                    $environment = $mapped[5]
                    $environmentType = $mapped[6]
                    if ([string]::IsNullOrWhiteSpace($stack)) { $stack = '(Sin dato)' }
                    if ([string]::IsNullOrWhiteSpace($environment)) { $environment = '(Sin dato)' }
                    if ([string]::IsNullOrWhiteSpace($environmentType)) { $environmentType = '(Sin dato)' }
                    if (-not $byStack.ContainsKey($stack)) { $byStack[$stack] = 0 }; $byStack[$stack]++
                    if (-not $byEnvironment.ContainsKey($environment)) { $byEnvironment[$environment] = 0 }; $byEnvironment[$environment]++
                    if (-not $byEnvironmentType.ContainsKey($environmentType)) { $byEnvironmentType[$environmentType] = 0 }; $byEnvironmentType[$environmentType]++
                }
            }
            finally { $parser.Dispose() }
        }
    }
    finally { $writer.Dispose() }
    Replace-File -Source $temp -Destination $script:RequestConsolidated

    $summary = [ordered]@{
        total = $total
        byTechStack = $byStack
        byEnvironment = $byEnvironment
        byEnvironmentType = $byEnvironmentType
        updated = (Get-Date).ToString('o')
    }
    Write-JsonFile -Path $script:SummaryPath -Value $summary
    $outputLength = ([System.IO.FileInfo]::new($script:RequestConsolidated)).Length
    Write-JsonFile -Path $script:RequestCheckpoint -Value ([ordered]@{ syncedRows = $total; outputLength = $outputLength; updated = (Get-Date).ToString('o') })
    return $summary
}

function Convert-JsonCountMap {
    param([object]$Object)
    $map = @{}
    if ($Object) {
        foreach ($property in $Object.PSObject.Properties) {
            $map[$property.Name] = [int64]$property.Value
        }
    }
    return $map
}

function Sync-RequestConsolidated {
    param([string]$JournalPath)

    $checkpoint = Read-JsonFile -Path $script:RequestCheckpoint -Default $null
    $canAppend = $checkpoint -and [System.IO.File]::Exists($script:RequestConsolidated)
    if ($canAppend) {
        $currentLength = ([System.IO.FileInfo]::new($script:RequestConsolidated)).Length
        $checkpointLength = [int64]$checkpoint.outputLength
        $syncedRows = [int64]$checkpoint.syncedRows
        if ($currentLength -lt $checkpointLength -or $syncedRows -lt 0) { $canAppend = $false }
    }
    if (-not $canAppend) {
        return (Build-RequestConsolidated -JournalPath $JournalPath)
    }

    # Roll back any output bytes written after the last durable checkpoint.
    if ($currentLength -gt $checkpointLength) {
        $truncate = [System.IO.File]::Open($script:RequestConsolidated, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
        try { $truncate.SetLength($checkpointLength); $truncate.Flush() }
        finally { $truncate.Dispose() }
    }

    $summaryObject = Read-JsonFile -Path $script:SummaryPath -Default $null
    if (-not $summaryObject) { return (Build-RequestConsolidated -JournalPath $JournalPath) }
    $summary = [ordered]@{
        total = [int64]$summaryObject.total
        byTechStack = (Convert-JsonCountMap $summaryObject.byTechStack)
        byEnvironment = (Convert-JsonCountMap $summaryObject.byEnvironment)
        byEnvironmentType = (Convert-JsonCountMap $summaryObject.byEnvironmentType)
        updated = (Get-Date).ToString('o')
    }

    $parser = New-TextFieldParser -Path $JournalPath
    $writer = $null
    $rowNumber = 0
    try {
        if (-not $parser.EndOfData) { $null = $parser.ReadFields() }
        while (-not $parser.EndOfData) {
            $fields = $parser.ReadFields()
            if ($fields.Length -lt ($script:CsvHeaders.Count + 2)) { continue }
            $rowNumber++
            if ($rowNumber -le $syncedRows) { continue }

            if ($null -eq $writer) {
                $writer = [System.IO.StreamWriter]::new($script:RequestConsolidated, $true, $script:Utf8NoBom)
            }
            $mapped = [System.Collections.Generic.List[string]]::new()
            for ($i = 2; $i -lt ($script:CsvHeaders.Count + 2); $i++) { $mapped.Add([string]$fields[$i]) }
            $writer.WriteLine((ConvertTo-CsvLine -Values $mapped.ToArray()))
            $summary.total++

            $stack = $mapped[2]; $environment = $mapped[5]; $environmentType = $mapped[6]
            if ([string]::IsNullOrWhiteSpace($stack)) { $stack = '(Sin dato)' }
            if ([string]::IsNullOrWhiteSpace($environment)) { $environment = '(Sin dato)' }
            if ([string]::IsNullOrWhiteSpace($environmentType)) { $environmentType = '(Sin dato)' }
            if (-not $summary.byTechStack.ContainsKey($stack)) { $summary.byTechStack[$stack] = 0 }; $summary.byTechStack[$stack]++
            if (-not $summary.byEnvironment.ContainsKey($environment)) { $summary.byEnvironment[$environment] = 0 }; $summary.byEnvironment[$environment]++
            if (-not $summary.byEnvironmentType.ContainsKey($environmentType)) { $summary.byEnvironmentType[$environmentType] = 0 }; $summary.byEnvironmentType[$environmentType]++
        }
    }
    finally {
        $parser.Dispose()
        if ($writer) { $writer.Flush(); $writer.Dispose() }
    }

    # If the journal was truncated/replaced behind the checkpoint, rebuild safely.
    if ($rowNumber -lt $syncedRows) {
        return (Build-RequestConsolidated -JournalPath $JournalPath)
    }

    $summary.updated = (Get-Date).ToString('o')
    Write-JsonFile -Path $script:SummaryPath -Value $summary
    $outputLength = ([System.IO.FileInfo]::new($script:RequestConsolidated)).Length
    Write-JsonFile -Path $script:RequestCheckpoint -Value ([ordered]@{ syncedRows = $rowNumber; outputLength = $outputLength; updated = (Get-Date).ToString('o') })
    return $summary
}

function Write-ExtractionErrors {
    param([object[]]$Errors)
    if ($Errors.Count -eq 0) { return }
    $path = Join-Path $script:AuditDir 'solicitudes_errores.csv'
    $exists = [System.IO.File]::Exists($path)
    $writer = [System.IO.StreamWriter]::new($path, $true, $script:Utf8NoBom)
    try {
        if (-not $exists) { $writer.WriteLine('source_request_id,error,fecha_utc') }
        foreach ($errorRecord in $Errors) {
            $writer.WriteLine((ConvertTo-CsvLine -Values @($errorRecord.SourceId, $errorRecord.Error, (Get-Date).ToUniversalTime().ToString('o'))))
        }
    }
    finally { $writer.Dispose() }
}

function Invoke-RequestExtraction {
    param([switch]$ForceReprocess)

    Initialize-Extractor
    $maps = Convert-ConfigMaps
    $regexes = New-VariableRegexes
    $batchSize = [Math]::Max(50, [int]$script:Config.ExtractionBatchSize)
    $degree = [Math]::Max(1, [int]$script:Config.MaxDegreeOfParallelism)

    $journalPath = $script:RequestJournal
    if ($ForceReprocess) {
        $journalPath = Join-Path $script:AuditDir 'solicitudes_estado.rebuild.csv'
        if ([System.IO.File]::Exists($journalPath)) { [System.IO.File]::Delete($journalPath) }
    }

    if (-not $ForceReprocess -and [System.IO.File]::Exists($journalPath)) {
        $existingParser = New-TextFieldParser -Path $journalPath
        try {
            $existingHeader = if (-not $existingParser.EndOfData) { @($existingParser.ReadFields()) } else { @() }
        }
        finally { $existingParser.Dispose() }

        $expectedHeader = @('source_request_id','source_last_write_utc') + $script:CsvHeaders
        if (($existingHeader -join [char]31) -ne ($expectedHeader -join [char]31)) {
            throw "El journal existente tiene un esquema anterior o diferente. Ejecute Run-Request-Reprocess.cmd para reconstruir solicitudes_estado.csv y solicitudes_consolidada.csv con los nuevos encabezados. No se modifico el consolidado existente."
        }
    }

    if (-not [System.IO.File]::Exists($journalPath)) {
        $header = @('source_request_id','source_last_write_utc') + $script:CsvHeaders
        [System.IO.File]::WriteAllText($journalPath, (ConvertTo-CsvLine -Values $header) + "`r`n", $script:Utf8NoBom)
    }

    if ($ForceReprocess) {
        $processed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    }
    else {
        $processed = Load-ProcessedIds -JournalPath $journalPath
    }


    $totalFiles = 0
    foreach ($path in [System.IO.Directory]::EnumerateFiles($script:RequestsDir, 'solicitud_*_.txt', [System.IO.SearchOption]::TopDirectoryOnly)) {
        if ([regex]::IsMatch([System.IO.Path]::GetFileName($path), '^solicitud_\d{8}_.txt$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { $totalFiles++ }
    }

    $paths = [System.Collections.Generic.List[string]]::new()
    $scanned = 0
    $newProcessed = 0
    $errors = 0
    $errorBatch = [System.Collections.Generic.List[object]]::new()

    foreach ($path in [System.IO.Directory]::EnumerateFiles($script:RequestsDir, 'solicitud_*_.txt', [System.IO.SearchOption]::TopDirectoryOnly)) {
        $scanned++
        $match = [regex]::Match([System.IO.Path]::GetFileName($path), '^solicitud_(\d{8})_\.txt$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $match.Success) { continue }
        $id = $match.Groups[1].Value
        if (-not $ForceReprocess -and $processed.Contains($id)) { continue }
        $paths.Add($path)

        if ($paths.Count -ge $batchSize) {
            $results = [BrpmLocalApp.ExtractorLogFormatsV5]::ProcessBatch(
                $paths.ToArray(), $regexes.General, $regexes.Stack, [string[]]$script:CsvHeaders,
                $maps.General, $maps.Stacks, $maps.ServerRoutes, $maps.ServersListVariable,
                $maps.ServerNamePattern, $maps.ServerDnsPattern, $maps.ServerOsVariablePattern,
                $maps.Precedence, $degree)
            $writer = [System.IO.StreamWriter]::new($journalPath, $true, $script:Utf8NoBom)
            try {
                foreach ($result in $results) {
                    if ($result.Error) {
                        $errors++
                        $errorBatch.Add($result)
                        continue
                    }
                    $row = @($result.SourceId, $result.LastWriteUtc) + @($result.Fields)
                    $writer.WriteLine((ConvertTo-CsvLine -Values $row))
                    [void]$processed.Add($result.SourceId)
                    $newProcessed++
                }
                $writer.Flush()
            }
            finally { $writer.Dispose() }
            Write-ExtractionErrors -Errors $errorBatch.ToArray()
            $errorBatch.Clear()
            $paths.Clear()
            Set-JobState -Status 'Running' -TaskName 'extract' -Processed $scanned -Total $totalFiles -Message ("Nuevos procesados: $newProcessed | Errores: $errors")
        }
    }

    if ($paths.Count -gt 0) {
        $results = [BrpmLocalApp.ExtractorLogFormatsV5]::ProcessBatch(
                $paths.ToArray(), $regexes.General, $regexes.Stack, [string[]]$script:CsvHeaders,
                $maps.General, $maps.Stacks, $maps.ServerRoutes, $maps.ServersListVariable,
                $maps.ServerNamePattern, $maps.ServerDnsPattern, $maps.ServerOsVariablePattern,
                $maps.Precedence, $degree)
        $writer = [System.IO.StreamWriter]::new($journalPath, $true, $script:Utf8NoBom)
        try {
            foreach ($result in $results) {
                if ($result.Error) {
                    $errors++
                    $errorBatch.Add($result)
                    continue
                }
                $row = @($result.SourceId, $result.LastWriteUtc) + @($result.Fields)
                $writer.WriteLine((ConvertTo-CsvLine -Values $row))
                [void]$processed.Add($result.SourceId)
                $newProcessed++
            }
            $writer.Flush()
        }
        finally { $writer.Dispose() }
    }
    Write-ExtractionErrors -Errors $errorBatch.ToArray()

    if ($ForceReprocess) {
        # Invalidate the old output checkpoint before replacing the journal.
        # If the process stops between these operations, the next run rebuilds the public CSV.
        if ([System.IO.File]::Exists($script:RequestCheckpoint)) { [System.IO.File]::Delete($script:RequestCheckpoint) }
        Replace-File -Source $journalPath -Destination $script:RequestJournal
        $summary = Build-RequestConsolidated -JournalPath $script:RequestJournal
    }
    else {
        $summary = Sync-RequestConsolidated -JournalPath $script:RequestJournal
    }
    return [ordered]@{ files = $totalFiles; scanned = $scanned; newlyProcessed = $newProcessed; errors = $errors; consolidated = $summary.total }
}

# -----------------------------------------------------------------------------
# Background task mode
# -----------------------------------------------------------------------------

function Invoke-BackgroundTask {
    param([string]$TaskName, [switch]$ForceReprocess)
    $script:TaskId = $TaskId
    if ([string]::IsNullOrWhiteSpace($script:TaskId)) { $script:TaskId = [guid]::NewGuid().ToString('N') }
    try {
        Set-JobState -Status 'Running' -TaskName $TaskName -Processed 0 -Total 0 -Message 'Iniciando tarea...'
        if ($TaskName -eq 'Audit') {
            $count = Merge-AuditFiles
            Set-JobState -Status 'Completed' -TaskName 'audit' -Processed $count -Total $count -Message ("Auditoria consolidada: $count solicitudes")
        }
        elseif ($TaskName -eq 'Extract') {
            $result = Invoke-RequestExtraction -ForceReprocess:$ForceReprocess
            Set-JobState -Status 'Completed' -TaskName 'extract' -Processed $result.scanned -Total $result.files -Message ("Extraccion finalizada. Nuevos: $($result.newlyProcessed), errores: $($result.errors), total consolidado: $($result.consolidated)")
        }
    }
    catch {
        if ($TaskName -eq 'Extract' -and [System.IO.File]::Exists($script:RequestJournal)) {
            try { $null = Sync-RequestConsolidated -JournalPath $script:RequestJournal } catch { }
        }
        Set-JobState -Status 'Failed' -TaskName $TaskName -Message 'La tarea termino con error.' -ErrorMessage $_.Exception.ToString()
        exit 1
    }
}

# -----------------------------------------------------------------------------
# CLI entrypoint: run the selected PowerShell task directly without a web server.
# The HTML frontend is opened directly with file:// and loads CSV files via picker.
# -----------------------------------------------------------------------------

Write-Host ''
Write-Host ('BRPM data task: ' + $Task) -ForegroundColor Cyan
Write-Host ('Data directory: ' + $script:RootDir)

Invoke-BackgroundTask -TaskName $Task -ForceReprocess:$Force

Write-Host ''
Write-Host 'Task completed.' -ForegroundColor Green
