// =====================================================================
// 지급대행(송금) 어댑터 — 잠금 상태
//   - 지급대행 업체·계약·API 가 정해지지 않았다(대표 결정 필요). 실제 송금 구현 없음.
//   - DB: payout_requests (정산 1건당 진행 중 지급 1건, idempotency_key), admin_approve_payout (payouts_enabled=false 면 거부)
//   - 받는 계좌(작업자·업체 정산 계좌)는 지급대행 업체 쪽 등록·실명확인으로 처리하고 우리 DB·로그에 계좌번호를 두지 않는 것을 전제로 한다.
// =====================================================================
export interface PayoutOrder {
  payoutRequestId: string;
  idempotencyKey: string;
  payeeId: string;
  amount: number;
}

export interface PayoutAdapter {
  readonly name: string;
  send(order: PayoutOrder): Promise<{ ok: boolean; providerRef?: string; error?: string }>;
  status(providerRef: string): Promise<"sent" | "pending" | "failed" | "unknown">;
}

export class PayoutLockedError extends Error {
  constructor() {
    super("지급대행은 대표 승인·계약 전까지 잠겨 있습니다.");
  }
}

/** 운영 기본값: 무조건 거부 */
export const lockedPayoutAdapter: PayoutAdapter = {
  name: "locked",
  send() { return Promise.reject(new PayoutLockedError()); },
  status() { return Promise.resolve("unknown"); },
};

/** 테스트용 모의 어댑터: 같은 idempotencyKey 는 한 번만 '송금' */
export function createMockPayoutAdapter(): PayoutAdapter & { sent: Map<string, PayoutOrder> } {
  const sent = new Map<string, PayoutOrder>();
  return {
    name: "mock",
    sent,
    send(order) {
      if (!Number.isSafeInteger(order.amount) || order.amount <= 0) return Promise.resolve({ ok: false, error: "invalid amount" });
      if (!sent.has(order.idempotencyKey)) sent.set(order.idempotencyKey, order);
      return Promise.resolve({ ok: true, providerRef: `mock-${order.idempotencyKey}` });
    },
    status(ref) { return Promise.resolve(ref.startsWith("mock-") ? "sent" : "unknown"); },
  };
}
