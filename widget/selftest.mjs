// Headless self-check: stubs the Scriptable API, runs TokenBurn.js end-to-end
// against fake snapshot data (fresh, stale, missing, empty-codex), asserts
// Script.setWidget was reached each time. Run: node selftest.mjs
import { readFileSync } from "node:fs";
import assert from "node:assert";

const src = readFileSync(new URL("./TokenBurn.js", import.meta.url), "utf8");

function makeStubs(fileContent, seen) {
  let setWidgetCalled = false;
  const el = () => ({
    font: null, textColor: null, size: null, cornerRadius: 0,
    backgroundColor: null, spacing: 0, backgroundGradient: null, imageSize: null,
    layoutVertically() {}, layoutHorizontally() {},
    centerAlignContent() {}, bottomAlignContent() {},
    setPadding() {},
    addStack() { return el(); },
    addText(s) { seen.push(s); return el(); },
    addDate() { return el(); },
    addImage() { return el(); },
    addSpacer() { return el(); },
    applyTimerStyle() {},
    async presentMedium() {},
  });
  const stubs = {
    Color: Object.assign(class { constructor(hex, a) { this.hex = hex; this.a = a; } },
      { white: () => ({}) }),
    LinearGradient: class { },
    Size: class { constructor(w, h) { this.w = w; this.h = h; } },
    Font: { systemFont: () => ({}), boldSystemFont: () => ({}), mediumSystemFont: () => ({}), heavySystemFont: () => ({}) },
    ListWidget: class { constructor() { Object.assign(this, el()); } },
    FileManager: {
      iCloud: () => ({
        documentsDirectory: () => "/icloud",
        joinPath: (a, b) => `${a}/${b}`,
        fileExists: () => fileContent !== null,
        downloadFileFromiCloud: async () => {
          if (fileContent === null) throw new Error("no such file");
        },
        readString: () => fileContent,
        listContents: () => (fileContent !== null ? ["tokenburn-status.json"] : []),
      }),
    },
    config: { widgetFamily: "medium", runsInApp: false },
    Script: { setWidget: () => { setWidgetCalled = true; }, complete: () => {} },
    Point: class { constructor(x, y) { this.x = x; this.y = y; } },
    Rect: class { constructor(x, y, w, h) { Object.assign(this, { x, y, w, h }); } },
    Path: class { addLines() {} addRoundedRect() {} },
    DateFormatter: class { string(d) { return d.toISOString().slice(11, 16); } },
    DrawContext: class {
      constructor() { this.size = null; this.opaque = true; this.respectScreenScale = false; }
      setLineWidth() {} setStrokeColor() {} strokeEllipse() {}
      setFont() {} setTextColor() {} setTextAlignedCenter() {} setTextAlignedLeft() {}
      setFillColor() {} fillPath() {} fillRect() {}
      drawTextInRect(s) { seen.push(s); } addPath() {} strokePath() {}
      getImage() { return {}; }
    },
  };
  return { stubs, wasSet: () => setWidgetCalled };
}

async function run(fileContent, family, seen = [], clock) {
  const { stubs, wasSet } = makeStubs(fileContent, seen);
  if (clock != null) stubs.Date = class extends Date {
    constructor(...a) { super(...(a.length ? a : [clock])); }
    static now() { return clock; }
  };
  stubs.config.widgetFamily = family;
  const fn = new Function(...Object.keys(stubs), `return (async () => { ${src} })()`);
  await fn(...Object.values(stubs));
  return wasSet();
}

const now = Date.now();
const samples = Array.from({ length: 60 }, (_, i) => ({
  ts: new Date(now - (60 - i) * 5 * 60 * 1000).toISOString(),
  sessionPct: Math.min(100, i * 1.5),
  weeklyPct: 40,
}));
const fresh = JSON.stringify({
  generatedAt: new Date(now - 2 * 60 * 1000).toISOString(),
  claudePlan: "max 20x",
  claude: [
    { id: "session", label: "Session (5h)", usedPct: 9, resetsAt: new Date(now + 3 * 3600e3).toISOString() },
    { id: "weekly_all", label: "Weekly · all models", usedPct: 61, resetsAt: new Date(now + 2 * 86400e3).toISOString() },
    { id: "weekly_scoped:Fable", label: "Weekly · Fable", usedPct: 59, resetsAt: new Date(now + 2 * 86400e3).toISOString() },
  ],
  codex: [{ id: "Weekly", label: "Weekly", usedPct: 4, resetsAt: new Date(now + 6 * 86400e3).toISOString() }],
  costTodayUSD: { claude: 12.34, codex: 1.2 },
  samples,
});
const stale = JSON.stringify({ ...JSON.parse(fresh), generatedAt: new Date(now - 3 * 3600e3).toISOString() });
const bare = JSON.stringify({ generatedAt: new Date().toISOString(), claude: [], codex: [], samples: [] });

assert.ok(await run(fresh, "medium"), "medium/fresh renders");
assert.ok(await run(fresh, "small"), "small/fresh renders");
assert.ok(await run(stale, "medium"), "stale renders");
assert.ok(await run(bare, "medium"), "empty windows renders");
assert.ok(await run(null, "medium"), "missing file → setup widget");
assert.ok(await run("not json{", "medium"), "corrupt file → setup widget");

// No session data must never read as 0%.
async function texts(status, family, clock) {
  const seen = [];
  await run(JSON.stringify(status), family, seen, clock);
  return seen;
}
const base = JSON.parse(fresh);
const weeklyOnly = { ...base, claude: base.claude.slice(1) };
const expired = { ...base, claude: [{ ...base.claude[0], usedPct: 83, resetsAt: new Date(now - 60e3).toISOString() }], codex: [] };
for (const [name, status, note] of [
  ["not connected", JSON.parse(bare), "not connected"],
  ["expired session", expired, "reset, waiting for update"],
]) {
  const t = await texts(status, "small");
  assert.ok(t.includes("—") && t.includes(note), `${name}: shows — and "${note}"`);
  assert.ok(!t.some((s) => /^\d+$|%/.test(s)), `${name}: no percentage, got ${t.join(" | ")}`);
}
const weekly = await texts(weeklyOnly, "small");
assert.ok(weekly.includes("61") && weekly.some((s) => s.startsWith("Weekly")), `weekly only: the most-used Claude window under its own name, got ${weekly.join(" | ")}`);
const never = await texts({ ...JSON.parse(bare), generatedAt: "1970-01-01T00:00:00Z" }, "medium");
assert.ok(!never.some((s) => s.startsWith("stale")), "never fetched: no giant stale age");
assert.ok((await texts(base, "small")).includes("9"), "fresh session still shows its number");

// Each tool is judged by its own time; snapshots without the new keys fall back to generatedAt.
const ago = (min) => new Date(now - min * 60e3).toISOString();
const oldCodex = await texts({ ...base, claudeAsOf: ago(2), codexAsOf: ago(180) }, "medium");
assert.ok(oldCodex.some((s) => s.startsWith("stale 180m · resets")), "old Codex row says stale");
assert.ok(!oldCodex.includes("stale 180m"), "fresh Claude header is not stale");
const oldClaude = await texts({ ...base, claudeAsOf: ago(180), codexAsOf: ago(2) }, "medium");
assert.ok(oldClaude.includes("stale 180m") && !oldClaude.some((s) => s.startsWith("stale 180m ·")), "only Claude stale");
const legacy = await texts(JSON.parse(stale), "medium");
assert.ok(legacy.includes("stale 180m") && legacy.some((s) => s.startsWith("stale 180m ·")), "fallback to generatedAt");

// A window past its reset (usedPct still sent): reset, waiting.
const past = (w) => ({ ...w, resetsAt: ago(1) });
const waiting = await texts({ ...base, claude: base.claude.map(past), codex: base.codex.map(past) }, "medium");
assert.ok(waiting.filter((s) => s.includes("reset, waiting for update")).length === 4, "every row says waiting");
assert.ok(!waiting.some((s) => /NaN|undefined|no session data|^\d+%/.test(s)), `got ${waiting.join(" | ")}`);

// No Claude limits: the ring takes the most-used Codex window, labelled and dated.
const cx = [{ ...base.codex[0], id: "Session (5h)", label: "Session (5h)", usedPct: 2, resetsAt: new Date(now + 3600e3).toISOString() }, base.codex[0]];
for (const family of ["small", "medium"]) {
  const t = await texts({ ...base, claude: [], codex: cx, codexAsOf: ago(180) }, family);
  assert.ok(t.includes("4") && t.includes("Codex · weekly") && t.includes("stale 180m"), `${family}: ${t.join(" | ")}`);
  assert.ok(!t.includes("not connected") && !t.includes("no session data"), `${family}: ${t.join(" | ")}`);
}

// The Mac's pace words.
const weekAt = (usedPct) => ({ ...base, claude: [{ ...base.claude[1], usedPct, resetsAt: new Date(now + 3.5 * 86400e3).toISOString() }], codex: [] });
for (const [used, words] of [[30, "20% under pace"], [51, "on pace"], [70, "20% ahead of pace"]]) {
  assert.ok((await texts(weekAt(used), "medium")).includes(words), words);
}
const all = [...(await texts(base, "medium")), ...(await texts(base, "small"))];
assert.ok(!all.some((s) => /over pace|well within/.test(s)), "old pace words gone");
// "today $X" only for a figure scanned on the phone's current day.
const at = (day, h, m) => new Date(2026, 5, day, h, m).getTime();
const iso = (t) => new Date(t).toISOString();
const evening = at(10, 23, 50), nextDay = at(11, 0, 10);
const hasToday = async (s, clock) => (await texts(s, "medium", clock)).some((x) => x.startsWith("today $"));
const scanned = { ...base, generatedAt: iso(evening), costAsOf: iso(evening) };
assert.ok(await hasToday(scanned, at(10, 23, 55)), "same day: today shown");
assert.ok(!(await hasToday(scanned, nextDay)), "past midnight: yesterday's cost hidden");
assert.ok(!(await hasToday({ ...scanned, generatedAt: iso(nextDay) }, nextDay)), "fresh limits don't freshen yesterday's cost");
assert.ok(await hasToday({ ...scanned, generatedAt: iso(evening), costAsOf: iso(nextDay) }, nextDay), "costAsOf wins over generatedAt");
const noKey = { ...base, generatedAt: iso(evening) };
assert.ok(await hasToday(noKey, at(10, 23, 55)) && !(await hasToday(noKey, nextDay)), "no costAsOf: goes by generatedAt");

// Each tool rounds, then they add, as the Mac does.
const half = await texts({ ...base, costAsOf: iso(evening), costTodayUSD: { claude: 0.6, codex: 0.6 } }, "medium", evening);
assert.ok(half.includes("today $2"), `0.60 + 0.60 is $2, got ${half.join(" | ")}`);
assert.ok(!(await hasToday({ ...base, costAsOf: iso(evening), costTodayUSD: { claude: 0 } }, evening)), "$0 today is left out");

// Codex pace goes by the window's real length, taken from its label.
for (const [label, ms, words] of [["Session (5h)", 5 * 3600e3, true], ["Weekly", 7 * 86400e3, true], ["30 days", 30 * 86400e3, true],
  ["Window 60m", 3600e3, true], ["Window 0m", 3600e3, false]]) {
  const win = { id: label, label, usedPct: 30, resetsAt: new Date(now + ms / 2).toISOString() };
  const t = await texts({ ...base, claude: [], codex: [win] }, "medium", now);
  assert.equal(t.filter((x) => x === "20% under pace").length, words ? 2 : 0, `${label}: ${t.join(" | ")}`); // ring + row
  const row = await texts({ ...base, codex: [win] }, "medium", now);
  assert.equal(row.includes("20% under pace"), words, `${label} row: ${row.join(" | ")}`);
}

// A snapshot exactly as 1.0.0 wrote it: no AsOf keys, no costAsOf.
const v100 = {
  generatedAt: iso(at(10, 12, 0)), claudePlan: "max 20x", codexPlan: "plus",
  claude: [{ id: "session", label: "Session (5h)", usedPct: 9, resetsAt: iso(at(10, 15, 0)) }],
  codex: [{ id: "Weekly", label: "Weekly", usedPct: 4 }], costTodayUSD: { claude: 3 }, samples: [],
};
const old = await texts(v100, "medium", at(10, 12, 5));
assert.ok(old.includes("9") && old.includes("today $3") && !old.some((s) => /NaN|undefined/.test(s)), `v1.0.0: ${old.join(" | ")}`);
console.log("selftest: all OK");
