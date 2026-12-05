-- Allow only named app features/actions used by the dashboard; RLS and grants stay in place.
alter table public.user_feature_events
  drop constraint if exists user_feature_events_feature_check,
  add constraint user_feature_events_feature_check check (feature in (
    'home', 'chat', 'daily_article', 'daily_video', 'community', 'nearby_activity',
    'tasks', 'library', 'family', 'profile', 'notifications', 'other',
    'alpha_live_voice', 'alpha_nearby_events', 'alpha_local_recommendations',
    'alpha_chat_media', 'alpha_product_comparison', 'alpha_drift_bottle',
    'alpha_community_translation', 'chat_typed_input', 'chat_voice_input',
    'chat_image_recognition', 'chat_photo_upload', 'voice_transcription_legacy',
    'community_voice_input', 'community_drift_bottle', 'community_parent_chat'
  )),
  drop constraint if exists user_feature_events_action_check,
  add constraint user_feature_events_action_check check (action in (
    'screen_view', 'open', 'source_click', 'chat_start', 'use', 'send', 'reply',
    'translate', 'summary_view', 'registration_click', 'comment'
  ));

-- Project durable community sends onto telemetry. Rows retain only an account,
-- action, object reference, and original time.
create or replace function public.record_community_feature_usage()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  actor text;
  feature_name text;
  action_name text;
  object_id text;
begin
  case tg_table_name
    when 'community_questions' then
      actor := new.author_id;
      feature_name := 'community_drift_bottle';
      action_name := 'send';
      object_id := new.id::text;
    when 'community_replies' then
      actor := new.author_id;
      feature_name := 'community_drift_bottle';
      action_name := 'reply';
      object_id := new.question_id::text;
    when 'community_comments' then
      actor := new.author_id;
      feature_name := 'community_drift_bottle';
      action_name := 'comment';
      object_id := new.question_id::text;
    when 'community_messages' then
      actor := new.sender_id;
      feature_name := 'community_parent_chat';
      action_name := 'send';
      object_id := new.conversation_id::text;
  end case;
  insert into public.user_feature_events
    (user_id, feature, action, target_id, occurred_at, client_event_id)
  values (actor, feature_name, action_name, object_id, new.created_at,
          md5(tg_table_name || ':' || new.id::text)::uuid)
  on conflict (user_id, client_event_id) do nothing;
  return new;
end;
$$;

revoke execute on function public.record_community_feature_usage() from public, anon, authenticated;

do $$
declare
  source_table text;
begin
  foreach source_table in array array[
    'community_questions', 'community_replies', 'community_comments', 'community_messages'
  ] loop
    execute format('create trigger record_feature_usage after insert on public.%I
      for each row execute function public.record_community_feature_usage()', source_table);
  end loop;
end;
$$;

with community_actions as (
  select author_id as user_id, 'community_drift_bottle' as feature, 'send' as action,
         id::text as target_id, created_at, 'community_questions:' || id::text as event_key
  from public.community_questions
  union all
  select author_id, 'community_drift_bottle', 'reply', question_id::text, created_at, 'community_replies:' || id::text
  from public.community_replies
  union all
  select author_id, 'community_drift_bottle', 'comment', question_id::text, created_at, 'community_comments:' || id::text
  from public.community_comments
  union all
  select sender_id, 'community_parent_chat', 'send', conversation_id::text, created_at, 'community_messages:' || id::text
  from public.community_messages
)
insert into public.user_feature_events
  (user_id, feature, action, target_id, occurred_at, client_event_id)
select user_id, feature, action, target_id, created_at, md5(event_key)::uuid
from community_actions
on conflict (user_id, client_event_id) do nothing;

-- Recover first card actions from saved timestamps. Keep the existing tracked
-- actions, including repeat taps. Match targetless legacy events only in a
-- short window because the original recorder wrote immediately after the stamp.
with card_actions as (
  select d.user_id, 'daily_article' as feature, a.action, d.id::text as target_id, a.moment
  from public.daily_post_cards d
  cross join lateral (values ('open', d.opened_at), ('source_click', d.source_clicked_at),
                             ('chat_start', d.chat_started_at)) a(action, moment)
  union all
  select d.user_id, 'daily_video', a.action, d.id::text, a.moment
  from public.daily_video_cards d
  cross join lateral (values ('open', d.opened_at), ('source_click', d.source_clicked_at),
                             ('chat_start', d.chat_started_at)) a(action, moment)
)
insert into public.user_feature_events
  (user_id, feature, action, target_id, occurred_at, client_event_id)
select c.user_id, c.feature, c.action, c.target_id, c.moment,
       md5(c.feature || ':' || c.action || ':' || c.target_id)::uuid
from card_actions c
where c.moment is not null and not exists (
  select 1 from public.user_feature_events e
  where e.user_id = c.user_id and e.feature = c.feature and e.action = c.action
    and e.occurred_at between c.moment - interval '10 seconds' and c.moment + interval '10 seconds'
    and (e.target_id = c.target_id or e.target_id is null)
)
on conflict (user_id, client_event_id) do nothing;

-- Provider logs prove the transcription call succeeded. The old call site
-- served both chat and community, so it cannot identify the surface.
insert into public.user_feature_events
  (user_id, feature, action, occurred_at, client_event_id)
select l.user_id, 'voice_transcription_legacy', 'use', l.created_at,
       md5('llm_call_logs:' || l.id)::uuid
from public.llm_call_logs l
join public.users u on u.id = l.user_id
where l.call_site = 'chat.transcribe' and l.api = 'audio' and l.status = 'ok'
on conflict (user_id, client_event_id) do nothing;

-- A stored photo proves an upload. Its presence alone does not prove analysis.
insert into public.user_feature_events
  (user_id, feature, action, target_id, occurred_at, client_event_id)
select s.user_id, 'chat_photo_upload', 'send', m.id::text, m.created_at,
       md5('chat_photo_upload:' || m.id::text)::uuid
from public.chat_messages m
join public.chat_sessions s on s.id = m.session_id
join public.users u on u.id = s.user_id
where m.role = 'user' and nullif(m.image_base64, '') is not null
on conflict (user_id, client_event_id) do nothing;


create or replace function public.record_chat_photo_usage()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  insert into public.user_feature_events
    (user_id, feature, action, target_id, occurred_at, client_event_id)
  select s.user_id, 'chat_photo_upload', 'send', new.id::text, new.created_at,
         md5('chat_photo_upload:' || new.id::text)::uuid
  from public.chat_sessions s join public.users u on u.id = s.user_id
  where s.id = new.session_id
  on conflict (user_id, client_event_id) do nothing;
  return new;
end;
$$;

revoke execute on function public.record_chat_photo_usage() from public, anon, authenticated;

create trigger record_chat_photo_usage
after insert on public.chat_messages
for each row when (new.role = 'user' and nullif(new.image_base64, '') is not null)
execute function public.record_chat_photo_usage();
