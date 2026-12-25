// =====================================================================
// payment-complete: 결제창 종료 후(PC 응답 / 모바일 리디렉트 복귀 / "결제 확인" 버튼)
// 브라우저가 paymentId 만 보내면, 서버가 PortOne 에 직접 조회해 금액을 검증하고 매칭을 확정한다.
//
// 필요한 환경변수 (Supabase 대시보드 > Edge Functions > Secrets, 코드·저장소에 넣지 말 것)
//   PORTONE_API_SECRET   PortOne 콘솔 > 결제 연동 > API Secret (V2)
//   PORTONE_STORE_ID     (필수) 상점 ID. 없으면 결제 확인을 진행하지 않음(차단)
//   SUPABASE_URL / SUPABASE_ANON_KEY / SUPABASE_SERVICE_ROLE_KEY  (Supabase 가 자동 제공)
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import { getPortOnePayment, isValidPaymentId, PortOneApiError, syncPayment } from "../_shared/portone.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

const MESSAGES: Record<string, string> = {
  matched: "결제가 확인되어 매칭이 확정되었습니다.",
  already_paid: "이미 결제가 확인된 의뢰입니다.",
  pending: "결제가 아직 완료되지 않았습니다. 잠시 후 다시 확인해주세요.",
  failed: "결제가 완료되지 않았습니다.",
  amount_mismatch: "결제 금액이 주문 금액과 달라 확정하지 않았습니다. 고객센터로 문의해주세요.",
  duplicate_paid: "이미 다른 결제로 확정된 의뢰입니다. 중복 결제는 확인 후 환불해드립니다.",
  needs_review: "결제는 확인되었지만 확인이 필요한 상태입니다. 담당자가 확인 후 연락드릴게요.",
  store_mismatch: "결제 정보를 확인할 수 없습니다. 고객센터로 문의해주세요.",
  not_found: "결제 정보를 찾을 수 없습니다.",
  invalid_state: "처리할 수 없는 결제 상태입니다. 고객센터로 문의해주세요.",
  cancelled: "결제가 취소되었습니다.",
  refunded: "결제가 환불(취소) 처리되었습니다.",
  already_refunded: "이미 환불(취소)된 결제입니다.",
  partially_refunded: "결제 금액 일부가 환불되었습니다. 담당자가 확인 후 연락드릴게요.",
  issued: "가상계좌가 발급되었습니다. 입금 기한 안에 입금하시면 확인 후 매칭이 확정됩니다.",
  already_issued: "가상계좌 입금을 기다리고 있습니다. 입금이 확인되면 매칭이 확정됩니다.",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const apiSecret = Deno.env.get("PORTONE_API_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const storeId = Deno.env.get("PORTONE_STORE_ID");
  if (!storeId || !apiSecret || !supabaseUrl || !anonKey || !serviceKey) {
    console.error("payment-complete: 환경변수 누락");
    return json({ error: "server_not_configured" }, 500);
  }

  // 1) 로그인 사용자 확인
  const authHeader = req.headers.get("Authorization") ?? "";
  const userClient = createClient(supabaseUrl, anonKey, { global: { headers: { Authorization: authHeader } } });
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData?.user) return json({ error: "unauthorized" }, 401);

  // 2) 입력 확인
  let body: { paymentId?: unknown };
  try {
    body = await req.json();
  } catch {
    return json({ error: "bad_request" }, 400);
  }
  if (!isValidPaymentId(body.paymentId)) return json({ error: "bad_payment_id" }, 400);
  const paymentId = body.paymentId;

  // 3) 본인 결제인지 확인 (service_role 로 조회)
  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  const { data: row, error: rowError } = await admin
    .from("payments")
    .select("user_id, request_id")
    .eq("payment_id", paymentId)
    .maybeSingle();
  if (rowError) return json({ error: "db_error" }, 500);
  // 본인 결제가 아니면 관리자만 허용 (관리자 화면의 "PG 상태 재확인")
  let allowed = !!row && row.user_id === userData.user.id;
  if (row && !allowed) {
    const { data: me } = await admin.from("profiles").select("is_admin").eq("id", userData.user.id).maybeSingle();
    allowed = !!me?.is_admin;
  }
  if (!row || !allowed) return json({ result: "not_found", message: MESSAGES.not_found }, 404);

  // 4) PortOne 조회 → DB 에서 원자적 확정
  try {
    const result = await syncPayment(paymentId, {
      getPayment: (id) => getPortOnePayment(id, apiSecret),
      rpc: (fn, args) => admin.rpc(fn, args),
      expectedStoreId: storeId,
    });
    if (["amount_mismatch", "duplicate_paid", "needs_review", "store_mismatch", "invalid_state", "partially_refunded"].includes(result)) {
      console.warn("payment-complete: 확인 필요", { paymentId, result });
    }
    return json({ result, requestId: row.request_id, message: MESSAGES[result] ?? "" });
  } catch (e) {
    console.error("payment-complete 오류", paymentId, e);
    const status = e instanceof PortOneApiError && e.httpStatus < 500 ? 502 : 503;
    return json({ result: "retry", message: "결제 확인 중 일시적인 문제가 발생했습니다. 잠시 후 다시 확인해주세요." }, status);
  }
});
