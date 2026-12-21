"""AWS Lambda entry point wrapping src/query_agent.py's answer_question().

Same thin-adapter pattern as infra/lambda_build/lambda_handler.py (the
Extraction Agent's handler): translate Lambda's event/context shape into a
normal function call, nothing about query_agent.py itself changes.

The one thing genuinely new here versus the Extraction handler: this
agent's tools (src/tools.py, via src/review_queue.py, via src/store.py)
read the validated corpus, and Lambda's filesystem is ephemeral — so this
only works because store.py switches to its S3 backend when
STORE_S3_BUCKET is set (see src/store.py's module docstring). Setting that
environment variable is what makes "the same code that works locally
against JSONL files" also work here against S3, with zero changes to
query_agent.py/tools.py/review_queue.py themselves.

Expects the DeepSeek API key in SSM Parameter Store (see
DEEPSEEK_API_KEY_PARAM), fetched once per cold start and cached for the
execution environment's lifetime, and the validated corpus in S3 (see
STORE_S3_BUCKET) -- populated once via scripts/migrate_store_to_s3.py.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import sys
from typing import Any

sys.path.insert(0, os.path.dirname(__file__))

_deepseek_key_cache: str | None = None

# Same guardrail rationale as the Extraction handler: this is a public,
# unauthenticated endpoint backed by a metered API.
MAX_QUESTION_LENGTH = 500


def _load_deepseek_key() -> str:
    global _deepseek_key_cache
    if _deepseek_key_cache is not None:
        return _deepseek_key_cache
    import boto3  # available in the Lambda runtime by default, not bundled

    param_name = os.environ["DEEPSEEK_API_KEY_PARAM"]
    ssm = boto3.client("ssm")
    response = ssm.get_parameter(Name=param_name, WithDecryption=True)
    _deepseek_key_cache = response["Parameter"]["Value"]
    return _deepseek_key_cache

_AGENT_NAME = "query"


# ---------------------------------------------------------------------------
# Request hygiene and audit logging (docs/threat-model-stride.md). Kept inline
# in each handler, not in a shared module, because each Lambda package is
# assembled by hand and a new shared file is one more thing to forget to copy.
# ---------------------------------------------------------------------------

_JSON_HEADERS = {"content-type": "application/json", "x-content-type-options": "nosniff"}


def _respond(status: int, body: Any) -> dict[str, Any]:
    return {"statusCode": status, "headers": _JSON_HEADERS, "body": json.dumps(body)}


def _parse_payload(event: Any) -> dict[str, Any] | None:
    """[Tampering] Return the request payload as a dict, or None if it is not
    one. Handles API Gateway / Function URL events (JSON string body, maybe
    base64-encoded) and direct `aws lambda invoke` (the event is the payload).
    Previously a non-JSON or non-object body raised before the try block and
    surfaced as an unhandled 500."""
    if not isinstance(event, dict):
        return None
    if "body" not in event:
        return event
    body = event.get("body")
    if body is None:
        return {}
    if isinstance(body, str):
        try:
            if event.get("isBase64Encoded"):
                body = base64.b64decode(body).decode("utf-8")
            body = json.loads(body)
        except (ValueError, UnicodeDecodeError):
            return None
    return body if isinstance(body, dict) else None


def _audit(event: Any, context: Any, outcome: str, **fields: Any) -> None:
    """[Repudiation] One structured line per request in CloudWatch: request
    id, caller IP, outcome. User text is logged only as length + a short hash,
    so abuse can be correlated without storing what people typed."""
    rc = event.get("requestContext", {}) if isinstance(event, dict) else {}
    source_ip = (rc.get("http") or {}).get("sourceIp") or (rc.get("identity") or {}).get("sourceIp")
    print(json.dumps({
        "audit": True,
        "agent": _AGENT_NAME,
        "request_id": getattr(context, "aws_request_id", None),
        "source_ip": source_ip,
        "via": "http" if rc else "direct_invoke",
        "outcome": outcome,
        **fields,
    }))


def _fingerprint(text: str) -> dict[str, Any]:
    return {"input_len": len(text), "input_sha256_16": hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]}


def handler(event: dict[str, Any], context: Any) -> dict[str, Any]:
    """event body: {"question": "<a question>", "split": "silver"}. Returns
    an API-Gateway/Function-URL-shaped response (statusCode + JSON body)."""
    payload = _parse_payload(event)
    if payload is None:
        _audit(event, context, "rejected_bad_body")
        return _respond(400, {"error": "request body must be a JSON object"})
    question = payload.get("question")
    split = payload.get("split", "silver")

    if not isinstance(question, str) or not question.strip():
        _audit(event, context, "rejected_missing_question")
        return _respond(400, {"error": '"question" is required and must be a string'})
    if len(question) > MAX_QUESTION_LENGTH:
        _audit(event, context, "rejected_too_long", **_fingerprint(question))
        return _respond(400, {"error": f"question exceeds {MAX_QUESTION_LENGTH} character limit"})
    if split not in ("gold", "silver"):
        _audit(event, context, "rejected_bad_split", **_fingerprint(question))
        return _respond(400, {"error": '"split" must be "gold" or "silver"'})

    try:
        os.environ["DEEPSEEK_API_KEY"] = _load_deepseek_key()
        from src.query_agent import answer_question

        result = answer_question(question, split=split)
    except Exception as e:  # noqa: BLE001
        print(f"query failed: {e!r}")
        _audit(event, context, "error", split=split, **_fingerprint(question))
        return _respond(502, {"error": "query failed"})

    _audit(event, context, "ok", split=split, grounded=result.grounded, **_fingerprint(question))
    return _respond(200, result.to_dict())
