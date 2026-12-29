import base64
import json
import os
import re
import subprocess
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Iterator
from urllib.parse import urlparse

import streamlit as st
import streamlit.components.v1 as components
from opensearchpy import OpenSearch, RequestsHttpConnection

try:
    import boto3  # type: ignore
except ImportError:
    boto3 = None

BUYMEACOFFEE_URL = "https://buymeacoffee.com/owlappsnet"
QR_CODE_CANDIDATES = [
    Path(__file__).resolve().parent / "assets" / "qr-code.png",
    Path(__file__).resolve().parent / "qr-code.png",
    Path(__file__).resolve().parent / "assets" / "qr-code.jpg",
    Path(__file__).resolve().parent / "qr-code.jpg",
]


def _find_qr_code_path() -> Path | None:
    for candidate in QR_CODE_CANDIDATES:
        if candidate.exists() and candidate.is_file():
            return candidate
    return None


def _image_to_data_uri(path: Path) -> str:
    ext = path.suffix.lower()
    if ext == ".png":
        mime = "image/png"
    elif ext in (".jpg", ".jpeg"):
        mime = "image/jpeg"
    elif ext == ".webp":
        mime = "image/webp"
    else:
        mime = "application/octet-stream"
    data = base64.b64encode(path.read_bytes()).decode("ascii")
    return f"data:{mime};base64,{data}"


def parse_opensearch_config() -> tuple[str, int, bool]:
    raw_endpoint = os.environ.get("OPENSEARCH_ENDPOINT", "").strip()
    if raw_endpoint:
        normalized = (
            raw_endpoint if "://" in raw_endpoint else f"https://{raw_endpoint}"
        )
        parsed = urlparse(normalized)
        host = parsed.hostname or "opensearch-rag"
        port = parsed.port or (443 if parsed.scheme == "https" else 9200)
        default_ssl = parsed.scheme == "https"
    else:
        host = os.environ.get("OPENSEARCH_HOST", "opensearch-rag").strip() or "opensearch-rag"
        port = int(os.environ.get("OPENSEARCH_PORT", "9200"))
        default_ssl = True

    use_ssl_env = os.environ.get("OPENSEARCH_USE_SSL", "").strip().lower()
    if use_ssl_env in ("1", "true", "yes"):
        use_ssl = True
    elif use_ssl_env in ("0", "false", "no"):
        use_ssl = False
    else:
        use_ssl = default_ssl

    return host, port, use_ssl


def _fetch_secret_string(secret_id: str, endpoint_url: str, region: str) -> str:
    if boto3 is not None:
        try:
            client = boto3.client(
                "secretsmanager",
                endpoint_url=endpoint_url,
                region_name=region,
            )
            resp = client.get_secret_value(SecretId=secret_id)
            secret_str = resp.get("SecretString")
            if isinstance(secret_str, str) and secret_str.strip():
                return secret_str.strip()
        except Exception:
            pass

    try:
        proc = subprocess.run(
            [
                "aws",
                f"--endpoint-url={endpoint_url}",
                "secretsmanager",
                "get-secret-value",
                "--secret-id",
                secret_id,
                "--region",
                region,
                "--query",
                "SecretString",
                "--output",
                "text",
            ],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if (
            proc.returncode == 0
            and proc.stdout.strip()
            and proc.stdout.strip().lower() != "none"
        ):
            return proc.stdout.strip()
    except Exception:
        pass

    return ""


@st.cache_data(ttl=300, show_spinner=False)
def cached_reader_credentials(
    secret_id: str,
    endpoint_url: str,
    region: str,
    default_user: str,
    default_pass: str,
    default_index: str,
    env_index: str,
) -> tuple[str, str, str]:
    raw_secret = _fetch_secret_string(secret_id, endpoint_url, region)
    if not raw_secret:
        return default_user, default_pass, default_index

    try:
        payload = json.loads(raw_secret)
    except json.JSONDecodeError:
        return default_user, raw_secret, default_index

    if not isinstance(payload, dict):
        return default_user, default_pass, default_index

    reader_user = (
        str(payload.get("reader_username") or payload.get("username") or "").strip()
        or default_user
    )
    reader_pass = str(
        payload.get("reader_password") or payload.get("password") or ""
    ) or default_pass

    secret_index = str(payload.get("index") or "").strip()
    if env_index and env_index != "rag-hybrid-index":
        index_name = env_index
    else:
        index_name = secret_index or default_index

    return reader_user, reader_pass, index_name


def load_reader_credentials() -> tuple[str, str, str]:
    default_user = os.environ.get("OPENSEARCH_USER", "rag_reader").strip() or "rag_reader"
    default_pass = os.environ.get("OPENSEARCH_PASSWORD", "R3ad_Rag#2026")
    env_index = os.environ.get("OPENSEARCH_INDEX", "").strip()
    default_index = env_index or "rag-index-41004"

    secret_id = (
        os.environ.get("OPENSEARCH_READER_SECRET_NAME")
        or os.environ.get("OPENSEARCH_SECRET_NAME")
        or "opensearch-rag-reader-credentials"
    ).strip()
    endpoint_url = (
        os.environ.get("SECRETS_ENDPOINT_URL")
        or os.environ.get("AWS_ENDPOINT_URL")
        or os.environ.get("FLOCI_ENDPOINT")
        or "http://localhost:4567"
    ).strip()
    region = (
        os.environ.get("AWS_REGION")
        or os.environ.get("AWS_DEFAULT_REGION")
        or "us-east-1"
    ).strip()

    return cached_reader_credentials(
        secret_id=secret_id,
        endpoint_url=endpoint_url,
        region=region,
        default_user=default_user,
        default_pass=default_pass,
        default_index=default_index,
        env_index=env_index,
    )


DEFAULT_OLLAMA_URL = (
    os.environ.get("OLLAMA_URL", "http://127.0.0.1:11434").strip().rstrip("/")
)
DEFAULT_CHAT_MODEL = os.environ.get("OLLAMA_CHAT_MODEL", "llama3.2:3b").strip()
DEFAULT_RERANK_MODEL = os.environ.get("OLLAMA_RERANK_MODEL", "").strip()
DEFAULT_RERANK_TIMEOUT = int(os.environ.get("OLLAMA_RERANK_TIMEOUT", "90"))
DEFAULT_EMBED_MODEL = os.environ.get("OLLAMA_EMBED_MODEL", "nomic-embed-text:v1.5").strip()
DEFAULT_KEEP_ALIVE = os.environ.get("OLLAMA_KEEP_ALIVE", "-1").strip() or "-1"

_DEFAULT_OS_HOST, _DEFAULT_OS_PORT, _DEFAULT_OS_SSL = parse_opensearch_config()
DEFAULT_OS_USER, DEFAULT_OS_PASSWORD, DEFAULT_INDEX = load_reader_credentials()


@st.cache_resource
def get_opensearch_client(
    host: str,
    port: int,
    use_ssl: bool,
    username: str,
    password: str,
) -> OpenSearch:
    http_auth = (username, password) if (username and password) else None
    return OpenSearch(
        hosts=[{"host": host, "port": port}],
        http_auth=http_auth,
        use_ssl=use_ssl,
        verify_certs=False,
        ssl_show_warn=False,
        connection_class=RequestsHttpConnection,
        timeout=12,
        max_retries=1,
        retry_on_timeout=True,
    )


def _post_json(url: str, payload: dict[str, Any], timeout: int) -> dict[str, Any]:
    data = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        body_detail = ""
        try:
            raw_err = exc.read().decode("utf-8", errors="replace").strip()
            if raw_err:
                body_detail = f" — {raw_err}"
        except Exception:
            pass
        raise urllib.error.HTTPError(
            url=url,
            code=exc.code,
            msg=f"{exc.reason}{body_detail}",
            hdrs=exc.headers,
            fp=None,
        ) from exc


def _parse_keep_alive(value: str | int) -> str | int:
    if isinstance(value, int):
        return value
    s = str(value).strip()
    if s.lstrip("-").isdigit():
        return int(s)
    return s


def clean_context_text(text: str) -> str:
    if not text:
        return ""
    lines = [line.strip() for line in text.replace("\r\n", "\n").split("\n")]
    cleaned = [
        line
        for line in lines
        if line and not re.search(r"(?i)\bpour le m[eé]nage\b", line)
    ]
    return "\n".join(cleaned).strip()


def _scroll_to_bottom(nonce: int, smooth: bool = True) -> None:
    behavior = "smooth" if smooth else "auto"
    components.html(
        f"""
        <script>
        (function() {{
            const nonce = {int(nonce)};
            const behavior = "{behavior}";
            const doc = window.parent.document;
            const targets = [
                doc.querySelector('[data-testid="stAppViewContainer"]'),
                doc.querySelector('section.main'),
                doc.scrollingElement,
                doc.documentElement,
                doc.body
            ].filter(Boolean);

            function scrollNow() {{
                for (const el of targets) {{
                    if (el.scrollHeight > el.clientHeight) {{
                        el.scrollTo({{ top: el.scrollHeight, behavior: behavior }});
                    }}
                }}
                window.parent.scrollTo({{ top: doc.body.scrollHeight, behavior: behavior }});
            }}

            requestAnimationFrame(scrollNow);
            setTimeout(scrollNow, 120);
            setTimeout(scrollNow, 400);
        }})();
        </script>
        """,
        height=0,
        width=0,
    )


@st.cache_data(ttl=600, show_spinner=False)
def cached_ollama_embed(
    ollama_url: str,
    model: str,
    text: str,
    keep_alive: str | int = -1,
) -> tuple[float, ...]:
    base_url = ollama_url.strip().rstrip("/")
    model_name = model.strip()
    clean_text = " ".join(text.split())
    embed_url = f"{base_url}/api/embed"
    ka = _parse_keep_alive(keep_alive)

    try:
        data = _post_json(
            embed_url,
            {
                "model": model_name,
                "input": clean_text,
                "keep_alive": ka,
            },
            timeout=20,
        )
        embeddings = data.get("embeddings")
        if (
            isinstance(embeddings, list)
            and embeddings
            and isinstance(embeddings[0], list)
        ):
            return tuple(float(x) for x in embeddings[0])
    except urllib.error.HTTPError as exc:
        if exc.code != 404:
            raise
        legacy_url = f"{base_url}/api/embeddings"
        data = _post_json(
            legacy_url,
            {
                "model": model_name,
                "prompt": clean_text,
                "keep_alive": ka,
            },
            timeout=20,
        )
        embedding = data.get("embedding")
        if isinstance(embedding, list) and embedding:
            return tuple(float(x) for x in embedding)

    raise ValueError("Ollama n'a retourne aucun vecteur d'embedding.")


def ollama_embed(
    ollama_url: str,
    model: str,
    text: str,
    keep_alive: str | int = DEFAULT_KEEP_ALIVE,
) -> list[float]:
    return list(cached_ollama_embed(ollama_url, model, text, keep_alive))


def ollama_chat_stream(
    ollama_url: str,
    model: str,
    messages: list[dict[str, str]],
    temperature: float = 0.2,
    num_predict: int = 320,
    num_ctx: int = 2048,
    keep_alive: str | int = DEFAULT_KEEP_ALIVE,
    think: bool = False,
) -> Iterator[str]:
    base_url = ollama_url.strip().rstrip("/")
    model_name = model.strip()
    chat_url = f"{base_url}/api/chat"
    options = {
        "temperature": temperature,
        "num_predict": num_predict,
        "num_ctx": num_ctx,
    }

    base_payload: dict[str, Any] = {
        "model": model_name,
        "messages": messages,
        "stream": True,
        "keep_alive": _parse_keep_alive(keep_alive),
        "options": options,
    }
    payload = dict(base_payload)
    if think:
        payload["think"] = True

    def _open_stream(body: dict[str, Any]) -> Any:
        data = json.dumps(body, separators=(",", ":")).encode("utf-8")
        req = urllib.request.Request(
            chat_url,
            data=data,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        return urllib.request.urlopen(req, timeout=180)

    try:
        resp_ctx = _open_stream(payload)
    except urllib.error.HTTPError as exc:
        if exc.code == 400 and think:
            resp_ctx = _open_stream(base_payload)
        else:
            detail = ""
            try:
                detail = exc.read().decode("utf-8", errors="replace").strip()
            except Exception:
                pass
            msg = f"{exc.reason} — {detail}" if detail and detail not in exc.reason else exc.reason
            raise urllib.error.HTTPError(
                url=exc.url,
                code=exc.code,
                msg=msg,
                hdrs=exc.headers,
                fp=None,
            ) from exc

    emitted_any = False
    with resp_ctx as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            chunk = json.loads(line)
            token = ((chunk.get("message") or {}).get("content")) or ""
            if token:
                emitted_any = True
                yield str(token)
            if chunk.get("done"):
                break

    if not emitted_any:
        raise ValueError("La reponse du modele est vide.")


def _extract_json_object(raw: str) -> dict[str, Any]:
    text = (raw or "").strip()
    if not text:
        return {}
    try:
        parsed = json.loads(text)
        return parsed if isinstance(parsed, dict) else {}
    except json.JSONDecodeError:
        match = re.search(r"\{.*\}", text, flags=re.DOTALL)
        if not match:
            return {}
        try:
            parsed = json.loads(match.group(0))
            return parsed if isinstance(parsed, dict) else {}
        except json.JSONDecodeError:
            return {}


def rerank_chunks_ollama(
    question: str,
    candidates: list[dict[str, Any]],
    ollama_url: str,
    model: str,
    top_k: int,
    keep_alive: str | int = DEFAULT_KEEP_ALIVE,
    timeout: int = DEFAULT_RERANK_TIMEOUT,
    max_candidates: int = 8,
) -> tuple[list[dict[str, Any]], float, str]:
    """Note et réordonne les candidats via Ollama (/api/chat) avant envoi au LLM."""
    t0 = time.perf_counter()
    pool = candidates[:max(top_k, max_candidates)]
    if len(pool) <= 1:
        enriched = []
        for item in pool[:top_k]:
            copy = dict(item)
            copy.setdefault("rrf_score", float(item.get("score") or 0.0))
            enriched.append(copy)
        return enriched, time.perf_counter() - t0, ""

    passages: list[str] = []
    for idx, item in enumerate(pool):
        snippet_source = (item.get("parent_text") or item.get("text") or "").strip()
        snippet = re.sub(r"\s+", " ", snippet_source)[:300]
        src_name = str(item.get("source") or "source-inconnue")
        passages.append(f"[{idx}] {src_name}: {snippet}")

    prompt = (
        "Note la pertinence de chaque extrait pour la question (0 à 10). "
        'Réponds UNIQUEMENT en JSON : {"scores":[{"id":0,"score":7.5}]}.\n\n'
        f"Question : {question}\n\n"
        "Extraits :\n" + "\n".join(passages)
    )

    base_url = ollama_url.strip().rstrip("/")
    chat_url = f"{base_url}/api/chat"
    payload = {
        "model": model.strip(),
        "messages": [{"role": "user", "content": prompt}],
        "stream": False,
        "format": "json",
        "keep_alive": _parse_keep_alive(keep_alive),
        "options": {"temperature": 0.0, "num_predict": 220, "num_ctx": 2048},
    }

    try:
        data = _post_json(chat_url, payload, timeout=timeout)
        content = str(((data.get("message") or {}).get("content")) or "")
        parsed = _extract_json_object(content)
        raw_scores = parsed.get("scores")
        if not isinstance(raw_scores, list):
            raise ValueError("Clé JSON 'scores' absente ou invalide.")

        score_map: dict[int, float] = {}
        for row in raw_scores:
            if not isinstance(row, dict) or "id" not in row or "score" not in row:
                continue
            try:
                doc_id = int(row["id"])
                val = float(row["score"])
            except (TypeError, ValueError):
                continue
            if 0 <= doc_id < len(pool):
                score_map[doc_id] = max(0.0, min(10.0, val))

        if not score_map:
            raise ValueError("Aucun score exploitable retourné par Ollama.")

        rescored: list[dict[str, Any]] = []
        for idx, item in enumerate(pool):
            copy = dict(item)
            rrf_val = float(item.get("score") or 0.0)
            rerank_val = score_map.get(idx, 0.0)
            copy["rrf_score"] = rrf_val
            copy["rerank_score"] = rerank_val
            copy["score"] = rerank_val
            rescored.append(copy)

        rescored.sort(
            key=lambda x: (float(x["rerank_score"]), float(x["rrf_score"])),
            reverse=True,
        )
        return rescored[:top_k], time.perf_counter() - t0, ""
    except Exception as exc:
        fallback = []
        for item in candidates[:top_k]:
            copy = dict(item)
            copy.setdefault("rrf_score", float(item.get("score") or 0.0))
            fallback.append(copy)
        return (
            fallback,
            time.perf_counter() - t0,
            f"Rerank Ollama indisponible (ordre RRF conservé) : {type(exc).__name__}: {exc}",
        )


def extract_filename_from_query(query_text: str) -> str | None:
    match = re.search(
        r"\b([A-Za-z0-9_\-]+\.(?:txt|pdf|md|csv|json|docx))\b",
        query_text,
        re.IGNORECASE,
    )
    return match.group(1) if match else None


def _parse_hits(res: dict[str, Any]) -> list[dict[str, Any]]:
    hits = ((res or {}).get("hits") or {}).get("hits") or []
    results: list[dict[str, Any]] = []
    for hit in hits:
        src = hit.get("_source") or {}
        text = clean_context_text(str(src.get("text") or ""))
        parent_text = clean_context_text(str(src.get("parent_text") or ""))
        if not text and not parent_text:
            continue
        results.append(
            {
                "id": hit.get("_id", ""),
                "score": float(hit.get("_score") or 0.0),
                "source": str(src.get("source") or "source-inconnue"),
                "text": text or parent_text,
                "parent_text": parent_text,
                "parent_id": str(src.get("parent_id") or ""),
                "chunk_level": str(src.get("chunk_level") or "chunk"),
            }
        )
    return results


def _rrf_merge_and_dedup_parents(
    lists: list[list[dict[str, Any]]],
    top_k: int,
    k: int = 60,
    source_filter: str | None = None,
) -> list[dict[str, Any]]:
    scores: dict[str, float] = {}
    items: dict[str, dict[str, Any]] = {}
    for hit_list in lists:
        for rank, item in enumerate(hit_list, start=1):
            key = item["id"] or f"{item['source']}::{item['parent_id']}::{item['text'][:80]}"
            scores[key] = scores.get(key, 0.0) + 1.0 / (k + rank)
            if key not in items or item["score"] > items[key]["score"]:
                items[key] = dict(item)

    ranked_keys = sorted(scores.keys(), key=lambda x: scores[x], reverse=True)
    merged: list[dict[str, Any]] = []
    seen_parents: set[str] = set()

    for key in ranked_keys:
        entry = items[key]
        if source_filter and entry["source"] != source_filter:
            continue
        parent_id = entry["parent_id"].strip()
        parent_key = f"{entry['source']}::{parent_id}" if parent_id else f"doc::{key}"
        if parent_key in seen_parents:
            continue
        seen_parents.add(parent_key)
        entry["score"] = scores[key]
        entry["rrf_score"] = scores[key]
        merged.append(entry)
        if len(merged) >= top_k:
            break

    return merged


def get_indexed_sources(
    client: OpenSearch,
    index_name: str,
    max_chunks: int = 500,
) -> list[tuple[str, int]]:
    res = client.search(
        index=index_name,
        body={
            "size": max_chunks,
            "_source": ["source"],
            "query": {"match_all": {}},
        },
        request_timeout=6,
    )
    hits = ((res or {}).get("hits") or {}).get("hits") or []
    counts: dict[str, int] = {}
    for hit in hits:
        src = str(((hit.get("_source") or {}).get("source") or "")).strip()
        if src:
            counts[src] = counts.get(src, 0) + 1
    return sorted(counts.items(), key=lambda x: x[0].lower())


def _build_bm25_body(
    query_text: str,
    source_fields: list[str],
    size: int,
    source_filter: str | None = None,
) -> dict[str, Any]:
    must_query: dict[str, Any] = {
        "multi_match": {
            "query": query_text,
            "fields": ["text^2", "parent_text", "source^3"],
            "operator": "or",
        }
    }
    if source_filter:
        query_body: dict[str, Any] = {
            "bool": {
                "must": [must_query],
                "filter": [{"term": {"source": source_filter}}],
            }
        }
    else:
        query_body = must_query

    return {
        "size": size,
        "_source": source_fields,
        "query": query_body,
    }


def _build_knn_body(
    vector_query: list[float],
    source_fields: list[str],
    size: int,
) -> dict[str, Any]:
    return {
        "size": size,
        "_source": source_fields,
        "query": {
            "knn": {
                "vector_field": {
                    "vector": vector_query,
                    "k": size,
                }
            }
        },
    }


def search_opensearch(
    client: OpenSearch,
    index_name: str,
    query_text: str,
    ollama_url: str,
    embed_model: str,
    top_k: int = 4,
    mode: str = "Hybride (KNN + Texte)",
    keep_alive: str | int = DEFAULT_KEEP_ALIVE,
    source_filter: str | None = None,
    _allow_retry_without_detected_source: bool = True,
) -> tuple[list[dict[str, Any]], float, list[str]]:
    t0 = time.perf_counter()
    warnings: list[str] = []
    source_fields = ["text", "parent_text", "parent_id", "chunk_level", "source"]
    fetch_k = max(top_k * 4, 16)
    detected_source = source_filter or extract_filename_from_query(query_text)
    explicit_filter = source_filter

    match_body = _build_bm25_body(
        query_text,
        source_fields,
        fetch_k,
        explicit_filter or detected_source,
    )

    if mode == "Texte (BM25)":
        res = client.search(index=index_name, body=match_body, request_timeout=6)
        hits = _parse_hits(res)
        merged = _rrf_merge_and_dedup_parents(
            [hits],
            top_k=top_k,
            source_filter=explicit_filter,
        )
        if not merged and detected_source and not explicit_filter and _allow_retry_without_detected_source:
            fallback = _build_bm25_body(query_text, source_fields, fetch_k, None)
            fb_hits = _parse_hits(
                client.search(index=index_name, body=fallback, request_timeout=6)
            )
            merged = _rrf_merge_and_dedup_parents([fb_hits], top_k=top_k)
        return merged, time.perf_counter() - t0, warnings

    if mode == "Vectoriel (KNN)":
        vector_query = ollama_embed(ollama_url, embed_model, query_text, keep_alive)
        knn_body = _build_knn_body(vector_query, source_fields, fetch_k)
        try:
            res = client.search(index=index_name, body=knn_body, request_timeout=6)
            knn_hits = _parse_hits(res)
            merged = _rrf_merge_and_dedup_parents(
                [knn_hits],
                top_k=top_k,
                source_filter=explicit_filter or detected_source,
            )
            if not merged and detected_source and not explicit_filter:
                merged = _rrf_merge_and_dedup_parents([knn_hits], top_k=top_k)
            return merged, time.perf_counter() - t0, warnings
        except Exception as exc:
            warnings.append(f"k-NN fallback BM25 : {type(exc).__name__}: {exc}")
            res = client.search(index=index_name, body=match_body, request_timeout=6)
            merged = _rrf_merge_and_dedup_parents(
                [_parse_hits(res)],
                top_k=top_k,
                source_filter=explicit_filter,
            )
            return merged, time.perf_counter() - t0, warnings

    with ThreadPoolExecutor(max_workers=2) as pool:
        fut_vec = pool.submit(ollama_embed, ollama_url, embed_model, query_text, keep_alive)
        fut_bm25 = pool.submit(
            client.search, index=index_name, body=match_body, request_timeout=6
        )
        vector_query = fut_vec.result()
        try:
            bm25_res = fut_bm25.result()
        except Exception as exc:
            warnings.append(f"BM25 indisponible : {type(exc).__name__}: {exc}")
            bm25_res = {"hits": {"hits": []}}

    knn_body = _build_knn_body(vector_query, source_fields, fetch_k)
    try:
        knn_res = client.search(index=index_name, body=knn_body, request_timeout=6)
        knn_hits = _parse_hits(knn_res)
    except Exception as exc:
        warnings.append(f"k-NN indisponible : {type(exc).__name__}: {exc}")
        knn_hits = []

    bm25_hits = _parse_hits(bm25_res)
    effective_filter = explicit_filter or detected_source
    ranked = _rrf_merge_and_dedup_parents(
        [knn_hits, bm25_hits],
        top_k=top_k,
        source_filter=effective_filter,
    )

    if (
        not ranked
        and detected_source
        and not explicit_filter
        and _allow_retry_without_detected_source
    ):
        unfiltered_bm25 = _parse_hits(
            client.search(
                index=index_name,
                body=_build_bm25_body(query_text, source_fields, fetch_k, None),
                request_timeout=6,
            )
        )
        ranked = _rrf_merge_and_dedup_parents(
            [knn_hits, unfiltered_bm25],
            top_k=top_k,
            source_filter=None,
        )

    return ranked, time.perf_counter() - t0, warnings


def build_chat_messages(
    question: str,
    chat_history: list[dict[str, str]],
) -> list[dict[str, str]]:
    messages: list[dict[str, str]] = [
        {
            "role": "system",
            "content": (
                "Tu es un assistant utile, précis et concis. "
                "Réponds uniquement en français."
            ),
        }
    ]
    for msg in chat_history[-4:]:
        role = msg.get("role")
        content = msg.get("content", "")
        if role in ("user", "assistant") and content:
            messages.append({"role": role, "content": content[:800]})
    messages.append({"role": "user", "content": question})
    return messages


def build_rag_messages(
    question: str,
    retrieved_chunks: list[dict[str, Any]],
    chat_history: list[dict[str, str]],
) -> list[dict[str, str]]:
    if retrieved_chunks:
        context_blocks = []
        for idx, item in enumerate(retrieved_chunks, start=1):
            parent_context = (item.get("parent_text") or "").strip() or item["text"]
            parent_id = (item.get("parent_id") or "").strip()
            trimmed_parent = parent_context[:2000]
            trimmed_child = item["text"][:600]
            parent_label = f" (Parent : {parent_id})" if parent_id else ""
            if "rerank_score" in item:
                score_line = (
                    f"Score Rerank : {float(item['rerank_score']):.2f}/10 "
                    f"(RRF : {float(item.get('rrf_score') or 0.0):.4f})"
                )
            else:
                score_line = f"Score RRF : {float(item['score']):.4f}"
            context_blocks.append(
                f"Extrait {idx}{parent_label}\n"
                f"Nom de fichier source : {item['source']}\n"
                f"{score_line}\n"
                f"Passage ciblé :\n{trimmed_child}\n"
                f"Contexte parent complet :\n{trimmed_parent}"
            )
        context_text = "\n---\n".join(context_blocks)
    else:
        context_text = "Aucun extrait pertinent trouve dans OpenSearch."

    system_prompt = (
        "Tu es un assistant RAG concis et rigoureux. Réponds uniquement en français "
        "à partir du CONTEXTE fourni (même si le contexte est en anglais, traduis-le "
        "fidèlement). Si l'information est absente, dis-le clairement. "
        "Important : un nom de fichier est uniquement la valeur de 'Nom de fichier source' "
        "(par exemple un fichier .txt ou .pdf). Ne considère jamais un score numérique, "
        "un nom d'index ou un extrait du texte comme un nom de fichier. "
        "Cite les noms des sources exacts.\n\n"
        f"CONTEXTE :\n{context_text}"
    )

    messages: list[dict[str, str]] = [
        {"role": "system", "content": system_prompt},
    ]
    for msg in chat_history[-4:]:
        role = msg.get("role")
        content = msg.get("content", "")
        if role in ("user", "assistant") and content:
            messages.append({"role": role, "content": content[:600]})
    messages.append({"role": "user", "content": question})
    return messages


def _render_sources_expander(sources: list[dict[str, Any]]) -> None:
    with st.expander(f"Sources OpenSearch ({len(sources)})"):
        for i, src in enumerate(sources, start=1):
            parent_badge = f" — `{src['parent_id']}`" if src.get("parent_id") else ""
            if "rerank_score" in src:
                score_badge = (
                    f"rerank : `{float(src['rerank_score']):.2f}/10` "
                    f"(RRF : `{float(src.get('rrf_score') or 0.0):.4f}`)"
                )
            else:
                score_badge = f"score : `{float(src['score']):.4f}`"
            st.markdown(
                f"**{i}. `{src['source']}`**{parent_badge} — {score_badge}"
            )
            st.caption("Chunk enfant (recherche)")
            st.text(src["text"])
            if src.get("parent_text") and src["parent_text"] != src["text"]:
                st.caption("Bloc parent (contexte)")
                st.text(src["parent_text"])


def _render_footer() -> None:
    st.divider()
    qr_path = _find_qr_code_path()
    col_text, col_qr = st.columns([4, 1], vertical_alignment="center")

    with col_text:
        st.markdown(
            f"☕ Soutenir le projet : "
            f"[buymeacoffee.com/owlappsnet]({BUYMEACOFFEE_URL})"
        )
        st.caption(
            "Scannez le QR code ou cliquez sur le lien pour ouvrir la page."
        )

    with col_qr:
        if qr_path is not None:
            data_uri = _image_to_data_uri(qr_path)
            st.markdown(
                f"""
                <div style="text-align:right;">
                    <a href="{BUYMEACOFFEE_URL}" target="_blank" rel="noopener noreferrer">
                        <img src="{data_uri}" alt="QR Code Buy Me a Coffee" width="110" style="border-radius:8px;" />
                    </a>
                </div>
                """,
                unsafe_allow_html=True,
            )
        else:
            st.caption("QR code introuvable (`assets/qr-code.png`)")


def main() -> None:
    st.set_page_config(
        page_title="Chatbot RAG - LLM & OpenSearch",
        page_icon="💬",
        layout="wide",
    )
    st.title("💬 Chatbot RAG — LLM & OpenSearch")
    st.caption(
        "Interrogez vos documents indexes dans OpenSearch avec un modele via Ollama."
    )

    with st.sidebar:
        st.header("Configuration")

        ollama_url = st.text_input("URL Ollama", value=DEFAULT_OLLAMA_URL)
        chat_model = st.text_input("Modele (Chat)", value=DEFAULT_CHAT_MODEL)
        embed_model = st.text_input("Modele Embeddings", value=DEFAULT_EMBED_MODEL)
        keep_alive = st.text_input("Keep-alive Ollama (-1 = illimite)", value=DEFAULT_KEEP_ALIVE)
        disable_think = st.checkbox(
            "Désactiver le thinking",
            value=True,
            disabled=True,
            help="Verrouillé : le modèle actuel rejette think=true (HTTP 400).",
        )
        temperature = st.slider(
            "Temperature", min_value=0.0, max_value=1.0, value=0.2, step=0.05
        )
        num_predict = st.slider(
            "Max tokens (num_predict)",
            min_value=64,
            max_value=1024,
            value=320,
            step=32,
        )
        num_ctx = st.select_slider(
            "Fenêtre contexte (num_ctx)",
            options=[1024, 1536, 2048, 4096],
            value=2048,
        )

        st.divider()
        os_host = st.text_input("OpenSearch Host", value=_DEFAULT_OS_HOST)
        os_port = st.number_input(
            "OpenSearch Port", min_value=1, max_value=65535, value=_DEFAULT_OS_PORT
        )
        os_use_ssl = st.checkbox("OpenSearch SSL", value=_DEFAULT_OS_SSL)
        os_user = st.text_input("OpenSearch User", value=DEFAULT_OS_USER)
        os_password = st.text_input(
            "OpenSearch Password",
            value=DEFAULT_OS_PASSWORD,
            type="password",
        )
        index_name = st.text_input("Index OpenSearch", value=DEFAULT_INDEX)

        st.divider()
        search_mode = st.selectbox(
            "Mode de recherche",
            options=["Hybride (KNN + Texte)", "Vectoriel (KNN)", "Texte (BM25)"],
            index=0,
        )
        top_k = st.slider(
            "Nombre de chunks (top_k)", min_value=1, max_value=8, value=4
        )
        use_rerank = st.checkbox(
            "Reranking par pertinence (Ollama)",
            value=True,
            help="Récupère plus de candidats puis les note de 0 à 10 via Ollama avant génération.",
        )
        rerank_model = st.text_input(
            "Modèle Rerank (vide = Chat)",
            value=DEFAULT_RERANK_MODEL,
        )
        rerank_multiplier = st.slider(
            "Facteur candidats rerank",
            min_value=2,
            max_value=5,
            value=2,
            disabled=not use_rerank,
        )
        rerank_timeout = st.slider(
            "Timeout rerank Ollama (s)",
            min_value=30,
            max_value=180,
            value=max(30, min(180, DEFAULT_RERANK_TIMEOUT)),
            step=15,
            disabled=not use_rerank,
        )
        use_rag = st.checkbox("Utiliser le contexte OpenSearch (RAG)", value=True)
        show_sources = st.checkbox("Afficher les extraits sources", value=True)

        sources_key = (
            os_host.strip(),
            int(os_port),
            bool(os_use_ssl),
            os_user.strip(),
            index_name.strip(),
        )
        force_refresh = False

        st.divider()
        with st.expander("Documents indexés", expanded=False):
            if st.button("Actualiser la liste", use_container_width=True):
                force_refresh = True

            if (
                force_refresh
                or st.session_state.get("indexed_sources_key") != sources_key
            ):
                try:
                    os_client = get_opensearch_client(
                        host=os_host,
                        port=int(os_port),
                        use_ssl=os_use_ssl,
                        username=os_user,
                        password=os_password,
                    )
                    st.session_state["indexed_sources"] = get_indexed_sources(
                        client=os_client,
                        index_name=index_name,
                    )
                    st.session_state["indexed_sources_key"] = sources_key
                    st.session_state["indexed_sources_error"] = ""
                except Exception as exc:
                    st.session_state["indexed_sources"] = []
                    st.session_state["indexed_sources_key"] = sources_key
                    st.session_state["indexed_sources_error"] = (
                        f"{type(exc).__name__}: {exc}"
                    )

            if st.session_state.get("indexed_sources_error"):
                st.error(
                    f"Erreur lecture index : {st.session_state['indexed_sources_error']}"
                )
            else:
                sources_list = st.session_state.get("indexed_sources", [])
                if not sources_list:
                    st.caption("Aucun document trouvé dans l'index.")
                else:
                    total_chunks = sum(cnt for _, cnt in sources_list)
                    st.caption(f"{len(sources_list)} document(s) — {total_chunks} chunk(s)")
                    for src_name, chunk_cnt in sources_list:
                        st.markdown(f"- `{src_name}` ({chunk_cnt} chunks)")

        source_options = ["Toutes les sources"] + [
            name for name, _ in st.session_state.get("indexed_sources", [])
        ]
        selected_source = st.selectbox("Filtrer par source", options=source_options, index=0)

        if st.button("Effacer la conversation", use_container_width=True):
            st.session_state.messages = []
            st.rerun()

    if "messages" not in st.session_state:
        st.session_state.messages = [
            {
                "role": "assistant",
                "content": (
                    "Bonjour ! Posez-moi une question sur les documents indexes dans "
                    f"**{index_name}** (ex. : *Quelle est la politique de télétravail "
                    "et de remboursement internet ?*)."
                ),
                "sources": [],
            }
        ]

    for msg in st.session_state.messages:
        with st.chat_message(msg["role"]):
            st.markdown(msg["content"])
            if show_sources and msg.get("role") == "assistant" and msg.get("sources"):
                _render_sources_expander(msg["sources"])

    _render_footer()

    st.session_state.setdefault("scroll_nonce", 0)
    prompt = st.chat_input("Votre question...")
    if not prompt:
        return

    st.session_state["scroll_nonce"] += 1
    _scroll_to_bottom(st.session_state["scroll_nonce"], smooth=False)

    st.session_state.messages.append(
        {"role": "user", "content": prompt, "sources": []}
    )
    with st.chat_message("user"):
        st.markdown(prompt)

    answer = ""
    retrieved: list[dict[str, Any]] = []
    search_elapsed = 0.0
    rerank_elapsed = 0.0
    search_warnings: list[str] = []

    with st.chat_message("assistant"):
        status_box = st.status("⏳ Patientez, traitement en cours...", expanded=True)
        answer_placeholder = st.empty()

        try:
            if use_rag:
                status_box.update(
                    label="⏳ Patientez, recherche dans OpenSearch...",
                    state="running",
                    expanded=True,
                )
                os_client = get_opensearch_client(
                    host=os_host,
                    port=int(os_port),
                    use_ssl=os_use_ssl,
                    username=os_user,
                    password=os_password,
                )
                explicit_filter = (
                    None if selected_source == "Toutes les sources" else selected_source
                )
                candidate_k = (
                    min(max(top_k * rerank_multiplier, top_k + 2), 12)
                    if use_rerank
                    else top_k
                )
                retrieved, search_elapsed, search_warnings = search_opensearch(
                    client=os_client,
                    index_name=index_name,
                    query_text=prompt,
                    ollama_url=ollama_url,
                    embed_model=embed_model,
                    top_k=candidate_k,
                    mode=search_mode,
                    keep_alive=keep_alive,
                    source_filter=explicit_filter,
                )
                if use_rerank and retrieved:
                    status_box.update(
                        label="⏳ Patientez, reranking par pertinence (Ollama)...",
                        state="running",
                        expanded=True,
                    )
                    effective_rerank_model = rerank_model.strip() or chat_model
                    retrieved, rerank_elapsed, rerank_warn = rerank_chunks_ollama(
                        question=prompt,
                        candidates=retrieved,
                        ollama_url=ollama_url,
                        model=effective_rerank_model,
                        top_k=top_k,
                        keep_alive=keep_alive,
                        timeout=rerank_timeout,
                    )
                    if rerank_warn:
                        search_warnings.append(rerank_warn)

                messages_payload = build_rag_messages(
                    question=prompt,
                    retrieved_chunks=retrieved,
                    chat_history=st.session_state.messages[:-1],
                )
            else:
                messages_payload = build_chat_messages(
                    question=prompt,
                    chat_history=st.session_state.messages[:-1],
                )

            status_box.update(
                label="⏳ Patientez, génération de la réponse...",
                state="running",
                expanded=True,
            )
            stream_iter = ollama_chat_stream(
                ollama_url=ollama_url,
                model=chat_model,
                messages=messages_payload,
                temperature=temperature,
                num_predict=num_predict,
                num_ctx=num_ctx,
                keep_alive=keep_alive,
                think=not disable_think,
            )

            collected_chunks: list[str] = []
            for token in stream_iter:
                collected_chunks.append(token)
                answer_placeholder.markdown("".join(collected_chunks))

            answer = "".join(collected_chunks).strip()
            if not answer:
                raise ValueError("La reponse du modele est vide.")

            status_box.update(
                label="Réponse générée",
                state="complete",
                expanded=False,
            )

            if use_rag and search_elapsed > 0:
                timing = f"Recherche RAG : {search_elapsed:.2f}s"
                if use_rerank and rerank_elapsed > 0:
                    timing += f" | Rerank Ollama : {rerank_elapsed:.2f}s"
                st.caption(timing)
            for warn in search_warnings:
                st.caption(f"⚠️ {warn}")

            if use_rag and show_sources and retrieved:
                _render_sources_expander(retrieved)

        except urllib.error.HTTPError as exc:
            status_box.update(label="Erreur HTTP", state="error", expanded=False)
            answer = f"Erreur HTTP {exc.code} sur `{exc.url}` : {exc.reason}"
            answer_placeholder.markdown(answer)
        except urllib.error.URLError as exc:
            status_box.update(label="Erreur de connexion", state="error", expanded=False)
            answer = (
                f"Impossible de joindre Ollama sur `{ollama_url}` : `{exc}`. "
                "Verifiez que le service Ollama est demarre et accessible."
            )
            answer_placeholder.markdown(answer)
        except Exception as exc:
            status_box.update(label="Erreur de traitement", state="error", expanded=False)
            answer = (
                f"Erreur pendant le traitement de la requete : `{type(exc).__name__}: {exc}`"
            )
            answer_placeholder.markdown(answer)

    st.session_state.messages.append(
        {"role": "assistant", "content": answer, "sources": retrieved}
    )
    _scroll_to_bottom(st.session_state["scroll_nonce"], smooth=True)


if __name__ == "__main__":
    main()