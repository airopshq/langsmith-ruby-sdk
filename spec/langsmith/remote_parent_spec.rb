# frozen_string_literal: true

require "json"

RSpec.describe Langsmith::RemoteParent do
  # Fixtures generated with the Python SDK (langsmith 0.16.10). Plain methods
  # instead of `let`s: every example group below inherits them.
  def root_id
    "0193b1a2-0000-7000-8000-000000000001"
  end

  def child_id
    "0193b1a2-0000-7000-8000-000000000002"
  end

  def root_dotted_order
    "20261210T120000123456Z#{root_id}"
  end

  def child_dotted_order
    "#{root_dotted_order}.20261210T120001123456Z#{child_id}"
  end

  def python_baggage
    [
      "langsmith-metadata=%7B%22k%22%3A%22v%20w%22%2C%22n%22%3A1%7D",
      "langsmith-project=my%20project/%CE%B1%2B%CE%B2"
    ].join(",")
  end

  def context
    {
      "id" => child_id,
      "trace_id" => root_id,
      "dotted_order" => child_dotted_order,
      "session_name" => "my project/α+β",
      "tenant_id" => "tenant-1",
      "session_id" => "session-1"
    }
  end

  def headers
    {
      "langsmith-trace" => child_dotted_order,
      "baggage" => "langsmith-project=my%20project"
    }
  end

  describe ".from with a context hash" do
    it "builds a parent from string keys" do
      parent = described_class.from(context)

      expect(parent.id).to eq(child_id)
      expect(parent.trace_id).to eq(root_id)
      expect(parent.dotted_order).to eq(child_dotted_order)
      expect(parent.session_name).to eq("my project/α+β")
      expect(parent.tenant_id).to eq("tenant-1")
      expect(parent.session_id).to eq("session-1")
    end

    it "accepts symbol keys" do
      parent = described_class.from(context.transform_keys(&:to_sym))

      expect(parent).to be_a(described_class)
      expect(parent.id).to eq(child_id)
      expect(parent.session_id).to eq("session-1")
    end

    it "derives id and trace_id from dotted_order when absent" do
      parent = described_class.from(context.slice("dotted_order"))

      expect(parent.id).to eq(child_id)
      expect(parent.trace_id).to eq(root_id)
      expect(parent.session_name).to be_nil
      expect(parent.tenant_id).to be_nil
      expect(parent.session_id).to be_nil
    end

    it "strips whitespace around dotted_order" do
      parent = described_class.from("dotted_order" => "  #{child_dotted_order}\n")

      expect(parent.dotted_order).to eq(child_dotted_order)
    end

    it "ignores unknown keys" do
      parent = described_class.from(context.merge("some_future_key" => "value"))

      expect(parent.id).to eq(child_id)
    end

    it "accepts upper-case UUIDs in id and trace_id" do
      parent = described_class.from(context.merge("id" => child_id.upcase, "trace_id" => root_id.upcase))

      expect(parent.id).to eq(child_id)
      expect(parent.trace_id).to eq(root_id)
    end

    it "treats empty session fields as nil" do
      parent = described_class.from(context.merge("session_name" => "", "tenant_id" => "", "session_id" => ""))

      expect(parent.session_name).to be_nil
      expect(parent.tenant_id).to be_nil
      expect(parent.session_id).to be_nil
    end

    it "requires a String dotted_order" do
      expect { described_class.from("id" => child_id) }.to raise_error(ArgumentError, /dotted_order/)
      expect { described_class.from("dotted_order" => 123) }.to raise_error(ArgumentError, /dotted_order/)
    end

    it "rejects a malformed dotted_order" do
      expect do
        described_class.from("dotted_order" => "not-a-dotted-order")
      end.to raise_error(ArgumentError, /dotted_order/)
    end

    it "rejects an id that does not match the last segment" do
      expect { described_class.from(context.merge("id" => root_id)) }.to raise_error(ArgumentError, /id/)
    end

    it "rejects a trace_id that does not match the first segment" do
      expect { described_class.from(context.merge("trace_id" => child_id)) }.to raise_error(ArgumentError, /trace_id/)
    end

    it "rejects non-String session fields" do
      expect { described_class.from(context.merge("tenant_id" => 42)) }.to raise_error(ArgumentError, /tenant_id/)
    end

    it "rejects session fields that cannot be represented as UTF-8" do
      expect do
        described_class.from(context.merge("tenant_id" => "\xFF".b))
      end.to raise_error(ArgumentError, /tenant_id/)
      expect do
        described_class.from(context.merge("session_name" => String.new("a\xFF").force_encoding(Encoding::UTF_8)))
      end.to raise_error(ArgumentError, /session_name/)
    end

    it "transcodes non-UTF-8 session fields to UTF-8" do
      parent = described_class.from(
        context.merge("session_name" => String.new("caf\xE9").force_encoding(Encoding::ISO_8859_1))
      )

      expect(parent.session_name).to eq("café")
      expect(parent.session_name.encoding).to eq(Encoding::UTF_8)
      expect(JSON.parse(JSON.generate(parent.to_context))).to eq(parent.to_context)
    end

    it "relabels a binary String that is valid UTF-8" do
      parent = described_class.from(context.merge("session_name" => "café".b))

      expect(parent.session_name).to eq("café")
      expect(parent.session_name.encoding).to eq(Encoding::UTF_8)
    end

    it "rejects a declared text encoding that cannot be transcoded" do
      expect do
        described_class.from(context.merge("tenant_id" => String.new("A").force_encoding(Encoding::UTF_16LE)))
      end.to raise_error(ArgumentError, /tenant_id/)
    end

    it "ignores odd keys when detecting the context form" do
      expect do
        described_class.from(String.new("\xFF").force_encoding(Encoding::UTF_8) => 1, "id" => child_id)
      end.to raise_error(ArgumentError, /dotted_order/)
      expect do
        described_class.from(42 => 1, id: child_id)
      end.to raise_error(ArgumentError, /dotted_order/)
    end
  end

  describe ".from with unusable input" do
    it "returns nil for nil, an empty hash or unrelated keys" do
      expect(described_class.from(nil)).to be_nil
      expect(described_class.from({})).to be_nil
      expect(described_class.from("unrelated" => "value")).to be_nil
    end

    it "raises for a serialized JSON string and tells the caller to parse it" do
      expect { described_class.from(JSON.generate(context)) }.to raise_error(ArgumentError, /parse the JSON/)
    end

    it "raises for other non-Hash values" do
      [1, [], :symbol].each do |value|
        expect { described_class.from(value) }.to raise_error(ArgumentError, /Hash/)
      end
    end

    it "raises for a Run" do
      expect { described_class.from(Langsmith::Run.new(name: "run")) }.to raise_error(ArgumentError, /Hash/)
    end
  end

  describe ".from with headers" do
    let(:python_headers) do
      {
        "langsmith-trace" => child_dotted_order,
        "baggage" => python_baggage
      }
    end

    it "parses the Python SDK child headers fixture" do
      parent = described_class.from(python_headers)

      expect(parent.id).to eq(child_id)
      expect(parent.trace_id).to eq(root_id)
      expect(parent.dotted_order).to eq(child_dotted_order)
      expect(parent.session_name).to eq("my project/α+β")
      expect(parent.tenant_id).to be_nil
      expect(parent.session_id).to be_nil
    end

    it "matches header names case-insensitively" do
      parent = described_class.from("Langsmith-Trace" => child_dotted_order, "Baggage" => "langsmith-project=p")

      expect(parent.id).to eq(child_id)
      expect(parent.session_name).to eq("p")
    end

    it "accepts Rack env keys" do
      parent = described_class.from(
        "HTTP_LANGSMITH_TRACE" => child_dotted_order,
        "HTTP_BAGGAGE" => "langsmith-project=my%20project"
      )

      expect(parent.id).to eq(child_id)
      expect(parent.session_name).to eq("my project")
    end

    it "accepts symbol keys" do
      parent = described_class.from(langsmith_trace: child_dotted_order, baggage: "langsmith-project=p")

      expect(parent.id).to eq(child_id)
      expect(parent.session_name).to eq("p")
    end

    it "returns nil when the trace header is missing" do
      expect(described_class.from("baggage" => "langsmith-project=p")).to be_nil
    end

    it "returns nil silently for a blank trace header" do
      expect { expect(described_class.from("langsmith-trace" => "  ")).to be_nil }.not_to output.to_stderr
      expect { expect(described_class.from("langsmith-trace" => nil)).to be_nil }.not_to output.to_stderr
    end

    it "warns instead of raising for a trace header with invalid bytes" do
      raw = "#{child_dotted_order}\xFF".force_encoding(Encoding::UTF_8)
      parent = :not_set

      expect { parent = described_class.from("langsmith-trace" => raw) }.to output(/Ignoring invalid/).to_stderr

      expect(parent).to be_nil
    end

    it "warns instead of raising for a non-String trace header" do
      parent = :not_set

      expect do
        parent = described_class.from("langsmith-trace" => [child_dotted_order])
      end.to output(/Ignoring invalid/).to_stderr

      expect(parent).to be_nil
    end

    it "ignores a baggage header with invalid bytes" do
      baggage = String.new("langsmith-project=ok\xFF").force_encoding(Encoding::UTF_8)
      parent = described_class.from("langsmith-trace" => child_dotted_order, "baggage" => baggage)

      expect(parent.session_name).to be_nil
    end

    it "warns one line without echoing the value for a malformed trace header" do
      parent = :not_set

      expect do
        parent = described_class.from("langsmith-trace" => "secret-garbage")
      end.to output("[Langsmith] Ignoring invalid langsmith-trace header\n").to_stderr

      expect(parent).to be_nil
    end

    it "ignores malformed baggage items" do
      parent = described_class.from("langsmith-trace" => child_dotted_order,
                                    "baggage" => "nonsense,langsmith-project=%E0%A4%A,other=x")

      expect(parent.id).to eq(child_id)
      expect(parent.session_name).to be_nil
    end

    it "treats an empty project baggage item as absent" do
      parent = described_class.from("langsmith-trace" => child_dotted_order, "baggage" => "langsmith-project=")

      expect(parent.session_name).to be_nil
    end

    it "treats a whitespace-only project baggage item as absent" do
      parent = described_class.from("langsmith-trace" => child_dotted_order, "baggage" => "langsmith-project=%20")

      expect(parent.session_name).to be_nil
    end

    it "ignores unrelated keys with invalid bytes or odd types" do
      bad_key = String.new("\xFF").force_encoding(Encoding::UTF_8)
      parent = described_class.from(bad_key => "junk", 42 => "junk", "langsmith-trace" => child_dotted_order,
                                    "baggage" => "langsmith-project=p")

      expect(parent.id).to eq(child_id)
      expect(parent.session_name).to eq("p")
    end

    it "ignores invalid UTF-8 percent sequences in the project" do
      parent = described_class.from("langsmith-trace" => child_dotted_order, "baggage" => "langsmith-project=%FF")

      expect(parent.session_name).to be_nil
    end

    it "ignores baggage items without a value" do
      parent = described_class.from("langsmith-trace" => child_dotted_order, "baggage" => "langsmith-project")

      expect(parent.session_name).to be_nil
    end

    it "keeps an equals sign inside the project name" do
      parent = described_class.from("langsmith-trace" => child_dotted_order, "baggage" => "langsmith-project=a=b")

      expect(parent.session_name).to eq("a=b")
    end
  end

  describe "#to_context" do
    it "returns a JSON-safe hash with String keys" do
      context_hash = described_class.from(context).to_context

      expect(context_hash).to eq(context)
      expect(JSON.parse(JSON.generate(context_hash))).to eq(context_hash)
    end

    it "omits nil fields" do
      parent = described_class.from(headers)

      expect(parent.to_context).to eq(
        "id" => child_id,
        "trace_id" => root_id,
        "dotted_order" => child_dotted_order,
        "session_name" => "my project"
      )
    end
  end

  describe "#to_headers" do
    it "returns the trace header and project-only baggage" do
      parent = described_class.from(context)

      expect(parent.to_headers).to eq(
        "langsmith-trace" => child_dotted_order,
        "baggage" => "langsmith-project=my%20project/%CE%B1%2B%CE%B2"
      )
    end

    it "percent-encodes like Python urllib.parse.quote with safe='/'" do
      parent = described_class.from(context.merge("session_name" => "a b/c,d=e+f&g(h)i*j~k_l.m-n"))

      expect(parent.to_headers["baggage"]).to eq(
        "langsmith-project=a%20b/c%2Cd%3De%2Bf%26g%28h%29i%2Aj~k_l.m-n"
      )
    end

    it "encodes multi-byte UTF-8 as upper-case byte escapes" do
      parent = described_class.from(context.merge("session_name" => "α+β"))

      expect(parent.to_headers["baggage"]).to eq("langsmith-project=%CE%B1%2B%CE%B2")
    end

    it "leaves baggage empty when session_name is nil" do
      parent = described_class.from("dotted_order" => child_dotted_order)

      expect(parent.to_headers["baggage"]).to eq("")
    end

    it "round-trips a parent through its headers" do
      original = described_class.from(context)
      reparsed = described_class.from(original.to_headers)

      expect(reparsed.id).to eq(original.id)
      expect(reparsed.dotted_order).to eq(original.dotted_order)
      expect(reparsed.session_name).to eq(original.session_name)
      expect(reparsed.tenant_id).to be_nil
    end
  end

  describe "immutability" do
    it "is frozen and exposes no setters" do
      parent = described_class.from(context)

      expect(parent).to be_frozen
      expect(parent).not_to respond_to(:id=)
      expect(parent).not_to respond_to(:dotted_order=)
    end

    it "copies strings so mutating the input hash cannot change it" do
      id = String.new(child_id)
      session_name = String.new("my project/α+β")
      parent = described_class.from(context.merge("id" => id, "session_name" => session_name))

      id << "-changed"
      session_name << "-changed"

      expect(parent.id).to eq(child_id)
      expect(parent.session_name).to eq("my project/α+β")
    end

    it "freezes its fields so mutating them cannot change it" do
      parent = described_class.from(context)

      expect { parent.id << "-changed" }.to raise_error(FrozenError)
      expect { parent.to_context["session_name"] << "-changed" }.to raise_error(FrozenError)
      expect(parent.session_name).to eq("my project/α+β")
    end

    it "keeps the encoding helpers private" do
      expect(described_class).not_to respond_to(:baggage_for)
      expect(described_class).not_to respond_to(:percent_encode)
      expect(described_class).not_to respond_to(:percent_decode)
    end
  end
end
