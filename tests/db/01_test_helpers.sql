-- 테스트 도우미 (테스트 DB 전용)
create schema if not exists t;
grant usage on schema t to anon, authenticated, service_role;

-- sql 을 실행해 지정한 SQLSTATE 오류가 나는지 확인
create or replace function t.expect_error(p_sql text, p_code text, p_label text) returns void
language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlstate = p_code then
      raise notice 'PASS  %  (% %)', p_label, sqlstate, sqlerrm;
      return;
    end if;
    raise exception 'FAIL  %: 기대 오류 % / 실제 % (%)', p_label, p_code, sqlstate, sqlerrm;
  end;
  raise exception 'FAIL  %: 오류 % 가 나야 하는데 성공함', p_label, p_code;
end $$;

create or replace function t.ok(p_cond boolean, p_label text) returns void
language plpgsql as $$
begin
  if p_cond is distinct from true then
    raise exception 'FAIL  %', p_label;
  end if;
  raise notice 'PASS  %', p_label;
end $$;

create or replace function t.eq(p_actual anyelement, p_expected anyelement, p_label text) returns void
language plpgsql as $$
begin
  if p_actual is distinct from p_expected then
    raise exception 'FAIL  %: 기대 % / 실제 %', p_label, p_expected, p_actual;
  end if;
  raise notice 'PASS  %  (= %)', p_label, p_actual;
end $$;

grant execute on all functions in schema t to anon, authenticated, service_role;

-- 고정 테스트 사용자
insert into auth.users (id) values
  ('00000000-0000-0000-0000-00000000000a'),  -- 관리자
  ('00000000-0000-0000-0000-00000000000c'),  -- 의뢰인(고객)
  ('00000000-0000-0000-0000-000000000001'),  -- 업체 1
  ('00000000-0000-0000-0000-000000000002'),  -- 업체 2
  ('00000000-0000-0000-0000-000000000003'),  -- 업체 3
  ('00000000-0000-0000-0000-00000000000e'),  -- 공격자(일반 회원)
  ('00000000-0000-0000-0000-00000000000f')   -- 소셜 로그인 신규 회원
on conflict do nothing;

insert into public.profiles (id, phone, user_type, is_admin)
values ('00000000-0000-0000-0000-00000000000a', '01000000000', 'user', true)
on conflict (id) do nothing;

-- PortOne 결제 단건 조회 결과에서 Edge Function 이 만드는 검증 정보(p_pg)를 흉내 낸다.
-- 기본값은 "모든 것이 맞는" 결제. p_extra 로 특정 값만 바꾸거나 빼서(null) 실패 경우를 만든다.
create or replace function t.pg(p_payment_id text, p_extra jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v record;
begin
  select * into v from public.payments where payment_id = p_payment_id;
  return jsonb_strip_nulls(jsonb_build_object(
    'env', public.payment_environment(),
    'id', p_payment_id,
    'store_id', public.payment_channel_setting('store_id'),
    'channel_type', v.channel_mode,
    'channel_key', v.channel_key,
    'pg_provider', public.payment_channel_setting('pg_provider'),
    'method', v.pay_method,
    'currency', v.currency,
    'amount_total', v.amount,
    'paid_at', now(),
    'va_expires_at', v.va_expires_at)) || coalesce(p_extra, '{}'::jsonb);
end $$;
grant execute on function t.pg(text, jsonb) to anon, authenticated, service_role;

-- 격리 테스트 환경 설정(공개값만, 가짜 상점·채널 키)
create or replace function t.use_payment_env(p_env text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.app_settings (key, value) values
    ('payment_environment', to_jsonb(p_env)),
    ('payment_channel', '{"store_id":"store-test-fixture","channel_key":"channel-key-test-fixture","pg_provider":"INICIS_V2"}'::jsonb)
  on conflict (key) do update set value = excluded.value;
  -- 테스트 결제 허용 계정: 기존 시나리오용으로 현재 가짜 계정 전부 허용(허용목록 자체는 29번에서 따로 검사)
  if to_regclass('public.payment_test_accounts') is not null then
    execute 'insert into public.payment_test_accounts (user_id, note) select id, ''fixture'' from auth.users on conflict do nothing';
  end if;
end $$;
