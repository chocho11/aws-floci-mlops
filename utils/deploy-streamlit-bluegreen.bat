@echo off
setlocal EnableExtensions EnableDelayedExpansion

set "UTILS_DIR=%~dp0"
for %%I in ("%UTILS_DIR%..") do set "ROOT_DIR=%%~fI"

set "APP_DIR=%ROOT_DIR%\image"
set "BUILD_BAT=%APP_DIR%\build-and-run-streamlit.bat"

if "%FLOCI_ENDPOINT%"=="" set "FLOCI_ENDPOINT=http://localhost:4567"
if "%AWS_REGION%"=="" set "AWS_REGION=us-east-1"
if "%CFN_STACK_NAME%"=="" set "CFN_STACK_NAME=stack-mlops-sandbox"
set "REGISTRY_HOST=localhost:5100"
set "IMAGE_NAME=floci-web-streamlit"
set "ECS_CLUSTER=cluster-sandbox-php"
set "ECS_SERVICE=svc-floci-web-streamlit"
set "TASK_FAMILY=floci-web-streamlit"
set "CONTAINER_NAME=floci-web-streamlit"
set "CONTAINER_PORT=8501"
if "%CD_APP_NAME%"=="" set "CD_APP_NAME=app-floci-web-streamlit"
if "%CD_DG_NAME%"=="" set "CD_DG_NAME=dg-floci-web-streamlit"

set "EP_ARG="
if not "%FLOCI_ENDPOINT%"=="" set "EP_ARG=--endpoint-url=%FLOCI_ENDPOINT%"

:: Timeouts CLI pour eviter un blocage infini sur l'emulation CodeDeploy de Floci
if "%CD_CONNECT_TIMEOUT%"=="" set "CD_CONNECT_TIMEOUT=5"
if "%CD_READ_TIMEOUT%"=="" set "CD_READ_TIMEOUT=20"
if "%ALLOW_ECS_FALLBACK%"=="" set "ALLOW_ECS_FALLBACK=1"
if "%ECR_PUSH%"=="" set "ECR_PUSH=1"
if "%ALLOW_LOCAL_REGISTRY_FALLBACK%"=="" set "ALLOW_LOCAL_REGISTRY_FALLBACK=1"
if "%KEEP_DEBUG_FILES%"=="" set "KEEP_DEBUG_FILES=1"

:: Generation du tag horodate : YYYYMMDD-HHMMSS
for /f "usebackq delims=" %%T in (`powershell -NoProfile -Command "Get-Date -Format 'yyyyMMdd-HHmmss'"`) do set "IMAGE_TAG=%%T"
if "%IMAGE_TAG%"=="" goto err_timestamp

set "TD_RAW=%TEMP%\taskdef-raw-%IMAGE_TAG%.json"
set "TD_NEW=%TEMP%\taskdef-new-%IMAGE_TAG%.json"
set "APPSPEC_FILE=%TEMP%\appspec-%IMAGE_TAG%.yml"
set "REVISION_FILE=%TEMP%\cd-revision-%IMAGE_TAG%.json"

echo [1/6] Verification de "%BUILD_BAT%"...
if not exist "%BUILD_BAT%" goto err_no_bat

if not exist "%UTILS_DIR%assume-sandbox.bat" goto skip_assume
if "%AWS_SESSION_TOKEN%"=="" (
    echo [2/6] Chargement des identifiants sandbox via assume-sandbox.bat...
    call "%UTILS_DIR%assume-sandbox.bat"
    if errorlevel 1 goto err_assume
) else (
    echo [2/6] Identifiants de session deja presents, conservation de l'environnement courant...
)
goto after_assume

:skip_assume
echo [2/6] assume-sandbox.bat absent, poursuite avec l'environnement courant...

:after_assume
:: Resolution dynamique de l'URI ECR depuis Floci
set "ECR_URI="
if "%ECR_PUSH%"=="1" (
    echo [INFO] Resolution dynamique de l'URI ECR pour %IMAGE_NAME%...
    for /f "usebackq delims=" %%U in (`aws %EP_ARG% ecr describe-repositories --repository-names "%IMAGE_NAME%" --region "%AWS_REGION%" --query "repositories[0].repositoryUri" --output text --cli-connect-timeout %CD_CONNECT_TIMEOUT% --cli-read-timeout %CD_READ_TIMEOUT% 2^>nul`) do (
        if not "%%U"=="" if /i not "%%U"=="None" set "ECR_URI=%%U"
    )
)

if not "!ECR_URI!"=="" (
    set "FULL_IMAGE=!ECR_URI!:%IMAGE_TAG%"
    set "LATEST_IMAGE=!ECR_URI!:latest"
    echo [INFO] URI ECR resolue : !ECR_URI!
) else (
    if "%ECR_PUSH%"=="1" if not "%ALLOW_LOCAL_REGISTRY_FALLBACK%"=="1" goto err_no_ecr_uri
    echo [WARN] URI ECR introuvable, utilisation du registry local %REGISTRY_HOST%...
    set "FULL_IMAGE=%REGISTRY_HOST%/%IMAGE_NAME%:%IMAGE_TAG%"
    set "LATEST_IMAGE=%REGISTRY_HOST%/%IMAGE_NAME%:latest"
)

echo [INFO] Image cible : %FULL_IMAGE%

echo [3/6] Execution de build-and-run-streamlit.bat (build image + conteneur local)...
pushd "%APP_DIR%"
call "%BUILD_BAT%"
set "BUILD_EXIT=%errorlevel%"
popd
if not "%BUILD_EXIT%"=="0" goto err_build

echo [4/6] Tag et push de l'image...
docker image inspect "%IMAGE_NAME%:latest" >nul 2>&1
if errorlevel 1 goto err_no_local_image

if not "!ECR_URI!"=="" (
    for /f "usebackq delims=" %%P in (`aws %EP_ARG% ecr get-login-password --region "%AWS_REGION%" 2^>nul`) do (
        if not "%%P"=="" echo %%P| docker login --username AWS --password-stdin "!ECR_URI!" >nul 2>&1
    )
)

docker tag "%IMAGE_NAME%:latest" "%FULL_IMAGE%"
if errorlevel 1 goto err_tag

docker tag "%IMAGE_NAME%:latest" "%LATEST_IMAGE%"
if errorlevel 1 goto err_tag

docker push "%FULL_IMAGE%"
if !errorlevel! neq 0 (
    if "%ALLOW_LOCAL_REGISTRY_FALLBACK%"=="1" if not "!ECR_URI!"=="" (
        echo [WARN] Echec du push vers ECR Floci ^(!ECR_URI!^), repli sur %REGISTRY_HOST%...
        set "ECR_URI="
        set "FULL_IMAGE=%REGISTRY_HOST%/%IMAGE_NAME%:%IMAGE_TAG%"
        set "LATEST_IMAGE=%REGISTRY_HOST%/%IMAGE_NAME%:latest"
        docker tag "%IMAGE_NAME%:latest" "!FULL_IMAGE!" || goto err_tag
        docker tag "%IMAGE_NAME%:latest" "!LATEST_IMAGE!" || goto err_tag
        docker push "!FULL_IMAGE!" || goto err_push
        docker push "!LATEST_IMAGE!" || goto err_push
    ) else (
        goto err_push
    )
) else (
    docker push "%LATEST_IMAGE%"
    if errorlevel 1 goto err_push
)

echo [5/6] Creation d'une nouvelle revision de Task Definition (%TASK_FAMILY%)...
aws %EP_ARG% ecs describe-task-definition ^
    --task-definition %TASK_FAMILY% ^
    --region %AWS_REGION% ^
    --query "taskDefinition.{family:family,networkMode:networkMode,requiresCompatibilities:requiresCompatibilities,cpu:cpu,memory:memory,executionRoleArn:executionRoleArn,containerDefinitions:containerDefinitions}" ^
    --output json > "%TD_RAW%"
if errorlevel 1 goto err_describe_td

powershell -NoProfile -Command ^
    "$td = Get-Content -Raw '%TD_RAW%' | ConvertFrom-Json; " ^
    "foreach ($c in $td.containerDefinitions) { if ($c.name -eq '%CONTAINER_NAME%') { $c.image = '%FULL_IMAGE%' } }; " ^
    "[System.IO.File]::WriteAllText('%TD_NEW%', ($td | ConvertTo-Json -Depth 20))"
if errorlevel 1 goto err_patch_td

for /f "usebackq delims=" %%A in (`aws %EP_ARG% ecs register-task-definition --cli-input-json "file://%TD_NEW%" --region %AWS_REGION% --query "taskDefinition.taskDefinitionArn" --output text`) do set "NEW_TD_ARN=%%A"
if "%NEW_TD_ARN%"=="" goto err_register_td

echo [INFO] Nouvelle Task Definition enregistree : %NEW_TD_ARN%

echo [6/6] Resolution dynamique CodeDeploy depuis %CFN_STACK_NAME% et generation d'appspec.yml...
set "RESOLVED_APP="
set "RESOLVED_DG="

for /f "usebackq tokens=1,2 delims=	 " %%A in (`aws %EP_ARG% --region %AWS_REGION% cloudformation describe-stacks --stack-name "%CFN_STACK_NAME%" --query "Stacks[0].Outputs[?OutputKey=='CodeDeployApplicationName'].OutputValue" --output text --cli-connect-timeout %CD_CONNECT_TIMEOUT% --cli-read-timeout %CD_READ_TIMEOUT% 2^>nul`) do (
    if not "%%A"=="" if /i not "%%A"=="None" set "RESOLVED_APP=%%A"
)

for /f "usebackq tokens=1,2 delims=	 " %%A in (`aws %EP_ARG% --region %AWS_REGION% cloudformation describe-stacks --stack-name "%CFN_STACK_NAME%" --query "Stacks[0].Outputs[?OutputKey=='CodeDeployDeploymentGroupName'].OutputValue" --output text --cli-connect-timeout %CD_CONNECT_TIMEOUT% --cli-read-timeout %CD_READ_TIMEOUT% 2^>nul`) do (
    if not "%%A"=="" if /i not "%%A"=="None" set "RESOLVED_DG=%%A"
)

if not "!RESOLVED_APP!"=="" set "CD_APP_NAME=!RESOLVED_APP!"
if not "!RESOLVED_DG!"=="" set "CD_DG_NAME=!RESOLVED_DG!"

echo [INFO] CodeDeploy cible : !CD_APP_NAME! / !CD_DG_NAME!

(
echo version: 0.0
echo Resources:
echo   - TargetService:
echo       Type: AWS::ECS::Service
echo       Properties:
echo         TaskDefinition: %NEW_TD_ARN%
echo         LoadBalancerInfo:
echo           ContainerName: %CONTAINER_NAME%
echo           ContainerPort: %CONTAINER_PORT%
) > "%APPSPEC_FILE%"

powershell -NoProfile -Command ^
    "$content = [System.IO.File]::ReadAllText('%APPSPEC_FILE%'); " ^
    "$rev = @{ revisionType = 'AppSpecContent'; appSpecContent = @{ content = $content } }; " ^
    "[System.IO.File]::WriteAllText('%REVISION_FILE%', ($rev | ConvertTo-Json -Depth 10))"
if errorlevel 1 goto err_appspec

echo [INFO] Verification rapide du groupe CodeDeploy (%CD_APP_NAME% / %CD_DG_NAME%)...
aws %EP_ARG% deploy get-deployment-group ^
    --application-name "%CD_APP_NAME%" ^
    --deployment-group-name "%CD_DG_NAME%" ^
    --region %AWS_REGION% ^
    --cli-connect-timeout %CD_CONNECT_TIMEOUT% ^
    --cli-read-timeout %CD_READ_TIMEOUT% >nul 2>&1
if errorlevel 1 (
    echo [WARN] get-deployment-group en echec ou timeout sur Floci.
)

aws %EP_ARG% deploy create-deployment ^
    --application-name "%CD_APP_NAME%" ^
    --deployment-group-name "%CD_DG_NAME%" ^
    --revision "file://%REVISION_FILE%" ^
    --region %AWS_REGION% ^
    --cli-connect-timeout %CD_CONNECT_TIMEOUT% ^
    --cli-read-timeout %CD_READ_TIMEOUT%
if errorlevel 1 goto codedeploy_fallback

echo.
echo [SUCCES] Deploiement Blue/Green lance !
echo   - Image           : %FULL_IMAGE%
echo   - Task Definition : %NEW_TD_ARN%
echo   - App / DG        : %CD_APP_NAME% / %CD_DG_NAME%

goto cleanup_ok

:codedeploy_fallback
set "CD_EXIT=%errorlevel%"
echo [WARN] Echec ou timeout de deploy create-deployment (code %CD_EXIT%).
echo [INFO] Fichiers de diagnostic conserves :
echo   - %APPSPEC_FILE%
echo   - %REVISION_FILE%

if not "%ALLOW_ECS_FALLBACK%"=="1" goto err_codedeploy

echo [FALLBACK] Mise a jour directe du service ECS %ECS_SERVICE% vers %NEW_TD_ARN%...
aws %EP_ARG% ecs update-service ^
    --cluster "%ECS_CLUSTER%" ^
    --service "%ECS_SERVICE%" ^
    --task-definition "%NEW_TD_ARN%" ^
    --region %AWS_REGION% ^
    --cli-connect-timeout %CD_CONNECT_TIMEOUT% ^
    --cli-read-timeout %CD_READ_TIMEOUT%
if errorlevel 1 goto err_fallback

echo.
echo [SUCCES - FALLBACK ECS] Service %ECS_SERVICE% mis a jour vers %NEW_TD_ARN% !
echo   - Image           : %FULL_IMAGE%
echo   - Task Definition : %NEW_TD_ARN%
goto cleanup_partial

:cleanup_ok
del /q "%TD_RAW%" "%TD_NEW%" "%APPSPEC_FILE%" "%REVISION_FILE%" >nul 2>&1
endlocal
exit /b 0

:cleanup_partial
if not "%KEEP_DEBUG_FILES%"=="1" (
    del /q "%TD_RAW%" "%TD_NEW%" "%APPSPEC_FILE%" "%REVISION_FILE%" >nul 2>&1
)
endlocal
exit /b 0

:err_timestamp
echo [ERREUR] Impossible de generer le tag date+heure.
endlocal
exit /b 1

:err_no_bat
echo [ERREUR] Script introuvable : "%BUILD_BAT%".
endlocal
exit /b 1

:err_assume
echo [ERREUR] Echec de assume-sandbox.bat.
endlocal
exit /b 1

:err_no_ecr_uri
echo [ERREUR] Impossible de resoudre dynamiquement l'URI ECR pour %IMAGE_NAME%.
endlocal
exit /b 1

:err_build
echo [ERREUR] Echec de build-and-run-streamlit.bat (code %BUILD_EXIT%).
endlocal
exit /b %BUILD_EXIT%

:err_no_local_image
echo [ERREUR] Image locale %IMAGE_NAME%:latest introuvable apres le build.
endlocal
exit /b 1

:err_tag
echo [ERREUR] Echec du docker tag vers %FULL_IMAGE%.
endlocal
exit /b 1

:err_push
echo [ERREUR] Echec du docker push vers la cible d'image.
endlocal
exit /b 1

:err_describe_td
echo [ERREUR] Echec de describe-task-definition pour %TASK_FAMILY%.
endlocal
exit /b 1

:err_patch_td
echo [ERREUR] Echec de la mise a jour de l'image dans taskdef.json.
endlocal
exit /b 1

:err_register_td
echo [ERREUR] Echec de register-task-definition pour %TASK_FAMILY%.
endlocal
exit /b 1

:err_appspec
echo [ERREUR] Echec de la generation de appspec / revision JSON.
endlocal
exit /b 1

:err_codedeploy
echo [ERREUR] Echec de deploy create-deployment sur %CD_APP_NAME% / %CD_DG_NAME%.
endlocal
exit /b 1

:err_fallback
echo [ERREUR] Echec du repli ecs update-service sur %ECS_CLUSTER% / %ECS_SERVICE%.
endlocal
exit /b 1