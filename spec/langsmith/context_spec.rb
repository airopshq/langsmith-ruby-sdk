# frozen_string_literal: true

require "timeout"

RSpec.describe Langsmith::Context do
  before do
    described_class.clear!
  end

  describe ".current_run" do
    it "returns nil when no run is active" do
      expect(described_class.current_run).to be_nil
    end

    it "returns the current run when one is pushed" do
      run = Langsmith::Run.new(name: "test")
      described_class.push(run)

      expect(described_class.current_run).to eq(run)
    end
  end

  describe ".push and .pop" do
    it "maintains a stack of runs" do
      run1 = Langsmith::Run.new(name: "run1")
      run2 = Langsmith::Run.new(name: "run2")

      described_class.push(run1)
      described_class.push(run2)

      expect(described_class.current_run).to eq(run2)

      described_class.pop
      expect(described_class.current_run).to eq(run1)

      described_class.pop
      expect(described_class.current_run).to be_nil
    end
  end

  describe ".with_run" do
    it "pushes run during block execution and pops after" do
      run = Langsmith::Run.new(name: "test")

      described_class.with_run(run) do
        expect(described_class.current_run).to eq(run)
      end

      expect(described_class.current_run).to be_nil
    end

    it "pops the run even if block raises" do
      run = Langsmith::Run.new(name: "test")

      expect do
        described_class.with_run(run) do
          raise "error"
        end
      end.to raise_error("error")

      expect(described_class.current_run).to be_nil
    end
  end

  describe ".current_parent_run_id" do
    it "returns nil when no run is active" do
      expect(described_class.current_parent_run_id).to be_nil
    end

    it "returns the id of the current run" do
      run = Langsmith::Run.new(name: "test")
      described_class.push(run)

      expect(described_class.current_parent_run_id).to eq(run.id)
    end
  end

  describe ".active?" do
    it "returns false when stack is empty" do
      expect(described_class.active?).to be false
    end

    it "returns true when stack has runs" do
      described_class.push(Langsmith::Run.new(name: "test"))

      expect(described_class.active?).to be true
    end
  end

  describe ".depth" do
    it "returns 0 for empty stack" do
      expect(described_class.depth).to eq(0)
    end

    it "returns correct depth" do
      described_class.push(Langsmith::Run.new(name: "run1"))
      described_class.push(Langsmith::Run.new(name: "run2"))

      expect(described_class.depth).to eq(2)
    end
  end

  describe ".root_run" do
    it "returns nil when stack is empty" do
      expect(described_class.root_run).to be_nil
    end

    it "returns the first run pushed" do
      run1 = Langsmith::Run.new(name: "run1")
      run2 = Langsmith::Run.new(name: "run2")

      described_class.push(run1)
      described_class.push(run2)

      expect(described_class.root_run).to eq(run1)
    end
  end

  describe "thread isolation" do
    it "maintains separate stacks per thread" do
      run1 = Langsmith::Run.new(name: "main_thread")
      described_class.push(run1)

      thread_run = nil
      thread = Thread.new do
        thread_run = Langsmith::Run.new(name: "other_thread")
        described_class.push(thread_run)
        expect(described_class.current_run).to eq(thread_run)
      end
      thread.join

      expect(described_class.current_run).to eq(run1)
    end
  end

  describe ".evaluation_context" do
    it "returns nil when not in evaluation" do
      expect(described_class.evaluation_context).to be_nil
    end
  end

  describe ".evaluating?" do
    it "returns false when not in evaluation" do
      expect(described_class.evaluating?).to be false
    end
  end

  describe ".with_evaluation" do
    it "sets context during block and clears after" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        ctx = described_class.evaluation_context
        expect(ctx[:experiment_id]).to eq("exp-1")
        expect(ctx[:example_id]).to eq("ex-1")
        expect(described_class.evaluating?).to be true
      end

      expect(described_class.evaluation_context).to be_nil
      expect(described_class.evaluating?).to be false
    end

    it "clears context even if block raises" do
      expect do
        described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
          raise "boom"
        end
      end.to raise_error("boom")

      expect(described_class.evaluation_context).to be_nil
      expect(described_class.evaluating?).to be false
    end
  end

  describe "evaluation thread isolation" do
    it "does not let a child thread change the parent evaluation context" do
      described_class.with_evaluation(experiment_id: "main-exp", example_id: "main-ex") do
        thread_ctx = nil
        thread = Thread.new do
          described_class.with_evaluation(experiment_id: "t-exp", example_id: "t-ex") do
            thread_ctx = described_class.evaluation_context
          end
        end
        thread.join

        expect(thread_ctx[:experiment_id]).to eq("t-exp")
        expect(described_class.evaluation_context[:experiment_id]).to eq("main-exp")
      end
    end
  end

  describe ".set_evaluation_root_run_id / .evaluation_root_run_id" do
    it "stores and retrieves the root run ID inside an evaluation" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.set_evaluation_root_run_id("run-123")

        expect(described_class.evaluation_root_run_id).to eq("run-123")
      end
    end

    it "returns nil when not in evaluation" do
      expect(described_class.evaluation_root_run_id).to be_nil
    end

    it "is a no-op outside an evaluation" do
      described_class.set_evaluation_root_run_id("run-ignored")

      expect(described_class.evaluation_root_run_id).to be_nil
    end

    it "is cleared after with_evaluation block completes" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.set_evaluation_root_run_id("run-456")
        expect(described_class.evaluation_root_run_id).to eq("run-456")
      end

      expect(described_class.evaluation_root_run_id).to be_nil
    end
  end

  describe ".set_evaluation_root_run_tenant_id / .evaluation_root_run_tenant_id" do
    it "stores and retrieves the root run tenant ID inside an evaluation" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.set_evaluation_root_run_tenant_id("tenant-123")

        expect(described_class.evaluation_root_run_tenant_id).to eq("tenant-123")
      end
    end

    it "returns nil when not in evaluation" do
      expect(described_class.evaluation_root_run_tenant_id).to be_nil
    end

    it "is a no-op outside an evaluation" do
      described_class.set_evaluation_root_run_tenant_id("tenant-ignored")

      expect(described_class.evaluation_root_run_tenant_id).to be_nil
    end

    it "is cleared after with_evaluation block completes" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.set_evaluation_root_run_tenant_id("tenant-456")
        expect(described_class.evaluation_root_run_tenant_id).to eq("tenant-456")
      end

      expect(described_class.evaluation_root_run_tenant_id).to be_nil
    end
  end

  describe ".clear!" do
    it "also clears evaluation context" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.clear!

        expect(described_class.evaluation_context).to be_nil
        expect(described_class.evaluating?).to be false
      end
    end

    it "also clears evaluation root run ID" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.set_evaluation_root_run_id("run-789")
        described_class.clear!

        expect(described_class.evaluation_root_run_id).to be_nil
      end
    end

    it "also clears evaluation root run tenant ID" do
      described_class.with_evaluation(experiment_id: "exp-1", example_id: "ex-1") do
        described_class.set_evaluation_root_run_tenant_id("tenant-789")
        described_class.clear!

        expect(described_class.evaluation_root_run_tenant_id).to be_nil
      end
    end
  end

  describe "concurrency" do
    def tracing_enabled!
      allow(Langsmith).to receive(:tracing_enabled?).and_return(true)
      processor = instance_double(Langsmith::BatchProcessor)
      allow(Langsmith).to receive(:batch_processor).and_return(processor)
      allow(processor).to receive(:enqueue_create)
      allow(processor).to receive(:enqueue_update)
    end

    def native_fiber_storage?
      Fiber.respond_to?(:[])
    end

    def fiber_storage_available?
      Langsmith::Context::Storage.fiber_backend?
    end

    def with_pool(size = 1)
      pool = Concurrent::FixedThreadPool.new(size)
      yield pool
    ensure
      pool&.shutdown
      pool&.wait_for_termination(5)
    end

    def with_warm_pool(&block)
      with_pool do |pool|
        Concurrent::Future.execute(executor: pool) { :warm }.wait
        block.call(pool)
      end
    end

    def future_value(pool)
      value = nil
      future = Concurrent::Future.execute(executor: pool) { value = yield }
      future.wait
      raise future.reason if future.reason

      value
    end

    def run_with_snapshot_in_pool(pool, snapshot, &block)
      future_value(pool) { described_class.with(snapshot, &block) }
    end

    describe "automatic inheritance through Langsmith.trace" do
      before { tracing_enabled! }

      shared_examples "automatic inheritance" do
        it "links a child run in a new thread to the current trace" do
          root = nil
          child = nil

          Langsmith.trace("root", project: "proj", tenant_id: "tenant-x") do |parent|
            root = parent
            Thread.new { Langsmith.trace("child_thread") { |c| child = c } }.join
          end

          expect(child.parent_run_id).to eq(root.id)
          expect(child.trace_id).to eq(root.trace_id)
          expect(child.session_name).to eq("proj")
          expect(child.tenant_id).to eq("tenant-x")
        end

        it "links a child run in a new fiber to the current trace" do
          root = nil
          child = nil

          Langsmith.trace("root", project: "proj", tenant_id: "tenant-x") do |parent|
            root = parent
            Fiber.new { Langsmith.trace("child_fiber") { |c| child = c } }.resume
          end

          expect(child.parent_run_id).to eq(root.id)
          expect(child.trace_id).to eq(root.trace_id)
          expect(child.session_name).to eq("proj")
          expect(child.tenant_id).to eq("tenant-x")
        end
      end

      shared_examples "no automatic inheritance" do
        it "starts a new thread without the parent trace" do
          root = nil
          child = nil

          Langsmith.trace("root", project: "proj", tenant_id: "tenant-x") do |parent|
            root = parent
            Thread.new { Langsmith.trace("child_thread") { |c| child = c } }.join
          end

          expect(child.parent_run_id).to be_nil
          expect(child.trace_id).not_to eq(root.trace_id)
          expect(child.session_name).to eq(Langsmith.configuration.project)
          expect(child.tenant_id).to eq(Langsmith.configuration.tenant_id)
        end

        it "starts a new fiber without the parent trace" do
          root = nil
          child = nil

          Langsmith.trace("root", project: "proj", tenant_id: "tenant-x") do |parent|
            root = parent
            Fiber.new { Langsmith.trace("child_fiber") { |c| child = c } }.resume
          end

          expect(child.parent_run_id).to be_nil
          expect(child.trace_id).not_to eq(root.trace_id)
          expect(child.session_name).to eq(Langsmith.configuration.project)
        end
      end

      context "with native fiber storage (Ruby 3.2+)" do
        before { skip "requires Fiber[] storage" unless native_fiber_storage? }

        it_behaves_like "automatic inheritance"
      end

      context "with the thread-local fallback (Ruby 3.1)" do
        around do |example|
          Langsmith::Context::Storage.backend_override = :thread
          example.run
        ensure
          Langsmith::Context::Storage.backend_override = nil
        end

        it_behaves_like "no automatic inheritance"
      end
    end

    shared_examples "capture and with" do
      it "carries the trace into a new thread" do
        root = nil
        child = nil

        Langsmith.trace("root", project: "proj", tenant_id: "tenant-x") do |parent|
          root = parent
          snapshot = described_class.capture
          Thread.new do
            described_class.with(snapshot) { Langsmith.trace("child") { |c| child = c } }
          end.join
        end

        expect(child.parent_run_id).to eq(root.id)
        expect(child.trace_id).to eq(root.trace_id)
        expect(child.session_name).to eq("proj")
        expect(child.tenant_id).to eq("tenant-x")
      end

      it "carries the trace into a new fiber" do
        root = nil
        child = nil

        Langsmith.trace("root") do |parent|
          root = parent
          snapshot = described_class.capture
          Fiber.new do
            described_class.with(snapshot) { Langsmith.trace("child") { |c| child = c } }
          end.resume
        end

        expect(child.parent_run_id).to eq(root.id)
        expect(child.trace_id).to eq(root.trace_id)
      end

      it "carries the trace onto a pre-existing pool worker" do
        root = nil
        child = nil

        with_warm_pool do |pool|
          Langsmith.trace("root") do |parent|
            root = parent
            snapshot = described_class.capture
            child = run_with_snapshot_in_pool(pool, snapshot) { Langsmith.trace("child") { |c| c } }
          end
        end

        expect(child.parent_run_id).to eq(root.id)
        expect(child.trace_id).to eq(root.trace_id)
      end

      it "restores the previous context after the block returns" do
        outer = Langsmith::Run.new(name: "outer")
        described_class.push(outer)
        snapshot = described_class.capture
        inner = Langsmith::Run.new(name: "inner")

        described_class.with(snapshot) { described_class.push(inner) }

        expect(described_class.current_run).to eq(outer)
      end

      it "restores the previous context after the block raises" do
        outer = Langsmith::Run.new(name: "outer")
        described_class.push(outer)
        snapshot = described_class.capture

        expect { described_class.with(snapshot) { raise "boom" } }.to raise_error("boom")
        expect(described_class.current_run).to eq(outer)
      end

      it "restores the previous context after an unbalanced push" do
        outer = Langsmith::Run.new(name: "outer")
        described_class.push(outer)
        snapshot = described_class.capture

        described_class.with(snapshot) { described_class.push(Langsmith::Run.new(name: "leaked")) }

        expect(described_class.run_stack).to eq([outer])
      end

      it "supports nested with blocks" do
        outer = Langsmith::Run.new(name: "outer")
        middle = Langsmith::Run.new(name: "middle")
        described_class.push(outer)
        snapshot = described_class.capture

        described_class.with(snapshot) do
          described_class.push(middle)
          described_class.with(described_class.capture) do
            described_class.push(Langsmith::Run.new(name: "inner"))
          end
          expect(described_class.current_run).to eq(middle)
        end

        expect(described_class.current_run).to eq(outer)
      end

      it "rejects arguments that are not snapshots" do
        [nil, "snapshot", { stack: [] }].each do |bad|
          expect { described_class.with(bad) { nil } }.to raise_error(ArgumentError)
        end
      end

      it "rejects a missing block" do
        expect { described_class.with(described_class.capture) }.to raise_error(ArgumentError)
      end

      it "installs an empty snapshot even in a thread that inherited a trace" do
        empty = described_class.capture
        active = nil

        Langsmith.trace("root") do
          Thread.new { described_class.with(empty) { active = described_class.active? } }.join
        end

        expect(active).to be false
      end
    end

    context "with native fiber storage" do
      before { tracing_enabled! }

      it_behaves_like "capture and with"
    end

    context "with the thread-local fallback" do
      before { tracing_enabled! }

      around do |example|
        Langsmith::Context::Storage.backend_override = :thread
        example.run
      ensure
        Langsmith::Context::Storage.backend_override = nil
      end

      it_behaves_like "capture and with"
    end

    describe "copy-on-write isolation" do
      it "does not let a child copy mutate the parent stack" do
        root = Langsmith::Run.new(name: "root")
        described_class.push(root)
        snapshot = described_class.capture

        Thread.new do
          described_class.with(snapshot) { described_class.push(Langsmith::Run.new(name: "child")) }
        end.join

        expect(described_class.run_stack).to eq([root])
      end

      it "does not let parent changes after capture affect the snapshot" do
        root = Langsmith::Run.new(name: "root")
        described_class.push(root)
        snapshot = described_class.capture
        described_class.push(Langsmith::Run.new(name: "later"))
        depth = nil

        Thread.new { described_class.with(snapshot) { depth = described_class.depth } }.join

        expect(depth).to eq(1)
      end

      it "does not expose its payload" do
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          described_class.push(Langsmith::Run.new(name: "root"))
          snapshot = described_class.capture

          expect(snapshot).not_to respond_to(:stack)
          expect(snapshot).not_to respond_to(:evaluation)
          expect(snapshot.inspect).not_to include("EvaluationScope")
        end
      end

      it "stores only the stack and evaluation scope" do
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          described_class.push(Langsmith::Run.new(name: "root"))
          snapshot = described_class.capture

          expect(snapshot.instance_variables).to contain_exactly(:@stack, :@evaluation)
        end
      end
    end

    describe "single context observation" do
      it "derives every inherited RunTree field from one observation" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        parent = Langsmith::Run.new(name: "parent", session_name: "proj", tenant_id: "tenant-x")
        described_class.push(parent)
        allow(parent).to receive(:finished?).and_return(false, true)
        child = nil

        Fiber.new { child = Langsmith::RunTree.new(name: "child").run }.resume

        expect(child.parent_run_id).to eq(parent.id)
        expect(child.trace_id).to eq(parent.trace_id)
        expect(child.session_name).to eq("proj")
        expect(child.tenant_id).to eq("tenant-x")
        expect(child.dotted_order).to start_with("#{parent.dotted_order}.")
      end
    end

    describe "balanced push and pop ownership" do
      it "restores an inherited live state instead of adopting it" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        root = Langsmith::Run.new(name: "root")
        described_class.push(root)
        fiber = Fiber.new do
          described_class.push(Langsmith::Run.new(name: "child"))
          described_class.pop
          Fiber.yield
          described_class.current_run
        end
        fiber.resume
        root.finish

        expect(fiber.resume).to be_nil
      end

      it "does not adopt an inherited prefix when popping without a matching push" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        first = Langsmith::Run.new(name: "first")
        described_class.push(first)
        described_class.push(Langsmith::Run.new(name: "second"))
        snapshot = described_class.capture

        described_class.with(snapshot) do
          fiber = Fiber.new do
            described_class.pop
            Fiber.yield
            described_class.current_run
          end
          fiber.resume
          first.finish

          expect(fiber.resume).to be_nil
        end
      end

      it "keeps multi-level push and pop balanced in an inherited fiber" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        first = Langsmith::Run.new(name: "first")
        second = Langsmith::Run.new(name: "second")
        described_class.push(first)
        tops = []
        fiber = Fiber.new do
          described_class.push(second)
          tops << described_class.current_run
          described_class.pop
          described_class.current_run
        end

        expect(fiber.resume).to eq(first)
        expect(tops).to eq([second])
      end
    end

    describe "atomic evaluation root run" do
      def bounded_pop(queue, seconds = 5)
        Timeout.timeout(seconds) { queue.pop }
      end

      def register_two_roots_interleaved
        tenant_read = Queue.new
        finish_a = Queue.new
        allow(Langsmith::Run).to receive(:new).and_wrap_original do |original, **kwargs|
          run = original.call(**kwargs)
          if kwargs[:tenant_id] == "tenant-a"
            allow(run).to receive(:tenant_id).and_wrap_original do |reader|
              tenant_read << true
              bounded_pop(finish_a)
              reader.call
            end
          end
          run
        end
        snapshot = described_class.capture

        thread_a = Thread.new do
          described_class.with(snapshot) { Langsmith::RunTree.new(name: "a", tenant_id: "tenant-a") }
        end
        bounded_pop(tenant_read)
        tree_b = Thread.new do
          described_class.with(snapshot) { Langsmith::RunTree.new(name: "b", tenant_id: "tenant-b") }
        end.value
        finish_a << true
        [thread_a.value, tree_b]
      end

      it "bounds cross-thread waits" do
        expect { bounded_pop(Queue.new, 0.01) }.to raise_error(Timeout::Error)
      end

      it "stores the root run id and tenant as one pair" do
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          Langsmith::Context::Engine.register_evaluation_root_run("run-1", "tenant-1")

          expect(Langsmith::Context::Engine.evaluation_root_run).to eq(%w[run-1 tenant-1])
          expect(described_class.evaluation_root_run_id).to eq("run-1")
          expect(described_class.evaluation_root_run_tenant_id).to eq("tenant-1")
        end
      end

      it "does not mix id and tenant from concurrent registrations" do
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          tree_a, tree_b = register_two_roots_interleaved
          pair = [described_class.evaluation_root_run_id, described_class.evaluation_root_run_tenant_id]

          expect([[tree_a.run.id, "tenant-a"], [tree_b.run.id, "tenant-b"]]).to include(pair)
        end
      end
    end

    describe "evaluation id isolation" do
      it "does not share mutable evaluation id strings" do
        experiment_id = +"exp"
        example_id = +"example"

        described_class.with_evaluation(experiment_id: experiment_id, example_id: example_id) do
          snapshot = described_class.capture
          experiment_id.replace("wrong-exp")
          example_id.replace("wrong-example")
          context = described_class.evaluation_context

          expect(context[:experiment_id]).to eq("exp")
          expect(context[:example_id]).to eq("example")
          expect(context.values).to all(be_frozen)
          expect { context[:example_id].replace("child") }.to raise_error(FrozenError)
          expect do
            described_class.with(snapshot) { described_class.evaluation_context[:example_id].replace("child") }
          end.to raise_error(FrozenError)
        end
      end

      it "does not share mutable root run id strings" do
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          run_id = +"run-1"
          tenant_id = +"tenant-1"
          Langsmith::Context::Engine.register_evaluation_root_run(run_id, tenant_id)
          run_id.replace("wrong-run")
          tenant_id.replace("wrong-tenant")
          pair = Langsmith::Context::Engine.evaluation_root_run

          expect(pair).to eq(%w[run-1 tenant-1])
          expect(pair).to all(be_frozen)
          expect { pair.last.replace("child") }.to raise_error(FrozenError)
          expect(described_class.evaluation_root_run_id).to eq("run-1")
          expect(described_class.evaluation_root_run_tenant_id).to eq("tenant-1")
        end
      end
    end

    describe "internal surface" do
      it "does not expose raw context state from Langsmith::Context" do
        expect(described_class).not_to respond_to(:current_state)
        expect(described_class).not_to respond_to(:register_evaluation_root_run)
        expect(described_class).not_to respond_to(:evaluation_root_run)
      end
    end

    describe "ownerless empty state" do
      it "does not retain the fiber that entered an empty context" do
        described_class.with_empty_context do
          state = Langsmith::Context::Storage.read

          expect(state.stack).to be_empty
          expect(state.owner).not_to equal(Fiber.current)
        end
      end

      it "passes an ownerless empty state to threads created in an empty context" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        inherited = nil
        described_class.with_empty_context do
          Thread.new { inherited = Langsmith::Context::Storage.read }.join
        end

        expect(inherited).not_to be_nil
        expect(inherited.stack).to be_empty
        expect(inherited.owner).to be_nil
      end

      it "writes an ownerless empty state from clear!" do
        described_class.push(Langsmith::Run.new(name: "root"))
        described_class.clear!

        expect(Langsmith::Context::Storage.read.owner).to be_nil
      end

      it "installs an empty snapshot as the canonical empty state" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        empty = described_class.capture
        inherited = nil
        described_class.with(empty) do
          Thread.new { inherited = Langsmith::Context::Storage.read }.join
        end

        expect(inherited).to equal(Langsmith::Context::Engine::EMPTY_STATE)
        expect(inherited.owner).to be_nil
      end

      it "writes the canonical empty state when popping the last run of an installed snapshot" do
        run = Langsmith::Run.new(name: "root")
        described_class.push(run)
        snapshot = described_class.capture

        described_class.with(snapshot) do
          described_class.pop

          expect(Langsmith::Context::Storage.read).to equal(Langsmith::Context::Engine::EMPTY_STATE)
        end
      end
    end

    describe "clear! return value" do
      it "returns nil" do
        described_class.push(Langsmith::Run.new(name: "root"))

        expect(described_class.clear!).to be_nil
      end
    end

    describe "stale inherited context guard" do
      before { tracing_enabled! }

      def other_fiber
        Fiber.new { :done }.tap(&:resume)
      end

      it "ignores an inherited run that has finished" do
        run = Langsmith::Run.new(name: "finished").finish
        stale = Langsmith::Context::State.new(stack: [run], owner: other_fiber, evaluation: nil)
        Langsmith::Context::Storage.write(stale)

        expect(described_class.current_run).to be_nil
        expect(Langsmith::Context::Storage.read).not_to eq(stale)
      end

      it "keeps an inherited run that is still active" do
        run = Langsmith::Run.new(name: "running")
        state = Langsmith::Context::State.new(stack: [run], owner: other_fiber, evaluation: nil)
        Langsmith::Context::Storage.write(state)

        expect(described_class.current_run).to eq(run)
        expect(Langsmith::Context::Storage.read).to eq(state)
      end

      it "ignores an inherited evaluation scope after it closes" do
        scope = Langsmith::Context::EvaluationScope.new(experiment_id: "exp", example_id: "ex")
        scope.close!
        state = Langsmith::Context::State.new(stack: [], owner: other_fiber, evaluation: scope)
        Langsmith::Context::Storage.write(state)

        expect(described_class.evaluating?).to be false
      end

      it "does not attach unrelated work to a lazily created pool worker's finished trace" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        with_pool do |pool|
          Langsmith.trace("trace-a") { future_value(pool) { :warm } }

          Langsmith.trace("trace-b") do |trace_b|
            child_parent = future_value(pool) { Langsmith.trace("unrelated", &:parent_run_id) }
            snapshot = described_class.capture
            attached = run_with_snapshot_in_pool(pool, snapshot) { Langsmith.trace("attached") { |c| c } }

            expect(child_parent).to be_nil
            expect(attached.parent_run_id).to eq(trace_b.id)
          end
        end
      end

      it "still links explicitly installed work after its parent finished" do
        root = nil
        snapshot = nil
        Langsmith.trace("root") do |parent|
          root = parent
          snapshot = described_class.capture
        end
        child = nil

        Thread.new do
          described_class.with(snapshot) { Langsmith.trace("follow-up") { |c| child = c } }
        end.join

        expect(child.parent_run_id).to eq(root.id)
        expect(child.trace_id).to eq(root.trace_id)
      end
    end

    describe "evaluation context" do
      it "inherits the evaluation context in a new thread with fiber storage" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        seen = nil
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          Thread.new { seen = described_class.evaluation_context }.join
        end

        expect(seen).to eq({ experiment_id: "exp", example_id: "ex" })
      end

      it "carries the evaluation context via capture and with" do
        seen = nil
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          snapshot = described_class.capture
          Thread.new { described_class.with(snapshot) { seen = described_class.evaluation_context } }.join
        end

        expect(seen).to eq({ experiment_id: "exp", example_id: "ex" })
      end

      it "registers a root run created in a child thread into the parent evaluation" do
        child_run = nil
        described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
          snapshot = described_class.capture
          Thread.new do
            described_class.with(snapshot) { child_run = Langsmith::RunTree.new(name: "root").run }
          end.join

          expect(described_class.evaluation_root_run_id).to eq(child_run.id)
        end
      end

      it "ignores inherited evaluation context after the evaluation ends" do
        skip "requires Fiber[] storage" unless native_fiber_storage?

        with_pool do |pool|
          described_class.with_evaluation(experiment_id: "exp", example_id: "ex") do
            Concurrent::Future.execute(executor: pool) { :warm }.wait
          end

          evaluating = true
          future = Concurrent::Future.execute(executor: pool) { evaluating = described_class.evaluating? }
          future.wait

          expect(evaluating).to be false
        end
      end
    end
  end
end
