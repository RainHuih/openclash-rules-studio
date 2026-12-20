export const WORKSPACE_TABS = Object.freeze([
  ["rules", "Rules"],
  ["test", "Test"],
  ["providers", "Rule Lists"],
  ["library", "Library"],
  ["filters", "Fake-IP"],
  ["backups", "Backups"],
  ["about", "About"]
]);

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
