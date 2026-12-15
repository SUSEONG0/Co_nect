-- =====================================================================
-- 채팅 안내 메일: 같은 사람이 같은 사람에게 보낸 것은 '하루(한국 시간) 한 번'만  (19-chat-mail.sql 을 이미 실행한 서버용)
-- Supabase SQL Editor에서 이 파일 전체를 실행하세요. (여러 번 실행해도 안전합니다)
-- 예) 내가 태윤에게 오늘 처음 보낸 메시지만 안내가 가요. 이어서 계속 채팅해도 그날은 더 안 가요.
--     다른 사람에게 보낸 것은 따로 세요. 태윤이 나에게 보낸 답장도 따로 세요(태윤 -> 나 한 번).
--     오늘 안내가 이미 만들어졌다면(앱에서 읽어서 건너뛴 것도 포함) 그날은 더 만들지 않아요.
-- =====================================================================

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
