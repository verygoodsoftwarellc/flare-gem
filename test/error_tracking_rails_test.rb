# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "rbconfig"

# Runs a real Rails app in a subprocess so Rails.error, the Rack/ActionPack/
# ActiveJob instrumentation and the span fallback all see the same errors.
class ErrorTrackingRailsTest < Minitest::Test
  SCRIPT = <<~'RUBY'
    require "json"
    require "logger"
    require "rails"
    require "action_controller/railtie"
    require "active_job/railtie"
    require "concurrent/executor/immediate_executor"
    require "flare"

    class BoomController < ActionController::Base
      def show
        raise ArgumentError, "bad id 42"
      end

      def handled
        Rails.error.handle { raise KeyError, "missing" }
        head :ok
      end

      def missing
        raise ActionController::RoutingError, "nope"
      end
    end

    class BoomJob < ActiveJob::Base
      def perform
        raise IOError, "disk"
      end
    end

    class GoneError < StandardError; end

    class GoneJob < ActiveJob::Base
      discard_on GoneError

      def perform
        raise GoneError, "gone"
      end
    end

    class RethrowError < StandardError; end

    class RethrowJob < ActiveJob::Base
      discard_on(GoneError) { raise RethrowError, "rethrown" }

      def perform
        raise GoneError, "gone"
      end
    end

    class FlakyError < StandardError; end

    # Fails once, then succeeds on its retry.
    class FlakyJob < ActiveJob::Base
      retry_on FlakyError, attempts: 2, wait: 0

      def perform
        raise FlakyError, "flaky" if executions == 1
      end
    end

    # Fails every attempt; the last one's error escapes the job.
    class ExhaustedJob < ActiveJob::Base
      retry_on FlakyError, attempts: 2, wait: 0

      def perform
        raise FlakyError, "still flaky"
      end
    end

    # Fails every attempt; the retry_on block handles the last one.
    class GaveUpJob < ActiveJob::Base
      retry_on(FlakyError, attempts: 2, wait: 0) { |_job, _error| }

      def perform
        raise FlakyError, "flaky"
      end
    end

    class App < Rails::Application
      config.eager_load = false
      config.hosts.clear
      config.secret_key_base = "x" * 64
      config.logger = Logger.new(IO::NULL)
      config.active_job.queue_adapter = :inline
      config.action_dispatch.show_exceptions = :all
      config.paths["config/routes.rb"] = []
    end
    Rails.application.initialize!
    Rails.application.routes.draw do
      get "/boom" => "boom#show"
      get "/handled" => "boom#handled"
      get "/missing" => "boom#missing"
    end

    # Queues retries and runs them after the current job, like a real queue,
    # instead of running them inside it.
    QUEUED = []
    class LaterAdapter < ActiveJob::QueueAdapters::InlineAdapter
      def enqueue(job) = QUEUED << job.serialize
      def enqueue_at(job, _timestamp) = enqueue(job)
    end
    ActiveJob::Base.queue_adapter = LaterAdapter.new

    tracker = Flare::ErrorTracker.new(executor: Concurrent::ImmediateExecutor.new)
    Flare::ErrorTracker.current = tracker
    OpenTelemetry::SDK::Trace::Span.prepend(Flare::ErrorTracker::SpanExceptionCapture)
    storage = Flare::MetricStorage.new
    OpenTelemetry.tracer_provider.add_span_processor(Flare.metric_span_processor(storage, error_tracker: tracker))
    Flare.subscribe_to_error_reporter

    request = ->(path) { Rack::MockRequest.new(Rails.application).get(path) }

    # Off until /api/rules says otherwise.
    request.("/boom")
    tracker.record(storage)
    off = storage.drain.keys.count { |k| k.namespace == "error" }

    tracker.apply_rules({ "error_tracking" => true })
    statuses = [request.("/boom").status, request.("/boom").status, request.("/handled").status, request.("/missing").status]
    begin
      ActiveJob::Base.execute(BoomJob.new.serialize)
    rescue IOError
    end
    ActiveJob::Base.execute(GoneJob.new.serialize)
    begin
      ActiveJob::Base.execute(RethrowJob.new.serialize)
    rescue RethrowError
    end
    [FlakyJob, ExhaustedJob, GaveUpJob].each { |job| QUEUED << job.new.serialize }
    while (data = QUEUED.shift)
      begin
        ActiveJob::Base.execute(data)
      rescue FlakyError
      end
    end

    tracker.record(storage)
    drained = storage.drain
    rows = drained.select { |k, _| k.namespace == "error" }.map do |k, v|
      { service: k.service, operation: k.operation, count: v[:count], unhandled: v[:error_count] }
    end
    jobs = drained.select { |k, _| k.namespace == "job" }.map do |k, v|
      { target: k.target, count: v[:count], failed: v[:error_count] }
    end
    # The ActiveJob instrumentation needs Rails 7.1+; where it fits, its job metrics must show up.
    job_spans = OpenTelemetry::Instrumentation::ActiveJob::Instrumentation.instance.compatible?
    puts JSON.generate(off: off, statuses: statuses, rows: rows.sort_by { |r| r[:service] }, jobs: jobs.sort_by { |j| j[:target] },
                       job_spans: job_spans, waiting: tracker.waiting_count)
  RUBY

  def test_rails_errors_count_once_each
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-e", SCRIPT, chdir: File.expand_path("..", __dir__))
    assert status.success?, stderr
    result = JSON.parse(stdout.lines.last)

    assert_equal 0, result["off"], "nothing counted while the gate is off"
    assert_equal [500, 500, 200, 404], result["statuses"]
    assert_equal [
      { "service" => "ArgumentError", "operation" => "BoomController#show", "count" => 2, "unhandled" => 2 },
      { "service" => "FlakyError", "operation" => "ExhaustedJob", "count" => 1, "unhandled" => 1 },
      { "service" => "IOError", "operation" => "BoomJob", "count" => 1, "unhandled" => 1 },
      { "service" => "KeyError", "operation" => "BoomController#handled", "count" => 1, "unhandled" => 0 },
      { "service" => "RethrowError", "operation" => "RethrowJob", "count" => 1, "unhandled" => 1 }
    ], result["rows"], "a job discard_on drops or that retry_on retries or gives up on is not an error, " \
                       "but one whose error escapes the job is"
    if result["job_spans"]
      assert_equal [
        { "target" => "BoomJob", "count" => 1, "failed" => 1 },
        { "target" => "ExhaustedJob", "count" => 2, "failed" => 1 },
        { "target" => "FlakyJob", "count" => 2, "failed" => 0 },
        { "target" => "GaveUpJob", "count" => 2, "failed" => 0 },
        { "target" => "GoneJob", "count" => 1, "failed" => 0 },
        { "target" => "RethrowJob", "count" => 1, "failed" => 1 }
      ], result["jobs"]
    end
    assert_equal 5, result["waiting"], "one sample per distinct error"
  end
end
