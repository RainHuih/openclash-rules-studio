require_relative "test_helper"
require_relative "../../package/luci-app-openclash-rules-studio/root/usr/libexec/openclash-rules-studio/lib/library_catalog"

class LibraryCatalogTest < Minitest::Test
  README = <<~MARKDOWN
    ## 分类

    |🧪Global|  |  |
    | ---- | ---- | ---- |
    |[示例服务](https://github.com/blackmatrix7/ios_rule_script/tree/master/rule/Clash/ExampleService) |[游戏下载](https://github.com/blackmatrix7/ios_rule_script/tree/master/rule/Clash/Game/GameDownload) |

    |🧪Reject|  |  |
    | ---- | ---- | ---- |
    |[示例服务再次出现](https://github.com/blackmatrix7/ios_rule_script/tree/master/rule/Clash/ExampleService) |
  MARKDOWN

  def setup
    @tmpdir = Dir.mktmpdir("library-catalog-test")
    @cache_path = File.join(@tmpdir, "catalog.json")
    @requests = []
  end

  def teardown
    FileUtils.remove_entry(@tmpdir)
  end

  def test_parses_categories_duplicates_nested_paths_and_variants
    catalog = build_catalog(status: 200, body: README, etag: '"one"')

    result = catalog.fetch

    assert_equal "blackmatrix7/ios_rule_script", result["repository"]
    assert_equal "master", result["branch"]
    assert_equal "2026-11-23T14:00:00Z", result["checked_at"]
    assert_equal 0600, File.stat(@cache_path).mode & 0777
    assert_equal 2, result["categories"].length
    assert_equal 2, result["items"].length

    example_service = result["items"].find { |item| item["name"] == "ExampleService" }
    assert_equal "示例服务", example_service["title"]
    assert_equal %w[global reject], example_service["categories"]
    assert_equal "rule/Clash/ExampleService/ExampleService.yaml", example_service["source_path"]
    assert_equal(
      "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Clash/ExampleService/ExampleService.yaml",
      example_service["standard_url"]
    )
    assert_equal(
      "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/rule/Clash/ExampleService/ExampleService_No_Resolve.yaml",
      example_service["no_resolve_url"]
    )

    nested = result["items"].find { |item| item["name"] == "GameDownload" }
    assert_equal "rule/Clash/Game/GameDownload/GameDownload.yaml", nested["source_path"]
  end

  def test_conditional_304_reuses_the_validated_catalog
    build_catalog(status: 200, body: README, etag: '"one"').fetch
    catalog = build_catalog(status: 304, body: "", etag: '"one"')

    result = catalog.fetch

    assert_equal 2, result["items"].length
    assert_equal [nil, '"one"'], @requests
  end

  def test_network_failure_never_serves_a_stale_catalog
    build_catalog(status: 200, body: README, etag: '"one"').fetch
    attempts = 0
    catalog = OpenclashRulesStudio::LibraryCatalog.new(
      cache_path: @cache_path,
      downloader: lambda do |_etag|
        attempts += 1
        raise OpenclashRulesStudio::LibraryCatalog::DownloadFailed
      end,
      sleeper: ->(_seconds) {}
    )

    error = assert_raises(OpenclashRulesStudio::Conflict) { catalog.fetch }

    assert_equal "catalog_unavailable", error.code
    assert_equal 3, attempts
  end

  def test_transient_download_failure_is_retried_once
    attempts = 0
    downloader = lambda do |_etag|
      attempts += 1
      raise OpenclashRulesStudio::LibraryCatalog::DownloadFailed if attempts == 1

      OpenclashRulesStudio::LibraryCatalog::Response.new(
        status: 200,
        body: README,
        etag: '"two"',
        last_modified: nil
      )
    end
    catalog = OpenclashRulesStudio::LibraryCatalog.new(
      cache_path: @cache_path,
      downloader: downloader,
      sleeper: ->(_seconds) {}
    )

    result = catalog.fetch

    assert_equal 2, result["items"].length
    assert_equal 2, attempts
  end

  def test_empty_or_malformed_catalog_is_an_error
    catalog = build_catalog(status: 200, body: "## 分类\n\nNo rules here", etag: '"empty"')

    error = assert_raises(OpenclashRulesStudio::Conflict) { catalog.fetch }

    assert_equal "catalog_unavailable", error.code
  end

  def test_conditional_request_headers_do_not_split_curl_option_values
    catalog = OpenclashRulesStudio::LibraryCatalog.new(cache_path: @cache_path)
    args = catalog.send(:download_args, '"one"', "/tmp/body", "/tmp/headers")

    max_time = args.index("--max-time")
    header = args.index("--header")
    url = args.index(OpenclashRulesStudio::LibraryCatalog::README_URL)

    assert_equal "20", args[max_time + 1]
    assert_operator(header, :>, max_time)
    assert_operator(header, :<, url)
    assert_equal "If-None-Match: \"one\"", args[header + 1]
  end

  private

  def build_catalog(status:, body:, etag:)
    downloader = lambda do |request_etag|
      @requests << request_etag
      OpenclashRulesStudio::LibraryCatalog::Response.new(
        status: status,
        body: body,
        etag: etag,
        last_modified: "Mon, 23 Nov 2026 13:18:50 GMT"
      )
    end
    OpenclashRulesStudio::LibraryCatalog.new(
      cache_path: @cache_path,
      downloader: downloader,
      clock: -> { Time.utc(2026, 11, 23, 14, 0, 0) }
    )
  end
end
