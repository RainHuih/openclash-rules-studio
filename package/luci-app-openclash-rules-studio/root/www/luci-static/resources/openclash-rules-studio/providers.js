import { t, tn } from "./i18n.js?v=0.1.1-r23.5";

export const PROVIDER_FORMATS = ["yaml", "text", "mrs"];
export const PROVIDER_TYPES = ["http", "file", "inline"];
export const PROVIDER_BEHAVIORS = ["classical", "domain", "ipcidr"];
export const PROVIDER_COLUMNS = Object.freeze([
  "Name", "Type", "Source", "Behavior", "Interval", "Actions"
]);
// PROVIDER_COLUMNS stays the stable English contract; the header
// renders through these keys.
const PROVIDER_COLUMN_KEYS = Object.freeze({
  Name: "provider.columnName",
  Type: "provider.columnType",
  Source: "provider.columnSource",
  Behavior: "provider.columnBehavior",
  Interval: "provider.columnInterval",
  Actions: "provider.columnActions"
});

// Options for the provider dialog type/behavior selects. An unknown
// current value is preserved as a selected "(current)" option (same
// rule as format/proxy) so editing an unrelated field never silently
// rewrites it to the first hardcoded option.
export function providerChoiceOptions(values, current) {
  const options = values.map((value) => ({
    value,
    label: value,
    selected: value === current
  }));
  if (current && !values.includes(current)) {
    options.push({
      value: current,
      label: t("provider.currentOption", { value: current }),
      selected: true
    });
  } else if (!current && options.length) {
    options[0].selected = true;
  }
  return options;
}

export function providerTypeOptions(current) {
  return providerChoiceOptions(PROVIDER_TYPES, current);
}

export function providerBehaviorOptions(current) {
  return providerChoiceOptions(PROVIDER_BEHAVIORS, current);
}

// Options for the provider dialog format select. The provider's current
// format is always present (even if unknown) so editing never rewrites it;
// new providers default to yaml.
export function providerFormatOptions(current) {
  const formats = [...PROVIDER_FORMATS];
  if (current && !formats.includes(current)) formats.push(current);
  const selected = current || "yaml";
  return formats.map((value) => ({ value, selected: value === selected }));
}

// Build provider-edited / provider-added changes from dialog field values.
// `existing` is the provider being edited, or null when creating one.
// An interval of 0 is meaningful (no auto update) and is preserved.
// If the URL field differs from the value the dialog opened with, the edit
// is explicit (including clearing it or dropping a token query), so
// url_redacted is cleared to stop the backend restoring the old secret;
// an untouched URL keeps its original url_redacted value.
export function providerChangesFromForm(values = {}, existing = null) {
  const interval = Number(values.interval);
  const changes = {
    name: String(values.name || "").trim(),
    type: values.type,
    behavior: values.behavior,
    format: values.format || existing?.format || "yaml",
    interval: Number.isFinite(interval) ? interval : 0,
    proxy: String(values.proxy || "").trim()
  };
  const endpoint = String(values.url || "").trim();
  // Fields that do not apply to the chosen type are nulled so the
  // state layer deletes them: switching http -> file must not leave a
  // stale url (or inline payload) in the rendered config, and vice
  // versa. An unknown preserved type keeps its fields untouched.
  if (changes.type === "file") {
    changes.path = endpoint;
    changes.url = null;
    changes.payload = null;
  } else if (changes.type === "inline") {
    changes.url = null;
    changes.path = null;
    changes.payload = existing?.type === "inline" && Array.isArray(existing.payload)
      ? existing.payload
      : [];
  } else if (changes.type === "http") {
    changes.url = endpoint;
    changes.path = null;
    changes.payload = null;
  } else {
    changes.url = endpoint;
  }

  if (existing) {
    const original = existing.type === "file" ? existing.path || "" : existing.url || "";
    if (endpoint !== String(original).trim() || changes.type !== existing.type) {
      changes.url_redacted = false;
    } else if (existing.url_redacted !== undefined) {
      changes.url_redacted = existing.url_redacted;
    }
  }
  return changes;
}

export function maskProviderUrl(value) {
  try {
    const parsed = new URL(value);
    parsed.username = "";
    parsed.password = "";
    parsed.search = "";
    parsed.hash = "";
    return parsed.toString();
  } catch {
    return t("provider.invalidUrl");
  }
}

function safePathName(value) {
  const normalized = String(value || "")
    .trim()
    .replace(/[^A-Za-z0-9._-]+/g, "-")
    .replace(/^[._-]+|[._-]+$/g, "")
    .slice(0, 80);
  return normalized || "list";
}

export function buildRuleListPath(name, format = "yaml") {
  const extension = format === "mrs" ? "mrs" : format === "text" ? "txt" : "yaml";
  return `./rule_provider/${safePathName(name)}.${extension}`;
}

export function inspectRuleListUrl(value) {
  let parsed;
  try {
    parsed = new URL(String(value || "").trim());
  } catch {
    return { valid: false, error: t("provider.urlInvalid") };
  }
  if (!["http:", "https:"].includes(parsed.protocol)) {
    return { valid: false, error: t("provider.urlProtocol") };
  }

  const segment = parsed.pathname.split("/").filter(Boolean).pop() || "";
  let decoded = segment;
  try {
    decoded = decodeURIComponent(segment);
  } catch {
    return { valid: false, error: t("provider.urlFilename") };
  }
  const format = /\.mrs$/i.test(decoded)
    ? "mrs"
    : /\.(txt|list)$/i.test(decoded)
      ? "text"
      : "yaml";
  const name = decoded.replace(/\.(ya?ml|mrs|txt|list)$/i, "").trim() || parsed.hostname.split(".")[0] || "list";
  return {
    valid: true,
    url: parsed.toString(),
    name,
    safeName: safePathName(name),
    format,
    path: buildRuleListPath(name, format)
  };
}

function normalizedProviderUrl(value) {
  try {
    const parsed = new URL(value);
    parsed.hash = "";
    return parsed.toString();
  } catch {
    return String(value || "");
  }
}

export function findRuleListConflict(candidate, existing = [], excludeId = null) {
  const name = String(candidate.name || "").trim().toLowerCase();
  const path = String(candidate.path || "").trim().replace(/^\.\//, "");
  const url = candidate.url ? normalizedProviderUrl(candidate.url) : "";

  for (const provider of existing) {
    if (!provider || (excludeId && provider.id === excludeId)) continue;
    if (name && String(provider.name || "").trim().toLowerCase() === name) {
      return {
        code: "duplicate_name",
        message: t("provider.duplicateName", { name: candidate.name })
      };
    }
    if (path && String(provider.path || "").trim().replace(/^\.\//, "") === path) {
      return { code: "duplicate_path", message: t("provider.duplicatePath") };
    }
    if (url && provider.url && normalizedProviderUrl(provider.url) === url) {
      return { code: "duplicate_url", message: t("provider.duplicateUrl") };
    }
  }
  return null;
}

export function resolveRulePosition(rules, position = {}) {
  if (position.mode === "bottom") {
    return { index: rules.length, fallback: false };
  }
  if (position.mode === "before") {
    const index = rules.findIndex((rule) => rule.id === position.beforeId);
    if (index >= 0) return { index, fallback: false };
    return { index: 0, fallback: true };
  }
  return { index: 0, fallback: false };
}

export function insertRulePosition(rules, position) {
  return resolveRulePosition(rules, position).index;
}

// --- provider health (local cache freshness from the backend) ---

export function formatRelativeTime(iso, nowMs = Date.now()) {
  const then = Date.parse(iso || "");
  if (!Number.isFinite(then)) return "";
  const seconds = Math.max(0, Math.floor((nowMs - then) / 1000));
  if (seconds < 60) return t("provider.justNow");
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return t("provider.minutesAgo", { count: minutes });
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return t("provider.hoursAgo", { count: hours });
  const days = Math.floor(hours / 24);
  return t("provider.daysAgo", { count: days });
}

// One health line per provider: {text, stale} or null when there is
// no health row (endpoint unavailable -> line hidden, like badges).
export function providerHealthLine(health, nowMs = Date.now()) {
  if (!health) return null;
  const parts = [];
  if (health.updated_at) {
    parts.push(t("provider.updatedAgo", {
      time: formatRelativeTime(health.updated_at, nowMs)
    }));
  } else if (health.stale) {
    parts.push(t("provider.notDownloaded"));
  }
  if (health.entries !== null && health.entries !== undefined) {
    // A truncated scan counted only part of the file: the count is
    // a lower bound, shown with "+" instead of as an exact total.
    const suffix = health.truncated ? "+" : "";
    parts.push(
      health.entries === 1 && !health.truncated
        ? tn("provider.entriesCount", 1)
        : t("provider.entriesCount.other", {
            count: health.entries, suffix
          })
    );
  } else if (health.truncated) {
    parts.push(t("provider.entryCountUnavailable"));
  }
  if (health.stale) parts.push(t("provider.stale"));
  if (!parts.length) return null;
  return { text: parts.join(" \u00b7 "), stale: Boolean(health.stale) };
}

export function providerHealthByName(rows) {
  const byName = new Map();
  (Array.isArray(rows) ? rows : []).forEach((row) => {
    if (row?.name) byName.set(row.name, row);
  });
  return byName;
}

// Refresh state for one provider. `refreshingProviders` is the set of
// provider names currently being refreshed (ids are also accepted, as
// are an array, a Map, or a plain {name: true} object, so callers do
// not have to convert their bookkeeping shape for the renderer).
export function isProviderRefreshing(provider, refreshingProviders) {
  if (!refreshingProviders) return false;
  const keys = typeof provider === "string"
    ? [provider]
    : [provider?.name, provider?.id].filter(
        (key) => key !== null && key !== undefined && key !== "");
  if (!keys.length) return false;
  if (typeof refreshingProviders.has === "function") {
    return keys.some((key) => refreshingProviders.has(key));
  }
  if (Array.isArray(refreshingProviders)) {
    return keys.some((key) => refreshingProviders.includes(key));
  }
  if (typeof refreshingProviders === "object") {
    return keys.some((key) => Boolean(refreshingProviders[key]));
  }
  return false;
}

// --- refresh gate: draft vs live ------------------------------------
//
// Refresh reloads the provider as the core knows it (the live
// config), so it is only meaningful when the draft provider is
// exactly the live one. A provider added or changed in the draft
// has no live counterpart to refresh -- refreshing would silently
// reload the old definition (or fail for a new name) while looking
// like it refreshed the edited one.
//
// The frontend state carries no live provider list, so the caller
// snapshots a baseline (liveProviderSignatures) whenever a load
// returns the live config and passes it back in. A null baseline
// means "unknown" (page loaded with a saved draft): every provider
// is gated until apply/discard reloads the live config. Omitting
// the baseline entirely (legacy callers) keeps Refresh enabled.

// Type-tagged stable encoding for the signature. Plain
// JSON.stringify is not injective: NaN/Infinity/-Infinity all
// serialize as null (extra: {a: NaN} collided with
// {a: Infinity} and {a: null}), undefined array entries become
// null, and -0 becomes 0. Tagging every node with its type
// keeps those distinct -- and distinct from a real object that
// merely looks like a tag, since real objects get the
// "object" tag too. Keys are sorted so field order is free.
function stableValue(value) {
  if (value === null) return ["null"];
  if (value === undefined) return ["undefined"];
  if (Array.isArray(value)) return ["array", value.map(stableValue)];
  switch (typeof value) {
    case "string":
      return ["string", value];
    case "number":
      if (Number.isNaN(value)) return ["number", "NaN"];
      if (value === Infinity) return ["number", "Infinity"];
      if (value === -Infinity) return ["number", "-Infinity"];
      if (Object.is(value, -0)) return ["number", "-0"];
      return ["number", value];
    case "boolean":
      return ["boolean", value];
    case "bigint":
      return ["bigint", String(value)];
    case "object":
      return ["object", Object.keys(value).sort().map(
        (key) => [key, stableValue(value[key])]
      )];
    default: // function/symbol: not JSON-representable, tag anyway
      return [typeof value, String(value)];
  }
}

// A plain decimal numeric string ("86400", "86400.0", "8.64e4"):
// the only string form interval normalization may read as a
// number. No surrounding whitespace, sign-plus, hex or
// "Infinity"/"NaN" spellings -- those stay raw strings and
// gate against any live value instead of colliding with it.
const NUMERIC_STRING = /^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/;

// Comparable fingerprint of a provider definition. The draft-local
// id is excluded (a deleted-then-re-added identical provider is
// still the live one); empty payload/extra and a false
// url_redacted normalize away, a valid numeric interval compares
// numerically, and a missing format means the dialog default
// (yaml), so saving an untouched provider through the dialog
// does not gate it.
//
// Sparse live fields normalize to the dialog's explicit empties:
// a provider parsed from the live config may omit interval/proxy
// entirely, while saving it untouched through the dialog writes
// interval 0 / proxy "" -- the same definition (no auto-update,
// no download proxy), so both forms drop out of the signature.
// Interval missing/null/""/0/"0" and empty (or whitespace-only)
// url/path/proxy likewise drop (the dialog nulls the field that
// does not apply to the type).
//
// Everything else is kept RAW, never trimmed or coerced: the
// name is the identity the refresh request sends verbatim, and
// a proxy of " Group " is not the live "Group" -- trimming
// url/path/proxy used to collide them and enable Refresh for
// a changed definition. Likewise interval only normalizes for
// valid numerics (86400 == "86400"); junk strings ("junkA" vs
// "junkB" both used to become NaN -> JSON null and collide),
// booleans, arrays and non-finite numbers keep their exact
// typed encoding via stableValue, so any of them gates.
export function providerSignature(provider) {
  if (!provider || typeof provider !== "object") return "";
  const { id, ...rest } = provider;
  const normalized = { ...rest };
  if (normalized.format === undefined || normalized.format === null ||
      normalized.format === "") {
    normalized.format = "yaml";
  }
  if (Array.isArray(normalized.payload) && !normalized.payload.length) {
    delete normalized.payload;
  }
  // (An empty array counts too: drafts saved through the old
  // Lua JSON round-trip carry extra as [] instead of {}.)
  if (normalized.extra && typeof normalized.extra === "object" &&
      !Object.keys(normalized.extra).length) {
    delete normalized.extra;
  }
  if (normalized.url_redacted === false) delete normalized.url_redacted;
  const interval = normalized.interval;
  if (interval === undefined || interval === null || interval === "") {
    delete normalized.interval;
  } else if (typeof interval === "number") {
    // NaN/Infinity are not 0: they stay and encode distinctly.
    if (interval === 0) delete normalized.interval;
  } else if (typeof interval === "string" && NUMERIC_STRING.test(interval)) {
    const numeric = Number(interval);
    if (numeric === 0) {
      delete normalized.interval;
    } else if (Number.isFinite(numeric)) {
      normalized.interval = numeric;
    }
    // Overflow ("1e999" -> Infinity) keeps the raw string, so
    // it collides with neither Infinity nor other overflows.
  }
  // Any other interval (junk string, boolean, array, object)
  // is kept exactly as-is for stableValue to encode.
  ["url", "path", "proxy"].forEach((key) => {
    const value = normalized[key];
    if (typeof value === "string" && value.trim() === "") {
      delete normalized[key];
    }
    // Non-empty strings keep their raw whitespace; non-strings
    // keep their type. Neither is trimmed or coerced.
  });
  Object.keys(normalized).forEach((key) => {
    if (normalized[key] === undefined || normalized[key] === null) {
      delete normalized[key];
    }
  });
  return JSON.stringify(stableValue(normalized));
}

// Baseline snapshot: provider name -> signature for a live
// provider list. Names key the map verbatim (no trim -- see
// providerSignature). Duplicate names keep the first (names are
// unique in a valid draft; the reducer rejects duplicates).
export function liveProviderSignatures(providers) {
  const signatures = new Map();
  (Array.isArray(providers) ? providers : []).forEach((provider) => {
    const name = typeof provider?.name === "string" ? provider.name : "";
    if (name && !signatures.has(name)) {
      signatures.set(name, providerSignature(provider));
    }
  });
  return signatures;
}

// Whether Refresh may run for a draft provider against a baseline
// (Map from liveProviderSignatures, or null/undefined for unknown).
// Returns {enabled, reason, hint}: reason is "live" (applied and
// unchanged), "new" (not in live), "changed" (differs from live),
// or "unknown" (no baseline). hint is the user-facing explanation
// for a disabled button ("" when enabled).
export function providerRefreshState(provider, baseline) {
  if (!baseline || typeof baseline.get !== "function") {
    return {
      enabled: false,
      reason: "unknown",
      hint: t("provider.refreshUnknownHint")
    };
  }
  // Exact name, no trim: refresh sends this name verbatim, so a
  // whitespace-padded draft name must not match the live provider.
  const name = typeof provider?.name === "string" ? provider.name : "";
  if (!name || !baseline.has(name)) {
    return {
      enabled: false,
      reason: "new",
      hint: t("provider.refreshNewHint")
    };
  }
  if (baseline.get(name) !== providerSignature(provider)) {
    return {
      enabled: false,
      reason: "changed",
      hint: t("provider.refreshChangedHint")
    };
  }
  return { enabled: true, reason: "live", hint: "" };
}

function resolveRefreshing(provider, options) {
  if (options === true) return true;
  if (!options || typeof options !== "object") return false;
  if (typeof options.has === "function" || Array.isArray(options)) {
    return isProviderRefreshing(provider, options);
  }
  if (options.refreshing) return true;
  return isProviderRefreshing(provider, options.refreshingProviders);
}

// The per-row Refresh button. It lives in the Actions cell that
// renderProvider emits; the workspace appends Test/Edit/Delete into
// that same cell, so the row keeps one cell per PROVIDER_COLUMNS
// entry. Wiring options for the caller (pick ONE, not both, or a
// click would refresh twice):
//   * pass handlers.refreshProvider(provider, provider.name) to
//     renderProvidersWorkspace -- it is attached here, or
//   * delegate clicks on [data-action="refresh-provider"] and read
//     the provider name from data-name.
export function renderProviderRefreshButton(provider, options = {}) {
  const refreshing = resolveRefreshing(provider, options);
  // options.refreshGate ({enabled, hint} from providerRefreshState)
  // disables the button for draft-new/changed providers, with the
  // reason as title, aria-label suffix, and a visible hint (title
  // alone is invisible on touch).
  const gate = options && typeof options === "object"
    ? options.refreshGate
    : null;
  const gated = Boolean(gate && !gate.enabled);
  const disabled = refreshing || gated;
  const name = provider?.name || "";
  const label = refreshing ? t("provider.refreshing") : t("provider.refresh");
  const spinner = refreshing
    ? '<span class="rs-spinner" aria-hidden="true"></span>'
    : "";
  const aria = name
    ? t("provider.refreshAria", { name })
    : t("provider.refreshProviderAria");
  const hint = gated
    ? `<span class="rs-provider-refresh-hint">${escapeHtml(t("provider.refreshApplyFirst"))}</span>`
    : "";
  return `<button class="cbi-button rs-provider-refresh${refreshing ? " is-refreshing" : ""}" type="button" data-action="refresh-provider" data-name="${escapeHtml(name)}"${disabled ? " disabled" : ""}${refreshing ? ' aria-busy="true" data-refreshing="true"' : ""}${gated ? ` data-refresh-gated="true" title="${escapeHtml(gate.hint || "")}"` : ""} aria-label="${escapeHtml(gated && gate.hint ? `${aria} — ${gate.hint}` : aria)}">${spinner}${label}</button>${hint}`;
}

// Backward compatible: renderProvider(provider) and
// renderProvider(provider, health) render as before, plus the
// Refresh button. The optional third argument carries refresh
// state: a Set/array of refreshing provider names, or
// {refreshingProviders} / {refreshing: true} for this row.
export function renderProvider(provider, health = null, options = {}) {
  // One cell per PROVIDER_COLUMNS entry so rows align under the
  // header; the workspace appends its Test/Edit/Delete buttons into
  // the Actions cell emitted here, after the Refresh button.
  // Health rides as a muted subtitle inside the Source cell instead
  // of its own full-width grid row, so the card stays one compact
  // row with every other cell vertically centered against it.
  const source = provider.type === "http"
    ? maskProviderUrl(provider.url || "")
    : provider.path || t("provider.localInline");
  const update = provider.interval
    ? `${provider.interval}s`
    : t("provider.noAutoUpdate");
  const healthLine = health
    ? `<span class="rs-provider-health${health.stale ? " is-stale" : ""}">${escapeHtml(health.text)}</span>`
    : "";
  return `
    <article class="rs-provider-card" data-provider-id="${escapeHtml(provider.id || "")}">
      <strong class="rs-provider-name" title="${escapeHtml(provider.name || t("provider.unnamed"))}">${escapeHtml(provider.name || t("provider.unnamed"))}</strong>
      <span class="rs-provider-type"><span class="rs-badge rs-badge-${escapeHtml(String(provider.type || "other").toLowerCase())}">${escapeHtml(provider.type || "")}</span></span>
      <span class="rs-provider-source-cell"><code class="rs-provider-source" title="${escapeHtml(source)}">${escapeHtml(source)}</code>${healthLine}</span>
      <span class="rs-provider-behavior">${escapeHtml(provider.behavior || "—")}</span>
      <span class="rs-provider-interval">${escapeHtml(update)}</span>
      <span class="rs-row-actions rs-provider-actions">${renderProviderRefreshButton(provider, options)}</span>
    </article>
  `;
}

// Backward compatible: renderProvidersWorkspace(state, handlers).
// Refresh wiring (all optional): state.refreshingProviders or
// options.refreshingProviders (Set/array of names in flight) drives
// the disabled/spinner state; handlers.refreshProvider(provider,
// name) is called on click when provided. Without that handler the
// button is left for the caller's [data-action] delegation.
export function renderProvidersWorkspace(state, handlers, options = {}) {
  const refreshingProviders =
    (options && typeof options === "object" &&
      (typeof options.has === "function" || Array.isArray(options)
        ? options
        : options.refreshingProviders)) ??
    state.refreshingProviders;
  // Refresh gate baseline: options.liveProviderSignatures (a Map,
  // or null for unknown) or state.liveProviderSignatures. When the
  // caller provides neither, Refresh stays enabled (legacy).
  const baselineProvided = Boolean(options &&
    typeof options === "object" &&
    "liveProviderSignatures" in options) ||
    "liveProviderSignatures" in state;
  const liveBaseline = options &&
      typeof options === "object" &&
      "liveProviderSignatures" in options
    ? options.liveProviderSignatures
    : state.liveProviderSignatures;
  const root = document.createElement("section");
  root.className = "rs-workspace rs-providers-workspace";
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>${t("tabs.providers")}</h3>
        <p class="rs-muted">${tn("provider.summary", state.draft.providers.length)}</p>
      </div>
      <div class="rs-actions">
        <button class="cbi-button" data-provider-only type="button">${t("provider.addProviderOnly")}</button>
        <button class="cbi-button cbi-button-apply" data-add-list type="button">${t("provider.addRuleListUrl")}</button>
      </div>
    </div>
    ${state.draft.providers.length ? `
    <div class="rs-provider-columns" aria-hidden="true">
      ${PROVIDER_COLUMNS.map((label) =>
        `<span${label === "Actions" ? ' class="rs-provider-column-actions"' : ""}>${t(PROVIDER_COLUMN_KEYS[label])}</span>`
      ).join("")}
    </div>` : ""}
    <div class="rs-provider-list"></div>
  `;
  const list = root.querySelector(".rs-provider-list");
  if (!state.draft.providers.length) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 5a2 2 0 0 1 2-2h13v16H6a2 2 0 0 0-2 2z"/><path d="M4 19a2 2 0 0 1 2-2h13"/></svg><p>${t("provider.empty")}</p>`;
    list.appendChild(empty);
  }
  const healthByName = providerHealthByName(state.providerHealth);
  state.draft.providers.forEach((provider) => {
    const wrapper = document.createElement("div");
    const health = providerHealthLine(healthByName.get(provider.name));
    const refreshGate = baselineProvided
      ? providerRefreshState(provider, liveBaseline)
      : null;
    wrapper.innerHTML = renderProvider(provider, health, {
      refreshingProviders, refreshGate
    });
    const card = wrapper.firstElementChild;
    // Reuse the Actions cell renderProvider emitted (it already
    // holds the Refresh button); only create one if a future
    // renderProvider stops emitting it.
    let actions = wrapper.querySelector(".rs-provider-actions");
    if (!actions) {
      actions = document.createElement("div");
      actions.className = "rs-row-actions rs-provider-actions";
      card.appendChild(actions);
    }
    const refreshButton = wrapper.querySelector('[data-action="refresh-provider"]');
    if (refreshButton && typeof handlers.refreshProvider === "function") {
      refreshButton.addEventListener("click", async () => {
        if (refreshButton.disabled) return;
        // Local spinner until the handler settles, in case the
        // caller does not re-render with refreshingProviders; a
        // caller that does re-render replaces this node anyway.
        setRefreshButtonState(refreshButton, provider, true, refreshGate);
        try {
          await handlers.refreshProvider(provider, provider.name);
        } finally {
          setRefreshButtonState(refreshButton, provider, false, refreshGate);
        }
      });
    }
    const testButton = actionButton(
      t("provider.test"), t("provider.testAria"), async () => {
        testButton.disabled = true;
        testButton.textContent = t("provider.testing");
        try {
          await handlers.test(provider);
        } finally {
          testButton.disabled = false;
          testButton.textContent = t("provider.test");
        }
      });
    actions.append(
      testButton,
      actionButton(t("common.edit"), t("provider.editAria", { name: provider.name }), () => handlers.edit(provider)),
      actionButton(t("common.delete"), t("provider.deleteAria", { name: provider.name }), () => handlers.remove(provider.id))
    );
    list.appendChild(card);
  });
  root.querySelector("[data-add-list]").addEventListener("click", handlers.addList);
  root.querySelector("[data-provider-only]").addEventListener("click", handlers.addProvider);
  return root;
}

function setRefreshButtonState(button, provider, refreshing, refreshGate = null) {
  // Settling a refresh must not re-enable a gated provider.
  button.disabled = refreshing || Boolean(refreshGate && !refreshGate.enabled);
  button.classList?.toggle("is-refreshing", refreshing);
  if (refreshing) {
    button.setAttribute("aria-busy", "true");
    button.setAttribute("data-refreshing", "true");
    button.innerHTML =
      '<span class="rs-spinner" aria-hidden="true"></span>' +
      t("provider.refreshing");
  } else {
    button.removeAttribute?.("aria-busy");
    button.removeAttribute?.("data-refreshing");
    button.textContent = t("provider.refresh");
  }
  button.setAttribute(
    "aria-label",
    provider?.name
      ? t("provider.refreshAria", { name: provider.name })
      : t("provider.refreshProviderAria"));
}

function actionButton(label, ariaLabel, onClick) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "cbi-button";
  button.textContent = label;
  button.setAttribute("aria-label", ariaLabel);
  button.addEventListener("click", onClick);
  return button;
}

function escapeHtml(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}
