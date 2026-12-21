import { t } from "./i18n.js?v=0.1.1-r23.7";

// FILTER_COLUMNS stays the stable English contract; the header
// renders through these keys.
export const FILTER_COLUMNS = Object.freeze(["#", "Pattern", "Actions"]);
const FILTER_COLUMN_KEYS = Object.freeze({
  "#": null,
  Pattern: "filters.columnPattern",
  Actions: "provider.columnActions"
});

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
        <h3>${t("filters.title")}</h3>
        <p class="rs-muted">${t("filters.subtitle")}</p>
      </div>
      <button class="cbi-button cbi-button-apply" type="button" aria-expanded="${addOpen}">${t("filters.add")}</button>
    </div>
    <div class="rs-filter-add" ${addOpen ? "" : "hidden"}>
      <label>
        ${t("filters.label")}
        <textarea rows="4" placeholder="${t("filters.placeholder")}"></textarea>
      </label>
      <div class="rs-filter-add-actions">
        <button class="cbi-button" type="button" data-add-cancel>${t("common.cancel")}</button>
        <button class="cbi-button cbi-button-apply" type="button" data-add-confirm>${t("filters.addFilters")}</button>
      </div>
    </div>
    ${state.draft.fake_ip_filters.length ? `
    <div class="rs-filter-columns" aria-hidden="true">
      ${FILTER_COLUMNS.map((label) =>
        `<span${label === "Actions" ? ' class="rs-filter-column-actions"' : ""}>${FILTER_COLUMN_KEYS[label] ? t(FILTER_COLUMN_KEYS[label]) : label}</span>`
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
    empty.innerHTML = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M4 5h16l-6 7v5l-4 2v-7z"/></svg><p>${t("filters.empty")}</p>`;
    list.appendChild(empty);
  }
  state.draft.fake_ip_filters.forEach((filter, index) => {
    const row = document.createElement("div");
    const invalid = /\s/.test(filter.value) || filter.value.startsWith("#");
    row.className = invalid ? "rs-filter-row rs-filter-invalid" : "rs-filter-row";
    if (invalid) row.title = t("filters.invalidTitle");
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
      moveButton("↑", t("filters.moveUp"), index === 0, () => handlers.move(filter.id, index - 1)),
      moveButton("↓", t("filters.moveDown"), index === state.draft.fake_ip_filters.length - 1, () => handlers.move(filter.id, index + 1)),
      moveButton(t("common.edit"), t("filters.editAria", { value: filter.value }), false, () => handlers.edit(filter)),
      moveButton("×", t("filters.deleteAria", { value: filter.value }), false, () => handlers.remove(filter.id))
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
