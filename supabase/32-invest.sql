  -- =====================================================================
  -- 모의 투자(실제 행사용): 팀 선택, 팀장 배정, 투자, 결과를 서버에서 처리해요
  -- 31-event-code.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
  --
  -- 진행 방식 (정한 규칙)
  --   - 단계는 '각자' 넘겨요. 운영자가 한꺼번에 넘기지 않아요.
  --       팀 고르기 -> 발표 듣기(각자 '모두 들었어요') -> 팀장만 투자 / 팀원은 대기 -> 모든 팀이 투자하면 결과
  --   - 팀장: 그 팀원 중 서버가 무작위로 한 명을 정해요. (팀에서 처음으로 '발표를 모두 들었어요'를 누를 때 정해져요)
  --   - 투자: 팀장이 팀 투자금(1,000만원)을 우리 팀을 뺀 3팀에 100만원 단위로 나눠요. 한 팀에 몰아줘도 돼요(한도 없음).
  --   - 결과: 1차(받은 투자금 TOP3) -> 보너스(TOP3에 투자한 팀이 투자금의 50/30/10%) ->
  --           최종 점수 = 보너스 합계 + 받은 투자금의 10%. 점수가 같으면 공동 순위예요.
  --   - 코드(참여 코드)를 '본 코드'로 맞춘 사람만 참여할 수 있어요. (테스트 코드는 이 서버 기능을 쓰지 않고 앱 안 시연 화면만 써요)
  --
  -- 설정값은 invest_config 표에 있어요 (아래 운영자용 쿼리로 바꿀 수 있어요)
  --
  -- 운영자용 쿼리 (SQL Editor에서 직접 실행)
  --   진행 상황:    select m.team, count(*) as 인원, count(*) filter (where m.pitch_done) as 발표들음,
  --                        (select p.name from invest_leaders l join profiles p on p.id = l.user_id where l.team = m.team) as 팀장,
  --                        exists (select 1 from invest_bets b where b.team = m.team) as 투자함
  --                   from invest_members m group by m.team order by m.team;
  --   팀장 바꾸기:  update invest_leaders set user_id = '새 팀장 id' where team = 3;      (그 팀이 아직 투자 전일 때)
  --   팀 투자 취소: delete from invest_bets where team = 3;                              (팀장이 다시 투자할 수 있어요)
  --   일부 팀이 끝내 투자하지 않을 때 결과 열기:  update invest_config set value = 'true' where key = 'force_close';
  --   비율 바꾸기:  update invest_config set value = '50,30,10' where key = 'rates';
  --                update invest_config set value = '10' where key = 'recv_pct';
  --   전부 처음부터: truncate invest_members, invest_leaders, invest_bets;
  --   (시험 때 참여 코드 없이 해 보려면: update invest_config set value = 'false' where key = 'require_access';  끝나면 'true' 로 되돌리세요)
  -- =====================================================================
  
  create table if not exists invest_config (key text primary key, value text not null);
  insert into invest_config (key, value) values
    ('teams', '11'), ('total', '1000'), ('step', '100'), ('picks', '3'),
    ('rates', '50,30,10'), ('recv_pct', '10'), ('force_close', 'false'), ('require_access', 'true')
  on conflict (key) do nothing;
  
  create table if not exists invest_members (
    user_id    uuid primary key references profiles(id) on delete cascade,
    team       int  not null check (team >= 1),
    pitch_done boolean not null default false,
    joined_at  timestamptz not null default now()
  );
  create table if not exists invest_leaders (
    team        int primary key,
    user_id     uuid not null references profiles(id) on delete cascade,
    assigned_at timestamptz not null default now()
  );
  create table if not exists invest_bets (
    team       int primary key,
    leader_id  uuid not null references profiles(id) on delete cascade,
    picks      jsonb not null,                         -- [{"team": 2, "amt": 400}, ...]
    created_at timestamptz not null default now()
  );
  create index if not exists invest_members_team_idx on invest_members (team);
  alter table invest_config  enable row level security;
  alter table invest_members enable row level security;
  alter table invest_leaders enable row level security;
  alter table invest_bets    enable row level security;
  revoke all on invest_config, invest_members, invest_leaders, invest_bets from anon, authenticated;
  
  create or replace function public.invest_cfg(k text)
  returns text language sql stable security definer set search_path = public as $$
    select value from invest_config where key = k;
  $$;
  
  -- 결과 계산 (모든 팀이 투자했거나, 운영자가 force_close 를 켰을 때만 값이 있어요)
  create or replace function public.invest_compute()
  returns jsonb
  language plpgsql stable security definer set search_path = public as $$
  declare
    nteams int := invest_cfg('teams')::int;
    rates int[] := string_to_array(invest_cfg('rates'), ',')::int[];
    rpct int := invest_cfg('recv_pct')::int;
    done int; rec int[] := array_fill(0, array[nteams]); bon int[] := array_fill(0, array[nteams]);
    rp int[] := array_fill(0, array[nteams]); sc int[] := array_fill(0, array[nteams]); rk int[] := array_fill(0, array[nteams]);
    top int[]; fin int[]; detail jsonb := '{}'::jsonb;
    b record; p jsonb; t int; k int; a int; bn int; n int;
  begin
    select count(*) into done from invest_bets;
    if done < nteams and invest_cfg('force_close') <> 'true' then return null; end if;
  
    for b in select team, picks from invest_bets loop
      for p in select * from jsonb_array_elements(b.picks) loop
        rec[(p->>'team')::int] := rec[(p->>'team')::int] + (p->>'amt')::int;
      end loop;
    end loop;
  
    select array_agg(x order by rec[x] desc, x) into top
      from (select generate_series(1, nteams) as x) s;
    top := top[1:3];
  
    for b in select team, picks from invest_bets loop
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
      rk[t] := n + 1;                          -- 같은 점수는 공동 순위
    end loop;
  
    return jsonb_build_object('teams', nteams, 'bets', done, 'received', to_jsonb(rec), 'top', to_jsonb(top),
      'bonus', to_jsonb(bon), 'recv_part', to_jsonb(rp), 'score', to_jsonb(sc), 'final', to_jsonb(fin), 'rank', to_jsonb(rk),
      'detail', detail, 'rates', to_jsonb(rates), 'recv_pct', rpct);
  end $$;
  
  -- 내 상태 (앱이 계속 불러서 화면을 맞춰요)
  create or replace function public.invest_state()
  returns json
  language plpgsql security definer set search_path = public as $$
  declare
    me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; m record; lid uuid; lname text;
    counts int[] := array_fill(0, array[nteams]); r record; res jsonb;
  begin
    if me is null then raise exception 'not signed in'; end if;
    if invest_cfg('require_access') = 'true'
       and not exists (select 1 from event_access where user_id = me and mode = 'real') then
      raise exception 'no_access';
    end if;
    for r in select team, count(*) as c from invest_members group by team loop
      if r.team between 1 and nteams then counts[r.team] := r.c; end if;
    end loop;
    select * into m from invest_members where user_id = me;
    if found then
      select l.user_id into lid from invest_leaders l where l.team = m.team;
      if lid is not null then select name into lname from profiles where id = lid; end if;
    end if;
    res := jsonb_build_object(
      'teams', nteams, 'total', invest_cfg('total')::int, 'step', invest_cfg('step')::int, 'picks', invest_cfg('picks')::int,
      'rates', to_jsonb(string_to_array(invest_cfg('rates'), ',')::int[]), 'recv_pct', invest_cfg('recv_pct')::int,
      'team', m.team, 'pitch_done', coalesce(m.pitch_done, false),
      'leader_known', lid is not null, 'leader', (lid is not null and lid = me),
      'leader_name', case when lid is null then null else coalesce(nullif(btrim(lname), ''), '팀장') end,
      'team_counts', to_jsonb(counts), 'members', (select count(*) from invest_members),
      'bets_done', (select count(*) from invest_bets),
      'my_team_bet', case when m.team is null then false else exists (select 1 from invest_bets b where b.team = m.team) end,
      'result', invest_compute());
    return res::json;
  end $$;
  
  -- 팀 고르기 (투자 전이면 다른 팀으로 바꿀 수도 있어요)
  create or replace function public.invest_join(p_team int)
  returns json
  language plpgsql security definer set search_path = public as $$
  declare me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; m record;
  begin
    if me is null then raise exception 'not signed in'; end if;
    if invest_cfg('require_access') = 'true'
       and not exists (select 1 from event_access where user_id = me and mode = 'real') then raise exception 'no_access'; end if;
    if p_team is null or p_team < 1 or p_team > nteams then raise exception 'bad team'; end if;
    if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no profile'; end if;
    select * into m from invest_members where user_id = me;
    if found and m.team <> p_team then
      if exists (select 1 from invest_bets where team = m.team) then raise exception 'team_locked'; end if;
      delete from invest_leaders where team = m.team and user_id = me;      -- 내가 팀장이었다면 다시 뽑게 비워요
    end if;
    if found and m.team = p_team then return public.invest_state(); end if;
    insert into invest_members (user_id, team, pitch_done) values (me, p_team, false)
    on conflict (user_id) do update set team = excluded.team, pitch_done = false, joined_at = now();
    return public.invest_state();
  end $$;
  
  -- 발표를 모두 들었어요 (팀에 팀장이 없으면 이때 팀원 중 무작위로 한 명을 정해요)
  create or replace function public.invest_pitch_done()
  returns json
  language plpgsql security definer set search_path = public as $$
  declare me uuid := auth.uid(); m record; lid uuid;
  begin
    if me is null then raise exception 'not signed in'; end if;
    if invest_cfg('require_access') = 'true'
       and not exists (select 1 from event_access where user_id = me and mode = 'real') then raise exception 'no_access'; end if;
    select * into m from invest_members where user_id = me;
    if not found then raise exception 'no team'; end if;
    update invest_members set pitch_done = true where user_id = me;
    perform pg_advisory_xact_lock(1000 + m.team);
    select user_id into lid from invest_leaders where team = m.team;
    if lid is null then
      select user_id into lid from invest_members where team = m.team order by random() limit 1;
      insert into invest_leaders (team, user_id) values (m.team, lid) on conflict (team) do nothing;
    end if;
    return public.invest_state();
  end $$;
  
  -- 팀장의 투자: p_picks = [{"team": 2, "amt": 400}, {"team": 5, "amt": 300}, {"team": 7, "amt": 300}]
  create or replace function public.invest_bet(p_picks jsonb)
  returns json
  language plpgsql security definer set search_path = public as $$
  declare
    me uuid := auth.uid(); nteams int := invest_cfg('teams')::int; total int := invest_cfg('total')::int;
    step int := invest_cfg('step')::int; npick int := invest_cfg('picks')::int;
    m record; p jsonb; sum_a int := 0; seen int[] := '{}'; t int; a int;
  begin
    if me is null then raise exception 'not signed in'; end if;
    if invest_cfg('require_access') = 'true'
       and not exists (select 1 from event_access where user_id = me and mode = 'real') then raise exception 'no_access'; end if;
    select * into m from invest_members where user_id = me;
    if not found then raise exception 'no team'; end if;
    if not exists (select 1 from invest_leaders where team = m.team and user_id = me) then raise exception 'not leader'; end if;
    perform pg_advisory_xact_lock(2000 + m.team);
    if exists (select 1 from invest_bets where team = m.team) then raise exception 'already bet'; end if;
    if p_picks is null or jsonb_typeof(p_picks) <> 'array' or jsonb_array_length(p_picks) <> npick then raise exception 'bad picks'; end if;
    for p in select * from jsonb_array_elements(p_picks) loop
      t := (p->>'team')::int; a := (p->>'amt')::int;
      if t is null or a is null or t < 1 or t > nteams or t = m.team or a < 0 or a % step <> 0 or t = any(seen) then raise exception 'bad picks'; end if;
      seen := seen || t; sum_a := sum_a + a;
    end loop;
    if sum_a <> total then raise exception 'bad amount'; end if;
    insert into invest_bets (team, leader_id, picks)
    select m.team, me, (select jsonb_agg(jsonb_build_object('team', (x->>'team')::int, 'amt', (x->>'amt')::int)) from jsonb_array_elements(p_picks) x);
    return public.invest_state();
  end $$;
  
  revoke all on function public.invest_cfg(text)        from public, anon, authenticated;
  revoke all on function public.invest_compute()        from public, anon, authenticated;
  revoke all on function public.invest_state()          from public, anon;
  revoke all on function public.invest_join(int)        from public, anon;
  revoke all on function public.invest_pitch_done()     from public, anon;
  revoke all on function public.invest_bet(jsonb)       from public, anon;
  grant execute on function public.invest_state()       to authenticated;
  grant execute on function public.invest_join(int)     to authenticated;
  grant execute on function public.invest_pitch_done()  to authenticated;
  grant execute on function public.invest_bet(jsonb)    to authenticated;
