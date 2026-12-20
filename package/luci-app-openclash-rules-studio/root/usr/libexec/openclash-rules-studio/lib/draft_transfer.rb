require_relative "runtime"
require_relative "redactor"

module OpenclashRulesStudio
  # Export/import shape for a draft, deliberately mirroring the two
  # mechanisms Application already has instead of inventing new ones:
  #
  # * Export redacts exactly like Application#public_draft (the state
  #   response): provider URLs through Redactor.url with
  #   "url_redacted" => true only when something was actually
  #   stripped, provider extra/_raw and unknown entry fields through
  #   the placeholder mechanism (sensitive keys wholesale
  #   "[REDACTED]", other strings through Redactor.text), and known
  #   ordinary fields (rule payload/target/note, filter value,
  #   provider name/path/payload, ...) verbatim -- the same trade-off
  #   public_draft documents: a secret pasted into an ordinary field
  #   is exported as typed, because masking it would destroy the
  #   value on re-import with no restore path. Server-owned fields
  #   (revision, base_digest, timestamps, state, unmanaged layout)
  #   are not exported at all.
  #
  # * Import validation mirrors Application#validate_save_shape caps,
  #   so anything the save path would accept can be imported and
  #   nothing larger/deeper can.
  #
  # Placeholder preservation assumption (inspected, not reimplemented
  # here): normalize KEEPS "[REDACTED]" placeholders and url_redacted
  # flags untouched. When the normalized draft goes through the
  # existing save path, Application#restore_provider_secrets matches
  # each provider to the live file / existing draft by id, then name,
  # restores an untouched redacted URL and extra/_raw secrets
  # field-by-field, and strips placeholders that have no source.
  # Consequence: importing onto the same router (or anywhere the
  # provider id/name still resolves to a secret-bearing source)
  # round-trips secrets without the export ever containing them;
  # importing where no source matches drops the placeholder fields
  # (and a redacted URL) instead of storing "[REDACTED]" as a
  # credential, and the user re-enters those secrets. Import does
  # not redact real secrets a file legitimately carries -- supplying
  # them is the importer's explicit act, and the save path stores
  # them as it would typed input.
  module DraftTransfer
    FORMAT = "openclash-rules-studio/draft"
    VERSION = 1

    PLACEHOLDER = "[REDACTED]"

    # Keep in step with Application's save-shape caps.
    MAX_RULES = 100_000
    MAX_PROVIDERS = 10_000
    MAX_FILTERS = 100_000
    MAX_NODES = 2_000_000
    MAX_STRING_BYTES = 16 * 1024 * 1024
    MAX_TOTAL_STRING_BYTES = 16 * 1024 * 1024
    MAX_DEPTH = 90

    COLLECTION_CAPS = {
      "rules" => MAX_RULES,
      "providers" => MAX_PROVIDERS,
      "fake_ip_filters" => MAX_FILTERS
    }.freeze

    # Same known-key sets Application#public_draft redacts around.
    KNOWN_RULE_KEYS = %w[id enabled type payload target options note].freeze
    KNOWN_FILTER_KEYS = %w[id value leading].freeze
    KNOWN_PROVIDER_KEYS = %w[
      id name type behavior url path interval format proxy payload
      extra _raw url_redacted
    ].freeze

    module_function

    # JSON-safe envelope:
    #   { "format" => FORMAT, "version" => 1,
    #     "draft" => { "rules" => [...], "providers" => [...],
    #                  "fake_ip_filters" => [...] } }
    # Raises ArgumentError (generic message, never echoing input)
    # when the draft is not a Hash of Hash-entry collections within
    # the caps. The input is not mutated.
    def export(draft)
      collections = extract_collections(draft)
      unless collections && collections_shape_valid?(collections) &&
             shape_within_caps?(collections, strict: false)
        raise ArgumentError, "draft is not exportable"
      end

      {
        "format" => FORMAT,
        "version" => VERSION,
        "draft" => {
          "rules" => collections["rules"].map do |rule|
            redact_entry(rule, KNOWN_RULE_KEYS)
          end,
          "providers" => collections["providers"].map do |provider|
            redact_provider(provider)
          end,
          "fake_ip_filters" => collections["fake_ip_filters"].map do |filter|
            redact_entry(filter, KNOWN_FILTER_KEYS)
          end
        }
      }
    end

    # True when obj is an export envelope or a bare draft Hash whose
    # rules/providers/fake_ip_filters (alias: "filters") collections
    # are Arrays of Hashes within the caps. Never raises.
    def import_shape_valid?(obj)
      !normalize(obj).nil?
    end

    # The draft Hash ready for the existing save path:
    #   { "rules" => [...], "providers" => [...],
    #     "fake_ip_filters" => [...] }
    # Missing collections default to [], the "filters" alias is
    # folded into fake_ip_filters, provider extra [] (old Lua JSON
    # round-trip) is healed to {}, keys are stringified, and the
    # result is a deep copy. Placeholders/url_redacted are preserved
    # for save-path secret restore (see module comment). Unknown
    # top-level keys are dropped (forward compatibility) but still
    # counted against the caps. Returns nil for anything malformed
    # or over a cap; never raises.
    def normalize(obj)
      return nil unless obj.is_a?(Hash)

      draft = unwrap(obj)
      return nil unless draft

      collections = extract_collections(draft, require_any: true)
      return nil unless collections
      return nil unless collections_shape_valid?(collections)
      return nil unless shape_within_caps?(obj, strict: true)

      result = {}
      COLLECTION_CAPS.each_key do |key|
        result[key] = collections[key].map { |entry| deep_copy(entry) }
      end
      result["providers"].each do |provider|
        provider["extra"] = {} if provider["extra"] == []
      end
      result
    rescue StandardError
      nil
    end

    # --- shape handling --------------------------------------------

    # Envelope when a format key is present (it must then match, at
    # a supported version, with a Hash draft); otherwise the object
    # itself is a bare draft.
    def unwrap(obj)
      return obj unless key?(obj, "format")

      format = fetch_key(obj, "format")
      version = fetch_key(obj, "version")
      draft = fetch_key(obj, "draft")
      return nil unless format == FORMAT && version == VERSION
      return nil unless draft.is_a?(Hash)

      draft
    end

    # { "rules" => [...], "providers" => [...],
    #   "fake_ip_filters" => [...] } with missing collections as [],
    # or nil when the draft is not a Hash, a present collection is
    # not an Array, or both filter spellings are present (ambiguous
    # which one the author meant). With require_any, a Hash carrying
    # none of the collections is malformed rather than an empty
    # draft, so a typo'd key cannot silently import as "delete
    # everything".
    def extract_collections(draft, require_any: false)
      return nil unless draft.is_a?(Hash)
      if key?(draft, "fake_ip_filters") && key?(draft, "filters")
        return nil
      end

      present = %w[rules providers fake_ip_filters filters].any? do |key|
        key?(draft, key)
      end
      return nil if require_any && !present

      collections = {}
      COLLECTION_CAPS.each_key do |key|
        value = if key == "fake_ip_filters" && !key?(draft, key)
                  fetch_key(draft, "filters")
                else
                  fetch_key(draft, key)
                end
        value = [] if value.nil? && !key?(draft, key) &&
                      !(key == "fake_ip_filters" && key?(draft, "filters"))
        return nil unless value.is_a?(Array)

        collections[key] = value
      end
      collections
    end

    def collections_shape_valid?(collections)
      COLLECTION_CAPS.all? do |key, cap|
        entries = collections[key]
        entries.length <= cap &&
          entries.all? { |entry| entry.is_a?(Hash) } &&
          (key != "providers" || entries.all? { |p| provider_shape_valid?(p) })
      end
    end

    # Mirrors validate_save_shape: extra is an object (or the healed
    # []), payload is an array, when present and non-nil.
    def provider_shape_valid?(provider)
      if key?(provider, "extra")
        extra = fetch_key(provider, "extra")
        return false unless extra.nil? || extra.is_a?(Hash) || extra == []
      end
      if key?(provider, "payload")
        payload = fetch_key(provider, "payload")
        return false unless payload.nil? || payload.is_a?(Array)
      end
      true
    end

    # Iterative whole-value scan (depth, node count, per-string and
    # total string bytes, duplicate keys after stringification) so
    # the scan itself survives the nesting it rejects. Strict mode
    # (import) additionally requires JSON-shaped values: String or
    # Symbol keys, valid-UTF-8 strings, finite numbers. Export mode
    # tolerates what public_draft tolerates (non-finite floats and
    # odd scalars are sanitised on the way out).
    def shape_within_caps?(value, strict:)
      nodes = 0
      string_bytes = 0
      stack = [[value, 1]]
      until stack.empty?
        item, depth = stack.pop
        nodes += 1
        return false if nodes > MAX_NODES
        return false if depth > MAX_DEPTH

        case item
        when Hash
          seen = {}
          item.each do |key, child|
            return false if strict && !key.is_a?(String) && !key.is_a?(Symbol)
            return false if strict && key.is_a?(String) && !key.valid_encoding?

            name = key.to_s
            return false if seen[name]

            seen[name] = true
            return false if name.bytesize > MAX_STRING_BYTES

            string_bytes += name.bytesize
            stack << [child, depth + 1]
          end
        when Array
          item.each { |child| stack << [child, depth + 1] }
        when String
          return false if strict && !item.valid_encoding?
          return false if item.bytesize > MAX_STRING_BYTES

          string_bytes += item.bytesize
        when Float
          return false if strict && !item.finite?
        when Integer, true, false, nil
          nil
        when Symbol
          return false if item.to_s.bytesize > MAX_STRING_BYTES

          string_bytes += item.to_s.bytesize
        else
          return false if strict
        end
        return false if string_bytes > MAX_TOTAL_STRING_BYTES
      end
      true
    end

    # --- export redaction (mirrors Application#public_draft) -------

    def redact_provider(provider)
      result = {}
      provider.each do |key, value|
        result[key.to_s] = sanitize(value)
      end
      if result.key?("url") && !result["url"].nil? &&
         !result["url"].to_s.empty?
        original_url = result["url"].to_s
        result["url"] = Redactor.url(original_url)
        if Redactor.url_redacted?(original_url)
          result["url_redacted"] = true
        else
          result.delete("url_redacted")
        end
      else
        result.delete("url_redacted")
      end
      result["extra"] = redact_value(result["extra"]) if result.key?("extra")
      result["_raw"] = redact_value(result["_raw"]) if result.key?("_raw")
      redact_unknown_keys(result, KNOWN_PROVIDER_KEYS)
      result
    end

    def redact_entry(entry, known_keys)
      result = {}
      entry.each do |key, value|
        result[key.to_s] = sanitize(value)
      end
      redact_unknown_keys(result, known_keys)
      result
    end

    def redact_unknown_keys(hash, known_keys)
      hash.each_key do |key|
        hash[key] = redact_value(hash[key], key) unless known_keys.include?(key)
      end
    end

    # Same contract as Application#redact_value: a sensitive key's
    # value is replaced wholesale, other strings pass Redactor.text.
    def redact_value(value, key = nil)
      if key && Redactor.sensitive_key?(key) && !value.nil? && value != ""
        return PLACEHOLDER
      end

      case value
      when Hash
        value.each_with_object({}) do |(field, item), result|
          result[field] = redact_value(item, field)
        end
      when Array
        value.map { |item| redact_value(item, key) }
      when String
        Redactor.text(value)
      else
        value
      end
    end

    # JSON-safe deep copy: string keys, symbols stringified,
    # non-finite floats in YAML spelling (as sanitize_json_value),
    # strings scrubbed to valid UTF-8, other scalars stringified.
    # Depth is already capped by shape_within_caps?.
    def sanitize(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[key.to_s] = sanitize(item)
        end
      when Array
        value.map { |item| sanitize(item) }
      when String
        value.dup.force_encoding(Encoding::UTF_8).scrub
      when Symbol
        value.to_s
      when Float
        if value.finite?
          value
        elsif value.nan?
          ".nan"
        else
          value.positive? ? ".inf" : "-.inf"
        end
      when Integer, true, false, nil
        value
      else
        value.to_s.dup.force_encoding(Encoding::UTF_8).scrub
      end
    end

    # Import deep copy. Input already passed the strict scan, so
    # only key/symbol stringification remains.
    def deep_copy(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[key.to_s] = deep_copy(item)
        end
      when Array
        value.map { |item| deep_copy(item) }
      when Symbol
        value.to_s
      when String
        value.dup
      else
        value
      end
    end

    def key?(hash, key)
      hash.key?(key) || hash.key?(key.to_sym)
    end

    def fetch_key(hash, key)
      return hash[key] if hash.key?(key)

      hash[key.to_sym]
    end
  end
end
