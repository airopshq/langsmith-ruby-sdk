# frozen_string_literal: true

require "json"

require_relative "error_details/redactor"

module Langsmith
  class Client
    # Formats API response bodies for error messages and log lines.
    #
    # Bodies are serialized deterministically with `JSON.generate` (never `Hash#inspect`,
    # whose format changed in Ruby 3.4), normalized to valid UTF-8, stripped of credentials
    # and then truncated, so a failing send can report why it failed without leaking keys or
    # flooding the logs. Formatting never raises: an unusable body yields no excerpt.
    module ErrorDetails
      # Longest body excerpt kept; the truncation marker is appended after this many characters.
      MAX_BODY_EXCERPT = 500

      # Longest redacted text (for example an exception message) kept before truncation.
      MAX_REDACTED_TEXT = 1000

      # Appended when text is longer than its limit.
      TRUNCATION_MARKER = "...(truncated)"

      # Placeholder substituted for redacted credentials.
      REDACTED = "[REDACTED]"

      # Placeholder returned when text cannot be safely redacted.
      UNAVAILABLE = "(message unavailable)"

      # Deepest Hash/Array nesting accepted before a body is considered non-wire data.
      MAX_WIRE_DEPTH = 100

      # LangSmith key shapes: current `lsv2_<kind>_<chars>` and legacy `ls__<chars>`.
      KEY_PATTERNS = [
        /lsv2_[A-Za-z0-9]+_[A-Za-z0-9_-]+/,
        /ls__[A-Za-z0-9_-]+/
      ].freeze

      module_function

      # Returns a bounded, credential-free excerpt of an HTTP response body.
      #
      # @param body [String, Hash, Array, Object, nil] the raw response body
      # @param redact [Array<String, nil>] exact secrets to replace with `[REDACTED]`
      # @return [String, nil] the excerpt, or nil when there is nothing to show
      def body_excerpt(body, redact: [])
        return nil if body.nil? || empty_body?(body)

        text = Redactor.normalize_encoding(serialize(body))
        return nil if text.nil? || text.empty?

        Redactor.truncate(Redactor.redact_secrets(text, redact))
      rescue StandardError
        nil
      end

      # Redacts arbitrary text (for example an exception message) for safe logging.
      # Normalized to UTF-8 and bounded; never raises, returning {UNAVAILABLE} on failure.
      #
      # @param text [String, nil] text to redact
      # @param redact [Array<String, nil>] exact secrets to replace with `[REDACTED]`
      # @return [String] redacted text, or a safe placeholder
      def redact(text, redact: [])
        normalized = Redactor.normalize_encoding(text)
        return UNAVAILABLE unless normalized.is_a?(String)

        Redactor.truncate(Redactor.redact_secrets(normalized, redact), limit: MAX_REDACTED_TEXT)
      rescue StandardError
        UNAVAILABLE
      end

      def empty_body?(body)
        return false unless body.is_a?(String) || body.is_a?(Hash) || body.is_a?(Array)

        body.empty?
      end

      # Only wire-native data is serialized; anything else (including objects nested in a Hash
      # or Array) yields no excerpt so request headers or other internals are never printed.
      def serialize(body)
        return canonical_json(body) if body.is_a?(String)
        return nil unless wire_native?(body)

        JSON.generate(body)
      rescue StandardError
        nil
      end

      # Rewrite any valid JSON String (object, array, scalar, true/false/null) to its canonical
      # spelling so escaped forms still match the redaction variants. When parsing fails and the
      # text contains a backslash it may hold an escape we cannot normalize, so no excerpt is
      # safer; otherwise keep the plain text verbatim.
      def canonical_json(body)
        JSON.generate(JSON.parse(body))
      rescue StandardError
        body.include?("\\") ? nil : body
      end

      def wire_native?(value, depth = 0)
        return false if depth > MAX_WIRE_DEPTH

        case value
        when String, Numeric, TrueClass, FalseClass, NilClass
          true
        when Hash
          value.all? do |key, nested|
            (key.is_a?(String) || key.is_a?(Symbol)) && wire_native?(nested, depth + 1)
          end
        when Array
          value.all? { |nested| wire_native?(nested, depth + 1) }
        else
          false
        end
      end
    end
  end
end
