-- Push opens are distinct from community inbox reads (read_at).
alter table public.notification_events
  add column if not exists opened_at timestamptz;

comment on column public.notification_events.opened_at is
  'First successfully handled non-community notification open. NULL means no open was recorded.';

-- Keep append-only, bounded feature events separate from notification data.
create table if not exists public.user_feature_events (
  id uuid primary key default gen_random_uuid(),
  user_id text not null references public.users(id) on delete cascade,
  feature text not null check (feature in (
    'home', 'chat', 'daily_article', 'daily_video', 'community', 'nearby_activity',
    'tasks', 'library', 'family', 'profile', 'notifications', 'other'
  )),
  action text not null check (action in ('screen_view', 'open', 'source_click', 'chat_start')),
  platform text check (platform in ('web', 'ios', 'android')),
  target_id text check (char_length(target_id) <= 128),
  occurred_at timestamptz not null default now(),
  client_event_id uuid,
  constraint user_feature_events_user_client_event_key unique (user_id, client_event_id)
);

create index if not exists user_feature_events_user_time_idx on public.user_feature_events (user_id, occurred_at desc);
create index if not exists user_feature_events_time_idx on public.user_feature_events (occurred_at desc);

alter table public.user_feature_events enable row level security;
-- Supabase configurations differ in their default Data API grants. Set them explicitly.
revoke all on table public.user_feature_events from public, anon, authenticated, service_role;
grant select, insert on table public.user_feature_events to service_role;
