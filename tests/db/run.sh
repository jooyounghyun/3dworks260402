#!/usr/bin/env bash
# 로컬 임시 PostgreSQL 클러스터를 만들어 마이그레이션과 테스트를 실행한다.
# 운영 Supabase DB 에는 접속하지 않는다.
set -euo pipefail
shopt -s nullglob
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
WORK="$(mktemp -d)"
chmod 755 "$WORK"
RUN_AS=()
if [ "$(id -u)" = "0" ]; then chown postgres "$WORK"; RUN_AS=(runuser -u postgres --); fi
PORT="${PGPORT_TEST:-55432}"
cleanup() { "${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" stop -m fast >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
"${RUN_AS[@]}" "$PGBIN/initdb" -D "$WORK/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" -o "-p $PORT -k $WORK -c listen_addresses=''" -l "$WORK/log" start >/dev/null
PSQL=("${RUN_AS[@]}" psql -h "$WORK" -p "$PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -q -X ${PSQL_OUT:--o /dev/null})
export WORK PORT PGBIN
pretty() { sed -u -E 's/^psql:[^ ]+ (NOTICE|ERROR):  /\1 /'; }
"${PSQL[@]}" -f "$HERE/00_baseline_supabase_stub.sql"
echo "== 수정 전 상태 확인 (취약점 재현) =="
"${PSQL[@]}" -f "$HERE/05_before_fix_vulnerable.sql" 2>&1 | pretty
MIGS=( "$ROOT"/supabase/migrations/${MIGRATION_GLOB:-*}.sql )
for m in "${MIGS[@]}"; do
  echo "== 마이그레이션 적용: $(basename "$m")"; PGOPTIONS="-c client_min_messages=warning" "${PSQL[@]}" -f "$m"
done
echo "== 같은 마이그레이션 재적용(멱등성) =="
for m in "${MIGS[@]}"; do PGOPTIONS="-c client_min_messages=warning" "${PSQL[@]}" -f "$m"; done
for t in "$HERE"/${TEST_GLOB:-[1-2]*}.sql; do
  echo "== 테스트: $(basename "$t")"; "${PSQL[@]}" -f "$t" 2>&1 | pretty
done
if [ -z "${TEST_GLOB:-}" ] && [ -x "$HERE/30_concurrency.sh" ]; then
  echo "== 테스트: 30_concurrency.sh"; PSQL_CMD="${PSQL[*]}" "$HERE/30_concurrency.sh"
fi
echo "모든 DB 테스트 통과"
