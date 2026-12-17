-- =====================================================================
-- 친구 요청 받기: 나에게 온 요청 목록 / 수락 / 거절  (02-connections.sql 실행 후)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 지금까지는 상대가 나를 '연결'해도 나는 그 사실을 알 수 없었고, 내가 상대를 '연결'해야만 친구가 됐어요.
-- 이제 알림에서 "나를 요청한 사람"을 보고 수락/거절할 수 있어요.
--   incoming_requests()        나에게 온 요청 목록(최신순)
--   accept_connect(요청한 사람)  수락: 티켓 없이 바로 친구가 돼요(요청한 사람 쪽에는 '친구가 됐어요' 알림이 가요)
--   decline_connect(요청한 사람) 거절: 요청이 사라져요(상대에게 거절했다고 알리지는 않아요)
--   connect_to / cancel_connect  연결 티켓을 없앴어요. 친구 요청은 횟수 제한 없이 보낼 수 있고, 대신 한 사람이 하루(24시간)에 30명까지만 보낼 수 있어요.
--                                (상한은 아래 daily_cap 숫자만 바꾸면 돼요)
-- =====================================================================

create or replace function public.incoming_requests()
returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not_logged_in'; end if;
  return coalesce((
    select json_agg(json_build_object('id', p.id, 'name', p.name, 'cohort', p.cohort,
                                      'interests', p.interests, 'color', p.color, 'at', c.created_at)
                    order by c.created_at desc)
      from connections c join profiles p on p.id = c.from_id
     where c.to_id = me and p.name is not null
       and not exists (select 1 from friendships f where f.user_a = least(me, c.from_id) and f.user_b = greatest(me, c.from_id))
  ), '[]'::json);
end $$;

create or replace function public.accept_connect(requester uuid)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); a uuid; b uuid;
begin
  if me is null then raise exception 'not_logged_in'; end if;
  if requester is null or requester = me then raise exception 'invalid_target'; end if;
  perform 1 from profiles where id in (me, requester) order by id for update;
  if not exists (select 1 from connections where from_id = requester and to_id = me) then
    raise exception 'no_request';
  end if;
  a := least(me, requester); b := greatest(me, requester);
  insert into friendships (user_a, user_b, a_seen, b_seen)
  values (a, b, a = me, b = me)                       -- 수락한 쪽은 바로 본 것으로, 요청한 쪽은 '새 친구' 알림이 가요
  on conflict do nothing;
  delete from connections where (from_id = me and to_id = requester) or (from_id = requester and to_id = me);
  return json_build_object('status', 'matched');
end $$;

create or replace function public.decline_connect(requester uuid)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not_logged_in'; end if;
  if requester is null or requester = me then raise exception 'invalid_target'; end if;
  delete from connections where from_id = requester and to_id = me;
  return json_build_object('status', 'declined');
end $$;

-- 하루 요청 수 기록(받은 사람이 수락/거절/취소해서 요청 표가 지워져도 세어지도록 따로 남겨요)
create table if not exists connect_log (
  from_id uuid not null references profiles(id) on delete cascade,
  at      timestamptz not null default now()
);
create index if not exists connect_log_idx on connect_log (from_id, at);
alter table connect_log enable row level security;
revoke all on connect_log from anon, authenticated;

-- 티켓 없이 친구 요청 (이미 상대가 나에게 요청했다면 바로 친구가 돼요)
create or replace function public.connect_to(target uuid)
returns json language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid(); a uuid; b uuid; matched boolean := false;
  daily_cap constant int := 30;
begin
  if me is null then raise exception 'not_logged_in'; end if;
  if target is null or target = me then raise exception 'invalid_target'; end if;
  perform 1 from profiles where id in (me, target) order by id for update;
  if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no_profile'; end if;
  if not exists (select 1 from profiles where id = target and name is not null) then raise exception 'invalid_target'; end if;
  a := least(me, target); b := greatest(me, target);
  if exists (select 1 from friendships where user_a = a and user_b = b) then raise exception 'already_friends'; end if;
  if exists (select 1 from connections where from_id = me and to_id = target) then
    return json_build_object('status', 'pending');            -- 이미 요청함
  end if;
  if exists (select 1 from connections where from_id = target and to_id = me) then
    delete from connections where (from_id = me and to_id = target) or (from_id = target and to_id = me);
    insert into friendships (user_a, user_b, a_seen, b_seen) values (a, b, a = me, b = me) on conflict do nothing;
    matched := true;
  else
    if (select count(*) from connect_log where from_id = me and at > now() - interval '24 hours') >= daily_cap then
      raise exception 'daily_limit';
    end if;
    insert into connections (from_id, to_id) values (me, target);
    insert into connect_log (from_id) values (me);
  end if;
  return json_build_object('status', case when matched then 'matched' else 'pending' end);
end $$;

-- 보낸 요청 취소 (티켓 환불은 없어요)
create or replace function public.cancel_connect(target uuid)
returns json language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not_logged_in'; end if;
  delete from connections where from_id = me and to_id = target;
  return json_build_object('status', 'cancelled');
end $$;

revoke all on function public.incoming_requests()        from public, anon;
revoke all on function public.accept_connect(uuid)       from public, anon;
revoke all on function public.decline_connect(uuid)      from public, anon;
grant execute on function public.incoming_requests()     to authenticated;
grant execute on function public.accept_connect(uuid)    to authenticated;
grant execute on function public.decline_connect(uuid)   to authenticated;
revoke all on function public.connect_to(uuid)           from public, anon;
revoke all on function public.cancel_connect(uuid)       from public, anon;
grant execute on function public.connect_to(uuid)        to authenticated;
grant execute on function public.cancel_connect(uuid)    to authenticated;
