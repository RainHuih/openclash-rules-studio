export const PROVIDER_FORMATS = ["yaml", "text", "mrs"];
export const PROVIDER_TYPES = ["http", "file", "inline"];
export const PROVIDER_BEHAVIORS = ["classical", "domain", "ipcidr"];
export const PROVIDER_COLUMNS = Object.freeze([
  "Name", "Type", "Source", "Behavior", "Interval", "Actions"
]);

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
    options.push({ value: current, label: `${current} (current)`, selected: true });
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
    return "[invalid URL]";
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
    return { valid: false, error: "Enter a valid HTTP or HTTPS URL" };
  }
  if (!["http:", "https:"].includes(parsed.protocol)) {
    return { valid: false, error: "Only HTTP and HTTPS list URLs are supported" };
  }

  const segment = parsed.pathname.split("/").filter(Boolean).pop() || "";
  let decoded = segment;
  try {
    decoded = decodeURIComponent(segment);
  } catch {
    return { valid: false, error: "The URL contains an invalid encoded filename" };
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
      return { code: "duplicate_name", message: `A list named “${candidate.name}” already exists` };
    }
    if (path && String(provider.path || "").trim().replace(/^\.\//, "") === path) {
      return { code: "duplicate_path", message: "Another list already uses this Provider path" };
    }
    if (url && provider.url && normalizedProviderUrl(provider.url) === url) {
      return { code: "duplicate_url", message: "This list URL has already been added" };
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
  if (seconds < 60) return "just now";
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h ago`;
  const days = Math.floor(hours / 24);
  return days === 1 ? "1d ago" : `${days}d ago`;
}

// One health line per provider: {text, stale} or null when there is
// no health row (endpoint unavailable -> line hidden, like badges).
export function providerHealthLine(health, nowMs = Date.now()) {
  if (!health) return null;
  const parts = [];
  if (health.updated_at) {
    parts.push(`Updated ${formatRelativeTime(health.updated_at, nowMs)}`);
  } else if (health.stale) {
    parts.push("Not downloaded yet");
  }
  if (health.entries !== null && health.entries !== undefined) {
    // A truncated scan counted only part of the file: the count is
    // a lower bound, shown with "+" instead of as an exact total.
    const suffix = health.truncated ? "+" : "";
    parts.push(
      health.entries === 1 && !health.truncated
        ? "1 entry"
        : `${health.entries}${suffix} entries`
    );
  } else if (health.truncated) {
    parts.push("Entry count unavailable (scan limit)");
  }
  if (health.stale) parts.push("Stale");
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

export function renderProvider(provider, health = null) {
  // One cell per PROVIDER_COLUMNS entry (Actions is appended by the
  // workspace as the last cell) so rows align under the header.
  // Health rides as a muted subtitle inside the Source cell instead
  // of its own full-width grid row, so the card stays one compact
  // row with every other cell vertically centered against it.
  const source = provider.type === "http"
    ? maskProviderUrl(provider.url || "")
    : provider.path || "Local / inline";
  const update = provider.interval ? `${provider.interval}s` : "No auto update";
  const healthLine = health
    ? `<span class="rs-provider-health${health.stale ? " is-stale" : ""}">${escapeHtml(health.text)}</span>`
    : "";
  return `
    <article class="rs-provider-card" data-provider-id="${escapeHtml(provider.id || "")}">
      <strong class="rs-provider-name" title="${escapeHtml(provider.name || "(unnamed)")}">${escapeHtml(provider.name || "(unnamed)")}</strong>
      <span class="rs-provider-type"><span class="rs-badge rs-badge-${escapeHtml(String(provider.type || "other").toLowerCase())}">${escapeHtml(provider.type || "")}</span></span>
      <span class="rs-provider-source-cell"><code class="rs-provider-source" title="${escapeHtml(source)}">${escapeHtml(source)}</code>${healthLine}</span>
      <span class="rs-provider-behavior">${escapeHtml(provider.behavior || "—")}</span>
      <span class="rs-provider-interval">${escapeHtml(update)}</span>
    </article>
  `;
}

export function renderProvidersWorkspace(state, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace rs-providers-workspace";
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>Rule Lists</h3>
        <p class="rs-muted">${state.draft.providers.length} providers · Adding a URL also creates a RULE-SET rule.</p>
      </div>
      <div class="rs-actions">
        <button class="cbi-button" data-provider-only type="button">Add provider only</button>
        <button class="cbi-button cbi-button-apply" data-add-list type="button">Add rule list (URL)</button>
      </div>
    </div>
    ${state.draft.providers.length ? `
    <div class="rs-provider-columns" aria-hidden="true">
      ${PROVIDER_COLUMNS.map((label) =>
        `<span${label === "Actions" ? ' class="rs-provider-column-actions"' : ""}>${label}</span>`
      ).join("")}
    </div>` : ""}
    <div class="rs-provider-list"></div>
  `;
  const list = root.querySelector(".rs-provider-list");
  if (!state.draft.providers.length) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 5a2 2 0 0 1 2-2h13v16H6a2 2 0 0 0-2 2z"/><path d="M4 19a2 2 0 0 1 2-2h13"/></svg><p>No rule lists yet. Add one from a URL or the Library.</p>';
    list.appendChild(empty);
  }
  const healthByName = providerHealthByName(state.providerHealth);
  state.draft.providers.forEach((provider) => {
    const wrapper = document.createElement("div");
    const health = providerHealthLine(healthByName.get(provider.name));
    wrapper.innerHTML = renderProvider(provider, health);
    const card = wrapper.firstElementChild;
    const actions = document.createElement("div");
    actions.className = "rs-row-actions rs-provider-actions";
    const testButton = actionButton("Test", "Test provider source", async () => {
      testButton.disabled = true;
      testButton.textContent = "Testing…";
      try {
        await handlers.test(provider);
      } finally {
        testButton.disabled = false;
        testButton.textContent = "Test";
      }
    });
    actions.append(
      testButton,
      actionButton("Edit", `Edit ${provider.name}`, () => handlers.edit(provider)),
      actionButton("Delete", `Delete ${provider.name}`, () => handlers.remove(provider.id))
    );
    card.appendChild(actions);
    list.appendChild(card);
  });
  root.querySelector("[data-add-list]").addEventListener("click", handlers.addList);
  root.querySelector("[data-provider-only]").addEventListener("click", handlers.addProvider);
  return root;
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
