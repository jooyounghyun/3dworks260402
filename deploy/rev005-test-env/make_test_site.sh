#!/usr/bin/env bash
# 테스트 사이트 폴더 만들기 (대표 PC, 저장소 폴더 안에서)
#   TEST_PROJECT_REF=<테스트 ref> bash deploy/rev005-test-env/make_test_site.sh
# → ./3dworks-test-site 폴더. 운영 사이트·운영 config.js 는 바뀌지 않는다.
# 안전장치
#   - 승인된 테스트 ref 필수, 운영 ref 거부. 주소는 정확히 https://<ref>.supabase.co (로컬: http://127.0.0.1:54321)
#   - 키: publishable/anon 만. JWT(anon) 키는 키 안의 ref 가 테스트 ref 와 같아야 함. sb_publishable_ 키는
#     온라인으로 그 프로젝트 키인지 확인(인터넷이 안 되면 중단, OFFLINE_KEY_CHECK=skip 일 때만 건너뜀)
#   - 출력 폴더: 현재 폴더 아래 '3dworks-test-site' 로 시작하는 이름만. 이미 있으면 이 도구가 만든 폴더(.3dworks-test-site 표시)일 때만 지움
#   - 휴대폰 푸시(OneSignal) 제거, 화면 맨 위 "테스트 사이트" 띠, 검색 노출 차단
#   - 이 폴더는 접근통제가 아님: 공개 호스팅에 올릴 때는 Cloudflare Access 등 접근통제를 대표 승인 후 함께 설정
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/lib_target.sh"
ROOT="$_TARGET_ROOT"
require_test_ref
PROD_URL="https://$(prod_ref).supabase.co"
if [ "$TEST_PROJECT_REF" = "local" ]; then EXPECT_URL="http://127.0.0.1:54321"; else EXPECT_URL="https://$TEST_PROJECT_REF.supabase.co"; fi

OUT_NAME="${OUT_NAME:-3dworks-test-site}"
[[ "$OUT_NAME" =~ ^3dworks-test-site[A-Za-z0-9_-]*$ ]] || target_fail "출력 폴더 이름은 3dworks-test-site 로 시작해야 합니다" 1
OUT="$PWD/$OUT_NAME"
if [ -e "$OUT" ]; then
  [ -d "$OUT" ] && [ -f "$OUT/.3dworks-test-site" ] || target_fail "$OUT_NAME 이(가) 이미 있고 이 도구가 만든 폴더가 아닙니다. 다른 이름을 쓰세요" 1
fi

if [ -z "${TEST_SUPABASE_URL:-}" ]; then printf '테스트 프로젝트 주소(%s): ' "$EXPECT_URL"; IFS= read -r TEST_SUPABASE_URL; fi
if [ -z "${TEST_SUPABASE_KEY:-}" ]; then printf '테스트 프로젝트 publishable(anon) 키: '; IFS= read -r TEST_SUPABASE_KEY; fi
TEST_SUPABASE_URL="$(printf '%s' "$TEST_SUPABASE_URL" | tr -d '\r ' | sed 's:/*$::')"
TEST_SUPABASE_KEY="$(printf '%s' "$TEST_SUPABASE_KEY" | tr -d '\r ')"
[ "$TEST_SUPABASE_URL" != "$PROD_URL" ] || target_fail "운영 프로젝트 주소입니다"
[ "$TEST_SUPABASE_URL" = "$EXPECT_URL" ] || target_fail "주소가 승인된 테스트 프로젝트($EXPECT_URL)가 아닙니다"
[[ "$TEST_SUPABASE_KEY" =~ ^sb_secret_ ]] && target_fail "secret 키입니다. 넣지 마세요" 1
if [[ "$TEST_SUPABASE_KEY" =~ ^eyJ ]]; then
  payload=$(printf '%s' "$TEST_SUPABASE_KEY" | cut -d. -f2 | tr '_-' '/+')
  while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload="$payload="; done
  claims=$(printf '%s' "$payload" | base64 -d 2>/dev/null || true)
  [[ "$claims" == *'"role":"anon"'* ]] || target_fail "anon 키가 아닙니다(service_role 키는 넣지 마세요)" 1
  if [ "$TEST_PROJECT_REF" != "local" ]; then
    [[ "$claims" == *"\"ref\":\"$TEST_PROJECT_REF\""* ]] || target_fail "키가 승인된 테스트 프로젝트의 키가 아닙니다"
  fi
elif [[ "$TEST_SUPABASE_KEY" =~ ^sb_publishable_[A-Za-z0-9_-]+$ ]]; then
  if [ "${OFFLINE_KEY_CHECK:-}" != "skip" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$TEST_SUPABASE_URL/auth/v1/settings" -H "apikey: $TEST_SUPABASE_KEY" || echo 000)
    [ "$code" = "200" ] || target_fail "키가 이 테스트 프로젝트에서 확인되지 않았습니다(HTTP $code)"
  fi
else
  target_fail "publishable(anon) 키 형식이 아닙니다" 1
fi

rm -rf "$OUT"; mkdir -p "$OUT"; : > "$OUT/.3dworks-test-site"
for f in index.html admin.html main.js style.css privacy.html terms.html delete-account.html manifest.json \
         apple-touch-icon.png favicon-32.png icon-192.png icon-512.png icon-maskable-192.png icon-maskable-512.png logo-lockup.png logo-mark.png; do
  [ -f "$ROOT/$f" ] && cp "$ROOT/$f" "$OUT/$f"
done
cat > "$OUT/config.js" <<CFG
// 테스트 사이트 전용 설정 (승인된 테스트 프로젝트 $TEST_PROJECT_REF). 운영 config.js 와 다름.
const SUPABASE_URL = "$TEST_SUPABASE_URL";
const SUPABASE_ANON_KEY = "$TEST_SUPABASE_KEY";
window.supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
const supabaseClient = window.supabaseClient;
CFG
BANNER='<div style="position:sticky;top:0;z-index:99999;background:#d32f2f;color:#fff;text-align:center;font:700 13px sans-serif;padding:6px">테스트 사이트 · 실제 결제·정산 아님 · 승인된 가짜 계정만 사용</div>'
for h in "$OUT"/*.html; do
  sed -i.bak -E '/cdn\.onesignal\.com/d' "$h"
  sed -i.bak -E "s#<head>#<head><meta name=\"robots\" content=\"noindex,nofollow\">#" "$h"
  sed -i.bak -E "0,/<body[^>]*>/s|<body[^>]*>|&$BANNER|" "$h"
  rm -f "$h.bak"
done
if grep -rq "$PROD_URL" "$OUT"; then rm -rf "$OUT"; target_fail "운영 주소가 남아 있어 폴더를 지웠습니다" 3; fi
echo "완료: $OUT (테스트 프로젝트 $TEST_PROJECT_REF)"
echo "공개 호스팅에 올리기 전: 접근통제(예: Cloudflare Access, 대표 승인 필요)와 테스트 프로젝트 회원가입 끄기를 먼저 확인하세요."
