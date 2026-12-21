import {
  buildRuleListPath,
  findRuleListConflict
} from "./providers.js?v=0.1.1-r23.2";
import { t, tn } from "./i18n.js?v=0.1.1-r23.2";

export const LIBRARY_PAGE_SIZE = 20;
export const LIBRARY_LAYOUT = "single-column";
export const LIBRARY_CATEGORY_LAYOUT = "equal-grid";
// LIBRARY_COLUMNS stays the stable English contract; the header
// renders through these keys.
export const LIBRARY_COLUMNS = Object.freeze([
  "Select",
  "Rule",
  "Categories",
  "Path",
  "Suggested",
  "Actions"
]);
const LIBRARY_COLUMN_KEYS = Object.freeze({
  Select: "library.columnSelect",
  Rule: "library.columnRule",
  Categories: "library.columnCategories",
  Path: "library.columnPath",
  Suggested: "library.columnSuggested",
  Actions: "library.columnActions"
});

const SERVICE_TARGETS = [
  [/^direct$/, "DIRECT"],
  [/github|gitlab|gitbook|jsdelivr/, "🚀 GitHub"],
  [/discord/, "🎧 Discord"],
  [/youtube|youtubemusic/, "📹 YouTube"],
  [/netflix/, "🎥 Netflix"],
  [/disney/, "🎥 DisneyPlus"],
  [/hbo/, "🎥 HBO"],
  [/primevideo/, "🎥 PrimeVideo"],
  [/appletv/, "🎥 AppleTV+"],
  [/spotify/, "🎻 Spotify"],
  [/tiktok/, "🎶 TikTok"],
  [/^telegram$/, "📨 Telegram"],
  [/^zoom$/, "📹 Zoom"],
  [/speedtest/, "🚀 测速工具"],
  [/globalmedia/, "🌎 国外媒体"],
  [/whatsapp|kakaotalk|line|slack|potatochat/, "💬 即时通讯"],
  [/chatgpt|openai/, "🤖 ChatGPT"],
  [/claude|anthropic/, "🤖 Claude"],
  [/copilot/, "🤖 Copilot"],
  [/gemini|bardai/, "🤖 Gemini"],
  [/grok/, "🤖 Grok"],
  [/linkedin|twitter|facebook|instagram|threads|reddit|truthsocial/, "🌐 社交媒体"],
  [/steam/, "🎮 Steam"],
  [/playstation|xbox|nintendo|epic|riot|blizzard|hoyoverse/, "🎮 游戏平台"],
  [/onedrive/, "💾 OneDrive"],
  [/microsoft|bing|teams/, "Ⓜ️ 微软服务"],
  [/googledrive|googlesearch|googlevoice|googlefcm|googleearth|google/, "🇬 谷歌服务"],
  [/apple|siri|icloud|appstore|testflight|findmy/, "🍎 苹果服务"]
];

const CATEGORY_TARGETS = {
  advertising: "REJECT",
  reject: "REJECT",
  mainland: "🎯 全球直连",
  "mainland-media": "🎯 全球直连",
  media: "🌎 国外媒体",
  "global-media": "🌎 国外媒体",
  game: "🎮 游戏平台",
  apple: "🍎 苹果服务",
  microsoft: "Ⓜ️ 微软服务",
  google: "🇬 谷歌服务"
};

export function normalizeLibraryLabel(value) {
  return String(value || "")
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "");
}

const DEFAULT_LIBRARY_SOURCE_URL = "https://github.com/blackmatrix7/ios_rule_script";

// Catalog source_url is backend-supplied: only https: may become an
// href, anything else falls back to the canonical source.
export function librarySourceUrl(value) {
  try {
    const url = new URL(String(value || ""));
    return url.protocol === "https:" ? url.href : DEFAULT_LIBRARY_SOURCE_URL;
  } catch {
    return DEFAULT_LIBRARY_SOURCE_URL;
  }
}

function asArray(value) {
  return Array.isArray(value) ? value : [];
}

export function paginateLibraryItems(items, requestedPage = 1, pageSize = LIBRARY_PAGE_SIZE) {
  const allItems = asArray(items);
  const size = Math.max(1, Number(pageSize) || LIBRARY_PAGE_SIZE);
  const totalPages = Math.max(1, Math.ceil(allItems.length / size));
  const page = Math.min(
    Math.max(1, Number(requestedPage) || 1),
    totalPages
  );
  const start = (page - 1) * size;
  const end = Math.min(start + size, allItems.length);
  return {
    items: allItems.slice(start, end),
    page,
    pageSize: size,
    totalPages,
    totalItems: allItems.length,
    start,
    end
  };
}

export function libraryPageNumbers(requestedPage, requestedTotalPages) {
  const totalPages = Math.max(1, Number(requestedTotalPages) || 1);
  const page = Math.min(
    Math.max(1, Number(requestedPage) || 1),
    totalPages
  );
  if (totalPages <= 7) {
    return Array.from({ length: totalPages }, (_, index) => index + 1);
  }
  if (page <= 4) {
    return [1, 2, 3, 4, 5, "ellipsis", totalPages];
  }
  if (page >= totalPages - 3) {
    return [1, "ellipsis", totalPages - 4, totalPages - 3, totalPages - 2, totalPages - 1, totalPages];
  }
  return [1, "ellipsis", page - 1, page, page + 1, "ellipsis", totalPages];
}

export function filterLibraryItems(items, options = {}) {
  const query = normalizeLibraryLabel(options.query);
  const category = options.category || "all";
  return asArray(items).filter((item) => {
    if (category !== "all" && !asArray(item.categories).includes(category)) return false;
    if (!query) return true;
    return [
      item.title,
      item.name,
      item.source_path,
      ...asArray(item.categories)
    ].some((value) => normalizeLibraryLabel(value).includes(query));
  });
}

export function libraryVariants(item) {
  const variants = [
    {
      id: "standard",
      label: t("library.variantStandard"),
      name: item.name,
      url: item.standard_url
    }
  ];
  if (item.no_resolve_url) {
    variants.push({
      id: "no-resolve",
      label: t("library.variantNoResolve"),
      name: `${item.name}-NoResolve`,
      url: item.no_resolve_url
    });
  }
  return variants;
}

function groupTargetExists(groups, target) {
  if (target === "DIRECT" || target === "REJECT") return true;
  return asArray(groups).some((group) => group.name === target && group.name !== "GLOBAL");
}

export function suggestLibraryTarget(item, groups) {
  const label = normalizeLibraryLabel(item?.name);
  for (const [pattern, target] of SERVICE_TARGETS) {
    if (pattern.test(label) && groupTargetExists(groups, target)) return target;
  }

  for (const category of asArray(item?.categories)) {
    const target = CATEGORY_TARGETS[category];
    if (target && groupTargetExists(groups, target)) return target;
  }
  return "";
}

function normalizedProviderUrl(value) {
  try {
    const url = new URL(value);
    url.hash = "";
    return url.toString();
  } catch {
    return String(value || "");
  }
}

export function isLibraryVariantInstalled(item, variantId, providers) {
  const variant = libraryVariants(item).find((entry) => entry.id === variantId);
  if (!variant) return false;
  const expected = normalizedProviderUrl(variant.url);
  return asArray(providers).some((provider) =>
    provider?.type === "http" &&
    normalizedProviderUrl(provider.url) === expected
  );
}

export function isLibraryItemInstalled(item, providers) {
  return libraryVariants(item).every((variant) =>
    isLibraryVariantInstalled(item, variant.id, providers)
  );
}

export function createLibraryProvider(item, variantId = "standard", proxy = "DIRECT") {
  const variant = libraryVariants(item).find((entry) => entry.id === variantId) ||
    libraryVariants(item)[0];
  const name = variant.name;
  return {
    id: `library-${normalizeLibraryLabel(item.id)}-${variant.id}`,
    name,
    type: "http",
    behavior: "classical",
    format: "yaml",
    url: variant.url,
    path: buildRuleListPath(name, "yaml"),
    interval: 86400,
    proxy: proxy || "DIRECT",
    payload: [],
    extra: {}
  };
}

export function findLibraryProviderConflict(provider, existingProviders = [], excludeId = null) {
  return findRuleListConflict(provider, existingProviders, excludeId);
}

export function defaultLibraryDownloadProxy(groups) {
  return groupTargetExists(groups, "🚀 GitHub") ? "🚀 GitHub" : "DIRECT";
}

export function escapeLibraryHtml(value) {
  return String(value || "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

function categoryLabel(catalog, categoryId) {
  return asArray(catalog?.categories).find((category) => category.id === categoryId)?.label || categoryId;
}

function sourceTreeUrl(item) {
  return `https://github.com/blackmatrix7/ios_rule_script/tree/master/${item.id}`;
}

export function renderLibraryWorkspace(state, handlers, view = {}) {
  const root = document.createElement("section");
  root.className = "rs-workspace rs-library";
  root.dataset.layout = LIBRARY_LAYOUT;
  root.dataset.categoryLayout = LIBRARY_CATEGORY_LAYOUT;
  root.setAttribute("aria-labelledby", "rs-library-title");
  const library = state.library || { phase: "idle", catalog: null, error: null };
  const catalog = library.catalog;
  const local = {
    query: view.query || "",
    category: view.category || "all",
    page: Math.max(1, Number(view.page) || 1),
    selected: view.selected instanceof Set ? view.selected : new Set(view.selected || [])
  };

  if (library.phase === "loading" || library.phase === "idle") {
    root.innerHTML = `
      <div class="rs-toolbar">
        <div>
          <h3 id="rs-library-title">${t("library.title")}</h3>
          <p class="rs-muted">${t("library.checking")}</p>
        </div>
        <button class="cbi-button" type="button" disabled>${t("common.refresh")}</button>
      </div>
      <div class="rs-library-loading" aria-live="polite">
        <span></span><span></span><span></span>
      </div>
    `;
    return root;
  }

  if (library.phase === "error") {
    root.innerHTML = `
      <div class="rs-toolbar">
        <div>
          <h3 id="rs-library-title">${t("library.title")}</h3>
          <p class="rs-muted">${t("library.unavailable")}</p>
        </div>
        <button class="cbi-button" type="button" data-refresh>${t("common.retry")}</button>
      </div>
      <div class="rs-library-error" role="alert">
        <strong>${t("library.loadFailed")}</strong>
        <span>${escapeLibraryHtml(library.error || t("library.loadFailedHint"))}</span>
      </div>
    `;
    root.querySelector("[data-refresh]").addEventListener("click", handlers.refresh);
    return root;
  }

  const items = asArray(catalog?.items);
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3 id="rs-library-title">${t("library.title")}</h3>
        <p class="rs-muted">
          ${escapeLibraryHtml(t("library.summary", {
            count: items.length,
            checked: catalog?.checked_at || t("provider.justNow")
          }))}<a href="${escapeLibraryHtml(librarySourceUrl(catalog?.source_url))}"
             target="_blank" rel="noopener noreferrer">${t("common.source")}</a>
        </p>
      </div>
      <div class="rs-actions">
        <button class="cbi-button" type="button" data-refresh>${t("common.refresh")}</button>
      </div>
    </div>
    <div class="rs-library-controls">
      <input class="rs-library-search" type="search" placeholder="${t("library.searchPlaceholder")}"
             aria-label="${t("library.searchAria")}" value="${escapeLibraryHtml(local.query)}">
    </div>
    <div class="rs-library-categories" role="group" aria-label="${t("library.filterByCategory")}"></div>
    <div class="rs-library-selection" hidden>
      <span data-selection-count>${t("library.selectedCount", { count: 0 })}</span>
      <button class="cbi-button" type="button" data-clear-selection>${t("common.clear")}</button>
      <button class="cbi-button cbi-button-apply" type="button" data-add-selected>${t("library.addSelected")}</button>
    </div>
    <div class="rs-library-result-summary" aria-live="polite"></div>
    <div class="rs-library-columns" aria-hidden="true">
      ${LIBRARY_COLUMNS.map((label) => `<span>${escapeLibraryHtml(t(LIBRARY_COLUMN_KEYS[label]))}</span>`).join("")}
    </div>
    <div class="rs-library-grid"></div>
    <nav class="rs-library-pagination" aria-label="${t("library.pagesAria")}" hidden>
      <button class="cbi-button" type="button" data-page-prev>${t("common.previous")}</button>
      <div class="rs-library-page-numbers" data-page-numbers></div>
      <span class="rs-library-page-summary" data-page-summary></span>
      <button class="cbi-button" type="button" data-page-next>${t("common.next")}</button>
    </nav>
  `;

  const search = root.querySelector(".rs-library-search");
  const categories = root.querySelector(".rs-library-categories");
  const grid = root.querySelector(".rs-library-grid");
  const summary = root.querySelector(".rs-library-result-summary");
  const selectionBar = root.querySelector(".rs-library-selection");
  const selectionCount = root.querySelector("[data-selection-count]");
  const addSelected = root.querySelector("[data-add-selected]");
  const pagination = root.querySelector(".rs-library-pagination");
  const pageNumbers = root.querySelector("[data-page-numbers]");
  const pageSummary = root.querySelector("[data-page-summary]");
  const previousPage = root.querySelector("[data-page-prev]");
  const nextPage = root.querySelector("[data-page-next]");
  root.querySelector("[data-refresh]").addEventListener("click", handlers.refresh);

  view.query = local.query;
  view.category = local.category;
  view.page = local.page;
  view.selected = local.selected;

  const categoryEntries = [
    { id: "all", label: t("library.all"), count: items.length },
    ...asArray(catalog?.categories).map((category) => ({
      id: category.id,
      label: category.label,
      count: category.count
    }))
  ];

  function updateSelection() {
    const selectedItems = items.filter((item) => local.selected.has(item.id));
    selectionBar.hidden = selectedItems.length === 0;
    selectionCount.textContent = t("library.selectedCount", { count: selectedItems.length });
    addSelected.textContent = t("library.addSelectedCount", { count: selectedItems.length });
  }

  function drawCategories() {
    categories.replaceChildren();
    categoryEntries.forEach((category) => {
      const button = document.createElement("button");
      button.type = "button";
      button.className = "rs-library-category";
      const label = document.createElement("span");
      label.className = "rs-library-category-label";
      label.textContent = category.label;
      const count = document.createElement("span");
      count.className = "rs-library-category-count";
      count.textContent = String(category.count);
      button.append(label, count);
      button.setAttribute("aria-pressed", local.category === category.id ? "true" : "false");
      button.addEventListener("click", () => {
        local.category = category.id;
        local.page = 1;
        view.category = local.category;
        view.page = local.page;
        drawCategories();
        drawResults();
      });
      categories.appendChild(button);
    });
  }

  function drawPagination(paged) {
    pagination.hidden = paged.totalPages <= 1;
    previousPage.disabled = paged.page <= 1;
    nextPage.disabled = paged.page >= paged.totalPages;
    pageSummary.textContent = t("library.pageOf", { page: paged.page, total: paged.totalPages });
    pageNumbers.replaceChildren();
    libraryPageNumbers(paged.page, paged.totalPages).forEach((entry) => {
      if (entry === "ellipsis") {
        const ellipsis = document.createElement("span");
        ellipsis.className = "rs-library-page-ellipsis";
        ellipsis.textContent = "…";
        pageNumbers.appendChild(ellipsis);
        return;
      }
      const button = document.createElement("button");
      button.type = "button";
      button.className = "rs-library-page-number";
      button.textContent = String(entry);
      button.setAttribute("aria-label", t("library.pageAria", { page: entry }));
      if (entry === paged.page) button.setAttribute("aria-current", "page");
      button.addEventListener("click", () => goToPage(entry));
      pageNumbers.appendChild(button);
    });
  }

  function goToPage(page) {
    local.page = page;
    view.page = page;
    drawResults();
    summary.scrollIntoView({ block: "start" });
  }

  function drawResults() {
    const filtered = filterLibraryItems(items, {
      query: local.query,
      category: local.category
    });
    const paged = paginateLibraryItems(filtered, local.page);
    local.page = paged.page;
    view.page = paged.page;
    const shown = paged.items;
    grid.replaceChildren();
    summary.textContent = paged.totalItems
      ? t("library.showing", {
          start: paged.start + 1, end: paged.end,
          total: paged.totalItems, page: paged.page,
          totalPages: paged.totalPages
        })
      : t("library.showingEmpty");
    drawPagination(paged);

    if (!filtered.length) {
      const empty = document.createElement("p");
      empty.className = "rs-empty";
      empty.textContent = t("library.noMatch");
      grid.appendChild(empty);
      updateSelection();
      return;
    }

    shown.forEach((item) => {
      const recommended = suggestLibraryTarget(item, state.groups);
      const variants = libraryVariants(item);
      const installedCount = variants.filter((variant) =>
        isLibraryVariantInstalled(item, variant.id, state.draft.providers)
      ).length;
      const installed = installedCount === variants.length;
      const partiallyInstalled = installedCount > 0 && !installed;
      const categoryTags = asArray(item.categories)
        .map((category) => `<span>${escapeLibraryHtml(categoryLabel(catalog, category))}</span>`)
        .join("");
      const card = document.createElement("article");
      card.className = `rs-library-card${installed ? " is-installed" : ""}`;
      card.innerHTML = `
        <label class="rs-library-select" title="${escapeLibraryHtml(t("library.selectAria", { title: item.title || "" }))}">
          <input type="checkbox" ${installed ? "disabled" : ""}
                 ${local.selected.has(item.id) ? "checked" : ""}>
          <span class="sr-only">${escapeLibraryHtml(t("library.selectAria", { title: item.title || "" }))}</span>
        </label>
        <div class="rs-library-card-title">
          <strong>${escapeLibraryHtml(item.title || item.name)}</strong>
          <span>
            <code>${escapeLibraryHtml(item.name)}</code>
            <small>${tn("library.variants", variants.length)}</small>
          </span>
        </div>
        <div class="rs-library-tags">${categoryTags}</div>
        <p class="rs-library-path">${escapeLibraryHtml(item.source_path)}</p>
        <p class="rs-library-card-meta ${recommended ? "" : "is-missing"}">
          ${recommended ? escapeLibraryHtml(t("library.suggested", { target: recommended })) : t("library.targetRequired")}
        </p>
        <div class="rs-library-card-actions">
          <span class="rs-library-status">${installed ? t("common.installed") : partiallyInstalled ? t("common.partial") : t("common.available")}</span>
          <a href="${escapeLibraryHtml(sourceTreeUrl(item))}" target="_blank" rel="noopener noreferrer">GitHub</a>
          <button type="button" class="cbi-button cbi-button-apply" ${installed ? "disabled" : ""}>
            ${installed ? t("common.installed") : t("common.add")}
          </button>
        </div>
      `;
      const checkbox = card.querySelector('input[type="checkbox"]');
      checkbox.addEventListener("change", () => {
        if (checkbox.checked) local.selected.add(item.id);
        else local.selected.delete(item.id);
        updateSelection();
      });
      card.querySelector(".rs-library-card-actions button").addEventListener("click", () => handlers.addOne(item));
      grid.appendChild(card);
    });
    updateSelection();
  }

  search.addEventListener("input", () => {
    local.query = search.value;
    local.page = 1;
    view.query = local.query;
    view.page = local.page;
    drawResults();
  });
  root.querySelector("[data-clear-selection]").addEventListener("click", () => {
    local.selected.clear();
    drawResults();
  });
  addSelected.addEventListener("click", () => {
    const selectedItems = items.filter((item) => local.selected.has(item.id));
    if (selectedItems.length) handlers.addBatch(selectedItems);
  });
  previousPage.addEventListener("click", () => goToPage(local.page - 1));
  nextPage.addEventListener("click", () => goToPage(local.page + 1));

  drawCategories();
  drawResults();
  return root;
}
