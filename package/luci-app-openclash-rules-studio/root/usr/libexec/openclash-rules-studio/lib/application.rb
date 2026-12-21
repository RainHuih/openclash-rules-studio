require_relative "runtime"
require_relative "apply_manager"
require_relative "backup_history"
require_relative "candidate_builder"
require_relative "diff_builder"
require_relative "draft_store"
require_relative "draft_transfer"
require_relative "file_editor"
require_relative "library_catalog"
require_relative "mihomo_client"
require_relative "provider_health"
require_relative "provider_search"
require_relative "provider_tester"
require_relative "rule_stats"
require_relative "rule_tester"
require_relative "self_updater"
require_relative "shadow_rules"
require_relative "redactor"
require_relative "validator"
require_relative "version"

module OpenclashRulesStudio
  class Application
    RULES_PATH = "/etc/openclash/custom/openclash_custom_rules.list"
    FILTERS_PATH = "/etc/openclash/custom/openclash_custom_fake_filter.list"
    STATE_DIR = "/etc/openclash/rules-studio"
    BACKUP_DIR = "/etc/openclash/backup"
    STATUS_PATH = File.join(STATE_DIR, "apply-status.json")
    LOCK_PATH = File.join(STATE_DIR, "apply.lock")
    CORE_PATH = "/etc/openclash/core/clash_meta"
    INIT_PATH = "/etc/init.d/openclash"
    CORE_SAFE_PATHS = "/usr/share/openclash/ui:/etc/ssl"
    RUNTIME_CONFIG_PATH = "/etc/openclash/config.yaml"
    CANDIDATE_DIR = File.join(STATE_DIR, "candidates")
    LIBRARY_CACHE_PATH = File.join(STATE_DIR, "library-catalog.json")

    # Save-shape caps: the draft is stored as JSON and echoed in
    # state, so bound its collections, total nodes/string bytes,
    # and nesting (JSON generation refuses depth past 100; the
    # state wrapper adds levels of its own) before anything is
    # copied, restored or written.
    MAX_DRAFT_RULES = 100_000
    MAX_DRAFT_PROVIDERS = 10_000
    MAX_DRAFT_FILTERS = 100_000
    MAX_DRAFT_NODES = 2_000_000
    MAX_DRAFT_STRING_BYTES = 16 * 1024 * 1024
    MAX_DRAFT_DEPTH = 90

    # Response/work caps for the decorative per-tab endpoints.
    # ProviderHealth reads up to 16 MiB per provider file and
    # RuleStats aggregates every controller connection, so the
    # number of providers scanned / stat rows returned is bounded
    # here (the aggregation itself lives in rule_stats.rb /
    # provider_health.rb). Rows are sorted by hit count, so the
    # cap keeps the rules the badges actually need.
    MAX_PROVIDER_HEALTH_PROVIDERS = 256
    MAX_RULE_STATS_ROWS = 1_000

    # Validator error codes that block a backup restore: static
    # checks only (SSRF-private provider/health-check URLs,
    # provider path escape, duplicate/unsafe provider names).
    # Group existence and ordinary draft findings do not block
    # restoring a pair that was live before.
    BACKUP_STATIC_CODES = %w[
      private_url invalid_url invalid_provider_path
      invalid_provider_name duplicate_provider
    ].freeze

    def initialize
      @editor = FileEditor.new(RULES_PATH, FILTERS_PATH)
      @draft_store = DraftStore.new(STATE_DIR)
      @validator = Validator.new
      @provider_tester = ProviderTester.new
      @diff_builder = DiffBuilder.new
      @library_catalog = LibraryCatalog.new(cache_path: LIBRARY_CACHE_PATH)
      @mihomo = MihomoClient.new
    end

    def state
      snapshot = @editor.load
      draft = @draft_store.read
      data = draft || snapshot.to_draft
      {
        "digest" => snapshot.digest,
        "has_draft" => !draft.nil?,
        "draft" => public_draft(data),
        "groups" => @mihomo.groups,
        # For the Rules shadow badges. Enriched with rule ids so the
        # frontend can keep a badge on its rule across reorders; the
        # analysis itself is refreshed on every state load.
        "shadow_warnings" => shadow_warnings_for(data["rules"], data)
      }
    end

    def about
      groups, known = @mihomo.groups_result
      {
        "version" => VERSION,
        "repository" => REPOSITORY,
        "ruby_version" => RUBY_VERSION,
        "controller_reachable" => known,
        "policy_groups" => groups.length,
        "core_present" => File.executable?(CORE_PATH),
        "paths" => {
          "rules" => RULES_PATH,
          "fake_ip_filters" => FILTERS_PATH,
          "runtime_config" => runtime_config_path,
          "state_dir" => STATE_DIR,
          "backup_dir" => BACKUP_DIR
        }
      }
    end

    # Release-notes body cap for check_update: enough for a full
    # bilingual changelog, bounded so the About tab never renders
    # an unbounded payload. The frontend escapes the text; the
    # backend only caps it and strips control characters.
    MAX_RELEASE_NOTES_CHARS = 8_000

    # Release JSON body cap, identical on the direct Net::HTTP
    # route and the proxy curl route (--max-filesize): a latest
    # release payload is tens of KiB, so 1 MiB is generous, and
    # neither route may buffer an unbounded body on the router.
    MAX_RELEASE_JSON_BYTES = 1024 * 1024
    # Total monotonic budget for the whole check-update fetch:
    # direct route and proxy fallback share one deadline, so a
    # slow direct trickle cannot spend 10s and then hand the
    # proxy route a fresh 10s. The per-read timeout alone does
    # not bound a trickle that keeps resetting it (body chunks
    # re-shrink it; the header drip needs the worker-thread
    # deadline in direct_release_fetch).
    MAX_RELEASE_FETCH_SECONDS = 10.0

    # Direct release fetch exceeded the body cap or the total
    # deadline; treated like a transport failure (proxy retry).
    class ReleaseFetchLimit < StandardError; end

    # Latest GitHub release for this repository. The repo is private, so
    # an unauthenticated check normally returns 404; report that as
    # "unavailable" instead of failing, and start working automatically
    # if the repo ever becomes public.
    def check_update
      code, body = fetch_latest_release_json
      unless code == 200
        return {
          "status" => "unavailable",
          "current" => VERSION,
          "notes" => "",
          "notes_truncated" => false,
          "message" => "GitHub returned #{code}; the repository may be private or the router offline"
        }
      end

      release = JSON.parse(body)
      release = {} unless release.is_a?(Hash)
      tag = release["tag_name"].to_s
      notes, notes_truncated = release_notes(release)
      {
        "status" => OpenclashRulesStudio.update_available?(tag) ? "update_available" : "up_to_date",
        "current" => VERSION,
        "latest" => tag.sub(/\Av/, ""),
        "release_url" => release_url(release),
        "published_at" => release["published_at"],
        "assets" => Array(release["assets"])
                    .select { |asset| asset.is_a?(Hash) }
                    .map { |asset| asset["name"] },
        "notes" => notes,
        "notes_truncated" => notes_truncated
      }
    rescue StandardError => error
      {
        "status" => "unavailable",
        "current" => VERSION,
        "notes" => "",
        "notes_truncated" => false,
        "message" => "update check failed: #{error.class.name}: #{error.message}"
      }
    end

    # [notes, truncated] from the release body. The body only ever
    # comes from fetch_latest_release_json, whose URL is built
    # from the hardcoded REPOSITORY -- the client supplies no
    # repo/version/URL, so notes cannot be pointed elsewhere.
    def release_notes(release)
      body = release["body"]
      return ["", false] unless body.is_a?(String)

      cleaned = body.gsub(/\r\n?/, "\n")
                    .gsub(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, "")
      return [cleaned, false] if cleaned.length <= MAX_RELEASE_NOTES_CHARS

      [cleaned[0, MAX_RELEASE_NOTES_CHARS], true]
    end

    # Only link to this repository's own release pages, even
    # though the payload already came from its hardcoded API URL.
    def release_url(release)
      url = release["html_url"].to_s
      prefix = "https://github.com/#{REPOSITORY}/releases/"
      url.start_with?(prefix) ? url : nil
    end

    # Direct first (api.github.com is usually routed fine); only a
    # transport failure (no HTTP response at all) retries through
    # the discovered local Mihomo proxy, mirroring SelfUpdater's
    # download routes in reverse. Returns [http_code, body].
    def fetch_latest_release_json
      deadline = monotonic_now + MAX_RELEASE_FETCH_SECONDS
      code, body = direct_release_fetch(deadline)
      return [code, body] unless code.zero?

      proxy_latest_release_json(deadline) || [0, ""]
    rescue StandardError
      proxy_latest_release_json(deadline) || raise
    end

    # Direct release fetch under the shared monotonic deadline.
    #
    # The body is streamed under the same 1 MiB cap the proxy
    # route enforces with curl --max-filesize: response.body
    # would buffer an unbounded payload. read_timeout is
    # re-shrunk to the remaining deadline after every body
    # chunk (real Net::HTTP propagates the setter to its
    # socket), because a chunk arriving just before the
    # deadline would otherwise arm the next read with a fresh
    # full timeout.
    #
    # That still does not bound the response HEADERS on real
    # Net::HTTP: status/headers are read inside http.request,
    # before the block runs, and its readuntil re-arms the
    # full read_timeout for every byte, so a header drip of
    # one byte per fraction of the timeout stretches the
    # fetch unboundedly (measured: 0.3s/byte against a 0.5s
    # read_timeout took 11.7s). No per-read timeout can fix
    # that, so the real-Net::HTTP fetch runs in a worker
    # thread joined only until the deadline; on expiry the
    # socket is finished from this thread (waking the blocked
    # read at once -- max_retries: 0 stops Net::HTTP from
    # silently retrying the idempotent GET on a fresh
    # connection and stretching past the deadline again),
    # with Thread#kill as the backstop for a worker stuck
    # somewhere finish cannot reach (connect/DNS). Both
    # cleanup joins are bounded, so the caller returns at
    # the deadline plus at most that bounded cleanup, and
    # the worker/socket do not leak on the drip path.
    #
    # On the trimmed router the Net::HTTP shim downloads via
    # curl, whose --max-time (the remaining deadline, handed
    # over through read_timeout) already bounds the whole
    # transfer including headers, and the body cap is handed
    # to it (max_body_bytes, feature-detected -- real
    # Net::HTTP::Get has no such writer) to abort instead of
    # filling its tempfile. Killing a worker thread there
    # would orphan the curl child, so the shim path stays
    # inline exactly as before.
    #
    # host/port/use_ssl/path are parameters only so tests can
    # point the real-Net::HTTP path at a local slow-drip
    # server with a scaled-down deadline; production callers
    # use the defaults (the hardcoded repository).
    def direct_release_fetch(deadline, host: "api.github.com", port: 443,
                             use_ssl: true,
                             path: "/repos/#{REPOSITORY}/releases/latest")
      remaining = deadline - monotonic_now
      raise ReleaseFetchLimit, "release fetch deadline exceeded" if remaining <= 0

      # Path-string request: the trimmed-router Net::HTTP compat shim
      # only accepts a path, not a URI object.
      request = Net::HTTP::Get.new(path)
      request["Accept"] = "application/vnd.github+json"
      request["User-Agent"] = "openclash-rules-studio/#{VERSION}"
      if request.respond_to?(:max_body_bytes=)
        request.max_body_bytes = MAX_RELEASE_JSON_BYTES
        return perform_direct_release_fetch(
          deadline, remaining, host, port, use_ssl, request, shim: true
        )
      end

      http = nil
      # The worker never raises: Thread#join re-raises an
      # unprocessed worker exception, which would mask the
      # deadline error below with the IOError the socket
      # finish provokes. The outcome is handed back through
      # the box and re-raised here instead, preserving the
      # proxy-fallback rescue in fetch_latest_release_json.
      outcome = nil
      worker = Thread.new do
        Thread.current.report_on_exception = false
        begin
          outcome = [:ok, perform_direct_release_fetch(
            deadline, remaining, host, port, use_ssl, request, shim: false
          ) { |started_http| http = started_http }]
        rescue Exception => error # re-raised in the caller below
          outcome = [:error, error]
        end
      end
      if worker.join(remaining)
        status, payload = outcome
        raise payload if status == :error

        return payload
      end

      close_release_http(http)
      unless worker.join(0.5)
        worker.kill
        worker.join(0.5)
      end
      raise ReleaseFetchLimit, "release fetch deadline exceeded"
    end

    def perform_direct_release_fetch(deadline, remaining, host, port,
                                     use_ssl, request, shim:)
      code = 0
      # Binary while streaming (chunks arrive as bytes); the
      # completed JSON text is re-tagged UTF-8 on return.
      body = +"".b
      options = {
        use_ssl: use_ssl,
        open_timeout: [5.0, remaining].min,
        read_timeout: remaining
      }
      # The shim's Net::HTTP.start takes only the three options
      # above; max_retries is real-Net::HTTP only (see the
      # header-drip note in direct_release_fetch).
      options[:max_retries] = 0 unless shim
      Net::HTTP.start(host, port, **options) do |http|
        yield http if block_given?
        shrink_read_timeout(http, deadline)
        http.request(request) do |response|
          code = response.code.to_i
          response.read_body do |chunk|
            body << chunk
            if body.bytesize > MAX_RELEASE_JSON_BYTES
              raise ReleaseFetchLimit, "release response exceeds the size limit"
            end
            shrink_read_timeout(http, deadline)
          end
        end
      end
      [code, body.force_encoding(Encoding::UTF_8)]
    end

    # Finish the worker's connection from the deadline thread:
    # closing the socket wakes its blocked header/body read
    # immediately instead of waiting out read_timeout. A
    # worker that already finished (or a test double without
    # started?) is a no-op.
    def close_release_http(http)
      http.finish if http && http.respond_to?(:started?) && http.started?
    rescue StandardError
      nil
    end

    # Arm the next socket read with only the time left until
    # the shared deadline; past it, fail as a transport error
    # (the proxy fallback then sees the same expired deadline
    # and does not start).
    def shrink_read_timeout(http, deadline)
      remaining = deadline - monotonic_now
      raise ReleaseFetchLimit, "release fetch deadline exceeded" if remaining <= 0

      http.read_timeout = remaining if http.respond_to?(:read_timeout=)
      remaining
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rescue StandardError
      Time.now.to_f
    end

    # Proxy fallback under the SAME deadline as the direct
    # route (combined budget): curl gets only the remaining
    # time as --max-time (connect capped inside it), and the
    # command_capture kill timer is the remaining time too --
    # no fresh 10s + slack after a slow direct attempt. An
    # already-expired deadline does not start curl at all.
    def proxy_latest_release_json(deadline = nil)
      deadline ||= monotonic_now + MAX_RELEASE_FETCH_SECONDS
      return nil if deadline - monotonic_now <= 0

      scheme, port = ControllerConfig.proxy_candidates(
        config_paths: @mihomo.config_paths
      ).first
      return nil unless scheme && port

      # Re-measure after candidate discovery: whatever it cost
      # comes out of the same budget.
      remaining = deadline - monotonic_now
      return nil if remaining <= 0

      result = Runtime.command_capture(
        "curl", "--silent", "--show-error",
        "--connect-timeout", format("%.3f", [5.0, remaining].min),
        "--max-time", format("%.3f", remaining),
        "--proxy", "#{scheme}://127.0.0.1:#{port}",
        "--proto", "=https",
        "--max-filesize", MAX_RELEASE_JSON_BYTES.to_s,
        "--header", "Accept: application/vnd.github+json",
        "--header", "User-Agent: openclash-rules-studio/#{VERSION}",
        "--write-out", "\n%{http_code}",
        "https://api.github.com/repos/#{REPOSITORY}/releases/latest",
        timeout: remaining
      )
      return nil unless result.status.success?

      body, _sep, code = result.output.rpartition("\n")
      code.to_i.zero? ? nil : [code.to_i, body]
    rescue StandardError
      nil
    end

    # One-click self-update. Takes no client input: SelfUpdater
    # re-derives the latest release from the hardcoded repository.
    def self_update
      SelfUpdater.new(
        lock_path: File.join(STATE_DIR, "self-update.lock")
      ).update
    end

    def save_draft(payload)
      validate_save_shape(payload)
      # Under the apply lock (shared with apply): a save that raced
      # apply prepare is either refused while the apply runs or
      # completes before it, in which case apply_locked re-checks
      # the draft revision and aborts instead of writing the old
      # previewed draft. (Check-then-save unlocked bypassed the
      # preview revision.)
      manager.with_draft_edit_lock { save_draft_locked(payload) }
    end

    # strict_secrets / replace_stale are the import path's
    # stricter contract (see draft_import): placeholder restore
    # bound to identity + unchanged redacted URL, and a stale
    # existing draft replaced in place -- kept as a secret
    # source and bound by its revision -- instead of discarded.
    def save_draft_locked(payload, strict_secrets: false, replace_stale: false)
      snapshot = @editor.load
      # The client must state which file digest it edited; if the files
      # changed underneath it, refuse instead of silently rebasing the
      # draft over the external edit.
      client_digest = payload["base_digest"].to_s
      if client_digest.empty? || client_digest != snapshot.digest
        raise Conflict.new("stale_draft", "source files changed after the draft was loaded")
      end
      existing = @draft_store.read
      if existing && existing["base_digest"].to_s != snapshot.digest &&
         !replace_stale
        raise Conflict.new("stale_draft", "source files changed after the draft was created")
      end

      incoming = payload.fetch("draft")
      heal_empty_mappings(incoming)
      # Secrets may live in the live file or in the existing draft (a newly
      # added provider, or a stale draft being replaced by an
      # import); the draft copy is newer and wins.
      sources = snapshot.providers + Array(existing && existing["providers"])
      restored = restore_provider_secrets(incoming, sources,
                                          strict: strict_secrets)
      # Unmanaged layout is server-owned: never trust the client's copy.
      restored["unmanaged"] = JSON.parse(JSON.generate(snapshot.unmanaged))
      saved = @draft_store.save(
        restored,
        snapshot.digest,
        payload["revision"]
      )
      public_draft(saved)
    end

    # Drafts saved through the old Lua JSON round-trip carry provider
    # extra as [] instead of {}; heal on save so they validate again.
    def heal_empty_mappings(draft)
      Array(draft["providers"]).each do |provider|
        next unless provider.is_a?(Hash)

        provider["extra"] = {} if provider["extra"] == []
      end
    end

    # Shape/size gate for save-draft, run before any file access or
    # JSON copying: a non-object draft, non-array collections,
    # non-object entries, non-finite numbers (JSON 1e999 parses to
    # Infinity, which JSON generation then refuses), or nesting
    # past the JSON limit used to surface as an opaque core_failed
    # crash -- or worse, a stored draft the state page could not
    # serialise. All of those are structured conflicts now.
    def validate_save_shape(payload)
      unless payload.is_a?(Hash) && payload["draft"].is_a?(Hash)
        raise Conflict.new("invalid_draft_shape", "draft must be an object")
      end

      draft = payload["draft"]
      {
        "rules" => MAX_DRAFT_RULES,
        "providers" => MAX_DRAFT_PROVIDERS,
        "fake_ip_filters" => MAX_DRAFT_FILTERS
      }.each do |key, cap|
        next unless draft.key?(key)

        entries = draft[key]
        unless entries.is_a?(Array) &&
               entries.all? { |entry| entry.is_a?(Hash) }
          raise Conflict.new(
            "invalid_draft_shape", "draft #{key} must be an array of objects"
          )
        end
        if entries.length > cap
          raise Conflict.new("draft_too_large", "draft #{key} exceeds the size limit")
        end
      end
      Array(draft["providers"]).each do |provider|
        if provider.key?("extra") && !provider["extra"].nil? &&
           !provider["extra"].is_a?(Hash) && provider["extra"] != []
          raise Conflict.new(
            "invalid_draft_shape", "provider extra must be an object"
          )
        end
        if provider.key?("payload") && !provider["payload"].nil? &&
           !provider["payload"].is_a?(Array)
          raise Conflict.new(
            "invalid_draft_shape", "provider payload must be an array"
          )
        end
        validate_provider_save_fields(provider)
      end
      # Duplicate rule ids make UI edit/delete/shadow addressing
      # hit several rules at once; reject on save (import rejects
      # in DraftTransfer.normalize). Missing/empty ids are not
      # duplicates of each other.
      seen_rule_ids = {}
      Array(draft["rules"]).each do |rule|
        rule_id = rule["id"].to_s
        next if rule_id.empty?

        if seen_rule_ids[rule_id]
          raise Conflict.new("duplicate_rule_id", "rule id is duplicated")
        end

        seen_rule_ids[rule_id] = true
      end
      scan_draft_value(draft)
    end

    # Provider type/format/path gate at save time, using the
    # shared ProviderPath whitelist (same rules the validator
    # applies before apply and the provider-search loader
    # enforces before reading). Rejecting here means a crafted
    # draft cannot even store a provider pointing outside
    # rule_provider/proxy_provider/ for a later search to read,
    # and an unknown type cannot ride along to be treated as a
    # file provider. Present-but-invalid is rejected; absent or
    # empty stays saveable (format defaults to yaml, an absent
    # path uses the default probe, and a type-less live provider
    # must remain editable -- the validator still blocks apply).
    # _raw providers are preserved verbatim from a non-mapping
    # live entry and carry no fields to judge; apply is blocked
    # for them by the validator. The exemption holds only when
    # NO known provider field is present: rendering ignores _raw
    # whenever known fields exist, so a crafted hybrid
    # ({_raw: nil, behavior: classical, format: text,
    # path: ./config.yaml}) is a real provider pointing at the
    # main config and must pass the same type/format/path gate
    # as any other -- otherwise RULE-SET evaluation would read
    # config lines back out through provider_entry.
    def validate_provider_save_fields(provider)
      if provider.key?("_raw") &&
         FileEditor::PROVIDER_KEYS.none? { |key| provider.key?(key) }
        return
      end

      type = provider["type"]
      if !type.nil? && !ProviderPath.valid_type?(type)
        raise Conflict.new(
          "invalid_provider_type", "unsupported provider type"
        )
      end
      format = provider["format"]
      if !format.nil? && !format.to_s.strip.empty? &&
         !ProviderPath.valid_format?(format)
        raise Conflict.new(
          "invalid_format", "unsupported provider format"
        )
      end
      path = provider["path"]
      return if path.nil? || (path.is_a?(String) && path.empty?)
      return if ProviderPath.allowed?(path)

      raise Conflict.new(
        "invalid_provider_path",
        "provider path must be a fixed OpenClash provider path"
      )
    end

    # Iterative whole-draft scan: depth, node count, string bytes,
    # non-finite numbers. Iterative so the scan itself survives the
    # nesting it rejects.
    def scan_draft_value(draft)
      nodes = 0
      string_bytes = 0
      stack = [[draft, 1]]
      until stack.empty?
        value, depth = stack.pop
        nodes += 1
        if nodes > MAX_DRAFT_NODES
          raise Conflict.new("draft_too_large", "draft exceeds the size limit")
        end
        if depth > MAX_DRAFT_DEPTH
          raise Conflict.new("invalid_draft_shape", "draft nesting is too deep")
        end

        case value
        when Hash
          value.each do |key, item|
            string_bytes += key.to_s.bytesize
            stack << [item, depth + 1]
          end
        when Array
          value.each { |item| stack << [item, depth + 1] }
        when String
          string_bytes += value.bytesize
        when Float
          unless value.finite?
            raise Conflict.new(
              "invalid_draft_shape", "draft contains a non-finite number"
            )
          end
        end
        if string_bytes > MAX_DRAFT_STRING_BYTES
          raise Conflict.new("draft_too_large", "draft exceeds the size limit")
        end
      end
    end

    # Replace non-finite floats with their YAML spelling so JSON
    # copying/generation of a draft can never raise on them (a
    # stored draft written before the save gate, or a provider
    # object carrying JSON 1e999). Depth is bounded by the JSON
    # parser / save gate / editor caps on every path that reaches
    # here, so plain recursion is safe.
    def sanitize_json_value(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[key] = sanitize_json_value(item)
        end
      when Array
        value.map { |item| sanitize_json_value(item) }
      when Float
        if value.finite?
          value
        elsif value.nan?
          ".nan"
        else
          value.positive? ? ".inf" : "-.inf"
        end
      else
        value
      end
    end

    def discard_draft(payload)
      manager.with_draft_edit_lock do
        unless payload.key?("revision")
          raise Conflict.new("draft_revision", "draft revision is required")
        end

        @draft_store.discard(payload["revision"])
        { "discarded" => true }
      end
    end

    def validate(_payload)
      draft = require_draft
      groups, known = @mihomo.groups_result
      findings = @validator.validate(
        draft,
        groups.map { |group| group["name"] },
        groups_known: known
      )
      # Shadowed rules are warnings, never blocking: the apply modal
      # lists them with the other findings and Confirm stays enabled.
      findings += shadow_findings(draft["rules"], draft)
      {
        "findings" => findings,
        "valid" => findings.none? { |finding| finding["level"] == "error" }
      }
    end

    def preview(_payload)
      draft = require_draft
      @draft_store.check_base(@editor.load.digest)
      # Before is the live file verbatim, not a re-render: the live file
      # may contain entries the draft just removed precisely because
      # they are invalid (e.g. a fake-ip filter with a space), and
      # re-rendering it would raise instead of showing the diff.
      snapshot = @editor.load
      before = if snapshot.respond_to?(:rules_text) && snapshot.rules_text
                 {
                   "rules_text" => snapshot.rules_text,
                   "filters_text" => snapshot.filters_text
                 }
               else
                 @editor.render(snapshot.to_draft)
               end
      after = @editor.render(draft)
      {
        # The revision this preview was produced from. Apply must send
        # it back as preview_revision; if the saved draft has moved on
        # (another tab saved), apply is rejected instead of writing
        # content nobody previewed.
        "revision" => draft["revision"],
        "preview_revision" => draft["revision"],
        "diff" => @diff_builder.build(before, after),
        "candidate" => {
          "rules_text" => Redactor.text(after["rules_text"].to_s),
          "filters_text" => Redactor.text(after["filters_text"].to_s)
        }
      }
    end

    def test_provider(payload)
      unless payload.is_a?(Hash) && payload["provider"].is_a?(Hash)
        raise Conflict.new("invalid_provider_shape", "provider must be an object")
      end

      existing = begin
        @draft_store.read || @editor.load.to_draft
      rescue StandardError
        @editor.load.to_draft
      end
      provider = restore_provider_secrets(
        { "providers" => [payload.fetch("provider")] },
        existing.fetch("providers", [])
      ).fetch("providers").first
      @provider_tester.test(provider)
    end

    # Rule hit test against the saved draft when one exists (the UI
    # saves first, like validate), otherwise the live rules file.
    def test_rule(payload)
      unless payload.is_a?(Hash)
        raise Conflict.new("invalid_test_input", "enter a domain or IP address")
      end

      input = payload["input"] || payload["query"]
      # Validate before touching files so garbage input gets a
      # readable error even if the rules file is missing/broken.
      RuleTester.new([]).test(input)
      draft = @draft_store.read
      if draft
        heal_empty_mappings(draft)
        rules_text = @editor.render(draft)["rules_text"]
        providers = draft["providers"] || []
        source = "draft"
      else
        snapshot = @editor.load
        rules_text = snapshot.rules_text
        providers = snapshot.providers || []
        source = "live"
      end
      # Draft providers are client-supplied: strict ProviderPath
      # whitelist, so a stored draft (saved before the save gate,
      # or via any future bypass) cannot point RULE-SET
      # evaluation at ./config.yaml and read it back through
      # provider_entry. Live providers keep loose legacy-path
      # evaluation with a redacted entry.
      RuleTester.from_text(rules_text, providers: providers,
                           strict_providers: source == "draft")
                .test(input).merge("source" => source)
    rescue RuleTester::InvalidInput => error
      raise Conflict.new("invalid_test_input", error.message)
    end

    def library(_payload)
      @library_catalog.fetch
    end

    def apply(payload)
      candidate = prepare_apply_candidate(payload)
      manager.apply(candidate)
    rescue Conflict => error
      # Async apply discards stdout; persist the reason for apply-status.
      manager.record_failure(error.code, error.message)
      raise
    rescue StandardError => error
      manager.record_failure("apply_failed", Redactor.text("#{error.class.name}: #{error.message}"))
      raise
    end

    # Async entry used by the LuCI controller: all pre-checks and the lock
    # acquisition happen synchronously in this process, so stale drafts,
    # validation errors and lock contention are reported to the caller
    # immediately instead of vanishing into a background shell. Only the
    # long-running apply itself is forked; the child inherits the held
    # flock fd and publishes progress through the status file.
    def apply_async(payload)
      candidate = prepare_apply_candidate(payload)
      start_candidate_apply(candidate)
    rescue Conflict => error
      # apply_locked belongs to the running apply; do not touch its status.
      manager.record_failure(error.code, error.message) unless error.code == "apply_locked"
      raise
    rescue StandardError => error
      # Same as synchronous apply: a prepare failure (or any other
      # pre-fork error) is persisted for apply-status, not lost.
      manager.record_failure("apply_failed", Redactor.text("#{error.class.name}: #{error.message}"))
      raise
    end

    # Shared async start for a prepared candidate (draft apply and
    # backup restore): lock acquisition is synchronous so contention
    # is reported to the caller; only the long apply is forked.
    def start_candidate_apply(candidate)
      mgr = manager
      begin
        acquired = mgr.acquire_lock
      rescue ApplyManager::ApplyFailure => error
        raise Conflict.new(error.code, error.message)
      end
      unless acquired
        raise Conflict.new("apply_locked", "another apply operation is running")
      end

      begin
        mgr.send(:update_status, "applying")
        token = mgr.lock_token
        pid = fork_apply_child(mgr, candidate)
        if pid
          # Parent closes its fd copy without unlocking; the child holds
          # the same open file description, so the flock stays held.
          mgr.release_lock(unlock: false)
          Process.detach(pid)
          { "state" => "applying", "token" => token }
        else
          # No fork available: run synchronously with the lock held.
          begin
            mgr.apply_locked(candidate)
          ensure
            mgr.release_lock
          end
        end
      rescue Conflict
        mgr.release_lock if mgr.lock_held?
        raise
      rescue StandardError
        mgr.release_lock if mgr.lock_held?
        raise
      end
    end

    def fork_apply_child(mgr, candidate)
      return nil unless Process.respond_to?(:fork)

      pid = Process.fork do
        begin
          Process.setsid
        rescue StandardError
          nil
        end
        begin
          $stdin.reopen("/dev/null", "r")
          $stdout.reopen("/dev/null", "w")
          $stderr.reopen("/dev/null", "w")
        rescue StandardError
          nil
        end
        begin
          mgr.apply_locked(candidate)
        rescue StandardError => error
          begin
            mgr.record_failure("apply_failed", Redactor.text("#{error.class.name}: #{error.message}"), token: mgr.lock_token)
          rescue StandardError
            nil
          end
        ensure
          mgr.release_lock if mgr.lock_held?
        end
        exit!(0)
      end
      pid
    rescue NotImplementedError, SystemCallError
      nil
    end

    def prepare_apply_candidate(payload = {})
      draft = require_draft
      check_preview_revision(payload, draft)
      snapshot = @editor.load
      @draft_store.check_base(snapshot.digest)
      # Re-run validation server-side; the UI flow is not a trust boundary.
      groups, known = @mihomo.groups_result
      findings = @validator.validate(
        draft,
        groups.map { |group| group["name"] },
        groups_known: known
      ).select { |finding| finding["level"] == "error" }
      unless findings.empty?
        first = findings.first
        raise Conflict.new(
          "validation_failed",
          "draft validation failed: #{first["path"]} #{first["message"]} (#{first["code"]})"
        )
      end
      candidate = @editor.render(draft)
      candidate["base_digest"] = snapshot.digest
      candidate["draft_revision"] = draft["revision"]
      # Only groups the enabled rules actually reference must survive apply;
      # an unrelated subscription group disappearing is not a rollback
      # reason. Builtins are excluded (Mihomo always provides them).
      candidate["required_groups"] = Array(draft["rules"])
        .select { |rule| rule.fetch("enabled", true) }
        .map { |rule| rule["target"].to_s }
        .reject { |target| target.empty? || Validator::BUILTIN_TARGETS.include?(target) }
        .uniq
      candidate["changed_providers"] = changed_provider_names(snapshot.to_draft, draft)
      candidate
    end

    def apply_status(_payload)
      manager.status
    end

    # Current-connection hit counts per matched rule, via the Mihomo
    # controller (endpoint/secret/loopback handling lives in
    # MihomoClient + ControllerConfig). Unreachable controller is a
    # normal state, not an error: the UI hides the badges.
    def rule_stats(_payload = {})
      result = RuleStats.fetch(@mihomo)
      return { "available" => false } unless result[:available]

      rows = Array(result[:by_rule])
      {
        "available" => true,
        "total" => result[:total],
        # Cap the response: a controller with very many distinct
        # matched rules must not make this endpoint return an
        # unbounded payload. Rows arrive sorted by count desc.
        # truncated also covers RuleStats' own input cap.
        "truncated" => !!(rows.length > MAX_RULE_STATS_ROWS ||
                          result[:truncated]),
        "by_rule" => rows.first(MAX_RULE_STATS_ROWS).map do |row|
          {
            "rule" => row[:rule],
            "type" => row[:type],
            "count" => row[:count],
            "upload" => row[:upload],
            "download" => row[:download]
          }
        end
      }
    end

    # Local freshness of the providers the user is looking at (draft
    # when one exists, else live), resolved against the Mihomo home
    # directory (/etc/openclash, as in RuleTester/ProviderTester),
    # not the runtime config file's directory. No network access.
    def provider_health(_payload = {})
      draft = @draft_store.read
      providers =
        if draft
          heal_empty_mappings(draft)
          Array(draft["providers"])
        else
          Array(@editor.load.providers)
        end
      config_dir = RuleTester::DEFAULT_FILE_ROOT
      # Bound the total work: each provider file read is capped
      # inside ProviderHealth, but the provider count was not,
      # so a draft with thousands of providers multiplied that
      # per-file cap into an unbounded scan.
      rows = ProviderHealth.report(
        providers.first(MAX_PROVIDER_HEALTH_PROVIDERS), config_dir
      )
      {
        "total" => providers.length,
        # Provider-count cap here, plus ProviderHealth's internal
        # total byte budget / line caps (per-row truncated).
        "truncated" => providers.length > MAX_PROVIDER_HEALTH_PROVIDERS ||
                       rows.any? { |row| row[:truncated] },
        "providers" => rows.map do |row|
          {
            "name" => row[:name],
            "updated_at" => row[:updated_at],
            "entries" => row[:entries],
            "stale" => row[:stale],
            "interval" => row[:interval],
            "truncated" => !!row[:truncated]
          }
        end
      }
    end

    # Refresh one rule provider in the running core now
    # (PUT /providers/rules/{name} via MihomoClient). The name
    # must exactly match a provider in the draft or the live
    # rules file: the client cannot ask the controller to refresh
    # arbitrary names, and a draft-only provider surfaces the
    # controller's 404 as provider_not_found (apply first).
    # Success: {"name" =>, "refreshed" => true, "status" =>};
    # failures raise Conflict with the controller error code.
    def provider_refresh(payload)
      name = payload.is_a?(Hash) ? payload["name"] : nil
      unless name.is_a?(String) && !name.empty? && name.length <= 512 &&
             !name.match?(/[\x00-\x1f\x7f]/)
        raise Conflict.new("invalid_provider_name", "provider name is required")
      end
      # "." / ".." are dot segments in the controller URL
      # (PUT /providers/rules/.. collapses to /providers/ under
      # dot-segment removal) and unsafe provider names per the
      # validator; refuse them at the entry even when a live
      # config carries such a provider. Other names the
      # validator dislikes (slashes, spaces) are safely escaped
      # as one path segment by MihomoClient, so a live provider
      # with such a name stays refreshable.
      if name == "." || name == ".."
        raise Conflict.new("invalid_provider_name", "provider name is not allowed")
      end

      known = known_provider_names
      unless known.include?(name)
        raise Conflict.new(
          "unknown_provider",
          "rule provider \"#{name}\" is not in the draft or live rules"
        )
      end

      result = @mihomo.refresh_rule_provider(name)
      unless result["ok"]
        raise Conflict.new(result["code"].to_s, result["message"].to_s)
      end

      { "name" => name, "refreshed" => true, "status" => result["status"] }
    end

    # Fuzzy entry search across the providers the user is looking
    # at (draft when one exists, else live -- same set as
    # provider_health). Ranking/caps live in ProviderSearch;
    # provider files resolve under the Mihomo home directory.
    def provider_search(payload)
      query = payload.is_a?(Hash) ? payload["query"] : nil
      # Validate before touching files, like test_rule.
      ProviderSearch.validate_query(query)
      draft = @draft_store.read
      providers =
        if draft
          heal_empty_mappings(draft)
          Array(draft["providers"])
        else
          Array(@editor.load.providers)
        end
      ProviderSearch.new(providers, file_root: RuleTester::DEFAULT_FILE_ROOT)
                    .search(query)
    rescue ProviderSearch::InvalidQuery => error
      raise Conflict.new("invalid_query", error.message)
    end

    def backups(_payload = {})
      { "backups" => BackupHistory.list(backup_dir) }
    end

    # Redacted diff of what restoring this backup would change:
    # before = live pair verbatim, after = backup pair. DiffBuilder
    # redacts provider URLs/secrets in both the structured changes
    # and the unified text.
    def backup_diff(payload)
      id, texts = read_backup!(payload)
      snapshot = @editor.load
      before = {
        "rules_text" => snapshot.rules_text.to_s,
        "filters_text" => snapshot.filters_text.to_s
      }
      diff = @diff_builder.build(before, texts)
      { "id" => id, "diff" => diff, "identical" => diff["identical"] }
    end

    # Restore goes through the exact apply safety path: the backup
    # texts become the candidate, ApplyManager takes a fresh backup
    # of the current live pair, core-tests the candidate, journals,
    # writes atomically, reloads, health/group/provider checks, and
    # rolls back on failure. Never a raw overwrite. The current
    # draft (if any) is bound by revision and discarded on success,
    # like an applied draft -- it describes the pre-restore live
    # config and would be stale afterwards.
    def backup_restore(payload)
      id, texts = read_backup!(payload)
      # A recorded before_digest must match the pair on disk: a
      # tampered or torn backup is refused, never written live.
      # Metadata without a digest (older backups) restores as
      # before; the apply path's own checks still run.
      metadata = BackupHistory.metadata(backup_dir, id)
      recorded_digest = metadata && metadata["before_digest"]
      if recorded_digest && !recorded_digest.to_s.empty?
        actual_digest = Digest::SHA256.hexdigest(
          "#{texts["rules_text"]}\0#{texts["filters_text"]}"
        )
        unless recorded_digest.to_s == actual_digest
          raise Conflict.new(
            "backup_digest_mismatch",
            "backup contents do not match the recorded digest"
          )
        end
      end
      backup_snapshot = begin
        FileEditor.parse_pair(texts["rules_text"], texts["filters_text"])
      rescue FileEditor::InvalidSection
        raise Conflict.new("backup_invalid", "backup contents are not a valid rules pair")
      end
      # Static validation before the candidate is built: a
      # backup carrying a private-address provider URL (SSRF
      # when Mihomo fetches it), an escaping provider path or
      # duplicate providers must not go live just because it
      # was once on disk. Group existence is not checked here
      # (groups_known: false); the apply path verifies groups.
      static_findings = @validator.validate(
        backup_snapshot.to_draft, [], groups_known: false
      ).select do |finding|
        finding["level"] == "error" &&
          BACKUP_STATIC_CODES.include?(finding["code"])
      end
      unless static_findings.empty?
        first = static_findings.first
        raise Conflict.new(
          "backup_invalid",
          "backup contents fail static validation: " \
          "#{first["path"]} #{first["message"]} (#{first["code"]})"
        )
      end
      snapshot = @editor.load
      existing = @draft_store.read
      candidate = {
        "rules_text" => texts["rules_text"],
        "filters_text" => texts["filters_text"],
        "base_digest" => snapshot.digest,
        # nil means "no draft expected": ApplyManager aborts if a
        # draft appears before the lock, instead of discarding a
        # draft nobody confirmed losing.
        "draft_revision" => existing ? existing["revision"] : nil,
        "required_groups" => Array(backup_snapshot.rules)
          .select { |rule| rule.fetch("enabled", true) }
          .map { |rule| rule["target"].to_s }
          .reject { |target| target.empty? || Validator::BUILTIN_TARGETS.include?(target) }
          .uniq,
        "changed_providers" => changed_provider_names(
          snapshot.to_draft, backup_snapshot.to_draft
        )
      }
      start_candidate_apply(candidate)
    end

    # Redacted export envelope of the current draft (or live config
    # when no draft exists). Secrets are placeholders; see
    # DraftTransfer for the round-trip contract.
    def draft_export(_payload = {})
      draft = @draft_store.read
      data =
        if draft
          heal_empty_mappings(draft)
          draft
        else
          @editor.load.to_draft
        end
      DraftTransfer.export(data)
    rescue ArgumentError
      raise Conflict.new("draft_export_failed", "draft cannot be exported")
    end

    # Import replaces the draft only -- never the live config. The
    # normalized draft goes through the existing save path, so
    # provider secret placeholders are restored from live/existing
    # sources and unmanaged layout stays server-owned -- under
    # the stricter import binding (identity + unchanged redacted
    # URL), because an import file is untrusted input in a way
    # the owner's own autosave is not.
    #
    # A stale existing draft (base no longer matches live) is
    # replaced in place, not discarded first: discarding threw
    # away the only copy of secrets for providers added in that
    # draft, so their placeholders were stripped on import. It
    # stays merged into the secret sources and the save is bound
    # to its revision, so the replace is still a CAS.
    #
    # Revision binding: a client that states the draft revision
    # it confirmed the import against ("revision" or
    # "base_revision", nil meaning "no draft") is refused with
    # draft_revision when a concurrent autosave has moved the
    # draft since, instead of silently overwriting it. Clients
    # that state none keep the explicit-replace behaviour; the
    # DraftStore CAS still guards the read-to-save window.
    def draft_import(payload)
      unless payload.is_a?(Hash)
        raise Conflict.new("invalid_draft_import", "import payload must be an object")
      end

      incoming = payload.key?("draft") ? payload["draft"] : payload
      normalized = DraftTransfer.normalize(incoming)
      unless normalized
        raise Conflict.new(
          "invalid_draft_import",
          "file is not a valid Rules Studio draft export"
        )
      end
      validate_save_shape({ "draft" => normalized })
      manager.with_draft_edit_lock do
        snapshot = @editor.load
        existing = @draft_store.read
        # Only the wrapped form can state a binding: in a bare
        # draft, "revision" is a draft field, not a statement
        # about the current draft.
        if payload.key?("draft") &&
           (payload.key?("revision") || payload.key?("base_revision"))
          expected = payload.key?("revision") ? payload["revision"]
                                               : payload["base_revision"]
          current = existing ? existing["revision"] : nil
          if expected.to_s != current.to_s
            raise Conflict.new(
              "draft_revision",
              "draft changed since the import was confirmed; " \
              "reload and retry the import"
            )
          end
        end
        saved = save_draft_locked(
          {
            "base_digest" => snapshot.digest,
            "revision" => existing ? existing["revision"] : nil,
            "draft" => normalized
          },
          strict_secrets: true,
          replace_stale: true
        )
        {
          "imported" => true,
          "revision" => saved["revision"],
          "summary" => {
            "rules" => Array(saved["rules"]).length,
            "providers" => Array(saved["providers"]).length,
            "fake_ip_filters" => Array(saved["fake_ip_filters"]).length
          },
          "draft" => saved
        }
      end
    end

    private

    def backup_dir
      BACKUP_DIR
    end

    # [id, {"rules_text"=>, "filters_text"=>}] or a structured
    # conflict. The id is the only client input and is validated by
    # BackupHistory's strict pattern -- no client paths anywhere.
    def read_backup!(payload)
      id = payload.is_a?(Hash) ? payload["id"] : nil
      unless BackupHistory.valid_id?(id)
        raise Conflict.new("invalid_backup_id", "backup id is invalid")
      end

      texts = BackupHistory.read(backup_dir, id)
      unless texts
        raise Conflict.new("backup_not_found", "backup does not exist or is incomplete")
      end

      [id, texts]
    end

    # Unmanaged rule lines (e.g. a MATCH the editor does not model)
    # participate as covering rules; the draft hash carries them
    # under unmanaged.rules.
    def shadow_warnings_for(rules, draft = nil)
      rules = Array(rules)
      unmanaged = draft.is_a?(Hash) && draft["unmanaged"].is_a?(Hash) ?
        draft["unmanaged"]["rules"] : nil
      ShadowRules.analyze(rules, unmanaged).map do |warning|
        {
          "index" => warning[:index],
          "shadowed_by" => warning[:shadowed_by],
          "shadowed_by_unmanaged" => warning[:shadowed_by_unmanaged],
          "code" => warning[:code],
          "message" => warning[:message],
          "id" => rule_id_at(rules, warning[:index]),
          "shadowed_by_id" => warning[:shadowed_by] ?
            rule_id_at(rules, warning[:shadowed_by]) : nil
        }
      end
    end

    def rule_id_at(rules, index)
      rule = rules[index]
      rule.is_a?(Hash) ? rule["id"] : nil
    end

    def shadow_findings(rules, draft = nil)
      shadow_warnings_for(rules, draft).map do |warning|
        {
          "level" => "warning",
          "severity" => "warning",
          "path" => "rules[#{warning["index"]}]",
          "code" => "shadowed_rule",
          "message" => warning["message"]
        }
      end
    end

    def require_draft
      draft = @draft_store.read || raise(Conflict.new("no_draft", "draft does not exist"))
      heal_empty_mappings(draft)
      draft
    end

    # Exact provider names from the draft (when one exists) plus
    # the live rules file, for provider_refresh validation.
    def known_provider_names
      names = []
      draft = @draft_store.read
      if draft
        heal_empty_mappings(draft)
        names.concat(Array(draft["providers"]).filter_map { |p| p["name"].to_s if p.is_a?(Hash) })
      end
      names.concat(Array(@editor.load.providers).filter_map { |p| p["name"].to_s if p.is_a?(Hash) })
      names.reject(&:empty?).uniq
    end

    def changed_provider_names(before, after)
      before_by_name = Array(before["providers"]).each_with_object({}) do |provider, index|
        index[provider["name"].to_s] = canonical_provider(provider)
      end
      Array(after["providers"]).each_with_object([]) do |provider, names|
        name = provider["name"].to_s
        names << name if before_by_name[name] != canonical_provider(provider)
      end
    end

    def canonical_provider(provider)
      copy = JSON.parse(JSON.generate(sanitize_json_value(provider)))
      copy.delete("id")
      copy.delete("url_redacted")
      copy
    end

    def manager
      ApplyManager.new(
        rules_path: RULES_PATH,
        filters_path: FILTERS_PATH,
        backup_dir: BACKUP_DIR,
        status_path: STATUS_PATH,
        lock_path: LOCK_PATH,
        draft_store: @draft_store,
        candidate_builder: CandidateBuilder.new(runtime_config_path, CANDIDATE_DIR),
        candidate_dir: CANDIDATE_DIR,
        core_test_command: lambda do |candidate_path|
          [CORE_PATH, "-t", "-d", "/etc/openclash", "-f", candidate_path]
        end,
        core_test_env: {"SAFE_PATHS" => ENV.fetch("SAFE_PATHS", CORE_SAFE_PATHS)},
        reload_command: [INIT_PATH, "restart"],
        controller_url: controller_config["url"],
        controller_token: controller_config["token"]
      )
    end

    def controller_config
      ControllerConfig.load(runtime_config_path)
    end

    # The config OpenClash actually runs (UCI config_path, e.g.
    # /etc/openclash/config/clash.yaml); /etc/openclash/config.yaml
    # often does not exist, which made Apply fail with ENOENT when
    # building the core-test candidate.
    def runtime_config_path
      @mihomo.config_paths.first || RUNTIME_CONFIG_PATH
    end

    # Redaction scope is deliberately narrow. Only true credential
    # positions are masked in a public draft: provider URLs (with the
    # url_redacted restore flow), provider extra/_raw (secret keys
    # wholesale, other strings through Redactor.text, restored
    # field-by-field on save), server-owned unmanaged lines (display
    # only; save ignores the client's copy), and unknown fields.
    # Everything the user edits as ordinary config -- rule payloads,
    # targets/group names, notes, filter values and leading comments,
    # provider names, proxy groups, inline payloads, paths -- is
    # returned verbatim, so "token=promo" payloads and "Token: Shopping"
    # group names round-trip instead of being permanently replaced by
    # [REDACTED]. The trade-off: a real secret pasted into an ordinary
    # field (an inline payload line, a rule note) is shown back to the
    # authenticated owner who put it there; preview/diff text still
    # passes Redactor.text, so it is masked there.
    KNOWN_DRAFT_KEYS = %w[
      rules providers fake_ip_filters unmanaged revision base_digest
      created_at updated_at state
    ].freeze
    KNOWN_RULE_KEYS = %w[id enabled type payload target options note].freeze
    KNOWN_FILTER_KEYS = %w[id value leading].freeze
    KNOWN_PROVIDER_KEYS = %w[
      id name type behavior url path interval format proxy payload
      extra _raw url_redacted
    ].freeze

    PLACEHOLDER = "[REDACTED]"
    REDACTED_URL = "[redacted-url]"
    # Sentinel for "drop this field/element" during placeholder cleanup.
    DROP_FIELD = Object.new.freeze

    def public_draft(draft)
      copy = JSON.parse(JSON.generate(sanitize_json_value(draft)))
      copy.each do |key, value|
        case key
        when "providers"
          Array(value).each do |provider|
            redact_public_provider(provider) if provider.is_a?(Hash)
          end
        when "rules"
          Array(value).each do |rule|
            redact_unknown_keys(rule, KNOWN_RULE_KEYS) if rule.is_a?(Hash)
          end
        when "fake_ip_filters"
          Array(value).each do |filter|
            redact_unknown_keys(filter, KNOWN_FILTER_KEYS) if filter.is_a?(Hash)
          end
        when "unmanaged"
          copy[key] = redact_strings(value)
        when *KNOWN_DRAFT_KEYS
          next
        else
          copy[key] = redact_value(value, key)
        end
      end
      copy
    end

    def redact_public_provider(provider)
      if provider["url"] && !provider["url"].to_s.empty?
        original_url = provider["url"].to_s
        provider["url"] = Redactor.url(original_url)
        # Only claim redaction when something was actually stripped:
        # url_redacted drives the "token hidden" hint and the secret
        # restore flow, and a clean URL needs neither -- it round-trips
        # verbatim, and an explicit edit still arrives as
        # url_redacted == false from the frontend.
        if Redactor.url_redacted?(original_url)
          provider["url_redacted"] = true
        else
          provider.delete("url_redacted")
        end
      else
        provider.delete("url_redacted")
      end
      provider["extra"] = redact_value(provider["extra"]) if provider.key?("extra")
      provider["_raw"] = redact_value(provider["_raw"]) if provider.key?("_raw")
      redact_unknown_keys(provider, KNOWN_PROVIDER_KEYS)
    end

    def redact_unknown_keys(hash, known_keys)
      hash.each_key do |key|
        hash[key] = redact_value(hash[key], key) unless known_keys.include?(key.to_s)
      end
    end

    # Unmanaged layout is server-owned and never trusted from the
    # client, so masking its strings cannot destroy data on save.
    def redact_strings(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          result[key] = redact_strings(item)
        end
      when Array
        value.map { |item| redact_strings(item) }
      when String
        Redactor.text(value)
      else
        value
      end
    end

    def redact_value(value, key = nil)
      if key && Redactor.sensitive_key?(key) && !value.nil? && value != ""
        return PLACEHOLDER
      end

      case value
      when Hash
        value.each_with_object({}) { |(k, item), result| result[k] = redact_value(item, k) }
      when Array
        value.map { |item| redact_value(item, key) }
      when String
        Redactor.text(value)
      else
        value
      end
    end

    # Apply is bound to the previewed revision. A missing/null
    # preview_revision is rejected too: allowing it would let any
    # caller skip the preview binding by omitting the field, and the
    # current frontend always sends it (null only when it has no
    # preview, which must preview first anyway).
    def check_preview_revision(payload, draft)
      preview_revision = payload.is_a?(Hash) ? payload["preview_revision"] : nil
      if !preview_revision.nil? && !preview_revision.to_s.empty? &&
         !draft["revision"].nil? &&
         preview_revision.to_s == draft["revision"].to_s
        return true
      end

      raise Conflict.new(
        "preview_stale",
        "draft changed since preview; preview again before applying"
      )
    end

    # Placeholder restore is bound to the credential's origin:
    # extra/_raw secrets come back only when the incoming URL is
    # the source's unchanged redacted URL, the source URL
    # verbatim, or (save path only) another URL on the same
    # origin. Without the binding, a crafted provider pairing
    # provider A's id/name and "[REDACTED]" header with provider
    # B's (or an attacker's) URL restored A's credentials onto
    # B's origin, and Mihomo would send them there.
    #
    # strict (import) is stricter than save: identity must match
    # the source on both id and name (an id/name pair pointing
    # at two different providers restores nothing), and only the
    # unchanged redacted URL (or the verbatim source URL) binds
    # -- a same-origin path change is enough to strip imported
    # placeholders, though the owner's own save may do it.
    def restore_provider_secrets(draft, source_providers, strict: false)
      copy = JSON.parse(JSON.generate(sanitize_json_value(draft)))
      # Id and name are separate namespaces: one provider's name must
      # never shadow another's id (or vice versa), and nil/empty keys
      # must not become a bucket every unnamed provider restores from.
      source_by_id = {}
      source_by_name = {}
      source_providers.each do |provider|
        id = provider["id"].to_s
        name = provider["name"].to_s
        source_by_id[id] = provider unless id.empty?
        source_by_name[name] = provider unless name.empty?
      end
      copy.fetch("providers", []).each do |provider|
        id = provider["id"].to_s
        name = provider["name"].to_s
        id_source = source_by_id[id] unless id.empty?
        name_source = source_by_name[name] unless name.empty?
        source = id_source || name_source
        unless source
          strip_provider_placeholders(provider)
          next
        end
        if strict &&
           ((id_source && name_source &&
             [id_source["id"].to_s, id_source["name"].to_s] !=
               [name_source["id"].to_s, name_source["name"].to_s]) ||
            identity_mismatch?(provider, source))
          strip_provider_placeholders(provider)
          next
        end
        # Switching provider type (http -> file/inline) is an explicit
        # credential removal; the old URL/headers must not come back,
        # and their [REDACTED] placeholders must not be stored or
        # rendered either. Non-placeholder extra fields the user kept
        # or typed after the switch survive.
        type_switched = provider["type"] && source["type"] && provider["type"] != source["type"]
        if type_switched
          if provider["type"] != "http" || placeholder_url?(provider, source)
            provider.delete("url")
          end
          provider.delete("url_redacted")
          strip_extra_placeholders(provider)
          strip_unknown_placeholders(provider)
          next
        end
        # url_redacted == false means the user explicitly edited the URL
        # (cleared it or stripped the token); empty URL is a clear too.
        # Only an untouched redacted URL gets its secret restored.
        explicitly_edited = provider.key?("url_redacted") && provider["url_redacted"] == false
        incoming_url = provider["url"].to_s
        unchanged_redacted_url = provider["url_redacted"] &&
                                 !incoming_url.empty? &&
                                 incoming_url == Redactor.url(source["url"])
        if source.key?("url") && unchanged_redacted_url && !explicitly_edited
          provider["url"] = source["url"]
        elsif placeholder_url?(provider)
          # Edited around the placeholder (or a literal placeholder):
          # never store/render it as a URL. Dropping the field makes
          # validation ask for a real URL instead of applying a broken
          # redacted one.
          provider.delete("url")
        end
        provider.delete("url_redacted")
        if secret_restore_bound?(incoming_url, source,
                                 strict: strict,
                                 unchanged_redacted_url:
                                   unchanged_redacted_url &&
                                   !explicitly_edited)
          restore_extra_field(provider, source, "extra")
          restore_extra_field(provider, source, "_raw")
        else
          # URL context changed away from the credential's
          # origin: placeholders are stripped, real values the
          # user typed are kept.
          strip_extra_placeholders(provider)
        end
        strip_unknown_placeholders(provider)
      end
      copy
    end

    # Strict-import identity: a present id/name that disagrees
    # with the matched source is a mismatch, even when the other
    # field matched. (Save tolerates a rename under a stable id;
    # import does not restore credentials across one.)
    def identity_mismatch?(provider, source)
      id = provider["id"].to_s
      name = provider["name"].to_s
      source_id = source["id"].to_s
      source_name = source["name"].to_s
      (!id.empty? && !source_id.empty? && id != source_id) ||
        (!name.empty? && !source_name.empty? && name != source_name)
    end

    def secret_restore_bound?(incoming_url, source, strict:,
                              unchanged_redacted_url:)
      source_url = source["url"].to_s
      # No source URL (file/inline provider): there is no origin
      # to pair credentials with, but a typed URL is a context
      # change the placeholders were not issued for.
      return incoming_url.empty? if source_url.empty?
      return true if unchanged_redacted_url
      return true if incoming_url == source_url
      # Import binds to the unchanged redacted URL only; the
      # owner's save may move the path on the same origin and
      # keep the header.
      return false if strict
      return false if incoming_url.empty?

      origin = url_origin(incoming_url)
      !origin.nil? && origin == url_origin(source_url)
    end

    # scheme://host[:port] of the redacted form (userinfo, query
    # and fragment already stripped, default port dropped), or
    # nil when the URL does not parse into an origin at all.
    def url_origin(url)
      redacted = Redactor.url(url.to_s)
      match = redacted.match(%r{\A([A-Za-z][A-Za-z0-9+.\-]*://[^/]+)})
      match && match[1].downcase
    end

    def placeholder_url?(provider, source = nil)
      url = provider["url"].to_s
      return true if url.include?(PLACEHOLDER) || url == REDACTED_URL
      return true if provider["url_redacted"] && source &&
                     url == Redactor.url(source["url"])

      false
    end

    # No source to restore from (new provider, or its source is gone):
    # placeholders are dropped field-by-field, real values the user
    # typed are kept, and the rest of extra is never deleted wholesale.
    def strip_provider_placeholders(provider)
      if provider["url_redacted"] || placeholder_url?(provider)
        provider.delete("url")
      end
      provider.delete("url_redacted")
      strip_extra_placeholders(provider)
      strip_unknown_placeholders(provider)
    end

    def strip_extra_placeholders(provider)
      if provider.key?("extra") && !provider["extra"].nil?
        stripped = strip_placeholders(provider["extra"])
        provider["extra"] = stripped.equal?(DROP_FIELD) ? {} : stripped
      end
      if provider.key?("_raw") && !provider["_raw"].nil?
        stripped = strip_placeholders(provider["_raw"])
        if stripped.equal?(DROP_FIELD)
          provider.delete("_raw")
        else
          provider["_raw"] = stripped
        end
      end
    end

    def strip_unknown_placeholders(provider)
      provider.keys.each do |key|
        next if KNOWN_PROVIDER_KEYS.include?(key.to_s)

        stripped = strip_placeholders(provider[key], key)
        if stripped.equal?(DROP_FIELD)
          provider.delete(key)
        else
          provider[key] = stripped
        end
      end
    end

    def restore_extra_field(provider, source, field)
      return unless provider.key?(field) && !provider[field].nil?

      restored =
        if source.key?(field)
          restore_secret_value(provider[field], source[field])
        else
          strip_placeholders(provider[field])
        end
      if restored.equal?(DROP_FIELD)
        if field == "extra"
          provider[field] = {}
        else
          provider.delete(field)
        end
      else
        provider[field] = restored
      end
    end

    # Field-by-field (recursive) restore: a field that still equals the
    # redacted form of the source value gets the source value back;
    # a field the user changed keeps the user's value; a field the user
    # deleted stays deleted; a field the user added is kept unless it
    # is only a placeholder. One [REDACTED] anywhere no longer causes
    # the whole extra to be overwritten by the source.
    def restore_secret_value(incoming, source, key = nil)
      redacted_source = redact_value(source, key)
      return deep_copy(source) if incoming == redacted_source && incoming != source
      # No placeholder-only shortcut: an incoming hash/array whose
      # values are all placeholders must still recurse field by field,
      # or fields the user deleted resurrect from the source and
      # fields the user added are lost. The recursive branches below
      # restore each placeholder leaf against its own source field
      # (including ["[REDACTED]"] header lists, whose element matches
      # the redacted form of the source element).

      case incoming
      when Hash
        return strip_placeholders(incoming, key) unless source.is_a?(Hash)

        incoming.each_with_object({}) do |(field, value), result|
          restored =
            if source.key?(field)
              restore_secret_value(value, source[field], field)
            else
              strip_placeholders(value, field)
            end
          result[field] = restored unless restored.equal?(DROP_FIELD)
        end
      when Array
        return strip_placeholders(incoming, key) unless source.is_a?(Array)

        incoming.each_with_index.each_with_object([]) do |(value, index), result|
          restored =
            if index < source.length
              restore_secret_value(value, source[index], key)
            else
              strip_placeholders(value, key)
            end
          result << restored unless restored.equal?(DROP_FIELD)
        end
      when String
        if incoming.include?(PLACEHOLDER) || incoming.include?(REDACTED_URL)
          # Edited around a placeholder in a non-secret string
          # ("token=[REDACTED]&x=2"): put the secret segment back and
          # keep the edit. Under a secret key, or when the segments do
          # not line up, drop the field rather than store/render the
          # placeholder as a credential.
          unless Redactor.sensitive_key?(key)
            restored = restore_placeholder_segments(incoming, source, redacted_source)
            return restored if restored
          end
          return DROP_FIELD
        end
        incoming
      else
        incoming
      end
    end

    def restore_placeholder_segments(incoming, source, redacted_source)
      return nil unless source.is_a?(String) && redacted_source.is_a?(String) &&
                        redacted_source.include?(PLACEHOLDER)
      return nil unless incoming.scan(PLACEHOLDER).length ==
                        redacted_source.scan(PLACEHOLDER).length

      parts = redacted_source.split(PLACEHOLDER, -1)
      pattern = /\A#{parts.map { |part| Regexp.escape(part) }.join("(.*?)")}\z/m
      match = source.match(pattern)
      return nil unless match

      result = incoming.dup
      match.captures.each do |secret|
        result = result.sub(PLACEHOLDER) { secret }
      end
      result
    end

    def placeholder_only?(value)
      case value
      when String
        value == PLACEHOLDER || value == REDACTED_URL
      when Array
        !value.empty? && value.all? { |item| placeholder_only?(item) }
      when Hash
        !value.empty? && value.values.all? { |item| placeholder_only?(item) }
      else
        false
      end
    end

    # Remove placeholder-only fields/elements, keeping everything else.
    # A literal "[REDACTED]" the user typed as a value is
    # indistinguishable from the placeholder, so that one field is
    # dropped rather than written into the config as a credential;
    # sibling fields are unaffected.
    def strip_placeholders(value, key = nil)
      return DROP_FIELD if placeholder_only?(value)

      case value
      when Hash
        value.each_with_object({}) do |(field, item), result|
          stripped = strip_placeholders(item, field)
          result[field] = stripped unless stripped.equal?(DROP_FIELD)
        end
      when Array
        value.each_with_object([]) do |item, result|
          stripped = strip_placeholders(item, key)
          result << stripped unless stripped.equal?(DROP_FIELD)
        end
      when String
        if value.include?(PLACEHOLDER) || value.include?(REDACTED_URL)
          DROP_FIELD
        else
          value
        end
      else
        value
      end
    end

    def deep_copy(value)
      JSON.parse(JSON.generate(sanitize_json_value(value)))
    end
  end
end
