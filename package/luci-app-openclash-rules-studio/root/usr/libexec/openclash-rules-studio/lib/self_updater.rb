require_relative "runtime"
require_relative "version"
require_relative "draft_store"

module OpenclashRulesStudio
  # One-click self-update from this project's own GitHub releases.
  #
  # Trust model: the repository is hardcoded (REPOSITORY), the client
  # supplies no URL/version/repo at all, and the server re-derives
  # everything from the GitHub "latest release" API over HTTPS with
  # certificate verification (curl defaults; --proto pins https).
  # The package asset must match the exact expected name for the
  # release version and the router's package manager, its download
  # URL must be the canonical releases/download URL for this repo,
  # redirects may only stay on GitHub asset hosts over https, and
  # the downloaded bytes must match the release's .sha256 asset
  # before the package manager is invoked (argv exec, no shell).
  # Note the sha256 comes from the same release, so it guards
  # against corruption/truncation, not a compromised release; the
  # real trust anchor is HTTPS to GitHub plus the hardcoded repo.
  class SelfUpdater
    API_URL = "https://api.github.com/repos/#{REPOSITORY}/releases/latest"
    DOWNLOAD_PREFIX = "https://github.com/#{REPOSITORY}/releases/download/"
    ALLOWED_HOSTS = %w[
      api.github.com
      github.com
      objects.githubusercontent.com
      release-assets.githubusercontent.com
    ].freeze
    MAX_REDIRECTS = 5
    MAX_API_BYTES = 1024 * 1024
    MAX_PACKAGE_BYTES = 10 * 1024 * 1024
    MAX_SHA_BYTES = 4096
    INSTALL_TIMEOUT = 60

    # fetcher: ->(url, dest_path, max_bytes) { [http_code, redirect_url] }
    # installer: ->(argv) { true/false }
    # package_manager: -> { ["apk", "/sbin/apk"] / ["opkg", path] / nil }
    # All injectable for tests; production defaults use curl + argv exec.
    def initialize(lock_path:, current_version: VERSION, fetcher: nil,
                   installer: nil, package_manager: nil)
      @lock_path = lock_path
      @current_version = current_version
      @fetcher = fetcher || method(:curl_fetch)
      @installer = installer || method(:run_installer)
      @package_manager = package_manager || method(:detect_package_manager)
    end

    def update
      with_lock do
        release = fetch_latest_release
        tag = release["tag_name"].to_s
        version = tag.sub(/\Av/, "")
        unless OpenclashRulesStudio.version_key(version)
          raise Conflict.new("invalid_release", "latest release tag is not a valid version")
        end
        unless OpenclashRulesStudio.update_available?(version, @current_version)
          raise Conflict.new(
            "not_newer",
            "latest release #{version} is not newer than installed #{@current_version}"
          )
        end

        manager, manager_path = Array(@package_manager.call)
        unless %w[apk opkg].include?(manager) && manager_path
          raise Conflict.new("no_package_manager", "neither apk nor opkg was found on this router")
        end

        asset, sha_asset = select_assets(release, version, manager)
        with_temp_dir do |dir|
          package_path = File.join(dir, asset["name"])
          sha_path = File.join(dir, sha_asset["name"])
          download(asset["browser_download_url"], package_path, MAX_PACKAGE_BYTES)
          download(sha_asset["browser_download_url"], sha_path, MAX_SHA_BYTES)
          verify_sha256(package_path, sha_path)

          argv = if manager == "apk"
                   [manager_path, "add", "--allow-untrusted", package_path]
                 else
                   [manager_path, "install", package_path]
                 end
          unless @installer.call(argv)
            raise Conflict.new("install_failed", "#{manager} failed to install #{asset["name"]}")
          end
        end
        { "ok" => true, "from" => @current_version, "to" => version }
      end
    end

    private

    # Dir.mktmpdir needs the tmpdir library, which trimmed router
    # Ruby may not ship; build a private temp dir by hand instead.
    def with_temp_dir
      base = ENV["TMPDIR"].to_s
      base = "/tmp" if base.empty? || !File.directory?(base)
      dir = File.join(base, "rules-studio-update-#{Runtime.random_hex(12)}")
      Dir.mkdir(dir, 0o700)
      begin
        yield dir
      ensure
        Dir.children(dir).each do |name|
          File.unlink(File.join(dir, name))
        rescue SystemCallError
          nil
        end
        Dir.rmdir(dir) rescue nil
      end
    end

    def with_lock
      FileUtils.mkdir_p(File.dirname(@lock_path))
      File.open(@lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        unless lock.flock(File::LOCK_EX | File::LOCK_NB)
          raise Conflict.new("update_in_progress", "another update is already running")
        end

        yield
      end
    end

    def fetch_latest_release
      with_temp_dir do |dir|
        path = File.join(dir, "latest.json")
        download(API_URL, path, MAX_API_BYTES)
        release = JSON.parse(File.read(path))
        unless release.is_a?(Hash)
          raise Conflict.new("invalid_release", "GitHub release response was not an object")
        end

        release
      end
    rescue JSON::ParserError
      raise Conflict.new("invalid_release", "GitHub release response was not valid JSON")
    end

    # Exact expected asset name for this version + package manager;
    # anything else in the release is ignored, and a release without
    # the expected pair is refused rather than guessed at.
    def select_assets(release, version, manager)
      expected = if manager == "apk"
                   "luci-app-openclash-rules-studio-#{version}.apk"
                 else
                   "luci-app-openclash-rules-studio_#{version}_all.ipk"
                 end
      assets = Array(release["assets"]).select { |asset| asset.is_a?(Hash) }
      asset = assets.find { |candidate| candidate["name"] == expected }
      sha_asset = assets.find { |candidate| candidate["name"] == "#{expected}.sha256" }
      unless asset && sha_asset
        raise Conflict.new(
          "asset_not_found",
          "release #{version} has no #{expected} package with checksum"
        )
      end

      [asset, sha_asset].each do |candidate|
        expected_url = "#{DOWNLOAD_PREFIX}v#{version}/#{candidate["name"]}"
        unless candidate["browser_download_url"] == expected_url
          raise Conflict.new(
            "invalid_asset_url",
            "release asset URL is not the canonical download URL for this repository"
          )
        end
      end
      [asset, sha_asset]
    end

    # Follows redirects manually so every hop is re-validated:
    # https only, no userinfo, default port, GitHub hosts only.
    def download(url, dest_path, max_bytes)
      current = url
      redirects = 0
      loop do
        validate_url!(current)
        code, redirect_url = @fetcher.call(current, dest_path, max_bytes)
        if [301, 302, 303, 307, 308].include?(code)
          redirects += 1
          if redirects > MAX_REDIRECTS
            raise Conflict.new("too_many_redirects", "download redirect limit exceeded")
          end
          if redirect_url.to_s.empty?
            raise Conflict.new("invalid_redirect", "download redirect has no target")
          end

          current = redirect_url
          next
        end
        unless code == 200
          raise Conflict.new("download_failed", "download returned HTTP #{code}")
        end
        if File.size(dest_path) > max_bytes
          raise Conflict.new("size_limit", "download exceeds the size limit")
        end

        return dest_path
      end
    rescue Conflict
      raise
    rescue StandardError => error
      raise Conflict.new("download_failed", "download failed: #{error.class.name}")
    end

    def validate_url!(url)
      uri = URI.parse(url.to_s)
      # Scheme-based, not is_a?(URI::HTTPS): the trimmed-router URI
      # shim historically had no HTTPS class/userinfo, and a
      # NameError here would escape as an opaque core failure
      # instead of a clean invalid_url. userinfo falls back to
      # #user for the same reason.
      userinfo = uri.respond_to?(:userinfo) ? uri.userinfo : uri.user
      valid = uri.scheme.to_s.downcase == "https" &&
              ALLOWED_HOSTS.include?(uri.host.to_s.downcase) &&
              userinfo.nil? &&
              (uri.port.nil? || uri.port == 443)
      return if valid

      raise Conflict.new("invalid_url", "download URL is not an allowed GitHub https URL")
    rescue URI::InvalidURIError
      raise Conflict.new("invalid_url", "download URL is not an allowed GitHub https URL")
    end

    def verify_sha256(package_path, sha_path)
      expected = File.read(sha_path).split.first.to_s.downcase
      unless expected.match?(/\A[0-9a-f]{64}\z/)
        raise Conflict.new("invalid_checksum", "release checksum file is malformed")
      end

      actual = Digest::SHA256.file(package_path).hexdigest
      return if actual == expected

      raise Conflict.new(
        "checksum_mismatch",
        "downloaded package does not match the release sha256; refusing to install"
      )
    end

    def detect_package_manager
      apk = ["/sbin/apk", "/usr/sbin/apk", "/bin/apk"].find { |path| File.executable?(path) } ||
            which("apk")
      return ["apk", apk] if apk

      opkg = ["/bin/opkg", "/usr/bin/opkg"].find { |path| File.executable?(path) } ||
             which("opkg")
      return ["opkg", opkg] if opkg

      nil
    end

    def which(name)
      ENV.fetch("PATH", "").split(":").each do |dir|
        next if dir.empty?

        path = File.join(dir, name)
        return path if File.executable?(path)
      end
      nil
    end

    # curl with certificate verification on (default), https pinned,
    # no proxy env, size cap enforced by curl and re-checked after.
    def curl_fetch(url, dest_path, max_bytes)
      result = Runtime.command_capture(
        "curl",
        "--silent",
        "--show-error",
        "--connect-timeout", "10",
        "--max-time", "30",
        "--noproxy", "*",
        "--proto", "=https",
        "--proto-redir", "=https",
        "--max-filesize", max_bytes.to_s,
        "--header", "Accept: application/vnd.github+json",
        "--header", "User-Agent: openclash-rules-studio/#{VERSION}",
        "--output", dest_path,
        "--write-out", "%{http_code}\n%{redirect_url}",
        url,
        timeout: 40
      )
      lines = result.output.lines.map(&:strip)
      code = lines.fetch(0, "0").to_i
      redirect_url = lines.fetch(1, "")
      if !result.status.success? && code.zero?
        raise Conflict.new("download_failed", "download failed")
      end

      [code, redirect_url]
    end

    def run_installer(argv)
      result = Runtime.command_capture(*argv, timeout: INSTALL_TIMEOUT)
      result.status.success?
    rescue Runtime::CommandTimeout
      raise Conflict.new("install_timeout", "package install timed out")
    end
  end
end
