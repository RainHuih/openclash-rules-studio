require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/file_editor"

class FileEditorTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def setup
    @editor = OpenclashRulesStudio::FileEditor.new(
      File.join(FIXTURES, "custom_rules.list"),
      File.join(FIXTURES, "custom_fake_filter.list")
    )
  end

  def test_round_trip_preserves_unknown_top_level_text_and_rule_comments
    snapshot = @editor.load
    rendered = @editor.render(snapshot.to_draft)

    assert_includes rendered["rules_text"], "unknown-top-level: keep-me"
    assert_includes rendered["rules_text"], "## commented example"
    assert_includes rendered["rules_text"], "custom-field: preserve-this"
    assert_includes rendered["rules_text"], "DOMAIN-SUFFIX,service-a.example.com,DIRECT"
    assert_match(/^  ExampleService:$/, rendered["rules_text"])
    assert_includes rendered["filters_text"], "## keep this comment"
  end

  def test_reordering_changes_only_managed_active_rules
    draft = @editor.load.to_draft
    draft["rules"].reverse!
    rendered = @editor.render(draft)
    rules_text = rendered["rules_text"].split("rules:\n", 2).last

    assert_operator rules_text.index("RULE-SET,ProviderB-All"),
                    :<,
                    rules_text.index("RULE-SET,ExampleService")
  end

  def test_render_is_stable_for_an_unchanged_draft
    draft = @editor.load.to_draft
    first = @editor.render(draft)
    second = @editor.render(draft)

    assert_equal first, second
  end

  def test_unchanged_render_keeps_filter_group_comments_before_their_entries
    snapshot = @editor.load
    rendered = @editor.render(snapshot.to_draft)
    filters_text = rendered["filters_text"]

    assert_operator filters_text.index("# fake filter fixture"), :<, filters_text.index("*.local")
    assert_operator filters_text.index("## keep this comment"), :<, filters_text.index("service-b.example.com")
  end

  def test_unmanaged_rules_keep_their_position_between_managed_rules
    Dir.mktmpdir do |tmpdir|
      rules_path = File.join(tmpdir, "rules.list")
      File.write(rules_path, <<~LIST)
        rule-providers:
        rules:
            - DOMAIN,first.example.com,DIRECT
            - GEOIP,CN,DIRECT
            - DOMAIN,second.example.com,Proxy
            - MATCH,Proxy
      LIST
      editor = OpenclashRulesStudio::FileEditor.new(
        rules_path,
        File.join(FIXTURES, "custom_fake_filter.list")
      )
      rendered = editor.render(editor.load.to_draft)["rules_text"]

      assert_operator rendered.index("DOMAIN,first"), :<, rendered.index("GEOIP,CN")
      assert_operator rendered.index("GEOIP,CN"), :<, rendered.index("DOMAIN,second")
      assert_operator rendered.index("DOMAIN,second"), :<, rendered.index("MATCH,Proxy")
    end
  end

  def test_disabled_rule_round_trips_through_apply_rendering
    draft = @editor.load.to_draft
    draft["rules"].first["enabled"] = false
    rendered = @editor.render(draft)

    refute_match(/^\s+- RULE-SET,ExampleService/, rendered["rules_text"])
    assert_includes rendered["rules_text"], "# rules-studio-disabled: RULE-SET,ExampleService"

    Dir.mktmpdir do |tmpdir|
      rules_path = File.join(tmpdir, "rules.list")
      filters_path = File.join(tmpdir, "filters.list")
      File.write(rules_path, rendered["rules_text"])
      File.write(filters_path, rendered["filters_text"])
      reloaded = OpenclashRulesStudio::FileEditor.new(rules_path, filters_path).load

      assert_equal false, reloaded.rules.first["enabled"]
      assert_equal "ExampleService", reloaded.rules.first["payload"]
      assert_equal draft["rules"].length, reloaded.rules.length
    end
  end

  def test_extra_cannot_override_provider_url_in_rendering
    draft = @editor.load.to_draft
    draft["providers"].first["extra"] = {
      "url" => "http://127.0.0.1:9090/version",
      "path" => "/tmp/evil.yaml",
      "custom-field" => "preserve-this"
    }
    rendered = @editor.render(draft)["rules_text"]

    assert_includes rendered, "https://example.com/ExampleService.yaml"
    refute_includes rendered, "127.0.0.1:9090"
    refute_includes rendered, "/tmp/evil.yaml"
    assert_includes rendered, "custom-field: preserve-this"
  end

  def test_rule_field_injection_is_rejected_at_render
    draft = @editor.load.to_draft
    draft["rules"].first["payload"] = "example.com\n    - DOMAIN,evil.example.com,DIRECT"

    assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
      @editor.render(draft)
    end
  end

  def test_filter_leading_injection_is_dropped_and_value_injection_rejected
    draft = @editor.load.to_draft
    draft["fake_ip_filters"].first["leading"] = ["injected.example.com", "# ok"]
    rendered = @editor.render(draft)["filters_text"]
    refute_includes rendered, "injected.example.com"
    assert_includes rendered, "# ok"

    draft["fake_ip_filters"].first["value"] = "*.local\nevil.example.com"
    assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
      @editor.render(draft)
    end
  end

  def test_parses_emoji_group_names_under_c_locale
    script = <<~RUBY
      require #{File.expand_path("../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/file_editor", __dir__).inspect}
      editor = OpenclashRulesStudio::FileEditor.new(
        #{File.join(FIXTURES, "custom_rules.list").inspect},
        #{File.join(FIXTURES, "custom_fake_filter.list").inspect}
      )
      targets = editor.load.rules.map { |rule| rule["target"] }
      abort targets.inspect unless targets.any? { |target| target.include?("Example Group A") }
      puts "c-locale-ok"
    RUBY
    stdout, stderr, status = Open3.capture3(
      {"LC_ALL" => "C", "LANG" => "C"}, RbConfig.ruby, "-e", script
    )

    assert status.success?, stderr
    assert_includes stdout, "c-locale-ok"
  end

  def test_missing_rules_section_is_rejected
    Dir.mktmpdir do |tmpdir|
      rules_path = File.join(tmpdir, "rules.list")
      File.write(rules_path, "rule-providers:\n  P:\n    type: file\n")
      editor = OpenclashRulesStudio::FileEditor.new(
        rules_path,
        File.join(FIXTURES, "custom_fake_filter.list")
      )

      assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) { editor.load }
    end
  end

  # --- 8: unmanaged lines anchor to neighbouring rule ids, not slots ---

  ANCHORED_RULES = <<~LIST
    rule-providers:
    rules:
        - GEOIP,CN,DIRECT
        - DOMAIN,first.example.com,DIRECT
        - GEOIP,US,Proxy
        - DOMAIN,second.example.com,Proxy
        - MATCH,Proxy
  LIST

  def test_inserting_at_top_and_appending_keeps_match_last
    with_editor(ANCHORED_RULES) do |editor|
      draft = editor.load.to_draft
      draft["rules"].unshift(new_rule("top.example.com"))
      draft["rules"] << new_rule("bottom.example.com")
      rendered = editor.render(draft)["rules_text"]

      assert_order rendered,
                   "GEOIP,CN", "DOMAIN,top.example.com",
                   "DOMAIN,first.example.com", "GEOIP,US",
                   "DOMAIN,second.example.com", "DOMAIN,bottom.example.com",
                   "MATCH,Proxy"
    end
  end

  def test_inserting_between_anchors_and_reordering_keeps_unmanaged_between_them
    with_editor(ANCHORED_RULES) do |editor|
      draft = editor.load.to_draft
      draft["rules"].insert(1, new_rule("middle.example.com"))
      assert_order editor.render(draft)["rules_text"],
                   "DOMAIN,first.example.com", "GEOIP,US",
                   "DOMAIN,middle.example.com", "DOMAIN,second.example.com",
                   "MATCH,Proxy"

      draft = editor.load.to_draft
      draft["rules"].reverse!
      assert_order editor.render(draft)["rules_text"],
                   "DOMAIN,second.example.com", "GEOIP,US",
                   "DOMAIN,first.example.com", "MATCH,Proxy"
    end
  end

  def test_unmanaged_falls_back_when_anchor_rules_are_deleted
    with_editor(ANCHORED_RULES) do |editor|
      # before-anchor (second) deleted: GEOIP,US hugs first; MATCH last.
      draft = editor.load.to_draft
      draft["rules"].delete_at(1)
      assert_order editor.render(draft)["rules_text"],
                   "DOMAIN,first.example.com", "GEOIP,US", "MATCH,Proxy"

      # after-anchor (first) deleted: GEOIP,US stays before second.
      draft = editor.load.to_draft
      draft["rules"].delete_at(0)
      assert_order editor.render(draft)["rules_text"],
                   "GEOIP,US", "DOMAIN,second.example.com", "MATCH,Proxy"

      # Both anchors deleted: original slot (clamped) is the fallback,
      # trailing MATCH still renders last.
      draft = editor.load.to_draft
      draft["rules"] = [new_rule("a.example.com"), new_rule("b.example.com")]
      assert_order editor.render(draft)["rules_text"],
                   "DOMAIN,a.example.com", "GEOIP,US",
                   "DOMAIN,b.example.com", "MATCH,Proxy"
    end
  end

  def test_legacy_slot_only_unmanaged_draft_still_renders_by_slot
    with_editor(ANCHORED_RULES) do |editor|
      draft = editor.load.to_draft
      draft["unmanaged"]["rules"] = [
        { "slot" => 1, "line" => "    - MATCH,Proxy" }
      ]
      assert_order editor.render(draft)["rules_text"],
                   "DOMAIN,first.example.com", "MATCH,Proxy",
                   "DOMAIN,second.example.com"
    end
  end

  # --- 10: duplicate rules/filters get unique, round-trip-stable ids ---

  def test_duplicate_rules_and_filters_get_unique_stable_ids
    rules = <<~LIST
      rule-providers:
      rules:
          - DOMAIN,dup.example.com,DIRECT
          - DOMAIN,dup.example.com,DIRECT
          - DOMAIN,other.example.com,DIRECT
          - DOMAIN,dup.example.com,DIRECT
    LIST
    with_editor(rules, "dup.example.com\ndup.example.com\nother.example.com\n") do |editor, tmpdir|
      snapshot = editor.load
      rule_ids = snapshot.rules.map { |rule| rule["id"] }
      filter_ids = snapshot.filters.map { |filter| filter["id"] }
      assert_equal rule_ids.uniq, rule_ids
      assert_equal filter_ids.uniq, filter_ids
      assert_equal "#{rule_ids[0]}-2", rule_ids[1]
      assert_equal "#{rule_ids[0]}-3", rule_ids[3]

      reloaded = reload_editor(editor.render(snapshot.to_draft), tmpdir)
      assert_equal rule_ids, reloaded.rules.map { |rule| rule["id"] }
      assert_equal filter_ids, reloaded.filters.map { |filter| filter["id"] }
    end
  end

  # --- 13: YAML plain-scalar injection and empty fields ---

  def test_rule_fields_with_comment_or_mapping_sequences_are_quoted_and_round_trip
    with_editor(ANCHORED_RULES) do |editor, tmpdir|
      draft = editor.load.to_draft
      draft["rules"][0]["payload"] = "a # b: c"
      draft["rules"][0]["target"] = "Group: East #1"
      draft["rules"][1]["target"] = "Trailing:"
      rendered = editor.render(draft)

      assert_includes rendered["rules_text"],
                      "'DOMAIN,a # b: c,Group: East #1'"
      # The rendered section must read back as plain rule strings.
      section = YAML.safe_load(rendered["rules_text"].split("rules:\n", 2).last
                                 .lines.map { |line| line.sub(/^    /, "") }.join)
      assert_includes section, "DOMAIN,a # b: c,Group: East #1"

      reloaded = reload_editor(rendered, tmpdir)
      assert_equal "a # b: c", reloaded.rules[0]["payload"]
      assert_equal "Group: East #1", reloaded.rules[0]["target"]
      assert_equal "Trailing:", reloaded.rules[1]["target"]
    end
  end

  def test_quoted_rule_in_file_parses_as_managed
    with_editor(<<~LIST) do |editor|
      rule-providers:
      rules:
          - 'DOMAIN,a # b,DIRECT'
          - "DOMAIN-SUFFIX,example.com,Proxy"
    LIST
      rules = editor.load.rules
      assert_equal ["a # b", "example.com"], rules.map { |rule| rule["payload"] }
    end
  end

  def test_empty_rule_fields_keep_their_placeholders
    with_editor(ANCHORED_RULES) do |editor, tmpdir|
      draft = editor.load.to_draft
      draft["rules"][0]["enabled"] = false
      draft["rules"][0]["target"] = ""
      draft["rules"][0]["options"] = ["no-resolve"]
      draft["rules"][1]["payload"] = ""
      rendered = editor.render(draft)

      assert_includes rendered["rules_text"],
                      "# rules-studio-disabled: DOMAIN,first.example.com,,no-resolve"
      assert_includes rendered["rules_text"], "- DOMAIN,,Proxy"

      reloaded = reload_editor(rendered, tmpdir)
      assert_equal "", reloaded.rules[0]["target"]
      assert_equal ["no-resolve"], reloaded.rules[0]["options"]
      assert_equal "", reloaded.rules[1]["payload"]
      assert_equal "Proxy", reloaded.rules[1]["target"]
    end
  end

  # --- 14: filter leading newline/control injection ---

  def test_filter_leading_newline_injection_is_dropped
    draft = @editor.load.to_draft
    draft["fake_ip_filters"].first["leading"] = [
      "# ok\ninjected.example.com", "# fine", "# bad\x00comment"
    ]
    rendered = @editor.render(draft)["filters_text"]

    refute_includes rendered, "injected.example.com"
    refute_includes rendered, "bad"
    assert_includes rendered, "# fine"
  end

  # --- 15: provider format/interval shapes ---

  def test_missing_or_empty_provider_format_is_omitted_and_interval_zero_kept
    draft = @editor.load.to_draft
    draft["providers"].first.delete("format")
    draft["providers"].first["interval"] = 0
    rendered = @editor.render(draft)["rules_text"]
    refute_match(/^\s+format:/, rendered)
    assert_includes rendered, "interval: 0"

    draft["providers"].first["format"] = ""
    refute_match(/^\s+format:/, @editor.render(draft)["rules_text"])
  end

  # --- 16: YAML edge shapes ---

  def test_unquoted_date_in_provider_extra_round_trips
    with_editor(<<~LIST) do |editor, tmpdir|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          custom-date: 2024-01-01
          custom-stamp: 2024-01-01T10:00:00Z
      rules:
          - RULE-SET,P,DIRECT
    LIST
      snapshot = editor.load
      extra = snapshot.providers.first["extra"]
      assert_equal "2024-01-01", extra["custom-date"]
      assert_includes extra["custom-stamp"], "2024-01-01"

      reloaded = reload_editor(editor.render(snapshot.to_draft), tmpdir)
      assert_equal extra, reloaded.providers.first["extra"]
    end
  end

  def test_non_mapping_provider_is_preserved_instead_of_crashing
    with_editor(<<~LIST) do |editor, tmpdir|
      rule-providers:
        P: justastring
        Q:
          type: http
          behavior: classical
          url: https://example.com/q.yaml
      rules:
          - RULE-SET,Q,DIRECT
    LIST
      snapshot = editor.load
      assert_equal "justastring", snapshot.providers.first["_raw"]

      rendered = editor.render(snapshot.to_draft)
      assert_includes rendered["rules_text"], "P: justastring"
      reloaded = reload_editor(rendered, tmpdir)
      assert_equal "justastring", reloaded.providers.first["_raw"]
    end
  end

  def test_section_header_variants_are_supported
    with_editor(<<~LIST) do |editor|
      rule-providers: {}
      rules: # trailing comment
          - MATCH,Proxy
    LIST
      snapshot = editor.load
      assert_equal [], snapshot.providers
      assert_includes editor.render(snapshot.to_draft)["rules_text"], "MATCH,Proxy"
    end

    with_editor(<<~LIST) do |editor|
      rule-providers: # providers below
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules: []
    LIST
      snapshot = editor.load
      assert_equal ["P"], snapshot.providers.map { |provider| provider["name"] }
      assert_equal [], snapshot.rules
    end

    with_editor("rule-providers: {} # none yet\nrules: [] # none either\n") do |editor|
      snapshot = editor.load
      assert_equal [], snapshot.providers
      assert_equal [], snapshot.rules
    end
  end

  # --- D4: YAML 1.1 plain booleans are names/strings, not booleans ---

  def test_yaml11_plain_bool_provider_names_and_proxy_round_trip
    with_editor(<<~LIST) do |editor, tmpdir|
      rule-providers:
        yes:
          type: http
          behavior: classical
          url: https://example.com/yes.yaml
          proxy: on
        true:
          type: file
          behavior: domain
          path: ./rule_provider/true.yaml
        True:
          type: file
          behavior: domain
          path: ./rule_provider/True.yaml
        on:
          type: inline
          behavior: classical
          payload: [on, true]
        no:
          type: http
          behavior: classical
          url: https://example.com/no.yaml
          skip-cert-verify: true
          custom-flag: off
        off:
          type: file
          behavior: domain
          path: ./rule_provider/off.yaml
        y:
          type: file
          behavior: domain
          path: ./rule_provider/y.yaml
        n:
          type: file
          behavior: domain
          path: ./rule_provider/n.yaml
      rules:
          - RULE-SET,yes,DIRECT
          - RULE-SET,true,Proxy
    LIST
      snapshot = editor.load
      assert_equal %w[yes true True on no off y n],
                   snapshot.providers.map { |provider| provider["name"] }
      assert_equal "on", snapshot.providers[0]["proxy"]
      assert_equal %w[on true], snapshot.providers[3]["payload"]
      # Genuine YAML 1.2 booleans in extra stay boolean; 1.1-only
      # spellings stay strings.
      assert_equal true, snapshot.providers[4]["extra"]["skip-cert-verify"]
      assert_equal "off", snapshot.providers[4]["extra"]["custom-flag"]

      reloaded = reload_editor(editor.render(snapshot.to_draft), tmpdir)
      assert_equal %w[yes true True on no off y n],
                   reloaded.providers.map { |provider| provider["name"] }
      assert_equal "on", reloaded.providers[0]["proxy"]
      assert_equal snapshot.providers[4]["extra"],
                   reloaded.providers[4]["extra"]
    end
  end

  def test_yaml_anchors_and_merge_keys_still_load
    with_editor(<<~LIST) do |editor|
      rule-providers:
        base: &base
          type: http
          behavior: classical
          url: https://example.com/base.yaml
          interval: 100
        merged:
          <<: *base
          type: file
          path: ./rule_provider/merged.yaml
      rules:
          - RULE-SET,merged,DIRECT
    LIST
      merged = editor.load.providers.find { |provider| provider["name"] == "merged" }
      assert_equal "file", merged["type"]
      assert_equal "classical", merged["behavior"]
      assert_equal 100, merged["interval"]
    end
  end

  # --- format/interval render normalization ---

  def test_format_and_interval_render_in_canonical_form
    draft = @editor.load.to_draft
    draft["providers"][0]["format"] = " YAML "
    draft["providers"][0]["interval"] = "3600"
    draft["providers"] << {
      "id" => "mrs", "name" => "Mrs", "type" => "http",
      "behavior" => "domain", "format" => "MRS",
      "url" => "https://example.com/mrs.mrs",
      "path" => "./rule_provider/Mrs.mrs", "interval" => 7200.0,
      "extra" => {}
    }
    rendered = @editor.render(draft)["rules_text"]
    assert_includes rendered, "format: yaml"
    assert_includes rendered, "format: mrs"
    assert_includes rendered, "interval: 3600"
    assert_includes rendered, "interval: 7200"
    refute_includes rendered, "YAML"
    refute_includes rendered, "'3600'"
  end

  # --- B11: provider-section top-level keys / duplicate headers /
  # multi-document files are refused, never silently dropped ---

  def test_top_level_key_inside_provider_section_is_rejected
    with_editor(<<~LIST) do |editor|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      other-top: keep-me
      rules:
          - RULE-SET,P,DIRECT
    LIST
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "other-top"
    end
  end

  def test_duplicate_section_headers_and_provider_keys_are_rejected
    duplicate_rules = <<~LIST
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules:
          - DOMAIN,ui.example.com,DIRECT
      rules:
          - DOMAIN,second.example.com,DIRECT
    LIST
    with_editor(duplicate_rules) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "duplicate"
      assert_includes error.message, "rules"
    end

    duplicate_providers = <<~LIST
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rule-providers:
        Q:
          type: http
          behavior: classical
          url: https://example.com/q.yaml
      rules:
          - RULE-SET,P,DIRECT
    LIST
    with_editor(duplicate_providers) do |editor|
      assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) { editor.load }
    end

    duplicate_provider_key = <<~LIST
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
        P:
          type: http
          behavior: classical
          url: https://example.com/other.yaml
      rules:
          - RULE-SET,P,DIRECT
    LIST
    with_editor(duplicate_provider_key) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "duplicate"
    end
  end

  def test_multi_document_rules_file_is_rejected_but_single_document_markers_load
    in_providers = <<~LIST
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      ---
      other: second-document
      rules:
          - RULE-SET,P,DIRECT
    LIST
    with_editor(in_providers) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "multiple YAML documents"
    end

    after_rules = <<~LIST
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules:
          - RULE-SET,P,DIRECT
      ---
      other: second-document
    LIST
    with_editor(after_rules) do |editor|
      assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) { editor.load }
    end

    with_editor("---\nrule-providers: {}\nrules: []\n...\n") do |editor|
      snapshot = editor.load
      assert_equal [], snapshot.providers
      assert_equal [], snapshot.rules
    end
  end

  # --- B12: comment/blank extraction is multiline-scalar aware ---

  def test_multiline_scalars_keep_hash_and_blank_lines
    with_editor(<<~'LIST') do |editor, tmpdir|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          custom-note: |
            first line
            # not a comment

            after blank
          custom-quoted: "start
      # also not comment

            end"
          custom-single: 'one

            two'
          custom-plain: first

            second
      # real provider comment

      rules:
          - RULE-SET,P,DIRECT
    LIST
      snapshot = editor.load
      extra = snapshot.providers.first["extra"]
      assert_equal "first line\n# not a comment\n\nafter blank\n", extra["custom-note"]
      assert_equal "start # also not comment\nend", extra["custom-quoted"]
      assert_equal "one\ntwo", extra["custom-single"]
      assert_equal "first\nsecond", extra["custom-plain"]
      # Only the real comment (and its blank separator) is extracted.
      assert_equal ["# real provider comment", ""],
                   snapshot.unmanaged["providers"]

      rendered = editor.render(snapshot.to_draft)
      assert_includes rendered["rules_text"], "# real provider comment"
      reloaded = reload_editor(rendered, tmpdir)
      assert_equal extra, reloaded.providers.first["extra"]
    end
  end

  def test_block_scalar_keep_chomping_trailing_blanks_are_content
    with_editor(<<~LIST) do |editor, tmpdir|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          custom-note: |+
            text


          custom-other: value
      rules:
          - RULE-SET,P,DIRECT
    LIST
      snapshot = editor.load
      assert_equal "text\n\n\n", snapshot.providers.first["extra"]["custom-note"]
      reloaded = reload_editor(editor.render(snapshot.to_draft), tmpdir)
      assert_equal "text\n\n\n", reloaded.providers.first["extra"]["custom-note"]
    end
  end

  # --- B13: anchors crossing the provider section are refused in
  # both directions; verbatim-region and provider-internal anchors
  # keep working; render never emits a dangling alias ---

  def test_cross_section_anchors_are_rejected_both_directions
    provider_to_suffix = <<~LIST
      rule-providers:
        P: &p
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules:
          - RULE-SET,P,DIRECT
      other: *p
    LIST
    with_editor(provider_to_suffix) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "anchor"
    end

    prefix_to_provider = <<~LIST
      shared: &s
        type: http
        behavior: classical
        url: https://example.com/p.yaml
      rule-providers:
        P: *s
      rules:
          - RULE-SET,P,DIRECT
    LIST
    with_editor(prefix_to_provider) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "anchor"
    end

    provider_to_rules = <<~LIST
      rule-providers:
        P: &p
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules:
          - RULE-SET,P,DIRECT
          - *p
    LIST
    with_editor(provider_to_rules) do |editor|
      assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) { editor.load }
    end

    dangling_in_suffix = <<~LIST
      rule-providers: {}
      rules:
          - MATCH,DIRECT
      other: *missing
    LIST
    with_editor(dangling_in_suffix) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "unknown anchor"
    end
  end

  def test_verbatim_region_anchors_still_round_trip
    with_editor(<<~LIST) do |editor, tmpdir|
      shared: &s
        note: keep-me
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
      rules:
          - RULE-SET,P,DIRECT
      other: *s
    LIST
      snapshot = editor.load
      rendered = editor.render(snapshot.to_draft)
      assert_includes rendered["rules_text"], "shared: &s"
      assert_includes rendered["rules_text"], "other: *s"
      reloaded = reload_editor(rendered, tmpdir)
      assert_equal ["P"], reloaded.providers.map { |provider| provider["name"] }
    end
  end

  def test_render_rejects_dangling_alias_and_duplicate_top_level_key
    draft = @editor.load.to_draft
    draft["unmanaged"]["suffix"] = ["other: *missing"]
    error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
      @editor.render(draft)
    end
    assert_includes error.message, "unknown anchor"

    draft = @editor.load.to_draft
    draft["unmanaged"]["suffix"] = ["rules:", "    - MATCH,Proxy"]
    error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
      @editor.render(draft)
    end
    assert_includes error.message, "duplicate"
  end

  # --- B14: alias expansion and nesting are bounded before copying ---

  def test_nested_alias_expansion_is_rejected_quickly
    lines = ['a: &a ["x","x","x","x","x","x","x","x","x"]']
    previous = "a"
    ("b".."i").each do |key|
      lines << "#{key}: &#{key} [#{Array.new(9) { "*#{previous}" }.join(",")}]"
      previous = key
    end
    source = lines.join("\n") + "\n"
    assert_operator source.bytesize, :<, 400

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = assert_raises(Psych::Exception) do
      OpenclashRulesStudio::FileEditor.load_yaml(source)
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_includes error.message, "too large"
    assert_operator elapsed, :<, 5
  end

  def test_deeply_nested_yaml_is_rejected_without_stack_error
    source = "x: " + "[" * 5000 + "]" * 5000 + "\n"
    error = assert_raises(Psych::Exception) do
      OpenclashRulesStudio::FileEditor.load_yaml(source)
    end
    assert_includes error.message, "too deep"

    # Alias chains grow expanded depth one level per anchor even
    # though the AST itself stays shallow.
    lines = ["a0: &a0 [x]"]
    (1..300).each { |index| lines << "a#{index}: &a#{index} [*a#{index - 1}]" }
    error = assert_raises(Psych::Exception) do
      OpenclashRulesStudio::FileEditor.load_yaml(lines.join("\n") + "\n")
    end
    assert_includes error.message, "too deep"

    deep_extra = "rule-providers:\n  P:\n    type: http\n" \
                 "    behavior: classical\n" \
                 "    url: https://example.com/p.yaml\n" \
                 "    custom-deep: #{"[" * 1000}#{"]" * 1000}\n" \
                 "rules:\n    - MATCH,DIRECT\n"
    with_editor(deep_extra) do |editor|
      assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) { editor.load }
    end
  end

  # --- B15/B6: numeric plain keys keep spelling; values keep
  # spelling outside known integer fields, interval resolves the
  # way Mihomo's yaml.v3 does (0777 octal, 1_000, 0b101) ---

  def test_numeric_plain_keys_keep_spelling_and_do_not_merge
    with_editor(<<~LIST) do |editor, tmpdir|
      rule-providers:
        0777:
          type: file
          behavior: domain
          path: ./a.yaml
        511:
          type: file
          behavior: domain
          path: ./b.yaml
        1_000:
          type: file
          behavior: domain
          path: ./c.yaml
        1000:
          type: file
          behavior: domain
          path: ./d.yaml
        1.0:
          type: file
          behavior: domain
          path: ./e.yaml
        1.00:
          type: file
          behavior: domain
          path: ./f.yaml
      rules:
          - MATCH,DIRECT
    LIST
      snapshot = editor.load
      assert_equal %w[0777 511 1_000 1000 1.0 1.00],
                   snapshot.providers.map { |provider| provider["name"] }
      assert_equal %w[./a.yaml ./b.yaml ./c.yaml ./d.yaml ./e.yaml ./f.yaml],
                   snapshot.providers.map { |provider| provider["path"] }

      reloaded = reload_editor(editor.render(snapshot.to_draft), tmpdir)
      assert_equal %w[0777 511 1_000 1000 1.0 1.00],
                   reloaded.providers.map { |provider| provider["name"] }
      assert_equal snapshot.providers.map { |provider| provider["path"] },
                   reloaded.providers.map { |provider| provider["path"] }
    end
  end

  def test_numeric_values_preserve_spelling_outside_interval
    with_editor(<<~LIST) do |editor, tmpdir|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          interval: 0777
          custom-oct: 0777
          custom-sex: 1:30
          custom-underscore: 1_000
          custom-binary: 0b101
          custom-float: 1.00
          custom-hex: 0x10
          custom-canonical: 100
          custom-inf: .inf
          custom-nan: .nan
        Q:
          type: http
          behavior: classical
          url: https://example.com/q.yaml
          interval: 1:30
        R:
          type: http
          behavior: classical
          url: https://example.com/r.yaml
          interval: 1_000
        S:
          type: http
          behavior: classical
          url: https://example.com/s.yaml
          interval: 0b101
      rules:
          - MATCH,DIRECT
    LIST
      snapshot = editor.load
      # interval is a known integer field: yaml.v3 reads 0777 as
      # octal 511 (not YAML 1.2-core decimal 777), 1_000 as 1000
      # and 0b101 as 5, while 1:30 stays a string the validator
      # can flag instead of sexagesimal 5400.
      assert_equal 511, snapshot.providers[0]["interval"]
      assert_equal "1:30", snapshot.providers[1]["interval"]
      assert_equal 1000, snapshot.providers[2]["interval"]
      assert_equal 5, snapshot.providers[3]["interval"]
      extra = snapshot.providers[0]["extra"]
      assert_equal "0777", extra["custom-oct"]
      assert_equal "1:30", extra["custom-sex"]
      assert_equal "1_000", extra["custom-underscore"]
      assert_equal "0b101", extra["custom-binary"]
      assert_equal "1.00", extra["custom-float"]
      assert_equal "0x10", extra["custom-hex"]
      assert_equal 100, extra["custom-canonical"]
      assert_equal ".inf", extra["custom-inf"]
      assert_equal ".nan", extra["custom-nan"]
      assert JSON.generate(snapshot.to_draft)

      rendered = editor.render(snapshot.to_draft)
      assert_includes rendered["rules_text"], "interval: 511"
      assert_includes rendered["rules_text"], "interval: 1000"
      assert_includes rendered["rules_text"], "interval: 5"
      assert_includes rendered["rules_text"], "interval: '1:30'"
      reloaded = reload_editor(rendered, tmpdir)
      assert_equal 511, reloaded.providers[0]["interval"]
      assert_equal 1000, reloaded.providers[2]["interval"]
      assert_equal 5, reloaded.providers[3]["interval"]
      assert_equal extra, reloaded.providers[0]["extra"]
    end
  end

  # B7: non-finite interval spellings must not crash state JSON;
  # they arrive as strings for the validator to reject.
  def test_non_finite_interval_spellings_are_json_safe_strings
    with_editor(<<~LIST) do |editor|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          interval: .inf
        Q:
          type: http
          behavior: classical
          url: https://example.com/q.yaml
          interval: 1e999
        R:
          type: http
          behavior: classical
          url: https://example.com/r.yaml
          interval: .nan
          size-limit: -.inf
      rules:
          - MATCH,DIRECT
    LIST
      snapshot = editor.load
      assert_equal ".inf", snapshot.providers[0]["interval"]
      assert_equal "1e999", snapshot.providers[1]["interval"]
      assert_equal ".nan", snapshot.providers[2]["interval"]
      assert_equal "-.inf", snapshot.providers[2]["extra"]["size-limit"]
      assert JSON.generate(snapshot.to_draft)
    end
  end

  # Input caps: oversized rules/filters files are a structured
  # error, not an unbounded read.
  def test_oversized_rules_and_filters_files_are_rejected
    big_rules = "rule-providers: {}\nrules:\n" +
                ("# #{"x" * 1024}\n" * ((OpenclashRulesStudio::FileEditor::MAX_RULES_BYTES / 1024) + 1))
    with_editor(big_rules) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "size limit"
    end

    big_filters = "*.local\n" +
                  ("# #{"x" * 1024}\n" * ((OpenclashRulesStudio::FileEditor::MAX_FILTERS_BYTES / 1024) + 1))
    with_editor("rule-providers: {}\nrules:\n    - MATCH,DIRECT\n", big_filters) do |editor|
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "size limit"
    end
  end

  # Deep extra nesting past the JSON draft limit is refused at
  # load instead of crashing state JSON generation.
  def test_deep_extra_nesting_is_rejected_before_json
    deep = "[" * 150 + "]" * 150
    with_editor(<<~LIST) do |editor|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          custom-deep: #{deep}
      rules:
          - MATCH,DIRECT
    LIST
      error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
        editor.load
      end
      assert_includes error.message, "too deep"
    end
  end

  def test_render_rejects_duplicate_provider_names
    draft = @editor.load.to_draft
    draft["providers"] << draft["providers"].first.dup

    error = assert_raises(OpenclashRulesStudio::FileEditor::InvalidSection) do
      @editor.render(draft)
    end
    assert_includes error.message, "duplicate provider name"
  end

  def test_binary_extra_non_utf8_is_base64_and_json_safe
    with_editor(<<~LIST) do |editor|
      rule-providers:
        P:
          type: http
          behavior: classical
          url: https://example.com/p.yaml
          blob: !!binary /+8=
          note: !!binary aGVsbG8=
      rules:
          - RULE-SET,P,DIRECT
    LIST
      snapshot = editor.load
      extra = snapshot.providers.first["extra"]
      assert_equal "/+8=", extra["blob"]
      assert_equal "hello", extra["note"]
      assert JSON.generate(snapshot.to_draft)
      assert editor.render(snapshot.to_draft)
    end
  end

  private

  def with_editor(rules_text, filters_text = "*.local\n")
    Dir.mktmpdir do |tmpdir|
      rules_path = File.join(tmpdir, "rules.list")
      filters_path = File.join(tmpdir, "filters.list")
      File.write(rules_path, rules_text)
      File.write(filters_path, filters_text)
      yield OpenclashRulesStudio::FileEditor.new(rules_path, filters_path), tmpdir
    end
  end

  def reload_editor(rendered, tmpdir)
    rules_path = File.join(tmpdir, "reloaded-rules.list")
    filters_path = File.join(tmpdir, "reloaded-filters.list")
    File.write(rules_path, rendered["rules_text"])
    File.write(filters_path, rendered["filters_text"])
    OpenclashRulesStudio::FileEditor.new(rules_path, filters_path).load
  end

  def new_rule(payload)
    {
      "id" => "new-#{payload}", "enabled" => true, "type" => "DOMAIN",
      "payload" => payload, "target" => "DIRECT", "options" => [], "note" => ""
    }
  end

  def assert_order(text, *needles)
    positions = needles.map { |needle| text.index(needle) }
    assert positions.none?(&:nil?), "missing #{needles.inspect} in:\n#{text}"
    assert_equal positions.sort, positions,
                 "expected #{needles.inspect} in order in:\n#{text}"
  end
end
