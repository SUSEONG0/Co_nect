-- =====================================================================
-- 프로필 편집의 "이메일"과 "링크"(인스타그램, 링크드인, 홈페이지 등 자유 링크, 최대 3개)
-- Supabase SQL Editor에서 이 파일 전체를 한 번에 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 만들어지는 것
--   profiles.contact_email   이메일 한 개 (비어 있으면 null)
--   profiles.links           링크 목록 (글자 배열, 최대 3개 / 비어 있으면 null)
--   내 프로필에서 위 두 칸을 저장할 수 있는 권한 (다른 사람 것은 못 바꿔요: 기존 규칙 그대로)
--
-- 참고
--   이 칸들은 '모든 사람에게 공개'로 쓸 예정이에요. (다른 사람의 프로필 팝업에 보이게 하는 것은 다음 단계)
--   링크는 앱이 http/https 주소만 받도록 걸러서 저장하고, 보여줄 때도 한 번 더 확인해요.
-- =====================================================================

alter table profiles add column if not exists contact_email text;
alter table profiles add column if not exists links jsonb;

do $$
begin
  -- 이메일: 120자 이하, 아주 기본적인 형태(@ 와 .)만 확인
  if not exists (select 1 from pg_constraint where conname = 'profiles_contact_email_fmt') then
    alter table profiles add constraint profiles_contact_email_fmt
      check (contact_email is null or (char_length(contact_email) <= 120 and contact_email ~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'));
  end if;
  -- 링크: 글자 배열, 최대 3개
  if not exists (select 1 from pg_constraint where conname = 'profiles_links_fmt') then
    alter table profiles add constraint profiles_links_fmt
      check (links is null or (jsonb_typeof(links) = 'array' and jsonb_array_length(links) <= 3));
  end if;
end $$;

-- 프로필 저장은 upsert 라서 insert / update 권한이 둘 다 필요해요.
grant insert (contact_email, links), update (contact_email, links) on profiles to authenticated;
