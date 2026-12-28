#!/usr/bin/env bash
# 테스트 사이트 폴더 만들기 (대표 PC, 저장소 폴더 안에서)
#   bash deploy/rev005-test-env/make_test_site.sh
# → ./3dworks-test-site 폴더가 생긴다. Cloudflare Pages 에 "새 프로젝트(직접 업로드)" 로 올리면
#   https://3dworks-test.pages.dev 같은 별도 주소가 된다. 운영 사이트·운영 config.js 는 바뀌지 않는다.
# - 테스트 프로젝트 주소와 공개용(publishable/anon) 키만 넣는다. 운영 주소를 넣으면 중단.
# - 휴대폰 푸시(OneSignal)는 테스트 사이트에서 끈다. 화면 맨 위에 "테스트 사이트" 띠를 붙이고 검색 노출을 막는다.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${OUT_DIR:-$PWD/3dworks-test-site}"
PROD_URL="$(grep -oE 'https://[a-z0-9]+\.supabase\.co' "$ROOT/config.js" | head -1)"
if [ -z "${TEST_SUPABASE_URL:-}" ]; then printf '테스트 프로젝트 주소(https://….supabase.co): '; IFS= read -r TEST_SUPABASE_URL; fi
if [ -z "${TEST_SUPABASE_KEY:-}" ]; then printf '테스트 프로젝트 publishable(anon) 키: '; IFS= read -r TEST_SUPABASE_KEY; fi
TEST_SUPABASE_URL="$(printf '%s' "$TEST_SUPABASE_URL" | tr -d '\r ' | sed 's:/*$::')"
TEST_SUPABASE_KEY="$(printf '%s' "$TEST_SUPABASE_KEY" | tr -d '\r ')"
[[ "$TEST_SUPABASE_URL" =~ ^https://[a-z0-9]+\.supabase\.co$ ]] || { echo "주소 형식이 아닙니다."; exit 1; }
[ "$TEST_SUPABASE_URL" != "$PROD_URL" ] || { echo "중단: 운영 프로젝트 주소입니다. 테스트 프로젝트 주소를 넣어 주세요."; exit 2; }
[[ "$TEST_SUPABASE_KEY" =~ ^(sb_publishable_|eyJ) ]] || { echo "publishable(anon) 키가 아닙니다. secret/service_role 키는 넣지 마세요."; exit 1; }
[[ "$TEST_SUPABASE_KEY" =~ ^sb_secret_ ]] && { echo "secret 키입니다. 넣지 마세요."; exit 1; }
if [[ "$TEST_SUPABASE_KEY" =~ ^eyJ ]]; then
  role=$(printf '%s' "$TEST_SUPABASE_KEY" | cut -d. -f2 | tr '_-' '/+' | base64 -d 2>/dev/null | grep -o '"role":"[a-z_]*"' || true)
  [ "$role" = '"role":"anon"' ] || { echo "anon 키가 아닙니다(service_role 키는 넣지 마세요)."; exit 1; }
fi
rm -rf "$OUT"; mkdir -p "$OUT"
for f in index.html admin.html main.js style.css privacy.html terms.html delete-account.html manifest.json \
         apple-touch-icon.png favicon-32.png icon-192.png icon-512.png icon-maskable-192.png icon-maskable-512.png logo-lockup.png logo-mark.png; do
  [ -f "$ROOT/$f" ] && cp "$ROOT/$f" "$OUT/$f"
done
cat > "$OUT/config.js" <<CFG
// 테스트 사이트 전용 설정 (격리 테스트 프로젝트). 운영 config.js 와 다름.
const SUPABASE_URL = "$TEST_SUPABASE_URL";
const SUPABASE_ANON_KEY = "$TEST_SUPABASE_KEY";
window.supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
const supabaseClient = window.supabaseClient;
CFG
BANNER='<div style="position:sticky;top:0;z-index:99999;background:#d32f2f;color:#fff;text-align:center;font:700 13px sans-serif;padding:6px">테스트 사이트 · 실제 결제·정산 아님 · 가짜 계정만 사용</div>'
for h in "$OUT"/*.html; do
  # OneSignal(휴대폰 푸시) 스크립트 제거, 검색 노출 차단, 테스트 띠
  sed -i.bak -E '/cdn\.onesignal\.com/d' "$h"
  sed -i.bak -E "s#<head>#<head><meta name=\"robots\" content=\"noindex,nofollow\">#" "$h"
  sed -i.bak -E "0,/<body[^>]*>/s|<body[^>]*>|&$BANNER|" "$h"
  rm -f "$h.bak"
done
grep -q "$PROD_URL" "$OUT"/* && { echo "중단: 운영 주소가 남아 있습니다."; exit 3; }
echo "완료: $OUT"
echo "Cloudflare 대시보드 > Workers & Pages > Create > Pages > Upload assets(직접 업로드) > 프로젝트 이름 3dworks-test > 이 폴더 업로드"
