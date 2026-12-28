-- =====================================================================
-- [테스트 프로젝트 전용] 가짜 데이터: 결제 대기 의뢰 2건(공사 1건, 금액 50,000원 / 1,000원)
-- 실행 전: 테스트 프로젝트에서 가짜 계정 3개(의뢰인·업체·관리자)를 회원가입으로 만들고, 그 UUID 를 아래 변수로 넘긴다.
--   psql "$TEST_DB_URL" -v customer=<UUID> -v company=<UUID> -v admin=<UUID> -f 05_seed_test_data.sql
-- 운영 회원 정보·운영 데이터를 복사하지 않는다.
-- =====================================================================
\set ON_ERROR_STOP on
do $$ begin
  if to_regclass('public.zz_test_environment_marker') is null then
    raise exception '테스트 프로젝트 표시가 없습니다. 운영 DB 로 보이므로 중단합니다.';
  end if;
end $$;
begin;
update public.profiles set is_admin = true where id = :'admin';
update public.profiles set user_type = 'company', company_name = '테스트업체' where id = :'company';
insert into public.work_requests (id, user_id, request_type, payload) values
  ('7e570000-0000-0000-0000-000000000001', :'customer', 'demolition', '{"fields":{"demoLocation":"테스트시 테스트구"}}'),
  ('7e570000-0000-0000-0000-000000000002', :'customer', 'waste', '{"fields":{"wasteLocation":"테스트시 테스트구"}}')
on conflict (id) do nothing;
insert into public.offers (id, request_id, company_id, price, price_amount, status) values
  ('7e570000-0000-0000-0000-0000000000a1', '7e570000-0000-0000-0000-000000000001', :'company', '50,000원', 50000, 'pending'),
  ('7e570000-0000-0000-0000-0000000000a2', '7e570000-0000-0000-0000-000000000002', :'company', '1,000원', 1000, 'pending')
on conflict (id) do nothing;
commit;
-- 의뢰인 계정으로 로그인해 견적 선택 → 마감(결제 대기) → 결제하기 순서로 테스트한다(화면 경로 그대로).
