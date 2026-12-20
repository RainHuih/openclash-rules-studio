import test from "node:test";
import assert from "node:assert/strict";
import { openDialogWhenConnected, safeHttpsUrl, selfUpdateView, shouldAutoCheckUpdate, updateBadgeVisible, updateStatusText } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/about.js";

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

// Minimal DOM stub: just enough for renderAboutWorkspace, whose
// real bug was timing (showModal before the caller appended the
// detached root), so the stub models connectedness faithfully --
// showModal throws InvalidStateError while disconnected, exactly
// like Chrome.
class FakeElement {
  constructor(tag) {
    this.tagName = tag.toUpperCase();
    this.children = [];
    this.attributes = {};
    this.dataset = {};
    this.listeners = {};
    this.className = "";
    this.disabled = false;
    this.open = false;
    this.focused = false;
    this._connected = false;
    this._text = "";
  }
  get isConnected() { return this._connected; }
  set textContent(value) { this._text = String(value); }
  get textContent() { return this._text; }
  set innerHTML(html) {
    this.children = [];
    for (const match of String(html).matchAll(/<([a-zA-Z][\w-]*)((?:\s+[\w-]+(?:="[^"]*")?)*)\s*>/g)) {
      const element = new FakeElement(match[1]);
      for (const attr of match[2].matchAll(/([\w-]+)(?:="([^"]*)")?/g)) {
        element.attributes[attr[1]] = attr[2] ?? "";
        if (attr[1] === "class") element.className = attr[2] ?? "";
      }
      this.appendChild(element);
    }
  }
  get innerHTML() { return ""; }
  setAttribute(name, value) {
    this.attributes[name] = String(value);
    if (name === "open") this.open = true;
  }
  getAttribute(name) { return this.attributes[name] ?? null; }
  appendChild(child) {
    this.children.push(child);
    if (child instanceof FakeElement) child.setConnected(this._connected);
    return child;
  }
  append(...nodes) { nodes.forEach((node) => this.appendChild(node)); }
  setConnected(value) {
    this._connected = value;
    this.children.forEach((child) => {
      if (child instanceof FakeElement) child.setConnected(value);
    });
  }
  matches(selector) {
    if (selector.startsWith(".")) return this.className.split(/\s+/).includes(selector.slice(1));
    const attr = selector.match(/^\[([\w-]+)\]$/);
    if (attr) return attr[1] in this.attributes || attr[1].replace(/^data-/, "") in this.dataset;
    return this.tagName === selector.toUpperCase();
  }
  querySelector(selector) {
    for (const child of this.children) {
      if (!(child instanceof FakeElement)) continue;
      if (child.matches(selector)) return child;
      const found = child.querySelector(selector);
      if (found) return found;
    }
    return null;
  }
  addEventListener(type, listener) {
    (this.listeners[type] ||= []).push(listener);
  }
  dispatch(type) {
    (this.listeners[type] || []).forEach((listener) => listener({ type, preventDefault() {} }));
  }
  focus() { this.focused = true; }
  showModal() {
    if (!this.isConnected) {
      const error = new Error("not connected");
      error.name = "InvalidStateError";
      throw error;
    }
    this.open = true;
  }
  close() { this.open = false; }
}

test("renderAboutWorkspace confirm dialog opens after append, Esc syncs state", async () => {
  const { renderAboutWorkspace } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/about.js"
  );
  const previousDocument = globalThis.document;
  globalThis.document = {
    createElement: (tag) => new FakeElement(tag),
    createTextNode: (text) => ({ textContent: text })
  };
  try {
    const calls = [];
    const handlers = {
      checkUpdate: () => calls.push("check"),
      requestUpdate: () => calls.push("request"),
      cancelUpdate: () => calls.push("cancel"),
      confirmUpdate: () => calls.push("confirm"),
      reloadPage: () => calls.push("reload")
    };
    const about = {
      info: null,
      update: { status: "update_available", latest: "0.1.1-r22", current: "0.1.1-r21" },
      confirmingUpdate: true
    };

    // Caller pattern in app.js: build detached, append synchronously.
    const root = renderAboutWorkspace(about, handlers);
    const dialog = root.querySelector("dialog");
    assert.ok(dialog, "confirm dialog rendered");
    assert.equal(dialog.open, false, "not opened while detached");
    const container = new FakeElement("div");
    container.setConnected(true);
    container.appendChild(root);
    await Promise.resolve();
    assert.equal(dialog.open, true, "opened once connected");
    assert.equal(dialog.querySelector("[data-confirm-cancel]").focused, true);

    // Esc: native "cancel" event must sync confirmingUpdate via
    // cancelUpdate, or the next render resurrects the dialog.
    dialog.dispatch("cancel");
    assert.deepEqual(calls, ["cancel"]);

    // Late append (after the first microtask): bounded retry must
    // still open it instead of silently never showing.
    const lateRoot = renderAboutWorkspace(about, handlers);
    const lateDialog = lateRoot.querySelector("dialog");
    await new Promise((resolve) => setTimeout(resolve, 35));
    assert.equal(lateDialog.open, false);
    container.appendChild(lateRoot);
    await new Promise((resolve) => setTimeout(resolve, 35));
    assert.equal(lateDialog.open, true, "retry opened after late append");
  } finally {
    globalThis.document = previousDocument;
  }
});

test("auto-check runs once per session and badge tracks availability", () => {
  assert.equal(shouldAutoCheckUpdate({}), true);
  assert.equal(shouldAutoCheckUpdate({ autoChecked: true }), false);
  assert.equal(shouldAutoCheckUpdate({ checking: true }), false);
  assert.equal(
    shouldAutoCheckUpdate({ update: { status: "up_to_date" } }), false);

  const available = { update: { status: "update_available", latest: "0.1.1-r23" } };
  assert.equal(updateBadgeVisible(available), true);
  assert.equal(updateBadgeVisible({ ...available, updateResult: { ok: true } }), false);
  assert.equal(updateBadgeVisible({ ...available, updateResult: { ok: false } }), true);
  assert.equal(updateBadgeVisible({ update: { status: "up_to_date" } }), false);
  assert.equal(updateBadgeVisible({}), false);
});
