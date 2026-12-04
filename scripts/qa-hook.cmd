@echo off
setlocal
set "TMPF=%TEMP%\agy_qa_hook_%RANDOM%_%RANDOM%.json"

rem Fast native stdin capture (~10ms). If stdin is huge (>8KB normal prompt),
rem findstr fails cleanly and we immediately pass through with {}.
findstr "^" > "%TMPF%" 2>nul
if errorlevel 1 (
    del /q "%TMPF%" >nul 2>&1
    echo {}
    exit /b 0
)

rem Ultra-fast pre-filter: only invoke PowerShell when payload contains /qa
findstr /I /C:"/qa" "%TMPF%" >nul 2>&1
if errorlevel 1 (
    del /q "%TMPF%" >nul 2>&1
    echo {}
    exit /b 0
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0fork-qa.ps1" -HookPayloadFile "%TMPF%"
if errorlevel 1 (
    del /q "%TMPF%" >nul 2>&1
    echo {}
    exit /b 0
)
exit /b 0
