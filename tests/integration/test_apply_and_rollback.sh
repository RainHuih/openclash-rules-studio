#!/bin/sh
set -eu

plugin=/usr/libexec/openclash-rules-studio
requested=${1:-/tmp/rules-studio-integration}

[ -f "$plugin/lib/apply_manager.rb" ] || {
  echo "Rules Studio is not installed at $plugin" >&2
  exit 1
}

work=$(mktemp -d "${requested}.XXXXXX")
rules="$work/openclash_custom_rules.list"
filters="$work/openclash_custom_fake_filter.list"
backup="$work/backup"
status="$work/apply-status.json"
lock="$work/apply.lock"
core="$work/core-test"
reload="$work/reload"
reload_count="$work/reload-count"

cp /etc/openclash/custom/openclash_custom_rules.list "$rules"
cp /etc/openclash/custom/openclash_custom_fake_filter.list "$filters"
cp "$rules" "$work/rules.before"
cp "$filters" "$work/filters.before"
printf '0\n' > "$reload_count"

cat > "$core" <<'EOF'
#!/bin/sh
printf '%s\n' "${SAFE_PATHS:-}" > "$RESULT_DIR/core-safe-paths"
exit "${CORE_EXIT:-1}"
EOF
cat > "$reload" <<'EOF'
#!/bin/sh
count=$(cat "$RESULT_DIR/reload-count")
count=$((count + 1))
printf '%s\n' "$count" > "$RESULT_DIR/reload-count"
EOF
chmod 700 "$core" "$reload"

RESULT_DIR="$work" CORE_EXIT=1 ruby -I "$plugin/lib" - "$rules" "$filters" "$backup" "$status" "$lock" "$core" "$reload" <<'RUBY'
require "openclash_rules_studio"

rules, filters, backup, status, lock, core, reload = ARGV
editor = OpenclashRulesStudio::FileEditor.new(rules, filters)
snapshot = editor.load
candidate = editor.render(snapshot.to_draft)
candidate["base_digest"] = snapshot.digest
candidate["required_groups"] = []
candidate["changed_providers"] = []

store = Object.new
def store.discard
  true
end

manager = OpenclashRulesStudio::ApplyManager.new(
  rules_path: rules,
  filters_path: filters,
  backup_dir: backup,
  status_path: status,
  lock_path: lock,
  draft_store: store,
  core_test_command: [core],
  core_test_env: {"SAFE_PATHS" => "/usr/share/openclash/ui:/etc/ssl"},
  reload_command: [reload],
  controller_url: "http://127.0.0.1:1",
  health_attempts: 1,
  controller_token: ""
)

result = manager.apply(candidate)
# No controller is running in this harness, so after restoring the files
# and reloading, the health check fails and the result must be "failed",
# not an unverified "rolled_back".
abort "expected failed, got #{result.inspect}" unless result["state"] == "failed"
RUBY

cmp "$rules" "$work/rules.before"
cmp "$filters" "$work/filters.before"
[ "$(cat "$reload_count")" -eq 1 ] || {
  echo "rollback did not reload exactly once" >&2
  exit 1
}
[ "$(cat "$work/core-safe-paths")" = "/usr/share/openclash/ui:/etc/ssl" ] || {
  echo "core validation did not receive SAFE_PATHS" >&2
  exit 1
}

echo "apply and rollback integration: ok"
