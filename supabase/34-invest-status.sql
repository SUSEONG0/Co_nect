-- =====================================================================
-- 모의 투자: 기다리는 화면에서 '어느 팀이 투자를 끝냈는지' 보여주기  (33-invest-arenas.sql 실행 후)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
-- 바뀌는 것: invest_state 가 투자를 마친 팀 번호 목록(bet_teams)도 돌려줘요.
-- =====================================================================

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
    'bet_teams', (select coalesce(jsonb_agg(team order by team), '[]'::jsonb) from invest_bets where arena = ar),
    'bets_needed', case when ar = 'test' then greatest(1, (select count(distinct team) from invest_members where arena = 'test')) else nteams end,
    'my_team_bet', case when m.team is null then false else exists (select 1 from invest_bets b where b.arena = ar and b.team = m.team) end,
    'result', invest_compute(ar));
  return res::json;
end $$;

revoke all on function public.invest_state() from public, anon;
grant execute on function public.invest_state() to authenticated;
