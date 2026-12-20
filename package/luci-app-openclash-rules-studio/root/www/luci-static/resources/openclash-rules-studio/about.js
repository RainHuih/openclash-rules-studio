// Only https: links from backend payloads may become hrefs; anything
// else (javascript:, data:, http:, protocol-relative) is dropped.
export function safeHttpsUrl(value) {
  try {
    const url = new URL(String(value || ""));
    return url.protocol === "https:" ? url.href : null;
  } catch {
    return null;
  }
}

export function updateStatusText(result) {
  if (!result) return "";
  if (result.status === "update_available") {
    return `Update available: ${result.latest} (installed ${result.current})`;
  }
  if (result.status === "up_to_date") {
    return `Up to date (${result.current})`;
  }
  return result.message || "Update check unavailable";
}

// Auto-check once per session when About is first opened. A
// manual check (update already known) or an in-flight check
// suppresses it; failure is silent (see app.js runCheckUpdate).
export function shouldAutoCheckUpdate(about) {
  return !about.autoChecked && !about.checking && !about.update;
}

// Dot on the About tab while a newer release is waiting; cleared
// once the update has been installed (reload pending).
export function updateBadgeVisible(about) {
  return about.update?.status === "update_available" && !about.updateResult?.ok;
}

// Pure view-state for the one-click update controls, kept DOM-free
// so button visibility/labels are unit-testable.
export function selfUpdateView(about) {
  const available = about.update?.status === "update_available";
  const result = about.updateResult || null;
  return {
    showButton: available && !result,
    buttonDisabled: Boolean(about.updating || about.checking),
    buttonLabel: about.updating ? "Updating…" : "Update now",
    confirming: Boolean(about.confirmingUpdate) && available && !about.updating,
    latest: available ? about.update.latest : null,
    current: about.update?.current || null,
    resultText: !result
      ? (about.updating ? "Downloading and installing the update…" : "")
      : result.ok
        ? `Updated${result.to ? ` to ${result.to}` : ""}. Reload the page to use the new version.`
        : `Update failed: ${result.message || "unknown error"}`,
    showReload: Boolean(result?.ok)
  };
}

// renderAboutWorkspace builds a detached root; the caller appends
// it to the document afterwards. dialog.showModal() on a
// disconnected dialog throws InvalidStateError, which aborted the
// whole render after the tab bar (blank About page). Defer opening
// until the dialog is connected.
export function openDialogWhenConnected(dialog, focusTarget) {
  const open = () => {
    if (!dialog.isConnected || dialog.open) return false;
    if (typeof dialog.showModal === "function") {
      try {
        dialog.showModal();
      } catch {
        dialog.setAttribute("open", "");
      }
    } else {
      dialog.setAttribute("open", "");
    }
    focusTarget?.focus();
    return true;
  };
  if (open()) return;
  // Contract: the caller appends the rendered root synchronously
  // (app.js render() does), so the first microtask normally finds
  // the dialog connected. Retry briefly anyway: if a future
  // caller appends after an await/frame, a single microtask check
  // would silently never open the dialog. Bounded (~1s) so a
  // discarded render does not poll forever.
  let attempts = 0;
  const retry = () => {
    if (open() || dialog.open) return;
    attempts += 1;
    if (attempts < 100) setTimeout(retry, 10);
  };
  queueMicrotask(retry);
}

export function renderAboutWorkspace(about, handlers) {
  const root = document.createElement("section");
  root.className = "rs-workspace";
  const info = about.info;
  const rows = info ? [
    ["Version", info.version],
    ["Repository", info.repository],
    ["Ruby", info.ruby_version],
    ["Mihomo controller", info.controller_reachable ? "reachable" : "unreachable (config fallback)"],
    ["Policy groups", String(info.policy_groups)],
    ["OpenClash core", info.core_present ? "present" : "missing"],
    ["Rules file", info.paths.rules],
    ["Fake-IP filter file", info.paths.fake_ip_filters],
    ["Runtime config", info.paths.runtime_config],
    ["State directory", info.paths.state_dir],
    ["Backup directory", info.paths.backup_dir]
  ] : [];

  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>About</h3>
        <p class="rs-muted">OpenClash Rules Studio — manage OpenClash rules, providers, and Fake-IP exclusions safely.</p>
      </div>
      <button class="cbi-button cbi-button-apply" type="button" data-check-update>Check for updates</button>
    </div>
    <p class="rs-form-status" data-update-status role="status" aria-live="polite"></p>
    <p class="rs-form-status" data-self-update-status role="status" aria-live="polite"></p>
    <div class="rs-about-list"></div>
  `;

  const status = root.querySelector("[data-update-status]");
  status.textContent = about.checking
    ? "Checking GitHub for the latest release…"
    : updateStatusText(about.update);
  const releaseUrl = safeHttpsUrl(about.update?.release_url);
  if (releaseUrl && about.update.status === "update_available") {
    const link = document.createElement("a");
    link.href = releaseUrl;
    link.target = "_blank";
    link.rel = "noopener";
    link.textContent = " Open release page";
    status.appendChild(link);
  }

  const list = root.querySelector(".rs-about-list");
  if (!info) {
    const loading = document.createElement("p");
    loading.className = "rs-muted rs-about-loading";
    loading.textContent = "Loading version information…";
    list.appendChild(loading);
  }
  rows.forEach(([label, value]) => {
    const row = document.createElement("div");
    row.className = "rs-about-row";
    const name = document.createElement("span");
    name.className = "rs-about-label";
    name.textContent = label;
    const code = document.createElement("span");
    code.className = "rs-about-value";
    code.textContent = value;
    row.append(name, code);
    list.appendChild(row);
  });

  const button = root.querySelector("[data-check-update]");
  button.disabled = about.checking || about.updating;
  button.addEventListener("click", handlers.checkUpdate);

  const view = selfUpdateView(about);
  const selfStatus = root.querySelector("[data-self-update-status]");
  selfStatus.textContent = view.resultText;
  if (view.showButton) {
    const updateButton = document.createElement("button");
    updateButton.className = "cbi-button cbi-button-apply";
    updateButton.type = "button";
    updateButton.dataset.updateNow = "";
    updateButton.textContent = view.buttonLabel;
    updateButton.disabled = view.buttonDisabled;
    updateButton.addEventListener("click", handlers.requestUpdate);
    selfStatus.appendChild(document.createTextNode(" "));
    selfStatus.appendChild(updateButton);
  }
  if (view.showReload) {
    const reloadButton = document.createElement("button");
    reloadButton.className = "cbi-button cbi-button-apply";
    reloadButton.type = "button";
    reloadButton.dataset.reloadPage = "";
    reloadButton.textContent = "Reload page";
    reloadButton.addEventListener("click", handlers.reloadPage);
    selfStatus.appendChild(document.createTextNode(" "));
    selfStatus.appendChild(reloadButton);
  }
  if (view.confirming) {
    const dialog = document.createElement("dialog");
    dialog.className = "rs-dialog";
    dialog.setAttribute("aria-modal", "true");
    dialog.setAttribute("aria-labelledby", "rs-update-dialog-title");
    dialog.innerHTML = `
      <div class="rs-dialog-form">
        <header class="rs-dialog-header"><h3 id="rs-update-dialog-title">Update Rules Studio?</h3></header>
        <div class="rs-dialog-body">
          <p data-confirm-text></p>
        </div>
        <footer class="rs-dialog-actions">
          <button type="button" data-confirm-cancel class="cbi-button">Cancel</button>
          <button type="button" data-confirm-update class="cbi-button cbi-button-apply">Download and install</button>
        </footer>
      </div>
    `;
    dialog.querySelector("[data-confirm-text]").textContent =
      `Version ${view.latest} will be downloaded from GitHub, verified, ` +
      `and installed over ${view.current}. The page needs a reload afterwards.`;
    dialog.querySelector("[data-confirm-cancel]")
      .addEventListener("click", handlers.cancelUpdate);
    // Esc fires "cancel" and closes the dialog natively without
    // going through the Cancel button; sync confirmingUpdate or
    // the next render would resurrect the confirm dialog.
    dialog.addEventListener("cancel", handlers.cancelUpdate);
    dialog.querySelector("[data-confirm-update]")
      .addEventListener("click", handlers.confirmUpdate);
    root.appendChild(dialog);
    openDialogWhenConnected(
      dialog, dialog.querySelector("[data-confirm-cancel]"));
  }
  return root;
}
