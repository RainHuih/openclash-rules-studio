require_relative "runtime"

module OpenclashRulesStudio
  module Redactor
    # Keys whose value is a credential in `key: value` / `key=value` form,
    # including quoted JSON keys ("token": "...") and Mihomo header lists
    # (Authorization: [Bearer xxx]). Longest alternatives first so e.g.
    # client_secret matches whole instead of via the trailing "secret".
    # Deliberately enumerated rather than "any key containing token" so
    # ordinary text like "tokenizer: bert" or "tokens: 123" survives; a
    # bare "token: 123" IS redacted -- in provider/config text that shape
    # is a credential far more often than a count.
    # Authorization/Cookie have dedicated passes in .text and are not
    # repeated here, so their already-redacted values are not re-matched.
    # This list and .sensitive_key? (used for structured extra fields)
    # cover the same credential names; keep them in step.
    # Enumerated compound *-key names only: a bare "key" (public-key,
    # sort-key) is not a credential and stays visible. Short forms
    # count too: uuid (proxy credential), psk, pass, auth-str,
    # x-signature, consumer_key, jsessionid, and the spaced header
    # name "api key".
    SENSITIVE_KEY = /
      pre[-_]?shared[-_]?key | x-api-key | api[-_]?key[-_]?value |
      api[ ]+key | api[-_]?key | x-auth-token | x-auth |
      x[-_]?signature |
      client[-_]?secret | client[-_]?key | consumer[-_]?key |
      access[-_]?token | refresh[-_]?token |
      id[-_]?token | auth[-_]?token | auth[-_]?header | auth[-_]?key |
      auth[-_]?code | access[-_]?code | auth[-_]?str |
      private[-_]?key | secret[-_]?key | access[-_]?key[-_]?id |
      access[-_]?key | api[-_]?secret |
      jsessionid | session[-_]?id | session[-_]?token | session[-_]?key |
      master[-_]?key | encryption[-_]?key | signing[-_]?key |
      password[-_]?hash | token[-_]?value |
      credentials? | token | secret | passphrase | password | passwd |
      pass | pwd | bearer | auth | session | jwt | uuid | psk
    /ix

    # Name segments before the credential name, in every separator
    # style structured keys use: X-Custom-Api-Key, a_b_token,
    # custom.api-key, and camelCase compounds (mySecretKey,
    # githubToken, secretAccessKey) where a lowercase segment runs
    # into the capitalized credential name. The (?-i:...) keeps the
    # camel lookahead case-sensitive inside /i patterns, so ordinary
    # words (possession, tokenizer) never split into prefix + key.
    # This mirrors .sensitive_key? segment splitting; keep in step.
    # No segment-count cap: the old {0,8} bound leaked every key with
    # more than eight prefix segments. Separator-terminated segments
    # come first as one run -- a separator word may itself contain
    # camel humps (mySecret-token), and consuming it whole keeps the
    # segmentation deterministic; camel segments then only split the
    # final word, where each hump boundary is forced (a lowercase run
    # ends at the capital, a capitalized run ends at the next
    # capital), so the unbounded repetition cannot backtrack
    # combinatorially.
    KEY_PREFIX = /(?:[A-Za-z0-9]+[-_.])*(?:(?-i:[a-z0-9]+(?=[A-Z])|[A-Z][a-z0-9]*(?=[A-Z])))*/i

    # Header-style keys handled by dedicated passes in .text (their values
    # are scheme credentials / cookie pairs, not a single token).
    HEADER_KEY = /(?:proxy-)?authorization|set-cookie|cookie/i

    # A credential value: stops at whitespace, quotes, and the closers of
    # the list/map/JSON shapes credentials appear in.
    VALUE = /[^\s"',;\[\]}&]+/

    # Path segments that name the following segment as a credential,
    # e.g. /token/<value>/rules.yaml.
    PATH_KEY_SEGMENT = /\A(?:token|secret|password|passphrase|passwd|pwd|auth|session|bearer|credentials?|jwt|uuid|psk|api[-_]?key|access[-_]?token|auth[-_]?token|auth[-_]?str|private[-_]?key|secret[-_]?key|client[-_]?secret|pre[-_]?shared[-_]?key|session[-_]?key|master[-_]?key|encryption[-_]?key|signing[-_]?key|client[-_]?key|consumer[-_]?key|x[-_]?signature|auth[-_]?code|access[-_]?code)\z/i

    # Normalized (lowercase, separators removed) credential key names for
    # structured data. A key is also sensitive when it ends with one of
    # these (github_token, mySecretKey), but not when it merely starts
    # with one (tokenizer, token_count, author).
    SENSITIVE_KEY_NAMES = %w[
      xapikey apikey apikeyvalue xauthtoken xauth xsignature
      clientsecret clientkey consumerkey
      accesstoken refreshtoken idtoken authtoken authheader authkey
      authcode accesscode authstr privatekey secretkey accesskeyid accesskey
      apisecret jsessionid sessionid sessiontoken sessionkey presharedkey
      masterkey encryptionkey signingkey passwordhash tokenvalue
      credential credentials token secret passphrase password passwd pass
      pwd bearer auth session jwt uuid psk authorization proxyauthorization
      cookie setcookie
    ].freeze

    # A credential key at line start, optionally carrying a
    # unified-diff +/- prefix and any number of name segments before
    # the credential name (X-Custom-Api-Key:, a_b_token:,
    # custom.api-key:, mySecretKey:). Capture 1 is the diff prefix,
    # capture 2 the indent, capture 3 the full key text, capture 4
    # the credential name itself, capture 5 the value (possibly
    # empty, a block-scalar indicator, or a scalar whose continuation
    # lines the block scanner owns). A "- key:" line is ambiguous
    # (YAML list mapping vs diff-removed line); the block scanner
    # resolves it in redact_block_values.
    BLOCK_KEY_LINE = /\A([+\-]?)([ \t]*)(["']?#{KEY_PREFIX}(#{HEADER_KEY}|#{SENSITIVE_KEY})["']?)[ \t]*:[ \t]*(.*?)\r?\n?\z/i

    module_function

    # True when a structured field name (extra/header key) holds a
    # credential, whatever its value shape. Covers the same names as
    # SENSITIVE_KEY plus Authorization/Cookie.
    def sensitive_key?(key)
      segments = key.to_s
                    .gsub(/([A-Z]+)([A-Z][a-z])/, '\\1-\\2')
                    .gsub(/([a-z0-9])([A-Z])/, '\\1-\\2')
                    .downcase.split(/[-_\s.]+/).reject(&:empty?)
      return false if segments.empty?

      # Whole name, or a trailing segment run (github_token,
      # mySecretKey); a single segment that merely contains a name
      # (possession, tokenizer) is not a credential key.
      # Trailing digits (password1) and value/data/text suffixes
      # (clientSecretValue) do not make a credential key safe.
      segments = segments.map { |segment| segment.sub(/\d+\z/, "") }.reject(&:empty?)
      segments.pop while %w[value data text].include?(segments.last) && segments.length > 1
      (0...segments.length).any? do |start|
        SENSITIVE_KEY_NAMES.include?(segments[start..-1].join)
      end
    end

    # Default ports dropped when rebuilding a sanitized URL, mirroring
    # URI#to_s for http/https.
    DEFAULT_PORTS = {
      "http" => "80", "https" => "443", "ws" => "80", "wss" => "443",
      "ftp" => "21"
    }.freeze

    # Sanitizes any scheme:// or protocol-relative // URL: userinfo,
    # query and fragment go, credential-looking path segments are
    # masked, scheme/host/port/path otherwise survive (ftp:// and
    # socks5:// provider/proxy URLs included, uppercase schemes
    # normalized). Parsed by hand rather than URI.parse: the runtime
    # URI shim only knows http/https, and a password containing a
    # character URI rejects must still lose its userinfo instead of
    # leaking or collapsing the whole URL.
    def url(value)
      match = value.to_s.match(
        %r{\A((?:[A-Za-z][A-Za-z0-9+.\-]*)?:)?//([^/?#\s"'<>]*)(/[^?#\s"'<>]*)?(?:\?[^#\s"'<>]*)?(?:#[^\s"'<>]*)?\z}
      )
      return "[redacted-url]" unless match

      # Userinfo ends at the last @ (a raw @ may appear in a password).
      host_port = match[2].rpartition("@")[2]
      authority = host_port.match(
        /\A(\[[0-9A-Fa-f:.]+\]|[^\s\/:?#@\[\]]+)(?::(\d+))?\z/
      )
      return "[redacted-url]" unless authority

      scheme = match[1]&.downcase
      port = authority[2]
      port = nil if scheme && DEFAULT_PORTS[scheme.delete_suffix(":")] == port
      rebuilt = +"#{scheme}//#{authority[1]}"
      rebuilt << ":#{port}" if port
      rebuilt << match[3].to_s
      redact_path(rebuilt)
    end

    # True when .url actually removes something credential-bearing
    # from the value (userinfo, query, fragment, a masked path
    # segment, or the whole URL when it does not parse). Mere
    # normalization -- scheme case, a dropped default port -- strips
    # nothing, so callers must not claim a secret was hidden (the
    # url_redacted flag drives both a UI hint and secret restore).
    def url_redacted?(value)
      text = value.to_s
      match = text.match(
        %r{\A((?:[A-Za-z][A-Za-z0-9+.\-]*)?:)?//([^/?#\s"'<>]*)(/[^?#\s"'<>]*)?(?:\?[^#\s"'<>]*)?(?:#[^\s"'<>]*)?\z}
      )
      return true unless match
      return true if match[2].include?("@")
      return true if text.match?(/[?#]/)

      authority = match[2].match(
        /\A(\[[0-9A-Fa-f:.]+\]|[^\s\/:?#@\[\]]+)(?::(\d+))?\z/
      )
      return true unless authority

      path_form = "//#{match[2]}#{match[3]}"
      redact_path(path_form) != path_form
    end

    def text(value)
      # Any scheme:// URL, plus protocol-relative //host URLs. The
      # lookbehind keeps the // of a path (a//b) or of a scheme URL
      # from matching on its own.
      redacted = value.to_s.gsub(
        %r{(?<![A-Za-z0-9+.\-])(?:[A-Za-z][A-Za-z0-9+.\-]*://|//)[^\s]+}
      ) do |candidate|
        # Trailing sentence/list punctuation is not part of the URL
        # (but a bare https://[::1] host ends in a meaningful bracket).
        trailing = candidate[/[)\].,;}"'`>]+\z/] || ""
        core = candidate.delete_suffix(trailing)
        if trailing.start_with?("]") && core.match?(/\[[0-9A-Fa-f:]*\z/)
          core += "]"
          trailing = trailing[1..-1] || ""
        end
        if core.start_with?("//") && !protocol_relative_url?(core)
          # //comment and friends: not a URL, leave the text alone.
          candidate
        else
          url(core) + trailing
        end
      end
      # YAML block form first, while the line structure is intact:
      #   X-Api-Key:
      #     - secret-one
      #     - secret-two
      # Every list item (or indented mapping/scalar line) under a
      # credential key is redacted, not just the first. Without this the
      # single-value pass below matched the "-" and left the secret.
      redacted = redact_block_values(redacted)
      # Flow-list form, single or multi item, possibly spanning lines:
      #   X-Api-Key: [secret-one, secret-two]
      # The whole bracket content goes; redacting only the first item
      # leaked the rest. A linear bracket scanner (redact_flow_values)
      # replaces the old bounded regex: a 4096-char cap leaked every
      # item past the cap in a long flow value.
      redacted = redact_flow_values(
        redacted, "[", "]",
        /(?<![A-Za-z0-9\-_.])(["']?#{KEY_PREFIX}(?:#{HEADER_KEY}|#{SENSITIVE_KEY})["']?\s*[:=]\s*)\[/i,
        "[REDACTED]"
      )
      # Cookie values are `a=1; b=2` pairs: redact to end of line (or the
      # closing quote/bracket of the enclosing JSON/YAML list).
      redacted = redacted.gsub(
        /(?<![A-Za-z0-9\-_.])(["']?#{KEY_PREFIX}(?:set-cookie|cookie)["']?\s*[:=]\s*(?:\[[ \t]*)?["']?)(?![ \t]*(?:-[ \t]*)?\[REDACTED\]|[ \t]*REDACTED\])[^\r\n"'\]}]+/i
      ) { |_match| redacted_replacement(Regexp.last_match(1)) }
      # Authorization in header-map/list form, including the YAML shape
      #   Authorization:
      #     - Bearer xxx
      # The value is a scheme plus credentials, and the credential part
      # is not always one token: ApiKey <key>, Digest username=...,
      # response=..., AWS4-HMAC-SHA256 Credential=..., Signature=...
      # Masking a single word leaked everything after a non-whitelisted
      # scheme, so keep the scheme name and mask the rest of the value
      # (to end of line, or the closing quote/bracket). A lone token is
      # a bare credential and is masked whole. The newline arm requires
      # a list dash so an empty Authorization key cannot swallow the
      # following header name. auth_header carries the same shape.
      # A quoted value ends at its closing quote (JSON/YAML string,
      # escaped quotes inside included); a bare value runs to end of
      # line and may itself contain quotes (Digest username="u", ...).
      redacted = redacted.gsub(
        %r{
          (?<prefix>(?<![A-Za-z0-9\-_.])["']?#{KEY_PREFIX}(?:authorization|auth[-_]?header)["']?\s*[:=]
            (?:[ \t]*(?:\[[ \t]*)?|\r?\n[ \t]*-[ \t]*))
          (?:
            "(?<dqvalue>(?:\[REDACTED\]|\\.|[^\r\n"\]\}])*)"
            |
            '(?<sqvalue>(?:\[REDACTED\]|[^\r\n'\]\}])*)'
            |
            (?<value>(?:\[REDACTED\]|[^\r\n\]\}])+)
          )
        }ix
      ) do
        match = Regexp.last_match
        prefix = match[:prefix]
        quote = match[:dqvalue] ? '"' : (match[:sqvalue] ? "'" : "")
        value = match[:dqvalue] || match[:sqvalue] || match[:value]
        scheme, rest = value.strip.split(/[ \t]+/, 2)
        placeholder = prefix.include?("[") ? "REDACTED" : "[REDACTED]"
        if scheme.nil? || scheme.empty?
          prefix + quote + value + quote
        elsif rest && !rest.empty? && scheme.match?(/\A[A-Za-z][A-Za-z0-9+.\-]*\z/)
          "#{prefix}#{quote}#{scheme} #{placeholder}#{quote}"
        elsif scheme == "REDACTED" || scheme == "[REDACTED]"
          prefix + quote + placeholder + quote
        else
          prefix + quote + placeholder + quote
        end
      end
      # Bare scheme credentials outside an Authorization key.
      redacted = redacted.gsub(/\b(bearer[ \t]+)[A-Za-z0-9\-._~+\/=]{8,}/i, '\1[REDACTED]')
      redacted = redacted.gsub(
        /\b(basic[ \t]+)(?=[A-Za-z0-9+\/]*[0-9+\/=])[A-Za-z0-9+\/=]{8,}/i,
        '\1[REDACTED]'
      )
      # Flow-mapping values may contain spaces: {X-Api-Key: my secret
      # phrase, User-Agent: clash}. The value runs to the next comma
      # or closing brace; masking one word leaked the rest. Quoted
      # values may contain commas and span lines. A credential key
      # whose value is itself a flow mapping loses the whole mapping.
      redacted = redact_flow_values(
        redacted, "{", "}",
        /(?<![A-Za-z0-9\-_.])(["']?#{KEY_PREFIX}(?:#{SENSITIVE_KEY})["']?[ \t]*[:=][ \t]*)\{/i,
        "[REDACTED]"
      )
      redacted = redacted.gsub(
        %r{([{\[,][ \t]*["']?#{KEY_PREFIX}(?:#{HEADER_KEY}|#{SENSITIVE_KEY})["']?[ \t]*[:=][ \t]*)
           (?![ \t]*(?:\[REDACTED\]|REDACTED(?=[,\]\}])))
           (?:"(?:\\.|[^"\\])*"|'(?:''|[^'])*'|[^,\]}\r\n]+)}ix
      ) { |_match| redacted_replacement(Regexp.last_match(1)) }
      # Line-anchored `key: value` is a YAML mapping entry: the value is
      # the rest of the line and may contain spaces ("api_key: my secret
      # phrase"), so redact to end of line. Inline `key=value` / mid-line
      # `key: value` forms keep token-delimited values below so ordinary
      # text after them survives.
      redacted = redact_mapping_line_values(redacted)
      redacted.gsub(
        /(?<![A-Za-z0-9\-_.])(["']?#{KEY_PREFIX}#{SENSITIVE_KEY}["']?\s*[:=]
          (?:[ \t]*(?:\[[ \t]*)?["']?|\r?\n[ \t]*-[ \t]*["']?))(?!(?:REDACTED\]|\[REDACTED\]))(?![|>][+-]?[0-9]?[ \t]*(?:[#]|\r?\n|\z))#{VALUE}/ix
      ) { |_match| redacted_replacement(Regexp.last_match(1)) }
    end

    # When the matched prefix already consumed the opening bracket of a
    # flow list, the placeholder must not add a second pair of brackets.
    def redacted_replacement(prefix)
      prefix + (prefix.include?("[") ? "REDACTED" : "[REDACTED]")
    end

    # Replaces a credential key's whole flow list/mapping value with
    # the placeholder, however long it is. The prefix regex only finds
    # the key and opening bracket; the value itself is walked by a
    # linear scanner (flow_close_index) that tracks nesting and quoted
    # scalars, so there is no length cap to leak past and no regex
    # backtracking over the value. Balanced values are disjoint and
    # the scan resumes after each one, keeping the pass linear in the
    # text size. An unbalanced value (malformed YAML) is left to the
    # later token passes rather than swallowing the rest of the text,
    # until the unbalanced-scan budget runs out; past that point the
    # fallback masks conservatively instead of leaking later values.
    def redact_flow_values(text, open_char, close_char, prefix_pattern, placeholder)
      # Byte offsets throughout: character indexing (text[index],
      # text[pos...]) rescans from the start of the string whenever
      # it contains multibyte characters, which made a long flow
      # value after an emoji quadratic (96KB took seconds). The
      # prefix pattern only matches ASCII key/bracket text, so
      # matching it against a binary copy yields byte offsets, and
      # every slice boundary sits on an ASCII byte -- no multibyte
      # character is ever split. The original encoding is restored
      # on the way out.
      binary = text.b
      result = String.new(encoding: Encoding::BINARY)
      pos = 0
      # Unbalanced values rescan to end-of-text per match, which is
      # quadratic on crafted input; cap the wasted scanning. Only
      # unbalanced scans count against the budget: a balanced scan
      # is consumed (pos jumps past its close), so balanced values
      # of any total size stay linear and are never cut off.
      scan_budget = 1_000_000
      while (match = prefix_pattern.match(binary, pos))
        bracket = match.end(0) - 1
        if scan_budget <= 0
          # Budget exhausted by malformed/crafted input. Dumping the
          # rest verbatim leaked every later flow secret (the scalar
          # passes only mask a flow value's first item), so fall
          # back conservatively: mask from this bracket to the last
          # close bracket in the text in one step, then keep going;
          # a further match past that close has no close left and
          # masks to end-of-text. Over-redaction here is confined to
          # input that already burned 1MB of unbalanced scanning.
          last_close = binary.rindex(close_char)
          result << binary.byteslice(pos...match.begin(0)) <<
            match[1] << placeholder
          if last_close && last_close > bracket
            pos = last_close + 1
            next
          end
          pos = binary.bytesize
          break
        end
        close_index = flow_close_index(binary, bracket, open_char, close_char)
        if close_index.nil?
          scan_budget -= binary.bytesize - bracket
          result << binary.byteslice(pos...match.end(0))
          pos = match.end(0)
          next
        end
        result << binary.byteslice(pos...match.begin(0)) << match[1] << placeholder
        pos = close_index + 1
      end
      result << binary.byteslice(pos..-1).to_s
      result.force_encoding(text.encoding)
    end

    # Byte index of the bracket matching the one at byte offset
    # `start` in `binary` (an ASCII-8BIT string), or nil when the
    # value never closes. Quoted scalars may contain brackets and
    # span lines; '' and \" escapes are honored. A quote only opens a
    # scalar where YAML allows one to start (after the opening
    # bracket, a comma, or a mapping colon), so an apostrophe inside
    # a plain scalar (don't) does not hide the closing bracket.
    # Scanning bytes is safe for UTF-8 text: every structural byte
    # (brackets, quotes, backslash, comma, colon, whitespace) is
    # ASCII, and ASCII bytes never occur inside a multibyte UTF-8
    # sequence, so emoji/CJK content is never mistaken for structure
    # and getbyte keeps the scan linear.
    def flow_close_index(binary, start, open_char, close_char)
      open_byte = open_char.getbyte(0)
      close_byte = close_char.getbyte(0)
      depth = 0
      quote = nil
      previous = nil
      index = start
      while index < binary.bytesize
        byte = binary.getbyte(index)
        if quote
          if quote == 0x22 && byte == 0x5C # " and \
            index += 2
            next
          elsif byte == quote
            if quote == 0x27 && binary.getbyte(index + 1) == 0x27 # ''
              index += 2
              next
            end
            quote = nil
            previous = byte
          end
        elsif (byte == 0x22 || byte == 0x27) &&
              (previous == 0x5B || previous == 0x7B ||
               previous == 0x2C || previous == 0x3A) # [ { , :
          quote = byte
          previous = byte
        elsif byte == open_byte
          depth += 1
          previous = byte
        elsif byte == close_byte
          depth -= 1
          return index if depth.zero?

          previous = byte
        elsif byte != 0x20 && byte != 0x09 && byte != 0x0D && byte != 0x0A
          previous = byte
        end
        index += 1
      end
      nil
    end

    # A //candidate in running text is a protocol-relative URL only
    # when its authority looks like a host (dotted name, localhost, IP
    # literal) or carries userinfo; //comment stays ordinary text.
    # A single-label intranet host (//host/token/<secret>/...) counts
    # too, but only when the tail carries a credential signal -- a
    # key path segment with a following value, a key=value or matrix
    # segment, a random-looking segment, or a sensitive query/fragment
    # assignment -- so code paths like //src/lib/util stay untouched.
    def protocol_relative_url?(candidate)
      match = candidate[2..-1].to_s.match(%r{\A([^/?#]*)(.*)\z}m)
      authority = match[1]
      tail = match[2]
      return true if authority.include?("@")

      host = authority.sub(/:\d+\z/, "")
      return true if host.start_with?("[") || host == "localhost" ||
                     host.include?(".")
      return false unless host.match?(/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/)
      return false unless tail.start_with?("/")

      path, _separator, query = tail.partition(/[?#]/)
      return true if query.match?(/(?:\A|[&;#])(?:#{SENSITIVE_KEY})=/i)

      segments = path.split("/", -1)
      segments.each_with_index.any? do |segment, index|
        following = segments[index + 1]
        (PATH_KEY_SEGMENT.match?(segment) && following && !following.empty?) ||
          segment.match?(/\A(?:#{SENSITIVE_KEY})[:=]/i) ||
          segment.match?(/;(?:#{SENSITIVE_KEY})=/i) ||
          random_segment?(segment)
      end
    end

    # Line scanner for the YAML block form. A credential key with an
    # empty value owns the following block: list items at its indent or
    # deeper, and any non-empty line indented deeper than the key. A
    # sibling key at the same indent (the next header) ends the block,
    # so `Authorization:` followed by `User-Agent: clash` is untouched.
    # Blank and comment lines inside the block do not end it (YAML
    # ignores them); they are held as pending and only consumed when a
    # further block line follows, so a trailing comment before the next
    # header is left alone. Lines may carry a unified-diff prefix
    # (+/-/space): a + key line is certainly diff output, a "- key:"
    # line is a YAML list mapping, and an unprefixed/indented key line
    # may be plain YAML or a diff context line, so candidates are
    # tested under both readings (block_candidate_forms).
    def redact_block_values(text)
      lines = text.lines
      result = []
      index = 0
      while index < lines.length
        line = lines[index]
        match = line.match(BLOCK_KEY_LINE)
        unless match
          result << line
          index += 1
          next
        end
        value = match[5].to_s.strip
        kind = sensitive_value_kind(value)
        if kind == :flow
          # Flow list/mapping values are owned by the flow passes in
          # .text, which span brackets across lines.
          result << line
          index += 1
          next
        end
        prefix = match[1]
        indent = match[2].length
        mode, key_indent =
          if prefix == "+" || (prefix == "-" && match[2] != " ")
            [:diff, indent]
          elsif prefix == "-"
            # "- token:": list-item mapping, key column is 2.
            [:plain_list, 2]
          else
            [:ambiguous, indent]
          end
        # Authorization/Cookie values are lists of scalars, never a
        # mapping: list items and deeper scalar lines belong to their
        # block, but a deeper mapping line is the next header and is
        # never swallowed. Other credential keys may hold a nested
        # mapping/scalar block in extra. A block scalar body is scalar
        # text whatever it looks like, so mapping-looking body lines
        # are body, not the next header.
        header_key = match[4].match?(/\A(?:#{HEADER_KEY})\z/i)
        # An open quoted scalar owns every line up to its closing
        # quote, whatever the indentation: YAML quoted continuations
        # may sit at column 0 or shallower than the key, and the old
        # deeper-than-key rule leaked exactly those lines. The closing
        # line is located up front so consumption never
        # depends on a candidate line's shape.
        closing_index =
          if kind == :quoted_open
            quoted_closing_index(lines, index + 1, value[0])
          end
        block = []
        pending = []
        cursor = index + 1
        while cursor < lines.length
          candidate = lines[cursor]
          if blank_or_comment_line?(candidate) && kind != :quoted_open
            pending << candidate
            cursor += 1
            next
          end
          belongs =
            if kind == :empty
              block_line?(candidate, mode, key_indent, header_key)
            elsif kind == :quoted_open
              quoted_continuation?(candidate, cursor, index, closing_index,
                                   mode, key_indent)
            else
              # Block-scalar body and plain/quoted scalar continuation
              # lines are indented deeper than the key; a sibling key
              # at the key indent ends the value.
              continuation_line?(candidate, mode, key_indent)
            end
          break unless belongs

          block.concat(pending)
          pending.clear
          block << candidate
          cursor += 1
          # A quoted scalar ends on the line carrying its closing
          # quote; lines after it are ordinary again.
          break if kind == :quoted_open && cursor - 1 == closing_index
        end
        if block.empty?
          # Single-line values are left to the mapping/auth/cookie
          # passes, which know their exact shapes.
          result << line
          index += 1
        else
          result << redacted_key_line(line, match, kind, header_key)
          block.each { |item| result << redact_block_line(item) }
          # Uncommitted pending blank/comment lines are reprocessed as
          # ordinary lines, not swallowed into the block.
          index = cursor - pending.length
        end
      end
      result.join
    end

    # Shape of a credential key's same-line value. :empty owns a YAML
    # block (list/mapping/scalar lines), :block_scalar owns its body,
    # :plain/:quoted own deeper continuation lines, :quoted_open owns
    # lines up to its closing quote, :flow is left to the flow passes.
    def sensitive_value_kind(value)
      return :empty if value.empty? || value.start_with?("#")
      return :block_scalar if value.match?(/\A[|>][+-]?[0-9]?[ \t]*(?:#.*)?\z/)
      return :flow if value.start_with?("[", "{")

      if value.start_with?('"', "'")
        return quoted_value_closed?(value) ? :quoted : :quoted_open
      end

      :plain
    end

    def quoted_value_closed?(value)
      # Same escape-aware scan as continuation lines: a regex here
      # mistook the first half of an '' escape on the key line for
      # the closing quote ('it''s fine' read as closed), leaving the
      # real continuation lines unowned.
      line_closes_quote?(value[1..-1] || "", value[0])
    end

    # How far a never-closed quoted scalar (malformed YAML) may run
    # before the scanner stops consuming its lines, keeping one
    # broken value from redacting the rest of a preview diff. This
    # bounds only the malformed case: a scalar that does close owns
    # every line up to its closing quote, however many (a quoted
    # certificate chain runs well past 100 lines, and the old cap on
    # the closing-quote search leaked everything beyond it).
    QUOTED_CONTINUATION_LIMIT = 100

    # Index of the line carrying the closing quote of a scalar opened
    # before `start`, or nil when no closing quote appears at all.
    # The search is unbounded -- in YAML everything up to the closing
    # quote is scalar content -- and stays cheap: lines without the
    # quote character are rejected by a C-level include? check, and
    # any later quoted key line carries a quote, so the scan cannot
    # run to end-of-text repeatedly. Indentation and diff prefixes
    # are irrelevant: a continuation line may be flush-left, and
    # +/-/space prefixes carry no quote.
    def quoted_closing_index(lines, start, quote)
      (start...lines.length).find do |position|
        line_closes_quote?(lines[position], quote)
      end
    end

    # True when the line contains the scalar's closing quote, honoring
    # YAML escapes: '' inside a single-quoted scalar and \" (or any
    # backslash escape) inside a double-quoted one are content, while
    # a quote after an escaped backslash ("...\\") does close.
    def line_closes_quote?(line, quote)
      return false unless line.include?(quote)

      index = 0
      while index < line.length
        char = line[index]
        if quote == '"' && char == "\\"
          index += 2
          next
        end
        if char == quote
          if quote == "'" && line[index + 1] == "'"
            index += 2
            next
          end
          return true
        end
        index += 1
      end
      false
    end

    # Whether a candidate line belongs to an open quoted scalar. With
    # a closing quote in reach, every line up to it belongs, at any
    # indentation and under any diff prefix. Without one (malformed
    # YAML), lines are still consumed regardless of indentation --
    # the secret may sit flush-left -- but only until a structural
    # boundary (a sibling mapping/list line at or above the key
    # indent, a diff hunk header) or the scan limit, so one broken
    # value cannot swallow the whole diff. A continuation line that
    # itself looks like a sibling mapping is the accepted ambiguity
    # of the never-closed case; valid YAML always closes.
    def quoted_continuation?(line, position, key_index, closing_index, mode, key_indent)
      return position <= closing_index if closing_index
      return false if position - key_index > QUOTED_CONTINUATION_LIMIT
      return false if line.match?(/\A(?:@@|diff --git|--- |\+\+\+ )/)
      # Blank/comment-looking lines are scalar content here, not YAML
      # comments, so they belong even at flush-left.
      return true if blank_or_comment_line?(line)

      block_candidate_forms(line, mode, key_indent).none? do |indent, stripped, _list_only, form_key_indent|
        indent <= form_key_indent &&
          (mapping_line?(stripped) || stripped.start_with?("- ") || stripped == "-")
      end
    end

    def continuation_line?(line, mode, key_indent)
      forms = block_candidate_forms(line, mode, key_indent)
      # A top-level key with no diff prefix and no indent cannot be a
      # diff context line (that carries a leading space), so only the
      # plain reading counts: a sibling "- item" list entry after a
      # scalar value is not its continuation.
      forms = forms.first(1) if mode == :ambiguous && key_indent.zero?
      forms.any? do |indent, _stripped, _list_only, form_key_indent|
        indent > form_key_indent
      end
    end

    # Key line emission when a block/continuation was consumed. Empty
    # and block-scalar keys keep their line (the indicator stays, the
    # body is redacted); header plain/quoted values keep theirs so
    # the auth/cookie passes can still keep the scheme name. Other
    # scalar values are masked whole, quotes preserved.
    def redacted_key_line(line, match, kind, header_key)
      return line if %i[empty block_scalar].include?(kind)
      return line if header_key && %i[plain quoted].include?(kind)

      ending = line[/\r?\n\z/] || ""
      quote = %i[quoted quoted_open].include?(kind) ? match[5].to_s.strip[0] : ""
      "#{match[1]}#{match[2]}#{match[3]}: #{quote}[REDACTED]#{quote}#{ending}"
    end

    # Candidate readings as [indent, stripped, list_only, key_indent].
    # list_only readings are the cross-mode fallback (a plain list item
    # under a diff key line, or a diff list item under a list-mapping
    # key): only list items may belong that way, so a sibling mapping
    # line is never swallowed through the fallback.
    def block_candidate_forms(line, mode, key_indent)
      raw_indent = line[/\A[ \t]*/].length
      stripped = line.strip
      diff_form = lambda do |form_key_indent, list_only|
        if line.start_with?("+", "-")
          rest = line[1..-1] || ""
          [rest[/\A[ \t]*/].length, rest.strip, list_only, form_key_indent]
        elsif raw_indent.positive?
          # Diff context line: the first space is the prefix.
          [raw_indent - 1, stripped, list_only, form_key_indent]
        end
      end
      forms = []
      case mode
      when :diff
        forms << diff_form.call(key_indent, false)
        forms << [raw_indent, stripped, true, key_indent]
      when :plain_list
        forms << [raw_indent, stripped, false, key_indent]
        forms << diff_form.call(key_indent - 1, true)
      else
        forms << [raw_indent, stripped, false, key_indent]
        forms << diff_form.call([key_indent - 1, 0].max, false)
      end
      forms.compact
    end

    def block_line?(line, mode, key_indent, header_key)
      block_candidate_forms(line, mode, key_indent).any? do |indent, stripped, list_only, form_key_indent|
        list_item = stripped.start_with?("- ") || stripped == "-"
        if list_only
          list_item && indent >= form_key_indent
        elsif header_key
          (list_item && indent >= form_key_indent) ||
            (indent > form_key_indent && !mapping_line?(stripped))
        else
          (list_item && indent >= form_key_indent) || indent > form_key_indent
        end
      end
    end

    def mapping_line?(stripped)
      stripped.match?(/\A["']?[^:\s][^:]*:(?:[ \t]|\z)/)
    end

    def blank_or_comment_line?(line)
      stripped = line.strip
      return true if stripped.empty? || stripped.start_with?("#")
      return false unless line.start_with?("+", "-")

      rest = (line[1..-1] || "").strip
      rest.empty? || rest.start_with?("#")
    end

    def blank_line?(body)
      return true if body.strip.empty?
      return false unless body.start_with?("+", "-")

      (body[1..-1] || "").strip.empty?
    end

    def redact_block_line(line)
      ending = line[/\r?\n\z/] || ""
      body = ending.empty? ? line : line[0...-ending.length]
      return line if blank_line?(body)

      # Preserve a leading +/- as a unified-diff prefix. A plain
      # "- item" list line reads the same either way ("- [REDACTED]"),
      # and "- key: value" keeps its key name through the mapping
      # branch, while a diff-removed item ("-  - secret") keeps its
      # original indent and list dash.
      if body.start_with?("+", "-")
        body[0] + redact_block_body(body[1..-1] || "") + ending
      else
        redact_block_body(body) + ending
      end
    end

    def redact_block_body(body)
      if (match = body.match(/\A([ \t]*#[ \t]*)(.+)\z/))
        # A comment committed inside a credential block may carry the
        # secret itself; keep the comment marker, mask the text.
        match[1] + "[REDACTED]"
      elsif (match = body.match(/\A([ \t]*-[ \t]*["']?)(.*)\z/))
        match[1] + "[REDACTED]" + closing_quote(match[2])
      elsif (match = body.match(/\A([ \t]*[^:\s][^:]*:[ \t]*["']?)(.*)\z/))
        match[1] + "[REDACTED]" + closing_quote(match[2])
      else
        body[/\A[ \t]*/] + "[REDACTED]"
      end
    end

    def closing_quote(value)
      quote = value[-1]
      %w[" '].include?(quote) && value.length > 1 ? quote : ""
    end

    # `key: rest of line` at line start (optionally indented / quoted /
    # carrying a unified-diff +/- prefix or any number of name segments
    # like X-Custom-Api-Key / a_b_token). Flow values starting with [ or
    # { are left to the flow pass / structured redaction.
    def redact_mapping_line_values(text)
      text.gsub(
        /^([+\-]?[ \t]*["']?#{KEY_PREFIX}(?:#{SENSITIVE_KEY})["']?[ \t]*:[ \t]+)(?![\[{])([^\r\n]*)/i
      ) do
        prefix = Regexp.last_match(1)
        value = Regexp.last_match(2)
        if value.strip.empty? ||
           value.strip.match?(/\A[|>][+-]?[0-9]?[ \t]*(?:#.*)?\z/)
          # Empty, or a block-scalar indicator whose body the block
          # scanner already redacted: keep the line shape.
          prefix + value
        elsif value.start_with?('"', "'") && value.length > 1 && value.end_with?(value[0])
          "#{prefix}#{value[0]}[REDACTED]#{value[0]}"
        else
          "#{prefix}[REDACTED]"
        end
      end
    end

    # Redacts credential-looking path segments. Conservative rules, in
    # order: (1) the segment after a key segment (/token/xxxx); (2) a
    # `key=value` / `key:value` segment; (3) a segment that looks like a
    # random token on its own -- UUID, JWT, >=32 hex chars, >=20 chars
    # of [A-Za-z0-9_-] mixing upper, lower and digit, or >=24 chars of
    # single-case alphanumerics mixing letter and digit. Matrix
    # parameters (;jsessionid=xxxx) are masked in place first, keeping
    # non-sensitive matrix params. Ordinary names (rules.yaml,
    # my-provider-v2.yaml, 20261220) match none of these.
    # A trailing file extension is kept so the format stays visible.
    # The replacement is bare REDACTED, not [REDACTED]: brackets are not
    # valid in a URI path and would break re-parsing the redacted URL.
    def redact_path(url_string)
      match = url_string.match(%r{\A((?:[A-Za-z][A-Za-z0-9+.\-]*:)?//[^/]+)(/.*)?\z}i)
      return url_string unless match && match[2]

      segments = match[2].split("/", -1).map do |segment|
        segment.gsub(/;((?:#{SENSITIVE_KEY}))=[^;]*/i) do
          ";#{Regexp.last_match(1)}=REDACTED"
        end
      end
      redacted = segments.each_with_index.map do |segment, index|
        base, separator, matrix = segment.partition(";")
        suffix = separator.empty? ? "" : ";#{matrix}"
        previous = index.positive? ? segments[index - 1].partition(";").first : ""
        if PATH_KEY_SEGMENT.match?(previous) && !base.empty?
          redact_segment(base) + suffix
        elsif (pair = base.match(/\A(#{SENSITIVE_KEY})[:=]/i))
          "#{pair[1]}=REDACTED#{suffix}"
        elsif random_segment?(base)
          redact_segment(base) + suffix
        else
          segment
        end
      end
      match[1] + redacted.join("/")
    end

    def redact_segment(segment)
      stem, dot, extension = segment.rpartition(".")
      if !dot.empty? && stem.length >= 8 && extension.match?(/\A[A-Za-z0-9]{1,8}\z/)
        "REDACTED.#{extension}"
      else
        "REDACTED"
      end
    end

    def random_segment?(segment)
      return true if segment.match?(/\A[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\z/) # JWT
      stem = segment.sub(/\.[A-Za-z0-9]{1,8}\z/, "")
      return true if stem.match?(/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/)
      return true if stem.match?(/\A[0-9a-fA-F]{32,}\z/)
      # Single-case letter+digit runs (abc123def456...): at 24+ chars
      # contiguous, an ordinary name is implausible, while hyphenated
      # names (my-provider-rules-v2) stay below/never match this.
      if stem.length >= 24 && stem.match?(/\d/) && stem.match?(/[A-Za-z]/) &&
         (stem.match?(/\A[a-z0-9]+\z/) || stem.match?(/\A[A-Z0-9]+\z/))
        return true
      end
      return false unless stem.length >= 20 && stem.match?(/\A[A-Za-z0-9_-]+\z/)

      stem.match?(/[a-z]/) && stem.match?(/[A-Z]/) && stem.match?(/\d/)
    end
  end
end
