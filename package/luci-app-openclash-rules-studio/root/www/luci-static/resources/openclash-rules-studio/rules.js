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

// The LuCI controller caps request bodies at 1 MiB; imports are
// refused client-side above this many bytes, so an export larger
// than this cannot be re-imported as-is.
export const MAX_IMPORT_BYTES = 950000;

export function exportExceedsImportLimit(byteSize, importLimitBytes) {
  const limit = Number(importLimitBytes);
  return Number(byteSize) >
    (Number.isFinite(limit) && limit > 0 ? limit : MAX_IMPORT_BYTES);
}

// Size facts for an export: the backend envelope is authoritative
// when it carries them (size_bytes is the pretty-printed envelope
// size, import_limit_bytes the transport cap it was checked
// against, exceeds_import_limit the backend's own verdict). Older
// envelopes without those fields fall back to the client-measured
// serialized size and MAX_IMPORT_BYTES.
export function exportSizeInfo(envelope, fallbackByteSize) {
  const envelopeSize = Number(envelope?.size_bytes);
  const envelopeLimit = Number(envelope?.import_limit_bytes);
  const byteSize = Number.isFinite(envelopeSize) && envelopeSize > 0
    ? envelopeSize
    : Number(fallbackByteSize) || 0;
  const importLimitBytes =
    Number.isFinite(envelopeLimit) && envelopeLimit > 0
      ? envelopeLimit
      : MAX_IMPORT_BYTES;
  const exceedsImportLimit =
    typeof envelope?.exceeds_import_limit === "boolean"
      ? envelope.exceeds_import_limit
      : exportExceedsImportLimit(byteSize, importLimitBytes);
  return { byteSize, importLimitBytes, exceedsImportLimit };
}

// Wording must match the backend redaction contract: provider URL
// credentials and secret fields are redacted, but ordinary fields
// (rule payload/target/note, provider name/path/payload, filter
// values) are exported exactly as typed.
export function exportRedactionNote() {
  return "Provider URL credentials and secret fields are redacted, " +
    "but ordinary fields (rule payloads, targets and notes, provider " +
    "names and paths, filter values) are exported exactly as typed. " +
    "Check the file before sharing it.";
}

export function exportConfirmMessage(byteSize, envelope = null) {
  const info = exportSizeInfo(envelope, byteSize);
  const sizeKb = Math.ceil(info.byteSize / 1024);
  const oversize = info.exceedsImportLimit
    ? `\n\nWarning: this export is ${sizeKb} KB, over the ` +
      `${Math.floor(info.importLimitBytes / 1024)} KB import limit, so it ` +
      "cannot be re-imported until it is trimmed."
    : "";
  return `Export the draft (${sizeKb} KB)?\n\n${exportRedactionNote()}${oversize}`;
}

export function exportNotice(byteSize, envelope = null) {
  const info = exportSizeInfo(envelope, byteSize);
  if (info.exceedsImportLimit) {
    return {
      level: "warning",
      message: `Draft exported (${Math.ceil(info.byteSize / 1024)} KB), ` +
        `but it exceeds the ${Math.floor(info.importLimitBytes / 1024)} KB ` +
        "import limit and cannot be re-imported until trimmed. " +
        exportRedactionNote()
    };
  }
  return { level: "success", message: `Draft exported. ${exportRedactionNote()}` };
}

export function batchDeleteConfirmMessage(total, hidden) {
  const base = `Delete ${total} selected rule${total === 1 ? "" : "s"}?`;
  return hidden > 0
    ? `${base} ${hidden} of them ${hidden === 1 ? "is" : "are"} hidden ` +
      "by the current search filter and will be deleted too."
    : base;
}

export function batchFeedbackMessage(operation, count, changed) {
  const noun = `rule${count === 1 ? "" : "s"}`;
  if (!changed) {
    return {
      level: "warning",
      message: `No changes: the ${count} selected ${noun} already ` +
        (operation.kind === "set-target"
          ? `use target ${operation.target}.`
          : operation.kind === "enable" ? "are enabled." : "are disabled.")
    };
  }
  const verb = {
    "set-target": `Target set to ${operation.target} for`,
    enable: "Enabled",
    disable: "Disabled",
    delete: "Deleted"
  }[operation.kind] || "Updated";
  return { level: "success", message: `${verb} ${count} selected ${noun}.` };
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
// dropping separators and case so both sides meet. Payload
// canonicalisation mirrors RuleStats.canonical_payload in
// rule_stats.rb exactly, so a draft rule and the controller's
// spelling of the same rule produce the same key: DOMAIN /
// DOMAIN-SUFFIX lose a leading "+."/"." and trailing dot and are
// lowercased, DOMAIN-KEYWORD / GEOSITE / PROCESS-NAME are
// lowercased, GEOIP is uppercased, and IP-CIDR / IP-CIDR6 /
// SRC-IP-CIDR(-6) are masked to their network address with an
// explicit prefix (bare address -> /32 or /128) and IPv6
// compression. Unparseable payloads and all other types (provider
// names, ports) compare verbatim after trimming.
export function normalizeRuleStatsKey(type, payload) {
  const normalizedType = String(type || "").toLowerCase().replace(/[-_\s]/g, "");
  const trimmed = String(payload || "").trim();
  let normalizedPayload = trimmed;
  if (trimmed) {
    let canonical = null;
    switch (normalizedType) {
      case "domain":
      case "domainsuffix":
        canonical = trimmed.toLowerCase()
          .replace(/^\+\./, "").replace(/^\./, "").replace(/\.$/, "");
        break;
      case "domainkeyword":
      case "geosite":
      case "processname":
        canonical = trimmed.toLowerCase();
        break;
      case "geoip":
        canonical = trimmed.toUpperCase();
        break;
      case "ipcidr":
      case "ipcidr6":
      case "srcipcidr":
      case "srcipcidr6":
        canonical = canonicalCidrPayload(trimmed);
        break;
      default:
        break;
    }
    if (canonical) normalizedPayload = canonical;
  }
  return `${normalizedType},${normalizedPayload}`;
}

// "192.0.2.1/24" -> "192.0.2.0/24", "192.0.2.7" -> "192.0.2.7/32",
// expanded IPv6 -> compressed masked form. Null when unparseable
// (zone ids, brackets, leading-zero IPv4, bad prefix), mirroring
// RuleStats.canonical_cidr so the caller keeps the verbatim
// spelling instead of guessing.
function canonicalCidrPayload(payload) {
  if (payload.includes("%") || payload.startsWith("[") || /\s/.test(payload)) {
    return null;
  }
  const parts = payload.split("/");
  if (parts.length > 2 || !parts[0]) return null;
  const address = parts[0];
  const width = address.includes(":") ? 128 : 32;
  let prefix;
  if (parts.length === 2) {
    if (!/^\d+$/.test(parts[1])) return null;
    prefix = Number(parts[1]);
  } else {
    prefix = width;
  }
  if (!(prefix >= 0 && prefix <= width)) return null;
  const bits = addressBits(address, width);
  if (bits === null) return null;
  const shift = BigInt(width - prefix);
  const network = (bits >> shift) << shift;
  return `${formatAddress(network, width)}/${prefix}`;
}

function addressBits(address, width) {
  if (width === 32) {
    const bits = ipv4Bits(address);
    return bits === null ? null : BigInt(bits);
  }
  const halves = address.split("::");
  if (halves.length > 2) return null;
  let groups;
  if (halves.length === 2) {
    const left = ipv6Side(halves[0], false);
    const right = ipv6Side(halves[1], true);
    if (left === null || right === null) return null;
    const missing = 8 - left.length - right.length;
    if (missing < 1) return null;
    groups = [...left, ...Array(missing).fill(0), ...right];
  } else {
    groups = ipv6Side(address, true);
    if (groups === null || groups.length !== 8) return null;
  }
  return groups.reduce((sum, group) => (sum << 16n) | BigInt(group), 0n);
}

function ipv6Side(text, allowIpv4) {
  if (!text) return [];
  const groups = text.split(":");
  const values = [];
  for (let index = 0; index < groups.length; index += 1) {
    const group = groups[index];
    if (group.includes(".")) {
      if (!allowIpv4 || index !== groups.length - 1) return null;
      const bits = ipv4Bits(group);
      if (bits === null) return null;
      // Division, not >>: JS bitwise ops sign-extend above 2^31.
      values.push(Math.floor(bits / 65536), bits % 65536);
    } else {
      if (!/^[0-9a-fA-F]{1,4}$/.test(group)) return null;
      values.push(parseInt(group, 16));
    }
  }
  return values;
}

function ipv4Bits(address) {
  const parts = address.split(".");
  if (parts.length !== 4) return null;
  // Reject octal-looking leading zeros, as the backend does.
  if (!parts.every((part) => /^(0|[1-9]\d*)$/.test(part) && Number(part) <= 255)) {
    return null;
  }
  return parts.reduce((sum, part) => sum * 256 + Number(part), 0);
}

function formatAddress(bits, width) {
  if (width === 32) {
    return [24n, 16n, 8n, 0n]
      .map((shift) => String((bits >> shift) & 0xffn)).join(".");
  }
  const groups = Array.from({ length: 8 }, (_, i) =>
    Number((bits >> BigInt(112 - 16 * i)) & 0xffffn));
  return formatIpv6(groups);
}

// RFC 5952: lowercase, longest run of two or more zero groups
// compressed to "::" (first such run wins ties).
function formatIpv6(groups) {
  let bestStart = -1;
  let bestLength = 0;
  let index = 0;
  while (index < groups.length) {
    if (groups[index] === 0) {
      let finish = index;
      while (finish < groups.length && groups[finish] === 0) finish += 1;
      if (finish - index > bestLength) {
        bestStart = index;
        bestLength = finish - index;
      }
      index = finish;
    } else {
      index += 1;
    }
  }
  const hex = groups.map((group) => group.toString(16));
  if (bestLength < 2) return hex.join(":");
  return `${hex.slice(0, bestStart).join(":")}::${hex.slice(bestStart + bestLength).join(":")}`;
}

export function ruleSignature(rule) {
  return normalizeRuleStatsKey(rule?.type, rule?.payload);
}

// Map of rule id -> current connection count, from a rule-stats
// response ({available, by_rule: [{rule: "TYPE,payload", type,
// count}]}). Unavailable/malformed stats yield an empty map, which
// hides every badge. Duplicate draft rules share the count of their
// TYPE,payload pair (the controller cannot tell them apart).
// Disabled rules never show hits. When loadedSignatures (Map of
// rule id -> signature captured at the last state load) is given,
// rules added or edited since that load are not yet live, so they
// must not borrow the live rule's connections either.
export function matchRuleStats(rules, stats, loadedSignatures = null) {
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
    if (rule.enabled === false) return;
    const key = normalizeRuleStatsKey(rule.type, rule.payload);
    if (loadedSignatures && loadedSignatures.get(rule.id) !== key) return;
    const count = byKey.get(key);
    if (count) counts.set(rule.id, count);
  });
  return counts;
}

// Shadow badge for one rule from state shadow_warnings. Warnings
// carry rule ids, so the badge stays on its rule across reorders;
// the "#N" is the shadowing rule's current 1-based position, and
// the badge disappears if that rule was deleted. Falls back to
// index matching when ids are absent (older state payloads). When
// the earliest covering rule is an unmanaged line (shadowed_by is
// null and shadowed_by_unmanaged is set) there is no managed "#N"
// to point at, so the badge names the unmanaged rule instead of
// disappearing.
export function shadowBadgeFor(rule, index, rules, warnings) {
  if (!Array.isArray(warnings) || rule.enabled === false) return null;
  const warning = warnings.find((entry) =>
    entry && (entry.id ? entry.id === rule.id : entry.index === index)
  );
  if (!warning) return null;
  if (warning.shadowed_by_unmanaged) {
    return {
      text: "\u26a0 Shadowed by unmanaged rule \u2014 never matches",
      ariaLabel: "Shadowed by unmanaged rule \u2014 never matches",
      title: warning.message ||
        "An unmanaged rule ahead of this one already matches, " +
        "so this rule can never match"
    };
  }
  let shadowedBy = warning.shadowed_by;
  if (warning.shadowed_by_id) {
    const position = (Array.isArray(rules) ? rules : [])
      .findIndex((entry) => entry.id === warning.shadowed_by_id);
    if (position < 0) return null;
    shadowedBy = position;
  }
  if (!Number.isInteger(shadowedBy) || shadowedBy < 0) return null;
  return {
    text: `\u26a0 Shadowed by #${shadowedBy + 1} \u2014 never matches`,
    ariaLabel: `Shadowed by rule #${shadowedBy + 1} \u2014 never matches`,
    title: warning.message || "This rule can never match"
  };
}

// Rule stats count connections open right now, not a cumulative
// hit total; the badge says so in visible text, not only a title.
export function hitBadgeText(count) {
  return count === 1 ? "1 current connection" : `${count} current connections`;
}

// Roving focus inside the Draft menu: arrows wrap, Home/End jump.
export function nextMenuIndex(current, key, count) {
  if (!count) return -1;
  if (key === "Home") return 0;
  if (key === "End") return count - 1;
  if (key === "ArrowDown") return current < 0 ? 0 : (current + 1) % count;
  if (key === "ArrowUp") return current < 0 ? count - 1 : (current - 1 + count) % count;
  return current;
}

// Export/Import live in one "Draft" menu so the toolbar stays a
// single row. Menu button pattern: aria-haspopup/expanded, Esc
// closes and refocuses the button, arrows move between items,
// Tab/outside click closes without stealing focus.
// One document-level outside-click listener for the page lifetime;
// each render only swaps which menu it guards, so rerenders (search
// typing rebuilds the toolbar) never accumulate listeners.
let activeDraftMenu = null;
let draftMenuDocumentClickWired = false;
function ensureDraftMenuDocumentClick() {
  if (draftMenuDocumentClickWired) return;
  draftMenuDocumentClickWired = true;
  document.addEventListener("click", (event) => {
    const active = activeDraftMenu;
    if (!active) return;
    if (!active.wrap.isConnected) {
      activeDraftMenu = null;
      return;
    }
    if (!active.wrap.contains(event.target)) active.close();
  });
}

function wireDraftMenu(toolbar, handlers) {
  const wrap = toolbar.querySelector(".rs-draft-menu-wrap");
  const button = toolbar.querySelector("#rs-draft-menu-button");
  const menu = toolbar.querySelector("#rs-draft-menu");
  const items = [...menu.querySelectorAll('[role="menuitem"]')];
  const isOpen = () => !menu.hidden;
  const close = (refocus = false) => {
    if (!isOpen()) return;
    menu.hidden = true;
    button.setAttribute("aria-expanded", "false");
    if (refocus) button.focus();
  };
  const open = (focusIndex = -1) => {
    menu.hidden = false;
    button.setAttribute("aria-expanded", "true");
    if (focusIndex >= 0) items[focusIndex]?.focus();
  };
  button.addEventListener("click", () => (isOpen() ? close() : open()));
  button.addEventListener("keydown", (event) => {
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      open(nextMenuIndex(-1, event.key, items.length));
    } else if (event.key === "Escape" && isOpen()) {
      event.preventDefault();
      close(true);
    } else if (event.key === "Tab" && isOpen()) {
      close();
    }
  });
  menu.addEventListener("keydown", (event) => {
    const current = items.indexOf(document.activeElement);
    if (event.key === "Escape") {
      event.preventDefault();
      close(true);
    } else if (event.key === "Tab") {
      close();
    } else if (["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)) {
      event.preventDefault();
      items[nextMenuIndex(current, event.key, items.length)]?.focus();
    }
  });
  wrap.addEventListener("focusout", (event) => {
    if (!wrap.contains(event.relatedTarget)) close();
  });
  activeDraftMenu = { wrap, close };
  ensureDraftMenuDocumentClick();
  toolbar.querySelector("#rs-export-draft").addEventListener("click", () => {
    close(true);
    handlers.exportDraft?.();
  });
  const importFile = toolbar.querySelector("#rs-import-file");
  toolbar.querySelector("#rs-import-draft").addEventListener("click", () => {
    close(true);
    importFile.click();
  });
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
    <div class="rs-rule-toolbar-title">
      <h3 id="rs-rules-title">Rules</h3>
      <p class="rs-muted">${state.draft.rules.length} managed rules</p>
    </div>
    <div class="rs-actions rs-rule-toolbar-actions">
      <input id="rs-rule-search" class="rs-rule-search" type="search" placeholder="Search rules" aria-label="Search rules">
      <button id="rs-select-rules" class="cbi-button" type="button" aria-pressed="${selectMode}">${selectMode ? "Done" : "Select"}</button>
      <div class="rs-draft-menu-wrap">
        <button id="rs-draft-menu-button" class="cbi-button" type="button" aria-haspopup="menu" aria-expanded="false" aria-controls="rs-draft-menu">Draft<svg class="rs-menu-chevron" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg></button>
        <div id="rs-draft-menu" class="rs-draft-menu" role="menu" aria-label="Draft actions" hidden>
          <button id="rs-export-draft" class="rs-draft-menu-item" type="button" role="menuitem" tabindex="-1" title="Provider URL credentials and secret fields are redacted; ordinary fields are exported as typed">Export draft</button>
          <button id="rs-import-draft" class="rs-draft-menu-item" type="button" role="menuitem" tabindex="-1">Import draft</button>
        </div>
      </div>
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

  const hitCounts = matchRuleStats(
    state.draft.rules, state.ruleStats, state.loadedRuleSignatures || null
  );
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
  wireDraftMenu(toolbar, handlers);
  const importFile = toolbar.querySelector("#rs-import-file");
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
  const visibleIds = new Set(
    filterRules(state.draft.rules, state.ruleQuery || "").map((rule) => rule.id)
  );
  const hiddenCount = [...selectedIds].filter((id) => !visibleIds.has(id)).length;
  const count = document.createElement("span");
  count.className = "rs-bulk-count";
  count.setAttribute("aria-live", "polite");
  count.textContent = `${selectedIds.size} selected` +
    (hiddenCount ? ` (${hiddenCount} hidden by search)` : "");
  const targetSelect = document.createElement("select");
  targetSelect.dataset.bulkTarget = "";
  targetSelect.setAttribute("aria-label", "Bulk target policy group");
  // The chosen bulk target lives in app state so a re-render (rule
  // toggle, autosave) does not reset it back to the placeholder.
  targetOptions(state.groups, state.bulkTarget || undefined, "Choose target\u2026").forEach((optionModel) => {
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
  targetSelect.addEventListener("change", () =>
    handlers.bulkTargetChanged?.(targetSelect.value));
  const done = document.createElement("button");
  done.type = "button";
  done.className = "cbi-button";
  done.dataset.bulkDone = "";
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
    grip.addEventListener("change", () => handlers.toggleSelected?.(rule.id, "checkbox"));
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
    badge.setAttribute("aria-label", shadow.ariaLabel || shadow.text);
    badge.title = shadow.title;
    badges.appendChild(badge);
  }
  summary.append(type, payload, badges, target);
  // The aria-label replaces the button's text content for screen
  // readers, so badge meaning is folded into it; in select mode the
  // action is Select/Deselect, never Edit.
  const badgeText = [...badges.children]
    .map((badge) => badge.getAttribute("aria-label") || badge.textContent)
    .join(". ");
  const actionLabel = state.selectMode
    ? `${selectedIds.has(rule.id) ? "Deselect" : "Select"} ${ruleAriaLabel(rule)}`
    : `Edit ${ruleAriaLabel(rule)}`;
  summary.setAttribute(
    "aria-label", badgeText ? `${actionLabel}. ${badgeText}` : actionLabel
  );
  summary.addEventListener("click", () => {
    if (state.selectMode) handlers.toggleSelected?.(rule.id, "summary");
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
