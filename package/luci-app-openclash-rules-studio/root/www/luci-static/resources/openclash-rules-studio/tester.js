// Rule hit tester: enter a domain or IP (optional :port), see the
// first definite matching rule and its target, plus any earlier
// rules that could not be evaluated locally (GEOIP, RULE-SET, ...).

export function normalizeTestResult(data) {
  if (!data || typeof data !== "object") return null;
  const matched = data.matched && typeof data.matched === "object"
    ? {
        index: data.matched.index ?? null,
        type: String(data.matched.type || ""),
        payload: data.matched.payload ?? null,
        target: data.matched.target ?? null,
        text: String(data.matched.text || ""),
        provider: data.matched.provider ?? null,
        providerEntry: data.matched.provider_entry ?? null
      }
    : null;
  const unknowns = Array.isArray(data.preceding_unknowns)
    ? data.preceding_unknowns.map((entry) => ({
        index: entry.index ?? null,
        text: String(entry.text || ""),
        reason: String(entry.reason || "not evaluated locally")
      }))
    : [];
  return {
    host: String(data.input?.host || ""),
    kind: String(data.input?.kind || ""),
    port: data.input?.port ?? null,
    source: data.source === "live" ? "live" : "draft",
    matched,
    unknowns,
    unknownCount: Number(data.preceding_unknown_count ?? unknowns.length),
    evaluated: Number(data.evaluated || 0),
    disabledSkipped: Number(data.disabled_skipped || 0),
    totalRules: Number(data.total_rules || 0)
  };
}

export function testResultSummary(result) {
  if (!result) return "";
  const where = result.source === "live" ? "live rules" : "saved draft";
  if (!result.matched) {
    return `No definite match in ${where} (${result.evaluated} rules evaluated).`;
  }
  const target = result.matched.target || "(no target)";
  return `Rule #${result.matched.index} matches first in ${where} → ${target}`;
}


// Fuzzy search over draft rules: partial input like "examplecorp",
// "examplecorp.c" or "apple" matches rule payloads/text without
// needing the exact full domain. Scoring ranks exact > prefix >
// substring > separator-insensitive > subsequence > near-typo.
function normalizeFuzzy(value) {
  return String(value || "").toLowerCase().trim();
}

function stripSeparators(value) {
  return value.replace(/[.\-_\s]+/g, "");
}

function subsequenceScore(query, text) {
  let qi = 0;
  let first = -1;
  let last = -1;
  for (let i = 0; i < text.length && qi < query.length; i += 1) {
    if (text[i] === query[qi]) {
      if (first < 0) first = i;
      last = i;
      qi += 1;
    }
  }
  if (qi < query.length) return null;
  const span = last - first + 1;
  return 300 - (span - query.length) * 4 - first;
}

function editDistance(a, b) {
  const prev = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i += 1) {
    let diag = prev[0];
    prev[0] = i;
    for (let j = 1; j <= b.length; j += 1) {
      const tmp = prev[j];
      prev[j] = Math.min(
        prev[j] + 1,
        prev[j - 1] + 1,
        diag + (a[i - 1] === b[j - 1] ? 0 : 1)
      );
      diag = tmp;
    }
  }
  return prev[b.length];
}

export function fuzzyScore(query, text) {
  const q = normalizeFuzzy(query);
  const t = normalizeFuzzy(text);
  if (!q || !t) return null;
  if (t === q) return 1000;
  if (t.startsWith(q)) return 800 - Math.min(100, t.length - q.length);
  const at = t.indexOf(q);
  if (at >= 0) return 600 - Math.min(100, at * 2) - Math.min(50, t.length - q.length);
  const qs = stripSeparators(q);
  const ts = stripSeparators(t);
  if (qs && ts.startsWith(qs)) return 500 - Math.min(80, ts.length - qs.length);
  const sat = qs ? ts.indexOf(qs) : -1;
  if (sat >= 0) return 450 - Math.min(80, sat * 2);
  const sub = subsequenceScore(qs || q, ts || t);
  if (sub !== null) return sub;
  if (q.length >= 4 && Math.abs(t.length - q.length) <= 2) {
    const distance = editDistance(q, t);
    if (distance <= 2) return 200 - distance * 20;
  }
  return null;
}

export function ruleText(rule) {
  const parts = [rule?.type, rule?.payload, rule?.target]
    .filter((part) => part !== null && part !== undefined && String(part) !== "");
  return parts.join(",");
}

// Returns [{ index, rule, text, score }] ranked by match quality,
// then rule order. Payload matches outrank type/target-only matches.
export function fuzzySearchRules(rules, query, limit = 50) {
  const q = normalizeFuzzy(query);
  if (!q || !Array.isArray(rules)) return [];
  const results = [];
  rules.forEach((rule, position) => {
    const payloadScore = fuzzyScore(q, rule?.payload);
    const textScore = fuzzyScore(q, ruleText(rule));
    const score = Math.max(
      payloadScore ?? -Infinity,
      textScore === null ? -Infinity : textScore - 120
    );
    if (score === -Infinity) return;
    results.push({ index: position + 1, rule, text: ruleText(rule), score });
  });
  results.sort((a, b) => b.score - a.score || a.index - b.index);
  return results.slice(0, limit);
}

const DOMAIN_RULE_TYPES = new Set(["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD"]);

export function renderTesterWorkspace(view, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace";
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>Rule Test</h3>
        <p class="rs-muted">Search rules by partial text, or enter a full domain/IP (optionally :port) for an exact hit test.</p>
      </div>
    </div>
    <div class="rs-test-bar">
      <input class="rs-test-input" type="text" data-test-input
             placeholder="apple, examplecorp, www.example.com:443" autocomplete="off" spellcheck="false">
      <button class="cbi-button cbi-button-apply" type="button" data-test-run>Test</button>
    </div>
    <div data-fuzzy-results></div>
    <div data-test-result></div>
  `;

  const input = root.querySelector("[data-test-input]");
  const button = root.querySelector("[data-test-run]");
  const resultBox = root.querySelector("[data-test-result]");
  const fuzzyBox = root.querySelector("[data-fuzzy-results]");
  input.value = view.query || "";
  button.disabled = view.testing;
  button.textContent = view.testing ? "Testing…" : "Test";
  const run = () => handlers.test(input.value);
  button.addEventListener("click", run);

  // Fuzzy results update locally on each keystroke (no re-render, so
  // focus/caret stay in the input); exact hit test runs on Test/Enter.
  let fuzzyResults = [];
  let activeFuzzy = -1;
  const chooseFuzzy = (entry) => {
    if (!entry) return;
    const payload = String(entry.rule?.payload || "");
    input.value = payload;
    handlers.queryChanged(payload);
    if (DOMAIN_RULE_TYPES.has(entry.rule?.type) && payload) {
      handlers.test(payload);
    } else {
      renderFuzzy();
      input.focus();
    }
  };
  const renderFuzzy = () => {
    fuzzyResults = fuzzySearchRules(view.rules || [], input.value);
    if (activeFuzzy >= fuzzyResults.length) activeFuzzy = fuzzyResults.length - 1;
    fuzzyBox.replaceChildren();
    if (!input.value.trim()) return;
    const heading = document.createElement("p");
    heading.className = "rs-muted";
    heading.textContent = fuzzyResults.length
      ? `Matching rules (${fuzzyResults.length})`
      : "No matching rules";
    fuzzyBox.appendChild(heading);
    const list = document.createElement("div");
    list.className = "rs-fuzzy-list";
    fuzzyResults.forEach((entry, position) => {
      const row = document.createElement("button");
      row.type = "button";
      row.className = "rs-fuzzy-row" + (position === activeFuzzy ? " is-active" : "");
      const label = document.createElement("strong");
      label.textContent = `#${entry.index}`;
      const code = document.createElement("code");
      code.textContent = entry.text;
      const target = document.createElement("span");
      target.textContent =
        (entry.rule?.target || "") +
        (entry.rule?.enabled === false ? " · disabled" : "");
      row.append(label, code, target);
      row.addEventListener("click", () => chooseFuzzy(entry));
      list.appendChild(row);
    });
    fuzzyBox.appendChild(list);
  };
  input.addEventListener("input", () => {
    activeFuzzy = -1;
    handlers.queryChanged(input.value);
    renderFuzzy();
  });
  input.addEventListener("keydown", (event) => {
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      if (!fuzzyResults.length) return;
      event.preventDefault();
      activeFuzzy = event.key === "ArrowDown"
        ? Math.min(fuzzyResults.length - 1, activeFuzzy + 1)
        : Math.max(-1, activeFuzzy - 1);
      renderFuzzy();
    } else if (event.key === "Enter") {
      if (activeFuzzy >= 0 && fuzzyResults[activeFuzzy]) {
        chooseFuzzy(fuzzyResults[activeFuzzy]);
      } else {
        run();
      }
    } else if (event.key === "Escape") {
      activeFuzzy = -1;
      renderFuzzy();
    }
  });
  renderFuzzy();

  if (view.error) {
    const error = document.createElement("p");
    error.className = "rs-alert rs-alert-error";
    error.textContent = view.error;
    resultBox.appendChild(error);
  } else if (view.result) {
    resultBox.appendChild(renderResult(view.result));
  }
  return root;
}

function renderResult(result) {
  const box = document.createElement("div");

  const summary = document.createElement("p");
  summary.className = result.matched
    ? "rs-alert rs-alert-success"
    : "rs-alert rs-alert-warning";
  summary.textContent = testResultSummary(result);
  box.appendChild(summary);

  if (result.matched) {
    const row = document.createElement("div");
    row.className = "rs-filter-row";
    const label = document.createElement("strong");
    label.textContent = `#${result.matched.index}`;
    const code = document.createElement("code");
    code.textContent = result.matched.text;
    const target = document.createElement("span");
    target.className = "rs-target-pill";
    target.textContent = result.matched.target || "";
    row.append(label, code, target);
    box.appendChild(row);
    if (result.matched.provider) {
      const detail = document.createElement("p");
      detail.className = "rs-muted";
      detail.textContent =
        `Provider: ${result.matched.provider}` +
        (result.matched.providerEntry
          ? ` · matched entry: ${result.matched.providerEntry}`
          : "");
      box.appendChild(detail);
    }
  }

  if (result.unknownCount > 0) {
    const warning = document.createElement("p");
    warning.className = "rs-alert rs-alert-warning";
    warning.textContent =
      `${result.unknownCount} earlier rule(s) could not be evaluated locally ` +
      "and might match first in the core:";
    box.appendChild(warning);
    result.unknowns.forEach((entry) => {
      const row = document.createElement("div");
      row.className = "rs-filter-row";
      const label = document.createElement("strong");
      label.textContent = `#${entry.index}`;
      const code = document.createElement("code");
      code.textContent = entry.text;
      const reason = document.createElement("span");
      reason.className = "rs-muted";
      reason.textContent = entry.reason;
      row.append(label, code, reason);
      box.appendChild(row);
    });
  }

  const meta = document.createElement("p");
  meta.className = "rs-muted";
  meta.textContent =
    `${result.host}${result.port ? `:${result.port}` : ""} (${result.kind}) · ` +
    `${result.evaluated}/${result.totalRules} rules evaluated` +
    (result.disabledSkipped ? ` · ${result.disabledSkipped} disabled skipped` : "");
  box.appendChild(meta);
  return box;
}
