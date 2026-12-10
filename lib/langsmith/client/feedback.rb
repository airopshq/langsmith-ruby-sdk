# frozen_string_literal: true

module Langsmith
  class Client
    # Feedback endpoint: list the feedback attached to runs.
    module Feedback
      # List feedback, optionally filtered by runs, keys or source type.
      #
      # @param run_ids [String, Array<String>, nil] only feedback on these run IDs
      # @param feedback_key [String, Array<String>, nil] only feedback with these keys
      # @param feedback_source_type [String, Array<String>, nil] only feedback from these source types
      # @param limit [Integer, nil] max number of feedback rows (nil returns every page)
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Array<Hash>] feedback objects
      # @raise [APIError] if the request fails
      def list_feedback(run_ids: nil, feedback_key: nil, feedback_source_type: nil, limit: nil, tenant_id: nil)
        return [] if empty_filter?(run_ids) || empty_filter?(feedback_key) || empty_filter?(feedback_source_type)
        return [] if no_rows?(limit)

        params = {}
        params[:run] = Array(run_ids) unless run_ids.nil?
        params[:key] = Array(feedback_key) unless feedback_key.nil?
        params[:source] = Array(feedback_source_type) unless feedback_source_type.nil?

        paginate("/api/v1/feedback", params: params, limit: limit, tenant_id: resolve_tenant_id(tenant_id))
      end
    end
  end
end
