# OpenClash Rules Studio

Standalone LuCI plugin for managing OpenClash rules, rule providers, and
Fake-IP exclusions with drafts, validation, previews, and rollback.

## Build

The package requires an OpenWrt SDK containing the matching `apk` or IPK
packaging tools. The runtime files are architecture independent.

```sh
./scripts/build-package /path/to/openwrt-sdk-apk apk
./scripts/build-package /path/to/openwrt-sdk-ipk ipk
```

The build script packages the pure Lua, JavaScript, and Ruby payload directly,
so it does not compile an SDK toolchain. Artifacts and SHA-256 files are written
to `dist/`.

The APK metadata depends on the LuCI packages available from APK. Ruby,
OpenClash, and the Mihomo core are checked by the development installer because
they are firmware components on the target iStoreOS image. The IPK metadata
keeps the standard OpenWrt package dependencies.

## Install

APK-based systems:

```sh
apk add --allow-untrusted luci-app-openclash-rules-studio-*.apk
/etc/init.d/uhttpd restart
```

IPK-based systems:

```sh
opkg install luci-app-openclash-rules-studio_*.ipk
/etc/init.d/uhttpd restart
```

Open `Services -> OpenClash -> Rules Studio` after signing in to LuCI.

### Adding a Rule List URL

Open `Rule Lists` and choose `Add rule list (URL)`. Enter the HTTP/HTTPS source
and target policy group. Saving the dialog adds both an HTTP Provider and an
enabled `RULE-SET` rule to the draft. The rule can be inserted at the top, at
the bottom, or before an existing rule. Use `Add provider only` when a routing
rule is not wanted.

### blackmatrix7 Library

Open the dedicated `Library` tab to load the live
`blackmatrix7/ios_rule_script` Clash catalog. The router validates the upstream
README on every visit with a conditional request, retrying one transient
network failure, so an unchanged catalog is reused without downloading it
again. If the upstream check still fails, the library is hidden and the manual
URL workflow on `Rule Lists` remains available.

Search or filter with the category grid, browse 20-row pages, then choose one
rule or select several across pages and review the recommended target policy
group. Unknown targets stay blank and must be chosen explicitly. `No Resolve`
adds a `-NoResolve` Provider suffix. Library imports only update the local
draft; use **Apply changes** to validate, review the diff, and apply.

The page is gated by the existing LuCI authentication. API mutations prefer an
`XMLHttpRequest` header and remain behind the normal LuCI session and CSRF
checks. Request bodies over 1 MiB are rejected; the router's HTTP frontend may
report that rejection as HTTP 500 before the controller can return 413.

## Development Deployment

The development scripts connect to a router over SSH, preferring key
authentication (`ssh-copy-id root@<router-host>` once). On macOS they fall
back to a router password stored in the Keychain: service
`openclash-rules-studio-router` by default (override with
`ROUTER_KEYCHAIN_SERVICE`), account `root@<router-host>`. The installer
builds the APK on the router SDK, installs only Rules Studio, refreshes
LuCI, and does not restart OpenClash.

```sh
./scripts/install-dev <router-host>
./scripts/router-smoke-test <router-host>
```

The smoke test covers authentication, CSRF rejection, oversized requests,
draft validation, preview, successful apply, and forced rollback.
Integration tests operate on disposable rule copies before modifying
production.

Local checks (backend tests need the test-only gems in `Gemfile` —
minitest and webrick — e.g. `bundle install` once, then run with
`bundle exec` or a Ruby that already has them):

```sh
./scripts/test-backend
./scripts/test-frontend
sh tests/controller/test_routes.sh
sh tests/package/test_package_manifest.sh
```

## Upgrade and Remove

Install a newer package with the same command. Remove it with:

```sh
apk del luci-app-openclash-rules-studio
```

or:

```sh
opkg remove luci-app-openclash-rules-studio
```

Plugin drafts and backups are separate from the package and are not removed
automatically.

## CI and Releases

GitHub Actions runs the backend tests (including under the C locale),
frontend tests, controller route checks, and package manifest checks on
every push and pull request, then builds both the APK and IPK packages.

Pushing a tag matching the package version (for example `v0.1.1-r19`)
additionally creates a GitHub release with the APK, IPK, and their SHA-256
files attached. The build job fails if the tag does not match
`PKG_VERSION`/`PKG_RELEASE` in the package Makefile.

## Attribution

The Library tab fetches the rule catalog at runtime from
[blackmatrix7/ios_rule_script](https://github.com/blackmatrix7/ios_rule_script)
(GPL-2.0). No upstream rule data is bundled with or redistributed by this
project; imported rule lists are downloaded by the router directly from the
upstream repository and remain subject to its license. OpenClash and Mihomo
are separate projects; this plugin only edits their configuration files.

## License

MIT — see [LICENSE](LICENSE).
