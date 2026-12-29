-- International Nuri-Testing only. No alternate project or public access.
-- A single bounded snapshot avoids implicit PostgREST page truncation.
create function public.nuri_alpha_supply_reviewed_v1()
returns table(items jsonb)
language sql stable security invoker
set search_path = ''
as $$
  select coalesce(jsonb_agg(to_jsonb(v) order by v.reviewed_at desc, v.content_id), '[]'::jsonb)
  from (
    select content_id, version_no, content_type, topic_key, title_zh, summary_zh,
           scenario, language_code, audio_language_code, subtitle_language_code,
           age_min_months, age_max_months, region_code, risk_level, valid_from,
           valid_until, canonical_url, publisher_name, verification_id,
           verified_at, review_id, reviewed_at
    from nuri_content_pool.available_contents
    where content_type in ('U1','U2','U4') and risk_level <> 'high'
    order by reviewed_at desc, content_id
    limit 3001
  ) as v;
$$;
revoke all on function public.nuri_alpha_supply_reviewed_v1() from public, anon, authenticated;
grant execute on function public.nuri_alpha_supply_reviewed_v1() to service_role;
