import test from "node:test";
import assert from "node:assert/strict";
import {
  hitBadgeText,
  matchRuleStats,
  normalizeRuleStatsKey,
  shadowBadgeFor
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js";
import {
  applyRuleBatch,
  createInitialState,
  isDraftEditAction,
  reduce
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/state.js";
import {
  formatRelativeTime,
  providerHealthByName,
  providerHealthLine
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js";
import {
  backupDiffSummary,
  formatBackupSize
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/backups.js";
import { request } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/api.js";

const rules = [
  { id: "r1", enabled: true, type: "DOMAIN-SUFFIX", payload: "Example.COM", target: "DIRECT" },
  { id: "r2", enabled: true, type: "DOMAIN", payload: "www.example.com", target: "Proxy" },
  { id: "r3", enabled: false, type: "IP-CIDR", payload: "192.0.2.0/24", target: "Proxy" },
  { id: "r4", enabled: true, type: "RULE-SET", payload: "SyntheticList", target: "Proxy" }
];

test("rule stats matching normalises Mihomo type spelling and domain case", () => {
  const stats = {
    available: true,
    total: 9,
    by_rule: [
      { rule: "DomainSuffix,example.com", type: "DomainSuffix", count: 5 },
      { rule: "DOMAIN,www.example.com", type: "DOMAIN", count: 3 },
      { rule: "IPCIDR,192.0.2.0/24", type: "IPCIDR", count: 1 },
      { rule: "Match,", type: "Match", count: 2 }
    ]
  };
  const counts = matchRuleStats(rules, stats);
  assert.equal(counts.get("r1"), 5);
  assert.equal(counts.get("r2"), 3);
  // Disabled rules never show borrowed current connections.
  assert.equal(counts.has("r3"), false);
  assert.equal(counts.has("r4"), false);
  assert.equal(
    normalizeRuleStatsKey("DOMAIN-SUFFIX", "Example.com."),
    normalizeRuleStatsKey("DomainSuffix", "example.com")
  );
  // Provider names stay case-sensitive.
  assert.notEqual(
    normalizeRuleStatsKey("RULE-SET", "SyntheticList"),
    normalizeRuleStatsKey("RuleSet", "syntheticlist")
  );
});

test("unavailable or malformed rule stats hide all badges", () => {
  assert.equal(matchRuleStats(rules, { available: false }).size, 0);
  assert.equal(matchRuleStats(rules, null).size, 0);
  assert.equal(matchRuleStats(rules, { available: true }).size, 0);
  assert.equal(hitBadgeText(1), "1 current connection");
  assert.equal(hitBadgeText(7), "7 current connections");
});

test("shadow badge follows rule ids and current positions", () => {
  const warnings = [{
    index: 1, shadowed_by: 0, code: "shadowed_rule",
    message: "shadowed", id: "r2", shadowed_by_id: "r1"
  }];
  assert.equal(shadowBadgeFor(rules[1], 1, rules, warnings).text, "⚠ Shadowed by #1 — never matches");
  // Reordered: badge stays on r2, number follows r1's new position.
  const reordered = [rules[2], rules[1], rules[0]];
  assert.equal(shadowBadgeFor(rules[1], 1, reordered, warnings).text, "⚠ Shadowed by #3 — never matches");
  // Shadowing rule deleted: badge disappears.
  assert.equal(shadowBadgeFor(rules[1], 0, [rules[1]], warnings), null);
  assert.equal(shadowBadgeFor(rules[0], 0, rules, warnings), null);
  // Index fallback for warnings without ids.
  const legacy = [{ index: 1, shadowed_by: 0, message: "m" }];
  assert.equal(shadowBadgeFor(rules[1], 1, rules, legacy).text, "⚠ Shadowed by #1 — never matches");
});

test("batch operations mutate only selected rules", () => {
  const disabled = applyRuleBatch(rules, ["r1", "r2"], { kind: "disable" });
  assert.deepEqual(disabled.map((r) => r.enabled), [false, false, false, true]);

  const enabled = applyRuleBatch(rules, ["r3"], { kind: "enable" });
  assert.equal(enabled[2].enabled, true);

  const retargeted = applyRuleBatch(rules, ["r2", "r4"], { kind: "set-target", target: "DIRECT" });
  assert.deepEqual(retargeted.map((r) => r.target), ["DIRECT", "DIRECT", "Proxy", "DIRECT"]);

  const deleted = applyRuleBatch(rules, ["r1", "missing"], { kind: "delete" });
  assert.deepEqual(deleted.map((r) => r.id), ["r2", "r3", "r4"]);
});

test("batch no-ops return the original array (no autosave mutation)", () => {
  assert.equal(applyRuleBatch(rules, [], { kind: "delete" }), rules);
  assert.equal(applyRuleBatch(rules, ["r1"], { kind: "enable" }), rules);
  assert.equal(applyRuleBatch(rules, ["r1"], { kind: "set-target", target: "DIRECT" }), rules);
  assert.equal(applyRuleBatch(rules, ["r1"], { kind: "set-target", target: "" }), rules);
  assert.equal(applyRuleBatch(rules, ["r1"], { kind: "bogus" }), rules);
  assert.equal(applyRuleBatch(rules, ["missing"], { kind: "delete" }), rules);
});

test("rules-batch is a single draft edit action", () => {
  assert.equal(isDraftEditAction("rules-batch"), true);
  let state = createInitialState();
  state = reduce(state, {
    type: "draft-loaded",
    draft: { rules, providers: [], fake_ip_filters: [] },
    revision: "rev-1",
    digest: "digest-1",
    groups: [],
    shadowWarnings: [{ index: 1, shadowed_by: 0, id: "r2", shadowed_by_id: "r1" }]
  });
  assert.equal(state.shadowWarnings.length, 1);
  assert.equal(state.dirty, false);

  const batched = reduce(state, {
    type: "rules-batch", ids: ["r1", "r2"], operation: { kind: "disable" }
  });
  assert.equal(batched.dirty, true);
  assert.deepEqual(
    batched.draft.rules.map((r) => r.enabled),
    [false, false, false, true]
  );

  // No-op batch leaves state untouched.
  const noop = reduce(state, {
    type: "rules-batch", ids: ["r1"], operation: { kind: "enable" }
  });
  assert.equal(noop, state);

  // Locked out while applying, like every draft edit.
  const applying = { ...state, applying: true };
  assert.equal(
    reduce(applying, { type: "rules-batch", ids: ["r1"], operation: { kind: "delete" } }),
    applying
  );
});

test("provider health line formats freshness, entries and stale state", () => {
  const now = Date.parse("2026-12-20T12:00:00Z");
  assert.equal(formatRelativeTime("2026-12-20T11:59:30Z", now), "just now");
  assert.equal(formatRelativeTime("2026-12-20T11:30:00Z", now), "30m ago");
  assert.equal(formatRelativeTime("2026-12-20T09:00:00Z", now), "3h ago");
  assert.equal(formatRelativeTime("2026-12-17T12:00:00Z", now), "3d ago");

  assert.deepEqual(
    providerHealthLine(
      { name: "A", updated_at: "2026-12-20T09:00:00Z", entries: 42, stale: false },
      now
    ),
    { text: "Updated 3h ago · 42 entries", stale: false }
  );
  assert.deepEqual(
    providerHealthLine(
      { name: "B", updated_at: null, entries: null, stale: true },
      now
    ),
    { text: "Not downloaded yet · Stale", stale: true }
  );
  assert.deepEqual(
    providerHealthLine(
      { name: "C", updated_at: null, entries: 1, stale: false },
      now
    ),
    { text: "1 entry", stale: false }
  );
  // A truncated scan shows the count as a lower bound, and an
  // unscanned provider says the count is unavailable.
  assert.deepEqual(
    providerHealthLine(
      { name: "D", updated_at: "2026-12-20T09:00:00Z", entries: 42,
        stale: false, truncated: true },
      now
    ),
    { text: "Updated 3h ago · 42+ entries", stale: false }
  );
  assert.deepEqual(
    providerHealthLine(
      { name: "E", updated_at: "2026-12-20T09:00:00Z", entries: null,
        stale: false, truncated: true },
      now
    ),
    { text: "Updated 3h ago · Entry count unavailable (scan limit)",
      stale: false }
  );
  assert.equal(providerHealthLine(null, now), null);
  assert.equal(providerHealthByName([{ name: "A" }, { name: "" }, null]).size, 1);
});

test("backup helpers format size and diff summary", () => {
  assert.equal(formatBackupSize(512), "512 B");
  assert.equal(formatBackupSize(2048), "2.0 KB");
  assert.equal(formatBackupSize(3 * 1024 * 1024), "3.0 MB");
  assert.equal(
    backupDiffSummary({ identical: true, rules: [], providers: [], filters: [] }),
    "Identical to the live configuration."
  );
  assert.equal(
    backupDiffSummary({ identical: false, rules: [{}], providers: [{}, {}], filters: [] }),
    "1 rule changed · 2 providers changed"
  );
});

test("new read endpoints are GETs and backup-diff carries the id query", async () => {
  const seen = [];
  const fetchImpl = async (url, options) => {
    seen.push([url, options.method]);
    return {
      ok: true,
      status: 200,
      text: async () => JSON.stringify({ ok: true, data: {} })
    };
  };
  for (const action of ["rule-stats", "provider-health", "backups", "draft-export"]) {
    await request(action, {}, { base: "/api", token: "t", fetch: fetchImpl });
  }
  await request("backup-diff", {}, {
    base: "/api", token: "t", fetch: fetchImpl,
    query: { id: "rules-studio-20261220T010203-a1b2c3d4" }
  });
  await request("backup-restore", { id: "x" }, { base: "/api", token: "t", fetch: fetchImpl });
  await request("draft-import", { draft: {} }, { base: "/api", token: "t", fetch: fetchImpl });

  assert.deepEqual(seen.map(([, method]) => method),
    ["GET", "GET", "GET", "GET", "GET", "POST", "POST"]);
  assert.match(seen[4][0], /backup-diff\?token=t&id=rules-studio-20261220T010203-a1b2c3d4/);
});
