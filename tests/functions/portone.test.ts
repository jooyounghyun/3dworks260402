// PortOne 서버 검증 로직 단위 테스트 (실제 PortOne·DB 호출 없음)
// 실행: node --experimental-strip-types --test tests/functions/
import { test } from "node:test";
import assert from "node:assert/strict";
import {
  ConfigError,
  getPortOnePayment,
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
  channel: { type: "TEST", pgProvider: "INICIS_V2" },
  ...over,
});

test("PAID: PortOne 이 알려준 실제 금액·통화를 DB 확정 함수에 넘긴다(브라우저 값 사용 안 함)", async () => {
  const { rpc, calls } = fakeRpc("matched");
  const r = await syncPayment(PID, { getPayment: async () => paid(), rpc, expectedStoreId: "store-1" });
  assert.equal(r, "matched");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].fn, "confirm_payment_match");
  assert.deepEqual(calls[0].args, {
    p_payment_id: PID,
    p_paid_amount: 1100000,
    p_currency: "KRW",
    p_pg_tx_id: "tx-1",
    p_portone_status: "PAID",
    p_method: "CARD",
    p_channel_type: "TEST",
  });
});

test("PAID 인데 DB 가 금액 불일치를 돌려주면 그대로 amount_mismatch", async () => {
  const { rpc } = fakeRpc("amount_mismatch");
  assert.equal(await syncPayment(PID, { getPayment: async () => paid({ amount: { total: 85 } }), rpc, expectedStoreId: "store-1" }), "amount_mismatch");
});

test("금액이 정수가 아니면 null 로 넘겨 DB 가 불일치로 처리하게 한다", async () => {
  const { rpc, calls } = fakeRpc("amount_mismatch");
  await syncPayment(PID, { getPayment: async () => paid({ amount: { total: 1.5 } }), rpc, expectedStoreId: "store-1" });
  assert.equal(calls[0].args.p_paid_amount, null);
});

test("다른 상점(storeId) 결제는 확정하지 않는다", async () => {
  const { rpc, calls } = fakeRpc();
  const r = await syncPayment(PID, { getPayment: async () => paid({ storeId: "store-evil" }), rpc, expectedStoreId: "store-1" });
  assert.equal(r, "store_mismatch");
  assert.equal(calls.length, 0);
});

test("FAILED 는 실패로 기록, 매칭 확정 함수는 호출하지 않는다", async () => {
  const { rpc, calls } = fakeRpc("marked");
  const r = await syncPayment(PID, { getPayment: async () => paid({ status: "FAILED", failure: { reason: "한도 초과" } }), rpc, expectedStoreId: "store-1" });
  assert.equal(r, "failed");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].fn, "mark_payment_failed");
  assert.equal(calls[0].args.p_reason, "한도 초과");
});

test("CANCELLED / PARTIAL_CANCELLED 는 PortOne 취소 금액으로 환불 기록", async () => {
  for (const [status, dbResult] of [["CANCELLED", "refunded"], ["PARTIAL_CANCELLED", "partially_refunded"]]) {
    const { rpc, calls } = fakeRpc(dbResult);
    const r = await syncPayment(PID, { getPayment: async () => paid({ status, amount: { total: 1100000, cancelled: 500000 } }), rpc, expectedStoreId: "store-1" });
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
    assert.equal(await syncPayment(PID, { getPayment: async () => paid({ status }), rpc, expectedStoreId: "store-1" }), "pending");
    assert.equal(calls.length, 0);
  }
});

test("가상계좌 발급: 결제 확정이 아니라 발급 기록 함수만 호출(금액·기한·채널 전달)", async () => {
  const { rpc, calls } = fakeRpc("issued");
  const r = await syncPayment(PID, {
    getPayment: async () => paid({ status: "VIRTUAL_ACCOUNT_ISSUED", method: { type: "PaymentMethodVirtualAccount", expiredAt: "2026-12-26T15:00:00Z", bank: "SHINHAN" } }),
    rpc, expectedStoreId: "store-1",
  });
  assert.equal(r, "issued");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].fn, "record_virtual_account_issued");
  assert.deepEqual(calls[0].args, {
    p_payment_id: PID, p_amount: 1100000, p_currency: "KRW",
    p_expires_at: "2026-12-26T15:00:00Z", p_bank: "SHINHAN", p_channel_type: "TEST",
  });
});

test("결제수단·채널을 PortOne 값으로 DB 에 넘겨 결제 준비 때와 비교하게 한다(LIVE·알 수 없는 수단 포함)", async () => {
  const { rpc, calls } = fakeRpc("needs_review");
  await syncPayment(PID, { getPayment: async () => paid({ channel: { type: "LIVE" }, method: { type: "PaymentMethodTransfer" } }), rpc, expectedStoreId: "store-1" });
  assert.equal(calls[0].args.p_channel_type, "LIVE");
  assert.equal(calls[0].args.p_method, "TRANSFER");
  assert.equal(methodCode(paid({ method: { type: "PaymentMethodEasyPay" } })), "UNKNOWN");
  assert.equal(methodCode(paid({ method: undefined })), "UNKNOWN");
});

test("상점 ID 설정이 없으면 PortOne 조회 없이 차단, PortOne 응답에 상점 ID 가 없어도 확정 안 함", async () => {
  const { rpc, calls } = fakeRpc();
  let fetched = 0;
  await assert.rejects(syncPayment(PID, { getPayment: async () => { fetched++; return paid(); }, rpc, expectedStoreId: undefined }), ConfigError);
  assert.equal(fetched, 0);
  assert.equal(await syncPayment(PID, { getPayment: async () => paid({ storeId: undefined }), rpc, expectedStoreId: "store-1" }), "store_mismatch");
  assert.equal(calls.length, 0);
});

test("PortOne 에 없는 결제는 not_found", async () => {
  const { rpc, calls } = fakeRpc();
  assert.equal(await syncPayment(PID, { getPayment: async () => null, rpc, expectedStoreId: "store-1" }), "not_found");
  assert.equal(calls.length, 0);
});

test("DB 오류는 예외로 올려 재시도(웹훅 5xx)되게 한다", async () => {
  const rpc: RpcLike = async () => ({ data: null, error: { message: "connection" } });
  await assert.rejects(syncPayment(PID, { getPayment: async () => paid(), rpc, expectedStoreId: "store-1" }));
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
