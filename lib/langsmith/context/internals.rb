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
      attr_reader :stack, :owner, :evaluation

      def initialize(stack:, owner:, evaluation:)
        @stack = stack.frozen? ? stack : stack.dup.freeze
        @owner = owner
        @evaluation = evaluation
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
      attr_reader :stack, :evaluation

      def initialize(stack:, evaluation:)
        @stack = stack
        @evaluation = evaluation
        freeze
      end
    end

    # Per-example evaluation scope. Shared by every fiber/thread that inherits
    # or installs a context during the example, so a root run created in a
    # child thread is visible to the parent's ExperimentRunner.
    #
    # @api private
    class EvaluationScope
      attr_reader :context

      def initialize(experiment_id:, example_id:)
        @context = { experiment_id: experiment_id, example_id: example_id }.freeze
        @mutex = Mutex.new
        @root_run = nil
        @closed = false
      end

      def root_run_id
        @mutex.synchronize { @root_run&.first }
      end

      def root_run_id=(run_id)
        @mutex.synchronize do
          tenant_id = @root_run&.last
          @root_run = [run_id, tenant_id].freeze
        end
      end

      def root_run_tenant_id
        @mutex.synchronize { @root_run&.last }
      end

      def root_run_tenant_id=(tenant_id)
        @mutex.synchronize do
          run_id = @root_run&.first
          @root_run = [run_id, tenant_id].freeze
        end
      end

      def close!
        @closed = true
      end

      def closed?
        @closed
      end
    end

    # Read/write helpers around Storage, including the stale guard for
    # implicitly inherited values. Internal to {Langsmith::Context}.
    #
    # @api private
    module Engine
      EMPTY_STACK = [].freeze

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

        def empty_state
          State.new(stack: EMPTY_STACK, owner: Fiber.current, evaluation: nil)
        end

        def write_state(state)
          Storage.write(state)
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
