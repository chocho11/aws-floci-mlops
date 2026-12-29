@echo off
setlocal

set "UTILS_DIR=%~dp0"
for %%I in ("%UTILS_DIR%..") do set "ROOT_DIR=%%~fI"

set "APP_DIR=%ROOT_DIR%\image"
set "BUILD_BAT=%APP_DIR%\build-and-run-streamlit.bat"

set "FLOCI_ENDPOINT=http://localhost:4567"
set "AWS_REGION=us-east-1"
set "REGISTRY_HOST=localhost:5100"
set "IMAGE_NAME=floci-web-streamlit"
set "IMAGE_TAG=latest"
set "FULL_IMAGE=%REGISTRY_HOST%/%IMAGE_NAME%:%IMAGE_TAG%"
set "ECS_CLUSTER=cluster-sandbox-php"
set "ECS_SERVICE=svc-floci-web-streamlit"

echo [1/5] Verification de "%BUILD_BAT%"...
if not exist "%BUILD_BAT%" goto err_no_bat

if not exist "%UTILS_DIR%assume-sandbox.bat" goto skip_assume
echo [2/5] Chargement des identifiants sandbox via assume-sandbox.bat...
call "%UTILS_DIR%assume-sandbox.bat"
if errorlevel 1 goto err_assume
goto after_assume

:skip_assume
echo [2/5] assume-sandbox.bat absent, poursuite avec l'environnement courant...

:after_assume
echo [3/5] Execution du script de build "%BUILD_BAT%"...
pushd "%APP_DIR%"
call "%BUILD_BAT%"
set "BUILD_EXIT=%errorlevel%"
popd
if not "%BUILD_EXIT%"=="0" goto err_build

docker image inspect "%IMAGE_NAME%:%IMAGE_TAG%" >nul 2>&1
if errorlevel 1 goto push_step
docker tag "%IMAGE_NAME%:%IMAGE_TAG%" "%FULL_IMAGE%"
if errorlevel 1 goto err_tag

:push_step
echo [4/5] Push de l'image vers le registre local %REGISTRY_HOST%...
docker push "%FULL_IMAGE%"
if errorlevel 1 goto err_push

echo [5/5] Declenchement du deploiement rolling ECS (%ECS_SERVICE% sur %ECS_CLUSTER%)...
aws --endpoint-url=%FLOCI_ENDPOINT% ecs update-service --cluster %ECS_CLUSTER% --service %ECS_SERVICE% --force-new-deployment --region %AWS_REGION%
if errorlevel 1 goto err_ecs

echo.
echo [SUCCES] Pipeline termine : %FULL_IMAGE% pousse et deploiement rolling lance.
endlocal
exit /b 0

:err_no_bat
echo [ERREUR] Script introuvable : "%BUILD_BAT%".
endlocal
exit /b 1

:err_assume
echo [ERREUR] Echec de assume-sandbox.bat.
endlocal
exit /b 1

:err_build
echo [ERREUR] Echec de build-and-run-streamlit.bat (code %BUILD_EXIT%).
endlocal
exit /b %BUILD_EXIT%

:err_tag
echo [ERREUR] Echec du docker tag vers %FULL_IMAGE%.
endlocal
exit /b 1

:err_push
echo [ERREUR] Echec du docker push vers %FULL_IMAGE%.
endlocal
exit /b 1

:err_ecs
echo [ERREUR] Echec de la mise a jour du service ECS %ECS_SERVICE%.
endlocal
exit /b 1