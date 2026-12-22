"""CDC milestone examples, selected locally by age for Alpha chat."""

import re
import unicodedata
from dataclasses import dataclass
from datetime import date

from .feed.daily_video import thumbnail_url, watch_url
from .nuri_core import brain_v2
from .nuri_core.family_store import age_in_months, child_mentions


_CDC_LIBRARY = "https://www.cdc.gov/act-early/milestones-in-action/"
_CDC_LIBRARY_IMAGE = "https://www.cdc.gov/act-early/media/images/2025/06/30-month-image-1.png"
_CDC_CHINESE_CHECKLIST = "https://www.cdc.gov/act-early/media/pdfs/2025/11/cdc-milestone-checklists-ltsae-chinese.pdf"
_HPA_TRADITIONAL_GUIDE = "https://www.hpa.gov.tw/Pages/List.aspx?nodeid=4821"
_HPA_YOUTUBE = "https://www.youtube.com/user/hpagov"
# Videos from Taiwan's Health Promotion Administration. The public clips are
# actually in Chinese, including when the app prefers Simplified Chinese.
# The overview covers the preventive-care handbook for children under seven.
_HPA_ALL_AGES = ("yVL2RclZ1J0", "寶貝成長路：全齡篇")
_HPA_STAGE_VIDEOS = (
    (2, 3, "jvDcZ47N6n8", "寶貝成長路：二個月至四個月篇"),
    (4, 9, "wG2wh9b3X8I", "寶貝成長路：四個月至十個月篇"),
    (10, 17, "NlWnbuOMMEE", "寶貝成長路：十個月至一歲半篇"),
    (18, 24, "RGf7f0pjBjY", "寶貝成長路：一歲半至二歲篇"),
)


@dataclass(frozen=True)
class _Example:
    video_id: str
    en: str
    simplified: str
    traditional: str

    def title(self, locale: str) -> str:
        if locale == "zh-TW":
            return self.traditional
        return self.simplified if locale.startswith("zh") else self.en


# Video IDs are the official YouTube embeds on the corresponding CDC pages.
_EXAMPLES = {
    2: ("2-months", (
        _Example("osLAmjKZm6s", "Smiling back", "回应大人的微笑", "回應大人的微笑"),
        _Example("nFVh8cPr9Dk", "Early vocal sounds", "哭声以外的发声", "哭聲以外的發聲"),
    )),
    4: ("4-months", (
        _Example("8wSuua6pKHI", "Responding with sounds", "用声音回应大人", "用聲音回應大人"),
        _Example("dUFpDchxJ1Y", "Smiling to get attention", "用微笑吸引注意", "用微笑吸引注意"),
    )),
    6: ("6-months", (
        _Example("FCcQeYVNVGE", "Taking turns making sounds", "轮流发声互动", "輪流發聲互動"),
        _Example("5tgdkihi3r4", "Rolling from tummy to back", "从俯卧翻到仰卧", "從俯臥翻到仰臥"),
    )),
    9: ("9-months", (
        _Example("2zEEh4hM7dw", "Looking when called by name", "听到名字会转头看", "聽到名字會轉頭看"),
        _Example("blts1HhYk6s", "Getting into a sitting position", "自己坐起来", "自己坐起來"),
    )),
    12: ("1-year", (
        _Example("GqV34gup6TQ", "Waving goodbye", "挥手说再见", "揮手說再見"),
        _Example("Bu2W89FzKiw", "Putting a block in a container", "把积木放进容器", "把積木放進容器"),
        _Example("IsWTBFfj3Y0", "Walking while holding furniture", "扶着家具走路", "扶著家具走路"),
    )),
    15: ("15-months", (
        _Example("dWmRzywu97U", "Trying new words", "尝试说出新词", "嘗試說出新詞"),
        _Example("3Qke5GVhqHw", "Stacking blocks", "叠积木", "疊積木"),
    )),
    18: ("18-months", (
        _Example("iKkgvaSbgG4", "Following a one-step instruction", "听懂一个简单指令", "聽懂一個簡單指令"),
        _Example("tx8SPSsz0OU", "Walking independently", "自己走路", "自己走路"),
    )),
    24: ("2-years", (
        _Example("pdsFkcXTDYs", "Putting two words together", "把两个词连起来说", "把兩個詞連起來說"),
        _Example("1wkCI61aomg", "Running", "跑起来", "跑起來"),
    )),
    30: ("30-months", (
        _Example("hVUjgMbakKs", "Playing near and with other children", "和其他孩子一起玩", "和其他孩子一起玩"),
        _Example("NVppuNRxftc", "Following two-step instructions", "听懂两步指令", "聽懂兩步指令"),
    )),
    36: ("3-years", (
        _Example("X3O7LI3NKq4", "Joining other children at play", "加入其他孩子的游戏", "加入其他孩子的遊戲"),
        _Example("yryiHkVtFmY", "Having a back-and-forth conversation", "一来一回地对话", "一來一回地對話"),
    )),
    48: ("4-years", (
        _Example("sLTgWGGBAqo", "Pretending during play", "在游戏里扮演角色", "在遊戲裡扮演角色"),
        _Example("3J8tGSlybC4", "Speaking in longer sentences", "说比较完整的句子", "說比較完整的句子"),
    )),
    60: ("5-years", (
        _Example("d1msWmNsrfE", "Telling a short story", "讲一个简短的故事", "講一個簡短的故事"),
        _Example("O0vJb3Z9DaM", "Counting to ten", "数到十", "數到十"),
    )),
}
_OVERVIEW = _Example("T7bCsIIpC7M", "Milestones Matter for Families", "家长怎样观察发展里程碑", "家長怎樣觀察發展里程碑")

_AGE_IN_MONTHS = re.compile(r"(?<!\d)(\d{1,3})\s*(?:[-– ]?months?(?![a-z])|[个個]月|月[龄齡大])", re.I)
_AGE_IN_YEARS = re.compile(
    r"(?<!\d)(\d{1,2})\s*(?:[-– ]?years?(?![a-z])|[岁歲](?:\s*(\d{1,2})\s*[个個]?月)?)", re.I,
)


_ELAPSED_BEFORE = re.compile(
    r"(?:(?<!接)近|过去|過去|连续|連續|持续|持續|这|這|用了|等了|长达|長達|接下来|接下來|"
    r"\b(?:past|last|next|previous|another|every|during|after|within|in|for(?:\s+(?:about|almost|nearly))?))\s*$",
    re.I,
)
_ELAPSED_AFTER = re.compile(
    r"\s*(?:前|[之以]?[后後]|以[來来]|一直|[内內]|[沒没]|都|时间|時間|"
    r"(?:ago|later|straight|in a row|from now|before|of (?!age\b))\b)", re.I,
)


def _age_claim(text: str, match: re.Match) -> bool:
    before, after = text[max(0, match.start() - 32):match.start()], text[match.end():match.end() + 32]
    if re.search(r"(?:不是|并非|並非|\bnot)\s*$", before, re.I):
        return False
    # "for an 8-month-old" and "for 8 months old" are ages, unlike "for 8 months".
    if re.match(r"\s*(?:[-– ]?old\b|of age\b|大(?![家人]))", after, re.I):
        return True
    return not (_ELAPSED_BEFORE.search(before) or _ELAPSED_AFTER.match(after))


def _stated_age(text: str) -> int | None:
    text = unicodedata.normalize("NFKC", text)
    years = list(_AGE_IN_YEARS.finditer(text))
    # Exclude the month part already read as part of a combined age.
    months = [match for match in _AGE_IN_MONTHS.finditer(text)
              if not any(year.start() <= match.start() < year.end() for year in years)]
    ages = {12 * int(match[1]) + int(match[2] or 0) for match in years if _age_claim(text, match)}
    ages.update(int(match[1]) for match in months if _age_claim(text, match))
    return next(iter(ages)) if len(ages) == 1 else None


def child_age(text: str, children: list, recent_requests: list[str], *, on: date | None = None) -> int | None:
    """Use the parent's request or the grounded child's local-day age.

    Only pass parent requests for the same resource, newest first. On a link
    retry, skip neutral intervening requests, never a change of subject.
    """
    rows = [row for row in children if isinstance(row, dict)]
    child = None
    for message in (text, *recent_requests[:8]):
        target = brain_v2.ground_turn([], message, rows)
        names = child_mentions(message, rows)
        # Never carry an age from a rejected sibling or a different subject.
        if len(names) <= 1 and not (names and (target.ambiguous or target.mixed_subjects)):
            if (specified := _stated_age(message)) is not None:
                return specified
        if target.ambiguous:
            return None
        child = target.child
        if names or target.corrected:
            break
    if not child:
        return None
    birth = child.get("birth_date")
    return age_in_months(birth, on=on) if on is not None else age_in_months(birth)


def _age_title(months: int, locale: str) -> str:
    if locale.startswith("zh"):
        return f"{months} 月齡" if locale == "zh-TW" else f"{months} 月龄"
    return f"{months}-month"


def _age_group(months: int | None) -> tuple[int | None, int | None]:
    if months is None:
        return None, None
    group = max((age for age in _EXAMPLES if age <= months), default=2)
    upcoming = next((age for age in _EXAMPLES if group < age and 0 < age - months <= 2), None)
    return group, upcoming


def reviewed_cards(months: int | None, locale: str, kinds: tuple[str, ...],
                   *, include_videos: bool = True, explicit: str = "") -> list[dict[str, str]]:
    # This library covers early childhood. Leave older children to search.
    if months is not None and months >= 72:
        return []
    group, upcoming = _age_group(months)
    source = f"{_CDC_LIBRARY}{_EXAMPLES[group][0]}.html" if group is not None else _CDC_LIBRARY
    examples = _EXAMPLES[group][1] if group is not None else (_OVERVIEW,)
    title = ("CDC 發展里程碑照片與影片" if locale == "zh-TW" else "CDC 发展里程碑照片和视频"
             if locale.startswith("zh") else "CDC milestone photos and videos")
    if group is not None:
        title = f"{_age_title(group, locale)} · {title}"
    cover = thumbnail_url(examples[0].video_id) if group is not None else _CDC_LIBRARY_IMAGE
    items = []
    chinese = locale.startswith("zh")
    if include_videos and "video" in kinds and chinese and explicit != "zh-CN":
        stage = next(((video_id, name) for low, high, video_id, name in _HPA_STAGE_VIDEOS
                      if months is not None and low <= months <= high), None)
        for video_id, name in [stage, _HPA_ALL_AGES] if stage else [_HPA_ALL_AGES]:
            items.append({
                "type": "video", "video_id": video_id, "title": name,
                "url": watch_url(video_id), "thumbnail_url": thumbnail_url(video_id),
                "source_url": _HPA_YOUTUBE,
            })
    elif include_videos and "video" in kinds and not chinese:
        for stage in (group, upcoming) if upcoming is not None else (group,):
            video_rows = _EXAMPLES[stage][1] if stage is not None else (_OVERVIEW,)
            clip_limit = 2 if len(kinds) > 1 or stage == upcoming else 3
            stage_source = f"{_CDC_LIBRARY}{_EXAMPLES[stage][0]}.html" if stage is not None else _CDC_LIBRARY
            for video in video_rows[:clip_limit]:
                clip_title = video.title(locale)
                if stage is not None:
                    clip_title = f"{_age_title(stage, locale)} · {clip_title}"
                items.append({
                    "type": "video", "video_id": video.video_id, "title": clip_title,
                    "url": watch_url(video.video_id), "thumbnail_url": thumbnail_url(video.video_id),
                    "source_url": stage_source,
                })
    if "article" in kinds:
        if locale == "zh-CN":
            items.append({"type": "article", "title": "CDC 发育里程碑清单（简体中文）", "url": _CDC_CHINESE_CHECKLIST})
        elif locale == "zh-TW":
            items.append({"type": "article", "title": "兒童發展篩檢量表 · 國民健康署", "url": _HPA_TRADITIONAL_GUIDE})
        else:
            items.append({"type": "article", "title": title, "url": source, "thumbnail_url": cover})
    if "image" in kinds:
        items.append({"type": "image", "title": title, "url": cover, "thumbnail_url": cover, "source_url": source})
    return items
