@echo off
setlocal
set "PS1=%~dp0build-locally.ps1"
if not exist "%PS1%" (
  echo ERROR: build-locally.ps1 not found next to this .cmd file.
  set "RC=1"
  goto :finish
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
set "RC=%ERRORLEVEL%"

:finish
if "%PWE_NO_PAUSE%"=="1" exit /b %RC%
if not "%RC%"=="0" (
  pause
  exit /b %RC%
)
if "%~1"=="" pause
exit /b %RC%
