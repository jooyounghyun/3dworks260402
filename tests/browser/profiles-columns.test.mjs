// 화면 코드가 profiles 에서 조회하는 컬럼이 운영 DB 의 실제 24개 컬럼 안에 있는지 정적 검사
// (운영 사전 점검 2026-12-21: completed_count 가 없어 조회 자체가 실패하던 문제 재발 방지)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('../../', import.meta.url));
const PROD_COLUMNS = new Set([
  'id', 'phone', 'user_type', 'company_name', 'business_reg_no', 'worker_types', 'address',
  'bank_name', 'bank_account_number', 'account_holder', 'intro', 'specialties', 'career_years',
  'certifications', 'portfolio_photos', 'service_area', 'age_range', 'equipment', 'is_foreign',
  'visa_type', 'founding_member', 'is_admin', 'created_at', 'deletion_requested_at',
]);

function profileSelects(src) {
  const out = [];
  // from('profiles') 뒤에 오는 첫 select('...')
  for (const m of src.matchAll(/from\('profiles'\)[\s\S]{0,200}?\.select\('([^']*)'\)/g)) out.push(m[1]);
  // admin.html 은 select(selectFields) 로 넘김
  for (const m of src.matchAll(/selectFields = [\s\S]*?;/g))
    for (const s of m[0].matchAll(/'([a-z_]+(?:, [a-z_]+)+)'/g)) out.push(s[1]);  // 컬럼 목록 문자열만
  return out;
}

for (const file of ['main.js', 'admin.html']) {
  test(`[스키마] ${file} 의 profiles 조회 컬럼은 모두 운영 DB 에 있음`, () => {
    const selects = profileSelects(readFileSync(ROOT + file, 'utf8'));
    assert.ok(selects.length > 3, 'profiles 조회문을 찾지 못함');
    const unknown = selects.flatMap((s) => s.split(',').map((c) => c.trim()).filter(Boolean))
      .filter((c) => c !== '*' && !PROD_COLUMNS.has(c));
    assert.deepEqual([...new Set(unknown)], []);
  });
}
