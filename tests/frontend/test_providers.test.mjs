import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  PROVIDER_COLUMNS,
  maskProviderUrl,
  providerChangesFromForm,
  providerFormatOptions,
  renderProvider
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js";

function provider(overrides = {}) {
  return {
    id: "provider-1",
    name: "Example",
    type: "http",
    behavior: "classical",
    interval: 86400,
    proxy: "DIRECT",
    url: "https://example.com/rules.yaml",
    extra: {},
    ...overrides
  };
}

test("provider URL is masked but editable", () => {
  const html = renderProvider(
    provider({ url: "https://u:p@example.com/a?token=x" })
  );

  assert.equal(maskProviderUrl("https://u:p@example.com/a?token=x"), "https://example.com/a");
  assert.match(html, /https:\/\/example\.com\/a/);
  assert.doesNotMatch(html, /token=x/);
  assert.doesNotMatch(html, /u:p@/);
});

test("provider names are escaped in rendered summaries", () => {
  const html = renderProvider(provider({ name: "<script>alert(1)</script>" }));
  assert.doesNotMatch(html, /<script>/);
  assert.match(html, /&lt;script&gt;/);
});

test("providers without an interval do not show a blank seconds label", () => {
  const html = renderProvider(provider({ type: "file", interval: undefined }));
  assert.doesNotMatch(html, /·\s*s/);
  assert.match(html, /No auto update/);
});

test("format options preserve mrs/text and default new providers to yaml", () => {
  const selected = (current) =>
    providerFormatOptions(current).find((option) => option.selected)?.value;

  assert.equal(selected("mrs"), "mrs");
  assert.equal(selected("text"), "text");
  assert.equal(selected("yaml"), "yaml");
  assert.equal(selected(undefined), "yaml");
  assert.equal(selected("custom"), "custom");
  assert.ok(providerFormatOptions("custom").some((option) => option.value === "custom"));
});

test("editing a provider keeps its format instead of forcing yaml", () => {
  const existing = provider({ format: "mrs", url: "https://example.com/rules.mrs" });
  const changes = providerChangesFromForm({
    name: "Example",
    type: "http",
    behavior: "classical",
    format: "mrs",
    url: "https://example.com/rules.mrs",
    interval: "86400",
    proxy: "DIRECT"
  }, existing);

  assert.equal(changes.format, "mrs");
});

test("new providers default to yaml format", () => {
  const changes = providerChangesFromForm({
    name: "New",
    type: "http",
    behavior: "domain",
    url: "https://example.com/rules.txt",
    interval: "86400",
    proxy: "DIRECT"
  });

  assert.equal(changes.format, "yaml");
  assert.equal("url_redacted" in changes, false);
});

test("interval 0 (no auto update) is preserved through the dialog", () => {
  const existing = provider({ interval: 0 });
  const changes = providerChangesFromForm({
    name: "Example",
    type: "http",
    behavior: "classical",
    format: "yaml",
    url: existing.url,
    interval: "0",
    proxy: "DIRECT"
  }, existing);

  assert.equal(changes.interval, 0);
});

test("changing the URL clears url_redacted so the old secret is not restored", () => {
  const existing = provider({
    url: "https://example.com/rules.yaml",
    url_redacted: true
  });
  const base = {
    name: "Example",
    type: "http",
    behavior: "classical",
    format: "yaml",
    interval: "86400",
    proxy: "DIRECT"
  };

  const edited = providerChangesFromForm(
    { ...base, url: "https://example.com/other.yaml" }, existing
  );
  const cleared = providerChangesFromForm({ ...base, url: "" }, existing);
  const tokenDropped = providerChangesFromForm(
    { ...base, url: "https://example.com/rules.yaml" },
    provider({ url: "https://example.com/rules.yaml?token=secret", url_redacted: true })
  );

  assert.equal(edited.url_redacted, false);
  assert.equal(cleared.url_redacted, false);
  assert.equal(tokenDropped.url_redacted, false);
});

test("an untouched URL keeps its original url_redacted value", () => {
  const existing = provider({
    url: "https://example.com/rules.yaml",
    url_redacted: true
  });
  const changes = providerChangesFromForm({
    name: "Renamed",
    type: "http",
    behavior: "classical",
    format: "yaml",
    url: "https://example.com/rules.yaml",
    interval: "0",
    proxy: "DIRECT"
  }, existing);

  assert.equal(changes.url_redacted, true);
  assert.equal(changes.name, "Renamed");
});

test("provider dialog warns that editing a redacted URL discards its hidden token", () => {
  const app = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(app, /data-url-redacted-hint/);
  assert.match(app, /dialog\.provider\.urlRedactedHint/);
  assert.match(app, /provider\?\.url_redacted/);
});

test("switching provider type clears stale url/path/payload fields", async () => {
  const { providerTypeOptions, providerBehaviorOptions } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
  );
  const { createInitialState, reduce } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/state.js"
  );
  const base = { name: "P", behavior: "classical", format: "yaml", interval: "0", proxy: "DIRECT" };

  const toFile = providerChangesFromForm(
    { ...base, type: "file", url: "./rule_provider/p.yaml" },
    provider({ payload: ["DOMAIN,x"] })
  );
  assert.equal(toFile.path, "./rule_provider/p.yaml");
  assert.equal(toFile.url, null);
  assert.equal(toFile.payload, null);

  const toInline = providerChangesFromForm(
    { ...base, type: "inline", url: "" },
    provider({ path: "./rule_provider/p.yaml" })
  );
  assert.equal(toInline.url, null);
  assert.equal(toInline.path, null);
  assert.deepEqual(toInline.payload, []);

  const inlineKept = providerChangesFromForm(
    { ...base, type: "inline", url: "" },
    provider({ type: "inline", payload: ["DOMAIN,x"] })
  );
  assert.deepEqual(inlineKept.payload, ["DOMAIN,x"]);

  // Null changes delete the keys in state instead of rendering empties.
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [],
      providers: [provider({ path: "./rule_provider/p.yaml", payload: ["DOMAIN,x"] })],
      fake_ip_filters: []
    }
  });
  const edited = reduce(loaded, {
    type: "provider-edited",
    id: "provider-1",
    changes: providerChangesFromForm(
      { ...base, type: "http", url: "https://example.com/p.yaml" },
      loaded.draft.providers[0]
    )
  });
  assert.equal("path" in edited.draft.providers[0], false);
  assert.equal("payload" in edited.draft.providers[0], false);
  assert.equal(edited.draft.providers[0].url, "https://example.com/p.yaml");

  // Unknown type/behavior preserved as selected (current) options.
  const typeOptions = providerTypeOptions("custom-type");
  assert.equal(typeOptions.find((option) => option.selected)?.value, "custom-type");
  assert.match(typeOptions.at(-1).label, /\(current\)/);
  assert.equal(
    providerBehaviorOptions("weird").find((option) => option.selected)?.value,
    "weird"
  );
  assert.equal(
    providerTypeOptions("file").find((option) => option.selected)?.value,
    "file"
  );
});

test("rule lists render as a table: columns contract and cell order", () => {
  assert.deepEqual(PROVIDER_COLUMNS, ["Name", "Type", "Source", "Behavior", "Interval", "Actions"]);
  const html = renderProvider(provider());
  const cells = [
    'class="rs-provider-name"',
    'class="rs-provider-type"',
    'class="rs-provider-source"',
    'class="rs-provider-behavior"',
    'class="rs-provider-interval"'
  ].map((needle) => html.indexOf(needle));
  assert.ok(cells.every((index) => index >= 0));
  assert.deepEqual(cells, [...cells].sort((a, b) => a - b));
  assert.match(html, /title="https:\/\/example\.com\/rules\.yaml"/);
  assert.match(html, />classical</);
  assert.match(html, />86400s</);
});

test("file providers show their path in the Source cell", () => {
  const html = renderProvider(provider({ type: "file", path: "./rule_provider/example.yaml" }));
  assert.match(html, /rs-provider-source" title="\.\/rule_provider\/example\.yaml"/);
});

test("provider header and rows share one grid; source truncates", () => {
  const css = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/style.css",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(css, /\.rs-provider-columns \{[^}]*grid-template-columns: var\(--rs-provider-grid\)/);
  assert.match(css, /\.rs-provider-card \{[^}]*grid-template-columns: var\(--rs-provider-grid\)/);
  assert.match(css, /\.rs-provider-source \{[^}]*text-overflow: ellipsis/);
  // Four action buttons fit on one row: widened actions column,
  // nowrap container, compact buttons whose selector beats the
  // LuCI button rule on specificity (device wrap regression).
  assert.match(css, /--rs-provider-grid:[^;]*19\.5rem;/);
  assert.match(css, /--rs-provider-grid:[^;]*16\.5rem;/);
  assert.match(css, /\.rs-provider-actions \{[^}]*flex-wrap: nowrap/);
  assert.match(css, /\.rules-studio \.rs-provider-actions button\.cbi-button \{[^}]*padding: 0\.25rem 0\.6rem;[^}]*white-space: nowrap/);
  assert.doesNotMatch(css, /\.rs-provider-actions \{[^}]*flex-wrap: wrap/);
  // Refresh spinner + provider-entry rows + release notes styles.
  assert.match(css, /\.rs-spinner \{[^}]*animation: rs-spin/);
  assert.match(css, /\.rs-provider-refresh \{[^}]*inline-flex/);
  assert.match(css, /\.rs-provider-entry-row \{[^}]*minmax\(7rem, 12rem\)/);
  assert.match(css, /\.rs-provider-entry-provider \{[^}]*text-overflow: ellipsis/);
  assert.match(css, /\.rs-release-notes-section \{/);
  assert.match(css, /\.rs-release-notes \{[^}]*overflow: auto/);
  assert.match(css, /\.rs-release-notes-truncated \{/);
});

test("health is a subtitle inside the Source cell, not its own row", () => {
  const html = renderProvider(provider(), { text: "Updated 2h ago · 5 entries", stale: false });
  assert.match(html, /rs-provider-source-cell"><code class="rs-provider-source"[^<]*<\/code><span class="rs-provider-health">Updated 2h ago · 5 entries<\/span>/);
  assert.doesNotMatch(html, /has-health/);
  const stale = renderProvider(provider(), { text: "Not downloaded yet · Stale", stale: true });
  assert.match(stale, /rs-provider-health is-stale/);
  assert.doesNotMatch(renderProvider(provider()), /rs-provider-health/);
});

test("source renders as plain text without a boxed field", () => {
  const css = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/style.css",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(css, /\.rules-studio \.rs-provider-source \{[^}]*border: 0;[^}]*background: transparent/);
  assert.doesNotMatch(css, /has-health/);
  assert.match(css, /\.rs-provider-card \{[^}]*align-items: center/);
});

// --- per-provider Refresh button ---

test("provider row carries an enabled Refresh button in the Actions cell", () => {
  const html = renderProvider(provider());
  assert.match(
    html,
    /<span class="rs-row-actions rs-provider-actions"><button class="cbi-button rs-provider-refresh" type="button" data-action="refresh-provider" data-name="Example" aria-label="Refresh Example">Refresh<\/button><\/span>/);
  assert.doesNotMatch(html, /disabled/);
  assert.doesNotMatch(html, /rs-spinner/);
  // Actions cell stays last, after Interval, keeping column order.
  assert.ok(html.indexOf("rs-provider-interval") <
    html.indexOf("rs-provider-actions"));
});

test("refreshingProviders set disables only the refreshing row, with spinner", async () => {
  const { isProviderRefreshing, renderProviderRefreshButton } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
  );
  const refreshing = new Set(["Example"]);
  for (const options of [
    refreshing,
    ["Example"],
    { refreshingProviders: refreshing },
    { refreshingProviders: ["Example"] },
    { refreshing: true }
  ]) {
    const html = renderProvider(provider(), null, options);
    assert.match(html, /data-action="refresh-provider" data-name="Example" disabled aria-busy="true" data-refreshing="true"/);
    assert.match(html, /rs-provider-refresh is-refreshing/);
    assert.match(html, /<span class="rs-spinner" aria-hidden="true"><\/span>Refreshing…/);
  }
  const other = renderProvider(
    provider({ name: "Other" }), null, { refreshingProviders: refreshing });
  assert.doesNotMatch(other, /disabled/);
  assert.match(other, />Refresh<\/button>/);

  assert.equal(isProviderRefreshing(provider(), refreshing), true);
  assert.equal(isProviderRefreshing("Example", refreshing), true);
  assert.equal(isProviderRefreshing(provider(), ["provider-1"]), true);
  assert.equal(isProviderRefreshing(provider(), { Example: true }), true);
  assert.equal(isProviderRefreshing(provider(), new Map([["Example", 1]])), true);
  assert.equal(isProviderRefreshing(provider(), new Set()), false);
  assert.equal(isProviderRefreshing(provider(), null), false);
  assert.match(
    renderProviderRefreshButton(provider(), { refreshingProviders: refreshing }),
    /disabled/);
});

test("refresh button escapes the provider name in data-name and aria-label", () => {
  const html = renderProvider(provider({ name: '"><script>alert(1)</script>' }));
  assert.doesNotMatch(html, /<script>/);
  assert.match(html, /data-name="&quot;&gt;&lt;script&gt;alert\(1\)&lt;\/script&gt;"/);
});

// Minimal nested DOM stub: enough for renderProvidersWorkspace,
// including innerHTML parsing with a tag stack so the Actions cell
// and its buttons are reachable from the rendered root.
class FakeElement {
  constructor(tag) {
    this.tagName = tag.toUpperCase();
    this.children = [];
    this.attributes = {};
    this.dataset = {};
    this.listeners = {};
    this.className = "";
    this.disabled = false;
    this._text = "";
  }
  get classList() {
    const element = this;
    const names = () => element.className.split(/\s+/).filter(Boolean);
    return {
      contains: (name) => names().includes(name),
      toggle: (name, force) => {
        const next = names().filter((item) => item !== name);
        if (force ?? !names().includes(name)) next.push(name);
        element.className = next.join(" ");
      }
    };
  }
  get firstElementChild() {
    return this.children.find((child) => child instanceof FakeElement) ?? null;
  }
  set textContent(value) { this._text = String(value); this.children = []; }
  get textContent() {
    return this._text + this.children.map((child) => child.textContent).join("");
  }
  set innerHTML(html) {
    this.children = [];
    this._text = "";
    const stack = [this];
    const voidTags = new Set(["INPUT", "BR", "HR", "IMG"]);
    const token = /<(\/?)([a-zA-Z][\w-]*)((?:\s+[\w-]+(?:="[^"]*")?)*)\s*(\/?)>|([^<]+)/g;
    for (const match of String(html).matchAll(token)) {
      if (match[5] !== undefined) {
        if (match[5].trim()) stack.at(-1).appendChild({ textContent: match[5] });
        continue;
      }
      const tag = match[2].toUpperCase();
      if (match[1] === "/") {
        while (stack.length > 1 && stack.at(-1).tagName !== tag) stack.pop();
        if (stack.length > 1) stack.pop();
        continue;
      }
      const element = new FakeElement(tag);
      for (const attr of match[3].matchAll(/([\w-]+)(?:="([^"]*)")?/g)) {
        element.attributes[attr[1]] = attr[2] ?? "";
        if (attr[1] === "class") element.className = attr[2] ?? "";
        if (attr[1] === "disabled") element.disabled = true;
      }
      stack.at(-1).appendChild(element);
      if (!voidTags.has(tag) && match[4] !== "/") stack.push(element);
    }
  }
  get innerHTML() { return ""; }
  setAttribute(name, value) { this.attributes[name] = String(value); }
  getAttribute(name) { return this.attributes[name] ?? null; }
  removeAttribute(name) { delete this.attributes[name]; }
  appendChild(child) { this.children.push(child); return child; }
  append(...nodes) { nodes.forEach((node) => this.appendChild(node)); }
  matches(selector) {
    if (selector.startsWith(".")) {
      return this.className.split(/\s+/).includes(selector.slice(1));
    }
    const attr = selector.match(/^\[([\w-]+)(?:="([^"]*)")?\]$/);
    if (attr) {
      return attr[2] === undefined
        ? attr[1] in this.attributes
        : this.attributes[attr[1]] === attr[2];
    }
    return this.tagName === selector.toUpperCase();
  }
  querySelectorAll(selector) {
    const found = [];
    for (const child of this.children) {
      if (!(child instanceof FakeElement)) continue;
      if (child.matches(selector)) found.push(child);
      found.push(...child.querySelectorAll(selector));
    }
    return found;
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
  addEventListener(type, listener) {
    (this.listeners[type] ||= []).push(listener);
  }
  dispatch(type) {
    return Promise.all(
      (this.listeners[type] || []).map((listener) => listener({ type })));
  }
}

test("workspace refresh button calls refreshProvider and spins until it settles", async () => {
  const { renderProvidersWorkspace } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
  );
  const previousDocument = globalThis.document;
  globalThis.document = { createElement: (tag) => new FakeElement(tag) };
  try {
    const calls = [];
    let settle;
    const handlers = {
      addList() {}, addProvider() {}, edit() {}, remove() {}, test() {},
      refreshProvider: (providerArg, name) => {
        calls.push([providerArg.name, name]);
        return new Promise((resolve) => { settle = resolve; });
      }
    };
    const state = {
      draft: { providers: [provider(), provider({ id: "provider-2", name: "Other" })] },
      providerHealth: [],
      refreshingProviders: new Set(["Other"])
    };
    const root = renderProvidersWorkspace(state, handlers);
    const buttons = root.querySelectorAll('[data-action="refresh-provider"]');
    assert.equal(buttons.length, 2);
    assert.equal(buttons[0].getAttribute("data-name"), "Example");
    assert.equal(buttons[0].disabled, false);
    assert.equal(buttons[1].disabled, true, "refreshingProviders disables Other");
    assert.match(buttons[1].textContent, /Refreshing…/);

    // Refresh shares the Actions cell with Test/Edit/Delete, first.
    const actions = root.querySelector(".rs-provider-actions");
    assert.deepEqual(
      actions.children
        .filter((child) => child instanceof FakeElement)
        .map((child) => child.textContent.trim()),
      ["Refresh", "Test", "Edit", "Delete"]);

    const clicked = buttons[0].dispatch("click");
    assert.deepEqual(calls, [["Example", "Example"]]);
    assert.equal(buttons[0].disabled, true, "local spinner while in flight");
    assert.match(buttons[0].textContent, /Refreshing…/);
    assert.equal(buttons[0].getAttribute("aria-busy"), "true");
    settle();
    await clicked;
    assert.equal(buttons[0].disabled, false);
    assert.equal(buttons[0].textContent, "Refresh");
    assert.equal(buttons[0].getAttribute("aria-busy"), null);

    // No refreshProvider handler: button stays for data-action
    // delegation and clicking it here is a no-op, not a crash.
    const delegated = renderProvidersWorkspace(
      { draft: { providers: [provider()] }, providerHealth: [] },
      { addList() {}, addProvider() {}, edit() {}, remove() {}, test() {} },
      { refreshingProviders: new Set(["Example"]) });
    const delegatedButton =
      delegated.querySelector('[data-action="refresh-provider"]');
    assert.equal(delegatedButton.disabled, true, "options set also works");
    await delegatedButton.dispatch("click");
  } finally {
    globalThis.document = previousDocument;
  }
});

test("M-F5: refresh gate enables only applied-unchanged providers", async () => {
  const {
    liveProviderSignatures, providerRefreshState, providerSignature
  } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
  );
  const live = provider();
  const baseline = liveProviderSignatures([live]);
  // Applied and unchanged (id is draft-local, ignored).
  assert.deepEqual(
    providerRefreshState(provider({ id: "other-id" }), baseline),
    { enabled: true, reason: "live", hint: "" }
  );
  // Dialog round-trip noise does not gate: format default,
  // empty payload/extra, numeric interval. (The dialog trims
  // url/proxy on save, so a padded value only arrives via
  // import/live YAML and is a different definition -- it
  // gates; see the signature-collision test below.)
  assert.equal(providerRefreshState(provider({
    format: "yaml", payload: [], interval: "86400"
  }), baseline).enabled, true);
  // Draft-new provider: not in live.
  const added = providerRefreshState(
    provider({ id: "provider-2", name: "NewList" }), baseline
  );
  assert.equal(added.enabled, false);
  assert.equal(added.reason, "new");
  assert.match(added.hint, /Apply changes first/);
  // Changed vs live (URL, interval, rename all gate).
  for (const changed of [
    provider({ url: "https://example.com/other.yaml" }),
    provider({ interval: 3600 }),
    provider({ name: "Renamed" }),
    provider({ type: "file", path: "./rule_provider/example.yaml" })
  ]) {
    const state = providerRefreshState(changed, baseline);
    assert.equal(state.enabled, false, JSON.stringify(changed));
    assert.ok(["changed", "new"].includes(state.reason));
    assert.match(state.hint, /Apply changes first/);
  }
  // Unknown baseline (saved draft loaded): everything gated.
  const unknown = providerRefreshState(live, null);
  assert.equal(unknown.enabled, false);
  assert.equal(unknown.reason, "unknown");
  assert.match(unknown.hint, /Apply changes first/);
  // Signature is field-order independent.
  assert.equal(
    providerSignature({ name: "Example", type: "http", interval: 5 }),
    providerSignature({ interval: 5, type: "http", name: "Example" })
  );
});

test("M-F5: gated refresh button is disabled with a visible hint", async () => {
  const { liveProviderSignatures, renderProviderRefreshButton } =
    await import(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
    );
  const { providerRefreshState } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
  );
  const baseline = liveProviderSignatures([provider()]);
  const gate = providerRefreshState(
    provider({ name: "NewList" }), baseline
  );
  const html = renderProviderRefreshButton(
    provider({ name: "NewList" }), { refreshGate: gate }
  );
  assert.match(html, /data-action="refresh-provider"[^>]* disabled/);
  assert.match(html, /data-refresh-gated="true"/);
  assert.match(html, /title="Apply changes first:/);
  assert.match(html, /rs-provider-refresh-hint">Apply first</);
  // Enabled provider: no hint, not disabled.
  const liveHtml = renderProviderRefreshButton(provider(), {
    refreshGate: providerRefreshState(provider(), baseline)
  });
  assert.doesNotMatch(liveHtml, /disabled/);
  assert.doesNotMatch(liveHtml, /rs-provider-refresh-hint/);
});

test("M-F5: workspace gates per provider; app captures live baseline", async () => {
  const { liveProviderSignatures, renderProvidersWorkspace } =
    await import(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
    );
  const previousDocument = globalThis.document;
  globalThis.document = { createElement: (tag) => new FakeElement(tag) };
  try {
    const handlers = {
      addList() {}, addProvider() {}, edit() {}, remove() {}, test() {}
    };
    const state = {
      draft: {
        providers: [
          provider(),
          provider({ id: "provider-2", name: "NewList" }),
          provider({ id: "provider-3", name: "Other", interval: 60 })
        ]
      },
      providerHealth: []
    };
    const baseline = liveProviderSignatures([
      provider(), provider({ id: "provider-3", name: "Other" })
    ]);
    const root = renderProvidersWorkspace(state, handlers, {
      refreshingProviders: new Set(),
      liveProviderSignatures: baseline
    });
    const buttons = root.querySelectorAll('[data-action="refresh-provider"]');
    assert.deepEqual(buttons.map((button) => button.disabled),
      [false, true, true]);
    assert.match(root.querySelector(".rs-provider-refresh-hint").textContent,
      /Apply first/);
    // Unknown baseline gates every row.
    const unknownRoot = renderProvidersWorkspace(state, handlers, {
      refreshingProviders: new Set(),
      liveProviderSignatures: null
    });
    assert.deepEqual(
      unknownRoot.querySelectorAll('[data-action="refresh-provider"]')
        .map((button) => button.disabled),
      [true, true, true]
    );
  } finally {
    globalThis.document = previousDocument;
  }
  const app = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
      import.meta.url
    ),
    "utf8"
  );
  // Baseline captured only when the load is the live config, and
  // BEFORE dispatching draft-loaded (dispatch renders
  // synchronously; capturing after left the first frame gated
  // against the stale/null baseline until a later render).
  assert.match(app, /liveProviderBaseline = loadedRevision === null/);
  assert.match(app, /liveProviderSignatures\(data\.draft\?\.providers\)/);
  const loadBody = app.slice(app.indexOf("async function load()"));
  assert.ok(
    loadBody.indexOf("liveProviderBaseline =") <
      loadBody.indexOf('type: "draft-loaded"'),
    "baseline captured before the draft-loaded render"
  );
  // Delegated clicks are gated too, not just the button.
  assert.match(app, /providerRefreshState\(\s*draftProvider, liveProviderBaseline\s*\)/);
});

test("refresh gate: whitespace-padded name does not match live", async () => {
  const { liveProviderSignatures, providerRefreshState, providerSignature } =
    await import(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
    );
  const baseline = liveProviderSignatures([provider()]);
  // The refresh request sends the draft name verbatim, so a
  // leading-space name is a different provider and must gate --
  // trim normalization used to enable it against the live entry.
  for (const name of [" Example", "Example ", " Example "]) {
    const gate = providerRefreshState(provider({ name }), baseline);
    assert.equal(gate.enabled, false, JSON.stringify(name));
  }
  assert.notEqual(
    providerSignature(provider({ name: " Example" })),
    providerSignature(provider())
  );
  // A live provider whose name genuinely carries the space, with
  // an identical draft copy, still refreshes (exact match).
  const spacedBaseline = liveProviderSignatures([
    provider({ name: " Example" })
  ]);
  assert.equal(
    providerRefreshState(provider({ name: " Example" }), spacedBaseline)
      .enabled,
    true
  );
});

test("refresh gate: sparse live fields match dialog empties after save", async () => {
  const { liveProviderSignatures, providerRefreshState } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
  );
  // Live provider parsed sparse: no interval/proxy keys at all.
  const sparse = provider();
  delete sparse.interval;
  delete sparse.proxy;
  const baseline = liveProviderSignatures([sparse]);
  // Saving it untouched through the dialog writes the explicit
  // empties interval 0 / proxy "" -- same definition, must stay
  // enabled instead of false-disabling.
  assert.equal(
    providerRefreshState(
      provider({ interval: 0, proxy: "" }), baseline
    ).enabled,
    true
  );
  assert.equal(
    providerRefreshState(
      provider({ interval: "0", proxy: "  " }), baseline
    ).enabled,
    true
  );
  // Real values still gate against the sparse live definition.
  assert.equal(
    providerRefreshState(provider({ interval: 3600, proxy: "" }), baseline)
      .enabled,
    false
  );
  assert.equal(
    providerRefreshState(
      provider({ interval: 0, proxy: "DIRECT" }), baseline
    ).enabled,
    false
  );
  // And the reverse: explicit live interval/proxy vs a draft that
  // dropped them is a change, not a match.
  const explicitBaseline = liveProviderSignatures([provider()]);
  const dropped = provider();
  delete dropped.interval;
  delete dropped.proxy;
  assert.equal(
    providerRefreshState(dropped, explicitBaseline).enabled, false
  );
});

test("refresh gate: signature has no trim/NaN/non-finite collisions", async () => {
  const { liveProviderSignatures, providerRefreshState, providerSignature } =
    await import(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js"
    );
  const sig = (overrides) => providerSignature(provider(overrides));
  const baseline = liveProviderSignatures([provider()]);
  const gates = (overrides, base = baseline) =>
    providerRefreshState(provider(overrides), base).enabled === false;

  // interval junk strings: both used to coerce to NaN -> JSON
  // null and collide with each other (and with a null interval).
  assert.notEqual(sig({ interval: "junkA" }), sig({ interval: "junkB" }));
  assert.notEqual(sig({ interval: "junkA" }), sig({ interval: null }));
  const junkBaseline = liveProviderSignatures([
    provider({ interval: "junkA" })
  ]);
  assert.equal(gates({ interval: "junkB" }, junkBaseline), true);
  assert.equal(gates({ interval: "junkA" }, junkBaseline), false);
  // Other non-numeric intervals keep their type: no coercion
  // collisions with numbers or with the sparse empties.
  assert.notEqual(sig({ interval: true }), sig({ interval: 1 }));
  assert.notEqual(sig({ interval: [] }), sig({ interval: 0 }));
  assert.notEqual(sig({ interval: [86400] }), sig({ interval: 86400 }));
  assert.notEqual(sig({ interval: " 86400" }), sig({ interval: 86400 }));
  assert.notEqual(sig({ interval: "0x15180" }), sig({ interval: 86400 }));
  // Valid numerics still normalize (dialog/YAML round-trip).
  assert.equal(sig({ interval: "86400" }), sig({ interval: 86400 }));
  assert.equal(sig({ interval: "86400.0" }), sig({ interval: 86400 }));

  // proxy/url/path are raw: padding is a different definition.
  for (const overrides of [
    { proxy: " DIRECT " },
    { proxy: "DIRECT " },
    { url: " https://example.com/rules.yaml " },
    { path: " ./rule_provider/example.yaml " }
  ]) {
    assert.equal(gates(overrides), true, JSON.stringify(overrides));
  }
  assert.notEqual(sig({ proxy: " Group " }), sig({ proxy: "Group" }));
  // An identical padded live/draft pair still refreshes.
  const paddedBaseline = liveProviderSignatures([
    provider({ proxy: " Group " })
  ]);
  assert.equal(gates({ proxy: " Group " }, paddedBaseline), false);
  assert.equal(gates({ proxy: "Group" }, paddedBaseline), true);

  // Non-finite numbers encode distinctly, in extra and at the
  // top level, and distinct from null and from their string
  // spellings.
  const extraSigs = [
    sig({ extra: { a: NaN } }),
    sig({ extra: { a: Infinity } }),
    sig({ extra: { a: -Infinity } }),
    sig({ extra: { a: null } }),
    sig({ extra: { a: "NaN" } }),
    sig({ extra: { a: [NaN] } }),
    sig({ extra: { a: [null] } }),
    sig({ extra: { a: -0 } }),
    sig({ extra: { a: 0 } })
  ];
  assert.equal(new Set(extraSigs).size, extraSigs.length);
  assert.notEqual(sig({ interval: NaN }), sig({ interval: Infinity }));
  assert.notEqual(sig({ interval: Infinity }), sig({ interval: "Infinity" }));
  assert.notEqual(sig({ interval: "1e999" }), sig({ interval: Infinity }));
  assert.notEqual(sig({ interval: "1e999" }), sig({ interval: "2e999" }));
  const nanBaseline = liveProviderSignatures([
    provider({ extra: { a: NaN } })
  ]);
  assert.equal(gates({ extra: { a: Infinity } }, nanBaseline), true);
  assert.equal(gates({ extra: { a: NaN } }, nanBaseline), false);

  // Sparse normalization is preserved: interval
  // missing/null/""/0/"0" and empty url/path/proxy all drop.
  const sparse = provider();
  delete sparse.interval;
  delete sparse.proxy;
  delete sparse.url;
  const sparseBaseline = liveProviderSignatures([sparse]);
  for (const interval of [undefined, null, "", 0, "0", "0.0", -0]) {
    assert.equal(
      providerRefreshState(
        { ...sparse, interval, proxy: "", url: "" }, sparseBaseline
      ).enabled,
      true,
      `interval ${JSON.stringify(interval)}`
    );
  }
  // Whitespace-only proxy/url/path still count as empty (the
  // prior sparse case), even though padded values do not trim.
  assert.equal(
    providerRefreshState(
      { ...sparse, interval: 0, proxy: "  ", url: " ", path: "  " },
      sparseBaseline
    ).enabled,
    true
  );
  // A real interval still gates against the sparse baseline.
  assert.equal(
    providerRefreshState(
      { ...sparse, interval: "junkA" }, sparseBaseline
    ).enabled,
    false
  );
});
