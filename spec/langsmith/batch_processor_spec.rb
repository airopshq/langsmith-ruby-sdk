# frozen_string_literal: true

require "stringio"

RSpec.describe Langsmith::BatchProcessor do
  let(:client) { instance_double(Langsmith::Client) }
  let(:processor) { described_class.new(client: client, batch_size: 5, flush_interval: 0.05) }

  before do
    allow(client).to receive(:batch_ingest)
  end

  after do
    processor.shutdown
  end

  # Builds a processor whose worker thread and timer never start, so only
  # explicit #flush calls drive sends and the spec is deterministic.
  def manual_flush_processor(send_client, batch_size: 10, max_pending_entries: nil)
    built = described_class.new(client: send_client, batch_size: batch_size, flush_interval: 60,
                                max_pending_entries: max_pending_entries)
    allow(built).to receive(:start)
    built
  end

  describe "#enqueue_create" do
    it "starts the processor if not running" do
      expect(processor.running?).to be false

      run = Langsmith::Run.new(name: "test")
      processor.enqueue_create(run)

      expect(processor.running?).to be true
    end
  end

  describe "#enqueue_update" do
    it "starts the processor if not running" do
      expect(processor.running?).to be false

      run = Langsmith::Run.new(name: "test")
      processor.enqueue_update(run)

      expect(processor.running?).to be true
    end
  end

  describe "#shutdown" do
    it "flushes pending runs before stopping" do
      run = Langsmith::Run.new(name: "test")
      processor.enqueue_create(run)

      processor.shutdown

      expect(client).to have_received(:batch_ingest).at_least(:once)
    end

    it "stops the worker thread" do
      processor.start
      expect(processor.running?).to be true

      processor.shutdown

      expect(processor.running?).to be false
    end

    it "handles both creates and updates" do
      run1 = Langsmith::Run.new(name: "run1")
      run2 = Langsmith::Run.new(name: "run2")

      processor.enqueue_create(run1)
      processor.enqueue_update(run2)

      processor.shutdown

      expect(client).to have_received(:batch_ingest).at_least(:once)
    end
  end

  describe "batching" do
    it "batches multiple runs together" do
      runs = 3.times.map { |i| Langsmith::Run.new(name: "run#{i}") }

      runs.each { |run| processor.enqueue_create(run) }

      processor.shutdown

      expect(client).to have_received(:batch_ingest).at_least(:once)
    end
  end

  describe "error handling" do
    it "continues processing after API errors" do
      call_count = 0
      allow(client).to receive(:batch_ingest) do
        call_count += 1
        raise Langsmith::Client::APIError, "test error" if call_count == 1
      end

      run1 = Langsmith::Run.new(name: "test1")
      run2 = Langsmith::Run.new(name: "test2")

      processor.enqueue_create(run1)
      processor.enqueue_create(run2)

      # Should not raise even with API error
      expect { processor.shutdown }.not_to raise_error
    end
  end

  describe "#flush" do
    it "drains queued items and sends them immediately" do
      run = Langsmith::Run.new(name: "flush_test")
      processor.enqueue_create(run)

      processor.flush

      expect(client).to have_received(:batch_ingest).with(
        post_runs: array_including(hash_including(name: "flush_test")),
        patch_runs: [],
        tenant_id: nil
      )
    end

    it "requeues failed batches and retries on next flush" do
      call_count = 0
      allow(client).to receive(:batch_ingest) do
        call_count += 1
        raise Langsmith::Client::APIError, "temporary failure" if call_count == 1
      end

      run = Langsmith::Run.new(name: "retry_test")
      processor.enqueue_create(run)

      expect { processor.flush }.not_to raise_error
      expect { processor.flush }.not_to raise_error

      expect(call_count).to be >= 2
      expect(client).to have_received(:batch_ingest).at_least(:twice)
    end
  end

  describe "multi-tenant batching" do
    it "sends separate batches for different tenant IDs" do
      run1 = Langsmith::Run.new(name: "run1", tenant_id: "tenant-a")
      run2 = Langsmith::Run.new(name: "run2", tenant_id: "tenant-b")
      run3 = Langsmith::Run.new(name: "run3", tenant_id: "tenant-a")

      processor.enqueue_create(run1)
      processor.enqueue_create(run2)
      processor.enqueue_create(run3)

      processor.shutdown

      # Should receive at least 2 calls (one per tenant)
      expect(client).to have_received(:batch_ingest).at_least(:twice)
    end
  end

  describe "trace context isolation" do
    def worker_observations
      observed = []
      event = Concurrent::Event.new
      allow(client).to receive(:batch_ingest) do
        observed << Langsmith::Context.active?
        event.set
      end
      isolated = described_class.new(client: client, batch_size: 1, flush_interval: 60)

      Langsmith::Context.with_run(Langsmith::Run.new(name: "root")) do
        isolated.enqueue_create(Langsmith::Run.new(name: "run"))
      end
      expect(event.wait(5)).to be true
      [observed, isolated]
    ensure
      isolated&.shutdown
    end

    def warm_executor(executor)
      warmed = Concurrent::Future.execute(executor: executor) { :warm }
      warmed.wait
    end

    def probe_context(executor)
      probe = Concurrent::Future.execute(executor: executor) { Langsmith::Context.active? }
      probe.wait
      raise probe.reason if probe.reason

      probe.value
    end

    def flush_task_observation
      during = nil
      after = nil
      event = Concurrent::Event.new
      allow(processor).to receive(:safe_flush) do
        during = Langsmith::Context.active?
        event.set
      end
      executor = nil

      Langsmith::Context.with_run(Langsmith::Run.new(name: "root")) do
        executor = Concurrent::SingleThreadExecutor.new
        warm_executor(executor) # worker must inherit the live root
        allow(Concurrent).to receive(:global_io_executor).and_return(executor)
        task = processor.send(:create_flush_task)
        task.execute
        expect(event.wait(5)).to be true
        task.shutdown
        after = probe_context(executor)
      end
      [during, after]
    ensure
      executor&.shutdown
      executor&.wait_for_termination(5)
    end

    it "does not run the worker inside the caller's trace" do
      observed, = worker_observations

      expect(observed).not_to be_empty
      expect(observed).to all(be(false))
    end

    it "does not run the flush task inside the caller's trace" do
      during, = flush_task_observation

      expect(during).to be false
    end

    it "restores the thread's context after the flush task" do
      skip "requires Fiber[] storage" unless Fiber.respond_to?(:[])

      _, after = flush_task_observation

      expect(after).to be true
    end
  end

  describe "buffer cap" do
    it "drops oldest entries when exceeding max_pending_entries" do # rubocop:disable RSpec/ExampleLength
      capped_processor = described_class.new(client: client, batch_size: 5, flush_interval: 0.05,
                                             max_pending_entries: 1)
      allow(client).to receive(:batch_ingest)

      run1 = Langsmith::Run.new(name: "old")
      run2 = Langsmith::Run.new(name: "new")

      capped_processor.enqueue_create(run1)
      capped_processor.enqueue_create(run2)

      capped_processor.flush
      capped_processor.shutdown

      expect(client).to have_received(:batch_ingest).with(
        post_runs: array_including(hash_including(name: "new")),
        patch_runs: [],
        tenant_id: nil
      )
      expect(client).not_to have_received(:batch_ingest).with(
        post_runs: array_including(hash_including(name: "old")),
        patch_runs: [],
        tenant_id: nil
      )
    end
  end

  describe "non-retryable errors" do
    it "does not retry a batch rejected with 403 forever", :aggregate_failures do
      rejecting_client = BatchProcessorSpec::RejectingClient.new(403)
      timer_processor = described_class.new(client: rejecting_client, flush_interval: 0.05)
      timer_processor.start
      timer_processor.enqueue_create(Langsmith::Run.new(name: "rejected run"))

      deadline = Time.now + 2
      sleep 0.01 while rejecting_client.calls.zero? && Time.now < deadline
      sleep 0.3

      expect(rejecting_client.calls).to eq(1)
      expect(timer_processor.instance_variable_get(:@pending_creates)).to be_empty
    ensure
      timer_processor&.shutdown
    end

    [400, 401, 403, 404, 409, 413, 422].each do |status|
      it "drops a batch rejected with status #{status} after one attempt" do
        failing_client = BatchProcessorSpec::RecordingClient.new do
          Langsmith::Client::APIError.new("rejected", status_code: status)
        end
        failing_processor = manual_flush_processor(failing_client)
        failing_processor.enqueue_create(Langsmith::Run.new(name: "rejected"))

        3.times { failing_processor.flush }

        expect(failing_client.calls.length).to eq(1)
        expect(failing_processor.instance_variable_get(:@pending_creates)).to be_empty
      ensure
        failing_processor&.shutdown
      end
    end

    [JSON::GeneratorError, ArgumentError].each do |error_class|
      it "drops a batch after an unexpected #{error_class} instead of retrying" do
        failing_client = BatchProcessorSpec::RecordingClient.new { error_class.new("cannot serialize") }
        failing_processor = manual_flush_processor(failing_client)
        failing_processor.enqueue_create(Langsmith::Run.new(name: "bad"))

        3.times { failing_processor.flush }

        expect(failing_client.calls.length).to eq(1)
        expect(failing_processor.instance_variable_get(:@pending_creates)).to be_empty
      ensure
        failing_processor&.shutdown
      end
    end

    it "logs exactly one drop line per dropped batch, including count, kind, tenant and status" do
      failing_client = BatchProcessorSpec::RecordingClient.new do
        Langsmith::Client::APIError.new("Forbidden", status_code: 403)
      end
      failing_processor = manual_flush_processor(failing_client)
      3.times { |i| failing_processor.enqueue_create(Langsmith::Run.new(name: "dropped#{i}", tenant_id: "tenant-x")) }

      stderr = BatchProcessorSpec.capture_stderr { failing_processor.flush }

      aggregate_failures do
        expect(stderr.scan(/Dropped \d+ runs?/).length).to eq(1)
        expect(stderr).to match(/Dropped 3 runs from post_runs batch for tenant tenant-x.*403/)
      end
    ensure
      failing_processor&.shutdown
    end
  end

  describe "retryable errors" do
    [nil, 408, 429, 500, 503].each do |status|
      it "retries a batch that fails with status #{status.inspect} and delivers it later" do
        retrying_client = BatchProcessorSpec::RecordingClient.new do |call_number|
          Langsmith::Client::APIError.new("temporary", status_code: status) if call_number == 1
        end
        retrying_processor = manual_flush_processor(retrying_client)
        retrying_processor.enqueue_create(Langsmith::Run.new(name: "retry"))

        retrying_processor.flush

        expect(retrying_client.calls.length).to eq(2)
        expect(retrying_processor.instance_variable_get(:@pending_creates)).to be_empty
      ensure
        retrying_processor&.shutdown
      end
    end

    [Errno::ECONNRESET, Timeout::Error].each do |error_class|
      it "retries a raw #{error_class} raised by a custom client" do
        retrying_client = BatchProcessorSpec::RecordingClient.new do |call_number|
          error_class.new("network") if call_number == 1
        end
        retrying_processor = manual_flush_processor(retrying_client)
        retrying_processor.enqueue_create(Langsmith::Run.new(name: "retry"))

        retrying_processor.flush

        expect(retrying_client.calls.length).to eq(2)
        expect(retrying_processor.instance_variable_get(:@pending_creates)).to be_empty
      ensure
        retrying_processor&.shutdown
      end
    end

    it "drops one tenant, retries another and sends the healthy tenant in the same flush" do # rubocop:disable RSpec/ExampleLength
      attempts = Hash.new(0)
      mixed_client = BatchProcessorSpec::RecordingClient.new do |_call_number, params|
        attempts[params[:tenant_id]] += 1
        case params[:tenant_id]
        when "forbidden" then Langsmith::Client::APIError.new("Forbidden", status_code: 403)
        when "flaky" then Langsmith::Client::APIError.new("busy", status_code: 503) if attempts["flaky"] == 1
        end
      end
      mixed_processor = manual_flush_processor(mixed_client)
      %w[forbidden flaky ok].each do |tenant|
        mixed_processor.enqueue_create(Langsmith::Run.new(name: "#{tenant}-run", tenant_id: tenant))
      end

      mixed_processor.flush

      delivered = mixed_client.delivered.flat_map { |call| call[:post_runs].map { |run| run[:name] } }
      aggregate_failures do
        expect(delivered).to contain_exactly("flaky-run", "ok-run")
        expect(mixed_processor.instance_variable_get(:@pending_creates)).to be_empty
      end
    ensure
      mixed_processor&.shutdown
    end
  end

  describe "chunking" do
    it "sends at most batch_size runs per batch_ingest call in order" do
      chunk_client = BatchProcessorSpec::RecordingClient.new
      chunk_processor = manual_flush_processor(chunk_client, batch_size: 2)
      5.times { |i| chunk_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      chunk_processor.flush

      expect(chunk_client.attempted_names).to eq([%w[run0 run1], %w[run2 run3], %w[run4]])
    ensure
      chunk_processor&.shutdown
    end

    it "requeues the failed chunk and the unsent chunks without attempting them" do
      chunk_client = BatchProcessorSpec::RecordingClient.new do |_call_number|
        Langsmith::Client::APIError.new("unavailable", status_code: 503)
      end
      chunk_processor = manual_flush_processor(chunk_client, batch_size: 2)
      5.times { |i| chunk_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      chunk_processor.flush

      pending_names = chunk_processor.instance_variable_get(:@pending_creates).map { |entry| entry[:data][:name] }
      expect(chunk_client.attempted_names).to eq([%w[run0 run1], %w[run0 run1]])
      expect(pending_names).to eq(%w[run0 run1 run2 run3 run4])
    ensure
      chunk_processor&.shutdown
    end

    it "retries the failed chunk before attempting the unsent chunks" do
      chunk_client = BatchProcessorSpec::RecordingClient.new do |call_number|
        Langsmith::Client::APIError.new("unavailable", status_code: 503) if call_number == 2
      end
      chunk_processor = manual_flush_processor(chunk_client, batch_size: 2)
      5.times { |i| chunk_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      chunk_processor.flush

      expect(chunk_client.attempted_names).to eq([%w[run0 run1], %w[run2 run3], %w[run2 run3], %w[run4]])
      expect(chunk_processor.instance_variable_get(:@pending_creates)).to be_empty
    ensure
      chunk_processor&.shutdown
    end

    it "drops only the rejected chunk and continues with the next chunk" do
      chunk_client = BatchProcessorSpec::RecordingClient.new do |call_number|
        Langsmith::Client::APIError.new("Forbidden", status_code: 403) if call_number == 2
      end
      chunk_processor = manual_flush_processor(chunk_client, batch_size: 2)
      5.times { |i| chunk_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      chunk_processor.flush

      aggregate_failures do
        expect(chunk_client.attempted_names).to eq([%w[run0 run1], %w[run2 run3], %w[run4]])
        expect(chunk_client.delivered_names).to eq([%w[run0 run1], %w[run4]])
        expect(chunk_processor.instance_variable_get(:@pending_creates)).to be_empty
      end
    ensure
      chunk_processor&.shutdown
    end
  end

  describe "invalid batch size" do
    it "delivers every run in one batch when batch_size is zero" do
      ok_client = BatchProcessorSpec::RecordingClient.new
      ok_processor = manual_flush_processor(ok_client, batch_size: 0)
      5.times { |i| ok_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      expect { ok_processor.flush }.not_to raise_error
      aggregate_failures do
        expect(ok_client.attempted_names).to eq([%w[run0 run1 run2 run3 run4]])
        expect(ok_processor.instance_variable_get(:@pending_creates)).to be_empty
      end
    ensure
      ok_processor&.shutdown
    end

    it "delivers every run in one batch when configuration batch_size is nil" do
      config = Langsmith::Configuration.new
      config.batch_size = nil
      allow(Langsmith).to receive(:configuration).and_return(config)
      ok_client = BatchProcessorSpec::RecordingClient.new
      ok_processor = manual_flush_processor(ok_client, batch_size: nil)
      5.times { |i| ok_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      expect { ok_processor.flush }.not_to raise_error
      aggregate_failures do
        expect(ok_client.attempted_names).to eq([%w[run0 run1 run2 run3 run4]])
        expect(ok_processor.instance_variable_get(:@pending_creates)).to be_empty
      end
    ensure
      ok_processor&.shutdown
    end
  end

  describe "unlimited pending buffer" do
    it "does not drop entries when max_pending_entries is nil" do
      config = Langsmith::Configuration.new
      config.max_pending_entries = nil
      allow(Langsmith).to receive(:configuration).and_return(config)
      unlimited_client = BatchProcessorSpec::RecordingClient.new
      unlimited_processor = manual_flush_processor(unlimited_client, batch_size: 5)
      10.times { |i| unlimited_processor.enqueue_create(Langsmith::Run.new(name: "run#{i}")) }

      unlimited_processor.flush

      delivered = unlimited_client.calls.flat_map { |call| call[:post_runs].length }.sum
      aggregate_failures do
        expect(delivered).to eq(10)
        expect(unlimited_processor.instance_variable_get(:@pending_creates)).to be_empty
      end
    ensure
      unlimited_processor&.shutdown
    end
  end
end

# Test helpers for BatchProcessor specs.
module BatchProcessorSpec
  # Records every #batch_ingest call. The optional handler receives the
  # 1-based call number and the call params; returning an exception makes the
  # call raise it, returning nil lets the call succeed.
  class RecordingClient
    attr_reader :calls, :delivered

    def initialize(&handler)
      @calls = []
      @delivered = []
      @handler = handler
    end

    def batch_ingest(**params)
      @calls << params
      error = @handler&.call(@calls.length, params)
      raise error if error

      @delivered << params
    end

    def chunk_sizes
      calls.map { |call| call[:post_runs].length + call[:patch_runs].length }
    end

    def attempted_names
      calls.map { |call| call[:post_runs].map { |run| run[:name] } }
    end

    def delivered_names
      delivered.map { |call| call[:post_runs].map { |run| run[:name] } }
    end
  end

  # Raises the same API error on every call and counts attempts.
  class RejectingClient
    attr_reader :calls

    def initialize(status_code)
      @status_code = status_code
      @calls = 0
    end

    def batch_ingest(**)
      @calls += 1
      raise Langsmith::Client::APIError.new(
        "Request failed",
        status_code: @status_code,
        response_body: { error: "Forbidden" }
      )
    end
  end

  def self.capture_stderr
    original = $stderr
    captured = StringIO.new
    $stderr = captured
    yield
    captured.string
  ensure
    $stderr = original
  end
end
