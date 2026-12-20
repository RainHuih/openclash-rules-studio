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
  assert.match(app, /hidden token/);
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
