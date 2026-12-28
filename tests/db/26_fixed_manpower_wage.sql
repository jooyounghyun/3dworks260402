-- =====================================================================
-- 인력 고정 인건비: 단가표·공고 확정·금액 입력 차단·조건 고정·재동의·결제 계산
-- =====================================================================
\set W1 '''40000000-0000-0000-0000-000000000001'''
\set W2 '''40000000-0000-0000-0000-000000000002'''
\set W3 '''40000000-0000-0000-0000-000000000003'''
\set WT '''40000000-0000-0000-0000-000000000009'''
\set K1 '''보통인력/일반인부/현장 청소정리 및 잡일'''
\set K2 '''기술인력/전기공/내선(인테리어)전공'''
\set KE '''보통인력/일반인부/예초작업 및 개인장비지참'''

-- ---------- 단가표 ----------
select t.use_payment_env('test');  -- REV-005 격리 테스트 환경
select t.eq((select count(*) from jsonb_object_keys((public.active_rate_card()).items)), 28::bigint, '[단가표] 화면 단가 28개 작업 그대로 이관');
select t.eq(((public.active_rate_card()).items -> :K1 ->> 'base')::int, 150000, '[단가표] 현장 청소정리 150,000 (화면 값과 동일)');
select t.eq(((public.active_rate_card()).items -> :KE ->> 'equip_fee')::int, 50000, '[단가표] 개인장비지참 장비비 50,000 별도 표시');
select t.expect_error($$update public.manpower_rate_cards set items = '{}'$$, '42501', '[단가표] 등록된 단가표 수정 불가');
select t.expect_error($$delete from public.manpower_rate_cards$$, '42501', '[단가표] 등록된 단가표 삭제 불가');

-- 계산식 (main.js mpLabor 와 같은 값)
select t.eq(public.calc_manpower_labor(150000, 0, 8, (public.active_rate_card()).time_rules), 150000, '[계산] 종일 8시간 = 기본 단가');
select t.eq(public.calc_manpower_labor(150000, 0, 3, (public.active_rate_card()).time_rules), 98000, '[계산] 3시간 = 65% 97,500 → 98,000');
select t.eq(public.calc_manpower_labor(250000, 50000, 4, (public.active_rate_card()).time_rules), 180000, '[계산] 장비지참 반일 = 200,000×65% + 장비비 50,000(감액 없음) = 180,000');
select t.eq(public.calc_manpower_labor(150000, 0, 11, (public.active_rate_card()).time_rules), 234000, '[계산] 11시간 = 150,000 + 3시간×18,750×1.5 = 234,375 → 234,000');
select t.eq(public.manpower_work_hours('직접 입력', '07:00', '19:00', (public.active_rate_card()).time_rules), 11.00, '[계산] 07~19시 직접 입력 = 12시간 − 점심 1시간 = 11시간');
select t.expect_error($$select public.manpower_work_hours('직접 입력', '05:00', '20:00', (public.active_rate_card()).time_rules)$$, '22023', '[계산] 12시간 초과 근무 입력 거부');

-- ---------- 의뢰 + 공고 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.work_requests (id, user_id, request_type, payload) values
  (:W1, auth.uid(), 'manpower', '{"fields":{"manpowerWorkDays":"2"}}'),
  (:W2, auth.uid(), 'manpower', '{"fields":{}}'),
  (:W3, auth.uid(), 'manpower', '{"fields":{}}'),
  (:WT, auth.uid(), 'demolition', '{"fields":{}}');
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 1, '[{"key":"없는 작업","count":1}]')$$, :W1), '22023', '[공고] 단가표에 없는 작업 거부');
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 1, '[{"key":%s,"count":21}]')$$, :W1, to_json(:K1::text)), '22023', '[공고] 작업별 인원 20명 초과 거부');
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 1, '[{"key":%s,"count":1},{"key":%s,"count":1}]')$$, :W1, to_json(:K1::text), to_json(:K1::text)), '22023', '[공고] 같은 작업 중복 거부');
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 1, '[{"key":%s,"count":1}]')$$, :WT, to_json(:K1::text)), '22023', '[공고] 팀 공사 의뢰에는 공고 불가');
select t.eq((public.upsert_manpower_posting(:W1, '종일', null, null, 2,
  jsonb_build_array(jsonb_build_object('key', :K1::text, 'count', 1), jsonb_build_object('key', :K2::text, 'count', 1))) ->> 'labor_total')::int,
  760000, '[공고] W1 = (150,000 + 230,000) × 2일 = 760,000 (서버 확정)');
select t.eq((public.upsert_manpower_posting(:W3, '오후 반일', '01:00', '23:00', 1, jsonb_build_array(jsonb_build_object('key', :K1::text, 'count', 1))) ->> 'start_time'),
  '13:00:00', '[공고] 정해진 시간대는 브라우저 시각을 무시하고 서버가 13:00~17:00 확정');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 1, '[{"key":%s,"count":1}]')$$, '40000000-0000-0000-0000-000000000001', to_json('보통인력/일반인부/현장 청소정리 및 잡일'::text)),
  '42501', '[공고] 남의 의뢰 공고 변경 거부');
rollback;

-- ---------- 작업자 지원: 금액 없음 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.expect_error(format($$insert into public.offers (request_id, company_id) values (%L, auth.uid())$$, :W2), '22023', '[지원] 공고 없는 인력 요청 지원 거부');
select t.expect_error(format($$insert into public.offers (request_id, company_id) values (%L, auth.uid())$$, :W1), '22023', '[지원] 작업이 여러 개면 지원할 작업 선택 필요');
insert into public.offers (request_id, company_id, price, price_amount, posting_item_key, posting_version)
values (:W1, auth.uid(), '999,999원', 999999, :K1, 77);
select t.ok((select price is null and price_amount is null and posting_version = 1 from public.offers where request_id = :W1 and company_id = auth.uid()),
  '[지원] 작업자가 보낸 금액·버전은 버리고 공고 v1 조건으로 지원');
select t.eq((select labor_wage from public.manpower_application_consents where request_id = :W1 and worker_id = auth.uid()), 150000, '[지원] 지원 시점 조건 동의 기록(150,000)');
select t.expect_error(format($$update public.offers set price_amount = 500000 where request_id = %L$$, :W1), '42501', '[지원] 지원 후 금액 입력 불가');
select t.expect_error(format($$update public.offers set posting_item_key = %L where request_id = %L$$, :K2, :W1), '42501', '[지원] 지원한 작업 변경 불가');
select t.expect_error(format($$update public.offers set posting_version = 2 where request_id = %L$$, :W1), '42501', '[지원] 동의 버전 직접 변경 불가');
commit;
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
insert into public.offers (request_id, company_id, posting_item_key) values (:W1, auth.uid(), :K1);
insert into public.offers (request_id, company_id) values (:W3, auth.uid());
commit;

-- ---------- 지원자가 있는 공고 변경 → 새 버전, 재동의 전 선택 불가 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 3, %L)$$, :W1,
  jsonb_build_array(jsonb_build_object('key', :K1::text, 'count', 1), jsonb_build_object('key', :K2::text, 'count', 1))),
  '22023', '[변경] 지원자가 있으면 변경 사유 필수');
select t.eq((public.upsert_manpower_posting(:W1, '종일', null, null, 3,
  jsonb_build_array(jsonb_build_object('key', :K1::text, 'count', 1), jsonb_build_object('key', :K2::text, 'count', 1)), '작업 기간 1일 연장') ->> 'version')::int,
  2, '[변경] 사유와 함께 변경 → 공고 v2');
select t.eq((select count(*) from public.manpower_posting_versions where request_id = :W1), 2::bigint, '[변경] 이전 조건(v1) 이력 보존');
select t.expect_error(format($$update public.offers set status = 'selected' where request_id = %L and company_id = '00000000-0000-0000-0000-000000000001'$$, :W1),
  '22023', '[변경] 새 조건에 재동의하지 않은 작업자 선택 불가');
commit;
select t.expect_error($$delete from public.manpower_posting_versions$$, '42501', '[변경] 공고 이력 삭제 불가');

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error(format($$select public.reconfirm_manpower_application((select id from public.offers where request_id = %L limit 1))$$, :W1), '42501', '[재동의] 남의 지원 재동의 불가');
rollback;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
select t.eq(public.reconfirm_manpower_application((select id from public.offers where request_id = :W1 and company_id = auth.uid())), 2, '[재동의] 작업자1 새 조건(v2) 동의');
select t.ok(exists (select 1 from public.manpower_application_consents where request_id = :W1 and worker_id = auth.uid() and version = 2 and kind = 'reconfirm'),
  '[재동의] 재동의 기록 추가');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
update public.offers set status = 'selected' where request_id = :W1 and company_id = '00000000-0000-0000-0000-000000000001';
select t.expect_error(format($$update public.offers set status = 'selected' where request_id = %L and company_id = '00000000-0000-0000-0000-000000000002'$$, :W1),
  '22023', '[선택] 같은 작업 모집 인원(1명) 초과 선택 불가 (작업자2는 재동의도 안 함)');
select t.expect_error(format($$select public.upsert_manpower_posting(%L, '종일', null, null, 1, %L, '다시 변경')$$, :W1,
  jsonb_build_array(jsonb_build_object('key', :K1::text, 'count', 1))), '22023', '[변경] 선택된 작업자가 있으면 조건 변경 불가(재모집)');
update public.offers set status = 'selected' where request_id = :W3;
update public.work_requests set status = 'payment_pending' where id in (:W1, :W3);
-- 요청 payload 를 조작해도(31일) 결제액은 공고(3일) 기준
update public.work_requests set payload = '{"fields":{"manpowerWorkDays":"31"}}' where id = :W1;
select t.eq((select amount from public.create_payment_intent(:W1)), 480000, '[결제] W1 = 공고 150,000×1명×3일 450,000 + 사업자 수수료 1명×3일×10,000 30,000 (payload 31일 조작 무시)');
select t.eq((select amount from public.create_payment_intent(:W3)), 108000, '[결제] W3 오후 반일 98,000 + 10,000 = 108,000');
select t.expect_error(format($$select * from public.create_payment_intent(%L, 'VIRTUAL_ACCOUNT')$$, :W3), '22023', '[결제수단] 승인 안 된 가상계좌 결제 거부(기본 카드만)');
select t.expect_error(format($$select * from public.create_payment_intent(%L, 'BITCOIN')$$, :W3), '22023', '[결제수단] 알 수 없는 결제수단 거부');
select t.eq((select pay_method || '/' || channel_mode from public.payments where request_id = :W3), 'CARD/TEST', '[결제] 실결제 꺼짐 → TEST 채널로 기록');
commit;

-- 관리자 SQL 로도 인력 지원 금액은 못 넣음(공고 금액만 사용)
select t.expect_error(format($$update public.offers set price_amount = 1 where request_id = %L$$, :W1), '42501', '[지원] 관리자 SQL 로도 인력 지원 금액 입력 불가');
