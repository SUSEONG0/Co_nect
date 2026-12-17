-- =====================================================================
-- 모의 투자: 팀장이 자리를 비우면(앱을 닫거나 '나가기') 같은 팀의 다른 사람이 자동으로 팀장이 돼요  (36-invest-lobby.sql 실행 후)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 규칙
--   · 앱은 화면이 켜져 있는 동안 몇 초마다 서버에 '접속 중' 신호를 보내요(invest_state 호출 = 신호).
--   · 팀장의 마지막 신호가 invest_config 'leader_timeout' 초(기본 120초)보다 오래됐고, 그 팀이 아직 투자 전이면,
--     같은 팀의 접속 중인 사람(마지막 신호가 timeout 안) 중 한 명이 무작위로 새 팀장이 돼요.
--   · 팀장이 '나가기'를 누르면(invest_leave) 기다리지 않고 바로 넘겨줘요.
--   · 접속 중인 팀원이 없으면 팀장을 바꾸지 않아요. 이미 투자한 팀은 바꾸지 않아요.
--   · 이전 팀장이 돌아오면 팀원으로 보여요(다시 팀장이 되지 않아요).
-- =====================================================================

alter table invest_members add column if not exists last_seen timestamptz not null default now();
insert into invest_config (key, value) values ('leader_timeout', '120') on conflict (key) do nothing;

create or replace function public.invest_leader_failover(ar text, tm int)
returns void
language plpgsql security definer set search_path = public as $$
declare lid uuid; secs int := invest_cfg('leader_timeout')::int; lseen timestamptz; nid uuid;
begin
  if tm is null then return; end if;
  perform pg_advisory_xact_lock(1000 + tm);
  select user_id into lid from invest_leaders where arena = ar and team = tm;
  if lid is null then return; end if;
  if exists (select 1 from invest_bets where arena = ar and team = tm) then return; end if;
  select last_seen into lseen from invest_members where arena = ar and user_id = lid;
  if lseen is not null and lseen > now() - make_interval(secs => secs) then return; end if;
  select user_id into nid from invest_members
   where arena = ar and team = tm and user_id <> lid and last_seen > now() - make_interval(secs => secs)
   order by random() limit 1;
  if nid is null then return; end if;
  update invest_leaders set user_id = nid, assigned_at = now() where arena = ar and team = tm;
end $$;

-- '나가기'를 누르면 앱이 부르는 함수: 내가 팀장이면 바로 같은 팀의 접속 중인 사람에게 넘겨요
create or replace function public.invest_leave()
returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); ar text; tm int;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  select team into tm from invest_members where user_id = me and arena = ar;
  if tm is null then return; end if;
  update invest_members set last_seen = now() - interval '1 day' where user_id = me and arena = ar;
  perform invest_leader_failover(ar, tm);
end $$;

create or replace function public.invest_state()
returns json
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; ar text; m record; lid uuid; lname text;
  counts int[] := array_fill(0, array[nteams]); r record; res jsonb; started boolean; rdy int[];
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  -- 접속 신호(하트비트) 기록 + 팀장이 자리를 비웠으면 같은 팀의 접속 중인 사람 중 한 명이 팀장을 이어받아요
  update invest_members set last_seen = now() where user_id = me and arena = ar;
  perform invest_leader_failover(ar, (select team from invest_members where user_id = me and arena = ar));
  started := invest_started_check(ar);
  rdy := invest_ready_teams(ar);
  for r in select team, count(*) as c from invest_members where arena = ar group by team loop
    if r.team between 1 and nteams then counts[r.team] := r.c; end if;
  end loop;
  select * into m from invest_members where user_id = me and arena = ar;
  if found then
    select l.user_id into lid from invest_leaders l where l.arena = ar and l.team = m.team;
    if lid is not null then select name into lname from profiles where id = lid; end if;
  end if;
  res := jsonb_build_object(
    'arena', ar,
    'started', started, 'ready_teams', to_jsonb(rdy), 'team_size', invest_cfg('team_size')::int, 'ready_needed', invest_ready_needed(ar),
    'teams', nteams, 'total', invest_cfg('total')::int, 'step', invest_cfg('step')::int, 'picks', invest_cfg('picks')::int,
    'rates', to_jsonb(string_to_array(invest_cfg('rates'), ',')::int[]), 'recv_pct', invest_cfg('recv_pct')::int,
    'team', m.team, 'pitch_done', coalesce(m.pitch_done, false),
    'leader_known', lid is not null, 'leader', (lid is not null and lid = me),
    'leader_name', case when lid is null then null else coalesce(nullif(btrim(lname), ''), '팀장') end,
    'team_counts', to_jsonb(counts), 'members', (select count(*) from invest_members where arena = ar),
    'bets_done', (select count(*) from invest_bets where arena = ar),
    'bets_needed', case when ar = 'test' then greatest(1, (select count(distinct team) from invest_members where arena = 'test')) else nteams end,
    'my_team_bet', case when m.team is null then false else exists (select 1 from invest_bets b where b.arena = ar and b.team = m.team) end,
    'result', invest_compute(ar));
  return res::json;
end $$;

revoke all on function public.invest_leader_failover(text, int) from public, anon, authenticated;
revoke all on function public.invest_leave()                    from public, anon;
grant execute on function public.invest_leave()                 to authenticated;
