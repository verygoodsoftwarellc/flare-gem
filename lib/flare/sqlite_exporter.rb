# frozen_string_literal: true

require "sqlite3"
require "json"

require_relative "deadline"
require_relative "utf8"

module Flare
  class SQLiteExporter
    SUCCESS = OpenTelemetry::SDK::Trace::Export::SUCCESS
    FAILURE = OpenTelemetry::SDK::Trace::Export::FAILURE
    TIMEOUT = OpenTelemetry::SDK::Trace::Export::TIMEOUT

    # Prune roughly every 100 exports (1% chance per export)
    PRUNE_PROBABILITY = 0.01

    def initialize(database_path)
      @database_path = database_path
      @mutex = Mutex.new
      @setup = false
      @pid = $$
    end

    # Maximum number of retry attempts when the database is busy.
    # Mirrors ActiveRecord's retry strategy for SQLite.
    MAX_RETRIES = 3
    ExportDeadlineExceeded = Class.new(StandardError)

    def export(span_datas, timeout: nil)
      detect_forking
      deadline = Deadline.new(timeout)

      retries = 0
      exported = 0

      begin
        setup_database(deadline) unless @setup
        raise ExportDeadlineExceeded if deadline.expired?
        raise ExportDeadlineExceeded unless lock_before_deadline(deadline)

        begin
          apply_busy_timeout(deadline)
          connection.transaction do
            span_datas.each do |span_data|
              raise ExportDeadlineExceeded if deadline.expired?
              next if should_ignore_span?(span_data)

              create_span(span_data)
              exported += 1
            end
          end
        ensure
          @mutex.unlock
        end
      rescue ExportDeadlineExceeded
        return TIMEOUT
      rescue ::SQLite3::BusyException
        retries += 1
        if retries <= MAX_RETRIES
          sleep_time = 0.1 * retries
          return TIMEOUT if deadline.remaining && sleep_time >= deadline.remaining

          sleep(sleep_time)
          retry
        end
        warn "[Flare] SQLite export error: database is busy after #{MAX_RETRIES} retries"
        return FAILURE
      end

      Flare.log "Exported #{exported} spans to SQLite" if exported > 0 && Flare.respond_to?(:log)

      # Periodically prune old data
      maybe_prune unless deadline.expired?

      deadline.expired? ? TIMEOUT : SUCCESS
    rescue => e
      warn "[Flare] SQLite export error: #{e.message}"
      FAILURE
    end

    def force_flush(timeout: nil)
      SUCCESS
    end

    def shutdown(timeout: nil)
      SUCCESS
    end

    private

    def detect_forking
      return if @pid == $$

      @pid = $$
      @mutex = Mutex.new
      close_connection
    end

    def lock_before_deadline(deadline)
      return @mutex.lock unless deadline.remaining

      until @mutex.try_lock
        return false if deadline.expired?

        sleep([deadline.remaining, 0.001].min)
      end
      true
    end

    def apply_busy_timeout(deadline)
      remaining = deadline.remaining
      timeout_ms = remaining ? [(remaining * 1_000).floor, 1].max : 5_000
      connection.busy_timeout = [timeout_ms, 5_000].min
    end

    def maybe_prune
      return unless rand < PRUNE_PROBABILITY

      Flare.storage.prune(
        retention_hours: Flare.configuration.retention_hours,
        max_spans: Flare.configuration.max_spans
      )
    rescue => e
      warn "[Flare] Prune error: #{e.message}"
    end

    def should_ignore_span?(span_data)
      span_data.name&.start_with?("Flare::")
    end

    # Stored in UTC because readers compare and sort these as strings, which only
    # works when every row has the same offset. Local time breaks that at a clock
    # change: 1:05 after falling back sorts before the 1:50 that came earlier.
    def create_span(span_data)
      now = Time.now.utc.iso8601(6)

      sql = <<~SQL
        INSERT INTO flare_spans (name, kind, span_id, trace_id, parent_span_id, start_timestamp, end_timestamp, total_recorded_links, total_recorded_events, total_recorded_properties, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      SQL

      values = [
        UTF8.scrub(span_data.name),
        span_data.kind.to_s,
        span_data.hex_span_id,
        span_data.hex_trace_id,
        span_data.hex_parent_span_id,
        span_data.start_timestamp,
        span_data.end_timestamp,
        span_data.total_recorded_links,
        span_data.total_recorded_events,
        span_data.total_recorded_attributes,
        now,
        now
      ]

      connection.execute(sql, values)
      span_record_id = connection.last_insert_row_id

      span_data.events&.each do |span_event|
        create_event(span_record_id, span_event)
      end

      create_properties("Flare::Span", span_record_id, span_data.attributes)
    end

    def create_event(span_record_id, span_event)
      now = Time.now.utc.iso8601(6)
      timestamp = span_event.timestamp ? Time.at(span_event.timestamp / 1_000_000_000.0).utc.iso8601(6) : now

      sql = <<~SQL
        INSERT INTO flare_events (span_id, name, created_at, updated_at)
        VALUES (?, ?, ?, ?)
      SQL

      connection.execute(sql, [span_record_id, UTF8.scrub(span_event.name), timestamp, now])
      event_record_id = connection.last_insert_row_id
      create_properties("Flare::Event", event_record_id, span_event.attributes)
    end

    def create_properties(owner_type, owner_id, attributes)
      return unless attributes

      now = Time.now.utc.iso8601(6)

      sql = <<~SQL
        INSERT INTO flare_properties (key, value, value_type, owner_type, owner_id, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
      SQL

      attributes.each do |key, value|
        next if value.nil?

        value_type = determine_value_type(value)
        serialized_value = JSON.generate(UTF8.scrub(value))
        connection.execute(sql, [UTF8.scrub(key), serialized_value, value_type, owner_type, owner_id, now, now])
      end
    end

    def determine_value_type(value)
      case value
      when String then 0  # string
      when Integer then 1 # integer
      when Float then 2   # float
      when TrueClass, FalseClass then 3 # boolean
      when Array then 4   # array
      else 0              # default to string
      end
    end

    def setup_database(deadline)
      raise ExportDeadlineExceeded unless lock_before_deadline(deadline)

      begin
        return if @setup

        db = connection
        configure_pragmas(db, deadline)

        execute_setup(db, deadline, <<~SQL)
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

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_spans_span_id ON flare_spans(span_id)
        SQL

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_spans_trace_id ON flare_spans(trace_id)
        SQL

        # Every root shares MISSING_PARENT_ID, so finding a trace's root by
        # parent_span_id alone walks every root.
        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_spans_trace_id_parent_span_id ON flare_spans(trace_id, parent_span_id)
        SQL

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_spans_parent_span_id ON flare_spans(parent_span_id)
        SQL

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_spans_created_at ON flare_spans(created_at)
        SQL

        execute_setup(db, deadline, <<~SQL)
          CREATE TABLE IF NOT EXISTS flare_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            span_id INTEGER NOT NULL,
            name TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            FOREIGN KEY (span_id) REFERENCES flare_spans(id)
          )
        SQL

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_events_span_id ON flare_events(span_id)
        SQL

        execute_setup(db, deadline, <<~SQL)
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

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_properties_owner ON flare_properties(owner_type, owner_id)
        SQL

        execute_setup(db, deadline, <<~SQL)
          CREATE INDEX IF NOT EXISTS idx_properties_key ON flare_properties(key)
        SQL

        close_connection # avoid inheriting connection across fork
        @setup = true
      ensure
        @mutex.unlock
      end
    end

    # Applies the same SQLite pragmas that ActiveRecord uses for good
    # concurrency and performance with threaded/multi-process access.
    def configure_pragmas(db, deadline)
      execute_setup(db, deadline, "PRAGMA journal_mode=WAL")
      execute_setup(db, deadline, "PRAGMA synchronous=NORMAL")
      execute_setup(db, deadline, "PRAGMA mmap_size=134217728")         # 128MB
      execute_setup(db, deadline, "PRAGMA journal_size_limit=67108864") # 64MB
      execute_setup(db, deadline, "PRAGMA cache_size=2000")
    end

    def execute_setup(db, deadline, statement)
      raise ExportDeadlineExceeded if deadline.expired?

      apply_busy_timeout(deadline)
      db.execute(statement)
      raise ExportDeadlineExceeded if deadline.expired?
    end

    def connection_key
      :"flare_sqlite_db_#{@database_path.hash}"
    end

    def connection
      Thread.current[connection_key] ||= begin
        dir = File.dirname(@database_path)
        FileUtils.mkdir_p(dir) unless File.directory?(dir)
        db = ::SQLite3::Database.new(@database_path, results_as_hash: true)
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
  end
end
