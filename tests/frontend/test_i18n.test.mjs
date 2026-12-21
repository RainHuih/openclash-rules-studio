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
