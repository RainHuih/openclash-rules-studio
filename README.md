# OpenClash Rules Studio

[![CI](https://github.com/RainHuih/openclash-rules-studio/actions/workflows/ci.yml/badge.svg)](https://github.com/RainHuih/openclash-rules-studio/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/RainHuih/openclash-rules-studio)](https://github.com/RainHuih/openclash-rules-studio/releases/latest)
[![License: MIT](https://img.shields.io/github/license/RainHuih/openclash-rules-studio)](LICENSE)

Standalone LuCI plugin for managing OpenClash rules, rule providers, and
Fake-IP exclusions with drafts, validation, previews, and rollback. It edits
OpenClash's custom rules and Fake-IP filter files through a structured UI
instead of hand-editing YAML, and only writes to the live configuration after
validation, a reviewed diff, and a health check.

## Features

| Area | What it does |
| --- | --- |
| Rules, providers, Fake-IP | Edit routing rules, HTTP/file rule providers (with health/freshness info), and Fake-IP exclusion filters in dedicated tabs |
| Drafts & autosave | Edits go to a server-side draft that autosaves as you type; the live configuration is untouched until you apply |
| One-click apply with diff | Apply validates the draft, shows a summary plus unified diff of providers/rules/filters, then writes, reloads OpenClash, and verifies the Mihomo controller |
| Rollback & backups | Every apply snapshots the previous files first (kept history with timestamps and checksums); a failed apply or health check restores the snapshot automatically |
| Hit tester & fuzzy search | Test which rule a domain/IP would hit first (including provider entries), and fuzzy-search the draft rules by partial text |
| Rule library | Browse the live blackmatrix7 Clash catalog, multi-select rule lists across pages, and import them into the draft with a suggested target group |
| Self-update | Check for a newer GitHub release from the About tab and install it in one click |
| Shadow detection | Flags managed rules that can never match because an earlier rule already covers them (duplicates, broader suffix/keyword/CIDR, managed rules after a `MATCH`, including an unmanaged `MATCH` line; `PASS`-target rules never shadow later rules) |
| Hit statistics | Shows current-connection hit counts per rule, aggregated from live Mihomo connections by matched rule |
| Batch edit | Select multiple rules to set their target, enable/disable, or delete them in one autosaved change |
| Backup history & restore | Browse apply backups, view a redacted diff against the live configuration, and restore one (validated before restore, then reloaded with rollback on failure) |
| Draft export/import | Download the draft as redacted JSON and import it back (replaces the draft only, never the live configuration; provider secrets round-trip as placeholders) |

## Screenshots

<!-- Maintainer: add real screenshots here (e.g. docs/screenshots/rules.png,
     providers.png, apply-diff.png) taken on a router with a synthetic
     configuration. Do not add mock-ups. -->

_Screenshots to be added by the maintainer._

## Requirements

- OpenWrt/iStoreOS with LuCI and OpenClash (with the Mihomo core) installed
- Ruby on the router (a firmware component on typical iStoreOS images; the
  development installer checks for it)
- Either an APK-based (`apk`) or IPK-based (`opkg`) package system

## Install from a release

Download the package for your system — `.apk` for APK-based firmware,
`.ipk` for IPK-based firmware — plus its `.sha256` file from the
[latest release](https://github.com/RainHuih/openclash-rules-studio/releases/latest),
copy both to the router, and verify the checksum before installing:

```sh
scp luci-app-openclash-rules-studio* root@<router-host>:/tmp/
ssh root@<router-host>
cd /tmp
sha256sum -c luci-app-openclash-rules-studio*.sha256
```

APK-based systems:

```sh
apk add --allow-untrusted ./luci-app-openclash-rules-studio-*.apk
/etc/init.d/uhttpd restart
```

IPK-based systems:

```sh
opkg install ./luci-app-openclash-rules-studio_*.ipk
/etc/init.d/uhttpd restart
```

Open `Services -> OpenClash -> Rules Studio` after signing in to LuCI.

## Usage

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

## Architecture

```mermaid
flowchart LR
    subgraph Browser
        JS["LuCI JavaScript UI<br/>(rules / providers / filters /<br/>library / tester / about)"]
    end
    subgraph Router
        LUA["Lua controller<br/>(LuCI auth, CSRF, routing)"]
        RUBY["Ruby core<br/>(draft store, validator, diff,<br/>apply manager, shadow detection,<br/>rule tester/stats, self-updater)"]
        FILES["OpenClash files<br/>(custom rules, Fake-IP filter,<br/>rule_provider/, backups)"]
        MIHOMO["Mihomo controller API<br/>(policy groups, rule providers,<br/>connections, health checks)"]
    end
    JS -->|"JSON over LuCI session"| LUA
    LUA -->|"invoke core.rb"| RUBY
    RUBY -->|"read draft / write on apply"| FILES
    RUBY -->|"query & verify"| MIHOMO
    FILES -.->|"loaded by OpenClash"| MIHOMO
```

The JavaScript UI never touches the filesystem directly: every read and
mutation goes through the Lua controller (which enforces the LuCI session and
CSRF checks) into the Ruby core. The core owns the draft, validation, diff
generation, and the apply transaction — snapshot, write, reload, controller
health check, and automatic rollback on failure.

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
they are firmware components on the target image. The IPK metadata
keeps the standard OpenWrt package dependencies.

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
production. `tests/integration/test_openclash_regressions.sh` runs generic
on-router checks by default; configuration-specific invariants (provider
names, rule order, payload counts, source URLs, policy groups) are opt-in
via `OC_TEST_*` environment variables documented at the top of that script
and are skipped with a message when unset.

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

Install a newer package with the same command, or use the one-click
self-update on the About tab. Remove it with:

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

Pushing a tag matching the package version (`v<PKG_VERSION>-r<PKG_RELEASE>`)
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
