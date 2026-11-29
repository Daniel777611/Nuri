-- Run only against a disposable local database.
begin;
insert into public.users (id) values ('test-guest-owner-a'), ('test-guest-owner-b');

do $$
begin
  if has_function_privilege('anon', 'public.archive_guest_chat(text,text,jsonb)', 'execute')
    or has_function_privilege('authenticated', 'public.archive_guest_chat(text,text,jsonb)', 'execute')
    or has_table_privilege('anon', 'public.guest_chat_imports', 'select')
    or has_table_privilege('authenticated', 'public.guest_chat_imports', 'select') then
    raise exception 'guest archive is not service-only';
  end if;
end;
$$;

set local role service_role;
do $$
declare
  sample jsonb := '[{"role":"user","text":"A sample request"}]';
  i integer;
begin
  if public.archive_guest_chat('no-such-owner', repeat('b', 64), sample) <> 'missing'
    or public.archive_guest_chat('test-guest-owner-a', repeat('b', 64), '[]') <> 'invalid'
    or public.archive_guest_chat('test-guest-owner-a', repeat('b', 64), sample) <> 'saved'
    or public.archive_guest_chat('test-guest-owner-a', repeat('b', 64), sample) <> 'exists'
    or public.archive_guest_chat('test-guest-owner-b', repeat('b', 64), sample) <> 'saved' then
    raise exception 'guest archive authorization or deduplication failed';
  end if;
  for i in 1..4 loop
    if public.archive_guest_chat('test-guest-owner-a', lpad(i::text, 64, 'a'), sample) <> 'saved' then
      raise exception 'account reached guest archive capacity too early';
    end if;
  end loop;
  if public.archive_guest_chat('test-guest-owner-a', repeat('c', 64), sample) <> 'full' then
    raise exception 'guest archives exceeded capacity';
  end if;
end;
$$;

reset role;
delete from public.users where id = 'test-guest-owner-a';
do $$
begin
  if exists (select 1 from public.guest_chat_imports where user_id = 'test-guest-owner-a')
    or not exists (select 1 from public.guest_chat_imports where user_id = 'test-guest-owner-b') then
    raise exception 'account deletion did not cascade only its guest archives';
  end if;
end;
$$;
rollback;
