#!/usr/bin/env bash
# 격리 테스트 프로젝트 전용 도구 (대표 PC 의 Git Bash / UCRT64 에서 실행, 저장소 폴더 안에서)
#   bash deploy/rev005-test-env/apply_test_env.sh            마이그레이션 7개를 파일 단위로 적용 + 사후 점검
#   bash deploy/rev005-test-env/apply_test_env.sh --channel  결제 환경을 test 로 두고 PortOne 테스트 상점 ID·채널 키 입력
#   bash deploy/rev005-test-env/apply_test_env.sh --seed     가짜 계정 3개로 결제 대기 의뢰 2건 만들기
# - supabase db push 를 쓰지 않는다. 마이그레이션 이력 테이블은 건드리지 않는다.
# - 승인된 테스트 ref(TEST_PROJECT_REF)·연결 문자열의 프로젝트·DB 테스트 표시('test project:<ref>')가 모두 같아야 진행(lib_target.sh).
# - DB 연결 문자열은 실행할 때 붙여넣기만 하고 파일에 저장하지 않는다.
set -euo pipefail
MODE="${1:-migrate}"
case "$MODE" in migrate|--channel|--seed) ;; *) echo "알 수 없는 옵션: $MODE"; exit 1 ;; esac
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
[ -d "$ROOT/supabase/migrations" ] || { echo "저장소 전체를 받은 뒤 그 안에서 실행하세요(supabase/migrations 필요)."; exit 1; }
source "$HERE/lib_target.sh"
verify_target      # 승인된 테스트 ref · 연결 문자열의 프로젝트 · DB 안의 표시 내용이 모두 같아야 진행
PSQL=(psql "$TEST_DB_URL" -v ON_ERROR_STOP=1 -X -q)

if [ "$MODE" = "--channel" ]; then
  printf 'PortOne 테스트 상점 ID(store-…): '; IFS= read -r STORE; STORE="$(printf '%s' "$STORE" | tr -d '\r ')"
  printf 'PortOne KG이니시스 V2 "테스트" 채널 키(channel-key-…): '; IFS= read -r CKEY; CKEY="$(printf '%s' "$CKEY" | tr -d '\r ')"
  [[ "$STORE" =~ ^store-[0-9a-f-]{36}$ ]] || { echo "상점 ID 형식이 아닙니다(store-로 시작하는 값)."; exit 1; }
  [[ "$CKEY" =~ ^channel-key-[0-9a-f-]{36}$ ]] || { echo "채널 키 형식이 아닙니다(channel-key-로 시작하는 값)."; exit 1; }
  "${PSQL[@]}" -v store="$STORE" -v ckey="$CKEY" <<'SQL'
update public.app_settings set value = jsonb_build_object('store_id', :'store', 'channel_key', :'ckey', 'pg_provider', 'INICIS_V2')
 where key = 'payment_channel';
update public.app_settings set value = '"test"' where key = 'payment_environment';
select public.payment_environment() as 결제환경, public.payments_open() as 결제열림;
SQL
  echo "완료: 테스트 결제 환경(test). 이 값들은 공개 식별자이며 비밀키가 아닙니다."
  exit 0
fi

if [ "$MODE" = "--seed" ]; then
  "${PSQL[@]}" -f "$HERE/05_seed_test_data.sql"
  exit 0
fi

for f in \
  20261216000001_protect_profile_admin_fields.sql \
  20261216000002_server_side_payments.sql \
  20261217000001_fee_policy_and_settlement.sql \
  20261225000001_fixed_manpower_wage.sql \
  20261225000002_payment_methods_refunds_settlement.sql \
  20261225000003_chat_notifications_dashboard.sql \
  20261228000001_rev004_chat_notify_hardening.sql; do
  echo "== 적용: $f"
  "${PSQL[@]}" -f "$ROOT/supabase/migrations/$f"   # 각 파일이 자체 begin/commit 을 가짐
done
echo "== 사후 점검"
"${PSQL[@]}" -f "$HERE/03_postcheck_readonly.sql"
echo "결과: 마이그레이션 적용 완료 (결제 환경은 아직 disabled)"
