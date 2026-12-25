// =====================================================================
// portone-webhook: PortOne V2 웹훅 수신
// 사용자가 결제 후 사이트로 돌아오지 않아도(모바일 앱 전환·창 닫힘) 서버가 결제를 확정한다.
// 본문 값은 믿지 않고, 서명 확인 후 paymentId 로 PortOne API 를 다시 조회한다.
//
// 환경변수
//   PORTONE_API_SECRET       PortOne API Secret (V2)
//   PORTONE_WEBHOOK_SECRET   PortOne 콘솔 > 웹훅 설정의 시크릿 (whsec_...)
//   PORTONE_STORE_ID         (필수, 없으면 차단)
//   SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY
// 배포 시 JWT 검증을 끈다:  supabase functions deploy portone-webhook --no-verify-jwt
//   (supabase/config.toml 에도 verify_jwt = false 로 적어둠)
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import { getPortOnePayment, paymentIdFromWebhook, syncPayment, verifyWebhook } from "../_shared/portone.ts";

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method not allowed", { status: 405 });

  const apiSecret = Deno.env.get("PORTONE_API_SECRET");
  const webhookSecret = Deno.env.get("PORTONE_WEBHOOK_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const storeId = Deno.env.get("PORTONE_STORE_ID");
  if (!storeId || !apiSecret || !webhookSecret || !supabaseUrl || !serviceKey) {
    console.error("portone-webhook: 환경변수 누락");
    return new Response("server not configured", { status: 500 });
  }

  const raw = await req.text();
  if (!(await verifyWebhook(webhookSecret, req.headers, raw))) {
    return new Response("invalid signature", { status: 401 });
  }

  let payload: unknown;
  try {
    payload = JSON.parse(raw);
  } catch {
    return new Response("bad request", { status: 400 });
  }

  const paymentId = paymentIdFromWebhook(payload);
  if (!paymentId) return new Response("ignored", { status: 200 }); // 결제 외 이벤트

  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  try {
    const result = await syncPayment(paymentId, {
      getPayment: (id) => getPortOnePayment(id, apiSecret),
      rpc: (fn, args) => admin.rpc(fn, args),
      expectedStoreId: storeId,
    });
    console.log("portone-webhook", paymentId, result);
    return new Response(JSON.stringify({ result }), { status: 200, headers: { "Content-Type": "application/json" } });
  } catch (e) {
    // 5xx 를 돌려주면 PortOne 이 웹훅을 다시 보낸다
    console.error("portone-webhook 오류", paymentId, e);
    return new Response("temporary error", { status: 503 });
  }
});
