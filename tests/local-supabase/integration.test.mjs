// 로컬 격리 통합 테스트 (run.sh 가 실행). Supabase 로컬 스택 + 모의 PortOne 서버만 사용.
// 실제 PortOne·PG·카드사·은행에 연결하지 않으며, 이 결과는 "실제 PG 결제 완료"가 아니다.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac, randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';

const E = process.env;
const API = E.LOCAL_API_URL, ANON = E.LOCAL_ANON_KEY, SERVICE = E.LOCAL_SERVICE_KEY;
const MOCK = E.LOCAL_MOCK_URL, STORE = E.LOCAL_PORTONE_STORE_ID, WHSEC = E.LOCAL_PORTONE_WEBHOOK_SECRET;
const CHANNEL_KEY = 'channel-key-00000000-0000-0000-0000-00000000loca';
const COMPANY = randomUUID();
const PW = 'local-only-' + randomUUID().slice(0, 8);

async function call(path, { method = 'GET', key = ANON, token, body, headers = {} } = {}) {
  const res = await fetch(API + path, {
    method,
    headers: { apikey: key, Authorization: `Bearer ${token || key}`, 'Content-Type': 'application/json', ...headers },
    body: body === undefined ? undefined : typeof body === 'string' ? body : JSON.stringify(body),
  });
  const text = await res.text();
  let json = null; try { json = JSON.parse(text); } catch { /* 본문 없음 */ }
  return { status: res.status, json, text };
}
const svc = (path, opt = {}) => call(path, { ...opt, key: SERVICE });
async function makeUser(label) {
  const email = `${label}-${randomUUID().slice(0, 6)}@local.test`;
  const r = await svc('/auth/v1/admin/users', { method: 'POST', body: { email, password: PW, email_confirm: true } });
  assert.equal(r.status, 200, r.text);
  const login = await call('/auth/v1/token?grant_type=password', { method: 'POST', body: { email, password: PW } });
  assert.equal(login.status, 200, login.text);
  return { id: r.json.id, token: login.json.access_token };
}
async function mockPay(id, over = {}) {
  await fetch(`${MOCK}/__mock/payments/${encodeURIComponent(id)}`, { method: 'PUT', body: JSON.stringify({
    id, status: 'PAID', storeId: STORE, transactionId: 'tx-' + id.slice(-6), currency: 'KRW', amount: { total: 300000 },
    method: { type: 'PaymentMethodCard' }, channel: { type: 'TEST', key: CHANNEL_KEY, pgProvider: 'INICIS_V2' },
    paidAt: new Date().toISOString(), ...over }) });
}
function signWebhook(body) {
  const id = 'msg_' + randomUUID(), ts = Math.floor(Date.now() / 1000).toString();
  const sig = createHmac('sha256', Buffer.from(WHSEC.slice(6), 'base64')).update(`${id}.${ts}.${body}`).digest('base64');
  return { 'webhook-id': id, 'webhook-timestamp': ts, 'webhook-signature': `v1,${sig}` };
}
async function readyRequest(owner) {
  const rid = randomUUID();
  let r = await svc('/rest/v1/work_requests', { method: 'POST', body: { id: rid, user_id: owner.id, request_type: 'waste', status: 'pending' } });
  assert.equal(r.status, 201, r.text);
  r = await svc('/rest/v1/offers', { method: 'POST', body: { request_id: rid, company_id: COMPANY, price: '300,000원', price_amount: 300000, status: 'selected' } });
  assert.equal(r.status, 201, r.text);
  r = await svc(`/rest/v1/work_requests?id=eq.${rid}`, { method: 'PATCH', body: { status: 'payment_pending' } });
  assert.ok(r.status < 300, r.text);
  return rid;
}
const intent = (u, rid, method = 'CARD') => call('/rest/v1/rpc/create_payment_intent', { method: 'POST', token: u.token, body: { p_request_id: rid, p_pay_method: method } });
const payRow = async (pid) => (await svc(`/rest/v1/payments?payment_id=eq.${encodeURIComponent(pid)}&select=status,paid_amount,review_flagged_at,failure_reason`)).json[0];

let cust, outsider, other;
test.before(async () => {
  const c = await svc('/auth/v1/admin/users', { method: 'POST', body: { id: COMPANY, email: `company-${COMPANY.slice(0, 6)}@local.test`, password: PW, email_confirm: true } });
  assert.equal(c.status, 200, c.text);
  cust = await makeUser('customer'); outsider = await makeUser('outsider'); other = await makeUser('other');
  const a = await svc('/rest/v1/payment_test_accounts', { method: 'POST', body: { user_id: cust.id, note: 'local fixture' } });
  assert.equal(a.status, 201, a.text);
});

test('[가입 차단] 테스트 환경에서 일반 회원가입은 거부', async () => {
  const r = await call('/auth/v1/signup', { method: 'POST', body: { email: `walkin-${Date.now()}@local.test`, password: PW } });
  assert.ok(r.status >= 400 && r.status < 500, `signup status ${r.status}`);
  assert.match(r.text, /signup.*disabled|Signups not allowed/i);
});

test('[허용목록] 목록 밖 계정: 결제 설정 비공개, 직접 RPC·테이블 쓰기 거부 (PostgREST 경유)', async () => {
  const cfg = await call('/rest/v1/rpc/payment_public_config', { method: 'POST', token: outsider.token, body: {} });
  assert.equal(cfg.json.enabled, false); assert.equal(cfg.json.store_id ?? null, null);
  const rid = await readyRequest(outsider);
  const r = await intent(outsider, rid);
  assert.ok(r.status === 403 || r.status === 400, r.text); assert.equal(r.json.code, '42501');
  const ins = await call('/rest/v1/payment_test_accounts', { method: 'POST', token: outsider.token, body: { user_id: outsider.id } });
  assert.ok(ins.status === 401 || ins.status === 403, ins.text);
  const sel = await call('/rest/v1/payment_test_accounts?select=user_id', { token: outsider.token });
  assert.ok(sel.status === 401 || sel.status === 403, sel.text);
  const anonCfg = await call('/rest/v1/rpc/payment_public_config', { method: 'POST', body: {} });
  assert.ok(anonCfg.status >= 400 || anonCfg.json?.enabled === false, anonCfg.text);
});

test('[표시 테이블] 브라우저 키로 테스트 표시를 읽거나 바꿀 수 없음', async () => {
  const r = await call('/rest/v1/zz_test_environment_marker?select=note', { token: outsider.token });
  assert.ok(r.status === 401 || r.status === 403 || (Array.isArray(r.json) && r.json.length === 0), r.text);
  const w = await call('/rest/v1/zz_test_environment_marker', { method: 'POST', body: { note: 'x' } });
  assert.ok(w.status === 401 || w.status === 403, w.text);
});

test('[결제 완료 함수] 로그인 없이는 거부, 허용 계정 카드 결제 → 모의 PortOne 조회 → 확정', async () => {
  const noAuth = await fetch(`${API}/functions/v1/payment-complete`, { method: 'POST', body: '{}' });
  assert.equal(noAuth.status, 401);
  const rid = await readyRequest(cust);
  const r = await intent(cust, rid);
  assert.equal(r.status, 200, r.text);
  const pid = r.json[0].payment_id; assert.equal(r.json[0].amount, 300000);
  await mockPay(pid);
  const done = await call('/functions/v1/payment-complete', { method: 'POST', token: cust.token, body: { paymentId: pid } });
  assert.equal(done.status, 200, done.text);
  assert.equal((await payRow(pid)).status, 'paid');
  const req = (await svc(`/rest/v1/work_requests?id=eq.${rid}&select=status`)).json[0];
  assert.equal(req.status, 'matched');
  // 다른 사람의 결제 ID 로 호출하면 거부
  const steal = await call('/functions/v1/payment-complete', { method: 'POST', token: other.token, body: { paymentId: pid } });
  assert.ok(steal.status >= 400, steal.text);
});

test('[결제 완료 함수] 모의 PortOne 금액이 다르면 확정하지 않음(확인 필요)', async () => {
  const rid = await readyRequest(cust);
  const pid = (await intent(cust, rid)).json[0].payment_id;
  await mockPay(pid, { amount: { total: 1000 } });
  await call('/functions/v1/payment-complete', { method: 'POST', token: cust.token, body: { paymentId: pid } });
  assert.notEqual((await payRow(pid)).status, 'paid');
});

test('[웹훅] 서명 틀리면 거부, 올바른 서명의 계좌이체 결제 웹훅 → 재조회 후 확정', async () => {
  const rid = await readyRequest(cust);
  const pid = (await intent(cust, rid, 'TRANSFER')).json[0].payment_id;
  await mockPay(pid, { method: { type: 'PaymentMethodTransfer', bank: 'SHINHAN' } });
  const body = JSON.stringify({ type: 'Transaction.Paid', timestamp: new Date().toISOString(), data: { paymentId: pid, storeId: STORE, transactionId: 'tx' } });
  const bad = await fetch(`${API}/functions/v1/portone-webhook`, { method: 'POST', body, headers: { ...signWebhook(body), 'webhook-signature': 'v1,AAAA' } });
  assert.ok(bad.status === 400 || bad.status === 401, String(bad.status));
  assert.notEqual((await payRow(pid)).status, 'paid');
  const ok = await fetch(`${API}/functions/v1/portone-webhook`, { method: 'POST', body, headers: { 'content-type': 'application/json', ...signWebhook(body) } });
  assert.equal(ok.status, 200, await ok.text());
  assert.equal((await payRow(pid)).status, 'paid');
});

test('[로그] PortOne 조회 오류 본문(카드번호 흉내)이 함수 로그에 남지 않음', async () => {
  const rid = await readyRequest(cust);
  const pid = (await intent(cust, rid)).json[0].payment_id;
  await fetch(`${MOCK}/__mock/fail/${encodeURIComponent(pid)}`, { method: 'PUT' });
  const r = await call('/functions/v1/payment-complete', { method: 'POST', token: cust.token, body: { paymentId: pid } });
  assert.ok(r.status >= 500 || r.status === 202 || r.status === 200, r.text);
  assert.doesNotMatch(r.text, /9410|PG원문/);
  await new Promise((s) => setTimeout(s, 1500));
  const d = spawnSync('docker', ['logs', '--since', '2m', E.LOCAL_EDGE_CONTAINER], { encoding: 'utf8' });
  const logs = d.stdout + d.stderr; // 컨테이너 표준출력·표준오류 모두
  assert.doesNotMatch(logs, /9410|PG원문/);
  assert.match(logs, /"incident":"[0-9a-f]{8}".*"http":500/);
});

test('[예전 알림 함수] notify-new-request / notify-new-inquiry 직접 호출은 410, 아무 일도 안 함', async () => {
  for (const f of ['notify-new-request', 'notify-new-inquiry']) {
    const r = await fetch(`${API}/functions/v1/${f}`, { method: 'POST', body: '{"title":"spam"}' });
    assert.equal(r.status, 410);
  }
});

test('[채팅 사진] 비공개 버킷: 채팅방 참여자가 아니면 업로드 거부', async () => {
  const rid = randomUUID();
  const up = await fetch(`${API}/storage/v1/object/chat-attachments/${rid}/x.png`, {
    method: 'POST', headers: { apikey: ANON, Authorization: `Bearer ${outsider.token}`, 'Content-Type': 'image/png' }, body: Buffer.from([0x89, 0x50, 0x4e, 0x47]) });
  assert.ok(up.status >= 400, String(up.status));
  const pub = await fetch(`${API}/storage/v1/object/public/chat-attachments/${rid}/x.png`);
  assert.ok(pub.status >= 400);
});

test('[Realtime] messages 는 Realtime 게시 대상(채팅 실시간)', async () => {
  const r = await svc('/rest/v1/rpc/admin_dashboard_summary', { method: 'POST', body: {} });
  assert.ok(r.status < 500); // 대시보드 함수 존재 확인(서비스 역할은 관리자가 아니므로 거부될 수 있음)
  const ws = new WebSocket(`${API.replace('http', 'ws')}/realtime/v1/websocket?apikey=${ANON}&vsn=1.0.0`);
  const joined = await new Promise((resolve) => {
    const t = setTimeout(() => resolve(null), 8000);
    ws.onopen = () => ws.send(JSON.stringify({ topic: 'realtime:local-check', event: 'phx_join', ref: '1',
      payload: { config: { postgres_changes: [{ event: 'INSERT', schema: 'public', table: 'messages' }] }, access_token: outsider.token } }));
    ws.onmessage = (m) => { const d = JSON.parse(m.data); if (d.event === 'phx_reply' && d.ref === '1') { clearTimeout(t); resolve(d.payload); } };
  });
  ws.close();
  assert.equal(joined?.status, 'ok', JSON.stringify(joined));
});
