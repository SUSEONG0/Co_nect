/**
 * co-nect 채팅 안내 메일 (Google Apps Script)
 *
 * 하는 일: 주기적으로 서버(Supabase)에 "지금 보낼 안내 메일 있어?"라고 물어서,
 *          있으면 Gmail 로 보내고 결과를 알려 줘요. (메시지 내용은 메일에 넣지 않아요)
 *
 * 스크립트 속성(프로젝트 설정 > 스크립트 속성)에 아래 3개를 넣어요. 코드에는 넣지 마세요.
 *   SUPABASE_URL   예) https://xxxx.supabase.co
 *   SUPABASE_KEY   공개용(publishable/anon) 키
 *   MAIL_SECRET    19-chat-mail.sql 안내대로 서버에 넣은 비밀 문자열과 같은 값
 * 선택
 *   APP_URL        메일의 '앱에서 확인하기' 링크 (기본: https://conect-sepia.vercel.app/)
 *   SENDER_NAME    보내는 사람 표시 이름 (기본: co-nect)
 *
 * 설치: 설치 안내(apps-script/README.md) 참고. 처음에 testPull() 로 연결을 확인하고,
 *       setupTrigger() 를 한 번 실행하면 CHECK_EVERY_MINUTES(기본 30분)마다 자동으로 돌아요.
 */

function prop_(k, d) { return PropertiesService.getScriptProperties().getProperty(k) || d || ''; }

function rpc_(name, body) {
  var res = UrlFetchApp.fetch(prop_('SUPABASE_URL') + '/rest/v1/rpc/' + name, {
    method: 'post',
    contentType: 'application/json',
    headers: { apikey: prop_('SUPABASE_KEY'), Authorization: 'Bearer ' + prop_('SUPABASE_KEY') },
    payload: JSON.stringify(body),
    muteHttpExceptions: true
  });
  var code = res.getResponseCode();
  if (code < 200 || code >= 300) throw new Error(name + ' ' + code + ' ' + res.getContentText().slice(0, 200));
  var t = res.getContentText();
  return t ? JSON.parse(t) : null;
}

function esc_(s) {
  return String(s).replace(/[&<>"']/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
  });
}

function buildMail_(item) {
  var app = prop_('APP_URL', 'https://conect-sepia.vercel.app/');
  var who = String(item.sender_name || '친구').slice(0, 30);
  var n = Number(item.unread) || 1;
  var subject = who + '님이 co-nect에서 메시지를 보냈어요';
  var line = n > 1 ? who + '님이 보낸 새 메시지가 ' + n + '개 있어요.' : who + '님이 메시지를 보냈어요.';
  var html =
    '<div style="font-family:-apple-system,\'Apple SD Gothic Neo\',\'Malgun Gothic\',sans-serif;max-width:420px;margin:0 auto;padding:28px 20px;color:#111">' +
    '<p style="font-size:18px;font-weight:700;margin:0 0 10px">' + esc_(line) + '</p>' +
    '<p style="font-size:14px;color:#666;margin:0 0 22px">앱에서 확인하고 답장해 보세요.</p>' +
    '<a href="' + esc_(app) + '" style="display:inline-block;background:#111;color:#fff;text-decoration:none;padding:13px 22px;border-radius:999px;font-size:15px;font-weight:600">앱에서 확인하기</a>' +
    '<p style="font-size:12px;color:#999;margin:28px 0 0;line-height:1.6">이 메일은 co-nect에서 안 읽은 채팅이 있을 때 보내요.<br>받고 싶지 않다면 앱 › 마이페이지 › 프로필 수정 › 채팅 알림 메일을 꺼 주세요.</p>' +
    '</div>';
  var text = line + '\n앱에서 확인하기: ' + app + '\n\n받고 싶지 않다면 앱 > 마이페이지 > 프로필 수정 > 채팅 알림 메일을 꺼 주세요.';
  return { subject: subject, html: html, text: text };
}

/** 주기적으로 실행되는 본체 */
function sendPending() {
  var lock = LockService.getScriptLock();
  if (!lock.tryLock(20000)) return;           // 겹쳐 실행되면 이번엔 건너뛰어요
  try {
    var items = rpc_('chat_mail_pull', { p_secret: prop_('MAIL_SECRET'), p_limit: 20 }) || [];
    var okIds = [], badIds = [];
    items.forEach(function (it) {
      try {
        var m = buildMail_(it);
        GmailApp.sendEmail(it.to, m.subject, m.text, { htmlBody: m.html, name: prop_('SENDER_NAME', 'co-nect') });
        okIds.push(it.id);
      } catch (e) {
        console.error('send failed for queue ' + it.id + ': ' + e);
        badIds.push(it.id);
      }
    });
    if (okIds.length) rpc_('chat_mail_done', { p_secret: prop_('MAIL_SECRET'), p_ids: okIds, p_ok: true });
    if (badIds.length) rpc_('chat_mail_done', { p_secret: prop_('MAIL_SECRET'), p_ids: badIds, p_ok: false });
    if (items.length) console.log('sent ' + okIds.length + ', failed ' + badIds.length);
  } finally {
    lock.releaseLock();
  }
}

/** 서버에 보낼 메일이 있는지 확인하는 간격(분). 1, 5, 10, 15, 30 또는 60 의 배수(60, 120, ...)만 쓸 수 있어요. */
var CHECK_EVERY_MINUTES = 30;

/** 한 번만 실행: CHECK_EVERY_MINUTES 마다 sendPending 이 돌게 해요. (여러 번 실행해도 하나만 남겨요. 간격을 바꾸면 다시 실행하세요) */
function setupTrigger() {
  ScriptApp.getProjectTriggers().forEach(function (t) {
    if (t.getHandlerFunction() === 'sendPending') ScriptApp.deleteTrigger(t);
  });
  var b = ScriptApp.newTrigger('sendPending').timeBased();
  if ([1, 5, 10, 15, 30].indexOf(CHECK_EVERY_MINUTES) >= 0) b.everyMinutes(CHECK_EVERY_MINUTES);
  else if (CHECK_EVERY_MINUTES % 60 === 0) b.everyHours(CHECK_EVERY_MINUTES / 60);
  else throw new Error('CHECK_EVERY_MINUTES 는 1, 5, 10, 15, 30 또는 60의 배수여야 해요.');
  b.create();
  console.log(CHECK_EVERY_MINUTES + '분마다 확인하도록 설정했어요');
}

/** 연결 확인용: 메일 대기표는 건드리지 않고, 서버 주소와 비밀 문자열이 맞는지만 확인해요. */
function testPing() {
  rpc_('chat_mail_done', { p_secret: prop_('MAIL_SECRET'), p_ids: [], p_ok: true });
  console.log('연결 OK (비밀 문자열 일치)');
}

/** 테스트 메일: 내 Gmail 로 샘플 안내 메일을 보내 봐요. */
function testMail() {
  var me = Session.getActiveUser().getEmail() || Session.getEffectiveUser().getEmail();
  var m = buildMail_({ sender_name: '한예진', unread: 2 });
  GmailApp.sendEmail(me, m.subject, m.text, { htmlBody: m.html, name: prop_('SENDER_NAME', 'co-nect') });
  console.log('테스트 메일을 ' + me + ' 로 보냈어요');
}
