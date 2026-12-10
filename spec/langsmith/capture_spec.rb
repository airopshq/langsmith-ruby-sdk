# frozen_string_literal: true

RSpec.describe Langsmith::Capture do
  after do
    described_class.processors.each { |processor| described_class.stop(processor) }
  end

  # Simulates a caller rescuing an error inside a capture block to test error paths.
  def trace_raising(name, message = "boom")
    Langsmith.trace(name) { raise message }
  rescue RuntimeError
    nil
  end

  describe "Langsmith.capture_runs" do
    it "requires a block" do
      expect { Langsmith.capture_runs }.to raise_error(ArgumentError)
    end

    it "captures nested runs in start order with real parenting" do
      runs = Langsmith.capture_runs do
        Langsmith.trace("parent") { Langsmith.trace("child") { 1 } }
      end
      parent, child = runs

      expect(runs.map(&:name)).to eq(%w[parent child])
      expect(runs).to all(be_a(Langsmith::Run))
      expect(child.parent_run_id).to eq(parent.id)
      expect(child.trace_id).to eq(parent.id)
      expect(parent.parent_run_id).to be_nil
    end

    it "captures runs when tracing is disabled without an API key" do
      expect(Langsmith.tracing_enabled?).to be false

      runs = Langsmith.capture_runs { Langsmith.trace("op") { 1 } }

      expect(runs.map(&:name)).to eq(["op"])
    end

    it "returns live runs with their final state" do
      runs = Langsmith.capture_runs do
        Langsmith.trace("parent") do |run|
          run.add_metadata(during: true)
          trace_raising("child")
          "done"
        end
      end
      parent, child = runs

      expect(parent).to be_finished
      expect(parent.outputs).to eq({ result: "done" })
      expect(parent.metadata).to include(during: true)
      expect(child.error).to include("boom")
      expect(child).to be_finished
    end

    it "inherits project and tenant from configuration" do
      Langsmith.configuration.project = "configured-project"
      Langsmith.configuration.tenant_id = "configured-tenant"

      runs = Langsmith.capture_runs do
        Langsmith.trace("parent") { Langsmith.trace("child") { 1 } }
      end

      expect(runs.map(&:session_name)).to eq(%w[configured-project configured-project])
      expect(runs.map(&:tenant_id)).to eq(%w[configured-tenant configured-tenant])
    end

    it "inherits per-trace project and tenant overrides" do
      runs = Langsmith.capture_runs do
        Langsmith.trace("parent", project: "override-project", tenant_id: "override-tenant") do
          Langsmith.trace("child") { 1 }
        end
      end

      expect(runs.map(&:session_name)).to eq(%w[override-project override-project])
      expect(runs.map(&:tenant_id)).to eq(%w[override-tenant override-tenant])
    end

    it "yields the processor during the block" do
      seen = nil

      Langsmith.capture_runs do |processor|
        Langsmith.trace("op") { 1 }
        seen = processor.runs.map(&:name)
      end

      expect(seen).to eq(["op"])
    end

    it "gives an inner capture only its own runs" do
      inner = nil
      outer = Langsmith.capture_runs do
        Langsmith.trace("a") do
          inner = Langsmith.capture_runs { Langsmith.trace("b") { 1 } }
          Langsmith.trace("c") { 1 }
        end
      end

      expect(inner.map(&:name)).to eq(["b"])
      expect(outer.map(&:name)).to eq(%w[a b c])
    end
  end

  describe "state restoration" do
    it "restores the previous processor after a normal block" do
      processor = Langsmith.batch_processor

      Langsmith.capture_runs { Langsmith.trace("op") { 1 } }

      expect(Langsmith.batch_processor).to be(processor)
      expect(Langsmith.tracing_enabled?).to be false
      expect(Langsmith.configuration).to be_a(Langsmith::Configuration)
    end

    it "restores state after the block raises" do
      config = Langsmith.configuration
      processor = Langsmith.batch_processor
      allow(processor).to receive(:enqueue_create)

      expect { Langsmith.capture_runs { raise "nope" } }.to raise_error("nope")

      expect(Langsmith.tracing_enabled?).to be false
      expect(Langsmith.configuration).to be(config)
      expect(Langsmith.batch_processor).to be(processor)

      Langsmith.trace("op") { 1 }

      expect(processor).not_to have_received(:enqueue_create)
    end

    it "keeps configuration changes made inside the block" do
      runs = Langsmith.capture_runs do
        Langsmith.reset_configuration!
        Langsmith.configure { |config| config.project = "changed-project" }
        Langsmith.trace("after_reset") { 1 }
      end

      expect(runs.map(&:name)).to eq(["after_reset"])
      expect(runs.first.session_name).to eq("changed-project")
      expect(Langsmith.configuration.project).to eq("changed-project")
    end
  end

  describe "when real tracing is configured" do
    before do
      Langsmith.configuration.api_key = "ls_test_key"
      Langsmith.configuration.tracing_enabled = true
    end

    it "sends nothing over the network" do
      Langsmith.capture_runs { Langsmith.trace("op") { 1 } }

      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    context "with an existing real processor" do
      let(:real) { Langsmith.batch_processor }

      before do
        allow(real).to receive(:enqueue_create)
        allow(real).to receive(:enqueue_update)
      end

      it "does not enqueue to the real processor" do
        Langsmith.capture_runs { Langsmith.trace("op") { 1 } }

        expect(real).not_to have_received(:enqueue_create)
        expect(real).not_to have_received(:enqueue_update)
      end

      it "captures runs parented to an enclosing real trace" do
        outer_id = nil
        captured = nil

        Langsmith.trace("outer") do |run|
          outer_id = run.id
          captured = Langsmith.capture_runs { Langsmith.trace("inner") { 1 } }
        end

        expect(captured.map(&:name)).to eq(["inner"])
        expect(captured.first.parent_run_id).to eq(outer_id)
        expect(real).to have_received(:enqueue_create).once
        expect(real).to have_received(:enqueue_update).once
      end

      it "does not touch the real processor from flush or shutdown" do
        allow(real).to receive(:flush)
        allow(real).to receive(:shutdown)

        runs = Langsmith.capture_runs do
          Langsmith.trace("op") { 1 }
          Langsmith.flush
          Langsmith.shutdown
        end

        expect(runs.map(&:name)).to eq(["op"])
        expect(real).not_to have_received(:flush)
        expect(real).not_to have_received(:shutdown)
      end
    end

    it "does not create a real processor" do
      Langsmith.capture_runs { Langsmith.trace("op") { 1 } }

      expect(Langsmith.instance_variable_get(:@batch_processor)).to be_nil
    end
  end

  describe "threads" do
    it "captures runs from threads joined inside the block" do
      runs = Langsmith.capture_runs do
        Thread.new { Langsmith.trace("threaded") { 1 } }.join
      end

      expect(runs.map(&:name)).to eq(["threaded"])
    end

    it "captures every run exactly once under concurrency" do
      runs = Langsmith.capture_runs do
        10.times.map do |i|
          Thread.new { 20.times { |j| Langsmith.trace("r#{i}-#{j}") { 1 } } }
        end.each(&:join)
      end

      expect(runs.size).to eq(200)
      expect(runs.map(&:name).uniq.size).to eq(200)
    end
  end

  describe ".start / .stop" do
    # Runs capture A and capture B in two threads: A is guaranteed to enter its
    # capture first (it signals a_started from inside the block before B starts
    # capturing), then B starts while A is active, and A ends before B, so the
    # first stop removes a processor that is not the last one registered.
    def overlapping_capture_results
      a_started = Queue.new
      b_started = Queue.new
      both_traced = Queue.new
      a_stopped = Queue.new
      results = {}

      threads = [
        Thread.new do
          results[:a] = Langsmith.capture_runs do
            a_started << true
            b_started.pop
            Langsmith.trace("both") { 1 }
            both_traced << true
          end
          a_stopped << true
        end,
        Thread.new do
          a_started.pop
          results[:b] = Langsmith.capture_runs do
            b_started << true
            both_traced.pop
            a_stopped.pop
            results[:b_saw_active] = described_class.active?
            Langsmith.trace("only_b") { 1 }
          end
        end
      ]
      threads.each(&:join)
      results
    end

    it "fans out enqueues to every active capture" do
      first = described_class.start
      second = described_class.start
      run = Langsmith::Run.new(name: "op")

      described_class.router.enqueue_create(run)

      expect(first.runs).to eq([run])
      expect(second.runs).to eq([run])
    end

    it "keeps overlapping captures independent when they finish out of order" do
      results = overlapping_capture_results

      expect(results[:a].map(&:name)).to eq(["both"])
      expect(results[:b].map(&:name)).to eq(%w[both only_b])
      expect(results[:b_saw_active]).to be true
      expect(described_class.active?).to be false
      expect(Langsmith.tracing_enabled?).to be false
    end
  end

  describe "Langsmith.with_parent inside a capture" do
    let(:remote_root_id) { "0193b1a2-0000-7000-8000-000000000001" }
    let(:remote_parent_id) { "0193b1a2-0000-7000-8000-000000000002" }
    let(:remote_dotted_order) do
      "20261210T120000123456Z#{remote_root_id}.20261210T120001123456Z#{remote_parent_id}"
    end
    let(:remote_context) do
      {
        "id" => remote_parent_id,
        "trace_id" => remote_root_id,
        "dotted_order" => remote_dotted_order,
        "session_name" => "remote-project",
        "tenant_id" => "remote-tenant"
      }
    end

    # Continues a trace from a JSON-round-tripped context hash, the way a
    # Sidekiq job receives it, with a child and a grandchild trace.
    def capture_continued_runs
      Langsmith.capture_runs do
        Langsmith.with_parent(JSON.parse(JSON.generate(remote_context))) do
          Langsmith.trace("child") { Langsmith.trace("grandchild") { 1 } }
        end
      end
    end

    it "captures continued runs and links them to the remote parent" do
      runs = capture_continued_runs
      child = runs.find { |run| run.name == "child" }

      expect(runs.map(&:name)).to eq(%w[child grandchild])
      expect(runs).to all(be_a(Langsmith::Run))
      expect(child.parent_run_id).to eq(remote_parent_id)
      expect(child.trace_id).to eq(remote_root_id)
      expect(child.dotted_order).to start_with("#{remote_dotted_order}.")
      expect(child.session_name).to eq("remote-project")
    end

    it "inherits the remote tenant and links the grandchild to the child" do
      runs = capture_continued_runs
      child, grandchild = runs

      expect(child.tenant_id).to eq("remote-tenant")
      expect(grandchild.parent_run_id).to eq(child.id)
      expect(grandchild.dotted_order).to start_with("#{child.dotted_order}.")
      expect(grandchild.trace_id).to eq(remote_root_id)
    end

    it "captures runs continued from HTTP headers" do
      Langsmith.configuration.tenant_id = "configured-tenant"
      headers = { "langsmith-trace" => remote_dotted_order, "baggage" => "langsmith-project=header-project" }

      runs = Langsmith.capture_runs do
        Langsmith.with_parent(headers) { Langsmith.trace("child") { 1 } }
      end
      child = runs.first

      expect(runs.map(&:name)).to eq(["child"])
      expect(runs).to all(be_a(Langsmith::Run))
      expect(child.parent_run_id).to eq(remote_parent_id)
      expect(child.trace_id).to eq(remote_root_id)
      expect(child.session_name).to eq("header-project")
      expect(child.tenant_id).to eq("configured-tenant")
    end

    it "never sends continued runs to the network" do
      Langsmith.configuration.api_key = "ls_test_key"
      Langsmith.configuration.tracing_enabled = true

      capture_continued_runs

      expect(a_request(:any, /.*/)).not_to have_been_made
    end
  end
end
