"""Offline shopping discovery and retailer media checks for common child products."""

import asyncio
import json

import httpx
import pytest

from backend import product_recommendations as products
from backend.websearch import SearchResult


@pytest.mark.parametrize("text,category", [
    ("需要 baby gates,你可以推荐一些产品吗？", "safety_gates"),
    ("给我推荐儿童安全门栏，带图片和链接", "safety_gates"),
    ("請推薦樓梯安全門欄的圖片與連結", "safety_gates"),
    ("Could you recommend a stair gate with a photo and link?", "safety_gates"),
    ("I want to buy a baby gate for the stairs", "safety_gates"),
    ("我想买儿童安全门栏", "safety_gates"),
    ("Recommend a playpen with a store link", "playpens"),
    ("推荐婴儿游戏围栏的图片", "playpens"),
    ("推荐儿童床护栏和商品链接", "bed_rails"),
    ("Find me cabinet locks for babyproofing", "cabinet_locks"),
])
def test_explicit_child_product_request_is_discovered(text, category):
    request = products.requested_recommendations(text, [])
    assert request and category in request.categories


def test_short_image_link_followup_uses_last_card_subject():
    history = [
        {"role": "user", "text": "推荐 baby gates"},
        {"role": "ai", "text": "下面是商品卡片。", "transition": {"kind": "product_comparison"}},
    ]
    request = products.requested_recommendations("把刚才这些的图片和链接给我", history)
    assert request and request.categories == ("safety_gates",)


@pytest.mark.parametrize("text", [
    "The payment gateway is down, please find a fix",
    "请推荐花园门栏的油漆",
    "Buy IKEA high chair ANTILOP",
    "Can you recommend a video about baby gates?",
    "推荐 baby gate，顺便告诉我阿莫西林的用量",
    "推荐处方药和 baby gate",
])
def test_unrelated_or_restricted_requests_are_not_shopping_discovery(text):
    assert products.requested_recommendations(text, []) is None


def test_verified_gate_catalog_photo_and_link_survive_merchant_access_limit():
    calls = []

    def handle(request):
        calls.append(str(request.url))
        if request.headers.get("accept") == "image/*":
            return httpx.Response(200, headers={"Content-Type": "image/jpeg"})
        return httpx.Response(429)

    async def run():
        request = products.requested_recommendations("推荐 baby gates 的图片和链接", [])
        assert request
        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
            return await products.recommendation_transition(request, "", client=client)

    cards = asyncio.run(run())
    assert cards and cards["kind"] == "product_comparison"
    assert cards["status"] == "links_only"
    assert cards["checked_at"].startswith("2026-12-20")
    assert len(cards["offers"]) == 2
    offer = cards["offers"][0]
    assert offer["url"] == "https://www.walmart.com/ip/1267364180"
    assert offer["image_url"].startswith("https://i5.walmartimages.com/seo/Toddleroo-by-North-States-")
    second = cards["offers"][1]
    assert second["url"] == "https://www.walmart.com/ip/19180505460"
    assert second["image_url"].startswith("https://i5.walmartimages.com/seo/Regalo-Extra-Wide-")
    assert {offer["url"], offer["image_url"], second["url"], second["image_url"]} == set(calls)
    assert offer["price_amount"] is None and cards["best_price_url"] is None


def test_verified_listing_without_a_photo_keeps_link_only_and_uses_public_query():
    seen = []
    page = "https://www.amazon.co.uk/dp/B000000001"

    class Provider:
        name = "fixture"

        async def search(self, request):
            seen.append(request)
            return [SearchResult("Baby safety gate", page)]

    def handle(request):
        assert str(request.url) == page
        product = {"@type": "Product", "name": "Example Baby Safety Gate", "url": page}
        html = '<script type="application/ld+json">' + json.dumps(product) + "</script>"
        return httpx.Response(200, headers={"Content-Type": "text/html"}, text=html)

    async def run():
        request = products.requested_recommendations("推荐 baby gates 给小九，邮箱 secret@example.com", [])
        assert request
        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
            return await products.recommendation_transition(request, "", locale="en-GB",
                                                            client=client, provider=Provider())

    cards = asyncio.run(run())
    assert seen and seen[0].query == "baby safety gates"
    assert seen[0].include_domains == ("amazon.co.uk",)
    assert cards and cards["status"] == "links_only"
    assert [(offer["url"], offer["image_url"], offer["price_amount"]) for offer in cards["offers"]] == [
        (page, None, None),
    ]


def test_irrelevant_retailer_hit_with_gate_in_snippet_is_not_product_card():
    seen = []

    class Provider:
        name = "fixture"

        async def search(self, request):
            seen.append(request)
            return [SearchResult("Dog harness", "https://www.amazon.co.uk/dp/B000000002",
                                 snippet="You may also like a baby gate")]

    async def run():
        request = products.requested_recommendations("推荐 baby gates", [])
        async with httpx.AsyncClient(transport=httpx.MockTransport(lambda _: httpx.Response(403))) as client:
            return await products.recommendation_transition(request, "", locale="en-GB",
                                                            client=client, provider=Provider())

    assert asyncio.run(run()) is None
    assert seen
