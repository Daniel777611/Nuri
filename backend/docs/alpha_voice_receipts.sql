-- International Nuri-Testing (kyxnnrmyzmdutqylsxpw) only. Not an automatic migration.
-- One transient call-time scope per signed permit; never store the permit,
-- the provider call ID, audio, transcripts, names or profile fields here.
set local lock_timeout = '2s';
do $guard$
begin
    if to_regclass('public.alpha_family_plan_versions') is null
       or to_regclass('public.alpha_local_activity_scheduler') is null
       or exists (select 1 from cron.job where jobname = 'alpha_voice_receipts_expire_v1') then
        raise exception 'Expected isolated Alpha schema and unused cleanup job';
    end if;
end
$guard$;

create table public.alpha_voice_receipts (
    permit_digest text primary key check (permit_digest ~ '^[0-9a-f]{64}$'),
    session_id text not null references public.chat_sessions(id) on delete cascade,
    roster_context text not null check (roster_context ~ '^family:[0-9a-f]{64}$'),
    expires bigint not null check (expires > 0)
);
alter table public.alpha_voice_receipts enable row level security;
alter table public.alpha_voice_receipts force row level security;
revoke all on public.alpha_voice_receipts from public, anon, authenticated, service_role;
grant select, insert on public.alpha_voice_receipts to service_role;
create policy alpha_voice_read on public.alpha_voice_receipts for select to service_role using (true);
create policy alpha_voice_write on public.alpha_voice_receipts for insert to service_role with check (true);
create index alpha_voice_receipts_session_idx on public.alpha_voice_receipts(session_id);
create index alpha_voice_receipts_expiry_idx on public.alpha_voice_receipts(expires);

-- The API rejects expired permits immediately. This local job only prunes
-- expired receipts; it has no outbound action and never touches messages.
select cron.schedule('alpha_voice_receipts_expire_v1', '*/15 * * * *',
    $$delete from public.alpha_voice_receipts where expires < extract(epoch from now())$$);
