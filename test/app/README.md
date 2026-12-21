# BRPM RLM Explorer — modo HTML local sin servidor

Aplicación offline para Windows que se abre directamente con `index.html` (`file://`). No utiliza `HttpListener`, puertos, URL ACL, IIS, Node.js, CDN ni componentes externos. No requiere permisos de administrador.

## Estructura

```text
brpm-local-file-app/
├── index.html
├── styles.css
├── app.js
├── config.json
├── Invoke-BrpmData.ps1
├── Run-Audit-Consolidation.cmd
├── Run-Request-Extraction.cmd
├── Run-Request-Reprocess.cmd
├── Open-Explorer.cmd
└── README.md

%USERPROFILE%\Documents\archivos_rlm\
├── solicitudes\
│   ├── solicitud_12345678_.txt
│   └── ...
└── auditoria\
    ├── auditoria_YYYYMMDD_HHMMSS.csv
    ├── auditoria_consolidada.csv
    ├── solicitudes_consolidada.csv
    ├── solicitudes_estado.csv
    ├── solicitudes_checkpoint.json
    ├── resumen.json
    └── auditoria_resumen.json
```

## Abrir la aplicación

1. Descomprime esta carpeta en una ubicación local.
2. Abre `index.html` con Edge o Chrome, o ejecuta `Open-Explorer.cmd`.
3. Pulsa **Seleccionar CSVs**.
4. En `%USERPROFILE%\Documents\archivos_rlm\auditoria`, selecciona `solicitudes_consolidada.csv` y `auditoria_consolidada.csv`. Puedes seleccionar ambos en el mismo diálogo usando Ctrl.
5. La página carga los datos seleccionados en memoria del navegador. No se transmiten fuera del equipo.

La aplicación utiliza un lector CSV por streaming para no cargar el texto completo del archivo como una sola cadena. Mantiene los registros parseados en memoria durante la sesión para aplicar filtros, paginación y exportaciones. La tabla renderiza únicamente la página visible.

### Por qué se debe seleccionar el CSV manualmente

Los navegadores aíslan los documentos `file://` del sistema de archivos. Un HTML local no puede leer por sí solo una ruta arbitraria como `Documents\archivos_rlm\auditoria\solicitudes_consolidada.csv`. Por seguridad, el usuario debe conceder acceso seleccionando el archivo mediante el diálogo del navegador. Una página HTML tampoco puede lanzar programas `.ps1` o `.cmd` arbitrariamente.

## Actualizar los datos (PowerShell 5.1, sin servidor)

Los procesos se ejecutan de forma independiente desde sus lanzadores CMD. No se invocan desde el navegador.

- Doble clic en `Run-Audit-Consolidation.cmd`: consolida `auditoria_*.csv`, excluyendo `auditoria_consolidada.csv`, deduplica por `request_id` y conserva el registro con `fecha_utc` más reciente.
- Doble clic en `Run-Request-Extraction.cmd`: procesa incrementalmente los TXT nuevos y actualiza `solicitudes_consolidada.csv`.
- Doble clic en `Run-Request-Reprocess.cmd`: fuerza el reproceso completo de TXT. Solicita confirmación antes de continuar.

Al terminar el proceso PowerShell, vuelve al navegador y selecciona otra vez los CSV actualizados. La aplicación no puede refrescar el disco automáticamente porque no mantiene acceso persistente a las rutas locales.

Los CMD llaman a `Invoke-BrpmData.ps1`, que contiene el motor de consolidación y extracción del backend anterior, pero se ha retirado el servidor HTTP y las rutas `/api`. Las tareas Audit y Extract se ejecutan directamente en el proceso PowerShell 5.1.

## Configuración

Edita `config.json` si la carpeta de datos no está en `%USERPROFILE%\Documents\archivos_rlm`.

- `ExtractionBatchSize`: cantidad de archivos por lote de extracción.
- `MaxDegreeOfParallelism`: concurrencia .NET del parser de TXT.
- `GeneralVariableMap`: mapeos comunes.
- `StackVariableMap`: mapeos específicos por stack.
- `StackPrecedence`: precedencia en caso de colisión.
- `CsvHeaders`: encabezados exactos del CSV consolidado.

## Idempotencia de solicitudes

`solicitudes_estado.csv` funciona como journal persistente e índice de IDs procesados. En modo incremental solo se procesan los TXT cuyos IDs aún no están registrados. `solicitudes_checkpoint.json` permite sincronizar el journal con `solicitudes_consolidada.csv` y recuperar escrituras parciales sin volver a parsear los TXT ya registrados.

El modo `-Force` construye el journal desde cero y reconstruye el consolidado. Debe utilizarse solo cuando se requiera reprocesar todos los archivos.

## Interfaz

- Dashboard con total de solicitudes, stack principal, ambiente principal y total auditado.
- Pestaña de solicitudes con búsqueda global, Tech Stack, Ambiente, Tipo de ambiente, CSI e ID.
- Pestaña de auditoría que muestra únicamente `request_id` y `estado`.
- Paginación de 25, 50, 100 o 200 filas.
- Exportación de los resultados filtrados a CSV UTF-8 con BOM o JSON.
- Distribuciones por stack, ambiente y estado de auditoría.

## Compatibilidad y validación

- Backend: Windows PowerShell 5.1 y .NET Framework 4.x.
- Frontend: Edge o Chrome actualizado; utiliza `File.stream()` y `TextDecoder` para la lectura CSV incremental.
- Todos los recursos frontend son archivos locales; no existen solicitudes de red.
- La lectura de solicitudes mantiene las filas parseadas en memoria para permitir búsqueda global instantánea. La virtualización/paginación limita las filas renderizadas, no el conjunto indexado en memoria.

### Formatos de variables reconocidos en los logs BRPM/RPD

El extractor procesa cada TXT en streaming, línea por línea, y reconoce dos formatos distintos:

1. **Variables generales** (habitualmente bajo `INPUT PARAMETERS`):

   ```text
   request_number: 12345678
   APPID: CSI001
   RLM_TECH_STACKS: OPENSHIFT
   component: mi-componente
   ```

   El parser busca exclusivamente los nombres definidos en `GeneralVariableMap`, con el formato `VARIABLE: VALUE`.

2. **Variables específicas de Tech Stack**, emitidas como líneas de log BRPM/RPD:

   ```text
   12:33:39|INFO> OPENSHIFT_URL => https://openshift.example.net
   12:33:39|INFO> OPENSHIFT_PROJECT => proyecto-demo
   12:33:39|INFO> PWP Username => usuario_servicio
   ```

   El parser reconoce el prefijo `HH:mm:ss|INFO>` y extrae el valor completo que aparece después de `=>`, incluidos espacios, comas, URLs y signos `=`.

Los nombres reconocidos se obtienen de `GeneralVariableMap` y `StackVariableMap` en `config.json`. La asignación de variables específicas se realiza únicamente para el stack indicado en `Tech_Stack`; ante colisiones de destino (por ejemplo, `FID`), se respeta `StackPrecedence`.

Los valores no encontrados quedan vacíos. `null` se normaliza a vacío y se eliminan comillas exteriores balanceadas. El extractor no inventa valores `N/A`.

Antes de procesar los aproximadamente 230.000 archivos, valida el parser con TXT representativos de OPENSHIFT, FILECOPY y ORACLEDB. Si los nombres reales de las variables o los niveles de log difieren de los ejemplos, ajusta los mapas o los patrones correspondientes.
