# frozen_string_literal: true

module Langsmith
  class Client
    # Run query endpoint: list runs with cursor pagination.
    module Runs
      # List runs, following the response cursor until it runs out or `limit` is reached.
      #
      # @param project_id [String, Array<String>, nil] project (session) ID(s) to filter by
      # @param project_name [String, nil] exact project name (resolved to its ID)
      # @param trace_id [String, nil] only runs in this trace
      # @param run_type [String, nil] only runs of this type (e.g. "chain", "llm")
      # @param reference_example_id [String, Array<String>, nil] only runs linked to these examples
      # @param parent_run_id [String, nil] only direct children of this run
      # @param run_ids [String, Array<String>, nil] only these run IDs
      # @param is_root [Boolean, nil] only root runs (true) or only non-root runs (false)
      # @param error [Boolean, nil] only failed (true) or only successful (false) runs
      # @param filter [String, nil] LangSmith filter expression
      # @param trace_filter [String, nil] filter on the trace's root run
      # @param tree_filter [String, nil] filter on any run in the trace
      # @param start_time [Time, String, nil] only runs starting at or after this time
      # @param select [String, Array<String>, nil] fields to return
      # @param limit [Integer, nil] max number of runs (nil returns every page)
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Array<Hash>] run objects
      # @raise [ArgumentError] when both project_id and project_name are given
      # @raise [APIError] if the request fails, or with status 404 when project_name does not exist
      def list_runs(project_id: nil, project_name: nil, trace_id: nil, run_type: nil, reference_example_id: nil,
                    parent_run_id: nil, run_ids: nil, is_root: nil, error: nil, filter: nil, trace_filter: nil,
                    tree_filter: nil, start_time: nil, select: nil, limit: nil, tenant_id: nil)
        raise ArgumentError, "Provide project_id: or project_name:, not both" if project_id && project_name
        return [] if no_rows?(limit)
        return [] if empty_filter?(run_ids) || empty_filter?(project_id) || empty_filter?(reference_example_id)

        tenant_id = resolve_tenant_id(tenant_id)
        # `compact` drops unset filters but keeps `false` (e.g. is_root: false, error: false).
        body = {
          session: resolve_project_ids(project_id, project_name, tenant_id),
          trace: trace_id,
          run_type: run_type,
          reference_example: array_or_nil(reference_example_id),
          parent_run: parent_run_id,
          id: array_or_nil(run_ids),
          is_root: is_root,
          error: error,
          filter: filter,
          trace_filter: trace_filter,
          tree_filter: tree_filter,
          start_time: format_time(start_time),
          select: array_or_nil(select)
        }.compact

        paginate_cursor("/api/v1/runs/query", body: body, limit: limit, tenant_id: tenant_id)
      end
    end
  end
end
