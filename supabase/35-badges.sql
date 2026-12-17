-- =====================================================================
-- 배지: 모의 투자(본 코드) 최종 1등 팀 팀원에게 "모의 투자 1위" 배지  (33-invest-arenas.sql 실행 후)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 자동: 1등 팀 팀원이 최종 순위 화면에서 '홈으로'를 누르면 서버가 확인하고 배지를 줘요(앱이 invest_claim_badge 호출).
-- 수동(보충용): 아직 '홈으로'를 누르지 않은 1등 팀원까지 한꺼번에 주려면 행사 후 운영자가 아래를 실행해요.
--     select public.invest_award_badges();      -- 새로 배지를 받은 사람 수를 돌려줘요
-- · 실제 판(본 코드)만 대상이에요. 리허설 판은 배지를 주지 않아요.
-- · 1등이 여러 팀이면(공동 1위) 그 팀들의 팀원 모두가 받아요.
-- · 결과가 아직 열리지 않았으면(모든 팀이 투자 전) 'result_not_open' 오류가 나요.
-- · 여러 번 실행해도 같은 사람이 두 번 받지 않아요.
-- 배지를 거두려면: delete from user_badges where badge = 'invest1';
-- =====================================================================

create table if not exists user_badges (
  user_id    uuid not null references profiles(id) on delete cascade,
  badge      text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, badge)
);
alter table user_badges enable row level security;
revoke all on user_badges from anon, authenticated;

-- 앱이 이름 옆에 배지를 달 때 쓰는 목록: { "invest1": [사용자 id, ...] }
create or replace function public.badge_holders()
returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  return (select coalesce(json_object_agg(badge, ids), '{}'::json)
            from (select badge, json_agg(user_id) as ids from user_badges group by badge) x);
end $$;

-- 운영자 전용(앱에서는 호출할 수 없어요): 본 코드 판의 1등 팀 팀원에게 배지 주기
create or replace function public.invest_award_badges()
returns int
language plpgsql security definer set search_path = public as $$
declare j jsonb := invest_compute('real'); n int;
begin
  if j is null then raise exception 'result_not_open'; end if;
  insert into user_badges (user_id, badge)
  select m.user_id, 'invest1'
    from invest_members m
   where m.arena = 'real' and (j->'rank'->>(m.team - 1))::int = 1
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

-- 자동 지급: 최종 순위를 본 1등 팀 팀원이 '홈으로'를 누를 때 앱이 호출해요. 서버가 직접 확인해서(실제 판 · 결과 열림 · 내 팀이 1위) 맞을 때만 배지를 줘요.
-- 돌려주는 값: true = 이 계정이 1위 배지를 가지고 있음(이번에 받았거나 이미 받았음), false = 해당 없음
create or replace function public.invest_claim_badge()
returns boolean
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); j jsonb; t int;
begin
  if me is null then raise exception 'not signed in'; end if;
  if invest_arena(me) <> 'real' then return false; end if;
  j := invest_compute('real');
  if j is null then return false; end if;
  select team into t from invest_members where user_id = me and arena = 'real';
  if t is null or (j->'rank'->>(t - 1))::int <> 1 then return false; end if;
  insert into user_badges (user_id, badge) values (me, 'invest1') on conflict do nothing;
  return true;
end $$;

revoke all on function public.badge_holders()        from public, anon;
revoke all on function public.invest_award_badges()  from public, anon, authenticated;
revoke all on function public.invest_claim_badge()   from public, anon;
grant execute on function public.badge_holders()     to authenticated;
grant execute on function public.invest_claim_badge() to authenticated;
