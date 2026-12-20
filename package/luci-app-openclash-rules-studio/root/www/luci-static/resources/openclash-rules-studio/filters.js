export const FILTER_COLUMNS = Object.freeze(["#", "Pattern", "Actions"]);

export function normalizeFilters(text, existing = []) {
  const seen = new Set(existing.map((filter) => filter.value));
  const filters = [];
  let duplicates = 0;
  String(text || "").split(/\r?\n/).forEach((raw) => {
    const value = raw.trim();
    if (!value || value.startsWith("#")) return;
    if (seen.has(value)) {
      duplicates += 1;
      return;
    }
    seen.add(value);
    filters.push({
      id: `filter-${Date.now()}-${filters.length}-${Math.random().toString(16).slice(2)}`,
      value
    });
  });
  return { filters, duplicates };
}

// Inline add area state, kept across re-renders (autosave etc.) so
// an open area with typed text is not lost when the page re-renders.
let addOpen = false;
let addText = "";

export function renderFiltersWorkspace(state, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace rs-filters-workspace";
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>Fake-IP exclusions</h3>
        <p class="rs-muted">These entries affect DNS answers, not routing decisions.</p>
      </div>
      <button class="cbi-button cbi-button-apply" type="button" aria-expanded="${addOpen}">Add filter</button>
    </div>
    <div class="rs-filter-add" ${addOpen ? "" : "hidden"}>
      <label>
        Filters
        <textarea rows="4" placeholder="One domain or pattern per line"></textarea>
      </label>
      <div class="rs-filter-add-actions">
        <button class="cbi-button" type="button" data-add-cancel>Cancel</button>
        <button class="cbi-button cbi-button-apply" type="button" data-add-confirm>Add filters</button>
      </div>
    </div>
    ${state.draft.fake_ip_filters.length ? `
    <div class="rs-filter-columns" aria-hidden="true">
      ${FILTER_COLUMNS.map((label) =>
        `<span${label === "Actions" ? ' class="rs-filter-column-actions"' : ""}>${label}</span>`
      ).join("")}
    </div>` : ""}
    <div class="rs-filter-list"></div>
  `;
  const addArea = root.querySelector(".rs-filter-add");
  const addTextarea = addArea.querySelector("textarea");
  addTextarea.value = addText;
  addTextarea.addEventListener("input", () => { addText = addTextarea.value; });
  const list = root.querySelector(".rs-filter-list");
  if (!state.draft.fake_ip_filters.length) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 5h16l-6 7v5l-4 2v-7z"/></svg><p>No Fake-IP exclusions yet.</p>';
    list.appendChild(empty);
  }
  state.draft.fake_ip_filters.forEach((filter, index) => {
    const row = document.createElement("div");
    const invalid = /\s/.test(filter.value) || filter.value.startsWith("#");
    row.className = invalid ? "rs-filter-row rs-filter-invalid" : "rs-filter-row";
    if (invalid) row.title = "Invalid filter: contains whitespace";
    const order = document.createElement("span");
    order.className = "rs-rule-index rs-filter-index";
    order.textContent = String(index + 1);
    const value = document.createElement("code");
    value.className = "rs-filter-pattern";
    value.textContent = filter.value;
    value.title = filter.value;
    const actions = document.createElement("div");
    actions.className = "rs-row-actions rs-filter-actions";
    actions.append(
      moveButton("↑", "Move filter up", index === 0, () => handlers.move(filter.id, index - 1)),
      moveButton("↓", "Move filter down", index === state.draft.fake_ip_filters.length - 1, () => handlers.move(filter.id, index + 1)),
      moveButton("Edit", `Edit ${filter.value}`, false, () => handlers.edit(filter)),
      moveButton("×", `Delete ${filter.value}`, false, () => handlers.remove(filter.id))
    );
    row.append(order, value, actions);
    list.appendChild(row);
  });

  const toggleButton = root.querySelector(".rs-toolbar button");
  const setAddOpen = (open) => {
    addOpen = open;
    addArea.hidden = !open;
    toggleButton.setAttribute("aria-expanded", String(open));
    if (open) addTextarea.focus();
  };
  toggleButton.addEventListener("click", () => setAddOpen(!addOpen));
  addArea.querySelector("[data-add-cancel]").addEventListener("click", () => {
    addText = "";
    addTextarea.value = "";
    setAddOpen(false);
  });
  addArea.querySelector("[data-add-confirm]").addEventListener("click", () => {
    const text = addTextarea.value;
    addText = "";
    addOpen = false;
    handlers.paste(text);
  });
  return root;
}

function moveButton(label, ariaLabel, disabled, onClick) {
  const button = document.createElement("button");
  button.className = "cbi-button";
  button.type = "button";
  button.textContent = label;
  button.setAttribute("aria-label", ariaLabel);
  button.disabled = disabled;
  button.addEventListener("click", onClick);
  return button;
}
