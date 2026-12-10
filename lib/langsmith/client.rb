# frozen_string_literal: true

require "faraday"
require "faraday/net_http_persistent"
require "faraday/retry"
require "json"
require "time"

require_relative "client/error_details"
require_relative "client/datasets"
require_relative "client/examples"
require_relative "client/feedback"
require_relative "client/projects"
require_relative "client/runs"

module Langsmith
  # HTTP client for communicating with the LangSmith API.
  # Handles authentication, retries, and batch operations.
  class Client
    # Raised when API requests fail.
    class APIError < Langsmith::Error
      # Sentinel distinguishing an omitted `body_excerpt:` from an explicitly nil excerpt.
      # An explicit nil means "no safe excerpt could be built", so it is never recomputed.
      NOT_GIVEN = Object.new.freeze

      # @return [Integer, nil] HTTP status code
      attr_reader :status_code

      # @return [Hash, String, nil] response body
      attr_reader :response_body

      # Returns a bounded, redacted excerpt of the response body.
      # Precomputed by {Client#handle_response}; custom clients that only pass a raw
      # `response_body` get a lazy excerpt computed with the configured API key.
      #
      # @return [String, nil]
      def body_excerpt
        return @body_excerpt unless @body_excerpt.equal?(NOT_GIVEN)

        ErrorDetails.body_excerpt(@response_body, redact: [Langsmith.configuration.api_key])
      end

      # @param message [String] error message
      # @param status_code [Integer, nil] HTTP status code
      # @param response_body [Hash, String, nil] response body
      # @param body_excerpt [String, nil] precomputed, already-redacted body excerpt
      def initialize(message, status_code: nil, response_body: nil, body_excerpt: NOT_GIVEN)
        super(message)
        @status_code = status_code
        @response_body = response_body
        @body_excerpt = body_excerpt
      end
    end

    RETRYABLE_EXCEPTIONS = [
      Faraday::ConnectionFailed,
      Faraday::TimeoutError,
      # faraday-retry signals a retryable status by raising this; without it `retry_statuses` never fires.
      Faraday::RetriableResponse
    ].freeze

    RETRY_STATUSES = [429, 500, 502, 503, 504].freeze

    # Largest page size accepted by the LangSmith API.
    MAX_PAGE_SIZE = 100

    # Upper bound for retry sleeps, including a server-sent `Retry-After`.
    MAX_RETRY_INTERVAL = 30

    # Error body field that signals an org-scoped key used without a workspace.
    ORG_SCOPED_KEY_ERROR = "org_scoped_key_requires_workspace"

    # Messages for statuses that do not need the response body to explain themselves.
    STATUS_MESSAGES = {
      400 => "Bad request",
      401 => "Unauthorized: Invalid API key",
      404 => "Not found",
      409 => "Conflict",
      413 => "Payload too large: reduce the batch size or run size",
      429 => "Rate limited"
    }.freeze

    ORG_SCOPED_KEY_MESSAGE = "Forbidden: This API key is org-scoped and requires a workspace. " \
                             "Set config.tenant_id (or LANGSMITH_TENANT_ID), or pass tenant_id:, " \
                             "to the workspace ID."

    FORBIDDEN_MESSAGE = "Forbidden: the API key is invalid or cannot access this workspace. " \
                        "Check the API key and the tenant_id (X-Tenant-Id)."

    include Datasets
    include Examples
    include Feedback
    include Projects
    include Runs

    # Creates a new Client instance.
    #
    # @param api_key [String, nil] API key (defaults to configuration)
    # @param endpoint [String, nil] API endpoint (defaults to configuration)
    # @param timeout [Integer, nil] request timeout in seconds (defaults to configuration)
    # @param max_retries [Integer, nil] max retry attempts (defaults to configuration)
    def initialize(api_key: nil, endpoint: nil, timeout: nil, max_retries: nil)
      config = Langsmith.configuration
      @api_key = api_key || config.api_key
      @endpoint = endpoint || config.endpoint
      @timeout = timeout || config.timeout
      @max_retries = max_retries || config.max_retries
    end

    # Create a new run.
    #
    # @param run [Run] the run to create
    # @return [Hash] API response
    # @raise [APIError] if the request fails
    def create_run(run)
      post("/runs", run.to_h, tenant_id: run.tenant_id)
    end

    # Update an existing run (typically when it ends).
    #
    # @param run [Run] the run to update
    # @return [Hash] API response
    # @raise [APIError] if the request fails
    def update_run(run)
      patch("/runs/#{run.id}", run.to_h, tenant_id: run.tenant_id)
    end

    # Batch create/update runs using pre-serialized hashes.
    # Used by BatchProcessor which snapshots run data at enqueue time.
    #
    # @param post_runs [Array<Hash>] run hashes to create
    # @param patch_runs [Array<Hash>] run hashes to update
    # @param tenant_id [String, nil] tenant ID for the request
    # @return [Hash, nil] API response
    # @raise [APIError] if the request fails
    def batch_ingest(post_runs: [], patch_runs: [], tenant_id: nil)
      return if post_runs.empty? && patch_runs.empty?

      payload = {}
      payload[:post] = post_runs unless post_runs.empty?
      payload[:patch] = patch_runs unless patch_runs.empty?

      post("/runs/batch", payload, tenant_id: tenant_id)
    end

    # Create a new experiment (tracer session) linked to a dataset.
    #
    # @param name [String] experiment name
    # @param dataset_id [String] reference dataset ID
    # @param description [String, nil] optional experiment description
    # @param metadata [Hash, nil] optional metadata (stored as `extra`)
    # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
    # @return [Hash] the created experiment object
    # @raise [APIError] if the request fails
    def create_experiment(name:, dataset_id:, description: nil, metadata: nil, tenant_id: nil)
      payload = {
        name: name,
        reference_dataset_id: dataset_id,
        start_time: Time.now.utc.iso8601
      }
      payload[:description] = description if description
      payload[:extra] = metadata if metadata

      post("/api/v1/sessions", payload, tenant_id: resolve_tenant_id(tenant_id))
    end

    # Close an experiment by setting its end time.
    #
    # @param experiment_id [String] the experiment (session) ID
    # @param end_time [String] ISO-8601 end time
    # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
    # @return [Hash] the updated experiment object
    # @raise [APIError] if the request fails
    def close_experiment(experiment_id:, end_time:, tenant_id: nil)
      patch("/api/v1/sessions/#{experiment_id}", { end_time: end_time }, tenant_id: resolve_tenant_id(tenant_id))
    end

    # Create feedback (a score/annotation) on a run.
    #
    # Float scores are rounded to 4 decimal places (a result of -0.0 is sent as 0.0)
    # because LangSmith rejects more precise scores. Integers and booleans are sent as
    # given (including `false`); nil scores, values and comments are omitted.
    #
    # @param run_id [String] UUID of the run to attach feedback to
    # @param key [String] metric name (e.g. "correctness")
    # @param score [Numeric, Boolean, nil] numeric score (typically 0.0-1.0)
    # @param value [String, Boolean, nil] categorical value (alternative to score)
    # @param comment [String, nil] explanation or reasoning
    # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
    # @return [Hash] the created feedback object
    # @raise [APIError] if the request fails
    def create_feedback(run_id:, key:, score: nil, value: nil, comment: nil, tenant_id: nil)
      payload = { run_id: run_id, key: key }
      payload[:score] = format_score(score) unless score.nil?
      payload[:value] = value unless value.nil?
      payload[:comment] = comment unless comment.nil?

      post("/api/v1/feedback", payload, tenant_id: resolve_tenant_id(tenant_id))
    end

    # Read a single run by ID.
    #
    # @param run_id [String] UUID of the run to fetch
    # @param tenant_id [String, nil] tenant ID (falls back to configured tenant_id)
    # @return [Hash] the run object (inputs, outputs, child_run_ids, tokens, etc.)
    # @raise [APIError] if the request fails
    def read_run(run_id:, tenant_id: nil)
      get("/api/v1/runs/#{run_id}", tenant_id: resolve_tenant_id(tenant_id))
    end

    private

    def resolve_tenant_id(tenant_id)
      tenant_id || Langsmith.configuration.tenant_id
    end

    # Round float scores to the 4 decimals LangSmith accepts, half to even like the Python SDK.
    def format_score(score)
      return score unless score.is_a?(Float)

      rounded = score.round(4, half: :even)
      rounded.zero? ? 0.0 : rounded
    end

    # Send a Time as ISO-8601 UTC with microsecond precision; pass Strings through.
    # `getutc` (not `utc`) keeps the caller's Time untouched and works on frozen Times.
    def format_time(value)
      value.is_a?(Time) ? value.getutc.iso8601(6) : value
    end

    # Filters documented as "String or Array" treat an explicitly empty Array as "match nothing".
    def empty_filter?(value)
      value.is_a?(Array) && value.empty?
    end

    # Guards the overall `limit:`: 0 means "no rows at all", negative values are rejected.
    def no_rows?(limit)
      raise ArgumentError, "limit: must not be negative" if limit&.negative?

      limit&.zero?
    end

    # Return the first row whose :name matches exactly, or raise a 404 APIError.
    def find_by_name(path, name, kind, params: {}, tenant_id: nil)
      rows = get(path, params: params.merge(name: name, limit: MAX_PAGE_SIZE), tenant_id: tenant_id)
      row = rows.find { |candidate| candidate[:name] == name }
      return row if row

      raise APIError.new("#{kind} \"#{name}\" not found", status_code: 404)
    end

    # Resolve the runs `session` filter, looking the project up by name when needed.
    def resolve_project_ids(project_id, project_name, tenant_id)
      return Array(project_id) unless project_id.nil?
      return nil if project_name.nil?

      [read_project(project_name: project_name, tenant_id: tenant_id)[:id]]
    end

    # Wrap a String-or-Array parameter into an Array, passing nil through.
    def array_or_nil(value)
      value.nil? ? nil : Array(value)
    end

    # Fetch every page (offset based) until the rows run out or `limit` is reached.
    def paginate(path, params:, limit:, offset: nil, tenant_id: nil)
      page_size = [limit || MAX_PAGE_SIZE, MAX_PAGE_SIZE].min
      rows = []
      start = offset || 0

      loop do
        page = get(path, params: params.merge(limit: page_size, offset: start), tenant_id: tenant_id)
        raise APIError, "Unexpected response from GET #{path}: expected an Array" unless page.is_a?(Array)

        rows.concat(page)
        break if page.length < page_size || (limit && rows.length >= limit)

        start += page.length
      end

      limit ? rows.first(limit) : rows
    end

    # Follow `cursors.next` until it runs out, stops advancing, a page is empty, or `limit` is reached.
    def paginate_cursor(path, body:, limit:, tenant_id: nil)
      page_size = [limit || MAX_PAGE_SIZE, MAX_PAGE_SIZE].min
      rows = []
      cursor = nil

      loop do
        payload = body.merge(limit: page_size)
        payload[:cursor] = cursor if cursor
        page, next_cursor = cursor_page(path, post(path, payload, tenant_id: tenant_id))
        rows.concat(page)
        break if next_cursor.nil? || next_cursor == cursor || page.empty? || (limit && rows.length >= limit)

        cursor = next_cursor
      end

      limit ? rows.first(limit) : rows
    end

    # Runs query responses must be a Hash with a `runs` Array; `cursors` may be missing or empty.
    def cursor_page(path, response)
      runs = response.is_a?(Hash) ? response[:runs] : nil
      return [runs, response.dig(:cursors, :next)] if runs.is_a?(Array)

      raise APIError, "Unexpected response from POST #{path}: expected a \"runs\" Array"
    end

    # Read-only POSTs are safe to replay on a retryable status; every other POST/PATCH is not.
    def retryable_post?(env)
      env[:method] == :post && env[:url].path.end_with?("/runs/query")
    end

    def get(path, params: {}, tenant_id: nil)
      request(:get, path, params, tenant_id: tenant_id)
    end

    def post(path, body, tenant_id: nil)
      request(:post, path, body, tenant_id: tenant_id)
    end

    def patch(path, body, tenant_id: nil)
      request(:patch, path, body, tenant_id: tenant_id)
    end

    def delete(path, tenant_id: nil)
      request(:delete, path, tenant_id: tenant_id)
    end

    def request(method, path, payload = nil, tenant_id: nil)
      response = connection.public_send(method, path, payload) do |req|
        req.headers["X-Tenant-Id"] = tenant_id if tenant_id
      end
      handle_response(response)
    rescue Faraday::ConnectionFailed, Faraday::TimeoutError => e
      raise APIError, "Network error: #{e.message}"
    rescue Faraday::Error => e
      # Raised by retry middleware when retries are exhausted
      raise APIError, "Request failed: #{e.message}" unless e.respond_to?(:response) && e.response

      handle_response(e.response)
    end

    def connection
      @connection ||= Faraday.new(url: @endpoint) do |f|
        f.request :json
        f.response :json, parser_options: { symbolize_names: true }
        f.request :retry,
                  max: @max_retries,
                  interval: 0.5,
                  interval_randomness: 0.5,
                  backoff_factor: 2,
                  exceptions: RETRYABLE_EXCEPTIONS,
                  retry_statuses: RETRY_STATUSES,
                  max_interval: MAX_RETRY_INTERVAL,
                  retry_if: ->(env, _exception) { retryable_post?(env) }

        f.headers["X-API-Key"] = @api_key
        f.headers["User-Agent"] = "langsmith-sdk-ruby/#{Langsmith::VERSION}"

        f.options.timeout = @timeout
        f.options.open_timeout = @timeout
        # LangSmith (FastAPI) expects repeated params (`id=a&id=b`), not `id[]=a`.
        f.options.params_encoder = Faraday::FlatParamsEncoder

        f.adapter :net_http_persistent
      end
    end

    def handle_response(response)
      status = response.status
      return response.body if status.between?(200, 299)

      excerpt = body_excerpt(response.body)
      raise APIError.new(
        error_message(status, response.body, excerpt),
        status_code: status,
        response_body: response.body,
        body_excerpt: excerpt
      )
    end

    def error_message(status, body, excerpt)
      case status
      when 403
        forbidden_message(body)
      when 422
        excerpt ? "Unprocessable entity: #{excerpt}" : "Unprocessable entity"
      when 500..599
        "Server error"
      else
        STATUS_MESSAGES.fetch(status) { "Request failed with HTTP status #{status}" }
      end
    end

    def forbidden_message(body)
      org_scoped_key_error?(body) ? ORG_SCOPED_KEY_MESSAGE : FORBIDDEN_MESSAGE
    end

    # The body may be a symbolized Hash (Faraday JSON), a String-keyed Hash or a raw JSON String.
    def org_scoped_key_error?(body)
      body_error(body) == ORG_SCOPED_KEY_ERROR
    rescue StandardError
      false
    end

    def body_error(body)
      case body
      when Hash
        body[:error] || body["error"]
      when String
        parsed = JSON.parse(body)
        parsed.is_a?(Hash) ? (parsed["error"] || parsed[:error]) : nil
      end
    end

    def body_excerpt(body)
      ErrorDetails.body_excerpt(body, redact: [Langsmith.configuration.api_key, @api_key])
    end
  end
end
