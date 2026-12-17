-- =====================================================================
-- 참여 코드를 서버에서 확인하기 + 틀리면 일정 시간 막기 + 코드를 맞춘 사람만 로테이션 참여
-- 04, 05, 21번 SQL 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 왜 필요한가
--   지금까지는 참여 코드가 앱 안(자바스크립트)에 들어 있어서, 앱을 열어 보면 누구나 코드를 알 수 있었고
--   봇이 서버 함수를 코드 없이 바로 부를 수도 있었어요.
--
-- 만들어지는 것
--   event_access        표 : 코드를 맞춘 사람 기록 (앱이 직접 읽고 쓸 수 없어요)
--   event_code_fails    표 : 틀린 시도 기록
--   event_code_check(행사 이름, 코드)  : 서버가 코드를 확인해요.
--        - 한 사람이 10분 안에 20번 틀리면, 그 10분이 지나기 전까지는 맞는 코드를 넣어도 막아요.
--        - 틀릴 때마다 0.4초씩 늦게 답해서 빠르게 찍어 보는 것을 어렵게 해요.
--        - 맞으면 틀린 기록을 지우고 '코드를 맞춘 사람'으로 기록해요.
--   트리거 : 로테이션에서 사람을 고르려면(encounters 에 기록하려면) 코드를 맞춘 사람이어야 해요.
--            코드 없이 서버 함수를 직접 불러도 막혀요('no_access').
--
-- ★ 실행 후 꼭 해야 할 일: 새 참여 코드를 정해서 아래처럼 한 번 넣어 주세요. (이 파일에는 넣지 않았어요)
--   (앱 코드에 있던 9999, 4321은 이미 공개된 값이라 새 값으로 바꾸는 것을 권해요)
--     insert into public.private_config (key, value) values
--       ('event_code',      '새로정한4자리숫자'),     -- 본 참여 코드
--       ('event_code_test', '시험용4자리숫자')        -- 테스트 코드 (쓰지 않으려면 이 줄을 빼세요)
--     on conflict (key) do update set value = excluded.value;
-- =====================================================================

create table if not exists event_access (
  user_id    uuid primary key references profiles(id) on delete cascade,
  mode       text not null default 'real' check (mode in ('real', 'test')),
  granted_at timestamptz not null default now()
);
create table if not exists event_code_fails (
  id      bigint generated always as identity primary key,
  user_id uuid not null references profiles(id) on delete cascade,
  at      timestamptz not null default now()
);
create index if not exists event_code_fails_idx on event_code_fails (user_id, at);
alter table event_access      enable row level security;
alter table event_code_fails  enable row level security;
revoke all on event_access, event_code_fails from anon, authenticated;

create or replace function public.event_code_check(p_event text, p_code text)
returns json
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  code text := regexp_replace(coalesce(p_code, ''), '\D', '', 'g');
  real_c text; test_c text; fails int; oldest timestamptz; mode text;
  max_fails constant int := 20;      -- 10분 안에 이만큼 틀리면 잠가요
begin
  if me is null then raise exception 'not signed in'; end if;
  select value into real_c from private_config where key = 'event_code';
  select value into test_c from private_config where key = 'event_code_test';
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

-- 로테이션 사람 고르기는 코드를 맞춘 사람만
create or replace function public.encounters_require_access()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from event_access where user_id = new.user_id) then
    raise exception 'no_access';
  end if;
  return new;
end $$;

drop trigger if exists encounters_require_access_trg on encounters;
create trigger encounters_require_access_trg before insert on encounters
  for each row execute function public.encounters_require_access();

revoke all on function public.event_code_check(text, text)  from public, anon;
revoke all on function public.encounters_require_access()   from public, anon, authenticated;
grant execute on function public.event_code_check(text, text) to authenticated;
