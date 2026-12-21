import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  createInitialState,
  reduce,
  reorderItems
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/state.js";
import {
  dropSlotIndex,
  resolveDropIndex
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js";

const read = (name) => readFileSync(
  new URL(
    `../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/${name}`,
    import.meta.url
  ),
  "utf8"
);
const rulesSource = read("rules.js");
const styleSource = read("style.css");

const ids = (items) => items.map((item) => item.id);
const makeRules = (...names) => names.map((id) => ({ id }));

test("reorderItems moves to the final index and clamps", () => {
  const items = makeRules("a", "b", "c", "d");
  assert.deepEqual(ids(reorderItems(items, 0, 2)), ["b", "c", "a", "d"]);
  assert.deepEqual(ids(reorderItems(items, 3, 0)), ["d", "a", "b", "c"]);
  assert.deepEqual(ids(reorderItems(items, 1, 99)), ["a", "c", "d", "b"]);
  assert.deepEqual(ids(reorderItems(items, 1, -5)), ["b", "a", "c", "d"]);
  // Original array is untouched.
  assert.deepEqual(ids(items), ["a", "b", "c", "d"]);
});

test("reorderItems returns the same reference for no-ops", () => {
  const items = makeRules("a", "b", "c");
  assert.equal(reorderItems(items, 1, 1), items);
  assert.equal(reorderItems(items, 0, -3), items);
  assert.equal(reorderItems(items, 2, 99), items);
  assert.equal(reorderItems(items, -1, 0), items);
  assert.equal(reorderItems(items, 3, 0), items);
  assert.equal(reorderItems(items, 1.5, 0), items);
  assert.equal(reorderItems(items, 0, Number.NaN), items);
});

test("dropSlotIndex uses row midpoints as slot boundaries", () => {
  const rects = [
    { top: 0, height: 40 },
    { top: 46, height: 40 },
    { top: 92, height: 40 }
  ];
  assert.equal(dropSlotIndex(rects, -10), 0);
  assert.equal(dropSlotIndex(rects, 19), 0);
  assert.equal(dropSlotIndex(rects, 20), 1);
  assert.equal(dropSlotIndex(rects, 65), 1);
  assert.equal(dropSlotIndex(rects, 66), 2);
  assert.equal(dropSlotIndex(rects, 500), 3);
  assert.equal(dropSlotIndex([], 10), 0);
  assert.equal(dropSlotIndex(rects, Number.NaN), 0);
});

test("resolveDropIndex maps slots to final indices", () => {
  const rules = makeRules("a", "b", "c", "d");
  const visible = ["a", "b", "c", "d"];
  // Drag b: before a -> 0, before c is where it already is,
  // before d -> 2, after d -> 3.
  assert.equal(resolveDropIndex(rules, "b", visible, 0), 0);
  assert.equal(resolveDropIndex(rules, "b", visible, 1), null);
  assert.equal(resolveDropIndex(rules, "b", visible, 2), null);
  assert.equal(resolveDropIndex(rules, "b", visible, 3), 2);
  assert.equal(resolveDropIndex(rules, "b", visible, 4), 3);
  // Drag d to the top; drag a to the bottom.
  assert.equal(resolveDropIndex(rules, "d", visible, 0), 0);
  assert.equal(resolveDropIndex(rules, "a", visible, 4), 3);
  // Unknown dragged id / empty visible list resolve to no-op.
  assert.equal(resolveDropIndex(rules, "zz", visible, 0), null);
  assert.equal(resolveDropIndex(rules, "a", [], 0), null);
});

test("resolveDropIndex anchors to visible neighbours under search", () => {
  // x and y are hidden by the search filter.
  const rules = makeRules("a", "x", "b", "y", "c");
  const visible = ["a", "b", "c"];
  // Drag a after the last visible row: lands after c.
  assert.equal(resolveDropIndex(rules, "a", visible, 3), 4);
  // Drag c before the first visible row: lands at the very top.
  assert.equal(resolveDropIndex(rules, "c", visible, 0), 0);
  // Drag b before c: hops over hidden y to sit right before c.
  assert.equal(resolveDropIndex(rules, "b", visible, 2), 3);
  const moved = reorderItems(rules, 2, resolveDropIndex(rules, "b", visible, 2));
  assert.deepEqual(ids(moved), ["a", "x", "y", "b", "c"]);
});

test("rule-moved no-op drop is not a mutation", () => {
  const loaded = reduce(createInitialState(), {
    type: "draft-loaded",
    draft: {
      rules: makeRules("a", "b"),
      providers: [],
      fake_ip_filters: []
    }
  });
  const same = reduce(loaded, { type: "rule-moved", id: "a", index: 0 });
  assert.equal(same, loaded);
  assert.equal(same.dirty, false);
  const unknown = reduce(loaded, { type: "rule-moved", id: "zz", index: 0 });
  assert.equal(unknown, loaded);
  const moved = reduce(loaded, { type: "rule-moved", id: "b", index: 0 });
  assert.deepEqual(ids(moved.draft.rules), ["b", "a"]);
  assert.equal(moved.dirty, true);
  assert.equal(moved.focusRuleId, "b");
});

test("drag wiring: pointer events, one commit, Esc cancel, select-mode off", () => {
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  assert.match(wire, /addEventListener\("pointerdown"/);
  assert.match(wire, /addEventListener\("pointermove", onPointerMove\)/);
  assert.match(wire, /addEventListener\("pointerup", onPointerUp\)/);
  assert.match(wire, /addEventListener\("pointercancel", onPointerCancel\)/);
  assert.match(wire, /setPointerCapture\(event\.pointerId\)/);
  assert.match(wire, /event\.key === "Escape"/);
  assert.match(wire, /finish\(false\)/);
  // Exactly one commit site: the drop handler.
  assert.equal((wire.match(/handlers\.move\(/g) || []).length, 1);
  assert.match(wire, /handlers\.move\(id, resolution\.index\)/);
  // Disabled in batch-select mode and while editing is locked.
  assert.match(wire, /state\.selectMode \|\| state\.editLocked/);
  // Insertion indicator + dragging style hooks.
  assert.match(wire, /rs-drop-indicator/);
  assert.match(wire, /is-dragging/);
  // Touch drag must not scroll the page.
  assert.match(styleSource, /\.rs-drag-handle \{[^}]*touch-action: none;/);
  assert.match(styleSource, /\.rs-drop-indicator \{/);
  assert.match(styleSource, /\.rs-rule-row\.is-dragging \{/);
});

test("M-F1: drag render gate queues renders until drag ends, flushes once", async () => {
  const { createDragRenderGate } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  const gate = createDragRenderGate();
  // Idle: renders pass through, end owes nothing.
  assert.equal(gate.request(), true);
  assert.equal(gate.end(), false);
  // During drag: autosave/stats/health renders queue, none pass.
  gate.begin();
  assert.equal(gate.isDragging(), true);
  assert.equal(gate.request(), false);
  assert.equal(gate.request(), false);
  assert.equal(gate.hasPending(), true);
  // Drag end flushes exactly one render; then idle again.
  assert.equal(gate.end(), true);
  assert.equal(gate.hasPending(), false);
  assert.equal(gate.request(), true);
  // A drag with no queued render owes no flush.
  gate.begin();
  assert.equal(gate.end(), false);
});

test("M-F1: app queues render() during drag and flushes on dragEnd", () => {
  const app = read("app.js");
  assert.match(app, /const dragRenderGate = createDragRenderGate\(\);/);
  assert.match(app, /function render\(\) \{\s*if \(!dragRenderGate\.request\(\)\) return;/);
  assert.match(app, /dragStart: \(\) => \{\s*noticeAtDragStart = state\.notice;\s*dragRenderGate\.begin\(\);/);
  assert.match(app, /if \(dragRenderGate\.end\(\)\) render\(\);/);
  // Cancelled active drag gives user feedback.
  assert.match(app, /t\("rules\.dragCancelled"\)/);
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  assert.match(wire, /handlers\.dragStart\?\.\(\);/);
  assert.match(wire, /handlers\.dragEnd\?\.\(Boolean\(active && !dropped\)\);/);
});

test("M-F2: drop zone cancels outside bounds, commits inside margins", async () => {
  const { dropZoneFor, isOutsideDropZone } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  const zone = dropZoneFor(
    { left: 100, right: 500, top: 200, bottom: 600 }, 0, 400
  );
  // Inside the list and within the reachable stray margins
  // (16px sideways, 64px vertical): still a drop. A desktop
  // pointer drifting far right across the row stays inside.
  assert.equal(isOutsideDropZone(300, 200, zone), false);
  assert.equal(isOutsideDropZone(90, 600, zone), false);
  assert.equal(isOutsideDropZone(450, 400, zone), false);
  assert.equal(isOutsideDropZone(300, 150, zone), false);
  assert.equal(isOutsideDropZone(300, 650, zone), false);
  // Outside the bounds on any side: cancel, no clamp commit.
  assert.equal(isOutsideDropZone(80, 400, zone), true);
  assert.equal(isOutsideDropZone(520, 400, zone), true);
  assert.equal(isOutsideDropZone(300, 120, zone), true);
  assert.equal(isOutsideDropZone(300, 680, zone), true);
  assert.equal(isOutsideDropZone(Number.NaN, 400, zone), true);
});

test("M-F2: outside release cancels with no commit; Esc/blur cancel too", () => {
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  // Outside clears the slot and shows the cancel state pre-release.
  assert.match(wire, /session\.outside = isOutsideDropZone\(/);
  assert.match(wire, /classList\.toggle\("is-drag-cancel", session\.outside\)/);
  assert.match(wire, /classList\.toggle\("is-cancel", session\.outside\)/);
  assert.match(wire, /if \(session\.outside\) \{\s*session\.slot = null;/);
  // Commit requires inside + slot; outside pointerup cannot commit.
  assert.match(wire, /commit && active && !outside && slot !== null/);
  // Touch/keyboard cancel affordances.
  assert.match(wire, /event\.key === "Escape" && session/);
  assert.match(wire, /window\.addEventListener\("blur", onWindowBlur\)/);
  assert.match(wire, /lostpointercapture/);
  assert.match(styleSource, /\.rs-drop-indicator\.is-cancel \{ opacity: 0; \}/);
  assert.match(styleSource, /\.rs-rule-row\.is-dragging\.is-drag-cancel/);
});

test("drag cancel geometry: reachable on full-width touch, no travel cancel", async () => {
  const {
    dropZoneFor, isOutsideDropZone, isInDragCancelZone, isDragActivated
  } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  // Full-width list on a 390px phone; handle centre ~34px from
  // the left edge. The left cancel boundary clamps inside the
  // screen (12px inset), so a ~24px leftward drag reaches it --
  // the old 140px travel / 64px margin boundary was off-screen.
  const zone = dropZoneFor(
    { left: 20, right: 370, top: 200, bottom: 600 }, 0, 400, 390
  );
  assert.equal(zone.left, 12);
  assert.equal(zone.right, 378);
  assert.equal(isOutsideDropZone(34, 400, zone), false);
  assert.equal(isOutsideDropZone(10, 400, zone), true);
  assert.equal(isOutsideDropZone(380, 400, zone), true);
  // Desktop: horizontal drift of any size inside the list bounds
  // never cancels (no travel-based cancel remains).
  const desktop = dropZoneFor(
    { left: 100, right: 900, top: 200, bottom: 600 }, 0, 400, 1280
  );
  assert.equal(isOutsideDropZone(100 + 500, 400, desktop), false);
  assert.doesNotMatch(rulesSource, /isDragCancelOffset|DRAG_CANCEL_OFFSET/);
  // Pure horizontal drag activates (shows cancel state/hint).
  assert.equal(isDragActivated(-30, 0), true);
  assert.equal(isDragActivated(0, 30), true);
  assert.equal(isDragActivated(2, 2), false);
  assert.equal(isDragActivated(Number.NaN, 30), false);
  // Explicit cancel zone: inside its rect cancels, outside not.
  const pill = { left: 115, right: 275, top: 740, bottom: 788 };
  assert.equal(isInDragCancelZone(195, 764, pill), true);
  assert.equal(isInDragCancelZone(34, 764, pill), false);
  assert.equal(isInDragCancelZone(195, 700, pill), false);
  assert.equal(isInDragCancelZone(Number.NaN, 764, pill), false);
  assert.equal(isInDragCancelZone(195, 764, null), false);
  // Wiring: pill created on activation, armed state, removed on
  // finish, styled fixed + pointer-events none.
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  assert.match(wire, /session\.cancelZone\.className = "rs-drag-cancel-zone"/);
  assert.match(wire, /t\("rules\.dragCancelZone"\)/);
  assert.match(wire, /isInDragCancelZone\(/);
  assert.match(wire, /cancelZone\?\.classList\.toggle\("is-armed", session\.outside\)/);
  assert.match(wire, /cancelZone\?\.remove\(\)/);
  assert.match(styleSource, /\.rs-drag-cancel-zone \{[^}]*position: fixed;[^}]*pointer-events: none;/);
  assert.match(styleSource, /\.rs-drag-cancel-zone\.is-armed \{/);
});

test("pointerup recomputes outside/slot from release coordinates", () => {
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  // One shared recomputation for move and up; up runs it with the
  // release event before finishing, so a fast flick-out with no
  // intervening move cancels instead of committing the stale slot.
  assert.match(wire, /const updateDrag = \(event, autoScroll\) => \{/);
  assert.match(wire, /const onPointerMove = \(event\) => updateDrag\(event, true\);/);
  assert.match(
    wire,
    /const onPointerUp = \(event\) => \{\s*if \(!session \|\| event\.pointerId !== session\.pointerId\) return;\s*\/\/ Decide from the release coordinates, not the last move\.\s*updateDrag\(event, false\);\s*if \(session\) finish\(true\);/
  );
});

test("drop resolves against current draft; changed draft aborts", async () => {
  const { resolveCurrentDrop } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  const snapshot = ["a", "b", "c", "d"];
  const visible = ["a", "b", "c", "d"];
  // Unchanged order: index recomputed from current rules.
  assert.deepEqual(
    resolveCurrentDrop(snapshot, makeRules("a", "b", "c", "d"), "b", visible, 4),
    { status: "move", index: 3 }
  );
  // Field edit under the drag (same ids/order) still drops.
  assert.deepEqual(
    resolveCurrentDrop(
      snapshot,
      [{ id: "a" }, { id: "b", enabled: false }, { id: "c" }, { id: "d" }],
      "b", visible, 0
    ),
    { status: "move", index: 0 }
  );
  // Back on its own slot: no-op, not a cancellation.
  assert.deepEqual(
    resolveCurrentDrop(snapshot, makeRules("a", "b", "c", "d"), "b", visible, 1),
    { status: "noop" }
  );
  // Draft replaced under the drag (reordered / rule deleted /
  // rule added / dragged rule gone): abort, never apply the old
  // slot to the new draft.
  for (const current of [
    makeRules("b", "a", "c", "d"),
    makeRules("a", "c", "d"),
    makeRules("a", "b", "c", "d", "e"),
    makeRules("a", "c", "d", "e")
  ]) {
    assert.deepEqual(
      resolveCurrentDrop(snapshot, current, "b", visible, 4),
      { status: "abort" }
    );
  }
  assert.deepEqual(
    resolveCurrentDrop(snapshot, null, "b", visible, 4),
    { status: "abort" }
  );
  // Wiring: snapshot at pointerdown, current rules at drop, and
  // the app supplies the live draft.
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  assert.match(wire, /const snapshotIds = currentRules\(\)\.map/);
  assert.match(wire, /resolveCurrentDrop\(\s*snapshotIds, currentRules\(\), id, visibleIds, slot\s*\)/);
  assert.match(read("app.js"), /currentRules: \(\) => state\.draft\.rules,/);
});

test("drag cancel preserves a notice queued during the drag", async () => {
  const { resolveDragCancelNotice } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  const cancel = "Drag cancelled.";
  const autosaveError = { level: "error", message: "Autosave failed: boom" };
  // Error arrived during the drag (unseen, render queued): both
  // messages show, at error level -- never silently overwritten.
  assert.deepEqual(
    resolveDragCancelNotice(autosaveError, null, cancel),
    { level: "error", message: "Autosave failed: boom Drag cancelled." }
  );
  // A notice already on screen at drag start is replaced by the
  // plain cancel warning, as is a cleared notice.
  assert.deepEqual(
    resolveDragCancelNotice(autosaveError, autosaveError, cancel),
    { level: "warning", message: cancel }
  );
  assert.deepEqual(
    resolveDragCancelNotice(null, autosaveError, cancel),
    { level: "warning", message: cancel }
  );
  // App wiring: snapshot at dragStart, resolve at dragEnd.
  const app = read("app.js");
  assert.match(app, /noticeAtDragStart = state\.notice;/);
  assert.match(app, /notice: resolveDragCancelNotice\(\s*state\.notice, noticeAtDragStart, t\("rules\.dragCancelled"\)\s*\)/);
});
