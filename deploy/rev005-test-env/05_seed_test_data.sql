-- =====================================================================
-- [테스트 프로젝트 전용] 가짜 데이터: 결제 대기 의뢰 2건(철거 50,000원 / 폐기물 1,000원)
-- 가짜 계정 3개를 먼저 Supabase 대시보드 Authentication > Add user 로 만든다(Auto Confirm 체크):
--   의뢰인 p01000000001@3dsolver.app / 업체 p01000000002@3dsolver.app / 관리자 p01000000003@3dsolver.app
--   (사이트 로그인은 전화번호 010-0000-0001 처럼 입력. 가짜 번호라 실제 사람과 무관)
-- 실행: bash deploy/rev005-test-env/apply_test_env.sh --seed
-- 운영 회원 정보·운영 데이터를 복사하지 않는다.
-- =====================================================================
\set ON_ERROR_STOP on
do $$ begin
  if to_regclass('public.zz_test_environment_marker') is null
     or (select count(*) from public.zz_test_environment_marker where note like 'test project:%') <> 1 then
    raise exception '테스트 프로젝트 표시가 없습니다. 운영 DB 로 보이므로 중단합니다.';
  end if;
end $$;
begin;
create temp table seed_users on commit drop as
select (select id from auth.users where email = 'p01000000001@3dsolver.app') as customer,
       (select id from auth.users where email = 'p01000000002@3dsolver.app') as company,
       (select id from auth.users where email = 'p01000000003@3dsolver.app') as admin;
do $$ begin
  if exists (select 1 from seed_users where customer is null or company is null or admin is null) then
    raise exception '가짜 계정 3개(p01000000001~3@3dsolver.app)를 먼저 대시보드에서 만들어 주세요.';
  end if;
end $$;
insert into public.profiles (id, user_type) select customer, 'user' from seed_users on conflict (id) do nothing;
insert into public.profiles (id, user_type) select company, 'company' from seed_users on conflict (id) do nothing;
insert into public.profiles (id, user_type) select admin, 'user' from seed_users on conflict (id) do nothing;
update public.profiles set is_admin = true where id = (select admin from seed_users);
-- 테스트 결제 허용 계정: 가짜 의뢰인·관리자만 (그 밖의 계정은 test 환경에서도 결제 불가)
insert into public.payment_test_accounts (user_id, note)
select customer, '가짜 의뢰인' from seed_users union all select admin, '가짜 관리자' from seed_users
on conflict (user_id) do nothing;
update public.profiles set user_type = 'company', company_name = '테스트업체' where id = (select company from seed_users);
insert into public.work_requests (id, user_id, request_type, payload)
select v.id, s.customer, v.t, v.p from seed_users s, (values
  ('7e570000-0000-0000-0000-000000000001'::uuid, 'demolition', '{"fields":{"demoLocation":"테스트시 테스트구"}}'::jsonb),
  ('7e570000-0000-0000-0000-000000000002'::uuid, 'waste', '{"fields":{"wasteLocation":"테스트시 테스트구"}}'::jsonb)) v(id, t, p)
on conflict (id) do nothing;
insert into public.offers (id, request_id, company_id, price, price_amount, status)
select v.id, v.r, s.company, v.price, v.amt, 'pending' from seed_users s, (values
  ('7e570000-0000-0000-0000-0000000000a1'::uuid, '7e570000-0000-0000-0000-000000000001'::uuid, '50,000원', 50000),
  ('7e570000-0000-0000-0000-0000000000a2'::uuid, '7e570000-0000-0000-0000-000000000002'::uuid, '1,000원', 1000)) v(id, r, price, amt)
on conflict (id) do nothing;
commit;
select count(*) as 가짜_의뢰 from public.work_requests where id::text like '7e570000%';
-- 의뢰인 계정(010-0000-0001)으로 로그인 → 받은 제안 보기 → 견적 선택 → 결제하기 순서로 테스트(화면 경로 그대로).
