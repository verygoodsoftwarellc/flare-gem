# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"

ENV["RAILS_ENV"] = "test"

require "rails"
require "action_controller/railtie"
require "action_view/railtie"

TMP_DIR = Dir.mktmpdir

require_relative "../lib/flare"

Flare.configure do |c|
  c.database_path = File.join(TMP_DIR, "flare_test.sqlite3")
end

class TestApp < Rails::Application
  config.eager_load = false
  config.hosts.clear
  config.secret_key_base = "test_secret_key_base_for_flare_tests"
  config.active_support.deprecation = :silence

  # Avoid conflict with engine auto-mount
  config.paths["config/routes.rb"] = []
  config.action_controller.allow_forgery_protection = false
end

Rails.application.initialize!

class IntegrationTest < Minitest::Test
  include Rack::Test::Methods

  def app
    Rails.application
  end

  def setup
    @db_path = Flare.configuration.database_path

    Flare.reset_storage!
    Flare.storage.clear_all
  end

  def teardown
    cleanup_tracing_bootstrap if @touched_tracing_bootstrap
    Flare.storage.clear_all
  end

  def prepare_tracing_bootstrap
    @touched_tracing_bootstrap = true
    @previous_tracing_config = {
      url: Flare.configuration.url,
      key: Flare.configuration.key,
      tracing_enabled: Flare.configuration.tracing_enabled
    }
    @previous_sampler = OpenTelemetry.tracer_provider.sampler if OpenTelemetry.tracer_provider.respond_to?(:sampler)

    Flare.configuration.url = "https://flare.example"
    Flare.configuration.key = "push_123"
    Flare.configuration.tracing_enabled = true
  end

  def cleanup_tracing_bootstrap
    Flare.trace_span_processor&.shutdown(timeout: 1)
    Flare.rule_manager&.stop
    Flare.instance_variable_get(:@web_marker_subscriber)&.stop

    %i[
      @sampler
      @marker
      @upload_url_pool
      @trace_exporter
      @trace_span_processor
      @trace_health_reporter
      @web_marker_subscriber
      @rule_manager
    ].each { |ivar| Flare.remove_instance_variable(ivar) if Flare.instance_variable_defined?(ivar) }

    if @previous_tracing_config
      Flare.configuration.url = @previous_tracing_config[:url]
      Flare.configuration.key = @previous_tracing_config[:key]
      Flare.configuration.tracing_enabled = @previous_tracing_config[:tracing_enabled]
    end
    OpenTelemetry.tracer_provider.sampler = @previous_sampler if @previous_sampler && OpenTelemetry.tracer_provider.respond_to?(:sampler=)
  end

  def test_start_rule_manager_uses_finalized_configuration
    prepare_tracing_bootstrap

    rule_manager_args = nil
    fake_manager = FakeRuleManager.new
    Flare::RuleManager.stub :new, ->(**args) { rule_manager_args = args; fake_manager } do
      Flare.start_rule_manager
    end

    assert Flare.sampler
    assert Flare.marker
    assert Flare.upload_url_pool
    assert Flare.trace_span_processor
    assert Flare.trace_health_reporter
    assert_same fake_manager, Flare.rule_manager
    assert fake_manager.started
    assert_equal "https://flare.example", rule_manager_args[:base_url]
    assert_equal "push_123", rule_manager_args[:api_key]
  end

  def test_tracing_sampler_records_requests_with_unsampled_remote_parent
    prepare_tracing_bootstrap
    Flare.setup_tracing_components

    tracer = OpenTelemetry.tracer_provider.tracer("flare-test")
    remote_context = OpenTelemetry::Trace::SpanContext.new(
      trace_id: "\x01".b * 16,
      span_id: "\x02".b * 8,
      trace_flags: OpenTelemetry::Trace::TraceFlags::DEFAULT,
      remote: true
    )
    parent = OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(remote_context))

    span = tracer.start_span("GET /users", kind: :server, with_parent: parent)

    assert span.recording?
  ensure
    span&.finish if span&.respond_to?(:finish)
  end

  def test_tracing_sampler_does_not_export_just_because_remote_parent_is_sampled
    prepare_tracing_bootstrap
    Flare.setup_tracing_components

    tracer = OpenTelemetry.tracer_provider.tracer("flare-test")
    remote_context = OpenTelemetry::Trace::SpanContext.new(
      trace_id: "\x01".b * 16,
      span_id: "\x02".b * 8,
      trace_flags: OpenTelemetry::Trace::TraceFlags::SAMPLED,
      remote: true
    )
    parent = OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(remote_context))

    span = tracer.start_span("GET /users", kind: :server, with_parent: parent)

    assert span.recording?
    refute span.context.trace_flags.sampled?
  ensure
    span&.finish if span&.respond_to?(:finish)
  end

  def set_duration(milliseconds_by_trace)
    db = SQLite3::Database.new(@db_path)
    milliseconds_by_trace.each do |trace_id, ms|
      db.execute("UPDATE flare_spans SET end_timestamp = start_timestamp + ? WHERE trace_id = ?", [ms * 1_000_000, trace_id])
    end
    db.close
  end

  def assert_listed_in_order(body, *names)
    positions = names.map { |name| body.index(name) || flunk("#{name} isn't listed") }
    assert_equal positions.sort, positions, "expected #{names.join(", ")} in that order"
  end

  def create_request_span(trace_id:, name: "GET /users", method: "GET", status: 200, controller: "UsersController", action: "index")
    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    now = Time.now.utc.iso8601(6)
    start_ts = Time.now.to_i * 1_000_000_000
    end_ts = start_ts + 100_000_000 # 100ms

    db.execute(<<~SQL, [name, "server", "span_#{trace_id}", trace_id, Flare::MISSING_PARENT_ID, start_ts, end_ts, 0, 0, 0, now, now])
      INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, total_recorded_properties, total_recorded_events, total_recorded_links, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id = db.last_insert_row_id

    db.execute(<<~SQL, ["http.request.method", "\"#{method}\"", 0, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    db.execute(<<~SQL, ["http.response.status_code", status.to_s, 1, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    db.execute(<<~SQL, ["url.path", "\"/users\"", 0, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    db.execute(<<~SQL, ["code.namespace", "\"#{controller}\"", 0, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    db.execute(<<~SQL, ["code.function", "\"#{action}\"", 0, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id
  end

  def create_job_span(trace_id:, name: "MyJob process", job_class: "MyJob", queue: "default")
    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    now = Time.now.utc.iso8601(6)
    start_ts = Time.now.to_i * 1_000_000_000
    end_ts = start_ts + 50_000_000 # 50ms

    db.execute(<<~SQL, [name, "consumer", "span_#{trace_id}", trace_id, Flare::MISSING_PARENT_ID, start_ts, end_ts, 0, 0, 0, now, now])
      INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, total_recorded_properties, total_recorded_events, total_recorded_links, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id = db.last_insert_row_id

    db.execute(<<~SQL, ["code.namespace", "\"#{job_class}\"", 0, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    db.execute(<<~SQL, ["messaging.destination", "\"#{queue}\"", 0, "Flare::Span", span_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id
  end

  def create_query_span(trace_id:, parent_span_id:, name: "sql.active_record", statement: "SELECT * FROM users", query_name: nil)
    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    now = Time.now.utc.iso8601(6)
    start_ts = Time.now.to_i * 1_000_000_000
    end_ts = start_ts + 5_000_000 # 5ms

    db.execute(<<~SQL, [name, "internal", "child_span_#{rand(10000)}", trace_id, parent_span_id, start_ts, end_ts, 0, 0, 0, now, now])
      INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, total_recorded_properties, total_recorded_events, total_recorded_links, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id = db.last_insert_row_id

    { "db.statement" => statement, "name" => query_name }.compact.each do |key, value|
      db.execute(<<~SQL, [key, "\"#{value}\"", 0, "Flare::Span", span_id, now, now])
        INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      SQL
    end

    span_id
  end

  def create_exception_span(trace_id:, parent_span_id:, exception_type: "RuntimeError", exception_message: "Something went wrong")
    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    now = Time.now.utc.iso8601(6)
    start_ts = Time.now.to_i * 1_000_000_000
    end_ts = start_ts + 1_000_000 # 1ms

    db.execute(<<~SQL, ["exception", "internal", "exc_span_#{rand(10000)}", trace_id, parent_span_id, start_ts, end_ts, 0, 1, 0, now, now])
      INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, total_recorded_properties, total_recorded_events, total_recorded_links, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id = db.last_insert_row_id

    db.execute(<<~SQL, [span_id, "exception", now, now])
      INSERT INTO flare_events (span_id, name, created_at, updated_at)
      VALUES (?, ?, ?, ?)
    SQL

    event_id = db.last_insert_row_id

    db.execute(<<~SQL, ["exception.type", "\"#{exception_type}\"", 0, "Flare::Event", event_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    db.execute(<<~SQL, ["exception.message", "\"#{exception_message}\"", 0, "Flare::Event", event_id, now, now])
      INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    SQL

    span_id
  end

  def test_rack_untraces_only_flare_dashboard_and_asset_paths
    untraced = OpenTelemetry::Instrumentation::Rack::Instrumentation.instance.config[:untraced_requests]

    %w[/flare /flare/ /flare/requests /flare-assets/flare.css].each do |path|
      assert untraced.call(Rack::MockRequest.env_for(path)), "expected #{path} to be untraced"
    end

    %w[/flares /flare-ups /flareon/1 /flare-assets-admin /users].each do |path|
      refute untraced.call(Rack::MockRequest.env_for(path)), "expected #{path} to be traced"
    end
  end

  def test_sidekiq_middleware_installs_before_the_apps_initializers
    names = Flare::Engine.instance.initializers.select { |initializer| initializer.name == "flare.sidekiq" }

    assert_equal [:load_config_initializers], names.map(&:before)
  end

  def test_how_long_a_request_waited_is_recorded_first_thing_in_the_stack
    assert_equal Flare::QueueTime::Middleware, Rails.application.middleware.first.klass

    previous = Flare.metric_storage
    Flare.metric_storage = Flare::MetricStorage.new
    header "X-Request-Start", "t=#{((Time.now.to_f - 0.4) * 1_000).round}"
    get "/no-such-page"

    key, counter = Flare.metric_storage.drain.find { |metric, _| metric.namespace == "queue" }
    assert_equal ["web", "", "request"], [key.service, key.target, key.operation]
    assert_in_delta 400, counter[:sum_ms], 300
  ensure
    Flare.metric_storage = previous
  end

  def test_requests_index_empty
    get "/flare/requests"

    assert last_response.ok?, "Expected 200, got #{last_response.status}"
    assert_includes last_response.body, "Requests"
  end

  def test_requests_index_with_data
    create_request_span(trace_id: "trace_001", name: "GET /users", method: "GET", status: 200)
    create_request_span(trace_id: "trace_002", name: "POST /users", method: "POST", status: 201)

    get "/flare/requests"

    assert last_response.ok?
    assert_includes last_response.body, "UsersController"
    assert_includes last_response.body, "badge-get"
    assert_includes last_response.body, "badge-post"
  end

  def test_requests_sort_slowest_first_and_keep_filters
    create_request_span(trace_id: "quick", controller: "QuickController")
    create_request_span(trace_id: "slow", controller: "SlowController")
    create_request_span(trace_id: "medium", controller: "MediumController")
    create_request_span(trace_id: "excluded", controller: "ExcludedController", method: "POST")
    set_duration("quick" => 1, "slow" => 900, "medium" => 50, "excluded" => 5000)

    get "/flare/requests", { method: "GET", offset: 0 }
    assert_listed_in_order last_response.body, "MediumController", "SlowController", "QuickController"
    sort_link = last_response.body[/<a[^>]*sort-link[^>]*>/]
    assert_includes sort_link, "/flare/requests?method=GET&amp;sort=slowest"
    refute_includes sort_link, "offset"
    refute_includes last_response.body, 'name="sort"'

    get "/flare/requests", { method: "GET", sort: "slowest" }
    assert_listed_in_order last_response.body, "SlowController", "MediumController", "QuickController"
    refute_includes last_response.body, "ExcludedController"
    assert_includes last_response.body[/<a[^>]*sort-link[^>]*>/], %(href="/flare/requests?method=GET")
    assert_includes last_response.body, %(name="sort" id="sort" value="slowest")
  end

  def test_jobs_sort_slowest_first
    create_job_span(trace_id: "slow", job_class: "SlowJob")
    create_job_span(trace_id: "quick", job_class: "QuickJob")
    set_duration("quick" => 1, "slow" => 900)

    get "/flare/jobs", { sort: "slowest" }

    assert_listed_in_order last_response.body, "SlowJob", "QuickJob"
  end

  def test_span_lists_sort_slowest_first
    create_query_span(trace_id: "slow", parent_span_id: "root", statement: "SELECT slow")
    create_query_span(trace_id: "quick", parent_span_id: "root", statement: "SELECT quick")
    set_duration("quick" => 1, "slow" => 900)

    get "/flare/spans/queries", { sort: "slowest" }

    assert_listed_in_order last_response.body, "SELECT slow", "SELECT quick"
  end

  def test_exceptions_sort_slowest_first
    create_exception_span(trace_id: "slow", parent_span_id: "root", exception_message: "slow failure")
    create_exception_span(trace_id: "quick", parent_span_id: "root", exception_message: "quick failure")
    set_duration("quick" => 1, "slow" => 900)

    get "/flare/spans/exceptions", { sort: "slowest" }

    assert_listed_in_order last_response.body, "slow failure", "quick failure"
  end

  def test_an_unknown_sort_stays_newest_first
    create_request_span(trace_id: "older", controller: "OlderController")
    create_request_span(trace_id: "newer", controller: "NewerController")

    get "/flare/requests", { sort: "x; DROP TABLE flare_spans" }
    assert last_response.ok?
    assert_listed_in_order last_response.body, "NewerController", "OlderController"

    get "/flare/requests", { sort: { a: "b" } }
    assert last_response.ok?
  end

  def test_requests_index_filters_by_status
    create_request_span(trace_id: "trace_001", status: 200)
    create_request_span(trace_id: "trace_002", status: 500)

    get "/flare/requests", { status: "2xx" }

    assert last_response.ok?
    assert_includes last_response.body, "200"
  end

  def test_requests_index_filters_by_method
    create_request_span(trace_id: "trace_001", method: "GET")
    create_request_span(trace_id: "trace_002", method: "POST")

    get "/flare/requests", { method: "GET" }

    assert last_response.ok?
  end

  def test_requests_show
    create_request_span(trace_id: "trace_show_001", name: "GET /users", controller: "UsersController", action: "index")

    get "/flare/requests/trace_show_001"

    assert last_response.ok?
    assert_includes last_response.body, "GET /users"
  end

  def test_requests_show_not_found
    get "/flare/requests/nonexistent_trace"

    assert last_response.redirect?
    follow_redirect!
    assert last_response.ok?
  end

  def test_requests_show_with_child_spans
    create_request_span(trace_id: "trace_with_children", name: "GET /users")

    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    row = db.execute("SELECT span_id FROM flare_spans WHERE trace_id = ?", ["trace_with_children"]).first
    parent_span_id = row["span_id"]

    create_query_span(trace_id: "trace_with_children", parent_span_id: parent_span_id, statement: "SELECT * FROM users")

    get "/flare/requests/trace_with_children"

    assert last_response.ok?
    assert_includes last_response.body, "GET /users"
  end

  def test_requests_show_marks_active_record_bookkeeping_for_copy_for_ai
    create_request_span(trace_id: "trace_bookkeeping", name: "GET /posts")
    parent = "span_trace_bookkeeping"
    create_query_span(trace_id: "trace_bookkeeping", parent_span_id: parent, statement: "SELECT * FROM posts", query_name: "Post Load")
    create_query_span(trace_id: "trace_bookkeeping", parent_span_id: parent, statement: "PRAGMA table_xinfo(posts)", query_name: "SCHEMA")
    create_query_span(trace_id: "trace_bookkeeping", parent_span_id: parent, statement: "BEGIN immediate TRANSACTION", query_name: "TRANSACTION")
    create_query_span(trace_id: "trace_bookkeeping", parent_span_id: parent, statement: "COMMIT")

    get "/flare/requests/trace_bookkeeping"

    assert last_response.ok?
    spans = JSON.parse(last_response.body[/const spansData = (.*?);\n/m, 1])
    bookkeeping = spans.to_h { |span| [span["properties"]["db.statement"], span["bookkeeping"]] }
    assert_equal({
      "SELECT * FROM posts" => false,
      "PRAGMA table_xinfo(posts)" => true,
      "BEGIN immediate TRANSACTION" => true,
      "COMMIT" => true,
    }, bookkeeping)
  end

  def test_jobs_index_empty
    get "/flare/jobs"

    assert last_response.ok?
    assert_includes last_response.body, "Jobs"
  end

  def test_jobs_index_with_data
    create_job_span(trace_id: "job_trace_001", job_class: "SendEmailJob", queue: "mailers")
    create_job_span(trace_id: "job_trace_002", job_class: "ProcessOrderJob", queue: "default")

    get "/flare/jobs"

    assert last_response.ok?
    assert_includes last_response.body, "SendEmailJob"
    assert_includes last_response.body, "ProcessOrderJob"
  end

  def test_jobs_show
    create_job_span(trace_id: "job_show_trace", job_class: "MyTestJob", queue: "critical")

    get "/flare/jobs/job_show_trace"

    assert last_response.ok?
    assert_includes last_response.body, "MyTestJob"
  end

  def test_jobs_show_not_found
    get "/flare/jobs/nonexistent_job_trace"

    assert last_response.redirect?
    follow_redirect!
    assert last_response.ok?
  end

  def test_queries_index_empty
    get "/flare/spans/queries"

    assert last_response.ok?
    assert_includes last_response.body, "Queries"
  end

  def test_queries_index_with_data
    span_id = create_request_span(trace_id: "query_trace_001")
    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    row = db.execute("SELECT span_id FROM flare_spans WHERE id = ?", [span_id]).first
    parent_span_id = row["span_id"]

    create_query_span(trace_id: "query_trace_001", parent_span_id: parent_span_id, statement: "SELECT * FROM posts WHERE id = 1")

    get "/flare/spans/queries"

    assert last_response.ok?
    assert_includes last_response.body, "SELECT * FROM posts WHERE id = 1"
  end

  def test_exceptions_index_empty
    get "/flare/spans/exceptions"

    assert last_response.ok?
    assert_includes last_response.body, "Exceptions"
  end

  def test_exceptions_index_with_data
    span_id = create_request_span(trace_id: "exc_trace_001")
    db = SQLite3::Database.new(@db_path, results_as_hash: true)
    row = db.execute("SELECT span_id FROM flare_spans WHERE id = ?", [span_id]).first
    parent_span_id = row["span_id"]

    create_exception_span(trace_id: "exc_trace_001", parent_span_id: parent_span_id, exception_type: "ActiveRecord::RecordNotFound", exception_message: "Couldn't find User")

    get "/flare/spans/exceptions"

    assert last_response.ok?
  end

  def test_cache_index
    get "/flare/spans/cache"

    assert last_response.ok?
    assert_includes last_response.body, "Cache"
  end

  def test_views_index
    get "/flare/spans/views"

    assert last_response.ok?
    assert_includes last_response.body, "Views"
  end

  def test_http_index
    get "/flare/spans/http"

    assert last_response.ok?
    assert_includes last_response.body, "HTTP"
  end

  def test_mail_index
    get "/flare/spans/mail"

    assert last_response.ok?
    assert_includes last_response.body, "Mail"
  end

  def test_redis_list_and_span_label_redis_calls_as_redis
    request_id = create_request_span(trace_id: "redis_trace_001")
    db = SQLite3::Database.new(@db_path)
    parent_span_id = db.get_first_value("SELECT span_id FROM flare_spans WHERE id = ?", [request_id])
    db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES ('GET', 'client', 'redis_get', 'redis_trace_001', ?, 1, 2, 'now', 'now')", [parent_span_id])
    redis_id = db.last_insert_row_id
    { "db.system" => "redis", "db.statement" => "GET user:?" }.each do |key, value|
      db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES (?, ?, 0, 'Flare::Span', ?, 'now', 'now')", [key, JSON.generate(value), redis_id])
    end
    db.close

    get "/flare/spans/redis"
    assert_includes last_response.body, "<th>Redis</th>"
    assert_includes last_response.body, "GET user:?"

    get "/flare/spans/#{redis_id}", { category: "redis" }
    assert_includes last_response.body, %(<span class="badge badge-other">Redis</span>)

    get "/flare/spans/#{redis_id}"
    assert_includes last_response.body, %(<span class="badge badge-other">Span</span>)
  end

  def test_root_redirects_to_requests
    get "/flare"

    assert last_response.ok?
    assert_includes last_response.body, "Requests"
  end

  def test_clear_data
    create_request_span(trace_id: "to_be_cleared")

    delete "/flare/clear"

    assert last_response.redirect?, "Expected redirect after clear, got status #{last_response.status}"

    follow_redirect!

    requests = Flare.storage.list_requests
    assert_equal 0, requests.size
  end

  def test_requests_pagination
    55.times do |i|
      create_request_span(trace_id: "paginated_trace_#{i.to_s.rjust(3, '0')}")
    end

    get "/flare/requests"

    assert last_response.ok?
    assert_includes last_response.body, "Next"
  end

  class FakeRuleManager
    attr_reader :started

    def start
      @started = true
      self
    end

    def stop; end
  end
end
