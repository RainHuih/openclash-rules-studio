require_relative "runtime"
require_relative "file_editor"

module OpenclashRulesStudio
  class ProviderTester
    MAX_BYTES = 5 * 1024 * 1024
    MAX_REDIRECTS = 3
    PRIVATE_RANGES = OpenclashRulesStudio::PrivateAddress::RANGES
    FAKE_IP_RANGE = IPAddr.new("198.18.0.0/15")

    # +resolver+ is injectable for tests; production uses system DNS.
    def initialize(allow_private: false, resolver: nil, file_root: "/etc/openclash")
      @allow_private = allow_private
      @resolver = resolver || ->(host) { Resolv.getaddresses(host) }
      @file_root = file_root
    end

    def test(provider)
      type = provider["type"].to_s
      case type
      when "http"
        test_http(provider)
      when "file"
        test_file(provider)
      when "inline"
        validate_payload(provider.fetch("payload", []), provider)
      else
        error("invalid", "invalid_provider_type", "unsupported provider type")
      end
    rescue StandardError
      error("invalid", "provider_test_failed", "provider source could not be validated")
    end

    private

    def test_http(provider)
      current_url = provider["url"].to_s
      redirects = 0

      loop do
        pinned = validate_url!(current_url)
        body, next_url, code = download(current_url, pinned)
        if [301, 302, 303, 307, 308].include?(code)
          redirects += 1
          return error("invalid", "too_many_redirects", "provider redirect limit exceeded") if redirects > MAX_REDIRECTS
          return error("invalid", "invalid_redirect", "provider redirect has no target") if next_url.to_s.empty?
          current_url = next_url
          next
        end
        return error("invalid", "http_status", "provider source returned a non-success status") unless code == 200

        result = validate_download(body, provider)
        result["checksum"] = Digest::SHA256.file(body.path).hexdigest
        return result
      ensure
        body.close! if defined?(body) && body
      end
    rescue Errno::ENOENT, SystemCallError
      error("invalid", "download_failed", "provider download failed")
    rescue SizeLimit
      error("invalid", "size_limit", "provider source exceeds the size limit")
    end

    def test_file(provider)
      # Same whitelist as the validator / draft save / provider
      # search (ProviderPath): only a single safe filename under
      # rule_provider/ or proxy_provider/ may be read.
      parsed_path = ProviderPath.parse(provider["path"])
      unless parsed_path
        return error("invalid", "invalid_provider_path", "provider path is not allowed")
      end
      match = parsed_path
      path = File.join(@file_root, match[0], match[1])

      # The path shape alone is not enough: a symlink inside the
      # provider directory could point anywhere on disk, and the
      # result echoes line count + SHA-256 of whatever it reads.
      # Require the real path to stay inside the provider directory
      # it was configured under, anchored at realpath(file_root):
      # realpath'ing the provider directory itself would bless
      # wherever a symlinked rule_provider/ points, which is the
      # escape (the file_root may legitimately sit under a
      # symlinked /tmp, so only that part is resolved).
      begin
        real_path = File.realpath(path)
        allowed_dir = File.join(File.realpath(@file_root), match[0])
      rescue SystemCallError
        return error("invalid", "invalid_provider_path", "provider path is not allowed")
      end
      unless real_path.start_with?("#{allowed_dir}/")
        return error("invalid", "invalid_provider_path", "provider path is not allowed")
      end
      path = real_path

      tempfile = Tempfile.new("provider-file")
      tempfile.binmode
      tempfile.write(File.binread(path, MAX_BYTES + 1))
      tempfile.flush
      return error("invalid", "size_limit", "provider source exceeds the size limit") if tempfile.size > MAX_BYTES

      result = validate_download(tempfile, provider)
      result["checksum"] = Digest::SHA256.file(path).hexdigest
      result
    ensure
      tempfile.close! if defined?(tempfile) && tempfile
    end

    def download(url, pinned = [])
      tempfile = Tempfile.new("provider-http")
      tempfile.close
      args = [
        "--silent",
        "--show-error",
        "--output", tempfile.path,
        "--write-out", "%{http_code}\n%{redirect_url}",
        "--max-time", "30",
        # Provider downloads must not follow http_proxy/https_proxy from
        # the environment; on the router that would bypass TUN/fake-ip.
        "--noproxy", "*",
        "--max-filesize", MAX_BYTES.to_s,
        "--proto", "=http,https",
        "--proto-redir", "=http,https"
      ]
      # Pin curl to the addresses we validated so DNS cannot rebind to a
      # private address between validation and connect. SNI/certificate
      # verification still use the URL hostname.
      parsed = URI.parse(url)
      addresses = Array(pinned).map(&:to_s).reject(&:empty?)
      unless addresses.empty?
        # One --resolve with a comma-separated address list: repeated
        # --resolve entries for the same host:port override each other
        # in curl, so only the last pinned address would take effect.
        args += ["--resolve", "#{parsed.host}:#{parsed.port}:#{addresses.join(",")}"]
      end
      args << url
      stdout, stderr, status = Open3.capture3("curl", *args)
      if status.exitstatus == 63 || stderr.include?("maximum file size")
        tempfile.close!
        raise SizeLimit
      end
      unless status.success?
        tempfile.close!
        raise DownloadFailed
      end

      lines = stdout.lines.map(&:strip)
      code = lines.fetch(0, "0").to_i
      next_url = lines.fetch(1, "")
      tempfile.open
      [tempfile, next_url, code]
    rescue SizeLimit
      raise
    rescue StandardError
      tempfile.close! if tempfile
      raise
    end

    def validate_download(io, provider)
      # Mihomo defaults a missing format to yaml.
      format = provider["format"].to_s.strip.downcase
      format = "yaml" if format.empty?
      io.rewind
      content = io.read.to_s

      # mrs is a binary rule format: it cannot be counted here, but a
      # non-empty body is a plausible provider, not an empty payload.
      # rule_count stays 0 (the frontend renders it as a number) and the
      # message says why. Byte length only -- the body is not valid text.
      if format == "mrs"
        return error("invalid", "empty_payload", "provider payload is empty") if content.bytesize.zero?
        return invalid_behavior_error unless valid_behavior?(provider)

        return {
          "status" => "ok",
          "rule_count" => 0,
          "checksum" => "",
          "message" => "provider source is valid (mrs binary format; rule count unavailable)"
        }
      end

      payload =
        if format == "text"
          content.lines.map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
        elsif format == "yaml"
          # AST fidelity: Psych defaults would read payload entries
          # yes/on as boolean true, Mihomo reads them as strings.
          parsed = FileEditor.load_yaml(content)
          parsed_payload = parsed.is_a?(Hash) ? parsed["payload"] : nil
          parsed_payload.is_a?(Array) ? parsed_payload : []
        else
          []
        end
      validate_payload(payload, provider)
    end

    def validate_payload(payload, provider)
      unless payload.is_a?(Array) && !payload.empty?
        return error("invalid", "empty_payload", "provider payload is empty")
      end

      return invalid_behavior_error unless valid_behavior?(provider)

      {
        "status" => "ok",
        "rule_count" => payload.length,
        "checksum" => "",
        "message" => "provider source is valid"
      }
    end

    def valid_behavior?(provider)
      %w[domain ipcidr classical].include?(provider["behavior"].to_s)
    end

    def invalid_behavior_error
      error("invalid", "invalid_behavior", "provider behavior is unsupported")
    end

    # Returns the validated addresses to pin curl to ([] when pinning is
    # unnecessary, e.g. an IP literal or allow_private test mode).
    def validate_url!(url)
      parsed = URI.parse(url)
      raise URI::InvalidURIError unless parsed.is_a?(URI::HTTP) && parsed.host
      return [] if @allow_private

      host = parsed.host.to_s
      case OpenclashRulesStudio::PrivateAddress.classify_host(host)
      when :private, :invalid
        raise PrivateAddress
      end
      # IP literals need no pinning; classify_host already checked them and
      # rejected non-canonical inet_aton forms curl would reinterpret.
      return [] if OpenclashRulesStudio::PrivateAddress.numeric_host?(host) || host.include?(":")

      pin_addresses(@resolver.call(host.sub(/\.(?=\z)/, "")))
    rescue IPAddr::InvalidAddressError
      raise PrivateAddress
    end

    # Pure decision over resolved addresses; returns the addresses to pin
    # curl to, or raises PrivateAddress. Clash/Mihomo fake-ip DNS answers
    # every domain with a 198.18.0.0/15 address that only means anything
    # inside the TUN, so those answers must not be treated as a private
    # target: any real private address in the answer still rejects, and
    # a literal 198.18.x URL host never reaches here -- classify_host
    # already rejected it.
    #
    # Residual SSRF oracle, accepted deliberately: when every answer
    # is fake-ip, the real address exists only inside Mihomo, so this
    # check cannot see whether the domain ultimately resolves to a
    # private LAN address that the core then connects to directly
    # (DIRECT/no-proxy route). The tester would report status, rule
    # count and SHA-256 of whatever answered -- an oracle, not the
    # body. Rejecting all-fake-ip answers instead would break every
    # provider test in the normal fake-ip TUN setup (system DNS
    # answers fake-ip for all domains), and the only real fixes --
    # asking the Mihomo controller's DNS API for the true answer, or
    # resolving through a trusted public resolver -- add a hard
    # dependency whose failure mode (fail open vs fail closed) is a
    # product decision, not a local patch. Until that decision is
    # made: literal private hosts and any visible private answer are
    # rejected, redirects are re-validated per hop, and the response
    # body itself is never returned.
    def pin_addresses(resolved)
      addresses = Array(resolved).map(&:to_s).reject(&:empty?)
      raise PrivateAddress if addresses.empty?

      _fake, rest = addresses.partition { |address| fake_ip?(address) }
      if rest.any? { |address| OpenclashRulesStudio::PrivateAddress.private?(address) }
        raise PrivateAddress
      end

      # Pin fake-ip answers too: leaving curl unpinned lets a second
      # DNS answer rebind to a private address (the first answer only
      # looked like fake-ip). Pinned to 198.18.x, curl either reaches
      # the TUN or fails -- it never re-resolves.
      addresses.uniq
    end

    def fake_ip?(address)
      addr = IPAddr.new(address.to_s)
      embedded = OpenclashRulesStudio::PrivateAddress.embedded_ipv4(addr)
      addr = IPAddr.new(embedded) if embedded
      FAKE_IP_RANGE.include?(addr)
    rescue StandardError
      false
    end

    def private_address?(address)
      OpenclashRulesStudio::PrivateAddress.private?(address)
    end

    def error(status, code, message)
      {
        "status" => status,
        "rule_count" => 0,
        "checksum" => "",
        "code" => code,
        "message" => message
      }
    end

    class SizeLimit < StandardError; end
    class DownloadFailed < StandardError; end
    class PrivateAddress < StandardError; end
  end
end
