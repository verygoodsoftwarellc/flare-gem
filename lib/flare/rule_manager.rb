# frozen_string_literal: true

require "json"
require "logger"
require "concurrent/timer_task"
require "concurrent/atomic/atomic_fixnum"

require_relative "client_headers"
require_relative "http_transport"
require_relative "error_tracker"

module Flare
  # The SDK's only poll. Every interval seconds (default 30) it does a
  # GET /api/rules; the 200 response carries the active TraceRules (with
  # server-computed sample_rate) plus a bag of presigned R2 PUT URLs.
  # We hand the rules to Sampler#update_rules and the URLs to
  # UploadUrlPool#replace, and sweep the Marker so stuck rack-span
  # entries don't linger.
  #
  # ETag-guarded: subsequent polls send If-None-Match. A 304 still gets
  # us a Marker.sweep but doesn't touch sampler or pool. 401/403 stops
  # the poller (misconfigured token shouldn't beat down the server).
  # 5xx and exceptions are logged + counted; the timer just tries again
  # on the next tick.
  #
  # Fork-safe: the first after_fork in a child process clears the pool and
  # restarts the timer so each child polls independently; later calls in
  # the same process do nothing.
  class RuleManager
    DEFAULT_INTERVAL = 30

    attr_reader :poll_count, :etag, :stopped_due_to_auth, :last_error_count

    def initialize(sampler:, marker:, pool:, base_url:, api_key:, project:, environment:,
                   slo_manager: nil, error_tracker: nil, interval: DEFAULT_INTERVAL, transport: nil, logger: nil)
      @sampler     = sampler
      @marker      = marker
      @pool        = pool
      @slo_manager = slo_manager
      @error_tracker = error_tracker
      @rules_url   = "#{base_url.to_s.chomp('/')}/api/rules"
      @api_key     = api_key
      @project     = project
      @environment = environment
      @interval    = interval
      @transport   = transport || HttpTransport.new
      @logger      = logger || Logger.new($stderr, level: Logger::WARN)

      @etag = nil
      @poll_count          = Concurrent::AtomicFixnum.new(0)
      @last_error_count    = Concurrent::AtomicFixnum.new(0)
      @stopped_due_to_auth = false
      @pid                 = $$
    end

    def start
      return self if @timer || @stopped_due_to_auth

      @timer = Concurrent::TimerTask.execute(
        execution_interval: @interval,
        run_now:            true,
        name:               "flare-rule-manager-timer"
      ) { poll_safely }
      self
    end

    def stop(timeout: 1)
      if @timer
        @timer.shutdown
        @timer.wait_for_termination(timeout)
        @timer.kill unless @timer.shutdown?
        @timer = nil
      end
      self
    end

    def running?
      @timer ? @timer.running? : false
    end

    def after_fork
      return if @pid == $$

      @pid = $$
      @pool.after_fork
      stop
      start
    end

    # Public so callers can force a poll (tests + integration tests).
    def poll_now
      poll_safely
    end

    private

    def poll_safely
      poll
    rescue StandardError => e
      @last_error_count.increment
      @logger.warn("[Flare::RuleManager] poll exception: #{e.class}: #{e.message}")
    end

    def poll
      return if @stopped_due_to_auth

      requested_samples = @error_tracker ? @error_tracker.sample_request : []
      response = @transport.get(@rules_url, request_headers(requested_samples))
      @poll_count.increment

      case response.code
      when "304"
        @marker.sweep
      when "200"
        apply(JSON.parse(response.body), requested_samples)
        @etag = response.header("ETag")
        @marker.sweep
      when "401", "403"
        @stopped_due_to_auth = true
        @logger.warn("[Flare::RuleManager] auth failed (#{response.code}); stopping poll")
        stop
      else
        @last_error_count.increment
        @logger.warn("[Flare::RuleManager] unexpected #{response.code}")
      end
    end

    def request_headers(requested_samples)
      headers = ClientHeaders.to_h.merge(
        "Authorization"     => "Bearer #{@api_key}",
        "Flare-Project"     => @project,
        "Flare-Environment" => @environment
      )
      headers["If-None-Match"] = @etag if @etag
      # Asks for upload URLs for waiting error samples. Left off when none
      # wait, so an unchanged poll still gets a 304.
      headers[ErrorTracker::SAMPLES_HEADER] = requested_samples.join(",") unless requested_samples.empty?
      headers
    end

    # Server payload shape (see tirana-v2 Api::RulesController):
    #   { "trace_rules": [{ "id", "match_attributes", "rate", ..., "urls": [...] }],
    #     "slo_rules": [{ "namespace", "service"?, "target"?, "threshold_ms" }],
    #     "error_tracking": true,
    #     "error_uploads": [{ "fingerprint", "upload_id", "key", "put_url", "expires_at" }] }
    # The `slo_rules` key is optional; the rules poll is authoritative, so an
    # absent array clears any prior SLO config (update treats nil as empty).
    def apply(payload, requested_samples)
      rules = payload["trace_rules"] || []
      @sampler.update_rules(rules)

      url_entries = rules.flat_map { |r| Array(r["urls"]) }
      @pool.replace(url_entries)

      @slo_manager&.update(payload["slo_rules"])
      # Error tracking is off unless this response says otherwise.
      @error_tracker&.apply_rules(payload, requested: requested_samples)
    end
  end
end
