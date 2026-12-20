import test from "node:test";
import assert from "node:assert/strict";
import {
  APPLY_POLL_MAX_ATTEMPTS,
  APPLY_POLL_MAX_CONSECUTIVE_UNCONFIRMED,
  applyRequestBody,
  canApply,
  createRequestGate,
  describeError,
  invalidateValidation,
  hasReviewChanges,
  isPreviewStale,
  normalizeReviewChanges,
  pollApply,
  previewFindings,
  reviewState,
  summarizeDiff,
  syncReviewWithDraft
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/review.js";

function sequence(values) {
  return async () => values.shift();
}

test("apply button stays disabled while validation has errors", () => {
  const state = reviewState({
    preview: { diff: {} },
    findings: [{ level: "error", code: "missing_target" }]
  });

  assert.equal(canApply(state), false);
});

test("apply requires a completed preview", () => {
  assert.equal(canApply(reviewState({ findings: [] })), false);
});

test("polling stops on rolled_back and shows backup path", async () => {
  const state = await pollApply(
    sequence([
      { state: "applying" },
      {
        state: "rolled_back",
        backup_path: "/etc/openclash/backup/rules-studio-test"
      }
    ]),
    0
  );

  assert.equal(state.phase, "rolled_back");
  assert.match(state.message, /backup/);
  assert.match(state.message, /rules-studio-test/);
});

test("empty LuCI JSON objects in preview diffs are normalized to arrays", () => {
  assert.deepEqual(normalizeReviewChanges({ rules: {}, filters: {} }), []);
});

test("preview diff changes remain ordered rules first and filters second", () => {
  const changes = normalizeReviewChanges({
    rules: [{ kind: "added", path: "rules[0]" }],
    filters: [{ kind: "removed", path: "filters[0]" }]
  });

  assert.deepEqual(changes.map((change) => change.kind), ["added", "removed"]);
});

test("identical previews expose no user-visible changes", () => {
  assert.equal(hasReviewChanges({
    diff: { identical: true, rules: {}, filters: {}, unified: "" }
  }), false);
  assert.equal(hasReviewChanges({
    diff: { identical: false, rules: {}, filters: {}, unified: "--- before\n+++ after\n" }
  }), true);
});

test("polling surfaces the failure code from apply status", async () => {
  const state = await pollApply(
    sequence([
      { state: "applying" },
      {
        state: "failed",
        code: "stale_draft",
        message: "source files changed after the draft was created"
      }
    ]),
    0
  );

  assert.equal(state.phase, "failed");
  assert.match(state.message, /stale_draft/);
});

test("apply is blocked when the draft changed after preview", () => {
  const previewed = reviewState({ preview: { diff: {} }, findings: [], dirty: false });
  const edited = reviewState({ ...previewed, dirty: true });

  assert.equal(canApply(previewed), true);
  assert.equal(canApply(edited), false);
});

test("polling waits past the old 120 attempt cap for a slow apply", async () => {
  let calls = 0;
  const state = await pollApply(async () => {
    calls += 1;
    return calls > 150 ? { state: "success" } : { state: "applying" };
  }, 0);

  assert.equal(state.phase, "success");
  assert.equal(state.applying, false);
  assert.ok(APPLY_POLL_MAX_ATTEMPTS >= 1800);
});

test("polling timeout stays in applying instead of a fake failed state", async () => {
  const state = await pollApply(async () => ({ state: "applying" }), 0, 5);

  assert.equal(state.phase, "applying");
  assert.equal(state.applying, true);
  assert.match(state.message, /still in progress/);
  assert.equal(canApply(state), false);
});

test("polling tolerates transient status errors and reports progress", async () => {
  let calls = 0;
  const progress = [];
  const state = await pollApply(async () => {
    calls += 1;
    if (calls === 1) throw new Error("network unreachable");
    return calls > 3 ? { state: "success" } : { state: "applying" };
  }, 0, 10, (entry) => progress.push(entry.attempt));

  assert.equal(state.phase, "success");
  assert.deepEqual(progress, [1, 2, 3]);
});

test("polling timeout after status errors still reports applying", async () => {
  const state = await pollApply(async () => {
    throw new Error("network unreachable");
  }, 0, 3);

  assert.equal(state.phase, "applying");
  assert.equal(state.applying, true);
  assert.match(state.message, /still in progress/);
  assert.match(state.message, /network unreachable/);
});

test("stale_draft errors point at the reload recovery path", () => {
  const error = new Error("source files changed after the draft was created");
  error.code = "stale_draft";

  assert.match(describeError(error), /Reload the page/);
  assert.equal(describeError(new Error("boom")), "boom");
});

test("failed apply status with stale_draft also hints at reload", async () => {
  const state = await pollApply(
    sequence([{ state: "failed", code: "stale_draft", message: "stale" }]),
    0
  );

  assert.equal(state.phase, "failed");
  assert.match(state.message, /Reload the page/);
});

test("F1: edit after preview stays blocked after save and validate, re-preview unblocks", () => {
  const previewed = syncReviewWithDraft(
    reviewState({ preview: { diff: {}, revision: "rev-1" }, findings: [] }),
    { dirty: false, revision: "rev-1", applying: false }
  );
  assert.equal(previewed.previewedRevision, "rev-1");
  assert.equal(canApply(previewed), true);

  const edited = syncReviewWithDraft(previewed, { dirty: true, revision: "rev-1" });
  assert.equal(isPreviewStale(edited), true);
  assert.equal(canApply(edited), false);

  // Save clears dirty and bumps the revision; the preview must stay blocked.
  const saved = syncReviewWithDraft(edited, { dirty: false, revision: "rev-2" });
  assert.equal(saved.dirty, false);
  assert.equal(saved.previewStale, true);
  assert.equal(canApply(saved), false);

  // Validate (findings refresh, same revision) must not resurrect it either.
  const validated = syncReviewWithDraft(
    reviewState({ ...saved, findings: [] }),
    { dirty: false, revision: "rev-2" }
  );
  assert.equal(canApply(validated), false);

  // Only a fresh preview bound to the current revision unblocks Apply.
  const repreviewed = syncReviewWithDraft(
    reviewState({ preview: { diff: {}, revision: "rev-2" }, findings: [], previewStale: false }),
    { dirty: false, revision: "rev-2" }
  );
  assert.equal(canApply(repreviewed), true);
});

test("F1: canApply requires previewedRevision to match current revision and apply sends it", () => {
  const mismatched = reviewState({
    preview: { diff: {} },
    findings: [],
    previewedRevision: "rev-1",
    revision: "rev-2",
    dirty: false,
    previewStale: false
  });
  assert.equal(canApply(mismatched), false);

  const matched = reviewState({ ...mismatched, revision: "rev-1" });
  assert.equal(canApply(matched), true);
  assert.deepEqual(applyRequestBody(matched), { preview_revision: "rev-1" });
});

test("polling never unlocks on idle statuses; it checkpoints still applying", async () => {
  let calls = 0;
  const state = await pollApply(async () => {
    calls += 1;
    return { state: "idle" };
  }, 0, 5, null, 3);

  assert.equal(calls, 5);
  assert.equal(state.phase, "applying");
  assert.equal(state.applying, true);
  assert.match(state.message, /not confirmed/);
  assert.match(state.message, /idle/);
});

test("polling never unlocks on unknown statuses", async () => {
  const state = await pollApply(async () => ({ state: "mystery" }), 0, 5, null, 3);

  assert.equal(state.phase, "applying");
  assert.equal(state.applying, true);
  assert.match(state.message, /mystery/);
});

test("polling never unlocks on status errors; terminal state still ends it", async () => {
  let calls = 0;
  const state = await pollApply(async () => {
    calls += 1;
    if (calls <= 10) throw new Error("network unreachable");
    return { state: "success" };
  }, 0, 100, null, 3);

  assert.equal(state.phase, "success");
  assert.equal(state.applying, false);
  assert.ok(APPLY_POLL_MAX_CONSECUTIVE_UNCONFIRMED >= 30);
});

test("known running states reset the unconfirmed streak and keep polling", async () => {
  const state = await pollApply(
    sequence([
      { state: "idle" },
      { state: "idle" },
      { state: "validating" },
      { state: "idle" },
      { state: "idle" },
      { state: "checking" },
      { state: "applying" },
      { state: "success" }
    ]),
    0,
    100,
    null,
    3
  );

  assert.equal(state.phase, "success");
  assert.equal(state.applying, false);
});

test("preview findings come from the preview response when provided", async () => {
  const findings = [{ level: "error", path: "rules[0]", code: "x", message: "bad" }];
  let validateCalls = 0;
  const result = await previewFindings({ findings }, async () => {
    validateCalls += 1;
    return { findings: [] };
  });

  assert.deepEqual(result, findings);
  assert.equal(validateCalls, 0);
});

test("preview findings refresh via validate when the preview carries none", async () => {
  const fresh = [{ level: "warning", path: "rules[0]", code: "y", message: "meh" }];
  const result = await previewFindings({ diff: {} }, async () => ({ findings: fresh }));

  assert.deepEqual(result, fresh);
});

test("failed findings refresh after preview blocks apply instead of keeping stale findings", async () => {
  const result = await previewFindings({ diff: {} }, async () => {
    throw new Error("router busy");
  });

  assert.equal(result.length, 1);
  assert.equal(result[0].level, "error");
  assert.equal(result[0].code, "validation_unavailable");
  assert.match(result[0].message, /router busy/);
  const state = reviewState({
    preview: { diff: {}, revision: "rev-1" },
    findings: result,
    revision: "rev-1"
  });
  assert.equal(canApply(state), false);
});

test("B1: failed+journal_pending is terminal and shows manual recovery", async () => {
  const state = await pollApply(
    sequence([
      { state: "applying", token: "mine" },
      {
        state: "failed",
        code: "journal_backup_unavailable",
        journal_pending: true,
        token: "mine",
        message: "backup is missing; remove apply-journal.json manually"
      }
    ]),
    0, 100, null, 3, "mine"
  );

  assert.equal(state.phase, "failed");
  assert.equal(state.applying, false);
  assert.match(state.message, /apply-journal\.json/);
  assert.match(state.message, /journal is still pending/);
});

test("B2: polling ignores another apply's terminal status by token", async () => {
  const state = await pollApply(
    async () => ({ state: "success", token: "other-tab" }),
    0, 100, null, 3, "mine"
  );

  assert.equal(state.phase, "applying");
  assert.equal(state.applying, true);
  assert.match(state.message, /different apply/);
});

test("B2: polling accepts its own token and tokenless terminal status", async () => {
  const own = await pollApply(
    sequence([
      { state: "applying", token: "mine" },
      { state: "success", token: "mine" }
    ]),
    0, 100, null, 3, "mine"
  );
  assert.equal(own.phase, "success");

  const tokenless = await pollApply(
    sequence([{ state: "failed", code: "apply_spawn_failed", message: "nope" }]),
    0, 100, null, 3, "mine"
  );
  assert.equal(tokenless.phase, "failed");
  assert.match(tokenless.message, /apply_spawn_failed/);
});

test("preview_stale errors hint at refreshing stale cached scripts", () => {
  const error = new Error("draft changed since preview");
  error.code = "preview_stale";

  assert.match(describeError(error), /refresh the page/);
});

test("provider changes are included in review changes and hasReviewChanges", () => {
  const diff = {
    providers: [{ kind: "modified", path: "providers[Apple]", name: "Apple" }],
    rules: [{ kind: "added", path: "rules[0]" }],
    filters: [],
    identical: false,
    unified: ""
  };
  assert.deepEqual(
    normalizeReviewChanges(diff).map((change) => change.path),
    ["providers[Apple]", "rules[0]"]
  );
  assert.equal(hasReviewChanges({ diff }), true);
  const state = reviewState({ preview: { diff } });
  assert.equal(state.preview.diff.providers.length, 1);
});

test("request gate drops stale validate/preview responses after an edit", () => {
  const gate = createRequestGate();
  const first = gate.next();
  assert.equal(gate.isCurrent(first), true);
  // Draft edit invalidates the in-flight request.
  gate.invalidate();
  assert.equal(gate.isCurrent(first), false);
  const second = gate.next();
  assert.equal(gate.isCurrent(second), true);
  assert.equal(gate.isCurrent(first), false);
  // A newer request supersedes the previous one.
  const third = gate.next();
  assert.equal(gate.isCurrent(second), false);
  assert.equal(gate.isCurrent(third), true);
});

test("editing after validation clears findings and the passed message", () => {
  const passed = reviewState({
    findings: [{ level: "warning", code: "x", path: "draft", message: "m" }],
    message: "Validation passed"
  });
  const cleared = invalidateValidation(passed);
  assert.deepEqual(cleared.findings, []);
  assert.equal(cleared.message, "");

  const other = invalidateValidation(reviewState({ message: "Applied successfully" }));
  assert.equal(other.message, "Applied successfully");
});

test("summarizeDiff counts added/removed/changed per collection", () => {
  const summary = summarizeDiff({
    rules: [
      { kind: "added" }, { kind: "added" }, { kind: "removed" },
      { kind: "modified" }, { kind: "reordered" }
    ],
    providers: [{ kind: "modified" }],
    filters: []
  });
  assert.deepEqual(summary.rules, { added: 2, removed: 1, changed: 2 });
  assert.deepEqual(summary.providers, { added: 0, removed: 0, changed: 1 });
  assert.deepEqual(summary.filters, { added: 0, removed: 0, changed: 0 });
  assert.equal(summary.total, 6);
});

test("summarizeDiff tolerates empty and missing diffs", () => {
  assert.equal(summarizeDiff().total, 0);
  assert.equal(summarizeDiff({}).total, 0);
  assert.equal(summarizeDiff({ rules: null }).total, 0);
});
