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

  describe "send failure logging" do
    let(:processor) { described_class.new(client: client, batch_size: 100, flush_interval: 60) }
    let(:status_code) { 403 }
    let(:response_body) { { error: "org_scoped_key_requires_workspace" } }
    let(:error_message) { "Request failed" }

    before do
      allow(client).to receive(:batch_ingest).and_raise(
        Langsmith::Client::APIError.new(error_message, status_code: status_code, response_body: response_body)
      )
    end

    def capture_stderr
      original = $stderr
      $stderr = StringIO.new
      yield
      $stderr.string
    ensure
      $stderr = original
    end

    def enqueue_run(tenant_id = nil)
      processor.enqueue_create(Langsmith::Run.new(name: "no workspace", tenant_id: tenant_id))
    end

    def fail_with(body, calls, status: 403)
      allow(client).to receive(:batch_ingest) do
        calls << true
        raise Langsmith::Client::APIError.new("Request failed", status_code: status, response_body: body)
      end
    end

    def unformattable_body
      Class.new do
        def to_json(*)
          raise "no json"
        end

        def inspect
          raise "no inspect"
        end
      end.new
    end

    it "logs the status, response body and default tenant" do
      enqueue_run

      expect { processor.shutdown }.to output(
        /Failed to send post_runs for tenant \(default\): Request failed \(status: 403, response_body: .*org_scoped/
      ).to_stderr
    end

    it "labels an empty tenant as (default)" do
      enqueue_run("")

      expect { processor.shutdown }.to output(/tenant \(default\)/).to_stderr
    end

    context "when the error has no status or body" do
      let(:status_code) { nil }
      let(:response_body) { nil }

      it "omits the details entirely" do
        enqueue_run

        output = capture_stderr { processor.shutdown }

        expect(output).to include("for tenant (default): Request failed")
        expect(output).not_to include("status:")
        expect(output).not_to include("response_body:")
      end
    end

    context "when the error has a body but no status" do
      let(:status_code) { nil }

      it "includes the body but not the status" do
        enqueue_run

        output = capture_stderr { processor.shutdown }

        expect(output).to include("response_body:")
        expect(output).not_to include("status:")
      end
    end

    context "when the error has a status but no body" do
      let(:response_body) { nil }

      it "includes the status but not the body" do
        enqueue_run

        output = capture_stderr { processor.shutdown }

        expect(output).to include("status: 403")
        expect(output).not_to include("response_body:")
      end
    end

    context "when the message already embeds the body" do
      let(:status_code) { 422 }
      let(:response_body) { { error: "invalid batch" } }
      let(:error_message) { 'Unprocessable entity: {"error":"invalid batch"}' }

      it "does not log the body twice" do
        enqueue_run

        output = capture_stderr { processor.shutdown }
        counts = output.lines.grep(/Failed to send/).map { |line| line.scan("invalid batch").length }

        expect(output).to include("status: 422")
        expect(counts).not_to be_empty
        expect(counts).to all(eq(1))
        expect(output).not_to include("response_body:")
      end
    end

    context "with a long response body" do
      let(:response_body) { { error: "x" * 1000 } }

      it "truncates the body in the log" do
        enqueue_run

        output = capture_stderr { processor.shutdown }

        expect(output).to include("...(truncated)")
        expect(output).not_to include("x" * 600)
      end
    end

    context "when the body contains credentials" do
      let(:response_body) { { error: "key super_secret_key token lsv2_pt_abcdef0123456789" } }

      before { Langsmith.configuration.api_key = "super_secret_key" }

      it "redacts them in the log" do
        enqueue_run

        output = capture_stderr { processor.shutdown }

        expect(output).to include("[REDACTED]")
        expect(output).not_to include("super_secret_key")
        expect(output).not_to include("lsv2_pt_abcdef0123456789")
      end
    end

    context "when the error body cannot be formatted" do
      it "logs the status and requeues when JSON and inspect raise" do
        calls = []
        fail_with(unformattable_body, calls, status: 500)

        enqueue_run
        expect { processor.flush }.not_to raise_error
        first = calls.length
        output = capture_stderr { processor.flush }

        expect(first).to be >= 1
        expect(output).to include("status: 500")
        expect(calls.length).to be > first
      end

      it "logs the status and requeues when the body is invalid UTF-8" do
        calls = []
        fail_with("\xff".dup.force_encoding("UTF-8"), calls, status: 500)

        enqueue_run
        expect { processor.flush }.not_to raise_error
        first = calls.length
        output = capture_stderr { processor.flush }

        expect(first).to be >= 1
        expect(output).to include("status: 500")
        expect(calls.length).to be > first
      end

      it "falls back to a plain line when the message encoding is incompatible" do
        calls = []
        allow(client).to receive(:batch_ingest) do
          calls << true
          body = { error: "Forbidden \u00e9" }
          raise Langsmith::Client::APIError.new("\xff".b, status_code: 500, response_body: body)
        end

        enqueue_run
        expect { processor.flush }.not_to raise_error
        output = capture_stderr { processor.flush }

        expect(output).to include("Failed to send post_runs for tenant (default)")
        expect(output).to include("status: 500")
      end
    end

    it "redacts a custom client's message that contains the key" do
      message_key = "dummy.custom.key"
      Langsmith.configuration.api_key = message_key
      error = Langsmith::Client::APIError.new(
        "Unprocessable entity: #{message_key}", status_code: 422, response_body: message_key
      )
      allow(client).to receive(:batch_ingest).and_raise(error)

      enqueue_run
      output = capture_stderr { processor.shutdown }
      counts = output.lines.grep(/Failed to send/).map { |line| line.scan("[REDACTED]").length }

      expect(output).not_to include(message_key)
      expect(counts).not_to be_empty
      expect(counts).to all(eq(1))
      expect(output).not_to include("response_body:")
    end

    it "logs only the status when the body is not wire-native" do
      env = Faraday::Env.new
      env.request_headers = { "Authorization" => "Bearer header-secret" }
      allow(client).to receive(:batch_ingest).and_raise(
        Langsmith::Client::APIError.new("Request failed", status_code: 403, response_body: env)
      )

      enqueue_run
      output = capture_stderr { processor.shutdown }

      expect(output).to include("status: 403")
      expect(output).not_to include("header-secret")
      expect(output).not_to include("response_body:")
    end

    it "logs only the status when a non-wire object is nested" do
      env = Faraday::Env.new
      env.request_headers = { "Authorization" => "Bearer header-secret" }
      allow(client).to receive(:batch_ingest).and_raise(
        Langsmith::Client::APIError.new("Request failed", status_code: 403, response_body: { error: env })
      )

      enqueue_run
      output = capture_stderr { processor.shutdown }

      expect(output).to include("status: 403")
      expect(output).not_to include("header-secret")
      expect(output).not_to include("response_body:")
    end

    it "shows (default) in the drop line when no tenant is configured" do
      enqueue_run

      output = capture_stderr { processor.flush }

      expect(output).to include("Dropped 1 run from post_runs batch for tenant (default)")
    end

    it "requeues a retryable failure whose body is self-referential" do
      calls = []
      array = []
      array << array
      allow(client).to receive(:batch_ingest) do
        calls << true
        raise Langsmith::Client::APIError.new("Request failed", status_code: 500, response_body: array)
      end
      enqueue_run

      expect { processor.flush }.not_to raise_error
      first = calls.length
      output = capture_stderr { processor.flush }

      expect(output).to include("status: 500")
      expect(calls.length).to be > first
    end

    it "logs a valid line and requeues when the tenant has a different encoding" do
      calls = []
      allow(client).to receive(:batch_ingest) do
        calls << true
        raise Langsmith::Client::APIError.new("Request failed", status_code: 500)
      end
      tenant = "tenant".encode(Encoding::UTF_16LE)
      processor.enqueue_create(Langsmith::Run.new(name: "x", tenant_id: tenant))

      expect { processor.flush }.not_to raise_error
      first = calls.length
      output = capture_stderr { processor.flush }

      expect(output).to include("Failed to send post_runs for tenant")
      expect(calls.length).to be > first
    end
  end

  describe "client-specific key redaction" do
    let(:global_key) { "global.secret.key" }
    let(:client_key) { "custom.secret.key" }
    let(:endpoint) { "https://api.smith.langchain.com" }
    let(:client) { Langsmith::Client.new(api_key: client_key, endpoint: endpoint, max_retries: 0) }
    let(:processor) { described_class.new(client: client, batch_size: 100, flush_interval: 60) }

    before do
      Langsmith.configure do |config|
        config.api_key = global_key
        config.endpoint = endpoint
        config.max_retries = 0
      end
      allow(client).to receive(:batch_ingest).and_call_original
    end

    def capture_stderr
      original = $stderr
      $stderr = StringIO.new
      yield
      $stderr.string
    ensure
      $stderr = original
    end

    def log_failure(body, status)
      stub_request(:post, "#{endpoint}/runs/batch")
        .to_return(status: status, body: body, headers: { "Content-Type" => "application/json" })
      processor.enqueue_create(Langsmith::Run.new(name: "x"))
      capture_stderr do
        processor.flush
        processor.shutdown
      end
    end

    it "redacts both keys from a 403 log" do
      output = log_failure({ error: "bad key #{client_key} and #{global_key}" }.to_json, 403)

      expect(output).to include("status: 403")
      expect(output).not_to include(client_key)
      expect(output).not_to include(global_key)
    end

    it "redacts both keys and logs the body once on a 422" do
      output = log_failure({ error: "bad key #{client_key} and #{global_key}" }.to_json, 422)
      counts = output.lines.grep(/Failed to send/).map { |line| line.scan("bad key [REDACTED] and [REDACTED]").length }

      expect(counts).not_to be_empty
      expect(counts).to all(eq(1))
      expect(output).not_to include(client_key)
      expect(output).not_to include(global_key)
      expect(output).not_to include("response_body:")
    end

    context "with a binary client key" do
      let(:client_key) { "custom.secret\xff".b }

      it "does not log the key" do
        stub_request(:post, "#{endpoint}/runs/batch")
          .to_return(status: 403, body: "bad key custom.secret\xff".b,
                     headers: { "Content-Type" => "text/plain" })
        processor.enqueue_create(Langsmith::Run.new(name: "x"))

        output = capture_stderr do
          processor.flush
          processor.shutdown
        end

        expect(output).to include("status: 403")
        expect(output).not_to include("custom.secret")
      end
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
