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
  assert.match(wire, /handlers\.move\(id, finalIndex\)/);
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
  assert.match(app, /dragStart: \(\) => dragRenderGate\.begin\(\),/);
  assert.match(app, /if \(dragRenderGate\.end\(\)\) render\(\);/);
  // Cancelled active drag gives user feedback.
  assert.match(app, /t\("rules\.dragCancelled"\)/);
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  assert.match(wire, /handlers\.dragStart\?\.\(\);/);
  assert.match(wire, /handlers\.dragEnd\?\.\(Boolean\(active && !dropped\)\);/);
});

test("M-F2: drop zone cancels far outside, commits inside margins", async () => {
  const { dropZoneFor, isOutsideDropZone } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  const zone = dropZoneFor(
    { left: 100, right: 500, top: 200, bottom: 600 }, 0, 400
  );
  // Inside the list and within the stray margins: still a drop.
  assert.equal(isOutsideDropZone(300, 200, zone), false);
  assert.equal(isOutsideDropZone(50, 600, zone), false);
  assert.equal(isOutsideDropZone(300, 120, zone), false);
  assert.equal(isOutsideDropZone(300, 690, zone), false);
  // Far outside on any side: cancel, no clamp to first/last slot.
  assert.equal(isOutsideDropZone(20, 400, zone), true);
  assert.equal(isOutsideDropZone(580, 400, zone), true);
  assert.equal(isOutsideDropZone(300, 90, zone), true);
  assert.equal(isOutsideDropZone(300, 710, zone), true);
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

test("M-F2: long sideways drag cancels even on a full-width list", async () => {
  const { isDragCancelOffset, DRAG_CANCEL_OFFSET_X_PX } = await import(
    "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/rules.js"
  );
  assert.equal(isDragCancelOffset(0), false);
  assert.equal(isDragCancelOffset(DRAG_CANCEL_OFFSET_X_PX), false);
  assert.equal(isDragCancelOffset(DRAG_CANCEL_OFFSET_X_PX + 1), true);
  assert.equal(isDragCancelOffset(-DRAG_CANCEL_OFFSET_X_PX - 1), true);
  assert.equal(isDragCancelOffset(Number.NaN), false);
  const wire = rulesSource.slice(rulesSource.indexOf("function wireRuleDrag"));
  assert.match(wire, /isDragCancelOffset\(event\.clientX - session\.startX\)/);
});
