# frozen_string_literal: true

module Langsmith
  class Client
    # Project (tracer session) endpoints. An experiment is a project with a reference dataset.
    module Projects
      # List projects (tracer sessions), optionally filtered by ID, name or reference dataset.
      #
      # @param project_ids [String, Array<String>, nil] project IDs to filter by
      # @param name [String, nil] exact project name
      # @param name_contains [String, nil] substring of the project name
      # @param reference_dataset_id [String, Array<String>, nil] only projects on these datasets
      # @param reference_free [Boolean, nil] only projects with (false) or without (true) a reference dataset
      # @param metadata [Hash, nil] metadata filter
      # @param include_stats [Boolean, nil] include run counts and feedback stats
      # @param limit [Integer, nil] max number of projects (nil returns every page)
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Array<Hash>] project objects
      # @raise [APIError] if the request fails
      def list_projects(project_ids: nil, name: nil, name_contains: nil, reference_dataset_id: nil, reference_free: nil,
                        metadata: nil, include_stats: nil, limit: nil, tenant_id: nil)
        return [] if empty_filter?(project_ids) || empty_filter?(reference_dataset_id)
        return [] if no_rows?(limit)

        params = {}
        params[:id] = Array(project_ids) unless project_ids.nil?
        params[:name] = name unless name.nil?
        params[:name_contains] = name_contains unless name_contains.nil?
        params[:reference_dataset] = Array(reference_dataset_id) unless reference_dataset_id.nil?
        params[:reference_free] = reference_free unless reference_free.nil?
        params[:metadata] = JSON.generate(metadata) unless metadata.nil?
        params[:include_stats] = include_stats unless include_stats.nil?

        paginate("/api/v1/sessions", params: params, limit: limit, tenant_id: resolve_tenant_id(tenant_id))
      end

      # Read a single project by ID or by exact name.
      #
      # @param project_id [String, nil] the project ID
      # @param project_name [String, nil] the exact project name
      # @param include_stats [Boolean] include run counts and feedback stats
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash] the project object
      # @raise [ArgumentError] unless exactly one of project_id / project_name is given
      # @raise [APIError] if the request fails, or with status 404 when the project does not exist
      def read_project(project_id: nil, project_name: nil, include_stats: false, tenant_id: nil)
        unless project_id.nil? ^ project_name.nil?
          raise ArgumentError, "Provide exactly one of project_id: or project_name:"
        end

        tenant_id = resolve_tenant_id(tenant_id)
        stats = include_stats ? { include_stats: true } : {}
        return get("/api/v1/sessions/#{project_id}", params: stats, tenant_id: tenant_id) unless project_id.nil?

        find_by_name("/api/v1/sessions", project_name, "Project", params: stats, tenant_id: tenant_id)
      end
    end
  end
end
