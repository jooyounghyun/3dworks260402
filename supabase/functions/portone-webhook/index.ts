// =====================================================================
// portone-webhook: PortOne V2 웹훅 수신 (콘솔 웹훅 버전 2024-04-25, Content-Type application/json)
// 사용자가 결제 후 사이트로 돌아오지 않아도(모바일 앱 전환·창 닫힘) 서버가 결제를 확정한다.
// 원문 본문으로 서명(Standard Webhooks)을 먼저 확인하고, 본문 값은 믿지 않고 paymentId 로 PortOne API 를 다시 조회한다.
//
// 응답 규칙 (PortOne 은 2xx 가 아니면 다시 보낸다 — 재시도 횟수·간격은 콘솔/문서에서 "검증 필요")
//   401  서명·시각·헤더 오류 (위조·잘못된 시크릿)       → 재전송돼도 계속 거부
//   413  본문 64KB 초과
//   400  JSON 아님
//   200  처리 완료, 또는 영구적으로 무관한 이벤트(결제 외 이벤트·다른 상점·모르는 결제)
//   503  일시 오류(PortOne 조회·DB 오류) → PortOne 재전송으로 복구
//   500  서버 설정 누락
//
// 환경변수
//   PORTONE_API_SECRET       PortOne API Secret (V2)
//   PORTONE_WEBHOOK_SECRET   PortOne 콘솔 > 웹훅 설정의 시크릿 (whsec_...)
//   PORTONE_STORE_ID         (필수, 없으면 차단)
//   PORTONE_ENV              (필수) test | live. DB payment_environment 와 같아야 확정
//   SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY
// 배포 시 JWT 검증을 끈다:  supabase functions deploy portone-webhook --no-verify-jwt
//   (supabase/config.toml 에도 verify_jwt = false 로 적어둠)
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import {
  checkWebhook, ConfigError, getPortOnePayment, parseEnv, parseWebhookEvent, syncPayment, WEBHOOK_MAX_BODY_BYTES,
} from "../_shared/portone.ts";

const text = (body: string, status: number) => new Response(body, { status, headers: { "Content-Type": "text/plain" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return text("method not allowed", 405);

  const apiSecret = Deno.env.get("PORTONE_API_SECRET");
  const webhookSecret = Deno.env.get("PORTONE_WEBHOOK_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const storeId = Deno.env.get("PORTONE_STORE_ID");
  const env = parseEnv(Deno.env.get("PORTONE_ENV"));
  if (!env || !storeId || !apiSecret || !webhookSecret || !supabaseUrl || !serviceKey) {
    console.error("portone-webhook: 환경변수 누락");
    return text("server not configured", 500);
  }

  const declared = Number(req.headers.get("content-length") ?? "0");
  if (declared > WEBHOOK_MAX_BODY_BYTES) return text("payload too large", 413);
  const raw = await req.text();

  let failure;
  try {
    failure = await checkWebhook(webhookSecret, req.headers, raw);
  } catch (e) {
    if (e instanceof ConfigError) { console.error("portone-webhook: 시크릿 형식 오류"); return text("server not configured", 500); }
    throw e;
  }
  if (failure === "body_too_large") return text("payload too large", 413);
  if (failure) {
    console.warn("portone-webhook: 서명 검증 실패", failure);
    return text("invalid signature", 401);
  }

  let payload: unknown;
  try {
    payload = JSON.parse(raw);
  } catch {
    return text("bad request", 400);
  }

  const ev = parseWebhookEvent(payload, storeId);
  if (ev.kind === "ignore") {
    console.log("portone-webhook: 무시", ev.reason);
    return text("ignored", 200);
  }

  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });
  try {
    const result = await syncPayment(ev.paymentId, {
      getPayment: (id) => getPortOnePayment(id, apiSecret),
      rpc: (fn, args) => admin.rpc(fn, args),
      expectedStoreId: storeId,
      env,
    });
    console.log("portone-webhook", ev.type, ev.paymentId, result);
    // not_found(우리 DB 에 없는 결제)·store_mismatch 도 영구 무관 → 200
    return new Response(JSON.stringify({ result }), { status: 200, headers: { "Content-Type": "application/json" } });
  } catch (e) {
    console.error("portone-webhook 일시 오류", ev.paymentId, e instanceof Error ? e.message : "unknown");
    return text("temporary error", 503);
  }
});
