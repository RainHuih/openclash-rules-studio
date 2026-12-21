require_relative "test_helper"
$LOAD_PATH.unshift File.join(
  TestPaths::PACKAGE, "root", "usr", "libexec", "openclash-rules-studio", "lib"
)
require "rule_tester"
require "tmpdir"
require "fileutils"

class RuleTesterTest < Minitest::Test
  include OpenclashRulesStudio

  RULES = <<~YAML
    rule-providers: {}
    rules:
        - DOMAIN,exact.example.com,DIRECT
        - DOMAIN-SUFFIX,example.com,Proxy
        - DOMAIN-KEYWORD,tracker,REJECT
        - DOMAIN-REGEX,^ads\\d+\\.example\\.net$,REJECT
        - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
        - IP-CIDR6,fd00::/8,DIRECT
        - DST-PORT,8443,Proxy
        - GEOIP,CN,DIRECT
        - RULE-SET,ads,REJECT
    # rules-studio-disabled: DOMAIN-SUFFIX,disabled.example.org,Proxy
        - MATCH,Fallback
  YAML

  def tester(text = RULES)
    RuleTester.from_text(text)
  end

  def test_domain_exact_beats_suffix
    result = tester.test("exact.example.com")
    assert_equal "DIRECT", result["matched"]["target"]
    assert_equal 1, result["matched"]["index"]
    assert_equal "domain", result["input"]["kind"]
    assert_equal [], result["preceding_unknowns"]
  end

  def test_domain_suffix_and_case_insensitive
    result = tester.test("WWW.Example.COM:443")
    assert_equal "Proxy", result["matched"]["target"]
    assert_equal 2, result["matched"]["index"]
    assert_equal 443, result["input"]["port"]
    assert_equal "www.example.com", result["input"]["host"]
  end

  def test_suffix_does_not_match_lookalike
    result = tester.test("notexample.com")
    assert_equal "MATCH", result["matched"]["type"]
    assert_equal "Fallback", result["matched"]["target"]
  end

  def test_keyword_and_regex
    assert_equal "REJECT", tester.test("x-tracker-y.test")["matched"]["target"]
    assert_equal "REJECT", tester.test("ads42.example.net")["matched"]["target"]
  end

  def test_ipv4_cidr_and_port_rule
    result = tester.test("10.1.2.3")
    assert_equal "IP-CIDR", result["matched"]["type"]
    assert_equal "ipv4", result["input"]["kind"]

    result = tester.test("8.8.8.8:8443")
    assert_equal "DST-PORT", result["matched"]["type"]
    assert_equal "Proxy", result["matched"]["target"]
  end

  def test_ipv6_cidr_bracketed_with_port
    result = tester.test("[fd00::1]:53")
    assert_equal "IP-CIDR6", result["matched"]["type"]
    assert_equal "ipv6", result["input"]["kind"]
    assert_equal 53, result["input"]["port"]
  end

  def test_unknowns_before_match_are_reported
    result = tester.test("unmatched.test")
    assert_equal "MATCH", result["matched"]["type"]
    reasons = result["preceding_unknowns"].map { |entry| entry["reason"] }
    assert_includes reasons, "needs GeoIP database"
    assert_includes reasons, 'rule provider "ads" is not defined'
    # IP-CIDR with no-resolve is a definite no for a domain, but
    # IP-CIDR6 without it needs DNS, so it is unknown.
    assert_includes reasons, "needs DNS resolution"
    assert_equal result["preceding_unknowns"].length,
                 result["preceding_unknown_count"]
  end

  def test_disabled_rules_are_skipped_and_counted
    result = tester.test("disabled.example.org")
    refute_equal "DOMAIN-SUFFIX", result["matched"]["type"]
    assert_equal 1, result["disabled_skipped"]
  end

  def test_no_match_without_match_rule
    result = tester.test("other.test")
    # RULES has MATCH, so use a list without it.
    text = "rules:\n    - DOMAIN,a.test,DIRECT\n"
    result = tester(text).test("b.test")
    assert_nil result["matched"]
    assert_equal 1, result["evaluated"]
    assert_equal 1, result["total_rules"]
  end

  def test_url_input_keeps_host_and_port
    result = tester.test("https://www.example.com:8443/path?q=1")
    assert_equal "www.example.com", result["input"]["host"]
    assert_equal 8443, result["input"]["port"]
  end

  def test_invalid_inputs_raise_readable_errors
    ["", "  ", "exa mple.com", "999.1.1.1", "example.com:0",
     "example.com:99999", "example.com:abc", "-bad-.com", "a..b"].each do |bad|
      assert_raises(RuleTester::InvalidInput, bad.inspect) { tester.test(bad) }
    end
  end

  def test_quoted_rule_and_note_round_trip
    text = <<~YAML
      rules:
          - 'DOMAIN-SUFFIX,quoted.example.com,Proxy' # my note
          - MATCH,DIRECT
    YAML
    result = tester(text).test("a.quoted.example.com")
    assert_equal "Proxy", result["matched"]["target"]
    assert_equal "DOMAIN-SUFFIX,quoted.example.com,Proxy",
                 result["matched"]["text"]
  end
  # --- RULE-SET local evaluation -----------------------------------

  def with_provider_files(files)
    Dir.mktmpdir do |root|
      dir = File.join(root, "rule_provider")
      FileUtils.mkdir_p(dir)
      files.each { |name, content| File.write(File.join(dir, name), content) }
      yield root
    end
  end

  def ruleset_tester(providers, root, extra_rules: "")
    text = <<~YAML
      rules:
          - RULE-SET,ads,REJECT
      #{extra_rules}    - MATCH,Fallback
    YAML
    RuleTester.from_text(text, providers: providers, file_root: root)
  end

  def test_ruleset_domain_yaml_suffix_exact_and_subdomain_only
    with_provider_files(
      "ads.yaml" => "payload:\n  - '+.ads.example.com'\n  - exact.example.net\n  - .sub.example.org\n"
    ) do |root|
      providers = [{"name" => "ads", "type" => "http", "behavior" => "domain",
                    "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml"}]
      tester = ruleset_tester(providers, root)

      result = tester.test("www.ads.example.com")
      assert_equal "REJECT", result["matched"]["target"]
      assert_equal "ads", result["matched"]["provider"]
      assert_equal "+.ads.example.com", result["matched"]["provider_entry"]
      assert_equal [], result["preceding_unknowns"]

      assert_equal "REJECT", tester.test("ads.example.com")["matched"]["target"]
      assert_equal "REJECT", tester.test("exact.example.net")["matched"]["target"]
      assert_equal "Fallback", tester.test("www.exact.example.net")["matched"]["target"]
      assert_equal "REJECT", tester.test("a.sub.example.org")["matched"]["target"]
      assert_equal "Fallback", tester.test("sub.example.org")["matched"]["target"]
    end
  end

  def test_ruleset_domain_text_default_path
    with_provider_files("ads.list" => "# comment\n\n+.tracker.example.com\n") do |root|
      providers = [{"name" => "ads", "type" => "http", "behavior" => "domain",
                    "format" => "text"}]
      result = ruleset_tester(providers, root).test("x.tracker.example.com")
      assert_equal "REJECT", result["matched"]["target"]
      assert_equal "+.tracker.example.com", result["matched"]["provider_entry"]
    end
  end

  def test_ruleset_ipcidr_and_domain_input
    with_provider_files(
      "ads.yaml" => "payload:\n  - 10.0.0.0/8\n  - fd00::/8\n"
    ) do |root|
      providers = [{"name" => "ads", "type" => "file", "behavior" => "ipcidr",
                    "path" => "/etc/openclash/rule_provider/ads.yaml"}]
      tester = ruleset_tester(providers, root)
      result = tester.test("10.2.3.4")
      assert_equal "REJECT", result["matched"]["target"]
      assert_equal "10.0.0.0/8", result["matched"]["provider_entry"]
      assert_equal "REJECT", tester.test("fd00::9")["matched"]["target"]
      assert_equal "Fallback", tester.test("8.8.8.8")["matched"]["target"]

      result = tester.test("www.example.com")
      assert_equal "Fallback", result["matched"]["target"]
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "needs DNS resolution"
    end
  end

  def test_ruleset_ipcidr_no_resolve_is_definite_no_for_domain
    with_provider_files("ads.yaml" => "payload:\n  - 10.0.0.0/8\n") do |root|
      providers = [{"name" => "ads", "type" => "file", "behavior" => "ipcidr",
                    "path" => "./rule_provider/ads.yaml"}]
      text = "rules:\n    - RULE-SET,ads,REJECT,no-resolve\n    - MATCH,Fallback\n"
      result = RuleTester.from_text(text, providers: providers, file_root: root)
                         .test("www.example.com")
      assert_equal "Fallback", result["matched"]["target"]
      assert_equal [], result["preceding_unknowns"]
    end
  end

  def test_ruleset_classical_recursion_and_nested_unknown
    with_provider_files(
      "ads.list" => "DOMAIN-SUFFIX,classical.example.com\nDOMAIN-KEYWORD,banner\n"
    ) do |root|
      providers = [{"name" => "ads", "type" => "http", "behavior" => "classical",
                    "format" => "text", "path" => "./rule_provider/ads.list"}]
      tester = ruleset_tester(providers, root)
      result = tester.test("a.classical.example.com")
      assert_equal "REJECT", result["matched"]["target"]
      assert_equal "DOMAIN-SUFFIX,classical.example.com",
                   result["matched"]["provider_entry"]
      assert_equal "REJECT", tester.test("x-banner.example.net")["matched"]["target"]
      assert_equal "Fallback", tester.test("other.example.net")["matched"]["target"]
    end

    with_provider_files("ads.list" => "RULE-SET,other\n") do |root|
      providers = [{"name" => "ads", "type" => "http", "behavior" => "classical",
                    "format" => "text", "path" => "./rule_provider/ads.list"}]
      result = ruleset_tester(providers, root).test("a.example.com")
      assert_equal "Fallback", result["matched"]["target"]
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "nested RULE-SET not evaluated locally"
    end
  end

  def test_ruleset_mrs_and_missing_file_are_unknown
    with_provider_files({}) do |root|
      mrs = [{"name" => "ads", "type" => "http", "behavior" => "domain",
              "format" => "mrs", "path" => "./rule_provider/ads.mrs"}]
      result = ruleset_tester(mrs, root).test("a.example.com")
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "mrs binary provider cannot be evaluated locally"

      missing = [{"name" => "ads", "type" => "http", "behavior" => "domain",
                  "format" => "yaml", "path" => "./rule_provider/ads.yaml"}]
      result = ruleset_tester(missing, root).test("a.example.com")
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "rule provider file not found: ads.yaml"
    end
  end

  # An inline provider's block-scalar payload containing a "rules:"
  # line must not hijack the tester into treating payload text as
  # the live rules section.
  def test_block_scalar_payload_cannot_hijack_rules_section
    text = <<~YAML
      rule-providers:
        P:
          type: inline
          behavior: classical
          payload:
            - |
              rules:
                - DOMAIN,evil.example.com,REJECT
      rules:
          - DOMAIN,real.example.com,DIRECT
          - MATCH,Fallback
    YAML
    result = tester(text).test("evil.example.com")

    assert_equal "MATCH", result["matched"]["type"]
    assert_equal "Fallback", result["matched"]["target"]
    assert_equal 2, result["total_rules"]
    assert_equal "DIRECT", tester(text).test("real.example.com")["matched"]["target"]
  end

  # Aggregate DOMAIN-REGEX budget: past the shared deadline every
  # further pattern reports unknown instead of burning the
  # per-pattern timeout once per rule. Ruby >= 3.2 memoizes
  # catastrophic patterns like (a+)+b, so they no longer burn any
  # time to exhaust the budget with; shrink the aggregate budget
  # to zero to exercise the deadline/reporting path deterministically.
  def test_domain_regex_aggregate_time_budget
    skip "Regexp timeout unsupported" unless defined?(Regexp::TimeoutError)

    rules = (1..30).map { "    - DOMAIN-REGEX,(a+)+b,REJECT" }.join("\n")
    text = "rules:\n#{rules}\n    - MATCH,Fallback\n"
    original = RuleTester::MAX_REGEX_TOTAL_SECONDS
    verbose = $VERBOSE
    begin
      $VERBOSE = nil
      RuleTester.send(:remove_const, :MAX_REGEX_TOTAL_SECONDS)
      RuleTester.const_set(:MAX_REGEX_TOTAL_SECONDS, 0.0)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = tester(text).test("#{"a" * 30}.example.com")
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    ensure
      $VERBOSE = nil
      RuleTester.send(:remove_const, :MAX_REGEX_TOTAL_SECONDS)
      RuleTester.const_set(:MAX_REGEX_TOTAL_SECONDS, original)
      $VERBOSE = verbose
    end

    assert_operator elapsed, :<, 2.0
    assert_equal "Fallback", result["matched"]["target"]
    reasons = result["preceding_unknowns"].map { |u| u["reason"] }
    assert_includes reasons, "regular expression time budget exceeded"
  end

  # A symlinked provider *directory* must not escape either: the
  # allowed dir is anchored at the file root, not realpath'd
  # through the link.
  def test_ruleset_provider_dir_symlink_escape
    Dir.mktmpdir do |root|
      outside = File.join(root, "outside")
      FileUtils.mkdir_p(outside)
      File.write(File.join(outside, "ads.yaml"),
                 "payload:\n  - '+.example.com'\n")
      File.symlink(outside, File.join(root, "rule_provider"))
      providers = [{"name" => "ads", "type" => "file", "behavior" => "domain",
                    "path" => "./rule_provider/ads.yaml"}]
      result = ruleset_tester(providers, root).test("a.example.com")

      assert_equal "Fallback", result["matched"]["target"]
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "rule provider file path is not allowed"
    end
  end

  # GEOIP/IP-ASN with no-resolve can never match a domain query
  # (the core must not resolve it for the lookup): definite no,
  # not unknown. Without no-resolve they stay unknown, and an IP
  # input stays unknown either way (database still needed).
  # GEOSITE is domain-type, so no-resolve changes nothing for it:
  # always unknown (needs the GeoSite database).
  def test_geo_rules_no_resolve_domain_is_definite_no
    %w[GEOIP,CN IP-ASN,13335].each do |rule|
      text = "rules:\n    - #{rule},Proxy,no-resolve\n    - MATCH,Fallback\n"
      result = tester(text).test("www.example.com")
      assert_equal "Fallback", result["matched"]["target"], rule
      assert_equal [], result["preceding_unknowns"], rule

      text = "rules:\n    - #{rule},Proxy\n    - MATCH,Fallback\n"
      result = tester(text).test("www.example.com")
      assert_equal "Fallback", result["matched"]["target"], rule
      assert_equal 1, result["preceding_unknown_count"], rule

      text = "rules:\n    - #{rule},Proxy,no-resolve\n    - MATCH,Fallback\n"
      result = tester(text).test("192.0.2.1")
      assert_equal 1, result["preceding_unknown_count"], rule
    end
  end

  def test_geosite_no_resolve_stays_unknown
    ["GEOSITE,category,Proxy,no-resolve", "GEOSITE,category,Proxy"].each do |rule|
      text = "rules:\n    - #{rule}\n    - MATCH,Fallback\n"
      %w[www.example.com 192.0.2.1].each do |input|
        result = tester(text).test(input)
        assert_equal "Fallback", result["matched"]["target"], "#{rule} #{input}"
        assert_equal ["needs GeoSite database"],
                     result["preceding_unknowns"].map { |u| u["reason"] },
                     "#{rule} #{input}"
      end
    end
  end

  # Audit of the neighbouring types: IP-CIDR/IP-CIDR6 already
  # follow the same contract; SRC-* stay unknown under
  # no-resolve + domain because the source side is unknown
  # regardless of resolution.
  def test_ip_and_src_rules_no_resolve_audit
    %w[IP-CIDR,192.0.2.0/24 IP-CIDR6,2001:db8::/32].each do |rule|
      text = "rules:\n    - #{rule},Proxy,no-resolve\n    - MATCH,Fallback\n"
      result = tester(text).test("www.example.com")
      assert_equal [], result["preceding_unknowns"], rule

      text = "rules:\n    - #{rule},Proxy\n    - MATCH,Fallback\n"
      result = tester(text).test("www.example.com")
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "needs DNS resolution", rule
    end

    %w[SRC-IP-CIDR,192.0.2.0/24 SRC-IP-ASN,13335 SRC-PORT,1234].each do |rule|
      text = "rules:\n    - #{rule},Proxy,no-resolve\n    - MATCH,Fallback\n"
      result = tester(text).test("www.example.com")
      assert_equal "Fallback", result["matched"]["target"], rule
      assert_equal 1, result["preceding_unknown_count"], rule
    end
  end

  def test_no_resolve_option_is_case_insensitive
    text = "rules:\n    - GEOIP,CN,Proxy,No-Resolve\n    - MATCH,Fallback\n"
    result = tester(text).test("www.example.com")
    assert_equal [], result["preceding_unknowns"]
  end

  # The same contract applies inside a classical provider:
  # GEOIP,no-resolve is a definite no for a domain, while
  # GEOSITE,no-resolve stays unknown (domain-type rule).
  def test_geo_no_resolve_inside_classical_provider
    with_provider_files("ads.list" => "GEOIP,CN,no-resolve\nGEOSITE,category,no-resolve\n") do |root|
      providers = [{"name" => "ads", "type" => "http", "behavior" => "classical",
                    "format" => "text", "path" => "./rule_provider/ads.list"}]
      result = ruleset_tester(providers, root).test("www.example.com")
      assert_equal "Fallback", result["matched"]["target"]
      reasons = result["preceding_unknowns"].map { |u| u["reason"] }
      assert_equal ["needs GeoSite database"], reasons
    end
  end

  def test_ruleset_inline_provider_and_symlink_escape
    providers = [{"name" => "ads", "type" => "inline", "behavior" => "domain",
                  "payload" => ["+.inline.example.com"]}]
    result = ruleset_tester(providers, "/nonexistent").test("a.inline.example.com")
    assert_equal "REJECT", result["matched"]["target"]

    with_provider_files({}) do |root|
      outside = File.join(root, "secret.yaml")
      File.write(outside, "payload:\n  - '+.example.com'\n")
      File.symlink(outside, File.join(root, "rule_provider", "ads.yaml"))
      providers = [{"name" => "ads", "type" => "file", "behavior" => "domain",
                    "path" => "./rule_provider/ads.yaml"}]
      result = ruleset_tester(providers, root).test("a.example.com")
      assert_equal "Fallback", result["matched"]["target"]
      assert_includes result["preceding_unknowns"].map { |u| u["reason"] },
                      "rule provider file path is not allowed"
    end
  end

  # B2: the `src` option flips GEOIP/IP-ASN/IP-CIDR/IP-CIDR6 to
  # the source IP, which the tester does not have: unknown for
  # domain and IP input alike, in either option order, with or
  # without no-resolve (no-resolve cannot make it a definite no
  # for a domain -- the lookup never needed resolution).
  SRC_RULES = {
    "GEOIP,CN" => %w[www.example.com 192.0.2.1],
    "IP-ASN,13335" => %w[www.example.com 192.0.2.1],
    "IP-CIDR,192.0.2.0/24" => %w[www.example.com 192.0.2.1],
    "IP-CIDR6,2001:db8::/32" => ["www.example.com", "2001:db8::1"]
  }.freeze
  SRC_OPTION_FORMS = ["src", "src,no-resolve", "no-resolve,src", "SRC"].freeze

  def test_src_option_rules_are_unknown_for_domain_and_ip
    SRC_RULES.each do |rule, inputs|
      SRC_OPTION_FORMS.each do |options|
        text = "rules:\n    - #{rule},Proxy,#{options}\n    - MATCH,Fallback\n"
        inputs.each do |input|
          result = tester(text).test(input)
          label = "#{rule},#{options} vs #{input}"
          assert_equal "Fallback", result["matched"]["target"], label
          assert_equal ["needs source IP"],
                       result["preceding_unknowns"].map { |u| u["reason"] },
                       label
        end
      end
    end
  end

  def test_src_option_inside_classical_provider_is_unknown
    SRC_RULES.each do |rule, inputs|
      SRC_OPTION_FORMS.each do |options|
        providers = [{ "name" => "ads", "type" => "inline",
                       "behavior" => "classical",
                       "payload" => ["#{rule},#{options}"] }]
        inputs.each do |input|
          result = ruleset_tester(providers, "/nonexistent").test(input)
          label = "classical #{rule},#{options} vs #{input}"
          assert_equal "Fallback", result["matched"]["target"], label
          assert_equal ["needs source IP"],
                       result["preceding_unknowns"].map { |u| u["reason"] },
                       label
        end
      end
    end
  end

  # Without src the same rules keep their destination verdicts.
  def test_ip_rules_without_src_still_match_destination
    text = "rules:\n    - IP-CIDR,192.0.2.0/24,Proxy\n    - MATCH,Fallback\n"
    assert_equal "Proxy", tester(text).test("192.0.2.1")["matched"]["target"]
    text = "rules:\n    - IP-CIDR6,2001:db8::/32,Proxy\n    - MATCH,Fallback\n"
    assert_equal "Proxy", tester(text).test("2001:db8::1")["matched"]["target"]
  end

  # RULE-SET,...,src matrix: ipcidr/classical flip to the
  # source IP, which the tester does not have -- unknown for
  # domain and IP input, either option order, with or without
  # no-resolve (no definite no for a domain, no destination
  # match for an IP in range). Domain behavior matches on the
  # domain itself, so src stays deterministic there.
  def test_ruleset_src_option_matrix
    providers_by_behavior = {
      "domain" => [{ "name" => "ads", "type" => "inline",
                     "behavior" => "domain",
                     "payload" => ["+.example.com"] }],
      "ipcidr" => [{ "name" => "ads", "type" => "inline",
                     "behavior" => "ipcidr",
                     "payload" => ["192.0.2.0/24"] }],
      "classical" => [{ "name" => "ads", "type" => "inline",
                        "behavior" => "classical",
                        "payload" => ["DOMAIN-SUFFIX,example.com",
                                      "IP-CIDR,192.0.2.0/24"] }]
    }
    inputs = %w[www.example.com 192.0.2.1]
    %w[src src,no-resolve no-resolve,src SRC].each do |options|
      text = "rules:\n    - RULE-SET,ads,Proxy,#{options}\n" \
             "    - MATCH,Fallback\n"
      providers_by_behavior.each do |behavior, providers|
        inputs.each do |input|
          result = RuleTester.from_text(text, providers: providers,
                                        file_root: "/nonexistent")
                             .test(input)
          label = "#{behavior} #{options} vs #{input}"
          if behavior == "domain" && input == "www.example.com"
            assert_equal "Proxy", result["matched"]["target"], label
            assert_equal [], result["preceding_unknowns"], label
          elsif behavior == "domain"
            assert_equal "Fallback", result["matched"]["target"], label
            assert_equal [], result["preceding_unknowns"], label
          else
            assert_equal "Fallback", result["matched"]["target"], label
            assert_equal ["needs source IP"],
                         result["preceding_unknowns"].map { |u| u["reason"] },
                         label
          end
        end
      end
    end

    # Without src the same providers keep destination verdicts.
    text = "rules:\n    - RULE-SET,ads,Proxy\n    - MATCH,Fallback\n"
    providers_by_behavior.each do |behavior, providers|
      inputs.each do |input|
        result = RuleTester.from_text(text, providers: providers,
                                      file_root: "/nonexistent")
                           .test(input)
        label = "#{behavior} no-src vs #{input}"
        if behavior == "ipcidr" && input == "www.example.com"
          assert_equal ["needs DNS resolution"],
                       result["preceding_unknowns"].map { |u| u["reason"] },
                       label
        elsif behavior == "domain" && input == "192.0.2.1"
          assert_equal "Fallback", result["matched"]["target"], label
          assert_equal [], result["preceding_unknowns"], label
        else
          assert_equal "Proxy", result["matched"]["target"], label
        end
      end
    end
  end

  # _raw-bypass leak, tester side: a draft provider pointing
  # classical/text at ./config.yaml must not read it back.
  # Strict (draft) evaluation refuses the path outright; loose
  # (live legacy) evaluation still matches but the returned
  # entry is redacted. A whitelisted draft provider is
  # unaffected.
  def test_ruleset_strict_draft_provider_cannot_read_config
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "rule_provider"))
      File.write(File.join(root, "config.yaml"),
                 "DOMAIN,example.com # password: syntheticsecret123\n")
      File.write(File.join(root, "rule_provider", "ads.list"),
                 "DOMAIN-SUFFIX,example.com\n")
      text = "rules:\n    - RULE-SET,ads,Proxy\n    - MATCH,Fallback\n"
      evil = [{ "name" => "ads", "type" => "file",
                "behavior" => "classical", "format" => "text",
                "path" => "./config.yaml", "_raw" => nil }]

      strict = RuleTester.from_text(text, providers: evil, file_root: root,
                                    strict_providers: true)
                         .test("example.com")
      assert_equal "Fallback", strict["matched"]["target"]
      assert_equal ["rule provider file path is not allowed"],
                   strict["preceding_unknowns"].map { |u| u["reason"] }
      refute_includes JSON.generate(strict), "syntheticsecret123"

      live = RuleTester.from_text(text, providers: evil, file_root: root)
                       .test("example.com")
      assert_equal "Proxy", live["matched"]["target"]
      assert_includes live["matched"]["provider_entry"], "[REDACTED]"
      refute_includes JSON.generate(live), "syntheticsecret123"

      legit = [{ "name" => "ads", "type" => "file",
                 "behavior" => "classical", "format" => "text",
                 "path" => "./rule_provider/ads.list" }]
      result = RuleTester.from_text(text, providers: legit, file_root: root,
                                    strict_providers: true)
                         .test("www.example.com")
      assert_equal "Proxy", result["matched"]["target"]
      assert_equal "DOMAIN-SUFFIX,example.com",
                   result["matched"]["provider_entry"]
    end
  end

  # Error-path byte accounting: a file read fully and then
  # rejected (bad YAML / invalid UTF-8 / no payload list)
  # reports the bytes actually read so provider search can
  # charge its total budget.
  def test_provider_entries_error_reports_bytes_read
    Dir.mktmpdir do |root|
      dir = File.join(root, "rule_provider")
      FileUtils.mkdir_p(dir)
      cases = {
        "bad.yaml" => "payload: [unclosed\n" + ("#pad\n" * 40),
        "nopayload.yaml" => "other: #{'x' * 200}\n"
      }
      cases.each do |filename, content|
        File.write(File.join(dir, filename), content)
        provider = { "name" => "ads", "type" => "file",
                     "behavior" => "domain", "format" => "yaml",
                     "path" => "./rule_provider/#{filename}" }
        loaded = RuleTester.new([], providers: [provider], file_root: root)
                           .provider_entries("ads", strict: true,
                                             max_bytes: 1_000_000)
        assert loaded[:error], filename
        assert_equal content.bytesize, loaded[:bytes], filename
      end

      invalid = ("\xFF".b * 200)
      File.binwrite(File.join(dir, "invalid.yaml"), invalid)
      provider = { "name" => "ads", "type" => "file",
                   "behavior" => "domain", "format" => "yaml",
                   "path" => "./rule_provider/invalid.yaml" }
      loaded = RuleTester.new([], providers: [provider], file_root: root)
                         .provider_entries("ads", strict: true,
                                           max_bytes: 1_000_000)
      assert_equal "rule provider file is not valid UTF-8", loaded[:error]
      assert_equal invalid.bytesize, loaded[:bytes]
    end
  end

end
