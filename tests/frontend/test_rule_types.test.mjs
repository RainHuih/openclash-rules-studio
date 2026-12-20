import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { RULE_TYPES, ruleTypeOptions, targetOptions } from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js";

const backendPath = fileURLToPath(new URL(
  "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/file_editor.rb",
  import.meta.url
));

function managedRuleTypes(source) {
  const declaration = source.match(/MANAGED_RULE_TYPES\s*=\s*%w\[([\s\S]*?)\]/);
  assert.ok(declaration, "MANAGED_RULE_TYPES declaration should exist");
  return declaration[1].trim().split(/\s+/);
}

test("rule types exactly mirror the ordered backend contract", () => {
  const expected = [
    "DOMAIN",
    "DOMAIN-SUFFIX",
    "DOMAIN-KEYWORD",
    "GEOSITE",
    "RULE-SET",
    "IP-CIDR",
    "IP-CIDR6",
    "SRC-IP-CIDR",
    "PROCESS-NAME",
    "DST-PORT",
    "SRC-PORT"
  ];
  const backend = managedRuleTypes(readFileSync(backendPath, "utf8"));

  assert.equal(Object.isFrozen(RULE_TYPES), true);
  assert.equal(new Set(RULE_TYPES).size, RULE_TYPES.length);
  assert.deepEqual(RULE_TYPES, expected);
  assert.deepEqual(RULE_TYPES, backend);
});

test("canonical type options select and preserve the exact token", () => {
  const options = ruleTypeOptions("DOMAIN-SUFFIX");

  assert.deepEqual(options.map(({ value }) => value), RULE_TYPES);
  assert.equal(options.find(({ value }) => value === "DOMAIN-SUFFIX").selected, true);
  assert.equal(options.some(({ value }) => value === "GEOIP" || value === "MATCH"), false);
});

test("unsupported draft type remains a selected literal option", () => {
  const legacyType = "GEOIP ";
  const options = ruleTypeOptions(legacyType);

  assert.deepEqual(options.at(-1), {
    value: legacyType,
    label: `${legacyType} (unsupported)`,
    selected: true,
    disabled: false
  });
  assert.equal(options.filter(({ selected }) => selected).length, 1);
});

test("blank type has a disabled selected placeholder and required semantics", () => {
  const options = ruleTypeOptions("");

  assert.deepEqual(options[0], {
    value: "",
    label: "Choose a rule type…",
    selected: true,
    disabled: true
  });
  assert.deepEqual(options.slice(1).map(({ value }) => value), RULE_TYPES);
  assert.equal(options.filter(({ selected }) => selected).length, 1);
});

test("F3: unknown current target is preserved as a selected option", () => {
  for (const target of ["REJECT-DROP", "PASS", "COMPATIBLE", "Some Group"]) {
    const options = targetOptions(
      [{ name: "Proxy", type: "select" }],
      target
    );
    const selected = options.filter((option) => option.selected);
    assert.equal(selected.length, 1, target);
    assert.equal(selected[0].value, target);
    assert.deepEqual(
      options.map((option) => option.value),
      ["Proxy", "DIRECT", "REJECT", target]
    );
  }
});

test("F3: current target survives when the controller returns no groups", () => {
  const options = targetOptions([], "Proxy");
  assert.deepEqual(
    options.map((option) => option.value),
    ["DIRECT", "REJECT", "Proxy"]
  );
  assert.equal(options.at(-1).selected, true);
  assert.equal(options.filter((option) => option.selected).length, 1);
});

test("F3: known targets and no-selection behavior are unchanged", () => {
  const groups = [
    { name: "Proxy", type: "select" },
    { name: "DIRECT", type: "direct" }
  ];
  // Group label keeps its type; DIRECT builtin is not duplicated.
  assert.deepEqual(targetOptions(groups, "Proxy"), [
    { value: "Proxy", label: "Proxy (select)", selected: true, disabled: false },
    { value: "DIRECT", label: "DIRECT (direct)", selected: false, disabled: false },
    { value: "REJECT", label: "REJECT", selected: false, disabled: false }
  ]);
  // No selected target (rule-list/library dialogs): no preserved option,
  // nothing pre-selected beyond the placeholder when one is given.
  const unselected = targetOptions(groups, undefined);
  assert.deepEqual(unselected.map((option) => option.value), ["Proxy", "DIRECT", "REJECT"]);
  assert.equal(unselected.some((option) => option.selected), false);
  const withPlaceholder = targetOptions(groups, "", "Choose a target…");
  assert.deepEqual(withPlaceholder[0], {
    value: "",
    label: "Choose a target…",
    selected: true,
    disabled: true
  });
  assert.equal(withPlaceholder.filter((option) => option.selected).length, 1);
});

test("F3: explicitly empty current target keeps a selected placeholder", () => {
  const options = targetOptions([{ name: "Proxy", type: "select" }], "");
  assert.equal(options[0].value, "");
  assert.equal(options[0].selected, true);
  assert.equal(options.filter((option) => option.selected).length, 1);
});
