import test from "node:test";
import assert from "node:assert/strict";
import { safeHttpsUrl, updateStatusText } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/about.js";

test("update status text covers all states", () => {
  assert.equal(updateStatusText(null), "");
  assert.match(updateStatusText({ status: "update_available", latest: "0.1.1-r20", current: "0.1.1-r19" }), /r20/);
  assert.match(updateStatusText({ status: "up_to_date", current: "0.1.1-r19" }), /Up to date/);
  assert.equal(updateStatusText({ status: "unavailable", message: "private" }), "private");
});

test("safeHttpsUrl only allows https release links", () => {
  assert.equal(
    safeHttpsUrl("https://github.com/example/releases/v1"),
    "https://github.com/example/releases/v1"
  );
  for (const bad of [
    "javascript:alert(1)",
    "java\tscript:alert(1)",
    "data:text/html,<script>1</script>",
    "http://github.com/example/releases/v1",
    "//github.com/example/releases/v1",
    "",
    null,
    undefined
  ]) {
    assert.equal(safeHttpsUrl(bad), null, String(bad));
  }
});
