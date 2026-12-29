#!/usr/bin/env bash
# 로컬 격리 통합 테스트 — 새 호스팅 프로젝트 없이, 내 PC 의 Docker 안에서만 실행
#   bash tests/local-supabase/run.sh          (저장소 폴더에서. 끝나면 로컬 스택을 멈춤)
#   KEEP=1 bash tests/local-supabase/run.sh   (스택을 켜 둔 채로 끝냄 → 브라우저로 직접 확인할 때)
# 필요: Docker(실행 중), Node.js 20+, 인터넷(처음 한 번 이미지·CLI 내려받기)
# 쓰는 것: Supabase CLI 로컬 스택(DB·Auth·Storage·Realtime·Edge Functions) + 모의 PortOne 서버(이 폴더)
# 쓰지 않는 것: 운영/호스팅 프로젝트, 운영 백업·회원정보·키, 실제 PortOne/PG(실결제 불가), 외부 공개 주소
# 키: Supabase CLI 로컬 기본 키 + 실행할 때마다 새로 만드는 가짜 PortOne 값(저장소에 저장하지 않음)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../.." && pwd)"
SB_VERSION=3.8.0
if [ -n "${SUPABASE_BIN:-}" ]; then SB=("$SUPABASE_BIN"); else SB=(npx --yes "supabase@$SB_VERSION"); fi
export DO_NOT_TRACK=1 SUPABASE_TELEMETRY_DISABLED=1
command -v docker >/dev/null || { echo "Docker 가 없습니다. Docker Desktop 을 설치·실행하세요." >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker 가 실행 중이 아닙니다. Docker Desktop 을 먼저 켜세요." >&2; exit 1; }
command -v node >/dev/null || { echo "Node.js 가 없습니다." >&2; exit 1; }

# 1) 작업 폴더: 기본 구조(빈 앱 테이블) + 저장소 마이그레이션 + 함수 (운영 데이터 없음)
W="$HERE/.work"; rm -rf "$W"; mkdir -p "$W/supabase/migrations"
cp "$HERE/config.jsonc" "$HERE/seed.sql" "$W/supabase/"
{ echo "-- 운영과 같은 앱 테이블(빈 구조). tests/db/00_baseline_supabase_stub.sql 에서 Supabase 기본 제공 부분을 뺀 것"
  sed -n '/^create table public.profiles/,/^create publication supabase_realtime/p' "$ROOT/tests/db/00_baseline_supabase_stub.sql" | sed '$d'
} > "$W/supabase/migrations/20261201000000_baseline_app_schema.sql"
cp "$ROOT"/supabase/migrations/*.sql "$W/supabase/migrations/"
cp -r "$ROOT/supabase/functions" "$W/supabase/functions"

# 2) 가짜 PortOne 값 (매번 새로)
rnd() { node -e "process.stdout.write(require('crypto').randomBytes($1).toString('$2'))"; }
export LOCAL_PORTONE_ENV=test
export LOCAL_PORTONE_STORE_ID="store-00000000-0000-0000-0000-00000000loca"
export LOCAL_PORTONE_API_SECRET="local-fake-$(rnd 16 hex)"
export LOCAL_PORTONE_WEBHOOK_SECRET="whsec_$(rnd 24 base64)"
export LOCAL_NOTIFY_DISPATCH_SECRET="local-fake-$(rnd 16 hex)"
MOCK_PORT="${MOCK_PORTONE_PORT:-54999}"
export LOCAL_PORTONE_API_BASE="http://host.docker.internal:$MOCK_PORT"
export LOCAL_MOCK_URL="http://127.0.0.1:$MOCK_PORT"

# 3) 모의 PortOne 서버
MOCK_PORTONE_PORT="$MOCK_PORT" MOCK_PORTONE_SECRET="$LOCAL_PORTONE_API_SECRET" node "$HERE/mock-portone.mjs" > "$W/mock.log" 2>&1 &
MOCK_PID=$!
cleanup() { kill "$MOCK_PID" 2>/dev/null || true; if [ "${KEEP:-}" != "1" ]; then (cd "$W" && "${SB[@]}" stop --no-backup >/dev/null 2>&1) || true; fi; }
trap cleanup EXIT

# 4) 로컬 스택 시작 (필요 없는 대시보드·메일·로그 수집 제외)
cd "$W"
"${SB[@]}" stop --no-backup >/dev/null 2>&1 || true
echo "== 로컬 Supabase 시작 (처음에는 이미지 내려받기로 몇 분 걸림)"
"${SB[@]}" start -x imgproxy,mailpit,postgres-meta,studio,logflare,vector,supavisor > "$W/start.log" 2>&1 \
  || { tail -30 "$W/start.log" >&2; echo "로컬 Supabase 시작 실패(위 로그)" >&2; exit 1; }
STATUS="$("${SB[@]}" status -o env 2>/dev/null | tr -d '\r')"
val() { printf '%s\n' "$STATUS" | sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" | head -1; }
export LOCAL_API_URL="$(val API_URL)" LOCAL_ANON_KEY="$(val ANON_KEY)" LOCAL_SERVICE_KEY="$(val SERVICE_ROLE_KEY)"
[ -n "$LOCAL_API_URL" ] && [ -n "$LOCAL_SERVICE_KEY" ] || { echo "로컬 스택 정보를 읽지 못했습니다" >&2; exit 1; }
case "$LOCAL_API_URL" in http://127.0.0.1:*|http://localhost:*) ;; *) echo "로컬 주소가 아닙니다: 중단" >&2; exit 2;; esac
export LOCAL_EDGE_CONTAINER="$(docker ps --format '{{.Names}}' | grep -m1 'supabase_edge_runtime_threedworks-local')"
# HTTPS 검사 프록시가 있는 망(회사망·클라우드 작업 환경)에서만: Edge 컨테이너가 npm 을 직접 못 받으므로
# LOCAL_DENO_BIN=<deno 실행 파일> 을 주면 PC 의 deno 로 함수 의존 패키지를 받아 컨테이너 캐시에 넣는다(일반 PC 는 필요 없음)
if [ -n "${LOCAL_DENO_BIN:-}" ]; then
  export DENO_DIR="$W/deno-cache"
  for f in payment-complete portone-webhook refund-process payment-reconcile notify-dispatch; do
    "$LOCAL_DENO_BIN" cache -q "$W/supabase/functions/$f/index.ts"
  done
  docker cp "$DENO_DIR/npm/." "$LOCAL_EDGE_CONTAINER:/root/.cache/deno/npm/"
  unset DENO_DIR
fi

# 5) 통합 테스트
echo "== 통합 테스트 (모의 PortOne. 실제 PG 결제 아님)"
cd "$ROOT"
node --test --test-concurrency=1 "$HERE/integration.test.mjs"
echo "로컬 격리 통합 테스트 통과 (모의 PortOne 기준 — 실제 PG 연동 확인은 별도)"
