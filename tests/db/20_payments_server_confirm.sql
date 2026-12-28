-- =====================================================================
-- 4. 서버에서 결제 금액 확정
-- 5. PortOne 서버 검증 후 원자적 매칭 확정 (DB 함수 부분)
-- =====================================================================
-- 고정 id: 의뢰 R1(정상 결제), R2(금액 미등록 견적), R3(실패 후 재확정), R4(선택 변경)
\set R1 '''10000000-0000-0000-0000-000000000001'''
\set R2 '''10000000-0000-0000-0000-000000000002'''
\set R3 '''10000000-0000-0000-0000-000000000003'''
\set R4 '''10000000-0000-0000-0000-000000000004'''

-- ---------- 의뢰 등록 (main.js 의 insert 그대로 + 테스트용 고정 id) ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.work_requests (id, user_id, request_type, payload, photo_urls) values
  (:R1, auth.uid(), 'demolition', '{"fields":{}}', '{}'),
  (:R2, auth.uid(), 'waste', '{"fields":{}}', '{}'),
  (:R3, auth.uid(), 'pipe', '{"fields":{}}', '{}'),
  (:R4, auth.uid(), 'electric', '{"fields":{}}', '{}');  -- 인력은 고정 인건비 방식이라 별도 테스트(40)
select t.eq((select status from public.work_requests where id = :R1), 'pending', '[회귀] 의뢰 등록 성공(pending)');
select t.expect_error($$insert into public.work_requests (user_id, request_type, status) values (auth.uid(), 'waste', 'matched')$$,
  '42501', '[차단] 의뢰를 처음부터 matched 로 등록');
commit;

-- ---------- 업체 견적 제출: 금액은 원 단위 정수 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
insert into public.offers (request_id, company_id, price, price_amount, available_date, note) values
  (:R1, auth.uid(), '850,000원', 850000, '목요일', '철거'),
  (:R2, auth.uid(), '85만원', null, '금요일', '옛 방식 견적(금액 숫자 없음)'),
  (:R3, auth.uid(), '300,000원', 300000, '월요일', ''),
  (:R4, auth.uid(), '170,000원', 170000, '화요일', '');
select t.expect_error($$insert into public.offers (request_id, company_id, price, price_amount) values ('10000000-0000-0000-0000-000000000001', auth.uid(), '85원', 85)$$,
  '23514', '[차단] 1,000원 미만 견적 금액');
select t.expect_error($$insert into public.offers (request_id, company_id, price, price_amount, status) values ('10000000-0000-0000-0000-000000000001', auth.uid(), 'x', 10000, 'selected')$$,
  '42501', '[차단] 업체가 견적을 selected 상태로 제출');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
insert into public.offers (request_id, company_id, price, price_amount) values
  (:R1, auth.uid(), '250,000원', 250000),
  (:R4, auth.uid(), '170,000원', 170000);
commit;

-- ---------- 의뢰인: 견적 선택 → 마감 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
update public.offers set status = 'selected' where request_id in (:R1, :R2, :R3);
update public.offers set status = 'selected' where request_id = :R4 and company_id = '00000000-0000-0000-0000-000000000001';
select t.eq((select count(*) from public.offers where request_id = :R1 and status = 'selected'), 2::bigint, '[회귀] 의뢰인 견적 선택 성공');
-- P2/P3: 결제 없이 바로 matched 로 바꾸기
select t.expect_error(format($$update public.work_requests set status = 'matched' where id = %L$$, :R1),
  '42501', '[차단] 의뢰인이 결제 없이 의뢰를 matched 로 변경');
select t.expect_error(format($$update public.work_requests set status = 'completed' where id = %L$$, :R1),
  '42501', '[차단] 의뢰인이 의뢰를 completed 로 변경');
update public.work_requests set status = 'payment_pending' where id in (:R1, :R2, :R3, :R4);
select t.eq((select status from public.work_requests where id = :R1), 'payment_pending', '[회귀] 모집 마감(payment_pending) 성공');
select t.expect_error(format($$update public.offers set status = 'pending' where request_id = %L$$, :R1),
  '42501', '[차단] 마감 후 견적 선택 변경');
select t.expect_error(format($$update public.work_requests set status = 'pending' where id = %L$$, :R1),
  '42501', '[차단] 마감된 의뢰를 다시 모집 중으로 되돌리기');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.expect_error(format($$update public.offers set price = '8,500,000원', price_amount = 8500000 where request_id = %L and company_id = auth.uid()$$, :R1),
  '42501', '[차단] 선택된 뒤 업체가 견적 금액 변경');
rollback;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000003';
insert into public.profiles (id, user_type) values (auth.uid(), 'company');
select t.expect_error(format($$insert into public.offers (request_id, company_id, price, price_amount) values (%L, auth.uid(), '1', 10000)$$, :R1),
  '42501', '[차단] 마감된 의뢰에 새 견적 제출');
commit;

-- REV-005: 결제 환경 기본값(disabled)에서는 결제 준비 자체가 막힌다 (운영 프로젝트 상태)
select t.eq(public.payment_environment(), 'disabled', '[격리] 결제 환경 기본값 = disabled');
select t.eq((public.payment_public_config() ->> 'enabled')::boolean, false, '[격리] disabled 면 화면 설정 enabled=false');
select t.ok(public.payment_public_config() -> 'channel_key' = 'null'::jsonb, '[격리] disabled 면 채널 키도 내려주지 않음');
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :R1),
  '55000', '[격리] 결제 환경 disabled 에서 결제 준비 차단 (LIVE OFF 만으로 TEST 결제 허용 안 함)');
rollback;
-- 환경만 test 이고 채널 설정이 비어 있어도 차단
insert into public.app_settings (key, value) values ('payment_environment', '"test"') on conflict (key) do update set value = excluded.value;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :R1),
  '55000', '[격리] 허용 채널(상점·채널 키·PG사) 미설정이면 결제 준비 차단');
rollback;
-- 이하 격리 테스트 환경(가짜 상점·채널 키)
select t.use_payment_env('test');

-- ---------- 4. 결제 준비: 금액은 서버가 계산 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :R1),
  '42501', '[차단] 다른 사람 의뢰로 결제 준비');
rollback;

begin;
set local role anon;
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :R1),
  '42501', '[차단] 비로그인 결제 준비');
rollback;

create temp table intents (label text, payment_id text, amount int);
grant all on intents to authenticated, service_role;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
-- 30분이 지난 결제 준비는 재사용하지 않으므로, 서로 다른 결제 3건을 만들기 위해 앞 건의 생성 시각을 1시간 전으로 옮김
insert into intents select 'A', payment_id, amount from public.create_payment_intent(:R1);
reset role; update public.payments set created_at = created_at - interval '1 hour'; set local role authenticated;
insert into intents select 'B', payment_id, amount from public.create_payment_intent(:R1);
reset role; update public.payments set created_at = created_at - interval '1 hour'; set local role authenticated;
insert into intents select 'C', payment_id, amount from public.create_payment_intent(:R1);
select t.eq((select amount from intents where label = 'A'), 1100000,
  '[서버 금액] 선택 견적 850,000 + 250,000 = 1,100,000원 (브라우저 계산 없음)');
select t.ok((select payment_id ~ '^pay-[0-9a-f]{32}$' from intents where label = 'A'), '[서버 금액] paymentId 형식 pay-<32자리>');
select t.eq((select count(*) from public.payments where request_id = :R1), 3::bigint, '[서버 금액] 의뢰인은 자기 결제 기록 조회 가능');
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :R2),
  '22023', '[서버 금액] 금액(숫자)이 없는 옛 견적("85만원")은 결제 시작 거부');
select t.expect_error($$insert into public.payments (payment_id, request_id, user_id, amount, offer_ids, order_name)
                       values ('pay-x', '10000000-0000-0000-0000-000000000001', auth.uid(), 100, '{}', 'x')$$,
  '42501', '[차단] 브라우저가 payments 직접 기록');
select t.expect_error($$update public.payments set amount = 100$$,
  '42501', '[차단] 브라우저가 결제 금액 수정');
select t.expect_error($$select public.confirm_payment_match((select payment_id from intents where label='A'), 1100000, 'KRW', 'tx', 'PAID', t.pg((select payment_id from intents where label='A')))$$,
  '42501', '[차단] 브라우저가 결제 확정 함수 직접 호출');
select t.expect_error($$select public.mark_payment_failed((select payment_id from intents where label='A'), 'FAILED', null, t.pg((select payment_id from intents where label='A')))$$,
  '42501', '[차단] 브라우저가 결제 실패 함수 직접 호출');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.eq((select count(*) from public.payments), 0::bigint, '[차단] 다른 회원의 결제 기록은 안 보임');
rollback;

-- ---------- 5. 서버 검증 후 원자적 확정 (service_role = Edge Function) ----------
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from intents where label='A'), 1100, 'KRW', 'tx-a', 'PAID', t.pg((select payment_id from intents where label='A'))),
  'amount_mismatch', '[검증] PortOne 실제 결제 금액이 다르면(1,100원) 확정 거부');
select t.eq((select status from public.work_requests where id = :R1), 'payment_pending', '[검증] 금액 불일치 시 의뢰는 매칭되지 않음');
select t.eq(public.confirm_payment_match((select payment_id from intents where label='B'), 1100000, 'USD', 'tx-b', 'PAID', t.pg((select payment_id from intents where label='B'))),
  'amount_mismatch', '[검증] 통화가 KRW 가 아니면 확정 거부');
select t.eq(public.confirm_payment_match((select payment_id from intents where label='C'), 1100000, 'KRW', 'tx-c', 'PAID', t.pg((select payment_id from intents where label='C'))),
  'matched', '[검증] 금액·통화 일치 → 매칭 확정');
select t.eq((select status from public.work_requests where id = :R1), 'matched', '[검증] 의뢰 상태 matched');
select t.eq((select status from public.payments where payment_id = (select payment_id from intents where label='C')), 'paid', '[검증] 결제 상태 paid');
select t.eq(public.confirm_payment_match((select payment_id from intents where label='C'), 1100000, 'KRW', 'tx-c', 'PAID', t.pg((select payment_id from intents where label='C'))),
  'already_paid', '[멱등] 같은 paymentId 재확정 → already_paid (브라우저 복귀 + 웹훅 중복)');
select t.eq((select count(*) from public.payments where request_id = :R1 and status = 'paid'), 1::bigint, '[멱등] 확정 결제는 1건뿐');
select t.eq(public.confirm_payment_match('pay-does-not-exist', 1000, 'KRW', 'tx', 'PAID', t.pg('pay-does-not-exist')), 'not_found', '[검증] 모르는 paymentId → not_found');
select t.eq(public.mark_payment_failed('pay-does-not-exist', 'FAILED', null, t.pg('pay-does-not-exist')), 'not_found', '[검증] 모르는 paymentId 실패 처리 → not_found');
select t.eq(public.mark_payment_failed((select payment_id from intents where label='C'), 'CANCELLED', null, t.pg((select payment_id from intents where label='C'))), 'unchanged',
  '[검증] 확정된 결제는 실패 처리로 덮어쓰지 않음');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :R1),
  '22023', '[중복 방지] 매칭 확정된 의뢰는 다시 결제 준비 불가');
select t.expect_error(format($$update public.work_requests set status = 'cancelled' where id = %L$$, :R1),
  '42501', '[차단] 결제 확정된 의뢰를 의뢰인이 취소 상태로 변경');
commit;

-- 이중 결제: R3 에서 결제 준비 2건 → 둘 다 PortOne 에서 PAID 가 된 경우
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into intents select 'R3-1', payment_id, amount from public.create_payment_intent(:R3);
reset role; update public.payments set created_at = created_at - interval '1 hour'; set local role authenticated;
insert into intents select 'R3-2', payment_id, amount from public.create_payment_intent(:R3);
commit;

begin;
set local role service_role;
select t.eq(public.mark_payment_failed((select payment_id from intents where label='R3-1'), 'FAILED', '카드 한도 초과', t.pg((select payment_id from intents where label='R3-1'))),
  'marked', '[실패] 결제 실패 기록');
select t.eq((select status from public.payments where payment_id = (select payment_id from intents where label='R3-1')), 'failed', '[실패] 상태 failed');
select t.eq((select status from public.work_requests where id = :R3), 'payment_pending', '[실패] 실패 시 의뢰는 결제 대기 유지');
select t.eq(public.confirm_payment_match((select payment_id from intents where label='R3-1'), 300000, 'KRW', 'tx-r3-1', 'PAID', t.pg((select payment_id from intents where label='R3-1'))),
  'matched', '[실패→재확인] 나중에 PortOne 이 PAID 로 확인되면 확정');
select t.eq(public.confirm_payment_match((select payment_id from intents where label='R3-2'), 300000, 'KRW', 'tx-r3-2', 'PAID', t.pg((select payment_id from intents where label='R3-2'))),
  'duplicate_paid', '[이중 결제] 같은 의뢰의 두 번째 결제는 확정하지 않고 duplicate_paid(환불 대상) 표시');
select t.eq((select count(*) from public.payments where request_id = :R3 and status = 'paid'), 1::bigint, '[이중 결제] 확정 결제 1건 유지');
commit;

-- 결제 준비 뒤 선택 견적이 바뀐 경우(관리자 조작 등) → 자동 확정하지 않음
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into intents select 'R4', payment_id, amount from public.create_payment_intent(:R4);
select t.eq((select amount from intents where label = 'R4'), 170000, '[서버 금액] R4 팀 공사 견적 170,000 (의뢰자 수수료 없음)');
commit;
update public.offers set status = 'selected' where request_id = :R4;   -- postgres(관리자 SQL) 로 선택 추가
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from intents where label='R4'), 170000, 'KRW', 'tx-r4', 'PAID', t.pg((select payment_id from intents where label='R4'))),
  'needs_review', '[검증] 결제 준비 후 선택 견적이 바뀌면 needs_review (자동 확정 안 함)');
select t.eq((select status from public.work_requests where id = :R4), 'payment_pending', '[검증] needs_review 시 의뢰 미확정');
commit;

-- ---------- 관리자 경로 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
update public.work_requests set status = 'completed' where id = :R1;
select t.eq((select status from public.work_requests where id = :R1), 'completed', '[관리자] 관리자 화면에서 의뢰 상태 변경 가능');
select t.ok((select count(*) from public.payments) = 6, '[관리자] 관리자는 모든 결제 기록 조회 가능');
rollback;
