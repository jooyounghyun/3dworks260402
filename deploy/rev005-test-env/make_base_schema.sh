#!/usr/bin/env bash
# 테스트 프로젝트에 "운영과 같은 기본 구조(빈 표)"를 만든다. 대표 PC 에서 실행.
#
#   bash make_base_schema.sh <기존 백업 파일 db-….dump>
#   (실행하면 테스트 프로젝트 DB 연결 문자열을 묻는다. 화면에 보이지 않고 파일에 저장하지 않음)
#
# - 운영 DB 에는 접속하지 않는다. 이미 PC 에 있는 백업 파일(12월 백업, 핫픽스 적용 전 구조)에서 "구조"만 꺼낸다.
# - 회원·의뢰·메시지 같은 데이터는 꺼내지 않는다(public 스키마는 --schema-only, 꺼낸 SQL 에 COPY/INSERT 가 있으면 중단).
# - Storage 는 버킷 설정(이름·공개 여부·크기 제한)과 storage.objects 접근 정책만 옮긴다. 사진 파일은 옮기지 않는다.
# - 대상 DB 에 테스트 표시 테이블(zz_test_environment_marker)이 없으면 아무것도 하지 않고 중단 → 운영 오적용 방지.
# - 전체를 한 트랜잭션으로 적용: 중간에 오류가 나면 아무것도 바뀌지 않는다.
set -euo pipefail
DUMP="${1:-}"
[ -n "$DUMP" ] && [ -f "$DUMP" ] || { echo "사용법: bash make_base_schema.sh <백업 폴더의 db-….dump 파일>"; exit 1; }
for b in pg_restore psql grep sed; do command -v "$b" >/dev/null || { echo "$b 가 없습니다(백업 때 설치한 PostgreSQL 도구 필요)."; exit 1; }; done
if [ -z "${TEST_DB_URL:-}" ]; then
  printf '테스트 프로젝트 DB 연결 문자열(Session pooler, 비밀번호 포함)을 붙여넣으세요: '
  IFS= read -rs TEST_DB_URL; echo
fi
TEST_DB_URL="$(printf '%s' "$TEST_DB_URL" | tr -d '\r')"
PSQL=(psql "$TEST_DB_URL" -v ON_ERROR_STOP=1 -X -q)

marked=$("${PSQL[@]}" -t -A -c "select to_regclass('public.zz_test_environment_marker') is not null" | tr -d '\r')
if [ "$marked" != "t" ]; then
  echo "중단: 테스트 표시(zz_test_environment_marker)가 없습니다. 운영 DB 일 수 있어 아무것도 하지 않았습니다." >&2
  exit 2
fi
already=$("${PSQL[@]}" -t -A -c "select to_regclass('public.work_requests') is not null" | tr -d '\r')
if [ "$already" = "t" ]; then
  echo "이미 기본 구조가 있습니다(work_requests 존재). 다시 만들 필요 없음 — 중단." >&2
  exit 3
fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# 1) public 구조만 (데이터 없음, 소유자 정보 제외)
pg_restore --schema-only --schema=public --no-owner -f "$TMP/public.sql" "$DUMP"
# Supabase 새 프로젝트에 이미 있는 public 스키마 자체 생성·설명 문장은 뺀다
sed -i.bak -E '/^CREATE SCHEMA public;/d; /^COMMENT ON SCHEMA public IS/d' "$TMP/public.sql"
# 2) Storage: 버킷 설정 행 + storage.objects 정책만 골라서
pg_restore --list "$DUMP" | tr -d '\r' > "$TMP/toc"
grep -E ' TABLE DATA storage buckets ' "$TMP/toc" > "$TMP/buckets.list" || true
grep -E ' POLICY storage objects ' "$TMP/toc" > "$TMP/policies.list" || true
: > "$TMP/buckets.sql"; : > "$TMP/policies.sql"
[ -s "$TMP/buckets.list" ] && pg_restore --data-only --no-owner -L "$TMP/buckets.list" -f "$TMP/buckets.sql" "$DUMP"
[ -s "$TMP/policies.list" ] && pg_restore --no-owner -L "$TMP/policies.list" -f "$TMP/policies.sql" "$DUMP"

# 3) 데이터가 섞이지 않았는지 확인 (버킷 설정 파일 제외)
if grep -qE '^(COPY|INSERT INTO) ' "$TMP/public.sql" "$TMP/policies.sql"; then
  echo "중단: 꺼낸 구조 파일에 데이터 문장이 있습니다. 적용하지 않았습니다." >&2; exit 4
fi
if [ -s "$TMP/buckets.sql" ] && grep -qE '^COPY ' "$TMP/buckets.sql" && ! grep -qE '^COPY storage\.buckets ' "$TMP/buckets.sql"; then
  echo "중단: 버킷 설정 외의 데이터가 섞였습니다." >&2; exit 4
fi
echo "꺼낸 구조: 표 $(grep -c '^CREATE TABLE ' "$TMP/public.sql") 개, 함수 $(grep -c '^CREATE FUNCTION ' "$TMP/public.sql") 개, Storage 정책 $(grep -c '^CREATE POLICY ' "$TMP/policies.sql") 개"

# 4) 한 트랜잭션으로 적용
cat "$TMP/public.sql" "$TMP/buckets.sql" "$TMP/policies.sql" > "$TMP/all.sql"
"${PSQL[@]}" -1 -f "$TMP/all.sql" >/dev/null
echo "확인:"
"${PSQL[@]}" -c "select (select count(*) from information_schema.tables where table_schema='public' and table_type='BASE TABLE') as 표,
  (select count(*) from public.profiles) as 회원, (select count(*) from public.work_requests) as 의뢰,
  (select string_agg(id || case when public then '(공개)' else '(비공개)' end, ', ' order by id) from storage.buckets) as 버킷"
echo "결과: 기본 구조 생성 완료 (회원·의뢰 0건이어야 정상)"
