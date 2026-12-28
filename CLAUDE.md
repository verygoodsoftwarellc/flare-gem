# Flare

Rails debugging/observability gem. Tracks requests, queries, jobs, cache, views, and more using OpenTelemetry.

## Architecture

Two pieces:

- **flare** (this repo) - Ruby gem installed in the user's Rails app. Instruments via OpenTelemetry, stores spans in local SQLite, flushes aggregated metrics to flare-web.
- **flare-web** - Hosted Rails app at flare.am. Receives metrics, manages projects/auth, provides the CLI auth flow.

## Environment Behavior

The gem behaves differently per environment:

| | Development | Production | Test |
|---|---|---|---|
| **Spans** (local SQLite) | ON | OFF | OFF |
| **Metrics** (aggregated, sent to flare-web) | ON | ON | OFF |
| **Dashboard UI** (`/flare`) | auto-mounted | not mounted | auto-mounted |

### Spans (Development only)

Spans are detailed trace data (every SQL query, cache hit, view render, etc.) stored in a local SQLite database at `db/flare.sqlite3`. The `SQLiteExporter` writes spans via the OTel `BatchSpanProcessor`. Spans are auto-pruned based on `retention_hours` (default: 24h) and `max_spans` (default: 10,000). This is too expensive for production.

The dashboard at `/flare` reads from this SQLite database to show requests, jobs, queries, cache, views, HTTP calls, mail, and exceptions with waterfall visualizations.

### Metrics (All environments except test)

Metrics are lightweight aggregated counters computed from spans in-memory. The `MetricSpanProcessor` (an OTel span processor) extracts metrics from every span as it finishes, bucketed by minute into a `MetricStorage` (thread-safe `Concurrent::Map`). Categories:

- **web** - HTTP requests (namespace=web, service=rails, target=controller#action or `Flare.transaction_name`, operation=status class)
- **job** - Root consumer spans (namespace=job, service=`messaging.system` such as active_job/sidekiq, target=job class, operation=`code.function`, else span name (`perform` when `Flare.transaction_name` sets the target))
- **db** - Database queries (namespace=db, service=sqlite/postgresql/etc, target=table, operation=SELECT/INSERT/etc)
- **http** - Outgoing HTTP calls (namespace=http, service=host, target=VERB+path, operation=status class). Paths default to `*` to prevent cardinality explosion; see HTTP Metrics Path Config below.
- **cache** - `cache_*.active_support` spans (namespace=cache, service=store such as redis/memcache/solid_cache, target and operation=read.hit/read.miss/write/delete/exist.hit/exist.miss/fetch_hit)
- **view** - `render_*.action_view` spans (namespace=view, service=actionview, target=template path with anything up to `app/views/` stripped, operation=template/partial/collection/layout)

The `MetricFlusher` drains the storage every 60s and the `MetricSubmitter` posts gzipped JSON to `POST {url}/api/metrics` with `Authorization: Bearer {FLARE_KEY}`. Only runs if both `url` and `key` are configured.

- **queue** - How long work waited before a process picked it up (namespace=queue, service=process type from `Configuration#process_type`, target=job queue or blank, operation=`request`/`job`). Not from spans: `QueueTime::Middleware` (first in the stack, reads `X-Request-Start`, or `X-Queue-Start` without it), `QueueTime::ActiveJobSubscriber` and `QueueTime::SidekiqMiddleware` record it as the work starts, and apps call `Flare.record_queue_time` for other job runners. The ingest Worker works out `slow_count` from the buckets, so the gem never decides what's too long.

Web, job and queue metrics also send `latency_buckets` (counts in the 17 fixed buckets of `MetricCounter::LATENCY_EDGES_MS`, trailing zeros dropped, adding up exactly to `count`) and `max_ms`. Other namespaces send neither. Such a counter's count is its buckets' sum, so a drain racing a request can't send a mismatch; a count added without buckets drops the pair for that metric.

### Errors (off until the server turns them on)

Error tracking is inert unless the last `/api/rules` response said `error_tracking: true`. `ErrorTracker` gets errors from `Rails.error` (subscribed after initializers), `Flare.report(e, handled: true, context: {})`, and failed web/job spans whose exception the reporter didn't see (`ErrorTracker::SpanExceptionCapture` is prepended to the OTel SDK span to keep the exception object). Each exception object counts once. Fingerprint = class + top 3 app frames, file and method only (`error_fingerprint.rb`). An error that was never raised gets the frames of whoever reported it. Counts flush with metrics as namespace `error` rows (service = class, target = fingerprint, operation = where, error_count = unhandled), max 100 fingerprints per flush. One sample per new fingerprint waits (max 20); the rules poll asks for URLs with `Flare-Error-Samples`, then `ErrorUploader` PUTs to R2 and POSTs `/api/errors`. `config.ignore_errors` is the one ignore list for both errors and metrics; its defaults include Honeybadger-style noise (routing errors, `RecordNotFound`, …). Sample messages go through `ErrorMessage` per `config.error_messages`: `:filtered` (default) keeps values and takes out secret and PII shapes (reusing `ExportFilter` for URLs, auth and `filter_parameters` pairs); `:strict` keeps only plain words and code. Both collapse inspect output to `#<Class>`.

### Heartbeats

`Flare.heartbeat` POSTs one beat per run to `{url}/api/heartbeats` and never raises into the job. It sends nothing when Flare or metrics are off or `url`/`key` is missing. See README → Heartbeats for statuses, retries and schedule options.

### Fork Safety

`MetricSpanProcessor` detects forking (Puma workers, Passenger, etc.) inline on every span end, so only while metrics are on. When `$$` changes, it calls `Flare.after_fork` which restarts the `MetricFlusher` timer thread and the rules poll, and resets the error tracker. Same pattern as Flipper.

## Setup Flow (CLI + flare-web)

Users run `bundle exec flare setup` from their Rails app root. The command does three things:

### 1. Authentication (OAuth-style flow with flare-web)

- Generates a PKCE code challenge (`state`, `code_verifier`, `code_challenge`)
- Starts a local TCP server on a random port (127.0.0.1)
- Opens the browser to `flare.am/cli/authorize?state=...&port=...&code_challenge=...`
- User logs in / authorizes on flare-web
- flare-web redirects back to the local TCP server at `/callback?state=...&code=...`
- CLI verifies state matches, then exchanges the auth code for a token via `POST flare.am/api/cli/exchange` (sending `code` + `code_verifier`)
- User chooses where to save the `FLARE_KEY` token: `.env` file, Rails credentials, or print to stdout

### 2. Create initializer

Writes `config/initializers/flare.rb` with commented config options (retention, max spans, database path, ignore patterns, subscribe patterns).

### 3. Update .gitignore

Adds `.env` and `/db/flare.sqlite3*` to `.gitignore` if not already present.

## Key Configuration

- `FLARE_KEY` - API key for metrics submission (set via env var or Rails credentials at `flare.key`)
- `FLARE_URL` - Base URL for Flare's API (defaults to `https://ingest.flare.am`, overridable via env var or credentials at `flare.url`)
- `FLARE_HOST` - Used only by the CLI for the auth flow (defaults to `https://flare.am`)
- `FLARE_DEBUG` - Set to `1` to enable debug logging

The engine loads `FLARE_KEY` from Rails credentials automatically if the env var isn't set (see `engine.rb` initializer `flare.defaults`).

### HTTP Metrics Path Config

Outgoing HTTP paths default to `VERB *` per host to prevent high-cardinality metric keys (e.g., slug-based URLs). Users opt-in to path detail per host via `HttpMetricsConfig` DSL with `allow` (use `normalize_path`) and `map` (custom replacement). First match wins. Built-in defaults track `/api/metrics` on `flare.am` and `ingest.flare.am`, and the adapter paths on `www.flippercloud.io`. User config merges with defaults (never replaces).

```ruby
Flare.configure do |config|
  config.http_metrics do |http|
    http.host "api.stripe.com" do |h|
      h.allow %r{/v1/customers}       # tracked, auto-normalized
      h.allow %r{/v1/charges}
      h.map %r{/v1/connect/[\w-]+/transfers}, "/v1/connect/:account/transfers"  # custom normalization
    end
    http.host "api.github.com", :all   # track all paths, auto-normalized
  end
end
```

See `lib/flare/http_metrics_config.rb` for implementation.

## Engine Initialization Order

The `Flare::Engine` runs initializers in a specific order:

1. `flare.defaults` (before `load_config_initializers`) - loads `FLARE_KEY` from Rails credentials if not in ENV
2. `flare.static_assets` - serves `/flare-assets` from engine's `public/` directory
3. `flare.opentelemetry` (before `build_middleware_stack`) - configures OTel SDK and instrumentations so Rack/ActionPack middleware gets inserted
4. `flare.routes` (before `add_routing_paths`) - auto-mounts engine at `/flare` in development/test
5. `config.after_initialize` - subscribes to any `subscribe_patterns` the app's initializers added, starts the rules poll and the `MetricFlusher`, and subscribes to `Rails.error` (after user initializers have run so config is applied)

## OTel Instrumentations

Auto-configured instrumentations:
- `Rack` - HTTP requests (ignores `/flare` paths and user-configured ignore patterns)
- `Net::HTTP` - outgoing HTTP calls
- `ActiveSupport` - notifications (SQL, cache, mailer)
- `ActionPack` - controller actions (if ActionController is defined)
- `ActionView` - view rendering (if ActionView is defined)
- `ActiveJob` - background jobs (if ActiveJob is defined)
- `Redis` - Redis commands with their statements (cut down by `RedisStatementProcessor`), when `opentelemetry-instrumentation-redis` is loaded at boot
- `Sidekiq` - Sidekiq jobs named after the worker class, when `opentelemetry-instrumentation-sidekiq` is loaded at boot

`use_all` also installs any other OTel instrumentation loaded before `flare.opentelemetry` runs.

Additionally subscribes to specific `ActiveSupport::Notifications` patterns: `sql.active_record`, `instantiation.active_record`, `cache_*.active_support`, `deliver.action_mailer`, `process.action_mailer`, and any custom prefixes (default: `app.*`).

## Custom Instrumentation

Users instrument their code with `ActiveSupport::Notifications.instrument("app.whatever")` using the `app.` prefix. Works in all environments. In dev, Flare auto-subscribes and creates spans. In production, it's essentially a no-op unless the user adds custom subscribers.

## CLI

`exe/flare` - entry point. Commands: `setup`, `connect`, `doctor`, `status`, `requests`, `request`, `nplus1`, `version`, `help`.

`--force` flag on setup re-runs auth even if `FLARE_KEY` exists in `.env`.

`requests`, `request` and `nplus1` read the local spans database read-only and take `--json` and `--db PATH`; `requests` and `nplus1` also take `--last N` (default 10).

## Development

```
bundle install
rake test
```

Tests use Minitest. The test helper loads core library classes directly without Rails to keep unit tests fast. Use `RAILS_VERSION` env var to test against different Rails versions.

## Releasing

1. Bump `lib/flare/version.rb` and merge to `main`.
2. Create the release from anywhere: `gh release create vX.Y.Z --target <merge-sha> --title vX.Y.Z --generate-notes`. No checkout of `main` needed. `rake release` or pushing a `vX.Y.Z` tag also works.
3. The new tag runs `.github/workflows/release.yml`, which builds the gem, checks the tag matches `Flare::VERSION`, publishes it to RubyGems via trusted publishing, and attaches the `.gem` to the GitHub Release (creating it with generated notes if it doesn't exist yet). Edit the notes on GitHub if needed.

`CHANGELOG.md` just points to GitHub Releases — don't maintain it by hand.

## File Structure

- `lib/flare.rb` - main module, OTel configuration, notification subscriptions
- `lib/flare/engine.rb` - Rails engine (routes, initializers, middleware)
- `lib/flare/configuration.rb` - all config options and environment defaults
- `lib/flare/cli.rb` - CLI command router
- `lib/flare/cli/setup_command.rb` - setup/auth flow
- `lib/flare/cli/doctor_command.rb`, `status_command.rb` - setup checks and current configuration
- `lib/flare/cli/requests_command.rb`, `request_command.rb`, `nplus1_command.rb` - read local spans from the terminal (shared options in `local_spans.rb`)
- `lib/flare/sqlite_exporter.rb` - OTel span exporter that writes to SQLite
- `lib/flare/http_metrics_config.rb` - per-host HTTP path allow/map DSL for metrics cardinality control
- `lib/flare/metric_span_processor.rb` - OTel span processor that extracts metrics
- `lib/flare/metric_storage.rb` - thread-safe in-memory metric aggregation
- `lib/flare/metric_flusher.rb` - background timer that drains and submits metrics
- `lib/flare/metric_submitter.rb` - HTTP client for posting metrics to flare-web
- `lib/flare/export_filter.rb` - filter_parameters and SQL masking for exported traces
- `lib/flare/sql_mask.rb` - one-pass scan that takes the values out of a SQL statement
- `lib/flare/store_statement.rb` - shape of Redis and MongoDB statements with values taken out
- `lib/flare/redis_statement_processor.rb` - applies that shape to Redis spans as they start
- `lib/flare/error_tracker.rb` - error counts, dedupe, held samples, the on/off gate, Rails.error subscriber
- `lib/flare/error_fingerprint.rb`, `error_sample.rb`, `error_uploader.rb` - fingerprints, scrubbed samples, R2 upload + notify
- `lib/flare/error_message.rb` - cleans sample messages (`:filtered` or `:strict`)
- `lib/flare/source_location.rb` - finds app code location that triggered a span
- `app/` - Rails engine controllers/views for the dashboard UI
- `config/routes.rb` - engine routes (requests, jobs, spans by category)
