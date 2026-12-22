"""Card-order, history boundaries and exact listing checks, with synthetic turns only."""
import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest

from backend import main, product_recommendations as products
from backend.tests.test_brain_qa17_direct import alpha
from backend.tests.test_product_recommendations import product_markup


def _history(text="推荐绘本", **overrides):
    request = products.requested_recommendations(text, [])
    transition = asyncio.run(products.recommendation_transition(request, "", catalog_only=True))
    return [{"role": "user", "text": text},
            {"role": "ai", "text": "下方是卡片。", "transition": {**transition, **overrides}}]


def _pick(history, text):
    request = products.requested_recommendations(text, history + [{"role": "user", "text": text}])
    assert request
    return asyncio.run(products.recommendation_transition(request, "", catalog_only=True))


@pytest.mark.parametrize("text,index", [
    ("請給我第２本的圖片和連結", 1), ("把第 3 个的封面发给我", 2), ("最后一本多少钱？", -1),
    ("Give me the link for the 3rd one", 2), ("How much is the last one?", -1),
    ("第三款的购买链接", 2), ("发一下第一张卡片的商品链接", 0),
])
def test_selected_edition_survives_another_followup(text, index):
    history = _history()
    chosen = history[-1]["transition"]["offers"][index]
    result = _pick(history, text)
    assert result["offers"] == [chosen]
    history += [{"role": "user", "text": text}, {"role": "ai", "transition": result}]
    assert _pick(history, "这个多少钱？")["offers"] == [chosen]
    assert _pick(history, "能再给我这些的图片和链接吗？")["offers"] == [chosen]


@pytest.mark.parametrize("text", ["第0个多少钱？", "第5个多少钱？", "给我第99本的链接", "第三个和第四个的图片和链接",
                                  "Send the 7th link", "不要第二本的图片和链接"])
def test_ambiguous_missing_or_negative_does_not_restart_discovery(alpha, monkeypatch, text):
    history = _history()
    assert products.requested_recommendations(text, history) is None
    turn = SimpleNamespace(msgs=history)
    body = main.UserMessageIn(text=text, compare_products=True, include_media=True)
    assert main._is_product_turn(body, turn)
    assert not main._turn_media_kinds(body, turn)
    monkeypatch.setattr(main, "_product_research_permitted", AsyncMock(return_value=True))
    lookup = AsyncMock(return_value=None)
    monkeypatch.setattr(main, "lookup_product_comparison", lookup)
    asyncio.run(main._find_turn_products(body, "fixture"))
    lookup.assert_not_awaited()


@pytest.mark.parametrize("barrier", ["session_id", "user_id", "other_turn", "pending_user", "no_results",
                                     "is_medication", "restricted", "bad_url", "malformed", "absent"])
def test_unsafe_or_unrelated_previous_cards_are_not_followed(barrier):
    history = _history()
    transition = history[-1]["transition"]
    if barrier in ("user_id", "session_id"):
        history[0][barrier], history[1][barrier] = "first", "other"
    elif barrier == "other_turn":
        history.extend([{"role": "user", "text": "聊睡眠吧"}, {"role": "ai", "text": "好的"}])
    elif barrier == "pending_user":
        history.append({"role": "user", "text": "另一个问题"})
    elif barrier == "is_medication":
        transition[barrier] = True
    elif barrier in ("no_results", "restricted"):
        transition["status"] = barrier
    elif barrier == "bad_url":
        transition["offers"][1]["url"] = "https://example.invalid/b"
    elif barrier == "malformed":
        transition["offers"][1] = None
    else:
        transition.pop("offers")
    text = "只要第二个的图片和链接"
    assert products.requested_recommendations(text, history + [{"role": "user", "text": text}]) is None


@pytest.mark.parametrize("status", [200, 404, 410, 429])
def test_only_recheck_one_verified_edition_without_stale_price_or_substitutions(status):
    history = _history()
    selected = history[-1]["transition"]["offers"][1]
    selected.update(price_amount="777.77", currency="USD", availability="in_stock")
    request = products.requested_recommendations("第二本多少钱？", history)
    assert request
    calls = []

    def retailer(req):
        calls.append(str(req.url))
        if req.headers.get("accept") == "image/*":
            return httpx.Response(200, headers={"content-type": "image/jpeg"})
        if status != 200:
            return httpx.Response(status)
        return product_markup(str(req.url), "Dear Zoo", "7.99", "USD", isbn="9781416947370")

    provider = SimpleNamespace(search=AsyncMock(return_value=[]))

    async def resolve():
        async with httpx.AsyncClient(transport=httpx.MockTransport(retailer)) as client:
            return await products.recommendation_transition(request, "", client=client, provider=provider)

    result = asyncio.run(resolve())
    assert sorted(calls) == sorted([selected["url"], selected["image_url"]])
    provider.search.assert_not_awaited()
    if status in (404, 410):
        assert result is None
    else:
        offer, = result["offers"]
        assert offer["url"] == selected["url"]
        assert offer["price_amount"] == ("7.99" if status == 200 else None)
        assert result["status"] == ("ready" if status == 200 else "links_only")


@pytest.mark.parametrize("text", ["这个多少钱？", "How much does it cost?", "這款多少錢？"])
def test_unresolved_singular_price_cannot_become_an_unrelated_sku(text):
    assert products.requested_recommendations(text, _history()) is None
    assert products.block_exact_fallback(text)


@pytest.mark.parametrize("text", ["给宝宝推荐第一本绘本，附上图片和链接", "Find me links for my baby's first book"])
def test_first_book_is_not_a_position_when_asking_for_new_recommendations(text):
    result = products.requested_recommendations(text, _history("推荐玩具"))
    assert result and result.categories == ("books",) and not result.selected_url


def test_exact_new_product_does_not_inherit_last_single_listing():
    history = _history("推荐 Dear Zoo 绘本")
    assert not products.requested_recommendations("Just compare prices for IKEA ANTILOP", history)
    assert not products.requested_recommendations("给我第二个 Dear Zoo 的图片和链接", _history("推荐玩具"))
    assert not products.requested_recommendations("给我第一个 Dear Zoo 的图片和链接", _history())
    assert not products.requested_recommendations("发我第二个视频的链接", history)


@pytest.mark.parametrize("state", ["disabled", "revoked", "storage_error", "unsafe", "legacy"])
def test_selection_obeys_current_privacy_and_safety(alpha, monkeypatch, state):
    turn = SimpleNamespace(msgs=_history(), owner_uid="fixture", context_hints={})
    transition = AsyncMock(return_value=None)
    monkeypatch.setattr(products, "recommendation_transition", transition)
    monkeypatch.setattr(main.stores, "get_privacy", AsyncMock(
        side_effect=RuntimeError() if state == "storage_error" else None,
        return_value={"allow_history_training": True, "allow_external_content_research": state != "revoked"}))
    context = main._ReplyContext(evidence=SimpleNamespace(risk_tier="urgent" if state == "unsafe" else "none"))
    flags = {} if state == "legacy" else {"compare_products": state != "disabled"}
    body = main.UserMessageIn(text="给我第二本的图片和链接", include_media=True, **flags)
    request = main._turn_product_recommendations(body, turn)
    if state == "disabled":
        assert not request and not main._turn_media_kinds(body, turn)
    else:
        assert request
        asyncio.run(main._find_turn_attachment(body, turn, context, request))
    if state == "legacy":
        assert transition.await_args.kwargs["catalog_only"] is True
    else:
        transition.assert_not_awaited()


@pytest.mark.parametrize("status", [200, 404, 429])
def test_dynamic_card_only_reads_current_listing_and_new_photo(status):
    url = "https://www.amazon.co.uk/dp/B000000001"
    photo = "https://m.media-amazon.com/images/I/Synthetic.jpg"
    history = _history("推荐 baby gates")
    history[-1]["transition"]["offers"][1] = {
        "url": url, "title": "old title", "price_amount": "999", "image_url": "https://example.invalid/old",
    }
    request = products.requested_recommendations("How much is the second one?", history)
    assert request
    assert asyncio.run(products.recommendation_transition(request, "", catalog_only=True)) is None
    calls = []

    def retailer(req):
        calls.append(str(req.url))
        if str(req.url) == photo:
            return httpx.Response(200, headers={"content-type": "image/jpeg"})
        assert str(req.url) == url
        if status == 200:
            return product_markup(url, "New gate", "13.00", "GBP", image=photo)
        return httpx.Response(status)

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(retailer)) as client:
            return await products.recommendation_transition(request, "", client=client)

    result = asyncio.run(run())
    if status != 200:
        assert not result and calls == [url]
        return
    assert calls == [url, photo]
    offer, = result["offers"]
    assert offer["title"] == "New gate" and offer["image_url"] == photo and offer["url"] == url
    assert offer["price_amount"] == "13.00" and offer["currency"] == "GBP"


def test_specific_new_link_request_is_not_an_ordinal_followup():
    text = "Send me a link for IKEA ANTILOP"
    assert not products.requested_recommendations(text, _history("推荐 Dear Zoo 绘本"))
    assert not products.block_exact_fallback(text)
