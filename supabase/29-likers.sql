-- =====================================================================
-- 커뮤니티: 공감한 사람 보기 (글, 댓글)  (22, 26번 SQL 실행 후 이 파일 전체를 실행하세요. 여러 번 실행해도 안전합니다)
-- 만들어지는 것: community_likers(글 id), community_comment_likers(댓글 id)
--   로그인한 사람이 누가 공감했는지 볼 수 있어요. (이름, 기수, 캐릭터 색만 내려가요)
--   공감은 익명이 아니에요. 공감한 사람의 이름이 다른 사람에게 보여요.
-- =====================================================================

-- 공감한 사람 목록 (최근에 누른 순, 최대 100명)
create or replace function public.community_likers(p_post bigint)
returns json
language plpgsql stable security definer set search_path = public as $$
declare res json;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select coalesce(json_agg(x order by x.at desc), '[]'::json) into res from (
    select pr.id, pr.name, pr.cohort, pr.color, l.created_at as at
      from post_likes l join profiles pr on pr.id = l.user_id
     where l.post_id = p_post
     order by l.created_at desc
     limit 100
  ) x;
  return res;
end $$;

-- 댓글에 공감한 사람 목록
create or replace function public.community_comment_likers(p_comment bigint)
returns json
language plpgsql stable security definer set search_path = public as $$
declare res json;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select coalesce(json_agg(x order by x.at desc), '[]'::json) into res from (
    select pr.id, pr.name, pr.cohort, pr.color, l.created_at as at
      from comment_likes l join profiles pr on pr.id = l.user_id
     where l.comment_id = p_comment
     order by l.created_at desc
     limit 100
  ) x;
  return res;
end $$;

revoke all on function public.community_likers(bigint)         from public, anon;
revoke all on function public.community_comment_likers(bigint) from public, anon;
grant execute on function public.community_likers(bigint)         to authenticated;
grant execute on function public.community_comment_likers(bigint) to authenticated;
