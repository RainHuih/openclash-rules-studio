function list(value) {
  return Array.isArray(value) ? value : [];
}

export function normalizeReviewChanges(diff = {}) {
  return [...list(diff.providers), ...list(diff.rules), ...list(diff.filters)];
}

// Generation gate for validate/preview requests. Each new request
// takes the next sequence number; any draft edit (or load/discard/
// apply) invalidates the gate, so a response that was computed from
// an older draft can never overwrite newer review state -- e.g. a
// slow validate reporting "passed" for a draft the user has since
// changed.
export function createRequestGate() {
  let sequence = 0;
  return {
    next() {
      sequence += 1;
      return sequence;
    },
    invalidate() {
      sequence += 1;
    },
    isCurrent(candidate) {
      return candidate === sequence;
    }
  };
}

// An edit after validation means the findings/passed message no
// longer describe the draft: clear them instead of leaving a stale
// "Validation passed" on screen. The preview itself stays, marked
// stale by syncReviewWithDraft.
export function invalidateValidation(review) {
  const staleMessage = /^(Validation passed|Validation found blocking errors|Preview updated, but validation found blocking errors)$/;
  return {
    ...review,
    findings: [],
    message: staleMessage.test(review.message || "") ? "" : review.message
  };
}

export function hasReviewChanges(preview) {
  const diff = preview?.diff;
  if (!diff) return false;
  return normalizeReviewChanges(diff).length > 0 ||
    Boolean(diff.unified) ||
    diff.identical === false;
}

export function reviewState(input = {}) {
  const findings = list(input.findings);
  const sourcePreview = input.preview || null;
  const preview = sourcePreview ? {
    ...sourcePreview,
    diff: sourcePreview.diff ? {
      ...sourcePreview.diff,
      providers: list(sourcePreview.diff.providers),
      rules: list(sourcePreview.diff.rules),
      filters: list(sourcePreview.diff.filters)
    } : null
  } : null;
  return {
    phase: input.phase || (preview ? "previewed" : "draft"),
    findings,
    preview,
    applying: Boolean(input.applying),
    // True while there are unsaved edits.
    dirty: Boolean(input.dirty),
    // Sticky: the draft was edited after this preview was produced, so the
    // preview no longer describes what Apply would write. Saving or
    // validating afterwards must not clear this; only a fresh preview does.
    previewStale: Boolean(
      input.previewStale ?? (preview && input.dirty)
    ),
    // Revision the preview was produced from, and the draft's current
    // revision. Apply is only allowed while they still match, and the
    // previewed revision is sent to the backend so a draft changed in
    // another tab is rejected there too.
    previewedRevision: "previewedRevision" in input
      ? input.previewedRevision ?? null
      : preview?.revision ?? null,
    revision: input.revision ?? null,
    message: input.message || ""
  };
}

// Fold the draft state (dirty/revision/applying) into the review state
// after every dispatch. An edit made while a preview exists marks that
// preview stale permanently (until re-preview): a later save flipping
// dirty back to false, or a validate, cannot resurrect it.
export function syncReviewWithDraft(review, draft = {}) {
  const dirty = "dirty" in draft ? Boolean(draft.dirty) : Boolean(review.dirty);
  return {
    ...review,
    dirty,
    previewStale: Boolean(review.previewStale || (review.preview && dirty)),
    revision: "revision" in draft ? draft.revision ?? null : review.revision ?? null,
    applying: "applying" in draft ? Boolean(draft.applying) : Boolean(review.applying)
  };
}

export function isPreviewStale(state) {
  return Boolean(
    state.preview && (
      state.dirty ||
      state.previewStale ||
      (state.previewedRevision ?? null) !== (state.revision ?? null)
    )
  );
}

export function canApply(state) {
  return Boolean(
    state.preview &&
    !state.applying &&
    !isPreviewStale(state) &&
    !state.findings.some((finding) => finding.level === "error")
  );
}

// Apply is bound to the exact revision that was previewed; the backend
// rejects the request if the saved draft has moved on since.
export function applyRequestBody(state) {
  return { preview_revision: state.previewedRevision ?? null };
}

// Findings shown after a preview must describe the previewed draft, not
// an older validation run. Use the preview response's findings when the
// backend provides them; otherwise refresh them with a validate call. If
// that refresh fails, surface a blocking finding instead of silently
// keeping stale findings or pretending validation passed.
export async function previewFindings(preview, validateSource) {
  if (Array.isArray(preview?.findings)) return preview.findings;
  try {
    const data = await validateSource();
    if (Array.isArray(data?.findings)) return data.findings;
    throw new Error("validate response carried no findings");
  } catch (error) {
    return [{
      level: "error",
      path: "draft",
      code: "validation_unavailable",
      message: `Validation could not be refreshed after preview (${describeError(error)}); validate or preview again before applying`
    }];
  }
}

// User-facing error text. stale_draft means the saved draft no longer
// matches the live configuration, so point at the recovery path instead
// of leaving a dead-end message.
export function describeError(error) {
  const message = error?.message || String(error || "Request failed");
  if (error?.code === "stale_draft") {
    return `${message}. Reload the page to load the latest draft, then apply again.`;
  }
  if (error?.code === "preview_stale") {
    // Also the stale-cached-JS case: an old bundle that does not send
    // preview_revision gets this on every apply until refreshed.
    return `${message}. If this keeps happening after previewing, refresh the page to load the latest Rules Studio scripts.`;
  }
  if (error?.code === "apply_in_progress" || error?.code === "journal_pending") {
    return `${message}. Reload the page to see the current apply state.`;
  }
  return message;
}

export const APPLY_POLL_INTERVAL_MS = 1000;
// A legitimate apply (provider downloads, core restart) can run for many
// minutes, so poll for up to 30 minutes before giving up on this round.
export const APPLY_POLL_MAX_ATTEMPTS = 1800;
// Kept for callers that pass a bound, but unconfirmed checks (idle, an
// unknown state, a foreign token, or a request error) no longer end
// polling in a terminal state: only the backend reporting
// success/rolled_back/failed for this apply unlocks editing. Anything
// else keeps polling (checkpointing to the caller at maxAttempts).
export const APPLY_POLL_MAX_CONSECUTIVE_UNCONFIRMED = 60;
const APPLY_RUNNING_STATES = new Set(["applying", "validating", "checking"]);

// Poll apply-status until a terminal state. Exhausting maxAttempts is
// NOT a failure, whatever the last checks said: the apply may still be
// running (or its outcome simply unconfirmed), so the result stays in
// the applying state (applying: true) and the caller keeps polling
// instead of unlocking editing against an apply that may be in
// flight. Idle/unknown/foreign statuses and status request errors
// never unlock either; only success/rolled_back/failed from the
// backend does.
export async function pollApply(
  statusSource,
  delayMs = APPLY_POLL_INTERVAL_MS,
  maxAttempts = APPLY_POLL_MAX_ATTEMPTS,
  onProgress = null,
  maxConsecutiveUnconfirmed = APPLY_POLL_MAX_CONSECUTIVE_UNCONFIRMED,
  expectedToken = null
) {
  const terminal = new Set(["success", "rolled_back", "failed"]);
  let lastError = null;
  let unconfirmed = 0;
  let lastUnconfirmed = "";
  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    try {
      const latest = await statusSource();
      lastError = null;
      // A status owned by a different apply (another tab) must not be
      // accepted as this apply's outcome, terminal or running. A
      // tokenless status (e.g. the Lua spawn-failure publish) is
      // accepted: there is no owner to mismatch.
      const foreign = Boolean(
        expectedToken && latest?.token && latest.token !== expectedToken
      );
      if (!foreign && terminal.has(latest?.state)) {
        return reviewState({
          phase: latest.state,
          findings: [],
          preview: null,
          applying: false,
          dirty: false,
          message: terminalMessage(latest)
        });
      }
      if (!foreign && APPLY_RUNNING_STATES.has(latest?.state)) {
        unconfirmed = 0;
        lastUnconfirmed = "";
      } else {
        unconfirmed += 1;
        lastUnconfirmed = foreign
          ? "status belonged to a different apply operation"
          : latest?.state
            ? `status stayed "${latest.state}"`
            : "status carried no state";
      }
      onProgress?.({ attempt, status: latest });
    } catch (error) {
      lastError = error;
      unconfirmed += 1;
      lastUnconfirmed = `status checks kept failing (${describeError(error)})`;
      onProgress?.({ attempt, error });
    }
    if (delayMs > 0 && attempt < maxAttempts) {
      await new Promise((resolve) => setTimeout(resolve, delayMs));
    }
  }
  return reviewState({
    phase: "applying",
    findings: [],
    preview: null,
    applying: true,
    dirty: false,
    message: lastError
      ? `Apply is still in progress; the last status check failed (${describeError(lastError)}). Still checking…`
      : unconfirmed > 0
        ? `Apply outcome not confirmed yet: ${lastUnconfirmed} for ${unconfirmed} consecutive checks. Editing stays locked; still checking…`
        : "Apply is still in progress. Still checking…"
  });
}

// Per-collection change counts for the apply confirmation summary.
// "changed" folds modified + reordered; unknown kinds count as changed
// so nothing in the diff is silently uncounted.
export function summarizeDiff(diff = {}) {
  const summary = {};
  let total = 0;
  for (const key of ["rules", "providers", "filters"]) {
    const counts = { added: 0, removed: 0, changed: 0 };
    for (const change of list(diff?.[key])) {
      if (change.kind === "added") counts.added += 1;
      else if (change.kind === "removed") counts.removed += 1;
      else counts.changed += 1;
      total += 1;
    }
    summary[key] = counts;
  }
  summary.total = total;
  return summary;
}

const SUMMARY_LABELS = { rules: "Rules", providers: "Providers", filters: "Fake-IP filters" };

// Findings + diff detail for the apply confirmation modal (the old
// Review tab rendering, minus its Validate/Preview/Apply buttons --
// the modal runs those steps automatically).
export function renderApplyReview(state) {
  const root = document.createElement("div");
  root.className = "rs-apply-review";

  if (state.findings.length) {
    const findings = document.createElement("ul");
    findings.className = "rs-findings";
    state.findings.forEach((finding) => {
      const item = document.createElement("li");
      item.className = `rs-finding-${finding.level}`;
      item.textContent = `${finding.path}: ${finding.message} (${finding.code})`;
      findings.appendChild(item);
    });
    root.appendChild(findings);
  }

  if (state.preview?.diff) {
    const summary = summarizeDiff(state.preview.diff);
    if (summary.total > 0) {
      const listEl = document.createElement("ul");
      listEl.className = "rs-apply-summary";
      for (const key of ["rules", "providers", "filters"]) {
        const counts = summary[key];
        const parts = [];
        if (counts.added) parts.push(`+${counts.added} added`);
        if (counts.removed) parts.push(`-${counts.removed} removed`);
        if (counts.changed) parts.push(`${counts.changed} changed`);
        if (!parts.length) continue;
        const item = document.createElement("li");
        const label = document.createElement("strong");
        label.textContent = SUMMARY_LABELS[key];
        item.append(label, document.createTextNode(`: ${parts.join(", ")}`));
        listEl.appendChild(item);
      }
      root.appendChild(listEl);
    }

    const reviewChanges = normalizeReviewChanges(state.preview.diff);
    const hasDetail = reviewChanges.length > 0 || Boolean(state.preview.diff.unified);
    if (hasDetail) {
      const details = document.createElement("details");
      details.className = "rs-apply-detail";
      const caption = document.createElement("summary");
      caption.textContent = "Show diff detail";
      details.appendChild(caption);
      if (reviewChanges.length) {
        const changes = document.createElement("div");
        changes.className = "rs-change-list";
        reviewChanges.forEach((change) => {
          const row = document.createElement("div");
          row.className = `rs-change rs-change-${change.kind}`;
          row.textContent = `${change.kind.toUpperCase()} ${change.path}: ${change.before || "—"} → ${change.after || "—"}`;
          changes.appendChild(row);
        });
        details.appendChild(changes);
      }
      if (state.preview.diff.unified) {
        const unified = document.createElement("pre");
        unified.className = "rs-unified";
        unified.textContent = state.preview.diff.unified;
        details.appendChild(unified);
      }
      root.appendChild(details);
    } else if (!hasReviewChanges(state.preview)) {
      const empty = document.createElement("div");
      empty.className = "rs-empty";
      empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 12l2 2 4-5"/><circle cx="12" cy="12" r="9"/></svg><p>No differences between the draft and the live configuration.</p>';
      root.appendChild(empty);
    }
  }
  return root;
}

function terminalMessage(status) {
  if (status.state === "success") return status.message || "Applied successfully";
  if (status.state === "rolled_back") {
    const detail = status.message ? `${status.message} ` : "";
    const code = status.code ? ` (${status.code})` : "";
    return `Apply failed and was rolled back. ${detail}Backup: ${status.backup_path || "backup path unavailable"}${code}`;
  }
  const message = status.message || "Apply failed; review the router backup and logs";
  const withCode = status.code ? `${message} (${status.code})` : message;
  if (status.journal_pending) {
    return `${withCode}. The interrupted-apply journal is still pending: ` +
      "editing and applying stay blocked until it is recovered. " +
      "Check the source files and restore the backup, or remove " +
      "apply-journal.json from the rules-studio state directory manually, then reload.";
  }
  return status.code === "stale_draft"
    ? `${withCode}. Reload the page to load the latest draft, then apply again.`
    : withCode;
}

