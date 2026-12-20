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
