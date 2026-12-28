-- =====================================================================
-- REV-003: 채팅 참여자 권한 · 알림 대상 서버 결정 · 발송 대기열 · 운영 대시보드
-- =====================================================================
\set X  '''60000000-0000-0000-0000-000000000001'''
\set XN '''60000000-0000-0000-0000-000000000002'''
\set XM '''60000000-0000-0000-0000-000000000003'''
\set XO '''60000000-0000-0000-0000-000000000004'''
\set C  '''00000000-0000-0000-0000-00000000000c'''
\set B1 '''00000000-0000-0000-0000-000000000001'''
\set B2 '''00000000-0000-0000-0000-000000000002'''
\set WK '''00000000-0000-0000-0000-000000000003'''
\set EV '''00000000-0000-0000-0000-00000000000e'''

-- 테스트용 회원 종류 (가짜 회원)
insert into public.profiles (id, phone, user_type) values (:B1, '01000000001', 'company'), (:B2, '01000000002', 'company'), (:WK, '01000000003', 'worker')
on conflict (id) do update set user_type = excluded.user_type;

-- ---------- 알림 설정 (본인이 직접 켠 것만) ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.expect_error($$select public.set_notification_preferences(true, array['서울'], array['해킹'])$$, '22023', '[알림 설정] 알 수 없는 공종 거부');
select t.expect_error($$select public.set_notification_preferences(true, array['화성시청앞'], array['demolition'])$$, '22023', '[알림 설정] 알 수 없는 지역 거부');
select public.set_notification_preferences(true, array['서울특별시'], array['demolition']);
select t.eq((select regions from public.notification_preferences where user_id = auth.uid()), array['서울'], '[알림 설정] 지역 이름 정리(서울특별시 → 서울)');
select public.set_push_enabled(true);  -- 업체1만 휴대폰 푸시 동의(REV-004: 알림함과 분리)
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
select public.set_notification_preferences(true, array['부산'], array['demolition']);
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000003';
select public.set_notification_preferences(true, array['전국'], array['일반인부']);
select t.eq((select count(*) from public.notification_preferences), 1::bigint, '[알림 설정] 다른 회원의 알림 설정은 안 보임');
commit;

-- 의뢰인·관리자도 휴대폰 푸시 동의(발송 대기열 테스트용). 업체2·작업자는 동의 없음 → 알림함만
insert into public.notification_preferences (user_id, push_enabled) values (:C, true), ('00000000-0000-0000-0000-00000000000a', true)
on conflict (user_id) do update set push_enabled = true;

-- ---------- 새 요청 → 서버가 대상 결정 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.work_requests (id, user_id, request_type, payload) values
  (:X,  auth.uid(), 'demolition', '{"fields":{"demoLocation":"서울특별시 강남구 테헤란로 1"}}'),
  (:XN, auth.uid(), 'demolition', '{"fields":{}}'),
  (:XM, auth.uid(), 'manpower', '{"fields":{"manpowerLocation":"경기도 성남시 분당구"}}'),
  (:XO, auth.uid(), 'waste', '{"fields":{"wasteLocation":"서울 마포구"}}');
commit;
select t.ok(exists (select 1 from public.notifications where user_id = :B1 and request_id = :X and kind = 'new_request'), '[대상] 서울·철거 동의 업체1 알림');
select t.ok(not exists (select 1 from public.notifications where user_id = :B2 and request_id = :X), '[대상] 부산만 동의한 업체2 제외');
select t.ok(not exists (select 1 from public.notifications where user_id = :B1 and request_id = :XO), '[대상] 폐기물 공종 미동의 업체1 제외');
select t.ok(not exists (select 1 from public.notifications where user_id = :C and kind = 'new_request'), '[대상] 의뢰인 본인 제외');
select t.ok(exists (select 1 from public.notifications where kind = 'admin_new_request' and request_id = :X), '[대상] 관리자 새 요청 알림');
select t.eq((select count(*) from public.notifications where request_id = :XN and kind = 'new_request'), 0::bigint, '[대상] 지역을 모르는 요청은 회원에게 보내지 않음(추정 안 함)');
select t.ok(not exists (select 1 from public.notifications where user_id = :WK and request_id = :XM), '[대상] 인력 요청은 공고 확정 전 알림 없음');
select t.ok((select bool_and(push_title = '3D해결사' and push_body not like '%강남%' and push_body not like '%서울%') from public.notification_outbox),
  '[잠금화면] 푸시 문구에 주소·지역 등 민감정보 없음');
select t.ok((select bool_and(body not like '%강남%' and body not like '%테헤란%') from public.notifications), '[알림함] 상세 주소 미노출(시·도만)');
select t.eq(public.notify_new_request_targets(:X), 0, '[중복 방지] 같은 요청 다시 처리해도 추가 발송 0');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select public.upsert_manpower_posting(:XM, '종일', null, null, 1, '[{"key":"보통인력/일반인부/현장 청소정리 및 잡일","count":2}]');
commit;
select t.ok(exists (select 1 from public.notifications where user_id = :WK and request_id = :XM and kind = 'new_request'), '[대상] 공고 확정 후 일반인부 동의 작업자 알림(전국)');
select t.ok(not exists (select 1 from public.notifications where user_id = :B1 and request_id = :XM), '[대상] 인력 공고는 업체 회원에게 안 감');

-- ---------- 알림함 권한 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.ok((select count(*) > 0 and bool_and(user_id = auth.uid()) from public.notifications), '[알림함] 내 알림만 조회');
select t.expect_error($$update public.notifications set read_at = now()$$, '42501', '[알림함] 직접 수정 불가(읽음은 함수로)');
select t.ok(public.mark_notifications_read() >= 1, '[알림함] 모두 읽음 처리');
select t.expect_error($$select * from public.claim_notification_batch(10)$$, '42501', '[발송] 일반 회원은 발송 대기열 접근 불가');
select t.eq((select count(*) from public.notification_outbox), 0::bigint, '[발송] 일반 회원에게 발송 대기열 안 보임');
commit;

-- ---------- 채팅: 참여자 강제 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
insert into public.offers (request_id, company_id, price, price_amount) values (:X, auth.uid(), '1,000,000원', 1000000);
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
insert into public.offers (request_id, company_id, price, price_amount) values (:X, auth.uid(), '900,000원', 900000), (:XO, auth.uid(), '300,000원', 300000);
commit;
select t.ok(exists (select 1 from public.notifications where user_id = :C and kind = 'new_offer' and request_id = :X), '[알림] 새 견적 → 의뢰인 알림');

-- 기존 메시지(관리자 문의 방, offer_id null) 보존 확인용
insert into public.messages (request_id, offer_id, sender_id, sender_role, content) values (:X, null, :C, 'customer', '기존 문의 메시지');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
insert into public.messages (request_id, offer_id, sender_id, sender_role, content)
values (:X, (select id from public.offers where request_id = :X and company_id = auth.uid()), :C, 'admin', '  선택 전 일정 문의드립니다  ');
select t.ok((select sender_id = auth.uid() and sender_role = 'company' and content = '선택 전 일정 문의드립니다' from public.messages where sender_id = auth.uid()),
  '[채팅] 보낸 사람·역할은 서버가 정함(위조한 의뢰인 id·admin 역할 무시), 선택 전 대화 가능');
select t.expect_error(format($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content) values (%L, (select id from public.offers where request_id = %L and company_id = %L), auth.uid(), 'company', 'x')$$, :X, :XO, :B2),
  '42501', '[채팅] 다른 의뢰의 견적 id 로 방 만들기 거부(offer_id↔request_id 불일치)');
select t.expect_error(format($$insert into public.messages (request_id, offer_id, sender_id, sender_role, content) values (%L, null, auth.uid(), 'customer', 'x')$$, :X),
  '42501', '[채팅] 업체가 의뢰인↔관리자 방에 끼어들기 거부');
select t.eq((select count(*) from public.messages where request_id = :X and offer_id is null), 0::bigint, '[채팅] 업체는 의뢰인↔관리자 대화 조회 불가');
select t.expect_error($$update public.messages set content = '수정'$$, '42501', '[채팅] 메시지 수정 불가');
select t.expect_error($$delete from public.messages$$, '42501', '[채팅] 메시지 삭제 불가');
select t.expect_error(format($$insert into public.messages (request_id, offer_id, content, attachment_path) values (%L, (select id from public.offers where request_id = %L and company_id = auth.uid()), null, %L)$$, :X, :X, 'other/../x.jpg'),
  '22023', '[첨부] 방 경로가 아닌 첨부 거부');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
select t.eq((select count(*) from public.messages where request_id = :X), 0::bigint, '[채팅] 경쟁 업체는 다른 업체 방·문의 방 조회 불가');
select t.expect_error(format($$insert into public.messages (request_id, offer_id, content) values (%L, (select id from public.offers where request_id = %L and company_id = %L), 'x')$$, :X, :X, :B1),
  '42501', '[채팅] 경쟁 업체가 다른 업체 방에 전송 불가');
select t.expect_error(format($$select public.report_chat(%L, (select id from public.offers where request_id = %L and company_id = %L), null, null, '신고')$$, :X, :X, :B1),
  '42501', '[신고] 참여하지 않은 방 신고 불가');
-- 도배 방지 + 중복 전송 방지
insert into public.messages (request_id, offer_id, content, client_msg_id)
values (:X, (select id from public.offers where request_id = :X and company_id = auth.uid()), '같은 메시지', '70000000-0000-0000-0000-000000000001');
select t.expect_error(format($$insert into public.messages (request_id, offer_id, content, client_msg_id) values (%L, (select id from public.offers where request_id = %L and company_id = auth.uid()), '같은 메시지', '70000000-0000-0000-0000-000000000001')$$, :X, :X),
  '23505', '[채팅] 같은 client_msg_id 재전송은 한 번만 저장(재연결 중복 방지)');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
insert into public.messages (request_id, offer_id, content)
select :X, (select id from public.offers where request_id = :X and company_id = auth.uid()), 'm' || g from generate_series(1, 29) g;
select t.expect_error(format($$insert into public.messages (request_id, offer_id, content) values (%L, (select id from public.offers where request_id = %L and company_id = auth.uid()), 'spam')$$, :X, :X),
  '54000', '[도배 방지] 1분 30개 초과 전송 차단');
rollback;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.eq((select count(*) from public.messages), 0::bigint, '[채팅] 외부 회원은 어떤 대화도 조회 불가(실시간 구독도 같은 정책)');
select t.expect_error(format($$select public.mark_chat_read(%L, null)$$, :X), '42501', '[읽음] 참여하지 않은 방 읽음 처리 불가');
rollback;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.eq((select count(*) from public.messages where request_id = :X and offer_id is null), 1::bigint, '[보존] 기존 문의 메시지(offer_id null) 그대로 조회');
select t.ok((select unread from public.chat_rooms_state() where request_id = :X and offer_id = (select id from public.offers where request_id = :X and company_id = :B1)) = 1,
  '[안 읽은 수] 업체1 방 안 읽은 메시지 1');
select public.mark_chat_read(:X, (select id from public.offers where request_id = :X and company_id = :B1));
select t.eq((select unread from public.chat_rooms_state() where request_id = :X and offer_id = (select id from public.offers where request_id = :X and company_id = :B1)), 0,
  '[안 읽은 수] 읽음 처리 후 0');
select public.block_chat_user(:B1);
select t.ok(public.report_chat(:X, (select id from public.offers where request_id = :X and company_id = :B1), :B1, now(), '부적절한 연락처 요구') > 0, '[신고] 참여자 신고 접수');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.ok((select other_last_read_at is not null from public.chat_rooms_state() where request_id = :X), '[읽음 표시] 상대(의뢰인)가 읽은 시각 확인');
select t.expect_error(format($$insert into public.messages (request_id, offer_id, content) values (%L, (select id from public.offers where request_id = %L and company_id = auth.uid()), '차단 후')$$, :X, :X),
  '42501', '[차단] 의뢰인이 차단한 업체는 전송 불가');
commit;
select t.ok(exists (select 1 from public.notifications where user_id = :C and kind = 'chat' and request_id = :X), '[알림] 새 메시지 → 상대방 알림');
select t.eq((select max(c) from (select split_part(idempotency_key, ':', 3) room, count(*) c from public.notification_outbox
  where user_id = :C and idempotency_key like 'chat:%' group by 1) x), 1::bigint, '[도배 방지] 같은 방 연속 메시지는 방마다 10분에 푸시 1번');

-- 관리자: 문의 방은 참여, 다른 방은 목적 기록 후 30분만
select id as o1 from public.offers where request_id = :X and company_id = :B1 \gset
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq((select count(*) from public.messages where request_id = :X and offer_id is null), 1::bigint, '[관리자] 의뢰인↔관리자 방 조회');
select t.eq((select count(*) from public.messages where request_id = :X and offer_id is not null), 0::bigint, '[관리자] 열람 목적 없이 업체 방 조회 불가');
select t.expect_error(format($$select public.admin_open_chat(%L, %L, '확인')$$, :X, :'o1'), '22023', '[관리자] 열람 목적 5자 미만 거부');
select public.admin_open_chat(:X, :'o1', '신고 접수 건 확인');
select t.ok((select count(*) >= 1 from public.messages where request_id = :X and offer_id = :'o1'), '[관리자] 목적 기록 후 해당 방만 열람');
select t.ok(exists (select 1 from public.admin_audit_log where action = 'chat_open'), '[관리자] 열람 감사 로그');
commit;
select t.expect_error($$delete from public.chat_admin_access$$, '42501', '[관리자] 열람 기록 삭제 불가');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error(format($$select public.admin_open_chat(%L, null, '몰래 보기 시도')$$, :X), '42501', '[관리자] 일반 회원은 열람 권한 요청 불가');
rollback;

-- ---------- 발송 대기열: 재시도·중복 없음 ----------
begin;
set local role service_role;
create temp table batch on commit drop as select * from public.claim_notification_batch(500);
select t.ok((select count(*) > 0 from batch), '[발송] 대기 중 알림 가져감');
select t.eq((select count(*) from public.claim_notification_batch(500)), 0::bigint, '[발송] 가져간 알림은 다시 안 가져감(중복 발송 방지)');
select t.eq(public.finish_notification((select min(id) from batch), false, 'fake 503'), 'failed', '[발송] 실패 → 재시도 대기');
select t.ok((select next_attempt_at > now() from public.notification_outbox where id = (select min(id) from batch)), '[발송] 재시도는 시간 간격 두고');
select t.eq(public.finish_notification((select max(id) from batch), true), 'sent', '[발송] 성공 기록');
commit;
update public.notification_outbox set attempts = 6, next_attempt_at = now() where id = (select min(id) from public.notification_outbox where status = 'failed');
begin;
set local role service_role;
select t.eq(public.finish_notification((select id from public.claim_notification_batch(1)), false, 'fake 503'), 'dead', '[발송] 6회 실패 → 실패 확정(dead), 관리자 화면 표시');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_retry_notification((select id from public.notification_outbox where status = 'dead' limit 1)), 'queued', '[발송] 관리자 재시도');
commit;

-- ---------- 응답 없는 요청 재알림 ----------
update public.work_requests set created_at = now() - interval '40 minutes' where id = :XN;
begin;
set local role service_role;
select t.ok(public.enqueue_delay_alerts() >= 1, '[재알림] 30분 응답 없는 요청 관리자 재알림');
select t.eq(public.enqueue_delay_alerts(), 0, '[재알림] 같은 시점 재알림은 한 번만');
commit;

-- ---------- 운영 대시보드 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error($$select public.admin_dashboard_summary(current_date, current_date)$$, '42501', '[대시보드] 일반 회원 집계 조회 불가');
select t.expect_error($$select * from public.admin_request_timeline('60000000-0000-0000-0000-000000000001')$$, '42501', '[대시보드] 일반 회원 타임라인 조회 불가');
rollback;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
create temp table dash on commit drop as select public.admin_dashboard_summary((now() at time zone 'Asia/Seoul')::date - 1, (now() at time zone 'Asia/Seoul')::date) d;
select t.eq((select (d -> 'requests' ->> 'total')::int from dash), (select count(*)::int from public.work_requests where created_at >= now() - interval '2 days'), '[대시보드] 요청 수 = 실제 DB 건수');
select t.ok((select (d -> 'payments' ->> 'test_payment_count')::int > 0 and (d -> 'payments' ->> 'gross_volume')::int = 0 from dash), '[대시보드] 테스트 결제는 거래액에서 제외하고 따로 셈');
select t.eq((select (d -> 'payments' ->> 'live_enabled')::boolean from dash), false, '[대시보드] 실결제 미연동 상태 표시');
select t.ok((select (d -> 'notifications' ->> 'pending')::int >= 0 and d -> 'chat_reports_open' is not null from dash), '[대시보드] 발송·신고 현황 포함');
select t.eq((select count(*) from public.admin_dashboard_summary((now() at time zone 'Asia/Seoul')::date - 1, (now() at time zone 'Asia/Seoul')::date, '서울', 'demolition') d
              where (d -> 'requests' ->> 'total')::int = 1), 1::bigint, '[대시보드] 지역·공종 필터(서울·철거 = 1건)');
select t.ok(exists (select 1 from public.admin_list_requests((now() at time zone 'Asia/Seoul')::date - 1, (now() at time zone 'Asia/Seoul')::date, p_urgent => true) where id = :XN),
  '[대시보드] 지연(30분 무응답) 목록');
select t.ok(exists (select 1 from public.admin_list_requests((now() at time zone 'Asia/Seoul')::date - 1, (now() at time zone 'Asia/Seoul')::date, p_search => '마포') where id = :XO),
  '[대시보드] 지역 검색');
select t.ok((select array_agg(distinct kind) @> array['request_created', 'offer', 'notification'] from public.admin_request_timeline(:X)), '[대시보드] 요청별 타임라인');
select t.expect_error($$select public.admin_dashboard_summary(current_date, current_date - 1)$$, '22023', '[대시보드] 잘못된 기간 거부');
commit;
