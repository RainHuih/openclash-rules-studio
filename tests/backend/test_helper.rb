require "fileutils"
require "json"
require "minitest/autorun"
require "minitest/mock"
require "open3"
require "rbconfig"
require "tmpdir"
require "net/http"
require "uri"

module TestPaths
  ROOT = File.expand_path("../..", __dir__)
  PACKAGE = File.join(ROOT, "package", "luci-app-openclash-rules-studio")
  CORE = File.join(PACKAGE, "root", "usr", "libexec", "openclash-rules-studio", "core.rb")
end

def run_core(command, payload)
  Dir.mktmpdir("rules-studio-test") do |tmpdir|
    input_path = File.join(tmpdir, "input.json")
    File.write(input_path, JSON.generate(payload))
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby,
      TestPaths::CORE,
      command,
      input_path
    )
    [stdout, stderr, status]
  end
end

def wait_for_file(path, timeout: 5)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  until File.exist?(path)
    raise "timed out waiting for #{File.basename(path)}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.02
  end
end
