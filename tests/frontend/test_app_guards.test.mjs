import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

// app.js touches the DOM at import time, so these guard the wiring by
// source, matching the existing provider-dialog source test.
const app = readFileSync(
  new URL(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/app.js",
    import.meta.url
  ),
  "utf8"
);

test("restoreFocus consumes focusRuleId and yields to the search box", () => {
  assert.match(app, /restoreFocus\(searchWasFocused\)/);
  const body = app.slice(app.indexOf("function restoreFocus"), app.indexOf("function refreshLibrary"));
  assert.match(body, /type: "focus-restored"/);
  assert.match(body, /if \(searchFocused\) return;/);
  // Consume happens before the search-focus early return.
  assert.ok(body.indexOf("focus-restored") < body.indexOf("if (searchFocused)"));
});

test("beforeunload warns while dirty or saving", () => {
  assert.match(app, /addEventListener\("beforeunload"/);
  assert.match(app, /hasUnsavedWork\(state, saving\)/);
  assert.match(app, /event\.preventDefault\(\)/);
});

test("trapFocus covers textarea, links, and details summaries", () => {
  assert.match(
    app,
    /querySelectorAll\("button, input, select, textarea, a\[href\], details > summary"\)/
  );
});

test("discard awaits an in-flight save before discarding", () => {
  const body = app.slice(app.indexOf("async function discardDraft"));
  const awaitSave = body.indexOf("await savePromise");
  const discard = body.indexOf('request("discard-draft"');
  assert.ok(awaitSave >= 0 && discard > awaitSave);
});

test("provider refresh delegation posts name, busy-guards, reloads health", () => {
  assert.match(app, /content\.addEventListener\("click", handleContentClick\)/);
  // Exactly one delegated listener, and providerHandlers passes no
  // refreshProvider callback: a click can only refresh once.
  assert.equal(
    (app.match(/addEventListener\("click", handleContentClick\)/g) || []).length, 1);
  const handlers = app.slice(
    app.indexOf("function providerHandlers"),
    app.indexOf("function testerHandlers")
  );
  assert.doesNotMatch(handlers, /refreshProvider\s*:/);
  // Refreshing state is handed to the workspace so re-renders keep
  // the disabled spinner button instead of re-enabling it.
  assert.match(app, /\{ refreshingProviders, liveProviderSignatures: liveProviderBaseline \}/);
  assert.match(app, /classList\.add\("is-refreshing"\)/);
  assert.match(app, /rs-spinner/);
  assert.match(app, /\[data-action="refresh-provider"\]/);
  assert.match(app, /request\(\s*"provider-refresh", \{ name \}/);
  assert.match(app, /refreshingProviders\.has\(name\)/);
  assert.match(app, /setAttribute\("aria-busy", "true"\)/);
  assert.match(app, /provider\.refreshSuccess/);
  assert.match(app, /provider\.refreshError/);
  const refresh = app.slice(
    app.indexOf("async function refreshProvider"),
    app.indexOf("async function loadBackups")
  );
  assert.match(refresh, /await loadProviderHealth\(\)/);
});

test("tester provider search is debounced and entry clicks hit-test once", () => {
  assert.match(app, /scheduleProviderSearch\(query\)/);
  assert.match(app, /"provider-search", \{ query: trimmed \}/);
  assert.match(app, /\}, 250\);/);
  assert.match(app, /providerResults: testerView\.providerResults/);
  // Field names align with tester.js: providerResultsQuery, not
  // the old providerSearchQuery (which tester.js never read, so
  // stale results showed under a changed query).
  assert.match(app, /providerResultsQuery: testerView\.providerResultsQuery/);
  assert.doesNotMatch(app, /providerSearchQuery/);
  // Entry clicks are handled inside tester.js only; app.js must
  // not also delegate them or one click would test twice.
  assert.doesNotMatch(app, /\[data-provider-entry\]/);
  assert.doesNotMatch(app, /select-provider-entry/);
  // Stale search responses cannot overwrite newer ones.
  assert.match(app, /seq !== providerSearchSeq/);
});

test("check-update response is stored intact for about notes", () => {
  const check = app.slice(
    app.indexOf("async function runCheckUpdate"),
    app.indexOf("function aboutHandlers")
  );
  assert.match(check, /const update = response\.data;/);
  // notes / notes_truncated ride along intact for about.js.
  assert.match(check, /update: auto && update\?\.status === "unavailable" \? null : update/);
  assert.doesNotMatch(check, /delete update\.|notes:/);
});

test("language toggle persists via setLanguage and re-renders", () => {
  assert.match(app, /dataset\.action = "toggle-language"/);
  assert.match(app, /setLanguage\(getLanguage\(\) === "zh-cn" \? "en" : "zh-cn"\)/);
  assert.match(app, /document\.documentElement\.lang = getLanguage\(\)/);
  assert.match(app, /tabLabel\(id\)/);
});
