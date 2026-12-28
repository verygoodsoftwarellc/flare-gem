# frozen_string_literal: true

require_relative "client_headers"
require_relative "http_metrics_config"
require_relative "revision"

module Flare
  class Configuration
    attr_accessor :enabled
    attr_accessor :retention_hours
    attr_accessor :max_spans
    attr_accessor :ignore_request
    attr_accessor :ignore_errors

    # How error messages are cleaned before a sample leaves the process.
    # :filtered (default) keeps values like status codes and URLs and takes
    # out secrets and personal data: logins, tokens, emails, phone and card
    # numbers, filter_parameters pairs. :strict keeps only plain words and
    # code. See ErrorMessage.
    ERROR_MESSAGE_MODES = %i[filtered strict].freeze
    attr_reader :error_messages
    attr_writer :database_path

    # Spans: detailed trace data stored in SQLite (default: development only)
    # Metrics: aggregated counters in memory, flushed periodically (default: production only)
    # Tracing: server-controlled per-route trace sampling. Polls /api/rules
    # for which routes/jobs to capture, ships matched traces direct to R2
    # via presigned URLs, self-notifies POST /api/traces.
    attr_accessor :spans_enabled
    attr_accessor :metrics_enabled
    attr_accessor :metrics_flush_interval # seconds between flushes (default: 60)
    attr_accessor :tracing_enabled
    attr_accessor :tracing_poll_interval  # seconds between /api/rules polls (default: 30)
    attr_accessor :tracing_max_queue      # max traced spans buffered per process

    # CPU, memory, swap and disk use of the host (or container) each metrics
    # flush, sent by one process per host. Paths whose disks are reported
    # default to / and the app's root. FLARE_SYSTEM_METRICS=0 turns them off.
    attr_accessor :system_metrics_enabled
    attr_writer :system_metrics_disks
    attr_writer :hostname

    # Platform variables that name an instance better than its hostname:
    # Heroku's is a random id per dyno boot where DYNO ("web.1") is what
    # people know, and Render's is a pod name that changes each deploy.
    HOSTNAME_VARIABLES = %w[FLARE_HOSTNAME DYNO RENDER_INSTANCE_ID].freeze

    # Platform variables that name the kind of process an instance runs.
    PROCESS_TYPE_VARIABLES = %w[FLARE_PROCESS_TYPE FLY_PROCESS_GROUP RENDER_SERVICE_NAME RAILWAY_SERVICE_NAME].freeze

    # Heroku's dyno name is its Procfile entry and which one it is: web.1, or
    # web-6f7df4f44d-nq5pr on Fir.
    DYNO_NUMBER = /(?:\.\d+|-[0-9a-z]{6,}-[0-9a-z]{5})\z/

    # Heroku's short-lived dynos: `heroku run`, Scheduler and release phase,
    # numbered at random from four digits where a Procfile's count up from 1
    # (so a "scheduler.1" in a Procfile isn't one), and builds, all "dyno".
    ONE_OFF_DYNO = /\A(?:dyno|(?:release|run|scheduler)\.\d{4,})\z/

    # Metrics HTTP submission settings
    attr_accessor :url        # URL of the Flare metrics service
    attr_accessor :key        # API key for authentication
    attr_accessor :metrics_timeout     # HTTP timeout in seconds (default: 5)
    attr_accessor :metrics_gzip        # Whether to gzip payloads (default: true)

    # Where metrics, trace rules and trace notifications go. Flare's ingest
    # service (a Cloudflare Worker) serves /api/metrics and /api/traces and
    # passes everything else through to the app at flare.am.
    DEFAULT_URL = "https://ingest.flare.am"

    # Default patterns to auto-subscribe to for custom instrumentation
    # Use "app." prefix in your ActiveSupport::Notifications.instrument calls
    DEFAULT_SUBSCRIBE_PATTERNS = %w[app.].freeze

    attr_accessor :subscribe_patterns

    # Exceptions Flare ignores: they don't count as failures in metrics and
    # don't become errors. Subclasses match too. GoodJob raises its entry to
    # wait its turn; the rest are Honeybadger's noise defaults (bad routes,
    # missing records, bad tokens, malformed requests). A request that
    # returns a 5xx still counts as a failure in metrics, so
    # ActionController::NotImplemented (501) counts as a failed request but,
    # as a subclass of MethodNotAllowed, is still ignored as an error.
    DEFAULT_IGNORE_ERRORS = %w[
      AbstractController::ActionNotFound
      ActionController::BadRequest
      ActionController::InvalidAuthenticityToken
      ActionController::InvalidCrossOriginRequest
      ActionController::MethodNotAllowed
      ActionController::ParameterMissing
      ActionController::RoutingError
      ActionController::UnknownAction
      ActionController::UnknownFormat
      ActionController::UnknownHttpMethod
      ActionDispatch::Http::MimeNegotiation::InvalidType
      ActionDispatch::Http::Parameters::ParseError
      ActiveRecord::RecordNotFound
      CGI::Session::CookieStore::TamperedWithCookie
      GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError
      Mongoid::Errors::DocumentNotFound
      Rack::QueryParser::InvalidParameterError
      Rack::QueryParser::ParameterTypeError
      Sidekiq::JobRetry::Skip
      Sinatra::NotFound
    ].freeze

    # HTTP metrics path tracking configuration.
    # Controls which outgoing HTTP paths are tracked with detail vs collapsed to "*".
    attr_reader :http_metrics_config

    # Enable debug logging to see what Flare is doing.
    # Set FLARE_DEBUG=1 or configure debug: true in your initializer.
    attr_accessor :debug

    def initialize
      @enabled = true
      @retention_hours = 24
      @max_spans = 10_000
      @database_path = nil
      @ignore_request = ->(request) { false }
      @ignore_errors = DEFAULT_IGNORE_ERRORS.dup
      @error_messages = :filtered
      @subscribe_patterns = DEFAULT_SUBSCRIBE_PATTERNS.dup
      @debug = ENV["FLARE_DEBUG"] == "1"
      @revision = ENV["FLARE_REVISION"]
      @http_metrics_config = HttpMetricsConfig::DEFAULT

      # Environment-based defaults:
      # - Development: spans ON (detailed debugging), metrics ON
      # - Production: spans OFF (too expensive), metrics ON
      # - Test: spans OFF, metrics OFF
      @spans_enabled = rails_development?
      @metrics_enabled = !rails_test?
      @metrics_flush_interval = 60 # seconds
      @tracing_enabled = !rails_test?
      @tracing_poll_interval = 30  # seconds
      @tracing_max_queue = 5_000
      @system_metrics_enabled = ENV["FLARE_SYSTEM_METRICS"] != "0"
      @system_metrics_disks = nil
      @hostname = nil

      # Metrics HTTP submission defaults
      @url = ENV.fetch("FLARE_URL", credentials_url || DEFAULT_URL)
      @key = ENV["FLARE_KEY"]
      @metrics_timeout = 5
      @metrics_gzip = true
    end

    # Check if metrics can be submitted (endpoint and API key configured)
    def error_messages=(mode)
      mode = mode.to_sym if mode.respond_to?(:to_sym)
      raise ArgumentError, "error_messages must be one of #{ERROR_MESSAGE_MODES.join(", ")}, got #{mode.inspect}" unless ERROR_MESSAGE_MODES.include?(mode)

      @error_messages = mode
    end

    def metrics_submission_configured?
      !@url.nil? && !@url.empty? &&
        !@key.nil? && !@key.empty?
    end

    # Tracing reuses the same endpoint + key as metrics.
    def tracing_submission_configured?
      @tracing_enabled && metrics_submission_configured?
    end

    def system_metrics_disks
      @system_metrics_disks || ["/", Revision.app_root].uniq
    end

    # What this machine is called in Flare, on its system metrics, errors and
    # traces: config.hostname, else the first HOSTNAME_VARIABLES set, else
    # Kamal's container or Fly's machine, else the system's.
    def hostname
      @hostname || first_env(HOSTNAME_VARIABLES) || kamal_hostname || fly_hostname || ClientHeaders.hostname
    end

    # One-off dynos send no system metrics: each run has a new name, so every
    # scheduled job would add a host to Flare that's gone a moment later.
    def one_off_dyno?
      dyno = ENV["DYNO"].to_s
      ONE_OFF_DYNO.match?(dyno.empty? ? ClientHeaders.hostname : dyno)
    end

    # Blank is unset: the ingest refuses a whole flush over a blank one.
    def process_type=(value)
      @process_type_resolved = false
      @process_type = value.to_s.empty? ? nil : value.to_s
    end

    # The kind of process this is, for how long its work waited: its Procfile
    # entry, Fly process group, Kamal role, or Render or Railway service. nil
    # when nothing says. Read once: every request and job asks.
    def process_type
      return @process_type if @process_type || @process_type_resolved

      @process_type = first_env(PROCESS_TYPE_VARIABLES) || dyno_type || kamal_role
      @process_type_resolved = true
      @process_type
    end

    def database_path
      @database_path || default_database_path
    end

    # Kamal names a container <service>-<role>-<version> and gives it a
    # hostname that changes every deploy. Without the version, and with the
    # server it runs on, it stays put across deploys: shop-web@203.0.113.10.
    # Older Kamal doesn't say the server, and a role on several servers
    # needs it to keep them apart, so those keep the container's hostname.
    def kamal_hostname
      name, version, host = ENV.values_at("KAMAL_CONTAINER_NAME", "KAMAL_VERSION", "KAMAL_HOST").map(&:to_s)
      return if name.empty? || host.empty?

      "#{version.empty? ? name : name.delete_suffix("-#{version}")}@#{host}"
    end

    # Fly's hostname is the machine id, which survives deploys; the process
    # group says what runs there: web@e784e9e7c64658.
    def fly_hostname
      machine, group = ENV.values_at("FLY_MACHINE_ID", "FLY_PROCESS_GROUP").map(&:to_s)
      return if machine.empty?

      group.empty? ? machine : "#{group}@#{machine}"
    end

    # Configure HTTP metrics path tracking.
    #
    #   config.http_metrics do |http|
    #     http.host "api.stripe.com" do |h|
    #       h.allow %r{/v1/customers}
    #       h.allow %r{/v1/charges}
    #       h.map %r{/v1/connect/[\w-]+/transfers}, "/v1/connect/:account/transfers"
    #     end
    #     http.host "api.github.com", :all
    #   end
    def http_metrics(&block)
      # Clone defaults on first customization so user additions merge with built-in defaults
      if @http_metrics_config.equal?(HttpMetricsConfig::DEFAULT)
        @http_metrics_config = @http_metrics_config.dup
      end
      yield @http_metrics_config
    end

    # The deployed revision, usually a git SHA, sent so Flare can mark deploys.
    # Defaults to FLARE_REVISION; when neither is set, the first read asks
    # Flare::Revision (platform variables, a REVISION file, then git).
    def revision
      return @revision if @revision_resolved

      # Flag after the value, so a racing reader never sees the unresolved one.
      # Two first readers may both resolve; they get the same answer.
      @revision = Revision.resolve(@revision)
      @revision_resolved = true
      @revision
    end

    def revision=(value)
      @revision_resolved = false
      @revision = value
    end

    private

    def first_env(names)
      names.map { |name| ENV[name].to_s }.find { |value| !value.empty? }
    end

    def dyno_type
      dyno = ENV["DYNO"].to_s
      dyno.sub(DYNO_NUMBER, "") unless dyno.empty?
    end

    # Kamal's container is <service>-<role>[-<destination>]-<version>. A role
    # with a hyphen comes out as its last part, since nothing says where the
    # service's name ends.
    def kamal_role
      name, version, destination = ENV.values_at("KAMAL_CONTAINER_NAME", "KAMAL_VERSION", "KAMAL_DESTINATION").map(&:to_s)
      return if name.empty? || version.empty?

      name.delete_suffix("-#{version}").delete_suffix("-#{destination}")[/[^-]+\z/]
    end

    def rails_development?
      defined?(Rails) && Rails.env.development?
    rescue StandardError
      false # Default to false for safety - avoids enabling spans unexpectedly in production
    end

    def rails_test?
      defined?(Rails) && Rails.env.test?
    rescue StandardError
      false
    end

    def credentials_url
      return nil unless defined?(Rails) && Rails.application&.credentials
      Rails.application.credentials.dig(:flare, :url)
    rescue StandardError
      nil
    end

    def default_database_path
      if defined?(Rails) && Rails.respond_to?(:root) && Rails.root
        Rails.root.join("db", "flare.sqlite3").to_s
      else
        "flare.sqlite3"
      end
    end
  end
end
