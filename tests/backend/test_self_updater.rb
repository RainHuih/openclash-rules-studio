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

  def build(dir, fetcher:, installer: ->(_argv) { true },
            manager: ["apk", "/sbin/apk"], current: "0.1.1-r20")
    SelfUpdater.new(
      lock_path: File.join(dir, "self-update.lock"),
      current_version: current,
      fetcher: fetcher,
      installer: installer,
      package_manager: -> { manager }
    )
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
end
