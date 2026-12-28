// =====================================================================
// 환불 처리 공통 로직 (관리자 승인된 환불 요청만)
//   1) DB claim_refund_for_processing: 승인/실패 건만 'processing' 으로 잠금(동시·중복 처리 방지)
//   2) 모의(mock): PG 호출 없이 완료 기록. 실제 돈이 움직이지 않음 → 결제 상태 그대로
//      실제(live): PortOne 결제 취소 API 호출 → PortOne 결제를 다시 조회해 상태·누적 취소액으로 기록
//   3) DB finish_refund_processing
// 환불계좌 번호(가상계좌 환불)는 메모리에서 PortOne 으로만 전달하고 DB·로그에는 은행·끝 4자리만 남긴다.
//
// PortOne V2 취소 API: POST /payments/{paymentId}/cancel
//   body: amount, reason, currentCancellableAmount(이중 취소 방지), refundAccount{bank, number, holderName, holderPhoneNumber}
//   (@portone/server-sdk 0.21 타입 정의 기준. 문서 사이트는 이 개발 환경에서 접속 불가해 콘솔에서 재확인 필요)
// =====================================================================
import { parseEnv, pgSnapshot, PORTONE_API_BASE, type FetchLike, type PortOnePayment, type RpcLike } from "./portone.ts";

export interface RefundAccount {
  bank: string;          // PortOne Bank 코드 (예: SHINHAN)
  number: string;        // 숫자만
  holderName: string;
  holderPhoneNumber?: string;
}

export type RefundMode = "mock" | "live";

export interface RefundDeps {
  rpc: RpcLike;
  mode: RefundMode;
  fetchImpl?: FetchLike;
  apiSecret?: string;
  storeId?: string;
  /** 실환불 필수: PORTONE_ENV (test | live). DB 가 결제 기록 환경·채널과 대조한다. */
  env?: string;
  getPayment?: (paymentId: string) => Promise<PortOnePayment | null>;
  log?: (msg: string, detail?: Record<string, unknown>) => void;
}

export function validateRefundAccount(a: unknown): RefundAccount | null {
  if (!a || typeof a !== "object") return null;
  const r = a as Record<string, unknown>;
  const bank = typeof r.bank === "string" ? r.bank.trim().toUpperCase() : "";
  const number = typeof r.number === "string" ? r.number.replace(/[^0-9]/g, "") : "";
  const holderName = typeof r.holderName === "string" ? r.holderName.trim() : "";
  if (!/^[A-Z_]{2,30}$/.test(bank) || number.length < 8 || number.length > 20 || holderName.length < 1 || holderName.length > 40) {
    return null;
  }
  const phone = typeof r.holderPhoneNumber === "string" ? r.holderPhoneNumber.replace(/[^0-9]/g, "") : undefined;
  return { bank, number, holderName, ...(phone ? { holderPhoneNumber: phone } : {}) };
}

/** 로그에 남겨도 되는 형태(끝 4자리만) */
export function maskAccount(a: RefundAccount | null): string {
  return a ? `${a.bank} ****${a.number.slice(-4)}` : "-";
}

export async function processRefund(refundId: string, account: RefundAccount | null, deps: RefundDeps): Promise<string> {
  const log = deps.log ?? (() => {});
  const { data: claim, error } = await deps.rpc("claim_refund_for_processing", {
    p_refund_id: refundId,
    p_refund_bank: account?.bank ?? null,
    p_refund_account_last4: account ? account.number.slice(-4) : null,
  });
  if (error) throw new Error(`claim_refund_for_processing 실패: ${error.message}`);
  const c = claim as Record<string, unknown>;
  if (c?.result !== "claimed") return String(c?.result ?? "unknown");

  const finish = async (ok: boolean, extra: Record<string, unknown> = {}) => {
    const { data, error: e } = await deps.rpc("finish_refund_processing", {
      p_refund_id: refundId, p_ok: ok, p_mode: deps.mode,
      p_portone_status: null, p_cancelled_total: null, p_error: null, p_pg: null, ...extra,
    });
    if (e) throw new Error(`finish_refund_processing 실패: ${e.message}`);
    return String(data);
  };

  if (c.pay_method === "VIRTUAL_ACCOUNT" && !account) {
    return finish(false, { p_error: "가상계좌 환불은 환불받을 계좌가 필요합니다." });
  }

  if (deps.mode === "mock") {
    log("refund mock", { refundId, account: maskAccount(account) });
    return finish(true);
  }

  // live: 비밀값·상점 설정이 없으면 PG 를 부르지 않고 실패로 기록
  const env = parseEnv(deps.env);
  if (!deps.apiSecret || !deps.storeId || !deps.getPayment || !env) {
    return finish(false, { p_error: "실환불 설정 누락(PG 호출 안 함)" });
  }
  const paymentId = String(c.portone_payment_id);
  const fetchImpl = deps.fetchImpl ?? fetch;
  let cancelError: string | null = null;
  try {
    const res = await fetchImpl(`${PORTONE_API_BASE}/payments/${encodeURIComponent(paymentId)}/cancel`, {
      method: "POST",
      headers: { Authorization: `PortOne ${deps.apiSecret}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        storeId: deps.storeId,
        amount: c.amount,
        reason: String(c.reason ?? "").slice(0, 200),
        currentCancellableAmount: c.current_cancellable,
        ...(account ? { refundAccount: account } : {}),
      }),
    });
    if (!res.ok) cancelError = `PortOne 취소 응답 ${res.status}`;
  } catch (_e) {
    cancelError = "PortOne 취소 호출 실패(네트워크)";
  }

  // 응답과 상관없이 PortOne 결제를 다시 조회해 실제 상태로 판단(응답 유실·중복 대비)
  const p = await deps.getPayment(paymentId).catch(() => null);
  const cancelled = p?.amount?.cancelled;
  const before = typeof c.current_cancellable === "number" && p?.amount?.total ? p.amount.total - c.current_cancellable : null;
  const appliedNow = typeof cancelled === "number" && before != null && cancelled >= before + Number(c.amount);
  if (p && p.storeId === deps.storeId && (p.status === "CANCELLED" || p.status === "PARTIAL_CANCELLED") && appliedNow) {
    return finish(true, { p_portone_status: p.status, p_cancelled_total: cancelled, p_pg: pgSnapshot(p, env) });
  }
  log("refund live failed", { refundId, cancelError, status: p?.status ?? null });
  return finish(false, { p_error: cancelError ?? `PortOne 상태 확인 실패(${p?.status ?? "조회 불가"})` });
}
