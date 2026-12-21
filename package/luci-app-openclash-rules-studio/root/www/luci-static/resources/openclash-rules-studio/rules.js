import { t, tn } from "./i18n.js?v=0.1.1-r23.6";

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
    options.unshift({ value: "", label: t("rules.chooseType"), selected: true, disabled: true });
  } else if (!RULE_TYPES.includes(currentType)) {
    options.push({
      value: currentType,
      label: t("rules.unsupportedType", { type: currentType }),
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
  const placeholderLabel = placeholder || (selected === "" ? t("rules.chooseTarget") : "");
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
    push(selected, t("rules.currentTarget", { target: selected }));
  }
  return options;
}

export function ruleAriaLabel(rule) {
  return t("rules.ruleAria", {
    type: rule.type || t("rules.ruleTypeFallback"),
    payload: rule.payload || t("rules.rulePayloadEmpty"),
    target: rule.target || t("rules.ruleTargetEmpty")
  });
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
  return t("export.redactionNote");
}

export function exportConfirmMessage(byteSize, envelope = null) {
  const info = exportSizeInfo(envelope, byteSize);
  const sizeKb = Math.ceil(info.byteSize / 1024);
  const oversize = info.exceedsImportLimit
    ? t("export.oversizeWarning", {
        sizeKb,
        limitKb: Math.floor(info.importLimitBytes / 1024)
      })
    : "";
  return `${t("export.confirm", { sizeKb })}\n\n${exportRedactionNote()}${oversize}`;
}

export function exportNotice(byteSize, envelope = null) {
  const info = exportSizeInfo(envelope, byteSize);
  if (info.exceedsImportLimit) {
    return {
      level: "warning",
      message: t("export.noticeOversize", {
        sizeKb: Math.ceil(info.byteSize / 1024),
        limitKb: Math.floor(info.importLimitBytes / 1024),
        note: exportRedactionNote()
      })
    };
  }
  return { level: "success", message: t("export.noticeOk", { note: exportRedactionNote() }) };
}

export function batchDeleteConfirmMessage(total, hidden) {
  const base = tn("batch.deleteConfirm", total);
  return hidden > 0 ? base + tn("batch.deleteHidden", hidden) : base;
}

export function batchFeedbackMessage(operation, count, changed) {
  if (!changed) {
    const key = operation.kind === "set-target"
      ? "batch.noChangesTarget"
      : operation.kind === "enable"
        ? "batch.noChangesEnable"
        : "batch.noChangesDisable";
    return {
      level: "warning",
      message: tn(key, count, { target: operation.target })
    };
  }
  const key = {
    "set-target": "batch.setTargetDone",
    enable: "batch.enabledDone",
    disable: "batch.disabledDone",
    delete: "batch.deletedDone"
  }[operation.kind] || "batch.updatedDone";
  return {
    level: "success",
    message: tn(key, count, { target: operation.target })
  };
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
      text: t("badge.shadowedByUnmanaged"),
      ariaLabel: t("badge.shadowedByUnmanagedAria"),
      title: warning.message || t("badge.shadowedByUnmanagedTitle")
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
    text: t("badge.shadowedBy", { index: shadowedBy + 1 }),
    ariaLabel: t("badge.shadowedByAria", { index: shadowedBy + 1 }),
    title: warning.message || t("badge.shadowedByTitle")
  };
}

// Rule stats count connections open right now, not a cumulative
// hit total; the badge says so in visible text, not only a title.
export function hitBadgeText(count) {
  return tn("badge.currentConnections", count);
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
      <h3 id="rs-rules-title"></h3>
      <p class="rs-muted"></p>
    </div>
    <div class="rs-actions rs-rule-toolbar-actions">
      <input id="rs-rule-search" class="rs-rule-search" type="search">
      <button id="rs-select-rules" class="cbi-button" type="button" aria-pressed="${selectMode}"></button>
      <div class="rs-draft-menu-wrap">
        <button id="rs-draft-menu-button" class="cbi-button" type="button" aria-haspopup="menu" aria-expanded="false" aria-controls="rs-draft-menu"><span data-draft-label></span><svg class="rs-menu-chevron" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg></button>
        <div id="rs-draft-menu" class="rs-draft-menu" role="menu" hidden>
          <button id="rs-export-draft" class="rs-draft-menu-item" type="button" role="menuitem" tabindex="-1"></button>
          <button id="rs-import-draft" class="rs-draft-menu-item" type="button" role="menuitem" tabindex="-1"></button>
        </div>
      </div>
      <input id="rs-import-file" type="file" accept="application/json,.json" hidden>
      <button id="rs-add-rule" class="cbi-button cbi-button-apply" type="button"></button>
    </div>
  `;
  // Labels are set via textContent (not interpolated into innerHTML)
  // so translations can never inject markup.
  toolbar.querySelector("#rs-rules-title").textContent = t("rules.title");
  toolbar.querySelector(".rs-rule-toolbar-title .rs-muted").textContent =
    tn("rules.managedCount", state.draft.rules.length);
  const searchBox = toolbar.querySelector("#rs-rule-search");
  searchBox.placeholder = t("rules.search");
  searchBox.setAttribute("aria-label", t("rules.search"));
  toolbar.querySelector("#rs-select-rules").textContent =
    selectMode ? t("common.done") : t("common.select");
  toolbar.querySelector("[data-draft-label]").textContent = t("rules.draft");
  toolbar.querySelector("#rs-draft-menu")
    .setAttribute("aria-label", t("rules.draftActions"));
  const exportButton = toolbar.querySelector("#rs-export-draft");
  exportButton.textContent = t("rules.exportDraft");
  exportButton.title = t("rules.exportTitle");
  toolbar.querySelector("#rs-import-draft").textContent = t("rules.importDraft");
  toolbar.querySelector("#rs-add-rule").textContent = t("rules.addRule");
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
  const columnKeys = {
    On: "rules.columnOn", Type: "rules.columnType",
    Match: "rules.columnMatch", Target: "rules.columnTarget",
    Actions: "rules.columnActions"
  };
  const localizeColumn = (label) =>
    columnKeys[label] ? t(columnKeys[label]) : label;
  const headerCells = [
    "", ...RULE_COLUMNS.slice(0, 4).map(localizeColumn), "",
    ...RULE_COLUMNS.slice(4).map(localizeColumn)
  ];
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
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 6h16M4 12h16M4 18h10"/></svg><p></p>';
    empty.querySelector("p").textContent = t("rules.empty");
    list.appendChild(empty);
  } else if (!visible.size) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.8-3.8"/></svg><p></p>';
    empty.querySelector("p").textContent = t("rules.noMatch");
    list.appendChild(empty);
  }
  root.appendChild(list);
  wireRuleDrag(list, state, handlers);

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
  count.textContent = tn("bulk.selectedCount", selectedIds.size) +
    (hiddenCount ? ` ${t("bulk.hiddenBySearch", { count: hiddenCount })}` : "");
  const targetSelect = document.createElement("select");
  targetSelect.dataset.bulkTarget = "";
  targetSelect.setAttribute("aria-label", t("bulk.targetAria"));
  // The chosen bulk target lives in app state so a re-render (rule
  // toggle, autosave) does not reset it back to the placeholder.
  targetOptions(state.groups, state.bulkTarget || undefined, t("bulk.chooseTarget")).forEach((optionModel) => {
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
  done.textContent = t("common.done");
  done.addEventListener("click", () => handlers.toggleSelectMode?.());
  bar.append(
    count,
    targetSelect,
    button(t("bulk.setTarget"), () => ({ kind: "set-target", target: targetSelect.value })),
    button(t("common.enable"), () => ({ kind: "enable" })),
    button(t("common.disable"), () => ({ kind: "disable" })),
    button(t("common.delete"), () => ({ kind: "delete" })),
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
    grip.setAttribute("aria-label", t("rules.selectRule", { rule: ruleAriaLabel(rule) }));
    grip.addEventListener("change", () => handlers.toggleSelected?.(rule.id, "checkbox"));
    if (grip.checked) row.classList.add("is-selected");
  } else {
    grip = document.createElement("span");
    grip.className = "rs-drag-handle";
    grip.setAttribute("aria-hidden", "true");
    grip.title = t("rules.dragHandleTitle");
    grip.innerHTML = '<svg viewBox="0 0 10 16" fill="currentColor" aria-hidden="true"><circle cx="2.5" cy="2.5" r="1.4"/><circle cx="7.5" cy="2.5" r="1.4"/><circle cx="2.5" cy="8" r="1.4"/><circle cx="7.5" cy="8" r="1.4"/><circle cx="2.5" cy="13.5" r="1.4"/><circle cx="7.5" cy="13.5" r="1.4"/></svg>';
  }
  const order = document.createElement("span");
  order.className = "rs-rule-index";
  order.textContent = String(index + 1);
  const toggle = document.createElement("input");
  toggle.type = "checkbox";
  toggle.className = "rs-switch";
  toggle.checked = rule.enabled !== false;
  toggle.setAttribute("aria-label", t("rules.enableRule", { rule: ruleAriaLabel(rule) }));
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
  target.textContent = rule.target || t("rules.noTarget");
  const badges = document.createElement("span");
  badges.className = "rs-rule-badges";
  const hits = hitCounts.get(rule.id);
  if (hits) {
    const badge = document.createElement("span");
    badge.className = "rs-hit-badge";
    badge.textContent = hitBadgeText(hits);
    badge.title = t("badge.currentConnectionsTitle");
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
    ? t(selectedIds.has(rule.id) ? "rules.deselectRule" : "rules.selectRule",
        { rule: ruleAriaLabel(rule) })
    : t("rules.editRule", { rule: ruleAriaLabel(rule) });
  summary.setAttribute(
    "aria-label", badgeText ? `${actionLabel}. ${badgeText}` : actionLabel
  );
  summary.addEventListener("click", () => {
    if (state.selectMode) handlers.toggleSelected?.(rule.id, "summary");
    else handlers.edit(rule);
  });

  const controls = document.createElement("div");
  controls.className = "rs-row-actions rs-rule-actions";
  controls.appendChild(moveButton("↑", t("rules.moveUp"), index === 0, () => handlers.move(rule.id, index - 1)));
  controls.appendChild(moveButton("↓", t("rules.moveDown"), index === count - 1, () => handlers.move(rule.id, index + 1)));
  controls.appendChild(moveButton("×", t("rules.deleteRule", { rule: ruleAriaLabel(rule) }), false, () => handlers.remove(rule.id)));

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

// --- drag reorder ---------------------------------------------------
//
// Pointer Events on the existing grip handle, so mouse, touch and
// pen share one path (CSS touch-action:none on the handle keeps a
// touch drag from scrolling the page). The drag itself is visual
// only -- transform on the row plus an insertion indicator -- and
// commits exactly one handlers.move() on drop, which is one state
// mutation and one autosave. Esc / pointercancel abort with no
// mutation, as does releasing far outside the list (no clamped
// commit to the first/last slot). Renders requested during the
// drag are queued by the caller (handlers.dragStart/dragEnd +
// createDragRenderGate) so autosave/stats/health arrivals cannot
// replace the list mid-gesture. The arrow buttons remain the
// keyboard path.
//
// Drag is disabled in batch-select mode by construction: the handle
// is replaced by the selection checkbox there, so there is nothing
// to grab (and a drag cannot fight checkbox toggling). It is also
// off while editing is locked (state.editLocked, set by app.js).

// Insertion slot for a pointer Y: 0..rowRects.length, where slot i
// means "before row i" and slot rowRects.length means "after the
// last row". A row's midpoint is the boundary between the slots
// around it. rowRects are {top, height} in the same coordinate
// space as pointerY, in rendered order.
export function dropSlotIndex(rowRects, pointerY) {
  if (!Array.isArray(rowRects) || !rowRects.length) return 0;
  if (!Number.isFinite(pointerY)) return 0;
  for (let index = 0; index < rowRects.length; index += 1) {
    const rect = rowRects[index];
    if (pointerY < rect.top + rect.height / 2) return index;
  }
  return rowRects.length;
}

// Final index for the dragged rule given a drop slot among the
// *visible* rows (search may hide some rules; the drop is anchored
// to the visible neighbour it lands before, or after the last
// visible row). Returns null when the drop would not change the
// order or the inputs do not resolve, so the caller can skip the
// mutation entirely.
export function resolveDropIndex(rules, draggedId, visibleIds, slot) {
  if (!Array.isArray(rules) || !Array.isArray(visibleIds) || !visibleIds.length) {
    return null;
  }
  const fromIndex = rules.findIndex((rule) => rule.id === draggedId);
  if (fromIndex < 0) return null;
  const clampedSlot = Math.max(
    0, Math.min(Math.trunc(Number(slot)) || 0, visibleIds.length)
  );
  const anchorId = clampedSlot < visibleIds.length
    ? visibleIds[clampedSlot]
    : null;
  if (anchorId === draggedId) return null;
  let targetIndex;
  if (anchorId !== null) {
    targetIndex = rules.findIndex((rule) => rule.id === anchorId);
  } else {
    const lastVisible = rules.findIndex(
      (rule) => rule.id === visibleIds[visibleIds.length - 1]
    );
    targetIndex = lastVisible < 0 ? -1 : lastVisible + 1;
  }
  if (targetIndex < 0) return null;
  // Removing the dragged rule first shifts everything after it
  // down one; the returned index is the rule's final position,
  // matching the rule-moved action / reorderItems semantics.
  const finalIndex = targetIndex > fromIndex ? targetIndex - 1 : targetIndex;
  return finalIndex === fromIndex ? null : finalIndex;
}

const DRAG_THRESHOLD_PX = 4;

// Render gate for an active drag. Rebuilding the list mid-drag
// (autosave completion, rule-stats/provider-health arrival, any
// dispatch) replaces the dragged row and kills the gesture, so
// renders requested between begin() and end() are queued instead:
// request() returns false while dragging and remembers that a
// render is owed; end() returns whether the caller must flush one
// render now. State updates themselves are never deferred, only
// the DOM rebuild.
export function createDragRenderGate() {
  let dragging = false;
  let pending = false;
  return {
    begin() {
      dragging = true;
    },
    // True when the caller may render now; false when the render
    // was queued behind the drag.
    request() {
      if (!dragging) return true;
      pending = true;
      return false;
    },
    // Ends the drag; true when a queued render must flush.
    end() {
      dragging = false;
      const flush = pending;
      pending = false;
      return flush;
    },
    isDragging() {
      return dragging;
    },
    hasPending() {
      return pending;
    }
  };
}

// How far past the list a pointer may stray before the drop counts
// as "outside" and cancels instead of clamping to the first/last
// slot. The margins are deliberately small and reachable: the
// handle sits at the far left of a (on touch, full-width) list, so
// a large sideways margin puts the cancel boundary off-screen,
// while cancelling on horizontal *travel* from the grab point
// falsely cancels a desktop drop whose pointer merely drifted
// right across the row. Cancel is therefore purely positional --
// outside the list bounds on any side -- plus an explicit
// on-screen cancel zone shown while dragging (see wireRuleDrag),
// so touch always has a reachable target. The larger vertical
// margin keeps edge auto-scroll usable while still cancelling a
// release far above the first row or below the last.
export const DRAG_CANCEL_MARGIN_X_PX = 16;
export const DRAG_CANCEL_MARGIN_Y_PX = 64;
// The sideways cancel boundary never sits closer than this to the
// viewport edge: on a full-width list the raw margin would push it
// off-screen (or into the OS edge-gesture strip), making the
// leftward cancel unreachable from the far-left handle.
export const DRAG_CANCEL_VIEWPORT_INSET_PX = 12;

// Drop zone in client coordinates for a list rect plus the first
// and last row offsets within it. A pointer outside the zone
// cancels the drag on release (no clamped commit). viewportWidth
// (window.innerWidth) clamps the sideways boundaries inside the
// reachable screen area; omit it for the raw margins.
export function dropZoneFor(listRect, firstRowTop, lastRowBottom, viewportWidth) {
  let left = listRect.left - DRAG_CANCEL_MARGIN_X_PX;
  let right = listRect.right + DRAG_CANCEL_MARGIN_X_PX;
  if (Number.isFinite(viewportWidth) && viewportWidth > 0) {
    left = Math.max(left, DRAG_CANCEL_VIEWPORT_INSET_PX);
    right = Math.min(
      right, viewportWidth - DRAG_CANCEL_VIEWPORT_INSET_PX
    );
    // A viewport too narrow for the inset keeps the raw margins
    // rather than inverting the zone.
    if (left >= right) {
      left = listRect.left - DRAG_CANCEL_MARGIN_X_PX;
      right = listRect.right + DRAG_CANCEL_MARGIN_X_PX;
    }
  }
  return {
    left,
    right,
    top: listRect.top + firstRowTop - DRAG_CANCEL_MARGIN_Y_PX,
    bottom: listRect.top + lastRowBottom + DRAG_CANCEL_MARGIN_Y_PX
  };
}

export function isOutsideDropZone(clientX, clientY, zone) {
  if (!zone || !Number.isFinite(clientX) || !Number.isFinite(clientY)) {
    return true;
  }
  return clientX < zone.left || clientX > zone.right ||
    clientY < zone.top || clientY > zone.bottom;
}

// Explicit cancel affordance: while a drag is active a fixed
// "release here to cancel" pill is shown; releasing with the
// pointer inside its rect cancels, wherever the list bounds are.
export function isInDragCancelZone(clientX, clientY, rect) {
  if (!rect || !Number.isFinite(clientX) || !Number.isFinite(clientY)) {
    return false;
  }
  return clientX >= rect.left && clientX <= rect.right &&
    clientY >= rect.top && clientY <= rect.bottom;
}

// Drag activation is by travel distance in any direction, so a
// purely horizontal drag (the sideways cancel gesture) activates
// and shows the cancel state instead of doing nothing.
export function isDragActivated(deltaX, deltaY) {
  return Number.isFinite(deltaX) && Number.isFinite(deltaY) &&
    Math.hypot(deltaX, deltaY) >= DRAG_THRESHOLD_PX;
}

// Resolve a drop against the *current* draft, not the render-time
// closure the drag started from: the draft can be replaced under
// an active drag (async load/import landing while renders are
// queued), and applying a slot computed against the old order to
// the new draft would move the wrong rule and autosave it.
// snapshotIds is the full ordered id list captured at pointerdown.
// Any change to the ordered ids (rule added/removed/reordered, or
// the dragged rule gone) aborts the drop; an unchanged order
// recomputes the final index from the current rules. Returns
// {status: "move", index} | {status: "noop"} | {status: "abort"}.
export function resolveCurrentDrop(
  snapshotIds, currentRules, draggedId, visibleIds, slot
) {
  if (!Array.isArray(snapshotIds) || !Array.isArray(currentRules)) {
    return { status: "abort" };
  }
  const currentIds = currentRules.map((rule) => rule?.id);
  if (currentIds.length !== snapshotIds.length ||
      currentIds.some((id, index) => id !== snapshotIds[index]) ||
      !currentIds.includes(draggedId)) {
    return { status: "abort" };
  }
  const index = resolveDropIndex(currentRules, draggedId, visibleIds, slot);
  return index === null ? { status: "noop" } : { status: "move", index };
}

// Notice to show when an active drag is cancelled. A notice that
// arrived during the drag (its render was queued behind the gate,
// e.g. an autosave error) has not been seen yet, so the cancel
// message must not overwrite it: both are shown, at the arrived
// notice's level. A notice already on screen at drag start, or
// one cleared during the drag, leaves the plain cancel warning.
export function resolveDragCancelNotice(
  currentNotice, noticeAtDragStart, cancelMessage
) {
  if (currentNotice && currentNotice !== noticeAtDragStart &&
      currentNotice.message) {
    return {
      ...currentNotice,
      message: `${currentNotice.message} ${cancelMessage}`
    };
  }
  return { level: "warning", message: cancelMessage };
}

function wireRuleDrag(list, state, handlers) {
  if (state.selectMode || state.editLocked ||
      typeof handlers.move !== "function") {
    return;
  }
  let session = null;

  // Rules as they are right now. The render-time `state` closure
  // goes stale when the draft is replaced under an active drag
  // (renders queue, state does not), so drop resolution reads the
  // caller's current rules when it provides them.
  const currentRules = () => {
    const rules = handlers.currentRules?.();
    return Array.isArray(rules) ? rules : state.draft.rules;
  };

  // commit=true is a pointerup drop; anything else (Esc, pointer
  // cancel, window blur, capture loss, release outside the list
  // or on the cancel zone, draft changed under the drag) cancels
  // with no mutation. handlers.dragStart/dragEnd bracket the
  // whole gesture (from pointerdown, so a re-render between press
  // and the drag threshold cannot kill it either): the caller
  // queues renders while dragging and flushes on dragEnd.
  // dragEnd(true) means an active drag was cancelled, so the
  // caller can tell the user the order did not change; a plain
  // click on the handle (never active) reports no cancellation,
  // and neither does a no-op drop back onto the original slot.
  const finish = (commit) => {
    if (!session) return;
    const {
      row, handle, indicator, cancelZone, id, visibleIds,
      snapshotIds, slot, active, outside
    } = session;
    session = null;
    handle.removeEventListener("pointermove", onPointerMove);
    handle.removeEventListener("pointerup", onPointerUp);
    handle.removeEventListener("pointercancel", onPointerCancel);
    handle.removeEventListener("lostpointercapture", onPointerCancel);
    document.removeEventListener("pointerup", onPointerUp);
    document.removeEventListener("pointercancel", onPointerCancel);
    document.removeEventListener("keydown", onKeyDown, true);
    window.removeEventListener("blur", onWindowBlur);
    row.classList.remove("is-dragging", "is-drag-cancel");
    row.style.transform = "";
    list.classList.remove("rs-drag-active");
    indicator?.remove();
    cancelZone?.remove();
    let dropped = false;
    if (commit && active && !outside && slot !== null &&
        row.isConnected) {
      const resolution = resolveCurrentDrop(
        snapshotIds, currentRules(), id, visibleIds, slot
      );
      if (resolution.status === "move") {
        handlers.move(id, resolution.index);
        dropped = true;
      } else if (resolution.status === "noop") {
        dropped = true;
      }
      // "abort": the draft changed under the drag; dropped stays
      // false so dragEnd reports the cancellation.
    }
    handlers.dragEnd?.(Boolean(active && !dropped));
  };

  // Recompute activation/outside/slot from one pointer position.
  // Shared by pointermove and pointerup: the release coordinates
  // decide the drop, never the last move's -- a fast flick out of
  // the list (or onto the cancel zone) with no intervening move
  // event must cancel, and a flick back in must commit at the
  // release slot. autoScroll is move-only; scrolling on release
  // would shift the geometry under the deciding coordinates.
  const updateDrag = (event, autoScroll) => {
    if (!session || event.pointerId !== session.pointerId) return;
    if (!session.row.isConnected) {
      // The row left the document despite the render gate (e.g. a
      // dialog replaced the workspace): abort cleanly instead of
      // committing against stale geometry.
      finish(false);
      return;
    }
    const dx = event.clientX - session.startX;
    // Include page scroll since pointerdown so the row stays under
    // the pointer while edge auto-scroll moves the page.
    const dy = event.clientY - session.startY +
      (window.scrollY - session.startScrollY);
    if (!session.active) {
      if (!isDragActivated(dx, dy)) return;
      session.active = true;
      session.row.classList.add("is-dragging");
      list.classList.add("rs-drag-active");
      session.indicator = document.createElement("div");
      session.indicator.className = "rs-drop-indicator";
      session.indicator.setAttribute("aria-hidden", "true");
      list.appendChild(session.indicator);
      // Explicit cancel target, fixed on screen while dragging so
      // touch can always reach it (the list bounds may be at the
      // screen edge). pointer-events:none in CSS; the geometry
      // check below is what arms it.
      session.cancelZone = document.createElement("div");
      session.cancelZone.className = "rs-drag-cancel-zone";
      session.cancelZone.setAttribute("aria-hidden", "true");
      session.cancelZone.textContent = t("rules.dragCancelZone");
      list.appendChild(session.cancelZone);
      // offsetTop is layout position (transform does not affect
      // it), relative to the list, which is position:relative.
      session.rects = session.rows.map((row) => ({
        top: row.offsetTop,
        height: row.offsetHeight
      }));
    }
    event.preventDefault();
    // Edge auto-scroll so long lists can be dragged past the fold;
    // geometry below is recomputed from the live list rect, so the
    // slot stays correct while the page moves under the pointer.
    if (autoScroll) {
      if (event.clientY < 56) window.scrollBy(0, -14);
      else if (event.clientY > window.innerHeight - 56) {
        window.scrollBy(0, 14);
      }
    }
    // Follow the pointer sideways a little too (clamped, so a
    // long horizontal drag reads as movement without the row
    // leaving the list visually).
    const visualDx = Math.max(-64, Math.min(64, dx));
    session.row.style.transform =
      `translate(${visualDx}px, ${dy}px)`;
    const listRect = list.getBoundingClientRect();
    const rects = session.rects;
    // Outside the list bounds (any side, reachable margins) or on
    // the cancel zone the drop cancels: hide the indicator and
    // fade the row so the cancel state is visible before the
    // release, and clear the slot so nothing can clamp-commit.
    // Horizontal travel alone never cancels, so a desktop pointer
    // drifting right across the row still drops normally.
    const zone = dropZoneFor(
      listRect,
      rects[0].top,
      rects[rects.length - 1].top + rects[rects.length - 1].height,
      window.innerWidth
    );
    session.outside = isOutsideDropZone(event.clientX, event.clientY, zone) ||
      isInDragCancelZone(
        event.clientX, event.clientY,
        session.cancelZone?.getBoundingClientRect()
      );
    session.row.classList.toggle("is-drag-cancel", session.outside);
    session.indicator.classList.toggle("is-cancel", session.outside);
    session.cancelZone?.classList.toggle("is-armed", session.outside);
    if (session.outside) {
      session.slot = null;
      return;
    }
    const yInList = event.clientY - listRect.top;
    const slot = dropSlotIndex(rects, yInList);
    session.slot = slot;
    const boundary = slot < rects.length
      ? rects[slot].top
      : rects[rects.length - 1].top + rects[rects.length - 1].height;
    // Centre the 2px indicator in the inter-row gap.
    const offset = slot === 0 ? -3 : slot === rects.length ? 2 : -4;
    session.indicator.style.top = `${boundary + offset}px`;
    const noop = resolveCurrentDrop(
      session.snapshotIds, currentRules(), session.id,
      session.visibleIds, slot
    ).status !== "move";
    session.indicator.classList.toggle("is-noop", noop);
  };
  const onPointerMove = (event) => updateDrag(event, true);
  const onPointerUp = (event) => {
    if (!session || event.pointerId !== session.pointerId) return;
    // Decide from the release coordinates, not the last move.
    updateDrag(event, false);
    if (session) finish(true);
  };
  const onPointerCancel = (event) => {
    if (session && event.pointerId === session.pointerId) finish(false);
  };
  const onWindowBlur = () => finish(false);
  const onKeyDown = (event) => {
    if (event.key === "Escape" && session) {
      event.preventDefault();
      event.stopPropagation();
      finish(false);
    }
  };

  list.addEventListener("pointerdown", (event) => {
    if (session || event.isPrimary === false) return;
    if (event.pointerType === "mouse" && event.button !== 0) return;
    const handle = event.target.closest?.(".rs-drag-handle");
    if (!handle || !list.contains(handle)) return;
    const row = handle.closest("[data-rule-id]");
    if (!row) return;
    const rows = [...list.querySelectorAll("[data-rule-id]")];
    const visibleIds = rows.map((entry) => entry.dataset.ruleId);
    // Snapshot the current draft order the drop will be validated
    // against. If the rendered rows already disagree with the
    // current draft (stale DOM), do not start a drag whose slot
    // geometry cannot map onto it.
    const snapshotIds = currentRules().map((rule) => rule?.id);
    const snapshotSet = new Set(snapshotIds);
    if (!snapshotSet.has(row.dataset.ruleId) ||
        visibleIds.some((id) => !snapshotSet.has(id))) {
      return;
    }
    session = {
      id: row.dataset.ruleId,
      row,
      rows,
      visibleIds,
      snapshotIds,
      handle,
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      startScrollY: window.scrollY,
      active: false,
      outside: false,
      slot: null,
      rects: null,
      indicator: null,
      cancelZone: null
    };
    event.preventDefault();
    // Queue renders from the press, not the threshold: a rebuild
    // in between would replace the row under the pointer.
    handlers.dragStart?.();
    try {
      handle.setPointerCapture(event.pointerId);
    } catch {
      // Capture is an optimisation; move/up still land on the
      // handle while the pointer stays over the row, and the
      // document-level up/cancel listeners below catch a release
      // outside it.
    }
    handle.addEventListener("pointermove", onPointerMove);
    handle.addEventListener("pointerup", onPointerUp);
    handle.addEventListener("pointercancel", onPointerCancel);
    handle.addEventListener("lostpointercapture", onPointerCancel);
    document.addEventListener("pointerup", onPointerUp);
    document.addEventListener("pointercancel", onPointerCancel);
    document.addEventListener("keydown", onKeyDown, true);
    window.addEventListener("blur", onWindowBlur);
  });
}
