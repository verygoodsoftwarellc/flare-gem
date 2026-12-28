# frozen_string_literal: true

require_relative "flare/version"
require_relative "flare/configuration"

require "opentelemetry/sdk"

require "json"
require_relative "flare/http_transport"
require_relative "flare/client_headers"
require_relative "flare/source_location"
require_relative "flare/metric_key"
require_relative "flare/metric_storage"
require_relative "flare/metric_span_processor"
require_relative "flare/redis_statement_processor"
require_relative "flare/metric_flusher"
require_relative "flare/queue_time"
require_relative "flare/backoff_policy"
require_relative "flare/metric_submitter"
require_relative "flare/recording_batch_span_processor"
require_relative "flare/lifecycle"

require_relative "flare/slo_manager"
require_relative "flare/sampler"
require_relative "flare/marker"
require_relative "flare/web_marker_subscriber"
require_relative "flare/filtering_span_processor"
require_relative "flare/upload_url_pool"
require_relative "flare/trace_exporter"
require_relative "flare/rule_manager"
require_relative "flare/trace_health_reporter"
require_relative "flare/system_metrics/reporter"
require_relative "flare/error_tracker"
require_relative "flare/error_uploader"
require_relative "flare/error_message"

module Flare
  class Error < StandardError; end

  MISSING_PARENT_ID = "0000000000000000"
  TRANSACTION_NAME_ATTRIBUTE = "flare.transaction_name" unless const_defined?(:TRANSACTION_NAME_ATTRIBUTE)

  module_function

  def configuration
    @configuration ||= Configuration.new
  end

  def configure
    yield(configuration) if block_given?
  end

  # Tells Flare a scheduled job ran. With a block, it reports how long the
  # block took, and whether it raised (then re-raises). Schedule
  # options make the heartbeat on its first beat; later beats leave it alone.
  def heartbeat(name, every_minutes: nil, cron: nil, time_zone: nil, grace_minutes: nil)
    schedule = { every_minutes: every_minutes, cron: cron, time_zone: time_zone, grace_minutes: grace_minutes }
    return send_heartbeat(name: name, **schedule) unless block_given?

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    elapsed_ms = -> { ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round }
    raised = false
    # The run's beat goes in ensure so a `return`, `break` or `next` out of
    # the block still counts as a run. An Interrupt, exit or killed thread
    # sends nothing. A killed Fiber looks like a return here, so it counts.
    begin
      yield
    rescue => error
      raised = true
      send_heartbeat(name: name, status: "fail", duration_ms: elapsed_ms.call, message: heartbeat_message(error), **schedule)
      raise
    rescue Exception
      raised = true
      raise
    ensure
      if !raised && Thread.current.status != "aborting"
        send_heartbeat(name: name, duration_ms: elapsed_ms.call, **schedule)
      end
    end
  end

  # Building the message must not replace the job's own exception.
  def heartbeat_message(error)
    "#{error.class}: #{ErrorMessage.from(error, configuration.error_messages)}"[0, 255]
  rescue StandardError
    error.class.to_s[0, 255]
  end
  private_class_method :heartbeat_message

  # A lost beat looks like a missed run, so it gets two more tries after a
  # connection error or 5xx.
  HEARTBEAT_RETRIES = 2

  def send_heartbeat(**attributes)
    return false unless enabled? && configuration.metrics_enabled && configuration.metrics_submission_configured?

    url = "#{configuration.url.chomp('/')}/api/heartbeats"
    body = JSON.generate(attributes.compact)
    headers = ClientHeaders.to_h.merge(
      "Authorization" => "Bearer #{configuration.key}",
      "Flare-Project" => service_name_for_app,
      "Flare-Environment" => rails_env_name,
      "Content-Type" => "application/json"
    )
    retries = HEARTBEAT_RETRIES
    backoff = BackoffPolicy.new(min_timeout_ms: 500, max_timeout_ms: 1_000, multiplier: 2, randomization_factor: 0.2)
    loop do
      problem = begin
        code = untraced { HttpTransport.new.post(url, body, headers, timeout: 2) }.code
        return true if code == "204"

        unless code.start_with?("5")
          message = "Heartbeat returned HTTP #{code}"
          code.start_with?("4") ? warn("[Flare] #{message}") : log(message)
          return false
        end
        "returned HTTP #{code}"
      rescue StandardError => error
        "failed (#{error.class})"
      end

      if retries.zero?
        log("Heartbeat #{problem}")
        return false
      end
      retries -= 1
      sleep(backoff.next_interval / 1000.0)
    end
  rescue StandardError => error
    log("Heartbeat failed (#{error.class})")
    false
  end
  private_class_method :send_heartbeat

  def enabled?
    configuration.enabled
  end

  # Set the transaction name for the current span. This overrides the
  # default name derived from Rails controller/action or job class.
  #
  # Useful for Rack middleware, mounted apps, or any request that
  # doesn't go through the Rails router.
  #
  #   Flare.transaction_name("RestApi::Routes::Audits#get")
  #
  def transaction_name(name)
    span = OpenTelemetry::Trace.current_span
    return unless span.respond_to?(:set_attribute)

    span.set_attribute(TRANSACTION_NAME_ATTRIBUTE, name)
  end

  def logger
    @logger ||= Logger.new(STDOUT)
  end

  def logger=(logger)
    @logger = logger
  end

  def log(message)
    return unless configuration.debug

    logger.info("[Flare] #{message}")
  end

  def exporter
    @exporter ||= begin
      require_relative "flare/sqlite_exporter"
      SQLiteExporter.new(configuration.database_path)
    rescue LoadError
      warn "[Flare] sqlite3 gem not found. Spans are disabled. Add `gem 'sqlite3'` to your Gemfile to enable the development dashboard."
      configuration.spans_enabled = false
      nil
    end
  end

  def exporter=(exporter)
    @exporter = exporter
  end

  def span_processor
    @span_processor ||= RecordingBatchSpanProcessor.new(
      exporter,
      max_queue_size: 1000,
      max_export_batch_size: 100,
      schedule_delay: 1000 # 1 second
    )
  end

  def span_processor=(span_processor)
    @span_processor = span_processor
  end

  def tracer
    @tracer ||= OpenTelemetry.tracer_provider.tracer("Flare", Flare::VERSION)
  end

  def untraced(&block)
    OpenTelemetry::Common::Utilities.untraced(&block)
  end

  def metric_storage
    @metric_storage
  end

  def metric_storage=(storage)
    @metric_storage = storage
  end

  def metric_flusher
    @metric_flusher
  end

  def metric_flusher=(flusher)
    @metric_flusher = flusher
  end

  # Trace-sampling components, exposed for tests + manual after_fork wiring.
  def sampler         = @sampler
  def marker          = @marker
  def upload_url_pool = @upload_url_pool
  def rule_manager    = @rule_manager

  # Shared latency-SLO config. Updated by RuleManager from the /api/rules
  # `slo_rules` array and read by MetricSpanProcessor to compute slow_count. Memoized so a
  # single instance is shared whether or not tracing submission is configured.
  def slo_manager
    @slo_manager ||= SloManager.new
  end

  def trace_span_processor = @trace_span_processor
  def error_tracker = ErrorTracker.current

  # Report an error you rescued, outside Rails or wherever Rails.error isn't
  # used. Same idea as Rails.error.report: counted as handled unless you pass
  # handled: false.
  #
  #   rescue => e
  #     Flare.report(e, context: { operation: "ImportFeeds#run" })
  #
  # Does nothing until Flare's server turns error tracking on for the
  # environment. Never raises.
  def report(exception, handled: true, context: {})
    ErrorTracker.current&.report(exception, handled: handled, context: context)
    nil
  end

  # Records how long a job waited for a process, for a job runner Flare
  # doesn't measure on its own, as it does Active Job and Sidekiq. Call it as
  # the job starts.
  #
  #   Flare.record_queue_time(queue: "low", enqueued_at: job.created_at)
  #
  # enqueued_at is when the job was queued or, if that's later, due: a Time or
  # seconds since the epoch. nil records nothing. Never raises.
  def record_queue_time(enqueued_at:, queue: "default")
    raise ArgumentError, "enqueued_at must be a Time or seconds since the epoch, not a String" if enqueued_at.is_a?(String)

    QueueTime.record_job(queue: queue, ready_at: enqueued_at)
    nil
  rescue StandardError => e
    QueueTime.warn_once(e)
    nil
  end

  def trace_health_reporter = @trace_health_reporter

  # Manually flush metrics (useful for testing or forced flushes).
  def flush_metrics
    @metric_flusher&.flush_now || 0
  end

  # Default project key, derived from the host Rails app's module name.
  # Customers can override by configuring something else once we expose
  # configuration.project; for v0.3 this matches MetricSubmitter's behavior.
  def service_name_for_app
    if defined?(Rails) && Rails.respond_to?(:application) && Rails.application
      Rails.application.class.module_parent_name.underscore rescue "rails_app"
    else
      "app"
    end
  end

  def rails_env_name
    if defined?(Rails) && Rails.respond_to?(:env)
      Rails.env.to_s
    else
      ENV.fetch("RACK_ENV", "development")
    end
  end

  # Re-initialize background threads after fork.
  # Call this from Puma/Unicorn after_fork hooks.
  def after_fork
    @metric_flusher&.after_fork
    @rule_manager&.after_fork
    ErrorTracker.current&.after_fork
  end

  # Flare's own dashboard and assets, not app routes like /flares, and
  # whatever the app ignores. Asked twice a request, so the app's answer is kept.
  def ignore_request?(env)
    env.fetch("flare.ignore_request") do
      request = Rack::Request.new(env)
      path = request.path
      env["flare.ignore_request"] = path == "/flare" || path.start_with?("/flare/", "/flare-assets/") || configuration.ignore_request.call(request)
    end
  end

  # Configure OpenTelemetry SDK and instrumentations. Must run before the
  # middleware stack is built so Rack/ActionPack can insert their middleware.
  # Note: metrics flusher is started separately via start_metrics_flusher
  # after user initializers have run.
  def configure_opentelemetry
    return if @otel_configured

    # Suppress noisy OTel INFO logs
    OpenTelemetry.logger = Logger.new(STDOUT, level: Logger::WARN)

    service_name = service_name_for_app

    # Require flare's bundled instrumentations
    require "opentelemetry-instrumentation-rack"
    require "opentelemetry-instrumentation-net_http"
    require "opentelemetry-instrumentation-active_support"
    begin
      # Internal OTel path; subscribe_to_notifications handles it moving.
      require "opentelemetry/instrumentation/active_support/span_subscriber"
    rescue LoadError
    end
    require "opentelemetry-instrumentation-action_pack" if defined?(ActionController)
    require "opentelemetry-instrumentation-action_view" if defined?(ActionView)
    require "opentelemetry-instrumentation-active_job" if defined?(ActiveJob)

    # Tell the SDK not to try configuring OTLP from env vars.
    # Flare manages its own exporters (SQLite for spans, HTTP for metrics).
    ENV["OTEL_TRACES_EXPORTER"] ||= "none"

    log "Configuring OpenTelemetry (service=#{service_name})"

    OpenTelemetry::SDK.configure do |c|
      c.service_name = service_name

      # Reads Redis statements as spans start, so raw arguments don't reach a finished span.
      c.add_span_processor(RedisStatementProcessor.new)

      # Spans: detailed trace data stored in SQLite
      if configuration.spans_enabled && exporter
        c.add_span_processor(span_processor)
        log "Spans enabled (database=#{configuration.database_path})"
      end

      # Auto-detect and install all OTel instrumentation gems in the bundle.
      # Apps can add gems like opentelemetry-instrumentation-sidekiq to their
      # Gemfile and they'll be picked up automatically.
      c.use_all(
        "OpenTelemetry::Instrumentation::Rack" => {
          untraced_requests: method(:ignore_request?)
        },
        # The key is what groups Redis calls. RedisStatementProcessor reduces the
        # statement to the command and the key's first segment.
        "OpenTelemetry::Instrumentation::Redis" => {
          db_statement: :include,
        },
        # Name Sidekiq job spans after the worker class (e.g. "MyWorker
        # process") instead of the upstream default of the queue name
        # ("default process"), matching how ActiveJob spans are named.
        "OpenTelemetry::Instrumentation::Sidekiq" => {
          span_naming: :job_class,
        }
      )
    end

    # Subscribe to common ActiveSupport notification patterns
    # This captures SQL, cache, mailer, and custom notifications.
    # Required for both spans (detailed traces) and metrics (aggregated counters)
    # because DB, cache, and mailer data flows through ActiveSupport notifications.
    if configuration.spans_enabled || configuration.metrics_enabled
      subscribe_to_notifications
    end

    install_shutdown_hook

    @otel_configured = true
  end

  # Start the trace-rules poller. Polls GET /api/rules every
  # tracing_poll_interval (default 30s) so the in-process sampler + URL
  # pool stay current. Called from config.after_initialize -- after the
  # user's configure block has run -- so configuration.url / .key /
  # .tracing_enabled are settled.
  def start_rule_manager
    return unless configuration.tracing_submission_configured?

    setup_tracing_components
    return unless @sampler && @marker && @upload_url_pool

    setup_error_tracker

    @rule_manager = RuleManager.new(
      sampler:     @sampler,
      marker:      @marker,
      pool:        @upload_url_pool,
      slo_manager: slo_manager,
      error_tracker: error_tracker,
      base_url:    configuration.url,
      api_key:     configuration.key,
      project:     service_name_for_app,
      environment: rails_env_name,
      interval:    configuration.tracing_poll_interval
    )
    @rule_manager.start
    log "Rule manager started (poll=#{configuration.tracing_poll_interval}s)"

    install_shutdown_hook
  end

  def setup_tracing_components
    return if @trace_span_processor

    @sampler         = Sampler.new
    @marker          = Marker.new
    @upload_url_pool = UploadUrlPool.new

    # Trace sampling: server-controlled per-route capture. The sampler runs
    # at span start; for routes it can't decide there (Rails web spans get
    # their controller#action attributes set post-routing) the marker +
    # WebMarkerSubscriber handle it. The RECORD_ONLY delegates keep children
    # of unsampled local and remote parents recording so processors still see
    # web requests that arrive with an unsampled traceparent header.
    #
    # Sampler is set on the tracer_provider AFTER SDK.configure -- the SDK's
    # Configurator block doesn't expose a `sampler=`; the provider does.
    OpenTelemetry.tracer_provider.sampler =
      OpenTelemetry::SDK::Trace::Samplers.parent_based(
        root: @sampler,
        remote_parent_sampled: ALWAYS_RECORD_ONLY,
        remote_parent_not_sampled: ALWAYS_RECORD_ONLY,
        local_parent_not_sampled: ALWAYS_RECORD_ONLY
      )

    @trace_exporter = TraceExporter.new(
      pool:        @upload_url_pool,
      notify_url:  "#{configuration.url.to_s.chomp('/')}/api/traces",
      api_key:     configuration.key,
      project:     service_name_for_app,
      environment: rails_env_name
    )

    @trace_span_processor = FilteringSpanProcessor.new(
      exporter: @trace_exporter,
      marker: @marker,
      sampler: @sampler,
      slo_check: metric_span_processor(nil),
      max_queue: configuration.tracing_max_queue
    )
    OpenTelemetry.tracer_provider.add_span_processor(@trace_span_processor)

    @trace_health_reporter = TraceHealthReporter.new(
      processor: @trace_span_processor,
      pool: @upload_url_pool,
      exporter: @trace_exporter
    )

    # Path 2 trace marking. Rails-only -- in non-Rails contexts the
    # subscriber would never fire but creating it is harmless.
    if defined?(ActiveSupport::Notifications)
      @web_marker_subscriber = WebMarkerSubscriber.new(sampler: @sampler, marker: @marker).start
    end

    log "Tracing enabled (poll=#{configuration.tracing_poll_interval}s)"
  end

  # Error tracking needs the rules poll (its on/off switch and upload URLs)
  # and the metrics flush (its counts), so it exists only when both run. It
  # stays off until /api/rules says error_tracking: true.
  # Built from start_rule_manager, which the engine runs before
  # start_metrics_flusher picks it up.
  def setup_error_tracker
    return if ErrorTracker.current || !configuration.metrics_enabled

    ErrorTracker.current = ErrorTracker.new(
      uploader: ErrorUploader.new(
        notify_url:  "#{configuration.url.to_s.chomp('/')}/api/errors",
        api_key:     configuration.key,
        project:     service_name_for_app,
        environment: rails_env_name
      )
    )
    unless OpenTelemetry::SDK::Trace::Span < ErrorTracker::SpanExceptionCapture
      OpenTelemetry::SDK::Trace::Span.prepend(ErrorTracker::SpanExceptionCapture)
    end
  end

  # Counts errors Rails reports: Rails.error.report/handle/record calls and
  # the unhandled errors Rails reports from requests and jobs. Called after
  # initializers so the tracker exists.
  def subscribe_to_error_reporter
    return if @error_subscriber || error_tracker.nil?
    return unless defined?(Rails) && Rails.respond_to?(:error) && Rails.error.respond_to?(:subscribe)

    @error_subscriber = ErrorTracker::ReporterSubscriber.new(error_tracker)
    Rails.error.subscribe(@error_subscriber)
  end

  # Metrics and the failures-only trace check both judge spans with these
  # settings, so a trace is kept exactly when its request counts as failing.
  # The trace check passes nil storage: it only calls slo_failure.
  def metric_span_processor(storage, error_tracker: nil)
    MetricSpanProcessor.new(
      storage: storage,
      http_metrics_config: configuration.http_metrics_config,
      ignore_errors: configuration.ignore_errors,
      slo_manager: slo_manager,
      error_tracker: error_tracker
    )
  end

  # Start the metrics flusher. Called from config.after_initialize so
  # user configuration (metrics_enabled, flush_interval, etc.) is applied.
  def start_metrics_flusher
    return unless configuration.metrics_enabled

    @metric_storage ||= MetricStorage.new
    OpenTelemetry.tracer_provider.add_span_processor(metric_span_processor(@metric_storage, error_tracker: error_tracker))

    log "Metrics enabled (endpoint=#{configuration.url} key=#{configuration.key ? 'present' : 'missing'})"

    if configuration.metrics_submission_configured?
      submitter = MetricSubmitter.new(
        endpoint: configuration.url,
        api_key: configuration.key
      )
      @metric_flusher = MetricFlusher.new(
        storage: @metric_storage,
        submitter: submitter,
        interval: configuration.metrics_flush_interval,
        health_reporters: [@trace_health_reporter, error_tracker, system_metrics_reporter].compact
      )
      @metric_flusher.start
      log "Metrics flusher started (interval=#{configuration.metrics_flush_interval}s)"

      install_shutdown_hook
    else
      log "Metrics submission not configured (missing url or key)"
    end
  end

  # Record how long Active Job's jobs waited. Requests' and Sidekiq's come from
  # middleware, installed before user configuration has run.
  def start_queue_time
    return if @queue_time_subscriber || !configuration.metrics_enabled

    @queue_time_subscriber = QueueTime::ActiveJobSubscriber.new.start
  end

  def system_metrics_reporter
    return if !configuration.system_metrics_enabled || configuration.one_off_dyno?

    @system_metrics_reporter ||= SystemMetrics::Reporter.new(
      api_key: configuration.key,
      hostname: configuration.hostname,
      project: service_name_for_app,
      environment: rails_env_name,
      # Heroku's /proc/stat is a host shared with other customers' dynos.
      reader: SystemMetrics::Reader.new(disk_paths: configuration.system_metrics_disks, host_cpu: !ENV.key?("DYNO"))
    )
  end

  # Payload transformers for different notification types
  NOTIFICATION_TRANSFORMERS = {
    "sql.active_record" => ->(payload) {
      attrs = {}
      attrs["db.system"] = payload[:connection]&.adapter_name&.downcase rescue nil
      attrs["db.statement"] = payload[:sql] if payload[:sql]
      attrs["name"] = payload[:name] if payload[:name]
      attrs["db.name"] = payload[:connection]&.pool&.db_config&.name rescue nil
      # Capture source location (app code that triggered this query)
      SourceLocation.add_to_attributes(attrs)
      attrs
    },
    "instantiation.active_record" => ->(payload) {
      attrs = {}
      attrs["record_count"] = payload[:record_count] if payload[:record_count]
      attrs["class_name"] = payload[:class_name] if payload[:class_name]
      attrs
    },
    "cache_read.active_support" => ->(payload) {
      store = payload[:store]
      store_name = store.is_a?(String) ? store : store&.class&.name
      { "key" => payload[:key]&.to_s, "hit" => payload[:hit], "store" => store_name }
    },
    "cache_write.active_support" => ->(payload) {
      store = payload[:store]
      store_name = store.is_a?(String) ? store : store&.class&.name
      { "key" => payload[:key]&.to_s, "store" => store_name }
    },
    "cache_delete.active_support" => ->(payload) {
      store = payload[:store]
      store_name = store.is_a?(String) ? store : store&.class&.name
      { "key" => payload[:key]&.to_s, "store" => store_name }
    },
    "cache_exist?.active_support" => ->(payload) {
      store = payload[:store]
      store_name = store.is_a?(String) ? store : store&.class&.name
      { "key" => payload[:key]&.to_s, "exist" => payload[:exist], "store" => store_name }
    },
    "cache_fetch_hit.active_support" => ->(payload) {
      store = payload[:store]
      store_name = store.is_a?(String) ? store : store&.class&.name
      { "key" => payload[:key]&.to_s, "store" => store_name }
    },
    "deliver.action_mailer" => ->(payload) {
      attrs = {}
      attrs["mailer"] = payload[:mailer] if payload[:mailer]
      attrs["message_id"] = payload[:message_id] if payload[:message_id]
      attrs["to"] = Array(payload[:to]).join(", ") if payload[:to]
      attrs["subject"] = payload[:subject] if payload[:subject]
      attrs
    },
    "process.action_mailer" => ->(payload) {
      attrs = {}
      attrs["mailer"] = payload[:mailer] if payload[:mailer]
      attrs["action"] = payload[:action] if payload[:action]
      attrs
    }
  }.freeze

  def subscribe_to_notifications
    unless OpenTelemetry::Instrumentation::ActiveSupport.respond_to?(:subscribe)
      return warn "[Flare] OpenTelemetry::Instrumentation::ActiveSupport.subscribe not found. SQL, cache, mailer and custom notification spans are disabled. Check your opentelemetry-instrumentation-active_support version."
    end

    NOTIFICATION_TRANSFORMERS.each do |pattern, transformer|
      OpenTelemetry::Instrumentation::ActiveSupport.subscribe(tracer, pattern, transformer)
    rescue
      # Ignore errors for patterns that don't exist
    end

    # Auto-subscribe to custom patterns (default: "app.*")
    # This lets users just do: ActiveSupport::Notifications.instrument("app.whatever") { }
    @subscribed_patterns = []
    subscribe_to_custom_patterns
  end

  # Runs again after the app's initializers, which Rails loads after
  # configure_opentelemetry, for any prefixes they added. Each prefix is
  # subscribed once.
  def subscribe_to_custom_patterns
    return unless @subscribed_patterns

    (configuration.subscribe_patterns.uniq - @subscribed_patterns).each do |prefix|
      @subscribed_patterns << prefix
      # Subscribe to all notifications starting with this prefix
      pattern = /\A#{Regexp.escape(prefix)}/
      default_transformer = ->(payload) {
        attrs = payload.transform_keys(&:to_s).select { |_, v|
          v.is_a?(String) || v.is_a?(Numeric) || v.is_a?(TrueClass) || v.is_a?(FalseClass)
        }
        SourceLocation.add_to_attributes(attrs)
        attrs
      }
      OpenTelemetry::Instrumentation::ActiveSupport.subscribe(tracer, pattern, default_transformer)
    end
  end

  # Subscribe to any ActiveSupport::Notification and create spans for it
  #
  # @param pattern [String, Regexp] The notification pattern to subscribe to
  # @param transformer [Proc, nil] Optional proc to transform payload into span attributes
  #   If nil, all payload keys become span attributes
  #
  # @example Subscribe to a custom notification
  #   Flare.subscribe("my_service.call")
  #
  # @example Subscribe with custom attribute transformer
  #   Flare.subscribe("stripe.charge") do |payload|
  #     { "charge_id" => payload[:id], "amount" => payload[:amount] }
  #   end
  #
  def subscribe(pattern, &transformer)
    transformer ||= ->(payload) {
      # Default: convert all payload keys to string attributes
      payload.transform_keys(&:to_s).transform_values(&:to_s)
    }
    OpenTelemetry::Instrumentation::ActiveSupport.subscribe(tracer, pattern, transformer)
  end

  # Instrument a block of code, creating a span that shows up in Flare
  #
  # NOTE: This method only works when Flare is loaded (typically development).
  # For instrumentation that works in all environments, use ActiveSupport::Notifications
  # directly and subscribe with Flare.subscribe in your initializer.
  #
  # @param name [String] The name of the span (e.g., "my_service.call", "external_api.fetch")
  # @param attributes [Hash] Optional attributes to add to the span
  # @yield The block to instrument
  # @return The return value of the block
  #
  # @example Basic usage (dev only)
  #   Flare.instrument("geocoding.lookup") do
  #     geocoder.lookup(address)
  #   end
  #
  # @example For all environments, use ActiveSupport::Notifications instead:
  #   # In your app code (works everywhere):
  #   ActiveSupport::Notifications.instrument("myapp.geocoding", address: addr) do
  #     geocoder.lookup(addr)
  #   end
  #
  #   # In config/initializers/flare.rb (only loaded in dev):
  #   Flare.subscribe("myapp.geocoding")
  #
  def instrument(name, attributes = {}, &block)
    return yield unless enabled?

    # Add source location
    location = SourceLocation.find
    if location
      attributes["code.filepath"] = location[:filepath]
      attributes["code.lineno"] = location[:lineno]
      attributes["code.function"] = location[:function] if location[:function]
    end

    tracer.in_span(name, attributes: attributes, kind: :internal) do |span|
      yield span
    end
  end

  def storage
    @storage ||= begin
      require_relative "flare/storage/sqlite"
      Storage::SQLite.new(configuration.database_path)
    rescue LoadError
      warn "[Flare] sqlite3 gem not found. Dashboard is disabled. Add `gem 'sqlite3'` to your Gemfile to enable it."
      configuration.spans_enabled = false
      nil
    end
  end

  def reset_storage!
    @storage = nil
  end

  def reset!
    @configuration = nil
    @exporter = nil
    @span_processor = nil
    @tracer = nil
    @storage = nil
    @metric_flusher&.stop
    @metric_flusher = nil
    @metric_storage = nil
    @slo_manager = nil
    ErrorTracker.current = nil
    @error_subscriber = nil
    @otel_configured = false
  end
end

require_relative "flare/storage"
require_relative "flare/engine" if defined?(Rails)
