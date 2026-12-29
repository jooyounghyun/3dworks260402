-- =====================================================================
-- REV-005 검수(8152119775) 보완
--   P0 테스트 결제 허용 계정(서버 측, 일반 사용자 수정 불가, 직접 RPC 차단)
--   P1 실패·취소 경로의 결제수단·통화·금액 검증, 누적 취소액 계약형 검증, 확인 필요 누락 방지
-- 모두 가짜 값. 실제 PG 호출 없음.
-- =====================================================================
\set CUST '''00000000-0000-0000-0000-00000000000c'''
\set EVIL '''00000000-0000-0000-0000-00000000000e'''
\set ADMIN '''00000000-0000-0000-0000-00000000000a'''
select t.use_payment_env('test');
update public.app_settings set value = '["CARD","TRANSFER","VIRTUAL_ACCOUNT"]' where key = 'payment_methods_enabled';
delete from public.payment_test_accounts where user_id = :EVIL;

create temp table p6 (label text primary key, rid uuid, payment_id text);
grant all on p6 to authenticated, service_role;
create or replace function pg_temp.mk6(p_label text, p_method text, p_user uuid default '00000000-0000-0000-0000-00000000000c') returns void language plpgsql as $$
declare v_rid uuid := gen_random_uuid(); v_pid text;
begin
  insert into public.work_requests (id, user_id, request_type, status) values (v_rid, p_user, 'waste', 'pending');
  insert into public.offers (request_id, company_id, price, price_amount, status)
  values (v_rid, '00000000-0000-0000-0000-000000000001', '300,000원', 300000, 'selected');
  update public.work_requests set status = 'payment_pending' where id = v_rid;
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claim.sub', p_user::text, true);
  select payment_id into v_pid from public.create_payment_intent(v_rid, p_method);
  perform set_config('role', 'postgres', true);
  insert into p6 values (p_label, v_rid, v_pid);
end $$;

-- ---------- P0: 테스트 결제 허용 계정 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.eq((public.payment_public_config() ->> 'enabled'), 'false', '[허용목록] 목록에 없는 계정: test 환경 결제 설정 enabled=false');
select t.ok(public.payment_public_config() ->> 'store_id' is null and public.payment_public_config() ->> 'channel_key' is null,
  '[허용목록] 목록에 없는 계정에는 상점 ID·채널 키를 내려주지 않음');
select t.expect_error($$select count(*) from public.payment_test_accounts$$, '42501', '[허용목록] 일반 사용자는 허용목록 조회 불가');
select t.expect_error($$insert into public.payment_test_accounts (user_id) values (auth.uid())$$, '42501', '[허용목록] 일반 사용자는 자기 자신을 허용목록에 추가 불가');
rollback;
-- 목록에 없는 계정이 화면을 거치지 않고 직접 RPC 로 결제 준비
insert into public.work_requests (id, user_id, request_type, status) values ('6b000000-0000-0000-0000-000000000001', :EVIL, 'waste', 'pending');
insert into public.offers (request_id, company_id, price, price_amount, status)
values ('6b000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001', '300,000원', 300000, 'selected');
update public.work_requests set status = 'payment_pending' where id = '6b000000-0000-0000-0000-000000000001';
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error($$select * from public.create_payment_intent('6b000000-0000-0000-0000-000000000001', 'CARD')$$, '42501',
  '[허용목록] 목록에 없는 계정의 직접 RPC 결제 준비 거부');
select t.expect_error($$insert into public.payments (payment_id, request_id, user_id, amount, offer_ids, order_name)
  values ('pay-x', '6b000000-0000-0000-0000-000000000001', auth.uid(), 1, '{}', 'x')$$, '42501', '[허용목록] 결제 행 직접 생성도 차단');
rollback;
select t.eq((select count(*) from public.payments where request_id = '6b000000-0000-0000-0000-000000000001'), 0::bigint, '[허용목록] 거부된 계정의 결제 기록 없음');
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.eq((public.payment_public_config() ->> 'enabled'), 'true', '[허용목록] 허용 계정은 test 결제 가능');
rollback;
-- live 환경에서는 허용목록과 상관없음(운영은 disabled 유지, 여기서는 롤백되는 트랜잭션에서만 확인)
begin;
update public.app_settings set value = '"live"' where key = 'payment_environment';
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.eq(public.payment_caller_allowed(), true, '[허용목록] live 환경은 허용목록 적용 안 함');
rollback;
begin;
update public.app_settings set value = '"disabled"' where key = 'payment_environment';
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.eq(public.payment_caller_allowed(), false, '[허용목록] disabled 환경은 허용 계정도 불가');
rollback;

-- ---------- P1: 실패 경로 금액·통화·수단 ----------
begin;
select pg_temp.mk6(l, 'CARD') from unnest(array['F_CUR','F_AMT','F_METH','F_NOAMT','F_OK',
  'C_NULL','C_NEG','C_SHORT','C_OVER','C_PEQ','C_PRE_MONEY','C_CUR','C_OK','C_P0']) l;
commit;
begin;
set local role service_role;
select t.eq(public.mark_payment_failed((select payment_id from p6 where label='F_CUR'), 'FAILED', 'x',
  t.pg((select payment_id from p6 where label='F_CUR'), '{"currency":"USD"}')), 'needs_review', '[실패] 통화 다르면 실패로 바꾸지 않고 검토');
select t.eq(public.mark_payment_failed((select payment_id from p6 where label='F_AMT'), 'FAILED', 'x',
  t.pg((select payment_id from p6 where label='F_AMT'), '{"amount_total":1000}')), 'needs_review', '[실패] 요청 금액 다르면 검토');
select t.eq(public.mark_payment_failed((select payment_id from p6 where label='F_METH'), 'FAILED', 'x',
  t.pg((select payment_id from p6 where label='F_METH'), '{"method":"TRANSFER"}')), 'needs_review', '[실패] 결제수단 다르면 검토');
select t.eq(public.mark_payment_failed((select payment_id from p6 where label='F_NOAMT'), 'FAILED', 'x',
  t.pg((select payment_id from p6 where label='F_NOAMT')) - 'amount_total'), 'needs_review', '[실패] 금액 정보 없으면 검토');
select t.eq(public.mark_payment_failed((select payment_id from p6 where label='F_OK'), 'FAILED', 'x',
  t.pg((select payment_id from p6 where label='F_OK'))), 'marked', '[실패] 값이 모두 맞으면 실패 기록');
commit;

-- 확정 결제 만들기
begin;
set local role service_role;
select public.confirm_payment_match(payment_id, 300000, 'KRW', 'tx-' || label, 'PAID', t.pg(payment_id))
  from p6 where label in ('C_NULL','C_NEG','C_SHORT','C_OVER','C_PEQ','C_CUR','C_OK','C_P0');
commit;
select t.eq((select count(*) from public.payments p join p6 using (payment_id) where p.status = 'paid'), 8::bigint, '[취소] 준비: 확정 결제 8건');

-- ---------- P1: 누적 취소액 계약형 검증 ----------
begin;
set local role service_role;
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_NULL'), 'CANCELLED', null, null,
  t.pg((select payment_id from p6 where label='C_NULL'))), 'needs_review', '[취소] 누적 취소액 없음(NULL) → 환불 완료로 바꾸지 않음');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_NEG'), 'PARTIAL_CANCELLED', -100, null,
  t.pg((select payment_id from p6 where label='C_NEG'))), 'needs_review', '[취소] 음수 취소액 → 검토');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_SHORT'), 'CANCELLED', 100000, null,
  t.pg((select payment_id from p6 where label='C_SHORT'))), 'needs_review', '[취소] 전체 취소인데 결제액 미달 → 환불 완료 아님');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_OVER'), 'PARTIAL_CANCELLED', 300001, null,
  t.pg((select payment_id from p6 where label='C_OVER'))), 'needs_review', '[취소] 결제액 초과 → 검토');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_PEQ'), 'PARTIAL_CANCELLED', 300000, null,
  t.pg((select payment_id from p6 where label='C_PEQ'))), 'needs_review', '[취소] 부분취소인데 결제액 전액 → 검토');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_P0'), 'PARTIAL_CANCELLED', 0, null,
  t.pg((select payment_id from p6 where label='C_P0'))), 'needs_review', '[취소] 부분취소 0원 → 검토');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_CUR'), 'CANCELLED', 300000, null,
  t.pg((select payment_id from p6 where label='C_CUR'), '{"currency":"USD"}')), 'needs_review', '[취소] 통화 다르면 검토');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_PRE_MONEY'), 'CANCELLED', 300000, null,
  t.pg((select payment_id from p6 where label='C_PRE_MONEY'))), 'needs_review', '[취소] 확정 전인데 돈이 오간 취소 → 검토');
select t.eq(public.record_pg_cancellation((select payment_id from p6 where label='C_OK'), 'CANCELLED', 300000, '고객 요청',
  t.pg((select payment_id from p6 where label='C_OK'))), 'refunded', '[취소] 전액 일치하는 전체 취소만 환불 완료');
commit;
select t.eq((select string_agg(label || ':' || p.status || ':' || (p.review_flagged_at is not null), ',' order by label) from public.payments p join p6 using (payment_id)
              where label like 'C\_%'),
  'C_CUR:paid:true,C_NEG:paid:true,C_NULL:paid:true,C_OK:refunded:false,C_OVER:paid:true,C_P0:paid:true,C_PEQ:paid:true,C_PRE_MONEY:needs_review:true,C_SHORT:paid:true',
  '[취소] 이상 건은 상태 유지 + 확인 표시, 정상 건만 환불 완료');
select t.eq((select refunded_amount from public.payments join p6 using (payment_id) where label = 'C_OK'), 300000, '[취소] 환불액은 PortOne 누적 취소액');
select t.eq((select count(*) from public.work_requests wr join p6 on p6.rid = wr.id where label = 'C_SHORT' and wr.status = 'cancelled'), 0::bigint,
  '[취소] 미달 전체취소는 의뢰를 취소 처리하지 않음');

-- ---------- 확인 필요 누락 방지: 운영센터 집계(기간 밖 건 포함)·해제 ----------
update public.work_requests set created_at = now() - interval '400 days' where id = (select rid from p6 where label = 'C_SHORT');
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.ok(((public.admin_dashboard_summary(current_date - 7, current_date) -> 'payments' ->> 'test_needs_review')::int)
              >= (select count(*) from public.payments p join p6 using (payment_id) where p.review_flagged_at is not null or p.status = 'needs_review'),
  '[운영센터] 확인 필요 건수에 확인 표시·조회 기간 밖 건까지 포함');
select public.admin_clear_payment_review((select id from public.payments join p6 using (payment_id) where label = 'C_CUR'), 'PortOne 콘솔에서 통화 확인');
select t.eq((select review_flagged_at is null and review_reason like '%확인 완료: PortOne 콘솔에서 통화 확인%' from public.payments join p6 using (payment_id) where label = 'C_CUR'),
  true, '[운영센터] 관리자 확인 후 표시 해제(메모 남김)');
select t.expect_error($$select public.admin_clear_payment_review((select id from public.payments join p6 using (payment_id) where label = 'C_NEG'), '')$$, '22023', '[운영센터] 메모 없이 해제 불가');
rollback;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error($$select public.admin_clear_payment_review((select id from public.payments limit 1), '해제')$$, '42501', '[운영센터] 일반 회원은 확인 표시 해제 불가');
rollback;
