-- =====================================================================
-- 세컨드(예비) 참여 코드: 본 판에 문제가 생겼을 때 새 빈 판으로 옮겨 가는 비상용 코드  (35-badges.sql 실행 후)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 쓰임
--   · 세컨드 코드를 입력한 사람은 '세컨드 판'(arena = 'second')에 들어가요. 본 판·리허설 판과 완전히 분리된 새 판이고,
--     본 판 기록은 지우지 않고 그대로 남아요.
--   · 세컨드 판은 본 판과 똑같이 진행돼요(11팀 모두 투자해야 결과, '리허설' 표시 없음, 1등 팀 배지 지급).
--   · 본 판이 꼬였을 때: 현장에서 "앱의 '나가기'로 나갔다가 세컨드 코드로 다시 들어와 주세요"라고 안내하면 돼요.
--
-- ★ 실행 후 꼭 해야 할 일: 세컨드 코드를 정해서 한 번 넣어 주세요. (이 파일에는 넣지 않았어요. 본 코드·테스트 코드와 달라야 해요)
--     insert into public.private_config (key, value) values ('event_code_second', '새로정한4자리숫자')
--     on conflict (key) do update set value = excluded.value;
--
-- 운영자용 (세컨드 판 비우기)
--     delete from invest_bets where arena = 'second'; delete from invest_leaders where arena = 'second'; delete from invest_members where arena = 'second';
--     delete from invest_team_ready where arena = 'second'; delete from invest_started where arena = 'second';
-- =====================================================================

alter table event_access drop constraint if exists event_access_mode_check;
alter table event_access add constraint event_access_mode_check check (mode in ('real', 'test', 'second'));

create or replace function public.event_code_check(p_event text, p_code text)
returns json
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  code text := regexp_replace(coalesce(p_code, ''), '\D', '', 'g');
  real_c text; test_c text; second_c text; fails int; oldest timestamptz; mode text;
  max_fails constant int := 20;      -- 10분 안에 이만큼 틀리면 잠가요
begin
  if me is null then raise exception 'not signed in'; end if;
  select value into real_c from private_config where key = 'event_code';
  select value into test_c from private_config where key = 'event_code_test';
  select value into second_c from private_config where key = 'event_code_second';
  if real_c is null then raise exception 'event code not set'; end if;

  -- 오래된 틀린 기록은 정리
  delete from event_code_fails where at < now() - interval '1 day';

  -- 10분 안에 max_fails(20)번 틀렸으면, 코드를 확인하지 않고 막아요
  select count(*), min(at) into fails, oldest from event_code_fails where user_id = me and at > now() - interval '10 minutes';
  if fails >= max_fails then
    return json_build_object('ok', false, 'locked', true,
      'retry_in', greatest(1, ceil(extract(epoch from (oldest + interval '10 minutes' - now())))::int));
  end if;

  if char_length(code) = 4 and code = real_c then mode := 'real';
  elsif char_length(code) = 4 and test_c is not null and code = test_c then mode := 'test';
  elsif char_length(code) = 4 and second_c is not null and code = second_c then mode := 'second';
  end if;

  if mode is null then
    insert into event_code_fails (user_id) values (me);
    perform pg_sleep(0.4);
    return json_build_object('ok', false, 'locked', false, 'remaining', greatest(0, max_fails - (fails + 1)));
  end if;

  delete from event_code_fails where user_id = me;
  insert into event_access (user_id, mode) values (me, mode)
  on conflict (user_id) do update set mode = excluded.mode, granted_at = now();
  return json_build_object('ok', true, 'mode', mode);
end $$;

-- 배지: 본 판과 세컨드 판 모두 1등 팀에게 지급
create or replace function public.invest_award_badges()
returns int
language plpgsql security definer set search_path = public as $$
declare ar text; j jsonb; n int := 0; k int; any_open boolean := false;
begin
  foreach ar in array array['real', 'second'] loop
    j := invest_compute(ar);
    if j is null then continue; end if;
    any_open := true;
    insert into user_badges (user_id, badge)
    select m.user_id, 'invest1'
      from invest_members m
     where m.arena = ar and (j->'rank'->>(m.team - 1))::int = 1
    on conflict do nothing;
    get diagnostics k = row_count;
    n := n + k;
  end loop;
  if not any_open then raise exception 'result_not_open'; end if;
  return n;
end $$;

create or replace function public.invest_claim_badge()
returns boolean
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); ar text; j jsonb; t int;
begin
  if me is null then raise exception 'not signed in'; end if;
  ar := invest_arena(me);
  if ar = 'test' then return false; end if;
  j := invest_compute(ar);
  if j is null then return false; end if;
  select team into t from invest_members where user_id = me and arena = ar;
  if t is null or (j->'rank'->>(t - 1))::int <> 1 then return false; end if;
  insert into user_badges (user_id, badge) values (me, 'invest1') on conflict do nothing;
  return true;
end $$;

revoke all on function public.invest_award_badges() from public, anon, authenticated;
revoke all on function public.invest_claim_badge()  from public, anon;
grant execute on function public.invest_claim_badge() to authenticated;
revoke all on function public.event_code_check(text, text) from public, anon;
grant execute on function public.event_code_check(text, text) to authenticated;
