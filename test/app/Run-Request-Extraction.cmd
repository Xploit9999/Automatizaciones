@echo off
setlocal
cd /d "%~dp0"
echo ============================================================
echo BRPM - Extraccion incremental de solicitudes
echo ============================================================
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-BrpmData.ps1" -Task Extract -ConfigPath "%~dp0config.json"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" (
  echo La extraccion termino con errores. Codigo: %RC%
) else (
  echo Extraccion incremental completada.
)
pause
exit /b %RC%
