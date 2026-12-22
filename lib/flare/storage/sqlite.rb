# frozen_string_literal: true

require "sqlite3"
require "json"
require_relative "../utf8"

require_relative "../store_statement"

module Flare
  module Storage
    class SQLite < Base
      MISSING_PARENT_ID = "0000000000000000"

      # Namespaces of the controllers that come with Rails and Flare, as stored
      # in code.namespace (the controller's class name).
      RAILS_CONTROLLER_NAMESPACES = %w[
        ActiveStorage::
        ActionMailbox::
        Rails::
        Flare::
      ].freeze

      # readonly: true opens an existing database as is, without creating
      # tables, for tools that only inspect spans (like `flare requests`).
      def initialize(database_path, readonly: false)
        @database_path = database_path
        @readonly = readonly
        @mutex = Mutex.new
        @setup = readonly
      end

      # List root spans that are HTTP requests (for the requests index)
      def list_requests(status: nil, method: nil, name: nil, origin: nil, sort: nil, limit: 50, offset: 0)
        # Find root spans with kind=server that have http.method property
        conditions = ["s.parent_span_id = ?", "s.kind = ?"]
        values = [MISSING_PARENT_ID, "server"]

        # Filter by http.method property existing (makes it an HTTP request)
        # We join with properties to filter

        if status
          case status
          when "2xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "2%"
          when "3xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "3%"
          when "4xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "4%"
          when "5xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "5%"
          else
            conditions << "COALESCE(status_prop.value, status_prop_old.value) = ?"
            values << status.to_s
          end
        end

        if method
          conditions << "COALESCE(method_prop.value, method_prop_old.value) = ?"
          values << "\"#{method}\""
        end

        if name
          conditions << "s.name LIKE ?"
          values << "%#{name}%"
        end

        add_origin_condition(origin, conditions, values)

        where_clause = "WHERE #{conditions.join(" AND ")}"
        values << limit
        values << offset

        rows = query_all(<<~SQL, values)
          SELECT s.*,
                 COALESCE(method_prop.value, method_prop_old.value) as http_method,
                 COALESCE(status_prop.value, status_prop_old.value) as http_status,
                 COALESCE(target_prop.value, target_prop_old.value) as http_target,
                 controller_prop.value as controller,
                 action_prop.value as action
          FROM flare_spans s
          LEFT JOIN flare_properties method_prop ON method_prop.owner_type = 'Flare::Span' AND method_prop.owner_id = s.id AND method_prop.key = 'http.request.method'
          LEFT JOIN flare_properties method_prop_old ON method_prop_old.owner_type = 'Flare::Span' AND method_prop_old.owner_id = s.id AND method_prop_old.key = 'http.method'
          LEFT JOIN flare_properties status_prop ON status_prop.owner_type = 'Flare::Span' AND status_prop.owner_id = s.id AND status_prop.key = 'http.response.status_code'
          LEFT JOIN flare_properties status_prop_old ON status_prop_old.owner_type = 'Flare::Span' AND status_prop_old.owner_id = s.id AND status_prop_old.key = 'http.status_code'
          LEFT JOIN flare_properties target_prop ON target_prop.owner_type = 'Flare::Span' AND target_prop.owner_id = s.id AND target_prop.key = 'url.path'
          LEFT JOIN flare_properties target_prop_old ON target_prop_old.owner_type = 'Flare::Span' AND target_prop_old.owner_id = s.id AND target_prop_old.key = 'http.target'
          LEFT JOIN flare_properties controller_prop ON controller_prop.owner_type = 'Flare::Span' AND controller_prop.owner_id = s.id AND controller_prop.key = 'code.namespace'
          LEFT JOIN flare_properties action_prop ON action_prop.owner_type = 'Flare::Span' AND action_prop.owner_id = s.id AND action_prop.key = 'code.function'
          #{where_clause}
          AND COALESCE(method_prop.value, method_prop_old.value) IS NOT NULL
          ORDER BY #{span_order(sort)}
          LIMIT ? OFFSET ?
        SQL

        rows.map { |row| row_to_request(row) }
      end

      # List root spans that are jobs (for the jobs index)
      def list_jobs(status: nil, name: nil, sort: nil, limit: 50, offset: 0)
        # Find root spans with kind=consumer (ActiveJob processing)
        conditions = ["s.parent_span_id = ?", "s.kind = ?"]
        values = [MISSING_PARENT_ID, "consumer"]

        if name
          conditions << "s.name LIKE ?"
          values << "%#{name}%"
        end

        where_clause = "WHERE #{conditions.join(" AND ")}"
        values << limit
        values << offset

        rows = query_all(<<~SQL, values)
          SELECT s.*,
                 job_class_prop.value as job_class,
                 queue_prop.value as queue_name
          FROM flare_spans s
          LEFT JOIN flare_properties job_class_prop ON job_class_prop.owner_type = 'Flare::Span' AND job_class_prop.owner_id = s.id AND job_class_prop.key = 'code.namespace'
          LEFT JOIN flare_properties queue_prop ON queue_prop.owner_type = 'Flare::Span' AND queue_prop.owner_id = s.id AND queue_prop.key = 'messaging.destination'
          #{where_clause}
          ORDER BY #{span_order(sort)}
          LIMIT ? OFFSET ?
        SQL

        rows.map { |row| row_to_job(row) }
      end

      # Span category patterns for filtering
      SPAN_CATEGORIES = {
        "queries" => ["sql.active_record", "mysql", "postgres", "sqlite"],
        "cache" => ["cache_read.active_support", "cache_write.active_support", "cache_delete.active_support", "cache_exist?.active_support", "cache_fetch_hit.active_support"],
        "views" => ["render_template.action_view", "render_partial.action_view", "render_layout.action_view", "render_collection.action_view"],
        "http" => [], # Handled specially via kind and properties
        "mail" => ["deliver.action_mailer", "process.action_mailer"],
        "redis" => [], # Handled specially via kind and db.system
        "exceptions" => [] # Handled specially via events
      }.freeze

      # Transaction statements to filter out from queries list
      TRANSACTION_STATEMENTS = %w[BEGIN COMMIT ROLLBACK].freeze

      # Active Record names its own statements on every adapter, including ones
      # the list above can't match (SQLite's "BEGIN immediate TRANSACTION",
      # savepoints, PRAGMA, SHOW and SET).
      BOOKKEEPING_QUERY_NAMES = %w[TRANSACTION SCHEMA].freeze

      # The queries filter's rule in Ruby, for one span's properties.
      def self.bookkeeping_query?(properties)
        BOOKKEEPING_QUERY_NAMES.include?(properties["name"]) ||
          TRANSACTION_STATEMENTS.include?(properties["db.statement"].to_s.strip.upcase)
      end

      # Outgoing HTTP calls are client spans with a request method. The name
      # can't tell: opentelemetry-instrumentation-net_http before 0.28 names
      # them "HTTP GET" with http.method, 0.28+ names them "GET" with
      # http.request.method, and OTEL_SEMCONV_STABILITY_OPT_IN=http/dup sets
      # both keys. Redis and database client spans have no request method.
      HTTP_METHOD_KEYS = %w[http.request.method http.method].freeze

      # The http filter's rule in Ruby, for one span.
      def self.http_client_span?(span)
        properties = span[:properties] || {}
        span[:kind] == "client" && HTTP_METHOD_KEYS.any? { |key| properties.key?(key) }
      end

      # List spans by category (for the spans listing pages)
      def list_spans_by_category(category, name: nil, sort: nil, limit: 50, offset: 0)
        return [] unless SPAN_CATEGORIES.key?(category)

        if category == "exceptions"
          # Exceptions are stored as events on spans, not as spans themselves
          return list_exception_spans(name: name, sort: sort, limit: limit, offset: offset)
        end

        conditions = ["s.parent_span_id != ?"]
        values = [MISSING_PARENT_ID]

        transaction_join, category_conditions, category_values = category_filter(category)
        conditions.concat(category_conditions)
        values.concat(category_values)

        add_search_condition(category, name, conditions, values)

        where_clause = "WHERE #{conditions.join(" AND ")}"
        values << limit
        values << offset

        rows = query_all(<<~SQL, values)
          SELECT s.*,
                 root.trace_id as root_trace_id,
                 root.name as root_name,
                 root.kind as root_kind,
                 root_controller.value as root_controller,
                 root_action.value as root_action
          FROM flare_spans s
          LEFT JOIN flare_spans root ON root.trace_id = s.trace_id AND root.parent_span_id = '#{MISSING_PARENT_ID}'
          LEFT JOIN flare_properties root_controller ON root_controller.owner_type = 'Flare::Span' AND root_controller.owner_id = root.id AND root_controller.key = 'code.namespace'
          LEFT JOIN flare_properties root_action ON root_action.owner_type = 'Flare::Span' AND root_action.owner_id = root.id AND root_action.key = 'code.function'
          #{transaction_join}
          #{where_clause}
          ORDER BY #{span_order(sort)}
          LIMIT ? OFFSET ?
        SQL

        rows.map { |row| row_to_span_with_root(row) }
      end

      def count_spans_by_category(category, name: nil)
        return 0 unless SPAN_CATEGORIES.key?(category)

        if category == "exceptions"
          return count_exception_spans(name: name)
        end

        conditions = ["s.parent_span_id != ?"]
        values = [MISSING_PARENT_ID]

        transaction_join, category_conditions, category_values = category_filter(category)
        conditions.concat(category_conditions)
        values.concat(category_values)

        add_search_condition(category, name, conditions, values)

        where_clause = "WHERE #{conditions.join(" AND ")}"

        row = query_one(<<~SQL, values)
          SELECT COUNT(*) as count
          FROM flare_spans s
          #{transaction_join}
          #{where_clause}
        SQL

        row ? row["count"] : 0
      end

      # Older SQLite builds allow 999 bind parameters per statement.
      ID_BATCH_SIZE = 500

      # Number of SQL query spans in each trace (transaction statements
      # excluded, like the queries list). Returns { trace_id => count }.
      def count_queries_by_trace(trace_ids)
        transaction_join, filter_conditions, filter_values = category_filter("queries")

        conditions = ["s.parent_span_id != ?", *filter_conditions].join(" AND ")
        rows = query_all_in_batches(trace_ids, after: [MISSING_PARENT_ID, *filter_values]) do |placeholders|
          <<~SQL
            SELECT s.trace_id, COUNT(*) as count
            FROM flare_spans s
            #{transaction_join}
            WHERE s.trace_id IN (#{placeholders}) AND #{conditions}
            GROUP BY s.trace_id
          SQL
        end
        rows.to_h { |row| [row["trace_id"], row["count"]] }
      end

      # Find a single span by its database ID
      def find_span(id)
        row = query_one(<<~SQL, [id])
          SELECT s.*,
                 root.trace_id as root_trace_id,
                 root.name as root_name,
                 root.kind as root_kind,
                 root_controller.value as root_controller,
                 root_action.value as root_action
          FROM flare_spans s
          LEFT JOIN flare_spans root ON root.trace_id = s.trace_id AND root.parent_span_id = '#{MISSING_PARENT_ID}'
          LEFT JOIN flare_properties root_controller ON root_controller.owner_type = 'Flare::Span' AND root_controller.owner_id = root.id AND root_controller.key = 'code.namespace'
          LEFT JOIN flare_properties root_action ON root_action.owner_type = 'Flare::Span' AND root_action.owner_id = root.id AND root_action.key = 'code.function'
          WHERE s.id = ?
        SQL

        return nil unless row

        span = row_to_span_with_root(row)
        span[:properties] = load_properties("Flare::Span", span[:id])
        span[:events] = load_events_for_spans([span[:id]])[span[:id]] || []
        span
      end

      # List spans that have exception events
      def list_exception_spans(name: nil, sort: nil, limit: 50, offset: 0)
        conditions = ["e.name = ?"]
        values = ["exception"]

        add_search_condition("exceptions", name, conditions, values)

        where_clause = conditions.any? ? "WHERE #{conditions.join(" AND ")}" : ""
        values << limit
        values << offset

        rows = query_all(<<~SQL, values)
          SELECT DISTINCT s.*,
                 root.trace_id as root_trace_id,
                 root.name as root_name,
                 root.kind as root_kind,
                 root_controller.value as root_controller,
                 root_action.value as root_action,
                 exc_type.value as exception_type,
                 exc_message.value as exception_message,
                 exc_stacktrace.value as exception_stacktrace
          FROM flare_events e
          JOIN flare_spans s ON s.id = e.span_id
          LEFT JOIN flare_spans root ON root.trace_id = s.trace_id AND root.parent_span_id = '#{MISSING_PARENT_ID}'
          LEFT JOIN flare_properties root_controller ON root_controller.owner_type = 'Flare::Span' AND root_controller.owner_id = root.id AND root_controller.key = 'code.namespace'
          LEFT JOIN flare_properties root_action ON root_action.owner_type = 'Flare::Span' AND root_action.owner_id = root.id AND root_action.key = 'code.function'
          LEFT JOIN flare_properties exc_type ON exc_type.owner_type = 'Flare::Event' AND exc_type.owner_id = e.id AND exc_type.key = 'exception.type'
          LEFT JOIN flare_properties exc_message ON exc_message.owner_type = 'Flare::Event' AND exc_message.owner_id = e.id AND exc_message.key = 'exception.message'
          LEFT JOIN flare_properties exc_stacktrace ON exc_stacktrace.owner_type = 'Flare::Event' AND exc_stacktrace.owner_id = e.id AND exc_stacktrace.key = 'exception.stacktrace'
          #{where_clause}
          ORDER BY #{span_order(sort, "e.created_at DESC")}
          LIMIT ? OFFSET ?
        SQL

        rows.map { |row| row_to_span_with_root(row) }
      end

      def count_exception_spans(name: nil)
        conditions = ["e.name = ?"]
        values = ["exception"]

        add_search_condition("exceptions", name, conditions, values)

        where_clause = conditions.any? ? "WHERE #{conditions.join(" AND ")}" : ""

        row = query_one(<<~SQL, values)
          SELECT COUNT(DISTINCT s.id) as count
          FROM flare_events e
          JOIN flare_spans s ON s.id = e.span_id
          #{where_clause}
        SQL

        row ? row["count"] : 0
      end

      def count_jobs(status: nil, name: nil)
        conditions = ["s.parent_span_id = ?", "s.kind = ?"]
        values = [MISSING_PARENT_ID, "consumer"]

        if name
          conditions << "s.name LIKE ?"
          values << "%#{name}%"
        end

        where_clause = "WHERE #{conditions.join(" AND ")}"

        row = query_one(<<~SQL, values)
          SELECT COUNT(*) as count
          FROM flare_spans s
          #{where_clause}
        SQL

        row ? row["count"] : 0
      end

      def count_requests(status: nil, method: nil, name: nil, origin: nil)
        conditions = ["s.parent_span_id = ?", "s.kind = ?"]
        values = [MISSING_PARENT_ID, "server"]

        if status
          case status
          when "2xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "2%"
          when "3xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "3%"
          when "4xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "4%"
          when "5xx"
            conditions << "COALESCE(status_prop.value, status_prop_old.value) LIKE ?"
            values << "5%"
          else
            conditions << "COALESCE(status_prop.value, status_prop_old.value) = ?"
            values << status.to_s
          end
        end

        if method
          conditions << "COALESCE(method_prop.value, method_prop_old.value) = ?"
          values << "\"#{method}\""
        end

        if name
          conditions << "s.name LIKE ?"
          values << "%#{name}%"
        end

        add_origin_condition(origin, conditions, values)

        where_clause = "WHERE #{conditions.join(" AND ")}"

        row = query_one(<<~SQL, values)
          SELECT COUNT(*) as count
          FROM flare_spans s
          LEFT JOIN flare_properties method_prop ON method_prop.owner_type = 'Flare::Span' AND method_prop.owner_id = s.id AND method_prop.key = 'http.request.method'
          LEFT JOIN flare_properties method_prop_old ON method_prop_old.owner_type = 'Flare::Span' AND method_prop_old.owner_id = s.id AND method_prop_old.key = 'http.method'
          LEFT JOIN flare_properties status_prop ON status_prop.owner_type = 'Flare::Span' AND status_prop.owner_id = s.id AND status_prop.key = 'http.response.status_code'
          LEFT JOIN flare_properties status_prop_old ON status_prop_old.owner_type = 'Flare::Span' AND status_prop_old.owner_id = s.id AND status_prop_old.key = 'http.status_code'
          LEFT JOIN flare_properties controller_prop ON controller_prop.owner_type = 'Flare::Span' AND controller_prop.owner_id = s.id AND controller_prop.key = 'code.namespace'
          #{where_clause}
          AND COALESCE(method_prop.value, method_prop_old.value) IS NOT NULL
        SQL

        row ? row["count"] : 0
      end

      # Find a job by trace_id (for the detail view)
      def find_job(trace_id)
        row = query_one(<<~SQL, [trace_id, MISSING_PARENT_ID, "consumer"])
          SELECT s.*
          FROM flare_spans s
          WHERE s.trace_id = ? AND s.parent_span_id = ? AND s.kind = ?
        SQL

        return nil unless row

        span = row_to_span(row)
        span[:properties] = load_properties("Flare::Span", span[:id])
        span
      end

      # Find a request by trace_id (for the detail view)
      def find_request(trace_id)
        row = query_one(<<~SQL, [trace_id, MISSING_PARENT_ID])
          SELECT s.*
          FROM flare_spans s
          WHERE s.trace_id = ? AND s.parent_span_id = ?
        SQL

        return nil unless row

        span = row_to_span(row)
        span[:properties] = load_properties("Flare::Span", span[:id])
        span
      end

      # Get all spans for a trace (for the waterfall view)
      def spans_for_trace(trace_id)
        rows = query_all(<<~SQL, [trace_id])
          SELECT * FROM flare_spans
          WHERE trace_id = ?
          ORDER BY start_timestamp ASC
        SQL

        spans = rows.map { |row| row_to_span(row) }

        # Load properties for all spans
        span_ids = spans.map { |s| s[:id] }
        if span_ids.any?
          all_properties = load_properties_for_ids("Flare::Span", span_ids)
          spans.each do |span|
            span[:properties] = all_properties[span[:id]] || {}
          end
        end

        # Load events for all spans
        if span_ids.any?
          all_events = load_events_for_spans(span_ids)
          spans.each do |span|
            span[:events] = all_events[span[:id]] || []
          end
        end

        spans
      end

      # Load properties for a specific owner
      def load_properties(owner_type, owner_id)
        rows = query_all(<<~SQL, [owner_type, owner_id])
          SELECT key, value, value_type FROM flare_properties
          WHERE owner_type = ? AND owner_id = ?
        SQL

        rows.each_with_object({}) do |row, hash|
          hash[row["key"]] = parse_property_value(row["value"], row["value_type"])
        end
      end

      # Load properties for multiple owners at once
      def load_properties_for_ids(owner_type, owner_ids)
        rows = query_all_in_batches(owner_ids, before: [owner_type]) do |placeholders|
          <<~SQL
            SELECT owner_id, key, value, value_type FROM flare_properties
            WHERE owner_type = ? AND owner_id IN (#{placeholders})
          SQL
        end

        result = Hash.new { |h, k| h[k] = {} }
        rows.each do |row|
          result[row["owner_id"]][row["key"]] = parse_property_value(row["value"], row["value_type"])
        end
        result
      end

      # Load events for multiple spans at once
      def load_events_for_spans(span_ids)
        event_rows = query_all_in_batches(span_ids) do |placeholders|
          "SELECT * FROM flare_events WHERE span_id IN (#{placeholders})"
        end

        # Group events by span_id
        events_by_span = Hash.new { |h, k| h[k] = [] }
        event_ids = []

        event_rows.each do |row|
          event = {
            id: row["id"],
            span_id: row["span_id"],
            name: row["name"],
            created_at: row["created_at"]
          }
          events_by_span[row["span_id"]] << event
          event_ids << row["id"]
        end

        # Load properties for all events
        if event_ids.any?
          event_properties = load_properties_for_ids("Flare::Event", event_ids)
          events_by_span.each do |_, events|
            events.each do |event|
              event[:properties] = event_properties[event[:id]] || {}
            end
          end
        end

        events_by_span
      end

      def prune(retention_hours:, max_spans:)
        cutoff = (Time.now - (retention_hours * 3600)).utc.iso8601(6)

        # One transaction: a writer between statements could otherwise shift the
        # newest-N window, leaving spans stripped of their properties or orphaned rows.
        setup_database unless @setup
        @mutex.synchronize do
          connection.transaction(:immediate) do |db|
            # Delete old properties first (for old spans and events)
            db.execute(<<~SQL, [cutoff])
              DELETE FROM flare_properties WHERE owner_type = 'Flare::Span' AND owner_id IN (
                SELECT id FROM flare_spans WHERE created_at < ?
              )
            SQL

            db.execute(<<~SQL, [cutoff])
              DELETE FROM flare_properties WHERE owner_type = 'Flare::Event' AND owner_id IN (
                SELECT id FROM flare_events WHERE span_id IN (
                  SELECT id FROM flare_spans WHERE created_at < ?
                )
              )
            SQL

            # Delete old events
            db.execute(<<~SQL, [cutoff])
              DELETE FROM flare_events WHERE span_id IN (
                SELECT id FROM flare_spans WHERE created_at < ?
              )
            SQL

            # Delete old spans
            db.execute(<<~SQL, [cutoff])
              DELETE FROM flare_spans WHERE created_at < ?
            SQL

            # Also prune if over max_spans (keep newest)
            db.execute(<<~SQL, [max_spans])
              DELETE FROM flare_properties WHERE owner_type = 'Flare::Span' AND owner_id IN (
                SELECT id FROM flare_spans
                ORDER BY created_at DESC
                LIMIT -1 OFFSET ?
              )
            SQL

            db.execute(<<~SQL, [max_spans])
              DELETE FROM flare_properties WHERE owner_type = 'Flare::Event' AND owner_id IN (
                SELECT id FROM flare_events WHERE span_id IN (
                  SELECT id FROM flare_spans
                  ORDER BY created_at DESC
                  LIMIT -1 OFFSET ?
                )
              )
            SQL

            db.execute(<<~SQL, [max_spans])
              DELETE FROM flare_events WHERE span_id IN (
                SELECT id FROM flare_spans
                ORDER BY created_at DESC
                LIMIT -1 OFFSET ?
              )
            SQL

            db.execute(<<~SQL, [max_spans])
              DELETE FROM flare_spans WHERE id IN (
                SELECT id FROM flare_spans
                ORDER BY created_at DESC
                LIMIT -1 OFFSET ?
              )
            SQL
          end
        end
      end

      def clear_all
        execute("DELETE FROM flare_properties")
        execute("DELETE FROM flare_events")
        execute("DELETE FROM flare_spans")
      end

      private

      def setup_database
        # The SQLiteExporter creates the tables, but we ensure they exist here too
        @mutex.synchronize do
          return if @setup

          db = connection
          configure_pragmas(db)

          db.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS flare_spans (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              name TEXT NOT NULL,
              kind TEXT NOT NULL,
              span_id TEXT NOT NULL,
              trace_id TEXT NOT NULL,
              parent_span_id TEXT,
              start_timestamp INTEGER NOT NULL,
              end_timestamp INTEGER NOT NULL,
              total_recorded_properties INTEGER NOT NULL DEFAULT 0,
              total_recorded_events INTEGER NOT NULL DEFAULT 0,
              total_recorded_links INTEGER NOT NULL DEFAULT 0,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            )
          SQL

          db.execute("CREATE INDEX IF NOT EXISTS idx_spans_span_id ON flare_spans(span_id)")
          db.execute("CREATE INDEX IF NOT EXISTS idx_spans_trace_id ON flare_spans(trace_id)")
          # Every root shares MISSING_PARENT_ID, so finding a trace's root by
          # parent_span_id alone walks every root.
          db.execute("CREATE INDEX IF NOT EXISTS idx_spans_trace_id_parent_span_id ON flare_spans(trace_id, parent_span_id)")
          db.execute("CREATE INDEX IF NOT EXISTS idx_spans_parent_span_id ON flare_spans(parent_span_id)")
          db.execute("CREATE INDEX IF NOT EXISTS idx_spans_created_at ON flare_spans(created_at)")

          db.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS flare_events (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              span_id INTEGER NOT NULL,
              name TEXT NOT NULL,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL,
              FOREIGN KEY (span_id) REFERENCES flare_spans(id)
            )
          SQL

          db.execute("CREATE INDEX IF NOT EXISTS idx_events_span_id ON flare_events(span_id)")

          db.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS flare_properties (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              key TEXT NOT NULL,
              value TEXT,
              value_type INTEGER NOT NULL DEFAULT 0,
              owner_type TEXT NOT NULL,
              owner_id INTEGER NOT NULL,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            )
          SQL

          db.execute("CREATE INDEX IF NOT EXISTS idx_properties_owner ON flare_properties(owner_type, owner_id)")
          db.execute("CREATE INDEX IF NOT EXISTS idx_properties_key ON flare_properties(key)")

          close_connection # avoid inheriting connection across fork
          @setup = true
        end
      end

      # Applies the same SQLite pragmas that ActiveRecord uses for good
      # concurrency and performance with threaded/multi-process access.
      def configure_pragmas(db)
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA synchronous=NORMAL")
        db.execute("PRAGMA mmap_size=134217728")        # 128MB
        db.execute("PRAGMA journal_size_limit=67108864") # 64MB
        db.execute("PRAGMA cache_size=2000")
      end

      # SQL join, conditions and bind values that select a category's spans by
      # name. Queries also leave out transaction statements and what Active
      # Record names its own bookkeeping. HTTP and Redis go by kind and
      # properties: their instrumentations name client spans by method or
      # command ("GET"), never by library.
      def category_filter(category)
        if category == "http"
          method_exists = <<~SQL
            EXISTS (
              SELECT 1 FROM flare_properties method_prop
              WHERE method_prop.owner_type = 'Flare::Span' AND method_prop.owner_id = s.id
                AND method_prop.key IN (#{HTTP_METHOD_KEYS.map { "?" }.join(", ")})
            )
          SQL
          return ["", ["s.kind = ?", method_exists], ["client", *HTTP_METHOD_KEYS]]
        end

        if category == "redis"
          system_matches = <<~SQL
            EXISTS (
              SELECT 1 FROM flare_properties system_prop
              WHERE system_prop.owner_type = 'Flare::Span' AND system_prop.owner_id = s.id
                AND system_prop.key = 'db.system'
                AND (#{StoreStatement::REDIS_SYSTEMS.map { "system_prop.value LIKE ?" }.join(" OR ")})
            )
          SQL
          return ["", ["s.kind = ?", system_matches], ["client", *StoreStatement::REDIS_SYSTEMS.map { |system| "%#{system}%" }]]
        end

        patterns = SPAN_CATEGORIES.fetch(category)
        conditions = ["(#{patterns.map { "s.name LIKE ?" }.join(" OR ")})"]
        values = patterns.map { |p| "%#{p}%" }
        join = ""

        if category == "queries"
          join = <<~SQL
            LEFT JOIN flare_properties stmt_prop ON stmt_prop.owner_type = 'Flare::Span' AND stmt_prop.owner_id = s.id AND stmt_prop.key = 'db.statement'
            LEFT JOIN flare_properties query_name_prop ON query_name_prop.owner_type = 'Flare::Span' AND query_name_prop.owner_id = s.id AND query_name_prop.key = 'name'
          SQL
          conditions << "(stmt_prop.value IS NULL OR stmt_prop.value NOT IN (#{TRANSACTION_STATEMENTS.map { "?" }.join(", ")}))"
          values.concat(TRANSACTION_STATEMENTS.map { |stmt| "\"#{stmt}\"" })
          conditions << "(query_name_prop.value IS NULL OR query_name_prop.value NOT IN (#{BOOKKEEPING_QUERY_NAMES.map { "?" }.join(", ")}))"
          values.concat(BOOKKEEPING_QUERY_NAMES.map { |query_name| "\"#{query_name}\"" })
        end

        [join, conditions, values]
      end

      # Ties on duration, like an unsorted list, read newest first.
      def span_order(sort, newest = "s.created_at DESC")
        sort == "slowest" ? "(s.end_timestamp - s.start_timestamp) DESC, #{newest}" : newest
      end

      # The properties each category's rows show (span_display_info), so the
      # search box finds what's on screen and not only the span name.
      SEARCHED_PROPERTIES = {
        "queries" => %w[db.statement name db.name code.filepath],
        "cache" => %w[key store],
        "views" => %w[identifier code.filepath],
        "http" => %w[http.url url.full url.path http.target server.address http.host net.peer.name peer.service],
        "mail" => %w[mailer action subject],
        "redis" => %w[db.statement],
        "exceptions" => %w[exception.type exception.message]
      }.freeze

      def add_search_condition(category, name, conditions, values)
        return unless name

        table, owner_type = category == "exceptions" ? ["e", "Flare::Event"] : ["s", "Flare::Span"]
        keys = SEARCHED_PROPERTIES.fetch(category)
        # Property values are stored as JSON, so quotes and backslashes in the
        # term have to be escaped the same way to match.
        value_pattern = "%#{JSON.generate(UTF8.scrub(name))[1...-1]}%"
        conditions << <<~SQL
          (#{table}.name LIKE ? OR EXISTS (
            SELECT 1 FROM flare_properties search_prop
            WHERE search_prop.owner_type = ? AND search_prop.owner_id = #{table}.id
              AND search_prop.key IN (#{keys.map { "?" }.join(", ")}) AND search_prop.value LIKE ?
          ))
        SQL
        values.push("%#{name}%", owner_type, *keys, value_pattern)
      end

      # Keyed by path, like SQLiteExporter, so storages for different files on
      # the same thread don't share a connection. A child must not use its
      # parent's handle or close it while the parent may still be using it.
      def connection_key
        :"flare_storage_db_#{$$}_#{@database_path.hash}"
      end

      def connection
        Thread.current[connection_key] ||= begin
          dir = File.dirname(@database_path)
          FileUtils.mkdir_p(dir) unless File.directory?(dir)
          db = ::SQLite3::Database.new(@database_path, results_as_hash: true, readonly: @readonly)
          db.busy_timeout = 5000
          db
        end
      end

      def close_connection
        key = connection_key
        if db = Thread.current[key]
          db.close rescue nil
          Thread.current[key] = nil
        end
      end

      def execute(sql, values = [])
        setup_database unless @setup
        @mutex.synchronize do
          connection.execute(sql, values)
        end
      end

      # Runs the block's SQL once per batch of ids, staying under the bind limit.
      def query_all_in_batches(ids, before: [], after: [])
        ids.each_slice(ID_BATCH_SIZE).flat_map do |batch|
          query_all(yield(batch.map { "?" }.join(", ")), [*before, *batch, *after])
        end
      end

      def query_one(sql, values = [])
        setup_database unless @setup
        @mutex.synchronize do
          connection.execute(sql, values).first
        end
      end

      def query_all(sql, values = [])
        setup_database unless @setup
        @mutex.synchronize do
          connection.execute(sql, values)
        end
      end

      def row_to_span(row)
        {
          id: row["id"],
          name: row["name"],
          kind: row["kind"],
          span_id: row["span_id"],
          trace_id: row["trace_id"],
          parent_span_id: row["parent_span_id"],
          start_timestamp: row["start_timestamp"],
          end_timestamp: row["end_timestamp"],
          duration_ms: (row["end_timestamp"] - row["start_timestamp"]) / 1_000_000.0,
          created_at: row["created_at"],
          properties: {},
          events: []
        }
      end

      def add_origin_condition(origin, conditions, values)
        return unless %w[app rails].include?(origin)

        # Property values are stored as JSON, so a class name starts with a quote.
        framework = "(#{RAILS_CONTROLLER_NAMESPACES.map { "controller_prop.value LIKE ?" }.join(" OR ")})"
        conditions << (origin == "rails" ? framework : "(controller_prop.value IS NULL OR NOT #{framework})")
        values.concat(RAILS_CONTROLLER_NAMESPACES.map { |namespace| "\"#{namespace}%" })
      end

      def row_to_request(row)
        span = row_to_span(row)

        # Add convenience accessors from the joined properties
        span[:http_method] = parse_property_value(row["http_method"], 0)
        span[:http_status] = parse_property_value(row["http_status"], 1)
        span[:http_target] = parse_property_value(row["http_target"], 0)
        span[:controller] = parse_property_value(row["controller"], 0)
        span[:action] = parse_property_value(row["action"], 0)

        span
      end

      def row_to_job(row)
        span = row_to_span(row)

        # Add convenience accessors from the joined properties
        span[:job_class] = parse_property_value(row["job_class"], 0)
        span[:queue_name] = parse_property_value(row["queue_name"], 0)

        span
      end

      def row_to_span_with_root(row)
        span = row_to_span(row)

        # Add root span info for linking back to request/job
        span[:root_trace_id] = row["root_trace_id"]
        span[:root_name] = row["root_name"]
        span[:root_kind] = row["root_kind"]
        # For requests: controller#action, for jobs: code.namespace is the job class
        span[:root_controller] = parse_property_value(row["root_controller"], 0)
        span[:root_action] = parse_property_value(row["root_action"], 0)
        span[:exception_type] = parse_property_value(row["exception_type"], 0) if row["exception_type"]
        span[:exception_message] = parse_property_value(row["exception_message"], 0) if row["exception_message"]
        span[:exception_stacktrace] = parse_property_value(row["exception_stacktrace"], 0) if row["exception_stacktrace"]

        span
      end

      def parse_property_value(value, value_type)
        return nil if value.nil?

        JSON.parse(value)
      rescue JSON::ParserError
        value
      end
    end
  end
end
