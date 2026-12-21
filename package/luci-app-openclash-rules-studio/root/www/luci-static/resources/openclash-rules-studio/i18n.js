// UI strings for OpenClash Rules Studio.
//
// Language resolution, highest priority first:
//   1. the user's manual override in localStorage (the header toggle)
//   2. <html lang> as set by LuCI
//   3. navigator.language
// Anything that is not Chinese falls back to English; every zh*
// variant maps to zh-cn because it is the only Chinese dictionary.
// Missing keys fall back to the English string, then to the key
// itself, so a half-translated dictionary degrades visibly instead
// of rendering blanks.
//
// Other modules (providers/tester/about) import { t } from here.
// Importers should use the same cache-busting version query as the
// rest of the frontend, but the current language lives in a
// globalThis registry so even a duplicate module instance (same
// file imported with a different query) shares one language.

export const SUPPORTED_LANGUAGES = Object.freeze(["en", "zh-cn"]);
export const LANGUAGE_STORAGE_KEY = "openclash-rules-studio:language";

export const MESSAGES = Object.freeze({
  en: Object.freeze({
    "tabs.rules": "Rules",
    "tabs.test": "Test",
    "tabs.providers": "Rule Lists",
    "tabs.library": "Library",
    "tabs.filters": "Fake-IP",
    "tabs.backups": "Backups",
    "tabs.about": "About",
    "tabs.updateAvailable": "{label}, update available",
    "header.stats": "{rules} Rules · {providers} Providers · {filters} Fake-IP",
    "header.loading": "Loading",
    "header.reloadNeeded": "Reload needed",
    "header.applying": "Applying…",
    "header.importing": "Importing…",
    "header.saving": "Saving…",
    "header.unsaved": "Unsaved changes",
    "header.draftSaved": "Draft saved",
    "header.liveConfig": "Live config",
    "header.applyChanges": "Apply changes",
    "header.discardDraft": "Discard draft",
    "header.languageToggle": "Switch language",
    "status.loadingWorkspace": "Loading rule workspace…",
    "common.cancel": "Cancel",
    "common.save": "Save",
    "common.done": "Done",
    "common.select": "Select",
    "common.delete": "Delete",
    "common.enable": "Enable",
    "common.disable": "Disable",
    "rules.title": "Rules",
    "rules.managedCount.one": "{count} managed rule",
    "rules.managedCount.other": "{count} managed rules",
    "rules.search": "Search rules",
    "rules.draft": "Draft",
    "rules.draftActions": "Draft actions",
    "rules.exportDraft": "Export draft",
    "rules.importDraft": "Import draft",
    "rules.exportTitle":
      "Provider URL credentials and secret fields are redacted; " +
      "ordinary fields are exported as typed",
    "rules.addRule": "Add rule",
    "rules.columnOn": "On",
    "rules.columnType": "Type",
    "rules.columnMatch": "Match",
    "rules.columnTarget": "Target",
    "rules.columnActions": "Actions",
    "rules.empty": "No rules yet. Add your first rule to get started.",
    "rules.noMatch": "No rules match your search.",
    "rules.noTarget": "No target",
    "rules.dragHandleTitle":
      "Drag to reorder — rule order matters; the arrow buttons also work",
    "rules.moveUp": "Move rule up",
    "rules.moveDown": "Move rule down",
    "rules.editRule": "Edit {rule}",
    "rules.selectRule": "Select {rule}",
    "rules.deselectRule": "Deselect {rule}",
    "rules.enableRule": "Enable {rule}",
    "rules.deleteRule": "Delete {rule}",
    "rules.ruleAria": "{type} {payload} to {target}",
    "rules.ruleTypeFallback": "Rule",
    "rules.rulePayloadEmpty": "(empty)",
    "rules.ruleTargetEmpty": "(no target)",
    "rules.chooseType": "Choose a rule type…",
    "rules.unsupportedType": "{type} (unsupported)",
    "rules.chooseTarget": "Choose a target…",
    "rules.currentTarget": "{target} (current)",
    "bulk.selectedCount.one": "{count} selected",
    "bulk.selectedCount.other": "{count} selected",
    "bulk.hiddenBySearch": "({count} hidden by search)",
    "bulk.targetAria": "Bulk target policy group",
    "bulk.chooseTarget": "Choose target…",
    "bulk.setTarget": "Set target",
    "badge.currentConnections.one": "{count} current connection",
    "badge.currentConnections.other": "{count} current connections",
    "badge.currentConnectionsTitle": "Current connections matching this rule",
    "badge.shadowedBy": "⚠ Shadowed by #{index} — never matches",
    "badge.shadowedByAria": "Shadowed by rule #{index} — never matches",
    "badge.shadowedByTitle": "This rule can never match",
    "badge.shadowedByUnmanaged": "⚠ Shadowed by unmanaged rule — never matches",
    "badge.shadowedByUnmanagedAria": "Shadowed by unmanaged rule — never matches",
    "badge.shadowedByUnmanagedTitle":
      "An unmanaged rule ahead of this one already matches, " +
      "so this rule can never match",
    "export.redactionNote":
      "Provider URL credentials and secret fields are redacted, " +
      "but ordinary fields (rule payloads, targets and notes, provider " +
      "names and paths, filter values) are exported exactly as typed. " +
      "Check the file before sharing it.",
    "export.confirm": "Export the draft ({sizeKb} KB)?",
    "export.oversizeWarning":
      "\n\nWarning: this export is {sizeKb} KB, over the " +
      "{limitKb} KB import limit, so it cannot be re-imported until it is trimmed.",
    "export.noticeOversize":
      "Draft exported ({sizeKb} KB), but it exceeds the {limitKb} KB " +
      "import limit and cannot be re-imported until trimmed. {note}",
    "export.noticeOk": "Draft exported. {note}",
    "batch.deleteConfirm.one": "Delete {count} selected rule?",
    "batch.deleteConfirm.other": "Delete {count} selected rules?",
    "batch.deleteHidden.one":
      " {count} of them is hidden by the current search filter and will be deleted too.",
    "batch.deleteHidden.other":
      " {count} of them are hidden by the current search filter and will be deleted too.",
    "batch.noChangesTarget.one":
      "No changes: the {count} selected rule already uses target {target}.",
    "batch.noChangesTarget.other":
      "No changes: the {count} selected rules already use target {target}.",
    "batch.noChangesEnable.one":
      "No changes: the {count} selected rule is already enabled.",
    "batch.noChangesEnable.other":
      "No changes: the {count} selected rules already are enabled.",
    "batch.noChangesDisable.one":
      "No changes: the {count} selected rule is already disabled.",
    "batch.noChangesDisable.other":
      "No changes: the {count} selected rules already are disabled.",
    "batch.setTargetDone.one":
      "Target set to {target} for {count} selected rule.",
    "batch.setTargetDone.other":
      "Target set to {target} for {count} selected rules.",
    "batch.enabledDone.one": "Enabled {count} selected rule.",
    "batch.enabledDone.other": "Enabled {count} selected rules.",
    "batch.disabledDone.one": "Disabled {count} selected rule.",
    "batch.disabledDone.other": "Disabled {count} selected rules.",
    "batch.deletedDone.one": "Deleted {count} selected rule.",
    "batch.deletedDone.other": "Deleted {count} selected rules.",
    "batch.updatedDone.one": "Updated {count} selected rule.",
    "batch.updatedDone.other": "Updated {count} selected rules.",
    "dialog.rule.add": "Add rule",
    "dialog.rule.edit": "Edit rule",
    "dialog.rule.evaluated": "Rules are evaluated from top to bottom.",
    "dialog.rule.type": "Type",
    "dialog.rule.payload": "Payload",
    "dialog.rule.target": "Target",
    "notice.editLockedLoad":
      "Editing is locked because the workspace failed to load " +
      "and may not match the live configuration. Reload the page.",
    "notice.editLockedBusy":
      "Editing is locked while the current operation finishes; " +
      "that change was not applied.",
    "notice.autosaveFailed":
      "Autosave failed: {message} Your edits are still unsaved; " +
      "autosave retries on the next edit, and Apply saves first.",
    "notice.chooseBulkTarget": "Choose a target policy group first.",
    "notice.discardConfirm":
      "Discard the saved draft and reload the live configuration?",
    "notice.discardLocked":
      "Discarding is locked while the current operation finishes",
    "notice.duplicateProvider":
      "A provider named \"{name}\" already exists; " +
      "provider names must be unique",
    "notice.duplicateProviderSave":
      "A provider named \"{name}\" already exists; " +
      "provider names must be unique. Rename or delete one before saving.",
    "notice.positionFallbackList":
      "The selected rule no longer exists; the list rule was inserted at the top",
    "notice.positionFallbackLibrary":
      "The selected rule no longer exists; library rules were inserted at the top",
    "notice.providerValid": "Provider source valid ({count} rules)",
    "notice.duplicateFilters.one": "{count} duplicate filter ignored",
    "notice.duplicateFilters.other": "{count} duplicate filters ignored",
    "notice.unknownWorkspace": "Unknown workspace.",
    "provider.refreshSuccess": "Refreshed provider \"{name}\".",
    "provider.refreshError": "Failed to refresh provider \"{name}\": {message}",
    "provider.refreshMissingName": "Cannot refresh: provider name is missing.",
    "common.edit": "Edit",
    "provider.refresh": "Refresh",
    "provider.refreshing": "Refreshing…",
    "provider.refreshAria": "Refresh {name}",
    "provider.refreshProviderAria": "Refresh provider",
    "provider.summary.one":
      "{count} provider · Adding a URL also creates a RULE-SET rule.",
    "provider.summary.other":
      "{count} providers · Adding a URL also creates a RULE-SET rule.",
    "provider.addProviderOnly": "Add provider only",
    "provider.addRuleListUrl": "Add rule list (URL)",
    "provider.empty": "No rule lists yet. Add one from a URL or the Library.",
    "provider.columnName": "Name",
    "provider.columnType": "Type",
    "provider.columnSource": "Source",
    "provider.columnBehavior": "Behavior",
    "provider.columnInterval": "Interval",
    "provider.columnActions": "Actions",
    "provider.test": "Test",
    "provider.testing": "Testing…",
    "provider.testAria": "Test provider source",
    "provider.editAria": "Edit {name}",
    "provider.deleteAria": "Delete {name}",
    "provider.localInline": "Local / inline",
    "provider.noAutoUpdate": "No auto update",
    "provider.unnamed": "(unnamed)",
    "provider.currentOption": "{value} (current)",
    "provider.invalidUrl": "[invalid URL]",
    "provider.urlInvalid": "Enter a valid HTTP or HTTPS URL",
    "provider.urlProtocol": "Only HTTP and HTTPS list URLs are supported",
    "provider.urlFilename": "The URL contains an invalid encoded filename",
    "provider.duplicateName": "A list named “{name}” already exists",
    "provider.duplicatePath": "Another list already uses this Provider path",
    "provider.duplicateUrl": "This list URL has already been added",
    "provider.justNow": "just now",
    "provider.minutesAgo": "{count}m ago",
    "provider.hoursAgo": "{count}h ago",
    "provider.daysAgo": "{count}d ago",
    "provider.updatedAgo": "Updated {time}",
    "provider.notDownloaded": "Not downloaded yet",
    "provider.entriesCount.one": "{count} entry",
    "provider.entriesCount.other": "{count}{suffix} entries",
    "provider.entryCountUnavailable": "Entry count unavailable (scan limit)",
    "provider.stale": "Stale",
    "tester.title": "Rule Test",
    "tester.subtitle":
      "Search rules by partial text, or enter a full domain/IP " +
      "(optionally :port) for an exact hit test.",
    "tester.test": "Test",
    "tester.testing": "Testing…",
    "tester.matchingRules": "Matching rules ({count})",
    "tester.noMatchingRules": "No matching rules",
    "tester.noMatchingRulesOrEntries":
      "No matching rules or provider entries",
    "tester.providerEntries": "Provider entries ({count})",
    "tester.providerEntry": "Provider entry",
    "tester.providerFallback": "(provider)",
    "tester.disabled": "disabled",
    "tester.liveRules": "live rules",
    "tester.savedDraft": "saved draft",
    "tester.noTarget": "(no target)",
    "tester.summaryNoMatch":
      "No definite match in {where} ({count} rules evaluated).",
    "tester.summaryMatch":
      "Rule #{index} matches first in {where} → {target}",
    "tester.providerDetail": "Provider: {provider}",
    "tester.matchedEntrySuffix": " · matched entry: {entry}",
    "tester.unknownWarning":
      "{count} earlier rule(s) could not be evaluated locally " +
      "and might match first in the core:",
    "tester.meta":
      "{host} ({kind}) · {evaluated}/{total} rules evaluated",
    "tester.disabledSkippedSuffix": " · {count} disabled skipped",
    "tester.notEvaluated": "not evaluated locally",
    "tester.providerSearchFailed": "Provider entry search failed: {message}",
    "about.subtitle":
      "OpenClash Rules Studio — manage OpenClash rules, providers, " +
      "and Fake-IP exclusions safely.",
    "about.checkForUpdates": "Check for updates",
    "about.checking": "Checking GitHub for the latest release…",
    "about.updateAvailable":
      "Update available: {latest} (installed {current})",
    "about.upToDate": "Up to date ({current})",
    "about.updateCheckUnavailable": "Update check unavailable",
    "about.openReleasePage": " Open release page",
    "about.loadingInfo": "Loading version information…",
    "about.whatsNew": "What's new",
    "about.whatsNewIn": "What's new in {version}",
    "about.releaseNotesTruncated": "Release notes truncated.",
    "about.updateNow": "Update now",
    "about.updating": "Updating…",
    "about.downloading": "Downloading and installing the update…",
    "about.updated": "Updated. Reload the page to use the new version.",
    "about.updatedTo":
      "Updated to {version}. Reload the page to use the new version.",
    "about.updateFailed": "Update failed: {message}",
    "about.unknownError": "unknown error",
    "about.reloadPage": "Reload page",
    "about.confirmTitle": "Update Rules Studio?",
    "about.confirmText":
      "Version {latest} will be downloaded from GitHub, verified, " +
      "and installed over {current}. The page needs a reload afterwards.",
    "about.downloadAndInstall": "Download and install",
    "about.version": "Version",
    "about.repository": "Repository",
    "about.ruby": "Ruby",
    "about.controller": "Mihomo controller",
    "about.policyGroups": "Policy groups",
    "about.core": "OpenClash core",
    "about.rulesFile": "Rules file",
    "about.fakeIpFile": "Fake-IP filter file",
    "about.runtimeConfig": "Runtime config",
    "about.stateDir": "State directory",
    "about.backupDir": "Backup directory",
    "about.reachable": "reachable",
    "about.unreachable": "unreachable (config fallback)",
    "about.present": "present",
    "about.missing": "missing"
  }),
  "zh-cn": Object.freeze({
    "tabs.rules": "规则",
    "tabs.test": "测试",
    "tabs.providers": "规则集",
    "tabs.library": "规则库",
    "tabs.filters": "Fake-IP",
    "tabs.backups": "备份",
    "tabs.about": "关于",
    "tabs.updateAvailable": "{label}，有可用更新",
    "header.stats": "{rules} 条规则 · {providers} 个规则集 · {filters} 条 Fake-IP",
    "header.loading": "加载中",
    "header.reloadNeeded": "需要重新加载",
    "header.applying": "应用中…",
    "header.importing": "导入中…",
    "header.saving": "保存中…",
    "header.unsaved": "有未保存的修改",
    "header.draftSaved": "草稿已保存",
    "header.liveConfig": "当前配置",
    "header.applyChanges": "应用修改",
    "header.discardDraft": "放弃草稿",
    "header.languageToggle": "切换语言",
    "status.loadingWorkspace": "正在加载规则工作区…",
    "common.cancel": "取消",
    "common.save": "保存",
    "common.done": "完成",
    "common.select": "选择",
    "common.delete": "删除",
    "common.enable": "启用",
    "common.disable": "禁用",
    "rules.title": "规则",
    "rules.managedCount.one": "{count} 条托管规则",
    "rules.managedCount.other": "{count} 条托管规则",
    "rules.search": "搜索规则",
    "rules.draft": "草稿",
    "rules.draftActions": "草稿操作",
    "rules.exportDraft": "导出草稿",
    "rules.importDraft": "导入草稿",
    "rules.exportTitle":
      "规则集 URL 中的凭据和密钥字段会被脱敏；普通字段按原样导出",
    "rules.addRule": "添加规则",
    "rules.columnOn": "启用",
    "rules.columnType": "类型",
    "rules.columnMatch": "匹配",
    "rules.columnTarget": "目标",
    "rules.columnActions": "操作",
    "rules.empty": "还没有规则。添加第一条规则开始使用。",
    "rules.noMatch": "没有规则匹配当前搜索。",
    "rules.noTarget": "无目标",
    "rules.dragHandleTitle": "拖动排序——规则顺序很重要；也可以用箭头按钮移动",
    "rules.moveUp": "上移规则",
    "rules.moveDown": "下移规则",
    "rules.editRule": "编辑 {rule}",
    "rules.selectRule": "选择 {rule}",
    "rules.deselectRule": "取消选择 {rule}",
    "rules.enableRule": "启用 {rule}",
    "rules.deleteRule": "删除 {rule}",
    "rules.ruleAria": "{type} {payload} → {target}",
    "rules.ruleTypeFallback": "规则",
    "rules.rulePayloadEmpty": "（空）",
    "rules.ruleTargetEmpty": "（无目标）",
    "rules.chooseType": "选择规则类型…",
    "rules.unsupportedType": "{type}（不支持）",
    "rules.chooseTarget": "选择目标…",
    "rules.currentTarget": "{target}（当前）",
    "bulk.selectedCount.one": "已选 {count} 条",
    "bulk.selectedCount.other": "已选 {count} 条",
    "bulk.hiddenBySearch": "（{count} 条被搜索隐藏）",
    "bulk.targetAria": "批量目标策略组",
    "bulk.chooseTarget": "选择目标…",
    "bulk.setTarget": "设置目标",
    "badge.currentConnections.one": "{count} 个当前连接",
    "badge.currentConnections.other": "{count} 个当前连接",
    "badge.currentConnectionsTitle": "当前匹配此规则的连接",
    "badge.shadowedBy": "⚠ 被 #{index} 遮蔽——永远不会匹配",
    "badge.shadowedByAria": "被第 {index} 条规则遮蔽——永远不会匹配",
    "badge.shadowedByTitle": "此规则永远不会匹配",
    "badge.shadowedByUnmanaged": "⚠ 被未托管规则遮蔽——永远不会匹配",
    "badge.shadowedByUnmanagedAria": "被未托管规则遮蔽——永远不会匹配",
    "badge.shadowedByUnmanagedTitle":
      "此规则之前有一条未托管规则已匹配，因此它永远不会匹配",
    "export.redactionNote":
      "规则集 URL 中的凭据和密钥字段会被脱敏，但普通字段（规则匹配内容、" +
      "目标和备注、规则集名称和路径、过滤值）会按原样导出。分享前请检查文件。",
    "export.confirm": "导出草稿（{sizeKb} KB）？",
    "export.oversizeWarning":
      "\n\n警告：此导出为 {sizeKb} KB，超过 {limitKb} KB 的导入上限，" +
      "在精简之前无法重新导入。",
    "export.noticeOversize":
      "草稿已导出（{sizeKb} KB），但超过 {limitKb} KB 的导入上限，" +
      "在精简之前无法重新导入。{note}",
    "export.noticeOk": "草稿已导出。{note}",
    "batch.deleteConfirm.one": "删除已选的 {count} 条规则？",
    "batch.deleteConfirm.other": "删除已选的 {count} 条规则？",
    "batch.deleteHidden.one":
      " 其中 {count} 条被当前搜索过滤隐藏，也会被删除。",
    "batch.deleteHidden.other":
      " 其中 {count} 条被当前搜索过滤隐藏，也会被删除。",
    "batch.noChangesTarget.one":
      "无变化：已选的 {count} 条规则已经使用目标 {target}。",
    "batch.noChangesTarget.other":
      "无变化：已选的 {count} 条规则已经使用目标 {target}。",
    "batch.noChangesEnable.one": "无变化：已选的 {count} 条规则已经启用。",
    "batch.noChangesEnable.other": "无变化：已选的 {count} 条规则已经启用。",
    "batch.noChangesDisable.one": "无变化：已选的 {count} 条规则已经禁用。",
    "batch.noChangesDisable.other": "无变化：已选的 {count} 条规则已经禁用。",
    "batch.setTargetDone.one": "已为已选的 {count} 条规则设置目标 {target}。",
    "batch.setTargetDone.other": "已为已选的 {count} 条规则设置目标 {target}。",
    "batch.enabledDone.one": "已启用已选的 {count} 条规则。",
    "batch.enabledDone.other": "已启用已选的 {count} 条规则。",
    "batch.disabledDone.one": "已禁用已选的 {count} 条规则。",
    "batch.disabledDone.other": "已禁用已选的 {count} 条规则。",
    "batch.deletedDone.one": "已删除已选的 {count} 条规则。",
    "batch.deletedDone.other": "已删除已选的 {count} 条规则。",
    "batch.updatedDone.one": "已更新已选的 {count} 条规则。",
    "batch.updatedDone.other": "已更新已选的 {count} 条规则。",
    "dialog.rule.add": "添加规则",
    "dialog.rule.edit": "编辑规则",
    "dialog.rule.evaluated": "规则按从上到下的顺序匹配。",
    "dialog.rule.type": "类型",
    "dialog.rule.payload": "匹配内容",
    "dialog.rule.target": "目标",
    "notice.editLockedLoad":
      "工作区加载失败，显示内容可能与当前配置不一致，编辑已锁定。请重新加载页面。",
    "notice.editLockedBusy": "当前操作完成前编辑已锁定；该修改未生效。",
    "notice.autosaveFailed":
      "自动保存失败：{message} 修改仍未保存；下次编辑时会重试自动保存，" +
      "应用前也会先保存。",
    "notice.chooseBulkTarget": "请先选择目标策略组。",
    "notice.discardConfirm": "放弃已保存的草稿并重新加载当前配置？",
    "notice.discardLocked": "当前操作完成前不能放弃草稿",
    "notice.duplicateProvider": "名为“{name}”的规则集已存在；规则集名称必须唯一",
    "notice.duplicateProviderSave":
      "名为“{name}”的规则集已存在；规则集名称必须唯一。保存前请改名或删除其中一个。",
    "notice.positionFallbackList": "所选规则已不存在；规则集规则已插入到顶部",
    "notice.positionFallbackLibrary": "所选规则已不存在；规则库规则已插入到顶部",
    "notice.providerValid": "规则集来源有效（{count} 条规则）",
    "notice.duplicateFilters.one": "已忽略 {count} 条重复过滤",
    "notice.duplicateFilters.other": "已忽略 {count} 条重复过滤",
    "notice.unknownWorkspace": "未知工作区。",
    "provider.refreshSuccess": "已刷新规则集“{name}”。",
    "provider.refreshError": "刷新规则集“{name}”失败：{message}",
    "provider.refreshMissingName": "无法刷新：缺少规则集名称。",
    "common.edit": "编辑",
    "provider.refresh": "刷新",
    "provider.refreshing": "刷新中…",
    "provider.refreshAria": "刷新 {name}",
    "provider.refreshProviderAria": "刷新规则集",
    "provider.summary.one": "{count} 个规则集 · 添加 URL 时会同时创建一条 RULE-SET 规则。",
    "provider.summary.other": "{count} 个规则集 · 添加 URL 时会同时创建一条 RULE-SET 规则。",
    "provider.addProviderOnly": "仅添加规则集",
    "provider.addRuleListUrl": "添加规则集（URL）",
    "provider.empty": "还没有规则集。从 URL 或规则库添加一个。",
    "provider.columnName": "名称",
    "provider.columnType": "类型",
    "provider.columnSource": "来源",
    "provider.columnBehavior": "行为",
    "provider.columnInterval": "间隔",
    "provider.columnActions": "操作",
    "provider.test": "测试",
    "provider.testing": "测试中…",
    "provider.testAria": "测试规则集来源",
    "provider.editAria": "编辑 {name}",
    "provider.deleteAria": "删除 {name}",
    "provider.localInline": "本地 / 内嵌",
    "provider.noAutoUpdate": "不自动更新",
    "provider.unnamed": "（未命名）",
    "provider.currentOption": "{value}（当前）",
    "provider.invalidUrl": "[无效 URL]",
    "provider.urlInvalid": "请输入有效的 HTTP 或 HTTPS URL",
    "provider.urlProtocol": "仅支持 HTTP 和 HTTPS 规则集 URL",
    "provider.urlFilename": "URL 中包含无效的编码文件名",
    "provider.duplicateName": "名为“{name}”的规则集已存在",
    "provider.duplicatePath": "另一个规则集已使用此规则集路径",
    "provider.duplicateUrl": "此规则集 URL 已添加",
    "provider.justNow": "刚刚",
    "provider.minutesAgo": "{count} 分钟前",
    "provider.hoursAgo": "{count} 小时前",
    "provider.daysAgo": "{count} 天前",
    "provider.updatedAgo": "更新于 {time}",
    "provider.notDownloaded": "尚未下载",
    "provider.entriesCount.one": "{count} 条",
    "provider.entriesCount.other": "{count}{suffix} 条",
    "provider.entryCountUnavailable": "条目数不可用（扫描上限）",
    "provider.stale": "已过期",
    "tester.title": "规则测试",
    "tester.subtitle": "按部分文本搜索规则，或输入完整域名/IP（可带 :端口）做精确命中测试。",
    "tester.test": "测试",
    "tester.testing": "测试中…",
    "tester.matchingRules": "匹配的规则（{count}）",
    "tester.noMatchingRules": "没有匹配的规则",
    "tester.noMatchingRulesOrEntries": "没有匹配的规则或规则集条目",
    "tester.providerEntries": "规则集条目（{count}）",
    "tester.providerEntry": "规则集条目",
    "tester.providerFallback": "（规则集）",
    "tester.disabled": "已禁用",
    "tester.liveRules": "当前规则",
    "tester.savedDraft": "已保存的草稿",
    "tester.noTarget": "（无目标）",
    "tester.summaryNoMatch": "在{where}中没有确定匹配（已评估 {count} 条规则）。",
    "tester.summaryMatch": "规则 #{index} 在{where}中最先匹配 → {target}",
    "tester.providerDetail": "规则集：{provider}",
    "tester.matchedEntrySuffix": " · 匹配条目：{entry}",
    "tester.unknownWarning": "{count} 条靠前的规则无法在本地评估，在内核中可能最先匹配：",
    "tester.meta": "{host}（{kind}）· 已评估 {evaluated}/{total} 条规则",
    "tester.disabledSkippedSuffix": " · 跳过 {count} 条已禁用",
    "tester.notEvaluated": "未在本地评估",
    "tester.providerSearchFailed": "规则集条目搜索失败：{message}",
    "about.subtitle": "OpenClash Rules Studio —— 安全地管理 OpenClash 规则、规则集和 Fake-IP 排除项。",
    "about.checkForUpdates": "检查更新",
    "about.checking": "正在向 GitHub 检查最新版本…",
    "about.updateAvailable": "有可用更新：{latest}（已安装 {current}）",
    "about.upToDate": "已是最新版本（{current}）",
    "about.updateCheckUnavailable": "无法检查更新",
    "about.openReleasePage": " 打开发布页",
    "about.loadingInfo": "正在加载版本信息…",
    "about.whatsNew": "更新内容",
    "about.whatsNewIn": "{version} 更新内容",
    "about.releaseNotesTruncated": "发布说明已截断。",
    "about.updateNow": "立即更新",
    "about.updating": "更新中…",
    "about.downloading": "正在下载并安装更新…",
    "about.updated": "已更新。重新加载页面以使用新版本。",
    "about.updatedTo": "已更新到 {version}。重新加载页面以使用新版本。",
    "about.updateFailed": "更新失败：{message}",
    "about.unknownError": "未知错误",
    "about.reloadPage": "重新加载页面",
    "about.confirmTitle": "更新 Rules Studio？",
    "about.confirmText": "将从 GitHub 下载 {latest} 版，校验后覆盖安装 {current} 版。之后需要重新加载页面。",
    "about.downloadAndInstall": "下载并安装",
    "about.version": "版本",
    "about.repository": "仓库",
    "about.ruby": "Ruby",
    "about.controller": "Mihomo 控制器",
    "about.policyGroups": "策略组",
    "about.core": "OpenClash 内核",
    "about.rulesFile": "规则文件",
    "about.fakeIpFile": "Fake-IP 过滤文件",
    "about.runtimeConfig": "运行时配置",
    "about.stateDir": "状态目录",
    "about.backupDir": "备份目录",
    "about.reachable": "可达",
    "about.unreachable": "不可达（使用配置回退）",
    "about.present": "存在",
    "about.missing": "缺失"
  })
});

// "zh", "zh-CN", "zh_TW", "zh-Hans-CN" all map to zh-cn (the only
// Chinese dictionary); "en*" maps to en; anything else is unknown.
export function normalizeLanguage(value) {
  const tag = String(value || "").trim().toLowerCase().replace(/_/g, "-");
  if (tag === "zh" || tag.startsWith("zh-")) return "zh-cn";
  if (tag === "en" || tag.startsWith("en-")) return "en";
  return null;
}

function browserStorage() {
  // Guard on window: touching localStorage outside a browser (node
  // tests) warns or throws, and some browsers throw on access when
  // storage is blocked.
  if (typeof window === "undefined") return null;
  try {
    return window.localStorage || null;
  } catch {
    return null;
  }
}

// Pure detection with injectable sources for tests. `stored` is the
// raw localStorage override (or a storage-like {getItem}); the
// remaining fields mirror document.documentElement.lang and
// navigator.language. Defaults read the live browser environment.
export function detectLanguage(sources = {}) {
  let stored = sources.stored;
  if (stored === undefined) {
    const storage = sources.storage || browserStorage();
    try {
      stored = storage?.getItem(LANGUAGE_STORAGE_KEY);
    } catch {
      stored = null;
    }
  }
  const fromStorage = normalizeLanguage(stored);
  if (fromStorage) return fromStorage;

  const documentLang = sources.documentLang ??
    (typeof document !== "undefined"
      ? document.documentElement?.lang
      : null);
  const fromDocument = normalizeLanguage(documentLang);
  if (fromDocument) return fromDocument;

  const navigatorLanguage = sources.navigatorLanguage ??
    (typeof navigator !== "undefined" ? navigator.language : null);
  return normalizeLanguage(navigatorLanguage) || "en";
}

const sharedState = (() => {
  const key = Symbol.for("openclash-rules-studio.i18n");
  if (!globalThis[key]) globalThis[key] = { language: null };
  return globalThis[key];
})();

export function getLanguage() {
  if (!sharedState.language) sharedState.language = detectLanguage();
  return sharedState.language;
}

// Set (and by default persist) the manual override. Returns the
// normalized language, or null when the value is unsupported and
// nothing changed. Persistence failures (blocked storage) still
// switch the language for this session.
export function setLanguage(language, options = {}) {
  const normalized = normalizeLanguage(language);
  if (!normalized) return null;
  sharedState.language = normalized;
  if (options.persist !== false) {
    const storage = options.storage || browserStorage();
    try {
      storage?.setItem(LANGUAGE_STORAGE_KEY, normalized);
    } catch {
      // Session-only switch; the toggle still works.
    }
  }
  return normalized;
}

function interpolate(template, params) {
  if (!params) return template;
  return template.replace(/\{(\w+)\}/g, (match, name) =>
    params[name] === undefined || params[name] === null
      ? match
      : String(params[name]));
}

// Translate `key` in `language` (default: current). Falls back to
// English, then to the key itself.
export function translate(key, params = null, language = null) {
  const lang = normalizeLanguage(language) || getLanguage();
  const template = MESSAGES[lang]?.[key] ?? MESSAGES.en[key] ?? key;
  return interpolate(template, params);
}

export function t(key, params = null) {
  return translate(key, params);
}

// Count-aware variant: looks up `${key}.one` for count === 1 and
// `${key}.other` otherwise, with {count} available for interpolation.
export function tn(key, count, params = null) {
  const suffix = count === 1 ? "one" : "other";
  return translate(`${key}.${suffix}`, { ...params, count });
}
