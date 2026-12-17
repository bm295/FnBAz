@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\run-local-azure.ps1"
exit /b %ERRORLEVEL%
