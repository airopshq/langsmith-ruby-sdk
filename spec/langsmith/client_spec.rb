# frozen_string_literal: true

RSpec.describe Langsmith::Client do
  let(:api_key) { "test_api_key" }
  let(:endpoint) { "https://api.smith.langchain.com" }
  let(:client) { described_class.new(api_key: api_key, endpoint: endpoint) }

  before do
    Langsmith.configure do |config|
      config.api_key = api_key
      config.endpoint = endpoint
    end
  end

  describe "#create_run" do
    let(:run) { Langsmith::Run.new(name: "test_run") }

    it "sends POST request to /runs" do
      stub = stub_request(:post, "#{endpoint}/runs")
             .with(
               headers: {
                 "Content-Type" => "application/json",
                 "X-API-Key" => api_key
               }
             )
             .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })

      client.create_run(run)

      expect(stub).to have_been_requested
    end

    it "includes run data in request body" do
      stub = stub_request(:post, "#{endpoint}/runs")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:name] == "test_run" && body[:run_type] == "chain"
             end
             .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })

      client.create_run(run)

      expect(stub).to have_been_requested
    end
  end

  describe "#update_run" do
    let(:run) { Langsmith::Run.new(name: "test_run") }

    it "sends PATCH request to /runs/:id" do
      stub = stub_request(:patch, "#{endpoint}/runs/#{run.id}")
             .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })

      client.update_run(run)

      expect(stub).to have_been_requested
    end
  end

  describe "#batch_ingest" do
    let(:run1) { Langsmith::Run.new(name: "run1") }
    let(:run2) { Langsmith::Run.new(name: "run2") }

    it "sends POST request to /runs/batch" do
      stub = stub_request(:post, "#{endpoint}/runs/batch")
             .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })

      client.batch_ingest(post_runs: [run1], patch_runs: [run2])

      expect(stub).to have_been_requested
    end

    it "includes post and patch arrays in body" do
      stub = stub_request(:post, "#{endpoint}/runs/batch")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:post].length == 1 && body[:patch].length == 1
             end
             .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })

      client.batch_ingest(post_runs: [run1], patch_runs: [run2])

      expect(stub).to have_been_requested
    end

    it "skips request when both arrays are empty" do
      stub = stub_request(:post, "#{endpoint}/runs/batch")

      client.batch_ingest(post_runs: [], patch_runs: [])

      expect(stub).not_to have_been_requested
    end
  end

  describe "GET error handling" do
    let(:client) { described_class.new(api_key: api_key, endpoint: endpoint, max_retries: 0) }
    let(:json_headers) { { "Content-Type" => "application/json" } }
    let(:examples_query) { { dataset: "ds-123", limit: "100", offset: "0" } }

    it "raises APIError on 401" do
      stub_request(:get, "#{endpoint}/api/v1/examples")
        .with(query: examples_query)
        .to_return(status: 401, body: '{"error": "Unauthorized"}', headers: json_headers)

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) do |error|
          expect(error.status_code).to eq(401)
          expect(error.message).to include("Unauthorized")
        end
    end

    it "raises APIError on 404" do
      stub_request(:get, "#{endpoint}/api/v1/examples")
        .with(query: examples_query)
        .to_return(status: 404, body: '{"error": "Not found"}', headers: json_headers)

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |e| expect(e.status_code).to eq(404) }
    end

    it "raises APIError on 429" do
      stub_request(:get, "#{endpoint}/api/v1/examples")
        .with(query: examples_query)
        .to_return(status: 429, body: '{"error": "Rate limited"}', headers: json_headers)

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) do |error|
          expect(error.status_code).to eq(429)
          expect(error.message).to include("Rate limited")
        end
    end

    it "raises APIError on 500" do
      stub_request(:get, "#{endpoint}/api/v1/examples")
        .with(query: examples_query)
        .to_return(status: 500, body: '{"error": "Server"}', headers: json_headers)

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |e| expect(e.status_code).to eq(500) }
    end

    it "raises APIError on connection failure" do
      stub_request(:get, "#{endpoint}/api/v1/examples")
        .with(query: examples_query)
        .to_raise(Faraday::ConnectionFailed.new("Connection refused"))

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |e| expect(e.message).to include("Network error") }
    end

    it "raises APIError on timeout" do
      stub_request(:get, "#{endpoint}/api/v1/examples")
        .with(query: examples_query)
        .to_timeout

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |e| expect(e.message).to include("Network error") }
    end
  end

  describe "GET retry behavior" do
    let(:client) { described_class.new(api_key: api_key, endpoint: endpoint, max_retries: 1) }
    let(:examples_query) { { dataset: "ds-123", limit: "100", offset: "0" } }
    let(:json_headers) { { "Content-Type" => "application/json" } }

    before { no_retry_backoff }

    it "retries a timeout once and then succeeds" do
      stub = stub_request(:get, "#{endpoint}/api/v1/examples")
             .with(query: examples_query)
             .to_timeout
             .then
             .to_return(status: 200, body: "[]", headers: json_headers)

      result = client.list_examples(dataset_id: "ds-123")

      expect(result).to eq([])
      expect(stub).to have_been_requested.times(2)
    end

    it "retries a 429 and then succeeds" do
      stub = stub_request(:get, "#{endpoint}/api/v1/examples")
             .with(query: examples_query)
             .to_return(status: 429, body: '{"error": "Rate limited"}', headers: json_headers)
             .then
             .to_return(status: 200, body: "[]", headers: json_headers)

      expect(client.list_examples(dataset_id: "ds-123")).to eq([])
      expect(stub).to have_been_requested.times(2)
    end

    it "raises APIError with the 429 after exhausting the retries" do
      stub = stub_request(:get, "#{endpoint}/api/v1/examples")
             .with(query: examples_query)
             .to_return(status: 429, body: '{"error": "Rate limited"}', headers: json_headers)

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(429) }
      expect(stub).to have_been_requested.times(2)
    end

    it "honours a small Retry-After" do
      stub = stub_request(:get, "#{endpoint}/api/v1/examples")
             .with(query: examples_query)
             .to_return(status: 429, body: '{"error": "Rate limited"}',
                        headers: json_headers.merge("Retry-After" => "1"))
             .then
             .to_return(status: 200, body: "[]", headers: json_headers)

      expect(client.list_examples(dataset_id: "ds-123")).to eq([])
      expect(stub).to have_been_requested.times(2)
      expect(retry_sleeps).to eq([1.0])
    end

    it "does not retry when Retry-After exceeds the interval cap" do
      stub = stub_request(:get, "#{endpoint}/api/v1/examples")
             .with(query: examples_query)
             .to_return(status: 429, body: '{"error": "Rate limited"}',
                        headers: json_headers.merge("Retry-After" => "86400"))

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(429) }
      expect(stub).to have_been_requested.once
      expect(retry_sleeps.max.to_f).to be <= Langsmith::Client::MAX_RETRY_INTERVAL
    end
  end

  describe "#create_experiment" do
    let(:tenant_id) { "test-tenant-id" }
    let(:session_body) { { id: "session-xyz-789", name: "my-experiment" }.to_json }

    it "sends POST to /api/v1/sessions with correct payload" do
      stub = stub_request(:post, "#{endpoint}/api/v1/sessions")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:name] == "my-experiment" &&
                 body[:reference_dataset_id] == "ds-123" &&
                 body[:description] == "Test experiment" &&
                 body[:extra] == { version: "1.0" }
             end
             .to_return(status: 200, body: session_body, headers: { "Content-Type" => "application/json" })

      result = client.create_experiment(
        name: "my-experiment", dataset_id: "ds-123",
        description: "Test experiment", metadata: { version: "1.0" }, tenant_id: tenant_id
      )

      expect(stub).to have_been_requested
      expect(result[:id]).to eq("session-xyz-789")
    end

    it "includes tenant_id header" do
      stub = stub_request(:post, "#{endpoint}/api/v1/sessions")
             .with(headers: { "X-Tenant-Id" => tenant_id })
             .to_return(status: 200, body: session_body, headers: { "Content-Type" => "application/json" })

      client.create_experiment(name: "my-experiment", dataset_id: "ds-123", tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end

    it "sends only provided fields and defaults start_time" do
      stub = stub_request(:post, "#{endpoint}/api/v1/sessions")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:name] == "my-experiment" && body[:reference_dataset_id] == "ds-123" &&
                 !body.key?(:description) && !body.key?(:extra) && body.key?(:start_time)
             end
             .to_return(status: 200, body: session_body, headers: { "Content-Type" => "application/json" })

      client.create_experiment(name: "my-experiment", dataset_id: "ds-123", tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end

    it "includes start_time as ISO-8601 string" do
      frozen_time = Time.utc(2026, 2, 10, 12, 0, 0)
      allow(Time).to receive(:now).and_return(frozen_time)

      stub = stub_request(:post, "#{endpoint}/api/v1/sessions")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:start_time] == "2026-02-10T12:00:00Z"
             end
             .to_return(status: 200, body: session_body, headers: { "Content-Type" => "application/json" })

      client.create_experiment(name: "my-experiment", dataset_id: "ds-123", tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end
  end

  describe "#close_experiment" do
    let(:tenant_id) { "test-tenant-id" }
    let(:close_body) { { id: "session-xyz-789", end_time: "2026-02-10T12:00:00Z" }.to_json }

    it "sends PATCH to /api/v1/sessions/:id with end_time" do
      stub = stub_request(:patch, "#{endpoint}/api/v1/sessions/session-xyz-789")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:end_time] == "2026-02-10T12:00:00Z"
             end
             .to_return(status: 200, body: close_body, headers: { "Content-Type" => "application/json" })

      result = client.close_experiment(
        experiment_id: "session-xyz-789", end_time: "2026-02-10T12:00:00Z", tenant_id: tenant_id
      )

      expect(stub).to have_been_requested
      expect(result[:end_time]).to eq("2026-02-10T12:00:00Z")
    end

    it "includes tenant_id header" do
      stub = stub_request(:patch, "#{endpoint}/api/v1/sessions/session-xyz-789")
             .with(headers: { "X-Tenant-Id" => tenant_id })
             .to_return(status: 200, body: close_body, headers: { "Content-Type" => "application/json" })

      client.close_experiment(
        experiment_id: "session-xyz-789", end_time: "2026-02-10T12:00:00Z", tenant_id: tenant_id
      )

      expect(stub).to have_been_requested
    end
  end

  describe "#create_feedback" do
    let(:json_headers) { { "Content-Type" => "application/json" } }
    let(:feedback_response) { { id: "fb-1", run_id: "run-123", key: "correctness" }.to_json }

    it "sends POST to /api/v1/feedback with run_id, key, and score" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:run_id] == "run-123" && body[:key] == "correctness" && body[:score] == 1
             end
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "correctness", score: 1)

      expect(stub).to have_been_requested
    end

    it "sends POST with value instead of score" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:run_id] == "run-123" && body[:key] == "sentiment" &&
                 body[:value] == "positive" && !body.key?(:score)
             end
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "sentiment", value: "positive")

      expect(stub).to have_been_requested
    end

    it "sends POST with comment" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:run_id] == "run-123" && body[:key] == "quality" && body[:comment] == "Looks good"
             end
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "quality", comment: "Looks good")

      expect(stub).to have_been_requested
    end

    it "includes tenant_id header" do
      tenant_id = "test-tenant-id"
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with(headers: { "X-Tenant-Id" => tenant_id })
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "correctness", score: 1, tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end

    it "sends only required fields when optionals are omitted" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:run_id] == "run-123" && body[:key] == "relevance" &&
                 !body.key?(:score) && !body.key?(:value) && !body.key?(:comment)
             end
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "relevance")

      expect(stub).to have_been_requested
    end

    # Expected values checked against Python's `round(score, 4)` (half to even) on the host.
    {
      0.03125 => "0.0312",
      0.09375 => "0.0938",
      -0.03125 => "-0.0312",
      0.33333333 => "0.3333",
      0.1859714 => "0.186",
      0.00045 => "0.0004"
    }.each do |score, serialized|
      it "rounds #{score} to #{serialized}" do
        stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
               .with { |request| request.body.include?("\"score\":#{serialized}") }
               .to_return(status: 200, body: feedback_response, headers: json_headers)

        client.create_feedback(run_id: "run-123", key: "correctness", score: score)

        expect(stub).to have_been_requested
      end
    end

    it "sends a rounded negative zero as 0.0" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with { |request| request.body.include?('"score":0.0') }
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "correctness", score: -0.00001)

      expect(stub).to have_been_requested
    end

    it "leaves integer scores untouched" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with do |request|
               score = JSON.parse(request.body, symbolize_names: true)[:score]
               score.is_a?(Integer) && score == 1
             end
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "correctness", score: 1)

      expect(stub).to have_been_requested
    end

    it "sends false scores and values" do
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .with do |request|
               body = JSON.parse(request.body, symbolize_names: true)
               body[:score] == false && body[:value] == false
             end
             .to_return(status: 200, body: feedback_response, headers: json_headers)

      client.create_feedback(run_id: "run-123", key: "correctness", score: false, value: false)

      expect(stub).to have_been_requested
    end

    it "does not replay a failing POST" do
      no_retry_backoff
      retrying = described_class.new(api_key: api_key, endpoint: endpoint, max_retries: 2)
      stub = stub_request(:post, "#{endpoint}/api/v1/feedback")
             .to_return(status: 500, body: '{"error": "Server"}', headers: json_headers)

      expect { retrying.create_feedback(run_id: "run-123", key: "correctness") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(500) }
      expect(stub).to have_been_requested.once
    end
  end

  describe "#read_run" do
    let(:json_headers) { { "Content-Type" => "application/json" } }
    let(:run_response) do
      {
        id: "run-abc-123",
        name: "my-chain",
        run_type: "chain",
        inputs: { question: "hello" },
        outputs: { answer: "world" },
        start_time: "2026-02-10T12:00:00Z",
        end_time: "2026-02-10T12:00:01Z",
        extra: { metadata: { model: "gpt-4" } },
        total_tokens: 42,
        child_run_ids: %w[child-1 child-2]
      }.to_json
    end

    it "sends GET to /api/v1/runs/:run_id" do
      stub = stub_request(:get, "#{endpoint}/api/v1/runs/run-abc-123")
             .to_return(status: 200, body: run_response, headers: json_headers)

      client.read_run(run_id: "run-abc-123")

      expect(stub).to have_been_requested
    end

    it "returns the run object with expected fields" do
      stub_request(:get, "#{endpoint}/api/v1/runs/run-abc-123")
        .to_return(status: 200, body: run_response, headers: json_headers)

      result = client.read_run(run_id: "run-abc-123")

      expect(result[:id]).to eq("run-abc-123")
      expect(result[:inputs]).to eq({ question: "hello" })
      expect(result[:outputs]).to eq({ answer: "world" })
      expect(result[:child_run_ids]).to eq(%w[child-1 child-2])
    end

    it "includes tenant_id header" do
      tenant_id = "test-tenant-id"
      stub = stub_request(:get, "#{endpoint}/api/v1/runs/run-abc-123")
             .with(headers: { "X-Tenant-Id" => tenant_id })
             .to_return(status: 200, body: run_response, headers: json_headers)

      client.read_run(run_id: "run-abc-123", tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end
  end

  describe "HTTP error details" do
    let(:json_headers) { { "Content-Type" => "application/json" } }

    def stub_batch_failure(status:, body:, headers: json_headers)
      stub_request(:post, "#{endpoint}/runs/batch")
        .to_return(status: status, body: body, headers: headers)
    end

    def api_error
      client.batch_ingest(post_runs: [{ name: "x" }])
      nil
    rescue Langsmith::Client::APIError => e
      e
    end

    it "raises a dedicated message for an org-scoped key with a JSON body" do
      stub_batch_failure(status: 403, body: '{"error":"org_scoped_key_requires_workspace"}')

      error = api_error

      expect(error.message).to include("org-scoped")
      expect(error.message).to include("tenant_id")
      expect(error.status_code).to eq(403)
      expect(error.response_body).to eq({ error: "org_scoped_key_requires_workspace" })
    end

    it "detects an org-scoped key in a non-JSON string body" do
      stub_batch_failure(status: 403, body: '{"error":"org_scoped_key_requires_workspace"}',
                         headers: { "Content-Type" => "text/plain" })

      error = api_error

      expect(error.message).to include("org-scoped")
      expect(error.response_body).to be_a(String)
    end

    it "raises a Forbidden message for a generic 403" do
      stub_batch_failure(status: 403, body: '{"error":"Forbidden"}')

      error = api_error

      expect(error.message).to include("Forbidden")
      expect(error.status_code).to eq(403)
      expect(error.response_body).to eq({ error: "Forbidden" })
    end

    {
      400 => "Bad request",
      409 => "Conflict",
      413 => "Payload too large: reduce the batch size"
    }.each do |status, message|
      it "raises a clear message for #{status}" do
        stub_batch_failure(status: status, body: '{"error":"nope"}')

        error = api_error

        expect(error.message).to include(message)
        expect(error.status_code).to eq(status)
        expect(error.response_body).to eq({ error: "nope" })
      end
    end

    it "includes the status for an unhandled status" do
      stub_batch_failure(status: 418, body: '{"error":"teapot"}')

      error = api_error

      expect(error.message).to include("HTTP status 418")
      expect(error.status_code).to eq(418)
    end

    it "bounds the 422 message excerpt but keeps the raw body" do
      long = "x" * 1000
      stub_batch_failure(status: 422, body: { error: long }.to_json)

      error = api_error

      expect(error.message).to include("Unprocessable entity:")
      expect(error.message).to include("...(truncated)")
      expect(error.message.length).to be < 600
      expect(error.response_body).to eq({ error: long })
    end

    it "redacts the API key and LangSmith tokens in the 422 message" do
      body = { error: "key #{api_key} token lsv2_pt_abcdef012345" }.to_json
      stub_batch_failure(status: 422, body: body)

      error = api_error

      expect(error.message).to include("[REDACTED]")
      expect(error.message).not_to include(api_key)
      expect(error.message).not_to include("lsv2_pt_abcdef012345")
      expect(error.response_body).to eq({ error: "key #{api_key} token lsv2_pt_abcdef012345" })
    end
  end

  describe "error handling" do
    let(:run) { Langsmith::Run.new(name: "test_run") }

    it "raises APIError on 401" do
      stub_request(:post, "#{endpoint}/runs")
        .to_return(status: 401, body: '{"error": "Unauthorized"}', headers: { "Content-Type" => "application/json" })

      expect { client.create_run(run) }.to raise_error(Langsmith::Client::APIError) do |error|
        expect(error.status_code).to eq(401)
        expect(error.message).to include("Unauthorized")
      end
    end

    it "raises APIError on 500" do
      stub_request(:post, "#{endpoint}/runs")
        .to_return(
          status: 500,
          body: '{"error": "Internal Server Error"}',
          headers: { "Content-Type" => "application/json" }
        )

      expect { client.create_run(run) }.to raise_error(Langsmith::Client::APIError) do |error|
        expect(error.status_code).to eq(500)
      end
    end

    it "raises APIError on connection failure" do
      stub_request(:post, "#{endpoint}/runs")
        .to_raise(Faraday::ConnectionFailed.new("Connection refused"))

      expect { client.create_run(run) }.to raise_error(Langsmith::Client::APIError) do |error|
        expect(error.message).to include("Network error")
      end
    end

    it "raises APIError on timeout" do
      stub_request(:post, "#{endpoint}/runs")
        .to_timeout

      expect { client.create_run(run) }.to raise_error(Langsmith::Client::APIError) do |error|
        expect(error.message).to include("Network error")
      end
    end
  end
end
