-- =====================================================================
-- 채팅 (1:1, 친구끼리만)
-- 02-connections.sql(친구 표) 실행 후, Supabase SQL Editor에서 이 파일 전체를 한 번에 실행하세요.
-- (여러 번 실행해도 안전합니다)
--
-- 만들어지는 것
--   표   conversations         대화방 (두 사람 사이에 하나만)
--   표   messages              메시지 (500자까지)
--   표   message_reactions     이모지 공감 (한 사람이 한 메시지에 하나)
--   표   conversation_reads    마지막으로 읽은 메시지 (안 읽은 개수 계산용)
--   함수 chat_start            친구와의 대화방 열기(없으면 만들기)
--   함수 chat_send             메시지 보내기
--   함수 chat_list             채팅 목록 (마지막 메시지, 안 읽은 수)
--   함수 chat_messages         방의 메시지 불러오기 (위로 스크롤하면 이전 것을 더)
--   함수 chat_mark_read        읽음 처리
--   함수 chat_react            공감 켜기 / 바꾸기 / 취소
--   함수 chat_unread_total     전체 안 읽은 수 (하단 탭의 빨간 점용)
--
-- 규칙
--   - 서로 친구인 사이에만 대화방을 열고 메시지를 보낼 수 있어요.
--   - 보내기와 공감은 함수로만 해요. 앱이 표를 직접 쓰지 못해요.
--   - 실시간으로 받으려고 '내가 참가한 방의 메시지/공감만 읽기' 규칙만 열어 둬요.
--   - 도배를 막으려고 같은 사람은 1초에 한 번만 보낼 수 있어요.
-- =====================================================================

-- ---------- 표 ----------
create table if not exists conversations (
  id              uuid primary key default gen_random_uuid(),
  user_a          uuid not null references profiles(id) on delete cascade,
  user_b          uuid not null references profiles(id) on delete cascade,
  created_at      timestamptz not null default now(),
  last_message_at timestamptz not null default now(),
  unique (user_a, user_b),
  check (user_a < user_b)                -- 항상 작은 id 가 앞 -> 두 사람 사이에 방이 하나만 생겨요
);

create table if not exists messages (
  id              bigint generated always as identity primary key,
  conversation_id uuid   not null references conversations(id) on delete cascade,
  sender_id       uuid   not null references profiles(id) on delete cascade,
  body            text   not null check (char_length(body) between 1 and 500),
  created_at      timestamptz not null default now()
);
create index if not exists messages_conv_idx on messages (conversation_id, id desc);

create table if not exists message_reactions (
  message_id bigint not null references messages(id) on delete cascade,
  user_id    uuid   not null references profiles(id) on delete cascade,
  emoji      text   not null check (emoji in ('❤️','😂','👍','😮','😢','🙏')),
  created_at timestamptz not null default now(),
  primary key (message_id, user_id)
);
alter table message_reactions replica identity full;   -- 실시간으로 공감 취소도 받으려면 필요해요

create table if not exists conversation_reads (
  conversation_id uuid   not null references conversations(id) on delete cascade,
  user_id         uuid   not null references profiles(id) on delete cascade,
  last_read_id    bigint not null default 0,
  primary key (conversation_id, user_id)
);

-- ---------- 도우미 ----------
create or replace function public.are_friends(a uuid, b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from friendships f where f.user_a = least(a, b) and f.user_b = greatest(a, b))
$$;

create or replace function public.chat_member(p_conv uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from conversations c where c.id = p_conv and auth.uid() in (c.user_a, c.user_b))
$$;

create or replace function public.chat_member_of_message(p_msg bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from messages m join conversations c on c.id = m.conversation_id
                 where m.id = p_msg and auth.uid() in (c.user_a, c.user_b))
$$;

-- ---------- 권한 / 읽기 규칙 ----------
alter table conversations       enable row level security;
alter table messages            enable row level security;
alter table message_reactions   enable row level security;
alter table conversation_reads  enable row level security;

revoke all on conversations, messages, message_reactions, conversation_reads from anon, authenticated;
-- 실시간 수신용: 내가 참가한 방의 메시지와 공감만 읽을 수 있어요. 쓰기는 아래 함수로만 해요.
grant select on messages, message_reactions to authenticated;

drop policy if exists messages_member_select on messages;
create policy messages_member_select on messages
  for select to authenticated using (public.chat_member(conversation_id));

drop policy if exists reactions_member_select on message_reactions;
create policy reactions_member_select on message_reactions
  for select to authenticated using (public.chat_member_of_message(message_id));

-- ---------- 함수 ----------
-- 친구와의 대화방 열기. 이미 있으면 그 방의 id 를, 없으면 새로 만들어요.
create or replace function public.chat_start(p_friend uuid)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); cid uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_friend is null or p_friend = me then raise exception 'invalid target'; end if;
  if not public.are_friends(me, p_friend) then raise exception 'friends only'; end if;

  insert into conversations (user_a, user_b) values (least(me, p_friend), greatest(me, p_friend))
  on conflict (user_a, user_b) do nothing;

  select id into cid from conversations
   where user_a = least(me, p_friend) and user_b = greatest(me, p_friend);
  return json_build_object('id', cid);
end $$;

-- 메시지 보내기
create or replace function public.chat_send(p_conv uuid, p_body text)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); other uuid; b text := btrim(coalesce(p_body, '')); mid bigint; ts timestamptz;
begin
  if me is null then raise exception 'not signed in'; end if;
  select case when c.user_a = me then c.user_b else c.user_a end into other
    from conversations c where c.id = p_conv and me in (c.user_a, c.user_b);
  if other is null then raise exception 'not a member'; end if;
  if not public.are_friends(me, other) then raise exception 'friends only'; end if;
  if char_length(b) < 1 or char_length(b) > 500 then raise exception 'invalid body'; end if;
  if exists (select 1 from messages where sender_id = me and created_at > now() - interval '1 second') then
    raise exception 'too fast';
  end if;

  insert into messages (conversation_id, sender_id, body) values (p_conv, me, b)
  returning id, created_at into mid, ts;
  update conversations set last_message_at = ts where id = p_conv;
  insert into conversation_reads (conversation_id, user_id, last_read_id) values (p_conv, me, mid)
  on conflict (conversation_id, user_id) do update set last_read_id = greatest(conversation_reads.last_read_id, mid);

  return json_build_object('id', mid, 'at', ts);
end $$;

-- 채팅 목록: 메시지가 하나라도 있는 방만, 최근 대화가 위로
create or replace function public.chat_list()
returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  return coalesce((
    select json_agg(x order by x.last_at desc)
    from (
      select c.id,
             o.id as user_id, o.name, o.cohort, o.color,
             lm.body as last_body, (lm.sender_id = me) as last_mine, lm.created_at as last_at,
             (select count(*) from messages m
               where m.conversation_id = c.id and m.sender_id <> me
                 and m.id > coalesce(r.last_read_id, 0)) as unread
      from conversations c
      join profiles o on o.id = case when c.user_a = me then c.user_b else c.user_a end
      join lateral (select body, sender_id, created_at from messages
                    where conversation_id = c.id order by id desc limit 1) lm on true
      left join conversation_reads r on r.conversation_id = c.id and r.user_id = me
      where me in (c.user_a, c.user_b)
    ) x
  ), '[]'::json);
end $$;

-- 방의 메시지 (오래된 것 -> 최신 순으로 내려가요). p_before 보다 앞선 것만, 최대 p_limit 개
create or replace function public.chat_messages(p_conv uuid, p_before bigint default null, p_limit int default 30)
returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); lim int := least(greatest(coalesce(p_limit, 30), 1), 100); res json;
begin
  if me is null then raise exception 'not signed in'; end if;
  if not public.chat_member(p_conv) then raise exception 'not a member'; end if;

  with page as (
    select m.id, m.sender_id, m.body, m.created_at from messages m
     where m.conversation_id = p_conv and (p_before is null or m.id < p_before)
     order by m.id desc limit lim + 1
  ), top as (
    select * from page order by id desc limit lim
  )
  select json_build_object(
    'has_more', (select count(*) from page) > lim,
    'messages', coalesce((
      select json_agg(json_build_object(
               'id', t.id, 'mine', t.sender_id = me, 'body', t.body, 'at', t.created_at,
               'reactions', coalesce((
                  select json_agg(json_build_object('e', g.emoji, 'n', g.n, 'mine', g.mine) order by g.n desc, g.emoji)
                  from (select emoji, count(*) as n, bool_or(user_id = me) as mine
                          from message_reactions where message_id = t.id group by emoji) g
               ), '[]'::json)
             ) order by t.id)
      from top t
    ), '[]'::json)
  ) into res;
  return res;
end $$;

-- 읽음 처리 (이미 더 최신까지 읽었다면 줄어들지 않아요)
create or replace function public.chat_mark_read(p_conv uuid, p_up_to bigint)
returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  if not public.chat_member(p_conv) then raise exception 'not a member'; end if;
  insert into conversation_reads (conversation_id, user_id, last_read_id) values (p_conv, me, coalesce(p_up_to, 0))
  on conflict (conversation_id, user_id) do update set last_read_id = greatest(conversation_reads.last_read_id, coalesce(p_up_to, 0));
end $$;

-- 공감: p_emoji 가 null 이면 내 공감 취소, 아니면 그 이모지로 (이미 있으면 바꿔요). 그 메시지의 공감 집계를 돌려줘요.
create or replace function public.chat_react(p_msg bigint, p_emoji text)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  if not public.chat_member_of_message(p_msg) then raise exception 'not a member'; end if;

  if p_emoji is null then
    delete from message_reactions where message_id = p_msg and user_id = me;
  else
    insert into message_reactions (message_id, user_id, emoji) values (p_msg, me, p_emoji)
    on conflict (message_id, user_id) do update set emoji = excluded.emoji, created_at = now();
  end if;

  return coalesce((
    select json_agg(json_build_object('e', g.emoji, 'n', g.n, 'mine', g.mine) order by g.n desc, g.emoji)
    from (select emoji, count(*) as n, bool_or(user_id = me) as mine
            from message_reactions where message_id = p_msg group by emoji) g
  ), '[]'::json);
end $$;

-- 전체 안 읽은 수 (하단 채팅 탭의 빨간 점)
create or replace function public.chat_unread_total()
returns int
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid(); n int;
begin
  if me is null then raise exception 'not signed in'; end if;
  select count(*) into n
    from messages m
    join conversations c on c.id = m.conversation_id and me in (c.user_a, c.user_b)
    left join conversation_reads r on r.conversation_id = c.id and r.user_id = me
   where m.sender_id <> me and m.id > coalesce(r.last_read_id, 0);
  return n;
end $$;

-- ---------- 실행 권한: 로그인한 사람만 ----------
revoke all on function public.are_friends(uuid, uuid)               from public, anon;
revoke all on function public.chat_member(uuid)                     from public, anon;
revoke all on function public.chat_member_of_message(bigint)        from public, anon;
revoke all on function public.chat_start(uuid)                      from public, anon;
revoke all on function public.chat_send(uuid, text)                 from public, anon;
revoke all on function public.chat_list()                           from public, anon;
revoke all on function public.chat_messages(uuid, bigint, int)      from public, anon;
revoke all on function public.chat_mark_read(uuid, bigint)          from public, anon;
revoke all on function public.chat_react(bigint, text)              from public, anon;
revoke all on function public.chat_unread_total()                   from public, anon;
grant execute on function public.are_friends(uuid, uuid)            to authenticated;
grant execute on function public.chat_member(uuid)                  to authenticated;
grant execute on function public.chat_member_of_message(bigint)     to authenticated;
grant execute on function public.chat_start(uuid)                   to authenticated;
grant execute on function public.chat_send(uuid, text)              to authenticated;
grant execute on function public.chat_list()                        to authenticated;
grant execute on function public.chat_messages(uuid, bigint, int)   to authenticated;
grant execute on function public.chat_mark_read(uuid, bigint)       to authenticated;
grant execute on function public.chat_react(bigint, text)           to authenticated;
grant execute on function public.chat_unread_total()                to authenticated;

-- ---------- 실시간 켜기 ----------
do $$
begin
  if not exists (select 1 from pg_publication_tables
                  where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages') then
    alter publication supabase_realtime add table public.messages;
  end if;
  if not exists (select 1 from pg_publication_tables
                  where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'message_reactions') then
    alter publication supabase_realtime add table public.message_reactions;
  end if;
end $$;

-- =====================================================================
-- 테스트 기록을 지우려면:
--   delete from conversations;      -- 메시지, 공감, 읽음 기록이 함께 지워져요
-- =====================================================================
