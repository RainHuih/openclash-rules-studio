require_relative "runtime"

module OpenclashRulesStudio
  class Conflict < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  class DraftStore
    def initialize(state_dir)
      @state_dir = state_dir
      @draft_path = File.join(state_dir, "draft.json")
    end

    def save(payload, base_digest, expected_revision = nil)
      with_lock do
        save_locked(payload, base_digest, expected_revision)
      end
    end

    private def save_locked(payload, base_digest, expected_revision)
      current = read

      if current && expected_revision.to_s != current["revision"].to_s
        raise Conflict.new("draft_revision", "draft revision is stale")
      end
      if !current && !expected_revision.nil?
        raise Conflict.new("draft_revision", "draft does not exist")
      end

      now = Time.now.to_i
      draft = {
        # Opaque unique revision: a numeric counter resets to 1 after
        # discard+recreate, so an apply finishing late could discard a
        # brand-new draft that happens to carry the same revision (ABA).
        "revision" => SecureRandom.hex(16),
        "base_digest" => base_digest.to_s,
        "created_at" => current ? current["created_at"] : now,
        "updated_at" => now,
        "rules" => payload.fetch("rules", []),
        "providers" => payload.fetch("providers", []),
        "fake_ip_filters" => payload.fetch("fake_ip_filters", []),
        "unmanaged" => payload.fetch("unmanaged", {}),
        "state" => "draft"
      }

      atomic_write(draft)
      draft
    end

    # A draft file that is not a JSON object (array/string/number
    # from a torn or foreign write) used to raise TypeError in
    # every caller indexing it as a Hash, locking out state/save/
    # discard. Quarantine it (preserved aside for manual recovery)
    # and self-heal as "no draft"; corrupt JSON gets the same
    # treatment instead of wedging save until an explicit discard.
    def read
      return nil unless File.exist?(@draft_path)

      stat = File.lstat(@draft_path)
      return quarantine_draft(stat, nil) unless stat.file?

      raw = File.read(@draft_path)
      parsed = JSON.parse(raw)
      return parsed if parsed.is_a?(Hash)

      quarantine_draft(stat, raw)
    rescue JSON::ParserError
      quarantine_draft(stat, raw)
    rescue Errno::ENOENT
      nil
    end

    # Renames the unusable draft aside and returns nil. Only
    # quarantines when the file is still exactly the one we read
    # (same inode/size/mtime and bytes), so a concurrent save's
    # fresh draft is never renamed away. If quarantine is
    # impossible, raise invalid_draft explicitly (discard can
    # still delete it) rather than returning a non-Hash.
    def quarantine_draft(stat, raw)
      if stat
        current = File.lstat(@draft_path)
        unless current.dev == stat.dev && current.ino == stat.ino &&
               current.size == stat.size && current.mtime == stat.mtime &&
               (raw.nil? || File.read(@draft_path) == raw)
          # Changed under us: re-read whatever is there now.
          return read
        end
      end
      stamp = Time.now.utc.strftime("%Y%m%dT%H%M%S")
      aside = "#{@draft_path}.corrupt-#{stamp}-#{SecureRandom.hex(4)}"
      File.rename(@draft_path, aside)
      begin
        File.chmod(0600, aside)
      rescue StandardError
        nil
      end
      fsync_dir(@state_dir)
      nil
    rescue Conflict
      raise
    rescue StandardError => error
      raise Conflict.new("invalid_draft", error.class.name)
    end

    # discard() with no argument is the internal force form (apply success
    # path passes the applied revision explicitly). Passing a revision --
    # including nil, meaning "no draft expected" -- verifies it first so a
    # stale tab cannot delete a newer draft.
    FORCE = Object.new.freeze

    def discard(expected_revision = FORCE)
      with_lock do
        unless expected_revision.equal?(FORCE)
          begin
            current = read
          rescue Conflict => error
            # A corrupt draft.json can never be read, saved over or
            # revision-checked; explicit discard is the self-heal
            # path, so delete it instead of wedging the editor.
            raise unless error.code == "invalid_draft"

            current = nil
          end
          if current && (expected_revision.nil? || expected_revision.to_s != current["revision"].to_s)
            raise Conflict.new("draft_revision", "draft revision is stale")
          end
        end
        begin
          File.unlink(@draft_path)
        rescue Errno::ENOENT
          nil
        end
        fsync_dir(@state_dir)
      end
      true
    end

    def check_base(current_digest)
      draft = read
      raise Conflict.new("no_draft", "draft does not exist") unless draft
      return true if draft["base_digest"] == current_digest.to_s

      raise Conflict.new("stale_draft", "source files changed after the draft was created")
    end

    private

    # Serializes the read-check-write revision CAS across processes/tabs.
    def with_lock
      FileUtils.mkdir_p(@state_dir, mode: 0700)
      # Tighten a pre-existing directory too; mkdir_p's mode only
      # applies to directories it creates.
      begin
        File.chmod(0700, @state_dir)
      rescue StandardError
        nil
      end
      lock_path = File.join(@state_dir, "draft.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0600) do |lock|
        lock.flock(File::LOCK_EX)
        sweep_orphan_temps
        yield
      end
    end

    # Abandoned atomic-write temps hold draft secrets; sweep the
    # clearly-old ones under the draft lock (regular files only,
    # never following symlinks). ApplyManager sweeps the whole
    # state dir too; this covers save/discard-only flows.
    ORPHAN_TEMP_MAX_AGE = 60 * 60

    def sweep_orphan_temps(now = Time.now)
      cutoff = now - ORPHAN_TEMP_MAX_AGE
      Dir.children(@state_dir).each do |name|
        next unless name.start_with?("draft.json.tmp.")

        path = File.join(@state_dir, name)
        begin
          stat = File.lstat(path)
          File.unlink(path) if stat.file? && stat.mtime < cutoff
        rescue StandardError
          nil
        end
      end
    rescue StandardError
      nil
    end

    def fsync_dir(path)
      File.open(path, File::RDONLY) { |dir| dir.fsync }
    rescue StandardError
      nil
    end

    def atomic_write(draft)
      temp_path = "#{@draft_path}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}"
      File.open(temp_path, File::WRONLY | File::CREAT | File::EXCL, 0600) do |file|
        file.binmode
        file.write(JSON.pretty_generate(draft))
        file.write("\n")
        file.flush
        file.fsync
      end
      File.rename(temp_path, @draft_path)
      File.chmod(0600, @draft_path)
      fsync_dir(@state_dir)
    ensure
      FileUtils.rm_f(temp_path) if temp_path
    end
  end
end
