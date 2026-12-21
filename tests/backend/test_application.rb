require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/application"

class ApplicationTest < Minitest::Test
  def test_library_returns_the_online_catalog_payload
    application = OpenclashRulesStudio::Application.allocate
    catalog = Object.new
    catalog.define_singleton_method(:fetch) { {"repository" => "blackmatrix7/ios_rule_script", "items" => []} }
    application.instance_variable_set(:@library_catalog, catalog)

    result = application.library({})

    assert_equal "blackmatrix7/ios_rule_script", result["repository"]
  end

  def test_only_changed_providers_are_requested_for_refresh
    application = OpenclashRulesStudio::Application.allocate
    before = {
      "providers" => [
        provider("Unchanged", "https://example.com/unchanged.yaml"),
        provider("Changed", "https://example.com/old.yaml"),
        provider("Removed", "https://example.com/removed.yaml")
      ]
    }
    after = {
      "providers" => [
        provider("Unchanged", "https://example.com/unchanged.yaml"),
        provider("Changed", "https://example.com/new.yaml"),
        provider("Added", "https://example.com/added.yaml")
      ]
    }

    names = application.send(:changed_provider_names, before, after)

    assert_equal %w[Changed Added], names
  end

  def test_redacted_file_provider_does_not_gain_a_null_url
    application = OpenclashRulesStudio::Application.allocate
    draft = {
      "providers" => [
        {
          "id" => "file",
          "name" => "File",
          "type" => "file",
          "behavior" => "classical",
          "format" => "yaml",
          "path" => "./rule_provider/File.yaml",
          "extra" => {}
        }
      ]
    }
    source = JSON.parse(JSON.generate(draft))

    restored = application.send(:restore_provider_secrets, draft, source["providers"])

    refute restored["providers"].first.key?("url")
  end

  def test_redacted_provider_extra_restores_source_secrets
    application = OpenclashRulesStudio::Application.allocate
    source = {
      "id" => "http",
      "name" => "HTTP",
      "type" => "http",
      "extra" => {"header" => {"Authorization" => ["Bearer secret"]}}
    }
    incoming = {
      "providers" => [
        {
          "id" => "http",
          "name" => "HTTP",
          "type" => "http",
          "extra" => {"header" => {"Authorization" => ["[REDACTED]"]}}
        }
      ]
    }

    restored = application.send(:restore_provider_secrets, incoming, [source])

    assert_equal(
      {"header" => {"Authorization" => ["Bearer secret"]}},
      restored["providers"].first["extra"]
    )
    refute_includes JSON.generate(restored), "[REDACTED]"
  end

  def test_user_edited_provider_url_is_not_replaced_by_redacted_source
    application = OpenclashRulesStudio::Application.allocate
    source = {
      "id" => "http",
      "name" => "HTTP",
      "type" => "http",
      "url" => "https://example.com/rules.yaml?token=secret"
    }
    incoming = {
      "providers" => [
        {
          "id" => "http",
          "name" => "HTTP",
          "type" => "http",
          "url" => "https://new.example/rules.yaml",
          "url_redacted" => true
        }
      ]
    }

    restored = application.send(:restore_provider_secrets, incoming, [source])

    assert_equal "https://new.example/rules.yaml", restored["providers"].first["url"]
  end

  def test_save_draft_rejects_missing_or_stale_base_digest
    application, _store, _tmpdir = build_application
    draft = {"rules" => [], "providers" => [], "fake_ip_filters" => []}

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.save_draft({"revision" => nil, "draft" => draft})
    end
    assert_equal "stale_draft", error.code

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.save_draft({"revision" => nil, "base_digest" => "other", "draft" => draft})
    end
    assert_equal "stale_draft", error.code
  end

  def test_save_draft_ignores_client_unmanaged_and_redacts_response
    application, store, _tmpdir = build_application
    draft = {
      "rules" => [],
      "providers" => [{
        "id" => "new", "name" => "New", "type" => "http",
        "behavior" => "classical", "format" => "yaml",
        "url" => "https://example.com/New.yaml?token=secret-value",
        "path" => "./rule_provider/New.yaml", "interval" => 3600, "extra" => {}
      }],
      "fake_ip_filters" => [],
      "unmanaged" => {"suffix" => ["injected: true"]}
    }

    saved = application.save_draft(
      {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
    )

    refute_includes JSON.generate(saved), "secret-value"
    assert_equal true, saved["providers"].first["url_redacted"]
    stored = store.read
    assert_equal "https://example.com/New.yaml?token=secret-value",
                 stored["providers"].first["url"]
    assert_equal [], stored["unmanaged"]["suffix"],
                 "unmanaged layout must come from the server snapshot"

    # Re-saving the redacted form must not lose the new provider's secret.
    resaved_draft = JSON.parse(JSON.generate(saved))
    application.save_draft(
      {"revision" => saved["revision"], "base_digest" => "digest-1", "draft" => resaved_draft}
    )
    assert_equal "https://example.com/New.yaml?token=secret-value",
                 store.read["providers"].first["url"]
  end

  # Save shape gate: malformed/oversized/deep/non-finite drafts are
  # structured conflicts, never core crashes or unserialisable
  # stored drafts.
  def test_save_draft_rejects_bad_shapes
    application, _store, _tmpdir = build_application
    bad_drafts = [
      [],
      "draft",
      {"rules" => {}, "providers" => [], "fake_ip_filters" => []},
      {"rules" => ["DOMAIN,a,DIRECT"], "providers" => [],
       "fake_ip_filters" => []},
      {"rules" => [], "providers" => [{"name" => "P", "extra" => "x"}],
       "fake_ip_filters" => []},
      {"rules" => [], "fake_ip_filters" => [],
       "providers" => [{"name" => "P", "interval" => Float::INFINITY}]},
      {"rules" => [], "fake_ip_filters" => [],
       "providers" => [{"name" => "P",
                        "extra" => {"deep" => nest_arrays(150)}}]}
    ]
    bad_drafts.each do |draft|
      error = assert_raises(OpenclashRulesStudio::Conflict, draft.inspect[0, 80]) do
        application.save_draft(
          {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
        )
      end
      assert_equal "invalid_draft_shape", error.code
    end

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.save_draft({"revision" => nil, "base_digest" => "digest-1"})
    end
    assert_equal "invalid_draft_shape", error.code
  end

  # B1: a draft cannot even store a provider with an unsafe
  # path/format/type for a later provider search to read.
  def test_save_draft_rejects_unsafe_provider_fields
    application, _store, _tmpdir = build_application
    base = {"name" => "P", "type" => "file", "behavior" => "domain",
            "format" => "yaml", "path" => "./rule_provider/P.yaml",
            "extra" => {}}
    cases = {
      "invalid_provider_path" => [
        base.merge("path" => "./config.yaml"),
        base.merge("path" => "./custom/P.yaml"),
        base.merge("path" => "./rule_provider/sub/P.yaml"),
        base.merge("path" => "./rule_provider/P.json"),
        base.merge("path" => "../P.yaml"),
        base.merge("path" => "/etc/openclash/config.yaml"),
        base.merge("type" => "inline", "path" => "./config.yaml",
                   "payload" => ["example.com"])
      ],
      "invalid_provider_type" => [
        base.merge("type" => "evil"),
        base.merge("type" => ""),
        base.merge("type" => 42)
      ],
      "invalid_format" => [
        base.merge("format" => "evil"),
        base.merge("format" => ["yaml"])
      ]
    }
    cases.each do |code, providers|
      providers.each do |provider|
        draft = {"rules" => [], "providers" => [provider],
                 "fake_ip_filters" => []}
        error = assert_raises(OpenclashRulesStudio::Conflict,
                              provider.inspect) do
          application.save_draft(
            {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
          )
        end
        assert_equal code, error.code, provider.inspect
      end
    end
  end

  # _raw bypass: a hybrid provider carrying known fields next
  # to _raw (even nil) renders as a normal provider, so the
  # save gate must judge its type/format/path -- the exact
  # {behavior: classical, format: text, path: ./config.yaml}
  # shape that leaked config lines through RULE-SET testing.
  def test_save_draft_rejects_raw_hybrid_provider_fields
    application, _store, _tmpdir = build_application
    cases = {
      "invalid_provider_path" => [
        {"name" => "Evil", "behavior" => "classical", "format" => "text",
         "path" => "./config.yaml", "extra" => {}, "_raw" => nil},
        {"name" => "Evil", "type" => "file", "behavior" => "classical",
         "format" => "text", "path" => "./config.yaml",
         "extra" => {}, "_raw" => "justastring"}
      ],
      "invalid_provider_type" => [
        {"name" => "Evil", "type" => "evil", "behavior" => "domain",
         "path" => "./rule_provider/Evil.yaml", "extra" => {}, "_raw" => nil}
      ],
      "invalid_format" => [
        {"name" => "Evil", "type" => "file", "behavior" => "domain",
         "format" => "evil", "path" => "./rule_provider/Evil.yaml",
         "extra" => {}, "_raw" => nil}
      ]
    }
    cases.each do |code, providers|
      providers.each do |provider|
        draft = {"rules" => [], "providers" => [provider],
                 "fake_ip_filters" => []}
        error = assert_raises(OpenclashRulesStudio::Conflict,
                              provider.inspect) do
          application.save_draft(
            {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
          )
        end
        assert_equal code, error.code, provider.inspect
      end
    end

    # Pure _raw (no known fields) and a hybrid whose fields are
    # all legitimate stay saveable; the validator still blocks
    # apply for the shape.
    providers = [
      {"name" => "RawNil", "extra" => {}, "_raw" => nil},
      {"name" => "Hybrid", "type" => "file", "behavior" => "domain",
       "format" => "yaml", "path" => "./rule_provider/Hybrid.yaml",
       "extra" => {}, "_raw" => nil}
    ]
    draft = {"rules" => [], "providers" => providers, "fake_ip_filters" => []}
    saved = application.save_draft(
      {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
    )
    assert_equal providers.length, saved["providers"].length
  end

  def test_save_draft_accepts_legitimate_provider_fields
    application, _store, _tmpdir = build_application
    providers = [
      {"name" => "Text", "type" => "http", "behavior" => "domain",
       "format" => "text", "url" => "https://example.com/list.txt",
       "path" => "./rule_provider/Text.txt", "extra" => {}},
      {"name" => "Proxy", "type" => "file", "behavior" => "domain",
       "path" => "/etc/openclash/proxy_provider/Proxy.yml", "extra" => {}},
      {"name" => "Inline", "type" => "inline", "behavior" => "domain",
       "payload" => ["example.com"], "extra" => {}},
      # Absent type/format/path stay saveable (validator gates
      # apply); _raw is preserved verbatim from the live file.
      {"name" => "Bare", "extra" => {}},
      {"name" => "Raw", "extra" => {}, "_raw" => "justastring"}
    ]
    draft = {"rules" => [], "providers" => providers, "fake_ip_filters" => []}
    saved = application.save_draft(
      {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
    )
    assert_equal providers.length, saved["providers"].length
  end

  # A stored/snapshot draft carrying a non-finite number must not
  # crash state JSON generation.
  def test_public_draft_sanitizes_non_finite_numbers
    application = OpenclashRulesStudio::Application.allocate
    draft = {
      "rules" => [], "fake_ip_filters" => [],
      "providers" => [{"id" => "p", "name" => "P",
                       "interval" => Float::INFINITY, "extra" => {}}]
    }

    public = application.send(:public_draft, draft)

    assert_equal ".inf", public["providers"].first["interval"]
    assert JSON.generate(public)
  end

  def test_discard_draft_requires_revision
    application, _store, _tmpdir = build_application
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.discard_draft({})
    end
    assert_equal "draft_revision", error.code
  end

  def test_preview_candidate_is_redacted
    application = OpenclashRulesStudio::Application.allocate
    store = Object.new
    def store.read
      {"revision" => "rev-1", "rules" => [], "providers" => [], "fake_ip_filters" => []}
    end
    def store.check_base(_digest)
      true
    end
    editor = Object.new
    snapshot = Struct.new(:digest, :providers, :unmanaged, keyword_init: true)
                     .new(digest: "d", providers: [], unmanaged: {})
    snapshot.define_singleton_method(:to_draft) do
      {"rules" => [], "providers" => [], "fake_ip_filters" => [], "unmanaged" => {}}
    end
    editor.define_singleton_method(:load) { snapshot }
    editor.define_singleton_method(:render) do |_draft|
      {
        "rules_text" => "url: https://example.com/x.yaml?token=secret-value\n",
        "filters_text" => ""
      }
    end
    application.instance_variable_set(:@draft_store, store)
    application.instance_variable_set(:@editor, editor)
    application.instance_variable_set(
      :@diff_builder, OpenclashRulesStudio::DiffBuilder.new
    )

    result = application.preview({})

    refute_includes JSON.generate(result), "secret-value"
    assert_equal "rev-1", result["revision"]
    assert_equal "rev-1", result["preview_revision"]
  end

  def test_apply_validation_failure_is_recorded_in_status
    application, _store, _tmpdir = build_application
    recorded = []
    manager = Object.new
    manager.define_singleton_method(:record_failure) do |code, message|
      recorded << [code, message]
    end
    application.define_singleton_method(:manager) { manager }
    draft = {
      "revision" => 3,
      "rules" => [{
        "id" => "r", "enabled" => true, "type" => "RULE-SET",
        "payload" => "Missing", "target" => "DIRECT", "options" => []
      }],
      "providers" => [],
      "fake_ip_filters" => []
    }
    store = application.instance_variable_get(:@draft_store)
    saved = store.save(draft, "digest-1")

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.apply({"preview_revision" => saved["revision"]})
    end

    assert_equal "validation_failed", error.code
    assert_equal "validation_failed", recorded.first.first
  end

  def test_apply_required_groups_only_referenced_enabled_targets
    application, _store, _tmpdir = build_application
    captured = nil
    manager = Object.new
    manager.define_singleton_method(:apply) do |candidate|
      captured = candidate
      {"state" => "success"}
    end
    application.define_singleton_method(:manager) { manager }
    draft = {
      "revision" => 1,
      "rules" => [
        {"id" => "1", "enabled" => true, "type" => "DOMAIN",
         "payload" => "a.example.com", "target" => "Proxy", "options" => []},
        {"id" => "2", "enabled" => true, "type" => "DOMAIN",
         "payload" => "b.example.com", "target" => "DIRECT", "options" => []},
        {"id" => "3", "enabled" => false, "type" => "DOMAIN",
         "payload" => "c.example.com", "target" => "GoneGroup", "options" => []}
      ],
      "providers" => [],
      "fake_ip_filters" => []
    }
    saved = application.instance_variable_get(:@draft_store).save(draft, "digest-1")

    application.apply({"preview_revision" => saved["revision"]})

    assert_equal ["Proxy"], captured["required_groups"]
    assert_kind_of String, captured["draft_revision"]
  end

  def test_apply_without_draft_records_failure_reason
    application, _store, _tmpdir = build_application
    recorded = []
    manager = Object.new
    manager.define_singleton_method(:record_failure) do |code, _message|
      recorded << code
    end
    application.define_singleton_method(:manager) { manager }

    assert_raises(OpenclashRulesStudio::Conflict) { application.apply({}) }
    assert_equal ["no_draft"], recorded
  end

  def test_public_draft_redacts_secret_keys_and_unmanaged_lines
    application = OpenclashRulesStudio::Application.allocate
    draft = {
      "rules" => [{"id" => "r", "type" => "DOMAIN", "payload" => "a.example.com",
                   "target" => "Proxy", "note" => "token: abc123"}],
      "providers" => [{
        "id" => "p", "name" => "P", "type" => "http",
        "url" => "https://example.com/P.yaml?token=shh",
        "extra" => {"header" => {"Authorization" => ["Bearer shh"], "X-Api-Key" => "shh"}},
        "payload" => ["DOMAIN,secret.example.com"]
      }],
      "fake_ip_filters" => [],
      "unmanaged" => {"rules" => [{"line" => "# password: shh"}]}
    }

    public = application.send(:public_draft, draft)
    rendered = JSON.generate(public)
    refute_includes rendered, "shh"
    # Rule notes are ordinary editable config, returned verbatim so a
    # save round-trip cannot destroy them (D1).
    assert_equal "token: abc123", public["rules"].first["note"]
    assert_equal true, public["providers"].first["url_redacted"]
  end

  def test_explicitly_cleared_provider_url_is_not_restored
    application = OpenclashRulesStudio::Application.allocate
    source = {"id" => "http", "name" => "HTTP", "type" => "http",
              "url" => "https://example.com/rules.yaml?token=shh",
              "extra" => {"header" => {"Authorization" => ["Bearer shh"]}}}
    [
      {"id" => "http", "name" => "HTTP", "type" => "http", "url" => "", "url_redacted" => true, "extra" => {}},
      {"id" => "http", "name" => "HTTP", "type" => "http",
       "url" => "https://example.com/rules.yaml", "url_redacted" => false, "extra" => {}},
      {"id" => "http", "name" => "HTTP", "type" => "file",
       "path" => "./rule_provider/HTTP.yaml", "url_redacted" => true}
    ].each do |incoming_provider|
      restored = application.send(
        :restore_provider_secrets, {"providers" => [incoming_provider]}, [source]
      )
      provider = restored["providers"].first
      refute_includes provider["url"].to_s, "token=",
                      "cleared/switched provider must not regain its secret: #{incoming_provider.inspect}"
      refute_includes JSON.generate(provider), "Bearer shh"
    end
  end

  def test_apply_async_reports_lock_contention_synchronously
    application, _store, _tmpdir = build_application
    manager = Object.new
    def manager.acquire_lock
      false
    end
    def manager.record_failure(*_args)
      raise "apply_locked must not overwrite the running apply status"
    end
    application.define_singleton_method(:manager) { manager }
    saved = application.instance_variable_get(:@draft_store).save(
      {"rules" => [], "providers" => [], "fake_ip_filters" => []}, "digest-1"
    )

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.apply_async({"preview_revision" => saved["revision"]})
    end
    assert_equal "apply_locked", error.code
  end

  # Round 5 (non-blocking): a non-Conflict prepare failure in
  # apply_async is recorded for apply-status, same as synchronous
  # apply, instead of vanishing.
  def test_apply_async_prepare_failure_is_recorded_like_sync_apply
    application, _store, _tmpdir = build_application
    recorded = []
    manager = Object.new
    manager.define_singleton_method(:record_failure) do |code, message|
      recorded << [code, message]
    end
    application.define_singleton_method(:manager) { manager }
    application.define_singleton_method(:prepare_apply_candidate) do |_payload|
      raise "prepare boom"
    end

    error = assert_raises(RuntimeError) { application.apply_async({}) }
    assert_equal "prepare boom", error.message
    assert_equal [["apply_failed", "RuntimeError: prepare boom"]], recorded
  end

  def test_apply_async_forks_and_child_completes_with_lock
    application, _store, tmpdir = build_application
    done_path = File.join(tmpdir, "child-done")
    manager = Object.new
    manager.define_singleton_method(:acquire_lock) { true }
    manager.define_singleton_method(:lock_token) { "tok-1" }
    manager.define_singleton_method(:lock_held?) { true }
    manager.define_singleton_method(:update_status) { |*_args| true }
    manager.define_singleton_method(:release_lock) { |**_kwargs| true }
    manager.define_singleton_method(:apply_locked) do |_candidate|
      File.write(done_path, "done")
      {"state" => "success"}
    end
    application.define_singleton_method(:manager) { manager }
    saved = application.instance_variable_get(:@draft_store).save(
      {"rules" => [], "providers" => [], "fake_ip_filters" => []}, "digest-1"
    )

    result = application.apply_async({"preview_revision" => saved["revision"]})

    assert_equal "applying", result["state"]
    assert_equal "tok-1", result["token"]
    wait_for_file(done_path)
    assert_equal "done", File.read(done_path)
  end

  # --- D1: ordinary token-shaped data survives the public round-trip ---

  def test_public_draft_preserves_ordinary_token_shaped_data
    application = OpenclashRulesStudio::Application.allocate
    draft = {
      "rules" => [{
        "id" => "r", "enabled" => true, "type" => "DOMAIN-KEYWORD",
        "payload" => "token=promo", "target" => "Token: Shopping",
        "options" => [], "note" => "token: promo week"
      }],
      "providers" => [{
        "id" => "p", "name" => "Token: Shopping", "type" => "http",
        "behavior" => "classical", "format" => "yaml",
        "url" => "https://example.com/P.yaml?token=shh",
        "proxy" => "Token: Shopping",
        "payload" => ["DOMAIN,token=promo,DIRECT"],
        "extra" => {"header" => {"Authorization" => ["Bearer shh"]}}
      }],
      "fake_ip_filters" => [{"id" => "f", "value" => "token=promo", "leading" => []}],
      "unmanaged" => {"rules" => [{"line" => "# password: shh"}]}
    }

    public = application.send(:public_draft, draft)

    assert_equal "token=promo", public["rules"].first["payload"]
    assert_equal "Token: Shopping", public["rules"].first["target"]
    assert_equal "token: promo week", public["rules"].first["note"]
    assert_equal "token=promo", public["fake_ip_filters"].first["value"]
    provider = public["providers"].first
    assert_equal "Token: Shopping", provider["name"]
    assert_equal "Token: Shopping", provider["proxy"]
    assert_equal ["DOMAIN,token=promo,DIRECT"], provider["payload"]
    # True credential positions are still masked.
    refute_includes JSON.generate(public), "shh"
    assert_equal true, provider["url_redacted"]

    # Saving the public form back restores the secrets and keeps the
    # ordinary data byte-for-byte.
    restored = application.send(
      :restore_provider_secrets, public, draft["providers"]
    )
    restored_provider = restored["providers"].first
    assert_equal "https://example.com/P.yaml?token=shh", restored_provider["url"]
    assert_equal({"header" => {"Authorization" => ["Bearer shh"]}},
                 restored_provider["extra"])
    assert_equal "Token: Shopping", restored_provider["name"]
    # Unmanaged lines stay masked in the public form; save_draft
    # overwrites them from the server snapshot, so they never persist.
    refute_includes JSON.generate(restored_provider), "[REDACTED]"
  end

  # url_redacted is set only when redaction actually stripped
  # something; a clean URL must not claim a hidden token (UI hint)
  # and round-trips without the restore flow.
  def test_public_draft_url_redacted_only_when_something_stripped
    application = OpenclashRulesStudio::Application.allocate
    draft_with = lambda do |url|
      {"providers" => [{"id" => "p", "name" => "P", "type" => "http",
                        "url" => url, "extra" => {}}]}
    end

    clean = application.send(:public_draft, draft_with.call("https://example.com/P.yaml"))
    assert_equal "https://example.com/P.yaml", clean["providers"].first["url"]
    refute clean["providers"].first.key?("url_redacted")

    normalized = application.send(:public_draft, draft_with.call("HTTPS://example.com:443/P.yaml"))
    assert_equal "https://example.com/P.yaml", normalized["providers"].first["url"]
    refute normalized["providers"].first.key?("url_redacted")

    [
      "https://example.com/P.yaml?token=<redacted>",
      "https://user:pass@example.com/P.yaml",
      "https://example.com/token/abc123def/P.yaml"
    ].each do |url|
      public = application.send(:public_draft, draft_with.call(url))
      assert_equal true, public["providers"].first["url_redacted"], url
      refute_includes public["providers"].first["url"], "secret-value"
      refute_includes public["providers"].first["url"], "pass"
    end

    # Clean URL saved back untouched keeps its URL and gains no flag;
    # a token URL saved back untouched still restores its secret.
    source = draft_with.call("https://example.com/P.yaml")["providers"]
    restored = application.send(
      :restore_provider_secrets,
      application.send(:public_draft, draft_with.call("https://example.com/P.yaml")),
      source
    )
    assert_equal "https://example.com/P.yaml", restored["providers"].first["url"]
    refute restored["providers"].first.key?("url_redacted")

    token_source = draft_with.call("https://example.com/P.yaml?token=<redacted>")["providers"]
    restored_token = application.send(
      :restore_provider_secrets,
      application.send(:public_draft, draft_with.call("https://example.com/P.yaml?token=<redacted>")),
      token_source
    )
    assert_equal "https://example.com/P.yaml?token=<redacted>",
                 restored_token["providers"].first["url"]
  end

  def test_save_draft_round_trip_preserves_ordinary_data_and_secrets
    application, store, _tmpdir = build_application
    draft = {
      "rules" => [{
        "id" => "r", "enabled" => true, "type" => "DOMAIN-KEYWORD",
        "payload" => "token=promo", "target" => "Token: Shopping",
        "options" => [], "note" => ""
      }],
      "providers" => [{
        "id" => "p", "name" => "P", "type" => "http",
        "behavior" => "classical", "format" => "yaml",
        "url" => "https://example.com/P.yaml?token=shh",
        "path" => "./rule_provider/P.yaml", "interval" => 3600,
        "extra" => {"header" => {"X-Api-Key" => ["shh"]}}
      }],
      "fake_ip_filters" => [{"id" => "f", "value" => "token=promo", "leading" => []}]
    }

    saved = application.save_draft(
      {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
    )
    assert_equal "token=promo", saved["rules"].first["payload"]
    assert_equal "Token: Shopping", saved["rules"].first["target"]
    refute_includes JSON.generate(saved), "shh"

    application.save_draft(
      {"revision" => saved["revision"], "base_digest" => "digest-1",
       "draft" => JSON.parse(JSON.generate(saved))}
    )
    stored = store.read
    assert_equal "token=promo", stored["rules"].first["payload"]
    assert_equal "Token: Shopping", stored["rules"].first["target"]
    assert_equal "token=promo", stored["fake_ip_filters"].first["value"]
    assert_equal "https://example.com/P.yaml?token=shh",
                 stored["providers"].first["url"]
    assert_equal({"header" => {"X-Api-Key" => ["shh"]}},
                 stored["providers"].first["extra"])
  end

  # --- D2 structured: new sensitive extra keys are masked + restored ---

  def test_public_draft_redacts_new_sensitive_extra_keys
    application = OpenclashRulesStudio::Application.allocate
    extra = {
      "secret_key" => "shh1", "access_key" => ["shh2"], "auth" => "shh3",
      "session" => "shh4", "jwt" => "shh5", "credential" => "shh6",
      "tokenizer" => "bert"
    }
    draft = {"providers" => [{"id" => "p", "name" => "P", "type" => "http",
                              "extra" => extra}]}
    public = application.send(:public_draft, draft)
    rendered = JSON.generate(public)
    %w[shh1 shh2 shh3 shh4 shh5 shh6].each { |secret| refute_includes rendered, secret }
    assert_equal "bert", public["providers"].first["extra"]["tokenizer"]

    restored = application.send(:restore_provider_secrets, public, draft["providers"])
    assert_equal extra, restored["providers"].first["extra"]
  end

  # --- D3: extra restore is field-by-field ---

  def test_extra_restore_is_field_by_field
    application = OpenclashRulesStudio::Application.allocate
    source = {
      "id" => "p", "name" => "P", "type" => "http",
      "extra" => {
        "header" => {"Authorization" => ["Bearer shh"], "User-Agent" => "old"},
        "custom" => "token=abc123&x=1",
        "removed" => "gone"
      }
    }
    incoming = {"providers" => [{
      "id" => "p", "name" => "P", "type" => "http",
      "extra" => {
        "header" => {"Authorization" => ["[REDACTED]"], "User-Agent" => "new"},
        "custom" => "token=[REDACTED]&x=2",
        "added" => "keep-me"
      }
    }]}

    restored = application.send(:restore_provider_secrets, incoming, [source])
    extra = restored["providers"].first["extra"]
    assert_equal ["Bearer shh"], extra["header"]["Authorization"]
    assert_equal "new", extra["header"]["User-Agent"],
                 "user edit must not be swallowed by whole-extra restore"
    assert_equal "token=abc123&x=2", extra["custom"]
    assert_equal "keep-me", extra["added"]
    refute extra.key?("removed"), "deleted field must stay deleted"
  end

  def test_extra_user_changed_secret_field_is_kept
    application = OpenclashRulesStudio::Application.allocate
    source = {"id" => "p", "name" => "P", "type" => "http",
              "extra" => {"header" => {"Authorization" => ["Bearer old"]}}}
    incoming = {"providers" => [{
      "id" => "p", "name" => "P", "type" => "http",
      "extra" => {"header" => {"Authorization" => ["Bearer new"]}}
    }]}

    restored = application.send(:restore_provider_secrets, incoming, [source])
    assert_equal ["Bearer new"],
                 restored["providers"].first["extra"]["header"]["Authorization"]
  end

  def test_type_switch_strips_placeholders_but_keeps_other_extra
    application = OpenclashRulesStudio::Application.allocate
    source = {
      "id" => "p", "name" => "P", "type" => "http",
      "url" => "https://example.com/P.yaml?token=shh",
      "extra" => {"header" => {"Authorization" => "[REDACTED]",
                                "User-Agent" => "clash"}}
    }
    # Source extra above is the public form; the real source holds the
    # secret, and the incoming draft is the public form with type edited.
    source["extra"] = {"header" => {"Authorization" => ["Bearer shh"],
                                     "User-Agent" => "clash"}}
    incoming = {"providers" => [{
      "id" => "p", "name" => "P", "type" => "file",
      "path" => "./rule_provider/P.yaml",
      "url" => "https://example.com/P.yaml", "url_redacted" => true,
      "extra" => {"header" => {"Authorization" => "[REDACTED]",
                                "User-Agent" => "clash"}}
    }]}

    restored = application.send(:restore_provider_secrets, incoming, [source])
    provider = restored["providers"].first
    refute provider.key?("url")
    assert_equal({"header" => {"User-Agent" => "clash"}}, provider["extra"])
    refute_includes JSON.generate(provider), "[REDACTED]"
    refute_includes JSON.generate(provider), "shh"
  end

  def test_literal_redacted_without_source_drops_only_that_field
    application = OpenclashRulesStudio::Application.allocate
    incoming = {"providers" => [{
      "id" => "new", "name" => "New", "type" => "http",
      "url" => "https://example.com/New.yaml",
      "extra" => {"note" => "[REDACTED]", "custom" => "keep",
                  "header" => {"Authorization" => "[REDACTED]",
                               "User-Agent" => "clash"}}
    }]}

    restored = application.send(:restore_provider_secrets, incoming, [])
    extra = restored["providers"].first["extra"]
    assert_equal "keep", extra["custom"]
    refute extra.key?("note")
    assert_equal({"User-Agent" => "clash"}, extra["header"])
    refute_includes JSON.generate(restored), "[REDACTED]"
  end

  # --- F1: apply is bound to the previewed revision ---

  def test_apply_requires_matching_preview_revision
    application, store, _tmpdir = build_application
    recorded = []
    applied = []
    manager = Object.new
    manager.define_singleton_method(:record_failure) do |code, _message|
      recorded << code
    end
    manager.define_singleton_method(:apply) do |candidate|
      applied << candidate
      {"state" => "success"}
    end
    application.define_singleton_method(:manager) { manager }
    saved = store.save(
      {"rules" => [], "providers" => [], "fake_ip_filters" => []}, "digest-1"
    )

    [{}, {"preview_revision" => nil}, {"preview_revision" => "stale"}].each do |payload|
      error = assert_raises(OpenclashRulesStudio::Conflict) do
        application.apply(payload)
      end
      assert_equal "preview_stale", error.code
      assert_includes error.message, "preview again"
    end
    assert_empty applied
    assert_equal %w[preview_stale preview_stale preview_stale], recorded

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.apply_async({"preview_revision" => "stale"})
    end
    assert_equal "preview_stale", error.code

    result = application.apply({"preview_revision" => saved["revision"]})
    assert_equal "success", result["state"]
    assert_equal 1, applied.length
  end

  def test_preview_returns_draft_revision_for_apply_binding
    application, store, _tmpdir = build_application
    application.instance_variable_set(
      :@diff_builder, OpenclashRulesStudio::DiffBuilder.new
    )
    saved = store.save(
      {"rules" => [], "providers" => [], "fake_ip_filters" => []}, "digest-1"
    )

    result = application.preview({})

    assert_equal saved["revision"], result["revision"]
    assert_equal saved["revision"], result["preview_revision"]
  end

  # B5: save/discard run under the apply lock (shared with apply)
  # and are refused by the backend while an apply runs or a journal
  # is unresolved, not just by the per-tab frontend lock. Checking
  # a blocking flag and then saving unlocked raced apply prepare
  # and bypassed the preview revision.
  def test_save_and_discard_refused_while_apply_blocking
    application, _store, _tmpdir = build_application
    manager = Object.new
    manager.define_singleton_method(:with_draft_edit_lock) do |&_block|
      raise OpenclashRulesStudio::Conflict.new(
        "apply_in_progress", "an apply operation is running"
      )
    end
    application.define_singleton_method(:manager) { manager }
    draft = {"rules" => [], "providers" => [], "fake_ip_filters" => []}

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.save_draft({"revision" => nil, "base_digest" => "digest-1", "draft" => draft})
    end
    assert_equal "apply_in_progress", error.code

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.discard_draft({"revision" => nil})
    end
    assert_equal "apply_in_progress", error.code
  end

  # B9: an all-placeholder extra must recurse field by field: deleted
  # fields stay deleted, added placeholder fields do not resurrect
  # the whole source extra.
  def test_placeholder_only_extra_does_not_resurrect_deleted_fields
    application = OpenclashRulesStudio::Application.allocate
    source = {
      "id" => "p", "name" => "P", "type" => "http",
      "extra" => {
        "header" => {"Authorization" => ["Bearer <redacted>"]},
        "removed" => "gone-secret"
      }
    }
    incoming = {"providers" => [{
      "id" => "p", "name" => "P", "type" => "http",
      "extra" => {
        "header" => {"Authorization" => ["[REDACTED]"]},
        "added" => {"note" => "[REDACTED]"}
      }
    }]}

    restored = application.send(:restore_provider_secrets, incoming, [source])
    extra = restored["providers"].first["extra"]
    assert_equal ["Bearer <redacted>"], extra["header"]["Authorization"]
    refute extra.key?("removed"), "deleted field must not resurrect"
    refute extra.key?("added"), "added placeholder field must not pull in the source extra"
  end

  # B10: id and name are separate namespaces; nil/empty keys never match.
  def test_secret_restore_separates_id_and_name_namespaces
    application = OpenclashRulesStudio::Application.allocate
    by_id = {"id" => "shared", "name" => "Alpha", "type" => "http",
             "url" => "https://example.com/a.yaml?token=aaa"}
    by_name = {"id" => "b", "name" => "shared", "type" => "http",
               "url" => "https://example.com/b.yaml?token=bbb"}
    incoming = {"providers" => [{
      "id" => "shared", "name" => "shared", "type" => "http",
      "url" => "https://example.com/a.yaml", "url_redacted" => true
    }]}

    restored = application.send(:restore_provider_secrets, incoming, [by_id, by_name])
    assert_equal "https://example.com/a.yaml?token=aaa",
                 restored["providers"].first["url"],
                 "id match must win over another provider's name"

    anonymous = {"id" => nil, "name" => nil, "type" => "http",
                 "url" => "https://example.com/x.yaml?token=xxx"}
    incoming = {"providers" => [{
      "id" => nil, "name" => "New", "type" => "http",
      "url" => "https://example.com/x.yaml", "url_redacted" => true
    }]}
    restored = application.send(:restore_provider_secrets, incoming, [anonymous])
    refute restored["providers"].first.key?("url"),
           "nil id/name must not restore another provider's secret"
  end


  # B1: placeholder credentials restore only bound to their
  # origin. Pairing provider A's id/name + "[REDACTED]" header
  # with another origin's URL must not restore A's secret onto
  # that origin; import (strict) additionally requires identity
  # match and the unchanged redacted URL.
  def test_placeholder_restore_bound_to_origin
    application = OpenclashRulesStudio::Application.allocate
    source = {
      "id" => "a", "name" => "A", "type" => "http",
      "url" => "https://a.example/x.yaml?token=synthetic-a",
      "extra" => {"header" => {
        "Authorization" => ["Bearer synthetic-a"],
        "User-Agent" => "clash"
      }}
    }
    incoming = lambda do |url, id: "a", name: "A", redacted: nil|
      provider = {
        "id" => id, "name" => name, "type" => "http", "url" => url,
        "extra" => {"header" => {
          "Authorization" => ["[REDACTED]"], "User-Agent" => "clash"
        }}
      }
      provider["url_redacted"] = redacted unless redacted.nil?
      {"providers" => [provider]}
    end
    restore = lambda do |draft, strict: false|
      application.send(:restore_provider_secrets, draft, [source],
                       strict: strict)["providers"].first
    end

    # A credentials + B/attacker URL: stripped, URL kept as typed.
    provider = restore.call(incoming.call("https://evil.example/x.yaml"))
    assert_equal "https://evil.example/x.yaml", provider["url"]
    refute_includes JSON.generate(provider), "synthetic-a"
    assert_equal({"header" => {"User-Agent" => "clash"}}, provider["extra"])

    # Same origin, new path: the owner's save keeps the header,
    # strict import strips it.
    provider = restore.call(incoming.call("https://a.example/other.yaml"))
    assert_equal ["Bearer synthetic-a"],
                 provider["extra"]["header"]["Authorization"]
    provider = restore.call(incoming.call("https://a.example/other.yaml"),
                            strict: true)
    refute_includes JSON.generate(provider), "synthetic-a"

    # Unchanged redacted URL + matching identity: strict
    # round-trip restores URL secret and header.
    provider = restore.call(
      incoming.call("https://a.example/x.yaml", redacted: true),
      strict: true
    )
    assert_equal "https://a.example/x.yaml?token=synthetic-a",
                 provider["url"]
    assert_equal ["Bearer synthetic-a"],
                 provider["extra"]["header"]["Authorization"]

    # Id/name mismatch (A id, B name): save tolerates the
    # rename, strict import restores nothing.
    provider = restore.call(
      incoming.call("https://a.example/x.yaml", name: "B", redacted: true)
    )
    assert_includes provider["url"], "synthetic-a"
    provider = restore.call(
      incoming.call("https://a.example/x.yaml", name: "B", redacted: true),
      strict: true
    )
    refute_includes JSON.generate(provider), "synthetic-a"
    refute provider.key?("url")

    # Name match with a foreign id, and B's redacted URL under
    # A's identity: strict import restores nothing either way.
    provider = restore.call(
      incoming.call("https://a.example/x.yaml", id: "foreign",
                    redacted: true),
      strict: true
    )
    refute_includes JSON.generate(provider), "synthetic-a"
    provider = restore.call(
      incoming.call("https://b.example/y.yaml", redacted: true),
      strict: true
    )
    assert_equal "https://b.example/y.yaml", provider["url"]
    refute_includes JSON.generate(provider), "synthetic-a"
  end

  def test_save_draft_rejects_duplicate_rule_ids
    application, _store, _tmpdir = build_application
    draft = {
      "rules" => [
        {"id" => "dup", "type" => "DOMAIN", "payload" => "a.example",
         "target" => "DIRECT"},
        {"id" => "dup", "type" => "DOMAIN", "payload" => "b.example",
         "target" => "DIRECT"}
      ],
      "providers" => [], "fake_ip_filters" => []
    }

    error = assert_raises(OpenclashRulesStudio::Conflict) do
      application.save_draft(
        {"revision" => nil, "base_digest" => "digest-1", "draft" => draft}
      )
    end
    assert_equal "duplicate_rule_id", error.code
  end

  private

  def nest_arrays(depth)
    value = []
    depth.times { value = [value] }
    value
  end

  def build_application
    tmpdir = Dir.mktmpdir("application")
    store = OpenclashRulesStudio::DraftStore.new(File.join(tmpdir, "state"))
    snapshot = Struct.new(:digest, :providers, :unmanaged, :rules, :filters, keyword_init: true)
                     .new(
                       digest: "digest-1",
                       providers: [],
                       unmanaged: {
                         "prefix" => [], "providers" => [], "rules" => [],
                         "filters" => [], "suffix" => []
                       },
                       rules: [],
                       filters: []
                     )
    snapshot.define_singleton_method(:to_draft) do
      {"rules" => [], "providers" => [], "fake_ip_filters" => [], "unmanaged" => unmanaged}
    end
    editor = Object.new
    editor.define_singleton_method(:load) { snapshot }
    editor.define_singleton_method(:render) do |_draft|
      {"rules_text" => "rule-providers:\nrules:\n", "filters_text" => ""}
    end
    mihomo = Object.new
    def mihomo.groups_result
      [[{"name" => "Proxy", "type" => "Selector"}], true]
    end
    application = OpenclashRulesStudio::Application.allocate
    application.instance_variable_set(:@editor, editor)
    application.instance_variable_set(:@draft_store, store)
    application.instance_variable_set(:@validator, OpenclashRulesStudio::Validator.new)
    application.instance_variable_set(:@mihomo, mihomo)
    manager = Object.new
    manager.define_singleton_method(:with_draft_edit_lock) { |&block| block.call }
    application.define_singleton_method(:manager) { manager }
    [application, store, tmpdir]
  end

  def provider(name, url)
    {
      "id" => name.downcase,
      "name" => name,
      "type" => "http",
      "behavior" => "classical",
      "format" => "yaml",
      "url" => url,
      "interval" => 86_400,
      "extra" => {}
    }
  end
end
