require_relative "test_helper"
require "open3"
require "rbconfig"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/runtime"

class RuntimeCompatTest < Minitest::Test
  LIB = File.expand_path(
    "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib",
    __dir__
  )

  def test_trimmed_ruby_runtime_fallback_contract
    script = <<~RUBY
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      %i[FileUtils JSON IPAddr Net Open3 Resolv SecureRandom Set Tempfile URI].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      require #{File.join(LIB, "runtime").inspect}
      include OpenclashRulesStudio

      parsed = JSON.parse(%q({"ok":true,"items":[1,"two",null]}))
      raise "json parse" unless parsed["items"] == [1, "two", nil]
      generated = JSON.generate(parsed)
      raise "json generate" unless JSON.parse(generated) == parsed

      private_ipv4 = IPAddr.new("192.168.0.0/16")
      raise "ipv4 range" unless private_ipv4.include?(IPAddr.new("192.168.1.1"))
      private_ipv6 = IPAddr.new("fe80::/10")
      raise "ipv6 range" unless private_ipv6.include?(IPAddr.new("fe80::1"))
      loopback = IPAddr.new("::1/128")
      raise "ipv6 loopback" unless loopback.include?(IPAddr.new("::1"))
      mapped = IPAddr.new("::ffff:127.0.0.1")
      raise "mapped bits" unless (mapped.bits & 0xffffffff) == 0x7f000001
      %w[0177.0.0.1 1:2:3 fe80::zz 1::2::3 999.0.0.1].each do |bad|
        begin
          IPAddr.new(bad)
          raise "accepted invalid address \#{bad}"
        rescue IPAddr::InvalidAddressError
          nil
        end
      end

      url = URI.parse("https://user:pass@example.com:8443/path?token=secret#frag")
      raise "uri" unless url.host == "example.com" && url.port == 8443
      raise "redaction" unless Runtime.redact_url(url.to_s) == "https://example.com:8443/path"

      temp = Tempfile.new("rules-studio-runtime")
      temp.write("payload")
      temp.flush
      raise "tempfile" unless File.read(temp.path) == "payload"
      temp.close!

      puts "runtime-compat-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "runtime-compat-ok"
  end

  def test_safe_load_supports_the_older_psych_signature
    script = <<~RUBY
      require "yaml"
      class << YAML
        alias_method :new_safe_load, :safe_load
        def safe_load(*arguments)
          raise ArgumentError, "legacy signature" unless arguments.length == 1

          new_safe_load(arguments[0])
        end
      end
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      require #{File.join(LIB, "runtime").inspect}
      parsed = JSON.parse(%q({"ok":true}))
      raise "legacy safe_load" unless parsed["ok"] == true
      puts "legacy-safe-load-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "legacy-safe-load-ok"
  end

  def test_failed_set_autoload_is_replaced_with_the_runtime_fallback
    script = <<~RUBY
      Object.autoload(:Set, "rules-studio-missing-set")
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      require #{File.join(LIB, "runtime").inspect}
      values = Set.new(["DIRECT"])
      raise "set fallback" unless values.include?("DIRECT")
      puts "set-autoload-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "set-autoload-ok"
  end

  def test_resolv_fallback_reads_capture_result_fields
    script = <<~RUBY
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      %i[FileUtils JSON IPAddr Net Open3 Resolv SecureRandom Set Tempfile URI].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      require #{File.join(LIB, "runtime").inspect}
      pid = Process.spawn("true")
      _, status = Process.wait2(pid)
      OpenclashRulesStudio::Runtime.singleton_class.define_method(:command_capture) do |*|
        OpenclashRulesStudio::Runtime::CaptureResult.new(
          "Name: example.com\\nAddress: 203.0.113.10\\n",
          "",
          status
        )
      end
      addresses = Resolv.getaddresses("example.com")
      raise "resolv fallback" unless addresses == ["203.0.113.10"]
      puts "resolv-compat-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "resolv-compat-ok"
  end
  def test_resolv_fallback_parses_busybox_nslookup
    script = <<~RUBY
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      %i[FileUtils JSON IPAddr Net Open3 Resolv SecureRandom Set Tempfile URI].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      require #{File.join(LIB, "runtime").inspect}
      pid = Process.spawn("true")
      _, status = Process.wait2(pid)
      OpenclashRulesStudio::Runtime.singleton_class.define_method(:command_capture) do |*|
        OpenclashRulesStudio::Runtime::CaptureResult.new(
          "Server:\t\t127.0.0.1\nAddress 1: 127.0.0.1 localhost\n\n" \
          "Name:\texample.com\nAddress 1: 203.0.113.10\nAddress 2: 2001:db8::1 example.com\n",
          "",
          status
        )
      end
      addresses = Resolv.getaddresses("example.com")
      raise "busybox resolv \#{addresses.inspect}" unless addresses == ["203.0.113.10", "2001:db8::1"]
      puts "busybox-resolv-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "busybox-resolv-ok"
  end

  def test_digest_shim_matches_sha256_vectors
    script = <<~RUBY
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      Object.send(:remove_const, :Digest) if Object.const_defined?(:Digest)
      require #{File.join(LIB, "runtime").inspect}
      raise "abc" unless Digest::SHA256.hexdigest("abc") ==
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
      raise "empty" unless Digest::SHA256.hexdigest("") ==
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
      digest = Digest::SHA256.new
      digest.update("a" * 100_000)
      raise "long" unless digest.hexdigest ==
        "6d1cf22d7cc09b085dfc25ee1a1f3ae0265804c607bc2074ad253bcc82fd81ee"
      puts "digest-shim-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "digest-shim-ok"
  end

end


class RuntimeCommandCaptureTest < Minitest::Test
  def test_large_stderr_does_not_deadlock
    script = 'STDERR.write("e" * 200_000); STDOUT.write("o" * 200_000)'
    result = OpenclashRulesStudio::Runtime.command_capture(
      RbConfig.ruby, "-e", script, timeout: 10
    )

    assert result.status.success?
    assert_equal 200_000, result.output.bytesize
    assert_equal 200_000, result.error.bytesize
  end

  def test_grandchild_holding_pipe_does_not_hang_capture
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = OpenclashRulesStudio::Runtime.command_capture(
      "sh", "-c", "(sleep 30; echo late) & echo done", timeout: 20
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal "done", result.output.strip
    assert_operator elapsed, :<, 10
  end

  def test_timeout_kills_whole_process_group
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(OpenclashRulesStudio::Runtime::CommandTimeout) do
      OpenclashRulesStudio::Runtime.command_capture(
        "sh", "-c", "(sleep 30) & sleep 30", timeout: 0.5
      )
    end
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
  end

  def test_timeout_kills_hung_command
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(OpenclashRulesStudio::Runtime::CommandTimeout) do
      OpenclashRulesStudio::Runtime.command_capture(
        RbConfig.ruby, "-e", "sleep 10", timeout: 0.2
      )
    end
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
  end
end

class PrivateAddressEmbeddedTest < Minitest::Test
  def test_6to4_and_ipv4_translated_embedded_private
    private_address = OpenclashRulesStudio::PrivateAddress
    assert private_address.private?("2002:7f00:0001::"), "6to4 embedding 127.0.0.1"
    assert private_address.private?("2002:c0a8:0101::"), "6to4 embedding 192.168.1.1"
    assert private_address.private?("::ffff:0:127.0.0.1"), "IPv4-translated loopback"
    assert private_address.private?("::ffff:0:10.0.0.1"), "IPv4-translated RFC1918"
  end

  def test_embedded_public_stays_public
    private_address = OpenclashRulesStudio::PrivateAddress
    refute private_address.private?("2002:0808:0808::")
    refute private_address.private?("::ffff:0:8.8.8.8")
    refute private_address.private?("8.8.8.8")
  end
end

class TrimmedRubyLoadTest < Minitest::Test
  LIB_DIR = File.expand_path(
    "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib",
    __dir__
  )

  # Regression: provider_health.rb/rule_stats.rb used top-level
  # require "time"/"json"/"net/http". The trimmed router Ruby lacks
  # those libraries, LoadError (a ScriptError) escaped every rescue,
  # core.rb printed nothing, and the UI reported "rules core
  # returned invalid JSON" with 0 rules. Only runtime.rb may require
  # stdlib (yaml, plus its guarded optional requires); indented
  # requires inside begin/rescue LoadError guards are fine.
  def test_no_bare_stdlib_requires_outside_runtime
    Dir[File.join(LIB_DIR, "*.rb")].each do |path|
      next if File.basename(path) == "runtime.rb"

      File.readlines(path).each do |line|
        refute_match(/\Arequire\s+["']/, line,
                     "#{File.basename(path)}: #{line.strip}")
      end
    end
  end

  def test_full_dispatch_loads_under_compat_shims
    script = <<~RUBY
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      %i[FileUtils JSON IPAddr Net Open3 Resolv SecureRandom Set Tempfile URI Digest].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      require #{File.join(LIB_DIR, "openclash_rules_studio").inspect}
      result = OpenclashRulesStudio.dispatch("ping", {"x" => 1})
      raise "ping" unless result["ok"] && result["data"]["pong"]
      warnings = OpenclashRulesStudio::ShadowRules.analyze([
        {"type" => "DOMAIN-SUFFIX", "payload" => "example.com", "target" => "DIRECT"},
        {"type" => "DOMAIN", "payload" => "www.example.com", "target" => "DIRECT"},
        {"type" => "IP-CIDR", "payload" => "192.0.2.0/24", "target" => "DIRECT", "options" => ["no-resolve"]}
      ])
      raise "shadow" unless warnings.length == 1 && warnings[0][:index] == 1
      health = OpenclashRulesStudio::ProviderHealth.report([], "/nonexistent-home")
      raise "health" unless health.is_a?(Array) || health.is_a?(Hash)
      puts "compat-dispatch-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)
    assert status.success?, stderr
    assert_includes stdout, "compat-dispatch-ok"
  end
end
