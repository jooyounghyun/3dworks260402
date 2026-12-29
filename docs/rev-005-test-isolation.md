# REV-005 · REV-004 — 결제 TEST/LIVE 분리, 격리 테스트 환경, 채팅·알림 보완

대상 브랜치: `claude/awesome-hamilton-eauxis` (main `b88608b` 의 통합 관리자 화면 포함)
운영 DB 변경·main 병합·배포·실결제·환불·송금·푸시는 **하지 않았다**. 아래 순서는 모두 별도 승인 후 실행용이다.

---

## 1. 결론 요약

| 구분 | 상태 |
|---|---|
| 운영 결제 | **완전 차단**. 운영 DB 에 아무것도 적용하지 않았고, 적용하더라도 기본값 `payment_environment = "disabled"` 라 결제 준비부터 거부(55000) |
| 화면 | 서버가 `enabled=true` + 상점 ID + 채널 키 + 결제수단을 모두 내려줄 때만 결제창. `config.js`/`window.PORTONE_CHANNEL_KEY` 경로와 카드 기본값 제거 (fail-closed) |
| 서버 확정 | PortOne 조회값의 환경·결제 ID·상점·채널 종류(TEST/LIVE)·채널 키·PG사·통화·금액·결제수단·입금 시각을 결제 준비 때 저장한 값과 전부 비교. 하나라도 없거나 다르면 확정하지 않고 `needs_review` |
| 테스트 결제 | 관리자 화면에 "테스트 결제 · 지표·지급 제외" 배지로 따로 표시, 매출·검토 건수·지급 대상에서 제외, 지급 승인 거부 |
| 환불·지급 | 계속 잠금 (`refunds_live_enabled=false`, `payouts_enabled=false`, 함수 쪽 `REFUNDS_LIVE` 없으면 가짜) |
| 고정 인건비 | 변경 없음 (작업자 10% 수수료 꺼짐 유지) |
| 실제 PG E2E | **미실행** (격리 테스트 프로젝트·테스트 웹훅 시크릿이 아직 없음) |

---

## 2. 결제 환경 설정 (DB `app_settings`)

| key | 값 | 의미 |
|---|---|---|
| `payment_environment` | `"disabled"`(기본) / `"test"` / `"live"` | disabled 이면 결제 준비·확정·발급·실패·취소 기록 전부 거부 |
| `payment_channel` | `{"store_id":…, "channel_key":…, "pg_provider":"INICIS_V2"}` | 공개 식별자만(비밀값 아님). 셋 중 하나라도 비면 결제 닫힘 |

- 운영: `disabled` 그대로 둔다. **LIVE 채널은 0개 유지.**
- 격리 테스트 프로젝트: `test` + KG이니시스 V2 **테스트 채널** 값.
- Edge Function 환경변수 `PORTONE_ENV`(test/live)가 DB 환경과 다르면 확정하지 않는다(두 곳이 모두 맞아야 함).
- 결제 준비 시점의 환경·채널 키를 결제 행에 저장(`payments.environment`, `channel_key`)하므로, 중간에 환경을 바꿔도 이전 환경의 결제는 확정되지 않고 검토로 간다.

## 3. 가상계좌 늦은 입금 판정

| 상황 | 처리 |
|---|---|
| PortOne `paidAt` ≤ 입금 기한(PG 기한, 없으면 발급 때 저장한 기한) | 확정. 우리 쪽에서 이미 `expired` 로 바뀌었어도 **웹훅 지연**으로 보고 확정 |
| `paidAt` > 기한 | **실제 늦은 입금** → `needs_review` (자동 확정 안 함, 관리자 확인 후 환불 등) |
| `paidAt` 또는 기한 없음 | `needs_review` |
| 같은 웹훅 중복·순서 뒤바뀜 | 이미 확정이면 `already_paid`, 발급 웹훅이 확정 뒤에 오면 무시 |
| 부분 취소가 확정보다 먼저 옴 | `needs_review` |
| 누적 취소액이 같거나 줄어듦 | 무시(중복·지연 웹훅) |
| 누적 취소액 증가 | 반영 |
| 누적 취소액이 결제액 초과 | 기록하지 않고 `needs_review` |
| 웹훅 유실 | 관리자가 `payment-reconcile` 실행 → 10분 지난 준비·발급 결제를 PortOne 에 다시 조회 (예약 실행 연결은 테스트 후 결정) |

입금 계좌 안내: 결제창 직후 응답에서 **본인에게만** 은행·계좌번호·예금주·기한을 보여주고, 계좌번호는 DB·로그에 저장하지 않는다.

## 4. 웹훅 (PortOne V2, 콘솔 버전 2024-04-25, `application/json`)

- 서명: Standard Webhooks 방식. `webhook-id`, `webhook-timestamp`, `webhook-signature`(`v1,<base64>` 공백 구분) 헤더, 시크릿 `whsec_…`, 원문 본문 그대로 `id.timestamp.body` HMAC-SHA256, ±5분.
  공식 `@portone/server-sdk` 0.21.0 의 `Webhook.verify` 와 같은 입력에 같은 결과가 나오는지 테스트로 교차 확인함.
- 응답: 서명 틀림 401 / 본문 64KB 초과 413 / JSON 오류 400 / 무시·처리·미존재·다른 상점 200 / 일시 장애 503(재시도 유도) / 설정 누락 500.
- 응답 본문에는 결과 코드만. 원문·카드·계좌 정보는 응답·로그에 남기지 않음.
- 처리 대상: `Transaction.*` 이벤트 중 우리 상점 ID 이고 결제 ID 형식이 맞는 것만. 나머지는 200 무시.

### 검증 필요 (문서 사이트에 접속할 수 없어 SDK 타입으로만 확인한 항목)
1. PortOne 이 재시도하는 응답 코드 범위·횟수·간격 (5xx 만 재시도한다고 가정)
2. KG이니시스 V2 가상계좌의 `paidAt` 이 "입금 시각"인지 "PortOne 통지 시각"인지
3. 테스트 MID(`INIpayTest`)에서 가상계좌 발급·입금 모의가 되는지, 테스트 결제가 자동 취소되는 시점
4. 부분 취소 시 `amount.cancelled` 가 누적값인지 (누적으로 가정)
5. Supabase Storage `storage.objects` 의 소유자 컬럼 이름(`owner_id`, 예전 `owner`) — 두 이름 모두 처리
6. 실 웹훅 URL 은 테스트 프로젝트 배포 후 확정 (아래 6장 형식)

## 5. REV-004 채팅·알림 보완

| 항목 | 내용 |
|---|---|
| 방 전환 경합 | 방마다 세대 번호. 늦게 온 이전 방 응답·실시간 메시지는 버림. 이전 방 구독 즉시 해제 |
| 로그아웃·계정 변경 | 대화 내용·구독·사진 임시주소 캐시·알림함 화면을 비움 |
| 사진 | 비공개 버킷, 임시주소 5분(4분 지나면 새로 발급, 깨지면 1회 재발급). 서버 트리거가 Storage 객체의 존재·업로더 본인·형식(jpeg/png/webp)·5MB·재사용을 확인. 메시지 저장 실패 시 올린 파일 삭제, 남은 파일 목록 함수(`chat_orphan_attachments`) |
| 페이지·재연결 | (created_at, id) 안정 커서, 재연결·화면 복귀 시 50개 단위로 끝까지 따라잡기, client_msg_id 중복 제거 |
| 전송 | 재전송은 같은 client_msg_id(서버 중복 저장 방지), 전송 중 버튼 잠금 |
| Realtime | `messages` 를 `supabase_realtime` publication 에 등록(이미 있으면 건너뜀). 구독 데이터에도 RLS 적용 |
| 권한 | 참여자만 읽기·쓰기. 관리자는 목적 입력(`admin_open_chat`) 후에만 열람·기록 |
| 알림 경로 | 새 의뢰·새 문의·채팅 알림은 **DB 트리거 → 알림함 + 발송 대기열 → `notify-dispatch`** 하나. 브라우저의 `notify-new-request`/`notify-new-inquiry` 호출 제거 |
| 알림함 vs 푸시 | 알림함은 항상 생성. 휴대폰 푸시는 `push_enabled`(기본 false) 동의 시에만 대기열에 올림. 끄기 버튼은 푸시만 끔 |
| 딥링크 | `/#chat=<요청 id>:<견적 id 또는 admin>`. 로그인 전이면 기억했다가 로그인 후 열고, 로그인 계정으로 권한 다시 확인 |
| 상태 제약 | 기존 5개(pending, payment_pending, matched, completed, cancelled) 유지 + `disputed` 추가 |

### 예전 알림 함수 퇴역 계획 (운영 배포 승인 후)
1. 운영의 예전 함수 코드를 대시보드에서 백업
2. 새 화면 배포와 **같은 때** 저장소의 410 함수(`supabase/functions/notify-new-request`, `notify-new-inquiry`, 아무 일도 하지 않고 410)로 덮어써
   공개 배포 전에 직접 호출을 차단(누구나 호출해 중복 알림·푸시 동의 우회가 가능했던 경로)
3. 함수 로그에서 1~2주 호출이 없는지 확인 후 삭제

## 6. 격리 테스트 환경 (운영과 완전히 분리)

> **2026-12-29 변경**: Supabase 무료 활성 프로젝트 2개가 이미 사용 중이라 새 호스팅 테스트 프로젝트 생성은 취소됨.
> 지금은 **6-6 로컬 격리 통합 테스트**(대표 PC 의 Docker 안에서만)로 검증한다. 아래 6-0~6-5 의 호스팅 테스트 프로젝트 절차는
> 나중에 호스팅이 필요해질 때(비용·대안·기간을 대표가 결정한 뒤)를 위한 보관용이다.
> 실제 PortOne 웹훅·카드·계좌이체·가상계좌 E2E 는 접근통제된 공개 HTTPS 수신 주소, 시크릿, PG 테스트 모드의 실제 금전 이동 여부 확인, 대표 승인이 모두 있어야 진행한다.
> **로컬 모의 테스트 통과는 실제 PG 결제 완료가 아니다.**

### 6-A. 테스트 환경 접근통제 (REV-005 검수 P0)
- **서버 측 테스트 계정 허용목록** `payment_test_accounts`: 브라우저 역할(anon/authenticated)은 조회·추가·삭제 불가(RLS + 권한 회수).
  `payment_environment = test` 이면 목록에 있는 계정만 결제 설정(상점 ID·채널 키)을 받고 `create_payment_intent` 를 호출할 수 있다.
  화면을 거치지 않은 직접 RPC·직접 `payments` 쓰기도 거부(42501). live 에서는 목록과 무관, disabled 는 모두 거부.
- **회원가입 차단**: 로컬 스택은 `enable_signup=false`(가짜 계정은 관리자 API 로만 생성). 호스팅 테스트 프로젝트를 쓰게 되면
  Authentication → Sign In / Providers → "Allow new users to sign up" 끄기(무료).
- **화면 접근통제**: noindex 는 접근통제가 아니다. 테스트 사이트를 공개 호스팅에 올릴 때는 Cloudflare Access 등 로그인 게이트를 함께 설정
  (무료 한도 안이라도 계정 설정 변경이므로 대표 승인 후). 지금은 로컬에서만 실행하므로 공개 주소 없음.

### 6-B. 대상 오인 방지 (모든 도구 공통, `deploy/rev005-test-env/lib_target.sh`)
- `TEST_PROJECT_REF`(승인된 테스트 ref 또는 `local`) 필수, 운영 ref 거부
- DB 연결 문자열의 프로젝트(pooler 사용자 `postgres.<ref>` / 호스트 `db.<ref>.supabase.co` / 로컬)와 승인 ref 일치
- DB 테스트 표시 `zz_test_environment_marker` 가 정확히 1행, 내용 `test project:<ref>`. 도구가 RLS 켜고 브라우저 역할 권한 회수 후 확인
- `deploy_test_functions.sh` 도 배포 전에 DB 표시를 확인. `make_test_site.sh` 는 주소가 정확히 `https://<ref>.supabase.co`,
  JWT 키의 `ref`·`role=anon` 확인(sb_publishable 키는 그 프로젝트에 온라인 확인), 출력 폴더는 `3dworks-test-site*` 이름만,
  기존 폴더는 도구가 만든 표시(`.3dworks-test-site`)가 있을 때만 교체

**운영 DB 에는 접속하지 않고, 운영 데이터·회원정보는 복사하지 않는다.** 테스트 프로젝트는 운영과 같은 "빈 구조" + 가짜 계정만.
모든 도구는 대상 DB 에 테스트 표시 테이블(`zz_test_environment_marker`)이 없으면 아무것도 하지 않고 멈춘다(운영 오적용 방지). 운영에는 이 표시를 만들지 않는다.
DB 연결 문자열·비밀키는 실행할 때 붙여넣기만 하고 파일·채팅·이슈에 남기지 않는다.

### 6-0. 준비물 (대표 PC, 12월 백업 때 쓰던 UCRT64/Git Bash)
- PostgreSQL 도구(psql·pg_restore): 백업 때 설치한 것 그대로
- 12월 백업 폴더의 `db-….dump` 파일 (핫픽스 적용 전 운영 구조. 여기서 **구조만** 꺼냄)
- 저장소 개발 브랜치 내려받기:
  `git clone -b claude/awesome-hamilton-eauxis https://github.com/jooyounghyun/3dworks260402.git 3dworks-test && cd 3dworks-test`
- Edge Function 배포용 Node.js LTS (없으면 설치) — `npx supabase` 사용

### 6-1. 순서
| # | 누가 | 할 일 | 결과 확인 |
|---|---|---|---|
| 1 | 대표 | Supabase 새 프로젝트(무료) `3dworks-test`, 지역 Seoul. DB 비밀번호는 PC 에만 | 새 프로젝트 주소 |
| 2 | 대표 | 테스트 프로젝트 SQL Editor: `create table public.zz_test_environment_marker(note text); insert into public.zz_test_environment_marker values ('test project');` | 1 row |
| 3 | 대표 | `bash deploy/rev005-test-env/make_base_schema.sh <백업폴더>/db-….dump` → 테스트 프로젝트 Session pooler 연결 문자열 붙여넣기 | "기본 구조 생성 완료", 회원·의뢰 0 |
| 4 | 대표 | `bash deploy/rev005-test-env/apply_test_env.sh` (같은 연결 문자열) | "마이그레이션 적용 완료" |
| 5 | 대표 | 대시보드 Authentication > Add user ×3, Auto Confirm: `p01000000001@3dsolver.app`(의뢰인)·`…02`(업체)·`…03`(관리자), 비밀번호는 각자 정함 | 3명 |
| 6 | 대표 | `bash deploy/rev005-test-env/apply_test_env.sh --seed` | 가짜 의뢰 2 |
| 7 | 대표 | PortOne 콘솔 > 결제 연동 > 연동 정보: 상점 ID, KG이니시스 V2 **테스트** 채널 키 확인 → `apply_test_env.sh --channel` 에 입력(공개 식별자) | 결제환경 test, 열림 t |
| 8 | 대표 | PortOne 콘솔 > 결제 연동 > **테스트** > 웹훅: `https://<테스트ref>.supabase.co/functions/v1/portone-webhook`, 2024-04-25, application/json → 웹훅 시크릿 발급 | whsec_… (적지 말 것) |
| 9 | 대표 | PortOne V2 API Secret: 테스트 전용으로 새로 발급(이름 "3dworks-test", 테스트 끝나면 폐기) | (적지 말 것) |
| 10 | 대표 | 테스트 프로젝트 Edge Functions > Secrets: `PORTONE_ENV=test`, `PORTONE_STORE_ID`, `PORTONE_API_SECRET`(9번), `PORTONE_WEBHOOK_SECRET`(8번). `REFUNDS_LIVE`·`NOTIFY_MODE`·OneSignal 키는 넣지 않음 | 4개 |
| 11 | 대표 | `npx supabase@latest login` 후 저장소 폴더에서 `bash deploy/rev005-test-env/deploy_test_functions.sh <테스트ref>` (운영 ref 면 중단, 로그인 필요 3개·서명 검증 2개를 나눠 배포) | 5개 배포 |
| 12 | 대표 | `bash deploy/rev005-test-env/make_test_site.sh` → 테스트 주소·publishable 키 입력 → 생긴 `3dworks-test-site` 폴더를 Cloudflare Pages **새 프로젝트(직접 업로드)** `3dworks-test` 로 업로드 | `3dworks-test.pages.dev`, 상단 빨간 "테스트 사이트" 띠 |
| 13 | 대표 → 개발 | 1~12 완료 여부만 Issue #6 에 체크(값은 적지 않음) | — |
| 14 | 대표(화면) + 개발(결과 판독) | 6-3 시나리오 진행, 결과는 관리자 화면·`03_postcheck_readonly.sql` 결과로 공유 | — |

- 테스트 사이트는 운영 Pages 프로젝트·운영 `config.js` 와 무관한 별도 프로젝트. 휴대폰 푸시(OneSignal)는 제거, 검색 노출 차단.
- `make_test_site.sh` 는 운영 주소·secret/service_role 키를 넣으면 멈춘다.
- PortOne 상점 ID 는 테스트·실연동 공용이지만, LIVE 채널이 0개이고 DB·함수가 모두 test 로 묶여 있어 실결제는 일어나지 않는다.

### 6-2. 적용 원칙
- `supabase db push` 를 쓰지 않고 파일 단위 적용. 이력 테이블은 건드리지 않음
- 적용 순서: 20261216000001 → 20261216000002 → 20261217000001 → 20261225000001 → 20261225000002 → 20261225000003 → 20261228000001
  (테스트 프로젝트는 핫픽스 전 구조에서 시작하므로 핫픽스 파일부터 적용. **운영에는 20261216000001 을 다시 적용하지 않음**)
- 끝나면 `03_postcheck_readonly.sql` 자동 실행. 결제 환경은 `--channel` 전까지 disabled

### 6-3. 실제 PG 테스트 시나리오 (아직 미실행 · 카드 → 계좌이체 → 가상계좌 순)
**먼저 PG(이니시스)·PortOne 에 테스트 모드에서 실제 돈이 움직이는지 확인한다. 실제 승인·출금·입금이 생기는 시나리오는 대표 별도 승인 후에만.**
1. 카드 테스트 결제(1,000원 의뢰) → 확정, 관리자 화면에 테스트 배지·지표 제외
2. 계좌이체(실시간 계좌이체) 테스트 결제 → 확정. 테스트 모드라도 실제 계좌 출금이 생기는지 사전 확인 필수
3. 가상계좌 발급 → 본인에게만 계좌 안내 → 테스트 입금 → 웹훅 확정 (`paidAt` 이 실제 입금 시각인지 확인)
4. 기한 지난 뒤 입금(가능하면) → `needs_review`
5. 웹훅 끄고 결제 → 관리자 `payment-reconcile` 로 재조회 확정
6. 결제창 닫기·실패 → `failed`
7. PortOne 콘솔에서 같은 웹훅 재전송 → 중복 반영 없음
8. 부분취소 2회 → 누적 취소액이 `amount.cancelled` 에 쌓이는지(계약형 검증: 누락·음수·초과·전체취소 미달은 확인 필요로 남김)

### 6-4. 되돌리기·정리
- 결제만 즉시 막기: `04_kill_switch.sql` (데이터 삭제 없음)
- 테스트 프로젝트 전체: 스키마를 거꾸로 지우지 않고 프로젝트를 삭제·새로 만들어 다시 적용
- 테스트 끝: 테스트용 API Secret 폐기, 테스트 웹훅 삭제(또는 비활성), Pages `3dworks-test` 삭제 가능
- 운영: 이번 변경을 적용하지 않았으므로 되돌릴 것 없음

### 6-5. 검증 필요 (테스트 프로젝트에서 처음 확인)
- 이니시스 테스트 모드에서 카드·계좌이체·가상계좌의 실제 금전 이동 여부
- 가상계좌 `paidAt` 이 입금 시각인지, 부분취소 시 `amount.cancelled` 가 누적값인지
- 백업 파일에서 꺼낸 구조가 새 Supabase 프로젝트에 오류 없이 들어가는지(로컬 흉내 환경에서는 통과, 실 Supabase 는 미확인. 실패하면 한 트랜잭션이라 아무것도 남지 않음)
- PortOne V2 API Secret 을 여러 개 발급·폐기할 수 있는지
- `supabase functions deploy` 가 대표 PC 에서 Docker 없이 되는지
- 테스트 채널 결제창이 `*.pages.dev` 에서 열리는지

### 6-6. 로컬 격리 통합 테스트 (새 호스팅 프로젝트 없이)
`tests/local-supabase/` — Supabase CLI 로컬 스택(DB·Auth·Storage·Realtime·Edge Functions)을 Docker 안에 띄우고,
빈 앱 테이블 + 저장소 마이그레이션 7개 + Edge Function 전부를 올려 **모의 PortOne 서버**(`mock-portone.mjs`)와 통합 시험한다.
운영 백업·회원정보·운영 키를 쓰지 않고, 키는 CLI 로컬 기본값과 실행마다 새로 만드는 가짜 PortOne 값뿐. 외부 공개 주소 없음.

확인 항목(10개): 회원가입 차단 · 허용목록 밖 계정의 결제 설정 비공개/직접 RPC·테이블 쓰기 거부(PostgREST 경유) · 테스트 표시 테이블 비공개 ·
`payment-complete` 로그인 필수 → 카드 결제 확정(모의 조회) · 남의 결제 ID 거부 · 금액 불일치 미확정 · 웹훅 서명 오류 거부 →
계좌이체 웹훅 확정 · PortOne 오류 본문이 응답·함수 로그에 남지 않음(사건 ID·HTTP 상태만) · 예전 알림 함수 410 · 채팅 사진 비공개 버킷 · messages Realtime 구독

대표 PC (Windows, UCRT64) — 최소 명령:
1. Docker Desktop 설치·실행 (WSL2 사용. 직원 250명 미만·연매출 1천만 달러 미만 사업자는 무료 이용 조건에 해당 — 가입·결제 없이 설치만)
2. 저장소 폴더에서 한 줄:
   ```bash
   bash tests/local-supabase/run.sh
   ```
   처음에는 이미지(약 2~3GB) 내려받기로 몇 분 걸림. `KEEP=1` 을 앞에 붙이면 끝난 뒤에도 스택이 켜져 있어 `http://127.0.0.1:54321` 로 직접 확인 가능,
   정리는 `npx supabase@3.8.0 stop --no-backup`(`tests/local-supabase/.work` 에서).
- 클라우드 작업 환경처럼 HTTPS 검사 프록시가 있는 곳은 Edge 컨테이너가 npm 을 직접 못 받으므로 `LOCAL_DENO_BIN=<deno 경로>` 로 미리 받아 넣는다(일반 PC 는 불필요).
- PortOne 주소 바꾸기(`PORTONE_API_BASE_OVERRIDE`)는 `PORTONE_ENV=test` + 로컬 스택 주소 + 로컬 모의 서버 주소일 때만 적용(운영·호스팅에서는 무시).

## 7. 운영 반영 때의 원칙 (별도 승인 전 실행 금지)
- 운영 이력에는 핫픽스가 `20261226052645` 로 있으므로 `20261216000001` 은 **다시 적용하지 않는다**
- 사전 점검 `01_precheck_readonly.sql` → 백업 → 나머지 6개 파일 단위 적용 → 사후 점검
- 운영 `payment_environment` 는 `disabled` 유지, LIVE 채널 0개 유지
- 상태 제약 교체는 기존 5개 값을 그대로 포함하므로 현재 데이터(의뢰 0건)와 충돌 없음

## 8. 테스트 (모두 로컬 임시 DB·가짜 클라이언트, 운영 접속 없음)
`bash tests/run-all.sh` — 결과는 Issue #6 보고에 첨부.
- DB: 결제 격리 `29`, 채팅·알림 `28`/`28b`, 동시성 `30`
- 함수: PortOne 조회 스냅샷·웹훅 서명(공식 SDK 교차)·재조회·환불 환경
- 화면: fail-closed 4종, 테스트 결제 표시, 가상계좌 안내, 채팅 경합·로그아웃·사진·재연결·딥링크
- 패키지: 운영 흉내 DB(가짜 개인정보) 덤프 → 새 프로젝트 흉내에 구조만 생성(데이터 0건 확인) → 표시 없는 DB 거부 → 마이그레이션 → 채널 입력 → 가짜 데이터 → 긴급 차단 → 테스트 사이트 폴더(운영 주소·secret 키 거부)
