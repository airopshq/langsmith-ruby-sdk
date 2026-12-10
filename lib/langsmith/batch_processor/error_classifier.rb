# frozen_string_literal: true

require "faraday"
require "socket"
require "timeout"

module Langsmith
  class BatchProcessor
    # Decides whether a failed batch send may succeed on a later attempt.
    #
    # Retryable failures are transient: network-level errors, timeouts,
    # request timeouts (408), rate limits (429) and server errors (5xx).
    # Everything else (400, 401, 403, 404, 409, 413, 422, ...) and unexpected
    # non-network exceptions such as JSON::GeneratorError are deterministic, so
    # retrying them would repeat the same failure forever.
    module ErrorClassifier
      RETRYABLE_STATUSES = ([408, 429] + (500..599).to_a).freeze

      NETWORK_ERRORS = [
        Faraday::ConnectionFailed,
        Faraday::TimeoutError,
        Timeout::Error,
        SocketError,
        SystemCallError, # Errno::* such as ECONNRESET and EHOSTUNREACH
        IOError
      ].freeze

      module_function

      # @param error [StandardError] the error raised while sending a batch
      # @return [Boolean] true when the send may succeed on a later attempt
      def retryable?(error)
        return retryable_status?(error.status_code) if error.is_a?(Client::APIError)

        NETWORK_ERRORS.any? { |error_class| error.is_a?(error_class) }
      end

      # @param status_code [Integer, nil] HTTP status, nil for network failures
      # @return [Boolean]
      def retryable_status?(status_code)
        status_code.nil? || RETRYABLE_STATUSES.include?(status_code)
      end
    end
  end
end
