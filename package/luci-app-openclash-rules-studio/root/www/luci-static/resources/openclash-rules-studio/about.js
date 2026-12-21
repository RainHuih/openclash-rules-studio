import { t } from "./i18n.js?v=0.1.1-r23.6";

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
    return t("about.updateAvailable", {
      latest: result.latest, current: result.current
    });
  }
  if (result.status === "up_to_date") {
    return t("about.upToDate", { current: result.current });
  }
  return result.message || t("about.updateCheckUnavailable");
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
    buttonLabel: about.updating ? t("about.updating") : t("about.updateNow"),
    confirming: Boolean(about.confirmingUpdate) && available && !about.updating,
    latest: available ? about.update.latest : null,
    current: about.update?.current || null,
    resultText: !result
      ? (about.updating ? t("about.downloading") : "")
      : result.ok
        ? (result.to
            ? t("about.updatedTo", { version: result.to })
            : t("about.updated"))
        : t("about.updateFailed", {
            message: result.message || t("about.unknownError")
          }),
    showReload: Boolean(result?.ok)
  };
}

// --- release notes (markdown-lite) ---
//
// Release notes come from the network, so they are treated as
// hostile markup: the whole text is HTML-escaped FIRST, and only
// then are a few markdown constructs turned into tags we generate
// ourselves. Raw HTML therefore stays visible as text, and links
// become hrefs only when safeHttpsUrl accepts them (https: only --
// javascript:, data:, http: and protocol-relative links render as
// plain text). Supported: headings, unordered/ordered lists,
// blockquotes, horizontal rules, **bold**, `code`, [text](url),
// <https://...> and bare https:// autolinks. Images render as
// their alt text only (no remote <img> loads). Display is capped
// at RELEASE_NOTES_MAX_LENGTH characters (options.maxLength
// overrides) with a truncation note.
export const RELEASE_NOTES_MAX_LENGTH = 8000;

function escapeHtmlText(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

// Inline markdown on already-escaped text. Code spans and links are
// stashed behind placeholders first so bold/autolink passes cannot
// rewrite inside them; placeholders use NUL bytes, which cannot
// appear in escaped release notes (stripped on entry).
function renderInlineMarkdown(escaped) {
  const stash = [];
  const keep = (html) => {
    stash.push(html);
    return `\u0000${stash.length - 1}\u0000`;
  };
  let text = escaped.replace(/`([^`\n]+)`/g, (_, code) =>
    keep(`<code>${code}</code>`));
  // Images: alt text only, never an <img>.
  text = text.replace(/!\[([^\]\n]*)\]\([^)\s]+(?:\s+&quot;[^&]*&quot;)?\)/g,
    (_, alt) => keep(alt));
  text = text.replace(
    /\[([^\]\n]+)\]\(([^)\s]+)(?:\s+&quot;[^&]*&quot;)?\)/g,
    (whole, label, rawUrl) => {
      // Undo escaping only to validate; the href is re-escaped.
      // Any quote/angle entity in the URL means it tried to break
      // out of the attribute -- reject it outright.
      if (/&(quot|lt|gt|#39);/.test(rawUrl)) return whole;
      const url = safeHttpsUrl(rawUrl.replaceAll("&amp;", "&"));
      if (!url) return whole;
      const labelHtml = label.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
      return keep(
        `<a href="${escapeHtmlText(url)}" target="_blank" rel="noopener">${labelHtml}</a>`);
    });
  text = text.replace(/&lt;(https:\/\/[^\s&]+(?:&amp;[^\s&]+)*)&gt;/g,
    (whole, rawUrl) => {
      const url = safeHttpsUrl(rawUrl.replaceAll("&amp;", "&"));
      if (!url) return whole;
      return keep(
        `<a href="${escapeHtmlText(url)}" target="_blank" rel="noopener">${escapeHtmlText(url)}</a>`);
    });
  // **bold** only: __ would mangle identifiers like __init__.
  text = text.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  text = text.replace(/https:\/\/[^\s]+/g, (match) => {
    // Trailing sentence punctuation is not part of the URL; a
    // closing paren only counts when the URL has no opening one.
    let trailing = match.match(/[.,;:!?]+$/)?.[0] || "";
    const withoutPunctuation = trailing
      ? match.slice(0, -trailing.length)
      : match;
    if (withoutPunctuation.endsWith(")") && !withoutPunctuation.includes("(")) {
      trailing = `)${trailing}`;
    }
    const rawUrl = trailing ? match.slice(0, -trailing.length) : match;
    if (/&(quot|lt|gt|#39);/.test(rawUrl)) return match;
    const url = safeHttpsUrl(rawUrl.replaceAll("&amp;", "&"));
    if (!url) return match;
    return keep(
      `<a href="${escapeHtmlText(url)}" target="_blank" rel="noopener">${escapeHtmlText(url)}</a>`) +
      trailing;
  });
  return text.replace(/\u0000(\d+)\u0000/g, (_, index) => stash[Number(index)] ?? "");
}

// Pure: markdown-lite string in, safe HTML string out ("" for empty
// input). The wrapper carries data-release-notes so callers/tests
// can find the section without depending on inner markup.
export function renderReleaseNotes(notes, options = {}) {
  options = options || {};
  const maxLength = Number.isFinite(options.maxLength) && options.maxLength > 0
    ? options.maxLength
    : RELEASE_NOTES_MAX_LENGTH;
  let source = String(notes ?? "").replaceAll("\u0000", "").replace(/\r\n?/g, "\n");
  if (!source.trim()) return "";
  // The backend caps notes at the same length and reports it via
  // notes_truncated; options.truncated carries that flag so the
  // truncation note still shows at exactly the cap.
  let truncated = Boolean(options.truncated);
  if (source.length > maxLength) {
    source = source.slice(0, maxLength);
    truncated = true;
  }

  const blocks = [];
  let paragraph = [];
  let list = null; // {tag: "ul"|"ol", items: []}
  const flushParagraph = () => {
    if (!paragraph.length) return;
    blocks.push(`<p>${paragraph.map(renderInlineMarkdown).join("<br>")}</p>`);
    paragraph = [];
  };
  const flushList = () => {
    if (!list) return;
    blocks.push(
      `<${list.tag}>${list.items.map((item) =>
        `<li>${renderInlineMarkdown(item)}</li>`).join("")}</${list.tag}>`);
    list = null;
  };
  const flushAll = () => { flushParagraph(); flushList(); };
  let fence = null; // escaped lines inside a ``` block, or null

  escapeHtmlText(source).split("\n").forEach((rawLine) => {
    const line = rawLine.trimEnd();
    const trimmed = line.trim();
    if (trimmed.startsWith("```")) {
      if (fence) {
        blocks.push(`<pre><code>${fence.join("\n")}</code></pre>`);
        fence = null;
      } else {
        flushAll();
        fence = [];
      }
      return;
    }
    if (fence) {
      fence.push(line);
      return;
    }
    if (!trimmed) {
      flushAll();
      return;
    }
    const heading = trimmed.match(/^(#{1,6})\s+(.+)$/);
    if (heading) {
      flushAll();
      // Page already has an h3; release headings start at h4.
      const level = Math.min(6, heading[1].length + 3);
      blocks.push(
        `<h${level}>${renderInlineMarkdown(heading[2].replace(/\s+#+$/, ""))}</h${level}>`);
      return;
    }
    if (/^(-{3,}|\*{3,}|_{3,})$/.test(trimmed)) {
      flushAll();
      blocks.push("<hr>");
      return;
    }
    const unordered = trimmed.match(/^[-*+]\s+(.+)$/);
    const ordered = trimmed.match(/^\d{1,9}[.)]\s+(.+)$/);
    if (unordered || ordered) {
      flushParagraph();
      const tag = unordered ? "ul" : "ol";
      if (!list || list.tag !== tag) {
        flushList();
        list = { tag, items: [] };
      }
      list.items.push((unordered || ordered)[1]);
      return;
    }
    const quote = trimmed.match(/^&gt;\s?(.*)$/);
    if (quote) {
      flushAll();
      blocks.push(
        `<blockquote><p>${renderInlineMarkdown(quote[1])}</p></blockquote>`);
      return;
    }
    flushList();
    paragraph.push(trimmed);
  });
  if (fence) {
    // Unterminated fence (or truncation cut it): still emit the
    // escaped block instead of dropping it.
    blocks.push(`<pre><code>${fence.join("\n")}</code></pre>`);
  }
  flushAll();
  if (truncated) {
    blocks.push(
      `<p class="rs-release-notes-truncated">${t("about.releaseNotesTruncated")}</p>`);
  }
  return `<div class="rs-release-notes" data-release-notes>${blocks.join("")}</div>`;
}

// Notes may arrive under any of these field names depending on the
// backend payload; only shown while an update is available.
export function releaseNotesText(about) {
  if (about?.update?.status !== "update_available") return "";
  const update = about.update;
  return String(
    update.release_notes ?? update.releaseNotes ?? update.notes ??
    update.body ?? about.release_notes ?? about.releaseNotes ?? "");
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
    [t("about.version"), info.version],
    [t("about.repository"), info.repository],
    [t("about.ruby"), info.ruby_version],
    [t("about.controller"), info.controller_reachable ? t("about.reachable") : t("about.unreachable")],
    [t("about.policyGroups"), String(info.policy_groups)],
    [t("about.core"), info.core_present ? t("about.present") : t("about.missing")],
    [t("about.rulesFile"), info.paths.rules],
    [t("about.fakeIpFile"), info.paths.fake_ip_filters],
    [t("about.runtimeConfig"), info.paths.runtime_config],
    [t("about.stateDir"), info.paths.state_dir],
    [t("about.backupDir"), info.paths.backup_dir]
  ] : [];

  root.innerHTML = `
    <div class="rs-toolbar">
      <div>
        <h3>${t("tabs.about")}</h3>
        <p class="rs-muted">${t("about.subtitle")}</p>
      </div>
      <button class="cbi-button cbi-button-apply" type="button" data-check-update>${t("about.checkForUpdates")}</button>
    </div>
    <p class="rs-form-status" data-update-status role="status" aria-live="polite"></p>
    <p class="rs-form-status" data-self-update-status role="status" aria-live="polite"></p>
    <div data-release-notes-section></div>
    <div class="rs-about-list"></div>
  `;

  const status = root.querySelector("[data-update-status]");
  status.textContent = about.checking
    ? t("about.checking")
    : updateStatusText(about.update);
  const releaseUrl = safeHttpsUrl(about.update?.release_url);
  if (releaseUrl && about.update.status === "update_available") {
    const link = document.createElement("a");
    link.href = releaseUrl;
    link.target = "_blank";
    link.rel = "noopener";
    link.textContent = t("about.openReleasePage");
    status.appendChild(link);
  }

  const list = root.querySelector(".rs-about-list");
  if (!info) {
    const loading = document.createElement("p");
    loading.className = "rs-muted rs-about-loading";
    loading.textContent = t("about.loadingInfo");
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

  // Release notes only while an update is waiting; the HTML comes
  // from renderReleaseNotes, which escapes before it formats.
  const notesHtml = renderReleaseNotes(releaseNotesText(about), {
    truncated: about.update?.notes_truncated
  });
  if (notesHtml) {
    const section = root.querySelector("[data-release-notes-section]");
    section.className = "rs-release-notes-section";
    const heading = document.createElement("h4");
    heading.className = "rs-release-notes-title";
    heading.textContent = about.update.latest
      ? t("about.whatsNewIn", { version: about.update.latest })
      : t("about.whatsNew");
    const body = document.createElement("div");
    body.innerHTML = notesHtml;
    section.append(heading, body);
  }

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
    reloadButton.textContent = t("about.reloadPage");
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
        <header class="rs-dialog-header"><h3 id="rs-update-dialog-title">${t("about.confirmTitle")}</h3></header>
        <div class="rs-dialog-body">
          <p data-confirm-text></p>
        </div>
        <footer class="rs-dialog-actions">
          <button type="button" data-confirm-cancel class="cbi-button">${t("common.cancel")}</button>
          <button type="button" data-confirm-update class="cbi-button cbi-button-apply">${t("about.downloadAndInstall")}</button>
        </footer>
      </div>
    `;
    dialog.querySelector("[data-confirm-text]").textContent =
      t("about.confirmText", { latest: view.latest, current: view.current });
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
