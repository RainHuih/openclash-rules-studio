require_relative "test_helper"
$LOAD_PATH.unshift File.join(
  TestPaths::PACKAGE, "root", "usr", "libexec", "openclash-rules-studio", "lib"
)
require "rule_stats"

class RuleStatsTest < Minitest::Test
  include OpenclashRulesStudio

  def connection(rule, payload, upload, download)
    {"rule" => rule, "rulePayload" => payload,
     "upload" => upload, "download" => download}
  end

  def test_aggregate_groups_by_rule_and_sums_bytes
    result = RuleStats.aggregate({"connections" => [
      connection("DOMAIN-SUFFIX", "example.com", 100, 900),
      connection("DOMAIN-SUFFIX", "example.com", 50, 100),
      connection("DOMAIN", "exact.example.org", 10, 20),
      connection("MATCH", "", 1, 2)
    ]})

    assert_equal true, result[:available]
    assert_equal 4, result[:total]
    assert_equal [
      {rule: "DOMAIN-SUFFIX,example.com", type: "DOMAIN-SUFFIX",
       count: 2, upload: 150, download: 1000},
      {rule: "DOMAIN,exact.example.org", type: "DOMAIN",
       count: 1, upload: 10, download: 20},
      {rule: "MATCH", type: "MATCH", count: 1, upload: 1, download: 2}
    ], result[:by_rule]
  end

  def test_aggregate_accepts_json_string_and_symbol_keys
    json = JSON.generate({"connections" => [
      connection("IP-CIDR", "10.0.0.0/8", 3, 4)
    ]})
    assert_equal 1, RuleStats.aggregate(json)[:total]

    symbol = {connections: [{rule: "GEOIP", rulePayload: "CN",
                              upload: 5, download: 6}]}
    assert_equal "GEOIP,CN", RuleStats.aggregate(symbol)[:by_rule][0][:rule]
  end

  def test_aggregate_empty_connections_is_available
    assert_equal({available: true, total: 0, truncated: false, by_rule: []},
                 RuleStats.aggregate({"connections" => []}))
  end

  def test_aggregate_malformed_input_is_unavailable
    [nil, "", "not json", "[]", "{}", {}, {"connections" => nil},
     {"connections" => {}}, 42, []].each do |input|
      assert_equal({available: false}, RuleStats.aggregate(input),
                   "expected unavailable for #{input.inspect}")
    end
  end

  def test_aggregate_tolerates_malformed_connection_entries
    result = RuleStats.aggregate({"connections" => [
      nil, "junk",
      {"rule" => "", "rulePayload" => nil, "upload" => "x",
       "download" => -5},
      connection("DOMAIN-SUFFIX", "example.com", "12", 8.9)
    ]})

    assert_equal 2, result[:total]
    unknown = result[:by_rule].find { |row| row[:type] == "UNKNOWN" }
    assert_equal({rule: "UNKNOWN", type: "UNKNOWN", count: 1,
                  upload: 0, download: 0}, unknown)
    suffix = result[:by_rule].find { |row| row[:type] == "DOMAIN-SUFFIX" }
    assert_equal 12, suffix[:upload]
    assert_equal 8, suffix[:download]
  end

  def test_aggregate_sort_is_deterministic
    result = RuleStats.aggregate({"connections" => [
      connection("DOMAIN", "b.example.com", 0, 10),
      connection("DOMAIN", "a.example.com", 0, 10),
      connection("DOMAIN", "c.example.com", 0, 99)
    ]})
    assert_equal %w[DOMAIN,c.example.com DOMAIN,a.example.com
                    DOMAIN,b.example.com],
                 result[:by_rule].map { |row| row[:rule] }
  end

  # Mihomo's rulePayload spelling need not match the draft spelling:
  # "+.example.com", "Example.COM." and "example.com" are one rule.
  def test_aggregate_normalizes_domain_payloads
    result = RuleStats.aggregate({"connections" => [
      connection("DOMAIN-SUFFIX", "+.example.com", 1, 2),
      connection("DomainSuffix", "Example.COM.", 3, 4),
      connection("DOMAIN-SUFFIX", "example.com", 5, 6),
      connection("DOMAIN-KEYWORD", "Track", 1, 1),
      connection("DOMAIN-KEYWORD", "track", 1, 1)
    ]})

    assert_equal 5, result[:total]
    suffix = result[:by_rule].find { |row| row[:count] == 3 }
    assert_equal "example.com", suffix[:rule].split(",", 2).last
    assert_equal 9, suffix[:upload]
    assert_equal 12, suffix[:download]
    keyword = result[:by_rule].find { |row| row[:rule].include?("track") }
    assert_equal 2, keyword[:count]
  end

  # CIDR host bits are masked, a bare address is a host route, and
  # IPv6 spellings compress to one canonical form.
  def test_aggregate_normalizes_cidr_payloads
    result = RuleStats.aggregate({"connections" => [
      connection("IP-CIDR", "192.0.2.1/24", 1, 0),
      connection("IPCIDR", "192.0.2.0/24", 2, 0),
      connection("IP-CIDR", "198.51.100.7", 4, 0),
      connection("IP-CIDR", "198.51.100.7/32", 8, 0),
      connection("IP-CIDR6", "2001:0db8:0000:0000:0000:0000:0000:0001/64", 16, 0),
      connection("IP-CIDR6", "2001:db8::/64", 32, 0),
      connection("IP-CIDR6", "2001:db8:0:0:0:0:0:1", 64, 0),
      connection("IP-CIDR6", "2001:db8::1/128", 128, 0)
    ]})

    by_payload = result[:by_rule].map do |row|
      [row[:rule].split(",", 2).last, row[:count], row[:upload]]
    end
    assert_equal [
      ["192.0.2.0/24", 2, 3],
      ["198.51.100.7/32", 2, 12],
      ["2001:db8::/64", 2, 48],
      ["2001:db8::1/128", 2, 192]
    ], by_payload.sort
  end

  def test_aggregate_process_name_is_case_insensitive
    result = RuleStats.aggregate({"connections" => [
      connection("PROCESS-NAME", "Curl", 1, 2),
      connection("ProcessName", "curl", 3, 4),
      connection("PROCESS-NAME", "CURL", 5, 6)
    ]})

    assert_equal 1, result[:by_rule].length
    assert_equal 3, result[:by_rule].first[:count]
    assert_equal "curl", result[:by_rule].first[:rule].split(",", 2).last
  end

  def test_aggregate_keeps_unparseable_cidr_payload_verbatim
    result = RuleStats.aggregate({"connections" => [
      connection("IP-CIDR", "not-a-cidr", 1, 2),
      connection("IP-CIDR", "192.0.2.0/33", 1, 2)
    ]})
    assert_equal %w[IP-CIDR,192.0.2.0/33 IP-CIDR,not-a-cidr],
                 result[:by_rule].map { |row| row[:rule] }.sort
  end

  # Aggregation input is capped: connections past MAX_CONNECTIONS
  # are not processed and the result says so, instead of doing
  # unbounded work on a huge controller snapshot.
  def test_aggregate_caps_connections_processed
    over = Array.new(RuleStats::MAX_CONNECTIONS + 5) do
      connection("DOMAIN-SUFFIX", "example.com", 1, 1)
    end
    result = RuleStats.aggregate({"connections" => over})
    assert_equal true, result[:truncated]
    assert_equal RuleStats::MAX_CONNECTIONS, result[:total]
    assert_equal RuleStats::MAX_CONNECTIONS,
                 result[:by_rule].first[:count]
    assert_equal RuleStats::MAX_CONNECTIONS,
                 result[:by_rule].first[:upload]

    at_cap = Array.new(RuleStats::MAX_CONNECTIONS) do
      connection("MATCH", "", 0, 0)
    end
    result = RuleStats.aggregate({"connections" => at_cap})
    assert_equal false, result[:truncated]
    assert_equal RuleStats::MAX_CONNECTIONS, result[:total]
  end

  def test_fetch_with_callable_returning_body_or_hash
    seen_path = nil
    body = JSON.generate({"connections" => [
      connection("MATCH", "", 1, 1)
    ]})
    result = RuleStats.fetch(->(path) { seen_path = path; body })
    assert_equal "/connections", seen_path
    assert_equal 1, result[:total]

    result = RuleStats.fetch(->(_path) { {"connections" => []} })
    assert_equal({available: true, total: 0, truncated: false, by_rule: []}, result)
  end

  def test_fetch_with_response_like_and_non_200
    response = Struct.new(:code, :body).new(
      "200", JSON.generate({"connections" => []})
    )
    assert_equal true, RuleStats.fetch(->(_path) { response })[:available]

    unauthorized = Struct.new(:code, :body).new("401", "{}")
    assert_equal({available: false},
                 RuleStats.fetch(->(_path) { unauthorized }))
  end

  # MihomoClient#request is private; fetch must reuse it as-is.
  def test_fetch_reuses_private_request_method
    client = Object.new
    body = JSON.generate({"connections" => [
      connection("DOMAIN-SUFFIX", "example.com", 7, 8)
    ]})
    response = Struct.new(:code, :body).new("200", body)
    client.define_singleton_method(:request) do |request|
      raise "wrong path" unless request.path == "/connections"

      response
    end
    client.singleton_class.send(:private, :request)

    result = RuleStats.fetch(client)
    assert_equal 1, result[:total]
    assert_equal 8, result[:by_rule][0][:download]
  end

  def test_fetch_failures_are_unavailable
    assert_equal({available: false}, RuleStats.fetch(nil))
    assert_equal({available: false}, RuleStats.fetch(Object.new))
    assert_equal({available: false},
                 RuleStats.fetch(->(_path) { raise "boom" }))
    assert_equal({available: false}, RuleStats.fetch(->(_path) { nil }))
  end
end
