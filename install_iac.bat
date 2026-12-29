@echo off
setlocal EnableExtensions EnableDelayedExpansion

set "ROOT_DIR=%~dp0"
set "TARGET_BAT=%ROOT_DIR%cloudformation\deploy-root-floci.bat"

if not exist "%TARGET_BAT%" (
    echo [ERREUR] Script introuvable : "%TARGET_BAT%"
    pause
    exit /b 1
)

echo [INFO] Lancement de "%TARGET_BAT%"...
call "%TARGET_BAT%" %*
set "EXIT_CODE=%ERRORLEVEL%"

if not "%EXIT_CODE%"=="0" (
    echo [ERREUR] %TARGET_BAT% s'est termine avec le code %EXIT_CODE%.
    exit /b %EXIT_CODE%
)

endlocal
exit /b 0