-- Alpha only. All access is through the authenticated API/service role.
-- The durable library outlives recommendation history. Neither title nor
-- source URLs, profiles or chat text go into recommendation events.
begin;
create table if not exists public.push_content_states (
    user_id text not null references public.users(id) on delete cascade,
    content_id text not null,
    content_version text not null,
    kind text not null check (kind in ('daily_post','learning_card','daily_video','local_activity')),
    template text not null check (template in ('U1','U2','U3','U4','U6','U7')),
    item_id text not null check (length(item_id) between 1 and 128),
    recommendation_id text, content_category text, prepared_content_set_id text,
    title text,
    saved boolean not null default false,
    disliked boolean not null default false,
    reason_ids text[] not null default '{}',
    revision bigint not null check (revision >= 1),
    updated_at timestamptz not null,
    active boolean generated always as (saved or disliked) stored,
    primary key (user_id, content_id),
    check (cardinality(reason_ids) <= 12 and (disliked or cardinality(reason_ids) = 0))
);
create index if not exists push_states_recent on public.push_content_states
    (user_id, updated_at desc, content_id);
-- A receipt is deliberately separate from analytics. A repeat of an old
-- operation returns the current state even after the user clears the item.
create table if not exists public.push_feedback_receipts (
    user_id text not null,
    event_id uuid not null,
    content_id text not null,
    request_hash text not null,
    revision bigint not null,
    signal_recorded boolean not null,
    primary key (user_id,event_id),
    foreign key (user_id,content_id) references public.push_content_states(user_id,content_id) on delete cascade
);
alter table public.push_content_states enable row level security;
alter table public.push_feedback_receipts enable row level security;
revoke all on public.push_content_states, public.push_feedback_receipts from public, anon, authenticated;
grant select, insert, update, delete on public.push_content_states to service_role;
grant select, insert on public.push_feedback_receipts to service_role;

create or replace function public.nuri_push_feedback(
    p_uid text, p_event_id uuid, p_reference jsonb, p_action text,
    p_reasons text[], p_revision bigint, p_learn boolean, p_privacy_key text
) returns jsonb language plpgsql security invoker set search_path = '' as $$
declare
    st public.push_content_states%rowtype;
    receipt public.push_feedback_receipts%rowtype;
    cid text := p_reference->>'content_id';
    request_hash text := md5(jsonb_build_array(cid,p_action,p_reasons)::text);
    can_learn boolean := false;
    feed_id text := p_reference->>'feed_request_id';
    changed_at timestamptz;
begin
    -- Serialize this user's tiny state transitions, including the first insert.
    perform pg_advisory_xact_lock(hashtextextended('push-state:' || p_uid, 0));
    select * into st from public.push_content_states where user_id=p_uid and content_id=cid;
    select * into receipt from public.push_feedback_receipts where user_id=p_uid and event_id=p_event_id;
    if found then
        if receipt.request_hash <> request_hash then
            return jsonb_build_object('status','event_collision');
        end if;
        return jsonb_build_object('status','ok','item',to_jsonb(st)-'user_id'-'active',
                                  'signal_recorded',receipt.signal_recorded);
    end if;
    if (p_revision is not null and p_revision <> coalesce(st.revision,0))
       or (p_action='set_reasons' and st.disliked is not true) then
        return jsonb_build_object('status','conflict','item',
            case when st.revision is not null then to_jsonb(st)-'user_id'-'active' end);
    end if;
    if st.revision is null and p_action not in ('save','dislike') then
        return jsonb_build_object('status','missing');
    end if;
    if p_action not in ('save','unsave','dislike','undo_dislike','set_reasons') then
        raise exception 'unknown feedback action';
    end if;
    if p_action not in ('save','dislike') then
        p_reference := to_jsonb(st);
    end if;
    changed_at := clock_timestamp();
    insert into public.push_content_states as old
        (user_id,content_id,content_version,kind,template,item_id,recommendation_id,content_category,
         prepared_content_set_id,title,saved,disliked,reason_ids,revision,updated_at)
    values (p_uid,cid,p_reference->>'content_version',p_reference->>'kind',p_reference->>'template',
            p_reference->>'item_id',p_reference->>'recommendation_id',p_reference->>'content_category',
            p_reference->>'prepared_content_set_id',p_reference->>'title',p_action='save',
            p_action in ('dislike','set_reasons'),coalesce(p_reasons,'{}'),1,changed_at)
    on conflict (user_id,content_id) do update set
        saved = case when p_action in ('save','unsave') then p_action='save' else old.saved end,
        disliked = case when p_action in ('dislike','undo_dislike') then p_action='dislike' else old.disliked end,
        reason_ids = case when p_action='undo_dislike' then '{}'
                          when p_action in ('dislike','set_reasons') then coalesce(p_reasons,'{}')
                          else old.reason_ids end,
        updated_at = changed_at, revision = old.revision+1,
        title = case when p_action in ('save','dislike') then excluded.title else old.title end,
        prepared_content_set_id = case when p_action in ('save','dislike') then excluded.prepared_content_set_id
                                       else old.prepared_content_set_id end,
        content_version = case when p_action in ('save','dislike') then excluded.content_version else old.content_version end
    returning * into st;

    if p_learn and st.template <> 'U7' then
        -- A concurrent explicit privacy revocation must win over in-flight
        -- actions checked before the user's settings were saved.
        select (value::jsonb->'allow_history_training')='true'::jsonb into can_learn
          from public.app_settings where key=p_privacy_key for share;
        if not found then can_learn := true; end if;
    end if;
    if can_learn then
        insert into public.recommendation_events(user_id,event_id,event_type,card_id,occurred_at,event_data)
        values(p_uid,'push:' || p_event_id::text,'push_feedback',st.item_id,changed_at,
            jsonb_strip_nulls(jsonb_build_object('content_id',cid,'content_version',st.content_version,
            'template',st.template,'feed_request_id',feed_id,'recommendation_id',st.recommendation_id,'content_category',st.content_category,
            'prepared_content_set_id',st.prepared_content_set_id,'revision',st.revision,'action',p_action,
            'reason_ids',case when p_action in ('dislike','set_reasons') then st.reason_ids end)));
        -- Same bounds as outcome_store. No duplicate durable recommender state.
        delete from public.recommendation_events where user_id=p_uid and (
            occurred_at < changed_at - interval '120 days' or id in (
                select id from public.recommendation_events where user_id=p_uid
                order by occurred_at desc,id desc offset 240
            ));
    end if;
    insert into public.push_feedback_receipts(user_id,event_id,content_id,request_hash,revision,signal_recorded)
        values (p_uid,p_event_id,cid,request_hash,st.revision,coalesce(can_learn,false));
    return jsonb_build_object('status','ok','item',to_jsonb(st)-'user_id'-'active',
                              'signal_recorded',coalesce(can_learn,false));
end;
$$;
revoke all on function public.nuri_push_feedback(text,uuid,jsonb,text,text[],bigint,boolean,text)
  from public, anon, authenticated;
grant execute on function public.nuri_push_feedback(text,uuid,jsonb,text,text[],bigint,boolean,text) to service_role;
commit;
