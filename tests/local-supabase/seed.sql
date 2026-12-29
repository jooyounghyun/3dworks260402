-- 로컬 격리 테스트 전용 초기값 (가짜 값만. 운영 데이터·회원정보·키 없음)
create table if not exists public.zz_test_environment_marker(note text);
alter table public.zz_test_environment_marker enable row level security;
revoke all on public.zz_test_environment_marker from anon, authenticated;
insert into public.zz_test_environment_marker values ('test project:local');
update public.app_settings set value = '"test"' where key = 'payment_environment';
update public.app_settings set value = '{"store_id":"store-00000000-0000-0000-0000-00000000loca","channel_key":"channel-key-00000000-0000-0000-0000-00000000loca","pg_provider":"INICIS_V2"}'
 where key = 'payment_channel';
update public.app_settings set value = '["CARD","TRANSFER","VIRTUAL_ACCOUNT"]' where key = 'payment_methods_enabled';
