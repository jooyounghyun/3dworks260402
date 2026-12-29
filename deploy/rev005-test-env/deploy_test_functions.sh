#!/usr/bin/env bash
# 승인된 테스트 프로젝트에만 Edge Function 5개 배포 (대표 PC, 저장소 폴더 안에서, 먼저 npx supabase@latest login)
#   TEST_PROJECT_REF=<테스트 ref> bash deploy/rev005-test-env/deploy_test_functions.sh
# - 승인된 테스트 ref · DB 연결 문자열의 프로젝트 · DB 테스트 표시('test project:<ref>')가 모두 같아야 배포(lib_target.sh).
#   운영 ref, 다른 프로젝트, 표시가 없는 DB 는 배포 명령을 실행하기 전에 중단.
# - 로그인 필요(JWT 검증): payment-complete, refund-process, payment-reconcile
# - 자체 서명 검증(JWT 끔): portone-webhook(PortOne 서명), notify-dispatch(비밀 헤더. 테스트에선 예약 실행을 걸지 않음)
# - 예전 알림 함수 자리(notify-new-request, notify-new-inquiry)에는 410 응답 함수만 배포(직접 호출 차단).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/lib_target.sh"
require_test_ref
[ "$TEST_PROJECT_REF" != "local" ] || target_fail "로컬 격리 환경은 tests/local-supabase/run.sh 가 함수를 띄웁니다" 1
require_db_url
verify_marker
cd "$_TARGET_ROOT"
SB=(npx --yes supabase@latest)
for f in payment-complete refund-process payment-reconcile; do
  echo "== 배포(로그인 필요): $f"; "${SB[@]}" functions deploy "$f" --project-ref "$TEST_PROJECT_REF"
done
for f in portone-webhook notify-dispatch notify-new-request notify-new-inquiry; do
  echo "== 배포(자체 검증/차단): $f"; "${SB[@]}" functions deploy "$f" --project-ref "$TEST_PROJECT_REF" --no-verify-jwt
done
echo "완료. 웹훅 주소: https://$TEST_PROJECT_REF.supabase.co/functions/v1/portone-webhook"
