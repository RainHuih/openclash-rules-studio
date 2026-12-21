require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/mihomo_client"

class MihomoClientTest < Minitest::Test
  def test_controller_config_reads_external_controller_and_secret
    Dir.mktmpdir do |tmpdir|
      path = File.join(tmpdir, "config.yaml")
      File.write(path, <<~YAML)
        mixed-port: 7890
        external-controller: 0.0.0.0:9091
        secret: "s3cret # not a comment"
        rules:
          - MATCH,DIRECT
      YAML

      config = OpenclashRulesStudio::ControllerConfig.load(path)

      assert_equal "http://127.0.0.1:9091", config["url"]
      assert_equal "s3cret # not a comment", config["token"]
    end
  end

  def test_controller_config_fallback_parses_quotes_and_comments
    Dir.mktmpdir do |tmpdir|
      path = File.join(tmpdir, "config.yaml")
      File.write(path, <<~YAML)
        external-controller: '127.0.0.1:9092' # panel
        secret: plain-secret # trailing comment
        broken: [unclosed
      YAML

      config = OpenclashRulesStudio::ControllerConfig.load(path)

      assert_equal "http://127.0.0.1:9092", config["url"]
      assert_equal "plain-secret", config["token"]
    end
  end

  def test_controller_url_defaults_and_ipv6
    config = OpenclashRulesStudio::ControllerConfig
    # No configured endpoint: no guessed 9090 (the secret must not
    # go to whatever listens there). A wildcard bind with an
    # explicit port is still a configured endpoint.
    assert_nil config.controller_url(nil)
    assert_nil config.controller_url("")
    assert_equal "http://127.0.0.1:9090", config.controller_url(":9090")
    assert_equal "http://127.0.0.1:9093", config.controller_url("[::1]:9093")
    assert_equal "http://127.0.0.1:9094", config.controller_url("[::]:9094")
  end

  def test_relay_is_a_group_type
    assert_includes OpenclashRulesStudio::MihomoClient::GROUP_TYPES, "Relay"
  end
  def test_groups_fall_back_to_config_proxy_groups
    Dir.mktmpdir do |tmpdir|
      path = File.join(tmpdir, "config.yaml")
      File.write(path, <<~YAML)
        external-controller: 127.0.0.1:1
        proxy-groups:
          - name: "🚀 GitHub"
            type: select
            proxies: [DIRECT]
          - name: Apple
            type: url-test
            proxies: [DIRECT]
          - type: select
      YAML

      client = OpenclashRulesStudio::MihomoClient.new(path, "http://127.0.0.1:1")
      groups, known = client.groups_result

      assert known
      assert_equal ["🚀 GitHub", "Apple"], groups.map { |g| g["name"] }
      assert_equal "select", groups.first["type"]
    end
  end

  def test_groups_merge_controller_and_config_without_duplicates
    Dir.mktmpdir do |tmpdir|
      path = File.join(tmpdir, "config.yaml")
      File.write(path, <<~YAML)
        proxy-groups:
          - name: Apple
            type: select
          - name: OnlyInConfig
            type: fallback
      YAML

      client = OpenclashRulesStudio::MihomoClient.new(path)
      live = [{ "name" => "Apple", "type" => "Selector", "now" => "DIRECT", "alive" => true }]
      client.stub(:controller_groups, live) do
        groups, known = client.groups_result
        assert known
        assert_equal %w[Apple OnlyInConfig], groups.map { |g| g["name"] }
        assert_equal "DIRECT", groups.first["now"]
      end
    end
  end
end

class ControllerUrlLoopbackTest < Minitest::Test
  def test_remote_controller_is_rejected
    assert_nil OpenclashRulesStudio::ControllerConfig.controller_url("evil.example:9090")
    assert_nil OpenclashRulesStudio::ControllerConfig.controller_url("user@evil.example:9090")
    assert_nil OpenclashRulesStudio::ControllerConfig.controller_url("169.254.169.254:80")
    assert_equal "http://127.0.0.1:9090",
                 OpenclashRulesStudio::ControllerConfig.controller_url("0.0.0.0:9090")
    assert_equal "http://127.0.0.1:9091",
                 OpenclashRulesStudio::ControllerConfig.controller_url("[::1]:9091")
  end

  def test_invalid_loopback_octets_are_rejected
    assert_nil OpenclashRulesStudio::ControllerConfig.controller_url("127.999.999.999:9090")
    assert_nil OpenclashRulesStudio::ControllerConfig.controller_url("127.0.0.256:9090")
    assert_equal "http://127.0.0.1:9090",
                 OpenclashRulesStudio::ControllerConfig.controller_url("127.0.0.2:9090")
  end

  def test_missing_endpoint_yields_no_url_and_no_token
    Dir.mktmpdir do |tmpdir|
      path = File.join(tmpdir, "config.yaml")
      File.write(path, "secret: s3cret\nrules:\n  - MATCH,DIRECT\n")

      config = OpenclashRulesStudio::ControllerConfig.load(path)

      assert_nil config["url"]
      assert_equal "", config["token"]
    end
  end
end


class UciMainSectionTest < Minitest::Test
  def test_only_main_openclash_section_and_unquoted_values
    Dir.mktmpdir do |tmpdir|
      path = File.join(tmpdir, "openclash")
      File.write(path, <<~UCI)
        config config_subscribe 'sub'
            option dashboard_password 'wrong-secret'
            option cn_port '1111'
            option config_path '/wrong.yaml'

        config openclash 'config'
            option dashboard_password right-secret
            option cn_port 9097
            option config_path /etc/openclash/config/clash.yaml

        config dns_servers 'dns'
            option dashboard_password 'also-wrong'
            option config_path '/also-wrong.yaml'
      UCI

      values = OpenclashRulesStudio::ControllerConfig.uci_values(path)
      assert_equal "right-secret", values["dashboard_password"]
      assert_equal "9097", values["cn_port"]
      assert_equal "/etc/openclash/config/clash.yaml", values["config_path"]
    end
  end

  def test_config_paths_uses_main_section_config_path
    Dir.mktmpdir do |tmpdir|
      runtime = File.join(tmpdir, "clash.yaml")
      fallback = File.join(tmpdir, "config.yaml")
      wrong = File.join(tmpdir, "wrong.yaml")
      [runtime, fallback, wrong].each { |file| File.write(file, "rules: []\n") }
      uci = File.join(tmpdir, "openclash")
      File.write(uci, <<~UCI)
        config other 'x'
            option config_path '#{wrong}'
        config openclash 'config'
            option config_path #{runtime}
      UCI

      client = OpenclashRulesStudio::MihomoClient.new(fallback, nil, uci_path: uci)
      assert_equal [runtime, fallback], client.config_paths
    end
  end
end

class ProxyCandidatesTest < Minitest::Test
  def test_discovers_uci_proxy_ports_main_section_only
    Dir.mktmpdir do |tmpdir|
      uci = File.join(tmpdir, "openclash")
      File.write(uci, <<~UCI)
        config other 'x'
            option mixed_port '1111'

        config openclash 'config'
            option mixed_port '7893'
            option http_port '7890'
            option socks_port '7891'
      UCI

      candidates = OpenclashRulesStudio::ControllerConfig.proxy_candidates(uci_path: uci)
      assert_equal [["http", 7893], ["http", 7890], ["socks5h", 7891]], candidates
    end
  end

  def test_runtime_config_fallback_and_invalid_ports_skipped
    Dir.mktmpdir do |tmpdir|
      runtime = File.join(tmpdir, "clash.yaml")
      File.write(runtime, <<~YAML)
        mixed-port: 0
        port: 17890
        socks-port: 99999
        rules:
          - MATCH,DIRECT
      YAML

      candidates = OpenclashRulesStudio::ControllerConfig.proxy_candidates(
        uci_path: File.join(tmpdir, "missing"), config_paths: [runtime]
      )
      assert_equal [["http", 17_890]], candidates
    end
  end

  def test_no_proxy_configured_returns_empty
    Dir.mktmpdir do |tmpdir|
      uci = File.join(tmpdir, "openclash")
      File.write(uci, "config openclash 'config'\n    option mixed_port 'abc'\n")
      assert_equal [], OpenclashRulesStudio::ControllerConfig.proxy_candidates(uci_path: uci)
    end
  end
end

class RefreshRuleProviderTest < Minitest::Test
  Response = Struct.new(:code, :body)

  def stubbed_client(response)
    client = OpenclashRulesStudio::MihomoClient.new("/nonexistent/config.yaml")
    captured = {}
    client.define_singleton_method(:request) do |request, read_timeout: 3|
      captured[:request] = request
      captured[:read_timeout] = read_timeout
      raise response if response.is_a?(Exception)

      response
    end
    [client, captured]
  end

  def test_refresh_puts_escaped_name_with_longer_timeout
    client, captured = stubbed_client(Response.new("204", ""))
    result = client.refresh_rule_provider("My List/甲?x=1")

    assert_equal true, result["ok"]
    assert_equal "My List/甲?x=1", result["name"]
    assert_equal 204, result["status"]
    request = captured[:request]
    assert_kind_of Net::HTTP::Put, request
    assert_equal "/providers/rules/My%20List%2F%E7%94%B2%3Fx%3D1", request.path
    assert_equal 30, captured[:read_timeout]
  end

  # M-B2: "." / ".." must not survive as bare dot segments --
  # dot-segment removal would collapse the refresh URL onto a
  # different controller endpoint. Dotted names stay readable.
  def test_refresh_encodes_dot_segment_names
    { "." => "/providers/rules/%2E",
      ".." => "/providers/rules/%2E%2E",
      "..." => "/providers/rules/...",
      "my.list" => "/providers/rules/my.list",
      ".hidden" => "/providers/rules/.hidden" }.each do |name, path|
      client, captured = stubbed_client(Response.new("204", ""))
      result = client.refresh_rule_provider(name)
      assert_equal true, result["ok"], name
      assert_equal path, captured[:request].path, name
    end
    assert_equal "%2E", OpenclashRulesStudio::Runtime.encode_path_segment(".")
    assert_equal "%2E%2E",
                 OpenclashRulesStudio::Runtime.encode_path_segment("..")
  end

  def test_refresh_error_codes
    {
      nil => "controller_unavailable",
      Response.new("0", "") => "controller_unavailable",
      Response.new("404", '{"message":"provider not found"}') => "provider_not_found",
      Response.new("401", "") => "controller_unauthorized",
      Response.new("403", "") => "controller_unauthorized",
      Response.new("500", '{"message":"fetch failed"}') => "provider_refresh_failed",
      Errno::ECONNREFUSED.new => "controller_unavailable"
    }.each do |response, code|
      client, _captured = stubbed_client(response)
      result = client.refresh_rule_provider("SyntheticList")
      assert_equal false, result["ok"], code
      assert_equal code, result["code"]
      refute_empty result["message"]
    end
  end

  def test_refresh_surfaces_controller_message_capped
    client, _captured = stubbed_client(
      Response.new("500", JSON.generate("message" => "x" * 500))
    )
    result = client.refresh_rule_provider("SyntheticList")

    assert_includes result["message"], "HTTP 500"
    assert_operator result["message"].length, :<, 260
  end

  # End to end over a real socket: loopback endpoint and secret
  # come from the config file, exactly like controller_groups.
  def test_refresh_over_real_socket_sends_secret
    require "socket"
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    request_text = nil
    thread = Thread.new do
      socket = server.accept
      request_text = +""
      while (line = socket.gets) && line != "\r\n"
        request_text << line
      end
      socket.write("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n")
      socket.close
    end
    begin
      Dir.mktmpdir do |tmpdir|
        path = File.join(tmpdir, "config.yaml")
        File.write(path, <<~YAML)
          external-controller: 127.0.0.1:#{port}
          secret: synthetic-secret
          rules:
            - MATCH,DIRECT
        YAML
        client = OpenclashRulesStudio::MihomoClient.new(
          path, nil, uci_path: File.join(tmpdir, "missing-uci")
        )
        result = client.refresh_rule_provider("SyntheticList")

        assert_equal true, result["ok"]
        assert_equal 204, result["status"]
      end
      thread.join(5)
      assert_includes request_text, "PUT /providers/rules/SyntheticList HTTP/"
      assert_includes request_text, "Authorization: Bearer synthetic-secret"
    ensure
      server.close
    end
  end
end
