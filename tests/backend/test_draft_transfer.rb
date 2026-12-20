require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/draft_transfer"

class DraftTransferTest < Minitest::Test
  Transfer = OpenclashRulesStudio::DraftTransfer
  SECRET = "synthetic-secret-value"

  def synthetic_draft
    {
      "revision" => "rev-synthetic",
      "base_digest" => "digest-synthetic",
      "created_at" => 1_700_000_000,
      "updated_at" => 1_700_000_100,
      "state" => "draft",
      "unmanaged" => { "prefix" => ["# token=#{SECRET}"] },
      "rules" => [
        {
          "id" => "rule-1", "enabled" => true, "type" => "DOMAIN",
          "payload" => "example.com", "target" => "Proxy",
          "options" => [], "note" => "synthetic",
          "custom_token" => SECRET
        }
      ],
      "providers" => [
        {
          "id" => "provider-1", "name" => "synthetic-provider",
          "type" => "http", "behavior" => "classical",
          "url" => "https://user:#{SECRET}@example.com/rules.yaml?token=#{SECRET}",
          "interval" => 3600,
          "extra" => {
            "header" => {
              "Authorization" => ["Bearer #{SECRET}"],
              "User-Agent" => "synthetic-agent"
            },
            "api_key" => SECRET
          },
          "_raw" => { "password" => SECRET, "format" => "yaml" },
          "custom_secret" => SECRET
        },
        {
          "id" => "provider-2", "name" => "clean-provider",
          "type" => "http", "behavior" => "domain",
          "url" => "https://example.com/clean.yaml"
        }
      ],
      "fake_ip_filters" => [
        { "id" => "filter-1", "value" => "+.example.com",
          "leading" => [], "custom_token" => SECRET }
      ]
    }
  end

  def test_export_envelope_shape_and_server_fields_dropped
    exported = Transfer.export(synthetic_draft)

    assert_equal Transfer::FORMAT, exported["format"]
    assert_equal Transfer::VERSION, exported["version"]
    assert_equal %w[fake_ip_filters providers rules],
                 exported["draft"].keys.sort
    assert_equal 1, exported["draft"]["rules"].length
    assert_equal 2, exported["draft"]["providers"].length
    assert_equal 1, exported["draft"]["fake_ip_filters"].length
  end

  def test_export_redacts_secrets_like_public_draft
    exported = Transfer.export(synthetic_draft)
    json = JSON.generate(exported)

    refute_includes json, SECRET
    provider = exported["draft"]["providers"].first
    assert_equal "https://example.com/rules.yaml", provider["url"]
    assert_equal true, provider["url_redacted"]
    assert_equal "[REDACTED]", provider["extra"]["api_key"]
    # Sensitive keys are replaced wholesale, whatever the value shape
    # (same as Application#redact_value); restore matches it against
    # the redacted source and puts the original list back.
    assert_equal "[REDACTED]",
                 provider["extra"]["header"]["Authorization"]
    assert_equal "synthetic-agent",
                 provider["extra"]["header"]["User-Agent"]
    assert_equal "[REDACTED]", provider["_raw"]["password"]
    assert_equal "yaml", provider["_raw"]["format"]
    assert_equal "[REDACTED]", provider["custom_secret"]
    assert_equal "[REDACTED]",
                 exported["draft"]["rules"].first["custom_token"]
    assert_equal "[REDACTED]",
                 exported["draft"]["fake_ip_filters"].first["custom_token"]
  end

  def test_export_clean_url_carries_no_redacted_flag
    provider = Transfer.export(synthetic_draft)["draft"]["providers"][1]

    assert_equal "https://example.com/clean.yaml", provider["url"]
    refute provider.key?("url_redacted")
  end

  # Export is stricter than public_draft: free-text fields pass
  # through the text redactor, so credential-shaped ordinary
  # values export masked. Identifiers that must round-trip
  # (target, filter value, provider name) stay verbatim, as do
  # ordinary free-text values with no credential shape.
  def test_export_known_ordinary_fields_round_trip_verbatim
    draft = synthetic_draft
    draft["rules"].first["payload"] = "shopping.example"
    draft["rules"].first["target"] = "Token: Shopping"
    draft["rules"].first["note"] = "synthetic note"
    draft["fake_ip_filters"].first["value"] = "token=promo"

    exported = Transfer.export(draft)
    rule = exported["draft"]["rules"].first

    assert_equal "shopping.example", rule["payload"]
    assert_equal "Token: Shopping", rule["target"]
    assert_equal "synthetic note", rule["note"]
    assert_equal "token=promo",
                 exported["draft"]["fake_ip_filters"].first["value"]
  end

  # Secrets pasted into note/options/payload, provider
  # path/proxy/payload and filter comments must not leave in
  # the export file.
  def test_export_redacts_secrets_in_free_text_fields
    draft = synthetic_draft
    draft["rules"].first["note"] = "Authorization: Bearer #{SECRET}"
    draft["rules"].first["options"] = ["no-resolve", "token=#{SECRET}"]
    draft["rules"].first["payload"] = "https://example.com/?token=#{SECRET}"
    provider = draft["providers"].first
    provider["path"] = "./rule_provider/token/#{SECRET}/synthetic.yaml"
    provider["proxy"] = "socks5://user:#{SECRET}@proxy.example:1080"
    provider["payload"] = [
      "DOMAIN-SUFFIX,example.com",
      "DOMAIN,password=#{SECRET},DIRECT"
    ]
    draft["fake_ip_filters"].first["leading"] = ["# password: #{SECRET}"]

    exported = Transfer.export(draft)

    refute_includes JSON.generate(exported), SECRET
    rule = exported["draft"]["rules"].first
    assert_equal ["no-resolve", "token=[REDACTED]"], rule["options"]
    provider = exported["draft"]["providers"].first
    assert_equal "./rule_provider/token/[REDACTED]/synthetic.yaml",
                 provider["path"]
    assert_equal "DOMAIN-SUFFIX,example.com", provider["payload"].first
  end

  def test_export_reports_size_and_import_limit_flag
    exported = Transfer.export(synthetic_draft)

    assert_equal Transfer::IMPORT_LIMIT_BYTES,
                 exported["import_limit_bytes"]
    assert_equal false, exported["exceeds_import_limit"]
    assert_equal JSON.pretty_generate(exported).bytesize,
                 exported["size_bytes"]

    big = synthetic_draft
    big["rules"].first["payload"] =
      "a" * (Transfer::IMPORT_LIMIT_BYTES + 1_000)
    exported = Transfer.export(big)

    assert_equal true, exported["exceeds_import_limit"]
    assert_operator exported["size_bytes"], :>,
                    Transfer::IMPORT_LIMIT_BYTES
    assert_equal JSON.pretty_generate(exported).bytesize,
                 exported["size_bytes"]
  end

  def test_import_rejects_duplicate_rule_ids
    refute Transfer.import_shape_valid?(
      "rules" => [{ "id" => "dup" }, { "id" => "dup" }]
    )
    assert Transfer.import_shape_valid?(
      "rules" => [{ "id" => "a" }, { "id" => "b" }, {}, { "id" => "" }]
    )
  end

  def test_export_is_json_safe_and_does_not_mutate_input
    draft = synthetic_draft
    draft["providers"].first["interval"] = Float::INFINITY
    draft["rules"].first["note"] = :synthetic_note
    before = Marshal.load(Marshal.dump(draft))

    exported = Transfer.export(draft)

    assert_equal before, draft
    assert_equal ".inf", exported["draft"]["providers"].first["interval"]
    assert_equal "synthetic_note", exported["draft"]["rules"].first["note"]
    assert_equal exported, JSON.parse(JSON.generate(exported))
  end

  def test_export_rejects_malformed_drafts
    [
      nil,
      [],
      "draft",
      { "rules" => {} },
      { "rules" => ["not-a-hash"] },
      { "providers" => [{ "extra" => "not-a-hash" }] },
      { "providers" => [{ "payload" => "not-an-array" }] },
      { "rules" => [], "fake_ip_filters" => [], "filters" => [] }
    ].each do |draft|
      assert_raises(ArgumentError) { Transfer.export(draft) }
    end
  end

  def test_import_accepts_export_envelope_and_preserves_placeholders
    exported = Transfer.export(synthetic_draft)
    imported = Transfer.normalize(JSON.parse(JSON.generate(exported)))

    assert Transfer.import_shape_valid?(exported)
    assert_equal exported["draft"], imported
    provider = imported["providers"].first
    # Placeholders survive normalize untouched: the existing save
    # path restores secrets from the live/existing provider, or
    # strips them when no source matches.
    assert_equal true, provider["url_redacted"]
    assert_equal "[REDACTED]", provider["extra"]["api_key"]
  end

  def test_import_accepts_bare_draft_defaults_and_filters_alias
    imported = Transfer.normalize(
      "rules" => [{ "id" => "rule-1" }],
      "filters" => [{ "id" => "filter-1", "value" => "+.example.com" }]
    )

    assert_equal [{ "id" => "rule-1" }], imported["rules"]
    assert_equal [], imported["providers"]
    assert_equal [{ "id" => "filter-1", "value" => "+.example.com" }],
                 imported["fake_ip_filters"]
  end

  def test_normalize_heals_empty_extra_drops_unknown_top_keys_deep_copies
    input = {
      "providers" => [{ "id" => "p1", "extra" => [] }],
      "future_field" => { "nested" => [1, 2] }
    }

    imported = Transfer.normalize(input)
    imported["providers"].first["id"] = "mutated"

    assert_equal({}, imported["providers"].first["extra"])
    refute imported.key?("future_field")
    assert_equal "p1", input["providers"].first["id"]
  end

  def test_import_rejects_non_hash_and_malformed_shapes
    [
      nil,
      [],
      "draft",
      42,
      {},
      { "unknown_only" => [] },
      { "rules" => {} },
      { "rules" => nil },
      { "rules" => ["not-a-hash"] },
      { "providers" => [nil] },
      { "fake_ip_filters" => "not-an-array" },
      { "fake_ip_filters" => [], "filters" => [] },
      { "providers" => [{ "extra" => "not-a-hash" }] },
      { "providers" => [{ "payload" => {} }] },
      { "format" => "something-else", "version" => 1, "draft" => {} },
      { "format" => Transfer::FORMAT, "version" => 99,
        "draft" => { "rules" => [] } },
      { "format" => Transfer::FORMAT, "version" => 1, "draft" => [] },
      { "format" => Transfer::FORMAT, "draft" => { "rules" => [] } },
      { "rules" => [{ "interval" => Float::INFINITY }] },
      { "rules" => [{ "bad" => Object.new }] },
      { "rules" => [{ "id" => "a", :id => "b" }] }
    ].each do |obj|
      refute Transfer.import_shape_valid?(obj), "expected invalid: #{obj.class}"
      assert_nil Transfer.normalize(obj)
    end
  end

  def test_import_collection_count_caps
    assert Transfer.import_shape_valid?(
      "providers" => Array.new(Transfer::MAX_PROVIDERS) { {} }
    )
    refute Transfer.import_shape_valid?(
      "providers" => Array.new(Transfer::MAX_PROVIDERS + 1) { {} }
    )
    refute Transfer.import_shape_valid?(
      "rules" => Array.new(Transfer::MAX_RULES + 1) { {} }
    )
    refute Transfer.import_shape_valid?(
      "fake_ip_filters" => Array.new(Transfer::MAX_FILTERS + 1) { {} }
    )
  end

  def test_import_string_length_cap
    too_long = "a" * (Transfer::MAX_STRING_BYTES + 1)

    refute Transfer.import_shape_valid?(
      "rules" => [{ "note" => too_long }]
    )
  end

  def test_import_depth_cap
    deep = {}
    cursor = deep
    (Transfer::MAX_DEPTH + 5).times do
      cursor["nested"] = {}
      cursor = cursor["nested"]
    end

    refute Transfer.import_shape_valid?("rules" => [deep])

    shallow = { "rules" => [{ "options" => [["synthetic"]] }] }
    assert Transfer.import_shape_valid?(shallow)
  end

  def test_import_node_cap
    refute Transfer.import_shape_valid?(
      "rules" => [{ "options" => Array.new(Transfer::MAX_NODES + 1, 0) }]
    )
  end
end
