require_relative "test_helper"

$LOAD_PATH.unshift File.join(
  TestPaths::PACKAGE, "root", "usr", "libexec", "openclash-rules-studio", "lib"
)
require "self_updater"

class TestSelfUpdater < Minitest::Test
  include OpenclashRulesStudio

  PACKAGE_BYTES = "synthetic-package-bytes"

  def release(tag, manager: "apk", sha: nil, asset_name: nil, asset_url: nil)
    version = tag.sub(/\Av/, "")
    name = asset_name || if manager == "apk"
                            "luci-app-openclash-rules-studio-#{version}.apk"
                          else
                            "luci-app-openclash-rules-studio_#{version}_all.ipk"
                          end
    prefix = "https://github.com/RainHuih/openclash-rules-studio/releases/download/#{tag}"
    {
      "tag_name" => tag,
      "assets" => [
        { "name" => name, "browser_download_url" => asset_url || "#{prefix}/#{name}" },
        { "name" => "#{name}.sha256",
          "browser_download_url" => "#{prefix}/#{name}.sha256" }
      ]
    }
  end

  # Fetcher stub serving the release JSON, package and checksum by URL.
  def fetcher_for(release_hash, sha: nil, package: PACKAGE_BYTES, redirect: nil)
    sha ||= Digest::SHA256.hexdigest(package)
    lambda do |url, dest, _max|
      if redirect && url.include?("releases/download")
        File.binwrite(dest, "")
        next [302, redirect]
      end
      body = if url.include?("api.github.com")
               JSON.generate(release_hash)
             elsif url.end_with?(".sha256")
               "#{sha}  package\n"
             else
               package
             end
      File.binwrite(dest, body)
      [200, ""]
    end
  end

  def build(dir, fetcher: nil, installer: ->(_argv) { true },
            manager: ["apk", "/sbin/apk"], current: "0.1.1-r20",
            command_runner: nil, proxy_candidates: [])
    SelfUpdater.new(
      lock_path: File.join(dir, "self-update.lock"),
      current_version: current,
      fetcher: fetcher,
      installer: installer,
      package_manager: -> { manager },
      command_runner: command_runner,
      proxy_candidates: -> { proxy_candidates }
    )
  end

  FakeStatus = Struct.new(:exitstatus) do
    def success?
      exitstatus == 0
    end
  end
  FakeResult = Struct.new(:output, :error, :status)

  def fake_result(output: "200\n", error: "", exitstatus: 0)
    FakeResult.new(output, error, FakeStatus.new(exitstatus))
  end

  def test_newer_apk_release_installs
    Dir.mktmpdir do |dir|
      installed = nil
      result = build(
        dir,
        fetcher: fetcher_for(release("v0.1.1-r21")),
        installer: ->(argv) { installed = argv; true }
      ).update
      assert_equal true, result["ok"]
      assert_equal "0.1.1-r20", result["from"]
      assert_equal "0.1.1-r21", result["to"]
      assert_equal ["/sbin/apk", "add", "--allow-untrusted"], installed[0, 3]
      assert installed[3].end_with?("luci-app-openclash-rules-studio-0.1.1-r21.apk")
    end
  end

  def test_opkg_selects_ipk_asset
    Dir.mktmpdir do |dir|
      installed = nil
      result = build(
        dir,
        fetcher: fetcher_for(release("v0.1.1-r21", manager: "opkg")),
        installer: ->(argv) { installed = argv; true },
        manager: ["opkg", "/bin/opkg"]
      ).update
      assert_equal true, result["ok"]
      assert_equal ["/bin/opkg", "install"], installed[0, 2]
      assert installed[2].end_with?("luci-app-openclash-rules-studio_0.1.1-r21_all.ipk")
    end
  end

  def test_same_and_older_versions_refused
    %w[v0.1.1-r20 v0.1.1-r19].each do |tag|
      Dir.mktmpdir do |dir|
        error = assert_raises(Conflict) do
          build(dir, fetcher: fetcher_for(release(tag))).update
        end
        assert_equal "not_newer", error.code
      end
    end
  end

  def test_sha_mismatch_refuses_install
    Dir.mktmpdir do |dir|
      installed = false
      error = assert_raises(Conflict) do
        build(
          dir,
          fetcher: fetcher_for(release("v0.1.1-r21"), sha: "0" * 64),
          installer: ->(_argv) { installed = true; true }
        ).update
      end
      assert_equal "checksum_mismatch", error.code
      assert_equal false, installed
    end
  end

  def test_wrong_asset_name_refused
    Dir.mktmpdir do |dir|
      bad = release("v0.1.1-r21", asset_name: "evil-0.1.1-r21.apk")
      error = assert_raises(Conflict) do
        build(dir, fetcher: fetcher_for(bad)).update
      end
      assert_equal "asset_not_found", error.code
    end
  end

  def test_non_canonical_asset_url_refused
    Dir.mktmpdir do |dir|
      bad = release(
        "v0.1.1-r21",
        asset_url: "https://example.com/luci-app-openclash-rules-studio-0.1.1-r21.apk"
      )
      error = assert_raises(Conflict) do
        build(dir, fetcher: fetcher_for(bad)).update
      end
      assert_equal "invalid_asset_url", error.code
    end
  end

  def test_redirect_to_disallowed_host_refused
    Dir.mktmpdir do |dir|
      error = assert_raises(Conflict) do
        build(
          dir,
          fetcher: fetcher_for(
            release("v0.1.1-r21"),
            redirect: "https://example.com/package.apk"
          )
        ).update
      end
      assert_equal "invalid_url", error.code
    end
  end

  def test_redirect_to_github_asset_host_allowed
    Dir.mktmpdir do |dir|
      calls = 0
      base = fetcher_for(release("v0.1.1-r21"))
      fetcher = lambda do |url, dest, max|
        if url.include?("releases/download") && !url.end_with?(".sha256") && calls.zero?
          calls += 1
          File.binwrite(dest, "")
          next [302, "https://release-assets.githubusercontent.com/synthetic?sig=x"]
        end
        if url.include?("release-assets.githubusercontent.com")
          File.binwrite(dest, PACKAGE_BYTES)
          next [200, ""]
        end
        base.call(url, dest, max)
      end
      result = build(dir, fetcher: fetcher).update
      assert_equal true, result["ok"]
    end
  end

  def test_concurrent_update_refused_by_lock
    Dir.mktmpdir do |dir|
      lock_path = File.join(dir, "self-update.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |held|
        assert held.flock(File::LOCK_EX | File::LOCK_NB)
        error = assert_raises(Conflict) do
          build(dir, fetcher: fetcher_for(release("v0.1.1-r21"))).update
        end
        assert_equal "update_in_progress", error.code
      end
    end
  end

  def test_install_failure_reported
    Dir.mktmpdir do |dir|
      error = assert_raises(Conflict) do
        build(
          dir,
          fetcher: fetcher_for(release("v0.1.1-r21")),
          installer: ->(_argv) { false }
        ).update
      end
      assert_equal "install_failed", error.code
    end
  end

  def test_no_package_manager_refused
    Dir.mktmpdir do |dir|
      error = assert_raises(Conflict) do
        build(dir, fetcher: fetcher_for(release("v0.1.1-r21")), manager: nil).update
      end
      assert_equal "no_package_manager", error.code
    end
  end
  def test_curl_failure_reports_stage_exit_and_sanitized_stderr
    Dir.mktmpdir do |dir|
      runner = lambda do |*_args, timeout:|
        fake_result(output: "000\n", exitstatus: 6,
                    error: "curl: (6) Could not resolve host: api.github.com https://x.example/?sig=secret\n")
      end
      error = assert_raises(Conflict) do
        build(dir, command_runner: runner).update
      end
      assert_equal "download_failed", error.code
      assert_match(/release API download failed \(curl exit 6\)/, error.message)
      assert_match(/Could not resolve host/, error.message)
      refute_match(/sig=secret/, error.message)
    end
  end

  def test_transient_curl_failure_retried_once
    Dir.mktmpdir do |dir|
      api_calls = 0
      base = fetcher_for(release("v0.1.1-r21"))
      runner = lambda do |*args, timeout:|
        url = args.last
        dest = args[args.index("--output") + 1]
        if url.include?("api.github.com")
          api_calls += 1
          if api_calls == 1
            next fake_result(output: "000\n", exitstatus: 28,
                             error: "curl: (28) Operation timed out")
          end
        end
        base.call(url, dest, 0)
        fake_result
      end
      result = build(dir, command_runner: runner).update
      assert_equal true, result["ok"]
      assert_equal 2, api_calls
    end
  end

  def test_unsupported_curl_option_falls_back_to_minimal_flags
    Dir.mktmpdir do |dir|
      seen = []
      base = fetcher_for(release("v0.1.1-r21"))
      runner = lambda do |*args, timeout:|
        seen << args
        if args.include?("--proto-redir")
          next fake_result(output: "", exitstatus: 2,
                           error: "curl: option --proto-redir: is unknown")
        end
        base.call(args.last, args[args.index("--output") + 1], 0)
        fake_result
      end
      result = build(dir, command_runner: runner).update
      assert_equal true, result["ok"]
      fallback = seen.find { |args| !args.include?("--proto-redir") }
      refute_nil fallback
      refute_includes fallback, "--noproxy"
    end
  end

  def test_accept_header_only_sent_to_api_host
    Dir.mktmpdir do |dir|
      seen = []
      base = fetcher_for(release("v0.1.1-r21"))
      runner = lambda do |*args, timeout:|
        seen << args
        base.call(args.last, args[args.index("--output") + 1], 0)
        fake_result
      end
      build(dir, command_runner: runner).update
      api = seen.find { |args| args.last.include?("api.github.com") }
      asset = seen.find { |args| args.last.include?("releases/download") }
      assert_includes api.join(" "), "Accept: application/vnd.github+json"
      refute_includes asset.join(" "), "application/vnd.github+json"
    end
  end

  def test_relative_redirect_resolved_and_revalidated
    Dir.mktmpdir do |dir|
      calls = 0
      base = fetcher_for(release("v0.1.1-r21"))
      fetcher = lambda do |url, dest, max|
        if url.include?("releases/download") && !url.end_with?(".sha256") && calls.zero?
          calls += 1
          File.binwrite(dest, "")
          next [302, "/synthetic-redirect-target"]
        end
        if url == "https://github.com/synthetic-redirect-target"
          File.binwrite(dest, PACKAGE_BYTES)
          next [200, ""]
        end
        base.call(url, dest, max)
      end
      assert_equal true, build(dir, fetcher: fetcher).update["ok"]
    end
  end

  def test_download_via_discovered_local_proxy_first
    Dir.mktmpdir do |dir|
      seen = []
      base = fetcher_for(release("v0.1.1-r21"))
      runner = lambda do |*args, timeout:|
        seen << args
        dest = args[args.index("--output") + 1]
        base.call(args.last, dest, 0)
        fake_result
      end
      result = build(
        dir, command_runner: runner, proxy_candidates: [["http", 7893]]
      ).update
      assert_equal true, result["ok"]
      assert(seen.all? { |args| args.include?("--proxy") })
      assert(seen.all? { |args| args[args.index("--proxy") + 1] == "http://127.0.0.1:7893" })
      refute(seen.any? { |args| args.include?("--noproxy") })
    end
  end

  def test_proxy_failure_falls_back_to_direct
    Dir.mktmpdir do |dir|
      routes = []
      base = fetcher_for(release("v0.1.1-r21"))
      runner = lambda do |*args, timeout:|
        if args.include?("--proxy")
          routes << :proxy
          next fake_result(output: "000\n", exitstatus: 7,
                           error: "curl: (7) Failed to connect")
        end
        routes << :direct
        dest = args[args.index("--output") + 1]
        base.call(args.last, dest, 0)
        fake_result
      end
      result = build(
        dir, command_runner: runner, proxy_candidates: [["socks5h", 7891]]
      ).update
      assert_equal true, result["ok"]
      assert_equal :proxy, routes.first
      assert_includes routes, :direct
    end
  end

  def test_invalid_proxy_candidates_ignored_direct_only
    Dir.mktmpdir do |dir|
      seen = []
      base = fetcher_for(release("v0.1.1-r21"))
      runner = lambda do |*args, timeout:|
        seen << args
        dest = args[args.index("--output") + 1]
        base.call(args.last, dest, 0)
        fake_result
      end
      result = build(
        dir, command_runner: runner,
        proxy_candidates: [["http", 0], ["evil", 7890], ["http", 70_000]]
      ).update
      assert_equal true, result["ok"]
      refute(seen.any? { |args| args.include?("--proxy") })
      assert(seen.all? { |args| args.include?("--noproxy") })
    end
  end
end
