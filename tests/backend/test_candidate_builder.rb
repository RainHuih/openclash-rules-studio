require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/candidate_builder"

class CandidateBuilderTest < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("candidate-builder")
    @base_path = File.join(@tmpdir, "config.yaml")
    File.write(@base_path, <<~YAML)
      mixed-port: 7890
      proxies: []
      proxy-groups:
        - name: DIRECT-GROUP
          type: select
          proxies:
            - DIRECT
      rules:
        - MATCH,DIRECT
      dns:
        enable: true
        fake-ip-filter:
          - "*.lan"
      rule-providers: {}
    YAML
    @builder = OpenclashRulesStudio::CandidateBuilder.new(@base_path, @tmpdir)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir)
  end

  def test_builds_a_merged_candidate_before_production_apply
    path = @builder.build(
      <<~YAML,
        rule-providers:
          ExampleService:
            type: http
            behavior: classical
            format: yaml
            url: https://example.com/ExampleService.yaml
            path: ./rule_provider/ExampleService.yaml
            interval: 86400
        rules:
          - DOMAIN,service.example.com,DIRECT-GROUP
      YAML
      "*.lan\n*.local\n"
    )

    config = YAML.safe_load(File.read(path))
    assert config.fetch("rule-providers", {}).key?("ExampleService")
    assert_includes config["rules"], "DOMAIN,service.example.com,DIRECT-GROUP"
    assert_equal ["*.lan", "*.local"], config.dig("dns", "fake-ip-filter")
  ensure
    FileUtils.rm_f(path) if path
  end

  def test_deleted_provider_and_rule_do_not_survive_in_candidate
    File.write(@base_path, <<~YAML)
      mixed-port: 7890
      proxies: []
      proxy-groups:
        - name: DIRECT-GROUP
          type: select
          proxies: [DIRECT]
      rule-providers:
        Old:
          type: http
          behavior: classical
          format: yaml
          url: https://example.com/Old.yaml
          path: ./rule_provider/Old.yaml
          interval: 86400
      rules:
        - RULE-SET,Old,DIRECT-GROUP
        - MATCH,DIRECT
      dns:
        enable: true
        fake-ip-filter:
          - "*.lan"
          - custom.example.com
    YAML
    path = @builder.build(
      "rule-providers: {}\nrules:\n  - DOMAIN,example.com,DIRECT-GROUP\n",
      "other.example.com\n",
      previous_rules_text: "rule-providers:\n  Old:\n    type: http\nrules:\n  - RULE-SET,Old,DIRECT-GROUP\n",
      previous_filters_text: "custom.example.com\n"
    )

    config = YAML.safe_load(File.read(path))
    refute config.fetch("rule-providers", {}).key?("Old"),
           "deleted provider must not be masked by the running config"
    refute_includes config["rules"], "RULE-SET,Old,DIRECT-GROUP"
    assert_includes config["rules"], "DOMAIN,example.com,DIRECT-GROUP"
    assert_equal ["*.lan", "other.example.com"], config.dig("dns", "fake-ip-filter"),
                 "custom filters merge with generated defaults; deleted ones are removed"
  ensure
    FileUtils.rm_f(path) if path
  end

  def test_base_config_with_yaml_anchors_is_accepted
    File.write(@base_path, <<~YAML)
      mixed-port: 7890
      proxies: []
      proxy-groups: &groups
        - name: DIRECT-GROUP
          type: select
          proxies: [DIRECT]
      other-groups: *groups
      rules:
        - MATCH,DIRECT
      dns:
        enable: true
        fake-ip-filter: ["*.lan"]
      rule-providers: {}
    YAML
    path = @builder.build(
      "rule-providers: {}\nrules:\n  - DOMAIN,example.com,DIRECT-GROUP\n",
      "*.lan\n"
    )

    config = YAML.safe_load(File.read(path), aliases: true)
    assert_includes config["rules"], "DOMAIN,example.com,DIRECT-GROUP"
  ensure
    FileUtils.rm_f(path) if path
  end

  def test_rejects_invalid_candidate_yaml_before_returning_a_path
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build("rule-providers:\nrules:\n    - MATCH,DIRECT\ninvalid: [\n", "")
    end
  end

  def test_normalizes_unprefixed_ip_rules_like_openclash
    path = @builder.build(
      <<~YAML,
        rule-providers: {}
        rules:
          - SRC-IP-CIDR,10.0.0.5,DIRECT-GROUP
          - SRC-IP-CIDR,::fef4:54c8,DIRECT
      YAML
      ""
    )

    config = YAML.safe_load(File.read(path))
    assert_includes config["rules"], "SRC-IP-CIDR,10.0.0.5/32,DIRECT-GROUP"
    assert_includes config["rules"], "SRC-IP-CIDR,::fef4:54c8/128,DIRECT"
  ensure
    FileUtils.rm_f(path) if path
  end

  # 16: unquoted dates/timestamps anywhere (base, custom provider extra,
  # previous) must not fail the build with Psych::DisallowedClass.
  def test_unquoted_dates_in_configs_do_not_fail_build
    File.write(@base_path, <<~YAML)
      mixed-port: 7890
      generated-at: 2024-01-01T10:00:00Z
      rules:
        - MATCH,DIRECT
      dns:
        fake-ip-filter: ["*.lan"]
      rule-providers: {}
    YAML
    path = @builder.build(
      <<~YAML,
        rule-providers:
          P:
            type: http
            behavior: classical
            url: https://example.com/p.yaml
            custom-date: 2024-01-01
        rules:
          - RULE-SET,P,DIRECT
      YAML
      "*.lan\n",
      previous_rules_text: "rule-providers:\n  Old:\n    custom-date: 2023-12-31\nrules: []\n"
    )

    config = YAML.safe_load(File.read(path))
    assert_equal "2024-01-01", config.dig("rule-providers", "P", "custom-date")
    assert_includes config["generated-at"], "2024-01-01"
  ensure
    FileUtils.rm_f(path) if path
  end

  # 13: a single-quoted rule scalar carrying " #"/": " survives as the
  # exact rule string; an unquoted mapping-shaped rule fails clearly.
  def test_quoted_rule_scalar_survives_and_mapping_rule_is_rejected
    path = @builder.build(
      "rule-providers: {}\nrules:\n    - 'DOMAIN,a # b: c,DIRECT'\n",
      ""
    )
    config = YAML.safe_load(File.read(path))
    assert_includes config["rules"], "DOMAIN,a # b: c,DIRECT"
    FileUtils.rm_f(path)
    path = nil

    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build(
        "rule-providers: {}\nrules:\n    - DOMAIN,a: b,DIRECT\n", ""
      )
    end
  ensure
    FileUtils.rm_f(path) if path
  end

  # 16: a non-mapping provider value is merged verbatim, not crashed on
  # (the validator blocks apply for it upstream).
  def test_non_mapping_provider_does_not_crash_build
    path = @builder.build(
      "rule-providers:\n  P: justastring\nrules:\n  - MATCH,DIRECT\n",
      ""
    )

    config = YAML.safe_load(File.read(path))
    assert_equal "justastring", config.dig("rule-providers", "P")
  ensure
    FileUtils.rm_f(path) if path
  end

  def test_yaml11_plain_bool_provider_names_do_not_merge_in_candidate
    path = @builder.build(
      <<~YAML,
        rule-providers:
          yes:
            type: http
            behavior: classical
            url: https://example.com/yes.yaml
            proxy: on
          on:
            type: http
            behavior: classical
            url: https://example.com/on.yaml
          true:
            type: http
            behavior: classical
            url: https://example.com/true.yaml
        rules:
          - RULE-SET,yes,DIRECT
          - RULE-SET,on,DIRECT
      YAML
      ""
    )

    config = OpenclashRulesStudio::FileEditor.load_yaml(File.read(path))
    providers = config.fetch("rule-providers")
    assert_equal %w[on true yes], providers.keys.sort
    assert_equal "on", providers.dig("yes", "proxy")
  ensure
    FileUtils.rm_f(path) if path
  end

  # B13: a dangling alias in any input (custom, base, previous) is a
  # structured rejection, never a candidate that lets apply write a
  # broken file.
  def test_dangling_alias_is_rejected_in_custom_base_and_previous
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build(
        "rule-providers: {}\nrules:\n  - MATCH,DIRECT\nother: *missing\n", ""
      )
    end

    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build(
        "rule-providers: {}\nrules:\n  - MATCH,DIRECT\n", "",
        previous_rules_text: "rule-providers: {}\nrules: []\nother: *missing\n"
      )
    end

    File.write(@base_path, "rules: []\nother: *missing\n")
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build("rule-providers: {}\nrules:\n  - MATCH,DIRECT\n", "")
    end
  end

  # B11: duplicate keys (a second rules: header would make the UI
  # rules vanish from the candidate) and extra documents are
  # rejected instead of last-one-wins / first-document-only.
  def test_duplicate_keys_and_multi_document_candidate_are_rejected
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build(
        "rule-providers: {}\nrules:\n  - DOMAIN,ui.example.com,DIRECT\n" \
        "rules:\n  - DOMAIN,second.example.com,DIRECT\n", ""
      )
    end

    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build(
        "rule-providers: {}\nrules:\n  - MATCH,DIRECT\n---\nother: doc2\n", ""
      )
    end

    File.write(@base_path, "rules: []\n---\nother: doc2\n")
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build("rule-providers: {}\nrules:\n  - MATCH,DIRECT\n", "")
    end
  end

  # B14: nested-alias expansion is rejected on a pre-expansion
  # budget, quickly and before any candidate file is written; deep
  # nesting is a structured error, not SystemStackError.
  def test_nested_alias_expansion_is_rejected_before_dump
    lines = ['a: &a ["x","x","x","x","x","x","x","x","x"]']
    previous = "a"
    ("b".."i").each do |key|
      lines << "#{key}: &#{key} [#{Array.new(9) { "*#{previous}" }.join(",")}]"
      previous = key
    end
    bomb = "rule-providers:\n  P:\n    type: http\n" \
           "    behavior: classical\n    url: https://example.com/p.yaml\n" \
           "    custom-bomb:\n" +
           lines.map { |line| "      #{line}" }.join("\n") +
           "\nrules:\n  - MATCH,DIRECT\n"
    before = Dir.children(@tmpdir).sort

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build(bomb, "")
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 5
    assert_equal before, Dir.children(@tmpdir).sort
  end

  def test_deeply_nested_candidate_yaml_is_rejected
    File.write(@base_path, "x: #{"[" * 5000}#{"]" * 5000}\nrules: []\n")
    assert_raises(OpenclashRulesStudio::CandidateBuilder::InvalidCandidate) do
      @builder.build("rule-providers: {}\nrules:\n  - MATCH,DIRECT\n", "")
    end
  end

  # B15: numeric provider names keep their spelling in the
  # candidate, and interval resolves as yaml.v3 (0777 octal).
  def test_numeric_provider_keys_do_not_merge_in_candidate
    path = @builder.build(
      <<~YAML,
        rule-providers:
          0777:
            type: http
            behavior: classical
            url: https://example.com/a.yaml
            interval: 0777
          511:
            type: http
            behavior: classical
            url: https://example.com/b.yaml
        rules:
          - MATCH,DIRECT
      YAML
      ""
    )

    config = OpenclashRulesStudio::FileEditor.load_yaml(File.read(path))
    providers = config.fetch("rule-providers")
    assert_equal %w[0777 511], providers.keys.sort
    assert_equal 511, providers.dig("0777", "interval")
  ensure
    FileUtils.rm_f(path) if path
  end
end
