@echo off
rem Close the controlled research-desk browser only.
rem It matches the process listening on debug port 9222, so the user's
rem normal Edge windows are never touched.
setlocal enabledelayedexpansion
set FOUND=0
for /f "tokens=5" %%a in ('netstat -ano ^| findstr /c:":9222" ^| findstr /i "LISTENING"') do (
  taskkill /f /pid %%a >nul 2>&1
  if !errorlevel! equ 0 (
    echo killed pid %%a
    set FOUND=1
  )
)
if "!FOUND!"=="0" echo no controlled browser running
endlocal
