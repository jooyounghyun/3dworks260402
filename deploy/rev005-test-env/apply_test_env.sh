#!/usr/bin/env bash
# 격리 테스트 프로젝트에 마이그레이션을 "파일 단위"로 순서대로 적용한다. (supabase db push 사용 금지)
#   TEST_DB_URL=postgresql://... bash deploy/rev005-test-env/apply_test_env.sh
# 안전장치: 대상 DB 에 테스트 표시 테이블(zz_test_environment_marker)이 없으면 아무것도 하지 않고 중단.
#           운영 DB 에는 이 표시 테이블을 만들지 않는다.
set -euo pipefail
: "${TEST_DB_URL:?TEST_DB_URL 이 필요합니다(테스트 프로젝트 DB 주소, 저장소에 적지 말 것)}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PSQL=(psql "$TEST_DB_URL" -v ON_ERROR_STOP=1 -X -q)
marked=$("${PSQL[@]}" -t -A -c "select to_regclass('public.zz_test_environment_marker') is not null")
if [ "$marked" != "t" ]; then
  echo "중단: 테스트 프로젝트 표시(zz_test_environment_marker)가 없습니다. 운영 DB 일 수 있어 적용하지 않습니다." >&2
  exit 2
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
"${PSQL[@]}" -f "$(dirname "$0")/03_postcheck_readonly.sql"
