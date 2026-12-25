// =====================================================================
// PortOne V2 서버 검증 공통 로직 (Deno Edge Function / Node 테스트 공용)
// - 외부 호출(fetch, DB rpc)은 인자로 받아서 테스트에서 가짜로 바꿀 수 있게 함
// - 결제 결과는 브라우저나 웹훅 본문을 믿지 않고, 항상 PortOne 결제 단건 조회 API 로 다시 확인
//   https://developers.portone.io/api/rest-v2/payment
// =====================================================================

export const PORTONE_API_BASE = "https://api.portone.io";

export interface PortOnePayment {
  id: string;
  status: string; // READY | PENDING | VIRTUAL_ACCOUNT_ISSUED | PAID | FAILED | PARTIAL_CANCELLED | CANCELLED
  storeId?: string;
  transactionId?: string;
  currency?: string;
  amount?: { total?: number; cancelled?: number };
  failure?: { reason?: string; pgMessage?: string };
  // 결제수단: PaymentMethodCard | PaymentMethodTransfer | PaymentMethodVirtualAccount ...
  method?: { type?: string; expiredAt?: string; bank?: string };
  // 채널: type 이 TEST / LIVE
  channel?: { type?: string; pgProvider?: string };
}

/** PortOne 결제수단 타입 → 우리 결제수단 코드. 모르는 수단은 UNKNOWN(매칭하지 않음). */
export function methodCode(p: PortOnePayment): string {
  switch (p.method?.type) {
    case "PaymentMethodCard": return "CARD";
    case "PaymentMethodTransfer": return "TRANSFER";
    case "PaymentMethodVirtualAccount": return "VIRTUAL_ACCOUNT";
    default: return "UNKNOWN";
  }
}

export class ConfigError extends Error {}

export type FetchLike = (input: string, init?: RequestInit) => Promise<Response>;

export type RpcLike = (
  fn: string,
  args: Record<string, unknown>,
) => PromiseLike<{ data: unknown; error: { message: string } | null }>;

export class PortOneApiError extends Error {
  readonly httpStatus: number;
  constructor(message: string, httpStatus: number) {
    super(message);
    this.httpStatus = httpStatus;
  }
}

/** PortOne 결제 단건 조회. 없는 결제면 null. 그 밖의 오류는 예외(재시도 대상). */
export async function getPortOnePayment(
  paymentId: string,
  apiSecret: string,
  fetchImpl: FetchLike = fetch,
): Promise<PortOnePayment | null> {
  const res = await fetchImpl(
    `${PORTONE_API_BASE}/payments/${encodeURIComponent(paymentId)}`,
    { headers: { Authorization: `PortOne ${apiSecret}` } },
  );
  if (res.status === 404) return null;
  if (!res.ok) {
    const text = await res.text().catch(() => "");
    throw new PortOneApiError(`PortOne 결제 조회 실패 (${res.status}) ${text.slice(0, 200)}`, res.status);
  }
  return (await res.json()) as PortOnePayment;
}

export type SyncResult =
  | "matched"
  | "already_paid"
  | "amount_mismatch"
  | "duplicate_paid"
  | "needs_review"
  | "invalid_state"
  | "not_found"
  | "store_mismatch"
  | "pending"
  | "failed"
  | "cancelled"
  | "refunded"
  | "already_refunded"
  | "partially_refunded"
  | "issued"
  | "already_issued";

export interface SyncDeps {
  getPayment: (paymentId: string) => Promise<PortOnePayment | null>;
  rpc: RpcLike;
  /** 필수. 비어 있으면 검증하지 않고 차단(ConfigError). */
  expectedStoreId: string | undefined;
}

const PAYMENT_ID_RE = /^pay-[0-9a-f]{32}$/;

export function isValidPaymentId(v: unknown): v is string {
  return typeof v === "string" && PAYMENT_ID_RE.test(v);
}

/**
 * PortOne 의 실제 결제 상태를 DB 에 반영한다.
 * 같은 paymentId 로 여러 번(브라우저 복귀·웹훅·재확인 버튼) 호출돼도 안전하다.
 * 금액 비교와 매칭 확정은 DB 함수 confirm_payment_match 가 한 트랜잭션에서 처리한다.
 */
export async function syncPayment(paymentId: string, deps: SyncDeps): Promise<SyncResult> {
  if (!deps.expectedStoreId) throw new ConfigError("PORTONE_STORE_ID 설정 누락: 결제 확인을 진행하지 않습니다.");
  const payment = await deps.getPayment(paymentId);
  if (!payment) return "not_found";

  // 상점 ID 가 없거나 다르면 확정하지 않음
  if (payment.storeId !== deps.expectedStoreId) {
    return "store_mismatch";
  }
  const channelType = typeof payment.channel?.type === "string" ? payment.channel.type : "UNKNOWN";

  switch (payment.status) {
    case "PAID": {
      const total = payment.amount?.total;
      const { data, error } = await deps.rpc("confirm_payment_match", {
        p_payment_id: paymentId,
        p_paid_amount: typeof total === "number" && Number.isSafeInteger(total) ? total : null,
        p_currency: payment.currency ?? null,
        p_pg_tx_id: payment.transactionId ?? null,
        p_portone_status: payment.status,
        p_method: methodCode(payment),
        p_channel_type: channelType,
      });
      if (error) throw new Error(`confirm_payment_match 실패: ${error.message}`);
      return data as SyncResult;
    }
    case "VIRTUAL_ACCOUNT_ISSUED": {
      // 가상계좌 발급은 결제가 아님: 입금 대기 상태와 기한만 기록
      const total = payment.amount?.total;
      const { data, error } = await deps.rpc("record_virtual_account_issued", {
        p_payment_id: paymentId,
        p_amount: typeof total === "number" && Number.isSafeInteger(total) ? total : null,
        p_currency: payment.currency ?? null,
        p_expires_at: payment.method?.expiredAt ?? null,
        p_bank: methodCode(payment) === "VIRTUAL_ACCOUNT" ? (payment.method?.bank ?? null) : null,
        p_channel_type: channelType,
      });
      if (error) throw new Error(`record_virtual_account_issued 실패: ${error.message}`);
      return data as SyncResult;
    }
    case "FAILED": {
      const { error } = await deps.rpc("mark_payment_failed", {
        p_payment_id: paymentId,
        p_portone_status: payment.status,
        p_reason: payment.failure?.reason ?? payment.failure?.pgMessage ?? null,
      });
      if (error) throw new Error(`mark_payment_failed 실패: ${error.message}`);
      return "failed";
    }
    case "CANCELLED":
    case "PARTIAL_CANCELLED": {
      // 결제 전 취소는 cancelled, 확정된 결제의 취소는 환불(refunded / partially_refunded)로 기록
      const cancelled = payment.amount?.cancelled;
      const { data, error } = await deps.rpc("record_pg_cancellation", {
        p_payment_id: paymentId,
        p_portone_status: payment.status,
        p_cancelled_amount: typeof cancelled === "number" && Number.isSafeInteger(cancelled) ? cancelled : null,
        p_reason: null,
      });
      if (error) throw new Error(`record_pg_cancellation 실패: ${error.message}`);
      return data as SyncResult;
    }
    default:
      // READY, PAY_PENDING 등은 확정하지 않음
      return "pending";
  }
}

// ---------------------------------------------------------------------
// 웹훅 서명 검증 (PortOne V2 웹훅 = Standard Webhooks 규격)
//   헤더: webhook-id, webhook-timestamp, webhook-signature ("v1,<base64>" 공백 구분 여러 개)
//   서명 대상: `${id}.${timestamp}.${body}`, 키: 시크릿("whsec_" 뒤 base64 디코드)
// ---------------------------------------------------------------------
function base64ToBytes(b64: string): Uint8Array<ArrayBuffer> {
  const bin = atob(b64);
  const out = new Uint8Array(new ArrayBuffer(bin.length));
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function bytesToBase64(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s);
}

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function signWebhook(secret: string, id: string, timestamp: string, body: string): Promise<string> {
  const keyBytes = base64ToBytes(secret.startsWith("whsec_") ? secret.slice(6) : secret);
  const key = await crypto.subtle.importKey("raw", keyBytes, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${id}.${timestamp}.${body}`));
  return bytesToBase64(new Uint8Array(sig));
}

export async function verifyWebhook(
  secret: string,
  headers: { get(name: string): string | null },
  body: string,
  nowSeconds: number = Math.floor(Date.now() / 1000),
  toleranceSeconds = 300,
): Promise<boolean> {
  const id = headers.get("webhook-id");
  const timestamp = headers.get("webhook-timestamp");
  const signatureHeader = headers.get("webhook-signature");
  if (!id || !timestamp || !signatureHeader) return false;
  const ts = Number(timestamp);
  if (!Number.isFinite(ts) || Math.abs(nowSeconds - ts) > toleranceSeconds) return false;
  const expected = await signWebhook(secret, id, timestamp, body);
  return signatureHeader
    .split(" ")
    .map((part) => part.split(","))
    .some(([version, sig]) => version === "v1" && typeof sig === "string" && timingSafeEqual(sig, expected));
}

/** 웹훅 본문에서 paymentId 만 꺼낸다(나머지 값은 믿지 않고 API 로 재조회). */
export function paymentIdFromWebhook(payload: unknown): string | null {
  if (!payload || typeof payload !== "object") return null;
  const p = payload as { type?: unknown; data?: { paymentId?: unknown } };
  if (typeof p.type !== "string" || !p.type.startsWith("Transaction.")) return null;
  const id = p.data?.paymentId;
  return typeof id === "string" ? id : null;
}
