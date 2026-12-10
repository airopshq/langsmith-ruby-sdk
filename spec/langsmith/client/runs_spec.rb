# frozen_string_literal: true

RSpec.describe Langsmith::Client::Runs do
  let(:client) { Langsmith::Client.new(api_key: "test_api_key", endpoint: "https://api.smith.langchain.com") }
  let(:runs) { [{ id: "run-1", name: "chain", trace_id: "trace-1", reference_example_id: "ex-1" }] }
  let(:session_id) { "session-1" }

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def endpoint
    "https://api.smith.langchain.com"
  end

  def runs_url
    "#{endpoint}/api/v1/runs/query"
  end

  def body_of(request)
    JSON.parse(request.body, symbolize_names: true)
  end

  def page(rows, cursor)
    { status: 200, body: { runs: rows, cursors: { next: cursor } }.to_json, headers: json_headers }
  end

  before do
    Langsmith.configure do |config|
      config.api_key = "test_api_key"
      config.endpoint = endpoint
    end
  end

  describe "#list_runs" do
    let(:filters) do
      { project_id: session_id, trace_id: "trace-1", run_type: "llm", reference_example_id: "ex-1",
        parent_run_id: "run-parent", run_ids: ["run-1"], is_root: false, error: false, filter: 'eq(name, "x")',
        trace_filter: 'eq(name, "y")', tree_filter: 'eq(name, "z")',
        start_time: Time.utc(2026, 2, 10, 12, 0, 0, 123_456), select: "id" }
    end
    let(:expected_body) do
      { session: [session_id], trace: "trace-1", run_type: "llm", reference_example: ["ex-1"],
        parent_run: "run-parent", id: ["run-1"], is_root: false, error: false, filter: 'eq(name, "x")',
        trace_filter: 'eq(name, "y")', tree_filter: 'eq(name, "z")',
        start_time: "2026-02-10T12:00:00.123456Z", select: ["id"], limit: 100 }
    end

    it "sends POST with the session filter and a full page size" do
      stub = stub_request(:post, runs_url)
             .with { |request| body_of(request) == { session: [session_id], limit: 100 } }
             .to_return(page(runs, nil))

      result = client.list_runs(project_id: session_id)

      expect(stub).to have_been_requested
      expect(result).to eq(runs)
    end

    it "sends every given filter and keeps false values" do
      stub = stub_request(:post, runs_url)
             .with { |request| body_of(request) == expected_body }
             .to_return(page(runs, nil))

      client.list_runs(**filters)

      expect(stub).to have_been_requested
    end

    it "resolves project_name to a session id" do
      stub_request(:get, "#{endpoint}/api/v1/sessions")
        .with(query: hash_including("name" => "exp-1"))
        .to_return(status: 200, body: [{ id: session_id, name: "exp-1" }].to_json, headers: json_headers)
      stub = stub_request(:post, runs_url)
             .with { |request| body_of(request) == { session: [session_id], limit: 100 } }
             .to_return(page(runs, nil))

      result = client.list_runs(project_name: "exp-1")

      expect(stub).to have_been_requested
      expect(result.length).to eq(1)
    end

    it "raises APIError with 404 when project_name does not exist" do
      stub_request(:get, "#{endpoint}/api/v1/sessions")
        .with(query: hash_including("name" => "missing"))
        .to_return(status: 200, body: "[]", headers: json_headers)

      expect { client.list_runs(project_name: "missing") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end

    it "raises ArgumentError when project_id and project_name are both given" do
      expect { client.list_runs(project_id: session_id, project_name: "exp-1") }.to raise_error(ArgumentError)
    end

    it "follows cursors.next until it is nil" do
      first = stub_request(:post, runs_url)
              .with { |request| body_of(request)[:cursor].nil? }
              .to_return(page([{ id: "run-1" }], "cursor-1"))
      second = stub_request(:post, runs_url)
               .with { |request| body_of(request)[:cursor] == "cursor-1" }
               .to_return(page([{ id: "run-2" }, { id: "run-3" }], nil))

      result = client.list_runs(project_id: session_id)

      expect(result.map { |run| run[:id] }).to eq(%w[run-1 run-2 run-3])
      expect(first).to have_been_requested
      expect(second).to have_been_requested
    end

    it "stops at the limit without an extra request" do
      stub = stub_request(:post, runs_url)
             .with { |request| body_of(request) == { session: [session_id], limit: 2 } }
             .to_return(page([{ id: "run-1" }, { id: "run-2" }], "cursor-1"))

      result = client.list_runs(project_id: session_id, limit: 2)

      expect(result.length).to eq(2)
      expect(stub).to have_been_requested.once
    end

    it "truncates a larger limit" do
      stub_request(:post, runs_url)
        .with { |request| body_of(request)[:cursor].nil? }
        .to_return(page(Array.new(100) { |index| { id: "run-#{index}" } }, "cursor-1"))
      stub_request(:post, runs_url)
        .with { |request| body_of(request)[:cursor] == "cursor-1" }
        .to_return(page([{ id: "run-100" }], nil))

      expect(client.list_runs(project_id: session_id, limit: 150).length).to eq(101)
    end

    it "stops when the API returns the same cursor again" do
      full_page = Array.new(100) { |index| { id: "run-#{index}" } }
      first = stub_request(:post, runs_url)
              .with { |request| body_of(request)[:cursor].nil? }
              .to_return(page(full_page, "cursor-1"))
      repeated = stub_request(:post, runs_url)
                 .with { |request| body_of(request)[:cursor] == "cursor-1" }
                 .to_return(page(full_page, "cursor-1"))

      expect(client.list_runs(project_id: session_id).length).to eq(200)
      expect(first).to have_been_requested.once
      expect(repeated).to have_been_requested.once
    end

    it "validates limit before short-circuiting an empty filter" do
      expect { client.list_runs(run_ids: [], limit: -1) }.to raise_error(ArgumentError, /negative/)
    end

    it "returns [] without a request for empty filters" do
      expect(client.list_runs(run_ids: [])).to eq([])
      expect(client.list_runs(project_id: [])).to eq([])
      expect(client.list_runs(reference_example_id: [])).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "returns [] for limit 0 without looking the project up" do
      expect(client.list_runs(project_name: "exp-1", limit: 0)).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "raises APIError when the runs query body has no runs" do
      stub_request(:post, runs_url).to_return(status: 200, body: { cursors: {} }.to_json, headers: json_headers)

      expect { client.list_runs(project_id: session_id) }
        .to raise_error(Langsmith::Client::APIError, /expected a "runs" Array/)
    end

    it "stops on an empty page" do
      stub = stub_request(:post, runs_url)
             .with { |request| body_of(request)[:cursor].nil? }
             .to_return(page([], "cursor-1"))

      expect(client.list_runs(project_id: session_id)).to eq([])
      expect(stub).to have_been_requested.once
    end

    it "raises APIError for a bare array response" do
      stub_request(:post, runs_url).to_return(status: 200, body: runs.to_json, headers: json_headers)

      expect { client.list_runs(project_id: session_id) }
        .to raise_error(Langsmith::Client::APIError, /expected a "runs" Array/)
    end

    it "retries a 429 on the runs query" do
      no_retry_backoff
      retrying = Langsmith::Client.new(api_key: "test_api_key", endpoint: endpoint, max_retries: 1)
      stub = stub_request(:post, runs_url)
             .to_return(status: 429, body: '{"detail": "rate limited"}', headers: json_headers)
             .then
             .to_return(page(runs, nil))

      expect(retrying.list_runs(project_id: session_id).length).to eq(1)
      expect(stub).to have_been_requested.times(2)
    end

    it "includes the tenant_id header" do
      stub = stub_request(:post, runs_url)
             .with(headers: { "X-Tenant-Id" => "test-tenant-id" })
             .to_return(page(runs, nil))

      client.list_runs(project_id: session_id, tenant_id: "test-tenant-id")

      expect(stub).to have_been_requested
    end
  end
end
