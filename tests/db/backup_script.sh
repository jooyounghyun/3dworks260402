#!/usr/bin/env bash
# deploy/backup/backup.sh 를 로컬 임시 DB + 가짜 Storage 서버로 시험하고,
# 만든 덤프를 새 DB 에 복원해 건수가 같은지(복구 가능성) 확인한다. 운영에는 접속하지 않는다.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin | sort -V | tail -1)}"
WORK="$(mktemp -d)"; chmod 755 "$WORK"
RUN_AS=(); if [ "$(id -u)" = "0" ]; then chown postgres "$WORK"; RUN_AS=(runuser -u postgres --); fi
PORT=55434; SPORT=55480
cleanup() { [ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null || true; "${RUN_AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/data" stop -m fast >/dev/null 2>&1 || true; rm -rf "$WORK"; }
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
  ('work-photos', 'u1/사진 1.jpg', '{"size": 11, "eTag": "\"5eb63bbbe01eeed093cb22bb8f5acdc3\""}'),
  ('portfolio-photos', 'c1/a.png', '{"size": 5, "eTag": "\"827ccb0eea8a706c4c34a16891f84e7b\""}');
create table public.timeline (id serial primary key, at timestamptz default now(), amount numeric(12,2), memo jsonb);
insert into public.timeline (amount, memo) values (1234.5, '{"k": "v"}'), (null, null);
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
        if any(ord(ch) > 127 or ch == ' ' for ch in self.path): self.send_response(400); self.end_headers(); return  # 인코딩 안 된 경로 거부
        p = urllib.parse.unquote(self.path)
        f = os.path.join(root, p[len(pre):]) if p.startswith(pre) else ''
        if not f or not os.path.isfile(f): self.send_response(404); self.end_headers(); return
        b = open(f, 'rb').read()
        if os.path.exists(os.path.join(root, '.tamper')) and f.endswith('a.png'): b = b'12346'   # 크기는 같고 내용만 다름
        self.send_response(200); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
PY
python3 -I "$WORK/srv.py" "$WORK/files" "$SPORT" & SRV=$!
sleep 1
run_backup() {  # $1=출력 폴더, $2=PATH 앞에 붙일 폴더(없으면 빈 문자열), 나머지=추가 환경변수
  local out="$1" pre="$2" arg="" a; shift 2
  for a in "$@"; do [[ "$a" == BACKUP_MODE_ARG=* ]] && arg="${a#*=}"; done
  env "$@" PATH="${pre:+$pre:}$PATH" SUPABASE_DB_URL="$URL" SUPABASE_PROJECT_URL="http://127.0.0.1:$SPORT" \
    SUPABASE_SERVICE_KEY="test-service-key" BACKUP_DIR="$out" MIN_PG_DUMP=16 \
    bash "$ROOT/deploy/backup/backup.sh" $arg > "$out.log" 2>&1
}
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1 (기대 $3, 실제 $2)"; cat "$WORK"/*.log 2>/dev/null | tail -40; exit 1; fi; }

# Windows 흉내: psql·pg_restore 출력의 모든 줄 끝에 CR 을 붙이는 대체 프로그램
mkdir -p "$WORK/crlf"
for b in psql pg_restore; do
  real=$(command -v $b)
  printf '#!/usr/bin/env bash\n"%s" "$@" | sed "s/\\$/\\r/"\nexit ${PIPESTATUS[0]}\n' "$real" > "$WORK/crlf/$b"
  chmod +x "$WORK/crlf/$b"
done
# Windows 흉내 2: 네이티브 psql·pg_dump·pg_restore 가 명령줄 인자를 CP949(한국어 ANSI 코드페이지)로 받는 상황
mkdir -p "$WORK/cp949"
for b in psql pg_dump pg_restore; do
  real=$(command -v $b)
  cat > "$WORK/cp949/$b" <<PY
#!/usr/bin/env python3
import os, sys
real = "$real"
args = [a.encode('cp949', errors='replace') for a in sys.argv[1:]]
os.execv(real, [real.encode()] + args)
PY
  chmod +x "$WORK/cp949/$b"
done
check "CR 대체 프로그램 동작 확인" "$(PATH="$WORK/crlf:$PATH" psql "$URL" -X -t -A -c 'select 1' | od -c | head -1 | grep -c '\\r')" "1"

# 이전 버전(9a59aee) 진단을 CP949 환경에서 돌리면 대표 PC 와 같은 0xb0 오류가 나는지 (재현)
git -C "$ROOT" show 9a59aee:deploy/backup/backup.sh > "$WORK/old-backup.sh"
env PATH="$WORK/cp949:$PATH" SUPABASE_DB_URL="$URL" SUPABASE_PROJECT_URL="http://127.0.0.1:$SPORT" SUPABASE_SERVICE_KEY="test-service-key" \
  BACKUP_DIR="$WORK/old-diag" MIN_PG_DUMP=16 bash "$WORK/old-backup.sh" --diagnose > "$WORK/old-diag.log" 2>&1; old_rc=$?
check "[재현] 이전 버전: CP949 인자로 0xb0 오류" "$(grep -c 'invalid byte sequence for encoding "UTF8": 0xb0' "$WORK/old-diag.log")" "1"
check "[재현] 이전 버전: 오류에도 진단이 정상 종료(문제)" "$old_rc" "0"

# 진단 모드: 덤프·다운로드 없이 읽기 전용 점검
for mode in linux windows-crlf windows-cp949; do
  pre=""; [ "$mode" = windows-crlf ] && pre="$WORK/crlf"; [ "$mode" = windows-cp949 ] && pre="$WORK/cp949"
  run_backup "$WORK/diag-$mode" "$pre" "BACKUP_MODE_ARG=--diagnose" || { cat "$WORK/diag-$mode.log"; exit 1; }
done
check "[진단] CR 감지 (linux=아니오, crlf=예, cp949=아니오)" \
  "$(for m in linux windows-crlf windows-cp949; do grep -h 'CR(줄끝' "$WORK/diag-$m/backup-summary.txt" | grep -o '감지: [^ ]*'; done | tr '\n' ' ')" "감지: 아니오 감지: 예 감지: 아니오 "
check "[진단] 세 환경 모두 '진단 결과: 정상', 실패 항목 0" "$(cat "$WORK"/diag-*/backup-summary.txt | grep -c '진단 결과: 정상')|$(cat "$WORK"/diag-*/backup-summary.txt | grep -c '실패' || true)" "3|0"
check "[진단] 덤프·사진 파일을 만들지 않음" "$(find "$WORK"/diag-* -name '*.dump' -o -path '*storage/*' -type f | wc -l | tr -d ' ')" "0"
check "[진단] storage.objects 기록 확인(CP949)" "$(grep -c 'storage.objects 수/크기 기록/MD5 eTag: 2 / 2 / 2' "$WORK/diag-windows-cp949/backup-summary.txt")" "1"
# SQL 오류가 나면 진단이 실패로 끝나야 함: storage 스키마가 없는 DB 로 진단
psql "$URL" -X -q -c "create database nostorage" >/dev/null
set +e
env SUPABASE_DB_URL="postgresql://postgres@localhost:$PORT/nostorage" SUPABASE_PROJECT_URL="http://127.0.0.1:$SPORT" SUPABASE_SERVICE_KEY="k" \
  BACKUP_DIR="$WORK/diag-err" MIN_PG_DUMP=16 bash "$ROOT/deploy/backup/backup.sh" --diagnose > "$WORK/diag-err.log" 2>&1; rc=$?
set -e
check "[진단] SQL 오류 시 '진단 결과: 실패' + 종료 코드 2" "$rc|$(grep -c '진단 결과: 실패' "$WORK/diag-err/backup-summary.txt")" "2|1"

for mode in linux windows-crlf windows-cp949; do
  OUTDIR="$WORK/out-$mode"; pre=""; [ "$mode" = windows-crlf ] && pre="$WORK/crlf"; [ "$mode" = windows-cp949 ] && pre="$WORK/cp949"
  run_backup "$OUTDIR" "$pre" || { cat "$OUTDIR.log"; exit 1; }
  S="$OUTDIR/backup-summary.txt"
  check "[$mode] 백업 검증 통과" "$(grep -c '결과: 백업 검증 통과' "$S")" "1"
  check "[$mode] 표마다 건수·내용 해시 일치 (실패 0)" "$(grep -c '실패' "$S" || true)" "0"
  check "[$mode] 표 검증 줄 수 = 대상 표 수" "$(grep -c '내용 해시 일치' "$S")" "$(wc -l < "$OUTDIR/live-counts.txt" | tr -d ' ')"
  check "[$mode] 건수 기록에 CR 없음" "$(grep -c $'\r' "$OUTDIR/live-counts.txt" || true)" "0"
  check "[$mode] Storage 2/2 (크기·MD5)" "$(grep -c 'Storage 파일: 2 / 2 개 검증 통과 (크기 일치 2, MD5 대조 2)' "$S")" "1"
  check "[$mode] 요약에 개인정보(전화·소개·파일명) 없음" "$(grep -cE '줄바꿈|tab|사진 1|u1/|kakao' "$S" || true)" "0"
  check "[$mode] 비밀값이 백업 폴더에 저장되지 않음" "$(grep -rl 'test-service-key' "$OUTDIR" | wc -l | tr -d ' ')" "0"
  check "[$mode] 체크섬 파일 검증" "$(cd "$OUTDIR" && sha256sum -c SHA256SUMS >/dev/null 2>&1 && echo ok)" "ok"
done
OUTDIR="$WORK/out-linux"
check "사진 파일 내용 일치" "$(cat "$OUTDIR/storage/work-photos/u1/사진 1.jpg")" "hello world"
# ---------- 복구 가능성: 덤프를 새 DB 에 복원해 표마다 건수·내용 비교 ----------
for mode in linux windows-crlf windows-cp949; do
  db="restore_${mode//-/_}"
  psql "$URL" -X -q -c "create database $db" >/dev/null
  RURL="postgresql://postgres@localhost:$PORT/$db"
  pg_restore -d "$RURL" --no-owner "$WORK/out-$mode"/db-*.dump 2> "$WORK/restore-$mode.err" || true
  while IFS='|' read -r t c; do
    check "[$mode] 복원 후 $t 건수" "$(psql "$RURL" -X -t -A -c "select count(*) from $t")" "$c"
    check "[$mode] 복원 후 $t 내용 = 원본" \
      "$(psql "$RURL" -X -q -c "\\copy $t to stdout" | sort | sha256sum)" "$(psql "$URL" -X -q -c "\\copy $t to stdout" | sort | sha256sum)"
  done < "$WORK/out-$mode/live-counts.txt"
done
check "복원 후 줄바꿈 포함 데이터 보존" "$(psql "postgresql://postgres@localhost:$PORT/restore_linux" -X -t -A -c "select intro from public.profiles where is_admin")" "$(printf '줄바꿈\n포함 소개')"

# ---------- 실패를 제대로 잡는지 (검증 조건 완화 여부 확인) ----------
set +e
env PATH="$PATH" SUPABASE_DB_URL="$URL" SUPABASE_PROJECT_URL="http://127.0.0.1:$SPORT" SUPABASE_SERVICE_KEY="wrong" \
  BACKUP_DIR="$WORK/neg-key2" MIN_PG_DUMP=16 bash "$ROOT/deploy/backup/backup.sh" > "$WORK/neg-key2.log" 2>&1; rc=$?
check "잘못된 키 → 실패(종료 코드 2)" "$rc" "2"
touch "$WORK/files/.tamper"; run_backup "$WORK/neg-tamper" ""; rc=$?; rm -f "$WORK/files/.tamper"
check "크기는 같고 내용이 다른 사진 → MD5 불일치로 실패" "$rc|$(grep -c 'MD5 불일치' "$WORK/neg-tamper/backup-summary.txt")" "2|1"
# 덤프에서 데이터 한 줄이 빠지거나 바뀌는 경우 (pg_restore 출력 변조로 재현)
mkdir -p "$WORK/drop" "$WORK/alter"
real=$(command -v pg_restore)
printf '#!/usr/bin/env bash\nif [[ "$*" == *"--table=profiles"* ]]; then "%s" "$@" | awk '"'"'/^COPY /{print;getline;next}{print}'"'"'; else "%s" "$@"; fi\n' "$real" "$real" > "$WORK/drop/pg_restore"
printf '#!/usr/bin/env bash\nif [[ "$*" == *"--table=timeline"* ]]; then "%s" "$@" | sed "s/1234.50/1234.51/"; else "%s" "$@"; fi\n' "$real" "$real" > "$WORK/alter/pg_restore"
chmod +x "$WORK/drop/pg_restore" "$WORK/alter/pg_restore"
run_backup "$WORK/neg-drop" "$WORK/drop"; rc=$?
check "덤프에서 행 하나 누락 → 건수 불일치로 실패" "$rc|$(grep -c '실패 public.profiles: 건수' "$WORK/neg-drop/backup-summary.txt")" "2|1"
run_backup "$WORK/neg-alter" "$WORK/alter"; rc=$?
check "건수는 같고 값 하나만 다름 → 내용 해시 불일치로 실패" "$rc|$(grep -c '실패 public.timeline: 건수는' "$WORK/neg-alter/backup-summary.txt")" "2|1"
check "불일치 시 어긋난 행 수만 진단 출력(내용 없음)" "$(grep -c '진단: 운영에만 있는 행 1, 덤프에만 있는 행 1' "$WORK/neg-alter/backup-summary.txt")|$(grep -c '1234' "$WORK/neg-alter/backup-summary.txt" || true)" "1|0"
# 기존 백업 폴더 보존
before=$(cd "$WORK/out-linux" && sha256sum -c SHA256SUMS >/dev/null 2>&1 && ls -R | sha256sum)
run_backup "$WORK/out-linux" ""; rc=$?
after=$(cd "$WORK/out-linux" && sha256sum -c SHA256SUMS >/dev/null 2>&1 && ls -R | sha256sum)
check "기존 백업 폴더 지정 시 중단하고 내용 보존" "$rc|$([ "$before" = "$after" ] && echo same)" "1|same"
set -e
echo "백업 스크립트 검증 통과"
