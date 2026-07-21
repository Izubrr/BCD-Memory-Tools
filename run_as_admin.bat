@echo off
echo 🔧 Starting BCD Memory Manager...
echo ⚠️ Administrator privileges required!
pause
powershell -ExecutionPolicy Bypass -File "%~dp0BlockBadMemory.ps1"
pause
