"""Synthetic parent correction polarity at the rolling-summary write boundary."""

import pytest

from backend.nuri_core import state_store
from backend.tests.test_brain_qa9_summary import _model


CASES = [
    (
        "家长：不是游泳，是画画。",
        "孩子不是画画。",
        "孩子喜欢画画。",
    ),
    (
        "家长：I meant painting, not swimming.",
        "The child likes swimming.",
        "The child likes painting.",
    ),
    (
        "家长：It is not bedtime, but breakfast.",
        "The child eats at bedtime.",
        "The child eats breakfast.",
    ),
    (
        "家長：孩子沒有玩沙。",
        "孩子有玩沙。",
        "孩子沒有玩沙。",
    ),
    (
        "家长：不是游泳，是画画。\n家长：抱歉，不是画画，是唱歌。",
        "孩子不是唱歌。",
        "孩子喜欢唱歌。",
    ),
    (
        "家长：孩子喜欢游泳。\nNURI：不是游泳，是画画。",
        "家长确认孩子喜欢画画。",
        "家长说孩子喜欢游泳；Nuri 建议画画。",
    ),
]


@pytest.mark.parametrize("transcript,wrong,faithful", CASES)
def test_wrong_parent_polarity_or_source_is_rejected(monkeypatch, transcript, wrong, faithful):
    previous = "已保存的可信摘要"
    model = _model(monkeypatch, wrong)
    assert state_store.summarize_sync(transcript, previous) == previous
    assert len(model.calls) == 1


@pytest.mark.parametrize("transcript,wrong,faithful", CASES)
def test_faithful_parent_polarity_and_source_is_accepted(monkeypatch, transcript, wrong, faithful):
    previous = "已保存的可信摘要"
    model = _model(monkeypatch, faithful)
    assert state_store.summarize_sync(transcript, previous) == faithful
    assert len(model.calls) == 1
