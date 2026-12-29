@echo off
chcp 1252 >nul

set "AWS_ACCESS_KEY_ID=000000000000"
set "AWS_SECRET_ACCESS_KEY=test"
set "AWS_SESSION_TOKEN="
set "AWS_SECURITY_TOKEN="

set "AWS_REGION=us-east-1"
set "AWS_DEFAULT_REGION=us-east-1"

set "FLOCI_ENDPOINT=http://localhost:4567"
if not "%~1"=="" set "FLOCI_ENDPOINT=%~1"

set "DELEGATE_NAME=floci-delegated-account"
set "SANDBOX_NAME=floci-sandbox-account"
set "ROLE_NAME=OrganizationAccountAccessRole"
if not "%~2"=="" set "ROLE_NAME=%~2"

set "TMP_CMD=%TEMP%\switch_sbx_%RANDOM%.cmd"

python -c "import os, subprocess, json; ep=os.environ.get('FLOCI_ENDPOINT','http://localhost:4567'); reg=os.environ.get('AWS_REGION','us-east-1'); dname=os.environ.get('DELEGATE_NAME','floci-delegated-account'); sname=os.environ.get('SANDBOX_NAME','floci-sandbox-account'); rname=os.environ.get('ROLE_NAME','OrganizationAccountAccessRole'); out=os.environ.get('TMP_CMD',''); accts=json.loads(subprocess.check_output(['aws',f'--endpoint-url={ep}','--region',reg,'organizations','list-accounts','--output','json'],text=True)).get('Accounts',[]); by_name={a.get('Name','').strip():a.get('Id','').strip() for a in accts}; did=by_name.get(dname,''); sid=by_name.get(sname,''); assert did,f'Compte introuvable: {dname}'; assert sid,f'Compte introuvable: {sname}'; d_creds=json.loads(subprocess.check_output(['aws',f'--endpoint-url={ep}','--region',reg,'sts','assume-role','--role-arn',f'arn:aws:iam::{did}:role/{rname}','--role-session-name','step-delegate','--output','json'],text=True))['Credentials']; env=os.environ.copy(); env.update({'AWS_ACCESS_KEY_ID':d_creds['AccessKeyId'],'AWS_SECRET_ACCESS_KEY':d_creds['SecretAccessKey'],'AWS_SESSION_TOKEN':d_creds['SessionToken'],'AWS_REGION':reg,'AWS_DEFAULT_REGION':reg}); s_creds=json.loads(subprocess.check_output(['aws',f'--endpoint-url={ep}','--region',reg,'sts','assume-role','--role-arn',f'arn:aws:iam::{sid}:role/{rname}','--role-session-name','delegate-to-sandbox','--output','json'],env=env,text=True))['Credentials']; open(out,'w',encoding='ascii').write(f\"set AWS_ACCESS_KEY_ID={s_creds['AccessKeyId']}\nset AWS_SECRET_ACCESS_KEY={s_creds['SecretAccessKey']}\nset AWS_SESSION_TOKEN={s_creds['SessionToken']}\nset AWS_ENDPOINT_URL={ep}\nset AWS_REGION={reg}\nset AWS_DEFAULT_REGION={reg}\nset DELEGATE_ID={did}\nset SANDBOX_ID={sid}\n\")"
if errorlevel 1 (
    if exist "%TMP_CMD%" del /q "%TMP_CMD%" >nul 2>&1
    echo [ERREUR] Echec de la resolution des comptes ou de l'assume-role.
    exit /b 1
)

call "%TMP_CMD%"
del /q "%TMP_CMD%" >nul 2>&1

echo [OK] Connecte via %DELEGATE_NAME% (%DELEGATE_ID%) vers %SANDBOX_NAME% (%SANDBOX_ID%) :
aws --endpoint-url=%FLOCI_ENDPOINT% --region %AWS_REGION% sts get-caller-identity
exit /b 0