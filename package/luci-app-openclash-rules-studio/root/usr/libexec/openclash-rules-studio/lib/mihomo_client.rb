require_relative "runtime"

module OpenclashRulesStudio
  # Single source of truth for the Mihomo external-controller endpoint and
  # secret, read from the generated config.yaml. Wildcard binds are
  # reached via loopback. No configured endpoint means no controller:
  # never guess 127.0.0.1:9090, or the dashboard secret would be sent
  # to whatever unrelated process happens to listen there.
  module ControllerConfig

    module_function

    UCI_CONFIG_PATH = "/etc/config/openclash"

    def load(config_path)
      values = read_values(config_path)
      uci = uci_values
      # OpenClash injects the dashboard password and controller port
      # from UCI at runtime; the on-disk config often has no secret:
      # line at all, which left every controller call at 401.
      secret = values["secret"].to_s
      secret = uci["dashboard_password"].to_s if secret.empty?
      endpoint = values["external-controller"]
      if endpoint.to_s.strip.empty? && uci["cn_port"].to_s.match?(/\A\d+\z/)
        endpoint = "127.0.0.1:#{uci["cn_port"]}"
      end
      {
        "url" => controller_url(endpoint),
        "token" => controller_url(endpoint) ? secret : ""
      }
    end

    UCI_OPTION_KEYS = %w[
      dashboard_password cn_port config_path
      mixed_port http_port socks_port
    ].freeze

    # Local Mihomo proxy candidates for outbound downloads (GitHub
    # release assets may be unreachable direct while api.github.com
    # is routed through the proxy, or vice versa). The port is
    # DISCOVERED, never assumed: OpenClash UCI mixed_port/http_port/
    # socks_port (main section only, same parser as cn_port), else
    # the runtime config's mixed-port/port/socks-port. Mixed and
    # HTTP ports speak HTTP proxy; the SOCKS port needs socks5h so
    # DNS resolves at the proxy (fake-ip safe). Loopback only by
    # construction -- callers build 127.0.0.1 URLs from the port.
    # Returns [[scheme, port], ...] best first, possibly empty.
    PROXY_UCI_KEYS = [
      ["mixed_port", "http"],
      ["http_port", "http"],
      ["socks_port", "socks5h"]
    ].freeze
    PROXY_CONFIG_KEYS = [
      ["mixed-port", "http"],
      ["port", "http"],
      ["socks-port", "socks5h"]
    ].freeze

    def proxy_candidates(uci_path: UCI_CONFIG_PATH, config_paths: [])
      uci = uci_values(uci_path)
      candidates = PROXY_UCI_KEYS.filter_map do |key, scheme|
        port = valid_port(uci[key])
        [scheme, port] if port
      end
      return candidates.uniq unless candidates.empty?

      Array(config_paths).each do |path|
        values = read_proxy_values(path)
        candidates = PROXY_CONFIG_KEYS.filter_map do |key, scheme|
          port = valid_port(values[key])
          [scheme, port] if port
        end
        return candidates.uniq unless candidates.empty?
      end
      []
    rescue StandardError
      []
    end

    # 0/absent/non-numeric means "not listening" in both UCI and
    # Mihomo config; anything outside 1..65535 is not a port.
    def valid_port(value)
      text = value.to_s.strip
      return nil unless text.match?(/\A\d+\z/)

      port = text.to_i
      port.between?(1, 65_535) ? port : nil
    end

    def read_proxy_values(config_path)
      return {} unless config_path && File.file?(config_path)

      text = File.read(config_path)
      begin
        parsed = Runtime.safe_load(text)
        if parsed.is_a?(Hash)
          return PROXY_CONFIG_KEYS.to_h { |key, _scheme| [key, parsed[key]] }
        end
      rescue StandardError
        nil
      end
      values = {}
      text.each_line do |line|
        match = line.chomp.match(/\A(mixed-port|socks-port|port):[ \t]*(.*?)[ \t]*\z/)
        values[match[1]] = parse_scalar(match[2]) if match
      end
      values
    end

    # Only the main `config openclash` section counts: other sections
    # in /etc/config/openclash (subscriptions, dns, ...) may carry
    # same-named options, and taking the last value in the file
    # could pick a wrong secret/port/config path. Values may be
    # single-quoted, double-quoted, or unquoted.
    def uci_values(path = UCI_CONFIG_PATH)
      return {} unless File.file?(path)

      values = {}
      in_main = false
      seen_main = false
      File.read(path).each_line do |line|
        if (section = line.match(/\A\s*config\s+('[^']*'|"[^"]*"|\S+)/))
          type = section[1].sub(/\A['"]/, "").sub(/['"]\z/, "")
          in_main = type == "openclash" && !seen_main
          seen_main = true if in_main
          next
        end
        next unless in_main

        match = line.match(/\A\s*option\s+(\S+)\s+(.*?)\s*\z/)
        next unless match && UCI_OPTION_KEYS.include?(match[1])

        value = parse_uci_value(match[2])
        values[match[1]] = value unless value.nil?
      end
      values
    rescue StandardError
      {}
    end

    def parse_uci_value(raw)
      text = raw.to_s.strip
      if text.start_with?("'")
        match = text.match(/\A'((?:[^']|'\\'')*)'/)
        return match && match[1].gsub("'\\''", "'")
      end
      if text.start_with?('"')
        match = text.match(/\A"((?:[^"\\]|\\.)*)"/)
        return match && match[1].gsub(/\\(.)/, '\\1')
      end
      # Unquoted: one token; a trailing " # comment" is not part of it.
      match = text.match(/\A(\S+)/)
      match && match[1]
    end

    def read_values(config_path)
      return {} unless config_path && File.file?(config_path)

      text = File.read(config_path)
      begin
        parsed = Runtime.safe_load(text)
        if parsed.is_a?(Hash)
          return {
            "external-controller" => parsed["external-controller"],
            "secret" => parsed["secret"]
          }
        end
      rescue StandardError
        nil
      end
      # Fallback for configs the YAML parser rejects: top-level scalar keys
      # only, honouring quotes and trailing comments.
      values = {}
      text.each_line do |line|
        match = line.chomp.match(/\A(external-controller|secret):[ \t]*(.*?)[ \t]*\z/)
        next unless match

        values[match[1]] = parse_scalar(match[2])
      end
      values
    end

    def parse_scalar(raw)
      value = raw.to_s.strip
      if value.start_with?('"') && value.length >= 2
        closing = value.index('"', 1)
        return value[1...closing] if closing
      end
      if value.start_with?("'") && value.length >= 2
        closing = value.index("'", 1)
        return value[1...closing].gsub("''", "'") if closing
      end
      value.sub(/[ \t]+#.*\z/, "").strip
    end

    def controller_url(value)
      raw = value.to_s.strip
      return nil if raw.empty?

      host = nil
      port = nil
      if raw.start_with?("[")
        match = raw.match(/\A\[([^\]]+)\]:(\d+)\z/)
        return nil unless match

        host = match[1]
        port = match[2].to_i
      else
        match = raw.match(/\A([^:]*):(\d+)\z/)
        return nil unless match

        host = match[1]
        port = match[2].to_i
      end
      return nil unless port.between?(1, 65_535)
      # The controller secret (config secret or UCI dashboard
      # password) must never be sent to a non-loopback endpoint over
      # plain HTTP. A remote/userinfo external-controller disables
      # controller access instead of leaking the credential.
      return nil if host.include?("@")

      normalized = host.downcase
      loopback = normalized.empty? || normalized == "0.0.0.0" ||
                 normalized == "::" || normalized == "::1" ||
                 normalized == "localhost" || loopback_ipv4?(normalized)
      return nil unless loopback

      "http://127.0.0.1:#{port}"
    end

    # 127.0.0.0/8 with every octet in range: "127.999.999.999" must
    # not be normalised onto loopback with the secret attached.
    def loopback_ipv4?(host)
      octets = host.split(".", -1)
      octets.length == 4 && octets.first == "127" &&
        octets.all? { |octet| octet.match?(/\A\d{1,3}\z/) && octet.to_i <= 255 }
    end
  end

  class MihomoClient
    GROUP_TYPES = %w[Selector URLTest Fallback LoadBalance Relay Smart].freeze

    UCI_CONFIG_PATH = "/etc/config/openclash"

    def initialize(config_path = "/etc/openclash/config.yaml", controller_url = nil,
                   uci_path: UCI_CONFIG_PATH)
      @config_path = config_path
      @controller_url = controller_url
      @uci_path = uci_path
    end

    # Candidate runtime configs: the file OpenClash is configured to run
    # (UCI config_path) first, then the generated config.yaml. On many
    # installs config.yaml does not exist or holds no proxy-groups, which
    # left target selects with only DIRECT/REJECT.
    def config_paths
      paths = []
      configured = ControllerConfig.uci_values(@uci_path)["config_path"]
      paths << configured if configured && !configured.empty?
      paths << @config_path if @config_path
      paths.uniq.select { |path| File.file?(path) }
    rescue StandardError
      @config_path && File.file?(@config_path) ? [@config_path] : []
    end

    def groups
      groups_result.first
    end

    # [groups, known] -- known is false only when neither the controller
    # nor the config file yields groups, so callers do not mistake "no
    # answer" for "no groups exist". The controller is authoritative for
    # now/alive; config proxy-groups fill in whenever the controller is
    # unreachable (disabled, unix socket, wrong secret) or incomplete, so
    # target selects always offer the policies the config defines.
    def groups_result
      controller_groups = controller_groups()
      merged = (controller_groups || []).dup
      seen = merged.map { |group| group["name"] }.to_h { |name| [name, true] }
      config_groups.each do |group|
        next if seen[group["name"]]

        seen[group["name"]] = true
        merged << group
      end
      [merged, !merged.empty? || !controller_groups.nil?]
    end

    def controller_groups
      response = request(Net::HTTP::Get.new("/proxies"))
      return nil unless response && response.code.to_i == 200

      proxies = JSON.parse(response.body).fetch("proxies", {})
      proxies.values.select do |proxy|
        GROUP_TYPES.include?(proxy["type"].to_s)
      end.map do |proxy|
        {
          "name" => proxy["name"],
          "type" => proxy["type"],
          "now" => proxy["now"],
          "alive" => proxy["alive"]
        }
      end
    rescue StandardError
      nil
    end

    # proxy-groups from the runtime config: [{name, type}].
    def config_groups
      config_paths.each do |path|
        parsed = begin
          Runtime.safe_load(File.read(path))
        rescue StandardError
          nil
        end
        groups = parsed.is_a?(Hash) ? parsed["proxy-groups"] : nil
        next unless groups.is_a?(Array) && !groups.empty?

        return groups.filter_map do |group|
          next unless group.is_a?(Hash) && group["name"].is_a?(String) && !group["name"].empty?

          { "name" => group["name"], "type" => group["type"].to_s }
        end
      end
      []
    end

    # PUT /providers/rules/{name}: ask the running core to re-fetch
    # one rule provider now. Endpoint/secret/loopback handling is
    # exactly #request's (ControllerConfig); the name is escaped as
    # a single path segment so a provider called "a/b?x" cannot
    # smuggle extra path or query into the controller URL. The
    # read timeout matches ApplyManager's provider refresh (the
    # core downloads the provider before answering, so the default
    # 3s group-list budget would spuriously fail slow fetches).
    # Never raises: returns {"ok" => true, "name" =>, "status" =>}
    # or {"ok" => false, "code" =>, "status" =>, "message" =>}
    # with code one of controller_unavailable /
    # controller_unauthorized / provider_not_found /
    # provider_refresh_failed, for the application layer to surface
    # as a structured error.
    def refresh_rule_provider(name)
      path = "/providers/rules/#{encode_path_segment(name.to_s)}"
      response = request(Net::HTTP::Put.new(path), read_timeout: 30)
      return refresh_error("controller_unavailable", nil,
                           "Mihomo controller is not configured or not reachable") unless response

      status = response.code.to_i
      if status.between?(200, 299)
        { "ok" => true, "name" => name.to_s, "status" => status }
      elsif status.zero?
        # The trimmed-Ruby curl shim reports transport failures as
        # code 0 instead of raising.
        refresh_error("controller_unavailable", nil,
                      "Mihomo controller is not reachable")
      elsif status == 404
        refresh_error(
          "provider_not_found", status,
          "Mihomo controller does not know rule provider \"#{name}\" " \
          "(apply the draft first if it is new)"
        )
      elsif status == 401 || status == 403
        refresh_error("controller_unauthorized", status,
                      "Mihomo controller rejected the dashboard secret (HTTP #{status})")
      else
        detail = controller_error_message(response.body)
        message = "rule provider refresh failed (HTTP #{status})"
        message = "#{message}: #{detail}" unless detail.empty?
        refresh_error("provider_refresh_failed", status, message)
      end
    rescue StandardError => error
      refresh_error("controller_unavailable", nil,
                    "Mihomo controller request failed (#{error.class.name})")
    end

    private

    def refresh_error(code, status, message)
      { "ok" => false, "code" => code, "status" => status, "message" => message }
    end

    # Mihomo error bodies are {"message": "..."}; surface that text
    # (capped, single-line) instead of a bare status. The dispatch
    # layer redacts secrets from error messages, which matters
    # here: a fetch failure can echo the provider URL.
    def controller_error_message(body)
      parsed = JSON.parse(body.to_s)
      text = parsed.is_a?(Hash) ? parsed["message"].to_s : ""
      text = text.gsub(/[\x00-\x1f\x7f]+/, " ").strip
      text.length > 200 ? "#{text[0, 200]}..." : text
    rescue StandardError
      ""
    end

    # Shared encoder: also encodes a bare "." / ".." segment so
    # dot-segment removal cannot collapse the refresh URL onto
    # a different controller endpoint.
    def encode_path_segment(value)
      Runtime.encode_path_segment(value)
    end

    def request(request, read_timeout: 3)
      # Primary config only: falling through to a secondary config
      # could send the UCI dashboard password to an endpoint the
      # primary config deliberately disabled.
      config = ControllerConfig.load(config_paths.first || @config_path)
      token = config["token"].to_s
      request["Authorization"] = "Bearer #{token}" unless token.empty?
      url = @controller_url || config["url"]
      return nil unless url

      base = URI.parse(url)
      Net::HTTP.start(
        base.host,
        base.port,
        use_ssl: base.scheme == "https",
        open_timeout: 2,
        read_timeout: read_timeout
      ) { |http| http.request(request) }
    end
  end
end
