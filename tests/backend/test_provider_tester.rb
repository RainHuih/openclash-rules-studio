require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/provider_tester"
require "webrick"

class ProviderTesterTest < Minitest::Test
  FIXTURE = File.expand_path("fixtures/provider-classical.yaml", __dir__)

  def setup
    payload = File.binread(FIXTURE)
    oversized = "x" * (OpenclashRulesStudio::ProviderTester::MAX_BYTES + 1)
    @server = WEBrick::HTTPServer.new(
      Port: 0,
      BindAddress: "127.0.0.1",
      Logger: WEBrick::Log.new(File::NULL),
      AccessLog: []
    )
    @server.mount_proc("/provider.yaml") do |_request, response|
      response["Content-Type"] = "application/yaml"
      response.body = payload
    end
    @server.mount_proc("/provider.mrs") do |_request, response|
      response["Content-Type"] = "application/octet-stream"
      response.body = "\x00\x01\x02mrs-binary-body\xff\xfe".b
    end
    @server.mount_proc("/empty.mrs") do |_request, response|
      response["Content-Type"] = "application/octet-stream"
      response.body = ""
    end
    @server.mount_proc("/oversized") do |_request, response|
      response["Content-Type"] = "application/octet-stream"
      response.body = oversized
    end
    @thread = Thread.new { @server.start }
    # Wait until the server is actually running: shutdown before the
    # start loop sets its status is lost, and teardown join hangs.
    deadline = Time.now + 5
    sleep 0.01 until @server.status == :Running || Time.now > deadline
    @port = @server.config[:Port]
    @tester = OpenclashRulesStudio::ProviderTester.new(allow_private: true)
  end

  def teardown
    @server.shutdown
    @thread.join
  end

  def test_counts_classical_rules_without_exposing_url
    result = @tester.test(http_provider("http://127.0.0.1:#{@port}/provider.yaml?token=secret"))

    assert_equal "ok", result["status"]
    assert_equal 4, result["rule_count"]
    refute_includes result["message"], "token="
  end

  def test_rejects_oversized_response
    result = @tester.test(http_provider("http://127.0.0.1:#{@port}/oversized"))

    assert_equal "invalid", result["status"]
    assert_equal "size_limit", result["code"]
  end

  def test_rejects_private_and_nonstandard_hosts
    tester = OpenclashRulesStudio::ProviderTester.new
    %w[
      http://127.0.0.1/rules.yaml
      http://100.64.0.1/rules.yaml
      http://198.18.0.1/rules.yaml
      http://192.0.0.1/rules.yaml
      http://2130706433/rules.yaml
      http://0x7f.1/rules.yaml
      http://0177.0.0.1/rules.yaml
      http://[::ffff:127.0.0.1]/rules.yaml
    ].each do |url|
      result = tester.test(http_provider(url))
      assert_equal "invalid", result["status"], url
    end
  end

  def test_validated_addresses_are_pinned_for_curl
    tester = OpenclashRulesStudio::ProviderTester.new
    Resolv.define_singleton_method(:getaddresses) { |_host| ["93.184.216.34"] }
    begin
      pinned = tester.send(:validate_url!, "https://example.com/rules.yaml")
    ensure
      Resolv.singleton_class.send(:remove_method, :getaddresses)
    end
    assert_equal ["93.184.216.34"], pinned

    Dir.mktmpdir do |tmpdir|
      args_path = File.join(tmpdir, "curl-args")
      curl = File.join(tmpdir, "curl")
      File.write(curl, <<~SH)
        #!/bin/sh
        printf '%s\\n' "$@" > #{args_path}
        output=""
        previous=""
        for arg in "$@"; do
          if [ "$previous" = "--output" ]; then output="$arg"; fi
          previous="$arg"
        done
        printf 'payload: []\\n' > "$output"
        printf '200\\n'
      SH
      FileUtils.chmod(0o755, curl)
      old_path = ENV["PATH"]
      ENV["PATH"] = "#{tmpdir}:#{old_path}"
      begin
        body, _next_url, code = tester.send(
          :download, "https://example.com/rules.yaml", pinned
        )
        body.close!
      ensure
        ENV["PATH"] = old_path
      end
      assert_equal 200, code
      assert_includes File.read(args_path), "--resolve"
      assert_includes File.read(args_path), "example.com:443:93.184.216.34"
    end
  end

  def test_multiple_pinned_addresses_share_one_resolve_entry
    tester = OpenclashRulesStudio::ProviderTester.new
    Dir.mktmpdir do |tmpdir|
      args_path = File.join(tmpdir, "curl-args")
      curl = File.join(tmpdir, "curl")
      File.write(curl, <<~SH)
        #!/bin/sh
        printf '%s\\n' "$@" > #{args_path}
        output=""
        previous=""
        for arg in "$@"; do
          if [ "$previous" = "--output" ]; then output="$arg"; fi
          previous="$arg"
        done
        printf 'payload: []\\n' > "$output"
        printf '200\\n'
      SH
      FileUtils.chmod(0o755, curl)
      old_path = ENV["PATH"]
      ENV["PATH"] = "#{tmpdir}:#{old_path}"
      begin
        body, _next_url, code = tester.send(
          :download, "https://example.com/rules.yaml",
          ["93.184.216.34", "93.184.216.35"]
        )
        body.close!
      ensure
        ENV["PATH"] = old_path
      end
      assert_equal 200, code
      args = File.read(args_path).lines.map(&:strip)
      assert_equal 1, args.count("--resolve")
      assert_includes args, "example.com:443:93.184.216.34,93.184.216.35"
    end
  end

  def test_dns_rebinding_to_private_address_is_rejected
    tester = OpenclashRulesStudio::ProviderTester.new
    Resolv.define_singleton_method(:getaddresses) { |_host| ["93.184.216.34", "10.0.0.5"] }
    begin
      assert_raises(OpenclashRulesStudio::ProviderTester::PrivateAddress) do
        tester.send(:validate_url!, "https://example.com/rules.yaml")
      end
    ensure
      Resolv.singleton_class.send(:remove_method, :getaddresses)
    end
  end

  def test_mrs_nonempty_binary_is_ok_with_zero_rule_count
    provider = http_provider("http://127.0.0.1:#{@port}/provider.mrs")
    provider["format"] = "mrs"
    result = @tester.test(provider)

    assert_equal "ok", result["status"]
    assert_equal 0, result["rule_count"]
    assert_includes result["message"], "mrs"
    refute_empty result["checksum"]
  end

  def test_mrs_empty_body_is_still_empty_payload
    provider = http_provider("http://127.0.0.1:#{@port}/empty.mrs")
    provider["format"] = "mrs"
    result = @tester.test(provider)

    assert_equal "invalid", result["status"]
    assert_equal "empty_payload", result["code"]
  end

  def test_mrs_still_validates_behavior
    provider = http_provider("http://127.0.0.1:#{@port}/provider.mrs")
    provider["format"] = "mrs"
    provider["behavior"] = "bogus"
    result = @tester.test(provider)

    assert_equal "invalid", result["status"]
    assert_equal "invalid_behavior", result["code"]
  end

  def test_missing_format_defaults_to_yaml
    provider = http_provider("http://127.0.0.1:#{@port}/provider.yaml")
    provider.delete("format")
    result = @tester.test(provider)

    assert_equal "ok", result["status"]
    assert_equal 4, result["rule_count"]
  end

  def test_fake_ip_dns_answers_are_pinned
    tester = OpenclashRulesStudio::ProviderTester.new(
      resolver: ->(_host) { ["198.18.0.5", "198.19.255.254"] }
    )
    assert_equal ["198.18.0.5", "198.19.255.254"], tester.send(:validate_url!, "https://example.com/rules.yaml")
  end

  def test_fake_ip_mixed_with_public_pins_both
    tester = OpenclashRulesStudio::ProviderTester.new(
      resolver: ->(_host) { ["198.18.0.5", "93.184.216.34"] }
    )
    assert_equal ["198.18.0.5", "93.184.216.34"],
                 tester.send(:validate_url!, "https://example.com/rules.yaml")
  end

  def test_fake_ip_mixed_with_real_private_still_rejected
    tester = OpenclashRulesStudio::ProviderTester.new(
      resolver: ->(_host) { ["198.18.0.5", "10.0.0.5"] }
    )
    assert_raises(OpenclashRulesStudio::ProviderTester::PrivateAddress) do
      tester.send(:validate_url!, "https://example.com/rules.yaml")
    end
  end

  def test_pin_addresses_boundaries
    tester = OpenclashRulesStudio::ProviderTester.new
    # 198.20.0.1 is just outside 198.18.0.0/15 and is public.
    assert_equal ["198.20.0.1"], tester.send(:pin_addresses, ["198.20.0.1"])
    assert_equal ["::ffff:198.18.0.9"], tester.send(:pin_addresses, ["::ffff:198.18.0.9"])
    assert_raises(OpenclashRulesStudio::ProviderTester::PrivateAddress) do
      tester.send(:pin_addresses, [])
    end
    assert_raises(OpenclashRulesStudio::ProviderTester::PrivateAddress) do
      tester.send(:pin_addresses, ["not-an-address"])
    end
  end

  def test_curl_ignores_environment_proxy
    Dir.mktmpdir do |tmpdir|
      args_path = File.join(tmpdir, "curl-args")
      curl = File.join(tmpdir, "curl")
      File.write(curl, <<~SH)
        #!/bin/sh
        printf '%s\\n' "$@" > #{args_path}
        output=""
        previous=""
        for arg in "$@"; do
          if [ "$previous" = "--output" ]; then output="$arg"; fi
          previous="$arg"
        done
        printf 'payload: []\\n' > "$output"
        printf '200\\n'
      SH
      FileUtils.chmod(0o755, curl)
      old_path = ENV["PATH"]
      ENV["PATH"] = "#{tmpdir}:#{old_path}"
      begin
        body, _next_url, _code = @tester.send(
          :download, "https://example.com/rules.yaml", []
        )
        body.close!
      ensure
        ENV["PATH"] = old_path
      end
      args = File.read(args_path).lines.map(&:strip)
      noproxy = args.index("--noproxy")
      refute_nil noproxy
      assert_equal "*", args[noproxy + 1]
    end
  end

  def test_file_symlink_escaping_provider_dir_is_rejected
    Dir.mktmpdir do |tmpdir|
      root = File.join(tmpdir, "openclash")
      FileUtils.mkdir_p(File.join(root, "rule_provider"))
      outside = File.join(tmpdir, "secret.yaml")
      File.write(outside, "payload:\n  - DOMAIN,secret.example\n")
      File.symlink(outside, File.join(root, "rule_provider", "link.yaml"))
      File.write(
        File.join(root, "rule_provider", "real.yaml"),
        "payload:\n  - DOMAIN,real.example\n"
      )
      tester = OpenclashRulesStudio::ProviderTester.new(file_root: root)
      provider = {
        "name" => "Link", "type" => "file", "behavior" => "classical",
        "format" => "yaml", "path" => "./rule_provider/link.yaml"
      }

      result = tester.test(provider)
      assert_equal "invalid", result["status"]
      assert_equal "invalid_provider_path", result["code"]
      assert_equal "", result["checksum"]

      ok = tester.test(provider.merge("path" => "./rule_provider/real.yaml"))
      assert_equal "ok", ok["status"]
      assert_equal 1, ok["rule_count"]
    end
  end

  def test_file_text_provider_under_whitelist_is_accepted
    Dir.mktmpdir do |tmpdir|
      root = File.join(tmpdir, "openclash")
      FileUtils.mkdir_p(File.join(root, "rule_provider"))
      File.write(File.join(root, "rule_provider", "list.txt"),
                 "DOMAIN,real.example\n")
      File.write(File.join(root, "config.yaml"),
                 "payload:\n  - DOMAIN,secret.example\n")
      tester = OpenclashRulesStudio::ProviderTester.new(file_root: root)
      provider = {
        "name" => "List", "type" => "file", "behavior" => "classical",
        "format" => "text", "path" => "./rule_provider/list.txt"
      }

      result = tester.test(provider)
      assert_equal "ok", result["status"]
      assert_equal 1, result["rule_count"]

      escaped = tester.test(provider.merge("path" => "./config.yaml"))
      assert_equal "invalid_provider_path", escaped["code"]
    end
  end

  # A symlinked provider *directory* must not escape: the allowed
  # dir is anchored at realpath(file_root), not realpath'd through
  # the link itself.
  def test_file_provider_dir_symlink_escape_is_rejected
    Dir.mktmpdir do |tmpdir|
      root = File.join(tmpdir, "openclash")
      outside = File.join(tmpdir, "outside")
      FileUtils.mkdir_p(root)
      FileUtils.mkdir_p(outside)
      File.write(File.join(outside, "link.yaml"),
                 "payload:\n  - DOMAIN,secret.example\n")
      File.symlink(outside, File.join(root, "rule_provider"))
      tester = OpenclashRulesStudio::ProviderTester.new(file_root: root)
      provider = {
        "name" => "Link", "type" => "file", "behavior" => "classical",
        "format" => "yaml", "path" => "./rule_provider/link.yaml"
      }

      result = tester.test(provider)
      assert_equal "invalid", result["status"]
      assert_equal "invalid_provider_path", result["code"]
      assert_equal "", result["checksum"]
    end
  end

  private

  def http_provider(url)
    {
      "name" => "Fixture",
      "type" => "http",
      "behavior" => "classical",
      "format" => "yaml",
      "url" => url
    }
  end
end
