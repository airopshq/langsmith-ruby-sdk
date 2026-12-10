# frozen_string_literal: true

RSpec.describe Langsmith::Client::Feedback do
  let(:client) { Langsmith::Client.new(api_key: "test_api_key", endpoint: "https://api.smith.langchain.com") }

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def feedback_url
    "https://api.smith.langchain.com/api/v1/feedback"
  end

  # Matches the raw query string decoded with Faraday's flat encoder (repeated params become arrays).
  def flat_query(params)
    ->(uri) { Faraday::FlatParamsEncoder.decode(uri.query) == params }
  end

  def page(rows)
    { status: 200, body: rows.to_json, headers: json_headers }
  end

  before do
    Langsmith.configure do |config|
      config.api_key = "test_api_key"
      config.endpoint = "https://api.smith.langchain.com"
    end
  end

  describe "#list_feedback" do
    let(:rows) { [{ id: "fb-1", run_id: "run-1", key: "correctness", score: 0.5 }] }

    it "requests feedback for the runs, keys and sources" do
      stub = stub_request(:get, flat_query("key" => "correctness", "limit" => "100", "offset" => "0",
                                           "run" => "run-1", "source" => "api"))
             .to_return(page(rows))

      result = client.list_feedback(run_ids: "run-1", feedback_key: "correctness", feedback_source_type: "api")

      expect(stub).to have_been_requested
      expect(result.first).to eq(id: "fb-1", run_id: "run-1", key: "correctness", score: 0.5)
    end

    it "sends repeated run params for run_ids on the wire" do
      sent = []
      stub = stub_request(:get, lambda { |uri|
        sent << uri.query if uri.path == "/api/v1/feedback"
        uri.path == "/api/v1/feedback"
      }).to_return(page(rows))

      with_flat_array_query { client.list_feedback(run_ids: %w[run-1 run-2]) }

      expect(stub).to have_been_requested
      expect(sent.last).to include("run=run-1&run=run-2")
      expect(sent.last).not_to include("%5B%5D")
    end

    it "returns [] without a request for empty filters" do
      expect(client.list_feedback(run_ids: [])).to eq([])
      expect(client.list_feedback(feedback_key: [])).to eq([])
      expect(client.list_feedback(feedback_source_type: [])).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "returns [] without a request for limit 0" do
      expect(client.list_feedback(run_ids: "run-1", limit: 0)).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "pages through the results until a short page" do
      full_page = Array.new(100) { |index| { id: "fb-#{index}" } }
      first = stub_request(:get, feedback_url)
              .with(query: hash_including("limit" => "100", "offset" => "0"))
              .to_return(page(full_page))
      second = stub_request(:get, feedback_url)
               .with(query: hash_including("limit" => "100", "offset" => "100"))
               .to_return(page([{ id: "fb-100" }]))

      result = client.list_feedback(run_ids: "run-1")

      expect(result.length).to eq(101)
      expect(result.last[:id]).to eq("fb-100")
      expect(first).to have_been_requested
      expect(second).to have_been_requested
    end

    it "stops at the limit without an extra request" do
      stub = stub_request(:get, feedback_url)
             .with(query: hash_including("limit" => "1"))
             .to_return(page(rows))

      expect(client.list_feedback(run_ids: "run-1", limit: 1).length).to eq(1)
      expect(stub).to have_been_requested.once
    end

    it "includes the tenant_id header" do
      stub = stub_request(:get, feedback_url)
             .with(query: hash_including("run" => "run-1"), headers: { "X-Tenant-Id" => "test-tenant-id" })
             .to_return(page(rows))

      client.list_feedback(run_ids: "run-1", tenant_id: "test-tenant-id")

      expect(stub).to have_been_requested
    end

    it "raises APIError on a failed request" do
      stub_request(:get, feedback_url)
        .with(query: hash_including("run" => "run-1"))
        .to_return(status: 500, body: '{"detail": "boom"}', headers: json_headers)

      no_retries = Langsmith::Client.new(api_key: "test_api_key",
                                         endpoint: "https://api.smith.langchain.com",
                                         max_retries: 0)
      expect { no_retries.list_feedback(run_ids: "run-1") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(500) }
    end
  end
end
