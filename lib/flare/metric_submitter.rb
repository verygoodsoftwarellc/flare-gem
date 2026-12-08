# frozen_string_literal: true

require "net/http"
require "json"
require "zlib"
require "stringio"
require "securerandom"

require_relative "client_headers"
require_relative "deadline"

module Flare
  # Submits metrics to the Flare metrics service via HTTP.
  # Handles gzip compression, retries with exponential backoff, and error handling.
  class MetricSubmitter
    SCHEMA_VERSION = "V1"
    GZIP_ENCODING = "gzip"

    # Default timeouts (in seconds)
    DEFAULT_OPEN_TIMEOUT = 2
    DEFAULT_READ_TIMEOUT = 5
    DEFAULT_WRITE_TIMEOUT = 5

    # Max retries before giving up
    MAX_RETRIES = 3

    # Network errors worth another try. A DNS failure or an unreachable host
    # fails before anything is sent, like a refused connection.
    RETRIABLE_ERRORS = [
      Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout,
      Errno::ECONNREFUSED, Errno::ECONNRESET,
      SocketError, Errno::EHOSTUNREACH, Errno::ENETUNREACH
    ].freeze

    class SubmissionError < StandardError
      attr_reader :request_id, :response_code, :response_body

      def initialize(message, request_id:, response_code: nil, response_body: nil)
        @request_id = request_id
        @response_code = response_code
        @response_body = response_body
        super(message)
      end
    end

    class ClientError < StandardError
      attr_reader :request_id, :response_code, :response_body

      def initialize(message, request_id:, response_code: nil, response_body: nil)
        @request_id = request_id
        @response_code = response_code
        @response_body = response_body
        super(message)
      end
    end

    class DeadlineExceeded < StandardError; end

    attr_reader :endpoint, :api_key, :backoff_policy

    def initialize(endpoint:, api_key:, project: nil, environment: nil, backoff_policy: nil, open_timeout: nil, read_timeout: nil, write_timeout: nil)
      @endpoint = URI("#{endpoint.to_s.chomp('/')}/api/metrics")
      @api_key = api_key
      @project = project || default_project
      @environment = environment || default_environment
      @backoff_policy = backoff_policy || BackoffPolicy.new
      @open_timeout = open_timeout || DEFAULT_OPEN_TIMEOUT
      @read_timeout = read_timeout || DEFAULT_READ_TIMEOUT
      @write_timeout = write_timeout || DEFAULT_WRITE_TIMEOUT
    end

    # Submit drained metrics to the server.
    # Returns [success_count, error] where error may be nil on success.
    def submit(drained, timeout: nil)
      return [0, nil] if drained.empty?

      deadline = Deadline.new(timeout)

      request_id = SecureRandom.uuid
      Flare.log "Submitting #{drained.size} metrics to #{@endpoint} (request_id=#{request_id})" if Flare.respond_to?(:log)

      body = build_body(drained, request_id)
      return [0, nil] if body.nil?
      return [0, DeadlineExceeded.new("metric submission deadline exceeded")] if deadline.expired?

      @backoff_policy.reset
      response, error = retry_with_backoff(MAX_RETRIES, deadline: deadline) do
        post(body, request_id, timeout: deadline.remaining)
      end

      if error
        Flare.log "Submission failed: #{error.message} (request_id=#{request_id})" if Flare.respond_to?(:log)
        [0, error]
      else
        Flare.log "Submission succeeded: #{response.code} (request_id=#{request_id})" if Flare.respond_to?(:log)
        [drained.size, nil]
      end
    end

    private

    def build_body(drained, request_id)
      metrics = drained.map do |key, values|
        metric = {
          bucket: format_time(key.bucket),
          namespace: key.namespace,
          service: key.service,
          target: key.target || "",
          operation: key.operation,
          count: values[:count],
          sum_ms: values[:sum_ms],
          error_count: values[:error_count],
          slow_count: values.fetch(:slow_count, 0)
        }
        # Web and job only, and already adding up to count (MetricCounter#to_h).
        if values[:latency_buckets]
          metric[:latency_buckets] = values[:latency_buckets]
          metric[:max_ms] = values[:max_ms]
        end
        metric
      end

      payload = {
        request_id: request_id,
        schema_version: SCHEMA_VERSION,
        project: @project,
        environment: @environment,
        metrics: metrics
      }

      gzip(JSON.generate(payload))
    rescue => e
      warn "[Flare] Failed to build submission body: #{e.message}"
      nil
    end

    def post(body, request_id, timeout: nil)
      raise DeadlineExceeded, "metric submission deadline exceeded" if timeout == 0

      http = Net::HTTP.new(@endpoint.host, @endpoint.port)
      http.use_ssl = @endpoint.scheme == "https"
      http.open_timeout = effective_timeout(@open_timeout, timeout)
      http.read_timeout = effective_timeout(@read_timeout, timeout)
      http.write_timeout = effective_timeout(@write_timeout, timeout) if http.respond_to?(:write_timeout=)

      request_uri = @endpoint.request_uri
      request = Net::HTTP::Post.new(request_uri == "" ? "/" : request_uri)
      request["Content-Type"] = "application/json"
      request["Content-Encoding"] = GZIP_ENCODING
      request["Authorization"] = "Bearer #{@api_key}"
      request["X-Request-Id"] = request_id
      request["X-Schema-Version"] = SCHEMA_VERSION

      # Client + version identifying headers, shared across every Flare-API request.
      ClientHeaders.to_h.each { |name, value| request[name] = value }

      request.body = body
      response = http.request(request)

      code = response.code.to_i

      # Success
      if code >= 200 && code < 300
        return [response, false] # [result, should_retry]
      end

      # Retriable errors: rate limiting, server errors
      if code == 429 || code >= 500
        raise SubmissionError.new(
          "Retriable error: #{code}",
          request_id: request_id,
          response_code: code,
          response_body: response.body
        )
      end

      # Non-retriable client errors (4xx except 429)
      raise ClientError.new(
        "Client error: #{code}",
        request_id: request_id,
        response_code: code,
        response_body: response.body
      )
    end

    def retry_with_backoff(max_attempts, deadline:)
      attempts_remaining = max_attempts
      last_error = nil

      while attempts_remaining > 0
        begin
          return [nil, DeadlineExceeded.new("metric submission deadline exceeded")] if deadline.expired?

          result, should_retry = yield
          return [nil, DeadlineExceeded.new("metric submission deadline exceeded")] if deadline.expired?
          return [result, nil] unless should_retry
        rescue SubmissionError, *RETRIABLE_ERRORS => e
          last_error = e
          attempts_remaining -= 1

          if attempts_remaining > 0
            sleep_time = @backoff_policy.next_interval / 1000.0
            remaining = deadline.remaining
            if remaining && sleep_time >= remaining
              return [nil, DeadlineExceeded.new("metric submission deadline exceeded")]
            end
            sleep(sleep_time)
          end
          next
        rescue => e
          # Unexpected errors - don't retry
          return [nil, e]
        end
      end

      [nil, last_error]
    end

    def effective_timeout(configured_timeout, remaining)
      return configured_timeout unless remaining

      [configured_timeout, remaining].min
    end

    def gzip(string)
      io = StringIO.new
      io.set_encoding("BINARY")
      gz = Zlib::GzipWriter.new(io)
      gz.write(string)
      gz.close
      io.string
    end

    def format_time(time)
      time.utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    end

    def default_project
      if defined?(Rails) && Rails.application
        Rails.application.class.module_parent_name.underscore rescue "rails_app"
      else
        "app"
      end
    end

    def default_environment
      if defined?(Rails)
        Rails.env.to_s
      else
        ENV.fetch("RACK_ENV", "development")
      end
    end
  end
end
