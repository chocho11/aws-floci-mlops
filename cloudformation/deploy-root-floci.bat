@echo off
setlocal EnableDelayedExpansion
cd /d "%~dp0"

set NETWORK_NAME=alterflocifortest0000-net
set OLLAMA_CONTAINER=ollama-llm
set OLLAMA_VOL=ollama-llm-data
set OLLAMA_IMAGE=ollama/ollama:latest
set OLLAMA_EMBED_MODEL=nomic-embed-text:v1.5
set OLLAMA_CHAT_MODEL=llama3.2:3b
set CONTAINER_NAME=floci-alterflocifortest0000
set UI_CONTAINER_NAME=floci-ui-alterflocifortest0000
if "%FLOCI_IMAGE%"=="" set "FLOCI_IMAGE=floci/floci:2.7.0"
if "%UI_IMAGE%"=="" set "UI_IMAGE=floci/floci-ui:latest"
if "%SKIP_FLOCI_UI%"=="" set "SKIP_FLOCI_UI=0"
set HOST_PORT=4567
set UI_HOST_PORT=4501
set AWS_ENDPOINT_URL=http://localhost:%HOST_PORT%
set AWS_REGION=us-east-1
set AWS_DEFAULT_REGION=us-east-1
set AWS_ACCESS_KEY_ID=000000000000
set AWS_SECRET_ACCESS_KEY=test
set AWS_SESSION_TOKEN=

if "%SKIP_STS_ASSUME_ROLE%"=="" set "SKIP_STS_ASSUME_ROLE=0"

set ACCOUNTS_STACK_NAME=stack-mlops-accounts
set SANDBOX_STACK_NAME=stack-mlops-sandbox
set ACCOUNTS_TEMPLATE=accounts-floci.yaml
set SANDBOX_TEMPLATE=template-root.yaml
set SANDBOX_ACCOUNT_NAME=floci-sandbox-account
set DELEGATED_ACCOUNT_NAME=floci-delegated-account

set "RAG_SCRIPT=%~dp0..\py\rag\setup-rag-mlops.bat"
set "STREAMLIT_SCRIPT=%~dp0..\utils\deploy-streamlit.bat"
set "CERTS_DIR=%~dp0..\certs"
set "OPENSEARCH_CERTS_VOL=opensearch-certs-vol"
if "%SYNC_CERTS_VOLUME%"=="" set "SYNC_CERTS_VOLUME=1"

set OPENSEARCH_CONTAINER=opensearch-rag

set IAM_ENFORCEMENT_ENABLED=true
set S3_ENFORCE_AUTH=false

call :generate_random_digits 5 INDEX_SUFFIX
if errorlevel 1 (
    echo [ERREUR] Impossible de generer le suffixe aleatoire de l'index OpenSearch.
    pause
    exit /b 1
)
set "OPENSEARCH_INDEX=rag-index-!INDEX_SUFFIX!"
echo [INFO] Index OpenSearch genere : !OPENSEARCH_INDEX!

call :generate_opensearch_password 20 ADMIN_PASS
if errorlevel 1 (
    echo [ERREUR] Impossible de generer le mot de passe admin OpenSearch.
    pause
    exit /b 1
)

call :generate_opensearch_password 20 READER_PASS
if errorlevel 1 (
    echo [ERREUR] Impossible de generer le mot de passe rag_reader OpenSearch.
    pause
    exit /b 1
)

set OPENSEARCH_ADMIN_PASS=!ADMIN_PASS!
set OPENSEARCH_READER_PASS=!READER_PASS!

echo [INFO] Mots de passe OpenSearch generes (admin et rag_reader).
echo ADMIN_PASS=!ADMIN_PASS!
echo READER_PASS=!READER_PASS!

echo [1/5] Reset complet du reseau %NETWORK_NAME%, du volume %OLLAMA_VOL% et des conteneurs...
docker rm -f %OLLAMA_CONTAINER% >nul 2>&1
docker rm -f %UI_CONTAINER_NAME% >nul 2>&1
docker rm -f %CONTAINER_NAME% >nul 2>&1

:wait_rm_ollama
docker container inspect %OLLAMA_CONTAINER% >nul 2>&1
if not errorlevel 1 (
    timeout /t 1 /nobreak >nul
    goto wait_rm_ollama
)

:wait_rm_ui
docker container inspect %UI_CONTAINER_NAME% >nul 2>&1
if not errorlevel 1 (
    timeout /t 1 /nobreak >nul
    goto wait_rm_ui
)

:wait_rm_floci
docker container inspect %CONTAINER_NAME% >nul 2>&1
if not errorlevel 1 (
    timeout /t 1 /nobreak >nul
    goto wait_rm_floci
)

docker volume rm -f %OLLAMA_VOL% >nul 2>&1
docker volume prune -f

docker network inspect %NETWORK_NAME% >nul 2>&1
if not errorlevel 1 (
    for /f "tokens=*" %%C in ('docker network inspect -f "{{range $k,$v := .Containers}}{{$k}} {{end}}" %NETWORK_NAME% 2^>nul') do (
        for %%I in (%%C) do docker network disconnect -f %NETWORK_NAME% %%I >nul 2>&1
    )
    docker network rm %NETWORK_NAME% >nul 2>&1
)

docker network create %NETWORK_NAME%
if errorlevel 1 (
    echo [ERREUR] Impossible de creer le reseau %NETWORK_NAME%.
    pause
    exit /b 1
)

docker volume create %OLLAMA_VOL% >nul 2>&1
if errorlevel 1 (
    echo [ERREUR] Impossible de creer le volume %OLLAMA_VOL%.
    pause
    exit /b 1
)

docker image inspect "%OLLAMA_IMAGE%" >nul 2>&1
if errorlevel 1 (
    echo [INFO] Telechargement de l'image Ollama "%OLLAMA_IMAGE%"...
    docker pull "%OLLAMA_IMAGE%"
    if errorlevel 1 (
        echo [ERREUR] Impossible de telecharger %OLLAMA_IMAGE%.
        pause
        exit /b 1
    )
)

docker run -d --name %OLLAMA_CONTAINER% --network %NETWORK_NAME% -p 11434:11434 -v %OLLAMA_VOL%:/root/.ollama "%OLLAMA_IMAGE%"
if errorlevel 1 (
    echo [ERREUR] Impossible de demarrer le conteneur %OLLAMA_CONTAINER%.
    pause
    exit /b 1
)

docker image inspect "%FLOCI_IMAGE%" >nul 2>&1
if errorlevel 1 (
    echo [INFO] Telechargement de l'image Floci "%FLOCI_IMAGE%"...
    docker pull "%FLOCI_IMAGE%"
    if errorlevel 1 (
        echo [ERREUR] Impossible de telecharger %FLOCI_IMAGE%.
        pause
        exit /b 1
    )
)

docker run -d --name %CONTAINER_NAME% --network %NETWORK_NAME% -p %HOST_PORT%:4566 -e FLOCI_SERVICES_IAM_ENFORCEMENT_ENABLED=%IAM_ENFORCEMENT_ENABLED% -e FLOCI_SERVICES_S3_ENFORCE_AUTH=%S3_ENFORCE_AUTH% -v /var/run/docker.sock:/var/run/docker.sock "%FLOCI_IMAGE%"
if errorlevel 1 (
    echo [ERREUR] Impossible de demarrer le conteneur %CONTAINER_NAME%.
    pause
    exit /b 1
)

if "%SKIP_FLOCI_UI%"=="1" (
    echo [INFO] SKIP_FLOCI_UI=1 : demarrage de %UI_CONTAINER_NAME% ignore.
) else (
    docker image inspect "%UI_IMAGE%" >nul 2>&1
    if errorlevel 1 (
        echo [INFO] Telechargement de l'image UI "%UI_IMAGE%"...
        docker pull "%UI_IMAGE%"
    )
    docker image inspect "%UI_IMAGE%" >nul 2>&1
    if errorlevel 1 (
        echo [ATTENTION] Image UI "%UI_IMAGE%" indisponible, poursuite sans %UI_CONTAINER_NAME%.
    ) else (
        docker run -d --name %UI_CONTAINER_NAME% --network %NETWORK_NAME% -p %UI_HOST_PORT%:4500 -e PORT=4500 -e FLOCI_ENDPOINT=http://%CONTAINER_NAME%:4566 -e AWS_ENDPOINT_URL=http://%CONTAINER_NAME%:4566 "%UI_IMAGE%"
        if errorlevel 1 (
            echo [ATTENTION] Echec du demarrage de %UI_CONTAINER_NAME%, poursuite sans UI.
        )
    )
)

echo Attente que Floci et %OLLAMA_CONTAINER% soient prets...
set /a FLOCI_WAIT=0
set /a MAX_FLOCI_WAIT=600
:wait_floci
set /a FLOCI_WAIT+=1
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% sts get-caller-identity >nul 2>&1
if not errorlevel 1 goto floci_ready
if !FLOCI_WAIT! GEQ !MAX_FLOCI_WAIT! (
    echo [ERREUR] Delai depasse : %CONTAINER_NAME% non pret.
    docker logs --tail 50 %CONTAINER_NAME%
    pause
    exit /b 1
)
timeout /t 2 /nobreak >nul
goto wait_floci

:floci_ready
set /a OLLAMA_WAIT=0
:wait_ollama
set /a OLLAMA_WAIT+=1
docker exec %OLLAMA_CONTAINER% ollama list >nul 2>&1
if not errorlevel 1 goto ollama_ready
if !OLLAMA_WAIT! GEQ 20 (
    echo [ERREUR] Delai depasse : %OLLAMA_CONTAINER% non pret.
    docker logs --tail 50 %OLLAMA_CONTAINER%
    pause
    exit /b 1
)
timeout /t 2 /nobreak >nul
goto wait_ollama

:ollama_ready
echo Telechargement du modele %OLLAMA_EMBED_MODEL% dans %OLLAMA_CONTAINER%...
docker exec %OLLAMA_CONTAINER% ollama pull %OLLAMA_EMBED_MODEL%
if errorlevel 1 (
    echo [ERREUR] Echec du pull de %OLLAMA_EMBED_MODEL% dans %OLLAMA_CONTAINER%.
    pause
    exit /b 1
)

echo Telechargement du modele %OLLAMA_CHAT_MODEL% dans %OLLAMA_CONTAINER%...
docker exec %OLLAMA_CONTAINER% ollama pull %OLLAMA_CHAT_MODEL%
if errorlevel 1 (
    echo [ERREUR] Echec du pull de %OLLAMA_CHAT_MODEL% dans %OLLAMA_CONTAINER%.
    pause
    exit /b 1
)

echo [2/5] Verification de l'absence d'organisation preexistante...
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% organizations describe-organization >nul 2>&1
if not errorlevel 1 (
    echo [ATTENTION] Une organisation existe deja sur %AWS_ENDPOINT_URL%.
)

echo [3/5] Validation des templates %ACCOUNTS_TEMPLATE% et %SANDBOX_TEMPLATE%...
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation validate-template --template-body file://%ACCOUNTS_TEMPLATE%
if errorlevel 1 (
    echo [ERREUR] Validation de %ACCOUNTS_TEMPLATE% echouee.
    pause
    exit /b 1
)

aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation validate-template --template-body file://%SANDBOX_TEMPLATE%
if errorlevel 1 (
    echo [ERREUR] Validation de %SANDBOX_TEMPLATE% echouee.
    pause
    exit /b 1
)

echo [4/5] 1er deploiement de %ACCOUNTS_TEMPLATE%, mise a jour trust policy sandbox, assume-role et 2e deploiement...
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation deploy ^
    --stack-name %ACCOUNTS_STACK_NAME% ^
    --template-file "%ACCOUNTS_TEMPLATE%" ^
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM

if errorlevel 1 (
    echo [ERREUR] Le 1er deploiement de %ACCOUNTS_TEMPLATE% a echoue.
    aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation describe-stack-events ^
        --stack-name %ACCOUNTS_STACK_NAME% ^
        --query "StackEvents[?ResourceStatus=='CREATE_FAILED'].[LogicalResourceId,ResourceStatusReason]" ^
        --output table
    pause
    exit /b 1
)

set SANDBOX_ID=
set DELEGATED_ID=
set /a WAIT_COUNT=0
set MAX_WAIT=30

:wait_accounts
set /a WAIT_COUNT+=1
for /f "usebackq tokens=1 delims=	 " %%A in (`aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% organizations list-accounts --query "Accounts[?Name=='%SANDBOX_ACCOUNT_NAME%'].Id" --output text 2^>nul`) do if not "%%A"=="" set SANDBOX_ID=%%A
for /f "usebackq tokens=1 delims=	 " %%A in (`aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% organizations list-accounts --query "Accounts[?Name=='%DELEGATED_ACCOUNT_NAME%'].Id" --output text 2^>nul`) do if not "%%A"=="" set DELEGATED_ID=%%A

if not "%SANDBOX_ID%"=="" if not "%DELEGATED_ID%"=="" goto accounts_ready

if !WAIT_COUNT! GEQ %MAX_WAIT% (
    echo [ERREUR] Delai depasse : comptes introuvables apres !MAX_WAIT! tentatives.
    pause
    exit /b 1
)

echo Attente des comptes - essai !WAIT_COUNT!/%MAX_WAIT%...
timeout /t 2 /nobreak >nul
goto wait_accounts

:accounts_ready
call :trim_var SANDBOX_ID
call :trim_var DELEGATED_ID

echo [CHECK] SANDBOX_ID=[%SANDBOX_ID%] DELEGATED_ID=[%DELEGATED_ID%]
if "%SANDBOX_ID%"=="" (
    echo [ERREUR] SANDBOX_ID est vide.
    pause
    exit /b 1
)
if "%DELEGATED_ID%"=="" (
    echo [ERREUR] DELEGATED_ID est vide.
    pause
    exit /b 1
)

set "SBX_KEY="
set "SBX_SECRET="
set "SBX_TOKEN="

if "%SKIP_STS_ASSUME_ROLE%"=="1" (
    echo [INFO] SKIP_STS_ASSUME_ROLE=1 : conservation des identifiants locaux Floci pour le 2e deploiement.
    goto :after_assume_role
)

echo 1er assume-role sur %SANDBOX_ID% pour modifier OrganizationAccountAccessRole...
call :assume_role_env "arn:aws:iam::%SANDBOX_ID%:role/OrganizationAccountAccessRole" "prep-trust-policy" SBX_KEY SBX_SECRET SBX_TOKEN
if errorlevel 1 (
    echo [ATTENTION] Echec du 1er sts assume-role sur %SANDBOX_ID%. Repli sur les identifiants locaux Floci.
    call :reset_aws_env
    goto :after_assume_role
)

set "AWS_ACCESS_KEY_ID=%SBX_KEY%"
set "AWS_SECRET_ACCESS_KEY=%SBX_SECRET%"
if not "%SBX_TOKEN%"=="" (
    set "AWS_SESSION_TOKEN=%SBX_TOKEN%"
) else (
    set "AWS_SESSION_TOKEN="
)

set TRUST_POLICY_FILE=%TEMP%\sandbox-trust-policy.json
(
echo {
echo   "Version": "2012-10-17",
echo   "Statement": [
echo     {
echo       "Effect": "Allow",
echo       "Principal": {
echo         "AWS": "arn:aws:iam::%DELEGATED_ID%:root"
echo       },
echo       "Action": "sts:AssumeRole"
echo     }
echo   ]
echo }
) > "%TRUST_POLICY_FILE%"

echo Mise a jour de la trust policy de OrganizationAccountAccessRole sur %SANDBOX_ID% pour le compte delegue %DELEGATED_ID%...
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% iam update-assume-role-policy ^
    --role-name OrganizationAccountAccessRole ^
    --policy-document "file://%TRUST_POLICY_FILE%"
if errorlevel 1 (
    echo [ATTENTION] Echec ou non support de update-assume-role-policy sur OrganizationAccountAccessRole dans ce contexte Floci.
)
del /q "%TRUST_POLICY_FILE%" >nul 2>&1

call :reset_aws_env

echo 2e assume-role via le compte delegue %DELEGATED_ID% vers %SANDBOX_ID% pour le deploiement sandbox...
call :assume_role_env "arn:aws:iam::%DELEGATED_ID%:role/OrganizationAccountAccessRole" "delegated-session" DEL_KEY DEL_SECRET DEL_TOKEN
if errorlevel 1 (
    echo [ATTENTION] Echec du sts assume-role sur le compte delegue %DELEGATED_ID%. Repli sur les identifiants locaux Floci.
    call :reset_aws_env
    goto :after_assume_role
)

set "AWS_ACCESS_KEY_ID=%DEL_KEY%"
set "AWS_SECRET_ACCESS_KEY=%DEL_SECRET%"
if not "%DEL_TOKEN%"=="" (
    set "AWS_SESSION_TOKEN=%DEL_TOKEN%"
) else (
    set "AWS_SESSION_TOKEN="
)

call :assume_role_env "arn:aws:iam::%SANDBOX_ID%:role/OrganizationAccountAccessRole" "deploy-sandbox" SBX_KEY SBX_SECRET SBX_TOKEN
if errorlevel 1 (
    echo [ATTENTION] Echec du 2e sts assume-role sur %SANDBOX_ID%. Repli sur les identifiants locaux Floci.
    call :reset_aws_env
    goto :after_assume_role
)

set "AWS_ACCESS_KEY_ID=%SBX_KEY%"
set "AWS_SECRET_ACCESS_KEY=%SBX_SECRET%"
if not "%SBX_TOKEN%"=="" (
    set "AWS_SESSION_TOKEN=%SBX_TOKEN%"
) else (
    set "AWS_SESSION_TOKEN="
)

:after_assume_role
echo Identite active pour le 2e deploiement :
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% sts get-caller-identity

set CFN_STAGE_BUCKET=cfn-stage-%SANDBOX_ID%
set TEMPLATE_BASE_URL=http://localhost:%HOST_PORT%/%CFN_STAGE_BUCKET%/cfn

aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% s3 mb "s3://%CFN_STAGE_BUCKET%" >nul 2>&1
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% s3 cp "%~dp0stack-security-secrets.yaml" "s3://%CFN_STAGE_BUCKET%/cfn/stack-security-secrets.yaml"
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% s3 cp "%~dp0stack-network-vpc.yaml" "s3://%CFN_STAGE_BUCKET%/cfn/stack-network-vpc.yaml"
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% s3 cp "%~dp0stack-rag-async.yaml" "s3://%CFN_STAGE_BUCKET%/cfn/stack-rag-async.yaml"
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% s3 cp "%~dp0stack-buckets-compute.yaml" "s3://%CFN_STAGE_BUCKET%/cfn/stack-buckets-compute.yaml"
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% s3 cp "%~dp0stack-codedeploy-ecs.yaml" "s3://%CFN_STAGE_BUCKET%/cfn/stack-codedeploy-ecs.yaml"

echo 2e deploiement de %SANDBOX_TEMPLATE% dans le compte sandbox %SANDBOX_ID%...
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation deploy ^
    --stack-name %SANDBOX_STACK_NAME% ^
    --template-file "%SANDBOX_TEMPLATE%" ^
    --parameter-overrides ^
        "SandboxAccountIdParam=%SANDBOX_ID%" ^
        "DelegatedAccountIdParam=%DELEGATED_ID%" ^
        "EnvironmentTag=floci" ^
        "TemplateBaseUrl=%TEMPLATE_BASE_URL%" ^
        "OpenSearchAdminPassword=%ADMIN_PASS%" ^
        "OpenSearchReaderPassword=%READER_PASS%" ^
        "OpenSearchIndex=!OPENSEARCH_INDEX!" ^
    --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM

if errorlevel 1 (
    echo [ERREUR] Le 2e deploiement de %SANDBOX_TEMPLATE% dans %SANDBOX_ID% a echoue.
    aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation describe-stack-events ^
        --stack-name %SANDBOX_STACK_NAME% ^
        --query "StackEvents[?ResourceStatus=='CREATE_FAILED' || ResourceStatus=='UPDATE_FAILED'].[LogicalResourceId,ResourceStatusReason]" ^
        --output table
    goto :fail_sandbox
)

echo Outputs de %SANDBOX_STACK_NAME% :
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% cloudformation describe-stacks ^
    --stack-name %SANDBOX_STACK_NAME% ^
    --query "Stacks[0].Outputs" ^
    --output table

if not "%SBX_KEY%"=="" if not "%SBX_SECRET%"=="" (
    set "AWS_ACCESS_KEY_ID=%SBX_KEY%"
    set "AWS_SECRET_ACCESS_KEY=%SBX_SECRET%"
    if not "%SBX_TOKEN%"=="" (
        set "AWS_SESSION_TOKEN=%SBX_TOKEN%"
    ) else (
        set "AWS_SESSION_TOKEN="
    )
)

echo [INFO] Valeur active dans Secrets Manager (admin) :
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% secretsmanager get-secret-value ^
    --secret-id opensearch-rag-admin-credentials ^
    --query "SecretString" ^
    --output text
echo.

echo [INFO] Valeur active dans Secrets Manager (reader) :
aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% secretsmanager get-secret-value ^
    --secret-id opensearch-rag-reader-credentials ^
    --query "SecretString" ^
    --output text
echo.

echo [5/5] Preparation RAG, deploiement Lambda et invocation via setup-rag-mlops.bat...
if not exist "%RAG_SCRIPT%" (
    echo [ERREUR] Script introuvable : "%RAG_SCRIPT%"
    goto :fail_sandbox
)

if "%SYNC_CERTS_VOLUME%"=="1" if exist "%CERTS_DIR%" (
    call :sync_certs_volume "%CERTS_DIR%" "%OPENSEARCH_CERTS_VOL%"
    if errorlevel 1 (
        echo [ATTENTION] Synchronisation du volume %OPENSEARCH_CERTS_VOL% ignoree ou incomplete.
    )
)

call "%RAG_SCRIPT%" "%AWS_ENDPOINT_URL%"
if errorlevel 1 (
    echo [ERREUR] L'execution de setup-rag-mlops.bat a echoue.
    goto :fail_sandbox
)

set "TARGET_NET=%NETWORK_NAME%"
for /f "tokens=*" %%N in ('docker inspect -f "{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}" %CONTAINER_NAME% 2^>nul') do (
    for %%R in (%%N) do (
        echo %%R | findstr /i "vpc-" >nul 2>&1 && set "TARGET_NET=%%R"
    )
)

docker container inspect %OPENSEARCH_CONTAINER% >nul 2>&1
if not errorlevel 1 (
    docker network connect !TARGET_NET! %OPENSEARCH_CONTAINER% >nul 2>&1
    echo Rattachement de %OPENSEARCH_CONTAINER% au reseau !TARGET_NET! verifie.
) else (
    echo [ATTENTION] Conteneur %OPENSEARCH_CONTAINER% introuvable pour le rattachement reseau !TARGET_NET!.
)

if not exist "%STREAMLIT_SCRIPT%" (
    echo [ERREUR] Script introuvable : "%STREAMLIT_SCRIPT%"
    goto :fail_sandbox
)

set "FLOCI_ENDPOINT=%AWS_ENDPOINT_URL%"
set "AWS_DEFAULT_REGION=%AWS_REGION%"
call "%STREAMLIT_SCRIPT%"
if errorlevel 1 (
    echo [ERREUR] L'execution de %STREAMLIT_SCRIPT% a echoue.
    goto :fail_sandbox
)

goto :end_ok

:sync_certs_volume
setlocal EnableDelayedExpansion
set "_src=%~1"
set "_vol=%~2"
set "_tmp_ctr=certs-sync-%RANDOM%"

docker volume create "%_vol%" >nul 2>&1
if errorlevel 1 (
    endlocal
    exit /b 1
)

docker rm -f "%_tmp_ctr%" >nul 2>&1
docker create --name "%_tmp_ctr%" -v "%_vol%:/certs" alpine sh -c "sleep 5" >nul 2>&1
if errorlevel 1 (
    endlocal
    exit /b 1
)

for %%F in ("%_src%\*") do (
    docker cp "%%~fF" "%_tmp_ctr%:/certs/" >nul 2>&1
)

docker rm -f "%_tmp_ctr%" >nul 2>&1
echo [INFO] Certificats synchronises dans le volume %_vol%.
endlocal
exit /b 0

:assume_role_env
setlocal EnableDelayedExpansion
set "_role=%~1"
set "_session=%~2"
set "_out_key=%~3"
set "_out_sec=%~4"
set "_out_tok=%~5"

set "_k="
set "_s="
set "_t="
set "_raw_file=%TEMP%\sts-assume-%_session%-%RANDOM%.txt"

aws --endpoint-url=%AWS_ENDPOINT_URL% --region %AWS_REGION% sts assume-role ^
    --role-arn "%_role%" ^
    --role-session-name "%_session%" ^
    --query "Credentials.[AccessKeyId,SecretAccessKey,SessionToken]" ^
    --output text > "%_raw_file%" 2>&1
set "_rc=%errorlevel%"

for /f "usebackq tokens=1,2,3* delims=	 " %%I in ("%_raw_file%") do (
    if /i not "%%I"=="None" if /i not "%%J"=="None" if not "%%I"=="" if not "%%J"=="" (
        set "_k=%%I"
        set "_s=%%J"
        set "_t=%%K"
    )
)

if not "%_rc%"=="0" goto :assume_fail
if "!_k!"=="" goto :assume_fail
if "!_s!"=="" goto :assume_fail

del /q "%_raw_file%" >nul 2>&1
if /i "!_t!"=="None" set "_t="

endlocal & (
    set "%_out_key%=%_k%"
    set "%_out_sec%=%_s%"
    set "%_out_tok%=%_t%"
)
exit /b 0

:assume_fail
echo [DEBUG] sts assume-role (%_session%) rc=%_rc% - sortie brute :
type "%_raw_file%"
del /q "%_raw_file%" >nul 2>&1
endlocal
exit /b 1

:trim_var
setlocal EnableDelayedExpansion
set "_name=%~1"
call set "_val=%%%_name%%%"
for /f "tokens=* delims= 	" %%V in ("!_val!") do set "_val=%%V"
endlocal & set "%~1=%_val%"
exit /b 0

:generate_random_digits
setlocal EnableDelayedExpansion
set "_digits=%~1"
if "%_digits%"=="" set "_digits=5"
set "_out_var=%~2"
if "%_out_var%"=="" set "_out_var=RAND_DIGITS"

set "_ps=$n=[int]$env:_digits; if($n -lt 1){$n=5}; $rng=[System.Security.Cryptography.RandomNumberGenerator]::Create(); $buf=New-Object byte[] $n; $rng.GetBytes($buf); -join ($buf | ForEach-Object { [char](48 + ($_ %% 10)) })"

set "_val="
for /f "usebackq delims=" %%D in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "!_ps!" 2^>nul`) do (
    if not "%%D"=="" set "_val=%%D"
)

if "!_val!"=="" (
    endlocal
    exit /b 1
)

for /f "delims=" %%V in ("!_val!") do (
    endlocal
    set "%_out_var%=%%V"
)
exit /b 0

:generate_opensearch_password
setlocal EnableDelayedExpansion
set "_len=%~1"
if "%_len%"=="" set "_len=20"
set "_out_var=%~2"
if "%_out_var%"=="" set "_out_var=GEN_PASS"

set "_ps=$len=[int]$env:_len; if($len -lt 8){$len=8}; $u='ABCDEFGHJKLMNPQRSTUVWXYZ'; $l='abcdefghijkmnopqrstuvwxyz'; $d='23456789'; $s='_-@+'; $all=$u+$l+$d+$s; $rng=[System.Security.Cryptography.RandomNumberGenerator]::Create(); $buf=New-Object byte[] $len; $rng.GetBytes($buf); $chars=@($u[$buf[0]%%$u.Length],$l[$buf[1]%%$l.Length],$d[$buf[2]%%$d.Length],$s[$buf[3]%%$s.Length]); for($i=4;$i -lt $len;$i++){$chars+=$all[$buf[$i]%%$all.Length]}; $shuf=New-Object byte[] $chars.Count; $rng.GetBytes($shuf); for($i=$chars.Count-1;$i -gt 0;$i--){$j=$shuf[$i]%%($i+1); $t=$chars[$i]; $chars[$i]=$chars[$j]; $chars[$j]=$t}; (-join $chars)"

set "_pass="
for /f "usebackq delims=" %%P in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "!_ps!" 2^>nul`) do (
    if not "%%P"=="" set "_pass=%%P"
)

if "!_pass!"=="" (
    endlocal
    exit /b 1
)

for /f "delims=" %%V in ("!_pass!") do (
    endlocal
    set "%_out_var%=%%V"
)
exit /b 0

:reset_aws_env
set AWS_ACCESS_KEY_ID=000000000000
set AWS_SECRET_ACCESS_KEY=test
set AWS_SESSION_TOKEN=
exit /b 0

:fail_sandbox
call :reset_aws_env
pause
exit /b 1

:end_ok
call :reset_aws_env
echo [OK] Etapes 1/5 a 5/5 terminees avec succes sur %AWS_ENDPOINT_URL%.
pause
endlocal