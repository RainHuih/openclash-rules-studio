import test from "node:test";
import assert from "node:assert/strict";
import { safeHttpsUrl, selfUpdateView, updateStatusText } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/about.js";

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

test("selfUpdateView button states", () => {
  const available = { update: { status: "update_available", latest: "0.1.1-r21", current: "0.1.1-r20" } };
  let view = selfUpdateView(available);
  assert.equal(view.showButton, true);
  assert.equal(view.buttonLabel, "Update now");
  assert.equal(view.buttonDisabled, false);
  assert.equal(view.confirming, false);

  view = selfUpdateView({ ...available, confirmingUpdate: true });
  assert.equal(view.confirming, true);
  assert.equal(view.latest, "0.1.1-r21");

  view = selfUpdateView({ ...available, updating: true, confirmingUpdate: true });
  assert.equal(view.buttonLabel, "Updating…");
  assert.equal(view.buttonDisabled, true);
  assert.equal(view.confirming, false);
  assert.match(view.resultText, /Downloading/);

  view = selfUpdateView({ ...available, updateResult: { ok: true, from: "0.1.1-r20", to: "0.1.1-r21" } });
  assert.equal(view.showButton, false);
  assert.equal(view.showReload, true);
  assert.match(view.resultText, /Updated to 0\.1\.1-r21/);

  view = selfUpdateView({ ...available, updateResult: { ok: false, message: "checksum_mismatch" } });
  assert.equal(view.showReload, false);
  assert.match(view.resultText, /Update failed/);

  view = selfUpdateView({ update: { status: "up_to_date", current: "0.1.1-r20" } });
  assert.equal(view.showButton, false);
  assert.equal(selfUpdateView({}).showButton, false);
});
