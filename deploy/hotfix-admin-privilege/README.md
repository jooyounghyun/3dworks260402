# 관리자 권한 상승 핫픽스: 운영 적용 절차

> **대표 승인 전에는 실행하지 않는다.** 이 폴더의 SQL은 운영 DB를 바꾸는 `02_apply_migration.sql`과 비상용 `04_rollback_emergency.sql`, 읽기 전용 점검 SQL로 이루어져 있다.

## 왜 따로 적용하나
- 지금 운영 DB는 로그인한 누구나 자기 `profiles.is_admin`을 `true`로 바꿀 수 있는 상태다(ChatGPT DB 메타데이터 검수, Issue #6).
- 결제·정산 작업(마이그레이션 2, 3)은 PG 계약과 정책 결정을 기다려야 한다. 권한 수정은 기다릴 이유가 없어서 **분리해 먼저 적용**한다.
- 운영 화면(main `09bd676`) 가운데 이 수정의 영향을 받는 곳은 **관리자 화면의 "창립 멤버 저장" 1곳**뿐이다. `admin.html.patch`로 고친다. 회원가입, 소셜 첫 로그인, 마이페이지 정보·계좌 저장, 회원 유형 전환은 그대로 동작한다(테스트 확인).

## 파일
| 파일 | 내용 | 운영 DB 변경 |
|---|---|---|
| `01_precheck_readonly.sql` | 현재 관리자 목록, 컬럼·권한·정책·트리거, 충돌 객체 확인 | 없음 (조회만) |
| `02_apply_migration.sql` | `supabase/migrations/20261216000001_protect_profile_admin_fields.sql`과 동일 | **있음** |
| `03_postcheck_readonly.sql` | 적용 직후 권한·트리거·관리자 목록 확인 | 없음 (조회만) |
| `04_rollback_emergency.sql` | 비상 되돌리기 (취약점이 다시 열림) | **있음** |
| `admin.html.patch` | main의 `admin.html`에 적용하는 최소 패치 (창립 멤버 저장 → 관리자 RPC) | — |

## 절차 (예상 소요 20~30분, 사용자 적은 시간대)
1. **백업:** `docs/launch-readiness.md`의 4장 절차대로 대표가 직접 진행한다. 백업 파일 확인 전에는 다음 단계로 가지 않는다.
2. **사전 점검:** SQL Editor에서 `01_precheck_readonly.sql`을 블록별로 실행하고 결과를 Issue #6에 올린다.
   - A(관리자 목록)에 **모르는 계정이 있으면 중단**한다. 이미 악용됐을 수 있으므로 대표가 확인한 뒤 진행한다.
   - E가 3행이 아니거나, H·I·J에 예상하지 못한 항목이 있으면 중단하고 보고한다.
3. **적용:** `02_apply_migration.sql` 전체를 한 번에 실행한다(파일 안에서 `begin … commit`). 오류가 나면 자동으로 전체 취소된다.
4. **사후 확인:** `03_postcheck_readonly.sql`을 실행한다. 1번은 전부 false, 2번은 전부 true, 3번은 1행, 4번은 authenticated만 true, 5번은 2단계 A와 같아야 한다.
5. **화면 확인:** 운영 사이트에서 일반 회원 로그인 → 마이페이지 정보 저장 → 정상인지 확인한다.
6. **관리자 화면 패치:** `admin.html.patch`를 main에 반영해 배포한다. **main 변경과 배포는 별도 승인이 필요하다.** 3단계와 6단계 사이에는 관리자 화면의 창립 멤버 저장만 실패한다. 그 밖의 기능은 영향이 없다.
7. **결과 보고:** Issue #6에 2·4단계 결과를 올린다.

## 문제가 생기면
- 회원가입·프로필 저장 오류: 오류 메시지의 컬럼만 `grant insert (<컬럼>), update (<컬럼>) on public.profiles to authenticated;`로 열어서 해결한다(취약점은 계속 막힌 상태).
- 전면 장애이면 대표 승인 후 `04_rollback_emergency.sql`을 실행한다. **취약점이 다시 열리므로** 원인을 고친 뒤 바로 재적용한다.

## 검증 (운영 DB 접속 없음)
- `bash tests/db/hotfix_package.sh`: 로컬 임시 DB에서 01 → 02 → 03 → 회귀 테스트 40개 → 04 → 02 재적용
- `MIGRATION_GLOB='20261216000001*' TEST_GLOB='10_*' bash tests/db/run.sh`: 핫픽스만 적용한 상태의 권한·회귀 테스트
- main + `admin.html.patch` 상태의 브라우저 테스트: 회원가입, 마이페이지 저장, 창립 멤버 저장 통과
