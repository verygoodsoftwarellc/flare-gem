# frozen_string_literal: true

require_relative "test_helper"
require "flare/marker"
require "flare/filtering_span_processor"
require "flare/metric_storage"
require "flare/metric_span_processor"
require "flare/slo_manager"

unless defined?(GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError)
  module GoodJob
    module ActiveJobExtensions
      module Concurrency
        class ConcurrencyExceededError < StandardError; end
        class ThrottleExceededError < ConcurrencyExceededError; end
      end
    end
  end
end

class MetricSpanProcessorTest < Minitest::Test
  class RetryLaterError < StandardError; end
  class RetrySoonerError < RetryLaterError; end

  def setup
    @storage = Flare::MetricStorage.new
    @http_config = Flare::HttpMetricsConfig.new
    @processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, ignore_errors: Flare::Configuration::DEFAULT_IGNORE_ERRORS)
  end

  def test_slo_failure_reads_finished_span_data_after_a_discard
    tracer = OpenTelemetry::SDK::Trace::TracerProvider.new.tracer("test")
    job_span = lambda do |name|
      tracer.start_root_span("#{name} process", kind: :consumer,
                             attributes: { "messaging.system" => "active_job", "code.namespace" => name })
    end

    gone = job_span.("GoneJob")
    discard = tracer.start_span("GoneJob discard", with_parent: OpenTelemetry::Trace.context_with_span(gone),
                                attributes: { "messaging.system" => "active_job" })
    discard.finish
    @processor.on_finish(discard)
    gone.status = OpenTelemetry::Trace::Status.error("Unexpected ActiveJob Error GoneError")
    gone.finish

    boom = job_span.("BoomJob")
    boom.record_exception(IOError.new("disk"))
    boom.status = OpenTelemetry::Trace::Status.error("disk")
    boom.finish

    assert_nil @processor.slo_failure(gone.to_span_data), "a discarded job isn't a failure"
    assert_equal "error", @processor.slo_failure(boom.to_span_data), "a later failed job still is"
  ensure
    Thread.current[Flare::MetricSpanProcessor::HANDLED_JOB_KEY] = nil
  end

  # With metrics off only the trace processor sees spans, and its SLO check
  # must still know a retried attempt wasn't a failure.
  def test_trace_processor_notes_a_retry_for_its_slo_check
    tracer = OpenTelemetry::SDK::Trace::TracerProvider.new.tracer("test")
    slo_check = Flare::MetricSpanProcessor.new(storage: nil)
    traces = Flare::FilteringSpanProcessor.new(exporter: OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new, marker: Flare::Marker.new,
                                               slo_check: slo_check, logger: Logger.new(IO::NULL))

    job = tracer.start_root_span("FlakyJob process", kind: :consumer,
                                 attributes: { "messaging.system" => "active_job", "code.namespace" => "FlakyJob" })
    retry_span = tracer.start_span("default enqueue_retry", with_parent: OpenTelemetry::Trace.context_with_span(job),
                                   attributes: { "messaging.system" => "active_job" })
    retry_span.finish
    traces.on_finish(retry_span)
    job.status = OpenTelemetry::Trace::Status.error("Unexpected ActiveJob Error FlakyError")
    job.finish

    assert_nil slo_check.slo_failure(job.to_span_data)
  ensure
    traces&.shutdown(timeout: 1)
    Thread.current[Flare::MetricSpanProcessor::HANDLED_JOB_KEY] = nil
  end

  def test_sql_metric_names_ignore_words_inside_values_and_comments
    {
      "SELECT 'x from hunter2' AS a FROM posts" => ["posts", "SELECT"],
      "UPDATE posts SET title = 'y into hunter2' WHERE id = 1" => ["posts", "UPDATE"],
      "/* hunter2 */ SELECT 1 FROM posts" => ["posts", "SELECT"],
      "SELECT 'unterminated from hunter2" => ["primary", "SELECT"],
    }.each do |statement, (target, operation)|
      @processor.on_end(MockSpan.new(
        kind: :internal,
        parent_span_id: "abc",
        attributes: { "db.system" => "sqlite", "db.name" => "primary", "db.statement" => statement },
        start_ns: 0,
        end_ns: 1_000_000
      ))

      key = @storage.drain.keys.first
      assert_equal [target, operation], [key.target, key.operation], statement
    end
  end

  def test_non_sql_systems_get_no_names_from_the_statement
    {
      { "db.system" => "clickhouse", "db.statement" => "SELECT 'x from hunter2' FROM events" } => ["events", "SELECT"],
      { "db.system" => "cassandra", "db.statement" => "SELECT * FROM events WHERE a = 'x'" } => ["events", "SELECT"],
      { "db.system" => "snowflake", "db.statement" => %(SELECT 1 FROM "hunter2") } => ["unknown", "SELECT"],
      { "db.system" => "mongodb", "db.operation" => "find", "db.mongodb.collection" => "users", "db.statement" => %({"filter":{"a":"?"}}) } => ["users", "FIND"],
      { "db.system" => "mongodb", "db.statement" => %({"find":"hunter2"}) } => ["unknown", "query"],
      { "db.system" => "couchbase", "db.statement" => %({"a":"hunter2"}) } => ["unknown", "query"],
      { "db.system" => "mystery", "db.statement" => "hunter2 x" } => ["unknown", "query"],
      { "db.system" => "etcd", "db.statement" => "PUT x", "db.operation" => "hunter2 x" } => ["unknown", "PUT"],
      { "db.system" => "etcd", "db.operation" => "get" } => ["unknown", "GET"],
      { "db.system" => "etcd", "db.operation" => "secret word" } => ["unknown", "query"],
      { "db.system" => "etcd", "db.name" => "main", "db.statement" => "GET x" } => ["main", "GET"],
    }.each do |attributes, expected|
      @processor.on_end(MockSpan.new(kind: :client, parent_span_id: "abc", attributes: attributes, start_ns: 0, end_ns: 1_000_000))

      key = @storage.drain.keys.first
      assert_equal expected, [key.target, key.operation], attributes.inspect
    end
  end

  def test_sqlite_metric_names_survive_double_quoted_names_and_ignore_double_quoted_values
    {
      'SELECT "posts".* FROM "posts" WHERE "posts"."id" = ?' => "posts",
      'INSERT INTO "posts" ("a") VALUES (?)' => "posts",
      'UPDATE "posts" SET "a" = ?' => "posts",
      'SELECT "x from hunter2" AS a FROM posts' => "posts",
    }.each do |statement, target|
      @processor.on_end(MockSpan.new(kind: :internal, parent_span_id: "abc", attributes: { "db.system" => "sqlite", "db.statement" => statement }, start_ns: 0, end_ns: 1_000_000))

      assert_equal target, @storage.drain.keys.first.target, statement
    end
  end

  def test_sql_metric_names_the_table_the_statement_works_on
    {
      # Active Record's upsert_all on Postgres, with its updated_at condition.
      %(INSERT INTO "activities" ("id","name","created_at","updated_at") VALUES (1, 'a', '2026-11-20', '2026-11-20') ON CONFLICT ("id") DO UPDATE SET updated_at=(CASE WHEN (("activities"."name" IS NOT DISTINCT FROM excluded."name")) THEN "activities".updated_at ELSE CURRENT_TIMESTAMP END),"name"=excluded."name" RETURNING "id") => ["activities", "INSERT"],
      "INSERT INTO `activities` (`id`,`name`) VALUES (1, 'a') ON DUPLICATE KEY UPDATE `name`=VALUES(`name`)" => ["activities", "INSERT"],
      %(INSERT INTO "archived_posts" SELECT * FROM "posts" WHERE id < 5) => ["archived_posts", "INSERT"],
      %(UPDATE "posts" SET "rank" = (SELECT COUNT(*) FROM "votes" WHERE votes.post_id = posts.id)) => ["posts", "UPDATE"],
      %(UPDATE "posts" SET "author_name" = "users"."name" FROM "users" WHERE "users"."id" = "posts"."user_id") => ["posts", "UPDATE"],
      %(SELECT "templates"."id", (SELECT COALESCE(jsonb_object_agg(format.key, format.value), '{}'::jsonb) FROM jsonb_each("templates"."formats") AS format) AS formats FROM "templates" WHERE "templates"."id" = 1) => ["templates", "SELECT"],
      %(SELECT EXTRACT(YEAR FROM "posts"."created_at") AS year, COUNT(*) FROM "posts" GROUP BY 1) => ["posts", "SELECT"],
      %(SELECT COUNT(*) FROM (SELECT DISTINCT "posts"."id" FROM "posts" LIMIT 10) subquery_for_count) => ["posts", "SELECT"],
      %(DELETE FROM "sessions" WHERE "sessions"."id" IN (SELECT "sessions"."id" FROM "sessions" LIMIT 5)) => ["sessions", "DELETE"],
      %(WITH RECURSIVE tree AS (SELECT "folders".* FROM "folders" WHERE "folders"."id" = 1 UNION ALL SELECT "folders".* FROM "folders" JOIN tree ON "folders"."parent_id" = tree.id) SELECT * FROM tree) => ["folders", "WITH"],
    }.each do |statement, (target, operation)|
      @processor.on_end(MockSpan.new(kind: :internal, parent_span_id: "abc", attributes: { "db.system" => "postgresql", "db.name" => "primary", "db.statement" => statement }, start_ns: 0, end_ns: 1_000_000))

      key = @storage.drain.keys.first
      assert_equal [target, operation], [key.target, key.operation], statement
    end
  end

  def test_http_metric_paths_drop_segments_with_userinfo
    @http_config.host("api.example.com", :all)
    @processor.on_end(MockSpan.new(kind: :client, parent_span_id: "abc", attributes: { "http.request.method" => "GET", "http.host" => "api.example.com", "http.target" => "/a/u:hunter2@b/@bob", "http.status_code" => 200 }, start_ns: 0, end_ns: 1_000_000))

    assert_equal "GET /a/:token/@bob", @storage.drain.keys.first.target
  end

  def test_http_metric_drops_userinfo_and_fragment
    @http_config.host("api.example.com", :all)
    @processor.on_end(MockSpan.new(
      kind: :client,
      parent_span_id: "abc",
      attributes: { "http.request.method" => "GET", "http.host" => "user:hunter2@api.example.com", "http.target" => "/items#hunter2", "http.status_code" => 200 },
      start_ns: 0,
      end_ns: 1_000_000
    ))

    key = @storage.drain.keys.first
    assert_equal "api.example.com", key.service
    assert_equal "GET /items", key.target
  end

  def test_web_request_creates_metric
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => 200,
        "code.namespace" => "UsersController",
        "code.function" => "show"
      },
      start_ns: 0,
      end_ns: 100_000_000 # 100ms
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "web", key.namespace
    assert_equal "rails", key.service
    assert_equal "UsersController#show", key.target
    assert_equal "2xx", key.operation
  end

  def test_web_request_error_tracking
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => 500,
        "code.namespace" => "UsersController",
        "code.function" => "show"
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    result = @storage.drain
    counter = result.values.first
    assert_equal 1, counter[:error_count]
  end

  def test_web_request_with_transaction_name_uses_it
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => 200,
        Flare::TRANSACTION_NAME_ATTRIBUTE => "RestApi::Routes::Audits#get"
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "web", key.namespace
    assert_equal "rails", key.service
    assert_equal "RestApi::Routes::Audits#get", key.target
    assert_equal "2xx", key.operation
  end

  def test_web_request_transaction_name_overrides_controller
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => 200,
        "code.namespace" => "UsersController",
        "code.function" => "show",
        Flare::TRANSACTION_NAME_ATTRIBUTE => "CustomName#action"
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "CustomName#action", key.target
  end

  def test_skips_web_requests_without_controller
    # Requests that don't hit a Rails controller (assets, favicon, bot probes)
    # should not be tracked as web metrics
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => 404,
        "http.target" => "/favicon.ico",
        "http.method" => "GET"
      },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    assert @storage.empty?
  end

  def test_background_job_with_transaction_name_uses_it
    span = MockSpan.new(
      kind: :consumer,
      parent_span_id: nil,
      name: "MyJob process",
      attributes: {
        "messaging.system" => "sidekiq",
        Flare::TRANSACTION_NAME_ATTRIBUTE => "CustomWorker"
      },
      start_ns: 0,
      end_ns: 50_000_000
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "job", key.namespace
    assert_equal "CustomWorker", key.target
    assert_equal "perform", key.operation
  end

  def test_background_job_creates_metric
    span = MockSpan.new(
      kind: :consumer,
      parent_span_id: nil,
      name: "MyJob process",
      attributes: {
        "code.namespace" => "MyJob",
        "code.function" => "perform",
        "messaging.system" => "sidekiq"
      },
      start_ns: 0,
      end_ns: 50_000_000 # 50ms
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "job", key.namespace
    assert_equal "sidekiq", key.service
    assert_equal "MyJob", key.target
    assert_equal "perform", key.operation
  end

  def test_background_job_sidekiq_uses_job_class_attribute
    span = MockSpan.new(
      kind: :consumer,
      parent_span_id: nil,
      name: "ImportWorker process",
      attributes: {
        "messaging.system" => "sidekiq",
        "messaging.sidekiq.job_class" => "ImportWorker",
        "messaging.destination" => "default"
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "job", key.namespace
    assert_equal "sidekiq", key.service
    assert_equal "ImportWorker", key.target
    assert_equal "ImportWorker process", key.operation
  end

  def test_database_span_creates_metric
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "db.system" => "postgresql",
        "db.name" => "myapp_production",
        "db.sql.table" => "users",
        "db.operation" => "SELECT"
      },
      start_ns: 0,
      end_ns: 5_000_000 # 5ms
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "db", key.namespace
    assert_equal "postgresql", key.service
    assert_equal "users", key.target
    assert_equal "SELECT", key.operation
  end

  def test_long_statements_name_the_metric_from_their_start_only
    insert = "INSERT INTO cards (number) VALUES ('#{"sk_cut_secret" * 1_000}')"
    late_from = "SELECT #{"a, " * 2_000}b FROM late_table"

    [[insert, "cards", "INSERT"], [late_from, "app_db", "SELECT"]].each do |statement, target, operation|
      @processor.on_finish(MockSpan.new(
        kind: :client,
        parent_span_id: "abc123",
        attributes: { "db.system" => "postgresql", "db.name" => "app_db", "db.statement" => statement },
        start_ns: 0,
        end_ns: 1_000_000
      ))
      key = @storage.drain.keys.first
      assert_equal target, key.target
      assert_equal operation, key.operation
    end
  end

  def test_redis_span_creates_metric
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "db.system" => "redis",
        "db.redis.database_index" => "0",
        "db.operation" => "GET"
      },
      start_ns: 0,
      end_ns: 1_000_000 # 1ms
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "db", key.namespace
    assert_equal "redis", key.service
    assert_equal "0", key.target
    assert_equal "get", key.operation
  end

  def test_http_client_span_creates_metric
    @http_config.host("api.stripe.com", :all)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "POST",
        "http.host" => "api.stripe.com",
        "http.target" => "/v1/charges",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 200_000_000 # 200ms
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "http", key.namespace
    assert_equal "api.stripe.com", key.service
    assert_equal "POST /v1/charges", key.target
    assert_equal "2xx", key.operation
  end

  def test_http_client_span_without_response_counts_as_error
    span = MockSpan.new(
      kind: :client,
      parent_span_id: nil,
      attributes: {"http.method" => "POST", "http.host" => "api.stripe.com"},
      status: OpenTelemetry::Trace::Status.error("Net::ReadTimeout")
    )

    @processor.on_end(span)

    key, counter = @storage.drain.first
    assert_equal "unknown", key.operation
    assert_equal 1, counter[:error_count]
  end

  def test_http_client_span_4xx_does_not_count_as_error
    span = MockSpan.new(
      kind: :client,
      parent_span_id: nil,
      attributes: {"http.method" => "GET", "http.host" => "api.stripe.com", "http.status_code" => 404},
      status: OpenTelemetry::Trace::Status.error
    )

    @processor.on_end(span)

    key, counter = @storage.drain.first
    assert_equal "4xx", key.operation
    assert_equal 0, counter[:error_count]
  end

  def test_duration_calculation
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => 200,
        "code.namespace" => "UsersController",
        "code.function" => "index"
      },
      start_ns: 1_000_000_000, # 1 second mark
      end_ns: 1_150_000_000 # 1.15 second mark = 150ms duration
    )

    @processor.on_end(span)

    result = @storage.drain
    counter = result.values.first
    assert_equal 150, counter[:sum_ms]
  end

  # Latency buckets use the same whole-millisecond duration as sum_ms.
  def test_web_requests_count_latency_buckets_from_the_rounded_duration
    [1_400_000, 1_600_000, 1_000_400_000, 1_000_600_000].each do |end_ns|
      @processor.on_end(web_span(status: 200, start_ns: 0, end_ns: end_ns))
    end

    values = @storage.drain.values.first
    assert_equal 4, values[:count]
    assert_equal 1 + 2 + 1000 + 1001, values[:sum_ms]
    assert_equal [1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 1], values[:latency_buckets]
    assert_equal 1001, values[:max_ms]
  end

  def test_jobs_count_latency_buckets
    @processor.on_end(MockSpan.new(kind: :consumer, parent_span_id: nil, name: "MyJob process",
                                   attributes: { "code.namespace" => "MyJob", "code.function" => "perform", "messaging.system" => "sidekiq" },
                                   start_ns: 0, end_ns: 3_000_000_000))

    values = @storage.drain.values.first
    assert_equal [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1], values[:latency_buckets]
    assert_equal 3000, values[:max_ms]
  end

  def test_only_web_and_job_metrics_count_latency_buckets
    [
      web_span(status: 200, start_ns: 0, end_ns: 5_000_000),
      MockSpan.new(kind: :consumer, parent_span_id: nil, name: "MyJob process", attributes: { "code.namespace" => "MyJob", "messaging.system" => "sidekiq" }, end_ns: 5_000_000),
      MockSpan.new(kind: :client, parent_span_id: "abc", attributes: { "db.system" => "postgresql", "db.sql.table" => "users", "db.operation" => "SELECT" }, end_ns: 5_000_000),
      MockSpan.new(kind: :client, parent_span_id: "abc", attributes: { "http.method" => "GET", "http.host" => "api.example.com", "http.status_code" => 200 }, end_ns: 5_000_000),
      MockSpan.new(kind: :internal, parent_span_id: "abc", name: "cache_read.active_support", attributes: { "hit" => true, "store" => "redis" }, end_ns: 5_000_000),
      MockSpan.new(kind: :internal, parent_span_id: "abc", name: "render_template.action_view", attributes: { "identifier" => "app/views/users/show.html.erb" }, end_ns: 5_000_000)
    ].each { |span| @processor.on_end(span) }

    drained = @storage.drain
    assert_equal %w[cache db http job view web], drained.keys.map(&:namespace).sort
    drained.each do |key, values|
      if %w[web job].include?(key.namespace)
        assert_equal [0, 0, 1], values[:latency_buckets], key.namespace
        assert_equal 5, values[:max_ms], key.namespace
      else
        refute values.key?(:latency_buckets), key.namespace
        refute values.key?(:max_ms), key.namespace
      end
    end
  end

  def test_server_span_with_remote_parent_creates_web_metric
    # Server spans may have a remote parent from distributed trace propagation
    # (e.g., traceparent header). They still represent the web request handled
    # by this application and should be tracked.
    span = MockSpan.new(
      kind: :server,
      parent_span_id: "abc123def456",
      attributes: {
        "http.status_code" => 200,
        "code.namespace" => "OrdersController",
        "code.function" => "create"
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "web", key.namespace
    assert_equal "rails", key.service
    assert_equal "OrdersController#create", key.target
    assert_equal "2xx", key.operation
  end

  def test_ignores_spans_without_timestamps
    span = MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {},
      start_ns: nil,
      end_ns: nil
    )

    @processor.on_end(span)

    assert @storage.empty?
  end

  def test_force_flush_returns_success
    result = @processor.force_flush
    assert_equal OpenTelemetry::SDK::Trace::Export::SUCCESS, result
  end

  def test_shutdown_returns_success
    result = @processor.shutdown
    assert_equal OpenTelemetry::SDK::Trace::Export::SUCCESS, result
  end

  def test_http_path_normalizes_numeric_ids
    @http_config.host("api.example.com", :all)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.example.com",
        "http.target" => "/users/12345/posts/67890",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /users/:id/posts/:id", key.target
  end

  def test_http_path_normalizes_uuids
    @http_config.host("api.example.com", :all)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.example.com",
        "http.target" => "/items/550e8400-e29b-41d4-a716-446655440000",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /items/:uuid", key.target
  end

  def test_http_path_normalizes_mongo_ids
    @http_config.host("api.example.com", :all)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.example.com",
        "http.target" => "/documents/507f1f77bcf86cd799439011",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /documents/:id", key.target
  end

  def test_http_path_normalizes_long_tokens
    @http_config.host("api.example.com", :all)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.example.com",
        "http.target" => "/verify/a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /verify/:token", key.target
  end

  def test_http_path_preserves_static_segments
    @http_config.host("api.example.com", :all)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.example.com",
        "http.target" => "/api/v1/users/search",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /api/v1/users/search", key.target
  end

  def test_on_finish_contains_errors_and_warns_once
    storage = Object.new
    storage.define_singleton_method(:increment) { |*_args, **_opts| raise ArgumentError, "boom" }
    processor = Flare::MetricSpanProcessor.new(storage: storage, http_metrics_config: @http_config)
    span = MockSpan.new(kind: :server, parent_span_id: nil, attributes: { "http.status_code" => 200, "code.namespace" => "UsersController" })

    _out, err = capture_io { 2.times { processor.on_finish(span) } }

    assert_equal 1, err.scan("ArgumentError: boom").length

    reader, writer = IO.pipe
    pid = fork do
      reader.close
      $stderr = writer
      processor.on_finish(span)
      exit!(0)
    end
    writer.close
    Process.wait(pid)
    assert_includes reader.read, "on_finish failed", "a forked worker should warn again"
  end

  # Cache metric tests

  def test_cache_read_hit_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_read.active_support",
      attributes: {
        "key" => "user:12345:stats",
        "hit" => true,
        "store" => "ActiveSupport::Cache::RedisCacheStore"
      },
      start_ns: 0,
      end_ns: 2_000_000
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "cache", key.namespace
    assert_equal "redis", key.service
    assert_equal "read.hit", key.target
    assert_equal "read.hit", key.operation
  end

  def test_cache_read_miss_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_read.active_support",
      attributes: {
        "key" => "user:12345:stats",
        "hit" => false,
        "store" => "ActiveSupport::Cache::RedisCacheStore"
      },
      start_ns: 0,
      end_ns: 2_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "cache", key.namespace
    assert_equal "read.miss", key.operation
  end

  def test_cache_write_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_write.active_support",
      attributes: {
        "key" => "session:abc123",
        "store" => "ActiveSupport::Cache::MemCacheStore"
      },
      start_ns: 0,
      end_ns: 3_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "cache", key.namespace
    assert_equal "memcache", key.service
    assert_equal "write", key.target
    assert_equal "write", key.operation
  end

  def test_cache_delete_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_delete.active_support",
      attributes: {
        "key" => "fragment/users/list",
        "store" => "ActiveSupport::Cache::FileStore"
      },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "cache", key.namespace
    assert_equal "file", key.service
    assert_equal "delete", key.target
    assert_equal "delete", key.operation
  end

  def test_cache_exist_hit_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_exist?.active_support",
      attributes: {
        "key" => "lock:job:42",
        "exist" => true,
        "store" => "ActiveSupport::Cache::MemoryStore"
      },
      start_ns: 0,
      end_ns: 500_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "cache", key.namespace
    assert_equal "memory", key.service
    assert_equal "exist.hit", key.target
    assert_equal "exist.hit", key.operation
  end

  def test_cache_exist_miss_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_exist?.active_support",
      attributes: {
        "key" => "lock:job:99",
        "exist" => false,
        "store" => "ActiveSupport::Cache::MemoryStore"
      },
      start_ns: 0,
      end_ns: 500_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "exist.miss", key.operation
  end

  def test_cache_fetch_hit_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_fetch_hit.active_support",
      attributes: {
        "key" => "api:response:latest",
        "store" => "ActiveSupport::Cache::RedisCacheStore"
      },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "cache", key.namespace
    assert_equal "redis", key.service
    assert_equal "fetch_hit", key.target
    assert_equal "fetch_hit", key.operation
  end

  def test_cache_unknown_store_fallback
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_read.active_support",
      attributes: {
        "key" => "test:key",
        "hit" => true,
        "store" => "MyApp::CustomCacheStore"
      },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "custom", key.service
  end

  # Rails 8's default production cache store.
  def test_cache_solid_cache_store
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_read.active_support",
      attributes: {
        "key" => "test:key",
        "hit" => true,
        "store" => "SolidCache::Store"
      },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "solid_cache", key.service
  end

  def test_cache_missing_store_uses_unknown
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "cache_write.active_support",
      attributes: { "key" => "test:key" },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "unknown", key.service
  end

  # View metric tests

  def test_view_template_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "render_template.action_view",
      attributes: {
        "identifier" => "/Users/john/myapp/app/views/users/show.html.erb"
      },
      start_ns: 0,
      end_ns: 10_000_000
    )

    @processor.on_end(span)

    assert_equal 1, @storage.size
    key = @storage.drain.keys.first
    assert_equal "view", key.namespace
    assert_equal "actionview", key.service
    assert_equal "users/show.html.erb", key.target
    assert_equal "template", key.operation
  end

  def test_view_partial_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "render_partial.action_view",
      attributes: {
        "identifier" => "/Users/john/myapp/app/views/shared/_header.html.erb"
      },
      start_ns: 0,
      end_ns: 5_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "view", key.namespace
    assert_equal "shared/_header.html.erb", key.target
    assert_equal "partial", key.operation
  end

  def test_view_layout_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "render_layout.action_view",
      attributes: {
        "identifier" => "/Users/john/myapp/app/views/layouts/application.html.erb"
      },
      start_ns: 0,
      end_ns: 15_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "view", key.namespace
    assert_equal "layouts/application.html.erb", key.target
    assert_equal "layout", key.operation
  end

  def test_view_collection_creates_metric
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "render_collection.action_view",
      attributes: {
        "identifier" => "/Users/john/myapp/app/views/posts/_post.html.erb"
      },
      start_ns: 0,
      end_ns: 20_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "view", key.namespace
    assert_equal "posts/_post.html.erb", key.target
    assert_equal "collection", key.operation
  end

  def test_view_missing_identifier_uses_unknown
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "render_template.action_view",
      attributes: {},
      start_ns: 0,
      end_ns: 5_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "view", key.namespace
    assert_equal "unknown", key.target
  end

  def test_view_identifier_without_app_views_uses_basename
    span = MockSpan.new(
      kind: :internal,
      parent_span_id: "abc123",
      name: "render_template.action_view",
      attributes: {
        "identifier" => "inline template"
      },
      start_ns: 0,
      end_ns: 1_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "inline template", key.target
  end

  def test_database_span_extracts_table_from_sql_when_db_sql_table_missing
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "db.system" => "mysql",
        "db.name" => "primary",
        "db.statement" => "SELECT `users`.* FROM `users` WHERE `users`.`id` = 1",
        "db.operation" => "SELECT"
      },
      start_ns: 0,
      end_ns: 5_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "db", key.namespace
    assert_equal "users", key.target
  end

  def test_database_span_falls_back_to_db_name_when_no_sql
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "db.system" => "mysql",
        "db.name" => "primary",
        "db.operation" => "SELECT"
      },
      start_ns: 0,
      end_ns: 5_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "primary", key.target
  end

  def test_database_span_extracts_table_from_insert_sql
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "db.system" => "mysql",
        "db.name" => "primary",
        "db.statement" => "INSERT INTO `orders` (`user_id`, `total`) VALUES (1, 99.99)",
        "db.operation" => "INSERT"
      },
      start_ns: 0,
      end_ns: 5_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "orders", key.target
  end

  def test_database_span_extracts_table_from_update_sql
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "db.system" => "mysql",
        "db.name" => "cache",
        "db.statement" => "UPDATE `sessions` SET `updated_at` = NOW() WHERE `id` = 5",
        "db.operation" => "UPDATE"
      },
      start_ns: 0,
      end_ns: 5_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "sessions", key.target
  end

  # HTTP metrics config tests

  def test_http_unconfigured_host_uses_star
    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "unknown-api.example.com",
        "http.target" => "/v1/users/123",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET *", key.target
  end

  def test_http_allow_matches_path
    @http_config.host "api.stripe.com" do |h|
      h.allow %r{/v1/charges}
    end

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "POST",
        "http.host" => "api.stripe.com",
        "http.target" => "/v1/charges/12345",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "POST /v1/charges/:id", key.target
  end

  def test_http_allow_unmatched_path_uses_star
    @http_config.host "api.stripe.com" do |h|
      h.allow %r{/v1/charges}
    end

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.stripe.com",
        "http.target" => "/v1/customers/cus_abc123",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET *", key.target
  end

  def test_http_map_uses_custom_replacement
    @http_config.host "api.example.com" do |h|
      h.map %r{/v1/connect/[\w-]+/transfers}, "/v1/connect/:account/transfers"
    end

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "POST",
        "http.host" => "api.example.com",
        "http.target" => "/v1/connect/acct_abc123/transfers",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "POST /v1/connect/:account/transfers", key.target
  end

  def test_http_allow_first_match_wins
    @http_config.host "api.example.com" do |h|
      h.map %r{/v1/users}, "/v1/users-custom"
      h.allow %r{/v1/users}
    end

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "api.example.com",
        "http.target" => "/v1/users/123",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    @processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /v1/users-custom", key.target
  end

  def test_http_default_config_allows_flare_dev
    config = Flare::HttpMetricsConfig::DEFAULT
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: config)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "POST",
        "http.host" => "flare.am",
        "http.target" => "/api/metrics",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "POST /api/metrics", key.target
  end

  def test_http_default_config_allows_ingest_service
    config = Flare::HttpMetricsConfig::DEFAULT
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: config)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "POST",
        "http.host" => "ingest.flare.am",
        "http.target" => "/api/metrics",
        "http.status_code" => 202
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "POST /api/metrics", key.target
  end

  def test_http_default_config_allows_flippercloud_adapter
    config = Flare::HttpMetricsConfig::DEFAULT
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: config)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "www.flippercloud.io",
        "http.target" => "/adapter/features",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /adapter/features", key.target
  end

  def test_http_default_config_normalizes_flippercloud_feature_name
    config = Flare::HttpMetricsConfig::DEFAULT
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: config)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "www.flippercloud.io",
        "http.target" => "/adapter/features/my_feature_flag",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET /adapter/features/:name", key.target
  end

  def test_http_default_config_normalizes_flippercloud_gate
    config = Flare::HttpMetricsConfig::DEFAULT
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: config)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "POST",
        "http.host" => "www.flippercloud.io",
        "http.target" => "/adapter/features/my_feature/boolean",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "POST /adapter/features/:name/:gate", key.target
  end

  def test_http_default_config_stars_unknown_host
    config = Flare::HttpMetricsConfig::DEFAULT
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: config)

    span = MockSpan.new(
      kind: :client,
      parent_span_id: "abc123",
      attributes: {
        "http.method" => "GET",
        "http.host" => "random-api.example.com",
        "http.target" => "/some/path",
        "http.status_code" => 200
      },
      start_ns: 0,
      end_ns: 100_000_000
    )

    processor.on_end(span)

    key = @storage.drain.keys.first
    assert_equal "GET *", key.target
  end

  # SLO slow_count tests

  def test_web_over_threshold_counts_slow
    slo = Flare::SloManager.new
    slo.update([{ "namespace" => "web", "threshold_ms" => 100 }])
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, slo_manager: slo)

    processor.on_end(web_span(status: 200, start_ns: 0, end_ns: 150_000_000)) # 150ms > 100

    counter = @storage.drain.values.first
    assert_equal 1, counter[:slow_count]
    assert_equal 0, counter[:error_count]
  end

  def test_web_under_threshold_not_slow
    slo = Flare::SloManager.new
    slo.update([{ "namespace" => "web", "threshold_ms" => 100 }])
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, slo_manager: slo)

    processor.on_end(web_span(status: 200, start_ns: 0, end_ns: 50_000_000)) # 50ms < 100

    counter = @storage.drain.values.first
    assert_equal 0, counter[:slow_count]
  end

  def test_web_errored_and_slow_counts_error_only
    slo = Flare::SloManager.new
    slo.update([{ "namespace" => "web", "threshold_ms" => 100 }])
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, slo_manager: slo)

    # 500 (error) AND over threshold -> disjoint: error only, not slow.
    processor.on_end(web_span(status: 500, start_ns: 0, end_ns: 150_000_000))

    counter = @storage.drain.values.first
    assert_equal 1, counter[:error_count]
    assert_equal 0, counter[:slow_count]
  end

  def test_web_untracked_when_no_threshold
    slo = Flare::SloManager.new # empty -> no threshold
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, slo_manager: slo)

    processor.on_end(web_span(status: 200, start_ns: 0, end_ns: 5_000_000_000)) # very slow

    counter = @storage.drain.values.first
    assert_equal 0, counter[:slow_count]
  end

  def test_web_no_slo_manager_never_slow
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config)

    processor.on_end(web_span(status: 200, start_ns: 0, end_ns: 5_000_000_000))

    counter = @storage.drain.values.first
    assert_equal 0, counter[:slow_count]
  end

  def test_web_per_op_override_applies
    slo = Flare::SloManager.new
    slo.update([
      { "namespace" => "web", "threshold_ms" => 1000 },
      { "namespace" => "web", "service" => "rails", "target" => "UsersController#show", "threshold_ms" => 100 }
    ])
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, slo_manager: slo)

    processor.on_end(web_span(status: 200, start_ns: 0, end_ns: 150_000_000)) # 150ms > 100 override

    counter = @storage.drain.values.first
    assert_equal 1, counter[:slow_count]
  end

  def test_background_over_threshold_counts_slow
    slo = Flare::SloManager.new
    slo.update([{ "namespace" => "job", "threshold_ms" => 100 }])
    processor = Flare::MetricSpanProcessor.new(storage: @storage, http_metrics_config: @http_config, slo_manager: slo)

    span = MockSpan.new(
      kind: :consumer,
      parent_span_id: nil,
      name: "MyJob process",
      attributes: { "code.namespace" => "MyJob", "code.function" => "perform", "messaging.system" => "sidekiq" },
      start_ns: 0,
      end_ns: 200_000_000 # 200ms > 100
    )

    processor.on_end(span)

    counter = @storage.drain.values.first
    assert_equal 1, counter[:slow_count]
  end

  # slo_failure: the verdict FilteringSpanProcessor uses for failures-only trace rules

  def test_slo_failure_is_slow_for_a_request_over_its_threshold
    processor = slo_judge("web" => 100)

    assert_equal "slow", processor.slo_failure(web_span(status: 200, start_ns: 0, end_ns: 150_000_000))
  end

  def test_slo_failure_is_nil_for_a_request_within_its_threshold
    processor = slo_judge("web" => 100)

    assert_nil processor.slo_failure(web_span(status: 200, start_ns: 0, end_ns: 50_000_000))
  end

  def test_slo_failure_is_error_for_a_5xx_even_when_it_is_also_slow
    processor = slo_judge("web" => 100)

    assert_equal "error", processor.slo_failure(web_span(status: 500, start_ns: 0, end_ns: 150_000_000))
    assert_equal "error", processor.slo_failure(web_span(status: 503, start_ns: 0, end_ns: 10_000_000))
    assert_nil processor.slo_failure(web_span(status: 404, start_ns: 0, end_ns: 10_000_000))
  end

  def test_slo_failure_is_slow_for_a_job_over_its_threshold
    processor = slo_judge("job" => 100)
    job = MockSpan.new(
      kind: :consumer,
      parent_span_id: nil,
      attributes: { "code.namespace" => "MyJob", "code.function" => "perform", "messaging.system" => "sidekiq" },
      start_ns: 0,
      end_ns: 200_000_000
    )

    assert_equal "slow", processor.slo_failure(job)
  end

  def test_slo_failure_honors_ignore_errors_like_error_count
    processor = Flare::MetricSpanProcessor.new(storage: nil, ignore_errors: ["Throttled"], slo_manager: Flare::SloManager.new)

    assert_nil processor.slo_failure(failed_job_span("Throttled"))
    assert_equal "error", processor.slo_failure(failed_job_span("RuntimeError"))
  end

  def test_slo_failure_is_nil_for_spans_that_are_not_requests_or_jobs
    processor = slo_judge("web" => 1, "job" => 1)
    query = MockSpan.new(kind: :client, parent_span_id: "p", attributes: { "db.system" => "mysql" }, end_ns: 5_000_000_000)
    asset = MockSpan.new(kind: :server, parent_span_id: nil, attributes: { "http.status_code" => 200 }, end_ns: 5_000_000_000)

    assert_nil processor.slo_failure(query)
    assert_nil processor.slo_failure(asset), "a request that never reached a controller has no SLO"
  end

  def slo_judge(thresholds)
    slo = Flare::SloManager.new
    slo.update(thresholds.map { |namespace, ms| { "namespace" => namespace, "threshold_ms" => ms } })
    Flare::MetricSpanProcessor.new(storage: nil, http_metrics_config: @http_config, slo_manager: slo)
  end

  def web_span(status:, start_ns:, end_ns:)
    MockSpan.new(
      kind: :server,
      parent_span_id: nil,
      attributes: {
        "http.status_code" => status,
        "code.namespace" => "UsersController",
        "code.function" => "show"
      },
      start_ns: start_ns,
      end_ns: end_ns
    )
  end

  def test_default_ignores_good_job_concurrency_errors_and_subclasses
    @processor.on_end(failed_job_span("GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError"))
    @processor.on_end(failed_job_span("GoodJob::ActiveJobExtensions::Concurrency::ThrottleExceededError"))

    assert_equal({ count: 2, sum_ms: 100, error_count: 0, slow_count: 0, latency_buckets: [0, 0, 0, 0, 0, 2], max_ms: 50 }, @storage.drain.values.first)
  end

  def test_exception_not_ignored_still_counts_as_error
    @processor.on_end(failed_job_span("RuntimeError"))

    assert_equal({ count: 1, sum_ms: 50, error_count: 1, slow_count: 0, latency_buckets: [0, 0, 0, 0, 0, 1], max_ms: 50 }, @storage.drain.values.first)
  end

  def test_error_status_without_exception_event_still_counts_as_error
    @processor.on_end(failed_job_span(nil))

    assert_equal 1, @storage.drain.values.first[:error_count]
  end

  # Regression: ISSUE-001 — a retried exception is recorded on the child
  # enqueue_retry span, so the job's process span only has the status.
  # Found by /qa on 2026-11-11
  def test_ignores_retried_exception_named_only_in_the_job_status
    span = failed_job_span("GoodJob::ActiveJobExtensions::Concurrency::ThrottleExceededError")
    span.events.clear
    @processor.on_end(span)

    assert_equal({ count: 1, sum_ms: 50, error_count: 0, slow_count: 0, latency_buckets: [0, 0, 0, 0, 0, 1], max_ms: 50 }, @storage.drain.values.first)
  end

  def test_custom_ignore_errors_match_the_class_and_its_subclasses
    processor = Flare::MetricSpanProcessor.new(storage: @storage, ignore_errors: Flare::Configuration::DEFAULT_IGNORE_ERRORS + [RetryLaterError.name])

    processor.on_end(failed_job_span(RetryLaterError.name))
    processor.on_end(failed_job_span(RetrySoonerError.name))
    processor.on_end(failed_job_span("GoodJob::ActiveJobExtensions::Concurrency::ThrottleExceededError"))
    processor.on_end(failed_job_span("ArgumentError"))

    assert_equal({ count: 4, sum_ms: 200, error_count: 1, slow_count: 0, latency_buckets: [0, 0, 0, 0, 0, 4], max_ms: 50 }, @storage.drain.values.first)
  end

  def test_ignore_errors_match_unloadable_classes_by_exact_name
    processor = Flare::MetricSpanProcessor.new(storage: @storage, ignore_errors: ["Missing::RetryError"])

    processor.on_end(failed_job_span("Missing::RetryError"))
    processor.on_end(failed_job_span("Missing::RetryErrorSubclass"))

    assert_equal 1, @storage.drain.values.first[:error_count]
  end

  def test_replacing_ignore_errors_counts_every_exception
    processor = Flare::MetricSpanProcessor.new(storage: @storage, ignore_errors: [])

    processor.on_end(failed_job_span("GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError"))

    assert_equal 1, @storage.drain.values.first[:error_count]
  end

  def test_ignore_errors_apply_to_database_and_http_spans
    exception = exception_event("GoodJob::ActiveJobExtensions::Concurrency::ConcurrencyExceededError")
    @processor.on_end(MockSpan.new(kind: :client, parent_span_id: "abc", attributes: { "db.system" => "postgresql", "db.statement" => "SELECT 1 FROM posts" }, status: OpenTelemetry::Trace::Status.error, events: [exception]))
    @processor.on_end(MockSpan.new(kind: :client, parent_span_id: "abc", attributes: { "http.method" => "GET", "http.host" => "api.example.com" }, status: OpenTelemetry::Trace::Status.error, events: [exception]))

    drained = @storage.drain
    assert_equal %w[db http], drained.keys.map(&:namespace).sort
    assert_equal [0, 0], drained.values.map { |counter| counter[:error_count] }
  end

  def test_configuration_defaults_ignore_errors_without_sharing_the_default_list
    config = Flare::Configuration.new
    config.ignore_errors << "MyError"

    assert_equal Flare::Configuration::DEFAULT_IGNORE_ERRORS + ["MyError"], config.ignore_errors
    assert_equal Flare::Configuration::DEFAULT_IGNORE_ERRORS, Flare::Configuration.new.ignore_errors
    assert_equal "ActiveRecord::RecordNotFound", config.ignore_errors.delete("ActiveRecord::RecordNotFound")
  end

  # Mock span class for testing
  class MockSpan
    attr_reader :kind, :parent_span_id, :name, :attributes, :start_timestamp, :end_timestamp, :status, :events

    def initialize(kind:, parent_span_id:, attributes: {}, start_ns: 0, end_ns: 100_000_000, name: "test_span", status: nil, events: nil)
      @kind = kind
      @parent_span_id = parent_span_id
      @name = name
      @attributes = attributes
      @start_timestamp = start_ns
      @end_timestamp = end_ns
      @status = status
      @events = events
    end
  end

  private

  def failed_job_span(exception_type)
    MockSpan.new(
      kind: :consumer,
      parent_span_id: nil,
      name: "ThrottledJob process",
      attributes: { "code.namespace" => "ThrottledJob", "code.function" => "perform", "messaging.system" => "active_job" },
      end_ns: 50_000_000,
      status: OpenTelemetry::Trace::Status.error("Unexpected ActiveJob Error #{exception_type}"),
      events: exception_type ? [exception_event(exception_type)] : []
    )
  end

  def exception_event(exception_type)
    OpenTelemetry::SDK::Trace::Event.new("exception", { "exception.type" => exception_type, "exception.message" => exception_type })
  end
end
