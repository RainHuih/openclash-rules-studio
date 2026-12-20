require_relative "runtime"
require_relative "file_editor"

begin
  require "date"
rescue LoadError
  nil
end

module OpenclashRulesStudio
  class CandidateBuilder
    class InvalidCandidate < StandardError; end

    MAX_CANDIDATE_BYTES = 16 * 1024 * 1024

    IP_RULE_TYPES = %w[
      IP-CIDR
      IP-CIDR6
      SRC-IP-CIDR
      SRC-IP-CIDR6
      IP-SUFFIX
      SRC-IP-SUFFIX
    ].freeze

    def initialize(base_config_path, directory)
      @base_config_path = base_config_path
      @directory = directory
    end

    # Builds the config Mihomo would run after apply, as faithfully as the
    # generated base config allows: the previous custom providers/rules/
    # filters are subtracted from the base before the new ones are merged
    # in, so deletions actually take effect in validation instead of being
    # masked by the still-running configuration.
    def build(rules_text, filters_text, previous_rules_text: nil, previous_filters_text: nil)
      base = safe_load_yaml(File.read(@base_config_path))
      custom = safe_load_yaml(rules_text) || {}
      previous = previous_rules_text ? (safe_load_yaml(previous_rules_text) || {}) : {}
      unless base.is_a?(Hash) && custom.is_a?(Hash) && previous.is_a?(Hash)
        raise InvalidCandidate, "candidate YAML must contain mappings"
      end
      base = normalize_yaml_value(base)
      custom = normalize_yaml_value(custom)
      previous = normalize_yaml_value(previous)

      providers = custom["rule-providers"]
      if providers && !providers.is_a?(Hash)
        raise InvalidCandidate, "candidate rule-providers must be a mapping"
      end
      rules = custom["rules"]
      if rules && !rules.is_a?(Array)
        raise InvalidCandidate, "candidate rules must be a sequence"
      end
      previous_providers = previous["rule-providers"].is_a?(Hash) ? previous["rule-providers"] : {}
      previous_rules = previous["rules"].is_a?(Array) ? previous["rules"] : []
      # A rule that YAML read as a mapping/sequence (e.g. an unquoted
      # ": " field in a legacy file) must fail clearly here instead of
      # being stringified into a garbage rule Mihomo would reject.
      if !base["rules"].nil? && !base["rules"].is_a?(Array)
        raise InvalidCandidate, "candidate rules must be a sequence"
      end
      [rules, previous_rules, base["rules"]].each do |list|
        next unless list.is_a?(Array)
        next if list.all? { |rule| rule.is_a?(String) }

        raise InvalidCandidate, "candidate rules must be strings"
      end

      base["rule-providers"] = {} unless base["rule-providers"].is_a?(Hash)
      (previous_providers.keys - (providers || {}).keys).each do |name|
        base["rule-providers"].delete(name)
      end
      base["rule-providers"].merge!(providers) if providers

      candidate_rules = Array(rules).map { |rule| normalize_rule(rule.to_s) }
      remaining_rules = subtract_once(
        Array(base["rules"]).map { |rule| normalize_rule(rule.to_s) },
        previous_rules.map { |rule| normalize_rule(rule.to_s) }
      )
      base["rules"] = candidate_rules + remaining_rules

      # OpenClash merges the custom fake-ip filters into the generated DNS
      # section; mirror that instead of replacing the whole list.
      filters = parse_filters(filters_text)
      previous_filters = parse_filters(previous_filters_text.to_s)
      base["dns"] = {} unless base["dns"].is_a?(Hash)
      existing_filters = Array(base["dns"]["fake-ip-filter"]).map(&:to_s)
      merged_filters = subtract_once(existing_filters, previous_filters) + filters
      base["dns"]["fake-ip-filter"] = merged_filters.uniq

      dumped = YAML.dump(base)
      if dumped.bytesize > MAX_CANDIDATE_BYTES
        raise InvalidCandidate, "candidate configuration is too large"
      end

      FileUtils.mkdir_p(@directory, mode: 0o700)
      path = File.join(
        @directory,
        "candidate-#{Process.pid}-#{SecureRandom.hex(4)}.yaml"
      )
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        file.write(dumped)
        file.flush
        file.fsync
      end
      path
    rescue Psych::Exception, TypeError, SystemStackError => error
      # Dangling aliases, duplicate keys, extra documents and
      # alias-expansion/depth overflow in any of base/custom/previous
      # all land here as a structured rejection, before any candidate
      # file is written.
      raise InvalidCandidate, "candidate YAML is invalid: #{error.class.name}"
    end

    private

    # Runtime.safe_load permits no classes, so an unquoted date/timestamp
    # scalar anywhere in the base/custom/previous config raised
    # Psych::DisallowedClass and failed every apply. Permit only
    # Date/DateTime/Time and normalize them to ISO strings; every other
    # custom class still raises.
    def safe_load_yaml(source)
      # Same parser as the file editor: plain yes/on (and numeric)
      # provider names must not merge into one key here either, or
      # candidate validation tests a different config than the one
      # apply writes. It also rejects dangling aliases, duplicate
      # mapping keys and extra documents, and bounds alias expansion
      # and nesting depth before copying anything, so the 16 MiB
      # dumped-size cap below is no longer the first line of defence.
      FileEditor.load_yaml(source)
    end

    def normalize_yaml_value(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[key.is_a?(String) ? key : normalize_yaml_value(key).to_s] =
            normalize_yaml_value(item)
        end
      when Array
        value.map { |item| normalize_yaml_value(item) }
      else
        if (defined?(DateTime) && value.is_a?(DateTime)) ||
           (defined?(Date) && value.is_a?(Date)) ||
           value.is_a?(Time)
          value.respond_to?(:iso8601) ? value.iso8601 : value.to_s
        elsif value.is_a?(Symbol)
          value.to_s
        else
          value
        end
      end
    end

    def parse_filters(text)
      text.lines.map(&:strip).reject do |line|
        line.empty? || line.start_with?("#")
      end
    end

    # Multiset subtraction: removes one occurrence of each entry in +remove+.
    def subtract_once(list, remove)
      counts = Hash.new(0)
      remove.each { |entry| counts[entry] += 1 }
      list.reject do |entry|
        if counts[entry].positive?
          counts[entry] -= 1
          true
        else
          false
        end
      end
    end

    def normalize_rule(rule)
      parts = rule.split(",")
      return rule unless IP_RULE_TYPES.include?(parts[0].to_s.upcase)
      return rule if parts.length < 2 || parts[1].to_s.include?("/")

      parts[1] = "#{parts[1]}/#{parts[1].include?(":") ? 128 : 32}"
      parts.join(",")
    end
  end
end
