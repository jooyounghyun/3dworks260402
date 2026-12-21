#!/usr/bin/env bash
# deploy/backup/backup.sh 를 로컬 임시 DB + 가짜 Storage 서버로 시험하고,
# 만든 덤프를 새 DB 에 복원해 건수가 같은지(복구 가능성) 확인한다. 운영에는 접속하지 않는다.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
WORK="$(mktemp -d)"; chmod 755 "$WORK"
RUN_AS=(); if [ "$(id -u)" = "0" ]; then chown postgres "$WORK"; RUN_AS=(runuser -u postgres --); fi
PORT=55434; SPORT=55480
cleanup() { kill "${SRV:-0}" 2>/dev/null || true; "${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" stop -m fast >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
"${RUN_AS[@]}" "$PGBIN/initdb" -D "$WORK/data" -U postgres -A trust >/dev/null
"${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" -o "-p $PORT -k $WORK -c listen_addresses=localhost" -l "$WORK/log" start >/dev/null
URL="postgresql://postgres@localhost:$PORT/postgres"
P() { psql "$URL" -X -q -v ON_ERROR_STOP=1 "$@"; }
export PGOPTIONS="-c client_min_messages=warning"
P -o /dev/null -f "$HERE/00_baseline_supabase_stub.sql"
P -o /dev/null <<'SQL'
create table auth.identities (id uuid primary key default gen_random_uuid(), user_id uuid references auth.users(id), provider text);
create schema storage;
create table storage.buckets (id text primary key, public boolean);
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text references storage.buckets(id), name text, metadata jsonb);
insert into auth.users values ('00000000-0000-0000-0000-00000000000a'), ('00000000-0000-0000-0000-000000000001');
insert into auth.identities (user_id, provider) values ('00000000-0000-0000-0000-00000000000a', 'kakao');
insert into public.profiles (id, phone, user_type, intro, is_admin) values
  ('00000000-0000-0000-0000-00000000000a', '010', 'user', E'줄바꿈\n포함 소개', true),
  ('00000000-0000-0000-0000-000000000001', '011', 'company', 'tab	포함', false);
insert into storage.buckets values ('work-photos', true), ('portfolio-photos', true);
insert into storage.objects (bucket_id, name, metadata) values
  ('work-photos', 'u1/사진 1.jpg', '{"size": 11}'), ('portfolio-photos', 'c1/a.png', '{"size": 5}');
SQL
# 가짜 Storage: 인증 헤더가 맞을 때만 파일 제공
mkdir -p "$WORK/files/work-photos/u1" "$WORK/files/portfolio-photos/c1"
printf 'hello world' > "$WORK/files/work-photos/u1/사진 1.jpg"; printf '12345' > "$WORK/files/portfolio-photos/c1/a.png"
cat > "$WORK/srv.py" <<'PY'
import http.server, sys, os, urllib.parse
root, port = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get('Authorization') != 'Bearer test-service-key': self.send_response(401); self.end_headers(); return
        pre = '/storage/v1/object/'
        p = urllib.parse.unquote(self.path)
        f = os.path.join(root, p[len(pre):]) if p.startswith(pre) else ''
        if not f or not os.path.isfile(f): self.send_response(404); self.end_headers(); return
        b = open(f, 'rb').read(); self.send_response(200); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
PY
python3 -I "$WORK/srv.py" "$WORK/files" "$SPORT" & SRV=$!
sleep 1
OUTDIR="$WORK/out"
SUPABASE_DB_URL="$URL" SUPABASE_PROJECT_URL="http://127.0.0.1:$SPORT" SUPABASE_SERVICE_KEY="test-service-key" \
  BACKUP_DIR="$OUTDIR" MIN_PG_DUMP=16 bash "$ROOT/deploy/backup/backup.sh" > "$WORK/run.log" 2>&1 || { cat "$WORK/run.log"; exit 1; }
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (기대 $3, 실제 $2)"; cat "$WORK/run.log"; exit 1; fi; }
check "백업 스크립트 검증 통과" "$(grep -c '결과: 백업 검증 통과' "$OUTDIR/backup-summary.txt")" "1"
check "Storage 파일 2/2" "$(grep -c 'Storage 파일: 2 / 2' "$OUTDIR/backup-summary.txt")" "1"
check "요약에 개인정보(전화·소개) 없음" "$(grep -cE '010|줄바꿈|사진 1' "$OUTDIR/backup-summary.txt" || true)" "0"
check "비밀값이 백업 폴더에 저장되지 않음" "$(grep -rl 'test-service-key' "$OUTDIR" | wc -l)" "0"
check "사진 파일 내용 일치" "$(cat "$OUTDIR/storage/work-photos/u1/사진 1.jpg")" "hello world"
# 복구 가능성: 새 DB 에 역할만 만들고 덤프 복원 → 건수 비교
P -c "create database restore_test" >/dev/null
RURL="postgresql://postgres@localhost:$PORT/restore_test"
pg_restore -d "$RURL" --no-owner "$OUTDIR"/db-*.dump 2> "$WORK/restore.err" || true
while IFS='|' read -r t c; do
  check "복원 후 $t 건수" "$(psql "$RURL" -X -t -A -c "select count(*) from $t")" "$c"
done < "$OUTDIR/live-counts.txt"
check "복원 후 줄바꿈 포함 데이터 보존" "$(psql "$RURL" -X -t -A -c "select intro from public.profiles where is_admin")" "$(printf '줄바꿈\n포함 소개')"
# 잘못된 키면 실패로 끝나야 함(검증 실패 시 운영 적용 중단)
set +e
SUPABASE_DB_URL="$URL" SUPABASE_PROJECT_URL="http://127.0.0.1:$SPORT" SUPABASE_SERVICE_KEY="wrong" \
  BACKUP_DIR="$WORK/out2" MIN_PG_DUMP=16 bash "$ROOT/deploy/backup/backup.sh" > "$WORK/run2.log" 2>&1; rc=$?
set -e
check "잘못된 키 → 검증 실패(종료 코드 2)" "$rc" "2"
echo "백업 스크립트 검증 통과"
