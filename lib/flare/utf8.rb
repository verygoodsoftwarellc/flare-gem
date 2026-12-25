# frozen_string_literal: true

module Flare
  # Span attributes carry raw request bytes (User-Agent, paths) and SQL, which
  # can hold invalid UTF-8. JSON.generate raises on those, failing the whole
  # export batch, so replace the bad bytes before serializing.
  #
  # A valid string in another encoding (a Latin-1 database error, a CSV read
  # as Windows-1252) is converted to UTF-8, as JSON.generate would, so the
  # UTF-8 patterns that clean error messages can match it. Anything else is
  # read as UTF-8 bytes.
  module UTF8
    def self.scrub(value)
      case value
      when String
        return value if value.ascii_only? || (value.valid_encoding? && value.encoding == Encoding::UTF_8)

        transcode(value) || value.dup.force_encoding(Encoding::UTF_8).scrub
      when Array then value.map { |v| scrub(v) }
      when Hash then value.to_h { |k, v| [scrub(k), scrub(v)] }
      else value
      end
    end

    def self.transcode(value)
      return unless value.valid_encoding? && value.encoding != Encoding::BINARY

      value.encode(Encoding::UTF_8, undef: :replace)
    rescue EncodingError
      nil
    end
    private_class_method :transcode
  end
end
