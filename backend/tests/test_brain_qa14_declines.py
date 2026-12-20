"""Synthetic mixed-language resource and optional-search refusals."""

import pytest

from backend.nuri_core import reviewed_content as content


@pytest.mark.parametrize("text", [
    "不要 videos，请给我一篇文章",
    "No more 视频, please find an article",
    "No more 文章，帮我找视频",
    "不要影片請給我文章",
    "No more 视频。Please find an article",
    "不要视频请给我文章",
])
def test_refused_format_does_not_cancel_an_explicit_other_resource(text):
    assert not content.resource_refused(text)


@pytest.mark.parametrize("text", [
    "请不要 search，直接说明怎么做",
    "Please don't 搜索, just explain.",
    "不要搜尋直接说明怎么做",
    "No more 搜索。Please explain directly.",
])
def test_mixed_language_search_decline_blocks_optional_search(text):
    assert content.search_refused(text)
    assert content.skip_optional_search(text)


def test_format_decline_is_not_a_search_decline():
    text = "不要写成文章格式，请帮我查资料"
    assert not content.resource_refused(text)
    assert not content.search_refused(text)
    assert not content.skip_optional_search(text)


def test_refusal_and_positive_request_stay_within_their_own_clause():
    assert content.resource_refused("不要 videos")
    assert content.resource_refused("No more 文章")
    assert content.resource_refused("不要视频，也不要文章")
    assert content.resource_refused("No more 视频。请直接说明怎么做")
    assert not content.resource_refused("No more 视频。Please find an article")
    assert not content.search_refused("Please don't research this; explain the term")
    assert not content.search_refused("我不要推荐文章的格式，但请搜索资料")


def test_explicit_resource_request_remains_available_after_other_format_refusal():
    assert content.explicit_resource_request("不要视频，请给我一篇文章")
    assert content.explicit_resource_request("No more 视频, please find an article")
