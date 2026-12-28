-- =====================================================================
-- REV-004: 의뢰 상태 제약 · Realtime 등록 · 채팅 사진 서버 확인 · 알림함/푸시 동의 분리 · 문의 알림 서버 경로
-- =====================================================================
\set R '''70000000-0000-0000-0000-000000000001'''
\set O '''70000000-0000-0000-0000-0000000000f1'''
\set C  '''00000000-0000-0000-0000-00000000000c'''
\set B1 '''00000000-0000-0000-0000-000000000001'''
\set B2 '''00000000-0000-0000-0000-000000000002'''
\set EV '''00000000-0000-0000-0000-00000000000e'''
\set AD '''00000000-0000-0000-0000-00000000000a'''

-- ---------- 1. 의뢰 상태 제약: 기존 5개 + disputed ----------
select t.ok((select pg_get_constraintdef(oid) from pg_constraint where conname = 'work_requests_status_check')
  ~ 'pending.*payment_pending.*matched.*completed.*cancelled.*disputed', '[상태 제약] 기존 5개 값 유지 + disputed 추가');
insert into public.work_requests (id, user_id, request_type, status) values (:R, :C, 'demolition', 'pending');
insert into public.offers (id, request_id, company_id, price, price_amount) values (:O, :R, :B1, '100,000원', 100000);
update public.work_requests set status = 'disputed' where id = :R;
select t.eq((select status from public.work_requests where id = :R), 'disputed', '[상태 제약] disputed 저장 가능');
update public.work_requests set status = 'pending' where id = :R;
select t.expect_error($$update public.work_requests set status = 'bogus' where id = '70000000-0000-0000-0000-000000000001'$$, '23514', '[상태 제약] 모르는 상태는 거부');

-- ---------- 2. Realtime ----------
select t.ok(exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages'),
  '[Realtime] supabase_realtime publication 에 messages 등록');

-- ---------- 3. 채팅 권한: 남의 대화 읽기·쓰기 / 관리자 목적 없는 열람 차단 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.messages (request_id, offer_id, sender_id, sender_role, content, client_msg_id)
values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'customer', '안녕하세요', gen_random_uuid());
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
select t.eq((select count(*) from public.messages where request_id = :R), 0::bigint, '[권한] 다른 업체는 남의 대화를 못 읽음');
select t.expect_error($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content) values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'company', '끼어들기')$$,
  '42501', '[권한] 다른 업체는 남의 대화에 못 씀');
rollback;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq((select count(*) from public.messages where request_id = :R), 0::bigint, '[권한] 관리자도 열람 목적 기록 전에는 못 읽음');
select public.admin_open_chat(:R, :O, '분쟁 확인 요청 접수');
select t.eq((select count(*) from public.messages where request_id = :R), 1::bigint, '[권한] 목적 기록 후 30분만 열람');
rollback;

-- ---------- 4. 사진: 서버가 Storage 객체를 확인 (Supabase storage.objects 흉내) ----------
begin;
create schema storage;
create table storage.objects (
  id uuid primary key default gen_random_uuid(), bucket_id text, name text, owner uuid, owner_id text,
  metadata jsonb, created_at timestamptz default now());
insert into storage.objects (bucket_id, name, owner_id, metadata, created_at) values
  ('chat-attachments', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/ok.jpg', '00000000-0000-0000-0000-00000000000c', '{"mimetype":"image/jpeg","size":120000}', now() - interval '2 hours'),
  ('chat-attachments', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/other.jpg', '00000000-0000-0000-0000-000000000001', '{"mimetype":"image/jpeg","size":1000}', now()),
  ('chat-attachments', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/fake.png', '00000000-0000-0000-0000-00000000000c', '{"mimetype":"text/html","size":1000}', now()),
  ('chat-attachments', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/big.webp', '00000000-0000-0000-0000-00000000000c', '{"mimetype":"image/webp","size":6000000}', now()),
  ('chat-attachments', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/orphan.jpg', '00000000-0000-0000-0000-00000000000c', '{"mimetype":"image/jpeg","size":1000}', now() - interval '3 hours');
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
create temp table pth (k text, v text);
insert into pth values ('pre', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/');
select t.expect_error($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content, attachment_path) values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'customer', '(사진)', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/none.jpg')$$,
  '22023', '[사진] 올리지 않은 파일 경로로는 메시지 저장 불가');
select t.expect_error($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content, attachment_path) values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'customer', '(사진)', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/other.jpg')$$,
  '42501', '[사진] 다른 사람이 올린 파일은 보낼 수 없음');
select t.expect_error($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content, attachment_path) values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'customer', '(사진)', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/fake.png')$$,
  '22023', '[사진] 실제 형식이 이미지가 아니면 거부(확장자 위장)');
select t.expect_error($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content, attachment_path) values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'customer', '(사진)', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/big.webp')$$,
  '22023', '[사진] 5MB 초과 거부');
insert into public.messages (request_id, offer_id, sender_id, sender_role, content, attachment_path)
values (:R, :O, auth.uid(), 'customer', '(사진)', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/ok.jpg');
select t.ok(exists (select 1 from public.messages where attachment_path like '%/ok.jpg'), '[사진] 본인이 올린 정상 사진은 저장');
select t.expect_error($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content, attachment_path) values ('70000000-0000-0000-0000-000000000001', '70000000-0000-0000-0000-0000000000f1', auth.uid(), 'customer', '(사진)', '70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/ok.jpg')$$,
  '22023', '[사진] 같은 파일을 다른 메시지로 재사용 불가');
select t.expect_error($$select * from public.chat_orphan_attachments()$$, '42501', '[사진] 고아 파일 목록은 브라우저에서 못 봄');
reset role;
set local role service_role;
select t.eq((select array_agg(name order by name) from public.chat_orphan_attachments(interval '1 hour')),
  array['70000000-0000-0000-0000-000000000001/70000000-0000-0000-0000-0000000000f1/orphan.jpg'], '[사진] 메시지 없이 1시간 넘게 남은 파일만 정리 대상');
rollback;

-- ---------- 5. 알림함은 항상, 푸시는 동의한 경우만 ----------
delete from public.notification_preferences where user_id in (:B1, :C);
-- 앞 테스트(28)에서 B1 이 푸시를 켠 채로 같은 시간 묶음에 대기열이 생겼을 수 있으므로 이 방의 이전 알림을 비우고 시작
delete from public.notification_outbox where user_id = :B1 and idempotency_key like 'chat:70000000%';
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.messages (request_id, offer_id, sender_id, sender_role, content, client_msg_id) values (:R, :O, auth.uid(), 'customer', '푸시 동의 없는 상대에게', gen_random_uuid());
commit;
select t.ok(exists (select 1 from public.notifications where user_id = :B1 and kind = 'chat' and request_id = :R), '[알림함] 푸시 동의가 없어도 알림함에는 들어옴');
select t.eq((select status from public.notification_outbox where user_id = :B1 and idempotency_key like 'chat:70000000%' order by id desc limit 1), 'skipped', '[푸시] 동의 없으면 발송 안 함(skipped)');
select t.eq((select last_error from public.notification_outbox where user_id = :B1 and idempotency_key like 'chat:70000000%' order by id desc limit 1), 'no push consent', '[푸시] 건너뛴 이유 기록');
select t.eq((select link from public.notifications where user_id = :B1 and kind = 'chat' and request_id = :R order by created_at desc limit 1),
  '/#chat=70000000-0000-0000-0000-000000000001:70000000-0000-0000-0000-0000000000f1', '[딥링크] 채팅 알림은 해당 대화방 링크');
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select public.set_push_enabled(true);
select t.eq((select push_enabled from public.notification_preferences where user_id = auth.uid()), true, '[푸시] 본인이 푸시 동의 켬');
commit;
select public.enqueue_notification(:B1, 'chat', '새 메시지', '대화방에 새 메시지가 있습니다.', '/#chat=x', :R, 'rev004-consent-test');
select t.eq((select status from public.notification_outbox where idempotency_key = 'rev004-consent-test'), 'pending', '[푸시] 동의 후에는 발송 대기');
begin;
set local role anon;
select t.expect_error($$select public.set_push_enabled(true)$$, '42501', '[푸시] 비로그인 설정 불가');
rollback;

-- ---------- 6. 고객 문의 → 관리자 알림(서버 트리거, 문의 내용은 알림에 안 넣음) ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.support_inquiries (user_id, content) values (auth.uid(), '서울 강남구 주소와 010-0000-0000 연락처 포함 문의');
commit;
select t.ok(exists (select 1 from public.notifications where user_id = :AD and kind = 'admin_inquiry'), '[문의 알림] 서버 트리거로 관리자 알림 생성(브라우저 호출 불필요)');
select t.ok(not exists (select 1 from public.notifications where kind = 'admin_inquiry' and (body like '%강남%' or body like '%010%')), '[문의 알림] 문의 내용·연락처는 알림에 넣지 않음');
