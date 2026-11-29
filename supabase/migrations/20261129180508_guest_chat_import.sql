create table public.guest_chat_imports (
  user_id text not null references public.users(id) on delete cascade,
  digest text not null check (digest ~ '^[0-9a-f]{64}$'),
  messages jsonb not null check (jsonb_typeof(messages) = 'array' and octet_length(messages::text) <= 160000),
  created_at timestamptz not null default now(),
  primary key (user_id, digest)
);

alter table public.guest_chat_imports enable row level security;
revoke all on table public.guest_chat_imports from public, anon, authenticated;
grant select, insert, delete on table public.guest_chat_imports to service_role;

create function public.archive_guest_chat(p_user_id text, p_digest text, p_messages jsonb)
returns text
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if p_digest is null or p_digest !~ '^[0-9a-f]{64}$' or p_messages is null
    or jsonb_typeof(p_messages) <> 'array' or octet_length(p_messages::text) > 160000 then
    return 'invalid';
  end if;
  if jsonb_array_length(p_messages) not between 1 and 60 then return 'invalid'; end if;
  -- Serialize imports to this account, including concurrent device imports.
  perform 1 from public.users where id = p_user_id for update;
  if not found then return 'missing'; end if;
  if exists (select 1 from public.guest_chat_imports where user_id = p_user_id and digest = p_digest) then
    return 'exists';
  end if;
  if (select count(*) from public.guest_chat_imports where user_id = p_user_id) >= 5 then return 'full'; end if;
  insert into public.guest_chat_imports (user_id, digest, messages) values (p_user_id, p_digest, p_messages);
  return 'saved';
end;
$$;

revoke all on function public.archive_guest_chat(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.archive_guest_chat(text, text, jsonb) to service_role;
