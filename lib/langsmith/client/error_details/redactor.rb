# frozen_string_literal: true

require "json"

module Langsmith
  class Client
    module ErrorDetails
      # Low-level redaction: UTF-8 normalization, secret variants and range replacement.
      module Redactor
        module_function

        # Return a fresh, valid UTF-8 String so redaction and comparison never raise.
        def normalize_encoding(text)
          return text unless text.is_a?(String)
          return text.scrub if text.encoding == Encoding::UTF_8

          if text.encoding == Encoding::ASCII_8BIT
            text.dup.force_encoding(Encoding::UTF_8).scrub
          else
            text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
          end
        end

        # Replace the union of pattern and exact-secret matches, merging overlaps/adjacency.
        def redact_secrets(text, secrets)
          replace_ranges(text, key_pattern_ranges(text) + secret_ranges(text, secrets))
        end

        def key_pattern_ranges(text)
          ErrorDetails::KEY_PATTERNS.flat_map do |pattern|
            text.enum_for(:scan, pattern).map { Regexp.last_match.offset(0) }
          end
        end

        def secret_ranges(text, secrets)
          exact_secrets(secrets).flat_map { |secret| ranges_for_secret(text, secret) }
        end

        def ranges_for_secret(text, secret)
          variants = secret_variants(secret)
          raise ArgumentError, "cannot safely redact a secret" if variants.empty?

          variants.flat_map do |variant|
            occurrences(text, variant).map { |index| [index, index + variant.length] }
          end
        end

        def exact_secrets(secrets)
          Array(secrets).grep(String).reject(&:empty?)
        end

        # Build raw, JSON-escaped and inspect-escaped forms from both the original and
        # normalized secret, catching each failure independently so one bad variant does
        # not discard the rest.
        def secret_variants(secret)
          variants = []
          [secret, safe_normalize(secret)].compact.uniq.each do |source|
            next unless source.is_a?(String) && !source.empty?

            normalized = safe_normalize(source)
            variants << normalized if normalized && !normalized.empty?
            variants << variant_from(source) { |value| JSON.generate(value)[1...-1] }
            variants << variant_from(source) { |value| value.inspect[1...-1] }
          end
          variants.compact.reject(&:empty?).uniq
        end

        def safe_normalize(text)
          normalize_encoding(text)
        rescue StandardError
          nil
        end

        def variant_from(source)
          yield(source)
        rescue StandardError
          nil
        end

        def occurrences(text, variant)
          indexes = []
          start = 0
          while (index = text.index(variant, start))
            indexes << index
            start = index + 1
          end
          indexes
        end

        def replace_ranges(text, ranges)
          merged = merge_ranges(ranges)
          return text if merged.empty?

          result = +""
          cursor = 0
          merged.each do |start, finish|
            result << text[cursor...start]
            result << ErrorDetails::REDACTED
            cursor = finish
          end
          result << text[cursor..]
          result
        end

        def merge_ranges(ranges)
          sorted = ranges.select { |start, finish| finish > start }.sort_by(&:first)
          sorted.each_with_object([]) do |(start, finish), merged|
            if merged.any? && start <= merged.last[1]
              merged.last[1] = [merged.last[1], finish].max
            else
              merged << [start, finish]
            end
          end
        end

        def truncate(text, limit: ErrorDetails::MAX_BODY_EXCERPT)
          return text if text.length <= limit

          "#{text[0, limit]}#{ErrorDetails::TRUNCATION_MARKER}"
        end
      end
    end
  end
end
