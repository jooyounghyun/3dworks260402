# 운영 DB + Storage 백업 (대표 PC에서 실행)

관리자 권한 핫픽스를 운영 DB에 적용하기 **전에** 실행한다. 이 스크립트는 운영 DB를 **읽기만** 한다.

## 왜 대표 PC에서 하나
- Supabase Free 요금제는 자동 백업이 없다(2026-12-21 확인).
- 백업 파일에는 회원 전화번호, 계좌, 로그인 정보가 들어 있다. 그래서 오프라인(대표 PC와 외장 저장장치)에만 보관한다. GitHub, 클라우드 드라이브, 채팅에는 올리지 않는다.
- DB 비밀번호와 service_role 키는 대표 PC에서 입력만 하고, 파일로 저장하지 않는다. Claude와 ChatGPT에게도 전달하지 않는다.

## 준비 (처음 한 번)
| 운영체제 | 설치 |
|---|---|
| Windows | MSYS2 **UCRT64**(PostgreSQL 패키지 포함)도 된다. 또는 1) [Git for Windows](https://git-scm.com/download/win) 설치 (Git Bash 포함) 2) [PostgreSQL 17 설치 프로그램](https://www.enterprisedb.com/downloads/postgres-postgresql-downloads)에서 **Command Line Tools만** 선택해 설치 3) Git Bash에서 `export PATH="/c/Program Files/PostgreSQL/17/bin:$PATH"` |
| Mac | `brew install libpq` 후 `export PATH="$(brew --prefix libpq)/bin:$PATH"` |

`pg_dump --version` 실행 결과가 17 이상이면 된다. 버전 오류가 나면 Supabase DB 버전과 같거나 더 높은 버전을 설치한다.

## 실행 (약 5분)
1. Supabase 대시보드에서 아래 두 가지를 확인한다.
   - 상단 **Connect** → **Session pooler**의 연결 문자열. `[YOUR-PASSWORD]` 자리에 DB 비밀번호를 넣는다. 비밀번호를 모르면 Project Settings → Database에서 재설정할 수 있다.
   - **Project Settings → API Keys**의 프로젝트 주소(`https://….supabase.co`)와 `service_role`(secret) 키
2. 이 저장소의 `deploy/backup/backup.sh`를 PC에 내려받는다. 저장할 폴더에서 Git Bash(Mac은 터미널)를 열고 다음을 실행한다.
   ```bash
   bash backup.sh
   ```
3. 질문이 나오면 연결 문자열, 프로젝트 주소, service_role 키를 붙여넣는다. 비밀값은 화면에 보이지 않는다.
4. 마지막 줄에 **`결과: 백업 검증 통과`**가 나와야 한다.

## Windows UCRT64 실행 명령 (2026-12-25b 버전)
기존 백업 폴더가 있는 곳에서 UCRT64 터미널을 열고 아래를 순서대로 실행한다.

1. 기존(검증 실패) 백업 폴더를 지우지 않고 이름만 바꿔 보존한다.
   ```bash
   for d in 3dworks-backup-*; do case "$d" in *-검증실패) ;; *) mv "$d" "$d-검증실패" ;; esac; done
   ```
2. 최신 스크립트를 받는다.
   ```bash
   curl -fsSL -o backup.sh https://raw.githubusercontent.com/jooyounghyun/3dworks260402/claude/awesome-hamilton-eauxis/deploy/backup/backup.sh
   ```
3. 버전을 확인한다. `2026-12-25b`가 보여야 한다.
   ```bash
   grep -m1 SCRIPT_VERSION backup.sh
   ```
4. 진단을 실행한다. 읽기만 하고 백업 파일은 만들지 않는다.
   ```bash
   bash backup.sh --diagnose
   ```
5. 백업을 실행한다.
   ```bash
   bash backup.sh
   ```

## 스크립트가 확인하는 것 (하나라도 어긋나면 실패)
1. 덤프 목차에 표마다 데이터 항목이 있는지 확인한다.
2. 표마다 운영 DB 건수와 덤프 건수가 같은지 확인한다.
3. 표마다 운영 DB 데이터 전체의 **SHA-256 해시**가 덤프 데이터의 해시와 같은지 확인한다. 값 하나만 달라도 실패한다.
4. 사진마다 받은 파일 크기가 Storage에 기록된 크기와 같은지 확인하고, 한 번에 올린 파일은 **MD5**도 Storage 기록(eTag)과 같은지 확인한다.
5. 모든 파일의 SHA-256 체크섬을 `SHA256SUMS`에 남긴다.

실패하면 `백업 검증 실패 — 운영 적용 중단`이 나온다. 이때는 핫픽스를 적용하지 않는다. 백업하는 동안 회원 가입처럼 데이터가 바뀌어도 불일치가 날 수 있다. 그런 경우에는 이용자가 적은 시간에 다시 실행한다.

### Windows 실행 결과 수정 (2026-12-21)
Windows용 psql과 pg_restore는 줄 끝에 CR(`\r`)을 붙여 출력한다. 첫 버전은 이 CR 때문에 아래 문제가 생겼다.
- 표 이름과 건수 출력 순서가 깨졌다.
- 덤프 검증이 모두 실패했다.
- 사진 크기 비교가 모두 실패했다(예: `11\r`과 `11`).

지금 버전은 모든 출력에서 CR을 제거한다. 검증도 완화하지 않고 오히려 강화했다. 건수 비교에 내용 해시 비교를 더했고, 사진은 크기 비교에 MD5 대조를 더했다. 이 수정은 다음과 같이 시험했다.
- Windows 출력 방식(CRLF)을 흉내 낸 환경과 Linux 환경 모두에서 통과했다.
- 아래 경우를 모두 실패로 잡는지 확인했다.
  - 덤프에서 행 하나가 빠진 경우
  - 값 하나만 바뀐 경우
  - 크기는 같고 내용만 다른 사진
  - 잘못된 키

### Windows 진단 오류 수정 (2026-12-25b)
- **증상:** 진단에서 storage.objects를 조회할 때 `invalid byte sequence for encoding "UTF8": 0xb0` 오류가 났는데도, 진단이 정상으로 끝났다.
- **원인:** Windows 네이티브 psql은 명령줄 인자를 ANSI 코드페이지(한국어 Windows는 CP949)로 받는다. 진단 SQL 안에 있던 한글 문구 "개"가 CP949 바이트 `B0 B3`으로 바뀌었다. 스크립트가 `PGCLIENTENCODING=UTF8`로 UTF-8이라고 선언해 두었기 때문에, 서버가 이 바이트를 잘못된 UTF-8로 거부했다.
- **수정 1 (인자):** psql에 넘기는 SQL과 연결 문자열은 ASCII만 쓴다. 한글 설명은 bash 쪽에서 붙인다. ASCII가 아닌 인자는 실행 전에 막는다.
- **수정 2 (출력):** 출력은 그대로 UTF-8로 받는다. 파이프로 받는 출력은 코드페이지 변환을 거치지 않는다.
- **수정 3 (사진 저장):** 사진 저장 경로는 curl에 넘기지 않고 bash 리다이렉트로 저장한다. 한글 경로도 문제없다.
- **수정 4 (오류 검출):** 진단의 모든 SQL 단계에서 오류를 검사한다. 하나라도 실패하면 `진단 결과: 실패`와 종료 코드 2로 끝난다. 본 백업에서도 표 목록이나 Storage 목록 조회 오류가 나면 바로 "운영 적용 중단"으로 끝난다. 목록 줄 수와 건수가 다를 때도 같다.
- **시험:**
  - CP949 인자 변환을 흉내 내 이전 버전을 돌리면 같은 `0xb0` 오류가 재현된다.
  - 수정본은 Linux, CRLF, CP949 세 환경 모두에서 진단·백업·복원 검증을 통과했다.

### 기존 백업 폴더
- 스크립트는 날짜·시간이 붙은 **새 폴더**를 만든다. 이미 내용이 있는 폴더를 지정하면 아무것도 건드리지 않고 중단한다.
- 첫 실행에서 만든 폴더는 **검증되지 않은 백업**이다. 지우지 말고 이름에 `-검증실패`를 붙여 따로 보관한다. 새 실행에서 검증을 통과한 백업을 기준으로 삼는다.

## 끝난 뒤
1. 만들어진 `3dworks-backup-날짜` 폴더 전체를 암호화 압축한다(예: 7-Zip AES-256). 압축 파일을 PC와 외장 저장장치, 두 곳에 보관한다.
2. **`backup-summary.txt`의 내용만** Issue #6에 올린다. 건수와 크기만 있고 개인정보는 없다.
3. 그 후 핫픽스 적용(`deploy/hotfix-admin-privilege/README.md` 3~4단계)을 진행한다.

## 복구 방법 (필요할 때만)
- **이번 핫픽스로 생긴 문제:** 데이터는 바뀌지 않는다(권한, 트리거, 함수만 바뀐다). 먼저 `04_rollback_emergency.sql`로 되돌린다.
- **데이터 손실:** 새 Supabase 프로젝트를 만들고 `pg_restore --no-owner -d "<새 프로젝트 연결 문자열>" db-….dump`로 복원한다. 사진은 Storage에 같은 경로로 다시 올린다. 운영 프로젝트에 직접 덮어쓰지 않는다.
- 로컬 검증: `tests/db/backup_script.sh`는 이 스크립트로 만든 덤프를 새 DB에 복원해, 표마다 건수가 같고 줄바꿈이 든 데이터도 보존되는지 확인한다.
