-- =====================================================================
-- 모의 투자: 팀을 고른 뒤 '대기 화면'에서 모든 팀이 준비될 때까지 기다리기  (34-invest-status.sql 실행 후)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 규칙
--   · 팀을 고르면 대기 화면으로 가요. 팀마다 '현재 인원/4명'이 보이고, 팀이 준비되면 초록색이 돼요.
--   · 팀 준비 완료 = 인원이 4명 이상이거나(invest_config 'team_size'), 팀장이 '팀 전원 확인'을 눌렀을 때.
--   · 모든 팀이 준비되면(실제 판: 11팀 모두 / 리허설 판: 사람이 있는 팀 모두) 전원이 동시에 발표 화면으로 넘어가요.
--   · 팀장 = 그 팀에 가장 먼저 들어온 사람(팀을 옮기면 남은 사람 중 가장 먼저 들어온 사람). 이전의 '발표 후 무작위'는 없어졌어요.
--   · 시작된 뒤에 늦게 들어온 사람은 기다리지 않고 바로 발표 화면으로 가요.
--
-- 운영자용
--   강제 시작(안 모인 팀이 있어도):  update invest_config set value = 'true' where key = 'force_start';   (끝나면 'false' 로 되돌리기)
--   판 비우기(실제):  기존 3줄에 더해  delete from invest_team_ready where arena = 'real';  delete from invest_started where arena = 'real';
--   판 비우기(리허설): 앱의 '리허설 처음부터 다시' 가 이제 대기 상태까지 함께 지워요.
-- =====================================================================

insert into invest_config (key, value) values ('team_size', '4'), ('force_start', 'false') on conflict (key) do nothing;

create table if not exists invest_team_ready (
  arena      text not null,
  team       int  not null,
  by_user    uuid references profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (arena, team)
);
create table if not exists invest_started (
  arena      text primary key,
  created_at timestamptz not null default now()
);
alter table invest_team_ready enable row level security;
alter table invest_started    enable row level security;
revoke all on invest_team_ready from anon, authenticated;
revoke all on invest_started    from anon, authenticated;

-- 준비된 팀 번호들 (인원이 team_size 이상이거나, 팀장이 '팀 전원 확인'을 누른 팀)
create or replace function public.invest_ready_teams(ar text)
returns int[]
language sql security definer set search_path = public as $$
  select coalesce(array_agg(t order by t), '{}'::int[])
    from generate_series(1, invest_cfg('teams')::int) t
   where (select count(*) from invest_members m where m.arena = ar and m.team = t) >= invest_cfg('team_size')::int
      or exists (select 1 from invest_team_ready r where r.arena = ar and r.team = t);
$$;

-- 시작하려면 준비돼야 하는 팀 수
create or replace function public.invest_ready_needed(ar text)
returns int
language sql security definer set search_path = public as $$
  select case when ar = 'test' then greatest(1, (select count(distinct team) from invest_members where arena = 'test'))
              else invest_cfg('teams')::int end;
$$;

-- 이 판이 시작됐는지 확인하고, 시작 조건이 되면 시작으로 기록해요(한 번 시작되면 계속 시작 상태)
create or replace function public.invest_started_check(ar text)
returns boolean
language plpgsql security definer set search_path = public as $$
declare rdy int[];
begin
  if exists (select 1 from invest_started where arena = ar) then return true; end if;
  -- 이미 발표 단계까지 간 사람이 있으면(이 기능이 들어오기 전 진행분) 시작된 것으로 봐요
  if exists (select 1 from invest_members where arena = ar and pitch_done)
     or (invest_cfg('force_start') = 'true' and exists (select 1 from invest_members where arena = ar)) then
    insert into invest_started (arena) values (ar) on conflict do nothing; return true;
  end if;
  rdy := invest_ready_teams(ar);
  if ar = 'test' then
    if exists (select 1 from invest_members where arena = 'test')
       and not exists (select 1 from (select distinct team from invest_members where arena = 'test') o where o.team <> all (rdy)) then
      insert into invest_started (arena) values (ar) on conflict do nothing; return true;
    end if;
  else
    if coalesce(array_length(rdy, 1), 0) >= invest_cfg('teams')::int then
      insert into invest_started (arena) values (ar) on conflict do nothing; return true;
    end if;
  end if;
  return false;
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

create or replace function public.invest_join(p_team int)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; ar text; m record; old_team int; lid uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  if p_team is null or p_team < 1 or p_team > nteams then raise exception 'bad team'; end if;
  if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no profile'; end if;
  select * into m from invest_members where user_id = me and arena = ar;
  old_team := case when found then m.team else null end;
  if found and m.team <> p_team then
    if exists (select 1 from invest_bets where arena = ar and team = m.team) then raise exception 'team_locked'; end if;
    delete from invest_leaders where arena = ar and team = m.team and user_id = me;
  end if;
  if found and m.team = p_team then return public.invest_state(); end if;
  insert into invest_members (arena, user_id, team, pitch_done) values (ar, me, p_team, false)
  on conflict (arena, user_id) do update set team = excluded.team, pitch_done = false, joined_at = now();
  -- 팀장 = 그 팀에 가장 먼저 들어온 사람 (팀을 옮기면 남은 사람 중 가장 먼저 들어온 사람이 이어받아요)
  perform pg_advisory_xact_lock(1000 + p_team);
  select user_id into lid from invest_members where arena = ar and team = p_team order by joined_at, user_id limit 1;
  insert into invest_leaders (arena, team, user_id) values (ar, p_team, lid) on conflict (arena, team) do nothing;
  if old_team is not null and old_team <> p_team then
    perform pg_advisory_xact_lock(1000 + old_team);
    select user_id into lid from invest_members where arena = ar and team = old_team order by joined_at, user_id limit 1;
    if lid is not null then insert into invest_leaders (arena, team, user_id) values (ar, old_team, lid) on conflict (arena, team) do nothing; end if;
  end if;
  return public.invest_state();
end $$;

create or replace function public.invest_pitch_done()
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); ar text; m record; lid uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  select * into m from invest_members where user_id = me and arena = ar;
  if not found then raise exception 'no team'; end if;
  if not invest_started_check(ar) then raise exception 'not_started'; end if;
  update invest_members set pitch_done = true where user_id = me and arena = ar;
  perform pg_advisory_xact_lock(1000 + m.team);
  select user_id into lid from invest_leaders where arena = ar and team = m.team;
  if lid is null then
    select user_id into lid from invest_members where arena = ar and team = m.team order by joined_at, user_id limit 1;
    insert into invest_leaders (arena, team, user_id) values (ar, m.team, lid) on conflict (arena, team) do nothing;
  end if;
  return public.invest_state();
end $$;

-- 팀장이 '팀 전원 확인'을 누르면 인원이 덜 차도 우리 팀은 준비 완료
create or replace function public.invest_team_confirm()
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); ar text; m record;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  select * into m from invest_members where user_id = me and arena = ar;
  if not found then raise exception 'no team'; end if;
  if not exists (select 1 from invest_leaders where arena = ar and team = m.team and user_id = me) then raise exception 'not leader'; end if;
  insert into invest_team_ready (arena, team, by_user) values (ar, m.team, me) on conflict do nothing;
  perform invest_started_check(ar);
  return public.invest_state();
end $$;

create or replace function public.invest_reset_test()
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  if invest_arena(me) <> 'test' then raise exception 'not rehearsal'; end if;
  delete from invest_bets    where arena = 'test';
  delete from invest_leaders where arena = 'test';
  delete from invest_members where arena = 'test';
  delete from invest_team_ready where arena = 'test';
  delete from invest_started where arena = 'test';
  return public.invest_state();
end $$;

revoke all on function public.invest_ready_teams(text)   from public, anon, authenticated;
revoke all on function public.invest_ready_needed(text)  from public, anon, authenticated;
revoke all on function public.invest_started_check(text) from public, anon, authenticated;
revoke all on function public.invest_team_confirm()      from public, anon;
grant execute on function public.invest_team_confirm()   to authenticated;
