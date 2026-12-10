# frozen_string_literal: true

RSpec.describe Langsmith::Client::ErrorDetails do
  let(:max) { described_class::MAX_BODY_EXCERPT }
  let(:marker) { described_class::TRUNCATION_MARKER }

  describe ".body_excerpt" do
    it "returns nil for nil" do
      expect(described_class.body_excerpt(nil)).to be_nil
    end

    it "returns nil for an empty String, Hash and Array" do
      expect(described_class.body_excerpt("")).to be_nil
      expect(described_class.body_excerpt({})).to be_nil
      expect(described_class.body_excerpt([])).to be_nil
    end

    it "returns a String body unchanged" do
      expect(described_class.body_excerpt("plain body")).to eq("plain body")
    end

    it "serializes a Hash as JSON" do
      expect(described_class.body_excerpt({ error: "Forbidden" })).to eq('{"error":"Forbidden"}')
    end

    it "serializes symbol and string keys the same way" do
      expect(described_class.body_excerpt({ "error" => "Forbidden" }))
        .to eq(described_class.body_excerpt({ error: "Forbidden" }))
    end

    it "serializes an Array as JSON" do
      expect(described_class.body_excerpt([1, 2])).to eq("[1,2]")
    end

    it "returns nil for a non-wire object instead of inspecting it" do
      object = Class.new do
        def to_json(*)
          raise "cannot serialize"
        end
      end.new

      expect(described_class.body_excerpt(object)).to be_nil
    end

    it "returns nil for a non-wire body such as Faraday::Env" do
      env = Faraday::Env.new
      env.request_headers = { "Authorization" => "Bearer header-secret" }

      expect(described_class.body_excerpt(env)).to be_nil
    end

    it "returns nil when a non-wire object is nested in a Hash" do
      env = Faraday::Env.new
      env.request_headers = { "Authorization" => "Bearer header-secret" }

      expect(described_class.body_excerpt({ error: env })).to be_nil
    end

    it "returns nil for a self-referential Array body" do
      array = []
      array << array

      expect(described_class.body_excerpt(array)).to be_nil
    end

    it "returns nil for a self-referential Hash body" do
      hash = {}
      hash[:self] = hash

      expect(described_class.body_excerpt(hash)).to be_nil
    end

    it "canonicalizes a JSON String body so escaped secrets are redacted" do
      excerpt = described_class.body_excerpt(%q({"error":"synthetic\/key"}), redact: ["synthetic/key"])

      expect(excerpt).to eq('{"error":"[REDACTED]"}')
    end

    it "canonicalizes unicode escapes in a JSON String body" do
      excerpt = described_class.body_excerpt(%q({"error":"\u0073ynthetic/key"}), redact: ["synthetic/key"])

      expect(excerpt).to eq('{"error":"[REDACTED]"}')
    end

    it "keeps a non-JSON String body unchanged" do
      expect(described_class.body_excerpt("not { json }")).to eq("not { json }")
    end

    it "keeps a plain JSON String body readable" do
      expect(described_class.body_excerpt('{"error":"Forbidden"}')).to eq('{"error":"Forbidden"}')
    end

    it "canonicalizes a scalar JSON String body so escaped secrets are redacted" do
      excerpt = described_class.body_excerpt('"synthetic\u002dsecret"', redact: ["synthetic-secret"])

      expect(excerpt).to eq('"[REDACTED]"')
    end

    it "omits an unparseable deeply nested JSON String containing escapes" do
      atom = '"synthetic\u002dsecret"'
      body = "#{"[" * 101}#{atom}#{"]" * 101}"

      expect(described_class.body_excerpt(body, redact: ["synthetic-secret"])).to be_nil
    end

    it "keeps plain text without backslashes unchanged" do
      expect(described_class.body_excerpt("Forbidden")).to eq("Forbidden")
    end

    it "redacts current and legacy LangSmith tokens" do
      body = "a lsv2_pt_abc123 b lsv2_sk_def456 c ls__legacy789"

      excerpt = described_class.body_excerpt(body)

      expect(excerpt).to include("[REDACTED]")
      expect(excerpt).not_to include("lsv2_pt_abc123")
      expect(excerpt).not_to include("lsv2_sk_def456")
      expect(excerpt).not_to include("ls__legacy789")
    end

    it "redacts exact secrets passed by the caller" do
      excerpt = described_class.body_excerpt("key api-secret-value here", redact: ["api-secret-value"])

      expect(excerpt).to eq("key [REDACTED] here")
    end

    it "ignores nil and empty secrets" do
      expect(described_class.body_excerpt("body", redact: [nil, ""])).to eq("body")
    end

    it "truncates long bodies with a marker" do
      excerpt = described_class.body_excerpt("x" * 1000)

      expect(excerpt.length).to eq(max + marker.length)
      expect(excerpt).to end_with(marker)
      expect(excerpt).to start_with("x" * max)
    end

    it "redacts before truncating" do
      prefix = "x" * 495
      suffix = "y" * 100
      body = "#{prefix}lsv2_pt_abcdef0123456789#{suffix}"

      excerpt = described_class.body_excerpt(body)

      expect(excerpt).not_to include("lsv2_pt")
      expect(excerpt.length).to eq(max + marker.length)
    end

    it "normalizes an invalid UTF-8 String without raising" do
      excerpt = described_class.body_excerpt("\xff".dup.force_encoding("UTF-8"))

      expect(excerpt).to be_a(String)
      expect(excerpt.encoding).to eq(Encoding::UTF_8)
      expect(excerpt).to be_valid_encoding
    end

    it "normalizes a binary String with high bytes" do
      excerpt = described_class.body_excerpt("\xff\xfe".b)

      expect(excerpt).to be_a(String)
      expect(excerpt.encoding).to eq(Encoding::UTF_8)
      expect(excerpt).to be_valid_encoding
    end

    it "does not mutate a frozen body" do
      body = "frozen \u00fc"

      expect(described_class.body_excerpt(body)).to eq(body)
      expect(body).to be_frozen
    end

    it "does not mutate a frozen String with invalid bytes" do
      body = "\xff".dup.force_encoding("UTF-8").freeze

      expect(described_class.body_excerpt(body)).to be_a(String)
      expect(body).to be_frozen
      expect(body).not_to be_valid_encoding
    end

    it "returns nil when JSON generation and inspect both raise" do
      object = Class.new do
        def to_json(*)
          raise "no json"
        end

        def inspect
          raise "no inspect"
        end
      end.new

      expect(described_class.body_excerpt(object)).to be_nil
    end

    it "redacts an exact key that also matches a LangSmith token pattern" do
      secret = "lsv2_pt_abc.private"

      excerpt = described_class.body_excerpt("token #{secret}", redact: [secret])

      expect(excerpt).to eq("token [REDACTED]")
    end

    it "redacts a secret that JSON escapes in a Hash body" do
      secret = 'ab"cd'

      excerpt = described_class.body_excerpt({ error: secret }, redact: [secret])

      expect(excerpt).to eq('{"error":"[REDACTED]"}')
    end

    it "redacts a secret containing a backslash" do
      secret = 'a\\b"c'

      excerpt = described_class.body_excerpt({ error: secret }, redact: [secret])

      expect(excerpt).to eq('{"error":"[REDACTED]"}')
    end

    it "merges overlapping exact and pattern matches" do
      secret = "lsv2_pt_abc.private"

      excerpt = described_class.body_excerpt("x#{secret}y", redact: [secret])

      expect(excerpt).to eq("x[REDACTED]y")
    end

    it "redacts a short exact key even inside another word" do
      expect(described_class.body_excerpt("latest", redact: ["test"])).to eq("la[REDACTED]")
    end

    it "redacts all overlapping occurrences of a secret" do
      expect(described_class.body_excerpt("ababa", redact: ["aba"])).to eq("[REDACTED]")
    end

    it "redacts a secret with invalid bytes after normalizing it" do
      secret = "custom.secret\xff".b

      excerpt = described_class.body_excerpt("bad custom.secret\xff".b, redact: [secret])

      expect(excerpt).to eq("bad [REDACTED]")
    end

    it "omits unparseable text that contains a backslash" do
      secret = "custom.secret\xff".b
      body = "bad #{secret.inspect[1...-1]}"

      expect(described_class.body_excerpt(body, redact: [secret])).to be_nil
    end
  end

  describe ".redact" do
    it "redacts exact secrets and LangSmith tokens" do
      text = "key secret123 token lsv2_pt_abc"

      expect(described_class.redact(text, redact: ["secret123"]))
        .to eq("key [REDACTED] token [REDACTED]")
    end

    it "truncates long text" do
      result = described_class.redact("x" * 2000)

      expect(result.length).to eq(described_class::MAX_REDACTED_TEXT + described_class::TRUNCATION_MARKER.length)
    end
  end
end
