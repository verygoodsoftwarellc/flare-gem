# frozen_string_literal: true

require "time"

require_relative "export_filter"
require_relative "utf8"

module Flare
  # Value object that turns a group of OTel span_data for a single trace
  # into the Flare-JSON wire format the server expects:
  #
  #   {
  #     "trace_id":       "<hex>",
  #     "trace_rule_id":  <int|nil>,
  #     "capture_reason": "slow"|"error"|"baseline"|"match"|nil,
  #     "host":           "<string>"|nil,  # Configuration#hostname, as on system metrics and errors
  #     "root_name":      "<string>",
  #     "started_at":     "<iso8601>",
  #     "duration_ms":    <int>,
  #     "spans": [
  #       { "id", "parent_id", "name", "started_at",
  #         "duration_ms", "attributes",
  #         "kind",    # "client", "server", "internal", "producer" or "consumer"
  #         "status",  # "ok" or "error", left out when unset
  #         "events" } # [{ "name" => "exception", "timestamp", "attributes" => { "exception.type" } }],
  #                    # left out when none
  #     ]
  #   }
  #
  # The trace_rule_id is read from any span carrying the
  # `flare.rule_id` attribute (Path 1 sets it on the sampled root, Path 2
  # sets it on the rack owner span via WebMarkerSubscriber). capture_reason
  # comes from `flare.capture_reason`, which FilteringSpanProcessor sets when
  # a judged rule keeps the trace.
  class TraceBlob
    ZERO_SPAN_ID = ("\x00".b * 8).freeze
    ROOT_NAME_LIMIT = 255
    # Exceptions recorded in a trace go out as events on the span that raised
    # them, up to this many per trace. The root's go first, and its last one
    # always goes, so the exception that ended the trace is never crowded
    # out. Only the class goes with each: other events and attributes can
    # carry any value at any size.
    EXCEPTIONS_LIMIT = 32
    # Only the code: instrumentation often puts the exception's message in the
    # status description, and messages are where personal data ends up.
    STATUS_CODES = {
      OpenTelemetry::Trace::Status::OK    => "ok",
      OpenTelemetry::Trace::Status::ERROR => "error"
    }.freeze

    def self.build(trace_id:, spans:, host: nil)
      return nil if spans.nil? || spans.empty?
      new(trace_id: trace_id, spans: spans, host: host)
    end

    def initialize(trace_id:, spans:, host: nil)
      @trace_id = trace_id
      @spans    = spans
      @host     = host
      @filter   = ExportFilter.current
    end

    def to_h
      root = find_root
      @exceptions = exceptions_by_span(root)
      UTF8.scrub({
        "trace_id"      => hexify(@trace_id),
        "trace_rule_id" => rule_id_from_spans,
        "capture_reason" => capture_reason_from_spans,
        "host"          => @host,
        "root_name"     => root_name(root),
        "started_at"    => iso(root&.start_timestamp),
        "duration_ms"   => duration_ms(root),
        "spans"         => @spans.map { |s| span_to_h(s) }
      })
    end

    private

    def find_root
      @spans.find { |s| entry_span?(s) && rule_id_attribute(s) } ||
        @spans.find { |s| root?(s) } ||
        @spans.find { |s| entry_span?(s) } ||
        @spans.find { |s| rule_id_attribute(s) } ||
        @spans.first
    end

    def root?(span)
      pid = span.parent_span_id
      pid.nil? || pid.empty? || pid == ZERO_SPAN_ID
    end

    def entry_span?(span)
      return false unless span.respond_to?(:kind)

      span.kind == :server || span.kind == :consumer
    end

    def rule_id_from_spans
      @spans.each do |s|
        value = rule_id_attribute(s)
        return value if value
      end
      nil
    end

    def capture_reason_from_spans
      @spans.each do |s|
        value = s.attributes&.[](Sampler::CAPTURE_REASON_ATTRIBUTE)
        return value if value
      end
      nil
    end

    def rule_id_attribute(span)
      attrs = span.attributes
      return nil unless attrs

      attrs[Sampler::RULE_ID_ATTRIBUTE] || attrs[Sampler::RULE_ID_ATTRIBUTE.to_sym]
    end

    def root_name(root)
      @filter.name(root&.name&.to_s)&.slice(0, ROOT_NAME_LIMIT)
    end

    def span_to_h(span)
      hash = {
        "id"          => hexify(span.span_id),
        "parent_id"   => root?(span) ? nil : hexify(span.parent_span_id),
        "name"        => @filter.name(span.name),
        "started_at"  => iso(span.start_timestamp),
        "duration_ms" => duration_ms(span),
        "attributes"  => @filter.attributes(span.attributes)
      }
      # The SDK's kinds are symbols; anything else is left out rather than guessed at.
      hash["kind"] = span.kind.name if span.kind.is_a?(Symbol)
      status = STATUS_CODES[span.status&.code]
      hash["status"] = status if status
      events = @exceptions[span]
      hash["events"] = events if events
      hash
    end

    def exceptions_by_span(root)
      by_span = {}.compare_by_identity
      root_events = root ? exception_events(root) : []
      kept = root_events.first(EXCEPTIONS_LIMIT - 1)
      kept << root_events.last if root_events.length >= EXCEPTIONS_LIMIT
      by_span[root] = kept.map { |event| exception_to_h(event) } if kept.any?

      left = EXCEPTIONS_LIMIT - kept.length
      @spans.each do |span|
        break if left.zero?
        next if span.equal?(root)

        events = exception_events(span).first(left)
        next if events.empty?

        left -= events.length
        by_span[span] = events.map { |event| exception_to_h(event) }
      end
      by_span
    end

    def exception_events(span)
      Array(span.events).select { |event| event.name == "exception" }
    end

    def exception_to_h(event)
      type = event.attributes&.[]("exception.type")
      {
        "name"       => "exception",
        "timestamp"  => iso(event.timestamp),
        "attributes" => type ? { "exception.type" => type.to_s[0, ROOT_NAME_LIMIT] } : {}
      }
    end

    def hexify(bytes)
      return nil if bytes.nil?
      bytes.unpack1("H*")
    end

    def iso(nanos)
      return nil if nanos.nil?
      Time.at(nanos / 1_000_000_000.0).utc.iso8601(6)
    end

    def duration_ms(span)
      return nil unless span && span.start_timestamp && span.end_timestamp
      ((span.end_timestamp - span.start_timestamp) / 1_000_000).to_i
    end
  end
end
