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
  # ShadowRules.analyze(rules) returns one warning per enabled rule
  # that can never match because an earlier enabled rule already
  # covers everything it could match:
  #
  #   [{ index: 3, shadowed_by: 0, code: "shadowed_rule",
  #      message: "DOMAIN rule at index 3 is shadowed by ..." }]
  #
  # Indexes are 0-based positions in the rules array (the Validator's
  # rules[i] convention), and shadowed_by is the earliest covering
  # rule. Targets are ignored: a covered rule is dead whatever policy
  # it points at. Covered means exactly one of:
  #
  #   * exact duplicate type + payload (domain payloads compared
  #     case-insensitively, DOMAIN-SUFFIX leading "+."/"." and a
  #     trailing dot ignored, as in RuleTester);
  #   * DOMAIN under an earlier DOMAIN-SUFFIX, apex included;
  #   * DOMAIN-SUFFIX under a broader or equal earlier DOMAIN-SUFFIX;
  #   * DOMAIN-KEYWORD whose keyword contains an earlier keyword;
  #   * IP-CIDR/IP-CIDR6 contained in an earlier CIDR of the same
  #     address family (grouped by the parsed family, so a valid
  #     v4 IP-CIDR and v6 IP-CIDR6 never cross-cover; a bare address
  #     counts as a host route, and host bits are masked off, so
  #     192.0.2.1/24 equals 192.0.2.0/24);
  #   * any enabled rule after an enabled MATCH.
  #
  # Partial overlap is never flagged: a narrower rule before a
  # broader one leaves the broader rule reachable. Cross-type
  # coverage outside the list above (DOMAIN under DOMAIN-KEYWORD,
  # SRC-IP-CIDR containment, RULE-SET/GEOIP/GEOSITE contents) is
  # deliberately not inferred, and unparseable or empty payloads
  # never cover or get covered except by MATCH, so invalid rules are
  # left to the Validator instead of producing false positives here.
  #
  # Options: for CIDR rules and exact duplicates of option-sensitive
  # types (RULE-SET, SRC-IP-CIDR, SRC-IP-CIDR6, GEOIP) the earlier
  # rule only covers when its options are identical, or when it has
  # none and the later rule only adds "no-resolve" (a restriction).
  # In particular an earlier "no-resolve" CIDR does not shadow a
  # later resolving CIDR, which can still match resolved domains.
  #
  # Complexity: no pairwise scan. Exact duplicates and suffixes are
  # hash-indexed (a DOMAIN/DOMAIN-SUFFIX lookup probes one hash entry
  # per label suffix, domain length capped at 253); CIDRs are
  # indexed by ancestor network, so a lookup probes only the prefix
  # lengths actually present (at most 33 for IPv4, 129 for IPv6);
  # keywords are hash-indexed and a lookup either enumerates the
  # later keyword's substrings of lengths present in the index or
  # scans the distinct earlier keywords, whichever is cheaper, with
  # keyword length capped at 253. Memory is O(distinct indexed
  # payloads). Distinct option sets stored per payload/network are
  # capped, so pathological option churn degrades to missed warnings
  # rather than unbounded work.
  class ShadowRules
    CODE = "shadowed_rule"
    CIDR_TYPES = %w[IP-CIDR IP-CIDR6].freeze
    OPTION_SENSITIVE_TYPES = %w[RULE-SET SRC-IP-CIDR SRC-IP-CIDR6 GEOIP].freeze
    MAX_DOMAIN_LENGTH = 253
    MAX_KEYWORD_LENGTH = 253
    MAX_OPTION_SETS = 16

    def self.analyze(rules)
      new(rules).analyze
    end

    def initialize(rules)
      @rules = rules.is_a?(Array) ? rules : []
      @match_index = nil
      @exact_index = {}            # [type, payload] => earliest index
      @exact_sensitive_index = {}  # [type, payload] => {options => index}
      @suffix_index = {}           # suffix => earliest index
      @keyword_index = {}          # keyword => earliest index
      @keyword_lengths = {}        # keyword length => true
      @earliest_keyword_index = nil
      # width => { [prefix, ancestor_bits] => {options => index} }
      @cidr_index = {32 => {}, 128 => {}}
      @cidr_prefix_lengths = {32 => {}, 128 => {}}
    end

    def analyze
      warnings = []
      @rules.each_with_index do |rule, index|
        next unless rule.is_a?(Hash)
        next unless enabled?(rule)

        type = field(rule, "type").to_s.strip.upcase
        payload = field(rule, "payload").to_s.strip
        options = normalized_options(rule)
        normalized = normalized_payload(type, payload)
        cidr = CIDR_TYPES.include?(type) ? parse_cidr(payload) : nil

        shadowed_by = earliest_cover(type, normalized, cidr, options)
        if shadowed_by
          warnings << {
            index: index,
            shadowed_by: shadowed_by,
            code: CODE,
            message: message(type, index, shadowed_by)
          }
        end
        index_rule(index, type, normalized, cidr, options)
      end
      warnings
    end

    private

    def earliest_cover(type, normalized, cidr, options)
      candidates = []
      candidates << @match_index if @match_index
      return candidates.min if type == "MATCH"

      unless CIDR_TYPES.include?(type) || normalized.empty?
        candidates << exact_cover(type, normalized, options)
      end
      if %w[DOMAIN DOMAIN-SUFFIX].include?(type) && valid_domain?(normalized)
        candidates << suffix_cover(normalized)
      end
      candidates << keyword_cover(normalized) if type == "DOMAIN-KEYWORD"
      candidates << cidr_cover(cidr, options) if cidr
      candidates.compact.min
    end

    def index_rule(index, type, normalized, cidr, options)
      if type == "MATCH"
        @match_index = index if @match_index.nil?
        return
      end

      unless CIDR_TYPES.include?(type) || normalized.empty?
        if OPTION_SENSITIVE_TYPES.include?(type)
          store_option_set(@exact_sensitive_index, [type, normalized],
                           options, index)
        else
          @exact_index[[type, normalized]] ||= index
        end
      end
      if type == "DOMAIN-SUFFIX" && valid_domain?(normalized)
        @suffix_index[normalized] ||= index
      end
      if type == "DOMAIN-KEYWORD" && !normalized.empty? &&
         normalized.length <= MAX_KEYWORD_LENGTH &&
         !@keyword_index.key?(normalized)
        @keyword_index[normalized] = index
        @keyword_lengths[normalized.length] = true
        @earliest_keyword_index ||= index
      end
      index_cidr(index, cidr, options) if cidr
    end

    def exact_cover(type, normalized, options)
      if OPTION_SENSITIVE_TYPES.include?(type)
        option_set_cover(@exact_sensitive_index[[type, normalized]], options)
      else
        @exact_index[[type, normalized]]
      end
    end

    # Every label suffix of the domain (itself first, then parents)
    # is a candidate DOMAIN-SUFFIX that covers it, apex included;
    # the earliest such rule wins, not the most specific.
    def suffix_cover(domain)
      labels = domain.split(".")
      best = nil
      suffix = nil
      (labels.length - 1).downto(0) do |i|
        suffix = suffix ? "#{labels[i]}.#{suffix}" : labels[i]
        found = @suffix_index[suffix]
        best = found if found && (best.nil? || found < best)
      end
      best
    end

    # An earlier keyword covers a later one iff it is a substring of
    # it. Enumerating substrings of the lengths present in the index
    # is cheaper when few lengths occur; scanning the distinct
    # earlier keywords (insertion order = earliest first, so the
    # first hit is the earliest cover) is cheaper when the index is
    # small. Pick by estimated probes.
    def keyword_cover(keyword)
      return nil if keyword.empty? || keyword.length > MAX_KEYWORD_LENGTH
      return nil if @keyword_index.empty?

      lengths = @keyword_lengths.keys.select { |len| len <= keyword.length }
      probes = lengths.inject(0) { |sum, len| sum + keyword.length - len + 1 }
      if probes <= @keyword_index.length
        best = nil
        lengths.each do |len|
          (0..(keyword.length - len)).each do |start|
            found = @keyword_index[keyword[start, len]]
            next unless found && (best.nil? || found < best)

            best = found
            return best if best == @earliest_keyword_index
          end
        end
        best
      else
        @keyword_index.each do |earlier, index|
          return index if keyword.include?(earlier)
        end
        nil
      end
    end

    def cidr_cover(cidr, options)
      width, prefix, network = cidr
      best = nil
      @cidr_prefix_lengths[width].each_key do |ancestor_prefix|
        next if ancestor_prefix > prefix

        key = [ancestor_prefix, network >> (width - ancestor_prefix)]
        found = option_set_cover(@cidr_index[width][key], options)
        best = found if found && (best.nil? || found < best)
      end
      best
    end

    def index_cidr(index, cidr, options)
      width, prefix, network = cidr
      key = [prefix, network >> (width - prefix)]
      store_option_set(@cidr_index[width], key, options, index)
      @cidr_prefix_lengths[width][prefix] = true
    end

    # entries: {frozen sorted options => earliest index} or nil.
    def option_set_cover(entries, options)
      return nil unless entries

      best = nil
      entries.each do |earlier_options, index|
        next unless options_cover?(earlier_options, options)

        best = index if best.nil? || index < best
      end
      best
    end

    def store_option_set(index_hash, key, options, index)
      entries = index_hash[key] ||= {}
      return if entries.key?(options) || entries.length >= MAX_OPTION_SETS

      entries[options] = index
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

    def normalized_payload(type, payload)
      case type
      when "DOMAIN"
        payload.downcase.sub(/\.\z/, "")
      when "DOMAIN-SUFFIX"
        payload.downcase.sub(/\A\+\./, "").sub(/\A\./, "").sub(/\.\z/, "")
      when "DOMAIN-KEYWORD", "GEOSITE"
        payload.downcase
      else
        payload
      end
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

    def enabled?(rule)
      if rule.key?("enabled")
        !!rule["enabled"]
      elsif rule.key?(:enabled)
        !!rule[:enabled]
      else
        true
      end
    end

    def field(rule, name)
      return rule[name] if rule.key?(name)

      symbol = name.to_sym
      rule.key?(symbol) ? rule[symbol] : nil
    end

    def normalized_options(rule)
      Array(field(rule, "options"))
        .map { |option| option.to_s.strip.downcase }
        .reject(&:empty?)
        .uniq
        .sort
        .freeze
    end

    def message(type, index, shadowed_by)
      label = type.match?(/\A[A-Z0-9][A-Z0-9-]*\z/) ? "#{type} rule" : "Rule"
      "#{label} at index #{index} is shadowed by earlier rule " \
        "at index #{shadowed_by} and can never match"
    end
  end
end
