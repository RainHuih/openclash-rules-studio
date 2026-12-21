require_relative "runtime"
require_relative "rule_tester"

module OpenclashRulesStudio
  # Fuzzy search over the entries of every configured rule
  # provider (domain / ipcidr / classical payloads), so the UI can
  # answer "which provider contains something like this?".
  #
  # Provider files are read through RuleTester#provider_entries:
  # the same inline/yaml/text parsing, 16 MiB / 200k-entry caps
  # and realpath symlink safety as RULE-SET evaluation. mrs
  # binary, missing files and unsupported behaviors are skipped
  # (counted in skipped_providers), never guessed at.
  #
  # Ranking tiers, best first:
  #   0 exact (case-insensitive; a domain entry's "+."/"*."/"."
  #     prefix and a classical entry's payload also count as the
  #     entry for this and the tiers below)
  #   1 prefix
  #   2 substring
  #   3 separator-insensitive substring ("example-com" finds
  #     "example.com": both sides reduced to letters/digits)
  #   4 subsequence of the separator-insensitive form
  #   5 edit distance <= 2 on the separator-insensitive form
  # Within a tier: shorter entry first, then alphabetical, then
  # provider name, so ordering is deterministic.
  #
  # Work is bounded: at most MAX_PROVIDERS providers and
  # MAX_SCANNED entries are examined, at most MAX_RESULTS rows
  # are returned, and the edit-distance pass only runs when the
  # cheaper tiers found fewer than MAX_RESULTS rows (tier 5 can
  # never displace a full page of better tiers) over at most
  # MAX_EDIT_CANDIDATES length-compatible candidates.
  # "truncated" is true whenever any cap cut the search or the
  # result list, i.e. more matches may exist than are shown.
  class ProviderSearch
    class InvalidQuery < StandardError; end

    MAX_QUERY_LENGTH = 128
    MAX_RESULTS = 50
    MAX_SCANNED = 200_000
    MAX_PROVIDERS = 256
    MAX_EDIT_CANDIDATES = 20_000
    # Entries longer than this (a giant classical regex line) are
    # not searched; the search reports truncated instead.
    MAX_ENTRY_LENGTH = 4_096
    BEHAVIORS = %w[domain ipcidr classical].freeze
    # Trim the match buffer once it grows past this: rows already
    # worse than the current top MAX_RESULTS can never re-enter.
    MATCH_BUFFER_LIMIT = 1_000

    def initialize(providers, file_root: RuleTester::DEFAULT_FILE_ROOT)
      @providers = unique_providers(providers)
      @file_root = file_root
    end

    # -> {"query" =>, "results" => [{"provider" =>, "entry" =>,
    #      "behavior" =>}, ...], "truncated" => bool,
    #     "scanned" => entries examined,
    #     "skipped_providers" => count}
    def search(raw_query)
      query = self.class.validate_query(raw_query)
      needle = query.downcase
      needle_norm = normalize(needle)

      matches = [] # [sort_key, result]
      seen = {}
      total_matches = 0
      scanned = 0
      skipped = 0
      truncated = @providers.length > MAX_PROVIDERS
      edit_candidates = []
      edit_truncated = false

      @providers.first(MAX_PROVIDERS).each_with_index do |provider, provider_index|
        name = provider["name"].to_s
        behavior = provider["behavior"].to_s.strip.downcase
        unless BEHAVIORS.include?(behavior)
          skipped += 1
          next
        end
        # One tester per provider: its entry cache then dies with
        # the provider instead of retaining every provider file
        # searched (256 x up to 16 MiB) for the whole request.
        loaded = RuleTester.new([], providers: [provider], file_root: @file_root)
                           .provider_entries(name)
        if loaded[:error]
          skipped += 1
          next
        end
        truncated ||= !!loaded[:truncated]

        loaded[:entries].each do |entry|
          if scanned >= MAX_SCANNED
            truncated = true
            break
          end
          scanned += 1
          if entry.length > MAX_ENTRY_LENGTH
            truncated = true
            next
          end
          tier, normalized_forms = analyze(entry, behavior, needle, needle_norm)
          if tier
            key = [name, entry]
            next if seen[key]

            seen[key] = true
            total_matches += 1
            matches << match_row(tier, name, entry, behavior)
            matches = trim_matches(matches) if matches.length >= MATCH_BUFFER_LIMIT
          elsif edit_eligible?(normalized_forms, needle_norm)
            if edit_candidates.length < MAX_EDIT_CANDIDATES
              edit_candidates << [name, entry, behavior, normalized_forms]
            else
              edit_truncated = true
            end
          end
        end

        if scanned >= MAX_SCANNED &&
           provider_index < [@providers.length, MAX_PROVIDERS].min - 1
          truncated = true
          break
        end
      end

      if total_matches < MAX_RESULTS && needle_norm.length >= 4
        truncated ||= edit_truncated
        edit_candidates.each do |name, entry, behavior, normalized_forms|
          key = [name, entry]
          next if seen[key]
          next unless normalized_forms.any? do |form|
            (form.length - needle_norm.length).abs <= 2 &&
              edit_distance_lte2?(needle_norm, form)
          end

          seen[key] = true
          total_matches += 1
          matches << match_row(5, name, entry, behavior)
        end
      end

      {
        "query" => query,
        "results" => trim_matches(matches).map { |_key, result| result },
        "truncated" => truncated || total_matches > MAX_RESULTS,
        "scanned" => scanned,
        "skipped_providers" => skipped
      }
    end

    # Public so the application layer can reject a bad query
    # before touching the draft/live files.
    def self.validate_query(raw_query)
      unless raw_query.is_a?(String)
        raise InvalidQuery, "enter a search query"
      end

      query = raw_query.strip
      raise InvalidQuery, "enter a search query" if query.empty?
      if query.length > MAX_QUERY_LENGTH
        raise InvalidQuery, "search query is too long"
      end
      if query.match?(/[\x00-\x1f\x7f]/)
        raise InvalidQuery, "search query contains control characters"
      end

      query
    end

    private

    # First-seen order, last definition wins -- the same provider
    # RuleTester would load for that name.
    def unique_providers(providers)
      order = []
      by_name = {}
      Array(providers).each do |provider|
        next unless provider.is_a?(Hash)

        name = provider["name"].to_s
        next if name.empty?

        order << name unless by_name.key?(name)
        by_name[name] = provider
      end
      order.map { |name| by_name[name] }
    end

    def match_row(tier, name, entry, behavior)
      [
        [tier, entry.length, entry.downcase, name, entry],
        { "provider" => name, "entry" => entry, "behavior" => behavior }
      ]
    end

    def trim_matches(matches)
      matches.sort_by { |key, _result| key }.first(MAX_RESULTS)
    end

    # [tier_or_nil, normalized_forms]. Normalized forms are
    # computed lazily: only entries the raw tiers miss pay for
    # them, and they are handed back so the edit-distance pass
    # does not recompute them.
    def analyze(entry, behavior, needle, needle_norm)
      forms = match_forms(entry, behavior)
      return [0, []] if forms.any? { |form| form == needle }
      return [1, []] if forms.any? { |form| form.start_with?(needle) }
      return [2, []] if forms.any? { |form| form.include?(needle) }
      return [nil, []] if needle_norm.empty?

      normalized = forms.map { |form| normalize(form) }.reject(&:empty?).uniq
      return [3, normalized] if normalized.any? { |form| form.include?(needle_norm) }
      if needle_norm.length >= 3 &&
         normalized.any? { |form| subsequence?(needle_norm, form) }
        return [4, normalized]
      end

      [nil, normalized]
    end

    # Strings an entry is searched by, downcased: the entry
    # itself, plus the bare domain behind a domain entry's
    # "+."/"*."/"." prefix, plus a classical entry's payload
    # ("DOMAIN-SUFFIX,example.com" is found by "example.com"
    # exactly, not merely as a substring).
    def match_forms(entry, behavior)
      full = entry.downcase
      forms = [full]
      case behavior
      when "domain"
        stripped = full.sub(/\A(?:\+\.|\*\.|\.)/, "")
        forms << stripped unless stripped == full
      when "classical"
        parsed = RuleTester.parse_entry(entry.sub(/\A-\s+/, ""), true, 1, classical: true)
        payload = parsed && parsed.payload
        forms << payload.downcase if payload && !payload.empty?
      end
      forms.uniq
    end

    def normalize(text)
      text.gsub(/[^\p{L}\p{N}]+/, "")
    end

    def subsequence?(needle, haystack)
      index = 0
      haystack.each_char do |char|
        next unless char == needle[index]

        index += 1
        return true if index == needle.length
      end
      false
    end

    def edit_eligible?(normalized_forms, needle_norm)
      needle_norm.length >= 4 &&
        normalized_forms.any? do |form|
          form.length <= MAX_QUERY_LENGTH &&
            (form.length - needle_norm.length).abs <= 2
        end
    end

    # Banded Levenshtein with threshold 2: only cells within two
    # of the diagonal can still reach distance <= 2, and a row
    # whose minimum exceeds 2 abandons the comparison early.
    def edit_distance_lte2?(left, right)
      a = left.chars
      b = right.chars
      return false if (a.length - b.length).abs > 2

      infinity = 3
      previous = Array.new(b.length + 1) { |j| j <= 2 ? j : infinity }
      a.each_with_index do |char_a, i|
        row = i + 1
        current = Array.new(b.length + 1, infinity)
        current[0] = row if row <= 2
        first = [1, row - 2].max
        last = [b.length, row + 2].min
        row_min = current[0]
        (first..last).each do |j|
          cost = char_a == b[j - 1] ? 0 : 1
          current[j] = [
            previous[j] + 1,        # deletion
            current[j - 1] + 1,     # insertion
            previous[j - 1] + cost  # substitution / match
          ].min
          row_min = [row_min, current[j]].min
        end
        return false if row_min > 2

        previous = current
      end
      previous[b.length] <= 2
    end
  end
end
