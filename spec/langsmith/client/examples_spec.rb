# frozen_string_literal: true

RSpec.describe Langsmith::Client::Examples do
  let(:client) { Langsmith::Client.new(api_key: "test_api_key", endpoint: "https://api.smith.langchain.com") }

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def examples_url
    "https://api.smith.langchain.com/api/v1/examples"
  end

  def tenant_id
    "test-tenant-id"
  end

  # Matches the raw query string decoded with Faraday's flat encoder (repeated params become arrays),
  # so the assertions do not depend on WebMock's query normalization.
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

  describe "#list_examples" do
    let(:rows) do
      [
        { id: "ex-1", dataset_id: "ds-123", inputs: { text: "hello" }, outputs: { label: "greeting" } },
        { id: "ex-2", dataset_id: "ds-123", inputs: { text: "bye" }, outputs: { label: "farewell" } }
      ]
    end

    it "requests the first page of the dataset" do
      stub = stub_request(:get, flat_query("dataset" => "ds-123", "limit" => "100", "offset" => "0"))
             .to_return(page(rows))

      result = client.list_examples(dataset_id: "ds-123")

      expect(stub).to have_been_requested.once
      expect(result.first).to include(id: "ex-1", inputs: { text: "hello" }, outputs: { label: "greeting" })
    end

    it "includes the tenant_id header" do
      stub = stub_request(:get, examples_url)
             .with(query: hash_including("dataset" => "ds-123"), headers: { "X-Tenant-Id" => tenant_id })
             .to_return(page(rows))

      client.list_examples(dataset_id: "ds-123", tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end

    it "falls back to the configured tenant_id" do
      Langsmith.configuration.tenant_id = "configured-tenant"
      stub = stub_request(:get, examples_url)
             .with(query: hash_including("dataset" => "ds-123"), headers: { "X-Tenant-Id" => "configured-tenant" })
             .to_return(page(rows))

      client.list_examples(dataset_id: "ds-123")

      expect(stub).to have_been_requested
    end

    it "pages through the whole dataset when limit is nil" do
      full_page = Array.new(100) { |index| { id: "ex-#{index}" } }
      first = stub_request(:get, examples_url)
              .with(query: hash_including("offset" => "0"))
              .to_return(page(full_page))
      second = stub_request(:get, examples_url)
               .with(query: hash_including("offset" => "100"))
               .to_return(page([{ id: "ex-last" }]))

      result = client.list_examples(dataset_id: "ds-123")

      expect(result.length).to eq(101)
      expect(result.last).to eq({ id: "ex-last" })
      expect(first).to have_been_requested
      expect(second).to have_been_requested
    end

    it "stops after a short page" do
      stub = stub_request(:get, examples_url).with(query: hash_including("dataset" => "ds-123")).to_return(page(rows))

      expect(client.list_examples(dataset_id: "ds-123").length).to eq(2)
      expect(stub).to have_been_requested.once
    end

    it "respects a limit smaller than a page" do
      stub = stub_request(:get, flat_query("dataset" => "ds-123", "limit" => "1", "offset" => "0"))
             .to_return(page(rows))

      expect(client.list_examples(dataset_id: "ds-123", limit: 1).map { |row| row[:id] }).to eq(["ex-1"])
      expect(stub).to have_been_requested.once
    end

    it "fetches pages of 100 and truncates to a larger limit" do
      full_page = Array.new(100) { |index| { id: "ex-#{index}" } }
      stub_request(:get, examples_url).with(query: hash_including("offset" => "0")).to_return(page(full_page))
      stub_request(:get, examples_url).with(query: hash_including("offset" => "100")).to_return(page(full_page))

      expect(client.list_examples(dataset_id: "ds-123", limit: 150).length).to eq(150)
    end

    it "starts at the given offset" do
      stub = stub_request(:get, flat_query("dataset" => "ds-123", "limit" => "10", "offset" => "45"))
             .to_return(page(Array.new(6) { |index| { id: "ex-#{index}" } }))

      expect(client.list_examples(dataset_id: "ds-123", limit: 10, offset: 45).length).to eq(6)
      expect(stub).to have_been_requested.once
    end

    it "sends repeated id params for example_ids on the wire" do
      sent = []
      stub = stub_request(:get, lambda { |uri|
        sent << uri.query if uri.path == "/api/v1/examples"
        uri.path == "/api/v1/examples"
      }).to_return(page(rows))

      with_flat_array_query { client.list_examples(dataset_id: "ds-123", example_ids: %w[ex-1 ex-2]) }

      expect(stub).to have_been_requested
      expect(sent.last).to include("id=ex-1&id=ex-2")
      expect(sent.last).not_to include("%5B%5D")
    end

    it "sends repeated splits params on the wire" do
      sent = []
      stub = stub_request(:get, lambda { |uri|
        sent << uri.query if uri.path == "/api/v1/examples"
        uri.path == "/api/v1/examples"
      }).to_return(page(rows))

      with_flat_array_query { client.list_examples(dataset_id: "ds-123", splits: %w[train test]) }

      expect(stub).to have_been_requested
      expect(sent.last).to include("splits=train")
      expect(sent.last).to include("splits=test")
    end

    it "returns [] without a request for empty example filters" do
      expect(client.list_examples(dataset_id: "ds-123", example_ids: [])).to eq([])
      expect(client.list_examples(dataset_id: "ds-123", splits: [])).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "serializes the metadata filter as JSON" do
      stub = stub_request(:get, flat_query("dataset" => "ds-123", "limit" => "100", "metadata" => '{"tenant":"acme"}',
                                           "offset" => "0"))
             .to_return(page(rows))

      client.list_examples(dataset_id: "ds-123", metadata: { tenant: "acme" })

      expect(stub).to have_been_requested
    end

    it "sends a frozen non-UTC Time as UTC without mutating it" do
      as_of = Time.new(2026, 2, 10, 12, 0, 0, "+02:00").freeze
      stub = stub_request(:get, flat_query("as_of" => "2026-02-10T10:00:00.000000Z", "dataset" => "ds-123",
                                           "limit" => "100", "offset" => "0"))
             .to_return(page(rows))

      client.list_examples(dataset_id: "ds-123", as_of: as_of)

      expect(stub).to have_been_requested
      expect(as_of.utc_offset).to eq(7200)
    end

    it "sends as_of as ISO-8601 with microseconds" do
      stub = stub_request(:get, flat_query("as_of" => "2026-02-10T12:00:00.123456Z", "dataset" => "ds-123",
                                           "limit" => "100", "offset" => "0"))
             .to_return(page(rows))

      client.list_examples(dataset_id: "ds-123", as_of: Time.utc(2026, 2, 10, 12, 0, 0, 123_456))

      expect(stub).to have_been_requested
    end

    it "sends a String as_of unchanged" do
      stub = stub_request(:get, flat_query("as_of" => "latest", "dataset" => "ds-123", "limit" => "100",
                                           "offset" => "0"))
             .to_return(page(rows))

      client.list_examples(dataset_id: "ds-123", as_of: "latest")

      expect(stub).to have_been_requested
    end

    it "raises APIError when a page is not an Array" do
      stub_request(:get, examples_url)
        .with(query: hash_including("dataset" => "ds-123"))
        .to_return(page({ message: "ok" }))

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError, /expected an Array/)
    end

    it "raises APIError when a page request fails" do
      stub_request(:get, examples_url)
        .with(query: hash_including("dataset" => "ds-123"))
        .to_return(status: 404, body: '{"detail": "not found"}', headers: json_headers)

      expect { client.list_examples(dataset_id: "ds-123") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end
  end

  describe "#read_example" do
    let(:example_url) { "https://api.smith.langchain.com/api/v1/examples/ex-1" }
    let(:example) { { id: "ex-1", dataset_id: "ds-123", inputs: { text: "hello" } } }

    it "sends GET to /api/v1/examples/:id" do
      stub = stub_request(:get, example_url).to_return(status: 200, body: example.to_json, headers: json_headers)

      result = client.read_example(example_id: "ex-1")

      expect(stub).to have_been_requested
      expect(result).to eq(id: "ex-1", dataset_id: "ds-123", inputs: { text: "hello" })
    end

    it "forwards as_of as a query param" do
      stub = stub_request(:get, example_url)
             .with(query: { as_of: "2026-02-10T12:00:00Z" })
             .to_return(status: 200, body: example.to_json, headers: json_headers)

      client.read_example(example_id: "ex-1", as_of: "2026-02-10T12:00:00Z")

      expect(stub).to have_been_requested
    end

    it "raises APIError with 404 when the example is missing" do
      stub_request(:get, "https://api.smith.langchain.com/api/v1/examples/missing")
        .to_return(status: 404, body: '{"detail": "not found"}', headers: json_headers)

      expect { client.read_example(example_id: "missing") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end
  end

  describe "#create_example" do
    let(:created) { { id: "ex-new", dataset_id: "ds-123", inputs: { text: "hi" } } }
    let(:expected_body) do
      { dataset_id: "ds-123", inputs: { text: "hi" }, outputs: { label: "greeting" },
        metadata: { split: "test" }, split: "test", id: "ex-new" }
    end

    it "sends POST with the example fields" do
      stub = stub_request(:post, examples_url)
             .with { |request| JSON.parse(request.body, symbolize_names: true) == expected_body }
             .to_return(status: 200, body: created.to_json, headers: json_headers)

      result = client.create_example(
        dataset_id: "ds-123", inputs: { text: "hi" }, outputs: { label: "greeting" },
        metadata: { split: "test" }, split: "test", example_id: "ex-new"
      )

      expect(stub).to have_been_requested
      expect(result[:id]).to eq("ex-new")
    end

    it "omits optional fields when nil" do
      stub = stub_request(:post, examples_url)
             .with { |request| JSON.parse(request.body, symbolize_names: true).keys == %i[dataset_id inputs] }
             .to_return(status: 200, body: created.to_json, headers: json_headers)

      client.create_example(dataset_id: "ds-123", inputs: { text: "hi" })

      expect(stub).to have_been_requested
    end
  end

  describe "#update_example" do
    let(:updated) { { id: "ex-1", outputs: { label: "goodbye" } } }

    it "sends PATCH with only the given fields" do
      stub = stub_request(:patch, "https://api.smith.langchain.com/api/v1/examples/ex-1")
             .with do |request|
               JSON.parse(request.body, symbolize_names: true) == { outputs: { label: "goodbye" }, metadata: { v: 2 } }
             end
             .to_return(status: 200, body: updated.to_json, headers: json_headers)

      result = client.update_example(example_id: "ex-1", outputs: { label: "goodbye" }, metadata: { v: 2 })

      expect(stub).to have_been_requested
      expect(result[:outputs]).to eq(label: "goodbye")
    end

    it "raises APIError with 404 when the example is missing" do
      stub_request(:patch, "https://api.smith.langchain.com/api/v1/examples/missing")
        .to_return(status: 404, body: '{"detail": "not found"}', headers: json_headers)

      expect { client.update_example(example_id: "missing", outputs: {}) }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end
  end
end
