require_relative "test_helper"
$LOAD_PATH.unshift File.join(
  TestPaths::PACKAGE, "root", "usr", "libexec", "openclash-rules-studio", "lib"
)
require "provider_search"
require "tmpdir"
require "fileutils"

class ProviderSearchTest < Minitest::Test
  include OpenclashRulesStudio

  def inline(name, behavior, payload)
    { "name" => name, "type" => "inline", "behavior" => behavior,
      "payload" => payload }
  end

  def search(providers, query, root = "/nonexistent")
    ProviderSearch.new(providers, file_root: root).search(query)
  end

  def entries(result)
    result["results"].map { |row| row["entry"] }
  end

  def test_exact_prefix_substring_ranking_across_providers
    providers = [
      inline("B", "domain", ["www.example.com", "example.com.evil.test"]),
      inline("A", "domain", ["+.example.com", "sub.example.com"])
    ]
    result = search(providers, "example.com")

    assert_equal "example.com", result["query"]
    # "+.example.com" is exact via its bare-domain form; the
    # prefix hit beats plain substring hits; shorter first there.
    assert_equal ["+.example.com", "example.com.evil.test",
                  "sub.example.com", "www.example.com"], entries(result)
    assert_equal %w[A B A B], result["results"].map { |r| r["provider"] }
    assert_equal ["domain"], result["results"].map { |r| r["behavior"] }.uniq
    assert_equal 4, result["scanned"]
    assert_equal 0, result["skipped_providers"]
    assert_equal false, result["truncated"]
  end

  def test_separator_insensitive_and_subsequence_tiers
    providers = [inline("A", "domain",
                        ["example.com", "ex-ample.test", "e-x-a-m-p-l-e.test",
                         "unrelated.test"])]
    # Separator-insensitive: "example-com" normalises to the same
    # letters as "example.com".
    result = search(providers, "example-com")
    assert_equal "example.com", entries(result).first

    # Subsequence only: e..x..m..p..l in order, never contiguous.
    result = search(providers, "exmpl")
    assert_includes entries(result), "example.com"
    refute_includes entries(result), "unrelated.test"
  end

  def test_edit_distance_tier_finds_typos_but_not_far_entries
    providers = [inline("A", "domain",
                        ["example.com", "exampel.com", "examples.com",
                         "simple.com", "completely-different.test"])]
    result = search(providers, "example.com")
    # Exact first, then the distance-1/2 typos; "simple.com" is
    # more than 2 edits from the query once normalised.
    assert_equal "example.com", entries(result).first
    assert_includes entries(result), "exampel.com"
    assert_includes entries(result), "examples.com"
    refute_includes entries(result), "simple.com"
    refute_includes entries(result), "completely-different.test"
  end

  def test_classical_payload_and_ipcidr_entries
    providers = [
      inline("C", "classical",
             ["DOMAIN-SUFFIX,classical.example.com",
              "IP-CIDR,192.0.2.0/24,no-resolve"]),
      inline("I", "ipcidr", ["198.51.100.0/24", "2001:db8::/32"])
    ]
    result = search(providers, "classical.example.com")
    assert_equal ["DOMAIN-SUFFIX,classical.example.com"], entries(result)
    assert_equal "classical", result["results"].first["behavior"]

    result = search(providers, "192.0.2.0/24")
    assert_equal ["IP-CIDR,192.0.2.0/24,no-resolve"], entries(result)

    result = search(providers, "2001:db8")
    assert_equal ["2001:db8::/32"], entries(result)
    assert_equal "ipcidr", result["results"].first["behavior"]
  end

  def test_file_providers_reuse_loader_and_skip_unreadable
    Dir.mktmpdir do |root|
      dir = File.join(root, "rule_provider")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "ads.yaml"),
                 "payload:\n  - '+.ads.example.com'\n  - exact.example.net\n")
      File.write(File.join(dir, "list.txt"), "# comment\n+.tracker.example.com\n")
      providers = [
        { "name" => "ads", "type" => "http", "behavior" => "domain",
          "format" => "yaml", "path" => "./rule_provider/ads.yaml" },
        { "name" => "list", "type" => "http", "behavior" => "domain",
          "format" => "text", "path" => "./rule_provider/list.txt" },
        { "name" => "bin", "type" => "http", "behavior" => "domain",
          "format" => "mrs", "path" => "./rule_provider/bin.mrs" },
        { "name" => "gone", "type" => "http", "behavior" => "domain",
          "format" => "yaml", "path" => "./rule_provider/gone.yaml" },
        { "name" => "odd", "type" => "http", "behavior" => "weird",
          "format" => "yaml", "path" => "./rule_provider/ads.yaml" }
      ]
      result = search(providers, "example.com", root)

      assert_equal ["+.ads.example.com", "+.tracker.example.com"],
                   entries(result)
      assert_equal 3, result["skipped_providers"]
      assert_equal 3, result["scanned"]
    end
  end

  def test_symlink_escape_is_skipped_not_read
    Dir.mktmpdir do |root|
      outside = File.join(root, "outside.yaml")
      File.write(outside, "payload:\n  - '+.secret.example.com'\n")
      FileUtils.mkdir_p(File.join(root, "rule_provider"))
      File.symlink(outside, File.join(root, "rule_provider", "ads.yaml"))
      providers = [{ "name" => "ads", "type" => "file", "behavior" => "domain",
                     "path" => "./rule_provider/ads.yaml" }]
      result = search(providers, "secret", root)

      assert_equal [], result["results"]
      assert_equal 1, result["skipped_providers"]
    end
  end

  def test_result_cap_and_truncated_flag
    payload = (1..80).map { |i| "host#{i}.example.com" }
    result = search([inline("A", "domain", payload)], "example.com")

    assert_equal ProviderSearch::MAX_RESULTS, result["results"].length
    assert_equal true, result["truncated"]
    assert_equal 80, result["scanned"]
  end

  def test_scan_cap_and_truncated_flag
    payload = (1..30).map { |i| "host#{i}.example.com" }
    original = ProviderSearch::MAX_SCANNED
    verbose = $VERBOSE
    begin
      $VERBOSE = nil
      ProviderSearch.send(:remove_const, :MAX_SCANNED)
      ProviderSearch.const_set(:MAX_SCANNED, 10)
      result = search([inline("A", "domain", payload)], "example.com")
    ensure
      $VERBOSE = nil
      ProviderSearch.send(:remove_const, :MAX_SCANNED)
      ProviderSearch.const_set(:MAX_SCANNED, original)
      $VERBOSE = verbose
    end

    assert_equal 10, result["scanned"]
    assert_equal true, result["truncated"]
  end

  def test_oversized_entries_are_skipped_with_truncated_flag
    payload = ["#{"a" * 5_000}.example.com", "example.com"]
    result = search([inline("A", "domain", payload)], "example.com")

    assert_equal ["example.com"], entries(result)
    assert_equal true, result["truncated"]
    assert_equal 2, result["scanned"]
  end

  def test_duplicate_entries_reported_once_per_provider
    providers = [
      inline("A", "domain", ["example.com", "example.com"]),
      inline("B", "domain", ["example.com"])
    ]
    result = search(providers, "example.com")

    assert_equal %w[A B], result["results"].map { |r| r["provider"] }
  end

  def test_invalid_queries_raise
    providers = [inline("A", "domain", ["example.com"])]
    [nil, 42, "", "   ", "a" * 129, "bad\x01query"].each do |bad|
      assert_raises(ProviderSearch::InvalidQuery, bad.inspect) do
        search(providers, bad)
      end
    end
  end

  def test_no_providers_and_no_match
    result = search([], "example.com")
    assert_equal [], result["results"]
    assert_equal 0, result["scanned"]
    assert_equal false, result["truncated"]

    result = search([inline("A", "domain", ["example.com"])], "zzzzzz.test")
    assert_equal [], result["results"]
  end

  # B1: search must never read outside the provider whitelist,
  # however the draft/live provider is configured. Every file
  # below exists and would match; only whitelisted paths (and
  # the default probe / inline payload) may be searched.
  def test_search_enforces_provider_path_whitelist
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "rule_provider", "sub"))
      FileUtils.mkdir_p(File.join(root, "proxy_provider"))
      FileUtils.mkdir_p(File.join(root, "custom"))
      secret = "payload:\n  - '+.secret.example.com'\n"
      File.write(File.join(root, "config.yaml"), secret)
      File.write(File.join(root, "custom", "secret.yaml"), secret)
      File.write(File.join(root, "rule_provider", "sub", "secret.yaml"), secret)
      File.write(File.join(root, "rule_provider", "secret.json"), secret)
      File.write(File.join(root, "rule_provider", "ads.yaml"),
                 "payload:\n  - '+.ads.example.com'\n")
      File.write(File.join(root, "proxy_provider", "proxy.yml"),
                 "payload:\n  - '+.proxy.example.com'\n")
      File.write(File.join(root, "rule_provider", "list.txt"),
                 "+.text.example.com\n")
      File.write(File.join(root, "rule_provider", "list.list"),
                 "+.listed.example.com\n")
      File.write(File.join(root, "rule_provider", "DefaultList.yaml"),
                 "payload:\n  - '+.default.example.com'\n")

      bad_paths = [
        "./config.yaml", "./custom/secret.yaml",
        "./rule_provider/sub/secret.yaml", "./rule_provider/secret.json",
        "rule_provider/ads.yaml", "/etc/passwd.yaml",
        "./rule_provider/../config.yaml", "./rule_provider/..yaml",
        " ./rule_provider/ads.yaml", "./rule_provider/ads.yaml ",
        "./rule_provider/ads.YAML", "./other_provider/ads.yaml"
      ]
      providers = bad_paths.each_with_index.map do |path, index|
        { "name" => "bad#{index}", "type" => "file", "behavior" => "domain",
          "format" => "yaml", "path" => path }
      end
      providers += [
        { "name" => "ads", "type" => "http", "behavior" => "domain",
          "format" => "yaml", "path" => "./rule_provider/ads.yaml" },
        { "name" => "proxy", "type" => "file", "behavior" => "domain",
          "format" => "yaml", "path" => "/etc/openclash/proxy_provider/proxy.yml" },
        { "name" => "text", "type" => "http", "behavior" => "domain",
          "format" => "text", "path" => "./rule_provider/list.txt" },
        { "name" => "listed", "type" => "http", "behavior" => "domain",
          "format" => "text", "path" => "./rule_provider/list.list" },
        { "name" => "DefaultList", "type" => "http", "behavior" => "domain",
          "format" => "yaml" },
        inline("inline", "domain", ["+.inline.example.com"])
      ]
      result = search(providers, "example.com", root)

      assert_equal ["+.ads.example.com", "+.default.example.com",
                    "+.inline.example.com", "+.listed.example.com",
                    "+.proxy.example.com", "+.text.example.com"],
                   entries(result).sort
      assert_equal bad_paths.length, result["skipped_providers"]
      refute entries(result).any? { |entry| entry.include?("secret") }
    end
  end

  def test_search_enforces_provider_type_and_format
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "rule_provider"))
      File.write(File.join(root, "rule_provider", "ads.yaml"),
                 "payload:\n  - '+.ads.example.com'\n")
      base = { "behavior" => "domain", "format" => "yaml",
               "path" => "./rule_provider/ads.yaml" }
      providers = [
        base.merge("name" => "evil-type", "type" => "evil"),
        base.merge("name" => "no-type"),
        base.merge("name" => "evil-format", "type" => "file",
                   "format" => "evil"),
        base.merge("name" => "upper-format", "type" => "file",
                   "format" => "YAML"),
        { "name" => "inline-bad-path", "type" => "inline",
          "behavior" => "domain", "path" => "./config.yaml",
          "payload" => ["+.inline.example.com"] },
        { "name" => "inline-bad-format", "type" => "inline",
          "behavior" => "domain", "format" => "evil",
          "payload" => ["+.inline.example.com"] },
        inline("inline", "domain", ["+.inline.example.com"])
      ]
      result = search(providers, "example.com", root)

      assert_equal %w[inline upper-format],
                   result["results"].map { |row| row["provider"] }.sort
      assert_equal 5, result["skipped_providers"]
    end
  end

  def test_search_redacts_returned_entries_and_provider_names
    providers = [
      inline("classical", "classical",
             ["password: syntheticsecret123.example.com"]),
      inline("token: syntheticsecret123", "domain", ["example.com"])
    ]
    result = search(providers, "example.com")

    assert_equal 2, result["results"].length
    result["results"].each do |row|
      refute_includes row["entry"], "syntheticsecret123"
      refute_includes row["provider"], "syntheticsecret123"
    end
    assert_includes entries(result), "example.com"
  end

  # M-B1: one total byte budget across providers. A file that
  # does not fit the remaining budget is refused unread
  # (skipped + truncated) and smaller later providers still run.
  def test_search_total_byte_budget_across_file_providers
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "rule_provider"))
      big = "payload:\n" + (1..40).map { |i| "  - host#{i}.example.com\n" }.join
      File.write(File.join(root, "rule_provider", "big1.yaml"), big)
      File.write(File.join(root, "rule_provider", "big2.yaml"), big)
      File.write(File.join(root, "rule_provider", "small.yaml"),
                 "payload:\n  - small.example.com\n")
      providers = %w[big1 big2 small].map do |name|
        { "name" => name, "type" => "http", "behavior" => "domain",
          "format" => "yaml", "path" => "./rule_provider/#{name}.yaml" }
      end
      budget = big.bytesize + 100
      result = ProviderSearch.new(providers, file_root: root,
                                             max_total_bytes: budget)
                             .search("example.com")

      assert_equal true, result["truncated"]
      assert_equal 1, result["skipped_providers"]
      assert_includes entries(result), "small.example.com"
      assert_equal %w[big1 small],
                   result["results"].map { |row| row["provider"] }.uniq.sort
    end
  end

  def test_search_total_byte_budget_cuts_inline_payload
    payload = (1..10).map { |i| "host#{i}.example.com" }
    # Each entry charges bytesize + 1; two entries fit in 40.
    result = ProviderSearch.new([inline("A", "domain", payload)],
                                file_root: "/nonexistent",
                                max_total_bytes: 40)
                           .search("example.com")

    assert_equal 2, result["scanned"]
    assert_equal true, result["truncated"]
    assert_equal 0, result["skipped_providers"]
  end

  def test_search_budget_exhaustion_skips_remaining_providers
    providers = [
      inline("A", "domain", ["a.example.com"]),
      inline("B", "domain", ["b.example.com"])
    ]
    result = ProviderSearch.new(providers, file_root: "/nonexistent",
                                           max_total_bytes: 14)
                           .search("example.com")

    assert_equal ["a.example.com"], entries(result)
    assert_equal true, result["truncated"]
    assert_equal 1, result["skipped_providers"]
  end

  # M-B1: monotonic deadline across providers, mid-scan and in
  # the edit-distance pass; truncated/skipped stay honest.
  def fake_clock(values)
    queue = values.dup
    -> { queue.length > 1 ? queue.shift : queue.first }
  end

  def test_search_deadline_stops_before_next_provider
    providers = [
      inline("A", "domain", ["a.example.com"]),
      inline("B", "domain", ["b.example.com"]),
      inline("C", "domain", ["c.example.com"])
    ]
    result = ProviderSearch.new(providers, file_root: "/nonexistent",
                                           max_seconds: 5.0,
                                           clock: fake_clock([0.0, 0.0, 100.0]))
                           .search("example.com")

    assert_equal ["a.example.com"], entries(result)
    assert_equal true, result["truncated"]
    assert_equal 2, result["skipped_providers"]
  end

  def test_search_deadline_stops_mid_scan
    payload = (1..3_000).map { |i| "host#{i}.example.com" }
    providers = [inline("A", "domain", payload),
                 inline("B", "domain", ["b.example.com"])]
    result = ProviderSearch.new(providers, file_root: "/nonexistent",
                                           max_seconds: 5.0,
                                           clock: fake_clock([0.0, 0.0, 100.0]))
                           .search("example.com")

    assert_equal 1_024, result["scanned"]
    assert_equal true, result["truncated"]
    assert_equal 1, result["skipped_providers"]
  end

  def test_search_deadline_stops_edit_distance_pass
    providers = [inline("A", "domain", ["exampel.com"])]
    result = ProviderSearch.new(providers, file_root: "/nonexistent",
                                           max_seconds: 5.0,
                                           clock: fake_clock([0.0, 0.0, 100.0]))
                           .search("example.com")

    assert_equal [], result["results"]
    assert_equal true, result["truncated"]
  end

  # Error-path budget: a provider file read fully and then
  # rejected (bad YAML / invalid UTF-8 / no payload list) must
  # charge its bytes against the total budget. Budget is one
  # byte short of bad+good: if the bad read were free, the
  # good provider would be searched and found; charged, it is
  # refused unread. Exact-fit budget finds it (no overcharge).
  def test_search_charges_bytes_for_rejected_provider_files
    good = "payload:\n  - good.example.com\n"
    bad_contents = {
      "bad-yaml" => "payload: [unclosed\n" + ("#pad\n" * 120),
      "no-payload" => "other: #{'x' * 600}\n",
      "invalid-utf8" => ("\xFF".b * 600)
    }
    bad_contents.each do |label, bad|
      Dir.mktmpdir do |root|
        dir = File.join(root, "rule_provider")
        FileUtils.mkdir_p(dir)
        File.binwrite(File.join(dir, "bad.yaml"), bad)
        File.write(File.join(dir, "good.yaml"), good)
        providers = %w[bad good].map do |name|
          { "name" => name, "type" => "file", "behavior" => "domain",
            "format" => "yaml", "path" => "./rule_provider/#{name}.yaml" }
        end

        short = ProviderSearch.new(
          providers, file_root: root,
          max_total_bytes: bad.bytesize + good.bytesize - 1
        ).search("example.com")
        assert_equal [], entries(short), label
        assert_equal 2, short["skipped_providers"], label
        assert_equal true, short["truncated"], label

        exact = ProviderSearch.new(
          providers, file_root: root,
          max_total_bytes: bad.bytesize + good.bytesize
        ).search("example.com")
        assert_equal ["good.example.com"], entries(exact), label
        assert_equal 1, exact["skipped_providers"], label
      end
    end
  end
end
