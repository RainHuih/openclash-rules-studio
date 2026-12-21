require_relative "runtime"
require_relative "file_editor"
require_relative "draft_store"
require_relative "redactor"
require_relative "validator"

module OpenclashRulesStudio
  class ApplyManager
    class ApplyFailure < StandardError
      attr_reader :code, :details

      def initialize(code, message, details = {})
        @code = code
        @details = details
        super(message)
      end
    end

    NON_TERMINAL_STATES = %w[applying validating checking].freeze
    BACKUP_KEEP = 10
    # Orphaned secret-bearing temp files (Lua request payloads,
    # core-test candidates, atomic-write temps) are swept once they
    # are clearly abandoned. One hour is far beyond any in-flight
    # request/candidate/atomic write (core test is timeout-bounded),
    # and sweeping only runs under the apply lock, so a live apply's
    # files are never candidates.
    ORPHAN_TEMP_MAX_AGE = 60 * 60

    # lock_stale_after/clock/pid_alive are accepted for caller compatibility
    # but no longer used: the apply lock is an flock held on an open fd, so
    # the kernel releases it when the holder dies and a live holder is
    # never taken over by age.
    def initialize(
      rules_path:,
      filters_path:,
      backup_dir:,
      status_path:,
      lock_path:,
      draft_store:,
      core_test_command:,
      reload_command:,
      controller_url:,
      controller_token:,
      candidate_builder: nil,
      candidate_dir: nil,
      core_test_env: {},
      health_attempts: 60,
      probe_attempts: 3,
      provider_refresh_attempts: 3,
      sleeper: ->(seconds) { sleep(seconds) },
      lock_stale_after: nil,
      command_timeout: 120,
      clock: nil,
      pid_alive: nil
    )
      @rules_path = rules_path
      @filters_path = filters_path
      @backup_dir = backup_dir
      @status_path = status_path
      @lock_path = lock_path
      @draft_store = draft_store
      @core_test_command = core_test_command
      @reload_command = reload_command
      @controller_url = controller_url
      @controller_token = controller_token
      @candidate_builder = candidate_builder
      @candidate_dir = candidate_dir ||
                       File.join(File.dirname(status_path), "candidates")
      @core_test_env = core_test_env
      @health_attempts = health_attempts
      @probe_attempts = probe_attempts
      @provider_refresh_attempts = provider_refresh_attempts
      @sleeper = sleeper
      @command_timeout = command_timeout
      @lock_file = nil
      @lock_token = nil
      @lock_started_at = nil
    end

    attr_reader :lock_token

    def lock_held?
      !@lock_file.nil?
    end

    # Internal control flow: the lock path changed under us (legacy
    # migration race), so the whole acquire must start over instead of
    # trusting the file we just opened/flocked.
    class LockContentionRetry < StandardError; end
    private_constant :LockContentionRetry

    # Internal control flow: the live pair changed underneath the
    # apply (external edit during the core-test/write window). The
    # external edit must be preserved, never overwritten by the
    # candidate or by a rollback. +stage+ is :before_write (nothing
    # of ours is live yet), :rules_written (candidate rules live,
    # external filters) or :after_write (both candidate files were
    # written, then the pair changed again).
    class ExternalEdit < StandardError
      attr_reader :stage

      def initialize(stage)
        @stage = stage
        super("source files changed during apply")
      end
    end
    private_constant :ExternalEdit

    LOCK_ACQUIRE_ATTEMPTS = 5

    # Takes the apply lock without running the apply. Used by the async
    # path so lock contention is reported synchronously and the forked
    # child inherits the held fd. Returns true when acquired.
    def acquire_lock
      return true if @lock_file

      ensure_private_dir(File.dirname(@lock_path))
      attempts = 0
      file = nil
      begin
        attempts += 1
        # The check-migrate-create-flock sequence runs under a separate
        # migration mutex (a file that is never renamed or deleted), so
        # two processes migrating a legacy lock directory cannot rename
        # each other's freshly created lock file away and end up
        # flocking different inodes. The mutex is only held for the
        # acquire itself, never during an apply.
        with_lock_migration_mutex do
          migrate_legacy_lock_dir
          # A legacy directory still present after migration is a live
          # legacy owner: contention, not an acquisition error.
          return false if File.directory?(@lock_path)

          file = File.open(@lock_path, File::RDWR | File::CREAT, 0600)
          unless file.flock(File::LOCK_EX | File::LOCK_NB)
            file.close
            return false
          end
          unless lock_file_still_linked?(file)
            # Our file was renamed/unlinked between open and flock by
            # an actor outside the migration mutex (e.g. a legacy
            # process): holding its flock proves nothing about the
            # file now at @lock_path. Start over.
            file.flock(File::LOCK_UN)
            file.close
            file = nil
            raise LockContentionRetry
          end
          @lock_file = file
      @lock_token = SecureRandom.hex(8)
          @lock_started_at = Time.now.utc.iso8601
          true
        end
      rescue LockContentionRetry
        retry if attempts < LOCK_ACQUIRE_ATTEMPTS

        # The lock path kept changing under us: that is contention,
        # not an acquisition error.
        false
      end
    rescue ApplyFailure
      cleanup_failed_lock_file(file) if defined?(file)
      raise
    rescue StandardError => error
      cleanup_failed_lock_file(file) if defined?(file)
      # Contention returns false above; anything else (permission,
      # read-only state dir, failed legacy migration) is an explicit
      # error, never indistinguishable from "another apply is running".
      raise ApplyFailure.new(
        "lock_unavailable",
        "apply lock could not be acquired (#{error.class.name}); check the rules-studio state directory"
      )
    end

    # Releases the lock. With unlock: false only the local fd is closed
    # (parent after fork; the child still holds the same open file
    # description, so the flock stays held).
    def release_lock(unlock: true)
      return unless @lock_file

      begin
        @lock_file.flock(File::LOCK_UN) if unlock
      rescue StandardError
        nil
      end
      @lock_file.close unless @lock_file.closed?
      @lock_file = nil
      @lock_token = nil
      @lock_started_at = nil
    end

    def apply(candidate)
      # A process that cannot take the lock must not touch the lock or the
      # status file: both belong to the apply already in progress, whose
      # status the frontend is polling.
      begin
        acquired = acquire_lock
      rescue ApplyFailure => error
        return {
          "state" => "failed",
          "code" => error.code,
          "message" => Redactor.text(error.message)
        }
      end
      unless acquired
        return {
          "state" => "failed",
          "code" => "apply_locked",
          "message" => "another apply operation is running"
        }
      end

      begin
        apply_locked(candidate)
      ensure
        release_lock
      end
    end

    # Runs the apply with the lock already held (see acquire_lock).
    def apply_locked(candidate)
      backup_path = nil
      written = false
      committed = false
      candidate_config_path = nil
      before_rules_text = nil
      before_filters_text = nil
      begin
        # Under the apply lock: sweep abandoned secret temps and
        # quarantine a corrupt/non-Hash status file instead of
        # letting it wedge status handling.
        sweep_orphan_temps
        quarantine_invalid_status_file
        # If the controller was already unreachable before this apply
        # (disabled, unix socket, secret mismatch), a post-apply health
        # check can never pass; core test + successful reload are the
        # verification then. Only a controller that was healthy and
        # stops being healthy fails the apply. An unconfigured
        # endpoint skips silently (nothing to check); a configured
        # but unreachable one still skips the gate, but the success
        # carries an explicit warning instead of passing silently.
        @apply_controller_reachable = @controller_was_reachable = controller_reachable?
        @controller_warning = if @controller_url && !@apply_controller_reachable
                                "controller was unreachable before apply; health, " \
                                "policy-group and provider-refresh checks were skipped"
                              end
        begin
          recover_interrupted_apply
        ensure
          # Recovery reads its own health expectation from the
          # journal; it must not overwrite this apply's probe.
          @controller_was_reachable = @apply_controller_reachable
        end
        update_status("validating")
        editor = FileEditor.new(@rules_path, @filters_path)
        snapshot = editor.load
        current_digest = snapshot.digest
        @apply_before_digest = current_digest
        unless candidate["base_digest"].to_s == current_digest
          return failed_result("stale_draft", "source files changed after preview")
        end
        # A save/discard that completed after prepare (preview
        # revision check) but before this lock was taken must not be
        # bypassed: the draft on disk must still be the previewed
        # revision. Re-checked again immediately before writing.
        verify_draft_revision!(candidate)
        if snapshot.respond_to?(:rules_text) && snapshot.rules_text
          before_rules_text = snapshot.rules_text
          before_filters_text = snapshot.filters_text
        else
          rendered = editor.render(snapshot.to_draft)
          before_rules_text = rendered["rules_text"]
          before_filters_text = rendered["filters_text"]
        end

        # Backup from the snapshot text, never by re-copying the
        # live files: an external edit between snapshot and copy
        # would otherwise land in the backup (and journal hashes)
        # while the candidate overwrites it.
        backup_path = create_backup(
          current_digest, candidate, before_rules_text, before_filters_text
        )
        if @candidate_builder
          candidate_config_path = @candidate_builder.build(
            candidate.fetch("rules_text"),
            candidate.fetch("filters_text"),
            previous_rules_text: before_rules_text,
            previous_filters_text: before_filters_text
          )
          run_core_test(candidate_config_path)
        end

        # The core-test window is long: re-verify the live digest
        # and the previewed draft revision immediately before
        # writing, so an external edit (or a save/discard that raced
        # prepare) is preserved instead of overwritten.
        verify_live_digest!(current_digest)
        verify_draft_revision!(candidate)
        write_journal(backup_path, candidate, before_rules_text, before_filters_text)
        written = true
        unless live_file_hash(@rules_path) ==
               Digest::SHA256.hexdigest(before_rules_text.to_s)
          raise ExternalEdit, :before_write
        end
        atomic_write(@rules_path, candidate.fetch("rules_text"))
        unless live_file_hash(@filters_path) ==
               Digest::SHA256.hexdigest(before_filters_text.to_s)
          raise ExternalEdit, :rules_written
        end
        atomic_write(@filters_path, candidate.fetch("filters_text"))
        update_status("applying", backup_path: backup_path)

        run_core_test unless @candidate_builder
        update_status("checking", backup_path: backup_path)
        run_reload
        ensure_controller_healthy
        verify_groups(candidate.fetch("required_groups", []))
        refresh_providers(candidate.fetch("changed_providers", []))
        # An external edit after our writes (e.g. during the
        # post-write core test on the no-builder path) must not be
        # silently claimed as this apply's success, nor rolled back
        # over: preserve it and fail explicitly.
        unless live_pair_hashes == candidate_pair_hashes(candidate)
          raise ExternalEdit, :after_write
        end
        clear_journal
        # Committed: a later status/draft-cleanup failure must not
        # roll back a configuration that is already live and whose
        # journal is gone, and must not be reported as a failed
        # apply either -- the configuration IS live. Such failures
        # downgrade to success + warning.
        written = false
        committed = true
        warnings = []
        warnings << @controller_warning if @controller_warning
        # Publish success first so a later cleanup failure cannot
        # leave a stale applying/checking status behind.
        begin
          extra = { backup_path: backup_path }
          extra[:warning] = warnings.join("; ") unless warnings.empty?
          update_status("success", extra)
        rescue StandardError => error
          warnings << "apply committed but the success status could not " \
                      "be published (#{error.class.name})"
        end
        # Prune only now: pruning at backup creation let a run of
        # failed precheck applies (nothing ever written) delete the
        # whole rollback history one backup at a time.
        prune_warning = safe_prune_backups(keep_path: backup_path)
        warnings << prune_warning if prune_warning
        begin
          discard_applied_draft(candidate)
        rescue StandardError => error
          warnings << "apply committed but the applied draft could not " \
                      "be discarded (#{error.class.name}); discard it manually"
        end
        unless warnings.empty?
          begin
            update_status(
              "success",
              backup_path: backup_path, warning: warnings.join("; ")
            )
          rescue StandardError
            nil # the first success publish (if any) still stands
          end
        end
        success_result(backup_path, warnings)
      rescue ExternalEdit => error
        handle_external_edit(
          error, backup_path, candidate, before_rules_text, before_filters_text
        )
      rescue ApplyFailure => error
        if written
          rollback(error, backup_path)
        elsif committed
          committed_success_result(backup_path, error)
        else
          discard_uncommitted_backup(backup_path)
          failed_result(error.code, error.message)
        end
      rescue Conflict => error
        if written
          rollback(ApplyFailure.new(error.code, error.message), backup_path)
        elsif committed
          committed_success_result(
            backup_path, ApplyFailure.new(error.code, error.message)
          )
        else
          discard_uncommitted_backup(backup_path)
          failed_result(error.code, error.message)
        end
      rescue StandardError => error
        failure = ApplyFailure.new("apply_failed", Redactor.text("#{error.class.name}: #{error.message}"), {})
        if written
          rollback(failure, backup_path)
        elsif committed
          committed_success_result(backup_path, failure)
        else
          discard_uncommitted_backup(backup_path)
          failed_result(failure.code, failure.message)
        end
      ensure
        FileUtils.rm_f(candidate_config_path) if candidate_config_path
      end
    end

    # Records a failure that happened before ApplyManager ran (stale draft,
    # validation, ...) so apply-status shows the reason instead of idle.
    # The read-check-write happens under the apply lock: without it a
    # prepare failure in one tab could overwrite the applying/success
    # status of another tab's apply between the check and the write.
    # When the lock is held by someone else the status is left alone.
    # A token, when given, must match the current status owner; a
    # tokenless record never overwrites a completed apply's status (the
    # failing caller already gets its error in the response).
    def record_failure(code, message, token: nil)
      acquired = false
      unless @lock_file
        begin
          acquired = acquire_lock
        rescue ApplyFailure
          return read_status_file || { "state" => "failed", "code" => code,
                                       "message" => Redactor.text(message) }
        end
        return read_status_file || { "state" => "applying" } unless acquired
      end

      begin
        sweep_orphan_temps
        quarantine_invalid_status_file
        current = read_status_file
        if (token && current && current["token"] && current["token"] != token) ||
           (!token && current && %w[success rolled_back].include?(current["state"]) &&
            current["token"])
          # The status belongs to another/completed apply and must not
          # be overwritten by this failure -- but a pending journal
          # must still be recovered before returning, or the mixed
          # pair stays orphaned behind a terminal status. Only a
          # failed recovery replaces the status (under its existing
          # identity), since that is the outcome the user must see.
          recovery_error, recovery = recover_journal_if_pending
          if recovery_error
            with_status_identity(current) do
              update_failure_status(recovery_error.code, recovery_error.message)
            end
            return read_status_file || current
          end
          if recovery_rolled_back?(recovery) &&
             (current["state"] == "success" || NON_TERMINAL_STATES.include?(current["state"]))
            # Recovery actually restored the before pair: a standing
            # success (or a dead applying) no longer describes the
            # live configuration and must not be re-published.
            with_status_identity(current) do
              publish_recovery_rollback(recovery)
            end
            return read_status_file || current
          end
          return current
        end

        # A journal means a previous apply may have left a mixed pair.
        # Recover it here first (the failure being recorded often comes
        # from prepare against the mixed files): terminalising the
        # status with the journal still present would orphan it.
        recovery_error, _recovery = recover_journal_if_pending

        with_status_identity(token: token, started_at: nil) do
          if recovery_error
            # The recovery outcome is the explicit reason, not the
            # prepare failure it caused. A retained journal publishes
            # failed+journal_pending (terminal, with the manual
            # recovery instruction) instead of a non-terminal state
            # the UI would poll forever.
            update_failure_status(recovery_error.code, recovery_error.message)
          else
            update_status("failed", code: code, message: Redactor.text(message))
          end
        end
        read_status_file || current
      ensure
        release_lock if acquired
      end
    end

    def status
      current = read_status_file
      journal = journal_pending?
      return { "state" => "idle" } unless current || journal

      state = current && current["state"]
      # A corrupt/non-Hash status file self-heals on poll: quarantine
      # it under the lock and report idle instead of wedging every
      # later status/record/apply interaction on invalid_status.
      if !journal && current && current["code"] == "invalid_status" &&
         !@lock_file && !apply_lock_held_by_other?
        begin
          if acquire_lock
            begin
              sweep_orphan_temps
              quarantine_invalid_status_file
              return read_status_file || { "state" => "idle" }
            ensure
              release_lock
            end
          end
        rescue ApplyFailure
          return current
        end
      end
      # Terminal status without a journal is final. A journal next to
      # ANY status (including success, which is only published after
      # the journal is cleared, so a leftover journal is stale or from
      # a crash between clear and publish) is watchdog business: a
      # terminal status must not orphan it.
      return current if !journal && !NON_TERMINAL_STATES.include?(state)
      return current || { "state" => "idle" } if @lock_file || apply_lock_held_by_other?

      begin
        acquired = acquire_lock
      rescue ApplyFailure => error
        return {
          "state" => "failed",
          "code" => error.code,
          "message" => Redactor.text(error.message),
          "journal_pending" => journal
        }
      end
      return current || { "state" => "idle" } unless acquired

      begin
        sweep_orphan_temps
        quarantined = quarantine_invalid_status_file
        # Re-read under the lock: another process may have finished and
        # published a terminal status while we waited for the lock.
        current = read_status_file || (quarantined ? nil : current)
        state = current && current["state"]
        journal = journal_pending?
        return { "state" => "idle" } if !journal && current.nil?
        return current if !journal && !NON_TERMINAL_STATES.include?(state)

        recovery = nil
        begin
          recovery = recover_interrupted_apply if journal
        rescue ApplyFailure => error
          with_status_identity(current) do
            update_failure_status(error.code, error.message)
          end
          return read_status_file || current
        rescue StandardError
          with_status_identity(current) do
            if journal_pending?
              update_failure_status(
                "journal_recovery_failed",
                "interrupted apply could not be recovered; journal retained"
              )
            else
              update_status(
                "failed",
                code: "apply_interrupted",
                message: "apply process ended before completing; check OpenClash before retrying"
              )
            end
          end
          return read_status_file || current
        end
        with_status_identity(current) do
          if state == "success" && recovery_rolled_back?(recovery)
            # Recovery restored the before pair, so the success the
            # user saw no longer describes the live configuration.
            publish_recovery_rollback(recovery)
          elsif state == "success"
            # Journal recovered without touching the live pair
            # (already the before pair; reload+health verified):
            # the success the user already saw stands.
            update_status("success", backup_path: current["backup_path"])
          elsif state == "failed" && current["code"]
            # Recovery finished an already-reported failure; keep its reason.
            update_status("failed", code: current["code"], message: current["message"])
          else
            update_status(
              "failed",
              code: "apply_interrupted",
              message: "apply process ended before completing; check OpenClash before retrying"
            )
          end
        end
        read_status_file || current
      ensure
        release_lock
      end
    end

    # True when save/discard must be refused: an apply holds the lock,
    # or a journal is unresolved (the live pair may be mixed, so a
    # draft saved now would be based on a configuration nobody chose).
    # Returns [code, message] or nil.
    def blocking_conflict
      if apply_lock_held_by_other?
        return ["apply_in_progress",
                "an apply operation is running; wait for it to finish before editing the draft"]
      end
      if journal_pending?
        return ["journal_pending",
                "an interrupted apply has not been recovered yet; check apply status " \
                "and the source files before editing the draft"]
      end
      nil
    end

    # Runs a draft save/discard under the same flock as apply.
    # Checking blocking_conflict and then saving unlocked raced
    # apply prepare: a save/discard could complete after the
    # preview-revision check and the apply would still write the
    # old previewed draft. Under the shared lock every save/discard
    # either completes before apply takes the lock (apply_locked
    # re-checks the draft revision and aborts) or is refused while
    # an apply runs. Raises Conflict on contention/journal.
    def with_draft_edit_lock
      acquired = false
      unless @lock_file
        begin
          acquired = acquire_lock
        rescue ApplyFailure => error
          raise Conflict.new(error.code, error.message)
        end
        unless acquired
          raise Conflict.new(
            "apply_in_progress",
            "an apply operation is running; wait for it to finish before editing the draft"
          )
        end
      end
      begin
        sweep_orphan_temps
        if journal_pending?
          raise Conflict.new(
            "journal_pending",
            "an interrupted apply has not been recovered yet; check apply status " \
            "and the source files before editing the draft"
          )
        end
        yield
      ensure
        release_lock if acquired
      end
    end

    # Deletes abandoned secret-bearing temp files older than
    # ORPHAN_TEMP_MAX_AGE: Lua request payloads and atomic-write
    # temps in the state dir, core-test candidates, and atomic
    # temps next to the live rules/filters files. Only regular
    # files (lstat, never following symlinks) are unlinked; fresh
    # files and anything unrecognised are left alone. Callers hold
    # the apply lock.
    def sweep_orphan_temps(now = Time.now)
      cutoff = now - ORPHAN_TEMP_MAX_AGE
      state_dir = File.dirname(@status_path)
      sweep_temp_dir(state_dir, cutoff) do |name|
        name.match?(/\Arequest-.+\.json\z/) || name.include?(".tmp.")
      end
      sweep_temp_dir(@candidate_dir, cutoff) do |name|
        name.match?(/\Acandidate-.+\.yaml\z/)
      end
      [@rules_path, @filters_path].each do |live_path|
        prefix = "#{File.basename(live_path)}.tmp."
        sweep_temp_dir(File.dirname(live_path), cutoff) do |name|
          name.start_with?(prefix)
        end
      end
      nil
    rescue StandardError
      nil
    end

    private

    def sweep_temp_dir(directory, cutoff)
      Dir.children(directory).each do |name|
        next unless yield(name)

        path = File.join(directory, name)
        begin
          stat = File.lstat(path)
          next unless stat.file? && stat.mtime < cutoff

          File.unlink(path)
        rescue StandardError
          nil
        end
      end
    rescue StandardError
      nil
    end

    # Renames a corrupt state file aside (preserved for manual
    # recovery, mode tightened) so the next read self-heals instead
    # of wedging on the same bytes forever. Returns true when the
    # file was quarantined.
    def quarantine_file(path)
      stamp = Time.now.utc.strftime("%Y%m%dT%H%M%S")
      aside = "#{path}.corrupt-#{stamp}-#{SecureRandom.hex(4)}"
      File.rename(path, aside)
      begin
        File.chmod(0600, aside)
      rescue StandardError
        nil
      end
      fsync_dir(File.dirname(path))
      true
    rescue StandardError
      false
    end

    def invalid_status_result
      { "state" => "failed", "code" => "invalid_status",
        "message" => "apply status is invalid" }
    end

    # Caller holds the apply lock. Quarantines a status file that
    # is not a JSON object (array/string/number/corrupt): callers
    # indexing it as a Hash raised TypeError and locked out status,
    # record_failure and recovery alike.
    def quarantine_invalid_status_file
      return false unless File.exist?(@status_path)
      return quarantine_file(@status_path) unless File.lstat(@status_path).file?

      parsed = JSON.parse(File.read(@status_path))
      return false if parsed.is_a?(Hash)

      quarantine_file(@status_path)
    rescue StandardError
      File.exist?(@status_path) ? quarantine_file(@status_path) : false
    end

    def read_status_file
      return nil unless File.exist?(@status_path)
      return invalid_status_result unless File.lstat(@status_path).file?

      parsed = JSON.parse(File.read(@status_path))
      parsed.is_a?(Hash) ? parsed : invalid_status_result
    rescue StandardError
      File.exist?(@status_path) ? invalid_status_result : nil
    end

    def apply_lock_held_by_other?
      return false if @lock_file
      return legacy_lock_dir_live? if File.directory?(@lock_path)
      return false unless File.exist?(@lock_path)

      file = File.open(@lock_path, File::RDWR)
      if file.flock(File::LOCK_EX | File::LOCK_NB)
        file.flock(File::LOCK_UN)
        file.close
        false
      else
        file.close
        true
      end
    rescue StandardError
      false
    end

    # r18 and earlier used a lock directory with owner.json. A live
    # owner is respected only when the pid still belongs to a Rules
    # Studio apply process: a bare pid-alive check wedges forever when
    # the pid is reused by an unrelated long-lived process. Stale
    # directories are renamed aside (extra files and all) instead of
    # rmdir-or-swallow, and a migration that cannot complete is an
    # explicit error, not silent contention.
    LEGACY_LOCK_MAX_AGE = 2 * 60 * 60

    def migrate_legacy_lock_dir
      return unless File.directory?(@lock_path)
      return if legacy_lock_dir_live?

      aside = "#{@lock_path}.legacy-#{Process.pid}-#{SecureRandom.hex(4)}"
      begin
        File.rename(@lock_path, aside)
      rescue Errno::ENOENT
        # Another process migrated (or removed) the directory first.
        # That is contention, not a migration failure: retry the
        # whole acquire against whatever is at @lock_path now.
        raise LockContentionRetry
      rescue StandardError => error
        raise ApplyFailure.new(
          "lock_migration_failed",
          "legacy apply lock directory could not be migrated (#{error.class.name}); " \
          "remove #{File.basename(@lock_path)} from the rules-studio state directory manually"
        )
      end
      unless File.lstat(aside).directory?
        # We renamed a regular file, not the legacy directory: another
        # process finished migrating and created the new lock file
        # (and may already hold its flock) between our directory check
        # and the rename. Deleting it would leave that holder flocking
        # an unlinked inode while we create and flock a second file --
        # two concurrent applies. Put the file back so its flock stays
        # the one at @lock_path, then retry acquire as contention.
        restore_renamed_lock_file(aside)
        raise LockContentionRetry
      end
      begin
        remove_entry_no_follow(aside)
      rescue StandardError
        nil
      end
    end

    # Re-links a lock file we renamed aside by mistake. File.link never
    # clobbers: if a third file already sits at @lock_path it raises
    # EEXIST and we leave that file alone (the migration mutex makes
    # this unreachable between current-code processes).
    def restore_renamed_lock_file(aside)
      begin
        File.link(aside, @lock_path)
      rescue StandardError
        nil
      end
      FileUtils.rm_f(aside)
    end

    def with_lock_migration_mutex
      mutex = File.open("#{@lock_path}.migrate", File::RDWR | File::CREAT, 0600)
      begin
        mutex.flock(File::LOCK_EX)
        yield
      ensure
        begin
          mutex.flock(File::LOCK_UN)
        rescue StandardError
          nil
        end
        mutex.close unless mutex.closed?
      end
    end

    # True when the file we flocked is still the file at @lock_path.
    def lock_file_still_linked?(file)
      path_stat = File.stat(@lock_path)
      file_stat = file.stat
      path_stat.dev == file_stat.dev && path_stat.ino == file_stat.ino
    rescue StandardError
      false
    end

    def legacy_lock_owner
      owner_path = File.join(@lock_path, "owner.json")
      return {} unless File.file?(owner_path)

      owner = JSON.parse(File.read(owner_path))
      owner.is_a?(Hash) ? owner : {}
    rescue StandardError
      {}
    end

    def legacy_lock_dir_live?
      owner = legacy_lock_owner
      pid = owner["pid"].to_i
      return false if pid <= 0
      return false unless pid_alive?(pid)

      identity = process_identity(pid)
      if identity
        # Pid alive but running something else: reused, not our apply.
        return identity.include?("openclash-rules-studio") ||
               identity.include?("core.rb")
      end
      # No /proc to verify identity (non-Linux dev box): fall back to
      # age so a reused pid cannot wedge applies forever.
      started = legacy_lock_started_at(owner)
      !started.nil? && (Time.now - started) < LEGACY_LOCK_MAX_AGE
    end

    def pid_alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::EPERM
      true
    rescue StandardError
      false
    end

    def process_identity(pid)
      cmdline = File.binread("/proc/#{pid}/cmdline")
      cmdline.tr("\0", " ").strip
    rescue StandardError
      nil
    end

    def legacy_lock_started_at(owner)
      raw = owner["started_at"]
      return Time.at(raw.to_i) if raw.to_s.match?(/\A\d+\z/)
      return Time.parse(raw.to_s) if raw

      File.mtime(@lock_path)
    rescue StandardError
      nil
    end

    def cleanup_failed_lock_file(file)
      return unless file && !file.closed?

      begin
        file.flock(File::LOCK_UN)
      rescue StandardError
        nil
      end
      file.close
    rescue StandardError
      nil
    ensure
      @lock_file = nil
      @lock_token = nil
      @lock_started_at = nil
    end

    # Publish a status under a specific owner identity (the apply the
    # status belongs to), not under whatever token this process holds
    # for locking. The frontend polls by token; watchdog/record writes
    # that swapped in their own token would look like a foreign apply.
    def with_status_identity(current = nil, token: :from_current, started_at: :from_current)
      saved_token = @lock_token
      saved_started_at = @lock_started_at
      @lock_token = token == :from_current ? (current && current["token"]) : token
      @lock_started_at = if started_at == :from_current
                           current && current["started_at"]
                         else
                           started_at
                         end
      yield
    ensure
      @lock_token = saved_token
      @lock_started_at = saved_started_at
    end

    def run_core_test(candidate_path = nil)
      command = if @core_test_command.respond_to?(:call)
                  @core_test_command.call(candidate_path)
                else
                  @core_test_command
                end
      _stdout, _stderr, status = run_command(command, @core_test_env)
      return if status.success?

      raise ApplyFailure.new("core_validation_failed", "Mihomo rejected the candidate configuration")
    rescue Runtime::CommandTimeout
      raise ApplyFailure.new("core_validation_failed", "Mihomo validation timed out")
    rescue Errno::ENOENT, SystemCallError
      raise ApplyFailure.new("core_validation_failed", "Mihomo validation command failed")
    end

    def run_reload
      _stdout, _stderr, status = run_command(@reload_command)
      return if status.success?

      raise ApplyFailure.new("reload_failed", "OpenClash reload failed")
    rescue Runtime::CommandTimeout
      raise ApplyFailure.new("reload_failed", "OpenClash reload timed out")
    rescue Errno::ENOENT, SystemCallError
      raise ApplyFailure.new("reload_failed", "OpenClash reload command failed")
    end

    def run_command(command, env = {})
      result = Runtime.command_capture(env, *command, timeout: @command_timeout)
      [result.output, result.error, result.status]
    end

    # Pre-apply probe with retries: a single transient failure
    # (controller mid-restart, one dropped connection) must not
    # classify a healthy controller as unreachable and skip every
    # post-apply check.
    def controller_reachable?
      return false unless @controller_url

      attempts = [@probe_attempts.to_i, 1].max
      attempts.times do |attempt|
        response = controller_request(:get, "/version", open_timeout: 1, read_timeout: 2)
        return true if response && response.code.to_i == 200

        @sleeper.call(0.5) if attempt < attempts - 1
      end
      false
    rescue StandardError
      false
    end

    # :healthy, :unhealthy (controller answers but not 200), or
    # :unreachable (no answer at all: core down/disabled/wrong
    # endpoint). Journal recovery treats unreachable differently
    # from unhealthy when the live pair is already the before pair.
    def controller_health_state
      saw_response = false
      attempts = [@health_attempts.to_i, 1].max
      attempts.times do |attempt|
        response = controller_request(:get, "/version")
        return :healthy if response && response.code.to_i == 200

        saw_response = true if response && response.code.to_i.positive?
        @sleeper.call(0.5) if attempt < attempts - 1
      end
      saw_response ? :unhealthy : :unreachable
    end

    def ensure_controller_healthy
      return if @controller_was_reachable == false
      return if controller_health_state == :healthy

      raise ApplyFailure.new("controller_unhealthy", "OpenClash controller did not become healthy")
    end

    def verify_groups(groups)
      return if @controller_was_reachable == false

      required = Array(groups).map(&:to_s)
      return if required.empty?

      response = controller_request(:get, "/proxies")
      raise ApplyFailure.new("controller_unhealthy", "OpenClash controller is unavailable") unless response && response.code.to_i == 200

      proxies = JSON.parse(response.body).fetch("proxies", {})
      missing = required.reject { |name| proxies.key?(name) }
      return if missing.empty?

      raise ApplyFailure.new(
        "missing_policy_group",
        "required policy groups are missing",
        "groups" => missing
      )
    rescue JSON::ParserError
      raise ApplyFailure.new("controller_unhealthy", "OpenClash controller returned invalid data")
    end

    def refresh_providers(providers)
      return if @controller_was_reachable == false

      Array(providers).each do |name|
        path = "/providers/rules/#{encode_path_segment(name.to_s)}"
        refreshed = false
        @provider_refresh_attempts.times do |attempt|
          response = controller_request(:put, path, open_timeout: 5, read_timeout: 30)
          if response && response.code.to_i.between?(200, 299)
            refreshed = true
            break
          end
          @sleeper.call(0.5) if attempt < @provider_refresh_attempts - 1
        end
        unless refreshed
          raise ApplyFailure.new(
            "provider_refresh_failed",
            "rule provider refresh failed",
            "provider" => name.to_s
          )
        end
      end
    end

    # Shared encoder: also encodes a bare "." / ".." segment so
    # dot-segment removal cannot collapse the refresh URL onto
    # a different controller endpoint.
    def encode_path_segment(value)
      Runtime.encode_path_segment(value)
    end

    def controller_request(method, path, open_timeout: 2, read_timeout: 3)
      base = URI.parse(@controller_url)
      request_class = method == :put ? Net::HTTP::Put : Net::HTTP::Get
      request = request_class.new(path)
      request["Authorization"] = "Bearer #{@controller_token}" unless @controller_token.to_s.empty?

      Net::HTTP.start(
        base.host,
        base.port,
        use_ssl: base.scheme == "https",
        open_timeout: open_timeout,
        read_timeout: read_timeout
      ) { |http| http.request(request) }
    rescue StandardError
      nil
    end

    def pair_digest(rules_text, filters_text)
      Digest::SHA256.hexdigest("#{rules_text}\0#{filters_text}")
    end

    # A backup created for an apply that failed before anything was
    # written is a duplicate of the live pair; deleting it keeps a
    # run of failed prechecks from crowding out real rollback
    # history. Never delete while a journal references it.
    def discard_uncommitted_backup(backup_path)
      return unless backup_path && managed_backup_path?(backup_path)
      return if journal_pending?

      remove_entry_no_follow(backup_path)
    rescue StandardError
      nil
    end

    # Deletes a file/tree without ever following symlinks: a symlink
    # is unlinked itself, its target is never touched. (Prune used
    # File.directory?/Dir.children, so a planted rules-studio-*
    # symlink made prune delete the target directory's contents.)
    def remove_entry_no_follow(path, depth = 0)
      stat = File.lstat(path)
      if stat.directory? && depth < 8
        Dir.children(path).each do |name|
          remove_entry_no_follow(File.join(path, name), depth + 1)
        end
        Dir.rmdir(path)
      else
        File.unlink(path)
      end
    rescue Errno::ENOENT
      nil
    end

    # Writes the snapshot text captured at load time, never a fresh
    # copy of the live files: an external edit between snapshot and
    # backup must not land in the backup/journal while the
    # candidate overwrites it (the pre-write digest re-check then
    # aborts and preserves the external edit).
    def create_backup(current_digest, candidate, rules_text, filters_text)
      FileUtils.mkdir_p(@backup_dir, mode: 0700)
      stamp = Time.now.utc.strftime("%Y%m%dT%H%M%S")
      path = File.join(@backup_dir, "rules-studio-#{stamp}-#{SecureRandom.hex(4)}")
      Dir.mkdir(path, 0700)
      write_backup_file(
        File.join(path, "openclash_custom_rules.list"), rules_text, @rules_path
      )
      write_backup_file(
        File.join(path, "openclash_custom_fake_filter.list"), filters_text, @filters_path
      )
      metadata = {
        "created_at" => Time.now.utc.iso8601,
        "before_digest" => current_digest,
        "candidate_digest" => pair_digest(candidate.fetch("rules_text"), candidate.fetch("filters_text")),
        "state_transitions" => []
      }
      File.open(File.join(path, "metadata.json"), File::WRONLY | File::CREAT | File::EXCL, 0600) do |file|
        file.write(JSON.pretty_generate(metadata))
        file.write("\n")
        file.flush
        file.fsync
      end
      fsync_dir(path)
      fsync_dir(@backup_dir)
      # No prune here: retention runs after a successful apply,
      # rollback or journal recovery, so failed prechecks cannot
      # wipe history.
      path
    end

    def write_backup_file(destination, text, live_path)
      mode = begin
        File.stat(live_path).mode & 0777
      rescue StandardError
        0600
      end
      File.open(destination, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
        file.binmode
        file.write(text.to_s)
        file.flush
        file.fsync
      end
      File.chmod(mode, destination)
    end

    # Backups are only useful for recent rollback; keep the newest few so
    # flash does not fill up one apply at a time. The backup just created
    # is never pruned: after an NTP clock rollback its name stamp and
    # mtime are the oldest of the set, and deleting it would make
    # write_journal fail with ENOENT on this and every following apply.
    # A journal-referenced backup is likewise never pruned.
    # Ordering is by the name timestamp, then mtime, then name, so
    # same-second backups (random hex suffix) still sort stably.
    # Only real directories count (lstat): a rules-studio-* symlink
    # is neither counted nor followed/deleted through.
    def prune_backups(keep_path: nil)
      return unless File.directory?(@backup_dir)

      keep = [keep_path, journal_backup_path].compact
             .map { |path| File.expand_path(path) }
      entries = Dir.children(@backup_dir)
        .select { |name| name.start_with?("rules-studio-") }
        .map { |name| File.join(@backup_dir, name) }
        .select { |path| real_directory?(path) }
        .sort_by { |path| backup_sort_key(path) }
      excess = entries.length - BACKUP_KEEP
      return if excess <= 0

      deletable = entries.reject do |path|
        keep.include?(File.expand_path(path))
      end
      deletable.first(excess).each do |path|
        remove_entry_no_follow(path)
      end
    end

    # Prune that never masks the outcome it follows: returns a
    # warning string on failure, nil on success.
    def safe_prune_backups(keep_path: nil)
      prune_backups(keep_path: keep_path)
      nil
    rescue StandardError => error
      "old backups could not be pruned (#{error.class.name})"
    end

    def real_directory?(path)
      File.lstat(path).directory?
    rescue StandardError
      false
    end

    def backup_sort_key(path)
      name = File.basename(path)
      stamp = name[/\Arules-studio-(\d{8}T\d{6})-/, 1] || ""
      mtime = begin
        File.lstat(path).mtime
      rescue StandardError
        Time.at(0)
      end
      [stamp, mtime, name]
    end

    # Reads a backup pair once and verifies it before anything is
    # overwritten with it: regular files only (no symlink), pair
    # digest must match the expected before digest (this apply's
    # snapshot, else backup metadata), and per-file hashes must
    # match the journal when one records them. Returns
    # [rules_text, filters_text] or nil when unverifiable/damaged.
    def verified_backup_texts(backup_path)
      return nil unless backup_path && managed_backup_path?(backup_path)
      return nil unless real_directory?(backup_path)

      rules_file = File.join(backup_path, "openclash_custom_rules.list")
      filters_file = File.join(backup_path, "openclash_custom_fake_filter.list")
      return nil unless regular_file?(rules_file) && regular_file?(filters_file)

      rules_text = File.binread(rules_file)
      filters_text = File.binread(filters_file)
      journal = read_journal
      if journal.is_a?(Hash) && journal["before_rules_sha256"] &&
         journal["before_filters_sha256"]
        # Journal hashes are authoritative when present.
        return nil unless Digest::SHA256.hexdigest(rules_text) ==
                          journal["before_rules_sha256"]
        return nil unless Digest::SHA256.hexdigest(filters_text) ==
                          journal["before_filters_sha256"]
      else
        expected = @apply_before_digest || backup_metadata_digest(backup_path)
        return nil if expected && pair_digest(rules_text, filters_text) != expected
      end
      [rules_text, filters_text]
    rescue StandardError
      nil
    end

    def backup_metadata_digest(backup_path)
      metadata_path = File.join(backup_path, "metadata.json")
      return nil unless regular_file?(metadata_path)

      metadata = JSON.parse(File.read(metadata_path))
      metadata.is_a?(Hash) ? metadata["before_digest"] : nil
    rescue StandardError
      nil
    end

    def regular_file?(path)
      File.lstat(path).file?
    rescue StandardError
      false
    end

    def rollback(error, backup_path)
      begin
        update_status("checking", backup_path: backup_path, code: error.code)
      rescue StandardError
        nil
      end
      # Verify the backup hash before overwriting the live pair: a
      # damaged/tampered backup must not replace a working (if
      # unwanted) candidate with garbage. On mismatch the journal
      # is retained for manual recovery.
      texts = verified_backup_texts(backup_path)
      result = if texts
                 atomic_write(@rules_path, texts[0])
                 atomic_write(@filters_path, texts[1])
                 # Only claim rolled_back once OpenClash is actually
                 # healthy again.
                 rollback_reload_succeeded = run_reload_safely && controller_healthy?
                 clear_journal if rollback_reload_succeeded
                 state = rollback_reload_succeeded ? "rolled_back" : "failed"
                 if rollback_reload_succeeded
                   update_status(state, backup_path: backup_path, code: error.code, message: error.message)
                 else
                   # Journal retained: terminal failed+journal_pending,
                   # so the UI unlocks and shows the manual-recovery
                   # instruction while the journal keeps blocking
                   # save/apply until recovered.
                   update_failure_status(error.code, error.message, backup_path: backup_path)
                 end
                 {
                   "state" => state,
                   "code" => error.code,
                   "message" => Redactor.text(error.message),
                   "backup_path" => backup_path,
                   "journal_pending" => journal_pending?
                 }
               else
                 update_failure_status(error.code, error.message, backup_path: backup_path)
                 {
                   "state" => "failed",
                   "code" => error.code,
                   "message" => "automatic rollback failed: backup is missing or damaged",
                   "backup_path" => backup_path,
                   "journal_pending" => journal_pending?
                 }
               end
      # Retention also after rollback/partial failure: a run of
      # post-write failures otherwise piles up one retained backup
      # per attempt forever. The rollback backup itself (and any
      # journal-referenced backup) is kept.
      safe_prune_backups(keep_path: backup_path)
      result
    end

    def run_reload_safely
      _stdout, _stderr, status = run_command(@reload_command)
      status.success?
    rescue StandardError
      false
    end

    def controller_healthy?
      ensure_controller_healthy
      true
    rescue StandardError
      false
    end

    def managed_backup_complete?(path)
      regular_file?(File.join(path, "openclash_custom_rules.list")) &&
        regular_file?(File.join(path, "openclash_custom_fake_filter.list"))
    end

    # mkdir_p's mode only applies to directories it creates; a
    # pre-existing state dir (package install, 0755) must be
    # tightened explicitly -- status/journal/draft/request files
    # inside can carry secrets.
    def ensure_private_dir(path)
      FileUtils.mkdir_p(path, mode: 0700)
      File.chmod(0700, path)
    rescue StandardError
      nil
    end

    def atomic_write(path, value, mode: nil)
      mode ||= File.exist?(path) ? File.stat(path).mode & 0777 : 0644
      temp_path = "#{path}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}"
      File.open(temp_path, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
        file.binmode
        file.write(value.to_s)
        file.flush
        file.fsync
      end
      # chmod before rename: open mode is masked by umask, and the
      # published file must never sit at a wider mode, even briefly.
      File.chmod(mode, temp_path)
      File.rename(temp_path, path)
      fsync_dir(File.dirname(path))
    ensure
      FileUtils.rm_f(temp_path) if temp_path
    end

    def fsync_dir(path)
      File.open(path, File::RDONLY) { |dir| dir.fsync }
    rescue StandardError
      nil
    end

    def update_status(state, extra = {})
      ensure_private_dir(File.dirname(@status_path))
      payload = {
        "state" => state,
        "updated_at" => Time.now.utc.iso8601
      }
      payload["token"] = @lock_token if @lock_token
      payload["started_at"] = @lock_started_at if @lock_started_at
      payload.merge!(extra.transform_keys(&:to_s))
      atomic_write(@status_path, JSON.generate(payload), mode: 0600)
    end

    def journal_path
      File.join(File.dirname(@status_path), "apply-journal.json")
    end

    def journal_pending?
      File.exist?(journal_path)
    rescue StandardError
      false
    end

    # Hash journal, :invalid for a present-but-unusable journal
    # (corrupt JSON, non-Hash JSON, symlink/non-regular file), or
    # nil when absent. Non-Hash journals used to raise TypeError
    # in recovery and lock out apply/save/status forever.
    def read_journal
      return nil unless File.exist?(journal_path)
      return :invalid unless regular_file?(journal_path)

      parsed = JSON.parse(File.read(journal_path))
      parsed.is_a?(Hash) ? parsed : :invalid
    rescue StandardError
      File.exist?(journal_path) ? :invalid : nil
    end

    def journal_backup_path
      journal = read_journal
      return nil unless journal.is_a?(Hash)

      path = journal["backup_path"].to_s
      path.empty? ? nil : path
    end

    # Recovers a pending journal, returning [error, recovery]:
    # error is the ApplyFailure when recovery itself failed (journal
    # retained), recovery describes what a successful recovery did
    # (see recover_interrupted_apply). Caller must hold the lock.
    def recover_journal_if_pending
      return [nil, nil] unless journal_pending?

      [nil, recover_interrupted_apply]
    rescue ApplyFailure => error
      [error, nil]
    rescue StandardError
      [ApplyFailure.new(
        "journal_recovery_failed",
        "interrupted apply could not be recovered; journal retained"
      ), nil]
    end

    def recovery_rolled_back?(recovery)
      recovery.is_a?(Hash) && recovery["outcome"] == "rolled_back"
    end

    def publish_recovery_rollback(recovery)
      update_status(
        "rolled_back",
        backup_path: recovery["backup_path"],
        code: "apply_interrupted",
        message: "interrupted apply was rolled back to the previous configuration"
      )
    end

    # Publishes a failure. While a journal remains unresolved the
    # status is still terminal (failed + journal_pending): a
    # non-terminal state makes the UI poll forever and hides the
    # manual-recovery instruction, while the journal itself (checked
    # at every apply entry, status watchdog poll and save/discard)
    # is what actually blocks further changes. The watchdog recovers
    # a journal next to a terminal status just the same.
    def update_failure_status(code, message, backup_path: :omit)
      extra = { code: code, message: Redactor.text(message) }
      extra[:backup_path] = backup_path unless backup_path == :omit
      if journal_pending?
        extra[:journal_pending] = true
        unless extra[:message].include?("apply-journal.json")
          extra[:message] = "#{extra[:message]}; interrupted-apply journal retained, " \
                            "check the source files and restore the backup or remove " \
                            "apply-journal.json manually"
        end
      end
      update_status("failed", extra)
    end

    # Journal hashes come from the snapshot/candidate text, never
    # from re-reading the backup or live files.
    def write_journal(backup_path, candidate, before_rules_text, before_filters_text)
      journal = {
        "backup_path" => backup_path,
        "before_rules_sha256" => Digest::SHA256.hexdigest(before_rules_text.to_s),
        "before_filters_sha256" => Digest::SHA256.hexdigest(before_filters_text.to_s),
        "candidate_rules_sha256" => Digest::SHA256.hexdigest(candidate.fetch("rules_text").to_s),
        "candidate_filters_sha256" => Digest::SHA256.hexdigest(candidate.fetch("filters_text").to_s),
        "controller_was_reachable" => @controller_was_reachable == true
      }
      atomic_write(journal_path, JSON.generate(journal), mode: 0600)
    end

    def clear_journal
      begin
        File.unlink(journal_path)
      rescue Errno::ENOENT
        nil
      end
      fsync_dir(File.dirname(journal_path))
    end

    def live_file_hash(path)
      Digest::SHA256.file(path).hexdigest
    rescue StandardError
      nil
    end

    def live_pair_hashes
      [live_file_hash(@rules_path), live_file_hash(@filters_path)]
    end

    def candidate_pair_hashes(candidate)
      [
        Digest::SHA256.hexdigest(candidate.fetch("rules_text").to_s),
        Digest::SHA256.hexdigest(candidate.fetch("filters_text").to_s)
      ]
    end

    # Immediately-before-write re-verification (B4): the live pair
    # must still be exactly the snapshot the candidate was built
    # from, however long the core test took.
    def verify_live_digest!(expected_digest)
      rules_text = File.binread(@rules_path)
      filters_text = File.binread(@filters_path)
      return if pair_digest(rules_text, filters_text) == expected_digest

      raise ExternalEdit, :before_write
    rescue ExternalEdit
      raise
    rescue StandardError
      raise ExternalEdit, :before_write
    end

    # The draft on disk must still be the previewed revision the
    # candidate was prepared from. Save/discard now share the apply
    # lock, so a mismatch here means the change completed before
    # this apply took the lock (racing prepare) -- abort instead of
    # writing content nobody previewed / that was discarded.
    def verify_draft_revision!(candidate)
      return unless candidate.key?("draft_revision")
      return unless @draft_store.respond_to?(:read)

      draft = @draft_store.read
      # A nil draft_revision means "no draft existed when the
      # candidate was prepared" (backup restore): a draft that
      # appeared since must abort the apply rather than be silently
      # discarded by discard_applied_draft.
      if candidate["draft_revision"].nil?
        return if draft.nil?
      elsif draft && draft["revision"].to_s ==
            candidate["draft_revision"].to_s
        return
      end

      raise ApplyFailure.new(
        "preview_stale",
        "draft changed since preview; preview again before applying"
      )
    rescue Conflict => error
      raise ApplyFailure.new(error.code, error.message)
    end

    # External edit during the apply window: preserve it, never
    # overwrite it with the candidate or a rollback.
    def handle_external_edit(error, backup_path, candidate,
                             before_rules_text, before_filters_text)
      case error.stage
      when :before_write
        # Nothing of ours is live. Drop the journal (if written)
        # and the now-unneeded backup; the external pair stands.
        clear_journal if journal_pending?
        discard_uncommitted_backup(backup_path)
        failed_result(
          "stale_draft",
          "source files changed during apply; external edits were preserved"
        )
      when :rules_written
        # Candidate rules are live, filters are external. Restore
        # only the rules file (if it is still our candidate) so
        # the external filters survive untouched.
        restored = false
        if live_file_hash(@rules_path) ==
           Digest::SHA256.hexdigest(candidate.fetch("rules_text").to_s)
          atomic_write(@rules_path, before_rules_text.to_s)
          restored = true
        end
        if restored
          begin
            reload_and_verify_or_retain_journal(allow_unreachable: true)
            clear_journal
          rescue ApplyFailure => recovery_error
            return failed_result(
              recovery_error.code, recovery_error.message, backup_path
            )
          end
        end
        safe_prune_backups(keep_path: backup_path)
        failed_result(
          "stale_draft",
          "source files changed during apply; external edits were preserved",
          backup_path
        )
      else # :after_write
        # Both candidate files were written and verified, then the
        # pair changed. Fully validate the external pair before
        # reloading/clearing the journal; never roll back over it.
        begin
          previous = verified_backup_texts(backup_path)
          validate_live_pair!(
            previous_rules_text: previous && previous[0],
            previous_filters_text: previous && previous[1]
          )
          reload_and_verify_or_retain_journal(allow_unreachable: true)
        rescue ApplyFailure => recovery_error
          return failed_result(
            recovery_error.code, recovery_error.message, backup_path
          )
        end
        clear_journal
        safe_prune_backups(keep_path: backup_path)
        failed_result(
          "journal_conflict",
          "source files changed during apply; external edits were preserved",
          backup_path
        )
      end
    end

    # Full validation of the live pair as it stands: both files
    # parse, studio validation passes, and (when a candidate
    # builder is available, as in production) Mihomo core-tests
    # the merged configuration. Used before reload/journal-clear
    # on external-edit and corrupt-journal paths, so a broken
    # external pair is never reloaded into the running core or
    # silently accepted by clearing the journal.
    def validate_live_pair!(previous_rules_text: nil, previous_filters_text: nil)
      snapshot = FileEditor.new(@rules_path, @filters_path).load
      findings = Validator.new.validate(
        snapshot.to_draft, [], groups_known: false
      ).select do |finding|
        # A RULE-SET provider may live in the base runtime config
        # rather than the custom files; the candidate core test
        # below is authoritative for existence when available.
        finding["level"] == "error" && finding["code"] != "missing_provider"
      end
      unless findings.empty?
        first = findings.first
        raise ApplyFailure.new(
          "journal_external_invalid",
          "source files changed after an interrupted apply and do not " \
          "validate (#{first["path"]} #{first["code"]}); journal retained, " \
          "fix the source files or remove apply-journal.json manually"
        )
      end
      if @candidate_builder
        candidate_path = nil
        begin
          candidate_path = @candidate_builder.build(
            snapshot.rules_text,
            snapshot.filters_text,
            previous_rules_text: previous_rules_text,
            previous_filters_text: previous_filters_text
          )
          run_core_test(candidate_path)
        rescue ApplyFailure
          raise ApplyFailure.new(
            "journal_external_invalid",
            "source files changed after an interrupted apply and Mihomo " \
            "rejected them; journal retained, fix the source files or " \
            "remove apply-journal.json manually"
          )
        ensure
          FileUtils.rm_f(candidate_path) if candidate_path
        end
      end
      snapshot
    rescue ApplyFailure
      raise
    rescue StandardError => error
      raise ApplyFailure.new(
        "journal_external_invalid",
        "source files changed after an interrupted apply and could not " \
        "be validated (#{error.class.name}); journal retained, fix the " \
        "source files or remove apply-journal.json manually"
      )
    end

    # If a previous apply died between the two file writes (or before
    # finishing), restore the backed-up pair before doing anything else.
    # The journal is only trusted when the backup lives under backup_dir,
    # the backup contents match the recorded hashes, and each live file
    # is still either the before or the candidate version; anything else
    # is an external edit and must not be overwritten blindly.
    def recover_interrupted_apply
      # Recovery verifies backups against the journal/metadata,
      # never against a previous apply's snapshot digest that a
      # reused manager instance might still carry.
      @apply_before_digest = nil
      journal = read_journal
      return nil if journal.nil?

      # Health expectation comes from the journal (recorded when the
      # interrupted apply started), not a fresh probe: a controller
      # the interruption killed must not let recovery skip its check,
      # and a controller that was already unreachable must not lock
      # recovery forever. Legacy journals without the flag expect
      # health whenever an endpoint is configured.
      if journal.is_a?(Hash) && journal.key?("controller_was_reachable")
        @controller_was_reachable = journal["controller_was_reachable"] == true
      else
        @controller_was_reachable = !@controller_url.nil?
      end
      current_rules, current_filters = live_pair_hashes
      if journal.is_a?(Hash) &&
         journal["before_rules_sha256"] && journal["before_filters_sha256"] &&
         current_rules == journal["before_rules_sha256"] &&
         current_filters == journal["before_filters_sha256"]
        # Live pair is already the before pair: nothing mixed to
        # undo, even if its backup is gone or foreign. The running
        # core may still hold the candidate pair, so reload first;
        # but a controller that is simply unreachable (core down /
        # disabled) must not lock recovery forever when the files
        # are already the before pair -- allow clearing then. A
        # reachable-but-unhealthy controller still retains.
        reload_and_verify_or_retain_journal(allow_unreachable: true)
        clear_journal
        safe_prune_backups(keep_path: journal["backup_path"])
        return { "outcome" => "already_before", "backup_path" => journal["backup_path"] }
      end

      hash_fields = %w[
        before_rules_sha256 before_filters_sha256
        candidate_rules_sha256 candidate_filters_sha256
      ]
      unless journal.is_a?(Hash) &&
             hash_fields.all? { |field| journal[field].is_a?(String) && !journal[field].empty? }
        # Corrupt/non-Hash/incomplete journal: it records nothing
        # trustworthy, but the live pair may still be mixed, so
        # fully validate it and reload before quarantining the
        # journal and self-healing. An invalid live pair retains
        # the journal and fails explicitly.
        validate_live_pair!
        reload_and_verify_or_retain_journal(allow_unreachable: true)
        unless quarantine_file(journal_path)
          raise ApplyFailure.new(
            "journal_recovery_failed",
            "interrupted apply journal is invalid and could not be " \
            "quarantined; journal retained, check the source files " \
            "and remove apply-journal.json manually"
          )
        end
        safe_prune_backups
        return { "outcome" => "journal_quarantined", "backup_path" => nil }
      end

      backup_path = journal["backup_path"].to_s
      rules_known = [journal["before_rules_sha256"], journal["candidate_rules_sha256"]].include?(current_rules)
      filters_known = [journal["before_filters_sha256"], journal["candidate_filters_sha256"]].include?(current_filters)
      unless rules_known && filters_known
        # External edits win and are preserved -- but the resulting
        # (possibly mixed candidate+external) pair must fully
        # validate before any reload or journal clear, and a
        # damaged backup must not block this path (it is not used).
        previous = verified_backup_texts(backup_path)
        validate_live_pair!(
          previous_rules_text: previous && previous[0],
          previous_filters_text: previous && previous[1]
        )
        reload_and_verify_or_retain_journal(allow_unreachable: true)
        clear_journal
        safe_prune_backups(keep_path: backup_path)
        raise ApplyFailure.new(
          "journal_conflict",
          "source files changed after an interrupted apply; external edits were preserved"
        )
      end

      # Known mixed/candidate pair: restore the before pair, but
      # only from a backup whose hashes verify (read once, write
      # the verified text).
      texts = verified_backup_texts(backup_path)
      unless texts
        # Never silently accept a possibly mixed pair: keep the
        # journal and fail explicitly until the backup is restored
        # or a human checks the files and removes
        # apply-journal.json manually.
        raise ApplyFailure.new(
          "journal_backup_unavailable",
          "interrupted apply backup is missing or damaged; journal retained, " \
          "check the source files and restore the backup or remove apply-journal.json manually"
        )
      end
      atomic_write(@rules_path, texts[0])
      atomic_write(@filters_path, texts[1])
      reload_and_verify_or_retain_journal(allow_unreachable: true)
      clear_journal
      safe_prune_backups(keep_path: backup_path)
      { "outcome" => "rolled_back", "backup_path" => backup_path }
    end

    # Journal recovery is only done when OpenClash demonstrably runs
    # the restored/validated pair. A failed reload or a
    # reachable-but-unhealthy controller retains the journal so
    # recovery is retried (published terminally with the manual
    # instruction) instead of clearing the only record of a
    # possibly mixed configuration. With allow_unreachable, a
    # controller that does not answer at all (core down/disabled)
    # does not lock recovery forever once the live pair is the
    # before pair or a fully validated external pair: nothing is
    # running the candidate pair in that case.
    def reload_and_verify_or_retain_journal(allow_unreachable: false)
      if run_reload_safely
        return if @controller_was_reachable == false

        state = controller_health_state
        return if state == :healthy
        return if allow_unreachable && state == :unreachable
      elsif allow_unreachable && !controller_reachable?
        return
      end

      raise ApplyFailure.new(
        "journal_recovery_failed",
        "interrupted apply could not be recovered: OpenClash reload or " \
        "health check failed; journal retained, check OpenClash and the " \
        "source files or remove apply-journal.json manually"
      )
    end

    def managed_backup_path?(path)
      return false if path.empty?

      base = File.expand_path(@backup_dir)
      expanded = File.expand_path(path)
      expanded.start_with?("#{base}/") &&
        File.basename(expanded).start_with?("rules-studio-")
    rescue StandardError
      false
    end

    def discard_applied_draft(candidate)
      if candidate.key?("draft_revision")
        begin
          @draft_store.discard(candidate["draft_revision"])
        rescue Conflict
          # A newer draft was saved during apply; keep it.
          nil
        end
      else
        @draft_store.discard
      end
    end

    def success_result(backup_path, warnings = [])
      result = {
        "state" => "success",
        "backup_path" => backup_path
      }
      all_warnings = ([@controller_warning] + Array(warnings)).compact.uniq
      result["warning"] = all_warnings.join("; ") unless all_warnings.empty?
      result
    end

    # The candidate is already live and the journal cleared; a
    # failure after that point is success + warning, never a
    # failed apply (which would invite a retry/rollback of a
    # configuration that is already running).
    def committed_success_result(backup_path, error)
      warning = "apply committed but a post-apply step failed " \
                "(#{error.code}: #{Redactor.text(error.message)})"
      begin
        update_status(
          "success", backup_path: backup_path, warning: warning
        )
      rescue StandardError
        nil
      end
      success_result(backup_path, [warning])
    end

    def failed_result(code, message, backup_path = nil)
      update_failure_status(code, message, backup_path: backup_path)
      {
        "state" => "failed",
        "code" => code,
        "message" => Redactor.text(message),
        "backup_path" => backup_path,
        "journal_pending" => journal_pending?
      }
    end
  end
end
