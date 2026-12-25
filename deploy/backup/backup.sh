#!/usr/bin/env bash
# =====================================================================
# 3D해결사 운영 DB + Storage 백업·검증 (대표 PC 에서 실행)
#  - DB: public·auth·storage 스키마 전체(구조+데이터)를 pg_dump 커스텀 형식 1개 파일로
#  - Storage: storage.objects 목록의 모든 파일을 내려받기
#  - 검증 (하나라도 어긋나면 실패):
#      1) 덤프 목차에 표마다 데이터가 있는지
#      2) 표마다 운영 DB 건수 = 덤프 건수
#      3) 표마다 운영 DB 데이터 전체의 SHA-256 = 덤프 데이터의 SHA-256 (내용까지 일치)
#      4) 사진마다 크기 = Storage 기록 크기, MD5 = Storage 기록 eTag(단일 업로드 파일)
#  - 비밀값(DB 비밀번호, service_role 키)은 화면에서 입력받고 파일에 저장하지 않는다
#  - 결과 요약(backup-summary.txt)에는 건수·크기·검증 결과만 있고 개인정보는 없다
# 필요: pg_dump·pg_restore·psql 17 이상, curl, sha256sum(또는 shasum), md5sum(또는 md5)
#       Windows: MSYS2 UCRT64 또는 Git Bash. Windows 프로그램의 CRLF 출력을 모두 처리한다.
# 이 스크립트는 운영 DB 를 읽기만 하고, 이미 있는 백업 폴더는 건드리지 않는다.
# =====================================================================
set -euo pipefail
umask 077
SCRIPT_VERSION="2026-12-25b (CRLF·CP949 인자 처리 + 내용 해시 + MD5 + 진단 오류 검출)"
MODE="${1:-backup}"   # backup | --diagnose
export LC_ALL=C          # 정렬·비교를 운영체제 언어 설정과 무관하게
export PGTZ=UTC          # pg_dump 와 psql 의 시간 표기를 같게 (내용 해시 비교용)
export PGDATESTYLE=ISO
export PGCLIENTENCODING=UTF8   # psql 출력(파이프)은 UTF-8 로 받는다
# ※ Windows 네이티브 psql 은 명령줄 인자를 ANSI 코드페이지(한국어 Windows: CP949)로 받는다.
#   그래서 psql 에 넘기는 SQL·연결 문자열은 반드시 ASCII 만 쓴다(한글 문구는 bash 쪽에서 붙임).
#   아래 PSQL() 이 ASCII 가 아닌 인자를 실행 전에 막는다.

STAMP="$(date +%Y%m%d-%H%M%S)"
echo "backup.sh 버전: $SCRIPT_VERSION"
if [ "$MODE" = "--diagnose" ]; then OUT="${BACKUP_DIR:-$PWD/3dworks-diagnose-$STAMP}"
else OUT="${BACKUP_DIR:-$PWD/3dworks-backup-$STAMP}"; fi
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
  echo "이미 있는 폴더입니다(기존 백업 보존을 위해 중단): $OUT"; exit 1
fi
mkdir -p "$OUT/storage"
SUMMARY="$OUT/backup-summary.txt"
TMP="$OUT/.work"; mkdir -p "$TMP"
say() { printf '%s\n' "$*" | tee -a "$SUMMARY"; }
nocr() { tr -d '\r'; }   # Windows 프로그램 출력의 CR 제거 (COPY 데이터 안의 CR 은 \r 로 이스케이프되어 있어 안전)

for b in pg_dump pg_restore psql curl awk sort; do
  command -v "$b" >/dev/null || { echo "필요한 프로그램이 없습니다: $b"; exit 1; }
done
if command -v sha256sum >/dev/null; then sha256() { sha256sum | cut -d' ' -f1; }
elif command -v shasum >/dev/null; then sha256() { shasum -a 256 | cut -d' ' -f1; }
else echo "sha256sum 또는 shasum 이 필요합니다."; exit 1; fi
if command -v md5sum >/dev/null; then md5file() { md5sum < "$1" | cut -d' ' -f1; }
elif command -v md5 >/dev/null; then md5file() { md5 -q "$1"; }
else echo "md5sum 또는 md5 가 필요합니다."; exit 1; fi
PGV=$(pg_dump --version | nocr | grep -oE '[0-9]+' | head -1)
[ "$PGV" -ge "${MIN_PG_DUMP:-17}" ] || { echo "pg_dump 17 이상이 필요합니다(현재 $PGV)."; exit 1; }

# 연결 정보: Supabase 대시보드 → Connect → Session pooler 의 연결 문자열([YOUR-PASSWORD] 를 비밀번호로 바꾼 것)
if [ -z "${SUPABASE_DB_URL:-}" ]; then
  read -r -s -p "DB 연결 문자열(Session pooler, 화면에 표시되지 않음): " SUPABASE_DB_URL; echo
fi
PROJECT_URL="${SUPABASE_PROJECT_URL:-}"
if [ -z "$PROJECT_URL" ]; then read -r -p "프로젝트 주소(예: https://abcd.supabase.co): " PROJECT_URL; fi
if [ -z "${SUPABASE_SERVICE_KEY:-}" ]; then
  read -r -s -p "service_role 키(화면에 표시되지 않음): " SUPABASE_SERVICE_KEY; echo
fi
# 붙여넣기에 섞인 CR·공백 제거
SUPABASE_DB_URL=$(printf '%s' "$SUPABASE_DB_URL" | nocr | tr -d ' ')
if ! printf '%s' "$SUPABASE_DB_URL" | LC_ALL=C grep -q '^[ -~]*$'; then
  echo "연결 문자열에 영문·숫자·기호가 아닌 문자가 있습니다. DB 비밀번호를 영문·숫자로 재설정하세요."; exit 1
fi
PROJECT_URL=$(printf '%s' "$PROJECT_URL" | nocr | tr -d ' '); PROJECT_URL="${PROJECT_URL%/}"
SUPABASE_SERVICE_KEY=$(printf '%s' "$SUPABASE_SERVICE_KEY" | nocr | tr -d ' ')

# Storage 경로 URL 인코딩 (한글·공백·특수문자를 바이트 단위 %XX 로, '/' 는 유지)
urlenc() {
  local LC_ALL=C s="$1" i c out=""
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in [A-Za-z0-9._~/-]) out+="$c" ;; *) out+=$(printf '%%%02X' "'$c") ;; esac
  done
  printf '%s' "$out"
}
# 표 이름: 소문자·숫자·밑줄만이면 따옴표 없이(Windows 명령줄 따옴표 처리 문제 회피), 아니면 따옴표
qident() { if [[ "$1" =~ ^[a-z_][a-z0-9_]*$ ]]; then printf '%s' "$1"; else printf '"%s"' "${1//\"/\"\"}"; fi; }

# psql 인자가 ASCII 인지 확인 (Windows 코드페이지 변환으로 SQL 이 깨지는 것 방지)
is_ascii() { ! printf '%s' "$1" | LC_ALL=C grep -q '[^ -~[:space:]]'; }
# psql 실행: 인자 ASCII 확인, 표준입력 차단, 출력 CR 제거. 오류면 0 이 아닌 값으로 끝남(pipefail)
PSQL() {
  local a
  for a in "$SUPABASE_DB_URL" "$@"; do
    is_ascii "$a" || { echo "내부 오류: psql 인자에 ASCII 가 아닌 문자가 있습니다(실행 안 함)" >&2; return 3; }
  done
  psql "$SUPABASE_DB_URL" -X -q -v ON_ERROR_STOP=1 "$@" < /dev/null | nocr
}
Q() { PSQL -t -A "$@"; }

say "3D해결사 백업 요약 $STAMP"
say "backup.sh 버전: $SCRIPT_VERSION"
say "pg_dump 버전: $(pg_dump --version | nocr)"
say "운영체제: $(uname -s 2>/dev/null || echo 알수없음)"
# 이 PC 의 psql 이 줄 끝에 CR 을 붙이는지(Windows 프로그램이면 '예'), 붙여도 아래에서 모두 제거함
raw=$(psql "$SUPABASE_DB_URL" -X -q -t -A -c "select 1" < /dev/null) || { say "실패: DB 접속 오류 — 중단"; exit 2; }
case "$raw" in *$'\r'*) cr=예 ;; *) cr=아니오 ;; esac
[ "$(printf '%s' "$raw" | nocr)" = "1" ] || { say "실패: DB 접속 확인 값 이상 — 중단"; exit 2; }
say "psql 출력 CR(줄끝 \\r) 감지: $cr (감지되면 모두 제거하고 비교)"

if [ "$MODE" = "--diagnose" ]; then
  # 읽기 전용 진단: 덤프·다운로드 없이 도구·인코딩·출력 형식 확인 (개인정보 없음)
  # SQL 은 ASCII 만, 한글 설명은 bash 에서 붙인다. 하나라도 오류면 "진단 결과: 실패" + 종료 코드 2
  dfail=0
  dstep() {  # $1=설명, 나머지=Q 인자. 오류면 실패 기록
    local label="$1" out; shift
    if out=$(Q "$@" 2>&1); then say "  $label: $out"; else say "  실패 $label: $(printf '%s' "$out" | head -1)"; dfail=1; fi
  }
  for b in psql pg_dump pg_restore curl sort wc awk; do say "  $b: $(command -v "$b")"; done
  [ "$(printf 'b\na\n' | sort | tr '\n' ' ')" = "a b " ] && say "  sort 동작: 정상" || { say "  실패 sort 동작 이상"; dfail=1; }
  dstep "서버 버전" -c "show server_version"
  dstep "서버 인코딩" -c "show server_encoding"
  dstep "클라이언트 인코딩" -c "show client_encoding"
  dstep "storage.objects 수/크기 기록/MD5 eTag" -c "select count(*) || ' / ' || count(metadata->>'size') || ' / ' || count(*) filter (where metadata->>'eTag' ~ '^\"?[0-9a-f]{32}\"?$') from storage.objects"
  dstep "storage.buckets 수" -c "select count(*) from storage.buckets"
  dstep "대상 표 수" -c "select count(*) from information_schema.tables where table_type = 'BASE TABLE' and (table_schema = 'public' or (table_schema, table_name) in (('auth','users'), ('auth','identities'), ('storage','buckets'), ('storage','objects')))"
  if n=$(PSQL -c "\\copy storage.buckets to stdout" | wc -l | tr -d ' ') && c=$(Q -c "select count(*) from storage.buckets"); then
    [ "$n" = "$c" ] && say "  \\copy 줄 수(storage.buckets): $n (count 와 일치)" || { say "  실패 \\copy 줄 수 $n ≠ count $c"; dfail=1; }
  else say "  실패 \\copy 실행 오류"; dfail=1; fi
  if [ "$dfail" = 0 ]; then say "진단 결과: 정상"; else say "진단 결과: 실패 (위 '실패' 항목 확인)"; fi
  say "이 요약 내용을 그대로 알려 주세요: $SUMMARY"
  [ "$dfail" = 0 ] && exit 0 || exit 2
fi

# ---------- 1. 대상 표 목록 ----------
Q -c "select table_schema || '.' || table_name from information_schema.tables
       where table_type = 'BASE TABLE' and (table_schema = 'public'
          or (table_schema, table_name) in (('auth','users'), ('auth','identities'),
                                            ('storage','buckets'), ('storage','objects')))
       order by 1" > "$TMP/tables" || { say "실패: 대상 표 목록 조회 오류 — 운영 적용 중단"; exit 2; }
[ -s "$TMP/tables" ] || { say "실패: 대상 표 목록이 비어 있음 — 운영 적용 중단"; exit 2; }

# ---------- 2. DB 덤프 ----------
DUMP="$OUT/db-$STAMP.dump"
pg_dump "$SUPABASE_DB_URL" -Fc --schema=public --schema=auth --schema=storage \
  --exclude-table='storage.buckets_vectors' --exclude-table='storage.vector_indexes' -f "$DUMP" \
  || { say "실패: pg_dump 오류 (위 메시지 확인) — 운영 적용 중단"; exit 1; }
say "DB 덤프: $(basename "$DUMP") ($(wc -c < "$DUMP" | tr -d ' ') bytes)"

# ---------- 3. 덤프 검증: 목차, 건수, 내용 해시 ----------
pg_restore --list "$DUMP" | nocr > "$TMP/toc" || { say "실패: 덤프 목차를 읽을 수 없음"; exit 1; }
fail=0
: > "$OUT/live-counts.txt"
say "표별 검증 (운영 DB ↔ 덤프):"
while read -r t; do
  [ -z "$t" ] && continue
  sch="${t%%.*}"; tbl="${t#*.}"
  # 운영 DB: COPY 형식 전체 데이터 → 정렬 → 해시 (덤프와 같은 형식이라 그대로 비교 가능)
  # row_security=off: 권한 때문에 일부 행만 보이면 조용히 줄지 않고 오류가 나게 함
  if ! PSQL -c "set row_security = off" \
       -c "\\copy $(qident "$sch").$(qident "$tbl") to stdout" | sort > "$TMP/live.rows"; then
    say "  실패 $t: 운영 DB 데이터 읽기 오류"; fail=1; continue
  fi
  live_n=$(wc -l < "$TMP/live.rows" | tr -d ' '); live_h=$(sha256 < "$TMP/live.rows")
  echo "$t|$live_n" >> "$OUT/live-counts.txt"
  if ! grep -qE "TABLE DATA $sch $tbl " "$TMP/toc"; then
    say "  실패 $t: 덤프에 데이터 항목 없음"; fail=1; continue
  fi
  # 덤프: 해당 표 COPY 블록만 꺼내 같은 방식으로 정렬·해시
  if ! pg_restore -f - --data-only --schema="$sch" --table="$tbl" "$DUMP" < /dev/null | nocr \
       | awk '/^COPY /{f=1;next} f && $0=="\\."{f=0;next} f' | sort > "$TMP/dump.rows"; then
    say "  실패 $t: 덤프에서 데이터를 꺼내지 못함"; fail=1; continue
  fi
  dump_n=$(wc -l < "$TMP/dump.rows" | tr -d ' '); dump_h=$(sha256 < "$TMP/dump.rows")
  if [ "$live_n" = "$dump_n" ] && [ "$live_h" = "$dump_h" ]; then
    say "  일치 $t: ${dump_n}건, 내용 해시 일치"
  elif [ "$live_n" != "$dump_n" ]; then
    say "  실패 $t: 건수 운영 $live_n / 덤프 $dump_n"; fail=1
  else
    say "  실패 $t: 건수는 ${dump_n}건으로 같으나 내용 해시 불일치"; fail=1
  fi
  if [ "$live_h" != "$dump_h" ]; then   # 진단: 어긋난 행 수만(내용은 남기지 않음)
    only_live=$(comm -23 "$TMP/live.rows" "$TMP/dump.rows" | wc -l | tr -d ' ')
    only_dump=$(comm -13 "$TMP/live.rows" "$TMP/dump.rows" | wc -l | tr -d ' ')
    say "    진단: 운영에만 있는 행 $only_live, 덤프에만 있는 행 $only_dump"
  fi
done < "$TMP/tables"
rm -f "$TMP/live.rows" "$TMP/dump.rows"

# ---------- 4. Storage 파일 내려받기 + 크기·MD5 검증 ----------
# 이름 대신 순번만 요약에 남긴다(파일 이름에 개인정보가 있을 수 있음)
Q -F $'\t' -c "select bucket_id, name, coalesce(metadata->>'size', ''),
                      coalesce(lower(replace(metadata->>'eTag', '\"', '')), '')
                 from storage.objects order by bucket_id, name" > "$TMP/objects" \
  || { say "실패: storage.objects 목록 조회 오류 — 운영 적용 중단"; exit 2; }
[ "$(wc -l < "$TMP/objects" | tr -d ' ')" = "$(Q -c "select count(*) from storage.objects")" ] \
  || { say "실패: storage.objects 목록 줄 수가 건수와 다름 — 운영 적용 중단"; exit 2; }
total=0; ok=0; md5_checked=0
while IFS=$'\t' read -r bucket name size etag; do
  [ -z "$bucket" ] && continue
  total=$((total + 1))
  dest="$OUT/storage/$bucket/$name"; mkdir -p "$(dirname "$dest")"
  enc=$(urlenc "$name")
  if ! curl -sf -H "Authorization: Bearer $SUPABASE_SERVICE_KEY" -H "apikey: $SUPABASE_SERVICE_KEY" \
         "$PROJECT_URL/storage/v1/object/$bucket/$enc" < /dev/null > "$dest"; then
    say "  실패 $bucket 파일 $total: 다운로드 오류"; fail=1; continue
  fi
  got=$(wc -c < "$dest" | tr -d ' ')
  if [ -z "$size" ]; then say "  실패 $bucket 파일 $total: Storage 에 크기 기록 없음"; fail=1; continue; fi
  if [[ ! "$size" =~ ^[0-9]+$ ]]; then say "  실패 $bucket 파일 $total: 크기 기록 형식 이상"; fail=1; continue; fi
  if [ "$got" != "$size" ]; then
    hint=""; head -c 1 "$dest" | grep -q '{' && hint=" (받은 내용이 오류 응답(JSON)으로 보임)"
    say "  실패 $bucket 파일 $total: 크기 기록 $size / 받은 파일 $got$hint"; fail=1; continue
  fi
  if [[ "$etag" =~ ^[0-9a-f]{32}$ ]]; then   # 단일 업로드 파일의 eTag 는 MD5
    if [ "$(md5file "$dest")" != "$etag" ]; then say "  실패 $bucket 파일 $total: MD5 불일치"; fail=1; continue; fi
    md5_checked=$((md5_checked + 1))
  fi
  ok=$((ok + 1))
done < "$TMP/objects"
say "Storage 파일: $ok / $total 개 검증 통과 (크기 일치 $ok, MD5 대조 $md5_checked)"
say "Storage 버킷별 파일 수:"
cut -f1 "$TMP/objects" | sort | uniq -c | sed 's/^ */  /' | tee -a "$SUMMARY"
say "Storage 받은 전체 크기: $(du -sk "$OUT/storage" | cut -f1) KB"

# ---------- 5. 결과 기록 → 체크섬 (요약 파일까지 체크섬에 포함되도록 마지막에) ----------
rm -rf "$TMP"
if [ "$fail" = 0 ]; then say "결과: 백업 검증 통과"; else say "결과: 백업 검증 실패 — 운영 적용 중단"; fi
( cd "$OUT" && find . -type f ! -name 'SHA256SUMS' -print0 | sort -z \
    | while IFS= read -r -d '' f; do printf '%s  %s\n' "$(sha256 < "$f")" "$f"; done > SHA256SUMS )
[ "$fail" = 0 ] || exit 2
echo
echo "백업 폴더: $OUT"
echo "Issue 에는 backup-summary.txt 내용만 올리세요(개인정보 없음). 폴더 전체는 암호화해 오프라인 2곳에 보관."
