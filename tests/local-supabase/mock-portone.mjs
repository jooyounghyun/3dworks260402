// 로컬 격리 통합 테스트용 모의 PortOne V2 서버 (실제 PortOne·PG 에 연결하지 않음)
//   GET  /payments/:id          결제 단건 조회 (Authorization: PortOne <로컬 가짜 시크릿> 확인)
//   POST /payments/:id/cancel   취소 요청 기록만 (금전 이동 없음)
//   PUT  /__mock/payments/:id   테스트가 결제 상태를 정함 / GET /__mock/log 요청 기록
//   PUT  /__mock/fail/:id       다음 조회를 500 + PG 원문 흉내 본문으로 실패시킴(로그 누출 검사용)
import http from 'node:http';
const port = Number(process.env.MOCK_PORTONE_PORT || 54999);
const secret = process.env.MOCK_PORTONE_SECRET || '';
const payments = new Map(); const fail = new Set(); const log = [];
const send = (res, code, body) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); };
const readBody = (req) => new Promise((r) => { let b = ''; req.on('data', (c) => (b += c)); req.on('end', () => r(b ? JSON.parse(b) : null)); });
http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  const m = url.pathname.match(/^\/(__mock\/)?(payments|fail|log)\/?([^/]*)(\/cancel)?$/);
  if (!m) return send(res, 404, { type: 'NOT_FOUND' });
  const [, mock, kind, id, cancel] = m;
  if (mock) {
    if (kind === 'log') return send(res, 200, log);
    if (kind === 'fail') { fail.add(decodeURIComponent(id)); return send(res, 200, { ok: true }); }
    payments.set(decodeURIComponent(id), await readBody(req)); return send(res, 200, { ok: true });
  }
  log.push({ method: req.method, path: url.pathname, auth: req.headers.authorization === `PortOne ${secret}` });
  if (req.headers.authorization !== `PortOne ${secret}`) return send(res, 401, { type: 'UNAUTHORIZED' });
  const pid = decodeURIComponent(id);
  if (fail.has(pid)) { fail.delete(pid); return send(res, 500, { message: '카드번호 9410-****-****-1234 승인 오류', pgResponse: 'PG원문응답' }); }
  if (cancel) { await readBody(req); return send(res, 200, { cancellation: { status: 'REQUESTED' } }); }
  const p = payments.get(pid);
  return p ? send(res, 200, p) : send(res, 404, { type: 'PAYMENT_NOT_FOUND' });
}).listen(port, '0.0.0.0', () => console.log(`mock portone :${port}`));
