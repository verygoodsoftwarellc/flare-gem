# frozen_string_literal: true

require_relative "test_helper"
require "flare/storage/sqlite"

class StorageSpanSearchTest < Minitest::Test
  SPANS = [
    ["users_select", "sql.active_record", "internal", { "db.statement" => 'SELECT "users".* FROM "users" WHERE "users"."id" = ?', "name" => "User Load" }],
    ["orders_select", "sql.active_record", "internal", { "db.statement" => 'SELECT "orders".* FROM "orders"', "name" => "Order Load" }],
    ["stats_read", "cache_read.active_support", "internal", { "key" => "user:1:stats", "store" => "ActiveSupport::Cache::MemoryStore" }],
    ["home_read", "cache_read.active_support", "internal", { "key" => "home:visited" }],
    ["show_template", "render_template.action_view", "internal", { "identifier" => "/app/app/views/users/show.html.erb" }],
    ["index_template", "render_template.action_view", "internal", { "identifier" => "/app/app/views/posts/index.html.erb" }],
    ["stripe_stable", "GET", "client", { "http.request.method" => "GET", "server.address" => "api.stripe.com", "url.path" => "/v1/charges" }],
    ["github_old", "HTTP POST", "client", { "http.method" => "POST", "http.url" => "https://api.github.com/repos/flare/issues" }],
    ["welcome_mail", "deliver.action_mailer", "internal", { "mailer" => "UserMailer", "action" => "welcome", "subject" => "Welcome to Acme" }],
    ["redis_get", "redis", "client", { "db.statement" => "GET session:abc" }],
  ].freeze

  def test_queries_search_matches_the_statement_and_query_name
    with_spans do |storage|
      assert_found storage, "queries", "users", %w[users_select]
      assert_found storage, "queries", "Order Load", %w[orders_select]
      assert_found storage, "queries", 'FROM "users" WHERE', %w[users_select]
      assert_found storage, "queries", 'FROM "orders"_', []
    end
  end

  def test_http_search_matches_the_host_and_path_under_either_semantic_convention
    with_spans do |storage|
      assert_found storage, "http", "stripe", %w[stripe_stable]
      assert_found storage, "http", "/v1/charges", %w[stripe_stable]
      assert_found storage, "http", "github.com", %w[github_old]
    end
  end

  def test_cache_views_mail_and_redis_search_match_what_their_rows_show
    with_spans do |storage|
      assert_found storage, "cache", "stats", %w[stats_read]
      assert_found storage, "views", "users/show", %w[show_template]
      assert_found storage, "mail", "Acme", %w[welcome_mail]
      assert_found storage, "redis", "session", %w[redis_get]
    end
  end

  def test_search_still_matches_the_span_name_and_keeps_like_wildcards
    with_spans do |storage|
      assert_found storage, "queries", "active_record", %w[orders_select users_select]
      assert_found storage, "http", "HTTP POST", %w[github_old]
      assert_found storage, "cache", "%", %w[home_read stats_read]
      assert_found storage, "views", "users_show", %w[show_template]
      assert_found storage, "queries", "nothing like this", []
    end
  end

  def test_exceptions_search_matches_the_exception_type_and_message
    with_spans do |storage, db|
      span_id = db.get_first_value("SELECT id FROM flare_spans WHERE span_id = 'users_select'")
      db.execute("INSERT INTO flare_events (name, span_id, created_at, updated_at) VALUES ('exception', ?, 'now', 'now')", [span_id])
      insert_properties(db, "Flare::Event", db.last_insert_row_id, "exception.type" => "ArgumentError", "exception.message" => "invoice total must be positive")

      assert_found storage, "exceptions", "ArgumentError", %w[users_select]
      assert_found storage, "exceptions", "invoice total", %w[users_select]
      assert_found storage, "exceptions", "exception", %w[users_select]
      assert_found storage, "exceptions", "NoMethodError", []
    end
  end

  def test_every_category_has_searched_properties
    assert_equal Flare::Storage::SQLite::SPAN_CATEGORIES.keys.sort, Flare::Storage::SQLite::SEARCHED_PROPERTIES.keys.sort
  end

  private

  def assert_found(storage, category, term, span_ids)
    found = storage.list_spans_by_category(category, name: term).map { |span| span[:span_id] }.sort

    assert_equal span_ids, found, "#{category} search for #{term.inspect}"
    assert_equal span_ids.size, storage.count_spans_by_category(category, name: term), "#{category} count for #{term.inspect}"
  end

  def with_spans
    Thread.new do
      Thread.current.report_on_exception = false
      Dir.mktmpdir do |dir|
        path = File.join(dir, "flare.sqlite3")
        storage = Flare::Storage::SQLite.new(path)
        storage.send(:setup_database)
        db = SQLite3::Database.new(path)
        SPANS.each do |span_id, name, kind, properties|
          db.execute("INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, created_at, updated_at) VALUES (?, ?, ?, 't', 'p', 1, 2, 'now', 'now')", [name, kind, span_id])
          insert_properties(db, "Flare::Span", db.last_insert_row_id, properties)
        end
        yield storage, db
      ensure
        db&.close
        storage&.send(:close_connection)
      end
    end.join
  end

  def insert_properties(db, owner_type, owner_id, properties)
    properties.each do |key, value|
      db.execute("INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at) VALUES (?, ?, 0, ?, ?, 'now', 'now')", [key, JSON.generate(value), owner_type, owner_id])
    end
  end
end
