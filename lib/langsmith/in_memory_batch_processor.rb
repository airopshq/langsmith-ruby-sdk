# frozen_string_literal: true

require "concurrent"
require_relative "run"

module Langsmith
  # An in-memory stand-in for {BatchProcessor} that records the runs it receives.
  #
  # It exposes the same processor interface callers use on {BatchProcessor}
  # (`start`, `shutdown`, `enqueue_create`, `enqueue_update`, `flush`,
  # `running?`) but never starts a worker thread and never touches the network.
  # `flush` and `shutdown` are no-ops that keep the recorded runs, and enqueueing
  # auto-starts the processor exactly like the real one.
  #
  # Usually used through {Langsmith.capture_runs}, but it can also be used
  # standalone:
  #
  # @example Standalone use
  #   processor = Langsmith::InMemoryBatchProcessor.new
  #   allow(Langsmith).to receive(:batch_processor).and_return(processor)
  #
  #   Langsmith.trace("op") { 1 }
  #   processor.runs # => [#<Langsmith::Run ...>]
  class InMemoryBatchProcessor
    def initialize
      @mutex = Mutex.new
      @runs = []
      @seen = {}
      @running = Concurrent::AtomicBoolean.new(false)
    end

    # Starts the processor (no worker thread is created).
    # @return [self]
    def start
      @running.make_true
      self
    end

    # Stops the processor. Recorded runs are kept.
    # @return [nil]
    def shutdown
      @running.make_false
      nil
    end

    # Records a run's create event.
    # @param run [Run]
    # @return [nil]
    def enqueue_create(run)
      record(run)
    end

    # Records a run's update event. The same run is only recorded once.
    # @param run [Run]
    # @return [nil]
    def enqueue_update(run)
      record(run)
    end

    # No-op; recorded runs are kept.
    # @return [nil]
    def flush
      nil
    end

    # @return [Boolean] whether the processor has been started
    def running?
      @running.true?
    end

    # Returns the unique live runs received, ordered by first enqueue.
    # @return [Array<Run>] a new array on every call
    def runs
      @mutex.synchronize { @runs.dup }
    end

    # Forgets all recorded runs.
    # @return [nil]
    def clear
      @mutex.synchronize do
        @runs.clear
        @seen.clear
      end
      nil
    end

    private

    def record(run)
      unless run.is_a?(Run)
        log_error("enqueue expects a Run instance, got #{run.class}")
        return
      end

      start unless running?

      @mutex.synchronize do
        next if @seen.key?(run.id)

        @seen[run.id] = true
        @runs << run
      end
      nil
    end

    def log_error(message)
      warn "[Langsmith] #{message}" if ENV["LANGSMITH_DEBUG"]
    end
  end
end
