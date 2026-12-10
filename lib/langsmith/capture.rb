# frozen_string_literal: true

require "concurrent"
require_relative "in_memory_batch_processor"

module Langsmith
  # Tracks the active in-memory captures.
  #
  # The active list is stored copy-on-write in an AtomicReference so the
  # hot-path read in {Langsmith.tracing_enabled?} takes no lock.
  #
  # @api private
  module Capture
    # Processor-shaped fan-out object used while a capture is active. Every
    # enqueue is forwarded to every currently active capture processor.
    #
    # @api private
    class Router
      # @return [self]
      def start
        self
      end

      # @return [nil]
      def shutdown
        nil
      end

      # @return [nil]
      def flush
        nil
      end

      # The router is only handed out while a capture is active.
      # @return [Boolean]
      def running?
        true
      end

      # @param run [Run]
      # @return [nil]
      def enqueue_create(run)
        Capture.processors.each { |processor| processor.enqueue_create(run) }
        nil
      end

      # @param run [Run]
      # @return [nil]
      def enqueue_update(run)
        Capture.processors.each { |processor| processor.enqueue_update(run) }
        nil
      end
    end

    ROUTER = Router.new
    ACTIVE = Concurrent::AtomicReference.new([].freeze)
    LIST_MUTEX = Mutex.new

    class << self
      # Starts a new capture and returns its processor.
      # @api private
      # @return [InMemoryBatchProcessor]
      def start
        processor = InMemoryBatchProcessor.new
        LIST_MUTEX.synchronize { ACTIVE.set((ACTIVE.get + [processor]).freeze) }
        processor
      end

      # Removes exactly the given processor from the active list.
      # @api private
      # @param processor [InMemoryBatchProcessor]
      # @return [InMemoryBatchProcessor]
      def stop(processor)
        LIST_MUTEX.synchronize { ACTIVE.set((ACTIVE.get - [processor]).freeze) }
        processor
      end

      # @api private
      # @return [Boolean] whether at least one capture is active
      def active?
        !ACTIVE.get.empty?
      end

      # @api private
      # @return [Array<InMemoryBatchProcessor>] a frozen snapshot
      def processors
        ACTIVE.get
      end

      # @api private
      # @return [Router]
      def router
        ROUTER
      end
    end
  end
end

module Langsmith
  class << self
    # Captures every run traced inside the block in memory.
    #
    # The block runs through the real tracing path ({Langsmith.trace} →
    # {RunTree}), so parenting, `trace_id`, `dotted_order`, project and tenant
    # inheritance are exactly what they are in production. Runs whose start and
    # end both happen while the capture is active are only recorded in memory:
    # they are never sent over the network, even when real tracing is
    # configured, and the capture itself never creates or touches the real
    # {BatchProcessor}.
    #
    # The returned runs are the live {Run} objects, ordered by start time
    # (parents before children, siblings in start order), so they show their
    # final state: `end_time`, `outputs`, `error`, and metadata/tags added
    # during execution.
    #
    # Captures are process-wide: runs from any thread go to the active
    # capture(s) while the block runs, so join your threads inside the block.
    # A run whose start happens while the capture is active but whose end (or
    # later events) happens after the block returns is returned unfinished;
    # those later events go to whatever processor is active at that point,
    # possibly the real one, which may then be created.
    #
    # Nested captures work as expected: an inner {capture_runs} returns only
    # its own runs, while every enclosing capture also receives them.
    #
    # The capture never replaces or mutates the configuration or the real batch
    # processor. Once the block ends, {Langsmith.tracing_enabled?} and
    # {Langsmith.batch_processor} go back to reading the configuration and the
    # real processor, so state is restored. Changes the block makes on purpose
    # (for example {Langsmith.configure} or {Langsmith.reset_configuration!})
    # persist after the block.
    #
    # Exceptions raised by the block propagate. To test error paths, rescue the
    # error inside the block so the run is still recorded:
    #
    # @example Capture nested runs
    #   runs = Langsmith.capture_runs do
    #     Langsmith.trace("parent") { Langsmith.trace("child") { 42 } }
    #   end
    #   runs.map(&:name) # => ["parent", "child"]
    #
    # @example Test an error path
    #   runs = Langsmith.capture_runs do
    #     Langsmith.trace("op") { raise "boom" }
    #   rescue RuntimeError
    #     nil
    #   end
    #   runs.first.error # => "RuntimeError: boom\n..."
    #
    # @yield [processor] the capture processor, for inspecting runs mid-block
    # @yieldparam processor [InMemoryBatchProcessor]
    # @raise [ArgumentError] when called without a block
    # @return [Array<Run>] captured runs in start order
    def capture_runs
      raise ArgumentError, "capture_runs requires a block" unless block_given?

      processor = Capture.start
      yield processor
      processor.runs
    ensure
      Capture.stop(processor) if processor
    end
  end
end
