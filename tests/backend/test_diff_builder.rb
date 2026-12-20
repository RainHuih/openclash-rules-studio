require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/diff_builder"

class DiffBuilderTest < Minitest::Test
  def setup
    @builder = OpenclashRulesStudio::DiffBuilder.new
  end

  def test_reports_added_removed_modified_and_reordered_rules
    before = rules_text(
      "DOMAIN,a.example,DIRECT",
      "DOMAIN,b.example,DIRECT",
      "DOMAIN,c.example,DIRECT",
      "DOMAIN,d.example,DIRECT",
      "DOMAIN,removed.example,DIRECT"
    )
    after = rules_text(
      "DOMAIN,a.example,DIRECT",
      "DOMAIN,changed2.example,DIRECT",
      "DOMAIN,d.example,DIRECT",
      "DOMAIN,b.example,DIRECT",
      "DOMAIN,added.example,DIRECT"
    )

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    assert_equal(
      %w[added modified removed reordered],
      diff["rules"].map { |change| change["kind"] }.uniq.sort
    )
  end

  def test_unified_diff_has_fixed_labels_and_redacts_credentials
    before = { "rules_text" => rules_text("DOMAIN,old.example,DIRECT"), "filters_text" => "" }
    after = {
      "rules_text" => rules_text("DOMAIN,https://user:secret@example.com/path?token=abc,REJECT"),
      "filters_text" => ""
    }

    unified = @builder.build(before, after)["unified"]

    assert_includes unified, "--- before"
    assert_includes unified, "+++ after"
    refute_includes unified, "secret"
    refute_includes unified, "token=abc"
  end

  def test_unified_diff_does_not_require_an_external_diff_command
    before = { "rules_text" => "one\n", "filters_text" => "" }
    after = { "rules_text" => "two\n", "filters_text" => "" }

    unified = Open3.stub(:capture2e, ->(*) { raise "external diff must not run" }) do
      @builder.build(before, after)["unified"]
    end

    assert_includes unified, "--- before"
    assert_includes unified, "-one"
    assert_includes unified, "+two"
  end

  def test_identical_files_have_no_unified_diff
    text = { "rules_text" => "one\ntwo\nthree\n", "filters_text" => "" }

    diff = @builder.build(text, text)

    assert_equal true, diff["identical"]
    assert_equal "", diff["unified"]
    assert_equal [], diff["rules"]
    assert_equal [], diff["filters"]
  end

  def test_unified_diff_contains_only_the_changed_middle_line
    before = { "rules_text" => "one\ntwo\nthree\n", "filters_text" => "" }
    after = { "rules_text" => "one\nchanged\nthree\n", "filters_text" => "" }

    unified = @builder.build(before, after)["unified"]

    assert_includes unified, "-two"
    assert_includes unified, "+changed"
    assert_includes unified, " one"
    assert_includes unified, " three"
  end

  def test_provider_lines_do_not_report_unchanged_rules_as_reordered
    before = <<~YAML
      rule-providers:
        ProviderA:
          type: file
          behavior: classical
          path: ./rule_provider/ProviderA.yaml
          format: yaml
      rules:
          - RULE-SET,ProviderA,DIRECT
    YAML
    after = <<~YAML
      rule-providers:
        ProviderA:
          type: http
          behavior: classical
          url: https://example.com/ProviderA.yaml
          path: ./rule_provider/ProviderA.yaml
          interval: 86400
          format: yaml
          proxy: DIRECT
      rules:
          - RULE-SET,ProviderA,DIRECT
    YAML

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    assert_equal [], diff["rules"]
    refute_equal "", diff["unified"]
  end

  # B6: an added header block must not leak its secrets through the
  # +/- prefixes of the unified diff.
  def test_unified_diff_redacts_added_header_block_secrets
    before = { "rules_text" => "rules:\n    - DOMAIN,a.example,DIRECT\n", "filters_text" => "" }
    after = {
      "rules_text" => "header:\n  X-Custom-Api-Key:\n  - secret-one\n" \
                      "  - secret-two\n  User-Agent: clash-meta\n" \
                      "rules:\n    - DOMAIN,a.example,DIRECT\n",
      "filters_text" => ""
    }

    unified = @builder.build(before, after)["unified"]

    refute_includes unified, "secret-one"
    refute_includes unified, "secret-two"
    assert_includes unified, "+  - [REDACTED]"
    assert_includes unified, "+  User-Agent: clash-meta"
  end

  # B6: context items deep inside a credential block (key line outside
  # the hunk) must not leak either.
  def test_unified_diff_redacts_deep_block_context_secrets
    items = (1..6).map { |i| "  - secret-item-#{i}\n" }.join
    before = {
      "rules_text" => "header:\n  X-Api-Key:\n#{items}  User-Agent: clash\n",
      "filters_text" => ""
    }
    after = {
      "rules_text" => "header:\n  X-Api-Key:\n#{items.sub('secret-item-6', 'secret-item-new')}" \
                      "  User-Agent: clash\n",
      "filters_text" => ""
    }

    unified = @builder.build(before, after)["unified"]

    (1..6).each { |i| refute_includes unified, "secret-item-#{i}" }
    refute_includes unified, "secret-item-new"
    assert_includes unified, "-  - [REDACTED]"
    assert_includes unified, "+  - [REDACTED]"
  end

  # B6: a change confined to credential material still shows a
  # (masked) -/+ pair instead of an empty diff.
  def test_unified_diff_shows_masked_pair_for_secret_only_change
    before = { "rules_text" => "api_key: oldsecret\nrules:\n    - DOMAIN,a.example,DIRECT\n",
               "filters_text" => "" }
    after = { "rules_text" => "api_key: newsecret\nrules:\n    - DOMAIN,a.example,DIRECT\n",
              "filters_text" => "" }

    diff = @builder.build(before, after)

    assert_equal false, diff["identical"]
    refute_includes diff["unified"], "oldsecret"
    refute_includes diff["unified"], "newsecret"
    assert_includes diff["unified"], "-api_key: [REDACTED]"
    assert_includes diff["unified"], "+api_key: [REDACTED]"
  end

  def test_provider_changes_are_reported_by_name_with_redacted_urls
    before = <<~YAML
      rule-providers:
        Keep:
          type: http
          behavior: classical
          url: https://example.com/keep.yaml?token=oldsecret
        Gone:
          type: file
          behavior: domain
          path: ./rule_provider/Gone.yaml
      rules:
          - RULE-SET,Keep,DIRECT
    YAML
    after = <<~YAML
      rule-providers:
        Keep:
          type: http
          behavior: classical
          url: https://example.com/keep2.yaml?token=newsecret
        Fresh:
          type: http
          behavior: ipcidr
          url: https://example.com/fresh.yaml
          header:
            X-Api-Key: headersecret
      rules:
          - RULE-SET,Keep,DIRECT
    YAML

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    by_name = diff["providers"].to_h { |change| [change["name"], change] }
    assert_equal "modified", by_name["Keep"]["kind"]
    assert_equal "removed", by_name["Gone"]["kind"]
    assert_equal "added", by_name["Fresh"]["kind"]
    assert_equal [], diff["rules"]
    assert_equal false, diff["identical"]
    joined = diff["providers"].map { |c| "#{c["before"]} #{c["after"]}" }.join(" ")
    refute_includes joined, "oldsecret"
    refute_includes joined, "newsecret"
    refute_includes joined, "headersecret"
    assert_includes by_name["Keep"]["after"], "keep2.yaml"
  end

  # Psych defaults merge yes/on/true provider keys into one boolean
  # key; the structured diff must keep the names Mihomo sees.
  def test_yes_on_true_providers_do_not_merge
    before = <<~YAML
      rule-providers:
        yes:
          type: http
          behavior: classical
          url: https://example.com/yes.yaml
        on:
          type: http
          behavior: classical
          url: https://example.com/on.yaml
        true:
          type: http
          behavior: classical
          url: https://example.com/true.yaml
      rules:
          - MATCH,DIRECT
    YAML
    after = before.sub("on.yaml", "on2.yaml")
    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    assert_equal ["on"], diff["providers"].map { |change| change["name"] }
    assert_equal ["modified"], diff["providers"].map { |change| change["kind"] }
  end

  # The pairing budget counts examined pairs, not only candidates
  # passing the prefix filter: filler pairs sharing no prefix must
  # exhaust it, degrading the later similar pair to removed+added
  # instead of scanning quadratically for free.
  def test_pairing_budget_counts_examined_iterations
    fillers_before = (1..150).map { |i| "DOMAIN,x#{i}.example,DIRECT" }
    fillers_after = (1..150).map { |i| "DOMAIN,y#{i}.example,DIRECT" }
    before = rules_text(*(fillers_before + ["DOMAIN,target.example.com,DIRECT"]))
    after = rules_text(*(fillers_after + ["DOMAIN,target.example.org,DIRECT"]))

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    kinds = diff["rules"].map { |change| change["kind"] }
    refute_includes kinds, "modified"
    assert_equal 151, kinds.count("removed")
    assert_equal 151, kinds.count("added")
  end

  def test_identical_providers_report_no_provider_changes
    text = <<~YAML
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules:
          - RULE-SET,P,DIRECT
    YAML
    diff = @builder.build(
      { "rules_text" => text, "filters_text" => "" },
      { "rules_text" => text, "filters_text" => "" }
    )
    assert_equal [], diff["providers"]
    assert_equal true, diff["identical"]
  end

  # B2: nested list items outside the rules: section (provider
  # header values, inline payloads) are not rules. Harvesting them
  # as rule changes leaked bare header secrets, which have no
  # credential key context left for the text redactor to mask.
  def test_provider_header_list_items_are_not_rules_and_do_not_leak
    before = <<~YAML
      rule-providers:
        Synthetic:
          type: http
          behavior: classical
          url: https://example.com/synthetic.yaml
          header:
            Authorization:
              - Bearer synthetic-old-secret
            X-Custom:
              - synthetic-bare-old
          payload:
            - DOMAIN,payload.example,DIRECT
      rules:
          - MATCH,DIRECT
    YAML
    after = before.sub("synthetic-old-secret", "synthetic-new-secret")
                  .sub("synthetic-bare-old", "synthetic-bare-new")

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    assert_equal [], diff["rules"]
    rendered = JSON.generate(diff)
    refute_includes rendered, "synthetic-old-secret"
    refute_includes rendered, "synthetic-new-secret"
    refute_includes rendered, "synthetic-bare-old"
    refute_includes rendered, "synthetic-bare-new"
  end

  # B2: flow/inline header values are masked wholesale in the
  # unified diff, whatever the header names inside are.
  def test_unified_diff_redacts_flow_header_values
    before = "rule-providers:\n  Synthetic:\n    type: http\n" \
             "    header: {X-Custom: synthetic-flow-old}\n" \
             "rules:\n    - MATCH,DIRECT\n"
    after = before.sub("synthetic-flow-old", "synthetic-flow-new")

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    refute_includes diff["unified"], "synthetic-flow-old"
    refute_includes diff["unified"], "synthetic-flow-new"
    assert_includes diff["unified"], "header: [REDACTED]"
  end

  # B2: the rules: section still parses after other sections, and
  # ends at the next top-level key.
  def test_rules_section_boundaries
    before = <<~YAML
      rule-providers:
        Synthetic:
          type: file
          behavior: classical
          path: ./rule_provider/Synthetic.yaml
      rules:
          - DOMAIN,a.example,DIRECT
      after-rules:
        nested:
          - DOMAIN,not-a-rule.example,DIRECT
    YAML
    after = before.sub("a.example", "b.example")

    diff = @builder.build(
      { "rules_text" => before, "filters_text" => "" },
      { "rules_text" => after, "filters_text" => "" }
    )

    values = diff["rules"].map { |c| c["before"] || c["after"] }
    assert values.any? { |v| v.include?("a.example") }
    assert values.any? { |v| v.include?("b.example") }
    refute values.any? { |v| v.include?("not-a-rule") }
  end

  # B4: filter comparison is set-based; a large mostly-identical
  # list reports only the delta (and stays fast enough to run in
  # the suite -- the old Array#include? scan was quadratic).
  def test_filter_diff_large_lists
    before_filters = (1..5_000).map { |i| "host#{i}.example" }.join("\n") + "\n"
    after_filters = (2..5_001).map { |i| "host#{i}.example" }.join("\n") + "\n"

    diff = @builder.build(
      { "rules_text" => "", "filters_text" => before_filters },
      { "rules_text" => "", "filters_text" => after_filters }
    )

    assert_equal(
      [["removed", "host1.example"], ["added", "host5001.example"]],
      diff["filters"].map { |c| [c["kind"], c["before"] || c["after"]] }
    )
  end

  private

  def rules_text(*rules)
    "rules:\n" + rules.map { |rule| "    - #{rule}\n" }.join
  end
end
