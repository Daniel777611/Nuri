alter table public.user_feature_events
  drop constraint if exists user_feature_events_feature_check,
  add constraint user_feature_events_feature_check check (feature in (
    'home', 'chat', 'daily_article', 'daily_video', 'community', 'nearby_activity',
    'tasks', 'library', 'family', 'profile', 'notifications', 'other',
    'alpha_live_voice', 'alpha_nearby_events', 'alpha_local_recommendations',
    'alpha_chat_media', 'alpha_product_comparison', 'alpha_drift_bottle',
    'alpha_community_translation'
  )),
  drop constraint if exists user_feature_events_action_check,
  add constraint user_feature_events_action_check check (action in (
    'screen_view', 'open', 'source_click', 'chat_start', 'use', 'send', 'reply', 'translate'
  ));

-- Recover delivered Alpha cards within the dashboard's 90-day window.
-- Run this before the Alpha writer is deployed. Only the recorded kind, time
-- and linked account are used. Other experiments have no inferred history.
insert into public.user_feature_events (user_id, feature, action, occurred_at, client_event_id)
select s.user_id,
       case m.transition->>'kind'
         when 'chat_media' then 'alpha_chat_media'
         when 'product_comparison' then 'alpha_product_comparison'
       end,
       'use',
       m.created_at,
       md5('nuri-alpha-delivered-card:' || m.id::text)::uuid
from public.chat_messages m
join public.chat_sessions s on s.id = m.session_id
join public.users u on u.id = s.user_id
where m.role = 'ai'
  and m.created_at >= current_timestamp - interval '90 days'
  and m.transition->>'kind' in ('chat_media', 'product_comparison')
on conflict (user_id, client_event_id) do nothing;
