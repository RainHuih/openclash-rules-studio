import test from "node:test";
import assert from "node:assert/strict";
import { createInitialState, draftNeedsSave, duplicateProviderName, hasUnsavedWork, reduce } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/state.js";
import {
  RULE_COLUMNS,
  ruleAriaLabel
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js";

const r1 = {
  id: "r1",
  type: "DOMAIN-SUFFIX",
  payload: "example.com",
  target: "DIRECT",
  enabled: true
};
const r2 = {
  id: "r2",
  type: "DOMAIN",
  payload: "example.org",
  target: "Proxy",
  enabled: true
};

test("moving a rule keeps stable ids and changes order", () => {
  const state = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [r1, r2], providers: [], fake_ip_filters: [] }
  });
  const next = reduce(state, { type: "rule-moved", id: r2.id, index: 0 });

  assert.deepEqual(next.draft.rules.map((rule) => rule.id), [r2.id, r1.id]);
  assert.equal(next.dirty, true);
});

test("rule edits operate on a copied draft", () => {
  const initial = createInitialState();
  const loaded = reduce(initial, {
    type: "draft-loaded",
    draft: { rules: [r1], providers: [], fake_ip_filters: [] }
  });
  const edited = reduce(loaded, {
    type: "rule-edited",
    id: r1.id,
    changes: { target: "Proxy" }
  });

  assert.equal(edited.draft.rules[0].target, "Proxy");
  assert.equal(loaded.draft.rules[0].target, "DIRECT");
});

test("editing unrelated fields preserves a legacy rule type through draft reload", () => {
  const legacyRule = { ...r1, type: "GEOIP" };
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [legacyRule], providers: [], fake_ip_filters: [] }
  });
  const edited = reduce(loaded, {
    type: "rule-edited",
    id: legacyRule.id,
    changes: { payload: "changed.example", target: "Proxy" }
  });
  const reloaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: edited.draft
  });

  assert.equal(edited.draft.rules[0].type, "GEOIP");
  assert.equal(reloaded.draft.rules[0].type, "GEOIP");
  assert.equal(reloaded.draft.rules[0].payload, "changed.example");
  assert.equal(reloaded.draft.rules[0].target, "Proxy");
});

test("rule controls expose type and payload to assistive technology", () => {
  assert.match(ruleAriaLabel(r1), /DOMAIN-SUFFIX example\.com/);
});

test("rules workspace declares its desktop column contract", () => {
  assert.deepEqual(RULE_COLUMNS, ["#", "On", "Type", "Match", "Target", "Actions"]);
});

test("empty LuCI JSON tables are normalized back to draft arrays", () => {
  const state = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [{ ...r1, options: {} }],
      providers: [],
      fake_ip_filters: [],
      unmanaged: {
        prefix: {},
        providers: [],
        rules: [],
        filters: [],
        suffix: {}
      }
    }
  });

  assert.deepEqual(state.draft.rules[0].options, []);
  assert.deepEqual(state.draft.unmanaged.prefix, []);
  assert.deepEqual(state.draft.unmanaged.suffix, []);
});

test("online library loading clears stale data before and after errors", () => {
  const ready = reduce(createInitialState(), {
    type: "library-loaded",
    catalog: { items: [{ id: "old" }] }
  });
  const loading = reduce(ready, { type: "library-loading" });
  const failed = reduce(loading, { type: "library-error", message: "offline" });

  assert.equal(ready.library.phase, "ready");
  assert.equal(loading.library.catalog, null);
  assert.equal(failed.library.phase, "error");
  assert.equal(failed.library.catalog, null);
});

test("draft-saved updates revision and base digest", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [], providers: [], fake_ip_filters: [] },
    digest: "digest-1",
    revision: null
  });
  const saved = reduce(loaded, {
    type: "draft-saved",
    revision: 1,
    digest: "digest-1"
  });

  assert.equal(saved.revision, 1);
  assert.equal(saved.digest, "digest-1");
  assert.equal(saved.dirty, false);
});

test("duplicate ids are made unique on draft load in every collection", () => {
  const state = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [r1, { ...r2, id: "r1" }, { ...r2, id: "r1" }, { ...r2, id: "r1-2" }],
      providers: [
        { id: "p1", name: "A" },
        { id: "p1", name: "B" }
      ],
      fake_ip_filters: [
        { id: "f1", value: "a.example" },
        { id: "f1", value: "b.example" },
        { value: "c.example" }
      ]
    }
  });

  const ruleIds = state.draft.rules.map((rule) => rule.id);
  assert.equal(new Set(ruleIds).size, ruleIds.length);
  assert.equal(ruleIds[0], "r1");
  assert.equal(ruleIds[3], "r1-2");
  const providerIds = state.draft.providers.map((provider) => provider.id);
  assert.equal(new Set(providerIds).size, 2);
  const filterIds = state.draft.fake_ip_filters.map((filter) => filter.id);
  assert.equal(new Set(filterIds).size, 3);
  assert.ok(filterIds.every(Boolean));
});

test("editing one formerly duplicated rule does not touch its copies", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [r1, { ...r1, payload: "copy.example" }],
      providers: [],
      fake_ip_filters: []
    }
  });
  const copyId = loaded.draft.rules[1].id;
  const edited = reduce(loaded, {
    type: "rule-edited",
    id: copyId,
    changes: { target: "Proxy" }
  });
  const deleted = reduce(loaded, { type: "rule-deleted", id: copyId });

  assert.notEqual(copyId, "r1");
  assert.equal(edited.draft.rules[0].target, "DIRECT");
  assert.equal(edited.draft.rules[1].target, "Proxy");
  assert.deepEqual(deleted.draft.rules.map((rule) => rule.id), ["r1"]);
});

test("renaming a provider updates RULE-SET references to the old name", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [
        { id: "rs1", type: "RULE-SET", payload: "OldList", target: "Proxy", enabled: true },
        { id: "rs2", type: "RULE-SET", payload: "OtherList", target: "Proxy", enabled: true },
        { id: "d1", type: "DOMAIN", payload: "OldList", target: "DIRECT", enabled: true }
      ],
      providers: [{ id: "p1", name: "OldList" }],
      fake_ip_filters: []
    }
  });
  const renamed = reduce(loaded, {
    type: "provider-edited",
    id: "p1",
    changes: { name: "NewList" }
  });
  const untouched = reduce(loaded, {
    type: "provider-edited",
    id: "p1",
    changes: { interval: 0 }
  });

  assert.equal(renamed.draft.providers[0].name, "NewList");
  assert.deepEqual(
    renamed.draft.rules.map((rule) => rule.payload),
    ["NewList", "OtherList", "OldList"]
  );
  assert.deepEqual(
    untouched.draft.rules.map((rule) => rule.payload),
    ["OldList", "OtherList", "OldList"]
  );
});

test("draft-saved keeps an opaque string revision and in-flight edits dirty", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [], providers: [], fake_ip_filters: [] },
    revision: "rev-0000-1111"
  });
  const saved = reduce(loaded, {
    type: "draft-saved",
    revision: "rev-2222-3333",
    dirty: true
  });

  assert.equal(saved.revision, "rev-2222-3333");
  assert.equal(saved.dirty, true);
});

test("F2: draft-loaded with null revision/digest clears the previous values", () => {
  const saved = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [r1], providers: [], fake_ip_filters: [] },
    revision: "rev-1",
    digest: "digest-1"
  });
  // Discard/apply reload: no saved draft exists, revision is null.
  const reloaded = reduce(saved, {
    type: "draft-loaded",
    draft: { rules: [r1], providers: [], fake_ip_filters: [] },
    revision: null,
    digest: null
  });
  assert.equal(reloaded.revision, null);
  assert.equal(reloaded.digest, null);

  // Omitted revision/digest clear too; nothing retains the stale values.
  const omitted = reduce(saved, {
    type: "draft-loaded",
    draft: { rules: [], providers: [], fake_ip_filters: [] }
  });
  assert.equal(omitted.revision, null);
  assert.equal(omitted.digest, null);
});

test("F4: applying locks draft edits until apply-finished", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [r1],
      providers: [{ id: "p1", name: "List" }],
      fake_ip_filters: [{ id: "f1", value: "a.example" }]
    },
    revision: "rev-1"
  });
  const applying = reduce(loaded, { type: "apply-started" });
  assert.equal(applying.applying, true);

  const editActions = [
    { type: "rule-edited", id: "r1", changes: { target: "Proxy" } },
    { type: "rule-added", rule: { ...r2 } },
    { type: "rule-deleted", id: "r1" },
    { type: "rule-toggled", id: "r1" },
    { type: "provider-added", provider: { id: "p2", name: "Other" } },
    { type: "provider-edited", id: "p1", changes: { name: "Renamed" } },
    { type: "provider-deleted", id: "p1" },
    { type: "filter-added", filter: { id: "f2", value: "b.example" } },
    { type: "filter-deleted", id: "f1" },
    { type: "filters-pasted", text: "c.example" },
    {
      type: "list-added",
      provider: { id: "p3", name: "New" },
      target: "DIRECT",
      position: { mode: "top" }
    },
    {
      type: "library-items-added",
      entries: [{ provider: { id: "p4", name: "Lib" }, target: "DIRECT" }],
      position: { mode: "top" }
    }
  ];
  for (const action of editActions) {
    const next = reduce(applying, action);
    assert.equal(next, applying, `${action.type} must be locked while applying`);
    assert.equal(next.dirty, false);
  }

  // Navigation and notices still work so progress stays visible.
  assert.equal(reduce(applying, { type: "tab-selected", tab: "review" }).activeTab, "review");
  assert.equal(
    reduce(applying, { type: "notice", notice: { level: "success", message: "ok" } }).notice.message,
    "ok"
  );

  const finished = reduce(applying, { type: "apply-finished" });
  assert.equal(finished.applying, false);
  const edited = reduce(finished, {
    type: "rule-edited",
    id: "r1",
    changes: { target: "Proxy" }
  });
  assert.equal(edited.draft.rules[0].target, "Proxy");
  assert.equal(edited.dirty, true);
});

test("F1: clean saved draft needs no re-save, dirty or unsaved draft does", () => {
  assert.equal(draftNeedsSave({ dirty: false, revision: "rev-1" }), false);
  assert.equal(draftNeedsSave({ dirty: true, revision: "rev-1" }), true);
  assert.equal(draftNeedsSave({ dirty: false, revision: null }), true);
});

test("rule search query persists in state and filters rules", async () => {
  const { filterRules } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  let state = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [r1, r2], providers: [], fake_ip_filters: [] }
  });
  assert.equal(state.ruleQuery, "");
  state = reduce(state, { type: "rule-search", query: "EXAMPLE.org" });
  assert.equal(state.ruleQuery, "EXAMPLE.org");
  assert.deepEqual(filterRules(state.draft.rules, state.ruleQuery).map((r) => r.id), ["r2"]);
  assert.equal(filterRules(state.draft.rules, "proxy").length, 1);
  assert.equal(filterRules(state.draft.rules, "").length, 2);
});

test("duplicate provider names are rejected on add, edit, list and library", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [],
      providers: [{ id: "p1", name: "Apple" }, { id: "p2", name: "Banana" }],
      fake_ip_filters: []
    }
  });

  const added = reduce(loaded, {
    type: "provider-added",
    provider: { id: "p3", name: "Apple" }
  });
  assert.equal(added.draft.providers.length, 2);
  assert.equal(added.dirty, false);
  assert.equal(added.notice.code, "duplicate_provider_name");
  assert.match(added.notice.message, /Apple/);

  const edited = reduce(loaded, {
    type: "provider-edited",
    id: "p2",
    changes: { name: "Apple" }
  });
  assert.equal(edited.draft.providers[1].name, "Banana");
  assert.equal(edited.notice.code, "duplicate_provider_name");

  const renamedSelf = reduce(loaded, {
    type: "provider-edited",
    id: "p1",
    changes: { name: "Apple", interval: 60 }
  });
  assert.equal(renamedSelf.draft.providers[0].interval, 60);

  const list = reduce(loaded, {
    type: "list-added",
    provider: { id: "p4", name: "Banana" },
    target: "DIRECT",
    position: { mode: "top" }
  });
  assert.equal(list.draft.providers.length, 2);
  assert.equal(list.draft.rules.length, 0);
  assert.equal(list.notice.code, "duplicate_provider_name");

  const library = reduce(loaded, {
    type: "library-items-added",
    entries: [
      { provider: { id: "p5", name: "Cherry" }, target: "DIRECT" },
      { provider: { id: "p6", name: "Cherry" }, target: "DIRECT" }
    ],
    position: { mode: "top" }
  });
  assert.equal(library.draft.providers.length, 2);
  assert.equal(library.notice.code, "duplicate_provider_name");

  assert.equal(duplicateProviderName(loaded.draft.providers), null);
  assert.equal(
    duplicateProviderName([{ name: " X " }, { name: "X" }]),
    "X"
  );
});

test("focusRuleId is one-shot: focus-restored consumes it", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [r1, r2], providers: [], fake_ip_filters: [] }
  });
  const toggled = reduce(loaded, { type: "rule-toggled", id: r1.id });
  assert.equal(toggled.focusRuleId, r1.id);
  const restored = reduce(toggled, { type: "focus-restored" });
  assert.equal(restored.focusRuleId, null);
  // Consuming again is a no-op, and later renders keep it cleared.
  assert.equal(reduce(restored, { type: "focus-restored" }), restored);
  assert.equal(reduce(restored, { type: "notice", notice: null }).focusRuleId, null);
});

test("rule search and draft reload clear a pending focus restore", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [r1], providers: [], fake_ip_filters: [] }
  });
  const toggled = reduce(loaded, { type: "rule-toggled", id: r1.id });
  assert.equal(reduce(toggled, { type: "rule-search", query: "example" }).focusRuleId, null);
  assert.equal(
    reduce(toggled, { type: "draft-loaded", draft: toggled.draft }).focusRuleId,
    null
  );
});

test("hasUnsavedWork covers the autosave window and in-flight save", () => {
  assert.equal(hasUnsavedWork({ dirty: true }, false), true);
  assert.equal(hasUnsavedWork({ dirty: false }, true), true);
  assert.equal(hasUnsavedWork({ dirty: false }, false), false);
  assert.equal(hasUnsavedWork(null, false), false);
});
