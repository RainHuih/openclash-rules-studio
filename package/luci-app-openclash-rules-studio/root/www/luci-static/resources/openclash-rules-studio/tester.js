// Rule hit tester: enter a domain or IP (optional :port), see the
// first definite matching rule and its target, plus any earlier
// rules that could not be evaluated locally (GEOIP, RULE-SET, ...).
import { t } from "./i18n.js?v=0.1.1-r23.5";

// Sequence gate for exact hit tests. begin(query) starts a test
// and returns its sequence; inputChanged(query) records newer
// input and invalidates an in-flight test whose query no longer
// matches, so a slow result can never overwrite a newer query or
// a newer test's result. isLatest(seq) distinguishes "superseded
// by a newer test" (the newer test owns the testing flag) from
// "invalidated by typing" (the stale arrival should clear it).
export function createHitTestGate() {
  let sequence = 0;
  let latest = 0;
  let currentQuery = null;
  return {
    begin(query) {
      sequence += 1;
      latest = sequence;
      currentQuery = query;
      return sequence;
    },
    inputChanged(query) {
      if (query === currentQuery) return false;
      currentQuery = query;
      sequence += 1;
      return true;
    },
    // The draft changed under an in-flight test: its result would
    // describe rules that no longer exist, so it must not land.
    // latest is untouched, so the stale arrival still clears the
    // testing flag it owns.
    invalidate() {
      sequence += 1;
    },
    isCurrent(candidate) {
      return candidate === sequence;
    },
    isLatest(candidate) {
      return candidate === latest;
    }
  };
}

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
        reason: String(entry.reason || t("tester.notEvaluated"))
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

// Provider-entry search freshness. The backend searches the
// trimmed query and the caller records results under that trimmed
// form, so the input must be compared trimmed too: typing
// " example.com " otherwise never matches its own results and
// they silently never show. Both sides normalize the same way.
export function isProviderSearchFresh(inputValue, resultsQuery) {
  const input = String(inputValue ?? "").trim();
  return input !== "" && input === String(resultsQuery ?? "").trim();
}

// Mark a hit-test result/error stale after a draft change: it
// describes rules that may no longer exist, so returning to the
// Tester must not present it as current. The result stays visible
// under a stale banner (renderTesterWorkspace) until a fresh test
// replaces it. No result (or already stale) returns the view
// unchanged so callers can skip re-render bookkeeping.
export function markTesterResultStale(view) {
  if (!view || view.resultStale || (!view.result && !view.error)) {
    return view;
  }
  return { ...view, resultStale: true };
}

// Clear provider-entry search results after a draft change:
// they were searched against the previous draft's providers,
// so showing them as current (or letting an in-flight search
// land -- the caller bumps its sequence and cancels the
// debounce timer alongside this) would present entries from
// providers that may have been edited or removed. Unlike the
// exact hit-test result there is no stale banner for this
// section; it simply empties until the next keystroke
// searches the new draft. Already-empty returns the view
// unchanged, like markTesterResultStale.
export function clearProviderSearchResults(view) {
  if (!view ||
      (!view.providerResults?.length && !view.providerResultsQuery &&
       !view.providerSearchError)) {
    return view;
  }
  return {
    ...view,
    providerResults: [], providerResultsQuery: "",
    providerSearchError: null
  };
}

export function testResultSummary(result) {
  if (!result) return "";
  const where = t(result.source === "live"
    ? "tester.liveRules" : "tester.savedDraft");
  if (!result.matched) {
    return t("tester.summaryNoMatch", { where, count: result.evaluated });
  }
  const target = result.matched.target || t("tester.noTarget");
  return t("tester.summaryMatch", {
    index: result.matched.index, where, target
  });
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

// --- provider-entry search results ---
//
// Backend shapes vary, so normalization accepts all of:
//   [{provider, entry, score?}]            (also provider_name /
//   [{provider, entries: [entry, ...]}]     providerName / name, and
//   {providerName: [entry, ...]}            entry / provider_entry /
//   {results|providers|entries: [...]}      matched_entry / payload /
//   ["entry", ...]  (provider unknown)      text / value)
// and returns [{provider, entry, score}] with score null when the
// source did not rank the entry. Entries without text are dropped.
export function normalizeProviderSearchResults(input) {
  const rows = [];
  const push = (provider, rawEntry, rawScore) => {
    const entryObject = rawEntry && typeof rawEntry === "object" ? rawEntry : null;
    const entry = String(
      entryObject
        ? entryObject.entry ?? entryObject.provider_entry ??
          entryObject.providerEntry ?? entryObject.matched_entry ??
          entryObject.payload ?? entryObject.text ?? entryObject.value ?? ""
        : rawEntry ?? ""
    ).trim();
    if (!entry) return;
    const scoreValue = rawScore ?? entryObject?.score;
    const score = Number(scoreValue);
    rows.push({
      provider: String(
        provider ?? entryObject?.provider ?? entryObject?.provider_name ??
        entryObject?.providerName ?? entryObject?.name ?? ""
      ).trim(),
      entry,
      score: scoreValue === null || scoreValue === undefined ||
        !Number.isFinite(score) ? null : score
    });
  };
  const walk = (value) => {
    if (!value) return;
    if (Array.isArray(value)) {
      value.forEach((item) => {
        if (item && typeof item === "object" && Array.isArray(item.entries)) {
          const provider = item.provider ?? item.provider_name ??
            item.providerName ?? item.name;
          item.entries.forEach((entry) => push(provider, entry, item.score));
        } else if (item && typeof item === "object") {
          push(
            item.provider ?? item.provider_name ?? item.providerName ?? item.name,
            item,
            item.score
          );
        } else {
          push("", item, null);
        }
      });
      return;
    }
    if (typeof value === "object") {
      const nested = value.results ?? value.providers ?? value.entries;
      if (nested !== undefined) {
        walk(nested);
        return;
      }
      Object.entries(value).forEach(([provider, entries]) => {
        if (Array.isArray(entries)) entries.forEach((entry) => push(provider, entry, null));
        else push(provider, entries, null);
      });
    }
  };
  walk(input);
  return rows;
}

// The value a provider entry should be hit-tested with: the domain
// or IP inside the entry, so clicking it runs the same exact test a
// rule click runs. Handles "+.example.com" / "*.example.com"
// (domain behavior), ".example.com", and classical entries like
// "DOMAIN-SUFFIX,example.com" / "IP-CIDR,10.0.0.0/8,no-resolve".
export function providerEntryTestValue(entry) {
  let value = String(entry ?? "").trim();
  if (!value) return "";
  const classical = value.match(
    /^([A-Z][A-Z0-9-]*)\s*,\s*([^,]+)(?:,.*)?$/);
  if (classical && classical[1] !== "MATCH") {
    value = classical[2].trim();
  }
  value = value.replace(/^[+*]\./, "").replace(/^\./, "");
  return value;
}

// Merge rule hits and provider-entry hits into one ranked list.
// Every item is tagged: rules keep {kind:"rule", index, rule, text,
// score}, provider entries become {kind:"provider", provider, entry,
// text, testValue, score}. Ranking is score descending; ties keep
// rules before provider entries, then source order. Provider
// entries without a score are scored against options.query when
// given, else 0 (below scored rule hits, source order preserved) --
// the UI renders the two kinds as distinct sections, so a provider
// entry is never hidden by rule hits. Duplicates (same rule index,
// or same provider+entry) keep only their best-scored copy.
// options: {query, limit, ruleLimit, providerLimit}.
export function mergeProviderSearchResults(ruleResults, providerResults, options = {}) {
  options = options || {};
  const rules = (Array.isArray(ruleResults) ? ruleResults : [])
    .filter((item) => item && typeof item === "object")
    .map((item, order) => ({
      kind: "rule",
      index: item.index ?? null,
      rule: item.rule ?? null,
      text: String(item.text ?? ruleText(item.rule)),
      score: Number.isFinite(Number(item.score)) && item.score !== null &&
        item.score !== undefined ? Number(item.score) : 0,
      order
    }));
  const providers = normalizeProviderSearchResults(providerResults)
    .map((item, order) => {
      let score = item.score;
      if (score === null && options.query) {
        score = Math.max(
          fuzzyScore(options.query, item.entry) ?? -Infinity,
          fuzzyScore(options.query, providerEntryTestValue(item.entry)) ?? -Infinity
        );
        if (score === -Infinity) score = 0;
      }
      return {
        kind: "provider",
        provider: item.provider,
        entry: item.entry,
        text: item.entry,
        testValue: providerEntryTestValue(item.entry),
        score: score ?? 0,
        order
      };
    });

  const dedupe = (items, keyOf) => {
    const best = new Map();
    items.forEach((item) => {
      const key = keyOf(item);
      const previous = best.get(key);
      if (!previous || item.score > previous.score) best.set(key, item);
    });
    return [...best.values()];
  };
  const rank = (items) => items.sort(
    (a, b) => b.score - a.score || a.order - b.order);
  const rankedRules = rank(dedupe(rules, (item) =>
    item.index !== null ? `rule:${item.index}` : `rule-text:${item.text}`));
  const rankedProviders = rank(dedupe(providers, (item) =>
    `provider:${item.provider}\u0000${item.entry}`));

  const cap = (items, limit) =>
    Number.isFinite(limit) && limit >= 0 ? items.slice(0, limit) : items;
  const merged = [
    ...cap(rankedRules, options.ruleLimit),
    ...cap(rankedProviders, options.providerLimit)
  ].sort((a, b) =>
    b.score - a.score ||
    (a.kind === b.kind ? a.order - b.order : a.kind === "rule" ? -1 : 1));
  return cap(merged, options.limit)
    .map(({ order, ...item }) => item);
}

// Backward compatible: renderTesterWorkspace(view, handlers).
// Provider-entry results are optional and may be passed as
// view.providerResults or options.providerResults (options may also
// be the results array itself); view.providerResultsQuery /
// options.providerResultsQuery names the query they belong to
// (defaults to view.query) so stale results are hidden once the
// input moves on. The caller fetches them -- e.g. debounced inside
// handlers.queryChanged, or via the optional
// handlers.searchProviderEntries(query) notified on each keystroke
// (pick one path, not both) -- then re-renders with the results.
//
// Click wiring: rule rows carry data-action="select-rule"
// data-index data-payload; provider rows carry
// data-action="select-provider-entry" data-provider data-entry
// data-test-value. Clicks are handled internally by default (same
// queryChanged + test path for both kinds); a caller that delegates
// on those data-actions instead must not also rely on the internal
// handler, or a click would test twice. The optional
// handlers.providerEntrySelected({provider, entry, testValue}) is
// a notification only; the exact test still runs.
export function renderTesterWorkspace(view, handlers, options = {}) {
  options = options || {};
  const providerResults = Array.isArray(options)
    ? options
    : options.providerResults ?? view.providerResults;
  const providerResultsProvided = providerResults !== undefined &&
    providerResults !== null;
  const providerResultsQuery = String(
    (Array.isArray(options) ? null : options.providerResultsQuery) ??
    view.providerResultsQuery ?? view.query ?? "");
  const providerSearchError = Array.isArray(options)
    ? null
    : options.providerSearchError ?? view.providerSearchError ?? null;
  const root = document.createElement("section");
  root.className = "rs-workspace";
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>${t("tester.title")}</h3>
        <p class="rs-muted">${t("tester.subtitle")}</p>
      </div>
    </div>
    <div class="rs-test-bar">
      <input class="rs-test-input" type="text" data-test-input
             placeholder="apple, examplecorp, www.example.com:443" autocomplete="off" spellcheck="false">
      <button class="cbi-button cbi-button-apply" type="button" data-test-run>${t("tester.test")}</button>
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
  button.textContent = view.testing ? t("tester.testing") : t("tester.test");
  const run = () => handlers.test(input.value);
  button.addEventListener("click", run);

  // Fuzzy results update locally on each keystroke (no re-render, so
  // focus/caret stay in the input); exact hit test runs on Test/Enter.
  // Provider-entry results arrive from the caller and are shown as a
  // distinct section under the rule hits, only while the input still
  // matches the query they were fetched for.
  let fuzzyResults = [];
  let activeFuzzy = -1;
  const chooseFuzzy = (entry) => {
    if (!entry) return;
    if (entry.kind === "provider") {
      // Same handler path as a rule click: fill the input, notify
      // queryChanged, then run the exact test on the entry's
      // domain/IP.
      const value = entry.testValue || providerEntryTestValue(entry.entry);
      handlers.providerEntrySelected?.({
        provider: entry.provider, entry: entry.entry, testValue: value
      });
      input.value = value;
      handlers.queryChanged(value);
      if (value) {
        handlers.test(value);
      } else {
        renderFuzzy();
        input.focus();
      }
      return;
    }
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
    const ruleResults = fuzzySearchRules(view.rules || [], input.value);
    const providerFresh = providerResultsProvided &&
      isProviderSearchFresh(input.value, providerResultsQuery);
    const merged = mergeProviderSearchResults(
      ruleResults,
      providerFresh ? providerResults : [],
      { query: input.value, providerLimit: 50 });
    const ruleHits = merged.filter((entry) => entry.kind === "rule");
    const providerHits = merged.filter((entry) => entry.kind === "provider");
    // Keyboard order follows display order: rule section first,
    // then the provider-entry section.
    fuzzyResults = [...ruleHits, ...providerHits];
    if (activeFuzzy >= fuzzyResults.length) activeFuzzy = fuzzyResults.length - 1;
    fuzzyBox.replaceChildren();
    if (!input.value.trim()) return;
    const heading = document.createElement("p");
    heading.className = "rs-muted";
    heading.textContent = ruleHits.length
      ? t("tester.matchingRules", { count: ruleHits.length })
      : providerFresh && !providerHits.length
        ? t("tester.noMatchingRulesOrEntries")
        : t("tester.noMatchingRules");
    fuzzyBox.appendChild(heading);
    if (providerFresh && providerSearchError) {
      const error = document.createElement("p");
      error.className = "rs-muted";
      error.setAttribute("data-provider-search-error", "");
      error.textContent = t("tester.providerSearchFailed", {
        message: providerSearchError
      });
      fuzzyBox.appendChild(error);
    }
    const list = document.createElement("div");
    list.className = "rs-fuzzy-list";
    ruleHits.forEach((entry, position) => {
      const row = document.createElement("button");
      row.type = "button";
      row.className = "rs-fuzzy-row" + (position === activeFuzzy ? " is-active" : "");
      row.setAttribute("data-action", "select-rule");
      row.setAttribute("data-index", String(entry.index ?? ""));
      row.setAttribute("data-payload", String(entry.rule?.payload || ""));
      const label = document.createElement("strong");
      label.textContent = `#${entry.index}`;
      const code = document.createElement("code");
      code.textContent = entry.text;
      const target = document.createElement("span");
      target.textContent =
        (entry.rule?.target || "") +
        (entry.rule?.enabled === false ? ` · ${t("tester.disabled")}` : "");
      row.append(label, code, target);
      row.addEventListener("click", () => chooseFuzzy(entry));
      list.appendChild(row);
    });
    fuzzyBox.appendChild(list);

    if (providerHits.length) {
      const section = document.createElement("div");
      section.className = "rs-provider-entry-results";
      section.setAttribute("data-provider-entry-results", "");
      const providerHeading = document.createElement("p");
      providerHeading.className = "rs-muted";
      providerHeading.textContent =
        t("tester.providerEntries", { count: providerHits.length });
      section.appendChild(providerHeading);
      const providerList = document.createElement("div");
      providerList.className = "rs-fuzzy-list rs-provider-entry-list";
      providerHits.forEach((entry, offset) => {
        const position = ruleHits.length + offset;
        const row = document.createElement("button");
        row.type = "button";
        row.className = "rs-fuzzy-row rs-provider-entry-row" +
          (position === activeFuzzy ? " is-active" : "");
        row.setAttribute("data-action", "select-provider-entry");
        row.setAttribute("data-provider", entry.provider || "");
        row.setAttribute("data-entry", entry.entry || "");
        row.setAttribute("data-test-value", entry.testValue || "");
        const label = document.createElement("strong");
        label.className = "rs-provider-entry-provider";
        label.textContent = entry.provider || t("tester.providerFallback");
        const code = document.createElement("code");
        code.className = "rs-provider-entry-text";
        code.textContent = entry.entry;
        const target = document.createElement("span");
        target.textContent = t("tester.providerEntry");
        row.append(label, code, target);
        row.addEventListener("click", () => chooseFuzzy(entry));
        providerList.appendChild(row);
      });
      section.appendChild(providerList);
      fuzzyBox.appendChild(section);
    }
  };
  input.addEventListener("input", () => {
    activeFuzzy = -1;
    handlers.queryChanged(input.value);
    handlers.searchProviderEntries?.(input.value);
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

  if ((view.error || view.result) && view.resultStale) {
    // The draft changed after this test ran; label the result
    // instead of presenting it as describing the current rules.
    const stale = document.createElement("p");
    stale.className = "rs-alert rs-alert-warning";
    stale.setAttribute("data-tester-result-stale", "");
    stale.textContent = t("tester.resultStale");
    resultBox.appendChild(stale);
    resultBox.classList.add("is-stale");
  }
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
        t("tester.providerDetail", { provider: result.matched.provider }) +
        (result.matched.providerEntry
          ? t("tester.matchedEntrySuffix", {
              entry: result.matched.providerEntry
            })
          : "");
      box.appendChild(detail);
    }
  }

  if (result.unknownCount > 0) {
    const warning = document.createElement("p");
    warning.className = "rs-alert rs-alert-warning";
    warning.textContent =
      t("tester.unknownWarning", { count: result.unknownCount });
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
    t("tester.meta", {
      host: `${result.host}${result.port ? `:${result.port}` : ""}`,
      kind: result.kind,
      evaluated: result.evaluated,
      total: result.totalRules
    }) +
    (result.disabledSkipped
      ? t("tester.disabledSkippedSuffix", { count: result.disabledSkipped })
      : "");
  box.appendChild(meta);
  return box;
}
