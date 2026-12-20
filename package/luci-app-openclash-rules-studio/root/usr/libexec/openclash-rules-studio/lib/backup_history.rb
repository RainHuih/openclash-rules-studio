require_relative "runtime"

module OpenclashRulesStudio
  # Read-only view over the backups ApplyManager.create_backup writes:
  #
  #   <backup_root>/rules-studio-<YYYYMMDDTHHMMSS>-<8 hex>/
  #     openclash_custom_rules.list
  #     openclash_custom_fake_filter.list
  #     metadata.json          (created_at, before_digest, ...)
  #
  # list returns newest first, mirroring ApplyManager's prune ordering
  # (name timestamp, then mtime, then name) so "newest" here is the
  # same backup retention considers newest, even after a clock
  # rollback. Listing is metadata-only: payload size/mtime come
  # from lstat and sha256 is the pair digest ApplyManager recorded
  # as metadata before_digest (SHA256(rules_text + "\0" +
  # filters_text)) when present, else nil. Listing must not read
  # and hash every payload pair -- up to MAX_SCANNED candidates at
  # up to ~20 MiB each made the backups page do unbounded I/O.
  # The pair is read and hashed lazily, when one backup is
  # actually diffed or restored (read + the caller's digest
  # check). size is the two payload files' total bytes (metadata
  # excluded).
  #
  # Nothing here follows symlinks: the root, each backup directory
  # and each payload/metadata file must be the real thing per lstat,
  # and payload files are re-checked by device/inode after opening,
  # so a symlink planted in the backup dir can never make list/read
  # disclose (or a later restore write back) a file outside it.
  # Incomplete or oversized pairs are not listed; read additionally
  # refuses non-UTF-8 pairs, which listing no longer inspects.
  module BackupHistory
    # Exactly the directory name create_backup generates
    # (UTC stamp + SecureRandom.hex(4)). Anything else -- including
    # ids containing "/" or ".." -- is not a backup id, full stop;
    # the pattern is the path-traversal defence, there is no
    # sanitise-and-continue path.
    ID_PATTERN = /\Arules-studio-\d{8}T\d{6}-[0-9a-f]{8}\z/
    RULES_FILE = "openclash_custom_rules.list"
    FILTERS_FILE = "openclash_custom_fake_filter.list"
    METADATA_FILE = "metadata.json"

    # Same caps FileEditor applies to the live pair, so a listed
    # backup is always a pair the editor could load again.
    MAX_RULES_BYTES = 16 * 1024 * 1024
    MAX_FILTERS_BYTES = 4 * 1024 * 1024
    MAX_METADATA_BYTES = 64 * 1024

    # Retention keeps 10; list a little headroom beyond that, but
    # bound the scan so a backup dir stuffed with planted
    # rules-studio-* names cannot make listing stat unboundedly.
    MAX_LISTED = 50
    MAX_SCANNED = 500

    module_function

    # [{ "id" =>, "time" => iso8601 UTC, "size" => Integer,
    #    "sha256" => hex or nil }] newest first; [] when the root
    # is missing, not a real directory, or holds no usable backup.
    # sha256 is nil when metadata carries no valid before_digest;
    # it is never computed by reading the payload here.
    def list(backup_root)
      return [] unless real_directory?(backup_root)

      names = begin
        Dir.children(backup_root)
      rescue StandardError
        return []
      end
      candidates = names.select { |name| ID_PATTERN.match?(name) }
      # Newest-name-first before the scan cap, so the cap drops the
      # oldest candidates, never the newest backups.
      candidates.sort!.reverse!
      entries = []
      candidates.first(MAX_SCANNED).each do |id|
        break if entries.length >= MAX_LISTED

        entry = describe(backup_root, id)
        entries << entry if entry
      end
      entries.sort_by { |entry| entry[:sort_key] }.reverse
             .map { |entry| entry[:public] }
    end

    # { "rules_text" =>, "filters_text" => } or nil when the id is
    # not a valid backup id or the pair is missing, symlinked,
    # oversized or not valid UTF-8.
    def read(backup_root, id)
      texts = read_pair(backup_root, id)
      return nil unless texts

      { "rules_text" => texts[0], "filters_text" => texts[1] }
    end

    def valid_id?(id)
      id.is_a?(String) && ID_PATTERN.match?(id)
    end

    # Parsed metadata.json Hash, or nil when the id/root is
    # invalid or the file is missing, symlinked, oversized or not
    # a JSON object. Restore uses this to verify before_digest
    # against the pair it is about to write.
    def metadata(backup_root, id)
      return nil unless valid_id?(id)
      return nil unless real_directory?(backup_root)

      directory = File.join(backup_root, id)
      return nil unless real_directory?(directory)

      read_metadata(directory)
    end

    # --- internals -------------------------------------------------

    # Metadata-only description for list: lstat both payloads
    # (regular file, within the size caps) and read only the
    # small metadata file. Payload bytes are never read here.
    def describe(backup_root, id)
      directory = File.join(backup_root, id)
      return nil unless real_directory?(directory)

      rules_stat = payload_stat(File.join(directory, RULES_FILE),
                                MAX_RULES_BYTES)
      return nil unless rules_stat

      filters_stat = payload_stat(File.join(directory, FILTERS_FILE),
                                  MAX_FILTERS_BYTES)
      return nil unless filters_stat

      mtime = begin
        File.lstat(directory).mtime
      rescue StandardError
        Time.at(0)
      end
      stamp = id[/\Arules-studio-(\d{8}T\d{6})-/, 1] || ""
      metadata = read_metadata(directory)
      digest = metadata && metadata["before_digest"]
      {
        sort_key: [stamp, mtime, id],
        public: {
          "id" => id,
          "time" => backup_time(metadata, stamp, mtime),
          "size" => rules_stat.size + filters_stat.size,
          "sha256" => digest.is_a?(String) &&
                      digest.match?(/\A[0-9a-f]{64}\z/) ? digest : nil
        }
      }
    end

    # lstat of a payload file when it is a regular file (never a
    # symlink) within its size cap, else nil.
    def payload_stat(path, max_bytes)
      stat = File.lstat(path)
      stat if stat.file? && stat.size <= max_bytes
    rescue StandardError
      nil
    end

    # Parsed metadata Hash or nil. A symlinked, oversized or
    # malformed metadata file is ignored, never followed, and
    # never makes the pair itself unlistable.
    def read_metadata(directory)
      raw = read_regular_file(
        File.join(directory, METADATA_FILE), MAX_METADATA_BYTES
      )
      return nil unless raw

      parsed = JSON.parse(raw)
      parsed.is_a?(Hash) ? parsed : nil
    rescue StandardError
      nil
    end

    # metadata created_at when present and parseable; else the
    # UTC stamp baked into the id; else directory mtime.
    def backup_time(metadata, stamp, mtime)
      created_at = metadata && metadata["created_at"]
      if created_at
        begin
          return Time.parse(created_at.to_s).utc.iso8601
        rescue StandardError
          nil # fall through to stamp/mtime
        end
      end
      begin
        Time.utc(
          stamp[0, 4].to_i, stamp[4, 2].to_i, stamp[6, 2].to_i,
          stamp[9, 2].to_i, stamp[11, 2].to_i, stamp[13, 2].to_i
        ).iso8601
      rescue StandardError
        mtime.utc.iso8601
      end
    end

    # [rules_text, filters_text] as UTF-8 strings, or nil.
    def read_pair(backup_root, id)
      return nil unless valid_id?(id)
      return nil unless real_directory?(backup_root)

      directory = File.join(backup_root, id)
      return nil unless real_directory?(directory)

      rules = read_regular_file(
        File.join(directory, RULES_FILE), MAX_RULES_BYTES
      )
      return nil unless rules

      filters = read_regular_file(
        File.join(directory, FILTERS_FILE), MAX_FILTERS_BYTES
      )
      return nil unless filters

      [rules, filters].map do |text|
        utf8 = text.dup.force_encoding(Encoding::UTF_8)
        return nil unless utf8.valid_encoding?

        utf8
      end
    end

    # Bytes of a regular file (lstat: never a symlink), capped, or
    # nil. The opened fd must still be the file lstat saw
    # (device/inode), so swapping in a symlink between the check
    # and the open cannot redirect the read.
    def read_regular_file(path, max_bytes)
      stat = File.lstat(path)
      return nil unless stat.file? && stat.size <= max_bytes

      flags = File::RDONLY
      flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
      File.open(path, flags) do |file|
        opened = file.stat
        return nil unless opened.file? &&
                          opened.dev == stat.dev &&
                          opened.ino == stat.ino

        content = file.read(max_bytes + 1) || ""
        return nil if content.bytesize > max_bytes

        content
      end
    rescue StandardError
      nil
    end

    def real_directory?(path)
      return false unless path.is_a?(String) && !path.empty?

      File.lstat(path).directory?
    rescue StandardError
      false
    end
  end
end
