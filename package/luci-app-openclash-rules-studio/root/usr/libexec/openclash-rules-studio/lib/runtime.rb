require "yaml"

# Rule files routinely contain emoji/Chinese policy-group names. Under a C
# locale Ruby's default external encoding is US-ASCII and parsing those files
# raises Encoding::CompatibilityError, so pin UTF-8 before anything reads.
begin
  Encoding.default_external = Encoding::UTF_8
rescue StandardError
  nil
end

unless ENV["RULES_STUDIO_FORCE_COMPAT"] == "1"
  %w[
    digest
    fileutils
    json
    ipaddr
    net/http
    open3
    resolv
    securerandom
    set
    tempfile
    time
    uri
  ].each do |library|
    begin
      require library
    rescue LoadError
      nil
    end
  end
end

module OpenclashRulesStudio
  module Runtime
    module_function

    def random_bytes(length)
      File.open("/dev/urandom", "rb") { |file| file.read(length) }
    end

    def random_hex(length)
      random_bytes((length + 1) / 2).unpack("H*").first[0, length]
    end

    def redact_url(value)
      parsed = URI.parse(value.to_s)
      return "[redacted-url]" unless parsed.is_a?(URI::HTTP) && parsed.host

      parsed.user = nil
      parsed.password = nil
      parsed.query = nil
      parsed.fragment = nil
      parsed.to_s
    rescue URI::InvalidURIError
      "[redacted-url]"
    end

    # Escape one URL path segment (a provider name in the Mihomo
    # controller API). Unreserved bytes pass through, except that
    # a segment consisting solely of "." or ".." has its dots
    # encoded too: left bare, HTTP clients/servers apply
    # dot-segment removal and "/providers/rules/.." collapses to
    # "/providers/", a different endpoint than the one intended.
    # Names merely containing dots ("my.list", "...") are not dot
    # segments and stay readable.
    def encode_path_segment(value)
      segment = value.to_s
      return "%2E" if segment == "."
      return "%2E%2E" if segment == ".."

      segment.b.gsub(/[^A-Za-z0-9._~-]/) { |byte| format("%%%02X", byte.ord) }
    end

    # Alias-expansion budget over the Psych AST, mirroring
    # FileEditor.load_yaml: a few hundred bytes of nested anchors
    # must not expand into gigabytes in provider/config parsing.
    def check_yaml_budget(source)
      return unless defined?(Psych) && Psych.respond_to?(:parse_stream)

      anchors = {}
      anchor_depths = {}
      in_progress = {}
      walk = lambda do |node, depth|
        raise ArgumentError, "yaml nesting too deep" if depth > MAX_YAML_DEPTH

        cost = 1
        expanded_depth = depth
        case node
        when Psych::Nodes::Scalar
          cost += node.value.to_s.bytesize / 16
          if node.anchor
            anchors[node.anchor] = cost
            anchor_depths[node.anchor] = 0
          end
        when Psych::Nodes::Alias
          # Unknown or still-being-defined anchor: cyclic/self
          # reference, which safe_load would turn into a cyclic
          # object graph downstream code cannot handle.
          raise ArgumentError, "yaml alias cycle" if in_progress[node.anchor] || !anchors.key?(node.anchor)

          cost += anchors[node.anchor]
          expanded_depth = depth + anchor_depths[node.anchor]
          raise ArgumentError, "yaml nesting too deep" if expanded_depth > MAX_YAML_DEPTH
        when Psych::Nodes::Sequence, Psych::Nodes::Mapping
          in_progress[node.anchor] = true if node.anchor
          child_depth = 0
          node.children.each do |child|
            child_cost, child_expanded = walk.call(child, depth + 1)
            cost += child_cost
            child_depth = [child_depth, child_expanded - depth].max
          end
          in_progress.delete(node.anchor) if node.anchor
          if node.anchor
            anchors[node.anchor] = cost
            anchor_depths[node.anchor] = child_depth
          end
          expanded_depth = depth + child_depth
        when Psych::Nodes::Document
          if node.root
            child_cost, expanded_depth = walk.call(node.root, depth + 1)
            cost += child_cost
          end
        when Psych::Nodes::Stream
          node.children.each do |child|
            child_cost, child_expanded = walk.call(child, depth + 1)
            cost += child_cost
            expanded_depth = [expanded_depth, child_expanded].max
          end
        end
        raise ArgumentError, "yaml expansion too large" if cost > MAX_YAML_EXPANDED_COST

        [cost, expanded_depth]
      end
      walk.call(Psych.parse_stream(source), 0)
    rescue Psych::Exception
      nil # the real parse below reports syntax errors
    end

    # Aliases are allowed: OpenClash's generated config.yaml may legitimately
    # use YAML anchors, and rejecting them made every apply fail. Only plain
    # scalars/collections are permitted (no custom classes), and callers that
    # re-dump the result cap the output size against alias expansion.
    MAX_YAML_DEPTH = 256
    MAX_YAML_EXPANDED_COST = 1_000_000

    def safe_load(source)
      check_yaml_budget(source.to_s)
      begin
        YAML.safe_load(source.to_s, permitted_classes: [], aliases: true)
      rescue ArgumentError, TypeError
        begin
          YAML.safe_load(source.to_s, [], [], true)
        rescue ArgumentError, TypeError
          YAML.safe_load(source.to_s)
        end
      end
    end
  end
end

unless defined?(JSON)
  module JSON
    class ParserError < StandardError; end

    module_function

    def parse(source)
      OpenclashRulesStudio::Runtime.safe_load(source)
    rescue Psych::Exception => error
      raise ParserError, error.message
    end

    def generate(value)
      Encoder.new(false).encode(value)
    end

    def pretty_generate(value)
      Encoder.new(true).encode(value)
    end

    class Encoder
      def initialize(pretty)
        @pretty = pretty
      end

      def encode(value, depth = 0)
        case value
        when Hash
          encode_hash(value, depth)
        when Array
          encode_array(value, depth)
        when String, Symbol
          encode_string(value.to_s)
        when Integer
          value.to_s
        when Float
          finite = if value.respond_to?(:finite?)
                     value.finite?
                   else
                     !value.nan? && !value.infinite?
                   end
          raise ArgumentError, "JSON does not support non-finite numbers" unless finite

          value.to_s
        when TrueClass
          "true"
        when FalseClass
          "false"
        when NilClass
          "null"
        else
          encode_string(value.to_s)
        end
      end

      private

      def encode_hash(hash, depth)
        return "{}" if hash.empty?

        entries = hash.map do |key, value|
          "#{encode_string(key.to_s)}#{separator(:hash)}#{encode(value, depth + 1)}"
        end
        wrap("{", "}", entries, depth)
      end

      def encode_array(array, depth)
        return "[]" if array.empty?

        entries = array.map { |value| encode(value, depth + 1) }
        wrap("[", "]", entries, depth)
      end

      def wrap(opening, closing, entries, depth)
        return "#{opening}#{entries.join(",")}#{closing}" unless @pretty

        indentation = "  " * (depth + 1)
        closing_indent = "  " * depth
        "#{opening}\n#{entries.map { |entry| indentation + entry }.join(",\n")}\n#{closing_indent}#{closing}"
      end

      def separator(_collection)
        @pretty ? ": " : ":"
      end

      def encode_string(value)
        output = +"\""
        value.to_s.encode("UTF-8", invalid: :replace, undef: :replace).each_codepoint do |codepoint|
          output << case codepoint
                    when 0x22 then "\\\""
                    when 0x5c then "\\\\"
                    when 0x08 then "\\b"
                    when 0x0c then "\\f"
                    when 0x0a then "\\n"
                    when 0x0d then "\\r"
                    when 0x09 then "\\t"
                    when 0x00..0x1f then format("\\u%04x", codepoint)
                    else codepoint.chr(Encoding::UTF_8)
                    end
        end
        output << "\""
      end
    end
  end
end

unless defined?(FileUtils)
  module FileUtils
    module_function

    def mkdir_p(path, mode: nil)
      path = path.to_s
      return if path.empty? || File.directory?(path)

      parent = File.dirname(path)
      mkdir_p(parent, mode: mode) unless parent == path || File.directory?(parent)
      Dir.mkdir(path)
      File.chmod(mode, path) if mode
    end

    def rm_f(path)
      File.unlink(path) if path && File.file?(path)
    rescue Errno::ENOENT
      nil
    end

    def cp(source, destination, preserve: false)
      File.binwrite(destination, File.binread(source))
      File.chmod(File.stat(source).mode & 0o777, destination) if preserve
      destination
    end
  end
end

unless defined?(SecureRandom)
  module SecureRandom
    module_function

    def hex(length)
      OpenclashRulesStudio::Runtime.random_hex(length)
    end
  end
end

# Trimmed OpenWrt ruby builds may ship without ruby-digest; the Makefile
# only depends on +ruby, so provide a pure-Ruby SHA-256 instead of letting
# require "digest" fail silently and Digest::SHA256 blow up at runtime.
begin
  require "digest/sha2" unless ENV["RULES_STUDIO_FORCE_COMPAT"] == "1"
rescue LoadError
  nil
end

unless defined?(Digest) && (Digest.const_defined?(:SHA256) || Digest.autoload?(:SHA256))
  module Digest
    class SHA256
      K = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
      ].freeze
      MASK = 0xffffffff

      def self.hexdigest(data)
        new.update(data).hexdigest
      end

      def self.file(path)
        digest = new
        File.open(path, "rb") do |file|
          while (chunk = file.read(65_536))
            digest.update(chunk)
          end
        end
        digest
      end

      def initialize
        @state = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        @buffer = +"".b
        @length = 0
      end

      def update(data)
        data = data.to_s.b
        @length += data.bytesize
        @buffer << data
        while @buffer.bytesize >= 64
          compress(@buffer.byteslice(0, 64))
          @buffer = @buffer.byteslice(64..-1) || +"".b
        end
        self
      end
      alias << update

      def digest
        copy = dup
        copy.send(:finish)
      end

      def hexdigest
        digest.unpack("H*").first
      end

      private

      def initialize_dup(other)
        super
        @state = other.instance_variable_get(:@state).dup
        @buffer = other.instance_variable_get(:@buffer).dup
      end

      def finish
        bit_length = @length * 8
        padding = +"\x80".b
        padding << "\x00".b while ((@length + padding.bytesize) % 64) != 56
        padding << [bit_length].pack("Q>")
        @buffer << padding
        while @buffer.bytesize >= 64
          compress(@buffer.byteslice(0, 64))
          @buffer = @buffer.byteslice(64..-1) || +"".b
        end
        @state.pack("N8")
      end

      def rotr(value, bits)
        ((value >> bits) | (value << (32 - bits))) & MASK
      end

      def compress(block)
        words = block.unpack("N16")
        (16...64).each do |i|
          s0 = rotr(words[i - 15], 7) ^ rotr(words[i - 15], 18) ^ (words[i - 15] >> 3)
          s1 = rotr(words[i - 2], 17) ^ rotr(words[i - 2], 19) ^ (words[i - 2] >> 10)
          words[i] = (words[i - 16] + s0 + words[i - 7] + s1) & MASK
        end
        a, b, c, d, e, f, g, h = @state
        64.times do |i|
          s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
          ch = (e & f) ^ ((~e & MASK) & g)
          temp1 = (h + s1 + ch + K[i] + words[i]) & MASK
          s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
          maj = (a & b) ^ (a & c) ^ (b & c)
          temp2 = (s0 + maj) & MASK
          h = g
          g = f
          f = e
          e = (d + temp1) & MASK
          d = c
          c = b
          b = a
          a = (temp1 + temp2) & MASK
        end
        @state = [@state[0] + a, @state[1] + b, @state[2] + c, @state[3] + d,
                  @state[4] + e, @state[5] + f, @state[6] + g, @state[7] + h].map { |v| v & MASK }
      end
    end
  end
end

unless Time.method_defined?(:iso8601)
  class Time
    def iso8601(_fraction_digits = 0)
      utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    end
  end
end

if Object.autoload?(:Set)
  Object.send(:remove_const, :Set)
end

unless defined?(Set)
  class Set
    include Enumerable

    def initialize(values = [])
      @values = {}
      values.each { |value| add(value) }
    end

    def add(value)
      @values[value] = true
      self
    end

    alias << add

    def include?(value)
      @values.key?(value)
    end

    def each(&block)
      @values.each_key(&block)
    end
  end
end

unless defined?(URI)
  module URI
    class InvalidURIError < StandardError; end

    class HTTP
      attr_accessor :user, :password, :query, :fragment
      attr_reader :scheme, :host, :port, :path

      def initialize(scheme, host, port, path, user = nil, password = nil, query = nil, fragment = nil)
        @scheme = scheme
        @host = host
        @port = port
        @path = path.empty? ? "/" : path
        @user = user
        @password = password
        @query = query
        @fragment = fragment
      end

      # Real URI::Generic#userinfo: "user" or "user:password",
      # nil when absent. SelfUpdater rejects credentialed URLs
      # through this; the shim originally lacked it (and HTTPS),
      # so validate_url! crashed on the trimmed router Ruby.
      def userinfo
        return nil unless @user

        @password ? "#{@user}:#{@password}" : @user
      end

      def to_s
        host_part = @host.include?(":") && !@host.start_with?("[") ? "[#{@host}]" : @host
        authority = +""
        authority << "#{@user}:#{@password}@" if @user
        authority << host_part
        authority << ":#{@port}" if @port && !default_port?
        value = +"#{@scheme}://#{authority}#{@path}"
        value << "?#{@query}" if @query && !@query.empty?
        value << "##{@fragment}" if @fragment && !@fragment.empty?
        value
      end

      private

      def default_port?
        (@scheme == "http" && @port == 80) || (@scheme == "https" && @port == 443)
      end
    end

    # Real URI.parse returns URI::HTTPS (< URI::HTTP) for https
    # URLs; mirror that so is_a?(URI::HTTPS) checks work.
    class HTTPS < HTTP; end

    module_function

    def parse(value)
      match = value.to_s.match(
        /\A(?<scheme>https?):\/\/(?:(?<userinfo>[^@\/]+)@)?(?<host>\[[^\]]+\]|[^\/:?#]+)(?::(?<port>\d+))?(?<path>\/[^?#]*)?(?:\?(?<query>[^#]*))?(?:#(?<fragment>.*))?\z/i
      )
      raise InvalidURIError, "invalid HTTP URL" unless match

      scheme = match[:scheme].downcase
      host = match[:host].sub(/\A\[/, "").sub(/\]\z/, "")
      user = nil
      password = nil
      if match[:userinfo]
        user, password = match[:userinfo].split(":", 2)
      end
      (scheme == "https" ? HTTPS : HTTP).new(
        scheme,
        host,
        (match[:port] || (scheme == "https" ? 443 : 80)).to_i,
        match[:path].to_s,
        user,
        password,
        match[:query],
        match[:fragment]
      )
    end

    def encode_www_form_component(value)
      value.to_s.b.gsub(/[^a-zA-Z0-9_.~-]/) { |byte| format("%%%02X", byte.ord) }
    end
  end
end

unless defined?(IPAddr)
  class IPAddr
    class InvalidAddressError < StandardError; end

    attr_reader :bits, :prefix, :width

    def initialize(value)
      address, prefix = value.to_s.split("/", 2)
      @width = address.to_s.include?(":") ? 128 : 32
      @bits = self.class.address_to_integer(address)
      if prefix.nil?
        @prefix = @width
      else
        raise InvalidAddressError, "invalid prefix" unless prefix.match?(/\A\d+\z/)

        @prefix = prefix.to_i
      end
      raise InvalidAddressError, "invalid prefix" unless (0..width).cover?(@prefix)
    end

    def include?(other)
      other = IPAddr.new(other) unless other.is_a?(IPAddr)
      return false unless other.width == width

      shift = width - @prefix
      (other.bits >> shift) == (@bits >> shift)
    end

    def self.ipv4_to_integer(address)
      parts = address.to_s.split(".", -1)
      raise InvalidAddressError, "invalid IPv4 address" unless parts.length == 4

      parts.each do |part|
        # Reject octal-looking leading zeros: inet_aton/curl would read
        # 0177.0.0.1 as 127.0.0.1 while a decimal parse reads 177.0.0.1.
        unless part.match?(/\A(0|[1-9]\d*)\z/) && part.to_i.between?(0, 255)
          raise InvalidAddressError, "invalid IPv4 address"
        end
      end
      parts.map(&:to_i).inject(0) { |sum, part| (sum << 8) | part }
    end

    def self.address_to_integer(value)
      address = value.to_s.sub(/\A\[/, "").sub(/\]\z/, "")
      return ipv4_to_integer(address) unless address.include?(":")

      halves = address.split("::", -1)
      raise InvalidAddressError, "invalid IPv6 address" if halves.length > 2

      parse_side = lambda do |text, allow_ipv4|
        groups = text.to_s.empty? ? [] : text.split(":", -1)
        values = []
        groups.each_with_index do |group, index|
          if group.include?(".")
            unless allow_ipv4 && index == groups.length - 1
              raise InvalidAddressError, "invalid IPv6 address"
            end

            ipv4 = ipv4_to_integer(group)
            values << (ipv4 >> 16)
            values << (ipv4 & 0xffff)
          else
            unless group.match?(/\A[0-9a-fA-F]{1,4}\z/)
              raise InvalidAddressError, "invalid IPv6 address"
            end

            values << group.to_i(16)
          end
        end
        values
      end

      if halves.length == 2
        left = parse_side.call(halves[0], false)
        right = parse_side.call(halves[1], true)
        missing = 8 - left.length - right.length
        raise InvalidAddressError, "invalid IPv6 address" if missing < 1

        full = left + Array.new(missing, 0) + right
      else
        full = parse_side.call(address, true)
        raise InvalidAddressError, "invalid IPv6 address" unless full.length == 8
      end
      full.inject(0) { |sum, group| (sum << 16) | group }
    rescue ArgumentError, NoMethodError
      raise InvalidAddressError, "invalid IP address"
    end
  end
end

unless defined?(Resolv)
  module Resolv
    module_function

    def getaddresses(host)
      result = OpenclashRulesStudio::Runtime.command_capture("nslookup", host.to_s)
      return [] unless result.status.success?

      after_name = false
      result.output.lines.each_with_object([]) do |line, addresses|
        after_name = true if line.match?(/\bName:\s*/)
        next unless after_name

        match = line.match(/\bAddress(?:es)?(?:\s+\d+)?:\s*([0-9a-fA-F:.]+)(?:\s|$)/)
        addresses << match[1] if match
      end.uniq
    end
  end
end

unless defined?(Tempfile)
  class Tempfile
    attr_reader :path

    def initialize(basename)
      directory = ENV["TMPDIR"] || "/tmp"
      @path = File.join(
        directory,
        "#{basename}-#{Process.pid}-#{OpenclashRulesStudio::Runtime.random_hex(8)}.tmp"
      )
      @io = File.open(@path, File::RDWR | File::CREAT | File::EXCL, 0o600)
    end

    def binmode
      ensure_io.binmode
      self
    end

    def write(value)
      ensure_io.write(value)
    end

    def flush
      ensure_io.flush
    end

    def size
      File.size(@path)
    end

    def close
      @io.close if @io && !@io.closed?
      @io = nil
    end

    def close!
      close
      FileUtils.rm_f(@path)
    end

    def open
      close
      @io = File.open(@path, "r+b")
      self
    end

    def rewind
      ensure_io.rewind
    end

    def read(*arguments)
      ensure_io.read(*arguments)
    end

    private

    def ensure_io
      open unless @io
      @io
    end
  end
end

module OpenclashRulesStudio
  module Runtime
    CaptureResult = Struct.new(:output, :error, :status)

    class CommandTimeout < StandardError; end

    module_function

    # Runs a command capturing stdout and stderr concurrently (reading one
    # stream to EOF before the other deadlocks once the child fills the
    # unread pipe buffer) and optionally kills it after +timeout+ seconds.
    # The child runs in its own process group so a timeout kills
    # grandchildren too; reader joins are bounded because a surviving
    # grandchild can hold the pipes open after the child exits.
    def command_capture(*command, timeout: nil)
      environment = command.first.is_a?(Hash) ? command.shift : {}
      output_reader, output_writer = IO.pipe
      error_reader, error_writer = IO.pipe
      pid = Process.spawn(environment, *command, out: output_writer, err: error_writer, pgroup: true)
      output_writer.close
      error_writer.close
      readers = [output_reader, error_reader].map do |io|
        Thread.new do
          buffer = +""
          begin
            loop { buffer << io.readpartial(16_384) }
          rescue EOFError, IOError
            buffer
          end
        end
      end
      status = nil
      if timeout
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        loop do
          finished, status = Process.wait2(pid, Process::WNOHANG)
          break if finished

          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            status = terminate_process(pid)
            _finished, status = Process.wait2(pid) unless status
            collect_readers(readers, [output_reader, error_reader])
            raise CommandTimeout, "command timed out after #{timeout}s"
          end
          sleep 0.02
        end
      else
        _finished, status = Process.wait2(pid)
      end
      output, error = collect_readers(readers, [output_reader, error_reader])
      CaptureResult.new(output, error, status)
    ensure
      [output_reader, output_writer, error_reader, error_writer].compact.each do |io|
        io.close unless io.closed?
      rescue IOError
        nil
      end
    end

    # Joins reader threads with a bound; a grandchild inheriting the pipe
    # must not hang the caller forever after the child has exited.
    def collect_readers(readers, ios)
      readers.each { |thread| thread.join(2) }
      if readers.any?(&:alive?)
        ios.each do |io|
          io.close unless io.closed?
        rescue IOError
          nil
        end
        readers.each { |thread| thread.join(1) }
      end
      readers.map { |thread| thread.alive? ? "" : thread.value.to_s }
    end

    # Kills the child's whole process group (spawn used pgroup: true), so
    # grandchildren that inherited the capture pipes die with it.
    def terminate_process(pid)
      signal_group("TERM", pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      loop do
        finished, status = Process.wait2(pid, Process::WNOHANG)
        return status if finished
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.02
      end
      signal_group("KILL", pid)
      nil
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    def signal_group(signal, pid)
      Process.kill(signal, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      begin
        Process.kill(signal, pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
    end
  end
end

unless defined?(Open3)
  module Open3
    module_function

    def capture3(*command)
      result = OpenclashRulesStudio::Runtime.command_capture(*command)
      [result.output, result.error, result.status]
    end

    def capture2e(*command)
      result = capture3(*command)
      [result[0] + result[1], result[2]]
    end
  end
end

unless defined?(Net::HTTP)
  module Net
    class HTTP
      class Request
        attr_reader :method, :path
        attr_reader :headers
        # Shim-only extension (real Net::HTTP::Get has no such
        # writer, so callers feature-detect with respond_to?):
        # cap the response body at this many bytes. curl aborts
        # the transfer past the cap (--max-filesize) instead of
        # filling the body tempfile, and an over-cap body is
        # reported as a transport failure (code 0, empty body),
        # mirroring the proxy route's capped curl.
        attr_accessor :max_body_bytes

        def initialize(method, path)
          @method = method
          @path = path
          @headers = {}
          @max_body_bytes = nil
        end

        def []=(name, value)
          @headers[name] = value
        end
      end

      class Get < Request
        def initialize(path)
          super("GET", path)
        end
      end

      class Put < Request
        def initialize(path)
          super("PUT", path)
        end
      end

      # read_body mirrors real Net::HTTPResponse#read_body with a
      # block: yields the body in chunks so callers can enforce
      # their own byte/deadline caps while streaming. The shim
      # has already downloaded to a tempfile (bounded by
      # --max-time and, when set, --max-filesize), so chunking
      # here only bounds the caller's retained copy.
      Response = Struct.new(:code, :body) do
        def read_body
          return body unless block_given?

          offset = 0
          text = body.to_s
          while offset < text.bytesize
            chunk = text.byteslice(offset, 65_536)
            yield chunk
            offset += chunk.bytesize
          end
          body
        end
      end

      def self.start(host, port, use_ssl:, open_timeout:, read_timeout:)
        yield new(host, port, use_ssl, open_timeout, read_timeout)
      end

      # Writable like real Net::HTTP#read_timeout=, so a caller
      # with a total deadline can shrink the remaining budget
      # after connecting; here it becomes curl's --max-time.
      attr_writer :read_timeout

      def initialize(host, port, use_ssl, open_timeout, read_timeout)
        @host = host
        @port = port
        @use_ssl = use_ssl
        @open_timeout = open_timeout
        @read_timeout = read_timeout
      end

      def request(request)
        output = Tempfile.new("rules-studio-http-body")
        headers = Tempfile.new("rules-studio-http-headers")
        output.close
        request.headers.each { |name, value| headers.write("#{name}: #{value}\n") }
        headers.close
        host = @host.include?(":") ? "[#{@host}]" : @host
        default_port = (@use_ssl && @port == 443) || (!@use_ssl && @port == 80)
        url = "#{@use_ssl ? "https" : "http"}://#{host}"
        url << ":#{@port}" unless default_port
        url << request.path
        cap = request.respond_to?(:max_body_bytes) ? request.max_body_bytes : nil
        cap = nil unless cap.is_a?(Numeric) && cap.positive?
        args = [
          "curl",
          "--silent",
          "--show-error",
          "--connect-timeout", @open_timeout.to_s,
          "--max-time", @read_timeout.to_s,
          "--noproxy", "*",
          "--request", request.method,
          "--header", "@#{headers.path}",
          "--output", output.path,
          "--write-out", "%{http_code}"
        ]
        args += ["--max-filesize", cap.to_i.to_s] if cap
        args << url
        result = OpenclashRulesStudio::Runtime.command_capture(
          *args,
          timeout: @open_timeout.to_f + @read_timeout.to_f + 5
        )
        code = result.status.success? ? result.output.strip.to_i : 0
        # Defence in depth: a curl that ignored --max-filesize
        # must not hand back an over-cap body. Check the size
        # before reading the file into memory.
        if cap && !code.zero? && File.size(output.path) > cap
          code = 0
        end
        response = Response.new(
          code, code.zero? ? "" : File.binread(output.path)
        )
        yield response if block_given?
        response
      rescue OpenclashRulesStudio::Runtime::CommandTimeout
        # curl outlived --max-time plus slack: same transport
        # failure shape as a curl error (code 0), not an exception
        # callers of the real Net::HTTP would never see here.
        response = Response.new(0, "")
        yield response if block_given?
        response
      ensure
        output.close! if defined?(output) && output
        headers.close! if defined?(headers) && headers
      end
    end
  end
end

module OpenclashRulesStudio
  # Shared provider-source policy: which provider type/format
  # values exist, and which configured provider paths may be read
  # from disk. One definition for the validator, the provider
  # tester, draft-save validation and the provider-search loader,
  # so the search path can never read a file the other layers
  # would have rejected (a crafted draft pointing a provider at
  # the main config or another secrets-bearing file under the
  # OpenClash home, then fuzzy-searching its entries back out).
  #
  # A configured path is allowed only as
  #   (/etc/openclash/|./)(rule_provider|proxy_provider)/<file>
  # where <file> is a single safe filename segment with a
  # provider extension. yaml/yml/mrs are the validator's original
  # set; txt/list are included because text-format providers use
  # them (the UI generates ./rule_provider/<name>.txt for text
  # format, and the loaders probe .list/.txt for default paths) --
  # the directory + single-segment + safe-charset rules are the
  # security boundary, not the extension. No ".." anywhere, no
  # other directories, no bare relative or other absolute paths.
  # Callers still apply realpath containment inside the provider
  # directory: the shape alone does not stop a symlink escape.
  module ProviderPath
    TYPES = %w[http file inline].freeze
    FORMATS = %w[yaml text mrs].freeze
    EXTENSIONS = %w[yaml yml mrs txt list].freeze
    PATTERN = %r{\A(?:/etc/openclash/|\./)(rule_provider|proxy_provider)/([A-Za-z0-9._-]+\.(?:yaml|yml|mrs|txt|list))\z}.freeze

    module_function

    # [directory, filename] for an allowed configured path, or
    # nil. The path is judged exactly as configured (no
    # stripping): surrounding whitespace makes it a different,
    # unapproved path, matching the validator's long-standing
    # behaviour.
    def parse(path)
      return nil unless path.is_a?(String)
      return nil if path.include?("..")

      match = path.match(PATTERN)
      match && [match[1], match[2]]
    end

    def allowed?(path)
      !parse(path).nil?
    end

    # Present-and-invalid checks for draft save: a missing/empty
    # type or format is left to the validator (Mihomo defaults
    # format to yaml; a type-less live provider must stay
    # editable in a draft), but a value that is present must be
    # one the loaders understand -- an unknown type was silently
    # treated as a file provider by the search loader.
    def valid_type?(type)
      TYPES.include?(type)
    end

    # Format is case/whitespace-normalised everywhere it is read
    # (validator, loaders, renderer), so judge it normalised.
    def valid_format?(format)
      FORMATS.include?(format.to_s.strip.downcase)
    end
  end

  # Shared SSRF/private-address policy for the validator and provider tester.
  module PrivateAddress
    RANGES = %w[
      0.0.0.0/8
      10.0.0.0/8
      100.64.0.0/10
      127.0.0.0/8
      169.254.0.0/16
      172.16.0.0/12
      192.0.0.0/24
      192.0.2.0/24
      192.168.0.0/16
      198.18.0.0/15
      198.51.100.0/24
      203.0.113.0/24
      240.0.0.0/4
      255.255.255.255/32
      ::/128
      ::1/128
      64:ff9b::/96
      64:ff9b:1::/48
      100::/64
      2001:db8::/32
      fc00::/7
      fe80::/10
      fec0::/10
      ff00::/8
    ].map { |range| IPAddr.new(range) }.freeze

    module_function

    # True when +address+ (IPAddr or string) is private/reserved, unwrapping
    # IPv4-mapped/compatible IPv6 forms such as ::ffff:127.0.0.1.
    def private?(address)
      addr = address.is_a?(IPAddr) ? address : IPAddr.new(address.to_s)
      return true if RANGES.any? { |range| width_of(range) == width_of(addr) && range.include?(addr) }

      embedded = embedded_ipv4(addr)
      return false unless embedded

      ipv4 = IPAddr.new(embedded)
      RANGES.any? { |range| width_of(range) == 32 && range.include?(ipv4) }
    rescue StandardError
      true
    end

    def width_of(addr)
      return addr.width if addr.respond_to?(:width)

      addr.ipv4? ? 32 : 128
    end

    def embedded_ipv4(addr)
      return nil unless width_of(addr) == 128

      bits = addr.respond_to?(:bits) ? addr.bits : addr.to_i
      # 6to4 (2002::/16) embeds the IPv4 relay address in bits
      # 80..111: 2002:7f00:0001:: reaches 127.0.0.1 wherever a 6to4
      # route exists, so it must be judged by the embedded address.
      if (bits >> 112) == 0x2002
        low = (bits >> 80) & 0xffffffff
        return [24, 16, 8, 0].map { |shift| (low >> shift) & 0xff }.join(".")
      end

      high = bits >> 32
      # ::/96 (compatible), ::ffff:0:0/96 (mapped) and
      # ::ffff:0:0:0/96 (IPv4-translated, NAT64) all carry the IPv4
      # address in the low 32 bits.
      return nil unless high.zero? || high == 0xffff || high == 0xffff0000

      low = bits & 0xffffffff
      return nil if high.zero? && low <= 1

      [24, 16, 8, 0].map { |shift| (low >> shift) & 0xff }.join(".")
    end

    # inet_aton-style numeric hosts (2130706433, 0x7f.1, 0177.0.0.1, 127.1)
    # are parsed as addresses by curl but not by IPAddr, so any all-numeric
    # host that is not a canonical dotted quad must be rejected outright.
    def numeric_host?(host)
      parts = host.to_s.sub(/\.\z/, "").split(".", -1)
      return false if parts.empty?

      parts.all? { |part| part.match?(/\A(0[xX][0-9a-fA-F]+|\d+)\z/) }
    end

    def canonical_ipv4?(host)
      parts = host.to_s.split(".", -1)
      parts.length == 4 &&
        parts.all? { |part| part.match?(/\A(0|[1-9]\d*)\z/) && part.to_i.between?(0, 255) }
    end

    # :public, :private, or :invalid for a URL host literal/name. Hostnames
    # return :public here; callers that connect must resolve and re-check.
    def classify_host(host)
      normalized = host.to_s.downcase.sub(/\.\z/, "")
      return :invalid if normalized.empty?
      return :private if %w[localhost metadata.google.internal].include?(normalized)
      return :private if normalized.end_with?(".local") || normalized.end_with?(".internal")

      if normalized.include?(":")
        begin
          return private?(IPAddr.new(normalized)) ? :private : :public
        rescue StandardError
          return :invalid
        end
      end
      if numeric_host?(normalized)
        return :invalid unless canonical_ipv4?(normalized)

        return private?(IPAddr.new(normalized)) ? :private : :public
      end
      :public
    end
  end
end
