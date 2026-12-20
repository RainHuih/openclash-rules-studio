#!/usr/bin/env ruby

# The Lua controller parses stdout as JSON; a load-time failure
# (LoadError is a ScriptError, not StandardError -- e.g. a stdlib
# require missing on the trimmed router Ruby) must still emit a
# JSON error instead of crashing with empty stdout, which the UI
# can only report as "rules core returned invalid JSON".
begin
  require_relative "lib/openclash_rules_studio"
rescue ScriptError, StandardError => error
  message = error.class.name.gsub(/[^A-Za-z0-9_:]/, "")
  puts %({"ok":false,"error":{"code":"core_load_failed","message":"#{message}"}})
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
      "message" => error.class.name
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
  message = error.class.name.gsub(/[^A-Za-z0-9_:]/, "")
  puts %({"ok":false,"error":{"code":"core_failed","message":"#{message}"}})
end
