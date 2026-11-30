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
  #     "root_name":      "<string>",
  #     "started_at":     "<iso8601>",
  #     "duration_ms":    <int>,
  #     "spans": [
  #       { "id", "parent_id", "name", "started_at",
  #         "duration_ms", "attributes",
  #         "kind",    # "client", "server", "internal", "producer" or "consumer"
  #         "status",  # { "code" => "ok"|"error", "description" }, left out when unset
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
    # A span that adds events in a loop can't grow the blob past what the
    # server accepts.
    EVENTS_LIMIT = 32
    # The error tracker already sends a scrubbed backtrace, and this is the
    # largest part of an exception event.
    DROPPED_EVENT_ATTRIBUTES = %w[exception.stacktrace].freeze
    STATUS_CODES = { 0 => "ok", 2 => "error" }.freeze

    def self.build(trace_id:, spans:)
      return nil if spans.nil? || spans.empty?
      new(trace_id: trace_id, spans: spans)
    end

    def initialize(trace_id:, spans:)
      @trace_id = trace_id
      @spans    = spans
      @filter   = ExportFilter.current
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
      {
        "id"          => hexify(span.span_id),
        "parent_id"   => root?(span) ? nil : hexify(span.parent_span_id),
        "name"        => @filter.name(span.name),
        "started_at"  => iso(span.start_timestamp),
        "duration_ms" => duration_ms(span),
        "attributes"  => @filter.attributes(span.attributes)
      }.merge({ "kind" => kind(span), "status" => status(span), "events" => events(span) }.compact)
    end

    def kind(span)
      span.kind&.to_s if span.respond_to?(:kind)
    end

    def status(span)
      return nil unless span.respond_to?(:status) && span.status

      code = STATUS_CODES[span.status.code]
      return nil unless code

      description = span.status.description.to_s
      description.empty? ? { "code" => code } : { "code" => code, "description" => @filter.name(description) }
    end

    def events(span)
      return nil unless span.respond_to?(:events)

      events = Array(span.events).first(EVENTS_LIMIT).map do |event|
        attributes = event.attributes&.reject { |name, _value| DROPPED_EVENT_ATTRIBUTES.include?(name.to_s) }
        {
          "name"       => @filter.name(event.name.to_s),
          "timestamp"  => iso(event.timestamp),
          "attributes" => @filter.attributes(attributes)
        }
      end
      events unless events.empty?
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
