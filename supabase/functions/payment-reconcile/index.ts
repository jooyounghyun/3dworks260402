// =====================================================================
// payment-reconcile: 웹훅이 유실된 결제를 PortOne 에 다시 조회해 반영 (관리자 로그인 필요)
//   - 기한 지난 가상계좌 만료 처리 → 확정 안 된 최근 결제 최대 50건 재조회 → 결과 건수만 응답
//   - 응답에 결제 상세·PG 원문은 넣지 않는다
// 환경변수: SUPABASE_URL, SUPABASE_ANON_KEY, SUPABASE_SERVICE_ROLE_KEY (자동)
//           PORTONE_API_SECRET, PORTONE_STORE_ID, PORTONE_ENV (test | live)
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import { ConfigError, getPortOnePayment, reconcilePayments } from "../_shared/portone.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const apiSecret = Deno.env.get("PORTONE_API_SECRET");
  if (!supabaseUrl || !anonKey || !serviceKey || !apiSecret) return json({ error: "server_not_configured" }, 500);

  const userClient = createClient(supabaseUrl, anonKey, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
  const { data: isAdmin, error: adminErr } = await userClient.rpc("current_user_is_admin");
  if (adminErr || isAdmin !== true) return json({ error: "forbidden" }, 403);

  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  try {
    const summary = await reconcilePayments({
      getPayment: (id) => getPortOnePayment(id, apiSecret),
      rpc: (fn, args) => admin.rpc(fn, args),
      expectedStoreId: Deno.env.get("PORTONE_STORE_ID"),
      env: Deno.env.get("PORTONE_ENV"),
    });
    return json(summary);
  } catch (e) {
    if (e instanceof ConfigError) return json({ error: "server_not_configured" }, 500);
    console.error("payment-reconcile 오류", e instanceof Error ? e.message : "unknown");
    return json({ error: "temporary_error" }, 503);
  }
});
