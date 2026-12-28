-- =====================================================================
-- [읽기 전용] REV-005 격리 테스트 프로젝트(또는 운영) 사전 점검 — 데이터 변경 없음
-- 결과에는 id·건수·정의만 나오고 개인정보는 조회하지 않는다.
-- =====================================================================

-- A. 대상 DB 가 테스트 프로젝트인지 (테스트 프로젝트에만 만드는 표시 테이블. 운영에는 없어야 정상)
select to_regclass('public.zz_test_environment_marker') is not null as is_marked_test_project;

-- B. 마이그레이션 이력 (Supabase CLI 이력 테이블이 있으면)
--    운영: 관리자 핫픽스가 20261226052645 로 적용되어 있음 → 20261216000001 파일을 다시 적용하지 않는다.
select version, name from supabase_migrations.schema_migrations order by version;

-- C. 의뢰 상태 제약 (운영 기존: pending, payment_pending, matched, completed, cancelled / disputed 없음)
select pg_get_constraintdef(oid) from pg_constraint where conname = 'work_requests_status_check';
select status, count(*) from public.work_requests group by status order by 1;

-- D. 의뢰 종류 (운영: demolition, waste, restoration, electric, pipe, manpower)
select request_type, count(*) from public.work_requests group by request_type order by 1;

-- E. messages 정책 (운영 6개: 관리자 / 업체 본인 견적 / 의뢰 당사자 각 SELECT·INSERT)
select policyname, cmd, roles, qual, with_check from pg_policies where schemaname = 'public' and tablename = 'messages' order by policyname;

-- F. Realtime publication 에 messages 등록 여부
select exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages') as messages_in_realtime;

-- G. 결제·정산 테이블과 결제 환경 설정 (운영: 없음이 정상)
select to_regclass('public.payments') as payments, to_regclass('public.settlements') as settlements,
       to_regclass('public.app_settings') as app_settings;
-- app_settings 가 있을 때만:
-- select key, value from public.app_settings where key in ('payment_environment', 'payment_channel', 'payment_methods_enabled', 'refunds_live_enabled', 'payouts_enabled');

-- H. Storage: chat-attachments 버킷(비공개)과 storage.objects 정책
select id, public from storage.buckets where id in ('chat-attachments', 'work-photos', 'portfolio-photos');
select policyname, cmd, roles, qual, with_check from pg_policies where schemaname = 'storage' and tablename = 'objects' order by policyname;

-- I. 데이터 규모(운영 데이터 복사 금지 확인용: 테스트 프로젝트는 0 또는 가짜 데이터만)
select (select count(*) from public.profiles) profiles, (select count(*) from public.work_requests) requests,
       (select count(*) from public.offers) offers, (select count(*) from public.messages) messages;
