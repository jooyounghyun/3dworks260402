-- =====================================================================
-- REV-003: 통합 채팅 권한 · 알림함/발송 대기열(outbox) · 운영 대시보드 집계
--
-- 채팅
--   - 방 = (request_id, offer_id). offer_id 가 있으면 의뢰인 ↔ 견적/지원 당사자, 없으면 의뢰인 ↔ 관리자(기존 문의 채팅).
--   - 보내는 사람·역할은 서버가 정한다(브라우저가 보낸 sender_id/sender_role 은 무시하고 덮어씀).
--   - offer_id 는 같은 request_id 의 것이어야 한다. 참여자가 아니면 조회·전송·실시간 구독·첨부 불가
--     (Supabase Realtime 은 select RLS 를 따른다).
--   - 선택 전(모집 중)에도 대화 가능. 거절된 견적·취소된 의뢰 방은 읽기만 가능.
--   - 관리자는 의뢰인↔관리자 방은 기존처럼 참여, 다른 방은 목적을 적고 30분 열람 권한을 받은 뒤에만(기록 남음).
--   - 기존 메시지(관리자 문의 채팅의 offer_id null 포함)는 그대로 둔다. sender_role 값도 기존과 같게
--     customer / company(견적·지원 당사자: 업체 또는 작업자) / admin.
-- 알림
--   - 받는 사람은 서버가 정한다: 사용자가 직접 켠 수신 동의(알림 설정의 지역·공종)만 사용.
--     기존 회원의 지역·공종을 임의로 채우지 않는다(설정 안 한 회원에게는 새 요청 알림이 가지 않음).
--   - 알림함(notifications) + 발송 대기열(notification_outbox, 같은 키는 한 번만) → notify-dispatch 함수가 재시도 발송.
--   - 잠금화면 푸시 문구에는 주소·이름·전화번호·금액을 넣지 않는다.
-- 운영 대시보드
--   - 실제 DB 집계만. 테스트 결제(channel_mode=TEST)는 거래액·수수료·지급액에서 빼고 따로 센다.
--   - 모든 관리자 함수는 서버에서 관리자 확인(admin_assert).
--
-- 운영 DB 의 messages 기존 정책은 이름을 알 수 없어 이 마이그레이션이 messages 정책을 모두 지우고 새로 만든다.
-- 전제: 20261216000001 ~ 20261225000002 먼저 적용.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. messages 테이블 (운영에는 이미 있음: request_id, offer_id, sender_id, sender_role, content, created_at)
-- ---------------------------------------------------------------------
create table if not exists public.messages (
  id          uuid        primary key default gen_random_uuid(),
  request_id  uuid        not null references public.work_requests(id),
  offer_id    uuid        references public.offers(id),
  sender_id   uuid        not null,
  sender_role text        not null,
  content     text,
  created_at  timestamptz not null default now()
);
alter table public.messages
  add column if not exists client_msg_id   uuid,
  add column if not exists attachment_path text;
create unique index if not exists messages_client_dedup on public.messages (sender_id, client_msg_id) where client_msg_id is not null;
create index if not exists messages_room_idx on public.messages (request_id, offer_id, created_at);

-- 방에서의 내 역할 (참여자가 아니면 null). 관리자 열람 권한은 따로.
create or replace function public.chat_role(p_request uuid, p_offer uuid, p_uid uuid default auth.uid())
returns text
language plpgsql stable security definer set search_path = '' as $$
declare
  v_owner uuid;
  v_party uuid;
begin
  if p_uid is null then return null; end if;
  select wr.user_id into v_owner from public.work_requests wr where wr.id = p_request;
  if not found then return null; end if;
  if p_offer is null then
    if p_uid = v_owner then return 'customer'; end if;
    if public.current_user_is_admin() and p_uid = auth.uid() then return 'admin'; end if;
    return null;
  end if;
  select o.company_id into v_party from public.offers o where o.id = p_offer and o.request_id = p_request;
  if not found then return null; end if;          -- 다른 의뢰의 견적 → 방 없음
  if p_uid = v_owner then return 'customer'; end if;
  if p_uid = v_party then return 'company'; end if;
  return null;
end $$;
revoke all on function public.chat_role(uuid, uuid, uuid) from public, anon;
grant execute on function public.chat_role(uuid, uuid, uuid) to authenticated, service_role;

-- 관리자 열람 기록 (목적 필수, 30분)
create table if not exists public.chat_admin_access (
  id          bigint generated always as identity primary key,
  admin_id    uuid        not null,
  request_id  uuid        not null references public.work_requests(id),
  offer_id    uuid,
  purpose     text        not null check (char_length(purpose) between 5 and 300),
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '30 minutes'
);
alter table public.chat_admin_access enable row level security;
revoke all on public.chat_admin_access from anon, authenticated;
grant select on public.chat_admin_access to authenticated;
grant all on public.chat_admin_access to service_role;
drop policy if exists chat_admin_access_read on public.chat_admin_access;
create policy chat_admin_access_read on public.chat_admin_access for select to authenticated using (public.current_user_is_admin());
drop trigger if exists trg_chat_admin_access_append_only on public.chat_admin_access;
create trigger trg_chat_admin_access_append_only before update or delete on public.chat_admin_access
  for each row execute function public.guard_append_only();

create or replace function public.chat_admin_has_access(p_request uuid, p_offer uuid)
returns boolean
language sql stable security definer set search_path = '' as $$
  select public.current_user_is_admin() and exists (
    select 1 from public.chat_admin_access a
     where a.admin_id = auth.uid() and a.request_id = p_request
       and a.offer_id is not distinct from p_offer and a.expires_at > now())
$$;
revoke all on function public.chat_admin_has_access(uuid, uuid) from public, anon;
grant execute on function public.chat_admin_has_access(uuid, uuid) to authenticated;

create or replace function public.can_read_chat(p_request uuid, p_offer uuid)
returns boolean
language sql stable security definer set search_path = '' as $$
  select public.chat_role(p_request, p_offer) is not null or public.chat_admin_has_access(p_request, p_offer)
$$;
revoke all on function public.can_read_chat(uuid, uuid) from public, anon;
grant execute on function public.can_read_chat(uuid, uuid) to authenticated;

create or replace function public.admin_open_chat(p_request uuid, p_offer uuid, p_purpose text)
returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
  v_exp   timestamptz;
begin
  if coalesce(char_length(btrim(p_purpose)), 0) < 5 then
    raise exception '열람 목적을 5자 이상 적어주세요.' using errcode = '22023';
  end if;
  if p_offer is not null and not exists (select 1 from public.offers o where o.id = p_offer and o.request_id = p_request) then
    raise exception '의뢰와 견적이 맞지 않습니다.' using errcode = '22023';
  end if;
  insert into public.chat_admin_access (admin_id, request_id, offer_id, purpose)
  values (v_admin, p_request, p_offer, btrim(p_purpose)) returning expires_at into v_exp;
  perform public.admin_log('chat_open', p_request, jsonb_build_object('offer_id', p_offer, 'purpose', btrim(p_purpose)));
  return v_exp;
end $$;
revoke all on function public.admin_open_chat(uuid, uuid, text) from public, anon;
grant execute on function public.admin_open_chat(uuid, uuid, text) to authenticated;

-- 차단·신고
create table if not exists public.chat_blocks (
  blocker_id uuid not null,
  blocked_id uuid not null,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
alter table public.chat_blocks enable row level security;
revoke all on public.chat_blocks from anon, authenticated;
grant select, delete on public.chat_blocks to authenticated;
grant all on public.chat_blocks to service_role;
drop policy if exists chat_blocks_own on public.chat_blocks;
create policy chat_blocks_own on public.chat_blocks for select to authenticated using (blocker_id = auth.uid() or public.current_user_is_admin());
drop policy if exists chat_blocks_own_delete on public.chat_blocks;
create policy chat_blocks_own_delete on public.chat_blocks for delete to authenticated using (blocker_id = auth.uid());

create table if not exists public.chat_reports (
  id          bigint generated always as identity primary key,
  reporter_id uuid        not null,
  request_id  uuid        not null,
  offer_id    uuid,
  reported_id uuid,
  message_created_at timestamptz,
  reason      text        not null check (char_length(reason) between 2 and 500),
  status      text        not null default 'open' check (status in ('open', 'reviewed')),
  created_at  timestamptz not null default now()
);
alter table public.chat_reports enable row level security;
revoke all on public.chat_reports from anon, authenticated;
grant select on public.chat_reports to authenticated;
grant all on public.chat_reports to service_role;
drop policy if exists chat_reports_read on public.chat_reports;
create policy chat_reports_read on public.chat_reports for select to authenticated
  using (reporter_id = auth.uid() or public.current_user_is_admin());

create or replace function public.block_chat_user(p_user uuid)
returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or p_user is null or p_user = auth.uid() then
    raise exception '차단할 수 없습니다.' using errcode = '22023';
  end if;
  insert into public.chat_blocks (blocker_id, blocked_id) values (auth.uid(), p_user) on conflict do nothing;
end $$;
revoke all on function public.block_chat_user(uuid) from public, anon;
grant execute on function public.block_chat_user(uuid) to authenticated;

create or replace function public.report_chat(p_request uuid, p_offer uuid, p_reported uuid, p_message_created_at timestamptz, p_reason text)
returns bigint
language plpgsql security definer set search_path = '' as $$
declare
  v_id bigint;
begin
  if public.chat_role(p_request, p_offer) is null then
    raise exception '참여 중인 대화만 신고할 수 있습니다.' using errcode = '42501';
  end if;
  if coalesce(char_length(btrim(p_reason)), 0) < 2 then
    raise exception '신고 사유를 입력해주세요.' using errcode = '22023';
  end if;
  insert into public.chat_reports (reporter_id, request_id, offer_id, reported_id, message_created_at, reason)
  values (auth.uid(), p_request, p_offer, p_reported, p_message_created_at, btrim(p_reason)) returning id into v_id;
  return v_id;
end $$;
revoke all on function public.report_chat(uuid, uuid, uuid, timestamptz, text) from public, anon;
grant execute on function public.report_chat(uuid, uuid, uuid, timestamptz, text) to authenticated;

-- 메시지 전송 규칙 (브라우저 요청만 검사, service_role 시스템 메시지는 통과)
create or replace function public.guard_message_insert()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_role     text;
  v_req      text;
  v_offer_st text;
  v_other    uuid[];
  v_prefix   text;
begin
  -- SECURITY DEFINER 안에서는 current_user 가 함수 소유자이므로, 호출한 세션의 역할(role 설정)로 판단
  if coalesce(current_setting('role', true), 'none') not in ('anon', 'authenticated') then
    return new;
  end if;
  v_role := public.chat_role(new.request_id, new.offer_id);
  if v_role is null and public.chat_admin_has_access(new.request_id, new.offer_id) then
    v_role := 'admin';
  end if;
  if v_role is null then
    raise exception '이 대화에 참여할 수 없습니다.' using errcode = '42501';
  end if;
  new.sender_id := auth.uid();
  new.sender_role := v_role;
  new.created_at := now();

  select wr.status into v_req from public.work_requests wr where wr.id = new.request_id;
  if v_req = 'cancelled' then
    raise exception '취소된 의뢰의 대화는 읽기만 가능합니다.' using errcode = '22023';
  end if;
  if new.offer_id is not null then
    select o.status into v_offer_st from public.offers o where o.id = new.offer_id;
    if v_offer_st = 'rejected' then
      raise exception '거절된 견적의 대화는 읽기만 가능합니다.' using errcode = '22023';
    end if;
  end if;

  new.content := nullif(btrim(coalesce(new.content, '')), '');
  if new.content is null and new.attachment_path is null then
    raise exception '내용을 입력해주세요.' using errcode = '22023';
  end if;
  if char_length(coalesce(new.content, '')) > 2000 then
    raise exception '메시지는 2,000자까지 보낼 수 있습니다.' using errcode = '22023';
  end if;
  if new.attachment_path is not null then
    v_prefix := new.request_id::text || '/' || coalesce(new.offer_id::text, 'admin') || '/';
    if left(new.attachment_path, length(v_prefix)) <> v_prefix or new.attachment_path ~ '\.\.'
       or new.attachment_path !~ '\.(jpg|jpeg|png|webp)$' then
      raise exception '첨부 파일 경로가 올바르지 않습니다.' using errcode = '22023';
    end if;
  end if;

  -- 상대방이 나를 차단했으면 전송 불가
  select array_agg(x) into v_other from (
    select wr.user_id as x from public.work_requests wr where wr.id = new.request_id
    union select o.company_id from public.offers o where o.id = new.offer_id) s where x <> auth.uid();
  if exists (select 1 from public.chat_blocks b where b.blocker_id = any(coalesce(v_other, '{}')) and b.blocked_id = auth.uid()) then
    raise exception '상대방이 대화를 차단했습니다.' using errcode = '42501';
  end if;

  -- 도배 방지: 1분에 30개
  if (select count(*) from public.messages m where m.sender_id = auth.uid() and m.created_at > now() - interval '1 minute') >= 30 then
    raise exception '메시지를 너무 많이 보냈습니다. 잠시 후 다시 보내주세요.' using errcode = '54000';
  end if;
  return new;
end $$;
drop trigger if exists trg_guard_message_insert on public.messages;
create trigger trg_guard_message_insert before insert on public.messages
  for each row execute function public.guard_message_insert();

-- 기존 정책 모두 제거 후 참여자 정책만
alter table public.messages enable row level security;
do $$
declare r record;
begin
  for r in select policyname from pg_policies where schemaname = 'public' and tablename = 'messages' loop
    execute format('drop policy %I on public.messages', r.policyname);
  end loop;
end $$;
revoke all on public.messages from anon, authenticated;
grant select, insert on public.messages to authenticated;
grant all on public.messages to service_role;
create policy messages_participant_read on public.messages for select to authenticated
  using (public.can_read_chat(request_id, offer_id));
create policy messages_participant_insert on public.messages for insert to authenticated
  with check (public.can_read_chat(request_id, offer_id));

-- 읽음 표시
create table if not exists public.message_reads (
  user_id      uuid        not null,
  request_id   uuid        not null,
  offer_key    text        not null,   -- offer_id 문자열, 관리자 문의 방은 'admin'
  last_read_at timestamptz not null,
  primary key (user_id, request_id, offer_key)
);
alter table public.message_reads enable row level security;
revoke all on public.message_reads from anon, authenticated;
grant all on public.message_reads to service_role;

create or replace function public.mark_chat_read(p_request uuid, p_offer uuid)
returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare
  v_now timestamptz := now();
begin
  if public.chat_role(p_request, p_offer) is null then
    raise exception '이 대화에 참여할 수 없습니다.' using errcode = '42501';
  end if;
  insert into public.message_reads (user_id, request_id, offer_key, last_read_at)
  values (auth.uid(), p_request, coalesce(p_offer::text, 'admin'), v_now)
  on conflict (user_id, request_id, offer_key) do update set last_read_at = greatest(public.message_reads.last_read_at, excluded.last_read_at);
  return v_now;
end $$;
revoke all on function public.mark_chat_read(uuid, uuid) from public, anon;
grant execute on function public.mark_chat_read(uuid, uuid) to authenticated;

-- 내가 참여한 방별 안 읽은 수 + 상대가 마지막으로 읽은 시각(읽음 표시)
create or replace function public.chat_rooms_state()
returns table (request_id uuid, offer_id uuid, my_role text, unread integer, last_message_at timestamptz, other_last_read_at timestamptz)
language sql stable security definer set search_path = '' as $$
  with rooms as (
    select distinct m.request_id, m.offer_id from public.messages m
     where public.chat_role(m.request_id, m.offer_id) is not null
  )
  select r.request_id, r.offer_id, public.chat_role(r.request_id, r.offer_id),
         (select count(*)::integer from public.messages m
           where m.request_id = r.request_id and m.offer_id is not distinct from r.offer_id
             and m.sender_id <> auth.uid()
             and m.created_at > coalesce((select mr.last_read_at from public.message_reads mr
                                           where mr.user_id = auth.uid() and mr.request_id = r.request_id
                                             and mr.offer_key = coalesce(r.offer_id::text, 'admin')), '-infinity')),
         (select max(m.created_at) from public.messages m where m.request_id = r.request_id and m.offer_id is not distinct from r.offer_id),
         (select max(mr.last_read_at) from public.message_reads mr
           where mr.request_id = r.request_id and mr.offer_key = coalesce(r.offer_id::text, 'admin') and mr.user_id <> auth.uid())
    from rooms r
$$;
revoke all on function public.chat_rooms_state() from public, anon;
grant execute on function public.chat_rooms_state() to authenticated;

-- 사진 첨부: 비공개 버킷, 경로 = {request_id}/{offer_id|admin}/{파일}. 참여자만 올리기·보기.
do $$
begin
  if to_regclass('storage.buckets') is null or to_regclass('storage.objects') is null then
    raise notice 'storage 스키마 없음: 채팅 첨부 버킷 설정 건너뜀(로컬 테스트 DB)';
    return;
  end if;
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('chat-attachments', 'chat-attachments', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
  on conflict (id) do update set public = false, file_size_limit = 5242880,
    allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp'];
  execute 'drop policy if exists chat_attach_read on storage.objects';
  execute 'drop policy if exists chat_attach_insert on storage.objects';
  execute $p$create policy chat_attach_read on storage.objects for select to authenticated
    using (bucket_id = 'chat-attachments'
           and public.can_read_chat((storage.foldername(name))[1]::uuid,
                                    nullif((storage.foldername(name))[2], 'admin')::uuid))$p$;
  execute $p$create policy chat_attach_insert on storage.objects for insert to authenticated
    with check (bucket_id = 'chat-attachments'
           and public.chat_role((storage.foldername(name))[1]::uuid,
                                nullif((storage.foldername(name))[2], 'admin')::uuid) is not null)$p$;
end $$;

-- ---------------------------------------------------------------------
-- 2. 알림 설정 · 기기 · 알림함 · 발송 대기열
-- ---------------------------------------------------------------------
create table if not exists public.notification_preferences (
  user_id          uuid        primary key,
  new_request_push boolean     not null default false,
  regions          text[]      not null default '{}',
  trades           text[]      not null default '{}',
  updated_at       timestamptz not null default now()
);
alter table public.notification_preferences enable row level security;
revoke all on public.notification_preferences from anon, authenticated;
grant select on public.notification_preferences to authenticated;
grant all on public.notification_preferences to service_role;
drop policy if exists notification_preferences_own on public.notification_preferences;
create policy notification_preferences_own on public.notification_preferences for select to authenticated using (user_id = auth.uid());

-- 시·도 이름 정리 (서울특별시 → 서울, 경기도 → 경기). 모르는 지역은 null.
create or replace function public.normalize_region(p text)
returns text
language sql immutable set search_path = '' as $$
  select case when s in ('서울','부산','대구','인천','광주','대전','울산','세종','경기','강원','충북','충남','전북','전남','경북','경남','제주') then s end
    from (select case w
                   when '충청북도' then '충북' when '충청남도' then '충남' when '전라북도' then '전북' when '전북특별자치도' then '전북'
                   when '전라남도' then '전남' when '경상북도' then '경북' when '경상남도' then '경남'
                   when '강원특별자치도' then '강원' when '제주특별자치도' then '제주'
                   else regexp_replace(w, '(특별자치시|특별자치도|특별시|광역시|도)$', '') end as s
            from (select split_part(btrim(coalesce(p, '')), ' ', 1) as w) a) b
$$;

-- 알림 공종 코드 = 의뢰 종류(demolition, waste, restoration, electric, pipe, other) 또는 인력 직종(일반인부, 철거공, 전기공, 설비공)
create or replace function public.set_notification_preferences(p_new_request_push boolean, p_regions text[], p_trades text[])
returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_regions text[];
begin
  if auth.uid() is null then raise exception '로그인이 필요합니다.' using errcode = '42501'; end if;
  select coalesce(array_agg(distinct x), '{}') into v_regions
    from (select case when r = '전국' then '전국' else public.normalize_region(r) end x from unnest(coalesce(p_regions, '{}')) r) s
   where x is not null;
  if array_length(coalesce(p_regions, '{}'), 1) is not null and array_length(v_regions, 1) is null then
    raise exception '알 수 없는 지역입니다.' using errcode = '22023';
  end if;
  if exists (select 1 from unnest(coalesce(p_trades, '{}')) t
              where t not in ('demolition','waste','restoration','electric','pipe','other','일반인부','철거공','전기공','설비공')) then
    raise exception '알 수 없는 공종입니다.' using errcode = '22023';
  end if;
  insert into public.notification_preferences (user_id, new_request_push, regions, trades, updated_at)
  values (auth.uid(), coalesce(p_new_request_push, false), v_regions, coalesce(p_trades, '{}'), now())
  on conflict (user_id) do update set new_request_push = excluded.new_request_push, regions = excluded.regions,
    trades = excluded.trades, updated_at = now();
end $$;
revoke all on function public.set_notification_preferences(boolean, text[], text[]) from public, anon;
grant execute on function public.set_notification_preferences(boolean, text[], text[]) to authenticated;

create table if not exists public.notifications (
  id          uuid        primary key default gen_random_uuid(),
  user_id     uuid        not null,
  kind        text        not null,
  title       text        not null,
  body        text        not null default '',
  link        text,
  request_id  uuid,
  created_at  timestamptz not null default now(),
  read_at     timestamptz
);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);
alter table public.notifications enable row level security;
revoke all on public.notifications from anon, authenticated;
grant select on public.notifications to authenticated;
grant all on public.notifications to service_role;
drop policy if exists notifications_own on public.notifications;
create policy notifications_own on public.notifications for select to authenticated using (user_id = auth.uid());

create table if not exists public.notification_outbox (
  id              bigint generated always as identity primary key,
  notification_id uuid        references public.notifications(id) on delete cascade,
  user_id         uuid        not null,
  idempotency_key text        not null unique,
  push_title      text        not null,
  push_body       text        not null,
  link            text,
  status          text        not null default 'pending' check (status in ('pending', 'sending', 'sent', 'failed', 'dead', 'skipped')),
  attempts        integer     not null default 0,
  next_attempt_at timestamptz not null default now(),
  last_error      text,
  created_at      timestamptz not null default now(),
  sent_at         timestamptz
);
create index if not exists notification_outbox_due on public.notification_outbox (status, next_attempt_at);
alter table public.notification_outbox enable row level security;
revoke all on public.notification_outbox from anon, authenticated;
grant select on public.notification_outbox to authenticated;
grant all on public.notification_outbox to service_role;
drop policy if exists notification_outbox_admin on public.notification_outbox;
create policy notification_outbox_admin on public.notification_outbox for select to authenticated using (public.current_user_is_admin());

insert into public.app_settings (key, value) values
  ('admin_delay_alert_minutes', '[30, 120]'::jsonb),   -- 응답 없는 요청 재알림 시점(분). 대표 확인 필요
  ('notification_max_per_user_per_hour', '20'::jsonb)  -- 사용자당 시간당 최대 푸시(도배 방지)
on conflict (key) do nothing;

-- 알림 1건 + 푸시 대기열 1건 (같은 키는 한 번만). 푸시 문구는 민감정보 없는 일반 문구.
create or replace function public.enqueue_notification(
  p_user uuid, p_kind text, p_title text, p_body text, p_link text, p_request uuid, p_key text, p_push boolean default true
)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_nid uuid;
  v_limit integer := coalesce((select (value #>> '{}')::integer from public.app_settings where key = 'notification_max_per_user_per_hour'), 20);
begin
  if p_user is null or exists (select 1 from public.notification_outbox where idempotency_key = p_key) then
    return false;
  end if;
  insert into public.notifications (user_id, kind, title, body, link, request_id)
  values (p_user, p_kind, left(p_title, 80), left(coalesce(p_body, ''), 200), p_link, p_request)
  returning id into v_nid;
  insert into public.notification_outbox (notification_id, user_id, idempotency_key, push_title, push_body, link, status)
  values (v_nid, p_user, p_key, '3D해결사', '새 알림이 있습니다. 앱에서 확인해주세요.', p_link,
          case when not p_push then 'skipped'
               when (select count(*) from public.notification_outbox o
                      where o.user_id = p_user and o.created_at > now() - interval '1 hour' and o.status <> 'skipped') >= v_limit
               then 'skipped' else 'pending' end)
  on conflict (idempotency_key) do nothing;
  return true;
end $$;
revoke all on function public.enqueue_notification(uuid, text, text, text, text, uuid, text, boolean) from public, anon, authenticated;

create or replace function public.request_region(p_payload jsonb)
returns text
language sql immutable set search_path = '' as $$
  select public.normalize_region((select v from jsonb_each_text(coalesce(p_payload -> 'fields', '{}'::jsonb)) e(k, v)
                                   where k like '%Location' and coalesce(v, '') <> '' limit 1))
$$;

-- 새 요청 대상자 (서버 결정): 수신 동의 + 지역 + 공종 + 회원 종류
create or replace function public.notify_new_request_targets(p_request uuid)
returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_req   record;
  v_region text;
  v_trades text[];
  v_type_label text;
  v_user_type text;
  n integer := 0;
  r record;
begin
  select wr.id, wr.user_id, wr.request_type, wr.payload into v_req from public.work_requests wr where wr.id = p_request;
  if not found then return 0; end if;
  v_region := public.request_region(v_req.payload);
  if v_req.request_type = 'manpower' then
    select coalesce(array_agg(distinct e ->> 'trade'), '{}') into v_trades
      from public.manpower_postings p, jsonb_array_elements(p.items) e where p.request_id = p_request;
    v_user_type := 'worker';
    v_type_label := '인력 모집';
  else
    v_trades := array[coalesce(v_req.request_type, 'other')];
    v_user_type := 'company';
    v_type_label := '새 공사 요청';
  end if;

  -- 관리자: 항상
  for r in select p.id from public.profiles p where p.is_admin loop
    if public.enqueue_notification(r.id, 'admin_new_request', '새 요청 접수',
         coalesce(v_region, '지역 미상') || ' · ' || v_type_label, '/admin.html#request=' || p_request, p_request,
         'newreq-admin:' || p_request || ':' || r.id) then n := n + 1; end if;
  end loop;

  if v_region is null then return n; end if;   -- 지역을 모르면 회원 알림 안 보냄(임의 추정 안 함)
  for r in
    select np.user_id from public.notification_preferences np join public.profiles p on p.id = np.user_id
     where np.new_request_push and p.user_type = v_user_type and np.user_id <> v_req.user_id
       and (v_region = any(np.regions) or '전국' = any(np.regions))
       and np.trades && v_trades
  loop
    if public.enqueue_notification(r.user_id, 'new_request', v_type_label,
         v_region || ' 지역 새 요청이 등록되었습니다.', '/#request=' || p_request, p_request,
         'newreq:' || p_request || ':' || r.user_id) then n := n + 1; end if;
  end loop;
  return n;
end $$;
revoke all on function public.notify_new_request_targets(uuid) from public, anon, authenticated;

create or replace function public.trg_notify_new_request()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_table_name = 'work_requests' then
    if new.request_type is distinct from 'manpower' then perform public.notify_new_request_targets(new.id); end if;
  elsif tg_table_name = 'manpower_postings' then
    perform public.notify_new_request_targets(new.request_id);  -- 인력: 공고(직종)가 정해진 뒤 알림
  end if;
  return new;
end $$;
drop trigger if exists trg_notify_new_request on public.work_requests;
create trigger trg_notify_new_request after insert on public.work_requests
  for each row execute function public.trg_notify_new_request();
drop trigger if exists trg_notify_new_posting on public.manpower_postings;
create trigger trg_notify_new_posting after insert on public.manpower_postings
  for each row execute function public.trg_notify_new_request();

-- 새 견적/지원 → 의뢰인, 선택 → 당사자
create or replace function public.trg_notify_offer()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_owner uuid;
  v_type text;
begin
  select wr.user_id, wr.request_type into v_owner, v_type from public.work_requests wr where wr.id = new.request_id;
  if tg_op = 'INSERT' then
    perform public.enqueue_notification(v_owner, 'new_offer',
      case when v_type = 'manpower' then '새 작업자 지원' else '새 견적 도착' end, '요청에 새 응답이 있습니다.',
      '/#request=' || new.request_id, new.request_id, 'offer:' || new.id);
  elsif new.status = 'selected' and old.status is distinct from 'selected' then
    perform public.enqueue_notification(new.company_id, 'offer_selected', '선택되었습니다', '결제가 확인되면 일정이 확정됩니다.',
      '/#request=' || new.request_id, new.request_id, 'selected:' || new.id);
  end if;
  return new;
end $$;
drop trigger if exists trg_notify_offer on public.offers;
create trigger trg_notify_offer after insert or update of status on public.offers
  for each row execute function public.trg_notify_offer();

-- 새 채팅 → 상대방 (방마다 10분에 1번만 푸시)
create or replace function public.trg_notify_message()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  r record;
  v_bucket text := to_char(date_trunc('minute', now()) - make_interval(mins => extract(minute from now())::integer % 10), 'YYYYMMDDHH24MI');
begin
  for r in
    select x as uid from (
      select wr.user_id as x from public.work_requests wr where wr.id = new.request_id
      union select o.company_id from public.offers o where o.id = new.offer_id) s
     where x is not null and x <> new.sender_id
  loop
    perform public.enqueue_notification(r.uid, 'chat', '새 메시지', '대화방에 새 메시지가 있습니다.',
      '/#chat=' || new.request_id || ':' || coalesce(new.offer_id::text, 'admin'), new.request_id,
      'chat:' || new.request_id || ':' || coalesce(new.offer_id::text, 'admin') || ':' || r.uid || ':' || v_bucket);
  end loop;
  return new;
end $$;
drop trigger if exists trg_notify_message on public.messages;
create trigger trg_notify_message after insert on public.messages
  for each row execute function public.trg_notify_message();

-- 응답 없는 요청 재알림 (관리자, 설정된 분 단위 시점마다 1번, 실행당 최대 50건)
create or replace function public.enqueue_delay_alerts()
returns integer
language plpgsql security definer set search_path = '' as $$
declare
  m integer;
  n integer := 0;
  r record;
  a record;
begin
  for m in select (x #>> '{}')::integer from jsonb_array_elements(coalesce((select value from public.app_settings where key = 'admin_delay_alert_minutes'), '[30,120]')) x loop
    for r in
      select wr.id, wr.request_type, wr.payload from public.work_requests wr
       where wr.status = 'pending' and wr.created_at < now() - make_interval(mins => m)
         and wr.created_at > now() - interval '3 days'
         and not exists (select 1 from public.offers o where o.request_id = wr.id)
       order by wr.created_at limit 50
    loop
      for a in select p.id from public.profiles p where p.is_admin loop
        if public.enqueue_notification(a.id, 'admin_delay', '응답 없는 요청 (' || m || '분)',
             coalesce(public.request_region(r.payload), '지역 미상') || ' · ' || coalesce(r.request_type, '-') || ' 요청에 아직 응답이 없습니다.',
             '/admin.html#request=' || r.id, r.id, 'delay:' || r.id || ':' || m || ':' || a.id) then
          n := n + 1;
        end if;
      end loop;
    end loop;
  end loop;
  return n;
end $$;
revoke all on function public.enqueue_delay_alerts() from public, anon, authenticated;
grant execute on function public.enqueue_delay_alerts() to service_role;

-- 알림함 읽음 처리
create or replace function public.mark_notifications_read(p_ids uuid[] default null)
returns integer
language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  update public.notifications set read_at = now()
   where user_id = auth.uid() and read_at is null and (p_ids is null or id = any(p_ids));
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.mark_notifications_read(uuid[]) from public, anon;
grant execute on function public.mark_notifications_read(uuid[]) to authenticated;

-- 발송기(notify-dispatch, service_role) 전용: 대기열 가져가기 / 결과 기록
create or replace function public.claim_notification_batch(p_limit integer default 50)
returns setof public.notification_outbox
language sql security definer set search_path = '' as $$
  update public.notification_outbox o set status = 'sending', attempts = o.attempts + 1
   where o.id in (select x.id from public.notification_outbox x
                   where x.status in ('pending', 'failed') and x.next_attempt_at <= now()
                   order by x.id limit least(greatest(coalesce(p_limit, 50), 1), 200)
                   for update skip locked)
  returning o.*
$$;
revoke all on function public.claim_notification_batch(integer) from public, anon, authenticated;
grant execute on function public.claim_notification_batch(integer) to service_role;

create or replace function public.finish_notification(p_id bigint, p_ok boolean, p_error text default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v public.notification_outbox%rowtype;
begin
  select * into v from public.notification_outbox where id = p_id for update;
  if not found or v.status <> 'sending' then return 'invalid_state'; end if;
  if p_ok then
    update public.notification_outbox set status = 'sent', sent_at = now(), last_error = null where id = p_id;
    return 'sent';
  end if;
  update public.notification_outbox
     set status = case when v.attempts >= 6 then 'dead' else 'failed' end,
         next_attempt_at = now() + make_interval(mins => (2 ^ least(v.attempts, 6))::integer),
         last_error = left(p_error, 300)
   where id = p_id;
  return case when v.attempts >= 6 then 'dead' else 'failed' end;
end $$;
revoke all on function public.finish_notification(bigint, boolean, text) from public, anon, authenticated;
grant execute on function public.finish_notification(bigint, boolean, text) to service_role;

-- ---------------------------------------------------------------------
-- 3. 운영 대시보드 (관리자 전용, 실제 집계만)
--    날짜는 한국 시간(KST) 기준 [p_from, p_to] 포함
-- ---------------------------------------------------------------------
create or replace function public.admin_dashboard_summary(
  p_from date, p_to date, p_region text default null, p_trade text default null
)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
  v_start timestamptz := (p_from::timestamp at time zone 'Asia/Seoul');
  v_end   timestamptz := ((p_to + 1)::timestamp at time zone 'Asia/Seoul');
  v_region text := nullif(p_region, '');
  v_trade text := nullif(p_trade, '');
  v jsonb;
begin
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 366 then
    raise exception '기간을 1년 이내로 지정해주세요.' using errcode = '22023';
  end if;
  with req as (
    select wr.* from public.work_requests wr
     where wr.created_at >= v_start and wr.created_at < v_end
       and (v_region is null or public.request_region(wr.payload) = v_region)
       and (v_trade is null or wr.request_type = v_trade)
  ), pay as (
    select p.* from public.payments p join req on req.id = p.request_id
  )
  select jsonb_build_object(
    'range', jsonb_build_object('from', p_from, 'to', p_to, 'tz', 'Asia/Seoul'),
    'requests', jsonb_build_object(
       'total', (select count(*) from req),
       'by_status', coalesce((select jsonb_object_agg(status, c) from (select status, count(*) c from req group by status) s), '{}'::jsonb),
       'by_type', coalesce((select jsonb_object_agg(coalesce(request_type, '-'), c) from (select request_type, count(*) c from req group by request_type) s), '{}'::jsonb),
       'no_response_30m', (select count(*) from req where status = 'pending' and created_at < now() - interval '30 minutes'
                             and not exists (select 1 from public.offers o where o.request_id = req.id)),
       'avg_first_response_min', (select round(avg(extract(epoch from (fo.first_at - req.created_at)) / 60)::numeric, 1)
                                    from req join lateral (select min(o.created_at) first_at from public.offers o where o.request_id = req.id) fo on fo.first_at is not null)),
    'offers', (select count(*) from public.offers o join req on req.id = o.request_id),
    'payments', jsonb_build_object(
       'live_enabled', public.payment_environment() = 'live',
       'environment', public.payment_environment(),
       'live_paid_count', (select count(*) from pay where not is_test and status in ('paid', 'refund_pending', 'partially_refunded', 'refunded')),
       'gross_volume', (select coalesce(sum(paid_amount), 0) from pay where not is_test and status in ('paid', 'refund_pending', 'partially_refunded', 'refunded')),
       'refunded', (select coalesce(sum(refunded_amount), 0) from pay where not is_test),
       'fee_revenue', (select coalesce(sum(coalesce((breakdown ->> 'business_fee')::bigint, 0) + coalesce((breakdown ->> 'payee_fee_total')::bigint, 0)), 0)
                         from pay where not is_test and status in ('paid', 'refund_pending', 'partially_refunded')),
       -- 확인 필요는 조회 기간과 상관없이 전체(오래된 건이 빠지지 않게). 상태 또는 확인 표시(review_flagged_at)
       'needs_review', (select count(*) from public.payments x where not x.is_test
                          and (x.status in ('needs_review', 'amount_mismatch', 'duplicate_paid') or x.review_flagged_at is not null)),
       'virtual_account_waiting', (select count(*) from pay where not is_test and status = 'virtual_account_issued'),
       'test_payment_count', (select count(*) from pay where is_test),
       'test_needs_review', (select count(*) from public.payments x where x.is_test
                               and (x.status in ('needs_review', 'amount_mismatch', 'duplicate_paid') or x.review_flagged_at is not null))),
    'settlements', jsonb_build_object(
       'scheduled', (select coalesce(sum(s.payout_amount), 0) from public.settlements s join pay on pay.id = s.payment_id where not pay.is_test and s.status = 'scheduled'),
       'ready', (select coalesce(sum(s.payout_amount), 0) from public.settlements s join pay on pay.id = s.payment_id where not pay.is_test and s.status = 'ready'),
       'on_hold', (select count(*) from public.settlements s join pay on pay.id = s.payment_id where not pay.is_test and s.status = 'on_hold'),
       'paid_out', (select coalesce(sum(s.payout_amount), 0) from public.settlements s join pay on pay.id = s.payment_id where not pay.is_test and s.status = 'paid_out'),
       'payouts_enabled', public.setting_enabled('payouts_enabled')),
    'refund_requests_open', (select count(*) from public.refund_requests r join req on req.id = r.request_id where r.status in ('requested', 'approved', 'processing', 'failed')),
    'notifications', jsonb_build_object(
       'pending', (select count(*) from public.notification_outbox where status in ('pending', 'sending')),
       'failed', (select count(*) from public.notification_outbox where status = 'failed'),
       'dead', (select count(*) from public.notification_outbox where status = 'dead')),
    'chat_reports_open', (select count(*) from public.chat_reports where status = 'open')
  ) into v;
  return v;
end $$;
revoke all on function public.admin_dashboard_summary(date, date, text, text) from public, anon;
grant execute on function public.admin_dashboard_summary(date, date, text, text) to authenticated;

-- KPI 클릭 → 목록 (필터·검색, 최대 200건)
create or replace function public.admin_list_requests(
  p_from date, p_to date, p_region text default null, p_trade text default null,
  p_status text default null, p_search text default null, p_urgent boolean default false
)
returns table (id uuid, created_at timestamptz, request_type text, status text, region text,
               offer_count integer, payment_status text, minutes_waiting integer)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
begin
  return query
  select wr.id, wr.created_at, wr.request_type, wr.status, public.request_region(wr.payload),
         (select count(*)::integer from public.offers o where o.request_id = wr.id),
         (select p.status from public.payments p where p.request_id = wr.id order by p.created_at desc limit 1),
         (extract(epoch from (now() - wr.created_at)) / 60)::integer
    from public.work_requests wr
   where wr.created_at >= (p_from::timestamp at time zone 'Asia/Seoul')
     and wr.created_at < ((p_to + 1)::timestamp at time zone 'Asia/Seoul')
     and (nullif(p_region, '') is null or public.request_region(wr.payload) = p_region)
     and (nullif(p_trade, '') is null or wr.request_type = p_trade)
     and (nullif(p_status, '') is null or wr.status = p_status)
     and (nullif(p_search, '') is null or wr.id::text like lower(btrim(p_search)) || '%'
          or exists (select 1 from jsonb_each_text(coalesce(wr.payload -> 'fields', '{}'::jsonb)) e(k, v)
                      where k like '%Location' and v ilike '%' || btrim(p_search) || '%'))
     and (not coalesce(p_urgent, false)
          or (wr.status = 'pending' and wr.created_at < now() - interval '30 minutes'
              and not exists (select 1 from public.offers o where o.request_id = wr.id)))
   order by wr.created_at desc
   limit 200;
end $$;
revoke all on function public.admin_list_requests(date, date, text, text, text, text, boolean) from public, anon;
grant execute on function public.admin_list_requests(date, date, text, text, text, text, boolean) to authenticated;

-- 요청별 타임라인 (개인정보 없이 이벤트만)
create or replace function public.admin_request_timeline(p_request uuid)
returns table (at timestamptz, kind text, detail jsonb)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
begin
  return query
  select * from (
    select wr.created_at, 'request_created'::text, jsonb_build_object('type', wr.request_type, 'status', wr.status, 'region', public.request_region(wr.payload))
      from public.work_requests wr where wr.id = p_request
    union all
    select v.created_at, 'posting_version', jsonb_build_object('version', v.version, 'reason', v.change_reason, 'labor_total', v.snapshot -> 'labor_total')
      from public.manpower_posting_versions v where v.request_id = p_request
    union all
    select o.created_at, 'offer', jsonb_build_object('offer_id', o.id, 'status', o.status, 'price_amount', o.price_amount, 'posting_item', o.posting_item_key)
      from public.offers o where o.request_id = p_request
    union all
    select p.created_at, 'payment_ready', jsonb_build_object('payment_id', p.payment_id, 'amount', p.amount, 'method', p.pay_method, 'channel', p.channel_mode)
      from public.payments p where p.request_id = p_request
    union all
    select p.updated_at, 'payment_status', jsonb_build_object('payment_id', p.payment_id, 'status', p.status, 'reason', p.failure_reason)
      from public.payments p where p.request_id = p_request and p.status <> 'ready'
    union all
    select e.created_at, 'refund_' || e.event, jsonb_build_object('refund_id', r.id, 'amount', r.amount) || e.detail
      from public.refund_events e join public.refund_requests r on r.id = e.refund_id where r.request_id = p_request
    union all
    select l.created_at, 'settlement_' || l.event, jsonb_build_object('settlement_id', l.settlement_id, 'status', l.new_status, 'payout', l.payout_amount, 'note', l.note)
      from public.settlement_ledger l join public.settlements s on s.id = l.settlement_id where s.request_id = p_request
    union all
    select n.created_at, 'notification', jsonb_build_object('kind', n.kind, 'push', o.status, 'attempts', o.attempts, 'error', o.last_error)
      from public.notifications n left join public.notification_outbox o on o.notification_id = n.id where n.request_id = p_request
    union all
    select a.created_at, 'admin_' || a.action, a.detail
      from public.admin_audit_log a
     where a.target_id = p_request or a.target_id in (select p.id from public.payments p where p.request_id = p_request)
  ) t(at, kind, detail)
  order by 1;
end $$;
revoke all on function public.admin_request_timeline(uuid) from public, anon;
grant execute on function public.admin_request_timeline(uuid) to authenticated;

-- 발송 실패 재시도 (관리자)
create or replace function public.admin_retry_notification(p_id bigint)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  v_admin uuid := public.admin_assert();
begin
  update public.notification_outbox set status = 'pending', next_attempt_at = now()
   where id = p_id and status in ('failed', 'dead');
  if not found then return 'unchanged'; end if;
  perform public.admin_log('notification_retry', null, jsonb_build_object('outbox_id', p_id));
  return 'queued';
end $$;
revoke all on function public.admin_retry_notification(bigint) from public, anon;
grant execute on function public.admin_retry_notification(bigint) to authenticated;


-- 관리자: 결제 '확인 필요' 표시를 확인 후 해제(메모 남김). 상태는 바꾸지 않는다.
create or replace function public.admin_clear_payment_review(p_payment uuid, p_note text)
returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.current_user_is_admin() then
    raise exception '관리자만 처리할 수 있습니다.' using errcode = '42501';
  end if;
  if coalesce(btrim(p_note), '') = '' then
    raise exception '확인 메모를 입력해주세요.' using errcode = '22023';
  end if;
  update public.payments
     set review_reason = left(coalesce(review_reason, '') || ' / 확인 완료: ' || btrim(p_note), 500),
         review_flagged_at = null, updated_at = now()
   where id = p_payment and review_flagged_at is not null;
  if not found then
    raise exception '확인 표시가 있는 결제를 찾을 수 없습니다.' using errcode = '22023';
  end if;
end $$;
revoke all on function public.admin_clear_payment_review(uuid, text) from public, anon;
grant execute on function public.admin_clear_payment_review(uuid, text) to authenticated;

commit;
