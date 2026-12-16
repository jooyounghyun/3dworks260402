# REV-001 / Issue #6 — 권한 상승 차단 + 서버 결제 검증 수정안

> 상태: **초안. 개발 브랜치에서 테스트만 완료.** 운영 DB 적용, Edge Function 배포, 사이트 배포, 실결제는 대표 승인 전까지 하지 않는다.

## 1. 무엇을 고쳤나

| # | 지시 | 수정 | 파일 |
|---|---|---|---|
| 1 | 일반 회원의 관리자 권한 변경 차단 | `profiles`의 `is_admin`, `founding_member`, `completed_count`를 일반 회원이 INSERT/UPDATE 못 하게 함. 컬럼 권한 회수와 보호 트리거로 2중 차단. `user_type`은 `user/company/worker`만 허용 | `supabase/migrations/20261216000001_protect_profile_admin_fields.sql` |
| 2 | 관리자 전용 권한 변경 경로 | `admin_update_profile_flags()` RPC(관리자만 호출 가능, 자기 자신의 관리자 해제 금지)와 `admin_audit_log` 감사 기록. `admin.html`의 창립 멤버 저장을 이 RPC로 변경 | 위 마이그레이션, `admin.html` |
| 3 | 정상 가입·프로필 수정 회귀 테스트 | `main.js`가 실제로 보내는 컬럼 그대로 DB에서 가입(일반·업체·구직자·소셜), 마이페이지 저장, 계좌 저장, 회원 유형 전환을 검사. 브라우저 테스트도 함께 실행 | `tests/db/10_*.sql`, `tests/browser/` |
| 4 | 서버에서 결제 금액 확정 | `offers.price_amount`(원 단위 정수) 추가. `create_payment_intent()`가 DB에서 금액을 계산하고 `payments`에 기록. 브라우저는 서버가 정한 금액·paymentId로만 결제창을 띄움. 견적 입력은 숫자만 받음 | `supabase/migrations/20261216000002_server_side_payments.sql`, `main.js` |
| 5 | PortOne 서버 검증과 원자적 매칭 확정 | Edge Function `payment-complete`가 PortOne 결제 단건 조회 API로 상태·금액·통화·상점을 확인. DB 함수 `confirm_payment_match()`가 한 트랜잭션에서 결제·의뢰 행을 잠그고 금액 일치 시에만 `paid`/`matched`로 바꿈. 멱등 처리, 이중 결제 표시. 브라우저가 `matched`/`completed`로 바꾸는 것은 트리거로 차단 | `supabase/functions/`, 위 마이그레이션 |
| 6 | 모바일 결제 결과 유실 방지 | 복귀 시 `sessionStorage` 대신 URL의 `paymentId`로 서버에 확인. `portone-webhook`(서명 검증)이 사용자가 돌아오지 않아도 확정. 신청 내역에 "결제 확인" 버튼 추가 | `main.js`, `supabase/functions/portone-webhook/` |

## 2. 테스트 (운영 DB·PortOne 접속 없음)

```bash
bash tests/run-all.sh
```

- `tests/db/run.sh`: 로컬 임시 PostgreSQL에 "수정 전" 상태(ChatGPT 검수 결과 재현)를 만들고, 취약점 재현을 확인한 뒤 마이그레이션 적용(2회, 멱등성 확인) 후 검증
- `tests/functions/portone.test.ts`: PortOne 조회·판정·웹훅 서명(Standard Webhooks) 단위 테스트
- `tests/browser/regression.test.mjs`: 가짜 Supabase·PortOne으로 화면이 보내는 요청 검증(Playwright)

## 3. 운영 적용 순서 (대표 승인 후에만)

순서를 지켜야 한다. 화면을 먼저 배포하면 `price_amount` 칸과 `create_payment_intent` 함수가 없어서 견적 제출과 결제가 실패한다.

1. **운영 DB 백업** (Supabase 대시보드 > Database > Backups)
2. 적용 전 점검 쿼리 실행. `profiles` 컬럼 목록, 기존 트리거, `work_requests`/`offers`의 `id` 타입이 uuid인지 확인
3. 마이그레이션 2개 적용 (`supabase db push` 또는 SQL Editor에서 순서대로)
4. Edge Function 비밀값 등록(저장소에 넣지 말 것): `PORTONE_API_SECRET`, `PORTONE_WEBHOOK_SECRET`, `PORTONE_STORE_ID`
5. 함수 배포: `payment-complete`, `portone-webhook` (`portone-webhook`은 `--no-verify-jwt`)
6. PortOne 콘솔에 웹훅 URL 등록: `https://<프로젝트>.supabase.co/functions/v1/portone-webhook` (테스트 채널)
7. 화면(`main.js`, `admin.html`) 배포
8. 테스트 채널 시나리오 시험: 정상 결제, 결제창 닫기, 모바일 리디렉트, 결제 후 창 닫기(웹훅 확정), 중복 클릭, 관리자 창립 멤버 저장, 일반 회원 가입·정보 수정

## 4. 확인 필요 (저장소 밖이라 검증하지 못한 것)

- **운영 `profiles` 컬럼**: 마이그레이션은 실제 컬럼 목록을 읽어 권한을 다시 주므로 컬럼 이름을 몰라도 동작한다. 다만 **앞으로 `profiles`에 컬럼을 추가하면 그 컬럼의 `GRANT INSERT/UPDATE`도 함께 추가해야 한다.**
- **기존 DB 트리거·함수**: `completed_count`를 자동으로 올리는 트리거가 `authenticated` 권한으로 돌고 있다면 막힌다. 그 경우 해당 함수를 `SECURITY DEFINER`로 바꾸거나 보호 목록에서 뺀다.
- **기존 견적**: 이미 제출된 견적에는 `price_amount`가 없다. 선택된 견적에 금액 숫자가 없으면 결제 시작이 거부된다. 운영 중인 건이 있으면 관리자가 SQL로 `price_amount`를 채워야 한다.
- **인력 지원 금액 기준(P7)**: 결제 금액은 "선택한 견적 금액의 합"이다. 인원×일수 기준으로 받을지는 사업 결정이 필요하다.
- **work_requests의 RLS**: 관리자 화면의 상태 변경이 RLS로 허용되어 있는지 확인 필요. 이번 트리거는 관리자를 통과시킨다.
- **계좌·전화번호 조회 범위(S4)**: 이번 범위가 아니다. `profiles` SELECT 정책은 바꾸지 않았다.
- **`amount_mismatch`·`duplicate_paid`·`needs_review` 결제**: 자동 환불하지 않는다. 관리자 확인 후 PortOne 콘솔에서 취소한다(취소·환불 기능은 다음 단계).

## 5. 되돌리기

마이그레이션 1을 되돌리면 권한 상승 취약점이 다시 열린다. 장애가 있으면 해당 기능만 고친다. 마이그레이션 2의 트리거만 끄려면:

```sql
drop trigger if exists trg_guard_work_request_status on public.work_requests;
drop trigger if exists trg_guard_offer_changes on public.offers;
```
