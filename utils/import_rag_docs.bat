@echo off
setlocal EnableExtensions EnableDelayedExpansion
cd /d "%~dp0"

REM ============================================================
REM CONFIGURATION
REM ============================================================

set "AWS_ENDPOINT_URL=http://localhost:4567"
set "UPLOAD_DELAY=5"
set "AUTO_ALL=0"

set "AWS_REGION=us-east-1"
set "AWS_DEFAULT_REGION=us-east-1"
set "RAG_BUCKET=bucket-rag"
set "RAG_PREFIX=docs/"

REM ============================================================
REM LECTURE DES PARAMETRES
REM ============================================================

REM Parametre 1 : endpoint ou mode automatique
if /i "%~1"=="autoall" set "AUTO_ALL=1"
if /i "%~1"=="allauto" set "AUTO_ALL=1"
if not "%~1"=="" if /i not "%~1"=="autoall" if /i not "%~1"=="allauto" set "AWS_ENDPOINT_URL=%~1"

REM Parametre 2 : delai ou mode automatique
if /i "%~2"=="autoall" set "AUTO_ALL=1"
if /i "%~2"=="allauto" set "AUTO_ALL=1"
if not "%~2"=="" if /i not "%~2"=="autoall" if /i not "%~2"=="allauto" set "UPLOAD_DELAY=%~2"

REM Parametre 3 : mode automatique
if /i "%~3"=="autoall" set "AUTO_ALL=1"
if /i "%~3"=="allauto" set "AUTO_ALL=1"

REM ============================================================
REM VALIDATION DU DELAI
REM ============================================================

set "INVALID_DELAY=0"
if not defined UPLOAD_DELAY set "INVALID_DELAY=1"
if not "!UPLOAD_DELAY:~4!"=="" set "INVALID_DELAY=1"

if "!INVALID_DELAY!"=="0" (
    for /f "delims=0123456789" %%A in ("!UPLOAD_DELAY!") do set "INVALID_DELAY=1"
)

if "!INVALID_DELAY!"=="1" (
    echo [ERREUR] Delai invalide : "!UPLOAD_DELAY!"
    exit /b 1
)

:normalize_delay
if "!UPLOAD_DELAY:~0,1!"=="0" if not "!UPLOAD_DELAY!"=="0" (
    set "UPLOAD_DELAY=!UPLOAD_DELAY:~1!"
    goto :normalize_delay
)

set /a "UPLOAD_DELAY=UPLOAD_DELAY" >nul

REM ============================================================
REM CHEMINS
REM ============================================================

for %%I in ("%~dp0..\rag\docs") do set "DOCS_DIR=%%~fI"
for %%I in ("%~dp0assume-sandbox.bat") do set "ASSUME_BAT=%%~fI"

if not exist "%DOCS_DIR%\" (
    echo [ERREUR] Dossier source introuvable : "%DOCS_DIR%"
    exit /b 1
)

REM ============================================================
REM AUTHENTIFICATION AWS
REM ============================================================

if not defined AWS_SESSION_TOKEN if exist "%ASSUME_BAT%" (
    call "%ASSUME_BAT%" >nul 2>&1
)

REM ============================================================
REM INFORMATIONS
REM ============================================================

echo ============================================================================
echo   IMPORT DE DOCUMENTS RAG VERS S3
echo ============================================================================
echo.
echo   Source           : %DOCS_DIR%
echo   Destination      : s3://%RAG_BUCKET%/%RAG_PREFIX%
echo   Endpoint AWS     : %AWS_ENDPOINT_URL%
echo   Region           : %AWS_REGION%
echo   Delai            : !UPLOAD_DELAY! secondes
echo   Mode automatique : %AUTO_ALL%
echo.
echo ============================================================================

REM ============================================================
REM RECHERCHE DES FICHIERS
REM ============================================================

set /a COUNT=0
echo.
echo [INFO] Recherche des documents...
echo.

for %%F in ("%DOCS_DIR%\*.txt" "%DOCS_DIR%\*.pdf") do (
    if exist "%%~fF" (
        set /a COUNT+=1
        set "FILE_!COUNT!=%%~fF"
        set "NAME_!COUNT!=%%~nxF"
        echo   [!COUNT!] %%~nxF
    )
)

if !COUNT! EQU 0 (
    echo.
    echo [INFO] Aucun fichier .txt ou .pdf trouve.
    exit /b 0
)

echo.
echo [INFO] !COUNT! fichier(s) trouve(s).

REM ============================================================
REM MODE AUTOMATIQUE
REM ============================================================

if "%AUTO_ALL%"=="1" (
    echo.
    echo [AUTOALL] Import automatique active.
    goto :import_all
)

REM ============================================================
REM MENU INTERACTIF
REM ============================================================

echo.
echo ============================================================================
echo   MENU IMPORT
echo ============================================================================
echo.
echo   [0] Tout importer (!COUNT! fichiers)
echo   [Q] Quitter
echo.

set "CHOICE="
set /p "CHOICE=Votre choix (0-!COUNT! ou Q) : "

if /i "%CHOICE%"=="Q" exit /b 0
if "%CHOICE%"=="" (
    echo [ERREUR] Aucun choix saisi.
    exit /b 1
)
if "%CHOICE%"=="0" goto :import_all

for /f "delims=0123456789" %%A in ("%CHOICE%") do (
    echo [ERREUR] Choix invalide : "%CHOICE%"
    exit /b 1
)

set "SEL_FILE="
set "SEL_NAME="
call set "SEL_FILE=%%FILE_%CHOICE%%%"
call set "SEL_NAME=%%NAME_%CHOICE%%%"

if not defined SEL_FILE (
    echo [ERREUR] Choix invalide : "%CHOICE%"
    exit /b 1
)

echo.
echo [INFO] Envoi de "!SEL_NAME!" vers s3://%RAG_BUCKET%/%RAG_PREFIX%!SEL_NAME!...
echo.

aws --endpoint-url="%AWS_ENDPOINT_URL%" s3 cp "!SEL_FILE!" "s3://%RAG_BUCKET%/%RAG_PREFIX%!SEL_NAME!" --region %AWS_REGION%
if errorlevel 1 (
    echo.
    echo [ERREUR] Echec de l'envoi de "!SEL_NAME!".
    exit /b 1
)

echo.
echo [OK] "!SEL_NAME!" importe avec succes.
exit /b 0

REM ============================================================
REM IMPORT DE TOUS LES FICHIERS
REM ============================================================

:import_all

echo.
echo ============================================================================
echo   IMPORT DE TOUS LES DOCUMENTS
echo ============================================================================
echo.

set /a OK_COUNT=0
set /a ERR_COUNT=0

for /l %%I in (1,1,!COUNT!) do (
    set "CUR_FILE=!FILE_%%I!"
    set "CUR_NAME=!NAME_%%I!"

    echo.
    echo [%%I/!COUNT!] Envoi de "!CUR_NAME!" vers s3://%RAG_BUCKET%/%RAG_PREFIX%!CUR_NAME!...

    aws --endpoint-url="%AWS_ENDPOINT_URL%" s3 cp "!CUR_FILE!" "s3://%RAG_BUCKET%/%RAG_PREFIX%!CUR_NAME!" --region %AWS_REGION%
    if errorlevel 1 (
        echo   [ERREUR] Echec de l'envoi de "!CUR_NAME!".
        set /a ERR_COUNT+=1
    ) else (
        echo   [OK] "!CUR_NAME!" importe.
        set /a OK_COUNT+=1
    )

    if %%I LSS !COUNT! (
        if !UPLOAD_DELAY! GTR 0 (
            echo   [INFO] Pause de !UPLOAD_DELAY! secondes...
            timeout /t !UPLOAD_DELAY! /nobreak >nul
        )
    )
)

echo.
echo ============================================================================
echo   RESUME DE L'IMPORT
echo ============================================================================
echo.
echo   Total fichiers : !COUNT!
echo   Succes         : !OK_COUNT!
echo   Erreurs        : !ERR_COUNT!
echo.

if !ERR_COUNT! GTR 0 (
    echo [ERREUR] Certains fichiers n'ont pas ete importes.
    exit /b 1
)

echo [OK] Tous les fichiers ont ete importes avec succes.
exit /b 0