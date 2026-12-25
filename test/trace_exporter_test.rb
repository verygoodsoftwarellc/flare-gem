# frozen_string_literal: true

require_relative "test_helper"
require "rails"
require "flare"

class TraceExporterTest < Minitest::Test
  SUCCESS = OpenTelemetry::SDK::Trace::Export::SUCCESS
  FAILURE = OpenTelemetry::SDK::Trace::Export::FAILURE

  SpanData = Struct.new(:name, :trace_id, :span_id, :parent_span_id,
                        :start_timestamp, :end_timestamp, :attributes, :kind, :status, :events, keyword_init: true)

  def setup
    @pool      = Flare::UploadUrlPool.new
    @transport = RecordingTransport.new
    @exporter  = Flare::TraceExporter.new(
      pool:        @pool,
      notify_url:  "https://flare.example/api/traces",
      api_key:     "push_abc",
      project:     "demo-app",
      environment: "production",
      transport:   @transport,
      logger:      Logger.new(IO::NULL)
    )
  end

  def test_happy_path_puts_to_r2_then_notifies_and_returns_success
    @pool.replace([upload("u1")])
    @transport.responses_for(:put)  << http(200)
    @transport.responses_for(:post) << http(202)

    result = @exporter.export([span("a", trace: "t1")])

    assert_equal SUCCESS, result
    assert_equal 1, @transport.calls(:put).length
    assert_equal 1, @transport.calls(:post).length

    put_call = @transport.calls(:put).first
    assert_equal "https://r2/put/u1", put_call[:url]
    assert_equal "gzip", put_call[:headers]["Content-Encoding"]

    post_call = @transport.calls(:post).first
    assert_equal "https://flare.example/api/traces", post_call[:url]
    body = JSON.parse(post_call[:body])
    assert_equal "incoming/env=1/u1.json.gz", body["key"]
    assert_equal "Bearer push_abc", post_call[:headers]["Authorization"]
    assert_equal "demo-app",       post_call[:headers]["Flare-Project"]
    assert_equal "production",     post_call[:headers]["Flare-Environment"]
  end

  def test_sends_the_configured_hostname_with_the_trace
    Flare.configuration.hostname = "web.1"
    @pool.replace([upload("u1")])
    @transport.responses_for(:put)  << http(200)
    @transport.responses_for(:post) << http(202)

    @exporter.export([span("a", trace: "t1")])

    assert_equal "web.1", JSON.parse(Zlib::GzipReader.new(StringIO.new(@transport.calls(:put).first[:body])).read)["host"]
  ensure
    Flare.configuration.hostname = nil
  end

  def test_notify_sends_client_headers_but_r2_put_does_not
    @pool.replace([upload("u1")])
    @transport.responses_for(:put)  << http(200)
    @transport.responses_for(:post) << http(202)

    @exporter.export([span("a", trace: "t1")])

    post_headers = @transport.calls(:post).first[:headers]
    assert_equal "Flare Ruby/#{Flare::VERSION}", post_headers["User-Agent"]
    assert_match %r{\AFlare Ruby/(\S+)}, post_headers["User-Agent"]
    assert_equal "ruby", post_headers["X-Client-Language"]

    # The presigned R2 PUT must NOT carry identifying headers (signed-header set).
    put_headers = @transport.calls(:put).first[:headers]
    assert_nil put_headers["User-Agent"]
    assert_nil put_headers["X-Client-Language"]
    assert_nil put_headers["X-Client-Hostname"]
  end

  def test_groups_spans_by_trace_and_ships_each
    @pool.replace([upload("u1"), upload("u2")])
    2.times { @transport.responses_for(:put)  << http(200) }
    2.times { @transport.responses_for(:post) << http(202) }

    @exporter.export([
      span("a", trace: "t1"),
      span("b", trace: "t1"),
      span("c", trace: "t2")
    ])

    assert_equal 2, @transport.calls(:put).length
    assert_equal 2, @transport.calls(:post).length
  end

  def test_403_from_r2_retries_once_with_next_url
    @pool.replace([upload("u1"), upload("u2")])
    @transport.responses_for(:put)  << http(403) << http(200)
    @transport.responses_for(:post) << http(202)

    result = @exporter.export([span("a", trace: "t1")])

    assert_equal SUCCESS, result
    assert_equal 2, @transport.calls(:put).length
    assert_equal "https://r2/put/u2", @transport.calls(:put).last[:url]
  end

  def test_403_on_retry_records_put_failure_and_returns_failure
    @pool.replace([upload("u1"), upload("u2")])
    @transport.responses_for(:put) << http(403) << http(403)

    result = @exporter.export([span("a", trace: "t1")])

    assert_equal FAILURE, result
    assert_equal 1, @exporter.put_failure_count.value
    assert_equal 0, @transport.calls(:post).length
  end

  def test_empty_pool_returns_failure_and_increments_counter
    result = @exporter.export([span("a", trace: "t1")])
    assert_equal FAILURE, result
    assert_equal 1, @exporter.pool_empty_count.value
    assert_equal 0, @transport.calls(:put).length
  end

  def test_notify_failure_does_not_fail_the_export
    @pool.replace([upload("u1")])
    @transport.responses_for(:put)  << http(200)
    @transport.responses_for(:post) << http(500)

    result = @exporter.export([span("a", trace: "t1")])

    assert_equal SUCCESS, result
    assert_equal 1, @exporter.notify_failure_count.value
  end

  def test_transport_error_on_one_trace_still_ships_the_rest_of_the_batch
    @pool.replace([upload("u1"), upload("u2")])
    @transport.responses_for(:put) << Net::ReadTimeout.new
    @transport.responses_for(:post) << http(202)

    result = @exporter.export([span("a", trace: "t1"), span("b", trace: "t2")])

    assert_equal FAILURE, result
    assert_equal ["https://r2/put/u1", "https://r2/put/u2"], @transport.calls(:put).map { |c| c[:url] }
    assert_equal 1, @transport.calls(:post).length
    assert_equal 1, @exporter.exception_count.value
  end

  def test_unserializable_trace_does_not_use_up_an_upload_url
    @pool.replace([upload("u1")])
    @transport.responses_for(:post) << http(202)
    bad = span("a", trace: "t1")
    bad.attributes = { "ratio" => Float::NAN }

    result = @exporter.export([bad, span("b", trace: "t2")])

    assert_equal FAILURE, result
    assert_equal ["https://r2/put/u1"], @transport.calls(:put).map { |c| c[:url] }
    assert_equal 1, @transport.calls(:post).length
    assert_equal 1, @exporter.exception_count.value
  end

  def test_empty_pool_skips_encoding
    unencodable = span("a", trace: "t1")
    unencodable.attributes = { "ratio" => Float::NAN }

    assert_equal FAILURE, @exporter.export([unencodable])
    assert_equal 1, @exporter.pool_empty_count.value
    assert_equal 0, @exporter.exception_count.value
  end

  def test_handles_no_spans_as_success
    assert_equal SUCCESS, @exporter.export([])
  end

  def test_force_flush_and_shutdown_succeed
    assert_equal SUCCESS, @exporter.force_flush
    assert_equal SUCCESS, @exporter.shutdown
  end

  def test_passes_one_remaining_timeout_through_put_and_notify
    @pool.replace([upload("u1")])
    @transport.responses_for(:put) << http(200)
    @transport.responses_for(:post) << http(202)

    assert_equal SUCCESS, @exporter.export([span("a", trace: "t1")], timeout: 0.5)
    assert_operator @transport.calls(:put).first[:timeout], :<=, 0.5
    assert_operator @transport.calls(:post).first[:timeout], :<, @transport.calls(:put).first[:timeout]
  end

  private

  def span(suffix, trace:)
    SpanData.new(
      name: "span-#{suffix}",
      trace_id: trace,
      span_id: "span-#{suffix}",
      parent_span_id: nil,
      start_timestamp: 0,
      end_timestamp: 10_000_000,
      attributes: {}
    )
  end

  def upload(id, expires_at: Time.now + 60)
    {
      upload_id:  id,
      key:        "incoming/env=1/#{id}.json.gz",
      put_url:    "https://r2/put/#{id}",
      expires_at: expires_at
    }
  end

  def http(code, body: "")
    Flare::HttpTransport::Response.new(code: code.to_s, body: body)
  end

  class RecordingTransport
    def initialize
      @responses = Hash.new { |h, k| h[k] = [] }
      @calls     = Hash.new { |h, k| h[k] = [] }
    end

    def put(url, body, headers, timeout: nil)
      record(:put, url, body, headers, timeout)
    end

    def post(url, body, headers, timeout: nil)
      record(:post, url, body, headers, timeout)
    end

    def responses_for(method) = @responses[method]
    def calls(method)         = @calls[method]

    private

    def record(method, url, body, headers, timeout)
      @calls[method] << { url: url, body: body, headers: headers, timeout: timeout }
      response = @responses[method].shift || Flare::HttpTransport::Response.new(code: "200", body: "")
      raise response if response.is_a?(Exception)

      response
    end
  end
end
