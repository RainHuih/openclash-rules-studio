require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/draft_store"

class DraftStoreTest < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("draft-store")
    @state_dir = File.join(@tmpdir, "state")
    @draft_path = File.join(@state_dir, "draft.json")
    @store = OpenclashRulesStudio::DraftStore.new(@state_dir)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir)
  end

  def test_save_assigns_opaque_revision_and_uses_mode_600
    result = @store.save(
      { "rules" => [], "providers" => [], "fake_ip_filters" => [] },
      "digest-1"
    )

    assert_kind_of String, result["revision"]
    refute_empty result["revision"]
    assert_equal "600", format("%o", File.stat(@draft_path).mode & 0777)
    assert_equal "draft", result["state"]
  end

  def test_changed_source_digest_rejects_stale_draft
    @store.save({ "rules" => [] }, "old-digest")
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @store.check_base("new-digest")
    end

    assert_equal "stale_draft", error.code
  end

  def test_update_requires_current_revision
    first = @store.save({ "rules" => [] }, "digest-1")
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @store.save({ "rules" => [] }, "digest-1")
    end
    assert_equal "draft_revision", error.code

    result = @store.save({ "rules" => [] }, "digest-1", first["revision"])
    refute_equal first["revision"], result["revision"]
  end

  def test_revision_never_repeats_after_discard_and_recreate
    first = @store.save({ "rules" => [] }, "digest-1")
    @store.discard(first["revision"])
    second = @store.save({ "rules" => [] }, "digest-1")

    refute_equal first["revision"], second["revision"],
                 "discard+recreate must not reuse the revision (ABA)"
    # A late apply discarding by the old revision must not delete the new draft.
    assert_raises(OpenclashRulesStudio::Conflict) { @store.discard(first["revision"]) }
    refute_nil @store.read
  end

  def test_discard_with_stale_revision_is_rejected
    saved = @store.save({ "rules" => [] }, "digest-1")
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @store.discard("stale-revision")
    end
    assert_equal "draft_revision", error.code
    refute_nil @store.read

    @store.discard(saved["revision"])
    assert_nil @store.read
  end

  def test_concurrent_saves_with_same_revision_only_one_wins
    first = @store.save({ "rules" => [] }, "digest-1")
    results = Queue.new
    threads = 2.times.map do
      Thread.new do
        store = OpenclashRulesStudio::DraftStore.new(@state_dir)
        begin
          store.save({ "rules" => [] }, "digest-1", first["revision"])
          results << :ok
        rescue OpenclashRulesStudio::Conflict
          results << :conflict
        end
      end
    end
    threads.each(&:join)

    assert_equal [:conflict, :ok], [results.pop, results.pop].sort
    refute_equal first["revision"], @store.read["revision"]
  end

  # Round 5 (non-blocking): a corrupt draft.json cannot be
  # revision-checked; explicit discard deletes it (self-heal) instead
  # of wedging every later save/discard on invalid_draft.
  def test_discard_self_heals_corrupt_draft
    @store.save({ "rules" => [] }, "digest-1")
    File.write(@draft_path, "{not json")

    assert_equal true, @store.discard("any-revision")
    refute File.exist?(@draft_path)
    assert_nil @store.read

    # And a fresh draft can be saved afterwards.
    saved = @store.save({ "rules" => [] }, "digest-1")
    refute_empty saved["revision"]
  end

  def test_discard_removes_the_current_draft
    @store.save({ "rules" => [] }, "digest-1")
    @store.discard

    assert_nil @store.read
    refute File.exist?(@draft_path)
  end

  # Non-Hash JSON draft (array/string/number) used to raise
  # TypeError in every caller indexing it as a Hash. It is
  # quarantined aside and self-heals as "no draft".
  def test_non_hash_draft_is_quarantined_and_self_heals
    FileUtils.mkdir_p(@state_dir)
    ["[]", "\"text\"", "42", "true"].each do |contents|
      File.write(@draft_path, contents)

      assert_nil @store.read, "non-Hash draft #{contents} must not raise"
      refute File.exist?(@draft_path)
    end
    assert_equal 4, Dir.glob("#{@draft_path}.corrupt-*").length

    saved = @store.save({ "rules" => [] }, "digest-1")
    refute_empty saved["revision"]
    assert_equal saved["revision"], @store.read["revision"]
  end

  def test_corrupt_draft_is_quarantined_on_read
    FileUtils.mkdir_p(@state_dir)
    File.write(@draft_path, "{not json")

    assert_nil @store.read
    refute File.exist?(@draft_path)
    assert_equal 1, Dir.glob("#{@draft_path}.corrupt-*").length
  end

  # Abandoned draft atomic-write temps (secret-bearing) older
  # than the threshold are swept under the draft lock.
  def test_orphan_draft_temps_are_swept_on_save
    FileUtils.mkdir_p(@state_dir)
    old = Time.now - 7200
    orphan = File.join(@state_dir, "draft.json.tmp.123.abcdef")
    File.write(orphan, "secret\n")
    File.utime(old, old, orphan)
    fresh = File.join(@state_dir, "draft.json.tmp.456.abcdef")
    File.write(fresh, "secret\n")

    @store.save({ "rules" => [] }, "digest-1")

    refute File.exist?(orphan)
    assert File.exist?(fresh)
  end
end
