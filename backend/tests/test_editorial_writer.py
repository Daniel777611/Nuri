"""Offline fake-provider checks for the public-source editorial writer."""

from __future__ import annotations

import asyncio
from copy import deepcopy
import json
from types import SimpleNamespace

import pytest

from backend.feed import editorial_writer as writer


SOURCES = [
    {"url": "https://example.org/original/a", "title": "Original article A",
     "text": "The original guide explains that the caregiver first washes the vegetables. "
             "After cooking, the caregiver checks that the vegetables are soft before serving."},
    {"url": "https://example.org/original/b", "title": "Original article B",
     "text": "A separate original guide says to let the food cool before offering a small amount. "
             "It also says to watch the child and stop when the child turns away."},
]
QUOTE_A = "the caregiver first washes the vegetables"
QUOTE_B = "let the food cool before offering a small amount"


def _block(bid="step-1", kind="step", *, indices=None, quotes=None, text="先清洗食材，再确认已煮软。"):
    indices = [0, 1] if indices is None else indices
    quotes = ([{"source_index": 0, "quote": QUOTE_A},
               {"source_index": 1, "quote": QUOTE_B}] if quotes is None else quotes)
    return {"block_id": bid, "kind": kind, "text": text, "source_indices": indices,
            "image_required": kind == "step", "chapter_id": None, "chapter_title": None,
            "evidence_quotes": quotes}


def _draft(blocks=None):
    return {"title": "清洗和试温的两步", "summary": "两份来源分别支持清洗与放凉。",
            "blocks": blocks if blocks is not None else [_block()],
            "podcast_script": "先清洗食材，煮软后放凉，再给孩子少量尝试。"}


class FakeClient:
    def __init__(self, data):
        self.data = data
        self.calls = []
        self.options = None
        self.chat = SimpleNamespace(completions=SimpleNamespace(create=self.create))

    def with_options(self, **options):
        self.options = options
        return self

    async def create(self, **kwargs):
        self.calls.append(kwargs)
        if isinstance(self.data, Exception):
            raise self.data
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content=json.dumps(self.data)))],
                               usage=SimpleNamespace(prompt_tokens=120, completion_tokens=80))


@pytest.fixture
def fake(monkeypatch):
    client = FakeClient(_draft())
    usage = []

    async def record(*args, **kwargs):
        usage.append((args, kwargs))

    monkeypatch.setattr(writer.runtime, "aoai", client)
    monkeypatch.setattr(writer.llm_usage, "arecord", record)
    monkeypatch.setattr(writer, "MODEL", "gpt-5.5")
    return client, usage


def _write(**kwargs):
    args = {"sources": deepcopy(SOURCES), "locale": "zh-CN", "content_type": "U1",
            "topic": "食材清洗与试温"}
    args.update(kwargs)
    return asyncio.run(writer.write_edition(**args))


def test_trace_pinpoints_position_without_logging_text_or_model_fields(fake, monkeypatch):
    calls = []
    monkeypatch.setattr(writer.execution_trace, "emit", lambda *a, **kw: calls.append((a, kw)))
    client, _ = fake
    assert _write()
    assert any(a[0] == "段落与引用校验" and kw["position"] == 1 for a, kw in calls)
    client.data["blocks"][0]["evidence_quotes"][0]["quote"] = "not present in any source"
    assert _write() is None
    assert any(a[0] == "写作校验拦截" and kw["position"] == 1 and "逐字" in kw["reason"] for a, kw in calls)
    client.data["blocks"] = []
    assert _write() is None
    assert any(a[0] == "写作版型检查" and kw["blocks"] == 0 for a, kw in calls)
    assert all(value not in repr(calls) for value in (
        "not present in any source", QUOTE_A, SOURCES[0]["url"], client.data["title"]))


def test_one_configured_async_model_call_with_grounded_multisource_output(fake):
    client, usage = fake
    original = deepcopy(SOURCES)
    result = _write()
    assert result == {"title": "清洗和试温的两步", "summary": "两份来源分别支持清洗与放凉。",
                      "subtype": "visual_steps",
                      "blocks": [{"block_id": "step-1", "kind": "step",
                                  "heading": "先清洗食材",
                                  "text": "先清洗食材，再确认已煮软。",
                                  "source_indices": [0, 1], "image_required": True,
                                  "image_requested": False}],
                      "podcast_script": "先清洗食材，煮软后放凉，再给孩子少量尝试。"}
    assert SOURCES == original and len(client.calls) == 1
    call = client.calls[0]
    assert call["model"] == "gpt-5.5" and call["store"] is False
    assert call["response_format"]["json_schema"]["strict"] is True
    schema = call["response_format"]["json_schema"]["schema"]
    assert "subtype" in schema["required"]
    assert {"heading", "image_requested", "chapter_title"} <= set(schema["properties"]["blocks"]["items"]["required"])
    assert client.options["max_retries"] == 0
    assert json.loads(call["messages"][1]["content"])["sources"] == SOURCES
    assert usage[0][0][:2] == ("feed.editorial_writer", "gpt-5.5")
    assert usage[0][1]["status"] == "ok"


@pytest.mark.parametrize("change", [
    lambda d: d["blocks"][0]["source_indices"].append(9),
    lambda d: d["blocks"][0]["evidence_quotes"][0].update(quote="An invented quote"),
    lambda d: d["blocks"][0]["evidence_quotes"].pop(),
    lambda d: d["blocks"][0].update(kind="medical_diagnosis"),
    lambda d: d["blocks"][0].update(block_id=""),
    lambda d: d["blocks"][0].update(source_indices=[0], evidence_quotes=[{"source_index": 0, "quote": QUOTE_A}]),
])
def test_unsupported_or_unverified_model_output_is_rejected(fake, change):
    client, _usage = fake
    data = _draft()
    change(data)
    client.data = data
    # The final case cites only one source despite two useful originals.
    assert _write() is None


def test_media_guide_cannot_silently_drop_a_second_source(fake):
    client, _usage = fake
    client.data = _draft([_block(kind="guide", indices=[0],
                                 quotes=[{"source_index": 0, "quote": QUOTE_A}])])
    assert _write(content_type="U3") is None


@pytest.mark.parametrize("content_type", ["U5", "U7", "other"])
def test_reused_playback_or_unverified_recall_has_no_model_call(fake, content_type):
    client, usage = fake
    assert _write(content_type=content_type) is None
    assert not client.calls and not usage


@pytest.mark.parametrize("bad", [
    {"url": "http://example.org/article", "title": "Short article", "text": "x" * 90},
    {"url": "https://127.0.0.1/secret", "title": "Local data", "text": "x" * 90},
    {"url": "https://[broken", "title": "Malformed address", "text": "x" * 90},
    {"url": "https://example.org/a", "title": "Tiny", "text": "too short"},
])
def test_bad_sources_are_rejected_before_provider_call(fake, bad):
    client, usage = fake
    assert _write(sources=[bad]) is None
    assert not client.calls and not usage


def test_topic_with_account_like_text_is_not_sent(fake):
    client, _usage = fake
    assert _write(topic="parent@example.org 的孩子") is None
    assert not client.calls


def test_u2_requires_chapters_and_a_separate_summary(fake):
    client, _usage = fake
    section = _block("section-1", "section")
    section.update(chapter_id="chapter-1", chapter_title="第一章")
    summary = _block("end", "summary", text="先看清证据适用范围。")
    client.data = _draft([section, summary])
    assert _write(content_type="U2") is not None
    client.data["blocks"].pop()
    assert _write(content_type="U2") is None


def test_u2_cannot_reopen_a_chapter_or_change_its_title(fake):
    client, _usage = fake
    section = dict(_block("first", "section"), chapter_id="a", chapter_title="第一章")
    next_section = dict(section, block_id="second", chapter_id="b", chapter_title="第二章")
    end = _block("end", "summary", text="先看清证据适用范围。")
    for invalid in [
        [next_section, dict(section, block_id="third")],
        [dict(section, block_id="other", chapter_title="变更标题")],
        [_block("extra", "summary")],
        [_block("intro", "intro")],
    ]:
        client.data = _draft([section, *invalid, end])
        assert _write(content_type="U2") is None
    client.data = _draft([section, dict(section, block_id="more"), next_section, end])
    assert _write(content_type="U2") is not None


def test_u1_quick_tip_needs_no_image_but_visual_steps_need_titled_hard_images(fake):
    client, _usage = fake
    tip = _block("tip", "tip", text="先观察食材软硬，再决定是否继续。")
    client.data = dict(_draft([tip]), subtype="quick_tip")
    result = _write()
    assert result["subtype"] == "quick_tip"
    assert result["blocks"][0]["image_required"] is False
    intro = dict(_block("intro", "intro"), heading=None, image_requested=True)
    step = dict(_block("step", "step"), heading="检查软硬", image_requested=False)
    client.data = dict(_draft([intro, step]), subtype="visual_steps")
    result = _write()
    assert result["blocks"][0]["image_requested"] is True
    assert result["blocks"][1]["heading"] == "检查软硬"
    assert result["blocks"][1]["image_required"] is True
    for invalid in [dict(step, heading=None), dict(step, image_required=False),
                    dict(step, image_requested=True)]:
        client.data = dict(_draft([intro, invalid]), subtype="visual_steps")
        assert _write() is None
    client.data = dict(_draft([step]), subtype="quick_tip")
    assert _write() is None
    client.data["subtype"] = ""
    assert _write() is None


def test_u2_four_chapters_fourteen_blocks_and_optional_first_intro_cover(fake):
    client, _usage = fake
    intro = dict(_block("intro", "intro"), image_requested=True)
    sections = []
    for chapter, count in enumerate((3, 3, 4, 2), start=1):
        for paragraph in range(count):
            sections.append(dict(_block(f"s{chapter}-{paragraph}", "section"),
                                 chapter_id=f"s{chapter}",
                                 chapter_title=f"第{chapter}章" if paragraph == 0 else None))
    end = _block("end", "summary", text="先依据材料选一种可试的回应。")
    client.data = dict(_draft([intro, *sections, end]), subtype="experience")
    result = _write(content_type="U2")
    assert result and result["subtype"] == "experience" and len(result["blocks"]) == 14
    assert result["blocks"][0]["image_requested"] is True
    assert [b["chapter_title"] for b in result["blocks"] if b["kind"] == "section"] == [
        "第1章", None, None, "第2章", None, None, "第3章", None, None, None, "第4章", None,
    ]
    assert result["blocks"][-1]["kind"] == "summary"
    client.data["subtype"] = "synthesis"
    client.data["blocks"][0]["image_requested"] = False
    assert _write(content_type="U2") is not None
    client.data["blocks"][1]["image_requested"] = True
    assert _write(content_type="U2")["blocks"][1]["image_requested"] is True
    client.data["blocks"][2]["image_requested"] = True  # continuation must not repeat an illustration
    assert _write(content_type="U2") is None
    client.data["blocks"][2]["image_requested"] = False
    client.data["blocks"][1]["image_requested"] = False
    client.data["blocks"][2]["evidence_quotes"][0]["quote"] = "invented first person account"
    assert _write(content_type="U2") is None


def test_u2_repeated_legacy_chapter_title_is_displayed_once(fake):
    client, _usage = fake
    first = dict(_block("first", "section"), chapter_id="chapter-1", chapter_title="缘起")
    second = dict(_block("second", "section"), chapter_id="chapter-1", chapter_title="缘起")
    client.data = _draft([first, second, _block("end", "summary")])
    result = _write(content_type="U2")
    assert result["blocks"][0]["chapter_title"] == "缘起"
    assert result["blocks"][1]["chapter_title"] is None


@pytest.mark.parametrize("extra", [
    {"status": "approved"},
    {"reviewFlags": []},
    {"publication": {"status": "published"}},
    {"preview": True},
    {"withdrawn": False},
])
def test_unrecognized_approval_or_publication_fields_are_rejected(fake, extra):
    client, _usage = fake
    client.data = {**_draft(), **extra}
    assert _write() is None


def test_unrecognized_nested_review_fields_are_rejected(fake):
    client, _usage = fake
    data = _draft()
    data["blocks"][0]["publication"] = "approved"
    client.data = data
    assert _write() is None
    data = _draft()
    data["blocks"][0]["evidence_quotes"][0]["reviewFlags"] = ["passed"]
    client.data = data
    assert _write() is None


def test_u1_intro_only_first_and_caution_only_last(fake):
    client, _usage = fake
    intro = _block("intro", "intro")
    step = _block("step", "step")
    caution = _block("caution", "caution")
    client.data = _draft([intro, step, caution])
    assert _write() is not None
    for blocks in ([step, intro], [intro, intro, step], [caution, step],
                   [intro, caution, step]):
        client.data = _draft(blocks)
        assert _write() is None


def test_u2_intro_only_first_even_before_first_chapter(fake):
    client, _usage = fake
    intro = _block("intro", "intro")
    section = dict(_block("section", "section"), chapter_id="chapter-1", chapter_title="开头")
    end = _block("end", "summary")
    client.data = _draft([intro, section, end])
    assert _write(content_type="U2") is not None
    client.data = _draft([intro, dict(intro, block_id="intro-2"), section, end])
    assert _write(content_type="U2") is None


@pytest.mark.parametrize("content_type,kind", [("U3", "guide"), ("U4", "guide"), ("U6", "activity")])
def test_media_and_activity_keep_their_own_kind(fake, content_type, kind):
    client, _usage = fake
    client.data = _draft([_block(kind=kind)])
    assert _write(content_type=content_type)["blocks"][0]["kind"] == kind


def test_english_output_and_provider_failure(fake):
    client, usage = fake
    english = _draft()
    english.update(title="Wash, cook and cool", summary="Two sources support washing and cooling.",
                   podcast_script="First wash, then cook until soft and let the food cool.")
    client.data = english
    assert _write(locale="en")["title"] == "Wash, cook and cool"
    client.data = RuntimeError("synthetic provider failure")
    assert _write(locale="en") is None
    assert usage[-1][1]["status"] == "error"


def test_unquoted_numeric_claims_in_block_or_narration_are_rejected(fake):
    client, _usage = fake
    claim = _draft()
    claim["blocks"][0]["text"] += "每天 3 次。"
    client.data = claim
    assert _write() is None
    claim = _draft()
    claim["podcast_script"] += "每次 3 毫升。"
    client.data = claim
    assert _write() is None
    public = deepcopy(SOURCES)
    public[0]["text"] += " The original guide specifies 3 measured portions."
    claim["podcast_script"] = "依据原文，可分为 3 份。"
    client.data = claim
    assert _write(sources=public) is not None


def test_unknown_locale_duplicate_source_and_missing_client_never_call(fake, monkeypatch):
    client, usage = fake
    assert _write(locale="fr") is None
    assert _write(sources=[SOURCES[0], SOURCES[0]]) is None
    assert not client.calls and not usage
    monkeypatch.setattr(writer.runtime, "aoai", None)
    assert _write() is None
