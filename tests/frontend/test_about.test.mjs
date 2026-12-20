import test from "node:test";
import assert from "node:assert/strict";
import { openDialogWhenConnected, safeHttpsUrl, selfUpdateView, updateStatusText } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/about.js";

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

test("update confirm dialog opens only once connected (blank About regression)", async () => {
  // showModal() on a disconnected dialog throws InvalidStateError in
  // browsers; renderAboutWorkspace builds a detached root, so opening
  // must defer until the caller appends it.
  let focused = false;
  const dialog = {
    isConnected: false,
    open: false,
    showModal() {
      if (!this.isConnected) {
        const error = new Error("not connected");
        error.name = "InvalidStateError";
        throw error;
      }
      this.open = true;
    },
    setAttribute(name) { if (name === "open") this.open = true; }
  };
  openDialogWhenConnected(dialog, { focus: () => { focused = true; } });
  assert.equal(dialog.open, false);
  dialog.isConnected = true; // caller appends root before microtask runs
  await Promise.resolve();
  assert.equal(dialog.open, true);
  assert.equal(focused, true);
});

test("selfUpdateView tolerates missing fields in every update outcome", () => {
  const available = { update: { status: "update_available", latest: "0.1.1-r22", current: "0.1.1-r21" } };
  for (const about of [
    { ...available, updating: true },
    { ...available, updateResult: { ok: true } },
    { ...available, updateResult: { ok: false } },
    { ...available, updateResult: { ok: false, message: "not_newer" } },
    { update: null, updateResult: { ok: false, message: "network" } },
    {}
  ]) {
    const view = selfUpdateView(about);
    assert.equal(typeof view.resultText, "string");
    assert.ok(!view.resultText.includes("undefined"), view.resultText);
  }
});
