-- =====================================================================
-- 커뮤니티 사진: 내가 올린 사진을 내가 지울 수 있게 고치기  (27-community-images.sql 을 이미 실행한 서버용)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
-- 원인: 저장 공간에서 파일을 지우려면 먼저 그 파일을 '찾을 수' 있어야 하는데, 찾는 규칙이 없어서 지워지지 않았어요.
-- 바뀌는 것: 로그인한 사람이 '자기가 올린' 파일만 찾을 수 있는 규칙을 추가해요. (남의 파일은 못 봐요)
--           사진을 보는 것은 공개 주소로 하므로 이 규칙과 상관없어요.
-- =====================================================================

drop policy if exists community_img_select on storage.objects;
create policy community_img_select on storage.objects for select to authenticated
  using (bucket_id = 'community' and owner_id = (select auth.uid())::text);
