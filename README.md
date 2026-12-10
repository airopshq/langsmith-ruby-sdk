# LangSmith Ruby SDK

A Ruby SDK for [LangSmith](https://smith.langchain.com/) tracing, experiments, and evaluations.

## Installation

Add this line to your application's Gemfile:

```ruby
gem 'langsmith-sdk'
```

And then execute:

```bash
bundle install
```

Or install it yourself as:

```bash
gem install langsmith-sdk
```

## Configuration

Set up your LangSmith credentials via environment variables:

```bash
export LANGSMITH_API_KEY=ls_...
export LANGSMITH_TRACING=true
export LANGSMITH_PROJECT=my-project   # optional, defaults to "default"
export LANGSMITH_TENANT_ID=tenant-123 # optional, for multi-tenant scenarios
```

Or configure programmatically:

```ruby
Langsmith.configure do |config|
  config.api_key = "ls_..."
  config.tracing_enabled = true
  config.project = "my-project"
  config.tenant_id = "tenant-123" # optional, for multi-tenant scenarios
end
```

### Delivery and failed sends

Traces are buffered and sent in batches. Transient failures — network errors, timeouts, `408`, `429` and `5xx`
responses — are retried by putting the runs back in the buffer for a later flush pass. Batches rejected for a
deterministic reason (for example `400`, `401`, `403`, `404`, `409`, `413`, `422`, or a run that cannot be serialized)
are attempted once, dropped, and logged once with a `[Langsmith] Dropped N runs ...` line, because retrying them would
fail forever.

Each `batch_ingest` request carries at most `batch_size` runs (default `100`); a non-positive or unset `batch_size`
sends the group as a single batch, as before. `max_pending_entries` defaults to `10,000` buffered entries (queue plus
pending; a traced run normally adds two entries, a create and an update). When the cap is reached the SDK drops
buffered entries to stay under it (entries still in the queue go first), which is not necessarily the oldest run.
Override it with `LANGSMITH_MAX_PENDING_ENTRIES` (a positive integer) or `config.max_pending_entries`. Set
`config.max_pending_entries = nil` to disable the cap; the environment variable cannot express `nil`.

## Usage

### Block-based Tracing

```ruby
require "langsmith"

result = Langsmith.trace("my_operation", run_type: "chain") do |run|
  run.add_metadata(user_id: "123")

  # Your code here
  response = call_llm(prompt)

  response
end
```

### Recording Outputs

By default the block's return value is recorded as `{ result: value }`, and the
block's value is always returned to your code unchanged:

```ruby
result = Langsmith.trace("my_operation") { call_llm(prompt) }
# outputs recorded as { result: <response> }
```

Set outputs explicitly when you want to control what is uploaded. Explicit
outputs win, and the block's value is still returned:

```ruby
Langsmith.trace("llm_call", run_type: "llm") do |run|
  response = call_llm(prompt)
  run.outputs = { message: { role: "assistant", content: response.text } }
  response # still returned to the caller
end
```

Or pass `process_outputs:` to format the return value. It is called only when
the block did not set outputs, and never when the block raises:

```ruby
Langsmith.trace("llm_call", run_type: "llm", process_outputs: ->(response) {
  { message: { role: "assistant", content: response.text } }
}) do
  call_llm(prompt)
end
```

A Hash returned by `process_outputs` is recorded unchanged. Returning `nil`, a
`Run`, or a `RunTree` records no outputs; any other value is wrapped as
`{ result: value }`. If it raises a `StandardError`, the error is not re-raised
and the run is not marked as errored: the block's value is still returned, the
outputs are replaced with an `ls_error` marker, and a warning is written to
stderr. Other exceptions propagate.

### Nested Traces

Traces automatically nest when called within other traces:

```ruby
Langsmith.trace("parent_chain", run_type: "chain") do
  # This will be a child of parent_chain
  Langsmith.trace("child_llm_call", run_type: "llm") do
    call_openai(prompt)
  end

  # Another child
  Langsmith.trace("child_tool", run_type: "tool") do
    search_database(query)
  end
end
```

## Concurrency (threads, fibers, thread pools)

On Ruby 3.2+ trace context lives in fiber storage, so work started in a new
`Thread` or `Fiber` sees the current trace automatically. The same applies to
fibers created lazily by a library, such as an external `Enumerator` (which
inherits the context at its first `next`, not when it is constructed). Children
link to the right parent run, trace, project and tenant:

```ruby
Langsmith.trace("request", project: "my-project") do
  Thread.new { Langsmith.trace("background_job") { do_work } }.join
  Fiber.new { Langsmith.trace("worker_fiber") { do_work } }.resume
end
```

On Ruby 3.1 there is no fiber storage and threads/fibers never inherit context.
Carry it explicitly with `Langsmith::Context.capture` and
`Langsmith::Context.with`, which work on every supported Ruby version:

```ruby
snapshot = Langsmith::Context.capture # inside a trace

Thread.new do
  Langsmith::Context.with(snapshot) do
    Langsmith.trace("background_job") { do_work } # child of the captured trace
  end
end.join
```

Thread pools (concurrent-ruby, the ActiveJob async adapter, and similar) reuse
their worker threads, so a worker can retain the context of whatever trace
created it. Capture per task and install it inside the worker:

```ruby
pool = Concurrent::FixedThreadPool.new(4)

snapshot = Langsmith::Context.capture
pool.post do
  Langsmith::Context.with(snapshot) do
    Langsmith.trace("pooled_job") { do_work }
  end
end
```

An inherited context is ignored once it goes stale: when the trace's current
run has finished or its evaluation has ended, the worker sees an empty context
and starts a new root trace instead of attaching to a long-finished one. A
snapshot installed with `Context.with` is never treated as stale, so work that
continues after its parent finished still links correctly. A child cannot
change its parent's run stack or evaluation ids. Evaluation root-run
registration is shared on purpose, so the runner still sees a root run started
in a child thread.

## Run Types

Supported run types:
- `"chain"` - A sequence of operations
- `"llm"` - LLM API calls
- `"tool"` - Tool/function executions
- `"retriever"` - Document retrieval operations
- `"embedding"` - Embedding model calls
- `"prompt"` - Prompt template rendering
- `"parser"` - Output parsing operations

## Per-Trace Project Override

You can override the project for specific traces at runtime:

```ruby
# Override project for a specific trace (and its children)
Langsmith.trace("operation", project: "my-special-project") do
  # This trace goes to "my-special-project"

  # Nested traces inherit project from parent automatically
  Langsmith.trace("child") do
    # Also goes to "my-special-project"
  end
end
```


## Multi-Tenant Support

For multi-tenant scenarios, you can set a global tenant ID or override it per-trace:

### Global Configuration

```ruby
Langsmith.configure do |config|
  config.tenant_id = "tenant-123"
end

# All traces will use tenant-123
Langsmith.trace("operation") do
  # ...
end
```

### Per-Trace Override

```ruby
# Override tenant for a specific trace (and its children)
Langsmith.trace("operation", tenant_id: "tenant-456") do
  # This trace goes to tenant-456

  # Nested traces inherit tenant_id from parent
  Langsmith.trace("child") do
    # Also goes to tenant-456
  end
end
```

The SDK automatically batches traces by tenant ID, so traces for different tenants are sent in separate API requests with the appropriate `X-Tenant-Id` header.

## Token Usage Tracking

Track token usage for LLM calls:

```ruby
Langsmith.trace("openai_call", run_type: "llm") do |run|
  response = openai_client.chat(parameters: { model: "gpt-4", messages: messages })

  # Set model info (displayed in LangSmith UI)
  run.set_model(model: "gpt-4", provider: "openai")

  # Set token usage from API response
  run.set_token_usage(
    input_tokens: response["usage"]["prompt_tokens"],
    output_tokens: response["usage"]["completion_tokens"],
    total_tokens: response["usage"]["total_tokens"]
  )

  # Add additional metadata
  run.add_metadata(finish_reason: response.dig("choices", 0, "finish_reason"))

  response.dig("choices", 0, "message", "content")
end
```

### Token details and costs

Cache reads, reasoning tokens and costs can be recorded too (the keys mirror the Python SDK's
`UsageMetadata` schema):

```ruby
Langsmith.trace("openai_call", run_type: "llm") do |run|
  response = openai_client.chat(parameters: { model: "gpt-4o", messages: messages })
  usage = response["usage"]

  run.set_token_usage(
    input_tokens: usage["prompt_tokens"],
    output_tokens: usage["completion_tokens"],
    input_token_details: {
      cache_read: usage.dig("prompt_tokens_details", "cached_tokens")
    },
    output_token_details: {
      reasoning: usage.dig("completion_tokens_details", "reasoning_tokens")
    },
    input_cost: 0.0025,
    output_cost: 0.0100,
    total_cost: 0.0125,
    input_cost_details: {
      cache_read: 0.0005
    },
    output_cost_details: {
      reasoning: 0.0010
    }
  )

  response.dig("choices", 0, "message", "content")
end
```

Rules:

- Calls merge: previously recorded values are kept unless the new call sets them.
- A `nil` keyword means "not given" and leaves the existing value untouched.
- `total_tokens`: an explicit value wins. A call that gives `input_tokens:` or `output_tokens:` recomputes
  `total_tokens` from the merged counts; a call that gives neither keeps the stored total, filling it in only when
  it is missing but counts are known.
- Costs (`input_cost`, `output_cost`, `total_cost`) are passed through as given; the SDK never derives them. When
  `total_cost` is omitted, the LangSmith server computes it from `input_cost` + `output_cost` (it does not split a
  total into per-side costs).
- Detail hashes (`input_token_details`, `output_token_details`, `input_cost_details`, `output_cost_details`) merge
  key by key; `nil` entries inside them are ignored.

## Evaluations (Datasets + Experiments)

Run your app against a LangSmith dataset and attach evaluator feedback to each traced example run:

```ruby
require "langsmith"

summary = Langsmith::Evaluation.run(
  dataset_id: "dataset-uuid",
  experiment_name: "qa-baseline-v1",
  description: "First baseline on FAQ dataset",
  metadata: { model: "gpt-4", prompt_version: 3 },
  evaluators: {
    correctness: lambda { |outputs:, reference_outputs:, inputs:, run:|
      predicted = outputs[:answer].to_s.strip.downcase
      expected = reference_outputs[:answer].to_s.strip.downcase

      {
        score: predicted == expected ? 1.0 : 0.0,
        value: predicted,
        comment: "question=#{inputs[:question]} run_id=#{run[:id]}"
      }
    },
    has_answer: ->(outputs:, **) { outputs[:answer].to_s.empty? ? 0.0 : 1.0 }
  }
) do |example|
  # Wrap each dataset example in a trace so feedback can attach to the run.
  Langsmith.trace("qa_inference", run_type: "chain", inputs: example[:inputs]) do
    answer = MyApp.answer(example[:inputs][:question])
    { answer: answer }
  end
end

pp summary
```

### Evaluator Contract

Each evaluator receives keyword arguments:
- `outputs:` your block return value
- `reference_outputs:` `example[:outputs]` from the dataset
- `inputs:` `example[:inputs]` from the dataset
- `run:` the LangSmith run hash for the traced example

Evaluator return values:
- `Numeric` -> used as `score`
- `true` / `false` -> converted to `1.0` / `0.0`
- `Hash` -> expected keys: `:score`, `:value`, `:comment`
- `nil` -> skip feedback creation for that evaluator

If one evaluator raises, the others still run. If your example block raises, the example is marked failed and the experiment continues.

### Evaluation Summary

`Langsmith::Evaluation.run` returns:
- `:experiment_id`
- `:total`
- `:succeeded`
- `:failed`
- `:results` (per-example `:example_id`, `:run_id`, `:status`, `:error`, `:feedback`)

## Datasets, Examples, Projects, Runs and Feedback

`Langsmith.client` also exposes the dataset, example, project (session), run and feedback endpoints directly. The
method names mirror the Python SDK, everything is keyword arguments, and responses are plain hashes with Symbol keys.
Every method takes `tenant_id:`, which falls back to `Langsmith.configuration.tenant_id` (sent as the `X-Tenant-Id`
header). The `list_*` methods page through the API internally: `limit: nil` returns everything, `limit: n` at most n.
An explicitly empty array filter (`run_ids: []`, `example_ids: []`, ...) returns `[]` without a request, as does
`limit: 0`; a negative `limit:` raises `ArgumentError`.

```ruby
client = Langsmith.client

# Read a dataset by id or exact name (APIError 404 when missing), or list matching datasets.
dataset = client.read_dataset(dataset_name: "faq-golden-v1")
found = client.list_datasets(dataset_name: "faq-golden-v1").first # nil when missing
client.list_datasets(dataset_name_contains: "faq-", limit: 5)

# Create and delete a dataset. Metadata is sent as `extra.metadata` (Python SDK convention) and
# comes back on read as `dataset[:metadata]`.
created = client.create_dataset(name: "faq-golden-v2", description: "FAQ regression set",
                                metadata: { owner: "evals" })
client.delete_dataset(dataset_id: created[:id])
```

Examples page through the whole dataset, and `as_of:` reads it as of a dataset version or timestamp:

```ruby
all_examples = client.list_examples(dataset_id: dataset[:id])                    # every example
client.list_examples(dataset_id: dataset[:id], as_of: Time.now - 86_400, limit: 10, offset: 20)
client.list_examples(dataset_id: dataset[:id], example_ids: [id_a, id_b], splits: ["test"])

example = client.create_example(dataset_id: dataset[:id], inputs: { question: "..." },
                                outputs: { answer: "..." }, metadata: { source: "faq" },
                                split: "test")
client.update_example(example_id: example[:id], outputs: { answer: "..." })
client.read_example(example_id: example[:id])
```

An experiment is a project with a `reference_dataset_id`. Look one up by name, then read its runs and feedback:

```ruby
experiment = client.read_project(project_name: "qa-baseline-v1-1a2b3c4d", include_stats: true)
experiment[:run_count]      # => 25  (include_stats: true)
experiment[:feedback_stats] # => { correctness: { ... }, ... }

root_runs = client.list_runs(project_id: experiment[:id], is_root: true)
failed = client.list_runs(project_id: experiment[:id], is_root: true, error: true, limit: 1)
feedback = client.list_feedback(run_ids: root_runs.map { |run| run[:id] }, feedback_key: "correctness")
```

`read_dataset` and `read_project` raise `Langsmith::Client::APIError` with `status_code == 404` when the id or exact
name does not exist; their `list_*` counterparts return `[]`.

## Testing

`Langsmith.capture_runs` captures every run traced inside the block in memory and returns them as live
`Langsmith::Run` objects. It uses the real tracing path (`Langsmith.trace` → `RunTree`), so parenting, `trace_id`,
`dotted_order`, project and tenant inheritance are exactly what they are in production. Runs whose start and end both
happen while the capture is active are only recorded in memory: they are never sent over the network, even when real
tracing is configured, and the capture itself never creates or touches the real `BatchProcessor`. It works with
tracing disabled and without an API key.

```ruby
runs = Langsmith.capture_runs do
  Langsmith.trace("parent", run_type: "chain") do
    Langsmith.trace("child", run_type: "llm") { "answer" }
  end
end

runs.map(&:name)                 # => ["parent", "child"]  (start order: parent before child)
parent, child = runs
child.parent_run_id == parent.id # => true
child.trace_id == parent.id      # => true
child.outputs                    # => { result: "answer" }

# Runs are live objects, so they show their final state.
parent.finished?                 # => true
parent.end_time                  # => 2026-... (set when the block returned)
parent.metadata                  # => {} (anything added with run.add_metadata is merged here)
```

The returned array is ordered by start time (parents before children, siblings in start order). Because the runs are
the same objects the tracer mutates, `end_time`, `outputs`, `error`, metadata and tags reflect their final values for
every run that finished inside the block.

Captures are process-wide: runs from any thread go to the active capture while the block runs, so join your threads
inside the block. Two captures running in different threads also see each other's runs; this is a test helper, not
something to use in production. A run whose start happens while the capture is active but whose end (or later events)
happens after the block returns, for example from a thread you did not join, is returned unfinished; those later
events go to whatever processor is active at that point, possibly the real one, which may then be created. Captures
nest too: an inner `capture_runs` returns only its own runs, while every enclosing capture also receives them.

Exceptions from the block propagate. To test an error path, rescue the error inside the block so the run is still
recorded:

```ruby
runs = Langsmith.capture_runs do
  Langsmith.trace("risky") { raise "boom" }
rescue RuntimeError
  nil
end

runs.first.error # => "RuntimeError: boom\n..."  (or just match with include("boom"))
```

`Langsmith.flush` and `Langsmith.shutdown` are no-ops inside the block and captured runs are kept. The capture never
replaces or mutates the configuration or the real batch processor: once the block ends, `tracing_enabled?` and
`batch_processor` go back to reading the configuration and the real processor, so state is restored. Changes the
block makes on purpose (for example `Langsmith.configure` or `Langsmith.reset_configuration!`) persist after the
block.

### RSpec and Minitest helpers

`require "langsmith/testing"` adds optional integrations. It does not require RSpec or Minitest itself.

For RSpec, include the helper in an example group (or globally, optionally scoped to `:langsmith` metadata). Each
example runs inside a capture and `langsmith_runs` returns the runs captured so far:

```ruby
require "langsmith/testing"

RSpec.configure { |config| config.include Langsmith::Testing::RSpec, :langsmith }

RSpec.describe "my feature", :langsmith do
  it "traces the operation" do
    MyFeature.call

    expect(langsmith_runs.map(&:name)).to eq(["my_feature"])
  end
end
```

For Minitest, include the helper in your test class. The capture starts in `before_setup` and stops in
`after_teardown`, even when the test fails:

```ruby
require "langsmith/testing"

class MyFeatureTest < Minitest::Test
  include Langsmith::Testing::Minitest

  def test_traces_the_operation
    MyFeature.call

    assert_equal ["my_feature"], langsmith_runs.map(&:name)
  end
end
```

## Examples

See [`examples/LLM_TRACING.md`](examples/LLM_TRACING.md) for comprehensive examples including:

- Basic LLM calls with token usage
- Streaming responses
- Multi-step chains (RAG)
- OpenAI and Anthropic integrations
- Error handling and retries
- Multi-tenant tracing
- Per-trace project overrides
- Dataset experiments and evaluations (see section above)

## Development

After checking out the repo, run `bundle install` to install dependencies. Then, run `bundle exec rspec` to run the tests.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
