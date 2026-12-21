import test from "node:test";
import assert from "node:assert/strict";
import {
  LANGUAGE_STORAGE_KEY,
  MESSAGES,
  SUPPORTED_LANGUAGES,
  detectLanguage,
  getLanguage,
  normalizeLanguage,
  setLanguage,
  t,
  tn,
  translate
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/i18n.js";
import { tabLabel } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tabs.js";
import {
  batchDeleteConfirmMessage,
  hitBadgeText,
  ruleAriaLabel
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js";

test("dictionaries have identical keys in en and zh-cn", () => {
  assert.deepEqual([...SUPPORTED_LANGUAGES], ["en", "zh-cn"]);
  const enKeys = Object.keys(MESSAGES.en).sort();
  const zhKeys = Object.keys(MESSAGES["zh-cn"]).sort();
  assert.deepEqual(zhKeys, enKeys);
  for (const key of enKeys) {
    assert.ok(MESSAGES.en[key].length > 0, `en ${key}`);
    assert.ok(MESSAGES["zh-cn"][key].length > 0, `zh-cn ${key}`);
    // Placeholder parity: a translation must not drop or invent
    // interpolation slots.
    const slots = (text) =>
      [...text.matchAll(/\{(\w+)\}/g)].map((match) => match[1]).sort();
    assert.deepEqual(
      slots(MESSAGES["zh-cn"][key]), slots(MESSAGES.en[key]), key
    );
  }
});

test("normalizeLanguage maps zh variants and rejects the rest", () => {
  assert.equal(normalizeLanguage("zh"), "zh-cn");
  assert.equal(normalizeLanguage("zh-CN"), "zh-cn");
  assert.equal(normalizeLanguage("zh_TW"), "zh-cn");
  assert.equal(normalizeLanguage("zh-Hans-CN"), "zh-cn");
  assert.equal(normalizeLanguage("en"), "en");
  assert.equal(normalizeLanguage("en-US"), "en");
  assert.equal(normalizeLanguage("fr-FR"), null);
  assert.equal(normalizeLanguage(""), null);
  assert.equal(normalizeLanguage(null), null);
  assert.equal(normalizeLanguage(undefined), null);
});

test("detectLanguage priority: storage > html lang > navigator > en", () => {
  assert.equal(detectLanguage({
    stored: "en", documentLang: "zh-cn", navigatorLanguage: "zh-cn"
  }), "en");
  assert.equal(detectLanguage({
    stored: "zh-cn", documentLang: "en", navigatorLanguage: "en"
  }), "zh-cn");
  assert.equal(detectLanguage({
    stored: null, documentLang: "zh-cn", navigatorLanguage: "en"
  }), "zh-cn");
  assert.equal(detectLanguage({
    stored: "fr", documentLang: "", navigatorLanguage: "zh-CN"
  }), "zh-cn");
  assert.equal(detectLanguage({
    stored: null, documentLang: "de", navigatorLanguage: "fr"
  }), "en");
  assert.equal(detectLanguage({
    stored: null, documentLang: null, navigatorLanguage: null
  }), "en");
  // Storage-like source is read through the namespaced key.
  const storage = {
    getItem: (key) => (key === LANGUAGE_STORAGE_KEY ? "zh-cn" : null)
  };
  assert.equal(detectLanguage({
    storage, documentLang: "en", navigatorLanguage: "en"
  }), "zh-cn");
  // Throwing storage (blocked cookies) degrades to the next source.
  const blocked = { getItem: () => { throw new Error("blocked"); } };
  assert.equal(detectLanguage({
    storage: blocked, documentLang: "zh-cn", navigatorLanguage: "en"
  }), "zh-cn");
});

test("t interpolates, falls back to en, then to the key", () => {
  assert.equal(
    translate("header.stats", { rules: 3, providers: 2, filters: 1 }, "en"),
    "3 Rules · 2 Providers · 1 Fake-IP"
  );
  assert.equal(
    translate("header.stats", { rules: 3, providers: 2, filters: 1 }, "zh-cn"),
    "3 条规则 · 2 个规则集 · 1 条 Fake-IP"
  );
  // Missing params leave the slot visible instead of "undefined".
  assert.match(translate("header.stats", { rules: 3 }, "en"), /\{providers\}/);
  assert.equal(translate("no.such.key", null, "zh-cn"), "no.such.key");
  assert.equal(translate("tabs.rules", null, "fr"), "Rules");
});

test("tn picks one/other by count", () => {
  setLanguage("en", { persist: false });
  assert.equal(tn("rules.managedCount", 1), "1 managed rule");
  assert.equal(tn("rules.managedCount", 2), "2 managed rules");
  assert.equal(tn("badge.currentConnections", 1), "1 current connection");
  setLanguage("zh-cn", { persist: false });
  assert.equal(tn("rules.managedCount", 1), "1 条托管规则");
  assert.equal(tn("rules.managedCount", 5), "5 条托管规则");
  setLanguage("en", { persist: false });
});

test("setLanguage persists the override and rejects unsupported", () => {
  const writes = [];
  const storage = { setItem: (key, value) => writes.push([key, value]) };
  assert.equal(setLanguage("zh-CN", { storage }), "zh-cn");
  assert.equal(getLanguage(), "zh-cn");
  assert.deepEqual(writes, [[LANGUAGE_STORAGE_KEY, "zh-cn"]]);
  assert.equal(setLanguage("fr", { storage }), null);
  assert.equal(getLanguage(), "zh-cn");
  // Blocked storage still switches for the session.
  const blocked = { setItem: () => { throw new Error("blocked"); } };
  assert.equal(setLanguage("en", { storage: blocked }), "en");
  assert.equal(getLanguage(), "en");
});

test("main UI strings follow the selected language", () => {
  setLanguage("zh-cn", { persist: false });
  try {
    assert.equal(tabLabel("rules"), "规则");
    assert.equal(tabLabel("providers"), "规则集");
    assert.equal(tabLabel("about"), "关于");
    assert.equal(t("header.applyChanges"), "应用修改");
    assert.equal(batchDeleteConfirmMessage(3, 0), "删除已选的 3 条规则？");
    assert.equal(hitBadgeText(2), "2 个当前连接");
    assert.equal(
      ruleAriaLabel({ type: "DOMAIN", payload: "example.com", target: "DIRECT" }),
      "DOMAIN example.com → DIRECT"
    );
  } finally {
    setLanguage("en", { persist: false });
  }
  assert.equal(tabLabel("rules"), "Rules");
  assert.equal(tabLabel("unknown-tab"), "unknown-tab");
});

import { renderProviderRefreshButton } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js";
import { testResultSummary } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js";
import {
  selfUpdateView,
  updateStatusText
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/about.js";

test("providers/tester/about strings follow the selected language", () => {
  setLanguage("zh-cn", { persist: false });
  try {
    assert.match(renderProviderRefreshButton({ name: "Example" }), />刷新<\/button>/);
    assert.match(
      renderProviderRefreshButton({ name: "Example" }, { refreshing: true }),
      /rs-spinner[^>]*><\/span>刷新中…/);
    assert.equal(t("tester.providerEntries", { count: 2 }), "规则集条目（2）");
    assert.equal(
      testResultSummary({
        source: "draft", evaluated: 3,
        matched: { index: 2, target: "Proxy" }
      }),
      "规则 #2 在已保存的草稿中最先匹配 → Proxy"
    );
    assert.equal(t("about.checkForUpdates"), "检查更新");
    assert.equal(
      updateStatusText({ status: "up_to_date", current: "0.1.1-r23" }),
      "已是最新版本（0.1.1-r23）"
    );
    assert.equal(
      selfUpdateView({ update: { status: "update_available" } }).buttonLabel,
      "立即更新"
    );
    assert.equal(
      t("about.whatsNewIn", { version: "0.1.1-r24" }),
      "0.1.1-r24 更新内容"
    );
  } finally {
    setLanguage("en", { persist: false });
  }
  assert.match(renderProviderRefreshButton({ name: "Example" }), />Refresh<\/button>/);
});

test("M-F4: backups/filters/library/review strings follow language", async () => {
  const { backupDiffSummary } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/backups.js"
  );
  const { libraryVariants } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/library.js"
  );
  const { describeError } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/review.js"
  );
  setLanguage("zh-cn", { persist: false });
  try {
    assert.equal(t("backups.title"), "备份");
    assert.equal(
      backupDiffSummary({ identical: true }), "与当前配置相同。");
    assert.equal(
      backupDiffSummary({
        identical: false, rules: [{}], providers: [{}, {}], filters: []
      }),
      "1 条规则已变更 · 2 个规则集已变更"
    );
    assert.equal(t("filters.title"), "Fake-IP 排除项");
    assert.equal(t("filters.addFilters"), "添加过滤条目");
    assert.equal(t("library.title"), "blackmatrix7 规则库");
    assert.equal(t("library.noMatch"), "没有规则集匹配当前过滤。");
    assert.equal(
      libraryVariants({ name: "Example", standard_url: "https://example.com/a.yaml" })[0].label,
      "标准"
    );
    assert.equal(t("review.showDiffDetail"), "显示差异详情");
    assert.match(
      describeError(Object.assign(new Error("stale"), { code: "stale_draft" })),
      /重新加载页面/
    );
    // Dialog main strings (apply/discard/import/export/provider/rule).
    assert.equal(t("dialog.apply.title"), "应用修改");
    assert.equal(t("dialog.apply.confirm"), "确认应用");
    assert.equal(t("notice.discardConfirm"), "放弃已保存的草稿并重新加载当前配置？");
    assert.equal(t("dialog.import.title"), "导入草稿？");
    assert.equal(t("dialog.export.cancelled"), "导出已取消。");
    assert.equal(t("dialog.provider.add"), "添加规则集");
    assert.equal(t("dialog.list.addTitle"), "添加规则集（URL）");
    assert.equal(t("dialog.rule.add"), "添加规则");
    assert.equal(t("backups.restoreTitle"), "恢复备份？");
  } finally {
    setLanguage("en", { persist: false });
  }
  // English fallback keeps the original wording.
  assert.equal(backupDiffSummary({ identical: true }),
    "Identical to the live configuration.");
  assert.equal(t("dialog.apply.title"), "Apply changes");
});

test("M-F4: covered modules route main strings through t()", async () => {
  const { readFileSync } = await import("node:fs");
  const read = (name) => readFileSync(
    new URL(
      `../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/${name}`,
      import.meta.url
    ),
    "utf8"
  );
  for (const name of ["backups.js", "filters.js", "library.js", "review.js"]) {
    const source = read(name);
    assert.match(source, /from "\.\/i18n\.js\?v=0\.1\.1-r23\.2"/, name);
    assert.match(source, /\bt\("/, name);
  }
  const app = read("app.js");
  for (const key of [
    "dialog.apply.title", "dialog.import.title", "dialog.export.cancelled",
    "dialog.provider.add", "dialog.list.addTitle", "backups.restoreTitle",
    "filters.promptTitle"
  ]) {
    assert.ok(app.includes(`t("${key}"`), key);
  }
  // No hard-coded English main strings left in the covered modules.
  const hardcoded = [
    "No backups yet", "Loading backups", "Fake-IP exclusions",
    "No Fake-IP exclusions yet", "Online catalog unavailable",
    "No rule sets match", "Show diff detail",
    "No differences between the draft"
  ];
  for (const name of ["backups.js", "filters.js", "library.js", "review.js"]) {
    const source = read(name);
    for (const text of hardcoded) {
      assert.ok(!source.includes(text), `${name}: ${text}`);
    }
  }
});
