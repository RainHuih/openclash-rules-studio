require "json"
require "net/http"

module OpenclashRulesStudio
  # Aggregates the Mihomo external-controller GET /connections snapshot
  # by matched rule, so the UI can show which rules current traffic is
  # actually hitting. Pure aggregation (aggregate) is separate from
  # fetching (fetch) so it can be tested without a controller.
  #
  # Shape:
  #   {available: true, total: Integer,
  #    by_rule: [{rule:, type:, count:, upload:, download:}, ...]}
  #   {available: false}   # no controller answer / malformed payload
  #
  # `rule` is the reconstructed "TYPE,payload" (just "TYPE" when the
  # payload is empty, e.g. MATCH); `type` is the rule type alone.
  # by_rule is sorted by count desc, then total bytes desc, then rule
  # asc, so the order is deterministic for equal rows.
  module RuleStats
    module_function

    CONNECTIONS_PATH = "/connections"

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

      groups = {}
      total = 0
      connections.each do |connection|
        next unless connection.is_a?(Hash)

        total += 1
        type = field(connection, "rule").to_s.strip
        type = "UNKNOWN" if type.empty?
        payload = field(connection, "rulePayload").to_s.strip
        rule = payload.empty? ? type : "#{type},#{payload}"
        group = groups[rule] ||= {
          rule: rule, type: type, count: 0, upload: 0, download: 0
        }
        group[:count] += 1
        group[:upload] += bytes(field(connection, "upload"))
        group[:download] += bytes(field(connection, "download"))
      end

      by_rule = groups.values.sort_by do |group|
        [-group[:count], -(group[:upload] + group[:download]), group[:rule]]
      end
      {available: true, total: total, by_rule: by_rule}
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
  end
end
