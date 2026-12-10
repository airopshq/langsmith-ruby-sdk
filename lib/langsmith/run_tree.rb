# frozen_string_literal: true

require_relative "run"
require_relative "context"

module Langsmith
  # RunTree manages the creation and lifecycle of trace runs.
  # It handles parent-child relationships and coordinates with the batch processor.
  class RunTree
    attr_reader :run

    def initialize(
      name:,
      run_type: "chain",
      inputs: nil,
      metadata: nil,
      tags: nil,
      extra: nil,
      parent_run_id: nil,
      tenant_id: nil,
      project: nil
    )
      effective_parent_id = parent_run_id || Context.current_parent_run_id
      effective_tenant_id = tenant_id || Context.current_run&.tenant_id

      # Child traces must use the same project as their parent to keep the trace tree together.
      effective_project = Context.current_run&.session_name || project
      effective_trace_id = Context.current_run&.trace_id
      parent_dotted_order = Context.current_run&.dotted_order

      # Inject evaluation context: session_id on ALL runs, reference_example_id only on root runs.
      eval_ctx = Context.evaluation_context
      effective_session_id = eval_ctx&.dig(:experiment_id)
      effective_ref_example_id = eval_ctx&.dig(:example_id) unless effective_parent_id

      @run = Run.new(
        name: name,
        run_type: run_type,
        inputs: inputs,
        parent_run_id: effective_parent_id,
        metadata: metadata,
        tags: tags,
        extra: extra,
        tenant_id: effective_tenant_id,
        session_name: effective_project,
        trace_id: effective_trace_id,
        parent_dotted_order: parent_dotted_order,
        reference_example_id: effective_ref_example_id,
        session_id: effective_session_id
      )

      register_evaluation_root_run(effective_parent_id)
      @posted_start = @posted_end = false
    end

    # Post the run start to LangSmith
    def post_start
      return if @posted_start || !Langsmith.tracing_enabled?

      Langsmith.batch_processor.enqueue_create(@run)
      @posted_start = true
    end

    # Post the run end to LangSmith
    def post_end
      return if @posted_end || !Langsmith.tracing_enabled?

      Langsmith.batch_processor.enqueue_update(@run)
      @posted_end = true
    end

    # Execute a block within this run's context.
    #
    # The block's return value is always returned unchanged. Outputs are recorded
    # from the value returned by the block unless the block set them explicitly
    # on the run (via `run.outputs =` or {#set_outputs}); explicit outputs win.
    #
    # @param process_outputs [#call, nil] callable that receives the block's return
    #   value and returns the outputs to record; used only when the block did not set
    #   outputs explicitly. A Hash is recorded unchanged; nil, a Run or a RunTree
    #   records no outputs; any other value is wrapped as `{ result: value }`. If it
    #   raises a StandardError, outputs are dropped, a warning is logged, and the run
    #   is not marked as errored (other exceptions propagate).
    # @yield [Run] the run object
    # @return [Object] the return value of the block
    # @raise [ArgumentError] if process_outputs is given and does not respond to #call
    def execute(process_outputs: nil, &_block)
      validate_process_outputs!(process_outputs)

      begin
        return yield(@run) unless Langsmith.tracing_enabled?

        post_start

        Context.with_run(@run) do
          result = yield(@run)
          finalize_outputs(result, process_outputs)
          result
        end
      rescue StandardError => e
        @run.finish(error: e)
        raise
      ensure
        post_end if Langsmith.tracing_enabled?
      end
    end

    # Convenience methods that delegate to the run
    def add_metadata(...)
      @run.add_metadata(...)
    end

    def add_tags(...)
      @run.add_tags(...)
    end

    def set_inputs(inputs)
      @run.inputs = inputs
    end

    def set_outputs(outputs)
      @run.outputs = outputs
    end

    def set_token_usage(...)
      @run.set_token_usage(...)
    end

    def set_model(...)
      @run.set_model(...)
    end

    def set_streaming_metrics(...)
      @run.set_streaming_metrics(...)
    end

    def id
      @run.id
    end

    def parent_run_id
      @run.parent_run_id
    end

    # Create a child run tree
    def create_child(name:, run_type: "chain", **kwargs)
      RunTree.new(
        name: name,
        run_type: run_type,
        parent_run_id: @run.id,
        **kwargs
      )
    end

    private

    # Register the root run ID in evaluation context so the runner can
    # attach feedback to it later. Only root runs (no parent) register;
    # child runs must not overwrite.
    def register_evaluation_root_run(effective_parent_id)
      return unless effective_parent_id.nil? && Context.evaluating?

      Context.set_evaluation_root_run_id(@run.id)
      Context.set_evaluation_root_run_tenant_id(@run.tenant_id)
    end

    # Sanitize block results to prevent circular references.
    # When users call methods like `run.add_metadata(...)` as the last line,
    # the Run object itself becomes the result, creating a circular reference.
    def sanitize_outputs(result)
      case result
      when Run, RunTree, nil
        # Run/RunTree objects would create circular reference, nil means no output
        nil
      else
        { result: result }
      end
    end

    def validate_process_outputs!(process_outputs)
      return if process_outputs.nil? || process_outputs.respond_to?(:call)

      raise ArgumentError, "process_outputs must respond to #call (got #{process_outputs.class})"
    end

    # Record outputs for a finished block, unless the block already set them.
    # `Run#finish` always updates the end time, so it is called on every path.
    def finalize_outputs(result, process_outputs)
      return @run.finish unless @run.outputs.nil?

      outputs = process_outputs ? processed_outputs(result, process_outputs) : sanitize_outputs(result)
      @run.finish(outputs: outputs)
    end

    def processed_outputs(result, process_outputs)
      processed = process_outputs.call(result)
      return processed if processed.is_a?(Hash)

      sanitize_outputs(processed)
    rescue StandardError => e
      warn "[Langsmith] process_outputs failed for run \"#{@run.name}\"; dropping outputs: #{e.class}: #{e.message}"
      { ls_error: "Processing failed; outputs dropped (process_outputs: #{exception_class_name(e)})" }
    end

    # Only the class name is uploaded: exception messages can echo secret payloads.
    def exception_class_name(error)
      name = error.class.name
      name.nil? || name.empty? ? "unknown" : name
    end
  end
end
