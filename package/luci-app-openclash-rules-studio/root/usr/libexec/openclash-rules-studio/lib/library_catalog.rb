require_relative "runtime"
require_relative "draft_store"

module OpenclashRulesStudio
  class LibraryCatalog
    REPOSITORY = "blackmatrix7/ios_rule_script"
    BRANCH = "master"
    README_URL = "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/#{BRANCH}/rule/Clash/README.md"
    RAW_BASE = "https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/#{BRANCH}/rule/Clash"
    MAX_BYTES = 128 * 1024
    DOWNLOAD_ATTEMPTS = 3
    CATEGORY_IDS = {
      "📵Advertising" => "advertising",
      "🌏Global" => "global",
      "🌏GlobalMedia" => "global-media",
      "🇨🇳Mainland" => "mainland",
      "🇨🇳MainlandMedia" => "mainland-media",
      "📺Media" => "media",
      "🎮Game" => "game",
      "🍎Apple" => "apple",
      "🗄️Microsoft" => "microsoft",
      "📟Google" => "google",
      "🚫Reject" => "reject",
      "🖥️Other" => "other"
    }.freeze

    Response = Struct.new(:status, :body, :etag, :last_modified, keyword_init: true)
    DownloadFailed = Class.new(StandardError)

    def initialize(cache_path:, downloader: nil, clock: nil, sleeper: nil)
      @cache_path = cache_path
      @downloader = downloader || method(:download)
      @clock = clock || -> { Time.now.utc }
      @sleeper = sleeper || ->(seconds) { sleep(seconds) }
    end

    def fetch
      cached = read_cache
      response = download_with_retries(cached && cached["etag"])
      catalog = case response.status.to_i
                when 304
                  cached && cached["catalog"]
                when 200
                  build_catalog(response)
                end
      raise_unavailable unless catalog && !Array(catalog["items"]).empty?

      checked_at = @clock.call.utc.iso8601
      result = deep_copy(catalog)
      result["checked_at"] = checked_at
      result["updated_at"] = if !response.last_modified.to_s.empty?
                               response.last_modified.to_s
                             elsif cached && !cached["last_modified"].to_s.empty?
                               cached["last_modified"].to_s
                             else
                               checked_at
                             end
      write_cache(result, response.etag || (cached && cached["etag"])) if response.status.to_i == 200
      result
    rescue Conflict
      raise
    rescue StandardError
      raise_unavailable
    end

    private

    def download_with_retries(etag)
      attempt = 0
      begin
        attempt += 1
        @downloader.call(etag)
      rescue DownloadFailed
        raise if attempt >= DOWNLOAD_ATTEMPTS

        @sleeper.call(0.4 * attempt)
        retry
      end
    end

    def build_catalog(response)
      categories = []
      category_names = {}
      items = {}

      current_category = nil
      response.body.to_s.each_line do |raw_line|
        line = raw_line.strip
        if category_header?(line)
          label = line.split("|").reject(&:empty?).first.to_s.strip
          id = category_id(label)
          current_category = id
          unless category_names.key?(id)
            entry = {"id" => id, "label" => label, "count" => 0}
            categories << entry
            category_names[id] = entry
          end
          next
        end

        next unless current_category

        line.scan(/\[([^\]]+)\]\((https:\/\/github\.com\/blackmatrix7\/ios_rule_script\/tree\/master\/rule\/Clash\/[^)]+)\)/) do |title, target|
          source_dir = decode_path(target.split("/tree/master/", 2).last.to_s).sub(%r{/\z}, "")
          next unless source_dir.start_with?("rule/Clash/")

          item = items[source_dir] ||= item_from_path(source_dir, html_unescape(title))
          unless item["categories"].include?(current_category)
            item["categories"] << current_category
            category_names[current_category]["count"] += 1
          end
        end
      end

      {
        "repository" => REPOSITORY,
        "branch" => BRANCH,
        "source_url" => "https://github.com/#{REPOSITORY}",
        "categories" => categories,
        "items" => items.values
      }
    end

    def category_header?(line)
      return false unless line.start_with?("|") && !line.include?("](")

      first = line.split("|")[1].to_s.strip
      return false if first.empty? || first.match?(/\A-+\z/)

      line.split("|")[2..].to_a.all? { |cell| cell.strip.empty? }
    end

    def category_id(label)
      CATEGORY_IDS[label] || label.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-|-\z/, "")
    end

    def item_from_path(source_dir, title)
      name = source_dir.split("/").last.to_s
      file_path = "#{source_dir}/#{name}.yaml"
      {
        "id" => source_dir,
        "name" => name,
        "title" => title.empty? ? name : title,
        "categories" => [],
        "source_path" => file_path,
        "standard_url" => "#{RAW_BASE}/#{file_path.delete_prefix('rule/Clash/')}",
        "no_resolve_url" => "#{RAW_BASE}/#{file_path.delete_prefix('rule/Clash/').sub(/\.yaml\z/, '_No_Resolve.yaml')}"
      }
    end

    def decode_path(value)
      return value unless value.include?("%")

      value.gsub(/%([0-9A-Fa-f]{2})/) { Regexp.last_match(1).to_i(16).chr }
    end

    def html_unescape(value)
      value.to_s
        .gsub("&amp;", "&")
        .gsub("&lt;", "<")
        .gsub("&gt;", ">")
        .gsub("&quot;", '"')
        .gsub("&#39;", "'")
    end

    def read_cache
      return nil unless File.file?(@cache_path)

      JSON.parse(File.read(@cache_path))
    rescue StandardError
      nil
    end

    def write_cache(catalog, etag)
      FileUtils.mkdir_p(File.dirname(@cache_path), mode: 0700)
      payload = {
        "etag" => etag.to_s,
        "last_modified" => catalog["updated_at"].to_s,
        "catalog" => catalog
      }
      temp_path = "#{@cache_path}.tmp.#{Process.pid}.#{rand(1_000_000)}"
      File.open(temp_path, File::WRONLY | File::CREAT | File::EXCL, 0600) do |file|
        file.write(JSON.pretty_generate(payload))
        file.write("\n")
        file.flush
        file.fsync
      end
      File.rename(temp_path, @cache_path)
      File.chmod(0600, @cache_path)
    ensure
      FileUtils.rm_f(temp_path) if temp_path
    end

    def deep_copy(value)
      JSON.parse(JSON.generate(value))
    end

    def download(etag)
      body = Tempfile.new("blackmatrix7-readme")
      headers = Tempfile.new("blackmatrix7-headers")
      args = download_args(etag, body.path, headers.path)
      stdout, _stderr, status = Open3.capture3("curl", *args)
      raise DownloadFailed unless status.success?

      headers.rewind
      body.rewind
      parsed_headers = parse_headers(headers.read)
      Response.new(
        status: stdout.strip.to_i,
        body: body.read,
        etag: parsed_headers["etag"],
        last_modified: parsed_headers["last-modified"]
      )
    rescue Errno::ENOENT, SystemCallError, DownloadFailed
      raise DownloadFailed
    ensure
      body.close! if defined?(body) && body
      headers.close! if defined?(headers) && headers
    end

    def download_args(etag, body_path, headers_path)
      args = [
        "--silent",
        "--show-error",
        "--connect-timeout", "5",
        "--max-time", "20",
        "--max-filesize", MAX_BYTES.to_s,
        "--proto", "=https",
        "--dump-header", headers_path,
        "--output", body_path,
        "--write-out", "%{http_code}"
      ]
      args.concat(["--header", "If-None-Match: #{etag}"]) unless etag.to_s.empty?
      args << README_URL
      args
    end

    def parse_headers(content)
      content.lines.each_with_object({}) do |line, headers|
        key, value = line.split(":", 2)
        next unless value

        headers[key.strip.downcase] = value.strip
      end
    end

    def raise_unavailable
      raise Conflict.new("catalog_unavailable", "blackmatrix7 catalog is unavailable")
    end
  end
end
