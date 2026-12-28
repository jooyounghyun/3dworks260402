-- =====================================================================
-- 2차: 수수료 정책 버전 · 서버 정산 금액 · 중복 결제 방지 ·
--      작업 완료 / 분쟁 / 환불 / 정산 상태 · 지급 잠금 · 관리자 기능
-- =====================================================================
\set M1 '''30000000-0000-0000-0000-000000000001'''
\set M2 '''30000000-0000-0000-0000-000000000002'''
\set M3 '''30000000-0000-0000-0000-000000000003'''
\set T1 '''30000000-0000-0000-0000-000000000011'''
\set T2 '''30000000-0000-0000-0000-000000000012'''
\set W1 '''00000000-0000-0000-0000-000000000001'''
\set W2 '''00000000-0000-0000-0000-000000000002'''

-- ---------- 정책 버전 ----------
select t.use_payment_env('test');  -- REV-005 격리 테스트 환경
select t.eq((select count(*) from public.fee_policies where version = 'v1-2026-12-16'), 2::bigint, '[정책] 개인 작업자·팀 공사 정책 v1 등록');
select t.eq((public.active_fee_policy('manpower')).params ->> 'business_fee_per_worker_day', '10000', '[정책] 사업자 수수료 1인 1일 10,000원');
select t.eq((public.active_fee_policy('manpower')).params ->> 'worker_fee_rate_bp', '1000', '[정책] 작업자 수수료 10%');
select t.eq(public.calc_team_contractor_fee(2000000,  (public.active_fee_policy('team')).params), 160000::bigint, '[팀 수수료] 200만원 → 8% = 160,000');
select t.eq(public.calc_team_contractor_fee(2000001,  (public.active_fee_policy('team')).params), 120000::bigint, '[팀 수수료] 200만원 초과 → 6% (원 미만 버림)');
select t.eq(public.calc_team_contractor_fee(10000000, (public.active_fee_policy('team')).params), 600000::bigint, '[팀 수수료] 1,000만원 → 6% = 600,000');
select t.eq(public.calc_team_contractor_fee(10000001, (public.active_fee_policy('team')).params), 450000::bigint, '[팀 수수료] 1,000만원 초과 → 4.5% (원 미만 버림)');
select t.eq(public.calc_manpower_worker_fee(130000, (public.active_fee_policy('manpower')).params), 13000::bigint, '[작업자 수수료] 인건비 130,000 → 13,000');
select t.expect_error($$update public.fee_policies set params = '{}'::jsonb$$, '42501', '[정책] 등록된 정책은 수정 불가(관리자 SQL 포함)');
select t.expect_error($$delete from public.fee_policies$$, '42501', '[정책] 등록된 정책은 삭제 불가');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.ok((select count(*) from public.fee_policies) >= 2, '[정책] 일반 회원도 정책 조회 가능(공개 정보)');
select t.expect_error($$insert into public.fee_policies (service_kind, version, params, effective_from) values ('team','x','{}', now())$$,
  '42501', '[정책] 일반 회원은 정책 등록 불가');
select t.expect_error($$select public.admin_create_fee_policy('manpower','v-hack','{"business_fee_per_worker_day":0,"worker_fee_rate_bp":0}', now() + interval '1 day')$$,
  '42501', '[정책] 일반 회원은 관리자 정책 등록 RPC 불가');
select t.expect_error($$update public.app_settings set value = 'true' where key = 'payouts_enabled'$$,
  '42501', '[지급 잠금] 일반 회원은 지급 스위치 변경 불가');
rollback;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.expect_error($$select public.admin_create_fee_policy('manpower','v-past','{"business_fee_per_worker_day":12000,"worker_fee_rate_bp":1000}', now() - interval '1 day')$$,
  '22023', '[정책] 소급 적용 거부');
select t.expect_error($$select public.admin_create_fee_policy('team','v-bad','{"customer_fee":0,"contractor_fee_tiers":[{"up_to":5000000,"rate_bp":500},{"up_to":1000000,"rate_bp":400},{"up_to":null,"rate_bp":300}]}', now() + interval '1 day')$$,
  '22023', '[정책] 구간 순서가 잘못된 팀 정책 거부');
select t.expect_error($$select public.admin_create_fee_policy('team','v-fee','{"customer_fee":5000,"contractor_fee_tiers":[{"up_to":null,"rate_bp":300}]}', now() + interval '1 day')$$,
  '22023', '[정책] 의뢰자 수수료가 있는 팀 정책 거부(대표 정책: 의뢰자 수수료 없음)');
select t.ok(public.admin_create_fee_policy('manpower','v2-future','{"business_fee_per_worker_day":12000,"worker_fee_rate_bp":1000}', now() + interval '30 days', '테스트용 미래 정책') > 0,
  '[정책] 관리자가 미래 시작 정책 v2 등록');
commit;
select t.eq((public.active_fee_policy('manpower')).version, 'v1-2026-12-16', '[정책] 시작 전인 v2 는 아직 적용 안 됨');
select t.eq((public.active_fee_policy('manpower', now() + interval '31 days')).version, 'v2-future', '[정책] 시작 시각이 지나면 v2 적용');
select t.ok(exists (select 1 from public.admin_audit_log where action = 'create_fee_policy'), '[정책] 정책 등록이 감사 로그에 기록됨');

-- ---------- 의뢰·견적 준비 ----------
create temp table it2 (label text, payment_id text, amount int, order_name text, breakdown jsonb);
grant all on it2 to authenticated, service_role;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.work_requests (id, user_id, request_type, payload) values
  (:M1, auth.uid(), 'manpower', '{"fields":{"manpowerWorkDays":"3","manpowerTimeSlot":"종일"}}'),
  (:M2, auth.uid(), 'manpower', '{"fields":{"manpowerWorkDays":"1","manpowerTimeSlot":"오전 반일"}}'),
  (:M3, auth.uid(), 'manpower', '{"fields":{"manpowerWorkDays":"0"}}'),
  (:T1, auth.uid(), 'demolition', '{"fields":{}}'),
  (:T2, auth.uid(), 'waste', '{"fields":{}}');
-- 인력: 사업자가 단가표 기준으로 공고 등록(서버가 1인 1일 인건비 확정)
select t.eq((public.upsert_manpower_posting(:M1, '종일', null, null, 3, '[{"key":"보통인력/일반인부/현장 청소정리 및 잡일","count":2}]') ->> 'labor_total')::int, 900000,
  '[고정 인건비] M1 공고: 150,000 × 2명 × 3일 = 900,000');
select t.eq((public.upsert_manpower_posting(:M2, '오전 반일', null, null, 1, '[{"key":"보통인력/일반인부/현장 청소정리 및 잡일","count":1}]') -> 'items' -> 0 ->> 'labor_wage')::int, 98000,
  '[고정 인건비] M2 오전 반일: 150,000 × 65% = 97,500 → 1,000원 단위 반올림 98,000');
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 0, '[{"key":"보통인력/일반인부/현장 청소정리 및 잡일","count":1}]')$$, :M3),
  '22023', '[고정 인건비] 작업 일수 0 공고 거부');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
insert into public.offers (request_id, company_id, price, price_amount) values
  (:M1, auth.uid(), '150,000원', 150000), (:M2, auth.uid(), '85,000원', 85000),
  (:T1, auth.uid(), '3,000,000원', 3000000), (:T2, auth.uid(), '1,500,000원', 1500000);
select t.ok((select bool_and(price_amount is null and price is null) from public.offers where request_id in (:M1, :M2)),
  '[고정 인건비] 작업자가 보낸 금액은 서버가 버림(지원에는 금액 없음)');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
insert into public.offers (request_id, company_id, price, price_amount) values (:M1, auth.uid(), '130,000원', 130000);
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
update public.offers set status = 'selected' where request_id in (:M1, :M2, :T1, :T2);
update public.work_requests set status = 'payment_pending' where id in (:M1, :M2, :T1, :T2);

-- ---------- 서버 금액 계산 ----------
insert into it2 select 'M1', * from public.create_payment_intent(:M1);
select t.eq((select amount from it2 where label='M1'), 960000,
  '[개인 작업자] 결제액 = 공고 인건비 150,000×2명×3일 900,000 + 사업자 수수료 2명×3일×10,000 60,000 = 960,000');
select t.eq((select (breakdown->>'business_fee')::int from it2 where label='M1'), 60000, '[개인 작업자] 사업자 수수료 60,000');
select t.eq((select (breakdown->>'payee_fee_total')::int from it2 where label='M1'), 0, '[수수료 잠금] 작업자 수수료 10% 는 승인 전 실제 차감 0');
select t.eq((select (breakdown->>'payee_fee_preview_total')::int from it2 where label='M1'), 90000, '[수수료 잠금] 승인 시 적용될 10% 미리보기 90,000 기록');
select t.ok((select bool_and(l->>'payout_amount' = '450000') from it2, jsonb_array_elements(breakdown->'lines') l where label='M1'),
  '[개인 작업자] 작업자별 정산 예정 = 공고 인건비 150,000 × 3일 = 450,000 (수수료 잠금)');
select t.eq((select breakdown->>'policy_version' from it2 where label='M1'), 'v1-2026-12-16', '[정책 고정] 결제에 정책 버전 기록');
insert into it2 select 'M1-again', * from public.create_payment_intent(:M1);
select t.eq((select payment_id from it2 where label='M1-again'), (select payment_id from it2 where label='M1'),
  '[중복 방지] 30분 안에 다시 결제하기 → 같은 paymentId 재사용');
select t.eq((select count(*) from public.payments where request_id = :M1), 1::bigint, '[중복 방지] 결제 준비 1건만 생성');
insert into it2 select 'M2', * from public.create_payment_intent(:M2);
select t.eq((select amount from it2 where label='M2'), 108000, '[개인 작업자] 반일도 사업자 수수료 동일: 98,000 + 10,000 = 108,000');
insert into it2 select 'T1', * from public.create_payment_intent(:T1);
select t.eq((select amount from it2 where label='T1'), 3000000, '[팀 공사] 결제액 = 공사대금 전액 3,000,000 (의뢰자 수수료 없음)');
select t.eq((select (breakdown->>'payee_fee_total')::int from it2 where label='T1'), 180000, '[팀 공사] 시공팀 수수료 6% = 180,000');
insert into it2 select 'T2', * from public.create_payment_intent(:T2);
select t.eq((select (breakdown->>'payee_fee_total')::int from it2 where label='T2'), 120000, '[팀 공사] 150만원 → 8% = 120,000');
commit;

-- 정책이 바뀌어도(미래 v2 시작) 이미 만든 결제는 v1 기준 유지
select t.eq((select fp.version from public.payments p join public.fee_policies fp on fp.id = p.fee_policy_id
              where p.request_id = :M1), 'v1-2026-12-16', '[정책 고정] 결제별 적용 정책 id 저장');

-- ---------- 결제 확정 → 정산 예정 ----------
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from it2 where label='M1'), 960000, 'KRW', 'tx-m1', 'PAID', t.pg((select payment_id from it2 where label='M1'))), 'matched', '[확정] M1 매칭 확정');
select t.eq(public.confirm_payment_match((select payment_id from it2 where label='T1'), 3000000, 'KRW', 'tx-t1', 'PAID', t.pg((select payment_id from it2 where label='T1'))), 'matched', '[확정] T1 매칭 확정');
select t.eq(public.confirm_payment_match((select payment_id from it2 where label='T2'), 1500000, 'KRW', 'tx-t2', 'PAID', t.pg((select payment_id from it2 where label='T2'))), 'matched', '[확정] T2 매칭 확정');
select t.eq(public.confirm_payment_match((select payment_id from it2 where label='M1'), 960000, 'KRW', 'tx-m1', 'PAID', t.pg((select payment_id from it2 where label='M1'))), 'already_paid', '[멱등] 재확정해도');
commit;
select t.eq((select count(*) from public.settlements where request_id = :M1 and status = 'scheduled'), 2::bigint, '[정산] M1 작업자 2명 정산 예정(scheduled) 생성, 재확정해도 중복 없음');
select t.eq((select sum(payout_amount) from public.settlements where request_id = :M1), 900000::bigint, '[정산] M1 지급 예정 합 900,000 (작업자 수수료 잠금)');
select t.eq((select payout_amount from public.settlements where request_id = :T1), 2820000, '[정산] T1 시공팀 지급 예정 2,820,000');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
select t.ok((select count(*) > 0 and bool_and(payee_id = auth.uid()) from public.settlements), '[정산 조회] 작업자는 자기 정산만 조회(다른 작업자 정산 안 보임)');
select t.expect_error($$update public.settlements set payout_amount = 9999999$$, '42501', '[정산] 작업자가 정산액 수정 불가');
rollback;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.eq((select count(*) from public.settlements), 0::bigint, '[정산 조회] 의뢰인은 작업자 정산 내역을 볼 수 없음');
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :M1), '22023', '[중복 방지] 확정된 의뢰는 다시 결제 불가');
select t.expect_error(format($$update public.work_requests set status = 'completed' where id = %L$$, :M1), '42501', '[상태] 의뢰인이 직접 작업 완료 처리 불가');
select t.expect_error(format($$update public.work_requests set status = 'cancelled' where id = %L$$, :M1), '42501', '[상태] 결제 확정 후 의뢰인 직접 취소 불가');
select t.expect_error(format($$select public.admin_mark_work_completed(%L)$$, :M1), '42501', '[관리자] 일반 회원은 작업 완료 RPC 불가');
select t.expect_error($$select public.admin_request_refund('x', 'y')$$, '42501', '[관리자] 일반 회원은 환불 요청 RPC 불가');
rollback;

-- ---------- 관리자: 분쟁 → 해결 → 완료, 지급 잠금 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_open_dispute(:M1, '작업자 1명 미출근 주장'), 'disputed', '[분쟁] 관리자 분쟁 등록');
select t.eq((select count(*) from public.settlements where request_id = :M1 and status = 'on_hold'), 2::bigint, '[분쟁] 정산 보류(on_hold)');
select t.expect_error(format($$select public.admin_mark_work_completed(%L)$$, :M1), '22023', '[분쟁] 분쟁 중에는 작업 완료 처리 불가');
select t.eq(public.admin_resolve_dispute(:M1, 'completed', '출근 확인됨'), 'completed', '[분쟁] 분쟁 종료 → 작업 완료');
select t.eq((select count(*) from public.settlements where request_id = :M1 and status = 'ready'), 2::bigint, '[정산] 작업 완료 → 지급 대기(ready)');
select t.expect_error(format($$select public.admin_record_payout(%L, 'BANK-1')$$, (select id from public.settlements where request_id = :M1 limit 1)),
  '42501', '[지급 잠금] 별도 승인 전 지급 기록 비활성화');
select t.eq(public.admin_mark_work_completed(:T2), 'completed', '[완료] T2 작업 완료');
select t.expect_error(format($$update public.work_requests set status = 'cancelled' where id = %L$$, :T1),
  '42501', '[상태] 관리자도 결제 확정 의뢰를 환불 없이 취소 불가');
commit;

-- 지급 스위치를 켜면(승인 후 service_role/SQL) 기록 가능한지만 확인하고 되돌림
begin;
update public.app_settings set value = 'true' where key = 'payouts_enabled';
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_record_payout((select id from public.settlements where request_id = :M1 order by payout_amount desc limit 1), 'BANK-1'),
  'paid_out', '[지급 잠금] 승인 후 스위치를 켜면 지급 기록 가능 (테스트 후 롤백)');
rollback;
select t.eq((select value from public.app_settings where key = 'payouts_enabled'), 'false'::jsonb, '[지급 잠금] 기본값 꺼짐 유지');

-- ---------- 환불 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.expect_error($$select public.admin_request_refund((select payment_id from public.payments where request_id = '30000000-0000-0000-0000-000000000011'), '')$$,
  '22023', '[환불] 사유 없으면 거부');
select t.eq(public.admin_request_refund((select payment_id from it2 where label='T1'), '고객 요청 취소'), 'refund_pending', '[환불] 관리자 환불 요청');
select t.eq((select status from public.settlements where request_id = :T1), 'on_hold', '[환불] 정산 보류');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select * from public.create_payment_intent(%L)$$, :T1), '22023', '[중복 방지] 환불 요청 중인 의뢰는 다시 결제 불가');
rollback;

begin;
set local role service_role;
select t.eq(public.record_pg_cancellation((select payment_id from it2 where label='T1'), 'CANCELLED', 3000000, '고객 요청', t.pg((select payment_id from it2 where label='T1'))), 'refunded',
  '[환불] PortOne 전액 취소 확인 → refunded');
select t.eq(public.record_pg_cancellation((select payment_id from it2 where label='T1'), 'CANCELLED', 3000000, null, t.pg((select payment_id from it2 where label='T1'))), 'already_refunded', '[환불] 중복 기록 방지');
commit;
select t.eq((select status from public.settlements where request_id = :T1), 'cancelled', '[환불] 정산 취소');
select t.eq((select status from public.work_requests where id = :T1), 'cancelled', '[환불] 의뢰 취소');

-- 환불 요청 철회, 부분 환불(T2: 작업 완료 상태)
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_request_refund((select payment_id from it2 where label='T2'), '확인 중'), 'refund_pending', '[환불] T2 환불 요청');
select t.eq(public.admin_withdraw_refund((select payment_id from it2 where label='T2'), '고객 철회'), 'paid', '[환불] 환불 요청 철회 → paid');
select t.eq((select status from public.settlements where request_id = :T2), 'ready', '[환불] 철회 후 정산 지급 대기 복귀(작업 완료 상태)');
commit;
begin;
set local role service_role;
select t.eq(public.record_pg_cancellation((select payment_id from it2 where label='T2'), 'PARTIAL_CANCELLED', 500000, null, t.pg((select payment_id from it2 where label='T2'))), 'partially_refunded',
  '[부분 환불] PortOne 부분 취소 확인');
commit;
select t.eq((select status from public.settlements where request_id = :T2), 'on_hold', '[부분 환불] 정산 보류(재산정 필요)');

-- 결제 전(ready) 취소는 단순 취소
begin;
set local role service_role;
select t.eq(public.record_pg_cancellation((select payment_id from it2 where label='M2'), 'CANCELLED', 0, null, t.pg((select payment_id from it2 where label='M2'))), 'cancelled', '[취소] 결제 전 취소 → cancelled');
commit;
select t.ok((select count(*) from public.admin_audit_log where action in ('open_dispute','resolve_dispute','request_refund','withdraw_refund','mark_work_completed')) >= 5,
  '[관리자] 결제·정산 관리 작업이 감사 로그에 기록됨');
