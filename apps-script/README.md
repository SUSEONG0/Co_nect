# 채팅 안내 메일 설치 안내 (Apps Script)

안 읽은 채팅이 있으면 받는 사람의 프로필 이메일로 안내 메일을 보냅니다. 메일에는 메시지 내용이 들어가지 않고 "OO님이 메시지를 보냈어요 → 앱에서 확인하기"만 담깁니다.

## 동작 규칙
- 메시지가 오면 받는 사람에게 **5분 뒤 안내** 대기표를 만듭니다.
- 5분 사이에 앱에서 읽었으면 **보내지 않습니다**.
- 같은 사람이 같은 사람에게 보낸 것은 **하루(한국 시간) 한 번**만 만듭니다. 계속 채팅해도 그날은 더 안 갑니다. (이 규칙은 `19`에 들어 있고, 19를 먼저 실행한 서버는 `20-chat-mail-daily.sql`을 실행해야 적용됩니다)
- 이메일이 없거나, 게스트(익명)이거나, 프로필 편집에서 "채팅 알림 메일"을 끈 사람에게는 보내지 않습니다.
- 발송이 실패하면 10분 뒤 다시, 최대 3번 시도합니다.

## 설치 순서
1. **서버 SQL 실행**: Supabase SQL Editor에서 `supabase/19-chat-mail.sql` 전체를 실행합니다.
2. **비밀 문자열 넣기**: 32자 이상의 랜덤 문자열을 정해서 SQL Editor에서 한 번 실행합니다. (이 값은 코드나 깃에 올리지 마세요)
   ```sql
   insert into public.private_config (key, value) values ('mail_secret', '여기에-길고-랜덤한-문자열')
   on conflict (key) do update set value = excluded.value;
   ```
3. **Apps Script 만들기**: https://script.google.com → 새 프로젝트. **보내는 Gmail 계정으로** 로그인해서 만듭니다(서비스용 계정을 따로 쓰는 것을 추천). `apps-script/chat-mail.gs` 내용을 `코드.gs`에 붙여 넣습니다.
4. **스크립트 속성 입력**: 프로젝트 설정(톱니바퀴) → 스크립트 속성 → 추가
   - `SUPABASE_URL`: Supabase 프로젝트 주소 (`https://….supabase.co`)
   - `SUPABASE_KEY`: 공개용(publishable/anon) 키 (앱 코드에 있는 것과 같은 키)
   - `MAIL_SECRET`: 2번에서 정한 문자열
   - (선택) `APP_URL`, `SENDER_NAME`
5. **연결 확인**: 함수 선택에서 `testPing` 실행 → 권한 승인(Gmail 보내기, 외부 요청) → 로그에 "연결 OK". 이어서 `testMail` 실행 → 내 Gmail로 샘플 메일이 오는지 확인합니다.
6. **자동 실행 켜기**: `setupTrigger`를 한 번 실행합니다. 기본은 30분마다 `sendPending`이 돕니다. 간격은 코드 위쪽 `CHECK_EVERY_MINUTES`(1, 5, 10, 15, 30 또는 60의 배수)로 바꾸고 `setupTrigger`를 다시 실행하면 됩니다.
   - 메일은 "안 읽은 지 5분" 이후 **다음 확인 때** 나가므로, 간격이 30분이면 5~35분 뒤에 도착합니다.

## 확인과 문제 해결
- **실행 기록**: Apps Script 왼쪽 "실행 수"에서 `sendPending` 로그를 봅니다. `sent N, failed M`이 찍힙니다.
- **서버 대기표 보기**(SQL Editor): `select id, user_id, status, attempts, due_at, sent_at from chat_mail_queue order by id desc limit 20;`
- `forbidden`: MAIL_SECRET이 서버 값과 다릅니다. `mail secret not set`: 2번을 아직 안 했습니다.
- **하루 발송 한도**: 일반 Gmail 약 100통, Google Workspace 약 1,500통(Google 정책이라 바뀔 수 있음). 넘으면 발송이 실패하고 대기표가 10분 뒤 다시 시도됩니다. 규모가 커지면 `sendPending`의 `GmailApp.sendEmail` 부분만 다른 메일 서비스로 바꾸면 됩니다.
- **멈추고 싶을 때**: Apps Script 왼쪽 "트리거"에서 `sendPending` 트리거를 삭제합니다. (대기표는 쌓이기만 하고 발송은 안 됩니다)
