# frozen_string_literal: true

RSpec.describe Langsmith::InMemoryBatchProcessor do
  subject(:processor) { described_class.new }

  it "exposes the BatchProcessor public interface" do
    interface = %i[start shutdown enqueue_create enqueue_update flush running?]
    missing = interface - described_class.public_instance_methods

    expect(missing).to be_empty
  end

  it "starts automatically when a run is enqueued" do
    expect(processor.running?).to be false

    processor.enqueue_create(Langsmith::Run.new(name: "run"))

    expect(processor.running?).to be true
  end

  it "records a run once across create and update" do
    run = Langsmith::Run.new(name: "run")

    processor.enqueue_create(run)
    processor.enqueue_update(run)

    expect(processor.runs).to eq([run])
  end

  it "records update-only runs" do
    run = Langsmith::Run.new(name: "run")

    processor.enqueue_update(run)

    expect(processor.runs).to eq([run])
  end

  it "keeps runs ordered by first enqueue" do
    first = Langsmith::Run.new(name: "first")
    second = Langsmith::Run.new(name: "second")

    processor.enqueue_create(second)
    processor.enqueue_create(first)
    processor.enqueue_update(second)

    expect(processor.runs).to eq([second, first])
  end

  it "ignores non-Run arguments" do
    processor.enqueue_create("not a run")
    processor.enqueue_update(Object.new)

    expect(processor.runs).to be_empty
  end

  it "keeps runs through flush and shutdown" do
    run = Langsmith::Run.new(name: "run")
    processor.enqueue_create(run)

    processor.flush
    processor.shutdown

    expect(processor.running?).to be false
    expect(processor.runs).to eq([run])
  end

  it "clears captured runs" do
    processor.enqueue_create(Langsmith::Run.new(name: "run"))

    processor.clear

    expect(processor.runs).to be_empty
  end

  it "returns a new array from #runs" do
    processor.enqueue_create(Langsmith::Run.new(name: "run"))

    processor.runs.clear

    expect(processor.runs.size).to eq(1)
  end

  it "is thread-safe" do
    threads = 10.times.map do |i|
      Thread.new { 20.times { |j| processor.enqueue_create(Langsmith::Run.new(name: "run-#{i}-#{j}")) } }
    end
    threads.each(&:join)

    expect(processor.runs.size).to eq(200)
  end

  describe "standalone loading" do
    def run_ruby(code)
      root = File.expand_path("../..", __dir__)
      IO.popen([RbConfig.ruby, "-Ilib", "-e", code], chdir: root, err: File::NULL, &:read)
    end

    it "can be required without requiring langsmith first" do
      code = <<~RUBY
        require "langsmith/in_memory_batch_processor"
        processor = Langsmith::InMemoryBatchProcessor.new
        processor.enqueue_update(nil)
        print processor.runs.inspect
      RUBY

      expect(run_ruby(code)).to eq("[]")
    end
  end
end
