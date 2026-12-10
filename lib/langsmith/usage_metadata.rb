# frozen_string_literal: true

module Langsmith
  # Normalizes and merges `extra.metadata.usage_metadata` values used by
  # {Run#set_token_usage}.
  #
  # The accepted keys mirror the LangSmith Python SDK's `UsageMetadata` schema,
  # which records token counts, token details (cache reads, reasoning, ...) and
  # costs together.
  #
  # @api private
  module UsageMetadata
    # Usage metadata keys whose values are nested detail hashes.
    DETAIL_KEYS = %i[
      input_token_details
      output_token_details
      input_cost_details
      output_cost_details
    ].freeze

    module_function

    # Merges the given values into an existing usage metadata hash.
    #
    # Existing values are kept unless a non-nil value replaces them, and detail
    # hashes are merged key by key. Returns nil when there is nothing to store.
    #
    # @param existing [Hash, nil] current usage metadata, with string or symbol keys
    # @return [Hash, nil] a new normalized hash, or nil when it would be empty
    def merge(existing, input_tokens: nil, output_tokens: nil, total_tokens: nil,
              input_token_details: nil, output_token_details: nil,
              input_cost: nil, output_cost: nil, total_cost: nil,
              input_cost_details: nil, output_cost_details: nil)
      details = {
        input_token_details: input_token_details,
        output_token_details: output_token_details,
        input_cost_details: input_cost_details,
        output_cost_details: output_cost_details
      }
      details.each { |name, value| validate_detail!(name, value) }

      merged = normalize(existing)
      apply_scalars(
        merged,
        input_tokens: input_tokens,
        output_tokens: output_tokens,
        input_cost: input_cost,
        output_cost: output_cost,
        total_cost: total_cost
      )
      details.each { |name, value| merge_detail!(merged, name, value) }
      apply_total!(merged, input_tokens: input_tokens, output_tokens: output_tokens, total_tokens: total_tokens)

      merged.empty? ? nil : merged
    end

    # @api private
    def validate_detail!(name, value)
      return if value.nil? || value.is_a?(Hash)

      raise ArgumentError, "#{name} must be a Hash or nil, got #{value.class}"
    end

    # Copies an existing hash with symbol keys and without nil entries.
    # Detail hashes that normalize to empty are omitted entirely.
    #
    # @api private
    def normalize(existing)
      return {} unless existing.is_a?(Hash)

      existing.each_with_object({}) do |(key, value), result|
        next if value.nil?

        sym = to_symbol(key)
        if DETAIL_KEYS.include?(sym)
          detail = value.is_a?(Hash) ? symbolize_hash(value) : deep_dup(value)
          result[sym] = detail unless detail.is_a?(Hash) && detail.empty?
        else
          result[sym] = deep_dup(value)
        end
      end
    end

    # Copies a detail hash with symbol keys and deep-copied values, dropping nil entries.
    #
    # @api private
    def symbolize_hash(value)
      return value unless value.is_a?(Hash)

      value.each_with_object({}) do |(key, entry), result|
        result[to_symbol(key)] = deep_dup(entry) unless entry.nil?
      end
    end

    # Recursively copies Hash/Array values and mutable Strings so later mutation by
    # the caller or of a previously stored hash cannot change the stored usage
    # metadata. Frozen strings and other values (numbers, symbols, booleans, nil)
    # are returned as-is.
    #
    # @api private
    def deep_dup(value)
      case value
      when Hash
        value.transform_values { |entry| deep_dup(entry) }
      when Array
        value.map { |entry| deep_dup(entry) }
      when String
        value.frozen? ? value : value.dup
      else
        value
      end
    end

    # @api private
    def to_symbol(key)
      key.respond_to?(:to_sym) ? key.to_sym : key
    end

    # @api private
    def apply_scalars(merged, input_tokens:, output_tokens:, input_cost:, output_cost:, total_cost:)
      {
        input_tokens: input_tokens,
        output_tokens: output_tokens,
        input_cost: input_cost,
        output_cost: output_cost,
        total_cost: total_cost
      }.each do |key, value|
        merged[key] = value unless value.nil?
      end
    end

    # @api private
    def merge_detail!(merged, name, value)
      return if value.nil?

      incoming = symbolize_hash(value)
      return if incoming.empty?

      current = merged[name]
      merged[name] = current.is_a?(Hash) ? current.merge(incoming) : incoming
    end

    # @api private
    def apply_total!(merged, input_tokens:, output_tokens:, total_tokens:)
      unless total_tokens.nil?
        merged[:total_tokens] = total_tokens
        return
      end

      given_counts = !input_tokens.nil? || !output_tokens.nil?
      known_counts = merged.key?(:input_tokens) || merged.key?(:output_tokens)
      merged[:total_tokens] = sum_tokens(merged) if given_counts || (known_counts && !merged.key?(:total_tokens))
    end

    # @api private
    def sum_tokens(merged)
      (merged[:input_tokens] || 0) + (merged[:output_tokens] || 0)
    end
  end
end
