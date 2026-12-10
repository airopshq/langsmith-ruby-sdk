# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `Langsmith::Context.capture` and `Langsmith::Context.with(snapshot)` to carry the run stack and evaluation context
  into another thread, fiber or thread-pool task on every supported Ruby version.
- Automatic trace and evaluation context inheritance for new threads, fibers and fiber-based libraries on Ruby 3.2+
  (fiber storage). Inherited contexts are ignored once stale, so a reused thread-pool worker does not attach later
  work to a long-finished trace.

### Changed

- `Langsmith::Context.run_stack` now returns a frozen array.
- `Langsmith::Context.evaluation_context` returns a frozen hash whose `:experiment_id` and `:example_id` values are
  frozen copies (for Strings), so mutating the returned hash or a caller's id string cannot change the shared
  evaluation state.
- `Langsmith::Context.set_evaluation_root_run_id` and `set_evaluation_root_run_tenant_id` are now no-ops outside
  `Langsmith::Context.with_evaluation` (previously they wrote thread-local values). `RunTree` registers the root run
  automatically inside `Langsmith::Evaluation.run`, so callers normally do not call these setters.
- On Ruby 3.2+ the context is stored in fiber storage instead of `Thread.current[]`, so new threads and fibers inherit
  it automatically. Ruby 3.1 keeps the `Thread.current[]` fallback and needs `capture`/`with` to share context.

### Fixed

- Trace context is no longer lost in new threads and fibers (#21): children started with `Thread.new`, `Fiber.new` or
  a fiber-based library now keep the parent run, trace, project and tenant on Ruby 3.2+, and `capture`/`with` does
  this on every supported Ruby version (it is the only way on 3.1). The batch processor's worker and flush threads no
  longer inherit the caller's trace.

## [0.5.0] - 2026-12-10

### Added

- `Client#list_datasets` (`GET /api/v1/datasets`), `#read_dataset` (`GET /api/v1/datasets/{id}` or `?name=`),
  `#create_dataset` (`POST /api/v1/datasets`) and `#delete_dataset` (`DELETE /api/v1/datasets/{id}`).
- Example filters on `Client#list_examples` (`example_ids:`, `as_of:`, `splits:`, `metadata:`), plus `#read_example`
  (`GET /api/v1/examples/{id}`), `#create_example` (`POST /api/v1/examples`) and `#update_example`
  (`PATCH /api/v1/examples/{id}`).
- `Client#list_projects` (`GET /api/v1/sessions`) and `#read_project` (`GET /api/v1/sessions/{id}` or `?name=`) for
  projects and experiments (an experiment is a project with a reference dataset).
- `Client#list_runs` (`POST /api/v1/runs/query`), following the response cursor internally.
- `Client#list_feedback` (`GET /api/v1/feedback`).
- All `list_*` methods page through the API internally: `limit: nil` returns every row, `limit: n` at most n.
- An explicitly empty array filter (for example `run_ids: []` or `example_ids: []`) returns `[]` without a request, and
  `limit: 0` does the same; a negative `limit:` raises `ArgumentError`.
- Array query parameters are sent as repeated parameters (`id=a&id=b`), which is what the LangSmith API expects.
- `Langsmith.capture_runs`, which traces through the real `RunTree` path into an in-memory batch processor
  (`Langsmith::InMemoryBatchProcessor`) and returns the live runs in start order. Runs that start and finish while the
  capture is active are recorded in memory only: they are never sent over the network, and the capture never creates
  or touches the real processor. It works without an API key, supports nesting and threads, persists configuration
  changes made by the block, and needs no stubbing of `Langsmith.trace`.
- `require "langsmith/testing"` with `Langsmith::Testing::RSpec` (`langsmith_runs`, around every example) and
  `Langsmith::Testing::Minitest` (`langsmith_runs`, captured from `before_setup` before superclass setup through
  `after_teardown`).
- `Run#set_token_usage` (and `RunTree#set_token_usage`) accepts `input_token_details:`, `output_token_details:`,
  `input_cost:`, `output_cost:`, `total_cost:`, `input_cost_details:` and `output_cost_details:`, mirroring the
  Python SDK's `UsageMetadata` schema for cache/reasoning token breakdowns and costs.
- `embedding` run type: `Langsmith.trace(..., run_type: "embedding")` and
  `Run.new(name: "embed", run_type: "embedding")` no longer raise `ArgumentError`. `Run::VALID_RUN_TYPES` now matches
  LangSmith's `RunTypeEnum`.
- `Langsmith.trace(process_outputs:)` and `RunTree#execute(process_outputs:)` accept a callable that formats the
  block's return value into the outputs Hash (for example, an LLM run returning a domain object). It runs only when
  the block did not set outputs explicitly.

### Changed

- `BatchProcessor` now sends at most `batch_size` runs per `batch_ingest` call instead of one huge request per tenant,
  and on a retryable failure it requeues the failed chunk plus the remaining unsent chunks without attempting them in
  that flush pass. A non-positive or unset `batch_size` still sends the group as a single batch. `max_pending_entries`
  now defaults to 10,000 entries (previously unlimited); set `LANGSMITH_MAX_PENDING_ENTRIES` (a positive integer) or
  `config.max_pending_entries` to change it, and set `config.max_pending_entries = nil` to disable the cap (the
  environment variable cannot express `nil`). This is a behavior change: when the cap is reached the SDK drops
  buffered entries to stay under it (entries still in the queue go first), which is not necessarily the oldest run. A
  traced run normally adds two entries (a create and an update).

### Fixed

- `BatchProcessor` no longer retries a batch forever when LangSmith rejects it with a non-retryable status (`400`,
  `401`, `403`, `404`, `409`, `413`, `422`, ...) or an unexpected serialization error. Those batches are attempted
  once, dropped, and logged once, while network errors, timeouts, `408`, `429` and `5xx` responses are still retried.
- `Client#list_examples` now pages through the dataset instead of returning only the API's first page: with
  `limit: nil` it returns every example (previously the first 100), `limit: n` returns at most n examples in total
  (`limit > 100` no longer fails with 422), and `offset:` is the starting offset. `Langsmith::Evaluation.run` stops
  silently truncating datasets at 100 examples as a result.
- `Client#create_feedback` rounds `Float` scores to 4 decimal places, which is all LangSmith accepts, half to even
  like the Python SDK, and sends a rounded `-0.0` as `0.0`. `Integer` scores, booleans and `nil` are unchanged, and
  `score: false` / `value: false` are now sent instead of being dropped from the payload.
- Retries are now actually applied: `retry_statuses` (429, 500, 502, 503, 504) was configured but never used, because
  `Faraday::RetriableResponse` was missing from the retry middleware's exception list. Idempotent requests (GET,
  DELETE) are retried up to `max_retries`, and the read-only runs query (`POST /api/v1/runs/query`) is retried too.
  Write requests (`POST /api/v1/feedback`, run ingestion, dataset/example/experiment creation) are still attempted
  exactly once, and an exhausted retry still raises `APIError` with the last status code and body. Retry delays
  (including a server-sent `Retry-After`) are capped at 30 seconds; a longer `Retry-After` is not retried at all and
  surfaces the original response.
- Pagination no longer loops when the API returns the same cursor twice, and a page of an unexpected shape now raises
  `APIError` instead of `TypeError` or a silently empty result.
- `Run#set_token_usage` now merges into `extra.metadata.usage_metadata` instead of replacing it, so details and costs
  written directly or by an earlier call are no longer wiped. A call with no token counts no longer writes
  `total_tokens: 0`. An explicit `total_tokens:` wins; a call with input/output counts recomputes `total_tokens` from
  the merged counts, and a call with neither keeps the stored total (filling it in only when missing but counts are
  known). Empty detail hashes are no longer written, and nested detail values are deep-copied.
- Outputs set explicitly in the block (`run.outputs = ...`, `RunTree#set_outputs`) are no longer overwritten with
  `{ result: block_value }` when the trace finishes, while the block's return value is still returned. (#16)

## [0.4.1] - 2026-11-10

### Changed

- Update gem metadata and changelog links after moving the repository to the AirOps GitHub organization.

### Fixed

- Mirror user-supplied `metadata` (from `Langsmith.trace(metadata:)` / `Run#add_metadata`) into `extra.metadata` during serialization. The LangSmith UI Metadata panel and Threads detection read run metadata from `extra.metadata` (Python-SDK convention); previously, user metadata was only emitted at top-level `metadata`, so it didn't appear in the UI and thread-grouping keys (`session_id` / `thread_id` / `conversation_id`) weren't detected. Top-level `metadata` is still emitted for backwards compatibility, and keys set by `set_model` / `set_token_usage` / `set_streaming_metrics` continue to win on conflict.

## [0.4.0] - 2026-02-17

### Added

- Multi-tenant evaluation support with `tenant_id` parameter in `ExperimentRunner`
- Context tracking for evaluation root run tenant ID
- Tenant ID propagation to dataset, experiment, and feedback API calls

### Changed

- Improved experiment cleanup with ensure block in `ExperimentRunner#run`

## [0.3.2] - 2026-02-11

### Fixed

- Pin `connection_pool` to ~> 2.5 (`connection_pool` >= 3.0 requires Ruby >= 3.2, breaking installs on Ruby 3.1)

## [0.3.1] - 2026-02-11

### Fixed

- Pin `connection_pool` to 2.5.5 (3.0.2 was yanked from RubyGems, breaking installs on Ruby 3.1)

## [0.3.0] - 2026-02-11

### Added

- Evaluation module and `ExperimentRunner` for running experiments against datasets
- Evaluator protocol with support for custom evaluators in `ExperimentRunner`
- `Client#create_feedback` for submitting evaluation feedback (`POST /api/v1/feedback`)
- `Client#read_run` for fetching run details (`GET /api/v1/runs/:run_id`)
- Evaluation API methods: `list_examples`, `create_experiment`, `close_experiment`
- Evaluation context wired into run creation
- Root run ID tracking in evaluation context and `RunTree`
- `reference_example_id` and `session_id` attributes on `Run`

### Fixed

- Retry with delay for `read_run` after flush for reliable evaluation reads
- Graceful error handling separating user block errors from evaluator errors
- Root run ID read before `with_evaluation` clears it

## [0.2.0] - 2025-12-21

### Added

- `max_pending_entries` configuration option to limit buffer size and prevent unbounded memory growth
- Configurable via `LANGSMITH_MAX_PENDING_ENTRIES` environment variable

### Changed

- Improved BatchProcessor thread safety with dedicated mutexes for pending arrays and flush operations
- Better error logging in BatchProcessor with stack traces for debugging
- Run data is now serialized on the calling thread to ensure correct state capture

### Removed

- **BREAKING**: Removed `Langsmith::Traceable` module - use `Langsmith.trace` block-based API instead

## [0.1.1] - 2025-12-21

### Added

- Per-trace `project` parameter to override the default project at runtime
- Child traces automatically inherit project from parent (enforced)

## [0.1.0] - 2025-12-21

### Added

- Initial release of the LangSmith Ruby SDK
- Block-based tracing with `Langsmith.trace`
- Automatic parent-child trace linking for nested traces
- Thread-safe batch processing with background worker
- Thread-local context for proper isolation in concurrent environments
- Multi-tenant support with per-trace `tenant_id` override
- Token usage tracking with `set_token_usage`
- Model metadata with `set_model`
- Streaming metrics with `set_streaming_metrics`
- Event tracking with `add_event`
- Configurable via environment variables or programmatic configuration
- Automatic retry with exponential backoff for failed API requests
- Graceful shutdown with `at_exit` hook

### Run Types

- `chain` - A sequence of operations
- `llm` - LLM API calls
- `tool` - Tool/function executions
- `retriever` - Document retrieval operations
- `prompt` - Prompt template rendering
- `parser` - Output parsing operations

[Unreleased]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.3.2...v0.4.0
[0.3.2]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/airopshq/langsmith-ruby-sdk/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/airopshq/langsmith-ruby-sdk/releases/tag/v0.1.0

