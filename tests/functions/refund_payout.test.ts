// 환불 처리·지급대행·영수증 어댑터 단위 테스트 (실제 PortOne·송금 호출 없음)
import { test } from "node:test";
import assert from "node:assert/strict";
import { maskAccount, processRefund, validateRefundAccount } from "../../supabase/functions/_shared/refund.ts";
import { createMockPayoutAdapter, lockedPayoutAdapter, PayoutLockedError } from "../../supabase/functions/_shared/payout.ts";
import { issueReceipt, ReceiptLockedError } from "../../supabase/functions/_shared/receipts.ts";
import type { PortOnePayment, RpcLike } from "../../supabase/functions/_shared/portone.ts";

const RID = "11111111-2222-3333-4444-555555555555";
const PID = "pay-0123456789abcdef0123456789abcdef";
// 테스트용 가짜 계좌(실제 계좌 아님)
const FAKE_ACCOUNT = { bank: "shinhan", number: "000-0000-0000-9876", holderName: "테스트" };

function db(claim: Record<string, unknown>) {
  const calls: Array<{ fn: string; args: Record<string, unknown> }> = [];
  const rpc: RpcLike = async (fn, args) => {
    calls.push({ fn, args });
    if (fn === "claim_refund_for_processing") return { data: claim, error: null };
    return { data: args.p_ok ? "completed" : "failed", error: null };
  };
  return { rpc, calls };
}
const claimed = (over: Record<string, unknown> = {}) => ({
  result: "claimed", portone_payment_id: PID, amount: 200000, reason: "범위 축소",
  pay_method: "CARD", channel_mode: "TEST", current_cancellable: 500000, ...over,
});

test("환불계좌 검증: 형식 정리, 잘못된 값 거부, 로그용은 끝 4자리만", () => {
  const a = validateRefundAccount(FAKE_ACCOUNT);
  assert.deepEqual(a, { bank: "SHINHAN", number: "000000000009876", holderName: "테스트" });
  assert.equal(maskAccount(a), "SHINHAN ****9876");
  assert.equal(validateRefundAccount({ bank: "X!", number: "1", holderName: "" }), null);
  assert.equal(validateRefundAccount(null), null);
});

test("모의 환불: PG 를 부르지 않고 완료 기록, DB 에는 은행·끝 4자리만 전달", async () => {
  const { rpc, calls } = db(claimed({ pay_method: "VIRTUAL_ACCOUNT" }));
  let fetched = 0;
  const logs: string[] = [];
  const r = await processRefund(RID, validateRefundAccount(FAKE_ACCOUNT), {
    rpc, mode: "mock", fetchImpl: async () => { fetched++; return new Response("{}"); },
    log: (m, d) => logs.push(m + JSON.stringify(d)),
  });
  assert.equal(r, "completed");
  assert.equal(fetched, 0);
  assert.deepEqual(calls[0].args, { p_refund_id: RID, p_refund_bank: "SHINHAN", p_refund_account_last4: "9876" });
  assert.equal(calls[1].args.p_mode, "mock");
  assert.ok(!JSON.stringify(calls).includes("000000000009876"), "계좌번호 전체가 DB 로 가지 않음");
  assert.ok(!logs.join().includes("000000000009876"), "계좌번호 전체가 로그에 남지 않음");
});

test("이미 처리 중·완료·미승인 건은 PG 호출 없이 그대로 반환(중복 환불 방지)", async () => {
  for (const result of ["in_progress", "already_completed", "not_approved"]) {
    const { rpc, calls } = db({ result });
    assert.equal(await processRefund(RID, null, { rpc, mode: "live", apiSecret: "S", storeId: "store-1", env: "test", getPayment: async () => null }), result);
    assert.equal(calls.length, 1);
  }
});

test("가상계좌 환불에 계좌가 없으면 실패 기록", async () => {
  const { rpc, calls } = db(claimed({ pay_method: "VIRTUAL_ACCOUNT" }));
  assert.equal(await processRefund(RID, null, { rpc, mode: "mock" }), "failed");
  assert.match(String(calls[1].args.p_error), /계좌/);
});

test("실환불: 취소 API 형식(currentCancellableAmount 포함) → PortOne 재조회로 결과 판단", async () => {
  const { rpc, calls } = db(claimed());
  let sent: { url: string; body: Record<string, unknown>; auth: string | null } | null = null;
  const after: PortOnePayment = { id: PID, status: "PARTIAL_CANCELLED", storeId: "store-1", amount: { total: 500000, cancelled: 200000 } };
  const r = await processRefund(RID, null, {
    rpc, mode: "live", apiSecret: "SECRET", storeId: "store-1", env: "test",
    fetchImpl: async (url, init) => {
      sent = { url, body: JSON.parse(String(init?.body)), auth: new Headers(init?.headers).get("Authorization") };
      return new Response("{}", { status: 200 });
    },
    getPayment: async () => after,
  });
  assert.equal(r, "completed");
  assert.equal(sent!.url, `https://api.portone.io/payments/${PID}/cancel`);
  assert.equal(sent!.auth, "PortOne SECRET");
  assert.deepEqual(sent!.body, { storeId: "store-1", amount: 200000, reason: "범위 축소", currentCancellableAmount: 500000 });
  assert.deepEqual([calls[1].args.p_portone_status, calls[1].args.p_cancelled_total], ["PARTIAL_CANCELLED", 200000]);
  // REV-005: DB 가 결제 기록의 환경·채널과 대조할 검증 정보도 넘긴다
  assert.equal((calls[1].args.p_pg as Record<string, unknown>).env, "test");
  assert.equal((calls[1].args.p_pg as Record<string, unknown>).id, PID);
});

test("실환불: PORTONE_ENV 가 없으면 PG 호출 없이 실패", async () => {
  const { rpc, calls } = db(claimed());
  let fetched = 0;
  assert.equal(await processRefund(RID, null, { rpc, mode: "live", apiSecret: "S", storeId: "store-1", getPayment: async () => null, fetchImpl: async () => { fetched++; return new Response(); } }), "failed");
  assert.equal(fetched, 0);
  assert.match(String(calls[1].args.p_error), /설정 누락/);
});

test("실환불: 취소 응답이 성공이어도 PortOne 상태가 안 바뀌었으면 실패(재시도 대상)", async () => {
  const { rpc, calls } = db(claimed());
  const r = await processRefund(RID, null, {
    rpc, mode: "live", apiSecret: "S", storeId: "store-1", env: "test",
    fetchImpl: async () => new Response("{}", { status: 200 }),
    getPayment: async () => ({ id: PID, status: "PAID", storeId: "store-1", amount: { total: 500000, cancelled: 0 } }),
  });
  assert.equal(r, "failed");
  assert.equal(calls[1].args.p_ok, false);
});

test("실환불: 응답이 유실(네트워크 오류)돼도 PortOne 에 반영됐으면 완료로 기록", async () => {
  const { rpc } = db(claimed());
  const r = await processRefund(RID, null, {
    rpc, mode: "live", apiSecret: "S", storeId: "store-1", env: "test",
    fetchImpl: async () => { throw new Error("socket hang up"); },
    getPayment: async () => ({ id: PID, status: "PARTIAL_CANCELLED", storeId: "store-1", amount: { total: 500000, cancelled: 200000 } }),
  });
  assert.equal(r, "completed");
});

test("실환불: 비밀값·상점 설정이 없으면 PG 호출 없이 실패", async () => {
  const { rpc, calls } = db(claimed());
  let fetched = 0;
  assert.equal(await processRefund(RID, null, { rpc, mode: "live", fetchImpl: async () => { fetched++; return new Response(); } }), "failed");
  assert.equal(fetched, 0);
  assert.match(String(calls[1].args.p_error), /설정 누락/);
});

test("지급대행: 운영 기본 어댑터는 잠금, 모의 어댑터는 같은 키로 한 번만 송금", async () => {
  await assert.rejects(lockedPayoutAdapter.send({ payoutRequestId: "x", idempotencyKey: "k", payeeId: "p", amount: 1 }), PayoutLockedError);
  const m = createMockPayoutAdapter();
  const order = { payoutRequestId: "x", idempotencyKey: "po-1", payeeId: "p", amount: 450000 };
  assert.equal((await m.send(order)).ok, true);
  assert.equal((await m.send(order)).ok, true);
  assert.equal(m.sent.size, 1);
  assert.equal((await m.send({ ...order, idempotencyKey: "po-2", amount: -1 })).ok, false);
});

test("현금영수증·세금계산서: 정책 확정 전 잠금", async () => {
  await assert.rejects(issueReceipt("cash_receipt", PID), ReceiptLockedError);
  await assert.rejects(issueReceipt("tax_invoice", PID), ReceiptLockedError);
});
