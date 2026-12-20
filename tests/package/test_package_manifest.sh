#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
package="$root/package/luci-app-openclash-rules-studio"
makefile="$package/Makefile"

assert_makefile_dependency() {
  grep -Fq "+$1" "$makefile" || {
    echo "missing dependency: $1"
    exit 1
  }
}

assert_install_path() {
  [ -f "$package/root/$1" ] || {
    echo "missing install path: $1"
    exit 1
  }
}

[ -x "$root/scripts/build-package" ] || {
  echo "missing executable scripts/build-package"
  exit 1
}

build_script="$root/scripts/build-package"

assert_makefile_dependency "luci-app-openclash"
assert_makefile_dependency "ruby"
assert_makefile_dependency "ruby-digest"
assert_install_path "usr/lib/lua/luci/controller/openclash_rules_studio.lua"
assert_install_path "usr/lib/lua/luci/view/openclash_rules_studio/main.htm"
assert_install_path "usr/libexec/openclash-rules-studio/core.rb"
assert_install_path "www/luci-static/resources/openclash-rules-studio/app.js"
assert_install_path "www/luci-static/resources/openclash-rules-studio/library.js"
assert_install_path "www/luci-static/resources/openclash-rules-studio/tabs.js"
grep -Fq 'mkpkg' "$build_script" || {
  echo "build script does not use apk mkpkg"
  exit 1
}
grep -Fq 'debian-binary' "$build_script" || {
  echo "build script does not create IPK outer metadata"
  exit 1
}
grep -Fq 'control.tar.gz' "$build_script" || {
  echo "build script does not create IPK control archive"
  exit 1
}
grep -Fq 'data.tar.gz' "$build_script" || {
  echo "build script does not create IPK data archive"
  exit 1
}
grep -Fq '.conffiles_static' "$build_script" || {
  echo "build script does not preserve APK configuration metadata"
  exit 1
}
apk_metadata_line=$(grep -n 'apk_db=' "$build_script" | head -1 | cut -d: -f1)
apk_builder_line=$(grep -n '^build_apk()' "$build_script" | head -1 | cut -d: -f1)
[ -n "$apk_metadata_line" ] && [ -n "$apk_builder_line" ] && [ "$apk_metadata_line" -gt "$apk_builder_line" ] || {
  echo "APK database metadata must not leak into IPK payloads"
  exit 1
}
echo "package manifest: ok"
