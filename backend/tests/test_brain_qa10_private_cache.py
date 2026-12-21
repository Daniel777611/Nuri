"""Anonymous and synthetic signed-in reads must both be uncacheable."""
import pytest

from backend import main
from backend.tests.test_brain_qa7_community import chat, env, people


def _private(response):
    assert {x.strip() for x in response.headers.get("cache-control", "").split(",")} == {"private", "no-store"}
    vary = [x.strip().lower() for x in response.headers.get("vary", "").split(",")]
    assert vary.count("authorization") == 1


@pytest.mark.parametrize("path", [
    "/api/notifications?limit=50", "/api/notifications/00000000-0000-4000-8000-000000000016",
    "/api/push/feedback", "/api/feed/personalized?count=3&presentation=category_cards",
    "/api/memories", "/api/children", "/api/auth/me", "/api/privacy",
    "/api/community/v1/me/inbox",
    "/api/community/v1/conversations/00000000-0000-4000-8000-000000000010/ai-participation",
])
def test_signed_out_private_reads_have_no_shared_cache(env, path):
    response = env.client.get(path)
    assert response.status_code == 401
    _private(response)


def test_synthetic_family_and_community_responses_are_not_shared(chat):
    headers = {"Authorization": f"Bearer {main._make_token('u_ann')}"}
    for path in ("/api/memories", "/api/children", "/api/community/v1/me/inbox",
                 "/api/community/v1" + chat.root + "/messages", "/api/community/v1" + chat.root + "/ai-participation"):
        response = chat.client.get(path, headers=headers)
        assert response.status_code == 200
        _private(response)


def test_missing_private_conversation_response_is_not_cacheable(chat):
    response = chat.call("u_cat", "GET", chat.root + "/messages")
    assert response.status_code == 404
    _private(response)
