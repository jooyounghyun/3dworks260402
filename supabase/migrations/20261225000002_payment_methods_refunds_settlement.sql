-- =====================================================================
-- REV-002: 결제수단(카드·실시간 계좌이체·가상계좌) · 가상계좌 상태 · 환불 요청/승인 · 정산 원장 · 지급대행 잠금
--
-- 원칙
--   - 허용 결제수단은 서버 설정(app_settings.payment_methods_enabled)에만 있다. 기본값은 카드만.
--   - 결제 환경(app_settings.payment_environment): disabled(기본) | test | live.
--       disabled: 결제 준비·확정·발급 기록 모두 차단(운영 프로젝트는 실연동 승인 전까지 이 값).
--       test    : 격리된 테스트 프로젝트에서만 사용. TEST 채널 결제만 처리.
--       live    : 대표 승인 후 운영. LIVE 채널 결제만 처리.
--     "LIVE 꺼짐"만으로 TEST 결제가 운영 의뢰를 매칭하지 못하게 운영은 disabled 로 전체 차단한다.
--   - 결제 준비 때 환경·채널(TEST/LIVE)·채널 키를 결제 기록에 고정(스냅샷)하고, 이후 모든 상태 변경
--     (PAID, 가상계좌 발급, 실패, 취소·부분취소)에서 PortOne 조회 결과의 결제 ID·상점·채널 종류·채널 키·
--     PG사·결제수단과 현재 서버 환경을 비교한다. 하나라도 없거나 다르면 바꾸지 않고 검토 대상.
--   - 가상계좌 발급은 결제가 아니다. PAID 확인 전에는 매칭을 확정하지 않는다.
--   - 가상계좌 입금은 PortOne 이 알려준 입금 시각(paidAt)과 입금 기한(expiredAt)으로 판정한다.
--     웹훅이 늦게 와도 기한 안 입금이면 정상, 기한 뒤 입금이거나 시각 정보가 없으면 검토 대상.
--   - 인력 결제는 확정된 모집 공고 금액으로만 계산(작업자 견적 금액·요청값 무시).
--   - 환불은 요청 → 관리자 승인 → 처리(PG 취소 API, 개발 단계는 모의) → PortOne 재조회로 기록.
--   - 실제 계좌번호·서류·API Secret 은 DB·저장소·로그에 저장하지 않는다(환불계좌는 은행·끝 4자리만).
--   - 지급(송금)은 payouts_enabled=false 인 동안 요청 자체가 거부된다.
--
-- 전제: 20261216000001, 20261216000002, 20261217000001, 20261225000001 먼저 적용.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 0. 설정
-- ---------------------------------------------------------------------
insert into public.app_settings (key, value) values
  ('payment_methods_enabled', '["CARD"]'::jsonb),   -- 승인된 수단만 대표 승인 후 추가: CARD, TRANSFER, VIRTUAL_ACCOUNT
  ('payment_environment', '"disabled"'::jsonb),     -- disabled | test(격리 테스트 프로젝트 전용) | live(대표 승인 후)
  ('payment_channel', '{}'::jsonb),                 -- 공개값만: {"store_id","channel_key","pg_provider":"INICIS_V2"}. 비밀키 아님
  ('virtual_account_valid_hours', '24'::jsonb),     -- 가상계좌 입금 기한(시간). 대표 확인 필요
  ('refunds_live_enabled', 'false'::jsonb)          -- 실제 PG 취소 호출. false 면 모의 처리만
on conflict (key) do nothing;

-- 현재 결제 환경. 값이 없거나 이상하면 disabled(차단)
create or replace function public.payment_environment()
returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select case when value #>> '{}' in ('test', 'live') then value #>> '{}' end
                     from public.app_settings where key = 'payment_environment'), 'disabled')
$$;
revoke all on function public.payment_environment() from public, anon;
grant execute on function public.payment_environment() to authenticated, service_role;

-- 허용 채널(공개값). 상점 ID·채널 키·PG사 중 하나라도 비면 결제 불가
create or replace function public.payment_channel_setting(p_field text)
returns text
language sql stable security definer set search_path = '' as $$
  select nullif(btrim((select value ->> p_field from public.app_settings where key = 'payment_channel')), '')
$$;
revoke all on function public.payment_channel_setting(text) from public, anon, authenticated;

create or replace function public.payments_open()
returns boolean
language sql stable security definer set search_path = '' as $$
  select public.payment_environment() in ('test', 'live')
     and public.payment_channel_setting('store_id') is not null
     and public.payment_channel_setting('channel_key') is not null
     and public.payment_channel_setting('pg_provider') is not null
$$;
revoke all on function public.payments_open() from public, anon;
grant execute on function public.payments_open() to authenticated, service_role;

-- 테스트 결제 허용 계정(REV-005 검수 P0). test 환경에서는 이 목록의 계정만 결제를 시작할 수 있다.
--   브라우저 역할(anon/authenticated)은 읽기·쓰기 모두 불가. SQL Editor(postgres) 또는 service_role 로만 관리.
create table if not exists public.payment_test_accounts (
  user_id   uuid primary key references auth.users(id) on delete cascade,
  note      text,
  added_at  timestamptz not null default now()
);
alter table public.payment_test_accounts enable row level security;
revoke all on public.payment_test_accounts from public, anon, authenticated;
grant all on public.payment_test_accounts to service_role;

-- 지금 호출한 사람이 결제를 시작할 수 있는가
--   live: 누구나(로그인 필요는 각 함수가 확인) / test: 허용 계정만, 서버 역할은 허용 / disabled: 아무도
create or replace function public.payment_caller_allowed()
returns boolean
language sql stable security definer set search_path = '' as $$
  select case public.payment_environment()
    when 'live' then true
    when 'test' then coalesce(current_setting('role', true), '') not in ('anon', 'authenticated')
                     or exists (select 1 from public.payment_test_accounts a where a.user_id = auth.uid())
    else false end
$$;
revoke all on function public.payment_caller_allowed() from public, anon;
grant execute on function public.payment_caller_allowed() to authenticated, service_role;

-- 화면에 보여줄 결제 설정(비밀 아님). enabled=false 면 화면은 결제를 시작하지 않는다(카드 기본값으로 넘어가지 않음).
-- test 환경에서 허용 계정이 아니면 상점 ID·채널 키를 내려주지 않는다.
create or replace function public.payment_public_config()
returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'enabled', public.payments_open() and public.payment_caller_allowed(),
    'environment', public.payment_environment(),
    'live', public.payment_environment() = 'live',
    'store_id', case when public.payments_open() and public.payment_caller_allowed() then public.payment_channel_setting('store_id') end,
    'channel_key', case when public.payments_open() and public.payment_caller_allowed() then public.payment_channel_setting('channel_key') end,
    'methods', coalesce((select value from public.app_settings where key = 'payment_methods_enabled'), '["CARD"]'::jsonb),
    'virtual_account_valid_hours', coalesce((select value from public.app_settings where key = 'virtual_account_valid_hours'), '24'::jsonb))
$$;
revoke all on function public.payment_public_config() from public, anon;
grant execute on function public.payment_public_config() to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 1. 결제 기록 확장
-- ---------------------------------------------------------------------
alter table public.payments
  add column if not exists pay_method     text not null default 'CARD',
  add column if not exists channel_mode   text not null default 'TEST',
  add column if not exists va_issued_at   timestamptz,
  add column if not exists va_expires_at  timestamptz,
  add column if not exists va_bank        text,
  add column if not exists environment    text,          -- 결제 준비 당시 환경(test | live)
  add column if not exists channel_key    text,          -- 결제 준비 당시 허용 채널 키(공개값)
  add column if not exists pg_paid_at     timestamptz,   -- PortOne 이 알려준 결제(입금) 시각
  add column if not exists review_reason  text,          -- 상태와 별개로 관리자 확인이 필요한 사유(취소 금액 이상 등)
  add column if not exists review_flagged_at timestamptz, -- null 이 아니면 운영센터 '확인 필요'에 포함
  add column if not exists is_test        boolean generated always as (channel_mode = 'TEST') stored;

alter table public.payments drop constraint if exists payments_pay_method_check;
alter table public.payments add constraint payments_pay_method_check
  check (pay_method in ('CARD', 'TRANSFER', 'VIRTUAL_ACCOUNT'));
alter table public.payments drop constraint if exists payments_channel_mode_check;
alter table public.payments add constraint payments_channel_mode_check
  check (channel_mode in ('TEST', 'LIVE'));

alter table public.payments drop constraint if exists payments_status_check;
alter table public.payments add constraint payments_status_check
  check (status in ('ready', 'virtual_account_issued', 'expired', 'paid', 'failed', 'cancelled',
                    'amount_mismatch', 'duplicate_paid', 'needs_review',
                    'refund_pending', 'refunded', 'partially_refunded'));

-- ---------------------------------------------------------------------
-- 2. 결제 준비 (인력 = 확정 공고 금액, 팀 = 선택 견적 금액) + 결제수단 검증
-- ---------------------------------------------------------------------
drop function if exists public.create_payment_intent(uuid);
drop function if exists public.create_payment_intent(uuid, text);
create function public.create_payment_intent(p_request_id uuid, p_pay_method text default 'CARD')
returns table (payment_id text, amount integer, order_name text, breakdown jsonb)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid        uuid := auth.uid();
  v_req        record;
  v_kind       text;
  v_policy     public.fee_policies;
  v_post       public.manpower_postings;
  v_method     text := upper(coalesce(p_pay_method, ''));
  v_env        text := public.payment_environment();
  v_mode       text := case when public.payment_environment() = 'live' then 'LIVE' else 'TEST' end;
  v_ckey       text := public.payment_channel_setting('channel_key');
  v_fee_on     boolean := public.setting_enabled('manpower_worker_fee_enabled');
  v_offer_ids  uuid[];
  v_cnt        integer;
  v_cnt_priced integer;
  v_days       integer := 1;
  v_lines      jsonb := '[]'::jsonb;
  v_labor      bigint := 0;
  v_business   bigint := 0;
  v_total      bigint;
  v_fee        bigint;
  v_fee_preview bigint;
  v_gross      bigint;
  v_breakdown  jsonb;
  v_payment_id text;
  v_order_name text;
  v_item       jsonb;
  o            record;
  v_existing   record;
begin
  if v_uid is null then
    raise exception '로그인이 필요합니다.' using errcode = '42501';
  end if;
  if not public.payments_open() then
    raise exception '결제가 아직 열리지 않았습니다. (결제 환경 미설정)' using errcode = '55000';
  end if;
  if not public.payment_caller_allowed() then
    raise exception '테스트 결제는 승인된 테스트 계정만 할 수 있습니다.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.app_settings s, jsonb_array_elements_text(s.value) m
                  where s.key = 'payment_methods_enabled' and m = v_method) then
    raise exception '사용할 수 없는 결제수단입니다.' using errcode = '22023';
  end if;

  select wr.id, wr.user_id, wr.status, wr.request_type, wr.payload
    into v_req
    from public.work_requests wr
   where wr.id = p_request_id
   for update;

  if not found or v_req.user_id is distinct from v_uid then
    raise exception '결제할 의뢰를 찾을 수 없습니다.' using errcode = '42501';
  end if;
  if v_req.status <> 'payment_pending' then
    raise exception '결제 대기 상태의 의뢰만 결제할 수 있습니다.' using errcode = '22023';
  end if;
  if exists (select 1 from public.payments p
              where p.request_id = p_request_id
                and p.status in ('paid', 'refund_pending', 'partially_refunded')) then
    raise exception '이미 결제가 완료된 의뢰입니다.' using errcode = '22023';
  end if;
  if exists (select 1 from public.payments p
              where p.request_id = p_request_id and p.status = 'virtual_account_issued'
                and (p.va_expires_at is null or p.va_expires_at > now())) then
    raise exception '입금 대기 중인 가상계좌가 있습니다. 입금 기한이 지난 뒤 다시 결제해주세요.' using errcode = '22023';
  end if;

  v_kind := case when v_req.request_type = 'manpower' then 'manpower' else 'team' end;
  v_policy := public.active_fee_policy(v_kind);
  if v_policy.id is null then
    raise exception '적용할 수수료 정책이 없습니다.' using errcode = '22023';
  end if;

  select array_agg(x.id order by x.id), count(*), count(x.price_amount)
    into v_offer_ids, v_cnt, v_cnt_priced
    from public.offers x
   where x.request_id = p_request_id and x.status = 'selected';

  if coalesce(v_cnt, 0) = 0 then
    raise exception '선택한 견적이 없습니다.' using errcode = '22023';
  end if;

  if v_kind = 'manpower' then
    -- 확정된 모집 공고 금액만 사용. offers.price_amount 와 요청 payload 의 금액·일수는 쓰지 않는다.
    select * into v_post from public.manpower_postings mp where mp.request_id = p_request_id for update;
    if v_post.request_id is null then
      raise exception '모집 조건이 확정되지 않은 인력 요청은 결제할 수 없습니다.' using errcode = '22023';
    end if;
    v_days := v_post.work_days;

    for o in select x.id, x.company_id, x.posting_item_key, x.posting_version
               from public.offers x
              where x.request_id = p_request_id and x.status = 'selected'
              order by x.id loop
      if o.posting_version is distinct from v_post.version then
        raise exception '바뀐 모집 조건에 동의하지 않은 작업자가 선택되어 있습니다.' using errcode = '22023';
      end if;
      select e into v_item from jsonb_array_elements(v_post.items) e where e ->> 'key' = o.posting_item_key;
      if v_item is null then
        raise exception '공고에 없는 작업으로 선택된 작업자가 있습니다.' using errcode = '22023';
      end if;
      v_gross := (v_item ->> 'labor_wage')::bigint * v_days;
      v_fee_preview := public.calc_manpower_worker_fee(v_gross, v_policy.params);
      v_fee := case when v_fee_on then v_fee_preview else 0 end;
      v_labor := v_labor + v_gross;
      v_lines := v_lines || jsonb_build_object(
        'offer_id', o.id, 'payee_id', o.company_id, 'item_key', o.posting_item_key,
        'unit_labor', (v_item ->> 'labor_wage')::integer, 'days', v_days,
        'gross_amount', v_gross, 'payee_fee', v_fee, 'payee_fee_preview', v_fee_preview,
        'payout_amount', v_gross - v_fee);
    end loop;

    if exists (select 1 from jsonb_array_elements(v_post.items) e
                where (select count(*) from public.offers x
                        where x.request_id = p_request_id and x.status = 'selected'
                          and x.posting_item_key = e ->> 'key') > (e ->> 'count')::integer) then
      raise exception '모집 인원보다 많이 선택되었습니다.' using errcode = '22023';
    end if;

    v_business := v_post.business_fee_per_worker_day::bigint * v_cnt * v_days;
    v_total := v_labor + v_business;
    v_breakdown := jsonb_build_object(
      'service_kind', 'manpower', 'policy_id', v_policy.id, 'policy_version', v_policy.version,
      'posting_version', v_post.version, 'rate_card_id', v_post.rate_card_id,
      'workers', v_cnt, 'days', v_days,
      'labor_total', v_labor, 'business_fee', v_business, 'customer_total', v_total,
      'worker_fee_enabled', v_fee_on,
      'payee_fee_total', (select coalesce(sum((l ->> 'payee_fee')::bigint), 0) from jsonb_array_elements(v_lines) l),
      'payee_fee_preview_total', (select coalesce(sum((l ->> 'payee_fee_preview')::bigint), 0) from jsonb_array_elements(v_lines) l),
      'lines', v_lines);
    v_order_name := '3D해결사 인력 매칭 (' || v_cnt || '명 · ' || v_days || '일)';
  else
    if v_cnt_priced < v_cnt then
      raise exception '금액(숫자)이 등록되지 않은 견적이 있어 결제를 시작할 수 없습니다. 고객센터로 문의해주세요.'
        using errcode = '22023';
    end if;
    for o in select x.id, x.company_id, x.price_amount
               from public.offers x
              where x.request_id = p_request_id and x.status = 'selected'
              order by x.id loop
      v_gross := o.price_amount::bigint;
      v_fee := public.calc_team_contractor_fee(v_gross, v_policy.params);
      v_labor := v_labor + v_gross;
      v_lines := v_lines || jsonb_build_object(
        'offer_id', o.id, 'payee_id', o.company_id,
        'gross_amount', v_gross, 'payee_fee', v_fee, 'payout_amount', v_gross - v_fee);
    end loop;
    v_total := v_labor;  -- 의뢰자 수수료 없음
    v_breakdown := jsonb_build_object(
      'service_kind', 'team', 'policy_id', v_policy.id, 'policy_version', v_policy.version,
      'contract_total', v_labor, 'customer_fee', 0, 'customer_total', v_total,
      'payee_fee_total', (select coalesce(sum((l ->> 'payee_fee')::bigint), 0) from jsonb_array_elements(v_lines) l),
      'lines', v_lines);
    v_order_name := '3D해결사 공사 대금 (' || v_cnt || '건)';
  end if;

  if v_total <= 0 or v_total > 1000000000 then
    raise exception '결제 금액이 올바르지 않습니다.' using errcode = '22023';
  end if;

  -- 중복 결제 방지: 같은 조건·같은 수단의 최근 결제 준비를 재사용
  select p.payment_id, p.amount, p.order_name, p.breakdown
    into v_existing
    from public.payments p
   where p.request_id = p_request_id
     and p.status = 'ready'
     and p.amount = v_total
     and p.offer_ids = v_offer_ids
     and p.fee_policy_id = v_policy.id
     and p.pay_method = v_method
     and p.channel_mode = v_mode
     and p.environment = v_env
     and p.channel_key = v_ckey
     and p.breakdown = v_breakdown
     and p.created_at > now() - interval '30 minutes'
   order by p.created_at desc
   limit 1;
  if found then
    return query select v_existing.payment_id, v_existing.amount, v_existing.order_name, v_existing.breakdown;
    return;
  end if;

  v_payment_id := 'pay-' || replace(gen_random_uuid()::text, '-', '');
  insert into public.payments (payment_id, request_id, user_id, amount, offer_ids, order_name,
                               service_kind, fee_policy_id, breakdown, pay_method, channel_mode,
                               environment, channel_key)
  values (v_payment_id, p_request_id, v_uid, v_total::integer, v_offer_ids, v_order_name,
          v_kind, v_policy.id, v_breakdown, v_method, v_mode, v_env, v_ckey);

  return query select v_payment_id, v_total::integer, v_order_name, v_breakdown;
end;
$$;

revoke all on function public.create_payment_intent(uuid, text) from public, anon, authenticated;
grant execute on function public.create_payment_intent(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 3. PortOne 조회 결과 검증 (모든 상태 변경 경로 공통)
--    p_pg (Edge Function 이 PortOne 결제 단건 조회 결과에서 만든 값, 서버 전용 함수에만 전달):
--      env          Edge Function 비밀 설정 PORTONE_ENV (test | live)
--      id           PortOne 결제 ID (요청한 paymentId 와 같아야 함)
--      store_id     결제 상점 ID
--      channel_type TEST | LIVE,  channel_key  채널 키,  pg_provider  PG사 (예: INICIS_V2)
--      method       CARD | TRANSFER | VIRTUAL_ACCOUNT | UNKNOWN
--      paid_at      결제(입금) 시각, va_expires_at / va_issued_at / va_bank 가상계좌 정보
-- ---------------------------------------------------------------------
create or replace function public.try_timestamptz(p text)
returns timestamptz
language plpgsql immutable set search_path = '' as $$
begin
  if p is null or btrim(p) = '' then return null; end if;
  return p::timestamptz;
exception when others then
  return null;
end $$;

-- 문제가 없으면 null, 있으면 사유. 하나라도 빠지면 문제로 본다(fail-closed).
create or replace function public.pg_identity_problem(p_pay public.payments, p_pg jsonb)
returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  v_env text := public.payment_environment();
begin
  if v_env not in ('test', 'live') then return 'payments disabled on server'; end if;
  if p_pg is null or jsonb_typeof(p_pg) <> 'object' then return 'missing PG data'; end if;
  if coalesce(p_pg ->> 'env', '') <> v_env then
    return format('edge env %s does not match server env %s', coalesce(p_pg ->> 'env', 'missing'), v_env);
  end if;
  if p_pay.environment is distinct from v_env then
    return format('payment prepared in env %s, server env %s', coalesce(p_pay.environment, 'missing'), v_env);
  end if;
  if coalesce(p_pg ->> 'id', '') <> p_pay.payment_id then return 'PG payment id mismatch'; end if;
  if coalesce(p_pg ->> 'store_id', '') = '' or p_pg ->> 'store_id' is distinct from public.payment_channel_setting('store_id') then
    return 'store mismatch';
  end if;
  if coalesce(p_pg ->> 'channel_type', '') <> p_pay.channel_mode then
    return format('channel type mismatch: expected %s, got %s', p_pay.channel_mode, coalesce(p_pg ->> 'channel_type', 'missing'));
  end if;
  if coalesce(p_pg ->> 'channel_key', '') = '' or p_pg ->> 'channel_key' is distinct from p_pay.channel_key then
    return 'channel key mismatch';
  end if;
  if coalesce(p_pg ->> 'pg_provider', '') = '' or p_pg ->> 'pg_provider' is distinct from public.payment_channel_setting('pg_provider') then
    return 'pg provider mismatch';
  end if;
  return null;
end $$;
revoke all on function public.pg_identity_problem(public.payments, jsonb) from public, anon, authenticated;

-- 결제수단·통화·결제 요청 금액(PortOne amount.total)이 결제 준비 때 값과 같은지. 값이 없으면 문제로 본다.
create or replace function public.pg_amount_problem(p_pay public.payments, p_pg jsonb)
returns text
language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce(p_pg ->> 'method', '') <> p_pay.pay_method then
    return format('method mismatch: expected %s, got %s', p_pay.pay_method, coalesce(p_pg ->> 'method', 'missing'));
  end if;
  if coalesce(p_pg ->> 'currency', '') <> p_pay.currency then
    return format('currency mismatch: expected %s, got %s', p_pay.currency, coalesce(p_pg ->> 'currency', 'missing'));
  end if;
  if jsonb_typeof(p_pg -> 'amount_total') is distinct from 'number' or (p_pg ->> 'amount_total')::numeric <> p_pay.amount then
    return format('amount total mismatch: expected %s, got %s', p_pay.amount, coalesce(p_pg ->> 'amount_total', 'missing'));
  end if;
  return null;
end $$;
revoke all on function public.pg_amount_problem(public.payments, jsonb) from public, anon, authenticated;

-- 상태는 그대로 두고 관리자 확인 표시만(이미 확정된 결제 등)
create or replace function public.flag_payment_review(p_id uuid, p_reason text)
returns void
language sql security definer set search_path = '' as $$
  update public.payments set review_reason = left(p_reason, 500), review_flagged_at = coalesce(review_flagged_at, now()), updated_at = now()
   where id = p_id
$$;
revoke all on function public.flag_payment_review(uuid, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4. 결제 확정 (service_role 전용)
-- ---------------------------------------------------------------------
drop function if exists public.confirm_payment_match(text, integer, text, text, text);
drop function if exists public.confirm_payment_match(text, integer, text, text, text, text, text);
create or replace function public.confirm_payment_match(
  p_payment_id     text,
  p_paid_amount    integer,
  p_currency       text,
  p_pg_tx_id       text,
  p_portone_status text,
  p_pg             jsonb
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pay         public.payments%rowtype;
  v_req_status  text;
  v_current_ids uuid[];
  v_reason      text;
  v_paid_at     timestamptz := public.try_timestamptz(p_pg ->> 'paid_at');
  v_expires     timestamptz;
  l             jsonb;
begin
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then
    return 'not_found';
  end if;
  if v_pay.status = 'paid' then
    return 'already_paid';
  end if;
  if v_pay.status not in ('ready', 'failed', 'virtual_account_issued', 'expired') then
    return 'invalid_state';
  end if;

  -- 결제 ID·상점·채널·PG사·환경이 하나라도 다르거나 없으면 매칭하지 않음
  v_reason := public.pg_identity_problem(v_pay, p_pg);
  if v_reason is null and (p_paid_amount is distinct from v_pay.amount or coalesce(p_currency, '') <> v_pay.currency) then
    update public.payments
       set status = 'amount_mismatch', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, pg_paid_at = v_paid_at,
           failure_reason = format('expected %s %s, got %s %s', v_pay.amount, v_pay.currency, p_paid_amount, p_currency),
           updated_at = now()
     where id = v_pay.id;
    return 'amount_mismatch';
  end if;

  if v_reason is null and coalesce(p_pg ->> 'method', '') is distinct from v_pay.pay_method then
    v_reason := format('method mismatch: expected %s, got %s', v_pay.pay_method, coalesce(p_pg ->> 'method', 'missing'));
  end if;
  -- 가상계좌: PortOne 의 입금 시각과 입금 기한으로 판정 (웹훅 도착 시각·만료 작업 여부와 무관)
  if v_reason is null and v_pay.pay_method = 'VIRTUAL_ACCOUNT' then
    v_expires := coalesce(public.try_timestamptz(p_pg ->> 'va_expires_at'), v_pay.va_expires_at);
    if v_paid_at is null or v_expires is null then
      v_reason := 'virtual account deposit time or expiry missing';
    elsif v_paid_at > v_expires then
      v_reason := format('deposit after virtual account expiry (paid %s, expired %s)', v_paid_at, v_expires);
    end if;
  elsif v_reason is null and v_pay.status = 'expired' then
    v_reason := 'non virtual account payment in expired state';
  end if;
  if v_reason is not null then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, pg_paid_at = v_paid_at, failure_reason = left(v_reason, 500), updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  select wr.status into v_req_status from public.work_requests wr where wr.id = v_pay.request_id for update;

  if exists (select 1 from public.payments p
              where p.request_id = v_pay.request_id and p.id <> v_pay.id
                and p.status in ('paid', 'refund_pending', 'partially_refunded')) then
    update public.payments
       set status = 'duplicate_paid', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, pg_paid_at = v_paid_at, failure_reason = 'request already paid', updated_at = now()
     where id = v_pay.id;
    return 'duplicate_paid';
  end if;

  if v_req_status is distinct from 'payment_pending' then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, pg_paid_at = v_paid_at,
           failure_reason = 'request status is ' || coalesce(v_req_status, 'missing'), updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  select array_agg(o.id order by o.id) into v_current_ids
    from public.offers o where o.request_id = v_pay.request_id and o.status = 'selected';
  if v_current_ids is distinct from v_pay.offer_ids then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, pg_paid_at = v_paid_at, failure_reason = 'selected offers changed', updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  update public.payments
     set status = 'paid', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
         portone_status = p_portone_status, failure_reason = null,
         paid_at = coalesce(v_paid_at, now()), pg_paid_at = v_paid_at, updated_at = now()
   where id = v_pay.id;

  update public.work_requests set status = 'matched' where id = v_pay.request_id;

  if v_pay.breakdown is not null then
    for l in select * from jsonb_array_elements(v_pay.breakdown -> 'lines') loop
      insert into public.settlements (payment_id, request_id, offer_id, payee_id, service_kind, fee_policy_id,
                                      gross_amount, payee_fee, payout_amount)
      values (v_pay.id, v_pay.request_id, (l ->> 'offer_id')::uuid, (l ->> 'payee_id')::uuid,
              v_pay.service_kind, v_pay.fee_policy_id,
              (l ->> 'gross_amount')::integer, (l ->> 'payee_fee')::integer, (l ->> 'payout_amount')::integer)
      on conflict (payment_id, offer_id) do nothing;
    end loop;
  end if;

  return 'matched';
end;
$$;
revoke all on function public.confirm_payment_match(text, integer, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.confirm_payment_match(text, integer, text, text, text, jsonb) to service_role;

-- ---------------------------------------------------------------------
-- 5. 가상계좌 발급 기록 / 만료 처리 (service_role 전용)
--    늦게 온 발급 웹훅(이미 PAID)·중복 웹훅은 상태를 되돌리지 않는다.
--    입금 계좌번호는 저장하지 않는다(은행·기한만). 고객에게는 payment-complete 가 그때그때 조회해 보여준다.
-- ---------------------------------------------------------------------
drop function if exists public.record_virtual_account_issued(text, integer, text, timestamptz, text, text);
create or replace function public.record_virtual_account_issued(
  p_payment_id   text,
  p_amount       integer,
  p_currency     text,
  p_pg           jsonb
)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_pay     public.payments%rowtype;
  v_reason  text;
  v_expires timestamptz := public.try_timestamptz(p_pg ->> 'va_expires_at');
begin
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then return 'not_found'; end if;
  if v_pay.status = 'virtual_account_issued' then return 'already_issued'; end if;
  if v_pay.status in ('paid', 'refund_pending', 'refunded', 'partially_refunded') then return 'already_paid'; end if;
  if v_pay.status <> 'ready' then return 'invalid_state'; end if;

  v_reason := public.pg_identity_problem(v_pay, p_pg);
  if v_reason is null and (v_pay.pay_method <> 'VIRTUAL_ACCOUNT' or coalesce(p_pg ->> 'method', '') <> 'VIRTUAL_ACCOUNT') then
    v_reason := 'virtual account issued for non-VA payment';
  end if;
  if v_reason is null and v_expires is null then
    v_reason := 'virtual account expiry missing';
  end if;
  if v_reason is not null then
    update public.payments set status = 'needs_review', portone_status = 'VIRTUAL_ACCOUNT_ISSUED',
           failure_reason = left(v_reason, 500), updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;
  if p_amount is distinct from v_pay.amount or coalesce(p_currency, '') <> v_pay.currency then
    update public.payments set status = 'amount_mismatch', portone_status = 'VIRTUAL_ACCOUNT_ISSUED',
           failure_reason = format('VA expected %s %s, got %s %s', v_pay.amount, v_pay.currency, p_amount, p_currency),
           updated_at = now()
     where id = v_pay.id;
    return 'amount_mismatch';
  end if;

  update public.payments
     set status = 'virtual_account_issued', portone_status = 'VIRTUAL_ACCOUNT_ISSUED',
         va_issued_at = coalesce(public.try_timestamptz(p_pg ->> 'va_issued_at'), now()),
         va_expires_at = v_expires, va_bank = left(p_pg ->> 'va_bank', 40), updated_at = now()
   where id = v_pay.id;
  return 'issued';
end $$;
revoke all on function public.record_virtual_account_issued(text, integer, text, jsonb) from public, anon, authenticated;
grant execute on function public.record_virtual_account_issued(text, integer, text, jsonb) to service_role;

-- 기한이 지난 입금 대기 건을 만료로 표시. 이미 기한 안에 입금된 건은 이후 PAID 확인 때 입금 시각으로 정상 확정된다.
create or replace function public.expire_virtual_accounts()
returns integer
language plpgsql security definer set search_path = '' as $$
declare
  n integer;
begin
  update public.payments set status = 'expired', failure_reason = 'virtual account deposit deadline passed', updated_at = now()
   where status = 'virtual_account_issued' and va_expires_at is not null and va_expires_at < now();
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.expire_virtual_accounts() from public, anon, authenticated;
grant execute on function public.expire_virtual_accounts() to service_role;

-- 웹훅 유실 대비 재조회 대상: 확정되지 않은 최근 결제(준비 10분 경과~7일, 입금 대기·만료 건)
create or replace function public.payments_to_reconcile(p_limit integer default 50)
returns table (payment_id text, status text)
language sql stable security definer set search_path = '' as $$
  select p.payment_id, p.status
    from public.payments p
   where p.environment = public.payment_environment()
     and ((p.status = 'ready' and p.created_at < now() - interval '10 minutes' and p.created_at > now() - interval '7 days')
          or (p.status in ('virtual_account_issued', 'expired') and p.created_at > now() - interval '30 days'))
   order by p.updated_at asc
   limit least(greatest(coalesce(p_limit, 50), 1), 200)
$$;
revoke all on function public.payments_to_reconcile(integer) from public, anon, authenticated;
grant execute on function public.payments_to_reconcile(integer) to service_role;

-- 실패 기록: 결제 정보가 맞을 때만. 다르면 바꾸지 않고 검토 대상
drop function if exists public.mark_payment_failed(text, text, text);
create or replace function public.mark_payment_failed(
  p_payment_id     text,
  p_portone_status text,
  p_reason         text,
  p_pg             jsonb
)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_pay    public.payments%rowtype;
  v_reason text;
begin
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then return 'not_found'; end if;
  if v_pay.status not in ('ready', 'virtual_account_issued') then return 'unchanged'; end if;
  v_reason := coalesce(public.pg_identity_problem(v_pay, p_pg), public.pg_amount_problem(v_pay, p_pg));
  if v_reason is not null then
    update public.payments set status = 'needs_review', portone_status = p_portone_status,
           failure_reason = left('failure ignored: ' || v_reason, 500), updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;
  update public.payments
     set status = case when p_portone_status = 'CANCELLED' then 'cancelled' else 'failed' end,
         portone_status = p_portone_status, failure_reason = left(p_reason, 500), updated_at = now()
   where id = v_pay.id;
  return 'marked';
end $$;
revoke all on function public.mark_payment_failed(text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.mark_payment_failed(text, text, text, jsonb) to service_role;

-- PG 취소 기록 (계약형 검증: 값이 이상하면 상태를 바꾸지 않고 관리자 확인)
--   - 결제 ID·상점·채널·환경(pg_identity_problem), 결제수단·통화·요청 금액(pg_amount_problem)이 다르거나 없으면 검토
--   - 누적 취소액(PortOne amount.cancelled)이 없거나 음수 → 검토
--   - 확정 전 결제: 취소액 0 의 전체 취소만 cancelled. 부분취소·돈이 오간 취소는 검토
--   - 확정된 결제: 누적 취소액이 결제액 초과 → 검토 / 전체 취소인데 결제액 미달 → 환불 완료로 바꾸지 않고 검토
--     부분취소: 0 또는 결제액과 같으면 검토, 같은 값(중복)·줄어든 값(늦은 옛 웹훅)은 무시
--   - 검토 표시는 상태가 ready/가상계좌 발급이면 needs_review 로, 그 밖에는 review_flagged_at 으로(운영센터 '확인 필요')
drop function if exists public.record_pg_cancellation(text, text, integer, text);
create or replace function public.record_pg_cancellation(
  p_payment_id       text,
  p_portone_status   text,
  p_cancelled_amount integer,
  p_reason           text,
  p_pg               jsonb
)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_pay    public.payments%rowtype;
  v_reason text;
  v_total  integer := p_cancelled_amount;
  v_pre    boolean;
begin
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then
    return 'not_found';
  end if;
  if v_pay.status = 'refunded' then
    return 'already_refunded';
  end if;
  v_pre := v_pay.status in ('ready', 'failed', 'virtual_account_issued', 'expired', 'cancelled');

  v_reason := coalesce(public.pg_identity_problem(v_pay, p_pg), public.pg_amount_problem(v_pay, p_pg));
  if v_reason is null and p_portone_status not in ('CANCELLED', 'PARTIAL_CANCELLED') then
    v_reason := 'unexpected cancellation status ' || coalesce(p_portone_status, 'missing');
  end if;
  if v_reason is null and (v_total is null or v_total < 0) then
    v_reason := 'cancelled amount missing or negative';
  end if;
  if v_reason is null and v_pre then
    if p_portone_status = 'PARTIAL_CANCELLED' then
      v_reason := 'partial cancellation arrived before payment was confirmed';
    elsif v_total > 0 then
      v_reason := format('cancelled %s before payment was confirmed (money moved)', v_total);
    elsif v_pay.status = 'cancelled' then
      return 'cancelled';
    else
      update public.payments
         set status = 'cancelled', portone_status = p_portone_status, failure_reason = p_reason, updated_at = now()
       where id = v_pay.id;
      return 'cancelled';
    end if;
  end if;
  if v_reason is null and v_pay.status not in ('paid', 'refund_pending', 'partially_refunded',
                                               'duplicate_paid', 'amount_mismatch', 'needs_review') then
    return 'invalid_state';
  end if;
  if v_reason is null and v_pay.paid_amount is null then
    v_reason := 'confirmed payment without paid amount';
  end if;
  if v_reason is null and v_total > v_pay.paid_amount then
    v_reason := format('cancelled total %s exceeds paid %s', v_total, v_pay.paid_amount);
  end if;
  if v_reason is null and p_portone_status = 'CANCELLED' and v_total < v_pay.paid_amount then
    v_reason := format('full cancellation but cancelled total %s is below paid %s', v_total, v_pay.paid_amount);
  end if;
  if v_reason is null and p_portone_status = 'PARTIAL_CANCELLED' and (v_total = 0 or v_total = v_pay.paid_amount) then
    v_reason := format('partial cancellation with total %s of paid %s', v_total, v_pay.paid_amount);
  end if;

  if v_reason is not null then
    if v_pay.status in ('ready', 'virtual_account_issued') then
      update public.payments set status = 'needs_review', portone_status = p_portone_status,
             failure_reason = left('cancellation: ' || v_reason, 500), updated_at = now()
       where id = v_pay.id;
    end if;
    perform public.flag_payment_review(v_pay.id, 'cancellation: ' || v_reason);
    return 'needs_review';
  end if;

  if p_portone_status = 'CANCELLED' then
    update public.payments
       set status = 'refunded', refunded_amount = v_total,
           portone_status = p_portone_status, refund_reason = coalesce(refund_reason, p_reason),
           refunded_at = now(), updated_at = now()
     where id = v_pay.id;
    update public.settlements set status = 'cancelled', updated_at = now()
     where payment_id = v_pay.id and status <> 'paid_out';
    update public.settlements set hold_reason = '환불됨: 지급액 회수 필요', updated_at = now()
     where payment_id = v_pay.id and status = 'paid_out';
    if v_pay.status in ('paid', 'refund_pending', 'partially_refunded') then
      update public.work_requests set status = 'cancelled'
       where id = v_pay.request_id and status in ('matched', 'completed', 'disputed');
    end if;
    return 'refunded';
  end if;

  -- PARTIAL_CANCELLED
  if v_pay.status = 'partially_refunded' and v_total <= coalesce(v_pay.refunded_amount, 0) then
    return 'partially_refunded';   -- 같은 값(중복) 또는 줄어든 값(옛 웹훅): 그대로
  end if;
  update public.payments
     set status = 'partially_refunded', refunded_amount = v_total,
         portone_status = p_portone_status, updated_at = now()
   where id = v_pay.id;
  update public.settlements set status = 'on_hold', hold_reason = '부분 환불: 정산액 재산정 필요', updated_at = now()
   where payment_id = v_pay.id and status in ('scheduled', 'ready');
  return 'partially_refunded';
end;
$$;
revoke all on function public.record_pg_cancellation(text, text, integer, text, jsonb) from public, anon, authenticated;
grant execute on function public.record_pg_cancellation(text, text, integer, text, jsonb) to service_role;

-- ---------------------------------------------------------------------
-- 5. 환불 요청 → 관리자 승인 → 처리(모의/실제 PG 취소) → 결과 기록
-- ---------------------------------------------------------------------
create table if not exists public.refund_requests (
  id               uuid        primary key default gen_random_uuid(),
  payment_id       uuid        not null references public.payments(id),
  request_id       uuid        not null references public.work_requests(id),
  requested_by     uuid        not null,
  requester_role   text        not null check (requester_role in ('customer', 'admin')),
  amount           integer     not null check (amount > 0),
  reason           text        not null check (char_length(reason) between 2 and 500),
  status           text        not null default 'requested'
                   check (status in ('requested', 'approved', 'rejected', 'processing', 'completed', 'failed')),
  idempotency_key  text        not null unique default ('rf-' || replace(gen_random_uuid()::text, '-', '')),
  reviewed_by      uuid,
  review_note      text,
  reviewed_at      timestamptz,
  attempts         integer     not null default 0,
  last_error       text,
  refund_bank      text,        -- 가상계좌 환불: 은행 코드만
  refund_account_last4 text check (refund_account_last4 is null or refund_account_last4 ~ '^[0-9]{4}$'),
  processed_mode   text check (processed_mode is null or processed_mode in ('mock', 'live')),
  completed_at     timestamptz,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
-- 한 결제에 진행 중 환불은 하나만
create unique index if not exists refund_requests_one_open
  on public.refund_requests (payment_id) where status in ('requested', 'approved', 'processing', 'failed');
create index if not exists refund_requests_request_idx on public.refund_requests (request_id);

alter table public.refund_requests enable row level security;
revoke all on public.refund_requests from anon, authenticated;
grant select on public.refund_requests to authenticated;
grant all on public.refund_requests to service_role;
drop policy if exists refund_requests_read on public.refund_requests;
create policy refund_requests_read on public.refund_requests for select to authenticated
  using (requested_by = auth.uid() or public.current_user_is_admin()
         or exists (select 1 from public.payments p where p.id = refund_requests.payment_id and p.user_id = auth.uid()));

create table if not exists public.refund_events (
  id          bigint generated always as identity primary key,
  refund_id   uuid        not null references public.refund_requests(id),
  actor_id    uuid,
  event       text        not null,
  detail      jsonb       not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);
alter table public.refund_events enable row level security;
revoke all on public.refund_events from anon, authenticated;
grant select on public.refund_events to authenticated;
grant all on public.refund_events to service_role;
drop policy if exists refund_events_admin_read on public.refund_events;
create policy refund_events_admin_read on public.refund_events for select to authenticated
  using (public.current_user_is_admin());
drop trigger if exists trg_refund_events_append_only on public.refund_events;
create trigger trg_refund_events_append_only before update or delete on public.refund_events
  for each row execute function public.guard_append_only();

-- 환불 가능 잔액 = 결제액 − 이미 환불된 금액 − 진행 중 환불 요청액
create or replace function public.refundable_amount(p_payment uuid)
returns integer
language sql stable security definer set search_path = '' as $$
  select greatest(0, coalesce(p.paid_amount, p.amount) - coalesce(p.refunded_amount, 0)
         - coalesce((select sum(r.amount) from public.refund_requests r
                      where r.payment_id = p.id and r.status in ('requested', 'approved', 'processing', 'failed')), 0))::integer
    from public.payments p where p.id = p_payment
$$;
revoke all on function public.refundable_amount(uuid) from public, anon, authenticated;

-- 의뢰인(결제자) 또는 관리자가 환불 요청
create or replace function public.request_refund(p_payment_id text, p_amount integer, p_reason text)
returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_uid   uuid := auth.uid();
  v_pay   public.payments%rowtype;
  v_admin boolean := public.current_user_is_admin();
  v_id    uuid;
begin
  if v_uid is null then raise exception '로그인이 필요합니다.' using errcode = '42501'; end if;
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found or (v_pay.user_id is distinct from v_uid and not v_admin) then
    raise exception '환불할 결제를 찾을 수 없습니다.' using errcode = '42501';
  end if;
  if v_pay.status not in ('paid', 'partially_refunded') then
    raise exception '결제 완료된 건만 환불 요청할 수 있습니다.' using errcode = '22023';
  end if;
  if coalesce(btrim(p_reason), '') = '' or char_length(btrim(p_reason)) < 2 then
    raise exception '환불 사유를 입력해주세요.' using errcode = '22023';
  end if;
  if exists (select 1 from public.refund_requests r where r.payment_id = v_pay.id
              and r.status in ('requested', 'approved', 'processing', 'failed')) then
    raise exception '이미 진행 중인 환불 요청이 있습니다.' using errcode = '22023';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount > public.refundable_amount(v_pay.id) then
    raise exception '환불 금액이 환불 가능 금액을 넘습니다.' using errcode = '22023';
  end if;

  insert into public.refund_requests (payment_id, request_id, requested_by, requester_role, amount, reason)
  values (v_pay.id, v_pay.request_id, v_uid, case when v_admin and v_pay.user_id <> v_uid then 'admin' else 'customer' end,
          p_amount, btrim(p_reason))
  returning id into v_id;

  -- 검토 중에는 정산 보류
  update public.settlements set status = 'on_hold', hold_reason = '환불 요청 검토 중', updated_at = now()
   where payment_id = v_pay.id and status in ('scheduled', 'ready');

  insert into public.refund_events (refund_id, actor_id, event, detail)
  values (v_id, v_uid, 'requested', jsonb_build_object('amount', p_amount));
  return v_id;
end $$;
revoke all on function public.request_refund(text, integer, text) from public, anon;
grant execute on function public.request_refund(text, integer, text) to authenticated;

-- 관리자 검토 (승인/거절). 모두 감사 로그.
create or replace function public.admin_review_refund(p_refund_id uuid, p_approve boolean, p_note text default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
  v_r     public.refund_requests%rowtype;
  v_req_status text;
begin
  select * into v_r from public.refund_requests where id = p_refund_id for update;
  if not found then raise exception '환불 요청을 찾을 수 없습니다.' using errcode = '22023'; end if;
  if v_r.status <> 'requested' then raise exception '검토 대기 중인 요청만 처리할 수 있습니다.' using errcode = '22023'; end if;

  if p_approve then
    update public.refund_requests set status = 'approved', reviewed_by = v_admin, review_note = p_note,
           reviewed_at = now(), updated_at = now() where id = v_r.id;
    update public.payments set status = 'refund_pending', refund_reason = v_r.reason,
           refund_requested_at = now(), updated_at = now()
     where id = v_r.payment_id and status in ('paid', 'partially_refunded');
  else
    if coalesce(btrim(p_note), '') = '' then
      raise exception '거절 사유를 입력해주세요.' using errcode = '22023';
    end if;
    update public.refund_requests set status = 'rejected', reviewed_by = v_admin, review_note = p_note,
           reviewed_at = now(), updated_at = now() where id = v_r.id;
    -- 정산 보류 해제(부분 환불 이력이 있으면 재산정 보류 유지)
    select status into v_req_status from public.work_requests where id = v_r.request_id;
    update public.settlements
       set status = case when v_req_status = 'completed' then 'ready' else 'scheduled' end,
           hold_reason = null, updated_at = now()
     where payment_id = v_r.payment_id and status = 'on_hold' and hold_reason = '환불 요청 검토 중'
       and v_req_status in ('matched', 'completed');
  end if;

  insert into public.refund_events (refund_id, actor_id, event, detail)
  values (v_r.id, v_admin, case when p_approve then 'approved' else 'rejected' end, jsonb_build_object('note', p_note));
  perform public.admin_log(case when p_approve then 'refund_approve' else 'refund_reject' end, v_r.payment_id,
                           jsonb_build_object('refund_id', v_r.id, 'amount', v_r.amount, 'note', p_note));
  return case when p_approve then 'approved' else 'rejected' end;
end $$;
revoke all on function public.admin_review_refund(uuid, boolean, text) from public, anon;
grant execute on function public.admin_review_refund(uuid, boolean, text) to authenticated;

-- 처리 시작 (service_role: 환불 처리 함수 전용). 동시에 두 번 처리되지 않게 상태로 잠금.
create or replace function public.claim_refund_for_processing(
  p_refund_id uuid,
  p_refund_bank text default null,
  p_refund_account_last4 text default null
)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_r   public.refund_requests%rowtype;
  v_pay public.payments%rowtype;
begin
  select * into v_r from public.refund_requests where id = p_refund_id for update;
  if not found then return jsonb_build_object('result', 'not_found'); end if;
  if v_r.status = 'completed' then return jsonb_build_object('result', 'already_completed'); end if;
  if v_r.status = 'processing' then return jsonb_build_object('result', 'in_progress'); end if;
  if v_r.status not in ('approved', 'failed') then return jsonb_build_object('result', 'not_approved'); end if;
  if v_r.attempts >= 5 then return jsonb_build_object('result', 'too_many_attempts'); end if;
  select * into v_pay from public.payments where id = v_r.payment_id;

  update public.refund_requests
     set status = 'processing', attempts = attempts + 1, updated_at = now(),
         refund_bank = coalesce(left(p_refund_bank, 20), refund_bank),
         refund_account_last4 = coalesce(p_refund_account_last4, refund_account_last4)
   where id = v_r.id;
  insert into public.refund_events (refund_id, event, detail)
  values (v_r.id, 'processing', jsonb_build_object('attempt', v_r.attempts + 1));

  return jsonb_build_object('result', 'claimed', 'refund_id', v_r.id, 'idempotency_key', v_r.idempotency_key,
    'portone_payment_id', v_pay.payment_id, 'amount', v_r.amount, 'reason', v_r.reason,
    'pay_method', v_pay.pay_method, 'channel_mode', v_pay.channel_mode,
    'current_cancellable', coalesce(v_pay.paid_amount, v_pay.amount) - coalesce(v_pay.refunded_amount, 0));
end $$;
revoke all on function public.claim_refund_for_processing(uuid, text, text) from public, anon, authenticated;
grant execute on function public.claim_refund_for_processing(uuid, text, text) to service_role;

-- 처리 결과 (service_role). 성공 여부는 PortOne 재조회 결과(p_portone_status, 누적 취소액, p_pg)로 판단.
drop function if exists public.finish_refund_processing(uuid, boolean, text, text, integer, text);
create or replace function public.finish_refund_processing(
  p_refund_id uuid,
  p_ok boolean,
  p_mode text,
  p_portone_status text default null,
  p_cancelled_total integer default null,
  p_error text default null,
  p_pg jsonb default null
)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_r   public.refund_requests%rowtype;
  v_pay public.payments%rowtype;
  v_res text;
begin
  select * into v_r from public.refund_requests where id = p_refund_id for update;
  if not found then return 'not_found'; end if;
  if v_r.status = 'completed' then return 'already_completed'; end if;
  if v_r.status <> 'processing' then return 'invalid_state'; end if;

  if not p_ok then
    update public.refund_requests set status = 'failed', last_error = left(p_error, 300), updated_at = now() where id = v_r.id;
    insert into public.refund_events (refund_id, event, detail) values (v_r.id, 'failed', jsonb_build_object('error', left(p_error, 300)));
    return 'failed';
  end if;

  select * into v_pay from public.payments where id = v_r.payment_id;
  if p_mode = 'live' then
    if p_portone_status not in ('CANCELLED', 'PARTIAL_CANCELLED') then
      update public.refund_requests set status = 'failed', last_error = 'PortOne 상태 확인 실패: ' || coalesce(p_portone_status, '-'),
             updated_at = now() where id = v_r.id;
      return 'failed';
    end if;
    v_res := public.record_pg_cancellation(v_pay.payment_id, p_portone_status, p_cancelled_total, v_r.reason, p_pg);
    if v_res not in ('refunded', 'partially_refunded', 'already_refunded') then
      update public.refund_requests set status = 'failed', last_error = 'PG 취소 기록 확인 필요: ' || v_res,
             updated_at = now() where id = v_r.id;
      insert into public.refund_events (refund_id, event, detail) values (v_r.id, 'failed', jsonb_build_object('pg_result', v_res));
      return 'failed';
    end if;
  else
    -- 모의 처리: 실제 돈이 움직이지 않았으므로 결제 상태는 바꾸지 않고 요청만 완료로 표시
    v_res := 'mock';
  end if;

  update public.refund_requests set status = 'completed', processed_mode = p_mode, completed_at = now(),
         last_error = null, updated_at = now() where id = v_r.id;
  insert into public.refund_events (refund_id, event, detail)
  values (v_r.id, 'completed', jsonb_build_object('mode', p_mode, 'pg_result', v_res, 'cancelled_total', p_cancelled_total));
  return 'completed';
end $$;
revoke all on function public.finish_refund_processing(uuid, boolean, text, text, integer, text, jsonb) from public, anon, authenticated;
grant execute on function public.finish_refund_processing(uuid, boolean, text, text, integer, text, jsonb) to service_role;

-- ---------------------------------------------------------------------
-- 6. 정산 원장 (정산 행의 모든 변경을 추가만 가능한 이력으로) + 개인 정산 조회
-- ---------------------------------------------------------------------
create table if not exists public.settlement_ledger (
  id             bigint generated always as identity primary key,
  settlement_id  uuid        not null references public.settlements(id),
  payee_id       uuid        not null,
  event          text        not null,
  old_status     text,
  new_status     text,
  gross_amount   integer,
  payee_fee      integer,
  payout_amount  integer,
  note           text,
  actor_id       uuid,
  created_at     timestamptz not null default now()
);
create index if not exists settlement_ledger_settlement_idx on public.settlement_ledger (settlement_id);
alter table public.settlement_ledger enable row level security;
revoke all on public.settlement_ledger from anon, authenticated;
grant select on public.settlement_ledger to authenticated;
grant all on public.settlement_ledger to service_role;
drop policy if exists settlement_ledger_read on public.settlement_ledger;
create policy settlement_ledger_read on public.settlement_ledger for select to authenticated
  using (payee_id = auth.uid() or public.current_user_is_admin());
drop trigger if exists trg_settlement_ledger_append_only on public.settlement_ledger;
create trigger trg_settlement_ledger_append_only before update or delete on public.settlement_ledger
  for each row execute function public.guard_append_only();

create or replace function public.log_settlement_change()
returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    insert into public.settlement_ledger (settlement_id, payee_id, event, new_status, gross_amount, payee_fee, payout_amount, actor_id)
    values (new.id, new.payee_id, 'created', new.status, new.gross_amount, new.payee_fee, new.payout_amount, auth.uid());
  elsif new.status is distinct from old.status or new.payout_amount is distinct from old.payout_amount
        or new.hold_reason is distinct from old.hold_reason then
    insert into public.settlement_ledger (settlement_id, payee_id, event, old_status, new_status, gross_amount, payee_fee,
                                          payout_amount, note, actor_id)
    values (new.id, new.payee_id,
            case when new.payout_amount is distinct from old.payout_amount then 'adjusted' else 'status' end,
            old.status, new.status, new.gross_amount, new.payee_fee, new.payout_amount, new.hold_reason, auth.uid());
  end if;
  return new;
end $$;
drop trigger if exists trg_log_settlement_change on public.settlements;
create trigger trg_log_settlement_change after insert or update on public.settlements
  for each row execute function public.log_settlement_change();

-- 부분 환불 뒤 정산액 재산정 (관리자, 보류 중인 정산만). 수수료는 원래 정책·잠금 상태로 다시 계산.
create or replace function public.admin_adjust_settlement(p_settlement_id uuid, p_new_gross integer, p_reason text)
returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
  v_s     public.settlements%rowtype;
  v_pol   public.fee_policies;
  v_fee   bigint;
  v_line  jsonb;
begin
  select * into v_s from public.settlements where id = p_settlement_id for update;
  if not found then raise exception '정산을 찾을 수 없습니다.' using errcode = '22023'; end if;
  if v_s.status <> 'on_hold' then raise exception '보류 중인 정산만 재산정할 수 있습니다.' using errcode = '22023'; end if;
  if p_new_gross is null or p_new_gross < 0 or p_new_gross > v_s.gross_amount then
    raise exception '재산정 금액은 0 이상, 원래 금액 이하여야 합니다.' using errcode = '22023';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '사유를 입력해주세요.' using errcode = '22023'; end if;
  select * into v_pol from public.fee_policies where id = v_s.fee_policy_id;
  if v_s.service_kind = 'manpower' then
    -- 결제 당시 수수료 적용 여부를 따름
    select l into v_line from public.payments p, jsonb_array_elements(p.breakdown -> 'lines') l
     where p.id = v_s.payment_id and (l ->> 'offer_id')::uuid = v_s.offer_id;
    v_fee := case when (v_line ->> 'payee_fee')::bigint > 0 then public.calc_manpower_worker_fee(p_new_gross, v_pol.params) else 0 end;
  else
    v_fee := public.calc_team_contractor_fee(p_new_gross, v_pol.params);
  end if;
  update public.settlements set gross_amount = p_new_gross, payee_fee = v_fee, payout_amount = p_new_gross - v_fee,
         hold_reason = '재산정: ' || btrim(p_reason), updated_at = now()
   where id = v_s.id;
  perform public.admin_log('settlement_adjust', v_s.id,
    jsonb_build_object('old_gross', v_s.gross_amount, 'new_gross', p_new_gross, 'reason', p_reason));
  return (p_new_gross - v_fee)::integer;
end $$;
revoke all on function public.admin_adjust_settlement(uuid, integer, text) from public, anon;
grant execute on function public.admin_adjust_settlement(uuid, integer, text) to authenticated;

-- 보류 해제 (관리자): 의뢰 상태에 맞춰 scheduled/ready 로
create or replace function public.admin_release_settlement_hold(p_settlement_id uuid, p_note text)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
  v_s public.settlements%rowtype;
  v_req text;
  v_new text;
begin
  select * into v_s from public.settlements where id = p_settlement_id for update;
  if not found or v_s.status <> 'on_hold' then raise exception '보류 중인 정산이 아닙니다.' using errcode = '22023'; end if;
  if exists (select 1 from public.refund_requests r where r.payment_id = v_s.payment_id
              and r.status in ('requested', 'approved', 'processing', 'failed')) then
    raise exception '진행 중인 환불이 있어 보류를 풀 수 없습니다.' using errcode = '22023';
  end if;
  select status into v_req from public.work_requests where id = v_s.request_id;
  if v_req = 'disputed' then raise exception '분쟁 중에는 보류를 풀 수 없습니다.' using errcode = '22023'; end if;
  v_new := case when v_req = 'completed' then 'ready' when v_req = 'matched' then 'scheduled' else null end;
  if v_new is null then raise exception '의뢰 상태(%)에서는 보류를 풀 수 없습니다.', v_req using errcode = '22023'; end if;
  update public.settlements set status = v_new, hold_reason = null, updated_at = now() where id = v_s.id;
  perform public.admin_log('settlement_release', v_s.id, jsonb_build_object('note', p_note, 'new_status', v_new));
  return v_new;
end $$;
revoke all on function public.admin_release_settlement_hold(uuid, text) from public, anon;
grant execute on function public.admin_release_settlement_hold(uuid, text) to authenticated;


-- 의뢰 상태 → 정산 상태 동기화 (20261217000001 대체)
--   변경: 부분 환불 건도 관리자가 재산정·보류 해제(scheduled)한 정산은 작업 완료 시 ready 로 넘어간다.
--         보류(on_hold) 중인 정산은 기존처럼 환불 진행·부분 환불이면 그대로 둔다.
create or replace function public.sync_settlements_on_request_status()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status is not distinct from old.status then
    return new;
  end if;

  if new.status = 'cancelled' and exists (
       select 1 from public.payments p
        where p.request_id = new.id and p.status in ('paid', 'refund_pending', 'partially_refunded')) then
    raise exception '결제가 확정된 의뢰는 환불 처리 후 취소됩니다.' using errcode = '42501';
  end if;

  if new.status = 'completed' then
    update public.settlements set status = 'ready', hold_reason = null, updated_at = now()
     where request_id = new.id
       and (status = 'scheduled'
            or (status = 'on_hold'
                and not exists (select 1 from public.payments p
                                 where p.id = settlements.payment_id and p.status in ('refund_pending', 'partially_refunded'))
                and not exists (select 1 from public.refund_requests r
                                 where r.payment_id = settlements.payment_id
                                   and r.status in ('requested', 'approved', 'processing', 'failed'))));
  elsif new.status = 'disputed' then
    update public.settlements set status = 'on_hold', hold_reason = '분쟁', updated_at = now()
     where request_id = new.id and status in ('scheduled', 'ready');
  elsif new.status = 'matched' and old.status = 'disputed' then
    update public.settlements set status = 'scheduled', hold_reason = null, updated_at = now()
     where request_id = new.id and status = 'on_hold' and hold_reason = '분쟁';
  end if;

  return new;
end;
$$;

-- ---------------------------------------------------------------------
-- 7. 지급대행(송금) 요청 — 잠금. payouts_enabled=false 면 요청 자체 거부.
--    실제 송금 API 는 어댑터(supabase/functions/_shared/payout.ts) 모의 구현만 있음.
-- ---------------------------------------------------------------------
create table if not exists public.payout_requests (
  id              uuid        primary key default gen_random_uuid(),
  settlement_id   uuid        not null references public.settlements(id),
  payee_id        uuid        not null,
  amount          integer     not null check (amount > 0),
  status          text        not null default 'approved'
                  check (status in ('approved', 'sending', 'sent', 'failed', 'cancelled')),
  idempotency_key text        not null unique default ('po-' || replace(gen_random_uuid()::text, '-', '')),
  approved_by     uuid        not null,
  provider_ref    text,
  last_error      text,
  attempts        integer     not null default 0,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create unique index if not exists payout_requests_one_active
  on public.payout_requests (settlement_id) where status in ('approved', 'sending', 'sent');
alter table public.payout_requests enable row level security;
revoke all on public.payout_requests from anon, authenticated;
grant select on public.payout_requests to authenticated;
grant all on public.payout_requests to service_role;
drop policy if exists payout_requests_read on public.payout_requests;
create policy payout_requests_read on public.payout_requests for select to authenticated
  using (payee_id = auth.uid() or public.current_user_is_admin());

create or replace function public.admin_approve_payout(p_settlement_id uuid)
returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
  v_s public.settlements%rowtype;
  v_id uuid;
begin
  if not public.setting_enabled('payouts_enabled') then
    raise exception '지급 기능은 별도 승인 전까지 잠겨 있습니다.' using errcode = '42501';
  end if;
  select * into v_s from public.settlements where id = p_settlement_id for update;
  if not found or v_s.status <> 'ready' then
    raise exception '지급 대기(ready) 정산만 지급 승인할 수 있습니다.' using errcode = '22023';
  end if;
  if exists (select 1 from public.payments p where p.id = v_s.payment_id and (p.is_test or p.environment is distinct from 'live')) then
    raise exception '테스트 결제의 정산은 지급할 수 없습니다.' using errcode = '42501';
  end if;
  if exists (select 1 from public.payout_requests pr where pr.settlement_id = v_s.id and pr.status in ('approved', 'sending', 'sent')) then
    raise exception '이미 지급 승인된 정산입니다.' using errcode = '22023';
  end if;
  insert into public.payout_requests (settlement_id, payee_id, amount, approved_by)
  values (v_s.id, v_s.payee_id, v_s.payout_amount, v_admin) returning id into v_id;
  perform public.admin_log('payout_approve', v_s.id, jsonb_build_object('payout_request_id', v_id, 'amount', v_s.payout_amount));
  return v_id;
end $$;
revoke all on function public.admin_approve_payout(uuid) from public, anon;
grant execute on function public.admin_approve_payout(uuid) to authenticated;

-- 개인 정산 조회 (본인 것만, 정산 ≠ 실제 지급 구분)
create or replace function public.my_settlements()
returns table (settlement_id uuid, request_id uuid, request_type text, service_kind text, status text,
               gross_amount integer, payee_fee integer, payout_amount integer, hold_reason text,
               payout_status text, paid_out_at timestamptz, created_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select s.id, s.request_id, w.request_type, s.service_kind, s.status, s.gross_amount, s.payee_fee, s.payout_amount,
         s.hold_reason,
         coalesce((select pr.status from public.payout_requests pr where pr.settlement_id = s.id
                    order by pr.created_at desc limit 1), case when s.status = 'paid_out' then 'recorded' else 'not_requested' end),
         s.paid_out_at, s.created_at
    from public.settlements s join public.work_requests w on w.id = s.request_id
   where s.payee_id = auth.uid()
   order by s.created_at desc
$$;
revoke all on function public.my_settlements() from public, anon;
grant execute on function public.my_settlements() to authenticated;

commit;
