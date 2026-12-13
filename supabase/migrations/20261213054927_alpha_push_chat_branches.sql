-- Alpha only. No credentials, sample content, or rewrite of existing messages.
-- One main session stays one main session. Private turns, including images and
-- reply ratings, cascade when that session is wiped or the account is removed.
begin;
create table if not exists public.push_chat_branches (
  id uuid primary key,
  session_id text not null references public.chat_sessions(id) on delete cascade,
  user_id text not null references public.users(id) on delete cascade,
  content_id text not null,
  reference jsonb not null,
  title text not null,
  origin_version text not null,
  evidence jsonb not null,
  created_at timestamptz not null default now(),
  unique (session_id, content_id)
);
create index if not exists push_chat_branches_owner on public.push_chat_branches(user_id);
create table if not exists public.push_chat_turns (
  id uuid primary key,
  sequence bigint generated always as identity,
  branch_id uuid not null references public.push_chat_branches(id) on delete cascade,
  client_message_id text not null,
  question text not null,
  image_base64 text,
  has_image boolean generated always as (image_base64 is not null) stored,
  state text not null check (state in ('generating','failed','stopped','complete')),
  generation_id text not null,
  claim_token uuid not null,
  started_at timestamptz not null default now(),
  answer text,
  answer_id uuid not null unique,
  feedback_rating text check (feedback_rating in ('like','dislike')),
  report_reason text check (report_reason in ('harmful','offensive','misleading','other')),
  report_note text,
  reported_at timestamptz,
  created_at timestamptz not null default now(),
  answered_at timestamptz,
  unique (branch_id, client_message_id),
  check ((state = 'complete') = (answer is not null and answered_at is not null))
);
create index if not exists push_chat_turn_order on public.push_chat_turns(branch_id, sequence desc);
create unique index if not exists push_chat_one_generation
  on public.push_chat_turns(branch_id) where state = 'generating';
alter table public.push_chat_branches enable row level security;
alter table public.push_chat_turns enable row level security;
revoke all on public.push_chat_branches, public.push_chat_turns from public, anon, authenticated;
grant select, insert, delete on public.push_chat_branches to service_role;
grant select, insert, update, delete on public.push_chat_turns to service_role;

-- Trigger runs inside the same transaction as the first question. Subsequent
-- turns can never move the marker or insert a duplicate. The marker deliberately
-- has no text or card_id: it's neither a parent turn nor a topic switch.
create or replace function public.nuri_push_branch_marker()
returns trigger language plpgsql set search_path = '' as $$
declare
  b public.push_chat_branches%rowtype;
begin
  if tg_op = 'DELETE' then
    delete from public.chat_messages
      where id = old.id::text and session_id = old.session_id
        and transition->>'kind' = 'push_branch' and transition->>'branch_id' = old.id::text;
    return old;
  end if;
  select br.* into strict b from public.push_chat_branches br
    join public.chat_sessions s on s.id = br.session_id and s.user_id = br.user_id
    where br.id = new.branch_id;
  insert into public.chat_messages (id, session_id, role, text, transition, created_at)
  values (b.id::text, b.session_id, 'ai', '',
    jsonb_build_object('kind','push_branch','branch_id',b.id,'title',b.title,
                       'reference',b.reference,'content_id',b.content_id,'origin_version',b.origin_version),
    new.created_at)
  on conflict (id) do nothing;
  if not found and not exists (
    select 1 from public.chat_messages m where m.id = b.id::text and m.session_id = b.session_id
      and m.transition->>'kind' = 'push_branch' and m.transition->>'branch_id' = b.id::text
  ) then
    raise exception 'push branch marker conflict';
  end if;
  return new;
end;
$$;
revoke all on function public.nuri_push_branch_marker() from public, anon, authenticated;
grant execute on function public.nuri_push_branch_marker() to service_role;
drop trigger if exists nuri_insert_push_marker on public.push_chat_turns;
create trigger nuri_insert_push_marker after insert on public.push_chat_turns
  for each row execute function public.nuri_push_branch_marker();
drop trigger if exists nuri_remove_push_marker on public.push_chat_branches;
create trigger nuri_remove_push_marker after delete on public.push_chat_branches
  for each row execute function public.nuri_push_branch_marker();
commit;
