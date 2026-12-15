-- =====================================================================
-- 채팅 안내 메일 (Apps Script가 가져가서 Gmail로 보내요)
-- 15-chat.sql, 16-links.sql 실행 후, Supabase SQL Editor에서 이 파일 전체를 실행하세요.
-- (여러 번 실행해도 안전합니다)
--
-- 동작
--   1) 메시지가 오면 받는 사람에게 '5분 뒤 안내' 대기표를 만들어요.
--      (같은 사람이 같은 사람에게 보낸 것은 하루(한국 시간 기준)에 한 번만 만들어요. 이미 대기표가 있어도 만들지 않아요)
--   2) Apps Script가 주기적으로 chat_mail_pull 을 불러서 '지금 보낼 것'을 가져가요.
--      그 사이 앱에서 읽었으면 보내지 않고 건너뛰어요.
--   3) 보낸 뒤 chat_mail_done 으로 결과를 알려요. 실패하면 10분 뒤 다시, 3번까지 시도해요.
--
-- 안 보내는 경우
--   - 받는 사람이 이메일을 입력하지 않았을 때, 게스트(익명)일 때, 프로필에서 알림 메일을 껐을 때
--
-- 보안
--   - 대기표와 비밀 문자열 표는 앱이 직접 읽거나 쓸 수 없어요.
--   - chat_mail_pull / chat_mail_done 은 '비밀 문자열'을 맞게 넣어야만 동작해요.
--   - 메일에는 메시지 내용이 들어가지 않아요. (보낸 사람 이름과 안 읽은 개수만)
--
-- ★ 실행 후 꼭 해야 할 일: 아래 '비밀 문자열'을 직접 정해서 한 번 넣어 주세요. (이 파일에는 넣지 않았어요)
--     insert into public.private_config (key, value) values ('mail_secret', '여기에-길고-랜덤한-문자열-32자-이상')
--     on conflict (key) do update set value = excluded.value;
--   같은 문자열을 Apps Script '스크립트 속성'의 MAIL_SECRET 에도 넣어요.
-- =====================================================================

-- 프로필: 알림 메일 받기 (기본 켜짐)
alter table profiles add column if not exists chat_mail boolean not null default true;
grant insert (chat_mail), update (chat_mail) on profiles to authenticated;

-- 비밀 값 보관 (앱은 접근 불가)
create table if not exists private_config (key text primary key, value text not null);
alter table private_config enable row level security;
revoke all on private_config from anon, authenticated;

-- 대기표
create table if not exists chat_mail_queue (
  id              bigint generated always as identity primary key,
  user_id         uuid   not null references profiles(id) on delete cascade,   -- 받는 사람
  conversation_id uuid   not null references conversations(id) on delete cascade,
  message_id      bigint not null,                                             -- 이 대기표를 만든 첫 메시지
  sender_name     text   not null,
  status          text   not null default 'pending' check (status in ('pending','sending','sent','skipped','failed')),
  attempts        int    not null default 0,
  created_at      timestamptz not null default now(),
  due_at          timestamptz not null default now() + interval '5 minutes',
  claimed_at      timestamptz,
  sent_at         timestamptz
);
create index if not exists chat_mail_queue_due_idx  on chat_mail_queue (status, due_at);
create index if not exists chat_mail_queue_user_idx on chat_mail_queue (user_id, conversation_id, created_at desc);
alter table chat_mail_queue enable row level security;
revoke all on chat_mail_queue from anon, authenticated;

-- 메시지가 들어오면 대기표 만들기
create or replace function public.chat_mail_enqueue()
returns trigger
language plpgsql security definer set search_path = public as $$
declare rcpt uuid; ok boolean; sname text;
begin
  select case when c.user_a = new.sender_id then c.user_b else c.user_a end
    into rcpt from conversations c where c.id = new.conversation_id;
  if rcpt is null then return new; end if;

  select (p.contact_email is not null and p.chat_mail and not coalesce(u.is_anonymous, false))
    into ok
    from profiles p left join auth.users u on u.id = p.id
   where p.id = rcpt;
  if not coalesce(ok, false) then return new; end if;

  -- 이미 기다리는 표가 있거나, 오늘(한국 시간) 이 사람이 이 사람에게 보낸 것으로 이미 안내를 만들었으면 건너뛰기
  -- (대화방 하나 = 두 사람 사이, 받는 사람 기준이라 '보낸 사람 -> 받는 사람' 한 쌍당 하루 한 번이에요)
  if exists (select 1 from chat_mail_queue q
              where q.user_id = rcpt and q.conversation_id = new.conversation_id
                and (q.status in ('pending','sending')
                     or (q.created_at at time zone 'Asia/Seoul')::date = (now() at time zone 'Asia/Seoul')::date)) then
    return new;
  end if;

  select coalesce(nullif(btrim(name), ''), '친구') into sname from profiles where id = new.sender_id;
  insert into chat_mail_queue (user_id, conversation_id, message_id, sender_name)
  values (rcpt, new.conversation_id, new.id, coalesce(sname, '친구'));
  return new;
end $$;

drop trigger if exists chat_mail_enqueue_trg on messages;
create trigger chat_mail_enqueue_trg after insert on messages
  for each row execute function public.chat_mail_enqueue();

-- 비밀 문자열 확인 (틀리면 1초 쉬고 거절)
create or replace function public.chat_mail_check(p_secret text)
returns void
language plpgsql security definer set search_path = public as $$
declare s text;
begin
  select value into s from private_config where key = 'mail_secret';
  if s is null or char_length(s) < 24 then raise exception 'mail secret not set'; end if;
  if p_secret is distinct from s then perform pg_sleep(1); raise exception 'forbidden'; end if;
end $$;

-- Apps Script 가 부르는 함수 1: 지금 보낼 메일 가져가기
create or replace function public.chat_mail_pull(p_secret text, p_limit int default 20)
returns json
language plpgsql security definer set search_path = public as $$
declare res json;
begin
  perform public.chat_mail_check(p_secret);

  -- 오래 멈춘 'sending' 은 다시 대기로
  update chat_mail_queue set status = 'pending'
   where status = 'sending' and claimed_at < now() - interval '10 minutes';

  -- 이미 다 읽었거나(또는 알림을 껐거나 이메일이 없어진) 표는 보내지 않고 건너뛰기
  update chat_mail_queue q set status = 'skipped'
   where q.status = 'pending' and q.due_at <= now()
     and (
       not exists (select 1 from messages m
                    left join conversation_reads r on r.conversation_id = m.conversation_id and r.user_id = q.user_id
                   where m.conversation_id = q.conversation_id and m.sender_id <> q.user_id
                     and m.id > coalesce(r.last_read_id, 0))
       or not exists (select 1 from profiles p where p.id = q.user_id and p.chat_mail and p.contact_email is not null)
     );

  with picked as (
    select q.id from chat_mail_queue q
     where q.status = 'pending' and q.due_at <= now()
     order by q.due_at
     limit greatest(1, least(coalesce(p_limit, 20), 50))
     for update skip locked
  ), claimed as (
    update chat_mail_queue q set status = 'sending', claimed_at = now(), attempts = attempts + 1
      from picked where q.id = picked.id
    returning q.id, q.user_id, q.conversation_id, q.sender_name
  )
  select coalesce(json_agg(json_build_object(
           'id', c.id,
           'to', p.contact_email,
           'sender_name', c.sender_name,
           'unread', (select count(*) from messages m
                       left join conversation_reads r on r.conversation_id = m.conversation_id and r.user_id = c.user_id
                      where m.conversation_id = c.conversation_id and m.sender_id <> c.user_id
                        and m.id > coalesce(r.last_read_id, 0))
         )), '[]'::json)
    into res
    from claimed c join profiles p on p.id = c.user_id;

  -- 한 달 지난 기록 정리
  delete from chat_mail_queue where created_at < now() - interval '30 days' and status in ('sent','skipped','failed');
  return res;
end $$;

-- Apps Script 가 부르는 함수 2: 보낸 결과 알리기
create or replace function public.chat_mail_done(p_secret text, p_ids bigint[], p_ok boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.chat_mail_check(p_secret);
  if p_ok then
    update chat_mail_queue set status = 'sent', sent_at = now() where id = any(p_ids) and status = 'sending';
  else
    update chat_mail_queue
       set status = case when attempts >= 3 then 'failed' else 'pending' end,
           due_at = now() + interval '10 minutes'
     where id = any(p_ids) and status = 'sending';
  end if;
end $$;

revoke all on function public.chat_mail_enqueue()                    from public, anon, authenticated;
revoke all on function public.chat_mail_check(text)                  from public, anon, authenticated;
revoke all on function public.chat_mail_pull(text, int)              from public, anon, authenticated;
revoke all on function public.chat_mail_done(text, bigint[], boolean) from public, anon, authenticated;
grant execute on function public.chat_mail_pull(text, int)               to anon, authenticated;
grant execute on function public.chat_mail_done(text, bigint[], boolean) to anon, authenticated;
