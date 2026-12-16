-- =====================================================================
-- 1. 일반 회원의 관리자 권한 변경 차단
-- 2. 관리자 전용 권한 변경 경로
-- 3. 정상 회원가입·프로필 수정 회귀 테스트 (main.js 가 실제로 보내는 컬럼 그대로)
-- =====================================================================

-- ---------- 회귀: 정상 회원가입 (main.js signupForm 의 insert 그대로) ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
insert into public.profiles (id, phone, user_type, company_name, business_reg_no, worker_types)
values (auth.uid(), '01011111111', 'company', '테스트철거', '1234567890', null);
select t.eq((select user_type from public.profiles where id = auth.uid()), 'company', '[회귀] 업체 회원가입 insert 성공');
select t.eq((select is_admin from public.profiles where id = auth.uid()), false, '[회귀] 가입 직후 is_admin 기본값 false');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
insert into public.profiles (id, phone, user_type, company_name, business_reg_no, worker_types)
values (auth.uid(), '01022222222', 'worker', null, null, array['철거','폐기물']);
select t.eq((select user_type from public.profiles where id = auth.uid()), 'worker', '[회귀] 일용구직자 회원가입 insert 성공');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000c';
insert into public.profiles (id, phone, user_type, company_name, business_reg_no, worker_types)
values (auth.uid(), '01033333333', 'user', null, null, null);
select t.eq((select user_type from public.profiles where id = auth.uid()), 'user', '[회귀] 일반 회원가입 insert 성공');
commit;

-- 소셜 로그인 첫 로그인 자동 생성 (refreshAuthUI 의 insert + select 그대로)
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000f';
insert into public.profiles (id, user_type) values (auth.uid(), 'user') returning phone, user_type, company_name;
select t.ok(exists (select 1 from public.profiles where id = auth.uid()), '[회귀] 소셜 로그인 첫 로그인 프로필 자동 생성 성공');
commit;

-- 공격자 계정은 정상 가입
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
insert into public.profiles (id, phone, user_type) values (auth.uid(), '01099999999', 'user');
commit;

-- ---------- 1. 가입할 때 관리자 필드 설정 시도 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000003';
select t.expect_error($$insert into public.profiles (id, phone, user_type, is_admin) values (auth.uid(), '010', 'user', true)$$,
  '42501', '[차단] 가입 시 is_admin=true 지정');
select t.expect_error($$insert into public.profiles (id, user_type, founding_member) values (auth.uid(), 'company', true)$$,
  '42501', '[차단] 가입 시 founding_member=true 지정');
select t.expect_error($$insert into public.profiles (id, user_type, completed_count) values (auth.uid(), 'company', 99)$$,
  '42501', '[차단] 가입 시 completed_count 지정');
select t.expect_error($$insert into public.profiles (id, user_type) values (auth.uid(), 'admin')$$,
  '22023', '[차단] 허용되지 않은 user_type(admin) 으로 가입');
rollback;

-- ---------- 1. 가입 후 관리자 필드 변경 시도 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error($$update public.profiles set is_admin = true where id = auth.uid()$$,
  '42501', '[차단] 본인 is_admin 을 true 로 변경');
select t.expect_error($$update public.profiles set founding_member = true where id = auth.uid()$$,
  '42501', '[차단] 본인 founding_member 변경');
select t.expect_error($$update public.profiles set completed_count = 100 where id = auth.uid()$$,
  '42501', '[차단] 본인 completed_count 변경');
select t.expect_error($$insert into public.profiles (id, user_type) values (auth.uid(), 'user')
                        on conflict (id) do update set is_admin = true$$,
  '42501', '[차단] upsert(on conflict) 로 is_admin 변경');
select t.expect_error($$update public.profiles set id = '00000000-0000-0000-0000-00000000000a' where id = auth.uid()$$,
  '42501', '[차단] 본인 id 를 관리자 id 로 변경');
select t.expect_error($$update public.profiles set user_type = 'admin' where id = auth.uid()$$,
  '22023', '[차단] user_type 을 임의 값(admin)으로 변경');
select t.expect_error($$select public.admin_update_profile_flags('00000000-0000-0000-0000-00000000000e', true, null, null)$$,
  '42501', '[차단] 일반 회원이 관리자 RPC 로 자기 자신을 관리자로 지정');
select t.expect_error($$select public.admin_update_profile_flags('00000000-0000-0000-0000-000000000001', null, true, null)$$,
  '42501', '[차단] 일반 회원이 관리자 RPC 로 다른 회원 창립멤버 지정');
select t.eq(public.current_user_is_admin(), false, '일반 회원 current_user_is_admin() = false');
select t.eq((select count(*) from public.admin_audit_log), 0::bigint, '[차단] 일반 회원은 감사 로그를 볼 수 없음');
-- 다른 회원 행 수정은 RLS 로 0행
update public.profiles set phone = 'hacked' where id = '00000000-0000-0000-0000-000000000001';
commit;
select t.eq((select phone from public.profiles where id = '00000000-0000-0000-0000-000000000001'), '01011111111',
  '[차단] 다른 회원 프로필 수정 불가(RLS)');
select t.eq((select is_admin from public.profiles where id = '00000000-0000-0000-0000-00000000000e'), false,
  '공격 시도 후에도 공격자 is_admin = false');

begin;
set local role anon;
select t.expect_error($$select public.admin_update_profile_flags('00000000-0000-0000-0000-00000000000e', true, null, null)$$,
  '42501', '[차단] 비로그인(anon)이 관리자 RPC 호출');
select t.expect_error($$update public.profiles set is_admin = true$$,
  '42501', '[차단] 비로그인(anon)이 profiles 수정');
rollback;

-- 2중 방어: 누군가 실수로 is_admin 컬럼 권한을 다시 열어도 트리거가 막는지
begin;
grant update (is_admin) on public.profiles to authenticated;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
select t.expect_error($$update public.profiles set is_admin = true where id = auth.uid()$$,
  '42501', '[2중 방어] 컬럼 권한이 다시 열려도 트리거가 is_admin 변경 차단');
rollback;

-- ---------- 3. 회귀: 마이페이지 정보 수정 (saveMyPageInfoBtn 그대로) ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
update public.profiles set address = '서울시 강남구', company_name = '테스트철거(주)', business_reg_no = '1234567890',
  intro = '철거 전문', career_years = 10, certifications = '건설기계', service_area = '서울',
  specialties = array['demolition','waste'], portfolio_photos = array['https://example.com/a.jpg']
 where id = auth.uid();
select t.eq((select intro from public.profiles where id = auth.uid()), '철거 전문', '[회귀] 업체 마이페이지 정보 저장 성공');
-- 계좌 저장 (saveMyPageBankBtn)
update public.profiles set bank_name = '국민', bank_account_number = '123-456', account_holder = '홍길동' where id = auth.uid();
select t.eq((select bank_name from public.profiles where id = auth.uid()), '국민', '[회귀] 계좌 정보 저장 성공');
-- 회원 유형 전환 (startTypeConversion / convertToUserBtn)
update public.profiles set user_type = 'worker' where id = auth.uid();
update public.profiles set user_type = 'user' where id = auth.uid();
update public.profiles set user_type = 'company' where id = auth.uid();
select t.eq((select user_type from public.profiles where id = auth.uid()), 'company', '[회귀] 회원 유형 전환(업체↔구직자↔일반) 성공');
commit;

begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
update public.profiles set address = '부산', career_years = 3, certifications = null, equipment = '안전화',
  service_area = '부산', age_range = '30대', is_foreign = true, visa_type = 'E-9'
 where id = auth.uid();
update public.profiles set worker_types = array['철거'] where id = auth.uid();
select t.eq((select visa_type from public.profiles where id = auth.uid()), 'E-9', '[회귀] 구직자 마이페이지 정보·공종 저장 성공');
commit;

-- ---------- 2. 관리자 전용 경로 ----------
begin;
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000a';
select t.eq(public.current_user_is_admin(), true, '관리자 current_user_is_admin() = true');
select t.ok((public.admin_update_profile_flags('00000000-0000-0000-0000-000000000001', null, true, null) ->> 'founding_member')::boolean,
  '[관리자] RPC 로 업체 창립멤버 지정 성공');
select t.eq((public.admin_update_profile_flags('00000000-0000-0000-0000-000000000001', null, null, 7) ->> 'completed_count')::int, 7,
  '[관리자] RPC 로 완료 건수 수정 성공');
select t.ok((public.admin_update_profile_flags('00000000-0000-0000-0000-00000000000c', true, null, null) ->> 'is_admin')::boolean,
  '[관리자] RPC 로 다른 회원 관리자 지정 성공');
select t.ok(not (public.admin_update_profile_flags('00000000-0000-0000-0000-00000000000c', false, null, null) ->> 'is_admin')::boolean,
  '[관리자] RPC 로 다른 회원 관리자 해제 성공');
select t.expect_error($$select public.admin_update_profile_flags('00000000-0000-0000-0000-00000000000a', false, null, null)$$,
  '42501', '[관리자] 자기 자신 관리자 해제는 거부');
select t.expect_error($$select public.admin_update_profile_flags('00000000-0000-0000-0000-000000000001', null, null, -1)$$,
  '22023', '[관리자] 음수 완료 건수 거부');
select t.expect_error($$select public.admin_update_profile_flags('00000000-0000-0000-0000-0000000000ff', null, true, null)$$,
  'P0002', '[관리자] 없는 회원 지정 시 오류');
select t.eq((select count(*) from public.admin_audit_log where action = 'update_profile_flags'), 4::bigint,
  '[관리자] 변경 4건이 감사 로그에 기록됨');
-- 기존 admin.html 방식(직접 update)은 이제 막힘 → admin.html 은 RPC 로 바꿈
select t.expect_error($$update public.profiles set founding_member = false where id = '00000000-0000-0000-0000-000000000001'$$,
  '42501', '[관리자] 직접 update 로 founding_member 변경은 막힘(RPC 사용해야 함)');
commit;

select t.eq((select founding_member from public.profiles where id = '00000000-0000-0000-0000-000000000001'), true,
  '관리자 변경 결과가 DB 에 반영됨');

-- 서버(service_role) 경로는 계속 가능
begin;
set local role service_role;
update public.profiles set completed_count = 8 where id = '00000000-0000-0000-0000-000000000001';
select t.eq((select completed_count from public.profiles where id = '00000000-0000-0000-0000-000000000001'), 8,
  '[서버] service_role 은 보호 컬럼 변경 가능');
rollback;
