@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0132-image-uploader.ps1" -ReconcileAll
