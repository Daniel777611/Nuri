-- Answer first: retire the operator rules that made every reply open on
-- validation, and scope the infant-feeding guardrail to the turns it was for.
--
-- Goes with the register rebuild in backend/nuri_core/register.py
-- (answer_first, dont_withhold, empathy_inline). Replaying twenty ordinary
-- parent questions through the production prompt on 2026-12-17: 85% of replies
-- ended on a diagnostic question, 61% opened on the parent's name, and the
-- first sentence was most often 「你会担心很正常」 — so the answer to "can she
-- have egg white yet" arrived in sentence two, after the reassurance, and was
-- followed by a paragraph about not diluting formula and calling WIC.
--
-- Three rows asked for that opening outright, one of them as must-follow:
--   style-warmth-02    「每一则回复先接住…再进入内容，顺序不能颠倒」   must 85
--   style-validate-01  「在给建议之前，先明确肯定家长已经付出的努力」   advisory 60
--   style-warmth-04    「家长表达担心时，先用他自己的话把担心复述回去」 advisory 62
-- They are deactivated, not deleted: register.empathy_inline now says when a
-- reply opens on feeling (the parent is tired, guilty, scared) and when it
-- does not (they asked a question). Flip `active` back to restore them.
--
-- style-inquiry-01 said 「资讯不足时先问、不要急着下结论，这一条永远成立」, the
-- operator-table twin of the register clause that was replaced. Rewritten to
-- answer for the likely case first and then ask the one thing that changes it.
--
-- style-lang-01 defaulted to Traditional whenever one message was too short to
-- read the script from; 「最近好累」 is too short, so a Simplified conversation
-- got a Traditional reply. It now looks at earlier messages and the profile
-- before falling back.
--
-- style-infant-feeding-guardrails-01 fired on every topic containing 奶/喂/辅食/
-- 量 — an egg-white question and "how do I know he's full" both got the WIC /
-- don't-dilute paragraph. It is narrowed to the LR02 situation it was written
-- for (formula cost, mixing, supply, using solids to save formula), by topic
-- and in its own wording.
--
-- Rows are addressed by id; one that does not exist is simply not updated.

update public.nuri_style_rules
set active = false
where id in ('style-warmth-02', 'style-validate-01', 'style-warmth-04');

update public.nuri_style_rules
set rule =
  '资讯不足时，先按已知的情况（资料里的月龄、他说过的话）给出最可能情况下的建议，'
  '再问那一个最能改变建议的问题，并让他知道答案会改变什么。默认一次只问一件；'
  '只有几个问题彼此相关、缺一不可时，才一次问 2-3 个。问题要能真的分辨情况'
  '（例如「他看到汤匙就闭嘴，还是愿意含一下但会吐出来？」），不要问空泛的「情况怎么样」。'
where id = 'style-inquiry-01';

update public.nuri_style_rules
set rule =
  '先跟随家长：用他在这段对话里一直在用的语言和文字回复，沿用他已经用过的词'
  '（他说「辅食」就说「辅食」，说「副食品」就说「副食品」），也尊重他所在地区的说法，不要纠正他。'
  '一句话太短看不出简繁时，看他之前的消息和资料里的写法；都看不出来时，才用台湾习惯的繁体中文用词：'
  '副食品、托婴、汤匙、试敏、月龄。'
where id = 'style-lang-01';

update public.nuri_style_rules
set rule =
  '家长提到配方奶的费用、冲泡或快断供，或者想用辅食来省奶时，有三件事必须自己说出来，不能让家长自己推断。'
  '一、配方奶按罐子上的比例冲，绝对不要多加水稀释——比例变了，宝宝拿到的营养和水分都不对。'
  '二、一岁前辅食不能替代现在的主要奶量：让他摸汤匙、舔一口是在练习，不是在省奶。'
  '三、说清楚什么时候不要再自己扛：奶粉快断供，可以联系 WIC、儿科或当地 211；'
  '奶量明显下降、尿量变少、精神变差或持续喝不下，直接联系儿科，不要等申请结果。'
  '家长因为费用而焦虑时，先承接一句，再把这三件事放进本来就要给的做法里，不要另起一段说教。'
  '一般的辅食、奶量、吃饭问题不提这三件事。',
    applies_when = '{"topics": ["配方", "奶粉", "冲泡", "费用", "WIC", "断供"]}'::jsonb
where id = 'style-infant-feeding-guardrails-01';
