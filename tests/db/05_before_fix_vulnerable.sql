-- 수정 전 상태에서 취약점이 실제로 재현되는지 확인(롤백되므로 데이터 남지 않음)
\ir 01_test_helpers.sql
begin;
insert into public.profiles (id, phone, user_type) values ('00000000-0000-0000-0000-00000000000e', '01099999999', 'user');
set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-00000000000e';
update public.profiles set is_admin = true where id = auth.uid();
select t.ok((select is_admin from public.profiles where id = auth.uid()),
            '[수정 전] 일반 회원이 자기 is_admin 을 true 로 바꿀 수 있음 (취약점 재현)');
rollback;
