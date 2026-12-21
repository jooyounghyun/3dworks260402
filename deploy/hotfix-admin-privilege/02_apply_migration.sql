-- 이 파일은 supabase/migrations/20261216000001_protect_profile_admin_fields.sql 과 동일하다 (운영 적용용 사본).
-- =====================================================================
-- REV-001 / Issue #6 — 일반 회원의 관리자 권한 상승 차단
--
-- 문제(ChatGPT DB 메타데이터 검수, 2026-12-16):
--   authenticated 역할이 public.profiles.is_admin 에 INSERT/UPDATE 권한을 가지고,
--   RLS 는 "본인 행(auth.uid() = id)" 만 검사하며 보호 트리거가 없음
--   → 로그인한 누구나 자기 행의 is_admin 을 true 로 바꿀 수 있음.
--
-- 이 마이그레이션이 하는 일 (2중 방어):
--   1) 컬럼 권한: anon/authenticated 의 테이블 단위 INSERT/UPDATE 권한을 회수하고,
--      보호 컬럼을 뺀 나머지 컬럼에만 다시 부여.
--   2) 트리거: 클라이언트 역할(anon/authenticated)이 보호 컬럼을 넣거나 바꾸면 거부.
--      서버 역할(service_role)·관리자 전용 함수(SECURITY DEFINER)는 통과.
--   3) 관리자 전용 변경 경로: public.admin_update_profile_flags() RPC + 감사 로그.
--
-- 운영 DB 사전 점검(2026-12-21, Issue #6) 반영:
--   - 운영 profiles 는 24개 컬럼이며 completed_count 가 없다. 이 파일은 completed_count 를
--     직접 참조하지 않는다(보호 목록에는 남겨 두어, 나중에 컬럼이 생기면 자동으로 보호).
--   - 컬럼 권한은 적용 시점의 실제 컬럼 목록(information_schema)으로 다시 부여하므로
--     deletion_requested_at(탈퇴 신청) 등 운영에만 있는 컬럼도 그대로 쓸 수 있다.
--   - anon 에도 INSERT/UPDATE 권한이 있었으므로 anon 은 쓰기 권한을 다시 주지 않는다.
--   - 기존 SECURITY DEFINER 함수 public.is_admin() 과 관리자 RLS 정책은 건드리지 않는다.
--
-- 주의:
--   - 테이블 단위 권한을 회수하므로, 앞으로 profiles 에 새 컬럼을 추가하면
--     그 컬럼에 대한 GRANT INSERT/UPDATE (컬럼) 도 함께 추가해야 클라이언트가 쓸 수 있음.
--   - 배포 전 운영 DB 에서 아래 "적용 전 점검 쿼리" 로 컬럼 목록을 먼저 확인할 것.
--     select column_name from information_schema.columns
--      where table_schema='public' and table_name='profiles' order by ordinal_position;
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 0. 보호 컬럼 목록 (한 곳에서 관리)
--    is_admin        : 관리자 여부
--    founding_member : 창립 멤버(수수료 면제 혜택) — 관리자만 지정
--    completed_count : 완료 건수 — 운영 DB 에는 아직 없음. 컬럼이 생기면 자동으로 보호됨
--                      (없는 컬럼은 트리거·권한 처리에서 그냥 건너뜀)
-- ---------------------------------------------------------------------
create or replace function public.profile_protected_columns()
returns text[]
language sql
immutable
set search_path = ''
as $$
  select array['is_admin', 'founding_member', 'completed_count']::text[]
$$;

-- ---------------------------------------------------------------------
-- 1. 현재 로그인 사용자가 관리자인지 (RLS 정책·RPC 에서 사용)
--    SECURITY DEFINER: profiles RLS 와 무관하게 본인 is_admin 만 조회.
-- ---------------------------------------------------------------------
create or replace function public.current_user_is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select p.is_admin from public.profiles p where p.id = auth.uid()),
    false
  )
$$;

revoke all on function public.current_user_is_admin() from public, anon, authenticated;
grant execute on function public.current_user_is_admin() to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 2. 보호 트리거
--    current_user 가 anon/authenticated 일 때만 검사한다.
--    - PostgREST(브라우저) 요청      → current_user = authenticated/anon → 검사
--    - service_role(Edge Function)   → 통과
--    - SECURITY DEFINER 관리자 함수  → current_user = 함수 소유자(postgres) → 통과
-- ---------------------------------------------------------------------
create or replace function public.guard_profile_protected_columns()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  col      text;
  new_json jsonb := to_jsonb(new);
  old_json jsonb;
  v        text;
begin
  if current_user not in ('anon', 'authenticated') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    foreach col in array public.profile_protected_columns() loop
      v := new_json ->> col;
      -- 컬럼 기본값(null / false / 0)만 허용
      if v is not null and v not in ('false', '0') then
        raise exception 'profiles.% 는 일반 회원이 설정할 수 없습니다.', col
          using errcode = '42501';
      end if;
    end loop;
  else
    old_json := to_jsonb(old);
    foreach col in array public.profile_protected_columns() loop
      if (new_json -> col) is distinct from (old_json -> col) then
        raise exception 'profiles.% 는 일반 회원이 변경할 수 없습니다.', col
          using errcode = '42501';
      end if;
    end loop;

    if new.id is distinct from old.id then
      raise exception 'profiles.id 는 변경할 수 없습니다.' using errcode = '42501';
    end if;
  end if;

  -- 회원 유형은 정해진 값만 (임의 문자열로 권한 우회 방지)
  if (new_json ->> 'user_type') is not null
     and (new_json ->> 'user_type') not in ('user', 'company', 'worker') then
    raise exception '허용되지 않은 회원 유형입니다: %', new_json ->> 'user_type'
      using errcode = '22023';
  end if;

  return new;
end;
$$;

drop trigger if exists trg_guard_profile_protected_columns on public.profiles;
create trigger trg_guard_profile_protected_columns
  before insert or update on public.profiles
  for each row execute function public.guard_profile_protected_columns();

-- ---------------------------------------------------------------------
-- 3. 컬럼 단위 권한: 보호 컬럼을 뺀 나머지 컬럼만 INSERT/UPDATE 허용
--    (PostgreSQL 은 테이블 권한이 있으면 컬럼 REVOKE 가 효과가 없으므로
--     테이블 권한을 회수한 뒤 컬럼 권한을 다시 준다.)
-- ---------------------------------------------------------------------
do $$
declare
  insert_cols text;
  update_cols text;
begin
  revoke insert, update on public.profiles from public, anon, authenticated;

  -- 테이블 권한 회수와 별개로, 보호 컬럼에 따로 준 컬럼 권한이 있으면 명시적으로 회수
  for insert_cols in
    select quote_ident(column_name) from information_schema.columns
     where table_schema = 'public' and table_name = 'profiles'
       and column_name = any (public.profile_protected_columns())
  loop
    execute format('revoke insert (%1$s), update (%1$s) on public.profiles from public, anon, authenticated',
                   insert_cols);
  end loop;

  select string_agg(quote_ident(column_name), ', ' order by ordinal_position)
    into insert_cols
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'profiles'
     and column_name <> all (public.profile_protected_columns());

  select string_agg(quote_ident(column_name), ', ' order by ordinal_position)
    into update_cols
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'profiles'
     and column_name <> all (public.profile_protected_columns())
     and column_name <> 'id';

  execute format('grant insert (%s) on public.profiles to authenticated', insert_cols);
  execute format('grant update (%s) on public.profiles to authenticated', update_cols);
end;
$$;

-- ---------------------------------------------------------------------
-- 4. 관리자 감사 로그
-- ---------------------------------------------------------------------
create table if not exists public.admin_audit_log (
  id         bigint generated always as identity primary key,
  actor_id   uuid        not null,
  action     text        not null,
  target_id  uuid,
  detail     jsonb       not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

alter table public.admin_audit_log enable row level security;

revoke all on public.admin_audit_log from anon, authenticated;
grant select on public.admin_audit_log to authenticated;

drop policy if exists admin_audit_log_admin_read on public.admin_audit_log;
create policy admin_audit_log_admin_read on public.admin_audit_log
  for select to authenticated
  using (public.current_user_is_admin());

-- ---------------------------------------------------------------------
-- 5. 관리자 전용 권한 변경 경로
--    - 호출자가 관리자가 아니면 거부
--    - 자기 자신의 관리자 권한은 해제할 수 없음(실수로 관리자 0명 되는 것 방지)
--    - null 로 넘긴 항목은 바꾸지 않음
--    - 모든 변경은 admin_audit_log 에 기록
--    - 운영 스키마에 맞춰 is_admin·founding_member 만 다룸 (completed_count 없음)
-- ---------------------------------------------------------------------
-- 이전 개발본(4개 인자, completed_count 포함)이 설치된 DB 에서도 다시 적용할 수 있게 정리
drop function if exists public.admin_update_profile_flags(uuid, boolean, boolean, integer);

create or replace function public.admin_update_profile_flags(
  p_target_id       uuid,
  p_is_admin        boolean default null,
  p_founding_member boolean default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor  uuid := auth.uid();
  v_before jsonb;
  v_after  jsonb;
begin
  if v_actor is null or not public.current_user_is_admin() then
    raise exception '관리자만 사용할 수 있습니다.' using errcode = '42501';
  end if;

  if p_target_id is null then
    raise exception '대상 회원이 지정되지 않았습니다.' using errcode = '22023';
  end if;

  if p_is_admin is false and p_target_id = v_actor then
    raise exception '자기 자신의 관리자 권한은 해제할 수 없습니다.' using errcode = '42501';
  end if;

  select jsonb_build_object('is_admin', p.is_admin, 'founding_member', p.founding_member)
    into v_before
    from public.profiles p
   where p.id = p_target_id
   for update;

  if v_before is null then
    raise exception '회원을 찾을 수 없습니다.' using errcode = 'P0002';
  end if;

  update public.profiles p
     set is_admin        = coalesce(p_is_admin, p.is_admin),
         founding_member = coalesce(p_founding_member, p.founding_member)
   where p.id = p_target_id
  returning jsonb_build_object('is_admin', p.is_admin, 'founding_member', p.founding_member)
    into v_after;

  insert into public.admin_audit_log (actor_id, action, target_id, detail)
  values (v_actor, 'update_profile_flags', p_target_id,
          jsonb_build_object('before', v_before, 'after', v_after));

  return v_after;
end;
$$;

revoke all on function public.admin_update_profile_flags(uuid, boolean, boolean)
  from public, anon, authenticated;
grant execute on function public.admin_update_profile_flags(uuid, boolean, boolean)
  to authenticated;

-- profile_protected_columns() 는 보호 트리거가 클라이언트 역할로 호출하므로
-- 실행 권한을 회수하지 않는다(고정된 컬럼 이름 목록만 돌려줌).

commit;
