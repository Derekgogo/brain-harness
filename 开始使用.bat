@echo off
setlocal
cd /d "%~dp0"
echo ============================================
echo   my-harness template - first-time setup
echo ============================================
echo.
where node >nul 2>nul
if errorlevel 1 (
  if exist "%~dp0_tools\node\node.exe" (
    set "PATH=%~dp0_tools\node;%PATH%"
  ) else (
    echo [warn] Node.js not found. Install Node.js LTS from https://nodejs.org
    echo        then double-click this file again.
    echo.
  )
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1"
set "SETUP_EXIT=%errorlevel%"
echo.
if not "%SETUP_EXIT%"=="0" (
  echo [FAIL] Setup did not finish. Read the message above and take a screenshot.
  echo        Press any key to close this window.
  pause >nul
  exit /b %SETUP_EXIT%
)
echo ============================================
echo   Setup succeeded. Press any key to close this window.
echo ============================================
pause >nul
