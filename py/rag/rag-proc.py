import io
import json
import os
import time
import urllib.error
import urllib.request
from urllib.parse import unquote_plus, urlparse

import boto3
from botocore.exceptions import ClientError
from opensearchpy import OpenSearch, RequestsHttpConnection, helpers
from opensearchpy.exceptions import ConnectionTimeout, NotFoundError, RequestError
from pypdf import PdfReader
from pypdf.errors import PdfReadError

# --- 1. CONFIGURATION (LOCAL VS LAMBDA / CLOUDFORMATION) ---
IS_LOCAL = os.environ.get("IS_LOCAL", "false").lower() in ("1", "true", "yes")
EMBEDDING_PROVIDER = os.environ.get("EMBEDDING_PROVIDER", "ollama").lower()  # "ollama" ou "bedrock"

ENDPOINT_URL = os.environ.get(
    "AWS_ENDPOINT_URL",
    "http://host.docker.internal:4566" if IS_LOCAL else None,
)
AWS_REGION = os.environ.get("AWS_REGION", "us-east-1")
AWS_ACCESS_KEY_ID = os.environ.get("AWS_ACCESS_KEY_ID", "test" if IS_LOCAL else None)
AWS_SECRET_ACCESS_KEY = os.environ.get("AWS_SECRET_ACCESS_KEY", "test" if IS_LOCAL else None)

BUCKET_NAME = (
    os.environ.get("RAG_BUCKET")
    or os.environ.get("BUCKET_NAME")
    or "bucket-rag"
)
RAG_QUEUE_URL = os.environ.get("RAG_QUEUE_URL", "").strip()
CHECKPOINT_TABLE_NAME = os.environ.get("CHECKPOINT_TABLE_NAME", "rag-ingestion-checkpoints").strip()
CHECKPOINT_TTL_DAYS = int(os.environ.get("CHECKPOINT_TTL_DAYS", "30"))
MAX_CHUNKS_PER_INVOCATION = int(os.environ.get("MAX_CHUNKS_PER_INVOCATION", "150"))
EMBED_BATCH_SIZE = int(os.environ.get("EMBED_BATCH_SIZE", "16"))
TIME_BUDGET_MARGIN_MS = int(os.environ.get("TIME_BUDGET_MARGIN_MS", "25000"))

QUARANTINE_PREFIX = os.environ.get("QUARANTINE_PREFIX", "quarantine/").strip("/")
ALLOWED_DOC_PREFIX = os.environ.get("ALLOWED_DOC_PREFIX", "docs/").strip("/")
SECRET_CACHE_TTL_SECONDS = int(os.environ.get("SECRET_CACHE_TTL_SECONDS", "300"))

ENV_INDEX_NAME = (
    os.environ.get("OPENSEARCH_INDEX")
    or os.environ.get("INDEX_NAME")
    or ""
).strip()
DEFAULT_INDEX_NAME = ENV_INDEX_NAME or "rag-hybrid-index"

OPENSEARCH_SECRET_ARN = os.environ.get("OPENSEARCH_SECRET_ARN")
OPENSEARCH_ADMIN_SECRET_ARN = (
    os.environ.get("OPENSEARCH_ADMIN_SECRET_ARN") or OPENSEARCH_SECRET_ARN
)
OPENSEARCH_READER_SECRET_ARN = os.environ.get("OPENSEARCH_READER_SECRET_ARN")
FAILURE_TOPIC_ARN = os.environ.get("FAILURE_TOPIC_ARN")

OLLAMA_URL = os.environ.get("OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
OLLAMA_EMBED_MODEL = os.environ.get("OLLAMA_EMBED_MODEL", "nomic-embed-text:v1.5").strip()
OLLAMA_TIMEOUT_SECONDS = int(os.environ.get("OLLAMA_TIMEOUT_SECONDS", "30"))
OLLAMA_RETRIES = int(os.environ.get("OLLAMA_RETRIES", "2"))
VECTOR_DIMENSION = int(os.environ.get("VECTOR_DIMENSION", "768"))

PARENT_MAX_CHARS = int(os.environ.get("HIERARCHICAL_PARENT_MAX_CHARS", "1200"))
CHILD_MAX_CHARS = int(os.environ.get("HIERARCHICAL_CHILD_MAX_CHARS", "600"))
CHILD_OVERLAP_CHARS = int(os.environ.get("HIERARCHICAL_CHILD_OVERLAP_CHARS", "60"))

PERMANENT_PARSE_ERRORS = (json.JSONDecodeError, UnicodeDecodeError, PdfReadError, ValueError)

raw_os_endpoint = os.environ.get("OPENSEARCH_ENDPOINT")
if raw_os_endpoint:
    parsed_os = urlparse(
        raw_os_endpoint if "://" in raw_os_endpoint else f"http://{raw_os_endpoint}"
    )
    OPENSEARCH_HOST = parsed_os.hostname or "localhost"
    OPENSEARCH_PORT = parsed_os.port or (443 if parsed_os.scheme == "https" else 9400)
    default_ssl = "true" if parsed_os.scheme == "https" else "false"
else:
    OPENSEARCH_HOST = os.environ.get(
        "OPENSEARCH_HOST",
        "localhost" if IS_LOCAL else "host.docker.internal",
    )
    OPENSEARCH_PORT = int(os.environ.get("OPENSEARCH_PORT", "9400"))
    default_ssl = "false"

OPENSEARCH_USE_SSL = os.environ.get("OPENSEARCH_USE_SSL", default_ssl).lower() in (
    "1",
    "true",
    "yes",
)
OPENSEARCH_VERIFY_CERTS = os.environ.get("OPENSEARCH_VERIFY_CERTS", "false").lower() in (
    "1",
    "true",
    "yes",
)
OPENSEARCH_TIMEOUT_SECONDS = int(os.environ.get("OPENSEARCH_TIMEOUT_SECONDS", "60"))
OPENSEARCH_MAX_RETRIES = int(os.environ.get("OPENSEARCH_MAX_RETRIES", "3"))
OPENSEARCH_BULK_SIZE = int(os.environ.get("OPENSEARCH_BULK_SIZE", "100"))
OPENSEARCH_USER = os.environ.get("OPENSEARCH_USER")
OPENSEARCH_PASSWORD = os.environ.get("OPENSEARCH_PASSWORD")
OPENSEARCH_READER_USER = os.environ.get("OPENSEARCH_READER_USER")
OPENSEARCH_READER_PASSWORD = os.environ.get("OPENSEARCH_READER_PASSWORD")

_SECRET_CACHE: dict[str, tuple[float, dict]] = {}


def _load_secret_json(secrets_client, secret_id: str) -> dict:
    resp = secrets_client.get_secret_value(SecretId=secret_id)
    raw = resp.get("SecretString") or "{}"
    data = json.loads(raw)
    return data if isinstance(data, dict) else {}


def load_secret_cached(secrets_client, secret_id: str, force_refresh: bool = False) -> dict:
    now = time.monotonic()
    cached = _SECRET_CACHE.get(secret_id)
    if cached and not force_refresh:
        expires_at, data = cached
        if now < expires_at:
            return data
    data = _load_secret_json(secrets_client, secret_id)
    _SECRET_CACHE[secret_id] = (now + SECRET_CACHE_TTL_SECONDS, data)
    return data


# --- 2. AWS & OPENSEARCH CLIENT INITIALIZATION ---
boto_kwargs = {"region_name": AWS_REGION}
if ENDPOINT_URL:
    boto_kwargs["endpoint_url"] = ENDPOINT_URL
if AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY:
    boto_kwargs["aws_access_key_id"] = AWS_ACCESS_KEY_ID
    boto_kwargs["aws_secret_access_key"] = AWS_SECRET_ACCESS_KEY

s3_client = boto3.client("s3", **boto_kwargs)
sns_client = boto3.client("sns", **boto_kwargs)
sqs_client = boto3.client("sqs", **boto_kwargs)
dynamodb_client = boto3.client("dynamodb", **boto_kwargs)

secrets_client = None
if (
    ((not OPENSEARCH_USER or not OPENSEARCH_PASSWORD) and OPENSEARCH_ADMIN_SECRET_ARN)
    or (
        (not OPENSEARCH_READER_USER or not OPENSEARCH_READER_PASSWORD)
        and OPENSEARCH_READER_SECRET_ARN
    )
    or (not ENV_INDEX_NAME and (OPENSEARCH_ADMIN_SECRET_ARN or OPENSEARCH_READER_SECRET_ARN))
):
    secrets_client = boto3.client("secretsmanager", **boto_kwargs)

secret_index_name = ""

if OPENSEARCH_ADMIN_SECRET_ARN and secrets_client:
    try:
        admin_data = load_secret_cached(secrets_client, OPENSEARCH_ADMIN_SECRET_ARN)
        if not OPENSEARCH_USER:
            OPENSEARCH_USER = admin_data.get("admin_username") or admin_data.get("username")
        if not OPENSEARCH_PASSWORD:
            OPENSEARCH_PASSWORD = admin_data.get("admin_password") or admin_data.get("password")
        if not secret_index_name:
            secret_index_name = str(admin_data.get("index") or "").strip()
    except Exception as sec_exc:
        print(f"[WARN] Secret admin OpenSearch illisible: {type(sec_exc).__name__}: {sec_exc}")

if OPENSEARCH_READER_SECRET_ARN and secrets_client:
    try:
        reader_data = load_secret_cached(secrets_client, OPENSEARCH_READER_SECRET_ARN)
        if not OPENSEARCH_READER_USER:
            OPENSEARCH_READER_USER = reader_data.get("reader_username") or reader_data.get("username")
        if not OPENSEARCH_READER_PASSWORD:
            OPENSEARCH_READER_PASSWORD = reader_data.get("reader_password") or reader_data.get("password")
        if not secret_index_name:
            secret_index_name = str(reader_data.get("index") or "").strip()
    except Exception as reader_exc:
        print(f"[WARN] Secret reader OpenSearch illisible: {type(reader_exc).__name__}: {reader_exc}")

INDEX_NAME = ENV_INDEX_NAME or secret_index_name or DEFAULT_INDEX_NAME

bedrock_client = None
if EMBEDDING_PROVIDER == "bedrock":
    bedrock_client = boto3.client("bedrock-runtime", **boto_kwargs)

admin_http_auth = (
    (OPENSEARCH_USER, OPENSEARCH_PASSWORD)
    if (OPENSEARCH_USER and OPENSEARCH_PASSWORD)
    else None
)

opensearch_client = OpenSearch(
    hosts=[{"host": OPENSEARCH_HOST, "port": OPENSEARCH_PORT}],
    http_auth=admin_http_auth,
    use_ssl=OPENSEARCH_USE_SSL,
    verify_certs=OPENSEARCH_VERIFY_CERTS,
    connection_class=RequestsHttpConnection,
    timeout=OPENSEARCH_TIMEOUT_SECONDS,
    max_retries=OPENSEARCH_MAX_RETRIES,
    retry_on_timeout=True,
)


def _extract_file_name(file_key: str) -> str:
    cleaned = (file_key or "").rstrip("/")
    if not cleaned:
        return "unknown"
    return os.path.basename(cleaned) or cleaned


def notify_conversion_failure(
    file_key: str,
    exc: Exception,
    bucket_name: str = BUCKET_NAME,
    stage: str = "conversion_indexing",
    message_id: str = "",
) -> None:
    error_type = type(exc).__name__
    error_msg = str(exc)
    file_name = _extract_file_name(file_key)

    print(
        f"[ERROR] [{stage}] file={file_name} key={file_key} "
        f"bucket={bucket_name} messageId={message_id or 'n/a'}: {error_type}: {error_msg}"
    )

    if FAILURE_TOPIC_ARN:
        payload = {
            "event": "rag_document_conversion_failed",
            "stage": stage,
            "bucket": bucket_name,
            "file_name": file_name,
            "file_key": file_key,
            "messageId": message_id or None,
            "error_type": error_type,
            "error": error_msg,
        }
        try:
            resp = sns_client.publish(
                TopicArn=FAILURE_TOPIC_ARN,
                Subject=f"RAG DLQ/FAIL [{file_name}]: {error_type}"[:100],
                Message=json.dumps(payload, ensure_ascii=False),
            )
            print(f"[INFO] Published SNS alert for file={file_name} (MessageId={resp.get('MessageId')})")
        except Exception as sns_exc:
            print(f"[ERROR] Failed to publish SNS alert for file={file_name}: {sns_exc}")


# --- 3. CHECKPOINT DYNAMODB ---
def get_checkpoint(file_key: str) -> dict | None:
    if not CHECKPOINT_TABLE_NAME:
        return None
    try:
        resp = dynamodb_client.get_item(
            TableName=CHECKPOINT_TABLE_NAME,
            Key={"file_key": {"S": file_key}},
        )
        item = resp.get("Item")
        if not item:
            return None
        return {
            "file_key": item["file_key"]["S"],
            "status": item.get("status", {}).get("S", "in_progress"),
            "next_chunk_index": int(item.get("next_chunk_index", {}).get("N", "0")),
            "total_chunks": int(item.get("total_chunks", {}).get("N", "0")),
            "etag": item.get("etag", {}).get("S", ""),
        }
    except Exception as exc:
        print(f"[WARN] Lecture checkpoint DynamoDB impossible pour {file_key}: {exc}")
        return None


def save_checkpoint(
    file_key: str,
    bucket_name: str,
    status: str,
    next_chunk_index: int,
    total_chunks: int,
    etag: str = "",
    error: str = "",
) -> None:
    if not CHECKPOINT_TABLE_NAME:
        return
    now = int(time.time())
    expires_at = now + CHECKPOINT_TTL_DAYS * 86400
    item = {
        "file_key": {"S": file_key},
        "file_name": {"S": _extract_file_name(file_key)},
        "bucket": {"S": bucket_name},
        "status": {"S": status},
        "next_chunk_index": {"N": str(next_chunk_index)},
        "total_chunks": {"N": str(total_chunks)},
        "updated_at": {"N": str(now)},
        "expires_at": {"N": str(expires_at)},
    }
    if etag:
        item["etag"] = {"S": etag}
    if error:
        item["error"] = {"S": error[:500]}
    try:
        dynamodb_client.put_item(TableName=CHECKPOINT_TABLE_NAME, Item=item)
    except Exception as exc:
        print(f"[WARN] Ecriture checkpoint DynamoDB impossible pour {file_key}: {exc}")


def enqueue_continuation(bucket_name: str, file_key: str, start_index: int) -> None:
    if not RAG_QUEUE_URL:
        raise RuntimeError("RAG_QUEUE_URL manquant pour planifier la tranche suivante.")
    body = {
        "continuation": True,
        "bucket": bucket_name,
        "continuation_file_key": file_key,
        "start_chunk_index": start_index,
    }
    sqs_client.send_message(
        QueueUrl=RAG_QUEUE_URL,
        MessageBody=json.dumps(body, ensure_ascii=False),
    )
    print(f"[INFO] Continuation planifiee pour {file_key} a partir du chunk {start_index}.")


# --- 4. EXTRACTION & CHUNKING ---
def _is_allowed_doc_key(file_key: str) -> bool:
    normalized = file_key.lstrip("/")
    if not ALLOWED_DOC_PREFIX:
        return True
    return normalized.startswith(f"{ALLOWED_DOC_PREFIX}/")


def _is_permanent_s3_not_found(exc: Exception) -> bool:
    if isinstance(exc, ClientError):
        code = (exc.response or {}).get("Error", {}).get("Code", "")
        return code in ("NoSuchKey", "404", "NotFound")
    return False


def _quarantine_s3_object(bucket_name: str, file_key: str, reason: str) -> None:
    if not QUARANTINE_PREFIX or file_key.startswith(f"{QUARANTINE_PREFIX}/"):
        return
    dest_key = f"{QUARANTINE_PREFIX}/{file_key}"
    file_name = _extract_file_name(file_key)
    try:
        s3_client.copy_object(
            Bucket=bucket_name,
            Key=dest_key,
            CopySource={"Bucket": bucket_name, "Key": file_key},
            MetadataDirective="REPLACE",
            Metadata={"quarantine-reason": reason[:200], "file-name": file_name[:120]},
        )
        print(f"[WARN] Objet mis en quarantaine : file={file_name} s3://{bucket_name}/{dest_key}")
    except Exception as q_exc:
        print(f"[ERROR] Echec quarantaine file={file_name}: {q_exc}")


def extract_text_from_bytes(file_key: str, raw_bytes: bytes) -> str:
    if file_key.lower().endswith(".pdf"):
        reader = PdfReader(io.BytesIO(raw_bytes))
        pages_text = [(page.extract_text() or "").strip() for page in reader.pages]
        return "\n\n".join(text for text in pages_text if text)
    return raw_bytes.decode("utf-8")


def _split_blocks(content: str, max_chars: int) -> list[str]:
    blocks = [block.strip() for block in content.split("\n\n") if block.strip()]
    if not blocks and content.strip():
        blocks = [line.strip() for line in content.splitlines() if line.strip()]
    chunks: list[str] = []
    current = ""
    for block in blocks:
        if len(block) > max_chars:
            if current:
                chunks.append(current)
                current = ""
            for start in range(0, len(block), max_chars):
                piece = block[start : start + max_chars].strip()
                if piece:
                    chunks.append(piece)
            continue
        candidate = f"{current}\n\n{block}" if current else block
        if len(candidate) <= max_chars:
            current = candidate
        else:
            chunks.append(current)
            current = block
    if current:
        chunks.append(current)
    return chunks


def _split_child_pieces(parent_text: str, child_max_chars: int, overlap_chars: int) -> list[str]:
    clean_parent = parent_text.strip()
    if not clean_parent:
        return []
    if len(clean_parent) <= child_max_chars:
        return [clean_parent]
    step = max(1, child_max_chars - max(0, min(overlap_chars, child_max_chars // 2)))
    children: list[str] = []
    for start in range(0, len(clean_parent), step):
        piece = clean_parent[start : start + child_max_chars].strip()
        if piece and (not children or piece != children[-1]):
            children.append(piece)
        if start + child_max_chars >= len(clean_parent):
            break
    return children


def split_into_hierarchical_chunks(
    content: str,
    parent_max_chars: int = PARENT_MAX_CHARS,
    child_max_chars: int = CHILD_MAX_CHARS,
    overlap_chars: int = CHILD_OVERLAP_CHARS,
) -> list[dict]:
    parent_blocks = _split_blocks(content, max_chars=parent_max_chars)
    records: list[dict] = []
    global_child_idx = 0
    for p_idx, parent_text in enumerate(parent_blocks):
        parent_id = f"parent-{p_idx}"
        child_texts = _split_child_pieces(parent_text, child_max_chars, overlap_chars)
        for c_idx, child_text in enumerate(child_texts):
            records.append(
                {
                    "text": child_text,
                    "parent_id": parent_id,
                    "parent_text": parent_text,
                    "parent_index": p_idx,
                    "child_index_in_parent": c_idx,
                    "chunk_index": global_child_idx,
                    "chunk_level": "child",
                }
            )
            global_child_idx += 1
    return records


# --- 5. EMBEDDINGS BATCHES + REPLI ---
def _urlopen_with_retry(req: urllib.request.Request, timeout: int, retries: int):
    for attempt in range(retries + 1):
        try:
            return urllib.request.urlopen(req, timeout=timeout)
        except urllib.error.HTTPError as exc:
            if exc.code in (429, 500, 502, 503, 504) and attempt < retries:
                time.sleep(min(8.0, 0.5 * (2 ** attempt)))
                continue
            raise
        except (urllib.error.URLError, TimeoutError, ConnectionTimeout) as exc:
            if attempt < retries:
                time.sleep(min(8.0, 0.5 * (2 ** attempt)))
                continue
            raise TimeoutError(f"Ollama timeout/connexion apres {retries + 1} essais: {exc}") from exc


def get_embeddings_batch(texts: list[str]) -> list[list]:
    if not texts:
        return []
    if EMBEDDING_PROVIDER == "bedrock" and bedrock_client is not None:
        vectors = []
        for t in texts:
            payload = {"inputText": t, "dimensions": VECTOR_DIMENSION, "normalize": True}
            resp = bedrock_client.invoke_model(
                modelId="amazon.titan-embed-text-v2:0",
                contentType="application/json",
                accept="application/json",
                body=json.dumps(payload),
            )
            vectors.append(json.loads(resp["body"].read())["embedding"])
        return vectors

    embed_body = json.dumps({"model": OLLAMA_EMBED_MODEL, "input": texts}).encode("utf-8")
    req = urllib.request.Request(
        f"{OLLAMA_URL}/api/embed",
        data=embed_body,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with _urlopen_with_retry(req, timeout=OLLAMA_TIMEOUT_SECONDS, retries=OLLAMA_RETRIES) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            embeddings = data.get("embeddings") or []
            if len(embeddings) == len(texts):
                return embeddings
            raise ValueError("Nombre d'embeddings Ollama incoherents avec le batch.")
    except Exception:
        if len(texts) == 1:
            raise
        mid = len(texts) // 2
        return get_embeddings_batch(texts[:mid]) + get_embeddings_batch(texts[mid:])


# --- 6. OPENSEARCH ---
def ensure_opensearch_index(index_name: str) -> None:
    if not opensearch_client.indices.exists(index=index_name):
        index_body = {
            "settings": {"index": {"knn": True}},
            "mappings": {
                "properties": {
                    "text": {"type": "text"},
                    "parent_text": {"type": "text"},
                    "parent_id": {"type": "keyword"},
                    "chunk_level": {"type": "keyword"},
                    "chunk_index": {"type": "integer"},
                    "source": {"type": "keyword"},
                    "source_file_name": {"type": "keyword"},
                    "vector_field": {
                        "type": "knn_vector",
                        "dimension": VECTOR_DIMENSION,
                        "method": {"name": "hnsw", "space_type": "l2", "engine": "nmslib"},
                    },
                }
            },
        }
        try:
            opensearch_client.indices.create(index=index_name, body=index_body)
        except RequestError as exc:
            if "resource_already_exists_exception" not in str(exc):
                raise


def delete_existing_chunks_for_source(index_name: str, file_key: str) -> int:
    if not opensearch_client.indices.exists(index=index_name):
        return 0
    try:
        response = opensearch_client.delete_by_query(
            index=index_name,
            body={"query": {"term": {"source": file_key}}},
            refresh=True,
            conflicts="proceed",
            request_timeout=OPENSEARCH_TIMEOUT_SECONDS,
        )
        return int(response.get("deleted", 0)) if isinstance(response, dict) else 0
    except NotFoundError:
        return 0


def bulk_index_chunks(index_name: str, staged_docs: list[tuple[str, dict]]) -> int:
    if not staged_docs:
        return 0
    total_indexed = 0
    for start in range(0, len(staged_docs), OPENSEARCH_BULK_SIZE):
        batch = staged_docs[start : start + OPENSEARCH_BULK_SIZE]
        actions = [
            {"_op_type": "index", "_index": index_name, "_id": doc_id, "_source": doc}
            for doc_id, doc in batch
        ]
        success_count, errors = helpers.bulk(
            opensearch_client,
            actions,
            chunk_size=len(actions),
            request_timeout=OPENSEARCH_TIMEOUT_SECONDS,
            max_retries=OPENSEARCH_MAX_RETRIES,
            raise_on_error=False,
            raise_on_exception=False,
        )
        total_indexed += int(success_count)
        if errors:
            raise RuntimeError(f"Erreurs bulk OpenSearch ({len(errors)}): {errors[:3]}")
    return total_indexed


# --- 7. TRAITEMENT PAR TRANCHE ---
def process_single_file_slice(
    file_key: str,
    bucket_name: str = BUCKET_NAME,
    index_name: str = INDEX_NAME,
    start_chunk_index: int | None = None,
    context=None,
) -> tuple[bool, int, bool]:
    """
    Retourne (processed_ok, indexed_chunks_count, completed).
    Si completed=False, une continuation SQS a ete planifiee.
    """
    if file_key.endswith("/") or not _is_allowed_doc_key(file_key):
        return False, 0, True

    file_name = _extract_file_name(file_key)
    head = s3_client.head_object(Bucket=bucket_name, Key=file_key)
    etag = str(head.get("ETag") or "").strip('"')

    ckpt = get_checkpoint(file_key)
    if ckpt and ckpt.get("status") == "completed" and ckpt.get("etag") == etag and start_chunk_index is None:
        print(f"[INFO] Deja indexe (checkpoint completed, etag={etag}) : {file_name}")
        return True, 0, True

    if start_chunk_index is not None:
        cursor = start_chunk_index
    elif ckpt and ckpt.get("etag") == etag and ckpt.get("status") == "in_progress":
        cursor = ckpt.get("next_chunk_index", 0)
    else:
        cursor = 0

    file_obj = s3_client.get_object(Bucket=bucket_name, Key=file_key)
    raw_bytes = file_obj["Body"].read()
    file_content = extract_text_from_bytes(file_key, raw_bytes)
    if not file_content.strip():
        save_checkpoint(file_key, bucket_name, "skipped_empty", 0, 0, etag=etag)
        return False, 0, True

    hierarchical_chunks = split_into_hierarchical_chunks(file_content)
    total_chunks = len(hierarchical_chunks)
    if cursor >= total_chunks:
        cursor = 0

    end_idx = min(total_chunks, cursor + MAX_CHUNKS_PER_INVOCATION)
    slice_items = hierarchical_chunks[cursor:end_idx]

    print(
        f"[INFO] file={file_name} tranche [{cursor}:{end_idx}]/{total_chunks} "
        f"(batch_size={EMBED_BATCH_SIZE})"
    )

    staged_docs: list[tuple[str, dict]] = []
    processed_in_slice = 0

    for b_start in range(0, len(slice_items), EMBED_BATCH_SIZE):
        if context is not None and hasattr(context, "get_remaining_time_in_millis"):
            if context.get_remaining_time_in_millis() < TIME_BUDGET_MARGIN_MS:
                print(f"[WARN] Budget temps proche de la fin pour {file_name}, arret propre de la tranche.")
                break

        batch = slice_items[b_start : b_start + EMBED_BATCH_SIZE]
        vectors = get_embeddings_batch([item["text"] for item in batch])
        for item, vector in zip(batch, vectors):
            doc = {
                "text": item["text"],
                "parent_text": item["parent_text"],
                "parent_id": item["parent_id"],
                "chunk_level": item["chunk_level"],
                "chunk_index": item["chunk_index"],
                "vector_field": vector,
                "source": file_key,
                "source_file_name": file_name,
            }
            doc_id = f"{file_key}-p{item['parent_index']}-c{item['child_index_in_parent']}"
            staged_docs.append((doc_id, doc))
            processed_in_slice += 1

    next_cursor = cursor + processed_in_slice
    if cursor == 0 and staged_docs:
        delete_existing_chunks_for_source(index_name=index_name, file_key=file_key)

    indexed_count = bulk_index_chunks(index_name=index_name, staged_docs=staged_docs)

    if next_cursor < total_chunks:
        save_checkpoint(file_key, bucket_name, "in_progress", next_cursor, total_chunks, etag=etag)
        enqueue_continuation(bucket_name=bucket_name, file_key=file_key, start_index=next_cursor)
        return True, indexed_count, False

    save_checkpoint(file_key, bucket_name, "completed", total_chunks, total_chunks, etag=etag)
    print(f"[INFO] Indexation complete pour {file_name} ({total_chunks} chunks).")
    return True, indexed_count, True


def _collect_s3_records(payload, default_bucket, targets, seen):
    if not isinstance(payload, dict):
        return
    records = payload.get("Records")
    if not isinstance(records, list):
        return
    for record in records:
        if not isinstance(record, dict):
            continue
        s3_info = record.get("s3")
        if not isinstance(s3_info, dict):
            continue
        bucket_info = s3_info.get("bucket")
        object_info = s3_info.get("object")
        if not isinstance(object_info, dict) or "key" not in object_info:
            continue
        bucket_name = bucket_info.get("name") or default_bucket if isinstance(bucket_info, dict) else default_bucket
        raw_key = object_info["key"]
        if isinstance(raw_key, str) and raw_key:
            target = (bucket_name, unquote_plus(raw_key))
            if target not in seen:
                seen.add(target)
                targets.append(target)


def extract_sqs_batch_items(event, default_bucket):
    if not isinstance(event, dict):
        return [], False
    records = event.get("Records")
    if not isinstance(records, list) or not records:
        return [], False

    items = []
    is_sqs_event = False
    for record in records:
        if not isinstance(record, dict):
            continue
        if record.get("eventSource") != "aws:sqs" and "body" not in record:
            continue
        is_sqs_event = True
        msg_id = str(record.get("messageId") or "").strip()
        raw_body = record.get("body")
        targets = []
        seen = set()
        parse_error = None
        continuation = None

        if not isinstance(raw_body, str) or not raw_body.strip():
            parse_error = "Body SQS vide"
        else:
            try:
                body_obj = json.loads(raw_body)
            except json.JSONDecodeError as exc:
                parse_error = f"JSON body SQS invalide: {exc}"
                body_obj = None

            if isinstance(body_obj, dict):
                if body_obj.get("continuation") and body_obj.get("continuation_file_key"):
                    continuation = {
                        "bucket": body_obj.get("bucket") or default_bucket,
                        "file_key": str(body_obj["continuation_file_key"]),
                        "start_chunk_index": int(body_obj.get("start_chunk_index", 0)),
                    }
                elif "Message" in body_obj and isinstance(body_obj["Message"], str):
                    try:
                        sns_msg = json.loads(body_obj["Message"])
                        _collect_s3_records(sns_msg, default_bucket, targets, seen)
                    except json.JSONDecodeError as exc:
                        parse_error = f"JSON Message SNS invalide: {exc}"
                else:
                    _collect_s3_records(body_obj, default_bucket, targets, seen)
            elif parse_error is None:
                parse_error = "Body SQS non objet"

        items.append({
            "messageId": msg_id,
            "targets": targets,
            "continuation": continuation,
            "parseError": parse_error,
        })
    return items, is_sqs_event


def lambda_handler(event, context):
    batch_items, is_sqs_event = extract_sqs_batch_items(event, BUCKET_NAME)
    if not is_sqs_event:
        return {"bucket": BUCKET_NAME, "index": INDEX_NAME, "ignored": True, "batchItemFailures": []}
    if not batch_items:
        return {"bucket": BUCKET_NAME, "index": INDEX_NAME, "processed_files": 0, "batchItemFailures": []}

    has_work = any(bool(it.get("targets") or it.get("continuation")) for it in batch_items)
    if has_work:
        ensure_opensearch_index(INDEX_NAME)

    processed_files = 0
    total_chunks = 0
    batch_item_failures = []
    failed_files = []
    seen_failures = set()

    def _record_failure(msg_id, file_key, exc, bucket):
        file_name = _extract_file_name(file_key)
        save_checkpoint(file_key, bucket, "failed", 0, 0, error=f"{type(exc).__name__}: {exc}")
        notify_conversion_failure(file_key=file_key, exc=exc, bucket_name=bucket, stage="sqs_dlq_candidate", message_id=msg_id)
        failed_files.append({"messageId": msg_id, "file_name": file_name, "file_key": file_key, "error_type": type(exc).__name__})
        if msg_id and msg_id not in seen_failures:
            seen_failures.add(msg_id)
            batch_item_failures.append({"itemIdentifier": msg_id})

    for item in batch_items:
        msg_id = item.get("messageId") or ""
        parse_error = item.get("parseError")
        if parse_error:
            notify_conversion_failure(f"sqs://{msg_id or 'n/a'}", ValueError(parse_error), stage="sqs_parse", message_id=msg_id)
            continue

        cont = item.get("continuation")
        if cont:
            t_bucket, t_key, start_idx = cont["bucket"], cont["file_key"], cont["start_chunk_index"]
            try:
                ok, count, _ = process_single_file_slice(t_key, t_bucket, INDEX_NAME, start_chunk_index=start_idx, context=context)
                if ok:
                    processed_files += 1
                    total_chunks += count
            except Exception as exc:
                _record_failure(msg_id, t_key, exc, t_bucket)
            continue

        for target_bucket, file_key in item.get("targets") or []:
            if QUARANTINE_PREFIX and file_key.startswith(f"{QUARANTINE_PREFIX}/"):
                continue
            if not _is_allowed_doc_key(file_key):
                continue
            try:
                ok, count, _ = process_single_file_slice(file_key, target_bucket, INDEX_NAME, context=context)
                if ok:
                    processed_files += 1
                    total_chunks += count
            except PERMANENT_PARSE_ERRORS as exc:
                _quarantine_s3_object(target_bucket, file_key, f"{type(exc).__name__}: {exc}")
                save_checkpoint(file_key, target_bucket, "quarantined", 0, 0, error=str(exc))
                notify_conversion_failure(file_key, exc, target_bucket, stage="quarantine", message_id=msg_id)
            except Exception as exc:
                if _is_permanent_s3_not_found(exc):
                    notify_conversion_failure(file_key, exc, target_bucket, stage="s3_not_found", message_id=msg_id)
                else:
                    _record_failure(msg_id, file_key, exc, target_bucket)

    return {
        "bucket": BUCKET_NAME,
        "index": INDEX_NAME,
        "processed_files": processed_files,
        "indexed_chunks": total_chunks,
        "failed_messages": len(batch_item_failures),
        "failed_files": failed_files,
        "batchItemFailures": batch_item_failures,
    }