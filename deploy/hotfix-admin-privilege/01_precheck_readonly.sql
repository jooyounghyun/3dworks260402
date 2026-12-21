-- =====================================================================
-- [읽기 전용] 관리자 권한 상승 핫픽스 적용 전 점검 (운영 DB 에서 실행해도 데이터 변경 없음)
-- Supabase 대시보드 > SQL Editor 에서 블록별로 실행하고 결과를 Issue #6 에 첨부.
-- 결과에 개인정보(전화번호 등)가 나오지 않도록 id·건수만 조회한다.
-- =====================================================================

-- A. 현재 관리자 계정 목록 (예상하지 못한 관리자가 있으면 이미 악용된 것일 수 있음 → 적용 전에 대표 확인)
select id, created_at from public.profiles where is_admin is true order by created_at;

-- B. 회원 유형별 수 / 비정상 user_type
select user_type, count(*) from public.profiles group by user_type order by 2 desc;

-- C. 창립 멤버 현황 (적용 후 일반 회원은 바꿀 수 없게 됨)
--    completed_count 는 운영에 없으므로 조회하지 않음 (2026-12-21 점검에서 42703 확인)
select count(*) filter (where founding_member) as founding_members from public.profiles;

-- D. profiles 컬럼 목록 (마이그레이션이 이 목록으로 컬럼 권한을 다시 부여함)
select ordinal_position, column_name, data_type, column_default
  from information_schema.columns
 where table_schema = 'public' and table_name = 'profiles'
 order by ordinal_position;

-- E. 보호 대상 컬럼 (운영 기준 2행: is_admin, founding_member. completed_count 는 없음이 정상)
select column_name from information_schema.columns
 where table_schema = 'public' and table_name = 'profiles'
   and column_name in ('is_admin', 'founding_member', 'completed_count');

-- F. 현재 클라이언트 권한 (적용 전: true 로 나오면 취약 상태)
select r.rolname,
       has_column_privilege(r.rolname, 'public.profiles', 'is_admin', 'UPDATE') as can_update_is_admin,
       has_column_privilege(r.rolname, 'public.profiles', 'is_admin', 'INSERT') as can_insert_is_admin
  from pg_roles r where r.rolname in ('anon', 'authenticated');

-- G. profiles 의 RLS 정책
select policyname, cmd, roles, qual, with_check
  from pg_policies where schemaname = 'public' and tablename = 'profiles';

-- H. profiles 에 이미 있는 트리거 (이름 충돌·동작 충돌 확인)
select tgname, pg_get_triggerdef(t.oid)
  from pg_trigger t where t.tgrelid = 'public.profiles'::regclass and not t.tgisinternal;

-- I. 보호 컬럼을 건드리는 기존 DB 함수 (authenticated 권한으로 돌면 적용 후 막힘)
select p.proname, p.prosecdef as security_definer
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public'
   and (p.prosrc ilike '%completed_count%' or p.prosrc ilike '%founding_member%' or p.prosrc ilike '%is_admin%');

-- J. 같은 이름의 객체가 이미 있는지 (있으면 대표에게 보고 후 진행)
select 'function' as kind, proname as name from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and proname in ('current_user_is_admin', 'admin_update_profile_flags',
                                            'guard_profile_protected_columns', 'profile_protected_columns')
union all
select 'table', tablename from pg_tables where schemaname = 'public' and tablename = 'admin_audit_log';

-- K. 기존 is_admin() 함수 본문 (핫픽스는 이 함수를 바꾸지 않음. 관리자 정책이 이 함수를 쓰는지 확인용)
select p.oid::regprocedure as signature, p.prosecdef as security_definer, pg_get_functiondef(p.oid) as definition
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname = 'is_admin';

-- L. 컬럼 구성이 핫픽스 검증에 쓴 24개와 같은지 (missing·extra 가 모두 비어 있어야 함)
with expected(col) as (values
  ('id'), ('phone'), ('user_type'), ('company_name'), ('business_reg_no'), ('worker_types'), ('address'),
  ('bank_name'), ('bank_account_number'), ('account_holder'), ('intro'), ('specialties'), ('career_years'),
  ('certifications'), ('portfolio_photos'), ('service_area'), ('age_range'), ('equipment'), ('is_foreign'),
  ('visa_type'), ('founding_member'), ('is_admin'), ('created_at'), ('deletion_requested_at')),
actual as (select column_name::text as col from information_schema.columns
            where table_schema = 'public' and table_name = 'profiles')
select (select count(*) from actual) as actual_count,
       (select string_agg(col, ', ') from expected where col not in (select col from actual)) as missing,
       (select string_agg(col, ', ') from actual where col not in (select col from expected)) as extra;
