"""Read only the private reviewed projection, never candidates or family data."""
from __future__ import annotations

import os

from backend import execution_trace as xt, runtime
from backend.nuri_core.reviewed_content import TEST_REF


def enabled() -> bool:
    # Explicit configuration (including opt-out and direct DSN) takes priority.
    return (runtime.alpha_features_available()
            and (runtime.SUPABASE_URL or "").rstrip("/") == f"https://{TEST_REF}.supabase.co"
            and "NURI_REVIEWED_CONTENT_ENABLED" not in os.environ
            and os.getenv("NURI_PUSH_CATALOG", "dual") == "dual"
            and os.getenv("NURI_ALPHA_SUPPLY", "1") == "1")


def fetch() -> list[dict]:
    """Unavailable != approval. A missing catalog never authorizes a private row."""
    if not enabled():
        return []
    try:
        sb = runtime.get_supabase()
        data = sb.rpc("nuri_alpha_supply_reviewed_v1", {}).execute().data
        rows = data[0]["items"] if isinstance(data, list) and len(data) == 1 else None
        if (not isinstance(rows, list) or len(rows) > 3000 or
                not all(isinstance(r, dict) and r.get("content_type") in {"U1", "U2", "U4"}
                        and r.get("verification_id") and r.get("review_id") for r in rows)):
            raise ValueError("invalid_projection")
    except Exception as exc:
        xt.emit("读取已审内容", "error", reason="catalog_unavailable", error=type(exc).__name__)
        return []
    xt.emit("读取已审内容", "ok", count=len(rows))
    return rows
