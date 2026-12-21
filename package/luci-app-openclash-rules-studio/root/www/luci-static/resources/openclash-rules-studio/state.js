import { t, tn } from "./i18n.js?v=0.1.1-r23.7";
import { normalizeFilters } from "./filters.js?v=0.1.1-r23.7";
import { resolveRulePosition } from "./providers.js?v=0.1.1-r23.7";

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

function emptyDraft() {
  return {
    rules: [],
    providers: [],
    fake_ip_filters: []
  };
}

function asArray(value) {
  return Array.isArray(value) ? value : [];
}

// Guarantee ids are unique within a collection so id-based edits, deletes
// and moves only ever touch one entry. The first occurrence keeps its id;
// duplicates (and missing ids) get a numeric suffix that collides with
// neither an already-assigned id nor an id later in the list.
function uniqueIds(items, prefix) {
  const reserved = new Set(
    items.map((item) => item?.id).filter((id) => id !== undefined && id !== null && id !== "")
  );
  const seen = new Set();
  return items.map((item, index) => {
    const hasId = item?.id !== undefined && item?.id !== null && item?.id !== "";
    const base = hasId ? item.id : `${prefix}-${index + 1}`;
    let id = base;
    if (seen.has(id) || (!hasId && reserved.has(id))) {
      let suffix = 2;
      while (seen.has(`${base}-${suffix}`) || reserved.has(`${base}-${suffix}`)) {
        suffix += 1;
      }
      id = `${base}-${suffix}`;
    }
    seen.add(id);
    return { ...item, id };
  });
}

// Id for a newly added entry that collides with no existing id.
// Deleting a provider keeps its RULE-SET rule (the user may re-point
// or re-add it), so re-adding the same library/list provider would
// otherwise mint a second rule with the identical deterministic id
// and id-based edit/delete would hit both.
function uniqueIdAgainst(existingIds, base) {
  const taken = new Set(existingIds);
  if (!taken.has(base)) return base;
  let suffix = 2;
  while (taken.has(`${base}-${suffix}`)) suffix += 1;
  return `${base}-${suffix}`;
}

function normalizeDraft(value) {
  const draft = { ...emptyDraft(), ...clone(value || {}) };
  draft.rules = uniqueIds(asArray(draft.rules).map((rule) => ({
    ...rule,
    options: asArray(rule.options)
  })), "rule");
  draft.providers = uniqueIds(asArray(draft.providers), "provider");
  draft.fake_ip_filters = uniqueIds(asArray(draft.fake_ip_filters), "filter");
  draft.unmanaged = { ...(draft.unmanaged || {}) };
  ["prefix", "providers", "rules", "filters", "suffix"].forEach((name) => {
    draft.unmanaged[name] = asArray(draft.unmanaged[name]);
  });
  return draft;
}

// Actions that mutate the draft. While an apply is in flight these are
// locked out in reduce() so an edit cannot be silently discarded by the
// reload that follows a successful apply (or race the running apply).
export const DRAFT_EDIT_ACTIONS = Object.freeze([
  "provider-added",
  "provider-edited",
  "provider-deleted",
  "list-added",
  "library-items-added",
  "filters-pasted",
  "filter-added",
  "filter-edited",
  "filter-deleted",
  "filter-moved",
  "rule-added",
  "rule-edited",
  "rule-deleted",
  "rule-toggled",
  "rule-moved",
  "rules-batch"
]);

export function isDraftEditAction(type) {
  return DRAFT_EDIT_ACTIONS.includes(type);
}

// A clean draft that already has a saved revision needs no save: re-saving
// would only mint a new revision and needlessly invalidate a preview bound
// to the current one (e.g. Validate right after Preview). A clean draft
// with no revision (fresh load/discard/apply) still saves so validate and
// preview operate on a stored draft.
// Provider names are mapping keys in the rendered config and the
// target of RULE-SET rules: two providers sharing a name would
// silently overwrite each other on render and renaming one would
// re-point the other's rules. Returns the first duplicated name
// (trimmed, exact match -- YAML keys are case-sensitive) or null.
export function duplicateProviderName(providers = []) {
  const seen = new Set();
  for (const provider of providers) {
    const name = String(provider?.name || "").trim();
    if (!name) continue;
    if (seen.has(name)) return name;
    seen.add(name);
  }
  return null;
}

function duplicateNameNotice(name) {
  return {
    level: "error",
    code: "duplicate_provider_name",
    message: t("notice.duplicateProvider", { name })
  };
}

// Reject a draft mutation that would introduce a duplicate provider
// name: draft and dirty stay untouched, only the notice changes.
function rejectDuplicateProvider(current, providers) {
  const duplicate = duplicateProviderName(providers);
  return duplicate ? { ...current, notice: duplicateNameNotice(duplicate) } : null;
}

export function draftNeedsSave(state) {
  return Boolean(state.dirty || state.revision === null || state.revision === undefined);
}

// True while leaving the page could lose work: unsaved edits still in
// the autosave debounce window, or a save request in flight.
export function hasUnsavedWork(state, saving) {
  return Boolean(state?.dirty || saving);
}

export function createInitialState() {
  return {
    loading: true,
    dirty: false,
    applying: false,
    draft: emptyDraft(),
    groups: [],
    revision: null,
    digest: null,
    notice: null,
    focusRuleId: null,
    ruleQuery: "",
    shadowWarnings: [],
    activeTab: "rules",
    library: {
      phase: "idle",
      catalog: null,
      error: null
    }
  };
}

export function reduce(current, action) {
  // Global edit lock while applying: draft mutations are dropped, but
  // navigation/notices/status updates still flow so progress stays visible.
  if (current.applying && isDraftEditAction(action.type)) {
    return current;
  }
  switch (action.type) {
    case "loading":
      return { ...current, loading: true, notice: null };
    case "apply-started":
      return { ...current, applying: true };
    case "apply-finished":
      return { ...current, applying: false };
    case "draft-loaded": {
      const draft = normalizeDraft(action.draft);
      return {
        ...current,
        loading: false,
        dirty: false,
        draft,
        // Revision/digest are authoritative from the load: after a discard
        // or a successful apply there may be no saved draft, so a null (or
        // omitted) revision must clear the old one instead of keeping a
        // stale revision that makes every later save conflict.
        revision: action.revision ?? null,
        digest: action.digest ?? null,
        groups: action.groups || current.groups,
        shadowWarnings: clone(action.shadowWarnings || []),
        notice: null,
        focusRuleId: null
      };
    }
    case "groups-loaded":
      return { ...current, groups: clone(action.groups || []) };
    case "library-loading":
      return {
        ...current,
        library: { phase: "loading", catalog: null, error: null }
      };
    case "library-loaded":
      return {
        ...current,
        library: { phase: "ready", catalog: clone(action.catalog), error: null }
      };
    case "library-error":
      return {
        ...current,
        library: { phase: "error", catalog: null, error: action.message }
      };
    case "provider-added": {
      const providers = [
        ...current.draft.providers,
        stripNullFields(clone(action.provider))
      ];
      return rejectDuplicateProvider(current, providers) ||
        withDraft(current, { ...current.draft, providers });
    }
    case "provider-edited": {
      const target = current.draft.providers.find((provider) => provider.id === action.id);
      const oldName = target?.name;
      const newName = action.changes?.name;
      const renamed = Boolean(target) && newName !== undefined && newName !== oldName;
      if (renamed) {
        const rejected = rejectDuplicateProvider(current, [
          ...current.draft.providers.filter((provider) => provider.id !== action.id),
          { name: newName }
        ]);
        if (rejected) return rejected;
      }
      return withDraft(current, {
        ...current.draft,
        providers: current.draft.providers.map((provider) =>
          provider.id === action.id
            ? stripNullFields({ ...provider, ...clone(action.changes) })
            : provider
        ),
        // RULE-SET rules reference providers by name; keep them pointing at
        // the renamed provider instead of a name that no longer exists.
        rules: renamed
          ? current.draft.rules.map((rule) =>
              rule.type === "RULE-SET" && rule.payload === oldName
                ? { ...rule, payload: newName }
                : rule
            )
          : current.draft.rules
      });
    }
    case "provider-deleted":
      return withDraft(current, {
        ...current.draft,
        providers: current.draft.providers.filter((provider) => provider.id !== action.id)
      });
    case "list-added": {
      const rejected = rejectDuplicateProvider(current, [
        ...current.draft.providers,
        action.provider
      ]);
      if (rejected) return rejected;
      const resolved = resolveRulePosition(current.draft.rules, action.position);
      const rules = [...current.draft.rules];
      rules.splice(resolved.index, 0, {
        id: uniqueIdAgainst(
          current.draft.rules.map((rule) => rule.id),
          `rule-set-${action.provider.id}`
        ),
        enabled: true,
        type: "RULE-SET",
        payload: action.provider.name,
        target: action.target,
        options: [],
        note: ""
      });
      return withDraft(current, {
        ...current.draft,
        providers: [...current.draft.providers, clone(action.provider)],
        rules
      }, resolved.fallback ? {
        notice: {
          level: "warning",
          code: "position_fallback",
          message: t("notice.positionFallbackList")
        }
      } : {});
    }
    case "library-items-added": {
      const entries = Array.isArray(action.entries) ? action.entries : [];
      if (!entries.length) return current;
      const rejected = rejectDuplicateProvider(current, [
        ...current.draft.providers,
        ...entries.map((entry) => entry.provider)
      ]);
      if (rejected) return rejected;
      const resolved = resolveRulePosition(current.draft.rules, action.position);
      const rules = [...current.draft.rules];
      const takenRuleIds = current.draft.rules.map((rule) => rule.id);
      const additions = entries.map((entry, index) => {
        const id = uniqueIdAgainst(
          takenRuleIds,
          `rule-set-${entry.provider.id}-${index}`
        );
        takenRuleIds.push(id);
        return {
          id,
          enabled: true,
          type: "RULE-SET",
          payload: entry.provider.name,
          target: entry.target,
          options: [],
          note: ""
        };
      });
      rules.splice(resolved.index, 0, ...additions);
      return withDraft(current, {
        ...current.draft,
        providers: [
          ...current.draft.providers,
          ...entries.map((entry) => clone(entry.provider))
        ],
        rules
      }, resolved.fallback ? {
        notice: {
          level: "warning",
          code: "position_fallback",
          message: t("notice.positionFallbackLibrary")
        }
      } : {});
    }
    case "provider-tested":
      return {
        ...current,
        notice: {
          level: action.result.status === "ok" ? "success" : "error",
          message: action.result.status === "ok"
            ? t("notice.providerValid", { count: action.result.rule_count })
            : action.result.message
        }
      };
    case "filters-pasted": {
      const parsed = normalizeFilters(action.text, current.draft.fake_ip_filters);
      return withDraft(current, {
        ...current.draft,
        fake_ip_filters: [...current.draft.fake_ip_filters, ...parsed.filters]
      }, parsed.duplicates > 0 ? {
        notice: {
          level: "warning",
          code: "duplicate_filter",
          message: tn("notice.duplicateFilters", parsed.duplicates)
        }
      } : {});
    }
    case "filter-added":
      return withDraft(current, {
        ...current.draft,
        fake_ip_filters: [...current.draft.fake_ip_filters, clone(action.filter)]
      });
    case "filter-edited":
      return withDraft(current, {
        ...current.draft,
        fake_ip_filters: current.draft.fake_ip_filters.map((filter) =>
          filter.id === action.id ? { ...filter, value: action.value } : filter
        )
      });
    case "filter-deleted":
      return withDraft(current, {
        ...current.draft,
        fake_ip_filters: current.draft.fake_ip_filters.filter((filter) => filter.id !== action.id)
      });
    case "filter-moved": {
      const oldIndex = current.draft.fake_ip_filters
        .findIndex((filter) => filter.id === action.id);
      const filters = reorderItems(
        current.draft.fake_ip_filters, oldIndex, action.index
      );
      if (filters === current.draft.fake_ip_filters) return current;
      return withDraft(current, { ...current.draft, fake_ip_filters: filters });
    }
    case "rule-added":
      return withDraft(current, {
        ...current.draft,
        rules: [...current.draft.rules, clone(action.rule)]
      }, { focusRuleId: action.rule.id });
    case "rule-edited":
      return withDraft(current, {
        ...current.draft,
        rules: current.draft.rules.map((rule) =>
          rule.id === action.id ? { ...rule, ...clone(action.changes) } : rule
        )
      }, { focusRuleId: action.id });
    case "rule-deleted": {
      const rules = current.draft.rules.filter((rule) => rule.id !== action.id);
      const previousIndex = current.draft.rules.findIndex((rule) => rule.id === action.id);
      const focusRuleId = rules[Math.min(previousIndex, rules.length - 1)]?.id || null;
      return withDraft(current, { ...current.draft, rules }, { focusRuleId });
    }
    case "rule-toggled":
      return withDraft(current, {
        ...current.draft,
        rules: current.draft.rules.map((rule) =>
          rule.id === action.id ? { ...rule, enabled: !rule.enabled } : rule
        )
      }, { focusRuleId: action.id });
    case "rule-moved": {
      const oldIndex = current.draft.rules
        .findIndex((rule) => rule.id === action.id);
      const rules = reorderItems(current.draft.rules, oldIndex, action.index);
      // Dropping a rule back where it started (or moving an unknown
      // id) is not a mutation: no dirty flag, no autosave.
      if (rules === current.draft.rules) return current;
      return withDraft(current, { ...current.draft, rules }, { focusRuleId: action.id });
    }
    case "rules-batch": {
      const rules = applyRuleBatch(
        current.draft.rules, action.ids, action.operation
      );
      // No effective change (empty selection, already enabled, same
      // target): not a mutation, so no dirty flag / autosave.
      if (rules === current.draft.rules) return current;
      return withDraft(current, { ...current.draft, rules });
    }
    case "draft-saved":
      return {
        ...current,
        // Edits made while the save was in flight are not saved yet; the
        // caller passes dirty: true in that case so they are not lost.
        dirty: action.dirty ?? false,
        revision: action.revision,
        digest: action.digest ?? current.digest,
        notice: action.notice || null
      };
    case "notice":
      return { ...current, notice: action.notice };
    case "rule-search":
      // Typing in search supersedes any pending rule-focus restore.
      return { ...current, ruleQuery: String(action.query || ""), focusRuleId: null };
    case "focus-restored":
      // One-shot: restoreFocus consumes the target whether or not it
      // actually moved focus, so later renders cannot steal it back.
      return current.focusRuleId ? { ...current, focusRuleId: null } : current;
    case "tab-selected":
      return { ...current, activeTab: action.tab };
    case "error":
      return { ...current, loading: false, notice: { level: "error", message: action.message } };
    default:
      return current;
  }
}

// Move the item at fromIndex so it ends up at toIndex (clamped to
// the list). Returns the original array reference when nothing
// would change -- invalid source, non-numeric target, or the item
// is already at the clamped target -- so callers can skip the
// dirty/autosave cycle for a no-op drop.
export function reorderItems(items, fromIndex, toIndex) {
  if (!Array.isArray(items)) return items;
  if (!Number.isInteger(fromIndex) || fromIndex < 0 || fromIndex >= items.length) {
    return items;
  }
  const target = Number(toIndex);
  if (!Number.isFinite(target)) return items;
  const index = Math.max(0, Math.min(Math.trunc(target), items.length - 1));
  if (index === fromIndex) return items;
  const next = [...items];
  const [item] = next.splice(fromIndex, 1);
  next.splice(index, 0, item);
  return next;
}

// One batch mutation over the selected rules: set-target, enable,
// disable or delete. Returns the original array reference when
// nothing would change, so the reducer can skip the dirty/autosave
// cycle. Unknown ids and unknown operations change nothing.
export function applyRuleBatch(rules, ids, operation) {
  const selected = new Set(Array.isArray(ids) ? ids : []);
  if (!selected.size || !operation) return rules;
  let changed = false;
  let next;
  switch (operation.kind) {
    case "delete":
      next = rules.filter((rule) => !selected.has(rule.id));
      changed = next.length !== rules.length;
      break;
    case "enable":
    case "disable": {
      const enabled = operation.kind === "enable";
      next = rules.map((rule) => {
        if (!selected.has(rule.id) || (rule.enabled !== false) === enabled) {
          return rule;
        }
        changed = true;
        return { ...rule, enabled };
      });
      break;
    }
    case "set-target": {
      const target = String(operation.target || "");
      if (!target) return rules;
      next = rules.map((rule) => {
        if (!selected.has(rule.id) || rule.target === target) return rule;
        changed = true;
        return { ...rule, target };
      });
      break;
    }
    default:
      return rules;
  }
  return changed ? next : rules;
}

// A null value in provider changes means "field no longer applies"
// (e.g. path after switching file -> http): delete the key instead of
// rendering an empty scalar into the live config.
function stripNullFields(provider) {
  Object.keys(provider).forEach((key) => {
    if (provider[key] === null) delete provider[key];
  });
  return provider;
}

function withDraft(state, draft, extra = {}) {
  return {
    ...state,
    ...extra,
    dirty: true,
    draft
  };
}

