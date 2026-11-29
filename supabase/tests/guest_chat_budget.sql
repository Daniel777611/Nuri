-- Run only against a disposable local database, after applying the guest migration.
begin;

do $$
begin
  if has_function_privilege('anon', 'public.reserve_guest_chat_tokens(text,text,integer)', 'execute')
    or has_function_privilege('authenticated', 'public.reserve_guest_chat_tokens(text,text,integer)', 'execute')
    or has_table_privilege('anon', 'public.guest_chat_budget', 'select')
    or has_table_privilege('authenticated', 'public.guest_chat_budget', 'select') then
    raise exception 'public clients must not access the quota';
  end if;
end;
$$;

set local role service_role;

do $$
declare
  k_network text := repeat('d', 64);
  k_guest text := repeat('e', 64);
  i integer;
begin
  if not public.reserve_guest_chat_tokens(k_guest, k_network, 2250)
    or not public.reserve_guest_chat_tokens(k_guest, k_network, 2250)
    or public.reserve_guest_chat_tokens(k_guest, k_network, 1) then
    raise exception 'guest limit is not enforced';
  end if;

  for i in 1..4 loop
    if not public.reserve_guest_chat_tokens(lpad(i::text, 64, '0'), k_network, 2250) then
      raise exception 'another guest sharing the network was blocked early';
    end if;
  end loop;
  if public.reserve_guest_chat_tokens(repeat('f', 64), k_network, 1) then
    raise exception 'network limit is not enforced';
  end if;

  if public.reserve_guest_chat_tokens('invalid', k_network, 1)
    or public.reserve_guest_chat_tokens(k_guest, k_network, 0)
    or public.reserve_guest_chat_tokens(k_guest, k_network, 2501) then
    raise exception 'invalid budgets must be rejected';
  end if;

  for i in 1..54 loop
    if not public.reserve_guest_chat_tokens(lpad(i::text, 64, 'a'), lpad(i::text, 64, 'b'), 2500) then
      raise exception 'site limit exhausted early';
    end if;
  end loop;
  if not public.reserve_guest_chat_tokens(repeat('a', 64), repeat('b', 64), 1500)
    or public.reserve_guest_chat_tokens(repeat('a', 64), repeat('b', 64), 1) then
    raise exception 'site limit is not enforced';
  end if;
end;
$$;

rollback;
