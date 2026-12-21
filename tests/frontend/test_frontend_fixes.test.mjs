import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import {
  MAX_IMPORT_BYTES,
  batchDeleteConfirmMessage,
  batchFeedbackMessage,
  exportConfirmMessage,
  exportExceedsImportLimit,
  exportNotice,
  exportSizeInfo,
  matchRuleStats,
  nextMenuIndex,
  normalizeRuleStatsKey,
  ruleSignature,
  shadowBadgeFor
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js";
import { backupActionsDisabled } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/backups.js";
import { nextTabIndex } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tabs.js";

// app.js touches the DOM at import time; guard its wiring by source,
// matching test_app_guards.test.mjs.
const read = (relative) => readFileSync(new URL(relative, import.meta.url), "utf8");
const app = read(
  "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js"
);
const rulesSource = read(
  "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
);
const mainHtm = read(
  "../../package/luci-app-openclash-rules-studio/root/usr/lib/lua/luci/view/openclash_rules_studio/main.htm"
);
const slice = (from, to) => app.slice(app.indexOf(from), app.indexOf(to, app.indexOf(from)));

test("export wording matches redaction scope and warns over the import limit", () => {
  assert.equal(exportExceedsImportLimit(MAX_IMPORT_BYTES), false);
  assert.equal(exportExceedsImportLimit(MAX_IMPORT_BYTES + 1), true);
  const ok = exportNotice(1024);
  assert.equal(ok.level, "success");
  assert.match(ok.message, /URL credentials and secret fields are redacted/);
  assert.match(ok.message, /ordinary fields .* exported exactly as typed/);
  const big = exportNotice(MAX_IMPORT_BYTES + 1024);
  assert.equal(big.level, "warning");
  assert.match(big.message, /exceeds the .* import limit/);
  assert.match(big.message, /cannot be re-imported/);
  assert.match(exportConfirmMessage(MAX_IMPORT_BYTES + 1), /Warning: this export is/);
  assert.doesNotMatch(exportConfirmMessage(10), /Warning/);
});

test("batch delete confirm counts hidden selections; feedback reports outcome", () => {
  assert.equal(batchDeleteConfirmMessage(3, 0), "Delete 3 selected rules?");
  assert.match(batchDeleteConfirmMessage(3, 2), /2 of them are hidden by the current search filter/);
  assert.match(batchDeleteConfirmMessage(1, 1), /1 of them is hidden/);
  assert.deepEqual(batchFeedbackMessage({ kind: "disable" }, 2, true), {
    level: "success", message: "Disabled 2 selected rules."
  });
  assert.match(
    batchFeedbackMessage({ kind: "set-target", target: "Proxy" }, 1, true).message,
    /Target set to Proxy for 1 selected rule\./
  );
  const noop = batchFeedbackMessage({ kind: "enable" }, 2, false);
  assert.equal(noop.level, "warning");
  assert.match(noop.message, /No changes/);
});

test("hit badges skip disabled and not-yet-live rules", () => {
  const loaded = [
    { id: "a", enabled: true, type: "DOMAIN", payload: "a.example" },
    { id: "b", enabled: false, type: "DOMAIN", payload: "b.example" }
  ];
  const signatures = new Map(loaded.map((rule) => [rule.id, ruleSignature(rule)]));
  const stats = {
    available: true,
    by_rule: [
      { rule: "Domain,a.example", count: 2 },
      { rule: "Domain,b.example", count: 3 },
      { rule: "Domain,c.example", count: 4 }
    ]
  };
  const current = [
    ...loaded,
    // Added since load (unapplied) and edited since load: neither
    // may borrow the live rule's current connections.
    { id: "new", enabled: true, type: "DOMAIN", payload: "c.example" },
    { id: "a2", enabled: true, type: "DOMAIN", payload: "a.example" }
  ];
  const counts = matchRuleStats(current, stats, signatures);
  assert.equal(counts.get("a"), 2);
  assert.equal(counts.has("b"), false);
  assert.equal(counts.has("new"), false);
  assert.equal(counts.has("a2"), false);
  const edited = [{ ...loaded[0], payload: "c.example" }];
  assert.equal(matchRuleStats(edited, stats, signatures).size, 0);
});

test("shadow badge hides for disabled rules and says never matches", () => {
  const rules = [
    { id: "r1", enabled: true },
    { id: "r2", enabled: false }
  ];
  const warnings = [{ id: "r2", shadowed_by_id: "r1", shadowed_by: 0 }];
  assert.equal(shadowBadgeFor(rules[1], 1, rules, warnings), null);
  assert.match(
    shadowBadgeFor({ id: "r2", enabled: true }, 1, rules, warnings).text,
    /never matches/
  );
});

test("backup row actions disable while loading, errored, or restoring", () => {
  assert.equal(backupActionsDisabled({ phase: "ready", restoringId: null }), false);
  assert.equal(backupActionsDisabled({ phase: "loading", restoringId: null }), true);
  assert.equal(backupActionsDisabled({ phase: "error", restoringId: null }), true);
  assert.equal(backupActionsDisabled({ phase: "ready", restoringId: "x" }), true);
});

test("tab keyboard model wraps and jumps", () => {
  assert.equal(nextTabIndex(0, "ArrowRight", 7), 1);
  assert.equal(nextTabIndex(6, "ArrowRight", 7), 0);
  assert.equal(nextTabIndex(0, "ArrowLeft", 7), 6);
  assert.equal(nextTabIndex(3, "Home", 7), 0);
  assert.equal(nextTabIndex(3, "End", 7), 6);
  assert.equal(nextTabIndex(3, "Tab", 7), null);
});

test("B6: restore does not shadow the CSRF token", () => {
  const body = slice("async function restoreBackup", "\nfunction providerHandlers");
  assert.doesNotMatch(body, /let token\b/);
  assert.match(body, /let applyToken = null;/);
  assert.match(body, /request\("backup-restore", \{ id: backup\.id \}, \{ base: apiBase, token \}\)/);
  assert.match(body, /pollApplyUntilTerminal\(applyToken\)/);
});

test("restore/import lock first, resume autosave on failure, clear selection", () => {
  const restore = slice("async function restoreBackup", "\nfunction providerHandlers");
  // Lock is taken before the pending-autosave settle window.
  assert.ok(restore.indexOf("restoringId: backup.id") < restore.indexOf("await savePromise"));
  assert.ok(restore.indexOf("apply-started") < restore.indexOf("await savePromise"));
  assert.match(restore, /resumeAutosaveIfDirty\(\)/);
  assert.match(restore, /selectedRuleIds = new Set\(\);/);

  const perform = slice("async function performDraftImport", "\nfunction openRuleDialog");
  assert.match(perform, /importingDraft = true;[\s\S]*render\(\);/);
  assert.match(perform, /selectedRuleIds = new Set\(\);/);
  // Failure path resumes autosave; success-with-failed-load does not.
  const failureBlock = perform.slice(perform.indexOf("if (failure)"));
  assert.match(failureBlock, /resumeAutosaveIfDirty\(\)/);
  assert.match(perform, /dialog\.import\.importedReloadFailed/);

  // Central lock: dispatch rejects edits, render disables controls.
  assert.match(app, /if \(editLocked\(\) && isDraftEditAction\(action\.type\)\)/);
  assert.match(app, /t\("notice\.editLockedBusy"\)/);
  assert.match(app, /if \(editLocked\(\)\) \{[\s\S]*?element\.disabled = true;/);
});

test("load failure is not masked by success notices and locks editing", () => {
  const load = slice("async function load()", "\n// Another tab may have");
  assert.match(load, /loadFailed = true;/);
  assert.match(load, /dialog\.loadFailed/);
  assert.match(load, /return false;/);
  for (const marker of [
    "backups.restoreReloadFailed",
    "dialog.import.importedReloadFailed",
    "dialog.apply.appliedReloadFailed",
    "dialog.discard.reloadFailed"
  ]) {
    assert.ok(app.includes(marker), marker);
  }
});

test("batch focus, preserved bulk target, and hidden-delete guard are wired", () => {
  assert.match(app, /pendingSelectFocus = \{ id, source \};/);
  assert.match(app, /bulkTargetChanged: \(target\) => \{\s*bulkTarget = target;/);
  assert.match(app, /batchDeleteConfirmMessage\(selectedRuleIds\.size, hidden\)/);
  assert.match(app, /batchFeedbackMessage\(operation, count, changed\)/);
  assert.match(rulesSource, /state\.bulkTarget \|\| undefined/);
  assert.match(rulesSource, /bulk\.hiddenBySearch/);
  assert.match(rulesSource, /toggleSelected\?\.\(rule\.id, "checkbox"\)/);
  assert.match(rulesSource, /toggleSelected\?\.\(rule\.id, "summary"\)/);
});

test("dialogs and tabs carry the a11y wiring", () => {
  const trap = slice("function trapFocus", "\nfunction restoreFocus");
  assert.match(trap, /aria-labelledby/);
  assert.match(trap, /trigger\?\.isConnected/);
  assert.match(trap, /trigger\.focus\(\)/);
  assert.match(app, /data-diff-summary role="status" aria-live="polite"/);
  assert.match(app, /data-apply-body aria-live="polite"/);
  assert.match(app, /button\.tabIndex = active \? 0 : -1;/);
  assert.match(app, /nextTabIndex\(current, event\.key, WORKSPACE_TABS\.length\)/);
  assert.match(app, /scrollIntoView\(\{ block: "nearest", inline: "nearest" \}\)/);
  // Select mode announces Select/Deselect, not Edit.
  assert.match(rulesSource, /rules\.deselectRule/);
});

test("backups reload clears stale result; badges invalidate on edit", () => {
  const loadBackups = slice("async function loadBackups", "\nfunction backupHandlers");
  assert.match(loadBackups, /result: keepResult \? backupsView\.result : null/);
  assert.match(app, /loadBackups\(\{ keepResult: true \}\)/);
  assert.match(app, /state = \{ \.\.\.state, shadowWarnings: \[\] \};/);
  assert.match(app, /ruleStatsView = \{ phase: "idle", stats: null \};/);
  assert.match(app, /loadedRuleSignatures,/);
});

test("special rule ids never enter a selector; autosave failure surfaces", () => {
  assert.doesNotMatch(app, /\[data-rule-id="\$\{/);
  assert.match(app, /row\.dataset\.ruleId === String\(id\)/);
  assert.match(app, /t\("notice\.autosaveFailed", \{ message: describeError\(error\) \}\)/);
  assert.match(app, /error\?\.code === "duplicate_provider_name"/);
});

test("cache strings are r23.6 in app imports and main.htm", () => {
  assert.doesNotMatch(app, /r21\.[1-6]/);
  assert.match(app, /r23.6/);
  assert.doesNotMatch(mainHtm, /r21\.[1-6]/);
  assert.equal((mainHtm.match(/r23.6/g) || []).length, 2);
  // Every cache-busting ?v= in every frontend module and the view
  // is r23.6; no older leftover anywhere in the shipped frontend.
  const resources = new URL(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/",
    import.meta.url
  );
  let cacheStrings = 0;
  for (const name of readdirSync(resources)) {
    if (!name.endsWith(".js")) continue;
    const source = readFileSync(new URL(name, resources), "utf8");
    assert.doesNotMatch(source, /r21\.[1-6]/, name);
    for (const match of source.matchAll(/\?v=([^"']+)/g)) {
      cacheStrings += 1;
      assert.equal(match[1], "0.1.1-r23.6", `${name}: ${match[0]}`);
    }
  }
  assert.ok(cacheStrings >= 17, `only ${cacheStrings} cache strings`);
  for (const match of mainHtm.matchAll(/\?v=([^"']+)/g)) {
    assert.equal(match[1], "0.1.1-r23.6");
  }
});

test("export size warning prefers the backend envelope flags", () => {
  // Backend says over the limit even though the client blob is
  // small: warn, with the envelope's size.
  const over = {
    size_bytes: MAX_IMPORT_BYTES + 2048,
    import_limit_bytes: MAX_IMPORT_BYTES,
    exceeds_import_limit: true
  };
  const notice = exportNotice(10, over);
  assert.equal(notice.level, "warning");
  assert.match(notice.message, /cannot be re-imported/);
  assert.match(exportConfirmMessage(10, over), /Warning: this export is/);
  // Backend says within the limit even though the client blob
  // measures over: no warning.
  const within = {
    size_bytes: 1024,
    import_limit_bytes: MAX_IMPORT_BYTES,
    exceeds_import_limit: false
  };
  assert.equal(exportNotice(MAX_IMPORT_BYTES + 9999, within).level, "success");
  assert.doesNotMatch(exportConfirmMessage(MAX_IMPORT_BYTES + 9999, within), /Warning/);
  // Envelope size/limit without the flag still drive the check.
  assert.deepEqual(
    exportSizeInfo({ size_bytes: 2048, import_limit_bytes: 1024 }, 10),
    { byteSize: 2048, importLimitBytes: 1024, exceedsImportLimit: true }
  );
  // Older envelopes without the fields fall back to client size.
  assert.deepEqual(exportSizeInfo({}, 123), {
    byteSize: 123,
    importLimitBytes: MAX_IMPORT_BYTES,
    exceedsImportLimit: false
  });
  assert.equal(exportSizeInfo(null, MAX_IMPORT_BYTES + 1).exceedsImportLimit, true);
  assert.equal(
    exportSizeInfo({ size_bytes: "junk", exceeds_import_limit: "yes" }, 10).byteSize,
    10
  );
  // Wiring: app.js passes the envelope through.
  assert.match(app, /exportConfirmMessage\(blob\.size, response\.data\)/);
  assert.match(app, /exportNotice\(blob\.size, response\.data\)/);
});

test("draft import sends base_revision and handles draft_revision conflict", () => {
  const perform = slice("async function performDraftImport", "\nfunction openRuleDialog");
  // Revision is captured after the in-flight autosave settles, so
  // our own save is not mistaken for a concurrent change, and is
  // sent as base_revision (null = no saved draft).
  const settle = perform.indexOf("await savePromise");
  const capture = perform.indexOf("const baseRevision = state.revision ?? null;");
  const send = perform.indexOf('{ draft: parsed, base_revision: baseRevision }');
  assert.ok(settle >= 0 && capture > settle && send > capture, perform);
  // Conflict: clear notice, state refresh when no unsaved edits
  // would be discarded, reload prompt otherwise, retry guidance.
  assert.match(perform, /failure\.code === "draft_revision"/);
  assert.match(perform, /dialog\.import\.stoppedRefreshed/);
  assert.match(perform, /dialog\.import\.stoppedReloadFailed/);
  assert.match(perform, /dialog\.import\.stoppedUnsaved/);
  assert.match(perform, /const attemptedRefresh = !state\.dirty;/);
  assert.match(perform, /attemptedRefresh \? await load\(\) : false/);
  assert.match(perform, /attemptedRefresh/);
});

test("shadow badge names an unmanaged covering rule", () => {
  const rules = [
    { id: "r1", enabled: true },
    { id: "r2", enabled: true }
  ];
  const warnings = [{
    index: 1, id: "r2", shadowed_by: null, shadowed_by_id: null,
    shadowed_by_unmanaged: true, code: "shadowed_rule",
    message: "shadowed by unmanaged"
  }];
  const badge = shadowBadgeFor(rules[1], 1, rules, warnings);
  assert.equal(badge.text, "⚠ Shadowed by unmanaged rule — never matches");
  assert.equal(badge.ariaLabel, "Shadowed by unmanaged rule — never matches");
  assert.equal(badge.title, "shadowed by unmanaged");
  // Disabled rules still hide the badge.
  assert.equal(
    shadowBadgeFor({ id: "r2", enabled: false }, 1, rules, warnings),
    null
  );
  // The rendered badge carries the aria-label.
  assert.match(rulesSource, /setAttribute\("aria-label", shadow\.ariaLabel/);
});

test("stats key normalization mirrors backend rule_stats.rb", () => {
  const equal = [
    // DOMAIN / DOMAIN-SUFFIX: +., leading dot, trailing dot, case.
    [["DOMAIN-SUFFIX", "+.Example.COM."], ["DomainSuffix", "example.com"]],
    [["DOMAIN-SUFFIX", ".example.com"], ["DOMAIN-SUFFIX", "EXAMPLE.COM."]],
    [["DOMAIN", "+.www.example.com."], ["Domain", "www.example.com"]],
    // Keyword / geosite / process-name lowercase; GEOIP uppercase.
    [["DOMAIN-KEYWORD", "Track"], ["DomainKeyword", "track"]],
    [["GEOSITE", "Category-Ads"], ["GeoSite", "category-ads"]],
    [["PROCESS-NAME", "Curl.EXE"], ["ProcessName", "curl.exe"]],
    [["GEOIP", "cn"], ["GeoIP", "CN"]],
    // CIDR host-bit masking and bare-address host routes.
    [["IP-CIDR", "192.0.2.1/24"], ["IPCIDR", "192.0.2.0/24"]],
    [["IP-CIDR", "198.51.100.7"], ["IP-CIDR", "198.51.100.7/32"]],
    [["SRC-IP-CIDR", "10.1.2.3/8"], ["SrcIPCIDR", "10.0.0.0/8"]],
    // IPv6 canonical compression, masking, bare -> /128.
    [["IP-CIDR6", "2001:0db8:0000:0000:0000:0000:0000:0001/64"],
     ["IPCIDR6", "2001:db8::/64"]],
    [["IP-CIDR6", "2001:db8:0:0:0:0:0:1"], ["IP-CIDR6", "2001:db8::1/128"]],
    [["SRC-IP-CIDR6", "2001:db8::1/64"], ["SrcIPCIDR6", "2001:db8::/64"]],
    [["IP-CIDR6", "::ffff:192.0.2.1"], ["IP-CIDR6", "::ffff:c000:201/128"]]
  ];
  for (const [[typeA, payloadA], [typeB, payloadB]] of equal) {
    assert.equal(
      normalizeRuleStatsKey(typeA, payloadA),
      normalizeRuleStatsKey(typeB, payloadB),
      `${typeA},${payloadA} vs ${typeB},${payloadB}`
    );
  }
  // Backend does not strip trailing dots for keyword/geosite, and
  // unparseable CIDRs stay verbatim (case included).
  assert.notEqual(
    normalizeRuleStatsKey("DOMAIN-KEYWORD", "track."),
    normalizeRuleStatsKey("DOMAIN-KEYWORD", "track")
  );
  assert.notEqual(
    normalizeRuleStatsKey("GEOSITE", "ads."),
    normalizeRuleStatsKey("GEOSITE", "ads")
  );
  assert.notEqual(
    normalizeRuleStatsKey("IP-CIDR", "not-a-cidr"),
    normalizeRuleStatsKey("IP-CIDR", "NOT-A-CIDR")
  );
  assert.notEqual(
    normalizeRuleStatsKey("IP-CIDR", "192.000.2.1"),
    normalizeRuleStatsKey("IP-CIDR", "192.0.2.1/32")
  );
  assert.notEqual(
    normalizeRuleStatsKey("IP-CIDR", "192.0.2.0/33"),
    normalizeRuleStatsKey("IP-CIDR", "192.0.2.0/32")
  );

  // Draft-side spellings match the controller's canonical rows.
  const draft = [
    { id: "a", enabled: true, type: "DOMAIN-SUFFIX", payload: "+.Example.COM." },
    { id: "b", enabled: true, type: "IP-CIDR", payload: "192.0.2.1/24" },
    { id: "c", enabled: true, type: "IP-CIDR6", payload: "2001:db8:0:0:0:0:0:1" },
    { id: "d", enabled: true, type: "PROCESS-NAME", payload: "Curl" },
    { id: "e", enabled: true, type: "GEOIP", payload: "cn" }
  ];
  const stats = {
    available: true,
    by_rule: [
      { rule: "DomainSuffix,example.com", type: "DomainSuffix", count: 1 },
      { rule: "IPCIDR,192.0.2.0/24", type: "IPCIDR", count: 2 },
      { rule: "IPCIDR6,2001:db8::1/128", type: "IPCIDR6", count: 3 },
      { rule: "ProcessName,curl", type: "ProcessName", count: 4 },
      { rule: "GeoIP,CN", type: "GeoIP", count: 5 }
    ]
  };
  const counts = matchRuleStats(draft, stats);
  assert.deepEqual(
    draft.map((rule) => counts.get(rule.id)),
    [1, 2, 3, 4, 5]
  );
});

test("Draft menu keyboard navigation wraps and jumps", () => {
  assert.equal(nextMenuIndex(-1, "ArrowDown", 2), 0);
  assert.equal(nextMenuIndex(-1, "ArrowUp", 2), 1);
  assert.equal(nextMenuIndex(1, "ArrowDown", 2), 0);
  assert.equal(nextMenuIndex(0, "ArrowUp", 2), 1);
  assert.equal(nextMenuIndex(1, "Home", 2), 0);
  assert.equal(nextMenuIndex(0, "End", 2), 1);
  assert.equal(nextMenuIndex(0, "ArrowDown", 0), -1);
});

test("Rules toolbar is one row with Export/Import in the Draft menu", () => {
  // Menu button pattern with both actions as menuitems.
  assert.match(rulesSource, /id="rs-draft-menu-button"[^>]*aria-haspopup="menu"[^>]*aria-expanded="false"[^>]*aria-controls="rs-draft-menu"/);
  assert.match(rulesSource, /id="rs-draft-menu" class="rs-draft-menu" role="menu"[^>]*hidden/);
  assert.match(rulesSource, /id="rs-export-draft" class="rs-draft-menu-item"[^>]*role="menuitem" tabindex="-1"/);
  assert.match(rulesSource, /id="rs-import-draft" class="rs-draft-menu-item"[^>]*role="menuitem" tabindex="-1"/);
  // Roving focus: Tab closes from item and from the button.
  assert.match(rulesSource, /event\.key === "Tab"[\s\S]*?close\(\);/);
  assert.equal((rulesSource.match(/event\.key === "Tab"/g) || []).length, 2);
  // Esc closes + refocuses; outside click and focusout close.
  assert.match(rulesSource, /event\.key === "Escape"[\s\S]*?close\(true\)/);
  // Single global outside-click listener, wired once; renders only
  // swap the active menu, so listeners never accumulate.
  assert.equal((rulesSource.match(/document\.addEventListener\("click"/g) || []).length, 1);
  assert.match(rulesSource, /if \(draftMenuDocumentClickWired\) return;/);
  assert.match(rulesSource, /activeDraftMenu = \{ wrap, close \};/);
  assert.match(rulesSource, /addEventListener\("focusout"/);
  const style = read(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/style.css"
  );
  assert.match(style, /\.rs-rule-toolbar \{[^}]*flex-wrap: nowrap/);
  assert.match(style, /\.rs-rule-search \{[^}]*flex: 1 1 12rem/);
  assert.match(style, /\.rs-draft-menu \{[^}]*position: absolute/);
  // No later rule re-enables wrapping on desktop: the only
  // .rs-rule-toolbar-actions wrap left is inside the <=720px block.
  assert.equal((style.match(/\.rs-rule-toolbar-actions \{ flex-wrap: wrap; \}/g) || []).length, 1);
  assert.match(style, /@media \(max-width: 720px\) \{\s*\.rs-rule-toolbar-actions \{ flex-wrap: wrap; \}/);
});

test("no local const shadows imported tabLabel (TDZ crash on device)", async () => {
  const app = await readFile(new URL("../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js", import.meta.url), "utf8");
  assert.doesNotMatch(app, /const tabLabel\s*=/);
});
