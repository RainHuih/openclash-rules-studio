require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/redactor"

class RedactorTest < Minitest::Test
  def test_redacts_provider_userinfo_and_query
    redacted = OpenclashRulesStudio::Redactor.url(
      "https://user:secret@example.com/rules.yaml?token=abc#fragment"
    )

    assert_equal "https://example.com/rules.yaml", redacted
  end

  def test_redacts_common_secret_assignments_in_text
    text = "Authorization: Bearer abc123 password=hunter2 token=xyz"
    redacted = OpenclashRulesStudio::Redactor.text(text)

    refute_includes redacted, "abc123"
    refute_includes redacted, "hunter2"
    refute_includes redacted, "xyz"
    assert_includes redacted, "[REDACTED]"
  end

  def test_invalid_url_is_fully_redacted
    assert_equal "[redacted-url]", OpenclashRulesStudio::Redactor.url("not a url")
  end
end

class RedactorListAndHeaderFormsTest < Minitest::Test
  def redact(text)
    OpenclashRulesStudio::Redactor.text(text)
  end

  def test_redacts_authorization_list_forms
    [
      'header: ["Authorization: Bearer abc123XYZ"]',
      "Authorization: [Bearer abc123XYZ]",
      "Authorization: ['Bearer abc123XYZ']",
      "Authorization:\n  - Bearer abc123XYZ\n  User-Agent: clash",
      "Authorization: Basic dXNlcjpwYXNzd29yZA==",
      "Proxy-Authorization: [Basic dXNlcjpwYXNzd29yZA==]"
    ].each do |text|
      refute_includes redact(text), "abc123XYZ", text
      refute_includes redact(text), "dXNlcjpwYXNzd29yZA==", text
    end
    # An empty Authorization key must not swallow the next header.
    assert_includes redact("Authorization:\n  User-Agent: clash-meta"), "clash-meta"
  end

  def test_redacts_api_key_and_cookie_headers
    refute_includes redact("X-Api-Key: key-abc-123"), "key-abc-123"
    refute_includes redact("x-api-key: [key-abc-123]"), "key-abc-123"
    cookie = redact("Cookie: session=abc123; theme=dark")
    refute_includes cookie, "abc123"
    refute_includes cookie, "dark"
    refute_includes redact("Set-Cookie: sid=zzz999; Path=/; HttpOnly"), "zzz999"
    refute_includes redact('Cookie: ["session=abc123; theme=dark"]'), "abc123"
  end

  def test_redacts_colon_and_compound_key_forms
    text = "token: abc123 password: hunter2 client_secret=xyz789 " \
           "access_token: tok111 api_key: ak999 secret: shh777"
    redacted = redact(text)
    %w[abc123 hunter2 xyz789 tok111 ak999 shh777].each do |secret|
      refute_includes redacted, secret
    end
    json = redact('{"token": "abc123", "client_secret": "xyz789"}')
    refute_includes json, "abc123"
    refute_includes json, "xyz789"
  end

  def test_keeps_ordinary_text
    text = "tokenizer: bert-base tokens: 123 passwordless login, " \
           "Basic authentication failed"
    assert_equal text, redact(text)
  end

  def test_redacts_url_path_token_segments
    url = ->(value) { OpenclashRulesStudio::Redactor.url(value) }
    assert_equal "https://example.com/token/REDACTED/rules.yaml",
                 url.call("https://example.com/token/abc123def/rules.yaml")
    assert_equal "https://example.com/REDACTED/rules.yaml",
                 url.call("https://example.com/aB3dEf7Gh9Jk2Lm4No6Pq8Rs/rules.yaml")
    assert_equal "https://example.com/REDACTED.yaml",
                 url.call("https://example.com/d41d8cd98f00b204e9800998ecf8427e.yaml")
    assert_equal "https://example.com/REDACTED/rules.mrs",
                 url.call("https://example.com/550e8400-e29b-41d4-a716-446655440000/rules.mrs")
    jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9" \
          ".eyJzdWIiOiIxMjM0NTY3ODkwIn0" \
          ".SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
    refute_includes url.call("https://example.com/#{jwt}"), "eyJ"
    # Redaction is idempotent (application.rb compares redacted URLs).
    once = url.call("https://example.com/token/abc123def/rules.yaml")
    assert_equal once, url.call(once)
  end

  def test_keeps_ordinary_url_paths
    url = ->(value) { OpenclashRulesStudio::Redactor.url(value) }
    [
      "https://example.com/my-provider-rules-v2.yaml",
      "https://raw.githubusercontent.com/user/repo/main/rules/classical.yaml",
      "https://example.com/releases/20261220/rules.yaml"
    ].each { |value| assert_equal value, url.call(value) }
  end

  def test_redacts_path_token_inside_text
    redacted = redact("see https://example.com/token/abc123def/rules.yaml?x=1 end")
    refute_includes redacted, "abc123def"
    assert_includes redacted, "https://example.com/token/REDACTED/rules.yaml"
  end
end

class RedactorListFormSecretHeaderTest < Minitest::Test
  def redact(text)
    OpenclashRulesStudio::Redactor.text(text)
  end

  # D2: YAML block-list header values leaked every item.
  def test_redacts_yaml_block_list_secret_headers
    text = "header:\n  X-Api-Key:\n  - secret-one\n  - secret-two\n" \
           "  User-Agent: clash-meta\n"
    redacted = redact(text)
    refute_includes redacted, "secret-one"
    refute_includes redacted, "secret-two"
    assert_includes redacted, "clash-meta"
    assert_includes redacted, "- [REDACTED]"
  end

  def test_redacts_flow_list_secret_headers_all_items
    [
      "X-Api-Key: [secret-one, secret-two]\n",
      "X-Api-Key: [\n  secret-one,\n  secret-two]\n",
      "Authorization: [Bearer aaa111, Bearer bbb222]\n"
    ].each do |text|
      redacted = redact(text)
      refute_includes redacted, "secret-one", text
      refute_includes redacted, "secret-two", text
      refute_includes redacted, "aaa111", text
      refute_includes redacted, "bbb222", text
      assert_includes redacted, "[REDACTED]", text
      refute_includes redacted, "[[REDACTED]]", text
    end
  end

  def test_redacts_secret_key_access_key_auth_session_jwt_credential
    text = "secret_key: abc123\naccess_key: def456\nauth: ghi789\n" \
           "session: jkl012\njwt: mno345\ncredential: pqr678\n"
    redacted = redact(text)
    %w[abc123 def456 ghi789 jkl012 mno345 pqr678].each do |secret|
      refute_includes redacted, secret
    end
    block = redact("secret_key:\n  - abc123\n  - def456\nnext: keep\n")
    refute_includes block, "abc123"
    refute_includes block, "def456"
    assert_includes block, "keep"
    flow = redact("session: [abc123, def456]\n")
    refute_includes flow, "abc123"
    refute_includes flow, "def456"
  end

  def test_sensitive_key_predicate_covers_the_same_names
    %w[
      token secret password passwd api_key apiKey X-Api-Key secret_key
      access_key auth session jwt credential Authorization Cookie
      github_token mySecretKey sessionId
    ].each do |key|
      assert OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
    %w[tokenizer token_count possession author User-Agent header].each do |key|
      refute OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
  end

  def test_list_form_redaction_is_idempotent
    [
      "header:\n  X-Api-Key:\n  - secret-one\n  User-Agent: clash\n",
      "X-Api-Key: [secret-one, secret-two]\n",
      "Cookie:\n  - session=abc123\n  - theme=dark\n",
      "secret_key: abc123\n"
    ].each do |text|
      once = redact(text)
      assert_equal once, redact(once), text
    end
  end

  def test_redacts_mapping_value_with_spaces_to_end_of_line
    redacted = redact("api_key: my secret phrase\nnext: keep\n")
    refute_includes redacted, "secret phrase"
    assert_includes redacted, "next: keep"
  end
end

class RedactorFourthRoundTest < Minitest::Test
  def redact(text)
    OpenclashRulesStudio::Redactor.text(text)
  end

  # B6: unified-diff +/- prefixes must not bypass block-list or
  # mapping-line redaction.
  def test_redacts_diff_prefixed_block_list_and_mapping_lines
    text = "+header:\n+  X-Api-Key:\n+  - secret-one\n+  - secret-two\n" \
           "+  User-Agent: clash-meta\n-  api_key: my secret phrase\n" \
           "+api_key: new secret phrase\n"
    redacted = redact(text)
    refute_includes redacted, "secret-one"
    refute_includes redacted, "secret-two"
    refute_includes redacted, "secret phrase"
    assert_includes redacted, "+  - [REDACTED]"
    assert_includes redacted, "+  User-Agent: clash-meta"
    assert_includes redacted, "-  api_key: [REDACTED]"
    assert_includes redacted, "+api_key: [REDACTED]"
  end

  def test_redacts_diff_mixed_context_added_and_removed_block_items
    text = "   X-Api-Key:\n+  - added-secret\n-  - removed-secret\n" \
           "   User-Agent: clash-meta\n"
    redacted = redact(text)
    refute_includes redacted, "added-secret"
    refute_includes redacted, "removed-secret"
    assert_includes redacted, "+  - [REDACTED]"
    assert_includes redacted, "-  - [REDACTED]"
    assert_includes redacted, "   User-Agent: clash-meta"
  end

  # B7: multi-segment credential key names own their whole block, not
  # just the first item.
  def test_redacts_multi_segment_key_block_lists_all_items
    [
      "header:\n  X-Custom-Api-Key:\n  - secret-one\n  - secret-two\n" \
      "  User-Agent: clash-meta\n",
      "a_b_token:\n  - secret-one\n  - secret-two\nnext: keep\n",
      "+  X-Custom-Api-Key:\n+  - secret-one\n+  - secret-two\n" \
      "+  User-Agent: clash-meta\n"
    ].each do |text|
      redacted = redact(text)
      refute_includes redacted, "secret-one", text
      refute_includes redacted, "secret-two", text
      assert_includes redacted, "clash-meta", text if text.include?("clash-meta")
      assert_includes redacted, "next: keep", text if text.include?("next: keep")
    end
    mapping = redact("X-Custom-Api-Key: single-secret\na_b_token: other-secret\n")
    refute_includes mapping, "single-secret"
    refute_includes mapping, "other-secret"
    ordinary = "my-token-count: 5\ntokenizer: bert-base\ntokens: 123\n"
    assert_equal ordinary, redact(ordinary)
  end

  # B7: blank/comment lines inside a block do not end the scan, but a
  # trailing blank/comment before a sibling key does not swallow it.
  def test_block_scan_continues_across_blank_and_comment_lines
    text = "X-Api-Key:\n  - secret-one\n\n  - secret-two\n" \
           "  # rotate monthly\n  - secret-three\nUser-Agent: clash-meta\n"
    redacted = redact(text)
    %w[secret-one secret-two secret-three].each do |secret|
      refute_includes redacted, secret
    end
    assert_includes redacted, "User-Agent: clash-meta"

    diff = redact("+  X-Api-Key:\n+  - secret-one\n+\n+  - secret-two\n" \
                  "+  # note\n+  - secret-three\n+  User-Agent: clash-meta\n")
    %w[secret-one secret-two secret-three].each do |secret|
      refute_includes diff, secret
    end
    assert_includes diff, "+  User-Agent: clash-meta"

    trailing = redact("X-Api-Key:\n  - secret-one\n\n  # trailing note\n" \
                      "User-Agent: clash-meta\n")
    refute_includes trailing, "secret-one"
    assert_includes trailing, "User-Agent: clash-meta"
  end

  # B8: non-whitelisted Authorization schemes keep the scheme name and
  # mask the whole credential part, not just one word.
  def test_redacts_authorization_any_scheme
    {
      "Authorization: ApiKey abc123secret" => %w[abc123secret],
      "Authorization: Digest username=\"u\", realm=\"r\", nonce=\"n123\", " \
      "response=\"respsecret\", opaque=\"opsecret\"" => %w[respsecret opsecret n123],
      "Authorization: AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261220/" \
      "us-east-1/s3/aws4_request, SignedHeaders=host, Signature=sigsecret" =>
        %w[sigsecret AKIDEXAMPLE],
      "Proxy-Authorization: CustomScheme customsecret" => %w[customsecret],
      "Authorization: baretokensecret" => %w[baretokensecret]
    }.each do |text, secrets|
      redacted = redact(text)
      secrets.each { |secret| refute_includes redacted, secret, text }
      assert_includes redacted, "[REDACTED]", text
      assert_equal redacted, redact(redacted), text
    end
    assert_includes redact("Authorization: ApiKey abc123secret"),
                    "Authorization: ApiKey [REDACTED]"
    json = redact('{"Authorization": "ApiKey jsonsecret", "User-Agent": "clash"}')
    refute_includes json, "jsonsecret"
    assert_includes json, '"User-Agent": "clash"'
    json_digest = redact(
      '{"Authorization": "Digest username=\\"u\\", response=\\"respsecret\\""}'
    )
    refute_includes json_digest, "respsecret"
    yaml_digest = redact(
      "Authorization: 'Digest username=\"u\", response=\"respsecret\"'\n"
    )
    refute_includes yaml_digest, "respsecret"
    # An empty Authorization value stays empty and does not swallow
    # the following header.
    assert_equal "Authorization:\nUser-Agent: clash",
                 redact("Authorization:\nUser-Agent: clash")
    refute_includes redact("Authorization:  \nnext: keep"), "[REDACTED]"
  end

  # B8: uppercase schemes, non-http schemes and protocol-relative URLs
  # lose userinfo/query; ordinary URLs and //comments survive.
  def test_redacts_url_userinfo_any_scheme_and_protocol_relative
    text = "a HTTPS://user:httppass@example.com/rules.yaml?token=abc " \
           "b ftp://user:ftppass@ftp.example.com/pub/rules.yaml " \
           "c socks5://user:sockspass@proxy.example.com:1080 " \
           "d //user:relpass@example.com/token/abc123def/rules.yaml?x=1 end"
    redacted = redact(text)
    %w[httppass ftppass sockspass relpass abc123def token=abc].each do |secret|
      refute_includes redacted, secret
    end
    assert_includes redacted, "https://example.com/rules.yaml"
    assert_includes redacted, "ftp://ftp.example.com/pub/rules.yaml"
    assert_includes redacted, "socks5://proxy.example.com:1080"
    assert_includes redacted, "//example.com/token/REDACTED/rules.yaml"

    url = ->(value) { OpenclashRulesStudio::Redactor.url(value) }
    assert_equal "ftp://ftp.example.com/pub/rules.yaml",
                 url.call("ftp://user:ftppass@ftp.example.com/pub/rules.yaml")
    assert_equal "socks5://proxy.example.com:1080",
                 url.call("socks5://user:sockspass@proxy.example.com:1080")
    assert_equal "//example.com/rules.yaml",
                 url.call("//user:relpass@example.com/rules.yaml?token=abc")
    assert_equal "https://example.com/rules.yaml",
                 url.call("HTTPS://user:httppass@example.com/rules.yaml?token=abc")

    ordinary = "see ftp://ftp.example.com/pub/rules.yaml and " \
               "//example.com/rules.yaml //comment here"
    assert_equal ordinary, redact(ordinary)
    bracketed = "[https://example.com/rules.yaml] https://[::1]/rules.yaml"
    assert_equal bracketed, redact(bracketed)
    assert_equal "//localhost:8080/rules.yaml",
                 redact("//localhost:8080/rules.yaml?token=abc")
  end

  # Extra credential key names: pwd/passphrase/bearer/access_key_id/
  # auth_header in mapping, inline, block and flow forms.
  def test_redacts_pwd_passphrase_bearer_access_key_id_auth_header
    mapping = redact(
      "pwd: pwdsecret\npassphrase: phrase secret words\n" \
      "bearer: bearersecret\naccess_key_id: AKIDSECRET\n" \
      "auth_header: ApiKey headersecret\nnext: keep\n"
    )
    %w[pwdsecret bearersecret AKIDSECRET headersecret].each do |secret|
      refute_includes mapping, secret
    end
    refute_includes mapping, "secret words"
    assert_includes mapping, "next: keep"

    inline = redact("pwd=pwdsecret passphrase=phrasesecret " \
                    "bearer=bearersecret access_key_id=AKIDSECRET " \
                    "auth_header=ApiKey headersecret")
    %w[pwdsecret phrasesecret bearersecret AKIDSECRET headersecret].each do |secret|
      refute_includes inline, secret
    end

    block = redact("passphrase:\n  - phrasesecret1\n\n  - phrasesecret2\nnext: keep\n")
    refute_includes block, "phrasesecret1"
    refute_includes block, "phrasesecret2"
    assert_includes block, "next: keep"

    flow = redact("access_key_id: [idsecret1, idsecret2]\n")
    refute_includes flow, "idsecret1"
    refute_includes flow, "idsecret2"

    %w[pwd passphrase bearer access_key_id accessKeyId auth_header authHeader].each do |key|
      assert OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
    %w[pwdless bearers auth_headers].each do |key|
      refute OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
  end
end

class RedactorFifthRoundTest < Minitest::Test
  def redact(text)
    OpenclashRulesStudio::Redactor.text(text)
  end

  # B2: block-scalar bodies (PEM etc.) are redacted whole, not just
  # the indicator line.
  def test_redacts_block_scalar_bodies
    text = "private-key: |\n  -----BEGIN PRIVATE KEY-----\n" \
           "  MIIBsecretbodyline\n  -----END PRIVATE KEY-----\nnext: keep\n"
    redacted = redact(text)
    refute_includes redacted, "MIIBsecretbodyline"
    refute_includes redacted, "BEGIN PRIVATE KEY"
    assert_includes redacted, "private-key: |"
    assert_includes redacted, "next: keep"
    assert_equal redacted, redact(redacted)

    folded = redact("X-Api-Key: >-\n  foldedsecretline\nnext: keep\n")
    refute_includes folded, "foldedsecretline"
    assert_includes folded, "next: keep"

    diff = redact("+private-key: |\n+  pemsecretline\n+next: keep\n")
    refute_includes diff, "pemsecretline"
    assert_includes diff, "+next: keep"

    # A sibling list item after the body is not part of the scalar.
    sibling = redact("private-key: |\n  pemsecretline\n- siblingitem\n")
    refute_includes sibling, "pemsecretline"
    assert_includes sibling, "- siblingitem"
  end

  # B2: quoted and plain multi-line scalar continuations are redacted
  # whole; sibling keys at the key indent are not swallowed.
  def test_redacts_multiline_quoted_and_plain_values
    [
      "api_key: \"first part\n  secondsecretpart\"\nnext: keep\n",
      "api_key: 'first part\n  secondsecretpart'\nnext: keep\n",
      "api_key: first part\n  secondsecretpart\nnext: keep\n",
      "+api_key: first part\n+  secondsecretpart\n+next: keep\n",
      "-api_key: \"first part\n-  secondsecretpart\"\n-next: keep\n"
    ].each do |text|
      redacted = redact(text)
      refute_includes redacted, "secondsecretpart", text
      assert_includes redacted, "keep", text
      assert_equal redacted, redact(redacted), text
    end

    sibling = redact("extra:\n  api_key: abcsecret\n  url: keepme\n")
    refute_includes sibling, "abcsecret"
    assert_includes sibling, "url: keepme"
    list_sibling = redact("- api_key: abcsecret\n- other: keepme\n")
    refute_includes list_sibling, "abcsecret"
    assert_includes list_sibling, "other: keepme"

    auth = redact(
      "Authorization: Digest username=\"u\",\n  response=\"respsecret\"\nnext: keep\n"
    )
    refute_includes auth, "respsecret"
    assert_includes auth, "Digest"
    assert_includes auth, "next: keep"
  end

  # B2: flow-mapping values with spaces are redacted whole.
  def test_redacts_flow_mapping_values_with_spaces
    flow = redact("header: {X-Api-Key: my secret phrase, User-Agent: clash}\n")
    refute_includes flow, "secret phrase"
    assert_includes flow, "User-Agent: clash"
    assert_equal flow, redact(flow)

    quoted = redact('{"api_key": "my secret, phrase", "other": "keep"}')
    refute_includes quoted, "secret"
    refute_includes quoted, "phrase"
    assert_includes quoted, '"other": "keep"'
    assert_equal quoted, redact(quoted)

    nested = redact("api_key: {value: my secret phrase}\n")
    refute_includes nested, "secret phrase"
  end

  # B3: camelCase compound credential keys redact in text exactly as
  # sensitive_key? recognizes them structured.
  def test_redacts_camel_case_compound_keys_in_text
    text = "mySecretKey: camelSecret1\ngithubToken: camelSecret2\n" \
           "xApiKey: camelSecret3\nsecretAccessKey: camelSecret4\nnext: keep\n"
    redacted = redact(text)
    %w[camelSecret1 camelSecret2 camelSecret3 camelSecret4].each do |secret|
      refute_includes redacted, secret
    end
    assert_includes redacted, "next: keep"

    inline = redact("x githubToken=inlineSecret y mySecretKey: otherSecret z")
    refute_includes inline, "inlineSecret"
    refute_includes inline, "otherSecret"

    block = redact("mySecretKey:\n  - secret-one\n  - secret-two\nnext: keep\n")
    refute_includes block, "secret-one"
    refute_includes block, "secret-two"
    assert_includes block, "next: keep"

    flow = redact("{githubToken: flow secret phrase, other: keep}\n")
    refute_includes flow, "secret phrase"
    assert_includes flow, "other: keep"

    %w[mySecretKey githubToken xApiKey secretAccessKey].each do |key|
      assert OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
    ordinary = "possession: mine\ntokenizer: bert-base\nauthor: hugh\n"
    assert_equal ordinary, redact(ordinary)
  end

  # B4: enumerated compound credential names, in both text and
  # structured forms; public-key and other bare *-key names survive.
  def test_redacts_enumerated_compound_credential_names
    names = %w[
      pre-shared-key session-key master-key encryption-key signing-key
      client-key auth-code access-code password_hash token_value
      api_key_value
    ]
    text = names.map { |name| "#{name}: #{name}secretvalue" }.join("\n") +
           "\npublic-key: publicvalue\nsort-key: name\nnext: keep\n"
    redacted = redact(text)
    names.each do |name|
      refute_includes redacted, "#{name}secretvalue", name
      assert OpenclashRulesStudio::Redactor.sensitive_key?(name), name
    end
    assert_includes redacted, "public-key: publicvalue"
    assert_includes redacted, "sort-key: name"
    assert_includes redacted, "next: keep"
    refute OpenclashRulesStudio::Redactor.sensitive_key?("public-key")
    refute OpenclashRulesStudio::Redactor.sensitive_key?("sort-key")

    block = redact("master-key:\n  - secret-one\n  - secret-two\nnext: keep\n")
    refute_includes block, "secret-one"
    refute_includes block, "secret-two"
    inline = redact("x pre-shared-key=psksecret y auth-code=authcodesecret z")
    refute_includes inline, "psksecret"
    refute_includes inline, "authcodesecret"
  end

  # B4: dotted credential keys own their whole block list.
  def test_redacts_dotted_key_block_lists_all_items
    redacted = redact("custom.api-key:\n  - secret-one\n  - secret-two\nnext: keep\n")
    refute_includes redacted, "secret-one"
    refute_includes redacted, "secret-two"
    assert_includes redacted, "next: keep"
    assert OpenclashRulesStudio::Redactor.sensitive_key?("custom.api-key")

    mapping = redact("custom.api-key: dotsecret\nnext: keep\n")
    refute_includes mapping, "dotsecret"
    assert_includes mapping, "next: keep"
  end
end

class RedactorSixthRoundTest < Minitest::Test
  def redact(text)
    OpenclashRulesStudio::Redactor.text(text)
  end

  # Blocking: YAML quoted-scalar continuations may sit flush-left or
  # shallower than the key; the deeper-than-key rule leaked them.
  def test_redacts_low_indent_quoted_continuations
    [
      "header:\n  X-Api-Key: 'first\nsecond-secret'\n  User-Agent: clash\n",
      "header:\n  X-Api-Key: \"first\nsecond-secret\"\n  User-Agent: clash\n",
      "header:\n    X-Api-Key: 'first\n  second-secret'\n    User-Agent: clash\n",
      "X-Api-Key: 'first\nsecond-secret'\nnext: keep\n",
      "+  X-Api-Key: 'first\n+second-secret'\n+  User-Agent: clash\n",
      "-  X-Api-Key: 'first\n-second-secret'\n-  User-Agent: clash\n",
      "   X-Api-Key: 'first\n second-secret'\n   User-Agent: clash\n",
      "- X-Api-Key: 'first\nsecond-secret'\n- other: keep\n",
      "X-Api-Key: 'first\n\n# comment-secret\nsecond-secret'\nnext: keep\n",
      "Authorization: \"Bearer first\nsecond-secret\"\nnext: keep\n"
    ].each do |text|
      redacted = redact(text)
      refute_includes redacted, "second-secret", text
      refute_includes redacted, "comment-secret", text
      assert_includes redacted, "clash", text if text.include?("clash")
      assert_includes redacted, "keep", text if text.include?("keep")
      assert_equal redacted, redact(redacted), text
    end
  end

  # '' and \" are content, not the closing quote -- on the key line,
  # in a continuation, and at end of line. A quote after an escaped
  # backslash does close, so the sibling after it survives.
  def test_quoted_continuation_escapes
    [
      "X-Api-Key: 'it''s fine\nsecond-secret'\nnext: keep\n",
      "X-Api-Key: 'first\nit''s second-secret\nthird-secret'\nnext: keep\n",
      "X-Api-Key: 'first\nsecond-secret''\nthird-secret'\nnext: keep\n",
      "X-Api-Key: \"say \\\"hi\\\" fine\nsecond-secret\"\nnext: keep\n",
      "X-Api-Key: \"first\nsay \\\"hi\\\" second-secret\nthird-secret\"\nnext: keep\n"
    ].each do |text|
      redacted = redact(text)
      refute_includes redacted, "second-secret", text
      refute_includes redacted, "third-secret", text
      assert_includes redacted, "next: keep", text
      assert_equal redacted, redact(redacted), text
    end

    closed = redact("X-Api-Key: \"first\nsecond-secret\\\\\"\nnext: keep\n")
    refute_includes closed, "second-secret"
    assert_includes closed, "next: keep"
  end

  # A never-closed quoted value (malformed YAML) still loses its
  # flush-left continuation lines, but stops at a sibling mapping or
  # a diff hunk header instead of swallowing the rest of the diff,
  # and the scan is bounded.
  def test_unclosed_quoted_value_stops_at_structure
    redacted = redact(
      "X-Api-Key: 'first\nsecond-secret\nnext: keep\nother: also-keep\n"
    )
    refute_includes redacted, "second-secret"
    assert_includes redacted, "next: keep"
    assert_includes redacted, "other: also-keep"

    diff = redact("+X-Api-Key: 'first\n+second-secret\n@@ -1,2 +1,2 @@\n+next: keep\n")
    refute_includes diff, "second-secret"
    assert_includes diff, "@@ -1,2 +1,2 @@"
    assert_includes diff, "+next: keep"

    long = +"X-Api-Key: 'first\n"
    105.times { |i| long << format("filler-secret-%03d\n", i + 1) }
    long << "after-limit: keep\n"
    bounded = redact(long)
    refute_includes bounded, "filler-secret-001"
    refute_includes bounded, "filler-secret-100"
    assert_includes bounded, "after-limit: keep"
  end

  # Flow values past the old 4096-char regex cap leaked every later
  # item; the linear scanner has no cap and tracks nesting/quotes.
  def test_redacts_long_and_nested_flow_values
    long_list = redact("X-Api-Key: [#{'a' * 5000}, second-secret]\nnext: keep\n")
    refute_includes long_list, "second-secret"
    assert_includes long_list, "next: keep"
    assert_equal long_list, redact(long_list)

    long_map = redact("api_key: {#{'a' * 5000}: x, other: second-secret}\nnext: keep\n")
    refute_includes long_map, "second-secret"
    assert_includes long_map, "next: keep"

    [
      "X-Api-Key: [[nested], second-secret]\nnext: keep\n",
      "X-Api-Key: [\"a]b\", second-secret]\nnext: keep\n",
      "X-Api-Key: ['a]b', second-secret]\nnext: keep\n",
      "X-Api-Key: [don't, second-secret]\nnext: keep\n",
      "api_key: {value: {nested: x}, other: second-secret}\nnext: keep\n",
      "X-Api-Key: [\n  #{'a' * 5000},\n  second-secret]\nnext: keep\n"
    ].each do |text|
      redacted = redact(text)
      refute_includes redacted, "second-secret", text
      assert_includes redacted, "next: keep", text
      assert_equal redacted, redact(redacted), text
    end
  end

  # Character indexing rescanned from the string start whenever the
  # text held multibyte characters, so a long flow value after an
  # emoji prefix was quadratic (96KB ~3.3s, 240KB ~20s). The byte
  # scanner must stay linear and still redact correctly, including
  # emoji/CJK inside the value and quoted brackets. The time bound
  # is deliberately loose (fixed code runs in well under a second)
  # so slow CI does not flake.
  def test_long_flow_value_after_emoji_prefix_is_fast
    text = "🌐🇺🇸 Example Group\n" \
           "X-Api-Key: [#{'a' * 240_000}, 🌐🇺🇸, \"a]b\", second-secret]\n" \
           "next: keep\n"
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    redacted = redact(text)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 5.0,
                    "flow redaction took #{elapsed.round(2)}s (quadratic?)"
    refute_includes redacted, "second-secret"
    assert_includes redacted, "🌐🇺🇸 Example Group"
    assert_includes redacted, "X-Api-Key: [REDACTED]"
    assert_includes redacted, "next: keep"
    assert_equal Encoding::UTF_8, redacted.encoding
    assert redacted.valid_encoding?
    assert_equal redacted, redact(redacted)
  end

  # url_redacted? is true only when .url strips something; scheme
  # case and default-port normalization strip nothing.
  def test_url_redacted_predicate
    redacted = ->(value) { OpenclashRulesStudio::Redactor.url_redacted?(value) }
    refute redacted.call("https://example.com/rules.yaml")
    refute redacted.call("HTTPS://example.com/rules.yaml")
    refute redacted.call("https://example.com:443/rules.yaml")
    refute redacted.call("https://example.com:8443/rules.yaml")
    assert redacted.call("https://example.com/rules.yaml?token=abc")
    assert redacted.call("https://example.com/rules.yaml#fragment")
    assert redacted.call("https://user:pass@example.com/rules.yaml")
    assert redacted.call("https://example.com/token/abc123def/rules.yaml")
    assert redacted.call("not a url")
  end
end

class RedactorSeventhRoundTest < Minitest::Test
  def redact(text)
    OpenclashRulesStudio::Redactor.text(text)
  end

  def url(value)
    OpenclashRulesStudio::Redactor.url(value)
  end

  # B1: uuid/psk/auth-str/pass/x-signature/consumer_key and the
  # spaced "api key" name redact in mapping, inline, block, flow and
  # JSON forms, and sensitive_key? agrees; lookalike ordinary keys
  # survive.
  def test_redacts_uuid_psk_auth_str_pass_x_signature_consumer_key_api_key
    secrets = %w[
      uuidsecret psksecret authstrsecret passsecret sigsecret
      consumersecret apikeysecret
    ]
    mapping = redact(
      "uuid: uuidsecret\npsk: psksecret\nauth-str: authstrsecret\n" \
      "pass: passsecret\nx-signature: sigsecret\n" \
      "consumer_key: consumersecret\napi key: apikeysecret\nnext: keep\n"
    )
    secrets.each { |secret| refute_includes mapping, secret }
    assert_includes mapping, "next: keep"
    assert_equal mapping, redact(mapping)

    inline = redact(
      "x uuid=uuidsecret psk=psksecret auth-str=authstrsecret " \
      "pass=passsecret x-signature=sigsecret " \
      "consumer_key=consumersecret api key=apikeysecret y"
    )
    secrets.each { |secret| refute_includes inline, secret }

    block = redact("uuid:\n  - uuidsecret1\n  - uuidsecret2\nnext: keep\n")
    refute_includes block, "uuidsecret1"
    refute_includes block, "uuidsecret2"
    assert_includes block, "next: keep"

    flow = redact("psk: [psksecret1, psksecret2]\n")
    refute_includes flow, "psksecret1"
    refute_includes flow, "psksecret2"

    json = redact('{"api key": "apikeysecret", "other": "keep"}')
    refute_includes json, "apikeysecret"
    assert_includes json, '"other": "keep"'

    camel = redact(
      "authStr: authstrsecret\nxSignature: sigsecret\n" \
      "consumerKey: consumersecret\nnext: keep\n"
    )
    %w[authstrsecret sigsecret consumersecret].each do |secret|
      refute_includes camel, secret
    end
    assert_includes camel, "next: keep"

    %w[
      uuid psk auth-str authStr pass db_pass x-signature xSignature
      consumer_key consumerKey
    ].each do |key|
      assert OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
    assert OpenclashRulesStudio::Redactor.sensitive_key?("api key")
    assert OpenclashRulesStudio::Redactor.sensitive_key?("API Key")

    ordinary = "passwordless login\npassage: open\ncompass: north\n" \
               "uuids: 3\napi keys: 3\n"
    assert_equal ordinary, redact(ordinary)
    %w[passwordless passage compass uuids].each do |key|
      refute OpenclashRulesStudio::Redactor.sensitive_key?(key), key
    end
  end

  # B2: auth/session/bearer/credential/passwd/pwd/jwt path segments
  # name the following segment as a credential (plus the B1 names
  # that belong in a path).
  def test_redacts_credential_path_key_segments
    %w[
      auth session bearer credential credentials passwd pwd jwt
      passphrase uuid psk consumer-key x-signature auth-str
    ].each do |segment|
      assert_equal "https://example.com/#{segment}/REDACTED/rules.yaml",
                   url("https://example.com/#{segment}/pathsecret/rules.yaml"),
                   segment
    end
    refute_includes(
      redact("see https://example.com/session/pathsecret/rules.yaml end"),
      "pathsecret"
    )
    once = url("https://example.com/auth/pathsecret/rules.yaml")
    assert_equal once, url(once)
  end

  # B2: ;jsessionid= matrix parameters are masked in place, keeping
  # non-sensitive matrix params and the rest of the path.
  def test_redacts_jsessionid_matrix_parameter
    assert_equal "https://example.com/app/page;jsessionid=REDACTED/rules.yaml",
                 url("https://example.com/app/page;jsessionid=matrixsecret/rules.yaml")
    assert_equal "https://example.com/app/page;jsessionid=REDACTED",
                 url("https://example.com/app/page;jsessionid=matrixsecret")
    assert_equal "https://example.com/app/page;JSESSIONID=REDACTED;theme=dark",
                 url("https://example.com/app/page;JSESSIONID=matrixsecret;theme=dark")
    assert_equal "https://example.com/app;token=REDACTED/rules.yaml",
                 url("https://example.com/app;token=matrixsecret/rules.yaml")
    assert OpenclashRulesStudio::Redactor.url_redacted?(
      "https://example.com/app/page;jsessionid=matrixsecret"
    )
    refute_includes(
      redact("see https://example.com/app/page;jsessionid=matrixsecret end"),
      "matrixsecret"
    )
    refute_includes redact("x jsessionid=matrixsecret y"), "matrixsecret"
    once = url("https://example.com/app/page;jsessionid=matrixsecret/rules.yaml")
    assert_equal once, url(once)
  end

  # B3: a protocol-relative URL on a single-label intranet host is
  # still a URL when its tail carries a credential; //comment and
  # ordinary code paths stay untouched.
  def test_redacts_protocol_relative_single_label_host_credentials
    redacted = redact(
      "a //host/token/pathsecret/rules.yaml " \
      "b //intranet/session/pathsecret2/rules.yaml " \
      "c //host:8080/token/pathsecret3/rules.yaml " \
      "d //host/rules.yaml?token=querysecret end"
    )
    %w[pathsecret pathsecret2 pathsecret3 querysecret].each do |secret|
      refute_includes redacted, secret
    end
    assert_includes redacted, "//host/token/REDACTED/rules.yaml"
    assert_includes redacted, "//intranet/session/REDACTED/rules.yaml"
    assert_includes redacted, "//host:8080/token/REDACTED/rules.yaml"
    assert_includes redacted, "//host/rules.yaml"

    ordinary = "//comment here //src/lib/util //host/rules.yaml"
    assert_equal ordinary, redact(ordinary)
  end

  # Residual: a credential key with more than eight prefix segments
  # (separator or camelCase) redacts in mapping, inline and block
  # forms; a long ordinary key ending in -token-count survives.
  def test_redacts_key_with_more_than_eight_prefix_segments
    long_key = "one-two-three-four-five-six-seven-eight-nine-ten-token"
    mapping = redact("#{long_key}: longsecret\nnext: keep\n")
    refute_includes mapping, "longsecret"
    assert_includes mapping, "next: keep"

    refute_includes redact("x #{long_key}=longsecret y"), "longsecret"

    block = redact("#{long_key}:\n  - longsecret1\n  - longsecret2\nnext: keep\n")
    refute_includes block, "longsecret1"
    refute_includes block, "longsecret2"
    assert_includes block, "next: keep"

    camel = redact("aBcDeFgHiJkLmNoPqRsTuToken: camelsecret\nnext: keep\n")
    refute_includes camel, "camelsecret"
    assert_includes camel, "next: keep"

    ordinary = "one-two-three-four-five-six-seven-eight-nine-ten-token-count: 5\n"
    assert_equal ordinary, redact(ordinary)
  end

  # Residual: a 24-char single-case letter+digit path segment is a
  # random token even without mixed case; hyphenated ordinary names
  # survive.
  def test_redacts_24_char_single_case_path_token
    lower = "abc123def456ghi789jkl012"
    assert_equal 24, lower.length
    assert_equal "https://example.com/REDACTED/rules.yaml",
                 url("https://example.com/#{lower}/rules.yaml")
    assert_equal "https://example.com/REDACTED.yaml",
                 url("https://example.com/#{lower}.yaml")
    upper = "ABC123DEF456GHI789JKL012"
    assert_equal "https://example.com/REDACTED/rules.yaml",
                 url("https://example.com/#{upper}/rules.yaml")

    ordinary = "https://example.com/provider-rules-20261220.yaml"
    assert_equal ordinary, url(ordinary)
    refute_includes redact("see //host/#{lower}/rules.yaml end"), lower
  end

  # Residual: exhausting the unbalanced flow-scan budget must not
  # dump the rest of the text verbatim and leak a later flow secret.
  def test_flow_scan_budget_exhaustion_does_not_leak_later_secret
    text = "token: [#{'a' * 1_050_000}\n" \
           "api_key: [secret-one, secret-two]\nnext: keep\n"
    redacted = redact(text)
    refute_includes redacted, "secret-one"
    refute_includes redacted, "secret-two"
    assert_includes redacted, "api_key: [REDACTED]"
    assert_includes redacted, "next: keep"
  end

  # A balanced flow value larger than the scan budget is consumed
  # linearly and redacted normally, not cut off.
  def test_long_balanced_flow_value_is_not_cut_off_by_scan_budget
    text = "X-Api-Key: [#{'a' * 1_050_000}, second-secret]\nnext: keep\n"
    redacted = redact(text)
    refute_includes redacted, "second-secret"
    assert_includes redacted, "X-Api-Key: [REDACTED]"
    assert_includes redacted, "next: keep"
  end

  # Residual: a quoted scalar that closes after more than 100 lines
  # owns every line up to its closing quote.
  def test_redacts_quoted_continuation_beyond_100_lines
    ["'", '"'].each do |quote|
      text = +"X-Api-Key: #{quote}first\n"
      150.times { |i| text << format("filler-line-%03d\n", i + 1) }
      text << "last-secret#{quote}\nnext: keep\n"
      redacted = redact(text)
      refute_includes redacted, "last-secret", quote
      refute_includes redacted, "filler-line-150", quote
      assert_includes redacted, "next: keep", quote
      assert_equal redacted, redact(redacted), quote
    end
  end
end
