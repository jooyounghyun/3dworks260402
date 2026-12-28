-- =====================================================================
-- 테스트 전용: 운영 DB 와 비슷한 "수정 전" 상태를 로컬 PostgreSQL 에 재현
--  - Supabase 역할(anon / authenticated / service_role)과 auth.uid()
--  - 화면 코드(main.js, admin.html)가 쓰는 컬럼으로 만든 profiles / work_requests / offers
--  - ChatGPT DB 메타데이터 검수 결과를 그대로 재현:
--      authenticated 에 테이블 전체 INSERT/UPDATE 권한(→ is_admin 컬럼 권한 true),
--      RLS 본인 INSERT/UPDATE (auth.uid() = id), 보호 트리거 없음
-- 운영 DB 에는 절대 적용하지 말 것.
-- =====================================================================
create extension if not exists pgcrypto;

do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;

create schema if not exists auth;
grant usage on schema auth to anon, authenticated, service_role;
grant usage on schema public to anon, authenticated, service_role;

create table if not exists auth.users (id uuid primary key);

create or replace function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;

-- Supabase 기본: public 의 새 테이블·함수에 anon/authenticated/service_role 권한 자동 부여
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

create table public.profiles (
  id uuid primary key references auth.users(id),
  phone text,
  user_type text default 'user',
  company_name text,
  business_reg_no text,
  worker_types text[],
  address text,
  bank_name text,
  bank_account_number text,
  account_holder text,
  intro text,
  specialties text[],
  career_years integer,
  certifications text,
  portfolio_photos text[],
  service_area text,
  age_range text,
  equipment text,
  is_foreign boolean default false,
  visa_type text,
  founding_member boolean default false,
  is_admin boolean default false,
  created_at timestamptz default now(),
  deletion_requested_at timestamptz
);
-- 운영 사전 점검(2026-12-21, Issue #6) 기준 24개 컬럼: completed_count 는 운영에 없음,
-- deletion_requested_at(탈퇴 신청, main.js 가 본인 행에 기록)은 있음.
-- 운영의 SECURITY DEFINER 함수 is_admin() 과 관리자 정책을 재현 (정확한 본문은 사전 점검 K 로 확인)
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select p.is_admin from public.profiles p where p.id = auth.uid()), false)
$$;
alter table public.profiles enable row level security;
create policy profiles_select_own on public.profiles for select to authenticated using (auth.uid() = id);
create policy profiles_insert_own on public.profiles for insert to authenticated with check (auth.uid() = id);
create policy profiles_update_own on public.profiles for update to authenticated using (auth.uid() = id);
create policy profiles_admin_select on public.profiles for select to authenticated using (public.is_admin());
-- 업체 정보 조회(의뢰자가 견적 업체 확인): 테스트에서는 업체·작업자 프로필 조회 허용으로 근사
create policy profiles_select_company on public.profiles for select to authenticated
  using (user_type in ('company', 'worker'));
-- 운영 F 블록: anon·authenticated 모두 is_admin 쓰기 권한 true. 컬럼 단위로 따로 준 권한도 남아 있는 경우를 가정
grant insert (is_admin, founding_member), update (is_admin, founding_member) on public.profiles to anon, authenticated;

create table public.work_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  request_type text,
  status text not null default 'pending',
  payload jsonb,
  photo_urls text[],
  created_at timestamptz default now()
);
-- 운영 제약(REV-005 확인): 5개 값만 허용, disputed 없음
alter table public.work_requests add constraint work_requests_status_check
  check (status in ('pending', 'payment_pending', 'matched', 'completed', 'cancelled'));
alter table public.work_requests enable row level security;
create policy wr_owner_all on public.work_requests for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy wr_read_pending on public.work_requests for select to authenticated using (status = 'pending');
-- 관리자 화면(admin.html)이 상태를 바꾸는 경로를 재현
create policy wr_admin_all on public.work_requests for all to authenticated
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin))
  with check (true);

create table public.offers (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.work_requests(id),
  company_id uuid not null references auth.users(id),
  price text,
  available_date text,
  note text,
  status text not null default 'pending',
  created_at timestamptz default now()
);
alter table public.offers enable row level security;
create policy offers_company_insert on public.offers for insert to authenticated with check (company_id = auth.uid());
create policy offers_read on public.offers for select to authenticated using (
  company_id = auth.uid() or exists (select 1 from public.work_requests w where w.id = request_id and w.user_id = auth.uid()));
create policy offers_update on public.offers for update to authenticated using (
  company_id = auth.uid() or exists (select 1 from public.work_requests w where w.id = request_id and w.user_id = auth.uid()));
-- 관리자 화면에서 다른 회원의 founding_member 를 바꾸던 기존 경로(수정 전 상태)를 재현
create policy profiles_admin_update on public.profiles for update to authenticated
  using (public.is_admin());

-- 운영 messages 테이블(컬럼은 운영과 같게). 운영 정책 이름·내용을 몰라서 "누구나 읽고 쓰기" 정책이 있다고 가정
create table public.messages (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.work_requests(id),
  offer_id uuid references public.offers(id),
  sender_id uuid not null,
  sender_role text not null,
  content text,
  created_at timestamptz not null default now()
);
alter table public.messages enable row level security;
create policy messages_legacy_open on public.messages for all to authenticated using (true) with check (true);
grant select, insert, update, delete on public.messages to authenticated;

-- 운영 고객 문의 테이블(화면 코드가 쓰는 컬럼)
create table public.support_inquiries (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  content text not null,
  photo_urls text[],
  created_at timestamptz not null default now()
);
alter table public.support_inquiries enable row level security;
create policy support_inquiries_own on public.support_inquiries for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert on public.support_inquiries to authenticated;

-- Supabase Realtime publication (운영에는 있음, messages 는 미등록)
create publication supabase_realtime;
