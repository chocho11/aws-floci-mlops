@echo off
setlocal EnableExtensions EnableDelayedExpansion

cd /d "%~dp0"

set "IMAGE_NAME=floci-web-streamlit"
set "CONTAINER_NAME=floci-web-streamlit"
set "NETWORK_NAME=alterflocifortest0000-net"
set "DOCKERFILE_PATH=%~dp0Dockerfile"
set "BUILD_CONTEXT=%~dp0.."
set "ASSUME_BAT=%~dp0..\utils\assume-sandbox.bat"

set "STREAMLIT_HOST_PORT=8502"
set "STREAMLIT_CONTAINER_PORT=8501"
set "HTTP_HOST_PORT=80"
set "HTTP_CONTAINER_PORT=80"

set "FLOCI_ENDPOINT=http://localhost:4567"
set "AWS_REGION=us-east-1"
set "ALB_NAME=alb-sandbox-php"
set "SECRET_NAME=opensearch-rag-reader-credentials"

set "OPENSEARCH_ENDPOINT=https://opensearch-rag:9200"
set "OPENSEARCH_USER=rag_reader"
set "OPENSEARCH_PASSWORD="
set "OPENSEARCH_INDEX=rag-hybrid-index"
set "OLLAMA_URL=http://ollama-llm:11434"

if "%AWS_SESSION_TOKEN%"=="" if exist "%ASSUME_BAT%" (
    call "%ASSUME_BAT%" >nul 2>&1
)

echo [0/4] Recuperation des identifiants OpenSearch depuis %SECRET_NAME%...

set "SEC_JSON_FILE=%TEMP%\streamlit_reader_secret.json"
if exist "!SEC_JSON_FILE!" del /q "!SEC_JSON_FILE!" >nul 2>&1

aws --endpoint-url=%FLOCI_ENDPOINT% secretsmanager get-secret-value --secret-id "%SECRET_NAME%" --region %AWS_REGION% --query "SecretString" --output text > "!SEC_JSON_FILE!" 2>nul
if errorlevel 1 (
    echo [WARN] Echec de lecture du secret %SECRET_NAME%.
) else (
    for /f "usebackq delims=" %%V in (`
        powershell -NoProfile -ExecutionPolicy Bypass -Command ^
        "$raw = (Get-Content -Raw -Path '!SEC_JSON_FILE!' -ErrorAction SilentlyContinue); if ($raw) { $raw = $raw.Trim(); if ($raw -ne 'None') { $j = $raw | ConvertFrom-Json; $u = if ($j.reader_username) { $j.reader_username } elseif ($j.username) { $j.username } else { 'rag_reader' }; $p = if ($j.reader_password) { $j.reader_password } elseif ($j.password) { $j.password } else { '' }; $ix = if ($j.index) { $j.index } else { 'rag-hybrid-index' }; '{0}|{1}|{2}' -f $u, $p, $ix } }" 2^>nul
    `) do (
        for /f "tokens=1-3 delims=|" %%A in ("%%V") do (
            if not "%%A"=="" set "OPENSEARCH_USER=%%A"
            if not "%%B"=="" set "OPENSEARCH_PASSWORD=%%B"
            if not "%%C"=="" set "OPENSEARCH_INDEX=%%C"
        )
    )
)

if exist "!SEC_JSON_FILE!" del /q "!SEC_JSON_FILE!" >nul 2>&1

if "!OPENSEARCH_PASSWORD!"=="" (
    echo [WARN] Mot de passe lecteur introuvable dans %SECRET_NAME%.
    set "OPENSEARCH_PASSWORD=R3ad_Rag#2026"
)

echo [INFO] User  : !OPENSEARCH_USER!
echo [INFO] Index : !OPENSEARCH_INDEX!

echo [1/4] Verification de la presence du Dockerfile...

if not exist "%DOCKERFILE_PATH%" (
    echo [ERREUR] Dockerfile introuvable : "%DOCKERFILE_PATH%"
    pause
    exit /b 1
)

echo [2/4] Construction de l'image %IMAGE_NAME%...

docker build ^
    --build-arg CACHEBUST=%RANDOM% ^
    -f "%DOCKERFILE_PATH%" ^
    -t "%IMAGE_NAME%" ^
    "%BUILD_CONTEXT%"

if errorlevel 1 (
    echo [ERREUR] Build Docker en echec.
    pause
    exit /b 1
)

echo [3/4] Suppression de l'ancien conteneur...

docker rm -f "%CONTAINER_NAME%" >nul 2>&1

:wait_rm
docker container inspect "%CONTAINER_NAME%" >nul 2>&1
if not errorlevel 1 (
    timeout /t 1 /nobreak >nul
    goto wait_rm
)

echo [4/4] Demarrage du conteneur...

docker run -d ^
    --name "%CONTAINER_NAME%" ^
    --network "%NETWORK_NAME%" ^
    -p %STREAMLIT_HOST_PORT%:%STREAMLIT_CONTAINER_PORT% ^
    -p %HTTP_HOST_PORT%:%HTTP_CONTAINER_PORT% ^
    -e OPENSEARCH_ENDPOINT=%OPENSEARCH_ENDPOINT% ^
    -e OPENSEARCH_USER=%OPENSEARCH_USER% ^
    -e OPENSEARCH_PASSWORD=%OPENSEARCH_PASSWORD% ^
    -e OPENSEARCH_INDEX=%OPENSEARCH_INDEX% ^
    -e OLLAMA_URL=%OLLAMA_URL% ^
    "%IMAGE_NAME%"

if errorlevel 1 (
    echo [ERREUR] Impossible de demarrer le conteneur.
    pause
    exit /b 1
)

set "ALB_DNS="

for /f "usebackq delims=" %%D in (`
    aws --endpoint-url=%FLOCI_ENDPOINT% elbv2 describe-load-balancers --names %ALB_NAME% --region %AWS_REGION% --query "LoadBalancers[0].DNSName" --output text 2^>nul
`) do (
    if not "%%D"=="" if /i not "%%D"=="None" set "ALB_DNS=%%D"
)

echo.
echo [OK] Streamlit disponible sur :
echo http://localhost:%STREAMLIT_HOST_PORT%/

if defined ALB_DNS (
    echo.
    echo [ALB] http://%ALB_DNS%:%STREAMLIT_HOST_PORT%/
    start "" "http://%ALB_DNS%:%STREAMLIT_HOST_PORT%/"
) else (
    start "" "http://localhost:%STREAMLIT_HOST_PORT%/"
)

endlocal
exit /b 0