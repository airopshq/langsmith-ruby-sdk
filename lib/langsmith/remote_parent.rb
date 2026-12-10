# frozen_string_literal: true

require "json"

module Langsmith
  # Read-only stand-in for a run that lives in another process.
  #
  # A RemoteParent lets a child process continue a trace that started elsewhere
  # (a Sidekiq worker, a script spawned by an eval runner, ...) without
  # hand-building an object that duck-types {Langsmith::Run}. Build one with
  # {.from} and use it through {Langsmith.with_parent}; children created inside
  # the block inherit its trace id, dotted order, project, tenant and session.
  #
  # Instances are frozen and expose no setters.
  #
  # @example Continue a trace from a context hash
  #   parent = Langsmith::RemoteParent.from(JSON.parse(payload))
  #   parent&.session_name # => "my-project"
  #
  # @see Langsmith.with_parent
  class RemoteParent
    # Context hash keys understood by {.from}. Any of them puts the input in
    # "context" form, which is validated strictly.
    CONTEXT_ATTRIBUTES = %w[id trace_id dotted_order session_name tenant_id session_id].freeze

    # Header that carries the parent's dotted order (Python SDK format).
    TRACE_HEADER = "langsmith-trace"

    # Header that carries the baggage (Python SDK format).
    BAGGAGE_HEADER = "baggage"

    # Baggage item that carries the project name.
    PROJECT_BAGGAGE_KEY = "langsmith-project"

    # Metadata baggage item. Parsed for interop but not applied to children.
    METADATA_BAGGAGE_KEY = "langsmith-metadata"

    # Tags baggage item. Parsed for interop but not applied to children.
    TAGS_BAGGAGE_KEY = "langsmith-tags"

    # One dotted-order segment: compact UTC timestamp followed by a UUID.
    DOTTED_ORDER_SEGMENT = /\A\d{8}T\d{6}\d{1,6}Z(\h{8}-\h{4}-\h{4}-\h{4}-\h{12})\z/

    UUID_LENGTH = 36

    # ASCII whitespace bytes, used to trim untrusted strings without touching
    # their (possibly invalid) encoding.
    ASCII_WHITESPACE_BYTES = [9, 10, 11, 12, 13, 32].freeze

    # Bytes kept as-is by {percent_encode}. Matches Python `urllib.parse.quote`
    # with its default `safe="/"`.
    UNRESERVED_BYTES = [
      *"A".."Z", *"a".."z", *"0".."9", "_", ".", "-", "~", "/"
    ].map(&:ord).freeze

    # @return [String] the parent run's ID
    attr_reader :id

    # @return [String] the root run's ID (the trace ID)
    attr_reader :trace_id

    # @return [String] the parent's dotted order
    attr_reader :dotted_order

    # @return [String, nil] the project the trace belongs to
    attr_reader :session_name

    # @return [String, nil] the tenant the trace belongs to
    attr_reader :tenant_id

    # @return [String, nil] the experiment session ID, when the trace belongs to one
    attr_reader :session_id

    # @param id [String] the parent run's ID (last UUID of the dotted order)
    # @param trace_id [String] the root run's ID (first UUID of the dotted order)
    # @param dotted_order [String] the parent's dotted order
    # @param session_name [String, nil] project the trace belongs to
    # @param tenant_id [String, nil] tenant the trace belongs to
    # @param session_id [String, nil] experiment session ID
    def initialize(id:, trace_id:, dotted_order:, session_name: nil, tenant_id: nil, session_id: nil)
      @id = immutable_string(id)
      @trace_id = immutable_string(trace_id)
      @dotted_order = immutable_string(dotted_order)
      @session_name = immutable_string(session_name)
      @tenant_id = immutable_string(tenant_id)
      @session_id = immutable_string(session_id)
      freeze
    end

    # Returns the context hash used to continue this trace in another process.
    #
    # String keys only, nil values removed, safe to pass through JSON.
    #
    # @return [Hash{String => String}]
    def to_context
      self.class.context_for(self)
    end

    # Returns distributed-tracing headers (Python SDK format).
    #
    # Baggage carries only the project, because a RemoteParent has no user
    # metadata or tags to forward.
    #
    # @return [Hash{String => String}]
    def to_headers
      self.class.headers_for(dotted_order: dotted_order, project: session_name)
    end

    private

    # Copies the string so a caller cannot mutate a frozen parent through it.
    def immutable_string(value)
      value.nil? ? nil : value.to_s.dup.freeze
    end

    class << self
      # Builds a RemoteParent from a context hash or a set of HTTP headers.
      #
      # @param input [Hash, nil] a context hash (from {Langsmith::Run#to_context}),
      #   an HTTP header hash (from {Langsmith::Run#to_headers}, Rack env included), nil or an empty Hash
      # @return [RemoteParent, nil] nil when there is no parent to continue
      # @raise [ArgumentError] for a non-Hash input, or for an invalid context hash
      def from(input)
        return nil if input.nil?
        raise ArgumentError, not_a_hash_message(input) unless input.is_a?(Hash)
        return nil if input.empty?
        return from_context(input) if context?(input)
        return from_headers(input) if header_key?(input, TRACE_HEADER)

        nil
      end

      # Builds the context hash for an object that responds to the trace readers.
      #
      # @api private
      # @param source [#id, #trace_id, #dotted_order, #session_name, #tenant_id, #session_id]
      # @return [Hash{String => String}]
      def context_for(source)
        CONTEXT_ATTRIBUTES.each_with_object({}) do |name, context|
          value = source.public_send(name)
          next if value.nil?

          context[name] = context_string(value, name, source)
        end
      end

      # Strictly normalizes a context value to UTF-8. The context hash must
      # survive JSON serialization, so a field that cannot be represented as
      # UTF-8 raises instead of producing a hash that breaks later.
      def context_string(value, name, source)
        normalized = transcode_utf8(value.to_s)
        return normalized unless normalized.nil?

        raise ArgumentError, "#{source.class}#to_context: #{name} is not valid UTF-8"
      end

      # Builds distributed-tracing headers (Python SDK format).
      #
      # @api private
      # @param dotted_order [String] the current run's dotted order
      # @param project [String, nil] the project name
      # @param metadata [Hash, nil] user metadata (emitted when non-empty)
      # @param tags [Array<String>, nil] tags (emitted when non-empty)
      # @return [Hash{String => String}]
      def headers_for(dotted_order:, project:, metadata: nil, tags: nil)
        {
          TRACE_HEADER => dotted_order,
          BAGGAGE_HEADER => baggage_for(project: project, metadata: metadata, tags: tags)
        }
      end

      private

      # Builds the baggage value the way the Python SDK does.
      #
      # Items are comma-joined in this order: metadata (when non-empty), tags
      # (when non-empty), project (when present). Each value is percent-encoded.
      #
      # @param project [String, nil]
      # @param metadata [Hash, nil]
      # @param tags [Array<String>, nil]
      # @return [String]
      def baggage_for(project:, metadata: nil, tags: nil)
        items = []
        metadata_item = serialize_metadata(metadata)
        items << "#{METADATA_BAGGAGE_KEY}=#{metadata_item}" if metadata_item
        items << "#{TAGS_BAGGAGE_KEY}=#{percent_encode(encode_tags(tags))}" if tags && !tags.empty?
        items << "#{PROJECT_BAGGAGE_KEY}=#{percent_encode(project)}" unless project.nil?
        items.join(",")
      end

      # Serializes metadata for the baggage, or nil when it cannot be serialized
      # (invalid bytes, unsupported values). Best effort: header export must
      # never raise.
      def serialize_metadata(metadata)
        return nil if metadata.nil? || metadata.empty?

        percent_encode(JSON.generate(metadata))
      rescue JSON::GeneratorError, JSON::NestingError, EncodingError
        nil
      end

      # Normalizes every tag to UTF-8 before joining, so tags in incompatible
      # encodings or with invalid bytes cannot raise.
      def encode_tags(tags)
        tags.map { |tag| utf8_string(tag) }.join(",")
      end

      # Percent-encodes a UTF-8 string like Python `urllib.parse.quote` with `safe="/"`.
      #
      # Keeps `A-Z a-z 0-9 _ . - ~ /` and encodes every other byte as upper-case
      # `%XX`. Values are transcoded to UTF-8 first; invalid bytes become U+FFFD
      # (or their raw bytes when the encoding cannot be converted), so exporting
      # headers never raises.
      #
      # @param value [String]
      # @return [String]
      def percent_encode(value)
        utf8_string(value).each_byte.map do |byte|
          UNRESERVED_BYTES.include?(byte) ? byte.chr : format("%%%02X", byte)
        end.join
      end

      # Decodes percent-encoded bytes into a UTF-8 string.
      #
      # Never raises: malformed escapes are kept literally and a result that is
      # not valid UTF-8 yields nil.
      #
      # @param value [String]
      # @return [String, nil] nil when the result is not valid UTF-8
      def percent_decode(value)
        decoded = value.to_s.b.gsub(/%(\h\h)/n) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8)
        decoded.valid_encoding? ? decoded : nil
      end

      def utf8_string(value)
        string = value.to_s
        if string.encoding == Encoding::UTF_8
          string.valid_encoding? ? string : string.scrub
        elsif string.encoding == Encoding::BINARY
          string.dup.force_encoding(Encoding::UTF_8).scrub
        else
          string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        end
      rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError, Encoding::ConverterNotFoundError
        string.b.force_encoding(Encoding::UTF_8).scrub
      end

      def from_context(hash)
        raw = context_value(hash, "dotted_order")
        raise ArgumentError, "Langsmith.with_parent context requires a String dotted_order" unless raw.is_a?(String)

        dotted_order, segments = parse_dotted_order(raw)
        if segments.nil?
          raise ArgumentError,
                "Langsmith.with_parent context has an invalid dotted_order: #{raw.inspect}"
        end

        id = segment_uuid(segments.last)
        trace_id = segment_uuid(segments.first)
        ensure_matches!(context_value(hash, "id"), id, "id")
        ensure_matches!(context_value(hash, "trace_id"), trace_id, "trace_id")

        new(
          id: id,
          trace_id: trace_id,
          dotted_order: dotted_order,
          session_name: optional_string(hash, "session_name"),
          tenant_id: optional_string(hash, "tenant_id"),
          session_id: optional_string(hash, "session_id")
        )
      end

      def from_headers(hash)
        raw = header_value(hash, TRACE_HEADER)
        return nil if raw.nil?
        return nil if raw.is_a?(String) && trim_ascii_whitespace(raw).empty?

        dotted_order, segments = parse_dotted_order(raw)
        if segments.nil?
          warn "[Langsmith] Ignoring invalid #{TRACE_HEADER} header"
          return nil
        end

        new(
          id: segment_uuid(segments.last),
          trace_id: segment_uuid(segments.first),
          dotted_order: dotted_order,
          session_name: project_from_baggage(header_value(hash, BAGGAGE_HEADER))
        )
      end

      def context?(hash)
        CONTEXT_ATTRIBUTES.any? { |key| hash.key?(key) || hash.key?(key.to_sym) }
      end

      def context_value(hash, name)
        return hash[name] if hash.key?(name)

        symbol = name.to_sym
        hash.key?(symbol) ? hash[symbol] : nil
      end

      def ensure_matches!(value, expected, name)
        return if value.nil?
        return if value.is_a?(String) && value.casecmp?(expected)

        raise ArgumentError,
              "Langsmith.with_parent context #{name} #{value.inspect} does not match dotted_order (#{expected})"
      end

      def optional_string(hash, name)
        value = context_value(hash, name)
        return nil if value.nil?
        raise ArgumentError, "Langsmith.with_parent context #{name} must be a String or nil" unless value.is_a?(String)

        normalized = transcode_utf8(value)
        raise ArgumentError, "Langsmith.with_parent context #{name} is not valid UTF-8" if normalized.nil?

        normalized.empty? ? nil : normalized
      end

      # Turns a String into valid UTF-8: transcodes other encodings, relabels a
      # binary String when its bytes are already UTF-8.
      #
      # @return [String, nil] nil when the value cannot be represented as UTF-8
      def transcode_utf8(value)
        if value.encoding == Encoding::UTF_8
          value.valid_encoding? ? value : nil
        elsif value.encoding == Encoding::BINARY
          relabel_utf8(value)
        else
          value.encode(Encoding::UTF_8)
        end
      rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError, Encoding::ConverterNotFoundError
        nil
      end

      def relabel_utf8(value)
        relabeled = value.dup.force_encoding(Encoding::UTF_8)
        relabeled.valid_encoding? ? relabeled : nil
      end

      # Parses a dotted order without ever raising on untrusted bytes.
      #
      # @param value [String]
      # @return [Array(String, Array<String>), nil] trimmed dotted order and its
      #   segments, or nil when it is malformed
      def parse_dotted_order(value)
        return nil unless value.is_a?(String)

        trimmed = trim_ascii_whitespace(value)
        return nil unless trimmed.ascii_only?

        dotted_order = trimmed.force_encoding(Encoding::UTF_8)
        segments = dotted_order.split(".", -1)
        return nil if segments.empty?
        return nil unless segments.all? { |segment| DOTTED_ORDER_SEGMENT.match?(segment) }

        [dotted_order, segments]
      end

      # Strips leading/trailing ASCII whitespace at the byte level, so it works
      # on strings with invalid encoding too.
      def trim_ascii_whitespace(value)
        bytes = value.b
        first = 0
        last = bytes.bytesize
        first += 1 while first < last && ASCII_WHITESPACE_BYTES.include?(bytes.getbyte(first))
        last -= 1 while last > first && ASCII_WHITESPACE_BYTES.include?(bytes.getbyte(last - 1))
        bytes.byteslice(first, last - first)
      end

      def segment_uuid(segment)
        segment[-UUID_LENGTH, UUID_LENGTH]
      end

      def header_key?(hash, normalized_name)
        hash.each_key.any? { |key| normalize_header_name(key) == normalized_name }
      end

      def header_value(hash, normalized_name)
        hash.each do |key, value|
          return value if normalize_header_name(key) == normalized_name
        end
        nil
      end

      # Normalizes a header name: Rack env names ("HTTP_LANGSMITH_TRACE") work
      # as well as regular header names in any case ("Langsmith-Trace").
      #
      # Works on a binary copy and ignores keys that are not String/Symbol, so
      # untrusted or odd header hashes never raise.
      def normalize_header_name(key)
        return nil unless key.is_a?(String) || key.is_a?(Symbol)

        name = key.to_s.b.downcase.tr("_", "-")
        name.start_with?("http-") ? name.delete_prefix("http-") : name
      end

      # Extracts the project from a baggage header. Malformed items, bad
      # percent-encoding and invalid UTF-8 are ignored; never raises.
      def project_from_baggage(raw)
        return nil unless raw.is_a?(String)

        raw.b.split(",").each do |item|
          key, value = item.split("=", 2)
          next unless key&.strip == PROJECT_BAGGAGE_KEY && value

          decoded = percent_decode(value.strip)
          return decoded if decoded && !decoded.strip.empty?
        end
        nil
      end

      def not_a_hash_message(input)
        hint =
          if input.is_a?(String)
            " It looks like a serialized context; parse the JSON first (JSON.parse) and pass the resulting Hash."
          else
            " Pass a context Hash from Langsmith::Run#to_context or HTTP headers from Langsmith::Run#to_headers."
          end

        "Langsmith.with_parent expects a Hash (a context hash or HTTP headers) or nil, got #{input.class}.#{hint}"
      end
    end
  end
end
