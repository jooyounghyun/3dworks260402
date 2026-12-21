# 운영 DB + Storage 백업 (대표 PC에서 실행)

관리자 권한 핫픽스를 운영 DB에 적용하기 **전에** 실행한다. 이 스크립트는 운영 DB를 **읽기만** 한다.

## 왜 대표 PC에서 하나
- Supabase Free 요금제는 자동 백업이 없다(2026-12-21 확인).
- 백업 파일에는 회원 전화번호, 계좌, 로그인 정보가 들어 있다. 그래서 오프라인(대표 PC와 외장 저장장치)에만 보관한다. GitHub, 클라우드 드라이브, 채팅에는 올리지 않는다.
- DB 비밀번호와 service_role 키는 대표 PC에서 입력만 하고, 파일로 저장하지 않는다. Claude와 ChatGPT에게도 전달하지 않는다.

## 준비 (처음 한 번)
| 운영체제 | 설치 |
|---|---|
| Windows | 1) [Git for Windows](https://git-scm.com/download/win) 설치 (Git Bash 포함) 2) [PostgreSQL 17 설치 프로그램](https://www.enterprisedb.com/downloads/postgres-postgresql-downloads)에서 **Command Line Tools만** 선택해 설치 3) Git Bash에서 `export PATH="/c/Program Files/PostgreSQL/17/bin:$PATH"` |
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

## 스크립트가 확인하는 것
- DB 덤프 1개 파일: public, auth(회원 로그인), storage 스키마의 구조와 데이터
- 운영 DB 건수와 덤프 안 건수가 표마다 같은지
- Storage 사진을 모두 내려받았는지, 파일 크기가 같은지
- 모든 파일의 SHA-256 체크섬(`SHA256SUMS`)

하나라도 어긋나면 `백업 검증 실패 — 운영 적용 중단`이 나온다. 이때는 핫픽스를 적용하지 않는다.

## 끝난 뒤
1. 만들어진 `3dworks-backup-날짜` 폴더 전체를 암호화 압축한다(예: 7-Zip AES-256). 압축 파일을 PC와 외장 저장장치, 두 곳에 보관한다.
2. **`backup-summary.txt`의 내용만** Issue #6에 올린다. 건수와 크기만 있고 개인정보는 없다.
3. 그 후 핫픽스 적용(`deploy/hotfix-admin-privilege/README.md` 3~4단계)을 진행한다.

## 복구 방법 (필요할 때만)
- **이번 핫픽스로 생긴 문제:** 데이터는 바뀌지 않는다(권한, 트리거, 함수만 바뀐다). 먼저 `04_rollback_emergency.sql`로 되돌린다.
- **데이터 손실:** 새 Supabase 프로젝트를 만들고 `pg_restore --no-owner -d "<새 프로젝트 연결 문자열>" db-….dump`로 복원한다. 사진은 Storage에 같은 경로로 다시 올린다. 운영 프로젝트에 직접 덮어쓰지 않는다.
- 로컬 검증: `tests/db/backup_script.sh`는 이 스크립트로 만든 덤프를 새 DB에 복원해, 표마다 건수가 같고 줄바꿈이 든 데이터도 보존되는지 확인한다.
