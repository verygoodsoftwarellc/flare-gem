# frozen_string_literal: true

require_relative "test_helper"
require "flare/storage/sqlite"

class StorageTest < Minitest::Test
  def test_origin_separates_app_requests_from_rails_and_flare_controllers
    with_storage do |storage, path|
      db = SQLite3::Database.new(path)
      controllers = {
        "posts" => "PostsController",
        "admin_rails" => "Admin::Rails::SettingsController",
        "rails_named" => "RailsGuidesController",
        "health" => "Rails::HealthController",
        "blobs" => "ActiveStorage::Blobs::RedirectController",
        "inbound" => "ActionMailbox::Ingresses::Relay::InboundEmailsController",
        "flare" => "Flare::RequestsController",
        "no_route" => nil,
      }
      controllers.each do |trace, controller|
        db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES ('GET', 'server', ?, ?, ?, 1, 2, 'now', 'now')", [trace, trace, Flare::Storage::SQLite::MISSING_PARENT_ID])
        span_id = db.last_insert_row_id
        { "http.method" => "GET", "code.namespace" => controller }.compact.each do |key, value|
          db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES (?, ?, 0, 'Flare::Span', ?, 'now', 'now')", [key, JSON.generate(value), span_id])
        end
      end
      db.close

      app = %w[admin_rails no_route posts rails_named]
      rails = %w[blobs flare health inbound]

      assert_equal app, storage.list_requests(origin: "app").map { |r| r[:trace_id] }.sort
      assert_equal rails, storage.list_requests(origin: "rails").map { |r| r[:trace_id] }.sort
      assert_equal 8, storage.list_requests.size
      assert_equal 4, storage.count_requests(origin: "app")
      assert_equal 4, storage.count_requests(origin: "rails")
      assert_equal 8, storage.count_requests
    end
  end

  def test_sqlite_implements_every_base_method_with_the_same_parameters
    Flare::Storage::Base.public_instance_methods(false).each do |name|
      implementation = Flare::Storage::SQLite.instance_method(name)

      assert_equal Flare::Storage::SQLite, implementation.owner, "SQLite does not implement Base##{name}"
      assert_equal Flare::Storage::Base.instance_method(name).parameters, implementation.parameters, "Base##{name} parameters differ from SQLite"
    end
  end

  def test_trace_root_lookups_search_by_trace_and_parent
    with_storage do |storage, path|
      db = SQLite3::Database.new(path)
      db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES ('GET /posts', 'server', 'r', 't', ?, 1, 4, 'now', 'now')", [Flare::Storage::SQLite::MISSING_PARENT_ID])
      db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES ('sql.active_record', 'internal', 'c', 't', 'r', 2, 3, 'now', 'now')")
      child_id = db.last_insert_row_id
      db.execute("INSERT INTO flare_events (span_id, name, created_at, updated_at) VALUES (?, 'exception', 'now', 'now')", [child_id])
      db.close
      plans = []
      %i[query_all query_one].each do |query|
        storage.define_singleton_method(query) do |sql, values = []|
          plans << connection.execute("EXPLAIN QUERY PLAN #{sql}", values).map { |row| row["detail"] }
          super(sql, values)
        end
      end

      lookups = {
        "queries" => -> { storage.list_spans_by_category("queries", sort: "slowest").first },
        "exceptions" => -> { storage.list_spans_by_category("exceptions", sort: "slowest").first },
        "find_span" => -> { storage.find_span(child_id) },
        "find_request" => -> { storage.find_request("t") },
      }
      lookups.each do |label, lookup|
        plans.clear
        result = lookup.call

        assert_includes [result[:root_name], result[:name]], "GET /posts", label
        assert plans.first.any? { |detail| detail.include?("idx_spans_trace_id_parent_span_id (trace_id=? AND parent_span_id=?)") }, "#{label}: #{plans.first.inspect}"
        refute plans.first.any? { |detail| detail.include?("idx_spans_parent_span_id") }, "#{label}: #{plans.first.inspect}"
      end
    end
  end

  def test_setup_adds_the_trace_and_parent_index_to_an_existing_database
    with_storage do |_storage, path|
      SQLite3::Database.new(path).tap { |db| db.execute("DROP INDEX IF EXISTS idx_spans_trace_id_parent_span_id") }.close

      Flare::Storage::SQLite.new(path).send(:setup_database)

      assert_includes rows(path, "SELECT name FROM sqlite_master WHERE type = 'index'"), "idx_spans_trace_id_parent_span_id"
    end
  end

  def test_prune_removes_old_and_over_limit_spans_with_their_rows
    with_storage do |storage, path|
      insert_span(path, "old", Time.now - 7200)
      insert_span(path, "over_limit", Time.now - 60)
      insert_span(path, "newest", Time.now)

      storage.prune(retention_hours: 1, max_spans: 1)

      assert_equal ["newest"], rows(path, "SELECT name FROM flare_spans")
      assert_equal ["newest"], rows(path, "SELECT name FROM flare_events")
      assert_equal %w[newest newest], rows(path, "SELECT value FROM flare_properties ORDER BY owner_type")
    end
  end

  def test_prune_rolls_back_when_a_statement_fails
    with_storage do |storage, path|
      insert_span(path, "old", Time.now - 7200)
      connection = storage.send(:connection)
      def connection.execute(sql, *args)
        raise ::SQLite3::BusyException, "database is locked" if sql.start_with?("DELETE FROM flare_spans")

        super
      end

      assert_raises(::SQLite3::BusyException) { storage.prune(retention_hours: 1, max_spans: 10) }

      assert_equal ["old"], rows(path, "SELECT name FROM flare_spans")
      assert_equal ["old"], rows(path, "SELECT name FROM flare_events")
      assert_equal 2, rows(path, "SELECT id FROM flare_properties").size, "span left without its properties"
    end
  end

  def test_queries_leave_out_active_record_bookkeeping
    with_storage do |storage, path|
      queries = {
        'SELECT "posts".* FROM "posts"' => "Post Load",
        "BEGIN immediate TRANSACTION" => "TRANSACTION",
        "COMMIT TRANSACTION" => "TRANSACTION",
        "SAVEPOINT active_record_1" => "TRANSACTION",
        'PRAGMA table_xinfo("posts")' => "SCHEMA",
        "BEGIN" => nil,
        "SELECT 1" => nil,
      }
      db = SQLite3::Database.new(path)
      queries.each do |statement, query_name|
        db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES ('sql.active_record', 'internal', ?, 't', 'p', 1, 2, 'now', 'now')", [statement])
        span_id = db.last_insert_row_id
        { "db.statement" => statement, "name" => query_name }.compact.each do |key, value|
          db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES (?, ?, 0, 'Flare::Span', ?, 'now', 'now')", [key, JSON.generate(value), span_id])
        end
      end
      db.close

      assert_equal({ "t" => 2 }, storage.count_queries_by_trace(["t"]))
      assert_equal 2, storage.count_spans_by_category("queries")
      assert_equal 2, storage.list_spans_by_category("queries").size
    end
  end

  def test_http_lists_client_spans_with_a_request_method_under_either_semantic_convention
    with_storage do |storage, path|
      spans = {
        "net_http_stable" => ["GET", "client", { "http.request.method" => "GET", "server.address" => "127.0.0.1", "server.port" => 4361, "url.scheme" => "http", "url.path" => "/json", "http.response.status_code" => 200 }],
        "net_http_old" => ["HTTP GET", "client", { "http.method" => "GET", "net.peer.name" => "127.0.0.1", "net.peer.port" => 4361, "http.scheme" => "http", "http.target" => "/json", "http.status_code" => 200 }],
        "net_http_dup" => ["POST", "client", { "http.method" => "POST", "http.request.method" => "POST", "server.address" => "127.0.0.1", "url.path" => "/json" }],
        "redis" => ["GET", "client", { "db.system" => "redis", "db.statement" => "GET user:?" }],
        "postgres" => ["SELECT", "client", { "db.system" => "postgresql", "db.statement" => "SELECT 1" }],
        "connect" => ["connect", "internal", { "server.address" => "127.0.0.1", "server.port" => 4361 }],
        "notification" => ["app.http_sync", "internal", { "endpoint" => "/sync" }],
      }
      db = SQLite3::Database.new(path)
      spans.each do |span_id, (name, kind, properties)|
        db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES (?, ?, ?, 't', 'p', 1, 2, 'now', 'now')", [name, kind, span_id])
        owner_id = db.last_insert_row_id
        properties.each do |key, value|
          db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES (?, ?, 0, 'Flare::Span', ?, 'now', 'now')", [key, JSON.generate(value), owner_id])
        end
      end
      db.close

      assert_equal %w[net_http_dup net_http_old net_http_stable], storage.list_spans_by_category("http").map { |span| span[:span_id] }.sort
      assert_equal 3, storage.count_spans_by_category("http")
      assert_equal 2, storage.count_spans_by_category("http", name: "GET")
    end
  end

  def test_redis_lists_client_spans_from_a_redis_system
    with_storage do |storage, path|
      spans = {
        "set" => ["SET", "client", { "db.system" => "redis", "db.statement" => "SET user:?", "net.peer.name" => "127.0.0.1", "net.peer.port" => 4379 }],
        "get" => ["GET", "client", { "db.system" => "redis", "db.statement" => "GET user:?", "net.peer.name" => "127.0.0.1", "net.peer.port" => 4379 }],
        "pipelined" => ["PIPELINED", "client", { "db.system" => "redis", "db.statement" => "INCR ?\nEXPIRE ?", "net.peer.name" => "127.0.0.1", "net.peer.port" => 4379 }],
        "valkey" => ["GET", "client", { "db.system" => "valkey", "db.statement" => "GET user:?" }],
        "http" => ["GET", "client", { "http.request.method" => "GET", "server.address" => "127.0.0.1", "url.path" => "/json" }],
        "postgres" => ["SELECT", "client", { "db.system" => "postgresql", "db.statement" => "SELECT 1" }],
        "notification" => ["app.redis_sync", "internal", { "endpoint" => "/sync" }],
      }
      db = SQLite3::Database.new(path)
      spans.each do |span_id, (name, kind, properties)|
        db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES (?, ?, ?, 't', 'p', 1, 2, 'now', 'now')", [name, kind, span_id])
        owner_id = db.last_insert_row_id
        properties.each do |key, value|
          db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES (?, ?, 0, 'Flare::Span', ?, 'now', 'now')", [key, JSON.generate(value), owner_id])
        end
      end
      db.close

      assert_equal %w[get pipelined set valkey], storage.list_spans_by_category("redis").map { |span| span[:span_id] }.sort
      assert_equal 4, storage.count_spans_by_category("redis")
    end
  end

  def test_count_queries_by_trace_batches_trace_ids_under_old_sqlite_bind_limits
    with_storage do |storage, path|
      insert_span(path, "sql.active_record", Time.now)
      SQLite3::Database.new(path).tap { |db| db.execute("UPDATE flare_spans SET parent_span_id = 'p'") }.close
      bind_counts = []
      storage.define_singleton_method(:query_all) do |sql, values = []|
        bind_counts << values.size
        super(sql, values)
      end

      counts = storage.count_queries_by_trace(Array.new(1_200) { |i| "missing#{i}" } + ["t"])

      assert_equal({ "t" => 1 }, counts)
      assert_equal 3, bind_counts.size
      assert bind_counts.all? { |n| n <= 999 }, "bind counts #{bind_counts.inspect} exceed 999"
    end
  end

  def test_spans_for_trace_batches_ids_under_old_sqlite_bind_limits
    with_storage do |storage, path|
      db = SQLite3::Database.new(path)
      db.transaction do
        1_200.times do |i|
          db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES ('s', 'internal', ?, 't', 'p', ?, ?, 'now', 'now')", ["s#{i}", i, i])
        end
      end
      last_id = db.last_insert_row_id
      db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES ('k', '\"v\"', 0, 'Flare::Span', ?, 'now', 'now')", [last_id])
      db.execute("INSERT INTO flare_events (name, span_id, created_at, updated_at) VALUES ('e', ?, 'now', 'now')", [last_id])
      db.close
      bind_counts = []
      storage.define_singleton_method(:query_all) do |sql, values = []|
        bind_counts << values.size
        super(sql, values)
      end

      spans = storage.spans_for_trace("t")

      assert_equal 1_200, spans.size
      assert_equal({ "k" => "v" }, spans.last[:properties])
      assert_equal ["e"], spans.last[:events].map { |event| event[:name] }
      assert bind_counts.all? { |n| n <= 999 }, "bind counts #{bind_counts.inspect} exceed 999"
    end
  end

  private

  # Storage caches its connection per thread, so use a fresh thread to avoid
  # picking up a connection another test left open.
  def with_storage
    Thread.new do
      Thread.current.report_on_exception = false
      Dir.mktmpdir do |dir|
        path = File.join(dir, "flare.sqlite3")
        storage = Flare::Storage::SQLite.new(path)
        storage.send(:setup_database)
        yield storage, path
      ensure
        storage&.send(:close_connection)
      end
    end.join
  end

  def insert_span(path, name, created_at)
    at = created_at.getutc.iso8601(6)
    db = SQLite3::Database.new(path)
    db.execute(<<~SQL, [name, at, at])
      INSERT INTO flare_spans (name, kind, span_id, trace_id, start_timestamp, end_timestamp, created_at, updated_at)
      VALUES (?, 'internal', 's', 't', 0, 0, ?, ?)
    SQL
    span_id = db.last_insert_row_id
    db.execute("INSERT INTO flare_events (span_id, name, created_at, updated_at) VALUES (?, ?, ?, ?)", [span_id, name, at, at])
    event_id = db.last_insert_row_id
    db.execute("INSERT INTO flare_properties (key, value, owner_type, owner_id, created_at, updated_at) VALUES ('k', ?, 'Flare::Span', ?, ?, ?)", [name, span_id, at, at])
    db.execute("INSERT INTO flare_properties (key, value, owner_type, owner_id, created_at, updated_at) VALUES ('k', ?, 'Flare::Event', ?, ?, ?)", [name, event_id, at, at])
  ensure
    db&.close
  end

  def rows(path, sql)
    db = SQLite3::Database.new(path)
    db.execute(sql).flatten
  ensure
    db&.close
  end
end
