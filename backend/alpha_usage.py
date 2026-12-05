"""Usage events for authenticated Alpha actions. No content or location is stored."""

import logging
import uuid

import anyio

from . import runtime

logger = logging.getLogger(__name__)


async def record(user_id: str, feature: str, action: str = "use", *, event_key: str | None = None, target_id: str | None = None) -> None:
    if not runtime.alpha_features_available():
        return
    sb = runtime.get_supabase()
    if sb is None:
        return
    event = {"user_id": user_id, "feature": feature, "action": action}
    if target_id is not None:
        event["target_id"] = target_id
    if event_key:
        event["client_event_id"] = str(uuid.uuid5(uuid.NAMESPACE_URL, f"nuri-usage:{feature}:{action}:{event_key}"))

    def save():
        table = sb.table("user_feature_events")
        if event_key:
            return table.upsert(event, on_conflict="user_id,client_event_id", ignore_duplicates=True).execute()
        return table.insert(event).execute()

    # A telemetry outage must never delay the underlying feature for long.
    try:
        with anyio.move_on_after(0.8):
            await anyio.to_thread.run_sync(save, abandon_on_cancel=True)
    except Exception as exc:
        logger.warning("alpha_usage_record_failed", extra={"feature": feature, "error_type": type(exc).__name__})


async def record_attachment(user_id: str, message_id: str, transition: dict | None) -> None:
    attachment_kind = (transition or {}).get("kind")
    if attachment_kind == "chat_media":
        await record(user_id, "alpha_chat_media", event_key=message_id)
    elif attachment_kind == "product_comparison":
        await record(user_id, "alpha_product_comparison", event_key=message_id)


async def record_card(user_id: str, feature: str, event: str, recorded: bool, target_id: str) -> None:
    if recorded:
        await record(user_id, feature, "chat_start" if event == "chat" else event, target_id=target_id)
