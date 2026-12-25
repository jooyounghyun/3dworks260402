// =====================================================================
// 알림 발송기 공통 로직 (notify-dispatch 함수 / 테스트 공용)
//   - 대상·문구는 DB(notification_outbox)가 정한다. 이 코드는 받은 대로만 보낸다.
//   - OneSignal 대상 지정: external_id = 회원 id (브라우저에서 OneSignal.login(회원 id) 로 연결)
//     브라우저 태그(addTags)는 대상 결정에 쓰지 않는다.
//   - 잠금화면 문구: DB 가 넣은 일반 문구만(주소·이름·금액 없음)
//   - mode 가 "live" 가 아니면 실제로 보내지 않는다(가짜 발송기). 기본은 fake.
// OneSignal REST: POST https://api.onesignal.com/notifications , Authorization: Key <REST API Key>
//   (이 개발 환경에서는 OneSignal 문서에 접속하지 못해, 실발송 전 콘솔·문서에서 형식 재확인 필요)
// =====================================================================
import type { FetchLike, RpcLike } from "./portone.ts";

export interface OutboxRow {
  id: number;
  user_id: string;
  push_title: string;
  push_body: string;
  link: string | null;
  attempts: number;
}

export interface DispatchDeps {
  rpc: RpcLike;
  mode: "fake" | "live";
  appId?: string;
  apiKey?: string;
  siteUrl?: string;
  fetchImpl?: FetchLike;
  fakeSent?: Array<Record<string, unknown>>;
}

export const ONESIGNAL_API = "https://api.onesignal.com/notifications";

export function buildOneSignalBody(row: OutboxRow, appId: string, siteUrl: string): Record<string, unknown> {
  const url = row.link && row.link.startsWith("/") ? siteUrl.replace(/\/$/, "") + row.link : siteUrl;
  return {
    app_id: appId,
    target_channel: "push",
    include_aliases: { external_id: [row.user_id] },
    headings: { ko: row.push_title, en: row.push_title },
    contents: { ko: row.push_body, en: row.push_body },
    url,
    // 같은 알림 재전송 시 OneSignal 쪽 중복 방지 키
    idempotency_key: `outbox-${row.id}`,
  };
}

export async function dispatchBatch(deps: DispatchDeps, limit = 50): Promise<{ sent: number; failed: number }> {
  const { data, error } = await deps.rpc("claim_notification_batch", { p_limit: limit });
  if (error) throw new Error(`claim_notification_batch 실패: ${error.message}`);
  const rows = (data ?? []) as OutboxRow[];
  let sent = 0, failed = 0;
  for (const row of rows) {
    let ok = false;
    let err: string | null = null;
    if (deps.mode !== "live") {
      deps.fakeSent?.push(buildOneSignalBody(row, "fake-app", deps.siteUrl ?? "https://example.invalid"));
      ok = true;
    } else if (!deps.appId || !deps.apiKey || !deps.siteUrl) {
      err = "OneSignal 설정 누락";
    } else {
      try {
        const res = await (deps.fetchImpl ?? fetch)(ONESIGNAL_API, {
          method: "POST",
          headers: { Authorization: `Key ${deps.apiKey}`, "Content-Type": "application/json" },
          body: JSON.stringify(buildOneSignalBody(row, deps.appId, deps.siteUrl)),
        });
        ok = res.ok;
        if (!ok) err = `OneSignal ${res.status}`;
      } catch (_e) {
        err = "OneSignal 호출 실패(네트워크)";
      }
    }
    const fin = await deps.rpc("finish_notification", { p_id: row.id, p_ok: ok, p_error: err });
    if (fin.error) throw new Error(`finish_notification 실패: ${fin.error.message}`);
    if (ok) sent++; else failed++;
  }
  return { sent, failed };
}

/** 발송기 호출 인증: 예약 실행(cron)이 보내는 비밀 헤더. 길이 고정 비교. */
export function checkDispatchSecret(header: string | null, secret: string | undefined): boolean {
  if (!secret || secret.length < 24 || !header) return false;
  if (header.length !== secret.length) return false;
  let d = 0;
  for (let i = 0; i < secret.length; i++) d |= header.charCodeAt(i) ^ secret.charCodeAt(i);
  return d === 0;
}
