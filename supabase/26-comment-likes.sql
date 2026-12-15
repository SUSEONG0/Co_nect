-- =====================================================================
-- 커뮤니티: 댓글에도 공감(하트) 누르기  (22-community.sql 을 이미 실행한 서버용)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
-- 만들어지는 것
--   comment_likes 표 (앱이 직접 읽고 쓸 수 없어요)
--   community_comment_like(댓글 id) 함수: 켜기/끄기
--   community_comments 가 각 댓글의 likes(공감 수), liked(내가 눌렀는지)도 돌려줘요
-- =====================================================================

create table if not exists comment_likes (
  comment_id bigint not null references post_comments(id) on delete cascade,
  user_id    uuid   not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (comment_id, user_id)
);

alter table comment_likes enable row level security;
revoke all on comment_likes from anon, authenticated;

-- 댓글 목록 (오래된 순). 익명 글의 글쓴이가 단 댓글은 '글쓴이'로 표시돼요.
create or replace function public.community_comments(p_post bigint)
returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); res json; pa uuid; panon boolean;
begin
  if me is null then raise exception 'not signed in'; end if;
  select author_id, anonymous into pa, panon from posts where id = p_post;
  if pa is null then return '[]'::json; end if;
  select coalesce(json_agg(x order by x.id), '[]'::json) into res from (
    select c.id, c.body, c.created_at, (c.author_id = me) as mine,
           (select count(*) from comment_likes l where l.comment_id = c.id) as likes,
           exists (select 1 from comment_likes l where l.comment_id = c.id and l.user_id = me) as liked,
           (c.author_id = pa) as is_author,
           case when panon and c.author_id = pa and pa <> me then null else c.author_id end as author_id,
           case when panon and c.author_id = pa and pa <> me then null else pr.name end as name,
           case when panon and c.author_id = pa and pa <> me then null else pr.cohort end as cohort,
           case when panon and c.author_id = pa and pa <> me then null else pr.color end as color
      from post_comments c join profiles pr on pr.id = c.author_id
     where c.post_id = p_post
     order by c.id
     limit 200
  ) x;
  return res;
end $$;

-- 댓글 공감 켜기/끄기
create or replace function public.community_comment_like(p_id bigint)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); was boolean; n bigint;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from post_comments where id = p_id) then raise exception 'not found'; end if;
  delete from comment_likes where comment_id = p_id and user_id = me returning true into was;
  if was is null then insert into comment_likes (comment_id, user_id) values (p_id, me); end if;
  select count(*) into n from comment_likes where comment_id = p_id;
  return json_build_object('liked', was is null, 'likes', n);
end $$;

revoke all on function public.community_comment_like(bigint) from public, anon;
grant execute on function public.community_comment_like(bigint) to authenticated;
