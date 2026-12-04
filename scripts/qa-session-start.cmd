@echo off
setlocal
rem Zero-overhead fast path (~5ms) for all normal agy sessions
if not defined AGY_QA_CONTEXT_FILE (
    echo {}
    exit /b 0
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0qa-session-start.ps1"
if errorlevel 1 (
    echo {}
    exit /b 0
)
exit /b 0
