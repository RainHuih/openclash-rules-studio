import { getLanguage, setLanguage, t } from "./i18n.js?v=0.1.1-r23.6";
import { request } from "./api.js?v=0.1.1-r23.6";
import { createInitialState, draftNeedsSave, duplicateProviderName, hasUnsavedWork, isDraftEditAction, reduce } from "./state.js?v=0.1.1-r23.6";
import {
  MAX_IMPORT_BYTES,
  batchDeleteConfirmMessage,
  batchFeedbackMessage,
  createDragRenderGate,
  exportConfirmMessage,
  exportNotice,
  filterRules,
  renderRulesWorkspace,
  resolveDragCancelNotice,
  ruleSignature,
  ruleTypeOptions,
  targetOptions
} from "./rules.js?v=0.1.1-r23.6";
import {
  buildRuleListPath,
  findRuleListConflict,
  inspectRuleListUrl,
  liveProviderSignatures,
  providerBehaviorOptions,
  providerChangesFromForm,
  providerFormatOptions,
  providerRefreshState,
  providerTypeOptions,
  renderProvidersWorkspace
} from "./providers.js?v=0.1.1-r23.6";
import { renderFiltersWorkspace } from "./filters.js?v=0.1.1-r23.6";
import {
  createLibraryProvider,
  defaultLibraryDownloadProxy,
  escapeLibraryHtml,
  findLibraryProviderConflict,
  isLibraryVariantInstalled,
  libraryVariants,
  renderLibraryWorkspace,
  suggestLibraryTarget
} from "./library.js?v=0.1.1-r23.6";
import {
  applyRequestBody,
  canApply,
  createRequestGate,
  describeError,
  invalidateValidation,
  isPreviewStale,
  hasReviewChanges,
  pollApply,
  previewFindings,
  renderApplyReview,
  reviewState,
  syncReviewWithDraft
} from "./review.js?v=0.1.1-r23.6";
import { WORKSPACE_TABS, nextTabIndex, shouldLoadLibrary, tabLabel } from "./tabs.js?v=0.1.1-r23.6";
import { renderAboutWorkspace, shouldAutoCheckUpdate, updateBadgeVisible } from "./about.js?v=0.1.1-r23.6";
import { clearProviderSearchResults, createHitTestGate, markTesterResultStale, normalizeTestResult, renderTesterWorkspace } from "./tester.js?v=0.1.1-r23.6";
import { backupDiffSummary, formatBackupTime, renderBackupsWorkspace } from "./backups.js?v=0.1.1-r23.6";

const root = document.getElementById("rules-studio");
const content = document.getElementById("rs-content");
const errorBox = document.getElementById("rs-error");
const status = document.getElementById("rs-status");
const statsBox = document.getElementById("rs-stats");
const draftStatus = document.getElementById("rs-draft-status");
const draftLabel = document.getElementById("rs-draft-label");

const TAB_ICONS = {
  rules: '<path d="M4 6h16M4 12h16M4 18h10"/>',
  test: '<circle cx="11" cy="11" r="7"/><path d="m20 20-3.8-3.8"/>',
  providers: '<path d="M4 5a2 2 0 0 1 2-2h13v16H6a2 2 0 0 0-2 2z"/><path d="M4 19a2 2 0 0 1 2-2h13"/>',
  library: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M3 9h18M8 4v16"/>',
  filters: '<path d="M4 5h16l-6 7v5l-4 2v-7z"/>',
  backups: '<path d="M12 3v12m0 0 4-4m-4 4-4-4"/><path d="M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2"/>',
  about: '<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8h.01"/>'
};

function tabIcon(id) {
  const paths = TAB_ICONS[id];
  if (!paths) return "";
  return `<svg class="rs-tab-icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;
}

function renderHeaderMeta() {
  if (statsBox) {
    // Plain muted text, deliberately not pill/button-like: these are
    // read-only counts, the header buttons are the only controls.
    statsBox.textContent = t("header.stats", {
      rules: state.draft.rules.length,
      providers: state.draft.providers.length,
      filters: state.draft.fake_ip_filters.length
    });
  }
  if (draftStatus && draftLabel) {
    const [key, label] = state.loading
      ? ["loading", t("header.loading")]
      : loadFailed
        ? ["unsaved", t("header.reloadNeeded")]
        : state.applying
          ? ["applying", t("header.applying")]
          : importingDraft
            ? ["applying", t("header.importing")]
            : saving
              ? ["saving", t("header.saving")]
              : state.dirty
                ? ["unsaved", t("header.unsaved")]
                : state.revision
                  ? ["saved", t("header.draftSaved")]
                  : ["live", t("header.liveConfig")];
    draftStatus.dataset.state = key;
    draftLabel.textContent = label;
  }
  if (applyButton) {
    applyButton.disabled = editLocked() || state.loading;
    applyButton.textContent = state.applying ? t("header.applying") : t("header.applyChanges");
    // Highlight while the draft differs from live (unsaved edits, or a
    // saved draft waiting to be applied).
    applyButton.classList.toggle(
      "rs-btn-attention",
      Boolean((state.dirty || state.revision) && !state.applying && !state.loading)
    );
  }
  if (discardButton) {
    discardButton.disabled = editLocked() || state.loading;
    discardButton.textContent = t("header.discardDraft");
  }
  if (languageButton) {
    // The toggle names the language it switches to.
    languageButton.textContent = getLanguage() === "zh-cn" ? "EN" : "中文";
    languageButton.setAttribute("aria-label", t("header.languageToggle"));
    languageButton.title = t("header.languageToggle");
  }
}
const apiBase = root?.dataset.api || "";
const token = root?.dataset.token || "";

let state = createInitialState();
let review = reviewState();
let libraryView = {
  query: "",
  category: "all",
  page: 1,
  selected: new Set()
};
let libraryRequestId = 0;
// Validate/preview generation gate: a response computed from an
// older draft must not overwrite newer review state.
const reviewGate = createRequestGate();
let aboutView = { info: null, update: null, checking: false, autoChecked: false, confirmingUpdate: false, updating: false, updateResult: null };
// Lazily loaded per-tab data. Rule stats / provider health failures
// degrade to hidden badges/lines, never to an error notice.
let ruleStatsView = { phase: "idle", stats: null };
let providerHealthView = { phase: "idle", rows: [] };
let backupsView = { phase: "idle", backups: [], error: null, restoringId: null, result: null };
let selectMode = false;
let selectedRuleIds = new Set();
let bulkTarget = "";
// Focus to restore after the re-render a select toggle triggers.
let pendingSelectFocus = null;
let pendingTabFocus = false;
let tabScrollPending = true;
// Set when a state load failed: the draft on screen may not match
// the live config, so editing stays locked until a reload.
let loadFailed = false;
// Rule id -> type/payload signature at the last successful state
// load; rules added/edited since are not live yet (hit badges).
let loadedRuleSignatures = new Map();
let dialogSeq = 0;
// True while a draft import is in flight: autosave must not write
// the pre-import local draft over the imported one.
let importingDraft = false;
let testerView = {
  query: "", testing: false, result: null, error: null, resultStale: false,
  providerResults: [], providerResultsQuery: "", providerSearchError: null
};
let providerSearchTimer = null;
let providerSearchSeq = 0;
// Hit-test sequence gate: typing a newer query (or starting a newer
// test) invalidates an in-flight test, so its stale result can
// never overwrite the newer input/result.
const testerGate = createHitTestGate();
// Renders requested while a rule drag is active are queued and
// flushed once when the drag ends, instead of replacing the list
// (and killing the drag) mid-gesture. Autosave completion and
// stats/health arrivals all funnel through render(), so gating
// render() covers them; state itself still updates immediately.
const dragRenderGate = createDragRenderGate();
// Notice on screen when the current drag started. A notice that
// arrives during the drag (e.g. a queued autosave error) has not
// been seen yet; the drag-cancel message must not overwrite it.
let noticeAtDragStart = null;
// Live provider baseline for the Refresh gate: name -> signature,
// captured when a load returns the live config (no saved draft,
// revision null). Editing a provider afterwards compares against
// this baseline. Null = baseline unknown (page loaded with a
// saved draft, whose providers may differ from live in ways the
// frontend cannot see -- state carries no live provider list), so
// Refresh stays disabled until an apply/discard reload recaptures
// the baseline.
let liveProviderBaseline = null;
const refreshingProviders = new Set();
let applyButton = null;
let discardButton = null;
let languageButton = null;
let saving = false;
let autosaveTimer = null;
let applyModal = null;

// Editing is locked while an apply/restore/import runs (or after a
// failed state load): an edit made then would be silently dropped
// by the reload that follows, or saved over the imported draft.
function editLocked() {
  return state.applying || importingDraft ||
    Boolean(backupsView.restoringId) || loadFailed;
}

function dispatch(action) {
  if (editLocked() && isDraftEditAction(action.type)) {
    state = reduce(state, {
      type: "notice",
      notice: {
        level: "warning",
        message: loadFailed
          ? t("notice.editLockedLoad")
          : t("notice.editLockedBusy")
      }
    });
    render();
    return;
  }
  if (action.type === "library-items-added" && !state.applying) {
    libraryView.selected = new Set();
  }
  const draftBefore = state.draft;
  state = reduce(state, action);
  if (selectedRuleIds.size) {
    const existing = new Set(state.draft.rules.map((rule) => rule.id));
    selectedRuleIds = new Set([...selectedRuleIds].filter((id) => existing.has(id)));
  }
  if (state.draft !== draftBefore) {
    // Any draft change (edit, load, discard reload) invalidates
    // in-flight validate/preview responses and clears the previous
    // validation result, which no longer describes this draft.
    reviewGate.invalidate();
    review = invalidateValidation(review);
    // Same for the hit tester: an in-flight test describes the
    // old rules and must not land, and a shown result is marked
    // stale instead of looking current when the user returns to
    // the Tester tab after editing rules.
    testerGate.invalidate();
    testerView = markTesterResultStale(testerView);
    // Same for the provider-entry search: results describe the
    // old draft's providers. Bump the sequence so an in-flight
    // search cannot land as current, cancel a pending debounced
    // search (it would query the not-yet-saved draft), and
    // clear the shown results/error.
    providerSearchSeq += 1;
    clearTimeout(providerSearchTimer);
    providerSearchTimer = null;
    testerView = clearProviderSearchResults(testerView);
    if (isDraftEditAction(action.type)) {
      // Shadow warnings describe the draft as loaded; any edit,
      // reorder or disable makes them stale. Clear them (and the
      // hit counts) until the next state/stats load instead of
      // showing badges for a draft that no longer exists.
      state = { ...state, shadowWarnings: [] };
      ruleStatsView = { phase: "idle", stats: null };
    }
  }
  // Sync dirty/revision/applying into the review. An edit after a preview
  // marks it stale stickily: saving (dirty back to false, new revision) or
  // validating cannot resurrect it, only a fresh preview can.
  review = syncReviewWithDraft(review, state);
  render();
  if ((isDraftEditAction(action.type) || action.type === "draft-saved") && state.dirty) {
    scheduleAutosave();
  }
}

// Draft autosave: edits persist on their own (debounced), so there is
// no manual Save step. A failed autosave surfaces as a notice and is
// retried on the next edit or when Apply saves first.
function scheduleAutosave() {
  if (editLocked() || state.loading) return;
  clearTimeout(autosaveTimer);
  autosaveTimer = setTimeout(() => {
    autosaveTimer = null;
    if (editLocked() || state.loading || !state.dirty) return;
    saveDraft().catch((error) => {
      // Duplicate-provider rejection already dispatched its notice.
      if (error?.code === "duplicate_provider_name") return;
      dispatch({
        type: "notice",
        notice: {
          level: "error",
          message: t("notice.autosaveFailed", { message: describeError(error) })
        }
      });
    });
  }, 800);
}

// After a failed restore/import the autosave timer that was cleared
// for the operation must resume, or dirty edits sit unsaved until
// the next keystroke. Only call when the draft on screen is still
// the one that should be saved (not after a successful restore or
// import whose reload failed).
function resumeAutosaveIfDirty() {
  if (state.dirty) scheduleAutosave();
}

function reportError(error) {
  dispatch({ type: "error", message: describeError(error) });
}

function render() {
  if (!dragRenderGate.request()) return;
  // The rules search input is rebuilt on every render; remember focus
  // and caret so typing in it survives the re-render it triggers.
  const searchWasFocused = document.activeElement?.id === "rs-rule-search";
  const searchCaret = searchWasFocused ? document.activeElement.selectionStart : null;
  // Provider-search results re-render the tester while the user is
  // typing in it; keep focus and caret like the rules search box.
  const testInputWasFocused =
    document.activeElement?.hasAttribute?.("data-test-input") || false;
  const testCaret = testInputWasFocused
    ? document.activeElement.selectionStart
    : null;
  content.replaceChildren();
  if (status) {
    status.textContent = state.loading ? t("status.loadingWorkspace") : "";
    status.hidden = !state.loading;
  }
  renderHeaderMeta();
  // Every notice level renders: success/warning notices (e.g. a passed
  // provider test) used to be dropped here, so Test looked like a no-op.
  errorBox.hidden = !state.notice;
  errorBox.className = `rs-alert rs-alert-${state.notice?.level || "error"}`;
  errorBox.setAttribute(
    "role", state.notice?.level === "error" ? "alert" : "status"
  );
  errorBox.setAttribute(
    "aria-live", state.notice?.level === "error" ? "assertive" : "polite"
  );
  errorBox.textContent = state.notice?.message || "";

  if (state.loading) {
    const skeleton = document.createElement("div");
    skeleton.className = "rs-loading";
    skeleton.setAttribute("role", "status");
    skeleton.setAttribute("aria-label", t("status.loadingWorkspace"));
    skeleton.innerHTML = '<span></span><span></span><span></span><span></span>';
    content.appendChild(skeleton);
    return;
  }

  const tabs = document.createElement("nav");
  tabs.className = "rs-tabs";
  tabs.setAttribute("role", "tablist");
  WORKSPACE_TABS.forEach(([id]) => {
    const label = tabLabel(id);
    const button = document.createElement("button");
    button.type = "button";
    button.dataset.tab = id;
    button.setAttribute("role", "tab");
    button.innerHTML = tabIcon(id);
    const labelSpan = document.createElement("span");
    labelSpan.textContent = label;
    button.appendChild(labelSpan);
    if (id === "about" && updateBadgeVisible(aboutView)) {
      const badge = document.createElement("span");
      badge.className = "rs-tab-badge";
      badge.setAttribute("aria-hidden", "true");
      button.appendChild(badge);
      button.setAttribute("aria-label", t("tabs.updateAvailable", { label }));
    }
    const active = state.activeTab === id;
    button.setAttribute("aria-selected", active ? "true" : "false");
    // Roving tabindex: only the active tab is in the tab order;
    // arrow keys move between tabs.
    button.tabIndex = active ? 0 : -1;
    button.addEventListener("click", () => selectTab(id, true));
    tabs.appendChild(button);
  });
  tabs.addEventListener("keydown", (event) => {
    const current = WORKSPACE_TABS.findIndex(([id]) => id === state.activeTab);
    const next = nextTabIndex(current, event.key, WORKSPACE_TABS.length);
    if (next === null) return;
    event.preventDefault();
    selectTab(WORKSPACE_TABS[next][0], true);
  });
  content.appendChild(tabs);

  if (state.activeTab === "rules") {
    content.appendChild(renderRulesWorkspace(
      {
        ...state,
        ruleStats: ruleStatsView.stats,
        loadedRuleSignatures,
        selectMode,
        selectedRuleIds,
        bulkTarget,
        editLocked: editLocked()
      },
      ruleHandlers()
    ));
  } else if (state.activeTab === "test") {
    content.appendChild(renderTesterWorkspace(
      { ...testerView, rules: state.draft.rules },
      testerHandlers(),
      {
        providerResults: testerView.providerResults,
        providerResultsQuery: testerView.providerResultsQuery,
        providerSearchError: testerView.providerSearchError
      }
    ));
  } else if (state.activeTab === "providers") {
    content.appendChild(renderProvidersWorkspace(
      { ...state, providerHealth: providerHealthView.rows },
      providerHandlers(),
      { refreshingProviders, liveProviderSignatures: liveProviderBaseline }
    ));
  } else if (state.activeTab === "library") {
    content.appendChild(renderLibraryWorkspace(state, libraryHandlers(), libraryView));
  } else if (state.activeTab === "filters") {
    content.appendChild(renderFiltersWorkspace(state, filterHandlers()));
  } else if (state.activeTab === "backups") {
    content.appendChild(renderBackupsWorkspace(backupsView, backupHandlers()));
  } else if (state.activeTab === "about") {
    content.appendChild(renderAboutWorkspace(aboutView, aboutHandlers()));
  } else {
    const placeholder = document.createElement("p");
    placeholder.className = "rs-muted";
    placeholder.textContent = t("notice.unknownWorkspace");
    content.appendChild(placeholder);
  }
  if (editLocked()) {
    // Global edit lock while an apply/restore/import runs (or after
    // a failed load): workspace controls are disabled (tab
    // navigation stays usable to watch progress), and dispatch()
    // rejects any edit action that still slips through.
    content.querySelectorAll("button, input, select, textarea").forEach((element) => {
      if (element.getAttribute("role") !== "tab") element.disabled = true;
    });
  }
  if (searchWasFocused) {
    const search = content.querySelector("#rs-rule-search");
    if (search && !search.disabled) {
      search.focus();
      if (searchCaret !== null) {
        try { search.setSelectionRange(searchCaret, searchCaret); } catch { /* search inputs may reject */ }
      }
    }
  }
  if (testInputWasFocused) {
    const testInput = content.querySelector("[data-test-input]");
    if (testInput && !testInput.disabled) {
      testInput.focus();
      if (testCaret !== null) {
        try { testInput.setSelectionRange(testCaret, testCaret); } catch { /* ignore */ }
      }
    }
  }
  restoreFocus(searchWasFocused);
  if (pendingSelectFocus) {
    const { id, source } = pendingSelectFocus;
    pendingSelectFocus = null;
    const row = findRuleRow(id);
    const target = source === "checkbox"
      ? row?.querySelector(".rs-select-checkbox")
      : row?.querySelector(".rs-rule-summary");
    if (target && !target.disabled) target.focus();
  }
  const activeTabButton = [...tabs.querySelectorAll("[data-tab]")]
    .find((button) => button.dataset.tab === state.activeTab);
  if (tabScrollPending && activeTabButton) {
    tabScrollPending = false;
    // Keep the active tab visible in the horizontally scrolling
    // tab bar on narrow screens without scrolling the page.
    activeTabButton.scrollIntoView({ block: "nearest", inline: "nearest" });
  }
  if (pendingTabFocus && activeTabButton) {
    pendingTabFocus = false;
    activeTabButton.focus();
  }
}

// Rule ids come from imported files and may contain quotes or other
// selector-hostile characters: match by dataset value, never by
// interpolating the id into a selector string.
function findRuleRow(id) {
  return [...content.querySelectorAll("[data-rule-id]")]
    .find((row) => row.dataset.ruleId === String(id)) || null;
}

function selectTab(tab, focusTab = false) {
  pendingTabFocus = focusTab;
  tabScrollPending = true;
  const enteringLibrary = shouldLoadLibrary(state.activeTab, tab);
  state = reduce(state, { type: "tab-selected", tab });
  if (enteringLibrary) {
    libraryView = { query: "", category: "all", page: 1, selected: new Set() };
  }
  render();
  if (enteringLibrary) loadLibrary();
  if (state.activeTab === "about") {
    if (!aboutView.info) loadAbout();
    if (shouldAutoCheckUpdate(aboutView)) runCheckUpdate({ auto: true });
  }
  if (state.activeTab === "rules") loadRuleStats();
  if (state.activeTab === "providers") loadProviderHealth();
  if (state.activeTab === "backups") loadBackups();
}

// --- lazy per-tab data ------------------------------------------------

async function loadRuleStats() {
  if (ruleStatsView.phase === "loading") return;
  ruleStatsView = { ...ruleStatsView, phase: "loading" };
  try {
    const response = await request("rule-stats", {}, { base: apiBase, token, cache: "no-store" });
    ruleStatsView = {
      phase: response.data?.available ? "ready" : "unavailable",
      stats: response.data?.available ? response.data : null
    };
  } catch {
    ruleStatsView = { phase: "unavailable", stats: null };
  }
  if (state.activeTab === "rules") render();
}

let providerHealthSeq = 0;
async function loadProviderHealth() {
  if (providerHealthView.phase === "loading") return;
  const seq = ++providerHealthSeq;
  providerHealthView = { ...providerHealthView, phase: "loading" };
  try {
    const response = await request("provider-health", {}, { base: apiBase, token, cache: "no-store" });
    if (seq !== providerHealthSeq) return;
    providerHealthView = { phase: "ready", rows: response.data?.providers || [] };
  } catch {
    if (seq !== providerHealthSeq) return;
    providerHealthView = { phase: "unavailable", rows: [] };
  }
  if (state.activeTab === "providers") render();
}

// Refresh one provider in the core (button rendered by providers.js
// as [data-action="refresh-provider"][data-name]). One in-flight
// refresh per provider; the notice reports the outcome and the
// health rows reload so updated counts/timestamps show.
async function refreshProvider(name, button) {
  if (!name) {
    dispatch({
      type: "notice",
      notice: { level: "error", message: t("provider.refreshMissingName") }
    });
    return;
  }
  if (refreshingProviders.has(name)) return;
  // Refresh acts on the live provider in the core, so a draft-new
  // or draft-changed provider must not refresh (the button is
  // disabled with a hint; this guards queued/delegated clicks).
  const draftProvider = state.draft.providers
    .find((provider) => provider.name === name);
  const refreshGate = providerRefreshState(
    draftProvider, liveProviderBaseline
  );
  if (!refreshGate.enabled) {
    dispatch({
      type: "notice",
      notice: { level: "warning", message: refreshGate.hint }
    });
    return;
  }
  if (editLocked()) {
    dispatch({
      type: "notice",
      notice: { level: "warning", message: t("notice.editLockedBusy") }
    });
    return;
  }
  refreshingProviders.add(name);
  const buttonHadFocus = Boolean(button) &&
    document.activeElement === button;
  if (button) {
    // Immediate spinner; re-renders during the refresh rebuild the
    // button in the same state from refreshingProviders (passed to
    // renderProvidersWorkspace), so it never flips back enabled.
    button.disabled = true;
    button.setAttribute("aria-busy", "true");
    button.setAttribute("data-refreshing", "true");
    button.classList.add("is-refreshing");
    button.innerHTML =
      '<span class="rs-spinner" aria-hidden="true"></span>' +
      t("provider.refreshing");
  }
  try {
    const response = await request(
      "provider-refresh", { name }, { base: apiBase, token }
    );
    dispatch({
      type: "notice",
      notice: {
        level: "success",
        message: response.data?.message || t("provider.refreshSuccess", { name })
      }
    });
  } catch (error) {
    dispatch({
      type: "notice",
      notice: {
        level: "error",
        message: t("provider.refreshError", {
          name, message: describeError(error)
        })
      }
    });
  }
  // Reload health either way: a failed refresh may still have
  // changed the provider's error state in the core. A health load
  // already in flight may predate the refresh, so invalidate it
  // (sequence bump) and fetch fresh. The provider stays marked
  // busy until the reload settles, so a second click cannot queue
  // a duplicate refresh behind the notice re-render.
  if (providerHealthView.phase === "loading") {
    providerHealthView = { ...providerHealthView, phase: "idle" };
    providerHealthSeq += 1;
  }
  await loadProviderHealth();
  refreshingProviders.delete(name);
  // The provider may have been edited while refreshing: only
  // re-enable in place when it still matches the live baseline;
  // a newly gated provider re-renders so the hint appears.
  const current = state.draft.providers
    .find((provider) => provider.name === name);
  const stillLive = providerRefreshState(
    current, liveProviderBaseline
  ).enabled;
  if (button?.isConnected && stillLive) {
    button.disabled = false;
    button.removeAttribute("aria-busy");
    button.removeAttribute("data-refreshing");
    button.classList.remove("is-refreshing");
    button.textContent = t("provider.refresh");
  } else if (state.activeTab === "providers") {
    // The notice/health re-renders replaced the button while the
    // name was still marked refreshing; render once more so the
    // rebuilt button leaves the disabled spinner state.
    render();
    if (buttonHadFocus) {
      [...content.querySelectorAll('[data-action="refresh-provider"]')]
        .find((candidate) => candidate.dataset.name === name)?.focus();
    }
  }
}

async function loadBackups({ keepResult = false } = {}) {
  if (backupsView.phase === "loading") return;
  // A reload (refresh or entering the tab) clears the previous
  // restore result; only the reload right after a restore keeps it.
  backupsView = {
    ...backupsView,
    phase: "loading",
    error: null,
    result: keepResult ? backupsView.result : null
  };
  if (state.activeTab === "backups") render();
  try {
    const response = await request("backups", {}, { base: apiBase, token, cache: "no-store" });
    backupsView = { ...backupsView, phase: "ready", backups: response.data?.backups || [] };
  } catch (error) {
    backupsView = { ...backupsView, phase: "error", error: describeError(error) };
  }
  if (state.activeTab === "backups") render();
}

function backupHandlers() {
  return {
    refresh: () => loadBackups(),
    diff: (backup) => {
      // Stale rows (loading/error/restoring) have disabled buttons;
      // guard here too so a queued click cannot open a stale diff.
      if (backupsView.phase !== "ready" || backupsView.restoringId) return;
      openBackupDiffDialog(backup);
    },
    restore: (backup) => openBackupRestoreDialog(backup)
  };
}

async function openBackupDiffDialog(backup) {
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog rs-dialog-wide";
  dialog.innerHTML = `
    <div class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${t("backups.diffTitle")}</h3>
        <p class="rs-muted" data-diff-summary role="status" aria-live="polite">${t("backups.loadingDiff")}</p>
      </header>
      <div class="rs-dialog-body" aria-live="polite">
        <pre class="rs-backup-diff" data-diff-body hidden></pre>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-close class="cbi-button">${t("common.close")}</button>
      </footer>
    </div>
  `;
  dialog.querySelector("[data-dialog-close]").addEventListener("click", () => dialog.close());
  dialog.addEventListener("close", () => dialog.remove());
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
  try {
    const response = await request("backup-diff", {}, {
      base: apiBase, token, cache: "no-store", query: { id: backup.id }
    });
    const diff = response.data?.diff;
    dialog.querySelector("[data-diff-summary]").textContent =
      t("backups.diffSummary", {
        time: formatBackupTime(backup.time),
        summary: backupDiffSummary(diff)
      });
    const body = dialog.querySelector("[data-diff-body]");
    if (diff?.unified) {
      body.textContent = diff.unified;
      body.hidden = false;
    }
  } catch (error) {
    dialog.querySelector("[data-diff-summary]").textContent = describeError(error);
  }
}

function openBackupRestoreDialog(backup) {
  if (editLocked() || backupsView.phase !== "ready") return;
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog";
  dialog.innerHTML = `
    <div class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${t("backups.restoreTitle")}</h3>
      </header>
      <div class="rs-dialog-body">
        <p data-restore-text></p>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button">${t("common.cancel")}</button>
        <button type="button" data-dialog-confirm class="cbi-button cbi-button-apply">${t("backups.restore")}</button>
      </footer>
    </div>
  `;
  dialog.querySelector("[data-restore-text]").textContent =
    t("backups.restoreText", { time: formatBackupTime(backup.time) }) +
    (state.revision || state.dirty
      ? t("backups.restoreDraftDiscarded")
      : "");
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  dialog.querySelector("[data-dialog-confirm]").addEventListener("click", () => {
    dialog.close("confirm");
    restoreBackup(backup).catch(reportError);
  });
  dialog.addEventListener("close", () => dialog.remove());
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
}

async function restoreBackup(backup) {
  if (editLocked() || backupsView.phase !== "ready") return;
  // Lock synchronously, before settling any pending autosave, so a
  // concurrent restore/apply/edit cannot slip into that window.
  backupsView = { ...backupsView, restoringId: backup.id, result: null };
  review = reviewState({
    applying: true, phase: "applying", message: t("backups.restoringBackup")
  });
  dispatch({ type: "apply-started" });
  clearTimeout(autosaveTimer);
  autosaveTimer = null;
  if (savePromise) {
    try { await savePromise; } catch { /* restore proceeds; backend re-checks */ }
  }
  // Named applyToken, not token: a local `token` would shadow the
  // CSRF token and send an empty one with the restore request.
  let applyToken = null;
  try {
    const response = await request("backup-restore", { id: backup.id }, { base: apiBase, token });
    applyToken = response.data?.token || null;
    if (response.data?.state === "success") {
      review = reviewState({ phase: "success", message: t("backups.restored") });
    }
  } catch (error) {
    const definitive = Boolean(error?.status && error?.code && error.code !== "request_timeout");
    if (definitive) {
      backupsView = { ...backupsView, restoringId: null, result: describeError(error) };
      review = reviewState();
      dispatch({ type: "apply-finished" });
      dispatch({ type: "notice", notice: { level: "error", message: describeError(error) } });
      resumeAutosaveIfDirty();
      return;
    }
    // Ambiguous outcome: stay locked and let apply-status decide.
    review = reviewState({
      applying: true, phase: "applying",
      message: t("backups.restoreUnknown", {
        message: describeError(error)
      })
    });
    render();
  }
  if (review.phase !== "success") {
    review = await pollApplyUntilTerminal(applyToken);
  }
  const success = review.phase === "success";
  const failureMessage = review.message;
  review = reviewState();
  dispatch({ type: "apply-finished" });
  let loaded = true;
  if (success) {
    // The restored config replaces the draft; a selection against
    // the old draft must not carry over.
    selectMode = false;
    selectedRuleIds = new Set();
    bulkTarget = "";
    loaded = await load();
  }
  const message = success
    ? loaded
      ? t("backups.restored")
      : t("backups.restoreReloadFailed")
    : failureMessage || t("backups.restoreFailed");
  backupsView = { ...backupsView, restoringId: null, result: message };
  dispatch({
    type: "notice",
    notice: {
      level: success && loaded ? "success" : "error",
      message
    }
  });
  if (!success) resumeAutosaveIfDirty();
  if (state.activeTab === "backups") loadBackups({ keepResult: true });
}

function providerHandlers() {
  // No refreshProvider handler here on purpose: refresh clicks are
  // handled once by the delegated listener in handleContentClick.
  // Passing both would refresh twice per click.
  return {
    addList: () => openRuleListDialog(),
    addProvider: () => openProviderDialog(),
    edit: (provider) => openProviderDialog(provider),
    remove: (id) => dispatch({ type: "provider-deleted", id }),
    test: (provider) => testProvider(provider)
  };
}

function testerHandlers() {
  return {
    queryChanged: (query) => {
      // A newer input invalidates any in-flight hit test: its
      // result describes the old query and must not land.
      testerGate.inputChanged(query);
      testerView = { ...testerView, query };
      scheduleProviderSearch(query);
    },
    test: (query) => runTesterTest(query)
  };
}

async function runTesterTest(query) {
  if (editLocked()) return;
  // A newer test supersedes an in-flight one (entry-row clicks and
  // Enter stay live while a test runs); the gate drops whichever
  // response is no longer current.
  const seq = testerGate.begin(query);
  testerView = {
    ...testerView, query, testing: true,
    result: null, error: null, resultStale: false
  };
  render();
  // Stale arrival: never touch query/result/error. Only clear the
  // testing flag when no newer test owns it (input moved on), and
  // re-render so the button leaves its Testing state.
  const settleStale = () => {
    if (testerGate.isLatest(seq)) {
      testerView = { ...testerView, testing: false };
      render();
    }
  };
  try {
    // Test the saved draft (unsaved edits saved first, like
    // validate); with no draft the backend tests the live file.
    await saveDraft();
    if (!testerGate.isCurrent(seq) || testerView.query !== query) {
      settleStale();
      return;
    }
    const response = await request("test-rule", { input: query }, { base: apiBase, token });
    if (!testerGate.isCurrent(seq) || testerView.query !== query) {
      settleStale();
      return;
    }
    testerView = {
      ...testerView, query, testing: false,
      result: normalizeTestResult(response.data), error: null
    };
  } catch (error) {
    if (!testerGate.isCurrent(seq) || testerView.query !== query) {
      settleStale();
      return;
    }
    testerView = {
      ...testerView, query, testing: false,
      result: null, error: describeError(error)
    };
  }
  render();
}

// Fuzzy search inside provider contents, debounced per keystroke.
// Results land in testerView and are handed to
// renderTesterWorkspace (view fields + options argument); a stale
// response for an older query never overwrites newer results.
// Failures stay local to the tester (no global notice per keystroke).
//
// The backend searches the saved draft (draft_store), so like the
// exact hit test this saves first: the 250ms search debounce beats
// the 800ms autosave debounce, and a search typed inside that dirty
// window would otherwise query the previous saved draft and land
// as current -- the later draft-saved dispatch does not clear
// results (the draft reference does not change there). A clean
// draft resolves saveDraft immediately with no request, so typing
// latency is unchanged; a failed save lands as the local search
// error instead of searching the stale saved draft.
function scheduleProviderSearch(query) {
  clearTimeout(providerSearchTimer);
  const trimmed = String(query || "").trim();
  if (!trimmed) {
    providerSearchSeq += 1;
    if (testerView.providerResults.length || testerView.providerSearchError) {
      testerView = {
        ...testerView,
        providerResults: [], providerResultsQuery: "",
        providerSearchError: null
      };
      if (state.activeTab === "test") render();
    }
    return;
  }
  // Claim the sequence at schedule time, not when the timer fires:
  // typing a newer query immediately supersedes a search still in
  // its save/request await, so it can neither issue a duplicate
  // request for the old query nor land over the newer input.
  const seq = ++providerSearchSeq;
  providerSearchTimer = setTimeout(async () => {
    // Superseded by newer input (sequence bump), a draft change
    // (dispatch bumps the sequence and clears results), or the
    // query moving on while the save was in flight.
    const superseded = () =>
      seq !== providerSearchSeq ||
      String(testerView.query || "").trim() !== trimmed;
    if (state.loading || superseded()) return;
    try {
      // Save until clean, like apply/export: an autosave already
      // in flight may predate the latest edits, and awaiting only
      // that shared promise would still search the old draft. The
      // shared savePromise keeps this to one save request; the
      // pending autosave timer later no-ops on the clean draft.
      await saveDraft();
      while (state.dirty && !state.loading && !superseded()) {
        await saveDraft();
      }
      if (state.loading || superseded()) return;
      const response = await request(
        "provider-search", { query: trimmed }, { base: apiBase, token }
      );
      if (superseded()) return;
      const data = response.data;
      const results = Array.isArray(data)
        ? data
        : data?.results || data?.entries || data?.providers || [];
      testerView = {
        ...testerView,
        providerResults: Array.isArray(results) ? results : [],
        providerResultsQuery: trimmed,
        providerSearchError: null
      };
    } catch (error) {
      // Covers the save as well as the search: on save failure no
      // provider-search request was issued against the stale
      // saved draft, and the error shows in place of results.
      if (superseded()) return;
      testerView = {
        ...testerView,
        providerResults: [],
        providerResultsQuery: trimmed,
        providerSearchError: describeError(error)
      };
    }
    if (state.activeTab === "test") render();
  }, 250);
}

// Delegated clicks for the provider refresh buttons rendered by
// providers.js -- the single refresh path (providerHandlers passes
// no refreshProvider callback, so a click cannot fire twice).
// Tester provider-entry rows are NOT delegated here: tester.js
// handles those clicks itself (queryChanged + exact test, same as
// a rule row), and a second delegated test would double-run it.
function handleContentClick(event) {
  const refreshButton = event.target.closest?.(
    '[data-action="refresh-provider"]'
  );
  if (!refreshButton || !content.contains(refreshButton)) return;
  const name = refreshButton.dataset.name || "";
  refreshProvider(name, refreshButton);
}

// Shared by the Check button and the once-per-session auto-check
// on entering About. Auto-check failure is silent: no unavailable
// message, the user can still check manually.
async function runCheckUpdate({ auto = false } = {}) {
  if (aboutView.checking) return;
  aboutView = {
    ...aboutView,
    checking: true,
    autoChecked: aboutView.autoChecked || auto,
    update: null,
    confirmingUpdate: false,
    updateResult: auto ? aboutView.updateResult : null
  };
  render();
  try {
    const response = await request("check-update", {}, { base: apiBase, token });
    // Stored intact: about.js renders update.notes (release notes)
    // from this object, so no field may be stripped here.
    const update = response.data;
    aboutView = {
      ...aboutView,
      checking: false,
      update: auto && update?.status === "unavailable" ? null : update
    };
  } catch (error) {
    aboutView = {
      ...aboutView,
      checking: false,
      update: auto ? null : { status: "unavailable", message: describeError(error) }
    };
  }
  render();
}

function aboutHandlers() {
  return {
    checkUpdate: () => runCheckUpdate(),
    requestUpdate: () => {
      if (aboutView.updating) return;
      aboutView = { ...aboutView, confirmingUpdate: true };
      render();
    },
    cancelUpdate: () => {
      aboutView = { ...aboutView, confirmingUpdate: false };
      render();
      // The dialog is rebuilt by render(); return focus to the
      // button that opened it.
      content.querySelector("[data-update-now]")?.focus();
    },
    confirmUpdate: async () => {
      if (aboutView.updating || editLocked()) return;
      aboutView = { ...aboutView, confirmingUpdate: false, updating: true, updateResult: null };
      render();
      try {
        const response = await request("self-update", {}, { base: apiBase, token });
        aboutView = {
          ...aboutView,
          updating: false,
          updateResult: {
            ok: true,
            from: response.data?.from || aboutView.update?.current || "",
            to: response.data?.to || aboutView.update?.latest || ""
          }
        };
      } catch (error) {
        aboutView = {
          ...aboutView,
          updating: false,
          updateResult: { ok: false, message: describeError(error) }
        };
      }
      render();
      (content.querySelector("[data-reload-page]") ||
        content.querySelector("[data-check-update]"))?.focus();
    },
    reloadPage: () => window.location.reload()
  };
}

async function loadAbout() {
  try {
    const response = await request("about", {}, { base: apiBase, token });
    aboutView = { ...aboutView, info: response.data };
  } catch (error) {
    reportError(error);
    return;
  }
  render();
}

function libraryHandlers() {
  return {
    refresh: () => refreshLibrary(),
    addOne: (item) => openLibraryItemDialog(item),
    addBatch: (items) => openLibraryBatchDialog(items)
  };
}

function filterHandlers() {
  return {
    edit: (filter) => {
      if (editLocked()) return;
      const value = window.prompt(t("filters.promptTitle"), filter.value)?.trim();
      if (!value || value === filter.value) return;
      dispatch({ type: "filter-edited", id: filter.id, value });
    },
    paste: (text) => dispatch({ type: "filters-pasted", text }),
    remove: (id) => dispatch({ type: "filter-deleted", id }),
    move: (id, index) => dispatch({ type: "filter-moved", id, index })
  };
}

function openProviderDialog(provider = null) {
  if (editLocked()) return;
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog";
  dialog.innerHTML = `
    <form method="dialog" class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3></h3>
        <p class="rs-muted">${t("dialog.provider.subtitle")}</p>
      </header>
      <div class="rs-dialog-body">
        <label>${t("dialog.provider.name")} <input name="name" required></label>
        <label>${t("dialog.provider.type")} <select name="type"></select></label>
        <label>${t("dialog.behavior")} <select name="behavior"></select></label>
        <label>${t("dialog.format")} <select name="format"></select></label>
        <label>${t("dialog.provider.urlOrPath")} <input name="url"></label>
        <p class="rs-muted" data-url-redacted-hint hidden>
          ${t("dialog.provider.urlRedactedHint")}
        </p>
        <label>${t("dialog.provider.interval")} <input name="interval" type="number" min="0"></label>
        <label>${t("dialog.downloadProxy")} <select name="proxy"></select></label>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button">${t("common.cancel")}</button>
        <button value="save" class="cbi-button cbi-button-apply">${t("common.save")}</button>
      </footer>
    </form>
  `;
  dialog.querySelector("h3").textContent = provider ? t("dialog.provider.edit") : t("dialog.provider.add");
  // Unknown type/behavior values get a selected "(current)" option,
  // same as format/proxy, instead of silently becoming the first
  // hardcoded option on save.
  [["type", providerTypeOptions(provider?.type)],
   ["behavior", providerBehaviorOptions(provider?.behavior)]].forEach(([name, options]) => {
    const select = dialog.querySelector(`[name="${name}"]`);
    options.forEach((optionModel) => {
      const option = document.createElement("option");
      option.value = optionModel.value;
      option.textContent = optionModel.label;
      option.selected = optionModel.selected;
      select.appendChild(option);
    });
  });
  const fields = ["name", "interval"];
  fields.forEach((name) => {
    const field = dialog.querySelector(`[name="${name}"]`);
    if (provider?.[name] !== undefined) field.value = provider[name];
  });
  const formatSelect = dialog.querySelector('[name="format"]');
  providerFormatOptions(provider?.format).forEach((optionModel) => {
    const option = document.createElement("option");
    option.value = optionModel.value;
    option.textContent = optionModel.value;
    option.selected = optionModel.selected;
    formatSelect.appendChild(option);
  });
  dialog.querySelector('[name="url"]').value = provider
    ? (provider.type === "file" ? provider.path || "" : provider.url || "")
    : "";
  if (provider?.url_redacted) {
    dialog.querySelector("[data-url-redacted-hint]").hidden = false;
  }
  appendTargetOptions(
    dialog.querySelector('[name="proxy"]'),
    provider ? provider.proxy || "" : "DIRECT"
  );
  if (!provider) {
    dialog.querySelector('[name="interval"]').value = "86400";
  }
  dialog.addEventListener("close", () => {
    if (dialog.returnValue !== "save") return;
    const form = new FormData(dialog.querySelector("form"));
    const changes = providerChangesFromForm({
      name: form.get("name"),
      type: form.get("type"),
      behavior: form.get("behavior"),
      format: form.get("format"),
      url: form.get("url"),
      interval: form.get("interval"),
      proxy: form.get("proxy")
    }, provider);
    if (provider) {
      dispatch({ type: "provider-edited", id: provider.id, changes });
    } else {
      dispatch({
        type: "provider-added",
        provider: {
          id: `provider-${Date.now()}`,
          extra: {},
          payload: [],
          ...changes
        }
      });
    }
  });
  dialog.addEventListener("close", () => dialog.remove(), { once: true });
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
  dialog.querySelector('[name="name"]').focus();
}

function appendTargetOptions(target, selected, placeholder = "") {
  // targetOptions preserves an unknown current target (REJECT-DROP, PASS,
  // a group the controller did not return, ...) as a selected option so
  // editing an unrelated field never silently rewrites it.
  targetOptions(state.groups, selected, placeholder).forEach((optionModel) => {
    const option = document.createElement("option");
    option.value = optionModel.value;
    option.textContent = optionModel.label;
    option.selected = optionModel.selected;
    option.disabled = optionModel.disabled;
    target.appendChild(option);
  });
}

function appendRulePositionOptions(container) {
  const options = [
    ["top", t("dialog.top")],
    ["bottom", t("dialog.bottom")]
  ];
  if (state.draft.rules.length) options.push(["before", t("dialog.beforeRule")]);
  options.forEach(([value, label]) => {
    const option = document.createElement("option");
    option.value = value;
    option.textContent = label;
    container.appendChild(option);
  });
}

function appendBeforeRuleOptions(container) {
  state.draft.rules.forEach((rule) => {
    const option = document.createElement("option");
    option.value = rule.id;
    option.textContent = `${rule.type} ${rule.payload} → ${rule.target || t("rules.noTarget")}`;
    container.appendChild(option);
  });
}

function openRuleListDialog() {
  if (editLocked()) return;
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog rs-dialog-wide";
  dialog.innerHTML = `
    <form method="dialog" class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${t("dialog.list.addTitle")}</h3>
        <p class="rs-muted">${t("dialog.list.subtitle")}</p>
      </header>
      <div class="rs-dialog-body">
        <label>
          ${t("dialog.list.urlLabel")}
          <input name="list-url" type="url" inputmode="url" placeholder="https://example.com/rules.yaml" required>
        </label>
        <div class="rs-field-row">
          <label>
            ${t("dialog.targetGroup")}
            <select name="target" required></select>
          </label>
          <label>
            ${t("dialog.insertPosition")}
            <select name="position">
              <option value="top">${t("dialog.top")}</option>
              <option value="bottom">${t("dialog.bottom")}</option>
              ${state.draft.rules.length ? `<option value="before">${t("dialog.beforeRule")}</option>` : ""}
            </select>
          </label>
        </div>
        <label class="rs-before-rule" hidden>
          ${t("dialog.insertBefore")}
          <select name="before-rule"></select>
        </label>
        <div class="rs-source-actions">
          <button class="cbi-button" type="button" data-test-url>${t("dialog.list.testUrl")}</button>
          <span class="rs-form-status" data-test-status>${t("dialog.list.testOptional")}</span>
        </div>
        <details class="rs-advanced">
          <summary>${t("dialog.advancedOptions")}</summary>
          <div class="rs-advanced-body">
            <label>${t("dialog.list.displayName")} <input name="name" required></label>
            <div class="rs-field-row">
              <label>
                ${t("dialog.behavior")}
                <select name="behavior">
                  <option value="classical">classical</option>
                  <option value="domain">domain</option>
                  <option value="ipcidr">ipcidr</option>
                </select>
              </label>
              <label>
                ${t("dialog.format")}
                <select name="format">
                  <option value="yaml">yaml</option>
                  <option value="text">text</option>
                  <option value="mrs">mrs</option>
                </select>
              </label>
            </div>
            <div class="rs-field-row">
              <label>${t("dialog.intervalSeconds")} <input name="interval" type="number" min="0" value="86400"></label>
              <label>${t("dialog.downloadProxy")} <select name="proxy"></select></label>
            </div>
            <div class="rs-path-preview">
              ${t("dialog.list.providerPath")}
              <code data-path-preview></code>
            </div>
          </div>
        </details>
        <p class="rs-form-error" data-form-error hidden></p>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button">${t("common.cancel")}</button>
        <button value="save" class="cbi-button cbi-button-apply">${t("dialog.addToDraft")}</button>
      </footer>
    </form>
  `;

  const form = dialog.querySelector("form");
  const urlInput = dialog.querySelector('[name="list-url"]');
  const nameInput = dialog.querySelector('[name="name"]');
  const formatInput = dialog.querySelector('[name="format"]');
  const targetInput = dialog.querySelector('[name="target"]');
  const positionInput = dialog.querySelector('[name="position"]');
  const beforeLabel = dialog.querySelector(".rs-before-rule");
  const beforeInput = dialog.querySelector('[name="before-rule"]');
  const pathPreview = dialog.querySelector("[data-path-preview]");
  const errorBox = dialog.querySelector("[data-form-error]");
  const testStatus = dialog.querySelector("[data-test-status]");
  let nameTouched = false;
  let formatTouched = false;
  let inferred = null;

  appendTargetOptions(targetInput);
  appendTargetOptions(dialog.querySelector('[name="proxy"]'), "DIRECT");
  state.draft.rules.forEach((rule) => {
    const option = document.createElement("option");
    option.value = rule.id;
    option.textContent = `${rule.type} ${rule.payload} → ${rule.target || t("rules.noTarget")}`;
    beforeInput.appendChild(option);
  });

  function updatePath() {
    pathPreview.textContent = buildRuleListPath(nameInput.value, formatInput.value);
  }

  function showError(message = "") {
    errorBox.hidden = !message;
    errorBox.textContent = message;
  }

  function applyInference() {
    inferred = inspectRuleListUrl(urlInput.value);
    if (!inferred.valid) {
      showError(urlInput.value.trim() ? inferred.error : "");
      updatePath();
      return;
    }
    showError("");
    if (!nameTouched) nameInput.value = inferred.name;
    // A manually chosen format wins over URL inference, including on
    // the submit-time re-inference.
    if (!formatTouched) formatInput.value = inferred.format;
    updatePath();
  }

  function currentProvider() {
    if (!inferred?.valid) return null;
    const name = nameInput.value.trim();
    const format = formatInput.value;
    return {
      id: `provider-${Date.now()}-${Math.random().toString(16).slice(2)}`,
      name,
      type: "http",
      behavior: dialog.querySelector('[name="behavior"]').value,
      format,
      url: inferred.url,
      path: buildRuleListPath(name, format),
      interval: Number(dialog.querySelector('[name="interval"]').value || 0),
      proxy: dialog.querySelector('[name="proxy"]').value.trim(),
      extra: {}
    };
  }

  function validateProvider(provider) {
    if (!provider) return inspectRuleListUrl(urlInput.value).error || t("dialog.list.enterUrl");
    if (!provider.name) return t("dialog.list.displayNameRequired");
    if (!/^[A-Za-z0-9._-]+$/.test(provider.path.split("/").pop() || "")) {
      return t("dialog.list.displayNameFilename");
    }
    return findRuleListConflict(provider, state.draft.providers)?.message || "";
  }

  urlInput.addEventListener("input", applyInference);
  nameInput.addEventListener("input", () => {
    nameTouched = nameInput.value.trim() !== (inferred?.name || "");
    updatePath();
  });
  formatInput.addEventListener("change", () => {
    formatTouched = formatInput.value !== (inferred?.format || "");
    updatePath();
  });
  positionInput.addEventListener("change", () => {
    beforeLabel.hidden = positionInput.value !== "before";
  });

  dialog.querySelector("[data-test-url]").addEventListener("click", async () => {
    const provider = currentProvider();
    const error = validateProvider(provider);
    if (error) {
      testStatus.textContent = error;
      testStatus.dataset.level = "error";
      return;
    }
    testStatus.textContent = t("dialog.list.testingUrl");
    testStatus.dataset.level = "pending";
    try {
      const response = await request("test-provider", { provider }, { base: apiBase, token });
      if (response.data.status === "ok") {
        testStatus.textContent = t("dialog.list.urlValid", { count: response.data.rule_count });
        testStatus.dataset.level = "success";
      } else {
        testStatus.textContent = t("dialog.list.testWarning", { message: response.data.message || t("dialog.list.sourceUntestable") });
        testStatus.dataset.level = "warning";
      }
    } catch (errorObject) {
      testStatus.textContent = t("dialog.list.testWarning", { message: errorObject.message });
      testStatus.dataset.level = "warning";
    }
  });

  form.addEventListener("submit", (event) => {
    if (event.submitter?.value !== "save") return;
    applyInference();
    const provider = currentProvider();
    const error = validateProvider(provider);
    if (error) {
      event.preventDefault();
      showError(error);
      return;
    }
    if (!targetInput.value) {
      event.preventDefault();
      showError(t("dialog.chooseTargetGroup"));
      return;
    }
    if (positionInput.value === "before" && !beforeInput.value) {
      event.preventDefault();
      showError(t("dialog.chooseInsertBefore"));
      return;
    }
    dispatch({
      type: "list-added",
      provider,
      target: targetInput.value,
      position: {
        mode: positionInput.value,
        beforeId: beforeInput.value
      }
    });
  });

  dialog.addEventListener("close", () => dialog.remove());
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  applyInference();
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
  urlInput.focus();
}

function openLibraryItemDialog(item) {
  if (editLocked()) return;
  const variants = libraryVariants(item);
  const available = variants.find((variant) =>
    !isLibraryVariantInstalled(item, variant.id, state.draft.providers)
  );
  if (!available) return;

  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog rs-dialog-wide rs-library-dialog";
  dialog.innerHTML = `
    <form method="dialog" class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${escapeLibraryHtml(t("dialog.library.addItem", { title: item.title || item.name }))}</h3>
        <p class="rs-muted">${t("dialog.library.creates")}</p>
      </header>
      <div class="rs-dialog-body">
        <div class="rs-library-source-summary">
          <strong>${escapeLibraryHtml(item.title || item.name)}</strong>
          <code>${escapeLibraryHtml(item.source_path)}</code>
        </div>
        <div class="rs-field-row">
          <label>
            ${t("dialog.variant")}
            <select name="variant" required></select>
          </label>
          <label>
            ${t("dialog.targetGroup")}
            <select name="target" required></select>
          </label>
        </div>
        <div class="rs-field-row">
          <label>
            ${t("dialog.insertPosition")}
            <select name="position"></select>
          </label>
          <label class="rs-before-rule" hidden>
            ${t("dialog.insertBefore")}
            <select name="before-rule"></select>
          </label>
        </div>
        <div class="rs-library-provider-preview">
          <span>${t("dialog.providerLabel")}</span>
          <strong data-provider-name></strong>
          <code data-provider-path></code>
        </div>
        <details class="rs-advanced">
          <summary>${t("dialog.downloadOptions")}</summary>
          <div class="rs-advanced-body">
            <div class="rs-field-row">
              <label>${t("dialog.intervalSeconds")} <input name="interval" type="number" min="0" value="86400"></label>
              <label>${t("dialog.downloadProxy")} <select name="proxy"></select></label>
            </div>
          </div>
        </details>
        <div class="rs-source-actions">
          <button class="cbi-button" type="button" data-test-source>${t("dialog.library.testSource")}</button>
          <span class="rs-form-status" data-test-status>${t("dialog.library.sourceTestOptional")}</span>
        </div>
        <p class="rs-form-error" data-form-error hidden></p>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button">${t("common.cancel")}</button>
        <button value="save" class="cbi-button cbi-button-apply">${t("dialog.addToDraft")}</button>
      </footer>
    </form>
  `;

  const form = dialog.querySelector("form");
  const variantInput = dialog.querySelector('[name="variant"]');
  const targetInput = dialog.querySelector('[name="target"]');
  const positionInput = dialog.querySelector('[name="position"]');
  const beforeLabel = dialog.querySelector(".rs-before-rule");
  const beforeInput = dialog.querySelector('[name="before-rule"]');
  const proxyInput = dialog.querySelector('[name="proxy"]');
  const intervalInput = dialog.querySelector('[name="interval"]');
  const providerName = dialog.querySelector("[data-provider-name]");
  const providerPath = dialog.querySelector("[data-provider-path]");
  const errorBox = dialog.querySelector("[data-form-error]");
  const testStatus = dialog.querySelector("[data-test-status]");

  variants.forEach((variant) => {
    const installed = isLibraryVariantInstalled(item, variant.id, state.draft.providers);
    const option = document.createElement("option");
    option.value = variant.id;
    option.textContent = installed ? t("dialog.library.variantInstalled", { label: variant.label }) : variant.label;
    option.disabled = installed;
    option.selected = variant.id === available.id;
    variantInput.appendChild(option);
  });
  appendTargetOptions(
    targetInput,
    suggestLibraryTarget(item, state.groups),
    t("dialog.chooseTargetGroupEllipsis")
  );
  appendRulePositionOptions(positionInput);
  appendBeforeRuleOptions(beforeInput);
  appendTargetOptions(proxyInput, defaultLibraryDownloadProxy(state.groups));

  function currentProvider() {
    const provider = createLibraryProvider(item, variantInput.value, proxyInput.value.trim());
    provider.interval = Number(intervalInput.value || 0);
    return provider;
  }

  function updateProviderPreview() {
    const provider = currentProvider();
    providerName.textContent = provider.name;
    providerPath.textContent = provider.path;
  }

  function showError(message = "") {
    errorBox.hidden = !message;
    errorBox.textContent = message;
  }

  variantInput.addEventListener("change", updateProviderPreview);
  positionInput.addEventListener("change", () => {
    beforeLabel.hidden = positionInput.value !== "before";
  });

  dialog.querySelector("[data-test-source]").addEventListener("click", async () => {
    const provider = currentProvider();
    testStatus.textContent = t("dialog.library.testingSource");
    testStatus.dataset.level = "pending";
    try {
      const response = await request("test-provider", { provider }, { base: apiBase, token });
      testStatus.textContent = response.data.status === "ok"
        ? t("dialog.library.sourceValid", { count: response.data.rule_count })
        : t("dialog.library.warning", {
            message: response.data.message || t("dialog.list.sourceUntestable")
          });
      testStatus.dataset.level = response.data.status === "ok" ? "success" : "warning";
    } catch (error) {
      testStatus.textContent = t("dialog.library.warning", { message: error.message });
      testStatus.dataset.level = "warning";
    }
  });

  form.addEventListener("submit", (event) => {
    if (event.submitter?.value !== "save") return;
    const provider = currentProvider();
    const conflict = findLibraryProviderConflict(provider, state.draft.providers);
    if (conflict) {
      event.preventDefault();
      showError(conflict.message);
      return;
    }
    if (!targetInput.value) {
      event.preventDefault();
      showError(t("dialog.chooseTargetGroup"));
      targetInput.focus();
      return;
    }
    if (positionInput.value === "before" && !beforeInput.value) {
      event.preventDefault();
      showError(t("dialog.chooseInsertBefore"));
      return;
    }
    dispatch({
      type: "list-added",
      provider,
      target: targetInput.value,
      position: {
        mode: positionInput.value,
        beforeId: beforeInput.value
      }
    });
  });

  dialog.addEventListener("close", () => dialog.remove());
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  updateProviderPreview();
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
  if (!targetInput.value) targetInput.focus();
}

function openLibraryBatchDialog(items) {
  if (editLocked()) return;
  if (!items.length) return;
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog rs-dialog-wide rs-library-batch-dialog";
  dialog.innerHTML = `
    <form method="dialog" class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${t("dialog.library.addCount", { count: items.length })}</h3>
        <p class="rs-muted">${t("dialog.library.batchSubtitle")}</p>
      </header>
      <div class="rs-dialog-body">
        <div class="rs-library-batch-list"></div>
        <div class="rs-field-row">
          <label>
            ${t("dialog.insertPosition")}
            <select name="position"></select>
          </label>
          <label class="rs-before-rule" hidden>
            ${t("dialog.insertBefore")}
            <select name="before-rule"></select>
          </label>
        </div>
        <div class="rs-field-row">
          <label>${t("dialog.intervalSeconds")} <input name="interval" type="number" min="0" value="86400"></label>
          <label>${t("dialog.downloadProxy")} <select name="proxy"></select></label>
        </div>
        <p class="rs-form-error" data-form-error hidden></p>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button">${t("common.cancel")}</button>
        <button value="save" class="cbi-button cbi-button-apply">${t("dialog.library.addAll")}</button>
      </footer>
    </form>
  `;

  const form = dialog.querySelector("form");
  const list = dialog.querySelector(".rs-library-batch-list");
  const positionInput = dialog.querySelector('[name="position"]');
  const beforeLabel = dialog.querySelector(".rs-before-rule");
  const beforeInput = dialog.querySelector('[name="before-rule"]');
  const proxyInput = dialog.querySelector('[name="proxy"]');
  const intervalInput = dialog.querySelector('[name="interval"]');
  const errorBox = dialog.querySelector("[data-form-error]");
  const rows = [];

  items.forEach((item, index) => {
    const row = document.createElement("div");
    row.className = "rs-library-batch-row";
    row.dataset.index = String(index);
    const variants = libraryVariants(item).filter((variant) =>
      !isLibraryVariantInstalled(item, variant.id, state.draft.providers)
    );
    row.innerHTML = `
      <div class="rs-library-batch-title">
        <strong>${escapeLibraryHtml(item.title || item.name)}</strong>
        <code>${escapeLibraryHtml(item.source_path)}</code>
      </div>
      <label>${t("dialog.variant")} <select data-variant></select></label>
      <label>${t("dialog.target")} <select data-target required></select></label>
      <p class="rs-library-row-error" hidden></p>
    `;
    const variantSelect = row.querySelector("[data-variant]");
    variants.forEach((variant) => {
      const option = document.createElement("option");
      option.value = variant.id;
      option.textContent = variant.label;
      variantSelect.appendChild(option);
    });
    if (!variants.length) {
      const option = document.createElement("option");
      option.value = "";
      option.textContent = t("common.installed");
      variantSelect.appendChild(option);
      variantSelect.disabled = true;
    }
    appendTargetOptions(
      row.querySelector("[data-target]"),
      suggestLibraryTarget(item, state.groups),
      t("bulk.chooseTarget")
    );
    list.appendChild(row);
    rows.push({ item, row, variantSelect, targetSelect: row.querySelector("[data-target]") });
  });

  appendRulePositionOptions(positionInput);
  appendBeforeRuleOptions(beforeInput);
  appendTargetOptions(proxyInput, defaultLibraryDownloadProxy(state.groups));

  function showError(message = "", row = null) {
    errorBox.hidden = !message;
    errorBox.textContent = message;
    rows.forEach((entry) => {
      entry.row.classList.toggle("has-error", entry.row === row);
      const rowError = entry.row.querySelector(".rs-library-row-error");
      rowError.hidden = entry.row !== row;
      rowError.textContent = entry.row === row ? message : "";
    });
  }

  positionInput.addEventListener("change", () => {
    beforeLabel.hidden = positionInput.value !== "before";
  });

  form.addEventListener("submit", (event) => {
    if (event.submitter?.value !== "save") return;
    const entries = [];
    const seenProviders = [...state.draft.providers];
    for (const entry of rows) {
      if (!entry.variantSelect.value) {
        event.preventDefault();
        showError(t("dialog.library.noUninstalledVariant"), entry.row);
        return;
      }
      if (!entry.targetSelect.value) {
        event.preventDefault();
        showError(t("dialog.library.chooseTargetForRule"), entry.row);
        entry.targetSelect.focus();
        return;
      }
      const provider = createLibraryProvider(
        entry.item,
        entry.variantSelect.value,
        proxyInput.value.trim()
      );
      provider.interval = Number(intervalInput.value || 0);
      const conflict = findLibraryProviderConflict(provider, seenProviders);
      if (conflict) {
        event.preventDefault();
        showError(conflict.message, entry.row);
        return;
      }
      seenProviders.push(provider);
      entries.push({ provider, target: entry.targetSelect.value });
    }
    if (positionInput.value === "before" && !beforeInput.value) {
      event.preventDefault();
      showError(t("dialog.chooseInsertBefore"));
      return;
    }
    dispatch({
      type: "library-items-added",
      entries,
      position: {
        mode: positionInput.value,
        beforeId: beforeInput.value
      }
    });
  });

  dialog.addEventListener("close", () => dialog.remove());
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
}

async function testProvider(provider) {
  try {
    const response = await request("test-provider", { provider }, { base: apiBase, token });
    dispatch({ type: "provider-tested", result: response.data });
  } catch (error) {
    reportError(error);
  }
}

function ruleHandlers() {
  return {
    add: () => openRuleDialog(),
    edit: (rule) => openRuleDialog(rule),
    toggle: (id) => dispatch({ type: "rule-toggled", id }),
    remove: (id) => dispatch({ type: "rule-deleted", id }),
    move: (id, index) => dispatch({ type: "rule-moved", id, index }),
    // Drop resolution reads the live draft, not the render-time
    // closure: the draft can be replaced under an active drag.
    currentRules: () => state.draft.rules,
    dragStart: () => {
      noticeAtDragStart = state.notice;
      dragRenderGate.begin();
    },
    dragEnd: (cancelled) => {
      if (cancelled) {
        dispatch({
          type: "notice",
          // Preserve a notice queued during the drag (autosave
          // error) instead of overwriting it unseen.
          notice: resolveDragCancelNotice(
            state.notice, noticeAtDragStart, t("rules.dragCancelled")
          )
        });
      }
      noticeAtDragStart = null;
      // Flush the render queued during the drag (autosave/stats/
      // health arrivals, the drop commit, or the cancel notice).
      if (dragRenderGate.end()) render();
    },
    search: (query) => dispatch({ type: "rule-search", query }),
    refresh: () => render(),
    toggleSelectMode: () => {
      selectMode = !selectMode;
      if (!selectMode) {
        selectedRuleIds = new Set();
        bulkTarget = "";
      }
      render();
    },
    toggleSelected: (id, source) => {
      selectedRuleIds = new Set(selectedRuleIds);
      if (selectedRuleIds.has(id)) selectedRuleIds.delete(id);
      else selectedRuleIds.add(id);
      // The row is rebuilt by render(); restore focus to the
      // control that was toggled instead of dropping it to <body>.
      pendingSelectFocus = { id, source };
      render();
    },
    bulkTargetChanged: (target) => {
      bulkTarget = target;
    },
    batch: (operation) => {
      if (!selectedRuleIds.size || editLocked()) return;
      if (operation.kind === "set-target" && !operation.target) {
        dispatch({
          type: "notice",
          notice: { level: "warning", message: t("notice.chooseBulkTarget") }
        });
        return;
      }
      if (operation.kind === "delete") {
        const visibleIds = new Set(
          filterRules(state.draft.rules, state.ruleQuery).map((rule) => rule.id)
        );
        const hidden = [...selectedRuleIds]
          .filter((id) => !visibleIds.has(id)).length;
        if (!window.confirm(
          batchDeleteConfirmMessage(selectedRuleIds.size, hidden)
        )) return;
      }
      const count = selectedRuleIds.size;
      const draftBefore = state.draft;
      // One dispatch = one draft mutation = one autosave.
      dispatch({ type: "rules-batch", ids: [...selectedRuleIds], operation });
      const changed = state.draft !== draftBefore;
      dispatch({
        type: "notice",
        notice: batchFeedbackMessage(operation, count, changed)
      });
      // Keep keyboard focus in the bulk bar after the re-render.
      content.querySelector("[data-bulk-done]")?.focus();
    },
    exportDraft: () => exportDraft().catch(reportError),
    importDraft: (file) => importDraftFile(file).catch(reportError)
  };
}

async function exportDraft() {
  if (editLocked()) return;
  // Export what is on screen: settle unsaved edits into the draft
  // first (the backend exports the saved draft or live config).
  await saveDraft();
  while (state.dirty) await saveDraft();
  const response = await request("draft-export", {}, { base: apiBase, token, cache: "no-store" });
  const text = JSON.stringify(response.data, null, 2);
  const blob = new Blob([text], { type: "application/json" });
  // The export envelope reports its own size_bytes /
  // import_limit_bytes / exceeds_import_limit; prefer those over
  // the client-measured blob size (fallback for older envelopes).
  // An export over the import limit cannot be re-imported, and
  // the redaction scope is narrower than "secrets are redacted"
  // (ordinary fields go as typed). Both are stated before the
  // download, not discovered later.
  if (!window.confirm(exportConfirmMessage(blob.size, response.data))) {
    dispatch({
      type: "notice",
      notice: { level: "warning", message: t("dialog.export.cancelled") }
    });
    return;
  }
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = "openclash-rules-studio-draft.json";
  document.body.appendChild(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
  dispatch({ type: "notice", notice: exportNotice(blob.size, response.data) });
}

async function importDraftFile(file) {
  if (editLocked()) return;
  if (file.size > MAX_IMPORT_BYTES) {
    dispatch({
      type: "notice",
      notice: { level: "error", message: t("dialog.import.tooLarge") }
    });
    return;
  }
  let parsed;
  try {
    parsed = JSON.parse(await file.text());
  } catch {
    dispatch({
      type: "notice",
      notice: { level: "error", message: t("dialog.import.invalidJson") }
    });
    return;
  }
  const draft = parsed?.draft && typeof parsed.draft === "object" ? parsed.draft : parsed;
  const counts = ["rules", "providers", "fake_ip_filters"]
    .map((key) => Array.isArray(draft?.[key]) ? draft[key].length : 0);
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog";
  dialog.innerHTML = `
    <div class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${t("dialog.import.title")}</h3>
      </header>
      <div class="rs-dialog-body">
        <p data-import-text></p>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button">${t("common.cancel")}</button>
        <button type="button" data-dialog-confirm class="cbi-button cbi-button-apply">${t("dialog.import.replace")}</button>
      </footer>
    </div>
  `;
  dialog.querySelector("[data-import-text]").textContent =
    t("dialog.import.text", {
      rules: counts[0], providers: counts[1], filters: counts[2]
    });
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  dialog.querySelector("[data-dialog-confirm]").addEventListener("click", () => {
    dialog.close("confirm");
    performDraftImport(parsed).catch(reportError);
  });
  dialog.addEventListener("close", () => dialog.remove());
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
}

async function performDraftImport(parsed) {
  if (editLocked()) return;
  // Lock editing/apply/restore for the whole import: edits made
  // while it runs would be silently replaced by the imported draft.
  importingDraft = true;
  clearTimeout(autosaveTimer);
  autosaveTimer = null;
  render();
  let failure = null;
  let loaded = true;
  let summary = {};
  try {
    if (savePromise) {
      try { await savePromise; } catch { /* import replaces the draft anyway */ }
    }
    // Bind the import to the draft revision on screen (null = no
    // saved draft), captured after any in-flight autosave settles
    // so our own save does not look like a conflict. If a
    // concurrent autosave or another tab moves the draft after
    // this, the backend refuses with draft_revision instead of
    // silently overwriting that newer draft.
    const baseRevision = state.revision ?? null;
    const response = await request(
      "draft-import",
      { draft: parsed, base_revision: baseRevision },
      { base: apiBase, token }
    );
    summary = response.data?.summary || {};
    selectMode = false;
    selectedRuleIds = new Set();
    bulkTarget = "";
    loaded = await load();
  } catch (error) {
    failure = error;
  } finally {
    importingDraft = false;
  }
  if (failure) {
    if (failure.code === "draft_revision") {
      // The draft moved after the import was confirmed (concurrent
      // autosave or another tab): nothing was imported. Refresh
      // the workspace to the latest draft so a retry binds to the
      // new revision -- unless unsaved local edits are on screen,
      // which a reload would discard; those stay put and the
      // notice tells the user to reload before retrying. Autosave
      // is not resumed against the stale revision either way.
      const attemptedRefresh = !state.dirty;
      const refreshed = attemptedRefresh ? await load() : false;
      dispatch({
        type: "notice",
        notice: {
          level: "error",
          message: refreshed
            ? t("dialog.import.stoppedRefreshed")
            : attemptedRefresh
              ? t("dialog.import.stoppedReloadFailed")
              : t("dialog.import.stoppedUnsaved")
        }
      });
      return;
    }
    dispatch({
      type: "notice",
      notice: {
        level: "error",
        message: t("dialog.import.failed", {
          message: describeError(failure)
        })
      }
    });
    // The import did not replace the draft, so dirty edits still
    // need their autosave.
    resumeAutosaveIfDirty();
    return;
  }
  dispatch({
    type: "notice",
    notice: loaded
      ? {
          level: "success",
          message: t("dialog.import.imported", {
            rules: summary.rules ?? 0,
            providers: summary.providers ?? 0,
            filters: summary.fake_ip_filters ?? 0
          })
        }
      : {
          level: "error",
          message: t("dialog.import.importedReloadFailed")
        }
  });
}

function openRuleDialog(rule = null) {
  if (editLocked()) return;
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog";
  dialog.setAttribute("aria-modal", "true");
  dialog.innerHTML = `
    <form method="dialog" class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3></h3>
        <p class="rs-muted" data-rule-dialog-note></p>
      </header>
      <div class="rs-dialog-body">
        <label><span data-label="type"></span> <select name="type" required></select></label>
        <label><span data-label="payload"></span> <input name="payload" required></label>
        <label><span data-label="target"></span> <select name="target"></select></label>
      </div>
      <footer class="rs-dialog-actions">
        <button type="button" data-dialog-cancel class="cbi-button"></button>
        <button value="save" class="cbi-button cbi-button-apply"></button>
      </footer>
    </form>
  `;
  dialog.querySelector("h3").textContent =
    rule ? t("dialog.rule.edit") : t("dialog.rule.add");
  dialog.querySelector("[data-rule-dialog-note]").textContent =
    t("dialog.rule.evaluated");
  dialog.querySelector('[data-label="type"]').textContent = t("dialog.rule.type");
  dialog.querySelector('[data-label="payload"]').textContent = t("dialog.rule.payload");
  dialog.querySelector('[data-label="target"]').textContent = t("dialog.rule.target");
  dialog.querySelector("[data-dialog-cancel]").textContent = t("common.cancel");
  dialog.querySelector('[value="save"]').textContent = t("common.save");
  const type = dialog.querySelector('[name="type"]');
  const currentType = rule === null ? "DOMAIN-SUFFIX" : rule.type ?? "";
  ruleTypeOptions(currentType).forEach((optionModel) => {
    const option = document.createElement("option");
    option.value = optionModel.value;
    option.textContent = optionModel.label;
    option.selected = optionModel.selected;
    option.disabled = optionModel.disabled;
    type.appendChild(option);
  });
  dialog.querySelector('[name="payload"]').value = rule?.payload || "";
  const target = dialog.querySelector('[name="target"]');
  appendTargetOptions(target, rule?.target);

  dialog.addEventListener("close", () => {
    if (dialog.returnValue !== "save") return;
    const form = new FormData(dialog.querySelector("form"));
    const changes = {
      type: form.get("type"),
      payload: form.get("payload").trim(),
      target: form.get("target")
    };
    if (rule) {
      dispatch({ type: "rule-edited", id: rule.id, changes });
    } else {
      dispatch({
        type: "rule-added",
        rule: {
          id: `rule-${Date.now()}-${Math.random().toString(16).slice(2)}`,
          enabled: true,
          options: [],
          ...changes
        }
      });
    }
  });
  dialog.addEventListener("close", () => dialog.remove(), { once: true });
  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close("cancel"));
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
  dialog.querySelector('[name="payload"]').focus();
}

// Shared dialog wiring: aria-labelledby from the dialog heading,
// focus trapped inside, and focus restored to the triggering
// control on close (when it is still in the document and enabled;
// re-renders during restore/import may have replaced it).
function trapFocus(dialog) {
  const trigger = document.activeElement;
  const heading = dialog.querySelector("h3");
  if (heading) {
    if (!heading.id) heading.id = `rs-dialog-title-${++dialogSeq}`;
    dialog.setAttribute("aria-labelledby", heading.id);
  }
  dialog.setAttribute("aria-modal", "true");
  dialog.addEventListener("close", () => {
    if (trigger?.isConnected && !trigger.disabled &&
        typeof trigger.focus === "function") {
      trigger.focus();
    } else if (!document.activeElement ||
        document.activeElement === document.body) {
      // The trigger was replaced by a re-render (e.g. saving from a
      // dialog): land on the active tab instead of nowhere, unless
      // the save already restored focus to a row.
      content.querySelector('[data-tab][aria-selected="true"]')?.focus();
    }
  });
  dialog.addEventListener("keydown", (event) => {
    if (event.key !== "Tab") return;
    const focusable = [...dialog.querySelectorAll("button, input, select, textarea, a[href], details > summary")].filter((element) => !element.disabled);
    if (!focusable.length) return;
    const first = focusable[0];
    const last = focusable[focusable.length - 1];
    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault();
      last.focus();
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault();
      first.focus();
    }
  });
}

function restoreFocus(searchFocused) {
  if (!state.focusRuleId) return;
  const ruleId = state.focusRuleId;
  // Consume the target on this render either way: leaving it set made
  // every later render (autosave, search typing) steal focus back to
  // the rule row. When the search box holds focus, it keeps it.
  state = reduce(state, { type: "focus-restored" });
  if (searchFocused) return;
  findRuleRow(ruleId)?.querySelector(".rs-rule-summary")?.focus();
}

function refreshLibrary() {
  loadLibrary();
}

async function loadLibrary() {
  const requestId = ++libraryRequestId;
  libraryView.selected = new Set();
  dispatch({ type: "library-loading" });
  try {
    const response = await request("library", {}, {
      base: apiBase,
      token,
      cache: "no-store"
    });
    if (requestId !== libraryRequestId) return;
    dispatch({ type: "library-loaded", catalog: response.data });
  } catch (error) {
    if (requestId !== libraryRequestId) return;
    dispatch({ type: "library-error", message: error.message });
  }
}

let savePromise = null;

// Concurrent saves (double-click, Validate/Preview racing the Save button)
// share one in-flight request instead of conflicting on revision.
function saveDraft() {
  if (state.loading) {
    // Initial load has not finished: the draft is still the empty
    // placeholder and saving it would overwrite the saved draft.
    return Promise.resolve(null);
  }
  if (editLocked()) {
    return Promise.reject(new Error(t("dialog.savingLocked")));
  }
  const duplicate = duplicateProviderName(state.draft.providers);
  if (duplicate) {
    const message = t("notice.duplicateProviderSave", { name: duplicate });
    dispatch({
      type: "notice",
      notice: { level: "error", code: "duplicate_provider_name", message }
    });
    const error = new Error(message);
    error.code = "duplicate_provider_name";
    return Promise.reject(error);
  }
  if (savePromise) return savePromise;
  if (!draftNeedsSave(state)) return Promise.resolve(null);
  const snapshot = state.draft;
  saving = true;
  renderHeaderMeta();
  savePromise = (async () => {
    try {
      const response = await request("save-draft", {
        revision: state.revision,
        base_digest: state.digest,
        draft: snapshot
      }, { base: apiBase, token });
      const editedDuringSave = state.draft !== snapshot;
      dispatch({
        type: "draft-saved",
        revision: response.data.revision,
        digest: response.data.base_digest,
        dirty: editedDuringSave,
        // Autosave is silent; the header status shows Saving/Saved.
        notice: null
      });
      return response;
    } finally {
      savePromise = null;
      saving = false;
      renderHeaderMeta();
    }
  })();
  return savePromise;
}

// One-click Apply: the modal saves, validates and previews
// automatically, shows the diff summary, and only the Confirm button
// runs the apply (bound to the previewed revision). Cancel/Esc
// before confirming applies nothing.
function openApplyDialog() {
  if (state.loading || editLocked() || applyModal) return;
  clearTimeout(autosaveTimer);
  autosaveTimer = null;
  const dialog = document.createElement("dialog");
  dialog.className = "rs-dialog rs-dialog-wide rs-apply-dialog";
  dialog.setAttribute("aria-modal", "true");
  dialog.innerHTML = `
    <div class="rs-dialog-form">
      <header class="rs-dialog-header">
        <h3>${t("dialog.apply.title")}</h3>
        <p class="rs-muted">${t("dialog.apply.subtitle")}</p>
      </header>
      <div class="rs-dialog-body" data-apply-body aria-live="polite"></div>
      <footer class="rs-dialog-actions">
        <button type="button" data-apply-cancel class="cbi-button rs-btn rs-btn-ghost">${t("common.cancel")}</button>
        <button type="button" data-apply-confirm class="cbi-button cbi-button-apply rs-btn rs-btn-primary" disabled>${t("dialog.apply.confirm")}</button>
      </footer>
    </div>
  `;
  const modal = {
    dialog,
    body: dialog.querySelector("[data-apply-body]"),
    confirm: dialog.querySelector("[data-apply-confirm]"),
    cancel: dialog.querySelector("[data-apply-cancel]"),
    phase: "checking"
  };
  applyModal = modal;
  modal.cancel.addEventListener("click", () => {
    if (modal.phase !== "applying") dialog.close("cancel");
  });
  modal.confirm.addEventListener("click", () => confirmApply());
  dialog.addEventListener("cancel", (event) => {
    // Esc must not abandon an in-flight apply's progress/result.
    if (modal.phase === "applying") event.preventDefault();
  });
  dialog.addEventListener("close", () => {
    if (applyModal === modal) applyModal = null;
    dialog.remove();
    // Opening the dialog cleared the autosave timer; if it closes
    // without a successful apply, dirty edits still need saving.
    if (!state.applying) resumeAutosaveIfDirty();
  });
  trapFocus(dialog);
  document.body.appendChild(dialog);
  dialog.showModal();
  runApplyChecks(modal);
}

function setApplyModalBody(modal, ...nodes) {
  modal.body.replaceChildren(...nodes);
}

function applyModalNote(text, level = "") {
  const note = document.createElement("p");
  note.className = level ? `rs-alert rs-alert-${level}` : "rs-muted";
  note.textContent = text;
  return note;
}

function applyModalProgress(text) {
  const progress = document.createElement("p");
  progress.className = "rs-apply-progress";
  progress.setAttribute("role", "status");
  progress.textContent = text;
  return progress;
}

async function runApplyChecks(modal) {
  const sequence = reviewGate.next();
  setApplyModalBody(modal, applyModalProgress(t("dialog.apply.checking")));
  try {
    // Save until clean: an autosave already in flight may predate the
    // latest edits.
    await saveDraft();
    while (state.dirty) await saveDraft();
    if (!reviewGate.isCurrent(sequence) || applyModal !== modal) return;
    const validation = await request("validate", {}, { base: apiBase, token });
    if (!reviewGate.isCurrent(sequence) || applyModal !== modal) return;
    const response = await request("preview", {}, { base: apiBase, token });
    if (!reviewGate.isCurrent(sequence) || applyModal !== modal) return;
    // Findings must describe the previewed draft: prefer the preview
    // response's, else the validate run just made for this draft.
    const findings = await previewFindings(response.data, async () => validation.data);
    if (!reviewGate.isCurrent(sequence) || applyModal !== modal) return;
    review = syncReviewWithDraft(reviewState({
      preview: response.data,
      phase: "previewed",
      findings,
      previewedRevision: response.data.revision ?? state.revision,
      previewStale: false,
      message: ""
    }), state);
    const blocking = findings.some((finding) => finding.level === "error");
    const changed = hasReviewChanges(review.preview);
    modal.phase = blocking ? "blocked" : changed ? "ready" : "empty";
    const nodes = [];
    if (blocking) {
      nodes.push(applyModalNote(t("dialog.apply.blocking"), "error"));
    } else if (!changed) {
      nodes.push(applyModalNote(t("dialog.apply.noDifferences")));
    }
    nodes.push(renderApplyReview(review));
    setApplyModalBody(modal, ...nodes);
    modal.confirm.disabled = !canApply(review) || !changed;
    if (!modal.confirm.disabled) modal.confirm.focus();
    else modal.cancel.focus();
  } catch (error) {
    if (!reviewGate.isCurrent(sequence) || applyModal !== modal) return;
    modal.phase = "error";
    setApplyModalBody(modal, applyModalNote(describeError(error), "error"));
    modal.confirm.disabled = true;
    modal.cancel.textContent = t("common.close");
    modal.cancel.focus();
  }
}

async function confirmApply() {
  const modal = applyModal;
  if (!modal || modal.phase !== "ready") return;
  modal.phase = "applying";
  modal.confirm.disabled = true;
  modal.confirm.textContent = t("header.applying");
  modal.cancel.disabled = true;
  const progress = applyModalProgress(t("header.applying"));
  modal.body.prepend(progress);
  modal.progress = progress;
  await applyDraft();
  if (applyModal !== modal) return;
  // Terminal state reached (applyDraft only returns then, or after a
  // definitive rejection): show the outcome in the modal.
  const success = review.phase === "success";
  modal.phase = success ? "done" : "failed";
  modal.progress?.remove();
  setApplyModalBody(
    modal,
    applyModalNote(review.message || (success ? t("review.applied") : t("review.applyFailed")),
      success ? "success" : "error")
  );
  modal.confirm.hidden = true;
  modal.confirm.disabled = true;
  modal.cancel.disabled = false;
  modal.cancel.textContent = t("common.close");
  modal.cancel.focus();
}

// Poll apply-status until the backend reports a terminal state.
// pollApply checkpoints (applying: true) instead of unlocking when
// the outcome is unconfirmed, so keep polling checkpoints here.
async function pollApplyUntilTerminal(applyToken, onProgress = null) {
  const statusSource = async () => {
    const response = await request("apply-status", {}, { base: apiBase, token });
    return response.data;
  };
  let result = await pollApply(statusSource, undefined, undefined, onProgress, undefined, applyToken);
  while (result.applying) {
    review = {
      ...result,
      preview: review.preview,
      findings: review.findings,
      previewedRevision: review.previewedRevision,
      revision: review.revision,
      previewStale: review.previewStale,
      dirty: state.dirty
    };
    render();
    result = await pollApply(statusSource, undefined, undefined, onProgress, undefined, applyToken);
  }
  return result;
}

async function applyDraft() {
  review = syncReviewWithDraft(review, state);
  if (isPreviewStale(review)) {
    review = {
      ...review,
      phase: "failed",
      message: t("dialog.apply.draftChanged")
    };
    render();
    return;
  }
  if (!canApply(review)) return;
  reviewGate.invalidate();
  review = { ...review, applying: true, phase: "applying", message: t("header.applying") };
  // Lock editing/saving/discarding for the whole apply so no unsaved edit
  // can be created and then silently dropped by the post-apply reload.
  dispatch({ type: "apply-started" });
  // Poll only for this apply's outcome: a status owned by another
  // tab's apply is not ours to accept.
  let applyToken = null;
  try {
    const applyResponse = await request("apply", applyRequestBody(review), { base: apiBase, token });
    applyToken = applyResponse.data?.token || null;
  } catch (error) {
    // A coded backend rejection (e.g. preview_revision no longer
    // matches) definitively did not start an apply: unlock and force
    // a fresh preview. A timeout/network error is ambiguous -- the
    // apply may be running -- so stay locked and let apply-status
    // decide instead of unlocking editing against a live apply.
    const definitive = Boolean(error?.status && error?.code && error.code !== "request_timeout");
    if (definitive) {
      review = reviewState({
        ...review,
        applying: false,
        phase: "failed",
        previewStale: Boolean(review.preview),
        message: describeError(error)
      });
      dispatch({ type: "apply-finished" });
      resumeAutosaveIfDirty();
      return;
    }
    review = {
      ...review,
      applying: true,
      phase: "applying",
      message: t("dialog.apply.outcomeUnknown", {
        message: describeError(error)
      })
    };
    if (applyModal?.progress) applyModal.progress.textContent = review.message;
    render();
  }
  const onProgress = ({ attempt }) => {
    if (applyModal?.progress && attempt % 5 === 0) {
      applyModal.progress.textContent = t("dialog.apply.applyingSeconds", { seconds: attempt });
    }
  };
  review = await pollApplyUntilTerminal(applyToken, onProgress);
  // Unlock before any reload; editing was locked throughout, so the
  // reload cannot discard unsaved edits. The reload also re-perceives
  // apply state, re-locking if an apply is in fact still running.
  dispatch({ type: "apply-finished" });
  let loaded = true;
  if (review.phase === "success") {
    const message = review.message;
    review = reviewState();
    loaded = await load();
    review = reviewState({ message });
  }
  dispatch({
    type: "notice",
    notice: loaded
      ? {
          level: review.phase === "success" ? "success" : "error",
          message: review.message
        }
      : {
          level: "error",
          message: t("dialog.apply.appliedReloadFailed")
        }
  });
  if (review.phase !== "success") resumeAutosaveIfDirty();
}

// Returns true only when the workspace state was actually loaded.
// Callers that just restored/imported/applied must not mask a load
// failure with a success notice: the draft on screen may then not
// match the live configuration, so editing locks until a reload.
async function load() {
  if (state.applying) return false;
  dispatch({ type: "loading" });
  try {
    const response = await request("state", {}, { base: apiBase, token });
    const data = response.data;
    loadFailed = false;
    // No saved draft (revision null) means the loaded draft IS the
    // live config: snapshot its providers as the Refresh baseline.
    // A saved draft may differ from live, so the baseline is
    // unknown until apply/discard reloads the live config.
    // Capture BEFORE dispatching draft-loaded: dispatch renders
    // synchronously, and capturing afterwards left the first frame
    // gated against the previous (or null) baseline -- wrong
    // until some later render happened to flush, which could be
    // as late as the provider-health load settling.
    const loadedRevision = data.draft?.revision ?? null;
    liveProviderBaseline = loadedRevision === null
      ? liveProviderSignatures(data.draft?.providers)
      : null;
    dispatch({
      type: "draft-loaded",
      draft: data.draft,
      digest: data.digest,
      revision: loadedRevision,
      groups: data.groups,
      shadowWarnings: data.shadow_warnings || []
    });
    loadedRuleSignatures = new Map(
      state.draft.rules.map((rule) => [rule.id, ruleSignature(rule)])
    );
    const perceived = await perceiveApplyState();
    if (state.activeTab === "rules") loadRuleStats();
    if (state.activeTab === "providers") loadProviderHealth();
    if (state.activeTab === "backups") loadBackups();
    return perceived !== false;
  } catch (error) {
    loadFailed = true;
    dispatch({
      type: "error",
      message: t("dialog.loadFailed", { message: describeError(error) })
    });
    return false;
  }
}

// Another tab may have an apply in flight (or an unresolved journal)
// when this page loads. The backend refuses save/discard in that
// state; mirror it here by locking editing and polling that apply to
// its terminal state instead of letting edits pile up against a
// draft base that is about to go stale.
async function perceiveApplyState() {
  let status;
  try {
    const response = await request("apply-status", {}, { base: apiBase, token });
    status = response.data;
  } catch {
    return;
  }
  const running = ["applying", "validating", "checking"].includes(status?.state);
  if (running) {
    review = reviewState({
      ...review,
      applying: true,
      phase: "applying",
      message: t("dialog.apply.alreadyInProgress")
    });
    dispatch({ type: "apply-started" });
    review = await pollApplyUntilTerminal(status.token || null);
    dispatch({ type: "apply-finished" });
    let loaded = true;
    if (review.phase === "success") loaded = await load();
    dispatch({
      type: "notice",
      notice: loaded
        ? {
            level: review.phase === "success" ? "success" : "error",
            message: review.message
          }
        : {
            level: "error",
            message: t("dialog.apply.finishedReloadFailed")
          }
    });
    return loaded;
  } else if (status?.journal_pending) {
    dispatch({
      type: "notice",
      notice: {
        level: "error",
        message: status.message ||
          t("dialog.apply.journalPending")
      }
    });
  }
}

async function discardDraft() {
  if (state.loading) return;
  if (editLocked()) {
    throw new Error(t("notice.discardLocked"));
  }
  if (!window.confirm(t("notice.discardConfirm"))) return;
  clearTimeout(autosaveTimer);
  autosaveTimer = null;
  // An autosave already in flight may still land and bump the
  // revision; wait for it so discard targets the latest revision
  // instead of conflicting (or discarding, then being overwritten).
  // A failed save leaves the old revision authoritative: discard
  // proceeds against it.
  if (savePromise) {
    try { await savePromise; } catch { /* discard proceeds below */ }
  }
  if (editLocked()) {
    throw new Error(t("notice.discardLocked"));
  }
  await request("discard-draft", { revision: state.revision }, { base: apiBase, token });
  review = reviewState();
  selectMode = false;
  selectedRuleIds = new Set();
  bulkTarget = "";
  const loaded = await load();
  if (!loaded) {
    dispatch({
      type: "notice",
      notice: {
        level: "error",
        message: t("dialog.discard.reloadFailed")
      }
    });
  }
}

if (root && content) {
  // Autosave is debounced: closing/reloading inside that window (or
  // while a save is in flight) would silently drop the last edits.
  window.addEventListener("beforeunload", (event) => {
    if (!hasUnsavedWork(state, saving)) return;
    event.preventDefault();
    event.returnValue = "";
  });
  // Reflect the resolved language on <html> for assistive tech;
  // detection already ran (storage > html lang > navigator).
  document.documentElement.lang = getLanguage();
  content.addEventListener("click", handleContentClick);
  const headerActions = root.querySelector("#rs-header-actions") || root.querySelector(".rs-header");
  languageButton = document.createElement("button");
  languageButton.type = "button";
  languageButton.className = "cbi-button rs-btn rs-btn-ghost rs-language-toggle";
  languageButton.dataset.action = "toggle-language";
  languageButton.textContent = getLanguage() === "zh-cn" ? "EN" : "中文";
  languageButton.setAttribute("aria-label", t("header.languageToggle"));
  languageButton.title = t("header.languageToggle");
  languageButton.addEventListener("click", () => {
    setLanguage(getLanguage() === "zh-cn" ? "en" : "zh-cn");
    document.documentElement.lang = getLanguage();
    render();
  });
  headerActions?.appendChild(languageButton);
  discardButton = document.createElement("button");
  discardButton.type = "button";
  discardButton.className = "cbi-button rs-btn rs-btn-ghost";
  discardButton.textContent = t("header.discardDraft");
  discardButton.disabled = true;
  discardButton.addEventListener("click", () => discardDraft().catch(reportError));
  headerActions?.appendChild(discardButton);
  applyButton = document.createElement("button");
  applyButton.type = "button";
  applyButton.className = "cbi-button cbi-button-apply rs-btn rs-btn-primary";
  applyButton.textContent = t("header.applyChanges");
  applyButton.disabled = true;
  applyButton.addEventListener("click", () => openApplyDialog());
  headerActions?.appendChild(applyButton);
  load();
}
