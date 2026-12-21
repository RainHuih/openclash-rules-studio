require_relative "runtime"
require_relative "file_editor"

module OpenclashRulesStudio
  class Validator
    PROVIDER_TYPES = ProviderPath::TYPES
    BEHAVIORS = %w[domain ipcidr classical].freeze
    FORMATS = ProviderPath::FORMATS
    BUILTIN_TARGETS = %w[DIRECT REJECT REJECT-DROP PASS COMPATIBLE].freeze
    PRIVATE_RANGES = PrivateAddress::RANGES
    CONTROL = /[\x00-\x1f\x7f]/.freeze

    # groups_known is false when the Mihomo controller could not be reached;
    # target existence is then left to the post-apply group verification
    # instead of flagging every rule (or silently skipping all checks).
    def validate(draft, groups, groups_known: true)
      findings = []
      targets = Set.new(BUILTIN_TARGETS + Array(groups).map(&:to_s))
      provider_names = Array(draft.fetch("providers", [])).map { |p| p["name"].to_s }

      unless groups_known
        findings << finding(
          "warning", "groups", "controller_unavailable",
          "Mihomo controller is unreachable; policy groups will be verified after apply"
        )
      end
      validate_rules(draft.fetch("rules", []), targets, provider_names, groups_known, findings)
      validate_providers(draft.fetch("providers", []), findings)
      validate_filters(draft.fetch("fake_ip_filters", []), findings)
      findings
    end

    private

    def validate_rules(rules, targets, provider_names, groups_known, findings)
      seen_ids = {}
      rules.each_with_index do |rule, index|
        path = "rules[#{index}]"
        type = rule["type"].to_s
        payload = rule["payload"].to_s
        target = rule["target"].to_s
        enabled = rule.fetch("enabled", true)

        # Rule ids address rules in the UI (edit/delete/shadow
        # badges); duplicates make one operation hit several
        # rules. Save/import reject them outright, and validation
        # flags a stored draft that already carries them. Missing
        # or empty ids are not duplicates of each other.
        rule_id = rule["id"].to_s
        unless rule_id.empty?
          if seen_ids[rule_id]
            findings << finding("error", "#{path}.id", "duplicate_rule_id", "rule id is duplicated")
          end
          seen_ids[rule_id] = true
        end

        unless FileEditor::MANAGED_RULE_TYPES.include?(type)
          findings << finding("error", "#{path}.type", "invalid_rule_type", "unsupported rule type")
        end
        if payload.empty?
          findings << finding("error", "#{path}.payload", "missing_payload", "rule payload is required")
        elsif unsafe_field?(payload)
          findings << finding("error", "#{path}.payload", "invalid_payload", "rule payload contains a comma or control character")
        end
        if type == "RULE-SET" && enabled && !payload.empty? && !provider_names.include?(payload)
          findings << finding("error", "#{path}.payload", "missing_provider", "rule-set provider does not exist")
        end
        if target.empty?
          if enabled
            findings << finding("error", "#{path}.target", "missing_target", "rule target is required")
          end
        elsif unsafe_field?(target)
          # " #", ": " and friends are fine: rendering single-quotes the
          # whole rule scalar when YAML would not read it back verbatim.
          findings << finding("error", "#{path}.target", "invalid_target", "rule target contains a comma or control character")
        elsif enabled && groups_known && !targets.include?(target)
          findings << finding("error", "#{path}.target", "missing_target", "policy group does not exist")
        end
        Array(rule["options"]).each do |option|
          next unless unsafe_field?(option.to_s) || option.to_s.empty?

          findings << finding("error", "#{path}.options", "invalid_option", "rule option contains a comma or control character")
        end
      end
    end

    def validate_providers(providers, findings)
      names = {}
      providers.each_with_index do |provider, index|
        path = "providers[#{index}]"
        name = provider["name"].to_s
        if name.empty?
          findings << finding("error", "#{path}.name", "missing_provider_name", "provider name is required")
        elsif unsafe_provider_name?(name)
          findings << finding("error", "#{path}.name", "invalid_provider_name", "provider name contains a path separator or control character")
        elsif names[name]
          findings << finding("error", "#{path}.name", "duplicate_provider", "provider name is duplicated")
        end
        names[name] = true

        if provider.key?("_raw")
          # Preserved verbatim from a non-mapping provider in the file
          # ("P: justastring"); load/render survive it, apply must not.
          findings << finding("error", "#{path}", "invalid_provider_shape", "provider must be a mapping")
          # A hybrid carrying known fields alongside _raw renders
          # as a normal provider (_raw ignored), so its
          # type/format/path still get judged below instead of
          # riding the raw exemption past the path whitelist.
          # Only a pure _raw entry has no fields to judge.
          if FileEditor::PROVIDER_KEYS.none? { |key| provider.key?(key) }
            next
          end
        end

        type = provider["type"].to_s
        unless PROVIDER_TYPES.include?(type)
          findings << finding("error", "#{path}.type", "invalid_provider_type", "unsupported provider type")
        end
        unless BEHAVIORS.include?(provider["behavior"].to_s)
          findings << finding("error", "#{path}.behavior", "invalid_behavior", "unsupported provider behavior")
        end
        # Mihomo defaults format to yaml, so a missing/empty format is
        # valid; rendering omits it instead of writing an empty scalar.
        format = provider["format"].to_s.strip.downcase
        unless format.empty? || FORMATS.include?(format)
          findings << finding("error", "#{path}.format", "invalid_format", "unsupported provider format")
        end
        validate_extra(provider["extra"], path, findings)
        if provider.key?("interval") && !provider["interval"].nil?
          # 0 disables auto-update in Mihomo and is accepted by the UI.
          # Non-finite values (.inf/.nan/1e999 in the file, preserved
          # as spellings by the editor, or Infinity from a JSON
          # 1e999) are rejected here: Infinity >= 0 used to pass.
          unless non_negative_number?(provider["interval"])
            findings << finding("error", "#{path}.interval", "invalid_interval", "provider interval must be a non-negative finite number")
          end
        end
        # A path is honoured by Mihomo for http providers too (download
        # destination), so validate it whenever present, not only for file.
        if provider["path"] && !provider["path"].to_s.empty?
          validate_provider_path(provider["path"].to_s, path, findings)
        end
        if provider["url"] && !provider["url"].to_s.empty?
          validate_http_provider(provider["url"].to_s, path, findings)
        end

        case type
        when "http"
          if provider["url"].to_s.empty?
            findings << finding("error", "#{path}.url", "invalid_url", "provider URL must be HTTP or HTTPS")
          end
        when "file"
          if provider["path"].to_s.empty?
            findings << finding("error", "#{path}.path", "invalid_provider_path", "provider path must be a fixed OpenClash provider path")
          end
        when "inline"
          payload = provider["payload"]
          if !payload.is_a?(Array) || payload.empty?
            findings << finding("error", "#{path}.payload", "missing_payload", "inline provider payload is empty")
          elsif payload.any? { |entry| entry.to_s.match?(CONTROL) }
            findings << finding("error", "#{path}.payload", "invalid_payload", "inline provider payload contains a control character")
          end
        end
      end
    end

    def validate_extra(extra, path, findings)
      return if extra.nil?

      unless extra.is_a?(Hash)
        findings << finding("error", "#{path}.extra", "invalid_extra", "provider extra must be a mapping")
        return
      end
      extra.each do |key, value|
        if FileEditor::PROVIDER_KEYS.include?(key.to_s)
          findings << finding(
            "error", "#{path}.extra.#{key}", "extra_overrides_known_key",
            "provider extra must not override #{key}"
          )
        elsif key.to_s.match?(CONTROL) || key.to_s.empty?
          findings << finding("error", "#{path}.extra", "invalid_extra", "provider extra key is invalid")
        end
        issues = extra_value_issues(value)
        if issues.include?(:control)
          findings << finding("error", "#{path}.extra.#{key}", "invalid_extra", "provider extra value contains a control character")
        end
        if issues.include?(:non_finite)
          findings << finding("error", "#{path}.extra.#{key}", "invalid_extra", "provider extra value contains a non-finite number")
        end
        if issues.include?(:too_deep)
          findings << finding("error", "#{path}.extra.#{key}", "invalid_extra", "provider extra value nesting is too deep")
        end
      end
      # Known numeric fields that live in extra: their non-finite
      # spellings (.inf/1e999, preserved as strings by the editor)
      # must be rejected just like interval, not rendered verbatim.
      if extra.key?("size-limit") && !extra["size-limit"].nil? &&
         !non_negative_number?(extra["size-limit"])
        findings << finding("error", "#{path}.extra.size-limit", "invalid_extra", "provider size-limit must be a non-negative finite number")
      end
      health_check = extra["health-check"]
      if health_check.is_a?(Hash) && health_check.key?("interval") &&
         !health_check["interval"].nil? &&
         !non_negative_number?(health_check["interval"])
        findings << finding("error", "#{path}.extra.health-check.interval", "invalid_extra", "provider health-check interval must be a non-negative finite number")
      end
      # Mihomo fetches the health-check URL itself, so it is the
      # same SSRF surface as the provider URL and gets the same
      # private-address check.
      if health_check.is_a?(Hash) && health_check["url"] &&
         !health_check["url"].to_s.empty?
        validate_http_provider(
          health_check["url"].to_s, "#{path}.extra.health-check", findings
        )
      end
    end

    # Iterative scan (a crafted deep extra must not recurse the
    # validator into SystemStackError): control characters,
    # non-finite numbers, and nesting past the JSON draft limit.
    def extra_value_issues(value)
      issues = []
      stack = [[value, 0]]
      until stack.empty?
        item, depth = stack.pop
        case item
        when String
          issues << :control if item.match?(CONTROL) && !issues.include?(:control)
        when Float
          issues << :non_finite if !item.finite? && !issues.include?(:non_finite)
        when Array
          if depth >= FileEditor::MAX_PROVIDER_DEPTH
            issues << :too_deep unless issues.include?(:too_deep)
          else
            item.each { |child| stack << [child, depth + 1] }
          end
        when Hash
          if depth >= FileEditor::MAX_PROVIDER_DEPTH
            issues << :too_deep unless issues.include?(:too_deep)
          else
            item.each do |key, child|
              issues << :control if key.to_s.match?(CONTROL) && !issues.include?(:control)
              stack << [child, depth + 1]
            end
          end
        end
        return issues if issues.length >= 3
      end
      issues
    end

    def non_negative_number?(value)
      case value
      when Integer
        value >= 0
      when Float
        value.finite? && value >= 0
      when String
        value.strip.match?(/\A\d+\z/)
      else
        false
      end
    end

    def validate_http_provider(url, path, findings)
      if url.match?(CONTROL) || url.match?(/\s/)
        findings << finding("error", "#{path}.url", "invalid_url", "provider URL is invalid")
        return
      end
      parsed = URI.parse(url)
      unless parsed.is_a?(URI::HTTP) && parsed.host
        findings << finding("error", "#{path}.url", "invalid_url", "provider URL must be HTTP or HTTPS")
        return
      end
      case PrivateAddress.classify_host(parsed.host)
      when :private
        findings << finding("error", "#{path}.url", "private_url", "provider URL targets a private address")
      when :invalid
        findings << finding("error", "#{path}.url", "invalid_url", "provider URL host is not a standard address")
      end
    rescue URI::InvalidURIError
      findings << finding("error", "#{path}.url", "invalid_url", "provider URL is invalid")
    end

    def validate_provider_path(path, prefix, findings)
      return if ProviderPath.allowed?(path)

      findings << finding(
        "error",
        "#{prefix}.path",
        "invalid_provider_path",
        "provider path must be a fixed OpenClash provider path"
      )
    end

    def validate_filters(filters, findings)
      seen = {}
      filters.each_with_index do |filter, index|
        value = filter["value"].to_s.strip
        path = "fake_ip_filters[#{index}]"
        if value.empty?
          findings << finding("error", "#{path}.value", "empty_filter", "filter value is required")
        elsif value.match?(/[\s\x00-\x1f\x7f]/) || value.start_with?("#")
          findings << finding("error", "#{path}.value", "invalid_filter", "filter value #{value.inspect} contains whitespace or a control character")
        elsif seen[value]
          findings << finding("error", "#{path}.value", "duplicate_filter", "filter value is duplicated")
        end
        seen[value] = true
        Array(filter["leading"]).each do |line|
          text = line.to_s
          # A comment smuggling a newline/control character
          # ("# ok\ninjected.example.com") is an injected entry, not a
          # comment; render_filters drops the same lines.
          next if !text.match?(CONTROL) &&
                  (text.strip.empty? || text.lstrip.start_with?("#"))

          findings << finding("error", "#{path}.leading", "invalid_filter", "filter leading lines must be comments")
        end
      end
    end

    def unsafe_field?(value)
      value.include?(",") || value.match?(CONTROL)
    end

    # Shared with the application layer's provider-refresh entry
    # check: "." / ".." are dot segments in the controller URL,
    # separators smuggle extra path, surrounding whitespace can
    # never be the exact configured name.
    def self.unsafe_provider_name?(name)
      name = name.to_s
      name.match?(CONTROL) ||
        name.include?("/") ||
        name.include?("\\") ||
        name == "." ||
        name == ".." ||
        name != name.strip
    end

    def unsafe_provider_name?(name)
      self.class.unsafe_provider_name?(name)
    end

    def finding(level, path, code, message)
      {
        "level" => level,
        "path" => path,
        "code" => code,
        "message" => message
      }
    end
  end
end
