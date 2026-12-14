@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Install.ps1"
if errorlevel 1 (
 echo Install did not finish. Close the helper window and retry. Keep any error above.
 pause
)
endlocal
