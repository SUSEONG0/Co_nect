-- =====================================================================
-- 링크를 최대 3개 → 2개로 줄이기  (16-links.sql 을 이미 실행한 서버용)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
-- 이미 3개를 저장한 사람이 있어도 지우지 않아요. (새로 저장할 때부터 2개 제한이 적용돼요)
-- =====================================================================

alter table profiles drop constraint if exists profiles_links_fmt;
alter table profiles add constraint profiles_links_fmt
  check (links is null or (jsonb_typeof(links) = 'array' and jsonb_array_length(links) <= 2)) not valid;
