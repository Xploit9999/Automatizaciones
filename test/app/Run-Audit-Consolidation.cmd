@echo off
setlocal
cd /d "%~dp0"
echo ============================================================
echo BRPM - Consolidacion de auditoria
echo ============================================================
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-BrpmData.ps1" -Task Audit -ConfigPath "%~dp0config.json"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" (
  echo La consolidacion termino con errores. Codigo: %RC%
) else (
  echo Consolidacion completada.
)
pause
exit /b %RC%
