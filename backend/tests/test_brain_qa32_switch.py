"""Offline product-category routing after an explicit refusal or switch."""

import pytest

from backend.product_recommendations import requested_recommendations


PRIOR_TOYS = [
    {"role": "user", "text": "推荐玩具"},
    {"role": "ai", "text": "这里是玩具商品卡片。", "transition": {"kind": "product_comparison"}},
]


@pytest.mark.parametrize("text", [
    "不要再推荐玩具了。",
    "请不要推荐玩具。",
    "Don't recommend toys anymore.",
    "No more toy recommendations, please.",
])
def test_explicit_category_refusal_is_not_a_product_request(text):
    assert requested_recommendations(text, PRIOR_TOYS) is None


@pytest.mark.parametrize("text", [
    "不要玩具了，改成绘本，给我图片和链接。",
    "不要再推荐玩具了，改成推荐绘本。",
    "No toys, just recommend books.",
    "Don't recommend toys; recommend picture books instead.",
])
def test_switch_from_toys_to_books_drops_declined_category(text):
    request = requested_recommendations(text, PRIOR_TOYS)
    assert request is not None
    assert request.categories == ("books",)


@pytest.mark.parametrize("text", [
    "请同时推荐绘本和玩具，给我图片和链接。",
    "Please recommend both books and toys, with images and links.",
])
def test_explicit_request_for_both_categories_keeps_both(text):
    request = requested_recommendations(text, [])
    assert request is not None
    assert request.categories == ("books", "toys")
