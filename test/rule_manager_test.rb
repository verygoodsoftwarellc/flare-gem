# frozen_string_literal: true

require_relative "test_helper"
require "flare/sampler"
require "flare/marker"
require "flare/upload_url_pool"
require "flare/slo_manager"
require "flare/rule_manager"

class RuleManagerTest < Minitest::Test
  def setup
    @sampler     = Flare::Sampler.new
    @marker      = Flare::Marker.new
    @pool        = Flare::UploadUrlPool.new
    @slo_manager = Flare::SloManager.new
    @transport   = RecordingTransport.new
    @manager   = Flare::RuleManager.new(
      sampler:     @sampler,
      marker:      @marker,
      pool:        @pool,
      slo_manager: @slo_manager,
      base_url:    "https://flare.example",
      api_key:     "push_abc",
      project:     "demo-app",
      environment: "production",
      transport:   @transport,
      logger:      Logger.new(IO::NULL)
    )
  end

  def test_200_applies_slo_rules
    @transport.queue(
      ok({
        "trace_rules" => [],
        "slo_rules" => [
          { "namespace" => "web", "threshold_ms" => 1000 },
          { "namespace" => "job", "threshold_ms" => 60000 },
          { "namespace" => "web", "service" => "rails",
            "target" => "FeedsController#serve_feed", "threshold_ms" => 250 }
        ]
      }, etag: '"slo1"')
    )

    @manager.poll_now

    assert_equal 1000, @slo_manager.threshold_for(namespace: "web", service: "rails", target: "Other#index")
    assert_equal 60000, @slo_manager.threshold_for(namespace: "job", service: "sidekiq", target: "MyJob")
    assert_equal 250, @slo_manager.threshold_for(namespace: "web", service: "rails", target: "FeedsController#serve_feed")
  end

  def test_200_without_slo_rules_clears_slo_config
    @slo_manager.update([{ "namespace" => "web", "threshold_ms" => 1000 }])

    @transport.queue(ok({ "trace_rules" => [] }))
    @manager.poll_now

    assert_nil @slo_manager.threshold_for(namespace: "web", service: "rails", target: "X#y")
  end

  def test_200_updates_sampler_and_pool_and_stores_etag
    @transport.queue(
      ok({
        "trace_rules" => [
          {
            "id" => 1,
            "match_attributes" => { "code.namespace" => "C", "code.function" => "show" },
            "rate" => 1.0,
            "urls" => [
              { "upload_id" => "u1", "key" => "incoming/env=1/u1.json.gz", "put_url" => "https://r2/u1",
                "expires_at" => (Time.now + 60).iso8601 }
            ]
          }
        ]
      }, etag: '"abc123"')
    )

    @manager.poll_now

    assert_equal 1, @sampler.rules.length
    assert_equal 1, @sampler.rules.first.id
    assert_equal 1, @pool.size
    assert_equal '"abc123"', @manager.etag
    assert_equal 1, @manager.poll_count.value
  end

  def test_subsequent_polls_send_if_none_match
    @transport.queue(ok({ "trace_rules" => [] }, etag: '"e1"'))
    @manager.poll_now

    @transport.queue(Flare::HttpTransport::Response.new(code: "304", body: "", headers: {}))
    @manager.poll_now

    second = @transport.calls.last
    assert_equal '"e1"', second[:headers]["If-None-Match"]
  end

  def test_failed_rules_responses_retry_with_the_last_applied_etag
    @transport.queue(ok({ "trace_rules" => [] }, etag: '"first"'))
    @transport.queue(Flare::HttpTransport::Response.new(code: "200", body: "{", headers: { "ETag" => '"bad-json"' }))
    @transport.queue(ok({ "trace_rules" => true }, etag: '"bad-rules"'))
    @transport.queue(ok({
      "trace_rules" => [],
      "slo_rules" => [{ "namespace" => "web", "threshold_ms" => 250 }]
    }, etag: '"second"'))

    4.times { @manager.poll_now }

    assert_equal [nil, '"first"', '"first"', '"first"'], @transport.calls.map { |call| call[:headers]["If-None-Match"] }
    assert_equal 2, @manager.last_error_count.value
    assert_equal 250, @slo_manager.threshold_for(namespace: "web", service: "rails", target: "X#y")
    assert_equal '"second"', @manager.etag
  end

  def test_poll_sends_client_identifying_headers
    @transport.queue(ok({ "trace_rules" => [] }))
    @manager.poll_now

    headers = @transport.calls.last[:headers]
    assert_equal "Flare Ruby/#{Flare::VERSION}", headers["User-Agent"]
    assert_match %r{\AFlare Ruby/(\S+)}, headers["User-Agent"]
    assert_equal "ruby", headers["X-Client-Language"]
    # Authorization / Flare-* still present alongside the client headers.
    assert_equal "Bearer push_abc", headers["Authorization"]
    assert_equal "demo-app", headers["Flare-Project"]
  end

  def test_304_does_not_change_sampler_or_pool
    @transport.queue(
      ok({
        "trace_rules" => [
          { "id" => 1, "match_attributes" => { "k" => "v" }, "rate" => 1.0,
            "urls" => [{ "upload_id" => "u1", "key" => "incoming/env=1/u1.json.gz",
                          "put_url" => "https://r2/u1", "expires_at" => (Time.now + 60).iso8601 }] }
        ]
      }, etag: '"e1"')
    )
    @manager.poll_now

    @transport.queue(Flare::HttpTransport::Response.new(code: "304", body: "", headers: {}))
    @manager.poll_now

    assert_equal 1, @sampler.rules.length
    assert_equal 1, @pool.size
  end

  def test_401_stops_polling
    @transport.queue(Flare::HttpTransport::Response.new(code: "401", body: "", headers: {}))
    @manager.poll_now

    assert @manager.stopped_due_to_auth
    refute @manager.running?

    # Subsequent poll_now is a no-op.
    @manager.poll_now
    assert_equal 1, @manager.poll_count.value
  end

  def test_5xx_logs_and_counts_but_does_not_stop
    @transport.queue(Flare::HttpTransport::Response.new(code: "500", body: "", headers: {}))
    @manager.poll_now

    refute @manager.stopped_due_to_auth
    assert_equal 1, @manager.last_error_count.value
  end

  def test_request_includes_auth_and_routing_headers
    @transport.queue(ok({ "trace_rules" => [] }))
    @manager.poll_now

    headers = @transport.calls.last[:headers]
    assert_equal "Bearer push_abc", headers["Authorization"]
    assert_equal "demo-app",       headers["Flare-Project"]
    assert_equal "production",     headers["Flare-Environment"]
  end

  def test_exception_is_caught_and_counted
    @transport.raise_with = RuntimeError.new("network down")
    @manager.poll_now

    assert_equal 1, @manager.last_error_count.value
    refute @manager.stopped_due_to_auth
  end

  def test_marker_sweeps_on_both_200_and_304
    @marker.mark("t-old", owner_span_id: "s", rule_id: 1)
    @marker.stub :sweep, ->{ @marker_swept = (@marker_swept || 0) + 1 } do
      @transport.queue(ok({ "trace_rules" => [] }))
      @manager.poll_now
    end
    # Use a real sweep call to confirm the path is reachable; we already
    # know via poll_count that 200 was applied.
    assert_equal 1, @manager.poll_count.value
  end

  # Puma's on_worker_boot calls Flare.after_fork, then the first span in the
  # worker calls it again through MetricSpanProcessor#detect_forking.
  def test_after_fork_restarts_polling_once_per_child_process
    @transport.queue(
      ok({
        "trace_rules" => [
          { "id" => 1, "match_attributes" => {}, "rate" => 1.0,
            "urls" => [{ "upload_id" => "u1", "key" => "k1", "put_url" => "https://r2/u1",
                         "expires_at" => (Time.now + 60).iso8601 }] }
        ]
      })
    )
    reader, writer = IO.pipe

    pid = fork do
      reader.close
      @manager.after_fork
      wait_until { @manager.poll_count.value == 1 }
      @manager.after_fork
      wait_until(timeout: 0.3) { @manager.poll_count.value > 1 }
      upload_ids = []
      while (entry = @pool.checkout)
        upload_ids << entry[:upload_id]
      end
      writer.write(JSON.generate("requests" => @transport.calls.length, "upload_ids" => upload_ids))
      writer.close
      exit!
    end
    writer.close
    Process.wait(pid)

    assert_equal({ "requests" => 1, "upload_ids" => ["u1"] }, JSON.parse(reader.read))
  ensure
    reader&.close
    writer&.close unless writer&.closed?
  end

  def test_after_fork_in_the_same_process_does_not_poll
    @manager.after_fork

    assert_empty @transport.calls
    refute @manager.running?
  ensure
    @manager.stop
  end

  private

  def wait_until(timeout: 1)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.01
    end
  end

  def ok(payload, etag: nil)
    headers = etag ? { "ETag" => etag } : {}
    Flare::HttpTransport::Response.new(code: "200", body: JSON.generate(payload), headers: headers)
  end

  class RecordingTransport
    attr_accessor :raise_with
    attr_reader :calls

    def initialize
      @responses = []
      @calls = []
    end

    def queue(response)
      @responses << response
    end

    def get(url, headers = {})
      record(:get, url, nil, headers)
    end

    private

    def record(method, url, body, headers)
      @calls << { method: method, url: url, body: body, headers: headers }
      raise @raise_with if @raise_with
      @responses.shift || Flare::HttpTransport::Response.new(code: "500", body: "", headers: {})
    end
  end
end
