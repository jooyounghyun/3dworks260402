-- =====================================================================
-- [읽기 전용] 핫픽스 적용 직후 확인 — 모든 항목이 기대값이어야 함
-- =====================================================================

-- 1. 클라이언트가 보호 컬럼을 쓸 수 없음 → 모두 false
select r.rolname, c.col,
       has_column_privilege(r.rolname, 'public.profiles', c.col, 'UPDATE') as can_update,
       has_column_privilege(r.rolname, 'public.profiles', c.col, 'INSERT') as can_insert
  from pg_roles r cross join (values ('is_admin'), ('founding_member'), ('completed_count')) c(col)
 where r.rolname in ('anon', 'authenticated');

-- 2. 일반 컬럼은 계속 쓸 수 있음 → 모두 true (회원가입·마이페이지 회귀 방지)
select c.col,
       has_column_privilege('authenticated', 'public.profiles', c.col, 'UPDATE') as can_update,
       has_column_privilege('authenticated', 'public.profiles', c.col, 'INSERT') as can_insert
  from (values ('phone'), ('user_type'), ('company_name'), ('business_reg_no'), ('worker_types'),
               ('address'), ('bank_name'), ('bank_account_number'), ('account_holder'), ('intro')) c(col);

-- 3. 보호 트리거 존재 → 1행
select tgname from pg_trigger
 where tgrelid = 'public.profiles'::regclass and tgname = 'trg_guard_profile_protected_columns';

-- 4. 관리자 RPC 실행 권한: authenticated 만 true, anon 은 false
select r.rolname, has_function_privilege(r.rolname,
         'public.admin_update_profile_flags(uuid, boolean, boolean, integer)', 'EXECUTE') as can_execute
  from pg_roles r where r.rolname in ('anon', 'authenticated');

-- 5. 관리자 목록이 적용 전(A)과 같은지
select id, created_at from public.profiles where is_admin is true order by created_at;
