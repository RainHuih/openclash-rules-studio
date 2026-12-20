require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/shadow_rules"

class ShadowRulesTest < Minitest::Test
  def analyze(rules)
    OpenclashRulesStudio::ShadowRules.analyze(rules)
  end

  # [[index, shadowed_by], ...] for compact assertions.
  def pairs(rules)
    analyze(rules).map { |warning| [warning[:index], warning[:shadowed_by]] }
  end

  def test_exact_duplicate_is_target_agnostic_and_shaped
    warnings = analyze([
      rule("DOMAIN", "example.com", "DIRECT"),
      rule("DOMAIN", "example.com", "Proxy"),
      rule("RULE-SET", "ads", "REJECT"),
      rule("RULE-SET", "ads", "DIRECT"),
      rule("PROCESS-NAME", "curl", "DIRECT"),
      rule("PROCESS-NAME", "curl", "Proxy"),
      rule("DST-PORT", "443", "DIRECT"),
      rule("DST-PORT", "443", "Proxy")
    ])

    assert_equal [[1, 0], [3, 2], [5, 4], [7, 6]],
                 warnings.map { |w| [w[:index], w[:shadowed_by]] }
    assert_equal %i[code index message shadowed_by],
                 warnings.first.keys.sort
    assert_equal ["shadowed_rule"], warnings.map { |w| w[:code] }.uniq
    assert_includes warnings.first[:message], "index 1"
    assert_includes warnings.first[:message], "index 0"
  end

  def test_domain_under_suffix_subdomain_and_apex
    assert_equal [[1, 0], [2, 0]], pairs([
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN", "www.example.com", "Proxy"),
      rule("DOMAIN", "example.com", "Proxy")
    ])
  end

  def test_domain_not_shadowed_by_partial_label_or_narrower_suffix
    assert_equal [], pairs([
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN", "badexample.com"),
      rule("DOMAIN", "example.com.evil.test")
    ])
    # Narrower earlier, broader later: the later rule still matches
    # the apex and other subdomains.
    assert_equal [], pairs([
      rule("DOMAIN-SUFFIX", "sub.example.com"),
      rule("DOMAIN", "example.com"),
      rule("DOMAIN", "www.example.com"),
      rule("DOMAIN-SUFFIX", "example.com")
    ])
  end

  def test_suffix_under_broader_or_equal_suffix
    assert_equal [[1, 0], [2, 0]], pairs([
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN-SUFFIX", "sub.example.com", "Proxy"),
      rule("DOMAIN-SUFFIX", "example.com", "Proxy")
    ])
    # Partial-label overlap is not containment.
    assert_equal [], pairs([
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN-SUFFIX", "badexample.com")
    ])
  end

  def test_exact_domain_does_not_shadow_suffix_or_subdomain
    assert_equal [], pairs([
      rule("DOMAIN", "example.com"),
      rule("DOMAIN-SUFFIX", "example.com")
    ])
    assert_equal [], pairs([
      rule("DOMAIN", "example.com"),
      rule("DOMAIN", "www.example.com")
    ])
  end

  def test_domain_case_trailing_dot_and_suffix_prefix_normalized
    assert_equal [[1, 0], [3, 2]], pairs([
      rule("DOMAIN-SUFFIX", ".Example.COM."),
      rule("DOMAIN", "WWW.example.com"),
      rule("DOMAIN-SUFFIX", "+.example.org"),
      rule("DOMAIN-SUFFIX", "sub.example.org")
    ])
  end

  def test_keyword_contained_in_earlier_keyword
    assert_equal [[1, 0], [2, 0]], pairs([
      rule("DOMAIN-KEYWORD", "track"),
      rule("DOMAIN-KEYWORD", "tracker", "Proxy"),
      rule("DOMAIN-KEYWORD", "TRACK", "Proxy")
    ])
  end

  def test_keyword_broader_later_or_unrelated_not_shadowed
    assert_equal [], pairs([
      rule("DOMAIN-KEYWORD", "tracker"),
      rule("DOMAIN-KEYWORD", "track"),
      rule("DOMAIN-KEYWORD", "banner")
    ])
  end

  # Cross-type keyword coverage is outside the specified list and
  # must not be inferred.
  def test_keyword_does_not_shadow_domain_or_suffix
    assert_equal [], pairs([
      rule("DOMAIN-KEYWORD", "example"),
      rule("DOMAIN", "www.example.com"),
      rule("DOMAIN-SUFFIX", "example.com")
    ])
  end

  def test_cidr4_contained_equal_and_masked
    assert_equal [[1, 0], [2, 0]], pairs([
      rule("IP-CIDR", "192.0.2.0/24"),
      rule("IP-CIDR", "192.0.2.128/25", "Proxy"),
      rule("IP-CIDR", "192.0.2.1/24", "Proxy")
    ])
    # Bare address is a host route inside the earlier network.
    assert_equal [[1, 0]], pairs([
      rule("IP-CIDR", "192.0.2.0/24"),
      rule("IP-CIDR", "192.0.2.7")
    ])
  end

  def test_cidr4_broader_later_partial_overlap_and_disjoint
    # Broader later still matches the other half; the disjoint
    # sibling half and a disjoint network are not covered either.
    assert_equal [], pairs([
      rule("IP-CIDR", "192.0.2.128/25"),
      rule("IP-CIDR", "192.0.2.0/25"),
      rule("IP-CIDR", "198.51.100.0/24")
    ])
    assert_equal [], pairs([
      rule("IP-CIDR", "192.0.2.128/25"),
      rule("IP-CIDR", "192.0.2.0/24")
    ])
  end

  def test_cidr6_contained_and_no_cross_family_coverage
    assert_equal [[1, 0]], pairs([
      rule("IP-CIDR6", "2001:db8::/32"),
      rule("IP-CIDR6", "2001:db8:1::/48", "Proxy")
    ])
    assert_equal [], pairs([
      rule("IP-CIDR", "0.0.0.0/0"),
      rule("IP-CIDR6", "2001:db8::/32")
    ])
    assert_equal [], pairs([
      rule("IP-CIDR6", "::/0"),
      rule("IP-CIDR", "192.0.2.0/24")
    ])
  end

  def test_cidr_no_resolve_option_semantics
    # Earlier no-resolve cannot shadow a later resolving rule: the
    # later rule can still match via DNS resolution.
    assert_equal [], pairs([
      rule("IP-CIDR", "192.0.2.0/24", "DIRECT", ["no-resolve"]),
      rule("IP-CIDR", "192.0.2.128/25", "Proxy")
    ])
    assert_equal [[1, 0]], pairs([
      rule("IP-CIDR", "192.0.2.0/24", "DIRECT", ["no-resolve"]),
      rule("IP-CIDR", "192.0.2.128/25", "Proxy", ["no-resolve"])
    ])
    assert_equal [[1, 0]], pairs([
      rule("IP-CIDR", "192.0.2.0/24"),
      rule("IP-CIDR", "192.0.2.128/25", "Proxy", ["no-resolve"])
    ])
  end

  def test_any_enabled_rule_after_match
    assert_equal [[2, 1], [3, 1], [4, 1]], pairs([
      rule("DOMAIN", "example.com"),
      rule("MATCH", "Proxy"),
      rule("DOMAIN", "example.org"),
      rule("MATCH", "DIRECT"),
      rule("GEOIP", "CN")
    ])
    # Target-in-target-field MATCH shape works too.
    assert_equal [[1, 0]], pairs([
      { "type" => "MATCH", "payload" => "", "target" => "Proxy",
        "enabled" => true, "options" => [] },
      rule("DOMAIN", "example.com")
    ])
  end

  def test_disabled_rules_neither_shadow_nor_are_shadowed
    assert_equal [], pairs([
      rule("DOMAIN-SUFFIX", "example.com", "DIRECT", [], false),
      rule("DOMAIN", "www.example.com")
    ])
    assert_equal [], pairs([
      rule("MATCH", "Proxy", "Proxy", [], false),
      rule("DOMAIN", "example.com")
    ])
    assert_equal [[2, 0]], pairs([
      rule("MATCH", "Proxy"),
      rule("DOMAIN", "example.com", "DIRECT", [], false),
      rule("DOMAIN", "example.org")
    ])
  end

  def test_earliest_cover_wins_over_most_specific
    # Rule 1 is itself shadowed by rule 0; rule 2 is covered by
    # both, and the earliest cover (0) is reported.
    assert_equal [[1, 0], [2, 0]], pairs([
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN-SUFFIX", "sub.example.com"),
      rule("DOMAIN", "www.sub.example.com")
    ])
    assert_equal [[1, 0], [2, 0]], pairs([
      rule("DOMAIN-KEYWORD", "ample"),
      rule("DOMAIN-KEYWORD", "example"),
      rule("DOMAIN-KEYWORD", "example-host")
    ])
  end

  def test_invalid_and_empty_payloads_do_not_cover
    assert_equal [], pairs([
      rule("DOMAIN", ""),
      rule("DOMAIN", ""),
      rule("IP-CIDR", "not-a-cidr"),
      rule("IP-CIDR", "not-a-cidr"),
      rule("IP-CIDR", "192.0.2.0/33"),
      rule("DOMAIN-KEYWORD", ""),
      rule("DOMAIN-KEYWORD", "tracker"),
      rule("DOMAIN-SUFFIX", "*.example.com"),
      rule("DOMAIN", "example.com")
    ])
  end

  def test_missing_enabled_defaults_true_and_symbol_keys
    assert_equal [[1, 0]], pairs([
      { "type" => "DOMAIN", "payload" => "example.com",
        "target" => "DIRECT" },
      { type: "DOMAIN", payload: "example.com", target: "Proxy" }
    ])
    assert_equal [], analyze(nil)
    assert_equal [], analyze([])
    assert_equal [], analyze([nil, "DOMAIN,example.com,DIRECT"])
  end

  def test_does_not_mutate_input
    rules = [
      rule("DOMAIN-SUFFIX", "Example.COM."),
      rule("DOMAIN", "www.example.com")
    ]
    snapshot = Marshal.load(Marshal.dump(rules))
    analyze(rules)
    assert_equal snapshot, rules
  end

  def test_large_indexed_lists_stay_correct
    rules = []
    2_000.times { |i| rules << rule("DOMAIN-SUFFIX", "host#{i}.example.test") }
    2_000.times do |i|
      rules << rule("IP-CIDR", "10.#{i / 256}.#{i % 256}.0/24")
    end
    rules << rule("DOMAIN", "www.host1999.example.test", "Proxy")
    rules << rule("IP-CIDR", "10.7.207.128/25", "Proxy")
    rules << rule("DOMAIN", "unrelated.example.org", "Proxy")

    assert_equal [[4_000, 1_999], [4_001, 3_999]], pairs(rules)
  end

  private

  def rule(type, payload, target = "DIRECT", options = [], enabled = true)
    {
      "id" => "#{type}-#{payload}",
      "enabled" => enabled,
      "type" => type,
      "payload" => payload,
      "target" => target,
      "options" => options
    }
  end
end
