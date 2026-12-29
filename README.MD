# README — Déploiement IaC & RAG MLOps sur Floci (`install_iac.zip`)

 
> **Note :** Ce dépôt est un **lab à tester sur Windows 11** (via `cmd.exe` ou PowerShell). Il s’appuie sur des scripts `.bat` d’automatisation locale et sur **Floci** (émulateur AWS).  
> **Évolution :** Ce projet est **vivant** et continuera d’évoluer ; il va recevoir de **nouvelles ressources** dans les mois prochains.

Ce dépôt regroupe une infrastructure AWS modulaire (CloudFormation, IAM multi-comptes, S3, VPC, Secrets Manager, ECS/ALB, Lambda, SNS, SQS, DLQ, journalisations, etc), un pipeline d’indexation/recherche RAG (OpenSearch + Ollama + Streamlit) et des scripts d’automatisation Windows (`.bat`) conçus pour tourner en local sur **Floci**.

---

## 1. À quoi ça sert

* **Déployer un environnement AWS émulé complet en local** : création des comptes d’organisation, chaînage STS `AssumeRole`, staging des templates CloudFormation dans S3 et déploiement des stacks réseau, sécurité, stockage, calcul et RAG.
* **Préparer et exposer un chatbot RAG** : téléchargement des modèles Ollama (`nomic-embed-text:v1.5`, `llama3.2:3b`), indexation de documents dans OpenSearch (`opensearch-rag`), sécurisation HTTPS/TLS et interface Streamlit (`py/streamlit/app.py`) avec recherche hybride/RRF et reranking optionnel.
* **Itérer sur l’application web** : construction d’image, mise à jour de Task Definition ECS et déploiement (avec repli automatique ECS si CodeDeploy n’est pas disponible).

---

## 2. Prérequis

* **Environnement de test** : **Windows** (lab prévu et testé sur Windows avec `cmd.exe` / PowerShell pour exécuter les scripts `.bat` ; Node.js + `tsx` si vous portez les scripts en TypeScript).
* **Docker** : moteur Docker actif (ex. Docker Desktop sur Windows), accès au socket Docker (monté dans Floci), registres/images accessibles (`floci/floci:latest`, `ollama/ollama:latest`, `opensearchproject/opensearch:2.17.1`, registre local `localhost:5100` si utilisé).
* **CLI & runtimes** :
  * AWS CLI v2 configuré avec endpoint local (ex. `http://localhost:4567`, région `us-east-1`, identifiants de test `000000000000` / `test`).
  * Python 3 + dépendances (`py/rag/requirements.txt`, `cryptography` pour l’extraction PEM dans `utils/https.bat`).
* **Ressources locales** : ports libres `4567` (Floci), `4501` (UI Floci), `11434` (Ollama), `9200` (OpenSearch), et espace disque suffisant pour les modèles et documents.

### Accès console Floci UI

* Console web : `http://localhost:4501/console/aws`

---

## 3. Diagramme de l’architecture des ressources déployées

```mermaid
flowchart TB
    subgraph Client["Poste local / Utilisateur"]
        Browser["Navigateur / CLI AWS / tsx"]
        FlociUI["Floci Console UI - http://localhost:4501/console/aws"]
        Streamlit["Streamlit App - py/streamlit/app.py"]
    end

    subgraph Floci["Floci - Emulateur AWS :4567"]
        Orga["Organizations et STS AssumeRole - accounts-floci.yaml"]
        CFN["CloudFormation Root et Stacks - template-root.yaml"]
        S3["S3 Buckets - RagBucket / CodeBucket / Templates"]
        Secrets["Secrets Manager et KMS - stack-security-secrets.yaml"]
        VPC["VPC, Subnets et S3 VPCE - stack-network-vpc.yaml"]
        ECS["ECS Service et ALB - stack-codedeploy-ecs.yaml"]
        CodeDeploy["CodeDeploy - non supporte / fallback ECS"]
        Lambda["Lambda RAG Processor - rag-proc.py"]
    end

    subgraph DataAI["Conteneurs locaux IA et Recherche"]
        Ollama["Ollama :11434 - nomic-embed-text:v1.5 / llama3.2:3b"]
        OpenSearch["OpenSearch HTTPS :9200 - opensearch-rag"]
        Docs["rag/docs - TXT / PDF / PPTX"]
    end

    Browser --> FlociUI
    Browser --> Streamlit
    Browser --> Floci
    CFN --> Orga
    CFN --> VPC
    CFN --> Secrets
    CFN --> S3
    CFN --> ECS
    CFN --> Lambda
    ECS -.-> CodeDeploy
    Docs --> Lambda
    Lambda --> OpenSearch
    Streamlit --> Ollama
    Streamlit --> OpenSearch
    Streamlit --> Secrets
```

---

## 4. Pourquoi le déploiement Blue/Green (CodeDeploy) ne fonctionne pas sur Floci

Dans l’exécution observée, le déploiement CodeDeploy échoue avec `ApplicationDoesNotExistException` après un échec/timeout de `get-deployment-group`, puis le script bascule en **fallback ECS** (`update-service` vers la révision `:2`).

Causes principales à vérifier sur Floci :

1. **Émulation incomplète ou non persistée de CodeDeploy** : l’API `codedeploy` peut ne pas être implémentée, ne pas créer/exposer l’application issue de `stack-codedeploy-ecs.yaml`, ou perdre l’état entre appels.
2. **Décalage de périmètre / contexte STS** : après un chaînage `AssumeRole` ou un endpoint différent, l’application CodeDeploy peut être invisible dans le compte/contexte actif.
3. **Contrôleur ECS incompatible avec un vrai Blue/Green** : la description du service indique `"deploymentController": { "type": "ECS" }` (rolling update natif), ce qui rend le repli `update-service` fonctionnel pour mettre à jour l’image, mais sans bascule trafic Blue/Green gérée par CodeDeploy.

---

## 5. Architecture & rôle de chaque fichier

### Racine et certificats
- `install_iac.bat` : point d’entrée d’installation/orchestration de l’archive
- `certs/` : répertoire de sortie des certificats PFX/PEM/CRT/KEY générés pour OpenSearch et l’ALB

### `cloudformation/`
- `deploy-root-floci.bat` : script principal (étapes 1/5 à 5/5) qui reset Docker/Ollama/Floci, tire les modèles, valide/déploie les stacks, gère l’`AssumeRole`, stage les templates dans S3 et lance RAG + Streamlit
- `accounts-floci.yaml` : création/configuration des comptes d’organisation Floci (sandbox / délégué)
- `template-root.yaml` : template racine orchestrant les sous-stacks via `TemplateBaseUrl`
- `stack-network-vpc.yaml` : VPC, subnets, tables de routage et S3 Gateway Endpoint
- `stack-security-secrets.yaml` : IAM, KMS et secrets (dont identifiants OpenSearch admin/reader)
- `stack-buckets-compute.yaml` : buckets S3 (`RagBucket`, `CodeBucket`, politiques VPCE/exceptions) et ressources de calcul
- `stack-rag-async.yaml` : briques asynchrones liées au pipeline RAG
- `stack-codedeploy-ecs.yaml` : ressources ECS/ALB et déclaration CodeDeploy associée

### `image/`
- `Dockerfile` : définition d’image conteneur
- `index.php` : page/endpoint PHP de test ou de bac à sable
- `build-and-run-streamlit.bat` : build et exécution locale de l’image Streamlit

### `py/rag/`
- `rag-proc.py` : traitement/chunking/indexation des documents RAG
- `requirements.txt` : dépendances Python du pipeline RAG
- `setup-rag-mlops.bat` : préparation RAG, déploiement/mise à jour Lambda et invocation

### `py/streamlit/`
- `app.py` : application Streamlit de chat RAG (connexion OpenSearch, recherche hybride/RRF, streaming Ollama, reranking optionnel)
- `assets/qr-code.png` : visuel QR code affiché dans le pied de page de l’app

### `rag/docs/`
- `hr_remote_policy.txt`, `product_spec_aerocore.txt`, `it_troubleshooting_guide.txt` : jeux de documents texte d’exemple
- `report.pdf`, `presentation.pptx`, `NSwitch_ImportantInformation_EUR_01.pdf` : documents binaires de test pour l’ingestion RAG

### `utils/`
- `assume-sandbox.bat` : helper d’obtention/export des identifiants STS assumés
- `updt_rag_proc_lambda.bat` : mise à jour du code de la Lambda de traitement RAG
- `https.bat` : récupération des secrets OpenSearch, génération/import ACM des certificats auto-signés, mise à jour du listener 443 ALB, relance d’`opensearch-rag` en HTTPS et création du rôle/utilisateur `rag_reader`
- `deploy-streamlit.bat` : déploiement standard du service Streamlit
- `import_rag_docs.bat` : import/ingestion des documents de `rag/docs/`
- `deploy-streamlit-bluegreen.bat` : tentative de déploiement CodeDeploy Blue/Green avec fallback ECS

---
 