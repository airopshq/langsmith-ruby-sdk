# frozen_string_literal: true

module Langsmith
  module Context
    # Storage backend for the current context.
    #
    # Ruby 3.2+ has fiber storage (`Fiber[]`): new fibers, threads and
    # enumerators inherit a shallow copy of the creator's storage, so a context
    # propagates automatically. Ruby 3.1 has no `Fiber[]`, so we fall back to
    # `Thread.current[]` (which is fiber-local and therefore not inherited).
    #
    # @api private
    module Storage
      STATE_KEY = :langsmith_context_state

      class << self
        # Test seam: set to :thread to exercise the Ruby 3.1 fallback on newer
        # Rubies. Not part of the supported public API.
        attr_accessor :backend_override

        def fiber_backend?
          Fiber.respond_to?(:[]) && backend_override != :thread
        end

        def read
          fiber_backend? ? Fiber[STATE_KEY] : Thread.current[STATE_KEY]
        end

        def write(state)
          if fiber_backend?
            Fiber[STATE_KEY] = state
          else
            Thread.current[STATE_KEY] = state
          end
        end
      end
    end

    # A single immutable write of the context.
    #
    # `stack` is a frozen array of runs, `evaluation` a shared
    # EvaluationScope (or nil) and `owner` the Fiber that wrote this value.
    # Every mutation creates a new State, so a value inherited by a child
    # fiber/thread is never modified in place.
    #
    # @api private
    class State
      attr_reader :stack, :owner, :evaluation, :previous

      def initialize(stack:, owner:, evaluation:, previous: nil)
        @stack = stack.frozen? ? stack : stack.dup.freeze
        @owner = owner
        @evaluation = evaluation
        @previous = previous
        freeze
      end

      # True when an inherited context no longer describes live work: its
      # innermost run has finished or its evaluation scope has closed.
      def stale?
        return true if evaluation&.closed?

        current = stack.last
        !current.nil? && current.finished?
      end
    end

    # Opaque, frozen capture of the current context. Safe to hand to another
    # thread or fiber and install with {Langsmith::Context.with}.
    #
    # @api private
    class Snapshot
      def initialize(stack:, evaluation:)
        @stack = stack
        @evaluation = evaluation
        freeze
      end

      def inspect
        "#<#{self.class.name} stack_size=#{@stack.size}>"
      end

      private

      attr_reader :stack, :evaluation
    end

    # Per-example evaluation scope. Shared by every fiber/thread that inherits
    # or installs a context during the example, so a root run created in a
    # child thread is visible to the parent's ExperimentRunner.
    #
    # @api private
    class EvaluationScope
      attr_reader :context

      def initialize(experiment_id:, example_id:)
        @context = { experiment_id: freeze_id(experiment_id), example_id: freeze_id(example_id) }.freeze
        @mutex = Mutex.new
        @root_run = nil
        @closed = false
      end

      # Atomically stores the root run id and tenant pair.
      def register_root_run(run_id, tenant_id)
        @mutex.synchronize { @root_run = [freeze_id(run_id), freeze_id(tenant_id)].freeze }
      end

      # Atomically returns the frozen [run_id, tenant_id] pair, or nil.
      def root_run
        @mutex.synchronize { @root_run }
      end

      def root_run_id
        @mutex.synchronize { @root_run&.first }
      end

      def root_run_id=(run_id)
        @mutex.synchronize do
          tenant_id = @root_run&.last
          @root_run = [freeze_id(run_id), tenant_id].freeze
        end
      end

      def root_run_tenant_id
        @mutex.synchronize { @root_run&.last }
      end

      def root_run_tenant_id=(tenant_id)
        @mutex.synchronize do
          run_id = @root_run&.first
          @root_run = [run_id, freeze_id(tenant_id)].freeze
        end
      end

      def close!
        @closed = true
      end

      def closed?
        @closed
      end

      private

      # Ids are often Strings. Store a frozen copy so a caller cannot mutate the
      # shared evaluation state through its own argument or a returned value.
      def freeze_id(value)
        value.is_a?(String) ? value.dup.freeze : value
      end
    end

    # Read/write helpers around Storage, including the stale guard for
    # implicitly inherited values. Internal to {Langsmith::Context}.
    #
    # @api private
    module Engine
      # One frozen, ownerless empty state shared by every empty write/read. It
      # must never point at a Fiber: a state inherited by a worker or scheduler
      # thread would otherwise retain the fiber that created it.
      EMPTY_STATE = State.new(stack: [].freeze, owner: nil, evaluation: nil).freeze

      class << self
        # Returns the state that readers should observe: the raw value when we
        # wrote it or it is still live, an empty state when it is a stale
        # inherited value (and in that case drops the stale reference).
        def effective_state
          state = Storage.read
          return empty_state unless state
          return state if state.owner.equal?(Fiber.current)
          return state unless state.stale?

          write_state(empty_state)
          empty_state
        end

        # Registers the root run ID and tenant as one atomic pair on the
        # evaluation scope observed in `state`. No-op outside an evaluation.
        def register_evaluation_root_run(run_id, tenant_id, state: effective_state)
          state.evaluation&.register_root_run(run_id, tenant_id)
        end

        # Returns the frozen [run_id, tenant_id] pair from one observation of
        # `state`, or nil.
        def evaluation_root_run(state: effective_state)
          state.evaluation&.root_run
        end

        def empty_state
          EMPTY_STATE
        end

        def write_state(state)
          # An empty stack with no evaluation carries no information, so always
          # store the shared ownerless state instead of one holding a Fiber.
          canonical = state.stack.empty? && state.evaluation.nil? ? EMPTY_STATE : state
          Storage.write(canonical)
        end

        def with_empty_context
          previous = effective_state
          write_state(empty_state)
          yield
        ensure
          write_state(previous) if previous
        end

        def clear_inherited_context!
          write_state(empty_state)
          nil
        end
      end
    end
  end
end

module Langsmith
  module Context
    # Internal singleton helpers kept here so the public module stays small.
    # @api private
    class << self
      # Runs the block with an empty context and restores the previous context
      # afterwards. Used to create internal threads that must not inherit the
      # caller's trace (batch processor).
      def with_empty_context(&)
        Engine.with_empty_context(&)
      end

      # Permanently drops any inherited context in the current thread/fiber.
      # Used at the start of internal worker loops.
      def clear_inherited_context!
        Engine.clear_inherited_context!
      end
    end
  end
end
