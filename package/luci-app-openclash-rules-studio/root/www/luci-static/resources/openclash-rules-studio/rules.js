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

export function renderRulesWorkspace(state, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace rs-rules-workspace";
  root.setAttribute("aria-labelledby", "rs-rules-title");

  const toolbar = document.createElement("div");
  toolbar.className = "rs-toolbar rs-rule-toolbar";
  toolbar.innerHTML = `
    <div>
      <h3 id="rs-rules-title">Rules</h3>
      <p class="rs-muted">${state.draft.rules.length} managed rules</p>
    </div>
    <div class="rs-actions rs-rule-toolbar-actions">
      <input id="rs-rule-search" class="rs-rule-search" type="search" placeholder="Search rules" aria-label="Search rules">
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

  const list = document.createElement("div");
  list.className = "rs-rule-list";
  const visible = new Set(filterRules(state.draft.rules, query).map((rule) => rule.id));
  state.draft.rules.forEach((rule, index) => {
    if (!visible.has(rule.id)) return;
    list.appendChild(ruleRow(rule, index, state.draft.rules.length, handlers));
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

function ruleRow(rule, index, count, handlers) {
  const row = document.createElement("article");
  row.className = `rs-rule-row${rule.enabled === false ? " is-disabled" : ""}`;
  row.dataset.ruleId = rule.id;
  row.setAttribute("aria-label", ruleAriaLabel(rule));

  const grip = document.createElement("span");
  grip.className = "rs-drag-handle";
  grip.setAttribute("aria-hidden", "true");
  grip.title = "Rule order matters — use the arrow buttons to reorder";
  grip.innerHTML = '<svg viewBox="0 0 10 16" fill="currentColor" aria-hidden="true"><circle cx="2.5" cy="2.5" r="1.4"/><circle cx="7.5" cy="2.5" r="1.4"/><circle cx="2.5" cy="8" r="1.4"/><circle cx="7.5" cy="8" r="1.4"/><circle cx="2.5" cy="13.5" r="1.4"/><circle cx="7.5" cy="13.5" r="1.4"/></svg>';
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
  summary.append(type, payload, target);
  summary.addEventListener("click", () => handlers.edit(rule));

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
