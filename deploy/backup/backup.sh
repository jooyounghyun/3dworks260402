#!/usr/bin/env bash
# =====================================================================
# 3D해결사 운영 DB + Storage 백업·검증 (대표 PC 에서 실행)
#  - DB: public·auth·storage 스키마 전체(구조+데이터)를 pg_dump 커스텀 형식 1개 파일로
#  - Storage: storage.objects 목록의 모든 파일을 내려받기
#  - 검증: 덤프 파일 목차 확인, 운영 건수와 덤프 건수 비교, 사진 파일 개수·크기 비교
#  - 비밀값(DB 비밀번호, service_role 키)은 화면에서 입력받고 파일에 저장하지 않는다
#  - 결과 요약(backup-summary.txt)에는 건수·크기만 있고 개인정보는 없다 → 이것만 Issue 에 게시
# 필요: pg_dump·pg_restore·psql 17 이상, curl  (Windows 는 Git Bash 에서 실행)
# 이 스크립트는 운영 DB 를 읽기만 한다.
# =====================================================================
set -euo pipefail
umask 077

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${BACKUP_DIR:-$PWD/3dworks-backup-$STAMP}"
mkdir -p "$OUT/storage"
SUMMARY="$OUT/backup-summary.txt"
say() { echo "$*" | tee -a "$SUMMARY"; }

for b in pg_dump pg_restore psql curl; do
  command -v "$b" >/dev/null || { echo "필요한 프로그램이 없습니다: $b"; exit 1; }
done
PGV=$(pg_dump --version | grep -oE '[0-9]+' | head -1)
[ "$PGV" -ge "${MIN_PG_DUMP:-17}" ] || { echo "pg_dump 17 이상이 필요합니다(현재 $PGV)."; exit 1; }

# 연결 정보: Supabase 대시보드 → Connect → Session pooler 의 연결 문자열([YOUR-PASSWORD] 를 비밀번호로 바꾼 것)
if [ -z "${SUPABASE_DB_URL:-}" ]; then
  read -r -s -p "DB 연결 문자열(Session pooler, 화면에 표시되지 않음): " SUPABASE_DB_URL; echo
fi
# Storage 다운로드용: 대시보드 → Project Settings → API Keys 의 service_role(secret) 키
PROJECT_URL="${SUPABASE_PROJECT_URL:-}"
if [ -z "$PROJECT_URL" ]; then read -r -p "프로젝트 주소(예: https://abcd.supabase.co): " PROJECT_URL; fi
PROJECT_URL="${PROJECT_URL%/}"
if [ -z "${SUPABASE_SERVICE_KEY:-}" ]; then
  read -r -s -p "service_role 키(화면에 표시되지 않음): " SUPABASE_SERVICE_KEY; echo
fi

say "3D해결사 백업 요약 $STAMP"
say "pg_dump 버전: $(pg_dump --version)"

# ---------- 1. 운영 건수 기록 (읽기 전용, 건수만) ----------
Q() { psql "$SUPABASE_DB_URL" -X -q -v ON_ERROR_STOP=1 -t -A "$@"; }
{ Q -c "select table_schema || '.' || table_name from information_schema.tables
          where table_type = 'BASE TABLE' and (table_schema = 'public'
             or (table_schema, table_name) in (('auth','users'), ('auth','identities'),
                                               ('storage','buckets'), ('storage','objects')))
          order by 1"; } > "$OUT/.tables"
: > "$OUT/.live_counts"
while read -r t; do
  [ -z "$t" ] && continue
  echo "$t|$(Q -c "select count(*) from $t")" >> "$OUT/.live_counts"
done < "$OUT/.tables"
say "운영 DB 건수(덤프 직전):"
sed 's/^/  /' "$OUT/.live_counts" | tee -a "$SUMMARY"

# ---------- 2. DB 덤프 ----------
DUMP="$OUT/db-$STAMP.dump"
pg_dump "$SUPABASE_DB_URL" -Fc --schema=public --schema=auth --schema=storage \
  --exclude-table='storage.buckets_vectors' --exclude-table='storage.vector_indexes' -f "$DUMP" \
  || { say "실패: pg_dump 오류 (위 메시지 확인) — 운영 적용 중단"; exit 1; }
say "DB 덤프: $(basename "$DUMP") ($(wc -c < "$DUMP" | tr -d ' ') bytes)"

# ---------- 3. 덤프 검증: 목차 + 건수 비교 ----------
pg_restore --list "$DUMP" > "$OUT/.toc" || { say "실패: 덤프 목차를 읽을 수 없음"; exit 1; }
fail=0
while IFS='|' read -r t c; do
  sch="${t%%.*}"; tbl="${t#*.}"
  if ! grep -qE "TABLE DATA $sch $tbl " "$OUT/.toc"; then say "  실패: 덤프에 $t 데이터 없음"; fail=1; continue; fi
  # 덤프 안 COPY 블록의 행 수
  n=$(pg_restore -f - --data-only --schema="$sch" --table="$tbl" "$DUMP" \
      | awk '/^COPY /{f=1;next} /^\\\.$/{f=0} f{n++} END{print n+0}')
  if [ "$n" = "$c" ]; then say "  일치 $t: $n건"; else say "  불일치 $t: 운영 $c, 덤프 $n"; fail=1; fi
done < "$OUT/.live_counts"

# ---------- 4. Storage 파일 내려받기 ----------
Q -F $'\t' \
  -c "select bucket_id, name, coalesce((metadata->>'size')::bigint, -1) from storage.objects order by bucket_id, name" \
  > "$OUT/.objects"
total=0; ok=0
while IFS=$'\t' read -r bucket name size; do
  [ -z "$bucket" ] && continue
  total=$((total + 1))
  dest="$OUT/storage/$bucket/$name"; mkdir -p "$(dirname "$dest")"
  enc=$(printf '%s' "$name" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/#/%23/g' -e 's/?/%3F/g')
  if curl -sf -H "Authorization: Bearer $SUPABASE_SERVICE_KEY" -H "apikey: $SUPABASE_SERVICE_KEY" \
       "$PROJECT_URL/storage/v1/object/$bucket/$enc" -o "$dest"; then
    got=$(wc -c < "$dest" | tr -d ' ')
    if [ "$size" = "-1" ] || [ "$got" = "$size" ]; then ok=$((ok + 1)); else say "  크기 불일치: $bucket/(파일 $total)"; fail=1; fi
  else
    say "  다운로드 실패: $bucket/(파일 $total)"; fail=1
  fi
done < "$OUT/.objects"
say "Storage 파일: $ok / $total 개 내려받음, 버킷별:"
cut -f1 "$OUT/.objects" | sort | uniq -c | sed 's/^/  /' | tee -a "$SUMMARY" >/dev/null
say "Storage 전체 크기: $(du -sk "$OUT/storage" | cut -f1) KB"

# ---------- 5. 체크섬·정리 ----------
( cd "$OUT" && find . -type f ! -name '.*' ! -name 'SHA256SUMS' -print0 | sort -z | xargs -0 shasum -a 256 2>/dev/null > SHA256SUMS \
  || find . -type f ! -name '.*' ! -name 'SHA256SUMS' -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
rm -f "$OUT/.tables" "$OUT/.toc" "$OUT/.objects"
mv "$OUT/.live_counts" "$OUT/live-counts.txt"
if [ "$fail" = 0 ]; then say "결과: 백업 검증 통과"; else say "결과: 백업 검증 실패 — 운영 적용 중단"; exit 2; fi
echo
echo "백업 폴더: $OUT"
echo "Issue 에는 backup-summary.txt 내용만 올리세요(개인정보 없음). 폴더 전체는 암호화해 오프라인 2곳에 보관."
