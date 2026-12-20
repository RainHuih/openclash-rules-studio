import test from "node:test";
import assert from "node:assert/strict";
import {
  LIBRARY_CATEGORY_LAYOUT,
  LIBRARY_COLUMNS,
  LIBRARY_LAYOUT,
  LIBRARY_PAGE_SIZE,
  libraryPageNumbers,
  paginateLibraryItems,
  createLibraryProvider,
  filterLibraryItems,
  isLibraryVariantInstalled,
  librarySourceUrl,
  libraryVariants,
  suggestLibraryTarget
} from "../../package/luci-app-openclash-rules-studio/root/www/luci-static/resources/openclash-rules-studio/library.js";

const groups = [
  { name: "🚀 手动选择", type: "Selector" },
  { name: "🎯 全球直连", type: "Selector" },
  { name: "🌐 社交媒体", type: "Selector" },
  { name: "🚀 GitHub", type: "Selector" },
  { name: "📹 YouTube", type: "Selector" },
  { name: "🎥 Netflix", type: "Selector" },
  { name: "🤖 ChatGPT", type: "Selector" },
  { name: "🤖 Claude", type: "Selector" },
  { name: "🎧 Discord", type: "Selector" },
  { name: "💬 即时通讯", type: "Selector" },
  { name: "📨 Telegram", type: "Selector" },
  { name: "📹 Zoom", type: "Selector" },
  { name: "🍎 苹果服务", type: "Selector" },
  { name: "Ⓜ️ 微软服务", type: "Selector" },
  { name: "🇬 谷歌服务", type: "Selector" },
  { name: "🎮 游戏平台", type: "Selector" },
  { name: "🚀 测速工具", type: "Selector" },
  { name: "🌎 国外媒体", type: "Selector" }
];

function item(overrides = {}) {
  return {
    id: "rule/Clash/ExampleService",
    name: "ExampleService",
    title: "示例服务",
    categories: ["global"],
    source_path: "rule/Clash/ExampleService/ExampleService.yaml",
    standard_url: "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Clash/ExampleService/ExampleService.yaml",
    no_resolve_url: "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Clash/ExampleService/ExampleService_No_Resolve.yaml",
    ...overrides
  };
}

test("library search matches translated titles, names, paths, and categories", () => {
  const items = [
    item(),
    item({
      id: "rule/Clash/Game/GameDownload",
      name: "GameDownload",
      title: "游戏下载",
      categories: ["game"],
      source_path: "rule/Clash/Game/GameDownload/GameDownload.yaml"
    })
  ];

  assert.deepEqual(filterLibraryItems(items, { query: "示例服务" }).map((entry) => entry.name), ["ExampleService"]);
  assert.deepEqual(filterLibraryItems(items, { query: "GameDownload" }).map((entry) => entry.name), ["GameDownload"]);
  assert.deepEqual(filterLibraryItems(items, { category: "game" }).map((entry) => entry.name), ["GameDownload"]);
});

test("library declares a single-column information layout", () => {
  assert.equal(LIBRARY_LAYOUT, "single-column");
  assert.equal(LIBRARY_CATEGORY_LAYOUT, "equal-grid");
});

test("library declares desktop columns and 20-item pages", () => {
  assert.deepEqual(
    LIBRARY_COLUMNS,
    ["Select", "Rule", "Categories", "Path", "Suggested", "Actions"]
  );
  assert.equal(LIBRARY_PAGE_SIZE, 20);
});

test("library pagination returns the requested page and clamps invalid pages", () => {
  const items = Array.from({ length: 45 }, (_, index) => ({ id: `item-${index}` }));

  const second = paginateLibraryItems(items, 2);
  const overflow = paginateLibraryItems(items, 99);
  const empty = paginateLibraryItems([], 8);

  assert.equal(second.page, 2);
  assert.equal(second.totalPages, 3);
  assert.equal(second.start, 20);
  assert.equal(second.end, 40);
  assert.deepEqual(second.items.map((item) => item.id), items.slice(20, 40).map((item) => item.id));
  assert.equal(overflow.page, 3);
  assert.equal(overflow.end, 45);
  assert.equal(empty.page, 1);
  assert.equal(empty.totalPages, 1);
  assert.deepEqual(empty.items, []);
});

test("library page numbers keep first, last, neighbours, and ellipses", () => {
  assert.deepEqual(
    libraryPageNumbers(1, 35),
    [1, 2, 3, 4, 5, "ellipsis", 35]
  );
  assert.deepEqual(
    libraryPageNumbers(18, 35),
    [1, "ellipsis", 17, 18, 19, "ellipsis", 35]
  );
  assert.deepEqual(
    libraryPageNumbers(35, 35),
    [1, "ellipsis", 31, 32, 33, 34, 35]
  );
});

test("library target recommendation prefers exact services and leaves unknowns empty", () => {
  assert.equal(suggestLibraryTarget(item({ name: "Reddit", title: "Reddit" }), groups), "🌐 社交媒体");
  assert.equal(suggestLibraryTarget(item({ name: "GitHub", title: "GitHub" }), groups), "🚀 GitHub");
  assert.equal(suggestLibraryTarget(item({ name: "OpenAI", title: "OpenAI" }), groups), "🤖 ChatGPT");
  assert.equal(suggestLibraryTarget(item({ name: "Claude", title: "Claude" }), groups), "🤖 Claude");
  assert.equal(suggestLibraryTarget(item({ name: "Netflix", title: "Netflix" }), groups), "🎥 Netflix");
  assert.equal(suggestLibraryTarget(item({ name: "Telegram", title: "Telegram" }), groups), "📨 Telegram");
  assert.equal(suggestLibraryTarget(item({ name: "Zoom", title: "Zoom" }), groups), "📹 Zoom");
  assert.equal(suggestLibraryTarget(item({ name: "Speedtest", title: "Speedtest" }), groups), "🚀 测速工具");
  assert.equal(suggestLibraryTarget(item({ name: "GlobalMedia", title: "GlobalMedia" }), groups), "🌎 国外媒体");
  assert.equal(suggestLibraryTarget(item({ name: "Direct", title: "直连", categories: ["advertising"] }), groups), "DIRECT");
  assert.equal(suggestLibraryTarget(item({ name: "Unknown", title: "Unknown", categories: ["other"] }), groups), "");
});

test("library variants retain original names and give No Resolve a suffix", () => {
  const source = item();
  const variants = libraryVariants(source);
  const standard = createLibraryProvider(source, "standard", "🚀 GitHub");
  const noResolve = createLibraryProvider(source, "no-resolve", "🚀 GitHub");

  assert.deepEqual(variants.map((variant) => variant.id), ["standard", "no-resolve"]);
  assert.equal(standard.name, "ExampleService");
  assert.equal(standard.url, source.standard_url);
  assert.equal(standard.path, "./rule_provider/ExampleService.yaml");
  assert.equal(noResolve.name, "ExampleService-NoResolve");
  assert.equal(noResolve.url, source.no_resolve_url);
  assert.equal(noResolve.path, "./rule_provider/ExampleService-NoResolve.yaml");
  assert.equal(noResolve.proxy, "🚀 GitHub");
});

test("installed detection compares the selected variant URL", () => {
  const source = item();
  const providers = [
    {
      id: "p1",
      name: "ExampleService",
      type: "http",
      url: source.standard_url
    }
  ];

  assert.equal(isLibraryVariantInstalled(source, "standard", providers), true);
  assert.equal(isLibraryVariantInstalled(source, "no-resolve", providers), false);
});

test("librarySourceUrl only allows https catalog sources", () => {
  assert.equal(
    librarySourceUrl("https://github.com/blackmatrix7/ios_rule_script"),
    "https://github.com/blackmatrix7/ios_rule_script"
  );
  const fallback = "https://github.com/blackmatrix7/ios_rule_script";
  for (const bad of [
    "javascript:alert(1)",
    "data:text/html,<script>1</script>",
    "http://example.com/catalog",
    "//example.com/catalog",
    "",
    null,
    undefined
  ]) {
    assert.equal(librarySourceUrl(bad), fallback, String(bad));
  }
});
