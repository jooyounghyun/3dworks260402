-- =====================================================================
-- REV-001 / Issue #6 — 서버 확정 결제 금액 + PortOne 서버 검증 + 원자적 매칭 확정
--
-- 기존 문제:
--   P1 결제 금액을 브라우저가 offers.price(자유 입력 글자)에서 숫자만 뽑아 계산
--      ("85만원" → 85원)
--   P2 결제 후 work_requests.status = 'matched' 를 브라우저가 직접 변경
--   P5 결제 전 서버에 paymentId·예정 금액 기록이 없음
--
-- 이 마이그레이션이 하는 일:
--   1) offers.price_amount (원 단위 정수) 추가. 결제 금액은 이 값만 사용.
--   2) payments 테이블: 결제 전 서버가 paymentId·금액·선택 견적을 기록.
--   3) create_payment_intent(): 로그인 사용자가 호출. 서버(DB)가 금액을 계산해 기록하고
--      paymentId·금액을 돌려줌. 브라우저는 이 금액으로만 결제창을 띄움.
--   4) confirm_payment_match(): service_role(Edge Function) 전용.
--      PortOne 조회 결과(금액·통화)를 받아, 한 트랜잭션 안에서
--      결제 행·의뢰 행을 잠그고 금액 일치 확인 → payments=paid, work_requests=matched.
--      같은 paymentId 로 여러 번 호출돼도 확정은 1회뿐(멱등).
--   5) mark_payment_failed(): service_role 전용. 실패·취소 기록.
--   6) 브라우저가 work_requests.status 를 matched/completed 로 바꾸지 못하게 트리거로 차단.
--      offers 선택·가격은 모집 중(pending)일 때만 바꿀 수 있게 차단.
--
-- 전제: 20261216000001_protect_profile_admin_fields.sql (current_user_is_admin) 먼저 적용.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. 견적 금액 정수 칸
--    기존 price(text)는 화면 표시용으로 그대로 둔다(하위 호환).
--    기존 행은 자동 변환하지 않는다("85만원" 같은 값을 안전하게 해석할 수 없음).
--    → price_amount 가 없는 견적이 선택된 의뢰는 결제 시작이 거부되고 안내 문구가 뜸.
-- ---------------------------------------------------------------------
alter table public.offers
  add column if not exists price_amount integer;

alter table public.offers
  drop constraint if exists offers_price_amount_range;
alter table public.offers
  add constraint offers_price_amount_range
  check (price_amount is null or price_amount between 1000 and 100000000);

-- ---------------------------------------------------------------------
-- 2. 결제 기록
-- ---------------------------------------------------------------------
create table if not exists public.payments (
  id              uuid        primary key default gen_random_uuid(),
  payment_id      text        not null unique,
  request_id      uuid        not null references public.work_requests(id) on delete restrict,
  user_id         uuid        not null,
  amount          integer     not null check (amount > 0),
  currency        text        not null default 'KRW' check (currency = 'KRW'),
  offer_ids       uuid[]      not null,
  order_name      text        not null,
  status          text        not null default 'ready'
                  check (status in ('ready', 'paid', 'failed', 'cancelled',
                                    'amount_mismatch', 'duplicate_paid', 'needs_review')),
  paid_amount     integer,
  pg_tx_id        text,
  portone_status  text,
  failure_reason  text,
  paid_at         timestamptz,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

-- 한 의뢰에 '확정된 결제'는 하나뿐
create unique index if not exists payments_one_paid_per_request
  on public.payments (request_id) where status = 'paid';
create index if not exists payments_request_id_idx on public.payments (request_id);
create index if not exists payments_user_id_idx on public.payments (user_id);

alter table public.payments enable row level security;

-- 브라우저는 자기 결제 기록 조회만 가능. 쓰기는 아래 함수(서버)만.
revoke all on public.payments from anon, authenticated;
grant select on public.payments to authenticated;
grant all on public.payments to service_role;

drop policy if exists payments_owner_or_admin_read on public.payments;
create policy payments_owner_or_admin_read on public.payments
  for select to authenticated
  using (user_id = auth.uid() or public.current_user_is_admin());

-- ---------------------------------------------------------------------
-- 3. 결제 준비 (로그인 사용자 호출)
-- ---------------------------------------------------------------------
-- 반환 형식이 다음 마이그레이션(20261217000001)에서 바뀌므로, 재적용해도 되도록 먼저 지운다
drop function if exists public.create_payment_intent(uuid);
create function public.create_payment_intent(p_request_id uuid)
returns table (payment_id text, amount integer, order_name text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid        uuid := auth.uid();
  v_req        record;
  v_offer_ids  uuid[];
  v_total      bigint;
  v_cnt        integer;
  v_cnt_priced integer;
  v_payment_id text;
  v_order_name text;
begin
  if v_uid is null then
    raise exception '로그인이 필요합니다.' using errcode = '42501';
  end if;

  select wr.id, wr.user_id, wr.status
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
              where p.request_id = p_request_id and p.status = 'paid') then
    raise exception '이미 결제가 완료된 의뢰입니다.' using errcode = '22023';
  end if;

  select array_agg(o.id order by o.id),
         sum(o.price_amount),
         count(*),
         count(o.price_amount)
    into v_offer_ids, v_total, v_cnt, v_cnt_priced
    from public.offers o
   where o.request_id = p_request_id
     and o.status = 'selected';

  if coalesce(v_cnt, 0) = 0 then
    raise exception '선택한 견적이 없습니다.' using errcode = '22023';
  end if;

  if v_cnt_priced < v_cnt then
    raise exception '금액(숫자)이 등록되지 않은 견적이 있어 결제를 시작할 수 없습니다. 고객센터로 문의해주세요.'
      using errcode = '22023';
  end if;

  if v_total is null or v_total <= 0 or v_total > 1000000000 then
    raise exception '결제 금액이 올바르지 않습니다.' using errcode = '22023';
  end if;

  v_payment_id := 'pay-' || replace(gen_random_uuid()::text, '-', '');
  v_order_name := '3D해결사 작업 매칭 (' || v_cnt || '건)';

  insert into public.payments (payment_id, request_id, user_id, amount, offer_ids, order_name)
  values (v_payment_id, p_request_id, v_uid, v_total::integer, v_offer_ids, v_order_name);

  return query select v_payment_id, v_total::integer, v_order_name;
end;
$$;

revoke all on function public.create_payment_intent(uuid) from public, anon, authenticated;
grant execute on function public.create_payment_intent(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 4. 결제 확정 + 매칭 확정 (service_role 전용, 원자적·멱등)
--    p_paid_amount / p_currency / p_pg_tx_id / p_portone_status 는
--    Edge Function 이 PortOne 결제 단건 조회 API 에서 직접 받은 값이어야 한다.
--    반환값: matched | already_paid | amount_mismatch | duplicate_paid |
--            needs_review | not_found | invalid_state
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
begin
  -- 결제 행 잠금 → 같은 paymentId 동시 호출(브라우저 복귀 + 웹훅)이 줄을 선다
  select * into v_pay
    from public.payments
   where payment_id = p_payment_id
   for update;

  if not found then
    return 'not_found';
  end if;

  if v_pay.status = 'paid' then
    return 'already_paid';
  end if;

  if v_pay.status not in ('ready', 'failed') then
    return 'invalid_state';
  end if;

  -- 금액·통화 검증 (위변조 의심 → 확정하지 않음, 관리자 확인·환불 대상)
  if p_paid_amount is distinct from v_pay.amount or coalesce(p_currency, '') <> v_pay.currency then
    update public.payments
       set status = 'amount_mismatch',
           paid_amount = p_paid_amount,
           pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status,
           failure_reason = format('expected %s %s, got %s %s',
                                   v_pay.amount, v_pay.currency, p_paid_amount, p_currency),
           updated_at = now()
     where id = v_pay.id;
    return 'amount_mismatch';
  end if;

  -- 의뢰 행 잠금
  select wr.status into v_req_status
    from public.work_requests wr
   where wr.id = v_pay.request_id
   for update;

  -- 같은 의뢰에 이미 다른 결제가 확정됨 → 이중 결제(환불 대상)
  if exists (select 1 from public.payments p
              where p.request_id = v_pay.request_id and p.status = 'paid') then
    update public.payments
       set status = 'duplicate_paid', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, failure_reason = 'request already paid',
           updated_at = now()
     where id = v_pay.id;
    return 'duplicate_paid';
  end if;

  if v_req_status is distinct from 'payment_pending' then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status,
           failure_reason = 'request status is ' || coalesce(v_req_status, 'missing'),
           updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  -- 결제 준비 후 선택 견적이 바뀌었으면 자동 확정하지 않음
  select array_agg(o.id order by o.id) into v_current_ids
    from public.offers o
   where o.request_id = v_pay.request_id and o.status = 'selected';

  if v_current_ids is distinct from v_pay.offer_ids then
    update public.payments
       set status = 'needs_review', paid_amount = p_paid_amount, pg_tx_id = p_pg_tx_id,
           portone_status = p_portone_status, failure_reason = 'selected offers changed',
           updated_at = now()
     where id = v_pay.id;
    return 'needs_review';
  end if;

  update public.payments
     set status = 'paid',
         paid_amount = p_paid_amount,
         pg_tx_id = p_pg_tx_id,
         portone_status = p_portone_status,
         failure_reason = null,
         paid_at = now(),
         updated_at = now()
   where id = v_pay.id;

  update public.work_requests
     set status = 'matched'
   where id = v_pay.request_id;

  return 'matched';
end;
$$;

revoke all on function public.confirm_payment_match(text, integer, text, text, text)
  from public, anon, authenticated;
grant execute on function public.confirm_payment_match(text, integer, text, text, text)
  to service_role;

-- ---------------------------------------------------------------------
-- 5. 결제 실패·취소 기록 (service_role 전용)
-- ---------------------------------------------------------------------
create or replace function public.mark_payment_failed(
  p_payment_id     text,
  p_portone_status text,
  p_reason         text default null
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
begin
  select status into v_status
    from public.payments
   where payment_id = p_payment_id
   for update;

  if not found then
    return 'not_found';
  end if;

  -- 확정된 결제의 취소(환불)는 별도 관리자 절차로 처리 — 여기서는 건드리지 않음
  if v_status <> 'ready' then
    return 'unchanged';
  end if;

  update public.payments
     set status = case when p_portone_status = 'CANCELLED' then 'cancelled' else 'failed' end,
         portone_status = p_portone_status,
         failure_reason = p_reason,
         updated_at = now()
   where payment_id = p_payment_id;

  return 'marked';
end;
$$;

revoke all on function public.mark_payment_failed(text, text, text) from public, anon, authenticated;
grant execute on function public.mark_payment_failed(text, text, text) to service_role;

-- ---------------------------------------------------------------------
-- 6. work_requests 상태 변경 보호 (브라우저 요청만 검사, 관리자는 통과)
--    브라우저 허용 전환: pending → payment_pending (모집 마감)
--                        pending → cancelled, payment_pending → cancelled (확정 결제 없을 때)
--    matched / completed 로의 변경은 서버(confirm_payment_match) 또는 관리자만.
-- ---------------------------------------------------------------------
create or replace function public.guard_work_request_status()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if current_user not in ('anon', 'authenticated') or public.current_user_is_admin() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if new.status is not null and new.status <> 'pending' then
      raise exception '새 의뢰는 접수 대기 상태로만 만들 수 있습니다.' using errcode = '42501';
    end if;
    return new;
  end if;

  if new.user_id is distinct from old.user_id then
    raise exception '의뢰 작성자는 변경할 수 없습니다.' using errcode = '42501';
  end if;

  if new.status is distinct from old.status then
    if old.user_id is distinct from auth.uid() then
      raise exception '의뢰 상태는 작성자만 변경할 수 있습니다.' using errcode = '42501';
    end if;

    if not (
         (old.status = 'pending' and new.status in ('payment_pending', 'cancelled'))
      or (old.status = 'payment_pending' and new.status = 'cancelled'
          and not exists (select 1 from public.payments p
                           where p.request_id = old.id and p.status = 'paid'))
    ) then
      raise exception '의뢰 상태를 % 에서 % 로 바꿀 수 없습니다.', old.status, new.status
        using errcode = '42501';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists trg_guard_work_request_status on public.work_requests;
create trigger trg_guard_work_request_status
  before insert or update on public.work_requests
  for each row execute function public.guard_work_request_status();

-- ---------------------------------------------------------------------
-- 7. offers 보호 (브라우저 요청만 검사, 관리자는 통과)
--    - 새 견적은 모집 중(pending) 의뢰에만, 상태 pending 으로만
--    - 선택 상태 변경은 모집 중일 때만 (pending → rejected 는 예외로 허용)
--    - 금액(price, price_amount)은 선택되기 전·모집 중일 때만 수정 가능
-- ---------------------------------------------------------------------
create or replace function public.guard_offer_changes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_req_status text;
begin
  if current_user not in ('anon', 'authenticated') or public.current_user_is_admin() then
    return new;
  end if;

  select wr.status into v_req_status
    from public.work_requests wr
   where wr.id = new.request_id;

  if tg_op = 'INSERT' then
    if new.status is not null and new.status <> 'pending' then
      raise exception '새 견적은 응답 대기 상태로만 제출할 수 있습니다.' using errcode = '42501';
    end if;
    if v_req_status is distinct from 'pending' then
      raise exception '모집이 마감된 의뢰에는 지원할 수 없습니다.' using errcode = '42501';
    end if;
    return new;
  end if;

  if new.request_id is distinct from old.request_id then
    raise exception '견적의 의뢰는 변경할 수 없습니다.' using errcode = '42501';
  end if;

  if new.status is distinct from old.status
     and v_req_status is distinct from 'pending'
     and not (old.status = 'pending' and new.status = 'rejected') then
    raise exception '모집이 마감된 뒤에는 견적 선택을 바꿀 수 없습니다.' using errcode = '42501';
  end if;

  if (new.price is distinct from old.price or new.price_amount is distinct from old.price_amount)
     and (old.status = 'selected' or v_req_status is distinct from 'pending') then
    raise exception '선택되었거나 마감된 견적의 금액은 바꿀 수 없습니다.' using errcode = '42501';
  end if;

  return new;
end;
$$;

drop trigger if exists trg_guard_offer_changes on public.offers;
create trigger trg_guard_offer_changes
  before insert or update on public.offers
  for each row execute function public.guard_offer_changes();

commit;
