# frozen_string_literal: true

# faraday-retry backoff sleeps through `Kernel#sleep` on the middleware instance itself, so
# stubbing `Kernel.sleep` does not stop it. Stub the middleware instead to keep retry specs instant.
module NoRetryBackoff
  def no_retry_backoff
    allow(Faraday::Retry::Middleware).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |middleware| allow(middleware).to receive(:sleep) }
    end
  end
end

RSpec.configure { |config| config.include NoRetryBackoff }
