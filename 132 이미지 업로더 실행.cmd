@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0132-image-uploader.ps1"
if errorlevel 1 (
  echo.
  echo The uploader could not start.
  pause
)
