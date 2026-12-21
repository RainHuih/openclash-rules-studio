require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/file_editor"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/apply_manager"

class ApplyManagerTest < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  class FakeDraftStore
    attr_reader :discard_count

    def initialize
      @discard_count = 0
    end

    def discard(_expected_revision = nil)
      @discard_count += 1
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir("apply-manager")
    @rules_path = File.join(@tmpdir, "custom_rules.list")
    @filters_path = File.join(@tmpdir, "custom_fake_filter.list")
    FileUtils.cp(File.join(FIXTURES, "custom_rules.list"), @rules_path)
    FileUtils.cp(File.join(FIXTURES, "custom_fake_filter.list"), @filters_path)

    @editor = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path)
    @snapshot = @editor.load
    @candidate = @editor.render(@snapshot.to_draft)
    @candidate["base_digest"] = @snapshot.digest
    @candidate["required_groups"] = ["DIRECT", "REJECT"]
    @candidate["changed_providers"] = ["ProviderB-All"]

    @fake_state = File.join(@tmpdir, "fake-openclash")
    ENV["FAKE_OPENCLASH_STATE"] = @fake_state
    @ready_path = File.join(@tmpdir, "controller-ready.json")
    @controller_pid = nil
    start_controller

    @draft_store = FakeDraftStore.new
    @manager = build_manager
  end

  def teardown
    stop_controller
    FileUtils.remove_entry(@tmpdir)
    %w[FAKE_OPENCLASH_STATE CORE_EXIT RESTART_FAIL_FIRST FAKE_PROVIDER_STATUS FAKE_PROVIDER_STATUSES FAKE_HEALTH_STATUS FAKE_HEALTH_FAIL_FIRST].each { |key| ENV.delete(key) }
  end

  # M-B2: the apply-time provider refresh encoder must not emit
  # a bare dot segment either.
  def test_refresh_encoder_encodes_dot_segments
    assert_equal "%2E", @manager.send(:encode_path_segment, ".")
    assert_equal "%2E%2E", @manager.send(:encode_path_segment, "..")
    assert_equal "my.list", @manager.send(:encode_path_segment, "my.list")
  end

  def test_core_failure_restores_every_managed_file
    before = [read_rules, read_filters]
    ENV["CORE_EXIT"] = "1"

    result = @manager.apply(@candidate)

    assert_equal "rolled_back", result["state"], result.inspect
    assert_equal before, [read_rules, read_filters]
    assert_equal 1, restart_count
  end

  def test_core_validation_receives_openclash_safe_paths
    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_equal(
      "/usr/share/openclash/ui:/etc/ssl",
      File.read(File.join(@fake_state, "core-safe-paths"))
    )
  end

  def test_success_reloads_exactly_once
    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_equal 1, restart_count
    assert_equal 1, @draft_store.discard_count
  end

  def test_stale_digest_does_not_touch_managed_files
    before = [read_rules, read_filters]
    @candidate["base_digest"] = "stale"

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"]
    assert_equal "stale_draft", result["code"]
    assert_equal before, [read_rules, read_filters]
  end

  def test_restart_failure_rolls_back_and_retries_reload
    before = [read_rules, read_filters]
    ENV["RESTART_FAIL_FIRST"] = "1"

    result = @manager.apply(@candidate)

    assert_equal "rolled_back", result["state"], result.inspect
    assert_equal before, [read_rules, read_filters]
    assert_equal 2, restart_count
  end

  def test_provider_refresh_failure_rolls_back
    restart_controller("FAKE_PROVIDER_STATUS" => "503")

    result = @manager.apply(@candidate)

    assert_equal "rolled_back", result["state"], result.inspect
    assert_equal "provider_refresh_failed", result["code"]
  end

  def test_provider_refresh_accepts_success_status_other_than_204
    restart_controller("FAKE_PROVIDER_STATUSES" => "200")

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
  end

  def test_provider_refresh_retries_a_transient_503
    restart_controller("FAKE_PROVIDER_STATUSES" => "503,204")

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
  end

  def test_controller_timeout_rolls_back
    # Health fails during apply, recovers for the rollback check.
    restart_controller("FAKE_HEALTH_OK_FIRST" => "1", "FAKE_HEALTH_FAIL_AFTER" => "1", "FAKE_HEALTH_FAIL_COUNT" => "2")

    result = @manager.apply(@candidate)

    assert_equal "rolled_back", result["state"], result.inspect
    assert_equal "controller_unhealthy", result["code"]
  end

  def test_status_is_persisted
    @manager.apply(@candidate)

    assert_equal "success", @manager.status["state"], @manager.status.inspect
  end


  def test_lock_failure_does_not_delete_lock_or_overwrite_status
    lock_path = File.join(@tmpdir, "apply.lock")
    holder = build_manager
    assert holder.acquire_lock
    File.write(File.join(@tmpdir, "apply-status.json"), JSON.generate({"state" => "applying", "token" => holder.lock_token}))

    result = @manager.apply(@candidate)

    assert_equal "apply_locked", result["code"]
    assert_equal "applying", JSON.parse(File.read(File.join(@tmpdir, "apply-status.json")))["state"],
                 "non-holder must not overwrite status"
    # The holder still owns the lock after the failed attempt.
    assert_equal "apply_locked", build_manager.apply(@candidate)["code"]
    holder.release_lock
    assert_equal "success", @manager.apply(@candidate)["state"]
  ensure
    holder.release_lock if defined?(holder) && holder
  end


  def test_lock_is_released_when_holder_process_dies
    lock_path = File.join(@tmpdir, "apply.lock")
    ready = File.join(@tmpdir, "lock-ready")
    pid = Process.fork do
      manager = build_manager
      manager.acquire_lock
      File.write(ready, "locked")
      sleep 30
      exit!(0)
    end
    wait_for_file(ready)
    assert_equal "apply_locked", @manager.apply(@candidate)["code"]

    Process.kill("KILL", pid)
    Process.wait(pid)

    result = @manager.apply(@candidate)
    assert_equal "success", result["state"], result.inspect
  end


  def test_live_lock_holder_is_never_taken_over_by_age
    holder = build_manager
    assert holder.acquire_lock
    # Simulate a very old lock: flock has no age takeover, so a second
    # apply must still be refused however long the holder runs.
    result = @manager.apply(@candidate)
    assert_equal "apply_locked", result["code"]
  ensure
    holder.release_lock if defined?(holder) && holder
  end

  def test_legacy_lock_directory_from_dead_process_is_migrated
    lock_path = File.join(@tmpdir, "apply.lock")
    Dir.mkdir(lock_path)
    dead_pid = Process.spawn("true")
    Process.wait(dead_pid)
    File.write(
      File.join(lock_path, "owner.json"),
      JSON.generate({"pid" => dead_pid, "token" => "dead", "started_at" => Time.now.to_i - 10_000})
    )

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
  end

  def test_pre_write_failure_does_not_restart_or_touch_files
    before = [read_rules, read_filters]
    builder = Object.new
    def builder.build(*_args, **_kwargs)
      raise OpenclashRulesStudio::CandidateBuilder::InvalidCandidate, "bad candidate"
    end
    manager = build_manager(candidate_builder: builder)

    result = manager.apply(@candidate)

    assert_equal "failed", result["state"]
    assert_equal before, [read_rules, read_filters]
    assert_equal 0, restart_count, "pre-write failure must not restart OpenClash"
  end

  def test_rollback_reports_failed_when_controller_stays_unhealthy
    before = [read_rules, read_filters]
    restart_controller("FAKE_HEALTH_OK_FIRST" => "1", "FAKE_HEALTH_STATUS" => "503")

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    assert_equal before, [read_rules, read_filters]
  end


  def test_interrupted_apply_journal_is_recovered_before_next_apply
    backup = write_journal_fixture(mixed: true)

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert File.directory?(backup)
  end

  # An external edit that is not a valid rules pair is preserved
  # verbatim, never reloaded, and the journal is retained: only a
  # fully validating external pair earns journal_conflict + clear
  # (see test_journal_conflict_clears_journal_so_next_apply_can_proceed
  # and test_journal_external_valid_mixed_pair_clears_after_validation).
  def test_journal_recovery_preserves_external_edits
    write_journal_fixture(mixed: false)
    File.write(@rules_path, "external edit after crash\n")
    external = read_rules

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"]
    assert_equal "journal_external_invalid", result["code"], result.inspect
    assert_equal external, read_rules, "external edit must not be overwritten by journal recovery"
    assert File.exist?(File.join(@tmpdir, "apply-journal.json")),
           "journal retained until the external pair validates or is fixed manually"
    assert_equal 0, restart_count, "invalid external pair must not be reloaded"
  end

  def test_journal_with_backup_outside_backup_dir_is_not_trusted
    backup = File.join(@tmpdir, "elsewhere", "rules-studio-fake")
    FileUtils.mkdir_p(backup)
    FileUtils.cp(@rules_path, File.join(backup, "openclash_custom_rules.list"))
    FileUtils.cp(@filters_path, File.join(backup, "openclash_custom_fake_filter.list"))
    File.write(
      File.join(@tmpdir, "apply-journal.json"),
      JSON.generate({
        "backup_path" => backup,
        "before_rules_sha256" => Digest::SHA256.file(@rules_path).hexdigest,
        "before_filters_sha256" => Digest::SHA256.file(@filters_path).hexdigest,
        "candidate_rules_sha256" => Digest::SHA256.hexdigest("x"),
        "candidate_filters_sha256" => Digest::SHA256.hexdigest("y")
      })
    )
    before = [read_rules, read_filters]

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    refute_equal before, [read_rules, read_filters]
  end

  def test_status_watchdog_fails_dead_apply_and_recovers_journal
    write_journal_fixture(mixed: true)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => "dead-token"})
    )

    status = @manager.status

    assert_equal "failed", status["state"]
    assert_equal "apply_interrupted", status["code"]
    assert_equal File.binread(File.join(FIXTURES, "custom_rules.list")), read_rules,
                 "watchdog recovery restores the interrupted pair"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
  end

  def test_record_failure_does_not_overwrite_running_apply_status
    holder = build_manager
    assert holder.acquire_lock
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => holder.lock_token})
    )

    @manager.record_failure("stale_draft", "source files changed")

    assert_equal "applying", JSON.parse(File.read(File.join(@tmpdir, "apply-status.json")))["state"]
  ensure
    holder.release_lock if defined?(holder) && holder
  end

  def test_core_test_timeout_fails_instead_of_hanging
    manager = build_manager(
      core_test_command: [RbConfig.ruby, "-e", "sleep 10"],
      command_timeout: 0.2
    )
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    result = manager.apply(@candidate)

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 5
    assert_equal "core_validation_failed", result["code"]
  end

  def test_record_failure_persists_reason_for_apply_status
    @manager.record_failure("stale_draft", "source files changed")

    status = @manager.status
    assert_equal "failed", status["state"]
    assert_equal "stale_draft", status["code"]
  end

  def test_configured_but_unreachable_controller_warns_on_success
    manager = build_manager(controller_url: "http://127.0.0.1:1")

    result = manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_includes result["warning"].to_s, "unreachable"
    assert_includes manager.status["warning"].to_s, "unreachable"
  end

  def test_unconfigured_controller_skips_checks_without_warning
    manager = build_manager(controller_url: nil)

    result = manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_nil result["warning"]
    assert_nil manager.status["warning"]
  end

  def test_probe_retries_transient_controller_failure
    restart_controller("FAKE_HEALTH_FAIL_FIRST" => "2")
    @candidate["required_groups"] = ["NoSuchGroup"]

    result = @manager.apply(@candidate)

    # Probe succeeded on retry, so group verification ran and failed;
    # a single-probe implementation would skip it and report success.
    assert_equal "rolled_back", result["state"], result.inspect
    assert_equal "missing_policy_group", result["code"]
  end

  def test_failed_precheck_applies_do_not_wipe_backup_history
    backup_dir = File.join(@tmpdir, "backups")
    10.times do |index|
      dir = File.join(backup_dir, format("rules-studio-20260101T0000%02d-%04x", index, index))
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "openclash_custom_rules.list"), "old\n")
      File.write(File.join(dir, "openclash_custom_fake_filter.list"), "old\n")
    end
    builder = Object.new
    candidate_path = File.join(@tmpdir, "candidate.yaml")
    builder.define_singleton_method(:build) do |*_args, **_kwargs|
      File.write(candidate_path, "rules: []\n")
      candidate_path
    end
    manager = build_manager(candidate_builder: builder, core_test_command: ["/bin/false"])

    3.times do
      result = manager.apply(@candidate)
      assert_equal "failed", result["state"], result.inspect
      assert_equal "core_validation_failed", result["code"]
    end

    remaining = Dir.children(backup_dir).select { |name| name.start_with?("rules-studio-") }
    assert_equal 10, remaining.length,
                 "failed prechecks must neither prune history nor pile up new backups"
  end

  def test_state_dir_and_status_file_permissions_are_tightened
    File.chmod(0755, @tmpdir)
    status_path = File.join(@tmpdir, "apply-status.json")
    File.write(status_path, JSON.generate({"state" => "idle"}))
    File.chmod(0644, status_path)

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_equal 0700, File.stat(@tmpdir).mode & 0777
    assert_equal 0600, File.stat(status_path).mode & 0777
  end

  # L1: after an NTP rollback the new backup has the oldest name stamp
  # and mtime; prune must never delete it or write_journal dies ENOENT.
  def test_prune_never_deletes_current_backup_when_clock_rolled_back
    backup_dir = File.join(@tmpdir, "backups")
    future = Time.now + 86_400 * 365
    12.times do |index|
      dir = File.join(backup_dir, format("rules-studio-20990101T0000%02d-%04x", index, index))
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "openclash_custom_rules.list"), "old\n")
      File.write(File.join(dir, "openclash_custom_fake_filter.list"), "old\n")
      File.utime(future, future, dir)
    end

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert File.directory?(result["backup_path"]), "current backup must survive prune"
    assert File.file?(File.join(result["backup_path"], "metadata.json"))
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    remaining = Dir.children(backup_dir).select { |name| name.start_with?("rules-studio-") }
    assert_equal 10, remaining.length
    assert_includes remaining, File.basename(result["backup_path"])
  end

  # L2(a): a prepare failure recorded while a journal is pending must
  # recover the mixed pair instead of terminalising the status and
  # orphaning the journal.
  def test_record_failure_recovers_journal_instead_of_orphaning_mixed_files
    write_journal_fixture(mixed: true)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => "dead-token"})
    )
    before = File.binread(File.join(FIXTURES, "custom_rules.list"))

    status = @manager.record_failure("stale_draft", "source files changed after preview")

    assert_equal before, read_rules, "mixed pair restored before recording the failure"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_equal "failed", status["state"]
    assert_equal "stale_draft", status["code"]

    result = @manager.apply(@candidate)
    assert_equal "success", result["state"], result.inspect
  end

  # L2(a) legacy orphan: terminal status + journal must still trigger
  # watchdog recovery on status poll.
  def test_status_watchdog_recovers_journal_after_terminal_failure_status
    write_journal_fixture(mixed: true)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "failed", "code" => "stale_draft", "message" => "stale"})
    )

    status = @manager.status

    assert_equal File.binread(File.join(FIXTURES, "custom_rules.list")), read_rules
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_equal "failed", status["state"]
    assert_equal "stale_draft", status["code"]
  end

  # L2(b)+B1: backup missing while files are mixed: explicit error,
  # journal retained, mixed files not silently accepted, and the
  # status is terminal failed+journal_pending so the UI unlocks and
  # shows the manual-recovery instruction instead of polling forever.
  def test_missing_journal_backup_fails_explicitly_and_retains_journal
    backup = write_journal_fixture(mixed: true)
    FileUtils.remove_entry(backup)
    mixed = [read_rules, read_filters]

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"]
    assert_equal "journal_backup_unavailable", result["code"], result.inspect
    assert File.exist?(File.join(@tmpdir, "apply-journal.json")), "journal must be retained"
    assert_equal mixed, [read_rules, read_filters], "mixed files must not be silently accepted"

    status = @manager.status
    assert_equal "failed", status["state"],
                 "unresolved journal must publish a terminal status"
    assert_equal true, status["journal_pending"]
    assert_equal "journal_backup_unavailable", status["code"]
    assert_includes status["message"], "apply-journal.json"
    assert File.exist?(File.join(@tmpdir, "apply-journal.json"))

    retry_result = @manager.apply(@candidate)
    assert_equal "journal_backup_unavailable", retry_result["code"],
                 "retry fails explicitly instead of proceeding over the mixed pair"
  end

  def test_record_failure_with_missing_backup_keeps_journal_and_terminal_status
    backup = write_journal_fixture(mixed: true)
    FileUtils.remove_entry(backup)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => "dead-token"})
    )
    mixed = [read_rules, read_filters]

    status = @manager.record_failure("stale_draft", "source files changed after preview")

    assert_equal "failed", status["state"]
    assert_equal true, status["journal_pending"]
    assert_equal "journal_backup_unavailable", status["code"]
    assert_includes status["message"], "apply-journal.json"
    assert File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_equal mixed, [read_rules, read_filters]
  end

  # journal_conflict semantics: external edits are preserved, the apply
  # fails explicitly once, and the journal is cleared so the next apply
  # proceeds from the external state instead of conflicting forever.
  def test_journal_conflict_clears_journal_so_next_apply_can_proceed
    write_journal_fixture(mixed: false)
    File.open(@rules_path, "a") { |file| file.write("# external edit after crash\n") }
    external = read_rules

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"]
    assert_equal "journal_conflict", result["code"], result.inspect
    assert_equal external, read_rules
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))

    editor = OpenclashRulesStudio::FileEditor.new(@rules_path, @filters_path)
    snapshot = editor.load
    candidate = editor.render(snapshot.to_draft)
    candidate["base_digest"] = snapshot.digest
    candidate["required_groups"] = ["DIRECT", "REJECT"]
    candidate["changed_providers"] = []

    retry_result = @manager.apply(candidate)
    assert_equal "success", retry_result["state"], retry_result.inspect
  end

  # B1/B3 watchdog: success + leftover journal whose recovery
  # actually restores the before pair publishes rolled_back (the
  # success no longer describes the live config), token preserved.
  def test_status_watchdog_recovers_journal_next_to_success_status
    write_journal_fixture(mixed: true)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "success", "token" => "owner-token",
                     "backup_path" => "/backups/rules-studio-x"})
    )

    status = @manager.status

    assert_equal "rolled_back", status["state"]
    assert_equal "apply_interrupted", status["code"]
    assert_equal "owner-token", status["token"]
    assert_equal File.binread(File.join(FIXTURES, "custom_rules.list")), read_rules
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_operator restart_count, :>=, 1, "recovery must reload before clearing the journal"
  end

  # B3: mixed-pair recovery whose reload fails retains the journal and
  # publishes terminal failed+journal_pending.
  def test_journal_recovery_reload_failure_retains_journal
    write_journal_fixture(mixed: true)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => "dead-token"})
    )
    manager = build_manager(reload_command: ["/bin/false"])

    status = manager.status

    assert_equal "failed", status["state"]
    assert_equal true, status["journal_pending"]
    assert_equal "journal_recovery_failed", status["code"]
    assert_equal "dead-token", status["token"], "watchdog must not swap in its own token"
    assert File.exist?(File.join(@tmpdir, "apply-journal.json"))
  end

  # B3: live pair already equals the before pair, but the controller
  # is unhealthy: journal must not be cleared without reload+health.
  def test_journal_before_pair_recovery_requires_healthy_controller
    write_journal_fixture(mixed: false)
    restart_controller("FAKE_HEALTH_STATUS" => "503")
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => "dead-token"})
    )

    status = @manager.status

    assert_equal "failed", status["state"]
    assert_equal true, status["journal_pending"]
    assert File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_operator restart_count, :>=, 1
  end

  # B2: a tokenless or foreign-token record_failure must not overwrite
  # a completed apply's success status.
  def test_record_failure_does_not_overwrite_completed_success
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "success", "token" => "winner-token"})
    )

    @manager.record_failure("stale_draft", "source files changed")
    status = JSON.parse(File.read(File.join(@tmpdir, "apply-status.json")))
    assert_equal "success", status["state"]
    assert_equal "winner-token", status["token"]

    @manager.record_failure("apply_failed", "boom", token: "loser-token")
    status = JSON.parse(File.read(File.join(@tmpdir, "apply-status.json")))
    assert_equal "success", status["state"]
    assert_equal "winner-token", status["token"]
  end

  # Round 5 (non-blocking): record_failure early returns (tokenless
  # against a completed success, foreign token) must still recover a
  # pending journal instead of orphaning the mixed pair behind the
  # terminal status they refuse to overwrite.
  def test_record_failure_early_return_recovers_pending_journal
    write_journal_fixture(mixed: true)
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "success", "token" => "winner-token"})
    )
    before = File.binread(File.join(FIXTURES, "custom_rules.list"))

    status = @manager.record_failure("stale_draft", "source files changed")

    assert_equal before, read_rules, "mixed pair restored on early return"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_equal "rolled_back", status["state"],
                 "recovery rolled back, so the standing success must not be re-published"
    assert_equal "winner-token", status["token"]

    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "success", "token" => "winner-token"})
    )
    write_journal_fixture(mixed: true)
    status = @manager.record_failure("apply_failed", "boom", token: "loser-token")
    assert_equal before, read_rules, "mixed pair restored on foreign-token return"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_equal "rolled_back", status["state"]
    assert_equal "winner-token", status["token"]
  end

  # B4: legacy lock dir whose pid is alive but reused by an unrelated
  # process, with extra files inside: migrate (rename aside) and apply.
  def test_legacy_lock_dir_with_reused_pid_and_extra_files_is_migrated
    lock_path = File.join(@tmpdir, "apply.lock")
    Dir.mkdir(lock_path)
    File.write(
      File.join(lock_path, "owner.json"),
      JSON.generate({"pid" => Process.pid, "token" => "reused",
                     "started_at" => Time.now.to_i})
    )
    File.write(File.join(lock_path, "stray-file"), "leftover")

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert File.file?(lock_path), "flock file replaces the legacy directory"
  end

  # B4: legacy lock dir owned by a live Rules Studio core process is
  # still respected as contention.
  def test_legacy_lock_dir_with_live_core_owner_is_respected
    lock_path = File.join(@tmpdir, "apply.lock")
    Dir.mkdir(lock_path)
    pid = Process.spawn(RbConfig.ruby, "-e", "sleep 30", "core.rb")
    begin
      File.write(
        File.join(lock_path, "owner.json"),
        JSON.generate({"pid" => pid, "token" => "live",
                       "started_at" => Time.now.to_i})
      )

      result = @manager.apply(@candidate)

      assert_equal "apply_locked", result["code"]
      assert File.directory?(lock_path), "live legacy lock must not be migrated away"
    ensure
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
  end

  # B1 (round 5): B checks the legacy directory, A finishes migrating
  # and flocks the new lock file, then B's rename moves A's file aside.
  # B must restore it (not delete it) and report contention, leaving
  # exactly one holder: A.
  def test_legacy_migration_rename_of_new_lock_file_restores_and_contends
    lock_path = File.join(@tmpdir, "apply.lock")
    Dir.mkdir(lock_path)
    holder_file = nil
    contender = build_manager
    contender.define_singleton_method(:legacy_lock_dir_live?) do
      # Simulate A completing migration between B's directory check
      # and B's rename.
      FileUtils.remove_entry(lock_path)
      holder_file = File.open(lock_path, File::RDWR | File::CREAT, 0600)
      holder_file.flock(File::LOCK_EX | File::LOCK_NB)
      false
    end

    assert_equal false, contender.acquire_lock
    assert File.file?(lock_path), "holder lock file must be restored, not deleted"
    assert_equal holder_file.stat.ino, File.stat(lock_path).ino,
                 "restored path must be the holder's inode"
    assert_equal false, build_manager.acquire_lock,
                 "holder flock must still exclude other acquirers"
    assert_empty Dir.glob("#{lock_path}.legacy-*"), "no aside leftovers"
  ensure
    holder_file.close if defined?(holder_file) && holder_file && !holder_file.closed?
  end

  # B1 (round 5): rename ENOENT (another process migrated first) is
  # contention/retry, never lock_migration_failed.
  def test_legacy_migration_rename_enoent_retries_acquire
    lock_path = File.join(@tmpdir, "apply.lock")
    Dir.mkdir(lock_path)
    manager = build_manager
    manager.define_singleton_method(:legacy_lock_dir_live?) do
      FileUtils.remove_entry(lock_path)
      false
    end

    assert_equal true, manager.acquire_lock
    assert File.file?(lock_path)
  ensure
    manager.release_lock if defined?(manager) && manager
  end

  # B1 (round 5): concurrent migrators of a stale legacy directory:
  # exactly one process ends up holding the lock.
  def test_concurrent_legacy_migration_has_exactly_one_lock_holder
    lock_path = File.join(@tmpdir, "apply.lock")
    Dir.mkdir(lock_path)
    dead_pid = Process.spawn("true")
    Process.wait(dead_pid)
    File.write(
      File.join(lock_path, "owner.json"),
      JSON.generate({"pid" => dead_pid, "token" => "dead",
                     "started_at" => Time.now.to_i - 10_000})
    )
    result_dir = File.join(@tmpdir, "acquire-results")
    FileUtils.mkdir_p(result_dir)
    pids = 4.times.map do |index|
      Process.fork do
        manager = build_manager
        acquired = begin
          manager.acquire_lock
        rescue StandardError => error
          "error:#{error.class.name}"
        end
        File.write(File.join(result_dir, index.to_s), acquired.to_s)
        sleep(0.5) if acquired == true
        exit!(0)
      end
    end
    pids.each { |pid| Process.wait(pid) }

    results = Dir.children(result_dir).map { |name| File.read(File.join(result_dir, name)) }
    assert_equal 1, results.count("true"), "exactly one holder: #{results.inspect}"
    assert_equal 3, results.count("false"), "losers see contention: #{results.inspect}"
  end

  # B4: lock acquisition filesystem errors are explicit, not contention.
  def test_lock_acquisition_error_is_not_reported_as_contention
    blocker = File.join(@tmpdir, "blocker")
    File.write(blocker, "not a directory")
    manager = build_manager(lock_path: File.join(blocker, "apply.lock"))

    result = manager.apply(@candidate)

    assert_equal "failed", result["state"]
    assert_equal "lock_unavailable", result["code"]
  end


  # B4: an external edit during the core-test window must be
  # preserved, not overwritten by the candidate. The live digest
  # is re-verified immediately before writing.
  def test_external_edit_during_core_test_is_preserved
    builder = Object.new
    candidate_path = File.join(@tmpdir, "candidate.yaml")
    builder.define_singleton_method(:build) do |*_args, **_kwargs|
      File.write(candidate_path, "rules: []\n")
      candidate_path
    end
    rules_path = @rules_path
    manager = build_manager(
      candidate_builder: builder,
      core_test_command: lambda do |_path|
        File.open(rules_path, "a") { |file| file.write("# external edit\n") }
        ["/bin/true"]
      end
    )

    result = manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    assert_equal "stale_draft", result["code"]
    assert_includes read_rules, "# external edit",
                    "external edit during core test must not be overwritten"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_equal 0, restart_count
    backups = Dir.glob(File.join(@tmpdir, "backups", "rules-studio-*"))
    assert_empty backups, "aborted apply must not retain its backup"
  end

  # B4: the backup is written from the snapshot text, never by
  # re-copying live files an external edit may have touched
  # between snapshot and backup.
  def test_backup_writes_snapshot_text_not_live_recopy
    snapshot_rules = read_rules
    snapshot_filters = read_filters
    File.write(@rules_path, "external rules\n")
    File.write(@filters_path, "external filters\n")

    backup = @manager.send(
      :create_backup, @snapshot.digest, @candidate,
      snapshot_rules, snapshot_filters
    )

    assert_equal snapshot_rules,
                 File.binread(File.join(backup, "openclash_custom_rules.list"))
    assert_equal snapshot_filters,
                 File.binread(File.join(backup, "openclash_custom_fake_filter.list"))
  end

  # B5: backup prune must never follow a rules-studio-* symlink
  # and delete the target directory's contents.
  def test_prune_never_follows_backup_symlink
    backup_dir = File.join(@tmpdir, "backups")
    FileUtils.mkdir_p(backup_dir)
    outside = File.join(@tmpdir, "outside")
    FileUtils.mkdir_p(outside)
    File.write(File.join(outside, "sentinel"), "keep me\n")
    link = File.join(backup_dir, "rules-studio-20200101T000000-0000")
    File.symlink(outside, link)
    11.times do |index|
      dir = File.join(backup_dir, format("rules-studio-20260101T0000%02d-%04x", index, index))
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "openclash_custom_rules.list"), "old\n")
      File.write(File.join(dir, "openclash_custom_fake_filter.list"), "old\n")
    end

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_equal "keep me\n", File.read(File.join(outside, "sentinel")),
                 "prune must not delete through a backup symlink"
    assert File.symlink?(link), "the symlink itself is left alone"
    real = Dir.children(backup_dir)
              .reject { |name| File.symlink?(File.join(backup_dir, name)) }
    assert_equal 10, real.length
  end

  # B5: a symlink child inside a pruned backup is unlinked itself;
  # its target survives.
  def test_prune_backup_with_symlink_child_keeps_target
    backup_dir = File.join(@tmpdir, "backups")
    outside_file = File.join(@tmpdir, "sentinel-file")
    File.write(outside_file, "keep me\n")
    11.times do |index|
      dir = File.join(backup_dir, format("rules-studio-20260101T0000%02d-%04x", index, index))
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "openclash_custom_rules.list"), "old\n")
      File.write(File.join(dir, "openclash_custom_fake_filter.list"), "old\n")
      File.symlink(outside_file, File.join(dir, "planted-link")) if index.zero?
    end

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_equal "keep me\n", File.read(outside_file)
    refute File.exist?(File.join(backup_dir, "rules-studio-20260101T000000-0000")),
           "oldest backup pruned"
  end

  # Major: a save that completes after prepare (racing the preview
  # revision check) must abort the apply before writing, not be
  # bypassed. Simulated by saving a new draft revision during the
  # core-test window, directly through the store.
  def test_draft_save_during_apply_aborts_before_write
    store = OpenclashRulesStudio::DraftStore.new(File.join(@tmpdir, "state"))
    saved = store.save(
      {"rules" => [], "providers" => [], "fake_ip_filters" => []},
      @snapshot.digest
    )
    @candidate["draft_revision"] = saved["revision"]
    before = [read_rules, read_filters]
    builder = Object.new
    candidate_path = File.join(@tmpdir, "candidate.yaml")
    builder.define_singleton_method(:build) do |*_args, **_kwargs|
      File.write(candidate_path, "rules: []\n")
      candidate_path
    end
    manager = build_manager(
      candidate_builder: builder,
      draft_store: store,
      core_test_command: lambda do |_path|
        store.save(
          {"rules" => [], "providers" => [], "fake_ip_filters" => []},
          @snapshot.digest, saved["revision"]
        )
        ["/bin/true"]
      end
    )

    result = manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    assert_equal "preview_stale", result["code"]
    assert_equal before, [read_rules, read_filters],
                 "candidate from the old preview must not be written"
    refute_nil store.read, "the newer draft is kept"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
  end

  # Major: discard racing prepare likewise aborts the apply.
  def test_draft_discard_during_apply_aborts_before_write
    store = OpenclashRulesStudio::DraftStore.new(File.join(@tmpdir, "state"))
    saved = store.save(
      {"rules" => [], "providers" => [], "fake_ip_filters" => []},
      @snapshot.digest
    )
    @candidate["draft_revision"] = saved["revision"]
    before = [read_rules, read_filters]
    builder = Object.new
    candidate_path = File.join(@tmpdir, "candidate.yaml")
    builder.define_singleton_method(:build) do |*_args, **_kwargs|
      File.write(candidate_path, "rules: []\n")
      candidate_path
    end
    manager = build_manager(
      candidate_builder: builder,
      draft_store: store,
      core_test_command: lambda do |_path|
        store.discard(saved["revision"])
        ["/bin/true"]
      end
    )

    result = manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    assert_equal "preview_stale", result["code"]
    assert_equal before, [read_rules, read_filters]
  end

  # Major: committed, then draft discard fails -- success +
  # warning, never a failed apply for a live configuration.
  def test_committed_apply_discard_failure_is_success_with_warning
    failing_store = Object.new
    def failing_store.discard(*_args)
      raise "disk full"
    end
    manager = build_manager(draft_store: failing_store)

    result = manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_includes result["warning"].to_s, "discarded"
    assert_equal "success", manager.status["state"]
    assert_includes manager.status["warning"].to_s, "discarded"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
  end

  # Major: committed, then the success status publish fails --
  # still success + warning in the result.
  def test_committed_apply_status_failure_is_success_with_warning
    manager = build_manager
    original = manager.method(:update_status)
    manager.define_singleton_method(:update_status) do |state, extra = {}|
      raise "status unwritable" if state == "success"

      original.call(state, extra)
    end

    result = manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    assert_includes result["warning"].to_s, "status"
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
  end

  # Major: journal recovery lockout -- live pair already equals
  # the before pair but the controller is unreachable: the journal
  # clears instead of blocking save/apply forever.
  def test_journal_before_pair_clears_when_controller_unreachable
    write_journal_fixture(mixed: false)
    manager = build_manager(controller_url: "http://127.0.0.1:1")

    result = manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
  end

  # Major: an external-edit mixed pair must fully validate before
  # reload/journal-clear. An invalid external pair retains the
  # journal and is never reloaded into the running core.
  def test_journal_external_invalid_pair_retains_journal_without_reload
    write_journal_fixture(mixed: true)
    File.write(@filters_path, "bad filter with spaces\n")
    external = [read_rules, read_filters]

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    assert_equal "journal_external_invalid", result["code"]
    assert File.exist?(File.join(@tmpdir, "apply-journal.json")),
           "journal retained for an invalid external pair"
    assert_equal external, [read_rules, read_filters]
    assert_equal 0, restart_count, "invalid external pair must not be reloaded"
  end

  # Major: a valid external-edit mixed pair (candidate rules +
  # external filters) validates, reloads, clears the journal and
  # fails explicitly once, preserving both files.
  def test_journal_external_valid_mixed_pair_clears_after_validation
    write_journal_fixture(mixed: true)
    File.open(@filters_path, "a") { |file| file.write("external.example.com\n") }
    external = [read_rules, read_filters]

    result = @manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    assert_equal "journal_conflict", result["code"]
    assert_equal external, [read_rules, read_filters]
    refute File.exist?(File.join(@tmpdir, "apply-journal.json"))
    assert_operator restart_count, :>=, 1
  end

  # Major: rollback verifies the backup hash before overwriting.
  # A backup tampered during the apply must not replace the live
  # candidate; the journal is retained for manual recovery.
  def test_rollback_refuses_tampered_backup
    backup_dir = File.join(@tmpdir, "backups")
    manager = build_manager(
      core_test_command: lambda do |_path|
        Dir.glob(File.join(backup_dir, "rules-studio-*")).each do |dir|
          File.write(File.join(dir, "openclash_custom_rules.list"), "tampered\n")
        end
        ["/bin/false"]
      end
    )

    result = manager.apply(@candidate)

    assert_equal "failed", result["state"], result.inspect
    # read_rules is binread (ASCII-8BIT); compare bytes so the
    # candidate's UTF-8 tag does not fail an identical pair.
    assert_equal @candidate["rules_text"].b, read_rules,
                 "tampered backup must not overwrite the live pair"
    assert File.exist?(File.join(@tmpdir, "apply-journal.json")),
           "journal retained when rollback cannot verify the backup"
  end

  # Major: backup retention also runs after rollback, so a run of
  # post-write failures cannot pile up backups forever.
  def test_prune_runs_after_rollback
    backup_dir = File.join(@tmpdir, "backups")
    12.times do |index|
      dir = File.join(backup_dir, format("rules-studio-20260101T0000%02d-%04x", index, index))
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "openclash_custom_rules.list"), "old\n")
      File.write(File.join(dir, "openclash_custom_fake_filter.list"), "old\n")
    end
    ENV["CORE_EXIT"] = "1"

    result = @manager.apply(@candidate)

    assert_equal "rolled_back", result["state"], result.inspect
    remaining = Dir.children(backup_dir).select { |name| name.start_with?("rules-studio-") }
    assert_equal 10, remaining.length
    assert_includes remaining, File.basename(result["backup_path"])
  end

  # Major: non-Hash JSON status file self-heals (quarantine +
  # idle) instead of TypeError/invalid_status lockout.
  def test_non_hash_status_file_is_quarantined
    status_path = File.join(@tmpdir, "apply-status.json")
    File.write(status_path, "[]")

    status = @manager.status

    assert_equal "idle", status["state"], status.inspect
    refute File.exist?(status_path)
    assert_equal 1, Dir.glob("#{status_path}.corrupt-*").length
  end

  # Major: non-Hash JSON journal self-heals after validating the
  # live pair: quarantined, recovery proceeds, no lockout.
  def test_non_hash_journal_is_quarantined_after_validation
    journal_path = File.join(@tmpdir, "apply-journal.json")
    File.write(journal_path, "[]")
    File.write(
      File.join(@tmpdir, "apply-status.json"),
      JSON.generate({"state" => "applying", "token" => "dead-token"})
    )

    status = @manager.status

    assert_equal "failed", status["state"], status.inspect
    assert_equal "apply_interrupted", status["code"]
    refute File.exist?(journal_path)
    assert_equal 1, Dir.glob("#{journal_path}.corrupt-*").length
    assert_operator restart_count, :>=, 1
  end

  # Major: orphaned secret temp files (request/candidate/atomic)
  # older than the threshold are swept under the apply lock;
  # fresh files and symlinks are left alone.
  def test_orphan_secret_temps_are_swept
    old = Time.now - 7200
    candidates = File.join(@tmpdir, "candidates")
    FileUtils.mkdir_p(candidates)
    orphans = [
      File.join(@tmpdir, "request-deadbeef.json"),
      File.join(@tmpdir, "draft.json.tmp.123.abcdef"),
      File.join(@tmpdir, "apply-status.json.tmp.abcdef"),
      File.join(candidates, "candidate-123-abcdef.yaml"),
      "#{@rules_path}.tmp.123.abcdef"
    ]
    orphans.each do |path|
      File.write(path, "secret\n")
      File.utime(old, old, path)
    end
    fresh = File.join(@tmpdir, "request-fresh.json")
    File.write(fresh, "secret\n")
    sentinel = File.join(@tmpdir, "sentinel")
    File.write(sentinel, "keep\n")
    link = File.join(@tmpdir, "request-link.json")
    File.symlink(sentinel, link)
    File.utime(old, old, sentinel)

    result = @manager.apply(@candidate)

    assert_equal "success", result["state"], result.inspect
    orphans.each { |path| refute File.exist?(path), "orphan swept: #{path}" }
    assert File.exist?(fresh), "fresh request file is not swept"
    assert File.symlink?(link), "symlink temp is not swept"
    assert_equal "keep\n", File.read(sentinel)
  end

  # Major: save/discard share the apply lock -- while an apply
  # holds it, with_draft_edit_lock refuses; with a journal
  # pending it refuses too, without running the block.
  def test_draft_edit_lock_refuses_during_apply_and_journal
    holder = build_manager
    assert holder.acquire_lock
    begin
      error = assert_raises(OpenclashRulesStudio::Conflict) do
        @manager.with_draft_edit_lock { flunk "block must not run" }
      end
      assert_equal "apply_in_progress", error.code
    ensure
      holder.release_lock
    end

    write_journal_fixture(mixed: true)
    error = assert_raises(OpenclashRulesStudio::Conflict) do
      @manager.with_draft_edit_lock { flunk "block must not run" }
    end
    assert_equal "journal_pending", error.code
  end

  private


  # Builds a backup under backup_dir plus a journal pointing at it, then
  # leaves the live pair either mixed (rules=candidate, filters=before,
  # the interruption signature) or untouched.
  def write_journal_fixture(mixed:)
    backup_dir = File.join(@tmpdir, "backups")
    backup = File.join(backup_dir, "rules-studio-interrupted")
    FileUtils.mkdir_p(backup)
    FileUtils.cp(@rules_path, File.join(backup, "openclash_custom_rules.list"))
    FileUtils.cp(@filters_path, File.join(backup, "openclash_custom_fake_filter.list"))
    File.write(
      File.join(@tmpdir, "apply-journal.json"),
      JSON.generate({
        "backup_path" => backup,
        "before_rules_sha256" => Digest::SHA256.file(@rules_path).hexdigest,
        "before_filters_sha256" => Digest::SHA256.file(@filters_path).hexdigest,
        "candidate_rules_sha256" => Digest::SHA256.hexdigest(@candidate["rules_text"]),
        "candidate_filters_sha256" => Digest::SHA256.hexdigest(@candidate["filters_text"])
      })
    )
    File.write(@rules_path, @candidate["rules_text"]) if mixed
    backup
  end

  def build_manager(overrides = {})
    OpenclashRulesStudio::ApplyManager.new(**{

      rules_path: @rules_path,
      filters_path: @filters_path,
      backup_dir: File.join(@tmpdir, "backups"),
      status_path: File.join(@tmpdir, "apply-status.json"),
      lock_path: File.join(@tmpdir, "apply.lock"),
      draft_store: @draft_store,
      core_test_command: [File.join(FIXTURES, "fake-openclash"), "core-test"],
      core_test_env: {"SAFE_PATHS" => "/usr/share/openclash/ui:/etc/ssl"},
      reload_command: [File.join(FIXTURES, "fake-openclash"), "restart"],
      controller_url: "http://127.0.0.1:#{controller_port}",
      controller_token: "test-token",
      health_attempts: 2,
      sleeper: ->(_seconds) {}
    }.merge(overrides))
  end

  def start_controller(extra_env = {})
    env = {
      "FAKE_OPENCLASH_STATE" => @fake_state,
      "FAKE_CONTROLLER_READY" => @ready_path,
      "FAKE_GROUPS" => JSON.generate(["DIRECT", "REJECT", "Proxy"])
    }.merge(extra_env)
    FileUtils.rm_f(@ready_path)
    @controller_pid = Process.spawn(
      env,
      File.join(FIXTURES, "fake-controller-server"),
      out: File::NULL,
      err: File::NULL
    )
    wait_for_file(@ready_path)
    @controller_port = JSON.parse(File.read(@ready_path))["port"]
  end

  def restart_controller(extra_env = {})
    stop_controller
    start_controller(extra_env)
    @manager = build_manager
  end

  def stop_controller
    return unless @controller_pid
    Process.kill("TERM", @controller_pid)
    Process.wait(@controller_pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  ensure
    @controller_pid = nil
  end

  def controller_port
    @controller_port
  end

  def restart_count
    path = File.join(@fake_state, "restart-count")
    File.exist?(path) ? File.read(path).to_i : 0
  end

  def read_rules
    File.binread(@rules_path)
  end

  def read_filters
    File.binread(@filters_path)
  end
end
