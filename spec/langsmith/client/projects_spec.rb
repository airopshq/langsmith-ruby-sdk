# frozen_string_literal: true

RSpec.describe Langsmith::Client::Projects do
  let(:client) { Langsmith::Client.new(api_key: "test_api_key", endpoint: "https://api.smith.langchain.com") }

  def json_headers
    { "Content-Type" => "application/json" }
  end

  def sessions_url
    "https://api.smith.langchain.com/api/v1/sessions"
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

  describe "#list_projects" do
    let(:projects) do
      [{ id: "session-1", name: "qa-baseline-v1-1a2b3c4d", reference_dataset_id: "ds-1", run_count: 25 }]
    end

    it "requests the session list with the filters" do
      stub = stub_request(:get, flat_query("include_stats" => "true", "limit" => "100", "name" => "exp",
                                           "name_contains" => "qa", "offset" => "0",
                                           "reference_dataset" => "ds-1"))
             .to_return(status: 200, body: projects.to_json, headers: json_headers)

      result = client.list_projects(name: "exp", name_contains: "qa", reference_dataset_id: "ds-1",
                                    include_stats: true)

      expect(stub).to have_been_requested
      expect(result.first).to include(id: "session-1", run_count: 25)
    end

    it "sends false for reference_free" do
      stub = stub_request(:get, flat_query("limit" => "100", "offset" => "0", "reference_free" => "false"))
             .to_return(status: 200, body: projects.to_json, headers: json_headers)

      client.list_projects(reference_free: false)

      expect(stub).to have_been_requested
    end

    it "serializes the metadata filter as JSON" do
      stub = stub_request(:get, flat_query("limit" => "100", "metadata" => '{"team":"evals"}', "offset" => "0"))
             .to_return(status: 200, body: projects.to_json, headers: json_headers)

      client.list_projects(metadata: { team: "evals" })

      expect(stub).to have_been_requested
    end

    it "sends repeated id params for project_ids on the wire" do
      sent = []
      stub = stub_request(:get, lambda { |uri|
        sent << uri.query if uri.path == "/api/v1/sessions"
        uri.path == "/api/v1/sessions"
      }).to_return(status: 200, body: projects.to_json, headers: json_headers)

      with_flat_array_query { client.list_projects(project_ids: %w[s-1 s-2]) }

      expect(stub).to have_been_requested
      expect(sent.last).to include("id=s-1&id=s-2")
      expect(sent.last).not_to include("%5B%5D")
    end

    it "returns [] without a request for empty project filters" do
      expect(client.list_projects(project_ids: [])).to eq([])
      expect(client.list_projects(reference_dataset_id: [])).to eq([])
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "includes the tenant_id header" do
      stub = stub_request(:get, sessions_url)
             .with(query: hash_including("limit" => "100"), headers: { "X-Tenant-Id" => tenant_id })
             .to_return(status: 200, body: projects.to_json, headers: json_headers)

      client.list_projects(tenant_id: tenant_id)

      expect(stub).to have_been_requested
    end
  end

  describe "#read_project" do
    let(:include_stats) { "include_stats=true" }
    let(:project) { { id: "session-1", name: "exp-1", reference_dataset_id: "ds-1" } }

    it "sends GET to /api/v1/sessions/:id without stats by default" do
      stub = stub_request(:get, "#{sessions_url}/session-1")
             .to_return(status: 200, body: project.to_json, headers: json_headers)

      result = client.read_project(project_id: "session-1")

      expect(stub).to have_been_requested
      expect(result).to eq(id: "session-1", name: "exp-1", reference_dataset_id: "ds-1")
    end

    it "requests stats by id when include_stats is true" do
      stub = stub_request(:get, ->(uri) { uri.path.end_with?("/sessions/session-1") && uri.query == include_stats })
             .to_return(status: 200, body: project.to_json, headers: json_headers)

      client.read_project(project_id: "session-1", include_stats: true)

      expect(stub).to have_been_requested
    end

    it "looks a project up by exact name with stats" do
      other = { id: "session-other", name: "exp-1-old" }
      stub = stub_request(:get, sessions_url)
             .with(query: hash_including("include_stats" => "true", "name" => "exp-1"))
             .to_return(status: 200, body: [other, project].to_json, headers: json_headers)

      result = client.read_project(project_name: "exp-1", include_stats: true)

      expect(stub).to have_been_requested
      expect(result[:id]).to eq("session-1")
    end

    it "raises APIError with 404 when the name does not exist" do
      stub_request(:get, sessions_url)
        .with(query: hash_including("name" => "missing"))
        .to_return(status: 200, body: "[]", headers: json_headers)

      expect { client.read_project(project_name: "missing") }
        .to raise_error(Langsmith::Client::APIError, 'Project "missing" not found') do |error|
          expect(error.status_code).to eq(404)
        end
    end

    it "raises APIError with 404 when the id does not exist" do
      stub_request(:get, "#{sessions_url}/missing")
        .to_return(status: 404, body: '{"detail": "not found"}', headers: json_headers)

      expect { client.read_project(project_id: "missing") }
        .to raise_error(Langsmith::Client::APIError) { |error| expect(error.status_code).to eq(404) }
    end

    it "raises ArgumentError unless exactly one identifier is given" do
      expect { client.read_project }.to raise_error(ArgumentError)
      expect { client.read_project(project_id: "session-1", project_name: "exp") }.to raise_error(ArgumentError)
    end
  end
end
