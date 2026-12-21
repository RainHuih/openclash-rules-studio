import test from "node:test";
import assert from "node:assert/strict";
import {
  WORKSPACE_TABS,
  shouldLoadLibrary
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tabs.js";

test("workspace tabs place Library after Rule Lists and have no Review tab", () => {
  assert.deepEqual(
    WORKSPACE_TABS.map(([id]) => id),
    ["rules", "test", "providers", "library", "filters", "backups", "about"]
  );
  assert.deepEqual(
    WORKSPACE_TABS.map(([, label]) => label),
    ["Rules", "Test", "Rule Lists", "Library", "Fake-IP", "Backups", "About"]
  );
});

test("only entering Library triggers a catalog load", () => {
  assert.equal(shouldLoadLibrary("rules", "library"), true);
  assert.equal(shouldLoadLibrary("providers", "library"), true);
  assert.equal(shouldLoadLibrary("library", "filters"), false);
  assert.equal(shouldLoadLibrary("rules", "providers"), false);
  assert.equal(shouldLoadLibrary("library", "library"), false);
});

test("tabLabel follows the UI language with English fallback", async () => {
  const { setLanguage } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/i18n.js"
  );
  const { tabLabel } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tabs.js"
  );
  setLanguage("en", { persist: false });
  assert.equal(tabLabel("providers"), "Rule Lists");
  setLanguage("zh-cn", { persist: false });
  try {
    assert.equal(tabLabel("providers"), "规则集");
    assert.equal(tabLabel("filters"), "Fake-IP");
  } finally {
    setLanguage("en", { persist: false });
  }
  assert.equal(tabLabel("nope"), "nope");
});
