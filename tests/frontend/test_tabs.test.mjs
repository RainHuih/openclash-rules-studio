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
