-- Distinguish reading the notification in the app's history from a system
-- notification tap. Existing opened_at remains the first successful content
-- open; a NULL system_push_opened_at means no native push tap was observed.
alter table public.notification_events
  add column if not exists open_source text;
alter table public.notification_events
  add column if not exists system_push_opened_at timestamptz;

alter table public.notification_events
  drop constraint if exists notification_events_open_source_check;
alter table public.notification_events
  add constraint notification_events_open_source_check
  check (open_source in ('system_push', 'inbox', 'unknown'));

comment on column public.notification_events.open_source is
  'Entrypoint of the first successful content open; NULL for legacy rows.';
comment on column public.notification_events.system_push_opened_at is
  'First successful open through a native system-notification route, if observed.';
