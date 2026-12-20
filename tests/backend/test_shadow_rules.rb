require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/shadow_rules"

class ShadowRulesTest < Minitest::Test
  def analyze(rules, unmanaged = nil)
    OpenclashRulesStudio::ShadowRules.analyze(rules, unmanaged)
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
    assert_equal %i[code index message shadowed_by shadowed_by_unmanaged],
                 warnings.first.keys.sort
    assert_equal [false], warnings.map { |w| w[:shadowed_by_unmanaged] }.uniq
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

  # PASS/PASS-RULE: Mihomo skips the rule and keeps matching, so it
  # must never shadow a later rule -- not as a suffix, not as an
  # exact duplicate, and not even as MATCH,PASS.
  def test_pass_targets_do_not_shadow
    assert_equal [], pairs([
      rule("DOMAIN-SUFFIX", "example.com", "PASS"),
      rule("DOMAIN", "www.example.com", "Proxy"),
      rule("DOMAIN-SUFFIX", "sub.example.com", "Proxy")
    ])
    assert_equal [], pairs([
      rule("DOMAIN", "example.com", "PASS-RULE"),
      rule("DOMAIN", "example.com", "Proxy")
    ])
    assert_equal [], pairs([
      rule("MATCH", "PASS"),
      rule("DOMAIN", "example.com", "Proxy")
    ])
    assert_equal [], pairs([
      { "type" => "MATCH", "payload" => "", "target" => "PASS",
        "enabled" => true, "options" => [] },
      rule("DOMAIN", "example.com", "Proxy")
    ])
    assert_equal [], pairs([
      rule("IP-CIDR", "192.0.2.0/24", "PASS"),
      rule("IP-CIDR", "192.0.2.128/25", "Proxy")
    ])
    # A later terminating cover still shadows, and a PASS-target
    # rule covered by an earlier terminating rule is itself dead.
    assert_equal [[2, 1]], pairs([
      rule("DOMAIN-SUFFIX", "example.com", "PASS"),
      rule("DOMAIN-SUFFIX", "example.com", "DIRECT"),
      rule("DOMAIN", "www.example.com", "Proxy")
    ])
    assert_equal [[1, 0]], pairs([
      rule("DOMAIN-SUFFIX", "example.com", "DIRECT"),
      rule("DOMAIN", "www.example.com", "PASS")
    ])
  end

  # Options are honoured for every cover kind: an earlier restricted
  # rule does not shadow a later unrestricted one, and unknown
  # options on either side suppress the warning.
  def test_options_prevent_false_positives_beyond_cidr
    # Earlier no-resolve suffix vs later plain DOMAIN.
    assert_equal [], pairs([
      rule("DOMAIN-SUFFIX", "example.com", "DIRECT", ["no-resolve"]),
      rule("DOMAIN", "www.example.com", "Proxy")
    ])
    # Optionless earlier, later only adds the no-resolve restriction.
    assert_equal [[1, 0]], pairs([
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN", "www.example.com", "Proxy", ["no-resolve"])
    ])
    # Identical options cover; differing unknown options do not.
    assert_equal [[1, 0]], pairs([
      rule("DOMAIN", "example.com", "DIRECT", ["src"]),
      rule("DOMAIN", "example.com", "Proxy", ["src"])
    ])
    assert_equal [], pairs([
      rule("DOMAIN", "example.com", "DIRECT", ["src"]),
      rule("DOMAIN", "example.com", "Proxy")
    ])
    assert_equal [], pairs([
      rule("DOMAIN", "example.com"),
      rule("DOMAIN", "example.com", "Proxy", ["src"])
    ])
    assert_equal [], pairs([
      rule("DOMAIN-KEYWORD", "track", "DIRECT", ["no-resolve"]),
      rule("DOMAIN-KEYWORD", "tracker", "Proxy")
    ])
    assert_equal [], pairs([
      rule("RULE-SET", "ads", "DIRECT", ["no-resolve"]),
      rule("RULE-SET", "ads", "Proxy")
    ])
  end

  def test_process_name_case_and_src_cidr_masking_duplicates
    assert_equal [[1, 0]], pairs([
      rule("PROCESS-NAME", "Curl", "DIRECT"),
      rule("PROCESS-NAME", "curl", "Proxy")
    ])
    assert_equal [[1, 0]], pairs([
      rule("SRC-IP-CIDR", "192.0.2.1/24", "DIRECT"),
      rule("SRC-IP-CIDR", "192.0.2.0/24", "Proxy")
    ])
  end

  # Unmanaged lines participate as covering rules in rendered order:
  # managed rules after an unmanaged MATCH warn, with
  # shadowed_by nil + shadowed_by_unmanaged true.
  def test_unmanaged_match_shadows_later_managed_rules
    rules = [
      rule("DOMAIN", "before.example.com"),
      rule("DOMAIN", "after.example.com", "Proxy"),
      rule("DOMAIN-SUFFIX", "later.example.org", "Proxy")
    ]
    unmanaged = [{
      "slot" => 1,
      "after_id" => rules[0]["id"],
      "before_id" => rules[1]["id"],
      "line" => "    - MATCH,Proxy"
    }]
    warnings = analyze(rules, unmanaged)
    assert_equal [[1, nil], [2, nil]],
                 warnings.map { |w| [w[:index], w[:shadowed_by]] }
    assert_equal [true, true],
                 warnings.map { |w| w[:shadowed_by_unmanaged] }
    assert_includes warnings.first[:message], "unmanaged"
  end

  def test_unmanaged_suffix_and_slot_fallback
    rules = [rule("DOMAIN", "www.example.com", "Proxy")]
    # Old drafts carry only a slot; slot 0 puts the line first.
    warnings = analyze(rules, [{
      "slot" => 0, "line" => "    - DOMAIN-SUFFIX,example.com,DIRECT"
    }])
    assert_equal [[0, nil]],
                 warnings.map { |w| [w[:index], w[:shadowed_by]] }
    # A trailing unmanaged MATCH (before_id nil) stays last, so the
    # managed rule before it is reachable.
    assert_equal [], analyze(rules, [{
      "slot" => 1, "after_id" => rules[0]["id"], "before_id" => nil,
      "line" => "    - MATCH,Proxy"
    }]).map { |w| w[:index] }
    # Legacy bare-string lines render after all managed rules.
    assert_equal [], analyze(rules, ["    - MATCH,Proxy"])
  end

  def test_unmanaged_comments_disabled_logical_and_pass_do_not_cover
    rules = [rule("DOMAIN", "www.example.com", "Proxy")]
    [
      "    # - MATCH,Proxy",
      "    # rules-studio-disabled: MATCH,Proxy",
      "",
      "    - AND,((DOMAIN,example.com)),Proxy",
      "    - MATCH,PASS",
      "    - DOMAIN-SUFFIX,example.com,PASS",
      "    - GEOIP,CN,Proxy"
    ].each do |line|
      warnings = analyze(rules, [{"slot" => 0, "line" => line}])
      assert_equal [], warnings, "expected no warning for #{line.inspect}"
    end
    # Quoted whole-scalar unmanaged line still parses.
    warnings = analyze(rules, [{
      "slot" => 0, "line" => "    - 'DOMAIN-SUFFIX,example.com,DIRECT'"
    }])
    assert_equal [0], warnings.map { |w| w[:index] }
  end

  def test_managed_cover_wins_when_earlier_than_unmanaged
    rules = [
      rule("DOMAIN-SUFFIX", "example.com"),
      rule("DOMAIN", "www.example.com", "Proxy")
    ]
    warnings = analyze(rules, [{
      "slot" => 2, "after_id" => rules[1]["id"], "before_id" => nil,
      "line" => "    - MATCH,Proxy"
    }])
    assert_equal [[1, 0]],
                 warnings.map { |w| [w[:index], w[:shadowed_by]] }
    assert_equal [false], warnings.map { |w| w[:shadowed_by_unmanaged] }
  end

  # 20k long-domain rules (suffixes, domains and varied-length
  # keywords near the 253-char cap) must not take seconds: suffixes
  # are trie-indexed and keyword probing is budgeted.
  def test_20k_long_domain_rules_stay_fast
    long_domain = lambda do |i|
      (["host#{i}"] + Array.new(28) { |j| "label#{(i + j) % 97}" } +
        ["example", "test"]).join(".")
    end
    rules = []
    7_000.times { |i| rules << rule("DOMAIN-SUFFIX", long_domain.call(i)) }
    7_000.times { |i| rules << rule("DOMAIN", long_domain.call(i + 7_000)) }
    6_000.times do |i|
      rules << rule("DOMAIN-KEYWORD", "keyword#{i}-" + "x" * (i % 230))
    end
    rules << rule("DOMAIN", "www.#{long_domain.call(0)}", "Proxy")

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    warnings = analyze(rules)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal [[20_000, 0]],
                 warnings.map { |w| [w[:index], w[:shadowed_by]] }
    assert_operator elapsed, :<, 2.0,
                    "20k long-domain rules took #{elapsed.round(3)}s"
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
