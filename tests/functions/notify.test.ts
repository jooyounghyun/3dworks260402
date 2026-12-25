// 알림 발송기 단위 테스트 (가짜 OneSignal, 실제 발송 없음)
import { test } from "node:test";
import assert from "node:assert/strict";
import { buildOneSignalBody, checkDispatchSecret, dispatchBatch, ONESIGNAL_API } from "../../supabase/functions/_shared/notify.ts";
import type { RpcLike } from "../../supabase/functions/_shared/portone.ts";

const UID = "00000000-0000-0000-0000-000000000001";
const row = (id: number) => ({ id, user_id: UID, push_title: "3D해결사", push_body: "새 알림이 있습니다. 앱에서 확인해주세요.", link: "/#request=abc", attempts: 1 });

function fakeDb(rows: unknown[]) {
  const calls: Array<{ fn: string; args: Record<string, unknown> }> = [];
  const rpc: RpcLike = async (fn, args) => {
    calls.push({ fn, args });
    return { data: fn === "claim_notification_batch" ? rows : "ok", error: null };
  };
  return { rpc, calls };
}

test("가짜 발송 모드: OneSignal 을 부르지 않고 성공 기록", async () => {
  const { rpc, calls } = fakeDb([row(1), row(2)]);
  const fakeSent: Array<Record<string, unknown>> = [];
  let fetched = 0;
  const r = await dispatchBatch({ rpc, mode: "fake", fakeSent, fetchImpl: async () => { fetched++; return new Response(); } });
  assert.deepEqual(r, { sent: 2, failed: 0 });
  assert.equal(fetched, 0);
  assert.equal(fakeSent.length, 2);
  assert.deepEqual(calls.filter((c) => c.fn === "finish_notification").map((c) => c.args.p_ok), [true, true]);
});

test("대상은 DB 가 정한 회원 id(external_id)만, 태그 대상 지정 없음, 잠금화면 문구는 일반 문구", () => {
  const b = buildOneSignalBody(row(7), "app", "https://3dworks260402.pages.dev");
  assert.deepEqual(b.include_aliases, { external_id: [UID] });
  assert.equal("filters" in b, false);
  assert.equal("included_segments" in b, false);
  assert.equal(b.url, "https://3dworks260402.pages.dev/#request=abc");
  assert.equal(b.idempotency_key, "outbox-7");
  assert.doesNotMatch(JSON.stringify(b.contents), /[0-9]{3,}-|원$|구 /);
});

test("실발송 모드: 인증 헤더 형식, 실패 응답은 실패 기록(재시도 대상)", async () => {
  const { rpc, calls } = fakeDb([row(1), row(2)]);
  const seen: string[] = [];
  let n = 0;
  const r = await dispatchBatch({
    rpc, mode: "live", appId: "app", apiKey: "KEY", siteUrl: "https://x.test",
    fetchImpl: async (url, init) => {
      seen.push(`${url} ${new Headers(init?.headers).get("Authorization")}`);
      return new Response("{}", { status: ++n === 1 ? 200 : 429 });
    },
  });
  assert.deepEqual(r, { sent: 1, failed: 1 });
  assert.deepEqual(seen, [`${ONESIGNAL_API} Key KEY`, `${ONESIGNAL_API} Key KEY`]);
  assert.equal(calls.at(-1)!.args.p_error, "OneSignal 429");
});

test("실발송 모드인데 설정이 없으면 호출 없이 실패 기록", async () => {
  const { rpc, calls } = fakeDb([row(1)]);
  let fetched = 0;
  const r = await dispatchBatch({ rpc, mode: "live", fetchImpl: async () => { fetched++; return new Response(); } });
  assert.deepEqual(r, { sent: 0, failed: 1 });
  assert.equal(fetched, 0);
  assert.equal(calls.at(-1)!.args.p_error, "OneSignal 설정 누락");
});

test("발송기 호출 비밀값: 없거나 짧거나 다르면 거부", () => {
  const s = "x".repeat(32);
  assert.equal(checkDispatchSecret(s, s), true);
  assert.equal(checkDispatchSecret(null, s), false);
  assert.equal(checkDispatchSecret("y".repeat(32), s), false);
  assert.equal(checkDispatchSecret("short", "short"), false);
  assert.equal(checkDispatchSecret(s, undefined), false);
});
