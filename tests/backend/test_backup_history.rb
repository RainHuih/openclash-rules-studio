require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/backup_history"

class BackupHistoryTest < Minitest::Test
  History = OpenclashRulesStudio::BackupHistory

  def setup
    @tmpdir = Dir.mktmpdir("backup-history")
    @root = File.join(@tmpdir, "backup")
    FileUtils.mkdir_p(@root)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir)
  end

  def make_backup(id, rules: "rules-a\n", filters: "filters-a\n",
                  metadata: :default, mtime: nil)
    directory = File.join(@root, id)
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, "openclash_custom_rules.list"), rules) if rules
    if filters
      File.write(File.join(directory, "openclash_custom_fake_filter.list"), filters)
    end
    case metadata
    when :default
      File.write(
        File.join(directory, "metadata.json"),
        JSON.generate(
          "created_at" => "2026-12-20T01:02:03Z",
          "before_digest" => Digest::SHA256.hexdigest("#{rules}\0#{filters}")
        )
      )
    when :none
      nil
    else
      File.write(File.join(directory, "metadata.json"), metadata)
    end
    File.utime(mtime, mtime, directory) if mtime
    directory
  end

  def test_list_returns_id_time_size_and_pair_sha256
    make_backup("rules-studio-20261220T010203-0123abcd",
                rules: "rules-a\n", filters: "filters-a\n")

    entries = History.list(@root)

    assert_equal 1, entries.length
    entry = entries.first
    assert_equal "rules-studio-20261220T010203-0123abcd", entry["id"]
    assert_equal "2026-12-20T01:02:03Z", entry["time"]
    assert_equal "rules-a\n".bytesize + "filters-a\n".bytesize, entry["size"]
    assert_equal Digest::SHA256.hexdigest("rules-a\n\0filters-a\n"),
                 entry["sha256"]
  end

  def test_list_is_newest_first_by_stamp_then_mtime_then_name
    make_backup("rules-studio-20261219T235959-aaaaaaaa")
    make_backup("rules-studio-20261220T010203-bbbbbbbb",
                mtime: Time.utc(2026, 12, 20, 1, 2, 3))
    make_backup("rules-studio-20261220T010203-cccccccc",
                mtime: Time.utc(2026, 12, 20, 1, 2, 4))

    assert_equal %w[
      rules-studio-20261220T010203-cccccccc
      rules-studio-20261220T010203-bbbbbbbb
      rules-studio-20261219T235959-aaaaaaaa
    ], History.list(@root).map { |entry| entry["id"] }
  end

  def test_list_time_falls_back_to_id_stamp_without_metadata
    make_backup("rules-studio-20261220T010203-0123abcd", metadata: :none)

    assert_equal "2026-12-20T01:02:03Z", History.list(@root).first["time"]
  end

  def test_list_time_falls_back_when_metadata_is_malformed
    make_backup("rules-studio-20261220T010203-0123abcd",
                metadata: "{not json")

    assert_equal "2026-12-20T01:02:03Z", History.list(@root).first["time"]
  end

  def test_list_ignores_non_backup_names_files_and_incomplete_pairs
    make_backup("rules-studio-20261220T010203-0123abcd")
    make_backup("other-backup-20261220T010203-0123abcd")
    make_backup("rules-studio-20261220T010203-0123ABCd") # uppercase hex
    make_backup("rules-studio-20261220T010203-0123abc") # short suffix
    make_backup("rules-studio-20261220T010204-0123abcd", filters: nil)
    make_backup("rules-studio-20261220T010205-0123abcd", rules: nil)
    File.write(File.join(@root, "rules-studio-20261220T010206-0123abcd"),
               "a file, not a directory")

    assert_equal ["rules-studio-20261220T010203-0123abcd"],
                 History.list(@root).map { |entry| entry["id"] }
  end

  def test_list_excludes_oversized_pairs_by_stat
    oversized = make_backup("rules-studio-20261220T010203-0123abcd")
    File.truncate(
      File.join(oversized, "openclash_custom_rules.list"),
      History::MAX_RULES_BYTES + 1
    )

    assert_equal [], History.list(@root)
  end

  # Listing is metadata-only (lstat + metadata.json): it must not
  # read/hash payloads, so a non-UTF-8 pair is listed by size
  # while read still refuses it, and sha256 comes from the
  # recorded before_digest -- or is nil without one -- never
  # from hashing the pair during list.
  def test_list_does_not_read_payloads
    make_backup("rules-studio-20261220T010203-0123abcd",
                rules: "bad \xFF bytes\n".b, metadata: :none)
    recorded = "a" * 64
    make_backup(
      "rules-studio-20261220T010204-0123abcd",
      metadata: JSON.generate(
        "created_at" => "2026-12-20T01:02:04Z",
        "before_digest" => recorded
      )
    )

    entries = History.list(@root)
    assert_equal 2, entries.length
    by_id = entries.to_h { |entry| [entry["id"], entry] }
    assert_nil by_id["rules-studio-20261220T010203-0123abcd"]["sha256"]
    # The recorded digest is shown as recorded even though the
    # payload does not hash to it: list does not verify (restore
    # refuses the mismatch instead).
    assert_equal recorded,
                 by_id["rules-studio-20261220T010204-0123abcd"]["sha256"]
    assert_nil History.read(@root, "rules-studio-20261220T010203-0123abcd")
  end

  def test_metadata_returns_parsed_hash_or_nil
    make_backup("rules-studio-20261220T010203-0123abcd")
    make_backup("rules-studio-20261220T010204-0123abcd", metadata: :none)
    make_backup("rules-studio-20261220T010205-0123abcd",
                metadata: "{not json")

    metadata = History.metadata(@root, "rules-studio-20261220T010203-0123abcd")
    assert_equal Digest::SHA256.hexdigest("rules-a\n\0filters-a\n"),
                 metadata["before_digest"]
    assert_nil History.metadata(@root, "rules-studio-20261220T010204-0123abcd")
    assert_nil History.metadata(@root, "rules-studio-20261220T010205-0123abcd")
    assert_nil History.metadata(@root, "../escape")
    assert_nil History.metadata(@root, nil)
  end

  def test_list_caps_at_max_listed_newest
    (History::MAX_LISTED + 5).times do |index|
      make_backup(format("rules-studio-20261220T01%04d-%08x", index, index),
                  metadata: :none)
    end

    entries = History.list(@root)

    assert_equal History::MAX_LISTED, entries.length
    assert_equal format("rules-studio-20261220T01%04d-%08x",
                        History::MAX_LISTED + 4, History::MAX_LISTED + 4),
                 entries.first["id"]
  end

  def test_list_returns_empty_for_missing_or_non_directory_root
    assert_equal [], History.list(File.join(@tmpdir, "missing"))
    file_root = File.join(@tmpdir, "a-file")
    File.write(file_root, "x")
    assert_equal [], History.list(file_root)
    assert_equal [], History.list(nil)
    assert_equal [], History.list("")
  end

  def test_read_returns_exact_pair_text_including_unicode
    make_backup("rules-studio-20261220T010203-0123abcd",
                rules: "DOMAIN,example.com,Proxy # synthetic\n",
                filters: "+.example.com\n")

    result = History.read(@root, "rules-studio-20261220T010203-0123abcd")

    assert_equal "DOMAIN,example.com,Proxy # synthetic\n", result["rules_text"]
    assert_equal "+.example.com\n", result["filters_text"]
    assert_equal Encoding::UTF_8, result["rules_text"].encoding
  end

  def test_read_rejects_traversal_and_malformed_ids
    make_backup("rules-studio-20261220T010203-0123abcd")
    # A real backup outside the root that traversal would reach.
    outside = File.join(@tmpdir, "outside")
    FileUtils.mkdir_p(outside)
    File.write(File.join(outside, "openclash_custom_rules.list"), "outside\n")
    File.write(File.join(outside, "openclash_custom_fake_filter.list"), "x\n")

    [
      "../outside",
      "..",
      ".",
      "rules-studio-20261220T010203-0123abcd/../outside",
      "rules-studio-20261220T010203-0123abcd/extra",
      "/etc/openclash/backup/rules-studio-20261220T010203-0123abcd",
      "rules-studio-20261220T010203-0123abcd\0",
      "rules-studio-20261220T010203-0123ABCd",
      "",
      nil,
      42
    ].each do |id|
      assert_nil History.read(@root, id), "id #{id.inspect} must be rejected"
    end
  end

  def test_read_returns_nil_for_missing_or_incomplete_backup
    make_backup("rules-studio-20261220T010203-0123abcd", filters: nil)

    assert_nil History.read(@root, "rules-studio-20261220T010203-0123abcd")
    assert_nil History.read(@root, "rules-studio-20261220T010204-0123abcd")
    assert_nil History.read(File.join(@tmpdir, "missing"),
                            "rules-studio-20261220T010203-0123abcd")
  end

  def test_symlinked_backup_directory_is_never_followed
    real = make_backup("rules-studio-20261220T010203-0123abcd")
    File.symlink(real, File.join(@root, "rules-studio-20261220T010204-0123abcd"))

    assert_equal ["rules-studio-20261220T010203-0123abcd"],
                 History.list(@root).map { |entry| entry["id"] }
    assert_nil History.read(@root, "rules-studio-20261220T010204-0123abcd")
  end

  def test_symlinked_payload_files_are_never_followed
    directory = make_backup("rules-studio-20261220T010203-0123abcd")
    outside = File.join(@tmpdir, "outside-rules.list")
    File.write(outside, "outside secret text\n")
    rules_path = File.join(directory, "openclash_custom_rules.list")
    File.unlink(rules_path)
    File.symlink(outside, rules_path)

    assert_equal [], History.list(@root)
    assert_nil History.read(@root, "rules-studio-20261220T010203-0123abcd")
  end

  def test_symlinked_metadata_is_ignored_not_followed
    directory = make_backup("rules-studio-20261220T010203-0123abcd",
                            metadata: :none)
    outside = File.join(@tmpdir, "outside-metadata.json")
    File.write(outside, JSON.generate("created_at" => "1999-01-01T00:00:00Z"))
    File.symlink(outside, File.join(directory, "metadata.json"))

    entry = History.list(@root).first

    refute_nil entry
    assert_equal "2026-12-20T01:02:03Z", entry["time"]
  end

  def test_symlinked_root_is_never_followed
    make_backup("rules-studio-20261220T010203-0123abcd")
    link_root = File.join(@tmpdir, "backup-link")
    File.symlink(@root, link_root)

    assert_equal [], History.list(link_root)
    assert_nil History.read(link_root, "rules-studio-20261220T010203-0123abcd")
  end
end
