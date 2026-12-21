require_relative "test_helper"
require "socket"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/application"

# Integration tests for the rule-stats / provider-health / shadow /
# backups / draft-transfer endpoints on Application. All data is
# synthetic; the apply manager is a recording stub so restore is
# verified to go through the candidate path, never a raw overwrite.
class ApplicationFeaturesTest < Minitest::Test
  LIVE_RULES = <<~YAML
    rule-providers:
      SyntheticList:
        type: http
        behavior: classical
        url: "https://example.com/list.yaml?token=synthetic-secret"
        path: ./rule_provider/SyntheticList.yaml
        interval: 86400
    rules:
      - DOMAIN-SUFFIX,example.com,DIRECT
      - DOMAIN,www.example.com,Proxy
      - RULE-SET,SyntheticList,Proxy
  YAML
  LIVE_FILTERS = "*.local\n"
  BACKUP_RULES = <<~YAML
    rule-providers:
      SyntheticList:
        type: http
        behavior: classical
        url: "https://example.com/list.yaml?token=synthetic-secret"
        path: ./rule_provider/SyntheticList.yaml
        interval: 86400
    rules:
      - DOMAIN-SUFFIX,example.org,DIRECT
      - RULE-SET,SyntheticList,Proxy
  YAML
  BACKUP_FILTERS = "*.internal\n"
  BACKUP_ID = "rules-studio-20261220T010203-a1b2c3d4"

  def setup
    @tmpdir = Dir.mktmpdir("application-features")
    @rules_path = File.join(@tmpdir, "openclash_custom_rules.list")
    @filters_path = File.join(@tmpdir, "openclash_custom_fake_filter.list")
    File.write(@rules_path, LIVE_RULES)
    File.write(@filters_path, LIVE_FILTERS)
    @backup_root = File.join(@tmpdir, "backup")
    backup_dir = File.join(@backup_root, BACKUP_ID)
    FileUtils.mkdir_p(backup_dir)
    File.write(File.join(backup_dir, "openclash_custom_rules.list"), BACKUP_RULES)
    File.write(File.join(backup_dir, "openclash_custom_fake_filter.list"), BACKUP_FILTERS)
    File.write(
      File.join(backup_dir, "metadata.json"),
      JSON.generate("created_at" => "2026-12-20T01:02:03Z")
    )
    # Mihomo home is @tmpdir; the runtime config lives in the
    # config/ subdirectory. Provider files resolve under the home
    # (./rule_provider/...), so the real file sits at
    # @tmpdir/rule_provider and a decoy with a different entry
    # count sits under config/rule_provider.
    @config_dir = File.join(@tmpdir, "config")
    FileUtils.mkdir_p(File.join(@tmpdir, "rule_provider"))
    File.write(
      File.join(@tmpdir, "rule_provider", "SyntheticList.yaml"),
      "payload:\n  - DOMAIN-SUFFIX,example.com\n  - DOMAIN,www.example.com\n"
    )
    FileUtils.mkdir_p(File.join(@config_dir, "rule_provider"))
    File.write(
      File.join(@config_dir, "rule_provider", "SyntheticList.yaml"),
      "payload:\n  - DOMAIN-SUFFIX,decoy.example.com\n"
    )
    # Point the Mihomo home at the fixture home for the test.
    @original_home = OpenclashRulesStudio::RuleTester::DEFAULT_FILE_ROOT
    OpenclashRulesStudio::RuleTester.send(:remove_const, :DEFAULT_FILE_ROOT)
    OpenclashRulesStudio::RuleTester.const_set(:DEFAULT_FILE_ROOT, @tmpdir)
    @store = OpenclashRulesStudio::DraftStore.new(File.join(@tmpdir, "state"))
    @applied = []
    @application = build_application
  end

  def teardown
    OpenclashRulesStudio::RuleTester.send(:remove_const, :DEFAULT_FILE_ROOT)
    OpenclashRulesStudio::RuleTester.const_set(
      :DEFAULT_FILE_ROOT, @original_home
    )
    FileUtils.remove_entry(@tmpdir)
  end

  def test_rule_stats_unavailable_when_controller_unreachable
    result = @application.rule_stats({})
    assert_equal({ "available" => false }, result)
  end

  def test_rule_stats_aggregates_controller_connections
    mihomo = Object.new
    response = Struct.new(:code, :body).new(
      "200",
      JSON.generate(
        "connections" => [
          { "rule" => "DomainSuffix", "rulePayload" => "example.com",
            "upload" => 10, "download" => 20 },
          { "rule" => "DomainSuffix", "rulePayload" => "example.com",
            "upload" => 1, "download" => 2 }
        ]
      )
    )
    # RuleStats.fetch drives the client through its private #request,
    # exactly like MihomoClient; mirror that shape here.
    mihomo.define_singleton_method(:request) { |_request| response }
    mihomo.singleton_class.send(:private, :request)
    @application.instance_variable_set(:@mihomo, mihomo)

    result = @application.rule_stats({})

    assert_equal true, result["available"]
    assert_equal 2, result["total"]
    assert_equal 2, result["by_rule"].first["count"]
  end

  def test_state_includes_shadow_warnings_with_rule_ids
    result = @application.state

    warnings = result["shadow_warnings"]
    assert_equal 1, warnings.length
    assert_equal 1, warnings.first["index"]
    assert_equal 0, warnings.first["shadowed_by"]
    assert_equal "shadowed_rule", warnings.first["code"]
    refute_nil warnings.first["id"]
    refute_nil warnings.first["shadowed_by_id"]
  end

  def test_validate_appends_shadow_warning_without_blocking
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    @store.save(snapshot.to_draft, snapshot.digest)

    result = @application.validate({})

    shadow = result["findings"].select { |f| f["code"] == "shadowed_rule" }
    assert_equal 1, shadow.length
    assert_equal "warning", shadow.first["level"]
    assert_equal "warning", shadow.first["severity"]
    assert_equal "rules[1]", shadow.first["path"]
    assert_equal true, result["valid"]
  end

  # An unmanaged MATCH line in the middle of the rules section
  # shadows every managed rule after it.
  def test_state_shadow_warnings_include_unmanaged_match
    File.write(@rules_path, <<~YAML)
      rule-providers:
        SyntheticList:
          type: http
          behavior: classical
          url: "https://example.com/list.yaml"
          path: ./rule_provider/SyntheticList.yaml
          interval: 86400
      rules:
        - DOMAIN,before.example.com,DIRECT
        - MATCH,Proxy
        - DOMAIN,after.example.com,Proxy
    YAML

    warnings = @application.state["shadow_warnings"]

    assert_equal 1, warnings.length
    assert_equal 1, warnings.first["index"]
    assert_nil warnings.first["shadowed_by"]
    assert_equal true, warnings.first["shadowed_by_unmanaged"]
    assert_nil warnings.first["shadowed_by_id"]
    assert_includes warnings.first["message"], "unmanaged"
  end

  def test_provider_health_reports_local_file_freshness
    result = @application.provider_health({})

    row = result["providers"].find { |p| p["name"] == "SyntheticList" }
    refute_nil row
    refute_nil row["updated_at"]
    assert_equal 2, row["entries"]
    assert_equal false, row["stale"]
    assert_equal 86_400, row["interval"]
  end

  def test_backups_list_and_redacted_diff
    list = @application.backups({})
    assert_equal [BACKUP_ID], list["backups"].map { |b| b["id"] }
    assert_operator list["backups"].first["size"], :>, 0

    result = @application.backup_diff({ "id" => BACKUP_ID })
    assert_equal BACKUP_ID, result["id"]
    assert_equal false, result["identical"]
    refute_includes JSON.generate(result), "synthetic-secret"
  end

  def test_backup_diff_and_restore_reject_invalid_id
    ["../escape", "rules-studio-20261220T010203-XYZ", "", nil, 42].each do |id|
      error = assert_raises(OpenclashRulesStudio::Conflict) do
        @application.backup_diff({ "id" => id })
      end
      assert_equal "invalid_backup_id", error.code

      error = assert_raises(OpenclashRulesStudio::Conflict) do
        @application.backup_restore({ "id" => id })
      end
      assert_equal "invalid_backup_id", error.code
    end
    assert_empty @applied

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.backup_restore({ "id" => "rules-studio-20261220T010203-00000000" })
    end
    assert_equal "backup_not_found", error.code
    assert_empty @applied
  end

  def test_backup_restore_goes_through_apply_candidate_path
    result = @application.backup_restore({ "id" => BACKUP_ID })

    assert_equal "success", result["state"]
    assert_equal 1, @applied.length
    candidate = @applied.first
    assert_equal BACKUP_RULES, candidate["rules_text"]
    assert_equal BACKUP_FILTERS, candidate["filters_text"]
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    assert_equal snapshot.digest, candidate["base_digest"]
    assert candidate.key?("draft_revision")
    assert_nil candidate["draft_revision"]
    assert_equal ["Proxy"], candidate["required_groups"]
    # Live files untouched by the stub: the manager owns writing.
    assert_equal LIVE_RULES, File.read(@rules_path)
  end

  def test_backup_restore_binds_existing_draft_revision
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    saved = @store.save(snapshot.to_draft, snapshot.digest)

    @application.backup_restore({ "id" => BACKUP_ID })

    assert_equal saved["revision"], @applied.first["draft_revision"]
  end

  def test_draft_export_is_redacted
    result = @application.draft_export({})

    assert_equal "openclash-rules-studio/draft", result["format"]
    assert_equal false, result["exceeds_import_limit"]
    assert_operator result["size_bytes"], :>, 0
    refute_includes JSON.generate(result), "synthetic-secret"
    assert_equal 3, result["draft"]["rules"].length
    assert_equal 1, result["draft"]["providers"].length
  end

  def test_draft_import_rejects_invalid_payloads
    [nil, "nope", {}, { "draft" => { "rules" => "nope" } },
     { "draft" => { "format" => "other", "version" => 1, "draft" => {} } }].each do |payload|
      error = assert_raises(OpenclashRulesStudio::Conflict) do
        @application.draft_import(payload)
      end
      assert_equal "invalid_draft_import", error.code
    end
    assert_nil @store.read
  end

  # Import goes through the same save gate: a _raw hybrid
  # pointing at ./config.yaml is rejected, not stored.
  def test_draft_import_rejects_raw_hybrid_provider_path
    imported = {
      "rules" => [{ "id" => "r1", "enabled" => true, "type" => "RULE-SET",
                    "payload" => "Evil", "target" => "Proxy",
                    "options" => [] }],
      "providers" => [{ "id" => "p1", "name" => "Evil",
                        "behavior" => "classical", "format" => "text",
                        "path" => "./config.yaml", "extra" => {},
                        "_raw" => nil }],
      "fake_ip_filters" => []
    }
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.draft_import({ "draft" => imported })
    end
    assert_equal "invalid_provider_path", error.code
    assert_nil @store.read
  end

  # End-to-end leak regression: even a draft stored before the
  # save gate existed (written straight to the store here)
  # cannot make RULE-SET testing read ./config.yaml -- draft
  # evaluation is strict-whitelist. The live file keeps loose
  # legacy evaluation, with the matched entry redacted.
  def test_rule_draft_strict_live_loose_redacted
    File.write(File.join(@tmpdir, "config.yaml"),
               "DOMAIN,example.com # password: syntheticsecret123\n")
    evil_provider = { "id" => "p1", "name" => "Evil", "type" => "file",
                      "behavior" => "classical", "format" => "text",
                      "path" => "./config.yaml", "extra" => {},
                      "_raw" => nil }
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    draft = snapshot.to_draft
    draft["providers"] = [evil_provider]
    draft["rules"] = [
      { "id" => "r1", "enabled" => true, "type" => "RULE-SET",
        "payload" => "Evil", "target" => "Proxy", "options" => [] },
      { "id" => "r2", "enabled" => true, "type" => "DOMAIN-SUFFIX",
        "payload" => "example.com", "target" => "Fallback", "options" => [] }
    ]
    @store.save(draft, snapshot.digest)

    result = @application.test_rule({ "input" => "example.com" })
    assert_equal "draft", result["source"]
    assert_equal "Fallback", result["matched"]["target"]
    assert_equal ["rule provider file path is not allowed"],
                 result["preceding_unknowns"].map { |u| u["reason"] }
    refute_includes JSON.generate(result), "syntheticsecret123"

    # Live: same provider in the rules file, no draft. Legacy
    # path still evaluates, secret never returns verbatim.
    @store.discard(@store.read["revision"])
    assert_nil @store.read
    File.write(@rules_path, <<~YAML)
      rule-providers:
        Evil:
          type: file
          behavior: classical
          format: text
          path: ./config.yaml
      rules:
        - RULE-SET,Evil,Proxy
        - MATCH,Fallback
    YAML
    result = @application.test_rule({ "input" => "example.com" })
    assert_equal "live", result["source"]
    assert_equal "Proxy", result["matched"]["target"]
    assert_includes result["matched"]["provider_entry"], "[REDACTED]"
    refute_includes JSON.generate(result), "syntheticsecret123"
  end

  def test_draft_import_saves_draft_without_touching_live
    exported = @application.draft_export({})
    exported["draft"]["rules"] = [
      { "id" => "imported-1", "enabled" => true, "type" => "DOMAIN",
        "payload" => "imported.example", "target" => "DIRECT", "options" => [] }
    ]

    result = @application.draft_import({ "draft" => exported })

    assert_equal true, result["imported"]
    assert_equal 1, result["summary"]["rules"]
    refute_nil result["revision"]
    stored = @store.read
    assert_equal result["revision"], stored["revision"]
    assert_equal "imported.example", stored["rules"].first["payload"]
    # Secret placeholder restored from the live provider source.
    assert_includes stored["providers"].first["url"], "synthetic-secret"
    # Live config is not applied to.
    assert_equal LIVE_RULES, File.read(@rules_path)
    assert_equal LIVE_FILTERS, File.read(@filters_path)
  end

  def test_draft_import_replaces_existing_draft_with_new_revision
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    first = @store.save(snapshot.to_draft, snapshot.digest)
    exported = @application.draft_export({})

    result = @application.draft_import({ "draft" => exported })

    refute_equal first["revision"], result["revision"]
    assert_equal result["revision"], @store.read["revision"]
  end

  # B3: restore refuses a backup whose recorded digest does
  # not match the pair on disk.
  def test_backup_restore_refuses_digest_mismatch
    write_backup(BACKUP_RULES, BACKUP_FILTERS,
                 "before_digest" => "0" * 64)

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.backup_restore({ "id" => BACKUP_ID })
    end

    assert_equal "backup_digest_mismatch", error.code
    assert_empty @applied
  end

  # B3: restore runs Validator static checks -- private
  # provider URL (SSRF), escaping provider path and duplicate
  # providers never reach the apply candidate.
  def test_backup_restore_refuses_static_validation_failures
    cases = {
      "private_url" => BACKUP_RULES.sub(
        "https://example.com/list.yaml?token=synthetic-secret",
        "http://127.0.0.1:9090/list.yaml"
      ),
      "invalid_provider_path" => BACKUP_RULES.sub(
        "./rule_provider/SyntheticList.yaml",
        "./rule_provider/../../escape.yaml"
      ),
      "duplicate" => BACKUP_RULES.sub(
        "rules:",
        "  SyntheticList:\n    type: file\n    behavior: domain\n" \
        "    path: ./rule_provider/SyntheticList.yaml\nrules:"
      )
    }
    cases.each do |label, rules|
      write_backup(rules, BACKUP_FILTERS,
                   "before_digest" => Digest::SHA256.hexdigest(
                     "#{rules}\0#{BACKUP_FILTERS}"
                   ))
      error = assert_raises(OpenclashRulesStudio::Conflict, label) do
        @application.backup_restore({ "id" => BACKUP_ID })
      end
      assert_equal "backup_invalid", error.code, label
    end
    assert_empty @applied
  end

  # Import must not discard a stale draft's secret sources:
  # a provider added only in the stale draft round-trips its
  # placeholder credentials through the import.
  def test_draft_import_preserves_stale_draft_secret_sources
    stale_provider = {
      "id" => "provider-new", "name" => "NewList", "type" => "http",
      "behavior" => "classical",
      "url" => "https://new.example/list.yaml?token=synthetic-new",
      "extra" => {"header" => {"Authorization" => ["Bearer synthetic-new"]}}
    }
    @store.save(
      {"rules" => [], "providers" => [stale_provider],
       "fake_ip_filters" => []},
      "stale-base-digest"
    )
    imported = {
      "format" => "openclash-rules-studio/draft", "version" => 1,
      "draft" => {
        "rules" => [],
        "providers" => [{
          "id" => "provider-new", "name" => "NewList", "type" => "http",
          "behavior" => "classical",
          "url" => "https://new.example/list.yaml",
          "url_redacted" => true,
          "extra" => {"header" => {"Authorization" => ["[REDACTED]"]}}
        }],
        "fake_ip_filters" => []
      }
    }

    @application.draft_import({ "draft" => imported })

    stored = @store.read
    assert_equal "https://new.example/list.yaml?token=synthetic-new",
                 stored["providers"].first["url"]
    assert_equal ["Bearer synthetic-new"],
                 stored["providers"].first["extra"]["header"]["Authorization"]
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    assert_equal snapshot.digest, stored["base_digest"]
  end

  # Import bound to the confirmed draft revision refuses to
  # overwrite a concurrent autosave.
  def test_draft_import_revision_binding
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    saved = @store.save(snapshot.to_draft, snapshot.digest)
    exported = @application.draft_export({})

    [{ "revision" => "stale-revision" }, { "revision" => nil },
     { "base_revision" => "stale-revision" }].each do |binding|
      error = assert_raises(OpenclashRulesStudio::Conflict) do
        @application.draft_import({ "draft" => exported }.merge(binding))
      end
      assert_equal "draft_revision", error.code
      assert_equal saved["revision"], @store.read["revision"]
    end

    result = @application.draft_import(
      { "draft" => exported, "revision" => saved["revision"] }
    )
    assert_equal true, result["imported"]
    refute_equal saved["revision"], result["revision"]
  end

  # B1 integration: an import pairing the live provider's
  # identity with a foreign URL does not restore its secret.
  def test_draft_import_placeholder_injection_stripped
    exported = @application.draft_export({})
    provider = exported["draft"]["providers"].first
    provider["url"] = "https://evil.example/list.yaml"
    provider["url_redacted"] = true
    provider["extra"] = {"header" => {"Authorization" => ["[REDACTED]"]}}

    @application.draft_import({ "draft" => exported })

    stored = @store.read
    assert_equal "https://evil.example/list.yaml",
                 stored["providers"].first["url"]
    refute_includes JSON.generate(stored), "synthetic-secret"
  end

  def test_draft_import_rejects_duplicate_rule_ids
    imported = {
      "rules" => [
        {"id" => "dup", "type" => "DOMAIN", "payload" => "a.example",
         "target" => "DIRECT"},
        {"id" => "dup", "type" => "DOMAIN", "payload" => "b.example",
         "target" => "DIRECT"}
      ],
      "providers" => [], "fake_ip_filters" => []
    }

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.draft_import({ "draft" => imported })
    end
    assert_equal "invalid_draft_import", error.code
    assert_nil @store.read
  end

  def test_rule_stats_response_is_capped
    connections = (1..1_005).map do |i|
      {"rule" => "Domain", "rulePayload" => "host#{i}.example",
       "upload" => 1, "download" => 1}
    end
    mihomo = Object.new
    response = Struct.new(:code, :body).new(
      "200", JSON.generate("connections" => connections)
    )
    mihomo.define_singleton_method(:request) { |_request| response }
    mihomo.singleton_class.send(:private, :request)
    @application.instance_variable_set(:@mihomo, mihomo)

    result = @application.rule_stats({})

    assert_equal 1_005, result["total"]
    assert_equal true, result["truncated"]
    assert_equal OpenclashRulesStudio::Application::MAX_RULE_STATS_ROWS,
                 result["by_rule"].length
  end

  def test_provider_health_scan_is_capped
    providers = (1..300).map do |i|
      {"id" => "p#{i}", "name" => "P#{i}", "type" => "inline",
       "behavior" => "domain", "payload" => ["+.example.com"],
       "extra" => {}}
    end
    @store.save(
      {"rules" => [], "providers" => providers, "fake_ip_filters" => []},
      "any-digest"
    )

    result = @application.provider_health({})

    assert_equal 300, result["total"]
    assert_equal true, result["truncated"]
    assert_equal(
      OpenclashRulesStudio::Application::MAX_PROVIDER_HEALTH_PROVIDERS,
      result["providers"].length
    )
  end

  # RuleStats' input cap and ProviderHealth's byte budget surface
  # through the application layer's truncated flags, not just the
  # row-count/provider-count caps applied there.
  def test_rule_stats_input_truncation_propagates
    stats = {
      available: true, total: 100_000, truncated: true,
      by_rule: [{rule: "MATCH", type: "MATCH", count: 100_000,
                 upload: 0, download: 0}]
    }
    OpenclashRulesStudio::RuleStats.stub(:fetch, stats) do
      result = @application.rule_stats({})
      assert_equal true, result["truncated"]
      assert_equal 1, result["by_rule"].length
    end
  end

  def test_provider_health_row_truncation_propagates
    rows = [{name: "SyntheticList", updated_at: nil, entries: 3,
             stale: false, interval: nil, truncated: true}]
    OpenclashRulesStudio::ProviderHealth.stub(
      :report, ->(*_args) { rows }
    ) do
      result = @application.provider_health({})
      assert_equal true, result["truncated"]
      assert_equal true, result["providers"].first["truncated"]
      assert_equal 3, result["providers"].first["entries"]
    end
  end

  def stub_mihomo_refresh(result)
    refreshed = []
    mihomo = @application.instance_variable_get(:@mihomo)
    mihomo.define_singleton_method(:refresh_rule_provider) do |name|
      refreshed << name
      result
    end
    refreshed
  end

  def test_provider_refresh_live_provider_success
    refreshed = stub_mihomo_refresh(
      { "ok" => true, "name" => "SyntheticList", "status" => 204 }
    )
    result = @application.provider_refresh({ "name" => "SyntheticList" })

    assert_equal ["SyntheticList"], refreshed
    assert_equal({ "name" => "SyntheticList", "refreshed" => true,
                   "status" => 204 }, result)
  end

  def test_provider_refresh_accepts_draft_only_provider
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    draft = snapshot.to_draft
    draft["providers"] << {
      "name" => "DraftOnly", "type" => "http", "behavior" => "domain",
      "url" => "https://example.com/draft.yaml",
      "path" => "./rule_provider/DraftOnly.yaml", "interval" => 3600
    }
    @store.save(draft, snapshot.digest)
    refreshed = stub_mihomo_refresh(
      { "ok" => false, "code" => "provider_not_found", "status" => 404,
        "message" => "controller does not know it" }
    )

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.provider_refresh({ "name" => "DraftOnly" })
    end
    assert_equal ["DraftOnly"], refreshed
    assert_equal "provider_not_found", error.code
  end

  def test_provider_refresh_rejects_unknown_and_invalid_names
    refreshed = stub_mihomo_refresh({ "ok" => true, "status" => 204 })

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.provider_refresh({ "name" => "NotAProvider" })
    end
    assert_equal "unknown_provider", error.code

    # Exact match only: no trimming/case folding into a real name.
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.provider_refresh({ "name" => " syntheticlist " })
    end
    assert_equal "unknown_provider", error.code

    [nil, "", 42, "bad\x01name"].each do |bad|
      error = assert_raises(OpenclashRulesStudio::Conflict) do
        @application.provider_refresh({ "name" => bad })
      end
      assert_equal "invalid_provider_name", error.code, bad.inspect
    end
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.provider_refresh(nil)
    end
    assert_equal "invalid_provider_name", error.code
    assert_empty refreshed
  end

  # M-B2: "." / ".." are refused at the refresh entry even when
  # a draft/live config carries such a provider name -- they are
  # dot segments in the controller URL, not refreshable names.
  def test_provider_refresh_rejects_dot_segment_names
    snapshot = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path).load
    draft = snapshot.to_draft
    draft["providers"] += [
      { "name" => ".", "type" => "http", "behavior" => "domain",
        "url" => "https://example.com/dot.yaml" },
      { "name" => "..", "type" => "http", "behavior" => "domain",
        "url" => "https://example.com/dotdot.yaml" }
    ]
    @store.save(draft, snapshot.digest)
    refreshed = stub_mihomo_refresh({ "ok" => true, "status" => 204 })

    [".", ".."].each do |name|
      error = assert_raises(OpenclashRulesStudio::Conflict, name) do
        @application.provider_refresh({ "name" => name })
      end
      assert_equal "invalid_provider_name", error.code, name
    end
    assert_empty refreshed
  end

  def test_provider_refresh_surfaces_controller_error_code
    stub_mihomo_refresh(
      { "ok" => false, "code" => "controller_unavailable", "status" => nil,
        "message" => "Mihomo controller is not reachable" }
    )
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.provider_refresh({ "name" => "SyntheticList" })
    end
    assert_equal "controller_unavailable", error.code
    assert_includes error.message, "not reachable"
  end

  def test_provider_search_live_providers
    result = @application.provider_search({ "query" => "example.com" })

    assert_equal "example.com", result["query"]
    assert_equal ["DOMAIN-SUFFIX,example.com", "DOMAIN,www.example.com"],
                 result["results"].map { |row| row["entry"] }
    assert_equal ["SyntheticList"], result["results"].map { |r| r["provider"] }.uniq
    assert_equal ["classical"], result["results"].map { |r| r["behavior"] }.uniq
    assert_equal false, result["truncated"]

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @application.provider_search({ "query" => "  " })
    end
    assert_equal "invalid_query", error.code
  end

  def test_check_update_includes_capped_release_notes
    body = "## Changes\r\n- synthetic fix\x01\n" + ("x" * 9_000)
    release = {
      "tag_name" => "v99.0.0",
      "html_url" => "https://github.com/#{OpenclashRulesStudio::REPOSITORY}/releases/tag/v99.0.0",
      "published_at" => "2026-12-21T00:00:00Z",
      "body" => body,
      "assets" => [{ "name" => "pkg.apk" }, "junk"]
    }
    @application.define_singleton_method(:fetch_latest_release_json) do
      [200, JSON.generate(release)]
    end

    result = @application.check_update

    assert_equal "update_available", result["status"]
    assert_equal "99.0.0", result["latest"]
    assert_equal ["pkg.apk"], result["assets"]
    assert_equal true, result["notes_truncated"]
    assert_equal OpenclashRulesStudio::Application::MAX_RELEASE_NOTES_CHARS,
                 result["notes"].length
    assert result["notes"].start_with?("## Changes\n- synthetic fix\n")
    refute_includes result["notes"], "\x01"
    refute_includes result["notes"], "\r"
  end

  def test_check_update_notes_short_body_and_unavailable_shape
    release = {
      "tag_name" => "v0.0.1",
      "html_url" => "https://example.com/elsewhere",
      "body" => "short notes",
      "assets" => []
    }
    @application.define_singleton_method(:fetch_latest_release_json) do
      [200, JSON.generate(release)]
    end
    result = @application.check_update
    assert_equal "short notes", result["notes"]
    assert_equal false, result["notes_truncated"]
    # A release_url outside this repository is not passed through.
    assert_nil result["release_url"]

    @application.define_singleton_method(:fetch_latest_release_json) do
      [404, ""]
    end
    result = @application.check_update
    assert_equal "unavailable", result["status"]
    assert_equal "", result["notes"]
    assert_equal false, result["notes_truncated"]
  end

  # M-B3: the direct Net::HTTP route streams under the same
  # 1 MiB cap as the proxy curl route and a total monotonic
  # deadline, instead of buffering response.body unbounded.
  def stub_direct_release_fetch(code, chunks, captured = {})
    response = Struct.new(:code, :chunks) do
      def read_body
        chunks.each { |chunk| yield chunk }
      end
    end.new(code.to_s, chunks)
    http = Object.new
    http.define_singleton_method(:read_timeout=) do |value|
      captured[:read_timeout] = value
      (captured[:read_timeouts] ||= []) << value
    end
    http.define_singleton_method(:request) do |request, &block|
      captured[:request] = request
      block.call(response)
      response
    end
    fake_start = lambda do |*_args, **_kwargs, &block|
      block.call(http)
    end
    fake_start
  end

  def test_check_update_direct_fetch_streams_within_cap
    release = { "tag_name" => "v99.0.0", "body" => "notes", "assets" => [] }
    json = JSON.generate(release)
    captured = {}
    @application.define_singleton_method(:proxy_latest_release_json) { |_deadline = nil| nil }
    Net::HTTP.stub(:start,
                   stub_direct_release_fetch(200, [json[0, 10], json[10..-1]],
                                             captured)) do
      code, body = @application.fetch_latest_release_json
      assert_equal 200, code
      assert_equal json, body
    end
    # Remaining-deadline read timeout was applied (<= total).
    assert_operator captured[:read_timeout], :<=,
                    OpenclashRulesStudio::Application::MAX_RELEASE_FETCH_SECONDS
    assert_operator captured[:read_timeout], :>, 0
  end

  def test_check_update_direct_fetch_rejects_oversized_body
    cap = OpenclashRulesStudio::Application::MAX_RELEASE_JSON_BYTES
    assert_equal 1024 * 1024, cap
    chunks = ["x" * (cap / 2), "x" * (cap / 2), "x"]
    @application.define_singleton_method(:proxy_latest_release_json) { |_deadline = nil| nil }
    Net::HTTP.stub(:start, stub_direct_release_fetch(200, chunks)) do
      error = assert_raises(
        OpenclashRulesStudio::Application::ReleaseFetchLimit
      ) { @application.fetch_latest_release_json }
      assert_includes error.message, "size limit"
    end

    # Exactly at the cap is allowed.
    Net::HTTP.stub(:start,
                   stub_direct_release_fetch(200, ["x" * (cap / 2),
                                                   "x" * (cap / 2)])) do
      code, body = @application.fetch_latest_release_json
      assert_equal 200, code
      assert_equal cap, body.bytesize
    end
  end

  def test_check_update_direct_fetch_deadline_bounds_slow_trickle
    # monotonic calls: deadline, remaining, pre-request shrink,
    # then the shrink after the first chunk jumps past it.
    times = [0.0, 0.0, 0.0, 100.0]
    @application.define_singleton_method(:monotonic_now) do
      times.length > 1 ? times.shift : times.first
    end
    @application.define_singleton_method(:proxy_latest_release_json) { |_deadline = nil| nil }
    Net::HTTP.stub(:start,
                   stub_direct_release_fetch(200, ["{}", "{}", "{}"])) do
      error = assert_raises(
        OpenclashRulesStudio::Application::ReleaseFetchLimit
      ) { @application.fetch_latest_release_json }
      assert_includes error.message, "deadline"
    end
  end

  def test_check_update_oversized_direct_falls_back_to_proxy
    cap = OpenclashRulesStudio::Application::MAX_RELEASE_JSON_BYTES
    release = { "tag_name" => "v99.0.0", "body" => "via proxy",
                "assets" => [] }
    @application.define_singleton_method(:proxy_latest_release_json) do |_deadline = nil|
      [200, JSON.generate(release)]
    end
    Net::HTTP.stub(:start,
                   stub_direct_release_fetch(200, ["x" * (cap + 1)])) do
      result = @application.check_update
      assert_equal "update_available", result["status"]
      assert_equal "via proxy", result["notes"]
    end
  end

  # Trickle bound: read_timeout is re-shrunk to the remaining
  # deadline after every chunk (10 -> 7 -> 4 -> 1), so a chunk
  # arriving just before the deadline cannot arm the next read
  # with a fresh full timeout. The proxy fallback receives the
  # same deadline, not a new budget.
  def test_check_update_read_timeout_shrinks_each_chunk
    # monotonic calls: deadline, remaining, pre-request shrink,
    # then one shrink per chunk.
    times = [0.0, 0.0, 0.0, 3.0, 6.0, 9.0, 10.5]
    @application.define_singleton_method(:monotonic_now) do
      times.length > 1 ? times.shift : times.first
    end
    captured = {}
    proxy_deadline = nil
    @application.define_singleton_method(:proxy_latest_release_json) do |deadline = nil|
      proxy_deadline = deadline
      nil
    end
    Net::HTTP.stub(:start,
                   stub_direct_release_fetch(200, ["{}", "{}", "{}", "{}"],
                                             captured)) do
      error = assert_raises(
        OpenclashRulesStudio::Application::ReleaseFetchLimit
      ) { @application.fetch_latest_release_json }
      assert_includes error.message, "deadline"
    end
    assert_equal [10.0, 7.0, 4.0, 1.0], captured[:read_timeouts]
    assert_equal 10.0, proxy_deadline
  end

  # Header trickle: real Net::HTTP reads status/headers inside
  # http.request, before the block, and readuntil re-arms the
  # full read_timeout per byte -- a 0.1s/byte header drip
  # against a 0.6s budget would run ~7s (the whole header) if
  # only read_timeout bounded it. The worker-thread deadline
  # must cut it at the budget, close the socket (the server
  # sees the disconnect and its thread ends), and leak no
  # thread.
  def test_check_update_direct_fetch_deadline_bounds_header_drip
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server_thread = Thread.new do
      client = server.accept
      begin
        while (line = client.gets) && line != "\r\n"
        end
        headers = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n" \
                  "X-Pad: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n\r\n{}"
        headers.each_char do |char|
          client.write(char)
          sleep 0.1
        end
      rescue IOError, Errno::EPIPE, Errno::ECONNRESET
        # Client socket closed at the deadline: expected.
      ensure
        client.close rescue nil
      end
    end
    threads_before = Thread.list
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    begin
      error = assert_raises(
        OpenclashRulesStudio::Application::ReleaseFetchLimit
      ) do
        @application.send(
          :direct_release_fetch, started + 0.6,
          host: "127.0.0.1", port: port, use_ssl: false, path: "/latest"
        )
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_includes error.message, "deadline"
      # Cut at the 0.6s budget (plus bounded cleanup), nowhere
      # near the ~7s the drip would otherwise take.
      assert_operator elapsed, :>=, 0.5
      assert_operator elapsed, :<, 2.5
      # Socket really closed: the dripping server thread ends
      # on EPIPE/reset instead of dripping to completion.
      refute_nil server_thread.join(3), "server saw the disconnect"
      # Net::HTTP's open_timeout spawns the shared Timeout
      # stdlib watchdog thread, which sleeps forever by design;
      # it is not our worker.
      leaked = (Thread.list - threads_before).select do |thread|
        thread.alive? && thread.name != "Timeout stdlib thread"
      end
      assert_empty leaked, "no worker thread leaked"
    ensure
      server.close rescue nil
      server_thread.kill
      server_thread.join(1)
    end
  end

  # Deadline backstop: a worker stuck where finishing the
  # connection cannot reach it (here a request that simply
  # sleeps, with no started?/finish to close) is killed after
  # the bounded cleanup grace, so the caller still returns
  # promptly and no thread leaks.
  def test_check_update_direct_fetch_kills_stuck_worker
    http = Object.new
    http.define_singleton_method(:read_timeout=) { |_value| }
    http.define_singleton_method(:request) { |_request, &_block| sleep 30 }
    fake_start = lambda do |*_args, **_kwargs, &block|
      block.call(http)
    end
    threads_before = Thread.list
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Net::HTTP.stub(:start, fake_start) do
      error = assert_raises(
        OpenclashRulesStudio::Application::ReleaseFetchLimit
      ) do
        @application.send(:direct_release_fetch, started + 0.3)
      end
      assert_includes error.message, "deadline"
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    # 0.3 budget + 0.5 finish grace, then kill: well under the
    # 30s the worker would have slept.
    assert_operator elapsed, :<, 2.5
    leaked = (Thread.list - threads_before).select do |thread|
      thread.alive? && thread.name != "Timeout stdlib thread"
    end
    assert_empty leaked, "stuck worker was killed, not leaked"
  end

  # Combined budget: the proxy route gets only the time left
  # until the shared deadline as curl --max-time/--connect-
  # timeout and as the command kill timer; an expired deadline
  # never starts curl.
  def test_check_update_proxy_uses_remaining_deadline_only
    @application.define_singleton_method(:monotonic_now) { 7.0 }
    mihomo = @application.instance_variable_get(:@mihomo)
    mihomo.define_singleton_method(:config_paths) { [] }
    captured = {}
    status = Struct.new(:success?).new(true)
    result = Struct.new(:output, :status).new("{}\n200", status)
    runner = lambda do |*args, timeout:|
      captured[:args] = args
      captured[:timeout] = timeout
      result
    end
    OpenclashRulesStudio::ControllerConfig.stub(
      :proxy_candidates, [["http", 7890]]
    ) do
      OpenclashRulesStudio::Runtime.stub(:command_capture, runner) do
        code, body = @application.send(:proxy_latest_release_json, 10.0)
        assert_equal 200, code
        assert_equal "{}", body
      end
    end
    args = captured[:args]
    assert_in_delta 3.0, args[args.index("--max-time") + 1].to_f, 0.001
    assert_in_delta 3.0, args[args.index("--connect-timeout") + 1].to_f, 0.001
    assert_in_delta 3.0, captured[:timeout], 0.001

    called = false
    OpenclashRulesStudio::Runtime.stub(
      :command_capture, ->(*_args, timeout:) { called = true }
    ) do
      assert_nil @application.send(:proxy_latest_release_json, 6.9)
    end
    assert_equal false, called
  end

  private

  def write_backup(rules, filters, metadata)
    directory = File.join(@backup_root, BACKUP_ID)
    File.write(File.join(directory, "openclash_custom_rules.list"), rules)
    File.write(
      File.join(directory, "openclash_custom_fake_filter.list"), filters
    )
    File.write(
      File.join(directory, "metadata.json"),
      JSON.generate({"created_at" => "2026-12-20T01:02:03Z"}.merge(metadata))
    )
  end

  def build_application
    application = OpenclashRulesStudio::Application.allocate
    application.instance_variable_set(
      :@editor,
      OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path)
    )
    application.instance_variable_set(:@draft_store, @store)
    application.instance_variable_set(:@validator, OpenclashRulesStudio::Validator.new)
    application.instance_variable_set(:@diff_builder, OpenclashRulesStudio::DiffBuilder.new)
    mihomo = Object.new
    def mihomo.groups
      [{ "name" => "Proxy", "type" => "Selector" }]
    end

    def mihomo.groups_result
      [[{ "name" => "Proxy", "type" => "Selector" }], true]
    end
    # Unreachable controller: RuleStats.fetch must degrade, not raise.
    def mihomo.request(_request)
      nil
    end
    mihomo.singleton_class.send(:private, :request)
    application.instance_variable_set(:@mihomo, mihomo)

    backup_root = @backup_root
    application.define_singleton_method(:backup_dir) { backup_root }
    config_path = File.join(@config_dir, "config.yaml")
    application.define_singleton_method(:runtime_config_path) { config_path }

    applied = @applied
    manager = Object.new
    manager.define_singleton_method(:with_draft_edit_lock) { |&block| block.call }
    manager.define_singleton_method(:acquire_lock) { true }
    manager.define_singleton_method(:lock_held?) { true }
    manager.define_singleton_method(:lock_token) { "test-token" }
    manager.define_singleton_method(:release_lock) { |unlock: true| true }
    manager.define_singleton_method(:update_status) { |*_args| true }
    manager.define_singleton_method(:apply_locked) do |candidate|
      applied << candidate
      { "state" => "success" }
    end
    application.define_singleton_method(:manager) { manager }
    # Synchronous apply path in tests (no fork).
    application.define_singleton_method(:fork_apply_child) { |_mgr, _candidate| nil }
    application
  end
end
