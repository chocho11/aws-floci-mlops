@echo off
setlocal EnableDelayedExpansion

set "UTILS_DIR=%~dp0"
set "LAMBDA_NAME=rag-document-processor"
set "QUEUE_NAME=rag-document-processing-queue"
set "CHECKPOINT_TABLE_NAME=rag-ingestion-checkpoints"
set "SANDBOX_ACCOUNT_NAME=floci-sandbox-account"
set "ADMIN_SECRET_NAME=opensearch-rag-admin-credentials"
set "READER_SECRET_NAME=opensearch-rag-reader-credentials"
set "AWS_REGION=us-east-1"
set "QUARANTINE_PREFIX=quarantine/"

if exist "%UTILS_DIR%assume-sandbox.bat" (
    call "%UTILS_DIR%assume-sandbox.bat"
)

if not defined FLOCI_ENDPOINT (
    set "FLOCI_ENDPOINT=http://localhost:4567"
)

if not defined SANDBOX_ID (
    for /f "delims=" %%A in ('aws --endpoint-url=%FLOCI_ENDPOINT% organizations list-accounts --query "Accounts[?Name=='%SANDBOX_ACCOUNT_NAME%'].Id | [0]" --output text 2^>nul') do (
        set "SANDBOX_ID=%%A"
    )
)

if "%SANDBOX_ID%"=="" (
    echo [ERREUR] Impossible de retrouver dynamiquement l'ID du compte %SANDBOX_ACCOUNT_NAME%.
    exit /b 1
)

set "LAMBDA_ROLE_ARN=arn:aws:iam::%SANDBOX_ID%:role/RAGProcessorExecutionRole"
set "FAILURE_TOPIC_ARN=arn:aws:sns:%AWS_REGION%:%SANDBOX_ID%:rag-processor-failures"

set "RAG_QUEUE_URL="
for /f "delims=" %%Q in ('aws --endpoint-url=%FLOCI_ENDPOINT% sqs get-queue-url --queue-name "%QUEUE_NAME%" --region %AWS_REGION% --query "QueueUrl" --output text 2^>nul') do (
    if /i not "%%Q"=="None" set "RAG_QUEUE_URL=%%Q"
)
if "%RAG_QUEUE_URL%"=="" (
    set "RAG_QUEUE_URL=%FLOCI_ENDPOINT%/%SANDBOX_ID%/%QUEUE_NAME%"
    echo [ATTENTION] QueueUrl introuvable via get-queue-url, fallback : !RAG_QUEUE_URL!
)

set "ADMIN_SECRET_ARN="
for /f "delims=" %%S in ('aws --endpoint-url=%FLOCI_ENDPOINT% secretsmanager list-secrets --query "SecretList[?Name=='%ADMIN_SECRET_NAME%'].ARN | [0]" --output text 2^>nul') do (
    set "ADMIN_SECRET_ARN=%%S"
)
if "%ADMIN_SECRET_ARN%"=="" (
    echo [ATTENTION] ARN introuvable via list-secrets, utilisation du nom court %ADMIN_SECRET_NAME%.
    set "ADMIN_SECRET_ARN=%ADMIN_SECRET_NAME%"
)

set "READER_SECRET_ARN="
for /f "delims=" %%S in ('aws --endpoint-url=%FLOCI_ENDPOINT% secretsmanager list-secrets --query "SecretList[?Name=='%READER_SECRET_NAME%'].ARN | [0]" --output text 2^>nul') do (
    set "READER_SECRET_ARN=%%S"
)
if "%READER_SECRET_ARN%"=="" (
    echo [ATTENTION] ARN introuvable via list-secrets, utilisation du nom court %READER_SECRET_NAME%.
    set "READER_SECRET_ARN=%READER_SECRET_NAME%"
)

if not defined OPENSEARCH_INDEX (
    set "SEC_INDEX="
    for /f "usebackq delims=" %%X in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$s = aws --endpoint-url=%FLOCI_ENDPOINT% secretsmanager get-secret-value --secret-id '%READER_SECRET_NAME%' --region %AWS_REGION% --query 'SecretString' --output text 2>$null; if ($s -and $s -ne 'None') { $j = $s | ConvertFrom-Json; if ($j.index) { $j.index } }" 2^>nul`) do (
        if not "%%X"=="" if /i not "%%X"=="None" set "SEC_INDEX=%%X"
    )
    if defined SEC_INDEX (
        set "OPENSEARCH_INDEX=!SEC_INDEX!"
    ) else (
        set "OPENSEARCH_INDEX=rag-hybrid-index"
    )
)

echo [INFO] OPENSEARCH_INDEX pour Lambda : !OPENSEARCH_INDEX!
echo [INFO] RAG_QUEUE_URL pour Lambda : !RAG_QUEUE_URL!

set "LAMBDA_ENV_VARS=Variables={OPENSEARCH_ENDPOINT=https://opensearch-rag:9200,OPENSEARCH_SECRET_ARN=%ADMIN_SECRET_ARN%,OPENSEARCH_ADMIN_SECRET_ARN=%ADMIN_SECRET_ARN%,OPENSEARCH_READER_SECRET_ARN=%READER_SECRET_ARN%,OLLAMA_URL=http://ollama-llm:11434,OLLAMA_EMBED_MODEL=nomic-embed-text:v1.5,OLLAMA_TIMEOUT_SECONDS=30,EMBED_BATCH_SIZE=16,MAX_CHUNKS_PER_INVOCATION=150,CHECKPOINT_TABLE_NAME=%CHECKPOINT_TABLE_NAME%,RAG_QUEUE_URL=!RAG_QUEUE_URL!,RAG_BUCKET=bucket-rag,QUARANTINE_PREFIX=%QUARANTINE_PREFIX%,OPENSEARCH_INDEX=!OPENSEARCH_INDEX!,FAILURE_TOPIC_ARN=%FAILURE_TOPIC_ARN%}"

set "PY_RAG_DIR=%UTILS_DIR%..\py\rag"
set "VENV_DIR=%PY_RAG_DIR%\.venv"
set "BUILD_DIR=%PY_RAG_DIR%\build"
set "ZIP_FILE=%PY_RAG_DIR%\lambda-code.zip"
set "SRC_FILE=%PY_RAG_DIR%\rag-proc.py"

if not exist "%SRC_FILE%" (
    echo [ERREUR] Fichier source introuvable : "%SRC_FILE%"
    exit /b 1
)

pushd "%PY_RAG_DIR%" || exit /b 1

if not exist "%VENV_DIR%\Scripts\python.exe" (
    echo Creation de l'environnement virtuel dans "%VENV_DIR%"...
    python -m venv .venv
    if errorlevel 1 (
        echo [ERREUR] Echec de la creation de .venv.
        popd
        exit /b 1
    )
)

call ".venv\Scripts\activate.bat"
if errorlevel 1 (
    echo [ERREUR] Echec de l'activation de .venv.
    popd
    exit /b 1
)

echo Installation des dependances dans .venv...
python -m pip install --upgrade pip
if errorlevel 1 goto :fail

pip install opensearch-py boto3 pypdf requests
if errorlevel 1 goto :fail

pip freeze > requirements.txt
if errorlevel 1 goto :fail

pip check
if errorlevel 1 goto :fail

echo Preparation du dossier de build Lambda...
if exist "%BUILD_DIR%" rmdir /s /q "%BUILD_DIR%"
mkdir "%BUILD_DIR%" || goto :fail

pip install --target "%BUILD_DIR%" --platform manylinux2014_x86_64 --implementation cp --python-version 3.11 --only-binary=:all: -r requirements.txt
if errorlevel 1 goto :fail

copy /y "%SRC_FILE%" "%BUILD_DIR%\rag-proc.py" >nul || goto :fail

echo Creation de lambda-code.zip...
if exist "%ZIP_FILE%" del /q "%ZIP_FILE%"
python -c "import zipfile, os; z=zipfile.ZipFile('lambda-code.zip','w',zipfile.ZIP_DEFLATED); [z.write(os.path.join(r,f), os.path.relpath(os.path.join(r,f),'build')) for r,_,fs in os.walk('build') for f in fs]; z.close()"
if errorlevel 1 goto :fail

aws --endpoint-url=%FLOCI_ENDPOINT% lambda get-function --function-name "%LAMBDA_NAME%" >nul 2>&1
if errorlevel 1 (
    echo Fonction %LAMBDA_NAME% absente : creation sur %FLOCI_ENDPOINT%...
    aws --endpoint-url=%FLOCI_ENDPOINT% lambda create-function ^
        --function-name "%LAMBDA_NAME%" ^
        --runtime python3.11 ^
        --role "%LAMBDA_ROLE_ARN%" ^
        --handler rag-proc.lambda_handler ^
        --timeout 180 ^
        --memory-size 1024 ^
        --zip-file "fileb://lambda-code.zip" ^
        --environment "%LAMBDA_ENV_VARS%"
    if errorlevel 1 goto :fail
) else (
    echo Mise a jour de la configuration et du code de la fonction Lambda %LAMBDA_NAME% sur %FLOCI_ENDPOINT%...
    aws --endpoint-url=%FLOCI_ENDPOINT% lambda update-function-configuration ^
        --function-name "%LAMBDA_NAME%" ^
        --timeout 180 ^
        --memory-size 1024 ^
        --environment "%LAMBDA_ENV_VARS%"
    if errorlevel 1 goto :fail

    aws --endpoint-url=%FLOCI_ENDPOINT% lambda update-function-code ^
        --function-name "%LAMBDA_NAME%" ^
        --zip-file "fileb://lambda-code.zip"
    if errorlevel 1 goto :fail
)

echo [OK] Fonction Lambda %LAMBDA_NAME% prete avec "%ZIP_FILE%".
popd
endlocal
exit /b 0

:fail
echo [ERREUR] Echec de l'execution du script de mise a jour Lambda.
popd
endlocal