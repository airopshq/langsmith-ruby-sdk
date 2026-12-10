# frozen_string_literal: true

RSpec.describe Langsmith do
  before do
    # NOTE: reset_configuration! is also called in spec_helper.rb
    # but we call it here explicitly along with Context.clear! for test isolation
    Langsmith::Context.clear!
  end

  describe ".configure" do
    it "yields configuration object" do
      described_class.configure do |config|
        config.api_key = "test_key"
        config.project = "test_project"
      end

      expect(described_class.configuration.api_key).to eq("test_key")
      expect(described_class.configuration.project).to eq("test_project")
    end

    it "validates configuration" do
      config = described_class.configuration
      config.tracing_enabled = true
      config.api_key = nil

      expect { config.validate! }.to raise_error(Langsmith::ConfigurationError)
    end
  end

  describe ".tracing_enabled?" do
    it "delegates to configuration" do
      described_class.configure do |config|
        config.api_key = "test_key"
        config.tracing_enabled = true
      end

      expect(described_class.tracing_enabled?).to be true
    end
  end

  describe ".trace" do
    context "when tracing is disabled" do
      before do
        allow(described_class).to receive(:tracing_enabled?).and_return(false)
      end

      it "executes the block and returns result" do
        result = described_class.trace("operation") { "result" }

        expect(result).to eq("result")
      end
    end

    context "when tracing is enabled" do
      let(:batch_processor) { instance_double(Langsmith::BatchProcessor) }

      before do
        allow(described_class).to receive(:tracing_enabled?).and_return(true)
        allow(described_class).to receive(:batch_processor).and_return(batch_processor)
        allow(batch_processor).to receive(:enqueue_create)
        allow(batch_processor).to receive(:enqueue_update)
      end

      it "creates a trace and executes the block" do
        result = described_class.trace("operation", run_type: "chain") { "result" }

        expect(result).to eq("result")
      end

      it "yields the run to the block" do
        described_class.trace("operation") do |run|
          expect(run).to be_a(Langsmith::Run)
          expect(run.name).to eq("operation")
        end
      end

      it "supports the embedding run type" do
        yielded_run = nil

        result = described_class.trace("embed", run_type: "embedding") do |run|
          yielded_run = run
          [0.1, 0.2]
        end

        expect(result).to eq([0.1, 0.2])
        expect(yielded_run).to be_a(Langsmith::Run)
        expect(yielded_run.run_type).to eq("embedding")
      end

      it "supports nested traces" do
        parent_id = nil
        child_parent_id = nil

        described_class.trace("parent", run_type: "chain") do |parent_run|
          parent_id = parent_run.id

          described_class.trace("child", run_type: "llm") do |child_run|
            child_parent_id = child_run.parent_run_id
          end
        end

        expect(child_parent_id).to eq(parent_id)
      end

      it "enqueues runs to batch processor" do
        described_class.trace("operation") { "result" }

        expect(batch_processor).to have_received(:enqueue_create)
        expect(batch_processor).to have_received(:enqueue_update)
      end
    end
  end

  describe ".current_run" do
    it "returns nil when not tracing" do
      expect(described_class.current_run).to be_nil
    end

    it "returns current run when tracing" do
      allow(described_class).to receive(:tracing_enabled?).and_return(true)
      batch_processor = instance_double(Langsmith::BatchProcessor)
      allow(described_class).to receive(:batch_processor).and_return(batch_processor)
      allow(batch_processor).to receive(:enqueue_create)
      allow(batch_processor).to receive(:enqueue_update)

      captured_run = nil
      described_class.trace("operation") do |_run|
        captured_run = described_class.current_run
      end

      expect(captured_run).not_to be_nil
    end
  end

  describe ".tracing?" do
    it "returns false when not in a trace" do
      expect(described_class.tracing?).to be false
    end

    it "returns true when inside a trace" do
      allow(described_class).to receive(:tracing_enabled?).and_return(true)
      batch_processor = instance_double(Langsmith::BatchProcessor)
      allow(described_class).to receive(:batch_processor).and_return(batch_processor)
      allow(batch_processor).to receive(:enqueue_create)
      allow(batch_processor).to receive(:enqueue_update)

      inside_trace = nil
      described_class.trace("operation") do
        inside_trace = described_class.tracing?
      end

      expect(inside_trace).to be true
    end
  end

  describe ".with_parent" do
    let(:root_id) { "0193b1a2-0000-7000-8000-000000000001" }
    let(:parent_id) { "0193b1a2-0000-7000-8000-000000000002" }
    let(:dotted_order) { "20261210T120000123456Z#{root_id}.20261210T120001123456Z#{parent_id}" }
    let(:context) do
      {
        "id" => parent_id,
        "trace_id" => root_id,
        "dotted_order" => dotted_order,
        "session_name" => "remote-project",
        "tenant_id" => "remote-tenant",
        "session_id" => "remote-session"
      }
    end
    let(:batch_processor) { instance_double(Langsmith::BatchProcessor) }

    before do
      allow(described_class).to receive(:tracing_enabled?).and_return(true)
      allow(described_class).to receive(:batch_processor).and_return(batch_processor)
      allow(batch_processor).to receive(:enqueue_create)
      allow(batch_processor).to receive(:enqueue_update)
    end

    it "raises without a block" do
      expect { described_class.with_parent(context) }.to raise_error(ArgumentError, /block/)
    end

    it "yields a RemoteParent and returns the block value" do
      result = described_class.with_parent(context) do |parent|
        expect(parent).to be_a(Langsmith::RemoteParent)
        expect(parent.id).to eq(parent_id)
        :block_result
      end

      expect(result).to eq(:block_result)
    end

    it "makes the remote parent the current run and restores the stack afterwards" do
      parent_inside = nil
      tracing_inside = nil
      described_class.with_parent(context) do
        parent_inside = described_class.current_run
        tracing_inside = described_class.tracing?
      end

      expect(parent_inside).to be_a(Langsmith::RemoteParent)
      expect(tracing_inside).to be true
      expect(described_class.current_run).to be_nil
      expect(Langsmith::Context.run_stack).to be_empty
    end

    it "restores the stack when the block raises" do
      expect do
        described_class.with_parent(context) { raise "boom" }
      end.to raise_error(RuntimeError, "boom")

      expect(Langsmith::Context.run_stack).to be_empty
    end

    it "still yields the remote parent when tracing is disabled" do
      allow(described_class).to receive(:tracing_enabled?).and_return(false)
      yielded = nil

      described_class.with_parent(context) { |parent| yielded = parent }

      expect(yielded).to be_a(Langsmith::RemoteParent)
      expect(Langsmith::Context.run_stack).to be_empty
    end

    it "rejects a non-Hash context" do
      expect { described_class.with_parent("not a hash") { nil } }.to raise_error(ArgumentError, /parse the JSON/)
    end

    context "with a context hash" do
      it "links a child run to the remote parent" do
        child = nil

        described_class.with_parent(context) do
          described_class.trace("child") { child = described_class.current_run }
        end

        expect(child.parent_run_id).to eq(parent_id)
        expect(child.trace_id).to eq(root_id)
        expect(child.dotted_order).to start_with("#{dotted_order}.")
        expect(child.session_name).to eq("remote-project")
        expect(child.tenant_id).to eq("remote-tenant")
        expect(child.session_id).to eq("remote-session")
      end

      it "nests a grandchild under the child run" do
        child = nil
        grandchild = nil

        described_class.with_parent(context) do
          described_class.trace("child") do |child_run|
            child = child_run
            described_class.trace("grandchild") { grandchild = described_class.current_run }
          end
        end

        expect(grandchild.parent_run_id).to eq(child.id)
        expect(grandchild.trace_id).to eq(root_id)
        expect(grandchild.dotted_order).to start_with("#{child.dotted_order}.")
        expect(grandchild.session_id).to eq("remote-session")
        expect(grandchild.session_name).to eq("remote-project")
      end

      it "enqueues the child run with the remote parent fields" do
        created_runs = []
        allow(batch_processor).to receive(:enqueue_create) { |run| created_runs << run }

        described_class.with_parent(context) { described_class.trace("child") { nil } }

        child = created_runs.find { |run| run.name == "child" }

        expect(child).to be_a(Langsmith::Run)
        expect(child.parent_run_id).to eq(parent_id)
        expect(child.trace_id).to eq(root_id)
        expect(child.session_name).to eq("remote-project")
        expect(child.session_id).to eq("remote-session")
      end

      it "accepts symbol keys" do
        child = nil

        described_class.with_parent(context.transform_keys(&:to_sym)) do
          described_class.trace("child") { child = described_class.current_run }
        end

        expect(child.parent_run_id).to eq(parent_id)
      end

      it "accepts a JSON round-tripped context" do
        child = nil

        described_class.with_parent(JSON.parse(JSON.generate(context))) do
          described_class.trace("child") { child = described_class.current_run }
        end

        expect(child.parent_run_id).to eq(parent_id)
        expect(child.session_name).to eq("remote-project")
      end

      it "becomes the parent of a trace started inside a local trace" do
        outer_id = nil
        inner_parent_id = nil
        current_after = nil

        described_class.trace("outer") do |outer|
          outer_id = outer.id
          described_class.with_parent(context) do
            described_class.trace("inner") { |inner| inner_parent_id = inner.parent_run_id }
          end
          current_after = described_class.current_run
        end

        expect(inner_parent_id).to eq(parent_id)
        expect(current_after.id).to eq(outer_id)
      end

      it "starts a root trace when the context is nil" do
        child = nil
        yielded = :not_yielded

        described_class.with_parent(nil) do |parent|
          yielded = parent
          described_class.trace("root") { child = described_class.current_run }
        end

        expect(yielded).to be_nil
        expect(child.parent_run_id).to be_nil
        expect(child.dotted_order).not_to include(".")
      end

      it "starts a root trace for an empty hash" do
        child = nil

        described_class.with_parent({}) { described_class.trace("root") { child = described_class.current_run } }

        expect(child.parent_run_id).to be_nil
      end

      it "rejects an invalid context before running the block" do
        ran = false

        expect do
          described_class.with_parent("dotted_order" => "nope") { ran = true }
        end.to raise_error(ArgumentError, /dotted_order/)

        expect(ran).to be false
      end

      it "rejects an invalid context even when tracing is disabled" do
        allow(described_class).to receive(:tracing_enabled?).and_return(false)
        ran = false

        expect do
          described_class.with_parent("id" => parent_id) { ran = true }
        end.to raise_error(ArgumentError, /dotted_order/)

        expect(ran).to be false
      end

      it "rejects a context with invalid bytes before running the block" do
        ran = false

        expect do
          described_class.with_parent(context.merge("tenant_id" => "\xFF".b)) { ran = true }
        end.to raise_error(ArgumentError, /tenant_id/)

        expect(ran).to be false
      end
    end

    context "when already inside an existing trace" do
      it "keeps the current parent when there is no parent to continue" do
        outer = nil
        current_inside = nil
        child_parent_id = nil

        described_class.trace("outer") do |outer_run|
          outer = outer_run
          described_class.with_parent(nil) do
            current_inside = described_class.current_run
            described_class.trace("child") { child_parent_id = described_class.current_run.parent_run_id }
          end
        end

        expect(current_inside.id).to eq(outer.id)
        expect(child_parent_id).to eq(outer.id)
      end

      it "keeps the current parent when a trace header is malformed" do
        outer = nil
        current_inside = nil
        child_parent_id = nil

        expect do
          described_class.trace("outer") do |outer_run|
            outer = outer_run
            described_class.with_parent("langsmith-trace" => "garbage") do
              current_inside = described_class.current_run
              described_class.trace("child") { child_parent_id = described_class.current_run.parent_run_id }
            end
          end
        end.to output(/Ignoring invalid langsmith-trace header/).to_stderr

        expect(current_inside.id).to eq(outer.id)
        expect(child_parent_id).to eq(outer.id)
      end
    end

    context "with HTTP headers" do
      def headers
        {
          "langsmith-trace" => dotted_order,
          "baggage" => "langsmith-project=remote-project"
        }
      end

      it "links a child run using the project from baggage" do
        described_class.configuration.tenant_id = nil
        child = nil

        described_class.with_parent(headers) { described_class.trace("child") { child = described_class.current_run } }

        expect(child.parent_run_id).to eq(parent_id)
        expect(child.session_name).to eq("remote-project")
        expect(child.tenant_id).to be_nil
        expect(child.session_id).to be_nil
      end

      it "falls back to the configured tenant_id" do
        described_class.configure { |config| config.tenant_id = "config-tenant" }
        child = nil

        described_class.with_parent(headers) { described_class.trace("child") { child = described_class.current_run } }

        expect(child.tenant_id).to eq("config-tenant")
      end

      it "uses an explicit tenant_id passed to trace" do
        described_class.configure { |config| config.tenant_id = "config-tenant" }
        child = nil

        described_class.with_parent(headers) do
          described_class.trace("child", tenant_id: "explicit-tenant") { child = described_class.current_run }
        end

        expect(child.tenant_id).to eq("explicit-tenant")
      end

      it "ignores a malformed trace header, warns and runs the block" do
        ran = false

        expect do
          described_class.with_parent("langsmith-trace" => "garbage") { ran = true }
        end.to output(/Ignoring invalid langsmith-trace header/).to_stderr

        expect(ran).to be true
        expect(Langsmith::Context.run_stack).to be_empty
      end

      it "ignores unrelated header keys with invalid bytes or odd types" do
        child = nil
        bad_key = String.new("\xFF").force_encoding(Encoding::UTF_8)

        described_class.with_parent({ bad_key => "junk", 42 => "junk" }.merge(headers)) do
          described_class.trace("child") { child = described_class.current_run }
        end

        expect(child.parent_run_id).to eq(parent_id)
        expect(child.session_name).to eq("remote-project")
      end

      it "treats an empty project baggage item as absent so project: wins" do
        child = nil

        described_class.with_parent(headers.merge("baggage" => "langsmith-project=")) do
          described_class.trace("child", project: "explicit") { child = described_class.current_run }
        end

        expect(child.session_name).to eq("explicit")
      end

      it "treats an empty project baggage item as absent so the config project wins" do
        described_class.configure { |config| config.project = "config-project" }
        child = nil

        described_class.with_parent(headers.merge("baggage" => "langsmith-project=")) do
          described_class.trace("child") { child = described_class.current_run }
        end

        expect(child.session_name).to eq("config-project")
      end

      it "runs the block as a root trace when the header is missing" do
        child = nil

        described_class.with_parent("baggage" => "langsmith-project=p") do
          described_class.trace("root") { child = described_class.current_run }
        end

        expect(child.parent_run_id).to be_nil
      end
    end
  end
end
