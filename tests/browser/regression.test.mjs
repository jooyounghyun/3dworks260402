// 화면 회귀 테스트 (Playwright + 가짜 Supabase/PortOne, 실제 서버·결제 없음)
// 실행: node --test tests/browser/
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { chromium } = require('playwright');
const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '../..');
const PROTECTED = ['is_admin', 'founding_member', 'completed_count'];
const PID = 'pay-0123456789abcdef0123456789abcdef';
const CUSTOMER = { user: { id: 'cust-1', user_metadata: {} }, access_token: 'x' };

let server, base, browser;

before(async () => {
  server = http.createServer((req, res) => {
    const u = new URL(req.url, 'http://x');
    const file = path.join(ROOT, decodeURIComponent(u.pathname === '/' ? '/index.html' : u.pathname));
    if (!file.startsWith(ROOT) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404); return res.end(); }
    const type = file.endsWith('.html') ? 'text/html' : file.endsWith('.js') ? 'text/javascript' : file.endsWith('.css') ? 'text/css' : 'application/octet-stream';
    res.writeHead(200, { 'Content-Type': type + '; charset=utf-8' });
    fs.createReadStream(file).pipe(res);
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  base = `http://127.0.0.1:${server.address().port}`;
  browser = await chromium.launch();
});

after(async () => {
  await browser?.close();
  server?.close();
});

// cfgSource: 브라우저 안에서 실행될 window.__fakeConfig 설정 코드(문자열)
async function openPage(urlPath, cfgSource) {
  const context = await browser.newContext();
  const page = await context.newPage();
  const dialogs = [];
  page.on('dialog', async (d) => { dialogs.push(d.message()); await d.accept(); });
  await context.route(/^https?:\/\/(?!127\.0\.0\.1)/, (route) => {
    const url = route.request().url();
    if (url.includes('supabase-js')) return route.fulfill({ contentType: 'text/javascript', body: fs.readFileSync(path.join(HERE, 'fake-supabase.js'), 'utf8') });
    if (url.includes('cdn.portone.io')) return route.fulfill({ contentType: 'text/javascript', body: fs.readFileSync(path.join(HERE, 'fake-portone.js'), 'utf8') });
    if (url.endsWith('.js')) return route.fulfill({ contentType: 'text/javascript', body: '' });
    return route.fulfill({ status: 204, body: '' });
  });
  await context.addInitScript(`window.__fakeConfig = (function(){ ${cfgSource} })() || {};`);
  await page.goto(base + urlPath);
  await page.waitForFunction(() => Array.isArray(window.__calls));
  return { page, dialogs, context };
}

const calls = (page) => page.evaluate(() => JSON.parse(JSON.stringify(window.__calls)));

test('[회귀] 휴대폰 회원가입: 정상 가입되고, 관리자 필드는 보내지 않는다', async () => {
  const { page, dialogs, context } = await openPage('/', `return { newUserId: 'new-user' };`);
  await page.click('#signupBtn');
  await page.click('#signupStep1 .type-btn[data-type="user"]');
  await page.click('#phoneSignupBtn');
  await page.fill('#verifyName', '홍길동');
  await page.click('.carrier-btn[data-value="SKT"]');
  await page.fill('#phoneNum', '01012345678');
  await page.click('#sendVerifyBtn');
  await page.waitForSelector('#verifyCodeGroup:not(.hidden)');
  await page.fill('#verifyCode', '123456');
  await page.click('#checkVerifyBtn');
  await page.waitForSelector('#signupStep3:not(.hidden)');
  await page.fill('#signupPw', 'secret123');
  await page.fill('#signupPwConfirm', 'secret123');
  await page.click('#signupForm button[type="submit"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'profiles' && c.op === 'insert'));
  const ins = (await calls(page)).find((c) => c.table === 'profiles' && c.op === 'insert');
  assert.equal(ins.payload.id, 'new-user');
  assert.equal(ins.payload.user_type, 'user');
  assert.equal(ins.payload.phone, '01012345678');
  for (const k of PROTECTED) assert.ok(!(k in ins.payload), `가입 요청에 ${k} 가 없어야 함`);
  assert.ok(dialogs.includes('회원가입이 완료되었습니다.'), dialogs.join(' | '));
  await context.close();
});

test('[회귀] 마이페이지 정보 저장: 저장되고, 관리자 필드는 보내지 않는다', async () => {
  const { page, dialogs, context } = await openPage('/', `
    const session = ${JSON.stringify(CUSTOMER)};
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.op === 'select' && q.single) return { data: { user_type: 'user', phone: '01012345678', address: '' }, error: null };
    }};`);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForFunction(() => document.getElementById('myPageModal') && !document.getElementById('myPageModal').classList.contains('hidden'));
  await page.evaluate(() => { document.getElementById('myPageAddress').value = '서울시 강남구'; document.getElementById('saveMyPageInfoBtn').click(); });
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'profiles' && c.op === 'update'));
  const upd = (await calls(page)).find((c) => c.table === 'profiles' && c.op === 'update');
  assert.deepEqual(upd.payload, { address: '서울시 강남구' });
  await page.waitForFunction(() => true);
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(dialogs.includes('저장되었습니다.'), dialogs.join(' | '));
  await context.close();
});

const PAY_CFG = `
  const session = ${JSON.stringify(CUSTOMER)};
  return {
    session,
    table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'user', phone: '01012345678' }, error: null };
      if (q.table === 'work_requests' && q.op === 'select' && !q.single)
        return { data: [{ id: 'req-1', request_type: 'demolition', status: 'payment_pending', created_at: '2026-12-16T00:00:00Z', payload: {} }], error: null };
      if (q.table === 'payments') return { data: [{ payment_id: '${PID}', status: 'ready' }], error: null };
    },
    rpc: (fn, args) => fn === 'create_payment_intent'
      ? { data: [{ payment_id: '${PID}', amount: 1100000, order_name: '3D해결사 공사 대금 (2건)',
                   breakdown: { service_kind: 'team', contract_total: 1100000, customer_fee: 0, customer_total: 1100000 } }], error: null }
      : { data: null, error: null },
    invoke: (name, body) => name === 'payment-complete' ? { data: { result: 'matched', message: 'ok' }, error: null } : { data: {}, error: null },
  };`;

test('[결제] PC 결제: 금액은 서버가 정하고, 확정은 서버(payment-complete)가 한다', async () => {
  const { page, dialogs, context } = await openPage('/', PAY_CFG);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '결제하기'));
  await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '결제하기').click());
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'function' && c.name === 'payment-complete'));
  const all = await calls(page);
  const rpc = all.find((c) => c.kind === 'rpc');
  assert.deepEqual(rpc, { kind: 'rpc', fn: 'create_payment_intent', args: { p_request_id: 'req-1' } });
  const req = await page.evaluate(() => window.__portoneRequests[0]);
  assert.equal(req.paymentId, PID, '서버가 발급한 paymentId 사용');
  assert.equal(req.totalAmount, 1100000, '서버가 계산한 금액 사용');
  const fn = all.find((c) => c.kind === 'function' && c.name === 'payment-complete');
  assert.deepEqual(fn.body, { paymentId: PID }, '브라우저는 paymentId 만 보냄(금액 안 보냄)');
  assert.ok(!all.some((c) => c.table === 'work_requests' && c.op === 'update'), '브라우저가 의뢰 상태를 직접 바꾸지 않음');
  assert.ok(!all.some((c) => c.table === 'offers' && c.op === 'select' && String(c.cols).includes('price')), '브라우저가 견적 가격으로 금액을 계산하지 않음');
  assert.ok(dialogs.some((d) => d.includes('공사대금 1,100,000원 (의뢰자 수수료 없음)') && d.includes('결제 금액 1,100,000원')), '결제 전 서버 금액 내역 안내');
  await page.waitForFunction(() => true);
  assert.ok(dialogs.some((d) => d.includes('매칭이 확정')), dialogs.join(' | '));
  await context.close();
});

test('[결제] 모바일 복귀: 브라우저 저장소가 비어 있어도 URL 의 paymentId 로 서버 확인', async () => {
  const { page, dialogs, context } = await openPage(`/?paymentId=${PID}&transactionType=PAYMENT&txId=tx-1`, PAY_CFG);
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'function' && c.name === 'payment-complete'));
  const fn = (await calls(page)).find((c) => c.kind === 'function' && c.name === 'payment-complete');
  assert.deepEqual(fn.body, { paymentId: PID });
  await page.waitForFunction(() => location.search === '');
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(dialogs.some((d) => d.includes('매칭이 확정')), dialogs.join(' | '));
  const stored = await page.evaluate(() => sessionStorage.length + localStorage.length);
  assert.equal(stored, 0);
  await context.close();
});

test('[결제] 모바일 복귀 실패(code 있음): 서버 확정 요청을 보내지 않는다', async () => {
  const { page, dialogs, context } = await openPage(`/?paymentId=${PID}&code=FAILURE_TYPE_PG&message=cancel`, PAY_CFG);
  await page.waitForFunction(() => location.search === '');
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(!(await calls(page)).some((c) => c.kind === 'function' && c.name === 'payment-complete'));
  assert.ok(dialogs.some((d) => d.includes('결제가 완료되지 않았습니다')));
  await context.close();
});

test('[결제] "결제 확인" 버튼: 확정 안 된 결제를 서버에 다시 확인', async () => {
  const { page, dialogs, context } = await openPage('/', PAY_CFG);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '결제 확인'));
  await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '결제 확인').click());
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'function' && c.name === 'payment-complete'));
  const fn = (await calls(page)).find((c) => c.kind === 'function' && c.name === 'payment-complete');
  assert.deepEqual(fn.body, { paymentId: PID });
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(dialogs.some((d) => d.includes('매칭이 확정')), dialogs.join(' | '));
  await context.close();
});

test('[결제] 결제 확인 실패 시 매칭됐다고 안내하지 않는다', async () => {
  const cfg = PAY_CFG.replace(`{ data: { result: 'matched', message: 'ok' }, error: null }`,
    `{ data: { result: 'amount_mismatch', message: '결제 금액이 주문 금액과 달라 확정하지 않았습니다.' }, error: null }`);
  const { page, dialogs, context } = await openPage(`/?paymentId=${PID}`, cfg);
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'function'));
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(dialogs.some((d) => d.includes('확정하지 않았습니다')), dialogs.join(' | '));
  assert.ok(!dialogs.some((d) => d.includes('매칭이 확정')));
  await context.close();
});

test('[견적] 업체 견적은 원 단위 숫자만 받고 price_amount 로 저장', async () => {
  const { page, dialogs, context } = await openPage('/', `
    const session = { user: { id: 'comp-1', user_metadata: {} }, access_token: 'x' };
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'company', specialties: ['demolition'], company_name: '테스트철거' }, error: null };
      if (q.table === 'work_requests' && q.op === 'select' && !q.single)
        return { data: [{ id: 'req-9', request_type: 'demolition', status: 'pending', created_at: '2026-12-16T00:00:00Z', payload: { fields: {}, selections: {} }, photo_urls: [] }], error: null };
    }};`);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForSelector('[data-submit-offer="req-9"]', { state: 'attached' });
  const submit = async (val) => page.evaluate((v) => {
    document.getElementById('offerPrice-req-9').value = v;
    document.querySelector('[data-submit-offer="req-9"]').click();
  }, val);
  await submit('85만원');
  await new Promise((r) => setTimeout(r, 100));
  await submit('500');
  await new Promise((r) => setTimeout(r, 100));
  assert.ok(!(await calls(page)).some((c) => c.table === 'offers' && c.op === 'insert'), '잘못된 금액은 전송하지 않음');
  assert.ok(dialogs.some((d) => d.includes('숫자로만')));
  assert.ok(dialogs.some((d) => d.includes('1,000원 이상')));
  await submit('850,000');
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'offers' && c.op === 'insert'));
  const ins = (await calls(page)).find((c) => c.table === 'offers' && c.op === 'insert');
  assert.equal(ins.payload.price_amount, 850000);
  assert.equal(ins.payload.price, '850,000원');
  await context.close();
});

test('[관리자] 창립 멤버 저장은 관리자 전용 RPC 로 보낸다', async () => {
  const { page, dialogs, context } = await openPage('/admin.html', `
    const session = { user: { id: 'admin-1', user_metadata: {} }, access_token: 'x' };
    return { session,
      table: (q) => {
        if (q.table === 'profiles' && q.single) return { data: { is_admin: true }, error: null };
        if (q.table === 'profiles' && q.op === 'select') return { data: [{ id: 'comp-1', company_name: '테스트철거', phone: '010', founding_member: false, created_at: '2026-12-16T00:00:00Z' }], error: null };
      },
      rpc: () => ({ data: { founding_member: true }, error: null }) };`);
  await page.click('[data-admin-tab="members"]');
  await page.waitForSelector('[data-save-founding="comp-1"]');
  await page.check('input[data-founding-id="comp-1"]');
  await page.click('[data-save-founding="comp-1"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'rpc'));
  const all = await calls(page);
  assert.deepEqual(all.find((c) => c.kind === 'rpc'), { kind: 'rpc', fn: 'admin_update_profile_flags', args: { p_target_id: 'comp-1', p_founding_member: true } });
  assert.ok(!all.some((c) => c.table === 'profiles' && c.op === 'update'), '직접 update 하지 않음');
  await new Promise((r) => setTimeout(r, 100));
  assert.ok(dialogs.includes('저장되었습니다.'));
  await context.close();
});

test('[결제] 개인 작업자 매칭: 결제 전 인건비·사업자 수수료 내역을 서버 값으로 안내', async () => {
  const cfg = PAY_CFG.replace(`{ data: [{ payment_id: '${PID}', amount: 1100000, order_name: '3D해결사 공사 대금 (2건)',
                   breakdown: { service_kind: 'team', contract_total: 1100000, customer_fee: 0, customer_total: 1100000 } }], error: null }`,
    `{ data: [{ payment_id: '${PID}', amount: 900000, order_name: '3D해결사 인력 매칭 (2명 · 3일)',
       breakdown: { service_kind: 'manpower', workers: 2, days: 3, labor_total: 840000, business_fee: 60000, customer_total: 900000 } }], error: null }`);
  assert.notEqual(cfg, PAY_CFG);
  const { page, dialogs, context } = await openPage('/', cfg);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '결제하기'));
  await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '결제하기').click());
  await page.waitForFunction(() => (window.__portoneRequests || []).length > 0);
  const d = dialogs.find((x) => x.includes('인건비'));
  assert.ok(d && d.includes('인건비 840,000원 (2명 × 3일)') && d.includes('사업자 수수료 60,000원 (1인 1일 10,000원)') && d.includes('결제 금액 900,000원'), d);
  assert.equal((await page.evaluate(() => window.__portoneRequests[0])).totalAmount, 900000);
  await context.close();
});

test('[관리자] 결제·정산 탭: 관리 작업은 관리자 RPC 로만, 지급 버튼은 비활성', async () => {
  const { page, dialogs, context } = await openPage('/admin.html', `
    const session = { user: { id: 'admin-1', user_metadata: {} }, access_token: 'x' };
    return { session,
      table: (q) => {
        if (q.table === 'profiles' && q.single) return { data: { is_admin: true }, error: null };
        if (q.table === 'payments') return { data: [{ id: 'p-uuid', payment_id: '${PID}', request_id: 'req-1', amount: 900000, status: 'paid', service_kind: 'manpower',
          breakdown: { service_kind: 'manpower', policy_version: 'v1-2026-12-16', workers: 2, days: 3, labor_total: 840000, business_fee: 60000, payee_fee_total: 84000 },
          created_at: '2026-12-16T00:00:00Z' }], error: null };
        if (q.table === 'work_requests') return { data: [{ id: 'req-1', request_type: 'manpower', status: 'matched' }], error: null };
        if (q.table === 'settlements') return { data: [{ id: 's1', payment_id: 'p-uuid', payee_id: 'w1', gross_amount: 450000, payee_fee: 45000, payout_amount: 405000, status: 'scheduled' }], error: null };
        if (q.table === 'profiles') return { data: [{ id: 'w1', phone: '01000000001' }], error: null };
      },
      rpc: () => ({ data: 'ok', error: null }) };`);
  page.on('dialog', () => {});
  await page.click('[data-admin-tab="payments"]');
  await page.waitForSelector('[data-pay-act="complete"]');
  const text = await page.locator('#paymentsList').innerText();
  assert.ok(text.includes('인건비 840,000원 + 사업자 수수료 60,000원 (2명 × 3일)'), text);
  assert.ok(text.includes('총액 450,000원 − 수수료 45,000원 = 405,000원'), text);
  assert.ok(await page.locator('#paymentsList button:has-text("지급(비활성)")').isDisabled(), '지급 버튼 비활성');
  await page.click('[data-pay-act="complete"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'rpc'));
  const rpc = (await calls(page)).find((c) => c.kind === 'rpc');
  assert.deepEqual(rpc, { kind: 'rpc', fn: 'admin_mark_work_completed', args: { p_request_id: 'req-1' } });
  assert.ok(!(await calls(page)).some((c) => ['payments', 'settlements', 'work_requests'].includes(c.table) && c.op !== 'select'), '테이블 직접 변경 없음');
  await context.close();
});
