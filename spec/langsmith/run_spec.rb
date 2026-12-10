# frozen_string_literal: true

RSpec.describe Langsmith::Run do
  describe "#initialize" do
    it "creates a run with required attributes" do
      run = described_class.new(name: "test_run")

      expect(run.name).to eq("test_run")
      expect(run.run_type).to eq("chain")
      expect(run.id).to match(/^[0-9a-f-]{36}$/)
      expect(run.start_time).to be_a(Time)
    end

    it "accepts optional attributes" do
      run = described_class.new(
        name: "test_run",
        run_type: "llm",
        inputs: { prompt: "hello" },
        metadata: { user_id: "123" },
        tags: ["test"]
      )

      expect(run.run_type).to eq("llm")
      expect(run.inputs).to eq({ prompt: "hello" })
      expect(run.metadata).to eq({ user_id: "123" })
      expect(run.tags).to eq(["test"])
    end

    it "defaults reference_example_id to nil" do
      run = described_class.new(name: "test_run")

      expect(run.reference_example_id).to be_nil
    end

    it "defaults session_id to nil" do
      run = described_class.new(name: "test_run")

      expect(run.session_id).to be_nil
    end

    it "accepts reference_example_id" do
      run = described_class.new(name: "test_run", reference_example_id: "example-uuid-123")

      expect(run.reference_example_id).to eq("example-uuid-123")
    end

    it "accepts session_id" do
      run = described_class.new(name: "test_run", session_id: "session-uuid-456")

      expect(run.session_id).to eq("session-uuid-456")
    end

    it "validates run_type" do
      expect do
        described_class.new(name: "test", run_type: "invalid")
      end.to raise_error(ArgumentError, /Invalid run_type/)
    end

    it "lists every valid run type, including embedding, in the error message" do
      expect { described_class.new(name: "test", run_type: "invalid") }.to raise_error(ArgumentError) do |error|
        listed = error.message.split("Must be one of: ").last.split(", ")
        expect(listed).to match_array(%w[chain llm tool retriever embedding prompt parser])
      end
    end

    it "accepts all valid run types" do
      %w[chain llm tool retriever embedding prompt parser].each do |run_type|
        run = described_class.new(name: "test", run_type: run_type)
        expect(run.run_type).to eq(run_type)
      end
    end

    it "supports the embedding run type" do
      run = described_class.new(name: "embed_text", run_type: "embedding")

      expect(run.run_type).to eq("embedding")
      expect(run.to_h[:run_type]).to eq("embedding")
    end

    it "exposes exactly the LangSmith API RunTypeEnum as VALID_RUN_TYPES" do
      # Mirrors RunTypeEnum in https://api.smith.langchain.com/openapi.json
      expect(described_class::VALID_RUN_TYPES).to match_array(
        %w[chain llm tool retriever embedding prompt parser]
      )
    end
  end

  describe "#finish" do
    let(:run) { described_class.new(name: "test_run") }

    it "sets end_time" do
      expect(run.end_time).to be_nil

      run.finish

      expect(run.end_time).to be_a(Time)
      expect(run.finished?).to be true
    end

    it "sets outputs" do
      run.finish(outputs: { result: "success" })

      expect(run.outputs).to eq({ result: "success" })
    end

    it "formats exception errors" do
      error = StandardError.new("Something went wrong")
      error.set_backtrace(%w[line1 line2])

      run.finish(error: error)

      expect(run.error).to include("StandardError: Something went wrong")
      expect(run.error).to include("line1")
    end

    it "formats string errors" do
      run.finish(error: "Custom error message")

      expect(run.error).to eq("Custom error message")
    end
  end

  describe "#add_metadata" do
    let(:run) { described_class.new(name: "test_run", metadata: { existing: "value" }) }

    it "merges new metadata" do
      run.add_metadata(new_key: "new_value")

      expect(run.metadata).to eq({ existing: "value", new_key: "new_value" })
    end

    it "returns nil to prevent circular references" do
      expect(run.add_metadata(key: "value")).to be_nil
    end
  end

  describe "#add_tags" do
    let(:run) { described_class.new(name: "test_run", tags: ["existing"]) }

    it "adds new tags" do
      run.add_tags("new_tag", "another_tag")

      expect(run.tags).to eq(%w[existing new_tag another_tag])
    end

    it "accepts array of tags" do
      run.add_tags(%w[tag1 tag2])

      expect(run.tags).to eq(%w[existing tag1 tag2])
    end
  end

  describe "#set_token_usage" do
    let(:run) { described_class.new(name: "test_run") }

    it "sets token usage in extra.metadata.usage_metadata" do
      run.set_token_usage(input_tokens: 10, output_tokens: 20)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_tokens]).to eq(10)
      expect(usage[:output_tokens]).to eq(20)
      expect(usage[:total_tokens]).to eq(30)
    end

    it "allows explicit total_tokens" do
      run.set_token_usage(input_tokens: 10, output_tokens: 20, total_tokens: 35)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:total_tokens]).to eq(35)
    end

    it "includes tokens in extra field in to_h" do
      run.set_token_usage(input_tokens: 100, output_tokens: 50)

      hash = run.to_h
      expect(hash[:extra][:metadata][:usage_metadata][:input_tokens]).to eq(100)
      expect(hash[:extra][:metadata][:usage_metadata][:output_tokens]).to eq(50)
      expect(hash[:extra][:metadata][:usage_metadata][:total_tokens]).to eq(150)
    end

    it "returns nil to prevent circular reference" do
      result = run.set_token_usage(input_tokens: 10, output_tokens: 20)
      expect(result).to be_nil
    end

    it "accepts token details and costs" do
      run.set_token_usage(
        input_tokens: 100, output_tokens: 20, total_cost: 0.001,
        input_token_details: { cache_read: 50 }, output_token_details: { reasoning: 5 }
      )

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_token_details]).to eq({ cache_read: 50 })
      expect(usage[:output_token_details]).to eq({ reasoning: 5 })
      expect(usage[:total_cost]).to eq(0.001)
    end

    it "stores token counts, a total override and token details" do
      run.set_token_usage(
        input_tokens: 10, output_tokens: 2, total_tokens: 99,
        input_token_details: { audio: 1, cache_creation: 2, cache_read: 3 },
        output_token_details: { audio: 4, reasoning: 5 }
      )

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:total_tokens]).to eq(99)
      expect(usage[:input_token_details]).to eq({ audio: 1, cache_creation: 2, cache_read: 3 })
      expect(usage[:output_token_details]).to eq({ audio: 4, reasoning: 5 })
    end

    it "stores cost totals and cost details" do
      run.set_token_usage(
        input_cost: 0.1, output_cost: 0.2, total_cost: 0.3,
        input_cost_details: { audio: 0.01, cache_creation: 0.02, cache_read: 0.03 },
        output_cost_details: { audio: 0.04, reasoning: 0.05 }
      )

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect([usage[:input_cost], usage[:output_cost], usage[:total_cost]]).to eq([0.1, 0.2, 0.3])
      expect(usage[:input_cost_details]).to eq({ audio: 0.01, cache_creation: 0.02, cache_read: 0.03 })
      expect(usage[:output_cost_details]).to eq({ audio: 0.04, reasoning: 0.05 })
    end

    it "merges details key by key and replaces scalars across calls" do
      run.set_token_usage(input_tokens: 10, output_tokens: 5, input_token_details: { cache_read: 3, audio: 1 })
      run.set_token_usage(input_tokens: 20, input_token_details: { cache_read: 7, cache_creation: 2 })

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_tokens]).to eq(20)
      expect(usage[:total_tokens]).to eq(25)
      expect(usage[:input_token_details]).to eq({ cache_read: 7, audio: 1, cache_creation: 2 })
    end

    it "merges into a string-keyed usage_metadata written directly" do
      run.extra[:metadata] = {
        usage_metadata: { "input_tokens" => 40, "input_token_details" => { "cache_read" => 5 } }
      }
      run.set_token_usage(output_tokens: 10, input_token_details: { cache_creation: 2 })

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_tokens]).to eq(40)
      expect(usage[:output_tokens]).to eq(10)
      expect(usage[:total_tokens]).to eq(50)
      expect(usage[:input_token_details]).to eq({ cache_read: 5, cache_creation: 2 })
      expect(usage.keys).to all(be_a(Symbol))
    end

    it "leaves existing values alone when a keyword is nil" do
      run.set_token_usage(input_tokens: 10, output_tokens: 5, total_cost: 0.5)
      run.set_token_usage(input_tokens: nil, total_cost: 0.2)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_tokens]).to eq(10)
      expect(usage[:output_tokens]).to eq(5)
      expect(usage[:total_tokens]).to eq(15)
      expect(usage[:total_cost]).to eq(0.2)
    end

    it "drops nil entries inside detail hashes without removing stored ones" do
      run.set_token_usage(input_token_details: { cache_read: 5, audio: 1 })
      run.set_token_usage(input_token_details: { cache_read: nil, cache_creation: 2 })

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_token_details]).to eq({ cache_read: 5, audio: 1, cache_creation: 2 })
    end

    it "does not write a detail hash that is empty after dropping nils" do
      run.set_token_usage(input_tokens: 5, input_token_details: { cache_read: 2 })
      run.set_token_usage(input_token_details: { cache_read: nil })

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_token_details]).to eq({ cache_read: 2 })
    end

    it "omits pre-existing detail hashes that normalize to empty" do
      run.extra[:metadata] = { usage_metadata: { input_token_details: { audio: nil } } }
      run.set_token_usage(input_cost: 0.1)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage).to eq({ input_cost: 0.1 })
    end

    it "stores nothing for a no-argument call on a fresh run" do
      expect(run.set_token_usage).to be_nil
      expect(run.extra).to eq({})
    end

    it "does not create usage_metadata for an empty detail hash" do
      run.set_token_usage(input_cost_details: {})
      expect(run.extra).to eq({})
    end

    it "recomputes total from merged input and output across calls" do
      run.set_token_usage(input_tokens: 10)
      run.set_token_usage(output_tokens: 5)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_tokens]).to eq(10)
      expect(usage[:total_tokens]).to eq(15)
    end

    it "treats a missing side as zero when computing total" do
      run.set_token_usage(input_tokens: 10)

      expect(run.extra.dig(:metadata, :usage_metadata)).to eq({ input_tokens: 10, total_tokens: 10 })
    end

    it "keeps the stored total when only costs are given" do
      run.set_token_usage(input_tokens: 10, output_tokens: 5, total_tokens: 99)
      run.set_token_usage(total_cost: 0.3)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:total_tokens]).to eq(99)
      expect(usage[:total_cost]).to eq(0.3)
    end

    it "stores an explicit total_tokens without input or output" do
      run.set_token_usage(total_tokens: 42)

      expect(run.extra.dig(:metadata, :usage_metadata)).to eq({ total_tokens: 42 })
    end

    it "does not write total_tokens when no token counts are known" do
      run.set_token_usage(total_cost: 0.1)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage).not_to have_key(:total_tokens)
      expect(usage[:total_cost]).to eq(0.1)
    end

    it "passes costs through without deriving total_cost" do
      run.set_token_usage(input_cost: 0.1, output_cost: 0.2)

      usage = run.extra.dig(:metadata, :usage_metadata)
      expect(usage).not_to have_key(:total_cost)
      expect(usage[:input_cost]).to eq(0.1)
    end

    it "raises ArgumentError for non-Hash detail values" do
      detail_params = %i[input_token_details output_token_details input_cost_details output_cost_details]

      detail_params.each do |param|
        expect { run.set_token_usage(**{ param => "nope" }) }
          .to raise_error(ArgumentError, /#{param}/)
      end
    end

    it "still rejects unknown keywords" do
      expect { run.set_token_usage(prompt_tokens: 5) }.to raise_error(ArgumentError, /unknown keyword/)
    end

    it "does not mutate or alias caller-supplied detail hashes" do
      details = { cache_read: 3 }
      run.set_token_usage(input_token_details: details)
      details[:cache_read] = 999
      details[:audio] = 1

      stored = run.extra.dig(:metadata, :usage_metadata, :input_token_details)
      expect(stored).to eq({ cache_read: 3 })
      expect(stored).not_to be(details)
    end

    it "deep copies nested values from caller-supplied detail hashes" do
      details = { x: { a: 1 } }
      run.set_token_usage(input_cost_details: details)
      details[:x][:a] = 99

      stored = run.extra.dig(:metadata, :usage_metadata, :input_cost_details)
      expect(stored[:x][:a]).to eq(1)
    end

    it "deep copies mutable string leaves from caller-supplied details" do
      name = +"cache_read"
      run.set_token_usage(input_token_details: { x: [name] })
      name.replace("after")

      stored = run.extra.dig(:metadata, :usage_metadata, :input_token_details)
      expect(stored[:x].first).to eq("cache_read")
    end

    it "deep copies a retained non-Hash detail value" do
      original = [{ audio: 1 }]
      run.extra[:metadata] = { usage_metadata: { input_token_details: original } }
      run.set_token_usage(total_cost: 0.2)

      original.first[:audio] = 99
      stored = run.extra.dig(:metadata, :usage_metadata, :input_token_details)
      expect(stored.first[:audio]).to eq(1)
    end

    it "does not share nested values with a previously stored hash" do
      run.set_token_usage(input_cost_details: { x: { a: 1 } })
      previous = run.extra.dig(:metadata, :usage_metadata, :input_cost_details)
      run.set_token_usage(total_cost: 0.2)

      current = run.extra.dig(:metadata, :usage_metadata, :input_cost_details)
      previous[:x][:a] = 99
      expect(current[:x][:a]).to eq(1)
    end

    it "fills in a missing total from directly written token counts" do
      run.extra[:metadata] = { usage_metadata: { input_tokens: 7 } }
      run.set_token_usage(input_cost: 0.1)

      expect(run.extra.dig(:metadata, :usage_metadata)[:total_tokens]).to eq(7)
    end

    it "serializes details and costs in to_h" do
      run.set_token_usage(input_tokens: 10, input_token_details: { cache_read: 5 }, total_cost: 0.1)

      usage = run.to_h.dig(:extra, :metadata, :usage_metadata)
      expect(usage[:input_token_details]).to eq({ cache_read: 5 })
      expect(usage[:total_cost]).to eq(0.1)
    end
  end

  describe "#set_model" do
    let(:run) { described_class.new(name: "test_run") }

    it "sets model info in extra.metadata" do
      run.set_model(model: "gpt-4o-mini", provider: "openai")

      expect(run.extra.dig(:metadata, :ls_model_name)).to eq("gpt-4o-mini")
      expect(run.extra.dig(:metadata, :ls_provider)).to eq("openai")
    end

    it "sets model without provider" do
      run.set_model(model: "claude-3-sonnet")

      expect(run.extra.dig(:metadata, :ls_model_name)).to eq("claude-3-sonnet")
      expect(run.extra.dig(:metadata, :ls_provider)).to be_nil
    end

    it "returns nil to prevent circular reference" do
      result = run.set_model(model: "gpt-4o-mini")
      expect(result).to be_nil
    end
  end

  describe "#set_streaming_metrics" do
    let(:run) { described_class.new(name: "test_run") }

    it "sets streaming metrics in extra.metadata.streaming_metrics" do
      run.set_streaming_metrics(
        time_to_first_token: 0.235,
        chunk_count: 42,
        tokens_per_second: 85.5
      )

      metrics = run.extra.dig(:metadata, :streaming_metrics)
      expect(metrics[:time_to_first_token_s]).to eq(0.235)
      expect(metrics[:chunk_count]).to eq(42)
      expect(metrics[:tokens_per_second]).to eq(85.5)
    end

    it "accepts partial metrics" do
      run.set_streaming_metrics(time_to_first_token: 0.5)

      metrics = run.extra.dig(:metadata, :streaming_metrics)
      expect(metrics[:time_to_first_token_s]).to eq(0.5)
      expect(metrics[:chunk_count]).to be_nil
    end

    it "returns nil to prevent circular reference" do
      result = run.set_streaming_metrics(time_to_first_token: 0.1)
      expect(result).to be_nil
    end
  end

  describe "#duration_ms" do
    let(:run) { described_class.new(name: "test_run") }

    it "returns nil when not finished" do
      expect(run.duration_ms).to be_nil
    end

    it "returns duration in milliseconds when finished" do
      run.finish

      expect(run.duration_ms).to be_a(Float)
      expect(run.duration_ms).to be >= 0
    end
  end

  describe "#to_h" do
    let(:run) do
      described_class.new(
        name: "test_run",
        run_type: "llm",
        inputs: { prompt: "hello" },
        metadata: { user_id: "123" }
      )
    end

    it "returns a hash suitable for JSON serialization" do
      hash = run.to_h

      expect(hash[:id]).to eq(run.id)
      expect(hash[:name]).to eq("test_run")
      expect(hash[:run_type]).to eq("llm")
      expect(hash[:inputs]).to eq({ prompt: "hello" })
      expect(hash[:metadata]).to eq({ user_id: "123" })
      expect(hash[:start_time]).to match(/^\d{4}-\d{2}-\d{2}T/)
    end

    it "excludes nil values" do
      hash = run.to_h

      expect(hash).not_to have_key(:outputs)
      expect(hash).not_to have_key(:error)
      expect(hash).not_to have_key(:end_time)
    end

    it "excludes empty collections" do
      simple_run = described_class.new(name: "simple")
      hash = simple_run.to_h

      expect(hash).not_to have_key(:extra)
      expect(hash).not_to have_key(:events)
      expect(hash).not_to have_key(:tags)
    end

    it "mirrors user-supplied metadata into extra.metadata so the LangSmith UI sees it" do
      hash = run.to_h

      expect(hash[:extra][:metadata]).to include(user_id: "123")
    end

    it "mirrors metadata added via add_metadata into extra.metadata" do
      run.add_metadata(session_label: "checkout-flow")

      hash = run.to_h

      expect(hash[:extra][:metadata]).to include(user_id: "123", session_label: "checkout-flow")
    end

    it "preserves setter-written extra.metadata keys when also mirroring user metadata" do
      run.set_model(model: "gpt-4o-mini", provider: "openai")

      hash = run.to_h

      expect(hash[:extra][:metadata]).to include(
        user_id: "123",
        ls_model_name: "gpt-4o-mini",
        ls_provider: "openai"
      )
    end

    it "lets setter-written keys win over user metadata on conflict" do
      conflicting_run = described_class.new(name: "conflict_run", metadata: { ls_model_name: "user-claim" })
      conflicting_run.set_model(model: "gpt-4o-mini", provider: "openai")

      hash = conflicting_run.to_h

      expect(hash[:extra][:metadata][:ls_model_name]).to eq("gpt-4o-mini")
    end

    it "still emits the top-level metadata key for backwards compatibility" do
      hash = run.to_h

      expect(hash[:metadata]).to eq({ user_id: "123" })
    end

    it "does not mutate @extra when serialized" do
      run.to_h
      run.to_h

      expect(run.extra).to eq({})
    end

    it "includes reference_example_id when set" do
      run = described_class.new(name: "test_run", reference_example_id: "example-uuid-123")
      hash = run.to_h

      expect(hash[:reference_example_id]).to eq("example-uuid-123")
    end

    it "excludes reference_example_id when nil" do
      run = described_class.new(name: "test_run")
      hash = run.to_h

      expect(hash).not_to have_key(:reference_example_id)
    end

    it "includes session_id when set" do
      run = described_class.new(name: "test_run", session_id: "session-uuid-456")
      hash = run.to_h

      expect(hash[:session_id]).to eq("session-uuid-456")
    end

    it "excludes session_id when nil" do
      run = described_class.new(name: "test_run")
      hash = run.to_h

      expect(hash).not_to have_key(:session_id)
    end
  end

  describe "#to_context" do
    it "returns the identifiers needed to continue the trace" do
      run = described_class.new(name: "test_run")
      context = run.to_context

      expect(context["id"]).to eq(run.id)
      expect(context["trace_id"]).to eq(run.id)
      expect(context["dotted_order"]).to eq(run.dotted_order)
      expect(context["session_name"]).to eq(Langsmith.configuration.project)
      expect(context.keys).to all(be_a(String))
    end

    it "omits nil values and survives a JSON round trip" do
      Langsmith.configuration.tenant_id = nil
      context = described_class.new(name: "test_run").to_context

      expect(context).not_to have_key("tenant_id")
      expect(context).not_to have_key("session_id")
      expect(JSON.parse(JSON.generate(context))).to eq(context)
    end

    it "includes tenant_id from configuration" do
      Langsmith.configure { |config| config.tenant_id = "tenant-1" }

      expect(described_class.new(name: "test_run").to_context["tenant_id"]).to eq("tenant-1")
    end

    it "includes session_id when set" do
      run = described_class.new(name: "test_run", session_id: "session-1")

      expect(run.to_context["session_id"]).to eq("session-1")
    end

    it "transcodes a non-UTF-8 session_name so the context survives JSON" do
      Langsmith.configure { |config| config.project = String.new("caf\xE9").force_encoding(Encoding::ISO_8859_1) }
      context = described_class.new(name: "test_run").to_context

      expect(context["session_name"]).to eq("café")
      expect(context["session_name"].encoding).to eq(Encoding::UTF_8)
      expect(JSON.parse(JSON.generate(context))).to eq(context)
    end

    it "raises for a tenant_id that cannot be represented as UTF-8" do
      Langsmith.configure { |config| config.tenant_id = "\xFF".b }

      expect { described_class.new(name: "test_run").to_context }.to raise_error(ArgumentError, /tenant_id/)
    end

    it "raises for a session_name that is not valid UTF-8" do
      Langsmith.configure { |config| config.project = String.new("a\xFF").force_encoding(Encoding::UTF_8) }

      expect { described_class.new(name: "test_run").to_context }.to raise_error(ArgumentError, /session_name/)
    end
  end

  describe "#to_headers" do
    # Pin the project so baggage assertions do not depend on LANGSMITH_PROJECT.
    before { Langsmith.configuration.project = "default" }

    it "returns the distributed tracing headers" do
      run = described_class.new(name: "test_run")
      headers = run.to_headers

      expect(headers["langsmith-trace"]).to eq(run.dotted_order)
      expect(headers["baggage"]).to eq("langsmith-project=#{Langsmith.configuration.project}")
    end

    it "matches the Python SDK baggage format byte for byte" do
      Langsmith.configure { |config| config.project = "my project/α+β" }
      run = described_class.new(name: "test_run", metadata: { "k" => "v w", "n" => 1 }, tags: ["a b", "c,d"])

      expect(run.to_headers["baggage"]).to eq(
        "langsmith-metadata=%7B%22k%22%3A%22v%20w%22%2C%22n%22%3A1%7D," \
        "langsmith-tags=a%20b%2Cc%2Cd,langsmith-project=my%20project/%CE%B1%2B%CE%B2"
      )
    end

    it "omits metadata and tags when they are empty" do
      run = described_class.new(name: "test_run")

      expect(run.to_headers["baggage"]).to eq("langsmith-project=default")
    end

    it "transcodes a non-UTF-8 project before percent-encoding it" do
      Langsmith.configure { |config| config.project = String.new("caf\xE9").force_encoding(Encoding::ISO_8859_1) }
      run = described_class.new(name: "test_run")

      expect(run.to_headers["baggage"]).to eq("langsmith-project=caf%C3%A9")
    end

    it "never raises for a project with invalid bytes" do
      Langsmith.configure { |config| config.project = "a\xFF".b }
      run = described_class.new(name: "test_run")

      expect(run.to_headers["baggage"]).to start_with("langsmith-project=a")
    end

    it "includes tags before the project" do
      run = described_class.new(name: "test_run", tags: %w[b a])

      expect(run.to_headers["baggage"]).to eq("langsmith-tags=b%2Ca,langsmith-project=default")
    end

    it "scrubs invalid bytes in tags" do
      run = described_class.new(name: "test_run", tags: [String.new("a\xFF").force_encoding(Encoding::UTF_8)])

      expect(run.to_headers["baggage"]).to eq("langsmith-tags=a%EF%BF%BD,langsmith-project=default")
    end

    it "joins tags in incompatible encodings" do
      tags = [
        String.new("caf\xE9").force_encoding(Encoding::ISO_8859_1),
        "café"
      ]

      expect(described_class.new(name: "test_run", tags: tags).to_headers["baggage"])
        .to eq("langsmith-tags=caf%C3%A9%2Ccaf%C3%A9,langsmith-project=default")
    end

    it "omits metadata that cannot be serialized" do
      run = described_class.new(name: "test_run", metadata: { "k" => "\xFF".b }, tags: ["t"])

      expect(run.to_headers["baggage"]).to eq("langsmith-tags=t,langsmith-project=default")
    end

    it "round-trips through Langsmith.with_parent" do
      run = described_class.new(name: "test_run", metadata: { k: "v" }, tags: ["t"])
      child = nil

      Langsmith.with_parent(run.to_headers) { child = Langsmith::RunTree.new(name: "child").run }

      expect(child.parent_run_id).to eq(run.id)
      expect(child.trace_id).to eq(run.trace_id)
      expect(child.session_name).to eq(run.session_name)
      expect(child.dotted_order).to start_with("#{run.dotted_order}.")
    end
  end

  describe "#to_update_h" do
    it "excludes reference_example_id" do
      run = described_class.new(name: "test_run", reference_example_id: "example-uuid-123")
      run.finish(outputs: { result: "done" })
      hash = run.to_update_h

      expect(hash).not_to have_key(:reference_example_id)
    end

    it "excludes session_id" do
      run = described_class.new(name: "test_run", session_id: "session-uuid-456")
      run.finish(outputs: { result: "done" })
      hash = run.to_update_h

      expect(hash).not_to have_key(:session_id)
    end

    it "mirrors user-supplied metadata into extra.metadata" do
      run = described_class.new(name: "test_run", metadata: { user_id: "123" })
      run.set_model(model: "gpt-4o-mini", provider: "openai")
      run.finish(outputs: { result: "done" })

      hash = run.to_update_h

      expect(hash[:extra][:metadata]).to include(
        user_id: "123",
        ls_model_name: "gpt-4o-mini",
        ls_provider: "openai"
      )
      expect(hash[:metadata]).to eq({ user_id: "123" })
    end
  end
end
