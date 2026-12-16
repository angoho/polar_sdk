@echo off
chcp 65001 >nul
cd /d "%~dp0"
where python >nul 2>nul
if errorlevel 1 (
  echo Python not found. Install Python 3.10+ then run install_deps.bat.
  pause
  exit /b 1
)
echo Starting the live PPG + ACC monitor...
python monitor.py
if errorlevel 1 echo Monitor exited with an error; see the message above.
pause
