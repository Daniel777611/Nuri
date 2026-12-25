"""Offline contract tests for reviewed U1/U2 reader projection."""

from __future__ import annotations

from copy import deepcopy
import json
from pathlib import Path

import pytest

from backend.feed.reader_v2 import project_reader


SAMPLE_DIR = (Path(__file__).resolve().parents[4] / "Nuri-App-DevTest" / "Nuri推送"
              / "sample-20261225T031718Z-1-001" / "sample")


def _review_sample(name: str) -> dict:
    if not SAMPLE_DIR.is_dir():
        pytest.skip("local review sample is unavailable in this checkout")
    document = json.loads((SAMPLE_DIR / f"{name}.json").read_text(encoding="utf-8"))
    references = json.loads((SAMPLE_DIR / "references.json").read_text(encoding="utf-8"))
    # This mapping exists only in a test fixture. A package-relative path is
    # neither a hosted URL nor proof that the image is licensed for delivery.
    for asset in references["assets"]:
        asset["url"] = "https://fixture.invalid/nuri/" + asset["path"]
        asset.update(status="available", review_status="approved",
                     display_allowed=True, display_license="fixture-only")
    return {"document": document, "references": references,
            "publication": {"status": "ready_for_review", "editorial_review": "pending",
                            "specialist_review": "pending", "published_at": ""}}


@pytest.mark.parametrize("name,source_count,block_count,asset_count", [
    ("U1", 2, 5, 4), ("U2", 3, 14, 1),
])
def test_original_local_review_sample_projects_only_as_marked_preview(
    name, source_count, block_count, asset_count,
):
    bundle = _review_sample(name)
    result = project_reader(bundle, content_id=f"fixture-{name}", preview=True)
    assert result["preview"] is True and result["publishable"] is False
    assert result["published_at"] is None and result["source_status"] == "available"
    assert result["push_template"] == name
    assert len(result["source_index"]) == source_count
    assert len(result["blocks"]) == block_count
    assert len(result["assets"]) == asset_count
    if name == "U1":
        assert result["blocks"][2]["asset_ids"] == ["pot"]
        assert len(result["blocks"][2]["citation_ids"]) == 1
    else:
        assert {b["section_id"] for b in result["blocks"] if b["kind"] == "section"} == {"s1", "s2", "s3", "s4"}
        assert result["blocks"][-1]["kind"] == "summary"
    with pytest.raises(ValueError):
        project_reader(bundle, content_id=f"fixture-{name}")


def test_original_sample_asset_path_alone_is_never_a_display_url():
    bundle = _review_sample("U1")
    bundle["references"]["assets"][0].pop("url")
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="fixture-U1", preview=True)


def _source(index: int) -> dict:
    return {"id": f"src-{index}", "title": f"Original {index}",
            "url": f"https://example.org/articles/{index}", "source_version": "r1"}


def _citation(index: int, source: int) -> dict:
    return {"id": f"cit-{index}", "source_id": f"src-{source}",
            "source_version": "r1", "anchor": f"https://example.org/articles/{source}#part-{index}"}


def _asset(index: int, role: str = "step_illustration") -> dict:
    return {"id": f"img-{index}", "url": f"https://example.org/images/{index}.png",
            "role": role, "alt": f"Action {index}", "caption": f"Figure {index}",
            "license": "editor-owned", "display_allowed": True,
            "review_status": "approved", "status": "available",
            "crop": {"x": index - 1, "y": 0, "width": 1, "height": 1},
            "derived_from": "original-quad", "source_id": "src-1"}


def _u1() -> dict:
    blocks = [{"id": "intro", "kind": "intro", "text": "Here is the situation.",
               "citationIds": ["cit-1"]}]
    for index in range(1, 5):
        blocks.append({"id": f"step-{index}", "kind": "step",
                       "heading": f"Step {index}", "text": f"Do action {index}.",
                       "visualRequired": True, "assetIds": [f"img-{index}"],
                       "citationIds": [f"cit-{2 * index - 1}", f"cit-{2 * index}"]})
    return {
        "document": {"template": "U1", "subtype": "visual_steps", "title": "Four actions",
                     "locale": "zh-CN", "blocks": blocks, "readingMinutes": 3,
                     "reviewFlags": ["specialist_review"]},
        "references": {"sources": [_source(1), _source(2)],
                       "citations": [_citation(i, 1 if i <= 4 else 2) for i in range(1, 9)],
                       "assets": [_asset(i) for i in range(1, 5)]},
        "publication": {"status": "published", "editorial_review": "approved",
                        "specialist_review": "approved", "published_at": "2026-12-25T10:00:00Z"},
    }


def _u2() -> dict:
    blocks = [{"id": "intro", "kind": "intro", "text": "An overview.",
               "asset_ids": ["img-5"], "citationIds": ["cit-1"]}]
    for paragraph in range(1, 13):
        section = 1 + (paragraph - 1) // 3
        blocks.append({"id": f"paragraph-{paragraph}", "kind": "section",
                       "sectionId": f"section-{section}",
                       "heading": f"Chapter {section}" if paragraph % 3 == 1 else "",
                       "text": f"Evidence paragraph {paragraph}.",
                       "citationIds": [f"cit-{1 + (paragraph - 1) % 9}"]})
    blocks.append({"id": "end", "kind": "summary", "heading": "In summary",
                   "text": "One practical next step.", "citationIds": ["cit-1", "cit-3"]})
    return {
        "document": {"template": "U2", "subtype": "experience", "title": "Family experience",
                     "locale": "zh-CN", "blocks": blocks},
        "references": {"sources": [_source(i) for i in range(1, 4)],
                       "citations": [_citation(i, 1 + (i - 1) % 3) for i in range(1, 10)],
                       "assets": [_asset(5, "cover")]},
        "publication": {"status": "published", "editorial_review": "approved",
                        "specialist_review": "pending", "published_at": "2026-12-25T10:00:00Z"},
    }


def test_u1_keeps_step_images_and_second_step_sources_by_id_after_reordering():
    bundle = _u1()
    bundle["references"]["assets"].reverse()
    bundle["references"]["citations"].reverse()
    projected = project_reader(bundle, content_id="content-u1")
    assert projected["content_id"] == "content-u1"
    assert projected["push_template"] == "U1" and projected["locale"] == "zh-CN"
    assert len(projected["blocks"]) == 5 and len(projected["source_index"]) == 2
    assert len(projected["citations"]) == 8 and len(projected["assets"]) == 4
    second = projected["blocks"][2]
    assert second["block_id"] == "step-2"
    assert second["asset_ids"] == ["img-2"]
    assert second["citation_ids"] == ["cit-3", "cit-4"]
    assert {c["citation_id"] for c in projected["citations"] if c["citation_id"] in second["citation_ids"]} == {"cit-3", "cit-4"}
    image = next(asset for asset in projected["assets"] if asset["asset_id"] == "img-2")
    assert image["role"] == "step_illustration" and image["crop"]["x"] == 1
    assert projected["read_aloud_text"].count("Do action 2.") == 1
    assert "cit-3" not in projected["read_aloud_text"]


def test_u2_has_four_sections_and_three_distinct_original_works():
    projected = project_reader(_u2(), content_id="content-u2")
    assert projected["push_template"] == "U2"
    assert len(projected["blocks"]) == 14
    assert len(projected["source_index"]) == 3
    assert len(projected["citations"]) == 9
    assert projected["blocks"][5]["section_id"] == "section-2"
    assert projected["assets"][0]["role"] == "cover"


@pytest.mark.parametrize("mutation", [
    lambda b: b["publication"].update(status="ready_for_review"),
    lambda b: b["publication"].update(editorial_review="pending"),
    lambda b: b["publication"].update(specialist_review="pending"),
    lambda b: b["publication"].update(status="withdrawn"),
    lambda b: b["publication"].update(withdrawn_at="2026-12-25T11:00:00Z"),
    lambda b: b["publication"].update(published_at=""),
])
def test_unpublished_unapproved_or_withdrawn_u1_is_not_a_live_reader(mutation):
    bundle = _u1()
    mutation(bundle)
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u1")


def test_preview_can_show_review_stage_but_never_looks_published():
    bundle = _u1()
    bundle["publication"].update(status="ready_for_review", editorial_review="pending",
                                 specialist_review="pending", published_at="")
    preview = project_reader(bundle, content_id="content-u1", preview=True)
    assert preview["preview"] is True and preview["publishable"] is False
    assert preview["publication_status"] == "preview" and preview["published_at"] is None


def test_specialist_gate_follows_flags_not_visual_template():
    visual = _u1()
    visual["document"]["reviewFlags"] = []
    visual["publication"]["specialist_review"] = "pending"
    assert project_reader(visual, content_id="visual")["push_template"] == "U1"
    explanation = _u2()
    explanation["document"]["reviewFlags"] = ["specialist_review"]
    with pytest.raises(ValueError):
        project_reader(explanation, content_id="explanation")


@pytest.mark.parametrize("mutation", [
    lambda b: b["document"].update(status="needs_sources"),
    lambda b: b["document"].update(issues=[{"code": "age_conflict"}]),
    lambda b: b["publication"].update(issues=[{"code": "review_hold"}]),
    lambda b: b["publication"].update(published_at="not-a-date"),
    lambda b: b["publication"].update(published_at="2999-01-01T00:00:00Z"),
    lambda b: b["references"]["assets"][0].update(display_license="denied", license="denied"),
    lambda b: b["references"]["assets"][0].update(display_license="unknown", license="unknown"),
    lambda b: b["references"]["assets"][0].update(display_license="denied"),
    lambda b: b["references"]["assets"][0].update(source_id=None, origin=""),
    lambda b: b["references"]["assets"][0].update(crop={"x": -1, "y": 0, "width": 10, "height": 10}),
    lambda b: b["references"]["assets"][0].update(crop=[0, 0, 0, 10]),
    lambda b: b["references"]["assets"][0].update(crop=[0, 0, 3.5, 10]),
])
def test_unresolved_state_date_license_and_crop_are_rejected(mutation):
    bundle = _u1()
    mutation(bundle)
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u1")


@pytest.mark.parametrize("mutation", [
    lambda b: b["document"]["blocks"][5].update(citationIds=[]),
    lambda b: b["document"]["blocks"][5].pop("sectionId"),
    lambda b: b["document"]["blocks"].pop(),
])
def test_u2_every_section_and_summary_keep_evidence_and_structure(mutation):
    bundle = _u2()
    mutation(bundle)
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u2")


def test_withdrawn_version_is_not_even_a_preview():
    bundle = _u1()
    bundle["publication"]["status"] = "withdrawn"
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u1", preview=True)


@pytest.mark.parametrize("mutation", [
    lambda b: b["document"]["blocks"][2].update(assetIds=[]),
    lambda b: b["references"]["assets"][1].update(role="cover"),
    lambda b: b["references"]["assets"][1].update(display_allowed=False),
    lambda b: b["references"]["assets"][1].update(license=""),
    lambda b: b["references"]["assets"][1].update(review_status="pending"),
    lambda b: b["references"]["assets"][1].update(status="pending"),
    lambda b: b["references"]["assets"][1].update(block_id="step-4"),
    lambda b: b["document"]["blocks"][2].update(citationIds=[]),
    lambda b: b["references"]["citations"][2].update(source_version="wrong"),
    lambda b: b["references"]["citations"][2].update(block_id="step-4"),
    lambda b: b["references"]["citations"][2].update(status="pending"),
    lambda b: b["references"]["sources"][0].update(status="pending"),
])
def test_required_step_image_and_evidence_must_be_approved_and_located(mutation):
    bundle = _u1()
    mutation(bundle)
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u1")


def test_unreferenced_document_cannot_claim_a_reviewed_reader():
    bundle = _u2()
    for block in bundle["document"]["blocks"]:
        block.pop("citationIds", None)
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u2")


def test_content_version_changes_with_body_and_old_input_is_unchanged():
    bundle = _u2()
    original = deepcopy(bundle)
    before = project_reader(bundle, content_id="content-u2")
    bundle["document"]["blocks"][5]["text"] = "Corrected paragraph."
    after = project_reader(bundle, content_id="content-u2")
    assert before["content_version"] != after["content_version"]
    assert original["document"]["blocks"][5]["text"] == "Evidence paragraph 5."
    assert original["references"]["assets"][0]["role"] == "cover"


def test_source_count_deduplicates_translations_but_not_two_works_on_same_site():
    bundle = _u1()
    bundle["references"]["sources"].append({
        "id": "translated", "title": "Translation of original 1",
        "url": "https://example.org/translations/1", "source_version": "r1",
        "original_work_id": "work-1",
    })
    bundle["references"]["sources"][0]["original_work_id"] = "work-1"
    bundle["references"]["citations"][0]["source_id"] = "translated"
    result = project_reader(bundle, content_id="content-u1")
    assert len(result["source_index"]) == 2
    assert {source["url"] for source in result["source_index"]} == {
        "https://example.org/translations/1", "https://example.org/articles/2",
    }


def test_image_provenance_does_not_inflate_reference_work_count():
    bundle = _u1()
    bundle["references"]["sources"].append(_source(3))
    bundle["references"]["assets"][3]["source_id"] = "src-3"
    result = project_reader(bundle, content_id="content-u1")
    assert len(result["source_index"]) == 2
    image = next(row for row in result["assets"] if row["asset_id"] == "img-4")
    assert image["source_url"] == "https://example.org/articles/3"


@pytest.mark.parametrize("license_value", [
    "link_only", "link-only", "仅可贴链", "fixture-only", "禁止展示",
])
def test_non_display_license_cannot_be_promoted_by_approval_flags(license_value):
    bundle = _u1()
    bundle["references"]["assets"][0].update(
        license=license_value, display_license=license_value,
        display_allowed=True, status="available", review_status="approved",
    )
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u1")
    if license_value == "fixture-only":
        assert project_reader(bundle, content_id="fixture-U1", preview=True)["preview"] is True


@pytest.mark.parametrize("license_value", ["editor-owned", "licensed_display", "CC BY 4.0"])
def test_explicit_display_licenses_remain_usable(license_value):
    bundle = _u1()
    bundle["references"]["assets"][0].update(license=license_value, display_license=license_value)
    assert project_reader(bundle, content_id="content-u1")["source_status"] == "available"


def test_two_required_steps_cannot_borrow_the_same_asset_id():
    bundle = _u1()
    bundle["document"]["blocks"][2]["assetIds"] = ["img-1"]
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u1")


@pytest.mark.parametrize("change", [
    lambda blocks: blocks[9].update(sectionId="section-1"),
    lambda blocks: blocks.insert(2, blocks.pop()),
])
def test_u2_sections_remain_contiguous_and_summary_is_last(change):
    bundle = _u2()
    change(bundle["document"]["blocks"])
    with pytest.raises(ValueError):
        project_reader(bundle, content_id="content-u2")


def test_read_aloud_keeps_identical_text_in_distinct_blocks():
    bundle = _u2()
    bundle["document"]["blocks"][2]["text"] = bundle["document"]["blocks"][1]["text"]
    projected = project_reader(bundle, content_id="content-u2")
    assert projected["read_aloud_text"].count("Evidence paragraph 1.") == 2
