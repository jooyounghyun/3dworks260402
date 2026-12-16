-- =====================================================================
-- REV-001 / Issue #6 (2차) — 수수료 정책 버전 관리 + 서버 정산 금액 확정
--                            + 작업 완료·취소·환불·분쟁·정산 상태 관리
--
-- 대표 확정 정책 (2026-12-16)
--  [개인 작업자 매칭 = request_type 'manpower']
--    사업자 수수료: 작업자 1인 1일 10,000원 (반일도 동일)
--    작업자 수수료: 실제 인건비의 10%
--    사업자가 인건비 전액 + 사업자 수수료를 결제, 작업자에게 수수료 차감 후 정산
--  [팀 단위 공사 = 그 밖의 request_type]
--    의뢰자가 공사대금 전액 결제, 의뢰자 수수료 없음
--    시공팀에 계약 금액별 차등 수수료 → 기존 소스(index.html 업체 가입 안내)의 값을 그대로 사용
--      200만원 이하 8% · 200만~1,000만원 6% · 1,000만원 초과 4.5%   (임의 변경하지 않음)
--    시공팀에 수수료 차감 후 정산
--
-- 금액 기준 (확인 필요 항목은 docs/rev-001-fee-settlement.md 에 정리)
--  - 개인 작업자: 선택된 견적의 price_amount = 작업자 1인 1일 인건비, 작업 일수 = 의뢰의 manpowerWorkDays
--  - 팀 공사: 선택된 견적의 price_amount = 시공팀 계약 금액
--  - 수수료 원 단위 미만은 버림(정산받는 쪽에 유리)
--
-- 실제 자금 지급(정산 송금)과 PG 환불 API 호출은 이 마이그레이션에서 하지 않는다.
--  - app_settings.payouts_enabled = false 인 동안 지급 기록 함수는 거부한다(별도 승인 필요).
--  - 환불은 관리자가 '환불 요청'으로 표시 → PortOne 콘솔에서 취소 → 웹훅/재확인으로 PortOne 기준 기록.
--
-- 전제: 20261216000001, 20261216000002 먼저 적용.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 0. 운영 스위치 (지급 기능 잠금)
-- ---------------------------------------------------------------------
create table if not exists public.app_settings (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.app_settings enable row level security;
revoke all on public.app_settings from anon, authenticated;
grant all on public.app_settings to service_role;

insert into public.app_settings (key, value) values
  ('payouts_enabled', 'false'::jsonb)
on conflict (key) do nothing;

create or replace function public.setting_enabled(p_key text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select s.value = 'true'::jsonb from public.app_settings s where s.key = p_key), false)
$$;
revoke all on function public.setting_enabled(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 1. 수수료 정책 (버전 관리, 등록 후 수정·삭제 불가 → 바꾸려면 새 버전 등록)
-- ---------------------------------------------------------------------
create table if not exists public.fee_policies (
  id             bigint generated always as identity primary key,
  service_kind   text        not null check (service_kind in ('manpower', 'team')),
  version        text        not null,
  params         jsonb       not null,
  effective_from timestamptz not null,
  note           text,
  created_by     uuid,
  created_at     timestamptz not null default now(),
  unique (service_kind, version)
);

alter table public.fee_policies enable row level security;
revoke all on public.fee_policies from anon, authenticated;
grant select on public.fee_policies to anon, authenticated;
grant all on public.fee_policies to service_role;

drop policy if exists fee_policies_public_read on public.fee_policies;
create policy fee_policies_public_read on public.fee_policies
  for select to anon, authenticated using (true);

create or replace function public.guard_fee_policy_immutable()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception '수수료 정책은 수정·삭제할 수 없습니다. 새 버전을 등록하세요.' using errcode = '42501';
end;
$$;

drop trigger if exists trg_fee_policy_immutable on public.fee_policies;
create trigger trg_fee_policy_immutable
  before update or delete on public.fee_policies
  for each row execute function public.guard_fee_policy_immutable();

-- 정책 값 검사
create or replace function public.validate_fee_params(p_kind text, p_params jsonb)
returns void
language plpgsql
immutable
set search_path = ''
as $$
declare
  t      jsonb;
  prev   bigint := 0;
  n      integer := 0;
  last_open boolean := false;
begin
  if p_kind = 'manpower' then
    if jsonb_typeof(p_params -> 'business_fee_per_worker_day') <> 'number'
       or (p_params ->> 'business_fee_per_worker_day')::numeric < 0
       or jsonb_typeof(p_params -> 'worker_fee_rate_bp') <> 'number'
       or (p_params ->> 'worker_fee_rate_bp')::numeric not between 0 and 10000 then
      raise exception '개인 작업자 정책 값이 올바르지 않습니다.' using errcode = '22023';
    end if;
  elsif p_kind = 'team' then
    if coalesce((p_params ->> 'customer_fee')::numeric, -1) <> 0
       or jsonb_typeof(p_params -> 'contractor_fee_tiers') <> 'array' then
      raise exception '팀 공사 정책 값이 올바르지 않습니다.' using errcode = '22023';
    end if;
    for t in select * from jsonb_array_elements(p_params -> 'contractor_fee_tiers') loop
      n := n + 1;
      if last_open then
        raise exception '상한이 없는 구간 뒤에 구간을 둘 수 없습니다.' using errcode = '22023';
      end if;
      if (t ->> 'rate_bp')::numeric not between 0 and 10000 then
        raise exception '수수료율이 올바르지 않습니다.' using errcode = '22023';
      end if;
      if t -> 'up_to' is null or jsonb_typeof(t -> 'up_to') = 'null' then
        last_open := true;
      elsif (t ->> 'up_to')::bigint <= prev then
        raise exception '구간 상한은 커지는 순서여야 합니다.' using errcode = '22023';
      else
        prev := (t ->> 'up_to')::bigint;
      end if;
    end loop;
    if n = 0 or not last_open then
      raise exception '마지막 구간은 상한이 없어야 합니다.' using errcode = '22023';
    end if;
  else
    raise exception '알 수 없는 서비스 유형: %', p_kind using errcode = '22023';
  end if;
end;
$$;

create or replace function public.guard_fee_policy_insert()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  perform public.validate_fee_params(new.service_kind, new.params);
  return new;
end;
$$;

drop trigger if exists trg_fee_policy_validate on public.fee_policies;
create trigger trg_fee_policy_validate
  before insert on public.fee_policies
  for each row execute function public.guard_fee_policy_insert();

-- 버전 1 등록 (대표 확정 정책 + 기존 소스의 팀 수수료율)
insert into public.fee_policies (service_kind, version, params, effective_from, note) values
  ('manpower', 'v1-2026-12-16',
   '{"business_fee_per_worker_day": 10000,
     "half_day_same_fee": true,
     "worker_fee_rate_bp": 1000,
     "fee_rounding": "floor_won"}'::jsonb,
   '2026-12-16 00:00:00+09',
   '대표 확정: 사업자 수수료 1인 1일 10,000원(반일 동일), 작업자 수수료 인건비 10%'),
  ('team', 'v1-2026-12-16',
   '{"customer_fee": 0,
     "tier_method": "whole_amount",
     "fee_rounding": "floor_won",
     "contractor_fee_tiers": [
       {"up_to": 2000000,  "rate_bp": 800},
       {"up_to": 10000000, "rate_bp": 600},
       {"up_to": null,     "rate_bp": 450}],
     "source": "index.html 업체 가입 수수료 안내 (200만원 이하 8% · 200만~1,000만원 6% · 1,000만원 초과 4.5%)"}'::jsonb,
   '2026-12-16 00:00:00+09',
   '기존 소스의 수수료율 그대로. 구간 적용 방식(전체 금액 기준)은 확인 필요')
on conflict (service_kind, version) do nothing;

create or replace function public.active_fee_policy(p_kind text, p_at timestamptz default now())
returns public.fee_policies
language sql
stable
security definer
set search_path = ''
as $$
  select fp.* from public.fee_policies fp
   where fp.service_kind = p_kind and fp.effective_from <= p_at
   order by fp.effective_from desc, fp.id desc
   limit 1
$$;
revoke all on function public.active_fee_policy(text, timestamptz) from public, anon, authenticated;

-- 수수료 계산 (순수 함수)
create or replace function public.calc_team_contractor_fee(p_amount bigint, p_params jsonb)
returns bigint
language plpgsql
immutable
set search_path = ''
as $$
declare
  t jsonb;
begin
  for t in select * from jsonb_array_elements(p_params -> 'contractor_fee_tiers') loop
    if jsonb_typeof(t -> 'up_to') = 'null' or p_amount <= (t ->> 'up_to')::bigint then
      return floor(p_amount * (t ->> 'rate_bp')::numeric / 10000);
    end if;
  end loop;
  raise exception '수수료 구간을 찾을 수 없습니다.';
end;
$$;

create or replace function public.calc_manpower_worker_fee(p_labor bigint, p_params jsonb)
returns bigint
language sql
immutable
set search_path = ''
as $$
  select floor(p_labor * (p_params ->> 'worker_fee_rate_bp')::numeric / 10000)::bigint
$$;

-- 관리자 전용: 새 정책 버전 등록 (소급 적용 금지)
create or replace function public.admin_create_fee_policy(
  p_kind text, p_version text, p_params jsonb, p_effective_from timestamptz, p_note text default null)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id bigint;
begin
  if not public.current_user_is_admin() then
    raise exception '관리자만 사용할 수 있습니다.' using errcode = '42501';
  end if;
  if p_effective_from < now() then
    raise exception '정책은 소급 적용할 수 없습니다(시작 시각이 현재보다 이후여야 함).' using errcode = '22023';
  end if;
  insert into public.fee_policies (service_kind, version, params, effective_from, note, created_by)
  values (p_kind, p_version, p_params, p_effective_from, p_note, auth.uid())
  returning id into v_id;
  insert into public.admin_audit_log (actor_id, action, target_id, detail)
  values (auth.uid(), 'create_fee_policy', null,
          jsonb_build_object('policy_id', v_id, 'kind', p_kind, 'version', p_version,
                             'params', p_params, 'effective_from', p_effective_from));
  return v_id;
end;
$$;
revoke all on function public.admin_create_fee_policy(text, text, jsonb, timestamptz, text) from public, anon, authenticated;
grant execute on function public.admin_create_fee_policy(text, text, jsonb, timestamptz, text) to authenticated;

-- ---------------------------------------------------------------------
-- 2. 결제 기록 확장
-- ---------------------------------------------------------------------
alter table public.payments
  add column if not exists service_kind     text,
  add column if not exists fee_policy_id    bigint references public.fee_policies(id),
  add column if not exists breakdown        jsonb,
  add column if not exists refunded_amount  integer,
  add column if not exists refund_reason    text,
  add column if not exists refund_requested_at timestamptz,
  add column if not exists refunded_at      timestamptz;

alter table public.payments drop constraint if exists payments_status_check;
alter table public.payments add constraint payments_status_check
  check (status in ('ready', 'paid', 'failed', 'cancelled',
                    'amount_mismatch', 'duplicate_paid', 'needs_review',
                    'refund_pending', 'refunded', 'partially_refunded'));

-- ---------------------------------------------------------------------
-- 3. 정산 (작업자·시공팀별 1행). 지급은 잠금 상태.
--   scheduled : 결제 확정, 작업 완료 전
--   ready     : 작업 완료, 지급 대기
--   on_hold   : 분쟁·환불 요청·부분 환불로 보류
--   paid_out  : 지급 완료 기록 (payouts_enabled 일 때만)
--   cancelled : 환불로 취소
-- ---------------------------------------------------------------------
create table if not exists public.settlements (
  id             uuid        primary key default gen_random_uuid(),
  payment_id     uuid        not null references public.payments(id),
  request_id     uuid        not null references public.work_requests(id),
  offer_id       uuid        not null references public.offers(id),
  payee_id       uuid        not null,
  service_kind   text        not null check (service_kind in ('manpower', 'team')),
  fee_policy_id  bigint      not null references public.fee_policies(id),
  gross_amount   integer     not null check (gross_amount >= 0),
  payee_fee      integer     not null check (payee_fee >= 0),
  payout_amount  integer     not null check (payout_amount >= 0),
  status         text        not null default 'scheduled'
                 check (status in ('scheduled', 'ready', 'on_hold', 'paid_out', 'cancelled')),
  hold_reason    text,
  payout_ref     text,
  paid_out_at    timestamptz,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  unique (payment_id, offer_id),
  check (payout_amount = gross_amount - payee_fee)
);
create index if not exists settlements_request_idx on public.settlements (request_id);
create index if not exists settlements_payee_idx on public.settlements (payee_id);

alter table public.settlements enable row level security;
revoke all on public.settlements from anon, authenticated;
grant select on public.settlements to authenticated;
grant all on public.settlements to service_role;

drop policy if exists settlements_payee_or_admin_read on public.settlements;
create policy settlements_payee_or_admin_read on public.settlements
  for select to authenticated
  using (payee_id = auth.uid() or public.current_user_is_admin());

-- ---------------------------------------------------------------------
-- 4. 결제 준비: 정책 버전으로 결제 금액과 정산 내역을 서버가 계산
--    같은 의뢰·같은 금액·같은 선택의 결제 준비가 30분 안에 있으면 재사용(중복 결제 방지)
-- ---------------------------------------------------------------------
drop function if exists public.create_payment_intent(uuid);
create function public.create_payment_intent(p_request_id uuid)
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
  v_offer_ids  uuid[];
  v_cnt        integer;
  v_cnt_priced integer;
  v_days       integer := 1;
  v_days_txt   text;
  v_lines      jsonb := '[]'::jsonb;
  v_labor      bigint := 0;
  v_business   bigint := 0;
  v_total      bigint;
  v_fee        bigint;
  v_gross      bigint;
  v_breakdown  jsonb;
  v_payment_id text;
  v_order_name text;
  o            record;
  v_existing   record;
begin
  if v_uid is null then
    raise exception '로그인이 필요합니다.' using errcode = '42501';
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
  if v_cnt_priced < v_cnt then
    raise exception '금액(숫자)이 등록되지 않은 견적이 있어 결제를 시작할 수 없습니다. 고객센터로 문의해주세요.'
      using errcode = '22023';
  end if;

  if v_kind = 'manpower' then
    v_days_txt := v_req.payload -> 'fields' ->> 'manpowerWorkDays';
    if v_days_txt is not null and v_days_txt <> '' then
      if v_days_txt !~ '^[0-9]{1,2}$' or v_days_txt::integer not between 1 and 31 then
        raise exception '작업 일수가 올바르지 않습니다.' using errcode = '22023';
      end if;
      v_days := v_days_txt::integer;
    end if;

    for o in select x.id, x.company_id, x.price_amount
               from public.offers x
              where x.request_id = p_request_id and x.status = 'selected'
              order by x.id loop
      v_gross := o.price_amount::bigint * v_days;
      v_fee := public.calc_manpower_worker_fee(v_gross, v_policy.params);
      v_labor := v_labor + v_gross;
      v_lines := v_lines || jsonb_build_object(
        'offer_id', o.id, 'payee_id', o.company_id,
        'unit_labor', o.price_amount, 'days', v_days,
        'gross_amount', v_gross, 'payee_fee', v_fee, 'payout_amount', v_gross - v_fee);
    end loop;

    v_business := (v_policy.params ->> 'business_fee_per_worker_day')::bigint * v_cnt * v_days;
    v_total := v_labor + v_business;
    v_breakdown := jsonb_build_object(
      'service_kind', 'manpower', 'policy_id', v_policy.id, 'policy_version', v_policy.version,
      'workers', v_cnt, 'days', v_days,
      'labor_total', v_labor, 'business_fee', v_business, 'customer_total', v_total,
      'payee_fee_total', (select coalesce(sum((l ->> 'payee_fee')::bigint), 0) from jsonb_array_elements(v_lines) l),
      'lines', v_lines);
    v_order_name := '3D해결사 인력 매칭 (' || v_cnt || '명 · ' || v_days || '일)';
  else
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

  -- 중복 결제 방지: 같은 조건의 최근 결제 준비를 재사용
  select p.payment_id, p.amount, p.order_name, p.breakdown
    into v_existing
    from public.payments p
   where p.request_id = p_request_id
     and p.status = 'ready'
     and p.amount = v_total
     and p.offer_ids = v_offer_ids
     and p.fee_policy_id = v_policy.id
     and p.created_at > now() - interval '30 minutes'
   order by p.created_at desc
   limit 1;
  if found then
    return query select v_existing.payment_id, v_existing.amount, v_existing.order_name, v_existing.breakdown;
    return;
  end if;

  v_payment_id := 'pay-' || replace(gen_random_uuid()::text, '-', '');
  insert into public.payments (payment_id, request_id, user_id, amount, offer_ids, order_name,
                               service_kind, fee_policy_id, breakdown)
  values (v_payment_id, p_request_id, v_uid, v_total::integer, v_offer_ids, v_order_name,
          v_kind, v_policy.id, v_breakdown);

  return query select v_payment_id, v_total::integer, v_order_name, v_breakdown;
end;
$$;

revoke all on function public.create_payment_intent(uuid) from public, anon, authenticated;
grant execute on function public.create_payment_intent(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 5. 결제 확정: 기존 검증 + 정산 행 생성 (한 트랜잭션)
-- ---------------------------------------------------------------------
create or replace function public.confirm_payment_match(
  p_payment_id     text,
  p_paid_amount    integer,
  p_currency       text,
  p_pg_tx_id       text,
  p_portone_status text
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
  l             jsonb;
begin
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then
    return 'not_found';
  end if;
  if v_pay.status = 'paid' then
    return 'already_paid';
  end if;
  if v_pay.status not in ('ready', 'failed') then
    return 'invalid_state';
  end if;

  if p_paid_amount is distinct from v_pay.amount or coalesce(p_currency, '') <> v_pay.currency then
    update public.payments
       set status = 'amount_mismatch', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status,
           failure_reason = format('expected %s %s, got %s %s', v_pay.amount, v_pay.currency, p_paid_amount, p_currency),
           updated_at = now()
     where id = v_pay.id;
    return 'amount_mismatch';
  end if;

  select wr.status into v_req_status from public.work_requests wr where wr.id = v_pay.request_id for update;

  if exists (select 1 from public.payments p
              where p.request_id = v_pay.request_id and p.id <> v_pay.id
                and p.status in ('paid', 'refund_pending', 'partially_refunded')) then
    update public.payments
       set status = 'duplicate_paid', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, failure_reason = 'request already paid', updated_at = now()
     where id = v_pay.id;
    return 'duplicate_paid';
  end if;

  if v_req_status is distinct from 'payment_pending' then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status,
           failure_reason = 'request status is ' || coalesce(v_req_status, 'missing'), updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  select array_agg(o.id order by o.id) into v_current_ids
    from public.offers o where o.request_id = v_pay.request_id and o.status = 'selected';
  if v_current_ids is distinct from v_pay.offer_ids then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, failure_reason = 'selected offers changed', updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  update public.payments
     set status = 'paid', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
         portone_status = p_portone_status, failure_reason = null, paid_at = now(), updated_at = now()
   where id = v_pay.id;

  update public.work_requests set status = 'matched' where id = v_pay.request_id;

  -- 정산 예정 행 (결제 준비 때 서버가 계산해 둔 내역 그대로)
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

revoke all on function public.confirm_payment_match(text, integer, text, text, text) from public, anon, authenticated;
grant execute on function public.confirm_payment_match(text, integer, text, text, text) to service_role;

-- ---------------------------------------------------------------------
-- 6. PG 취소(환불) 기록: PortOne 이 CANCELLED / PARTIAL_CANCELLED 라고 확인한 경우 (service_role 전용)
-- ---------------------------------------------------------------------
create or replace function public.record_pg_cancellation(
  p_payment_id       text,
  p_portone_status   text,
  p_cancelled_amount integer,
  p_reason           text default null
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pay public.payments%rowtype;
begin
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then
    return 'not_found';
  end if;

  if v_pay.status in ('ready', 'failed') then
    update public.payments
       set status = 'cancelled', portone_status = p_portone_status, failure_reason = p_reason, updated_at = now()
     where id = v_pay.id;
    return 'cancelled';
  end if;

  if v_pay.status = 'refunded' then
    return 'already_refunded';
  end if;

  if v_pay.status not in ('paid', 'refund_pending', 'partially_refunded',
                          'duplicate_paid', 'amount_mismatch', 'needs_review') then
    return 'invalid_state';
  end if;

  if p_portone_status = 'CANCELLED' then
    update public.payments
       set status = 'refunded', refunded_amount = coalesce(p_cancelled_amount, v_pay.paid_amount),
           portone_status = p_portone_status, refund_reason = coalesce(refund_reason, p_reason),
           refunded_at = now(), updated_at = now()
     where id = v_pay.id;

    -- 정산 취소 (이미 지급된 건은 회수 필요 → 보류로 남기고 표시)
    update public.settlements set status = 'cancelled', updated_at = now()
     where payment_id = v_pay.id and status <> 'paid_out';
    update public.settlements set hold_reason = '환불됨: 지급액 회수 필요', updated_at = now()
     where payment_id = v_pay.id and status = 'paid_out';

    -- 확정됐던 결제의 전액 환불이면 의뢰 취소
    if v_pay.status in ('paid', 'refund_pending', 'partially_refunded') then
      update public.work_requests set status = 'cancelled'
       where id = v_pay.request_id and status in ('matched', 'completed', 'disputed');
    end if;
    return 'refunded';
  elsif p_portone_status = 'PARTIAL_CANCELLED' then
    update public.payments
       set status = 'partially_refunded', refunded_amount = p_cancelled_amount,
           portone_status = p_portone_status, updated_at = now()
     where id = v_pay.id;
    update public.settlements set status = 'on_hold', hold_reason = '부분 환불: 정산액 재산정 필요', updated_at = now()
     where payment_id = v_pay.id and status in ('scheduled', 'ready');
    return 'partially_refunded';
  end if;

  return 'invalid_state';
end;
$$;
revoke all on function public.record_pg_cancellation(text, text, integer, text) from public, anon, authenticated;
grant execute on function public.record_pg_cancellation(text, text, integer, text) to service_role;

-- ---------------------------------------------------------------------
-- 7. 의뢰 상태 변경 시 정산 상태 맞추기 (모든 경로 공통)
--    completed  → 정산 scheduled → ready
--    disputed   → 정산 scheduled/ready → on_hold
--    cancelled  → 확정 결제가 살아 있으면 거부 (환불 먼저)
-- ---------------------------------------------------------------------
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
     where request_id = new.id and status in ('scheduled', 'on_hold')
       and not exists (select 1 from public.payments p
                        where p.id = settlements.payment_id and p.status in ('refund_pending', 'partially_refunded'));
  elsif new.status = 'disputed' then
    update public.settlements set status = 'on_hold', hold_reason = '분쟁', updated_at = now()
     where request_id = new.id and status in ('scheduled', 'ready');
  elsif new.status = 'matched' and old.status = 'disputed' then
    update public.settlements set status = 'scheduled', hold_reason = null, updated_at = now()
     where request_id = new.id and status = 'on_hold';
  end if;

  return new;
end;
$$;

drop trigger if exists trg_sync_settlements_on_request_status on public.work_requests;
create trigger trg_sync_settlements_on_request_status
  after update of status on public.work_requests
  for each row execute function public.sync_settlements_on_request_status();

-- 브라우저 상태 변경 규칙 보강: disputed 는 관리자만, 결제 확정 후 취소는 위 트리거가 막음
-- (guard_work_request_status 의 허용 목록에 disputed 가 없으므로 별도 수정 불필요)

-- ---------------------------------------------------------------------
-- 8. 관리자 결제·정산 관리 (모두 감사 로그)
-- ---------------------------------------------------------------------
create or replace function public.admin_assert()
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not public.current_user_is_admin() then
    raise exception '관리자만 사용할 수 있습니다.' using errcode = '42501';
  end if;
  return auth.uid();
end;
$$;
revoke all on function public.admin_assert() from public, anon, authenticated;

create or replace function public.admin_log(p_action text, p_target uuid, p_detail jsonb)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.admin_audit_log (actor_id, action, target_id, detail)
  values (auth.uid(), p_action, p_target, coalesce(p_detail, '{}'::jsonb))
$$;
revoke all on function public.admin_log(text, uuid, jsonb) from public, anon, authenticated;

-- 작업 완료 처리: matched → completed (정산 ready)
create or replace function public.admin_mark_work_completed(p_request_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
begin
  perform public.admin_assert();
  select status into v_status from public.work_requests where id = p_request_id for update;
  if v_status is null then
    raise exception '의뢰를 찾을 수 없습니다.' using errcode = 'P0002';
  end if;
  if v_status <> 'matched' then
    raise exception '매칭 완료 상태의 의뢰만 작업 완료 처리할 수 있습니다(현재 %).', v_status using errcode = '22023';
  end if;
  update public.work_requests set status = 'completed' where id = p_request_id;
  perform public.admin_log('mark_work_completed', p_request_id, jsonb_build_object('from', v_status));
  return 'completed';
end;
$$;

-- 분쟁 등록: matched/completed → disputed (정산 보류)
create or replace function public.admin_open_dispute(p_request_id uuid, p_reason text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
begin
  perform public.admin_assert();
  if coalesce(btrim(p_reason), '') = '' then
    raise exception '분쟁 사유를 입력하세요.' using errcode = '22023';
  end if;
  select status into v_status from public.work_requests where id = p_request_id for update;
  if v_status not in ('matched', 'completed') then
    raise exception '매칭 완료·작업 완료 상태에서만 분쟁을 등록할 수 있습니다(현재 %).', coalesce(v_status, '없음')
      using errcode = '22023';
  end if;
  update public.work_requests set status = 'disputed' where id = p_request_id;
  update public.settlements set hold_reason = '분쟁: ' || p_reason where request_id = p_request_id and status = 'on_hold';
  perform public.admin_log('open_dispute', p_request_id, jsonb_build_object('from', v_status, 'reason', p_reason));
  return 'disputed';
end;
$$;

-- 분쟁 종료: disputed → completed(정산 진행) 또는 matched(작업 계속)
--   환불로 끝나는 경우는 admin_request_refund 사용
create or replace function public.admin_resolve_dispute(p_request_id uuid, p_outcome text, p_note text default null)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
begin
  perform public.admin_assert();
  if p_outcome not in ('completed', 'matched') then
    raise exception '분쟁 결과는 completed 또는 matched 만 가능합니다(환불은 환불 요청 사용).' using errcode = '22023';
  end if;
  select status into v_status from public.work_requests where id = p_request_id for update;
  if v_status is distinct from 'disputed' then
    raise exception '분쟁 중인 의뢰가 아닙니다.' using errcode = '22023';
  end if;
  update public.work_requests set status = p_outcome where id = p_request_id;
  perform public.admin_log('resolve_dispute', p_request_id, jsonb_build_object('outcome', p_outcome, 'note', p_note));
  return p_outcome;
end;
$$;

-- 환불 요청 표시: paid → refund_pending (정산 보류). 실제 취소는 PortOne 콘솔에서 하고,
-- 웹훅 또는 '결제 상태 재확인'으로 PortOne 결과가 record_pg_cancellation 에 기록된다.
create or replace function public.admin_request_refund(p_payment_id text, p_reason text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pay public.payments%rowtype;
begin
  perform public.admin_assert();
  if coalesce(btrim(p_reason), '') = '' then
    raise exception '환불 사유를 입력하세요.' using errcode = '22023';
  end if;
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found then
    raise exception '결제를 찾을 수 없습니다.' using errcode = 'P0002';
  end if;
  if v_pay.status not in ('paid', 'duplicate_paid', 'amount_mismatch', 'needs_review') then
    raise exception '환불 요청할 수 없는 결제 상태입니다(%).', v_pay.status using errcode = '22023';
  end if;
  if exists (select 1 from public.settlements s where s.payment_id = v_pay.id and s.status = 'paid_out') then
    raise exception '이미 지급된 정산이 있어 환불 전에 회수 절차가 필요합니다.' using errcode = '22023';
  end if;
  update public.payments
     set status = case when v_pay.status = 'paid' then 'refund_pending' else v_pay.status end,
         refund_reason = p_reason, refund_requested_at = now(), updated_at = now()
   where id = v_pay.id;
  update public.settlements set status = 'on_hold', hold_reason = '환불 요청: ' || p_reason, updated_at = now()
   where payment_id = v_pay.id and status in ('scheduled', 'ready');
  perform public.admin_log('request_refund', v_pay.request_id,
                           jsonb_build_object('payment_id', p_payment_id, 'from', v_pay.status, 'reason', p_reason));
  return 'refund_pending';
end;
$$;

-- 환불 요청 철회: refund_pending → paid
create or replace function public.admin_withdraw_refund(p_payment_id text, p_note text default null)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pay public.payments%rowtype;
  v_req_status text;
begin
  perform public.admin_assert();
  select * into v_pay from public.payments where payment_id = p_payment_id for update;
  if not found or v_pay.status <> 'refund_pending' then
    raise exception '환불 요청 상태의 결제가 아닙니다.' using errcode = '22023';
  end if;
  update public.payments set status = 'paid', refund_requested_at = null, updated_at = now() where id = v_pay.id;
  select status into v_req_status from public.work_requests where id = v_pay.request_id;
  update public.settlements
     set status = case when v_req_status = 'completed' then 'ready'
                       when v_req_status = 'disputed' then 'on_hold'
                       else 'scheduled' end,
         hold_reason = case when v_req_status = 'disputed' then '분쟁' else null end,
         updated_at = now()
   where payment_id = v_pay.id and status = 'on_hold';
  perform public.admin_log('withdraw_refund', v_pay.request_id, jsonb_build_object('payment_id', p_payment_id, 'note', p_note));
  return 'paid';
end;
$$;

-- 지급 완료 기록: 별도 승인 전 비활성화 (app_settings.payouts_enabled)
create or replace function public.admin_record_payout(p_settlement_id uuid, p_payout_ref text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
begin
  perform public.admin_assert();
  if not public.setting_enabled('payouts_enabled') then
    raise exception '정산 지급 기능은 별도 승인 전까지 비활성화되어 있습니다.' using errcode = '42501';
  end if;
  select status into v_status from public.settlements where id = p_settlement_id for update;
  if v_status is distinct from 'ready' then
    raise exception '지급 대기(ready) 상태의 정산만 지급 처리할 수 있습니다.' using errcode = '22023';
  end if;
  if coalesce(btrim(p_payout_ref), '') = '' then
    raise exception '지급 증빙 번호를 입력하세요.' using errcode = '22023';
  end if;
  update public.settlements set status = 'paid_out', payout_ref = p_payout_ref, paid_out_at = now(), updated_at = now()
   where id = p_settlement_id;
  perform public.admin_log('record_payout', p_settlement_id, jsonb_build_object('ref', p_payout_ref));
  return 'paid_out';
end;
$$;

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.admin_mark_work_completed(uuid)',
    'public.admin_open_dispute(uuid, text)',
    'public.admin_resolve_dispute(uuid, text, text)',
    'public.admin_request_refund(text, text)',
    'public.admin_withdraw_refund(text, text)',
    'public.admin_record_payout(uuid, text)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

commit;
