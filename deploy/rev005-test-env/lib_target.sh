# 테스트 대상 확인 공통 함수 (다른 스크립트가 source 해서 사용)
#
# 모든 도구는 "승인된 테스트 프로젝트" 하나만 다룬다.
#   TEST_PROJECT_REF : 승인된 테스트 프로젝트 ref(20자) 또는 로컬 격리 환경이면 local
#   TEST_DB_URL      : 그 프로젝트 DB 연결 문자열(입력만, 저장하지 않음)
# 확인 순서 (하나라도 어긋나면 아무것도 하지 않고 종료)
#   1) TEST_PROJECT_REF 형식, 운영 ref(config.js 주소)와 다름
#   2) 연결 문자열이 가리키는 프로젝트 = TEST_PROJECT_REF
#        hosted: 사용자 postgres.<ref>(pooler) 또는 호스트 db.<ref>.supabase.co
#        local : 호스트 127.0.0.1 / localhost
#   3) DB 안의 테스트 표시(zz_test_environment_marker)가 정확히 1행이고 내용이 'test project:<ref>'
#   4) 표시 테이블은 브라우저 역할(anon/authenticated)이 읽거나 바꿀 수 없음(필요하면 이 함수가 권한을 회수)
_TARGET_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

target_fail() { echo "중단: $1 — 아무것도 바꾸지 않았습니다." >&2; exit "${2:-2}"; }

prod_ref() { grep -oE 'https://[a-z0-9]+\.supabase\.co' "$_TARGET_ROOT/config.js" | head -1 | sed -E 's#https://([a-z0-9]+)\..*#\1#'; }

require_test_ref() {
  if [ -z "${TEST_PROJECT_REF:-}" ]; then
    printf '승인된 테스트 프로젝트 ref(20자, 로컬이면 local): '; IFS= read -r TEST_PROJECT_REF
  fi
  TEST_PROJECT_REF="$(printf '%s' "$TEST_PROJECT_REF" | tr -d '\r ')"
  [[ "$TEST_PROJECT_REF" =~ ^([a-z0-9]{20}|local)$ ]] || target_fail "테스트 프로젝트 ref 형식이 아닙니다" 1
  [ "$TEST_PROJECT_REF" != "$(prod_ref)" ] || target_fail "운영 프로젝트 ref 입니다"
  export TEST_PROJECT_REF
}

# 연결 문자열 → 프로젝트 ref (모르면 빈 값)
url_ref() {
  local u="$1" rest userinfo hostport host user
  rest="${u#*://}"
  if [[ "$rest" == *@* ]]; then userinfo="${rest%%@*}"; hostport="${rest#*@}"; else userinfo=""; hostport="$rest"; fi
  user="${userinfo%%:*}"
  host="${hostport%%[/:?]*}"
  # 쿼리 문자열의 host= (유닉스 소켓) 는 로컬 시험용
  if [ -z "$host" ] && [[ "$u" =~ [?\&]host=([^\&]+) ]]; then host="${BASH_REMATCH[1]}"; fi
  if [[ "$user" =~ ^postgres\.([a-z0-9]{20})$ ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ "$host" =~ ^db\.([a-z0-9]{20})\.supabase\.co$ ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ "$host" =~ ^(127\.0\.0\.1|localhost|/.*)$ ]]; then echo "local"; return; fi
  echo ""
}

require_db_url() {
  if [ -z "${TEST_DB_URL:-}" ]; then
    printf '테스트 프로젝트 DB 연결 문자열(Session pooler, 비밀번호 포함)을 붙여넣으세요: '
    IFS= read -rs TEST_DB_URL; echo
  fi
  TEST_DB_URL="$(printf '%s' "$TEST_DB_URL" | tr -d '\r')"   # Windows 붙여넣기 줄끝 제거
  local r; r="$(url_ref "$TEST_DB_URL")"
  [ -n "$r" ] || target_fail "연결 문자열에서 프로젝트를 확인할 수 없습니다(Session pooler 주소를 쓰세요)"
  [ "$r" = "$TEST_PROJECT_REF" ] || target_fail "연결 문자열의 프로젝트($r)가 승인된 테스트 프로젝트($TEST_PROJECT_REF)와 다릅니다"
  export TEST_DB_URL
}

verify_marker() {
  local psql=(psql "$TEST_DB_URL" -v ON_ERROR_STOP=1 -X -q -t -A)
  local exists; exists=$("${psql[@]}" -c "select to_regclass('public.zz_test_environment_marker') is not null" | tr -d '\r') \
    || target_fail "DB 에 접속할 수 없습니다"
  [ "$exists" = "t" ] || target_fail "테스트 표시(zz_test_environment_marker)가 없습니다. 운영 DB 일 수 있습니다"
  local note; note=$("${psql[@]}" -c "select case when count(*) = 1 then max(note) end from public.zz_test_environment_marker" | tr -d '\r')
  [ "$note" = "test project:$TEST_PROJECT_REF" ] \
    || target_fail "테스트 표시 내용이 'test project:$TEST_PROJECT_REF' 가 아닙니다(다른 프로젝트의 표시일 수 있음)"
  # 표시 테이블은 서버만: RLS 켜고 브라우저 역할 권한 회수 (이미 그렇다면 변화 없음)
  "${psql[@]}" -c "alter table public.zz_test_environment_marker enable row level security;
                   revoke all on public.zz_test_environment_marker from anon, authenticated;" >/dev/null 2>&1 || true
  local leak; leak=$("${psql[@]}" -c "select coalesce(bool_or(has_table_privilege(r, 'public.zz_test_environment_marker', 'SELECT,INSERT,UPDATE,DELETE')), false)
                                        from unnest(array['anon','authenticated']) r where exists (select 1 from pg_roles where rolname = r)" | tr -d '\r')
  [ "$leak" = "f" ] || target_fail "테스트 표시 테이블에 브라우저 역할 권한이 남아 있습니다"
}

# 한 번에: ref → 연결 문자열 → 표시
verify_target() { require_test_ref; require_db_url; verify_marker; echo "대상 확인: 테스트 프로젝트 $TEST_PROJECT_REF"; }
