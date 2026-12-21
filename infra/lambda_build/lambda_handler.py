"""AWS Lambda entry point wrapping src/extraction_agent.py's extract().

This file, plus a copy of src/extraction_agent.py, src/schema.py, and
data/{gold_release.json,scheme.json}, form the whole Lambda deployment
package — extraction_agent.py itself is unchanged, this is purely a thin
adapter translating Lambda's event/context shape into a normal function
call, per the plan discussed: AWS decides *where the code runs*, nothing
about how extraction itself works needs to change.

Expects the DeepSeek API key in SSM Parameter Store (not a Lambda
environment variable in plaintext) at the path given by the
DEEPSEEK_API_KEY_PARAM environment variable, fetched once per cold start
and cached for the lifetime of this execution environment.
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

# Guardrail: this is a public, unauthenticated endpoint backed by a metered
# API. Capping input length bounds the worst-case cost of a single abusive
# call (a very long text costs more tokens per request than a normal MWO).
MAX_TEXT_LENGTH = 2000


def _load_deepseek_key() -> str:
    """Fetch the API key from SSM Parameter Store once per cold start,
    rather than baking it into a plaintext Lambda environment variable."""
    global _deepseek_key_cache
    if _deepseek_key_cache is not None:
        return _deepseek_key_cache
    import boto3  # available in the Lambda runtime by default, not bundled

    param_name = os.environ["DEEPSEEK_API_KEY_PARAM"]
    ssm = boto3.client("ssm")
    response = ssm.get_parameter(Name=param_name, WithDecryption=True)
    _deepseek_key_cache = response["Parameter"]["Value"]
    return _deepseek_key_cache

_AGENT_NAME = "extraction"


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
    """event body: {"text": "<one MWO text>"}. Returns an API-Gateway/
    Function-URL-shaped response (statusCode + JSON body) so this same
    handler works whether it's invoked directly or through an HTTP front
    door later."""
    payload = _parse_payload(event)
    if payload is None:
        _audit(event, context, "rejected_bad_body")
        return _respond(400, {"error": "request body must be a JSON object"})
    text = payload.get("text")
    if not isinstance(text, str) or not text.strip():
        _audit(event, context, "rejected_missing_text")
        return _respond(400, {"error": '"text" is required and must be a string'})
    if len(text) > MAX_TEXT_LENGTH:
        _audit(event, context, "rejected_too_long", **_fingerprint(text))
        return _respond(400, {"error": f"text exceeds {MAX_TEXT_LENGTH} character limit"})

    try:
        # Key loaded only after the request is known to be valid, inside the
        # try, so an SSM failure is a clean 502 rather than an unhandled error.
        os.environ["DEEPSEEK_API_KEY"] = _load_deepseek_key()
        from src.extraction_agent import extract
        from src.schema import entity_types, relation_types

        result = extract(text, entity_types(), relation_types())
    except Exception as e:  # noqa: BLE001
        # Log the real exception to CloudWatch (this print lands in the Lambda's
        # log group) but don't echo internal details back to an anonymous caller.
        print(f"extraction failed: {e!r}")
        _audit(event, context, "error", **_fingerprint(text))
        return _respond(502, {"error": "extraction failed"})

    _audit(event, context, "ok", **_fingerprint(text))
    return _respond(200, result.to_dict())
