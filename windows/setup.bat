@echo off
rem ==================================================================
rem  rdmesh setup for Windows - just double-click this file.
rem  It asks for Administrator rights, then runs setup.ps1 with the
rem  execution policy bypassed (Windows blocks .ps1 scripts by default).
rem ==================================================================
net session >nul 2>&1
if errorlevel 1 (
  echo Asking for administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" %*
echo.
pause
