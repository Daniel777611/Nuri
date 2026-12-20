"""Owner-only Alpha push discussions, using in-memory storage and a stubbed model."""
import asyncio
import json
from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from backend import main, push_branches as branches
from backend.tests.test_single_session import _jpeg_data_uri
from backend.feed.push_feedback import resolve_reference
from backend.nuri_core.dialogue_reply import nuri_reply_stream


BASE = "/api/chat/push-branches"
REF = {"kind": "daily_post", "item_id": "tip-1"}
BODY = {"text": "What if it rains?", "client_message_id": "client-123", "generation_id": "attempt-1"}


class Table:
    def __init__(self, store):
        self.store = store
        self.criteria, self.count = [], 100
        self.new, self.change = None, None

    def select(self, *_): return self
    def limit(self, count): self.count = count; return self
    def eq(self, key, val): self.criteria.append(lambda r: r[key] == val); return self
    def lt(self, key, val): self.criteria.append(lambda r: r[key] < val); return self
    def order(self, *_a, **_kw): return self
    def insert(self, row): self.new = row; return self
    def update(self, patch): self.change = patch; return self

    def match(self, key):
        for k, v in key.items():
            self.eq(k, v)
        return self

    def execute(self):
        if self.new:
            row = {"sequence":len(self.store)+1, "created_at": main._now(), **self.new}
            row["has_image"] = bool(row.get("image_base64"))
            if "answer_id" in row:
                row.setdefault("feedback_rating", None)
            self.store.insert(0, row)
            return SimpleNamespace(data=[dict(row)])
        matched = [r for r in self.store if all(f(r) for f in self.criteria)]
        if self.change:
            for row in matched:
                row.update(self.change)
        return SimpleNamespace(data=[dict(row) for row in matched[:self.count]])


@pytest.fixture
def env(monkeypatch):
    state = SimpleNamespace(user="parent", version="v1", history=[], fail=False, available=True,
                            tables={branches.BRANCHES: [], branches.TURNS: []}, alpha=True)
    state.table = lambda name: Table(state.tables[name])

    async def session(uid):
        return {"id": "main-" + uid}

    async def resolve(uid, ref):
        if not state.available:
            raise HTTPException(404)
        return {
            "content_id": ref.identity(), "content_version": state.version, "push_template": "U1",
            "headline": "Weekend parks", "source_index": [
                {"source_id": "s1", "title": "Park service", "url": "signed-url", "source_version": "s-v1"}],
            "blocks": [{"block_id": "b1", "text": ref.item_id, "source_ids": ["s1", "fake"]}],
        }

    async def style():
        return ""

    async def generate(messages, **kwargs):
        state.history.append(messages)
        if state.fail:
            kwargs["metrics"].set(status="fallback")
        yield "delta", "Answer"
        yield "final", {"text": "Answer"}

    async def audio(text, uid, voice):
        assert text == "Answer" and uid == state.user
        return b"wav"

    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: state.alpha)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: state)
    monkeypatch.setattr(main, "_push_main_session", session)
    monkeypatch.setattr(branches.quota, "enforced", lambda: False)
    monkeypatch.setattr(main.push_feedback, "resolve_reference", resolve)
    monkeypatch.setattr(main.core_dialogue_reply, "aoai", object())
    monkeypatch.setattr(main.core_dialogue_reply, "get_style_rules_ctx", style)
    monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_stream", generate)
    monkeypatch.setattr(main.reply_speech, "synthesize_reply", audio)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: state.user)
    state.client = TestClient(main.app)
    return state


def open_branch(env, ref=REF):
    result = env.client.post(BASE, json=ref)
    assert result.status_code == 200, result.text
    assert result.headers["cache-control"] == "private, no-store"
    return BASE + "/" + result.json()["id"]


def test_reenter_same_discussion_and_retry_without_duplicate_model_calls(env):
    url = open_branch(env)
    assert env.client.get(url).json()["messages"] == []
    response = env.client.post(url + "/messages/stream", json=BODY)
    events = [json.loads(line[6:]) for line in response.text.splitlines() if line.startswith("data: ")]
    assert [e["type"] for e in events] == ["delta", "done"]
    retry = env.client.post(url + "/messages", json=BODY)
    assert retry.json()["ai_messages"] == events[1]["ai_messages"]
    assert env.client.post(url + "/messages", json={**BODY, "text": "edited"}).status_code == 409
    assert len(env.history) == len(env.tables[branches.TURNS]) == 1
    assert open_branch(env) == url
    messages = env.client.get(url).json()["messages"]
    assert [m["text"] for m in messages] == [BODY["text"], "Answer"]
    assert "claim_token" not in json.dumps(messages)
    model_input = json.loads(env.history[0][-1]["text"])
    block = model_input["push_reference_data"]["blocks"][0]
    assert block["source_ids"] == ["s1"] and "signed-url" not in str(model_input)
    assert model_input["parent_question"] == BODY["text"]
    env.client.post(url + "/messages", json={**BODY, "client_message_id":"client-2"})
    assert len(env.history[-1]) == 3
    different = open_branch(env, {**REF, "item_id": "tip-2"})
    env.client.post(different + "/messages", json=BODY)
    assert len(env.history[-1]) == 1 and "tip-1" not in str(env.history[-1])


def test_denies_cross_account_all_routes_and_hides_on_other_deployments(env):
    url = open_branch(env)
    answer = env.client.post(url + "/messages", json=BODY).json()["ai_messages"][0]
    msg = url + "/messages/" + answer["id"]
    env.user = "other"
    assert env.client.get(url).status_code == 404
    assert env.client.post(url + "/messages", json=BODY).status_code == 404
    assert env.client.post(url + "/messages/stream", json=BODY).status_code == 404
    stop = {k: BODY[k] for k in ["client_message_id", "generation_id"]}
    assert env.client.post(url + "/stop", json=stop).status_code == 404
    assert env.client.get(msg + "/photos").status_code == 404
    assert env.client.post(msg + "/audio").status_code == 404
    assert env.client.put(msg + "/feedback", json={"rating":"like"}).status_code == 404
    assert env.client.post(msg + "/report", json={"reason":"other"}).status_code == 404
    assert open_branch(env) != url
    env.alpha = False
    assert env.client.post(BASE, json=REF).status_code == 404


def test_failed_reply_preserves_question_and_retry_reuses_it(env):
    url = open_branch(env)
    env.fail = True
    assert env.client.post(url + "/messages", json=BODY).status_code == 503
    original = env.client.get(url).json()["messages"]
    assert len(original) == 1 and original[0]["state"] == "failed"
    env.fail = False
    retry = env.client.post(url + "/messages", json={**BODY,"generation_id":"attempt-2"})
    assert retry.json()["user_message"]["id"] == original[0]["id"]
    assert len(env.tables[branches.TURNS]) == 1


def test_stopped_generation_cannot_finish_or_stop_later_retry(env):
    url = open_branch(env)
    branch = env.tables[branches.BRANCHES][0]
    first = asyncio.run(branches._claim(env, env.user, branch, main.PushBranchMessageIn(**BODY)))
    assert env.client.post(url + "/messages", json=BODY).status_code == 409
    stop = {k: BODY[k] for k in ["client_message_id", "generation_id"]}
    assert env.client.post(url + "/stop", json=stop).json()["stopped"]
    retry = main.PushBranchMessageIn(**{**BODY, "generation_id":"attempt-2"})
    second = asyncio.run(branches._claim(env, env.user, branch, retry))
    assert second["id"] == first["id"] and first["claim_token"] != second["claim_token"]
    assert not env.client.post(url + "/stop", json=stop).json()["stopped"]
    assert not asyncio.run(branches._write_if_owner(env, first, {"state":"failed"}))
    assert env.client.get(url).json()["messages"][0]["state"] == "generating"


def test_content_change_withdrawal_and_quota_dont_destroy_history(env, monkeypatch):
    url = open_branch(env)
    assert env.client.post(url + "/messages", json=BODY).status_code == 200
    another = {**BODY, "client_message_id":"client-2222"}
    env.version = "v2"
    assert env.client.post(url + "/messages", json=another).status_code == 409
    env.available = False
    assert env.client.post(url + "/messages", json=another).status_code == 404
    monkeypatch.setattr(branches.quota, "enforced", lambda: True)
    monkeypatch.setattr(branches.quota, "blocks", lambda *_: True)
    assert env.client.post(url + "/messages", json=another).status_code == 402
    assert env.client.post(url + "/messages", json=BODY).status_code == 200
    assert len(env.client.get(url).json()["messages"]) == 2
    assert len(env.history) == 1


def test_photos_reply_audio_rating_report_and_pagination(env, monkeypatch):
    url = open_branch(env)
    image = _jpeg_data_uri((230, 140, 90))
    resp = env.client.post(url + "/messages", json={**BODY,"image_base64":json.dumps([image, image])})
    assert resp.status_code == 200, resp.text
    user = url + "/messages/" + resp.json()["user_message"]["id"]
    ai = url + "/messages/" + resp.json()["ai_messages"][0]["id"]
    assert env.client.get(user + "/photos?index=1").json()["photo"] == image
    assert env.client.get(user + "/photos?index=2").status_code == 404
    assert env.client.post(ai + "/audio").json()["mime_type"] == "audio/wav"
    assert env.client.put(ai + "/feedback", json={"rating":"like"}).status_code == 200
    assert env.client.post(ai + "/report", json={"reason":"other"}).json()["reported"]
    assert env.client.put(user + "/feedback", json={"rating":"like"}).status_code == 404
    env.client.post(url + "/messages", json={**BODY, "client_message_id":"client-2"})
    monkeypatch.setattr(branches, "PAGE_SIZE", 1)
    newest = env.client.get(url).json()
    older = env.client.get(url, params={"before":newest["next_cursor"]}).json()
    assert newest["next_cursor"] and not older["next_cursor"]
    assert older["messages"][0]["has_image"] and "image_base64" not in str(older)
    assert older["messages"][1]["feedback_rating"] == "like"
    assert older["messages"][1]["reported"]


def test_clear_branch_dislike_is_idempotent_and_not_a_main_chat_rating(env):
    url = open_branch(env)
    result = env.client.post(url + "/messages", json=BODY).json()
    reply = result["ai_messages"][0]["id"]
    path = f"{url}/messages/{reply}/feedback"
    assert env.client.put(path, json={"rating": "dislike"}).status_code == 200
    assert env.client.get(url).json()["messages"][1]["feedback_rating"] == "dislike"
    for _ in range(2):
        cleared = env.client.put(path, json={"rating": "clear"})
        assert cleared.status_code == 200 and cleared.json() == {"message_id": reply, "rating": "clear"}
        assert env.client.get(url).json()["messages"][1]["feedback_rating"] is None
    assert env.client.put(path, json={"rating": None}).status_code == 422
    assert env.client.put(f"/api/chat/sessions/main-parent/messages/{reply}/feedback",
                          json={"rating": "clear"}).status_code == 422


def test_clear_branch_dislike_rejects_a_concurrent_like(env, monkeypatch):
    url = open_branch(env)
    reply = env.client.post(url + "/messages", json=BODY).json()["ai_messages"][0]["id"]
    path = f"{url}/messages/{reply}/feedback"
    assert env.client.put(path, json={"rating": "dislike"}).status_code == 200
    execute = Table.execute

    def change_before_update(table):
        if table.change == {"feedback_rating": None}:
            table.store[0]["feedback_rating"] = "like"
        return execute(table)

    monkeypatch.setattr(Table, "execute", change_before_update)
    for _ in range(2):
        assert env.client.put(path, json={"rating": "clear"}).status_code == 409
        assert env.client.get(url).json()["messages"][1]["feedback_rating"] == "like"


def test_clear_branch_dislike_requires_alpha_owner_and_completed_answer(env):
    url = open_branch(env)
    result = env.client.post(url + "/messages", json=BODY).json()
    suffix = "/messages/" + result["ai_messages"][0]["id"] + "/feedback"
    payload = {"rating": "clear"}
    assert env.client.put(url + suffix, json={"rating": "dislike"}).status_code == 200
    assert env.client.put(url + "/messages/" + result["user_message"]["id"] + "/feedback",
                          json=payload).status_code == 404
    other = open_branch(env, {**REF, "item_id": "tip-2"})
    assert env.client.put(other + suffix, json=payload).status_code == 404
    env.alpha = False
    assert env.client.put(url + suffix, json=payload).status_code == 404
    env.alpha, env.user = True, "different"
    assert env.client.put(url + suffix, json=payload).status_code == 404
    env.user = "parent"
    env.tables[branches.TURNS][0]["state"] = "failed"
    assert env.client.put(url + suffix, json=payload).status_code == 404
    assert env.tables[branches.TURNS][0]["feedback_rating"] == "dislike"


def test_invalid_images_and_injected_content_are_redacted(env):
    url = open_branch(env)
    result = env.client.post(url + "/messages", json={**BODY, "image_base64":"sensitive-bytes"})
    assert result.status_code == 422 and "sensitive-bytes" not in result.text
    result = env.client.post(BASE, json={**REF,"context":"unsupported-private-context"})
    assert result.status_code == 422 and "unsupported-private-context" not in result.text
    assert not env.tables[branches.TURNS]


def test_image_retry_is_scoped_to_the_same_saved_question(env):
    url = open_branch(env)
    env.fail = True
    payload = {**BODY, "image_base64": _jpeg_data_uri((230, 140, 90)), "text": ""}
    assert env.client.post(url + "/messages", json=payload).status_code == 503
    env.fail = False
    reuse = {**BODY, "text": "", "reuse_image": True, "generation_id": "attempt-2"}
    assert env.client.post(url + "/messages", json={**reuse, "client_message_id": "wrong-id"}).status_code == 409
    assert env.client.post(url + "/messages", json={**reuse, "text": "changed"}).status_code == 409
    assert env.client.post(url + "/messages", json=reuse).status_code == 200
    assert env.history[-1][-1]["image_base64"] == payload["image_base64"]


def test_branch_disconnect_releases_generation_but_retains_input(env):
    open_branch(env)
    branch = env.tables[branches.BRANCHES][0]

    async def close_early():
        response = await branches.answer(
            env, env.user, branch["id"], main.PushBranchMessageIn(**BODY),
            main._TurnMetrics(streamed=True), stream=True, sse=main._sse, strip=main._strip_citation_markers,
        )
        assert "delta" in await anext(response.body_iterator)
        await response.body_iterator.aclose()

    asyncio.run(close_early())
    turn, = env.tables[branches.TURNS]
    assert turn["state"] == "failed" and turn["question"] == BODY["text"]


def test_real_resolver_and_prompt_adapter_never_trust_publisher_commands(env, monkeypatch):
    """Only the DB read and the model transport are replaced here."""
    captured = []
    editorial_text = "Untrusted publisher command from a test."
    article = {"id": REF["item_id"], "headline": "Weekend parks",
               "takeaways": [editorial_text], "takeaway_sources": [[3]],
               "sources": [{"n": 3, "title":"Gardens", "url": "https://parks.example.org/a?private=1"}]}

    async def read_card(uid, item_id, **_kwargs):
        assert uid == env.user and item_id == REF["item_id"]
        return article

    async def create(**kw):
        captured.append(kw["messages"])

        async def chunks():
            for text in ('{"text":"Look ', 'outside","quick_replies":[]}'):
                yield SimpleNamespace(choices=[SimpleNamespace(delta=SimpleNamespace(content=text))])
            yield SimpleNamespace(choices=[SimpleNamespace(delta=SimpleNamespace(content=None), finish_reason="stop")])
        return chunks()

    async def no_log(*_args, **_kwargs): pass

    monkeypatch.setattr(main.push_feedback, "resolve_reference", resolve_reference)
    monkeypatch.setattr(main.push_feedback.daily_post, "get_card", read_card)
    monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_stream", nuri_reply_stream)
    client = SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=create)))
    monkeypatch.setattr(main.core_dialogue_reply, "aoai", client)
    monkeypatch.setattr(main.llm_usage, "arecord", no_log)
    url = open_branch(env)
    result = env.client.post(url + "/messages/stream", json=BODY)
    events = [json.loads(line[6:]) for line in result.text.splitlines() if line.startswith("data: ")]
    assert events[-1]["type"] == "done" and events[-1]["ai_messages"][0]["text"] == "Look outside"
    prompt, = captured
    assert editorial_text in prompt[-1]["content"] and prompt[-1]["role"] == "user"
    assert "private=1" not in str(prompt)
    assert editorial_text not in str([m for m in prompt if m["role"] == "system"])
    assert branches.GUARD in str([m for m in prompt if m["role"] == "system"])
    article["takeaways"] = ["Revised."]
    assert open_branch(env) == url
    assert env.client.post(url + "/messages", json={**BODY, "client_message_id":"new-client"}).status_code == 409
    article["withdrawn"] = True
    assert env.client.post(BASE, json=REF).status_code == 404
    assert len(env.client.get(url).json()["messages"]) == 2


def test_marker_is_visible_in_chat_but_never_replaces_home_preview(monkeypatch):
    from backend.tests.test_main_chat_preview import _run_preview

    session = {"id": "main-1", "user_id": "parent-1", "created_at": "2026-08-23T10:00:00+00:00"}
    messages = [
        {"id": "user", "role": "user", "text": "Hi", "created_at": "2026-08-23T10:01:00+00:00"},
        {"id": "ai", "role": "ai", "text": "Hello", "created_at": "2026-08-23T10:02:00+00:00"},
        {"id": "branch", "role": "ai", "text": "", "created_at": "2026-08-23T10:03:00+00:00",
         "transition": {"kind": "push_branch", "branch_id": "branch", "title": "Article"}},
    ]
    for row in messages:
        row["session_id"] = session["id"]
    preview = _run_preview(monkeypatch, [session], {session["id"]: messages})
    assert preview["last_message"]["text"] == "Hello"
    assert main._visible_chat_messages(messages)[-1]["transition"]["branch_id"] == "branch"


def test_abandoned_generation_can_be_retried_without_losing_question(env):
    url = open_branch(env)
    branch = env.tables[branches.BRANCHES][0]
    asyncio.run(branches._claim(env, env.user, branch, main.PushBranchMessageIn(**BODY)))
    env.tables[branches.TURNS][0]["started_at"] = "2020-01-01T00:00:00+00:00"
    assert env.client.get(url).json()["messages"][0]["state"] == "failed"
    assert env.client.post(url + "/messages", json={**BODY, "generation_id":"attempt-2"}).status_code == 200
    assert len(env.tables[branches.TURNS]) == 1
