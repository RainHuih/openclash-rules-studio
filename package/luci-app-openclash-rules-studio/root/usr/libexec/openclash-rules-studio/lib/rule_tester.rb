require_relative "runtime"
require_relative "file_editor"
require_relative "redactor"

module OpenclashRulesStudio
  # Local, no-network evaluation of the rule list against one domain
  # or IP (optionally with a destination port): which rule matches
  # first, and what target it sends traffic to.
  #
  # RULE-SET rules are evaluated against the provider's local file
  # (domain/ipcidr/classical behavior; mrs binary cannot be parsed).
  # Rules that need data this process does not have (GEOIP/GEOSITE
  # databases, process/uid context, DNS resolution for IP rules
  # against a domain) are reported as
  # "unknown" instead of guessed: the result carries the first
  # definite match plus every unknown rule before it that might have
  # matched earlier in the real core.
  class RuleTester
    class InvalidInput < StandardError; end

    MAX_INPUT_LENGTH = 512
    MAX_UNKNOWNS_REPORTED = 50
    # Per-pattern and aggregate DOMAIN-REGEX time budgets: a single
    # catastrophic pattern is bounded by the per-pattern timeout,
    # but hundreds of them (rules + classical provider entries)
    # each burning that timeout would hang the test request.
    MAX_REGEX_SECONDS = 0.1
    MAX_REGEX_TOTAL_SECONDS = 1.0
    MAX_PROVIDER_BYTES = 16 * 1024 * 1024
    MAX_PROVIDER_ENTRIES = 200_000
    DEFAULT_FILE_ROOT = "/etc/openclash"
    PROVIDER_EXTENSIONS = %w[.yaml .yml .list .txt .mrs].freeze

    # Rule types whose verdict needs core/provider/runtime data.
    UNKNOWN_REASONS = {
      "GEOIP" => "needs GeoIP database",
      "GEOSITE" => "needs GeoSite database",
      "IP-ASN" => "needs IP ASN database",
      "SRC-IP-CIDR" => "needs source IP",
      "SRC-IP-ASN" => "needs source IP",
      "SRC-PORT" => "needs source port",
      "PROCESS-NAME" => "needs process context",
      "PROCESS-PATH" => "needs process context",
      "PROCESS-NAME-REGEX" => "needs process context",
      "PROCESS-PATH-REGEX" => "needs process context",
      "UID" => "needs uid context",
      "IN-TYPE" => "needs inbound context",
      "IN-USER" => "needs inbound context",
      "IN-NAME" => "needs inbound context",
      "AND" => "logical rule not evaluated locally",
      "OR" => "logical rule not evaluated locally",
      "NOT" => "logical rule not evaluated locally"
    }.freeze

    Entry = Struct.new(
      :index, :type, :payload, :target, :options, :enabled, :text, :note,
      keyword_init: true
    ) do
      def to_h
        {
          "index" => index,
          "type" => type,
          "payload" => payload,
          "target" => target,
          "options" => options,
          "enabled" => enabled,
          "text" => text
        }
      end
    end

    # Build from rendered rules-file text. Rendering first (instead of
    # walking the draft hash) keeps managed rules, unmanaged lines
    # (GEOIP/MATCH/AND/... the editor does not model) and disabled
    # rules in exactly the order apply would write them.
    # strict_providers: the providers came from a client-saved
    # draft, so RULE-SET evaluation enforces the shared
    # ProviderPath whitelist exactly like provider search (see
    # provider_entries). Live-file providers keep the loose
    # resolution so legacy paths in an existing config still
    # evaluate; their matched entry is redacted either way.
    def self.from_text(rules_text, providers: [], file_root: DEFAULT_FILE_ROOT,
                       strict_providers: false)
      entries = ast_entries(rules_text.to_s) || line_entries(rules_text.to_s)
      new(entries, providers: providers, file_root: file_root,
          strict_providers: strict_providers)
    end

    # Entries from the YAML AST: the top-level `rules` sequence's
    # scalar items, merged with disabled-rule comments inside the
    # section by line number. Line scanning alone was hijackable by
    # scalar content: an inline provider's block-scalar payload
    # containing an indented "rules:" line (followed by "- DOMAIN,
    # evil,DIRECT") started a fake rules section before the real
    # one, and the tester reported the payload text as live rules.
    # AST items are exactly what Mihomo would read, block scalars
    # and flow sequences included. Returns nil when the AST shape
    # is unavailable so the caller can fall back to line scanning.
    def self.ast_entries(text)
      stream = Psych.parse_stream(text)
      documents = stream.children
      return nil unless documents.length == 1

      root = documents.first.root
      return nil unless root.is_a?(Psych::Nodes::Mapping)

      rules_key = nil
      rules_value = nil
      section_end = text.lines.length
      root.children.each_slice(2) do |key_node, value_node|
        next unless key_node.is_a?(Psych::Nodes::Scalar)

        if key_node.value == "rules" && rules_key.nil?
          rules_key = key_node
          rules_value = value_node
        elsif rules_key && key_node.start_line > rules_key.start_line
          section_end = [section_end, key_node.start_line].min
        end
      end
      return nil if rules_key.nil?

      anchors = {}
      protected_lines = {}
      collect_anchors_and_protected(root, anchors, protected_lines)

      items = [] # [line, enabled, decoded_text]
      if rules_value.is_a?(Psych::Nodes::Sequence)
        rules_value.children.each do |child|
          scalar = child.is_a?(Psych::Nodes::Alias) ? anchors[child.anchor] : child
          next unless scalar.is_a?(Psych::Nodes::Scalar)

          items << [child.start_line, true, scalar.value.to_s]
        end
      elsif rules_value.is_a?(Psych::Nodes::Alias)
        anchored = anchors[rules_value.anchor]
        return nil unless anchored.is_a?(Psych::Nodes::Sequence)

        anchored.children.each do |child|
          scalar = child.is_a?(Psych::Nodes::Alias) ? anchors[child.anchor] : child
          next unless scalar.is_a?(Psych::Nodes::Scalar)

          items << [child.start_line, true, scalar.value.to_s]
        end
      elsif rules_value.nil? ||
            (rules_value.is_a?(Psych::Nodes::Scalar) &&
             rules_value.value.to_s.empty?)
        # `rules:` with only disabled-rule comments below it.
        nil
      else
        return nil
      end

      text.lines.each_with_index do |line, index|
        next unless index > rules_key.start_line && index < section_end
        next if protected_lines[index]

        stripped = line.strip
        next unless stripped.start_with?(FileEditor::DISABLED_PREFIX)

        items << [index, false,
                  stripped.delete_prefix(FileEditor::DISABLED_PREFIX)]
      end

      entries = []
      items.sort_by.with_index { |(line, _enabled, _content), order| [line, order] }
           .each do |_line, enabled, content|
        entry = parse_entry(content, enabled, entries.length + 1,
                            decoded: enabled)
        entries << entry if entry
      end
      entries
    rescue StandardError, SystemStackError
      nil
    end

    # Anchor name -> node, plus source lines that are multiline
    # scalar content (a disabled-rule comment inside a block scalar
    # is payload text, not a disabled rule). Iterative walk.
    def self.collect_anchors_and_protected(root, anchors, protected_lines)
      stack = [root]
      until stack.empty?
        node = stack.pop
        anchors[node.anchor] = node if node.anchor &&
                                       !node.is_a?(Psych::Nodes::Alias)
        if node.is_a?(Psych::Nodes::Scalar) && node.start_line < node.end_line
          # Block scalars: end_line is the following token's line,
          # not content. Quoted/plain: end_line is content.
          last = if [Psych::Nodes::Scalar::LITERAL,
                     Psych::Nodes::Scalar::FOLDED].include?(node.style)
                   node.end_line - 1
                 else
                   node.end_line
                 end
          ((node.start_line + 1)..last).each do |line|
            protected_lines[line] = true
          end
        end
        children = node.respond_to?(:children) ? node.children : nil
        children.each { |child| stack << child } if children
      end
    end

    # Fallback for text the AST path cannot handle. The section
    # header must sit at column 0 (a real top-level key always
    # does; block-scalar content is indented), so payload text
    # cannot start a fake section here either.
    def self.line_entries(text)
      entries = []
      in_rules = false
      text.each_line do |line|
        stripped = line.strip
        if line.match?(/\Arules:[ \t]*(#.*)?\z/)
          in_rules = true
          next
        end
        next unless in_rules
        # A new top-level key ends the rules section.
        break if line.match?(/\A[^\s#-]/) && stripped.include?(":")

        enabled = true
        content = nil
        if stripped.start_with?(FileEditor::DISABLED_PREFIX)
          enabled = false
          content = stripped.delete_prefix(FileEditor::DISABLED_PREFIX)
        elsif (match = stripped.match(/\A-\s+(.+)\z/))
          content = match[1]
        end
        next if content.nil?

        entry = parse_entry(content, enabled, entries.length + 1)
        entries << entry if entry
      end
      entries
    end

    # classical: provider payload entry ("TYPE,payload[,options]",
    # no target field) -- without this, a trailing no-resolve was
    # read as the target and IP/GEO entries lost the option.
    def self.parse_entry(content, enabled, index, decoded: false, classical: false)
      if decoded
        # AST scalar value: already unquoted/unfolded, and a " #"
        # inside it is rule text, not a comment.
        text = content.to_s.strip
        note = nil
        decoded = text
      else
        text, note = split_comment(content.strip)
        decoded = decode_scalar(text)
      end
      return nil if decoded.nil? || decoded.empty?

      pieces = decoded.split(",", -1)
      type = pieces[0].to_s.strip.upcase
      return nil if type.empty?

      if classical && type == "DOMAIN-REGEX" && pieces.length > 2
        # Regex payload may contain commas; a trailing no-resolve
        # is the only option modelled after it.
        if pieces[-1].to_s.strip.downcase == "no-resolve"
          payload = pieces[1..-2].join(",")
          options = ["no-resolve"]
        else
          payload = pieces[1..-1].join(",")
          options = []
        end
        target = nil
      elsif classical
        payload = pieces[1]
        target = nil
        options = pieces[2..-1] || []
      elsif type == "MATCH"
        payload = nil
        target = pieces[1]
        options = pieces[2..-1] || []
      elsif type == "DOMAIN-REGEX" && pieces.length > 3
        # A regex may contain commas; the target is the last field
        # (options after a regex target are not modelled here).
        payload = pieces[1..-2].join(",")
        target = pieces[-1]
        options = []
      else
        payload = pieces[1]
        target = pieces[2]
        options = pieces[3..-1] || []
      end
      options = options.map { |option| option.to_s.strip }.reject(&:empty?)
      Entry.new(
        index: index,
        type: type,
        payload: payload.nil? ? nil : payload.strip,
        target: target.nil? ? nil : target.strip,
        options: options,
        enabled: enabled,
        text: decoded,
        note: note
      )
    end

    def self.split_comment(content)
      if content.start_with?("'", '"')
        quoted = content.match(/\A('(?:[^']|'')*'|"(?:\\.|[^"\\])*")\s+#(.*)\z/)
        return [quoted[1], quoted[2].strip] if quoted
      elsif (comment = content.match(/\s+#(.*)\z/))
        return [content.sub(/\s+#.*\z/, ""), comment[1].strip]
      end
      [content, nil]
    end

    def self.decode_scalar(text)
      stripped = text.strip
      if stripped.start_with?("'") && stripped.end_with?("'") && stripped.length >= 2
        stripped[1...-1].gsub("''", "'")
      elsif stripped.start_with?('"') && stripped.end_with?('"') && stripped.length >= 2
        begin
          JSON.parse(stripped)
        rescue StandardError
          nil
        end
      else
        stripped
      end
    end

    def initialize(entries, providers: [], file_root: DEFAULT_FILE_ROOT,
                   strict_providers: false)
      @entries = entries
      @providers = {}
      Array(providers).each do |provider|
        next unless provider.is_a?(Hash)

        name = provider["name"].to_s
        @providers[name] = provider unless name.empty?
      end
      @file_root = file_root.to_s
      @strict_providers = !!strict_providers
      @provider_cache = {}
    end

    def test(raw_input)
      input = parse_input(raw_input)
      @regex_deadline = monotonic_now + MAX_REGEX_TOTAL_SECONDS
      unknowns = []
      evaluated = 0
      disabled_skipped = 0
      matched = nil

      @entries.each do |entry|
        unless entry.enabled
          disabled_skipped += 1
          next
        end
        evaluated += 1
        verdict, reason, extra = evaluate(entry, input)
        case verdict
        when :match
          matched = entry.to_h.merge(extra || {})
          break
        when :unknown
          unknowns << entry.to_h.merge("reason" => reason)
        end
      end

      {
        "input" => {
          "raw" => raw_input.to_s.strip,
          "host" => input[:host],
          "kind" => input[:kind].to_s,
          "port" => input[:port]
        },
        "matched" => matched,
        "preceding_unknowns" => unknowns.first(MAX_UNKNOWNS_REPORTED),
        "preceding_unknown_count" => unknowns.length,
        "evaluated" => evaluated,
        "disabled_skipped" => disabled_skipped,
        "total_rules" => @entries.length
      }
    end

    # Entries of one configured provider, through the same loader
    # RULE-SET evaluation uses (inline payload, yaml/text file,
    # size/entry caps, realpath symlink safety): {entries:,
    # truncated:, bytes:} or {error: reason}. Public so
    # ProviderSearch can reuse the parsing/safety instead of
    # duplicating it.
    #
    # strict: (provider search, and RULE-SET evaluation of a
    # client-saved draft) additionally enforces the shared
    # ProviderPath policy -- type must be http/file/inline, format
    # yaml/text/mrs or absent, and a configured path must be on
    # the rule_provider/proxy_provider whitelist. Both return
    # entry text to the client (search rows, provider_entry), so
    # neither may read a file the validator would have rejected
    # (the loose loader below accepts any relative path under
    # the OpenClash home, which includes the main config: a
    # crafted draft provider {behavior: classical, format: text,
    # path: ./config.yaml} otherwise leaks config lines verbatim
    # as the matched entry). RULE-SET evaluation of the live
    # file keeps the loose resolution -- live configs with
    # legacy paths must keep evaluating -- and provider_entry
    # passes Redactor.text on every route as defence in depth.
    #
    # max_bytes: caps this load against a caller-wide byte
    # budget (provider search across providers). A file larger
    # than the remaining budget is refused unread ({error:,
    # truncated: true}); an inline payload is cut at the budget
    # with truncated: true. bytes: reports what was charged.
    def provider_entries(name, strict: false, max_bytes: nil)
      provider = @providers[name.to_s]
      return {error: "rule provider \"#{name}\" is not defined"} unless provider

      load_provider(name.to_s, provider, strict: strict, max_bytes: max_bytes)
    end

    private

    def no_resolve?(entry)
      entry.options.any? { |option| option.to_s.downcase == "no-resolve" }
    end

    # Mihomo's `src` option on GEOIP/IP-ASN/IP-CIDR/IP-CIDR6:
    # match the source IP instead of the destination. This
    # tester is given only a destination domain/IP, so the
    # verdict is unknown whatever the input kind -- and
    # no-resolve cannot make it a definite no for a domain,
    # because the lookup never needed the destination resolved.
    SRC_OPTION_TYPES = %w[GEOIP IP-ASN IP-CIDR IP-CIDR6].freeze

    def src_option?(entry)
      SRC_OPTION_TYPES.include?(entry.type) &&
        entry.options.any? { |option| option.to_s.downcase == "src" }
    end

    # "example.com", "example.com:443", "1.2.3.4", "1.2.3.4:53",
    # "::1", "[::1]:443"; a pasted URL keeps only host[:port].
    def parse_input(raw)
      text = raw.to_s.strip
      raise InvalidInput, "enter a domain or IP address" if text.empty?
      if text.length > MAX_INPUT_LENGTH || text.match?(/[\s\x00-\x1f\x7f]/)
        raise InvalidInput, "input contains spaces or control characters"
      end

      text = text.sub(%r{\A[a-z][a-z0-9+.-]*://}i, "")
      text = text.split("/", 2).first.to_s
      text = text.split("@", 2).last.to_s if text.include?("@")
      raise InvalidInput, "enter a domain or IP address" if text.empty?

      host = nil
      port = nil
      if text.start_with?("[")
        match = text.match(/\A\[([^\]]+)\](?::(\d+))?\z/)
        raise InvalidInput, "invalid bracketed IPv6 address" unless match

        host = match[1]
        port = match[2]
      elsif text.count(":") >= 2
        host = text # bare IPv6, no port possible
      elsif text.include?(":")
        host, port = text.split(":", 2)
      else
        host = text
      end
      port = parse_port(port) unless port.nil?
      host = host.to_s.sub(/\.\z/, "")
      raise InvalidInput, "enter a domain or IP address" if host.empty?

      if ip_literal?(host)
        {host: host.downcase, kind: host.include?(":") ? :ipv6 : :ipv4, port: port}
      elsif host.match?(/\A[0-9.]+\z/)
        raise InvalidInput, "\"#{host}\" is not a valid IPv4 address"
      elsif valid_domain?(host)
        {host: host.downcase, kind: :domain, port: port}
      else
        raise InvalidInput, "\"#{host}\" is not a valid domain or IP address"
      end
    end

    def parse_port(value)
      unless value.match?(/\A\d+\z/) && value.to_i.between?(1, 65_535)
        raise InvalidInput, "port must be between 1 and 65535"
      end

      value.to_i
    end

    def ip_literal?(host)
      return false unless host.include?(":") || host.match?(/\A\d+\.\d+\.\d+\.\d+\z/)

      IPAddr.new(host)
      true
    rescue StandardError
      false
    end

    def valid_domain?(host)
      return false if host.length > 253

      host.split(".", -1).all? do |label|
        label.length.between?(1, 63) &&
          label.match?(/\A[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?\z/)
      end
    end

    # Returns [:match|:no|:unknown, reason_or_nil, extra_or_nil].
    def evaluate(entry, input, depth = 0)
      host = input[:host]
      payload = entry.payload.to_s
      # `src` flips GEOIP/IP-ASN/IP-CIDR/IP-CIDR6 to the source
      # IP (see src_option?): unknown for domain and IP input
      # alike, with or without no-resolve. Classical provider
      # entries reach here through the same evaluate, so they
      # inherit the contract.
      return [:unknown, "needs source IP"] if src_option?(entry)

      case entry.type
      when "MATCH"
        [:match, nil]
      when "DOMAIN"
        [host == payload.downcase.sub(/\.\z/, "") ? :match : :no, nil]
      when "DOMAIN-SUFFIX"
        suffix = payload.downcase.sub(/\A\+\./, "").sub(/\A\./, "").sub(/\.\z/, "")
        matched = !suffix.empty? &&
                  (host == suffix || host.end_with?(".#{suffix}"))
        [matched ? :match : :no, nil]
      when "DOMAIN-KEYWORD"
        [!payload.empty? && host.include?(payload.downcase) ? :match : :no, nil]
      when "DOMAIN-REGEX"
        regex_match(payload, host)
      when "IP-CIDR", "IP-CIDR6"
        cidr_match(entry, input)
      when "GEOSITE"
        # GEOSITE is a domain-type rule: it matches on the domain
        # itself via the GeoSite database, so no-resolve (which
        # only stops DNS resolution for IP lookups) cannot make it
        # a definite no-match. Always unknown without the database,
        # domain or IP input, with or without no-resolve.
        [:unknown, UNKNOWN_REASONS[entry.type]]
      when "GEOIP", "IP-ASN"
        # IP-database rules: the verdict needs data this process
        # does not have, so it stays unknown -- except a domain
        # query under no-resolve, which the core must not resolve
        # to an IP for the lookup, making it a definite no-match
        # (same contract as IP-CIDR above). SRC-* rules stay
        # unknown even then: the source side is unknown regardless
        # of resolution.
        if input[:kind] == :domain && no_resolve?(entry)
          [:no, nil]
        else
          [:unknown, UNKNOWN_REASONS[entry.type]]
        end
      when "DST-PORT"
        port_match(payload, input[:port])
      when "RULE-SET"
        if depth.positive?
          [:unknown, "nested RULE-SET not evaluated locally"]
        else
          rule_set_match(entry, input)
        end
      else
        reason = UNKNOWN_REASONS[entry.type] || "rule type not evaluated locally"
        [:unknown, reason]
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rescue StandardError
      Time.now.to_f
    end

    # Aggregate budget across every DOMAIN-REGEX evaluated in one
    # test() call, classical provider entries included: each pattern
    # gets at most MAX_REGEX_SECONDS and never past the shared
    # deadline. Past the deadline the verdict is unknown, not a
    # guessed no -- a later definite match still reports these as
    # preceding unknowns.
    def regex_match(pattern, host)
      deadline = @regex_deadline || (monotonic_now + MAX_REGEX_TOTAL_SECONDS)
      remaining = deadline - monotonic_now
      if remaining <= 0
        return [:unknown, "regular expression time budget exceeded"]
      end

      timeout = [MAX_REGEX_SECONDS, remaining].min
      regex = begin
        Regexp.new(pattern, Regexp::IGNORECASE, timeout: timeout)
      rescue ArgumentError, TypeError
        # Older Ruby without the timeout keyword: no per-pattern
        # bound exists there, but the aggregate deadline still
        # stops further patterns after a slow one returns.
        Regexp.new(pattern, Regexp::IGNORECASE)
      end
      [regex.match?(host) ? :match : :no, nil]
    rescue RegexpError => error
      if defined?(Regexp::TimeoutError) && error.is_a?(Regexp::TimeoutError)
        [:unknown, "regular expression timed out"]
      else
        [:unknown, "invalid regular expression"]
      end
    end

    def cidr_match(entry, input)
      if input[:kind] == :domain
        # The core resolves the domain unless no-resolve is set; a
        # no-resolve IP rule can never match a domain query.
        return [:no, nil] if no_resolve?(entry)

        return [:unknown, "needs DNS resolution"]
      end
      network = IPAddr.new(entry.payload.to_s)
      [network.include?(IPAddr.new(input[:host])) ? :match : :no, nil]
    rescue StandardError
      [:unknown, "invalid CIDR payload"]
    end

    def port_match(payload, port)
      return [:unknown, "no destination port given"] if port.nil?

      matched = payload.split("/").any? do |part|
        if (range = part.match(/\A(\d+)-(\d+)\z/))
          port.between?(range[1].to_i, range[2].to_i)
        elsif part.match?(/\A\d+\z/)
          port == part.to_i
        else
          false
        end
      end
      [matched ? :match : :no, nil]
    end

    # --- RULE-SET local evaluation ---------------------------------

    def rule_set_match(entry, input)
      name = entry.payload.to_s.strip
      provider = @providers[name]
      return [:unknown, "rule provider \"#{name}\" is not defined"] unless provider

      behavior = provider["behavior"].to_s.strip.downcase
      unless %w[domain ipcidr classical].include?(behavior)
        return [:unknown, "rule provider \"#{name}\" has unsupported behavior"]
      end
      # `src` on RULE-SET flips ipcidr/classical matching to the
      # source IP (same contract as IP-CIDR,...,src): the tester
      # has no source IP, so the verdict is unknown for domain
      # and IP input alike -- in particular no-resolve cannot
      # make it a definite no for a domain, and an IP input must
      # not be matched against the destination. Domain behavior
      # matches on the domain itself, so src changes nothing
      # there and stays deterministic.
      if behavior != "domain" &&
         entry.options.any? { |option| option.to_s.downcase == "src" }
        return [:unknown, "needs source IP"]
      end
      if behavior == "ipcidr" && input[:kind] == :domain
        return [:no, nil] if no_resolve?(entry)

        return [:unknown, "needs DNS resolution"]
      end

      loaded = load_provider(name, provider, strict: @strict_providers)
      return [:unknown, loaded[:error]] if loaded[:error]

      verdict, detail = evaluate_provider_entries(behavior, loaded, input)
      case verdict
      when :match
        # The entry is file content returned to the client; a
        # credential-shaped line (live legacy path, or a secret
        # that lives in a real provider file) is masked, exactly
        # like provider-search rows.
        [:match, nil,
         {"provider" => name, "provider_entry" => Redactor.text(detail.to_s)}]
      when :unknown
        [:unknown, detail]
      else
        if loaded[:truncated]
          [:unknown, "rule provider \"#{name}\" entry limit exceeded"]
        else
          [:no, nil]
        end
      end
    end

    # Returns {entries:, truncated:, bytes:} or {error: reason}.
    # Cached per provider name (and load options) so repeated
    # RULE-SET rules read the file once.
    def load_provider(name, provider, strict: false, max_bytes: nil)
      @provider_cache[[name, strict, max_bytes]] ||= begin
        strict_error = strict ? strict_provider_error(provider) : nil
        format = provider_format(provider)
        if strict_error
          {error: strict_error}
        elsif format == "mrs"
          {error: "mrs binary provider cannot be evaluated locally"}
        elsif provider["type"].to_s == "inline"
          entries_result(Array(provider["payload"]).map(&:to_s),
                         max_bytes: max_bytes)
        else
          load_provider_file(name, provider, format,
                             strict: strict, max_bytes: max_bytes)
        end
      end
    end

    # Provider-search gate (see provider_entries): the shared
    # type/format/path whitelist. A configured path must be
    # exactly on the whitelist; an absent/empty path keeps the
    # default rule_provider/<name> probe, and inline payloads
    # need no file at all.
    def strict_provider_error(provider)
      unless ProviderPath.valid_type?(provider["type"])
        return "rule provider type is not supported"
      end
      format = provider["format"]
      unless format.nil? || format.to_s.strip.empty? ||
             ProviderPath.valid_format?(format)
        return "rule provider format is not supported"
      end
      path = provider["path"]
      unless path.nil? || (path.is_a?(String) && path.empty?) ||
             ProviderPath.allowed?(path)
        return "rule provider file path is not allowed"
      end

      nil
    end

    def provider_format(provider)
      format = provider["format"].to_s.strip.downcase
      return format unless format.empty?

      ext = File.extname(provider["path"].to_s).downcase
      return "mrs" if ext == ".mrs"
      return "text" if %w[.list .txt].include?(ext)

      "yaml"
    end

    # Cleaned entries under the entry cap and, when given, a byte
    # budget charged per raw entry (bytes + 1 separator). The
    # walk stops at whichever cap hits first instead of cleaning
    # an unbounded payload and slicing afterwards; truncated is
    # set when entries remain unexamined. bytes: is the charge
    # (for file loads the caller overrides it with the file size,
    # which is what was actually read).
    def entries_result(entries, max_bytes: nil, bytes_override: nil)
      cleaned = []
      bytes = 0
      truncated = false
      entries.each_with_index do |raw, index|
        entry = raw.to_s
        cost = entry.bytesize + 1
        if max_bytes && bytes + cost > max_bytes
          truncated = true
          break
        end
        bytes += cost
        stripped = entry.strip
        next if stripped.empty? || stripped.start_with?("#")

        cleaned << stripped
        if cleaned.length >= MAX_PROVIDER_ENTRIES
          truncated ||= index < entries.length - 1
          break
        end
      end
      {
        entries: cleaned,
        truncated: truncated,
        bytes: bytes_override.nil? ? bytes : bytes_override
      }
    end

    def load_provider_file(name, provider, format, strict: false, max_bytes: nil)
      # Bytes actually read, charged to the caller's budget on
      # EVERY path once the file has been read -- including the
      # error returns below (invalid UTF-8, bad YAML, no payload
      # list, unsupported format). Reporting 0 there let a search
      # read a full 16 MiB bad file per provider without ever
      # denting its 32 MiB total budget.
      bytes_read = 0
      candidate, allowed_dir, error =
        resolve_provider_path(name, provider, strict: strict)
      return {error: error} if error

      # Symlink safety, same approach as ProviderTester#test_file:
      # the real path must stay inside the directory the provider
      # was configured under (default rule_provider/). allowed_dir
      # is anchored at realpath(file_root) plus the configured
      # relative directory and is deliberately NOT realpath'd
      # itself: realpath'ing a symlinked provider directory would
      # bless wherever the link points, which is the escape.
      begin
        real_path = File.realpath(candidate)
      rescue SystemCallError
        return {error: "rule provider file not found: #{File.basename(candidate)}"}
      end
      prefix = allowed_dir.end_with?("/") ? allowed_dir : "#{allowed_dir}/"
      unless real_path.start_with?(prefix)
        return {error: "rule provider file path is not allowed"}
      end
      return {error: "rule provider file is not a regular file"} unless File.file?(real_path)
      file_size = File.size(real_path)
      if file_size > MAX_PROVIDER_BYTES
        return {error: "rule provider file exceeds the size limit",
                truncated: true, bytes: 0}
      end
      # Caller-wide byte budget (provider search): refuse unread
      # rather than reading a file the budget cannot pay for, so
      # later smaller providers can still be searched. The
      # caller marks the search truncated from this result.
      if max_bytes && file_size > max_bytes
        return {error: "rule provider file exceeds the search byte budget",
                truncated: true, bytes: 0}
      end

      limit = max_bytes ? [MAX_PROVIDER_BYTES, max_bytes].min : MAX_PROVIDER_BYTES
      content = File.binread(real_path, limit + 1)
      bytes_read = content.bytesize
      if content.bytesize > limit
        # The file grew past the pre-read size check; charge
        # what was actually read, not 0.
        return {error: "rule provider file exceeds the size limit",
                truncated: true, bytes: bytes_read}
      end
      content = content.force_encoding(Encoding::UTF_8)
      unless content.valid_encoding?
        return {error: "rule provider file is not valid UTF-8",
                bytes: bytes_read}
      end

      if format == "text"
        entries_result(content.lines, bytes_override: content.bytesize)
      elsif format == "yaml"
        # AST fidelity: Psych defaults would read payload entries
        # yes/on as boolean true, Mihomo reads them as strings.
        parsed = FileEditor.load_yaml(content)
        payload = parsed.is_a?(Hash) ? parsed["payload"] : nil
        unless payload.is_a?(Array)
          return {error: "rule provider file has no payload list",
                  bytes: bytes_read}
        end

        entries_result(payload.map(&:to_s),
                       bytes_override: content.bytesize)
      else
        {error: "rule provider format \"#{format}\" cannot be evaluated locally",
         bytes: bytes_read}
      end
    rescue StandardError
      {error: "rule provider file could not be parsed", bytes: bytes_read.to_i}
    end

    # Returns [candidate_path, allowed_dir, error_or_nil].
    def resolve_provider_path(name, provider, strict: false)
      root = File.expand_path(@file_root)
      if strict && provider["path"].is_a?(String) &&
         !provider["path"].empty?
        # Whitelist shape already judged in strict_provider_error;
        # re-parse here so this resolver is safe on its own. The
        # candidate is built from the parsed segments only, never
        # from the configured string.
        parsed_path = ProviderPath.parse(provider["path"])
        return [nil, nil, "rule provider file path is not allowed"] unless parsed_path

        dir, filename = parsed_path
        return [File.join(root, dir, filename), anchored_dir(root, dir), nil]
      end

      configured = provider["path"].to_s.strip
      if configured.empty?
        if name.empty? || name == "." || name.include?("/") ||
           name.include?("\\") || name.include?("..") ||
           name.match?(/[\x00-\x1f\x7f]/)
          return [nil, nil, "rule provider name cannot be used as a file name"]
        end

        dir = File.join(root, "rule_provider")
        extensions = provider_format(provider) == "mrs" ? [".mrs"] : PROVIDER_EXTENSIONS
        found = extensions.map { |ext| File.join(dir, "#{name}#{ext}") }
                          .find { |path| File.exist?(path) }
        return [found, anchored_dir(root, "rule_provider"), nil] if found

        return [File.join(dir, "#{name}.yaml"),
                anchored_dir(root, "rule_provider"),
                "rule provider file not found: #{name}.yaml"]
      end

      # Map the on-router absolute prefix onto the (injectable) file
      # root, like ProviderTester; relative paths resolve under it.
      relative =
        if configured.start_with?("/etc/openclash/")
          configured.delete_prefix("/etc/openclash/")
        elsif configured.start_with?("./")
          configured.delete_prefix("./")
        elsif configured.start_with?("/")
          return [nil, nil, "rule provider file path is not allowed"]
        else
          configured
        end
      candidate = File.expand_path(File.join(root, relative))
      unless candidate.start_with?("#{root}/")
        return [nil, nil, "rule provider file path is not allowed"]
      end

      candidate_dir = File.dirname(candidate)
      relative_dir =
        if candidate_dir == root
          "."
        else
          candidate_dir[(root.length + 1)..-1]
        end
      [candidate, anchored_dir(root, relative_dir), nil]
    end

    # The directory a provider file's real path must stay inside:
    # realpath(file_root) (the root itself may sit under a symlinked
    # /tmp) joined with the configured relative directory, without
    # resolving symlinks in that relative part.
    def anchored_dir(root, relative_dir)
      real_root =
        begin
          File.realpath(root)
        rescue SystemCallError
          File.expand_path(root)
        end
      return real_root if relative_dir.nil? || relative_dir.empty? ||
                          relative_dir == "."

      File.join(real_root, relative_dir)
    end

    def evaluate_provider_entries(behavior, loaded, input)
      entries = loaded[:entries]
      case behavior
      when "domain"
        return [:no, nil] if input[:kind] != :domain

        index = loaded[:domain_index] ||= build_domain_index(entries)
        hit = domain_index_lookup(index, input[:host])
        hit ? [:match, hit] : [:no, nil]
      when "ipcidr"
        networks = loaded[:networks] ||= entries.map do |entry|
          begin
            [IPAddr.new(entry), entry]
          rescue StandardError
            nil
          end
        end.compact
        address = IPAddr.new(input[:host])
        hit = networks.find { |network, _entry| network.include?(address) }
        hit ? [:match, hit[1]] : [:no, nil]
      when "classical"
        unknown_reason = nil
        entries.each_with_index do |line, idx|
          sub = self.class.parse_entry(line.sub(/\A-\s+/, ""), true, idx + 1, classical: true)
          next unless sub

          verdict, reason, = evaluate(sub, input, 1)
          return [:match, line] if verdict == :match

          unknown_reason ||= reason if verdict == :unknown
        end
        unknown_reason ? [:unknown, unknown_reason] : [:no, nil]
      end
    end

    # Keys: "exact:<domain>", "suffix:<domain>" (+. apex+subdomains),
    # "sub:<domain>" (. subdomains only). Values: original entry.
    def build_domain_index(entries)
      index = {}
      entries.each do |entry|
        value = entry.downcase.sub(/\.\z/, "")
        key =
          if value.start_with?("+.")
            "suffix:#{value[2..-1]}"
          elsif value.start_with?("*.")
            "sub:#{value[2..-1]}"
          elsif value.start_with?(".")
            "sub:#{value[1..-1]}"
          else
            "exact:#{value}"
          end
        index[key] ||= entry
      end
      index
    end

    def domain_index_lookup(index, host)
      return index["exact:#{host}"] if index.key?("exact:#{host}")
      return index["suffix:#{host}"] if index.key?("suffix:#{host}")

      labels = host.split(".")
      (1...labels.length).each do |i|
        parent = labels[i..-1].join(".")
        return index["suffix:#{parent}"] if index.key?("suffix:#{parent}")
        return index["sub:#{parent}"] if index.key?("sub:#{parent}")
      end
      nil
    end
  end
end
