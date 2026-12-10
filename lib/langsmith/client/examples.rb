# frozen_string_literal: true

module Langsmith
  class Client
    # Example endpoints: list (paging through the dataset), read, create and update examples.
    module Examples
      # List the examples of a dataset, paging through it until `limit` is reached.
      #
      # With `limit: nil` every example of the dataset is returned; `limit: n` returns at most
      # n examples in total and `offset:` is the offset of the first example.
      #
      # @param dataset_id [String] the dataset ID to fetch examples from
      # @param example_ids [String, Array<String>, nil] only these example IDs
      # @param as_of [Time, String, nil] only modifications on or before this time
      # @param splits [String, Array<String>, nil] only examples in these splits
      # @param metadata [Hash, nil] metadata filter
      # @param limit [Integer, nil] max number of examples (nil returns the whole dataset)
      # @param offset [Integer, nil] number of examples to skip
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Array<Hash>] example objects, newest first
      # @raise [APIError] if the request fails
      def list_examples(dataset_id:, example_ids: nil, as_of: nil, splits: nil, metadata: nil, limit: nil, offset: nil,
                        tenant_id: nil)
        return [] if empty_filter?(example_ids) || empty_filter?(splits)
        return [] if no_rows?(limit)

        params = { dataset: dataset_id }
        params[:id] = Array(example_ids) unless example_ids.nil?
        params[:as_of] = format_time(as_of) unless as_of.nil?
        params[:splits] = Array(splits) unless splits.nil?
        params[:metadata] = JSON.generate(metadata) unless metadata.nil?

        paginate("/api/v1/examples", params: params, limit: limit, offset: offset,
                                     tenant_id: resolve_tenant_id(tenant_id))
      end

      # Read a single example.
      #
      # @param example_id [String] the example ID
      # @param as_of [Time, String, nil] read the example as of this dataset version or time
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash] the example object
      # @raise [APIError] if the request fails, or with status 404 when the example does not exist
      def read_example(example_id:, as_of: nil, tenant_id: nil)
        params = {}
        params[:as_of] = format_time(as_of) unless as_of.nil?

        get("/api/v1/examples/#{example_id}", params: params, tenant_id: resolve_tenant_id(tenant_id))
      end

      # Create an example in a dataset.
      #
      # @param dataset_id [String] the dataset to add the example to
      # @param inputs [Hash] example inputs
      # @param outputs [Hash, nil] reference outputs
      # @param metadata [Hash, nil] example metadata
      # @param split [String, Array<String>, nil] split(s) the example belongs to
      # @param example_id [String, nil] client-generated example ID
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash] the created example object
      # @raise [APIError] if the request fails
      def create_example(dataset_id:, inputs:, outputs: nil, metadata: nil, split: nil, example_id: nil,
                         tenant_id: nil)
        payload = { dataset_id: dataset_id, inputs: inputs }
        payload[:outputs] = outputs unless outputs.nil?
        payload[:metadata] = metadata unless metadata.nil?
        payload[:split] = split unless split.nil?
        payload[:id] = example_id unless example_id.nil?

        post("/api/v1/examples", payload, tenant_id: resolve_tenant_id(tenant_id))
      end

      # Update an example; only the given (non-nil) fields are sent.
      #
      # @param example_id [String] the example ID
      # @param inputs [Hash, nil] new inputs (replaces the existing ones)
      # @param outputs [Hash, nil] new outputs (replaces the existing ones)
      # @param metadata [Hash, nil] new metadata (replaces the existing metadata)
      # @param split [String, Array<String>, nil] new split(s) (replaces the existing ones)
      # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
      # @return [Hash] the API response body
      # @raise [APIError] if the request fails, or with status 404 when the example does not exist
      def update_example(example_id:, inputs: nil, outputs: nil, metadata: nil, split: nil, tenant_id: nil)
        payload = {}
        payload[:inputs] = inputs unless inputs.nil?
        payload[:outputs] = outputs unless outputs.nil?
        payload[:metadata] = metadata unless metadata.nil?
        payload[:split] = split unless split.nil?

        patch("/api/v1/examples/#{example_id}", payload, tenant_id: resolve_tenant_id(tenant_id))
      end
    end
  end
end
