# frozen_string_literal: true

require "json"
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
  #     "root_name":      "<string>",
  #     "started_at":     "<iso8601>",
  #     "duration_ms":    <int>,
  #     "spans": [
  #       { "id", "parent_id", "name", "started_at",
  #         "duration_ms", "attributes",
  #         "kind",    # "client", "server", "internal", "producer" or "consumer"
  #         "status",  # "ok" or "error", left out when unset
  #         "events" } # [{ "name", "timestamp", "attributes" }], left out when none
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
    # A span that adds events in a loop, or a trace whose events carry large
    # values, can't grow the blob past what the server accepts.
    EVENTS_LIMIT = 32
    EVENTS_BYTES_LIMIT = 1_048_576
    # Only the code: instrumentation often puts the exception's message in the
    # status description, and messages are where personal data ends up.
    STATUS_CODES = {
      OpenTelemetry::Trace::Status::OK    => "ok",
      OpenTelemetry::Trace::Status::ERROR => "error"
    }.freeze

    def self.build(trace_id:, spans:)
      return nil if spans.nil? || spans.empty?
      new(trace_id: trace_id, spans: spans)
    end

    def initialize(trace_id:, spans:)
      @trace_id = trace_id
      @spans    = spans
      @filter   = ExportFilter.current
      @event_bytes = 0
    end

    def to_h
      root = find_root
      UTF8.scrub({
        "trace_id"      => hexify(@trace_id),
        "trace_rule_id" => rule_id_from_spans,
        "capture_reason" => capture_reason_from_spans,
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
        "attributes"  => @filter.attributes(span.attributes),
        "kind"        => span.kind&.name
      }
      status = STATUS_CODES[span.status&.code]
      hash["status"] = status if status
      events = events(span) if span.events&.any?
      hash["events"] = events if events&.any?
      hash
    end

    # Exceptions are kept first when a span has more events than fit, in the
    # order they happened.
    def events(span)
      kept = span.events.each_with_index
        .sort_by { |event, index| [event.name == "exception" ? 0 : 1, index] }
        .first(EVENTS_LIMIT).sort_by(&:last).map(&:first)

      kept.filter_map do |event|
        hash = UTF8.scrub({
          "name"       => @filter.name(event.name.to_s),
          "timestamp"  => iso(event.timestamp),
          "attributes" => @filter.attributes(event.attributes)
        })
        bytes = JSON.generate(hash).bytesize
        next if @event_bytes + bytes > EVENTS_BYTES_LIMIT

        @event_bytes += bytes
        hash
      end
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
