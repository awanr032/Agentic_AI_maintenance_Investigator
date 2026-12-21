"""AWS Lambda entry point wrapping src/pattern_agent.py's find_patterns().

Same thin-adapter pattern as the Extraction and Query Agent handlers, and
the same S3-backed store.py dependency as the Query Agent's (see that
handler's docstring for why STORE_S3_BUCKET is what makes this work at
all against Lambda's ephemeral filesystem).

Unlike the other two agents, this one is a batch investigation over a
whole split rather than a single per-request answer -- num_candidates is
capped (see MAX_NUM_CANDIDATES) both as a cost guardrail on the public
endpoint and because src/tools.py's clear_cache()-based fix means every
asset type investigated in one run shares a single underlying data fetch,
but each candidate can still trigger its own DeepSeek tool-call turn.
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

MAX_NUM_CANDIDATES = 50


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

_AGENT_NAME = "pattern"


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
    """event body: {"split": "silver", "num_candidates": 20} (both optional).
    Returns an API-Gateway/Function-URL-shaped response (statusCode + JSON
    body). Findings are also persisted to S3 (patterns/findings.json) by
    find_patterns() itself, same as the local batch script's behavior."""
    payload = _parse_payload(event)
    if payload is None:
        _audit(event, context, "rejected_bad_body")
        return _respond(400, {"error": "request body must be a JSON object"})
    split = payload.get("split", "silver")
    num_candidates = payload.get("num_candidates", 20)

    if split not in ("gold", "silver"):
        _audit(event, context, "rejected_bad_split")
        return _respond(400, {"error": '"split" must be "gold" or "silver"'})
    # bool is a subclass of int in Python; reject True/False explicitly.
    if isinstance(num_candidates, bool) or not isinstance(num_candidates, int) or not (1 <= num_candidates <= MAX_NUM_CANDIDATES):
        _audit(event, context, "rejected_bad_num_candidates")
        return _respond(400, {"error": f'"num_candidates" must be an integer from 1 to {MAX_NUM_CANDIDATES}'})

    try:
        os.environ["DEEPSEEK_API_KEY"] = _load_deepseek_key()
        from src.pattern_agent import find_patterns

        findings = find_patterns(split=split, num_candidates=num_candidates)
    except Exception as e:  # noqa: BLE001
        print(f"pattern finding failed: {e!r}")
        _audit(event, context, "error", split=split, num_candidates=num_candidates)
        return _respond(502, {"error": "pattern finding failed"})

    # [Tampering] This run overwrote patterns/findings.json; the audit line
    # records which request did it (S3 versioning keeps the previous copy).
    _audit(event, context, "ok", split=split, num_candidates=num_candidates, findings=len(findings), wrote="patterns/findings.json")
    return _respond(200, [f.to_dict() for f in findings])
