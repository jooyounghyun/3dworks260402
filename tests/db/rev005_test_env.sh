#!/usr/bin/env bash
# deploy/rev005-test-env 전체 흐름을 로컬 임시 PostgreSQL 에서 실행해 본다(운영·테스트 Supabase 에 접속하지 않음).
#  "운영 흉내" DB(가짜 개인정보 포함) → backup.sh 와 같은 방식의 덤프 →
#  "새 테스트 프로젝트 흉내" DB 에 구조만 생성 → 마이그레이션 → 채널 입력 → 가짜 데이터 → 긴급 차단 → 테스트 사이트 폴더
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PKG="$ROOT/deploy/rev005-test-env"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
export PATH="$PGBIN:$PATH"
WORK="$(mktemp -d)"; chmod 755 "$WORK"
RUN_AS=(); if [ "$(id -u)" = "0" ]; then chown postgres "$WORK"; RUN_AS=(runuser -u postgres -- env "PATH=$PATH"); fi
PORT="${PGPORT_TEST:-55434}"
cleanup() { "${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" stop -m fast >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
"${RUN_AS[@]}" "$PGBIN/initdb" -D "$WORK/data" -U postgres -A trust >/dev/null
"${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" -o "-p $PORT -k $WORK -c listen_addresses=''" -l "$WORK/log" start >/dev/null
export PGOPTIONS="-c client_min_messages=warning"
PROD="postgresql://postgres@/postgres?host=$WORK&port=$PORT"
TEST="postgresql://postgres@/testproj?host=$WORK&port=$PORT"
QP() { "${RUN_AS[@]}" psql "$PROD" -v ON_ERROR_STOP=1 -q -X -t -A -c "$1"; }
QT() { "${RUN_AS[@]}" psql "$TEST" -v ON_ERROR_STOP=1 -q -X -t -A -c "$1"; }
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (기대 $3, 실제 $2)"; exit 1; fi; }
STORAGE_STUB="create schema if not exists storage;
  create table storage.buckets(id text primary key, name text, public boolean default false, file_size_limit bigint, allowed_mime_types text[]);
  create table storage.objects(id uuid primary key default gen_random_uuid(), bucket_id text, name text, owner_id text, metadata jsonb, created_at timestamptz default now());
  alter table storage.objects enable row level security;
  create function storage.foldername(name text) returns text[] language sql immutable as \$\$ select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'),1)-1] \$\$;
  grant usage on schema storage to authenticated, anon; grant select, insert on storage.objects to authenticated;"

# ---------- 운영 흉내: 핫픽스 전 구조 + 가짜 개인정보 + 사진 버킷·정책 ----------
"${RUN_AS[@]}" psql "$PROD" -v ON_ERROR_STOP=1 -q -X -o /dev/null -f "$HERE/00_baseline_supabase_stub.sql" 2>/dev/null
QP "alter table auth.users add column if not exists email text; $STORAGE_STUB
    insert into storage.buckets(id, name, public) values ('work-photos','work-photos',false),('portfolio-photos','portfolio-photos',true);
    create policy work_photos_read on storage.objects for select to authenticated using (bucket_id = 'work-photos');
    insert into storage.objects(bucket_id, name, owner_id) values ('work-photos','secret/사진.jpg','x');
    insert into auth.users(id, email) values ('11111111-1111-1111-1111-111111111111','p01099998888@3dsolver.app');
    insert into public.profiles(id, phone, user_type) values ('11111111-1111-1111-1111-111111111111','010-9999-8888','user');
    insert into public.work_requests(user_id, request_type, payload) values ('11111111-1111-1111-1111-111111111111','demolition','{\"fields\":{\"addr\":\"운영주소-비공개\"}}');" >/dev/null
check "운영 흉내: 상태 제약은 기존 5개" "$(QP "select pg_get_constraintdef(oid) like '%cancelled%' and pg_get_constraintdef(oid) not like '%disputed%' from pg_constraint where conname='work_requests_status_check'")" "t"
"${RUN_AS[@]}" psql "$PROD" -v ON_ERROR_STOP=1 -q -X -o /dev/null -f "$PKG/01_precheck_readonly.sql" 2>/dev/null \
  || { QP "create schema supabase_migrations; create table supabase_migrations.schema_migrations(version text, name text)" >/dev/null; \
       "${RUN_AS[@]}" psql "$PROD" -v ON_ERROR_STOP=1 -q -X -o /dev/null -f "$PKG/01_precheck_readonly.sql"; }
echo "PASS 사전 점검 SQL 실행(읽기 전용)"
DUMP="$WORK/db-test.dump"
"${RUN_AS[@]}" pg_dump "$PROD" -Fc --schema=public --schema=auth --schema=storage -f "$DUMP"

# ---------- 새 테스트 프로젝트 흉내: Supabase 가 기본 제공하는 auth/storage 만 ----------
QP "create database testproj" >/dev/null
QT "create extension if not exists pgcrypto; create schema auth; grant usage on schema auth to anon, authenticated, service_role;
    grant usage on schema public to anon, authenticated, service_role;
    create table auth.users(id uuid primary key, email text);
    create function auth.uid() returns uuid language sql stable as \$\$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid \$\$;
    alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
    alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
    create publication supabase_realtime; $STORAGE_STUB" >/dev/null 2>&1

set +e
out=$("${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/make_base_schema.sh" "$DUMP" 2>&1); rc=$?
set -e
check "테스트 표시 없는 DB: 기본 구조 생성 거부(2)" "$rc" "2"
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" >/dev/null 2>&1; rc=$?; set -e
check "테스트 표시 없는 DB: 마이그레이션 거부(2)" "$rc" "2"
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$PROD" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" --seed >/dev/null 2>&1; rc=$?; set -e
check "운영 흉내 DB: 가짜 데이터도 거부(2)" "$rc" "2"
check "거부 후 운영 흉내 DB 변화 없음(payments 없음)" "$(QP "select to_regclass('public.payments') is null")" "t"

# 다른 프로젝트의 표시(내용 불일치)면 거부
QT "create table public.zz_test_environment_marker(note text); insert into public.zz_test_environment_marker values ('test project:abcdefghijklmnopqrst');
    grant select on public.zz_test_environment_marker to anon;" >/dev/null
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" bash "$PKG/apply_test_env.sh" >/dev/null 2>&1; rc=$?; set -e
check "표시 내용이 다른 프로젝트면 거부(2)" "$rc" "2"
QT "update public.zz_test_environment_marker set note = 'test project:local';" >/dev/null
# 승인 ref 와 연결 문자열 프로젝트가 다르면 거부
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF=abcdefghijklmnopqrst TEST_DB_URL="$TEST" bash "$PKG/apply_test_env.sh" >/dev/null 2>&1; rc=$?; set -e
check "승인 ref 와 연결 문자열의 프로젝트가 다르면 거부(2)" "$rc" "2"
PRODREF0="$(grep -oE 'https://[a-z0-9]+\.supabase\.co' "$ROOT/config.js" | head -1 | sed -E 's#https://([a-z0-9]+)\..*#\1#')"
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF="$PRODREF0" TEST_DB_URL="postgresql://postgres.$PRODREF0:x@aws-0.pooler.supabase.com:5432/postgres" bash "$PKG/apply_test_env.sh" >/dev/null 2>&1; rc=$?; set -e
check "운영 ref 는 접속 전에 거부(2)" "$rc" "2"
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF=abcdefghijklmnopqrst TEST_DB_URL="postgresql://postgres.zyxwvutsrqponmlkjihg:x@aws-0.pooler.supabase.com:5432/postgres" bash "$PKG/apply_test_env.sh" >/dev/null 2>&1; rc=$?; set -e
check "pooler 사용자명의 ref 가 승인 ref 와 다르면 접속 전에 거부(2)" "$rc" "2"
"${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/make_base_schema.sh" "$DUMP" > "$WORK/base.out" 2>&1 || { cat "$WORK/base.out"; exit 1; }
grep -q "기본 구조 생성 완료" "$WORK/base.out" && echo "PASS 백업 파일에서 구조만 생성"
check "운영 데이터 미복사: 회원·의뢰·사진 0건" "$(QT "select (select count(*) from public.profiles)||'|'||(select count(*) from public.work_requests)||'|'||(select count(*) from storage.objects)")" "0|0|0"
check "버킷 설정·사진 정책은 옮김" "$(QT "select string_agg(id||':'||public, ',' order by id) from storage.buckets")|$(QT "select count(*) from pg_policies where schemaname='storage' and policyname='work_photos_read'")" "portfolio-photos:true,work-photos:false|1"
check "핫픽스 전 구조 그대로(authenticated 가 is_admin 수정 가능)" "$(QT "select has_column_privilege('authenticated','public.profiles','is_admin','UPDATE')")" "t"
set +e; "${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" bash "$PKG/make_base_schema.sh" "$DUMP" >/dev/null 2>&1; rc=$?; set -e
check "기본 구조 두 번 만들기 거부(3)" "$rc" "3"
check "표시 테이블: 도구가 브라우저 역할 권한 회수·RLS 켬" "$(QT "select has_table_privilege('anon','public.zz_test_environment_marker','SELECT')||'|'||relrowsecurity from pg_class where oid='public.zz_test_environment_marker'::regclass")" "false|true"

"${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" > "$WORK/apply.out" 2>&1 || { tail -20 "$WORK/apply.out"; exit 1; }
check "마이그레이션 7개 적용 후 핫픽스 반영(is_admin 수정 불가)" "$(QT "select has_column_privilege('authenticated','public.profiles','is_admin','UPDATE')")" "f"
check "상태 제약 6개(disputed 추가, 기존 유지)" "$(QT "select pg_get_constraintdef(oid) like '%payment_pending%' and pg_get_constraintdef(oid) like '%disputed%' from pg_constraint where conname='work_requests_status_check'")" "t"
check "비공개 채팅 사진 버킷 + 참여자 정책 2개" "$(QT "select (select public::text from storage.buckets where id='chat-attachments')||'|'||(select count(*) from pg_policies where schemaname='storage' and policyname like 'chat_attach_%')")" "false|2"
check "messages Realtime 등록" "$(QT "select count(*) from pg_publication_tables where pubname='supabase_realtime' and tablename='messages'")" "1"
check "적용 직후 결제 환경 disabled" "$(QT "select public.payment_environment()||'|'||public.payments_open()")" "disabled|false"
check "사후 점검: 브라우저 역할이 실행 가능한 서버 전용 함수 0개" "$(QT "select count(*) from pg_proc p cross join (values ('anon'),('authenticated')) r(n) where p.pronamespace='public'::regnamespace and p.proname in ('confirm_payment_match','record_virtual_account_issued','mark_payment_failed','record_pg_cancellation','finish_refund_processing','expire_virtual_accounts','payments_to_reconcile','pg_identity_problem','payment_channel_setting','enqueue_notification','chat_orphan_attachments') and has_function_privilege(r.n, p.oid, 'EXECUTE')")" "0"

S='store-00000000-0000-0000-0000-000000000abc'; K='channel-key-00000000-0000-0000-0000-000000000def'
set +e; printf 'wrong\n%s\n' "$K" | "${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" bash "$PKG/apply_test_env.sh" --channel >/dev/null 2>&1; rc=$?; set -e
check "채널 입력: 형식 틀리면 거부" "$rc" "1"
printf '%s\r\n%s\r\n' "$S" "$K" | "${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" --channel >/dev/null
check "채널 입력 후 test 환경으로 결제 열림(Windows 줄끝 처리)" "$(QT "select public.payment_environment()||'|'||public.payments_open()||'|'||(public.payment_public_config()->>'store_id')")" "test|true|$S"

set +e; out=$("${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" --seed 2>&1); rc=$?; set -e
check "가짜 계정 없으면 가짜 데이터 거부(안내)" "$(echo "$out" | grep -c '가짜 계정 3개' | sed 's/^[1-9]$/y/')" "y"
QT "insert into auth.users(id, email) values (gen_random_uuid(),'p01000000001@3dsolver.app'),(gen_random_uuid(),'p01000000002@3dsolver.app'),(gen_random_uuid(),'p01000000003@3dsolver.app');" >/dev/null
"${RUN_AS[@]}" env TEST_PROJECT_REF=local TEST_DB_URL="$TEST" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" --seed >/dev/null
check "가짜 의뢰 2건·견적 2건·관리자 1명·업체 1명" "$(QT "select (select count(*) from public.work_requests)||'|'||(select count(*) from public.offers)||'|'||(select count(*) from public.profiles where is_admin)||'|'||(select count(*) from public.profiles where user_type='company')")" "2|2|1|1"
check "테스트 결제 허용 계정: 가짜 의뢰인·관리자 2명만(업체 제외)" "$(QT "select count(*)||'|'||bool_or(u.email='p01000000002@3dsolver.app') from public.payment_test_accounts a join auth.users u on u.id=a.user_id")" "2|false"
cid=$(QT "select id from auth.users where email='p01000000001@3dsolver.app'")
QT "update public.work_requests set status='payment_pending' where id='7e570000-0000-0000-0000-000000000002'; update public.offers set status='accepted' where id='7e570000-0000-0000-0000-0000000000a2';" >/dev/null 2>&1 || true

"${RUN_AS[@]}" psql "$TEST" -v ON_ERROR_STOP=1 -q -X -o /dev/null -f "$PKG/03_postcheck_readonly.sql"
"${RUN_AS[@]}" psql "$TEST" -v ON_ERROR_STOP=1 -q -X -o /dev/null -f "$PKG/04_kill_switch.sql"
check "긴급 차단 후 disabled" "$(QT "select public.payment_environment()||'|'||public.payments_open()")" "disabled|false"
set +e
err=$("${RUN_AS[@]}" psql "$TEST" -X -c "set role authenticated; select set_config('request.jwt.claim.sub','$cid',false); select public.create_payment_intent('7e570000-0000-0000-0000-000000000002','CARD');" 2>&1); set -e
echo "  (차단 상태 결제 시작 응답: $(echo "$err" | grep -m1 ERROR))"
check "차단 상태에서 의뢰인의 결제 시작 거부" "$(echo "$err" | grep -c 'ERROR:.*결제' | sed 's/^[1-9][0-9]*$/y/')" "y"

# ---------- 테스트 사이트 폴더 ----------
SITEDIR="$WORK/sitework"; mkdir -p "$SITEDIR"; cd "$SITEDIR"
PRODURL="$(grep -oE 'https://[a-z0-9]+\.supabase\.co' "$ROOT/config.js" | head -1)"
TREF=abcdtestabcdtestabcd
mkjwt() { printf 'eyJhbGciOiJIUzI1NiJ9.%s.sig' "$(printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '=')"; }
site() { set +e; env OFFLINE_KEY_CHECK=skip "$@" bash "$PKG/make_test_site.sh" >/dev/null 2>&1; local rc=$?; set -e; echo $rc; }
check "테스트 사이트: 운영 주소 거부(2)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL="$PRODURL" TEST_SUPABASE_KEY=sb_publishable_x)" "2"
check "테스트 사이트: 승인 ref 와 다른 프로젝트 주소 거부(2)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://otherprojectrefxxxxx.supabase.co TEST_SUPABASE_KEY=sb_publishable_x)" "2"
check "테스트 사이트: secret 키 거부(1)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co TEST_SUPABASE_KEY=sb_secret_x)" "1"
check "테스트 사이트: service_role JWT 거부(1)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co TEST_SUPABASE_KEY=$(mkjwt "{\"ref\":\"$TREF\",\"role\":\"service_role\"}"))" "1"
check "테스트 사이트: 다른 프로젝트의 anon JWT 거부(2)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co TEST_SUPABASE_KEY=$(mkjwt '{"ref":"otherprojectrefxxxxx","role":"anon"}'))" "2"
check "테스트 사이트: 출력 폴더 이름 제한(1)" "$(site OUT_NAME=../escape TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co TEST_SUPABASE_KEY=sb_publishable_x)" "1"
mkdir -p 3dworks-test-site && echo keep > 3dworks-test-site/important.txt
check "테스트 사이트: 도구가 만들지 않은 기존 폴더는 지우지 않고 거부(1)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co TEST_SUPABASE_KEY=sb_publishable_x)|$(cat 3dworks-test-site/important.txt)" "1|keep"
rm -rf 3dworks-test-site
check "테스트 사이트: 정상 생성" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co/ TEST_SUPABASE_KEY=$(mkjwt "{\"ref\":\"$TREF\",\"role\":\"anon\"}"))" "0"
SITE="$SITEDIR/3dworks-test-site"
check "테스트 사이트: 테스트 주소만, 운영 주소 없음, 푸시 제거, 테스트 띠·검색 차단" \
  "$(grep -c "$TREF.supabase.co" "$SITE/config.js")|$(grep -rl "$PRODURL" "$SITE" | wc -l)|$(grep -l 'cdn.onesignal.com' "$SITE"/*.html | wc -l)|$(grep -c '테스트 사이트 · 실제 결제' "$SITE/index.html")|$(grep -q 'noindex' "$SITE/index.html" && echo y)" "1|0|0|1|y"
check "테스트 사이트: 다시 만들기(도구 표시가 있는 폴더만 교체)" "$(site TEST_PROJECT_REF=$TREF TEST_SUPABASE_URL=https://$TREF.supabase.co TEST_SUPABASE_KEY=sb_publishable_x)" "0"
check "테스트 사이트: 서버 함수·테스트·문서 미포함" "$(ls "$SITE" | grep -cE '^(supabase|tests|docs|deploy)$' || true)" "0"
cd "$ROOT"
set +e; TEST_PROJECT_REF="$PRODREF0" bash "$PKG/deploy_test_functions.sh" >/dev/null 2>&1; rc=$?; set -e
check "함수 배포: 운영 ref 면 중단(2, 배포 명령 실행 전)" "$rc" "2"
set +e; TEST_PROJECT_REF=bad bash "$PKG/deploy_test_functions.sh" >/dev/null 2>&1; rc=$?; set -e
check "함수 배포: ref 형식 틀리면 중단(1)" "$rc" "1"
set +e; TEST_PROJECT_REF=abcdefghijklmnopqrst TEST_DB_URL="$TEST" bash "$PKG/deploy_test_functions.sh" >/dev/null 2>&1; rc=$?; set -e
check "함수 배포: DB 연결 문자열 프로젝트가 승인 ref 와 다르면 중단(2)" "$rc" "2"
echo "REV-005 테스트 환경 패키지 확인 통과"
