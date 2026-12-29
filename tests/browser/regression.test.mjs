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
  const context = await browser.newContext(process.env.SCREENSHOT_DIR ? { deviceScaleFactor: 2 } : {});
  const page = await context.newPage();
  const dialogs = [];
  page.on('dialog', async (d) => { dialogs.push(d.message()); await d.accept(); });
  if (process.env.DEBUG_PAGE) page.on('pageerror', (e) => console.log('PAGEERR', e.message));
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
    rpc: (fn, args) => fn === 'payment_public_config'
      ? { data: { enabled: true, environment: 'test', live: false, store_id: 'store-fixture', channel_key: 'channel-key-fixture', methods: ['CARD'], virtual_account_valid_hours: 24 }, error: null }
      : fn === 'create_payment_intent'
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
  const rpc = all.find((c) => c.kind === 'rpc' && c.fn === 'create_payment_intent');
  assert.deepEqual(rpc, { kind: 'rpc', fn: 'create_payment_intent', args: { p_request_id: 'req-1', p_pay_method: 'CARD' } });
  const req = await page.evaluate(() => window.__portoneRequests[0]);
  assert.equal(req.storeId, 'store-fixture', '상점 ID 는 서버 설정 값');
  assert.equal(req.channelKey, 'channel-key-fixture', '채널 키는 서버 설정 값(window 전역 값 사용 안 함)');
  assert.ok(dialogs.some((d) => d.includes('[테스트 결제]')), '테스트 환경임을 결제 전에 안내');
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

test('[결제수단] 서버가 허용한 수단만 표시, 가상계좌 선택 시 서버에 수단 전달·발급은 결제 완료로 안내 안 함', async () => {
  const cfg = PAY_CFG.replace("methods: ['CARD']", "methods: ['CARD', 'VIRTUAL_ACCOUNT']")
    .replace("name === 'payment-complete' ? { data: { result: 'matched', message: 'ok' }, error: null }",
             "name === 'payment-complete' ? { data: { result: 'issued', message: '가상계좌가 발급되었습니다. 입금 기한 안에 입금하시면 확인 후 매칭이 확정됩니다.', deposit: { bank: 'SHINHAN', accountNumber: '56211100000000', remitteeName: '테스트상점', expiredAt: '2026-12-29T14:59:59Z' } }, error: null }");
  const { page, dialogs, context } = await openPage('/', cfg);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '결제하기'));
  await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '결제하기').click());
  await page.waitForSelector('#payMethodChooser');
  const labels = await page.$$eval('#payMethodChooser [data-pay-method]', (bs) => bs.map((b) => b.innerText));
  assert.deepEqual(labels, ['카드', '가상계좌(무통장 입금)', '취소'], '허용 수단(카드·가상계좌)만 표시, 계좌이체는 미허용');
  await page.click('#payMethodChooser [data-pay-method="VIRTUAL_ACCOUNT"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'function' && c.name === 'payment-complete'));
  const all = await calls(page);
  assert.deepEqual(all.find((c) => c.kind === 'rpc' && c.fn === 'create_payment_intent').args, { p_request_id: 'req-1', p_pay_method: 'VIRTUAL_ACCOUNT' });
  const req = await page.evaluate(() => window.__portoneRequests[0]);
  assert.equal(req.payMethod, 'VIRTUAL_ACCOUNT');
  assert.deepEqual(req.virtualAccount, { accountExpiry: { validHours: 24 } });
  assert.ok(dialogs.some((d) => d.includes('입금이 확인되어야 매칭이 확정')), '결제 전 가상계좌 안내');
  await page.waitForFunction(() => true);
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(dialogs.some((d) => d.includes('가상계좌가 발급')), dialogs.join(' | '));
  assert.ok(!dialogs.some((d) => d.includes('매칭이 확정되었습니다')), '가상계좌 발급을 결제 완료로 안내하지 않음');
  assert.ok(dialogs.some((d) => d.includes('계좌: 56211100000000') && d.includes('입금 기한') && d.includes('기한이 지난 입금은 자동 매칭되지 않고')), '입금 안내(은행·계좌·기한·늦은 입금 안내) 표시');
  assert.equal(await page.evaluate(() => JSON.stringify(localStorage).includes('56211100000000') || JSON.stringify(sessionStorage).includes('56211100000000')), false, '계좌번호를 브라우저에 저장하지 않음');
  await context.close();
});

for (const [label, cfgResult] of [
  ['서버 설정 조회 오류', "{ data: null, error: { message: 'network' } }"],
  ['결제 환경 disabled(운영 기본값)', "{ data: { enabled: false, environment: 'disabled', live: false, store_id: null, channel_key: null, methods: ['CARD'] }, error: null }"],
  ['채널 키 누락', "{ data: { enabled: true, environment: 'test', store_id: 'store-fixture', channel_key: null, methods: ['CARD'] }, error: null }"],
  ['허용 수단 없음', "{ data: { enabled: true, environment: 'test', store_id: 'store-fixture', channel_key: 'channel-key-fixture', methods: [] }, error: null }"],
]) {
  test(`[결제 fail-closed] ${label}: 카드 기본값으로 넘어가지 않고 결제 시작 안 함`, async () => {
    const cfg = PAY_CFG.replace(/fn === 'payment_public_config'\n      \? \{[^\n]*\n/, `fn === 'payment_public_config'\n      ? ${cfgResult}\n`);
    assert.notEqual(cfg, PAY_CFG);
    const { page, dialogs, context } = await openPage('/', cfg);
    await page.waitForSelector('#myPageBtn');
    await page.click('#myPageBtn');
    await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '결제하기'));
    await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '결제하기').click());
    await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'rpc' && c.fn === 'payment_public_config'));
    await new Promise((r) => setTimeout(r, 200));
    const all = await calls(page);
    assert.ok(!all.some((c) => c.kind === 'rpc' && c.fn === 'create_payment_intent'), '결제 준비 호출 안 함');
    assert.equal(await page.evaluate(() => (window.__portoneRequests || []).length), 0, '결제창 안 띄움');
    assert.ok(dialogs.some((d) => d.includes('온라인 결제를 진행할 수 없습니다')), dialogs.join(' | '));
    await context.close();
  });
}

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
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'rpc' && c.fn === 'admin_update_profile_flags'));
  const all = await calls(page);
  assert.deepEqual(all.find((c) => c.kind === 'rpc' && c.fn === 'admin_update_profile_flags'), { kind: 'rpc', fn: 'admin_update_profile_flags', args: { p_target_id: 'comp-1', p_founding_member: true } });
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
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'rpc' && c.fn === 'admin_mark_work_completed'));
  const rpc = (await calls(page)).find((c) => c.kind === 'rpc' && c.fn === 'admin_mark_work_completed');
  assert.deepEqual(rpc, { kind: 'rpc', fn: 'admin_mark_work_completed', args: { p_request_id: 'req-1' } });
  assert.ok(!(await calls(page)).some((c) => ['payments', 'settlements', 'work_requests'].includes(c.table) && c.op !== 'select'), '테이블 직접 변경 없음');
  await context.close();
});

test('[관리자·검수 P1] 확인 필요 목록에 상태와 별개의 확인 표시 포함, 확인 완료는 메모와 함께 관리자 RPC', async () => {
  const { page, context } = await openPage('/admin.html', `
    const session = { user: { id: 'admin-1', user_metadata: {} }, access_token: 'x' };
    return { session,
      table: (q) => {
        if (q.table === 'profiles' && q.single) return { data: { is_admin: true }, error: null };
        if (q.table === 'payments') return { data: [{ id: 'p-flag', payment_id: '${PID}', request_id: 'req-1', amount: 300000, status: 'paid', breakdown: {},
          review_flagged_at: '2026-12-29T00:00:00Z', review_reason: 'cancellation: full cancellation but cancelled total 100000 is below paid 300000',
          created_at: '2026-12-29T00:00:00Z', is_test: true }], error: null };
        if (q.table === 'work_requests') return { data: [{ id: 'req-1', request_type: 'waste', status: 'matched' }], error: null };
        if (q.table === 'settlements' || q.table === 'profiles') return { data: [], error: null };
      },
      rpc: () => ({ data: null, error: null }) };`);
  await page.evaluate(() => { window.prompt = () => 'PortOne 콘솔에서 취소 금액 확인'; });
  await page.click('[data-admin-tab="payments"]');
  await page.click('#paymentFilterRow [data-pay-status="review"]');
  await page.waitForSelector('.review-flag');
  const q = (await calls(page)).filter((c) => c.table === 'payments').pop();
  assert.ok(q.filters.some((f) => f[0] === 'or' && f[1].includes('review_flagged_at.not.is.null') && f[1].includes('needs_review')), JSON.stringify(q.filters));
  assert.ok((await page.locator('#paymentsList').innerText()).includes('확인 필요: cancellation: full cancellation'));
  await page.click('[data-pay-act="clear-review"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'admin_clear_payment_review'));
  assert.deepEqual((await calls(page)).find((c) => c.fn === 'admin_clear_payment_review').args, { p_payment: 'p-flag', p_note: 'PortOne 콘솔에서 취소 금액 확인' });
  await context.close();
});

// ---------------- 운영 센터 (REV-003) ----------------
const ADMIN_BASE = `
  const session = { user: { id: 'admin-1', user_metadata: {} }, access_token: 'x' };
  const profile = (q) => (q.table === 'profiles' && q.single) ? { data: { is_admin: true }, error: null } : undefined;`;
const SHOT_DIR = process.env.SCREENSHOT_DIR || '';

test('[운영센터] 서버에 집계 기능이 없으면 탭을 숨긴다(운영 노출 방지)', async () => {
  const { page, context } = await openPage('/admin.html', ADMIN_BASE + `
    return { session, table: profile,
      rpc: (fn) => fn === 'admin_dashboard_summary' ? { data: null, error: { code: 'PGRST202', message: 'not found' } } : { data: null, error: null } };`);
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'rpc' && c.fn === 'admin_dashboard_summary'));
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(await page.locator('#opsTabBtn').isVisible(), false);
  await context.close();
});

test('[운영센터] 실제 집계만 표시, 미연동은 0 대신 "미연동", 환불 검토·알림 재시도·채팅 열람 목적 기록', async () => {
  const { page, dialogs, context } = await openPage('/admin.html', ADMIN_BASE + `
    const summary = {
      requests: { total: 42, no_response_30m: 3, avg_first_response_min: 18.5, by_status: {}, by_type: {} },
      offers: 97,
      payments: { live_enabled: false, live_paid_count: 0, gross_volume: 0, refunded: 0, fee_revenue: 0, needs_review: 1, virtual_account_waiting: 2, test_payment_count: 5 },
      settlements: { scheduled: 1350000, ready: 0, on_hold: 1, paid_out: 0, payouts_enabled: false },
      refund_requests_open: 1, notifications: { pending: 2, failed: 1, dead: 0 }, chat_reports_open: 0 };
    const reqs = [
      { id: 'aaaaaaaa-0000-0000-0000-000000000001', created_at: '2026-12-24T23:10:00Z', request_type: 'manpower', status: 'pending', region: '경기', offer_count: 0, payment_status: null, minutes_waiting: 95 },
      { id: 'bbbbbbbb-0000-0000-0000-000000000002', created_at: '2026-12-24T21:00:00Z', request_type: 'demolition', status: 'payment_pending', region: '서울', offer_count: 3, payment_status: 'virtual_account_issued', minutes_waiting: 225 }];
    return { session,
      table: (q) => profile(q)
        || (q.table === 'refund_requests' ? { data: [{ id: 'rf-1', request_id: 'bbbbbbbb-0000', amount: 300000, reason: '일정 취소(테스트)', status: 'requested', requester_role: 'customer', attempts: 0, last_error: null, created_at: '2026-12-24T22:00:00Z' }], error: null } : undefined)
        || (q.table === 'notification_outbox' ? { data: [{ id: 77, status: 'failed', attempts: 2, last_error: 'fake: 503', created_at: '2026-12-24T22:30:00Z', next_attempt_at: '2026-12-24T22:34:00Z', link: '/' }], error: null } : undefined)
        || (q.table === 'offers' ? { data: [], error: null } : undefined)
        || (q.table === 'messages' ? { data: [{ sender_role: 'customer', content: '문의드립니다', attachment_path: null, created_at: '2026-12-24T22:00:00Z' }], error: null } : undefined),
      rpc: (fn) => fn === 'admin_dashboard_summary' ? { data: summary, error: null }
        : fn === 'admin_list_requests' ? { data: reqs, error: null }
        : fn === 'admin_request_timeline' ? { data: [{ at: '2026-12-24T21:00:00Z', kind: 'request_created', detail: {} }, { at: '2026-12-24T21:20:00Z', kind: 'offer', detail: { status: 'pending' } }], error: null }
        : { data: 'ok', error: null } };`);
  await page.setViewportSize({ width: 1100, height: 1400 });
  await page.waitForSelector('#opsTabBtn', { state: 'visible' });
  await page.click('#opsTabBtn');
  await page.waitForSelector('.x-kpi');
  await page.waitForSelector('[data-refund-approve]');
  await page.waitForSelector('[data-notify-retry]');
  const kpi = await page.locator('#opsKpis').innerText();
  assert.ok(kpi.includes('실결제 미연동'), '실결제 미적용: 0원 대신 미연동');
  assert.ok(kpi.includes('지급 미연동'), '지급 잠금: 미연동');
  assert.ok(!/거래액 \(실결제\)\s*0원/.test(kpi), '거래액을 0원으로 보이지 않음');
  assert.ok(kpi.includes('5건') && kpi.includes('테스트 결제'), '테스트 결제는 따로 표시');
  assert.ok(kpi.includes('1,350,000원'), '정산 예정액(실제 집계)');
  const all = await calls(page);
  const sum = all.find((c) => c.kind === 'rpc' && c.fn === 'admin_dashboard_summary');
  assert.match(sum.args.p_from, /^\d{4}-\d{2}-\d{2}$/);
  if (SHOT_DIR) await page.screenshot({ path: path.join(SHOT_DIR, 'admin-ops-center.png'), fullPage: true });

  // 필터: 지역·분야·검색이 서버 인자로 전달
  await page.selectOption('#opsRegion', '경기');
  await page.selectOption('#opsTrade', 'manpower');
  await page.fill('#opsSearch', 'aaaa');
  await page.click('#opsApply');
  await page.waitForFunction(() => window.__calls.filter((c) => c.fn === 'admin_list_requests').length >= 2);
  const lr = (await calls(page)).filter((c) => c.fn === 'admin_list_requests').pop();
  assert.equal(lr.args.p_region, '경기'); assert.equal(lr.args.p_trade, 'manpower'); assert.equal(lr.args.p_search, 'aaaa'); assert.equal(lr.args.p_urgent, false);

  // KPI 클릭 → 급한 요청 목록
  await page.click('[data-ops-go="urgent"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'admin_list_requests' && c.args.p_urgent === true));

  // 타임라인
  await page.click('[data-ops-timeline="aaaaaaaa-0000-0000-0000-000000000001"]');
  await page.waitForSelector('.ops-timeline:visible');
  if (SHOT_DIR) await page.screenshot({ path: path.join(SHOT_DIR, 'admin-ops-timeline.png'), fullPage: true });

  // 환불 승인 → 서버 함수만 호출
  await page.click('[data-refund-approve="rf-1"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'admin_review_refund'));
  assert.deepEqual((await calls(page)).find((c) => c.fn === 'admin_review_refund').args, { p_refund_id: 'rf-1', p_approve: true, p_note: null });

  // 알림 재시도
  await page.click('[data-notify-retry="77"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'admin_retry_notification'));
  assert.deepEqual((await calls(page)).find((c) => c.fn === 'admin_retry_notification').args, { p_id: 77 });
  assert.ok(!(await calls(page)).some((c) => ['refund_requests', 'notification_outbox', 'payments', 'settlements'].includes(c.table) && c.op !== 'select'), '테이블 직접 변경 없음');
  await context.close();
});

test('[운영센터] 채팅 열람은 목적 입력 후 서버 기록(admin_open_chat)을 먼저 남긴다', async () => {
  const { page, context } = await openPage('/admin.html', ADMIN_BASE + `
    return { session,
      table: (q) => profile(q) || (q.table === 'offers' ? { data: [], error: null } : undefined)
        || (q.table === 'messages' ? { data: [], error: null } : undefined),
      rpc: (fn) => fn === 'admin_dashboard_summary' ? { data: { requests: {}, payments: {}, settlements: {}, notifications: {} }, error: null }
        : fn === 'admin_list_requests' ? { data: [{ id: 'cccccccc-0000-0000-0000-000000000003', created_at: '2026-12-24T23:10:00Z', request_type: 'waste', status: 'pending', region: null, offer_count: 0, payment_status: null, minutes_waiting: 5 }], error: null }
        : { data: null, error: null } };`);
  // 기본 대화상자 처리기와 겹치지 않도록 입력창만 테스트 답으로 대체
  await page.evaluate(() => { const a = ['짧음', '분쟁 신고 확인을 위한 열람']; window.prompt = () => a.shift(); });
  await page.waitForSelector('#opsTabBtn', { state: 'visible' });
  await page.click('#opsTabBtn');
  await page.waitForSelector('[data-ops-chat]');
  assert.ok((await page.locator('#opsRequests').innerText()).includes('지역 미상'), '지역을 지어내지 않음');
  await page.click('[data-ops-chat]');
  await new Promise((r) => setTimeout(r, 200));
  let all = await calls(page);
  assert.ok(!all.some((c) => c.fn === 'admin_open_chat'), '목적 5자 미만이면 열람 안 함');
  assert.ok(!all.some((c) => c.table === 'messages'), '기록 없이 대화 조회 안 함');
  await page.click('[data-ops-chat]');
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'messages'));
  all = await calls(page);
  const openIdx = all.findIndex((c) => c.fn === 'admin_open_chat');
  const msgIdx = all.findIndex((c) => c.table === 'messages');
  assert.ok(openIdx >= 0 && openIdx < msgIdx, '열람 기록 → 조회 순서');
  assert.deepEqual(all[openIdx].args, { p_request: 'cccccccc-0000-0000-0000-000000000003', p_offer: null, p_purpose: '분쟁 신고 확인을 위한 열람' });
  await context.close();
});

// ---------------- 고정 인건비 (인력) ----------------
const MP_POSTING = { request_id: 'req-mp', version: 1, work_days: 2, time_slot: '종일', start_time: '08:00:00', end_time: '17:00:00', work_hours: 8,
  items: [{ key: '보통인력/일반인부/일반잡부', group: '보통인력', trade: '일반인부', name: '일반잡부', base_wage: 160000, equip_fee: 0, labor_wage: 160000, count: 2 },
          { key: '기술인력/철거공/철거기공', group: '기술인력', trade: '철거공', name: '철거기공', base_wage: 230000, equip_fee: 0, labor_wage: 230000, count: 1 }] };

test('[고정인건비] 작업자 지원은 금액 입력 없이 공고 금액·조건 그대로, 직종만 선택', async () => {
  const { page, dialogs, context } = await openPage('/', `
    const session = { user: { id: 'wk-1', user_metadata: {} }, access_token: 'x' };
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'worker', worker_types: ['일반잡부'] }, error: null };
      if (q.table === 'work_requests' && q.op === 'select' && !q.single)
        return { data: [{ id: 'req-mp', request_type: 'manpower', status: 'pending', created_at: '2026-12-24T00:00:00Z', payload: { fields: { manpowerLocation: '경기 수원시' }, selections: {} }, photo_urls: [] }], error: null };
      if (q.table === 'manpower_postings') return { data: [${JSON.stringify(MP_POSTING)}], error: null };
    }};`);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForSelector('[data-submit-offer="req-mp"]', { state: 'attached' });
  assert.equal(await page.locator('#offerPrice-req-mp').count(), 0, '인력 지원 폼에 금액 입력 없음');
  const form = await page.locator('.offer-form-req-mp').textContent();
  assert.ok(form.includes('금액은 입력하지 않으며'), form);
  const detail = await page.locator('.browse-detail-req-mp').textContent();
  assert.ok(detail.includes('일반잡부 × 2명') && detail.includes('160,000원 (고정)') && detail.includes('08:00~17:00'), detail);
  await page.evaluate(() => {
    document.getElementById('offerItem-req-mp').value = '기술인력/철거공/철거기공';
    document.querySelector('[data-submit-offer="req-mp"]').click();
  });
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'offers' && c.op === 'insert'));
  const ins = (await calls(page)).find((c) => c.table === 'offers' && c.op === 'insert');
  assert.equal(ins.payload.posting_item_key, '기술인력/철거공/철거기공');
  assert.ok(!('price' in ins.payload) && !('price_amount' in ins.payload), '작업자는 금액을 보내지 않음');
  await new Promise((r) => setTimeout(r, 100));
  assert.ok(dialogs.some((d) => d.includes('지원이 제출')), dialogs.join(' | '));
  await context.close();
});

test('[고정인건비] 모집 조건 확정 전인 인력 요청에는 지원 버튼을 막는다', async () => {
  const { page, context } = await openPage('/', `
    const session = { user: { id: 'wk-1', user_metadata: {} }, access_token: 'x' };
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'worker' }, error: null };
      if (q.table === 'work_requests' && q.op === 'select' && !q.single)
        return { data: [{ id: 'req-old', request_type: 'manpower', status: 'pending', created_at: '2026-12-24T00:00:00Z', payload: { fields: {}, selections: {} }, photo_urls: [] }], error: null };
      if (q.table === 'manpower_postings') return { data: [], error: null };
    }};`);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForSelector('[data-toggle-offer="req-old"]', { state: 'attached' });
  const btn = page.locator('[data-toggle-offer="req-old"]');
  assert.ok(await btn.isDisabled());
  assert.ok((await btn.textContent()).includes('모집 조건 확정 전'));
  await context.close();
});

test('[고정인건비] 의뢰인 제안 목록은 견적가 대신 공고 금액, 조건 변경 동의 대기 표시', async () => {
  const { page, context } = await openPage('/', `
    const session = ${JSON.stringify(CUSTOMER)};
    const posting = Object.assign(${JSON.stringify(MP_POSTING)}, { version: 2 });
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'user' }, error: null };
      if (q.table === 'work_requests' && q.single) return { data: { status: 'pending' }, error: null };
      if (q.table === 'work_requests' && q.op === 'select')
        return { data: [{ id: 'req-mp', request_type: 'manpower', status: 'pending', created_at: '2026-12-24T00:00:00Z', payload: { fields: {} } }], error: null };
      if (q.table === 'offers') return { data: [
        { id: 'of-1', price: null, available_date: null, note: '', status: 'pending', company_id: 'wk-1', posting_item_key: '보통인력/일반인부/일반잡부', posting_version: 2 },
        { id: 'of-2', price: null, available_date: null, note: '', status: 'pending', company_id: 'wk-2', posting_item_key: '보통인력/일반인부/일반잡부', posting_version: 1 }], error: null };
      if (q.table === 'manpower_postings') return { data: [posting], error: null };
      if (q.table === 'profiles') return { data: [{ id: 'wk-1', company_name: '작업자A' }, { id: 'wk-2', company_name: '작업자B' }], error: null };
    }};`);
  await page.waitForSelector('#myPageBtn');
  await page.click('#myPageBtn');
  await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '받은 제안 보기'));
  await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '받은 제안 보기').click());
  await page.waitForFunction(() => (document.getElementById('myPageOffersList') || {}).innerText?.includes('공고 금액'));
  const txt = await page.locator('#myPageOffersList').innerText();
  assert.ok(txt.includes('1일 160,000원'), txt);
  assert.ok(!txt.includes('제시 견적'), '인력은 견적가 표시 안 함');
  assert.ok(txt.includes('현재 조건 동의') && txt.includes('바뀐 조건 동의 대기'), txt);
  await context.close();
});

// ---------------- 알림함 · 내 정산 · 채팅 (남은 화면) ----------------
const REQ_A = 'aaaaaaaa-1111-2222-3333-444444444444';
test('[알림함] 안 읽은 수 표시, 누르면 읽음 처리 후 해당 요청으로 이동, 모두 읽음', async () => {
  const { page, context } = await openPage('/', `
    const session = ${JSON.stringify(CUSTOMER)};
    const notes = [
      { id: 'n1', kind: 'new_offer', title: '새 지원이 도착했습니다', body: '경기 지역 요청', link: '/#request=${REQ_A}', request_id: '${REQ_A}', created_at: '2026-12-25T01:00:00Z', read_at: null },
      { id: 'n2', kind: 'chat', title: '새 메시지', body: '', link: '/#request=${REQ_A}', request_id: '${REQ_A}', created_at: '2026-12-24T01:00:00Z', read_at: '2026-12-24T02:00:00Z' }];
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'user' }, error: null };
      if (q.table === 'notifications') return { data: q.filters.some((f) => f[0] === 'is') ? notes.filter((n) => !n.read_at) : notes, error: null };
      if (q.table === 'work_requests' && q.single) return { data: { id: '${REQ_A}', user_id: 'cust-1', status: 'matched' }, error: null };
    }, rpc: (fn) => fn === 'chat_rooms_state' ? { data: [{ request_id: '${REQ_A}', offer_id: null, my_role: 'customer', unread: 2, last_message_at: null, other_last_read_at: null }], error: null } : { data: 1, error: null } };`);
  await page.waitForSelector('#headerUnreadBadge', { state: 'attached' });
  await page.waitForFunction(() => document.getElementById('headerUnreadBadge').textContent === '3');
  await page.click('#myPageBtn');
  await page.waitForSelector('#myPageInboxMenuItem', { state: 'visible' });
  assert.equal(await page.locator('#myPageInboxBadge').textContent(), '1');
  await page.click('#myPageInboxMenuItem');
  await page.waitForSelector('[data-inbox-id="n1"]');
  assert.equal(await page.locator('.inbox-item').count(), 2);
  await page.click('[data-inbox-id="n1"]');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'mark_notifications_read'));
  assert.deepEqual((await calls(page)).find((c) => c.fn === 'mark_notifications_read').args, { p_ids: ['n1'] });
  await page.waitForSelector('#myPageHistoryView:not(.hidden)');
  await page.click('[data-mypage-back]:visible');
  await page.click('#myPageInboxMenuItem');
  await page.click('#inboxReadAllBtn');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'mark_notifications_read' && c.args.p_ids === null));
  await context.close();
});

test('[알림함] 서버에 알림 기능이 없으면 메뉴를 숨긴다 · 외부 링크는 열지 않음', async () => {
  const { page, context } = await openPage('/', `
    const session = ${JSON.stringify(CUSTOMER)};
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'user' }, error: null };
      if (q.table === 'notifications') return { data: null, error: { code: '42P01', message: 'no table' } };
    }, rpc: () => ({ data: null, error: { code: 'PGRST202', message: 'x' } }) };`);
  await page.click('#myPageBtn');
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'notifications'));
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(await page.locator('#myPageInboxMenuItem').isVisible(), false);
  await context.close();
});

test('[알림 링크] 푸시로 열린 /#request= 주소: 로그인 후 내 지원 현황으로 이동하고 주소를 정리', async () => {
  const { page, context } = await openPage(`/#request=${REQ_A}`, `
    const session = { user: { id: 'wk-1', user_metadata: {} }, access_token: 'x' };
    return { session, table: (q) => {
      if (q.table === 'profiles' && q.single) return { data: { user_type: 'worker' }, error: null };
      if (q.table === 'work_requests' && q.single) return { data: { id: '${REQ_A}', user_id: 'cust-9', status: 'pending' }, error: null };
      if (q.table === 'offers' && q.filters.some((f) => f[0] === 'limit')) return { data: [{ id: 'of-1' }], error: null };
    }};`);
  await page.waitForSelector('#myPageMyOffersView:not(.hidden)');
  assert.equal(await page.evaluate(() => location.hash), '');
  await context.close();
});

test('[내 정산] 서버 계산값만 표시, 보류 사유 표시, 일반 회원에겐 메뉴 없음', async () => {
  const cfg = (type) => `
    const session = { user: { id: 'wk-1', user_metadata: {} }, access_token: 'x' };
    return { session, table: (q) => (q.table === 'profiles' && q.single) ? { data: { user_type: '${type}' }, error: null } : undefined,
      rpc: (fn) => fn === 'my_settlements' ? { data: [
        { settlement_id: 's1', request_id: 'r1', request_type: 'manpower', service_kind: 'manpower', status: 'scheduled', gross_amount: 320000, payee_fee: 0, payout_amount: 320000, hold_reason: null, payout_status: null, paid_out_at: null, created_at: '2026-12-24T00:00:00Z' },
        { settlement_id: 's2', request_id: 'r2', request_type: 'demolition', service_kind: 'team', status: 'on_hold', gross_amount: 500000, payee_fee: 50000, payout_amount: 450000, hold_reason: '환불 요청 검토 중', payout_status: null, paid_out_at: null, created_at: '2026-12-23T00:00:00Z' }], error: null } : { data: [], error: null } };`;
  let { page, context } = await openPage('/', cfg('worker'));
  await page.click('#myPageBtn');
  await page.waitForSelector('#myPageSettleMenuItem', { state: 'visible' });
  await page.click('#myPageSettleMenuItem');
  await page.waitForSelector('.settle-item');
  const txt = await page.locator('#myPageSettleList').innerText();
  assert.ok(txt.includes('320,000원') && txt.includes('작업 완료 대기'), txt);
  assert.ok(txt.includes('보류 사유: 환불 요청 검토 중') && txt.includes('450,000원'), txt);
  assert.ok(!(await calls(page)).some((c) => c.table === 'settlements'), '정산 표를 직접 읽지 않고 서버 함수만 사용');
  await context.close();
  ({ page, context } = await openPage('/', cfg('user')));
  await page.click('#myPageBtn');
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'profiles'));
  await new Promise((r) => setTimeout(r, 200));
  assert.equal(await page.locator('#myPageSettleMenuItem').isVisible(), false);
  await context.close();
});

const CHAT_CFG = (extra = '') => `
  const session = ${JSON.stringify(CUSTOMER)};
  // 8~12번은 같은 시각(페이지 경계에서 같은 created_at 이 빠지거나 겹치지 않는지 확인)
  const mk = (i, who, offer) => ({ id: 'm' + String(i).padStart(4, '0'), request_id: '${REQ_A}', offer_id: offer || 'of-1', sender_id: who, sender_role: who === 'cust-1' ? 'customer' : 'company', content: '메시지 ' + i, attachment_path: null, client_msg_id: 'c' + i,
    created_at: new Date(Date.UTC(2026, 11, 24, 0, (i >= 8 && i <= 12) ? 8 : i)).toISOString() });
  const all = (window.__chatAll = Array.from({ length: 60 }, (_, i) => mk(i, i % 2 ? 'comp-1' : 'cust-1')));
  window.__mkMsg = mk;
  const cmp = (a, b) => a.created_at.localeCompare(b.created_at) || a.id.localeCompare(b.id);
  const msgQuery = (q) => {
    const offerF = q.filters.find((f) => f[0] === 'eq' && f[1] === 'offer_id');
    let rows = window.__chatAll.filter((m) => !offerF || m.offer_id === offerF[2]);
    const orf = q.filters.find((f) => f[0] === 'or');
    if (orf) {
      const m = /created_at\\.(lt|gt)\\.([^,]+),and\\(created_at\\.eq\\.([^,]+),id\\.(lt|gt)\\.([^)]+)\\)/.exec(orf[1]);
      const [, op, ts, , , id] = m;
      rows = rows.filter((r) => op === 'lt' ? (r.created_at < ts || (r.created_at === ts && r.id < id)) : (r.created_at > ts || (r.created_at === ts && r.id > id)));
    }
    const ord = q.filters.find((f) => f[0] === 'order');
    rows = rows.slice().sort(cmp);
    if (!(ord && ord[2] && ord[2].ascending)) rows.reverse();
    const lim = q.filters.find((f) => f[0] === 'limit');
    return { data: lim ? rows.slice(0, lim[1]) : rows, error: null };
  };
  ${extra}
  return { session, signed: 'data:image/gif;base64,R0lGODlhAQABAAAAACw=', table: (q) => {
    if (q.table === 'profiles' && q.single) return { data: { user_type: 'user' }, error: null };
    if (q.table === 'work_requests' && q.op === 'select' && !q.single)
      return { data: [{ id: '${REQ_A}', request_type: 'demolition', status: 'pending', created_at: '2026-12-24T00:00:00Z', payload: {} }], error: null };
    if (q.table === 'work_requests' && q.single) return { data: { status: 'pending', user_id: session && session.user.id }, error: null };
    if (q.table === 'offers' && q.op === 'select') return { data: [{ id: 'of-1', price: '850,000원', available_date: '', note: '', status: 'pending', company_id: 'comp-1' }], error: null };
    if (q.table === 'messages' && q.op === 'select') {
      const r = msgQuery(q);
      if (window.__slowRoom && q.filters.some((f) => f[0] === 'eq' && f[1] === 'offer_id' && f[2] === window.__slowRoom))
        return new Promise((res) => setTimeout(() => res(r), 600));
      return r;
    }
    if (q.table === 'messages' && q.op === 'insert') {
      window.__insertFail = (window.__insertFail || 0);
      if (window.__insertFail > 0) { window.__insertFail--; return { data: null, error: { code: '54000', message: '일시 오류' } }; }
      if (window.__insertDelay) return new Promise((res) => setTimeout(() => res({ data: null, error: null }), window.__insertDelay));
      return { data: null, error: null };
    }
  }, rpc: (fn) => fn === 'chat_rooms_state' ? { data: [{ request_id: '${REQ_A}', offer_id: 'of-1', my_role: 'customer', unread: 0, last_message_at: null, other_last_read_at: '2026-12-25T00:00:00Z' }], error: null } : { data: null, error: null } };`;

async function openOfferChat(page) {
  await page.click('#myPageBtn');
  await page.waitForFunction(() => [...document.querySelectorAll('#myPageRequestHistory button')].some((b) => b.innerText === '받은 제안 보기'));
  await page.evaluate(() => [...document.querySelectorAll('#myPageRequestHistory button')].find((b) => b.innerText === '받은 제안 보기').click());
  await page.waitForSelector('[data-offer-chat="of-1"]');
  await page.click('[data-offer-chat="of-1"]');
  await page.waitForSelector('#chatModal:not(.hidden) .chat-msg');
}

test('[채팅] 최근 50개만 불러오고 "이전 메시지"로 더 보기, 읽음 표시, 실시간 수신·중복 제거', async () => {
  const { page, context } = await openPage('/', CHAT_CFG());
  await openOfferChat(page);
  assert.equal(await page.locator('.chat-msg').count(), 50, '첫 화면은 최근 50개');
  assert.ok(await page.locator('#chatLoadOlderBtn').isVisible());
  await page.click('#chatLoadOlderBtn');
  await page.waitForFunction(() => document.querySelectorAll('.chat-msg').length === 60);
  assert.equal(await page.locator('#chatLoadOlderBtn').count(), 0, '더 없으면 버튼 숨김');
  assert.equal(await page.locator('.chat-read-mark').count(), 1, '내 마지막 메시지에 읽음 표시');
  const all = await calls(page);
  assert.ok(all.some((c) => c.fn === 'mark_chat_read' && c.args.p_request === REQ_A && c.args.p_offer === 'of-1'));
  const sub = all.find((c) => c.kind === 'subscribe');
  assert.deepEqual(sub.filter, { event: 'INSERT', schema: 'public', table: 'messages', filter: 'request_id=eq.' + REQ_A });
  // 실시간: 다른 방 메시지는 무시, 같은 메시지 두 번 와도 한 번만
  const row = { request_id: REQ_A, offer_id: 'of-1', sender_id: 'comp-1', sender_role: 'company', content: '실시간 도착', attachment_path: null, client_msg_id: 'rt-1', created_at: '2026-12-25T03:00:00Z' };
  await page.evaluate((r) => { window.__rtEmit(r); window.__rtEmit(r); window.__rtEmit(Object.assign({}, r, { offer_id: 'other', client_msg_id: 'rt-2', content: '다른 방' })); }, row);
  await page.waitForFunction(() => document.getElementById('chatMessages').innerText.includes('실시간 도착'));
  const text = await page.locator('#chatMessages').innerText();
  assert.equal(text.split('실시간 도착').length - 1, 1);
  assert.ok(!text.includes('다른 방'));
  await context.close();
});

test('[채팅] 연결이 끊기면 다시 구독하고 놓친 메시지를 다시 불러온다 · 창을 닫으면 구독 해제', async () => {
  const { page, context } = await openPage('/', CHAT_CFG());
  await openOfferChat(page);
  const before = (await calls(page)).filter((c) => c.table === 'messages' && c.op === 'select').length;
  await page.evaluate(() => window.__rtStatus('CHANNEL_ERROR'));
  await page.waitForFunction(() => window.__calls.filter((c) => c.kind === 'subscribe').length >= 2, null, { timeout: 5000 });
  await page.waitForFunction((n) => window.__calls.filter((c) => c.table === 'messages' && c.op === 'select').length > n, before);
  await page.click('#chatModal .close-btn');
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'removeChannel'));
  await context.close();
});

test('[채팅] 사진은 비공개 저장소의 대화방 경로로 올리고, 신고·차단은 서버 함수로', async () => {
  const { page, context } = await openPage('/', CHAT_CFG());
  await openOfferChat(page);
  await page.setInputFiles('#chatPhotoInput', { name: 'a.png', mimeType: 'image/png', buffer: Buffer.from([137, 80, 78, 71]) });
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'messages' && c.op === 'insert'));
  let all = await calls(page);
  const up = all.find((c) => c.kind === 'upload');
  assert.equal(up.bucket, 'chat-attachments');
  assert.match(up.path, new RegExp('^' + REQ_A + '/of-1/[0-9a-f-]+\\.png$'));
  const ins = all.find((c) => c.table === 'messages' && c.op === 'insert');
  assert.equal(ins.payload.attachment_path, up.path);
  assert.ok(ins.payload.client_msg_id, '중복 방지 id');
  // 너무 큰 파일·다른 형식은 올리지 않음
  await page.setInputFiles('#chatPhotoInput', { name: 'b.gif', mimeType: 'image/gif', buffer: Buffer.from([1]) });
  await new Promise((r) => setTimeout(r, 150));
  assert.equal((await calls(page)).filter((c) => c.kind === 'upload').length, 1);
  // 신고
  await page.evaluate(() => { window.prompt = () => '사기 의심'; });
  await page.locator('.chat-report-btn').last().click();
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'report_chat'));
  const rep = (await calls(page)).find((c) => c.fn === 'report_chat');
  assert.equal(rep.args.p_reported, 'comp-1'); assert.equal(rep.args.p_offer, 'of-1'); assert.equal(rep.args.p_reason, '사기 의심');
  // 차단
  assert.ok(await page.locator('#chatBlockBtn').isVisible());
  await page.click('#chatBlockBtn');
  await page.waitForFunction(() => window.__calls.some((c) => c.fn === 'block_chat_user'));
  assert.deepEqual((await calls(page)).find((c) => c.fn === 'block_chat_user').args, { p_user: 'comp-1' });
  await context.close();
});

// ---------------- REV-004: 채팅 경합·로그아웃·사진·재연결·딥링크 ----------------
const waitChatApi = (page) => page.waitForFunction(() => window.__chat && document.getElementById('chatModal'));

test('[REV-004 채팅] 느린 A방 응답 뒤 빠른 B방: A 응답은 버리고 B만 표시, A 구독은 바로 해제', async () => {
  const { page, context } = await openPage('/', CHAT_CFG(`
    for (let i = 0; i < 3; i++) window.__chatAll.push(Object.assign(mk(100 + i, 'comp-2', 'of-2'), { content: 'B방 ' + i }));`));
  await waitChatApi(page);
  await page.evaluate((req) => { window.__slowRoom = 'of-1'; window.__chat.open(req, 'of-1', 'customer'); setTimeout(() => window.__chat.open(req, 'of-2', 'customer'), 50); }, REQ_A);
  await page.waitForFunction(() => document.getElementById('chatMessages').innerText.includes('B방 2'));
  await new Promise((r) => setTimeout(r, 900));   // A 방의 느린 응답이 도착한 뒤에도
  const text = await page.locator('#chatMessages').innerText();
  assert.ok(!text.includes('메시지 '), 'A방 메시지가 B방 화면에 섞이지 않음');
  assert.equal((await page.evaluate(() => window.__chat.state())).msgs, 3);
  const all = await calls(page);
  const subs = all.filter((c) => c.kind === 'subscribe');
  assert.ok(subs[subs.length - 1].name.includes('-of-2-'), '마지막 구독은 B방');
  assert.ok(all.some((c) => c.kind === 'removeChannel' && c.name.includes('-of-1-')), 'A방 구독 해제');
  await page.evaluate(() => { const a = window.__rtChannels.find((c) => c.name.includes('-of-1-')); a.handlers.forEach((h) => h.cb({ new: { id: 'late', offer_id: 'of-1', content: 'A방 늦은 실시간', created_at: '2026-12-30T00:00:00Z' } })); });
  await new Promise((r) => setTimeout(r, 100));
  assert.ok(!(await page.locator('#chatMessages').innerText()).includes('A방 늦은 실시간'), 'A방 채널로 늦게 온 실시간 메시지 무시');
  await context.close();
});

test('[REV-004 채팅] 로그아웃하면 대화 내용·구독·사진 주소 캐시가 비워진다', async () => {
  const { page, context } = await openPage('/', CHAT_CFG(`
    window.__chatAll[59].attachment_path = '${REQ_A}/of-1/p.jpg';`));
  await openOfferChat(page);
  await page.waitForFunction(() => window.__chat.state().photos > 0);
  await page.evaluate(() => { document.getElementById('chatModal').classList.add('hidden'); });
  await page.click('#logoutBtn');
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'signOut'));
  await new Promise((r) => setTimeout(r, 150));
  assert.deepEqual(await page.evaluate(() => window.__chat.state()), { open: false, msgs: 0, photos: 0, sending: false });
  assert.equal(await page.locator('#chatMessages').innerHTML(), '');
  assert.ok((await calls(page)).some((c) => c.kind === 'removeChannel'), '구독 해제');
  await context.close();
});

test('[REV-004 채팅] 사진 올리는 중에 방을 바꿔도 원래 방으로 보내고, 사진 주소는 짧은 유효시간으로 발급', async () => {
  const { page, context } = await openPage('/', CHAT_CFG(`
    window.__chatAll[59].attachment_path = '${REQ_A}/of-1/p.jpg';`));
  await openOfferChat(page);
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'sign'));
  const sign = (await calls(page)).find((c) => c.kind === 'sign');
  assert.equal(sign.ttl, 300, '임시 주소 5분');
  await page.evaluate(() => { window.__fakeConfig.uploadDelay = 400; });
  await page.setInputFiles('#chatPhotoInput', { name: 'a.png', mimeType: 'image/png', buffer: Buffer.from([137, 80, 78, 71]) });
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'upload'));
  await page.evaluate((req) => window.__chat.open(req, 'of-2', 'customer'), REQ_A);
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'messages' && c.op === 'insert'));
  const ins = (await calls(page)).find((c) => c.table === 'messages' && c.op === 'insert');
  assert.equal(ins.payload.offer_id, 'of-1', '올리기 시작한 방(of-1)으로 전송');
  assert.match(ins.payload.attachment_path, new RegExp('^' + REQ_A + '/of-1/'));
  await context.close();
});

test('[REV-004 채팅] 사진 메시지 저장 실패 → 올린 파일 삭제(고아 파일 방지)', async () => {
  const { page, context } = await openPage('/', CHAT_CFG());
  await openOfferChat(page);
  await page.evaluate(() => { window.__insertFail = 1; });
  await page.setInputFiles('#chatPhotoInput', { name: 'a.png', mimeType: 'image/png', buffer: Buffer.from([137, 80, 78, 71]) });
  await page.waitForFunction(() => window.__calls.some((c) => c.kind === 'remove'));
  const all = await calls(page);
  assert.deepEqual(all.find((c) => c.kind === 'remove').paths, [all.find((c) => c.kind === 'upload').path]);
  await context.close();
});

test('[REV-004 채팅] 전송 실패 후 재시도는 같은 client_msg_id, 두 번 눌러도 한 번만 전송', async () => {
  const { page, dialogs, context } = await openPage('/', CHAT_CFG());
  await openOfferChat(page);
  await page.evaluate(() => { window.__insertFail = 1; });
  await page.fill('#chatInput', '견적 문의드려요');
  await page.click('#sendChatBtn');
  await page.waitForFunction(() => window.__calls.filter((c) => c.op === 'insert').length === 1);
  await new Promise((r) => setTimeout(r, 150));
  assert.ok(dialogs.some((d) => d.includes('전송에 실패')), dialogs.join(' | '));
  await page.click('#sendChatBtn');
  await page.waitForFunction(() => window.__calls.filter((c) => c.op === 'insert').length === 2);
  const ins = (await calls(page)).filter((c) => c.op === 'insert');
  assert.equal(ins[0].payload.client_msg_id, ins[1].payload.client_msg_id, '재시도는 같은 id(서버 중복 저장 방지)');
  await page.evaluate(() => { window.__insertDelay = 300; });
  await page.fill('#chatInput', '두 번 누르기');
  await page.evaluate(() => { document.getElementById('sendChatBtn').click(); document.getElementById('sendChatBtn').click(); });
  await new Promise((r) => setTimeout(r, 700));
  assert.equal((await calls(page)).filter((c) => c.op === 'insert' && c.payload.content === '두 번 누르기').length, 1);
  await context.close();
});

test('[REV-004 채팅] 끊긴 동안 50개가 넘게 와도 다시 연결되면 모두 따라잡음(같은 시각 경계 포함)', async () => {
  const { page, context } = await openPage('/', CHAT_CFG());
  await openOfferChat(page);
  assert.equal(await page.locator('.chat-msg').count(), 50);
  await page.evaluate(() => { for (let i = 0; i < 70; i++) window.__chatAll.push(Object.assign(window.__mkMsg(200 + i, 'comp-1'), { created_at: new Date(Date.UTC(2026, 11, 25, 0, Math.floor(i / 3))).toISOString() })); });
  await page.evaluate(() => window.__rtStatus('CHANNEL_ERROR'));
  await page.waitForFunction(() => document.querySelectorAll('.chat-msg').length === 120, null, { timeout: 8000 });
  const texts = await page.evaluate(() => [...document.querySelectorAll('.chat-msg')].map((e) => e.innerText.split('\n')[0]));
  assert.equal(new Set(texts).size, 120, '중복 없이 120개');
  await context.close();
});

const OF_U = 'bbbbbbbb-1111-2222-3333-555555555555';   // 실제 견적 id 는 UUID (딥링크는 UUID 만 허용)
test('[REV-004 딥링크] 로그인 전 채팅 알림 링크 → 로그인 후 그 대화방이 바로 열림', async () => {
  const cfg = CHAT_CFG().replaceAll('of-1', OF_U).replace('const session = ' + JSON.stringify(CUSTOMER) + ';', 'const session = sessionStorage.getItem("fakeLoggedIn") ? ' + JSON.stringify(CUSTOMER) + ' : null;');
  assert.ok(cfg.includes('sessionStorage.getItem("fakeLoggedIn")'));
  const { page, dialogs, context } = await openPage('/#chat=' + REQ_A + ':' + OF_U, cfg);
  await page.waitForFunction(() => sessionStorage.getItem('pendingDeepLink'));
  await new Promise((r) => setTimeout(r, 100));
  assert.ok(dialogs.some((d) => d.includes('로그인하면')), dialogs.join(' | '));
  assert.equal(await page.evaluate(() => location.hash), '', '주소창에서 링크 제거');
  await page.evaluate(() => sessionStorage.setItem('fakeLoggedIn', '1'));
  await page.reload();
  await page.waitForSelector('#chatModal:not(.hidden) .chat-msg');
  assert.equal(await page.evaluate(() => sessionStorage.getItem('pendingDeepLink')), null, '열고 나면 기억한 링크 삭제');
  assert.ok((await calls(page)).some((c) => c.kind === 'subscribe' && c.name.includes('-' + OF_U + '-')));
  await context.close();
});

test('[REV-004 딥링크] 다른 계정으로 로그인한 상태면 대화방을 열지 않음', async () => {
  const cfg = CHAT_CFG().replaceAll('of-1', OF_U).replace("user_id: session && session.user.id", "user_id: 'someone-else'")
    .replace("if (q.table === 'offers' && q.op === 'select')", "if (q.table === 'offers' && q.single) return { data: null, error: null };\n    if (q.table === 'offers' && q.op === 'select')");
  const { page, dialogs, context } = await openPage('/#chat=' + REQ_A + ':' + OF_U, cfg);
  await page.waitForFunction(() => window.__calls.some((c) => c.table === 'offers'));
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(dialogs.some((d) => d.includes('이 대화를 열 수 있는 계정이 아닙니다')), dialogs.join(' | '));
  assert.ok(!(await calls(page)).some((c) => c.kind === 'subscribe'));
  await context.close();
});

test('[REV-004 알림] 새 요청·문의 등록 때 브라우저가 알림 함수를 직접 부르지 않는다(서버 트리거 단일 경로)', async () => {
  const src = (await import('node:fs')).readFileSync(new URL('../../main.js', import.meta.url), 'utf8');
  assert.ok(!src.includes("invoke('notify-new-request'"), 'notify-new-request 호출 없음');
  assert.ok(!src.includes("invoke('notify-new-inquiry'"), 'notify-new-inquiry 호출 없음');
  assert.ok(src.includes("rpc('set_push_enabled'"), '푸시 동의는 서버에 따로 저장');
});

test('[채팅] 서버에 새 기능이 없으면 예전 방식으로 조회하고 사진·차단 버튼을 숨긴다', async () => {
  const { page, context } = await openPage('/', CHAT_CFG(`
    const legacy = true;`).replace(`if (q.table === 'messages' && q.op === 'select') {`,
    `if (q.table === 'messages' && q.op === 'select' && String(q.cols).includes('attachment_path')) return { data: null, error: { code: '42703', message: 'column does not exist' } };
    if (q.table === 'messages' && q.op === 'select') {`));
  await openOfferChat(page);
  assert.equal(await page.locator('#chatAttachBtn').isVisible(), false);
  assert.equal(await page.locator('#chatBlockBtn').isVisible(), false);
  assert.equal(await page.locator('.chat-report-btn').count(), 0);
  await context.close();
});
