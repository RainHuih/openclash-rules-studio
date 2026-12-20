require_relative "test_helper"
$LOAD_PATH.unshift File.join(
  TestPaths::PACKAGE, "root", "usr", "libexec", "openclash-rules-studio", "lib"
)
require "provider_health"

class ProviderHealthTest < Minitest::Test
  include OpenclashRulesStudio

  NOW = Time.utc(2026, 1, 1, 12, 0, 0)

  def write_provider(root, relative, content, mtime)
    path = File.join(root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.utime(mtime, mtime, path)
    path
  end

  def yaml_payload(*entries)
    (["payload:"] + entries.map { |entry| "  - #{entry}" }).join("\n") + "\n"
  end

  def test_fresh_yaml_provider_reports_mtime_entries_and_interval
    Dir.mktmpdir do |root|
      mtime = NOW - 3600
      write_provider(root, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com", "+.example.org"),
                     mtime)
      providers = [{"name" => "ads", "type" => "http",
                    "behavior" => "domain", "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml",
                    "interval" => 86_400}]

      row = ProviderHealth.report(providers, root, now: NOW)[0]

      assert_equal "ads", row[:name]
      assert_equal mtime.getutc.iso8601, row[:updated_at]
      assert_equal 2, row[:entries]
      assert_equal false, row[:stale]
      assert_equal 86_400, row[:interval]
    end
  end

  def test_stale_when_older_than_twice_the_interval
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com"), NOW - 7201)
      providers = [{"name" => "ads", "type" => "http", "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml",
                    "interval" => 3600}]
      assert_equal true, ProviderHealth.report(providers, root, now: NOW)[0][:stale]

      # Exactly 2 * interval old is not stale yet.
      write_provider(root, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com"), NOW - 7200)
      assert_equal false, ProviderHealth.report(providers, root, now: NOW)[0][:stale]
    end
  end

  def test_missing_file_is_stale_with_nil_updated_at_and_entries
    Dir.mktmpdir do |root|
      providers = [{"name" => "ads", "type" => "http", "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml",
                    "interval" => 3600}]
      row = ProviderHealth.report(providers, root, now: NOW)[0]
      assert_nil row[:updated_at]
      assert_nil row[:entries]
      assert_equal true, row[:stale]
    end
  end

  def test_default_path_probes_rule_provider_directory
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/ads.list",
                     "# comment\n+.example.com\n\n+.example.org\n",
                     NOW - 60)
      providers = [{"name" => "ads", "type" => "http",
                    "behavior" => "domain", "format" => "text",
                    "interval" => "3600"}]
      row = ProviderHealth.report(providers, root, now: NOW)[0]
      assert_equal 2, row[:entries]
      assert_equal 3600, row[:interval]
      assert_equal false, row[:stale]
    end
  end

  # Relative provider paths resolve under the Mihomo home, not
  # under a config/ subdirectory holding the runtime config file:
  # a decoy file there must not be picked up.
  def test_relative_path_resolves_under_home_not_config_subdir
    Dir.mktmpdir do |home|
      write_provider(home, "config/rule_provider/ads.yaml",
                     yaml_payload("+.decoy.example.com"), NOW - 60)
      providers = [{"name" => "ads", "type" => "http", "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml",
                    "interval" => 3600}]
      row = ProviderHealth.report(providers, home, now: NOW)[0]
      assert_nil row[:updated_at]
      assert_equal true, row[:stale]

      write_provider(home, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com", "+.example.org"),
                     NOW - 60)
      row = ProviderHealth.report(providers, home, now: NOW)[0]
      assert_equal 2, row[:entries]
      assert_equal false, row[:stale]
    end
  end

  def test_openclash_absolute_path_maps_onto_home_dir
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com"), NOW - 60)
      providers = [{"name" => "ads", "type" => "file", "format" => "yaml",
                    "path" => "/etc/openclash/rule_provider/ads.yaml"}]
      row = ProviderHealth.report(providers, root, now: NOW)[0]
      assert_equal 1, row[:entries]
      # No interval configured: an existing file is not stale.
      assert_nil row[:interval]
      assert_equal false, row[:stale]
    end
  end

  def test_disallowed_and_escaping_paths_are_treated_as_missing
    Dir.mktmpdir do |root|
      write_provider(root, "outside.yaml", yaml_payload("+.example.com"),
                     NOW - 60)
      providers = [
        {"name" => "a", "type" => "file", "format" => "yaml",
         "path" => "/etc/passwd", "interval" => 60},
        {"name" => "b", "type" => "file", "format" => "yaml",
         "path" => "../outside.yaml", "interval" => 60},
        {"name" => "../evil", "type" => "http", "format" => "yaml",
         "interval" => 60}
      ]
      ProviderHealth.report(providers, root, now: NOW).each do |row|
        assert_nil row[:updated_at], row.inspect
        assert_equal true, row[:stale], row.inspect
      end
    end
  end

  def test_symlink_escaping_config_dir_is_rejected
    Dir.mktmpdir do |root|
      Dir.mktmpdir do |outside|
        target = write_provider(outside, "ads.yaml",
                                yaml_payload("+.example.com"), NOW - 60)
        FileUtils.mkdir_p(File.join(root, "rule_provider"))
        File.symlink(target, File.join(root, "rule_provider", "ads.yaml"))

        providers = [{"name" => "ads", "type" => "http",
                      "format" => "yaml",
                      "path" => "./rule_provider/ads.yaml",
                      "interval" => 3600}]
        row = ProviderHealth.report(providers, root, now: NOW)[0]
        assert_nil row[:updated_at]
        assert_equal true, row[:stale]
      end
    end
  end

  def test_yaml_entries_count_only_payload_list_items
    Dir.mktmpdir do |root|
      content = <<~YAML
        # synthetic provider
        payload:
          - +.example.com
          # - disabled.example.com
          - +.example.org
        other:
          - not-an-entry.example.net
      YAML
      write_provider(root, "rule_provider/ads.yaml", content, NOW - 60)
      providers = [{"name" => "ads", "type" => "http", "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml"}]
      assert_equal 2, ProviderHealth.report(providers, root, now: NOW)[0][:entries]
    end
  end

  def test_yaml_flow_payload_and_comment_items_counted_correctly
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/flow.yaml",
                     "payload: [+.example.com,\n  +.example.org] # lists\n",
                     NOW - 60)
      write_provider(root, "rule_provider/quoted.yaml",
                     "payload: [\"DOMAIN-SUFFIX,example.com\", " \
                     "\"DOMAIN,www.example.org\"]\n",
                     NOW - 60)
      write_provider(root, "rule_provider/block.yaml",
                     "\"payload\":\n  - +.example.com\n" \
                     "  - # not an entry\n  - +.example.org\n",
                     NOW - 60)
      providers = %w[flow quoted block].map do |name|
        {"name" => name, "type" => "http", "format" => "yaml",
         "path" => "./rule_provider/#{name}.yaml"}
      end
      rows = ProviderHealth.report(providers, root, now: NOW)
      assert_equal [2, 2, 2], rows.map { |row| row[:entries] }
    end
  end

  def test_entries_are_capped
    Dir.mktmpdir do |root|
      entries = Array.new(ProviderHealth::MAX_ENTRIES + 5) do |i|
        "+.host#{i}.example.com"
      end
      write_provider(root, "rule_provider/big.list",
                     entries.join("\n") + "\n", NOW - 60)
      providers = [{"name" => "big", "type" => "http", "format" => "text",
                    "path" => "./rule_provider/big.list"}]
      row = ProviderHealth.report(providers, root, now: NOW)[0]
      assert_equal ProviderHealth::MAX_ENTRIES, row[:entries]
      assert_equal true, row[:truncated]
    end
  end

  def test_mrs_entries_unknown_but_mtime_reported
    Dir.mktmpdir do |root|
      mtime = NOW - 60
      write_provider(root, "rule_provider/ads.mrs", "binary", mtime)
      providers = [{"name" => "ads", "type" => "http", "format" => "mrs",
                    "path" => "./rule_provider/ads.mrs",
                    "interval" => 3600}]
      row = ProviderHealth.report(providers, root, now: NOW)[0]
      assert_equal mtime.getutc.iso8601, row[:updated_at]
      assert_nil row[:entries]
      assert_equal false, row[:stale]
    end
  end

  def test_inline_provider_counts_payload_without_file
    providers = [{"name" => "inline-ads", "type" => "inline",
                  "behavior" => "domain",
                  "payload" => ["+.example.com", "", "# note",
                                "+.example.org"]}]
    row = ProviderHealth.report(providers, "/nonexistent", now: NOW)[0]
    assert_equal 2, row[:entries]
    assert_nil row[:updated_at]
    assert_equal false, row[:stale]
  end

  def test_invalid_interval_and_malformed_input
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com"), NOW - 999_999)
      providers = [{"name" => "ads", "type" => "http", "format" => "yaml",
                    "path" => "./rule_provider/ads.yaml",
                    "interval" => "soon"}]
      row = ProviderHealth.report(providers, root, now: NOW)[0]
      assert_nil row[:interval]
      assert_equal false, row[:stale]
    end
    assert_equal [], ProviderHealth.report(nil, "/tmp", now: NOW)
    assert_equal [], ProviderHealth.report("junk", "/tmp", now: NOW)
    assert_equal [], ProviderHealth.report([nil, "junk"], "/tmp", now: NOW)
  end

  # One report-wide byte budget across providers: later providers
  # get a partial count, then no count, both flagged truncated --
  # the per-file cap alone would let 10k providers multiply it.
  def test_total_byte_budget_caps_reads_across_providers
    Dir.mktmpdir do |root|
      content = Array.new(10) { "+.a.example.com" }.join("\n") + "\n"
      assert_equal 160, content.bytesize
      providers = %w[one two three].map do |name|
        write_provider(root, "rule_provider/#{name}.list", content,
                       NOW - 60)
        {"name" => name, "type" => "http", "format" => "text",
         "path" => "./rule_provider/#{name}.list", "interval" => 3600}
      end

      rows = ProviderHealth.report(providers, root, now: NOW,
                                   max_total_bytes: 200)
      assert_equal [10, 3, nil], rows.map { |row| row[:entries] }
      assert_equal [false, true, true],
                   rows.map { |row| row[:truncated] }
      # Budget exhaustion does not hide freshness: mtime/stale are
      # still reported for the unscanned provider.
      refute_nil rows[2][:updated_at]
      assert_equal false, rows[2][:stale]

      # A budget exactly covering the file is not truncation.
      row = ProviderHealth.report([providers[0]], root, now: NOW,
                                  max_total_bytes: 160)[0]
      assert_equal 10, row[:entries]
      assert_equal false, row[:truncated]
    end
  end

  # A provider file that is one huge line must not be loaded whole:
  # the retained line is capped, the entry still counts, following
  # lines are still scanned, and the row is flagged truncated.
  def test_huge_single_line_is_capped_not_loaded_whole
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/huge.list",
                     "#{'a' * 5000}\n+.example.com\n", NOW - 60)
      providers = [{"name" => "huge", "type" => "http",
                    "format" => "text",
                    "path" => "./rule_provider/huge.list"}]
      row = ProviderHealth.report(providers, root, now: NOW,
                                  max_line_bytes: 1024)[0]
      assert_equal 2, row[:entries]
      assert_equal true, row[:truncated]
    end
  end

  def test_huge_flow_payload_line_counts_lower_bound
    Dir.mktmpdir do |root|
      items = Array.new(100) { |i| "+.h#{i}.example.com" }
      write_provider(root, "rule_provider/flow.yaml",
                     "payload: [#{items.join(', ')}]\n", NOW - 60)
      providers = [{"name" => "flow", "type" => "http",
                    "format" => "yaml",
                    "path" => "./rule_provider/flow.yaml"}]
      row = ProviderHealth.report(providers, root, now: NOW,
                                  max_line_bytes: 64)[0]
      assert_equal true, row[:truncated]
      assert_operator row[:entries], :>=, 1
      assert_operator row[:entries], :<, 100
    end
  end

  # 10k inline providers share the same budget instead of each
  # scanning its payload in full.
  def test_many_inline_providers_share_the_budget
    providers = Array.new(10_000) do |i|
      {"name" => "p#{i}", "type" => "inline",
       "payload" => ["+.example.com"]}
    end
    rows = ProviderHealth.report(providers, "/nonexistent", now: NOW,
                                 max_total_bytes: 1400)
    assert_equal 10_000, rows.length
    assert_equal 10_000, rows.map { |row| row[:name] }.uniq.length
    counted = rows.sum { |row| row[:entries] || 0 }
    assert_operator counted, :<=, 101
    assert_operator rows.count { |row| row[:truncated] }, :>=, 9_900
    assert_equal false, rows.first[:truncated]
    assert_equal 1, rows.first[:entries]
  end

  def test_symbol_keys_and_epoch_now
    Dir.mktmpdir do |root|
      write_provider(root, "rule_provider/ads.yaml",
                     yaml_payload("+.example.com"), NOW - 60)
      providers = [{name: "ads", type: "http", format: "yaml",
                    path: "./rule_provider/ads.yaml", interval: 3600}]
      row = ProviderHealth.report(providers, root, now: NOW.to_i)[0]
      assert_equal "ads", row[:name]
      assert_equal false, row[:stale]
    end
  end
end
