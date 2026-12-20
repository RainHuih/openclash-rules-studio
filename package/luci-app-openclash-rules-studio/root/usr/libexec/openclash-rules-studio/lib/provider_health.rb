require "time"

module OpenclashRulesStudio
  # Local freshness report for rule providers: when the provider's
  # cached file was last written (mtime), how many payload entries it
  # holds, and whether it is stale relative to its refresh interval.
  # No network: an http provider that Mihomo has never downloaded (or
  # whose cache was deleted) simply has no local file.
  #
  # Shape, one row per provider, in input order:
  #   {name:, updated_at:, entries:, stale:, interval:}
  #   updated_at  ISO 8601 UTC String, or nil when there is no usable
  #               local file (missing, disallowed path, symlink escape)
  #   entries     payload entry count, capped at MAX_ENTRIES, or nil
  #               when unknown (no file, or mrs binary format)
  #   stale       true when there is no local file, or when the file
  #               is older than 2 * interval; false when no positive
  #               interval is configured and a file exists
  #   interval    configured refresh interval in seconds (Integer),
  #               or nil when missing/invalid/non-positive
  #
  # Path resolution mirrors RuleTester: a configured path under
  # /etc/openclash/ or ./ is mapped onto config_dir, other absolute
  # paths are rejected, relative paths resolve under config_dir, and
  # with no configured path the file is probed as
  # rule_provider/<name>.<ext>. The file's real path must stay inside
  # the directory it was configured under, anchored at
  # realpath(config_dir) without resolving symlinks in the relative
  # part, so a symlinked provider directory cannot bless an escape.
  module ProviderHealth
    module_function

    # Same bounds RuleTester applies to provider files.
    MAX_ENTRIES = 200_000
    MAX_BYTES = 16 * 1024 * 1024
    PROVIDER_EXTENSIONS = %w[.yaml .yml .list .txt .mrs].freeze
    OPENCLASH_PREFIX = "/etc/openclash/"

    def report(providers, config_dir, now: Time.now)
      return [] unless providers.is_a?(Array)

      now = coerce_time(now) || Time.now
      providers.filter_map do |provider|
        next unless provider.is_a?(Hash)

        row(provider, config_dir.to_s, now)
      end
    end

    def row(provider, config_dir, now)
      interval = parse_interval(field(provider, "interval"))
      result = {
        name: field(provider, "name").to_s,
        updated_at: nil,
        entries: nil,
        stale: true,
        interval: interval
      }

      if field(provider, "type").to_s == "inline"
        payload = field(provider, "payload")
        result[:entries] = count_entries(Array(payload).map(&:to_s))
        result[:stale] = false
        return result
      end

      real_path = resolve_file(provider, config_dir)
      return result unless real_path

      mtime = File.mtime(real_path)
      result[:updated_at] = mtime.getutc.iso8601
      result[:entries] = count_file_entries(real_path, provider)
      result[:stale] = !interval.nil? && (now - mtime) > 2 * interval
      result
    rescue StandardError
      # One unreadable provider must not sink the whole report.
      result || {name: "", updated_at: nil, entries: nil, stale: true,
                 interval: nil}
    end

    # Absolute real path of the provider's local file, or nil when it
    # does not exist or is not allowed. Mirrors
    # RuleTester#resolve_provider_path + its realpath containment.
    def resolve_file(provider, config_dir)
      return nil if config_dir.empty?

      candidate, allowed_dir = resolve_candidate(provider, config_dir)
      return nil unless candidate

      real_path = File.realpath(candidate)
      prefix = allowed_dir.end_with?("/") ? allowed_dir : "#{allowed_dir}/"
      return nil unless real_path.start_with?(prefix)
      return nil unless File.file?(real_path)

      real_path
    rescue StandardError
      nil
    end

    # [candidate_path, allowed_dir] or [nil, nil].
    def resolve_candidate(provider, config_dir)
      root = File.expand_path(config_dir)
      configured = field(provider, "path").to_s.strip
      if configured.empty?
        name = field(provider, "name").to_s
        if name.empty? || name.include?("/") || name.include?("\\") ||
           name.include?("..")
          return [nil, nil]
        end

        dir = File.join(root, "rule_provider")
        extensions =
          provider_format(provider) == "mrs" ? [".mrs"] : PROVIDER_EXTENSIONS
        found = extensions.map { |ext| File.join(dir, "#{name}#{ext}") }
                          .find { |path| File.exist?(path) }
        return [nil, nil] unless found

        return [found, anchored_dir(root, "rule_provider")]
      end

      relative =
        if configured.start_with?(OPENCLASH_PREFIX)
          configured.delete_prefix(OPENCLASH_PREFIX)
        elsif configured.start_with?("./")
          configured.delete_prefix("./")
        elsif configured.start_with?("/")
          return [nil, nil]
        else
          configured
        end
      candidate = File.expand_path(File.join(root, relative))
      return [nil, nil] unless candidate.start_with?("#{root}/")

      candidate_dir = File.dirname(candidate)
      relative_dir =
        candidate_dir == root ? "." : candidate_dir[(root.length + 1)..-1]
      [candidate, anchored_dir(root, relative_dir)]
    end

    def anchored_dir(root, relative_dir)
      real_root =
        begin
          File.realpath(root)
        rescue StandardError
          File.expand_path(root)
        end
      return real_root if relative_dir.nil? || relative_dir.empty? ||
                          relative_dir == "."

      File.join(real_root, relative_dir)
    end

    def provider_format(provider)
      format = field(provider, "format").to_s.strip.downcase
      return format unless format.empty?

      ext = File.extname(field(provider, "path").to_s).downcase
      return "mrs" if ext == ".mrs"
      return "text" if %w[.list .txt].include?(ext)

      "yaml"
    end

    # Payload entry count, capped at MAX_ENTRIES (a capped value
    # means "at least this many"). nil for mrs binary files, whose
    # entries cannot be counted locally. Reads at most MAX_BYTES.
    def count_file_entries(real_path, provider)
      format = provider_format(provider)
      return nil if format == "mrs"
      return nil unless %w[yaml text].include?(format)

      count = 0
      bytes_read = 0
      in_payload = format == "text"
      File.open(real_path, "rb") do |file|
        file.each_line do |line|
          bytes_read += line.bytesize
          break if bytes_read > MAX_BYTES

          if format == "yaml" && !in_payload
            in_payload = line.match?(/\Apayload\s*:/)
            next
          end
          # A dedented top-level key ends the yaml payload list.
          break if format == "yaml" && line.match?(/\A[^\s#-]/)

          count += 1 if entry_line?(line, format)
          break if count >= MAX_ENTRIES
        end
      end
      count
    rescue StandardError
      nil
    end

    def entry_line?(line, format)
      stripped = line.strip
      return false if stripped.empty? || stripped.start_with?("#")
      return stripped.match?(/\A-\s+\S/) if format == "yaml"

      true
    end

    def count_entries(entries)
      entries.count do |entry|
        stripped = entry.strip
        !stripped.empty? && !stripped.start_with?("#")
      end.clamp(0, MAX_ENTRIES)
    end

    def parse_interval(value)
      number = Integer(value)
      number.positive? ? number : nil
    rescue StandardError
      begin
        number = Float(value).to_i
        number.positive? ? number : nil
      rescue StandardError
        nil
      end
    end

    def coerce_time(value)
      return value if value.is_a?(Time)
      return Time.at(value) if value.is_a?(Numeric)

      nil
    end

    def field(hash, key)
      hash.key?(key) ? hash[key] : hash[key.to_sym]
    end
  end
end
