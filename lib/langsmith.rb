# frozen_string_literal: true

require_relative "langsmith/version"
require_relative "langsmith/errors"
require_relative "langsmith/configuration"
require_relative "langsmith/run"
require_relative "langsmith/remote_parent"
require_relative "langsmith/context"
require_relative "langsmith/client"
require_relative "langsmith/batch_processor"
require_relative "langsmith/in_memory_batch_processor"
require_relative "langsmith/capture"
require_relative "langsmith/run_tree"
require_relative "langsmith/evaluation"

module Langsmith
  class << self
    # Returns the current configuration.
    # @return [Configuration]
    def configuration
      @configuration ||= Configuration.new
    end

    # Configure Langsmith with a block.
    #
    # @example
    #   Langsmith.configure do |config|
    #     config.api_key = "ls_..."
    #     config.tracing_enabled = true
    #     config.project = "my-project"
    #   end
    #
    # @yield [Configuration] the configuration instance
    # @return [void]
    def configure
      yield(configuration)
      configuration.validate!
    end

    # Reset configuration (useful for testing).
    # @return [void]
    def reset_configuration!
      @configuration = Configuration.new
      @batch_processor = nil
      @client = nil
    end

    # Check if tracing is enabled and possible (has API key), or if an
    # in-memory capture is active.
    # @return [Boolean]
    def tracing_enabled?
      Capture.active? || configuration.tracing_possible?
    end

    # Returns the active capture router while a capture is running, otherwise
    # the batch processor (lazily initialized). A capture never creates or
    # mutates the real processor.
    # @return [BatchProcessor, Capture::Router]
    def batch_processor
      return Capture.router if Capture.active?

      @batch_processor ||= BatchProcessor.new
    end

    # Returns the HTTP client (lazily initialized).
    # @return [Client]
    def client
      @client ||= Client.new
    end

    # Main tracing API - execute a block within a traced context.
    #
    # @param name [String] Name of the operation being traced
    # @param run_type [String] Type of run ("chain", "llm", "tool", etc.)
    # @param inputs [Hash] Input data for the trace
    # @param metadata [Hash] Additional metadata
    # @param tags [Array<String>] Tags for filtering
    # @param extra [Hash] Extra data (e.g., token usage)
    # @param tenant_id [String] Tenant ID for multi-tenant scenarios (overrides global config)
    # @param project [String] Project name for this trace (overrides global config)
    #
    # @example Basic tracing
    #   Langsmith.trace("my_operation", run_type: "chain") do |run|
    #     run.add_metadata(user_id: "123")
    #     result = do_something()
    #     result
    #   end
    #
    # @example Nested traces
    #   Langsmith.trace("parent", run_type: "chain") do
    #     Langsmith.trace("child", run_type: "llm") do
    #       call_llm()
    #     end
    #   end
    #
    # @example Multi-tenant tracing
    #   Langsmith.trace("operation", tenant_id: "tenant-123") do |run|
    #     # This trace goes to tenant-123
    #   end
    #
    # @example Project-specific tracing
    #   Langsmith.trace("operation", project: "my-special-project") do |run|
    #     # This trace goes to my-special-project
    #   end
    #
    # @yield [Run] the run object for adding metadata, events, etc.
    # @return [Object] the return value of the block
    def trace(name, run_type: "chain", inputs: nil, metadata: nil, tags: nil, extra: nil, tenant_id: nil, project: nil,
              &block)
      run_tree = RunTree.new(
        name: name,
        run_type: run_type,
        inputs: inputs,
        metadata: metadata,
        tags: tags,
        extra: extra,
        tenant_id: tenant_id,
        project: project
      )

      run_tree.execute(&block)
    end

    # Continue a trace that started in another process.
    #
    # Parse `context` into a {RemoteParent} and make it the current parent for
    # the duration of the block, so traces started inside the block become
    # children of the remote run (same trace ID, dotted-order prefix, project,
    # tenant and experiment session). The previous context stack is restored
    # when the block returns or raises.
    #
    # `context` may be:
    # - a context hash from {Run#to_context} (String or Symbol keys). It is
    #   validated strictly and raises `ArgumentError` before the block runs when
    #   `dotted_order` is missing or malformed, when `id` / `trace_id` do not
    #   match it, or when a String field is not valid UTF-8.
    # - an HTTP header hash from {Run#to_headers}, including Rack env names such
    #   as `"HTTP_LANGSMITH_TRACE"`. Headers are untrusted, so invalid values
    #   never raise: the block runs with the current context unchanged (a
    #   malformed `langsmith-trace` emits a single warning).
    # - `nil`, an empty Hash, or a Hash without LangSmith keys: no parent. The
    #   block receives nil and the current context is unchanged, so outside a
    #   trace the traces inside it are root traces, while inside an existing
    #   trace they stay children of the current run.
    #
    # Parsing always happens before the block runs, whether or not tracing is
    # enabled. When a parent was parsed, {current_run} returns the
    # {RemoteParent} inside the block and {tracing?} is true, even before a
    # trace starts.
    #
    # @param context [Hash, nil] context hash or HTTP headers
    #
    # @example Continue a trace passed as a Sidekiq JSON argument
    #   # Process A
    #   Langsmith.trace("request") { MyJob.perform_async(Langsmith.current_run.to_context) }
    #
    #   # Process B (Sidekiq worker)
    #   class MyJob
    #     include Sidekiq::Job
    #
    #     def perform(context)
    #       Langsmith.with_parent(context) do |parent|
    #         Langsmith.trace("job", inputs: { parent: parent&.id }) do
    #           do_work
    #         end
    #       end
    #       Langsmith.flush
    #     end
    #   end
    #
    # @example Continue a trace across an HTTP call
    #   # Process A
    #   headers = Langsmith.current_run.to_headers
    #   Net::HTTP.get_response(URI(url), headers) # add your other headers too
    #
    #   # Process B, Rack middleware
    #   class LangsmithMiddleware
    #     def initialize(app)
    #       @app = app
    #     end
    #
    #     def call(env)
    #       Langsmith.with_parent(env) { @app.call(env) }
    #     end
    #   end
    #
    #   # Or with an explicit header hash
    #   Langsmith.with_parent("langsmith-trace" => env["HTTP_LANGSMITH_TRACE"],
    #                         "baggage" => env["HTTP_BAGGAGE"]) { @app.call(env) }
    #
    # @yield [RemoteParent, nil] the remote parent, or nil when there is none
    # @return [Object] the block's return value
    # @raise [ArgumentError] if no block is given, `context` is not a Hash, or a
    #   context hash is invalid
    def with_parent(context, &block)
      raise ArgumentError, "Langsmith.with_parent requires a block" unless block

      parent = RemoteParent.from(context)
      return block.call(nil) if parent.nil?

      Context.with_run(parent) { block.call(parent) }
    end

    # Flush all pending traces (blocking).
    # Useful before application shutdown or in tests.
    # @return [void]
    def flush
      batch_processor.flush
    end

    # Shutdown the batch processor gracefully.
    # @return [void]
    def shutdown
      batch_processor.shutdown
    end

    # Get the current run from context (if any).
    # @return [Run, nil]
    def current_run
      Context.current_run
    end

    # Check if we're currently inside a trace.
    # @return [Boolean]
    def tracing?
      Context.active?
    end
  end
end

# Load Rails integration if Rails is available
require_relative "langsmith/railtie" if defined?(Rails::Railtie)
