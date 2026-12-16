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
  completed_count integer default 0,
  is_admin boolean default false,
  created_at timestamptz default now()
);
alter table public.profiles enable row level security;
create policy profiles_read on public.profiles for select to authenticated using (true);
create policy profiles_insert_own on public.profiles for insert to authenticated with check (auth.uid() = id);
create policy profiles_update_own on public.profiles for update to authenticated using (auth.uid() = id) with check (auth.uid() = id);

create table public.work_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  request_type text,
  status text not null default 'pending',
  payload jsonb,
  photo_urls text[],
  created_at timestamptz default now()
);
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
  using (exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_admin));
