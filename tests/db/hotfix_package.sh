#!/usr/bin/env bash
# deploy/hotfix-admin-privilege 의 SQL 을 로컬 임시 DB 에서 순서대로 실행해 본다
# (사전 점검 → 적용 → 사후 확인 → 회귀 테스트 → 비상 되돌리기 → 재적용). 운영 DB 에는 접속하지 않는다.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PKG="$ROOT/deploy/hotfix-admin-privilege"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
WORK="$(mktemp -d)"; chmod 755 "$WORK"
RUN_AS=(); if [ "$(id -u)" = "0" ]; then chown postgres "$WORK"; RUN_AS=(runuser -u postgres --); fi
PORT="${PGPORT_TEST:-55433}"
cleanup() { "${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" stop -m fast >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
"${RUN_AS[@]}" "$PGBIN/initdb" -D "$WORK/data" -U postgres -A trust >/dev/null
"${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" -o "-p $PORT -k $WORK -c listen_addresses=''" -l "$WORK/log" start >/dev/null
P=("${RUN_AS[@]}" psql -h "$WORK" -p "$PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -q -X)
Q() { "${P[@]}" -t -A -c "$1"; }
export PGOPTIONS="-c client_min_messages=warning"
"${P[@]}" -o /dev/null -f "$HERE/00_baseline_supabase_stub.sql"
"${P[@]}" -o /dev/null -f "$HERE/01_test_helpers.sql"
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (기대 $3, 실제 $2)"; exit 1; fi; }

"${P[@]}" -o /dev/null -f "$PKG/01_precheck_readonly.sql"
check "사전 점검 SQL 실행, 적용 전 is_admin 수정 가능(취약)" "$(Q "select has_column_privilege('authenticated','public.profiles','is_admin','UPDATE')")" "t"
before=$(Q "select count(*) from public.profiles where is_admin")
"${P[@]}" -o /dev/null -f "$PKG/02_apply_migration.sql"
"${P[@]}" -o /dev/null -f "$PKG/03_postcheck_readonly.sql"
check "사후 확인: authenticated is_admin UPDATE 불가" "$(Q "select has_column_privilege('authenticated','public.profiles','is_admin','UPDATE')")" "f"
check "사후 확인: authenticated phone UPDATE 가능" "$(Q "select has_column_privilege('authenticated','public.profiles','phone','UPDATE')")" "t"
check "사후 확인: 관리자 수 변화 없음" "$(Q "select count(*) from public.profiles where is_admin")" "$before"
out=$(PGOPTIONS="-c client_min_messages=notice" "${P[@]}" -o /dev/null -f "$HERE/10_profiles_admin_protection.sql" 2>&1) || { echo "$out" | grep -E "ERROR|FAIL"; exit 1; }
echo "PASS 핫픽스만 적용한 상태의 권한·회귀 테스트 $(echo "$out" | grep -c PASS)개"
"${P[@]}" -o /dev/null -f "$PKG/04_rollback_emergency.sql"
check "비상 되돌리기: 적용 전 상태로 복귀(취약 상태 재현)" "$(Q "select has_column_privilege('authenticated','public.profiles','is_admin','UPDATE')")" "t"
check "비상 되돌리기: 감사 로그 보존" "$(Q "select count(*) > 0 from public.admin_audit_log")" "t"
"${P[@]}" -o /dev/null -f "$PKG/02_apply_migration.sql"
check "되돌린 뒤 재적용 가능" "$(Q "select has_column_privilege('authenticated','public.profiles','is_admin','UPDATE')")" "f"
check "재적용 후 보호 트리거 1개" "$(Q "select count(*) from pg_trigger where tgname='trg_guard_profile_protected_columns'")" "1"
echo "핫픽스 패키지 검증 통과"
