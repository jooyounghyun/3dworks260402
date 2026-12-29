// =====================================================================
// PortOne V2 서버 검증 공통 로직 (Deno Edge Function / Node 테스트 공용)
// - 외부 호출(fetch, DB rpc)은 인자로 받아서 테스트에서 가짜로 바꿀 수 있게 함
// - 결제 결과는 브라우저나 웹훅 본문을 믿지 않고, 항상 PortOne 결제 단건 조회 API 로 다시 확인
//   https://developers.portone.io/api/rest-v2/payment
// =====================================================================

export const PORTONE_API_BASE = "https://api.portone.io";

/**
 * PortOne API 주소. 로컬 격리 통합 테스트(tests/local-supabase)에서만 모의 PortOne 서버로 바꿀 수 있다.
 * 바꾸는 조건(모두 만족): PORTONE_ENV=test, SUPABASE_URL 이 로컬 스택(kong:8000/127.0.0.1),
 * PORTONE_API_BASE_OVERRIDE 가 http://host.docker.internal:<port> 또는 http://127.0.0.1:<port>.
 * 하나라도 아니면 공식 주소. (운영·호스팅 프로젝트에서는 SUPABASE_URL 이 로컬이 아니므로 바뀌지 않음)
 */
export function portoneApiBase(env: (k: string) => string | undefined = denoEnv): string {
  const o = env("PORTONE_API_BASE_OVERRIDE");
  if (!o) return PORTONE_API_BASE;
  const localStack = /^http:\/\/(kong:8000|127\.0\.0\.1:\d+|localhost:\d+)$/.test(env("SUPABASE_URL") ?? "");
  const localMock = /^http:\/\/(host\.docker\.internal|127\.0\.0\.1):\d{2,5}$/.test(o);
  return env("PORTONE_ENV") === "test" && localStack && localMock ? o : PORTONE_API_BASE;
}
function denoEnv(k: string): string | undefined {
  // deno-lint-ignore no-explicit-any
  const d = (globalThis as any).Deno;
  try { return d?.env?.get(k); } catch { return undefined; }
}

// 필드 이름은 @portone/server-sdk 0.21 타입 정의(PaidPayment, VirtualAccountIssuedPayment,
// PaymentMethodVirtualAccount, SelectedChannel) 기준. 공식 문서 사이트는 이 개발 환경에서 접속되지 않아 "검증 필요".
export interface PortOnePayment {
  id: string;
  status: string; // READY | PENDING | VIRTUAL_ACCOUNT_ISSUED | PAID | FAILED | PARTIAL_CANCELLED | CANCELLED
  storeId?: string;
  transactionId?: string;
  currency?: string;
  amount?: { total?: number; cancelled?: number; paid?: number };
  paidAt?: string;
  failure?: { reason?: string; pgMessage?: string };
  // 결제수단: PaymentMethodCard | PaymentMethodTransfer | PaymentMethodVirtualAccount ...
  method?: {
    type?: string;
    expiredAt?: string;
    issuedAt?: string;
    bank?: string;
    accountNumber?: string;
    remitteeName?: string;
  };
  // 채널: type 이 TEST / LIVE, key 는 결제창에 넘긴 채널 키, pgProvider 예: INICIS_V2
  channel?: { type?: string; id?: string; key?: string; pgProvider?: string; pgMerchantId?: string };
  pgResponse?: string; // 원문 응답: 저장·전달하지 않음
}

export type PaymentEnv = "test" | "live";

export function parseEnv(v: string | undefined): PaymentEnv | null {
  return v === "test" || v === "live" ? v : null;
}

const str = (v: unknown): string | null => (typeof v === "string" && v.length > 0 && v.length <= 200 ? v : null);

/**
 * DB 함수에 넘길 검증 정보(p_pg). PortOne 단건 조회 결과에서 필요한 값만 뽑는다.
 * 원문 PG 응답·계좌번호·고객 정보는 넣지 않는다.
 * 값이 없으면 null 로 두고, DB(pg_identity_problem)가 "없음 = 불일치"로 처리한다(fail-closed).
 */
export function pgSnapshot(p: PortOnePayment, env: PaymentEnv): Record<string, string | number | null> {
  const isVa = p.method?.type === "PaymentMethodVirtualAccount";
  const amt = (v: unknown) => (typeof v === "number" && Number.isSafeInteger(v) ? v : null);
  return {
    env,
    id: str(p.id),
    store_id: str(p.storeId),
    channel_type: p.channel?.type === "TEST" || p.channel?.type === "LIVE" ? p.channel.type : null,
    channel_key: str(p.channel?.key),
    pg_provider: str(p.channel?.pgProvider),
    method: methodCode(p),
    currency: str(p.currency),
    amount_total: amt(p.amount?.total),
    amount_paid: amt(p.amount?.paid),
    amount_cancelled: amt(p.amount?.cancelled),
    paid_at: str(p.paidAt),
    va_expires_at: isVa ? str(p.method?.expiredAt) : null,
    va_issued_at: isVa ? str(p.method?.issuedAt) : null,
    va_bank: isVa ? str(p.method?.bank) : null,
  };
}

/** 입금 안내(결제한 본인에게만, 그때그때 PortOne 에서 조회해 전달. DB·로그에 저장하지 않음) */
export interface DepositInfo { bank: string | null; accountNumber: string | null; remitteeName: string | null; expiredAt: string | null }
export function depositInfo(p: PortOnePayment | null): DepositInfo | null {
  if (!p || p.status !== "VIRTUAL_ACCOUNT_ISSUED" || p.method?.type !== "PaymentMethodVirtualAccount") return null;
  return {
    bank: str(p.method.bank),
    accountNumber: str(p.method.accountNumber),
    remitteeName: str(p.method.remitteeName),
    expiredAt: str(p.method.expiredAt),
  };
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

/**
 * 운영 로그용: 오류 종류·HTTP 상태와 내부 사건 ID 만 남긴다(PG 응답 원문·개인정보를 로그에 쓰지 않음).
 * 반환값(사건 ID)은 사용자 응답이나 관리자 화면에서 문의 번호로 쓸 수 있다.
 */
export function logIncident(tag: string, e: unknown, extra: Record<string, string | number | null> = {}): string {
  const id = crypto.randomUUID().slice(0, 8);
  const kind = e instanceof PortOneApiError ? "portone_api" : e instanceof ConfigError ? "config" : e instanceof Error ? "internal" : "unknown";
  const http = e instanceof PortOneApiError ? e.httpStatus : null;
  console.error(tag, JSON.stringify({ incident: id, kind, http, ...extra }));
  return id;
}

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
    `${portoneApiBase()}/payments/${encodeURIComponent(paymentId)}`,
    { headers: { Authorization: `PortOne ${apiSecret}` } },
  );
  if (res.status === 404) return null;
  if (!res.ok) {
    // 응답 본문(PG 원문이 섞일 수 있음)은 읽지 않고 버린다. 상태 코드만 남긴다.
    await res.body?.cancel().catch(() => {});
    throw new PortOneApiError(`PortOne 결제 조회 실패 (HTTP ${res.status})`, res.status);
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
  /** 필수. Edge 비밀 설정 PORTONE_ENV (test | live). DB 의 payment_environment 와 같아야 확정된다. */
  env: string | undefined;
}

const PAYMENT_ID_RE = /^pay-[0-9a-f]{32}$/;

export function isValidPaymentId(v: unknown): v is string {
  return typeof v === "string" && PAYMENT_ID_RE.test(v);
}

const safeInt = (v: unknown) => (typeof v === "number" && Number.isSafeInteger(v) ? v : null);

export interface SyncOutcome { result: SyncResult; payment: PortOnePayment | null }

/**
 * PortOne 의 실제 결제 상태를 DB 에 반영한다.
 * 같은 paymentId 로 여러 번(브라우저 복귀·웹훅·재확인 버튼) 호출돼도 안전하다.
 * 금액·결제 ID·상점·채널(종류·키)·PG사·결제수단·환경 비교와 매칭 확정은 DB 함수가 한 트랜잭션에서 처리한다.
 */
export async function syncPaymentDetailed(paymentId: string, deps: SyncDeps): Promise<SyncOutcome> {
  if (!deps.expectedStoreId) throw new ConfigError("PORTONE_STORE_ID 설정 누락: 결제 확인을 진행하지 않습니다.");
  const env = parseEnv(deps.env);
  if (!env) throw new ConfigError("PORTONE_ENV 설정 누락(test | live): 결제 확인을 진행하지 않습니다.");
  const payment = await deps.getPayment(paymentId);
  if (!payment) return { result: "not_found", payment: null };

  // 상점 ID 가 없거나 다르면 DB 를 건드리지 않음(우리 상점 결제가 아님)
  if (payment.storeId !== deps.expectedStoreId) {
    return { result: "store_mismatch", payment: null };
  }
  const pg = pgSnapshot(payment, env);
  const call = async (fn: string, args: Record<string, unknown>) => {
    const { data, error } = await deps.rpc(fn, { ...args, p_pg: pg });
    if (error) throw new Error(`${fn} 실패: ${error.message}`);
    return data as SyncResult;
  };

  let result: SyncResult;
  switch (payment.status) {
    case "PAID":
      result = await call("confirm_payment_match", {
        p_payment_id: paymentId,
        p_paid_amount: safeInt(payment.amount?.total),
        p_currency: payment.currency ?? null,
        p_pg_tx_id: payment.transactionId ?? null,
        p_portone_status: payment.status,
      });
      break;
    case "VIRTUAL_ACCOUNT_ISSUED":
      // 가상계좌 발급은 결제가 아님: 입금 대기 상태와 기한만 기록(계좌번호는 저장하지 않음)
      result = await call("record_virtual_account_issued", {
        p_payment_id: paymentId,
        p_amount: safeInt(payment.amount?.total),
        p_currency: payment.currency ?? null,
      });
      break;
    case "FAILED": {
      const r = await call("mark_payment_failed", {
        p_payment_id: paymentId,
        p_portone_status: payment.status,
        p_reason: payment.failure?.reason ?? payment.failure?.pgMessage ?? null,
      });
      result = r === "needs_review" ? "needs_review" : "failed";
      break;
    }
    case "CANCELLED":
    case "PARTIAL_CANCELLED":
      // 결제 전 취소는 cancelled, 확정된 결제의 취소는 환불(refunded / partially_refunded)로 기록
      result = await call("record_pg_cancellation", {
        p_payment_id: paymentId,
        p_portone_status: payment.status,
        p_cancelled_amount: safeInt(payment.amount?.cancelled),
        p_reason: null,
      });
      break;
    default:
      // READY, PAY_PENDING 등은 확정하지 않음
      result = "pending";
  }
  return { result, payment };
}

export async function syncPayment(paymentId: string, deps: SyncDeps): Promise<SyncResult> {
  return (await syncPaymentDetailed(paymentId, deps)).result;
}

/**
 * 웹훅 유실 대비: 확정되지 않은 결제를 PortOne 에 다시 조회해 반영한다(관리자 실행 / 예약 실행).
 * 먼저 기한 지난 가상계좌를 만료 처리한다. 한 건 실패가 나머지를 막지 않는다.
 */
export async function reconcilePayments(deps: SyncDeps, limit = 50): Promise<{ checked: number; results: Record<string, number>; errors: number }> {
  if (!deps.expectedStoreId || !parseEnv(deps.env)) throw new ConfigError("PORTONE_STORE_ID / PORTONE_ENV 설정 누락");
  const exp = await deps.rpc("expire_virtual_accounts", {});
  if (exp.error) throw new Error(`expire_virtual_accounts 실패: ${exp.error.message}`);
  const { data, error } = await deps.rpc("payments_to_reconcile", { p_limit: limit });
  if (error) throw new Error(`payments_to_reconcile 실패: ${error.message}`);
  const rows = Array.isArray(data) ? (data as Array<{ payment_id?: unknown }>) : [];
  const results: Record<string, number> = {};
  let errors = 0;
  for (const row of rows) {
    if (!isValidPaymentId(row.payment_id)) continue;
    try {
      const r = await syncPayment(row.payment_id, deps);
      results[r] = (results[r] ?? 0) + 1;
    } catch {
      errors++;
    }
  }
  return { checked: rows.length, results, errors };
}

// ---------------------------------------------------------------------
// 웹훅 서명 검증 (PortOne V2 웹훅 = Standard Webhooks 규격)
//   헤더: webhook-id, webhook-timestamp, webhook-signature ("v1,<base64>" 공백 구분 여러 개)
//   서명 대상: `${id}.${timestamp}.${body 원문}`, 키: 시크릿("whsec_" 뒤 base64 디코드), HMAC-SHA256
//   허용 시각 차이 ±5분. @portone/server-sdk 0.21 webhook.verify 와 같은 규칙(테스트에서 교차 확인).
// ---------------------------------------------------------------------
export const WEBHOOK_MAX_BODY_BYTES = 64 * 1024;
export const WEBHOOK_TOLERANCE_SECONDS = 5 * 60;

function base64ToBytes(b64: string): Uint8Array<ArrayBuffer> | null {
  try {
    const bin = atob(b64);
    const out = new Uint8Array(new ArrayBuffer(bin.length));
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

function bytesToBase64(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s);
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

async function hmac(secret: string, id: string, timestamp: string, body: string): Promise<Uint8Array> {
  const keyBytes = base64ToBytes(secret.startsWith("whsec_") ? secret.slice(6) : secret);
  if (!keyBytes || keyBytes.length === 0) throw new ConfigError("PORTONE_WEBHOOK_SECRET 형식 오류");
  const key = await crypto.subtle.importKey("raw", keyBytes, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${id}.${timestamp}.${body}`)));
}

export async function signWebhook(secret: string, id: string, timestamp: string, body: string): Promise<string> {
  return bytesToBase64(await hmac(secret, id, timestamp, body));
}

export type WebhookFailure =
  | "missing_headers" | "bad_id" | "bad_timestamp" | "timestamp_too_old" | "timestamp_too_new"
  | "body_too_large" | "no_matching_signature";

/** 실패 사유를 돌려준다(성공이면 null). 시크릿 형식이 잘못되면 ConfigError. */
export async function checkWebhook(
  secret: string,
  headers: { get(name: string): string | null },
  body: string,
  nowSeconds: number = Math.floor(Date.now() / 1000),
): Promise<WebhookFailure | null> {
  const id = headers.get("webhook-id");
  const timestamp = headers.get("webhook-timestamp");
  const signatureHeader = headers.get("webhook-signature");
  if (!id || !timestamp || !signatureHeader) return "missing_headers";
  // 같은 헤더가 여러 번 오면(Headers 가 ", " 로 합침) 거부. id 는 출력 가능한 ASCII 256자 이내
  if (id.length > 256 || !/^[\x21-\x7e]+$/.test(id)) return "bad_id";
  if (!/^[0-9]{1,12}$/.test(timestamp)) return "bad_timestamp";
  if (new TextEncoder().encode(body).length > WEBHOOK_MAX_BODY_BYTES) return "body_too_large";
  const ts = Number(timestamp);
  if (nowSeconds - ts > WEBHOOK_TOLERANCE_SECONDS) return "timestamp_too_old";
  if (ts > nowSeconds + WEBHOOK_TOLERANCE_SECONDS) return "timestamp_too_new";
  const expected = await hmac(secret, id, timestamp, body);
  for (const part of signatureHeader.split(" ")) {
    const [version, sig] = part.split(",", 3);
    if (version !== "v1" || !sig) continue;
    const decoded = base64ToBytes(sig);
    if (decoded && bytesEqual(decoded, expected)) return null;
  }
  return "no_matching_signature";
}

export async function verifyWebhook(
  secret: string,
  headers: { get(name: string): string | null },
  body: string,
  nowSeconds: number = Math.floor(Date.now() / 1000),
): Promise<boolean> {
  return (await checkWebhook(secret, headers, body, nowSeconds)) === null;
}

export type WebhookEvent =
  | { kind: "payment"; paymentId: string; type: string }
  | { kind: "ignore"; reason: string };

/**
 * 웹훅 본문에서 처리할 paymentId 만 꺼낸다(나머지 값은 믿지 않고 API 로 재조회).
 * 결제 이벤트가 아니거나, 형식이 다르거나, 다른 상점 이벤트면 무시(200, 재전송 불필요).
 */
export function parseWebhookEvent(payload: unknown, expectedStoreId: string): WebhookEvent {
  if (!payload || typeof payload !== "object") return { kind: "ignore", reason: "not_object" };
  const p = payload as { type?: unknown; data?: { paymentId?: unknown; storeId?: unknown } };
  if (typeof p.type !== "string" || !p.type.startsWith("Transaction.")) return { kind: "ignore", reason: "not_transaction" };
  const id = p.data?.paymentId;
  if (!isValidPaymentId(id)) return { kind: "ignore", reason: "unknown_payment_id_format" };
  if (typeof p.data?.storeId === "string" && p.data.storeId !== expectedStoreId) return { kind: "ignore", reason: "other_store" };
  return { kind: "payment", paymentId: id, type: p.type };
}

/** 하위 호환: paymentId 만 */
export function paymentIdFromWebhook(payload: unknown): string | null {
  if (!payload || typeof payload !== "object") return null;
  const p = payload as { type?: unknown; data?: { paymentId?: unknown } };
  if (typeof p.type !== "string" || !p.type.startsWith("Transaction.")) return null;
  const id = p.data?.paymentId;
  return typeof id === "string" ? id : null;
}
