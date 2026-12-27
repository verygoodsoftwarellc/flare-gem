# frozen_string_literal: true

require_relative "test_helper"
require "rails"
require "active_job"
require "flare"

class QueueTimeTest < Minitest::Test
  NOW = Time.at(1_798_000_000, 250_000, :usec)
  ENV_NAMES = %w[FLARE_PROCESS_TYPE FLY_PROCESS_GROUP RENDER_SERVICE_NAME RAILWAY_SERVICE_NAME DYNO KAMAL_CONTAINER_NAME KAMAL_VERSION KAMAL_DESTINATION].freeze

  class LowJob < ActiveJob::Base
    queue_as :low
    def perform; end
  end

  def setup
    @env = ENV_NAMES.to_h { |name| [name, ENV.delete(name)] }
    @previous_storage = Flare.metric_storage
    Flare.metric_storage = @storage = Flare::MetricStorage.new
    forget_process_type
  end

  def teardown
    ENV.update(@env)
    Flare.metric_storage = @previous_storage
    forget_process_type
    Flare.configuration.ignore_request = ->(_request) { false }
    Flare::QueueTime::SidekiqMiddleware.instance_variable_set(:@installed, nil)
  end

  def test_a_request_waits_from_its_proxys_start_whatever_unit_it_uses
    {
      "t=1798000000.100" => 150,          # nginx, seconds
      "1798000000100" => 150,             # Heroku, ms
      "t=1798000000100" => 150,           # kamal-proxy and Thruster, ms
      "t=1798000000100000" => 150,        # Fly, µs
      "1798000000100000000" => 150,       # Render, ns
      "t=1798000000.100, t=1798000000.200" => 150
    }.each do |header, wait_ms|
      request(header)
      key, counter = drain.first

      assert_equal [NOW.utc.min, "queue", "web", "", "request"], [key.bucket.min, key.namespace, key.service, key.target, key.operation], header
      assert_equal [1, wait_ms], counter.values_at(:count, :sum_ms), header
      assert_equal 1, counter[:latency_buckets].sum, header
      assert_equal wait_ms, counter[:max_ms], header
    end
  end

  def test_the_other_header_only_counts_without_the_first
    request(nil, "HTTP_X_QUEUE_START" => "t=1798000000.100")
    assert_equal 150, drain.values.sole[:sum_ms]

    request("1798000000200", "HTTP_X_QUEUE_START" => "t=1798000000.100")
    assert_equal 50, drain.values.sole[:sum_ms], "a client can send the other"
    request("t=1798000000", "HTTP_X_QUEUE_START" => "t=1798000000.100")
    assert_empty drain, "the proxy's own is no use, which doesn't make the other one right"
  end

  def test_a_forked_child_starts_flushing_with_its_first_wait
    restarts = 0
    Flare.stub(:after_fork, -> { restarts += 1 }) do
      Flare::QueueTime.instance_variable_set(:@pid, $$ - 1)
      2.times { request("1798000000100") }
    end

    assert_equal 1, restarts
  end

  def test_a_wait_that_cant_be_right_is_left_out
    [nil, "", "garbage", "t=", "0", "t=1798000000", "1798000005250", "1797999000000", "t=99999999999999999999999"].each do |header|
      request(header)
      assert_empty drain, header.inspect
    end
  end

  def test_a_number_too_long_to_be_a_start_is_never_converted
    Flare::QueueTime.stub(:epoch_seconds, ->(number) { flunk "converted #{number}" }) do
      assert_nil Flare::QueueTime.parse_header("9" * 31)
      assert_nil Flare::QueueTime.parse_header("t=1798000000.#{"1" * 20}")
    end
  end

  def test_a_clock_a_little_ahead_is_no_wait
    request("1798000000900")

    assert_equal 0, drain.values.sole[:sum_ms]
  end

  def test_time_uploading_the_body_isnt_waiting
    request("1797999990250", "puma.request_body_wait" => 9_900)

    assert_equal 100, drain.values.sole[:sum_ms]
  end

  def test_ignored_requests_dont_count
    Flare.configuration.ignore_request = ->(request) { request.path == "/up" }

    request("1798000000100", "PATH_INFO" => "/up")
    request("1798000000100", "PATH_INFO" => "/flare/requests")
    assert_empty drain
    request("1798000000100", "PATH_INFO" => "/upload")
    assert_equal 1, drain.size
  end

  def test_the_apps_ignore_request_is_asked_once_a_request
    asked = 0
    Flare.configuration.ignore_request = ->(_request) { asked += 1; false }
    env = { "HTTP_X_REQUEST_START" => "1798000000100", "PATH_INFO" => "/" }

    Flare::QueueTime.record_request(env, now: NOW)
    refute Flare.ignore_request?(env), "as OpenTelemetry's Rack middleware asks"
    assert_equal 1, asked
  end

  def test_the_middleware_records_before_the_app_runs_and_never_breaks_it
    seen = nil
    app = Flare::QueueTime::Middleware.new(->(_env) { seen = drain; [200, {}, ["ok"]] })
    header = "t=#{((Time.now.to_f - 0.5) * 1_000).round}"

    assert_equal [200, {}, ["ok"]], app.call("HTTP_X_REQUEST_START" => header, "PATH_INFO" => "/")
    assert_in_delta 500, seen.values.sole[:sum_ms], 100

    Flare.configuration.ignore_request = ->(_request) { raise "boom" }
    _, err = capture_io { 2.times { assert_equal 200, app.call("HTTP_X_REQUEST_START" => header, "PATH_INFO" => "/").first } }
    assert_equal 1, err.scan("boom").size, "warns once per process"
  ensure
    Flare::QueueTime.instance_variable_set(:@warned_pid, nil)
  end

  def test_nothing_is_recorded_without_metrics
    Flare.metric_storage = nil

    assert_nil request("1798000000100")
    assert_nil Flare::QueueTime.record_job(queue: "low", ready_at: NOW.to_r, now: NOW)
    assert_nil Flare.record_queue_time(queue: "low", enqueued_at: Time.now)
  end

  def test_a_job_waits_from_when_it_was_queued_or_due_whichever_is_later
    skip unless ActiveJob.gem_version >= Flare::QueueTime::ActiveJobSubscriber::MIN_VERSION

    now = Time.now
    assert_in_delta 5_000, job_wait(enqueued_at: now - 5), 500
    assert_in_delta 2_000, job_wait(enqueued_at: now - 600, scheduled_at: now - 2), 500
    assert_in_delta 5_000, job_wait(enqueued_at: now - 5, scheduled_at: now - 600), 500, "a retry keeps the old time it was due"
  end

  def test_a_real_job_records_its_queue_as_it_starts
    skip unless ActiveJob.gem_version >= Flare::QueueTime::ActiveJobSubscriber::MIN_VERSION

    subscriber = Flare::QueueTime::ActiveJobSubscriber.new.start
    data = LowJob.new.serialize.merge("enqueued_at" => (Time.now - 3).utc.iso8601(9))
    ActiveJob::Base.execute(data)
    key, counter = drain.first
    assert_equal %w[worker low job], [key.service, key.target, key.operation]
    assert_in_delta 3_000, counter[:sum_ms], 500

    LowJob.perform_now
    assert_empty drain, "never queued"
  ensure
    subscriber&.stop
  end

  def test_an_app_can_record_a_job_flare_doesnt_measure
    { Time.now - 5 => 5_000, (Time.now - 5).to_f => 5_000, Time.now.to_i - 5 => 5_500 }.each do |enqueued_at, wait_ms|
      assert_nil Flare.record_queue_time(queue: :low, enqueued_at: enqueued_at)
      key, counter = drain.first
      assert_equal %w[queue worker low job], [key.namespace, key.service, key.target, key.operation]
      assert_in_delta wait_ms, counter[:sum_ms], 1_000, enqueued_at.class
    end

    Flare.record_queue_time(enqueued_at: Time.now)
    assert_equal "default", drain.keys.sole.target
    Flare.record_queue_time(enqueued_at: nil)
    assert_empty drain
  end

  def test_an_apps_queue_name_is_copied_and_always_sendable
    queue = +"low"
    Flare.record_queue_time(queue: queue, enqueued_at: Time.now)
    refute_predicate queue, :frozen?

    Flare.record_queue_time(queue: "caf\xE9".b, enqueued_at: Time.now)
    assert_equal ["low", "caf\uFFFD"], drain.keys.map(&:target).sort_by(&:size)
  end

  def test_recording_a_job_never_raises_and_says_whats_wrong_once
    ["2026-12-27T10:00:00Z", Object.new, BasicObject.new].each do |enqueued_at|
      Flare::QueueTime.instance_variable_set(:@warned_pid, nil)
      _, err = capture_io { 2.times { assert_nil Flare.record_queue_time(enqueued_at: enqueued_at) } }
      assert_equal 1, err.scan(/^\[Flare::QueueTime\] \w+Error: /).size, err
    end
    assert_empty drain
  ensure
    Flare::QueueTime.instance_variable_set(:@warned_pid, nil)
  end

  def test_jobs_before_rails_7_1_dont_count
    subscriber = ActiveJob.stub(:gem_version, Gem::Version.new("7.0.8")) { Flare::QueueTime::ActiveJobSubscriber.new.start }
    ActiveJob::Base.execute(LowJob.new.serialize)

    assert_empty drain
  ensure
    subscriber&.stop
  end

  def test_sidekiq_jobs_count_once_from_sidekiqs_own_time
    middleware = Flare::QueueTime::SidekiqMiddleware.new
    [(Time.now.to_f - 4), ((Time.now.to_f - 4) * 1_000).round].each do |enqueued_at|
      assert_equal :ran, middleware.call(Object.new, { "enqueued_at" => enqueued_at }, "mp3") { :ran }
      key, counter = drain.first
      assert_equal %w[worker mp3 job], [key.service, key.target, key.operation]
      assert_in_delta 4_000, counter[:sum_ms], 500
    end
    assert_equal :ran, middleware.call(Object.new, {}, "mp3") { :ran }
    assert_empty drain

    Flare::QueueTime::SidekiqMiddleware.instance_variable_set(:@installed, true)
    LowJob.stub(:queue_adapter_name, "sidekiq") { assert_nil job_wait(enqueued_at: Time.now - 5) }
  end

  def test_sidekiqs_middleware_goes_first_in_its_server_only
    assert_nil Flare::QueueTime::SidekiqMiddleware.install

    chain = Minitest::Mock.new
    chain.expect(:prepend, nil, [Flare::QueueTime::SidekiqMiddleware])
    config = Object.new
    config.define_singleton_method(:server_middleware) { |&block| block.call(chain) }
    sidekiq = Module.new
    sidekiq.define_singleton_method(:configure_server) { |&block| block.call(config) }
    Object.const_set(:Sidekiq, sidekiq)
    Flare::QueueTime::SidekiqMiddleware.install

    chain.verify
    assert_predicate Flare::QueueTime::SidekiqMiddleware, :installed?
  ensure
    Object.send(:remove_const, :Sidekiq) if defined?(::Sidekiq)
  end

  def test_names_too_long_for_the_ingest_are_cut
    Flare.configuration.process_type = "p" * 200
    Flare::QueueTime.record_job(queue: "q" * 300, ready_at: NOW.to_r - 1, now: NOW)

    Flare::QueueTime.record_job(queue: "q" * 299 + "r", ready_at: NOW.to_r - 1, now: NOW)

    keys = drain.keys
    assert_equal [[100, 255]] * 2, keys.map { |key| [key.service.size, key.target.size] }
    assert_equal 2, keys.uniq(&:target).size, "still two queues"
  end

  def test_the_process_type_comes_from_the_platform
    {
      { "DYNO" => "web.1" } => "web",
      { "DYNO" => "preview_worker.12" } => "preview_worker",
      { "DYNO" => "pro-worker-6f7df4f44d-nq5pr" } => "pro-worker",
      { "FLY_PROCESS_GROUP" => "worker", "FLY_MACHINE_ID" => "e784" } => "worker",
      { "KAMAL_CONTAINER_NAME" => "preachindex-job-4f2a9c1", "KAMAL_VERSION" => "4f2a9c1" } => "job",
      { "KAMAL_CONTAINER_NAME" => "my-shop-web-staging-4f2a9c1", "KAMAL_VERSION" => "4f2a9c1", "KAMAL_DESTINATION" => "staging" } => "web",
      { "RENDER_SERVICE_NAME" => "shop-sidekiq" } => "shop-sidekiq",
      { "RAILWAY_SERVICE_NAME" => "worker" } => "worker",
      { "FLARE_PROCESS_TYPE" => "mailer", "DYNO" => "worker.1" } => "mailer",
      {} => nil
    }.each do |env, expected|
      ENV_NAMES.each { |name| ENV.delete(name) }
      ENV.update(env)
      actual = Flare::Configuration.new.process_type
      expected ? assert_equal(expected, actual, env.inspect) : assert_nil(actual)
    end

    ENV["DYNO"] = "worker.1"
    config = Flare::Configuration.new
    config.process_type = "importer"
    assert_equal "importer", config.process_type
    config.process_type = ""
    assert_equal "worker", config.process_type, "the ingest refuses a whole flush over a blank one"
    config.process_type = ""
    assert_equal "worker", config.process_type, "even once it's been read"
  end

  def test_without_a_platform_its_web_or_worker_by_what_is_running
    with_program_name("puma: cluster worker 0: 123 [app]") do
      Flare::QueueTime.record_job(queue: "default", ready_at: NOW.to_r, now: NOW)
      assert_equal "web", drain.keys.sole.service, "jobs run inside Puma"
    end
    with_program_name("bin/jobs") do
      Flare::QueueTime.record_job(queue: "default", ready_at: NOW.to_r, now: NOW)
      assert_equal "worker", drain.keys.sole.service
    end
  end

  private

  def request(header, env = {})
    Flare::QueueTime.record_request({ "HTTP_X_REQUEST_START" => header, "PATH_INFO" => "/" }.merge(env).compact, now: NOW)
  end

  def job_wait(enqueued_at:, scheduled_at: nil)
    job = LowJob.new
    job.enqueued_at = enqueued_at
    job.scheduled_at = scheduled_at
    Flare::QueueTime::ActiveJobSubscriber.new.handle(job)
    drain.values.first&.fetch(:sum_ms)
  end

  def drain
    @storage.drain
  end

  def forget_process_type
    %i[@process_type @process_type_resolved].each { |name| Flare.configuration.instance_variable_set(name, nil) }
  end

  def with_program_name(name)
    previous = $PROGRAM_NAME
    $PROGRAM_NAME = name
    yield
  ensure
    $PROGRAM_NAME = previous
  end
end
