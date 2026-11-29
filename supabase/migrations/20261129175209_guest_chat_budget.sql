-- Guest chat stores anonymous budget counters, never conversation or family data.
create table public.guest_chat_budget (
  bucket_day date not null,
  bucket_key text not null check (bucket_key = 'site' or bucket_key ~ '^[gn]:[0-9a-f]{64}$'),
  reserved_tokens integer not null check (reserved_tokens >= 0),
  primary key (bucket_day, bucket_key)
);

alter table public.guest_chat_budget enable row level security;
revoke all on table public.guest_chat_budget from public, anon, authenticated;
grant select, insert, update, delete on table public.guest_chat_budget to service_role;

create function public.reserve_guest_chat_tokens(p_guest text, p_network text, p_cost integer)
returns boolean
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_day date := (statement_timestamp() at time zone 'UTC')::date;
  v_guest text := 'g:' || p_guest;
  v_network text := 'n:' || p_network;
  v_site_used integer;
  v_guest_used integer;
  v_network_used integer;
begin
  if p_cost is null or p_cost not between 1 and 2500
    or p_guest is null or p_guest !~ '^[0-9a-f]{64}$'
    or p_network is null or p_network !~ '^[0-9a-f]{64}$' then
    return false;
  end if;

  insert into public.guest_chat_budget values (v_day, 'site', 0) on conflict do nothing;
  -- Lock the global row first. This makes the three tests and increments atomic across function instances.
  select reserved_tokens into v_site_used from public.guest_chat_budget
    where bucket_day = v_day and bucket_key = 'site' for update;
  if v_site_used + p_cost > 150000 then return false; end if;

  select reserved_tokens into v_guest_used from public.guest_chat_budget
    where bucket_day = v_day and bucket_key = v_guest;
  if coalesce(v_guest_used, 0) + p_cost > 4500 then return false; end if;

  select reserved_tokens into v_network_used from public.guest_chat_budget
    where bucket_day = v_day and bucket_key = v_network;
  if coalesce(v_network_used, 0) + p_cost > 13500 then return false; end if;

  insert into public.guest_chat_budget as budget values (v_day, v_guest, p_cost), (v_day, v_network, p_cost)
    on conflict (bucket_day, bucket_key) do update
      set reserved_tokens = budget.reserved_tokens + excluded.reserved_tokens;
  update public.guest_chat_budget set reserved_tokens = reserved_tokens + p_cost
    where bucket_day = v_day and bucket_key = 'site';

  if v_site_used = 0 then
    delete from public.guest_chat_budget where bucket_day < v_day - 1;
  end if;
  return true;
end;
$$;

revoke all on function public.reserve_guest_chat_tokens(text, text, integer) from public, anon, authenticated;
grant execute on function public.reserve_guest_chat_tokens(text, text, integer) to service_role;
