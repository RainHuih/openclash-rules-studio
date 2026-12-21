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

  # M-B3 (router shim): a request carrying max_body_bytes makes
  # curl abort past the cap (--max-filesize), an over-cap body
  # is a transport failure even if curl ignored the cap, the
  # block form streams via read_body, and read_timeout= shrinks
  # curl's --max-time. Uncapped requests are unchanged.
  def test_net_http_shim_body_cap_and_block_form
    script = <<~RUBY
      require "tmpdir"
      require "fileutils"
      ENV["RULES_STUDIO_FORCE_COMPAT"] = "1"
      %i[FileUtils JSON IPAddr Net Open3 Resolv SecureRandom Set Tempfile URI].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      require #{File.join(LIB, "runtime").inspect}

      # Manual temp dir: Dir.mktmpdir's cleanup needs the real
      # FileUtils, which the compat shim replaces.
      dir = File.join(Dir.tmpdir, "rules-studio-shim-test-\#{Process.pid}")
      args_path = File.join(dir, "curl-args")
      FileUtils.mkdir_p(dir)
      begin
        File.write(File.join(dir, "curl"), <<~SH)
          #!/bin/sh
          printf '%s\\n' "$@" > "$FAKE_CURL_ARGS"
          out=""; cap=""
          while [ $# -gt 0 ]; do
            case "$1" in
              --output) out="$2"; shift 2 ;;
              --max-filesize) cap="$2"; shift 2 ;;
              *) shift ;;
            esac
          done
          head -c "$FAKE_BODY_BYTES" /dev/zero | tr '\\\\000' 'x' > "$out"
          if [ -n "$cap" ] && [ "$FAKE_BODY_BYTES" -gt "$cap" ] && [ -z "$FAKE_IGNORE_CAP" ]; then
            exit 63
          fi
          printf '200'
        SH
        File.chmod(0o755, File.join(dir, "curl"))
        ENV["PATH"] = "\#{dir}:\#{ENV["PATH"]}"
        ENV["FAKE_CURL_ARGS"] = args_path

        fetch = lambda do |cap, body_bytes, ignore_cap = false|
          ENV["FAKE_BODY_BYTES"] = body_bytes.to_s
          ENV["FAKE_IGNORE_CAP"] = ignore_cap ? "1" : nil
          chunks = []
          response = nil
          Net::HTTP.start("example.com", 443, use_ssl: true,
                          open_timeout: 5, read_timeout: 8) do |http|
            http.read_timeout = 2.5
            request = Net::HTTP::Get.new("/repos/example/releases/latest")
            request.max_body_bytes = cap if cap
            response = http.request(request) do |res|
              res.read_body { |chunk| chunks << chunk }
            end
          end
          [response, chunks.join, File.read(args_path).lines.map(&:strip)]
        end

        response, streamed, args = fetch.call(10, 5)
        raise "capped ok code" unless response.code == 200
        raise "capped ok body" unless response.body == "xxxxx"
        raise "streamed body" unless streamed == "xxxxx"
        raise "max-filesize arg" unless args.each_cons(2).include?(["--max-filesize", "10"])
        raise "max-time shrunk" unless args.each_cons(2).include?(["--max-time", "2.5"])

        response, _streamed, _args = fetch.call(10, 50)
        raise "curl cap abort is code 0" unless response.code.zero? && response.body.empty?

        response, _streamed, _args = fetch.call(10, 50, true)
        raise "shim cap defence is code 0" unless response.code.zero? && response.body.empty?

        response, _streamed, args = fetch.call(nil, 50)
        raise "uncapped ok" unless response.code == 200 && response.body.bytesize == 50
        raise "uncapped has no max-filesize" if args.include?("--max-filesize")
      ensure
        FileUtils.rm_f(File.join(dir, "curl"))
        FileUtils.rm_f(args_path)
        Dir.rmdir(dir) rescue nil
      end
      puts "net-http-shim-cap-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-e", script)

    assert status.success?, stderr
    assert_includes stdout, "net-http-shim-cap-ok"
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
  # stdlib (yaml, plus its guarded optional requires).
  #
  # The scanner must catch every spelling, not just column-0
  # `require "x"`: require("x"), indented requires outside a
  # begin/rescue LoadError guard, and Kernel.require. A require is
  # guarded only when a `begin` shortly above it pairs with a
  # `rescue LoadError` shortly below it (the date pattern in
  # file_editor.rb/candidate_builder.rb).
  REQUIRE_PATTERN = /(?:\bKernel\s*\.\s*)?\brequire\s*\(?\s*["']([^"']+)["']/

  def unguarded_requires(source)
    lines = source.lines
    lines.each_with_index.filter_map do |line, index|
      next if line.lstrip.start_with?("#")

      match = line.match(REQUIRE_PATTERN)
      next unless match

      before = lines[[index - 3, 0].max...index] || []
      after = lines[(index + 1)..(index + 3)] || []
      guarded = before.any? { |l| l.match?(/\A\s*begin\s*(#.*)?\z/) } &&
                after.any? { |l| l.match?(/\A\s*rescue\s+LoadError\b/) }
      [index + 1, match[1]] unless guarded
    end
  end

  def test_require_scanner_catches_all_spellings
    assert_equal [[1, "time"]], unguarded_requires(%(require "time"\n))
    assert_equal [[1, "json"]], unguarded_requires(%(require("json")\n))
    assert_equal [[2, "net/http"]],
                 unguarded_requires("def load_it\n  require \"net/http\"\nend\n")
    assert_equal [[1, "uri"]], unguarded_requires(%(Kernel.require "uri"\n))
    assert_equal [[1, "uri"]], unguarded_requires(%(Kernel.require("uri")\n))
    # Guarded optional require and require_relative stay clean.
    assert_empty unguarded_requires("begin\n  require \"date\"\nrescue LoadError\n  nil\nend\n")
    assert_empty unguarded_requires(%(require_relative "runtime"\n))
    assert_empty unguarded_requires(%(# require "time" in a comment\n))
    # A begin/rescue that does not rescue LoadError is no guard:
    # LoadError is a ScriptError and escapes StandardError rescues.
    assert_equal [[2, "time"]],
                 unguarded_requires("begin\n  require \"time\"\nrescue StandardError\n  nil\nend\n")
  end

  def test_no_bare_stdlib_requires_outside_runtime
    # Recursive: a future lib/<subdir>/*.rb must not slip past.
    Dir[File.join(LIB_DIR, "**", "*.rb")].each do |path|
      next if File.basename(path) == "runtime.rb"

      unguarded_requires(File.read(path)).each do |lineno, library|
        flunk "#{path.sub("#{LIB_DIR}/", "")}:#{lineno} unguarded require #{library.inspect}"
      end
    end
  end

  # Simulate the trimmed router Ruby for real: stdlib requires
  # raise LoadError (instead of FORCE_COMPAT merely skipping
  # them), constants start absent, and the full library must
  # still load through runtime.rb's shims, answer a full state
  # dispatch, and validate self-update download URLs (the
  # URI::HTTPS/userinfo shim gap crashed validate_url! here).
  def test_trimmed_ruby_loads_and_dispatches_with_stdlib_missing
    script = <<~RUBY
      STDLIB = %w[
        digest fileutils json ipaddr net/http open3 openssl resolv
        securerandom set tempfile time uri date
      ].freeze
      module Kernel
        alias_method :rules_studio_orig_require, :require
        def require(name)
          if STDLIB.include?(name.to_s)
            raise LoadError, "cannot load such file -- \#{name}"
          end

          rules_studio_orig_require(name)
        end
      end
      %i[FileUtils JSON IPAddr Net Open3 Resolv SecureRandom Set Tempfile URI Digest].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      require #{File.join(LIB_DIR, "openclash_rules_studio").inspect}
      include OpenclashRulesStudio

      # URI shim contract SelfUpdater relies on.
      https = URI.parse("https://github.com/example/releases/download/v1/pkg.apk")
      raise "https class" unless https.is_a?(URI::HTTPS) && https.is_a?(URI::HTTP)
      raise "https userinfo" unless https.userinfo.nil?
      credentialed = URI.parse("https://user:pass@github.com/pkg.apk")
      raise "userinfo" unless credentialed.userinfo == "user:pass"
      http = URI.parse("http://github.com/pkg.apk")
      raise "http class" if http.is_a?(URI::HTTPS)

      updater = SelfUpdater.new(lock_path: "/tmp/rules-studio-test-update.lock")
      updater.send(:validate_url!,
                   "https://objects.githubusercontent.com/release-assets/pkg.apk")
      [
        "http://github.com/pkg.apk",
        "https://user:pass@github.com/pkg.apk",
        "https://evil.example.com/pkg.apk",
        "https://github.com:8443/pkg.apk",
        "not a url"
      ].each do |bad|
        begin
          updater.send(:validate_url!, bad)
          raise "accepted invalid update URL \#{bad}"
        rescue Conflict => error
          raise "wrong code \#{error.code}" unless error.code == "invalid_url"
        end
      end

      # Full state dispatch against synthetic files.
      dir = ENV.fetch("RULES_STUDIO_TEST_TMP")
      File.write(File.join(dir, "rules.list"), <<~YAML)
        rule-providers: {}
        rules:
          - DOMAIN-SUFFIX,example.com,DIRECT
          - DOMAIN,www.example.com,DIRECT
          - MATCH,DIRECT
      YAML
      File.write(File.join(dir, "filters.list"), "+.example.com\\n")
      app_class = OpenclashRulesStudio::Application
      {
        "RULES_PATH" => File.join(dir, "rules.list"),
        "FILTERS_PATH" => File.join(dir, "filters.list"),
        "STATE_DIR" => dir
      }.each do |name, value|
        app_class.send(:remove_const, name)
        app_class.const_set(name, value)
      end
      result = OpenclashRulesStudio.dispatch("state", {})
      raise "state not ok: \#{result.inspect}" unless result["ok"]
      rules = result["data"]["draft"]["rules"]
      raise "state rules \#{rules.inspect}" unless rules.length == 2
      raise "shadow warnings" unless result["data"]["shadow_warnings"].length == 1
      generated = JSON.generate(result)
      raise "state json" unless JSON.parse(generated)["ok"]
      puts "trimmed-ruby-ok"
    RUBY
    Dir.mktmpdir("rules-studio-compat") do |dir|
      stdout, stderr, status = Open3.capture3(
        { "RULES_STUDIO_TEST_TMP" => dir }, RbConfig.ruby, "-e", script
      )
      assert status.success?, stderr
      assert_includes stdout, "trimmed-ruby-ok"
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
