-- 테스트 도우미 (테스트 DB 전용)
create schema if not exists t;
grant usage on schema t to anon, authenticated, service_role;

-- sql 을 실행해 지정한 SQLSTATE 오류가 나는지 확인
create or replace function t.expect_error(p_sql text, p_code text, p_label text) returns void
language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlstate = p_code then
      raise notice 'PASS  %  (% %)', p_label, sqlstate, sqlerrm;
      return;
    end if;
    raise exception 'FAIL  %: 기대 오류 % / 실제 % (%)', p_label, p_code, sqlstate, sqlerrm;
  end;
  raise exception 'FAIL  %: 오류 % 가 나야 하는데 성공함', p_label, p_code;
end $$;

create or replace function t.ok(p_cond boolean, p_label text) returns void
language plpgsql as $$
begin
  if p_cond is distinct from true then
    raise exception 'FAIL  %', p_label;
  end if;
  raise notice 'PASS  %', p_label;
end $$;

create or replace function t.eq(p_actual anyelement, p_expected anyelement, p_label text) returns void
language plpgsql as $$
begin
  if p_actual is distinct from p_expected then
    raise exception 'FAIL  %: 기대 % / 실제 %', p_label, p_expected, p_actual;
  end if;
  raise notice 'PASS  %  (= %)', p_label, p_actual;
end $$;

grant execute on all functions in schema t to anon, authenticated, service_role;

-- 고정 테스트 사용자
insert into auth.users (id) values
  ('00000000-0000-0000-0000-00000000000a'),  -- 관리자
  ('00000000-0000-0000-0000-00000000000c'),  -- 의뢰인(고객)
  ('00000000-0000-0000-0000-000000000001'),  -- 업체 1
  ('00000000-0000-0000-0000-000000000002'),  -- 업체 2
  ('00000000-0000-0000-0000-000000000003'),  -- 업체 3
  ('00000000-0000-0000-0000-00000000000e'),  -- 공격자(일반 회원)
  ('00000000-0000-0000-0000-00000000000f')   -- 소셜 로그인 신규 회원
on conflict do nothing;

insert into public.profiles (id, phone, user_type, is_admin)
values ('00000000-0000-0000-0000-00000000000a', '01000000000', 'user', true)
on conflict (id) do nothing;
