#!/usr/bin/env bash
# REV-001 / Issue #6 보안·결제 수정 테스트 전체 실행
# 운영 Supabase·PortOne 에 접속하지 않는다(로컬 임시 PostgreSQL + 가짜 클라이언트).
# 필요: PostgreSQL 14+ 실행 파일, Node 22.6+, Playwright(Chromium)
set -euo pipefail
cd "$(dirname "$0")/.."
echo "### 1) DB 마이그레이션 테스트 (권한 차단·관리자 경로·회귀·서버 금액·원자적 확정)"
bash tests/db/run.sh
echo
echo "### 2) Edge Function 로직 테스트 (PortOne 조회·검증·웹훅 서명·가상계좌·환불·지급 잠금·가짜 OneSignal 발송)"
# 공식 PortOne 서버 SDK 를 받아 웹훅 서명 검증을 교차 확인(받지 못하면 그 테스트만 건너뜀)
if [ -z "${PORTONE_SDK_DIR:-}" ]; then
  SDK_TMP="$(mktemp -d)"
  if (cd "$SDK_TMP" && npm pack --silent @portone/server-sdk@0.21.0 >/dev/null 2>&1 && tar xzf portone-server-sdk-0.21.0.tgz); then
    export PORTONE_SDK_DIR="$SDK_TMP/package"
  else
    echo "(PortOne SDK 를 받지 못해 SDK 교차 확인은 건너뜀)"
  fi
fi
node --experimental-strip-types --test tests/functions/portone.test.ts tests/functions/refund_payout.test.ts tests/functions/notify.test.ts
echo
echo "### 3) 화면 회귀 테스트 (가입·마이페이지·결제·견적·관리자)"
node --test tests/browser/regression.test.mjs
echo
echo "### 4) 관리자 권한 핫픽스 운영 적용 패키지 (사전점검→적용→사후점검→롤백→재적용)"
bash tests/db/hotfix_package.sh
echo
echo "### 5) 화면 코드의 profiles 조회 컬럼 = 운영 DB 24개 컬럼"
node --test tests/browser/profiles-columns.test.mjs
echo
echo "### 6) 운영 백업 스크립트 (덤프·건수·사진·복원 검증, 로컬 가짜 서버)"
bash tests/db/backup_script.sh
echo
echo "### 7) REV-005 격리 테스트 환경 패키지 (운영 DB 적용 거부·파일 단위 적용·가짜 데이터·긴급 차단)"
bash tests/db/rev005_test_env.sh
echo
echo "### 8) 로컬 격리 통합 테스트 (Supabase 로컬 스택 + 모의 PortOne, Docker 필요)"
if [ "${RUN_LOCAL_SUPABASE:-}" = "1" ]; then
  bash tests/local-supabase/run.sh
else
  echo "(건너뜀: Docker 가 있으면 RUN_LOCAL_SUPABASE=1 로 실행. 단독 실행은 bash tests/local-supabase/run.sh)"
fi
