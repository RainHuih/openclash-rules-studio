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
