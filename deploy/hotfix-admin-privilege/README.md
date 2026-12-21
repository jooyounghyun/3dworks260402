# 관리자 권한 상승 핫픽스: 운영 적용 절차

> **대표 승인 전에는 실행하지 않는다.** 운영 DB를 바꾸는 파일은 `02_apply_migration.sql`과 비상용 `04_rollback_emergency.sql` 두 개다. 나머지 SQL은 조회만 한다.

## 2026-12-21 운영 사전 점검 반영 (Issue #6)
- 운영 `profiles` 테이블은 **24개 컬럼**이다. `completed_count`는 없고, 탈퇴 신청용 `deletion_requested_at`이 있다.
- 핫픽스가 `completed_count`를 직접 참조하던 부분을 없앴다. 관리자 RPC는 `admin_update_profile_flags(대상, is_admin, founding_member)` 3개 인자로 바꿨다.
  - 컬럼을 임의로 추가하지 않았다. `completed_count`는 보호 목록에만 남겨 두었고, 나중에 컬럼이 생기면 자동으로 보호된다(테스트로 확인).
- 운영에서는 anon에게도 `is_admin` 쓰기 권한이 있었다. 핫픽스는 anon의 profiles 쓰기 권한을 전부 회수한다. 컬럼 단위로 따로 준 권한도 명시적으로 회수한다.
- 기존 SECURITY DEFINER 함수 `public.is_admin()`과 관리자 RLS 정책은 바꾸지 않는다. 새 함수 `current_user_is_admin()`은 이름이 겹치지 않는다(점검 J: 충돌 0).
- **운영 화면 버그 발견:** main 코드가 없는 컬럼 `completed_count`를 조회한다. 그 때문에 아래 화면이 지금 운영에서 실패하는 것으로 보인다. `admin.html.patch`와 `main.js.patch`로 함께 고친다.
  - 관리자 화면의 업체·작업자 회원 목록 (창립 멤버 저장 버튼도 이 목록 안에 있다)
  - 업체 상세 정보
  - 견적 업체 목록의 업체 정보
- 검증용 로컬 DB를 운영과 같은 24개 컬럼, 정책 6개, `is_admin()` 함수, anon·authenticated 쓰기 권한 상태로 다시 만들어 시험했다.

## 파일
| 파일 | 내용 | 운영 변경 |
|---|---|---|
| `01_precheck_readonly.sql` | A~J 점검 + K(`is_admin()` 본문) + L(24개 컬럼 일치 여부) | 없음 (조회만) |
| `02_apply_migration.sql` | `supabase/migrations/20261216000001_protect_profile_admin_fields.sql`과 동일 | **DB 변경** |
| `03_postcheck_readonly.sql` | 적용 직후 권한, 트리거, RPC, `is_admin()`, 관리자 목록 확인 | 없음 (조회만) |
| `04_rollback_emergency.sql` | 비상 되돌리기 (취약점이 다시 열림) | **DB 변경** |
| `admin.html.patch` | main용: 창립 멤버 저장을 RPC로 바꾸고, 없는 컬럼 조회를 제거 | **main 변경·배포** |
| `main.js.patch` | main용: 업체 상세와 견적 업체 목록에서 없는 컬럼 조회를 제거 | **main 변경·배포** |

## 대표 관리자 계정 확인 방법 (UUID 소유 확인)
1. Supabase 대시보드 → Authentication → Users에서 대표님이 로그인하는 계정(이메일 또는 휴대폰)을 찾아 **User UID**를 확인한다.
2. 사전 점검 A의 `id`와 같은지 비교한다.
3. 또는 SQL Editor에서 아래를 실행한다(조회만 함). 결과에 이메일·전화번호가 나오므로 **화면에서만 확인하고 Issue에는 올리지 않는다.**
   ```sql
   select u.id, u.email, u.phone, u.last_sign_in_at
     from auth.users u join public.profiles p on p.id = u.id
    where p.is_admin is true;
   ```
- 2026-12-21: 대표가 관리자 1명이 본인 계정임을 확인함.

## 적용 순서 (예상 20~30분, 이용자가 적은 시간대)
1. **백업:** `deploy/backup/README.md`대로 대표 PC에서 `backup.sh`를 실행한다. `결과: 백업 검증 통과`를 확인하고 요약을 Issue #6에 올린 뒤에만 다음 단계로 간다.
2. **사전 점검 재실행:** (2026-12-21 ChatGPT가 E·J·K·L 통과 확인. 적용 당일 다시 실행) `01_precheck_readonly.sql`의 A, E, F, J, K, L을 실행한다. 중단 조건:
   - A의 관리자가 대표 계정이 아니다.
   - L의 `missing`이나 `extra`가 비어 있지 않다.
   - J에 결과가 있다.
   - K가 예상과 다르다. `is_admin()`이 다른 동작을 하면 보고한다.
3. **DB 적용:** `02_apply_migration.sql` 전체를 한 번에 실행한다. 파일 안이 `begin … commit`으로 묶여 있어서, 오류가 나면 전체가 자동으로 취소된다.
4. **사후 확인:** `03_postcheck_readonly.sql`을 실행하고 기대값과 비교한다.
   - 1: 4행, 모두 false
   - 1-1: 0
   - 2: 모두 true
   - 3: 1행
   - 4: authenticated만 true
   - 5: 1행
   - 6: A와 같음
5. **화면 패치 배포:** `admin.html.patch`와 `main.js.patch`를 main에 반영하고 배포한다.
   - 3단계 직후에 하는 것이 좋다. 화면 패치는 DB 적용 전에 먼저 배포해도 안전하다. 없는 컬럼 조회만 빠지고, RPC가 생기기 전까지 창립 멤버 저장만 실패한다.
   - 배포 순서를 바꾸고 싶다면 5단계 → 3단계 순서도 가능하다.
6. **동작 확인 (운영 사이트):**
   - 일반 회원: 로그인 → 마이페이지 정보 저장 → 정상
   - 관리자 화면: 업체·작업자 회원 목록이 뜨고, 창립 멤버 저장이 된다
   - 업체 상세와 견적 업체 목록의 업체 정보가 표시된다
7. **결과 보고:** 2단계와 4단계 결과를 Issue #6에 올린다. 개인정보(전화번호, 이메일)는 빼고 올린다.

## 문제가 생기면
- 특정 컬럼 저장 오류(회원가입, 프로필, 탈퇴 신청): 해당 컬럼만 `grant insert (<컬럼>), update (<컬럼>) on public.profiles to authenticated;`로 연다. 이렇게 하면 취약점은 계속 막힌 상태로 유지된다.
- 전면 장애일 때만 대표 승인 후 `04_rollback_emergency.sql`을 실행한다. **취약점이 다시 열리므로** 원인을 고친 뒤 즉시 재적용한다.

## 검증 (운영 DB 접속 없음)
- `bash tests/db/hotfix_package.sh`: 운영 재현 DB에서 사전 점검 → 적용 → 사후 확인 → 회귀 43개 → 되돌리기 → 재적용 → `completed_count` 추가 시 자동 보호
- `MIGRATION_GLOB='20261216000001*' TEST_GLOB='10_*' bash tests/db/run.sh`: 핫픽스만 적용한 상태의 권한·회귀 테스트
- `node --test tests/browser/profiles-columns.test.mjs`: 화면 코드가 조회하는 컬럼이 운영 24개 컬럼 안에 있는지 확인. main에서는 실패하고, 패치 후 통과한다.
- main + 두 패치 상태의 브라우저 테스트: 회원가입, 마이페이지 저장, 창립 멤버 저장 통과
