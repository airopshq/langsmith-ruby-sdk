# frozen_string_literal: true

module Langsmith
  class BatchProcessor
    # Formats the log line for a failed batch send, including the HTTP status and a
    # bounded, redacted response-body excerpt.
    module FailureMessage
      module_function

      def build(param_key, tenant_id, error)
        message = Client::ErrorDetails.redact(error.message, redact: [Langsmith.configuration.api_key])
        "Failed to send #{param_key} for tenant #{tenant_label(tenant_id)}: #{message}#{details(error, message)}"
      rescue StandardError
        plain(param_key, tenant_id, error)
      end

      def plain(param_key, tenant_id, error)
        message = "Failed to send #{param_key} for tenant #{tenant_label(tenant_id)}"
        status = error.respond_to?(:status_code) ? error.status_code : nil
        status.nil? ? message : "#{message} (status: #{status})"
      rescue StandardError
        "Failed to send #{param_key} (error details unavailable)"
      end

      # A UTF-8-safe label so an odd tenant encoding can never break the log line.
      def tenant_label(tenant_id)
        return "(default)" if tenant_id.nil? || tenant_id.to_s.empty?

        tenant_id.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      rescue StandardError
        "(unavailable)"
      end

      # Add the HTTP status and the error's excerpt unless the message already includes it.
      def details(error, message)
        parts = []
        parts << "status: #{error.status_code}" unless error.status_code.nil?
        excerpt = error.body_excerpt
        parts << "response_body: #{excerpt}" if excerpt && !includes_excerpt?(message, excerpt)
        parts.empty? ? "" : " (#{parts.join(", ")})"
      end

      def includes_excerpt?(message, excerpt)
        message.include?(excerpt)
      rescue StandardError
        false
      end
    end
  end
end
