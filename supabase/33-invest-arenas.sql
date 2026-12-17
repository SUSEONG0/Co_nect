-- =====================================================================
-- 모의 투자: '리허설'(테스트 코드)과 '실제 행사'(본 코드)를 서버에서 따로 돌리기
-- 32-invest.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 바뀌는 것
--   - 테스트 코드로 들어온 사람들은 서로 같은 '리허설 판'에서 함께 진행해요(여러 명이 같이 연습 가능).
--     본 코드로 들어온 사람들은 '실제 판'에서 진행하고, 두 판의 팀·투자·결과는 서로 섞이지 않아요.
--   - 리허설 판은 '사람이 있는 팀'이 모두 투자하면 결과가 열려요. (실제 판은 11팀이 모두 투자해야 열려요)
--   - 어느 판에 들어갈지는 참여 코드를 넣을 때 정해져요(event_access.mode 가 'test' 이면 리허설, 'real' 이면 실제).
--   - 리허설 참가자는 앱에서 '리허설 처음부터 다시' 로 리허설 판만 비울 수 있어요. (실제 판은 못 건드려요)
--
-- 운영자용 쿼리
--   리허설 판 비우기:   delete from invest_bets where arena = 'test'; delete from invest_leaders where arena = 'test'; delete from invest_members where arena = 'test';
--   실제 판 비우기:     delete from invest_bets where arena = 'real'; delete from invest_leaders where arena = 'real'; delete from invest_members where arena = 'real';
--   진행 상황(판별):    select m.arena, m.team, count(*) as 인원, count(*) filter (where m.pitch_done) as 발표들음,
--                              exists (select 1 from invest_bets b where b.arena = m.arena and b.team = m.team) as 투자함
--                         from invest_members m group by m.arena, m.team order by m.arena, m.team;
--   팀장 바꾸기(실제):   update invest_leaders set user_id = '새 팀장 id' where arena = 'real' and team = 3;
-- =====================================================================

alter table invest_members add column if not exists arena text not null default 'real';
alter table invest_leaders add column if not exists arena text not null default 'real';
alter table invest_bets    add column if not exists arena text not null default 'real';

alter table invest_members drop constraint if exists invest_members_pkey;
alter table invest_members add primary key (arena, user_id);
alter table invest_leaders drop constraint if exists invest_leaders_pkey;
alter table invest_leaders add primary key (arena, team);
alter table invest_bets    drop constraint if exists invest_bets_pkey;
alter table invest_bets    add primary key (arena, team);
create index if not exists invest_members_arena_team_idx on invest_members (arena, team);

-- 이 사람이 들어와 있는 판 ('real' 또는 'test')
create or replace function public.invest_arena(me uuid)
returns text
language plpgsql stable security definer set search_path = public as $$
declare ar text;
begin
  select mode into ar from event_access where user_id = me;
  if ar is null then
    if invest_cfg('require_access') = 'true' then raise exception 'no_access'; end if;
    ar := 'real';
  end if;
  return ar;
end $$;

drop function if exists public.invest_compute();
create or replace function public.invest_compute(p_arena text)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  nteams int := invest_cfg('teams')::int;
  rates int[] := string_to_array(invest_cfg('rates'), ',')::int[];
  rpct int := invest_cfg('recv_pct')::int;
  need int; done int; rec int[] := array_fill(0, array[nteams]); bon int[] := array_fill(0, array[nteams]);
  rp int[] := array_fill(0, array[nteams]); sc int[] := array_fill(0, array[nteams]); rk int[] := array_fill(0, array[nteams]);
  top int[]; fin int[]; detail jsonb := '{}'::jsonb;
  b record; p jsonb; t int; k int; a int; bn int; n int;
begin
  select count(*) into done from invest_bets where arena = p_arena;
  -- 실제 판: 모든 팀이 투자해야 결과가 열려요. 리허설 판: 사람이 있는 팀이 모두 투자하면 열려요(적은 인원으로도 연습할 수 있게)
  need := case when p_arena = 'test' then (select count(distinct team) from invest_members where arena = 'test') else nteams end;
  if (done < need or need = 0) and invest_cfg('force_close') <> 'true' then return null; end if;

  for b in select team, picks from invest_bets where arena = p_arena loop
    for p in select * from jsonb_array_elements(b.picks) loop
      rec[(p->>'team')::int] := rec[(p->>'team')::int] + (p->>'amt')::int;
    end loop;
  end loop;

  select array_agg(x order by rec[x] desc, x) into top
    from (select generate_series(1, nteams) as x) s;
  top := top[1:3];

  for b in select team, picks from invest_bets where arena = p_arena loop
    detail := detail || jsonb_build_object(b.team::text, '[]'::jsonb);
    for p in select * from jsonb_array_elements(b.picks) loop
      k := array_position(top, (p->>'team')::int);
      if k is not null and k <= array_length(rates, 1) then
        a := (p->>'amt')::int; bn := round(a * rates[k] / 100.0)::int;
        bon[b.team] := bon[b.team] + bn;
        detail := jsonb_set(detail, array[b.team::text],
                    (detail->(b.team::text)) || jsonb_build_array(jsonb_build_object('team', (p->>'team')::int, 'rank', k, 'amt', a, 'bonus', bn)));
      end if;
    end loop;
  end loop;

  for t in 1..nteams loop
    rp[t] := round(rec[t] * rpct / 100.0)::int;
    sc[t] := bon[t] + rp[t];
  end loop;

  select array_agg(x order by sc[x] desc, rec[x] desc, x) into fin from (select generate_series(1, nteams) as x) s;
  for t in 1..nteams loop
    select count(*) into n from generate_series(1, nteams) y where sc[y] > sc[t];
    rk[t] := n + 1;
  end loop;

  return jsonb_build_object('teams', nteams, 'bets', done, 'received', to_jsonb(rec), 'top', to_jsonb(top),
    'bonus', to_jsonb(bon), 'recv_part', to_jsonb(rp), 'score', to_jsonb(sc), 'final', to_jsonb(fin), 'rank', to_jsonb(rk),
    'detail', detail, 'rates', to_jsonb(rates), 'recv_pct', rpct);
end $$;

create or replace function public.invest_state()
returns json
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; ar text; m record; lid uuid; lname text;
  counts int[] := array_fill(0, array[nteams]); r record; res jsonb;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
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
declare me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; ar text; m record;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  if p_team is null or p_team < 1 or p_team > nteams then raise exception 'bad team'; end if;
  if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no profile'; end if;
  select * into m from invest_members where user_id = me and arena = ar;
  if found and m.team <> p_team then
    if exists (select 1 from invest_bets where arena = ar and team = m.team) then raise exception 'team_locked'; end if;
    delete from invest_leaders where arena = ar and team = m.team and user_id = me;
  end if;
  if found and m.team = p_team then return public.invest_state(); end if;
  insert into invest_members (arena, user_id, team, pitch_done) values (ar, me, p_team, false)
  on conflict (arena, user_id) do update set team = excluded.team, pitch_done = false, joined_at = now();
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
  update invest_members set pitch_done = true where user_id = me and arena = ar;
  perform pg_advisory_xact_lock(1000 + m.team);
  select user_id into lid from invest_leaders where arena = ar and team = m.team;
  if lid is null then
    select user_id into lid from invest_members where arena = ar and team = m.team order by random() limit 1;
    insert into invest_leaders (arena, team, user_id) values (ar, m.team, lid) on conflict (arena, team) do nothing;
  end if;
  return public.invest_state();
end $$;

create or replace function public.invest_bet(p_picks jsonb)
returns json
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; total int := invest_cfg('total')::int;
  step int := invest_cfg('step')::int; npick int := invest_cfg('picks')::int; ar text;
  m record; p jsonb; sum_a int := 0; seen int[] := '{}'; t int; a int;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  select * into m from invest_members where user_id = me and arena = ar;
  if not found then raise exception 'no team'; end if;
  if not exists (select 1 from invest_leaders where arena = ar and team = m.team and user_id = me) then raise exception 'not leader'; end if;
  perform pg_advisory_xact_lock(2000 + m.team);
  if exists (select 1 from invest_bets where arena = ar and team = m.team) then raise exception 'already bet'; end if;
  if p_picks is null or jsonb_typeof(p_picks) <> 'array' or jsonb_array_length(p_picks) <> npick then raise exception 'bad picks'; end if;
  for p in select * from jsonb_array_elements(p_picks) loop
    t := (p->>'team')::int; a := (p->>'amt')::int;
    if t is null or a is null or t < 1 or t > nteams or t = m.team or a < 0 or a % step <> 0 or t = any(seen) then raise exception 'bad picks'; end if;
    seen := seen || t; sum_a := sum_a + a;
  end loop;
  if sum_a <> total then raise exception 'bad amount'; end if;
  insert into invest_bets (arena, team, leader_id, picks)
  select ar, m.team, me, (select jsonb_agg(jsonb_build_object('team', (x->>'team')::int, 'amt', (x->>'amt')::int)) from jsonb_array_elements(p_picks) x);
  return public.invest_state();
end $$;

-- 리허설 판만 비우기 (테스트 코드로 들어온 사람만, 실제 판은 건드리지 않아요)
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
  return public.invest_state();
end $$;

revoke all on function public.invest_arena(uuid)        from public, anon, authenticated;
revoke all on function public.invest_compute(text)      from public, anon, authenticated;
revoke all on function public.invest_state()            from public, anon;
revoke all on function public.invest_join(int)          from public, anon;
revoke all on function public.invest_pitch_done()       from public, anon;
revoke all on function public.invest_bet(jsonb)         from public, anon;
revoke all on function public.invest_reset_test()       from public, anon;
grant execute on function public.invest_state()         to authenticated;
grant execute on function public.invest_join(int)       to authenticated;
grant execute on function public.invest_pitch_done()    to authenticated;
grant execute on function public.invest_bet(jsonb)      to authenticated;
grant execute on function public.invest_reset_test()    to authenticated;
