@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo Installing Python dependencies for the Polar 176 Hz PC tools...
python -m pip install -r requirements.txt
echo.
echo Done. You can now run start_monitor.bat or record_10min.bat.
pause
