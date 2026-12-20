require_relative "runtime"

module OpenclashRulesStudio
  # Static shadowing analysis over draft rule hashes:
  #
  #   { "id" => ..., "enabled" => true, "type" => "DOMAIN-SUFFIX",
  #     "payload" => "example.com", "target" => "DIRECT",
  #     "options" => [] }
  #
  # ("enabled" defaults to true when absent, as in Validator and
  # FileEditor; symbol keys are also accepted. MATCH is not a managed
  # draft type, but a MATCH hash in the list is honoured wherever its
  # target sits, in "payload" or in "target".)
  #
  # ShadowRules.analyze(rules, unmanaged_rules) also takes the draft's
  # unmanaged rule lines (draft["unmanaged"]["rules"] entries:
  # {"line" => "    - MATCH,Proxy", "slot" => n, "after_id" => ...,
  # "before_id" => ...}, or legacy bare line strings). They are placed
  # among the managed rules exactly where FileEditor renders them
  # (anchor ids first, slot as fallback, legacy strings last) and
  # participate as covering rules, so managed rules after an unmanaged
  # MATCH are flagged. Unmanaged lines are never victims (they have no
  # managed index to warn on), and comments, blank lines, disabled
  # lines, logical AND/OR/NOT rules and other unmodelled types never
  # cover anything.
  #
  # analyze returns one warning per enabled managed rule that can
  # never match because an earlier enabled rule already covers
  # everything it could match:
  #
  #   [{ index: 3, shadowed_by: 0, shadowed_by_unmanaged: false,
  #      code: "shadowed_rule",
  #      message: "DOMAIN rule at index 3 is shadowed by ..." }]
  #
  # index is the 0-based position in the managed rules array (the
  # Validator's rules[i] convention). shadowed_by is the managed index
  # of the earliest covering rule, or nil with
  # shadowed_by_unmanaged: true when the earliest cover is an
  # unmanaged line. Covered means exactly one of:
  #
  #   * exact duplicate type + payload (domain payloads compared
  #     case-insensitively, DOMAIN-SUFFIX leading "+."/"." and a
  #     trailing dot ignored, PROCESS-NAME case-insensitively,
  #     SRC-IP-CIDR payloads compared as masked networks);
  #   * DOMAIN under an earlier DOMAIN-SUFFIX, apex included;
  #   * DOMAIN-SUFFIX under a broader or equal earlier DOMAIN-SUFFIX;
  #   * DOMAIN-KEYWORD whose keyword contains an earlier keyword;
  #   * IP-CIDR/IP-CIDR6 contained in an earlier CIDR of the same
  #     address family (grouped by the parsed family, so a valid
  #     v4 IP-CIDR and v6 IP-CIDR6 never cross-cover; a bare address
  #     counts as a host route, and host bits are masked off, so
  #     192.0.2.1/24 equals 192.0.2.0/24);
  #   * any enabled managed rule after an enabled MATCH.
  #
  # A rule whose target is PASS or PASS-RULE never covers anything:
  # Mihomo skips it and keeps matching later rules, so a PASS suffix,
  # a PASS duplicate and even MATCH,PASS leave later rules reachable.
  # (A PASS-target rule can still be a victim: covered by an earlier
  # terminating rule, it can never match either.)
  #
  # Options are honoured for every cover kind, not just CIDRs: the
  # earlier rule only covers when its options are identical to the
  # later rule's, or when it has none and the later rule only adds
  # "no-resolve" (a pure restriction). In particular an earlier
  # "no-resolve" rule does not shadow a later resolving rule, which
  # can still match resolved domains, and an unknown option on either
  # side (e.g. "src", which changes the matched address) suppresses
  # the warning instead of risking a false positive.
  #
  # Partial overlap is never flagged: a narrower rule before a
  # broader one leaves the broader rule reachable. Cross-type
  # coverage outside the list above (DOMAIN under DOMAIN-KEYWORD,
  # SRC-IP-CIDR containment, RULE-SET/GEOIP/GEOSITE contents) is
  # deliberately not inferred, and unparseable or empty payloads
  # never cover or get covered except by MATCH, so invalid rules are
  # left to the Validator instead of producing false positives here.
  #
  # Complexity: no pairwise scan. Exact duplicates are hash-indexed;
  # suffixes live in a reversed-label trie, so a DOMAIN/DOMAIN-SUFFIX
  # lookup walks one hash entry per label instead of hashing every
  # suffix string (20k near-253-char domains stay fast); CIDRs are
  # indexed by ancestor network, so a lookup probes only the prefix
  # lengths actually present (at most 33 for IPv4, 129 for IPv6);
  # keywords are hash-indexed and a lookup either enumerates the
  # later keyword's substrings of lengths present in the index or
  # scans the distinct earlier keywords, whichever is cheaper, under
  # a total probe budget (MAX_KEYWORD_PROBE_CHARS) after which keyword
  # warnings are skipped rather than letting adversarial keyword
  # lengths turn the analysis quadratic. Domain/keyword length is
  # capped at 253. Memory is O(distinct indexed payloads). Distinct
  # option sets stored per payload/network are capped, so
  # pathological option churn degrades to missed warnings rather
  # than unbounded work.
  class ShadowRules
    CODE = "shadowed_rule"
    CIDR_TYPES = %w[IP-CIDR IP-CIDR6].freeze
    SRC_CIDR_TYPES = %w[SRC-IP-CIDR SRC-IP-CIDR6].freeze
    # Targets that make Mihomo skip the rule and keep matching.
    PASS_TARGETS = %w[PASS PASS-RULE].freeze
    # Unmanaged lines of these types are parsed and may cover managed
    # rules. Logical/regex types are excluded: their payloads contain
    # commas, so the field split would be guesswork.
    UNMANAGED_TYPES = %w[
      DOMAIN DOMAIN-SUFFIX DOMAIN-KEYWORD GEOSITE GEOIP RULE-SET
      IP-CIDR IP-CIDR6 SRC-IP-CIDR SRC-IP-CIDR6 PROCESS-NAME
      PROCESS-PATH DST-PORT SRC-PORT MATCH
    ].freeze
    MAX_DOMAIN_LENGTH = 253
    MAX_KEYWORD_LENGTH = 253
    MAX_OPTION_SETS = 16
    # Keyword probing budget in substring characters: enumerating a
    # substring copies and hashes it, so cost scales with its
    # length. Short keywords barely dent the budget; adversarial
    # near-253-char keywords exhaust it and degrade to missed
    # keyword warnings instead of quadratic time.
    MAX_KEYWORD_PROBE_CHARS = 16_000_000
    EMPTY_OPTIONS = [].freeze

    def self.analyze(rules, unmanaged = nil)
      new(rules, unmanaged).analyze
    end

    def initialize(rules, unmanaged = nil)
      @rules = rules.is_a?(Array) ? rules : []
      @unmanaged = unmanaged.is_a?(Array) ? unmanaged : []
      @match_ref = nil
      @exact_index = {}     # [type, payload] => {options => ref}
      @suffix_trie = new_trie_node
      @keyword_index = {}   # keyword => {options => ref}
      @keyword_lengths = [] # sorted distinct keyword lengths
      @keyword_length_seen = Array.new(MAX_KEYWORD_LENGTH + 1, false)
      @keyword_length_sums = [] # [sum, sum_of_squares] prefix per length
      @keyword_budget = MAX_KEYWORD_PROBE_CHARS
      @keyword_long_exhausted = false
      # width => { [prefix, ancestor_bits] => {options => ref} }
      @cidr_index = {32 => {}, 128 => {}}
      @cidr_prefix_lengths = {32 => {}, 128 => {}}
      @sequence = 0
    end

    def analyze
      warnings = []
      merged_items.each do |item|
        @sequence += 1
        prepared = prepare(item[:rule])
        next unless prepared

        if item[:managed]
          warning = check_managed(item, prepared)
          warnings << warning if warning
        end
        index_item(item, prepared)
      end
      warnings
    end

    private

    # --- merged managed + unmanaged sequence ------------------------

    # [{managed: true, index:, rule:}, {managed: false, rule:}, ...]
    # in rendered file order.
    def merged_items
      placed = @unmanaged.each_with_index.map do |entry, order|
        [unmanaged_insertion_index(entry), order, entry]
      end
      by_index = placed.group_by { |insertion, _order, _entry| insertion }
      items = []
      (0..@rules.length).each do |index|
        Array(by_index[index]).sort_by { |_i, order, _e| order }.each do |entry|
          rule = parse_unmanaged_line(entry[2])
          items << {managed: false, rule: rule} if rule
        end
        if index < @rules.length && @rules[index].is_a?(Hash)
          items << {managed: true, index: index, rule: @rules[index]}
        end
      end
      items
    end

    # Mirrors FileEditor#unmanaged_insertion_index: anchors first,
    # trailing lines (before_id nil) stay last, leading lines
    # (after_id nil) stay first, slot clamped as the fallback, and
    # legacy bare-string lines render after all managed rules.
    def unmanaged_insertion_index(entry)
      return @rules.length unless entry.is_a?(Hash)

      unless entry.key?("after_id") || entry.key?("before_id") ||
             entry.key?(:after_id) || entry.key?(:before_id)
        return clamp_slot(field(entry, "slot"))
      end

      after_id = field(entry, "after_id")
      before_id = field(entry, "before_id")
      return @rules.length if before_id.nil? && key?(entry, "before_id")
      return 0 if after_id.nil? && key?(entry, "after_id")

      index_by_id = rule_index_by_id
      after_index = after_id ? index_by_id[after_id] : nil
      before_index = before_id ? index_by_id[before_id] : nil
      if after_index && before_index
        [after_index, before_index].min + 1
      elsif after_index
        after_index + 1
      elsif before_index
        before_index
      else
        clamp_slot(field(entry, "slot"))
      end
    end

    def rule_index_by_id
      @rule_index_by_id ||= begin
        map = {}
        @rules.each_with_index do |rule, index|
          next unless rule.is_a?(Hash)

          id = field(rule, "id")
          map[id] = index if id && !map.key?(id)
        end
        map
      end
    end

    def clamp_slot(slot)
      [[slot.to_i, 0].max, @rules.length].min
    end

    # Parse one unmanaged rules-section line into a rule hash, or nil
    # when it is a comment/blank/disabled/unmodelled line. Only the
    # "- TYPE,payload,target,options..." shape (optionally quoted as
    # a whole YAML scalar, optionally with a trailing comment) is
    # modelled, matching what FileEditor renders back.
    def parse_unmanaged_line(entry)
      line = entry.is_a?(Hash) ? field(entry, "line").to_s : entry.to_s
      stripped = line.strip
      return nil if stripped.empty? || stripped.start_with?("#")

      match = stripped.match(/\A-\s+(.+)\z/)
      return nil unless match

      content = split_line_comment(match[1].strip)
      return nil if content.nil? || content.empty?

      pieces = content.split(",", -1)
      type = pieces[0].to_s.strip.upcase
      return nil unless UNMANAGED_TYPES.include?(type)

      if type == "MATCH"
        {"type" => type, "payload" => "", "target" => pieces[1].to_s.strip,
         "options" => clean_options(pieces[2..-1]), "enabled" => true}
      else
        return nil if pieces[1].nil?

        {"type" => type, "payload" => pieces[1].strip,
         "target" => pieces[2].to_s.strip,
         "options" => clean_options(pieces[3..-1]), "enabled" => true}
      end
    end

    def clean_options(options)
      Array(options).map { |option| option.to_s.strip }.reject(&:empty?)
    end

    # Strip a trailing " # comment" and decode a whole-scalar quoted
    # rule, like FileEditor's split_rule_comment + decode_rule_text
    # but without a YAML round-trip for the common plain form.
    def split_line_comment(content)
      if content.start_with?("'")
        closing = quoted_end(content, "'")
        return nil unless closing

        return content[1...closing].gsub("''", "'")
      end
      if content.start_with?('"')
        closing = quoted_end(content, '"')
        return nil unless closing

        begin
          return JSON.parse(content[0..closing])
        rescue StandardError
          return nil
        end
      end
      content.split(/\s+#/, 2).first.strip
    end

    # Index of the closing quote of a quoted scalar starting at 0,
    # honouring '' escapes in single quotes and \" in double quotes.
    def quoted_end(content, quote)
      index = 1
      while index < content.length
        char = content[index]
        if quote == '"' && char == "\\"
          index += 2
          next
        end
        if char == quote
          if quote == "'" && content[index + 1] == "'"
            index += 2
            next
          end
          return index
        end
        index += 1
      end
      nil
    end

    # --- per-rule check + indexing ----------------------------------

    # Normalised per-rule facts, computed once and shared by the
    # victim check and indexing. nil for disabled rules.
    def prepare(rule)
      return nil unless enabled?(rule)

      type = field(rule, "type").to_s
      type = type.strip.upcase unless type.match?(/\A[A-Z0-9][A-Z0-9-]*\z/)
      payload = field(rule, "payload").to_s
      payload = payload.strip if payload.match?(/\A\s|\s\z/)
      normalized = normalized_payload(type, payload)
      labels =
        if %w[DOMAIN DOMAIN-SUFFIX].include?(type) &&
           valid_domain?(normalized)
          normalized.split(".")
        end
      {
        type: type,
        options: normalized_options(rule),
        normalized: normalized,
        labels: labels,
        cidr: CIDR_TYPES.include?(type) ? parse_cidr(payload) : nil,
        pass: PASS_TARGETS.include?(effective_target(rule, type))
      }
    end

    def check_managed(item, prepared)
      cover = earliest_cover(prepared)
      return nil unless cover

      {
        index: item[:index],
        shadowed_by: cover[0],
        shadowed_by_unmanaged: cover[1],
        code: CODE,
        message: message(prepared[:type], item[:index], cover)
      }
    end

    def index_item(item, prepared)
      # PASS/PASS-RULE: Mihomo skips the rule and keeps matching, so
      # it covers nothing, whatever its type.
      return if prepared[:pass]

      type = prepared[:type]
      normalized = prepared[:normalized]
      options = prepared[:options]
      cidr = prepared[:cidr]
      # Cover ref: [managed_index_or_nil, unmanaged?, sequence]
      ref = [item[:managed] ? item[:index] : nil, !item[:managed], @sequence]

      if type == "MATCH"
        @match_ref ||= ref
        return
      end

      if exact_indexed?(prepared)
        store_option_set(@exact_index, [type, normalized], options, ref)
      end
      if type == "DOMAIN-SUFFIX" && prepared[:labels]
        index_suffix(prepared[:labels], options, ref)
      end
      if type == "DOMAIN-KEYWORD" && !normalized.empty? &&
         normalized.length <= MAX_KEYWORD_LENGTH
        store_option_set(@keyword_index, normalized, options, ref)
        note_keyword_length(normalized.length)
      end
      index_cidr(cidr, options, ref) if cidr
    end

    # Exact duplicates of valid DOMAIN-SUFFIX / DOMAIN-KEYWORD rules
    # are answered by the trie / keyword index, so they skip the
    # exact index (one less long-string hash per rule). Invalid or
    # over-long payloads still go through it.
    def exact_indexed?(prepared)
      type = prepared[:type]
      normalized = prepared[:normalized]
      return false if CIDR_TYPES.include?(type) || normalized.empty?
      return false if type == "DOMAIN-SUFFIX" && prepared[:labels]
      if type == "DOMAIN-KEYWORD" &&
         normalized.length <= MAX_KEYWORD_LENGTH
        return false
      end

      true
    end

    # The policy a rule sends traffic to. MATCH carries it in
    # "payload" (file form) or "target" (draft form).
    def effective_target(rule, type)
      if type == "MATCH"
        payload = field(rule, "payload").to_s.strip
        return payload unless payload.empty?
      end
      field(rule, "target").to_s.strip
    end

    def earliest_cover(prepared)
      type = prepared[:type]
      normalized = prepared[:normalized]
      options = prepared[:options]
      candidates = []
      candidates << @match_ref if @match_ref
      return candidates.min_by { |ref| ref[2] } if type == "MATCH"

      if exact_indexed?(prepared)
        candidates << option_set_cover(
          @exact_index[[type, normalized]], options
        )
      end
      if prepared[:labels]
        candidates << suffix_cover(prepared[:labels], options)
      end
      if type == "DOMAIN-KEYWORD"
        candidates << keyword_cover(normalized, options)
      end
      candidates << cidr_cover(prepared[:cidr], options) if prepared[:cidr]
      candidates.compact.min_by { |ref| ref[2] }
    end

    # --- suffix trie -------------------------------------------------

    # Node: [terminal_option_map_or_nil, {label => node}]
    def new_trie_node
      [nil, {}]
    end

    def index_suffix(labels, options, ref)
      node = @suffix_trie
      labels.reverse_each do |label|
        node = node[1][label] ||= new_trie_node
      end
      node[0] ||= {}
      store_option_set_in(node[0], options, ref)
    end

    # Every ancestor suffix of the domain (itself included, apex
    # included) is a trie node on the reversed-label path; the
    # earliest covering rule wins, not the most specific.
    def suffix_cover(labels, options)
      node = @suffix_trie
      best = nil
      labels.reverse_each do |label|
        node = node[1][label]
        return best unless node
        next unless node[0]

        found = option_set_cover(node[0], options)
        best = found if found && (best.nil? ||
                                  found[2] < best[2])
      end
      best
    end

    # --- keyword index ------------------------------------------------

    # An earlier keyword covers a later one iff it is a substring of
    # it. Enumerating substrings of the lengths present in the index
    # is cheaper when few lengths occur; scanning the distinct
    # earlier keywords is cheaper when the index is small. Pick by
    # estimated probes, and charge the estimate against a total
    # budget so pathological inputs degrade to missed keyword
    # warnings instead of quadratic time.
    def note_keyword_length(length)
      return if @keyword_length_seen[length]

      @keyword_length_seen[length] = true
      insert_at = @keyword_lengths.bsearch_index { |len| len > length } ||
                  @keyword_lengths.length
      @keyword_lengths.insert(insert_at, length)
      sum = 0
      sum_squares = 0
      @keyword_length_sums = @keyword_lengths.map do |len|
        sum += len
        sum_squares += len * len
        [sum, sum_squares]
      end
    end

    def keyword_cover(keyword, options)
      return nil if keyword.empty? || keyword.length > MAX_KEYWORD_LENGTH
      return nil if @keyword_index.empty?

      # Exact duplicate first (one hash lookup, no substring work).
      best = option_set_cover(@keyword_index[keyword], options)
      length = keyword.length
      return best if @keyword_lengths.empty? ||
                     @keyword_lengths.first >= length
      # Once long-keyword probing has exhausted the budget, stop
      # re-estimating it for every later long keyword; short
      # keywords still get their (cheap) check.
      return best if @keyword_long_exhausted && length > 64

      proper = @keyword_lengths.bsearch_index { |len| len >= length } ||
               @keyword_lengths.length
      return best if proper.zero?

      # Enumeration copies+hashes every substring: charge its
      # characters, sum_{len<length} (length-len+1)*len, via the
      # length prefix sums. Scanning is C-speed include? over the
      # text: charge a quarter of the text length per keyword.
      sum, sum_squares = @keyword_length_sums[proper - 1]
      enum_cost = (length + 1) * sum - sum_squares
      scan_cost = @keyword_index.length * (length / 4 + 4)
      cost = [enum_cost, scan_cost].min
      if cost > @keyword_budget
        @keyword_long_exhausted = true if length > 64
        return best
      end

      @keyword_budget -= cost
      consider = lambda do |entries|
        found = option_set_cover(entries, options)
        if found && (best.nil? || found[2] < best[2])
          best = found
        end
      end
      if enum_cost <= scan_cost
        @keyword_lengths[0...proper].each do |len|
          (0..(length - len)).each do |start|
            entries = @keyword_index[keyword[start, len]]
            consider.call(entries) if entries
          end
        end
      else
        @keyword_index.each do |earlier, entries|
          consider.call(entries) if keyword.include?(earlier)
        end
      end
      best
    end

    # --- CIDR index ---------------------------------------------------

    def cidr_cover(cidr, options)
      width, prefix, network = cidr
      best = nil
      @cidr_prefix_lengths[width].each_key do |ancestor_prefix|
        next if ancestor_prefix > prefix

        key = [ancestor_prefix, network >> (width - ancestor_prefix)]
        found = option_set_cover(@cidr_index[width][key], options)
        if found && (best.nil? || found[2] < best[2])
          best = found
        end
      end
      best
    end

    def index_cidr(cidr, options, ref)
      width, prefix, network = cidr
      key = [prefix, network >> (width - prefix)]
      store_option_set(@cidr_index[width], key, options, ref)
      @cidr_prefix_lengths[width][prefix] = true
    end

    # --- option sets --------------------------------------------------

    # entries: {frozen sorted options => earliest ref} or nil.
    def option_set_cover(entries, options)
      return nil unless entries

      best = nil
      entries.each do |earlier_options, ref|
        next unless options_cover?(earlier_options, options)

        best = ref if best.nil? || ref[2] < best[2]
      end
      best
    end

    def store_option_set(index_hash, key, options, ref)
      entries = index_hash[key] ||= {}
      store_option_set_in(entries, options, ref)
    end

    def store_option_set_in(entries, options, ref)
      return if entries.key?(options) || entries.length >= MAX_OPTION_SETS

      entries[options] = ref
    end

    # Identical options always cover. The one known pure restriction
    # is a later "no-resolve" added to an optionless earlier rule;
    # any other option difference (an earlier "no-resolve" the later
    # rule lacks, a "src" dimension change, unknown options) is not
    # assumed to preserve coverage.
    def options_cover?(earlier_options, later_options)
      earlier_options == later_options ||
        (earlier_options.empty? && later_options == ["no-resolve"])
    end

    # --- payload normalisation ----------------------------------------

    def normalized_payload(type, payload)
      case type
      when "DOMAIN"
        result = downcase_if_needed(payload)
        result.end_with?(".") ? result[0...-1] : result
      when "DOMAIN-SUFFIX"
        result = downcase_if_needed(payload)
        result = result[2..-1] if result.start_with?("+.")
        result = result[1..-1] if result.start_with?(".")
        result.end_with?(".") ? result[0...-1] : result
      when "DOMAIN-KEYWORD", "GEOSITE", "PROCESS-NAME"
        downcase_if_needed(payload)
      when *SRC_CIDR_TYPES
        cidr = parse_cidr(payload)
        cidr ? cidr.join("/") : payload
      else
        payload
      end
    end

    def downcase_if_needed(payload)
      payload.match?(/[[:upper:]]/) ? payload.downcase : payload
    end

    # Light shape check so malformed payloads (wildcards, empty
    # labels, ports, whitespace) are never treated as suffixes;
    # exact duplicates of them are still duplicates.
    def valid_domain?(domain)
      return false if domain.empty? || domain.length > MAX_DOMAIN_LENGTH
      return false if domain.match?(/[\s\x00-\x1f\x7f,*+:\/\\]/)

      domain.split(".", -1).all? { |label| label.length.between?(1, 63) }
    end

    # Returns [width, prefix, masked_network] or nil. Prefix must be
    # decimal digits (netmask form rejected, matching the runtime's
    # fallback IPAddr); a bare address is a host route.
    def parse_cidr(payload)
      return nil if payload.empty? || payload.include?("%") ||
                    payload.start_with?("[")

      parts = payload.split("/", -1)
      return nil if parts.length > 2

      address = parts[0]
      return nil if address.empty? || address.match?(/\s/)

      width = address.include?(":") ? 128 : 32
      if parts.length == 2
        return nil unless parts[1].match?(/\A\d+\z/)

        prefix = parts[1].to_i
      else
        prefix = width
      end
      return nil unless prefix.between?(0, width)

      parsed = IPAddr.new(payload)
      # Stdlib IPAddr exposes to_i (already masked); the runtime
      # fallback exposes unmasked bits/width. Mask either way.
      bits = parsed.respond_to?(:bits) ? parsed.bits : parsed.to_i
      shift = width - prefix
      [width, prefix, (bits >> shift) << shift]
    rescue StandardError
      nil
    end

    # --- field helpers --------------------------------------------------

    def enabled?(rule)
      if rule.key?("enabled")
        !!rule["enabled"]
      elsif rule.key?(:enabled)
        !!rule[:enabled]
      else
        true
      end
    end

    def key?(hash, name)
      hash.key?(name) || hash.key?(name.to_sym)
    end

    def field(rule, name)
      return rule[name] if rule.key?(name)

      symbol = name.to_sym
      rule.key?(symbol) ? rule[symbol] : nil
    end

    def normalized_options(rule)
      raw = field(rule, "options")
      return EMPTY_OPTIONS if raw.nil? || (raw.is_a?(Array) && raw.empty?)

      Array(raw)
        .map { |option| option.to_s.strip.downcase }
        .reject(&:empty?)
        .uniq
        .sort
        .freeze
    end

    def message(type, index, cover)
      label = type.match?(/\A[A-Z0-9][A-Z0-9-]*\z/) ? "#{type} rule" : "Rule"
      if cover[1]
        "#{label} at index #{index} is shadowed by an earlier " \
          "unmanaged rule and can never match"
      else
        "#{label} at index #{index} is shadowed by earlier rule " \
          "at index #{cover[0]} and can never match"
      end
    end
  end
end
