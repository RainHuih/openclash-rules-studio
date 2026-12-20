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
