require "json"
require "net/http"

module OpenclashRulesStudio
  # Aggregates the Mihomo external-controller GET /connections snapshot
  # by matched rule, so the UI can show which rules current traffic is
  # actually hitting. Pure aggregation (aggregate) is separate from
  # fetching (fetch) so it can be tested without a controller.
  #
  # Shape:
  #   {available: true, total: Integer, truncated: true/false,
  #    by_rule: [{rule:, type:, count:, upload:, download:}, ...]}
  #   {available: false}   # no controller answer / malformed payload
  #
  # Aggregation input is capped at MAX_CONNECTIONS connections so a
  # controller reporting an unbounded snapshot cannot make this
  # decorative endpoint do unbounded work; truncated is true when
  # the cap cut the input (total/by_rule then describe only the
  # connections processed). The application layer additionally caps
  # the by_rule rows it returns.
  #
  # `rule` is the reconstructed "TYPE,payload" (just "TYPE" when the
  # payload is empty, e.g. MATCH); `type` is the rule type alone, in
  # the spelling Mihomo reported first for that group. by_rule is
  # sorted by count desc, then total bytes desc, then rule asc, so
  # the order is deterministic for equal rows.
  #
  # Payloads are canonicalised before grouping, because Mihomo's
  # rulePayload spelling need not match the draft rule's spelling of
  # the same rule: DOMAIN/DOMAIN-SUFFIX payloads lose a leading
  # "+."/"." and trailing dot and are lowercased, DOMAIN-KEYWORD and
  # GEOSITE are lowercased, GEOIP is uppercased, PROCESS-NAME is
  # lowercased (Mihomo matches process names case-insensitively),
  # and IP-CIDR/IP-CIDR6/SRC-IP-CIDR payloads are masked to their
  # network address with an explicit prefix (a bare address becomes
  # /32 or /128) and IPv6 addresses are compressed, so
  # "192.0.2.1/24", "192.0.2.0/24" and the expanded form of an IPv6
  # network aggregate into one row. Unparseable payloads are kept
  # verbatim. Rule types group case/separator-insensitively
  # ("DomainSuffix" with "DOMAIN-SUFFIX").
  module RuleStats
    module_function

    CONNECTIONS_PATH = "/connections"
    MAX_CONNECTIONS = 100_000

    # Accepts the parsed /connections Hash (string or symbol keys) or
    # the raw JSON String body. nil, unparseable JSON, a non-Hash
    # payload, or a missing/non-Array "connections" value all mean
    # "not available" rather than "zero connections": a controller
    # that answered with an empty list is available with total 0.
    def aggregate(connections_json)
      parsed = parse(connections_json)
      return {available: false} unless parsed.is_a?(Hash)

      connections = parsed["connections"] || parsed[:connections]
      return {available: false} unless connections.is_a?(Array)

      truncated = connections.length > MAX_CONNECTIONS
      groups = {}
      total = 0
      connections.first(MAX_CONNECTIONS).each do |connection|
        next unless connection.is_a?(Hash)

        total += 1
        type = field(connection, "rule").to_s.strip
        type = "UNKNOWN" if type.empty?
        payload = canonical_payload(
          type, field(connection, "rulePayload").to_s.strip
        )
        rule = payload.empty? ? type : "#{type},#{payload}"
        group = groups[[type_key(type), payload]] ||= {
          rule: rule, type: type, count: 0, upload: 0, download: 0
        }
        group[:count] += 1
        group[:upload] += bytes(field(connection, "upload"))
        group[:download] += bytes(field(connection, "download"))
      end

      by_rule = groups.values.sort_by do |group|
        [-group[:count], -(group[:upload] + group[:download]), group[:rule]]
      end
      {available: true, total: total, truncated: truncated,
       by_rule: by_rule}
    end

    # Fetch + aggregate in one step. `client` may be:
    #   * a callable, called with CONNECTIONS_PATH, returning the
    #     response body String, a parsed Hash, or a response-like
    #     object answering #code/#body (e.g. Net::HTTPResponse);
    #   * a MihomoClient (or anything with a #request method taking a
    #     Net::HTTP request). MihomoClient#request is private and this
    #     module must not edit that file, so it is invoked via #send;
    #     that reuses its endpoint/secret/timeout handling exactly as
    #     controller_groups does instead of duplicating it.
    # Any failure (no client, no endpoint, non-200, exception,
    # malformed body) degrades to {available: false}.
    def fetch(client)
      return {available: false} if client.nil?

      result =
        if client.respond_to?(:call)
          client.call(CONNECTIONS_PATH)
        elsif client.respond_to?(:request, true)
          client.send(:request, Net::HTTP::Get.new(CONNECTIONS_PATH))
        else
          return {available: false}
        end
      aggregate_response(result)
    rescue StandardError
      {available: false}
    end

    def aggregate_response(result)
      return {available: false} if result.nil?
      return aggregate(result) if result.is_a?(Hash) || result.is_a?(String)

      if result.respond_to?(:code) && result.respond_to?(:body)
        return {available: false} unless result.code.to_i == 200

        return aggregate(result.body)
      end
      {available: false}
    end

    def parse(value)
      return value if value.is_a?(Hash)
      return nil unless value.is_a?(String) && !value.strip.empty?

      JSON.parse(value)
    rescue StandardError
      nil
    end

    def field(hash, key)
      hash.key?(key) ? hash[key] : hash[key.to_sym]
    end

    # Mihomo reports byte counters as non-negative integers; anything
    # else (missing, negative, non-numeric) counts as 0 rather than
    # poisoning the sums.
    def bytes(value)
      number = Integer(value)
      number.negative? ? 0 : number
    rescue StandardError
      begin
        number = Float(value).to_i
        number.negative? ? 0 : number
      rescue StandardError
        0
      end
    end

    # --- payload canonicalisation ------------------------------------

    # "DOMAIN-SUFFIX" / "DomainSuffix" / "domain_suffix" -> "domainsuffix"
    def type_key(type)
      type.downcase.gsub(/[-_\s]/, "")
    end

    def canonical_payload(type, payload)
      return payload if payload.empty?

      canonical =
        case type_key(type)
        when "domain", "domainsuffix"
          payload.downcase.sub(/\A\+\./, "").sub(/\A\./, "").sub(/\.\z/, "")
        when "domainkeyword", "geosite", "processname"
          payload.downcase
        when "geoip"
          payload.upcase
        when "ipcidr", "ipcidr6", "srcipcidr", "srcipcidr6"
          canonical_cidr(payload)
        end
      canonical.nil? || canonical.empty? ? payload : canonical
    end

    # "192.0.2.1/24" -> "192.0.2.0/24", "192.0.2.7" -> "192.0.2.7/32",
    # expanded IPv6 -> compressed masked form. nil when unparseable
    # (zone ids, brackets, leading-zero IPv4, bad prefix), so the
    # caller keeps the reported spelling instead of guessing. Parsed
    # by hand: the router Ruby may lack stdlib ipaddr (runtime.rb
    # ships a fallback without a canonical formatter).
    def canonical_cidr(payload)
      return nil if payload.include?("%") || payload.start_with?("[") ||
                    payload.match?(/\s/)

      parts = payload.split("/", -1)
      return nil if parts.length > 2 || parts[0].empty?

      address = parts[0]
      width = address.include?(":") ? 128 : 32
      prefix =
        if parts.length == 2
          return nil unless parts[1].match?(/\A\d+\z/)

          parts[1].to_i
        else
          width
        end
      return nil unless prefix.between?(0, width)

      bits = address_bits(address, width)
      return nil if bits.nil?

      shift = width - prefix
      network = (bits >> shift) << shift
      "#{format_address(network, width)}/#{prefix}"
    end

    def address_bits(address, width)
      return ipv4_bits(address) if width == 32

      halves = address.split("::", -1)
      return nil if halves.length > 2

      if halves.length == 2
        left = ipv6_side(halves[0], false)
        right = ipv6_side(halves[1], true)
        return nil if left.nil? || right.nil?

        missing = 8 - left.length - right.length
        return nil if missing < 1

        groups = left + Array.new(missing, 0) + right
      else
        groups = ipv6_side(address, true)
        return nil if groups.nil? || groups.length != 8
      end
      groups.inject(0) { |sum, group| (sum << 16) | group }
    end

    def ipv6_side(text, allow_ipv4)
      return [] if text.empty?

      groups = text.split(":", -1)
      values = []
      groups.each_with_index do |group, index|
        if group.include?(".")
          return nil unless allow_ipv4 && index == groups.length - 1

          bits = ipv4_bits(group)
          return nil if bits.nil?

          values << (bits >> 16)
          values << (bits & 0xffff)
        else
          return nil unless group.match?(/\A[0-9a-fA-F]{1,4}\z/)

          values << group.to_i(16)
        end
      end
      values
    end

    def ipv4_bits(address)
      parts = address.split(".", -1)
      return nil unless parts.length == 4
      # Reject octal-looking leading zeros, as runtime.rb does.
      return nil unless parts.all? do |part|
        part.match?(/\A(0|[1-9]\d*)\z/) && part.to_i.between?(0, 255)
      end

      parts.map(&:to_i).inject(0) { |sum, part| (sum << 8) | part }
    end

    def format_address(bits, width)
      if width == 32
        [24, 16, 8, 0].map { |shift| (bits >> shift) & 0xff }.join(".")
      else
        groups = (0..7).map { |i| (bits >> (112 - 16 * i)) & 0xffff }
        format_ipv6(groups)
      end
    end

    # RFC 5952: lowercase, longest run of two or more zero groups
    # compressed to "::" (first such run wins ties).
    def format_ipv6(groups)
      best_start = nil
      best_length = 0
      index = 0
      while index < groups.length
        if groups[index].zero?
          finish = index
          finish += 1 while finish < groups.length && groups[finish].zero?
          if finish - index > best_length
            best_start = index
            best_length = finish - index
          end
          index = finish
        else
          index += 1
        end
      end
      hex = groups.map { |group| group.to_s(16) }
      return hex.join(":") if best_length < 2

      left = hex[0...best_start].join(":")
      right = hex[(best_start + best_length)..-1].join(":")
      "#{left}::#{right}"
    end
  end
end
