-- =====================================================================
-- 테스트 참여 코드(4321)로 들어올 때 로테이션을 처음부터 다시 해 볼 수 있게 내 기록 지우기
-- 05-rating.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 만들어지는 것
--   함수 rotation_reset()   '내' 로테이션 기록(만난 사람, 별점, 마침 표시)만 지우고 새 상태를 돌려줘요.
--                           다른 사람의 기록은 건드리지 않아요.
--
-- 앱은 테스트 코드(4321)를 넣었을 때만 이 함수를 불러요. 본 참여 코드(9999)로는 지워지지 않아요.
-- (주의: 코드는 앱 안에 있어서, 앱을 열어 본 사람은 누구나 4321을 알 수 있어요.
--  그 사람이 지울 수 있는 건 '자기' 기록뿐이에요.)
-- =====================================================================

create or replace function public.rotation_reset()
returns json
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_logged_in'; end if;
  delete from encounters      where user_id = auth.uid();
  delete from rotation_status where user_id = auth.uid();
  return public.rotation_state();
end $$;

revoke all on function public.rotation_reset() from public, anon;
grant execute on function public.rotation_reset() to authenticated;
