"""Loopback only. Synthetic HTTP harness for the iOS reader, no database or model.

Run python -m backend.scripts.preview_editorial from the repository root.
Never included in the ASGI app. Test colours distinguish image identities;
they are NOT article illustrations and cannot be published.
"""
import io
from urllib.parse import urlsplit

from fastapi import FastAPI, Header, HTTPException, Response
from PIL import Image

from backend.feed import editorial, editorial_art


def _fixture(template: str):
    is_short = template == "U1"
    art, blocks = [], []
    colors = ("coral", "teal", "gold", "purple")
    for i, color in enumerate(colors):
        bio = io.BytesIO()
        Image.new("RGB", (768, 512), color).save(bio, format="JPEG")
        asset = editorial_art._encode(bio.getvalue(), "step" if is_short else "chapter")
        key = f"part-{i + 1}"
        asset.update(block_id=key, role="step_illustration" if is_short else "chapter_illustration")
        art.append(asset)
        block = {"block_id": key, "kind": "step" if is_short else "section",
                 "text": f"合成联调 · {color}", "source_indices": [i % (2 if is_short else 3)],
                 "image_required": True}
        if not is_short:
            block.update(chapter_id=key, chapter_title=f"第 {i + 1} 章")
        blocks.append(block)
    if not is_short:
        blocks.append(dict(block_id="end", kind="summary", text="合成小结", source_indices=[0, 1, 2]))
    edition = {"title": f"{template} · 仅限合成联调", "summary": "仅限模拟器",
               "blocks": blocks, "art": art, "template": template,
               "podcast_script": "这是一段同版本的合成联调播客稿。"}
    data = dict(id="demo-" + template.lower(), locale="zh-CN",
                sources=[dict(title=f"合成资料 {i}", url=f"https://example.invalid/{i}",
                              source_version="fixture", origin="web") for i in range(2 if is_short else 3)])
    dto = editorial.render(data, edition)
    dto.update(preview=True, publishable=False, publication_status="synthetic")
    for asset in dto["assets"]:
        asset["url"] = urlsplit(asset["url"]).path
        asset["license"] = "fixture-only"
    return dto, {a["asset_id"]: editorial_art.decode(a) for a in art}


def preview_app():
    app = FastAPI(title="NURI – local synthetic HTTP only")
    rows = {"demo-" + t.lower(): _fixture(t) for t in ("U1", "U2")}

    @app.get("/api/feed/daily-post/{row_id}")
    def read(row_id: str):
        if row_id not in rows:
            raise HTTPException(404)
        return {"state": "ready", "card": rows[row_id][0]}

    @app.get("/api/feed/daily-post/{row_id}/assets/{asset_id}")
    def asset(row_id: str, asset_id: str, x_fixture: str = Header(default="")):
        if x_fixture != "owner" or row_id not in rows or asset_id not in rows[row_id][1]:
            raise HTTPException(404)
        return Response(rows[row_id][1][asset_id], media_type="image/jpeg",
                        headers={"Cache-Control": "private, no-store"})
    return app


if __name__ == "__main__":
    import uvicorn
    uvicorn.run(preview_app(), host="127.0.0.1", port=8766)
