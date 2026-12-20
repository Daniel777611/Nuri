-- International Nuri-Testing only. Not an automatic migration.
-- Apply once after verifying target; no existing tables are modified.
begin;
set local lock_timeout = '2s';
create table public.alpha_family_plan_versions (
    user_id text not null references public.users(id) on delete cascade,
    id uuid not null,
    version integer not null check (version > 0),
    request_id uuid not null,
    plan jsonb not null check (jsonb_typeof(plan) = 'object' and octet_length(plan::text) <= 120000),
    updated_at timestamptz not null default clock_timestamp(),
    previous_version integer generated always as (nullif(version - 1, 0)) stored,
    primary key (user_id, id, version),
    -- A racing edit must not resurrect a plan after deletion.
    foreign key (user_id, id, previous_version)
        references public.alpha_family_plan_versions (user_id, id, version) on delete cascade,
    unique (user_id, request_id)
);
alter table public.alpha_family_plan_versions enable row level security;
alter table public.alpha_family_plan_versions force row level security;
revoke all on public.alpha_family_plan_versions from public, anon, authenticated, service_role;
grant select, insert, delete on public.alpha_family_plan_versions to service_role;
create policy alpha_plans_backend_only on public.alpha_family_plan_versions
    for all to service_role using (true) with check (true);
create view public.alpha_family_plans with (security_invoker=true) as
    select distinct on (user_id, id) user_id, id, version, plan, updated_at
      from public.alpha_family_plan_versions
     order by user_id, id, version desc;
revoke all on public.alpha_family_plans from public, anon, authenticated, service_role;
grant select on public.alpha_family_plans to service_role;
create index alpha_family_plan_previous_idx
    on public.alpha_family_plan_versions (user_id, id, previous_version);
commit;
