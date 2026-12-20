#!/usr/bin/env ruby

# The Lua controller parses stdout as JSON; a load-time failure
# (LoadError is a ScriptError, not StandardError -- e.g. a stdlib
# require missing on the trimmed router Ruby) must still emit a
# JSON error instead of crashing with empty stdout, which the UI
# can only report as "rules core returned invalid JSON".
#
# Sanitized one-line detail for the fallback errors below. The
# class name alone ("LoadError") gave no clue which library the
# trimmed Ruby was missing, so a LoadError also names the file it
# could not load. Everything is reduced to a JSON-safe charset
# (no quotes/backslashes, capped length): exception messages can
# embed paths or config values and must never leak secrets, and
# JSON itself may be the library that failed to load.
def core_error_detail(error)
  name = error.class.name || "AnonymousError"
  detail = name.gsub(/[^A-Za-z0-9_:]/, "")
  if error.is_a?(LoadError)
    missing = error.message.to_s[/cannot load such file -- ([A-Za-z0-9_\.\/-]+)/, 1]
    detail = "#{detail}: cannot load such file -- #{missing}" if missing
  end
  detail[0, 160]
rescue StandardError
  "AnonymousError"
end

begin
  require_relative "lib/openclash_rules_studio"
rescue ScriptError, StandardError => error
  puts %({"ok":false,"error":{"code":"core_load_failed","message":"#{core_error_detail(error)}"}})
  exit 0
end

unless ARGV.length == 2
  puts JSON.generate(
    "ok" => false,
    "error" => {
      "code" => "invalid_arguments",
      "message" => "usage: core.rb <command> <input-json-path>"
    }
  )
  exit 0
end

command, input_path = ARGV

begin
  payload = JSON.parse(File.read(input_path))
rescue StandardError => error
  puts JSON.generate(
    "ok" => false,
    "error" => {
      "code" => "invalid_json",
      "message" => error.class.name || "AnonymousError"
    }
  )
  exit 0
ensure
  # The request file can hold provider secrets; it must not outlive
  # this process even when parsing fails. (Lua also unlinks after
  # exec, but a killed core or a partial write left it behind.)
  begin
    File.unlink(input_path)
  rescue StandardError
    nil
  end
end

begin
  puts JSON.generate(OpenclashRulesStudio.dispatch(command, payload))
rescue ScriptError, StandardError => error
  puts %({"ok":false,"error":{"code":"core_failed","message":"#{core_error_detail(error)}"}})
end
