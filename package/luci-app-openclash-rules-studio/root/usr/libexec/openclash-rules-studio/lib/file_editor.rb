require_relative "runtime"

begin
  require "date"
rescue LoadError
  nil
end

module OpenclashRulesStudio
  class FileEditor
    class InvalidSection < StandardError; end

    MANAGED_RULE_TYPES = %w[
      DOMAIN
      DOMAIN-SUFFIX
      DOMAIN-KEYWORD
      GEOSITE
      RULE-SET
      IP-CIDR
      IP-CIDR6
      SRC-IP-CIDR
      PROCESS-NAME
      DST-PORT
      SRC-PORT
    ].freeze

    PROVIDER_KEYS = %w[
      type behavior url path interval format proxy payload
    ].freeze

    # Disabled managed rules are written as a marked comment so they survive
    # apply and can be re-enabled; OpenClash/Mihomo ignore the comment.
    DISABLED_PREFIX = "# rules-studio-disabled: "

    CONTROL = /[\x00-\x1f\x7f]/.freeze

    # Plain scalars Psych (YAML 1.1) resolves as booleans but Mihomo's
    # yaml.v3 (YAML 1.2 core) reads as strings: a provider named `yes:`,
    # `on:` or `n:`, or `proxy: on` for a group named "on". Loading them
    # through Psych merged yes/true/on into one provider and silently
    # deleted the rest on apply, so the AST converter below keeps these
    # spellings as strings. true/false stay booleans (1.2 core), except
    # in mapping keys and known string fields, where the spelling is the
    # name (`true:` provider, `proxy: true` group).
    YAML_11_BOOL = %w[y Y n N yes Yes YES no No NO on On ON off Off OFF].freeze
    YAML_CORE_BOOL = %w[true True TRUE false False FALSE].freeze
    YAML_NULL = ["~", "null", "Null", "NULL", ""].freeze
    STRING_PROVIDER_KEYS = %w[type behavior url path format proxy].freeze
    # Provider fields Mihomo reads as integers: their plain scalars are
    # resolved the way Mihomo's yaml.v3 resolves them and rendered
    # canonically. yaml.v3 is NOT YAML 1.2 core for integers: it strips
    # underscores, then Go ParseInt base 0 reads 0777 as octal 511,
    # 0b101 as 5, 0o17 as 15 and 1_000 as 1000 (resolve.go). Everywhere
    # else in a provider (extra fields, a raw non-mapping provider) a
    # non-canonical numeric spelling is kept verbatim as a string, so
    # the written form round-trips instead of being canonicalised.
    INT_PROVIDER_KEYS = %w[interval size-limit].freeze
    # Applied to the underscore-stripped spelling, mirroring yaml.v3.
    YAML_V3_INT = /\A([-+]?)(?:0[bB]([01]+)|0[oO]([0-7]+)|0[xX]([0-9a-fA-F]+)|(0[0-7]*)|([1-9][0-9]*))\z/.freeze
    YAML_V3_FLOAT = /\A[-+]?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?\z/.freeze
    CORE_INF = /\A([-+]?)\.(?:inf|Inf|INF)\z/.freeze
    CORE_NAN = /\A\.(?:nan|NaN|NAN)\z/.freeze
    TIMESTAMP_LIKE = /\A[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}(?:[Tt ]|[ \t]+[0-9]{1,2}:|\z)/.freeze

    # Alias expansion / nesting budgets, enforced before any deep copy:
    # a few hundred bytes of nested aliases otherwise expand for tens
    # of seconds (and gigabytes) before the candidate size cap is
    # reached, and deep nesting recursed into SystemStackError. Cost
    # is expanded nodes plus scalar bytes/16; depth is expanded depth
    # (through aliases), which also bounds deep_dup/normalize/dump
    # recursion. Legit configs sit orders of magnitude below both.
    MAX_YAML_DEPTH = 256
    MAX_YAML_EXPANDED_COST = 1_000_000

    # The rules/filters files are read whole into memory (and echoed
    # into the JSON draft), so bound them before reading: a runaway
    # or replaced file must fail as a structured error, not OOM the
    # core. Legit custom rule lists sit far below this.
    MAX_RULES_BYTES = 16 * 1024 * 1024
    MAX_FILTERS_BYTES = 4 * 1024 * 1024

    # Provider extra/_raw nesting rides in the JSON draft, whose
    # generator refuses nesting past 100: an extra nested 101-256
    # deep (inside MAX_YAML_DEPTH) used to load fine and then crash
    # state JSON generation. Cap provider data well under the JSON
    # limit (the draft wrapper adds several levels of its own).
    MAX_PROVIDER_DEPTH = 64

    Snapshot = Struct.new(
      :digest,
      :rules_text,
      :filters_text,
      :rules,
      :providers,
      :filters,
      :unmanaged,
      keyword_init: true
    ) do
      def to_draft
        {
          "rules" => rules,
          "providers" => providers,
          "fake_ip_filters" => filters,
          "unmanaged" => unmanaged
        }
      end
    end

    def initialize(rules_path, filters_path)
      @rules_path = rules_path
      @filters_path = filters_path
    end

    # Parse an in-memory rules/filters pair (e.g. a backup) into a
    # Snapshot without touching the filesystem. Raises
    # InvalidSection exactly like #load does for a malformed pair.
    def self.parse_pair(rules_text, filters_text)
      editor = new(nil, nil)
      parsed_rules = editor.send(:parse_rules_file, rules_text.to_s)
      parsed_filters = editor.send(:parse_filters_file, filters_text.to_s)
      Snapshot.new(
        digest: Digest::SHA256.hexdigest("#{rules_text}\0#{filters_text}"),
        rules_text: rules_text,
        filters_text: filters_text,
        rules: parsed_rules["rules"],
        providers: parsed_rules["providers"],
        filters: parsed_filters["filters"],
        unmanaged: {
          "prefix" => parsed_rules["prefix"],
          "rules" => parsed_rules["unmanaged"],
          "providers" => parsed_rules["provider_unmanaged"],
          "filters" => parsed_filters["unmanaged"],
          "suffix" => parsed_rules["suffix"]
        }
      )
    end

    def load
      rules_text = read_capped(@rules_path, MAX_RULES_BYTES, "rules")
      filters_text = read_capped(@filters_path, MAX_FILTERS_BYTES, "fake-ip filters")
      parsed_rules = parse_rules_file(rules_text)
      parsed_filters = parse_filters_file(filters_text)

      Snapshot.new(
        digest: Digest::SHA256.hexdigest("#{rules_text}\0#{filters_text}"),
        rules_text: rules_text,
        filters_text: filters_text,
        rules: parsed_rules["rules"],
        providers: parsed_rules["providers"],
        filters: parsed_filters["filters"],
        unmanaged: {
          "prefix" => parsed_rules["prefix"],
          "rules" => parsed_rules["unmanaged"],
          "providers" => parsed_rules["provider_unmanaged"],
          "filters" => parsed_filters["unmanaged"],
          "suffix" => parsed_rules["suffix"]
        }
      )
    end

    def render(draft)
      layout = draft.fetch("unmanaged", {})
      provider_text = join_lines(layout.fetch("prefix", []))
      provider_text << render_providers(draft.fetch("providers", []))
      # Provider unmanaged lines are comments/blank lines by construction;
      # anything else (including a smuggled newline) is dropped, never
      # written into the YAML section.
      provider_text << safe_comment_lines(layout.fetch("providers", [])).join("\n")
      provider_text << "\n" unless provider_text.end_with?("\n")

      rule_text = "rules:\n"
      rule_text << render_rule_section(draft.fetch("rules", []), layout.fetch("rules", []))

      filter_text = render_filters(draft.fetch("fake_ip_filters", []))
      unmanaged_filters = safe_comment_lines(layout.fetch("filters", []))
      unless unmanaged_filters.empty?
        filter_text << unmanaged_filters.join("\n")
        filter_text << "\n" unless filter_text.end_with?("\n")
      end

      rules_text = provider_text + rule_text + join_lines(layout.fetch("suffix", []))
      # Never hand back (preview/apply) a rules file that is not one
      # valid YAML mapping: a dangling alias, duplicate top-level key
      # or second document smuggled in through the verbatim
      # prefix/suffix would otherwise be written to disk as-is.
      validate_rendered_rules(rules_text)
      {
        "rules_text" => rules_text,
        "filters_text" => filter_text
      }
    end

    # Shared YAML entry point (candidate builder parses the same files):
    # YAML 1.1 plain booleans (yes/on/...) stay strings instead of
    # merging provider names into one bool key.
    def self.load_yaml(source)
      new(nil, nil).send(:safe_load_yaml, source)
    end

    private

    # Read at most cap+1 bytes so an oversized file is rejected
    # without ever holding it whole. binread + force UTF-8 matches
    # the encoding File.read produced under runtime.rb's pin.
    def read_capped(path, cap, label)
      text = File.binread(path, cap + 1) || +""
      if text.bytesize > cap
        raise InvalidSection, "#{label} file exceeds the #{cap}-byte size limit"
      end

      text.force_encoding(Encoding::UTF_8)
    end

    # Runtime.safe_load permits no classes, so an unquoted date/timestamp
    # scalar anywhere in the provider section (e.g. an extra field) raised
    # Psych::DisallowedClass and failed the whole load. Permit only
    # Date/DateTime/Time here and normalize them to ISO strings below, so
    # drafts stay JSON-safe and render back as the same lexical value.
    # Every other custom class (Symbol, ruby/object, ...) still raises.
    def safe_load_yaml(source)
      root = parse_yaml_document(source.to_s)
      return nil if root.nil?

      convert_yaml_document(root)
    rescue SystemStackError
      raise Psych::Exception, "YAML nesting is too deep"
    rescue NameError, NoMethodError
      # Psych without the AST/scanner API (very old builds): fall back to
      # plain safe_load. YAML 1.1 plain booleans are not preserved on
      # that path, but loading still works.
      begin
        legacy_safe_load_yaml(source)
      rescue SystemStackError
        raise Psych::Exception, "YAML nesting is too deep"
      end
    end

    # Parses exactly one YAML document. A second document used to be
    # silently dropped by Psych.parse (only the first document was
    # read), so multi-document input is rejected outright; AST depth
    # and node count are bounded here, before any recursive conversion
    # or alias expansion runs.
    def parse_yaml_document(source)
      stream = Psych.parse_stream(source)
      documents = stream.children
      if documents.length > 1
        raise Psych::Exception, "multiple YAML documents are not supported"
      end
      return nil if documents.empty?

      root = documents.first.root
      return nil if root.nil?

      check_yaml_ast_limits(root)
      root
    end

    def check_yaml_ast_limits(root)
      count = 0
      stack = [[root, 1]]
      until stack.empty?
        node, depth = stack.pop
        if depth > MAX_YAML_DEPTH
          raise Psych::Exception, "YAML nesting is too deep"
        end
        count += 1
        if count > MAX_YAML_EXPANDED_COST
          raise Psych::Exception, "YAML document is too large"
        end
        children = node.respond_to?(:children) ? node.children : nil
        next unless children

        children.each { |child| stack << [child, depth + 1] }
      end
    end

    def convert_yaml_document(root)
      permitted = []
      permitted << "Date" if defined?(Date)
      permitted << "DateTime" if defined?(DateTime)
      permitted << "Time"
      class_loader = Psych::ClassLoader::Restricted.new(permitted, [])
      env = {
        scanner: Psych::ScalarScanner.new(class_loader),
        class_loader: class_loader,
        anchors: {},
        anchor_costs: {},
        anchor_depths: {},
        spent: 0
      }
      convert_yaml_node(root, :root, env).first
    end

    def legacy_safe_load_yaml(source)
      # The legacy path cannot bound alias expansion or see extra
      # documents, so refuse those shapes explicitly instead of
      # expanding/dropping them silently.
      begin
        if Psych.parse_stream(source.to_s).children.length > 1
          raise Psych::Exception, "multiple YAML documents are not supported"
        end
      rescue NameError, NoMethodError
        nil
      end
      if source.to_s.match?(/(?:\A|[\s\[{,:])\*[^\s\[\]{},]+/)
        raise Psych::Exception, "YAML aliases are not supported by this Psych build"
      end

      permitted = []
      permitted << Date if defined?(Date)
      permitted << DateTime if defined?(DateTime)
      permitted << Time
      begin
        YAML.safe_load(source.to_s, permitted_classes: permitted, aliases: true)
      rescue ArgumentError, TypeError
        begin
          YAML.safe_load(source.to_s, permitted, [], true)
        rescue ArgumentError, TypeError
          Runtime.safe_load(source)
        end
      end
    end

    def charge_yaml_cost(env, amount)
      env[:spent] += amount
      return unless env[:spent] > MAX_YAML_EXPANDED_COST

      raise Psych::Exception, "YAML expansion is too large"
    end

    # AST -> Ruby conversion with YAML 1.2-core scalar resolution (the
    # 1.1-only booleans/numbers above stay strings or keep their
    # spelling). Returns [value, expanded_depth]. Anchors record their
    # expanded cost/depth so an alias is charged (and rejected) before
    # it is deep-copied, never after. Duplicate mapping keys are
    # rejected instead of last-one-wins silently dropping a provider,
    # a section, or a field. Explicit core tags, timestamps and
    # disallowed ruby classes mirror Psych.safe_load with only
    # Date/DateTime/Time permitted, via its own ScalarScanner.
    def convert_yaml_node(node, context, env)
      start_cost = env[:spent]
      value, depth = convert_yaml_node_inner(node, context, env)
      if depth > MAX_YAML_DEPTH
        raise Psych::Exception, "YAML nesting is too deep"
      end
      if node.anchor && !node.is_a?(Psych::Nodes::Alias)
        env[:anchors][node.anchor] = value
        env[:anchor_costs][node.anchor] = env[:spent] - start_cost
        env[:anchor_depths][node.anchor] = depth
      end
      [value, depth]
    end

    def convert_yaml_node_inner(node, context, env)
      case node
      when Psych::Nodes::Mapping
        reject_ruby_tag(node, env)
        charge_yaml_cost(env, 1)
        if node.tag == "tag:yaml.org,2002:set"
          env[:class_loader].load("Psych::Set")
        end
        result = {}
        merges = []
        seen_keys = {}
        depth = 1
        node.children.each_slice(2) do |key_node, value_node|
          if yaml_merge_key?(key_node)
            charge_yaml_cost(env, 1)
            merged, merged_depth = convert_yaml_node(value_node, context, env)
            depth = [depth, merged_depth + 1].max
            case merged
            when Hash then merges << merged
            when Array then merges.concat(merged.select { |item| item.is_a?(Hash) })
            end
          else
            key, key_depth = convert_yaml_key(key_node, env)
            identity = yaml_key_identity(key)
            if seen_keys.key?(identity)
              raise Psych::Exception, "duplicate YAML mapping key: #{identity}"
            end
            seen_keys[identity] = true
            value, value_depth = convert_yaml_node(
              value_node, yaml_child_context(context, key), env
            )
            depth = [depth, key_depth + 1, value_depth + 1].max
            result[key] = value
          end
        end
        unless merges.empty?
          merged_result = {}
          merges.each do |merged|
            merged.each do |key, value|
              merged_result[key] = value unless merged_result.key?(key)
            end
          end
          result = merged_result.merge(result)
        end
        [result, depth]
      when Psych::Nodes::Sequence
        reject_ruby_tag(node, env)
        charge_yaml_cost(env, 1)
        item_context = yaml_item_context(context)
        depth = 1
        items = node.children.map do |child|
          value, child_depth = convert_yaml_node(child, item_context, env)
          depth = [depth, child_depth + 1].max
          value
        end
        if node.tag == "tag:yaml.org,2002:omap"
          items = items.each_with_object({}) do |item, hash|
            hash.merge!(item) if item.is_a?(Hash)
          end
        end
        [items, depth]
      when Psych::Nodes::Alias
        unless env[:anchors].key?(node.anchor)
          raise Psych::AnchorNotDefined, node.anchor
        end

        # Charge the anchor's full expanded cost before copying it:
        # nested aliases are rejected here, not after gigabytes of
        # deep_dup work.
        charge_yaml_cost(env, env[:anchor_costs][node.anchor] || 1)
        [deep_dup_yaml(env[:anchors][node.anchor]),
         env[:anchor_depths][node.anchor] || 1]
      when Psych::Nodes::Scalar
        charge_yaml_cost(env, 1 + node.value.to_s.bytesize / 16)
        [convert_yaml_scalar(node, context, env), 1]
      else
        raise Psych::Exception, "unsupported YAML node"
      end
    end

    # Identity used for duplicate detection: keys are names in every
    # mapping this code manages (providers, fields, top level), and
    # normalize_yaml_value stringifies scalar keys, so an explicit
    # !!int 511 key and a plain 511 key would merge there even though
    # Ruby keeps them apart. Compare the stringified form.
    def yaml_key_identity(key)
      case key
      when String then key
      when Array, Hash then key
      when nil then ""
      else
        key.respond_to?(:iso8601) ? key.iso8601 : key.to_s
      end
    end

    def yaml_child_context(context, key)
      case context
      when :root
        key == "rule-providers" ? :providers : :generic
      when :providers
        :provider_fields
      when :provider_fields
        if STRING_PROVIDER_KEYS.include?(key)
          :string_value
        elsif key == "payload"
          :payload
        elsif INT_PROVIDER_KEYS.include?(key)
          :int_value
        else
          :extra_value
        end
      when :extra_value
        # health-check: {interval: ...} is still a known integer
        # field, just nested inside an extra mapping.
        key == "interval" ? :int_value : :extra_value
      else
        :generic
      end
    end

    def yaml_item_context(context)
      case context
      when :payload then :string_value
      when :extra_value, :provider_fields then :extra_value
      else :generic
      end
    end

    def yaml_merge_key?(node)
      node.is_a?(Psych::Nodes::Scalar) &&
        node.style == Psych::Nodes::Scalar::PLAIN &&
        node.value == "<<" &&
        (node.tag.nil? || node.tag == "tag:yaml.org,2002:merge")
    end

    def convert_yaml_key(node, env)
      if node.is_a?(Psych::Nodes::Scalar) &&
         node.style == Psych::Nodes::Scalar::PLAIN &&
         (node.tag.nil? || !node.tag.start_with?("tag:yaml.org,2002:"))
        reject_ruby_tag(node, env)
        # A mapping key is a name: `yes:` / `true:` / `null:` /
        # `0777:` / `511:` / `1_000:` / `1.00:` providers (and extra
        # keys) keep their exact spelling instead of resolving into
        # one boolean/nil/number key and silently merging.
        cost = 1 + node.value.to_s.bytesize / 16
        charge_yaml_cost(env, cost)
        if node.anchor
          env[:anchors][node.anchor] = node.value
          env[:anchor_costs][node.anchor] = cost
          env[:anchor_depths][node.anchor] = 1
        end
        return [node.value, 1]
      end

      convert_yaml_node(node, :generic, env)
    end

    def convert_yaml_scalar(node, context, env)
      reject_ruby_tag(node, env)
      case node.tag
      when "tag:yaml.org,2002:str"
        return node.value
      when "tag:yaml.org,2002:binary"
        decoded = node.value.unpack1("m") || node.value
        # Non-UTF-8 bytes cannot ride in the JSON draft (JSON.generate
        # raises on them and the whole state page fails). Keep the
        # base64 spelling as a plain string instead: information is
        # preserved, JSON stays safe. Valid UTF-8 binary is text.
        utf8 = decoded.dup.force_encoding(Encoding::UTF_8)
        return utf8 if utf8.valid_encoding?

        return node.value.gsub(/\s+/, "")
      when "tag:yaml.org,2002:bool", "tag:yaml.org,2002:int",
           "tag:yaml.org,2002:float", "tag:yaml.org,2002:timestamp"
        value = env[:scanner].tokenize(node.value)
        # !!float .inf / 1e999: Infinity/NaN cannot ride in the JSON
        # draft (generation raises and the state page dies), so keep
        # the spelling as a string like plain non-finite scalars;
        # the validator rejects it in numeric fields.
        return node.value if value.is_a?(Float) && !value.finite?

        return value
      end
      return node.value unless node.style == Psych::Nodes::Scalar::PLAIN
      return node.value if YAML_11_BOOL.include?(node.value)

      if context == :string_value
        # Known string fields keep the written spelling (`proxy: true`
        # is a group named "true", `proxy: 123` a group named "123");
        # an empty plain scalar is still nil (`url:` with no value).
        return node.value.empty? ? nil : node.value
      end

      resolve_plain_scalar(node.value, context, env)
    end

    # Plain-scalar resolution matching Mihomo's yaml.v3 instead of
    # Psych's YAML 1.1: yes/on stay strings (handled by the caller),
    # 0777 is octal 511, 0b101 is 5, 1_000 is 1000, 0o17 is 15, 1e3
    # is a float, and 1:30 (sexagesimal, dropped by yaml.v3) is a
    # string. Outside known integer fields a non-canonical numeric
    # spelling (0777, 1_000, 1.00, 0x10, +123) is preserved verbatim
    # as a string so extra fields keep their written form.
    def resolve_plain_scalar(text, context, env)
      return nil if YAML_NULL.include?(text)
      return env[:scanner].tokenize(text) if YAML_CORE_BOOL.include?(text)

      number = yaml_v3_number_value(text)
      unless number.nil?
        # Non-finite floats keep their spelling in EVERY context,
        # known integer fields included: Infinity/NaN cannot be
        # represented in the JSON draft (generation raises and the
        # state page dies before validation can report the field),
        # so `interval: .inf` / `interval: 1e999` arrive as the
        # string ".inf" / "1e999" for the validator to reject.
        return text if number.is_a?(Float) && !number.finite?

        if (context == :extra_value || context == :provider_fields) &&
           text != canonical_number_text(number)
          return text
        end
        return number
      end
      return env[:scanner].tokenize(text) if text.match?(TIMESTAMP_LIKE)

      text
    end

    # yaml.v3 resolve(): only scalars starting with a digit, sign or
    # dot are numeric candidates; underscores are stripped before
    # parsing (1_000, 0b1_01, even +_1), integers go through Go
    # ParseInt base 0 (leading-zero octal, 0b/0o/0x prefixes), and
    # what is not an integer may still be a float -- including 09,
    # which is not valid octal and resolves as float 9.
    def yaml_v3_number_value(text)
      # Absurdly long numerals stay strings: converting a megabyte of
      # digits to a Bignum is its own denial of service, and Mihomo
      # would reject the overflow anyway.
      return nil if text.bytesize > 64
      return nil unless text.match?(/\A[0-9+.\-]/)

      case text
      when CORE_INF
        return Regexp.last_match(1) == "-" ? -Float::INFINITY : Float::INFINITY
      when CORE_NAN
        return Float::NAN
      end

      plain = text.delete("_")
      if (match = plain.match(YAML_V3_INT))
        sign = match[1] == "-" ? -1 : 1
        value =
          if match[2] then match[2].to_i(2)
          elsif match[3] then match[3].to_i(8)
          elsif match[4] then match[4].to_i(16)
          elsif match[5] then match[5].to_i(8)
          else match[6].to_i(10)
          end
        return sign * value
      end
      return plain.to_f if plain.match?(YAML_V3_FLOAT)

      nil
    end

    def canonical_number_text(number)
      return number.to_s if number.is_a?(Integer)
      return ".nan" if number.nan?
      return number.positive? ? ".inf" : "-.inf" if number.infinite?

      number.to_s
    end

    def reject_ruby_tag(node, env)
      tag = node.tag
      return unless tag && tag.start_with?("!ruby/")

      class_name = tag.sub(%r{\A!ruby/(?:object|struct|hash|array|symbol|class|module|range|regexp|exception|encoding|binary|complex|rational):?}, "")
      env[:class_loader].load(class_name.empty? ? tag : class_name)
    end

    def deep_dup_yaml(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[deep_dup_yaml(key)] = deep_dup_yaml(item)
        end
      when Array
        value.map { |item| deep_dup_yaml(item) }
      when String
        value.dup
      else
        value
      end
    end

    # Strings that are not valid UTF-8 (e.g. a !!binary extra that
    # slipped past the scalar converter, or a binary mapping key)
    # become their base64 spelling so JSON serialization of the
    # draft can never crash on them.
    def json_safe_string(value)
      text = value.to_s.dup
      utf8 = text.force_encoding(Encoding::UTF_8)
      return utf8 if utf8.valid_encoding?

      [value.to_s.b].pack("m0")
    end

    def normalize_yaml_value(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[json_safe_string(key)] = normalize_yaml_value(item)
        end
      when Array
        value.map { |item| normalize_yaml_value(item) }
      when String
        json_safe_string(value)
      when Float
        # Belt and braces for the legacy safe_load path: a non-finite
        # float must never reach the JSON draft as a number.
        value.finite? ? value : canonical_number_text(value)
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

    # Section headers may carry an inline empty value and/or a trailing
    # comment: "rule-providers: {}", "rules: # comment", "rules: []".
    # Returns [name, inline_value, comment] or nil.
    def parse_section_header(line)
      match = line.match(/\A(rule-providers|rules):(?:[ \t]+(.*?))?[ \t]*\z/)
      return nil unless match

      rest = match[2].to_s.strip
      return [match[1], nil, nil] if rest.empty?
      return [match[1], nil, rest] if rest.start_with?("#")

      empty = rest.match(/\A(\{\}|\[\])(?:[ \t]+(#.*))?\z/)
      return [match[1], empty[1], empty[2]] if empty

      [match[1], rest, nil]
    end

    # Whole-file structural validation. The section-slicing parser
    # below only ever re-renders the provider mapping and the managed
    # rules; everything else is prefix/suffix verbatim. Shapes that
    # slicing cannot represent faithfully are refused explicitly here
    # instead of being silently dropped or merged: a second YAML
    # document, a duplicate top-level key (including a second
    # rule-providers:/rules: header, whose later copy used to win in
    # the candidate while the UI showed the first), a top-level key
    # sitting inside the provider section, a dangling alias, and an
    # anchor/alias pair crossing the provider section boundary (the
    # provider mapping is re-rendered from values, so its anchors do
    # not survive; aliases elsewhere would dangle, and an alias inside
    # it cannot see anchors defined in the verbatim prefix/suffix).
    # Anchors wholly inside the verbatim regions, or wholly inside
    # the provider section (expanded on render), keep working.
    def validate_rules_document(text, lines, provider_index, rules_index, tail_index)
      begin
        stream = Psych.parse_stream(text)
      rescue Psych::Exception
        # Not valid YAML as a whole (e.g. arbitrary preserved text in
        # the prefix/suffix): fall back to line-level checks for the
        # same shapes, then let section parsing proceed as before.
        validate_rules_document_fallback(lines, provider_index, rules_index)
        return
      rescue SystemStackError
        raise InvalidSection, "rules file YAML nesting is too deep"
      rescue NameError, NoMethodError
        validate_rules_document_fallback(lines, provider_index, rules_index)
        return
      end

      documents = stream.children
      if documents.length > 1
        raise InvalidSection,
              "multiple YAML documents in the rules file are not supported"
      end
      root = documents.empty? ? nil : documents.first.root
      unless root && root.respond_to?(:start_line)
        validate_rules_document_fallback(lines, provider_index, rules_index)
        return
      end
      unless root.is_a?(Psych::Nodes::Mapping)
        raise InvalidSection, "rules file must be a YAML mapping"
      end

      seen_keys = {}
      section_lines = {}
      root.children.each_slice(2) do |key_node, _value_node|
        line = key_node.start_line
        name = key_node.is_a?(Psych::Nodes::Scalar) ? key_node.value : nil
        if name
          if seen_keys.key?(name)
            raise InvalidSection, "duplicate top-level key in rules file: #{name}"
          end
          seen_keys[name] = true
          section_lines[line] = name
        end
        if line > provider_index && line < rules_index
          raise InvalidSection,
                "top-level key inside the rule-providers section is not supported: #{name}"
        end
        if line > rules_index && line < tail_index
          raise InvalidSection,
                "top-level key inside the rules section is not supported: #{name}"
        end
        if line == provider_index && name != "rule-providers"
          raise InvalidSection,
                "unexpected top-level key on the rule-providers line: #{name}"
        end
        if line == rules_index && name != "rules"
          raise InvalidSection,
                "unexpected top-level key on the rules line: #{name}"
        end
      end
      unless section_lines[provider_index] == "rule-providers" &&
             section_lines[rules_index] == "rules"
        raise InvalidSection,
              "rule-providers and rules must be top-level mapping keys"
      end

      validate_document_anchors(root, provider_index, rules_index, tail_index)
    end

    def validate_rules_document_fallback(lines, provider_index, rules_index)
      counts = Hash.new(0)
      lines.each do |line|
        header = parse_section_header(line)
        counts[header[0]] += 1 if header
      end
      counts.each do |name, count|
        if count > 1
          raise InvalidSection, "duplicate top-level key in rules file: #{name}"
        end
      end

      content_indexes = lines.each_index.select do |index|
        !lines[index].strip.empty? && !lines[index].lstrip.start_with?("#")
      end
      lines.each_with_index do |line, index|
        next unless line.match?(/\A(?:---|\.\.\.)(?:[ \t]|\z)/)
        # A leading --- and/or trailing ... still delimit one document.
        next if index == content_indexes.first && line.start_with?("---")
        next if index == content_indexes.last && line.start_with?("...")

        raise InvalidSection,
              "multiple YAML documents in the rules file are not supported"
      end

      lines[(provider_index + 1)...rules_index].each do |line|
        next unless line.match?(/\A[^\s#\-][^:\n]*:(?:[ \t]|\z)/)

        raise InvalidSection,
              "top-level key inside the rule-providers section is not supported"
      end
    end

    def document_region(line, provider_index, rules_index, tail_index)
      if line < provider_index
        :prefix
      elsif line < rules_index
        :providers
      elsif line < tail_index
        :rules
      else
        :suffix
      end
    end

    # Iterative pre-order walk (document order): an alias must refer
    # to the most recent preceding anchor definition, and the pair
    # must not cross the provider-section boundary in either
    # direction. Also bounds AST depth for the whole file.
    def validate_document_anchors(root, provider_index, rules_index, tail_index)
      definitions = {}
      stack = [[root, 1]]
      until stack.empty?
        node, depth = stack.pop
        if depth > MAX_YAML_DEPTH
          raise InvalidSection, "rules file YAML nesting is too deep"
        end
        region = document_region(
          node.start_line, provider_index, rules_index, tail_index
        )
        if node.is_a?(Psych::Nodes::Alias)
          definition_region = definitions[node.anchor]
          if definition_region.nil?
            raise InvalidSection, "alias references an unknown anchor: #{node.anchor}"
          end
          if (definition_region == :providers) != (region == :providers)
            raise InvalidSection,
                  "anchor crosses the rule-providers section boundary: #{node.anchor}"
          end
        elsif node.anchor
          definitions[node.anchor] = region
        end
        children = node.respond_to?(:children) ? node.children : nil
        next unless children

        children.reverse_each { |child| stack << [child, depth + 1] }
      end
    end

    # Rendered-output counterpart: one document, a mapping, no
    # duplicate top-level keys, no dangling alias, bounded depth.
    # Cross-region anchors are fine here as long as they resolve in
    # the rendered text itself (prefix anchor, suffix alias).
    def validate_rendered_rules(text)
      begin
        stream = Psych.parse_stream(text)
      rescue Psych::Exception => error
        raise InvalidSection, "rendered rules are not valid YAML: #{error.message}"
      rescue SystemStackError
        raise InvalidSection, "rendered rules YAML nesting is too deep"
      rescue NameError, NoMethodError
        return
      end

      documents = stream.children
      if documents.length > 1
        raise InvalidSection,
              "multiple YAML documents in the rules file are not supported"
      end
      root = documents.empty? ? nil : documents.first.root
      unless root.is_a?(Psych::Nodes::Mapping)
        raise InvalidSection, "rendered rules must be a YAML mapping"
      end

      seen_keys = {}
      root.children.each_slice(2) do |key_node, _value_node|
        next unless key_node.is_a?(Psych::Nodes::Scalar)

        if seen_keys.key?(key_node.value)
          raise InvalidSection,
                "duplicate top-level key in rules file: #{key_node.value}"
        end
        seen_keys[key_node.value] = true
      end

      definitions = {}
      stack = [[root, 1]]
      until stack.empty?
        node, depth = stack.pop
        if depth > MAX_YAML_DEPTH
          raise InvalidSection, "rendered rules YAML nesting is too deep"
        end
        if node.is_a?(Psych::Nodes::Alias)
          unless definitions.key?(node.anchor)
            raise InvalidSection, "alias references an unknown anchor: #{node.anchor}"
          end
        elsif node.anchor
          definitions[node.anchor] = true
        end
        children = node.respond_to?(:children) ? node.children : nil
        next unless children

        children.reverse_each { |child| stack << [child, depth + 1] }
      end
    end

    # Source lines (0-based, matching Psych node lines) that belong
    # to a multiline scalar and must not be extracted as comments or
    # blank separators. The scalar's end_line is the following token's
    # line for block scalars, so it is excluded; trailing blank lines
    # of a block scalar are separation (extractable) unless it keeps
    # them (|+/>+), while lines inside a quoted/plain scalar are
    # always content.
    def protected_scalar_lines(root, source_lines)
      protected = {}
      return protected if root.nil?

      stack = [root]
      until stack.empty?
        node = stack.pop
        if node.is_a?(Psych::Nodes::Scalar) && node.start_line < node.end_line
          range = ((node.start_line + 1)...node.end_line).to_a
          case node.style
          when Psych::Nodes::Scalar::LITERAL, Psych::Nodes::Scalar::FOLDED
            header = source_lines[node.start_line].to_s
            indicator = header[node.start_column..-1].to_s
            keep = indicator.match?(/\A[|>](?:\+|[0-9]+\+)/)
            last_content = range.reverse.find do |line|
              !source_lines[line].to_s.strip.empty?
            end
            range.each do |line|
              protected[line] = true if keep || (last_content && line <= last_content)
            end
          else
            # Quoted/plain scalars: end_line is the last content
            # line, so every line in between is content (a blank
            # line folds into the value).
            range.each { |line| protected[line] = true }
          end
        end
        children = node.respond_to?(:children) ? node.children : nil
        children.each { |child| stack << child } if children
      end
      protected
    end

    # Parses the provider section with its comment/blank lines still
    # in place, then extracts only the ones that are really comments:
    # a "#" or blank line inside a multiline scalar (block literal,
    # quoted, plain continuation) is scalar content, and extracting
    # it used to rewrite the value. Protected lines come from the
    # Psych AST node spans, so extraction is scalar-context aware.
    # Returns [provider_hash, extracted_comment_lines].
    def parse_provider_section(provider_inline, provider_data_lines, header_comment)
      source = +"rule-providers:"
      source << " #{provider_inline}" if provider_inline
      source << "\n"
      source << provider_data_lines.join("\n")
      source << "\n" unless provider_data_lines.empty?
      provider_root = parse_yaml_document(source)
      protected = protected_scalar_lines(provider_root, source.lines(chomp: true))
      provider_comments = []
      provider_data_lines.each_with_index do |line, index|
        next unless line.strip.empty? || line.lstrip.start_with?("#")
        next if protected[index + 1]

        provider_comments << line
      end
      provider_comments = [header_comment] + provider_comments if header_comment
      provider_hash =
        if provider_root.nil?
          {}
        else
          converted = convert_yaml_document(provider_root)
          unless converted.is_a?(Hash) &&
                 (converted.keys - ["rule-providers"]).empty?
            raise InvalidSection,
                  "unexpected top-level key in rule-providers section"
          end
          converted.fetch("rule-providers", {})
        end
      [provider_hash, provider_comments]
    rescue NameError, NoMethodError
      # Psych without the AST API: legacy extraction (multiline
      # scalar content is not protected on that path) plus the
      # legacy safe_load fallback.
      provider_comments = provider_data_lines.select do |line|
        line.strip.empty? || line.lstrip.start_with?("#")
      end
      provider_comments = [header_comment] + provider_comments if header_comment
      yaml_lines = provider_data_lines.reject do |line|
        line.strip.empty? || line.lstrip.start_with?("#")
      end
      provider_hash =
        if provider_inline.nil? && yaml_lines.empty?
          {}
        else
          source = +"rule-providers:"
          source << " #{provider_inline}" if provider_inline
          source << "\n"
          source << yaml_lines.join("\n")
          source << "\n" unless yaml_lines.empty?
          legacy_safe_load_yaml(source).fetch("rule-providers", {})
        end
      [provider_hash, provider_comments]
    end

    def parse_rules_file(text)
      lines = text.lines(chomp: true)
      headers = {}
      lines.each_with_index do |line, index|
        header = parse_section_header(line)
        next unless header

        headers[header[0]] ||= [index, header[1], header[2]]
      end
      provider_header = headers["rule-providers"]
      rules_header = headers["rules"]

      unless provider_header && rules_header && provider_header[0] < rules_header[0]
        raise InvalidSection, "rule-providers and rules sections are required in order"
      end
      provider_index = provider_header[0]
      rules_index = rules_header[0]
      provider_inline = provider_header[1]
      rules_inline = rules_header[1]

      if rules_inline && rules_inline != "[]"
        raise InvalidSection, "rules section must be a block sequence"
      end

      tail_index = (rules_index + 1...lines.length).find do |index|
        line = lines[index]
        !line.empty? && !line.start_with?(" ", "\t", "#") &&
          !line.start_with?("- ") && line != "-"
      end || lines.length

      validate_rules_document(text, lines, provider_index, rules_index, tail_index)

      provider_data_lines = lines[(provider_index + 1)...rules_index]
      provider_hash, provider_comments = parse_provider_section(
        provider_inline, provider_data_lines, provider_header[2]
      )
      provider_hash = {} if provider_hash.nil?
      unless provider_hash.is_a?(Hash)
        raise InvalidSection, "rule-providers section must be a mapping"
      end

      provider_id_counts = Hash.new(0)
      providers = provider_hash.map do |raw_name, data|
        # Extra/_raw nesting rides in the JSON draft: past
        # MAX_PROVIDER_DEPTH the draft JSON generator (limit 100)
        # would crash the state page, so refuse the shape here as a
        # structured error instead. Iterative: the check itself must
        # not recurse into the depth it is bounding.
        if container_depth(data) > MAX_PROVIDER_DEPTH
          raise InvalidSection,
                "provider #{raw_name} data nesting is too deep"
        end

        name = normalize_yaml_value(raw_name).to_s
        base = { "id" => unique_id(stable_id("provider", name), provider_id_counts),
                 "name" => name }
        if data.is_a?(Hash)
          normalized = normalize_yaml_value(data)
          known = {}
          PROVIDER_KEYS.each { |key| known[key] = normalized[key] if normalized.key?(key) }
          base.merge(known).merge(
            "extra" => normalized.reject { |key, _value| PROVIDER_KEYS.include?(key) }
          )
        elsif data.nil?
          base.merge("extra" => {}, "_raw" => nil)
        else
          # A non-mapping provider ("P: justastring") used to crash load
          # with NoMethodError. Preserve the raw scalar/sequence so it
          # renders back verbatim; the validator flags the shape and
          # blocks apply until the user fixes or deletes it.
          base.merge("extra" => {}, "_raw" => normalize_yaml_value(data))
        end
      end

      # Collect managed rules and unmanaged lines in file order first;
      # anchors can only be assigned once every rule has its final
      # (occurrence-unique) id.
      items = []
      if rules_inline == "[]" &&
         lines[(rules_index + 1)...tail_index].any? do |line|
           !line.strip.empty? && !line.lstrip.start_with?("#")
         end
        raise InvalidSection, "rules section must be a block sequence"
      end
      lines[(rules_index + 1)...tail_index].each do |line|
        stripped = line.strip
        if stripped.start_with?(DISABLED_PREFIX)
          content, note = split_rule_comment(stripped.delete_prefix(DISABLED_PREFIX))
          rule = parse_rule_pieces(content, false)
          if rule
            rule["note"] = note if note && !note.empty?
            items << [:rule, rule]
            next
          end
        end
        if stripped.empty? || line.lstrip.start_with?("#")
          items << [:unmanaged, line]
          next
        end

        match = line.match(/^\s*-\s+(.+?)\s*$/)
        unless match
          items << [:unmanaged, line]
          next
        end

        content, note = split_rule_comment(match[1])
        rule = parse_rule_pieces(content, true)
        rule["note"] = note if rule && note && !note.empty?
        if rule
          items << [:rule, rule]
        else
          items << [:unmanaged, line]
        end
      end
      if rules_header[2]
        items.unshift([:unmanaged, rules_header[2]])
      end

      rules = items.select { |kind, _value| kind == :rule }.map { |_kind, rule| rule }
      rule_id_counts = Hash.new(0)
      rules.each do |rule|
        rule["id"] = unique_id(rule["id"], rule_id_counts)
      end

      # Unmanaged lines (comments, GEOIP/MATCH/AND/... rules we do not
      # model) are anchored to the neighbouring managed rules by id, not
      # by numeric slot: inserting a rule at the top must not push a
      # trailing MATCH into the middle, and reordering must keep an
      # unmanaged line between its two neighbours. "slot" (how many
      # managed rules preceded the line) is kept as a fallback for when
      # both anchors are deleted, and old drafts carrying only "slot"
      # still render by slot. after_id nil means the line led the
      # section; before_id nil means it trailed it (e.g. MATCH).
      unmanaged = []
      previous_rule = nil
      rules_seen = 0
      items.each_with_index do |(kind, value), index|
        if kind == :rule
          previous_rule = value
          rules_seen += 1
          next
        end
        following = items[(index + 1)..-1].find { |next_kind, _v| next_kind == :rule }
        unmanaged << {
          "slot" => rules_seen,
          "after_id" => previous_rule && previous_rule["id"],
          "before_id" => following && following[1]["id"],
          "line" => value
        }
      end

      {
        "providers" => providers,
        "rules" => rules,
        "provider_unmanaged" => provider_comments,
        "unmanaged" => unmanaged,
        "prefix" => lines[0...provider_index],
        "suffix" => lines[tail_index...lines.length] || []
      }
    rescue Psych::Exception => error
      raise InvalidSection, "invalid rule-providers YAML: #{error.message}"
    end

    def parse_filters_file(text)
      filters = []
      pending_comments = []
      id_counts = Hash.new(0)
      text.lines(chomp: true).each do |line|
        stripped = line.strip
        if stripped.empty? || stripped.start_with?("#")
          pending_comments << line
          next
        end
        filters << {
          "id" => unique_id(stable_id("filter", stripped), id_counts),
          "value" => stripped,
          "leading" => pending_comments
        }
        pending_comments = []
      end
      { "filters" => filters, "unmanaged" => pending_comments }
    end

    def render_providers(providers)
      return "rule-providers:\n" if providers.empty?

      data = {}
      providers.each do |provider|
        name = provider.fetch("name")
        # Duplicate names used to silently overwrite the earlier
        # provider in this hash; refuse explicitly instead.
        if data.key?(name)
          raise InvalidSection, "duplicate provider name: #{name}"
        end
        values = {}
        # Extra (unknown) fields are written first and known keys overwrite
        # them, so a crafted extra can never replace url/path/type.
        extra = provider.fetch("extra", {})
        if extra.is_a?(Hash)
          extra.each do |key, value|
            values[key.to_s] = value unless PROVIDER_KEYS.include?(key.to_s)
          end
        end
        PROVIDER_KEYS.each do |key|
          next unless provider.key?(key)
          # Mihomo defaults format to yaml; a missing/empty format is
          # valid and must not be written back as an empty scalar.
          if key == "format"
            format = normalize_provider_format(provider[key])
            values[key] = format if format
            next
          end
          values[key] = key == "interval" ? normalize_provider_interval(provider[key]) : provider[key]
        end
        if values.empty? && provider.key?("_raw") &&
           raw_provider_value?(provider["_raw"])
          data[name] = provider["_raw"]
        else
          data[name] = values
        end
      end

      # A crafted draft can carry arbitrarily deep extra nesting;
      # reject it explicitly instead of recursing YAML.dump into
      # SystemStackError.
      check_render_depth(data)
      dumped = YAML.dump(data)
        .sub(/\A---\n/, "")
        .sub(/\n\.\.\.\n\z/, "\n")
      text = "rule-providers:\n"
      dumped.lines.each { |line| text << "  #{line}" }
      text
    end

    # Container nesting depth (scalar 0, [] / {} 1), iterative so the
    # measurement itself survives the depths it rejects.
    def container_depth(value)
      deepest = 0
      stack = [[value, 0]]
      until stack.empty?
        item, depth = stack.pop
        case item
        when Hash
          deepest = [deepest, depth + 1].max
          item.each_value { |child| stack << [child, depth + 1] }
        when Array
          deepest = [deepest, depth + 1].max
          item.each { |child| stack << [child, depth + 1] }
        end
      end
      deepest
    end

    def check_render_depth(data)
      stack = [[data, 1]]
      until stack.empty?
        value, depth = stack.pop
        # +1: data wraps each provider's values in the name mapping.
        if depth > MAX_PROVIDER_DEPTH + 1
          raise InvalidSection, "provider data nesting is too deep"
        end
        case value
        when Hash
          value.each_value { |item| stack << [item, depth + 1] }
        when Array
          value.each { |item| stack << [item, depth + 1] }
        when Float
          # Never write .inf/.nan into the rules file, even if a
          # crafted draft bypassed validation: Mihomo numeric fields
          # cannot hold them and the JSON draft cannot carry them.
          unless value.finite?
            raise InvalidSection, "provider data contains a non-finite number"
          end
        end
      end
    end

    # Render format/interval in the canonical form the validator
    # accepts (lowercase format, integer interval), whatever case,
    # surrounding whitespace, or string/decimal shape the draft held.
    # Unrecognised values pass through unchanged so validation, not
    # rendering, reports them.
    def normalize_provider_format(value)
      format = value.to_s.strip.downcase
      format.empty? ? nil : format
    end

    def normalize_provider_interval(value)
      case value
      when Integer
        value
      when Numeric
        value.finite? && value == value.to_i ? value.to_i : value
      when String
        text = value.strip
        if text.match?(/\A[+-]?\d+\z/)
          text.to_i
        elsif text.match?(/\A[+-]?\d+\.\d+\z/)
          number = text.to_f
          number == number.to_i ? number.to_i : number
        else
          value
        end
      else
        value
      end
    end

    # Only the scalar/sequence shapes parse can produce are written back;
    # a crafted mapping in _raw is ignored rather than rendered.
    def raw_provider_value?(value)
      case value
      when nil, String, Numeric, true, false then true
      when Array then value.all? { |item| raw_provider_value?(item) && !item.is_a?(Array) }
      else false
      end
    end

    def safe_comment_lines(lines)
      Array(lines).select do |line|
        text = line.to_s
        !text.match?(CONTROL) &&
          (text.strip.empty? || text.lstrip.start_with?("#"))
      end.map(&:to_s)
    end

    def render_filters(filters)
      return "" if filters.empty?

      filters.flat_map do |filter|
        value = filter.fetch("value").to_s
        if value.match?(/[\s\x00-\x1f\x7f]/) || value.start_with?("#")
          raise InvalidSection, "invalid fake-ip filter value"
        end

        # Leading lines may only be comments/blank lines, never new
        # entries; a leading line smuggling a newline or other control
        # character ("# ok\ninjected.example.com") is dropped whole.
        leading = safe_comment_lines(filter["leading"])
        leading + [value]
      end.join("\n") + "\n"
    end

    def render_rule_section(rules, unmanaged)
      index_by_id = {}
      rules.each_with_index do |rule, index|
        id = rule["id"]
        index_by_id[id] = index if id && !index_by_id.key?(id)
      end

      placed = Array(unmanaged).each_with_index.map do |entry, order|
        if entry.is_a?(Hash)
          [unmanaged_insertion_index(entry, rules, index_by_id), order, entry["line"].to_s]
        else
          # Legacy drafts stored bare lines; they rendered after all rules.
          [rules.length, order, entry.to_s]
        end
      end
      by_index = placed.group_by { |index, _order, _line| index }

      text = +""
      (0..rules.length).each do |index|
        Array(by_index[index])
          .sort_by { |_index, order, _line| order }
          .each { |_index, _order, line| text << "#{line}\n" }
        next if index >= rules.length

        rule = rules[index]
        if rule.fetch("enabled", true)
          text << "    - #{rule_line(rule)}\n"
        else
          text << "    #{DISABLED_PREFIX}#{rule_line(rule)}\n"
        end
      end
      text
    end

    # Where an unmanaged line lands among the current (possibly edited,
    # reordered, inserted-into, deleted-from) managed rules. New rules
    # have fresh ids, so they never capture an anchor: a trailing line
    # (before_id nil, e.g. MATCH) stays last even when rules are
    # appended, and a leading line stays first. Between two surviving
    # anchors the line stays between them whichever order they are now
    # in; with one anchor deleted it hugs the survivor; with both gone
    # it falls back to its original slot, clamped.
    def unmanaged_insertion_index(entry, rules, index_by_id)
      unless entry.key?("after_id") || entry.key?("before_id")
        return clamp_slot(entry["slot"], rules.length)
      end

      after_id = entry["after_id"]
      before_id = entry["before_id"]
      return rules.length if entry.key?("before_id") && before_id.nil?
      return 0 if entry.key?("after_id") && after_id.nil?

      after_index = after_id ? index_by_id[after_id] : nil
      before_index = before_id ? index_by_id[before_id] : nil
      if after_index && before_index
        [after_index, before_index].min + 1
      elsif after_index
        after_index + 1
      elsif before_index
        before_index
      else
        clamp_slot(entry["slot"], rules.length)
      end
    end

    def clamp_slot(slot, length)
      [[slot.to_i, 0].max, length].min
    end

    # A quoted scalar may itself contain " #"; only plain scalars
    # have trailing comments stripped (matching YAML semantics).
    # The comment is the rule's note and round-trips on render.
    def split_rule_comment(content)
      if content.start_with?("'", '"')
        quoted = content.match(/\A('(?:[^']|'')*'|"(?:\\.|[^"\\])*")\s+#(.*)\z/)
        return [quoted[1], quoted[2].strip] if quoted
      elsif (comment = content.match(/\s+#(.*)\z/))
        return [content.sub(/\s+#.*\z/, ""), comment[1].strip]
      end
      [content, nil]
    end

    def parse_rule_pieces(text, enabled)
      decoded = decode_rule_text(text.to_s)
      return nil if decoded.nil?

      # -1 keeps empty fields: "DOMAIN,x,,no-resolve" has an empty
      # target, not a shifted one.
      pieces = decoded.split(",", -1)
      type = pieces[0]
      payload = pieces[1]
      return nil unless MANAGED_RULE_TYPES.include?(type) && !payload.nil?

      target = pieces[2]
      options = pieces[3..-1] || []
      options.pop while !options.empty? && options.last.empty?
      {
        "id" => stable_id("rule", type, payload, target, options.join(",")),
        "enabled" => enabled,
        "type" => type,
        "payload" => payload,
        "target" => target,
        "options" => options,
        "note" => ""
      }
    end

    # Rendered rules whose fields contain YAML-significant sequences
    # (" #", ": ", a trailing ":", ...) are single-quoted as a whole
    # scalar; decode that form (and double-quoted) back here.
    def decode_rule_text(text)
      stripped = text.strip
      return text unless stripped.start_with?("'", '"')

      decoded = safe_load_yaml(stripped)
      decoded.is_a?(String) ? decoded : nil
    rescue Psych::Exception
      nil
    end

    def rule_line(rule)
      options = Array(rule.fetch("options", []))
      fields = [rule.fetch("type"), rule.fetch("payload")]
      # Empty fields keep their placeholder so later fields never shift;
      # a nil target with no options is the only omitted field.
      if !rule["target"].nil? || !options.empty?
        fields << rule["target"]
        fields.concat(options)
      end
      fields = fields.map { |value| value.nil? ? "" : value.to_s }
      fields.each do |field|
        if field.match?(/[,\x00-\x1f\x7f]/)
          raise InvalidSection, "rule field contains a comma or control character"
        end
      end
      line = fields.join(",")
      rendered = plain_yaml_scalar?(line) ? line : "'#{line.gsub("'", "''")}'"
      note = rule["note"].to_s.gsub(/[\r\n]+/, " ").strip
      note.empty? ? rendered : "#{rendered} # #{note}"
    end

    # A plain scalar is only safe if YAML reads it back byte-for-byte:
    # "DOMAIN,a # b,DIRECT" truncates at the comment, a ": " field
    # becomes a mapping, a trailing ":" becomes a key, and so on.
    def plain_yaml_scalar?(line)
      safe_load_yaml(line) == line
    rescue Psych::Exception
      false
    end

    def stable_id(*parts)
      Digest::SHA256.hexdigest(parts.join("\0"))[0, 16]
    end

    # Identical rules/filters share a content hash; suffix later
    # occurrences (-2, -3, ...) so ids are unique. Parse order is file
    # order and rendering preserves it, so parse->render->parse assigns
    # the same ids again.
    def unique_id(base, counts)
      counts[base] += 1
      counts[base] == 1 ? base : "#{base}-#{counts[base]}"
    end

    def join_lines(lines)
      return "" if lines.empty?

      text = lines.join("\n")
      text << "\n" unless text.end_with?("\n")
      text
    end
  end
end
