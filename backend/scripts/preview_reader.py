"""Local-only Mac/Book contract preview. Never imported by the deployed API.

python -m backend.scripts.preview_reader /path/to/sample
Assets from the operator-supplied design kit are served on loopback only.
No database, translation, TTS generation, delivery or publication.
"""
import argparse
import json
import struct
from pathlib import Path

from fastapi import FastAPI, HTTPException
from fastapi.responses import FileResponse

from backend.feed.reader_v2 import project_reader


def preview_app(sample: Path):
    root = sample.resolve(strict=True)
    allowed = {"steps.png", "cover.png"}
    paths = {name: (root / "assets" / name).resolve(strict=True) for name in allowed}
    if any(not p.is_relative_to(root) for p in paths.values()):
        raise ValueError("Asset outside sample")
    def read(name):
        p = (root / name).resolve(strict=True)
        if not p.is_relative_to(root):
            raise ValueError("Document outside sample")
        return json.loads(p.read_text(encoding="utf-8-sig"))

    refs = read("references.json")
    for source in refs["sources"]:
        source["url"] = source["canonicalUrl"]
    for asset in refs["assets"]:
        name = next((n for n in paths if asset.get("path") == "assets/" + n), None)
        if not name:
            raise ValueError("Unknown sample asset")
        with paths[name].open("rb") as f:
            header = f.read(24)
        if header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
            raise ValueError("Invalid sample PNG")
        width, height = struct.unpack(">II", header[16:24])
        # Harness-only display receipts for the local fixture. They are NOT
        # editorial or specialist approval and never enter the pool.
        x, y, w, h = asset["xywh"]
        asset.update(url=f"https://sample.invalid/assets/{name}", caption=asset["origin"],
                     width=width, height=height, crop=dict(x=x,y=y,width=w,height=h),
                     license="fixture-only", status="available", review_status="approved", display_allowed=True)
    def draft(template):
        doc = read(template + ".json")
        result = project_reader({"document": doc, "references": refs,
                                 "publication": {"status": "ready_for_review"}},
                                content_id="sample-" + template.lower(), preview=True)
        for asset in result["assets"]:
            asset["url"] = "/assets/" + asset["url"].rsplit("/", 1)[1]
        return result
    u1, u2 = draft("U1"), draft("U2")
    app = FastAPI(title="NURI reader design fixture (not a feed)")

    @app.get("/api/feed/daily-post/sample-u1")
    def short():
        return {"state": "ready", "day": None, "card": {"id": "sample-u1", **u1}}

    @app.get("/api/feed/sample-u2/detail")
    def long_read():
        return {"id": "sample-u2", **u2}

    @app.get("/assets/{name}")
    def asset_file(name: str):
        if name not in paths:
            raise HTTPException(404)
        return FileResponse(paths[name], media_type="image/png")

    return app


if __name__ == "__main__":
    import uvicorn
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sample", type=Path)
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    uvicorn.run(preview_app(args.sample), host="127.0.0.1", port=args.port)
