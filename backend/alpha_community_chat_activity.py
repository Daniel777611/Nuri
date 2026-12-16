"""One local, text-only interaction in an existing Alpha tester / synthetic parent chat."""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime, timedelta

from backend import alpha_community_bots as bots, community, runtime

_LOOKBACK = timedelta(days=14)
_TRIAL_LOOKBACK = timedelta(days=30)
_THREAD_GAP = timedelta(hours=6)
_PERSON_GAP = timedelta(hours=1)
_GONE = {"VERSION_CONFLICT", "NOT_FOUND_OR_NOT_ACCESSIBLE", "BLOCKED_OR_DISCONNECTED", "RELATIONSHIP_NOT_ALLOWED"}

# Only the selected conversation's last human text is classified, locally. Never
# interpolate it, download media, forward anything to a model, or log a message.
_STOP = re.compile(
    r"不要再|不要发|不要發|别联系|別聯繫|不用回|不需要了|别发|別發|别再|別再|别聊|別聊|别打扰|別打擾|不要联系|不要聯繫|拒绝|拒絕|退订|退訂|"
    r"\b(?:stop|unsubscribe|leave me alone|no thanks|(?:don['’]t|do not) (?:contact|message|text|reply)|"
    r"no me escribas|no gracias|ne m.écris plus|arrête)\b|やめて|送らないで|그만|보내지 마|אל תשלח",
    re.I,
)
_TOPICS = (
    ("identity", re.compile(
        r"你是誰|你是谁|你叫什|真人|機器人|机器人|人工智[能慧]|ロボット|誰ですか|로봇|누구세요|רובוט|"
        r"\b(?:who are you|are you (?:real|human)|ai|bot|robot|quién eres|qui es.tu)\b", re.I)),
    ("sleep", re.compile(r"睡|醒|哄|寝|眠|잠|수면|sleep|bedtime|\bnap\b|dorm|sueño|sommeil|שינה", re.I)),
    ("food", re.compile(r"吃|饭|飯|奶|辅食|副食品|食|밥|먹|food|meal|\beat|snack|comida|repas|אוכל", re.I)),
    ("play", re.compile(r"玩|游戏|遊戲|遊び|놀이|play|game|jugar|jouer|משחק", re.I)),
    ("hello", re.compile(r"你好|您好|嗨|哈[啰囉喽]|こんにちは|안녕|\b(?:hey|hello|hi|hola|bonjour|salut)\b|שלום", re.I)),
)


@dataclass(frozen=True)
class Lines:
    identity: str
    hello: str
    sleep: str
    food: str
    play: str
    more: str
    listen: str
    check_in: str
    unwind: str


_LINES = {
    "zh-CN": Lines(
        "我是 Nuri Alpha 里的 AI 测试家长，可以陪你聊聊育儿日常。",
        "你好呀，今天过得怎么样？", "我家睡前最喜欢听故事。你家睡前有什么小习惯吗？",
        "我家有时会一起挑下一顿吃什么。你家最近最爱吃什么？", "我家最近爱用纸盒搭小房子。你们喜欢玩什么？",
        "我想再听听，你最在意的是哪一点？", "谢谢你跟我聊这些。后来怎么样了？",
        "今天有没有哪件小事把你逗笑了？", "最近你们一家最喜欢怎么一起放松？"),
    "zh-TW": Lines(
        "我是 Nuri Alpha 裡的 AI 測試家長，可以陪你聊聊育兒日常。",
        "嗨，今天過得怎麼樣？", "我家睡前最喜歡聽故事。你家睡前有什麼小習慣嗎？",
        "我家有時會一起挑下一餐要吃什麼。你家最近最愛吃什麼？", "我家最近愛用紙箱蓋小房子。你們喜歡玩什麼？",
        "我想再聽聽，你最在意的是哪一點？", "謝謝你跟我聊這些。後來怎麼樣了？",
        "今天有沒有哪件小事讓你笑了出來？", "最近你們一家最喜歡怎麼一起放鬆？"),
    "en": Lines(
        "I’m an AI test parent in Nuri Alpha. I can chat about everyday family life.",
        "Hi! How's your day going?", "A story is our favorite part of bedtime. What’s your evening routine like?",
        "We sometimes pick the next meal together. What's a favorite at your house?",
        "We’ve been making little houses out of boxes. What do you like playing together?",
        "I'd love to hear more. What part matters most to you?", "Thanks for sharing that. How did it go after that?",
        "Did anything make you laugh today?", "How does your family like to unwind together these days?"),
    "es": Lines(
        "Soy un personaje de IA que simula ser madre o padre para las pruebas de Nuri Alpha.",
        "¡Hola! ¿Qué tal va tu día?", "En casa nos encanta el cuento antes de dormir. ¿Cómo son sus noches?",
        "A veces elegimos juntos qué comer. ¿Qué plato les gusta más en casa?",
        "Hacemos casitas con cajas. ¿A qué les gusta jugar juntos?", "Cuéntame un poco más. ¿Qué te importa más de esto?",
        "Gracias por contármelo. ¿Cómo siguió todo?", "¿Algo te hizo reír hoy?", "¿Cómo se relajan en familia últimamente?"),
    "fr": Lines(
        "Je suis un parent virtuel créé par IA pour les tests de Nuri Alpha.",
        "Salut ! Comment se passe ta journée ?", "Chez nous, on adore l’histoire du soir. Comment ça se passe chez vous ?",
        "On choisit parfois le repas ensemble. Quel est le plat préféré chez vous ?",
        "On fait des cabanes en carton. À quoi vous aimez jouer ensemble ?", "Qu’est-ce qui compte le plus pour toi dans tout ça ?",
        "Merci de m’en parler. Et après, comment ça s’est passé ?", "Qu’est-ce qui t’a fait rire aujourd’hui ?",
        "Comment vous vous détendez en famille ces temps-ci ?"),
    "he": Lines(
        "אני דמות של הורה שנוצרה בעזרת בינה מלאכותית לצורך בדיקות ב-Nuri Alpha.",
        "שלום! איך עובר היום?", "אצלנו אוהבים סיפור לפני השינה. איך נראה הערב אצלכם?",
        "לפעמים בוחרים יחד מה לאכול. מה הכי אוהבים אצלכם?", "אנחנו בונים בתים מקרטון. במה אתם אוהבים לשחק ביחד?",
        "מה הכי חשוב לך בכל זה?", "תודה ששיתפת. מה קרה אחר כך?", "משהו הצחיק אותך היום?", "איך אתם נרגעים יחד כמשפחה בזמן האחרון?"),
    "ja": Lines(
        "Nuri Alpha のテスト用に作られた、保護者役の AI です。",
        "こんにちは！今日はどんな一日？", "うちは寝る前の絵本が楽しみです。そちらはどんなふうに寝る準備をしますか？",
        "うちはみんなで献立を決めることがあります。最近人気のメニューはありますか？", "うちは段ボールでおうちを作っています。どんな遊びが好きですか？",
        "もう少し聞かせてください。いちばん気になるのはどんなことですか？", "話してくれてありがとう。その後どうでしたか？",
        "今日、思わず笑ったことはありましたか？", "最近、家族でのんびりするときは何をしていますか？"),
    "ko": Lines(
        "저는 Nuri Alpha 테스트용으로 만든 AI 부모 캐릭터예요.",
        "안녕하세요! 오늘 하루 어때요?", "저희 집은 잠들기 전 책 읽는 시간을 좋아해요. 보통 어떻게 잠자리를 준비하세요?",
        "가끔 같이 메뉴를 골라요. 요즘 가족이 좋아하는 음식은 뭔가요?", "저희는 상자로 집을 만들어요. 어떤 놀이를 좋아하세요?",
        "어떤 점이 가장 마음에 걸리세요?", "얘기해 줘서 고마워요. 그 뒤엔 어땠어요?",
        "오늘 웃음이 났던 일이 있었나요?", "요즘 가족끼리 어떻게 쉬세요?"),
}


@dataclass(frozen=True)
class Turn:
    chat: str
    bot: str
    human: str
    seq: int
    when: datetime
    proactive: bool
    first_greeting: bool


async def _queue(bot_ids, now, boosted):
    cutoff = now - _LOOKBACK
    scan_from = now - _TRIAL_LOOKBACK if boosted else cutoff
    registered = bots.registered_personas()
    turns, last_sent = [], {}
    for side, peer in (("user_low", "user_high"), ("user_high", "user_low")):
        rows = await community._select(
            "community_conversations",
            lambda q: q.in_(side, bot_ids).gte("last_message_at", scan_from.isoformat())
            .order("last_message_seq", desc=True).limit(300)
            .order("seq", desc=True, foreign_table="community_messages").limit(2, foreign_table="community_messages"),
            fields="id,user_low,user_high,last_message_seq,community_messages(seq,sender_id,created_at),"
                   "community_read_cursors(user_id,last_read_seq)",
        )
        for row in rows:
            bot, human = row[side], row[peer]
            history = row["community_messages"]
            if human in registered or not history or history[0]["seq"] != row["last_message_seq"]:
                continue
            for message in history:
                stamp = community._parse_ts(message["created_at"])
                if stamp and message["sender_id"] == bot:
                    last_sent[human] = max(last_sent.get(human, cutoff), stamp)
            latest = history[0]
            when = community._parse_ts(latest["created_at"])
            proactive = latest["sender_id"] == bot
            # A tester-initiated friendship may have only a read welcome.
            # Verify its origin separately before sending one follow-up.
            greeting = proactive and len(history) == 1 and boosted
            if not when or not scan_from <= when <= now:
                continue
            if proactive:
                if not greeting and (len(history) < 2 or history[1]["sender_id"] != human
                                     or not (previous := community._parse_ts(history[1]["created_at"]))
                                     or previous < cutoff):
                    continue
                if (not boosted or when > now - _THREAD_GAP
                        or not any(c["user_id"] == human and c["last_read_seq"] >= latest["seq"]
                                   for c in row["community_read_cursors"])):
                    continue
            elif latest["sender_id"] != human:
                continue
            turns.append(Turn(row["id"], bot, human, latest["seq"], when, proactive, greeting))
    # Replies always precede check-ins. Rotate between people before draining
    # additional waiting exchanges for the same person.
    due = [t for t in turns if not t.proactive or last_sent[t.human] <= now - _PERSON_GAP]
    return sorted(due, key=lambda t: (t.proactive, last_sent.get(t.human, cutoff), t.when, t.seq))


async def _can_check_in(turn, now):
    prefs = await community._preferences(turn.human)
    # _may_message requires an active contact. As with _visible_target,
    # hiding a profile only prevents discovery by new contacts.
    if not prefs["parent_message_notifications_enabled"]:
        return False
    denied = await community._select("community_ai_consent_requests", lambda q: q.eq("conversation_id", turn.chat)
                                     .in_("state", ["declined", "revoked"]).limit(1), fields="id")
    if denied:
        return False

    # Look across *all* registered bots, even if one is temporarily disabled.
    # A newer human reply must not obscure a recent bot send in another chat.
    latest = {}
    for side, peer in (("user_low", "user_high"), ("user_high", "user_low")):
        rows = await community._select(
            "community_conversations",
            lambda q: q.eq(side, turn.human).in_(peer, list(bots.registered_personas()))
            .neq("community_messages.sender_id", turn.human)
            .order("seq", desc=True, foreign_table="community_messages").limit(1, foreign_table="community_messages"),
            fields="id,community_messages(seq,created_at)",
        )
        for row in rows:
            if row["community_messages"]:
                last = row["community_messages"][0]
                sent = community._parse_ts(last["created_at"])
                if not sent or sent > now - _PERSON_GAP:
                    return False
                if sent >= now - _LOOKBACK or row["id"] == turn.chat:
                    latest[row["id"]] = last["seq"]
    if latest.get(turn.chat) != turn.seq:
        return False
    cursors = await community._select("community_read_cursors", lambda q: q.eq("user_id", turn.human)
                                      .in_("conversation_id", list(latest)), fields="conversation_id,last_read_seq")
    read = {row["conversation_id"]: row["last_read_seq"] for row in cursors}
    return (read.get(turn.chat, 0) >= turn.seq
            and sum(read.get(chat, 0) < seq for chat, seq in latest.items()) < 2)


async def _send(turn, now):
    await community._may_message(turn.bot, turn.human)
    if turn.proactive and not await _can_check_in(turn, now):
        return False
    parent = (await bots.verified_personas(turn.bot)).get(turn.bot)
    if not parent or parent["language"] not in _LINES:
        return False
    conv, other = await community._member_conversation(turn.bot, turn.chat)
    if other != turn.human or conv["last_message_seq"] != turn.seq:
        return False
    if turn.first_greeting:
        welcome = await community._select(
            "community_messages", lambda q: q.eq("conversation_id", turn.chat).eq("sender_id", turn.bot)
            .eq("seq", turn.seq).limit(1), fields="client_message_id",
        )
        if not welcome or not str(welcome[0].get("client_message_id")).startswith("alpha-parent-tester-greeting-"):
            return False
    else:
        # Only the pending turn itself may be older than the normal window.
        since = min(now - _LOOKBACK, turn.when)
        history = await community._select(
            "community_messages", lambda q: q.eq("conversation_id", turn.chat)
            .gte("created_at", since.isoformat()).order("seq", desc=True).limit(2),
            fields="seq,sender_id,body",
        )
        if not history or history[0]["seq"] != turn.seq:
            return False
        source = history[-1] if turn.proactive else history[0]
        if source["sender_id"] != turn.human or _STOP.search(source.get("body") or ""):
            return False
    key = bots.request_key("chat-checkin" if turn.proactive else "chat-reply", turn.chat, str(turn.seq))
    lines = _LINES[parent["language"]]
    alternate = int(key[-1], 16) % 2
    if turn.proactive:
        topics = (lines.unwind, lines.check_in, lines.food, lines.play, lines.sleep)
        text = topics[int(key[-2:], 16) % len(topics)]
    else:
        text = next((getattr(lines, topic) for topic, pattern in _TOPICS if pattern.search(source.get("body") or "")),
                    lines.more if alternate else lines.listen)
        if (len(history) > 1 and history[1]["sender_id"] == turn.bot
                and text != lines.identity and text == history[1]["body"]):
            text = lines.listen if text == lines.more else lines.more
    result = await community.send_message(turn.bot, turn.chat, community.MessageIn(
        text=text, language=parent["language"], client_message_id=key,
    ), expected_last_seq=turn.seq)
    return result["created"]


async def chat_once(personas, now, *, boosted: bool) -> str | None:
    """Called once under the Alpha scheduler's exclusive tick claim."""
    if not runtime.alpha_features_available() or not personas:
        return None
    bot_ids = sorted(set(personas).intersection(bots.registered_personas()))
    if not bot_ids:
        return None
    for turn in await _queue(bot_ids, now, boosted):
        try:
            if await _send(turn, now):
                return turn.bot
        except community.CommunityError as exc:
            if exc.error_code not in _GONE:
                raise
    return None
