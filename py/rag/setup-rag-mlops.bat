@echo off
setlocal EnableDelayedExpansion
cd /d "%~dp0"

set "AWS_ENDPOINT_URL=%~1"
if "%AWS_ENDPOINT_URL%"=="" set "AWS_ENDPOINT_URL=http://localhost:4567"
set "AWS_REGION=us-east-1"
set "AWS_DEFAULT_REGION=us-east-1"

for %%I in ("%~dp0..\..\utils\https.bat") do set "HTTPS_BAT=%%~fI"
for %%I in ("%~dp0..\..\utils\updt_rag_proc_lambda.bat") do set "LAMBDA_BUILD_BAT=%%~fI"
for %%I in ("%~dp0..\..\utils\import_rag_docs.bat") do set "IMPORT_BAT=%%~fI"

set "OPENSEARCH_PORT=9200"
set "ADMIN_SECRET_NAME=opensearch-rag-admin-credentials"
set "READER_SECRET_NAME=opensearch-rag-reader-credentials"
set "ADMIN_USER=admin"
set "ADMIN_PASS="
set "READER_USER=rag_reader"
set "READER_PASS="
set "RAG_BUCKET=bucket-rag"
set "LAMBDA_NAME=rag-document-processor"

set "PASSED_INDEX=%OPENSEARCH_INDEX%"
set "OS_INDEX=%PASSED_INDEX%"

echo [RAG 1/4] Initialisation OpenSearch et recuperation des secrets %ADMIN_SECRET_NAME% et %READER_SECRET_NAME%...
if not exist "%HTTPS_BAT%" (
    echo [ERREUR] Script https.bat introuvable : "%HTTPS_BAT%"
    exit /b 1
)

call "%HTTPS_BAT%"
if errorlevel 1 (
    echo [ERREUR] Echec de https.bat.
    exit /b 1
)

set "ADMIN_SECRET_JSON=%TEMP%\opensearch-admin-secret-read.json"
if exist "!ADMIN_SECRET_JSON!" del /q "!ADMIN_SECRET_JSON!" >nul 2>&1

aws --endpoint-url=%AWS_ENDPOINT_URL% secretsmanager get-secret-value --secret-id "%ADMIN_SECRET_NAME%" --region %AWS_REGION% --query "SecretString" --output text > "!ADMIN_SECRET_JSON!" 2>nul
if errorlevel 1 (
    echo [ERREUR] Impossible de recuperer SecretString pour %ADMIN_SECRET_NAME%.
    if exist "!ADMIN_SECRET_JSON!" del /q "!ADMIN_SECRET_JSON!" >nul 2>&1
    exit /b 1
)

set "SEC_ADMIN_INDEX="
for /f "usebackq delims=" %%V in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$raw = Get-Content -Raw -Path '!ADMIN_SECRET_JSON!'; if ($raw -and $raw.Trim() -ne 'None') { $j = $raw.Trim() | ConvertFrom-Json; $u = if ($j.admin_username) { $j.admin_username } elseif ($j.username) { $j.username } else { 'admin' }; $p = if ($j.admin_password) { $j.admin_password } elseif ($j.password) { $j.password } else { '' }; $ix = if ($j.index) { $j.index } else { '' }; '{0}|{1}|{2}' -f $u, $p, $ix }" 2^>nul`) do (
    for /f "tokens=1-3 delims=|" %%A in ("%%V") do (
        set "ADMIN_USER=%%A"
        set "ADMIN_PASS=%%B"
        set "SEC_ADMIN_INDEX=%%C"
    )
)

if exist "!ADMIN_SECRET_JSON!" del /q "!ADMIN_SECRET_JSON!" >nul 2>&1

if "!ADMIN_PASS!"=="" (
    echo [ERREUR] Mot de passe admin introuvable dans le secret %ADMIN_SECRET_NAME%.
    exit /b 1
)

set "READER_SECRET_JSON=%TEMP%\opensearch-reader-secret-read.json"
if exist "!READER_SECRET_JSON!" del /q "!READER_SECRET_JSON!" >nul 2>&1

aws --endpoint-url=%AWS_ENDPOINT_URL% secretsmanager get-secret-value --secret-id "%READER_SECRET_NAME%" --region %AWS_REGION% --query "SecretString" --output text > "!READER_SECRET_JSON!" 2>nul
if errorlevel 1 (
    echo [ERREUR] Impossible de recuperer SecretString pour %READER_SECRET_NAME%.
    if exist "!READER_SECRET_JSON!" del /q "!READER_SECRET_JSON!" >nul 2>&1
    exit /b 1
)

set "SEC_READER_INDEX="
for /f "usebackq delims=" %%V in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$raw = Get-Content -Raw -Path '!READER_SECRET_JSON!'; if ($raw -and $raw.Trim() -ne 'None') { $j = $raw.Trim() | ConvertFrom-Json; $ru = if ($j.reader_username) { $j.reader_username } elseif ($j.username) { $j.username } else { 'rag_reader' }; $rp = if ($j.reader_password) { $j.reader_password } elseif ($j.password) { $j.password } else { '' }; $ix = if ($j.index) { $j.index } else { '' }; '{0}|{1}|{2}' -f $ru, $rp, $ix }" 2^>nul`) do (
    for /f "tokens=1-3 delims=|" %%A in ("%%V") do (
        set "READER_USER=%%A"
        set "READER_PASS=%%B"
        set "SEC_READER_INDEX=%%C"
    )
)

if exist "!READER_SECRET_JSON!" del /q "!READER_SECRET_JSON!" >nul 2>&1

if "!READER_PASS!"=="" (
    echo [ERREUR] Mot de passe reader introuvable dans le secret %READER_SECRET_NAME%.
    exit /b 1
)

if "!OS_INDEX!"=="" if defined SEC_ADMIN_INDEX if not "!SEC_ADMIN_INDEX!"=="" set "OS_INDEX=!SEC_ADMIN_INDEX!"
if "!OS_INDEX!"=="" if defined SEC_READER_INDEX if not "!SEC_READER_INDEX!"=="" set "OS_INDEX=!SEC_READER_INDEX!"
if "!OS_INDEX!"=="" set "OS_INDEX=rag-hybrid-index"

if /i not "!SEC_ADMIN_INDEX!"=="!OS_INDEX!" (
    set "UPD_ADMIN_JSON=%TEMP%\opensearch-admin-secret-upd.json"
    powershell -NoProfile -ExecutionPolicy Bypass -Command "$obj = [ordered]@{ username = '!ADMIN_USER!'; admin_username = '!ADMIN_USER!'; password = '!ADMIN_PASS!'; admin_password = '!ADMIN_PASS!'; index = '!OS_INDEX!' }; $obj | ConvertTo-Json -Compress | Set-Content -NoNewline -Path '!UPD_ADMIN_JSON!'" >nul 2>&1
    aws --endpoint-url=%AWS_ENDPOINT_URL% secretsmanager put-secret-value --secret-id "%ADMIN_SECRET_NAME%" --region %AWS_REGION% --secret-string "file://!UPD_ADMIN_JSON!" >nul 2>&1
    if exist "!UPD_ADMIN_JSON!" del /q "!UPD_ADMIN_JSON!" >nul 2>&1
)

if /i not "!SEC_READER_INDEX!"=="!OS_INDEX!" (
    set "UPD_READER_JSON=%TEMP%\opensearch-reader-secret-upd.json"
    powershell -NoProfile -ExecutionPolicy Bypass -Command "$obj = [ordered]@{ username = '!READER_USER!'; reader_username = '!READER_USER!'; password = '!READER_PASS!'; reader_password = '!READER_PASS!'; index = '!OS_INDEX!' }; $obj | ConvertTo-Json -Compress | Set-Content -NoNewline -Path '!UPD_READER_JSON!'" >nul 2>&1
    aws --endpoint-url=%AWS_ENDPOINT_URL% secretsmanager put-secret-value --secret-id "%READER_SECRET_NAME%" --region %AWS_REGION% --secret-string "file://!UPD_READER_JSON!" >nul 2>&1
    if exist "!UPD_READER_JSON!" del /q "!UPD_READER_JSON!" >nul 2>&1
)

set "OPENSEARCH_ADMIN_USER=!ADMIN_USER!"
set "OPENSEARCH_ADMIN_PASS=!ADMIN_PASS!"
set "OPENSEARCH_READER_USER=!READER_USER!"
set "OPENSEARCH_READER_PASS=!READER_PASS!"
set "OPENSEARCH_INDEX=!OS_INDEX!"

echo [INFO] Identifiants OpenSearch charges depuis Secrets Manager (admin : !ADMIN_USER!, reader : !READER_USER!, index : !OS_INDEX!).

echo [RAG 2/4] Build et deploiement de %LAMBDA_NAME%...
if not exist "%LAMBDA_BUILD_BAT%" (
    echo [ERREUR] Script de build Lambda introuvable : "%LAMBDA_BUILD_BAT%"
    exit /b 1
)

set "FLOCI_ENDPOINT=%AWS_ENDPOINT_URL%"
call "%LAMBDA_BUILD_BAT%"
if errorlevel 1 (
    echo [ERREUR] Echec du build ou deploiement de %LAMBDA_NAME%.
    exit /b 1
)

set "OS_HTTP_CODE="
for /f "delims=" %%C in ('curl -k -s -o nul -w "%%{http_code}" -u "!ADMIN_USER!:!ADMIN_PASS!" "https://localhost:%OPENSEARCH_PORT%/_cluster/health"') do set "OS_HTTP_CODE=%%C"
if not "!OS_HTTP_CODE!"=="200" (
    echo [ERREUR] OpenSearch non operationnel avant invocation ^(code HTTP : !OS_HTTP_CODE!^).
    exit /b 1
)

echo [RAG 3/4] Import automatique des documents vers s3://%RAG_BUCKET%/ via import_rag_docs.bat allauto...
if exist "%IMPORT_BAT%" (
    call "%IMPORT_BAT%" "%AWS_ENDPOINT_URL%" 0 allauto
    if errorlevel 1 (
        echo [ERREUR] Echec de l'import automatique des documents vers s3://%RAG_BUCKET%/.
        exit /b 1
    )
) else (
    echo [ATTENTION] Script %IMPORT_BAT% introuvable, import S3 ignore.
)

echo [RAG 4/4] Invocation de %LAMBDA_NAME%...
timeout /t 3 /nobreak >nul

set "INV_OUT=%TEMP%\lambda-invoke-out.json"
set /a INV_TRY=0
set /a MAX_INV_TRY=5

:retry_invoke
set /a INV_TRY+=1
if exist "!INV_OUT!" del /q "!INV_OUT!" >nul 2>&1

aws --endpoint-url=%AWS_ENDPOINT_URL% lambda invoke ^
    --function-name "%LAMBDA_NAME%" ^
    --payload "{}" ^
    "!INV_OUT!" >nul 2>&1
if not errorlevel 1 goto invoke_ok

if !INV_TRY! GEQ %MAX_INV_TRY% (
    echo [ERREUR] Echec de l'invocation de %LAMBDA_NAME% apres !MAX_INV_TRY! essais.
    exit /b 1
)

echo [INFO] Rate Exceeded ou temporisation - nouvel essai !INV_TRY!/!MAX_INV_TRY! dans 3s...
timeout /t 3 /nobreak >nul
goto retry_invoke

:invoke_ok
echo Reponse de l'invocation de %LAMBDA_NAME% :
if exist "!INV_OUT!" type "!INV_OUT!"
echo.

endlocal
exit /b 0