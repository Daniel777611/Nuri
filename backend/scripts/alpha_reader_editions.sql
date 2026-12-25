-- Optional, manual Nuri-Testing extension to content pool V1. Not a shared
-- Supabase migration. No user data, seed articles, public API or write RPC.
begin;
create table nuri_content_pool.reader_editions (
    content_id text not null,
    version_no integer not null,
    review_id bigint not null references nuri_content_pool.reviews(review_id),
    -- Editorial receipt must cover THIS exact bundle, not just the source URL.
    release_evidence_ref text not null check (length(btrim(release_evidence_ref)) > 0),
    specialist_evidence_ref text,
    bundle jsonb not null check (jsonb_typeof(bundle) = 'object'
      and bundle ?& array['document','references','publication']
      and octet_length(bundle::text) <= 262144),
    primary key (content_id, version_no, review_id),
    foreign key (content_id, version_no) references nuri_content_pool.content_versions(content_id, version_no)
);
create index reader_editions_review_idx on nuri_content_pool.reader_editions(review_id);
alter table nuri_content_pool.reader_editions enable row level security;
alter table nuri_content_pool.reader_editions force row level security;
create trigger reader_editions_append_only before update or delete on nuri_content_pool.reader_editions
  for each row execute function nuri_content_pool.reject_mutation();
revoke all on nuri_content_pool.reader_editions from public, anon, authenticated, service_role;
grant select on nuri_content_pool.reader_editions to service_role;
-- A rights withdrawal, re-review or superseding version removes the old
-- edition from this read immediately; the delivery snapshot is NOT authority.
create view nuri_content_pool.available_reader_editions with (security_invoker=true) as
select v.*, e.bundle from nuri_content_pool.available_contents v
join nuri_content_pool.reader_editions e using (content_id,version_no,review_id)
join nuri_content_pool.content_versions original using (content_id,version_no)
where v.content_type in ('U1','U2')
  and original.rights_status in ('owned','licensed')
  and e.bundle->'publication'->>'status' = 'published'
  and (not (coalesce(e.bundle->'document'->'reviewFlags','[]'::jsonb) ? 'specialist_review'
      or coalesce(e.bundle->'document'->'review_flags','[]'::jsonb) ? 'specialist_review'
      or coalesce(e.bundle->'publication'->'review_flags','[]'::jsonb) ? 'specialist_review'
      or coalesce(e.bundle->'publication'->'reviewFlags','[]'::jsonb) ? 'specialist_review'
      or e.bundle->'publication' @> '{"specialist_required":true}'::jsonb or v.risk_level='high')
      or (coalesce(length(btrim(e.specialist_evidence_ref)),0)>0
          and e.bundle->'publication'->>'specialist_review' in ('approved','passed')))
  and coalesce(e.bundle->'document'->>'push_template',e.bundle->'document'->>'pushTemplate',
               e.bundle->'document'->>'template') = v.content_type;
revoke all on nuri_content_pool.available_reader_editions from public, anon, authenticated, service_role;
grant select on nuri_content_pool.available_reader_editions to service_role;
commit;
