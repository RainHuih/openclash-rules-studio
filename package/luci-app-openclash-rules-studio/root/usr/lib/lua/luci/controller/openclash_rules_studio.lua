module("luci.controller.openclash_rules_studio", package.seeall)

local dispatcher = require "luci.dispatcher"
local http = require "luci.http"
local json = require "luci.jsonc"
local nixio = require "nixio"
local sys = require "luci.sys"
local util = require "luci.util"

local CORE = "/usr/libexec/openclash-rules-studio/core.rb"
local MAX_REQUEST_BYTES = 1048576
local STATE_DIR = "/etc/openclash/rules-studio"
local APPLY_STATUS = STATE_DIR .. "/apply-status.json"

function index()
	if not nixio.fs.access("/etc/config/openclash") then
		return
	end

	local page = entry(
		{"admin", "services", "openclash", "rules-studio"},
		template("openclash_rules_studio/main"),
		_("Rules Studio"),
		70
	)
	page.dependent = true
	page.acl_depends = {"luci-app-openclash"}

	entry({"admin", "services", "openclash", "rules-studio", "api", "state"}, call("action_state")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "library"}, call("action_library")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "about"}, call("action_about")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "check-update"}, post("action_check_update")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "self-update"}, post("action_self_update")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "apply-status"}, call("action_apply_status")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "save-draft"}, post("action_save_draft")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "discard-draft"}, post("action_discard_draft")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "validate"}, post("action_validate")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "preview"}, post("action_preview")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "test-provider"}, post("action_test_provider")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "test-rule"}, post("action_test_rule")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "apply"}, post("action_apply")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "rule-stats"}, call("action_rule_stats")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "provider-health"}, call("action_provider_health")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "provider-refresh"}, post("action_provider_refresh")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "provider-search"}, post("action_provider_search")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "backups"}, call("action_backups")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "backup-diff"}, call("action_backup_diff")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "backup-restore"}, post("action_backup_restore")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "draft-export"}, call("action_draft_export")).leaf = true
	entry({"admin", "services", "openclash", "rules-studio", "api", "draft-import"}, post("action_draft_import")).leaf = true
end

local function json_error(status, code, message)
	http.status(status)
	http.prepare_content("application/json")
	http.write_json({
		ok = false,
		error = {code = code, message = message}
	})
end

local function require_xhr()
	local requested_with = nil
	if http.getheader then
		requested_with = http.getheader("X-Requested-With")
	end
	requested_with = requested_with or http.getenv("HTTP_X_REQUESTED_WITH")
	local csrf_token = http.formvalue("token")
	-- Verify against the session authtoken when available: a fake
	-- non-empty token in a cross-site <img> URL must not pass the
	-- guard (apply-status watchdog has side effects).
	local ok_disp, disp = pcall(require, "luci.dispatcher")
	local authtoken = ok_disp and disp.context and disp.context.authtoken
	local token_ok
	if authtoken and authtoken ~= "" then
		token_ok = csrf_token == authtoken
	else
		token_ok = csrf_token ~= nil and csrf_token ~= ""
	end
	if requested_with ~= "XMLHttpRequest" and not token_ok then
		json_error(403, "request_guard_required", "an XHR header or CSRF token is required")
		return false
	end
	return true
end

local function read_json_body()
	if not require_xhr() then
		return nil
	end

	local content_length = tonumber(http.getenv("CONTENT_LENGTH") or "0") or 0
	if content_length > MAX_REQUEST_BYTES then
		json_error(413, "request_too_large", "request body exceeds 1 MiB")
		return nil
	end

	local body = http.content()
	if body and #body > MAX_REQUEST_BYTES then
		json_error(413, "request_too_large", "request body exceeds 1 MiB")
		return nil
	end
	if not body or body == "" then
		return "{}"
	end

	local parsed, error_message = json.parse(body)
	if not parsed then
		json_error(400, "invalid_json", error_message or "request body is invalid JSON")
		return nil
	end
	-- Return the raw body, not the parsed table: luci.jsonc cannot tell
	-- an empty object from an empty array, so re-stringifying turned
	-- provider "extra":{} into [] and validation then rejected it.
	return body
end

local function random_suffix()
	local file = io.open("/dev/urandom", "rb")
	if file then
		local bytes = file:read(8)
		file:close()
		if bytes and #bytes == 8 then
			return (bytes:gsub(".", function(char)
				return string.format("%02x", string.byte(char))
			end))
		end
	end
	return string.format("%x%x", os.time(), math.random(0, 0xffffff))
end

-- Orphaned secret-bearing temp files (request payloads, atomic
-- status temps) left by a killed core/Lua process are swept once
-- clearly abandoned. One hour is far beyond any in-flight request;
-- unlink never follows symlinks, and only regular files go.
local ORPHAN_TEMP_MAX_AGE = 3600

local function sweep_orphan_temps()
	local cutoff = os.time() - ORPHAN_TEMP_MAX_AGE
	local entries = nixio.fs.dir(STATE_DIR)
	if not entries then
		return
	end
	for name in entries do
		if name:match("^request%-.+%.json$") or name:find("%.tmp%.") then
			local path = STATE_DIR .. "/" .. name
			local stat = nixio.fs.stat(path)
			if stat and stat.type == "reg" and stat.mtime and stat.mtime < cutoff then
				nixio.fs.unlink(path)
			end
		end
	end
end

local function ensure_state_dir()
	if nixio.fs.access(STATE_DIR) then
		-- Tighten a pre-existing directory too (package installs
		-- created it 0755): request files, draft and journal inside
		-- can hold provider secrets.
		nixio.fs.chmod(STATE_DIR, "0700")
	else
		nixio.fs.mkdir(STATE_DIR, "0700")
	end
	sweep_orphan_temps()
end

-- Request payloads can contain provider secrets, so create the file with
-- O_EXCL (never following a pre-planted symlink) and mode 0600 from the
-- start, inside the plugin state directory instead of a shared tmp dir.
local function write_request(payload)
	ensure_state_dir()
	local flags = nixio.open_flags("wronly", "creat", "excl")
	for _ = 1, 10 do
		local path = STATE_DIR .. "/request-" .. random_suffix() .. ".json"
		local file = nixio.open(path, flags, "0600")
		if file then
			local data = type(payload) == "string" and payload or json.stringify(payload or {})
			local written = file:write(data)
			file:close()
			-- A partial write must not hand truncated JSON (or a
			-- truncated secret) to the core as if it were whole.
			if written == #data then
				return path
			end
			nixio.fs.unlink(path)
		end
	end
	return nil, "cannot create request file"
end

-- Atomic status publish: write a temp file in the same directory and
-- rename over the status file, so pollers never read a truncated status
-- and ownership (token/started_at) travels with the state.
local function write_apply_status(state, code, message)
	ensure_state_dir()
	local temp_path = APPLY_STATUS .. ".tmp." .. random_suffix()
	local flags = nixio.open_flags("wronly", "creat", "excl")
	local file = nixio.open(temp_path, flags, "0600")
	if not file then
		return false
	end
	local data = json.stringify({
		state = state,
		code = code,
		message = message,
		token = random_suffix(),
		started_at = os.date("!%Y-%m-%dT%H:%M:%SZ")
	})
	local written = file:write(data)
	file:close()
	if written ~= #data then
		nixio.fs.unlink(temp_path)
		return false
	end
	if not nixio.fs.rename(temp_path, APPLY_STATUS) then
		nixio.fs.unlink(temp_path)
		return false
	end
	nixio.fs.chmod(APPLY_STATUS, "0600")
	return true
end

local function decode_core_output(output)
	local parsed = json.parse(output or "")
	if not parsed then
		json_error(502, "invalid_core_response", "rules core returned invalid JSON")
		return
	end
	http.prepare_content("application/json")
	-- Raw passthrough for the same {} vs [] reason as read_json_body.
	http.write(output)
end

local function call_core(command, payload)
	local input_path, error_message = write_request(payload)
	if not input_path then
		json_error(500, "request_file_failed", error_message)
		return
	end

	local command_line = table.concat({
		"ruby",
		util.shellquote(CORE),
		util.shellquote(command),
		util.shellquote(input_path),
		"2>/dev/null"
	}, " ")
	local output = sys.exec(command_line)
	nixio.fs.unlink(input_path)
	decode_core_output(output)
end

-- Apply pre-checks, lock acquisition and the fork into the background
-- all happen inside the core, synchronously from Lua's point of view:
-- stale drafts, validation errors, lock contention and a missing/broken
-- ruby are reported to the caller immediately instead of leaving a
-- permanent "applying" status behind a background shell whose exit code
-- is always 0.
local function start_apply(payload)
	local input_path, error_message = write_request(payload)
	if not input_path then
		json_error(500, "request_file_failed", error_message)
		return
	end

	local command_line = table.concat({
		"ruby",
		util.shellquote(CORE),
		util.shellquote("apply"),
		util.shellquote(input_path),
		"2>/dev/null"
	}, " ")
	local output = sys.exec(command_line)
	nixio.fs.unlink(input_path)
	local parsed = json.parse(output or "")
	if not parsed then
		-- The core never ran (ruby missing, core failed to load, ...).
		-- Publish a terminal failure only when no other apply owns the
		-- status: overwriting a running apply's applying state (or a
		-- just-completed success) from a spawn failure in another tab
		-- would strand that apply's poller. The core watchdog
		-- reconciles a stale applying status.
		local existing = nil
		local status_file = io.open(APPLY_STATUS, "r")
		if status_file then
			existing = json.parse(status_file:read("*a") or "")
			status_file:close()
		end
		local owned = existing and existing.token and existing.token ~= "" and
			(existing.state == "applying" or existing.state == "validating" or
			 existing.state == "checking" or existing.state == "success" or
			 existing.state == "rolled_back")
		if not owned then
			write_apply_status("failed", "apply_spawn_failed", "could not start the apply process")
		end
		json_error(500, "apply_spawn_failed", "could not start the apply process")
		return
	end
	http.prepare_content("application/json")
	http.write(output)
end

-- GET actions are guarded too: apply-status runs the watchdog
-- (journal recovery restarts OpenClash), so a cross-site <img> in a
-- logged-in browser must not be able to trigger it. The frontend
-- sends X-Requested-With on GETs as well as POSTs.
function action_state()
	if require_xhr() then call_core("state", "{}") end
end

function action_about()
	if require_xhr() then call_core("about", "{}") end
end

function action_check_update()
	local payload = read_json_body()
	if payload then call_core("check-update", payload) end
end

function action_self_update()
	local payload = read_json_body()
	if payload then call_core("self-update", payload) end
end

function action_library()
	if require_xhr() then call_core("library", "{}") end
end

function action_apply_status()
	if require_xhr() then call_core("apply-status", "{}") end
end

function action_save_draft()
	local payload = read_json_body()
	if payload then call_core("save-draft", payload) end
end

function action_discard_draft()
	local payload = read_json_body()
	if payload then call_core("discard-draft", payload) end
end

function action_validate()
	local payload = read_json_body()
	if payload then call_core("validate", payload) end
end

function action_preview()
	local payload = read_json_body()
	if payload then call_core("preview", payload) end
end

function action_test_provider()
	local payload = read_json_body()
	if payload then call_core("test-provider", payload) end
end

function action_test_rule()
	local payload = read_json_body()
	if payload then call_core("test-rule", payload) end
end

function action_apply()
	local payload = read_json_body()
	if payload then start_apply(payload) end
end

-- Read-only GETs use the same XHR/CSRF guard as state/about; the
-- two mutating actions go through read_json_body (POST + guard).
function action_rule_stats()
	if require_xhr() then call_core("rule-stats", "{}") end
end

function action_provider_health()
	if require_xhr() then call_core("provider-health", "{}") end
end

-- Mutating / query-carrying actions: POST + read_json_body guard
-- (XHR header or CSRF token), like test-rule.
function action_provider_refresh()
	local payload = read_json_body()
	if payload then call_core("provider-refresh", payload) end
end

function action_provider_search()
	local payload = read_json_body()
	if payload then call_core("provider-search", payload) end
end

function action_backups()
	if require_xhr() then call_core("backups", "{}") end
end

function action_backup_diff()
	if require_xhr() then
		-- Only the backup id crosses; the core validates it against
		-- the strict backup-id pattern (no client paths).
		call_core("backup-diff", json.stringify({id = http.formvalue("id") or ""}))
	end
end

function action_backup_restore()
	local payload = read_json_body()
	if payload then call_core("backup-restore", payload) end
end

function action_draft_export()
	if require_xhr() then call_core("draft-export", "{}") end
end

function action_draft_import()
	local payload = read_json_body()
	if payload then call_core("draft-import", payload) end
end
