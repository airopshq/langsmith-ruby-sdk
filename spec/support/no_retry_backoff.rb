# frozen_string_literal: true

# faraday-retry backoff sleeps through `Kernel#sleep` on the middleware instance itself, so
# stubbing `Kernel.sleep` does not stop it. Stub the middleware instead to keep retry specs instant.
module NoRetryBackoff
  # Records every backoff the middleware would have slept; use `retry_sleeps` to assert on it.
  def no_retry_backoff
    allow(Faraday::Retry::Middleware).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap do |middleware|
        allow(middleware).to receive(:sleep) { |seconds| retry_sleeps << seconds }
      end
    end
  end

  def retry_sleeps
    @retry_sleeps ||= []
  end
end

RSpec.configure { |config| config.include NoRetryBackoff }
