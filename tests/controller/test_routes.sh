#!/bin/sh
set -eu

controller="package/luci-app-openclash-rules-studio/root/usr/lib/lua/luci/controller/openclash_rules_studio.lua"
view="package/luci-app-openclash-rules-studio/root/usr/lib/lua/luci/view/openclash_rules_studio/main.htm"

[ -f "$controller" ] || {
  echo "missing controller"
  exit 1
}
[ -f "$view" ] || {
  echo "missing view"
  exit 1
}

for action in state library about check-update self-update save-draft discard-draft validate preview test-provider test-rule apply apply-status rule-stats provider-health provider-refresh provider-search backups backup-diff backup-restore draft-export draft-import; do
  grep -Fq "action_${action//-/_}" "$controller" || {
    echo "missing route handler: $action"
    exit 1
  }
done

grep -Fq 'luci-app-openclash' "$controller"
grep -Fq '"api", "library"}, call("action_library")' "$controller" || {
  echo "library catalog must use an authenticated GET route"
  exit 1
}
grep -Fq 'HTTP_X_REQUESTED_WITH' "$controller"
grep -Fq 'http.getheader("X-Requested-With")' "$controller" || {
  echo "controller must use the LuCI 26 request header API"
  exit 1
}
grep -Fq 'http.formvalue("token")' "$controller" || {
  echo "controller must retain the LuCI CSRF fallback"
  exit 1
}
if grep -Fq '"nohup"' "$controller"; then
  echo "controller must not depend on the missing iStoreOS nohup command"
  exit 1
fi
grep -Fq '"api", "self-update"}, post("action_self_update")' "$controller" || {
  echo "self-update must be a POST route (CSRF guard via read_json_body)"
  exit 1
}
grep -Fq 'start_apply(payload)' "$controller" || {
  echo "controller must run apply pre-checks synchronously through the core"
  exit 1
}
if grep -Fq '2>&1' "$controller"; then
  echo "controller must not background apply behind a shell whose exit code is always 0"
  exit 1
fi
grep -Fq 'nixio.fs.rename(temp_path, APPLY_STATUS)' "$controller" || {
  echo "controller status writes must be atomic (temp file + rename)"
  exit 1
}
if grep -Fq 'os.tmpname' "$controller"; then
  echo "controller must not use predictable tmpname request files"
  exit 1
fi
grep -Fq 'nixio.open_flags("wronly", "creat", "excl")' "$controller" || {
  echo "request file must be created with O_EXCL"
  exit 1
}
grep -Fq '1048576' "$controller"
grep -Fq 'nixio.open(path, flags, "0600")' "$controller" || {
  echo "request file mode must use the portable nixio string form"
  exit 1
}
grep -Fq 'apply_spawn_failed' "$controller" || {
  echo "controller must clean up and report spawn failures"
  exit 1
}
grep -Fq 'sweep_orphan_temps' "$controller" || {
  echo "controller must sweep orphaned secret request/status temps"
  exit 1
}
grep -Fq 'ORPHAN_TEMP_MAX_AGE = 3600' "$controller" || {
  echo "orphan temp sweep must use an age threshold"
  exit 1
}
grep -Fq 'local owned = existing and existing.token' "$controller" || {
  echo "spawn failure must not overwrite another apply's owned status"
  exit 1
}
grep -Fq '"api", "backup-restore"}, post("action_backup_restore")' "$controller" || {
  echo "backup-restore must be a POST route (CSRF guard via read_json_body)"
  exit 1
}
grep -Fq '"api", "draft-import"}, post("action_draft_import")' "$controller" || {
  echo "draft-import must be a POST route (CSRF guard via read_json_body)"
  exit 1
}
grep -Fq '"api", "rule-stats"}, call("action_rule_stats")' "$controller" || {
  echo "rule-stats must use an authenticated GET route"
  exit 1
}
grep -Fq '"api", "provider-refresh"}, post("action_provider_refresh")' "$controller" || {
  echo "provider-refresh must be a POST route (CSRF guard via read_json_body)"
  exit 1
}
grep -Fq '"api", "provider-search"}, post("action_provider_search")' "$controller" || {
  echo "provider-search must be a POST route (CSRF guard via read_json_body)"
  exit 1
}
echo "controller routes: ok"
