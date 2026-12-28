-- =====================================================================
-- REV-002: 결제수단 허용·가상계좌 상태·늦은/중복 웹훅·만료 뒤 입금·채널 검증·환불·정산 원장·지급 잠금
-- =====================================================================
\set V1 '''50000000-0000-0000-0000-000000000001'''
\set V2 '''50000000-0000-0000-0000-000000000002'''
\set V3 '''50000000-0000-0000-0000-000000000003'''
select t.use_payment_env('test');  -- REV-005 격리 테스트 환경
create temp table pv (label text, payment_id text, amount int);
grant all on pv to authenticated, service_role;

-- 테스트 동안만 카드·계좌이체·가상계좌 허용 (운영 기본값은 카드만)
update public.app_settings set value = '["CARD","TRANSFER","VIRTUAL_ACCOUNT"]' where key = 'payment_methods_enabled';

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.work_requests (id, user_id, request_type, payload) values
  (:V1, auth.uid(), 'demolition', '{"fields":{}}'), (:V2, auth.uid(), 'waste', '{"fields":{}}'), (:V3, auth.uid(), 'pipe', '{"fields":{}}');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000003';
insert into public.offers (request_id, company_id, price, price_amount) values
  (:V1, auth.uid(), '500,000원', 500000), (:V2, auth.uid(), '400,000원', 400000), (:V3, auth.uid(), '300,000원', 300000);
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
update public.offers set status = 'selected' where request_id in (:V1, :V2, :V3);
update public.work_requests set status = 'payment_pending' where id in (:V1, :V2, :V3);
select t.eq((public.payment_public_config() -> 'methods') ? 'VIRTUAL_ACCOUNT', true, '[설정] 화면용 결제 설정에 허용 수단 표시');
select t.eq((public.payment_public_config() ->> 'live')::boolean, false, '[설정] 격리 테스트 환경: 실결제 아님');
select t.eq(public.payment_public_config() ->> 'environment', 'test', '[설정] 화면 설정에 결제 환경(test) 표시');
insert into pv select 'V1', payment_id, amount from public.create_payment_intent(:V1, 'virtual_account');
insert into pv select 'V2', payment_id, amount from public.create_payment_intent(:V2, 'VIRTUAL_ACCOUNT');
insert into pv select 'V3', payment_id, amount from public.create_payment_intent(:V3, 'TRANSFER');
select t.eq((select pay_method from public.payments where payment_id = (select payment_id from pv where label = 'V1')), 'VIRTUAL_ACCOUNT', '[결제수단] 가상계좌 결제 준비 기록');
commit;

-- ---------- 가상계좌: 발급 ≠ 결제 ----------
begin;
set local role service_role;
select t.eq(public.record_virtual_account_issued((select payment_id from pv where label='V1'), 499000, 'KRW', t.pg((select payment_id from pv where label='V1'), jsonb_build_object('method', 'VIRTUAL_ACCOUNT', 'va_expires_at', now() + interval '1 day', 'va_bank', 'SHINHAN'::text))),
  'amount_mismatch', '[가상계좌] 발급 금액이 다르면 amount_mismatch');
rollback;
begin;
set local role service_role;
select t.eq(public.record_virtual_account_issued((select payment_id from pv where label='V1'), 500000, 'KRW', t.pg((select payment_id from pv where label='V1'), jsonb_build_object('method', 'VIRTUAL_ACCOUNT', 'va_expires_at', now() + interval '1 day', 'va_bank', 'SHINHAN'::text))),
  'issued', '[가상계좌] 발급 기록(입금 대기)');
select t.eq(public.record_virtual_account_issued((select payment_id from pv where label='V1'), 500000, 'KRW', t.pg((select payment_id from pv where label='V1'), jsonb_build_object('method', 'VIRTUAL_ACCOUNT', 'va_expires_at', now() + interval '1 day', 'va_bank', 'SHINHAN'::text))),
  'already_issued', '[가상계좌] 중복 발급 웹훅 무시');
select t.eq(public.record_virtual_account_issued((select payment_id from pv where label='V3'), 300000, 'KRW', t.pg((select payment_id from pv where label='V3'), jsonb_build_object('method', 'VIRTUAL_ACCOUNT', 'va_expires_at', now() + interval '1 day', 'va_bank', 'SHINHAN'::text))),
  'needs_review', '[가상계좌] 계좌이체 결제에 가상계좌 발급 신호 → 검토');
commit;
select t.eq((select status from public.work_requests where id = :V1), 'payment_pending', '[가상계좌] 발급만으로 매칭 확정 안 됨');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select * from public.create_payment_intent(%L, 'CARD')$$, :V1), '22023', '[가상계좌] 입금 대기 중에는 새 결제 준비 차단(이중 결제 방지)');
rollback;

begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from pv where label='V1'), 500000, 'KRW', 'tx-v1', 'PAID', t.pg((select payment_id from pv where label='V1'), '{"method": "VIRTUAL_ACCOUNT", "channel_type": "TEST"}')), 'matched', '[가상계좌] 입금(PAID) 확인 후 매칭 확정');
select t.eq(public.record_virtual_account_issued((select payment_id from pv where label='V1'), 500000, 'KRW', t.pg((select payment_id from pv where label='V1'), jsonb_build_object('method', 'VIRTUAL_ACCOUNT', 'va_expires_at', now() + interval '1 day', 'va_bank', 'SHINHAN'::text))),
  'already_paid', '[순서 뒤바뀜] 늦게 온 발급 웹훅이 결제 완료를 되돌리지 않음');
select t.eq(public.mark_payment_failed((select payment_id from pv where label='V1'), 'FAILED', 'late', t.pg((select payment_id from pv where label='V1'))), 'unchanged', '[순서 뒤바뀜] 늦게 온 실패 웹훅 무시');
commit;

-- 만료 → 만료 뒤 입금은 자동 매칭하지 않음
begin;
set local role service_role;
select t.eq(public.record_virtual_account_issued((select payment_id from pv where label='V2'), 400000, 'KRW', t.pg((select payment_id from pv where label='V2'), jsonb_build_object('method', 'VIRTUAL_ACCOUNT', 'va_expires_at', now() - interval '1 minute', 'va_bank', null::text))), 'issued', '[만료] V2 발급(기한 지난 상태로 가정)');
select t.ok(public.expire_virtual_accounts() >= 1, '[만료] 기한 지난 가상계좌 만료 처리');
select t.eq(public.confirm_payment_match((select payment_id from pv where label='V2'), 400000, 'KRW', 'tx-v2', 'PAID', t.pg((select payment_id from pv where label='V2'), '{"method": "VIRTUAL_ACCOUNT", "channel_type": "TEST"}')), 'needs_review', '[만료] 만료 뒤 입금 → 검토 대상(자동 매칭 안 함)');
commit;
select t.eq((select status from public.work_requests where id = :V2), 'payment_pending', '[만료] 만료 뒤 입금은 의뢰 미확정');

-- 결제수단·채널 불일치
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from pv where label='V3'), 300000, 'KRW', 'tx-v3', 'PAID', t.pg((select payment_id from pv where label='V3'), '{"method": "CARD", "channel_type": "TEST"}')), 'invalid_state', '[수단] 검토 중 건은 확정 안 됨');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into pv select 'V3b', payment_id, amount from public.create_payment_intent(:V3, 'TRANSFER');
insert into pv select 'V2b', payment_id, amount from public.create_payment_intent(:V2, 'CARD');
commit;
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from pv where label='V3b'), 300000, 'KRW', 'tx-v3b', 'PAID', t.pg((select payment_id from pv where label='V3b'), '{"method": "CARD", "channel_type": "TEST"}')), 'needs_review', '[수단] 계좌이체로 준비했는데 카드 결제로 확인 → 검토');
select t.eq(public.confirm_payment_match((select payment_id from pv where label='V2b'), 400000, 'KRW', 'tx-v2b', 'PAID', t.pg((select payment_id from pv where label='V2b'), '{"method": "CARD", "channel_type": "LIVE"}')), 'needs_review', '[채널] TEST 결제인데 LIVE 채널 결제로 확인 → 검토(실결제 차단)');
commit;

-- ---------- 환불: 요청 → 승인 → 처리(중복 방지) → 기록 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error(format($$select public.request_refund(%L, 1000, '남의 결제')$$, (select payment_id from pv where label='V1')), '42501', '[환불] 남의 결제 환불 요청 불가');
rollback;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select public.request_refund(%L, 600000, '초과')$$, (select payment_id from pv where label='V1')), '22023', '[환불] 결제액 초과 환불 요청 거부');
select t.expect_error(format($$select public.request_refund(%L, 1000, '')$$, (select payment_id from pv where label='V1')), '22023', '[환불] 사유 없으면 거부');
select t.ok(public.request_refund((select payment_id from pv where label='V1'), 200000, '작업 범위 축소') is not null, '[환불] 의뢰인 부분 환불 요청');
select t.expect_error(format($$select public.request_refund(%L, 1000, '또 요청')$$, (select payment_id from pv where label='V1')), '22023', '[환불] 진행 중 요청이 있으면 중복 요청 차단');
select t.expect_error($$select public.admin_review_refund((select id from public.refund_requests limit 1), true)$$, '42501', '[환불] 의뢰인은 승인 불가');
commit;
select t.eq((select status from public.settlements where request_id = :V1), 'on_hold', '[환불] 요청 검토 중 정산 보류');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_review_refund((select id from public.refund_requests where request_id = '50000000-0000-0000-0000-000000000001'), true, '확인'), 'approved', '[환불] 관리자 승인');
commit;
select t.eq((select status from public.payments where payment_id = (select payment_id from pv where label='V1')), 'refund_pending', '[환불] 승인 → 결제 환불 진행');

begin;
set local role service_role;
select t.eq(public.claim_refund_for_processing((select id from public.refund_requests where request_id = :V1), '088', '1234') ->> 'result', 'claimed', '[환불 처리] 처리 시작');
select t.eq(public.claim_refund_for_processing((select id from public.refund_requests where request_id = :V1)) ->> 'result', 'in_progress', '[중복 방지] 처리 중 재요청 → 두 번 처리 안 함');
select t.eq(public.finish_refund_processing((select id from public.refund_requests where request_id = :V1), false, 'live', null, null, 'PG timeout'), 'failed', '[환불 실패] 실패 기록');
select t.eq(public.claim_refund_for_processing((select id from public.refund_requests where request_id = :V1)) ->> 'result', 'claimed', '[재시도] 실패 건 재처리');
select t.eq(public.finish_refund_processing((select id from public.refund_requests where request_id = :V1), true, 'live', 'PARTIAL_CANCELLED', 200000, null, t.pg((select p.payment_id from public.payments p join public.refund_requests r on r.payment_id = p.id where r.request_id = :V1 limit 1))), 'completed', '[환불] PortOne 부분 취소 확인 → 완료');
select t.eq(public.finish_refund_processing((select id from public.refund_requests where request_id = :V1), true, 'live', 'PARTIAL_CANCELLED', 200000, null, t.pg((select p.payment_id from public.payments p join public.refund_requests r on r.payment_id = p.id where r.request_id = :V1 limit 1))), 'already_completed', '[중복 방지] 완료 결과 재수신 무시');
commit;
select t.eq((select status || '/' || refunded_amount from public.payments where payment_id = (select payment_id from pv where label='V1')), 'partially_refunded/200000', '[환불] 결제 부분 환불 200,000 반영');
select t.eq((select refund_account_last4 from public.refund_requests where request_id = :V1), '1234', '[개인정보] 환불계좌는 끝 4자리만 저장');
select t.eq(public.refundable_amount((select id from public.payments where payment_id = (select payment_id from pv where label='V1'))), 300000, '[환불] 남은 환불 가능액 300,000');
select t.ok((select count(*) >= 5 from public.refund_events where refund_id = (select id from public.refund_requests where request_id = :V1)), '[감사] 환불 단계별 이력 기록');
select t.expect_error($$delete from public.refund_events$$, '42501', '[감사] 환불 이력 삭제 불가');

-- 부분 환불 뒤 정산 재산정 → 보류 해제
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_adjust_settlement((select id from public.settlements where request_id = :V1), 300000, '부분 환불 200,000 반영'), 276000,
  '[정산 조정] 300,000 − 팀 수수료 8% 24,000 = 276,000');
select t.eq(public.admin_release_settlement_hold((select id from public.settlements where request_id = :V1), '재산정 완료'), 'scheduled', '[정산] 보류 해제 → 지급 예정');
commit;
select t.ok((select array_agg(event order by id) @> array['created','status','adjusted'] from public.settlement_ledger where settlement_id = (select id from public.settlements where request_id = :V1)),
  '[원장] 정산 생성·상태·조정 이력이 원장에 남음');
select t.expect_error($$update public.settlement_ledger set payout_amount = 1$$, '42501', '[원장] 원장 수정 불가');

-- 모의 환불: 실제 돈이 움직이지 않으므로 결제 상태 유지
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select public.request_refund((select payment_id from pv where label='V1'), 50000, '모의 환불 테스트');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.expect_error($$select public.admin_review_refund((select id from public.refund_requests where status = 'requested'), false, '')$$, '22023', '[환불 거절] 거절 사유 필수');
select public.admin_review_refund((select id from public.refund_requests where status = 'requested'), true, '모의');
commit;
begin;
set local role service_role;
select public.claim_refund_for_processing((select id from public.refund_requests where status = 'approved'));
select t.eq(public.finish_refund_processing((select id from public.refund_requests where status = 'processing'), true, 'mock'), 'completed', '[모의] 모의 환불 완료');
commit;
select t.eq((select refunded_amount from public.payments where payment_id = (select payment_id from pv where label='V1')), 200000, '[모의] 모의 환불은 결제 환불액을 바꾸지 않음');

-- ---------- 지급대행 잠금 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.admin_release_settlement_hold((select id from public.settlements where request_id = :V1), '모의 환불 확인'), 'scheduled', '[정산] 환불 완료 뒤 관리자 확인으로 보류 해제');
select public.admin_mark_work_completed(:V1);
select t.expect_error($$select public.admin_approve_payout((select id from public.settlements where request_id = '50000000-0000-0000-0000-000000000001'))$$, '42501', '[지급 잠금] 승인 전 지급 요청 거부');
commit;
begin;
update public.app_settings set value = 'true' where key = 'payouts_enabled';
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.expect_error($$select public.admin_approve_payout((select id from public.settlements where request_id = '50000000-0000-0000-0000-000000000001'))$$, '42501', '[격리] 지급 스위치를 켜도 테스트 결제의 정산은 지급 거부');
reset role;
update public.payments set channel_mode = 'LIVE', environment = 'live' where request_id = :V1;  -- 실결제 건이라고 가정(롤백)
set local role authenticated;
select t.ok(public.admin_approve_payout((select id from public.settlements where request_id = :V1)) is not null, '[지급] 스위치 켠 경우 지급 승인 가능(테스트 후 롤백)');
select t.expect_error($$select public.admin_approve_payout((select id from public.settlements where request_id = '50000000-0000-0000-0000-000000000001'))$$, '22023', '[지급] 같은 정산 중복 지급 차단');
rollback;

-- 개인 정산 조회
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000003';
select t.ok((select count(*) >= 1 and bool_and(payout_status = 'not_requested') from public.my_settlements()), '[정산 조회] 업체 본인 정산 조회, 지급 미요청 구분 표시');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.eq((select count(*) from public.my_settlements() where request_id = :V1), 0::bigint, '[정산 조회] 다른 업체 정산은 안 보임');
commit;

update public.app_settings set value = '["CARD"]' where key = 'payment_methods_enabled';
