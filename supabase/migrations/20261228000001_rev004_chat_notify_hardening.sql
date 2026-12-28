-- =====================================================================
-- REV-004 / REV-005: 채팅·알림 보안 보완 + 의뢰 상태 제약
--
--   1. work_requests_status_check: 운영의 기존 5개 값(pending, payment_pending, matched, completed, cancelled)을
--      그대로 두고 disputed(분쟁)만 추가한다. (운영 제약에는 disputed 가 없어 분쟁 처리 함수가 실패함)
--   2. Realtime: supabase_realtime publication 에 messages 를 등록(이미 있으면 그대로). 실시간 수신도
--      messages 읽기 정책(참여자·목적 기록한 관리자만)을 따른다.
--   3. 채팅 사진: 메시지 저장 때 서버가 Storage 객체의 존재·올린 사람·형식·크기를 확인
--      (storage.objects 가 있는 Supabase 에서만. 로컬 테스트 DB 에서는 테스트가 흉내 테이블을 만들어 확인)
--      + 메시지 없이 남은 사진 파일 목록(정리용, service_role)
--   4. 알림: 알림함(앱 안)은 항상 받고, 휴대폰 푸시는 push_enabled(푸시 동의)일 때만 발송
--   5. 고객 문의 → 관리자 알림을 서버 트리거로 (브라우저의 notify-new-inquiry 호출 대체)
--      새 요청 알림은 이미 서버 트리거(trg_notify_new_request)가 담당 → 브라우저의 notify-new-request 호출 제거
--
-- 이 파일은 마이그레이션 이력(20261226052645 관리자 핫픽스 포함)을 바꾸지 않는다.
-- 운영 적용은 `supabase db push` 를 쓰지 말고 파일 단위로 적용한다(docs/rev-005-test-isolation.md).
-- 전제: 20261216000002 ~ 20261225000003 먼저 적용.
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. 의뢰 상태 제약 (기존 값 유지 + disputed)
-- ---------------------------------------------------------------------
alter table public.work_requests drop constraint if exists work_requests_status_check;
alter table public.work_requests add constraint work_requests_status_check
  check (status in ('pending', 'payment_pending', 'matched', 'completed', 'cancelled', 'disputed'));

-- ---------------------------------------------------------------------
-- 2. Realtime publication
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables
                      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages') then
    execute 'alter publication supabase_realtime add table public.messages';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 3. 채팅 사진 서버 확인
--    경로 규칙(요청/견적 폴더, 확장자)은 guard_message_insert 가 이미 확인. 여기서는 실제 파일을 본다.
-- ---------------------------------------------------------------------
create or replace function public.guard_message_attachment()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_obj   jsonb;
  v_owner text;
  v_mime  text;
  v_size  bigint;
begin
  if new.attachment_path is null
     or coalesce(current_setting('role', true), 'none') not in ('anon', 'authenticated') then
    return new;
  end if;
  if to_regclass('storage.objects') is null then
    return new;   -- Storage 가 없는 DB(로컬 테스트)
  end if;
  execute 'select to_jsonb(o) from storage.objects o where o.bucket_id = $1 and o.name = $2'
    into v_obj using 'chat-attachments', new.attachment_path;
  if v_obj is null then
    raise exception '첨부 파일을 찾을 수 없습니다. 사진을 다시 올려주세요.' using errcode = '22023';
  end if;
  v_owner := coalesce(v_obj ->> 'owner_id', v_obj ->> 'owner');
  if v_owner is distinct from auth.uid()::text then
    raise exception '본인이 올린 사진만 보낼 수 있습니다.' using errcode = '42501';
  end if;
  v_mime := v_obj #>> '{metadata,mimetype}';
  if v_mime is null or v_mime not in ('image/jpeg', 'image/png', 'image/webp') then
    raise exception '사진은 JPG, PNG, WEBP만 보낼 수 있습니다.' using errcode = '22023';
  end if;
  begin
    v_size := (v_obj #>> '{metadata,size}')::bigint;
  exception when others then
    v_size := null;
  end;
  if v_size is null or v_size <= 0 or v_size > 5 * 1024 * 1024 then
    raise exception '사진은 5MB 이하만 보낼 수 있습니다.' using errcode = '22023';
  end if;
  if exists (select 1 from public.messages m where m.attachment_path = new.attachment_path) then
    raise exception '이미 보낸 사진입니다.' using errcode = '22023';
  end if;
  return new;
end $$;
-- 트리거 이름 순서: trg_guard_message_insert(경로·권한) 다음에 실행되도록 z 접두
drop trigger if exists trg_guard_message_zattachment on public.messages;
create trigger trg_guard_message_zattachment before insert on public.messages
  for each row execute function public.guard_message_attachment();

-- 메시지와 연결되지 않은 채 남은 사진(올리기 성공 후 메시지 저장 실패 등). 삭제는 Storage API 로(운영 절차 문서)
create or replace function public.chat_orphan_attachments(p_older_than interval default interval '1 hour')
returns table (name text, created_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  if to_regclass('storage.objects') is null then return; end if;
  return query execute
    'select o.name::text, o.created_at from storage.objects o
      where o.bucket_id = ''chat-attachments'' and o.created_at < now() - $1
        and not exists (select 1 from public.messages m where m.attachment_path = o.name)
      order by o.created_at limit 500' using p_older_than;
end $$;
revoke all on function public.chat_orphan_attachments(interval) from public, anon, authenticated;
grant execute on function public.chat_orphan_attachments(interval) to service_role;

-- ---------------------------------------------------------------------
-- 4. 알림함 / 푸시 동의 분리
-- ---------------------------------------------------------------------
alter table public.notification_preferences
  add column if not exists push_enabled boolean not null default false;

create or replace function public.set_push_enabled(p_on boolean)
returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception '로그인이 필요합니다.' using errcode = '42501'; end if;
  insert into public.notification_preferences (user_id, push_enabled, updated_at)
  values (auth.uid(), coalesce(p_on, false), now())
  on conflict (user_id) do update set push_enabled = coalesce(p_on, false), updated_at = now();
end $$;
revoke all on function public.set_push_enabled(boolean) from public, anon;
grant execute on function public.set_push_enabled(boolean) to authenticated;

-- 알림 1건(항상) + 푸시 대기열 1건(같은 키는 한 번만). 푸시 동의가 없으면 대기열은 skipped 로만 남김
create or replace function public.enqueue_notification(
  p_user uuid, p_kind text, p_title text, p_body text, p_link text, p_request uuid, p_key text, p_push boolean default true
)
returns boolean
language plpgsql security definer set search_path = '' as $$
declare
  v_nid uuid;
  v_limit integer := coalesce((select (value #>> '{}')::integer from public.app_settings where key = 'notification_max_per_user_per_hour'), 20);
  v_consent boolean := coalesce((select np.push_enabled from public.notification_preferences np where np.user_id = p_user), false);
begin
  if p_user is null or exists (select 1 from public.notification_outbox where idempotency_key = p_key) then
    return false;
  end if;
  insert into public.notifications (user_id, kind, title, body, link, request_id)
  values (p_user, p_kind, left(p_title, 80), left(coalesce(p_body, ''), 200), p_link, p_request)
  returning id into v_nid;
  insert into public.notification_outbox (notification_id, user_id, idempotency_key, push_title, push_body, link, status, last_error)
  values (v_nid, p_user, p_key, '3D해결사', '새 알림이 있습니다. 앱에서 확인해주세요.', p_link,
          case when not p_push or not v_consent then 'skipped'
               when (select count(*) from public.notification_outbox o
                      where o.user_id = p_user and o.created_at > now() - interval '1 hour' and o.status <> 'skipped') >= v_limit
               then 'skipped' else 'pending' end,
          case when not p_push then 'push not requested' when not v_consent then 'no push consent' end)
  on conflict (idempotency_key) do nothing;
  return true;
end $$;
revoke all on function public.enqueue_notification(uuid, text, text, text, text, uuid, text, boolean) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 5. 고객 문의 → 관리자 알림 (support_inquiries 가 있는 DB 에서만 트리거 생성)
-- ---------------------------------------------------------------------
create or replace function public.trg_notify_inquiry()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  a record;
begin
  for a in select p.id from public.profiles p where p.is_admin loop
    perform public.enqueue_notification(a.id, 'admin_inquiry', '새 문의 접수', '고객 문의가 접수되었습니다.',
      '/admin.html#inquiries', null, 'inquiry:' || new.id || ':' || a.id);
  end loop;
  return new;
end $$;
revoke all on function public.trg_notify_inquiry() from public, anon, authenticated;
do $$
begin
  if to_regclass('public.support_inquiries') is not null then
    execute 'drop trigger if exists trg_notify_inquiry on public.support_inquiries';
    execute 'create trigger trg_notify_inquiry after insert on public.support_inquiries
               for each row execute function public.trg_notify_inquiry()';
  end if;
end $$;

commit;
