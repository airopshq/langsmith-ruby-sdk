# frozen_string_literal: true

require_relative "context/internals"

module Langsmith
  # Context manager for the current trace stack and evaluation state.
  #
  # On Ruby 3.2+ the state lives in Fiber storage (`Fiber[]`), so a new
  # `Thread.new`, `Fiber.new` or fiber-based library inherits a copy of the
  # creator's context automatically. Values are immutable and replaced on every
  # change (copy-on-write), so a child never mutates its parent's stack. Ruby
  # 3.1 has no `Fiber[]`; there the state falls back to `Thread.current[]`,
  # which is fiber-local and not inherited. Use {.capture} and {.with} to carry
  # a context to another thread or fiber explicitly on any Ruby version.
  #
  # An implicitly inherited context is ignored once it becomes stale (its
  # innermost run finished, or its evaluation ended). That stops a reused
  # thread-pool worker from attaching later work to a long-finished trace.
  module Context
    class << self
      # Returns the current run stack for this thread/fiber (frozen).
      def run_stack
        Engine.effective_state.stack
      end

      # Returns the current (topmost) run, or nil if no active trace
      def current_run
        run_stack.last
      end

      # Returns the current parent run ID for creating child runs
      def current_parent_run_id
        current_run&.id
      end

      # Push a run onto the context stack
      def push(run)
        previous = Engine.effective_state
        Engine.write_state(
          State.new(stack: previous.stack + [run], owner: Fiber.current, evaluation: previous.evaluation,
                    previous: previous)
        )
        run
      end

      # Pop a run from the context stack. Returns nil when the stack is empty.
      # A matching pop restores the exact previous State (including its owner),
      # so a balanced push/pop cannot adopt an inherited context.
      def pop
        state = Engine.effective_state
        return nil if state.stack.empty?

        preceding = state.previous
        if preceding && preceding.stack == state.stack[0...-1] && preceding.evaluation.equal?(state.evaluation)
          Engine.write_state(preceding)
        else
          # Keep the owner: a context inherited from another fiber must not be
          # adopted just because this fiber popped it without pushing first.
          Engine.write_state(
            State.new(stack: state.stack[0...-1], owner: state.owner, evaluation: state.evaluation)
          )
        end
        state.stack.last
      end

      # Execute a block with a run pushed onto the stack
      def with_run(run)
        previous = Engine.effective_state
        push(run)
        yield run
      ensure
        Engine.write_state(previous) if previous
      end

      # Clear the entire run stack and evaluation context (useful for testing)
      def clear!
        Engine.clear_inherited_context!
      end

      # Check if there's an active trace context
      def active?
        !run_stack.empty?
      end

      # Get the depth of the current trace (0 = root level)
      def depth
        run_stack.size
      end

      # Get the root run of the current trace tree
      def root_run
        run_stack.first
      end

      # Captures the current context into an immutable snapshot that can be
      # handed to another thread or fiber. The snapshot is opaque.
      #
      # @return [Snapshot]
      def capture
        state = Engine.effective_state
        Snapshot.new(stack: state.stack, evaluation: state.evaluation)
      end

      # Install a captured snapshot for the duration of the block in the
      # current thread/fiber, then restore the previous context (also on
      # exception). Explicitly installed snapshots are never stale.
      #
      # @param snapshot [Snapshot]
      # @return [Object] the block's return value
      def with(snapshot)
        valid = snapshot.is_a?(Snapshot)
        raise ArgumentError, "expected a Langsmith::Context::Snapshot, got #{snapshot.class}" unless valid
        raise ArgumentError, "no block given to Langsmith::Context.with" unless block_given?

        stack = snapshot.send(:stack)
        evaluation = snapshot.send(:evaluation)
        previous = Engine.effective_state
        Engine.write_state(
          State.new(stack: stack, owner: Fiber.current, evaluation: evaluation)
        )
        yield
      ensure
        Engine.write_state(previous) if previous
      end

      # Returns the current evaluation context, or nil when not in evaluation.
      # The returned hash is frozen and its :experiment_id / :example_id values
      # are frozen copies (for Strings): assigning into the hash or mutating an
      # id raises FrozenError and cannot change the shared evaluation state.
      # @return [Hash, nil] frozen hash with :experiment_id and :example_id, or nil
      def evaluation_context
        Engine.effective_state.evaluation&.context
      end

      # Returns true when evaluation context is set.
      # @return [Boolean]
      def evaluating?
        !evaluation_context.nil?
      end

      # Stores the root run ID for the current evaluation example.
      # No-op outside an evaluation.
      # @param run_id [String] the root run's ID
      def set_evaluation_root_run_id(run_id)
        scope = Engine.effective_state.evaluation
        scope.root_run_id = run_id if scope
      end

      # Returns the root run ID for the current evaluation example, or nil.
      # @return [String, nil]
      def evaluation_root_run_id
        Engine.effective_state.evaluation&.root_run_id
      end

      # Stores the root run tenant ID for the current evaluation example.
      # No-op outside an evaluation.
      # @param tenant_id [String, nil] the root run's tenant ID
      def set_evaluation_root_run_tenant_id(tenant_id)
        scope = Engine.effective_state.evaluation
        scope.root_run_tenant_id = tenant_id if scope
      end

      # Returns the root run tenant ID for the current evaluation example, or nil.
      # @return [String, nil]
      def evaluation_root_run_tenant_id
        Engine.effective_state.evaluation&.root_run_tenant_id
      end

      # Execute a block with evaluation context set.
      # Context is cleared in an ensure block even if the block raises.
      #
      # @param experiment_id [String] the experiment session ID
      # @param example_id [String] the dataset example ID
      def with_evaluation(experiment_id:, example_id:)
        previous = Engine.effective_state
        scope = EvaluationScope.new(experiment_id: experiment_id, example_id: example_id)
        Engine.write_state(State.new(stack: previous.stack, owner: Fiber.current, evaluation: scope))
        begin
          yield
        ensure
          Engine.write_state(previous)
          scope.close!
        end
      end
    end
  end
end
