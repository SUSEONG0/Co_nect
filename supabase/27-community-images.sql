-- =====================================================================
-- 커뮤니티: 글에 사진 올리기 (PNG, JPG만, 한 글에 최대 3장, 한 장 5MB 이하)
-- 22, 25번 SQL 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 만들어지는 것
--   저장 공간(버킷) 'community' : 공개 읽기, PNG/JPG만, 5MB 이하
--   posts.images 칸             : 사진 파일 이름 목록 (최대 3개)
--   community_post 새 버전        : 사진 이름을 함께 받아요. 내가 올린 사진만 붙일 수 있어요.
--   community_feed 새 버전        : images 도 돌려줘요.
--
-- 보호 장치
--   - 사진 파일 이름은 임의의 번호(uuid).png/.jpg 라서 '누가 올렸는지'가 주소에 드러나지 않아요. (익명 글도 안전)
--   - 올리는 것은 로그인한 사람만, 지우는 것은 올린 본인만 할 수 있어요.
--   - 서버가 PNG/JPG 이외의 형식과 5MB 초과를 거절해요. (앱도 올리기 전에 한 번 더 확인하고 다시 저장해요)
--   - 사진 주소를 아는 사람은 누구나 볼 수 있어요(공개 읽기). 주소는 추측할 수 없는 임의 번호예요.
-- =====================================================================

-- 1) 저장 공간
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('community', 'community', true, 5242880, array['image/png', 'image/jpeg'])
on conflict (id) do update
  set public = true, file_size_limit = 5242880, allowed_mime_types = array['image/png', 'image/jpeg'];

drop policy if exists community_img_insert on storage.objects;
create policy community_img_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'community' and name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|jpg)$');

-- 지우려면 먼저 '내 파일을 찾을 수' 있어야 해서, 내가 올린 파일만 볼 수 있는 규칙이 필요해요. (공개 주소로 보는 것과는 별개예요)
drop policy if exists community_img_select on storage.objects;
create policy community_img_select on storage.objects for select to authenticated
  using (bucket_id = 'community' and owner_id = (select auth.uid())::text);

drop policy if exists community_img_delete on storage.objects;
create policy community_img_delete on storage.objects for delete to authenticated
  using (bucket_id = 'community' and owner_id = (select auth.uid())::text);

-- 2) 글에 사진 칸 (최대 3개). 사진만 있는 글도 올릴 수 있게 글자 수 하한을 0으로 바꿔요.
alter table posts add column if not exists images text[] not null default '{}';
alter table posts drop constraint if exists posts_images_max3;
alter table posts add constraint posts_images_max3 check (cardinality(images) <= 3);
alter table posts drop constraint if exists posts_body_check;
alter table posts drop constraint if exists posts_body_len;
alter table posts add constraint posts_body_len check (char_length(body) between 0 and 500);

-- 피드 (최신순, p_before 보다 오래된 글 p_limit 개)
create or replace function public.community_feed(p_before bigint default null, p_limit int default 20)
returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); res json;
begin
  if me is null then raise exception 'not signed in'; end if;
  select coalesce(json_agg(x order by x.id desc), '[]'::json) into res from (
    select p.id, p.body, p.anonymous, p.created_at, p.edited_at, p.images,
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

-- 글 올리기 (사진 이름 최대 3개). 예전 2개짜리 함수는 지우고 새 함수로 바꿔요.
drop function if exists public.community_post(text, boolean);
create or replace function public.community_post(p_body text, p_anonymous boolean default false, p_images text[] default '{}')
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); b text := btrim(coalesce(p_body, '')); pid bigint; ts timestamptz;
        imgs text[] := coalesce(p_images, '{}'); n int; ok int;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not exists (select 1 from profiles where id = me and name is not null) then raise exception 'no profile'; end if;
  n := cardinality(imgs);
  if char_length(b) > 500 or (char_length(b) < 1 and n < 1) then raise exception 'invalid body'; end if;
  if n > 3 then raise exception 'too many images'; end if;
  if n > 0 then
    if exists (select 1 from unnest(imgs) i where i !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(png|jpg)$') then raise exception 'bad image'; end if;
    select count(distinct i) into ok from unnest(imgs) i
     where exists (select 1 from storage.objects o where o.bucket_id = 'community' and o.name = i and o.owner_id = me::text);
    if ok <> n then raise exception 'bad image'; end if;
  end if;
  if exists (select 1 from posts where author_id = me and created_at > now() - interval '10 seconds') then raise exception 'too fast'; end if;
  if (select count(*) from posts where author_id = me and created_at > now() - interval '1 day') >= 30 then raise exception 'daily limit'; end if;
  insert into posts (author_id, body, anonymous, images) values (me, b, coalesce(p_anonymous, false), imgs)
  returning id, created_at into pid, ts;
  return json_build_object('id', pid, 'at', ts);
end $$;

revoke all on function public.community_post(text, boolean, text[]) from public, anon;
grant execute on function public.community_post(text, boolean, text[]) to authenticated;
