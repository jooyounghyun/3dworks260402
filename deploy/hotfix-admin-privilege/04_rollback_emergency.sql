-- =====================================================================
-- [비상용] 관리자 권한 상승 핫픽스 되돌리기
-- ⚠️ 실행하면 "일반 회원이 스스로 관리자가 되는" 취약점이 다시 열린다.
--    회원가입·프로필 저장이 전면 장애일 때만, 대표 승인 후 실행. 원인 수정 후 즉시 재적용.
--    가능하면 전체 되돌리기 대신, 장애 원인 컬럼에 GRANT 만 추가하는 방식으로 해결할 것:
--      grant insert (<컬럼>), update (<컬럼>) on public.profiles to authenticated;
-- 감사 로그 테이블(admin_audit_log)은 기록 보존을 위해 지우지 않는다.
-- =====================================================================
begin;
drop trigger if exists trg_guard_profile_protected_columns on public.profiles;
grant insert, update on public.profiles to authenticated;   -- 적용 전 상태(테이블 단위 권한)로 복귀
-- anon 쓰기 권한은 화면 기능에 필요 없으므로 되돌리지 않음(적용 전에는 anon 도 쓰기 권한이 있었음)
revoke execute on function public.admin_update_profile_flags(uuid, boolean, boolean) from authenticated;
commit;
-- 화면은 main 의 admin.html (직접 update) 로 되돌려야 창립 멤버 저장이 다시 동작함
