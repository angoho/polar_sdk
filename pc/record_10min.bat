@echo off
chcp 65001 >nul
cd /d "%~dp0"
where python >nul 2>nul
if errorlevel 1 (
  echo Python not found. Install Python 3.10+ then run install_deps.bat.
  pause
  exit /b 1
)
echo Recording 10 minutes of PPG + ACC into the data folder...
echo Press Ctrl+C to stop early.
python capture.py --duration 600
pause
