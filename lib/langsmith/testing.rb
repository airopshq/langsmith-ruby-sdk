# frozen_string_literal: true

require_relative "../langsmith"

module Langsmith
  # Optional test-framework integrations for {Langsmith.capture_runs}.
  #
  # Load it explicitly, it is not required by `require "langsmith"`:
  #
  #   require "langsmith/testing"
  #
  # This file does not require RSpec or Minitest; include only the helper that
  # matches the framework you already use.
  module Testing
    # Wraps every example in an in-memory capture.
    #
    # @example Group-level include
    #   RSpec.configure { |config| config.include Langsmith::Testing::RSpec }
    #
    #   RSpec.describe "my code" do
    #     it "captures runs" do
    #       Langsmith.trace("op") { 1 }
    #       expect(langsmith_runs.map(&:name)).to eq(["op"])
    #     end
    #   end
    #
    # @example Metadata-scoped include
    #   RSpec.configure { |config| config.include Langsmith::Testing::RSpec, :langsmith }
    #
    #   RSpec.describe "my code", :langsmith do
    #     # langsmith_runs is available here
    #   end
    module RSpec
      # Registers an around hook on the including example group.
      # @param base [Module] the example group the module is included into
      # @return [void]
      def self.included(base)
        base.around do |example|
          Langsmith.capture_runs do |processor|
            @__langsmith_capture = processor
            example.run
          end
        end
      end

      # Returns the runs captured so far in the current example.
      # @return [Array<Run>]
      def langsmith_runs
        @__langsmith_capture ? @__langsmith_capture.runs : []
      end
    end

    # Wraps every test in an in-memory capture.
    #
    # The capture starts in `before_setup` before superclass setup runs, so traces
    # made by `super` are captured, and stops in `after_teardown`, even when
    # setup or the test raises.
    #
    # @example
    #   class MyTest < Minitest::Test
    #     include Langsmith::Testing::Minitest
    #
    #     def test_captures_runs
    #       Langsmith.trace("op") { 1 }
    #       assert_equal ["op"], langsmith_runs.map(&:name)
    #     end
    #   end
    module Minitest
      # Starts a capture before superclass/framework setup runs, so traces made
      # by `super` are captured too.
      # @return [void]
      def before_setup
        @__langsmith_capture = Langsmith::Capture.start
        super
      end

      # Stops the capture after teardown, even when the test or teardown raises.
      # @return [void]
      def after_teardown
        super
      ensure
        capture = @__langsmith_capture
        @__langsmith_capture = nil
        Langsmith::Capture.stop(capture) if capture
      end

      # Returns the runs captured so far in the current test.
      # @return [Array<Run>]
      def langsmith_runs
        @__langsmith_capture ? @__langsmith_capture.runs : []
      end
    end
  end
end
