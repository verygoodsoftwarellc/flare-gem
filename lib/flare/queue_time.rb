# frozen_string_literal: true

require_relative "metric_key"
require_relative "utf8"
require_relative "system_metrics/reporter"

module Flare
  # How long work waited before a process picked it up: a request since its
  # proxy got it, a job since it was queued or, if later, due. Recorded as it
  # starts, not when it's done, so waits show up while every thread is busy.
  #
  # Rows go out with the other metrics in namespace "queue": service is this
  # process's type (Configuration#process_type), target the job's queue and
  # operation "request" or "job". Flare's ingest decides how long is too long
  # from the latency buckets.
  module QueueTime
    NAMESPACE = "queue"
    REQUEST = "request"
    JOB = "job"

    # Set by the proxy. The second only counts without the first: a proxy that
    # sets its own X-Request-Start can still pass on a client's X-Queue-Start.
    HEADER = "HTTP_X_REQUEST_START"
    FALLBACK_HEADER = "HTTP_X_QUEUE_START"
    # How long Puma waited for the request's body, in ms: the client's upload,
    # not a busy app.
    BODY_WAIT = "puma.request_body_wait"

    # Clocks on two machines disagree a little, so a wait can come out just
    # under zero. Further off than this, or longer than work can wait, it's a
    # wrong clock or a made up header, and there's no telling the real wait.
    MAX_SKEW_MS = 1_000
    # Longer than any real start: nanoseconds take 19 digits.
    MAX_HEADER_NUMBER = 30
    MAX_MS = { REQUEST => 5 * 60 * 1_000, JOB => 30 * 24 * 60 * 60 * 1_000 }.freeze

    module_function

    def record_request(env, now: Time.now)
      return unless Flare.metric_storage && (header = env[HEADER] || env[FALLBACK_HEADER])
      return unless (started_at = parse_header(header)) && !Flare.ignore_request?(env)

      record(REQUEST, now: now, wait_ms: (now.to_r - started_at) * 1_000 - env[BODY_WAIT].to_i)
    rescue StandardError => e
      warn_once(e)
    end

    # ready_at: when the job could first have run, since the epoch.
    def record_job(queue:, ready_at:, now: Time.now)
      return unless Flare.metric_storage && ready_at

      record(JOB, queue: queue, now: now, wait_ms: (now.to_r - epoch_seconds(ready_at)) * 1_000)
    rescue StandardError => e
      warn_once(e)
    end

    # Epoch seconds from the first number in "t=1512379167.574" (nginx),
    # "1570634024294" (Heroku, ms), "t=1570633834463123" (Fly, µs) or a
    # nanosecond one (Render). nil for whole seconds: up to a second off is
    # worse than not knowing.
    def parse_header(header)
      number = header.to_s[/\d+(?:\.\d+)?/]
      return if number.nil? || number.length > MAX_HEADER_NUMBER || number.match?(/\A\d{1,10}\z/)

      epoch_seconds(number)
    end

    # Seconds, whatever unit since the epoch it's in: each is a thousand
    # times the last, and seconds stay under 11 digits until the year 5138.
    def epoch_seconds(number)
      number = number.to_r
      number /= 1_000 while number >= 100_000_000_000
      number
    end

    def record(operation, wait_ms:, now:, queue: "")
      return if wait_ms < -MAX_SKEW_MS || wait_ms > MAX_MS.fetch(operation)

      detect_forking
      now = now.getutc
      key = MetricKey.new(
        bucket: Time.utc(now.year, now.month, now.day, now.hour, now.min),
        namespace: NAMESPACE,
        service: fit(process_type(operation), SystemMetrics::Reporter::MAX_HOSTNAME),
        target: fit(queue, SystemMetrics::Reporter::MAX_TARGET),
        operation: operation
      )
      Flare.metric_storage.increment(key, duration_ms: wait_ms.round)
    end
    private_class_method :record

    # The span processor restarts the flusher in a forked child too, but only
    # when a span ends, and a child's first requests can all be stuck.
    def detect_forking
      return if @pid == $$

      @pid = $$
      Flare.after_fork
    end
    private_class_method :detect_forking

    # A copy, since MetricKey freezes what it's given and an app can pass its own.
    def fit(name, max)
      -SystemMetrics::Reporter.fit(UTF8.scrub(name.to_s), max)
    end
    private_class_method :fit

    # Without a platform or setting to say, a web server is "web" (for the
    # jobs it runs too) and anything else running jobs a "worker".
    def process_type(operation)
      Flare.configuration.process_type || (operation == REQUEST || web_server? ? "web" : "worker")
    end
    private_class_method :process_type

    def web_server?
      !defined?(::Rails::Server).nil? || $PROGRAM_NAME.match?(/\b(?:puma|unicorn|passenger|falcon|pitchfork|thin|rackup)\b/i)
    end
    private_class_method :web_server?

    # This all runs on the way into the app's request or job, so a bug here
    # mustn't raise into it, nor flood the logs. Keyed by pid so forks still warn.
    def warn_once(error)
      return if @warned_pid == $$

      @warned_pid = $$
      warn "[Flare::QueueTime] #{error.class}: #{error.message}"
    end

    # First in the stack, so time in other middleware isn't time waiting.
    class Middleware
      def initialize(app)
        @app = app
      end

      def call(env)
        QueueTime.record_request(env)
        @app.call(env)
      end
    end

    # Active Job on any backend but Sidekiq, which SidekiqMiddleware covers.
    class ActiveJobSubscriber
      NOTIFICATION = "perform_start.active_job"

      # Before Rails 7.1 a job doesn't know when it was due, so one meant to
      # wait would look late.
      MIN_VERSION = Gem::Version.new("7.1")

      def start
        return self unless defined?(::ActiveJob) && ::ActiveJob.gem_version >= MIN_VERSION

        @subscriber = ActiveSupport::Notifications.subscribe(NOTIFICATION) { |*, payload| handle(payload[:job]) }
        self
      end

      def stop
        ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
        @subscriber = nil
      end

      # A job run in place (perform_now) was never queued.
      def handle(job)
        return if job.enqueued_at.nil?
        return if SidekiqMiddleware.installed? && job.class.queue_adapter_name == "sidekiq"

        QueueTime.record_job(queue: job.queue_name, ready_at: [job.enqueued_at, job.scheduled_at].compact.map(&:to_r).max)
      rescue StandardError => e
        QueueTime.warn_once(e)
      end
    end

    # Every Sidekiq job, Active Job ones included. Sidekiq sets enqueued_at
    # when it moves a scheduled job or retry onto its queue, and forgets when
    # the job was due, so those count from there. Installed before the app's
    # initializers, since a capsule copies the middleware when it's configured.
    # The sidekiq command, or Bundler.require, has loaded Sidekiq by then.
    class SidekiqMiddleware
      def self.install
        return unless defined?(::Sidekiq) && ::Sidekiq.respond_to?(:configure_server)

        ::Sidekiq.configure_server do |config|
          config.server_middleware { |chain| chain.prepend(self) }
          @installed = true
        end
      end

      def self.installed?
        @installed == true
      end

      def call(_job_instance, job, queue)
        QueueTime.record_job(queue: queue, ready_at: job["enqueued_at"])
        yield
      end
    end
  end
end
