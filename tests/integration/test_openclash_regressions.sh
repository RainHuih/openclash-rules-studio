#!/bin/sh
set -eu

rules=/etc/openclash/custom/openclash_custom_rules.list
providers=/etc/openclash/rule_provider
plugin=/usr/libexec/openclash-rules-studio

[ -f "$rules" ] || {
  echo "custom rules file is missing" >&2
  exit 1
}
[ -f "$plugin/lib/runtime.rb" ] || {
  echo "Rules Studio is not installed" >&2
  exit 1
}

for name in AppleFlow-Siri-Direct AppleFlow-AI-All LinkedIn; do
  grep -Fq "RULE-SET,$name," "$rules" || {
    echo "missing rule: $name" >&2
    exit 1
  }
done

siri=$(grep -nF 'RULE-SET,AppleFlow-Siri-Direct,' "$rules" | head -1 | cut -d: -f1)
ai=$(grep -nF 'RULE-SET,AppleFlow-AI-All,' "$rules" | head -1 | cut -d: -f1)
linkedin=$(grep -nF 'RULE-SET,LinkedIn,' "$rules" | head -1 | cut -d: -f1)
[ "$siri" -lt "$ai" ] && [ "$ai" -lt "$linkedin" ] || {
  echo "rule order changed: Siri=$siri AI=$ai LinkedIn=$linkedin" >&2
  exit 1
}

siri_count=$(ruby -ryaml -e 'puts Array(YAML.safe_load(File.read(ARGV[0]))["payload"]).length' "$providers/AppleFlow-Siri-Direct.yaml")
ai_count=$(ruby -ryaml -e 'puts Array(YAML.safe_load(File.read(ARGV[0]))["payload"]).length' "$providers/AppleFlow-AI-All.yaml")
[ "$siri_count" -eq 5 ] || {
  echo "unexpected AppleFlow Siri provider count: $siri_count" >&2
  exit 1
}
[ "$ai_count" -eq 38 ] || {
  echo "unexpected AppleFlow AI provider count: $ai_count" >&2
  exit 1
}

ruby -ryaml <<'RUBY'
rules_path = "/etc/openclash/custom/openclash_custom_rules.list"
expected = {
  "AppleFlow-Siri-Direct" => "https://raw.githubusercontent.com/Kianuni/AppleFlow/main/rules/clash/Siri-Direct.yaml",
  "AppleFlow-AI-All" => "https://raw.githubusercontent.com/Kianuni/AppleFlow/main/rules/clash/Apple-AI-All.yaml"
}
providers = YAML.safe_load(File.read(rules_path)).fetch("rule-providers")
expected.each do |name, url|
  provider = providers.fetch(name)
  abort "#{name} must use HTTP" unless provider["type"] == "http"
  abort "#{name} has the wrong source URL" unless provider["url"] == url
end
RUBY

ruby -I "$plugin/lib" <<'RUBY'
require "openclash_rules_studio"

client = OpenclashRulesStudio::MihomoClient.new
groups = client.groups
manual_name = [0x1f680, 32, 0x624b, 0x52a8, 0x9009, 0x62e9]
smart_name = [0x1f1fa, 0x1f1f8, 32, 0x7f8e, 0x56fd, 0x8282, 0x70b9]
manual = groups.find { |group| group["name"].codepoints == manual_name }
smart = groups.find { |group| group["name"].codepoints == smart_name }
abort "manual selector is missing" unless manual && manual["type"] == "Selector"
abort "US group is not Smart" unless smart && smart["type"] == "Smart"

response = client.send(:request, Net::HTTP::Get.new("/providers/rules"))
abort "rule provider API returned #{response.code}" unless response.code.to_i == 200
providers = JSON.parse(response.body).fetch("providers")
{
  "AppleFlow-Siri-Direct" => 5,
  "AppleFlow-AI-All" => 38
}.each do |name, count|
  provider = providers.fetch(name)
  abort "#{name} is not loaded as HTTP" unless provider["vehicleType"] == "HTTP"
  abort "#{name} loaded #{provider["ruleCount"]} rules instead of #{count}" unless provider["ruleCount"] == count
end
RUBY

test -s /etc/openclash/proxy_provider/Provider_BDB4C9.yaml
/etc/init.d/openclash status >/dev/null
/etc/init.d/uhttpd status >/dev/null

echo "OpenClash regressions: ok"
