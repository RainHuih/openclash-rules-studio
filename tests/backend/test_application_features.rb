require_relative "test_helper"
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
    @config_dir = File.join(@tmpdir, "config")
    FileUtils.mkdir_p(File.join(@config_dir, "rule_provider"))
    File.write(
      File.join(@config_dir, "rule_provider", "SyntheticList.yaml"),
      "payload:\n  - DOMAIN-SUFFIX,example.com\n  - DOMAIN,www.example.com\n"
    )
    @store = OpenclashRulesStudio::DraftStore.new(File.join(@tmpdir, "state"))
    @applied = []
    @application = build_application
  end

  def teardown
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

  private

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
