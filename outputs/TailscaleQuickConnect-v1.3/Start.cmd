@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0QuickConnect.ps1"
if errorlevel 1 (
  echo.
  echo The tool could not start. Keep this window and send the error for diagnosis.
  pause
)
endlocal
