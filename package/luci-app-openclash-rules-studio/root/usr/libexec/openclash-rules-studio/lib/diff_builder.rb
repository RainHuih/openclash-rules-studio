require_relative "runtime"
require_relative "redactor"
require_relative "file_editor"

module OpenclashRulesStudio
  class DiffBuilder
    def build(before, after)
      before_rules = parse_rules(before["rules_text"].to_s)
      after_rules = parse_rules(after["rules_text"].to_s)
      rule_changes = compare_rules(before_rules, after_rules)

      before_filters = parse_filters(before["filters_text"].to_s)
      after_filters = parse_filters(after["filters_text"].to_s)
      filter_changes = compare_filters(before_filters, after_filters)

      provider_changes = compare_providers(
        parse_providers(before["rules_text"].to_s),
        parse_providers(after["rules_text"].to_s)
      )

      {
        "rules" => rule_changes,
        "filters" => filter_changes,
        "providers" => provider_changes,
        "identical" => provider_changes.empty? &&
                       before["rules_text"].to_s == after["rules_text"].to_s &&
                       before["filters_text"].to_s == after["filters_text"].to_s,
        "unified" => unified_diff(
          before["rules_text"].to_s,
          after["rules_text"].to_s
        )
      }
    end

    private

    # Only list items inside the top-level `rules:` section are
    # rules. Scanning every indented "- ..." line in the file also
    # harvested provider header values ("Authorization:\n  - Bearer
    # ..."), inline payload entries and other nested lists, and
    # reported them as rule changes -- a bare header secret has no
    # credential key context left for Redactor.text to mask, so it
    # leaked verbatim into the preview / backup-diff. The unified
    # diff still shows those sections, redacted as whole text with
    # their block context intact.
    def parse_rules(text)
      entries = []
      section = nil
      text.lines.each_with_index do |line, index|
        if (header = line.match(/\A([A-Za-z0-9_-]+|"[^"\n]+"|'[^'\n]+')\s*:(?:\s|\z)/))
          section = header[1].delete_prefix('"').delete_suffix('"')
                             .delete_prefix("'").delete_suffix("'")
          next
        end
        next unless section == "rules"

        match = line.match(/^\s*-\s+(.+?)\s*$/)
        next unless match

        value = match[1].sub(/\s+#.*$/, "")
        parts = value.split(",")
        entries << {
          "id" => Digest::SHA256.hexdigest(value)[0, 16],
          "value" => value,
          "type" => parts[0],
          "payload" => parts[1].to_s,
          "position" => entries.length,
          "index" => index
        }
      end
      entries
    end

    def parse_filters(text)
      entries = []
      text.lines.each_with_index do |line, index|
        value = line.strip
        next if value.empty? || value.start_with?("#")
        entries << { "id" => value, "value" => value, "index" => index }
      end
      entries
    end

    def compare_rules(before, after)
      before_by_id = before.each_with_object({}) { |entry, index| index[entry["id"]] = entry }
      after_by_id = after.each_with_object({}) { |entry, index| index[entry["id"]] = entry }
      changes = []

      before.each do |entry|
        next_entry = after_by_id[entry["id"]]
        next unless next_entry
        next if entry["position"] == next_entry["position"]

        changes << change("reordered", next_entry["position"], entry["value"], next_entry["value"])
      end

      unmatched_before = before.reject { |entry| after_by_id.key?(entry["id"]) }
      unmatched_after = after.reject { |entry| before_by_id.key?(entry["id"]) }

      # Modified-pairing is quadratic in unmatched rules. The budget
      # counts every examined pair (loop iteration), not only pairs
      # that pass the prefix/length filters: counting candidates
      # alone left the scan itself unbounded when nothing shared a
      # prefix (100k x 100k filter checks, budget never spent).
      # Levenshtein work is charged by payload-length product too,
      # so a few huge payloads cannot blow the budget either. Past
      # the budget, degrade to plain removed+added so Preview stays
      # responsive on huge rule sets.
      pairing_budget = 20_000
      after_by_type = unmatched_after.group_by { |entry| entry["type"] }
      paired_before = {}
      paired_after = {}
      unmatched_before.each do |old_entry|
        break if pairing_budget <= 0

        best_score = 0.5
        best_entry = nil
        Array(after_by_type[old_entry["type"]]).each do |entry|
          break if pairing_budget <= 0

          pairing_budget -= 1
          next if paired_after[entry.object_id]
          next unless common_prefix_length(old_entry["payload"], entry["payload"]) > 0
          # similarity >= 0.5 requires lengths within 2x
          next unless entry["payload"].length * 2 >= old_entry["payload"].length &&
                      old_entry["payload"].length * 2 >= entry["payload"].length

          pairing_budget -= (old_entry["payload"].length *
                             entry["payload"].length) / 1024
          score = similarity(old_entry["payload"], entry["payload"])
          if score >= 0.5 && (best_entry.nil? || score > best_score)
            best_score = score
            best_entry = entry
          end
        end
        next unless best_entry

        changes << change("modified", best_entry["position"], old_entry["value"], best_entry["value"])
        paired_before[old_entry.object_id] = true
        paired_after[best_entry.object_id] = true
      end

      unmatched_before.each do |entry|
        next if paired_before[entry.object_id]

        changes << change("removed", entry["position"], entry["value"], nil)
      end
      unmatched_after.each do |entry|
        next if paired_after[entry.object_id]

        changes << change("added", entry["position"], nil, entry["value"])
      end

      changes.sort_by { |item| [item.fetch("path")[/\d+/].to_i, item["kind"]] }
    end

    # Providers by name from the rule-providers mapping. A text the
    # YAML parser rejects (verbatim live file shapes) yields no
    # providers rather than failing the whole preview; the unified
    # diff still shows the raw change. FileEditor.load_yaml (AST
    # fidelity), not Psych defaults: Psych merges yes/on/true
    # provider keys into one boolean key, so the structured diff
    # silently dropped providers Mihomo sees as distinct names.
    def parse_providers(text)
      parsed = FileEditor.load_yaml(text)
      providers = parsed.is_a?(Hash) ? parsed["rule-providers"] : nil
      return {} unless providers.is_a?(Hash)

      providers.each_with_object({}) do |(name, data), result|
        result[name.to_s] = data
      end
    rescue StandardError
      {}
    end

    def compare_providers(before, after)
      changes = []
      (before.keys | after.keys).sort.each do |name|
        if !before.key?(name)
          changes << provider_change("added", name, nil, after[name])
        elsif !after.key?(name)
          changes << provider_change("removed", name, before[name], nil)
        elsif before[name] != after[name]
          changes << provider_change("modified", name, before[name], after[name])
        end
      end
      changes
    end

    def provider_change(kind, name, before, after)
      {
        "kind" => kind,
        "path" => "providers[#{name}]",
        "name" => name,
        "before" => before.nil? ? nil : provider_summary(name, before),
        "after" => after.nil? ? nil : provider_summary(name, after)
      }
    end

    # One-line provider description for the structured diff. URLs go
    # through the redactor (tokens in query/path must not leak), and
    # unknown extra fields are named but never valued, so header
    # secrets in extra cannot reach the preview either.
    def provider_summary(name, data)
      return Redactor.text("#{name}: #{data}") unless data.is_a?(Hash)

      parts = []
      %w[type behavior format url path interval proxy].each do |key|
        next unless data.key?(key) && !data[key].nil? && data[key].to_s != ""

        value = key == "url" ? Redactor.url(data[key].to_s) : data[key].to_s
        parts << "#{key}=#{value}"
      end
      if data["payload"].is_a?(Array)
        parts << "payload=#{data["payload"].length} entries"
      end
      extra_keys = data.keys.map(&:to_s) -
                   %w[type behavior format url path interval proxy payload]
      parts << "extra=#{extra_keys.sort.join(",")}" unless extra_keys.empty?
      Redactor.text("#{name}: #{parts.join(" ")}")
    end

    def compare_filters(before, after)
      # Hash sets, not Array#include? scans: filter lists run to
      # tens of thousands of entries and the nested scan made
      # preview/backup-diff quadratic in the list size.
      before_values = before.each_with_object({}) do |entry, set|
        set[entry["value"]] = true
      end
      after_values = after.each_with_object({}) do |entry, set|
        set[entry["value"]] = true
      end
      changes = []

      before.each_with_index do |entry, index|
        next if after_values.key?(entry["value"])
        changes << change("removed", index, entry["value"], nil, "filters")
      end
      after.each_with_index do |entry, index|
        next if before_values.key?(entry["value"])
        changes << change("added", index, nil, entry["value"], "filters")
      end
      changes
    end

    def similarity(left, right)
      return 1.0 if left == right
      return 0.0 if left.empty? || right.empty?

      distance = levenshtein(left, right)
      1.0 - (distance.to_f / [left.length, right.length].max)
    end

    def common_prefix_length(left, right)
      length = 0
      [left.length, right.length].min.times do |index|
        break unless left[index] == right[index]
        length += 1
      end
      length
    end

    def levenshtein(left, right)
      previous = (0..right.length).to_a
      left.each_char.with_index(1) do |left_char, row|
        current = [row]
        right.each_char.with_index(1) do |right_char, column|
          insert = current[column - 1] + 1
          delete = previous[column] + 1
          replace = previous[column - 1] + (left_char == right_char ? 0 : 1)
          current[column] = [insert, delete, replace].min
        end
        previous = current
      end
      previous.last
    end

    def change(kind, index, before, after, collection = "rules")
      {
        "kind" => kind,
        "path" => "#{collection}[#{index}]",
        "before" => before.nil? ? nil : Redactor.text(before),
        "after" => after.nil? ? nil : Redactor.text(after)
      }
    end

    def unified_diff(before, after)
      return "" if before == after

      # Redact each side before adding +/-/context prefixes. Prefixing
      # first hid the block-list/mapping structure from the redactor
      # and leaked header secrets in the preview -- including context
      # items whose credential key line fell outside the hunk.
      # Header blocks get structured redaction first: every value
      # under a `header:` mapping is a credential whatever the
      # header name is (X-Custom: <bare secret> has no sensitive
      # key for Redactor.text to key on).
      redacted_before = Redactor.text(redact_header_blocks(before))
      redacted_after = Redactor.text(redact_header_blocks(after))
      if redacted_before == redacted_after
        return redacted_only_diff(before, after, redacted_before)
      end

      before_lines = redacted_before.lines
      after_lines = redacted_after.lines
      prefix = common_line_prefix(before_lines, after_lines)
      suffix = common_line_suffix(before_lines, after_lines, prefix)
      context_before = before_lines[[prefix - 3, 0].max...prefix] || []
      context_after_start = before_lines.length - suffix
      context_after = before_lines[context_after_start...[context_after_start + 3, before_lines.length].min] || []
      old_middle = before_lines[prefix...(before_lines.length - suffix)] || []
      new_middle = after_lines[prefix...(after_lines.length - suffix)] || []
      operations = line_diff_operations(old_middle, new_middle)

      old_count = context_before.length + old_middle.length + context_after.length
      new_count = context_before.length + new_middle.length + context_after.length
      old_start = prefix - context_before.length + 1
      new_start = old_start

      output = +"--- before\n+++ after\n"
      output << "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@\n"
      context_before.each { |line| output << context_line(line) }
      operations.each { |kind, line| output << "#{kind}#{line.chomp}\n" }
      context_after.each { |line| output << context_line(line) }
      Redactor.text(output)
    end

    # The texts differ only in credential material, so their redacted
    # forms are identical and a plain diff would show nothing. Show
    # the redacted line at the first differing position as a -/+ pair
    # so the preview still records that a (masked) change happened.
    def redacted_only_diff(before, after, redacted)
      lines = redacted.lines
      return "--- before\n+++ after\n" if lines.empty?

      before_lines = before.lines
      after_lines = after.lines
      limit = [before_lines.length, after_lines.length].max
      index = (0...limit).find { |i| before_lines[i] != after_lines[i] } || 0
      index = [index, lines.length - 1].min
      start = [index - 3, 0].max
      finish = [index + 4, lines.length].min
      count = finish - start

      output = +"--- before\n+++ after\n"
      output << "@@ -#{start + 1},#{count} +#{start + 1},#{count} @@\n"
      lines[start...index].each { |line| output << context_line(line) }
      output << "-#{lines[index].chomp}\n"
      output << "+#{lines[index].chomp}\n"
      lines[(index + 1)...finish].each { |line| output << context_line(line) }
      Redactor.text(output)
    end

    def common_line_prefix(before, after)
      limit = [before.length, after.length].min
      index = 0
      index += 1 while index < limit && before[index] == after[index]
      index
    end

    def common_line_suffix(before, after, prefix)
      limit = [before.length - prefix, after.length - prefix].min
      count = 0
      count += 1 while count < limit &&
                       before[before.length - count - 1] == after[after.length - count - 1]
      count
    end

    def line_diff_operations(before, after)
      return before.map { |line| ["-", line] } + after.map { |line| ["+", line] } if before.empty? || after.empty?
      return before.map { |line| [" ", line] } if before == after

      if before.length * after.length > 1_000_000
        return before.map { |line| ["-", line] } + after.map { |line| ["+", line] }
      end

      table = Array.new(before.length + 1) { Array.new(after.length + 1, 0) }
      (before.length - 1).downto(0) do |left|
        (after.length - 1).downto(0) do |right|
          table[left][right] = if before[left] == after[right]
                                 table[left + 1][right + 1] + 1
                               else
                                 [table[left + 1][right], table[left][right + 1]].max
                               end
        end
      end

      operations = []
      left = 0
      right = 0
      while left < before.length && right < after.length
        if before[left] == after[right]
          operations << [" ", before[left]]
          left += 1
          right += 1
        elsif table[left + 1][right] >= table[left][right + 1]
          operations << ["-", before[left]]
          left += 1
        else
          operations << ["+", after[right]]
          right += 1
        end
      end
      while left < before.length
        operations << ["-", before[left]]
        left += 1
      end
      while right < after.length
        operations << ["+", after[right]]
        right += 1
      end
      operations
    end

    def context_line(line)
      " #{line.chomp}\n"
    end

    # Mask every value inside a `header:`/`headers:` mapping block
    # (provider request headers), keeping key names and structure
    # so the diff still shows which header changed. Inline/flow
    # header values are masked wholesale. Lines outside header
    # blocks pass through untouched for Redactor.text.
    # Header names whose values are not credentials and stay
    # visible in the diff (User-Agent is the common provider
    # header); every other header value is masked.
    BENIGN_HEADERS = %w[
      user-agent accept accept-encoding accept-language content-type
    ].freeze

    def redact_header_blocks(text)
      header_indent = nil
      benign_indent = nil
      text.lines.map do |line|
        stripped = line.strip
        indent = line[/\A[ \t]*/].length
        if header_indent && !stripped.empty? && indent <= header_indent
          header_indent = nil
          benign_indent = nil
        end
        # A benign header's list items may sit at the key's own
        # indent (YAML block sequences), so only a following
        # mapping key at or above that indent ends the benign run.
        if benign_indent && !stripped.empty? &&
           !stripped.start_with?("- ") && indent <= benign_indent
          benign_indent = nil
        end

        if header_indent.nil?
          match = line.match(
            /\A([ \t]*)(-\s+)?(["']?headers?["']?[ \t]*:[ \t]*)(.*?)\r?\n?\z/i
          )
          next line unless match

          value = match[4].sub(/\s+#.*\z/, "")
          if value.empty?
            header_indent = indent + (match[2] ? match[2].length : 0)
            line
          else
            "#{match[1]}#{match[2]}#{match[3]}[REDACTED]\n"
          end
        elsif stripped.empty?
          line
        elsif benign_indent
          line # list/scalar value of a benign header (User-Agent)
        elsif stripped.start_with?("#")
          "#{line[/\A[ \t]*/]}# [REDACTED]\n"
        elsif (match = line.match(/\A([ \t]*(?:-\s+)?(["']?)([^:\n]+?)\2[ \t]*:[ \t]*)(.+?)\r?\n?\z/))
          # Mapping entry inside the block: keep the key, mask the
          # value (a trailing comment goes with it -- it may quote
          # the credential), unless the header is a benign one.
          if BENIGN_HEADERS.include?(match[3].strip.downcase)
            line
          else
            "#{match[1]}[REDACTED]\n"
          end
        elsif (match = line.match(/\A([ \t]*-\s+)(.+?)\r?\n?\z/))
          "#{match[1]}[REDACTED]\n"
        elsif (match = line.match(/\A[ \t]*(?:-\s+)?(["']?)([^:\n]+?)\1[ \t]*:[ \t]*\r?\n?\z/))
          # Nested key with a block value below it; remember a
          # benign key so its list values stay visible.
          if BENIGN_HEADERS.include?(match[2].strip.downcase)
            benign_indent = indent
          end
          line
        else
          "#{line[/\A[ \t]*/]}[REDACTED]\n"
        end
      end.join
    end
  end
end
