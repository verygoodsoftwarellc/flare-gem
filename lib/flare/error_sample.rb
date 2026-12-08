# frozen_string_literal: true

require "json"
require "zlib"

require_relative "error_fingerprint"
require_relative "error_message"
require_relative "utf8"
require_relative "version"

module Flare
  # One stored copy of an error occurrence, uploaded to R2 the first time a
  # process sees a fingerprint. The message is cleaned by ErrorMessage, and
  # params are names and types only.
  module ErrorSample
    MAX_FRAMES = 200
    MAX_BYTES = 256 * 1024
    MAX_PARAM_NAMES = 100
    MAX_NAME_BYTES = 200
    MAX_SHOWN_SIZE = 20
    MASK = ErrorMessage::MASK

    # Param keys are usually identifiers. Anything else, or an identifier
    # that's really an id or digest, may be data.
    PARAM_KEY = /\A[A-Za-z_][\w\-.]{0,99}\z/
    ID_KEY = /\A(?:\h{8}-\h{4}-\h{4}-\h{4}-\h{12}|(?:0x)?(?=\h*\d)(?=\h*[a-f])\h{8,})\z/i

    module_function

    # Up to MAX_FRAMES frames. Every app frame stays; when there are too many,
    # gem frames are cut from the middle, keeping those nearest the top (where
    # it raised) and the bottom (how it got there).
    def trim_frames(frames, max = MAX_FRAMES)
      return [frames, 0] if frames.size <= max

      app_indexes = frames.each_index.select { |i| frames[i].app }
      if app_indexes.size >= max
        keep = app_indexes.first(max - max / 2) + app_indexes.last(max / 2)
      else
        other = frames.each_index.reject { |i| frames[i].app }
        room = max - app_indexes.size
        keep = app_indexes + other.first(room - room / 2) + other.last(room / 2)
      end
      kept = keep.uniq.sort.map { |i| frames[i] }
      [kept, frames.size - kept.size]
    end

    # Flattens nested params into names and each name's type, never its
    # value: {"user" => {"tags" => ["a", "b"]}} ->
    # [["user[tags][]"], {"user[tags][]" => "array(2)"}].
    def param_shapes(params, prefix = nil, depth = 0, names = [], types = {})
      return [names, types] unless params.respond_to?(:each_pair)

      params.each_pair do |key, value|
        break if names.size >= MAX_PARAM_NAMES

        key = key.to_s
        key = MASK if !key.match?(PARAM_KEY) || key.match?(ID_KEY)
        name = prefix ? "#{prefix}[#{key}]" : key
        next if prefix.nil? && %w[controller action].include?(name)

        if value.respond_to?(:each_pair) && !file?(value) && depth < 3
          param_shapes(value, name, depth + 1, names, types)
        else
          name = "#{name}#{"[]" if value.is_a?(Array)}".byteslice(0, MAX_NAME_BYTES)
          names << name
          types[name] = param_type(value)
        end
      end
      [names, types]
    end

    # Sizes stop at MAX_SHOWN_SIZE so a big array or hash reads "array(20+)".
    def param_type(value)
      return "file" if file?(value)

      case value
      when nil then "nil"
      when true, false then "boolean"
      when Integer then "integer"
      when Float then "float"
      when String then "string"
      when Array then "array(#{param_size(value.size)})"
      when Hash then "hash(#{param_size(value.size)})"
      else "other"
      end
    end

    def file?(value)
      value.respond_to?(:original_filename) || value.respond_to?(:tempfile)
    end

    def param_size(size)
      size > MAX_SHOWN_SIZE ? "#{MAX_SHOWN_SIZE}+" : size.to_s
    end

    def build(exception:, class_name:, fingerprint:, frames:, handled:, operation:, occurred_at:,
              revision: nil, host: nil, hex_trace_id: nil, route: nil, params: [], param_types: {},
              source: nil, messages:)
      sample = {
        schema_version: 1,
        fingerprint: fingerprint,
        class: class_name,
        message: ErrorMessage.from(exception, messages),
        handled: handled,
        operation: operation,
        route: route,
        params: params,
        param_types: param_types,
        occurred_at: occurred_at.utc.iso8601(3),
        revision: revision,
        host: host,
        hex_trace_id: hex_trace_id,
        source: source,
        language: "ruby",
        language_version: RUBY_VERSION,
        sdk_version: Flare::VERSION,
        frames: frames.select(&:app).map(&:normalized).uniq.first(ErrorFingerprint::FINGERPRINT_FRAMES * 4),
      }
      cause = exception.cause
      sample[:cause] = { class: cause.class.name, message: ErrorMessage.from(cause, messages) } if cause
      fit(UTF8.scrub(sample), frames)
    end

    # The JSON for a sample, or nil when it can't be brought under MAX_BYTES.
    # Shrinks the parts that can be big before giving up.
    def fit(sample, frames)
      json = with_backtrace(sample, frames, MAX_FRAMES)
      return json if json.bytesize <= MAX_BYTES

      sample = sample.except(:cause).merge(message: sample[:message].to_s.byteslice(0, 1_024).scrub(""))
      json = with_backtrace(sample, frames, MAX_FRAMES)
      return json if json.bytesize <= MAX_BYTES

      [50, 10].each do |max|
        json = with_backtrace(sample.merge(params: [], param_types: {}), frames, max)
        return json if json.bytesize <= MAX_BYTES
      end
      nil
    end

    def with_backtrace(sample, frames, max)
      kept, omitted = trim_frames(frames, max)
      JSON.generate(sample.merge(backtrace: UTF8.scrub(kept.map(&:to_h)), omitted_frames: omitted))
    end

    def gzip(json)
      Zlib.gzip(json)
    end
  end
end
