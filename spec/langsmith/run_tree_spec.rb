# frozen_string_literal: true

RSpec.describe Langsmith::RunTree do
  before do
    Langsmith.reset_configuration!
    Langsmith::Context.clear!
  end

  describe "#initialize" do
    it "creates a run with the given attributes" do
      run_tree = described_class.new(
        name: "test_operation",
        run_type: "llm",
        inputs: { prompt: "hello" }
      )

      expect(run_tree.run.name).to eq("test_operation")
      expect(run_tree.run.run_type).to eq("llm")
      expect(run_tree.run.inputs).to eq({ prompt: "hello" })
    end

    it "uses parent from context if not specified" do
      parent_run = Langsmith::Run.new(name: "parent")
      Langsmith::Context.push(parent_run)

      run_tree = described_class.new(name: "child")

      expect(run_tree.run.parent_run_id).to eq(parent_run.id)
    end

    it "uses explicit parent_run_id over context" do
      parent_run = Langsmith::Run.new(name: "context_parent")
      Langsmith::Context.push(parent_run)

      explicit_parent_id = "explicit-parent-id"
      run_tree = described_class.new(name: "child", parent_run_id: explicit_parent_id)

      expect(run_tree.run.parent_run_id).to eq(explicit_parent_id)
    end
  end

  describe "#execute" do
    context "when tracing is disabled" do
      before do
        allow(Langsmith).to receive(:tracing_enabled?).and_return(false)
      end

      it "executes the block and returns result" do
        run_tree = described_class.new(name: "test")

        result = run_tree.execute { "result" }

        expect(result).to eq("result")
      end

      it "does not modify context" do
        run_tree = described_class.new(name: "test")

        run_tree.execute do
          expect(Langsmith::Context.active?).to be false
        end
      end

      it "returns the block value even when outputs are set explicitly" do
        run_tree = described_class.new(name: "test")
        marker = Object.new

        result = run_tree.execute do |run|
          run.outputs = { message: "hi" }
          marker
        end

        expect(result).to be(marker)
      end

      it "does not call process_outputs" do
        run_tree = described_class.new(name: "test")
        process_outputs = ->(value) { { formatted: value } }
        allow(process_outputs).to receive(:call).and_call_original

        result = run_tree.execute(process_outputs: process_outputs) { "result" }

        expect(result).to eq("result")
        expect(process_outputs).not_to have_received(:call)
      end

      it "raises ArgumentError for a non-callable process_outputs" do
        run_tree = described_class.new(name: "test")
        yielded = false

        expect do
          run_tree.execute(process_outputs: Object.new) do
            yielded = true
            "result"
          end
        end.to raise_error(ArgumentError, /process_outputs/)

        expect(yielded).to be false
        expect(run_tree.run).not_to be_finished
      end

      it "finishes the run with the error when the block raises" do
        run_tree = described_class.new(name: "test")
        allow(Langsmith).to receive(:batch_processor)

        expect do
          run_tree.execute do |run|
            run.outputs = { partial: true }
            raise "block failed"
          end
        end.to raise_error(RuntimeError, "block failed")

        expect(Langsmith).not_to have_received(:batch_processor)
        expect(run_tree.run.error).to include("RuntimeError: block failed")
        expect(run_tree.run.outputs).to eq({ partial: true })
        expect(run_tree.run).to be_finished
      end
    end

    context "when tracing is enabled" do
      let(:batch_processor) { instance_double(Langsmith::BatchProcessor) }

      def error_marker(class_name = "ArgumentError")
        "Processing failed; outputs dropped (process_outputs: #{class_name})"
      end

      before do
        allow(Langsmith).to receive(:tracing_enabled?).and_return(true)
        allow(Langsmith).to receive(:batch_processor).and_return(batch_processor)
        allow(batch_processor).to receive(:enqueue_create)
        allow(batch_processor).to receive(:enqueue_update)
      end

      it "pushes run to context during execution" do
        run_tree = described_class.new(name: "test")
        captured_run = nil

        run_tree.execute do
          captured_run = Langsmith::Context.current_run
        end

        expect(captured_run).to eq(run_tree.run)
        expect(Langsmith::Context.current_run).to be_nil
      end

      it "enqueues create at start" do
        run_tree = described_class.new(name: "test")

        run_tree.execute { "result" }

        expect(batch_processor).to have_received(:enqueue_create).with(run_tree.run)
      end

      it "enqueues update at end" do
        run_tree = described_class.new(name: "test")

        run_tree.execute { "result" }

        expect(batch_processor).to have_received(:enqueue_update).with(run_tree.run)
      end

      it "sets outputs from block return value" do
        run_tree = described_class.new(name: "test")

        run_tree.execute { { data: "result" } }

        expect(run_tree.run.outputs).to eq({ result: { data: "result" } })
      end

      it "keeps outputs set in the block and still returns the block value" do
        run_tree = described_class.new(name: "test")
        marker = Object.new

        result = run_tree.execute do |run|
          run.outputs = { message: { role: "assistant", content: "Hi" } }
          marker
        end

        expect(result).to be(marker)
        expect(run_tree.run.outputs).to eq({ message: { role: "assistant", content: "Hi" } })
      end

      it "keeps outputs set before execute" do
        run_tree = described_class.new(name: "test")
        run_tree.set_outputs({ answer: 42 })
        marker = Object.new

        result = run_tree.execute { marker }

        expect(result).to be(marker)
        expect(run_tree.run.outputs).to eq({ answer: 42 })
      end

      it "treats explicitly nil outputs as not set" do
        run_tree = described_class.new(name: "test")

        run_tree.execute do |run|
          run.outputs = nil
          "value"
        end

        expect(run_tree.run.outputs).to eq({ result: "value" })
      end

      it "uses a Hash returned by process_outputs as outputs" do
        run_tree = described_class.new(name: "test")
        process_outputs = ->(value) { { formatted: value } }

        result = run_tree.execute(process_outputs: process_outputs) { "value" }

        expect(result).to eq("value")
        expect(run_tree.run.outputs).to eq({ formatted: "value" })
      end

      it "records no outputs when process_outputs returns nil" do
        run_tree = described_class.new(name: "test")

        run_tree.execute(process_outputs: ->(_value) {}) { "value" }

        expect(run_tree.run.outputs).to be_nil
      end

      it "wraps a non-Hash process_outputs return value like the default" do
        run_tree = described_class.new(name: "test")

        run_tree.execute(process_outputs: ->(value) { "processed #{value}" }) { "value" }

        expect(run_tree.run.outputs).to eq({ result: "processed value" })
      end

      it "records no outputs when process_outputs returns a Run" do
        run_tree = described_class.new(name: "test")

        run_tree.execute(process_outputs: ->(value) { value }) { run_tree.run }

        expect(run_tree.run.outputs).to be_nil
      end

      it "does not call process_outputs when outputs were set explicitly" do
        run_tree = described_class.new(name: "test")
        process_outputs = ->(value) { { formatted: value } }
        allow(process_outputs).to receive(:call).and_call_original

        run_tree.execute(process_outputs: process_outputs) do |run|
          run.outputs = { message: "hi" }
        end

        expect(process_outputs).not_to have_received(:call)
        expect(run_tree.run.outputs).to eq({ message: "hi" })
      end

      it "does not call process_outputs when the block raises" do
        run_tree = described_class.new(name: "test")
        process_outputs = ->(value) { { formatted: value } }
        allow(process_outputs).to receive(:call).and_call_original

        expect do
          run_tree.execute(process_outputs: process_outputs) { raise "boom" }
        end.to raise_error("boom")

        expect(process_outputs).not_to have_received(:call)
        expect(run_tree.run.outputs).to be_nil
      end

      it "drops outputs and warns when process_outputs raises" do
        run_tree = described_class.new(name: "redacted_run")
        marker = Object.new
        process_outputs = ->(_value) { raise ArgumentError, "secret payload sk-123" }

        result = nil
        expect do
          result = run_tree.execute(process_outputs: process_outputs) { marker }
        end.to output(/process_outputs failed for run "redacted_run".*ArgumentError: secret payload/).to_stderr

        expect(result).to be(marker)
        expect(run_tree.run.error).to be_nil
        expect(run_tree.run.outputs).to eq({ ls_error: error_marker })
        expect(run_tree.run.outputs.to_s).not_to include("secret payload")
        expect(batch_processor).to have_received(:enqueue_update).with(run_tree.run)
      end

      it "uses an unknown marker for an anonymous exception class" do
        run_tree = described_class.new(name: "test")
        error_class = Class.new(StandardError)

        expect do
          run_tree.execute(process_outputs: ->(_value) { raise error_class, "boom" }) { "value" }
        end.to output(/dropping outputs/).to_stderr

        expect(run_tree.run.outputs).to eq({ ls_error: error_marker("unknown") })
      end

      it "raises ArgumentError for a non-callable process_outputs without enqueuing" do
        run_tree = described_class.new(name: "test")

        expect do
          run_tree.execute(process_outputs: Object.new) { "result" }
        end.to raise_error(ArgumentError, /process_outputs/)

        expect(batch_processor).not_to have_received(:enqueue_create)
        expect(batch_processor).not_to have_received(:enqueue_update)
        expect(run_tree.run.error).to be_nil
        expect(run_tree.run).not_to be_finished
      end

      it "keeps explicit outputs when the block raises" do
        run_tree = described_class.new(name: "test")

        expect do
          run_tree.execute do |run|
            run.outputs = { partial: true }
            raise "boom"
          end
        end.to raise_error("boom")

        expect(run_tree.run.outputs).to eq({ partial: true })
        expect(run_tree.run.error).to include("boom")
      end

      it "captures errors and re-raises" do
        run_tree = described_class.new(name: "test")

        expect do
          run_tree.execute { raise StandardError, "test error" }
        end.to raise_error(StandardError, "test error")

        expect(run_tree.run.error).to include("test error")
      end

      it "enqueues update even when error occurs" do
        run_tree = described_class.new(name: "test")

        begin
          run_tree.execute { raise "error" }
        rescue StandardError
          # expected
        end

        expect(batch_processor).to have_received(:enqueue_update)
      end
    end
  end

  describe "#create_child" do
    it "creates a child run tree with parent_run_id set" do
      parent = described_class.new(name: "parent")
      child = parent.create_child(name: "child", run_type: "tool")

      expect(child.run.parent_run_id).to eq(parent.run.id)
      expect(child.run.run_type).to eq("tool")
    end
  end

  describe "#set_token_usage" do
    it "passes token details and costs through to the run" do
      run_tree = described_class.new(name: "test")
      run_tree.set_token_usage(input_tokens: 10, input_token_details: { cache_read: 5 }, total_cost: 0.2)

      usage = run_tree.run.extra.dig(:metadata, :usage_metadata)
      expect(usage[:input_token_details]).to eq({ cache_read: 5 })
      expect(usage[:total_cost]).to eq(0.2)
    end
  end

  describe "evaluation context injection" do
    it "injects both reference_example_id and session_id into root runs" do
      Langsmith::Context.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        run_tree = described_class.new(name: "root_run")

        expect(run_tree.run.reference_example_id).to eq("ex-1")
        expect(run_tree.run.session_id).to eq("exp-1")
      end
    end

    it "injects session_id but not reference_example_id into child runs" do
      Langsmith::Context.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        parent_run = Langsmith::Run.new(name: "parent")
        Langsmith::Context.push(parent_run)

        run_tree = described_class.new(name: "child_run")

        expect(run_tree.run.session_id).to eq("exp-1")
        expect(run_tree.run.reference_example_id).to be_nil
      end
    end

    it "does not inject attributes when not in evaluation context" do
      run_tree = described_class.new(name: "normal_run")

      expect(run_tree.run.reference_example_id).to be_nil
      expect(run_tree.run.session_id).to be_nil
    end

    it "does not change existing run creation behavior when not evaluating" do
      parent_run = Langsmith::Run.new(name: "parent")
      Langsmith::Context.push(parent_run)

      run_tree = described_class.new(name: "child", inputs: { q: "hello" })

      expect(run_tree.run.parent_run_id).to eq(parent_run.id)
      expect(run_tree.run.inputs).to eq({ q: "hello" })
      expect(run_tree.run.reference_example_id).to be_nil
      expect(run_tree.run.session_id).to be_nil
    end

    it "registers root run ID and tenant in evaluation context when creating a root run" do
      Langsmith::Context.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        run_tree = described_class.new(name: "root_run", tenant_id: "tenant-123")

        expect(Langsmith::Context.evaluation_root_run_id).to eq(run_tree.run.id)
        expect(Langsmith::Context.evaluation_root_run_tenant_id).to eq("tenant-123")
      end
    end

    it "registers the root run through the atomic internal API" do
      allow(Langsmith::Context::Engine).to receive(:register_evaluation_root_run)

      Langsmith::Context.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.new(name: "root_run", tenant_id: "tenant-123")
      end

      expect(Langsmith::Context::Engine).to have_received(:register_evaluation_root_run)
        .with(kind_of(String), "tenant-123", state: kind_of(Langsmith::Context::State))
    end

    it "does not overwrite root run ID when creating a child run" do
      Langsmith::Context.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        root_tree = described_class.new(name: "root_run", tenant_id: "tenant-123")
        root_id = root_tree.run.id

        Langsmith::Context.push(root_tree.run)
        described_class.new(name: "child_run")

        expect(Langsmith::Context.evaluation_root_run_id).to eq(root_id)
        expect(Langsmith::Context.evaluation_root_run_tenant_id).to eq("tenant-123")
      end
    end
  end
end
