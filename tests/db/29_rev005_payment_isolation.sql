-- =====================================================================
-- REV-005: 결제 TEST/LIVE 격리 · PortOne 조회값 전수 검증 · 가상계좌 늦은 입금 · 누적 취소액
-- 모든 값은 가짜(테스트 상점·채널 키). 실제 PG 호출 없음.
-- =====================================================================
select t.use_payment_env('test');
update public.app_settings set value = '["CARD","TRANSFER","VIRTUAL_ACCOUNT"]' where key = 'payment_methods_enabled';

create temp table p5 (label text primary key, rid uuid, payment_id text);
grant all on p5 to authenticated, service_role;

-- 의뢰 1건 + 선택 견적 1건(500,000원) + 결제 준비. 라벨별로 독립된 의뢰.
create or replace function pg_temp.mk(p_label text, p_method text) returns void language plpgsql as $$
declare v_rid uuid := gen_random_uuid(); v_pid text;
begin
  insert into public.work_requests (id, user_id, request_type, status)
  values (v_rid, '00000000-0000-0000-0000-00000000000c', 'waste', 'pending');
  insert into public.offers (request_id, company_id, price, price_amount, status)
  values (v_rid, '00000000-0000-0000-0000-000000000001', '500,000원', 500000, 'selected');
  update public.work_requests set status = 'payment_pending' where id = v_rid;
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000c', true);
  select payment_id into v_pid from public.create_payment_intent(v_rid, p_method);
  perform set_config('role', 'postgres', true);
  insert into p5 values (p_label, v_rid, v_pid);
end $$;

begin;
select pg_temp.mk(l, 'CARD') from unnest(array['ENV','PID','STORE','CKEY','PGP','NOCH','NOMETH','OK','FAILX','CANX','PC','CUM','SWITCH','OFF']) l;
select pg_temp.mk(l, 'VIRTUAL_ACCOUNT') from unnest(array['VA_LATE_HOOK','VA_LATE_DEP','VA_NOPAID','VA_NOEXP','VA_CXL_RACE']) l;
commit;

select t.eq((select count(*) from public.payments p join p5 on p5.payment_id = p.payment_id
              where p.environment = 'test' and p.channel_mode = 'TEST' and p.channel_key = 'channel-key-test-fixture'), 19::bigint,
  '[스냅샷] 결제 준비 때 환경·채널·채널 키가 결제 기록에 고정됨');

-- ---------- 서버 함수 권한: 브라우저(anon/authenticated)는 호출 불가 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error($$select public.confirm_payment_match('x', 1, 'KRW', 't', 'PAID', '{}'::jsonb)$$, '42501', '[권한] confirm_payment_match 브라우저 호출 차단');
select t.expect_error($$select public.record_virtual_account_issued('x', 1, 'KRW', '{}'::jsonb)$$, '42501', '[권한] record_virtual_account_issued 브라우저 호출 차단');
select t.expect_error($$select public.mark_payment_failed('x', 'FAILED', null, '{}'::jsonb)$$, '42501', '[권한] mark_payment_failed 브라우저 호출 차단');
select t.expect_error($$select public.record_pg_cancellation('x', 'CANCELLED', 1, null, '{}'::jsonb)$$, '42501', '[권한] record_pg_cancellation 브라우저 호출 차단');
select t.expect_error($$select public.payment_channel_setting('store_id')$$, '42501', '[권한] 채널 설정 내부 함수 브라우저 호출 차단');
select t.expect_error($$select public.finish_refund_processing(gen_random_uuid(), true, 'live', 'CANCELLED', 1, null, '{}'::jsonb)$$, '42501', '[권한] 환불 결과 기록 브라우저 호출 차단');
rollback;
begin;
set local role anon;
select t.expect_error($$select public.payment_public_config()$$, '42501', '[권한] 비로그인은 결제 설정 조회 불가');
rollback;

-- ---------- PortOne 조회값이 하나라도 다르거나 없으면 매칭하지 않음 ----------
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='ENV'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='ENV'), '{"env":"live"}')), 'needs_review', '[검증] Edge 환경(PORTONE_ENV)이 서버 환경과 다르면 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='PID'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='PID'), '{"id":"pay-00000000000000000000000000000000"}')), 'needs_review', '[검증] PortOne 응답의 payment.id 가 요청 paymentId 와 다르면 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='STORE'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='STORE'), '{"store_id":"store-other"}')), 'needs_review', '[검증] 상점 ID 다르면 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='CKEY'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='CKEY'), '{"channel_key":"channel-key-live-other"}')), 'needs_review', '[검증] 허용 채널 키가 아니면 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='PGP'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='PGP'), '{"pg_provider":"KCP_V2"}')), 'needs_review', '[검증] PG사 다르면 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='NOCH'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='NOCH')) - 'channel_type'), 'needs_review', '[검증] 채널 종류(null) 누락 우회 차단 → 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='NOMETH'), 500000, 'KRW', 'tx', 'PAID',
  t.pg((select payment_id from p5 where label='NOMETH')) - 'method'), 'needs_review', '[검증] 결제수단 누락 → 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='OK'), 500000, 'KRW', 'tx', 'PAID', null), 'needs_review', '[검증] PG 조회값 전체 누락 → 검토');
commit;
select t.eq((select count(*) from public.work_requests wr join p5 on p5.rid = wr.id
              where p5.label in ('ENV','PID','STORE','CKEY','PGP','NOCH','NOMETH','OK') and wr.status = 'matched'), 0::bigint,
  '[검증] 위 검증 실패 건은 어느 것도 매칭되지 않음');
select t.eq((select count(*) from public.settlements s join public.payments p on p.id = s.payment_id join p5 on p5.payment_id = p.payment_id
              where p5.label in ('ENV','PID','STORE','CKEY','PGP','NOCH','NOMETH','OK')), 0::bigint, '[검증] 검증 실패 건은 정산도 만들지 않음');

-- ---------- 실패·취소 경로도 같은 검증 ----------
begin;
set local role service_role;
select t.eq(public.mark_payment_failed((select payment_id from p5 where label='FAILX'), 'FAILED', 'x',
  t.pg((select payment_id from p5 where label='FAILX'), '{"channel_type":"LIVE"}')), 'needs_review', '[검증] 채널 다른 실패 신호는 반영 안 함(검토)');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='CANX'), 'CANCELLED', 0, null,
  t.pg((select payment_id from p5 where label='CANX'), '{"store_id":"store-other"}')), 'needs_review', '[검증] 상점 다른 취소 신호는 반영 안 함(검토)');
select t.eq((select status from public.payments where payment_id = (select payment_id from p5 where label='CANX')), 'needs_review', '[검증] 취소로 바뀌지 않음');
commit;

-- ---------- 부분취소가 결제 확정보다 먼저 온 경우 ----------
begin;
set local role service_role;
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='PC'), 'PARTIAL_CANCELLED', 100000, null,
  t.pg((select payment_id from p5 where label='PC'))), 'needs_review', '[순서] 확정 전 부분취소 → 자동 처리 안 함(검토)');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='PC'), 500000, 'KRW', 'tx-pc', 'PAID',
  t.pg((select payment_id from p5 where label='PC'))), 'invalid_state', '[순서] 그 뒤 온 PAID 도 자동 매칭하지 않음');
commit;

-- ---------- 누적 취소액: 같음 / 감소 / 초과 ----------
begin;
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='CUM'), 500000, 'KRW', 'tx-cum', 'PAID',
  t.pg((select payment_id from p5 where label='CUM'))), 'matched', '[누적] 정상 결제 확정');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='CUM'), 'PARTIAL_CANCELLED', 200000, null,
  t.pg((select payment_id from p5 where label='CUM'))), 'partially_refunded', '[누적] 부분취소 200,000');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='CUM'), 'PARTIAL_CANCELLED', 200000, null,
  t.pg((select payment_id from p5 where label='CUM'))), 'partially_refunded', '[누적] 같은 누적액 중복 웹훅 → 그대로');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='CUM'), 'PARTIAL_CANCELLED', 100000, null,
  t.pg((select payment_id from p5 where label='CUM'))), 'partially_refunded', '[누적] 줄어든 누적액(늦게 온 옛 웹훅) → 무시');
select t.eq((select refunded_amount from public.payments where payment_id = (select payment_id from p5 where label='CUM')), 200000, '[누적] 환불액이 줄어들지 않음');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='CUM'), 'PARTIAL_CANCELLED', 600000, null,
  t.pg((select payment_id from p5 where label='CUM'))), 'needs_review', '[누적] 결제액 초과 누적 취소 → 검토');
select t.eq((select refunded_amount from public.payments where payment_id = (select payment_id from p5 where label='CUM')), 200000, '[누적] 초과 값은 기록하지 않음');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='CUM'), 'PARTIAL_CANCELLED', 350000, null,
  t.pg((select payment_id from p5 where label='CUM'))), 'partially_refunded', '[누적] 늘어난 누적액 350,000 반영');
select t.eq((select refunded_amount from public.payments where payment_id = (select payment_id from p5 where label='CUM')), 350000, '[누적] 환불 누적액 350,000');
commit;

-- ---------- 가상계좌: 입금 시각(paidAt) vs 입금 기한(expiredAt) ----------
begin;
set local role service_role;
-- 웹훅 지연: 기한 안에 입금했지만 서버가 기한 뒤에 알게 됨(이미 expired 처리됨) → 정상 매칭
select t.eq(public.record_virtual_account_issued((select payment_id from p5 where label='VA_LATE_HOOK'), 500000, 'KRW',
  t.pg((select payment_id from p5 where label='VA_LATE_HOOK'), jsonb_build_object('method','VIRTUAL_ACCOUNT','va_expires_at', now() - interval '10 minutes'))), 'issued', '[가상계좌] 발급(기한 10분 전 지남)');
select t.ok(public.expire_virtual_accounts() >= 1, '[가상계좌] 만료 작업 실행');
select t.eq((select status from public.payments where payment_id = (select payment_id from p5 where label='VA_LATE_HOOK')), 'expired', '[가상계좌] 만료 상태');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='VA_LATE_HOOK'), 500000, 'KRW', 'tx-vlh', 'PAID',
  t.pg((select payment_id from p5 where label='VA_LATE_HOOK'), jsonb_build_object('paid_at', now() - interval '20 minutes'))), 'matched',
  '[가상계좌] 웹훅 지연: PortOne 입금 시각이 기한 안이면 만료 처리 뒤라도 정상 매칭');
select t.eq((select pg_paid_at < va_expires_at from public.payments where payment_id = (select payment_id from p5 where label='VA_LATE_HOOK')), true, '[가상계좌] PG 입금 시각 기록');
-- 진짜 늦은 입금: 입금 시각이 기한 뒤
select t.eq(public.record_virtual_account_issued((select payment_id from p5 where label='VA_LATE_DEP'), 500000, 'KRW',
  t.pg((select payment_id from p5 where label='VA_LATE_DEP'), jsonb_build_object('method','VIRTUAL_ACCOUNT','va_expires_at', now() - interval '10 minutes'))), 'issued', '[가상계좌] 발급');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='VA_LATE_DEP'), 500000, 'KRW', 'tx-vld', 'PAID',
  t.pg((select payment_id from p5 where label='VA_LATE_DEP'), jsonb_build_object('paid_at', now() - interval '1 minute'))), 'needs_review',
  '[가상계좌] 기한 뒤 입금(만료 작업 전이라도) → 검토');
-- 입금 시각 누락
select t.eq(public.record_virtual_account_issued((select payment_id from p5 where label='VA_NOPAID'), 500000, 'KRW',
  t.pg((select payment_id from p5 where label='VA_NOPAID'), jsonb_build_object('method','VIRTUAL_ACCOUNT','va_expires_at', now() + interval '1 day'))), 'issued', '[가상계좌] 발급');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='VA_NOPAID'), 500000, 'KRW', 'tx-vnp', 'PAID',
  t.pg((select payment_id from p5 where label='VA_NOPAID')) - 'paid_at'), 'needs_review', '[가상계좌] 입금 시각 없음 → 검토');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='VA_NOPAID'), 500000, 'KRW', 'tx-vnp', 'PAID',
  t.pg((select payment_id from p5 where label='VA_NOPAID'))), 'invalid_state', '[가상계좌] 검토 건은 재조회로도 자동 확정 안 함');
-- 발급 때 기한 누락
select t.eq(public.record_virtual_account_issued((select payment_id from p5 where label='VA_NOEXP'), 500000, 'KRW',
  t.pg((select payment_id from p5 where label='VA_NOEXP'), '{"method":"VIRTUAL_ACCOUNT"}') - 'va_expires_at'), 'needs_review', '[가상계좌] 입금 기한 없는 발급 → 검토');
-- 발급/취소/입금 경합: 발급 → 입금 전 취소 → 늦게 온 PAID
select t.eq(public.record_virtual_account_issued((select payment_id from p5 where label='VA_CXL_RACE'), 500000, 'KRW',
  t.pg((select payment_id from p5 where label='VA_CXL_RACE'), jsonb_build_object('method','VIRTUAL_ACCOUNT','va_expires_at', now() + interval '1 day'))), 'issued', '[경합] 발급');
select t.eq(public.record_pg_cancellation((select payment_id from p5 where label='VA_CXL_RACE'), 'CANCELLED', 0, null,
  t.pg((select payment_id from p5 where label='VA_CXL_RACE'))), 'cancelled', '[경합] 입금 전 취소');
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='VA_CXL_RACE'), 500000, 'KRW', 'tx-vcr', 'PAID',
  t.pg((select payment_id from p5 where label='VA_CXL_RACE'))), 'invalid_state', '[경합] 취소 뒤 온 PAID 는 자동 매칭 안 함');
commit;

-- ---------- 환경 전환: test 로 준비한 결제를 live 서버에서 확정하지 않음 / disabled 면 모두 차단 ----------
begin;
select t.use_payment_env('live');
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='SWITCH'), 500000, 'KRW', 'tx-sw', 'PAID',
  t.pg((select payment_id from p5 where label='SWITCH'))), 'needs_review', '[격리] TEST 로 준비한 결제를 LIVE 환경에서 확정 안 함');
reset role;
update public.app_settings set value = '"disabled"' where key = 'payment_environment';
set local role service_role;
select t.eq(public.confirm_payment_match((select payment_id from p5 where label='OFF'), 500000, 'KRW', 'tx-off', 'PAID',
  t.pg((select payment_id from p5 where label='OFF'), '{"env":"test"}')), 'needs_review', '[격리] 결제 환경 disabled 면 PAID 도 매칭 안 함');
select t.eq((public.payment_public_config() ->> 'enabled')::boolean, false, '[격리] disabled → 화면 결제 버튼 비활성 신호');
rollback;
select t.use_payment_env('test');

-- ---------- 운영 지표에서 테스트 결제 제외 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq((public.admin_dashboard_summary(current_date - 1, current_date, null, null) #>> '{payments,gross_volume}')::bigint, 0::bigint,
  '[지표] 테스트 결제는 거래액에 포함되지 않음');
select t.eq((public.admin_dashboard_summary(current_date - 1, current_date, null, null) #>> '{payments,needs_review}')::bigint, 0::bigint,
  '[지표] 테스트 결제 검토 건은 운영 검토 건수에서 제외(별도 test_needs_review)');
select t.ok((public.admin_dashboard_summary(current_date - 1, current_date, null, null) #>> '{payments,test_needs_review}')::bigint > 0,
  '[지표] 테스트 검토 건은 따로 표시');
select t.eq((public.admin_dashboard_summary(current_date - 1, current_date, null, null) #>> '{settlements,on_hold}')::bigint, 0::bigint,
  '[지표] 테스트 정산 보류 건 제외');
rollback;

-- ---------- 웹훅 유실 재조회 대상 ----------
begin;
set local role authenticated;
select t.expect_error($$select * from public.payments_to_reconcile(10)$$, '42501', '[권한] 재조회 대상 목록 브라우저 호출 차단');
rollback;
begin;
update public.payments set created_at = now() - interval '20 minutes' where payment_id = (select payment_id from p5 where label = 'OFF');
set local role service_role;
select t.ok(exists (select 1 from public.payments_to_reconcile(200) r where r.payment_id = (select payment_id from p5 where label = 'OFF')), '[재조회] 10분 지난 미확정 결제는 재조회 대상');
select t.ok(not exists (select 1 from public.payments_to_reconcile(200) r where r.payment_id = (select payment_id from p5 where label = 'CUM')), '[재조회] 확정·환불 건은 대상 아님');
rollback;
