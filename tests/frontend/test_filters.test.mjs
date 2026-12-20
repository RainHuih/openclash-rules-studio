import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { FILTER_COLUMNS } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/filters.js";
import { createInitialState, reduce } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/state.js";

test("bulk paste rejects exact duplicate filters", () => {
  const next = reduce(createInitialState(), {
    type: "filters-pasted",
    text: "+.apple.com\n+.apple.com\n"
  });

  assert.deepEqual(
    next.draft.fake_ip_filters.map((filter) => filter.value),
    ["+.apple.com"]
  );
  assert.equal(next.notice.code, "duplicate_filter");
});

test("filter move preserves value and updates order", () => {
  const state = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [],
      providers: [],
      fake_ip_filters: [
        { id: "f1", value: "+.one.test" },
        { id: "f2", value: "+.two.test" }
      ]
    }
  });
  const next = reduce(state, { type: "filter-moved", id: "f2", index: 0 });

  assert.deepEqual(next.draft.fake_ip_filters.map((filter) => filter.id), ["f2", "f1"]);
});

test("inline add accepts one or multiple lines, skipping blanks and comments", () => {
  const next = reduce(createInitialState(), {
    type: "filters-pasted",
    text: "+.one.example\n\n# comment\n*.two.example\n"
  });
  assert.deepEqual(
    next.draft.fake_ip_filters.map((filter) => filter.value),
    ["+.one.example", "*.two.example"]
  );
});

test("fake-IP filters render as a table: # | Pattern | Actions", () => {
  assert.deepEqual(FILTER_COLUMNS, ["#", "Pattern", "Actions"]);
  const filters = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/filters.js",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(filters, /rs-filter-columns/);
  assert.match(filters, /rs-filter-index/);
  assert.match(filters, /rs-filter-pattern/);
  assert.match(filters, /row\.append\(order, value, actions\)/);
  const css = readFileSync(
    new URL(
      "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/style.css",
      import.meta.url
    ),
    "utf8"
  );
  assert.match(css, /\.rs-filter-columns \{[^}]*grid-template-columns: var\(--rs-filter-grid\)/);
  assert.match(css, /\.rs-filter-row \{[^}]*grid-template-columns: var\(--rs-filter-grid\)/);
  assert.match(css, /\.rs-filter-pattern \{[^}]*text-overflow: ellipsis/);
});
