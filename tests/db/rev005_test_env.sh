#!/usr/bin/env bash
# deploy/rev005-test-env 를 로컬 임시 DB 에서 실행해 본다(운영·테스트 Supabase 에 접속하지 않음).
#  - 테스트 표시 테이블이 없으면 적용 스크립트가 아무것도 바꾸지 않고 중단하는지
#  - 표시가 있으면 마이그레이션 7개를 파일 단위로 적용하고 사후 점검까지 끝나는지
#  - 가짜 데이터 넣기 → 결제 차단(kill switch) → 결제 시작 거부
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PKG="$ROOT/deploy/rev005-test-env"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
WORK="$(mktemp -d)"; chmod 755 "$WORK"
RUN_AS=(); if [ "$(id -u)" = "0" ]; then chown postgres "$WORK"; RUN_AS=(runuser -u postgres --); fi
PORT="${PGPORT_TEST:-55434}"
cleanup() { "${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" stop -m fast >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
"${RUN_AS[@]}" "$PGBIN/initdb" -D "$WORK/data" -U postgres -A trust >/dev/null
"${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" -o "-p $PORT -k $WORK -c listen_addresses=''" -l "$WORK/log" start >/dev/null
export PGOPTIONS="-c client_min_messages=warning"
URL="postgresql://postgres@/postgres?host=$WORK&port=$PORT"
P=("${RUN_AS[@]}" psql "$URL" -v ON_ERROR_STOP=1 -q -X)
Q() { "${P[@]}" -t -A -c "$1"; }
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (기대 $3, 실제 $2)"; exit 1; fi; }
"${P[@]}" -o /dev/null -f "$HERE/00_baseline_supabase_stub.sql"
# Supabase CLI 이력 테이블(운영에 있는 핫픽스 이력 1건 재현)
Q "create schema supabase_migrations; create table supabase_migrations.schema_migrations(version text primary key, name text);
   insert into supabase_migrations.schema_migrations values ('20261226052645','protect_profile_admin_fields');" >/dev/null
# Supabase Storage 흉내(버킷·객체·폴더 함수) → 마이그레이션이 비공개 버킷과 정책을 실제로 만든다
Q "create schema storage;
   create table storage.buckets(id text primary key, name text, public boolean default false, file_size_limit bigint, allowed_mime_types text[]);
   create table storage.objects(id uuid primary key default gen_random_uuid(), bucket_id text, name text, owner_id text, metadata jsonb, created_at timestamptz default now());
   alter table storage.objects enable row level security;
   create function storage.foldername(name text) returns text[] language sql immutable as \$\$ select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'),1)-1] \$\$;
   grant usage on schema storage to authenticated, anon; grant select, insert on storage.objects to authenticated;" >/dev/null

"${P[@]}" -o /dev/null -f "$PKG/01_precheck_readonly.sql"
check "사전 점검 실행(읽기 전용) · 상태 제약은 기존 5개" "$(Q "select pg_get_constraintdef(oid) like '%cancelled%' and pg_get_constraintdef(oid) not like '%disputed%' from pg_constraint where conname='work_requests_status_check'")" "t"

set +e
out=$("${RUN_AS[@]}" env TEST_DB_URL="$URL" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" 2>&1); rc=$?
set -e
check "테스트 표시가 없는 DB(운영 가정)는 적용 거부(종료코드 2)" "$rc" "2"
check "거부 시 아무것도 바뀌지 않음(payments 없음)" "$(Q "select to_regclass('public.payments') is null")" "t"
set +e; "${P[@]}" -v customer=00000000-0000-0000-0000-000000000001 -v company=00000000-0000-0000-0000-000000000002 -v admin=00000000-0000-0000-0000-000000000003 -o /dev/null -f "$PKG/05_seed_test_data.sql" >/dev/null 2>&1; rc=$?; set -e
check "가짜 데이터 스크립트도 표시 없으면 거부" "$([ $rc -ne 0 ] && echo y)" "y"

Q "create table public.zz_test_environment_marker(note text); insert into public.zz_test_environment_marker values ('test project');" >/dev/null
"${RUN_AS[@]}" env TEST_DB_URL="$URL" PGOPTIONS="$PGOPTIONS" bash "$PKG/apply_test_env.sh" >/dev/null
check "파일 단위 적용 완료 · 상태 제약 6개(disputed 추가, 기존 유지)" "$(Q "select pg_get_constraintdef(oid) like '%payment_pending%' and pg_get_constraintdef(oid) like '%disputed%' from pg_constraint where conname='work_requests_status_check'")" "t"
check "마이그레이션 이력은 건드리지 않음(1건 그대로)" "$(Q "select string_agg(version, ',') from supabase_migrations.schema_migrations")" "20261226052645"
check "비공개 사진 버킷 + 참여자 정책 2개" "$(Q "select (select public::text from storage.buckets where id='chat-attachments')||'|'||(select count(*) from pg_policies where schemaname='storage' and tablename='objects' and policyname like 'chat_attach_%')")" "false|2"
check "messages Realtime 등록" "$(Q "select count(*) from pg_publication_tables where pubname='supabase_realtime' and tablename='messages'")" "1"
check "적용 직후 결제 환경은 disabled(기본값)" "$(Q "select public.payment_environment()||'|'||public.payments_open()")" "disabled|false"

# 가짜 회원 3명
Q "insert into auth.users(id) values ('00000000-0000-0000-0000-000000000001'),('00000000-0000-0000-0000-000000000002'),('00000000-0000-0000-0000-000000000003');
   insert into public.profiles(id, user_type) values ('00000000-0000-0000-0000-000000000001','user'),('00000000-0000-0000-0000-000000000002','user'),('00000000-0000-0000-0000-000000000003','user') on conflict (id) do nothing;" >/dev/null
"${P[@]}" -v customer=00000000-0000-0000-0000-000000000001 -v company=00000000-0000-0000-0000-000000000002 -v admin=00000000-0000-0000-0000-000000000003 -o /dev/null -f "$PKG/05_seed_test_data.sql"
check "가짜 의뢰 2건·견적 2건" "$(Q "select (select count(*) from public.work_requests where id::text like '7e570000%')||'|'||(select count(*) from public.offers where id::text like '7e570000%')")" "2|2"

Q "update public.app_settings set value='\"test\"' where key='payment_environment';
   update public.app_settings set value='{\"store_id\":\"store-fixture\",\"channel_key\":\"channel-key-fixture\",\"pg_provider\":\"INICIS_V2\"}' where key='payment_channel';" >/dev/null
check "테스트 채널 입력 후 결제 열림(test)" "$(Q "select public.payment_environment()||'|'||public.payments_open()")" "test|true"
"${P[@]}" -o /dev/null -f "$PKG/03_postcheck_readonly.sql"
check "사후 점검: 브라우저 역할이 실행 가능한 서버 전용 함수 0개" "$(Q "select count(*) from pg_proc p cross join (values ('anon'),('authenticated')) r(n) where p.pronamespace='public'::regnamespace and p.proname in ('confirm_payment_match','record_virtual_account_issued','mark_payment_failed','record_pg_cancellation','finish_refund_processing','expire_virtual_accounts','payments_to_reconcile','pg_identity_problem','payment_channel_setting','enqueue_notification','chat_orphan_attachments') and has_function_privilege(r.n, p.oid, 'EXECUTE')")" "0"

"${P[@]}" -o /dev/null -f "$PKG/04_kill_switch.sql"
check "긴급 차단 후 disabled" "$(Q "select public.payment_environment()||'|'||public.payments_open()")" "disabled|false"
set +e
err=$("${P[@]}" -c "set role authenticated; select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000001',false); select public.create_payment_intent('7e570000-0000-0000-0000-000000000001','CARD');" 2>&1); set -e
echo "  (차단 상태 결제 시작 응답: $(echo "$err" | grep -m1 ERROR))"
check "차단 상태에서 의뢰인의 결제 시작 거부(결제 차단 안내)" "$(echo "$err" | grep -c 'ERROR:.*결제' | sed 's/^[1-9][0-9]*$/y/')" "y"
echo "REV-005 테스트 환경 패키지 확인 통과"
