export const RULE_COLUMNS = Object.freeze(["#", "On", "Type", "Match", "Target", "Actions"]);
export const RULE_TYPES = Object.freeze([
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
]);

export function ruleTypeOptions(currentType) {
  const options = RULE_TYPES.map((type) => ({
    value: type,
    label: type,
    selected: currentType === type,
    disabled: false
  }));

  if (currentType === "") {
    options.unshift({ value: "", label: "Choose a rule type…", selected: true, disabled: true });
  } else if (!RULE_TYPES.includes(currentType)) {
    options.push({
      value: currentType,
      label: `${currentType} (unsupported)`,
      selected: true,
      disabled: false
    });
  }

  return options;
}

// Options for a rule target select: policy groups, then the DIRECT/REJECT
// builtins (unless a group already uses the name). The current target is
// always present as a selected option, even when it is not a known group
// (REJECT-DROP, PASS, COMPATIBLE, or any target while the controller is
// unreachable and groups is empty), so editing an unrelated field can
// never silently rewrite the target. With no selected target the shape is
// unchanged: an optional disabled placeholder, then groups and builtins.
export function targetOptions(groups, selected, placeholder = "") {
  const options = [];
  const seen = new Set();
  const push = (value, label, disabled = false) => {
    if (seen.has(value)) return;
    seen.add(value);
    options.push({ value, label, selected: value === selected, disabled });
  };
  // An explicitly empty current target (existing rule with no target) gets
  // a placeholder too, distinct from "no selection" (undefined) for new
  // rules/dialogs, which keeps defaulting to the first option.
  const placeholderLabel = placeholder || (selected === "" ? "Choose a target…" : "");
  if (placeholderLabel) {
    options.push({
      value: "",
      label: placeholderLabel,
      selected: !selected,
      disabled: true
    });
    seen.add("");
  }
  (Array.isArray(groups) ? groups : []).forEach((group) => {
    const name = group?.name;
    if (!name) return;
    push(name, group.type ? `${name} (${group.type})` : name);
  });
  ["DIRECT", "REJECT"].forEach((name) => push(name, name));
  if (selected && !seen.has(selected)) {
    push(selected, `${selected} (current)`);
  }
  return options;
}

export function ruleAriaLabel(rule) {
  return `${rule.type || "Rule"} ${rule.payload || "(empty)"} to ${rule.target || "(no target)"}`;
}

export function filterRules(rules, query) {
  const needle = String(query || "").trim().toLowerCase();
  if (!needle) return rules;
  return rules.filter((rule) =>
    `${rule.type} ${rule.payload} ${rule.target}`.toLowerCase().includes(needle)
  );
}

// Mihomo reports matched rule types in its own spelling
// (DomainSuffix, IPCIDR, RuleSet, ...) while draft rules use the
// config spelling (DOMAIN-SUFFIX, IP-CIDR, RULE-SET). Normalise by
// dropping separators and case so both sides meet. Domain payloads
// are case-insensitive; other payloads (provider names, CIDRs,
// ports) compare verbatim after trimming.
const DOMAIN_PAYLOAD_TYPES = new Set([
  "domain", "domainsuffix", "domainkeyword", "geosite"
]);

export function normalizeRuleStatsKey(type, payload) {
  const normalizedType = String(type || "").toLowerCase().replace(/[-_\s]/g, "");
  let normalizedPayload = String(payload || "").trim();
  if (DOMAIN_PAYLOAD_TYPES.has(normalizedType)) {
    normalizedPayload = normalizedPayload.toLowerCase().replace(/\.$/, "");
  }
  return `${normalizedType},${normalizedPayload}`;
}

// Map of rule id -> current connection count, from a rule-stats
// response ({available, by_rule: [{rule: "TYPE,payload", type,
// count}]}). Unavailable/malformed stats yield an empty map, which
// hides every badge. Duplicate draft rules share the count of their
// TYPE,payload pair (the controller cannot tell them apart).
export function matchRuleStats(rules, stats) {
  const counts = new Map();
  if (!stats?.available || !Array.isArray(stats.by_rule)) return counts;
  const byKey = new Map();
  stats.by_rule.forEach((row) => {
    if (!row) return;
    const ruleText = String(row.rule || "");
    const comma = ruleText.indexOf(",");
    const type = row.type || (comma >= 0 ? ruleText.slice(0, comma) : ruleText);
    const payload = comma >= 0 ? ruleText.slice(comma + 1) : "";
    const key = normalizeRuleStatsKey(type, payload);
    byKey.set(key, (byKey.get(key) || 0) + (Number(row.count) || 0));
  });
  (Array.isArray(rules) ? rules : []).forEach((rule) => {
    const count = byKey.get(normalizeRuleStatsKey(rule.type, rule.payload));
    if (count) counts.set(rule.id, count);
  });
  return counts;
}

// Shadow badge for one rule from state shadow_warnings. Warnings
// carry rule ids, so the badge stays on its rule across reorders;
// the "#N" is the shadowing rule's current 1-based position, and
// the badge disappears if that rule was deleted. Falls back to
// index matching when ids are absent (older state payloads).
export function shadowBadgeFor(rule, index, rules, warnings) {
  if (!Array.isArray(warnings)) return null;
  const warning = warnings.find((entry) =>
    entry && (entry.id ? entry.id === rule.id : entry.index === index)
  );
  if (!warning) return null;
  let shadowedBy = warning.shadowed_by;
  if (warning.shadowed_by_id) {
    const position = (Array.isArray(rules) ? rules : [])
      .findIndex((entry) => entry.id === warning.shadowed_by_id);
    if (position < 0) return null;
    shadowedBy = position;
  }
  if (!Number.isInteger(shadowedBy) || shadowedBy < 0) return null;
  return {
    text: `\u26a0 Shadowed by #${shadowedBy + 1}`,
    title: warning.message || "This rule can never match"
  };
}

export function hitBadgeText(count) {
  return count === 1 ? "1 hit" : `${count} hits`;
}

export function renderRulesWorkspace(state, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace rs-rules-workspace";
  root.setAttribute("aria-labelledby", "rs-rules-title");

  const toolbar = document.createElement("div");
  toolbar.className = "rs-toolbar rs-rule-toolbar";
  const selectMode = Boolean(state.selectMode);
  const selectedIds = new Set(state.selectedRuleIds || []);
  toolbar.innerHTML = `
    <div>
      <h3 id="rs-rules-title">Rules</h3>
      <p class="rs-muted">${state.draft.rules.length} managed rules</p>
    </div>
    <div class="rs-actions rs-rule-toolbar-actions">
      <input id="rs-rule-search" class="rs-rule-search" type="search" placeholder="Search rules" aria-label="Search rules">
      <button id="rs-select-rules" class="cbi-button" type="button" aria-pressed="${selectMode}">${selectMode ? "Done" : "Select"}</button>
      <button id="rs-export-draft" class="cbi-button" type="button">Export draft</button>
      <button id="rs-import-draft" class="cbi-button" type="button">Import draft</button>
      <input id="rs-import-file" type="file" accept="application/json,.json" hidden>
      <button id="rs-add-rule" class="cbi-button cbi-button-apply" type="button">Add rule</button>
    </div>
  `;
  root.appendChild(toolbar);
  // Query lives in app state, not in this freshly built input: set it
  // back so re-renders keep the typed text (focus is restored by the
  // caller) and filtering below uses the real query.
  const searchInput = toolbar.querySelector("#rs-rule-search");
  searchInput.value = state.ruleQuery || "";
  const query = searchInput.value;
  const columns = document.createElement("div");
  columns.className = "rs-rule-columns";
  columns.setAttribute("aria-hidden", "true");
  // One header cell per row grid column (handle, #, On, Type, Match,
  // flexible spacer, Target, Actions) so labels sit exactly above
  // their column content.
  const headerCells = ["", ...RULE_COLUMNS.slice(0, 4), "", ...RULE_COLUMNS.slice(4)];
  headerCells.forEach((label, i) => {
    const cell = document.createElement("span");
    cell.textContent = label;
    if (i === 1 || i === 2) cell.className = "rs-rule-column-center";
    if (i === 7) cell.className = "rs-rule-column-actions";
    columns.appendChild(cell);
  });
  root.appendChild(columns);

  if (selectMode) {
    root.appendChild(bulkBar(state, selectedIds, handlers));
  }

  const hitCounts = matchRuleStats(state.draft.rules, state.ruleStats);
  const list = document.createElement("div");
  list.className = "rs-rule-list";
  const visible = new Set(filterRules(state.draft.rules, query).map((rule) => rule.id));
  state.draft.rules.forEach((rule, index) => {
    if (!visible.has(rule.id)) return;
    list.appendChild(ruleRow(rule, index, state, hitCounts, selectedIds, handlers));
  });
  if (!state.draft.rules.length) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 6h16M4 12h16M4 18h10"/></svg><p>No rules yet. Add your first rule to get started.</p>';
    list.appendChild(empty);
  } else if (!visible.size) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.8-3.8"/></svg><p>No rules match your search.</p>';
    list.appendChild(empty);
  }
  root.appendChild(list);

  toolbar.querySelector("#rs-add-rule").addEventListener("click", handlers.add);
  toolbar.querySelector("#rs-select-rules").addEventListener("click", () => handlers.toggleSelectMode?.());
  toolbar.querySelector("#rs-export-draft").addEventListener("click", () => handlers.exportDraft?.());
  const importFile = toolbar.querySelector("#rs-import-file");
  toolbar.querySelector("#rs-import-draft").addEventListener("click", () => importFile.click());
  importFile.addEventListener("change", () => {
    const file = importFile.files?.[0];
    importFile.value = "";
    if (file) handlers.importDraft?.(file);
  });
  searchInput.addEventListener("input", () => {
    if (handlers.search) handlers.search(searchInput.value);
    else handlers.refresh?.();
  });
  return root;
}

export function ruleTypeCategory(type) {
  const value = String(type || "").toUpperCase();
  if (value.startsWith("DOMAIN") || value === "GEOSITE") return "domain";
  if (value.includes("IP-CIDR") || value === "GEOIP" || value.startsWith("IP-")) return "ip";
  if (value === "RULE-SET") return "set";
  if (value.includes("PORT")) return "port";
  if (value.startsWith("PROCESS") || value === "UID") return "process";
  if (value === "MATCH") return "match";
  return "other";
}

function bulkBar(state, selectedIds, handlers) {
  const bar = document.createElement("div");
  bar.className = "rs-bulk-bar";
  const count = document.createElement("span");
  count.className = "rs-bulk-count";
  count.textContent = `${selectedIds.size} selected`;
  const targetSelect = document.createElement("select");
  targetSelect.setAttribute("aria-label", "Bulk target policy group");
  targetOptions(state.groups, undefined, "Choose target\u2026").forEach((optionModel) => {
    const option = document.createElement("option");
    option.value = optionModel.value;
    option.textContent = optionModel.label;
    option.selected = optionModel.selected;
    option.disabled = optionModel.disabled;
    targetSelect.appendChild(option);
  });
  const none = selectedIds.size === 0;
  const button = (label, operation, disabled = none) => {
    const element = document.createElement("button");
    element.type = "button";
    element.className = "cbi-button";
    element.textContent = label;
    element.disabled = disabled;
    element.addEventListener("click", () => handlers.batch?.(operation()));
    return element;
  };
  const done = document.createElement("button");
  done.type = "button";
  done.className = "cbi-button";
  done.textContent = "Done";
  done.addEventListener("click", () => handlers.toggleSelectMode?.());
  bar.append(
    count,
    targetSelect,
    button("Set target", () => ({ kind: "set-target", target: targetSelect.value })),
    button("Enable", () => ({ kind: "enable" })),
    button("Disable", () => ({ kind: "disable" })),
    button("Delete", () => ({ kind: "delete" })),
    done
  );
  return bar;
}

function ruleRow(rule, index, state, hitCounts, selectedIds, handlers) {
  const count = state.draft.rules.length;
  const row = document.createElement("article");
  row.className = `rs-rule-row${rule.enabled === false ? " is-disabled" : ""}`;
  row.dataset.ruleId = rule.id;
  row.setAttribute("aria-label", ruleAriaLabel(rule));

  let grip;
  if (state.selectMode) {
    grip = document.createElement("input");
    grip.type = "checkbox";
    grip.className = "rs-select-checkbox";
    grip.checked = selectedIds.has(rule.id);
    grip.setAttribute("aria-label", `Select ${ruleAriaLabel(rule)}`);
    grip.addEventListener("change", () => handlers.toggleSelected?.(rule.id));
    if (grip.checked) row.classList.add("is-selected");
  } else {
    grip = document.createElement("span");
    grip.className = "rs-drag-handle";
    grip.setAttribute("aria-hidden", "true");
    grip.title = "Rule order matters \u2014 use the arrow buttons to reorder";
    grip.innerHTML = '<svg viewBox="0 0 10 16" fill="currentColor" aria-hidden="true"><circle cx="2.5" cy="2.5" r="1.4"/><circle cx="7.5" cy="2.5" r="1.4"/><circle cx="2.5" cy="8" r="1.4"/><circle cx="7.5" cy="8" r="1.4"/><circle cx="2.5" cy="13.5" r="1.4"/><circle cx="7.5" cy="13.5" r="1.4"/></svg>';
  }
  const order = document.createElement("span");
  order.className = "rs-rule-index";
  order.textContent = String(index + 1);
  const toggle = document.createElement("input");
  toggle.type = "checkbox";
  toggle.className = "rs-switch";
  toggle.checked = rule.enabled !== false;
  toggle.setAttribute("aria-label", `Enable ${ruleAriaLabel(rule)}`);
  toggle.addEventListener("change", () => handlers.toggle(rule.id));

  const summary = document.createElement("button");
  summary.type = "button";
  summary.className = "rs-rule-summary";
  summary.setAttribute("aria-label", `Edit ${ruleAriaLabel(rule)}`);
  const type = document.createElement("strong");
  type.className = `rs-rule-type rs-type-badge rs-type-${ruleTypeCategory(rule.type)}`;
  type.textContent = rule.type;
  const payload = document.createElement("span");
  payload.className = "rs-rule-match";
  payload.textContent = rule.payload;
  const target = document.createElement("small");
  target.className = "rs-rule-target rs-target-pill";
  target.textContent = rule.target || "No target";
  const badges = document.createElement("span");
  badges.className = "rs-rule-badges";
  const hits = hitCounts.get(rule.id);
  if (hits) {
    const badge = document.createElement("span");
    badge.className = "rs-hit-badge";
    badge.textContent = hitBadgeText(hits);
    badge.title = "Current connections matching this rule";
    badges.appendChild(badge);
  }
  const shadow = shadowBadgeFor(rule, index, state.draft.rules, state.shadowWarnings);
  if (shadow) {
    const badge = document.createElement("span");
    badge.className = "rs-shadow-badge";
    badge.textContent = shadow.text;
    badge.title = shadow.title;
    badges.appendChild(badge);
  }
  summary.append(type, payload, badges, target);
  summary.addEventListener("click", () => {
    if (state.selectMode) handlers.toggleSelected?.(rule.id);
    else handlers.edit(rule);
  });

  const controls = document.createElement("div");
  controls.className = "rs-row-actions rs-rule-actions";
  controls.appendChild(moveButton("↑", "Move rule up", index === 0, () => handlers.move(rule.id, index - 1)));
  controls.appendChild(moveButton("↓", "Move rule down", index === count - 1, () => handlers.move(rule.id, index + 1)));
  controls.appendChild(moveButton("×", `Delete ${ruleAriaLabel(rule)}`, false, () => handlers.remove(rule.id)));

  row.append(grip, order, toggle, summary, controls);
  return row;
}

function moveButton(label, ariaLabel, disabled, onClick) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "cbi-button";
  button.textContent = label;
  button.setAttribute("aria-label", ariaLabel);
  button.disabled = disabled;
  button.addEventListener("click", onClick);
  return button;
}
