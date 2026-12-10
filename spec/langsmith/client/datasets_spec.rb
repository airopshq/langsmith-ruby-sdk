# frozen_string_literal: true

RSpec.describe Langsmith::Client::Datasets do
  let(:client) { Langsmith::Client.new(api_key: "test_api_key", endpoint: "https://api.smith.langchain.com") }

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def datasets_url
    "https://api.smith.langchain.com/api/v1/datasets"
  end

  def tenant_id
    "test-tenant-id"
  end

  # Matches the raw query string decoded with Faraday's flat encoder (repeated params become arrays).
  def flat_query(params)
    ->(uri) { Faraday::FlatParamsEncoder.decode(uri.query) == params }
  end

  before do
    Langsmith.configure do |config|
      config.api_key = "test_api_key"
      config.endpoint = "https://api.smith.langchain.com"
    end
  end

  describe "#list_datasets" do
    let(:rows) { [{ id: "ds-1", name: "faq-golden-v1", example_count: 51 }] }

    it "requests the dataset list with the filters" do
      stub = stub_request(:get, flat_query("data_type" => "kv", "limit" => "100", "name" => "ds",
                                           "name_contains" => "faq", "offset" => "0"))
             .to_return(status: 200, body: rows.to_json, headers: json_headers)

      result = client.list_datasets(dataset_name: "ds", dataset_name_contains: "faq", data_type: "kv")

      expect(stub).to have_been_requested
      expect(result.first).to eq(id: "ds-1", name: "faq-golden-v1", example_count: 51)
    end

    it "serializes the metadata filter as JSON" do
      stub = stub_request(:get, flat_query("limit" => "100", "metadata" => '{"team":"evals"}', "offset" => "0"))
             .to_return(status: 200, body: rows.to_json, headers: json_headers)

      client.list_datasets(metadata: { team: "evals" })

      expect(stub).to have_been_requested
    end

    it "sends repeated id params for dataset_ids on the wire" do
      sent = []
      stub = stub_request(:get, lambda { |uri|
        sent << uri.query if uri.path == "/api/v1/datasets"
        uri.path == "/api/v1/datasets"
      }).to_return(status: 200, body: rows.to_json, headers: json_headers)

      with_flat_array_query { client.list_datasets(dataset_ids: %w[ds-1 ds-2]) }

      expect(stub).to have_been_requested
      expect(sent.last).to include("id=ds-1&id=ds-2")
      expect(sent.last).not_to include("%5B%5D")
    end

    it "returns [] without a request for empty array filters" do
      expect(client.list_datasets(dataset_ids: [])).to eq([])
      expect(client.list_datasets(data_type: [])).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "raises ArgumentError for a negative limit" do
      expect { client.list_datasets(limit: -1) }.to raise_error(ArgumentError, /negative/)
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "pages through the results until a short page" do
      full_page = Array.new(100) { |index| { id: "ds-#{index}" } }
      first = stub_request(:get, datasets_url)
              .with(query: hash_including("limit" => "100", "offset" => "0"))
              .to_return(status: 200, body: full_page.to_json, headers: json_headers)
      second = stub_request(:get, datasets_url)
               .with(query: hash_including("limit" => "100", "offset" => "100"))
               .to_return(status: 200, body: [{ id: "ds-100" }].to_json, headers: json_headers)

      result = client.list_datasets

      expect(result.length).to eq(101)
      expect(result.last[:id]).to eq("ds-100")
      expect(first).to have_been_requested
      expect(second).to have_been_requested
    end

    it "includes the tenant_id header" do
      stub = stub_request(:get, datasets_url)
             .with(query: hash_including("limit" => "100"), headers: { "X-Tenant-Id" => tenant_id })
             .to_return(status: 200, body: rows.to_json, headers: json_headers)

      client.list_datasets(tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end

    it "returns an empty array when nothing matches" do
      stub_request(:get, datasets_url)
        .with(query: hash_including("name" => "missing"))
        .to_return(status: 200, body: "[]", headers: json_headers)

      expect(client.list_datasets(dataset_name: "missing")).to eq([])
    end
  end

  describe "#read_dataset" do
    let(:dataset) { { id: "ds-1", name: "faq-golden-v1", tenant_id: tenant_id, example_count: 51 } }

    it "sends GET to /api/v1/datasets/:id" do
      stub = stub_request(:get, "#{datasets_url}/ds-1")
             .to_return(status: 200, body: dataset.to_json, headers: json_headers)

      result = client.read_dataset(dataset_id: "ds-1")

      expect(stub).to have_been_requested
      expect(result).to include(id: "ds-1", example_count: 51)
    end

    it "looks a dataset up by exact name and ignores other matches" do
      other = { id: "ds-other", name: "faq-golden-v1-old" }
      stub = stub_request(:get, datasets_url)
             .with(query: hash_including("name" => "faq-golden-v1"))
             .to_return(status: 200, body: [other, dataset].to_json, headers: json_headers)

      result = client.read_dataset(dataset_name: "faq-golden-v1")

      expect(stub).to have_been_requested
      expect(result[:id]).to eq("ds-1")
    end

    it "raises APIError with 404 when the name does not exist" do
      stub_request(:get, datasets_url)
        .with(query: hash_including("name" => "missing"))
        .to_return(status: 200, body: "[]", headers: json_headers)

      expect { client.read_dataset(dataset_name: "missing") }
        .to raise_error(Langsmith::Client::APIError, 'Dataset "missing" not found') do |error|
          expect(error.status_code).to eq(404)
        end
    end

    it "raises APIError with 404 when the id does not exist" do
      stub_request(:get, "#{datasets_url}/missing")
        .to_return(status: 404, body: '{"detail": "not found"}', headers: json_headers)

      expect { client.read_dataset(dataset_id: "missing") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end

    it "raises ArgumentError unless exactly one identifier is given" do
      expect { client.read_dataset }.to raise_error(ArgumentError)
      expect { client.read_dataset(dataset_id: "ds-1", dataset_name: "ds") }.to raise_error(ArgumentError)
    end
  end

  describe "#create_dataset" do
    it "sends POST with the name, description and metadata" do
      stub = stub_request(:post, datasets_url)
             .with do |request|
               JSON.parse(request.body, symbolize_names: true) == {
                 name: "test-ds", description: "A test dataset", extra: { metadata: { purpose: "test" } }
               }
             end
             .to_return(status: 200, body: { id: "ds-new", name: "test-ds" }.to_json, headers: json_headers)

      result = client.create_dataset(name: "test-ds", description: "A test dataset", metadata: { purpose: "test" })

      expect(stub).to have_been_requested
      expect(result[:id]).to eq("ds-new")
    end

    it "omits optional fields when nil" do
      stub = stub_request(:post, datasets_url)
             .with { |request| JSON.parse(request.body, symbolize_names: true).keys == [:name] }
             .to_return(status: 200, body: { id: "ds-new", name: "test-ds" }.to_json, headers: json_headers)

      client.create_dataset(name: "test-ds")

      expect(stub).to have_been_requested
    end

    it "raises APIError with 409 when the name is taken" do
      stub_request(:post, datasets_url)
        .to_return(status: 409, body: '{"detail": "already exists"}', headers: json_headers)

      expect { client.create_dataset(name: "test-ds") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(409) }
    end
  end

  describe "#delete_dataset" do
    it "sends DELETE to /api/v1/datasets/:id" do
      stub = stub_request(:delete, "#{datasets_url}/ds-1").to_return(status: 200, body: "")

      result = client.delete_dataset(dataset_id: "ds-1")

      expect(stub).to have_been_requested
      expect(result).not_to be_a(Hash)
    end

    it "raises APIError with 404 when the dataset is missing" do
      stub_request(:delete, "#{datasets_url}/missing").to_return(status: 404, body: '{"detail": "not found"}')

      expect { client.delete_dataset(dataset_id: "missing") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end
  end
end
