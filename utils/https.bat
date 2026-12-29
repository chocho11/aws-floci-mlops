@echo off
setlocal enableextensions EnableDelayedExpansion

for %%I in ("%~dp0..\certs") do set "CERT_DIR=%%~fI"
set "ASSUME_BAT=%~dp0..\utils\assume-sandbox.bat"
set "ADMIN_SECRET_NAME=opensearch-rag-admin-credentials"
set "READER_SECRET_NAME=opensearch-rag-reader-credentials"
set "READER_USER=rag_reader"
set "IMAGE_NAME=opensearchproject/opensearch:2.17.1"
set "NETWORK_NAME=alterflocifortest0000-net"
set "CERTS_VOL=opensearch-certs-vol"
set "FLOCI_ENDPOINT=http://localhost:4567"
set "AWS_REGION=us-east-1"
set "ALB_NAME=alb-sandbox-php"
set "STREAMLIT_TG_NAME=tg-floci-web-streamlit"
set "ALB_DNS_NAME=localhost"
set "ALB_CERT_ARN="

if not defined OPENSEARCH_INDEX set "OPENSEARCH_INDEX="

if not exist "%CERT_DIR%" mkdir "%CERT_DIR%" || exit /b 1
cd /d "%CERT_DIR%" || exit /b 1

if "%AWS_SESSION_TOKEN%"=="" if exist "%ASSUME_BAT%" (
    call "%ASSUME_BAT%" >nul 2>&1
)

set "ADMIN_SECRET_STRING="
for /f "usebackq delims=" %%S in (`aws --endpoint-url=%FLOCI_ENDPOINT% secretsmanager get-secret-value --secret-id "%ADMIN_SECRET_NAME%" --region %AWS_REGION% --query "SecretString" --output text 2^>nul`) do (
    if not "%%S"=="" if /i not "%%S"=="None" set "ADMIN_SECRET_STRING=%%S"
)

set "READER_SECRET_STRING="
for /f "usebackq delims=" %%S in (`aws --endpoint-url=%FLOCI_ENDPOINT% secretsmanager get-secret-value --secret-id "%READER_SECRET_NAME%" --region %AWS_REGION% --query "SecretString" --output text 2^>nul`) do (
    if not "%%S"=="" if /i not "%%S"=="None" set "READER_SECRET_STRING=%%S"
)

set "SEC_ADMIN_PASS="
set "SEC_ADMIN_INDEX="
set "SEC_READER_USER="
set "SEC_READER_PASS="
set "SEC_READER_INDEX="

if defined ADMIN_SECRET_STRING (
    set "SEC_ADMIN_JSON=%TEMP%\https_admin_secret_read.json"
    > "!SEC_ADMIN_JSON!" echo !ADMIN_SECRET_STRING!
    for /f "usebackq delims=" %%V in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$j = Get-Content -Raw -Path '!SEC_ADMIN_JSON!' | ConvertFrom-Json; $ap = if ($j.admin_password) { $j.admin_password } elseif ($j.password) { $j.password } else { '' }; $ix = if ($j.index) { $j.index } else { '' }; '{0}|{1}' -f $ap, $ix" 2^>nul`) do (
        for /f "tokens=1-2 delims=|" %%A in ("%%V") do (
            set "SEC_ADMIN_PASS=%%A"
            set "SEC_ADMIN_INDEX=%%B"
        )
    )
    if exist "!SEC_ADMIN_JSON!" del /q "!SEC_ADMIN_JSON!" >nul 2>&1
)

if defined READER_SECRET_STRING (
    set "SEC_READER_JSON=%TEMP%\https_reader_secret_read.json"
    > "!SEC_READER_JSON!" echo !READER_SECRET_STRING!
    for /f "usebackq delims=" %%V in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$j = Get-Content -Raw -Path '!SEC_READER_JSON!' | ConvertFrom-Json; $ru = if ($j.reader_username) { $j.reader_username } elseif ($j.username) { $j.username } else { 'rag_reader' }; $rp = if ($j.reader_password) { $j.reader_password } elseif ($j.password) { $j.password } else { '' }; $ix = if ($j.index) { $j.index } else { '' }; '{0}|{1}|{2}' -f $ru, $rp, $ix" 2^>nul`) do (
        for /f "tokens=1-3 delims=|" %%A in ("%%V") do (
            set "SEC_READER_USER=%%A"
            set "SEC_READER_PASS=%%B"
            set "SEC_READER_INDEX=%%C"
        )
    )
    if exist "!SEC_READER_JSON!" del /q "!SEC_READER_JSON!" >nul 2>&1
)

if defined SEC_READER_USER set "READER_USER=!SEC_READER_USER!"

if "!OPENSEARCH_INDEX!"=="" (
    if defined SEC_READER_INDEX if not "!SEC_READER_INDEX!"=="" set "OPENSEARCH_INDEX=!SEC_READER_INDEX!"
)
if "!OPENSEARCH_INDEX!"=="" (
    if defined SEC_ADMIN_INDEX if not "!SEC_ADMIN_INDEX!"=="" set "OPENSEARCH_INDEX=!SEC_ADMIN_INDEX!"
)
if "!OPENSEARCH_INDEX!"=="" set "OPENSEARCH_INDEX=rag-hybrid-index"

set "ADMIN_PASS="
if defined SEC_ADMIN_PASS set "ADMIN_PASS=!SEC_ADMIN_PASS!"
if not defined ADMIN_PASS if defined OPENSEARCH_ADMIN_PASS set "ADMIN_PASS=%OPENSEARCH_ADMIN_PASS%"
if not defined ADMIN_PASS set "ADMIN_PASS=S3cur3_Floci#2026"

set "READER_PASS="
if defined SEC_READER_PASS set "READER_PASS=!SEC_READER_PASS!"
if not defined READER_PASS if defined OPENSEARCH_READER_PASS set "READER_PASS=%OPENSEARCH_READER_PASS%"
if not defined READER_PASS set "READER_PASS=R3ad_Rag#2026"

echo [INFO] Mots de passe OpenSearch charges pour admin et !READER_USER! (index : !OPENSEARCH_INDEX!).

for /f "usebackq delims=" %%D in (`aws --endpoint-url=%FLOCI_ENDPOINT% elbv2 describe-load-balancers --names %ALB_NAME% --region %AWS_REGION% --query "LoadBalancers[0].DNSName" --output text 2^>nul`) do (
    if not "%%D"=="" if /i not "%%D"=="None" set "ALB_DNS_NAME=%%D"
)
echo [INFO] ALB_DNS_NAME utilise : %ALB_DNS_NAME%

echo [1/6] Suppression des anciens certificats et generation des certificats auto-signes...
del /q "%CERT_DIR%\opensearch.pfx" "%CERT_DIR%\alb-selfsigned.pfx" "%CERT_DIR%\opensearch-cert.pem" "%CERT_DIR%\opensearch-key.pem" "%CERT_DIR%\alb-selfsigned.crt" "%CERT_DIR%\alb-selfsigned.key" >nul 2>&1
powershell -NoProfile -Command "Get-ChildItem Cert:\CurrentUser\My | Where-Object { ($_.Subject -match 'localhost|opensearch-rag|127\.0\.0\.1') -or ($_.DnsNameList.Unicode -match 'localhost|opensearch-rag|127\.0\.0\.1') } | Remove-Item -Force" >nul 2>&1

powershell -NoProfile -Command "$c = New-SelfSignedCertificate -DnsName @('localhost','opensearch-rag') -CertStoreLocation 'Cert:\CurrentUser\My' -KeyExportPolicy Exportable -KeySpec KeyExchange -NotAfter (Get-Date).AddDays(365); $p = ConvertTo-SecureString -String 'changeit' -Force -AsPlainText; Export-PfxCertificate -Cert $c -FilePath '%CERT_DIR%\opensearch.pfx' -Password $p | Out-Null"
if errorlevel 1 (
    echo [ERREUR] Echec lors de la generation du certificat PFX OpenSearch.
    exit /b 1
)

powershell -NoProfile -Command "$a = New-SelfSignedCertificate -DnsName @('%ALB_DNS_NAME%','localhost','127.0.0.1') -CertStoreLocation 'Cert:\CurrentUser\My' -KeyExportPolicy Exportable -KeySpec KeyExchange -NotAfter (Get-Date).AddDays(365); $p = ConvertTo-SecureString -String 'changeit' -Force -AsPlainText; Export-PfxCertificate -Cert $a -FilePath '%CERT_DIR%\alb-selfsigned.pfx' -Password $p | Out-Null"
if errorlevel 1 (
    echo [ERREUR] Echec lors de la generation du certificat PFX ALB.
    exit /b 1
)

dir "%CERT_DIR%\opensearch.pfx" "%CERT_DIR%\alb-selfsigned.pfx" || exit /b 1

echo [2/6] Verification / installation de cryptography...
python -c "import cryptography" >nul 2>&1
if errorlevel 1 (
    pip install cryptography || exit /b 1
)

echo [3/6] Extraction des fichiers PEM OpenSearch et ALB...
python -c "from cryptography.hazmat.primitives.serialization import pkcs12, Encoding, PrivateFormat, NoEncryption; pfx=open('opensearch.pfx','rb').read(); key,cert,_=pkcs12.load_key_and_certificates(pfx,b'changeit'); open('opensearch-key.pem','wb').write(key.private_bytes(Encoding.PEM,PrivateFormat.PKCS8,NoEncryption())); open('opensearch-cert.pem','wb').write(cert.public_bytes(Encoding.PEM))"
if errorlevel 1 (
    echo [ERREUR] Echec lors de l'extraction des fichiers PEM OpenSearch.
    exit /b 1
)

python -c "from cryptography.hazmat.primitives.serialization import pkcs12, Encoding, PrivateFormat, NoEncryption; pfx=open('alb-selfsigned.pfx','rb').read(); key,cert,_=pkcs12.load_key_and_certificates(pfx,b'changeit'); open('alb-selfsigned.key','wb').write(key.private_bytes(Encoding.PEM,PrivateFormat.PKCS8,NoEncryption())); open('alb-selfsigned.crt','wb').write(cert.public_bytes(Encoding.PEM))"
if errorlevel 1 (
    echo [ERREUR] Echec lors de l'extraction des fichiers PEM ALB.
    exit /b 1
)

dir "%CERT_DIR%\opensearch-cert.pem" "%CERT_DIR%\opensearch-key.pem" "%CERT_DIR%\alb-selfsigned.crt" "%CERT_DIR%\alb-selfsigned.key" || exit /b 1

echo [INFO] Import du certificat ALB dans ACM...
for /f "usebackq delims=" %%A in (`aws --endpoint-url=%FLOCI_ENDPOINT% acm import-certificate --certificate "fileb://%CERT_DIR%\alb-selfsigned.crt" --private-key "fileb://%CERT_DIR%\alb-selfsigned.key" --region %AWS_REGION% --query "CertificateArn" --output text 2^>nul`) do (
    if not "%%A"=="" if /i not "%%A"=="None" set "ALB_CERT_ARN=%%A"
)
if defined ALB_CERT_ARN (
    echo [INFO] ALB_CERT_ARN : %ALB_CERT_ARN%
) else (
    echo [WARN] Import ACM non effectue ou non supporte sur cet endpoint.
    goto :after_alb_443
)

echo [INFO] Mise a jour directe du listener HTTPS port 443 de %ALB_NAME%...
set "ALB_HELPER=%TEMP%\floci_alb_443.py"
if exist "%ALB_HELPER%" del /q "%ALB_HELPER%" >nul 2>&1

>>"%ALB_HELPER%" echo import os, subprocess, sys, json
>>"%ALB_HELPER%" echo ep = os.environ['FLOCI_ENDPOINT']
>>"%ALB_HELPER%" echo rg = os.environ['AWS_REGION']
>>"%ALB_HELPER%" echo alb_name = os.environ['ALB_NAME']
>>"%ALB_HELPER%" echo tg_name = os.environ['STREAMLIT_TG_NAME']
>>"%ALB_HELPER%" echo cert_arn = os.environ['ALB_CERT_ARN']
>>"%ALB_HELPER%" echo def run_aws(args):
>>"%ALB_HELPER%" echo     p = subprocess.run(['aws', '--endpoint-url', ep] + args + ['--region', rg, '--output', 'json'], capture_output=True, text=True)
>>"%ALB_HELPER%" echo     return p.returncode, p.stdout
>>"%ALB_HELPER%" echo rc, out = run_aws(['elbv2', 'describe-load-balancers', '--names', alb_name])
>>"%ALB_HELPER%" echo lbs = json.loads(out).get('LoadBalancers', []) if rc == 0 and out.strip() else []
>>"%ALB_HELPER%" echo rc2, out2 = run_aws(['elbv2', 'describe-target-groups', '--names', tg_name])
>>"%ALB_HELPER%" echo tgs = json.loads(out2).get('TargetGroups', []) if rc2 == 0 and out2.strip() else []
>>"%ALB_HELPER%" echo if not lbs or not tgs:
>>"%ALB_HELPER%" echo     print('[WARN] ALB ou TargetGroup introuvable pour le listener 443.')
>>"%ALB_HELPER%" echo     sys.exit(0)
>>"%ALB_HELPER%" echo alb_arn = lbs[0]['LoadBalancerArn']
>>"%ALB_HELPER%" echo tg_arn = tgs[0]['TargetGroupArn']
>>"%ALB_HELPER%" echo rc3, out3 = run_aws(['elbv2', 'describe-listeners', '--load-balancer-arn', alb_arn])
>>"%ALB_HELPER%" echo listeners = json.loads(out3).get('Listeners', []) if rc3 == 0 and out3.strip() else []
>>"%ALB_HELPER%" echo l443 = next((x['ListenerArn'] for x in listeners if x.get('Port') == 443), None)
>>"%ALB_HELPER%" echo base = ['elbv2', 'modify-listener', '--listener-arn', l443] if l443 else ['elbv2', 'create-listener', '--load-balancer-arn', alb_arn]
>>"%ALB_HELPER%" echo rc4, out4 = run_aws(base + ['--protocol', 'HTTPS', '--port', '443', '--certificates', f'CertificateArn={cert_arn}', '--default-actions', f'Type=forward,TargetGroupArn={tg_arn}'])
>>"%ALB_HELPER%" echo print('[INFO] Listener 443 mis a jour.' if rc4 == 0 else '[WARN] Echec mise a jour listener 443.')

python "%ALB_HELPER%"
if exist "%ALB_HELPER%" del /q "%ALB_HELPER%" >nul 2>&1

:after_alb_443
echo [4/6] Suppression de opensearch-rag et de ses volumes puis lancement...
docker rm -f -v opensearch-rag >nul 2>&1

docker volume rm -f %CERTS_VOL% >nul 2>&1
docker volume create %CERTS_VOL% >nul 2>&1
if errorlevel 1 (
    echo [ERREUR] Impossible de creer le volume %CERTS_VOL%.
    exit /b 1
)

set "TMP_CERTS_CTR=certs-seed-%RANDOM%"
docker create --name "%TMP_CERTS_CTR%" -v %CERTS_VOL%:/certs %IMAGE_NAME% sh -c "true" >nul 2>&1
if errorlevel 1 (
    docker run --rm --entrypoint "" -v %CERTS_VOL%:/certs %IMAGE_NAME% true >nul 2>&1
)
docker cp "%CERT_DIR%\opensearch-cert.pem" "%TMP_CERTS_CTR%:/certs/opensearch-cert.pem" >nul 2>&1
docker cp "%CERT_DIR%\opensearch-key.pem" "%TMP_CERTS_CTR%:/certs/opensearch-key.pem" >nul 2>&1
docker cp "%CERT_DIR%\opensearch.pfx" "%TMP_CERTS_CTR%:/certs/opensearch.pfx" >nul 2>&1
docker rm -f "%TMP_CERTS_CTR%" >nul 2>&1

docker run -d --name opensearch-rag -p 9200:9200 ^
    -e "discovery.type=single-node" ^
    -e "OPENSEARCH_INITIAL_ADMIN_PASSWORD=!ADMIN_PASS!" ^
    -e "plugins.security.ssl.http.enabled=true" ^
    -e "plugins.security.ssl.http.pemcert_filepath=/usr/share/opensearch/config/certs/opensearch-cert.pem" ^
    -e "plugins.security.ssl.http.pemkey_filepath=/usr/share/opensearch/config/certs/opensearch-key.pem" ^
    -e "plugins.security.ssl.http.pemtrustedcas_filepath=/usr/share/opensearch/config/certs/opensearch-cert.pem" ^
    -v %CERTS_VOL%:/usr/share/opensearch/config/certs:ro ^
    %IMAGE_NAME%
if errorlevel 1 (
    echo [ERREUR] Echec au lancement de docker run.
    exit /b 1
)

docker network inspect %NETWORK_NAME% >nul 2>&1
if errorlevel 1 (
    docker network create %NETWORK_NAME% >nul 2>&1
)
docker network inspect %NETWORK_NAME% --format "{{range $k,$v := .Containers}}{{$v.Name}} {{end}}" | findstr /i /c:"opensearch-rag" >nul 2>&1
if errorlevel 1 (
    docker network connect %NETWORK_NAME% opensearch-rag
    if errorlevel 1 (
        echo [ERREUR] Impossible de rattacher opensearch-rag au reseau %NETWORK_NAME%.
        exit /b 1
    )
)

echo [5/6] Attente OpenSearch et [6/6] Creation du role et de l'utilisateur...
set "PY_HELPER=%TEMP%\opensearch_https_setup.py"
if exist "%PY_HELPER%" del /q "%PY_HELPER%" >nul 2>&1

>>"%PY_HELPER%" echo import os, sys, time, json, base64, urllib3
>>"%PY_HELPER%" echo urllib3.disable_warnings()
>>"%PY_HELPER%" echo http = urllib3.PoolManager(cert_reqs='CERT_NONE', retries=False)
>>"%PY_HELPER%" echo admin_pass = os.environ['ADMIN_PASS']
>>"%PY_HELPER%" echo reader_user = os.environ['READER_USER']
>>"%PY_HELPER%" echo reader_pass = os.environ['READER_PASS']
>>"%PY_HELPER%" echo index_name = os.environ.get('OPENSEARCH_INDEX', 'rag-hybrid-index').strip() or 'rag-hybrid-index'
>>"%PY_HELPER%" echo auth = base64.b64encode(('admin:' + admin_pass).encode()).decode()
>>"%PY_HELPER%" echo hdrs = {'Authorization': 'Basic ' + auth, 'Content-Type': 'application/json'}
>>"%PY_HELPER%" echo deadline = time.time() + 180
>>"%PY_HELPER%" echo ready = False
>>"%PY_HELPER%" echo while time.time() ^< deadline:
>>"%PY_HELPER%" echo     try:
>>"%PY_HELPER%" echo         r1 = http.request('GET', 'https://127.0.0.1:9200/_cluster/health', headers=hdrs, timeout=5.0)
>>"%PY_HELPER%" echo         if r1.status == 200:
>>"%PY_HELPER%" echo             r2 = http.request('GET', 'https://127.0.0.1:9200/_plugins/_security/api/roles', headers=hdrs, timeout=5.0)
>>"%PY_HELPER%" echo             if r2.status == 200:
>>"%PY_HELPER%" echo                 ready = True
>>"%PY_HELPER%" echo                 break
>>"%PY_HELPER%" echo     except Exception:
>>"%PY_HELPER%" echo         pass
>>"%PY_HELPER%" echo     time.sleep(3)
>>"%PY_HELPER%" echo if not ready:
>>"%PY_HELPER%" echo     print('Timeout: OpenSearch ou API Security non pret apres 180s.')
>>"%PY_HELPER%" echo     sys.exit(1)
>>"%PY_HELPER%" echo print('OpenSearch et API Security prets.')
>>"%PY_HELPER%" echo allowed = ['read', 'search', 'indices:data/read*', 'indices:data/read/msearch', 'indices:data/read/knn*', 'indices:monitor/stats*', 'indices:monitor/mappings/get', 'indices:monitor/settings/get']
>>"%PY_HELPER%" echo role_body = json.dumps({'cluster_permissions': ['cluster:monitor/health'], 'index_permissions': [{'index_patterns': [index_name], 'allowed_actions': allowed}]})
>>"%PY_HELPER%" echo r_role = http.request('PUT', 'https://127.0.0.1:9200/_plugins/_security/api/roles/rag_reader_role', body=role_body, headers=hdrs, timeout=10.0)
>>"%PY_HELPER%" echo print('role:', r_role.status, r_role.data.decode())
>>"%PY_HELPER%" echo if r_role.status not in (200, 201):
>>"%PY_HELPER%" echo     sys.exit(1)
>>"%PY_HELPER%" echo user_body = json.dumps({'password': reader_pass, 'opendistro_security_roles': ['rag_reader_role']})
>>"%PY_HELPER%" echo r_user = http.request('PUT', 'https://127.0.0.1:9200/_plugins/_security/api/internalusers/' + reader_user, body=user_body, headers=hdrs, timeout=10.0)
>>"%PY_HELPER%" echo print('user:', r_user.status, r_user.data.decode())
>>"%PY_HELPER%" echo if r_user.status not in (200, 201):
>>"%PY_HELPER%" echo     sys.exit(1)

python "%PY_HELPER%"
set "PY_RC=%ERRORLEVEL%"
if exist "%PY_HELPER%" del /q "%PY_HELPER%" >nul 2>&1
if not "%PY_RC%"=="0" (
    docker logs opensearch-rag --tail 30
    exit /b %PY_RC%
)

docker ps --filter "name=opensearch-rag" || exit /b 1

endlocal
exit /b 0