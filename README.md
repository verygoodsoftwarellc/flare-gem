# Flare — App Monitoring

Light up what's slowing you down. [flare.am](https://flare.am)

App monitoring for Rails. Captures requests, queries, jobs, cache, views, HTTP calls, mail, and exceptions in development with a waterfall visualization dashboard. Sends lightweight aggregated metrics in production.

## Features

- **HTTP Requests** - Track all incoming requests with status codes, durations, and controller actions
- **Background Jobs** - Monitor ActiveJob processing with queue names and execution times
- **Database Queries** - See all SQL queries with the source location that triggered them
- **Cache Operations** - Track cache reads, writes, hits, and misses
- **View Rendering** - Monitor template and partial rendering times
- **HTTP Client Calls** - See outgoing HTTP requests to external services
- **Email Delivery** - Track ActionMailer sends with recipients and subjects
- **Exceptions** - View errors with full stacktraces

Each span shows a waterfall visualization of child operations, making it easy to understand request timing and identify bottlenecks.

## Installation

Add Flare to your Gemfile:

```ruby
gem "flare"
```

The local development dashboard uses SQLite to store spans. If your app doesn't already have `sqlite3` in its Gemfile, add it to the development group:

```ruby
group :development do
  gem "sqlite3"
end
```

Then run:

```bash
bundle install
flare setup
```

The setup command will:

1. Authenticate with flare.am to configure metrics
2. Create a config initializer with sensible defaults
3. Update .gitignore
4. Offer to connect Claude Code, Codex and Grok Build (formerly Cursor) to [Flare's MCP server](#mcp-server)

Start your Rails server and visit `/flare` to see the dashboard.

### Manual Configuration

If you prefer to skip the setup wizard, just add the gem and visit `/flare` in development. The dashboard works out of the box with no configuration needed.

To enable metrics, set `FLARE_KEY` in your environment (get one at [flare.am](https://flare.am)).

### CLI Commands

`flare` is for the app you're in. [`flare-cli`](https://github.com/verygoodsoftwarellc/flare-cli) is for your Flare account, from anywhere.

```bash
flare setup    # Authenticate and configure Flare
flare doctor   # Check your setup for issues
flare status   # Show current configuration
flare requests # List recent requests from local development spans
flare request  # Show one request's timeline from local development spans
flare nplus1   # Find queries repeated within recent requests from local development spans
```

`flare requests` reads the local spans database, so you or a coding agent can make a request and check its duration and query count without opening `/flare`:

```bash
$ bundle exec flare requests --last 2
2026-10-27T20:14:03.412-04:00  GET     200       48.2ms    12 queries  /posts  PostsController#index  4bf92f3577b34da6a3ce929d0e0e4736
2026-10-27T20:13:41.087-04:00  GET     404        3.0ms     1 queries  /posts/9  PostsController#show  0af7651916cd43dd8448eb211c80319c
```

`flare request <trace_id>` shows what one of those requests did, in order, with the code that ran each query:

```bash
$ bundle exec flare request 4bf92f3577b34da6a3ce929d0e0e4736
GET /posts  200  48.2ms  PostsController#index
Started 2026-10-27T20:14:03.412-04:00  12 queries

   offset  duration
    1.2ms     0.4ms  sql.active_record: SELECT "posts".* FROM "posts"  app/controllers/posts_controller.rb:5
    2.1ms     0.2ms  sql.active_record: SELECT "users".* FROM "users" WHERE "users"."id" = ?  app/views/posts/index.html.erb:3
```

`flare nplus1` checks recent requests for the same query running more than once, ignoring the values bound to it, and names the code that ran it. Add `--last N` to check more or fewer requests than the default 10:

```bash
$ bundle exec flare nplus1
GET /posts  200  48.2ms  PostsController#index  4bf92f3577b34da6a3ce929d0e0e4736
  10x     2.3ms  SELECT "users".* FROM "users" WHERE "users"."id" = ?
     10x  app/views/posts/index.html.erb:3
```

All three commands take `--json` for machine-readable output and `--db PATH` if you changed `database_path`.

### MCP server

Ask your AI assistant about your app in production: which endpoints got slower, which jobs fail the most, what changed in the last deploy. Flare's MCP server is at:

```
https://flare.am/mcp
```

`flare setup` offers to add it to Claude Code, Codex and the Grok Build editor (formerly Cursor). To add it yourself, or for Claude on the web and desktop, VS Code and other clients, see [the setup page](https://flare.am/docs/mcp). You sign in to Flare the first time each one connects.

### Coding agents

Add something like this to your app's `AGENTS.md` or `CLAUDE.md` so coding agents (Claude Code, Codex, Grok Build) use these commands:

```markdown
## Checking performance

Flare records every request in development. After changing a controller, view or query, make the request, then:

- `bundle exec flare requests --last 1 --json` shows its duration, query count and trace_id
- `bundle exec flare nplus1 --last 1 --json` shows any query it ran more than once, with the code that ran it
- `bundle exec flare request <trace_id> --json` shows every query in order, when you need the full timeline
```

No Flare account or network access needed.

## Configuration

All configuration is optional. Flare works out of the box with sensible defaults.

```ruby
Flare.configure do |config|
  # Enable or disable Flare (default: true)
  config.enabled = true

  # How long to keep spans in hours (default: 24)
  config.retention_hours = 24

  # Maximum number of spans to store (default: 10000)
  config.max_spans = 10_000

  # Path to the SQLite database (default: db/flare.sqlite3)
  config.database_path = Rails.root.join("db", "flare.sqlite3").to_s

  # Ignore specific requests (receives a Rack::Request, return true to ignore)
  config.ignore_request = ->(request) {
    request.path.start_with?("/health")
  }

  # Exceptions Flare ignores (see below)
  config.ignore_errors << "MyApp::RetryLaterError"

  # How error messages are cleaned before they're sent (see below)
  config.error_messages = :filtered

  # Subscribe to custom notification prefixes (default: ["app."])
  config.subscribe_patterns << "mycompany."

  # The deployed revision, shown as deploy markers on your charts
  # (default: FLARE_REVISION, then your platform's commit variable, a
  # REVISION file, or git rev-parse HEAD)
  config.revision = ENV["MY_BUILD_SHA"]

  # Send CPU, memory, swap and disk use (see below) (default: true)
  config.system_metrics_enabled = true

  # Paths whose disks are reported (default: / and your app's root)
  config.system_metrics_disks = ["/", "/data"]

  # What this host is called in Flare, on its system metrics, errors and traces
  # (default: FLARE_HOSTNAME, then Heroku's DYNO, Render's
  # RENDER_INSTANCE_ID, Kamal's container without its version, like
  # shop-web@203.0.113.10, Fly's process group and machine, like
  # web@e784e9e7c64658, then the system hostname)
  config.hostname = "web-1"
end
```

### System metrics

With metrics on, Flare sends what the machine your app runs on is using once a minute: CPU, memory, swap and each disk in `config.system_metrics_disks`, except a read-only one with nothing free, like the system image Heroku mounts at `/`. One process per host sends them, whichever holds a lock file in the tmp dir, so ten Puma workers and a Sidekiq process on one server report it once. If that process exits, another takes over within a minute.

In a container with a CPU or memory limit (Docker, Kubernetes, Heroku), the numbers are against that limit, since that's where it gets throttled or killed. CPU also reports how often the container was throttled. Memory leaves out file cache the kernel can drop, the way `docker stats` and Kubernetes count it. A container without limits (Kamal and Docker by default) reports its own CPU and memory against the whole host's, the way `docker stats` does, so apps sharing a box each show their own share; disks are the host's. On a plain server, it's the whole host. Linux only; macOS sends disks alone.

If [`flare-cli agent`](https://github.com/verygoodsoftwarellc/flare-cli#host-metrics-agent) is installed on the same server with the same key, project and environment, the app leaves host metrics to it while it's delivering them, so the server shows up once, under the agent's name. Anything the agent doesn't send, like a disk in `config.system_metrics_disks` it doesn't watch, is still sent, under that name. If the agent stops, the app picks the host back up within a minute, or within a few if the agent can't reach Flare. `FLARE_SYSTEM_METRICS=0` turns them off in the app entirely.

Heroku's one-off dynos (`heroku run`, Scheduler, release phase and builds) don't send system metrics, since each run would show up as a new host. Their requests, jobs, errors and traces are still sent.

### Queue time

Before your app runs a request or a job, it waits for a free process. Flare records how long, by process type, so you can tell "the code is slow" from "there aren't enough processes". It's on whenever metrics are, and shows on your environment's Web and Jobs pages.

- **Requests** need a proxy that says when each one arrived, in an `X-Request-Start` header, or `X-Queue-Start` when that's the only one. Heroku, Fly, Render, kamal-proxy and Thruster send it. For nginx, add this next to your `proxy_pass`:

  ```nginx
  proxy_set_header X-Request-Start "t=${msec}";
  ```

  Fly's starts at its edge, so it includes the trip to your app. Time spent uploading a request's body (as Puma measures it) isn't counted, and neither is a start that's in the future or over 5 minutes ago.
- **Jobs** are measured from when they were queued or, if they were scheduled for later, due. That works with Active Job on Rails 7.1 or newer, on any backend, and with Sidekiq, which counts scheduled jobs and retries from when it moves them to their queue.

Each process records waits under its own type: the Procfile entry on Heroku (`worker`), the process group on Fly, the role in Kamal, or the service name on Render and Railway. Anywhere else a web server is `web` and anything else running jobs is `worker`. To name it yourself, set `FLARE_PROCESS_TYPE`, or:

```ruby
Flare.configure do |config|
  config.process_type = "mailer"
end
```

Do that for a Kamal role with a hyphen: `low-priority` shows up as `priority`, since nothing says where the app's name ends and the role starts.

For a job runner Flare doesn't measure, like plain Resque, Shoryuken or your own, record it as each job starts:

```ruby
Flare.record_queue_time(queue: "low", enqueued_at: job.created_at)
```

`enqueued_at` is when the job was queued or, if that's later, due: a `Time` or seconds since the epoch. Leave out jobs Flare already counts: Sidekiq's, and Active Job's on Rails 7.1 or newer.

Resque doesn't keep when a job was queued, so pass it along. It also ends each job's process before metrics are sent, so flush them there:

```ruby
class ResizeImage
  @queue = :low

  def self.perform(image_id, enqueued_at)
    Flare.record_queue_time(queue: @queue, enqueued_at: enqueued_at)
    # ...
  ensure
    Flare.force_flush
  end
end

Resque.enqueue(ResizeImage, image.id, Time.now.to_f)
```

### Ignored errors

`config.ignore_errors` is the one list of exceptions Flare ignores: they don't count as failures in metrics and don't become errors. A subclass of a listed class is ignored too. A span that ends with one still counts toward throughput and duration, just not the error rate, and traces still record the exception. A request that returns a 5xx always counts as failed.

The defaults cover noise (routing errors, `ActiveRecord::RecordNotFound`, invalid authenticity tokens, malformed params and the like, see `Flare::Configuration::DEFAULT_IGNORE_ERRORS`) and control flow: a GoodJob job with `perform_limit` or `perform_throttle` raises `GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError` (or its subclass `ThrottleExceededError`) to wait its turn, then retries.

Add your own, remove a default, or replace the list:

```ruby
config.ignore_errors << "MyApp::RetryLaterError"
config.ignore_errors.delete("ActiveRecord::RecordNotFound")  # count missing records again
config.ignore_errors = []  # count every exception
```

### Reporting errors

Flare picks up errors from requests, jobs and `Rails.error` on its own. Report one you rescued with `Flare.report`:

```ruby
rescue Stripe::APIError => error
  Flare.report(error)
```

It counts as handled. Pass `handled: false` for a failure your app didn't recover from, like a job that ran out of retries.

An error you build but never raise, like `Flare.report(PaymentMissing.new("no payment"))`, has no backtrace, so Flare places it where it was reported.

### Error messages

Flare sends one sample of each new error to flare.am, with its message cleaned first. `config.error_messages` picks how:

- `:filtered` (default) keeps the message and takes out what looks like a secret or personal data: logins and filtered query values in URLs, auth headers, `key=value` pairs your `filter_parameters` cover, emails, phone numbers, card numbers, SSNs, public IP addresses, tokens and keys, Postgres row values, and quoted text with a space in it (like `'Jane Smith'`). `Hyper returned HTTP 502` and `got 'Unsubscribe'` stay as they are. A name that isn't quoted can still get through, as it can with other error trackers.
- `:strict` keeps only plain words and code (class names, symbols, the missing method's name) and replaces every other token with `?`, so no value is sent: `Hyper returned HTTP ?`.

In both, an object's inspect output keeps only its class (`#<TCPSocket>`), and params are sent as names and types only.

```ruby
config.error_messages = :strict
```

## Heartbeats

Wrap a recurring job and Flare sees how long it takes and whether it raised. Exceptions are reported as a failed run, then re-raised. A `return`, `break` or `next` out of the block still counts as a run; an `Interrupt`, `exit` or killed thread sends no beat.

```ruby
Flare.heartbeat("Backup", every_minutes: 1440, grace_minutes: 15) { run_backup }
Flare.heartbeat("Digest", cron: "0 9 * * 1-5", time_zone: "America/New_York") { send_digest }
```

In an existing Flare environment with Heartbeats available, the first beat registers the schedule. Without `grace_minutes:`, a run is missed once it is a tenth of the time between runs late (for a cron, the shortest gap among its next few runs), from a minute to an hour. Later beats leave it alone. Edit it under Running Smoothly → Heartbeats. To watch for a missing first run, create the heartbeat there first.

For a job that signals success explicitly, call `Flare.heartbeat("Backup")` after success. This returns true on receipt and false if disabled or delivery fails. The block form returns the job result. Each beat is one synchronous POST through the configured metrics transport with two-second open, read and write timeout settings, one per run. A beat is retried twice, half a second then a second apart, after a connection error or 5xx; a 4xx is not. A failed beat never fails the job. It sends the job name, the status (ok or fail), the duration, the exception's class and its message cleaned as `config.error_messages` says (see [Error messages](#error-messages), cut to 255 characters), and any schedule options with the usual project, environment and client headers.

## Custom Instrumentation

Flare automatically captures Rails internals, but you can also instrument your own code. Use `ActiveSupport::Notifications.instrument` with an `app.` prefix:

```ruby
# In your application code
ActiveSupport::Notifications.instrument("app.geocoding", address: address) do
  geocoder.lookup(address)
end

ActiveSupport::Notifications.instrument("app.stripe.charge", amount: 1000) do
  Stripe::Charge.create(amount: 1000, currency: "usd")
end

ActiveSupport::Notifications.instrument("app.send_sms", to: phone) do
  twilio.messages.create(to: phone, body: message)
end
```

This works in all environments - in production it's essentially a no-op, in development Flare automatically captures and displays it.

### Custom Notification Prefixes

By default, Flare subscribes to notifications starting with `app.`. You can add additional prefixes:

```ruby
Flare.configure do |config|
  config.subscribe_patterns << "mycompany."
  config.subscribe_patterns << "external_service."
end
```

## How It Works

Flare uses [OpenTelemetry](https://opentelemetry.io/) for instrumentation. It automatically configures:

- `OpenTelemetry::Instrumentation::Rack` - HTTP requests
- `OpenTelemetry::Instrumentation::ActiveSupport` - Notifications (SQL, cache, mail)
- `OpenTelemetry::Instrumentation::ActionPack` - Controller actions
- `OpenTelemetry::Instrumentation::ActionView` - View rendering
- `OpenTelemetry::Instrumentation::ActiveJob` - Background jobs
- `OpenTelemetry::Instrumentation::Net::HTTP` - Outgoing HTTP calls
- `OpenTelemetry::Instrumentation::Redis` - Redis commands, when your app loads `opentelemetry-instrumentation-redis` at boot
- `OpenTelemetry::Instrumentation::Sidekiq` - Sidekiq jobs, when your app loads `opentelemetry-instrumentation-sidekiq` at boot

Spans are stored in a local SQLite database (`db/flare.sqlite3` by default) and automatically pruned based on retention settings.

### What leaves your app

Traces leave your app only while someone has started tracing an operation in Flare, for an hour at most. Each trace rule says which requests to keep: SLO failures (slow or errored, the default), errors only, or all requests, optionally narrowed by method, path, query param, status or duration. Your app checks those when each request ends and drops the requests it doesn't keep, so they're never uploaded.

Captured traces go through your app's `config.filter_parameters` before upload, including query strings, along with a default list of common credential names. SQL statements have their values replaced with `?`, Redis statements keep the command and the key's first segment, MongoDB commands keep their structure with values masked, URLs lose their userinfo and fragments, and mail recipients, subjects, job arguments and exception contents are left out. Cache keys keep only their leading word. Each trace also carries the host name. Metrics carry names (controller, job, table, operation, host), not values, plus your app's deployed revision (usually a git SHA) so Flare can mark deploys. Your local development database and dashboard keep the full values, except Redis arguments, which aren't kept anywhere.

Error tracking sends nothing until Flare turns it on for the environment. Then each error that isn't ignored is counted in your metrics by its class, a fingerprint, where it happened (such as the controller action or job) and whether it was handled. The first time a process sees an error's fingerprint, it also sends at most one sample, if Flare accepts it: the class, the message cleaned as `config.error_messages` says (see [Error messages](#error-messages)), the cause's class and cleaned message, the backtrace (files, line numbers and method names), when and where it happened, the route, the names and types of the request's params (not their values), the trace id, the host name, the Ruby and Flare versions, and your deployed revision.

Heartbeats are sent only when you call `Flare.heartbeat`: the job name, the status, the duration when you pass a block, the exception's class and cleaned message when it raises, and any schedule options you pass.

Every metrics, rules, trace, error and heartbeat request your app sends to Flare also carries the process's host name and id, its platform, and the Ruby and Flare versions.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake test` to run the tests.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/verygoodsoftwarellc/flare-gem.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
