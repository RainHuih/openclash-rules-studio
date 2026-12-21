require_relative "runtime"
require_relative "redactor"
require_relative "rule_tester"

module OpenclashRulesStudio
  # Fuzzy search over the entries of every configured rule
  # provider (domain / ipcidr / classical payloads), so the UI can
  # answer "which provider contains something like this?".
  #
  # Provider files are read through RuleTester#provider_entries
  # in strict mode: the same inline/yaml/text parsing, 16 MiB /
  # 200k-entry caps and realpath symlink safety as RULE-SET
  # evaluation, plus the shared ProviderPath whitelist on
  # type/format/configured path -- search returns entry text, so
  # it must never read a file outside rule_provider/ or
  # proxy_provider/ (a crafted draft pointing at the main
  # config would otherwise be fuzzy-searched back out). mrs
  # binary, missing files, non-whitelisted providers and
  # unsupported behaviors are skipped (counted in
  # skipped_providers), never guessed at. Returned provider
  # names and entries pass through Redactor.text, so a
  # credential-shaped entry that does live in a provider file
  # is masked in the response.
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
  # MAX_EDIT_CANDIDATES length-compatible candidates. Across
  # providers, one search reads at most MAX_TOTAL_BYTES in total
  # (file bytes and inline payload bytes charge the same budget,
  # mirroring ProviderHealth) and runs at most
  # MAX_SEARCH_SECONDS on a monotonic clock: the per-provider
  # 16 MiB cap alone would let 256 providers multiply into
  # gigabytes of reads and minutes of parsing on the router.
  # "truncated" is true whenever any cap -- scanned, results,
  # byte budget or deadline -- cut the search or the result
  # list, i.e. more matches may exist than are shown, and
  # providers the budget/deadline never reached count as
  # skipped.
  class ProviderSearch
    class InvalidQuery < StandardError; end

    MAX_QUERY_LENGTH = 128
    MAX_RESULTS = 50
    MAX_SCANNED = 200_000
    MAX_PROVIDERS = 256
    MAX_EDIT_CANDIDATES = 20_000
    # Total bytes read across every provider in one search
    # (same budget ProviderHealth uses for its report).
    MAX_TOTAL_BYTES = 32 * 1024 * 1024
    # Monotonic wall budget for one search, loading included.
    # A single provider parse cannot be interrupted mid-file,
    # which is what the byte budget bounds; the deadline stops
    # the search from starting (or continuing) work past it.
    MAX_SEARCH_SECONDS = 5.0
    # Entries longer than this (a giant classical regex line) are
    # not searched; the search reports truncated instead.
    MAX_ENTRY_LENGTH = 4_096
    BEHAVIORS = %w[domain ipcidr classical].freeze
    # Trim the match buffer once it grows past this: rows already
    # worse than the current top MAX_RESULTS can never re-enter.
    MATCH_BUFFER_LIMIT = 1_000

    # max_total_bytes / max_seconds / clock are injectable so
    # tests can exercise the budget and deadline without writing
    # tens of megabytes or sleeping; production uses defaults.
    def initialize(providers, file_root: RuleTester::DEFAULT_FILE_ROOT,
                   max_total_bytes: MAX_TOTAL_BYTES,
                   max_seconds: MAX_SEARCH_SECONDS, clock: nil)
      @providers = unique_providers(providers)
      @file_root = file_root
      @max_total_bytes = [max_total_bytes.to_i, 0].max
      @max_seconds = max_seconds.nil? ? nil : [max_seconds.to_f, 0.0].max
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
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
      deadline = @max_seconds.nil? ? nil : @clock.call + @max_seconds
      remaining_bytes = @max_total_bytes
      capped_providers = @providers.first(MAX_PROVIDERS)

      capped_providers.each_with_index do |provider, provider_index|
        # Budget/deadline gate before starting another provider:
        # whatever was not reached is skipped, and the search is
        # truncated -- more matches may exist in it.
        if remaining_bytes <= 0 || deadline_exceeded?(deadline)
          truncated = true
          skipped += capped_providers.length - provider_index
          break
        end

        name = provider["name"].to_s
        behavior = provider["behavior"].to_s.strip.downcase
        unless BEHAVIORS.include?(behavior)
          skipped += 1
          next
        end
        # One tester per provider: its entry cache then dies with
        # the provider instead of retaining every provider file
        # searched (256 x up to 16 MiB) for the whole request.
        # Strict mode + the remaining byte budget: a file bigger
        # than the budget is refused unread (truncated, skipped)
        # and the search moves on to smaller providers.
        loaded = RuleTester.new([], providers: [provider], file_root: @file_root)
                           .provider_entries(name, strict: true,
                                                   max_bytes: remaining_bytes)
        if loaded[:error]
          skipped += 1
          truncated ||= !!loaded[:truncated]
          # A file that was read and then rejected (bad YAML,
          # invalid UTF-8, no payload list) still cost its bytes:
          # charge them, or 256 bad 16 MiB files read for free
          # against the total budget. Unread refusals report 0.
          remaining_bytes -= loaded[:bytes].to_i
          next
        end
        remaining_bytes -= loaded[:bytes].to_i
        truncated ||= !!loaded[:truncated]

        stop = false
        loaded[:entries].each do |entry|
          if scanned >= MAX_SCANNED
            truncated = true
            stop = true
            break
          end
          # Periodic deadline check: clock reads per entry would
          # tax the common case, every 1024 entries is ample
          # granularity against a seconds-scale budget.
          if (scanned % 1_024).zero? && scanned.positive? &&
             deadline_exceeded?(deadline)
            truncated = true
            stop = true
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

        if stop
          # Providers after this one were never reached.
          skipped += capped_providers.length - provider_index - 1
          break
        end
      end

      if total_matches < MAX_RESULTS && needle_norm.length >= 4
        truncated ||= edit_truncated
        edit_candidates.each_with_index do |(name, entry, behavior, normalized_forms), index|
          if (index % 1_024).zero? && deadline_exceeded?(deadline)
            truncated = true
            break
          end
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
        # Redact only the rows actually returned (at most
        # MAX_RESULTS), not every match examined on the way.
        "results" => trim_matches(matches).map do |_key, result|
          result.merge(
            "provider" => Redactor.text(result["provider"]),
            "entry" => Redactor.text(result["entry"])
          )
        end,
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

    def deadline_exceeded?(deadline)
      !deadline.nil? && @clock.call >= deadline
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
