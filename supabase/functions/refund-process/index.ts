// =====================================================================
// refund-process: 관리자가 승인한 환불 요청을 처리 (관리자 로그인 필요)
//   요청 본문: { refundId: uuid, refundAccount?: {bank, number, holderName, holderPhoneNumber?} }
//   - 기본은 모의(mock) 처리: PG 를 부르지 않고 실제 돈이 움직이지 않는다.
//   - 실제 PG 취소는 DB 설정 refunds_live_enabled=true 와 환경변수 REFUNDS_LIVE=true 가 둘 다 있을 때만.
//   - 환불계좌 번호는 응답·로그·DB 에 남기지 않는다(DB 에는 은행·끝 4자리만).
//
// 환경변수: SUPABASE_URL, SUPABASE_ANON_KEY, SUPABASE_SERVICE_ROLE_KEY (자동)
//           실환불 시에만 PORTONE_API_SECRET, PORTONE_STORE_ID, PORTONE_ENV, REFUNDS_LIVE=true
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import { getPortOnePayment } from "../_shared/portone.ts";
import { processRefund, validateRefundAccount } from "../_shared/refund.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !anonKey || !serviceKey) return json({ error: "server_not_configured" }, 500);

  // 관리자 확인은 DB 함수(current_user_is_admin)로 서버에서
  const userClient = createClient(supabaseUrl, anonKey, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
  const { data: isAdmin, error: adminErr } = await userClient.rpc("current_user_is_admin");
  if (adminErr || isAdmin !== true) return json({ error: "forbidden" }, 403);

  let body: { refundId?: unknown; refundAccount?: unknown };
  try { body = await req.json(); } catch { return json({ error: "bad_request" }, 400); }
  if (typeof body.refundId !== "string" || !UUID_RE.test(body.refundId)) return json({ error: "bad_refund_id" }, 400);
  const account = body.refundAccount == null ? null : validateRefundAccount(body.refundAccount);
  if (body.refundAccount != null && !account) return json({ error: "bad_refund_account" }, 400);

  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  const { data: liveSetting } = await admin.from("app_settings").select("value").eq("key", "refunds_live_enabled").maybeSingle();
  const live = liveSetting?.value === true && Deno.env.get("REFUNDS_LIVE") === "true";
  const apiSecret = Deno.env.get("PORTONE_API_SECRET") ?? undefined;

  try {
    const result = await processRefund(body.refundId, account, {
      rpc: (fn, args) => admin.rpc(fn, args),
      mode: live ? "live" : "mock",
      apiSecret,
      storeId: Deno.env.get("PORTONE_STORE_ID") ?? undefined,
      env: Deno.env.get("PORTONE_ENV") ?? undefined,
      getPayment: apiSecret ? (id) => getPortOnePayment(id, apiSecret) : undefined,
      log: (msg, detail) => console.log("refund-process", msg, detail ?? {}),
    });
    return json({ result, mode: live ? "live" : "mock" });
  } catch (e) {
    console.error("refund-process 오류", body.refundId, e instanceof Error ? e.message : "unknown");
    return json({ result: "retry" }, 503);
  }
});
