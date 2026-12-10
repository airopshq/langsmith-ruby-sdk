# frozen_string_literal: true

require "minitest"
require "langsmith/testing"

RSpec.configure do |config|
  config.include Langsmith::Testing::RSpec, :langsmith
end

RSpec.describe Langsmith::Testing do
  describe "RSpec helper" do
    context "when included in a group" do
      include described_class::RSpec

      it "runs the example inside a capture" do
        Langsmith.trace("hello") { 1 }

        expect(langsmith_runs.map(&:name)).to eq(["hello"])
      end

      it "returns runs recorded so far" do
        Langsmith.trace("first") { 1 }
        Langsmith.trace("second") { 1 }

        expect(langsmith_runs.map(&:name)).to eq(%w[first second])
      end
    end

    context "when included through :langsmith metadata", :langsmith do
      it "runs the example inside a capture" do
        Langsmith.trace("meta") { 1 }

        expect(langsmith_runs.map(&:name)).to eq(["meta"])
      end
    end
  end

  describe "Minitest helper" do
    let(:test_class) do
      Class.new(Minitest::Test) do
        include Langsmith::Testing::Minitest

        def test_passes
          Langsmith.trace("mt") { 1 }
          @seen_names = langsmith_runs.map(&:name)
          assert_equal ["mt"], @seen_names
        end

        def test_fails
          @active_during_test = Langsmith::Capture.active?
          raise "boom"
        end
      end
    end

    it "runs a passing test inside a capture" do
      test = test_class.new(:test_passes)
      result = test.run

      expect(result.passed?).to be true
      expect(test.instance_variable_get(:@seen_names)).to eq(["mt"])
      expect(Langsmith::Capture.active?).to be false
    end

    it "stops the capture when the test fails" do
      test = test_class.new(:test_fails)
      result = test.run

      expect(result.passed?).to be false
      expect(test.instance_variable_get(:@active_during_test)).to be true
      expect(Langsmith::Capture.active?).to be false
    end
  end

  describe "loading" do
    def run_ruby(code)
      root = File.expand_path("../..", __dir__)
      IO.popen([RbConfig.ruby, "-Ilib", "-e", code], chdir: root, err: File::NULL, &:read)
    end

    it "does not define Langsmith::Testing from require langsmith" do
      output = run_ruby('require "langsmith"; print defined?(Langsmith::Testing).inspect')

      expect(output).to eq("nil")
    end

    it "does not load RSpec or Minitest from require langsmith/testing" do
      code = 'require "langsmith/testing"; print [defined?(RSpec), defined?(Minitest)].inspect'

      expect(run_ruby(code)).to eq("[nil, nil]")
    end
  end
end
