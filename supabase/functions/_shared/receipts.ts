// =====================================================================
// 현금영수증 · 세금계산서 어댑터 — 잠금(미구현)
//   현금영수증: PortOne V2 에 결제 연동 현금영수증(/payments/{id}/cash-receipt) 과
//              단독 발급(/cash-receipts) 경로가 있다(@portone/server-sdk 0.21 기준).
//              KG이니시스 가상계좌는 결제창에서 cashReceiptType 지정 가능.
//   세금계산서: 발행 주체(플랫폼 수수료분 / 공사대금분), 발행 시점, 연동 업체가 정해지지 않았다.
//   → 사업자 정보·발행 정책이 정해지기 전에는 호출하지 않는다. 대표 결정 항목: docs/rev-002-003-fixed-wage.md
// =====================================================================
export type ReceiptKind = "cash_receipt" | "tax_invoice";

export class ReceiptLockedError extends Error {
  constructor(kind: ReceiptKind) {
    super(`${kind === "cash_receipt" ? "현금영수증" : "세금계산서"} 발급은 사업자 정보·정책 확정 전까지 잠겨 있습니다.`);
  }
}

export function issueReceipt(kind: ReceiptKind, _paymentId: string): Promise<never> {
  return Promise.reject(new ReceiptLockedError(kind));
}
