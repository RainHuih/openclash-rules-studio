// Backups workspace: apply backups taken before each apply, with a
// redacted diff against the live config and restore through the
// same apply safety path (handled by the caller).

export function formatBackupSize(bytes) {
  const size = Number(bytes) || 0;
  if (size < 1024) return `${size} B`;
  if (size < 1024 * 1024) return `${(size / 1024).toFixed(1)} KB`;
  return `${(size / (1024 * 1024)).toFixed(1)} MB`;
}

export function formatBackupTime(iso) {
  const date = new Date(iso || "");
  if (Number.isNaN(date.getTime())) return String(iso || "");
  return date.toLocaleString();
}

// Short change counts for a backup diff dialog. The backend diff
// shape is {rules: [], filters: [], providers: [], identical}.
export function backupDiffSummary(diff) {
  if (!diff || diff.identical) return "Identical to the live configuration.";
  const parts = [];
  const count = (entries, label) => {
    const length = Array.isArray(entries) ? entries.length : 0;
    if (length) parts.push(`${length} ${label}${length === 1 ? "" : "s"} changed`);
  };
  count(diff.rules, "rule");
  count(diff.providers, "provider");
  count(diff.filters, "filter");
  return parts.length ? parts.join(" · ") : "Configuration text differs.";
}

// While the list is loading or failed to load, the rows on screen
// are stale: their Diff/Restore actions must not fire against a
// list the backend may no longer agree with. A restore in flight
// locks every row too.
export function backupActionsDisabled(view) {
  return view.phase === "loading" || view.phase === "error" ||
    Boolean(view.restoringId);
}

export function renderBackupsWorkspace(view, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace rs-backups-workspace";
  root.setAttribute("aria-labelledby", "rs-backups-title");
  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3 id="rs-backups-title">Backups</h3>
        <p class="rs-muted">Saved automatically before each apply. Restoring runs the same validation, reload and rollback checks as applying.</p>
      </div>
      <div class="rs-actions">
        <button class="cbi-button" data-refresh-backups type="button">Refresh</button>
      </div>
    </div>
    <p class="rs-form-status" data-backups-status role="status" aria-live="polite"></p>
    <div class="rs-backup-list"></div>
  `;

  const status = root.querySelector("[data-backups-status]");
  const list = root.querySelector(".rs-backup-list");
  const backups = Array.isArray(view.backups) ? view.backups : [];

  if (view.phase === "loading") {
    status.textContent = "Loading backups…";
  } else if (view.phase === "error") {
    status.textContent = view.error || "Backups could not be loaded.";
    status.dataset.level = "error";
  } else if (view.phase === "ready" && view.result) {
    status.textContent = view.result;
  }

  if (view.phase === "ready" && !backups.length) {
    const empty = document.createElement("div");
    empty.className = "rs-empty";
    empty.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><path d="M12 3v12m0 0 4-4m-4 4-4-4"/><path d="M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2"/></svg><p>No backups yet. One is saved before each apply.</p>';
    list.appendChild(empty);
  }

  backups.forEach((backup) => {
    const row = document.createElement("article");
    row.className = "rs-backup-row";
    const info = document.createElement("div");
    info.className = "rs-backup-info";
    const time = document.createElement("strong");
    time.textContent = formatBackupTime(backup.time);
    const meta = document.createElement("span");
    meta.className = "rs-muted";
    meta.textContent = `${formatBackupSize(backup.size)} · ${String(backup.sha256 || "").slice(0, 8)}`;
    info.append(time, meta);

    const actions = document.createElement("div");
    actions.className = "rs-row-actions";
    const diffButton = document.createElement("button");
    diffButton.type = "button";
    diffButton.className = "cbi-button";
    diffButton.textContent = "Diff";
    diffButton.disabled = backupActionsDisabled(view);
    diffButton.setAttribute("aria-label", `Show diff for backup from ${formatBackupTime(backup.time)}`);
    diffButton.addEventListener("click", () => handlers.diff?.(backup));
    const restoreButton = document.createElement("button");
    restoreButton.type = "button";
    restoreButton.className = "cbi-button cbi-button-apply";
    restoreButton.textContent = view.restoringId === backup.id ? "Restoring…" : "Restore";
    restoreButton.disabled = backupActionsDisabled(view);
    restoreButton.setAttribute("aria-label", `Restore backup from ${formatBackupTime(backup.time)}`);
    restoreButton.addEventListener("click", () => handlers.restore?.(backup));
    actions.append(diffButton, restoreButton);
    row.append(info, actions);
    list.appendChild(row);
  });

  const refreshButton = root.querySelector("[data-refresh-backups]");
  refreshButton.disabled = view.phase === "loading" || Boolean(view.restoringId);
  refreshButton.addEventListener("click", () => handlers.refresh?.());
  return root;
}
