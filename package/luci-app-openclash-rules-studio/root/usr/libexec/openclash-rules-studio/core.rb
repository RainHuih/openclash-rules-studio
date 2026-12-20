#!/usr/bin/env ruby

require_relative "lib/openclash_rules_studio"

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

puts JSON.generate(OpenclashRulesStudio.dispatch(command, payload))
