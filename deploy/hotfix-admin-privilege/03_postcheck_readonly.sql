-- =====================================================================
-- [읽기 전용] 핫픽스 적용 직후 확인 — 모든 항목이 기대값이어야 함
-- =====================================================================

-- 1. 클라이언트가 보호 컬럼을 쓸 수 없음 → 4행, 모두 false (운영에 있는 보호 컬럼만 검사)
select r.rolname, c.column_name,
       has_column_privilege(r.rolname, 'public.profiles', c.column_name, 'UPDATE') as can_update,
       has_column_privilege(r.rolname, 'public.profiles', c.column_name, 'INSERT') as can_insert
  from pg_roles r
 cross join information_schema.columns c
 where r.rolname in ('anon', 'authenticated')
   and c.table_schema = 'public' and c.table_name = 'profiles'
   and c.column_name in ('is_admin', 'founding_member', 'completed_count');

-- 1-1. 비로그인(anon)은 profiles 어떤 컬럼도 쓸 수 없음 → 0
select count(*) as anon_writable_columns from information_schema.columns
 where table_schema = 'public' and table_name = 'profiles'
   and (has_column_privilege('anon', 'public.profiles', column_name, 'UPDATE')
     or has_column_privilege('anon', 'public.profiles', column_name, 'INSERT'));

-- 2. 일반 컬럼은 계속 쓸 수 있음 → 모두 true (회원가입·마이페이지 회귀 방지)
select c.col,
       has_column_privilege('authenticated', 'public.profiles', c.col, 'UPDATE') as can_update,
       has_column_privilege('authenticated', 'public.profiles', c.col, 'INSERT') as can_insert
  from (values ('phone'), ('user_type'), ('company_name'), ('business_reg_no'), ('worker_types'),
               ('address'), ('bank_name'), ('bank_account_number'), ('account_holder'), ('intro'),
               ('deletion_requested_at')) c(col);

-- 3. 보호 트리거 존재 → 1행
select tgname from pg_trigger
 where tgrelid = 'public.profiles'::regclass and tgname = 'trg_guard_profile_protected_columns';

-- 4. 관리자 RPC 실행 권한: authenticated 만 true, anon 은 false
select r.rolname, has_function_privilege(r.rolname,
         'public.admin_update_profile_flags(uuid, boolean, boolean)', 'EXECUTE') as can_execute
  from pg_roles r where r.rolname in ('anon', 'authenticated');

-- 5. 기존 is_admin() 함수가 그대로 있는지 → 1행 (핫픽스가 건드리지 않음)
select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname = 'is_admin';

-- 6. 관리자 목록이 적용 전(A)과 같은지
select id, created_at from public.profiles where is_admin is true order by created_at;
