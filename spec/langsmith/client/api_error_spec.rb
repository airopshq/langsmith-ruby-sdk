# frozen_string_literal: true

RSpec.describe Langsmith::Client::APIError do
  it "keeps an explicitly nil excerpt instead of recomputing it" do
    error = described_class.new("boom", status_code: 422, response_body: "secret", body_excerpt: nil)

    expect(error.body_excerpt).to be_nil
  end

  it "computes an excerpt lazily when none was supplied" do
    error = described_class.new("boom", status_code: 403, response_body: { error: "Forbidden" })

    expect(error.body_excerpt).to eq('{"error":"Forbidden"}')
  end
end
