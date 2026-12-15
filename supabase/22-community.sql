-- =====================================================================
-- 커뮤니티 (스레드처럼 글 올리기 + 공감 + 댓글 + 내 글 삭제 + 신고)
-- 15-chat.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 만들어지는 것
--   posts / post_likes / post_comments / post_reports 표 (앱이 직접 읽고 쓸 수 없어요)
--   함수 community_feed, community_post, community_delete, community_like,
--        community_comments, community_comment, community_comment_delete, community_report
--
-- 규칙
--   - 글 1~500자, 댓글 1~300자. 한 사람이 10초에 한 번, 하루 30개까지 글을 올릴 수 있어요.
--   - 글마다 '익명으로 올리기'를 고를 수 있어요. 익명이면 다른 사람에게는 작성자 id, 이름이 내려가지 않아요.
--     (운영자는 아래 '운영자용' 쿼리로 작성자를 알 수 있어요.)
--   - 내 글은 쓴 지 5분 안에만 고칠 수 있어요. (고친 글에는 '수정됨'이 붙어요)
--   - 댓글에도 공감(하트)을 누를 수 있어요.
--   - 내 글, 내 댓글만 지울 수 있어요. 글을 지우면 공감, 댓글도 함께 지워져요.
--   - 신고한 글은 신고한 사람의 화면에서만 바로 숨겨져요. 신고가 쌓인 글은 운영자가 확인하고 지워요. (자동으로 모두에게 숨기지는 않아요)
--
-- 운영자용 (SQL Editor에서 직접 실행)
--   신고된 글 보기:   select p.id, p.body, p.anonymous, p.author_id, count(r.*) as reports
--                       from posts p join post_reports r on r.post_id = p.id group by p.id order by reports desc;
--   글 지우기:        delete from posts where id = 123;
--   익명 글 작성자:    select p.id, pr.name from posts p join profiles pr on pr.id = p.author_id where p.id = 123;
-- =====================================================================

create table if not exists posts (
  id         bigint generated always as identity primary key,
  author_id  uuid not null references profiles(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 500),
  anonymous  boolean not null default false,
  created_at timestamptz not null default now(),
  edited_at  timestamptz                       -- 작성 후 5분 안에 고친 글이면 시각이 들어가요
);
create index if not exists posts_created_idx on posts (id desc);
create index if not exists posts_author_idx  on posts (author_id, created_at desc);

create table if not exists post_likes (
  post_id    bigint not null references posts(id) on delete cascade,
  user_id    uuid   not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);

create table if not exists post_comments (
  id         bigint generated always as identity primary key,
  post_id    bigint not null references posts(id) on delete cascade,
  author_id  uuid   not null references profiles(id) on delete cascade,
  body       text   not null check (char_length(body) between 1 and 300),
  created_at timestamptz not null default now()
);
create index if not exists post_comments_idx on post_comments (post_id, id);

create table if not exists comment_likes (
  comment_id bigint not null references post_comments(id) on delete cascade,
  user_id    uuid   not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (comment_id, user_id)
);

create table if not exists post_reports (
  post_id    bigint not null references posts(id) on delete cascade,
  user_id    uuid   not null references profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (post_id, user_id)
);

alter table posts          enable row level security;
alter table post_likes     enable row level security;
alter table post_comments  enable row level security;
alter table post_reports   enable row level security;
alter table comment_likes  enable row level security;
revoke all on posts, post_likes, post_comments, post_reports, comment_likes from anon, authenticated;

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

-- 글 올리기
create or replace function public.community_post(p_body text, p_anonymous boolean default false)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); b text := btrim(coalesce(p_body, '')); pid bigint; ts timestamptz;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no profile'; end if;
  if char_length(b) < 1 or char_length(b) > 500 then raise exception 'invalid body'; end if;
  if exists (select 1 from posts where author_id = me and created_at > now() - interval '10 seconds') then raise exception 'too fast'; end if;
  if (select count(*) from posts where author_id = me and created_at > now() - interval '1 day') >= 30 then raise exception 'daily limit'; end if;
  insert into posts (author_id, body, anonymous) values (me, b, coalesce(p_anonymous, false))
  returning id, created_at into pid, ts;
  return json_build_object('id', pid, 'at', ts);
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

-- 내 글 지우기
create or replace function public.community_delete(p_id bigint)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  delete from posts where id = p_id and author_id = auth.uid();
end $$;

-- 공감 켜기/끄기
create or replace function public.community_like(p_id bigint)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); was boolean; n bigint;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from posts where id = p_id) then raise exception 'not found'; end if;
  delete from post_likes where post_id = p_id and user_id = me returning true into was;
  if was is null then insert into post_likes (post_id, user_id) values (p_id, me); end if;
  select count(*) into n from post_likes where post_id = p_id;
  return json_build_object('liked', was is null, 'likes', n);
end $$;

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

-- 댓글 달기
create or replace function public.community_comment(p_post bigint, p_body text)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); b text := btrim(coalesce(p_body, '')); cid bigint;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no profile'; end if;
  if not exists (select 1 from posts where id = p_post) then raise exception 'not found'; end if;
  if char_length(b) < 1 or char_length(b) > 300 then raise exception 'invalid body'; end if;
  if exists (select 1 from post_comments where author_id = me and created_at > now() - interval '3 seconds') then raise exception 'too fast'; end if;
  insert into post_comments (post_id, author_id, body) values (p_post, me, b) returning id into cid;
  return json_build_object('id', cid);
end $$;

-- 내 댓글 지우기
create or replace function public.community_comment_delete(p_id bigint)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  delete from post_comments where id = p_id and author_id = auth.uid();
end $$;

-- 신고
create or replace function public.community_report(p_id bigint)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from posts where id = p_id) then return; end if;
  insert into post_reports (post_id, user_id) values (p_id, auth.uid()) on conflict do nothing;
end $$;

-- (공감한 사람 목록)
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


revoke all on function public.community_feed(bigint, int)            from public, anon;
revoke all on function public.community_post(text, boolean)          from public, anon;
revoke all on function public.community_edit(bigint, text)           from public, anon;
revoke all on function public.community_delete(bigint)               from public, anon;
revoke all on function public.community_like(bigint)                 from public, anon;
revoke all on function public.community_comments(bigint)             from public, anon;
revoke all on function public.community_comment(bigint, text)        from public, anon;
revoke all on function public.community_comment_like(bigint)         from public, anon;
revoke all on function public.community_comment_delete(bigint)       from public, anon;
revoke all on function public.community_report(bigint)               from public, anon;
revoke all on function public.community_likers(bigint)               from public, anon;
revoke all on function public.community_comment_likers(bigint)       from public, anon;
grant execute on function public.community_feed(bigint, int)         to authenticated;
grant execute on function public.community_post(text, boolean)       to authenticated;
grant execute on function public.community_edit(bigint, text)         to authenticated;
grant execute on function public.community_delete(bigint)            to authenticated;
grant execute on function public.community_like(bigint)              to authenticated;
grant execute on function public.community_comments(bigint)          to authenticated;
grant execute on function public.community_comment(bigint, text)     to authenticated;
grant execute on function public.community_comment_like(bigint)      to authenticated;
grant execute on function public.community_comment_delete(bigint)    to authenticated;
grant execute on function public.community_report(bigint)            to authenticated;
grant execute on function public.community_likers(bigint)            to authenticated;
grant execute on function public.community_comment_likers(bigint)    to authenticated;
