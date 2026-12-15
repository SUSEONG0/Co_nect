-- =====================================================================
-- 커뮤니티: 내 글에 공감이 달리면 알림 받기
-- 22-community.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
--
-- 만들어지는 것
--   post_notifs 표                 : 알림 대기열 (앱이 직접 읽고 쓸 수 없어요)
--   트리거 (post_likes 에 공감이 생기면) : 글쓴이에게 알림 한 건을 남겨요. 내 글에 내가 누른 공감은 알리지 않아요.
--                                    같은 사람이 취소했다 다시 눌러도 알림은 한 번만 가요.
--   함수 community_notif_inbox()    : 아직 못 받은 알림을 가져가고 '받음'으로 표시해요. (앱이 주기적으로 불러요)
--
-- 알림에는 '누가', '어느 글'(앞부분 글자)만 들어가요. 익명 글도 글쓴이 본인에게는 알림이 가요.
-- =====================================================================

create table if not exists post_notifs (
  id         bigint generated always as identity primary key,
  user_id    uuid   not null references profiles(id) on delete cascade,   -- 알림 받는 사람(글쓴이)
  post_id    bigint not null references posts(id) on delete cascade,
  actor_id   uuid   not null references profiles(id) on delete cascade,   -- 공감한 사람
  kind       text   not null default 'like' check (kind in ('like')),
  created_at timestamptz not null default now(),
  delivered  boolean not null default false,
  unique (post_id, actor_id, kind)
);
create index if not exists post_notifs_inbox_idx on post_notifs (user_id, delivered, id);
alter table post_notifs enable row level security;
revoke all on post_notifs from anon, authenticated;

create or replace function public.community_notify_like()
returns trigger
language plpgsql security definer set search_path = public as $$
declare owner uuid;
begin
  select author_id into owner from posts where id = new.post_id;
  if owner is null or owner = new.user_id then return new; end if;
  insert into post_notifs (user_id, post_id, actor_id, kind) values (owner, new.post_id, new.user_id, 'like')
  on conflict (post_id, actor_id, kind) do nothing;
  return new;
end $$;

drop trigger if exists community_notify_like_trg on post_likes;
create trigger community_notify_like_trg after insert on post_likes
  for each row execute function public.community_notify_like();

-- 앱이 불러가는 함수: 못 받은 알림을 돌려주고 '받음'으로 바꿔요 (한 번에 최대 50건)
create or replace function public.community_notif_inbox()
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); res json;
begin
  if me is null then raise exception 'not signed in'; end if;
  with picked as (
    select id from post_notifs where user_id = me and not delivered order by id limit 50 for update skip locked
  ), done as (
    update post_notifs n set delivered = true from picked where n.id = picked.id
    returning n.id, n.post_id, n.actor_id, n.kind, n.created_at
  )
  select coalesce(json_agg(json_build_object(
           'id', d.id, 'kind', d.kind, 'post_id', d.post_id,
           'name', coalesce(nullif(btrim(a.name), ''), '누군가'),
           'snippet', left(regexp_replace(coalesce(p.body, ''), '\s+', ' ', 'g'), 20),
           'at', d.created_at) order by d.id), '[]'::json)
    into res
    from done d
    left join profiles a on a.id = d.actor_id
    left join posts p on p.id = d.post_id;
  return res;
end $$;

revoke all on function public.community_notify_like()  from public, anon, authenticated;
revoke all on function public.community_notif_inbox()  from public, anon;
grant execute on function public.community_notif_inbox() to authenticated;
