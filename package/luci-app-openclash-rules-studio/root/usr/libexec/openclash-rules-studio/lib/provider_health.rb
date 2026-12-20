require_relative "runtime"

module OpenclashRulesStudio
  # Local freshness report for rule providers: when the provider's
  # cached file was last written (mtime), how many payload entries it
  # holds, and whether it is stale relative to its refresh interval.
  # No network: an http provider that Mihomo has never downloaded (or
  # whose cache was deleted) simply has no local file.
  #
  # Shape, one row per provider, in input order:
  #   {name:, updated_at:, entries:, stale:, interval:, truncated:}
  #   updated_at  ISO 8601 UTC String, or nil when there is no usable
  #               local file (missing, disallowed path, symlink escape)
  #   entries     payload entry count, capped at MAX_ENTRIES, or nil
  #               when unknown (no file, mrs binary format, or the
  #               scan budget ran out before this provider)
  #   stale       true when there is no local file, or when the file
  #               is older than 2 * interval; false when no positive
  #               interval is configured and a file exists
  #   interval    configured refresh interval in seconds (Integer),
  #               or nil when missing/invalid/non-positive
  #   truncated   true when the entry scan stopped early (per-file
  #               byte cap, total byte budget, over-long line, or
  #               the entry cap), so entries is a lower bound (or
  #               nil when nothing could be scanned)
  #
  # Work bounds: one report reads at most MAX_TOTAL_BYTES across
  # all providers (inline payload bytes count against the same
  # budget) and at most MAX_BYTES per file, reading in chunks with
  # each retained line capped at MAX_LINE_BYTES -- a draft with
  # 10k providers or a provider file that is one huge line cannot
  # multiply the per-file cap into unbounded reads or memory.
  #
  # Path resolution mirrors RuleTester/ProviderTester: home_dir is
  # the Mihomo home directory (/etc/openclash on the router, where
  # the core runs with -d /etc/openclash), NOT the directory holding
  # the runtime config file (which may be /etc/openclash/config/).
  # A configured path under /etc/openclash/ or ./ is mapped onto
  # home_dir, other absolute paths are rejected, relative paths
  # resolve under home_dir, and with no configured path the file is
  # probed as rule_provider/<name>.<ext> under home_dir. The file's
  # real path must stay inside the directory it was configured
  # under, anchored at realpath(home_dir) without resolving symlinks
  # in the relative part, so a symlinked provider directory cannot
  # bless an escape.
  module ProviderHealth
    module_function

    # Same per-file bounds RuleTester applies to provider files,
    # plus the report-wide bounds described above. The keyword
    # overrides exist so tests can exercise the caps without
    # writing tens of megabytes; production callers use defaults.
    MAX_ENTRIES = 200_000
    MAX_BYTES = 16 * 1024 * 1024
    MAX_TOTAL_BYTES = 32 * 1024 * 1024
    MAX_LINE_BYTES = 1024 * 1024
    READ_CHUNK_BYTES = 64 * 1024
    PROVIDER_EXTENSIONS = %w[.yaml .yml .list .txt .mrs].freeze
    OPENCLASH_PREFIX = "/etc/openclash/"

    def report(providers, home_dir, now: Time.now,
               max_total_bytes: MAX_TOTAL_BYTES,
               max_line_bytes: MAX_LINE_BYTES)
      return [] unless providers.is_a?(Array)

      now = coerce_time(now) || Time.now
      budget = {remaining: [max_total_bytes.to_i, 0].max}
      line_cap = [max_line_bytes.to_i, 1].max
      providers.filter_map do |provider|
        next unless provider.is_a?(Hash)

        row(provider, home_dir.to_s, now, budget, line_cap)
      end
    end

    def row(provider, home_dir, now, budget, line_cap)
      interval = parse_interval(field(provider, "interval"))
      result = {
        name: field(provider, "name").to_s,
        updated_at: nil,
        entries: nil,
        stale: true,
        interval: interval,
        truncated: false
      }

      if field(provider, "type").to_s == "inline"
        entries, truncated =
          count_inline_entries(field(provider, "payload"), budget, line_cap)
        result[:entries] = entries
        result[:truncated] = truncated
        result[:stale] = false
        return result
      end

      real_path = resolve_file(provider, home_dir)
      return result unless real_path

      mtime = File.mtime(real_path)
      result[:updated_at] = mtime.getutc.iso8601
      entries, truncated =
        count_file_entries(real_path, provider, budget, line_cap)
      result[:entries] = entries
      result[:truncated] = truncated
      result[:stale] = !interval.nil? && (now - mtime) > 2 * interval
      result
    rescue StandardError
      # One unreadable provider must not sink the whole report.
      result || {name: "", updated_at: nil, entries: nil, stale: true,
                 interval: nil, truncated: false}
    end

    # Absolute real path of the provider's local file, or nil when it
    # does not exist or is not allowed. Mirrors
    # RuleTester#resolve_provider_path + its realpath containment.
    def resolve_file(provider, home_dir)
      return nil if home_dir.empty?

      candidate, allowed_dir = resolve_candidate(provider, home_dir)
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
    def resolve_candidate(provider, home_dir)
      root = File.expand_path(home_dir)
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

    # Chunked line reader with hard bounds: reads at most
    # byte_limit bytes from the file (in READ_CHUNK_BYTES chunks)
    # and retains at most max_line_bytes of any single line,
    # discarding the excess of an over-long line up to its
    # newline. File#each_line would happily load a multi-gigabyte
    # single-line provider file into memory; this never holds
    # more than one chunk plus one capped line.
    class BoundedLineReader
      attr_reader :bytes_read

      def initialize(file, byte_limit, max_line_bytes)
        @file = file
        @remaining = byte_limit
        @max_line_bytes = max_line_bytes
        @buffer = "".b
        @eof = false
        @limit_hit = false
        @bytes_read = 0
      end

      # True when reading stopped because byte_limit ran out (the
      # caller compares against the file size: a file exactly
      # byte_limit long is complete, not truncated).
      def limit_hit?
        @limit_hit
      end

      # Logical file offset of the next unconsumed byte.
      def position
        @bytes_read - @buffer.bytesize
      end

      # [line, line_truncated] or nil at end of input. Lines keep
      # their trailing newline when present, like each_line.
      def next_line
        line = "".b
        truncated = false
        loop do
          if (newline = @buffer.index("\n"))
            segment = @buffer.slice!(0, newline + 1)
            truncated = append_capped(line, segment) || truncated
            return [line, truncated]
          end
          unless @buffer.empty?
            segment = @buffer
            @buffer = "".b
            truncated = append_capped(line, segment) || truncated
          end
          if @eof
            return nil if line.empty? && !truncated

            return [line, truncated]
          end
          fill
        end
      end

      private

      # Appends as much of segment as fits the line cap; true when
      # part of the line had to be discarded.
      def append_capped(line, segment)
        room = @max_line_bytes - line.bytesize
        return true if room <= 0

        if segment.bytesize > room
          line << segment.byteslice(0, room)
          true
        else
          line << segment
          false
        end
      end

      def fill
        if @remaining <= 0
          @limit_hit = true
          @eof = true
          return
        end
        chunk = @file.read([READ_CHUNK_BYTES, @remaining].min)
        if chunk.nil? || chunk.empty?
          @eof = true
        else
          @bytes_read += chunk.bytesize
          @remaining -= chunk.bytesize
          @buffer << chunk
        end
      end
    end

    # [payload entry count, truncated]. The count is capped at
    # MAX_ENTRIES (a capped value means "at least this many") and
    # is nil for mrs binary files, whose entries cannot be counted
    # locally, and when the report byte budget is already spent.
    # Reads at most min(MAX_BYTES, remaining budget) bytes and
    # charges the bytes actually read against the budget.
    def count_file_entries(real_path, provider, budget, line_cap)
      format = provider_format(provider)
      return [nil, false] if format == "mrs"
      return [nil, false] unless %w[yaml text].include?(format)

      limit = [MAX_BYTES, budget[:remaining]].min
      return [nil, true] if limit <= 0

      file_size =
        begin
          File.size(real_path)
        rescue StandardError
          nil
        end
      count = 0
      truncated = false
      in_payload = format == "text"
      flow_buffer = nil
      reader = nil
      begin
        File.open(real_path, "rb") do |file|
          reader = BoundedLineReader.new(file, limit, line_cap)
          while (item = reader.next_line)
            line, line_truncated = item
            truncated ||= line_truncated
            if flow_buffer
              if flow_buffer.bytesize + line.bytesize > line_cap
                # Flow payload longer than the line cap: count the
                # retained prefix as a lower bound.
                room = line_cap - flow_buffer.bytesize
                flow_buffer << line.byteslice(0, room) if room.positive?
                return [flow_entry_count(flow_inner(flow_buffer)), true]
              end
              flow_buffer << line
              if line.include?("]")
                return [flow_entry_count(flow_inner(flow_buffer)),
                        truncated]
              end
              next
            end
            if format == "yaml" && !in_payload
              # Flow-style payload: payload: [a, b], possibly wrapped
              # over several lines.
              flow = line.match(/\A["']?payload["']?\s*:\s*\[(.*)\]\s*(?:#.*)?\s*\z/)
              return [flow_entry_count(flow[1]), truncated] if flow

              if line.match?(/\A["']?payload["']?\s*:\s*\[/)
                flow_buffer = line.dup
                next
              end
              in_payload = line.match?(/\A["']?payload["']?\s*:/)
              next
            end
            # A dedented top-level key ends the yaml payload list;
            # the rest of the file is not entries, so stopping here
            # is complete, not truncated.
            break if format == "yaml" && line.match?(/\A[^\s#-]/)

            count += 1 if entry_line?(line, format)
            if count >= MAX_ENTRIES
              truncated ||=
                file_size.nil? || reader.position < file_size
              break
            end
          end
        end
      ensure
        # Charge actual disk reads even on the early flow returns.
        budget[:remaining] -= reader.bytes_read if reader
      end
      if flow_buffer
        # Input ended (or the budget did) inside a flow payload:
        # count the retained prefix as a lower bound.
        return [flow_entry_count(flow_inner(flow_buffer)), true]
      end
      if reader&.limit_hit? && (file_size.nil? || reader.bytes_read < file_size)
        truncated = true
      end
      [count, truncated]
    rescue StandardError
      [nil, false]
    end

    # Inner text of a (possibly truncated) flow payload buffer:
    # everything after the first "[", up to the closing "]" when
    # one was retained.
    def flow_inner(buffer)
      inner = buffer.sub(/\A[^\[]*\[/m, "")
      closing = inner.index("]")
      closing ? inner.byteslice(0, closing) : inner
    end

    def entry_line?(line, format)
      stripped = line.strip
      return false if stripped.empty? || stripped.start_with?("#")
      # "- # comment" is a comment after the dash, not an entry.
      return stripped.match?(/\A-\s+(?!#)\S/) if format == "yaml"

      true
    end

    # Entries inside a flow-style payload: [a, b]. Quoted items are
    # counted as quoted strings (a classical entry such as
    # "DOMAIN-SUFFIX,example.com" contains a comma); unquoted items
    # split on commas. Capped like the block form.
    def flow_entry_count(inner)
      quoted = inner.scan(/"([^"]*)"|'([^']*)'/)
      count =
        if quoted.empty?
          inner.split(",", -1).count { |item| !item.strip.empty? }
        else
          quoted.count { |pair| pair.compact.first.to_s.strip != "" }
        end
      count.clamp(0, MAX_ENTRIES)
    end

    # [entry count, truncated] for an inline provider payload,
    # charged against the same report byte budget as file reads so
    # thousands of inline providers cannot bypass it. Only the
    # first line_cap bytes of an entry are examined (enough to tell
    # blank/comment from a real entry); an entry that is all
    # whitespace within the cap but longer is not counted and marks
    # the scan truncated. entries is nil when the budget ran out
    # before anything could be scanned.
    def count_inline_entries(payload, budget, line_cap)
      entries = Array(payload)
      return [0, false] if entries.empty?
      return [nil, true] if budget[:remaining] <= 0

      count = 0
      truncated = false
      scanned = false
      entries.each_with_index do |entry, index|
        text = entry.to_s
        cost = text.bytesize + 1
        if cost > budget[:remaining]
          # Partial scan of this entry with what budget is left,
          # mirroring a file read cut short: count it when the
          # retained head already proves it is a real entry.
          head = text.byteslice(0, [line_cap, budget[:remaining]].min)
                     .to_s.b.strip
          count += 1 if !head.empty? && !head.start_with?("#")
          budget[:remaining] = 0
          return [count, true]
        end
        budget[:remaining] -= cost
        scanned = true
        # .b: the cap may cut a multibyte character in half.
        head = text.byteslice(0, line_cap).to_s.b.strip
        if head.empty? && text.bytesize > line_cap
          truncated = true
        elsif !head.empty? && !head.start_with?("#")
          count += 1
        end
        if count >= MAX_ENTRIES
          truncated ||= index < entries.length - 1
          break
        end
      end
      [scanned ? count : nil, truncated]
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
