-- =====================================================================
-- [읽기 전용] REV-005 적용 후 점검 (격리 테스트 프로젝트)
-- =====================================================================
-- 1. 결제 환경: 테스트 프로젝트는 'test', 운영은 'disabled' 여야 함
select public.payment_environment() as env, public.payments_open() as open;
select key, value from public.app_settings where key in ('payment_environment', 'payment_channel', 'payment_methods_enabled', 'refunds_live_enabled', 'payouts_enabled');

-- 2. 브라우저(anon/authenticated)가 서버 전용 함수를 실행할 수 없는지 (모두 false 여야 함)
select p.proname, r.rolname, has_function_privilege(r.rolname, p.oid, 'EXECUTE') as can_execute
  from pg_proc p cross join (select rolname from pg_roles where rolname in ('anon', 'authenticated')) r
 where p.pronamespace = 'public'::regnamespace
   and p.proname in ('confirm_payment_match', 'record_virtual_account_issued', 'mark_payment_failed', 'record_pg_cancellation',
                     'finish_refund_processing', 'claim_refund_for_processing', 'expire_virtual_accounts', 'payments_to_reconcile',
                     'pg_identity_problem', 'payment_channel_setting', 'enqueue_notification', 'chat_orphan_attachments')
 order by 1, 2;

-- 3. 의뢰 상태 제약: 기존 5개 + disputed
select pg_get_constraintdef(oid) from pg_constraint where conname = 'work_requests_status_check';

-- 4. messages 정책: 참여자 정책 2개만 (기존 정책은 모두 교체)
select policyname, cmd from pg_policies where schemaname = 'public' and tablename = 'messages' order by 1;

-- 5. Realtime 등록
select exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'messages') as messages_in_realtime;

-- 6. Storage 정책 (chat-attachments: 대화 참여자만 읽기·올리기)
select policyname, cmd, qual, with_check from pg_policies
 where schemaname = 'storage' and tablename = 'objects' and (qual like '%chat-attachments%' or with_check like '%chat-attachments%');

-- 7. 테스트 결제가 지표에서 빠지는지 (관리자 계정으로 SQL Editor 가 아닌 화면에서 확인 / 여기서는 건수만)
select is_test, environment, status, count(*) from public.payments group by 1, 2, 3 order by 1, 2, 3;
