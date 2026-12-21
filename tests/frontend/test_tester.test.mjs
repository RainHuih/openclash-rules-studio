import test from "node:test";
import assert from "node:assert/strict";
import {
  normalizeTestResult,
  testResultSummary
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js";

test("normalizeTestResult shapes a matched result", () => {
  const result = normalizeTestResult({
    input: { host: "www.example.com", kind: "domain", port: 443 },
    source: "draft",
    matched: {
      index: 2, type: "DOMAIN-SUFFIX", payload: "example.com",
      target: "Proxy", text: "DOMAIN-SUFFIX,example.com,Proxy"
    },
    preceding_unknowns: [
      { index: 1, text: "GEOIP,CN,DIRECT", reason: "needs GeoIP database" }
    ],
    preceding_unknown_count: 1,
    evaluated: 2,
    disabled_skipped: 1,
    total_rules: 10
  });
  assert.equal(result.matched.target, "Proxy");
  assert.equal(result.unknowns[0].reason, "needs GeoIP database");
  assert.match(testResultSummary(result), /Rule #2 matches first in saved draft → Proxy/);
});

test("normalizeTestResult handles no match and garbage", () => {
  const result = normalizeTestResult({
    input: { host: "8.8.8.8", kind: "ipv4", port: null },
    source: "live",
    matched: null,
    preceding_unknowns: [],
    evaluated: 3,
    total_rules: 3
  });
  assert.equal(result.matched, null);
  assert.match(testResultSummary(result), /No definite match in live rules/);
  assert.equal(normalizeTestResult(null), null);
  assert.equal(testResultSummary(null), "");
});

test("normalizeTestResult carries RULE-SET provider entry", () => {
  const result = normalizeTestResult({
    input: { host: "www.ads.example.com", kind: "domain", port: null },
    source: "draft",
    matched: {
      index: 3, type: "RULE-SET", payload: "ads", target: "REJECT",
      text: "RULE-SET,ads,REJECT", provider: "ads",
      provider_entry: "+.ads.example.com"
    },
    preceding_unknowns: [],
    evaluated: 3,
    total_rules: 5
  });
  assert.equal(result.matched.provider, "ads");
  assert.equal(result.matched.providerEntry, "+.ads.example.com");
});

import { fuzzyScore, fuzzySearchRules } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js";

const fuzzyRules = [
  { type: "DOMAIN-SUFFIX", payload: "push.apple.com", target: "DIRECT", enabled: true },
  { type: "DOMAIN-SUFFIX", payload: "examplecorp.com", target: "DIRECT", enabled: true },
  { type: "DOMAIN", payload: "apple.com", target: "Proxy", enabled: true },
  { type: "DOMAIN-KEYWORD", payload: "google", target: "Proxy", enabled: false },
  { type: "RULE-SET", payload: "Pineapple-All", target: "Proxy", enabled: true },
  { type: "IP-CIDR", payload: "10.0.0.0/8", target: "DIRECT", enabled: true }
];

test("fuzzy search matches partial domain text", () => {
  assert.equal(fuzzySearchRules(fuzzyRules, "examplecorp")[0].index, 2);
  assert.equal(fuzzySearchRules(fuzzyRules, "examplecorp.c")[0].index, 2);
  assert.equal(fuzzySearchRules(fuzzyRules, "EXAMPLECORP.COM")[0].score, 1000);
});

test("fuzzy search ranks prefix above substring and lists all matches", () => {
  const results = fuzzySearchRules(fuzzyRules, "apple");
  assert.deepEqual(results.map((r) => r.index), [3, 5, 1]);
  assert.ok(results[0].score > results[1].score);
});

test("fuzzy search ignores separators and matches subsequence", () => {
  assert.equal(fuzzySearchRules(fuzzyRules, "pushapple")[0].index, 1);
  assert.equal(fuzzySearchRules(fuzzyRules, "excorp")[0].index, 2);
  assert.equal(fuzzySearchRules(fuzzyRules, "pine-apple")[0].index, 5);
});

test("fuzzy search handles typo, empty and no match", () => {
  assert.equal(fuzzySearchRules(fuzzyRules, "gogle")[0].index, 4);
  assert.deepEqual(fuzzySearchRules(fuzzyRules, ""), []);
  assert.deepEqual(fuzzySearchRules(fuzzyRules, "zzzzzz"), []);
  assert.equal(fuzzyScore("", "apple.com"), null);
});

// --- provider-entry search results ---

import {
  mergeProviderSearchResults,
  normalizeProviderSearchResults,
  providerEntryTestValue
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js";

test("normalizeProviderSearchResults accepts backend shape variants", () => {
  assert.deepEqual(
    normalizeProviderSearchResults([
      { provider: "ads", entry: "+.ads.example.com", score: 10 },
      { provider_name: "cdn", matched_entry: "cdn.example.com" },
      { provider: "grouped", entries: ["a.example.com", { entry: "b.example.com", score: 3 }] },
      { provider: "empty", entry: "  " },
      "loose.example.com"
    ]),
    [
      { provider: "ads", entry: "+.ads.example.com", score: 10 },
      { provider: "cdn", entry: "cdn.example.com", score: null },
      { provider: "grouped", entry: "a.example.com", score: null },
      { provider: "grouped", entry: "b.example.com", score: 3 },
      { provider: "", entry: "loose.example.com", score: null }
    ]);
  assert.deepEqual(
    normalizeProviderSearchResults({ ads: ["+.ads.example.com"] }),
    [{ provider: "ads", entry: "+.ads.example.com", score: null }]);
  assert.deepEqual(
    normalizeProviderSearchResults({ results: [{ name: "ads", payload: "x.example.com" }] }),
    [{ provider: "ads", entry: "x.example.com", score: null }]);
  assert.deepEqual(normalizeProviderSearchResults(null), []);
  assert.deepEqual(normalizeProviderSearchResults(undefined), []);
});

test("providerEntryTestValue extracts the domain/IP to hit-test", () => {
  assert.equal(providerEntryTestValue("+.ads.example.com"), "ads.example.com");
  assert.equal(providerEntryTestValue("*.ads.example.com"), "ads.example.com");
  assert.equal(providerEntryTestValue(".ads.example.com"), "ads.example.com");
  assert.equal(providerEntryTestValue("ads.example.com"), "ads.example.com");
  assert.equal(
    providerEntryTestValue("DOMAIN-SUFFIX,ads.example.com"), "ads.example.com");
  assert.equal(
    providerEntryTestValue("IP-CIDR,10.0.0.0/8,no-resolve"), "10.0.0.0/8");
  assert.equal(providerEntryTestValue(""), "");
  assert.equal(providerEntryTestValue(null), "");
});

test("mergeProviderSearchResults ranks, tags, dedupes and caps", () => {
  const ruleResults = [
    { index: 3, rule: fuzzyRules[2], text: "DOMAIN,apple.com,Proxy", score: 800 },
    { index: 1, rule: fuzzyRules[0], text: "DOMAIN-SUFFIX,push.apple.com,DIRECT", score: 500 }
  ];
  const merged = mergeProviderSearchResults(ruleResults, [
    { provider: "ads", entry: "+.apple.example.com", score: 900 },
    { provider: "ads", entry: "+.apple.example.com", score: 100 },
    { provider: "cdn", entry: "apple-cdn.example.com" }
  ]);
  assert.deepEqual(
    merged.map((item) => [item.kind, item.kind === "rule" ? item.index : item.entry, item.score]),
    [
      ["provider", "+.apple.example.com", 900],
      ["rule", 3, 800],
      ["rule", 1, 500],
      ["provider", "apple-cdn.example.com", 0]
    ]);
  assert.equal(merged[0].provider, "ads");
  assert.equal(merged[0].testValue, "apple.example.com");
  assert.equal(merged[1].rule, fuzzyRules[2]);

  // Ties: rules before provider entries; unscored providers keep
  // source order; query scores unscored entries.
  const tied = mergeProviderSearchResults(
    [{ index: 1, rule: fuzzyRules[0], text: "x", score: 0 }],
    [{ provider: "a", entry: "one.example.com" },
     { provider: "b", entry: "two.example.com" }]);
  assert.deepEqual(tied.map((item) => item.kind), ["rule", "provider", "provider"]);
  assert.deepEqual(
    tied.slice(1).map((item) => item.provider), ["a", "b"]);
  const scored = mergeProviderSearchResults([], [
    { provider: "a", entry: "+.banana.example.com" },
    { provider: "b", entry: "+.apple.example.com" }
  ], { query: "apple" });
  assert.equal(scored[0].provider, "b");
  assert.ok(scored[0].score > scored[1].score);

  assert.equal(
    mergeProviderSearchResults(ruleResults, [
      { provider: "a", entry: "one.example.com" },
      { provider: "b", entry: "two.example.com" }
    ], { providerLimit: 1 }).filter((item) => item.kind === "provider").length,
    1);
  assert.equal(mergeProviderSearchResults(ruleResults, [], { limit: 1 }).length, 1);
  assert.deepEqual(mergeProviderSearchResults(null, null), []);
  assert.deepEqual(mergeProviderSearchResults(null, null, null), []);
});

// Minimal nested DOM stub for renderTesterWorkspace.
class FakeElement {
  constructor(tag) {
    this.tagName = tag.toUpperCase();
    this.children = [];
    this.attributes = {};
    this.dataset = {};
    this.listeners = {};
    this.className = "";
    this.disabled = false;
    this.value = "";
    this.focused = false;
    this._text = "";
    this.classList = {
      add: (...names) => {
        const set = new Set(this.className.split(/\s+/).filter(Boolean));
        names.forEach((name) => set.add(name));
        this.className = [...set].join(" ");
      },
      toggle: (name, force) => {
        const set = new Set(this.className.split(/\s+/).filter(Boolean));
        if (force === undefined ? !set.has(name) : force) set.add(name);
        else set.delete(name);
        this.className = [...set].join(" ");
      },
      contains: (name) => this.className.split(/\s+/).includes(name)
    };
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
      }
      stack.at(-1).appendChild(element);
      if (!voidTags.has(tag) && match[4] !== "/") stack.push(element);
    }
  }
  get innerHTML() { return ""; }
  setAttribute(name, value) { this.attributes[name] = String(value); }
  getAttribute(name) { return this.attributes[name] ?? null; }
  appendChild(child) { this.children.push(child); return child; }
  append(...nodes) { nodes.forEach((node) => this.appendChild(node)); }
  replaceChildren(...nodes) { this.children = [...nodes]; this._text = ""; }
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
  dispatch(type, event = {}) {
    (this.listeners[type] || []).forEach((listener) =>
      listener({ type, preventDefault() {}, ...event }));
  }
  focus() { this.focused = true; }
}

test("tester shows provider entries in a distinct section; click tests like a rule", async () => {
  const { renderTesterWorkspace } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js"
  );
  const previousDocument = globalThis.document;
  globalThis.document = { createElement: (tag) => new FakeElement(tag) };
  try {
    const calls = [];
    const handlers = {
      queryChanged: (query) => calls.push(["queryChanged", query]),
      test: (query) => calls.push(["test", query]),
      providerEntrySelected: (entry) => calls.push(["selected", entry]),
      searchProviderEntries: (query) => calls.push(["search", query])
    };
    const view = {
      query: "apple",
      rules: fuzzyRules,
      testing: false,
      result: null,
      error: null,
      providerResults: [
        { provider: "ads", entry: "+.apple.example.com" },
        { provider: "cdn", entry: "DOMAIN-SUFFIX,apple-cdn.example.com" }
      ]
    };
    const root = renderTesterWorkspace(view, handlers);

    const ruleRows = root.querySelectorAll('[data-action="select-rule"]');
    assert.equal(ruleRows.length, 3);
    assert.equal(ruleRows[0].getAttribute("data-index"), "3");
    assert.equal(ruleRows[0].getAttribute("data-payload"), "apple.com");

    const section = root.querySelector("[data-provider-entry-results]");
    assert.ok(section, "distinct provider-entry section");
    assert.match(section.textContent, /Provider entries \(2\)/);
    const providerRows =
      section.querySelectorAll('[data-action="select-provider-entry"]');
    assert.equal(providerRows.length, 2);
    assert.equal(providerRows[0].getAttribute("data-provider"), "ads");
    assert.equal(providerRows[0].getAttribute("data-entry"), "+.apple.example.com");
    assert.equal(providerRows[0].getAttribute("data-test-value"), "apple.example.com");
    assert.match(providerRows[0].textContent, /ads/);
    assert.match(providerRows[0].textContent, /\+\.apple\.example\.com/);

    // Provider click: same queryChanged + test path as a rule click,
    // testing the entry's domain.
    providerRows[0].dispatch("click");
    assert.deepEqual(calls, [
      ["selected", { provider: "ads", entry: "+.apple.example.com", testValue: "apple.example.com" }],
      ["queryChanged", "apple.example.com"],
      ["test", "apple.example.com"]
    ]);
    assert.equal(
      root.querySelector("[data-test-input]").value, "apple.example.com");

    // Rule click for comparison: identical handler sequence.
    calls.length = 0;
    ruleRows[0].dispatch("click");
    assert.deepEqual(calls, [
      ["queryChanged", "apple.com"],
      ["test", "apple.com"]
    ]);

    // Keyboard: arrows walk rule section then provider section;
    // Enter on the provider entry tests it.
    const keyboardRoot = renderTesterWorkspace(view, handlers);
    const input = keyboardRoot.querySelector("[data-test-input]");
    calls.length = 0;
    for (let i = 0; i < 4; i += 1) input.dispatch("keydown", { key: "ArrowDown" });
    const active = keyboardRoot.querySelectorAll(".is-active");
    assert.equal(active.length, 1);
    assert.equal(active[0].getAttribute("data-action"), "select-provider-entry");
    input.dispatch("keydown", { key: "Enter" });
    assert.deepEqual(calls.at(-1), ["test", "apple.example.com"]);

    // Typing on hides stale provider results and notifies the
    // optional search hook.
    const staleRoot = renderTesterWorkspace(view, handlers);
    const staleInput = staleRoot.querySelector("[data-test-input]");
    calls.length = 0;
    staleInput.value = "banana";
    staleInput.dispatch("input");
    assert.equal(staleRoot.querySelector("[data-provider-entry-results]"), null);
    assert.deepEqual(calls, [
      ["queryChanged", "banana"],
      ["search", "banana"]
    ]);

    // Options-param form and no-provider-results backward compat.
    const optionsRoot = renderTesterWorkspace(
      { ...view, providerResults: undefined }, handlers,
      { providerResults: view.providerResults, providerResultsQuery: "apple" });
    assert.ok(optionsRoot.querySelector("[data-provider-entry-results]"));
    const plainRoot = renderTesterWorkspace(
      { query: "apple", rules: fuzzyRules, testing: false, result: null, error: null },
      { queryChanged() {}, test() {} });
    assert.equal(plainRoot.querySelector("[data-provider-entry-results]"), null);
    assert.equal(
      plainRoot.querySelectorAll('[data-action="select-rule"]').length, 3);
  } finally {
    globalThis.document = previousDocument;
  }
});

test("M-F3: hit-test gate drops stale results after newer input or test", async () => {
  const { createHitTestGate } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js"
  );
  const gate = createHitTestGate();
  // Typing a newer query invalidates the in-flight test; it is
  // still the latest begun test, so its arrival clears testing.
  const first = gate.begin("alpha.example");
  assert.equal(gate.isCurrent(first), true);
  assert.equal(gate.inputChanged("beta.example"), true);
  assert.equal(gate.isCurrent(first), false);
  assert.equal(gate.isLatest(first), true);
  // Re-typing the same query does not invalidate.
  const second = gate.begin("beta.example");
  assert.equal(gate.inputChanged("beta.example"), false);
  assert.equal(gate.isCurrent(second), true);
  // A newer test supersedes: the older arrival must not clear the
  // newer test's testing flag or overwrite its result.
  const third = gate.begin("gamma.example");
  assert.equal(gate.isCurrent(second), false);
  assert.equal(gate.isLatest(second), false);
  assert.equal(gate.isCurrent(third), true);
  assert.equal(gate.isLatest(third), true);
});

test("M-F3: app wires the gate into queryChanged and runTesterTest", async () => {
  const { readFileSync } = await import("node:fs");
  const app = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(app, /const testerGate = createHitTestGate\(\);/);
  assert.match(app, /testerGate\.inputChanged\(query\);/);
  assert.match(app, /const seq = testerGate\.begin\(query\);/);
  // Stale checks after save and after the request, plus query match.
  assert.equal(
    (app.match(/!testerGate\.isCurrent\(seq\) \|\| testerView\.query !== query/g) || []).length,
    3
  );
  // A newer test is no longer blocked by an in-flight one.
  assert.doesNotMatch(app, /if \(testerView\.testing \|\| editLocked\(\)\) return;/);
});

test("provider search freshness trims input and results query alike", async () => {
  const { isProviderSearchFresh, renderTesterWorkspace } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js"
  );
  // Backend searches the trimmed query and results are recorded
  // under it; padded input must still match its own results.
  assert.equal(isProviderSearchFresh(" example.com ", "example.com"), true);
  assert.equal(isProviderSearchFresh("example.com", " example.com "), true);
  assert.equal(isProviderSearchFresh(" example.com ", "other.com"), false);
  assert.equal(isProviderSearchFresh("   ", ""), false);
  assert.equal(isProviderSearchFresh("", "example.com"), false);
  // Rendered: padded query shows the provider-entry section.
  const previousDocument = globalThis.document;
  globalThis.document = { createElement: (tag) => new FakeElement(tag) };
  try {
    const root = renderTesterWorkspace(
      {
        query: " example.com ",
        rules: fuzzyRules,
        testing: false,
        result: null,
        error: null,
        providerResults: [{ provider: "ads", entry: "+.example.com" }],
        providerResultsQuery: "example.com"
      },
      { queryChanged() {}, test() {} }
    );
    assert.ok(
      root.querySelector("[data-provider-entry-results]"),
      "padded input shows its provider results"
    );
  } finally {
    globalThis.document = previousDocument;
  }
});

test("draft change marks hit-test result stale; banner renders", async () => {
  const {
    createHitTestGate, markTesterResultStale, renderTesterWorkspace
  } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js"
  );
  const result = normalizeTestResult({
    input: { host: "www.example.com", kind: "domain", port: null },
    source: "draft",
    matched: {
      index: 1, type: "DOMAIN-SUFFIX", payload: "example.com",
      target: "Proxy", text: "DOMAIN-SUFFIX,example.com,Proxy"
    },
    total_rules: 1
  });
  const view = { query: "www.example.com", result, error: null };
  const stale = markTesterResultStale(view);
  assert.equal(stale.resultStale, true);
  assert.equal(stale.result, result);
  // Idempotent, and no result/error means nothing to mark.
  assert.equal(markTesterResultStale(stale), stale);
  const empty = { query: "", result: null, error: null };
  assert.equal(markTesterResultStale(empty), empty);
  assert.equal(
    markTesterResultStale({ result: null, error: "boom" }).resultStale,
    true
  );
  // In-flight test invalidated by a draft change must not land,
  // but still owns (and clears) the testing flag.
  const gate = createHitTestGate();
  const seq = gate.begin("www.example.com");
  gate.invalidate();
  assert.equal(gate.isCurrent(seq), false);
  assert.equal(gate.isLatest(seq), true);

  const previousDocument = globalThis.document;
  globalThis.document = { createElement: (tag) => new FakeElement(tag) };
  try {
    const handlers = { queryChanged() {}, test() {} };
    const staleRoot = renderTesterWorkspace(
      { ...stale, rules: fuzzyRules, testing: false }, handlers
    );
    const banner = staleRoot.querySelector("[data-tester-result-stale]");
    assert.ok(banner, "stale banner shown");
    assert.match(banner.textContent, /Rules changed since this test/);
    assert.ok(
      staleRoot.querySelector("[data-test-result]")
        .classList.contains("is-stale")
    );
    // Fresh result: no banner.
    const freshRoot = renderTesterWorkspace(
      { ...view, rules: fuzzyRules, testing: false }, handlers
    );
    assert.equal(freshRoot.querySelector("[data-tester-result-stale]"), null);
  } finally {
    globalThis.document = previousDocument;
  }
  // App wiring: any draft change invalidates + marks stale; a new
  // test clears the flag.
  const { readFileSync } = await import("node:fs");
  const app = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(app, /testerGate\.invalidate\(\);\s*testerView = markTesterResultStale\(testerView\);/);
  assert.match(app, /result: null, error: null, resultStale: false/);
});

test("draft change clears provider search results; in-flight cannot land", async () => {
  const { clearProviderSearchResults, isProviderSearchFresh } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/tester.js"
  );
  const view = {
    query: "example.com", result: { matched: null }, error: null,
    providerResults: [{ provider: "ads", entry: "+.example.com" }],
    providerResultsQuery: "example.com",
    providerSearchError: "boom"
  };
  const cleared = clearProviderSearchResults(view);
  assert.deepEqual(cleared.providerResults, []);
  assert.equal(cleared.providerResultsQuery, "");
  assert.equal(cleared.providerSearchError, null);
  // The query and the exact hit-test result are untouched (the
  // latter is marked stale separately, not cleared).
  assert.equal(cleared.query, "example.com");
  assert.equal(cleared.result, view.result);
  // Nothing left to show as fresh under the current query.
  assert.equal(
    isProviderSearchFresh(cleared.query, cleared.providerResultsQuery),
    false
  );
  // Idempotent / already-empty returns the same view.
  assert.equal(clearProviderSearchResults(cleared), cleared);
  const empty = {
    providerResults: [], providerResultsQuery: "",
    providerSearchError: null
  };
  assert.equal(clearProviderSearchResults(empty), empty);
  // An error-only view (failed search, no results) also clears.
  const errorOnly = {
    providerResults: [], providerResultsQuery: "example.com",
    providerSearchError: "boom"
  };
  assert.equal(clearProviderSearchResults(errorOnly).providerSearchError, null);

  // App wiring: inside dispatch's draft-change block, alongside
  // the hit-test invalidation, the provider search sequence is
  // bumped (an in-flight response then fails its
  // seq !== providerSearchSeq check and never lands), the
  // pending debounce is cancelled, and shown results clear --
  // all before the render that follows.
  const { readFileSync } = await import("node:fs");
  const app = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
      import.meta.url
    ),
    "utf8"
  );
  const dispatch = app.slice(
    app.indexOf("function dispatch(action)"),
    app.indexOf("function scheduleAutosave")
  );
  assert.match(
    dispatch,
    /testerGate\.invalidate\(\);\s*testerView = markTesterResultStale\(testerView\);/
  );
  assert.match(
    dispatch,
    /providerSearchSeq \+= 1;\s*clearTimeout\(providerSearchTimer\);\s*providerSearchTimer = null;\s*testerView = clearProviderSearchResults\(testerView\);/
  );
  // The invalidation is inside the draft-changed branch, not
  // unconditional (typing alone must not clear results).
  const draftBranch = dispatch.indexOf("if (state.draft !== draftBefore)");
  assert.ok(draftBranch >= 0);
  assert.ok(dispatch.indexOf("providerSearchSeq += 1") > draftBranch);
  // And the landing guard the bump relies on is still there.
  assert.match(app, /seq !== providerSearchSeq \|\|/);
  assert.match(app, /if \(superseded\(\)\) return;/);
});

test("provider search saves the dirty draft before querying it", async () => {
  // Residual: the 250ms search debounce beats the 800ms autosave
  // debounce, so a search typed right after an edit used to query
  // the previous saved draft (the backend reads draft_store) and
  // land as current; the later draft-saved dispatch does not
  // clear results. Like the exact hit test, the search must save
  // first -- and save until clean, since an autosave already in
  // flight may predate the latest edits.
  const { readFileSync } = await import("node:fs");
  const app = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
      import.meta.url
    ),
    "utf8"
  );
  const search = app.slice(
    app.indexOf("function scheduleProviderSearch"),
    app.indexOf("function handleContentClick")
  );
  assert.ok(search.length > 0);
  // Debounce unchanged: typing stays responsive, the save happens
  // inside the debounced callback, not per keystroke.
  assert.match(search, /\}, 250\);/);
  const autosave = app.slice(
    app.indexOf("function scheduleAutosave"),
    app.indexOf("function resumeAutosaveIfDirty")
  );
  assert.match(autosave, /\}, 800\);/);
  // Sequence is claimed at schedule time, before the timer, so a
  // newer keystroke supersedes a search still awaiting its save.
  const claim = search.indexOf("const seq = ++providerSearchSeq;");
  const timer = search.indexOf("providerSearchTimer = setTimeout");
  assert.ok(claim >= 0 && timer > claim);
  assert.equal((search.match(/\+\+providerSearchSeq/g) || []).length, 1);
  // Save (until clean) strictly before the provider-search
  // request, both inside the same try so a save failure lands as
  // the local search error and never queries the stale draft.
  const tryAt = search.indexOf("try {");
  const save = search.indexOf("await saveDraft();");
  const saveLoop = search.indexOf(
    "while (state.dirty && !state.loading && !superseded())"
  );
  const request = search.indexOf('"provider-search", { query: trimmed }');
  const catchAt = search.indexOf("} catch (error) {");
  assert.ok(tryAt >= 0 && save > tryAt);
  assert.ok(saveLoop > save && request > saveLoop);
  assert.ok(catchAt > request);
  const catchBody = search.slice(catchAt);
  assert.match(catchBody, /providerResults: \[\]/);
  assert.match(catchBody, /providerSearchError: describeError\(error\)/);
  // Superseded checks guard every landing point: before issuing
  // the request (edit/typing during the save), after the response,
  // and in the error path. The query comparison is trimmed, like
  // the freshness gate, so trailing-space typing keeps its search.
  assert.match(
    search,
    /String\(testerView\.query \|\| ""\)\.trim\(\) !== trimmed/
  );
  assert.ok(
    (search.match(/if \((?:state\.loading \|\| )?superseded\(\)\) return;/g) || [])
      .length >= 3
  );
  const beforeRequest = search.lastIndexOf("superseded()) return;", request);
  assert.ok(beforeRequest > saveLoop && beforeRequest < request);
});
