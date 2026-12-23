"""Pure, conservative turn grounding for Brain V2.

Only the parent's words and the account's own child profiles can establish a
child target. A guess from the youngest child's age is never an identity.
"""
from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Sequence

from backend.nuri_core import family_store


@dataclass(frozen=True)
class TurnGrounding:
    child: dict | None = None
    ambiguous: bool = False
    corrected: bool = False
    direct_task: bool = False
    non_individual: bool = False
    # A final, explicit question can name a child without making the
    # preceding statements about someone else evidence for that child.
    mixed_subjects: bool = False

    @property
    def unbound_facts(self) -> bool:
        return self.non_individual or self.mixed_subjects

    def instruction(self) -> str:
        if self.non_individual:
            return (
                "本轮未指定单个家庭档案。按家长当前说的对象回答，不套用上一位孩子的资料。"
                "能通用回答就直接回答；只有确实需要区分时才澄清，不猜测年龄和限制。"
            )
        if self.ambiguous:
            return (
                "当前指代不清，资料暂不带入。安全处置优先。"
                "如果回答取决于具体孩子，先只问一个问题：指的是哪位孩子？"
                "只需昵称，不问年龄或生日；不推测原因或感受，不提前给具体干预步骤。"
                "全家通用或无需区分孩子的请求直接完成，不多问。"
            )
        parts = []
        if self.child:
            parts.append(
                f"这一轮明确对象是{self.child.get('nickname') or '该孩子'}。"
                "年龄、家庭记忆和后续跟进只按这个对象解释，其他孩子的事实不可移用。"
            )
        if self.corrected:
            parts.append("家长本轮纠正高于旧摘要和旧记忆；立即按新说法作答，不复述已被纠正的旧事实。")
        if self.direct_task:
            parts.append("家长提出明确任务：先直接交付所求答案或步骤；只在缺少会改变答案的关键事实时问一个最小问题。")
        return "".join(parts)


_CORRECTION = re.compile(
    r"(?<!是)不是|并非|搞错|说错|纠正|其实是|应该是|not\s+.*but|I meant|\bnot because\b",
    re.I,
)
_DIRECT = re.compile(
    r"(?:^|[。！？!?；;，,\n]\s*)(?:请|帮我|给我|列出|写一|告诉我|怎么|如何|能否|可不可以|"
    r"please\b|how\b|what\b|give me\b|list\b|show me\b)", re.I,
)
_CHILD = r"(?:孩子|小孩|宝宝|寶寶|小朋友|女[儿兒]|[儿兒]子)"
_PRONOUN = re.compile(
    rf"(?<![其吉])[他她](?![们們])|[这這那][个個位]?\s*{_CHILD}|\b(?:he|she|this child|that child)\b", re.I,
)
_GENERIC_CHILD = re.compile(rf"{_CHILD}|\b(?:my|our) (?:child|kid|baby)\b", re.I)
_OWN_CHILD = re.compile(
    rf"(?:我家|我[们們]家的?|我的)\s*{_CHILD}|\b(?:my|our) (?:child|kid|baby|son|daughter)\b", re.I,
)
# A plurality or a third-party child is not the sole child on file. These
# phrases also stop a subsequent pronoun reaching back past this turn.
_GROUP = re.compile(
    rf"[他她][们們俩倆]|{_CHILD}[们們俩倆]|"
    rf"(?:[两兩二三四五几幾多2-9][个個位名]?|[俩倆]|所有|每[个個])\s*{_CHILD}|"
    r"\b(?:they|them)\b|\b(?:kids|children|babies|siblings|twins)\b(?!['’])", re.I,
)
_OUTSIDE_CHILD = re.compile(
    rf"(?:朋友|同事|同学|同學|邻居|鄰居|亲戚|親戚|[別别]人)(?:家(?:的)?|的)\s*{_CHILD}|"
    r"\b(?:friend|neighbou?r|colleague|cousin|someone else)['’]s (?:child|kid|baby|son|daughter)\b", re.I,
)
_COMPANIONS = re.compile(
    rf"[和跟与與](?:其[它他]|[别別]的){_CHILD}[们們]?|"
    r"\b(?:with|join) (?:them|(?:the )?(?:other )?(?:kids|children))\b", re.I,
)
_OTHER_CHILD = re.compile(
    rf"(?:另(?:外)?一[个個]|其他|[别別]的|[换換]一?[个個])\s*{_CHILD}|"
    r"\b(?:other|another) (?:child|kid|baby)\b", re.I,
)
_PEER_OF_NAME = re.compile(
    r"\s*(?:的(?:朋友|同学|同學|同伴)|['’]s\s+(?:friend|classmate|teammate)\b)", re.I,
)
_BACK_TO_NAME = re.compile(
    r"[。.!?！？;；,，\n]\s*(?:那|我家|现在|現在|说回|說回|我想问|我想問|"
    r"(?:what|how) about |as for |now )?\s*$", re.I,
)
_EN_REJECT = r"\b(?:not(?: (?:talking|asking) about)?|(?:did|do)(?:n['’]t| not) mean)\b"
_NEGATED_HEAD = re.compile(rf"(?:(?<!是)不是|并非|说的不是|没说是|{_EN_REJECT})", re.I)
_NAMED_REPLACEMENT = re.compile(
    r"(?:\s*[，,。.；;]?\s*|[^，,。.；;!?！？]{1,30}[，,。.；;]\s*)"
    r"(?:而是|应该是|其实是|其實是|是|\bbut\b|\bI mean(?:t)?\b)\s*", re.I,
)
_AFFIRMED_NAME = re.compile(r"(?:说的是|說的是|指的是|我指的是|我說的是|明确是|明確是)\s*$", re.I)
_TARGET_RESET = re.compile(
    r"(?:(?<!是)不是|并非|不说|别说|不再说|没说是)\s*(?:在说|在问|指的?是?)?\s*"
    r"(?:他|她|(?:前面)?[这那]个(?:孩子|宝宝))|"
    rf"{_EN_REJECT}\s+(?:him|her|(?:this|that) child)\b|{_OTHER_CHILD.pattern}", re.I,
)
_TOPIC_RESET = re.compile(r"换个(?:话题|问题)|说点别的|\b(?:different topic|switch topics)\b", re.I)
_FRESH_REFERENCE = timedelta(hours=24)
_PAST_FRAME = re.compile(r"之前|以前|原来|过去|昨天|上周|上个月|先前|刚才|earlier|previously", re.I)
_CURRENT_FRAME = re.compile(r"今天|现在|目前|这次|接下来|换成|改成|改问|now|today|currently", re.I)

# Narrow cues only. Do not turn the user's words into system instructions,
# infer a motive, or assume that an earlier constraint is still in force.
_LISTEN = re.compile(
    r"只(?:是)?想(?:和你|跟你)?(?:说说|說說|倾诉|傾訴|吐槽|聊聊而已)|"
    r"(?:^|[，,。！？!?；;\n])\s*[请請]?你?[先只]?[听聽]我[说說](?:就好)?(?=$|[，,。！？!?；;\s])|"
    r"\b(?:just listen|just hear me out|(?:just|only) (?:want|need) to (?:vent|talk)|let me (?:vent|talk))\b", re.I,
)
_DECIDE = re.compile(
    r"要不要|有没有必要|有沒有必要|该不该|該不該|是否(?:要|应该|需要)|"
    r"\b(?:should (?:we|I)|whether to|do (?:I|we) need to)\b", re.I,
)
_ONE_LINE = re.compile(
    r"(?:只|就|仅|僅)(?:需|要|用|给我|給我|给|回|说|写)?一(?:句|行)|"
    r"\b(?:(?:only|just|exactly|in) (?:one|1) (?:sentence|line)|one sentence only)\b", re.I,
)
_SCHEDULE = re.compile(
    r"计划表|作息表|时间表|日程表|(?:今晚|今天|现在|马上|今日|今夜).{0,50}(?:清单|分工|步骤|安排|流程|规划|时间)|"
    r"(?:清单|分工|步骤|安排|流程|规划|时间).{0,40}(?:今晚|今天|现在|马上)|"
    r"\b(?:timetable|schedule|(?:plan|checklist) for (?:tonight|today))\b", re.I,
)


_DELIVERABLE = re.compile(
    r"(?:请|帮我|希望你|能否|具体|直接).{0,8}(?:列|写|讲|说[明一下]|给|告诉|建议|比较|分析)|"
    r"(?:比较表|对比表|清单|计划表|评估表|作息表|告[诉訴]我)|"
    r"\b(?:give me|tell me|list the|help me (?:write|make)|compare the)\b", re.I,
)
_NOT_LISTEN = re.compile(
    r"(?:不是|不止|不只是|并非|并不|不光)只?(?:是)?想|"
    r"\b(?:don't|do not|not)\s+just (?:listen|want|need)\b", re.I,
)
_MODE_CLAUSE = re.compile(
    r"[，,。.！？!?；;\n]|(?:但是|不过|而是|但|\bbut\b|\binstead\b)|"
    r"(?=只(?:给|給)(?:我)?)|(?=\bjust\s+(?:find|search|send|show|give|recommend)\b)", re.I,
)
_DECLINES_OUTPUT = re.compile(
    r"(?:不要|别|別|不想|不用|不需要|先别|先別|无需|無需).{0,8}"
    r"(?:给|給|提|推荐|推薦|建议|建議|分析|列|写|寫|找|搜|查)|"
    r"\b(?:don't|do not|no need|not looking for|rather not|stop).{0,20}"
    r"(?:give|send|suggest|recommend|advice|suggestions|solutions|analysis|find|search|show|list)\b", re.I,
)
_NO_ADVICE = re.compile(
    r"(?:不要|别|別|不想|不用|不需要|无需|無需).{0,8}(?:建议|建議|分析|方案|办法|辦法)|"
    r"\b(?:don't|do not|no need|not looking for|rather not).{0,20}"
    r"(?:advice|suggestions|solutions|analysis)\b", re.I,
)
_RESOURCE_TASK = re.compile(
    r"(?:请|請|帮我|幫我|给我|給我|能否|可以|想要|需要).{0,10}(?:找|搜|查|推荐|推薦|给|給)"
    r".{0,8}(?:文章|视频|影片|資料|资料|链接|連結|资源|資源)|"
    r"只(?:给我|給我|要).{0,8}(?:文章|视频|影片|資料|资料|链接|連結|资源|資源)|"
    r"\b(?:find|search|look up|send|share|show|recommend|give me|i need|i want)\b"
    r".{0,20}\b(?:article|video|resource|link|source)s?\b", re.I,
)


def _wants_deliverable(text: str) -> bool:
    # Negated output requests and listening instructions often contain the
    # same words as a deliverable ("请不要给建议", "请听我说"). A separate,
    # current positive request still wins, including a switch to resources.
    for clause in _MODE_CLAUSE.split(text):
        if not clause.strip() or _DECLINES_OUTPUT.search(clause):
            continue
        if _RESOURCE_TASK.search(clause):
            return True
        if _LISTEN.search(clause) and not _NOT_LISTEN.search(clause):
            continue
        if _DELIVERABLE.search(clause) or _ONE_LINE.search(clause):
            return True
    return False


_REASON_QUESTION = re.compile(
    r"(?:什么|什麼|哪件事|哪个点|哪一點).{0,12}(?:让|讓|促使|原因|缘由|緣由|开始|開始)|"
    r"为什[么麼]|為什麼|怎么会想|是因为什么|"
    r"\b(?:why|what (?:made|led|prompted|brought|got|changed)|what(?:'s| is) behind)\b", re.I,
)
_DECLINES_REASON = re.compile(
    r"(?:不用|别|別|不要|不必|无需).{0,4}(?:问|問)|"
    r"(?:不想|不愿|不方便|先不).{0,4}(?:说|說|谈|提).{0,3}(?:原因|理由|为什么|細節|细节)|"
    r"\b(?:do not|don['’]t|no need to|rather not) (?:ask|say|explain|discuss)\b", re.I,
)
_DENIES_REASON = re.compile(r"不是因为|不是因為|并非因为|並非因為|\b(?:it['’]s not|not because)\b", re.I)


def _just_asked_why(history: Sequence[dict], text: str) -> bool:
    # Only the adjacent exchange can suppress a question. An old reason buried
    # in memory, an unrelated assistant question or a topic switch cannot.
    if not history or _TOPIC_RESET.search(text) or _TARGET_RESET.search(text):
        return False
    current = history[-1]
    end = len(history)
    if current.get("role") == "user" and str(current.get("text") or "").strip() == text.strip():
        end -= 1
    else:
        current = {}
    if end < 2:
        return False
    parent, reply = history[end - 2:end]
    if parent.get("role") != "user" or reply.get("role") not in ("ai", "assistant"):
        return False
    before = _timestamp(reply)
    if before:
        now = _timestamp(current) or datetime.now(timezone.utc)
        if not timedelta(0) <= now - before <= _FRESH_REFERENCE:
            return False
    question = str(reply.get("text") or "").strip()
    return bool(_DECIDE.search(str(parent.get("text") or ""))
                and question.endswith(("?", "？")) and _REASON_QUESTION.search(question))


def conversation_mode(text: str, history: Sequence[dict] = ()) -> str:
    """Choose the response contract, not the answer or the parent's reason."""
    text = (text or "").replace("’", "'").replace("‘", "'")
    if _wants_deliverable(text):
        return ""
    if _LISTEN.search(text) and not _NOT_LISTEN.search(text):
        return "listen"
    if _NO_ADVICE.search(text) and not _NOT_LISTEN.search(text):
        return "listen"
    decision = bool(_DECIDE.search(text))
    declined = bool(_DECLINES_REASON.search(text))
    if decision and declined:
        return "decision_review"
    if (decision or declined or _DENIES_REASON.search(text)) and _just_asked_why(history, text):
        return "decision_review"
    return "decision" if decision else ""


def reply_focus(text: str, mode: str | None = None) -> str:
    """Flag turns where advice, a follow-up or invented context would distract."""
    hints = []
    if mode is None:
        mode = conversation_mode(text)
    if mode == "listen":
        hints.append("若此刻只想倾诉，简短陪伴即可；不代述情绪，不总结矛盾，不建议、不追问。")
    elif mode == "decision_review":
        hints.append("本轮不再问动因。只基于已知情况帮家长判断；排除家长否认的理由。")
    elif mode == "decision":
        hints.append(
            "若家长在考虑改变，先看家长自己有没有说出动因（你的猜测、先前选项和被否定的理由都不算）。"
            "缺动因且影响判断时，整条回复只用一个自然的开放问题问缘由；不列可能动因，不给例子、分析或倾向。"
            "动因已明确或可直接回答的事实问题不要反问。"
        )
    if _ONE_LINE.search(text):
        hints.append("只要一句话时，只输出可直接使用的那句话；不加前言、解释、引号或追问。")
    if _SCHEDULE.search(text):
        hints.append(
            "安排当天任务时，没有指定开始钟点就用相对时长（从开始起第几分钟），不要编钟点。"
            "遵守指定步骤数和分工；不假定还有另一名大人在场。幼儿只做适龄的简单动作，细小零件由成人处理。"
        )
    return "".join(hints)


def _timestamp(message: dict) -> datetime | None:
    raw = (message or {}).get("created_at")
    if not raw:
        return None
    try:
        stamp = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
        return stamp if stamp.tzinfo else stamp.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


def _recent_parent_texts(history: Sequence[dict], text: str):
    """Bound local references to recent parent turns, not assistant guesses.

    During extraction the current message can already have an AI reply.
    Never skip an invalid timestamp to resurrect an older identity. Pure
    undated transcripts are still supported for callers without a clock.
    """
    parents = [m for m in history[-8:] if (m or {}).get("role") == "user"]
    current = {}
    if parents and str(parents[-1].get("text") or "").strip() == text.strip():
        current = parents.pop()
    anchor = _timestamp(current)
    if current.get("created_at") and not anchor:
        return
    now = anchor or datetime.now(timezone.utc)
    for message in reversed(parents):
        stamp = _timestamp(message)
        if not stamp and (anchor or message.get("created_at")):
            break
        if stamp and not timedelta(0) <= now - stamp <= _FRESH_REFERENCE:
            break
        yield str(message.get("text") or "").strip()


def correction_source(text: str, children: Sequence[dict]) -> str:
    """In a mixed message only a separate, named statement can override recall."""
    if not text or not children or not ground_turn([], text, children).unbound_facts:
        return text
    parts = []
    for sentence in re.findall(r"[^。.!！?？;；\n]+[?？]?", text):
        if not family_store.child_mentions(sentence, list(children)):
            continue
        subject = ground_turn([], sentence, children)
        if subject.child and not subject.unbound_facts:
            parts.append(sentence)
    return "。".join(parts)


def follows_correction(history: Sequence[dict], text: str, children: Sequence[dict]) -> bool:
    """Protect the immediate follow-up while memory extraction is asynchronous."""
    if _TOPIC_RESET.search(text) or _TARGET_RESET.search(text):
        return False
    prior = correction_source(next(_recent_parent_texts(history, text), ""), children)
    if not (_CORRECTION.search(prior) or _DENIES_REASON.search(prior)):
        return False
    previous = family_store.child_mentions(prior, list(children))
    current = family_store.child_mentions(text, list(children))
    return not (previous and current and not any(c in previous for c in current))


def _negated_child_indexes(text: str, spans: list[tuple[int, int, int]]) -> set[int]:
    """Bind each negation to its next explicit name in the same clause."""
    heads = list(_NEGATED_HEAD.finditer(text))
    excluded: set[int] = set()
    cursor = 0
    for position, head in enumerate(heads):
        limit = min(len(text), head.end() + 12,
                    heads[position + 1].start() if position + 1 < len(heads) else len(text))
        punctuation = re.search(r"[，,。.；;!?！？]", text[head.end():limit])
        if punctuation:
            limit = head.end() + punctuation.start()
        while cursor < len(spans) and spans[cursor][0] < head.end():
            cursor += 1
        if cursor < len(spans) and spans[cursor][0] < limit:
            first = spans[cursor][:2]
            while cursor < len(spans) and spans[cursor][:2] == first:
                excluded.add(spans[cursor][2])
                cursor += 1
    return excluded


def _explicit_named_replacement(text: str, spans: list[tuple[int, int, int]],
                                excluded: set[int], target: int) -> bool:
    """Require an actual 'not A [but] B' bridge, never a sibling guess."""
    def questioned(end: int) -> bool:
        return bool(re.match(r"\s*(?:[吗嗎]\s*[?？]?|[?？])", text[end:]))

    if any(index == target and not questioned(end)
           and _AFFIRMED_NAME.search(text[max(0, start - 12):start])
           for start, end, index in spans):
        return True
    return any(
        left_index in excluded and right_index == target and left_end <= right_start
        and not questioned(right_end)
        and _NAMED_REPLACEMENT.fullmatch(text[left_end:right_start])
        for (_, left_end, left_index), (right_start, right_end, right_index)
        in zip(spans, spans[1:])
    )


def _unnamed_boundary(text: str, multiple: bool) -> TurnGrounding | None:
    """Apply the same subject boundary to the current and intervening turns."""
    single = _PRONOUN.search(text)
    # In "can she play with other kids?" the companions aren't the subject.
    subject = _COMPANIONS.sub(" ", text) if single else text
    if _TARGET_RESET.search(subject):
        return TurnGrounding(ambiguous=True, corrected=True)
    if _GROUP.search(subject) or _OUTSIDE_CHILD.search(subject):
        return TurnGrounding(ambiguous=True, non_individual=True)
    if multiple and not single and _GENERIC_CHILD.search(text):
        return TurnGrounding(ambiguous=True)
    return None


def _other_subject_end(text: str, spans: list[tuple[int, int, int]]) -> int:
    """Locate the last unbound subject without treating nicknames as prose."""
    # Mask without changing offsets. A playmate in "Milo plays with other
    # kids" is not a subject change, but "Milo's friend" is not Milo.
    masked = list(text)
    last = 0
    for start, end, _ in spans:
        masked[start:end] = " " * (end - start)
        peer = _PEER_OF_NAME.match(text, end)
        if peer:
            last = peer.end()
    prose = _COMPANIONS.sub(lambda m: " " * len(m[0]), "".join(masked))
    # "Both kids" can summarize an explicitly named pair; a third party
    # cannot. Existing group receipts still require both names in the reply.
    patterns = [_OUTSIDE_CHILD, _OTHER_CHILD]
    if len({index for _, _, index in spans}) == 1:
        patterns.append(_GROUP)
    for pattern in patterns:
        for match in pattern.finditer(prose):
            last = max(last, match.end())
    return last


_HOUSEHOLD = r"(?:我(?:们|們)?家(?:的)?|我(?:们|們)?的)(?:家庭|家人|小孩|孩子|宝宝|寶寶|娃)?[们們]?"
_PROFILE_QUERY = re.compile(
    rf"(?:你)?(?:现在|現在|目前)?(?:对|對|关于|關於){_HOUSEHOLD}(?:的情况)?"
    r"你?(?:都|还|還|目前|现在|現在)?(?:了解|知道|记得|記得)(?:了|有)?"
    r"(?:哪些|什么|什麼|多少|到什么程度)?(?:信息|情况|情況|资料|資料|事)?"
    rf"|(?:你)?(?:还|還|都|现在|現在)?(?:知道|记得|記得|了解|说说|說說|列出|总结一下|看看)?{_HOUSEHOLD}"
    r"(?:的)?(?:(?:有)?[几幾][个個](?:小孩|孩子|宝宝|寶寶|娃)|(?:家庭|孩子)?(?:成员|成員|档案|檔案|资料|資料|基本信息)"
    r"|(?:分别|分別|都|各)?(?:叫什么名字|叫什么|叫什麼名字|叫什麼|多大|幾歲|几岁|几个月|幾個月|生日是哪天)"
    r"|(?:哪些|什么|什麼|多少)(?:信息|资料|資料|情况|情況|事)?)"
    r"|(?:你知道)?我有[几幾][个個](?:孩子|小孩|宝宝|寶寶|娃)"
    r"|what do you (?:know|remember) about my (?:family|kids|children|baby|child)"
    r"|how many (?:kids|children) do i have|how old are my (?:kids|children)|who are my (?:kids|children)", re.I,
)


def asks_for_family_profile(text: str) -> bool:
    """Inventory only. Do not un-scope a sibling's care or a third-party question."""
    question = str(text or "").strip().rstrip("。？?！!. 了吗嗎呢啊吧")
    return bool(_PROFILE_QUERY.fullmatch(question))


def ground_turn(history: Sequence[dict], user_text: str, children: Sequence[dict]) -> TurnGrounding:
    text = str(user_text or "").strip()
    rows = list(children or [])
    spans = family_store._child_mention_spans(text, rows)
    mentioned = [rows[i] for i in sorted({index for _, _, index in spans})]
    corrected = bool(_CORRECTION.search(text))
    direct = bool(_DIRECT.search(text))
    if mentioned:
        other_end = _other_subject_end(text, spans)
        if other_end:
            # A same-name outsider ("my friend's child Milo") and a group
            # cannot be assigned the one matching profile. Permit returning
            # to a named child only at a new clause, not by name order alone.
            if (len(mentioned) == 1 and _BACK_TO_NAME.search(text[other_end:spans[-1][0]])
                    and not _negated_child_indexes(text, spans)):
                return TurnGrounding(mentioned[0], corrected=bool(_CORRECTION.search(text, spans[-1][0])),
                                     direct_task=direct,
                                     mixed_subjects=True)
            return TurnGrounding(ambiguous=True, non_individual=True, corrected=corrected,
                                 direct_task=direct)
        # “不是小满” is evidence *against* selecting that profile. Do not
        # infer a sibling merely by elimination, even in a two-child family.
        excluded = _negated_child_indexes(text, spans)
        if excluded:
            choices = {index for _start, _end, index in spans if index not in excluded}
            if len(choices) == 1:
                target = next(iter(choices))
                if _explicit_named_replacement(text, spans, excluded, target):
                    return TurnGrounding(rows[target], corrected=True, direct_task=direct)
            return TurnGrounding(ambiguous=True, corrected=True, direct_task=direct)
        if len(mentioned) > 1:
            # A completed earlier clause cannot compete with the current
            # problem clause. Two live questions still remain ambiguous.
            clauses = [c.strip() for c in re.split(r"[，,。；;!?！？]", text) if c.strip()]
            named_clauses = [(c, family_store.child_mentions(c, rows)) for c in clauses]
            named_clauses = [(c, names) for c, names in named_clauses if names]
            if len(named_clauses) > 1:
                current_clause, current_names = named_clauses[-1]
                earlier = [c for c, _names in named_clauses[:-1]]
                if len(current_names) == 1 and all(
                    family_store.is_explicit_resolution(c) or _PAST_FRAME.search(c)
                    for c in earlier
                ) and (
                    all(family_store.is_explicit_resolution(c) for c in earlier)
                    or _CURRENT_FRAME.search(current_clause)
                ):
                    return TurnGrounding(current_names[0], corrected=corrected, direct_task=direct)
    if len(mentioned) == 1:
        return TurnGrounding(mentioned[0], corrected=corrected, direct_task=direct)
    if len(mentioned) > 1:
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    boundary = _unnamed_boundary(text, len(rows) > 1)
    if boundary:
        return TurnGrounding(ambiguous=True, corrected=corrected or boundary.corrected,
                             non_individual=boundary.non_individual, direct_task=direct)
    if len(rows) > 1 and _TOPIC_RESET.search(text) and _PRONOUN.search(text):
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    # An implicit continuation ("adaptation is fine now") is no more
    # evidence for the only child on file than a pronoun after a switch.
    if len(rows) == 1 and _OWN_CHILD.search(text):
        return TurnGrounding(rows[0], corrected=corrected, direct_task=direct)
    if len(rows) == 1 or (rows and _PRONOUN.search(text)):
        for prior in _recent_parent_texts(history, text):
            if not family_store.child_mentions(prior, rows):
                if _unnamed_boundary(prior, len(rows) > 1):
                    return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
                if len(rows) == 1 and _OWN_CHILD.search(prior):
                    break
                if _TOPIC_RESET.search(prior):
                    break
                continue
            previous = ground_turn([], prior, rows)
            if previous.child:
                return TurnGrounding(previous.child, corrected=corrected, direct_task=direct)
            if previous.ambiguous:
                return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
        if len(rows) > 1:
            return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    if len(rows) == 1:
        return TurnGrounding(rows[0], corrected=corrected, direct_task=direct)
    return TurnGrounding(corrected=corrected, direct_task=direct)
