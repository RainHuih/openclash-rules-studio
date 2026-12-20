import test from "node:test";
import assert from "node:assert/strict";
import {
  inspectRuleListUrl,
  buildRuleListPath,
  findRuleListConflict,
  insertRulePosition
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/providers.js";
import {
  createInitialState,
  reduce
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/state.js";

test("rule list URL derives a safe name, path, and format", () => {
  const result = inspectRuleListUrl("https://example.com/rules/Apple%20AI.mrs?token=secret");

  assert.equal(result.valid, true);
  assert.equal(result.name, "Apple AI");
  assert.equal(result.safeName, "Apple-AI");
  assert.equal(result.format, "mrs");
  assert.equal(result.path, "./rule_provider/Apple-AI.mrs");
});

test("rule list URL rejects non-HTTP protocols and empty paths", () => {
  assert.equal(inspectRuleListUrl("ftp://example.com/list.yaml").valid, false);
  assert.equal(inspectRuleListUrl("not a url").valid, false);
  assert.equal(buildRuleListPath("", "yaml"), "./rule_provider/list.yaml");
});

test("rule list duplicate detection checks name, path, and normalized URL", () => {
  const existing = [
    {
      id: "p1",
      name: "Social",
      type: "http",
      url: "https://example.com/social.yaml?token=old",
      path: "./rule_provider/social.yaml"
    }
  ];

  assert.equal(findRuleListConflict({ name: "social" }, existing).code, "duplicate_name");
  assert.equal(findRuleListConflict({ path: "./rule_provider/social.yaml" }, existing).code, "duplicate_path");
  assert.equal(
    findRuleListConflict({ url: "https://example.com/social.yaml?token=old#updated" }, existing).code,
    "duplicate_url"
  );
  assert.equal(findRuleListConflict({ url: "https://example.com/social.yaml?token=new" }, existing), null);
  assert.equal(findRuleListConflict({ name: "Other", path: "./rule_provider/other.yaml" }, existing), null);
});

test("rule position resolves top, bottom, and before an existing rule", () => {
  const rules = [{ id: "a" }, { id: "b" }, { id: "c" }];

  assert.equal(insertRulePosition(rules, { mode: "top" }), 0);
  assert.equal(insertRulePosition(rules, { mode: "bottom" }), 3);
  assert.equal(insertRulePosition(rules, { mode: "before", beforeId: "b" }), 1);
  assert.equal(insertRulePosition(rules, { mode: "before", beforeId: "missing" }), 0);
});

test("list-added creates the Provider and RULE-SET together at the chosen index", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [{ id: "existing", type: "DOMAIN", payload: "example.com", target: "DIRECT", options: [] }],
      providers: [],
      fake_ip_filters: [],
      unmanaged: {}
    }
  });
  const provider = {
    id: "provider-list",
    name: "MyRules",
    type: "http",
    behavior: "classical",
    format: "yaml",
    url: "https://example.com/rules.yaml",
    path: "./rule_provider/MyRules.yaml"
  };

  const added = reduce(loaded, {
    type: "list-added",
    provider,
    target: "DIRECT",
    position: { mode: "before", beforeId: "existing" }
  });

  assert.equal(added.draft.providers.length, 1);
  assert.equal(added.draft.rules.length, 2);
  assert.equal(added.draft.rules[0].type, "RULE-SET");
  assert.equal(added.draft.rules[0].payload, "MyRules");
  assert.equal(added.draft.rules[0].target, "DIRECT");
  assert.equal(added.draft.rules[1].id, "existing");
  assert.equal(added.dirty, true);
});

test("list-added falls back to the top and warns when the anchor disappears", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [{ id: "existing", type: "DOMAIN", payload: "example.com", target: "DIRECT", options: [] }],
      providers: [],
      fake_ip_filters: [],
      unmanaged: {}
    }
  });

  const added = reduce(loaded, {
    type: "list-added",
    provider: { id: "p1", name: "List", type: "http", path: "./rule_provider/List.yaml" },
    target: "DIRECT",
    position: { mode: "before", beforeId: "missing" }
  });

  assert.equal(added.draft.rules[0].payload, "List");
  assert.equal(added.notice.code, "position_fallback");
});

test("library-items-added creates every Provider and RULE-SET atomically in order", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: [{ id: "existing", type: "DOMAIN", payload: "example.com", target: "DIRECT", options: [] }],
      providers: [],
      fake_ip_filters: [],
      unmanaged: {}
    }
  });
  const entries = [
    {
      provider: {
        id: "p-example-service",
        name: "ExampleService",
        type: "http",
        behavior: "classical",
        format: "yaml",
        url: "https://example.com/ExampleService.yaml",
        path: "./rule_provider/ExampleService.yaml",
        interval: 86400,
        proxy: "DIRECT"
      },
      target: "🌐 Example Group A"
    },
    {
      provider: {
        id: "p-github",
        name: "GitHub",
        type: "http",
        behavior: "classical",
        format: "yaml",
        url: "https://example.com/GitHub.yaml",
        path: "./rule_provider/GitHub.yaml",
        interval: 86400,
        proxy: "DIRECT"
      },
      target: "🚀 GitHub"
    }
  ];

  const added = reduce(loaded, {
    type: "library-items-added",
    entries,
    position: { mode: "before", beforeId: "existing" }
  });

  assert.deepEqual(added.draft.providers.map((provider) => provider.name), ["ExampleService", "GitHub"]);
  assert.deepEqual(
    added.draft.rules.map((rule) => rule.type === "RULE-SET" ? `${rule.payload}:${rule.target}` : "existing"),
    ["ExampleService:🌐 Example Group A", "GitHub:🚀 GitHub", "existing"]
  );
  assert.equal(added.dirty, true);
});

test("re-adding a library provider after deleting it mints a unique rule id", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [], providers: [], fake_ip_filters: [], unmanaged: {} }
  });
  const entry = {
    provider: {
      id: "library-example-service-standard",
      name: "ExampleService",
      type: "http",
      behavior: "classical",
      format: "yaml",
      url: "https://example.com/ExampleService.yaml",
      path: "./rule_provider/ExampleService.yaml",
      interval: 86400,
      proxy: "DIRECT"
    },
    target: "DIRECT"
  };
  const added = reduce(loaded, {
    type: "library-items-added",
    entries: [entry],
    position: { mode: "bottom" }
  });
  const firstRuleId = added.draft.rules[0].id;

  // Deleting the provider keeps its RULE-SET rule; re-adding the same
  // library item must not mint a second rule with the same id.
  const providerDeleted = reduce(added, {
    type: "provider-deleted",
    id: entry.provider.id
  });
  assert.equal(providerDeleted.draft.rules.length, 1);
  const readded = reduce(providerDeleted, {
    type: "library-items-added",
    entries: [entry],
    position: { mode: "bottom" }
  });

  const ids = readded.draft.rules.map((rule) => rule.id);
  assert.equal(new Set(ids).size, ids.length, `duplicate rule ids: ${ids}`);
  assert.equal(ids[0], firstRuleId);
  // Deleting the re-added rule leaves the original one untouched.
  const afterDelete = reduce(readded, { type: "rule-deleted", id: ids[1] });
  assert.deepEqual(afterDelete.draft.rules.map((rule) => rule.id), [firstRuleId]);
});

test("re-adding a rule list after deleting its provider mints a unique rule id", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: { rules: [], providers: [], fake_ip_filters: [], unmanaged: {} }
  });
  const provider = {
    id: "provider-list",
    name: "MyRules",
    type: "http",
    behavior: "classical",
    format: "yaml",
    url: "https://example.com/rules.yaml",
    path: "./rule_provider/MyRules.yaml"
  };
  const added = reduce(loaded, {
    type: "list-added",
    provider,
    target: "DIRECT",
    position: { mode: "bottom" }
  });
  const providerDeleted = reduce(added, {
    type: "provider-deleted",
    id: provider.id
  });
  const readded = reduce(providerDeleted, {
    type: "list-added",
    provider,
    target: "DIRECT",
    position: { mode: "bottom" }
  });

  const ids = readded.draft.rules.map((rule) => rule.id);
  assert.equal(new Set(ids).size, ids.length, `duplicate rule ids: ${ids}`);
});

test("txt/list rule list URLs infer text format and a .txt path", () => {
  for (const url of ["https://example.com/rules/Apple.txt", "https://example.com/Apple.list"]) {
    const result = inspectRuleListUrl(url);
    assert.equal(result.valid, true);
    assert.equal(result.format, "text");
    assert.equal(result.name, "Apple");
    assert.equal(result.path, "./rule_provider/Apple.txt");
  }
  assert.equal(buildRuleListPath("Apple", "text"), "./rule_provider/Apple.txt");
  assert.equal(inspectRuleListUrl("https://example.com/a.yaml").format, "yaml");
});
