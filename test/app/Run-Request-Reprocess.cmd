@echo off
setlocal
cd /d "%~dp0"
echo ============================================================
echo BRPM - Reproceso completo de solicitudes
echo ============================================================
echo ADVERTENCIA: se volveran a leer todos los TXT.
echo.
choice /C SN /N /M "Continuar? [S/N] "
if errorlevel 2 exit /b 0
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-BrpmData.ps1" -Task Extract -Force -ConfigPath "%~dp0config.json"
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" (
  echo El reproceso termino con errores. Codigo: %RC%
) else (
  echo Reproceso completo finalizado.
)
pause
exit /b %RC%
