#!/bin/sh
# On-router regression checks against a live OpenClash installation.
#
# The generic checks (files present, services running) always run.
# Invariants that depend on a specific router configuration — provider
# names, rule order, payload counts, source URLs, policy-group names —
# are opt-in via environment variables and are skipped with a message
# when the corresponding variable is unset, so this script carries no
# assumptions about any particular setup. Example (synthetic values):
#
#   OC_TEST_PROVIDER_A=ProviderA \
#   OC_TEST_PROVIDER_B=ProviderB \
#   OC_TEST_PROVIDER_C=ProviderC \
#   OC_TEST_PROVIDER_A_URL=https://example.com/ProviderA.yaml \
#   OC_TEST_PROVIDER_B_URL=https://example.com/ProviderB.yaml \
#   OC_TEST_PROVIDER_A_COUNT=5 \
#   OC_TEST_PROVIDER_B_COUNT=38 \
#   OC_TEST_SELECTOR_GROUP="Example Selector" \
#   OC_TEST_SMART_GROUP="Example Smart" \
#   OC_TEST_PROXY_PROVIDER_FILE=/etc/openclash/proxy_provider/example.yaml \
#     sh tests/integration/test_openclash_regressions.sh
#
# Rule order is checked as A before B before C when all three provider
# names are set.
set -eu

rules=/etc/openclash/custom/openclash_custom_rules.list
providers=/etc/openclash/rule_provider
plugin=/usr/libexec/openclash-rules-studio

# Synthetic defaults keep the script readable; the *_set flags decide
# whether the matching invariant actually runs.
provider_a=${OC_TEST_PROVIDER_A:-ProviderA}
provider_b=${OC_TEST_PROVIDER_B:-ProviderB}
provider_c=${OC_TEST_PROVIDER_C:-ProviderC}
provider_a_set=${OC_TEST_PROVIDER_A+x}
provider_b_set=${OC_TEST_PROVIDER_B+x}
provider_c_set=${OC_TEST_PROVIDER_C+x}

skip() {
  echo "skip: $1 (set $2 to enable)"
}

[ -f "$rules" ] || {
  echo "custom rules file is missing" >&2
  exit 1
}
[ -f "$plugin/lib/runtime.rb" ] || {
  echo "Rules Studio is not installed" >&2
  exit 1
}

# The custom rules file must stay parseable YAML with a rule-providers map.
ruby -ryaml -e '
  config = YAML.safe_load(File.read(ARGV[0])) || {}
  abort "rule-providers is not a map" unless config["rule-providers"].is_a?(Hash)
' "$rules"

# --- Provider presence and rule order -------------------------------------
if [ -n "$provider_a_set" ] && [ -n "$provider_b_set" ] && [ -n "$provider_c_set" ]; then
  for name in "$provider_a" "$provider_b" "$provider_c"; do
    grep -Fq "RULE-SET,$name," "$rules" || {
      echo "missing rule: $name" >&2
      exit 1
    }
  done

  line_a=$(grep -nF "RULE-SET,$provider_a," "$rules" | head -1 | cut -d: -f1)
  line_b=$(grep -nF "RULE-SET,$provider_b," "$rules" | head -1 | cut -d: -f1)
  line_c=$(grep -nF "RULE-SET,$provider_c," "$rules" | head -1 | cut -d: -f1)
  [ "$line_a" -lt "$line_b" ] && [ "$line_b" -lt "$line_c" ] || {
    echo "rule order changed: $provider_a=$line_a $provider_b=$line_b $provider_c=$line_c" >&2
    exit 1
  }
else
  skip "provider presence and rule order" \
    "OC_TEST_PROVIDER_A, OC_TEST_PROVIDER_B and OC_TEST_PROVIDER_C"
fi

# --- Provider payload counts (downloaded files) ---------------------------
check_payload_count() {
  # $1 = provider name, $2 = expected count, $3 = env var name for messages
  count=$(ruby -ryaml -e 'puts Array(YAML.safe_load(File.read(ARGV[0]))["payload"]).length' \
    "$providers/$1.yaml")
  [ "$count" -eq "$2" ] || {
    echo "unexpected $1 provider count: $count (expected $2 via $3)" >&2
    exit 1
  }
}

if [ -n "$provider_a_set" ] && [ -n "${OC_TEST_PROVIDER_A_COUNT+x}" ]; then
  check_payload_count "$provider_a" "$OC_TEST_PROVIDER_A_COUNT" OC_TEST_PROVIDER_A_COUNT
else
  skip "provider A payload count" "OC_TEST_PROVIDER_A and OC_TEST_PROVIDER_A_COUNT"
fi

if [ -n "$provider_b_set" ] && [ -n "${OC_TEST_PROVIDER_B_COUNT+x}" ]; then
  check_payload_count "$provider_b" "$OC_TEST_PROVIDER_B_COUNT" OC_TEST_PROVIDER_B_COUNT
else
  skip "provider B payload count" "OC_TEST_PROVIDER_B and OC_TEST_PROVIDER_B_COUNT"
fi

# --- Provider type and source URLs ----------------------------------------
if { [ -n "$provider_a_set" ] && [ -n "${OC_TEST_PROVIDER_A_URL+x}" ]; } ||
   { [ -n "$provider_b_set" ] && [ -n "${OC_TEST_PROVIDER_B_URL+x}" ]; }; then
  OC_TEST_PROVIDER_A="$provider_a" OC_TEST_PROVIDER_B="$provider_b" \
  OC_TEST_PROVIDER_A_SET="$provider_a_set" OC_TEST_PROVIDER_B_SET="$provider_b_set" \
  ruby -ryaml <<'RUBY'
rules_path = "/etc/openclash/custom/openclash_custom_rules.list"
expected = {}
if ENV["OC_TEST_PROVIDER_A_URL"] && !ENV["OC_TEST_PROVIDER_A_SET"].to_s.empty?
  expected[ENV.fetch("OC_TEST_PROVIDER_A")] = ENV.fetch("OC_TEST_PROVIDER_A_URL")
end
if ENV["OC_TEST_PROVIDER_B_URL"] && !ENV["OC_TEST_PROVIDER_B_SET"].to_s.empty?
  expected[ENV.fetch("OC_TEST_PROVIDER_B")] = ENV.fetch("OC_TEST_PROVIDER_B_URL")
end
providers = YAML.safe_load(File.read(rules_path)).fetch("rule-providers")
expected.each do |name, url|
  provider = providers.fetch(name)
  abort "#{name} must use HTTP" unless provider["type"] == "http"
  abort "#{name} has the wrong source URL" unless provider["url"] == url
end
RUBY
else
  skip "provider source URLs" \
    "OC_TEST_PROVIDER_A/OC_TEST_PROVIDER_A_URL or OC_TEST_PROVIDER_B/OC_TEST_PROVIDER_B_URL"
fi

# --- Policy groups and controller-loaded providers ------------------------
if [ -n "${OC_TEST_SELECTOR_GROUP+x}" ] || [ -n "${OC_TEST_SMART_GROUP+x}" ] ||
   { [ -n "$provider_a_set" ] && [ -n "${OC_TEST_PROVIDER_A_COUNT+x}" ]; } ||
   { [ -n "$provider_b_set" ] && [ -n "${OC_TEST_PROVIDER_B_COUNT+x}" ]; }; then
  OC_TEST_PROVIDER_A="$provider_a" OC_TEST_PROVIDER_B="$provider_b" \
  OC_TEST_PROVIDER_A_SET="$provider_a_set" OC_TEST_PROVIDER_B_SET="$provider_b_set" \
  ruby -I "$plugin/lib" <<'RUBY'
require "openclash_rules_studio"

client = OpenclashRulesStudio::MihomoClient.new
groups = client.groups

if (name = ENV["OC_TEST_SELECTOR_GROUP"])
  group = groups.find { |entry| entry["name"] == name }
  abort "selector group #{name.inspect} is missing" unless group && group["type"] == "Selector"
end
if (name = ENV["OC_TEST_SMART_GROUP"])
  group = groups.find { |entry| entry["name"] == name }
  abort "smart group #{name.inspect} is missing or not Smart" unless group && group["type"] == "Smart"
end

expected = {}
if ENV["OC_TEST_PROVIDER_A_COUNT"] && !ENV["OC_TEST_PROVIDER_A_SET"].to_s.empty?
  expected[ENV.fetch("OC_TEST_PROVIDER_A")] = Integer(ENV.fetch("OC_TEST_PROVIDER_A_COUNT"))
end
if ENV["OC_TEST_PROVIDER_B_COUNT"] && !ENV["OC_TEST_PROVIDER_B_SET"].to_s.empty?
  expected[ENV.fetch("OC_TEST_PROVIDER_B")] = Integer(ENV.fetch("OC_TEST_PROVIDER_B_COUNT"))
end
unless expected.empty?
  response = client.send(:request, Net::HTTP::Get.new("/providers/rules"))
  abort "rule provider API returned #{response.code}" unless response.code.to_i == 200
  providers = JSON.parse(response.body).fetch("providers")
  expected.each do |name, count|
    provider = providers.fetch(name)
    abort "#{name} is not loaded as HTTP" unless provider["vehicleType"] == "HTTP"
    abort "#{name} loaded #{provider["ruleCount"]} rules instead of #{count}" unless provider["ruleCount"] == count
  end
end
RUBY
else
  skip "policy groups and controller-loaded providers" \
    "OC_TEST_SELECTOR_GROUP, OC_TEST_SMART_GROUP, or provider name/count pairs"
fi

# --- Proxy provider file ----------------------------------------------------
if [ -n "${OC_TEST_PROXY_PROVIDER_FILE+x}" ]; then
  test -s "$OC_TEST_PROXY_PROVIDER_FILE"
else
  skip "proxy provider file check" "OC_TEST_PROXY_PROVIDER_FILE"
fi

/etc/init.d/openclash status >/dev/null
/etc/init.d/uhttpd status >/dev/null

echo "OpenClash regressions: ok"
