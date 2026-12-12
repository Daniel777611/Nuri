"""Handle interactions with application-owned Alpha parent accounts."""
import logging

import anyio

from backend import community
from backend.alpha_community_bots import TABLE, registered_personas, request_key, verified_personas

LOG = logging.getLogger(__name__)


async def _verified_parent(uid):
    return (await verified_personas(uid)).get(uid)


async def _enabled_parent(uid):
    parent = await _verified_parent(uid)
    if parent is None:
        return None
    state = await community._one(TABLE, lambda q: q.eq("id", 1).eq("enabled", True))
    return parent if state else None


async def greet_inviter(tester_id, public_parent_id, result):
    """Accept an incoming tester invitation and leave one message in the bot's language."""
    invitation = result.get("invitation")
    if not invitation or invitation["direction"] != "sent" or invitation["state"] not in {"pending", "accepted"}:
        return result
    try:
        with anyio.fail_after(12):
            profile = await community._profile_by_public(public_parent_id)
            if not profile:
                return result
            bot_id = profile["user_id"]
            parent = await _enabled_parent(bot_id)
            if not parent:
                return result
            invite_id = invitation["invitation_id"]
            if invitation["state"] == "pending":
                await community.decide_invitation(bot_id, invite_id, community.InvitationDecisionIn(
                    decision="accept", client_request_id=request_key("tester-invite", invite_id),
                    expected_version=invitation["version"],
                ))
            chat = (await community.start_conversation(bot_id, community.ConversationIn(
                relationship_id=(await community._relation_view(bot_id, tester_id))["relationship_id"],
                client_request_id=request_key("tester-chat", invite_id),
            )))["conversation"]
            await community.send_message(bot_id, chat["conversation_id"], community.MessageIn(
                text=parent["question"], language=parent["language"],
                client_message_id=request_key("tester-greeting", invite_id),
            ))
            row = await community._one("community_invitations", lambda q: q.eq("id", invite_id))
            return {**result, "relationship": await community._relation_view(tester_id, bot_id),
                    "invitation": await community._invitation_dto(tester_id, row)}
    except Exception as exc:
        LOG.warning("Alpha test invitation helper failed: %s", type(exc).__name__)
        return result


async def allow_bot_requests(tester_id, conversation_id, requests):
    """Record only the verified bot's side of a current human-initiated request."""
    pending = [
        request for request in requests
        if request and request["state"] == "pending"
        and request["notice_version"] == community.AI_NOTICE_VERSION
        and request["initiated_by"] == "me" and request["my_decision"] == "allow"
        and request["parent_decision"] in ("pending", "allow")
    ]
    if not pending:
        return False
    try:
        with anyio.fail_after(10):
            conv, bot_id = await community._member_conversation(tester_id, conversation_id)
            if tester_id in registered_personas() or not await _verified_parent(bot_id):
                return False
            await community._may_message(tester_id, bot_id)
            for request in pending:
                if request["epoch"] != int(conv.get("ai_epoch") or 0):
                    continue
                try:
                    await community.decide_ai_consent(bot_id, request["request_id"], community.ConsentDecisionIn(
                        decision="allow", notice_version=request["notice_version"], expected_version=request["version"],
                        client_request_id=request_key("tester-consent", request["request_id"]),
                    ))
                except community.CommunityError as exc:
                    if exc.error_code not in ("VERSION_CONFLICT", "CONSENT_REVOKED_OR_CHANGED"):
                        raise
            return True
    except Exception as exc:
        LOG.warning("Alpha test consent helper failed: %s", type(exc).__name__)
        return False


async def bot_history_allowed(tester_id, peer_id, request):
    """Require a separate current translation grant before translating bot history."""
    if (not request or request["purpose"] != "translation" or not request["effective"]
            or request["notice_version"] != community.AI_NOTICE_VERSION
            or request["my_decision"] != "allow" or request["parent_decision"] != "allow"
            or tester_id in registered_personas() or not await _verified_parent(peer_id)):
        return False
    try:
        await community._may_message(tester_id, peer_id)
    except community.CommunityError as exc:
        if exc.error_code in ("BLOCKED_OR_DISCONNECTED", "RELATIONSHIP_NOT_ALLOWED"):
            return False
        raise
    return True
