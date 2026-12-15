-- =====================================================================
-- 다른 사람의 프로필 팝업에 이메일과 링크 보이기
-- 13-profile-card.sql 과 16-links.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요.
-- (여러 번 실행해도 안전합니다. profile_card 함수를 새 버전으로 바꿔요)
--
-- 바뀌는 것
--   profile_card(사람 id) 가 contact_email, links 도 함께 돌려줘요.
--
-- 보호 장치
--   게스트(익명) 계정으로 보는 사람에게는 이메일과 링크를 돌려주지 않아요.
--   누구나 게스트로 들어와 모든 프로필을 차례로 열어 이메일을 긁어 갈 수 있기 때문이에요.
--   (카카오로 로그인한 사람에게만 보여요. 시연 때 게스트에게도 보이게 하려면
--    아래 'is_guest' 줄을 false 로 바꾸면 돼요.)
-- =====================================================================

create or replace function public.profile_card(p_id uuid)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  r  record;
  is_guest boolean := coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false);
begin
  if me is null then raise exception 'not signed in'; end if;

  select id, name, cohort, interests, color, bio, contact_email, links
    into r
    from profiles
   where id = p_id and name is not null;

  if not found then return null; end if;

  return json_build_object(
    'id',            r.id,
    'name',          r.name,
    'cohort',        r.cohort,
    'interests',     r.interests,
    'color',         r.color,
    'bio',           r.bio,
    'contact_email', case when is_guest then null else r.contact_email end,
    'links',         case when is_guest then null else r.links end,
    'friend',        exists (select 1 from friendships f
                             where (f.user_a = me and f.user_b = p_id) or (f.user_a = p_id and f.user_b = me))
  );
end $$;

revoke all on function public.profile_card(uuid) from public, anon;
grant execute on function public.profile_card(uuid) to authenticated;
