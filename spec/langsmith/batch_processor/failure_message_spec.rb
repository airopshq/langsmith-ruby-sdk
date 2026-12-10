# frozen_string_literal: true

RSpec.describe Langsmith::BatchProcessor::FailureMessage do
  describe ".tenant_label" do
    it "returns (default) for nil and empty tenants" do
      expect(described_class.tenant_label(nil)).to eq("(default)")
      expect(described_class.tenant_label("")).to eq("(default)")
    end

    it "returns the tenant when it can be converted" do
      expect(described_class.tenant_label("tenant-x")).to eq("tenant-x")
    end

    it "returns (unavailable) when conversion fails" do
      tenant_class = Class.new do
        def to_s
          raise "cannot convert"
        end
      end

      expect(described_class.tenant_label(tenant_class.new)).to eq("(unavailable)")
    end
  end
end
