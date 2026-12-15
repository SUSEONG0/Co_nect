-- =====================================================================
-- 커뮤니티: 쓴 지 5분 안에 내 글 고치기 + 신고가 쌓여도 자동 숨김하지 않기  (22-community.sql 을 이미 실행한 서버용)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
-- 바뀌는 것
--   posts 에 edited_at 칸 추가 (고친 글 표시용)
--   community_feed 가 edited_at 도 돌려주고, '신고 3건이면 모두에게서 숨김' 조건은 없어요(신고한 사람 화면에서만 숨김)
--   community_edit(글 id, 새 내용) 함수: 내 글만, 쓴 지 5분 안에만, 1~500자
-- =====================================================================

alter table posts add column if not exists edited_at timestamptz;

-- 피드 (최신순, p_before 보다 오래된 글 p_limit 개)
create or replace function public.community_feed(p_before bigint default null, p_limit int default 20)
returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); res json;
begin
  if me is null then raise exception 'not signed in'; end if;
  select coalesce(json_agg(x order by x.id desc), '[]'::json) into res from (
    select p.id, p.body, p.anonymous, p.created_at, p.edited_at,
           (p.author_id = me) as mine,
           case when p.anonymous and p.author_id <> me then null else p.author_id end as author_id,
           case when p.anonymous and p.author_id <> me then null else pr.name end as name,
           case when p.anonymous and p.author_id <> me then null else pr.cohort end as cohort,
           case when p.anonymous and p.author_id <> me then null else pr.color end as color,
           (select count(*) from post_likes l where l.post_id = p.id) as likes,
           exists (select 1 from post_likes l where l.post_id = p.id and l.user_id = me) as liked,
           (select count(*) from post_comments c where c.post_id = p.id) as comments
      from posts p join profiles pr on pr.id = p.author_id
     where (p_before is null or p.id < p_before)
       and not exists (select 1 from post_reports r where r.post_id = p.id and r.user_id = me)
     order by p.id desc
     limit greatest(1, least(coalesce(p_limit, 20), 50))
  ) x;
  return res;
end $$;

-- 내 글 고치기 (쓴 지 5분 안에만)
create or replace function public.community_edit(p_id bigint, p_body text)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); b text := btrim(coalesce(p_body, '')); ts timestamptz;
begin
  if me is null then raise exception 'not signed in'; end if;
  if char_length(b) < 1 or char_length(b) > 500 then raise exception 'invalid body'; end if;
  if not exists (select 1 from posts where id = p_id and author_id = me) then raise exception 'not found'; end if;
  if not exists (select 1 from posts where id = p_id and author_id = me and created_at > now() - interval '5 minutes') then raise exception 'edit window closed'; end if;
  update posts set body = b, edited_at = now() where id = p_id and author_id = me returning edited_at into ts;
  return json_build_object('id', p_id, 'edited_at', ts);
end $$;

revoke all on function public.community_edit(bigint, text) from public, anon;
grant execute on function public.community_edit(bigint, text) to authenticated;
