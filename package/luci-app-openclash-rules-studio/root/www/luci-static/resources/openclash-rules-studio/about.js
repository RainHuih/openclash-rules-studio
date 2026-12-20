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
    <p class="rs-form-status" data-update-status></p>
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
  button.disabled = about.checking;
  button.addEventListener("click", handlers.checkUpdate);
  return root;
}
