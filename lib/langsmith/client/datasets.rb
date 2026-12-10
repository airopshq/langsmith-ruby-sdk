# frozen_string_literal: true

module Langsmith
  class Client
    # Dataset endpoints: list, read, create and delete LangSmith datasets.
    module Datasets
      # List datasets, optionally filtered by ID, exact name, name fragment, data type or metadata.
      #
      # @param dataset_ids [String, Array<String>, nil] dataset IDs to filter by
      # @param dataset_name [String, nil] exact dataset name
      # @param dataset_name_contains [String, nil] substring of the dataset name
      # @param data_type [String, Array<String>, nil] dataset data type (e.g. "kv", "llm", "chat")
      # @param metadata [Hash, nil] metadata filter
      # @param limit [Integer, nil] max number of datasets (nil returns every page)
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Array<Hash>] dataset objects
      # @raise [APIError] if the request fails
      def list_datasets(dataset_ids: nil, dataset_name: nil, dataset_name_contains: nil, data_type: nil, metadata: nil,
                        limit: nil, tenant_id: nil)
        return [] if no_rows?(limit)
        return [] if empty_filter?(dataset_ids) || empty_filter?(data_type)

        params = {}
        params[:id] = Array(dataset_ids) unless dataset_ids.nil?
        params[:name] = dataset_name unless dataset_name.nil?
        params[:name_contains] = dataset_name_contains unless dataset_name_contains.nil?
        params[:data_type] = data_type unless data_type.nil?
        params[:metadata] = JSON.generate(metadata) unless metadata.nil?

        paginate("/api/v1/datasets", params: params, limit: limit, tenant_id: resolve_tenant_id(tenant_id))
      end

      # Read a single dataset by ID or by exact name.
      #
      # @param dataset_id [String, nil] the dataset ID
      # @param dataset_name [String, nil] the exact dataset name
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash] the dataset object
      # @raise [ArgumentError] unless exactly one of dataset_id / dataset_name is given
      # @raise [APIError] if the request fails, or with status 404 when the dataset does not exist
      def read_dataset(dataset_id: nil, dataset_name: nil, tenant_id: nil)
        unless dataset_id.nil? ^ dataset_name.nil?
          raise ArgumentError, "Provide exactly one of dataset_id: or dataset_name:"
        end

        tenant_id = resolve_tenant_id(tenant_id)
        return get("/api/v1/datasets/#{dataset_id}", tenant_id: tenant_id) unless dataset_id.nil?

        find_by_name("/api/v1/datasets", dataset_name, "Dataset", tenant_id: tenant_id)
      end

      # Create a dataset.
      #
      # @param name [String] dataset name
      # @param description [String, nil] optional description
      # @param data_type [String, nil] data type (defaults to the API's "kv")
      # @param metadata [Hash, nil] metadata, sent as `extra.metadata` (Python SDK convention);
      #   read it back from `dataset[:metadata]`
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash] the created dataset object
      # @raise [APIError] if the request fails (409 when the name is taken)
      def create_dataset(name:, description: nil, data_type: nil, metadata: nil, tenant_id: nil)
        payload = { name: name }
        payload[:description] = description unless description.nil?
        payload[:data_type] = data_type unless data_type.nil?
        payload[:extra] = { metadata: metadata } unless metadata.nil?

        post("/api/v1/datasets", payload, tenant_id: resolve_tenant_id(tenant_id))
      end

      # Delete a dataset.
      #
      # @param dataset_id [String] the dataset ID to delete
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash, nil] the API response body (not meaningful)
      # @raise [APIError] if the request fails, or with status 404 when the dataset does not exist
      def delete_dataset(dataset_id:, tenant_id: nil)
        delete("/api/v1/datasets/#{dataset_id}", tenant_id: resolve_tenant_id(tenant_id))
      end
    end
  end
end
