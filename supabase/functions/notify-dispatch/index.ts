// =====================================================================
// notify-dispatch: 알림 발송 대기열 처리 + 응답 없는 요청 재알림 (예약 실행 전용)
//   - 호출 인증: 헤더 x-dispatch-secret = 환경변수 NOTIFY_DISPATCH_SECRET (브라우저에서 부르지 않음)
//   - NOTIFY_MODE=live 일 때만 실제 OneSignal 발송. 그 밖에는 가짜 발송(기록만).
// 환경변수: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY(자동), NOTIFY_DISPATCH_SECRET,
//           실발송 시 NOTIFY_MODE=live, ONESIGNAL_APP_ID, ONESIGNAL_REST_API_KEY, SITE_URL
// 배포: supabase functions deploy notify-dispatch --no-verify-jwt (비밀 헤더로 인증)
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import { checkDispatchSecret, dispatchBatch } from "../_shared/notify.ts";

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
  if (!checkDispatchSecret(req.headers.get("x-dispatch-secret"), Deno.env.get("NOTIFY_DISPATCH_SECRET"))) {
    return new Response("forbidden", { status: 403 });
  }
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceKey) return new Response("server not configured", { status: 500 });
  const admin = createClient(supabaseUrl, serviceKey, { auth: { persistSession: false } });

  try {
    await admin.rpc("enqueue_delay_alerts");
    await admin.rpc("expire_virtual_accounts");
    const result = await dispatchBatch({
      rpc: (fn, args) => admin.rpc(fn, args),
      mode: Deno.env.get("NOTIFY_MODE") === "live" ? "live" : "fake",
      appId: Deno.env.get("ONESIGNAL_APP_ID") ?? undefined,
      apiKey: Deno.env.get("ONESIGNAL_REST_API_KEY") ?? undefined,
      siteUrl: Deno.env.get("SITE_URL") ?? undefined,
    });
    return new Response(JSON.stringify(result), { status: 200, headers: { "Content-Type": "application/json" } });
  } catch (e) {
    console.error("notify-dispatch 오류", e instanceof Error ? e.message : "unknown");
    return new Response("temporary error", { status: 503 });
  }
});
