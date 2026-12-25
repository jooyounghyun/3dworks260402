-- =====================================================================
-- 인력(작업자) 고정 인건비 (대표 지시 2026-12-25, 이전 REV-002/003 인력 관련 지시보다 우선)
--
-- 바뀌는 점
--   - 인력 요청은 인건비 협상이 없다. 사업자(의뢰인)가 확정된 단가표 기준으로
--     직종·작업·시간대·일수·인원을 정해 모집 공고를 올리고, 1인 1일 인건비는 서버가 계산해 확정한다.
--   - 작업자는 금액을 입력하지 않고 공고 조건 그대로 지원한다. (offers.price / price_amount 는 비움)
--   - 지원·확정된 조건은 바뀌지 않는다. 지원자가 있는 공고를 바꾸면 새 버전이 되고,
--     기존 지원자는 새 조건에 다시 동의해야 선택될 수 있다. 선택된 작업자가 있으면 변경 불가(재모집).
--   - 결제·정산은 확정된 공고 조건으로만 계산한다(다음 마이그레이션의 create_payment_intent).
--   - 팀 공사(시공팀 견적)는 지금처럼 개별 견적 → 최종 계약 금액 방식 유지.
--
-- 단가표
--   - 지금 화면(main.js MANPOWER_HIERARCHY, 시간대 계수)에 있는 값을 그대로 v1 으로 옮긴다.
--     새 금액을 정하지 않았다. 불명확한 규칙은 docs/rev-002-003-fixed-wage.md 에 대표 확인 항목으로 정리.
--   - 단가표는 수수료 정책(fee_policies)과 분리된 별도 버전 테이블이며, 등록 후 수정·삭제 불가.
--
-- 이 파일은 개발 브랜치 전용이다. 운영 DB 에는 별도 승인 후 순서대로 적용한다.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 인건비 단가표 (버전 관리)
-- ---------------------------------------------------------------------
create table if not exists public.manpower_rate_cards (
  id             bigint generated always as identity primary key,
  version        text        not null unique,
  effective_from timestamptz not null,
  items          jsonb       not null,   -- { "<키>": {group, trade, name, base, equip_fee} }
  time_rules     jsonb       not null,   -- {coef_3h, coef_half, overtime_multiplier, round_unit, lunch_break_from_hours}
  note           text,
  created_by     uuid,
  created_at     timestamptz not null default now()
);
alter table public.manpower_rate_cards enable row level security;
revoke all on public.manpower_rate_cards from anon, authenticated;
grant select on public.manpower_rate_cards to anon, authenticated;  -- 공개 단가표(화면 안내용)
grant all on public.manpower_rate_cards to service_role;
drop policy if exists rate_cards_read on public.manpower_rate_cards;
create policy rate_cards_read on public.manpower_rate_cards for select to anon, authenticated using (true);

create or replace function public.guard_rate_card_immutable()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception '등록된 단가표는 수정·삭제할 수 없습니다. 새 버전을 등록하세요.' using errcode = '42501';
end $$;
drop trigger if exists trg_rate_card_immutable on public.manpower_rate_cards;
create trigger trg_rate_card_immutable before update or delete on public.manpower_rate_cards
  for each row execute function public.guard_rate_card_immutable();

insert into public.manpower_rate_cards (version, effective_from, items, time_rules, note)
values ('v1-2026-12-25', '2026-12-01T00:00:00+09:00',
        '{"보통인력/일반인부/현장 청소정리 및 잡일":{"group":"보통인력","trade":"일반인부","name":"현장 청소정리 및 잡일","base":150000,"equip_fee":0},"보통인력/일반인부/현장 자재정리 및 잡일":{"group":"보통인력","trade":"일반인부","name":"현장 자재정리 및 잡일","base":160000,"equip_fee":0},"보통인력/일반인부/현장 설치/해체 보조 및 잡일":{"group":"보통인력","trade":"일반인부","name":"현장 설치/해체 보조 및 잡일","base":160000,"equip_fee":0},"보통인력/일반인부/상하체/운반 작업 및 잡일":{"group":"보통인력","trade":"일반인부","name":"상하체/운반 작업 및 잡일","base":170000,"equip_fee":0},"보통인력/일반인부/철거 현장 폐기물 처리 및 잡일":{"group":"보통인력","trade":"일반인부","name":"철거 현장 폐기물 처리 및 잡일","base":170000,"equip_fee":0},"보통인력/일반인부/아시바,시스템,폼 정리 및 잡일":{"group":"보통인력","trade":"일반인부","name":"아시바,시스템,폼 정리 및 잡일","base":180000,"equip_fee":0},"보통인력/일반인부/땅파기/삽질/톱/낫질 작업 및 잡일":{"group":"보통인력","trade":"일반인부","name":"땅파기/삽질/톱/낫질 작업 및 잡일","base":190000,"equip_fee":0},"보통인력/일반인부/예초작업":{"group":"보통인력","trade":"일반인부","name":"예초작업","base":200000,"equip_fee":0},"보통인력/일반인부/예초작업 및 개인장비지참":{"group":"보통인력","trade":"일반인부","name":"예초작업 및 개인장비지참","base":250000,"equip_fee":50000},"기술인력/철거공/가벽/천장 철거":{"group":"기술인력","trade":"철거공","name":"가벽/천장 철거","base":230000,"equip_fee":0},"기술인력/철거공/뿌레카 철거(바닥)":{"group":"기술인력","trade":"철거공","name":"뿌레카 철거(바닥)","base":240000,"equip_fee":0},"기술인력/철거공/뿌레카 철거(벽/천장)":{"group":"기술인력","trade":"철거공","name":"뿌레카 철거(벽/천장)","base":250000,"equip_fee":0},"기술인력/철거공/글라인더 면갈이(천장)":{"group":"기술인력","trade":"철거공","name":"글라인더 면갈이(천장)","base":240000,"equip_fee":0},"기술인력/철거공/글라인더 면갈이(바닥/벽)":{"group":"기술인력","trade":"철거공","name":"글라인더 면갈이(바닥/벽)","base":230000,"equip_fee":0},"기술인력/철거공/글라인더 면갈이(천장) 및 개인장비지참":{"group":"기술인력","trade":"철거공","name":"글라인더 면갈이(천장) 및 개인장비지참","base":290000,"equip_fee":50000},"기술인력/철거공/글라인더 면갈이(바닥/벽) 및 개인장비지참":{"group":"기술인력","trade":"철거공","name":"글라인더 면갈이(바닥/벽) 및 개인장비지참","base":280000,"equip_fee":50000},"기술인력/철거공/지붕/옥상 철거":{"group":"기술인력","trade":"철거공","name":"지붕/옥상 철거","base":230000,"equip_fee":0},"기술인력/철거공/석면 해체 작업":{"group":"기술인력","trade":"철거공","name":"석면 해체 작업","base":250000,"equip_fee":0},"기술인력/철거공/유압크라샤 철거":{"group":"기술인력","trade":"철거공","name":"유압크라샤 철거","base":260000,"equip_fee":0},"기술인력/철거공/프리즈마 절단":{"group":"기술인력","trade":"철거공","name":"프리즈마 절단","base":280000,"equip_fee":0},"기술인력/철거공/프리즈마 절단 및 개인장비지참":{"group":"기술인력","trade":"철거공","name":"프리즈마 절단 및 개인장비지참","base":330000,"equip_fee":50000},"기술인력/전기공/내선(인테리어)전공":{"group":"기술인력","trade":"전기공","name":"내선(인테리어)전공","base":230000,"equip_fee":0},"기술인력/전기공/외선 및 고압 전공":{"group":"기술인력","trade":"전기공","name":"외선 및 고압 전공","base":300000,"equip_fee":0},"기술인력/설비공/배관 설치/교체(급배수·위생)":{"group":"기술인력","trade":"설비공","name":"배관 설치/교체(급배수·위생)","base":240000,"equip_fee":0},"기술인력/설비공/보일러/난방 배관":{"group":"기술인력","trade":"설비공","name":"보일러/난방 배관","base":250000,"equip_fee":0},"기술인력/설비공/위생기구 설치(양변기·세면대 등)":{"group":"기술인력","trade":"설비공","name":"위생기구 설치(양변기·세면대 등)","base":230000,"equip_fee":0},"기술인력/설비공/덕트/공조설비 설치":{"group":"기술인력","trade":"설비공","name":"덕트/공조설비 설치","base":250000,"equip_fee":0},"기술인력/설비공/용접 배관(고압·플랜트)":{"group":"기술인력","trade":"설비공","name":"용접 배관(고압·플랜트)","base":300000,"equip_fee":0}}'::jsonb,
        '{"coef_3h":0.65,"coef_half":0.65,"overtime_multiplier":1.5,"round_unit":1000,"lunch_break_from_hours":6,"max_hours":12}'::jsonb,
        '현재 화면 단가(main.js) 그대로 이관. 대표 검토 전 값 변경 없음.')
on conflict (version) do nothing;

create or replace function public.active_rate_card(p_at timestamptz default now())
returns public.manpower_rate_cards
language sql stable security definer set search_path = '' as $$
  select * from public.manpower_rate_cards
   where effective_from <= p_at
   order by effective_from desc, id desc
   limit 1
$$;
revoke all on function public.active_rate_card(timestamptz) from public, anon;
grant execute on function public.active_rate_card(timestamptz) to authenticated, service_role;

-- 1인 1일 인건비 = 시간대 반영 (main.js mpLabor 와 같은 식)
--   장비비(equip_fee)는 근무시간과 상관없이 줄이지 않는다.
--   3시간 이하: 기본×coef_3h / 3~4시간: coef_3h→coef_half 직선 / 4~8시간: coef_half→100% 직선
--   8시간 초과: 기본 + 초과시간 × (기본/8) × overtime_multiplier. round_unit(1,000원) 단위 반올림.
create or replace function public.calc_manpower_labor(p_base integer, p_equip integer, p_hours numeric, p_rules jsonb)
returns integer
language plpgsql immutable set search_path = '' as $$
declare
  c3   numeric := (p_rules ->> 'coef_3h')::numeric;
  ch   numeric := (p_rules ->> 'coef_half')::numeric;
  ot   numeric := (p_rules ->> 'overtime_multiplier')::numeric;
  unit numeric := (p_rules ->> 'round_unit')::numeric;
  b    numeric := p_base - coalesce(p_equip, 0);
  w    numeric;
begin
  if p_base is null or p_base <= 0 or p_hours is null or p_hours <= 0 or c3 is null or ch is null or ot is null or unit is null then
    raise exception '인건비 계산 값이 올바르지 않습니다.' using errcode = '22023';
  end if;
  if p_hours <= 3 then w := b * c3;
  elsif p_hours <= 4 then w := b * (c3 + (ch - c3) * (p_hours - 3));
  elsif p_hours <= 8 then w := b * (ch + (1 - ch) * (p_hours - 4) / 4);
  else w := b + (p_hours - 8) * (b / 8) * ot;
  end if;
  return (round(w / unit) * unit)::integer + coalesce(p_equip, 0);
end $$;
revoke all on function public.calc_manpower_labor(integer, integer, numeric, jsonb) from public, anon;
grant execute on function public.calc_manpower_labor(integer, integer, numeric, jsonb) to authenticated, service_role;

-- 시간대 → 실제 근무시간 (main.js mpWorkHours 와 같은 규칙)
create or replace function public.manpower_work_hours(p_slot text, p_start time, p_end time, p_rules jsonb)
returns numeric
language plpgsql immutable set search_path = '' as $$
declare
  span numeric;
begin
  if p_slot = '종일' then return 8;
  elsif p_slot in ('오전 반일', '오후 반일') then return 4;
  elsif p_slot = '아무때나 3시간' then return 3;
  elsif p_slot = '직접 입력' then
    if p_start is null or p_end is null or p_end <= p_start then
      raise exception '시작·종료 시각을 확인해주세요.' using errcode = '22023';
    end if;
    span := extract(epoch from (p_end - p_start)) / 3600.0;
    if span >= coalesce((p_rules ->> 'lunch_break_from_hours')::numeric, 6) then span := span - 1; end if;
    if span < 1 or span > coalesce((p_rules ->> 'max_hours')::numeric, 12) then
      raise exception '근무시간은 1시간 이상 % 시간 이하로 입력해주세요.', coalesce(p_rules ->> 'max_hours', '12') using errcode = '22023';
    end if;
    return round(span, 2);
  end if;
  raise exception '알 수 없는 시간대입니다.' using errcode = '22023';
end $$;
revoke all on function public.manpower_work_hours(text, time, time, jsonb) from public, anon;
grant execute on function public.manpower_work_hours(text, time, time, jsonb) to authenticated, service_role;

-- ---------------------------------------------------------------------
-- 2. 모집 공고 (의뢰 1건당 1개, 서버가 금액 확정) + 버전 이력(추가만 가능)
-- ---------------------------------------------------------------------
create table if not exists public.manpower_postings (
  request_id      uuid        primary key references public.work_requests(id) on delete cascade,
  version         integer     not null default 1 check (version >= 1),
  rate_card_id    bigint      not null references public.manpower_rate_cards(id),
  time_slot       text        not null check (time_slot in ('종일', '오전 반일', '오후 반일', '아무때나 3시간', '직접 입력')),
  start_time      time,
  end_time        time,
  work_hours      numeric(5,2) not null check (work_hours > 0),
  work_days       integer     not null check (work_days between 1 and 31),
  items           jsonb       not null,  -- [{key, group, trade, name, base_wage, equip_fee, labor_wage, count}]
  total_workers   integer     not null check (total_workers between 1 and 200),
  labor_total     bigint      not null check (labor_total > 0),
  business_fee_per_worker_day integer not null check (business_fee_per_worker_day >= 0),
  fee_policy_id   bigint      references public.fee_policies(id),
  created_by      uuid        not null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
alter table public.manpower_postings enable row level security;
revoke all on public.manpower_postings from anon, authenticated;
grant select on public.manpower_postings to authenticated;
grant all on public.manpower_postings to service_role;
-- 의뢰를 볼 수 있는 사람(의뢰인, 모집 중 의뢰를 보는 작업자, 관리자)만 공고 조건 조회
drop policy if exists postings_read on public.manpower_postings;
create policy postings_read on public.manpower_postings for select to authenticated
  using (exists (select 1 from public.work_requests w where w.id = request_id)
         or exists (select 1 from public.offers o where o.request_id = manpower_postings.request_id and o.company_id = auth.uid()));

create table if not exists public.manpower_posting_versions (
  request_id  uuid        not null references public.work_requests(id) on delete cascade,
  version     integer     not null,
  snapshot    jsonb       not null,
  change_reason text,
  changed_by  uuid        not null,
  created_at  timestamptz not null default now(),
  primary key (request_id, version)
);
alter table public.manpower_posting_versions enable row level security;
revoke all on public.manpower_posting_versions from anon, authenticated;
grant select on public.manpower_posting_versions to authenticated;
grant all on public.manpower_posting_versions to service_role;
drop policy if exists posting_versions_read on public.manpower_posting_versions;
create policy posting_versions_read on public.manpower_posting_versions for select to authenticated
  using (exists (select 1 from public.work_requests w where w.id = request_id and (w.user_id = auth.uid() or public.current_user_is_admin()))
         or exists (select 1 from public.offers o where o.request_id = manpower_posting_versions.request_id and o.company_id = auth.uid()));

create or replace function public.guard_append_only()
returns trigger language plpgsql set search_path = '' as $$
begin
  raise exception '이력은 수정·삭제할 수 없습니다.' using errcode = '42501';
end $$;
drop trigger if exists trg_posting_versions_append_only on public.manpower_posting_versions;
create trigger trg_posting_versions_append_only before update or delete on public.manpower_posting_versions
  for each row execute function public.guard_append_only();

-- 지원(=offers) 에 공고 항목·버전 기록
alter table public.offers
  add column if not exists posting_item_key text,
  add column if not exists posting_version  integer;

-- 작업자의 조건 동의 기록 (지원 시점·변경 재동의 시점). 추가만 가능.
create table if not exists public.manpower_application_consents (
  id          bigint generated always as identity primary key,
  offer_id    uuid        not null references public.offers(id) on delete cascade,
  request_id  uuid        not null,
  worker_id   uuid        not null,
  version     integer     not null,
  item_key    text        not null,
  labor_wage  integer     not null,
  kind        text        not null check (kind in ('apply', 'reconfirm')),
  created_at  timestamptz not null default now(),
  unique (offer_id, version)
);
alter table public.manpower_application_consents enable row level security;
revoke all on public.manpower_application_consents from anon, authenticated;
grant select on public.manpower_application_consents to authenticated;
grant all on public.manpower_application_consents to service_role;
drop policy if exists consents_read on public.manpower_application_consents;
create policy consents_read on public.manpower_application_consents for select to authenticated
  using (worker_id = auth.uid() or public.current_user_is_admin()
         or exists (select 1 from public.work_requests w where w.id = request_id and w.user_id = auth.uid()));
drop trigger if exists trg_consents_append_only on public.manpower_application_consents;
create trigger trg_consents_append_only before update or delete on public.manpower_application_consents
  for each row execute function public.guard_append_only();

-- ---------------------------------------------------------------------
-- 3. 공고 등록·변경 RPC (의뢰인 본인만)
--    p_items: [{"key": "<단가표 키>", "count": 2}, ...]
-- ---------------------------------------------------------------------
create or replace function public.upsert_manpower_posting(
  p_request_id  uuid,
  p_time_slot   text,
  p_start_time  text,
  p_end_time    text,
  p_work_days   integer,
  p_items       jsonb,
  p_change_reason text default null
)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid     uuid := auth.uid();
  v_req     record;
  v_card    public.manpower_rate_cards;
  v_policy  public.fee_policies;
  v_hours   numeric;
  v_start   time;
  v_end     time;
  v_items   jsonb := '[]'::jsonb;
  v_total_workers integer := 0;
  v_labor_total bigint := 0;
  v_old     public.manpower_postings;
  v_version integer := 1;
  v_has_apps boolean := false;
  it        jsonb;
  ri        jsonb;
  v_cnt     integer;
  v_labor   integer;
  v_keys    text[] := '{}';
  v_row     public.manpower_postings;
begin
  if v_uid is null then raise exception '로그인이 필요합니다.' using errcode = '42501'; end if;

  select wr.id, wr.user_id, wr.status, wr.request_type into v_req
    from public.work_requests wr where wr.id = p_request_id for update;
  if not found or v_req.user_id is distinct from v_uid then
    raise exception '공고를 등록할 의뢰를 찾을 수 없습니다.' using errcode = '42501';
  end if;
  if v_req.request_type is distinct from 'manpower' then
    raise exception '인력 요청에만 모집 공고를 등록할 수 있습니다.' using errcode = '22023';
  end if;
  if v_req.status is distinct from 'pending' then
    raise exception '모집 중인 의뢰만 공고 조건을 정할 수 있습니다. 확정된 조건을 바꾸려면 재모집해주세요.' using errcode = '22023';
  end if;
  if p_work_days is null or p_work_days not between 1 and 31 then
    raise exception '작업 일수는 1~31일입니다.' using errcode = '22023';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 10 then
    raise exception '작업 항목을 1~10개 선택해주세요.' using errcode = '22023';
  end if;

  v_card := public.active_rate_card();
  v_policy := public.active_fee_policy('manpower');
  if v_card.id is null or v_policy.id is null then
    raise exception '적용할 단가표 또는 수수료 정책이 없습니다.' using errcode = '22023';
  end if;

  begin
    v_start := nullif(p_start_time, '')::time;
    v_end := nullif(p_end_time, '')::time;
  exception when others then
    raise exception '시각 형식이 올바르지 않습니다.' using errcode = '22023';
  end;
  if p_time_slot in ('오전 반일', '오후 반일', '종일') then
    -- 정해진 시간대는 서버가 시각을 정한다
    v_start := case p_time_slot when '오후 반일' then time '13:00' else time '08:00' end;
    v_end := case p_time_slot when '오전 반일' then time '12:00' else time '17:00' end;
  elsif p_time_slot = '아무때나 3시간' then
    v_start := null; v_end := null;
  end if;
  v_hours := public.manpower_work_hours(p_time_slot, v_start, v_end, v_card.time_rules);

  for it in select * from jsonb_array_elements(p_items) loop
    ri := v_card.items -> (it ->> 'key');
    if ri is null then
      raise exception '단가표에 없는 작업입니다: %', coalesce(it ->> 'key', '-') using errcode = '22023';
    end if;
    if (it ->> 'key') = any(v_keys) then
      raise exception '같은 작업이 두 번 들어 있습니다.' using errcode = '22023';
    end if;
    v_keys := v_keys || (it ->> 'key');
    if coalesce(it ->> 'count', '') !~ '^[0-9]{1,2}$' or (it ->> 'count')::integer not between 1 and 20 then
      raise exception '작업별 인원은 1~20명입니다.' using errcode = '22023';
    end if;
    v_cnt := (it ->> 'count')::integer;
    v_labor := public.calc_manpower_labor((ri ->> 'base')::integer, coalesce((ri ->> 'equip_fee')::integer, 0), v_hours, v_card.time_rules);
    v_items := v_items || jsonb_build_object(
      'key', it ->> 'key', 'group', ri ->> 'group', 'trade', ri ->> 'trade', 'name', ri ->> 'name',
      'base_wage', (ri ->> 'base')::integer, 'equip_fee', coalesce((ri ->> 'equip_fee')::integer, 0),
      'labor_wage', v_labor, 'count', v_cnt);
    v_total_workers := v_total_workers + v_cnt;
    v_labor_total := v_labor_total + v_labor::bigint * v_cnt * p_work_days;
  end loop;

  select * into v_old from public.manpower_postings where request_id = p_request_id for update;
  if found then
    if exists (select 1 from public.offers o where o.request_id = p_request_id and o.status = 'selected') then
      raise exception '선택된 작업자가 있어 조건을 바꿀 수 없습니다. 재모집해주세요.' using errcode = '22023';
    end if;
    v_has_apps := exists (select 1 from public.offers o where o.request_id = p_request_id and o.status = 'pending');
    if v_has_apps and coalesce(btrim(p_change_reason), '') = '' then
      raise exception '지원자가 있는 공고를 바꾸려면 변경 사유가 필요합니다. 기존 지원자는 새 조건에 다시 동의해야 합니다.' using errcode = '22023';
    end if;
    v_version := v_old.version + 1;
    update public.manpower_postings set
      version = v_version, rate_card_id = v_card.id, time_slot = p_time_slot, start_time = v_start, end_time = v_end,
      work_hours = v_hours, work_days = p_work_days, items = v_items, total_workers = v_total_workers,
      labor_total = v_labor_total, business_fee_per_worker_day = (v_policy.params ->> 'business_fee_per_worker_day')::integer,
      fee_policy_id = v_policy.id, updated_at = now()
     where request_id = p_request_id
    returning * into v_row;
  else
    insert into public.manpower_postings (request_id, version, rate_card_id, time_slot, start_time, end_time, work_hours,
      work_days, items, total_workers, labor_total, business_fee_per_worker_day, fee_policy_id, created_by)
    values (p_request_id, 1, v_card.id, p_time_slot, v_start, v_end, v_hours, p_work_days, v_items, v_total_workers,
      v_labor_total, (v_policy.params ->> 'business_fee_per_worker_day')::integer, v_policy.id, v_uid)
    returning * into v_row;
  end if;

  insert into public.manpower_posting_versions (request_id, version, snapshot, change_reason, changed_by)
  values (p_request_id, v_version, to_jsonb(v_row) - 'created_by', nullif(btrim(coalesce(p_change_reason, '')), ''), v_uid);

  return to_jsonb(v_row) - 'created_by';
end $$;
revoke all on function public.upsert_manpower_posting(uuid, text, text, text, integer, jsonb, text) from public, anon;
grant execute on function public.upsert_manpower_posting(uuid, text, text, text, integer, jsonb, text) to authenticated;

-- ---------------------------------------------------------------------
-- 4. 지원(offers) 규칙 — 인력 요청만
--    - 공고가 없으면 지원 불가, 금액 입력 불가(서버가 비움), 지원한 항목·버전 고정
--    - 선택은 현재 버전에 동의한 지원자만, 항목별 모집 인원까지만
-- ---------------------------------------------------------------------
create or replace function public.guard_manpower_offer()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_type    text;
  v_post    public.manpower_postings;
  v_item    jsonb;
  v_selected integer;
begin
  select wr.request_type into v_type from public.work_requests wr where wr.id = new.request_id;
  if v_type is distinct from 'manpower' then
    return new;
  end if;

  select * into v_post from public.manpower_postings where request_id = new.request_id;

  if tg_op = 'INSERT' then
    if v_post.request_id is null then
      raise exception '모집 조건(공고)이 확정되지 않은 인력 요청에는 지원할 수 없습니다.' using errcode = '22023';
    end if;
    if new.posting_item_key is null and jsonb_array_length(v_post.items) = 1 then
      new.posting_item_key := v_post.items -> 0 ->> 'key';
    end if;
    select e into v_item from jsonb_array_elements(v_post.items) e where e ->> 'key' = new.posting_item_key;
    if v_item is null then
      raise exception '지원할 작업을 선택해주세요.' using errcode = '22023';
    end if;
    -- 인건비는 공고 금액으로 고정. 작업자가 보낸 금액은 버린다.
    new.price := null;
    new.price_amount := null;
    new.posting_version := v_post.version;
    return new;
  end if;

  -- UPDATE
  if new.price is distinct from old.price or new.price_amount is distinct from old.price_amount then
    raise exception '인력 요청은 금액을 입력하거나 바꿀 수 없습니다(공고 금액 고정).' using errcode = '42501';
  end if;
  if new.posting_item_key is distinct from old.posting_item_key then
    raise exception '지원한 작업은 바꿀 수 없습니다. 지원을 취소하고 다시 지원해주세요.' using errcode = '42501';
  end if;
  if new.posting_version is distinct from old.posting_version
     and coalesce(current_setting('app.manpower_reconfirm', true), '') <> new.id::text then
    raise exception '조건 동의 버전은 재동의 절차로만 바뀝니다.' using errcode = '42501';
  end if;
  if new.status = 'selected' and old.status is distinct from 'selected' then
    if v_post.request_id is null or new.posting_version is distinct from v_post.version then
      raise exception '바뀐 모집 조건에 아직 동의하지 않은 작업자는 선택할 수 없습니다.' using errcode = '22023';
    end if;
    select e into v_item from jsonb_array_elements(v_post.items) e where e ->> 'key' = new.posting_item_key;
    select count(*) into v_selected from public.offers o
     where o.request_id = new.request_id and o.status = 'selected' and o.posting_item_key = new.posting_item_key and o.id <> new.id;
    if v_item is null or v_selected >= (v_item ->> 'count')::integer then
      raise exception '이 작업의 모집 인원을 넘어 선택할 수 없습니다.' using errcode = '22023';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_guard_manpower_offer on public.offers;
create trigger trg_guard_manpower_offer before insert or update on public.offers
  for each row execute function public.guard_manpower_offer();

create or replace function public.record_manpower_apply_consent()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_item jsonb;
begin
  if new.posting_version is null then return new; end if;
  select e into v_item from public.manpower_postings p, jsonb_array_elements(p.items) e
   where p.request_id = new.request_id and e ->> 'key' = new.posting_item_key;
  insert into public.manpower_application_consents (offer_id, request_id, worker_id, version, item_key, labor_wage, kind)
  values (new.id, new.request_id, new.company_id, new.posting_version, new.posting_item_key,
          coalesce((v_item ->> 'labor_wage')::integer, 0), case when tg_op = 'INSERT' then 'apply' else 'reconfirm' end)
  on conflict (offer_id, version) do nothing;
  return new;
end $$;
drop trigger if exists trg_manpower_apply_consent on public.offers;
create trigger trg_manpower_apply_consent after insert or update of posting_version on public.offers
  for each row execute function public.record_manpower_apply_consent();

-- 바뀐 조건에 작업자가 다시 동의 (본인 지원만, 모집 중일 때만)
create or replace function public.reconfirm_manpower_application(p_offer_id uuid)
returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_offer record;
  v_post  public.manpower_postings;
begin
  select o.id, o.request_id, o.company_id, o.status, o.posting_item_key, o.posting_version, wr.status as req_status
    into v_offer
    from public.offers o join public.work_requests wr on wr.id = o.request_id
   where o.id = p_offer_id for update of o;
  if not found or v_offer.company_id is distinct from auth.uid() then
    raise exception '지원 내역을 찾을 수 없습니다.' using errcode = '42501';
  end if;
  if v_offer.req_status is distinct from 'pending' or v_offer.status is distinct from 'pending' then
    raise exception '모집 중인 지원만 다시 동의할 수 있습니다.' using errcode = '22023';
  end if;
  select * into v_post from public.manpower_postings where request_id = v_offer.request_id;
  if not exists (select 1 from jsonb_array_elements(v_post.items) e where e ->> 'key' = v_offer.posting_item_key) then
    raise exception '지원한 작업이 바뀐 공고에 없습니다. 지원을 취소하고 다시 지원해주세요.' using errcode = '22023';
  end if;
  if v_offer.posting_version = v_post.version then
    return v_post.version;
  end if;
  perform set_config('app.manpower_reconfirm', p_offer_id::text, true);
  update public.offers set posting_version = v_post.version where id = p_offer_id;
  perform set_config('app.manpower_reconfirm', '', true);
  return v_post.version;
end $$;
revoke all on function public.reconfirm_manpower_application(uuid) from public, anon;
grant execute on function public.reconfirm_manpower_application(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- 5. 작업자 수수료(10%) 실제 적용 잠금 — 대표 검토·승인 전까지 정산에 차감하지 않음(미리보기만 기록)
-- ---------------------------------------------------------------------
-- 작업자 수수료 10% 실제 차감 스위치. 대표 승인 후 SQL 로만 켬
insert into public.app_settings (key, value)
values ('manpower_worker_fee_enabled', 'false'::jsonb)
on conflict (key) do nothing;

commit;
