"""Publication checks for new daily editions, independent from the history reader."""
import re
from hashlib import sha256
from urllib.parse import parse_qsl, urlencode, urlsplit

_HAN = re.compile(r"[\u3400-\u9fff]")


def key(text):
    return sha256(re.sub(r"[\W_]+", "", text.casefold()).encode()).hexdigest()


def work(url):
    u = urlsplit(url)
    query = sorted((k, v) for k, v in parse_qsl(u.query)
                   if not k.lower().startswith("utm_") and k.lower() not in {"fbclid", "gclid"})
    return u.hostname, u.path.rstrip("/"), urlencode(query)


class Recent(set):
    """Keep the existing URL exclusion contract; never fetch historical art blobs."""
    def __init__(self, rows):
        super().__init__()
        self.identities = set()
        for row in rows:
            card = row.get("card") or {}
            for url in [row.get("source_url"), *(s.get("url") for s in
                       (row.get("evidence") or card.get("sources") or []) if isinstance(s, dict))]:
                if url:
                    self.add(url)
            for value in (row.get("headline") or card.get("headline"),
                          row.get("daily_title") or (card.get("_edition") or {}).get("title")):
                if value:
                    self.identities.add(key(value))
            if row.get("daily_text") or card.get("_daily_text"):
                self.identities.add(row.get("daily_text") or card["_daily_text"])
        self.works = {work(url) for url in self}


def body(edition):
    return "\n".join(b["text"] for b in edition["blocks"])


def problem(edition, template, locale, recent=None):
    if not edition:
        return "draft_invalid"
    past = getattr(recent, "identities", ())
    if key(edition["title"]) in past or key(body(edition)) in past:
        return "repeat_copy"
    if not locale.startswith("zh"):
        return None
    blocks = edition["blocks"]
    texts = [b["text"] for b in blocks]
    units = len(_HAN.findall("".join(texts)))
    # Do not count copied paragraphs, repeated sentences, headings, or the podcast as depth.
    if len({key(t) for t in texts}) != len(texts):
        return "repeat_paragraph"
    sentences = [key(t) for t in re.split(r"[。！？\n]", body(edition)) if len(_HAN.findall(t)) >= 15]
    if len(set(sentences)) != len(sentences) or re.search(r"(.{2,24})\1{3,}", body(edition)):
        return "repeat_sentence"
    if template == "U1":
        kind = "step" if edition.get("subtype") == "visual_steps" else "tip"
        count = sum(b["kind"] == kind for b in blocks)
        if (not (150 <= units <= 350 and 3 <= count <= 5)
                or any(b["kind"] in {"step", "tip"} and b["kind"] != kind for b in blocks)):
            return "short_read_shape"
    else:
        chapters = {b.get("chapter_id") for b in blocks if b["kind"] == "section"}
        if (not 800 <= units <= 1600 or not 3 <= len(chapters) <= 5 or None in chapters
                or blocks[0]["kind"] != "intro" or blocks[-1]["kind"] != "summary"
                or len({key(b["chapter_title"]) for b in blocks if b.get("chapter_title")}) != len(chapters)):
            return "long_read_shape"
    return None
