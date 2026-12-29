// PortOne 서버 검증 로직 단위 테스트 (실제 PortOne·DB 호출 없음)
// 실행: node --experimental-strip-types --test tests/functions/
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  checkWebhook,
  ConfigError,
  depositInfo,
  getPortOnePayment,
  logIncident,
  PortOneApiError,
  parseWebhookEvent,
  pgSnapshot,
  portoneApiBase,
  reconcilePayments,
  isValidPaymentId,
  methodCode,
  paymentIdFromWebhook,
  signWebhook,
  syncPayment,
  verifyWebhook,
  type PortOnePayment,
  type RpcLike,
} from "../../supabase/functions/_shared/portone.ts";

const PID = "pay-0123456789abcdef0123456789abcdef";

function fakeRpc(result: unknown = "matched") {
  const calls: Array<{ fn: string; args: Record<string, unknown> }> = [];
  const rpc: RpcLike = async (fn, args) => {
    calls.push({ fn, args });
    return { data: result, error: null };
  };
  return { rpc, calls };
}

const paid = (over: Partial<PortOnePayment> = {}): PortOnePayment => ({
  id: PID,
  status: "PAID",
  storeId: "store-1",
  transactionId: "tx-1",
  currency: "KRW",
  amount: { total: 1100000 },
  method: { type: "PaymentMethodCard" },
  channel: { type: "TEST", key: "channel-key-test", pgProvider: "INICIS_V2", pgMerchantId: "INIpayTest" },
  paidAt: "2026-12-28T01:00:00Z",
  pgResponse: "{\"raw\":\"원문 PG 응답\"}",
  ...over,
});

test("PAID: PortOne 이 알려준 실제 금액·통화를 DB 확정 함수에 넘긴다(브라우저 값 사용 안 함)", async () => {
  const { rpc, calls } = fakeRpc("matched");
  const r = await syncPayment(PID, { getPayment: async () => paid(), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal(r, "matched");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].fn, "confirm_payment_match");
  assert.deepEqual(calls[0].args, {
    p_payment_id: PID,
    p_paid_amount: 1100000,
    p_currency: "KRW",
    p_pg_tx_id: "tx-1",
    p_portone_status: "PAID",
    p_pg: {
      env: "test", id: PID, store_id: "store-1", channel_type: "TEST", channel_key: "channel-key-test",
      pg_provider: "INICIS_V2", method: "CARD",
      currency: "KRW", amount_total: 1100000, amount_paid: null, amount_cancelled: null,
      paid_at: "2026-12-28T01:00:00Z",
      va_expires_at: null, va_issued_at: null, va_bank: null,
    },
  });
  // PG 원문 응답은 DB 로 넘기지 않는다
  assert.ok(!JSON.stringify(calls[0].args).includes("원문"));
});

test("PAID 인데 DB 가 금액 불일치를 돌려주면 그대로 amount_mismatch", async () => {
  const { rpc } = fakeRpc("amount_mismatch");
  assert.equal(await syncPayment(PID, { getPayment: async () => paid({ amount: { total: 85 } }), rpc, expectedStoreId: "store-1", env: "test" }), "amount_mismatch");
});

test("금액이 정수가 아니면 null 로 넘겨 DB 가 불일치로 처리하게 한다", async () => {
  const { rpc, calls } = fakeRpc("amount_mismatch");
  await syncPayment(PID, { getPayment: async () => paid({ amount: { total: 1.5 } }), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal(calls[0].args.p_paid_amount, null);
});

test("다른 상점(storeId) 결제는 확정하지 않는다", async () => {
  const { rpc, calls } = fakeRpc();
  const r = await syncPayment(PID, { getPayment: async () => paid({ storeId: "store-evil" }), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal(r, "store_mismatch");
  assert.equal(calls.length, 0);
});

test("FAILED 는 실패로 기록, 매칭 확정 함수는 호출하지 않는다", async () => {
  const { rpc, calls } = fakeRpc("marked");
  const r = await syncPayment(PID, { getPayment: async () => paid({ status: "FAILED", failure: { reason: "한도 초과" } }), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal(r, "failed");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].fn, "mark_payment_failed");
  assert.equal(calls[0].args.p_reason, "한도 초과");
});

test("CANCELLED / PARTIAL_CANCELLED 는 PortOne 취소 금액으로 환불 기록", async () => {
  for (const [status, dbResult] of [["CANCELLED", "refunded"], ["PARTIAL_CANCELLED", "partially_refunded"]]) {
    const { rpc, calls } = fakeRpc(dbResult);
    const r = await syncPayment(PID, { getPayment: async () => paid({ status, amount: { total: 1100000, cancelled: 500000 } }), rpc, expectedStoreId: "store-1", env: "test" });
    assert.equal(r, dbResult);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].fn, "record_pg_cancellation");
    assert.equal(calls[0].args.p_portone_status, status);
    assert.equal(calls[0].args.p_cancelled_amount, 500000);
  }
});

test("READY / PAY_PENDING 은 확정도 실패도 하지 않는다", async () => {
  for (const status of ["READY", "PAY_PENDING", "PENDING"]) {
    const { rpc, calls } = fakeRpc();
    assert.equal(await syncPayment(PID, { getPayment: async () => paid({ status }), rpc, expectedStoreId: "store-1", env: "test" }), "pending");
    assert.equal(calls.length, 0);
  }
});

test("가상계좌 발급: 결제 확정이 아니라 발급 기록 함수만 호출(금액·기한·채널 전달)", async () => {
  const { rpc, calls } = fakeRpc("issued");
  const r = await syncPayment(PID, {
    getPayment: async () => paid({ status: "VIRTUAL_ACCOUNT_ISSUED", method: { type: "PaymentMethodVirtualAccount", expiredAt: "2026-12-26T15:00:00Z", bank: "SHINHAN" } }),
    rpc, expectedStoreId: "store-1", env: "test",
  });
  assert.equal(r, "issued");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].fn, "record_virtual_account_issued");
  assert.equal(calls[0].args.p_amount, 1100000);
  const pg = calls[0].args.p_pg as Record<string, unknown>;
  assert.equal(pg.method, "VIRTUAL_ACCOUNT");
  assert.equal(pg.va_expires_at, "2026-12-26T15:00:00Z");
  assert.equal(pg.va_bank, "SHINHAN");
  assert.equal(pg.channel_type, "TEST");
});

test("결제수단·채널을 PortOne 값으로 DB 에 넘겨 결제 준비 때와 비교하게 한다(LIVE·알 수 없는 수단 포함)", async () => {
  const { rpc, calls } = fakeRpc("needs_review");
  await syncPayment(PID, { getPayment: async () => paid({ channel: { type: "LIVE" }, method: { type: "PaymentMethodTransfer" } }), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal((calls[0].args.p_pg as Record<string, unknown>).channel_type, "LIVE");
  assert.equal((calls[0].args.p_pg as Record<string, unknown>).method, "TRANSFER");
  assert.equal(methodCode(paid({ method: { type: "PaymentMethodEasyPay" } })), "UNKNOWN");
  assert.equal(methodCode(paid({ method: undefined })), "UNKNOWN");
});

test("상점 ID 설정이 없으면 PortOne 조회 없이 차단, PortOne 응답에 상점 ID 가 없어도 확정 안 함", async () => {
  const { rpc, calls } = fakeRpc();
  let fetched = 0;
  await assert.rejects(syncPayment(PID, { getPayment: async () => { fetched++; return paid(); }, rpc, expectedStoreId: undefined, env: "test" }), ConfigError);
  assert.equal(fetched, 0);
  assert.equal(await syncPayment(PID, { getPayment: async () => paid({ storeId: undefined }), rpc, expectedStoreId: "store-1", env: "test" }), "store_mismatch");
  assert.equal(calls.length, 0);
});

test("PortOne 에 없는 결제는 not_found", async () => {
  const { rpc, calls } = fakeRpc();
  assert.equal(await syncPayment(PID, { getPayment: async () => null, rpc, expectedStoreId: "store-1", env: "test" }), "not_found");
  assert.equal(calls.length, 0);
});

test("DB 오류는 예외로 올려 재시도(웹훅 5xx)되게 한다", async () => {
  const rpc: RpcLike = async () => ({ data: null, error: { message: "connection" } });
  await assert.rejects(syncPayment(PID, { getPayment: async () => paid(), rpc, expectedStoreId: "store-1", env: "test" }));
});

test("결제 단건 조회: URL·인증 헤더 형식, 404 → null, 5xx → 예외", async () => {
  let seen: { url: string; auth: string | null } | null = null;
  const ok = await getPortOnePayment(PID, "SECRET", async (url, init) => {
    seen = { url, auth: new Headers(init?.headers).get("Authorization") };
    return new Response(JSON.stringify(paid()), { status: 200 });
  });
  assert.equal(ok?.status, "PAID");
  assert.deepEqual(seen, { url: `https://api.portone.io/payments/${PID}`, auth: "PortOne SECRET" });
  assert.equal(await getPortOnePayment(PID, "S", async () => new Response("{}", { status: 404 })), null);
  await assert.rejects(getPortOnePayment(PID, "S", async () => new Response("err", { status: 503 })));
});

test("paymentId 형식 검사: 서버가 만든 형식만 허용", () => {
  assert.ok(isValidPaymentId(PID));
  for (const bad of ["pay-1", "pay-0123456789abcdef0123456789abcdeg", "../payments", "", null, 123]) {
    assert.ok(!isValidPaymentId(bad), String(bad));
  }
});

test("웹훅 서명: 올바른 서명 통과, 변조·만료·누락 거부", async () => {
  const secret = "whsec_" + Buffer.from("test-webhook-secret-32-bytes-long!").toString("base64");
  const body = JSON.stringify({ type: "Transaction.Paid", data: { paymentId: PID, storeId: "store-1" } });
  const now = 1_800_000_000;
  const sig = await signWebhook(secret, "msg_1", String(now), body);
  const h = (o: Record<string, string>) => new Headers(o);
  const good = h({ "webhook-id": "msg_1", "webhook-timestamp": String(now), "webhook-signature": `v1,${sig}` });
  assert.equal(await verifyWebhook(secret, good, body, now), true);
  // 여러 서명 중 하나만 맞아도 통과(키 교체 기간)
  const multi = h({ "webhook-id": "msg_1", "webhook-timestamp": String(now), "webhook-signature": `v1,AAAA v1,${sig}` });
  assert.equal(await verifyWebhook(secret, multi, body, now), true);
  // 본문 변조
  assert.equal(await verifyWebhook(secret, good, body.replace("Paid", "Cancelled"), now), false);
  // 다른 시크릿
  assert.equal(await verifyWebhook("whsec_" + Buffer.from("other").toString("base64"), good, body, now), false);
  // 5분 넘게 지난 요청(재전송 공격)
  assert.equal(await verifyWebhook(secret, good, body, now + 301), false);
  // 헤더 누락
  assert.equal(await verifyWebhook(secret, h({ "webhook-id": "msg_1" }), body, now), false);
});

test("웹훅 본문에서는 paymentId 만 꺼낸다", () => {
  assert.equal(paymentIdFromWebhook({ type: "Transaction.Paid", data: { paymentId: PID } }), PID);
  assert.equal(paymentIdFromWebhook({ type: "BillingKey.Issued", data: { billingKey: "x" } }), null);
  assert.equal(paymentIdFromWebhook(null), null);
  assert.equal(paymentIdFromWebhook("x"), null);
});

// ---------------------------------------------------------------------
// REV-005
// ---------------------------------------------------------------------
test("PORTONE_ENV 가 없거나 이상하면 PortOne 조회 없이 차단(ConfigError)", async () => {
  for (const env of [undefined, "", "prod", "LIVE"]) {
    const { rpc, calls } = fakeRpc();
    let fetched = 0;
    await assert.rejects(syncPayment(PID, { getPayment: async () => { fetched++; return paid(); }, rpc, expectedStoreId: "store-1", env }), ConfigError);
    assert.equal(fetched, 0);
    assert.equal(calls.length, 0);
  }
});

test("모든 상태 경로(PAID·발급·실패·취소·부분취소)에 같은 검증 정보(p_pg)를 넘긴다", async () => {
  const cases: Array<[Partial<PortOnePayment>, string]> = [
    [{ status: "PAID" }, "confirm_payment_match"],
    [{ status: "VIRTUAL_ACCOUNT_ISSUED", method: { type: "PaymentMethodVirtualAccount", expiredAt: "2026-12-29T00:00:00Z" } }, "record_virtual_account_issued"],
    [{ status: "FAILED" }, "mark_payment_failed"],
    [{ status: "CANCELLED", amount: { total: 1100000, cancelled: 1100000 } }, "record_pg_cancellation"],
    [{ status: "PARTIAL_CANCELLED", amount: { total: 1100000, cancelled: 100 } }, "record_pg_cancellation"],
  ];
  for (const [over, fn] of cases) {
    const { rpc, calls } = fakeRpc("needs_review");
    await syncPayment(PID, { getPayment: async () => paid(over), rpc, expectedStoreId: "store-1", env: "test" });
    assert.equal(calls[0].fn, fn);
    const pg = calls[0].args.p_pg as Record<string, unknown>;
    assert.equal(pg.env, "test");
    assert.equal(pg.id, PID);
    assert.equal(pg.channel_key, "channel-key-test");
    assert.equal(pg.pg_provider, "INICIS_V2");
  }
});

test("실패 신호가 검증에서 걸리면 failed 가 아니라 needs_review 로 알린다", async () => {
  const { rpc } = fakeRpc("needs_review");
  assert.equal(await syncPayment(PID, { getPayment: async () => paid({ status: "FAILED" }), rpc, expectedStoreId: "store-1", env: "test" }), "needs_review");
});

test("검증 정보: PortOne 응답의 결제 ID·채널 값을 그대로 담고, 없거나 이상한 값은 null(→ DB 가 검토 처리)", () => {
  const p = pgSnapshot(paid({ id: "pay-other", channel: { type: "SANDBOX", key: "" } }), "live");
  assert.equal(p.id, "pay-other");
  assert.equal(p.env, "live");
  assert.equal(p.channel_type, null);
  assert.equal(p.channel_key, null);
  assert.equal(p.pg_provider, null);
  const q = pgSnapshot(paid({ channel: undefined, paidAt: undefined }), "test");
  assert.equal(q.channel_type, null);
  assert.equal(q.paid_at, null);
});

test("가상계좌 입금 안내는 발급 상태에서만, 필요한 값만", () => {
  const va = paid({ status: "VIRTUAL_ACCOUNT_ISSUED", method: { type: "PaymentMethodVirtualAccount", bank: "SHINHAN", accountNumber: "00000000000", remitteeName: "테스트", expiredAt: "2026-12-29T00:00:00Z" } });
  assert.deepEqual(depositInfo(va), { bank: "SHINHAN", accountNumber: "00000000000", remitteeName: "테스트", expiredAt: "2026-12-29T00:00:00Z" });
  assert.equal(depositInfo(paid()), null);
  assert.equal(depositInfo(null), null);
});

test("웹훅 이벤트: 결제 이벤트만 처리, 형식 다름·다른 상점·결제 외 이벤트는 무시", () => {
  assert.deepEqual(parseWebhookEvent({ type: "Transaction.Paid", data: { paymentId: PID, storeId: "store-1" } }, "store-1"), { kind: "payment", paymentId: PID, type: "Transaction.Paid" });
  assert.equal(parseWebhookEvent({ type: "Transaction.Paid", data: { paymentId: PID, storeId: "store-x" } }, "store-1").kind, "ignore");
  assert.equal(parseWebhookEvent({ type: "Transaction.Paid", data: { paymentId: "../x" } }, "store-1").kind, "ignore");
  assert.equal(parseWebhookEvent({ type: "BillingKey.Issued", data: {} }, "store-1").kind, "ignore");
  assert.equal(parseWebhookEvent([], "store-1").kind, "ignore");
});

test("웹훅 서명 실패 사유: 헤더·ID·시각 형식·미래 시각·본문 크기·형식 틀린 서명", async () => {
  const secret = "whsec_" + Buffer.from("test-webhook-secret-32-bytes-long!").toString("base64");
  const body = JSON.stringify({ type: "Transaction.Paid", data: { paymentId: PID } });
  const now = 1_800_000_000;
  const sig = await signWebhook(secret, "msg_1", String(now), body);
  const h = (o: Record<string, string>) => new Headers({ "webhook-id": "msg_1", "webhook-timestamp": String(now), "webhook-signature": `v1,${sig}`, ...o });
  assert.equal(await checkWebhook(secret, h({}), body, now), null);
  assert.equal(await checkWebhook(secret, h({ "webhook-id": "msg 1" }), body, now), "bad_id");
  assert.equal(await checkWebhook(secret, h({ "webhook-timestamp": "1.8e9" }), body, now), "bad_timestamp");
  assert.equal(await checkWebhook(secret, h({}), body, now - 301), "timestamp_too_new");
  assert.equal(await checkWebhook(secret, h({}), body, now + 301), "timestamp_too_old");
  assert.equal(await checkWebhook(secret, h({ "webhook-signature": "v1,!!!notbase64" }), body, now), "no_matching_signature");
  assert.equal(await checkWebhook(secret, h({ "webhook-signature": `v2,${sig}` }), body, now), "no_matching_signature");
  assert.equal(await checkWebhook(secret, h({}), "x".repeat(64 * 1024 + 1), now), "body_too_large");
  await assert.rejects(checkWebhook("whsec_###", h({}), body, now), ConfigError);
});

// 공식 SDK(@portone/server-sdk) 의 webhook.verify 와 같은 결과인지 교차 확인.
// tests/run-all.sh 가 npm 레지스트리에서 SDK 를 받아 PORTONE_SDK_DIR 로 알려준다(받지 못하면 건너뜀).
test("웹훅 서명 검증이 공식 SDK webhook.verify 와 같은 결과", async (t) => {
  const dir = process.env.PORTONE_SDK_DIR;
  if (!dir) { t.skip("PORTONE_SDK_DIR 없음: SDK 교차 확인 건너뜀"); return; }
  const sdk = await import(`${dir}/dist/webhook.mjs`);
  const secret = "whsec_" + Buffer.from("cross-check-secret-for-tests-0001").toString("base64");
  const now = Math.floor(Date.now() / 1000);
  const body = JSON.stringify({ type: "Transaction.Paid", timestamp: new Date().toISOString(), data: { paymentId: PID, storeId: "store-1", transactionId: "t" } });
  const sig = await signWebhook(secret, "msg_x", String(now), body);
  const cases: Array<[string, Record<string, string>, string]> = [
    ["정상", { "webhook-id": "msg_x", "webhook-timestamp": String(now), "webhook-signature": `v1,${sig}` }, body],
    ["여러 서명", { "webhook-id": "msg_x", "webhook-timestamp": String(now), "webhook-signature": `v1,AAAA v1,${sig}` }, body],
    ["본문 변조", { "webhook-id": "msg_x", "webhook-timestamp": String(now), "webhook-signature": `v1,${sig}` }, body + " "],
    ["ID 변조", { "webhook-id": "msg_y", "webhook-timestamp": String(now), "webhook-signature": `v1,${sig}` }, body],
    ["오래됨", { "webhook-id": "msg_x", "webhook-timestamp": String(now - 400), "webhook-signature": `v1,${sig}` }, body],
    ["미래", { "webhook-id": "msg_x", "webhook-timestamp": String(now + 400), "webhook-signature": `v1,${sig}` }, body],
    ["헤더 누락", { "webhook-id": "msg_x", "webhook-timestamp": String(now) }, body],
  ];
  for (const [label, headers, b] of cases) {
    let sdkOk = true;
    try { await sdk.verify(secret, b, headers); } catch { sdkOk = false; }
    const ours = await verifyWebhook(secret, new Headers(headers), b, now);
    assert.equal(ours, sdkOk, label);
  }
});

test("웹훅 유실 재조회: 만료 처리 → 대상 결제를 하나씩 재조회, 한 건 오류가 나머지를 막지 않음", async () => {
  const PID2 = "pay-ffffffffffffffffffffffffffffffff";
  const calls: string[] = [];
  const rpc: RpcLike = async (fn, args) => {
    calls.push(fn);
    if (fn === "expire_virtual_accounts") return { data: 1, error: null };
    if (fn === "payments_to_reconcile") return { data: [{ payment_id: PID, status: "ready" }, { payment_id: PID2, status: "virtual_account_issued" }, { payment_id: "../x" }], error: null };
    if (fn === "confirm_payment_match") return { data: (args.p_payment_id === PID ? "matched" : "needs_review"), error: null };
    return { data: null, error: null };
  };
  const r = await reconcilePayments({
    getPayment: async (id) => { if (id === PID2) throw new Error("PortOne 503"); return paid(); },
    rpc, expectedStoreId: "store-1", env: "test",
  });
  assert.deepEqual(r, { checked: 3, results: { matched: 1 }, errors: 1 });
  assert.deepEqual(calls, ["expire_virtual_accounts", "payments_to_reconcile", "confirm_payment_match"]);
  await assert.rejects(reconcilePayments({ getPayment: async () => null, rpc, expectedStoreId: "store-1", env: undefined }), ConfigError);
});

test("[검수 P1] 실패·취소 경로에도 금액·통화·누적 취소액을 p_pg 로 넘긴다", async () => {
  const { rpc, calls } = fakeRpc("needs_review");
  await syncPayment(PID, { getPayment: async () => paid({ status: "CANCELLED", amount: { total: 1100000, paid: 1100000, cancelled: 500000 } }), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal(calls[0].fn, "record_pg_cancellation");
  assert.equal(calls[0].args.p_cancelled_amount, 500000);
  const pg = calls[0].args.p_pg as Record<string, unknown>;
  assert.deepEqual([pg.currency, pg.amount_total, pg.amount_paid, pg.amount_cancelled], ["KRW", 1100000, 1100000, 500000]);
  calls.length = 0;
  await syncPayment(PID, { getPayment: async () => paid({ status: "FAILED", amount: { total: 1.5 } }), rpc, expectedStoreId: "store-1", env: "test" });
  assert.equal(calls[0].fn, "mark_payment_failed");
  assert.equal((calls[0].args.p_pg as Record<string, unknown>).amount_total, null, "정수가 아니면 null → DB 가 검토로");
});

test("[검수 P1] PortOne 오류 응답 본문(PG 원문)은 예외 메시지·로그에 넣지 않는다", async () => {
  const body = '{"message":"카드번호 1234-****","pgResponse":"원문"}';
  const fake = async () => new Response(body, { status: 400 });
  await assert.rejects(() => getPortOnePayment(PID, "secret", fake), (e: Error) => {
    assert.equal(e.message, "PortOne 결제 조회 실패 (HTTP 400)");
    return true;
  });
  const logs: string[] = [];
  const orig = console.error;
  console.error = (...a: unknown[]) => { logs.push(a.map(String).join(" ")); };
  try {
    const id = logIncident("payment-complete 오류", new PortOneApiError("PortOne 결제 조회 실패 (HTTP 400) " + body, 400), { paymentId: PID });
    assert.match(id, /^[0-9a-f]{8}$/);
  } finally { console.error = orig; }
  assert.equal(logs.length, 1);
  assert.ok(!logs[0].includes("카드번호") && !logs[0].includes("원문"), logs[0]);
  assert.ok(logs[0].includes('"http":400') && logs[0].includes('"kind":"portone_api"'), logs[0]);
});

test("[로컬 통합] PortOne 주소 바꾸기는 test 환경 + 로컬 스택 + 로컬 모의 서버일 때만", () => {
  const env = (m: Record<string, string>) => (k: string) => m[k];
  const ok = { PORTONE_ENV: "test", SUPABASE_URL: "http://kong:8000", PORTONE_API_BASE_OVERRIDE: "http://host.docker.internal:54999" };
  assert.equal(portoneApiBase(env(ok)), "http://host.docker.internal:54999");
  assert.equal(portoneApiBase(env({ ...ok, PORTONE_ENV: "live" })), "https://api.portone.io", "live 는 항상 공식 주소");
  assert.equal(portoneApiBase(env({ ...ok, SUPABASE_URL: "https://abcdefghijklmnopqrst.supabase.co" })), "https://api.portone.io", "호스팅 프로젝트는 공식 주소");
  assert.equal(portoneApiBase(env({ ...ok, PORTONE_API_BASE_OVERRIDE: "https://evil.example.com" })), "https://api.portone.io", "외부 주소로 못 바꿈");
  assert.equal(portoneApiBase(env({ PORTONE_ENV: "test", SUPABASE_URL: "http://kong:8000" })), "https://api.portone.io");
});
