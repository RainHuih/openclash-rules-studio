import { t } from "./i18n.js?v=0.1.1-r23.1";

// English labels stay as the fallback identity of each tab; the
// rendered label comes from tabLabel() so it follows the UI language.
export const WORKSPACE_TABS = Object.freeze([
  ["rules", "Rules"],
  ["test", "Test"],
  ["providers", "Rule Lists"],
  ["library", "Library"],
  ["filters", "Fake-IP"],
  ["backups", "Backups"],
  ["about", "About"]
]);

export function tabLabel(id) {
  const fallback = WORKSPACE_TABS.find(([tabId]) => tabId === id)?.[1];
  if (!fallback) return id;
  const label = t(`tabs.${id}`);
  return label === `tabs.${id}` ? fallback : label;
}

export function shouldLoadLibrary(previousTab, nextTab) {
  return nextTab === "library" && previousTab !== "library";
}

// Roving-tabindex keyboard model for the tablist: Left/Right move
// (wrapping), Home/End jump to the ends. Returns the next index or
// null for keys the tablist does not handle.
export function nextTabIndex(currentIndex, key, count) {
  if (!count) return null;
  switch (key) {
    case "ArrowRight": return (currentIndex + 1) % count;
    case "ArrowLeft": return (currentIndex - 1 + count) % count;
    case "Home": return 0;
    case "End": return count - 1;
    default: return null;
  }
}
