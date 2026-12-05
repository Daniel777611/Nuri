-- A saved realtime utterance has an explicit modality, unlike older text.
insert into public.user_feature_events
  (user_id, feature, action, target_id, occurred_at, client_event_id)
select s.user_id, 'alpha_live_voice', 'send', m.id::text, m.created_at,
       md5('realtime_voice:' || m.id::text)::uuid
from public.chat_messages m
join public.chat_sessions s on s.id = m.session_id
join public.users u on u.id = s.user_id
where m.role = 'user' and m.transition->>'kind' = 'realtime_voice'
on conflict (user_id, client_event_id) do nothing;

create or replace function public.record_realtime_turn_usage()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  insert into public.user_feature_events
    (user_id, feature, action, target_id, occurred_at, client_event_id)
  select s.user_id, 'alpha_live_voice', 'send', new.id::text, new.created_at,
         md5('realtime_voice:' || new.id::text)::uuid
  from public.chat_sessions s join public.users u on u.id = s.user_id
  where s.id = new.session_id
  on conflict (user_id, client_event_id) do nothing;
  return new;
end;
$$;

revoke execute on function public.record_realtime_turn_usage() from public, anon, authenticated;

create trigger record_realtime_turn_usage
after insert on public.chat_messages
for each row when (new.role = 'user' and new.transition->>'kind' = 'realtime_voice')
execute function public.record_realtime_turn_usage();

-- Older clients did not stamp open time. An actual notification entry created
-- an AI row with this deterministic v5 identity, owned by the same account.
-- Recover this first open without guessing whether it came from the OS or inbox.
update public.notification_events n
set opened_at = m.created_at, open_source = coalesce(n.open_source, 'unknown')
from public.chat_messages m join public.chat_sessions s on s.id = m.session_id
where n.opened_at is null and n.user_id = s.user_id and m.role = 'ai'
  and m.id::text = extensions.uuid_generate_v5(
    '6ba7b811-9dad-11d1-80b4-00c04fd430c8'::uuid, 'nuri:notification-open:' || n.id::text
  )::text;
