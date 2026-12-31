import { env } from "cloudflare:test";
import { beforeEach, describe, expect, it } from "vitest";
import worker, { type Env } from "../src/index";
import * as E from "../src/events";
import { LIMITS } from "../src/store";

const ID = "00000000-0000-4000-8000-000000000001";
const base = { v: 1, appVersion: "0.9.0", build: 12, macOS: "26.1" };
const daily = { t: "daily", family: "macbookpro", chip: "m3", cpuP: 8, cpuE: 4, gpuCores: 10, battery: true, helper: "running", motion: "full", picture: "neuralCosmos", appearance: "system" };
const idBatch = (events: object[] = [{ ...daily }, { t: "page", page: "cpu" }, { t: "feature", feature: "processQuit" }]) => ({ ...base, installId: ID, events });
const anonBatch = (events: object[] = [{ t: "perf", metric: "launchTime", bucket: 3 }, { t: "log", subsystem: "cosmos", category: "render", code: "shaderCompileFailed", level: "error", count: 2 }]) => ({ ...base, events });

// Real D1 (miniflare) with the real migration. `points` reads back what was stored.
const E_ENV = env as unknown as Env;
function fakeEnv(extra: Partial<Env> = {}) {
  const e = { ...E_ENV, ...extra } as Env;
  const points = { get length() { return count; } };
  return { e, points };
}
let count = 0;
const rows = async (sql = "SELECT * FROM events ORDER BY id") => (await E_ENV.DB!.prepare(sql).all()).results as any[];
beforeEach(async () => { await E_ENV.DB!.exec("DELETE FROM events"); });
const sync = async () => { count = (await rows("SELECT id FROM events")).length; };
const req = (body: unknown, headers: Record<string, string> = {}, method = "POST") =>
  new Request("https://relay.test/v1/events", { method, headers: { "content-type": "application/json", "cf-connecting-ip": "203.0.113.7", ...headers }, body: method === "POST" ? (typeof body === "string" ? body : JSON.stringify(body)) : undefined });
const send = async (e: Env, body: unknown, headers: Record<string, string> = {}) => { const r = await worker.fetch(req(body, headers), e); await sync(); return r; };

describe("events schema", () => {
  it("accepts an identified and an anonymous batch and stores one row per event", async () => {
    const { e } = fakeEnv();
    expect((await send(e, idBatch(), { "cf-connecting-ip": "198.51.100.1" })).status).toBe(202);
    expect((await send(e, anonBatch(), { "cf-connecting-ip": "198.51.100.1" })).status).toBe(202);
    const r = await rows();
    expect(r.length).toBe(5);
    expect(r[0]).toMatchObject({ kind: "daily", install_id: ID, app_version: "0.9.0", macos: "26.1", build: 12, family: "macbookpro", chip: "m3", cpu_p: 8, cpu_e: 4, gpu_cores: 10, battery: 1, helper: "running" });
    expect(r[0].day).toBe(new Date().toISOString().slice(0, 10)); // the server's clock
    expect(r[1]).toMatchObject({ kind: "page", page: "cpu", install_id: ID });
    expect(r[3]).toMatchObject({ kind: "perf", metric: "launchTime", bucket: 3, install_id: null }); // anonymous rows are not tied to an install
    expect(r[4]).toMatchObject({ kind: "log", subsystem: "cosmos", category: "render", code: "shaderCompileFailed", level: "error", n: 2, install_id: null });
  });

  it("writes no IP anywhere in the table or the counters", async () => {
    const { e } = fakeEnv();
    await send(e, idBatch(), { "cf-connecting-ip": "203.0.113.99" });
    expect(JSON.stringify(await rows())).not.toContain("203.0.113");
    const { runInDurableObject } = await import("cloudflare:test");
    const stub = env.REPORT_STORE.get(env.REPORT_STORE.idFromName("global"));
    await runInDurableObject(stub, async (_i, state) => {
      expect(JSON.stringify(state.storage.sql.exec("SELECT * FROM counters").toArray())).not.toContain("203.0.113");
    });
  });

  const bad: [string, (b: any) => void][] = [
    ["unknown top field", (b) => { b.note = "hello"; }],
    ["wrong version", (b) => { b.v = 2; }],
    ["bad macOS (patch/build)", (b) => { b.macOS = "26.1.2"; }],
    ["bad version", (b) => { b.appVersion = "1.0.0; drop table"; }],
    ["bad installId", (b) => { b.installId = "not-a-uuid"; }],
    ["missing installId", (b) => { delete b.installId; }],
    ["no events", (b) => { b.events = []; }],
    ["too many events", (b) => { b.events = Array(E.MAX_EVENTS + 1).fill({ t: "page", page: "cpu" }); }],
    ["anonymous event mixed with an id", (b) => { b.events.push({ t: "perf", metric: "launchTime", bucket: 1 }); }],
  ];
  // One invalid event (a word a newer app knows, a value out of range, free text) is dropped and counted; the valid ones are stored.
  const badEvent: [string, (b: any) => void][] = [
    ["free-text in an enum", (b) => { b.events[1].page = "Safari"; }],
    ["free-text extra event field", (b) => { b.events[1].title = "my secret doc"; }],
    ["unknown event type", (b) => { b.events[1] = { t: "keystroke", key: "a" }; }],
    ["prototype-ish event type", (b) => { b.events[1] = { t: "toString" }; }],
    ["daily with a string for cores", (b) => { b.events[0].cpuP = "8"; }],
    ["daily core count out of range", (b) => { b.events[0].gpuCores = 9999; }],
    ["unknown event word from a newer app", (b) => { b.events[1] = { t: "feature", feature: "someFutureFeature" }; }],
    ["unknown chip from a newer Mac", (b) => { b.events[0].chip = "m9"; }],
  ];
  for (const [name, mutate] of badEvent) {
    it(`drops only the invalid event: ${name}`, async () => {
      const { e, points } = fakeEnv();
      const b = idBatch(); mutate(b);
      const r = await send(e, b, { "cf-connecting-ip": "198.51.100.8" });
      expect(r.status).toBe(202);
      expect(await r.json()).toMatchObject({ accepted: 2, dropped: 1 });
      expect(points.length).toBe(2);
    });
  }
  it("refuses a request in which no event is valid", async () => {
    const { e, points } = fakeEnv();
    const r = await send(e, idBatch([{ t: "page", page: "Safari" }, { t: "keystroke" }]), { "cf-connecting-ip": "198.51.100.9" });
    expect(r.status).toBe(400);
    expect(points.length).toBe(0);
  });
  it("keeps the valid events of an anonymous request with one bad row", async () => {
    const { e } = fakeEnv();
    const r = await send(e, anonBatch([{ t: "perf", metric: "launchTime", bucket: 99 }, { t: "perf", metric: "memoryPeak", bucket: 2 }]), { "cf-connecting-ip": "198.51.100.10" });
    expect(r.status).toBe(202);
    expect(await r.json()).toMatchObject({ accepted: 1, dropped: 1 });
  });
  for (const [name, mutate] of bad) {
    it(`rejects ${name}`, async () => {
      const { e, points } = fakeEnv();
      const b = idBatch(); mutate(b);
      const r = await send(e, b, { "cf-connecting-ip": "198.51.100.2" });
      expect(r.status).toBe(400);
      expect(points.length).toBe(0);
    });
  }
  it("rejects an install id on an anonymous batch", async () => {
    const { e } = fakeEnv();
    expect((await send(e, { ...anonBatch(), installId: ID }, { "cf-connecting-ip": "198.51.100.3" })).status).toBe(400);
  });
  it("refuses a request whose only events have perf bucket or log count out of range", async () => {
    const { e } = fakeEnv();
    expect((await send(e, anonBatch([{ t: "perf", metric: "launchTime", bucket: 10 }]), { "cf-connecting-ip": "198.51.100.4" })).status).toBe(400);
    expect((await send(e, anonBatch([{ t: "log", subsystem: "app", category: "render", code: "watchdogRebuild", level: "error", count: 0 }]), { "cf-connecting-ip": "198.51.100.4" })).status).toBe(400);
  });
  it("rejects invalid json, a big body and a wrong method", async () => {
    const { e } = fakeEnv();
    expect((await send(e, "{nope", { "cf-connecting-ip": "198.51.100.5" })).status).toBe(400);
    expect((await send(e, "x".repeat(E.MAX_EVENT_BODY_BYTES + 5), { "cf-connecting-ip": "198.51.100.5" })).status).toBe(413);
    expect((await worker.fetch(req(null, {}, "GET"), e)).status).toBe(405);
  });
  it("answers 410 when disabled, and 503 when no dataset is bound", async () => {
    const { e } = fakeEnv({ DISABLED: "1" });
    expect((await send(e, idBatch())).status).toBe(410);
    const noDataset = { ...env, DB: undefined } as unknown as Env;
    const r = await send(noDataset, idBatch(), { "cf-connecting-ip": "198.51.100.6" }); expect(await r.text()).toContain("not configured");
  });
});

describe("events limits", () => {
  it("rate limits one network and never stores the raw IP", async () => {
    const { e, points } = fakeEnv();
    let last = 0;
    for (let i = 0; i < LIMITS.eventRequestsPerHour + 3; i++) last = (await send(e, idBatch([{ t: "page", page: "cpu" }]), { "cf-connecting-ip": "192.0.2.77" })).status;
    expect(last).toBe(429);
    expect(points.length).toBe(LIMITS.eventRequestsPerHour);
    // another address in the same /24 shares the budget
    expect((await send(e, idBatch([{ t: "page", page: "cpu" }]), { "cf-connecting-ip": "192.0.2.200" })).status).toBe(429);
    // a different network is fine
    expect((await send(e, idBatch([{ t: "page", page: "cpu" }]), { "cf-connecting-ip": "192.0.3.1" })).status).toBe(202);
    const stub = env.REPORT_STORE.get(env.REPORT_STORE.idFromName("global"));
    const { runInDurableObject } = await import("cloudflare:test");
    await runInDurableObject(stub, async (_i, state) => {
      const rows = state.storage.sql.exec("SELECT k FROM counters").toArray().map((r: any) => r.k).join(" ");
      expect(rows).not.toContain("192.0.2");
    });
  });
});

describe("events enums", () => {
  it("lists have no duplicates", () => {
    for (const l of [E.FAMILIES, E.CHIPS, E.HELPER_STATES, E.MOTIONS, E.PICTURES, E.APPEARANCES, E.PAGES, E.FEATURES, E.PERF_METRICS, E.SUBSYSTEMS, E.CATEGORIES, E.CODES, E.LEVELS])
      expect(new Set(l).size).toBe(l.length);
  });
});

describe("retention cron", () => {
  it("deletes rows older than 90 days and keeps the rest", async () => {
    const db = E_ENV.DB!;
    const old = new Date(Date.now() - 91 * 86_400_000).toISOString().slice(0, 10);
    const fresh = new Date(Date.now() - 89 * 86_400_000).toISOString().slice(0, 10);
    for (const d of [old, fresh]) await db.prepare("INSERT INTO events (day, kind, app_version, build, macos, page) VALUES (?, 'page', '0.9.0', 1, '26.1', 'cpu')").bind(d).run();
    await worker.scheduled!({ cron: "17 3 * * *", scheduledTime: Date.now(), type: "scheduled" } as any, E_ENV);
    expect((await rows()).map((r) => r.day)).toEqual([fresh]);
  });
});

describe("stats endpoint", () => {
  const get = (path: string, token?: string, ip = "198.51.100.50") =>
    worker.fetch(new Request(`https://relay.test/v1/stats/${path}`, { headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), "cf-connecting-ip": ip } }), E_ENV);
  const seed = async () => { await send(E_ENV, idBatch(), { "cf-connecting-ip": "198.51.100.51" }); await send(E_ENV, anonBatch(), { "cf-connecting-ip": "198.51.100.51" }); };

  it("401 without or with a wrong token, 200 with the right one", async () => {
    await seed();
    expect((await get("daily_active")).status).toBe(401);
    expect((await get("daily_active", "wrong")).status).toBe(401);
    const ok = await get("daily_active", "test-stats-token");
    expect(ok.status).toBe(200);
    expect(await ok.json()).toEqual([{ day: new Date().toISOString().slice(0, 10), n: 1 }]);
  });
  it("answers every named query, rejects unknown names and bad ranges, accepts no SQL", async () => {
    await seed();
    const { QUERIES } = await import("../src/stats");
    for (const name of Object.keys(QUERIES)) expect((await get(name, "test-stats-token")).status, name).toBe(200);
    expect((await get("versions", "test-stats-token")).status).toBe(200);
    expect(await (await get("versions", "test-stats-token")).json()).toEqual([{ k: "0.9.0", n: 1 }]);
    expect(await (await get("logs_top", "test-stats-token")).json()).toEqual([{ k: "shaderCompileFailed", level: "error", n: 2 }]);
    expect((await get("nope", "test-stats-token")).status).toBe(404);
    expect((await get("versions;DROP TABLE events", "test-stats-token")).status).toBe(404);
    expect((await get("versions?from=2026-01-01'--&to=2026-02-01", "test-stats-token")).status).toBe(400);
    expect((await get("versions?from=2020-01-01&to=2026-02-01", "test-stats-token")).status).toBe(400);
  });
  it("is rate limited per network", async () => {
    let last = 0;
    for (let i = 0; i < LIMITS.statsRequestsPerHour + 2; i++) last = (await get("versions", "wrong", "198.51.100.77")).status;
    expect(last).toBe(429);
  });
  it("does not exist without a token secret", async () => {
    const r = await worker.fetch(new Request("https://relay.test/v1/stats/versions", { headers: { authorization: "Bearer x" } }), { ...E_ENV, STATS_TOKEN: undefined });
    expect(r.status).toBe(404);
  });
});

describe("0.11.1 words", () => {
  it("accepts the new feature and perf words and still rejects unknown ones", () => {
    const feats = ["helperInviteShown", "helperInviteDeclined", "updateCardOn", "updateCardDeclined", "updatePillShown", "updateStarted", "legacyLucidOffered", "legacyLucidAccepted", "legacyLucidDeclined", "claudeDrilldownOpened", "claudeLeftoversQuit"];
    const ok = E.validateEventBatch(idBatch(feats.map((feature) => ({ t: "feature", feature }))));
    expect(typeof ok).toBe("object");
    expect((ok as E.EventBatch).dropped).toBe(0);
    const metrics = ["launchTimeFirst", "launchTimeLogin", "stallNeuralCosmos", "stallProcessCloud", "stallGlassInstruments", "stallHolographicVitals"];
    const perf = E.validateEventBatch(anonBatch(metrics.map((metric) => ({ t: "perf", metric, bucket: 9 }))));
    expect((perf as E.EventBatch).events.length).toBe(metrics.length);
    const mixed = E.validateEventBatch(anonBatch([{ t: "perf", metric: "stallNothing", bucket: 1 }, { t: "perf", metric: "launchTimeLogin", bucket: 1 }])) as E.EventBatch;
    expect(mixed.dropped).toBe(1);
  });
});
