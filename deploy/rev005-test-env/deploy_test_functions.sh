#!/usr/bin/env bash
# 테스트 프로젝트에만 Edge Function 5개 배포 (대표 PC, 저장소 폴더 안에서, 먼저 npx supabase@latest login)
#   bash deploy/rev005-test-env/deploy_test_functions.sh <테스트 프로젝트 ref>
# - 운영 프로젝트 ref(config.js 주소)면 중단한다.
# - 로그인 필요(JWT 검증): payment-complete, refund-process, payment-reconcile
# - 자체 서명 검증(JWT 끔): portone-webhook(PortOne 서명), notify-dispatch(비밀 헤더. 테스트에선 예약 실행을 걸지 않음)
set -euo pipefail
REF="${1:-}"; REF="$(printf '%s' "$REF" | tr -d '\r ')"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
[[ "$REF" =~ ^[a-z0-9]{20}$ ]] || { echo "사용법: bash deploy_test_functions.sh <테스트 프로젝트 ref 20자>"; exit 1; }
PROD_REF="$(grep -oE 'https://[a-z0-9]+\.supabase\.co' "$ROOT/config.js" | head -1 | sed -E 's#https://([a-z0-9]+)\..*#\1#')"
[ "$REF" != "$PROD_REF" ] || { echo "중단: 운영 프로젝트입니다. 테스트 프로젝트 ref 를 넣어 주세요."; exit 2; }
cd "$ROOT"
SB=(npx --yes supabase@latest)
for f in payment-complete refund-process payment-reconcile; do
  echo "== 배포(로그인 필요): $f"; "${SB[@]}" functions deploy "$f" --project-ref "$REF"
done
for f in portone-webhook notify-dispatch; do
  echo "== 배포(자체 서명 검증): $f"; "${SB[@]}" functions deploy "$f" --project-ref "$REF" --no-verify-jwt
done
echo "완료. 웹훅 주소: https://$REF.supabase.co/functions/v1/portone-webhook"
