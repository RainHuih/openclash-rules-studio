require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/validator"

class ValidatorTest < Minitest::Test
  def setup
    @validator = OpenclashRulesStudio::Validator.new
  end

  def test_rejects_missing_policy_group_and_duplicate_provider
    draft = base_draft(
      "rules" => [rule("missing")],
      "providers" => [provider("P"), provider("P")]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_includes codes, "missing_target"
    assert_includes codes, "duplicate_provider"
  end

  def test_rejects_private_provider_url_and_unsafe_file_path
    draft = base_draft(
      "providers" => [
        provider("Private", "http", "http://127.0.0.1/rules.yaml"),
        provider("Path", "file", nil, "../../etc/passwd")
      ]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_includes codes, "private_url"
    assert_includes codes, "invalid_provider_path"
  end

  def test_rejects_duplicate_filters_and_unknown_rule_type
    draft = base_draft(
      "rules" => [rule("DIRECT", "UNKNOWN")],
      "fake_ip_filters" => [
        { "id" => "1", "value" => "+.example.com" },
        { "id" => "2", "value" => "+.example.com" }
      ]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_includes codes, "invalid_rule_type"
    assert_includes codes, "duplicate_filter"
  end

  def test_accepts_builtin_target_and_fixed_provider_paths
    draft = base_draft(
      "rules" => [rule("REJECT")],
      "providers" => [
        provider("Path", "file", nil, "/etc/openclash/rule_provider/path.yaml"),
        provider("Relative", "file", nil, "./rule_provider/relative.yaml")
      ]
    )

    assert_equal [], @validator.validate(draft, ["DIRECT"])
  end

  # The shared ProviderPath whitelist: text-format extensions
  # under either provider directory are legitimate (the UI
  # generates ./rule_provider/<name>.txt); anything outside the
  # two directories, in a subdirectory, or with another
  # extension is not.
  def test_provider_path_whitelist_extensions_and_directories
    %w[
      ./rule_provider/a.yaml ./rule_provider/a.yml ./rule_provider/a.mrs
      ./rule_provider/a.txt ./rule_provider/a.list
      ./proxy_provider/a.yaml /etc/openclash/proxy_provider/a.txt
    ].each do |path|
      draft = base_draft(
        "providers" => [provider("P", "file", nil, path)]
      )
      codes = @validator.validate(draft, ["DIRECT"]).map { |f| f["code"] }
      refute_includes codes, "invalid_provider_path", path
    end

    %w[
      ./config.yaml ./custom/a.yaml ./rule_provider/sub/a.yaml
      ./rule_provider/a.json rule_provider/a.yaml
      ./rule_provider/../config.yaml ./rule_provider/a.YAML
    ].each do |path|
      draft = base_draft(
        "providers" => [provider("P", "file", nil, path)]
      )
      codes = @validator.validate(draft, ["DIRECT"]).map { |f| f["code"] }
      assert_includes codes, "invalid_provider_path", path
    end
  end

  def test_rejects_extra_override_http_path_and_injection_fields
    draft = base_draft(
      "rules" => [
        rule("DIRECT").merge("payload" => "example.com\n    - DOMAIN,evil.example.com,DIRECT"),
        rule("DIRECT", "RULE-SET").merge("payload" => "MissingProvider")
      ],
      "providers" => [
        provider("P").merge(
          "path" => "/tmp/evil.yaml",
          "extra" => {"url" => "http://127.0.0.1:9090/version"}
        ),
        provider("../evil")
      ],
      "fake_ip_filters" => [{ "id" => "1", "value" => "*.local\nevil.example.com" }]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_includes codes, "extra_overrides_known_key"
    assert_includes codes, "invalid_provider_path"
    assert_includes codes, "invalid_payload"
    assert_includes codes, "missing_provider"
    assert_includes codes, "invalid_provider_name"
    assert_includes codes, "invalid_filter"
  end

  def test_rejects_nonstandard_and_newly_covered_private_hosts
    draft = base_draft(
      "providers" => [
        provider("A", "http", "http://2130706433/rules.yaml"),
        provider("B", "http", "http://0x7f.1/rules.yaml"),
        provider("C", "http", "http://100.64.0.1/rules.yaml"),
        provider("D", "http", "http://198.18.0.1/rules.yaml"),
        provider("E", "http", "http://[::ffff:127.0.0.1]/rules.yaml")
      ]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_equal 2, codes.count("invalid_url")
    assert_equal 3, codes.count("private_url")
  end

  def test_builtin_targets_and_unknown_groups
    draft = base_draft(
      "rules" => [rule("PASS"), rule("REJECT-DROP"), rule("SomeGroup")]
    )

    assert_equal [], @validator.validate(draft, ["SomeGroup"])
    # Controller unreachable: target existence is deferred with a warning.
    findings = @validator.validate(draft, [], groups_known: false)
    assert_equal ["controller_unavailable"], findings.map { |f| f["code"] }
    assert_equal ["warning"], findings.map { |f| f["level"] }
    codes = @validator.validate(draft, []).map { |finding| finding["code"] }
    assert_equal ["missing_target"], codes
  end

  # 13: fields rendering single-quotes (" #", ": ") are allowed, so
  # validator and renderer agree instead of truncating/rejecting.
  def test_accepts_quotable_rule_fields
    draft = base_draft(
      "rules" => [
        rule("Group: East #1").merge("payload" => "a # b: c"),
        rule("DIRECT").merge("options" => ["opt: x # y"])
      ]
    )

    assert_equal [], @validator.validate(draft, ["Group: East #1"])
  end

  # 13: a disabled rule may keep an empty target (placeholder preserved
  # at render); an enabled one may not.
  def test_disabled_rule_may_have_empty_target
    disabled = rule("").merge("enabled" => false, "options" => ["no-resolve"])
    assert_equal [], @validator.validate(base_draft("rules" => [disabled]), [])

    codes = @validator.validate(base_draft("rules" => [rule("")]), [])
                      .map { |finding| finding["code"] }
    assert_includes codes, "missing_target"
  end

  # 14: a leading comment smuggling a newline/control character is an
  # injected filter entry, not a comment.
  def test_rejects_filter_leading_newline_injection
    draft = base_draft(
      "fake_ip_filters" => [
        { "id" => "1", "value" => "*.local",
          "leading" => ["# ok\ninjected.example.com"] },
        { "id" => "2", "value" => "*.lan", "leading" => ["# fine", ""] }
      ]
    )
    findings = @validator.validate(draft, [])
    leading = findings.select { |finding| finding["path"].end_with?(".leading") }

    assert_equal ["fake_ip_filters[0].leading"], leading.map { |f| f["path"] }
    assert_equal ["invalid_filter"], leading.map { |f| f["code"] }
  end

  # 15: format defaults to yaml in Mihomo; interval 0 disables updates.
  def test_accepts_missing_format_and_zero_interval
    missing = provider("Missing")
    missing.delete("format")
    missing["interval"] = 0
    empty = provider("Empty").merge("format" => "", "interval" => "0")

    assert_equal [], @validator.validate(
      base_draft("providers" => [missing, empty]), ["DIRECT"]
    )
  end

  def test_accepts_format_case_and_interval_whitespace_like_rendering
    draft = base_draft(
      "providers" => [provider("A").merge("format" => " YAML ", "interval" => " 3600 ")]
    )

    assert_equal [], @validator.validate(draft, ["DIRECT"])
  end

  def test_still_rejects_bogus_format_and_negative_interval
    draft = base_draft(
      "providers" => [
        provider("A").merge("format" => "bogus"),
        provider("B").merge("interval" => -1)
      ]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_includes codes, "invalid_format"
    assert_includes codes, "invalid_interval"
  end

  # B7: non-finite interval/size-limit/health-check values are
  # rejected in every spelling the editor or JSON can produce:
  # Infinity used to pass `interval >= 0`.
  def test_rejects_non_finite_numeric_fields
    draft = base_draft(
      "providers" => [
        provider("A").merge("interval" => Float::INFINITY),
        provider("B").merge("interval" => ".inf"),
        provider("C").merge("interval" => "1e999"),
        provider("D").merge("interval" => Float::NAN),
        provider("E").merge("extra" => {"size-limit" => "-.inf"}),
        provider("F").merge(
          "extra" => {"health-check" => {"interval" => "1e999"}}
        ),
        provider("G").merge("extra" => {"custom" => Float::INFINITY})
      ]
    )
    findings = @validator.validate(draft, ["DIRECT"])
    paths = findings.map { |finding| finding["path"] }

    assert_equal %w[
      providers[0].interval providers[1].interval providers[2].interval
      providers[3].interval providers[4].extra.size-limit
      providers[5].extra.health-check.interval providers[6].extra.custom
    ], paths
    assert_equal %w[invalid_interval invalid_interval invalid_interval
                    invalid_interval invalid_extra invalid_extra
                    invalid_extra],
                 findings.map { |finding| finding["code"] }
  end

  # 16: a preserved non-mapping provider is flagged, not crashed on.
  def test_flags_non_mapping_provider_shape
    draft = base_draft(
      "providers" => [{ "id" => "p", "name" => "P", "extra" => {},
                        "_raw" => "justastring" }]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_equal ["invalid_provider_shape"], codes
  end

  # A _raw hybrid with known fields renders as a normal
  # provider, so validation judges its path too -- the shape
  # error alone must not exempt ./config.yaml.
  def test_flags_raw_hybrid_provider_path
    draft = base_draft(
      "providers" => [{ "id" => "p", "name" => "P", "type" => "file",
                        "behavior" => "classical", "format" => "text",
                        "path" => "./config.yaml", "extra" => {},
                        "_raw" => nil }]
    )
    codes = @validator.validate(draft, ["DIRECT"]).map { |finding| finding["code"] }

    assert_includes codes, "invalid_provider_shape"
    assert_includes codes, "invalid_provider_path"
  end

  def test_rejects_duplicate_rule_ids
    draft = base_draft(
      "rules" => [
        rule("DIRECT").merge("id" => "dup"),
        rule("DIRECT").merge("id" => "other"),
        rule("DIRECT").merge("id" => "dup"),
        rule("DIRECT").merge("id" => nil),
        rule("DIRECT").merge("id" => "")
      ]
    )
    findings = @validator.validate(draft, ["DIRECT"])
                          .select { |f| f["code"] == "duplicate_rule_id" }

    assert_equal ["rules[2].id"], findings.map { |f| f["path"] }
    assert_equal ["error"], findings.map { |f| f["level"] }
  end

  def test_rejects_private_health_check_url
    draft = base_draft(
      "providers" => [
        provider("P").merge(
          "extra" => {
            "health-check" => {
              "enable" => true, "url" => "http://127.0.0.1:9090/version"
            }
          }
        )
      ]
    )
    findings = @validator.validate(draft, ["DIRECT"])

    assert_equal ["private_url"], findings.map { |f| f["code"] }
    assert_equal ["providers[0].extra.health-check.url"],
                 findings.map { |f| f["path"] }
  end

  private

  def base_draft(overrides = {})
    {
      "rules" => [],
      "providers" => [],
      "fake_ip_filters" => []
    }.merge(overrides)
  end

  def rule(target, type = "DOMAIN")
    @rule_sequence = (@rule_sequence || 0) + 1
    {
      "id" => "r#{@rule_sequence}",
      "enabled" => true,
      "type" => type,
      "payload" => "example.com",
      "target" => target,
      "options" => []
    }
  end

  def provider(name, type = "http", url = "https://example.com/rules.yaml", path = nil)
    {
      "id" => name,
      "name" => name,
      "type" => type,
      "behavior" => "classical",
      "format" => "yaml",
      "url" => url,
      "path" => path,
      "interval" => 86400,
      "proxy" => "DIRECT",
      "extra" => {}
    }
  end
end
