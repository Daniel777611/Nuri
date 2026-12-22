"""Offline ordinal follow-ups must select the displayed product card only."""

import asyncio

import pytest

from backend.product_recommendations import (
    recommendation_transition,
    requested_recommendations,
)


INITIAL = "请推荐 baby gates 的图片和链接"


def _cards(text, history):
    request = requested_recommendations(text, history)
    assert request is not None, f"shopping follow-up was lost: {text}"
    assert request.categories == ("safety_gates",)
    cards = asyncio.run(recommendation_transition(
        request, "", catalog_only=True, locale="zh-CN",
    ))
    assert cards is not None
    return cards


@pytest.fixture
def two_gates():
    cards = _cards(INITIAL, [])
    assert len(cards["offers"]) == 2
    assert len({offer["url"] for offer in cards["offers"]}) == 2
    assert all(offer["url"] and offer["image_url"] for offer in cards["offers"])
    return cards


@pytest.mark.parametrize("reverse", [False, True], ids=["catalog-order", "reversed-display"])
@pytest.mark.parametrize("text,index", [
    ("只要第二个的图片和链接", 1),
    ("发我第二个的图片和链接", 1),
    ("第二个多少钱？", 1),
    ("Send me the first link please", 0),
])
def test_ordinal_followup_returns_only_the_displayed_offer(two_gates, reverse, text, index):
    displayed = list(two_gates["offers"])
    if reverse:
        displayed.reverse()
    history = [
        {"role": "user", "text": INITIAL},
        {"role": "ai", "text": "下面是两款安全门。",
         "transition": {**two_gates, "offers": displayed}},
    ]

    followup = _cards(text, history)
    assert len(followup["offers"]) == 1
    selected = followup["offers"][0]
    expected = displayed[index]
    assert (selected["url"], selected["image_url"]) == (
        expected["url"], expected["image_url"],
    )
    assert selected["url"] != displayed[1 - index]["url"]
